"""Speaker checks over every possible set of same-language rivals.

Treat distinct people as queries, not all subsets as new observations.
Account for abstention on ties. Use only the forward calibration split for
the supplementary comparison at a matched expected false acceptance rate.
"""
from __future__ import annotations

from collections import defaultdict
from math import comb, fsum, isfinite

from qc import calibrate, speaker_controls, verifier_public
from qc.speech_cache import check, identity

SIZES = (1, 2, 4, 8)
METHODS = (*verifier_public.METHODS, "agree")
SCHEMA = "vocello.qc.rival-sets/1"


def counts(score: dict, method: str) -> list[tuple[tuple, int, bool]]:
    """Each candidate must strictly beat every other selected voice on every required axis.

    Index zero is always the original speaker. For a rival to be the
    unique winner when that speaker is present it must beat them too.
    """
    keys = ("primary", "secondary") if method == "agree" else (method,)
    rows = list(zip(*(score[k] for k in keys), strict=True))
    check(len(rows) > 1 and all(isfinite(c) and -1 <= c <= 1 for v in rows for c in v))

    def beats(x, y):
        return all(a > b for a, b in zip(x, y, strict=True))

    return [(v, sum(beats(v, r) for r in rows[1:]), beats(v, rows[0])) for v in rows]


def measure(tallies: list, method: str, cuts: dict, size: int) -> dict:
    limit = (cuts["primary"], cuts["secondary"]) if method == "agree" else (cuts[method],)
    check(0 < size < len(tallies))
    denominator = comb(len(tallies) - 1, size)
    correct, absent, wrong = 0, 0, 0
    for index, (v, beaten, ahead) in enumerate(tallies):
        if not all(a > b for a, b in zip(v, limit, strict=True)):
            continue
        if index == 0:
            correct = comb(beaten, size)
        else:
            ways = comb(beaten, size - 1)
            absent += ways
            if ahead:
                wrong += ways
    check(0 <= wrong <= absent <= denominator and 0 <= correct + wrong <= denominator)
    return {"right": correct / denominator, "wrong": wrong / denominator,
            "out": (denominator - correct - wrong) / denominator, "absent": absent / denominator}


def calibrate_cut(dev: list, key: str, target: float, size: int) -> float:
    """Smallest exclusive boundary needed for the target risk on development.

    One query contributes a probability mass of at most one, even in a
    language with many distinct rival sets. Ties are never broken.
    """
    check(bool(dev) and 0 <= target < 1 and key in verifier_public.METHODS)
    weights: dict[float, list[float]] = defaultdict(list)
    for row in dev:
        check(row["split"] == calibrate.CALIBRATION)
        values = row["counts"][key]
        total = comb(len(values) - 1, size)
        check(total > 0)
        for (score,), beaten, _ in values[1:]:
            numerator = comb(beaten, size - 1)
            if numerator:
                weights[score].append(numerator / total)
    accepted = []
    for value in sorted(weights, reverse=True):
        accepted.append(fsum(weights[value]))
        if fsum(accepted) / len(dev) > target + 1.e-13:
            return value
    return -1.


def _summarize(rows: list, cuts: dict, size: int, *, fixed: dict | None = None) -> dict:
    check(bool(rows))
    summary = {}
    for key in METHODS:
        active = fixed if fixed is not None and key == "agree" else cuts
        records = [measure(r["counts"][key], key, active, size) for r in rows]
        summary[key] = {k: fsum(s[k] for s in records) / len(records) for k in records[0]}
    return {"queries": len(rows), "methods": summary}


def _score(rows: list, initial: dict, aligned: dict) -> dict:
    return {"originalCuts": {str(n): _summarize(rows, initial, n) for n in SIZES},
            "matchedCuts": _summarize(rows, aligned, max(SIZES), fixed=initial)}


def _section(data: list, initial: dict, aligned: dict) -> dict:
    return {"all": _score(data, initial, aligned), "languages": {
        lang: _score([r for r in data if r["language"] == lang], initial, aligned)
        for lang in sorted({r["language"] for r in data})}}


def all_sets(samples: dict, vectors: dict, snapshot: dict, record: dict) -> dict:
    check(speaker_controls.RIVALS == max(SIZES))
    original = record["summary"]["public"]
    cuts = original["cutExclusive"]
    groups, truncated, complete = [], [], []
    for side in (False, True):
        source = verifier_public._assignments(samples, vectors, snapshot, reverse=side, all_rivals=True)
        complete.append(identity(source))
        truncated.append([dict(row, scores={k: v[:1 + max(SIZES)] for k, v in row["scores"].items()})
                          for row in source])
        groups.append([{"split": r["split"], "language": r["language"],
                        "counts": {k: counts(r["scores"], k) for k in METHODS}} for r in source])
    check(identity(truncated) == record["scores"])
    dev = [r for r in groups[0] if r["split"] == calibrate.CALIBRATION]
    check(len(dev) == original["calibration"]["queries"])
    target = _summarize(dev, cuts, max(SIZES))["methods"]["agree"]["absent"]
    aligned = {k: calibrate_cut(dev, k, target, max(SIZES)) for k in verifier_public.METHODS}
    estimate = _score(dev, cuts, aligned)
    check(all(v["absent"] <= target + 1.e-12 for v in estimate["matchedCuts"]["methods"].values()))
    result = {"development": estimate, "originalCuts": cuts, "matchedExclusive": aligned, "target": target,
              "perceivedIdentity": "NOT_ASSESSED", "neverGates": True}
    for label, group in zip(("original", "reverse"), groups, strict=True):
        held = [r for r in group if r["split"] == calibrate.CHECK]
        check(len(held) == original[label]["held"]["queries"])
        result[label] = _section(held, cuts, aligned)
    return {"schema": SCHEMA, "verifier": identity(record), "assignments": complete, "summary": result}
