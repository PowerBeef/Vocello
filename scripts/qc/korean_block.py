"""Bind each Korean project to all of its generation terminals, including concurrent failures."""

from __future__ import annotations

from collections import Counter
import json
from pathlib import Path

import quality_screen as screen
from qc import long_form_spans, multimodal, project_evidence, store, text_coverage
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked


def _terminals(root: Path) -> dict[int, dict]:
    path = root / "data/diagnostics/engine/generations.jsonl"
    check(path.resolve() == path.absolute() and path.is_file())
    records = [json.loads(line) for line in path.read_text().splitlines()]
    lookup = {item["requestReceipt"]["seed"]: item for item in records}
    check(len({t["generationID"] for t in records}) == len(records) == len(lookup) > 0)
    return lookup


def _terminal(item: dict, request: dict, span: long_form_spans.Span, index: int, saved: dict | None) -> dict:
    receipt, qc = item["requestReceipt"], item["audioQC"]
    verdict = qc["writtenOutputVerdict"]
    check(receipt["language"] == receipt["finalModelLanguage"] == request["language"] == "korean"
          and receipt["speakerID"] == request["speaker"] and receipt["conditioningMode"] == "custom_voice"
          and receipt["normalizedTargetTextDigest"] == store.sha256_text(span.text)
          and receipt["normalizedTargetTextCharacters"] == len(span.text)
          and receipt["seed"] == receipt["samplingPolicy"]["effectiveSeed"] == span.seed
          and receipt["retryAttempt"] == 0 and receipt["generationID"] == item["generationID"]
          and receipt["streaming"] is item["usedStreaming"] is (index == 0)
          and verdict in ("pass", "warn", "fail") and (saved is None) == (verdict == "fail"))
    seconds = qc["durationSeconds"]
    check(text_coverage.valid_time(seconds) and seconds > 0
          and all(type(qc[k]) is int and 0 <= qc[k] <= seconds * 1000
                  for k in ("longestSilenceMS", "longestSilenceStartMS")))
    if saved is not None:
        duration = saved["audioDurationSeconds"] if "audioDurationSeconds" in saved else saved["durationSeconds"]
        check(saved["generationID"].lower() == item["generationID"].lower()
              and int(saved["effectiveSeed"]) == span.seed and saved["segmentID"] == span.segment_id
              and item["finishReason"] == "eos"
              and text_coverage.valid_time(duration) and abs(duration - seconds) <= 0.001)
    else:
        check(item["finishReason"] == "failed"
              and item["notes"]["nativeRuntimeFailureCode"] == "audio.quality_rejected")
    return {"index": index, "seconds": seconds, "writtenQC": verdict,
            "categories": project_evidence.categories(qc["flags"]), "silenceMS": qc["longestSilenceMS"],
            "startMS": qc["longestSilenceStartMS"],
            "policySHA256": identity([receipt[k] for k in ("modelIntegrityManifestDigest", "speechTokenizerDigest",
                                                           "modelRuntimeIdentity", "samplingPolicy")])}


def _coverage(cache: Cache, take: dict, spans: list[long_form_spans.Span]) -> dict:
    samples, hz = read_wav_mono_float(take["audio"])
    outputs = cache.read(take, len(samples) / hz, roles=("asrA", "asrB"))
    regions = {}
    for i, span in enumerate(spans):
        for key, (a, b) in text_coverage.regions(span.text, "korean").items():
            regions[f"{i}-{key}"] = span.start + a, span.start + b
    return text_coverage.compare(take["text"], "korean", len(samples) / hz, outputs, extra=regions)


