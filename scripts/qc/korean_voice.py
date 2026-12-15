"""Read-only speaker comparisons using the matched audio in two rejoined sections."""

from __future__ import annotations

from collections.abc import Sequence
import math

import numpy as np

from qc import features, speech_support, text_coverage
from qc.runners import _kit
from qc.speech_cache import check

RATE = 24_000
BIN = round(speech_support.HOP * RATE)
Track = tuple[int, dict]


def _distance(first: list, second: list) -> float:
    value = features._cosine_distance(first, second)
    if value is None or not math.isfinite(value):
        raise ValueError("invalid speaker vector")
    return value


def _windows(speaker: dict, frames: int) -> list[dict]:
    """Check the complete four-second grid, including the end-aligned last window."""
    windows = speaker["windows"]
    check(speaker.get("reference") is None and speaker["windowSeconds"] == 4 and speaker["hopSeconds"] == 1
          and isinstance(windows, list) and bool(windows))
    times = [(w["start"], w["end"]) for w in windows]
    # The runner resamples to 16 kHz. Its two supported paths round or ceil the frame count.
    size = frames * 16_000 / RATE
    check(all(text_coverage.valid_time(t) for pair in times for t in pair)
          and any(times == _kit.windows(n / 16_000, 4, 1) for n in {round(size), math.ceil(size)}))
    return windows


def _fraction(track: np.ndarray, frames: int, matched: int, start: int, stop: int) -> float:
    # Both copies have a common end. Count a partial leading bin as unsupported
    # if the fade or a 320-frame grid adjustment puts it outside the PCM match.
    left = start // BIN
    right = math.ceil(stop / BIN)
    valid = max(left, math.ceil((frames - matched) / BIN))
    return float(track[valid:right].sum()) / (right - left)


def compare(speaker: dict, assembly: dict, matched: list[int], tracks: Sequence[Track | None]) -> dict:
    """Use existing complete phone tracks only. Never infer a speaker from a quiet edge."""
    windows = _windows(speaker, assembly["outputFrameCount"])
    check(len(assembly["segments"]) == len(matched) == len(tracks) == 2)
    distances = [_distance(w["embedding"], speaker["whole"]) for w in windows]
    inside: set[int] = set()
    chosen: list[list[int]] = []
    counts = []
    offsets = []
    for i, (step, track, common) in enumerate(zip(assembly["segments"], tracks, matched, strict=True)):
        if track is None:
            return {"status": "unavailable", "reason": "phoneTracks"}
        frames, outputs = track
        lo, hi = (step["contentOutputRange"][k] for k in ("lowerBound", "upperBound"))
        check(0 < common <= min(frames, hi - lo))
        mask = speech_support.phone_mask(outputs, math.ceil(frames / BIN))
        eligible = []
        count = 0
        for index, window in enumerate(windows):
            start, stop = round(window["start"] * RATE), round(window["end"] * RATE)
            # Only the very last timestamp may round past the file by one native sample.
            stop = min(stop, assembly["outputFrameCount"])
            if start < lo or stop > hi:
                continue
            check(index not in inside)
            inside.add(index)
            count += 1
            fraction = _fraction(mask, frames, common, frames + start - hi, frames + stop - hi)
            if fraction >= speech_support.SCREEN["lowWindowPhoneFraction"]:
                eligible.append(index)
        if not eligible:
            return {"status": "unavailable", "reason": "insufficientSpeech", "section": i + 1}
        counts.append(count)
        chosen.append(eligible)
        gap = hi / RATE - windows[eligible[-1]]["end"] if i == 0 else windows[eligible[0]]["start"] - lo / RATE
        offsets.append(round(max(0., gap), 6))

    left, right = chosen
    means = [np.mean([windows[j]["embedding"] for j in ids], axis=0).tolist() for ids in chosen]
    supported = [distances[j] for j in left + right]
    farthest = max(distances)
    return {"status": "observed", "windows": len(windows), "within": counts,
            "supported": [len(left), len(right)], "offsetSeconds": offsets,
            "farthestTouchesPause": any(d == farthest and i not in inside for i, d in enumerate(distances)),
            "spread": max(supported) - min(supported),
            "acrossPause": _distance(windows[left[-1]]["embedding"], windows[right[0]]["embedding"]),
            "sectionCenters": _distance(*means)}
