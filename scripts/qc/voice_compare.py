"""Reconstruct a previous voice study for the exact requests in a later study.

A diagnostic only. A regenerated reference can change a Clone without any change
to the target model. Account for all attempts first. Keep this distinction and
missing evidence visible in every language. Never promote a treatment.
"""
from __future__ import annotations

from collections import Counter
import math
import re

from qc import delivery, multimodal, store, voice_matrix, voice_plan, voice_rotation
from qc.speech_cache import check, identity, locked

SCHEMA = "vocello.qc.voice-comparison/1"
SCORE = ("seconds", "phoneErrorRate", "registerST", "rangeST", "anchor", "phones", "phonesB")
RESOLVED = ("finalModelLanguage", "languageTokenMode", "conditioningMode", "deliveryInstructionDigest",
            "referenceTranscriptDigest", "targetTextDigest", "modelID", "variant")
MODES = ("custom", "design", "clone")


def _load(layout: store.Layout, source: str, session: str, head: str) -> dict:
    path = multimodal.session_dir(layout, session) / "plan.json"
    check(path.absolute() == path.resolve())
    proof = store.read_json(path)
    plan, pins = proof["plan"], proof["pins"]
    check(pins["dirtyPaths"] == 0 and pins["optimization"] == "-O")
    for k, n in (("commit", 40), ("executableSHA256", 64), ("shadersSHA256", 64)):
        check(bool(re.fullmatch("[a-f0-9]{" + str(n) + "}", pins[k])))
    stages = {r["stage"] for r in plan["draws"]}
    rotation = plan.get("rotation")
    short = stages == {"references", "reuse"}
    combined = plan["schema"] == "vocello.qc.combined-design/1"
    pitch = stages == {"voices"} and not combined
    results = {}
    voice_matrix._run_locked(layout, source, session, "report", "reuse" if short else "voices",
                             head, short, results, pitch_panel=pitch, combined_design=combined, rotation=rotation)
    check(stages == set(results))
    rows, ids = {}, []
    for stage, part in results.items():
        record = part["record"]
        check(not record["runnerFailures"] and not record["errors"])
        for draw in part["draws"]:
            key = draw["id"]
            outcome = part["outcomes"][key]
            measured = record["measurements"][key]
            check(key not in rows and measured["outcome"] == outcome["outcome"])
            generated = outcome["outcome"] == "generated"
            check(generated == (key in part["takes"]))
            if generated:
                generation = outcome["result"]["generationID"]
                check(bool(generation) and outcome["pcm"] == measured["pcm"])
                ids.append(generation)
            ref = outcome.get("reference")
            audio = results["references"]["outcomes"][ref]["pcm"] if ref else None
            rows[key] = {"draw": draw, "ref": ref, "refPCM": audio, "input": outcome.get("result"),
                         "reason": outcome.get("evidence", {}).get("reason"), "measure": measured}
    check(len(rows) == len(plan["draws"]) and len(ids) == len(set(ids)))
    tag = "rotation" if rotation else "short" if short else "pitch" if pitch else "combined" if combined else "main"
    receipts = {"plan": identity(proof), "build": pins, "type": tag,
                "records": {s: identity(v["record"]) for s, v in results.items()}}
    check(len({identity(v["record"]["runners"]) for v in results.values()}) == 1)
    return {"kind": tag, "plan": plan, "receipts": receipts, "rows": rows, "ids": set(ids),
            "runners": next(iter(results.values()))["record"]["runners"]}


def _arm(draw: dict) -> str:
    """Choose the source of a rotation item without consulting any outcome or score."""
    if draw["pair"] in voice_rotation.PITCH:
        return "pitch"
    if draw["id"] in voice_rotation.KOREAN or (draw["mode"] == "clone" and draw["refLanguage"] == "korean"):
        return "short"
    return "main"


def _value(m: dict, k: str) -> float | None:
    value = m["packing"].get(k, {}).get("fastestRate") if k in ("phones", "phonesB") else m.get(k)
    check(value is None or (type(value) in (float, int) and math.isfinite(value)))
    return value


def _pair(a: dict, b: dict) -> dict:
    check(a["draw"] == b["draw"])
    draw = a["draw"]
    m, n = a["measure"], b["measure"]
    before, after = [v["outcome"] for v in (m, n)]
    result = {"id": draw["id"], "mode": draw["mode"], "language": draw["language"],
              "stage": draw["stage"], "route": draw.get("route"), "baseline": before, "candidate": after,
              "reasons": [a["reason"], b["reason"]]}
    if before != "generated" or after != "generated":
        return dict(result, comparison="undelivered")
    x, y = a["input"], b["input"]
    check(x["generationID"] != y["generationID"] and all(bool(v["refPCM"]) == (draw["mode"] == "clone")
                                                         for v in (a, b)))
    result.update(samePCM=m["pcm"] == n["pcm"], sameReferenceFile=x["referenceAudioDigest"] == y["referenceAudioDigest"],
                  sameModel=x["modelIntegrityManifestDigest"] == y["modelIntegrityManifestDigest"],
                  sameStop=m["finishReason"] == n["finishReason"])
    if a["ref"] != b["ref"] or a["refPCM"] != b["refPCM"]:
        return dict(result, comparison="changedReference")
    if any(x[k] != y[k] for k in RESOLVED):
        return dict(result, comparison="changedConditioning")
    diff = {}
    for key in SCORE:
        left, right = _value(m, key), _value(n, key)
        if left is not None and right is not None:
            diff[key] = round(right - left, 8)
    return dict(result, comparison="paired", delta=diff, content=[m["content"], n["content"]],
                languageVotes=[m["languageAgreement"], n["languageAgreement"]],
                missing=[m["missing"], n["missing"]])


