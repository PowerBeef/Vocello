"""Frozen, descriptive Clone input contrasts on the same optimized binary. Never alters a default."""

from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import sys

import quality_screen as screen
from lib import quality_parity as parity
from qc import bridge_analysis, bridge_render, clone_contrasts, clone_support, multimodal, project_evidence, review_bridge, store
from qc.speech_cache import check, identity, locked

TEXT = "clone_transcript_backed"
AUDIO = "clone_audio_only"
CONTRACT = "clone-isolation-v1.json"


def _control(layout: store.Layout, directory: str) -> tuple[dict, dict, dict, dict]:
    """Check all 192 original pairs and the retained floor before looking at a subset."""
    base = screen.managed_output_path("QVOICE_ARTIFACTS_MACOS") / "quality-screen"
    home = base / multimodal.validate_session_name(directory)
    check(home.resolve() == home.absolute())
    rule = store.read_json(layout.config / CONTRACT)
    check(rule["schema"] == "vocello.qc.clone-isolation/1" and rule["neverGates"] is True
          and rule["recorded"] and rule["source"] == "metal4-parity-clone")
    study = screen.load_screen(rule["source"])
    plans, arms = {}, {}
    for seed, arm in ((40, "base"), (41, "noise")):
        folder = home / f"seed{seed}"
        for file in (folder / "plan.json", *(folder / "arms" / arm / f"{name}.json" for name in ("arm", "takes", "scores"))):
            check(file.resolve() == file.absolute())
        plan = screen.checked_plan(folder / "plan.json")
        screen.require_parity_plan(study, plan)
        check(plan["seedSet"] == seed)
        view = screen.arm_view(folder, arm, plan)
        check(view["arm"]["optimization"] == "-O" and not view["arm"]["dirtyPaths"]
              and parity.control_digest(plan, view) == rule["controlSHA256"][str(seed)])
        inputs = screen.scoring_inputs(folder / "arms" / arm, arm, plan, view["rows"])
        scores, _, runners = screen.cached_scores(inputs, True)
        check(scores == view["scores"] and runners == view["runners"])
        plans[seed], arms[seed] = plan, view
    plan, a = plans[40], arms[40]
    repeat = screen.arm_view(home / "seed40", "repeat", plan, read_scores=False)
    check(screen.arm_identity(repeat, plan) == dict(screen.arm_identity(a, plan), arm="repeat")
          and not parity.compare(plan["takes"], a, repeat))
    floor = store.read_json(home / "seed40/compare-base-vs-noise.json")
    check(identity(floor) == rule["floorSHA256"] and floor["a"] == screen.arm_identity(a, plan)
          and floor["floorCheck"]["passed"] is True)
    screen.verify_parity_floor(argparse.Namespace(noise_run=str(home / "seed41")), study, plan, a, floor)
    check(not screen.floor_violations(study["rules"]["transparent"], floor["summary"]))
    return study, rule, plans, arms


def _cells(plans: dict[int, dict], rule: dict) -> list[tuple[str, str, list]]:
    """Fully cross four targets, and keep three same-language controls on their original reference."""
    cells = []
    for name, seed, switch, mode in (
        ("base", 40, False, TEXT), ("repeat", 40, False, TEXT), ("noise", 41, False, TEXT),
        ("swap40", 40, True, TEXT), ("swap41", 41, True, TEXT),
        ("speaker40", 40, False, AUDIO), ("speaker41", 41, False, AUDIO),
        ("both40", 40, True, AUDIO), ("both41", 41, True, AUDIO),
    ):
        plan = plans[seed]
        source = plan["takes"]
        voices = {v["voice"]: v for v in plan["voices"]}
        rows = []
        for num in rule["control"] + rule["targets"]:
            if switch and num not in rule["targets"]:
                continue
            take = dict(source[num - 1])
            if switch:
                alternate = source[rule["swap"][str(num)] - 1]
                check(alternate["language"] == take["language"] and not alternate["crossLanguage"]
                      and alternate["voice"] != take["voice"])
                take.update(voice=alternate["voice"], referenceLanguage=alternate["language"], crossLanguage=False)
            ref = voices[take["voice"]]
            check(take["referenceLanguage"] == ref["language"])
            rows.append({"case": f"probe-{num}", "request": take, "ordinal": num,
                         "variant": plan["variant"], "seedSet": seed, "repeat": int(name == "repeat"),
                         "reference": {k: ref[k] for k in ("audioSHA256", "transcript", "clipID", "source")}})
        check(len(rows) == len({r["request"]["seed"] for r in rows}) == (4 if switch else 7))
        cells.append((name, mode, rows))
    return cells


