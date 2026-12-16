"""Prospective matched French readings. All enrollments must replay from synthetic Design receipts."""
from __future__ import annotations

from collections import Counter
from statistics import fmean, median

import quality_screen as screen
from qc import crossed_clone, fresh_text, store, voice_matrix, voice_measure, voice_plan
from qc.speech_cache import check, identity


def requests(rule: dict, rows: list[dict], seed_set: int) -> list[dict]:
    check(seed_set in (rule["seedSet"], rule["noiseSeedSet"]) and len(rows) == 8
          and {r["language"] for r in rows} == {"french"} and len({r["textSHA256"] for r in rows}) == 8)
    draws = []
    for i, row in enumerate(rows):
        check(row["textSHA256"] == store.sha256_text(row["text"]))
        for profile in (0, 1):
            pair = f"fr-{i}-{profile}"
            for language in rule["sourceLanguages"]:
                for route in voice_plan.ROUTES:
                    cell = language + "-" + route
                    draws.append({"id": pair + "-" + cell, "cell": cell, "pair": pair, "profile": profile,
                                  "language": "french", "hint": "french", "seed": screen.take_seed(rule, seed_set, pair),
                                  "stage": "reuse", "repetition": 0, "mode": "clone", "refLanguage": language, "route": route,
                                  "script": [row["textSHA256"]], "text": row["text"]})
    check(len({r["id"] for r in draws}) == len(draws) == 64 and len({r["seed"] for r in draws}) == 16)
    return draws


def panel(layout: store.Layout, source: str, session: str, head: str, rule: dict,
          frozen: list[str] | None) -> tuple[dict, dict]:
    archive = {}
    voice_matrix._run_locked(layout, source, session, "report", "references", head, True, archive)
    stage = archive["references"]
    record = stage["record"]
    check(not record["errors"] and not record["runnerFailures"])
    selection = fresh_text.draw(layout, "french", rule["quotas"], frozen)
    draws = requests(rule, selection["rows"], rule["seedSet"])
    anchors = stage["draws"]
    chosen = voice_plan.selections(anchors + draws, record["measurements"])
    needed = set(chosen.values())
    check(None not in needed and len(needed) == 4)
    selected = [r for r in anchors if r["id"] in needed]
    refs = {r["id"]: stage["takes"][r["id"]] for r in selected}
    check(len(selected) == 4 and len({r["audioSHA256"] for r in refs.values()}) == 4
          and all(len({r["brief"] for r in selected if r["profile"] == p}) == 1 for p in (0, 1))
          and all(record["measurements"][r["id"]]["content"] == "dualExact" for r in selected))
    noise = requests(rule, selection["rows"], rule["noiseSeedSet"])
    check({r["seed"] for r in draws}.isdisjoint(r["seed"] for r in noise))
    return {"source": identity(record), "texts": selection, "picks": chosen, "rule": rule,
            "draws": selected + draws, "alternate": selected + noise}, refs


def edits(row: dict, role: str) -> float:
    coverage = row["coverage"]
    return min(1., coverage["recognizers"][role]["edits"] / coverage["units"])


def group(rows: list[dict]) -> dict:
    totals = crossed_clone._summarize(rows)
    for route, key in zip(voice_plan.ROUTES, ("audio", "transcript"), strict=True):
        clips = [r for r in rows if r["route"] == route and r["outcome"] == "generated"]
        good = [r for r in clips if r["coverage"]["joint"] is not None]
        info = totals[key]
        info["measured"] = len(good)
        info["exact"] = info["content"].get("dualExact", 0)
        info["duration"] = median(r["seconds"] for r in clips) if clips else None
        info["edit"] = {k: fmean(edits(r, k) for r in good) for k in voice_measure.ASR} if good else {}
    totals["loss"] = totals["lost"] - totals["gained"]
    return totals


def describe(draws: list[dict], measurements: dict) -> dict:
    rows = [{**r, **measurements[r["id"]]} for r in draws if r["stage"] == "reuse"]
    check(len(rows) == len(measurements) == 64)
    result = {}
    for lang in ("korean", "french"):
        items = [r for r in rows if r["refLanguage"] == lang]
        check(Counter(r["profile"] for r in items) == {0: 16, 1: 16})
        result[lang] = group(items)
        result[lang]["profiles"] = [group([r for r in items if r["profile"] == p]) for p in (0, 1)]
        # Profiles share a text. Count a text once, even when both profiles changed.
        shifts = Counter()
        for r in items:
            if r.get("content") == "dualExact":
                shifts[r["script"][0]] += 1 if r["route"] == voice_plan.ROUTES[0] else -1
        result[lang]["textsWithNetLoss"] = sum(v > 0 for v in shifts.values())
    return result


def floor(rule: dict, base: dict, noise: dict) -> dict:
    reasons = []
    observations = []
    for arm in (base, noise):
        korean, french = arm["korean"], arm["french"]
        if any(g["measured"] != 16 or any(g[k]["measured"] != 16 for k in ("audio", "transcript"))
               for g in (korean, french)):
            return {"investigate": False, "stop": ["incomplete"]}
        if korean["loss"] < rule["minNetLoss"] or korean["loss"] <= french["loss"]:
            reasons.append("insufficientCrossLanguageLoss")
        observations.append({"exact": korean["loss"], **{
            k: korean["transcript"]["edit"][k] - korean["audio"]["edit"][k] for k in voice_measure.ASR}})
    drift = {k: abs(value - observations[1][k]) for k, value in observations[0].items()}
    for key, delta in drift.items():
        if min(r[key] for r in observations) <= delta:
            reasons.append("unstable-" + key)
    return {"investigate": not reasons, "stop": sorted(set(reasons)), "drift": drift, "observed": observations}
