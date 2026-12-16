#!/usr/bin/env python3
"""Local precision sensitivity on retained generated histories. No speech generation or product changes."""
from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import shutil
import sys
import tempfile

import numpy as np

import qwen3_full_history as full
import qwen3_history as history
import qwen3_precision_probe as probe
import qwen3_reference as reference
from qc import multimodal, speech_trace, store
from qc.speech_cache import locked
from qwen3_dense import CP, Weights, check, softmax, unpack
from qwen3_export import PARENTS, verify
from qwen3_packing import recipe
from qwen3_precision import Parent, residual
from qwen3_precision_native import _pack

ARMS = {"projection": {"input"}, "heads": {"output"}, "attention": {"attention"},
        "feedForward": {"mlp"}, "layers": {"attention", "mlp"},
        "predictor": {"input", "output", "attention", "mlp"}}
COMPONENTS = {"input": 1, "output": 15, "attention": 20, "mlp": 15}


def _component(name: str) -> str:
    check(name.startswith(CP), "only predictor matrices can be changed")
    leaf = name.removeprefix(CP)
    if leaf == "small_to_mtp_projection":
        return "input"
    if leaf.startswith("lm_head."):
        return "output"
    if leaf.startswith("model.layers.") and ".self_attn." in leaf:
        return "attention"
    check(leaf.startswith("model.layers.") and ".mlp." in leaf, "unexpected predictor matrix")
    return "mlp"


def _payload(quantized: dict, header: dict) -> tuple[dict, list[str]]:
    sizes, groups = Counter(), Counter()
    names = []
    for module, bits in quantized.items():
        if not module.startswith("talker." + CP):
            continue
        name = module.removeprefix("talker.")
        component = _component(name)
        record = header[module + ".weight"]
        check(bits == 4 and record["dtype"] == "BF16" and len(record["shape"]) == 2, "unexpected predictor format")
        rows, width = record["shape"]
        check(width % 64 == 0, "unexpected group width")
        sizes[component] += rows * width // 2
        groups[component] += 1
        names.append(name)
    check(dict(groups) == COMPONENTS, "incomplete predictor")
    return {k: sum(sizes[v] for v in arm) for k, arm in ARMS.items()}, names


class Uniform(Weights):
    """Read only the private 8-bit reconstruction. Production's variable-width reader would assume Q4."""

    def matrix(self, name: str, rows: list[int] | None = None) -> np.ndarray:
        if rows is None and name in self.predictor:
            return self.predictor[name]
        values = unpack(self.tensor(name + ".weight", rows), self.tensor(name + ".scales", rows),
                        self.tensor(name + ".biases", rows), 8)
        if name.startswith(CP) and rows is None:
            self.predictor[name] = values
        return values


class Mixed(Weights):
    """Keep deployed auxiliary tensors and route only the chosen predictor matrices through Q8."""

    def __init__(self, path: Path, base: Weights, high: Uniform, selected: set[str]):
        super().__init__(path)
        self.base = base
        self.high = high
        self.selected = selected

    def matrix(self, name: str, rows: list[int] | None = None) -> np.ndarray:
        check(rows is None, "no sampling among matrix rows")
        return (self.high if _component(name) in self.selected else self.base).matrix(name)


