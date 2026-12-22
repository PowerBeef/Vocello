"""Shared UI timing evidence for the Mac and physical iPhone lanes."""
from __future__ import annotations

import base64
import json
import math
from pathlib import Path

from lib import ui_perf_samples
from lib import ui_perf_thresholds as calibration_rules

# Upper bounds in display intervals, aligned with UIPerfFrameProbe.
HISTOGRAM_BOUNDS = [1.25, 1.75, 2.75, 4.75, 8.0, 16.0, math.inf]


class GateError(ValueError):
    pass


def parse_markers(log_path: Path) -> dict[str, dict]:
    markers: dict[str, dict] = {}
    for line in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        prefix = "VOCELLO_UIPERF_SCENARIO="
        index = line.find(prefix)
        if index < 0:
            continue
        payload = line[index + len(prefix):].strip()
        try:
            marker = json.loads(base64.b64decode(payload))
        except Exception as error:
            raise GateError(f"unparsable scenario marker line: {error}") from None
        scenario = marker.get("scenario")
        if not scenario:
            raise GateError("scenario marker without a scenario name")
        if scenario in markers:
            raise GateError(f"scenario '{scenario}' emitted more than one marker")
        markers[scenario] = marker
    return markers


def load_probe_rows(path: Path) -> list[dict]:
    rows = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return rows


def find_probe_file(ui_perf_dir: Path, scenario: str, run_started_epoch_ms: int) -> Path:
    candidates = []
    for path in sorted(ui_perf_dir.glob(f"frames-*-{scenario}.jsonl")):
        try:
            launch_epoch = int(path.name.split("-")[1])
        except (IndexError, ValueError):
            continue
        # launch_epoch is device-clock, run start is host-clock; the minutes
        # of build/install between them dwarf ordinary NTP skew.
        if launch_epoch >= run_started_epoch_ms:
            candidates.append(path)
    if not candidates:
        raise GateError(f"scenario '{scenario}': no probe file newer than the run start")
    if len(candidates) > 1:
        raise GateError(
            f"scenario '{scenario}': {len(candidates)} probe files match this run; expected one"
        )
    return candidates[0]


def approximate_p95_gap_ms(histogram: list[int], refresh_ms: float) -> float | None:
    """Histogram-interpolated p95 of frame gaps (upper-bound biased; flagged
    approximate in the report)."""
    total = sum(histogram)
    if total == 0 or refresh_ms <= 0:
        return None
    target = 0.95 * total
    running = 0
    for bucket, count in enumerate(histogram):
        running += count
        if running >= target:
            bound = HISTOGRAM_BOUNDS[bucket]
            if math.isinf(bound):
                bound = 32.0
            return round(bound * refresh_ms, 2)
    return None


def enforced_scenarios(thresholds: dict | None) -> list[str]:
    if thresholds is None:
        return []
    return list(thresholds.get("enforce") or [])


def phase_hitch_rates(marker: dict, blocks: list[dict]) -> dict | None:
    try:
        return ui_perf_samples.phase_hitch_rates(marker, blocks)
    except ValueError as error:
        raise GateError(str(error)) from None


def cycle_hitch_rates(marker: dict, blocks: list[dict]) -> list[float] | None:
    try:
        return ui_perf_samples.cycle_hitch_rates(marker, blocks)
    except ValueError as error:
        raise GateError(str(error)) from None


def take_metrics(summary: dict) -> dict:
    metrics = {
        "uiHitchTimeMSPerS": summary["hitchTimeMSPerS"],
        "uiMaxGapMS": summary["maxGapMS"],
        "uiFramesDelivered": summary["framesDelivered"],
        "uiExpectedFrames": summary["expectedFrames"],
        "uiProbeCoverage": summary["probeCoverage"],
        "uiRefreshIntervalMS": summary["refreshIntervalMS"],
        "uiWindowDurationMS": summary["durationMS"],
        "uiActionCount": summary["actionCount"],
        "cpuUserSeconds": round(summary["cpuUserMS"] / 1000.0, 3),
        "cpuSystemSeconds": round(summary["cpuSystemMS"] / 1000.0, 3),
    }
    optional = {
        "uiHitchMSPerAction": summary.get("hitchMSPerAction"),
        "uiP95GapMSApprox": summary.get("p95GapMSApprox"),
        "physicalFootprintStartMB": summary.get("footprintStartMB"),
        "peakPhysicalFootprintMB": summary.get("footprintPeakMB"),
        "physicalFootprintDeltaMB": summary.get("footprintDeltaMB"),
        # The probe watchdog's launch-scoped summary is not mapped onto the
        # generation-scoped heartbeat metrics (audit #80).
        # ios-generation-active only: the memory samplers' cadence (audit #33).
        "samplerTargetIntervalMS": summary.get("samplerIntervalMS"),
    }
    metrics.update({key: value for key, value in optional.items() if value is not None})
    # Window-scoped samples (audit #80, #81).
    metrics.update(ui_perf_samples.take_metrics(summary))
    return metrics


def derivation_scenarios(argument: str | None, base: dict, expected: set[str]) -> list[str]:
    """The scenarios a derivation gives ceilings: ``--scenarios a,b,c``, or the
    confirmatory ones. The list must keep the base contract loadable, so it
    covers every confirmatory and every enforced scenario."""
    confirmatory = list(base["confirmatoryScenarios"])
    if argument is None:
        scenarios = confirmatory
    else:
        scenarios = [name.strip() for name in argument.split(",")]
        if not all(scenarios) or len(set(scenarios)) != len(scenarios):
            raise GateError("--scenarios must be a comma-separated list of distinct scenario names")
        if unknown := [name for name in scenarios if name not in expected]:
            raise GateError(f"--scenarios names unknown scenarios: {', '.join(unknown)}")
        if missing := [name for name in confirmatory if name not in scenarios]:
            raise GateError(f"--scenarios must keep the confirmatory scenarios: {', '.join(missing)}")
    if missing := [name for name in enforced_scenarios(base) if name not in scenarios]:
        raise GateError(f"the contract enforces scenarios the derivation gives no ceiling: {', '.join(missing)}")
    return scenarios


def derive_contract(records: list[dict], base: dict, scenarios: list[str], *, rule: str) -> dict:
    """A contract with ceilings for `scenarios`, derived by the shared rules. The
    confirmatory designation, the ``enforce`` list and its description carry over
    from `base`: a derivation moves ceilings, never what fails a run."""
    confirmatory = list(base["confirmatoryScenarios"])
    derived = calibration_rules.derive(records, {**base, "confirmatoryScenarios": scenarios}, rule=rule)
    contract: dict = {}
    for key, value in derived.items():
        if key == "basis" and scenarios != confirmatory:
            value = value.replace("Per confirmatory scenario", "Per scenario with a ceiling")
        if key == "confirmatoryScenarios":
            value = confirmatory
        contract[key] = value
        if key == "confirmatoryScenarios":
            for carried in ("enforce", "enforceDescription"):
                if carried in base:
                    contract[carried] = base[carried]
    return contract
