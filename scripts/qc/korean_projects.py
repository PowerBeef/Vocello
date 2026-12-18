"""New fixed Korean projects using the existing Mac planner, Fast QC and assembly evidence."""
from __future__ import annotations

import argparse
from collections import Counter
from contextlib import redirect_stdout
import io
import os
import shutil
from pathlib import Path

import quality_screen as screen
from qc import bridge_render, detectors, fresh_text, korean_block, korean_omissions, lanes, long_form_spans
from qc import long_phones, models, multimodal, project_evidence, reading_screen, store, voice_render
from qc import review_reserve as reserve
from qc.speech_cache import Cache, check, identity, locked

LANE = "korean-projects"
ARM = "baseline"


def build(rule: dict, material: dict) -> dict:
    per, count, seeds = rule["sentencesPerProject"], rule["projectCount"], rule["seedSets"]
    rows = material["rows"]
    check(len(set(seeds)) == len(seeds) == 2 and len(rule["quotas"]) == 2 and per % 2 == 0
          and per >= 2 and count >= 2 and len(rows) == len({r["textSHA256"] for r in rows}) == count*per)
    low, high = rule["quotas"]
    check(low[2] == high[2] and low[2]*2 == len(rows) and low[1] < high[0])
    for i, row in enumerate(rows):
        a, b, _ = low if i < low[2] else high
        check(rule["language"] == row["language"] == "korean" and row["textSHA256"] == store.sha256_text(row["text"])
              and fresh_text.eligible(row["text"]) and a <= len(screen.normalized_units(row["text"], "korean")) <= b)
    mixed = [r for pair in zip(rows[:low[2]], rows[low[2]:], strict=True) for r in pair]
    takes = []
    for j in range(count):
        parts = [r["text"] for r in mixed[j*per:(j+1)*per]]
        text = " ".join(parts)
        check(korean_omissions._parts(text) == parts)
        key = f"ko-{j+1:02d}"
        for k, seed_set in enumerate(seeds):
            takes.append({"takeID": key + f"-{k+1}", "voice": key, "scriptID": identity(parts), "text": text,
                          "seed": screen.take_seed(rule, seed_set, key), "replicate": k+1,
                          **{name: rule[name] for name in ("mode", "speaker", "variation", "language")}})
    check(len(takes) == len({t["seed"] for t in takes}) == 2*count)
    plan = {"screen": rule["name"], "kind": "long-form", "variant": rule["variant"], "voices": [], "takes": takes,
            "longForm": rule["longForm"], "material": material, "rule": rule}
    return dict(plan, planSHA256=identity(plan))


def _prior_projects(layout: store.Layout, rule: dict, frozen: dict | None) -> tuple[dict, set[str]]:
    """Include planned text even when neither seed delivered a recording."""
    root = multimodal.multimodal_root(layout)
    paths = (sorted(root.glob("*/plan.json")) if frozen is None else
             [multimodal.session_dir(layout, name) / "plan.json" for name in sorted(frozen)])
    plans, blocked = {}, set()
    for path in paths:
        check(path.resolve() == path.absolute() and path.is_file())
        bundle = store.read_json(path)
        prior = bundle.get("plan") if isinstance(bundle, dict) else None
        if not isinstance(prior, dict) or prior.get("screen") != rule["name"]:
            continue
        check(build(rule, prior["material"]) == prior)
        plans[path.parent.name] = prior["planSHA256"]
        blocked.update(reserve._compact(r["text"], "korean") for r in prior["material"]["rows"])
    check(frozen is None or frozen == plans)
    return plans, blocked


def _render(layout: store.Layout, folder: Path, bundle: dict, head: str) -> None:
    plan, pins = bundle["plan"], bundle["pins"]
    check(reading_screen._pins(layout, head, plan["rule"]) == pins)
    binary, build_receipt = voice_render.build(layout, head)
    check(build_receipt == pins["build"])
    root = folder / ARM
    data = root / "data"
    root.mkdir(mode=0o700, exist_ok=False)
    data.mkdir()
    (root / "wav").mkdir()
    assets = voice_render._copy_assets(layout, bridge_render.check_models(layout), data)
    arm = dict(build_receipt, arm=ARM, schemaVersion=screen.SCHEMA_VERSION, environment={}, planSHA256=plan["planSHA256"])
    env = {k: v for k, v in os.environ.items() if not k.startswith(screen.PASS_THROUGH_PREFIXES)}
    env["QWENVOICE_DEBUG"] = "1"
    common = ["--data-dir", str(data), "--json", "--quiet", "--no-input"]
    with redirect_stdout(io.StringIO()):
        screen.run_long_form_arm(argparse.Namespace(arm=ARM), plan, arm, root, binary, env, common)
    check(voice_render.build(layout, head)[1] == build_receipt)
    check(assets == data / "models" and assets.absolute() == assets.resolve())
    shutil.rmtree(assets)


