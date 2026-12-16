"""Measure Talker sensitivity to saved residuals, always forcing the original first book.

All four sets of residuals were generated against the original earlier groups.
Feeding one or several substitutions back to the same dense FP32 Talker isolates
this input path. It is neither a free rollout nor a full cache-precision change.
"""
from __future__ import annotations

from collections.abc import Callable
import hashlib
from pathlib import Path

import numpy as np

from qwen3_dense import check
from qwen3_history import EOS, distribution, draw, read_residuals, residual_changes


def replace(codes: np.ndarray, arm: np.ndarray, mode: str) -> tuple[np.ndarray, np.ndarray]:
    check(mode in ("first", "all") and codes.ndim == 2 and codes.shape[1] == 16
          and codes.dtype == np.int32 and np.all((0 <= codes) & (codes < 2048)), "invalid feedback inputs")
    residual_changes(codes[:, 1:], arm)
    changed = np.flatnonzero(np.any(codes[:, 1:] != arm, axis=1))
    use = changed[:1] if mode == "first" else changed
    alt = codes.copy()
    alt[use, 1:] = arm[use]
    return alt, use


def propagation(reference: np.ndarray, output: np.ndarray, codes: np.ndarray, seed: int, use: np.ndarray) -> dict:
    """Lag 1 is the first prediction after a changed group. Always include the terminal query."""
    check(use.ndim == 1 and use.dtype.kind in "iu" and np.all((0 <= use) & (use < len(codes)))
          and np.all(use[1:] > use[:-1]), "invalid intervention positions")
    prefix = int(use[0]) + 1 if len(use) else len(codes) + 1
    check(reference.dtype == output.dtype == np.float32 and
          reference[:prefix].tobytes() == output[:prefix].tobytes(), "changed preceding logits")
    raw, p = distribution(reference, codes)
    alt, q = distribution(output, codes)
    a, b = draw(p, seed), draw(q, seed)
    raw_tv = np.abs(raw - alt).sum(axis=1) / 2
    tv = np.abs(p - q).sum(axis=1) / 2
    diff = np.flatnonzero(a != b)
    most_recent = np.full(len(a), -1)
    most_recent[use + 1] = use
    last = np.maximum.accumulate(most_recent)
    lag = np.arange(len(a)) - last
    buckets = {}
    for name, start, end in (("next", 1, 2), ("2-4", 2, 5), ("5-12", 5, 13), ("13+", 13, len(a))):
        mask = (last >= 0) & (lag >= start) & (lag < end)
        buckets[name] = {"steps": int(mask.sum()), "differentDraws": int(np.count_nonzero(a[mask] != b[mask])),
                         "sumRawTV": float(raw_tv[mask].sum()), "sumFilteredTV": float(tv[mask].sum())}
    check(sum(r["steps"] for r in buckets.values()) == len(a) - prefix and
          sum(r["differentDraws"] for r in buckets.values()) == len(diff), "unaccounted feedback")
    return {"edits": len(use), "identicalPrefix": prefix, "lag": buckets,
            "firstDifferentDraw": int(diff[0]) if len(diff) else None, "differentDraws": len(diff),
            "baselineOffRecorded": int(np.count_nonzero(a != np.append(codes, EOS))),
            "stopChanged": bool((a[-1] == EOS) != (b[-1] == EOS)),
            "earlyStopChanges": int(np.count_nonzero((a[:-1] == EOS) != (b[:-1] == EOS))),
            "logitsSHA256": hashlib.sha256(output.tobytes()).hexdigest()}


def measure(native: Path, index: int, receipt: dict, codes: np.ndarray, seed: int,
            reference: np.ndarray, compute: Callable[[np.ndarray], np.ndarray], mode: str) -> dict:
    """Recheck each file against the just-verified native report. Share identical interventions."""
    check(mode in ("first", "all", "both") and receipt["frames"] == len(codes), "invalid feedback mode or receipt")
    result = {}
    seen = {}
    for label in ("fp16-fp16", "fp16-fp32", "fp32-fp16", "fp32-fp32"):
        arm, digest = read_residuals(native, index, label, len(codes))
        check(receipt["sha256"][label] == digest and
              receipt["vsRecorded"][label] == residual_changes(codes[:, 1:], arm), "changed residual report")
        if label == "fp16-fp16":
            check(np.array_equal(arm, codes[:, 1:]), "feedback control changed")
            continue
        result[label] = {}
        for kind in (("first", "all") if mode == "both" else (mode,)):
            alt, use = replace(codes, arm, kind)
            key = alt.tobytes()
            if key not in seen:
                output = compute(alt) if len(use) else reference
                seen[key] = propagation(reference, output, codes[:, 0], seed, use)
            result[label][kind] = seen[key]
    return {"controlLogitsSHA256": hashlib.sha256(reference.tobytes()).hexdigest(), "arms": result}
