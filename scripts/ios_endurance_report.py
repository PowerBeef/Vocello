#!/usr/bin/env python3
"""Replay a retained iPhone endurance or submission timing run without a phone or publication."""
from __future__ import annotations

import argparse
from collections import Counter
from collections.abc import Sequence
import json
import math
import re
from statistics import mean, median
import sys
from typing import Any

import publish_benchmark_history as evidence
from ios_device_eligibility import PROBE_MODELS


RUNS = evidence.ROOT / "build/artifacts/ios/engine-bench"
Record = dict[str, Any]


def require(condition: bool) -> None:
    if not condition:
        raise ValueError("inconsistent endurance evidence")


def replay(run_id: str, *, submissions: bool = False) -> Record:
    """Reconstruct the measured values from the frozen inputs before grouping."""
    require(re.fullmatch(r"ios-engine-[0-9]{8}-[0-9]{6}-[0-9a-f]{8}", run_id) is not None)
    base = RUNS / run_id
    require(base.resolve(strict=True) == base and not any(p.is_symlink() for p in base.rglob("*")))
    diag = base / "device-diagnostics" / run_id
    sentinel = evidence.load_json(diag / "device-diagnostics-done.json")
    manifest = evidence.load_json(base / "benchmark-evidence.json")
    record = manifest["historyRecord"]
    run = record["run"]
    proof = record["evidence"]
    source = record["source"]
    probe = manifest["localHardwareProbe"]
    count = 1 if submissions else 41
    require(
        sentinel["runID"] == manifest["runID"] == run["id"] == run_id
        and sentinel["status"] == "ok" and manifest["status"] == run["status"] == "passed"
        and manifest["platform"] == run["platform"] == "ios"
        and manifest["benchmarkKind"] == run["kind"] == "engine-generation"
        and run["classification"] == "exploratory" and manifest["optimization"] == "-O"
        and PROBE_MODELS[probe] == sentinel["machineIdentifier"] == record["hardware"]["modelIdentifier"]
        and proof["validatorPassed"] is True and proof["memoryQualified"] is True
        and proof["crashDeltaPassed"] is True and manifest["crashDeltaPassed"] is True
        and manifest["expectedTakeCount"] == manifest["actualTakeCount"] == count
        and proof["expectedTakeCount"] == proof["actualTakeCount"] == count
        and source == evidence.load_json(base / "benchmark-source.json")["source"]
        and source["dirty"] is False and source["fingerprintsMatch"] is True
        and re.fullmatch(r"[a-f0-9]{40}", source["commit"]) is not None
    )
    wav, = diag.rglob("*.wav")
    require(evidence.digest_file(wav) == sentinel["outputEvidence"]["sha256"])
    inputs = evidence._ios_sentinel_takes(sentinel)
    ids = [item["generationID"] for item in inputs]
    require(len(ids) == count and all(re.fullmatch(r"[a-fA-F0-9-]{36}", key) for key in ids))
    rows = evidence.rows_by_generation(evidence.load_engine_rows(diag), ids)
    for item, row in zip(inputs, rows, strict=True):
        evidence.successful_row(row)
        # Single-take sentinels leave the warm state to the engine.
        item["warmState"] = item.get("warmState") or row["warmState"]
        item["modelID"] = row["modelID"]
    expected = ["QWENVOICE_METAL4_TIMING"] if submissions else []
    require(not evidence.uses_forced_memory_profile(rows)
            and evidence.armed_runtime_overrides(rows) == manifest.get("armedRuntimeOverrideKeys", []) == expected)
    evidence.validate_probe_limits(probe, rows)
    evidence.verify_probe_conditioning(sentinel, rows, audio_only=False)
    apps = evidence.correlated_ios_app_rows(diagnostics=diag, engine_rows=rows, takes=inputs, run_id=run_id)
    memory, samples = evidence.qualify_memory_rows(
        rows=rows, diagnostics=diag, platform="ios", app_rows=apps, require_app_layer=True,
        observations=True, simulated_limit_mb=None,
    )
    digest = evidence.digest_bytes(evidence.canonical_bytes({
        "telemetry": rows, "appTelemetry": apps, "sampleSidecars": samples["digestPayload"],
    }))
    require(digest == manifest["rawTelemetryDigest"] == proof["rawTelemetryDigest"])
    observations = {
        "schemaVersion": 1, "runID": run_id, "unit": "MiB",
        "takes": [{"takeIndex": i, "sidecarDigest": item.sidecar_digest, "observations": item.observations}
                  for i, item in enumerate(memory, 1)],
    }
    takes = [
        {**evidence.engine_take(i, item, row, None, run_id=run_id, platform="ios"), "layers": ["engine", "app"]}
        for i, (item, row) in enumerate(zip(inputs, rows, strict=True), 1)
    ]
    evidence.apply_memory_qualification(takes, memory)
    for actual, saved in (
        (observations, evidence.load_json(base / "memory-observations.json")),
        (takes, record["takes"]),
    ):
        require(evidence.canonical_bytes(actual) == evidence.canonical_bytes(saved))
    identity = {"runID": run_id, "sourceCommit": source["commit"], "probe": probe}
    if submissions:
        saved = manifest["localMetal4Observation"]
        require(saved["kind"] in ("feedback", "counters"))
        actual = evidence.probe_observation(saved["kind"], sentinel, rows)
        require(evidence.canonical_bytes(actual) == evidence.canonical_bytes(saved))
        return {**identity, "instrumentation": saved["kind"],
                **submission_gaps(rows[0]["metal4SubmissionProfile"]["submissions"])}
    summary = evidence.endurance_observation(sentinel, rows, memory)
    require(evidence.canonical_bytes(summary) == evidence.canonical_bytes(evidence.load_json(base / "endurance.json")))
    for take, row, item_memory in zip(takes, rows, memory, strict=True):
        if item_memory.observations is None:
            raise ValueError("missing memory timing boundaries")
        take["metrics"].update(stage_times(row, item_memory.observations, take["durationSeconds"]))
    return {**identity, **breakdown(summary, takes)}


