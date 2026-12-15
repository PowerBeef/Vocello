"""Bounded diagnostics for the joined Korean projects. No scores flow back to a parent."""

from __future__ import annotations

from collections import Counter
from pathlib import Path

import quality_screen as screen
from qc import detectors, korean_block, korean_content, lanes, models, multimodal, runtime, store
from qc.speech_cache import Cache, check, identity, locked

LANE = "korean-sections"
MISSING = ("content.phoneme", "prosody.rate")


def _parents(layout: store.Layout, run: str, expected: dict) -> dict:
    check(run not in ("", ".", "..") and Path(run).name == run)
    folder = layout.runs / run
    check(folder.resolve() == folder.absolute() and folder.resolve().is_relative_to(layout.private.resolve()))
    files = ("flags.json", "takes.json", "features.json")
    check(all(not (folder / name).is_symlink() for name in files))
    flags, _, _, current, effective = lanes._load_run(layout, run, "quality-screen")
    entries = store.load_takes(folder / "takes.json")["takes"]
    check(current and len(entries) == len(expected) and {v["takeID"] for v in entries} == set(expected))
    for take in entries:
        original = expected[take["takeID"]]
        check(all(take[k] == original[k] for k in ("language", "text", "voice", "mode", "seed", "audioSHA256"))
              and Path(take["audio"]).resolve() == Path(original["audio"]).resolve()
              and take["finishReason"] == "eos")
    return {"entries": len(entries), "documents": {k: store.sha256_file(folder / k) for k in files},
            "decision": effective["decision"], "execution": flags["assessment"]["execution"],
            "errors": dict(Counter(v["detector"] for v in flags["errors"])),
            "runnerFailures": len(flags["assessment"]["runnerFailures"])}


def _map(records: list[dict], clips: list[dict], parents: dict, source: str) -> tuple[dict, list]:
    pending = {t["takeID"]: t for t in clips}
    check(len(pending) == len(clips))
    offsets: dict[tuple[str, int], tuple[int, int]] = {}
    takes, index = [], []
    for r in records:
        key = (r["arm"], r["ordinal"])
        check(key in parents)
        group = parents[key]
        start, seq = offsets.get(key, (0, 0))
        end = r["endFrame"]
        check(start == r["startFrame"] < end and r["segment"] == seq and r["pauseFrames"] >= 0)
        offsets[key] = (end + r["pauseFrames"], seq + 1)
        entry = {k: r[k] for k in ("arm", "ordinal", "segment", "startFrame", "endFrame", "pauseFrames")}
        entry["parentSHA256"] = group["audioSHA256"]
        clip = pending.pop(r["id"], None)
        if end - start > korean_content.MAX_FRAMES:
            check(r.get("unavailable") == "overLimit" and clip is None)
            index.append({**entry, "unavailable": "overLimit"})
            continue
        if clip is None:
            raise multimodal.MultimodalError("missing delivered section")
        check("unavailable" not in r and r["digest"] == clip["audioSHA256"] and clip["language"] == "korean")
        # These are delivered PCM ranges. Do not assign the parent's Fast QC or EOS to a slice.
        token = store.take_token(source, r["id"])
        takes.append({**clip, "token": token, "mode": group["mode"], "voice": group["voice"],
                      "family": group["takeID"], "cell": "delivered-section"})
        index.append({**entry, "token": token})
    check(not pending and offsets.keys() == parents.keys()
          and all(offsets[k] == (v["frames"], v["count"]) for k, v in parents.items())
          and len({t["token"] for t in takes}) == len(takes) > 0)
    return {"schema": store.TAKES_SCHEMA, "source": source, "takes": takes}, index


def _bind(layout: store.Layout, folder: Path, control: str, block: dict,
          runs: dict) -> tuple[dict, dict, korean_content.Sections]:
    content = korean_content.sections(layout, folder, control, block)
    projects = {(p.arm, p.ordinal): p for p in content.projects}
    parents, evidence = {}, {}
    for arm, number in (("control", 40), ("noise", 50)):
        plan = screen.checked_plan(layout.private / control / str(number) / "plan.json")
        check(plan["planSHA256"] == block["blocks"][arm]["receipts"]["planSHA256"])
        expected = {}
        for row in block["blocks"][arm]["projects"]:
            key = arm, row["ordinal"]
            if row["outcome"] == "refused":
                check(key not in projects)
                continue
            project = projects.pop(key)
            spec = plan["takes"][row["ordinal"]]
            check(row["outcome"] == "generated" and spec["text"] == project.take["text"]
                  and spec["mode"] == "custom" and spec["language"] == "korean")
            v = {**spec, **project.take, "count": len(project.spans), "frames": round(project.take["seconds"] * 24_000)}
            parents[key] = expected[spec["takeID"]] = v
        evidence[arm] = _parents(layout, runs[arm], expected)
    check(not projects)
    manifest, index = _map(content.analysis["records"], content.takes, parents, LANE + "-" + folder.name)
    receipt = {"contentSHA256": identity(content.analysis), "manifestSHA256": identity(manifest),
               "parentRuns": runs, "parents": evidence, "ranges": index, "delivered": len(parents),
               "refused": sum(g["outcomes"].get("refused", 0) for g in block["blocks"].values())}
    return manifest, receipt, content


