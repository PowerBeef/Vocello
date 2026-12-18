"""Supplementary short-event evidence on native PCM. Preserve every earlier alert."""
from __future__ import annotations

import numpy as np

from qc import brief_defects, impulses, pulse_review


def _distributed(power: np.ndarray) -> bool:
    """A one- or two-sample click cannot explain most of the event."""
    total = float(power.sum())
    peak = float(np.convolve(power, np.ones(4), mode="valid").max())
    return total - peak >= .16 * total


def short_noise(samples: np.ndarray, rate: int) -> list[tuple[int, int]]:
    """Find local bursts of unpredictable energy without a short-window FFT cutoff."""
    x = brief_defects._mono(samples, rate)
    residual = impulses._errors(x)
    energy = np.cumsum(np.r_[0., residual ** 2])
    candidates = []
    # Leave one predictor order clear on both sides. Use the louder
    # 3 ms flank so an ordinary change of level cannot suffice.
    for width in (10, 14, 18, 22):
        a = np.arange(84, len(x) - 84 - width + 1, 2)
        b = a + width
        floor = np.maximum(energy[a - 12] - energy[a - 84], energy[b + 84] - energy[b + 12]) / 72
        ratio = (energy[b] - energy[a]) / width / (.012 ** 2 + floor)
        for i in np.flatnonzero(ratio >= 32):
            # Rank by excess energy to avoid returning only a peak
            # within a longer burst or extending it into quiet flanks.
            candidates.append((float((ratio[i] - 16) * width), int(a[i]), int(b[i])))
    selected = []
    for _, start, end in sorted(candidates, reverse=True):
        if any(start < right and end > left for left, right in selected):
            continue
        # A click can leave predictor sidelobes just outside the click
        # itself. Do not localize a sidelobe as a second defect.
        local_peak = np.max(np.abs(residual[start - 12:end + 12]))
        if (np.max(np.abs(residual[start:end])) < .6 * local_peak
                or np.max(np.abs(x[start:end])) < .5 * np.max(np.abs(x[start - 12:end + 12]))):
            continue
        power = x[start:end] ** 2
        if (power.mean() >= .04 ** 2 and _distributed(power)
                and _distributed(residual[start:end] ** 2) and not pulse_review._repeats(x, start, end)):
            selected.append((start, end))
    return sorted(selected)


def quiet_gaps(samples: np.ndarray, rate: int) -> list[tuple[int, int]]:
    """Distinguish digital zeros from longer, noise-like low-level runs."""
    x = brief_defects._mono(samples, rate)
    found = []
    # Prefer an exact core. The two quiet masks allow for different
    # residual levels without extending an event into the whole stop.
    for cutoff in (0., .000125, .0005):
        for a, b in pulse_review._runs(np.abs(x) <= cutoff, 24 if cutoff else 10):
            floor = float(np.sqrt(np.mean(x[a:b] ** 2)))
            if cutoff and (floor < 1.e-6 or np.mean(np.diff(x[a:b]) ** 2) < floor ** 2):
                continue
            sides = np.stack((x[a - 24:a][::-1], x[b:b + 24]))
            rms = np.sqrt(np.mean(sides ** 2, axis=1))
            edge = np.sqrt(np.mean(sides[:, :6] ** 2, axis=1))
            if np.all((rms >= max(.00012, 4 * floor)) & (edge >= np.maximum(.2 * rms, max(.00008, 3 * floor)))):
                if not any(a < right and b > left for left, right in found):
                    found.append((a, b))
    return sorted(found)
