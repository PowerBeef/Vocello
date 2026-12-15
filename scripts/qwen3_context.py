"""Isolate Qwen's two 12 Hz decoder history policies on registered generated IDs.

Only used by qwen3_reference at an optimized local checkpoint. No new samples
enter the application or offline evaluator. All four computations use FP32 weights.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

import numpy as np

from qc import speech_trace
from qwen3_dense import check
from qwen3_codec import cepstrum

SAMPLES = 1920
WINDOW = 72
BLOCK = 300
WARM = 25


def read_array(native: Path, i: int, label: str, frames: int) -> tuple[np.ndarray, str]:
    name = f"context-{i}-{label}.f32"
    path = speech_trace._file(native, name)
    check(1 <= frames <= 2048 and path.stat().st_size == frames * SAMPLES * 4, "wrong context length")
    data = path.read_bytes()
    digest = hashlib.sha256(data).digest()
    check(speech_trace._file(native, name + ".sha256").read_bytes() == digest, "changed context samples")
    samples = np.frombuffer(data, dtype="<f4").astype(np.float64)
    check(bool(np.isfinite(samples).all()), "invalid context samples")
    return samples, digest.hex()


def distance(control: np.ndarray, other: np.ndarray) -> dict:
    """Unscaled RMS error and energy ratio over the same samples, with no time alignment."""
    check(control.size and control.ndim == 1 and control.size % SAMPLES == 0 and control.shape == other.shape
          and bool(np.isfinite(control).all() and np.isfinite(other).all()), "invalid context comparison")
    delta = other.astype(np.float64) - control
    energy = float(np.mean(control.astype(np.float64) ** 2))
    error = float(np.mean(delta ** 2))
    return {"frames": int(len(control) // SAMPLES), "sourceRMS": energy ** .5,
            "rmsDelta": error ** .5, "peakDelta": float(np.abs(delta).max()),
            "relativeRMS": (error / energy) ** .5 if energy else None}


def compare(data: dict[str, np.ndarray]) -> dict:
    full = data["full"]
    window = data["window72"]
    w = WINDOW * SAMPLES
    b = BLOCK * SAMPLES
    frames = len(full) // SAMPLES
    rows: dict = {"partition": distance(full, data["original"]), "prefix": distance(full[:w], window[:w])}
    check(len(window) == len(full), "changed window length")
    if frames > WINDOW:
        rows["window"] = distance(full[w:], window[w:])
    boundaries = list(range(BLOCK, frames, BLOCK))
    if boundaries:
        # A restart re-primes 25 groups of code history at a new origin.
        # The common first block is never included in a suffix error.
        suffix = data["full-restart"]
        both = data["window72-restart"]
        rows["restartFull"] = distance(full[b:], suffix)
        rows["restartWindow"] = distance(window[b:], both)
        rows["combined"] = distance(full[b:], both)
        rows["edges"] = []
        for boundary in boundaries:
            start = (boundary - BLOCK) * SAMPLES
            stop = start + WARM * SAMPLES
            rows["edges"].append({"frame": boundary,
                                  "full": distance(full[b + start:b + stop], suffix[start:stop]),
                                  "window": distance(window[b + start:b + stop], both[start:stop])})
    else:
        check(not any(k.endswith("-restart") for k in data), "unexpected reset without a second block")
    return rows


def analyze(native: Path, histories: list[dict]) -> list[dict]:
    rows = []
    for i, item in enumerate(histories):
        frames = item["frames"]
        labels = ["full", "window72", "original"]
        if frames > BLOCK:
            labels.extend(["full-restart", "window72-restart"])
        data, hashes = {}, {}
        for label in labels:
            n = frames - BLOCK if label.endswith("-restart") else frames
            data[label], hashes[label] = read_array(native, i, label, n)
        metrics = compare(data)
        anchor = data["full"]
        stages = {"full": anchor, "window72": data["window72"]}
        if frames > BLOCK:
            for key in ("full", "window72"):
                stages[key + "-restart"] = np.concatenate([data[key][:BLOCK * SAMPLES], data[key + "-restart"]])
        rows.append({"traceSHA256": item["traceSHA256"], "rawSHA256": hashes, "frames": frames, **metrics,
                     "cepstrum8192": {k: cepstrum(y, anchor, 8192) for k, y in stages.items()}})
    return rows