def _request(record: dict, entry: dict, mode: str) -> str:
    """Only the enrollment fields may differ within a fixed target/seed."""
    receipt, spec, ref = record["requestReceipt"], entry["request"], entry["reference"]
    clone_support.verified_text(spec, receipt)
    transcript = ref["transcript"] if mode == TEXT else ""
    check(mode in (TEXT, AUDIO) and receipt["conditioningMode"] == mode and receipt["retryAttempt"] == 0
          and receipt["seedSource"] == "requested"
          and receipt["generationID"] == record["generationID"] and record["mode"] == "clone"
          and receipt["seed"] == spec["seed"] == receipt["samplingPolicy"]["effectiveSeed"]
          and receipt["language"] == receipt["finalModelLanguage"] == spec["language"]
          and receipt["referenceAudioDigest"] == ref["audioSHA256"]
          and receipt.get("referenceTranscriptCharacters") == len(transcript)
          and receipt.get("referenceTranscriptDigest") == (store.sha256_text(transcript) if transcript else None))
    changed = {"conditioningMode", "referenceTranscriptDigest", "normalizedReferenceAudioDigest", "referenceAudioDigest"}
    return identity({key: receipt.get(key) for key in parity.REQUEST if key not in changed})


def _bind(folder: Path, mode: str, entries: list, pilot: dict | None, anchors: dict, refs: dict) -> tuple[list, list]:
    telem = folder / "data/diagnostics/engine/generations.jsonl"
    saved = folder / "outcomes.json"
    check(all(p.resolve() == p.absolute() for p in (telem, saved)))
    records = [json.loads(line) for line in telem.read_text().splitlines()]
    logs = {r["requestReceipt"]["seed"]: r for r in records}
    rows = store.read_json(saved)
    check(len(logs) == len(records) == len(rows) == len(entries) == len({r["generationID"].lower() for r in records}))
    screen.arm_evidence(telem, rows)
    results = []
    for i, (entry, row) in enumerate(zip(entries, rows, strict=True), 1):
        spec = entry["request"]
        seed, n = spec["seed"], entry["ordinal"]
        case = f"{folder.name}-{n}"
        key = (entry["seedSet"], n)
        wav = folder / f"wav/{i:02d}.wav"
        rec = logs.pop(seed)
        check(row["takeID"] == f"{entry['case']}-{entry['seedSet']}-{entry['repeat']}"
              and row["seed"] == seed and wav.resolve() == wav.absolute())
        project_evidence.verify(wav, row["outcome"], row["evidence"])
        prompt = _request(rec, entry, mode)
        check(anchors.setdefault(key, prompt) == prompt)
        receipt, notes = rec["requestReceipt"], rec["notes"]
        raw, norm = receipt["referenceAudioDigest"], receipt["normalizedReferenceAudioDigest"]
        check(parity.sha(norm) and refs.setdefault(raw, norm) == norm)
        outcome, reason = row["outcome"], row["evidence"]["reason"]
        info = {"id": case, "ordinal": n, "arm": folder.name, "mode": mode, "seedSet": entry["seedSet"],
                "outcome": outcome, "reason": reason, "requestSHA256": prompt, "enrollmentSHA256": identity([raw, norm])}
        if pilot is not None:
            source = pilot["rows"][spec["takeID"]]
            check(source["outcome"] == outcome and source.get("reason") == reason)
        if outcome == "generated":
            check(row["exit"] == 0 and row["wav"] == f"wav/{i:02d}.wav" and row["generationID"].lower() == rec["generationID"].lower()
                  and row["audioSHA256"] == store.audio_sha256(wav)
                  and row["referenceAudioDigest"] == norm and (int(notes["metal4ReferenceFrames"]) > 0) == (mode == TEXT))
            observed = parity.evidence(rec, row, wav.read_bytes(), "clone")
            if pilot is not None:
                check(observed == pilot["rows"][spec["takeID"]]["parity"])
            flags = rec["audioQC"]
            info.update(parity=observed, duration=observed["frames"] / 24000,
                        warned=bool(flags.get("flags")) or "warn" in (flags["verdict"], flags["writtenOutputVerdict"]))
        else:
            check(row["exit"] != 0 and outcome == "refused" and not (rec.get("outputMetrics") or {}).get("atomicallyPublished"))
            if reason == "generation.incomplete":
                limit = dict(row)
                parity.bind_limit(folder, {"takeID": f"{i:02d}", "seed": seed}, "clone", limit,
                                  {rec["generationID"].lower(): rec})
                if pilot is not None:
                    check(limit["boundRequest"] == pilot["rows"][spec["takeID"]]["boundRequest"])
            else:
                check(reason in (*project_evidence.QC_REASONS, "qc_rejected")
                      and rec["summary"]["runEnvironment"]["runtimeDebugProvenance"]["activeOverrideKeys"] == [parity.SWITCH])
        results.append(info)
    return results, rows


