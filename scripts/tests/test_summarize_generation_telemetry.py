import sys
import os
import tempfile
import shutil
import io
import inspect
import json
import unittest
from contextlib import redirect_stdout

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import summarize_generation_telemetry as sgt


class _MonkeyPatch:
    """Minimal pytest-compatible fixture used by the unittest workflow."""

    def __init__(self):
        self._restores = []

    def setattr(self, target, name, value):
        original = getattr(target, name)
        self._restores.append((target, name, original))
        setattr(target, name, value)

    def undo(self):
        for target, name, original in reversed(self._restores):
            setattr(target, name, original)


def test_metal_profiles_report_partial_coverage_and_overlap_without_summing():
    span = {"phase": "decode", "encodeStartMS": 4, "commitMS": 6, "gpuStartMS": 7,
            "gpuEndMS": 12, "waitStartMS": 6.5, "waitEndMS": 14,
            "frame": {"talkerMS": 1.5, "sampleMS": .5, "predictorMS": 3}}
    profile = {"submissions": [span], "attempted": 1, "timed": 1, "feedbackErrors": 0,
               "framesSelected": 1, "framesTimed": 1, "requestedTimestampHeap": True}
    run = sgt._engine_run({"mode": "custom", "metal4SubmissionProfile": profile}, {})
    timing = run["metalTimings"]
    assert timing["complete"] and timing["observed"] == timing["frames"] == 1
    assert timing["phases"]["decode"] == {**span["frame"], "encodeMS": 2, "queueMS": 1, "gpuMS": 5, "waitMS": 7.5}
    output = io.StringIO()
    with redirect_stdout(output):
        sgt.print_metal_timings([run])
    assert "GPU 1/1" in output.getvalue()
    for change in ({"attempted": 2}, {"framesSelected": 2}, {"feedbackErrors": 1},
                   {"submissions": [dict(span, gpuStartMS=1)]}, {"submissions": [dict(span, frame=None)]}):
        partial = sgt.metal_submission_summary({**profile, **change})
        assert partial is not None and not partial["complete"]
    assert sgt.metal_submission_summary(None) is None


def test_metal_submission_gaps_use_the_union_of_observed_gpu_intervals():
    def span(phase, start, commit, gpu, end):
        return {"phase": phase, "encodeStartMS": start, "commitMS": commit, "gpuStartMS": gpu, "gpuEndMS": end}

    # The short Mimi command is contained in the first decode. The next
    # encode crosses the end of that decode, leaving 1 ms visible.
    spans = [span("decode", 0, 1, 2, 6), span("mimi", 2, 3, 4, 5), span("decode", 5, 7, 9, 14),
             span("mimi", 10, 11, 14, 15), span("decode", 16, 17, 18, 20)]
    profile = {"submissions": spans, "attempted": 5, "timed": 5, "feedbackErrors": 0,
               "framesSelected": 0, "framesTimed": 0, "requestedTimestampHeap": False}
    out = sgt.metal_submission_summary(profile)
    assert out is not None and out["complete"]
    gaps = out["gaps"]
    assert gaps is not None
    assert gaps["elapsedMS"] == 18 and gaps["gapMS"] == 6
    assert gaps["means"]["afterDecode"] == dict(
        count=1, gapMS=3, beforeEncodeMS=0, encodingMS=1, afterCommitMS=2)
    assert gaps["means"]["afterOther"] == dict(
        count=1, gapMS=3, beforeEncodeMS=1, encodingMS=1, afterCommitMS=1)
    assert gaps["means"]["all"]["count"] == 4
    for values in gaps["means"].values():
        assert values["gapMS"] == values["beforeEncodeMS"] + values["encodingMS"] + values["afterCommitMS"]
    for change in ({"attempted": 6}, {"timed": 4}, {"requestedTimestampHeap": True}, {"framesTimed": False},
                   {"submissions": [*spans, {}]}, {"submissions": spans[::-1]},
                   {"submissions": [*spans[:-1], dict(spans[-1], commitMS=float("nan"))]}):
        invalid = sgt.metal_submission_summary({**profile, **change})
        assert invalid is not None and invalid["gaps"] is None


def test_metal_gaps_do_not_double_count_earlier_commands_or_waits():
    profile = {"attempted": 2, "timed": 2, "feedbackErrors": 0, "requestedTimestampHeap": False,
               "framesSelected": 0, "framesTimed": 0, "submissions": [
                   {"phase": "prefill", "encodeStartMS": 0, "commitMS": 1, "gpuStartMS": 2, "gpuEndMS": 7,
                    "waitStartMS": 1, "waitEndMS": 10},
                   {"phase": "decode", "encodeStartMS": 3, "commitMS": 5, "gpuStartMS": 8, "gpuEndMS": 9}]}
    out = sgt.metal_submission_summary(profile)
    assert out is not None and out["gaps"] is not None
    assert out["gaps"]["means"]["afterOther"] == dict(
        count=1, gapMS=1, beforeEncodeMS=0, encodingMS=0, afterCommitMS=1)
    output = io.StringIO()
    with redirect_stdout(output):
        sgt.print_metal_timings([{"mode": "design", "metalTimings": out}])
    assert "afterOther" in output.getvalue()


def test_pipeline_summary_requires_whole_counts_and_bounded_durations():
    sample = {"created": 10, "hits": 4, "elapsedMS": 1.4, "longestMS": 0.5}
    p = {"submissions": [], "compilation": {**sample, "unrelated": 7}}
    report = sgt.metal_submission_summary(p)
    assert report is not None and report["compilation"] == sample
    assert sgt._pipeline_summary(dict(sample, created=0, longestMS=0, elapsedMS=0)) is not None
    for key, value in (("hits", False), ("created", 1.5), ("created", 0), ("created", -1),
                       ("hits", 2**63), ("elapsedMS", 10**500), ("longestMS", 2), ("longestMS", -1),
                       ("longestMS", float("inf")), ("elapsedMS", float("nan")), ("elapsedMS", False)):
        assert sgt._pipeline_summary({**sample, key: value}) is None
    for absent in (None, {}, [], {"created": 1}):
        assert sgt._pipeline_summary(absent) is None


