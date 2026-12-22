"""Shared UI generation receipts, refusal checks and per-take metrics."""
from __future__ import annotations

import base64
import binascii
import json
from pathlib import Path
import re

from lib import rtf as rtf_semantics
from lib.audio_qc import raw_audio_qc

REFUSED_MARKER = "VOCELLO_BENCH_TAKE_REFUSED="
REFUSED_MARKER_RE = re.compile(r"VOCELLO_BENCH_TAKE_REFUSED=([A-Za-z0-9+/=]+)")
REFUSED_MARKER_SCHEMA_VERSION = 1
AUDIO_QC_REFUSAL_CODE = "audio.quality_rejected"
TAKE_IDENTITY_NOTES = ("benchTakeIndex", "benchCell")
TRIM_SEVERITY = {"softTrim": 1, "hardTrim": 2, "fullUnload": 3}


def read_refused_markers(log_path: Path | None, cells: list[str]) -> tuple[dict[int, str], list[str]]:
    """The takes the runner marked refused, {1-based take index: cell}, and failures."""
    if log_path is None:
        return {}, []
    try:
        text = Path(log_path).read_text(encoding="utf-8", errors="replace")
    except OSError as error:
        return {}, [f"unreadable xcodebuild log {log_path}: {type(error).__name__}"]
    markers: dict[int, str] = {}
    failures: list[str] = []
    for line in text.splitlines():
        if REFUSED_MARKER not in line:
            continue
        matches = REFUSED_MARKER_RE.findall(line)
        if not matches:
            failures.append("a refused-take marker carries no base64 payload")
        for encoded in matches:
            try:
                marker = json.loads(base64.b64decode(encoded, validate=True).decode("utf-8"))
            except (binascii.Error, UnicodeDecodeError, ValueError) as error:
                failures.append(f"a refused-take marker is not base64 JSON: {type(error).__name__}")
                continue
            index = marker.get("takeIndex") if isinstance(marker, dict) else None
            cell = marker.get("cell") if isinstance(marker, dict) else None
            if (
                not isinstance(marker, dict)
                or marker.get("schemaVersion") != REFUSED_MARKER_SCHEMA_VERSION
                or isinstance(index, bool) or not isinstance(index, int)
                or not isinstance(cell, str)
            ):
                failures.append(
                    'a refused-take marker is not {"cell", "schemaVersion": '
                    f'{REFUSED_MARKER_SCHEMA_VERSION}, "takeIndex"}}'
                )
                continue
            if not 1 <= index <= len(cells):
                failures.append(
                    f"a refused-take marker names take {index} ({cell!r}), outside the matrix's 1..{len(cells)}"
                )
                continue
            if cell != cells[index - 1]:
                failures.append(
                    f"a refused-take marker names take {index} as {cell!r}; the matrix runs "
                    f"{cells[index - 1]!r} there"
                )
                continue
            markers[index] = cell
    return markers, failures


def audio_qc_refusal(row: dict) -> list[str] | None:
    """Flags of the mandatory audio check's refusal, or None when the row shows none."""
    if str(row.get("finishReason")).lower() != "failed":
        return None
    notes = row.get("notes")
    if not isinstance(notes, dict):
        notes = {}
    qc = raw_audio_qc(row)
    flags = [flag for flag in qc.get("flags") or [] if isinstance(flag, str)]
    if qc.get("verdict") == "fail":
        return flags
    if notes.get("nativeRuntimeFailureCode") == AUDIO_QC_REFUSAL_CODE:
        noted = notes.get("audioQCFlags")
        return flags or ([noted] if isinstance(noted, str) and noted else [])
    return None


def validate_take_identity(engine_rows: list[dict], app_rows: list[dict]) -> list[str]:
    """An app row names the same take as its engine row when stamped (audit #74)."""
    failures: list[str] = []
    engine_by_id = {row.get("generationID"): row for row in engine_rows}
    for app_row in app_rows:
        engine_row = engine_by_id.get(app_row.get("generationID"))
        if engine_row is None:
            continue
        app_notes = app_row.get("notes") or {}
        engine_notes = engine_row.get("notes") or {}
        for key in TAKE_IDENTITY_NOTES:
            if key in app_notes and str(app_notes[key]) != str(engine_notes.get(key)):
                failures.append(
                    f"app generation {app_row.get('generationID', '?')} names {key}="
                    f"{app_notes[key]!r}, its engine row {engine_notes.get(key)!r}"
                )
    return failures


def read_jsonl_strict(path: Path) -> tuple[list[dict], list[str]]:
    if not path.is_file():
        return [], [f"missing {path}"]
    rows: list[dict] = []
    failures: list[str] = []
    for line_number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        if not raw.strip():
            continue
        try:
            row = json.loads(raw)
        except json.JSONDecodeError as error:
            failures.append(f"{path}:{line_number}: malformed JSON: {error.msg}")
            continue
        if not isinstance(row, dict):
            failures.append(f"{path}:{line_number}: row is not a JSON object")
            continue
        rows.append(row)
    return rows, failures


def memory_trim_metrics(engine: dict) -> tuple[int, int]:
    summary = engine.get("summary") or {}
    backend = engine.get("backendMetrics") or {}
    marks = backend.get("stages") or engine.get("stageMarks") or summary.get("stageMarks") or []
    trim_levels = [
        (mark.get("metadata") or {}).get("level")
        for mark in marks
        if isinstance(mark, dict) and mark.get("stage") == "memory_trim"
    ]
    return len(trim_levels), max(
        (TRIM_SEVERITY.get(level, 0) if isinstance(level, str) else 0 for level in trim_levels),
        default=0,
    )


