"""Diagnostic Mandarin boundary tone recovery on new utterances from a speaker-disjoint test group."""
from __future__ import annotations

from collections import Counter, defaultdict
from statistics import median

import numpy as np

from qc import delivery, features, korean_content, linguistics as lg, models, multimodal, phones, pitch
from qc import speech_support, store
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.tone-boundaries/1"
EXTRA = 8


def _probes(layout: store.Layout) -> tuple[list, str]:
    """Keep the original development recordings. Exclude every original script from the new test."""
    first = lg._chinese(layout)
    enrolled = {t["take"]["audioSHA256"] for t in first}
    retain = {r["speaker"] for r in first if r["half"] == "test"}
    result = [item for item in first if item["half"] == "development"]
    check(not retain.intersection(r["speaker"] for r in result))
    root, clips = lg._clips(layout, lg.CHINESE)
    labels = lg._readings(root)
    choices = defaultdict(list)
    used = {c["text"] for c in clips if c["wavSHA256"] in enrolled}
    check(len(used) == len(first))
    for c in clips:
        speaker = identity(c["speaker"])
        if speaker in retain and c["text"] not in used and c["wavSHA256"] not in enrolled:
            choices[speaker].append(c)
    for person in sorted(retain):
        count = 0
        for c in sorted(choices[person], key=lambda v: identity([SCHEMA, v["clipID"]])):
            if c["text"] in used:
                continue
            used.add(c["text"])
            syllables = lg._syllables(labels, c)
            result.append({"half": "test", "speaker": person, "take": lg._take(root, c), "syllables": syllables})
            count += 1
            if count == EXTRA:
                break
        check(count == EXTRA)
    check(len({r["take"]["audioSHA256"] for r in result}) == len(result))
    return result, identity(first)


def _region(heard: dict, position: int, size: int) -> tuple[int, int, int] | None:
    """Keep the region near the two vowel emissions and before any clear competing nucleus."""
    check(position in (0, -1))
    centers, neighbors = [], []
    for role in lg.PHONES:
        marks = [round((p["start"] + p["end"]) / (2 * delivery.STEP)) for p in heard[role]["phones"]
                 if any(char in phones.VOWELS for char in p["phone"])]
        if len(marks) < 2:
            return None
        anchor = marks[position]
        centers.append(anchor)
        nearby = [v for v in marks if abs(v - anchor) >= 12]
        if nearby:
            neighbors.append(nearby[position])
    if max(centers) - min(centers) > 8:
        return None
    middle = round(median(centers))
    start, stop = max(0, middle - 13), min(size, middle + 15)
    if neighbors:
        cut = round((middle + median(neighbors)) / 2)
        if position == 0:
            stop = min(stop, cut)
        else:
            start = max(start, cut)
    return (start, stop, middle) if start <= middle < stop else None


def _segment(curve: np.ndarray, witness: np.ndarray, region: tuple[int, int, int] | None) -> dict:
    """Use time thirds of one connected voiced region. Require independent periodicity support there."""
    if region is None:
        return {"missing": "anchor"}
    start, stop, anchor = region
    if np.isfinite(curve).sum() < 30:
        return {"missing": "baseline"}
    available = np.flatnonzero(np.isfinite(curve[start:stop])) + start
    islands = np.split(available, np.flatnonzero(np.diff(available) > 3) + 1)
    near = [part for part in islands if len(part) and np.min(np.abs(part - anchor)) <= 6]
    if not near:
        return {"missing": "unvoiced"}
    island = min(near, key=lambda p: (np.min(np.abs(p - anchor)), -len(p)))
    span = np.arange(island[0], island[-1] + 1)
    if len(island) < 8 or len(span) < 9 or len(island) / len(span) < .6:
        return {"missing": "short"}
    if np.isfinite(witness[island]).sum() < len(island) / 3:
        return {"missing": "witness"}
    thirds = [curve[i] for i in np.array_split(span, 3)]
    if min(int(np.isfinite(v).sum()) for v in thirds) < 2:
        return {"missing": "gap"}
    level = np.nanmedian(curve)
    return {"start": int(island[0]), "end": int(island[-1] + 1), "support": len(island),
            "values": [round(float(np.nanmedian(v) - level), 4) for v in thirds]}