def test_startup_reports_inclusive_intervals_and_rejects_bad_clocks():
    stamps = ["loadBegin", "tokenizerBegin", "tokenizerEnd", "weightsBegin", "weightsEnd", "residencyEnd",
              "loadEnd", "wakeBegin", "wakeEnd", "promptBegin", "tokenizeBegin", "tokenizeEnd",
              "tokenizeBegin", "tokenizeEnd", "projectBegin", "projectEnd", "promptEnd", "prefillBegin", "firstCode"]
    events = [{"stage": stage, "offsetMS": i * 2, "process": {"faults": i + 7, "pageins": 9 - i}}
              for i, stage in enumerate(stamps)]
    result = sgt._startup_spans({"startup": events})
    assert result and result["firstCodeMS"] == 36 and result["taskDeltas"] == {"faults": 18}
    assert result["inclusiveMS"]["tokenize"] == 4 and result["inclusiveMS"]["prompt"] == 14
    assert result["taskDeltasByPhase"]["prompt"] == {"faults": 7}
    assert result["inclusiveMS"]["residency"] == 2
    assert result["taskDeltasByPhase"]["prefill"] == {"faults": 1}
    assert result["tokenizerReused"] is None
    for label, flag in (("tokenizerOpened", False), ("tokenizerReused", True)):
        mark = {"stage": label, "offsetMS": 3}
        tagged = sgt._startup_spans({"startup": [*events[:2], mark, *events[2:]]})
        assert tagged is not None
        assert tagged["tokenizerReused"] is flag and tagged["inclusiveMS"]["tokenizer"] == 2
        assert sgt._startup_spans({"startup": [*events[:2], mark, mark, *events[2:]]}) is None
        assert sgt._startup_spans({"startup": [events[0], dict(mark, offsetMS=0), *events[1:]]}) is None
    for invalid in (events[:-1], events[::-1], events[:12] + events[13:], events[5:], [{"stage": "firstCode"}]):
        assert sgt._startup_spans({"startup": invalid}) is None
    for bad in (False, -1, float("nan"), float("inf"), 10**500, "2"):
        assert sgt._startup_spans({"startup": [dict(events[0], offsetMS=bad), *events[1:]]}) is None
    assert sgt._startup_spans({"startup": events[7:]}) is not None
    assert sgt._startup_spans({"startup": [events[7]] * 65}) is None
    # Chronological but repeated, misplaced or incorrectly nested stages.
    for invalid in (stamps + stamps, stamps[7:9] + stamps, stamps[10:12] + stamps, stamps[9:17] + stamps[7:9] + stamps[-2:]):
        assert sgt._startup_spans({"startup": [{"stage": s, "offsetMS": i} for i, s in enumerate(invalid)]}) is None


def test_startup_resumed_mode_preparation_and_counter_availability():
    stages = ["loadBegin", "resumeBegin", "resumeEnd", "loadEnd", "modeBegin", "modeEnd",
              "wakeBegin", "wakeEnd", "promptBegin", "promptEnd", "primeBegin", "primeEnd", "prefillBegin", "firstCode"]
    events = [{"stage": s, "offsetMS": i, "process": {"faults": i, "pageins": 2, "copyOnWrite": 3}}
              for i, s in enumerate(stages)]
    events[6]["process"] = None
    events[-1]["process"] = {"faults": False, "pageins": 2**31, "copyOnWrite": 7}
    result = sgt._startup_spans({"startup": events})
    assert result and result["taskDeltas"] == {"copyOnWrite": 4}
    assert result["inclusiveMS"]["resume"] == 1 and result["inclusiveMS"]["mode"] == 1
    assert result["taskDeltasByPhase"]["prime"]["faults"] == 1
    assert "wake" not in result["taskDeltasByPhase"]
    assert "tokenizer" not in result["inclusiveMS"]
    assert sgt._startup_spans({}) is None


def test_preview_replay_counts_trimmed_frames_and_abstains_on_discontinuity():
    notes = {
        "previewEnqueueNSFramesHzV1": "500000000,10800,24000|900000000,24000,24000|1300000000,24000,24000",
        "previewDiscontinuous": "0", "previewRoute": "speaker", "previewNodeOriginEstimateNS": "1340000000",
        "previewNodeProgressObservedNS": "1700000000", "previewOutputLatencyUS": "12000", "previewIODurationUS": "5000",
    }
    row = {"usedStreaming": True, "notes": notes, "frontendMetrics": {"playbackStartSource": "liveStream"},
           "timingsMS": {"submitToPlaybackScheduledNS": 1_300_000_000, "submitToCompletedNS": 1_900_000_000,
                         "playbackStartBufferedAudioMS": 2450},
           "counters": {"playbackChunksReceived": 3, "playbackStartBufferedChunks": 3,
                        "playbackUnderruns": 0, "playbackContinuityFailures": 0}}

    def joined(count, data=row):
        e = {"generationID": "unit", "usedStreaming": True, "counters": {"chunkCount": count},
             "notes": {"streamDeliveryMeasurement": "metal4-published-v2", "inferenceBackend": "metal4"},
             "stageMarks": [{"stage": "startup.first_published_stream_chunk", "tMS": 400}]}
        if count:
            e["chunkTimeline"] = [{"arrivalMS": 400 * (i + 1), "chunkIndex": i} for i in range(count)]
        with tempfile.TemporaryDirectory() as root:
            os.mkdir(os.path.join(root, "app"))
            with open(os.path.join(root, "app", "generations.jsonl"), "w") as handle:
                handle.write(json.dumps({**data, "generationID": "unit"}) + "\n")
            return sgt._engine_run(e, sgt._app_index(root))["previewReplay"]

    replay = joined(3)
    assert joined(4) == {"assessed": False, "reason": "engine and app chunk counts differ"}
    assert joined(0) == {"assessed": False, "reason": "missing validated engine timeline"}
    assert joined(3, {**row, "notes": {**notes, "previewDiscontinuous": "1"}})["reason"] == "interrupted preview"
    assert joined(3, {**row, "notes": {**notes, "previewNodeOriginEstimateNS": None}})["reason"] == "missing player clock"
    assert replay and replay["twoChunkStressMarginMS"] == -100 and replay["earlierArrivalMS"] == 400
    assert replay["nodeEstimateMS"] == 1340 and replay["observedMS"] == 1700
    for key, field, value in (("timingsMS", "playbackStartBufferedAudioMS", 2449),
                              ("counters", "playbackStartBufferedChunks", True),
                              ("counters", "playbackStartBufferedChunks", 4),
                              ("counters", "playbackUnderruns", 1), ("counters", "playbackContinuityFailures", 1)):
        assert joined(3, {**row, key: {**row[key], field: value}})["assessed"] is False
    for key, value in (("previewRoute", "other"), ("previewDiscontinuous", "1"),
                       ("previewOutputLatencyUS", True), ("previewIODurationUS", 99.5),
                       ("previewNodeOriginEstimateNS", "1_340_000_000"),
                       ("previewNodeOriginEstimateNS", "0"), ("previewEnqueueNSFramesHzV1", "1,5,0")):
        assert joined(3, {**row, "notes": {**notes, key: value}})["assessed"] is False
    for count in (3.0, 1, 4):
        assert joined(3, {**row, "counters": {**row["counters"], "playbackChunksReceived": count}})["assessed"] is False
    early_start = {**row["timingsMS"], "submitToPlaybackScheduledNS": 499_000_000}
    assert joined(3, {**row, "timingsMS": early_start})["assessed"] is False
    assert joined(3, {}) is None


