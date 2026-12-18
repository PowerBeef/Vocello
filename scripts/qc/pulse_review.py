"""Secondary evidence for short waveform alerts. Never suppress the original checks."""
from __future__ import annotations

import numpy as np

from qc import brief_defects
from qc.impulses import RATE


def _repeats(x: np.ndarray, a: int, b: int) -> bool:
    """Look for matching cycles on both sides, allowing 60–400 Hz at 24 kHz."""
    length = b - a
    # Disjoint windows only. A shared part of the event cannot confirm it.
    first = max(length, RATE // 400)
    last = min(a, len(x) - b, RATE // 60)
    if last < first:
        return False
    lags = np.arange(first, last + 1)
    frames = np.lib.stride_tricks.sliding_window_view(x, length)
    target = x[a:b]

    def matches(other: np.ndarray, template: np.ndarray) -> np.ndarray:
        # A gain-aware similarity score avoids matching a weak background
        # oscillation to a much louder pulse. Include fine temporal detail.
        numerator = 2 * np.sum(other * template, axis=1)
        denominator = np.sum(other ** 2, axis=1) + np.sum(template ** 2)
        return numerator >= .65 * denominator + 1.e-12

    supported = np.ones(len(lags), dtype=bool)
    for offsets in (a - lags, a + lags):
        adjacent = frames[offsets]
        supported &= matches(adjacent, target)
        supported &= matches(np.diff(adjacent), np.diff(target))
    return bool(supported.any())


def _burst_label(x: np.ndarray, a: int, b: int) -> str:
    """Do not discard an entire voiced region. Test only the candidate itself."""
    if _repeats(x, a, b):
        return "recurrent"
    power = np.abs(np.fft.rfft(x[a:b] * np.hanning(b - a))) ** 2
    total = float(power.sum())
    if total <= 0:
        return "unresolved"
    upper = float(power[np.fft.rfftfreq(b - a, 1 / RATE) >= 9000].sum())
    flatness = float(np.exp(np.log(power + 1.e-20).mean()) / power.mean())
    if upper < .02 * total or flatness < .15:
        return "limitedSpectrum"
    return "broadband"


def burst_review(samples: np.ndarray, rate: int) -> list[tuple[int, int, str]]:
    """Return all baseline intervals with the reason for their review priority."""
    x = brief_defects._mono(samples, rate)
    return [(a, b, _burst_label(x, a, b)) for a, b in brief_defects.bursts(x, rate)]


def _runs(mask: np.ndarray, minimum: int) -> list[tuple[int, int]]:
    edges = np.diff(mask.view(np.int8), prepend=0, append=0)
    start, end = np.flatnonzero(edges == 1), np.flatnonzero(edges == -1)
    ok = ((end - start >= minimum) & (end - start <= 144)
          & (start >= 48) & (end <= len(mask) - 48))
    return [(int(i), int(j)) for i, j in zip(start[ok], end[ok], strict=True)]


def _edge(side: np.ndarray, floor: float) -> bool:
    """Require two-sided local contrast. Near a zero crossing a small
    fraction of a loud cycle can still be well above the noise floor."""
    rms = float(np.sqrt(np.mean(side ** 2)))
    immediate = float(np.sqrt(np.mean(side[:6] ** 2)))
    # Ordinary closures can sit just below the quiet threshold.
    # For a nonzero floor demand a strong contrast at both edges.
    contrast = max(.0015, 8 * floor) if floor else .00035
    return (rms >= max(.0012, 6 * floor)
            and immediate >= max(contrast, min(.15 * rms, .003))
            and np.max(np.abs(side[:3])) >= max(.00025, 4 * floor))


def dropouts(samples: np.ndarray, rate: int) -> list[tuple[int, int]]:
    """Check exact digital gaps separately from low-level acoustic closures."""
    x = brief_defects._mono(samples, rate)
    found = []
    # A run of exact zeros is stronger evidence than merely quiet
    # samples. Require at least 0.75 ms for the latter and prefer the
    # exact core when natural quiet samples extend either boundary.
    for digital, runs in ((True, _runs(x == 0, 10)), (False, _runs(np.abs(x) <= .0005, 18))):
        for a, b in runs:
            if not digital and any(a < j and b > i for i, j in found):
                continue
            floor = float(np.sqrt(np.mean(x[a:b] ** 2)))
            if _edge(x[a - 48:a][::-1], floor) and _edge(x[b:b + 48], floor):
                found.append((a, b))
    return sorted(found)
