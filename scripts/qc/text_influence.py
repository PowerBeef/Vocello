"""Measure the effect of sentence order on retained histories, without sampling or scoring audio."""
from __future__ import annotations

from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import re

import numpy as np

from qc import bridge_render, multimodal, speech_dynamics, speech_trace, store, text_coverage
from qc.speech_cache import check, identity, locked

FRAME = 0.08  # 1,920 samples at 24 kHz
SECONDS = 4


def _parts(text: str, language: str) -> list[str]:
    # Retain every byte, including separator spaces. The native fixture proves
    # token boundaries against the actual prompt before reversing any rows.
    pieces = re.findall(r"[^.?!。？！]+[.?!。？！]*", text)
    check("".join(pieces) == text and len(pieces) == len(text_coverage.sentences(text, language))
          and all(len(text_coverage.sentences(s, language)) == 1 for s in pieces))
    return pieces


def _bind(layout: store.Layout, folder: Path, source: dict, *, create: bool) -> dict:
    language = source["language"]
    check(language in ("korean", "japanese") and (language == "korean") == bool(source.get("endings")))
    names = [source["trace"]] + ([source["endings"]] if language == "korean" else [])
    receipts, takes = [], []
    control = None
    for n, name in enumerate(names):
        parent, receipt, plan, capture, _ = speech_dynamics._restore(layout, name)
        check(("secondary" in receipt) == bool(n))
        if n == 0:
            control = receipt["control"]
        check(control == receipt["control"])
        receipts.append(identity(capture))
        for item, record in zip(plan, capture["rows"], strict=True):
            if item["language"] != language:
                continue
            i = record["index"]
            check(record["stats"]["rankAvailable"] and item["longForm"] == (language == "korean"))
            path = speech_trace._file(parent / "native", f"trace-{i}.json")
            filename = f"source-{len(takes)}.json"
            if create:
                with (folder / filename).open("xb") as stream:
                    stream.write(path.read_bytes())
            check(store.sha256_file(speech_trace._file(folder, filename)) == record["traceSHA256"])
            takes.append({"sourceIndex": i, "traceSHA256": record["traceSHA256"], "case": item["cell"],
                          "sentences": _parts(item["text"], language), "speaker": item["speaker"],
                          "frames": record["stats"]["frames"], "tokens": record["stats"]["targetTokens"],
                          "firstPadStep": record["stats"]["firstPadStep"], "saved": record["markedReproduced"],
                          "parent": item.get("parent")})
    check(len(takes) == (9 if language == "korean" else 18))
    return {"schemaVersion": 1, "commit": source["commit"], "language": language, "sources": receipts, "takes": takes}


def _vectors(contrast: dict, frames: int) -> tuple[np.ndarray, np.ndarray]:
    for key in ("variation", "logRatio"):
        a = contrast[key]
        check(isinstance(a, list) and len(a) == frames
              and all(type(z) in (float, int) and math.isfinite(z) for z in a))
    values, ratios = (np.asarray(contrast[key], dtype=float) for key in ("variation", "logRatio"))
    check(bool(np.all((0 <= values) & (values <= 1 + 1e-12))))
    return values, ratios


def _center(a: np.ndarray) -> float | None:
    """Median time by total variation mass. The end-of-sequence step is excluded."""
    if not a.any():
        return None
    i = int(np.searchsorted(np.cumsum(a), a.sum() / 2))
    return round((i + .5) * FRAME, 3)


def _describe(a: np.ndarray, ratios: np.ndarray) -> dict:
    check(bool(a.size) and a.shape == ratios.shape)
    return {"frames": int(a.size), "meanTV": float(a.mean()), "peakTV": float(a.max()),
            "centerSeconds": _center(a), "sumLogRatio": float(ratios.sum())}


def _reading(item: dict, result: dict) -> dict:
    frames, pad, tokens = item["frames"], item["firstPadStep"], item["tokens"]
    check(result["traceSHA256"] == item["traceSHA256"] and result["repeatedLogits"] is True
          and len(item["sentences"]) == len(result["contrasts"]) and 0 < frames <= 2048
          and (pad is None or 0 < pad == tokens + 1 < frames))
    start, rows, totals = 1, [], []
    for i, col in enumerate(result["contrasts"]):
        hi = col["endToken"]
        check(type(hi) is int and type(col["startToken"]) is int and col["startToken"] == start
              and start + 2 <= hi < tokens)
        a, ratios = _vectors(col, frames)
        # All earlier steps of a trailing-text request have identical inputs.
        if pad is not None:
            check(not a[:start].any() and not ratios[:start].any())
        rows.append({"sentence": i + 1, "tokensChangedRange": [start, hi], "whole": _describe(a, ratios),
                     "afterInput": _describe(a[pad:], ratios[pad:]) if pad is not None else None,
                     "lastFour": _describe(a[-50:], ratios[-50:])})
        totals.append(a)
        start = hi + 2
    # A flat individual sentence is informative. A flat *entire* replay
    # cannot distinguish an unconnected intervention from an insensitive model.
    check(start == tokens + 1 and bool(rows) and any(a.any() for a in totals))
    width = round(SECONDS / FRAME)
    windows = [{"start": round(j * FRAME, 2), "frames": min(frames - j, width),
                "meanTV": [float(a[j:j + width].mean()) for a in totals]} for j in range(0, frames, width)]
    return {"sourceIndex": item["sourceIndex"], "case": item["case"], "saved": item["saved"],
            "parent": item["parent"], "frames": frames, "firstPadStep": pad,
            "sentences": rows, "windows": windows}


