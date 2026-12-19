"""Offline localization of limiter corrections and pauses on verified 24 kHz recordings."""
from __future__ import annotations

import numpy as np

from lib import audio_qc
from qc import impulse_controls as impulse
from qc.impulses import RATE
from qc.speech_cache import check


def _pauses(x: np.ndarray) -> dict:
    # Keep the time ranges, so a split run cannot be mistaken for a new silence.
    quiet = np.abs(x) < audio_qc.FASTQC["silenceFloor"]
    edges = np.diff(np.r_[0, quiet, 0])
    spans = [(int(a), int(b)) for a, b in zip(np.flatnonzero(edges == 1), np.flatnonzero(edges == -1), strict=True)
             if a > 0 and b < len(x)]
    longest = max(spans, key=lambda pair: pair[1] - pair[0], default=None)
    minimum = audio_qc.FASTQC["cadencePauseMS"]["short"]
    return {"longest": longest, "ranges": [(a, b) for a, b in spans if audio_qc._ms(b - a, RATE) >= minimum]}


def localize(raw: np.ndarray, limited: np.ndarray, marked: np.ndarray, joins: list[int]) -> dict:
    """Use only below-ceiling decoder floats and their two registered PCM16 stages.

    A correction can constrain the next sample even when the original neighbors
    were close. A sharp raw edge may also be masked by a prior correction.
    """
    check(raw.dtype == np.float32 and raw.ndim == 1 and len(raw) > 1 and
          all(x.shape == raw.shape and np.isfinite(x).all() for x in (raw, limited, marked)) and
          all(type(j) is int and 0 < j < len(raw) for j in joins) and joins == sorted(set(joins)))
    check(np.max(np.abs(raw)) < audio_qc.FASTQC["ceiling"] and np.max(np.abs(marked)) <= 1)
    qc = audio_qc.fast_qc(raw, slew_positions=True, signal=False)
    step = np.float32(audio_qc.FASTQC["maxSingleSampleStep"])
    jumps = np.abs(np.diff(raw))
    direct = np.flatnonzero(jumps > step) + 1
    constrained = np.array(qc["slewLimitedSampleIndices"], dtype=int)
    # Fast QC's offline mirror computes in float64. Verify every inferred
    # location against the float32 stream recurrence and the saved PCM16.
    output = raw.copy()
    for i in constrained:
        output[i] = output[i - 1] + np.copysign(step, raw[i] - output[i - 1])
    actual = np.flatnonzero(np.abs(raw[1:] - output[:-1]) > step) + 1
    check(np.array_equal(actual, constrained) and np.array_equal(impulse._pcm16(output), limited))
    gap = audio_qc.FASTQC["clickEventGapSamples"]
    cuts = np.flatnonzero(np.diff(constrained) > gap) + 1
    clusters = []
    for group in np.split(constrained, cuts):
        if not group.size:
            continue
        start, end = int(group[0]), int(group[-1]) + 1
        distance = min((max(start - j, j - end + 1, 0) for j in joins), default=None)
        count = int((jumps[group - 1] > step).sum())
        clusters.append({"start": start, "end": end, "direct": count, "carry": len(group) - count,
                         "joinDistance": distance, "peakStep": float(jumps[start - 1:end - 1].max())})
    check(len(clusters) == qc["clickEventCount"])
    stages = {"decoder": raw, "rounded": impulse._pcm16(raw), "limited": limited, "marked": marked}
    return {"clusters": clusters, "rawSteps": len(direct), "constrained": len(constrained),
            "unconstrainedSteps": int(np.setdiff1d(direct, constrained).size),
            "pauses": {name: _pauses(x) for name, x in stages.items()}, "neverGates": True}
