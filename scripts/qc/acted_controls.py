"""Observational Italian delivery contrasts. Only paired alternatives, never listener judgments."""
from __future__ import annotations

from collections import Counter, defaultdict
from itertools import combinations

import numpy as np

from qc import delivery, features, linguistics as lg, store
from qc.speech_cache import Cache, check, identity

LABELS = ("happy", "sad", "neutral", "angry", "fearful", "disgusted", "surprised")
MISSING = "unavailable"
SCHEMA = "vocello.qc.acted/1"


def select(layout: store.Layout) -> list[dict]:
    """One complete matched set for each speaker. No selection on audio or pitch."""
    root, clips = lg._clips(layout, lg.ITALIAN)
    by_script = defaultdict(dict)
    for row in sorted(clips, key=lambda x: identity([SCHEMA, x["clipID"]])):
        by_script[(row["speaker"], row["text"])].setdefault(row["emotionCanonical"], row)
    seen, sets = set(), []
    for (speaker, text), group in sorted(by_script.items(), key=lambda x: identity([SCHEMA, x[0]])):
        if not speaker or speaker in seen or not set(LABELS) <= group.keys():
            continue
        seen.add(speaker)
        sets.append({"speaker": identity(speaker), "script": identity(text),
                     "takes": {label: lg._take(root, group[label]) for label in LABELS}})
    check(len(sets) == 17 and len({t["audioSHA256"] for item in sets for t in item["takes"].values()}) == len(sets) * 7)
    return sets


def _observe(take: dict, cache: Cache) -> list[float] | None:
    data, rate = features.read_wav(take["audio"])
    seconds = len(data) / rate
    cues = cache.read(take, seconds, roles=lg.PITCH)
    if not all(role in cues for role in lg.PITCH):
        return None
    track, _ = delivery.supported_pitch(data, rate, cues)
    active = track.voiced & ~delivery.subharmonics(data, rate, track)
    pitch = track.semitones[active]
    if len(pitch) < max(50, .15 * len(track.f0)):
        return None
    level = np.mean(data ** 2)
    if not level > 0.:
        return None
    values = [np.log(seconds), np.median(pitch), np.ptp(np.percentile(pitch, [10, 90])), 10 * np.log10(level)]
    check(bool(np.isfinite(values).all()))
    return [round(float(x), 5) for x in values]


def _margin(item: dict, a: str, b: str) -> np.ndarray | None:
    first, second = (item["measurements"][k] for k in (a, b))
    if first is None or second is None:
        return None
    result = np.asarray(first) - np.asarray(second)
    check(result.shape == (4,) and bool(np.isfinite(result).all()))
    return result


def _decision(margin: np.ndarray, model: np.ndarray) -> str:
    value = float(np.dot(margin, model))
    return "correct" if value > 1e-7 else "reversed" if value < -1e-7 else "tie"


def _compare(held: dict, rows: list[dict], a: str, b: str) -> dict:
    """Exclude every occurrence of both the held speaker and the held script before fitting."""
    dev = [d for r in rows if r["speaker"] != held["speaker"] and r["script"] != held["script"]
           and (d := _margin(r, a, b)) is not None]
    delta = _margin(held, a, b)
    if delta is None or len(dev) < 8:
        return {"withoutLevel": MISSING, "withLevel": MISSING, "eligibleTraining": len(dev)}
    data = np.asarray(dev)
    # Median direction, scaled by mean squared contrast including within-label spread.
    power = np.mean(data ** 2, axis=0)
    axis = np.divide(np.median(data, axis=0), power, out=np.zeros(4), where=power > 1e-8)
    outcome = _decision(delta, axis)
    shifted = [_decision(delta + np.array([0., 0., 0., db]), axis) for db in (-6., 6.)]
    return {"withoutLevel": _decision(delta[:3], axis[:3]), "withLevel": outcome,
            "sensitiveToGain": any(v != outcome for v in shifted), "eligibleTraining": len(dev)}


def _counts(trials: list[dict]) -> dict:
    return {"attempts": len(trials), "withoutLevel": dict(Counter(r["withoutLevel"] for r in trials)),
            "withLevel": dict(Counter(r["withLevel"] for r in trials)),
            "gainEvaluated": sum("sensitiveToGain" in r for r in trials),
            "gainChanges": sum(r.get("sensitiveToGain", False) for r in trials)}


def assess(groups: list[dict], cache: Cache) -> tuple[list, dict]:
    observations = [{"speaker": group["speaker"], "script": group["script"],
                     "measurements": {k: _observe(take, cache) for k, take in group["takes"].items()}}
                    for group in groups]
    blocks = {a + "-" + b: [_compare(held, observations, a, b) for held in observations]
              for a, b in combinations(LABELS, 2)}
    return observations, {"speakers": len(observations), "texts": len({r["script"] for r in observations}),
                          "pairs": {k: _counts(v) for k, v in blocks.items()},
                          "pooled": _counts([r for v in blocks.values() for r in v]),
                          "singleClipEmotion": "NOT_ASSESSED"}