def test_metal_chunk_telemetry_uses_only_genuine_preview_handoffs():
    row = {
        "generationID": "preview", "usedStreaming": True,
        "notes": {"streamDeliveryMeasurement": "metal4-published-v2", "inferenceBackend": "metal4"},
        "stageMarks": [{"stage": "startup.first_published_stream_chunk", "tMS": 220}],
        "chunkTimeline": [{"chunkIndex": 0, "arrivalMS": 220}], "counters": {"chunkCount": 1},
    }

    def first(record):
        native = sgt._engine_run(record, {})
        with tempfile.TemporaryDirectory() as root:
            with open(os.path.join(root, "generations-merged.jsonl"), "w") as handle:
                handle.write(json.dumps({"generationID": "preview", "engine": record}) + "\n")
            merged = sgt.load_merged_runs(root)[0]
        return native["firstChunkArrivalMS"], native["chunkCount"], merged["engineFirstChunkMS"]

    assert first(row) == (220, 1, 220)
    legacy_metal = {**row, "chunkTimeline": [dict(row["chunkTimeline"][0], codePredictorMS=0, talkerForwardMS=0)]}
    assert sgt._engine_run(legacy_metal, {})["chunk_codePredictorMS"] is None
    event = {**row, "counters": {"chunkCount": 0, "chunkEventCount": 1, "firstStreamEventMS": 225},
             "chunkTimeline": [], "stageMarks": []}
    assert first(event) == (None, None, None)
    assert sgt._engine_run(event, {})["firstStreamEventMS"] == 225
    for changes in ({"counters": {"chunkCount": 0}}, {"usedStreaming": False}, {"stageMarks": []},
                    {"stageMarks": [{"stage": "firstChunk", "tMS": 220}]},
                    {"chunkTimeline": [{"chunkIndex": 0, "arrivalMS": 224}]}):
        assert first({**row, **changes}) == (None, None, None)
    assert first({"usedStreaming": False, "counters": {"chunkCount": 0},
                  "chunkTimeline": [{"arrivalMS": 2234}]}) == (None, None, None)


def test_labels_are_opaque_privacy_safe_identifiers():
    assert sgt.opaque_label("release-QA.v1") == "release-QA.v1"
    with unittest.TestCase().assertRaisesRegex(Exception, "opaque 1-96"):
        sgt.opaque_label("contains user note")


def _scoped_engine_row(generation_id, run_id, prompt_chars=150):
    return {
        "generationID": generation_id,
        "mode": "custom",
        "modelID": "fixture-model",
        "warmState": "warm",
        "finishReason": "completed",
        "notes": {"benchRunID": run_id, "promptChars": str(prompt_chars)},
        "derivedMetrics": {"audioSecondsPerWallSecond": 1.0, "tokensPerSecond": 100.0},
        "audioQC": {"verdict": "pass", "flags": []},
    }


def _scoped_app_row(generation_id, run_id):
    return {
        "generationID": generation_id,
        "finishReason": "completed",
        "notes": {"benchRunID": run_id},
        "timingsMS": {"submitToFirstChunkMS": 10},
    }


def _write_jsonl(path, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row) + "\n")


def _evidence_manifest(run_id, generation_ids, cells):
    takes = []
    for index, (generation_id, cell) in enumerate(zip(generation_ids, cells), start=1):
        takes.append({
            "takeIndex": index,
            "generationID": generation_id,
            "cell": cell,
            "status": "pass",
            "finishReason": "completed",
            "readableWAV": True,
            "atomicPublish": True,
            "audioQC": {"verdict": "pass", "flags": []},
            "layerCompleteness": {"engine": True, "app": True},
        })
    return {
        "schemaVersion": 1,
        "benchmarkKind": "ui-generation",
        "platform": "ios",
        "runID": run_id,
        "status": "pass",
        "matrix": {
            "expectedTakeCount": len(takes),
            "orderedCells": cells,
        },
        "layers": {
            "engine": {"count": len(takes), "complete": True},
            "app": {"count": len(takes), "complete": True},
        },
        "takes": takes,
    }


def _engine_evidence_manifest(
    run_id,
    generation_ids,
    cells,
    *,
    kind="engine-generation",
    status="passed",
):
    takes = []
    for index, (generation_id, cell) in enumerate(zip(generation_ids, cells), start=1):
        takes.append({
            "takeIndex": index,
            "generationID": generation_id,
            "cell": cell,
            "status": status,
            "finishReason": "completed",
            "output": {"readableWAV": True, "atomicPublish": True},
            "audioQC": {"verdict": "pass"},
            "layerCompleteness": "complete",
            "layers": ["engine"],
        })
    return {
        "schemaVersion": 1,
        "benchmarkKind": kind,
        "platform": "ios",
        "runID": run_id,
        "status": status,
        "expectedTakeCount": len(takes),
        "actualTakeCount": len(takes),
        "historyRecord": {
            "schemaVersion": 1,
            "run": {
                "id": run_id,
                "kind": kind,
                "platform": "ios",
                "status": status,
            },
            "takes": takes,
        },
    }


def test_len_bucket_treats_ios_150_character_prompt_as_long():
    assert sgt.len_bucket(150) == "long"


def test_schema_v7_frontend_metrics_are_preferred_over_legacy_counters():
    engine = _scoped_engine_row("typed", "typed-run")
    app_lookup = {
        "typed": {
            "timingsMS": {},
            "counters": {
                "delayedHeartbeatCount50": 99,
                "heartbeatCoveragePPM": 1,
                "maximumDelayedHeartbeatMS": 999,
            },
            "frontendMetrics": {
                "delayedHeartbeatCount50": 2,
                "delayedHeartbeatCount250": 1,
                "maximumDelayedHeartbeatMS": 75,
                "heartbeatCoveragePPM": 875_000,
            },
        }
    }
    run = sgt._engine_run(engine, app_lookup)
    assert run["uiDelayedHeartbeat50"] == 2
    assert run["uiDelayedHeartbeat250"] == 1
    assert run["uiMaxDelayedHeartbeatMS"] == 75
    assert run["uiHeartbeatCoverage"] == 0.875


def test_run_id_scope_excludes_hundreds_of_unrelated_rows():
    with tempfile.TemporaryDirectory() as tmp:
        run_id = "selected-run"
        unrelated_engine = [
            _scoped_engine_row(f"old-{index}", "old-run", 36)
            for index in range(300)
        ]
        unrelated_app = [
            _scoped_app_row(f"old-{index}", "old-run")
            for index in range(300)
        ]
        selected_engine = [_scoped_engine_row("selected-1", run_id)]
        selected_app = [_scoped_app_row("selected-1", run_id)]
        _write_jsonl(
            os.path.join(tmp, "engine", "generations.jsonl"),
            unrelated_engine + selected_engine,
        )
        _write_jsonl(
            os.path.join(tmp, "app", "generations.jsonl"),
            unrelated_app + selected_app,
        )
        runs, cells, _, _ = sgt.aggregate_runs(tmp, run_id=run_id, strict=True)
        assert [run["generationID"] for run in runs] == ["selected-1"]
        assert len(cells) == 1


