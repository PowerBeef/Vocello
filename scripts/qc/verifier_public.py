"""Test two speaker models on exactly the same public queries and rival draws.

Calibrate each score on development only. Do not fit weights per language
or treat these repeated evaluation speakers as independent confirmation.
"""
from __future__ import annotations

from collections import Counter

import numpy as np

from qc import calibrate, speaker_controls as sc
from qc.speech_cache import check, identity

METHODS = ("primary", "secondary", "average")


def _assignments(samples: dict, vector: dict, source: dict, *, reverse: bool, all_rivals: bool = False) -> list:
    mapping = {r["person"]: r for r in source["trials"]}
    side = int(reverse)
    rows = []
    for (language, half), bank in samples.items():
        for person, pair in bank.items():
            record = mapping[person]
            check((record["language"], record["split"]) == (language, half))
            choices = sorted((k for k in bank if k != person), key=lambda k: identity([sc.SCHEMA, person, k]))
            check(len(choices) >= sc.RIVALS)
            candidates = [person] + (choices if all_rivals else choices[:sc.RIVALS])
            a = [pair[1-side]["whole"], *(bank[k][side]["whole"] for k in candidates)]
            b = [sc._vector(vector[record["takes"][1-side]])]
            b.extend(sc._vector(vector[mapping[k]["takes"][side]]) for k in candidates)
            scores = {}
            for name, data in (("primary", a), ("secondary", b)):
                usable = [v for v in data if v is not None]
                check(len(usable) == len(data) and len({v.shape for v in usable}) == 1)
                db = np.stack(usable)
                scores[name] = [round(float(v @ db[0]), 7) for v in db[1:]]
            scores["average"] = [round(.5 * (x + y), 7)
                                 for x, y in zip(scores["primary"], scores["secondary"], strict=True)]
            if not reverse:
                trial = record["whole"]
                primary = scores["primary"]
                check(trial is not None and (primary[0], max(primary[1:1 + sc.RIVALS])) ==
                      (trial["match"], trial["strongestRival"]))
            rows.append({"id": person, "language": language, "split": half, "scores": scores})
    check(len(rows) == len(mapping) == len(source["trials"]))
    return rows


def _cuts(rows: list[dict]) -> dict:
    result = {}
    for key in METHODS:
        values = [max(r["scores"][key][1:]) for r in rows if r["split"] == calibrate.CALIBRATION]
        check(len(values) >= 100)
        result[key] = sorted(values, reverse=True)[int(sc.TARGET * len(values))]
    return result


def winner(values: list[float], cut: float, *, absent: bool = False) -> int | None:
    start = int(absent)
    best = max(values[start:])
    if best <= cut or values[start:].count(best) != 1:
        return None
    return values.index(best, start)


def _compare(rows: list[dict], thresholds: dict) -> dict:
    tallies = {k: Counter() for k in (*METHODS, "agree")}
    for row in rows:
        scores = row["scores"]
        present, absent = {}, {}
        for k in METHODS:
            v = scores[k]
            present[k] = winner(v, thresholds[k])
            absent[k] = winner(v, thresholds[k], absent=True)
            tallies[k]["first"] += int(v[0] > max(v[1:]))
            tallies[k]["rivalTie"] += int(max(v[1:]) > thresholds[k] and absent[k] is None)
        for side in (present, absent):
            a, b = side["primary"], side["secondary"]
            side["agree"] = a if a == b else None
        for name, cell in tallies.items():
            correct = present[name] == 0
            false = absent[name] is not None
            cell["acceptedCorrect"] += int(correct)
            cell["wrongPresent"] += int(present[name] is not None and not correct)
            cell["rejectedPresent"] += int(present[name] is None)
            cell["acceptedAbsent"] += int(false)
            cell["falseNew"] += int(false and absent["primary"] is None)
            cell["falseLost"] += int(not false and absent["primary"] is not None)
            cell["correctNew"] += int(correct and present["primary"] != 0)
            cell["correctLost"] += int(not correct and present["primary"] == 0)
    return {"queries": len(rows), "methods": {k: dict(v) for k, v in tallies.items()}}


def public(samples: dict, vectors: dict, snapshot: dict) -> tuple[dict, str]:
    a, b = (_assignments(samples, vectors, snapshot, reverse=k) for k in (False, True))
    cuts = _cuts(a)
    prior = snapshot["summary"]["views"]["whole"]
    check(prior["cutExclusive"] == cuts["primary"])
    result = {"cutExclusive": cuts, "calibration": _compare([r for r in a if r["split"] == calibrate.CALIBRATION], cuts)}
    for side, rows in (("original", a), ("reverse", b)):
        held = [r for r in rows if r["split"] == calibrate.CHECK]
        languages = sorted({r["language"] for r in held})
        result[side] = {"held": _compare(held, cuts), "languages":
                        {k: _compare([r for r in held if r["language"] == k], cuts) for k in languages}}
    original = result["original"]["held"]["methods"]["primary"]
    check(original["first"] == prior["check"]["rank"].get("first", 0)
          and original["acceptedAbsent"] + original["rivalTie"] == prior["check"]["atCut"]["acceptedAbsent"])
    return result, identity([a, b])