def _bind(root: Path, plan: dict, view: dict, templates: dict, cache: Cache | None) -> tuple[list[dict], dict]:
    records = _terminals(root)
    inputs = {}
    if cache is not None:
        scoring = screen.scoring_inputs(root, view["arm"]["arm"], plan, view["rows"])
        scores, _, runners = screen.cached_scores(scoring, True)
        check(scores == view["scores"] and runners == view["runners"])
        inputs = {t["takeID"]: t for t in scoring}
    summaries = []
    for ordinal, spec in enumerate(plan["takes"]):
        key = spec["takeID"]
        row = view["rows"][key]
        path = root / "wav" / (key + ".wav")
        project = project_evidence.read_saved(path)
        check(project.snapshot == row["evidence"]["project"])
        complete = row["outcome"] == "generated"
        doc = project.document
        check(complete == ("plan" in doc))
        if complete:
            long_form_spans.verify_assembly(project, path)
        spans = long_form_spans.bind(doc.get("plan") or templates[spec["scriptID"]], spec["text"],
                                     spec["language"], spec["seed"], project)
        saved = {s["index"] - int(complete): s for s in doc.get("execution", doc).get("segments", [])}
        check(set(saved) == set(project.paths) and len(spans) == 2)
        parts = [_terminal(records.pop(span.seed), spec, span, j, saved.get(j)) for j, span in enumerate(spans)]
        failures = [p["index"] for p in parts if p["writtenQC"] == "fail"]
        check(complete == (not failures) and (complete or row["evidence"]["stopIndex"] in failures))
        result = {"ordinal": ordinal, "outcome": row["outcome"], "stopIndex": row["evidence"]["stopIndex"],
                  "failed": failures, "segments": parts}
        if cache is not None and complete:
            result["coverage"] = _coverage(cache, inputs.pop(key), spans)
        summaries.append(result)
    check(not records and not inputs)
    return summaries, {k: v for k, v in view["arm"].items() if k in (
        "commit", "executableSHA256", "projectEvidenceSHA256", "planSHA256")}


def control_view(layout: store.Layout, control: str) -> tuple[Path, dict, dict, dict, dict]:
    home = layout.private / multimodal.validate_session_name(control)
    base = home / "40"
    check(base.resolve() == base.absolute() and not (base / "plan.json").is_symlink())
    definition = screen.load_screen("long-form-korean-reset")
    plan = screen.checked_plan(base / "plan.json")
    check(plan == screen.korean_plan(definition, 40))
    for name in ("control", "repeat"):
        root = base / "arms" / name
        check(root.resolve() == root.absolute() and
              all(not (root / file).is_symlink() for file in ("arm.json", "takes.json")))
    a, b = [screen.arm_view(base, name, plan, read_scores=False) for name in ("control", "repeat")]
    check(not screen.korean_repeat(definition, plan, a, b))
    root = base / "arms/control"
    templates = {}
    for take in plan["takes"]:
        if a["rows"][take["takeID"]]["outcome"] == "generated":
            templates[take["scriptID"]] = project_evidence.read_saved(
                root / "wav" / (take["takeID"] + ".wav")).document["plan"]
    bound, receipt = _bind(root, plan, a, templates, None)
    repeated, _ = _bind(base / "arms/repeat", plan, b, templates, None)
    check(bound == repeated)
    return root, plan, a["rows"], templates, {"rows": bound, "receipt": receipt}


def analyze(layout: store.Layout, control: str, *, record: bool = False) -> dict:
    with locked(layout) as head:
        root, plan, _, templates, _ = control_view(layout, control)
        home = root.parents[2]
        target = home / "block.json"
        check(not target.is_symlink() and not (record and target.exists()))
        other = home / "50"
        for path in (other / "plan.json", root / "scores.json",
                     *(other / "arms/noise" / key for key in ("takes.json", "arm.json", "scores.json"))):
            check(path.resolve() == path.absolute())
        definition = screen.load_screen("long-form-korean-reset")
        extra = screen.checked_plan(other / "plan.json")
        check(extra == screen.korean_plan(definition, 50))
        a = screen.arm_view(home / "40", "control", plan)
        b = screen.arm_view(other, "noise", extra)
        violations = screen.korean_floor(definition, plan, a, extra, b)
        cache = Cache(layout)
        blocks = {}
        for arm, folder, source, view in (("control", root, plan, a), ("noise", other / "arms/noise", extra, b)):
            rows, receipts = _bind(folder, source, view, templates, cache)
            blocks[arm] = {"projects": rows, "receipts": receipts,
                           "telemetrySHA256": store.sha256_file(folder / "data/diagnostics/engine/generations.jsonl"),
                           "outcomes": dict(Counter(r["outcome"] for r in rows)),
                           "terminals": dict(Counter(p["writtenQC"] for r in rows for p in r["segments"]))}
        result = {"schema": "vocello.qc.korean-block/1", "neverGates": True,
                  "independentEvaluation": "NOT_ASSESSED", "noiseGuardsExceeded": len(violations),
                  "repeatTelemetryMatched": True, "cacheSHA256": identity(cache.digests), "blocks": blocks}
        if target.exists():
            check(identity(store.read_json(target)["analysis"]) == identity(result))
        if record:
            store.write_json_atomic(target, {"analysis": result, "commit": head})
    return result