def test_engine_only_strict_scope_does_not_require_app_telemetry():
    with tempfile.TemporaryDirectory() as tmp:
        run_id = "headless-engine"
        _write_jsonl(
            os.path.join(tmp, "engine", "generations.jsonl"),
            [_scoped_engine_row("engine-only-1", run_id)],
        )
        runs, cells, _, _ = sgt.aggregate_runs(
            tmp,
            run_id=run_id,
            strict=True,
            engine_only=True,
        )
        assert [run["generationID"] for run in runs] == ["engine-only-1"]
        assert len(cells) == 1


def test_evidence_manifest_controls_exact_order_and_cells():
    with tempfile.TemporaryDirectory() as tmp:
        run_id = "evidence-run"
        # Telemetry is deliberately written in the opposite order. Evidence is
        # authoritative and assigns the exact test-owned length cells.
        _write_jsonl(
            os.path.join(tmp, "engine", "generations.jsonl"),
            [
                _scoped_engine_row("gen-2", run_id, 150),
                _scoped_engine_row("gen-1", run_id, 150),
            ],
        )
        _write_jsonl(
            os.path.join(tmp, "app", "generations.jsonl"),
            [
                _scoped_app_row("gen-2", run_id),
                _scoped_app_row("gen-1", run_id),
            ],
        )
        manifest_path = os.path.join(tmp, "benchmark-evidence.json")
        with open(manifest_path, "w", encoding="utf-8") as handle:
            json.dump(
                _evidence_manifest(
                    run_id,
                    ["gen-1", "gen-2"],
                    ["custom/short/warm#0", "custom/long/warm#0"],
                ),
                handle,
            )
        _, selected_run, generation_ids, cell_by_id = sgt.load_evidence_selection(manifest_path)
        runs, _, _, _ = sgt.aggregate_runs(
            tmp,
            run_id=selected_run,
            generation_ids=generation_ids,
            cell_by_id=cell_by_id,
            strict=True,
        )
        assert [run["generationID"] for run in runs] == ["gen-1", "gen-2"]
        assert [run["lenBucket"] for run in runs] == ["short", "long"]


def test_a_refused_take_keeps_its_place_and_is_in_no_selection(monkeypatch):
    """RF-61, audit T5: the macOS UI checker records a take the audio check refused."""
    with tempfile.TemporaryDirectory() as tmp:
        run_id = "refused-run"
        refused_row = _scoped_engine_row("gen-2", run_id, 150)
        refused_row["finishReason"] = "failed"
        _write_jsonl(
            os.path.join(tmp, "engine", "generations.jsonl"),
            [_scoped_engine_row("gen-1", run_id, 150), refused_row, _scoped_engine_row("gen-3", run_id, 150)],
        )
        _write_jsonl(
            os.path.join(tmp, "app", "generations.jsonl"),
            [_scoped_app_row("gen-1", run_id), _scoped_app_row("gen-3", run_id)],
        )
        cells = ["custom/short/warm#0", "custom/short/warm#1", "custom/long/warm#0"]
        manifest = _evidence_manifest(run_id, ["gen-1", "gen-2", "gen-3"], cells)
        manifest["takes"][1] = {
            "takeIndex": 2, "generationID": "gen-2", "cell": cells[1], "status": "refused",
            "finishReason": "failed", "audioQC": {"verdict": "fail", "flags": ["terminal_silence:3425ms"]},
            "layerCompleteness": {"engine": True, "app": False},
        }
        manifest["refusedCells"] = [{"takeIndex": 2, "cell": cells[1]}]
        manifest_path = os.path.join(tmp, "benchmark-evidence.json")
        with open(manifest_path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)
        payload, selected_run, generation_ids, cell_by_id = sgt.load_evidence_selection(manifest_path)
        assert generation_ids == ["gen-1", "gen-3"]
        assert "gen-2" not in cell_by_id
        assert sgt.refused_generation_ids(payload) == {"gen-2"}
        runs, _, _, _ = sgt.aggregate_runs(
            tmp, run_id=selected_run, generation_ids=generation_ids, cell_by_id=cell_by_id, strict=True,
            ignored_ids=sgt.refused_generation_ids(payload),
        )
        assert [run["generationID"] for run in runs] == ["gen-1", "gen-3"]
        # The lane's own call (--run-id, --evidence-manifest, --merged) summarizes the run.
        _write_jsonl(os.path.join(tmp, "generations-merged.jsonl"), [
            {"generationID": gid, "app": {}, "engine": {}} for gid in ("gen-1", "gen-2", "gen-3")
        ])
        monkeypatch.setattr(sys, "argv", [
            "summarize_generation_telemetry.py", tmp, "--run-id", run_id,
            "--evidence-manifest", manifest_path, "--merged", "--show-variance",
        ])
        output = io.StringIO()
        with redirect_stdout(output):
            assert sgt.main() == 0, output.getvalue()
        # A strict selection without the manifest's refusal still reads the row as unexpected.
        try:
            sgt.aggregate_runs(
                tmp, run_id=selected_run, generation_ids=generation_ids, cell_by_id=cell_by_id, strict=True,
            )
        except sgt.TelemetrySelectionError as error:
            assert "unexpected=['gen-2']" in str(error)
        else:
            raise AssertionError("an unlisted row of the run was selected silently")
        # Its place in the matrix is still checked, and a run of it never seeds a baseline.
        manifest["takes"][1]["cell"] = "custom/long/warm#9"
        with open(manifest_path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)
        try:
            sgt.load_evidence_selection(manifest_path)
        except sgt.TelemetrySelectionError as error:
            assert "invalid ordered cell" in str(error)
        else:
            raise AssertionError("a refused take outside its matrix cell was accepted")
        try:
            sgt.seed_baseline(os.path.join(tmp, "baseline.json"), [], payload)
        except sgt.SeedRefused as error:
            assert "refused take never seeds a baseline" in str(error)
        else:
            raise AssertionError("a run with a refused take seeded a baseline")
        assert not os.path.exists(os.path.join(tmp, "baseline.json"))


def test_evidence_manifest_rejects_duplicate_generation_ids():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "benchmark-evidence.json")
        manifest = _evidence_manifest(
            "duplicate-run",
            ["same", "same"],
            ["custom/short/warm#0", "custom/long/warm#0"],
        )
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)
        try:
            sgt.load_evidence_selection(path)
        except sgt.TelemetrySelectionError as error:
            assert "duplicate evidence generationID" in str(error)
        else:
            raise AssertionError("duplicate evidence generationID was accepted")


