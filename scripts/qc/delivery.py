"""Local cues for delivery contrasts. Neither an accent classifier nor a quality gate."""
from __future__ import annotations

import math
import unicodedata

import numpy as np

from qc import acoustics, assessment, phones, pitch, speech_support

STEP = 0.01
UNAVAILABLE = "NOT_ASSESSED"


def _valid(condition: bool) -> None:
    if not condition:
        raise ValueError("invalid delivery control")


def contour(track: pitch.Track, start: float, stop: float) -> dict:
    """Describe the pitch movement in a known interval without guessing timing or lexical tone."""
    _valid(assessment.finite(start) and assessment.finite(stop) and 0 <= start < stop
           and math.isfinite(track.hop) and track.hop > 0 and track.f0.ndim == 1)
    start_i, end_i = math.ceil(start / track.hop - 1e-8), math.ceil(stop / track.hop - 1e-8)
    values = track.semitones[start_i:end_i]
    valid = values[np.isfinite(values)]
    out = {"shape": UNAVAILABLE, "frames": end_i - start_i, "usable": int(valid.size)}
    if len(values) != out["frames"] or len(values) < 9 or valid.size < .65 * len(values):
        return out
    thirds = np.array_split(values, 3)
    if any(np.isfinite(part).sum() * 2 < len(part) for part in thirds):
        return out
    a, b, c = [float(np.nanmedian(part)) for part in thirds]
    rise, fall = c - a, a - c
    spread = float(np.ptp(np.percentile(valid, [10, 90])))
    if spread < 1.0:
        shape = "level"
    elif min(a, c) - b >= 1.25:
        shape = "dip"
    elif b - max(a, c) >= 1.25:
        shape = "peak"
    elif rise >= 1.5 and a - .5 <= b <= c + .5:
        shape = "rise"
    elif fall >= 1.5 and c - .5 <= b <= a + .5:
        shape = "fall"
    else:
        shape = UNAVAILABLE
    return out | {"shape": shape, "registerST": round(float(np.median(valid)), 4),
                  "spreadST": round(spread, 4), "changeST": round(rise, 4)}


def supported_pitch(samples: np.ndarray, rate: int, outputs: dict) -> tuple[pitch.Track, dict]:
    """Require two trained trackers, retain independent periodicity disagreements and the actual denominator."""
    _valid(rate in (16_000, 24_000) and samples.ndim == 1 and np.isfinite(samples).all().item())
    seconds = len(samples) / rate
    _valid(.16 <= seconds <= 240)
    tracks = []
    for key in ("pitchA", "pitchB"):
        raw = outputs[key]
        _valid(raw.get("truncated", False) is False)
        t = pitch.as_track(raw)
        _valid(.001 <= t.hop <= .05 and t.f0.ndim == 1 and abs(len(t.f0) * t.hop - seconds) <= .12)
        tracks.append(t)
    frames = int(math.ceil(seconds / STEP - 1e-8))
    both = pitch.agreeing_frames(*tracks, hop=STEP)
    agreed = pitch.resample_track(both.consensus, STEP, frames)
    witness = acoustics.analyze(samples, rate)["pitchWitness"]
    source = pitch.as_track(witness)
    grid = np.arange(frames) * STEP
    offset = np.rint((grid - witness["startSeconds"]) / source.hop).astype(int)
    valid = (offset >= 0) & (offset < len(source.f0))
    third = np.full(frames, np.nan)
    third[valid] = source.f0[offset[valid]]
    error = np.abs(pitch.hz_to_semitones(third) - pitch.hz_to_semitones(agreed))
    supported = np.where(error <= .50, agreed, np.nan)
    return pitch.Track(STEP, supported), {
        "frames": frames, "pair": int(np.isfinite(agreed).sum()), "pairOctaves": int(both.octave.sum()),
        "witnessOctaves": int((np.abs(error - 12) <= 1).sum()), "supported": int(np.isfinite(supported).sum())}


def local_density(events: list[float], seconds: float, width: float = 1.) -> dict:
    """Measure localized packing on a fixed time grid. Keep quiet windows in the denominator."""
    _valid(assessment.finite(seconds) and assessment.finite(width) and 0 < seconds <= 3600
           and .2 <= width <= 10 and len(events) <= 100_000
           and all(assessment.finite(t) and 0 <= t < seconds for t in events)
           and all(a < b for a, b in zip(events, events[1:])))
    if seconds < 2 * width or len(events) < 4:
        return {"available": False}
    starts = np.unique(np.r_[np.arange(0., seconds - width, width / 4), seconds - width])
    counts = np.searchsorted(events, starts + width) - np.searchsorted(events, starts)
    index = int(np.argmax(counts))
    return {"available": True, "events": len(events), "windows": int(len(starts)),
            "elapsedRate": round(len(events) / seconds, 6), "fastestRate": float(counts[index] / width),
            "slowestRate": float(np.min(counts) / width), "medianRate": float(np.median(counts) / width),
            "peakStart": float(starts[index]), "width": width}


def packing(track: dict, seconds: float) -> dict:
    """Vowel-bearing CTC events are proxies. A diphthong or adjacent vowels can change the count."""
    if speech_support.track(track, seconds) is None:
        return {"available": False}
    centers = [(p["start"] + p["end"]) / 2 for p in track["phones"]
               if any(c in phones.VOWELS for c in unicodedata.normalize("NFD", p["phone"]))]
    return local_density(centers, seconds)


def contrast(heard: list[str], targets: list[list[str]], alternatives: list[list[str]],
             inventory: set[str]) -> str:
    """An aligned raw IPA contrast. Keep stress, rhotics, length and tone. Never fill invisible distinctions."""
    def key(tokens: list[str]) -> str:
        _valid(0 < len(tokens) <= 256 and all(isinstance(v, str) and 0 < len(v) <= 64 for v in tokens))
        return unicodedata.normalize("NFD", "".join(tokens))

    _valid(0 < len(targets) <= 16 and 0 < len(alternatives) <= 16)
    positive, negative = {key(v) for v in targets}, {key(v) for v in alternatives}
    _valid(positive.isdisjoint(negative))
    legal = {unicodedata.normalize("NFD", unit) for unit in inventory if unit and not unit.startswith("<")}
    sizes = sorted({len(unit) for unit in legal})

    def representable(value: str) -> bool:
        offsets = {0}
        for i in range(len(value)):
            if i in offsets:
                offsets.update(i + size for size in sizes if i + size <= len(value) and value[i:i + size] in legal)
        return len(value) in offsets

    if not heard or not all(representable(v) for v in positive | negative):
        return UNAVAILABLE
    observed = key(heard)
    return "target" if observed in positive else "alternative" if observed in negative else UNAVAILABLE
