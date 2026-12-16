"""Does Voice Design preserve a pitch and a speed request together, in either order?

One branch per combination of the original two phrases. Keep all attempts separate from the
single-trait panel. Timing, vowel density and register directions never certify perceptual fit.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from itertools import product
import math
from statistics import median

import quality_screen as screen
from qc import review_reserve, store, voice_measure, voice_plan
from qc.speech_cache import check, identity

VERSION = {"name": "combined-design", "version": 1}
BITS = (0, 1)
KEYS = tuple(product(BITS, repeat=3))


def _passages(pool: list[dict], used: set, blocked: set, language: str) -> list[dict]:
    """Two fresh scripts, at the quartiles of the available simple calibration texts."""
    eligible = sorted((row for row in pool if row["language"] == language and row["split"] == "calibration"
                       and row["id"] not in used and not any(c.isdigit() for c in row["text"])
                       and review_reserve._compact(row["text"], language) not in blocked),
                      key=lambda r: (r["length"], identity([VERSION, r["id"]])))
    n = len(eligible)
    check(n >= 4)
    return [voice_plan._script([eligible[k * n // 4]]) for k in (1, 3)]


def _group(script: dict, index: int, book: dict) -> list[dict]:
    group = f"{script['language']}-joint-{index}"
    seed = screen.take_seed(VERSION, 1, group)
    result = []
    for pitch, pace, order in KEYS:
        terms = [book["traits"]["pitch"][pitch], book["traits"]["pace"][pace]]
        if order:
            terms.reverse()
        prompt = book["frames"]["design"].format(" and ".join(terms))
        cell = f"p{pitch}s{pace}o{order}"
        result.append({**script, "stage": "voices", "mode": "design", "hint": script["language"], "pair": group,
                       "cell": cell, "id": group + "-" + cell, "seed": seed, "brief": prompt, "trait": "combined",
                       "pitch": pitch, "pace": pace, "order": order})
    check(len({r["brief"] for r in result}) == 8)
    return result


def draws(layout: store.Layout, primary: list[dict], bank: list[dict], book: dict, speakers: list[str]) -> list[dict]:
    from qc import crossed_clone
    short = voice_plan._short(primary, bank)
    registers = voice_plan._pitch_panel(primary, bank, book, speakers)
    seen = {k for row in primary + short + registers for k in row["script"]}
    blocked = {review_reserve._compact(r["text"], r["language"]) for r in
               review_reserve._frame(layout, review_reserve.contract(layout))[1]}
    used = set(seen)
    for lang in crossed_clone.TARGETS:
        used.update(t["script"][0] for t in crossed_clone._texts(lang, bank, seen, blocked))
    blocked.update(review_reserve._compact(row["text"], row["language"]) for row in bank if row["id"] in used)
    texts = [t for lang in voice_plan.LANGUAGES for t in _passages(bank, used, blocked, lang)]
    check(len({review_reserve._compact(t["text"], t["language"]) for t in texts}) == len(texts) == 20)
    result = [r for i, t in enumerate(texts) for r in _group(t, i, book)]
    check(len(result) == len({r["id"] for r in result}) == 160 and len({r["seed"] for r in result}) == 20)
    return result


def bind(planned: list[dict], outcomes: dict) -> dict:
    """Check effective conditions separately, including any English diction reinforcement."""
    check(len(planned) == len(outcomes) == 160)
    spoken, conditions = defaultdict(set), defaultdict(set)
    verified = Counter()
    for d in planned:
        meta = outcomes[d["id"]]
        check(meta["outcome"] in ("refused", "generated"))
        if meta["outcome"] == "generated":
            g = d["pair"]
            result = meta["result"]
            check(result["conditioningMode"] == "voice_design" and result["finalModelLanguage"] == d["language"]
                  and result["deliveryInstructionDigest"] and result["targetTextDigest"])
            spoken[g].add(result["targetTextDigest"])
            conditions[g].add(result["deliveryInstructionDigest"])
            verified[g] += 1
    check(all(len(spoken[g]) == 1 and len(conditions[g]) == n for g, n in verified.items()))
    return {"verifiedInputs": sum(verified.values()), "groups": len(verified)}


def _pair(a: dict, b: dict, trait: str, exact: bool) -> float | None:
    """Positive is toward either a higher register or a faster rendition. Log speeds are additive."""
    if a["outcome"] != "generated" or b["outcome"] != "generated":
        return None
    if exact and not a["content"] == b["content"] == "dualExact":
        return None
    if trait == "pitch":
        if "registerST" not in a or "registerST" not in b:
            return None
        return round(b["registerST"] - a["registerST"], 4)
    check(trait == "pace")
    return round(math.log(a["seconds"] / b["seconds"]), 9)


def _packed(a: dict, b: dict) -> bool | None:
    changes = []
    for role in ("phones", "phonesB"):
        x, y = (v.get("packing", {}).get(role, {}) for v in (a, b))
        if not (x.get("available") and y.get("available")):
            return None
        changes.append(y["elapsedRate"] > x["elapsedRate"])
    return all(changes)


def _edge(group: dict, trait: str, held: int, exact: bool) -> dict:
    def lookup(side: int, order: int) -> dict:
        return group[side, held, order] if trait == "pitch" else group[held, side, order]

    arms = [(lookup(0, j), lookup(1, j)) for j in BITS]
    sides = [(lookup(i, 0), lookup(i, 1)) for i in BITS]
    effects = [_pair(a, b, trait, exact) for a, b in arms]
    order = [_pair(a, b, trait, exact) for a, b in sides]
    density = [_packed(a, b) if trait == "pace" and v is not None else None
               for (a, b), v in zip(arms, effects, strict=True)]
    lower = min((v for v in effects if v is not None), default=None)
    noise = max((abs(v) for v in order if v is not None), default=None)
    eligible = None not in effects and None not in order
    return {"effects": effects, "packed": density,
            "robust": lower > noise if eligible and lower is not None and noise is not None else None}


def _counts(edges: list[dict], trait: str) -> dict:
    values = [v for row in edges for v in row["effects"] if v is not None]
    robust = [row["robust"] for row in edges if row["robust"] is not None]
    pressure = [(v, ok) for row in edges for v, ok in zip(row["effects"], row["packed"], strict=True)
                if ok is not None]
    scale = median(values) if values else None
    if trait == "pace" and scale is not None:
        scale = math.expm1(scale) * 100
    return {"pairs": 2 * len(edges), "paired": len(values), "toward": sum(v > 0 for v in values),
            "tied": values.count(0), "medianSTorPercent": round(scale, 5) if scale is not None else None,
            "orderPairs": len(robust), "aboveOrder": sum(robust),
            "densityPairs": len(pressure), "fasterAndDenser": sum(v > 0 and ok for v, ok in pressure)}


def _combined(groups: list[dict], exact: bool) -> dict:
    by_trait = defaultdict(list)
    tests = Counter()
    for group in groups:
        check(set(group) == set(KEYS))
        rows = []
        for trait in ("pitch", "pace"):
            for b in BITS:
                row = _edge(group, trait, b, exact)
                by_trait[trait].append(row)
                rows.append(row)
        for order in BITS:
            vals = [r["effects"][order] for r in rows]
            if None not in vals:
                tests["orderAvailable"] += 1
                tests["orderToward"] += int(min(vals) > 0)
        if all(x["robust"] is not None for x in rows):
            tests["complete"] += 1
            tests["towardAll"] += int(all(min(x["effects"]) > 0 for x in rows))
            tests["aboveOrderAll"] += int(all(x["robust"] for x in rows))
    keys = ("orderAvailable", "orderToward", "complete", "towardAll", "aboveOrderAll")
    return {"planned": len(groups), **{k: tests[k] for k in keys},
            **{k: _counts(v, k) for k, v in by_trait.items()}}


def summarize(planned: list[dict], scores: dict) -> dict:
    rows = defaultdict(dict)
    membership = {}
    check(len(planned) == len(scores) == 160)
    for draw in planned:
        group = rows[draw["pair"]]
        key = tuple(draw[k] for k in ("pitch", "pace", "order"))
        check(key not in group)
        group[key] = scores[draw["id"]]
        scope = (draw["language"], draw["seed"], draw["text"])
        check(membership.setdefault(draw["pair"], scope) == scope)
    sets = {lang: [v for k, v in rows.items() if membership[k][0] == lang] for lang in voice_plan.LANGUAGES}
    check(len(rows) == 20 and all(len(g) == 2 for g in sets.values()))
    return {"combined": {"outcomes": voice_measure._count(list(scores.values())),
                         "all": _combined(list(rows.values()), False),
                         "matched": _combined(list(rows.values()), True),
                         "byLanguage": {k: {"all": _combined(v, False), "matched": _combined(v, True)}
                                        for k, v in sets.items()}},
            "neverGates": True, "perceptualQuality": "NOT_ASSESSED"}