def stage_times(row: Record, observations: Record, seconds: float) -> Record:
    boundaries = observations["boundaries"]
    start, end = (boundaries[key] for key in ("before_marking", "after_marking"))
    require(all(x["layer"] == "engine" and x["kind"] == "boundary"
                and type(x["elapsedNS"]) is int for x in (start, end)))
    require(0 <= start["elapsedNS"] <= end["elapsedNS"])
    marking = (end["elapsedNS"] - start["elapsedNS"]) / 1_000_000
    prefill = row["timingsMS"]["metal4_prefill_ms"]
    require(type(prefill) is int and 0 <= prefill <= seconds * 1000 and marking <= seconds * 1000)
    return {"markingMS": marking, "prefillMS": prefill}


def decode_gap_parts(ordered: list[Record], index: int, covered: float) -> tuple[str, tuple[float, ...]]:
    """Partition just the interval not already covered by another submitted command."""
    current, previous = ordered[index], ordered[index - 1]
    prior = ordered[index - 2] if index >= 2 else {}
    source = prior.get("phase")
    if source == "mimi":
        source = "mimiOutstandingAtDecodeCommit" if previous["commitMS"] < prior["gpuEndMS"] else "mimiAlreadyFinished"
    elif source not in ("decode", "prefill"):
        source = "other"
    wait = previous["waitEndMS"]
    encode = current["encodeStartMS"]
    require(all(type(x) in (int, float) and math.isfinite(x) for x in (wait, encode)))
    # The exact engine encodes a frame while the one before it still runs.
    wait = min(wait, encode)
    require(previous["commitMS"] <= wait and encode <= current["commitMS"])
    marks = [covered, wait, encode, current["commitMS"], current["gpuStartMS"]]
    return source, tuple(max(0.0, right - max(covered, left)) for left, right in zip(marks[:-1], marks[1:], strict=True))


def summarize_gap_parts(samples: list[tuple[float, ...]]) -> Record:
    names = ("toPreviousWaitEnd", "beforeNextEncode", "encodeToCommit", "commitToGPUStart")
    columns = dict(zip(names, zip(*samples, strict=True), strict=True))
    return {
        "pairs": len(samples),
        "totalUncoveredMS": sum(sum(row) for row in samples),
        "medianUncoveredMS": median(sum(row) for row in samples),
        "partsMS": {k: {"median": median(v), "total": sum(v)} for k, v in columns.items()},
    }