def _build(study: dict, head: str, binary: Path, control: dict) -> dict:
    build = {"commit": head, "dirtyPaths": 0, "executableSHA256": store.sha256_file(binary)}
    receipt = screen.require_screen_build(binary, build)
    build.update(environment={parity.SWITCH: "1"}, activeOverrideKeys=[parity.SWITCH],
                 parity=parity.context(study, receipt), transcriptForm="as-given", variant=study["variant"])
    parity.require_context(study, control, build)
    shader = binary.resolve().parent / "VocelloMetal4Shaders.bundle/Contents/Resources/default.metallib"
    build["shaderSHA256"] = store.sha256_file(shader)
    build["receiptSHA256"] = store.sha256_file(binary.resolve().with_name("vocello.provenance.json"))
    return build


def _observe(layout: store.Layout, root: Path, study: dict, rule: dict, cells: list, plans: dict, arms: dict,
             head: str, *, render: bool, same_speaker: dict | None = None) -> tuple[list, dict, str]:
    """Bind each completed group before starting the next, including the three original arms."""
    pilot = screen.arm_identity(arms[40], plans[40])
    contract = identity(rule)
    binary = screen.managed_output_path("QVOICE_BUILD_ROOT") / "vocello"
    paths = [root / name for name in ("build.json", "observations.json", "takes.json", "report.json")]
    check(root.resolve() == root.absolute() and all(not p.is_symlink() for p in paths))
    build_path, observations_path, manifest_path, _ = paths
    models = None
    if render:
        build = _build(study, head, binary, pilot)
        models = bridge_render.check_models(layout)
        root.mkdir(mode=0o700, exist_ok=False)
        store.write_json_atomic(build_path, {"build": build, "protocolSHA256": contract})
    else:
        doc = store.read_json(build_path)
        check(doc["protocolSHA256"] == contract)
        build = doc["build"]
        parity.require_context(study, pilot, build)

    voices = {v["voice"]: v for v in plans[40]["voices"]}
    lane = "clone-isolation"
    expected = 51
    if same_speaker is not None:
        lane = "clone-speaker"
        check(bool(same_speaker) and not (voices.keys() & same_speaker.keys())
              and [name for name, _, _ in cells] == ["base", "repeat", "noise", "alternate40", "alternate41"]
              and all(mode == TEXT for _, mode, _ in cells)
              and [len(entries) for _, _, entries in cells[:3]] == [7, 7, 7])
        expected = 21 + len(cells[3][2]) * 2
        check(21 < expected <= 35)
        voices.update(same_speaker)
    observations, items, documents = [], [], {}
    anchors, refs = {}, {}
    for name, mode, entries in cells:
        folder = root / name
        if models is not None:
            screen.verify_arm_end(build, binary)
            extra = same_speaker if name.startswith("alternate") else None
            bridge_render._arm(layout, folder, binary, entries, models, clone_probe=mode, same_speaker=extra)
        seed = entries[0]["seedSet"]
        control = arms[seed] if name in ("base", "repeat", "noise") else None
        results, rows = _bind(folder, mode, entries, control, anchors, refs)
        documents[name] = [store.sha256_file(folder / p) for p in
                           ("outcomes.json", "data/diagnostics/engine/generations.jsonl")]
        generated = bridge_analysis._inputs(folder, "wav", entries, rows, voices)
        check(len(generated) == sum(r["outcome"] == "generated" for r in results))
        if name != "repeat":
            for take in generated:
                key = f"{name}-{take['cell'].removeprefix('probe-')}"
                items.append(dict(take, takeID=key, token=store.take_token(root.name, key), cell=lane))
        observations.extend(results)
        if render:
            print(f"{name} verified {len(rows)} outcomes, {len(generated)} files", file=sys.stderr, flush=True)
    check(len(observations) == expected and len(anchors) == 14 and len(refs) == len(voices_used(cells))
          and len({x["takeID"] for x in items}) == len({x["token"] for x in items}) == len(items))
    manifest = {"schema": store.TAKES_SCHEMA, "source": lane, "takes": items}
    result = {"buildSHA256": store.sha256_file(build_path), "protocolSHA256": contract,
              "documents": documents, "manifestSHA256": identity(manifest), "observations": observations}
    if render:
        check(build == _build(study, head, binary, pilot))
        store.write_json_atomic(manifest_path, manifest)
        store.write_json_atomic(observations_path, result)
    check(identity(store.read_json(observations_path)) == identity(result)
          and store.load_takes(manifest_path) == manifest)
    return observations, manifest, identity(result)


