"""Local prominence on two-vowel words, with dictionary marks as hypotheses only.

Mask vowel identity before aligning each greedy phone track. No alignment is forced to
the stressed vowel, no text is sent to the audio models and no new examples are drawn.
A span between neighbouring emissions is a timing proxy, never a vowel duration.
"""
from __future__ import annotations

from collections import Counter
from math import log
from statistics import mean

import numpy as np

from qc import delivery, detectors, features, japanese_nuclei, korean_content, models, multimodal, phones
from qc import repeat_controls, runtime, store
from qc import text_coverage as tc, voice_matrix
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.word-prominence/1"
LANGUAGES = ("english", "german", "spanish", "italian", "portuguese", "russian")
ROLES = ("phones", "phonesB")
TRACKS = (*ROLES, "pitchA", "pitchB")
CUES = ("pitch", "level", "spacing", "vowel")


def _targets(script: dict) -> tuple[list[str], list[dict]]:
    """Two separated simple vowels and exactly one primary mark on the word."""
    seq, pairs = [], []
    for word in script["words"]:
        ipa = word["ipa"]
        part = phones.normalize(word["phones"], keep_rhotics=True)
        check(part == phones.normalize(phones.segment_ipa(ipa), keep_rhotics=True))
        start = len(seq)
        seq.extend(part)
        at = [i for i, v in enumerate(part) if v[0] in phones.VOWELS]
        if (len(at) != 2 or at[1] - at[0] < 2 or ipa.count("ˈ") != 1 or "ˌ" in ipa
                or "̩" in ipa or "̯" in ipa):
            continue
        before = phones.normalize(phones.segment_ipa(ipa.split("ˈ")[0]), keep_rhotics=True)
        mark = sum(i < len(before) for i in at)
        if mark < 2:
            pairs.append({"indices": [i + start for i in at], "mark": mark, "form": identity(part)})
    check(seq == phones.normalize(script["phones"], keep_rhotics=True))
    return seq, pairs


def _mask(token: str) -> str:
    return "<vowel>" if token[0] in phones.VOWELS else token


def _centers(sequence: list[str], packet: dict, seconds: float) -> dict[int, tuple]:
    """Require one time for this vowel over every optimal alignment, before reading its quality."""
    if packet.get("truncated"):
        return {}
    heard = phones.recognized_phones(packet.get("phones") or [], keep_rhotics=True)
    times = []
    for row in heard:
        a, b = row["start"], row["end"]
        if not (tc.valid_time(a) and tc.valid_time(b) and a < b <= seconds + .025 and
                (not times or a >= times[-1])):
            return {}
        times.append((a + b) / 2)
    try:
        path = tc.Alignment(list(map(_mask, sequence)), [_mask(v["phone"]) for v in heard])
    except ValueError:
        return {}
    matches = {}
    for i, flags in enumerate(path.options):
        if flags == tc.MATCH and sequence[i][0] in phones.VOWELS:
            indices = [j - 1 for j in path.columns[i + 1] if path.edges[i + 1][j] & tc.MATCH]
            if len(indices) != 1:
                continue
            j = indices[0]
            gap = None
            if 0 < j < len(heard) - 1:
                a, b = times[j] - times[j - 1], times[j + 1] - times[j]
                if min(a, b) >= .01 - 1e-7 and max(a, b) <= .24 + 1e-7:
                    gap = (a + b) / 2
            matches[i] = times[j], heard[j]["phone"][0], gap
    return matches


def _levels(audio: np.ndarray, rate: int, centers: list[float]) -> float | None:
    energies = []
    for t in centers:
        i, width = round(t * rate), round(.020 * rate)
        if i < width or i + width > len(audio):
            return None
        power = float(np.mean(np.square(audio[i - width:i + width], dtype=np.float64)))
        if not np.isfinite(power) or power <= 0.:
            return None
        energies.append(power)
    return round(float(10 * np.log10(energies[0] / energies[1])), 6)