def _transitions(rows: list[dict], field: str, hit: str) -> dict:
    changes = Counter()
    for row in rows:
        a, b = row[field]
        if delivery.UNAVAILABLE in (a, b):
            changes["missing"] += 1
        elif a == hit:
            changes["removed" if b != hit else "repeated"] += 1
        else:
            changes["new" if b == hit else "neither"] += 1
    return dict(changes)


def _counts(rows: list[dict], *, detail: bool = False) -> dict:
    paired = [q for q in rows if q["comparison"] == "paired"]
    common = [q for q in rows if q["comparison"] != "undelivered"]
    counts = {"attempts": len(rows), "outcomes": dict(Counter(r["baseline"] + "-" + r["candidate"] for r in rows)),
              "status": dict(Counter(r["comparison"] for r in rows)), "identicalPCM": sum(r["samePCM"] for r in paired),
              "exact": _transitions(paired, "content", "dualExact"),
              "large": _transitions(paired, "content", "dualSevere"),
              "expectedLanguage": _transitions(paired, "languageVotes", "expected"),
              "changedStop": sum(not r["sameStop"] for r in common),
              "missingModels": sum(any(r["missing"]) for r in paired)}
    if detail:
        changes = {}
        for key in SCORE:
            values = [r["delta"][key] for r in paired if key in r["delta"]]
            changes[key] = {"shared": len(values), "higher": sum(v > 0 for v in values),
                            "lower": sum(v < 0 for v in values), "maxAbsolute": max(map(abs, values), default=None)}
        counts.update(deltas=changes, changedModel=sum(not r["sameModel"] for r in common),
                      changedContainerOnly=sum(not r["sameReferenceFile"] for r in paired))
    return counts


def _compare(left: dict, right: dict) -> dict:
    panels = len(left) > 1
    if panels:
        check(set(left) == {"main", "short", "pitch"} and right["kind"] == "rotation")
        check(all(v["kind"] == k for k, v in left.items()))
    else:
        check(set(left) == {"baseline"} and identity(left["baseline"]["plan"]) == identity(right["plan"]))
    seen = set()
    for saved in [*left.values(), right]:
        check(saved["runners"] == right["runners"] and not seen.intersection(saved["ids"]))
        seen.update(saved["ids"])
    rows = []
    for name, data in right["rows"].items():
        key = _arm(data["draw"]) if panels else "baseline"
        check(name in left[key]["rows"])
        rows.append(_pair(left[key]["rows"][name], data))
    cells = {f"{lang}-{mode}": _counts([r for r in rows if r["language"] == lang and r["mode"] == mode])
             for lang in voice_plan.LANGUAGES for mode in MODES}
    check(sum(v["attempts"] for v in cells.values()) == len(rows) == len(right["plan"]["draws"]))
    modes = {mode: _counts([r for r in rows if r["mode"] == mode], detail=True) for mode in MODES}
    routes = {route: _counts([r for r in rows if r["route"] == route]) for route in voice_plan.ROUTES}
    check(sum(v["attempts"] for v in routes.values()) == modes["clone"]["attempts"])
    summary = {"part": right["plan"].get("rotation"), "fromPanels": panels, "total": _counts(rows, detail=True),
               "cells": cells, "modes": modes, "routes": routes, "neverGates": True,
               "quality": "NOT_ASSESSED", "releaseEvidence": False}
    return {"schema": SCHEMA, "summary": summary, "rows": rows, "candidate": right["receipts"],
            "baseline": {name: saved["receipts"] for name, saved in left.items()}}


def compare(layout: store.Layout, source: str, session: str, baseline: str, candidate: str,
            short: str | None, pitch: str | None, *, create: bool) -> dict:
    check((short is None) == (pitch is None))
    panels = {"main": baseline, "short": short, "pitch": pitch} if short is not None else {"baseline": baseline}
    check(len(set([session, candidate, *panels.values()])) == 2 + len(panels))
    with locked(layout) as head:
        directory = multimodal.session_dir(layout, session)
        path = directory / "voice-comparison.json"
        check(path.absolute() == path.resolve() and (not directory.exists() if create else path.is_file()))
        right = _load(layout, source, candidate, head)
        left = {k: _load(layout, source, v, head) for k, v in panels.items() if v is not None}
        result = _compare(left, right)
        if create:
            directory.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(result) == identity(store.read_json(path)["analysis"]))
    return result["summary"]
