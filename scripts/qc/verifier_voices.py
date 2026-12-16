"""Replay enrolled voices with two different estimators, without comparing their raw scales."""
from __future__ import annotations

from collections import Counter, defaultdict
from itertools import product
from statistics import median

from qc import fidelity, voice_measure, voice_plan
from qc.speech_cache import Cache, check, identity


def _ranks(items: list[dict]) -> dict:
    both = [r for r in items if r["a"] and r["b"]]
    return {"attempts": len(items), "delivered": sum(v["status"] == "generated" for v in items),
            "shared": len(both), "differentPCM": len({v["pcm"] for v in both}),
            "outcomes": dict(Counter(f'{v["a"]["result"]}-{v["b"]["result"]}' for v in both)),
            "exactNeitherFirst": sum(v["content"] == "dualExact" and
                                     v["a"]["result"] == v["b"]["result"] == "swapped" for v in both),
            "largeBothFirst": sum(v["content"] == "dualSevere" and
                                  v["a"]["result"] == v["b"]["result"] == "correct" for v in both)}


def _pair(a: dict, b: dict) -> dict:
    check(a["matched"] == b["matched"])
    if a["status"] != "generated" or b["status"] != "generated":
        return {"available": False}
    if a["reference"] != b["reference"]:
        return {"available": False, "differentReference": True}
    check(a["reference"] and all(v[k] is not None for v in (a, b) for k in ("anchor", "second")))
    return {"available": True, "primary": b["anchor"] - a["anchor"], "secondary": b["second"] - a["second"],
            "lost": a["content"] == "dualExact" and b["content"] != "dualExact",
            "gained": b["content"] == "dualExact" and a["content"] != "dualExact"}


def _pairs(rows: list[dict]) -> dict:
    matched = defaultdict(dict)
    for item in rows:
        if item["mode"] != "clone":
            continue
        key = item["key"]
        check(item["route"] not in matched[key])
        matched[key][item["route"]] = item
    check(all(set(r) == set(voice_plan.ROUTES) for r in matched.values()))
    trials = [_pair(*(r[k] for k in voice_plan.ROUTES)) for r in matched.values()]
    shared = [r for r in trials if r["available"]]
    both = [r for r in shared if min(r["primary"], r["secondary"]) > 0]
    return {"planned": len(trials), "shared": len(shared),
            "changedReference": sum(bool(v.get("differentReference")) for v in trials),
            "primaryHigher": sum(v["primary"] > 0 for v in shared),
            "secondHigher": sum(v["secondary"] > 0 for v in shared), "bothHigher": len(both),
            "exactLostBothHigher": sum(v["lost"] for v in both), "exactGainedBothHigher": sum(v["gained"] for v in both),
            "medianChanges": {k: median(v[k] for v in shared) if shared else None for k in ("primary", "secondary")}}


def _rows(stages: dict, vectors: dict) -> list:
    rows = []
    lookup = {k: vectors[v["audioSHA256"]] for part in stages.values() for k, v in part["takes"].items()}
    check(len(lookup) == sum(len(part["takes"]) for part in stages.values()))
    for part in stages.values():
        measurements = part["record"]["measurements"]
        outcomes = part["outcomes"]
        choices = voice_measure.galleries(part["draws"], outcomes, part["takes"])
        for draw in part["draws"]:
            key = draw["id"]
            m = measurements[key]
            other = original = None
            if key in choices:
                target, enrollment, expected = choices[key]
                bank = {k: lookup.get(v) for k, v in enrollment.items()}
                other = voice_measure._rank(lookup[key], target, bank, expected)
                original = m["rank"]
                check((other is None) == (original is None))
            row = {"language": draw["language"], "mode": draw["mode"], "content": m.get("content"),
                   "status": m["outcome"], "pcm": m.get("pcm"), "a": original, "b": other, "cell": draw["cell"]}
            if draw["mode"] == "clone":
                ref = outcomes[key]["reference"]
                second = fidelity.similarity(lookup[key], lookup[ref]) if key in lookup else None
                row.update(key=identity([draw["pair"], draw["refLanguage"]]), reference=ref,
                           matched=identity([draw[k] for k in ("language", "profile", "text", "seed")]),
                           route=draw["route"], anchor=m.get("anchor"), second=second)
            rows.append(row)
    return rows


def report(stages: dict, vectors: dict) -> tuple[dict, str]:
    rows = _rows(stages, vectors)
    languages = sorted({v["language"] for v in rows})
    keys = sorted({v["mode"] for v in rows})
    result = {"total": _ranks(rows), "pairs": _pairs(rows),
              "byMode": {k: _ranks([r for r in rows if r["mode"] == k]) for k in keys}}
    cells = {}
    for lang in languages:
        items = [v for v in rows if v["language"] == lang]
        cells[lang] = {"ranks": _ranks(items), "pairs": _pairs(items)}
    results = {k: _ranks([r for r in rows if r["mode"] == "custom" and r["cell"] == k])
               for k in ("plain", "neutral", "instructed", "low", "high")}
    return dict(result, languages=cells, builtIn=results), identity(rows)


def _contrast(group: dict, axis: int, idx: int) -> float:
    sims = []
    for pair in product((0, 1), repeat=2):
        a, b = [group[(*pair[:axis], side, *pair[axis:])][idx] for side in (0, 1)]
        value = fidelity.similarity(a, b)
        check(value is not None)
        sims.append(value)
    return sum(sims) / len(sims)


def design(part: dict, cache: Cache, vectors: dict) -> tuple[dict, str]:
    """On complete 2×2×2 groups, compare each change at fixed text, request seed and the other two settings."""
    groups = defaultdict(dict)
    for draw in part["draws"]:
        key = draw["id"]
        group = groups[draw["pair"]]
        position = draw["pitch"], draw["pace"], draw["order"]
        check(position not in group and draw["mode"] == "design" and draw["trait"] == "combined")
        if key in part["takes"]:
            clip = part["takes"][key]
            duration = part["record"]["measurements"][key]["seconds"]
            a = cache.read(clip, duration, roles=("speaker",))["speaker"]["whole"]
            group[position] = (a, vectors[clip["audioSHA256"]])
    rows = []
    for group in groups.values():
        if len(group) == 8:
            rows.append([[_contrast(group, axis, i) for axis in range(3)] for i in range(2)])
    check(len(groups) == 20 and bool(rows))
    higher = [[a[2] > max(a[0], a[1]) for a in r] for r in rows]
    return {"planned": len(groups), "complete": len(rows), "orderCloserOnBoth": sum(all(v) for v in higher),
            "orderCloser": [sum(v[i] for v in higher) for i in (0, 1)],
            "medians": {k: [median(r[i][j] for r in rows) for i in (0, 1)]
                        for j, k in enumerate(("pitch", "pace", "order"))}}, identity(rows)
