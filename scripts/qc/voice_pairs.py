"""Like-for-like diagnostic differences. Keep all missing outcomes and never combine competing goals."""
from __future__ import annotations

from collections import Counter, defaultdict
from statistics import median

from qc import voice_plan
from qc.speech_cache import check


def _summary(values: list) -> dict:
    available = [v for v in values if v is not None]
    return {"eligible": len(available), "unavailable": len(values) - len(available),
            "median": round(median(available), 6) if available else None,
            "higher": sum(v > 0 for v in available), "lower": sum(v < 0 for v in available),
            "tied": sum(v == 0 for v in available)}


def _contrast(a: dict, b: dict, reference: dict | None) -> dict:
    """Second minus first. Pitch distance has no interpretation as a quality label."""
    attempted = {"outcomes": a["outcome"] + "/" + b["outcome"]}
    if a["outcome"] != "generated" or b["outcome"] != "generated":
        return attempted
    if reference is not None:
        check(a["reference"] == b["reference"] and reference["outcome"] == "generated")
    content = [v["content"] for v in (a, b)]
    exact = [k == "dualExact" for k in content]
    words = ("both" if all(exact) else "lost" if exact[0] else "gained" if exact[1] else "neither")
    if any(k not in {"dualExact", "dualEdited", "singleEdited", "dualSevere"} for k in content):
        words = "unavailable"
    result = {**attempted, "exact": words, "pcmEqual": a["pcm"] == b["pcm"]}
    for key, left, right in (("rankMargin", (a.get("rank") or {}).get("margin"), (b.get("rank") or {}).get("margin")),
                             ("anchor", a.get("anchor"), b.get("anchor")),
                             ("phoneRate", a.get("phoneErrorRate"), b.get("phoneErrorRate"))):
        if left is not None and right is not None:
            result[key] = round(right - left, 6)
    if reference is not None and all(exact) and all("registerST" in v for v in (a, b, reference)):
        gap = reference["registerST"]
        result["registerDistance"] = round(abs(b["registerST"] - gap) - abs(a["registerST"] - gap), 5)
    if all(exact) and "anchor" in result:
        result["anchorExact"] = result["anchor"]
    return result


def _table(rows: list) -> dict:
    return {"planned": len(rows), "outcomes": dict(Counter(r["outcomes"] for r in rows)),
            "exact": dict(Counter(r.get("exact", "unpaired") for r in rows)),
            "pcmEqual": sum(bool(r.get("pcmEqual")) for r in rows),
            "differences": {key: _summary([r.get(key) for r in rows])
                            for key in ("rankMargin", "phoneRate", "anchor", "anchorExact", "registerDistance")}}


def comparisons(draws: list[dict], scores: dict) -> dict:
    """Match the same text, profile and seed. Never require the second delivery to exist to count a request."""
    comparisons = defaultdict(list)
    matched = defaultdict(dict)
    for row in draws:
        if row["id"] not in scores:
            continue
        if row["mode"] == "clone":
            key = (row["pair"], row["refLanguage"])
            cell = row["route"]
        elif row["mode"] == "custom" and row["cell"] in ("neutral", "instructed", "auto"):
            key = (row["pair"], None)
            cell = row["cell"]
        else:
            continue
        check(cell not in matched[key])
        matched[key][cell] = row
    for (_, ref), group in matched.items():
        check(len({(r["seed"], r["language"], r["text"]) for r in group.values()}) == 1)
        if ref is not None:
            check(set(group) == set(voice_plan.ROUTES) and len({r["profile"] for r in group.values()}) == 1)
            a, b = (scores[group[k]["id"]] for k in voice_plan.ROUTES)
            source = next(iter(group.values()))
            lang = source["language"]
            anchor = scores[a["reference"]] if a["outcome"] == "generated" else None
            entry = _contrast(a, b, anchor)
            for k in ("transcript", "transcript-cross" if source["cross"] else "transcript-same", "transcript-" + lang):
                comparisons[k].append(entry)
        else:
            check(set(group) == {"neutral", "instructed", "auto"})
            for cell in ("instructed", "auto"):
                row = group[cell]
                entry = _contrast(scores[group["neutral"]["id"]], scores[row["id"]], None)
                for k in (cell, cell + "-" + row["language"]):
                    comparisons[k].append(entry)
    return {k: _table(v) for k, v in comparisons.items()}
