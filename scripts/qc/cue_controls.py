"""Acoustic cues on pinned Mandarin readings and paired Italian performances. No accent classifier."""
from __future__ import annotations

from collections import Counter, defaultdict
from statistics import median

import numpy as np

from qc import acted_controls as acted, features, korean_content, linguistics as lg, models, multimodal
from qc import speech_support, store, tone_boundaries as bounds
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.cue-controls/1"
ONSET = {"phones": {"s", "sʰ", "ʂ", "ʂʰ"}, "phonesB": {"s", "ts", "tsh", "s.", "ts.", "ts.h"}}


def _pool(layout: store.Layout) -> list[dict]:
    """Reserve the remaining scripts of the existing speaker partition for a separate comparison."""
    original = lg._chinese(layout)
    extended, _ = bounds._probes(layout)
    exposures = {r["take"]["audioSHA256"]: "first" for r in original}
    exposures.update({r["take"]["audioSHA256"]: "boundary" for r in extended if r["half"] == "test"})
    assignments = {r["speaker"]: r["half"] for r in original}
    check(len(assignments) == 76 and len(exposures) == 1056)
    root, clips = lg._clips(layout, lg.CHINESE)
    labels = lg._readings(root)
    used = set()
    pool = []
    for row in sorted(clips, key=lambda v: (v["wavSHA256"] not in exposures, identity([SCHEMA, v["clipID"]]))):
        if row["text"] in used:
            continue
        used.add(row["text"])
        person = identity(row["speaker"])
        pool.append({"speaker": person, "half": assignments[person], "take": lg._take(root, row),
                     "syllables": lg._syllables(labels, row), "exposure": exposures.get(row["wavSHA256"], "other")})
    check(len(pool) == 1517 and exposures.keys() <= {r["take"]["audioSHA256"] for r in pool})
    return pool


def _center(samples: np.ndarray, rate: int, when: float) -> float | None:
    """Spectral centroid of high-frequency energy. Selection never uses the expected place of articulation."""
    width = round(.032 * rate)
    hz = np.fft.rfftfreq(width, 1 / rate)
    upper = (hz > 2000.) & (hz < min(9800., rate / 2))
    peak = result = 0.
    for time in when + np.arange(-6, 7) / 100:
        start = round(float(time) * rate) - width // 2
        if start < 0 or start + width > len(samples):
            continue
        signal = samples[start:start + width]
        if np.mean(signal ** 2) < 1e-6:
            continue
        power = np.abs(np.fft.rfft(np.hanning(width) * signal)) ** 2
        weight = float(power[upper].sum())
        if weight > max(peak, .3 * float(power.sum())):
            result = float(power[upper] @ hz[upper]) / weight
            peak = weight
    return round(result, 3) if peak else None


def _spectra(item: dict, cache: Cache) -> list[dict]:
    """Require both recognizers to locate the same count. Never use their s/sh decision as the feature."""
    take = item["take"]
    samples, rate = features.read_wav(take["audio"])
    check(rate == 24000)
    seconds = len(samples) / rate
    outputs = cache.read(take, seconds, roles=lg.PHONES)
    check(all(speech_support.track(outputs[key], seconds) for key in lg.PHONES))
    expected = [p for p in item["syllables"] if p.startswith(("z", "c", "s"))]
    centers = [[(p["start"] + p["end"]) / 2 for p in outputs[k]["phones"] if p["phone"] in ONSET[k]]
               for k in lg.PHONES]
    usable = all(len(v) == len(expected) for v in centers)
    records = []
    for i, syllable in enumerate(expected):
        hz = None
        if usable and abs(centers[0][i] - centers[1][i]) <= .08:
            hz = _center(samples, rate, median([v[i] for v in centers]))
        records.append({"class": int(syllable.startswith(("zh", "ch", "sh"))),
                        "fricative": syllable.startswith("s"), "hz": hz})
    return records


def _spectral_summary(rows: list[dict], fricatives: bool) -> dict:
    by_person = defaultdict(list)
    probes = []
    for r in rows:
        for item in r["sibilants"]:
            if fricatives and not item["fricative"]:
                continue
            if r["half"] == "development":
                if item["hz"] is not None:
                    by_person[(r["speaker"], item["class"])].append(item["hz"])
            else:
                probes.append(item)
    values = [[median(v) for (_, c), v in by_person.items() if c == label] for label in (0, 1)]
    medians = [median(v) if len(v) >= 8 else None for v in values]
    labels = ("plain", "retroflex")
    cells = {k: Counter() for k in labels}
    for row in probes:
        center = row["hz"]
        tag = lg.MISSING
        if center is not None and None not in medians:
            a, b = [abs(center - m) for m in medians]
            if a != b:
                tag = labels[int(b < a)]
        cells[labels[row["class"]]][tag] += 1
    return {"trainingSpeakers": list(map(len, values)), "mediansHz": medians,
            "targetCounts": {k: dict(v) for k, v in cells.items()}, "eligible": len(probes),
            "assessed": sum(v[t] for v in cells.values() for t in labels), "correct": sum(v[k] for k, v in cells.items())}


