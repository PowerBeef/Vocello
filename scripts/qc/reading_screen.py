"""Synthetic-only matched controls. Hold trials on missing evidence. Never award a product decision."""
from __future__ import annotations

import json
from pathlib import Path

import quality_screen as screen
from qc import crossed_clone, french_layout, french_reading, multimodal, store, voice_matrix, voice_render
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
        if overrides:
            bindings[key]["trace"] = french_layout.trace(row["notes"], provenance["activeOverrideDigest"], overrides,
                                                        clone=draw["mode"] == "clone")
    check(not any((r.get("outputMetrics") or {}).get("atomicallyPublished") for r in records.values()))
    check(bool(bindings) and set(bindings) == set(outcomes))
    return bindings


def _arm(layout: store.Layout, folder: Path, head: str, bundle: dict, originals: dict, name: str,
         *, create: bool, replay: dict, control: dict | None = None, padding: bool = False,
         deferred: bool = False) -> dict:
    plan, pins = bundle["plan"], bundle["pins"]
    directory = folder / (folder.name + "-" + name)
    target = directory / "analysis.json"
    check(target.absolute() == target.resolve())
    draws = plan["alternate" if name == "noise" else "draws"]
    picks = plan["picks"]
    stage = "reuse"
    overrides = {}
    if name in ("candidate", "control"):
        # The original native layout probe is retired. Never regenerate it.
        check(not (padding and deferred) and (not create or padding or deferred))
        pins = _pins(layout, head, plan["rule"]) if create else store.read_json(target)["pins"]
        check(pins["machine"] == bundle["pins"]["machine"]
              and pins["build"]["shadersSHA256"] == bundle["pins"]["build"]["shadersSHA256"]
              and pins["build"]["commit"] != bundle["pins"]["build"]["commit"])
        overrides = french_layout.TRACE
        if name == "candidate":
            check(control is not None and pins == control["pins"])
            probe = french_layout.PADDING if padding else french_layout.ALTERNATE
            overrides = overrides | (french_layout.DEFERRED if deferred else probe)
    if create:
        check(_pins(layout, head, plan["rule"]) == pins)
        directory.mkdir(mode=0o700, exist_ok=False)
    refs = crossed_clone._copies(directory / "references", originals, create=create)
    if create:
        voice_render.render(layout, directory, stage, draws, head, pins["build"], picks, refs, diagnostics=overrides)
    outcomes, takes = voice_render.retained(directory, stage, draws, pins["build"], picks, refs)
    bindings = _bindings(directory / stage, draws, outcomes, overrides)
    record = {"arm": name, "pins": pins, "bundle": identity(bundle), "bindings": bindings,
              "render": store.sha256_file(directory / stage / "render.json")}
    if name not in ("repeat", "control"):
        scoring = {"draws": draws, "study": record["bundle"], "arm": name}
        info = voice_matrix._score(layout, directory, stage, takes, outcomes, scoring, refs, create=create)
        record["scores"] = info
        record["summary"] = french_reading.describe(draws, info["measurements"])
    if create:
        store.write_json_atomic(target, record)
    else:
        check(identity(store.read_json(target)) == identity(record))
        if name in ("base", "noise", "candidate"):
            replay[name] = {"refs": refs, "takes": takes, "parent": identity(record),
                            "anchors": [r for r in draws if r["stage"] == "references"],
                            "draws": {r["id"]: r for r in draws if r["stage"] == "reuse"},
                            "scores": record["scores"]["measurements"]}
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


def analyze(layout: store.Layout, source: str, short: str, session: str, step: str, *,
            verify: str | None = None, record: bool = False, padding: str | None = None,
            deferred: str | None = None) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "plan.json"
    check(step in ("plan", *ARMS, "report", "compare", "padding", "deferred")
          and path.absolute() == path.resolve() and session != short)
    rule = store.read_json(layout.root / "config/quality-screens.json")["diagnostics"]["french-clone"]
    check(rule["recorded"] and rule["requiresSelfTest"] is True and rule["seedSet"] != rule["noiseSeedSet"])
    reading = step in ("report", "compare")
    check(padding is None or deferred is None)
    trial_name = padding if padding is not None else deferred
    if trial_name is not None or step in ("padding", "deferred"):
        collection = "padding" if padding is not None else "deferred"
        check(bool(trial_name) and trial_name not in (short, session, source, verify))
        check((step == collection and verify is None) or (step == "compare" and bool(verify)))
    check((verify is None and not record) or (bool(verify) and reading and verify not in (short, session)))
    with locked(layout, operation="cache-only" if reading and not record else "voice-matrix") as head:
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
        replay: dict[str, dict] = {}
        for name in ARMS:
            if name == "noise":
                check(arms["base"]["bindings"] == arms["repeat"]["bindings"])
            arms[name] = _arm(layout, folder, head, saved, originals, name, create=step == name, replay=replay)
            if name == step:
                break
        result = compare(rule, arms)
        if step in ("compare", "padding", "deferred"):
            check(result["floor"]["investigate"])
            trial, create = folder, step != "compare"
            if trial_name:
                trial = multimodal.session_dir(layout, trial_name)
                key = "french-deferred" if deferred else "french-boundary"
                policy = store.read_json(screen.CONFIG)["diagnostics"][key]
                check(policy["recorded"] and trial.resolve() == trial.absolute())
                saved = {**saved, "boundary": policy, "parent": session}
                if create:
                    trial.mkdir(mode=0o700, exist_ok=False)
            control = _arm(layout, trial, head, saved, originals, "control", create=create, replay=replay,
                           padding=bool(padding), deferred=bool(deferred))
            check(french_layout.control_matches(arms["base"]["bindings"], control["bindings"]))
            arms["control"] = control
            arms["candidate"] = _arm(layout, trial, head, saved, originals, "candidate", create=create, replay=replay,
                                     control=control, padding=bool(padding), deferred=bool(deferred))
            result = compare(rule, arms)
            result["layout"] = french_layout.evaluate(rule, plan["draws"], arms, result["floor"], padding=bool(padding))
            if trial_name:
                result["layout"]["investigateFurther"] = False
                result["requiresWitness"] = True
            replay.pop("noise")
        if verify:
            from qc import french_checks
            check(all(not run["errors"] and not run["runnerFailures"] for run in result["runs"].values()))
            result["witness"] = french_checks.analyze(layout, source, session, verify, replay, head,
                                                      create=record, trial=trial_name)
            if trial_name:
                result["layout"] = french_layout.include_witness(result["layout"], result["witness"], rule)
                result["requiresWitness"] = False
        return result