def voices_used(cells: list) -> set:
    return {e["reference"]["audioSHA256"] for _, _, entries in cells for e in entries}


def _paired(pairs: list[tuple[dict, dict]]) -> dict:
    """Keep the historical gross endpoint and its independent coverage caveats visible."""
    def group(rows: tuple) -> dict:
        generated = [v for v in rows if v["outcome"] == "generated"]
        return {"refused": len(rows) - len(generated), "gross": sum(v["gross"] for v in rows),
                "bothUsable": sum(v["usable"] == 2 for v in generated),
                "bothHighUsable": sum(v["usable"] == 2 and v["gross"] for v in generated),
                "bothOther": sum(v["bothOther"] for v in generated),
                "bothSource": sum(v["bothSource"] for v in generated),
                "warned": sum(v["warned"] for v in generated),
                "truncated": sum(any(v["truncated"]) for v in generated)}
    check(bool(pairs))
    for a, b in pairs:
        check((a["seedSet"], a["ordinal"], a["requestSHA256"]) == (b["seedSet"], b["ordinal"], b["requestSHA256"]))
        check((a["mode"] != b["mode"]) != (a["enrollmentSHA256"] != b["enrollmentSHA256"]))
    before, after = zip(*pairs, strict=True)
    common = [(a, b) for a, b in pairs if a["outcome"] == b["outcome"] == "generated"]
    return {"plannedPairs": len(pairs), "before": group(before), "after": group(after),
            "newGross": sum(not a["gross"] and b["gross"] for a, b in pairs),
            "resolvedGross": sum(a["gross"] and not b["gross"] for a, b in pairs),
            "newRefusals": sum(a["outcome"] == "generated" and b["outcome"] == "refused" for a, b in pairs),
            "bothDelivered": len(common),
            "similarityLower": sum(b["wholeSimilarity"] < a["wholeSimilarity"] for a, b in common),
            "lowerDespiteFewerEdits": sum(b["wholeSimilarity"] < a["wholeSimilarity"] and
                a["usable"] == b["usable"] == 2 and min(b["rates"]) < min(a["rates"]) for a, b in common)}


