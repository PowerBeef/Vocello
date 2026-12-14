#!/usr/bin/env python3
"""Replay one retained local iPhone endurance run without a phone or publication."""
from __future__ import annotations

import argparse
from collections import Counter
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


def replay(run_id: str) -> Record:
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
    require(
        sentinel["runID"] == manifest["runID"] == run["id"] == run_id
        and sentinel["status"] == "ok" and manifest["status"] == run["status"] == "passed"
        and manifest["platform"] == run["platform"] == "ios"
        and manifest["benchmarkKind"] == run["kind"] == "engine-generation"
        and run["classification"] == "exploratory" and manifest["optimization"] == "-O"
        and PROBE_MODELS[probe] == sentinel["machineIdentifier"] == record["hardware"]["modelIdentifier"]
        and proof["validatorPassed"] is True and proof["memoryQualified"] is True
        and proof["crashDeltaPassed"] is True and manifest["crashDeltaPassed"] is True
        and manifest["expectedTakeCount"] == manifest["actualTakeCount"] == 41
        and proof["expectedTakeCount"] == proof["actualTakeCount"] == 41
        and source == evidence.load_json(base / "benchmark-source.json")["source"]
        and source["dirty"] is False and source["fingerprintsMatch"] is True
        and re.fullmatch(r"[a-f0-9]{40}", source["commit"]) is not None
    )
    wav, = diag.rglob("*.wav")
    require(evidence.digest_file(wav) == sentinel["outputEvidence"]["sha256"])
    inputs = evidence._ios_sentinel_takes(sentinel)
    ids = [item["generationID"] for item in inputs]
    require(len(ids) == 41 and all(re.fullmatch(r"[a-fA-F0-9-]{36}", key) for key in ids))
    rows = evidence.rows_by_generation(evidence.load_engine_rows(diag), ids)
    for row in rows:
        evidence.successful_row(row)
    require(not evidence.uses_forced_memory_profile(rows) and not evidence.armed_runtime_overrides(rows))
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
    summary = evidence.endurance_observation(sentinel, rows, memory)
    for actual, saved in (
        (observations, evidence.load_json(base / "memory-observations.json")),
        (takes, record["takes"]),
        (summary, evidence.load_json(base / "endurance.json")),
    ):
        require(evidence.canonical_bytes(actual) == evidence.canonical_bytes(saved))
    return {"runID": run_id, "sourceCommit": source["commit"], "probe": probe, **breakdown(summary, takes)}


def breakdown(summary: Record, takes: list[Record]) -> Record:
    # Endurance uses wall time including sync. Engine-only RTF excludes some of that time.
    ratios = summary["perWarmRTF"]
    peaks = summary["perTakeWorstThermal"][1:]
    require(len(ratios) == len(peaks) == len(takes) - 1 == 40)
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

        blocks.append({
            "firstWarmIndex": start + 1, "lastWarmIndex": start + 10,
            "worstThermalCounts": dict(Counter(peaks[start:start + 10])),
            "meanRTF": mean(rtfs), "maxRTF": max(rtfs),
            "meanWallSeconds": mean(take["durationSeconds"] for take in group),
            "meanDecodeSeconds": mean(values("decodeWallSeconds")), "meanTTFCMS": mean(values("ttfcMS")),
            "meanPeakFootprintMiB": mean(values("peakPhysicalFootprintMB")),
            "meanPeakGPUAllocatedMiB": mean(values("peakGPUAllocatedMB")),
            "minimumHeadroomMiB": min(values("minimumHeadroomMB")),
        })
    by_peak = {}
    for state in ("nominal", "fair", "serious"):
        selected = [rtf for rtf, peak in zip(ratios, peaks, strict=True) if peak == state]
        if selected:
            by_peak[state] = {"count": len(selected), "medianRTF": median(selected)}
    return {
        "schemaVersion": 1, "scope": "headless-engine-only", "eligibleForPromotion": False,
        **{key: summary[key] for key in (
            "sequenceSeconds", "audioSecondsPerTake", "coldRTF", "warmP95RTF", "warmMaximumRTF",
            "memoryWarningTakes", "pressureEvents", "fastQCWarningTakes",
        )},
        "warmBlocks": blocks, "warmByWorstThermal": by_peak,
        "lastVsFirstMeanRTFPercent": 100 * (blocks[-1]["meanRTF"] / blocks[0]["meanRTF"] - 1),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_id")
    args = parser.parse_args(argv)
    try:
        result = json.dumps(replay(args.run_id), allow_nan=False, indent=2)
    except (OSError, ValueError, RuntimeError, LookupError, TypeError, AttributeError, ArithmeticError):
        # Validator exceptions can contain raw identifiers and local paths.
        print("Cannot replay this run. Check the local endurance evidence for missing or inconsistent files.",
              file=sys.stderr)
        return 2
    print(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