def _measure(item: dict, cache: Cache) -> dict:
    take = item["take"]
    wave, rate = features.read_wav(take["audio"])
    duration = len(wave) / rate
    out = cache.read(take, duration, roles=lg.PITCH + lg.PHONES)
    check(all(k in out for k in lg.PITCH + lg.PHONES)
          and all(speech_support.track(out[k], duration) for k in lg.PHONES))
    supported, _ = delivery.supported_pitch(wave, rate, out)
    left, right = (pitch.as_track(out[k]) for k in lg.PITCH)
    agreed = pitch.agreeing_frames(left, right, hop=delivery.STEP)
    pair = pitch.resample_track(agreed.consensus, delivery.STEP, len(supported.f0))
    bad = delivery.subharmonics(wave, rate, supported)
    curve = np.where(bad, np.nan, pitch.hz_to_semitones(pair))
    witness = np.where(bad, np.nan, supported.semitones)
    result = {}
    for label, index in (("initial", 0), ("final", -1)):
        region = _region(out, index, len(curve))
        feature = _segment(curve, witness, region)
        result[label] = {"tone": item["syllables"][index][-1], "values": None, **feature}
    return {"half": item["half"], "speaker": item["speaker"], "audio": take["audioSHA256"], **result}


def _summary(boundary: str, data: list) -> dict:
    obs = [{"speaker": row["speaker"], "half": row["half"], **row[boundary]} for row in data]
    report = lg._tone_report(obs)
    test = [r for r in obs if r["half"] == "test" and r["tone"] in lg.TONES]
    table = report["testMatrix"]
    counts = {k: sum(row.get(other, 0) for other in lg.TONES) for k, row in table.items()}
    n = sum(counts.values())
    correct = sum(table[k].get(k, 0) for k in lg.TONES)
    recall = [table[k].get(k, 0) / count for k, count in counts.items() if count]
    return {**report, "testEligible": len(test), "assessed": n, "correct": correct,
            "balancedRecallAssessed": round(float(np.mean(recall)), 5) if len(recall) == 4 else None,
            "largestClassAssessed": max(counts.values()),
            "unavailable": dict(Counter(r.get("missing", "tieOrTemplate") for r in test if r["values"] is None)),
            "noDecisionWithContour": len(test) - n - sum(r["values"] is None for r in test)}


def analyze(layout: store.Layout, session: str, *, fill: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "tone-boundaries.json"
    check(path.resolve() == path.absolute() and (not fill or not folder.exists()))
    roles = lg.PITCH + lg.PHONES
    with locked(layout, operation="tone-boundaries" if fill else "cache-only") as head:
        cache = Cache(layout, ("asrA", "asrB") + roles)
        examples, first = _probes(layout)
        counts = {}
        if fill:
            verified = models.verify_models(layout, [cache.evaluators[k] for k in roles])
            check(bool(verified) and all(r["status"] == "ok" for r in verified))
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            counts = korean_content._evaluate(layout, cache, roles, [r["take"] for r in examples])
        rows = [_measure(r, cache) for r in examples]
        summary = {"neverGates": True, "examples": len(rows), "productionPronunciation": lg.MISSING,
                   "boundary": {name: _summary(name, rows) for name in ("initial", "final")}}
        analysis = {"schema": SCHEMA, "original": first, "inputs": identity(examples),
                    "cache": identity(cache.digests), "models": {k: cache.runners[k] for k in roles},
                    "rows": rows, "summary": summary}
        if fill:
            store.write_json_atomic(path, {"analysis": analysis, "commit": head, "counts": counts})
        else:
            check(identity(analysis) == identity(store.read_json(path)["analysis"]))
    return summary
