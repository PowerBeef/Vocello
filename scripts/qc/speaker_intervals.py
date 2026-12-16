"""Diagnostic duration and timing contrasts for one-second changes of speaker.

The probe clips are independently embedded. Enrollments are always the same four-second
views, and the paired denominator requires both edits and all windows. No threshold is fit.
"""
from __future__ import annotations

from collections import Counter
from statistics import median

import numpy as np

from qc import speaker_controls, store
from qc.speech_cache import Cache, check

SCHEMA = "vocello.qc.speaker-intervals/1"
# Use half-second steps to obtain two complete searches with different time offsets.
CENTERS = tuple(range(4, 17))
ARMS = ("same1", "different1")
VIEWS = ("fourCenter", "oneCenter", "early", "late", "fourScan", "oneScan", "offsetScan")


def crops(x: np.ndarray, rate: int) -> dict[str, np.ndarray]:
    check(rate in (16000, 24000) and x.ndim == 1 and len(x) == 10 * rate and bool(np.isfinite(x).all()))
    return {str(c): x[(c - 1) * rate // 2:(c + 1) * rate // 2] for c in CENTERS}


def _assess(probes: dict[int, np.ndarray], centers: tuple[int, ...], target: np.ndarray, rival: np.ndarray) -> dict:
    check(all(probes[c].shape == target.shape == rival.shape for c in centers))
    sims = {c: round(float(np.dot(probes[c], target)), 7) for c in centers}
    low = min(sims.values())
    locations = [c for c in centers if sims[c] == low]
    # A tied search may still report target similarity, never an arbitrary location or rival.
    if len(locations) != 1:
        return {"target": low, "other": None, "center": None}
    center = locations[0]
    return {"target": low, "other": round(float(np.dot(probes[center], rival)), 7), "center": center / 2}


def _estimate(edited: dict, short: dict[int, dict], enrollments: list[dict]) -> dict:
    a, b = (e["middle4s"] for e in enrollments)
    windows = edited.get("windows") or []
    if (a is None or b is None or len(windows) != 7
            or any(w.get("start") != i or w.get("end") != i + 4 for i, w in enumerate(windows))):
        return {}
    long_views = {2 * i + 4: speaker_controls._vector(w.get("embedding")) for i, w in enumerate(windows)}
    short_views = {c: speaker_controls._vector(short.get(c, {}).get("whole")) for c in CENTERS}
    if any(x is None for x in (*long_views.values(), *short_views.values())):
        return {}
    four = {c: v for c, v in long_views.items() if v is not None}
    one = {c: v for c, v in short_views.items() if v is not None}
    return {"fourCenter": _assess(four, (10,), a, b), "oneCenter": _assess(one, (10,), a, b),
            "early": _assess(one, (9,), a, b), "late": _assess(one, (11,), a, b),
            "fourScan": _assess(four, CENTERS[::2], a, b), "oneScan": _assess(one, CENTERS[::2], a, b),
            "offsetScan": _assess(one, CENTERS[1::2], a, b)}


def measure(cache: Cache, trial: dict) -> dict:
    enrolled = [speaker_controls._read(cache, t) for t in trial["enrollments"]]
    items = trial["variants"]

    def read(name: str, seconds: int) -> dict:
        item = items[name]
        check(store.audio_sha256(item["audio"]) == item["audioSHA256"])
        return cache.read(item, seconds, roles=("speaker",)).get("speaker", {})

    scores = {arm: _estimate(read(arm, 10), {c: read(f"{arm}-{c}", 1) for c in CENTERS}, enrolled)
              for arm in ARMS if arm in items}
    return {"language": trial["language"], "sources": trial["queries"],
            "enrollments": [e["audioSHA256"] for e in trial["enrollments"]],
            "files": {n: v["audioSHA256"] for n, v in items.items()}, "results": scores}


def _arm(values: list[dict], view: str) -> dict:
    decisive = [v for v in values if v["other"] is not None]
    counts = {"preferOther": sum(v["other"] > v["target"] for v in decisive),
              "tiedSpeakers": sum(v["other"] == v["target"] for v in decisive),
              "ambiguousPosition": len(values) - len(decisive)}
    if view.endswith("Scan"):
        radius = .5 if view == "offsetScan" else 0
        counts["nearInsert"] = sum(abs(v["center"] - 5.) <= radius for v in decisive)
    return counts


def summary(rows: list[dict], lengths: dict, takes: int) -> dict:
    paired = [r for r in rows if all(set(r["results"].get(k, {})) == set(VIEWS) for k in ARMS)]
    by_view = {}
    for view in VIEWS:
        a, b = ([r["results"][k][view] for r in paired] for k in ARMS)
        drops = [x["target"] - y["target"] for x, y in zip(a, b)]
        # Descriptive only. An opponent can also occur as an enrollment in a different pair.
        rank = sum((x["target"] > y["target"]) + .5 * (x["target"] == y["target"]) for x in a for y in b)
        by_view[view] = {"lowerWhenSwapped": sum(s > 0 for s in drops), "tied": drops.count(0),
                         "medianDrop": round(median(drops), 7) if drops else None,
                         "pairwiseAUC": round(rank / len(paired) ** 2, 7) if paired else None,
                         "same": _arm(a, view), "different": _arm(b, view)}
    return {"planned": len(rows), "paired": len(paired), "unavailable": len(rows) - len(paired),
            "takes": takes, "remainingFamilies": lengths,
            "pairedByLanguage": dict(Counter(r["language"] for r in paired)), "views": by_view,
            "neverGates": True, "threshold": "NOT_ASSESSED", "generatedVoice": "NOT_ASSESSED"}
