#!/usr/bin/env python3
"""One arithmetic backend, five conditioning paths and fixed histories for compression comparisons."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

import numpy as np

from qc import multimodal, store
from qc.speech_cache import locked
from qwen3_dense import CASES, CP, Weights, check, prompt, softmax
from qwen3_export import verify
from qwen3_history import summarize
from qwen3_packing import ARITHMETIC, encode
from qwen3_reference import digest, models

EOS = 2150


class Parent(Weights):
    """CPU FP32 arithmetic after loading BF16 or emulating uniform affine Q8 for linear maps."""

    def __init__(self, path: Path, q8: str | None = None):
        super().__init__(path)
        self.q8 = q8

    def matrix(self, name: str, rows: list[int] | None = None) -> np.ndarray:
        if name in self.predictor and rows is None:
            return self.predictor[name]
        data = self.tensor(name + ".weight", rows)
        if self.q8 is not None:
            chunk = max(1, 1048576 // data.shape[1])
            for i in range(0, len(data), chunk):
                part = data[i:i + chunk]
                part[:] = encode(part, 8, self.q8).decode(8)
        if name.startswith(CP) and rows is None:
            self.predictor[name] = data
        return data


def history(case: str) -> tuple[np.ndarray, np.ndarray]:
    check(case in CASES, "invalid synthetic case")
    steps = np.array([0, 1, 4, 5, 16, 64, 128] if case in ("custom-trailing", "icl") else [0, 1])
    # A final frame is needed for teacher forcing the last residual group. It never enters the primary input.
    frames = (100 + np.arange(16) + 193 * np.arange(steps[-1] + 1)[:, None]) % 2048
    return steps, frames


def states(w: Weights, case: str, codes: np.ndarray) -> tuple[np.ndarray, int]:
    prefix, tail, pad = prompt(w, case)
    count = len(codes) - 1
    text = np.vstack((tail[:count], np.tile(pad, (max(0, count - len(tail)), 1))))
    full = np.vstack((prefix, w.frames(codes[:count]) + text))
    return full, len(prefix)


def residual(w: Weights, hidden: np.ndarray, codes: np.ndarray) -> np.ndarray:
    """One causal pass. At row j, head j-1 sees code j-1 but cannot see code j."""
    earlier = [w.codec([int(codes[i])], i)[0] for i in range(15)]
    projected = w.linear(np.vstack([hidden, *earlier]), CP + "small_to_mtp_projection", bias=True)
    ctx = w.stack(projected, predictor=True)
    return np.stack([w.linear(ctx[i + 1], CP + "lm_head." + str(i)) for i in range(15)])


def logits(w: Weights, case: str) -> tuple[np.ndarray, np.ndarray]:
    steps, codes = history(case)
    inputs, prefix = states(w, case, codes)
    ctx = w.stack(inputs)[prefix - 1 + steps]
    primary = w.linear(ctx, "codec_head")
    other = np.stack([residual(w, h, codes[t]) for t, h in zip(steps, ctx, strict=True)])
    check(primary.shape[0] == len(steps) and primary.shape[1] > EOS and other.shape == (len(steps), 15, 2048)
          and bool(np.isfinite(primary).all() and np.isfinite(other).all()), "invalid teacher outputs")
    return primary, other


def differences(case: str, source: tuple, alternative: tuple) -> dict:
    steps = history(case)[0]
    rows = []
    for i, frame in enumerate(steps):
        domain = list(range(2048)) + ([EOS] if frame >= 2 else [])
        first = [softmax(a[0][i, domain].astype(float)) for a in (source, alternative)]
        rest = [softmax(a[1][i].astype(float)) for a in (source, alternative)]
        rows.append({"primaryTV": float(np.abs(first[0] - first[1]).sum() * .5),
                     "changed": bool(np.argmax(first[0]) != np.argmax(first[1])),
                     "eosDelta": float(first[1][-1] - first[0][-1]) if frame >= 2 else None,
                     "residualTV": (.5 * np.abs(rest[0] - rest[1]).sum(axis=-1)).tolist(),
                     "residualChanged": int(np.count_nonzero(rest[0].argmax(-1) != rest[1].argmax(-1)))})
    return {"case": case, "rows": rows}


def aggregate(comparisons: list[dict]) -> dict:
    rows = [row for v in comparisons for row in v["rows"]]
    primary = np.array([r["primaryTV"] for r in rows])
    residual_tv = np.asarray([r["residualTV"] for r in rows])
    return {"primary": {"rows": len(rows), "changed": sum(v["changed"] for v in rows), "tv": summarize(primary)},
            "residual": {"rows": residual_tv.size, "changed": sum(v["residualChanged"] for v in rows),
                         "tv": summarize(residual_tv)}}



def run(layout: store.Layout, source: str, transport: str, session: str) -> dict:
    archive = layout.private / "transport" / multimodal.validate_session_name(transport)
    folder = layout.private / "precision" / multimodal.validate_session_name(session)
    check(archive.resolve() == archive.absolute() and folder.absolute() == folder.resolve(), "unexpected root")
    with locked(layout, operation="qwen3-precision") as head:
        parents = verify(layout, source)
        _, installed = models(layout)
        artifact = archive / "transport.json"
        check(not artifact.is_symlink(), "unexpected receipt")
        manifest = store.read_json(artifact)["data"]
        mode = manifest["policy"]
        check(manifest["mode"] == "export" and mode in ARITHMETIC, "missing conversion")
        folder.mkdir(parents=True, mode=0o700, exist_ok=False)
        reports = {"hybrid": [], "q8": [], "transportOnly": []}
        for case, mid in CASES.items():
            path = parents[mid] / "model.safetensors"
            packed = archive / (mid + ".safetensors")
            original = installed[mid] / "model.safetensors"
            info = manifest["models"][mid]
            check(not packed.is_symlink() and store.sha256_file(packed) == info["reconstructed"]
                  and info["installed"] == store.sha256_file(original), "changed weights")
            # Evaluate arrays sequentially. A differing C is only admitted after its layout has been checked.
            bf16 = logits(Parent(path), case)
            hybrid = logits(Weights(original), case)
            if info["installed"] == info["reconstructed"]:
                recovered = hybrid
            else:
                check(Weights(packed).header == Weights(original).header, "incompatible reconstructed layout")
                recovered = logits(Weights(packed), case)
            high = logits(Parent(path, mode), case)
            reports["hybrid"].append(differences(case, bf16, hybrid))
            reports["q8"].append(differences(case, bf16, high))
            reports["transportOnly"].append(differences(case, hybrid, recovered))
            store.write_json_atomic(folder / (case + ".json"), {k: v[-1] for k, v in reports.items()})
            print(f"checked {case}", file=sys.stderr, flush=True)
        summary = {key: aggregate(values) for key, values in reports.items()}
        store.write_json_atomic(folder / "precision.json", {"schema": "vocello.qwen3.precision/1",
                                "commit": head, "transport": store.sha256_file(artifact), "cases": digest(reports),
                                "summary": summary, "audioQuality": "NOT_ASSESSED"})
        return summary


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True)
    parser.add_argument("--transport", required=True)
    parser.add_argument("--session", required=True)
    args = parser.parse_args()
    try:
        result = run(store.Layout(), args.source, args.transport, args.session)
        print(json.dumps(result, allow_nan=False))
        return 0
    except (OSError, KeyError, TypeError, ValueError, AttributeError, RuntimeError, ArithmeticError):
        print("Qwen3 precision needs a clean host, matching parents and a complete export", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