def submission_gaps(submissions: list[Record]) -> Record:
    """Measure uncovered time between adjacent decode submissions on this queue only."""
    gaps: list[float] = []
    before_commit: list[float] = []
    covered_until = 0.0
    by_prior: dict[str, list[float]] = {}
    breakdowns: dict[str, list[tuple[float, ...]]] = {}
    missing_host_boundaries = 0
    ordered = sorted(submissions, key=lambda r: r["gpuStartMS"])
    for i, row in enumerate(ordered):
        commit, start, end = (row[k] for k in ("commitMS", "gpuStartMS", "gpuEndMS"))
        require(all(type(x) in (float, int) and math.isfinite(x) for x in (commit, start, end)))
        require(0 <= commit <= start < end)
        if i and ordered[i - 1]["phase"] == row["phase"] == "decode":
            # A preceding Mimi submission can still overlap the previous decode.
            gaps.append(max(0.0, start - covered_until))
            before_commit.append(max(0.0, commit - covered_until))
            phase = ordered[i - 2]["phase"] if i > 1 else None
            prior = phase if phase in ("mimi", "decode", "prefill") else "other"
            by_prior.setdefault(prior, []).append(gaps[-1])
            if ordered[i - 1].get("waitEndMS") is None or row.get("encodeStartMS") is None:
                missing_host_boundaries += 1
            else:
                source, parts = decode_gap_parts(ordered, i, covered_until)
                require(math.isclose(sum(parts), gaps[-1], abs_tol=1e-9))
                breakdowns.setdefault(source, []).append(parts)
        covered_until = max(covered_until, end)
    require(bool(gaps))
    return {
        "schemaVersion": 1, "scope": "observed-submissions-only", "eligibleForPromotion": False,
        "submissions": len(submissions), "adjacentDecodePairs": len(gaps),
        "medianGapMS": median(gaps), "meanGapMS": mean(gaps),
        "p95GapMS": sorted(gaps)[math.ceil(.95 * len(gaps)) - 1],
        "medianBeforeCommitMS": median(before_commit), "meanBeforeCommitMS": mean(before_commit),
        "pairsWithoutHostBoundaries": missing_host_boundaries,
        "uncoveredByBoundary": {key: summarize_gap_parts(parts) for key, parts in breakdowns.items()},
        "byPhaseBeforePair": {phase: {"pairs": len(values), "medianGapMS": median(values)}
                              for phase, values in by_prior.items()},
    }


def decode_budget(walls: Sequence[float], decode: Sequence[float], audio: float) -> Record:
    """Vary just the measured decode interval. A different device need not scale this way."""
    require(len(walls) == len(decode) == 40)
    require(all(type(v) in (int, float) and math.isfinite(v) and v > 0 for v in [audio, *walls, *decode]))
    target = 0.8
    limits = []
    for wall, duration in zip(walls, decode, strict=True):
        require(duration <= wall)
        # Preserve the residual of each *individual* request, including telemetry sync.
        limits.append((target * audio - (wall - duration)) / duration)
    # Keep at least 38 of 40 at target. The request at p95 can change as decode scales.
    limit = sorted(limits)[2]
    return {
        "targetWarmP95RTF": target, "assumption": "constant-wall-time-outside-decode",
        "maximumUniformDecodeTimeMultiplier": limit if limit >= 0 else None,
        "atTargetAtCurrentSpeed": sum(wall <= target * audio for wall in walls),
        "firstTenWarmP95RTF": sorted(walls[:10])[-1] / audio,
        "firstTwentyWarmP95RTF": sorted(walls[:20])[-2] / audio,
    }


