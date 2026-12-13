#!/usr/bin/env python3
"""Fail-closed per-take peak assertion for the Article 50 marking rollout.

CP-2's zero-peak design requires that publication-time audio marking leave
each take's peak footprint unchanged: the AudioSeal pass runs after
generation has ended, so nothing at or after the marking interval may exceed
the peak the take had already established. This checker reads the fresh
memory-qualification evidence manifest, walks every successful take's sample
sidecar, and asserts — within that take — that no sample at or after the
`before_marking` boundary exceeds the pre-marking peak beyond tolerance.

Within-take comparison is deliberate. Cross-run whole-lifecycle peak
comparison was tried first and refuted by its own control experiment
(2026-08-07): a `QWENVOICE_MARKING=off` run failed the cross-run bound worse
than the marked run in every mode, because per-take lifecycle peaks on the
8 GB canonical host swing hundreds of MB with system memory pressure across
back-to-back runs. The within-take marking-interval assertion measures the
marking pass itself (observed cost: +9 to +18 MB) and is immune to that
drift while still failing closed on any real regression — cache stacking,
a CPU-conv pathology, or an unreleased working set would each blow the
bound immediately.

The boundaries are captured by the adapter seam only when marking actually
executes, so a knob-disabled run fails this checker (missing boundaries)
and can never publish as marking evidence.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import TypeGuard


def unwrap_record(document: dict) -> dict:
    """Accepts a tracked record or a lane evidence manifest (whose deferred
    record payload lives under `historyRecord`)."""
    inner = document.get("historyRecord")
    return inner if isinstance(inner, dict) else document


def engine_rows_by_id(engine_dir: Path, errors: list[str]) -> dict[str, dict]:
    """The engine rows beside the sidecars, by generation ID ({} when absent).
    A line that is not a JSON object is an error, never silently skipped."""
    path = engine_dir / "generations.jsonl"
    if not path.is_file():
        return {}
    rows: dict[str, dict] = {}
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            row = None
        if not isinstance(row, dict):
            errors.append(f"{path.name} line {number}: not a JSON object")
            continue
        if isinstance(row.get("generationID"), str):
            if row["generationID"] in rows:
                errors.append(f"{path.name} line {number}: duplicate generation ID")
            rows[row["generationID"]] = row
    return rows


METAL_MEASUREMENT = "runtime-buffer-events-v1"


def valid_mb(value: object) -> TypeGuard[int | float]:
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and value >= 0)


def check_allocation_peak(take: dict, row: dict | None, tolerance_mb: float,
                          allow_legacy: bool, require_metal: bool,
                          samples: list[dict], errors: list[str]) -> None:
    """Preserve the legacy cumulative peak test. New Metal rows also have to
    cover the live buffers independent of preview and regular sampler ticks.
    No observed maximum proves a continuous driver high water.
    """
    label = str(take.get("cell", take.get("mode", "?")))
    notes = (row or {}).get("notes")
    version = notes.get("metal4AllocationMeasurement") if isinstance(notes, dict) else None
    metal = require_metal or version is not None
    if metal and (version != METAL_MEASUREMENT or not isinstance(notes, dict)
                  or notes.get("inferenceBackend") != "metal4"):
        errors.append(f"{label}: missing or unknown Metal allocation coverage")
        return
    stages = (row or {}).get("mlxMemoryByStage")

    def value(stage: str, key: str) -> float | None:
        fields = stages.get(stage) if isinstance(stages, dict) else None
        number = fields.get(key) if isinstance(fields, dict) else None
        return float(number) if valid_mb(number) else None

    before = value("before_marking", "peakMB")
    after = value("after_marking", "peakMB")
    if before is None or after is None:
        if allow_legacy and not metal:
            print(f"  {label:32} allocator check unavailable (legacy evidence)")
            return
        errors.append(f"{label}: missing or invalid marking peak snapshots")
        return
    if metal:
        # Allocation events are optional on a warm cache hit. Entry and
        # completion are emitted even when a whole phase reuses existing buffers.
        synthesis = ["before_stream", "synthesis_entry", "first_decoded", "before_state_release",
                     "synthesis_completed", "before_marking"]
        marking = ["marking_entry", "marking_completed", "after_marking"]
        for phase, expected, peak in (("synthesis", synthesis, before), ("marking", marking, after)):
            previous = 0.0 if phase == "synthesis" else before
            for name in expected:
                active = value(name, "activeMB")
                high = value(name, "peakMB")
                if active is None or high is None or not 0 < active <= high or not previous <= high <= peak:
                    errors.append(f"{label}: incomplete or inconsistent Metal stage {name}")
                    return
                previous = high
            event = phase + "_allocation"
            if isinstance(stages, dict) and event in stages:
                active = value(event, "activeMB")
                high = value(event, "peakMB")
                if active is None or high is None or not 0 < active <= high <= peak:
                    errors.append(f"{label}: inconsistent Metal {event} peak")
                    return
        # Corroborate the observed maximum against actual regular samples.
        # Model admission before session_start is outside the synthesis interval.
        boundaries = {s.get("boundary"): s["capturedUptimeNS"] for s in samples if s.get("kind") == "boundary"}
        start = boundaries.get("session_start")
        switch = boundaries["before_marking"]
        end = boundaries["after_marking"]
        starts = sum(s.get("kind") == "boundary" and s.get("boundary") == "session_start" for s in samples)
        if starts != 1 or start is None or not start < switch < end:
            errors.append(f"{label}: invalid Metal synthesis/marking interval")
            return
        for phase, low, high, peak in (("synthesis", start, switch, before), ("marking", switch, end, after)):
            observed = [s.get("gpuAllocatedMB") for s in samples if low <= s["capturedUptimeNS"] <= high]
            valid = [v for v in observed if valid_mb(v) and v > 0]
            if not valid or len(valid) != len(observed):
                errors.append(f"{label}: missing Metal samples during {phase}")
            elif max(valid) > peak + tolerance_mb:
                errors.append(f"{label}: {phase} allocation coverage missed a sampled Metal peak")
    verdict = "PASS" if before <= after <= before + tolerance_mb else "FAIL"
    source = "Metal observed" if metal else "legacy allocator"
    print(f"  {label:32} {source} peak before marking {before:8.3f} MiB  after {after:8.3f} MiB  {verdict}")
    if verdict == "FAIL":
        errors.append(f"{label}: inconsistent or raised {source} peak ({before:.3f} to {after:.3f} MiB)")


def footprint(row: dict) -> float | None:
    for key in ("physFootprintMB", "residentMB"):
        value = row.get(key)
        if valid_mb(value):
            return float(value)
    return None


def check_take(take: dict, sidecar: Path, pct: float, floor: float,
               errors: list[str]) -> list[dict]:
    """Validate the sampled process band and return the aligned sidecar."""
    label = f"{take.get('cell', take.get('mode', '?'))}"
    if not sidecar.is_file():
        errors.append(f"{label}: sample sidecar missing: {sidecar.name}")
        return []
    with sidecar.open(encoding="utf-8") as stream:
        rows = [json.loads(line) for line in stream]
    # Process and GPU probes can fail independently. Never discard a GPU
    # reading because the process probe failed on the same tick.
    rows = [r for r in rows if "capturedUptimeNS" in r]
    rows.sort(key=lambda r: r["capturedUptimeNS"])
    marks = {r["boundary"]: r["capturedUptimeNS"]
             for r in rows if r.get("kind") == "boundary" and footprint(r) is not None
             and r.get("boundary") in ("before_marking", "after_marking")}
    if set(marks) != {"before_marking", "after_marking"}:
        errors.append(
            f"{label}: marking boundaries absent — the publication marking "
            f"pass did not run (disabled or bypassed); unmarked takes cannot "
            f"publish as marking evidence")
        return []
    if (marks["after_marking"] <= marks["before_marking"] or
            sum(r.get("kind") == "boundary" and r.get("boundary") in marks for r in rows) != 2):
        errors.append(f"{label}: duplicate or misordered marking boundaries")
        return []
    before = marks["before_marking"]
    pre = [
        value for r in rows
        if r["capturedUptimeNS"] <= before and (value := footprint(r)) is not None
    ]
    post = [
        value for r in rows
        if r["capturedUptimeNS"] > before and (value := footprint(r)) is not None
    ]
    if not pre or not post:
        errors.append(f"{label}: sidecar has no samples on one side of the marking boundary")
        return rows
    peak_pre = max(pre)
    peak_post = max(post)
    allowed = peak_pre + max(peak_pre * pct / 100.0, floor)
    verdict = "PASS" if peak_post <= allowed else "FAIL"
    print(f"  {label:32} pre-marking peak {peak_pre:8.1f} MB  "
          f"at/after marking {peak_post:8.1f} MB  allowed {allowed:8.1f} MB  {verdict}")
    if peak_post > allowed:
        errors.append(
            f"{label}: footprint at/after the marking interval "
            f"({peak_post:.1f} MB) exceeds the take's pre-marking peak "
            f"({peak_pre:.1f} MB) beyond tolerance — the marking pass must "
            f"not raise the take peak")
    return rows


DEFAULT_POLICY = Path(__file__).resolve().parents[1] / "config" / "marking-peak-equality.json"


def load_tolerances(policy_path: Path) -> tuple[float, float, float]:
    """tolerancePercent, toleranceMB and mlxPeakToleranceMB from the tracked
    policy; a missing or malformed policy is a failure, never a silent default."""
    try:
        policy = json.loads(policy_path.read_text(encoding="utf-8"))
        percent = float(policy["tolerancePercent"])
        megabytes = float(policy["toleranceMB"])
        mlx_megabytes = float(policy["mlxPeakToleranceMB"])
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"marking peak equality: policy {policy_path} is unusable: {error}")
    if not all(valid_mb(x) for x in (percent, megabytes, mlx_megabytes)):
        raise SystemExit("marking peak equality: policy tolerances must be finite and nonnegative")
    return percent, megabytes, mlx_megabytes


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path,
                        help="fresh memory-qualification benchmark-evidence.json "
                             "(sample sidecars are resolved beside it)")
    parser.add_argument("--policy", type=Path, default=DEFAULT_POLICY,
                        help="config/marking-peak-equality.json; owns the tolerances")
    parser.add_argument("--tolerance-percent", type=float, default=None,
                        help="override the policy's tolerancePercent")
    parser.add_argument("--tolerance-mb", type=float, default=None,
                        help="override the policy's toleranceMB (floor absorbing sampler "
                             "cadence noise; the marking pass itself measures +9 to +18 MB)")
    parser.add_argument("--sidecar-dir", type=Path, default=None,
                        help="override the sidecar directory (default: "
                             "runtime/diagnostics/engine beside the manifest)")
    parser.add_argument("--allow-legacy-evidence", action="store_true",
                        help="replay evidence that predates the MLX marking snapshots: "
                             "report the exact MLX check as unavailable instead of failing")
    parser.add_argument("--require-metal4-events", action="store_true",
                        help="require current Metal allocation coverage even if the row lost its version")
    args = parser.parse_args(argv)

    policy_percent, policy_mb, mlx_tolerance_mb = load_tolerances(args.policy)
    if args.tolerance_percent is None:
        args.tolerance_percent = policy_percent
    if args.tolerance_mb is None:
        args.tolerance_mb = policy_mb

    if not valid_mb(args.tolerance_percent) or not valid_mb(args.tolerance_mb):
        parser.error("tolerances must be finite and nonnegative")
    record = unwrap_record(json.loads(args.evidence.read_text(encoding="utf-8")))
    sidecar_dir = args.sidecar_dir or (
        args.evidence.parent / "runtime" / "diagnostics" / "engine")

    errors: list[str] = []
    takes = [t for t in record.get("takes", [])
             if t.get("status") in (None, "success", "passed", "passedWithWarnings")]
    if not takes:
        errors.append(f"{args.evidence}: no successful takes in the record")
    engine_rows = engine_rows_by_id(sidecar_dir, errors)
    for take in takes:
        gid = take.get("generationID")
        if not isinstance(gid, str) or not gid:
            errors.append(f"take {take.get('cell', '?')}: missing generationID")
            continue
        samples = check_take(take, sidecar_dir / f"samples-{gid}.jsonl",
                             args.tolerance_percent, args.tolerance_mb, errors)
        if samples:
            check_allocation_peak(take, engine_rows.get(gid), mlx_tolerance_mb,
                                  args.allow_legacy_evidence, args.require_metal4_events, samples, errors)

    if errors:
        print("marking peak equality: FAIL", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1
    print("marking peak equality: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