def _compare(pair: dict, views: list[dict], audio: np.ndarray, rate: int, pitch: np.ndarray) -> dict:
    indices = pair["indices"]
    item = {"mark": pair["mark"], "form": pair["form"]}
    if any(i not in view for view in views for i in indices):
        return {**item, "status": "alignment"}
    if (any(abs(views[0][i][0] - views[1][i][0]) > .0600001 for i in indices) or
            any(not .0799999 <= v[indices[1]][0] - v[indices[0]][0] <= .4800001 for v in views)):
        return {**item, "status": "time"}
    centers = [mean(v[i][0] for v in views) for i in indices]
    spans = [[v[i][2] for i in indices] for v in views]
    x, y = (japanese_nuclei._level(pitch, t) for t in centers)
    return {**item, "status": "aligned", "vowels": [[v[i][1] for i in indices] for v in views],
            "level": _levels(audio, rate, centers),
            "shift": _levels(audio, rate, [t + .12 for t in centers]),
            "pitch": None if x is None or y is None else round(x - y, 6),
            "spacing": round(mean(a - b for a, b in spans), 6) if all(None not in g for g in spans) else None}


def _example(cache: Cache, row: dict, ids: dict, *, focus: bool) -> dict:
    audio, rate = features.read_wav(row["audio"])
    seconds = len(audio) / rate
    language = row["language"]
    check(language in LANGUAGES and store.audio_sha256(row["audio"]) == row["audioSHA256"])
    script = features.g2p_cached(row["text"], language, cache.layout, ids)
    check(bool(script and script.get("words")))
    sequence, pairs = _targets(script or {})
    result = cache.read(row, seconds, roles=TRACKS if focus else ROLES)
    views = [_centers(sequence, result.get(key, {}), seconds) for key in ROLES]
    values = np.array([])
    if focus and pairs and all(k in result and not result[k].get("truncated") for k in ("pitchA", "pitchB")):
        pitch, _ = delivery.supported_pitch(audio, rate, result)
        values = pitch.semitones.copy()
        values[delivery.subharmonics(audio, rate, pitch)] = np.nan
    return {"digest": row["audioSHA256"], "script": identity(script), "language": language,
            "tested": len(script["words"]) if script else 0,
            "pairs": [_compare(pair, views, audio, rate, values) for pair in pairs]}


def _prior(items: list[dict]) -> Counter:
    # Every word contributes one stressed and one unstressed vowel per decoder.
    counts = Counter()
    for p in items:
        if p["status"] == "aligned":
            for view, pair in enumerate(p["vowels"]):
                for i, symbol in enumerate(pair):
                    counts[(view, symbol, i == p["mark"])] += 1
    return counts


def _quality(counts: Counter, vowels: list[list[str]]) -> float | None:
    """Development frequency contrast. No text, target vowels or stress index enter the score."""
    votes = []
    for view, pair in enumerate(vowels):
        for i, symbol in enumerate(pair):
            a, b = counts[(view, symbol, True)], counts[(view, symbol, False)]
            if a + b == 0:
                return None
            votes.append((1 - 2 * i) * log((1 + a) / (1 + b)))
    return round(sum(votes), 6)


def _direction(pairs: list[dict], key: str) -> dict:
    results, rows = [], []
    for mark in (0, 1):
        values = [p[key] * (1 - 2 * mark) for p in pairs if p["mark"] == mark and p[key] is not None]
        good = sum(v > 0 for v in values)
        ties = values.count(0)
        if values:
            results.append((good + .5 * ties) / len(values))
        rows.append({"available": len(values), "pointsToMark": good, "ties": ties})
    return {"places": rows, "balanced": round(mean(results), 6) if len(results) == 2 else None}


