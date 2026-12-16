"""One independent development panel for low, neutral and high pitch.

Generated requests only. Use distinct Built-in enrollment text and the primary panel's unchanged
instruction wording. Compare direction, absolute movement and speaker retrieval separately.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from statistics import median

from qc import store, voice_measure
from qc.speech_cache import check

EDGES = {"highLow": ("low", "high"), "highPlain": ("plain", "high"), "plainLow": ("low", "plain")}


def bind(population: list[dict], outcomes: dict) -> dict:
    """Check the actual input digests. Spoken text and English instruction reinforcement can alter the bytes."""
    check(len(population) == len(outcomes) == 380)
    targets, conditions = defaultdict(set), defaultdict(set)
    delivered = Counter()
    for draw in population:
        record = outcomes[draw["id"]]
        check(record["outcome"] in ("generated", "refused"))
        if record["outcome"] != "generated":
            continue
        result = record["result"]
        condition = result.get("deliveryInstructionDigest")
        spoken = result["targetTextDigest"]
        check(isinstance(spoken, str) and len(spoken) == 64
              and str(draw["seed"]) == result["seed"]
              and (draw["cell"] not in ("low", "high") or isinstance(condition, str) and len(condition) == 64))
        if draw["cell"] != "second":
            targets[draw["language"]].add(spoken)
            conditions[draw["pair"]].add(condition)
            delivered[draw["pair"]] += 1
    check(all(len(values) == 1 for values in targets.values())
          and all(len(values) == delivered[group] for group, values in conditions.items()))
    return {"verifiedInputs": sum(delivered.values()), "groups": len(conditions), "languages": len(targets)}


def _diff(a: dict, b: dict, *, exact: bool) -> float | None:
    if any(r["outcome"] != "generated" or "registerST" not in r for r in (a, b)):
        return None
    if exact and not (a["content"] == b["content"] == "dualExact"):
        return None
    return round(b["registerST"] - a["registerST"], 5)


def _result(values: list[float | None]) -> dict:
    defined = [v for v in values if v is not None]
    return {**voice_measure._direction(values),
            "atLeastOneST": sum(v >= 1. for v in defined), "oppositeAtLeastOneST": sum(v <= -1. for v in defined),
            "withinOneST": sum(abs(v) < 1 for v in defined)}


def _edges(samples: list[dict], *, custom: bool) -> dict:
    expected = {"low", "high", "plain", "second"} if custom else {"low", "high"}
    check(bool(samples) and all(set(v) == expected for v in samples))
    sides = {}
    comparisons = {}
    for cell in sorted(expected):
        rows = [s[cell] for s in samples]
        sides[cell] = voice_measure._count(rows)
    for edge, (left, right) in EDGES.items():
        if not {left, right} <= expected:
            continue
        pairs = [(s[left], s[right]) for s in samples]
        view = {}
        for name, exact in (("all", False), ("matched", True)):
            estimates = [_diff(a, b, exact=exact) for a, b in pairs]
            view[name] = _result(estimates)
        simultaneous = []
        for a, b in pairs:
            gap = _diff(a, b, exact=True)
            if gap is not None and all((x.get("rank") or {}).get("result") == "correct" for x in (a, b)):
                simultaneous.append(gap)
        if custom:
            view["matchedVoiceAndText"] = _result(simultaneous)
        view["pcmEqual"] = sum(bool(a.get("pcm")) and a["pcm"] == b.get("pcm") for a, b in pairs)
        comparisons[edge] = view
    counts = {}
    if custom:
        for key, exact in (("all", False), ("matched", True)):
            gaps = [(_diff(s["low"], s["plain"], exact=exact), _diff(s["plain"], s["high"], exact=exact))
                    for s in samples]
            complete = [(x, y) for x, y in gaps if x is not None and y is not None]
            counts[key] = {"planned": len(gaps), "available": len(complete),
                           "increasing": sum(0 < min(x, y) for x, y in complete),
                           "decreasing": sum(max(x, y) < 0 for x, y in complete),
                           "medianSpan": median([x + y for x, y in complete]) if complete else None}
    return {"sides": sides, "edges": comparisons, "ordered": counts}


def summarize(draws: list[dict], scores: dict) -> dict:
    groups = defaultdict(dict)
    check(len(draws) == len(scores) == 380)
    for row in draws:
        key = row["language"], row["mode"], row["pair"]
        check(row["cell"] not in groups[key])
        groups[key][row["cell"]] = scores[row["id"]]
    results = {}
    for mode, n in (("design", 1), ("custom", 9)):
        matched = [g for (_, k, _), g in groups.items() if k == mode]
        check(len(matched) == n * 10)
        results[mode] = _edges(matched, custom=mode == "custom")
        splits = {}
        for lang in store.LANGUAGES:
            cell = [g for (l, k, _), g in groups.items() if l == lang and k == mode]
            check(len(cell) == n)
            counts = _edges(cell, custom=mode == "custom")
            splits[lang] = {"all": counts["edges"]["highLow"]["all"],
                            "matched": counts["edges"]["highLow"]["matched"]}
        results[mode]["languages"] = splits
    return {"pitch": results, "neverGates": True, "perceptualQuality": "NOT_ASSESSED"}