def test_non_ui_evidence_manifests_control_exact_order_and_cells():
    with tempfile.TemporaryDirectory() as tmp:
        for kind in ("engine-generation", "language", "instrument-profile"):
            run_id = f"{kind}-evidence-run"
            path = os.path.join(tmp, f"{kind}-benchmark-evidence.json")
            manifest = _engine_evidence_manifest(
                run_id,
                [f"{kind}-gen-2", f"{kind}-gen-1"],
                ["custom/speed/device", "design/speed/device"],
                kind=kind,
            )
            with open(path, "w", encoding="utf-8") as handle:
                json.dump(manifest, handle)

            _, selected_run, generation_ids, cell_by_id = sgt.load_evidence_selection(path)

            assert selected_run == run_id
            assert generation_ids == [f"{kind}-gen-2", f"{kind}-gen-1"]
            assert cell_by_id == {
                f"{kind}-gen-2": "custom/speed/device",
                f"{kind}-gen-1": "design/speed/device",
            }


def test_non_ui_evidence_manifest_accepts_consistent_warning_status():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "benchmark-evidence.json")
        manifest = _engine_evidence_manifest(
            "warning-run",
            ["warning-gen"],
            ["custom/speed/device"],
            status="passedWithWarnings",
        )
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)

        _, selected_run, generation_ids, _ = sgt.load_evidence_selection(path)

        assert selected_run == "warning-run"
        assert generation_ids == ["warning-gen"]


def test_non_ui_evidence_manifest_rejects_nested_schema_mismatch():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "benchmark-evidence.json")
        manifest = _engine_evidence_manifest(
            "nested-schema-mismatch",
            ["engine-gen"],
            ["custom/speed/device"],
        )
        manifest["historyRecord"]["schemaVersion"] = 4
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)

        with unittest.TestCase().assertRaisesRegex(
            sgt.TelemetrySelectionError,
            "historyRecord has an unsupported schemaVersion",
        ):
            sgt.load_evidence_selection(path)


def test_non_ui_evidence_manifest_accepts_schema_v3_history_record():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "benchmark-evidence.json")
        manifest = _engine_evidence_manifest(
            "schema-v3-history",
            ["engine-gen"],
            ["custom/speed/device"],
        )
        manifest["historyRecord"]["schemaVersion"] = 3
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)

        _, selected_run, generation_ids, _ = sgt.load_evidence_selection(path)

        assert selected_run == "schema-v3-history"
        assert generation_ids == ["engine-gen"]


def test_non_ui_evidence_manifest_rejects_platform_mismatch():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "benchmark-evidence.json")
        manifest = _engine_evidence_manifest(
            "platform-mismatch",
            ["language-gen"],
            ["custom-en-pinned"],
            kind="language",
        )
        manifest["historyRecord"]["run"]["platform"] = "macos"
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)

        with unittest.TestCase().assertRaisesRegex(
            sgt.TelemetrySelectionError,
            "run identity is inconsistent",
        ):
            sgt.load_evidence_selection(path)


def test_non_ui_evidence_manifest_rejects_status_mismatch():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "benchmark-evidence.json")
        manifest = _engine_evidence_manifest(
            "status-mismatch",
            ["profile-gen"],
            ["custom/speed/device"],
            kind="instrument-profile",
        )
        manifest["status"] = "passedWithWarnings"
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)

        with unittest.TestCase().assertRaisesRegex(
            sgt.TelemetrySelectionError,
            "run identity is inconsistent",
        ):
            sgt.load_evidence_selection(path)


def test_non_ui_evidence_manifest_rejects_incomplete_engine_layer():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "benchmark-evidence.json")
        manifest = _engine_evidence_manifest(
            "incomplete-engine",
            ["engine-gen"],
            ["custom/speed/device"],
            kind="instrument-profile",
        )
        manifest["historyRecord"]["takes"][0]["layerCompleteness"] = "incomplete"
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle)

        with unittest.TestCase().assertRaisesRegex(
            sgt.TelemetrySelectionError,
            "incomplete engine telemetry",
        ):
            sgt.load_evidence_selection(path)


def test_scoped_aggregate_rejects_malformed_jsonl():
    with tempfile.TemporaryDirectory() as tmp:
        _write_jsonl(
            os.path.join(tmp, "app", "generations.jsonl"),
            [_scoped_app_row("gen-1", "run")],
        )
        path = os.path.join(tmp, "engine", "generations.jsonl")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("{not-json\n")
        try:
            sgt.aggregate_runs(tmp, run_id="run", strict=True)
        except sgt.TelemetrySelectionError as error:
            assert "malformed JSON" in str(error)
        else:
            raise AssertionError("malformed scoped telemetry was accepted")