def _distribution(rows: list[dict], boundary: str) -> dict:
    development = [r for r in rows if r["half"] == "development"]
    test = [r for r in rows if r["half"] == "test"]
    check({r["speaker"] for r in development}.isdisjoint(r["speaker"] for r in test))
    data = [r[boundary] for r in development if r[boundary]["values"] is not None]
    matrices = [np.asarray([r["values"] for r in data if r["tone"] == tone]) for tone in lg.TONES]
    check(min(map(len, matrices)) >= 8 and all(x.shape[1:] == (3,) and np.isfinite(x).all() for x in matrices))
    centers = np.stack([np.mean(x, axis=0) for x in matrices])
    cov = np.mean([np.cov(x, rowvar=False) for x in matrices], axis=0)
    # Equal class weights. Shrink the within-class covariance towards independent bins.
    inverse = np.linalg.inv(.75 * cov + .25 * np.diag(np.diag(cov)) + .25 * np.eye(3))
    reference = np.stack([np.median(x, axis=0) for x in matrices])
    groups = defaultdict(list)
    for row in test:
        entry = row[boundary]
        if entry["tone"] not in lg.TONES:
            continue
        decisions: dict[str, str] = {key: lg.MISSING for key in ("nearest", "shrinkage", "largerGap")}
        if entry["values"] is not None:
            x = np.asarray(entry["values"])
            diff = x - centers
            check(x.shape == (3,) and bool(np.isfinite(x).all()))
            simple = np.linalg.norm(x - reference, axis=1)
            advanced = .5 * np.einsum("ij,ij->i", diff @ inverse, diff)
            for key, d, gap in (("nearest", simple, 1e-6), ("shrinkage", advanced, 1e-6),
                                ("largerGap", advanced, 1.5)):
                top, other = d.argsort()[:2]
                if d[other] - d[top] > gap:
                    decisions[key] = lg.TONES[top]
        groups[row["exposure"]].append({"label": entry["tone"], **decisions})

    def report(samples: list[dict], key: str) -> dict:
        matrix = {k: Counter(r[key] for r in samples if r["label"] == k) for k in lg.TONES}
        n = [sum(row[t] for t in lg.TONES) for row in matrix.values()]
        hits = [v[k] for k, v in matrix.items()]
        return {"eligible": len(samples), "assessed": sum(n), "correct": sum(hits), "majority": max(n),
                "recallMean": round(float(np.mean(np.asarray(hits) / n)), 5) if min(n) else None,
                "matrix": {k: dict(v) for k, v in matrix.items()}}

    return {"training": list(map(len, matrices)),
            "test": {k: {name: report(group, name) for name in ("nearest", "shrinkage", "largerGap")}
                     for k, group in groups.items()}}


def analyze(layout: store.Layout, session: str, *, fill: bool) -> dict:
    output = multimodal.session_dir(layout, session) / "cues.json"
    check(output.absolute() == output.resolve() and (not fill or not output.parent.exists()))
    with locked(layout, operation="cue-controls" if fill else "cache-only") as head:
        roles = lg.PITCH + lg.PHONES
        cache = Cache(layout, ("asrA", "asrB") + roles)
        mandarin, italian = _pool(layout), acted.select(layout)
        counts = {}
        if fill:
            verified = models.verify_models(layout, [cache.evaluators[k] for k in roles])
            check({v["model"] for v in verified} == {cache.evaluators[k]["id"] for k in roles}
                  and all(r["status"] == "ok" for r in verified))
            output.parent.mkdir(mode=0o700, parents=True, exist_ok=False)
            counts["mandarin"] = korean_content._evaluate(layout, cache, roles, [r["take"] for r in mandarin])
            counts["italian"] = korean_content._evaluate(layout, cache, lg.PITCH,
                                                        [v for g in italian for v in g["takes"].values()])
        observed, paired = acted.assess(italian, cache)
        rows = [{**bounds._measure(r, cache), "exposure": r["exposure"], "sibilants": _spectra(r, cache)} for r in mandarin]
        summary = {"acted": paired, "sibilants": _spectral_summary(rows, False), "fricatives": _spectral_summary(rows, True),
                   "recordings": dict(Counter(r["half"] + "-" + r["exposure"] for r in rows)),
                   "tone": {edge: _distribution(rows, edge) for edge in ("initial", "final")},
                   "perceivedAccent": lg.MISSING, "neverGates": True}
        evidence = {"schema": SCHEMA, "inputs": identity([mandarin, italian]), "records": identity([rows, observed]),
                    "cache": identity(cache.digests), "models": {k: cache.runners[k] for k in roles}, "summary": summary}
        if fill:
            store.write_json_atomic(output, {"commit": head, "analysis": evidence, "counts": counts})
        else:
            check(identity(store.read_json(output)["analysis"]) == identity(evidence))
    return summary
