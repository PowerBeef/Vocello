"""Synthetic-only matched controls. Hold trials on missing evidence. Never award a product decision."""
from __future__ import annotations

import json
from pathlib import Path

import quality_screen as screen
from qc import crossed_clone, french_reading, multimodal, store, voice_matrix, voice_render
from qc.speech_cache import check, identity, locked

ARMS = ("base", "repeat", "noise")


def _pins(layout: store.Layout, head: str, rule: dict) -> dict:
    binary, build = voice_render.build(layout, head)
    machine = screen.parity.context(rule, screen.require_screen_build(binary, build))
    return {"build": build, "machine": machine}


def _bindings(directory: Path, draws: list[dict], outcomes: dict, overrides: dict) -> dict:
    """Pair against the engine's prepared input. Identical text or labels alone cannot establish this."""
    records = {}
    logs = directory / "data/diagnostics/engine"
    check(logs.resolve() == logs.absolute())
    for path in sorted(logs.glob("generations*.jsonl")):
        check(path.is_file() and not path.is_symlink())
        for line in path.read_text(encoding="utf-8").splitlines():
            row = json.loads(line)
            key = row["generationID"].lower()
            check(bool(key) and key not in records)
            records[key] = row
    bindings = {}
    for draw in draws:
        key = draw["id"]
        if key not in outcomes:
            continue
        item = outcomes[key]
        if item["outcome"] == "refused":
            bindings[key] = {"refused": item["evidence"]["reason"]}
            continue
        result = item["result"]
        row = records.pop(result["generationID"].lower())
        receipt = row["requestReceipt"]
        provenance = row["summary"]["runEnvironment"]["runtimeDebugProvenance"]
        check(provenance["internalDiagnosticsAvailable"] and provenance["masterGateRequested"]
              and provenance["activeOverrideKeys"] == sorted(overrides))
        check(receipt["seedSource"] == "requested" and receipt["seed"] == draw["seed"]
              and receipt["finalModelLanguage"] == result["finalModelLanguage"] == draw["language"]
              and receipt["modelIntegrityManifestDigest"] == result["modelIntegrityManifestDigest"]
              and receipt["conditioningMode"] == result["conditioningMode"])
        check(row["notes"]["inferenceBackend"] == "metal4"
              and row["notes"]["samplingSeedAgreement"] == "matched"
              and row["outputMetrics"]["atomicallyPublished"] is True
              and receipt["normalizedTargetTextDigest"] == result["targetTextDigest"]
              and receipt.get("referenceTranscriptDigest") == result["referenceTranscriptDigest"]
              and receipt.get("referenceAudioDigest") == result["referenceAudioDigest"])
        if draw["mode"] == "clone":
            check(screen.parity.sha(receipt["normalizedReferenceAudioDigest"]))
        bindings[key] = {"input": screen.parity.request_key(row), "pcm": item["pcm"],
                         "finish": result["finishReason"]}
    check(not any((r.get("outputMetrics") or {}).get("atomicallyPublished") for r in records.values()))
    check(bool(bindings) and set(bindings) == set(outcomes))
    return bindings


def _arm(layout: store.Layout, folder: Path, head: str, bundle: dict, originals: dict, name: str,
         *, create: bool) -> dict:
    plan, pins = bundle["plan"], bundle["pins"]
    directory = folder / (folder.name + "-" + name)
    target = directory / "analysis.json"
    check(target.absolute() == target.resolve())
    draws = plan["alternate" if name == "noise" else "draws"]
    picks = plan["picks"]
    stage = "reuse"
    if create:
        check(_pins(layout, head, plan["rule"]) == pins)
        directory.mkdir(mode=0o700, exist_ok=False)
    refs = crossed_clone._copies(directory / "references", originals, create=create)
    if create:
        voice_render.render(layout, directory, stage, draws, head, pins["build"], picks, refs, diagnostics={})
    outcomes, takes = voice_render.retained(directory, stage, draws, pins["build"], picks, refs)
    bindings = _bindings(directory / stage, draws, outcomes, {})
    record = {"arm": name, "pins": pins, "bundle": identity(bundle), "bindings": bindings,
              "render": store.sha256_file(directory / stage / "render.json")}
    if name != "repeat":
        scoring = {"draws": draws, "study": record["bundle"], "arm": name}
        info = voice_matrix._score(layout, directory, stage, takes, outcomes, scoring, refs, create=create)
        record["scores"] = info
        record["summary"] = french_reading.describe(draws, info["measurements"])
    if create:
        store.write_json_atomic(target, record)
    else:
        check(identity(store.read_json(target)) == identity(record))
    return record


def compare(rule: dict, arms: dict) -> dict:
    base = arms["base"]
    report = {"neverGates": True, "runs": {}, "summaries": {}, "refusals": {},
              "accent": "NOT_ASSESSED", "preference": "NOT_ASSESSED"}
    for name, arm in arms.items():
        report["refusals"][name] = sum("refused" in r for r in arm["bindings"].values())
        if "scores" in arm:
            info = arm["scores"]
            report["runs"][name] = {k: info[k] for k in ("run", "errors", "runnerFailures")}
            report["summaries"][name] = arm["summary"]
    if "repeat" in arms:
        report["repeat"] = arms["repeat"]["bindings"] == base["bindings"]
    if "noise" in arms:
        noise = arms["noise"]
        a, b = base["bindings"], noise["bindings"]
        matched = a.keys() == b.keys() and all(a[k].get("input") and a[k]["input"] == b[k].get("input") for k in a)
        check(noise["scores"]["runners"] == base["scores"]["runners"])
        errors = any(r["errors"] or r["runnerFailures"] for r in report["runs"].values())
        if matched and not errors and report["repeat"]:
            report["floor"] = french_reading.floor(rule, base["summary"], noise["summary"])
        else:
            report["floor"] = {"investigate": False, "stop": ["incompleteOrMismatched"]}
    return report


def analyze(layout: store.Layout, source: str, short: str, session: str, step: str) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "plan.json"
    check(step in ("plan", *ARMS, "report") and path.absolute() == path.resolve() and session != short)
    rule = store.read_json(layout.root / "config/quality-screens.json")["diagnostics"]["french-clone"]
    check(rule["recorded"] and rule["requiresSelfTest"] is True and rule["seedSet"] != rule["noiseSeedSet"])
    with locked(layout, operation="cache-only" if step == "report" else "voice-matrix") as head:
        saved = store.read_json(path) if step != "plan" else None
        manifests = saved["plan"]["texts"]["manifests"] if saved is not None else None
        plan, originals = french_reading.panel(layout, source, short, head, rule, manifests)
        if saved is None:
            pins = _pins(layout, head, rule)
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"plan": plan, "pins": pins})
            return {"plan": identity(plan), "requests": len(plan["picks"]), "neverGates": True}
        check(plan == saved["plan"])
        arms: dict[str, dict] = {}
        for name in ARMS:
            if name == "noise":
                check(arms["base"]["bindings"] == arms["repeat"]["bindings"])
            arms[name] = _arm(layout, folder, head, saved, originals, name, create=step == name)
            if name == step:
                break
        return compare(rule, arms)
