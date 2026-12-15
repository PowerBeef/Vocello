"""Development-only support for terminal text loss. No changes to QC scoring."""

from __future__ import annotations

import math
from typing import Any

import numpy as np

from qc import features, text_coverage

HOP = 0.02
FLOORS = (-60, -55, -50, -45)
# Deliberately exploratory. No cut is calibrated on independent human labels.
SCREEN = {"minimumTailSeconds": 4.0, "minimumUnmatched": 8, "terminalFraction": 0.5,
          "lowWindowPhoneFraction": 0.10, "relativeFloorDB": 25.0}


def track(output: dict, duration: float) -> dict | None:
    """Do not mistake a capped, missing or corrupt decoder track for silence."""
    if not isinstance(output, dict) or output.get("truncated", False) is not False:
        return None
    frames, hop = output.get("frames"), output.get("frameSeconds")
    rows = output.get("phones")
    if (type(frames) is not int or frames <= 0 or not text_coverage.valid_time(hop) or not 0 < hop <= 0.1
            or not isinstance(rows, list) or not rows or abs(duration - frames * hop) > 0.12):
        return None
    previous = 0.0
    for row in rows:
        if (not isinstance(row, dict) or not isinstance(row.get("phone"), str) or not row["phone"].strip()
                or not all(text_coverage.valid_time(row.get(k)) for k in ("start", "end"))
                or not previous <= row["start"] < row["end"] <= min(duration, frames * hop) + 0.001):
            return None
        previous = row["end"]
    return {"decoderSeconds": round(frames * hop, 4), "lastEnd": previous,
            "tailSeconds": round(max(0, duration - previous), 4), "phones": len(rows)}


def _longest(levels: np.ndarray, threshold: float, planned: np.ndarray, seconds: float) -> dict:
    # A planned join breaks a run and never creates a new interior gap.
    below = (levels < threshold) & ~planned
    changes = np.diff(np.r_[0, below.astype(int), 0])
    best, interior = (0, 0), (0, 0)
    for start, end in zip(np.flatnonzero(changes == 1), np.flatnonzero(changes == -1), strict=True):
        length = end - start
        if length > best[1] - best[0]:
            best = (start, end)
        if (start and end < len(levels) and not planned[start - 1] and not planned[end]
                and length > interior[1] - interior[0]):
            interior = (start, end)
    def span(pair) -> dict:
        start, end = pair
        return {"seconds": round(min(end * HOP, seconds) - start * HOP, 4),
                "start": round(start * HOP, 4) if end else None}
    return {"any": span(best), "interior": span(interior)}


def _speaker(output: dict, support: np.ndarray | None, seconds: float) -> dict | None:
    windows = output.get("windows")
    if not isinstance(windows, list) or not windows:
        return None
    external = output.get("reference") is not None
    anchor = output.get("reference") if external else output.get("whole")
    observations = []
    previous = 0.0
    for window in windows:
        if (not isinstance(window, dict)
                or not all(text_coverage.valid_time(window.get(k)) for k in ("start", "end"))
                or not previous <= window["start"] < window["end"] <= seconds + 0.001):
            return None
        previous = window["start"]
        try:
            distance = features._cosine_distance(window.get("embedding"), anchor)
        except (TypeError, ValueError, OverflowError):
            return None
        if distance is None or not math.isfinite(distance):
            return None
        fraction = None
        if support is not None:
            region = support[math.floor(previous / HOP):math.ceil(window["end"] / HOP)]
            if region.size:
                fraction = round(float(region.mean()), 4)
        observations.append({"start": previous, "similarity": round(1 - distance, 5), "phoneFraction": fraction})
    supported = [v for v in observations if v["phoneFraction"] is not None
                 and v["phoneFraction"] >= SCREEN["lowWindowPhoneFraction"]]
    return {"anchor": "reference" if external else "whole", "windows": len(observations),
            "lowSupport": len(observations) - len(supported) if support is not None else None,
            "worst": min(observations, key=lambda v: v["similarity"]),
            "worstSupported": min(supported, key=lambda v: v["similarity"], default=None)}


def phone_mask(outputs: dict, bins: int) -> np.ndarray:
    """Union of two validated phone tracks. Either can support a quiet syllable."""
    support = np.zeros(bins, dtype=bool)
    for role in ("phones", "phonesB"):
        for row in outputs[role]["phones"]:
            support[math.floor(row["start"] / HOP):math.ceil(row["end"] / HOP)] = True
    return support


def acoustic(samples: np.ndarray, rate: int, outputs: dict,
             pauses: tuple[tuple[int, int], ...] = ()) -> dict:
    """20 ms RMS at native rate, masking inserted assembly frames before measuring gaps."""
    if (rate <= 0 or rate % 50 or samples.ndim != 1 or not samples.size or not np.isfinite(samples).all()):
        raise ValueError("invalid PCM for speech support")
    step, seconds = rate // 50, len(samples) / rate
    starts = np.arange(0, len(samples), step)
    powers = np.add.reduceat(np.square(samples, dtype=float), starts) / np.minimum(step, len(samples) - starts)
    levels = 10 * np.log10(np.maximum(powers, 1e-12))
    planned = np.zeros(len(levels), dtype=bool)
    for left, right in pauses:
        if not 0 <= left <= right <= len(samples):
            raise ValueError("invalid planned pause")
        if right > left:
            planned[left // step:(right + step - 1) // step] = True
    tracks = {role: track(outputs.get(role, {}), seconds) for role in ("phones", "phonesB")}
    support, median, relative = None, None, None
    if all(tracks.values()):
        support = phone_mask(outputs, len(levels))
        support &= ~planned
        if support.any():
            median = round(float(np.median(levels[support])), 3)
            relative = _longest(levels, median - SCREEN["relativeFloorDB"], planned, seconds)
    return {"durationSeconds": round(seconds, 5), "tracks": tracks,
            "phoneMedianDBFS": median, "relativeLowEnergy": relative,
            "lowEnergy": {str(db): _longest(levels, db, planned, seconds) for db in FLOORS},
            "speaker": _speaker(outputs.get("speaker", {}), support, seconds)}


def assess(text: str, language: str, samples: np.ndarray, rate: int, outputs: dict[str, Any],
           *, pauses: tuple[tuple[int, int], ...] = (), spans: dict[str, tuple[int, int]] | None = None) -> dict:
    sound = acoustic(samples, rate, outputs, pauses)
    content = text_coverage.compare(text, language, len(samples) / rate, outputs, extra=spans)
    review = ending(sound["tracks"], content["joint"] or {})
    return {"terminalReview": review, "content": content, "acoustics": sound}


def ending(tracks: dict, joint: dict) -> str:
    """Use the same two-family rule on a saved part or a verified assembled content range."""
    last = joint.get("lastSentence")
    terminal = joint.get("lastThree", last)
    review = "unavailable"
    if terminal and last and set(tracks) == {"phones", "phonesB"} and all(tracks.values()):
        text_loss = (terminal["unmatchedBoth"] >= SCREEN["minimumUnmatched"]
                     and all(s["unmatchedBoth"] >= s["units"] * SCREEN["terminalFraction"] for s in (terminal, last)))
        long_tail = all(v["tailSeconds"] >= SCREEN["minimumTailSeconds"] for v in tracks.values())
        review = "review" if text_loss and long_tail else "noTrigger"
    return review