def _read(folder: Path, plan: dict, digest: str, *, vectors: list[np.ndarray] | None = None) -> dict:
    native = folder / "native"
    check(native.resolve() == native.absolute() and native.is_dir()
          and speech_trace._file(native, "complete.sha256").read_bytes() == bytes.fromhex(digest))
    sig, rows = b"", []
    for i, item in enumerate(plan["takes"]):
        path = speech_trace._file(native, f"contrast-{i}.json")
        raw = path.read_bytes()
        sig += hashlib.sha256(raw).digest()
        data = json.loads(raw)
        rows.append(_reading(item, data))
        if vectors is not None:
            vectors.append(np.asarray([v["variation"] for v in data["contrasts"]], dtype=float))
    check(sig == speech_trace._file(native, "results.sha256").read_bytes())
    return {"schema": "vocello.qc.text-influence/1", "planSHA256": digest,
            "resultsSHA256": hashlib.sha256(sig).hexdigest(), "language": plan["language"],
            "neverGates": True, "independentEvaluation": "NOT_ASSESSED", "rows": rows}


def _peaks(a: np.ndarray, offset: int) -> dict:
    """Strongest complete window after input. No ASR or sentence timestamps."""
    check(0 <= offset < len(a))
    result = {}
    for frames in speech_dynamics.WINDOWS:
        seconds = str(int(frames * FRAME))
        if len(a) - offset < frames:
            result[seconds] = None
            continue
        values = np.lib.stride_tricks.sliding_window_view(a[offset:], frames).mean(axis=1)
        index = int(np.argmax(values))
        result[seconds] = {"meanTV": float(values[index]), "start": round((index + offset) * FRAME, 2)}
    return result


def _verified(folder: Path, bound: dict, source: dict, *, record: bool = False,
              vectors: list[np.ndarray] | None = None) -> dict:
    path = speech_trace._file(folder, "influence-plan.json")
    check(identity(bound) == identity(store.read_json(path)) and store.sha256_file(path) == source["planSHA256"])
    result = _read(folder, bound, source["planSHA256"], vectors=vectors)
    target = folder / "influence.json"
    if record:
        check(not target.exists() and not target.is_symlink())
        store.write_json_atomic(target, result)
    check(identity(store.read_json(speech_trace._file(folder, target.name))) == identity(result))
    return result


def verified_vectors(layout: store.Layout, folder: Path) -> tuple[dict, dict, dict, list[np.ndarray]]:
    """Rebind each native vector under the caller's host and cache locks."""
    check(folder.resolve() == folder.absolute() and folder.resolve().is_relative_to(layout.private.resolve()))
    source = store.read_json(speech_trace._file(folder, "source.json"))
    bound = _bind(layout, folder, source, create=False)
    vectors: list[np.ndarray] = []
    result = _verified(folder, bound, source, vectors=vectors)
    return source, bound, result, vectors


def replay(layout: store.Layout, folder: Path, language: str) -> tuple[dict, dict, list[np.ndarray]]:
    source, _, result, vectors = verified_vectors(layout, folder)
    check(source["language"] == language)
    return source, result, vectors


def analyze(layout: store.Layout, args) -> dict:
    create = args.step == "prepare"
    check(args.step in ("prepare", "record", "report"))
    windows = getattr(args, "peaks", False)
    check(not windows or args.step == "report")
    folder = multimodal.session_dir(layout, args.session)
    with locked(layout) as head:
        check(folder.resolve() == folder.absolute() and folder.resolve().is_relative_to(layout.private.resolve()))
        if create:
            check(args.trace and args.language in ("korean", "japanese")
                  and (args.language == "korean") == bool(args.endings))
            source = {"commit": head, "trace": args.trace, "language": args.language, "endings": args.endings}
            models = bridge_render.check_models(layout)
            folder.mkdir(mode=0o700, exist_ok=False)
            (folder / "models").symlink_to(models.resolve(), target_is_directory=True)
        else:
            check(args.trace is None and args.language is None and args.endings is None)
            source = store.read_json(speech_trace._file(folder, "source.json"))
        bound = _bind(layout, folder, source, create=create)
        if create:
            path = folder / "influence-plan.json"
            store.write_json_atomic(path, bound)
            store.write_json_atomic(folder / "source.json", {**source, "planSHA256": store.sha256_file(path)})
            return {"neverGates": True, "inputs": dict(Counter(t["case"] for t in bound["takes"])),
                    "sentences": sum(len(t["sentences"]) for t in bound["takes"])}
        check(args.step != "record" or head == source["commit"])
        data: list[np.ndarray] | None = [] if windows else None
        result = _verified(folder, bound, source, record=args.step == "record", vectors=data)
        rows = result["rows"]
        extra = {}
        if data is not None:
            extra["peaks"] = [{"position": i, "sourceIndex": r["sourceIndex"], "case": r["case"],
                               "sentences": [_peaks(v, r["firstPadStep"] or 0) for v in a]}
                              for i, (r, a) in enumerate(zip(rows, data, strict=True))]
        return {**extra, "neverGates": True, "independentEvaluation": "NOT_ASSESSED", "language": result["language"],
                "recordings": len(rows), "matchedSaved": sum(r["saved"] is True for r in rows),
                "fixedFrames": sum(r["frames"] for r in rows),
                "sentences": sum(len(r["sentences"]) for r in rows), "reportSHA256": identity(result)}