def test_load_merged_runs_frontend_overhead():
    """Merged rows join app TTFC with engine first-chunk mark and compute overhead."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "generations-merged.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        shutil.copy(fixture_path, os.path.join(tmp, "generations-merged.jsonl"))
        runs = sgt.load_merged_runs(tmp)
        assert len(runs) == 3
        run1 = next(r for r in runs if r["generationID"] == "gen-merged-001")
        assert run1["appTTFCMS"] == 450
        assert run1["engineFirstChunkMS"] == 380
        assert run1["frontendOverheadMS"] == 70
        run2 = next(r for r in runs if r["generationID"] == "gen-merged-002")
        assert run2["frontendOverheadMS"] == 100
        run3 = next(r for r in runs if r["generationID"] == "gen-merged-003")
        assert "frontendOverheadMS" not in run3


def test_merged_table_cli(monkeypatch):
    """The --merged flag prints the cross-layer first-chunk latency table."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "telemetry_variants.jsonl")
    merged_fixture = os.path.join(os.path.dirname(__file__), "fixtures", "generations-merged.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))
        shutil.copy(merged_fixture, os.path.join(tmp, "generations-merged.jsonl"))

        monkeypatch.setattr(sys, "argv", ["summarize_generation_telemetry.py", tmp, "--merged"])
        out = io.StringIO()
        with redirect_stdout(out):
            rc = sgt.main()
        assert rc == 0
        text = out.getvalue()
        assert "Cross-layer first-chunk latency" in text
        assert "gen-merged-001" in text
        assert "gen-merged-002" in text
        assert "frontendOverheadMS" in text
        # gen-merged-001: 450 - 380 = 70
        assert "70" in text


def test_iqr_basic():
    assert sgt.iqr([1, 2, 3, 4, 5, 6, 7]) == 4.0


def test_iqr_even_length():
    assert sgt.iqr([1, 2, 3, 4, 5, 6, 7, 8]) == 4.0


def test_iqr_insufficient_values():
    assert sgt.iqr([42]) is None
    assert sgt.iqr([]) is None


def test_iqr_filters_non_numeric():
    assert sgt.iqr([1, 2, "noise", 3, 4, None]) == 2.0


def test_iqr_zero_spread():
    assert sgt.iqr([5, 5, 5, 5]) == 0.0


def test_mad_basic():
    vals = [1, 2, 3, 4, 5]
    assert sgt.mad(vals) == 1.0


def test_mad_empty():
    assert sgt.mad([]) is None


def test_mad_filters_non_numeric():
    assert sgt.mad([1, 2, "x", 3, 4]) == 1.0


def test_show_variance_integration(monkeypatch):
    """Run the summarizer end-to-end with --show-variance and verify columns appear."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "telemetry_variants.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        monkeypatch.setattr(sys, "argv", ["summarize_generation_telemetry.py", tmp, "--show-variance"])
        out = io.StringIO()
        with redirect_stdout(out):
            rc = sgt.main()
        assert rc == 0
        text = out.getvalue()
        assert "RTF_IQR" in text
        assert "physFoot_IQR" in text


def test_default_table_without_variance(monkeypatch):
    """The default table must not include variance columns."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "telemetry_variants.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        monkeypatch.setattr(sys, "argv", ["summarize_generation_telemetry.py", tmp])
        out = io.StringIO()
        with redirect_stdout(out):
            rc = sgt.main()
        assert rc == 0
        text = out.getvalue()
        assert "RTF_IQR" not in text
        assert "physFoot_IQR" not in text
        assert "RTF = request wall ÷ audio" in text
        assert "RTF = audioSeconds / wallSeconds" not in text
        assert "LAZY MLX" not in text


def test_native_phase_timings_are_separate_from_legacy_and_gpu_measurements():
    key = ("custom", "model", "warm", "short")
    acc = sgt.CellAccumulator(key=key)
    for ms in (10, 20, 90):
        run = sgt._engine_run({"mode": "custom", "timingsMS": {
            "metal4_prefill_ms": 0, "metal4_decode_ms": ms, "metal4_mimi_ms": False,
            "metal4_total_ms": -5}}, {})
        assert run["metalTimings"] is None and run["decodeLoopMS"] is None
        acc.add_run(run)
    summary = acc.finalize()
    assert summary["metalWallMS"] == {"prefill": 0, "decode": 20}
    assert not summary["decodeStages"]
    out = io.StringIO()
    with redirect_stdout(out):
        sgt.print_phase_timings({key: summary}, [key])
    assert "Metal 4 host timings" in out.getvalue() and "Legacy" not in out.getvalue()
    legacy = sgt._engine_run({"timingsMS": {"qwen_token_loop_total": 23}}, {})
    assert legacy["decodeStages"] == {"other": 23} and not legacy["metalWallMS"]
    out = io.StringIO()
    with redirect_stdout(out):
        sgt.print_phase_timings({key: legacy}, [key])
    assert "Legacy decode breakdown" in out.getvalue() and "Metal 4 host" not in out.getvalue()


def test_chunk_timeline_first_chunk_arrival():
    """chunkTimeline aggregates are extracted and firstChunkArrivalMS is correct."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        runs = sgt.load_runs(tmp)
        run = next(r for r in runs if r["generationID"] == "gen-chunk-001")
        assert run["firstChunkArrivalMS"] == 12
        assert run["chunkCount"] == 4
        assert run["medianInterChunkMS"] == 33


def test_chunk_timeline_table(monkeypatch):
    """The chunk-timeline summary table appears only when chunkTimeline data exists."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        monkeypatch.setattr(sys, "argv", ["summarize_generation_telemetry.py", tmp])
        out = io.StringIO()
        with redirect_stdout(out):
            rc = sgt.main()
        assert rc == 0
        text = out.getvalue()
        assert "Chunk timeline summary" in text
        assert "firstChunkMS" in text
        assert "medianInterChunkMS" in text
        assert "codePred" in text
        assert "audioDecoder" in text


def test_chunk_timeline_substage_medians():
    """Per-chunk substage medians are extracted correctly."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        runs = sgt.load_runs(tmp)
        run = next(r for r in runs if r["generationID"] == "gen-chunk-001")
        assert run["chunk_talkerForwardMS"] == 10.5
        assert run["chunk_codePredictorMS"] == 20.5
        assert run["chunk_streamStepEvalMS"] == 5.5
        assert run["chunk_audioDecoderMS"] == 2


def test_chunk_timeline_single_chunk():
    """A single-chunk timeline has no inter-chunk interval."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        runs = sgt.load_runs(tmp)
        run = next(r for r in runs if r["generationID"] == "gen-chunk-004")
        assert run["chunkCount"] == 1
        assert run["firstChunkArrivalMS"] == 18
        assert run["medianInterChunkMS"] is None


def test_chunk_timeline_empty_list():
    """An empty chunkTimeline list leaves all chunk aggregates as None."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        runs = sgt.load_runs(tmp)
        run = next(r for r in runs if r["generationID"] == "gen-chunk-005")
        assert run["chunkCount"] is None
        assert run["firstChunkArrivalMS"] is None
        assert run["medianInterChunkMS"] is None
        assert run["chunk_talkerForwardMS"] is None
        assert run["chunk_codePredictorMS"] is None
        assert run["chunk_streamStepEvalMS"] is None
        assert run["chunk_audioDecoderMS"] is None


def test_chunk_timeline_missing_substage_keys():
    """Missing substage keys in some chunks do not silently default to 0."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        runs = sgt.load_runs(tmp)
        run = next(r for r in runs if r["generationID"] == "gen-chunk-006")
        # talkerForwardMS is present in only one chunk; if it defaulted to 0 for the
        # missing chunk the median would be 10, so 20 proves the omission is honored.
        assert run["chunk_talkerForwardMS"] == 20
        assert run["chunk_codePredictorMS"] == 41
        assert run["chunk_streamStepEvalMS"] == 10.5
        assert run["chunk_audioDecoderMS"] == 5.5


def test_chunk_timeline_cell_level_aggregation(monkeypatch):
    """Multiple runs in the same cell are aggregated by median in the printed table."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        monkeypatch.setattr(sys, "argv", ["summarize_generation_telemetry.py", tmp])
        out = io.StringIO()
        with redirect_stdout(out):
            rc = sgt.main()
        assert rc == 0
        text = out.getvalue()
        chunk_section = text.split("Chunk timeline summary", 1)[1].split("\n\nRTF =")[0]
        warm_short_line = [
            line for line in chunk_section.splitlines()
            if "custom" in line and "warm" in line and "short" in line
        ]
        assert len(warm_short_line) == 1
        # gen-chunk-001 (12 ms) and gen-chunk-004 (18 ms) share custom/4bit/warm/short.
        assert "15" in warm_short_line[0]
        assert "33" in warm_short_line[0]


def test_aggregate_runs_streams_and_summarizes():
    """aggregate_runs streams JSONL and returns per-run rows + finalized cell summaries."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "telemetry_variants.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        runs, cells, delivery_cells, _ = sgt.aggregate_runs(tmp)
        assert len(runs) == 4
        assert not delivery_cells

        key_4bit_warm_short = ("custom", "Qwen3-TTS-12Hz-1.7B-4bit", "warm", "short")
        assert key_4bit_warm_short in cells
        summary = cells[key_4bit_warm_short]
        assert summary["n"] == 1
        assert summary["rtf"] == 1.0952  # standard RTF: request wall ÷ audio
        assert summary["decodeSpeedupX"] == 1.05
        assert summary["tokps"] == 1550.0
        assert summary["decodeLoopMS"] == 210
        assert summary["peakGpuMB"] == 3000
        assert summary["physFootMB"] == 4050
        assert summary["qcVerdict"] == "pass"

        key_8bit_warm_medium = ("custom", "Qwen3-TTS-12Hz-1.7B-8bit", "warm", "medium")
        assert key_8bit_warm_medium in cells
        summary = cells[key_8bit_warm_medium]
        assert summary["n"] == 2
        assert abs(summary["rtf"] - 1.23025) < 1e-9  # median of the two standard RTFs
        assert summary["decodeSpeedupX"] == 0.935  # median of 0.92 and 0.95
        assert summary["trims"] == 0.5  # median of 0 and 1
        assert summary["worstTrim"] == "softTrim"
        assert summary["qcVerdict"] == "warn:clipping"


def test_aggregate_runs_chunk_cells():
    """Chunk-timeline substages are aggregated into chunkSubstageMS medians."""
    fixture_path = os.path.join(os.path.dirname(__file__), "fixtures", "chunk_timeline.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        shutil.copy(fixture_path, os.path.join(engine_dir, "generations.jsonl"))

        runs, cells, _, _ = sgt.aggregate_runs(tmp)
        key = ("custom", "Qwen3-TTS-12Hz-1.7B-4bit", "warm", "short")
        summary = cells[key]
        assert summary["n"] == 2
        assert summary["chunkCount"] == 2.5  # counts 4 and 1
        assert summary["firstChunkArrivalMS"] == 15.0  # median of 12 and 18
        assert summary["medianInterChunkMS"] == 33  # both have 33
        cs = summary["chunkSubstageMS"]
        assert cs["talkerForwardMS"] == 11.75
        assert cs["codePredictorMS"] == 22.25
        assert cs["streamStepEvalMS"] == 6.25
        assert cs["audioDecoderMS"] == 2.5


def test_cell_accumulator_worst_qc():
    """finalize reports the worst QC verdict and the flags that tripped it."""
    acc = sgt.CellAccumulator(key=("custom", "model", "warm", "short"))
    acc.add_run({"qcVerdict": "pass", "qcFlags": []})
    acc.add_run({"qcVerdict": "warn", "qcFlags": ["clipping:0.02"]})
    acc.add_run({"qcVerdict": "pass", "qcFlags": []})
    summary = acc.finalize()
    assert summary["qcVerdict"] == "warn:clipping"


def test_cell_accumulator_trim_severity():
    """finalize reports the worst trim level seen in the cell."""
    acc = sgt.CellAccumulator(key=("custom", "model", "warm", "short"))
    acc.add_run({"trims": 1, "worstTrim": "softTrim"})
    acc.add_run({"trims": 2, "worstTrim": "hardTrim"})
    summary = acc.finalize()
    assert summary["worstTrim"] == "hardTrim"
    assert summary["trims"] == 1.5


def test_aggregate_runs_delivery_cells():
    """Rows with a non-empty delivery id are aggregated into delivery_cells."""
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        with open(os.path.join(engine_dir, "generations.jsonl"), "w", encoding="utf-8") as f:
            f.write(json.dumps({
                "generationID": "gen-d1",
                "mode": "custom",
                "modelID": "Qwen3-TTS-12Hz-1.7B-4bit",
                "warmState": "warm",
                "notes": {"delivery": "instruct-demo", "deviceClass": "mid16GBMac"},
                "derivedMetrics": {"audioSecondsPerWallSecond": 1.0, "realTimeFactor": 1.0, "tokensPerSecond": 1000.0},
                "timingsMS": {"qwen_token_loop_total": 200},
                "summary": {"physFootprintPeakMB": 3000, "stageMarks": []},
                "mlxMemoryByStage": {},
                "audioQC": {"verdict": "pass", "flags": []},
            }) + "\n")
            f.write(json.dumps({
                "generationID": "gen-d2",
                "mode": "custom",
                "modelID": "Qwen3-TTS-12Hz-1.7B-4bit",
                "warmState": "warm",
                "notes": {"delivery": "instruct-demo", "deviceClass": "mid16GBMac"},
                "derivedMetrics": {"audioSecondsPerWallSecond": 1.2, "realTimeFactor": 0.8, "tokensPerSecond": 1200.0},
                "timingsMS": {"qwen_token_loop_total": 180},
                "summary": {"physFootprintPeakMB": 3200, "stageMarks": []},
                "mlxMemoryByStage": {},
                "audioQC": {"verdict": "pass", "flags": []},
            }) + "\n")

        runs, cells, delivery_cells, _ = sgt.aggregate_runs(tmp)
        assert len(runs) == 2
        assert not cells
        key = ("custom", "Qwen3-TTS-12Hz-1.7B-4bit", "warm", "instruct-demo")
        assert key in delivery_cells
        summary = delivery_cells[key]
        assert summary["delivery"] == "instruct-demo"
        assert summary["lenBucket"] is None
        assert summary["n"] == 2
        assert summary["rtf"] == 0.9
        assert summary["decodeSpeedupX"] == 1.1
        assert summary["physFootMB"] == 3100


def test_aggregate_runs_skips_non_success_finish_reason():
    """Failed/superseded/cancelled engine rows are omitted from medians."""
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        base = {
            "mode": "custom",
            "modelID": "Qwen3-TTS-12Hz-1.7B-4bit",
            "warmState": "warm",
            "notes": {"deviceClass": "mid16GBMac", "promptChars": "35"},
            "derivedMetrics": {"audioSecondsPerWallSecond": 1.0, "realTimeFactor": 0.95, "tokensPerSecond": 1000.0},
            "timingsMS": {"qwen_token_loop_total": 200},
            "summary": {"physFootprintPeakMB": 3000, "stageMarks": []},
            "mlxMemoryByStage": {},
            "audioQC": {"verdict": "pass", "flags": []},
        }
        with open(os.path.join(engine_dir, "generations.jsonl"), "w", encoding="utf-8") as f:
            f.write(json.dumps({**base, "generationID": "gen-ok", "finishReason": "eos"}) + "\n")
            f.write(json.dumps({**base, "generationID": "gen-fail", "finishReason": "failed",
                                "derivedMetrics": {"audioSecondsPerWallSecond": 9.9,
                                                   "tokensPerSecond": 9999.0}}) + "\n")
            f.write(json.dumps({**base, "generationID": "gen-super", "finishReason": "superseded",
                                "derivedMetrics": {"audioSecondsPerWallSecond": 8.8,
                                                   "tokensPerSecond": 8888.0}}) + "\n")

        runs, cells, _, skipped = sgt.aggregate_runs(tmp)
        assert skipped == 2
        assert len(runs) == 1
        assert runs[0]["generationID"] == "gen-ok"
        key = ("custom", "Qwen3-TTS-12Hz-1.7B-4bit", "warm", "short")
        assert cells[key]["rtf"] == 0.95
        assert cells[key]["decodeSpeedupX"] == 1.0
        assert cells[key]["n"] == 1


def test_load_runs_skips_non_success_finish_reason():
    """load_runs applies the same finishReason filter as aggregate_runs."""
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        with open(os.path.join(engine_dir, "generations.jsonl"), "w", encoding="utf-8") as f:
            f.write(json.dumps({
                "generationID": "gen-ok",
                "mode": "custom",
                "modelID": "Qwen3-TTS-12Hz-1.7B-4bit",
                "warmState": "warm",
                "finishReason": "completed",
                "notes": {"deviceClass": "mid16GBMac"},
                "derivedMetrics": {},
                "timingsMS": {},
                "summary": {"stageMarks": []},
                "mlxMemoryByStage": {},
                "audioQC": {"verdict": "pass", "flags": []},
            }) + "\n")
            f.write(json.dumps({
                "generationID": "gen-cancel",
                "mode": "custom",
                "modelID": "Qwen3-TTS-12Hz-1.7B-4bit",
                "warmState": "warm",
                "finishReason": "cancelled",
                "notes": {"deviceClass": "mid16GBMac"},
                "derivedMetrics": {},
                "timingsMS": {},
                "summary": {"stageMarks": []},
                "mlxMemoryByStage": {},
                "audioQC": {"verdict": "pass", "flags": []},
            }) + "\n")

        runs = sgt.load_runs(tmp)
        assert [r["generationID"] for r in runs] == ["gen-ok"]


def test_mimi_decoder_breakdown_aggregation():
    """mimiDecoderBreakdownMS per-chunk fields are aggregated into cell medians."""
    with tempfile.TemporaryDirectory() as tmp:
        engine_dir = os.path.join(tmp, "engine")
        os.makedirs(engine_dir)
        chunk = {
            "chunkIndex": 0,
            "arrivalMS": 10,
            "talkerForwardMS": 5,
            "codePredictorMS": 10,
            "streamStepEvalMS": 2,
            "audioDecoderMS": 8,
            "streamStepEvalEnqueueMS": 0,
            "streamStepEvalWaitMS": 0,
            "streamStepEOSReadMS": 0,
            "audioChunkEvalMS": 0,
            "mimiDecoderBreakdownMS": {
                "quantizerMS": 1,
                "preConvMS": 1,
                "preTransformerMS": 2,
                "upsampleMS": 1,
                "initConvMS": 0,
                "decoderBlocksMS": 2,
                "outputSnakeMS": 0,
                "outputConvMS": 1,
                "totalMS": 8,
            },
        }
        with open(os.path.join(engine_dir, "generations.jsonl"), "w", encoding="utf-8") as f:
            f.write(json.dumps({
                "generationID": "gen-mimi-001",
                "mode": "custom",
                "modelID": "Qwen3-TTS-12Hz-1.7B-4bit",
                "warmState": "warm",
                "notes": {"delivery": "", "deviceClass": "mid16GBMac"},
                "derivedMetrics": {"audioSecondsPerWallSecond": 1.0, "tokensPerSecond": 1000.0},
                "timingsMS": {"qwen_token_loop_total": 200},
                "summary": {"physFootprintPeakMB": 3000, "stageMarks": []},
                "mlxMemoryByStage": {},
                "chunkTimeline": [chunk],
                "audioQC": {"verdict": "pass", "flags": []},
            }) + "\n")

        runs, cells, _, _ = sgt.aggregate_runs(tmp)
        run = runs[0]
        assert run["mimi_quantizerMS"] == 1
        assert run["mimi_decoderBlocksMS"] == 2
        key = ("custom", "Qwen3-TTS-12Hz-1.7B-4bit", "warm", "n/a")
        md = cells[key]["mimiDecoderBreakdownMS"]
        assert md["quantizerMS"] == 1
        assert md["totalMS"] == 8


def test_delivery_prosody_effect_column_is_the_paired_effect():
    """audit #9: the column labelled 'vs paired neutral' must never show the
    legacy absolute prosodyEffect."""
    row = {
        "mode": "custom", "model": "m", "delivery": "happy.strong",
        "prosodyEffect": 9.1, "pairedProsodyEffect": 0.4,
        "dF0Std": 1.0, "dRateCV": 0.01, "dPauseRatio": -0.02, "dRoughness": 0.01,
    }
    summary = sgt.prosody_for_delivery([row, dict(row, pairedProsodyEffect=0.6)], "custom", "m", "happy.strong")
    assert summary is not None
    assert summary["effect"] == 0.5
    legacy = {key: value for key, value in row.items() if key != "pairedProsodyEffect"}
    legacy_summary = sgt.prosody_for_delivery([legacy], "custom", "m", "happy.strong")
    assert legacy_summary is not None
    assert legacy_summary["effect"] is None


def test_prosody_sidecar_keeps_only_the_selected_run_and_reports_parse_errors():
    """audit #104: a stale sidecar row never supplies this run's prosody, and an
    unreadable sidecar is reported instead of read as no prosody."""
    tmp = tempfile.mkdtemp()
    try:
        row = {"runID": "run-now", "generationID": "g1", "mode": "custom", "model": "m",
               "delivery": "happy.strong", "pairedProsodyEffect": 0.4, "dF0Std": 1.0,
               "dRateCV": 0.01, "dPauseRatio": -0.02, "dRoughness": 0.01}
        stale = dict(row, runID="run-before", generationID="g0", pairedProsodyEffect=9.0)
        path = os.path.join(tmp, "bench-prosody.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump([row, stale, "not-a-row"], handle)
        output = io.StringIO()
        with redirect_stdout(output):
            rows = sgt.load_prosody(tmp, run_id="run-now", generation_ids={"g1"})
        assert rows == [row]
        assert output.getvalue().strip()  # the dropped rows are reported
        summary = sgt.prosody_for_delivery(rows, "custom", "m", "happy.strong")
        assert summary is not None
        assert summary["effect"] == 0.4 and summary["n"] == 1

        with open(path, "w", encoding="utf-8") as handle:
            handle.write("[{\"runID\": ")
        output = io.StringIO()
        with redirect_stdout(output):
            assert sgt.load_prosody(tmp, run_id="run-now") == []
        assert output.getvalue().strip()  # the parse error is reported
    finally:
        shutil.rmtree(tmp)


def load_tests(_loader, _tests, _pattern):
    """Expose function-style tests to the repository's unittest-only gate."""
    suite = unittest.TestSuite()
    for name, function in sorted(globals().items()):
        if not name.startswith("test_") or not inspect.isfunction(function):
            continue
        parameters = tuple(inspect.signature(function).parameters)

        def invoke(selected=function, selected_parameters=parameters):
            if not selected_parameters:
                selected()
                return
            if selected_parameters != ("monkeypatch",):
                raise AssertionError(
                    f"unsupported function-test fixture(s): {selected_parameters}"
                )
            fixture = _MonkeyPatch()
            try:
                selected(fixture)
            finally:
                fixture.undo()

        suite.addTest(unittest.FunctionTestCase(invoke, description=name))
    return suite
