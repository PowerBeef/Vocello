"""Does the full requested passage fit better twice? A diagnostic on retained phoneme tracks.

The input is a script, a language and the two decoded sequences. The artificial join position is
never supplied. Keep the two-copy evidence separate from duplicated audio and repeated n-grams.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path

import numpy as np

from qc import detectors, features, korean_content, models, multimodal, phones, repeat_controls as rc, runtime
from qc import sound_choices as sounds, store, text_coverage as tc, voice_matrix, voice_plan
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.repeated-reading/1"
MIN_UNITS = 12


def _compare(expected: list[str], heard: list[str]) -> dict | None:
    """Find the best joint edit distance for two complete readings over every possible split."""
    n, m = len(expected), len(heard)
    if n < MIN_UNITS or not heard or max(n * 2, m) > tc.MAX_UNITS or 2 * n * m > tc.MAX_CELLS:
        return None
    ids = {s: k for k, s in enumerate(sorted(set(expected + heard)))}
    a, b = [np.asarray([ids[s] for s in words], dtype=np.int32) for words in (expected, heard)]
    left = sounds._prefix(a, b)[-1]
    right = sounds._prefix(a[::-1], b[::-1])[-1, ::-1]
    joint = left + right
    best = int(joint.min())
    possible = np.flatnonzero(joint == best)
    gain = int(left[-1]) - best
    worse = int(np.maximum(left[possible], right[possible]).max())
    # Fixed before scoring. Even the least favorable optimal split must support both readings.
    return {"expected": n, "observed": m, "one": int(left[-1]), "two": best,
            "worstHalf": worse, "low": int(possible[0]), "high": int(possible[-1]),
            "twice": gain * 4 >= n and worse * 2 <= n}


def _pair(expected: list[str], heard: dict) -> dict:
    scores = {role: _compare(expected, heard.get(role, [])) for role in sounds.ROLES}
    choices = [x["twice"] for x in scores.values() if x is not None]
    key = ("unavailable" if len(choices) != 2 else "both" if all(choices) else "one" if any(choices) else "neither")
    return {"scores": scores, "result": key}


def _listen(take: dict, cache: Cache) -> dict:
    samples, rate = features.read_wav(take["audio"])
    results = cache.read(take, len(samples) / rate, roles=sounds.ROLES)
    return {role: [item["phone"] for item in phones.recognized_phones(output.get("phones") or [],
                                                                      language=take["language"])]
            for role, output in results.items()}


def _target(layout: store.Layout, ids: dict, take: dict) -> list[str]:
    g2p = features.g2p_cached(take["text"], take["language"], layout, ids)
    return phones.normalize(g2p["phones"], language=take["language"]) if g2p else []


def _new_groups(pitch: dict, original: list[dict]) -> list[dict]:
    """Two different speakers for each language on the new texts. Never choose by outcome."""
    held = {(g["neutral"]["language"], g["neutral"]["speaker"]) for g in original}
    check(len(held) == 20)
    candidates = defaultdict(dict)
    for draw in pitch["draws"]:
        group = draw["language"], draw.get("speaker")
        if draw["mode"] == "custom" and group not in held:
            candidates[group][draw["cell"]] = draw
    out = []
    for lang in voice_plan.LANGUAGES:
        pool = sorted([k for k in candidates if k[0] == lang], key=lambda k: identity([SCHEMA, k]))
        check(len(pool) == 7)
        for key in pool[:2]:
            cells = candidates[key]
            check(cells["low"]["text"] == cells["high"]["text"] != cells["second"]["text"]
                  and all(cells[t]["text"] != v["text"] for t in ("low", "second")
                          for g in original for v in g.values() if v["language"] == lang))
            out.append({"neutral": cells["low"], "instructed": cells["high"], "second": cells["second"]})
    return out


def _challenges(layout: store.Layout, ids: dict, cache: Cache, stage: dict, selected: list[dict], folder: Path,
                *, fill: bool) -> tuple[list[dict], dict]:
    check(folder.absolute() == folder.resolve())
    if fill:
        folder.mkdir(mode=0o700)
    trials = rc._stimuli(stage, folder, create=fill, selected=selected)
    counts = (korean_content._evaluate(layout, cache, sounds.ROLES, [t["item"] for t in trials if "item" in t])
              if fill else {})
    for entry in trials:
        if "item" not in entry:
            continue
        request = entry.pop("item")
        entry.pop("cut")
        heard = _listen(request, cache)
        draws = selected[entry["group"]]
        a = _target(layout, ids, draws["neutral"])
        b = _target(layout, ids, draws["second"]) if entry["arm"] == "foil" else a
        entry.update(sha=request["audioSHA256"], single=_pair(a, heard), full=_pair(a + b if a and b else [], heard))
    return trials, counts


def _count(rows: list[dict], key: str = "single") -> dict:
    return {"attempts": len(rows), "results": dict(Counter(r[key]["result"] if key in r else "excluded" for r in rows)),
            "excluded": dict(Counter(r["excluded"] for r in rows if "excluded" in r))}


def _challenges_summary(rows: list[dict]) -> dict:
    return {arm: {key: _count([r for r in rows if r["arm"] == arm], key) for key in ("single", "full")}
            for arm in ("copy", "retake", "foil")}


def _matrix(layout: store.Layout, ids: dict, cache: Cache, archive: dict) -> list[dict]:
    rows = []
    for stage in archive.values():
        for draw in stage["draws"]:
            key = draw["id"]
            take = stage["takes"].get(key)
            row = {"id": key, "language": draw["language"], "mode": draw["mode"]}
            if take:
                row["single"] = _pair(_target(layout, ids, take), _listen(take, cache))
            else:
                row["excluded"] = stage["outcomes"][key]["outcome"]
            rows.append(row)
    return rows


def analyze(layout: store.Layout, source: str, session: str, signals: str, sounds_from: str, voices: str, pitch: str,
            *, fill: bool, posterior_session: str | None = None, record_paths: bool = False,
            interval_session: str | None = None, fill_intervals: bool = False) -> dict:
    check((interval_session is None and not fill_intervals) or
          (bool(interval_session) and not fill and not record_paths and posterior_session is None and
           interval_session not in (session, signals, sounds_from, voices, pitch)))
    check((posterior_session is None and not record_paths) or
          (bool(posterior_session) and not fill and posterior_session not in
           (session, signals, sounds_from, voices, pitch)))
    folder = multimodal.session_dir(layout, session)
    path = folder / "doubles.json"
    check(path.absolute() == path.resolve() and (not fill or not folder.exists()))
    with locked(layout, operation="repeat-phones" if fill or fill_intervals else "cache-only") as head:
        first, second = {}, {}
        a = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, first)
        b = voice_matrix._run_locked(layout, source, pitch, "report", "voices", head, False, second, pitch_panel=True)
        cache = Cache(layout, (*rc.ASR, *sounds.ROLES))
        study = multimodal.session_dir(layout, signals) / "study.json"
        groups, pins = rc.public_rows(layout, cache, study)
        ids = detectors.load_config(layout)["models"]
        prior = multimodal.session_dir(layout, sounds_from) / "sounds.json"
        check(prior.resolve() == prior.absolute())
        saved = store.read_json(prior)["analysis"]
        check(saved["schema"] == sounds.SCHEMA and saved["inputs"] == pins
              and all(saved["evaluators"][k] == v for k, v in cache.runners.items()))
        model = next(v for v in models.load_registry(layout) if v["id"] == ids["g2p"])
        check(saved["evaluators"]["g2p"] == {"id": model["id"], "runnerSHA256": runtime.runner_identity(layout, model)})
        comparisons, scripts = [], []
        for row in groups["held"]:
            g2p = features.g2p_cached(row["text"], row["language"], layout, ids)
            scripts.append(identity(g2p))
            expected = phones.normalize(g2p["phones"], language=row["language"]) if g2p else []
            comparisons.append({"input": row["audioSHA256"], "language": row["language"],
                                "single": _pair(expected, _listen(row, cache))})
        check(identity(cache.digests) == saved["records"] and identity(scripts) == saved["scripts"])
        original = rc._choose(first["voices"]["draws"])
        new = _new_groups(second["voices"], original)
        if fill:
            verified = models.verify_models(layout, [cache.evaluators[r] for r in sounds.ROLES])
            check({v["model"] for v in verified} == {ids[r] for r in sounds.ROLES}
                  and all(v["status"] == "ok" for v in verified))
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        one, counts = _challenges(layout, ids, cache, first["voices"], original, folder / "primary", fill=fill)
        two, fresh = _challenges(layout, ids, cache, second["voices"], new, folder / "additional", fill=fill)
        matrix = _matrix(layout, ids, cache, first)
        panel = _matrix(layout, ids, cache, second)
        check(len(matrix) == 620 and len(panel) == 380 and len(comparisons) == 1141)
        result = {"first": _challenges_summary(one), "second": _challenges_summary(two),
                  "controls": _count(comparisons), "voices": _count(matrix), "pitch": _count(panel),
                  "neverGates": True, "audibleLoop": "NOT_ASSESSED"}
        record = {"schema": SCHEMA, "panels": [identity(a), identity(b)], "controls": store.sha256_file(prior),
                  "verified": identity(comparisons), "cache": identity(cache.digests),
                  "original": one, "additional": two, "voices": matrix, "pitch": panel, "summary": result}
        if fill:
            store.write_json_atomic(path, {"analysis": record, "commit": head, "work": [counts, fresh]})
        else:
            check(identity(record) == identity(store.read_json(path)["analysis"]))
        if interval_session is not None:
            from qc import extra_intervals
            return extra_intervals.analyze_locked(cache, ids, record, folder, groups, first, second, original,
                                                  new, interval_session, head, fill=fill_intervals)
        if posterior_session is not None:
            from qc import reading_paths
            return reading_paths.analyze_locked(cache, ids, record, folder, groups["held"], comparisons,
                                                first, second, original, new, posterior_session, head, record=record_paths)
        return result