def _verified_files(root: Path, bundle: dict) -> tuple[dict, dict]:
    plan = bundle["plan"]
    index = root / "takes.json"
    check(all(p.resolve() == p.absolute() for p in (index, root / "arm.json", root / "wav")))
    receipt = store.read_json(root / "arm.json")
    rows = store.read_json(index)
    check(rows["schemaVersion"] == receipt["schemaVersion"] == screen.SCHEMA_VERSION
          and all(receipt[k] == v for k, v in bundle["pins"]["build"].items()) and receipt["complete"] is True
          and receipt["arm"] == rows["arm"] == ARM and receipt["planSHA256"] == plan["planSHA256"]
          and receipt["activeOverrideKeys"] == [] and receipt["environment"] == {} and receipt["overridesNotRead"] == []
          and receipt["projectEvidenceSHA256"] == store.sha256_file(index) and receipt["outcomes"]["failed"] == 0)
    outcomes, saved = {}, {}
    check(len(plan["takes"]) == len(rows["takes"]))
    for spec, row in zip(plan["takes"], rows["takes"], strict=True):
        key = spec["takeID"]
        check(key == row["takeID"] and spec["seed"] == row["seed"] and key not in outcomes)
        wav = root / "wav" / (key + ".wav")
        check(row["outcome"] in ("refused", "generated") and row["reason"] == row["evidence"]["reason"])
        project_evidence.verify(wav, row["outcome"], row["evidence"])
        if row["outcome"] == "generated":
            check(row["exit"] == 0 and row["wav"] == str(wav.relative_to(root))
                  and row["pcmSHA256"] == screen.pcm_digest(wav)
                  and row["evidence"]["project"]["source"] == "assembly"
                  and row["evidence"]["finishReasons"] == ["eos"] * row["segments"]["count"])
            long_form_spans.verify_assembly(project_evidence.read_saved(wav), wav)
        else:
            check(row["exit"] != 0 and row["evidence"]["reason"] not in (None, "unknown"))
        outcomes[key] = row
        saved[key] = project_evidence.read_saved(wav)
    actual = {p.name for p in (root / "wav").glob("*.wav")}
    check(actual == {k + ".wav" for k, r in outcomes.items() if r["outcome"] == "generated"}
          and len(actual) == receipt["outcomes"]["generated"]
          and len(outcomes)-len(actual) == receipt["outcomes"]["refused"])
    return outcomes, saved


def _evidence(root: Path, bundle: dict) -> tuple[dict, dict]:
    plan = bundle["plan"]
    outcomes, saved = _verified_files(root, bundle)
    terminals = korean_block._terminals(root)
    for record in terminals.values():
        provenance = record["summary"]["runEnvironment"]["runtimeDebugProvenance"]
        check(provenance["activeOverrideKeys"] == [] and provenance["internalDiagnosticsAvailable"]
              and provenance["masterGateRequested"] and record["notes"]["inferenceBackend"] == "metal4")
    templates = {s["scriptID"]: saved[s["takeID"]].document["plan"] for s in plan["takes"]
                 if outcomes[s["takeID"]]["outcome"] == "generated"}
    facts, passed, unresolved = [], {}, 0
    for spec in plan["takes"]:
        key, script = spec["takeID"], spec["scriptID"]
        row, project = outcomes[key], saved[key]
        complete = row["outcome"] == "generated"
        fact = {"outcome": row["outcome"], "stop": row["evidence"]["stopIndex"], "script": script,
                "replicate": spec["replicate"], "evidence": identity(row)}
        facts.append(fact)
        template = project.document.get("plan") or templates.get(script)
        if not template:
            # No plan for a refused pair. Preserve the receipts without inferring spoken positions.
            check(not complete)
            unresolved += 1
            continue
        spans = long_form_spans.bind(template, spec["text"], spec["language"], spec["seed"], project)
        check(len(spans) >= 2 and [t for s in spans for t in korean_omissions._parts(s.text)]
              == korean_omissions._parts(spec["text"]))
        if not complete:
            # A refusal can stop the rest of the batch. Do not manufacture absent terminal rows.
            fact["terminals"] = [identity(terminals.pop(s.seed)) for s in spans if s.seed in terminals]
            continue
        records = {r["index"] - 1: r for r in project.document["execution"]["segments"]}
        check(set(records) == set(project.paths) == set(range(len(spans))))
        fact["segments"] = [korean_block._terminal(terminals.pop(s.seed), spec, s, j, records[j])
                            for j, s in enumerate(spans)]
        passed[key] = row
    check(unresolved > 0 or not terminals)
    entries = screen.scoring_inputs(root, ARM, plan, passed)
    for row in entries:
        # Require EOS on every verified constituent even when the CLI omits the aggregate field.
        check(row["finishReason"] in ("eos", None))
        row.update(cell="long-form", finishReason="eos")
    check([r["takeID"] for r in entries] == list(passed))
    evidence = {"parent": identity(bundle), "arm": store.sha256_file(root / "arm.json"), "facts": facts,
                "unbound": unresolved, "unassignedTerminals": identity(terminals)}
    return evidence, {"schema": store.TAKES_SCHEMA, "source": root.parent.name, "takes": entries}