def _report(rows: list[dict], known: set[str], prior: Counter) -> dict:
    pairs = [p for r in rows for p in r["pairs"]]
    fresh = [p for p in pairs if p["form"] not in known]
    aligned = [{**p, "vowel": _quality(prior, p["vowels"])} for p in fresh if p["status"] == "aligned"]
    common = [p for p in aligned if all(p[k] is not None for k in CUES)]
    timing = [p for p in aligned if p["level"] is not None and p["shift"] is not None]
    return {"files": len(rows), "words": sum(r["tested"] for r in rows), "eligible": len(pairs),
            "fresh": len(fresh), "status": dict(Counter(p["status"] for p in fresh)),
            "aligned": len(aligned), "common": len(common),
            "byCue": {k: _direction(aligned, k) for k in CUES},
            "samePairs": {k: _direction(common, k) for k in CUES},
            "levelCheck": {k: _direction(timing, k) for k in ("level", "shift")}}


def _study(groups: dict, language: str) -> dict:
    rows = {k: [r for r in values if r["language"] == language] for k, values in groups.items()}
    training = rows["development"]
    forms = {p["form"] for r in training for p in r["pairs"]}
    reference = _prior([p for r in training for p in r["pairs"]])
    return {"referenceFiles": len(training), "seen": len(forms),
            **{k: _report(rows[k], forms, reference) for k in ("held", "generated")}}


def analyze(layout: store.Layout, source: str, session: str, signals: str, voices: str, *, create: bool) -> dict:
    target = multimodal.session_dir(layout, session)
    path = target / "prominence.json"
    check(session not in (voices, signals) and path.absolute() == path.resolve()
          and (not target.exists() if create else path.is_file()))
    with locked(layout, operation="speech-controls" if create else "cache-only") as head:
        cache = Cache(layout, (*repeat_controls.ASR, *TRACKS))
        study = multimodal.session_dir(layout, signals) / "study.json"
        groups, pins = repeat_controls.public_rows(layout, cache, study)
        archive = {}
        panel = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, archive)
        ids = detectors.load_config(layout)["models"]
        g2p = next(v for v in models.load_registry(layout) if v["id"] == ids["g2p"])
        readings = {"g2p": {"id": g2p["id"], "runnerSHA256": runtime.runner_identity(layout, g2p)},
                    **{k: cache.runners[k] for k in (*ROLES, *repeat_controls.ASR)}}
        for run in pins["runs"]:
            recorded = store.read_json(layout.runs / run / "flags.json")["modelIdentities"]
            check(all(recorded[k]["available"] and all(recorded[k][name] == value for name, value in pin.items())
                      for k, pin in readings.items()))
        counts = {}
        if create:
            pitch_roles = ("pitchA", "pitchB")
            registered = [cache.evaluators[k] for k in pitch_roles]
            verified = models.verify_models(layout, registered)
            check({r["model"] for r in verified} == {m["id"] for m in registered}
                  and all(r["status"] == "ok" for r in verified))
            target.mkdir(mode=0o700, parents=True, exist_ok=False)
            public = [row for row in groups["held"] if row["language"] in LANGUAGES]
            counts = korean_content._evaluate(layout, cache, pitch_roles, public)
        selected = {}
        for stage in archive.values():
            for key, t in stage["takes"].items():
                selected.setdefault((t["text"], stage["outcomes"][key]["pcm"]), t)
        groups["generated"] = list(selected.values())
        observed = {name: [_example(cache, t, ids, focus=name != "development")
                           for t in rows if t["language"] in LANGUAGES]
                    for name, rows in groups.items()}
        check(all({t["language"] for t in rows} == set(LANGUAGES) for rows in observed.values()))
        result = {"languages": {k: _study(observed, k) for k in LANGUAGES}, "label": "dictionary-only",
                  "lexicalAccuracy": "NOT_ASSESSED", "neverGates": True}
        analysis = {"schema": SCHEMA, "public": pins, "voices": identity(panel),
                    "evaluators": {**cache.runners, **readings},
                    "cache": identity(cache.digests), "observations": identity(observed), "summary": result}
        if create:
            store.write_json_atomic(path, {"commit": head, "analysis": analysis, "counts": counts})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(analysis))
    return result