def breakdown(summary: Record, takes: list[Record]) -> Record:
    # Endurance uses wall time including sync. Engine-only RTF excludes some of that time.
    ratios = summary["perWarmRTF"]
    peaks = summary["perTakeWorstThermal"][1:]
    require(len(ratios) == len(peaks) == len(takes) - 1 == 40)
    codes = summary["codesPerTake"]
    audio = summary["audioSecondsPerTake"]
    require(type(codes) is int and codes > 0)
    require(all(take["metrics"]["generatedTokens"] == codes
                and math.isclose(take["metrics"]["audioSeconds"], audio, abs_tol=1 / 24000)
                for take in takes))
    require(all(peak in ("nominal", "fair", "serious") for peak in peaks))
    walls = [take["durationSeconds"] for take in takes[1:]]
    decode = [take["metrics"]["decodeWallSeconds"] for take in takes[1:]]
    budget = decode_budget(walls, decode, audio)
    require(math.isclose(sorted(ratios)[37], summary["warmP95RTF"])
            and math.isclose(max(ratios), summary["warmMaximumRTF"]))
    blocks = []
    for start in range(0, 40, 10):
        group = takes[start + 1:start + 11]
        rtfs = ratios[start:start + 10]
        for take, ratio in zip(group, rtfs, strict=True):
            require(math.isclose(take["durationSeconds"] / take["metrics"]["audioSeconds"], ratio))

        def values(key: str) -> list[float]:
            data = [take["metrics"][key] for take in group]
            require(all(type(v) in (int, float) and math.isfinite(v) and v >= 0 for v in data))
            return data

        def per_group(*keys: str, scale: float = 1) -> float | None:
            # Some older captures have no process counters. Never impute a zero or
            # silently change the sample to the subset with measurements.
            if any(t["metrics"].get(key) is None for t in group for key in keys):
                return None
            return scale * sum(mean(values(key)) for key in keys) / codes

        blocks.append({
            "firstWarmIndex": start + 1, "lastWarmIndex": start + 10,
            "worstThermalCounts": dict(Counter(peaks[start:start + 10])),
            "meanRTF": mean(rtfs), "maxRTF": max(rtfs),
            "meanWallSeconds": mean(take["durationSeconds"] for take in group),
            "meanDecodeSeconds": mean(values("decodeWallSeconds")), "meanTTFCMS": mean(values("ttfcMS")),
            "meanDecodeMSPerGroup": 1000 * mean(values("decodeWallSeconds")) / codes,
            "meanProcessCPUMSPerGroup": per_group("cpuUserSeconds", "cpuSystemSeconds", scale=1000),
            "meanContextSwitchesPerGroup": per_group("contextSwitches"),
            "meanPageFaultsPerGroup": per_group("pageFaults"),
            "meanPrefillMS": mean(values("prefillMS")), "meanMarkingMS": mean(values("markingMS")),
            "meanPeakFootprintMiB": mean(values("peakPhysicalFootprintMB")),
            "meanPeakGPUAllocatedMiB": mean(values("peakGPUAllocatedMB")),
            "minimumHeadroomMiB": min(values("minimumHeadroomMB")),
        })
    by_peak = {}
    for state in ("nominal", "fair", "serious"):
        indices = [i for i, peak in enumerate(peaks) if peak == state]
        if indices:
            by_peak[state] = {
                "count": len(indices), "firstWarmIndex": indices[0] + 1,
                "medianRTF": median(ratios[i] for i in indices),
                "medianDecodeMSPerGroup": 1000 * median(decode[i] for i in indices) / codes,
            }
    wall_delta = blocks[-1]["meanWallSeconds"] - blocks[0]["meanWallSeconds"]
    decode_delta = blocks[-1]["meanDecodeSeconds"] - blocks[0]["meanDecodeSeconds"]
    return {
        "schemaVersion": 1, "scope": "headless-engine-only", "eligibleForPromotion": False,
        **{key: summary[key] for key in (
            "sequenceSeconds", "audioSecondsPerTake", "coldRTF", "warmP95RTF", "warmMaximumRTF",
            "memoryWarningTakes", "pressureEvents", "fastQCWarningTakes",
        )},
        "warmBlocks": blocks, "warmByWorstThermal": by_peak, "codesPerTake": codes,
        "lastVsFirstMeanSeconds": {"wall": wall_delta, "decode": decode_delta, "outsideDecode": wall_delta - decode_delta},
        "decodeSensitivity": budget,
        "lastVsFirstMeanRTFPercent": 100 * (blocks[-1]["meanRTF"] / blocks[0]["meanRTF"] - 1),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_id")
    parser.add_argument("--submissions", action="store_true", help="inspect a single feedback or counter probe")
    args = parser.parse_args(argv)
    try:
        result = json.dumps(replay(args.run_id, submissions=args.submissions), allow_nan=False, indent=2)
    except (OSError, ValueError, RuntimeError, LookupError, TypeError, AttributeError, ArithmeticError):
        # Validator exceptions can contain raw identifiers and local paths.
        print("Cannot replay this run. Check the probe type and local files for missing or inconsistent evidence.",
              file=sys.stderr)
        return 2
    print(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