def _score(layout: store.Layout, folder: Path, manifest: dict, evidence: dict, *, create: bool) -> dict:
    takes, marker = folder / "takes.json", folder / "score.json"
    check(all(p.resolve() == p.absolute() for p in (takes, marker)))
    if create:
        check(not marker.exists())
        if not takes.exists():
            store.write_json_atomic(takes, manifest)
    check(store.load_takes(takes) == manifest)
    if create:
        registry = {m["id"]: m for m in models.load_registry(layout)}
        config = detectors.load_config(layout)
        roles = detectors.lane_roles(config, LANE)
        ids = [config["models"][k] for k in roles]
        pins = models.verify_models(layout, [registry[m] for m in ids])
        check({r["model"] for r in pins} == set(ids) and all(r["status"] == "ok" for r in pins))
        run = lanes.run(layout, str(takes), LANE, roles=roles, echo=lambda _: None).name
        documents = {name: store.sha256_file(layout.runs / run / name)
                     for name in ("takes.json", "flags.json", "features.json")}
        store.write_json_atomic(marker, {"run": run, "inputs": identity(evidence), "documents": documents})
    record = store.read_json(marker)
    check(record["inputs"] == identity(evidence))
    run = record["run"]
    check(Path(run).name == run and run not in ("", ".", ".."))
    cache = Cache(layout, (*long_phones.ASR, *long_phones.ROLES))
    rows, docs = long_phones._sources(layout, run, cache)
    check(rows == manifest["takes"] and docs == record["documents"])
    flags = store.read_json(layout.runs / run / "flags.json")
    assessment = flags["assessment"]
    return {"run": run, "lane": LANE, "documents": docs, "scoringSHA256": flags["scoringSHA256"],
            "execution": assessment["execution"], "coverage": assessment["coverage"], "decision": assessment["decision"],
            "errors": len(flags["errors"]), "runnerFailures": len(assessment["runnerFailures"]),
            "durationRejections": flags["models"]["phonesB"]["failed"] if assessment["runnerFailures"] else 0}


def draw_plan(layout: store.Layout, rule: dict, saved: dict | None) -> dict:
    # Older draws only excluded scored manifests. Keep those plans byte-for-byte replayable.
    prior, blocked = _prior_projects(layout, rule, saved.get("priorProjects", {}) if saved is not None else None)
    material = fresh_text.draw(layout, rule["language"], rule["quotas"],
                               saved["manifests"] if saved is not None else None, planned=blocked)
    if saved is None or "priorProjects" in saved:
        material["priorProjects"] = prior
    return build(rule, material)


def analyze(layout: store.Layout, session: str, step: str) -> dict:
    folder = multimodal.session_dir(layout, session)
    file = folder / "plan.json"
    bound = folder / "bindings.json"
    check(step in ("plan", "render", "bind", "score", "report") and
          all(p.absolute() == p.resolve() for p in (file, bound)))
    with locked(layout, operation="cache-only" if step == "report" else "voice-matrix") as head:
        rule = store.read_json(screen.CONFIG)["diagnostics"]["korean-passages"]
        check(rule["recorded"] and rule["longForm"] == "always" and rule["mode"] == "custom")
        bundle = store.read_json(file) if step != "plan" else None
        plan = draw_plan(layout, rule, bundle["plan"]["material"] if bundle is not None else None)
        if bundle is None:
            pins = reading_screen._pins(layout, head, rule)
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(file, {"plan": plan, "pins": pins})
            return {"plan": plan["planSHA256"], "attempts": len(plan["takes"]),
                    "freshSentences": len(plan["material"]["rows"]), "neverGates": True}
        check(plan == bundle["plan"])
        if step == "render":
            _render(layout, folder, bundle, head)
        evidence, manifest = _evidence(folder / ARM, bundle)
        if step in ("render", "bind"):
            check(not bound.exists() and not (folder / "score.json").exists())
            store.write_json_atomic(bound, evidence)
        else:
            check(identity(evidence) == identity(store.read_json(bound)))
        facts = evidence["facts"]
        segments = [t for r in facts for t in r.get("segments", [])]
        result = {"attempts": len(facts), "delivered": len(manifest["takes"]),
                  "refused": sum(r["outcome"] == "refused" for r in facts), "noTemplate": evidence["unbound"],
                  "deliveredSegments": len(segments), "secondsBeforeJoining": sum(t["seconds"] for t in segments),
                  "writtenQC": dict(Counter(t["writtenQC"] for t in segments)), "neverGates": True}
        if step in ("score", "report") and manifest["takes"]:
            result["quality"] = _score(layout, folder, manifest, evidence, create=step == "score")
        return result
