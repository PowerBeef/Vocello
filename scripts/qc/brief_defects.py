"""Local waveform diagnostics for 24 kHz mono audio. These observations never gate."""
from __future__ import annotations

import numpy as np

from qc.impulses import RATE

_HOP = 6  # quarter millisecond
_FLANK = 16  # four milliseconds per side


def _mono(samples: np.ndarray, rate: int) -> np.ndarray:
    if (rate != RATE or samples.ndim != 1 or samples.dtype.kind != "f" or len(samples) < RATE // 50
            or not np.isfinite(samples).all() or np.any(np.abs(samples) > 1)):
        raise ValueError("expected at least 20 ms of normalized 24 kHz mono audio")
    return samples.astype(float, copy=False)


def bursts(samples: np.ndarray, rate: int) -> list[tuple[int, int]]:
    """Find brief broadband excesses relative to both flanks. Return half-open intervals."""
    x = _mono(samples, rate)
    n = (len(x) - 2) // _HOP * _HOP
    a, b, c = x[:n], x[1:n + 1], x[2:n + 2]
    # Overlapping low, middle and high bands, each normalized for white
    # noise. A sharp but sustained fricative raises its own local floor.
    bands = ((a + 2 * b + c) ** 2 / 6, (a - c) ** 2 / 2, (a - 2 * b + c) ** 2 / 6)
    blocks = np.stack([t.reshape(-1, _HOP).mean(axis=1) for t in bands], axis=1)
    power = np.vstack((np.zeros(3), np.cumsum(blocks, axis=0)))
    hits = []
    for width in (2, 4, 8, 16, 24):
        edge = _FLANK + 1  # leave one block between test and background
        count = len(power) - 2 * edge - width

        def mean(offset: int, span: int) -> np.ndarray:
            return (power[offset + span:offset + span + count] - power[offset:offset + count]) / span

        left = mean(0, _FLANK)
        right = mean(width + edge + 1, _FLANK)
        ratios = mean(edge, width) / (.006 ** 2 + np.maximum(left, right))
        # One band may already contain most of a vowel or fricative.
        # Require excess in at least two band measurements.
        _, middle, strongest = np.sort(ratios, axis=1).T
        score = middle * strongest
        for k in np.flatnonzero((middle > 3) & (score > 144)):
            start = int(k + edge) * _HOP + 1
            end = start + width * _HOP
            # A two-sample pulse can affect four adjacent filter outputs.
            # Require support outside that strongest four-sample interval.
            band = int(np.argmax(ratios[k]))
            energy = bands[band][start - 1:end - 1]
            total = np.sum(energy)
            peak = np.max(np.convolve(energy, np.ones(4), mode="valid"))
            if total - peak >= .2 * total and np.mean(x[start:end] ** 2) >= .035 ** 2:
                hits.append((float(score[k]), start, end))
    selected = []
    for _, start, end in sorted(hits, reverse=True):
        if not any(start < b and end > a for a, b in selected):
            selected.append((start, end))
    return sorted(selected)


def micro_dropouts(samples: np.ndarray, rate: int) -> list[tuple[int, int]]:
    """Abrupt quiet runs embedded in active audio, including a small quantization floor."""
    x = _mono(samples, rate)
    quiet = np.abs(x) <= .0005
    edges = np.diff(quiet.view(np.int8), prepend=0, append=0)
    starts, ends = np.flatnonzero(edges == 1), np.flatnonzero(edges == -1)
    # Allow one or two neighboring near-zero samples at a boundary.
    span = RATE // 1000
    eligible = ((starts >= span) & (ends <= len(x) - span)
                & (ends - starts >= 10) & (ends - starts <= 144))

    def abrupt(segment: np.ndarray) -> bool:
        # Nearest samples first. Reject a fade, quiet closure or long pause.
        power = segment ** 2
        level = np.mean(power)
        return bool(level >= .003 ** 2 and np.mean(power[:6]) >= .08 * level
                    and np.max(power[:3]) >= .0015 ** 2)

    return [(int(a), int(b)) for a, b in zip(starts[eligible], ends[eligible], strict=True)
            if abrupt(x[a - span:a][::-1]) and abrupt(x[b:b + span])]