def tracked_metrics(engine: dict, app: dict) -> dict[str, float | int]:
    metrics: dict[str, float | int] = {}

    def add(name: str, value, scale: float = 1.0) -> None:
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            metrics[name] = value * scale

    derived = engine.get("derivedMetrics") or {}
    # Standard real-time factor (engine request wall ÷ audio, lower is faster).
    # The decode-loop speedup legacy records called "rtf" keeps its own key, and
    # the app-layer span (adds transport and UI dispatch) is published beside it.
    add("rtf", rtf_semantics.engine_rtf(engine))
    add("requestWallSeconds", rtf_semantics.request_wall_seconds(engine))
    add("decodeSpeedupX", rtf_semantics.decode_speedup(engine))
    add("rtfAppEndToEnd", rtf_semantics.app_end_to_end_rtf(app, rtf_semantics.audio_seconds(engine)))
    # The startup windows the standard RTF leaves out of the request wall.
    for name, value in (rtf_semantics.startup_windows_ms(engine) or {}).items():
        add(name, value)
    for source, destination in (
        ("tokensPerSecond", "tokensPerSecond"),
        ("audioSeconds", "audioSeconds"),
        ("decodeWallSeconds", "decodeWallSeconds"),
    ):
        add(destination, derived.get(source))
    add("generatedTokens", derived.get("generatedTokenCount", derived.get("generatedTokens")))
    trim_count, maximum_trim_level = memory_trim_metrics(engine)
    add("memoryTrimCount", trim_count)
    add("maximumTrimLevel", maximum_trim_level)
    summary = engine.get("summary") or {}
    for source, destination in (
        ("physFootprintPeakMB", "peakPhysicalFootprintMB"),
        ("residentPeakMB", "peakResidentMB"),
        ("compressedPeakMB", "peakCompressedMB"),
        ("gpuAllocatedPeakMB", "peakGPUAllocatedMB"),
        ("headroomMinMB", "minimumHeadroomMB"),
        ("boundarySampleCount", "samplerBoundarySampleCount"),
        ("captureFailureCount", "samplerCaptureFailureCount"),
    ):
        add(destination, summary.get(source))
    add("samplerTargetIntervalMS", summary.get("targetIntervalNS"), 1 / 1_000_000)
    add("samplerEffectiveMedianIntervalMS", summary.get("effectiveIntervalNS"), 1 / 1_000_000)
    add("samplerMaximumLatenessMS", summary.get("maximumLatenessNS"), 1 / 1_000_000)
    add("samplerMaximumDriftMS", summary.get("maximumDriftNS"), 1 / 1_000_000)
    # The take's own one-minute load on the phone (audit #28); the run's
    # hardware block keeps only the busiest take's.
    add("loadAverage1M", (summary.get("runEnvironment") or {}).get("loadAverage1Minute"))
    resources = summary.get("processResourceUsage") or {}
    add("cpuUserSeconds", resources.get("userCPUTimeMS"), 1 / 1_000)
    add("cpuSystemSeconds", resources.get("systemCPUTimeMS"), 1 / 1_000)
    add("pageFaults", sum(value for value in (resources.get("minorPageFaults"), resources.get("majorPageFaults")) if isinstance(value, int)))
    add("contextSwitches", sum(value for value in (resources.get("voluntaryContextSwitches"), resources.get("involuntaryContextSwitches")) if isinstance(value, int)))
    add("blockIOOperations", sum(value for value in (resources.get("blockInputOperations"), resources.get("blockOutputOperations")) if isinstance(value, int)))
    backend_timings = {
        item.get("key"): item.get("milliseconds")
        for item in (engine.get("backendMetrics") or {}).get("timings") or []
        if isinstance(item, dict)
    }
    for source, destination in (
        ("modelLoad", "modelLoadMS"),
        ("explicitPrewarm", "prewarmMS"),
        ("finalWAVFinish", "finalizationMS"),
    ):
        add(destination, backend_timings.get(source))
    frontend = app.get("frontendMetrics") or {}
    for source, destination in (
        ("submitToFirstChunkMS", "submitToFirstChunkMS"),
        ("submitToPlaybackScheduledMS", "playbackScheduledMS"),
        ("firstChunkToPlaybackScheduledMS", "firstChunkToPlaybackScheduledMS"),
        ("submitToCompletedMS", "submitToCompletedMS"),
    ):
        add(destination, frontend.get(source))
    add(
        "uiMaximumDelayedHeartbeatMS",
        frontend.get("maximumDelayedHeartbeatMS", frontend.get("mainThreadMaximumStallMS")),
    )
    # Present only on rows whose heartbeat statistics include the censored
    # lower bound of heartbeats still queued at session end (audit #18): its
    # presence marks that definition in the tracked record.
    add("censoredHeartbeatCount", frontend.get("censoredHeartbeatCount"))
    counters = app.get("counters") or {}
    timings = app.get("timingsMS") or {}
    add("delayedHeartbeatCount", frontend.get("delayedHeartbeatCount50", counters.get("delayedHeartbeatCount50")))
    add("heartbeatCoverage", frontend.get("heartbeatCoveragePPM", counters.get("heartbeatCoveragePPM")), 1 / 1_000_000)
    add("chunksReceived", frontend.get("playbackChunksReceived", counters.get("playbackChunksReceived")))
    add("continuityFailures", frontend.get("playbackContinuityFailures", counters.get("playbackContinuityFailures")))
    add("underruns", frontend.get("playbackUnderruns", counters.get("playbackUnderruns")))
    add("startBufferDepth", frontend.get("playbackStartBufferedChunks", counters.get("playbackStartBufferedChunks")))
    add("minimumQueueDurationMS", frontend.get("playbackMinimumQueuedAudioMS", timings.get("playbackMinimumQueuedAudioMS")))
    return metrics