def _positions(n: int) -> list[int]:
    check(4 <= n <= 4096, "invalid group count")
    return [0, n // 3, 2 * n // 3, n - 1]


def _distance(a: np.ndarray, b: np.ndarray) -> dict:
    check(a.shape == b.shape == (4, 15, 2048) and bool(np.isfinite(a).all() and np.isfinite(b).all()),
          "invalid residual comparison")
    x, y = softmax(a.astype(float)), softmax(b.astype(float))
    changed = x.argmax(-1) != y.argmax(-1)
    distance = .5 * np.abs(x - y).sum(axis=-1)
    return {"changed": changed.tolist(), "tv": distance.tolist()}


def _summary(items: list[dict]) -> dict:
    check(bool(items) and all(set(row["residual"]) == set(items[0]["residual"]) for row in items),
          "incomplete residual comparison")
    scores = {}
    for key in items[0]["residual"]:
        tv = np.asarray([x["residual"][key]["tv"] for x in items])
        changed = np.asarray([x["residual"][key]["changed"] for x in items])
        check(changed.shape == tv.shape == (len(items), 4, 15), "missing groups")
        scores[key] = {"tv": history.summarize(tv), "rows": int(tv.size), "changed": int(changed.sum()),
                       "changedByHead": changed.sum(axis=(0, 1)).tolist(),
                       "changedByPosition": changed.sum(axis=(0, 2)).tolist()}
    for key in (*ARMS, "uniform", "talker"):
        deltas = [float(np.mean(row["residual"][key]["tv"])) - float(np.mean(row["residual"]["installed"]["tv"]))
                  for row in items]
        scores[key]["closerHistories"] = sum(d < 0 for d in deltas)
        scores[key]["furtherHistories"] = sum(d > 0 for d in deltas)
    steps = sum(r["primary"]["steps"] for r in items)
    check(all(r["primary"]["steps"] == r["higher"]["steps"] == r["control"]["steps"] > 0 for r in items),
          "primary comparison requires the same observed groups")
    leading = {}
    for arm in ("primary", "higher"):
        leading[arm] = {
            "steps": steps, "rawBestChanges": sum(r[arm]["differentRawBest"] for r in items),
            "sampleDrawChanges": sum(r[arm]["differentDraws"] for r in items),
            "meanSampleTV": sum(r[arm]["sampleTV"]["mean"] * r[arm]["steps"] for r in items) / steps,
            "changedFirstDraws": sum(not r[arm]["firstDrawSame"] for r in items),
            "changedFinalStops": sum(r[arm]["paths"][0]["finalDrawEOS"] != r[arm]["paths"][1]["finalDrawEOS"]
                                     for r in items),
            "peakEOSDelta": max(r[arm]["maxEOSChange"] for r in items),
            "meanRawTV": sum(r[arm]["rawTV"]["mean"] * r[arm]["steps"] for r in items) / steps,
        }
    leading["primary"]["nativeFP32ControlDrawChanges"] = sum(r["control"]["differentDraws"] for r in items)
    return {"histories": len(items), "residual": scores, **leading}


def _binding(layout: store.Layout, session: str, traces: list[str], root: Path, models: dict) -> tuple:
    """Reconstruct the original non-gating comparison, including trace, capture and executable receipts."""
    folder = layout.private / "qwen3-reference" / multimodal.validate_session_name(session)
    receipt, manifest = folder / "result.json", folder / "plan.json"
    check(all(v.absolute() == v.resolve() and v.is_file() for v in (receipt, manifest))
          and (folder / "models").resolve() == root, "invalid retained run")
    plan, previous = store.read_json(manifest), store.read_json(receipt)
    check(plan["predictorHistory"] is True and len(plan["traces"]) == 27, "incomplete retained histories")
    original = store.sha256_file(receipt)
    report = reference.assess(layout, folder, traces, plan, store.sha256_file(manifest),
                              reference.captured_test(layout, folder), models)
    check(report["passed"] is True and report["neverGates"] is True and reference.digest(report) == reference.digest(previous)
          and store.sha256_file(receipt) == original, "original history verification failed")
    verified, _, requests = reference.fixture_inputs(layout, plan["commit"], folder, models, traces, prepare=False,
                                                     talker=True, predictor=True, context=False)
    check(reference.digest(verified) == reference.digest(plan), "trace binding changed")
    return folder, original, requests, report["talkerHistory"]


def _setup(layout: store.Layout, source: str, transport: str, installed: Path, temporary: Path) -> tuple:
    directory = layout.private / "transport" / multimodal.validate_session_name(transport)
    path = directory / "transport.json"
    check(path.absolute() == path.resolve(), "invalid export path")
    report = store.read_json(path)["data"]
    check(report["mode"] == "export" and report["policy"] == "away"
          and report["parents"] == {k: list(v) for k, v in PARENTS.items()}, "unexpected pack arithmetic or parents")
    mid = "pro_custom"
    b = installed / "model.safetensors"
    artifact = directory / (mid + ".safetensors")
    current = report["models"][mid]
    check(artifact.resolve() == artifact.absolute() and
          store.sha256_file(artifact) == current["reconstructed"] == current["installed"] == store.sha256_file(b),
          "not a verified unchanged export")
    parent_file = verify(layout, source)[mid] / "model.safetensors"
    base, parent = Weights(b), Parent(parent_file)
    inventory = recipe(store.read_json(installed / "config.json"), base.header)
    sizes, keys = _payload(inventory, parent.header)
    scratch = temporary / "uniform.safetensors"
    check(shutil.disk_usage(temporary).free >= 4 * 1024 ** 3, "requires temporary Q8 space")
    _pack(parent, scratch, set(inventory))
    higher = Uniform(scratch)
    sizes["uniform"] = scratch.stat().st_size - higher.start - (b.stat().st_size - base.start)
    sizes["talker"] = sizes["uniform"] - sizes["predictor"]
    check(sizes["talker"] > 0, "unexpected size difference")
    # The 15 unshared heads are reused in every ablation. Keep a single decoded copy per precision.
    for name in keys:
        base.predictor[name] = base.matrix(name)
    alternatives = {k: Mixed(b, base, higher, choices) for k, choices in ARMS.items()}
    return base, parent, higher, alternatives, sizes, store.sha256_file(path), store.sha256_file(scratch)


def _compare(folder: Path, index: int, capture: dict, request: dict, tokenizer: full.TraceTokens,
             config: dict, base: Weights, parent: Parent, higher: Uniform, alternatives: dict,
             study: probe.Study | None = None) -> dict:
    path = speech_trace._file(folder, f"trace-{index}.json")
    check(store.sha256_file(path) == capture["traceSHA256"] and request["cell"] == capture["cell"],
          "trace changed")
    trace = store.read_json(path)
    lang = request["language"]
    check(lang in ("korean", "japanese") and type(request["longForm"]) is bool, "unsupported request")
    ids, same = tokenizer.chat(request["text"], trace)
    controls = [2154, 2156, config["codec_language_id"][lang], 2157, config["spk_id"][request["speaker"]]]
    codes = np.asarray(trace["codes"], dtype=np.int32)
    check(codes.shape == (capture["steps"] - 1, 16) and bool(np.all((0 <= codes) & (codes < 2048))),
          "invalid captured codes")

    def state(w: Weights, inputs: Weights | None = None) -> np.ndarray:
        prompt, first = full.inputs(inputs or w, ids, controls, codes, request["longForm"])
        check(first + 1 == trace["promptRows"], "incorrect history prefix")
        return w.stack(prompt)[first:]

    original, installed = state(parent), state(base)
    promoted = state(higher)
    h = higher.linear(promoted, "codec_head")
    a = parent.linear(original, "codec_head")
    b = base.linear(installed, "codec_head")
    native, native_hash = history.read_logits(folder / "native", index, "fp32", len(codes))
    check(native_hash == capture["fp32"], "native control changed")
    positions = _positions(len(codes))

    def predict(w: Weights, hidden: np.ndarray) -> np.ndarray:
        return np.stack([residual(w, hidden[i], codes[i]) for i in positions])

    target = predict(parent, original)
    paths = {"installed": predict(base, installed), "parentState": predict(base, original),
             "parentPredictor": predict(parent, installed),
             "uniform": predict(higher, promoted), "talker": predict(base, promoted)}
    for key, weights in alternatives.items():
        paths[key] = predict(weights, installed)
    row = {"index": index, "language": lang, "samePublishedIDs": same, "frames": positions,
           "primary": history.compare(a, b, codes[:, 0], request["seed"]),
           "higher": history.compare(a, h, codes[:, 0], request["seed"]),
           "control": history.compare(native, b, codes[:, 0], request["seed"]),
           "residual": {name: _distance(target, values) for name, values in paths.items()}}
    if study is not None:
        study.add(row, request["seed"], codes, original, installed, promoted, state(base, higher), a)
    return row


def run(layout: store.Layout, source: str, transport: str, capture: str, traces: list[str], session: str,
        options_from: str | None = None) -> dict:
    directory = layout.private / "sensitivity" / multimodal.validate_session_name(session)
    if options_from is not None:
        check(multimodal.validate_session_name(options_from) != session, "requires a separate comparison")
    check(directory.absolute() == directory.resolve() and not directory.exists(), "use an unused session")
    with locked(layout, operation="precision-history") as head:
        root, models = reference.models(layout)
        folder, captured, requests, reports = _binding(layout, capture, traces, root, models)
        installed = models["pro_custom"]
        config = store.read_json(installed / "config.json")["talker_config"]
        tokenizer = full.TraceTokens(installed)
        directory.mkdir(parents=True, mode=0o700, exist_ok=False)
        with tempfile.TemporaryDirectory(dir=directory) as temporary:
            base, parent, higher, alternatives, sizes, export, q8 = _setup(
                layout, source, transport, installed, Path(temporary)
            )
            study = (probe.Study(layout, options_from, directory, installed / "model.safetensors", base,
                                 higher, parent, captured, export, q8, sizes) if options_from else None)
            results = []
            for i, (request, report) in enumerate(zip(requests, reports, strict=True)):
                row = _compare(folder, i, report, request, tokenizer, config, base, parent, higher, alternatives, study)
                results.append(row)
                store.write_json_atomic(directory / f"row-{i}.json", row)
                print(f"histories {i + 1}/{len(reports)}", file=sys.stderr, flush=True)
            details = {"options": study.finish(results, _distance)} if study is not None else {}
        summary = _summary(results)
        split = {lang: _summary([r for r in results if r["language"] == lang]) for lang in ("korean", "japanese")}
        control = summary["primary"]["nativeFP32ControlDrawChanges"]
        data = {"schema": "vocello.qwen3.sensitivity/1", "commit": head, "capture": captured, "export": export, "uniformSHA256": q8,
                "additionalPackedBytesPerParent": sizes, "summary": summary, "byLanguage": split,
                "rows": reference.digest(results), "audioQuality": "NOT_ASSESSED", "neverGates": True}
        if details:
            data["optionsSHA256"] = store.sha256_file(directory / "options.json")
        store.write_json_atomic(directory / "result.json", data)
        return {"summary": summary, "additionalPackedBytesPerParent": sizes, "nativeControl": control == 0,
                "audioQuality": "NOT_ASSESSED", "neverGates": True, **details}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("source", "transport", "capture", "session"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--trace", action="append", dest="traces", required=True)
    parser.add_argument("--options-from", help="recheck an earlier sensitivity study and test smaller Q8 changes")
    args = parser.parse_args()
    try:
        result = run(store.Layout(), **vars(args))
        print(json.dumps(result, allow_nan=False))
        return 0 if result["nativeControl"] else 1
    except (OSError, KeyError, TypeError, ValueError, AttributeError, RuntimeError, ArithmeticError):
        print("Sensitivity requires a verified 27-history capture, clean Mac and matching weights", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
