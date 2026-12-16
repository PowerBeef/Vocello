"""Probe the influence of recording choice and gallery size at the original speaker boundary.

This is a conditional calculation on a fixed public sample. Enumerate every eligible rival once,
then evaluate a uniformly chosen subset without replacement. No new fit, identifiers or audio.
"""
from __future__ import annotations

from math import comb
from statistics import mean

import numpy as np

from qc import calibrate
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.speaker-gallery/1"
SIZES = (1, 2, 4, 8)


def _probability(population: int, beyond: int, count: int) -> float:
    """Chance of at least one exceedance. All subsets of the requested size are equally likely."""
    check(0 <= beyond <= population and 1 <= count <= population)
    return 1 - comb(population - beyond, count) / comb(population, count)


def _compare(bank: dict, query: dict, target: str, key: str, cut: float, *,
             full_windows: bool) -> dict | None:
    """Keep the target and every eligible rival, without sorting on similarity."""
    reference = bank[target]
    if full_windows and (query["middle4s"] is None or reference["middle4s"] is None):
        return None
    pool = [v for person, v in bank.items() if person != target and (not full_windows or v["middle4s"] is not None)]
    test = query[key]
    if (test is None or reference[key] is None or len(pool) < max(SIZES)
            or any(r[key] is None for r in pool)):
        return None

    def score(v: dict) -> float:
        check(v[key].shape == test.shape)
        value = round(float(np.dot(test, v[key])), 7)
        check(-1 <= value <= 1)
        return value

    match = score(reference)
    rivals = [score(v) for v in pool]
    risk = sum(s > cut for s in rivals)
    not_first = sum(s >= match for s in rivals)
    return {"acceptedTarget": match > cut, "count": len(pool), "wrong": risk, "outrankedOrTied": not_first,
            "absent": {str(n): _probability(len(pool), risk, n) for n in SIZES},
            "first": 1 - _probability(len(pool), not_first, max(SIZES))}


def _summarize(rows: list[dict | None]) -> dict:
    items = [v for v in rows if v is not None]
    return {"planned": len(rows), "eligible": len(items), "accepted": sum(r["acceptedTarget"] for r in items),
            "expectedAbsent": {str(n): round(mean(r["absent"][str(n)] for r in items), 7) if items else None
                               for n in SIZES},
            "expectedFirst": round(mean(r["first"] for r in items), 7) if items else None}


def _cohort(samples: dict, cuts: dict) -> dict:
    """Reverse query and enrollment without changing identity assignments. Match all duration comparisons."""
    assignments = []
    for side in (0, 1):
        bank = {person: pair[side] for person, pair in samples.items()}
        rows = {}
        for person, pair in samples.items():
            query = pair[1 - side]
            whole = _compare(bank, query, person, "whole", cuts["whole"], full_windows=False)
            selected = _compare(bank, query, person, "whole", cuts["whole"], full_windows=True)
            center = _compare(bank, query, person, "middle4s", cuts["middle4s"], full_windows=True)
            shared = all(v is not None for v in (whole, selected, center))
            rows[person] = {"all": whole, "matched": whole if shared else None,
                            "restricted": selected if shared else None, "center": center if shared else None}
        assignments.append(rows)
    both = [p for p in samples if all(r[p]["all"] is not None for r in assignments)]
    out = {}
    for direction, rows in zip(("original", "reverse"), assignments, strict=True):
        out[direction] = {view: _summarize([r[view] for r in rows.values()])
                          for view in ("all", "matched", "restricted", "center")}
        out[direction]["paired"] = _summarize([rows[p]["all"] for p in both])
    return out


def evidence(samples: dict, source: dict) -> dict:
    cuts = {k: v["cutExclusive"] for k, v in source["summary"]["views"].items()}
    check(set(cuts) == {"whole", "middle4s"} and all(v is not None for v in cuts.values()))
    check(source["summary"]["rivals"] == max(SIZES))
    data = {}
    for split in (calibrate.CALIBRATION, calibrate.CHECK):
        data[split] = {lang: _cohort(s, cuts) for (lang, group), s in samples.items() if split == group}
    result = {"bySplit": data, "cuts": cuts, "neverGates": True, "perceivedIdentity": "NOT_ASSESSED"}
    return {"schema": SCHEMA, "verifiedSource": identity(source), "summary": result}