def _details(flags: dict, rows: dict, takes: list[dict]) -> list:
    decisions = {v["token"]: v["assessment"] for v in flags["takes"]}
    check(len(decisions) == len(takes) and decisions.keys() == rows.keys() == {t["token"] for t in takes})
    details = []
    for t in takes:
        token = t["token"]
        assess, row = decisions[token], rows[token]
        measures = {k: assess[k] for k in MISSING}
        check(all(v["required"] and v["inputStatus"] == "complete" and not v["missingFeatures"]
                  for v in measures.values()))
        features = {k: row["features"][k]["value"] for k in ("phones.per", "rate.phones_per_second")}
        check(all(type(v) in (int, float) and 0 <= v < float("inf") for v in features.values()))
        details.append({"token": token, **features, "dimensions": measures})
    return details


def _score(layout: store.Layout, run: str, manifest: dict, *, triage: bool) -> tuple[dict, list, dict]:
    roles = ("asrA", "asrB", *korean_content.ROLES)
    cache = Cache(layout, roles) if triage else Cache(layout)
    source, takes = cache.retained(run, LANE)
    check(takes == manifest["takes"] and store.load_takes(layout.runs / run / "takes.json") == manifest)
    flags, _, rows, _, _ = lanes._load_run(layout, run, LANE)
    registry = {v["id"]: v for v in models.load_registry(layout)}
    for role, name in detectors.load_config(layout)["models"].items():
        if triage and role not in (*roles, "g2p"):
            continue
        item = flags["modelIdentities"][role]
        check(item["id"] == name and item["available"] is True and item["results"] == len(takes)
              and item["runnerSHA256"] == runtime.runner_identity(layout, registry[name]))
    return source, _details(flags, rows, takes), flags


def _triage(binding: dict, flags: dict, scan: dict) -> dict:
    """Compare whole-project sentence alerts with section checks. Neither is ground truth."""
    alerts = Counter((a["arm"], a["project"], a["section"]) for a in scan["alerts"])
    scored = {v["token"]: v["assessment"] for v in flags["takes"]}
    groups = {group: {k: Counter() for k in (*MISSING, "content.asr")} for group in ("alert", "other")}
    seen = set()
    for entry in binding["ranges"]:
        key = (entry["arm"], entry["ordinal"] + 1, entry["segment"] + 1)
        check(key not in seen)
        seen.add(key)
        group = groups["alert" if key in alerts else "other"]
        row = None if entry.get("unavailable") == "overLimit" else scored.pop(entry["token"])
        for name, counts in group.items():
            if row is None:
                counts["overLimit"] += 1
            else:
                value = row[name]
                check(value["required"])
                counts[value["decision"] if value["inputStatus"] == "complete" else "incomplete"] += 1
    check(not scored and set(alerts) <= seen and len(seen) == scan["sections"]
          and scan["projects"] == binding["delivered"] and scan["refused"] == binding["refused"])
    return {"sentences": scan["sentences"], "alerts": sum(alerts.values()), "scanSHA256": scan["analysisSHA256"],
            "sectionsWithAlerts": len(alerts), "bySection": groups}


def analyze(layout: store.Layout, args) -> dict:
    create = args.step == "prepare"
    triage = args.step == "triage"
    check(args.step in ("prepare", "record", "report", "triage") and create == bool(args.original) == bool(args.noise)
          and (not create) == bool(args.run))
    block = korean_block.analyze(layout, args.control)
    folder = multimodal.session_dir(layout, args.session)
    out = folder / "section-qc"
    with locked(layout) as head:
        check(out.resolve() == out.absolute() and out.resolve().is_relative_to(layout.private.resolve()))
        receipt, takes, result = (out / k for k in ("binding.json", "takes.json", "result.json"))
        check(all(not path.is_symlink() for path in (receipt, takes, result)))
        runs = ({"control": args.original, "noise": args.noise} if create else store.read_json(receipt)["parentRuns"])
        manifest, binding, content = _bind(layout, folder, args.control, block, runs)
        brief = {"neverGates": True, "independentEvaluation": "NOT_ASSESSED",
                 "delivered": binding["delivered"], "refused": binding["refused"],
                 "sections": len(manifest["takes"]), "overLimit": len(binding["ranges"]) - len(manifest["takes"]),
                 "parents": {k: {a: b for a, b in v.items() if a != "documents"} for k, v in binding["parents"].items()}}
        if create:
            out.mkdir(mode=0o700, exist_ok=False)
            store.write_json_atomic(takes, manifest)
            store.write_json_atomic(receipt, binding)
            return brief
        check(identity(store.read_json(receipt)) == identity(binding) and identity(store.load_takes(takes)) == identity(manifest))
        source, sections, flags = _score(layout, args.run, manifest, triage=triage)
        if triage:
            scan = korean_content._sentences(layout, folder, head, "scan", content.analysis, content.projects,
                                             content.takes, binding["refused"])
            return {**brief, "strictDecision": source["decision"], "triage": _triage(binding, flags, scan),
                    "runSHA256": identity(source), "bindingSHA256": identity(binding),
                    "availableResults": {k: v.get("results") for k, v in flags["modelIdentities"].items()}}
        report = {"schema": "vocello.qc.korean-sections/1", "bindingSHA256": identity(binding),
                  "source": source, "neverGates": True, "rows": sections}
        if args.step == "record":
            check(not result.exists())
            store.write_json_atomic(result, {"commit": head, "report": report})
        check(identity(store.read_json(result)["report"]) == identity(report))
        return {**brief, "strictDecision": source["decision"], "digest": identity(report),
                "sectionDecisions": {k: dict(Counter(row["dimensions"][k]["decision"] for row in sections))
                                     for k in MISSING}}
