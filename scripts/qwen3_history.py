"""Diagnostic Talker KV comparison on previously captured Korean and Japanese speech.

Use the published repetition, temperature and top-k policy. No new speech.
The two calculations share the actual prefix at every step including the stop.
Changing an earlier draw would invalidate a free-running interpretation.
"""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re

import numpy as np

from qc import speech_trace, store
from qwen3_dense import check, softmax

EOS = 2150
LEGAL = np.array([*range(2048), EOS])


def sources(layout: store.Layout, sessions: list[str], histories: list[dict]) -> tuple[list[dict], list[dict]]:
    """Call only after qwen3_codec.traces has rebuilt and verified each source."""
    check(bool(sessions) and len(set(sessions)) == len(sessions) <= 2, "history requires one or two source sessions")
    items, inputs, indices = [], [], []
    for session in sessions:
        check(bool(re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", session)), "invalid trace session")
        folder = layout.private / "multimodal" / session
        plan = speech_trace._file(folder, "speech-plan.json")
        check(plan.resolve() == plan, "invalid source file")
        data = plan.read_bytes()
        sha = hashlib.sha256(data).hexdigest()
        check(sha == store.read_json(speech_trace._file(folder, "source.json"))["planSHA256"], "changed source plan")
        items.append({"session": session, "planSHA256": sha})
        requests = json.loads(data)["takes"]
        check(len(requests) in (4, 23) and store.sha256_file(plan) == sha, "changed input count or plan")
        indices.extend((session, i) for i in range(len(requests)))
        inputs.extend(requests)
    check(indices == [(h["session"], h["index"]) for h in histories], "source and trace order disagree")
    return items, inputs


def philox(seed: int, step: int) -> int:
    """First 32 bits of Random123 Philox4x32-10 for the semantic book."""
    mask = (1 << 32) - 1
    check(type(seed) is int and 0 <= seed < 2**64 and 0 <= step <= mask, "invalid requested seed or step")
    key0, key1 = seed & mask, seed >> 32
    a, b, c, d = step, 0, 0, 0
    for _ in range(10):
        left, right = 0xD2511F53 * a, 0xCD9E8D57 * c
        a, b, c, d = (right >> 32) ^ b ^ key0, right & mask, (left >> 32) ^ d ^ key1, left & mask
        key0, key1 = (key0 + 0x9E3779B9) & mask, (key1 + 0xBB67AE85) & mask
    return a


def distribution(logits: np.ndarray, codes: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Ordered columns are speech ID 0…2047 then EOS. Repeated IDs incur one penalty."""
    check(codes.ndim == 1 and codes.dtype.kind in "iu" and bool(np.all((0 <= codes) & (codes < 2048)))
          and logits.shape == (len(codes) + 1, 3072) and bool(np.isfinite(logits).all()), "invalid history shape")
    values = logits[:, LEGAL].astype(np.float32)
    # AQ-04 observes EOS even before generation is allowed to stop.
    raw = softmax(values.astype(np.float64))
    values[:2, -1] = -np.inf
    first = np.full(len(LEGAL), len(codes))
    np.minimum.at(first, codes, np.arange(len(codes)))
    seen = np.arange(len(values))[:, None] > first
    x = values[seen]
    values[seen] = np.where(x < 0, x * np.float32(1.05), x / np.float32(1.05))
    values *= np.float32(1) / np.float32(.9)
    kth = np.partition(values, -50, axis=1)[:, -50]
    values[values < kth[:, None]] = -np.inf
    return raw, softmax(values.astype(np.float64))


def uniform_draw(seed: int, step: int) -> float:
    return (float(philox(seed, step) >> 9) + .5) / 8388608


def uniforms(seed: int, count: int) -> np.ndarray:
    return np.array([uniform_draw(seed, i) for i in range(count)])


def draw(probabilities: np.ndarray, seed: int) -> np.ndarray:
    """FP64 CDF as an independent check, not an emulation of SIMD reduction order."""
    uniform = uniforms(seed, len(probabilities))
    cols = (np.cumsum(probabilities, axis=1) < uniform[:, None]).sum(axis=1)
    check(bool(np.all(cols < len(LEGAL))), "invalid cumulative probability")
    return LEGAL[cols]


def summarize(a: np.ndarray) -> dict:
    return {"median": float(np.median(a)), "mean": float(np.mean(a)),
            "p95": float(np.percentile(a, 95)), "max": float(np.max(a))}


def compare(control: np.ndarray, other: np.ndarray, codes: np.ndarray, seed: int) -> dict:
    """All distances condition on the same recorded history, even after a draw differs."""
    raw, x = distribution(control, codes)
    alt, y = distribution(other, codes)
    draws = [draw(p, seed) for p in (x, y)]
    observed = np.append(codes, EOS)
    changed = np.flatnonzero(draws[0] != draws[1])
    distance = np.abs(x - y).sum(axis=1) / 2
    visits = np.arange(len(observed))
    columns = np.append(codes, len(LEGAL) - 1)
    return {
        "steps": len(observed), "maxAbsLogit": float(np.max(np.abs(control - other))),
        "rawTV": summarize(np.abs(raw - alt).sum(axis=1) / 2), "sampleTV": summarize(distance),
        "maxEOSChange": float(np.max(np.abs(x[:, -1] - y[:, -1]))),
        "differentRawBest": int(np.count_nonzero(raw.argmax(axis=1) != alt.argmax(axis=1))),
        "differentDraws": len(changed), "firstDifferentDraw": int(changed[0]) if len(changed) else None,
        "firstDrawSame": bool(draws[0][0] == draws[1][0]),
        "paths": [{
            "offRecordedDraw": int(np.count_nonzero(sample != observed)),
            "outsideSupport": int(np.count_nonzero(p[visits, columns] == 0)),
            "boundaryTies": int(np.count_nonzero((p > 0).sum(axis=1) > 50)),
            "earlyEOSDraws": int(np.count_nonzero(sample[:-1] == EOS)), "finalDrawEOS": bool(sample[-1] == EOS),
        } for p, sample in zip((x, y), draws, strict=True)],
    }


def read_logits(native: Path, i: int, precision: str, frames: int) -> tuple[np.ndarray, str]:
    name = f"talker-{i}-{precision}.f32"
    path = speech_trace._file(native, name)
    check(path.stat().st_size == (frames + 1) * 3072 * 4, "missing Talker positions")
    data = path.read_bytes()
    digest = hashlib.sha256(data).digest()
    check(digest == speech_trace._file(native, name + ".sha256").read_bytes(), "changed Talker scores")
    return np.frombuffer(data, dtype="<f4").reshape(frames + 1, 3072), digest.hex()


def sampler_replay(native: Path, index: int, logits: np.ndarray, codes: np.ndarray, seed: int) -> dict:
    """Compare two fixed-prefix draws to the recording, including its terminal query."""
    name = f"sampler-{index}.i32"
    path = speech_trace._file(native, name)
    check(path.stat().st_size == (len(codes) + 1) * 4, "wrong sampler draw count")
    data = path.read_bytes()
    digest = hashlib.sha256(data).digest()
    check(digest == speech_trace._file(native, name + ".sha256").read_bytes(), "changed sampler draws")
    shader = np.frombuffer(data, dtype="<i4")
    check(len(shader) == len(codes) + 1 and bool(np.all(
        ((0 <= shader) & (shader < 2048)) | ((np.arange(len(shader)) >= 2) & (shader == EOS))
    )), "invalid sampler output")
    observed = np.append(codes, EOS)
    _, probabilities = distribution(logits, codes)
    independent = draw(probabilities, seed)
    changed = np.flatnonzero(shader != observed)
    cpu_only = np.flatnonzero((independent != observed) & (shader == observed))
    return {
        "sha256": digest.hex(), "queries": len(shader),
        "offRecordedDraw": len(changed), "firstOffRecorded": int(changed[0]) if len(changed) else None,
        "offIndependentDraw": int(np.count_nonzero(shader != independent)),
        "independentOnly": cpu_only.tolist(),
        "earlyEOSDraws": int(np.count_nonzero(shader[:-1] == EOS)), "finalDrawEOS": bool(shader[-1] == EOS),
    }


def analyze(folder: Path, histories: list[dict], inputs: list[dict], *, sampler: bool = False) -> list[dict]:
    rows = []
    for i, (h, request) in enumerate(zip(histories, inputs, strict=True)):
        trace = store.read_json(speech_trace._file(folder, f"trace-{i}.json"))
        stats = speech_trace._stats(trace, h["index"], request)
        check(max(stats["maxEOSReplayError"], stats["maxEntropyReplayError"]) < 1e-4,
              "original generated probabilities disagree with teacher-forced statistics")
        codes = np.array(trace["codes"])[:, 0]
        fp16, half = read_logits(folder / "native", i, "fp16", len(codes))
        fp32, full = read_logits(folder / "native", i, "fp32", len(codes))
        check(np.array_equal(fp16[0], np.asarray(trace["stepZeroLogits"], dtype="<f4")),
              "different initial Talker logits")
        rows.append({"traceSHA256": h["traceSHA256"], "fp16": half, "fp32": full, "cell": request["cell"],
                     **compare(fp16, fp32, codes, request["seed"])})
        if sampler:
            rows[-1]["sampler"] = sampler_replay(folder / "native", i, fp16, codes, request["seed"])
    return rows


def residual_changes(control: np.ndarray, alternate: np.ndarray) -> dict:
    """Count only the first different residual as a comparison on a common prefix."""
    check(control.ndim == 2 and control.shape[1] == 15 and len(control) > 0 and alternate.shape == control.shape
          and all(x.dtype.kind in "iu" and np.all((0 <= x) & (x < 2048)) for x in (control, alternate)),
          "invalid residual comparison")
    off = alternate != control
    frames = np.flatnonzero(np.any(off, axis=1))
    first = off[frames].argmax(axis=1)
    return {"changedGroups": len(frames), "firstGroup": int(frames[0]) if len(frames) else None,
            "firstDifferentBook": np.bincount(first, minlength=15).tolist(),
            "allDifferentPositions": int(off.sum())}


def read_residuals(native: Path, i: int, label: str, count: int) -> tuple[np.ndarray, str]:
    name = f"predictor-{i}-{label}.json"
    file = speech_trace._file(native, name)
    check(0 < file.stat().st_size < 200_000, "invalid predictor file length")
    data = file.read_bytes()
    digest = hashlib.sha256(data).digest()
    check(speech_trace._file(native, name + ".sha256").read_bytes() == digest, "changed predictor codes")
    values = json.loads(data)
    check(isinstance(values, list) and len(values) == count
          and all(isinstance(group, list) and len(group) == 15
                  and all(type(x) is int and 0 <= x < 2048 for x in group) for group in values),
          "invalid predictor history")
    return np.asarray(values, dtype=np.int32), digest.hex()


def predictor(folder: Path, histories: list[dict]) -> list[dict]:
    rows = []
    for i, h in enumerate(histories):
        trace = store.read_json(speech_trace._file(folder, f"trace-{i}.json"))
        actual = np.asarray(trace["codes"])[:, 1:]
        check(len(actual) == h["frames"], "changed residual group count")
        native = folder / "native"
        # First precision selects the Talker hidden state. Second selects the predictor's KV.
        arms, hashes = {}, {}
        for label in ("fp16-fp16", "fp16-fp32", "fp32-fp16", "fp32-fp32"):
            arms[label], hashes[label] = read_residuals(native, i, label, len(actual))
        check(np.array_equal(actual, arms["fp16-fp16"]), "isolated predictor differs from the generated codes")
        rows.append({"traceSHA256": h["traceSHA256"], "frames": len(actual), "sha256": hashes,
                     "vsRecorded": {k: residual_changes(actual, y) for k, y in arms.items()},
                     "varyPredictorAtFullTalker": residual_changes(arms["fp32-fp16"], arms["fp32-fp32"]),
                     "varyTalkerAtFullPredictor": residual_changes(arms["fp16-fp32"], arms["fp32-fp32"])})
    return rows
