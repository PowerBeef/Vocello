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


def subharmonics(samples: np.ndarray, rate: int, track: pitch.Track) -> np.ndarray:
    """Flag stationary frames with a coherent comb at half the proposed frequency.

    Return uncertain support, never move a measured pitch down an octave.
    Require spectral peaks above the local floor on multiple odd multiples,
    including the candidate fundamental. No inference on consonants or missing tracks.
    """
    _valid(rate in (16_000, 24_000) and samples.ndim == 1 and np.isfinite(samples).all().item()
           and track.hop == STEP and abs(len(track.f0) * STEP - len(samples) / rate) < .02)
    samples_per_hop = rate // 100
    half = 6 * samples_per_hop
    taper = np.hanning(2 * half)
    size = 1 << (len(taper) - 1).bit_length()
    flags = np.zeros(len(track.f0), dtype=bool)
    for i in range(6, len(flags) - 6, 4):
        region = track.f0[i - 4:i + 5]
        active = region[np.isfinite(region)]
        if len(active) < 7:
            continue
        f0 = float(np.median(active))
        if not 120 <= f0 <= 800 or np.ptp(active) > f0 * .04:
            continue
        center = i * samples_per_hop
        spectrum = np.abs(np.fft.rfft(samples[center - half:center + half] * taper, n=size))
        hz = f0 * size / rate
        carrier = float(np.max(spectrum[round(.92 * hz):round(1.08 * hz) + 1]))
        if carrier < 1e-5:
            continue
        votes = 0
        for n in (.5, 1.5, 2.5, 3.5, 4.5):
            middle = int(round(hz * n))
            width = max(1, int(round(.055 * hz)))
            side = int(round(.20 * hz))
            peak = np.max(spectrum[middle - width:middle + width + 1])
            floor = np.median(np.r_[spectrum[middle - side:middle - 2 * width],
                                    spectrum[middle + 2 * width + 1:middle + side + 1]])
            if peak > max(.003 * carrier, 6 * floor):
                votes += 1
            elif n == .5:
                break
        if votes >= 3:
            flags[i - 4:i + 5] = True
    return flags & track.voiced


def pace(first: dict, second: dict, a: float, b: float) -> dict:
    """Estimate local timing shifts from unambiguous matching phone onsets.

    Compare independent recordings of the same words. Remove uniform speed
    from the displacement calculation, but also report the global rate ratio.
    """
    from qc import text_coverage

    _valid(assessment.finite(a) and assessment.finite(b) and 0 < a <= 240 and 0 < b <= 240)
    empty = {"status": UNAVAILABLE}
    if not speech_support.track(first, a) or not speech_support.track(second, b):
        return empty
    x, y = first["phones"], second["phones"]
    try:
        alignment = text_coverage.Alignment([t["phone"] for t in x], [t["phone"] for t in y])
    except ValueError:
        return empty
    anchors = []
    for i, flags in enumerate(alignment.options):
        if flags != text_coverage.MATCH:
            continue
        columns = [j for j in alignment.columns[i + 1] if alignment.edges[i + 1][j] & text_coverage.MATCH]
        if len(columns) == 1:
            t = x[i]["start"] / a
            u = y[columns[0] - 1]["start"] / b
            anchors.append((t, u))
    out = {"matched": len(anchors), "source": len(x), "other": len(y), "globalRateRatio": round(a / b, 5)}
    if len(anchors) < max(12, .35 * len(x), .35 * len(y)):
        return out | empty
    changes = []
    for left in (.15, .4, .65):
        offsets = [u - t for t, u in anchors if left <= t < left + .2]
        if len(offsets) < 3:
            return out | empty
        changes.append(round(float(np.median(offsets)), 5))
    return out | {"status": "observed", "normalizedShifts": changes,
                  "peakDisplacementSeconds": round(max(map(abs, changes)) * b, 4)}
