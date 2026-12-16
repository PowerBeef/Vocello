"""Separate a two-way profile choice from a larger gallery and a reference change.

Both panels use only the fixed synthetic study profiles. A Design brief is not a speaker label.
Use the actual conditioning recordings. Scores describe the evaluator and never authorize a voice.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from statistics import median

from qc import fidelity, multimodal, store, voice_matrix, voice_measure as vm, voice_plan
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.voice-rivals/1"


def _vectors(stage: dict, cache: Cache) -> dict:
    vectors = {}
    for draw in stage["draws"]:
        key = draw["id"]
        if key in stage["takes"] and (draw["mode"] != "custom" or draw["cell"] == "second"):
            if draw["stage"] == "voices" and draw["mode"] != "custom":
                continue
            seconds = stage["record"]["measurements"][key]["seconds"]
            cached = cache.read(stage["takes"][key], seconds, roles=("speaker",))
            vectors[key] = cached.get("speaker", {})
    return vectors


def _profiles(refs: dict, signals: dict) -> list[dict]:
    """Each pair of texts contributes two ordered gallery directions and two profiles."""
    pool = defaultdict(dict)
    for r in refs["draws"]:
        pair = pool[r["language"], r["order"]]
        check(r["profile"] not in pair)
        pair[r["profile"]] = r
    records = []
    for (lang, i), a in pool.items():
        check(set(a) == {0, 1} and a[0]["text"] == a[1]["text"])
        for (other, j), b in pool.items():
            if other != lang or j == i:
                continue
            check(b[0]["text"] != a[0]["text"])
            bank = {k: signals.get(v["id"], {}).get("whole") for k, v in a.items()}
            for identity_key in (0, 1):
                query = signals.get(b[identity_key]["id"], {}).get("whole")
                check(a[identity_key]["brief"] == b[identity_key]["brief"] != a[1 - identity_key]["brief"])
                records.append({"language": lang, "enroll": i, "test": j, "profile": identity_key,
                                "rank": vm._rank(query, identity_key, bank, 2)})
    return records


def _gallery(archive: dict, anchors: list[dict], registered: dict, cache: Cache) -> tuple[list[dict], dict]:
    refs, reuse = archive["references"], archive["reuse"]
    signals = _vectors(refs, cache) | _vectors(reuse, cache)
    candidates = defaultdict(dict)
    for draw in reuse["draws"]:
        ref = reuse["outcomes"][draw["id"]]["reference"]
        group = candidates[draw["refLanguage"], draw["route"]]
        check(group.setdefault(draw["profile"], ref) == ref)
    samples = []
    for draw in reuse["draws"]:
        key, lang, profile = draw["id"], draw["refLanguage"], draw["profile"]
        measured = reuse["record"]["measurements"][key]
        item = {"id": key, "route": draw["route"], "language": draw["language"], "cross": draw["cross"],
                "outcome": measured["outcome"]}
        samples.append(item)
        if key not in reuse["takes"]:
            continue
        reference = measured["reference"]
        choices = candidates[lang, draw["route"]]
        check(set(choices) == {0, 1} and reference == choices[profile])
        group = {k: signals.get(v, {}).get("whole") for k, v in choices.items()}
        probe = signals[key].get("whole")
        original = vm._rank(probe, profile, group, 2)
        check(original == measured.get("rank"))
        built = {r["speaker"]: registered.get(r["id"], {}).get("whole") for r in anchors if r["language"] == lang}
        check(len(built) == 9)
        bank = {**group, **built}
        expanded = vm._rank(probe, profile, bank, 11)
        windows = vm._window_ranks(signals[key], measured["seconds"], profile, bank, 11)
        if expanded:
            check(original is not None and expanded["target"] == original["target"]
                  and expanded["margin"] <= original["margin"])
        item.update(small=original, rank=expanded, local=windows, exact=measured["content"] == "dualExact")
    return samples, signals


def _crossed(a: list | None, b: list | None, x: list | None, y: list | None) -> dict | None:
    """Compare A and B with each enrolled recording X and Y, with assignment in both directions."""
    fixed = {"a": x, "b": y}
    left = vm._rank(a, "a", fixed, 2)
    right = vm._rank(b, "b", fixed, 2)
    similarity = fidelity.similarity(x, y)
    if left is None or right is None or similarity is None:
        return None
    delta = (left["margin"] + right["margin"]) / 2
    return {"first": left, "second": right, "referenceSimilarity": round(similarity, 6), "margin": round(delta, 7),
            "both": left["result"] == right["result"] == "correct",
            "result": "correct" if delta > 1.e-6 else "swapped" if delta < -1.e-6 else "tie"}


def _changed(first: dict, second: dict, a: dict, b: dict) -> list[dict]:
    """Match request bytes including the explicit route, seed and target. The conditioning recording changes."""
    left, right = first["reuse"], second["reuse"]
    originals = {r["id"]: r for r in left["draws"]}
    scripts = [{r["id"]: r for r in s["references"]["draws"]} for s in (first, second)]
    trials = []
    for r in right["draws"]:
        k = r["id"]
        if k not in originals:
            continue
        check(originals[k] == r)
        row = {"id": k, "cross": r["cross"], "route": r["route"]}
        trials.append(row)
        if k not in left["takes"] or k not in right["takes"]:
            continue
        one, two = left["outcomes"][k], right["outcomes"][k]
        x, y = one["reference"], two["reference"]
        check(scripts[0][x]["brief"] == scripts[1][y]["brief"]
              and scripts[0][x]["text"] != scripts[1][y]["text"])
        for field in ("targetTextDigest", "seed", "conditioningMode", "modelIntegrityManifestDigest"):
            check(one["result"][field] == two["result"][field])
        check(one["result"]["referenceAudioDigest"] != two["result"]["referenceAudioDigest"])
        row["rank"] = _crossed(a[k].get("whole"), b[k].get("whole"), a[x].get("whole"), b[y].get("whole"))
        exact = [s["record"]["measurements"][k]["content"] == "dualExact" for s in (left, right)]
        row["words"] = ("both" if all(exact) else "firstOnly" if exact[0] else "secondOnly" if exact[1] else "neither")
    return trials


def _stats(rows: list[dict]) -> dict:
    valid = [r["rank"] for r in rows if r.get("rank")]
    return {"planned": len(rows), "assessed": len(valid),
            "counts": dict(Counter(t["result"] for t in valid)),
            "margin": round(median(t["margin"] for t in valid), 6) if valid else None}


def _gallery_report(rows: list[dict]) -> dict:
    assessed = [r for r in rows if r.get("local")]
    return {**_stats(rows), "outcomes": dict(Counter(t["outcome"] for t in rows)),
            "twoWay": dict(Counter(t["small"]["result"] for t in rows if t.get("small"))),
            "displaced": sum(t["small"]["result"] == "correct" and t["rank"]["result"] != "correct"
                             for t in rows if t.get("rank")),
            "windows": len(assessed),
            "localRival": sum(t["local"]["weakestMargin"]["result"] != "correct" for t in assessed),
            "bothVoiceAndText": sum(t["exact"] and t["rank"]["result"] == "correct" for t in rows if t.get("rank"))}


def _slices(rows: list[dict]) -> dict:
    return {"all": _gallery_report(rows),
            **{route: _gallery_report([r for r in rows if r["route"] == route]) for route in voice_plan.ROUTES}}


def _assignment(rows: list[dict]) -> dict:
    valid = [r["rank"] for r in rows if r.get("rank")]
    return {**_stats(rows), "matched": sum("words" in t for t in rows), "both": sum(t["both"] for t in valid),
            "words": dict(Counter(t["words"] for t in rows if "words" in t)),
            "medianReferences": round(median(t["referenceSimilarity"] for t in valid), 6) if valid else None}


def analyze(layout: store.Layout, source: str, session: str, voices: str, short: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "rivals.json"
    check(path.absolute() == path.resolve() and (not create or not folder.exists()))
    with locked(layout) as head:
        left, right = {}, {}
        original = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, left)
        other = voice_matrix._run_locked(layout, source, short, "report", "reuse", head, True, right)
        cache = Cache(layout, ("asrA", "asrB", "speaker"))
        registered = _vectors(left["voices"], cache)
        anchors = [r for r in left["voices"]["draws"] if r["cell"] == "second"]
        first, a = _gallery(left, anchors, registered, cache)
        second, b = _gallery(right, anchors, registered, cache)
        base = _profiles(left["references"], a)
        new = _profiles(right["references"], b)
        change = _changed(left, right, a, b)
        check((len(anchors), len(first), len(second), len(base), len(new), len(change)) == (90, 80, 68, 120, 360, 48))
        assignment = {"all": _assignment(change),
                      **{k: _assignment([r for r in change if r["route"] == k]) for k in voice_plan.ROUTES},
                      **{k: _assignment([r for r in change if r["cross"] == c]) for k, c in (("same", False), ("cross", True))}}
        result = {"initial": _slices(first), "short": _slices(second), "assignment": assignment,
                  "profiles": {"initial": _stats(base), "short": _stats(new)},
                  "neverGates": True, "perceivedIdentity": "NOT_ASSESSED", "quality": "NOT_ASSESSED"}
        record = {"schema": SCHEMA, "inputs": [identity(original), identity(other)], "resultInputs": identity(cache.digests),
                  "first": first, "second": second, "change": change, "profiles": identity([base, new]), "summary": result}
        if create:
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": record})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(record))
    return result
