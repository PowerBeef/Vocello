"""How many decoder samples must move under a fixed step constraint? Offline only."""
from __future__ import annotations

import math

import numpy as np

from lib import audio_qc
from qc.speech_cache import check


def bounds(raw: np.ndarray) -> dict:
    """Relax the float32 step by two unit-scale ulps. Never apply a correction.

    A pair i < j can survive unchanged only if |x[j] - x[i]| <= step * (j-i).
    This is sufficient too. Interpolate between successive retained samples and
    extend the endpoints flat. The interpolant stays inside the original peaks.
    Only endpoints of conflicting pairs need consideration. All other samples
    can coexist with every feasible retained chain by the triangle inequality.
    """
    check(isinstance(raw, np.ndarray) and raw.dtype == np.float32 and raw.ndim == 1 and len(raw) > 1
          and bool(np.isfinite(raw).all()) and bool(np.max(np.abs(raw)) < audio_qc.FASTQC["ceiling"]))
    limit = float(np.float32(audio_qc.FASTQC["maxSingleSampleStep"])) + 2 * float(np.finfo(np.float32).eps)
    values = raw.astype(np.float64)
    reach = min(len(raw), math.ceil(float(np.ptp(values)) / limit))
    involved = np.zeros(len(raw), dtype=bool)
    excess = 0.0
    for distance in range(1, reach):
        gap = np.abs(values[distance:] - values[:-distance]) - distance * limit
        excess = max(excess, float(gap.max()))
        hits = gap > 0
        involved[:-distance] |= hits
        involved[distance:] |= hits
    indices = np.flatnonzero(involved).tolist()
    # best[k] retains the most compatible endpoints among indices[:k].
    # Any endpoint at least reach samples away is automatically compatible.
    best = [0]
    ending: list[int] = []
    for i, pos in enumerate(indices):
        previous = i - 1
        before = 0
        while previous >= 0 and pos - indices[previous] < reach:
            direct = pos - indices[previous]
            if abs(values[pos] - values[indices[previous]]) <= direct * limit:
                before = max(before, ending[previous])
            previous -= 1
        count = 1 + max(before, best[previous + 1])
        ending.append(count)
        best.append(max(best[-1], count))
    minimum = len(indices) - best[-1]
    return {"minimumChanges": minimum, "minimumPeakChange": excess / 2, "relaxedStep": limit,
            "aboveWarningFraction": minimum / len(raw) > audio_qc.FASTQC["clickWarnFraction"],
            "neverGates": True}