def _contrast(rule: dict, rows: list) -> dict:
    indexed = {r["id"]: r for r in rows}
    check(len(rows) == len(indexed) == 44)
    def compare(left, right, targets):
        return _paired([(indexed[f"{a}-{i}"], indexed[f"{b}-{i}"])
                        for i in targets for a, b in zip(left, right, strict=True)])
    baseline, swapped = ("base", "noise"), ("swap40", "swap41")
    audio, both = ("speaker40", "speaker41"), ("both40", "both41")
    return {"targetMode": compare(baseline, audio, rule["targets"]),
            "controlMode": compare(baseline, audio, rule["control"]),
            "swappedMode": compare(swapped, both, rule["targets"]),
            "textReference": compare(baseline, swapped, rule["targets"]),
            "audioReference": compare(audio, both, rule["targets"])}


def _report(layout: store.Layout, run: str, references: str, rule: dict, voices: list,
            observations: list, manifest: dict, digest: str) -> dict:
    source, _, refs = clone_contrasts._references(layout, references, voices)
    languages = {v["voice"]: v["language"] for v in voices}
    report, rows = _measure(layout, run, manifest, refs, languages, observations)
    return {**report, "referenceSource": source, "observationsSHA256": digest, "comparisons": _contrast(rule, rows),
            "rows": rows, "independentEvaluation": "NOT_ASSESSED", "adoption": "not-applicable"}


def _measure(layout: store.Layout, run: str, manifest: dict, refs: dict, languages: dict,
             observations: list) -> tuple[dict, list]:
    report = clone_contrasts._report(layout, run, manifest, refs, reference_languages=languages)
    scores, _, _ = screen.cached_scores(manifest["takes"], True)
    metrics = {r["id"]: r for r in report.pop("results")}
    rows = []
    for result in observations:
        if result["arm"] == "repeat":
            continue
        key = result["id"]
        if result["outcome"] == "refused":
            rows.append({**result, "gross": True})
            continue
        score, extra = scores.pop(key), metrics.pop(key)
        rates = [score["errorRate"][m] for m in screen.ASR_MODELS]
        check(all(isinstance(v, (float, int)) and 0 <= v < float("inf") for v in rates)
              and abs(score["speakerSimilarity"] - extra["wholeSimilarity"]) < 1e-5
              and abs(result["duration"] - extra["seconds"]) < 0.001)
        gross = min(rates) >= screen.GROSS_ERROR_RATE or bool(score.get("tooShortToScore"))
        rows.append({**result, **extra, "gross": gross, "screenRates": rates})
    check(not metrics and not scores)
    return report, rows


def design(layout: store.Layout, directory: str) -> tuple[dict, dict, dict, dict, list]:
    study, rule, plans, arms = _control(layout, directory)
    cells = _cells(plans, rule)
    check(review_bridge.fingerprint(layout, cells) == rule["binding"])
    return study, rule, plans, arms, cells


def analyze(layout: store.Layout, directory: str, step: str, session: str | None,
            run: str | None = None, references: str | None = None) -> dict:
    check(step in ("plan", "render", "verify", "report") and (step == "plan") == (session is None)
          and (step == "report") == (run is not None) == (references is not None))
    with locked(layout, operation="clone-isolation" if step == "render" else "cache-only") as head:
        study, rule, plans, arms, cells = design(layout, directory)
        summary = {"step": step, "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
                   "attempts": sum(len(v) for _, _, v in cells), "pilotPairs": len(plans[40]["takes"])}
        if session is None:
            return summary
        root = multimodal.session_dir(layout, session)
        observations, manifest, digest = _observe(layout, root, study, rule, cells, plans, arms, head,
                                                  render=step == "render")
        main = [r for r in observations if r["arm"] != "repeat"]
        summary.update(outcomes=dict(Counter(r["outcome"] for r in main)), observationsSHA256=digest)
        if run is not None and references is not None:
            report = _report(layout, run, references, rule, plans[40]["voices"], observations, manifest, digest)
            path = root / "report.json"
            if not path.exists():
                store.write_json_atomic(path, {"commit": head, "report": report})
            check(identity(store.read_json(path)["report"]) == identity(report))
            summary["comparisons"] = report["comparisons"]
        return summary
