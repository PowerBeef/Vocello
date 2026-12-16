"""Blind repetition witnesses for offline review. Repetition can be intentional."""
from __future__ import annotations

from collections import Counter

import numpy as np

import quality_screen as screen
from qc import text_coverage
from qc.speech_cache import check

# Compare time-varying spectral shape over 1.2 s. Scaling is fixed in advance.
HOP = .02
LENGTHS = (51, 59, 67)
STANDARD = 59
MAX_SECONDS = 45.


def _spectrum(samples: np.ndarray, rate: int) -> tuple[np.ndarray, np.ndarray]:
    """Log spectral shape in fixed bands, with a separate level witness."""
    hop = int(HOP * rate)
    frames = np.lib.stride_tricks.sliding_window_view(samples, 2 * hop)[::hop]
    energy = np.mean(frames * frames, axis=1)
    magnitudes = np.abs(np.fft.rfft(frames * np.hanning(2 * hop), axis=-1))
    cuts = np.unique(np.rint(np.geomspace(3, 281, 25)).astype(int))
    bands = np.add.reduceat(magnitudes * magnitudes, cuts, axis=1)[:, :-1]
    shape = np.log1p(1000. * bands / (bands.sum(axis=1, keepdims=True) + 1e-12))
    shape -= shape.mean(axis=1, keepdims=True)
    return shape.astype("f"), energy


def _windows(shape: np.ndarray, energy: np.ndarray, width: int) -> tuple[np.ndarray, np.ndarray]:
    """Drop the DC component. Static vowels, room tone and silent windows cannot earn a perfect score."""
    frames = np.arange(width, dtype="f") + .5
    cosines = np.cos(np.pi * frames[:, None] * np.arange(1, 10, dtype="f") / width)
    audible = energy > max(float(np.percentile(energy, 90)) * .003, 1e-8)
    starts = np.flatnonzero(np.mean(np.lib.stride_tricks.sliding_window_view(audible, width), axis=1) >= .70)
    # Advance two hops. A target patch may begin on any of the registered durations.
    starts = starts[::2]
    batches = np.lib.stride_tricks.sliding_window_view(shape, width, axis=0)[starts]
    weights = (batches @ cosines).reshape(len(starts), shape.shape[1] * cosines.shape[1])
    lengths = np.linalg.norm(weights, axis=1)
    supported = lengths >= width * .12
    return starts[supported], weights[supported] / lengths[supported, None]


def acoustic(samples: np.ndarray, rate: int, *, cut: float | None = None) -> dict | None:
    """Two disjoint patches. In a paired control require one patch on each side of the join."""
    check(rate in (16000, 24000, 48000) and samples.ndim == 1 and bool(np.isfinite(samples).all()))
    if not 2.24 <= len(samples) / rate <= MAX_SECONDS:
        return None
    shape, levels = _spectrum(samples, rate)
    probes, vectors = _windows(shape, levels, STANDARD)
    if not len(probes):
        return None
    best = None
    for width in LENGTHS:
        starts, matrix = (probes, vectors) if width == STANDARD else _windows(shape, levels, width)
        if not len(starts):
            continue
        scores = vectors @ matrix.T
        # Analysis frames span two hops. No sample is shared by the two clips.
        before = (probes + STANDARD + 1)[:, None] <= starts[None, :]
        after = probes[:, None] >= (starts + width + 1)[None, :]
        if cut is not None:
            split = cut / HOP
            before &= ((probes + STANDARD + 1)[:, None] <= split) & (starts[None, :] >= split)
            after &= (probes[:, None] >= split) & ((starts + width + 1)[None, :] <= split)
        ok = before | after
        if not ok.any():
            continue
        scores[~ok] = -np.inf
        i, j = np.unravel_index(scores.argmax(), scores.shape)
        score = round(float(np.clip(scores[i, j], -1., 1.)), 5)
        if best is None or score > best["score"]:
            pair = sorted([(int(probes[i]), STANDARD), (int(starts[j]), width)])
            spans = [[round(k * HOP, 3), round((k + n + 1) * HOP, 3)] for k, n in pair]
            best = {"score": score, "spans": spans}
    return best


def _counts(units: list[str], width: int) -> Counter:
    """Only non-overlapping occurrences, including for periodic strings."""
    next_at: dict[tuple, int] = {}
    result = Counter()
    for start in range(len(units) - width + 1):
        part = tuple(units[start:start + width])
        if start >= next_at.get(part, 0):
            result[part] += 1
            next_at[part] = start + width
    return result


def repeated(script: list[str], heard: list[list[str]], minimum: int) -> dict | None:
    """Longest shared excess phrase, capped at four times the minimum. Emit lengths only."""
    if len(heard) != 2 or not script or not all(heard) or max(map(len, [script, *heard])) > text_coverage.MAX_UNITS:
        return None
    check(minimum > 0)
    for width in range(min(min(map(len, heard)) // 2, 4 * minimum), minimum - 1, -1):
        a, b = [_counts(words, width) for words in heard]
        counts = _counts(script, width)
        extras = [min(n, b[part]) - max(1, counts[part]) for part, n in a.items() if n > 1 and b[part] > 1]
        if extras and max(extras) > 0:
            return {"width": width, "extra": max(extras)}
    return {"width": 0, "extra": 0}


def lexical(row: dict, seconds: float, asrs: dict) -> dict | None:
    lang = row["language"]
    expected = screen.normalized_units(row["text"], lang)
    heard = [screen.normalized_units(asrs[k]["text"], lang) for k in ("asrA", "asrB")
             if k in asrs and text_coverage.usable(asrs[k], seconds)]
    return repeated(expected, heard, 6 if lang in screen.CHARACTER_LANGUAGES else 3)
