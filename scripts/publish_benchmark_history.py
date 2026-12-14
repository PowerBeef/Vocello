#!/usr/bin/env python3
"""Validate non-UI benchmark evidence and publish a compact history record.

This is the sole adapter between model-dependent non-UI runners and
``scripts/benchmark_history.py``.  It never copies raw audio, telemetry, labels,
or traces into Git.  Every subcommand first writes an atomic, allowlisted
``benchmark-evidence.json`` beside the untracked run artifacts, then asks the
registry to record it.  Once that manifest exists, delayed repair always calls
the registry directly so the frozen evidence is never regenerated.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import plistlib
import re
import shlex
import subprocess
import sys
import tempfile
import time
import wave
from typing import Any, Iterable
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
HISTORY_SCRIPT = ROOT / "scripts" / "benchmark_history.py"
MEMORY_POLICY_PATH = ROOT / "config" / "memory-qualification-policy.json"
# A successful profile's raw-trace policy: removed after publication, kept on an
# explicit --keep-trace, or kept by default for a memory profile (audit #69).
TRACE_RETENTION_POLICIES = ("summaryOnly", "keptExplicitly", "keptByDefault")
RETAINED_TRACE_POLICIES = frozenset({"keptExplicitly", "keptByDefault"})
SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
from lib import quality_parity, rtf as rtf_semantics  # noqa: E402
from lib import trace_cpu  # noqa: E402
from lib import trace_intervals  # noqa: E402
from lib.build_provenance import ProvenanceError, load_build_provenance  # noqa: E402
from lib.audio_qc import (  # noqa: E402
    SUCCESS_FINISH,
    AudioQCError,
    finite_number as audio_qc_finite_number,
    qc_record,
    quality_identity_fields,
)
from lib.audio_qc import history_record_schema_version as shared_record_schema_version  # noqa: E402

from delivery_quality_gate import CELL_ADHERENCE_ALGORITHM  # noqa: E402
from benchmark_memory import (  # noqa: E402
    MLX_END_OF_TAKE_STAGES,
    MemoryEvidenceError,
    TakeMemoryEvidence,
    UNOBSERVED_GAP_POLICY_KEY,
    qualify_memory_rows,
)
from language_bench_evidence import (  # noqa: E402
    LANGUAGE_SEED_POLICY,
    stable_default_seed,
)
from lib.language_metrics import (  # noqa: E402
    ACCURACY_METRIC_NORMALIZATIONS,
    ACCURACY_METRIC_VERSION,
    DELETION_RUN_WARNING_LENGTH,
    LANGUAGE_CHECK_KINDS,
    LANGUAGE_CONTROL_KIND,
    MAX_ACCURACY_ERROR_RATE,
    MIN_LANGUAGE_MATCH_SCORE,
    NEGATIVE_CONTROL_KIND,
    QC_ASR_ALGORITHM,
    QC_CHANNEL_CONSENSUS_ALGORITHM,
    QC_FAMILY_METRIC_PREFIXES,
    QC_OUTPUT_ALGORITHM,
    QC_OUTPUT_SCHEMA,
    QC_RECOGNITION_FAMILIES,
    QC_RECOGNITION_SCHEMA,
    QC_REQUIRED_PASS_COUNT,
    filler_counts,
    is_sha256,
    locale_matches_expected_language,
    primary_accuracy_metric,
    primary_accuracy_score,
    qc_take_verdict,
    recomputed_accuracy,
    run_channel_verdicts,
    single_family_meets_expectation,
    text_sha256 as text_sha256,
)
from lib import jsonio  # noqa: E402
TRIM_SEVERITY = {"softTrim": 1, "hardTrim": 2, "fullUnload": 3}
UINT64_MAX = (1 << 64) - 1
LANGUAGE_SENTINEL_SCHEMA = 2
LANGUAGE_SENTINEL_SCHEMAS = (2, 3)
LANGUAGE_OUTPUT_SCHEMA = 3
LANGUAGE_OUTPUT_ALGORITHM = "language-output-verifier-v3"
ASR_EVIDENCE_SCHEMA = 2
ASR_EVIDENCE_ALGORITHM = "apple-speech-file-consensus-v2"
ASR_REQUIRED_PASS_COUNT = 3
# Accuracy metric v4 (AQ-02 P2b, 2026-09-26): new records gate WER v2 (the
# segmentation-aware word rate, audit #43) and Korean's syllable rate under text
# normalization v3 (v2 plus the Chinese Traditional-to-Simplified fold), and
# keep publishing the plain word rate beside it; lib.language_metrics owns the
# version.
LANGUAGE_ACCURACY_METRIC_VERSION = ACCURACY_METRIC_VERSION
LANGUAGE_SAMPLING_VARIATION = "expressive"
# A QC v2 registry model id (config/qc/models.json), published as recognizer provenance.
SAFE_QC_MODEL_ID = re.compile(r"^[a-z0-9][a-z0-9._-]{0,95}$")
SAFE_LOCALE = re.compile(r"^[A-Za-z]{2,3}(?:[-_][A-Za-z0-9]{2,8})*$")
SAFE_CUSTOM_SPEAKER = re.compile(r"^[a-z][a-z0-9_]{1,31}$")
SAFE_DIGEST = re.compile(r"^[0-9a-f]{64}$")


class PublicationError(RuntimeError):
    pass


def _load_history_module():
    spec = importlib.util.spec_from_file_location("benchmark_history_runtime", HISTORY_SCRIPT)
    if spec is None or spec.loader is None:
        raise PublicationError("benchmark history module is unavailable")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def load_json(path: Path) -> dict[str, Any]:
    return jsonio.load_json(path, error=PublicationError)


def _as_dict(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def canonical_hardware_profile(platform: str) -> dict[str, Any]:
    payload = load_json(ROOT / "benchmarks" / "hardware-profiles.json")
    profiles = payload.get("profiles")
    if payload.get("schemaVersion") != 1 or not isinstance(profiles, list):
        raise PublicationError("hardware-profiles.json has an unsupported schema")
    matches = [
        profile for profile in profiles
        if isinstance(profile, dict)
        and profile.get("platform") == platform
        and profile.get("canonical") is True
    ]
    if len(matches) != 1:
        raise PublicationError(f"expected exactly one canonical {platform} hardware profile")
    return matches[0]


def _required_command_output(arguments: list[str], description: str) -> str:
    completed = subprocess.run(
        arguments, cwd=ROOT, text=True, capture_output=True, check=False
    )
    if completed.returncode:
        detail = completed.stderr.strip() or completed.stdout.strip() or "unknown failure"
        raise PublicationError(f"could not verify {description}: {detail}")
    value = completed.stdout.strip()
    if not value:
        raise PublicationError(f"could not verify {description}: empty result")
    return value


def verify_canonical_hardware(
    platform: str,
    *,
    ios_evidence: Iterable[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Prove the live benchmark host matches the tracked canonical profile.

    The registry's profile defaults are descriptive metadata, not runtime
    evidence.  Publication therefore performs this independent check before a
    profile ID is allowed into a manifest.
    """
    profile = canonical_hardware_profile(platform)
    if platform == "macos":
        model = _required_command_output(["sysctl", "-n", "hw.model"], "Mac model")
        memory_text = _required_command_output(
            ["sysctl", "-n", "hw.memsize"], "Mac physical memory"
        )
        try:
            memory_bytes = int(memory_text)
        except ValueError as error:
            raise PublicationError("Mac physical-memory evidence is not an integer") from error
        if model != profile.get("modelIdentifier") or memory_bytes != profile.get("memoryBytes"):
            raise PublicationError(
                "live Mac hardware does not match the canonical benchmark profile "
                f"({model}, {memory_bytes} bytes)"
            )
        return {"profileID": str(profile["id"])}

    if platform != "ios":
        raise PublicationError(f"unsupported benchmark platform: {platform}")
    records = list(ios_evidence or [])
    if not records:
        raise PublicationError("iOS hardware verification requires device sentinel evidence")
    versions: set[str] = set()
    for record in records:
        if (
            record.get("deviceModel") != "iPhone"
            or record.get("systemName") != "iOS"
            or not isinstance(record.get("systemVersion"), str)
            or not record.get("systemVersion")
        ):
            raise PublicationError("iOS sentinel lacks exact physical-iPhone OS evidence")
        versions.add(str(record["systemVersion"]))
    if len(versions) != 1:
        raise PublicationError("iOS benchmark sentinels do not share one OS version")

    descriptor, temporary = tempfile.mkstemp(prefix="vocello-hardware-", suffix=".json")
    os.close(descriptor)
    try:
        completed = subprocess.run(
            [
                "xcrun", "devicectl", "list", "devices", "--quiet", "--timeout", "5",
                "--json-output", temporary,
            ],
            cwd=ROOT, text=True, capture_output=True, check=False,
        )
        if completed.returncode:
            detail = completed.stderr.strip() or completed.stdout.strip() or "unknown failure"
            raise PublicationError(f"could not verify physical iPhone hardware: {detail}")
        payload = load_json(Path(temporary))
    finally:
        Path(temporary).unlink(missing_ok=True)

    devices = (payload.get("result") or {}).get("devices")
    if not isinstance(devices, list):
        raise PublicationError("devicectl returned no device inventory")
    expected_version = next(iter(versions))
    candidates: list[dict[str, Any]] = []
    for device in devices:
        if not isinstance(device, dict):
            continue
        hardware = device.get("hardwareProperties") or {}
        properties = device.get("deviceProperties") or {}
        connection = device.get("connectionProperties") or {}
        reachable = (
            connection.get("pairingState") == "paired"
            or connection.get("tunnelState") in {"connected", "available"}
        )
        if (
            hardware.get("platform") == "iOS"
            # Xcode 27's CoreDevice also lists Simulator runtimes as paired devices.
            and hardware.get("reality") != "simulated"
            and properties.get("osVersionNumber") == expected_version
            and reachable
        ):
            candidates.append(device)
    if len(candidates) != 1:
        raise PublicationError(
            "iOS sentinel evidence does not resolve to exactly one reachable CoreDevice"
        )
    observed_model = (candidates[0].get("hardwareProperties") or {}).get("productType")
    if observed_model != profile.get("modelIdentifier"):
        raise PublicationError(
            "physical iPhone does not match the canonical benchmark profile "
            f"({observed_model!r})"
        )
    return {"profileID": str(profile["id"])}


def validate_probe_limits(probe: str, rows: list[dict[str, Any]]) -> None:
    """Agree with the shipping artifact, actual Metal buffer and loaded pipelines."""
    families = {"iphone15": 8, "iphone15pro": 9, "iphone17pro": 10}
    if probe not in families or not rows:
        raise PublicationError("the physical hardware probe has no recognized device or rows")
    catalog = load_json(ROOT / "Sources/Resources/qwenvoice_production_model_catalog.json")
    sizes = {
        key: file["sizeBytes"]
        for artifact in catalog["artifacts"]
        for file in artifact["files"] if file["relativePath"] == "model.safetensors"
        for key in (artifact["modelID"], f"{artifact['modelID']}_{artifact['variantID']}")
    }
    family = families[probe]
    for row in rows:
        notes = _as_dict(row.get("notes"))

        def metric(key: str) -> int:
            value = notes.get(f"metal4{key}")
            if not isinstance(value, str) or not re.fullmatch(r"[0-9]{1,20}", value):
                raise PublicationError(f"missing or invalid Metal hardware evidence for {key}")
            return int(value)

        source = metric("TalkerSourceBytes")
        if (metric("AppleFamily") != family
                or notes.get("metal4MatrixBackend") != ("mppNAX" if family >= 10 else "simdgroupFP32")
                or sizes.get(row.get("modelID")) != source
                or not 0 < source <= metric("TalkerBufferBytes") <= metric("MaxBufferBytes")
                or metric("RecommendedWorkingSetBytes") <= 0
                or metric("ValidatedPipelinesAtStart") <= 0
                or not 0 < metric("StaticThreadgroupPeakAtStart") <= metric("MaxThreadgroupBytes")):
            raise PublicationError("hardware probe did not establish the required Metal limits")


def verify_probe_hardware(probe: str, sentinel: dict[str, Any]) -> dict[str, Any]:
    """Cross-check a designated test unit without assigning a canonical profile."""
    from ios_device_eligibility import PROBE_MODELS
    from lib.ios_coredevice_probe import list_devices_json, pick_device

    selected = os.environ.get("QVOICE_IOS_DEVICE_ID")
    if not selected or probe not in PROBE_MODELS:
        raise PublicationError("a hardware probe needs one explicitly designated iPhone")
    device = pick_device(list_devices_json(), selected)
    model = PROBE_MODELS[probe]
    memory = sentinel.get("physicalMemoryBytes")
    if (not device
            or device.get("hardwareProperties", {}).get("platform") != "iOS"
            or device.get("hardwareProperties", {}).get("productType") != model
            or device.get("connectionProperties", {}).get("pairingState") != "paired"
            or sentinel.get("deviceModel") != "iPhone" or sentinel.get("systemName") != "iOS"
            or sentinel.get("machineIdentifier") != model
            or not isinstance(sentinel.get("systemVersion"), str) or not sentinel["systemVersion"]
            or device.get("deviceProperties", {}).get("osVersionNumber") != sentinel["systemVersion"]
            or type(memory) is not int or memory <= 0):
        raise PublicationError("the physical iPhone, OS or memory evidence does not match the experiment")
    return {"modelIdentifier": model, "memoryBytes": memory}


def ios_run_hardware_evidence(diagnostics: Path, run_id: str) -> list[dict[str, Any]]:
    """Return privacy-reduced physical-device evidence for one headless iOS run."""
    candidates = [diagnostics / run_id / "manifest.json"]
    if diagnostics.name == run_id:
        candidates.append(diagnostics / "manifest.json")
    existing = list(dict.fromkeys(path for path in candidates if path.is_file()))
    if len(existing) != 1:
        raise PublicationError(
            "iOS headless benchmark requires exactly one run-scoped diagnostics manifest"
        )
    manifest = load_json(existing[0])
    if manifest.get("runID") != run_id:
        raise PublicationError("iOS diagnostics manifest does not match the benchmark run")
    return [{
        "deviceModel": manifest.get("deviceModel"),
        "systemName": manifest.get("systemName"),
        "systemVersion": manifest.get("systemVersion"),
    }]


canonical_bytes = jsonio.canonical_bytes


digest_bytes = jsonio.sha256_bytes


def digest_file(path: Path) -> str:
    return jsonio.sha256_file(path, error=PublicationError)


IOS_APP_EXECUTABLE = ROOT / "build/cache/xcode/ios-device/Build/Products/Release-iphoneos/Vocello.app/Vocello"
IOS_BUILD_PROVENANCE = ROOT / "build/cache/xcode/ios-device/last-build.json"


def validated_ios_app_optimization(
    provenance: Path | None = None,
    executable: Path | None = None,
    *,
    executed_sha256: str | None = None,
) -> str:
    """Optimization of the installed iOS app, bound to the build receipt and its bytes.

    `scripts/ios_device.sh build --optimized` writes the receipt with the app executable's
    digest; publication refuses an unoptimized build or a label the receipt cannot prove
    (missing receipt, failed build, other platform, rebuilt binary, or executedSHA256 mismatch).
    """
    try:
        receipt = load_build_provenance(
            provenance or IOS_BUILD_PROVENANCE,
            platform="ios",
            executed_sha256=executed_sha256,
            producer_prefix="scripts/ios_device.sh build",
        )
    except ProvenanceError as error:
        raise PublicationError(f"iOS app optimization is unproven: {error}") from error
    expected = (executable or IOS_APP_EXECUTABLE).resolve()
    if receipt["executable"] != expected:
        raise PublicationError(
            "iOS build receipt describes a different executable than the installed app"
        )
    optimization = str(receipt["optimization"])
    if optimization != "-O":
        raise PublicationError(
            f"iOS benchmark publication requires an optimized (-O) build, not {optimization!r}"
        )
    return optimization


def canonical_engine_matrix_scope(result_takes: list[dict[str, Any]]) -> str:
    """`canonical` when a `vocello bench` run covered the full Speed matrix.

    The canonical engine matrix mirrors the XCUITest one: Custom, Design and
    Clone Speed models, short/medium/long prompts, three warm repetitions per
    length and one cold medium take for the two non-clone modes; delivery
    cells or any other shape publish as `focused`.
    """
    cells = {str(take.get("cell", "")) for take in result_takes}
    if any(take.get("delivery") for take in result_takes):
        return "focused"
    expected: set[str] = set()
    for mode in ("custom", "design", "clone"):
        if mode != "clone":
            expected.add(f"{mode}/speed/medium/cold#0")
        for length in ("short", "medium", "long"):
            for repetition in range(3):
                expected.add(f"{mode}/speed/{length}/warm#{repetition}")
    return "canonical" if cells == expected and len(result_takes) == len(expected) else "focused"


def validated_macos_cli_optimization(
    binary: Path | None = None,
    *,
    executed_sha256: str | None = None,
) -> str:
    """Return the optimization identity only when it is bound to the exact CLI bytes.

    `executed_sha256` is the digest the bench stamped into its results manifest
    from its own executable; when given it must equal the receipt's digest, so
    the label describes the process that produced the rows, not a file path.
    """
    resolved = (binary or (ROOT / "build" / "vocello")).resolve()
    provenance_path = resolved.with_name(resolved.name + ".provenance.json")
    provenance = load_json(provenance_path)
    required = {
        "schemaVersion": 1,
        "producer": "scripts/build.sh cli-optimized",
        "status": "passed",
        "scheme": "VocelloCLI",
        "configuration": "Release",
        "architecture": "arm64",
        "optimization": "O",
    }
    mismatches = [
        key for key, expected in required.items()
        if provenance.get(key) != expected
    ]
    try:
        relative = resolved.relative_to(ROOT.resolve()).as_posix()
    except ValueError as error:
        raise PublicationError("macOS benchmark CLI must remain inside the repository") from error
    if provenance.get("executableRelativePath") != relative:
        mismatches.append("executableRelativePath")
    if provenance.get("executableSHA256") != digest_file(resolved):
        mismatches.append("executableSHA256")
    if executed_sha256 is not None and provenance.get("executableSHA256") != executed_sha256.lower():
        mismatches.append("executedSHA256")
    if mismatches:
        raise PublicationError(
            "macOS engine benchmark requires a hash-bound optimized CLI build; "
            f"invalid provenance fields: {', '.join(sorted(set(mismatches)))}"
        )
    return "-O"


utc_now = jsonio.utc_now


def atomic_json(path: Path, payload: dict[str, Any]) -> None:
    jsonio.atomic_json(path, payload, allow_nan=False)


def history_git_state() -> dict[str, Any]:
    return _load_history_module().git_state()


# The app's macOS diagnostic reports (RF-61, audit step 45): a crash report is
# `Vocello-<date>.ips` (the legacy form ends `.crash`); a hang or a spin is
# `Vocello_<date>_<host>.hang` or `.spin`, which spindump writes to the system
# directory. scripts/lib/shared.sh (mac_new_diagnostic_reports) keeps the same
# list for the UI lanes and the gate.
MACOS_REPORT_PATTERNS = ("Vocello-*.ips", "Vocello[-_]*.crash", "Vocello[-_]*.hang", "Vocello[-_]*.spin")
SYSTEM_DIAGNOSTIC_REPORTS_VARIABLE = "QVOICE_SYSTEM_DIAGNOSTIC_REPORTS"
# macOS writes a report a few seconds after the process died or was sampled, so
# a delta that found nothing waits this long and reads once more.
CRASH_DELTA_SETTLE_VARIABLE = "QVOICE_CRASH_DELTA_SETTLE_SECONDS"
DEFAULT_CRASH_DELTA_SETTLE_SECONDS = 5.0


def macos_report_paths() -> list[Path]:
    """The app's crash, hang and spin reports in the user's report directory
    and, when it can be read, the system's."""
    roots = [
        Path.home() / "Library" / "Logs" / "DiagnosticReports",
        Path(os.environ.get(SYSTEM_DIAGNOSTIC_REPORTS_VARIABLE) or "/Library/Logs/DiagnosticReports"),
    ]
    paths: list[Path] = []
    for root in roots:
        try:
            if not root.is_dir():
                continue
            for pattern in MACOS_REPORT_PATTERNS:
                paths.extend(path for path in root.glob(pattern) if path.is_file())
        except OSError:
            continue
    return paths


def crash_delta_settle_seconds() -> float:
    raw = os.environ.get(CRASH_DELTA_SETTLE_VARIABLE)
    try:
        seconds = float(raw) if raw not in (None, "") else DEFAULT_CRASH_DELTA_SETTLE_SECONDS
    except ValueError:
        return DEFAULT_CRASH_DELTA_SETTLE_SECONDS
    return seconds if math.isfinite(seconds) and seconds >= 0 else DEFAULT_CRASH_DELTA_SETTLE_SECONDS


def crash_digests(scope: str, diagnostics: Path | None = None) -> list[str]:
    if scope == "none":
        return []
    if scope == "macos":
        candidates = macos_report_paths()
    elif scope == "ios":
        if diagnostics is None or not diagnostics.is_dir():
            raise PublicationError("iOS crash proof requires a pulled pre-run diagnostics directory")
        candidates = [
            path for path in diagnostics.rglob("*")
            if path.is_file() and "crashes" in {part.lower() for part in path.parts}
        ]
    else:
        raise PublicationError(f"unsupported crash proof scope: {scope}")
    return sorted({digest_file(path) for path in candidates})


HOST_IDENTITY_HARDWARE_KEYS = ("osVersion", "osBuild")
HOST_IDENTITY_TOOLCHAIN_KEYS = ("xcodeVersion", "xcodeBuild", "swiftVersion")


def macos_host_identity() -> dict[str, str]:
    """OS and Xcode/Swift identity of the measuring Mac, captured with the run.

    The probes and formatting are the registry's record-time ones
    (`mac_runtime_hardware`, `default_toolchain`), taken before the run so the
    evidence carries the identity of the host that measured it. A baseline built
    from that evidence later never borrows a toolchain installed after the run,
    and beta toolchains that share a marketing version stay apart (audit #14).
    """
    history = _load_history_module()
    try:
        xcode = history.run_command(["xcodebuild", "-version"]).splitlines()
        swift = history.run_command(["swiftc", "--version"]).splitlines()
        identity = {
            "osVersion": history.run_command(["sw_vers", "-productVersion"]),
            "osBuild": history.run_command(["sw_vers", "-buildVersion"]),
            "xcodeVersion": xcode[0].removeprefix("Xcode ") if xcode else "",
            "xcodeBuild": xcode[1].removeprefix("Build version ") if len(xcode) > 1 else "",
            "swiftVersion": swift[0] if swift else "",
        }
    except history.HistoryError as error:
        raise PublicationError(f"could not capture the host OS/toolchain identity: {error}") from error
    if missing := sorted(key for key, value in identity.items() if not value):
        raise PublicationError("host OS/toolchain identity is incomplete: " + ", ".join(missing))
    return identity


def snapshot_host_identity(snapshot_path: Path) -> dict[str, str]:
    """The run-time host identity a macOS pre-run snapshot recorded, if any.

    Older snapshots carry none; publication then leaves the fields to the
    registry's record-time probes, and a governed baseline comparison refuses
    the evidence rather than guess."""
    if not snapshot_path.is_file():
        return {}
    host = load_json(snapshot_path).get("host")
    if not isinstance(host, dict):
        return {}
    return {
        key: value for key, value in host.items()
        if key in (*HOST_IDENTITY_HARDWARE_KEYS, *HOST_IDENTITY_TOOLCHAIN_KEYS)
        and isinstance(value, str) and value
    }


def capture_snapshot(output: Path, crash_scope: str, crash_diagnostics: Path | None = None) -> None:
    state = history_git_state()
    payload: dict[str, Any] = {
        "schemaVersion": 1,
        "capturedAt": utc_now(),
        "source": state,
        "crashEvidence": {
            "scope": crash_scope,
            "digests": crash_digests(crash_scope, crash_diagnostics),
        },
    }
    if crash_scope == "macos":
        payload["host"] = macos_host_identity()
    atomic_json(output, payload)


def source_from_snapshot(snapshot_path: Path) -> dict[str, Any]:
    if not snapshot_path.is_file():
        raise PublicationError(
            f"missing pre-run source snapshot: {snapshot_path}; rerun the benchmark from the start"
        )
    if snapshot_path.name != "benchmark-source.json":
        raise PublicationError("pre-run snapshot must be named benchmark-source.json")
    return _load_history_module().source_state_for_artifact(snapshot_path.parent)


def crash_delta_from_snapshot(
    snapshot_path: Path,
    *,
    expected_scope: str,
    diagnostics: Path | None = None,
) -> dict[str, Any]:
    snapshot = load_json(snapshot_path)
    crash_evidence = snapshot.get("crashEvidence")
    if not isinstance(crash_evidence, dict) or crash_evidence.get("scope") != expected_scope:
        raise PublicationError(f"pre-run snapshot lacks {expected_scope} crash evidence")
    before = crash_evidence.get("digests")
    if not isinstance(before, list) or not all(isinstance(item, str) for item in before):
        raise PublicationError("pre-run crash digest set is malformed")
    after = crash_digests(expected_scope, diagnostics)
    added = sorted(set(after) - set(before))
    if not added and expected_scope == "macos":
        # A report can land a few seconds after the run: the final read waits for it.
        settle = crash_delta_settle_seconds()
        if settle > 0:
            time.sleep(settle)
            added = sorted(set(crash_digests(expected_scope, diagnostics)) - set(before))
    if added:
        raise PublicationError(f"benchmark produced {len(added)} new crash report(s)")
    return {"passed": True, "count": 0}


finite_number = audio_qc_finite_number


def find_engine_files(diagnostics: Path) -> list[Path]:
    direct = diagnostics / "engine" / "generations.jsonl"
    if direct.is_file():
        return [direct]
    paths = sorted(
        path for path in diagnostics.rglob("generations.jsonl")
        if path.parent.name == "engine" and path.is_file()
    )
    if not paths:
        raise PublicationError(f"no engine/generations.jsonl under {diagnostics}")
    return paths


def load_engine_rows(diagnostics: Path) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    for path in find_engine_files(diagnostics):
        for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if not line.strip():
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError as error:
                raise PublicationError(f"invalid telemetry JSON at {path}:{line_number}: {error}") from error
            if isinstance(row, dict) and row.get("layer") == "engine":
                rows.append(row)
    return rows


def load_app_rows(diagnostics: Path) -> list[dict[str, Any]]:
    direct = diagnostics / "app" / "generations.jsonl"
    paths = [direct] if direct.is_file() else sorted(
        path for path in diagnostics.rglob("generations.jsonl")
        if path.parent.name == "app" and path.is_file()
    )
    if not paths:
        raise PublicationError(f"no app/generations.jsonl under {diagnostics}")
    rows: list[dict[str, Any]] = []
    for path in paths:
        for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if not line.strip():
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError as error:
                raise PublicationError(
                    f"invalid app telemetry JSON at {path}:{line_number}: {error}"
                ) from error
            if isinstance(row, dict) and row.get("layer") == "app":
                rows.append(row)
    return rows


def validate_language_app_row(
    row: dict[str, Any], *, run_id: str, cell_id: str, planned_take: dict[str, Any]
) -> None:
    notes = _as_dict(row.get("notes"))
    finish = str(row.get("finishReason", "")).lower()
    frontend = _as_dict(row.get("frontendMetrics"))
    submit_to_completed = finite_number(frontend.get("submitToCompletedMS"))
    if (
        not isinstance(row.get("schemaVersion"), int) or row["schemaVersion"] < 7
        or row.get("layer") != "app"
        or row.get("generationID") is None
        or row.get("mode") != planned_take.get("mode")
        or finish not in SUCCESS_FINISH
        or notes.get("benchRunID") != run_id
        or notes.get("benchCell") != cell_id
        or submit_to_completed is None
        or submit_to_completed <= 0
    ):
        raise PublicationError(f"language cell {cell_id} app telemetry identity is invalid")


def _row_process_id(row: dict[str, Any]) -> int | None:
    """Return the positive process identifier recorded on a telemetry row or its summary."""
    for candidate in (
        row.get("processIdentifier"),
        row.get("processID"),
        _as_dict(row.get("summary")).get("processID"),
    ):
        if isinstance(candidate, int) and not isinstance(candidate, bool) and candidate > 0:
            return candidate
    return None


def correlated_ios_app_rows(
    *,
    diagnostics: Path,
    engine_rows: Iterable[dict[str, Any]],
    takes: Iterable[dict[str, Any]],
    run_id: str,
) -> list[dict[str, Any]]:
    """Select one completed app row for each ordered iOS engine generation.

    iOS runs the app and engine in one process; verbose telemetry captures
    process memory on both layers across their respective windows (merged by
    `qualify_memory_rows`), while frontend lifecycle timing stays owned by the
    app row and bound into the selected-evidence digest.
    """
    ordered_engine = list(engine_rows)
    ordered_takes = list(takes)
    if len(ordered_engine) != len(ordered_takes) or not ordered_engine:
        raise PublicationError("iOS app correlation requires matching non-empty engine/take rows")
    indexed: dict[str, list[dict[str, Any]]] = {}
    for row in load_app_rows(diagnostics):
        generation_id = row.get("generationID")
        if isinstance(generation_id, str):
            indexed.setdefault(generation_id.lower(), []).append(row)

    selected: list[dict[str, Any]] = []
    for index, (engine, take) in enumerate(zip(ordered_engine, ordered_takes), start=1):
        generation_id = engine.get("generationID")
        if not isinstance(generation_id, str) or not generation_id:
            raise PublicationError("iOS engine telemetry lacks a generation ID")
        if str(take.get("generationID", "")).lower() != generation_id.lower():
            raise PublicationError(
                f"iOS take {index} does not identify engine generation {generation_id}"
            )
        matches = indexed.get(generation_id.lower(), [])
        if len(matches) != 1:
            raise PublicationError(
                f"iOS generation {generation_id} has {len(matches)} app rows; expected exactly one"
            )
        app = matches[0]
        notes = _as_dict(app.get("notes"))
        frontend = _as_dict(app.get("frontendMetrics"))
        timings = _as_dict(app.get("timingsMS"))
        frontend_completed = finite_number(frontend.get("submitToCompletedMS"))
        timing_completed = finite_number(timings.get("submitToCompletedMS"))
        finish = str(app.get("finishReason", "")).lower()
        expected_cell = take.get("cell")
        expected_mode = take.get("mode")
        if (
            not isinstance(app.get("schemaVersion"), int) or app["schemaVersion"] < 8
            or app.get("layer") != "app"
            or str(app.get("generationID", "")).lower() != generation_id.lower()
            or app.get("mode") != expected_mode
            or finish not in SUCCESS_FINISH
            or notes.get("benchRunID") != run_id
            or str(notes.get("benchTakeIndex", "")) != str(index)
            or notes.get("benchCell") != expected_cell
            or frontend_completed is None or frontend_completed <= 0
            or timing_completed is None or timing_completed != frontend_completed
        ):
            raise PublicationError(
                f"iOS generation {generation_id} app telemetry identity/completion is invalid"
            )
        engine_pid = _row_process_id(engine)
        app_pid = _row_process_id(app)
        if engine_pid is not None and app_pid is not None and engine_pid != app_pid:
            raise PublicationError(
                f"iOS generation {generation_id} app PID {app_pid} differs from engine PID {engine_pid}"
            )
        selected.append(app)
    return selected


def rows_by_generation(rows: Iterable[dict[str, Any]], generation_ids: Iterable[str]) -> list[dict[str, Any]]:
    indexed: dict[str, list[dict[str, Any]]] = {}
    for row in rows:
        generation_id = row.get("generationID")
        if isinstance(generation_id, str):
            indexed.setdefault(generation_id.lower(), []).append(row)
    selected: list[dict[str, Any]] = []
    for generation_id in generation_ids:
        matches = indexed.get(generation_id.lower(), [])
        if len(matches) != 1:
            raise PublicationError(
                f"generation {generation_id} has {len(matches)} engine rows; expected exactly one"
            )
        selected.append(matches[0])
    return selected


def successful_row(row: dict[str, Any]) -> None:
    finish = str(row.get("finishReason", "")).lower()
    if finish not in SUCCESS_FINISH:
        raise PublicationError(f"generation {row.get('generationID')} has unsuccessful finishReason={finish!r}")
    output = row.get("outputMetrics")
    if not isinstance(output, dict) or output.get("readableWAV") is not True or output.get("atomicallyPublished") is not True:
        raise PublicationError(f"generation {row.get('generationID')} lacks readable atomic WAV proof")
    qc = row.get("audioQC")
    if int(row.get("schemaVersion", 0)) >= 7 and (
        not isinstance(qc, dict)
        or any(qc.get(key) is None for key in ("verdict", "instabilityVerdict", "writtenOutputVerdict"))
    ):
        raise PublicationError(
            f"generation {row.get('generationID')} lacks schema-v7 instability/written-output QC verdicts"
        )
    if int(row.get("schemaVersion", 0)) >= 7 and not isinstance(row.get("backendMetrics"), dict):
        raise PublicationError(f"generation {row.get('generationID')} lacks schema-v7 backendMetrics")
    verdicts = [
        str(qc.get(key)).lower()
        for key in ("verdict", "instabilityVerdict", "writtenOutputVerdict")
        if isinstance(qc, dict) and qc.get(key) is not None
    ]
    if not verdicts or any(verdict not in {"pass", "warn"} for verdict in verdicts):
        raise PublicationError(f"generation {row.get('generationID')} has unacceptable audio QC={verdicts!r}")


def row_metrics(
    row: dict[str, Any], take: dict[str, Any] | None = None, *, platform: str | None = None,
) -> dict[str, float]:
    derived = _as_dict(row.get("derivedMetrics"))
    summary = _as_dict(row.get("summary"))
    timings = _as_dict(row.get("timingsMS"))
    backend = _as_dict(row.get("backendMetrics"))
    typed_timings = {
        item.get("key"): item.get("milliseconds")
        for item in backend.get("timings", [])
        if isinstance(item, dict)
    }
    resources = _as_dict(summary.get("processResourceUsage"))
    minor_faults = finite_number(resources.get("minorPageFaults")) or 0.0
    major_faults = finite_number(resources.get("majorPageFaults")) or 0.0
    voluntary_switches = finite_number(resources.get("voluntaryContextSwitches")) or 0.0
    involuntary_switches = finite_number(resources.get("involuntaryContextSwitches")) or 0.0
    block_inputs = finite_number(resources.get("blockInputOperations")) or 0.0
    block_outputs = finite_number(resources.get("blockOutputOperations")) or 0.0
    stage_marks = backend.get("stages") or row.get("stageMarks") or summary.get("stageMarks") or []
    trim_levels = [
        (mark.get("metadata") or {}).get("level")
        for mark in stage_marks
        if isinstance(mark, dict) and mark.get("stage") == "memory_trim"
    ]
    candidates = {
        # Standard real-time factor (request wall ÷ audio, lower is faster);
        # the decode-loop speedup legacy records called "rtf" keeps its own key.
        "rtf": rtf_semantics.engine_rtf(row),
        "requestWallSeconds": rtf_semantics.request_wall_seconds(row),
        "decodeSpeedupX": rtf_semantics.decode_speedup(row),
        "tokensPerSecond": derived.get("tokensPerSecond"),
        "decodeWallSeconds": derived.get("decodeWallSeconds"),
        "audioSeconds": derived.get("audioSeconds"),
        "generatedTokens": derived.get("generatedTokenCount"),
        "modelLoadMS": typed_timings.get("modelLoad", timings.get("native_model_load_ms")),
        "prewarmMS": typed_timings.get("explicitPrewarm", timings.get("native_prewarm_ms")),
        "finalizationMS": typed_timings.get("finalWAVFinish", timings.get("native_final_wav_finish_ms")),
        "peakPhysicalFootprintMB": summary.get("physFootprintPeakMB"),
        "peakResidentMB": summary.get("residentPeakMB"),
        "peakCompressedMB": summary.get("compressedPeakMB"),
        "peakGPUAllocatedMB": summary.get("gpuAllocatedPeakMB"),
        "minimumHeadroomMB": summary.get("headroomMinMB"),
        "cpuUserSeconds": (
            float(resources["userCPUTimeMS"]) / 1_000.0
            if finite_number(resources.get("userCPUTimeMS")) is not None else None
        ),
        "cpuSystemSeconds": (
            float(resources["systemCPUTimeMS"]) / 1_000.0
            if finite_number(resources.get("systemCPUTimeMS")) is not None else None
        ),
        "pageFaults": minor_faults + major_faults if resources else None,
        "contextSwitches": voluntary_switches + involuntary_switches if resources else None,
        "blockIOOperations": block_inputs + block_outputs if resources else None,
        "samplerTargetIntervalMS": (
            float(summary["targetIntervalNS"]) / 1_000_000.0
            if finite_number(summary.get("targetIntervalNS")) is not None else None
        ),
        "samplerEffectiveMedianIntervalMS": (
            float(summary["effectiveIntervalNS"]) / 1_000_000.0
            if finite_number(summary.get("effectiveIntervalNS")) is not None else None
        ),
        "samplerMaximumLatenessMS": (
            float(summary["maximumLatenessNS"]) / 1_000_000.0
            if finite_number(summary.get("maximumLatenessNS")) is not None else None
        ),
        "samplerMaximumDriftMS": (
            float(summary["maximumDriftNS"]) / 1_000_000.0
            if finite_number(summary.get("maximumDriftNS")) is not None else None
        ),
        "samplerBoundarySampleCount": summary.get("boundarySampleCount"),
        # What the boundary captures cost the generation path, which awaits
        # them inline (rows since 2026-09-25, audit #65).
        "samplerBoundaryCaptureTotalMS": (
            float(summary["boundaryCaptureTotalNS"]) / 1_000_000.0
            if finite_number(summary.get("boundaryCaptureTotalNS")) is not None else None
        ),
        "samplerCaptureFailureCount": summary.get("captureFailureCount"),
        "memoryTrimCount": len(trim_levels),
        "maximumTrimLevel": max(
            (TRIM_SEVERITY.get(level, 0) for level in trim_levels if isinstance(level, str)),
            default=0,
        ),
    }
    # The startup windows the standard RTF leaves out of the request wall.
    candidates.update(rtf_semantics.startup_windows_ms(row) or {})
    if take is not None:
        observed = finite_number(take.get("firstChunkMS"))
        measurement = _as_dict(row.get("notes")).get("streamDeliveryMeasurement")
        if measurement is not None:
            if measurement != rtf_semantics.PREVIEW_MEASUREMENT:
                raise PublicationError("unsupported stream delivery measurement")
            counters = _as_dict(row.get("counters"))
            if platform == "ios":
                actual = rtf_semantics.published_chunk_ms(row)
                if observed is not None and observed != actual:
                    raise PublicationError("iOS first chunk disagrees with the preview handoff")
                if (counters.get("chunkCount") or row.get("chunkTimeline")) and actual is None:
                    raise PublicationError("inconsistent preview chunk evidence")
                observed = actual
            elif observed is not None:
                event_count = counters.get("chunkEventCount")
                if (row.get("usedStreaming") is not True or type(event_count) is not int or event_count <= 0
                        or rtf_semantics.ttfc_observer_lag_ms(row, take) is None):
                    raise PublicationError("CLI first chunk lacks a matching stream event")
        if row.get("usedStreaming") is not False and observed is not None and observed >= 0:
            candidates["ttfcMS"] = observed
            if platform != "ios":
                candidates["ttfcObserverLagMS"] = rtf_semantics.ttfc_observer_lag_ms(row, take)
    return {
        key: number for key, value in candidates.items()
        if (number := finite_number(value)) is not None
    }


def thermal_state(row: dict[str, Any]) -> str:
    thermal = row.get("thermalState")
    if isinstance(thermal, dict):
        value = thermal.get("worst") or thermal.get("end") or thermal.get("start")
    else:
        value = thermal
    return str(value or "unknown").lower()


def hardware_context(rows: Iterable[dict[str, Any]]) -> dict[str, Any]:
    environments: list[dict[str, Any]] = []
    thermal_values: list[str] = []
    for row in rows:
        summary = _as_dict(row.get("summary"))
        environment = summary.get("runEnvironment")
        if isinstance(environment, dict):
            environments.append(environment)
            thermal_values.append(str(environment.get("thermalState", "unknown")).lower())
        thermal_values.append(thermal_state(row))
    result: dict[str, Any] = {}
    if environments:
        first = environments[0]
        if (value := finite_number(first.get("loadAverage1Minute"))) is not None:
            result["loadAverage1M"] = value
        free_values = [
            value for environment in environments
            if (value := finite_number(environment.get("freeStorageBytes"))) is not None
        ]
        uptime_values = [
            value for environment in environments
            if (value := finite_number(environment.get("uptimeSeconds"))) is not None
        ]
        if free_values:
            result["freeStorageBytes"] = int(min(free_values))
        if uptime_values:
            result["uptimeSeconds"] = min(uptime_values)
        low_power = [environment.get("lowPowerModeEnabled") for environment in environments]
        if all(isinstance(value, bool) for value in low_power):
            result["lowPowerMode"] = any(low_power)
    thermal_rank = {"nominal": 0, "fair": 1, "serious": 2, "critical": 3, "unknown": -1}
    known_thermal = [value for value in thermal_values if value in thermal_rank and value != "unknown"]
    if known_thermal:
        result["thermalState"] = max(known_thermal, key=lambda value: thermal_rank[value])
    return result


def uses_forced_memory_profile(rows: Iterable[dict[str, Any]]) -> bool:
    for row in rows:
        notes = _as_dict(row.get("notes"))
        if str(notes.get("deviceClassForced", "false")).lower() == "true":
            return True
        if notes.get("memoryProfile") or notes.get("simulatedProcessLimitMB"):
            return True
        # A Mac emulating the 8 GB floor (audit #11): policy and footprint only.
        if notes.get("simulatedPhysicalMemoryMB"):
            return True
    return False


def runtime_policy_provenance(rows: Iterable[dict[str, Any]]) -> dict[str, Any] | None:
    """Run-level memory-tier provenance from the rows' own stamps (audit #19).

    Every engine row stamps the device class it ran under and whether
    QWENVOICE_FORCE_MEMORY_CLASS forced it, so a record can prove its tier
    instead of implying it from the hardware profile. A row on a Mac emulating
    a smaller one (QWENVOICE_SIMULATED_PHYSICAL_MEMORY_GB, audit #11) stamps its
    tier as forced and names the emulated RAM, which the block carries as
    `simulatedPhysicalMemoryMB`. Rows that predate the stamp yield no block; a
    partly stamped, mixed-tier or mixed-emulation selection is refused.
    History is never keyed on this block.
    """
    classes: set[str] = set()
    emulated: set[str | None] = set()
    stamped = unstamped = 0
    forced_stamps: set[bool] = set()
    for row in rows:
        notes = _as_dict(row.get("notes"))
        device_class = notes.get("deviceClass")
        if isinstance(device_class, str) and device_class:
            stamped += 1
            classes.add(device_class)
            stamp = str(notes.get("deviceClassForced", "")).lower()
            if stamp not in ("true", "false"):
                raise PublicationError("selected engine row lacks a valid deviceClassForced stamp")
            forced_stamps.add(stamp == "true")
        else:
            unstamped += 1
        simulated = notes.get("simulatedPhysicalMemoryMB")
        emulated.add(str(simulated) if simulated not in (None, "") else None)
    if not stamped:
        return None
    if unstamped or len(classes) != 1:
        raise PublicationError("selected engine rows do not share one stamped device class")
    if len(forced_stamps) != 1:
        raise PublicationError("selected engine rows mix forced and native device classes")
    forced = forced_stamps.pop()
    if len(emulated) != 1:
        raise PublicationError("selected engine rows do not share one emulated physical memory")
    policy: dict[str, Any] = {"deviceClass": classes.pop(), "deviceClassForced": forced}
    simulated_mb = emulated.pop()
    if simulated_mb is not None:
        try:
            megabytes = int(simulated_mb)
        except ValueError:
            raise PublicationError("an emulated physical memory must be a whole number of MB") from None
        if megabytes <= 0 or not forced:
            raise PublicationError("an emulated physical memory must stamp its tier as forced")
        policy["simulatedPhysicalMemoryMB"] = megabytes
    return policy


# BKL-22: a run armed with a runtime diagnostics override that changes what it
# measures never publishes. An engine row names every QWENVOICE_*/QVOICE_* key
# its process saw under QWENVOICE_DEBUG (`runtimeDebugProvenance`), which on
# every lane includes harmless names: the lanes' own build paths and run IDs
# (unregistered, so no engine code reads them) and the bounded-observability
# keys. Only a key in a registry group that needs the master gate can change
# production behavior, and of those the lanes arm a few themselves, each
# stated by the record it publishes or driving the lane without changing what a
# take measures. Everything else (a sampler, model, decoder or reference
# override, an RF-14 A/B arm) is armed. The outer evidence manifest carries the
# armed keys and `benchmark_history.py record` refuses it, so the lane's own
# verdict and artifacts stand and the run stays local.
ARMED_RUNTIME_OVERRIDES_FIELD = "armedRuntimeOverrideKeys"
RUNTIME_DEBUG_KNOBS_PATH = ROOT / "config" / "runtime-debug-knobs.json"
LANE_OWNED_RUNTIME_OVERRIDES = frozenset({
    # Isolated app storage for a UI-test app.
    "QWENVOICE_APP_SUPPORT_DIR", "QVOICE_APP_SUPPORT_DIR",
    # The benchmarks' take flags and seed policy, which the record states
    # (cold-take flags, `run.seedPolicy` and the lineage key).
    "QWENVOICE_BENCH_FORCE_COLD", "QWENVOICE_BENCH_SEED_CELLS", "QWENVOICE_BENCH_SEED_POLICY",
    # The macOS UI benchmark keeps the app's own warm-up out of its takes.
    "QWENVOICE_SUPPRESS_WARMUP",
    # Every macOS UI lane disables background 3.0->3.1 model auto-update at launch (RF-59).
    "QWENVOICE_MODEL_UPDATE_AUTOSTART",
    # The CLI bench turns inline preview PCM off for every take.
    "QWENVOICE_STREAMING_PREVIEW_DATA",
    # The ui-perf lanes' frame probe and History seed.
    "QWENVOICE_UIPERF_FRAME_PROBE", "QWENVOICE_UIPERF_SEED_HISTORY",
})
# A forced or emulated memory tier: accepted only when the rows' own stamps show
# the forced tier (`uses_forced_memory_profile`), which makes the record
# exploratory; without that stamp the key is armed like any other.
MEMORY_TIER_SIMULATION_OVERRIDES = frozenset({
    "QWENVOICE_FORCE_MEMORY_CLASS", "QWENVOICE_SIMULATED_PHYSICAL_MEMORY_GB",
    "QVOICE_IOS_MEMORY_PROFILE", "QVOICE_IOS_SIMULATED_PROCESS_LIMIT_MB",
    "QVOICE_IOS_MEMORY_GUARD_FORCE_BAND", "QVOICE_IOS_MEMORY_GUARD_FORCE_CRITICAL_ONCE",
})


def gated_runtime_override_keys(path: Path = RUNTIME_DEBUG_KNOBS_PATH) -> frozenset[str]:
    """Every key of a `config/runtime-debug-knobs.json` group that needs the
    master gate: the overrides that can change production behavior."""
    try:
        registry = json.loads(path.read_text(encoding="utf-8"))
        groups = registry["groups"]
        return frozenset(
            str(key) for group in groups if group.get("gateRequired") is True for key in group["keys"]
        )
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        raise PublicationError(f"cannot read the runtime override registry {path}: {error}") from error


def active_runtime_override_keys(row: dict[str, Any]) -> set[str]:
    """The override keys one engine row names, wherever its schema nests them."""
    candidates = [row.get("runtimeDebugProvenance")]
    for container in (row.get("summary"), row):
        environment = container.get("runEnvironment") if isinstance(container, dict) else None
        if isinstance(environment, dict):
            candidates.append(environment.get("runtimeDebugProvenance"))
    keys: set[str] = set()
    for provenance in candidates:
        if isinstance(provenance, dict) and isinstance(provenance.get("activeOverrideKeys"), list):
            keys.update(str(key) for key in provenance["activeOverrideKeys"])
    return keys


def armed_runtime_overrides(rows: Iterable[dict[str, Any]]) -> list[str]:
    """The sorted override keys that keep these engine rows out of history."""
    rows = list(rows)
    gated = gated_runtime_override_keys()
    armed: set[str] = set()
    for row in rows:
        notes = _as_dict(row.get("notes"))
        for key in active_runtime_override_keys(row):
            if key not in gated or key in LANE_OWNED_RUNTIME_OVERRIDES:
                continue
            # Only this row can vouch for its own override. An unrelated
            # pressure profile cannot prove the engine used a forced tier.
            if key == "QWENVOICE_FORCE_MEMORY_CLASS":
                if notes.get("deviceClass") and str(notes.get("deviceClassForced")).lower() == "true":
                    continue
            elif key == "QWENVOICE_SIMULATED_PHYSICAL_MEMORY_GB":
                if notes.get("simulatedPhysicalMemoryMB") and str(notes.get("deviceClassForced")).lower() == "true":
                    continue
            elif key in MEMORY_TIER_SIMULATION_OVERRIDES and uses_forced_memory_profile([row]):
                continue
            armed.add(key)
    return sorted(armed)


# The stricter per-take host-load limit (maintainer decision 2026-09-25, BT-02,
# audit #28): a timing take whose own one-minute load average exceeded this many
# times the canonical profile's core count marks its record exploratory. The
# start-of-run refusal (require_quiet_host) and the gate's INCONCLUSIVE verdict
# stay at twice the core count.
EXPLORATORY_TAKE_LOAD_PER_CORE = 1.0


def takes_above_exploratory_load(takes: Iterable[dict[str, Any]], cpu_cores: int) -> list[tuple[int, float]]:
    """(takeIndex, load) of every take measured above the stricter per-take limit.

    Only takes that carry their own `metrics.loadAverage1M` are judged; evidence
    without per-take load keeps its classification."""
    limit = EXPLORATORY_TAKE_LOAD_PER_CORE * cpu_cores
    busy = []
    for take in takes:
        load = finite_number((take.get("metrics") or {}).get("loadAverage1M"))
        if load is not None and load > limit:
            busy.append((int(take.get("takeIndex", 0)), load))
    return busy


def engine_record_classification(
    kind: str, platform: str, takes: list[dict[str, Any]], rows: Iterable[dict[str, Any]],
) -> str | None:
    """The classification an engine record carries; None lets the registry
    derive it from the source state and matrix scope."""
    if kind == "instrument-profile":
        return "instrumented"
    if uses_forced_memory_profile(rows):
        return "exploratory"
    if kind == "engine-generation":
        cores = int(canonical_hardware_profile(platform)["cpuCores"])
        busy = takes_above_exploratory_load(takes, cores)
        if busy:
            listed = ", ".join(f"take {index} at {load:.2f}" for index, load in busy)
            print(
                f"note: {listed} exceeded the per-take load limit of "
                f"{EXPLORATORY_TAKE_LOAD_PER_CORE:g}x{cores} cores; the record is exploratory",
                file=sys.stderr,
            )
            return "exploratory"
    return None


def prompt_corpus_digest(rows: Iterable[dict[str, Any]]) -> str:
    ordered: list[str] = []
    for row in rows:
        notes = _as_dict(row.get("notes"))
        digest = notes.get("promptDigest")
        if (
            not isinstance(digest, str)
            or len(digest) != 64
            or any(character not in "0123456789abcdef" for character in digest)
        ):
            raise PublicationError(
                f"generation {row.get('generationID')} lacks a privacy-safe prompt digest"
            )
        ordered.append(digest)
    if not ordered:
        raise PublicationError("benchmark has no prompt corpus identity")
    return digest_bytes(canonical_bytes(ordered))


def exact_models(platform: str, takes: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return _load_history_module().default_models({
        "run": {"platform": platform},
        "takes": takes,
    })


def runtime_identity(row: dict[str, Any], *, mode: str, model_id: str) -> dict[str, str]:
    """Return the complete typed model/runtime identity for one engine row.

    Schema-v7 evidence must never fall back to the historical free-form maps.
    Older rows remain decodable for local analysis, but only the typed payload is
    authoritative for a new v1 history record.
    """
    schema = int(row.get("schemaVersion", 0))
    identity = row.get("modelRuntimeIdentity")
    if schema >= 7:
        if not isinstance(identity, dict):
            raise PublicationError("schema-v7 engine telemetry lacks modelRuntimeIdentity")
        resolved = identity.get("resolvedModelID")
        required = {
            "modelRepository": identity.get("modelRepository"),
            "modelRevision": identity.get("huggingFaceRevision"),
            "modelArtifactVersion": identity.get("artifactVersion"),
            "modelQuantization": identity.get("quantization"),
            "modelIntegrityDigest": identity.get("integrityManifestDigest"),
            "runtimeProfileSignature": identity.get("runtimeProfileSignature"),
        }
        if resolved != model_id:
            raise PublicationError(
                f"typed resolved model {resolved!r} does not match telemetry model {model_id!r}"
            )
        for field, value in required.items():
            if not isinstance(value, str) or not value:
                raise PublicationError(f"schema-v7 engine telemetry lacks {field}")
        if required["modelQuantization"] not in {"4-bit", "8-bit", "hybrid", "unquantized"}:
            raise PublicationError("schema-v7 engine telemetry has invalid modelQuantization")
        for field in ("modelRevision", "modelIntegrityDigest"):
            value = required[field]
            expected_length = 40 if field == "modelRevision" else 64
            if (
                not isinstance(value, str)
                or len(value) != expected_length
                or any(character not in "0123456789abcdef" for character in value)
            ):
                raise PublicationError(f"schema-v7 engine telemetry has invalid {field}")
        fixture_digest = identity.get("fixtureDigest")
    else:
        notes = _as_dict(row.get("notes"))
        required = {
            "modelRepository": str(notes.get("modelRepository", "not-applicable")),
            "modelRevision": str(notes.get("huggingFaceRevision", "not-applicable")),
            "modelArtifactVersion": str(notes.get("artifactVersion", "not-applicable")),
            "modelQuantization": str(notes.get("quantization", "not-applicable")),
            "modelIntegrityDigest": str(notes.get("integrityManifestDigest", "not-applicable")),
            "runtimeProfileSignature": str(notes.get("qwen3RuntimeProfileSignature") or model_id),
        }
        fixture_digest = notes.get("fixtureDigest")
    if fixture_digest is not None:
        if (
            not isinstance(fixture_digest, str)
            or len(fixture_digest) != 64
            or any(character not in "0123456789abcdef" for character in fixture_digest)
        ):
            raise PublicationError(f"invalid typed fixture digest for {mode}")
    if mode in {"design", "clone"} and fixture_digest is None:
        raise PublicationError(f"schema-v7 {mode} telemetry lacks fixtureDigest")
    required["fixtureDigest"] = str(fixture_digest or "not-applicable")
    return {field: str(value) for field, value in required.items()}


def require_fixture_cross_check(
    takes: list[dict[str, Any]],
    expected: dict[str, str],
    *,
    source: str,
) -> None:
    for mode in {str(take.get("mode")) for take in takes} & {"design", "clone"}:
        observed = {take.get("fixtureDigest") for take in takes if take.get("mode") == mode}
        if len(observed) != 1 or None in observed:
            raise PublicationError(f"{mode} takes do not share one typed fixture digest")
        expected_digest = expected.get(mode)
        if expected_digest != next(iter(observed)):
            raise PublicationError(f"{source} {mode} fixture digest does not match engine telemetry")


def wave_output(path: Path, row: dict[str, Any]) -> dict[str, Any]:
    if not path.is_file():
        raise PublicationError(f"benchmark output is missing: {path}")
    try:
        with wave.open(str(path), "rb") as stream:
            frames = stream.getnframes()
            sample_rate = stream.getframerate()
            channels = stream.getnchannels()
    except (OSError, wave.Error) as error:
        raise PublicationError(f"benchmark output is not a readable WAV: {path}: {error}") from error
    if frames <= 0 or sample_rate <= 0 or channels <= 0:
        raise PublicationError(f"benchmark output has an invalid WAV header: {path}")
    duration = frames / sample_rate
    return {
        "readableWAV": True,
        "atomicPublish": True,
        "durationSeconds": duration,
        "sampleRate": sample_rate,
        "channels": channels,
        "frames": frames,
        "fileDigest": digest_file(path),
    }


def telemetry_output(row: dict[str, Any]) -> dict[str, Any]:
    output = row["outputMetrics"]
    duration = finite_number(output.get("durationSeconds"))
    result: dict[str, Any] = {"readableWAV": True, "atomicPublish": True}
    if duration is not None:
        result["durationSeconds"] = duration
    return result


# Delivery gate metric -> tracked take metric: the paired features the preset
# expectations bind (audit #39 adds the last four).
DELIVERY_FEATURE_METRICS = (
    ("pitch_shift_semitones", "deliveryPitchShiftSemitones"),
    ("arousal_score", "deliveryArousalScore"),
    ("voice_tension_score", "deliveryVoiceTensionScore"),
    ("voice_breathiness_score", "deliveryVoiceBreathinessScore"),
    ("voiced_fraction_delta", "deliveryVoicedFractionDelta"),
    ("turning_points_delta_per_sec", "deliveryTurningPointsDeltaPerSecond"),
)


def fold_delivery_prosody(
    result_takes: list[dict[str, Any]],
    takes: list[dict[str, Any]],
    prosody_rows: list[dict[str, Any]],
    *,
    run_id: str,
) -> None:
    """Fold the delivery sidecar's per-take metrics and prosody gate verdict
    into the tracked takes. Stage 3: the gate verdict computed by the same
    analysis pass must reach PASS-only history — advisory flags become
    machine warnings; an absent or incomplete verdict cannot publish.

    Each take joins its sidecar row by generation ID and the row must name this
    run (audit #104): a (mode, model, delivery) join accepted a stale sidecar
    from an earlier run with the same cells."""
    for result_take, tracked_take in zip(result_takes, takes):
        delivery = result_take.get("delivery")
        if not delivery:
            continue
        generation_id = result_take.get("generationID")
        matches = [
            row for row in prosody_rows
            if isinstance(generation_id, str) and generation_id
            and row.get("generationID") == generation_id
        ]
        if len(matches) != 1:
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} has {len(matches)} prosody rows"
            )
        if matches[0].get("runID") != run_id:
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} prosody row belongs to another run"
            )
        if (
            matches[0].get("mode") != result_take.get("mode")
            or matches[0].get("model") != result_take.get("modelID")
            or matches[0].get("delivery") != delivery
        ):
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} prosody row names another cell"
            )
        metrics = matches[0].get("deliveryMetrics")
        if not isinstance(metrics, dict) or "error" in metrics:
            raise PublicationError("delivery prosody analysis is incomplete")
        mapping = {
            "f0_mean_hz": "f0MeanHz",
            "f0_std_hz": "f0StdHz",
            "f0_turning_points_per_sec": "f0TurningPointsPerSecond",
            "rate_syllable_rate_hz": "syllableRateHz",
            "rate_local_rate_cv": "localRateCV",
            "pauses_max_pause_seconds": "maximumPauseSeconds",
            "pauses_pause_speech_ratio": "pauseSpeechRatio",
            "energy_envelope_roughness": "energyEnvelopeRoughness",
        }
        for source, target in mapping.items():
            if (value := finite_number(metrics.get(source))) is not None:
                tracked_take["metrics"][target] = value
        # Paired neutral-vs-instructed deltas: the calibration signal for the
        # per-preset delivery expectations. Banked so committed records grow
        # fittable distributions instead of prose summaries.
        paired_mapping = {
            "dF0Std": "deliveryDF0StdHz",
            "dRateCV": "deliveryDRateCV",
            "dPauseRatio": "deliveryDPauseRatio",
            "dRoughness": "deliveryDRoughness",
            # Legacy key, never reinterpreted: the instructed take's absolute
            # expressiveness, despite its name (audit #9).
            "prosodyEffect": "deliveryProsodyEffect",
            # The paired effect over the deltas above (records since 2026-09-25).
            "pairedProsodyEffect": "deliveryPairedProsodyEffect",
        }
        for source, target in paired_mapping.items():
            if (value := finite_number(matches[0].get(source))) is not None:
                tracked_take["metrics"][target] = value
        gate = matches[0].get("qualityGate")
        if not isinstance(gate, dict) or gate.get("passed") not in (True, False) \
                or not isinstance(gate.get("flags"), list):
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} lacks a prosody gate verdict"
            )
        gate_flags = [str(flag) for flag in gate["flags"]]
        if {"metrics_incomplete", "analysis_failed"} & set(gate_flags):
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} prosody gate analysis is incomplete"
            )
        if gate_flags:
            tracked_take["warnings"] = sorted(
                set(tracked_take.get("warnings", []))
                | {f"prosody_gate:{flag}" for flag in gate_flags}
            )
            tracked_take["status"] = "passedWithWarnings"
        delivery_gate = matches[0].get("deliveryGate")
        if not isinstance(delivery_gate, dict) \
                or delivery_gate.get("passed") not in (True, False) \
                or not isinstance(delivery_gate.get("flags"), list):
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} lacks a delivery adherence verdict"
            )
        delivery_flags = [str(flag) for flag in delivery_gate["flags"]]
        failure_flags = {
            "analysis_failed", "metrics_incomplete", "expectation_missing", "cohort_too_small",
        }
        if failure_flags & set(delivery_flags):
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} delivery gate analysis is incomplete"
            )
        gate_metrics = delivery_gate.get("metrics")
        if isinstance(gate_metrics, dict):
            # Every expectation-bound paired feature, so a campaign re-judges
            # its cells from records alone (audit #39); the delivery kind's
            # measurement version moved with the added four.
            for source, target in DELIVERY_FEATURE_METRICS:
                if (value := finite_number(gate_metrics.get(source))) is not None:
                    tracked_take["metrics"][target] = value
        # Per-take adherence flags are diagnostics since gate v3 (audit #39):
        # one noisy pair per take flagged most takes, so the flags are counted,
        # never warned. The cell's verdict is the adherence warning.
        tracked_take["metrics"]["deliveryTakeFlagCount"] = float(len(delivery_flags))
        cell_gate = matches[0].get("deliveryCellGate")
        if (
            not isinstance(cell_gate, dict)
            or cell_gate.get("algorithm") != CELL_ADHERENCE_ALGORITHM
            or cell_gate.get("status") not in {"pass", "warn", "insufficient"}
            or not isinstance(cell_gate.get("flags"), list)
        ):
            raise PublicationError(
                f"delivery take {tracked_take['generationID']} lacks a cell adherence verdict"
            )
        if cell_gate["status"] == "warn":
            tracked_take["warnings"] = sorted(
                set(tracked_take.get("warnings", []))
                | {f"delivery_cell:{flag}" for flag in cell_gate["flags"]}
            )
            tracked_take["status"] = "passedWithWarnings"


def history_record_schema_version(takes: list[dict[str, Any]]) -> int:
    try:
        return shared_record_schema_version(takes)
    except AudioQCError as error:
        raise PublicationError(str(error)) from error


def engine_take(
    index: int,
    take: dict[str, Any],
    row: dict[str, Any],
    output_dir: Path | None,
    *,
    run_id: str,
    platform: str | None = None,
) -> dict[str, Any]:
    successful_row(row)
    generation_id = str(take.get("generationID", ""))
    notes = _as_dict(row.get("notes"))
    if notes.get("benchRunID") != run_id:
        raise PublicationError(f"generation {generation_id} has the wrong or missing benchRunID")
    if notes.get("benchTakeIndex") is None or str(notes.get("benchTakeIndex")) != str(index):
        raise PublicationError(f"generation {generation_id} has the wrong benchTakeIndex")
    if not isinstance(notes.get("benchCell"), str) or notes.get("benchCell") != take.get("cell"):
        raise PublicationError(f"generation {generation_id} has the wrong ordered cell")
    if row.get("mode") != take.get("mode") or row.get("modelID") != take.get("modelID"):
        raise PublicationError(f"generation {generation_id} telemetry identity does not match bench results")
    # Planned labels cannot turn a model-loading take into a warm measurement.
    # Older telemetry may omit the receipt, but every available observed layer
    # must agree before a new record can enter the PASS-only registry.
    warm_state = row.get("warmState")
    if warm_state not in ("cold", "warm") or take.get("warmState") != warm_state:
        raise PublicationError(f"generation {generation_id} observed warm state does not match bench results")
    for layer in ("backendMetrics", "requestReceipt"):
        evidence = row.get(layer)
        if isinstance(evidence, dict) and "warmState" in evidence and evidence["warmState"] != warm_state:
            raise PublicationError(f"generation {generation_id} {layer} warm state contradicts engine telemetry")
    mode = str(take.get("mode"))
    model_id = str(take.get("modelID"))
    identity = runtime_identity(row, mode=mode, model_id=model_id)
    qc = qc_record(row)
    output = (
        wave_output(output_dir / str(take.get("outputFileName", "")), row)
        if output_dir is not None else telemetry_output(row)
    )
    duration = finite_number(take.get("wallSeconds"))
    result: dict[str, Any] = {
        "takeIndex": index,
        "generationID": generation_id,
        "cell": str(take.get("cell")),
        "mode": mode,
        "modelID": model_id,
        "variant": str(take.get("variant", "speed")),
        "warmState": warm_state,
        "length": str(take.get("length", "not-applicable")),
        "finishReason": "completed",
        "status": "passedWithWarnings" if qc["verdict"] == "warn" else "passed",
        "layerCompleteness": "complete",
        "layers": ["engine"],
        "metrics": row_metrics(row, take, platform=platform),
        "output": output,
        "audioQC": qc,
        "thermalState": thermal_state(row),
        "warnings": list(qc["warningCodes"]),
        **identity,
        **quality_identity_fields(row),
    }
    if result["metrics"].get("rtf") is None:
        raise PublicationError(
            f"generation {generation_id} has no measurable request wall time "
            "(engine row lacks realTimeFactor and a terminal stage mark)"
        )
    # Each take's own host sample (its run environment at generation start),
    # so a comparison judges the busiest measured take rather than only the
    # first take's load (audit #54).
    summary = _as_dict(row.get("summary"))
    environment = summary.get("runEnvironment")
    if isinstance(environment, dict):
        if (load := finite_number(environment.get("loadAverage1Minute"))) is not None:
            result["metrics"]["loadAverage1M"] = load
        if isinstance(environment.get("lowPowerModeEnabled"), bool):
            result["metrics"]["lowPowerMode"] = 1.0 if environment["lowPowerModeEnabled"] else 0.0
    if duration is not None:
        result["durationSeconds"] = duration
    return result


def apply_memory_qualification(
    takes: list[dict[str, Any]],
    qualified: Iterable[Any],
) -> None:
    by_id = {item.generation_id: item for item in qualified}
    if set(by_id) != {take.get("generationID") for take in takes}:
        raise PublicationError("memory-sidecar selection does not match the ordered benchmark takes")
    for take in takes:
        memory = by_id[str(take["generationID"])]
        take["metrics"].update(memory.metrics)
        take["sampleSidecarDigest"] = memory.sidecar_digest
        take["memoryStatus"] = memory.status
        take["warnings"] = sorted(set(take.get("warnings", [])).union(memory.warnings))
        take["status"] = "passedWithWarnings" if take["warnings"] else "passed"


def label_instrumented_takes(takes: list[dict[str, Any]], trace: dict[str, Any] | None) -> None:
    """Name what perturbed a profile's takes on each take (audit #50, #69).

    A profile keeps its memory qualification, but its sampler and timing
    metrics were measured under Instruments: `trace.instrumented:<kind>` says
    which capture (cpu: the CPU sampler; memory: the CPU sampler, Allocations
    and VM Tracker; witness: os_signpost alone) wherever the take's metrics
    travel. The sampler is the one `trace.template` names: Time Profiler on
    the Mac since 2026-09-26, CPU Profiler before it and on the iPhone."""
    if trace is None:
        return
    settings = trace.get("captureSettings")
    kind = settings.get("profileKind") if isinstance(settings, dict) else None
    if not isinstance(kind, str) or not kind:
        raise PublicationError("profile trace evidence does not name its profile kind")
    summary = _as_dict(trace.get("summary"))
    plausibility = summary.get("cpuPlausibility")
    implausible = set(
        trace_cpu.implausible_take_indices(plausibility) if isinstance(plausibility, dict) else []
    )
    for take in takes:
        labels = {f"trace.instrumented:{kind}"}
        # The CPU Profiler's cycles disagree with the take's rusage CPU time
        # (audit #97): a warning, never a failure. A Time Profiler capture
        # records no cycles, so it publishes no plausibility block.
        if take.get("takeIndex") in implausible:
            labels.add("trace.cpu-cycles-implausible")
        take["warnings"] = sorted(set(take.get("warnings", [])) | labels)
        take["status"] = "passedWithWarnings"


def compact_memory_evidence(memory_run: dict[str, Any]) -> dict[str, Any]:
    return {
        key: memory_run[key]
        for key in (
            "memoryContractVersion", "memoryQualified", "sampleSidecarCount",
            "sampleSidecarsDigest",
        )
    }


def memory_retention_evidence(
    results: dict[str, Any],
    takes: list[dict[str, Any]],
    platform: str,
) -> tuple[dict[str, Any], str]:
    if not MEMORY_POLICY_PATH.is_file():
        raise PublicationError(
            "memory qualification policy is missing: config/memory-qualification-policy.json"
        )
    policy = load_json(MEMORY_POLICY_PATH)
    if not isinstance(policy, dict):
        raise PublicationError("memory qualification policy must be an object")
    # retained-memory-v2 is declared beside v1 and reported on the same run;
    # the unobserved-gap bound governs every memory-qualified take and is read
    # by benchmark_memory.py.
    retained_v2_policy = policy.get(RETAINED_MEMORY_V2_KEY)
    policy = {
        key: value for key, value in policy.items()
        if key not in {RETAINED_MEMORY_V2_KEY, UNOBSERVED_GAP_POLICY_KEY}
    }
    required_policy = {
        "schemaVersion": 1,
        "policyID": "retained-memory-v1",
        "metric": "withinModeRetainedPhysicalFootprintGrowth",
        "modes": ["custom", "design", "clone"],
        "variant": "speed",
        "length": "medium",
        "repetitionsPerMode": 3,
        "seed": 19790615,
        "retentionThresholdFractionOfPhysicalMemory": 0.05,
        "expectedTakeCounts": {"macos": 11, "ios": 9},
    }
    if policy != required_policy:
        raise PublicationError("memory qualification policy differs from the retained-memory-v1 contract")
    declaration = results.get("memoryQualification")
    if not isinstance(declaration, dict) or declaration.get("policyID") != policy["policyID"]:
        raise PublicationError(
            "bench-results.json is missing memoryQualification.policyID=retained-memory-v1; "
            "run the benchmark with the memory-qualification option"
        )
    if results.get("seed") != policy["seed"]:
        raise PublicationError("memory qualification seed does not match the canonical policy")
    if len(takes) != policy["expectedTakeCounts"][platform]:
        raise PublicationError("memory qualification take count does not match the platform policy")
    expected_modes: list[str] = []
    expected_states: list[str] = []
    for mode in policy["modes"]:
        if platform == "macos" and mode != "clone":
            expected_modes.append(mode)
            expected_states.append("cold#0")
        expected_modes.extend([mode] * policy["repetitionsPerMode"])
        expected_states.extend(
            f"retained#{index}" for index in range(policy["repetitionsPerMode"])
        )
    observed_modes = [str(take.get("mode")) for take in takes]
    observed_states = [str(take.get("cell")).rsplit("/", 1)[-1] for take in takes]
    if observed_modes != expected_modes or observed_states != expected_states:
        raise PublicationError("memory qualification ordered matrix differs from canonical policy")
    for take in takes:
        if take.get("mode") not in policy["modes"]:
            raise PublicationError("memory qualification contains an unexpected mode")
        if take.get("variant") != policy["variant"] or take.get("length") != policy["length"]:
            raise PublicationError("memory qualification variant/length differs from policy")

    growth_by_mode: dict[str, float] = {}
    for mode in policy["modes"]:
        retained_takes = [
            take for take in takes
            if take.get("mode") == mode and "/retained#" in str(take.get("cell"))
        ]
        if len(retained_takes) != policy["repetitionsPerMode"]:
            raise PublicationError(
                f"memory qualification mode {mode} does not contain exactly three retained takes"
            )
        raw_retained_ends = [
            finite_number(take["metrics"].get("physicalFootprintEndMB"))
            for take in retained_takes
        ]
        if any(value is None for value in raw_retained_ends):
            raise PublicationError(f"memory qualification mode {mode} lacks post-trim footprint evidence")
        retained_ends = [value for value in raw_retained_ends if value is not None]
        baseline = float(retained_ends[0])
        growth_by_mode[mode] = max(
            0.0,
            max(float(value) for value in retained_ends[1:]) - baseline,
        )
    maximum_growth_mb = max(growth_by_mode.values(), default=0.0)
    memory_mb = float(canonical_hardware_profile(platform)["memoryBytes"]) / 1_048_576.0
    growth_fraction = maximum_growth_mb / memory_mb
    threshold = float(policy["retentionThresholdFractionOfPhysicalMemory"])
    if growth_fraction > threshold:
        raise PublicationError(
            f"retained-memory growth {growth_fraction:.3%} exceeds policy threshold {threshold:.3%}"
        )
    evidence: dict[str, Any] = {
        "memoryPolicyID": policy["policyID"],
        "retentionMetric": policy["metric"],
        "retentionThresholdFraction": threshold,
        "maximumRetainedGrowthMB": maximum_growth_mb,
        "maximumRetainedGrowthFraction": growth_fraction,
        "retentionPassed": True,
    }
    if retained_v2_policy is not None:
        evidence[RETAINED_MEMORY_V2_KEY] = retained_memory_v2_evidence(
            retained_v2_policy, policy, takes, platform
        )
    return evidence, digest_file(MEMORY_POLICY_PATH)


RETAINED_MEMORY_V2_KEY = "retainedMemoryV2"
RETAINED_MEMORY_V2_ID = "retained-memory-v2"
RETAINED_MEMORY_V2_METRIC = "withinModeRetainedMLXActiveGrowth"


def retained_memory_v2_limits(
    declaration: Any, modes: list[str], platform: str
) -> dict[str, float] | None:
    """The per-mode MLX growth bounds for a platform; None while uncalibrated."""
    if not isinstance(declaration, dict) or declaration.get("policyID") != RETAINED_MEMORY_V2_ID:
        raise PublicationError("memory qualification policy has no valid retained-memory-v2 block")
    if (
        declaration.get("metric") != RETAINED_MEMORY_V2_METRIC
        or declaration.get("endOfTakeStages") != list(MLX_END_OF_TAKE_STAGES)
    ):
        raise PublicationError("retained-memory-v2 metric or end-of-take stages drifted")
    calibration = declaration.get("calibration")
    entry = calibration.get(platform) if isinstance(calibration, dict) else None
    if not isinstance(entry, dict) or not isinstance(entry.get("growthLimitMBByMode"), dict):
        raise PublicationError(f"retained-memory-v2 has no {platform} calibration entry")
    limits = entry["growthLimitMBByMode"]
    if set(limits) != set(modes):
        raise PublicationError("retained-memory-v2 limits do not name exactly the policy modes")
    status = entry.get("status")
    if status == "uncalibrated":
        if any(value is not None for value in limits.values()) or entry.get("calibrationRunID") is not None:
            raise PublicationError("an uncalibrated retained-memory-v2 entry declares a bound")
        return None
    if status != "calibrated" or not isinstance(entry.get("calibrationRunID"), str):
        raise PublicationError("retained-memory-v2 calibration status is invalid")
    bounds = {mode: finite_number(limits[mode]) for mode in modes}
    if any(value is None or value <= 0 for value in bounds.values()):
        raise PublicationError("a calibrated retained-memory-v2 entry needs a positive bound per mode")
    return {mode: float(value) for mode, value in bounds.items() if value is not None}


def retained_memory_v2_evidence(
    declaration: Any,
    policy: dict[str, Any],
    takes: list[dict[str, Any]],
    platform: str,
) -> dict[str, Any]:
    """Within-mode MLX active growth after each retained take (audit #25/#26).

    retained-memory-v1 compares the physical footprint at the end of each
    retained take against 5% of the canonical host's RAM: leaks under about
    410 MB per take pass on the canonical 16 GB M6 (307 MB on the 12 GB
    iPhone), and on a tier without the post-generation clear the value also
    holds the MLX cache. v2 reads the MLX active memory at the end of each take
    (after the clear when the tier runs one), which excludes the cache, and
    gates each mode's growth only against a bound calibrated from a consented
    run; until then it is reported as uncalibrated and gates nothing.
    """
    modes = list(policy["modes"])
    limits = retained_memory_v2_limits(declaration, modes, platform)
    growth_by_mode: dict[str, float] = {}
    for mode in modes:
        raw_ends = [
            finite_number((take.get("metrics") or {}).get("mlxEndActiveMB"))
            for take in takes
            if take.get("mode") == mode and "/retained#" in str(take.get("cell"))
        ]
        if len(raw_ends) != policy["repetitionsPerMode"] or any(value is None for value in raw_ends):
            raise PublicationError(
                f"memory qualification mode {mode} lacks end-of-take MLX evidence for retained-memory-v2"
            )
        ends = [value for value in raw_ends if value is not None]
        growth_by_mode[mode] = max(0.0, max(float(value) for value in ends[1:]) - float(ends[0]))
    evidence: dict[str, Any] = {
        "policyID": RETAINED_MEMORY_V2_ID,
        "metric": RETAINED_MEMORY_V2_METRIC,
        "calibration": "uncalibrated" if limits is None else "calibrated",
        "growthByModeMB": growth_by_mode,
        "maximumRetainedGrowthMB": max(growth_by_mode.values()),
    }
    if limits is not None:
        exceeded = sorted(mode for mode in modes if growth_by_mode[mode] > limits[mode])
        if exceeded:
            raise PublicationError(
                "retained-memory-v2 MLX growth exceeds its calibrated bound in: " + ", ".join(exceeded)
            )
        evidence["growthLimitMBByMode"] = limits
        evidence["passed"] = True
    return evidence


def minimal_take(index: int, cell: str, row: dict[str, Any]) -> dict[str, Any]:
    successful_row(row)
    notes = _as_dict(row.get("notes"))
    qc = qc_record(row)
    model_id = str(row.get("modelID", "not-applicable"))
    mode = str(row.get("mode", "not-applicable"))
    identity = runtime_identity(row, mode=mode, model_id=model_id)
    variant = "quality" if model_id.endswith("quality") else "speed"
    result = {
        "takeIndex": index,
        "generationID": str(row.get("generationID")),
        "cell": cell,
        "mode": mode,
        "modelID": model_id,
        "variant": variant,
        "warmState": str(row.get("warmState", notes.get("benchWarmState", "unknown"))),
        "length": "not-applicable",
        "finishReason": "completed",
        "status": "passedWithWarnings" if qc["verdict"] == "warn" else "passed",
        "layerCompleteness": "complete",
        "layers": ["engine"],
        "metrics": row_metrics(row),
        "output": telemetry_output(row),
        "audioQC": qc,
        "thermalState": thermal_state(row),
        "warnings": list(qc["warningCodes"]),
        **identity,
        **quality_identity_fields(row),
    }
    return result


def record_shell(
    *,
    kind: str,
    platform: str,
    run_id: str,
    label: str,
    started_at: str,
    finished_at: str,
    matrix_scope: str,
    artifact_dir: Path,
    snapshot: Path,
    takes: list[dict[str, Any]],
    raw_digest: str,
    telemetry_schema: int | str,
    qc_algorithm: int | str,
    inputs: dict[str, Any] | None = None,
    trace: dict[str, Any] | None = None,
    executable_paths: dict[str, str] | None = None,
    optimization: str = "-Onone",
    classification: str | None = None,
    hardware: dict[str, Any] | None = None,
    hardware_evidence: Iterable[dict[str, Any]] | None = None,
    models: list[dict[str, Any]] | None = None,
    crash_delta: dict[str, Any] | None = None,
    memory_evidence: dict[str, Any] | None = None,
    ttfc_definition: str | None = None,
    runtime_policy: dict[str, Any] | None = None,
    toolchain_identity: dict[str, Any] | None = None,
    engine_rows: Iterable[dict[str, Any]] | None = None,
    local_probe: str | None = None,
) -> dict[str, Any]:
    effective_label = label or run_id
    if ttfc_definition is not None and ttfc_definition not in rtf_semantics.TTFC_DEFINITIONS:
        raise PublicationError(f"unknown first-chunk definition {ttfc_definition!r}")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}", effective_label):
        raise PublicationError(
            "benchmark label must be an opaque 1-96 character identifier"
        )
    source = source_from_snapshot(snapshot)
    runtime_hardware = dict(hardware or {})
    supplied_profile = runtime_hardware.pop("profileID", None)
    if local_probe is not None:
        proof = list(hardware_evidence or [])
        if (platform != "ios" or kind != "engine-generation" or len(proof) != 1
                or classification != "exploratory" or supplied_profile is not None or optimization != "-O"):
            raise PublicationError("hardware probes require optimized, exploratory iOS engine evidence")
        verified_hardware = verify_probe_hardware(local_probe, proof[0])
        if any(key in runtime_hardware for key in verified_hardware):
            raise PublicationError("runtime context shadows the verified hardware")
    else:
        verified_hardware = verify_canonical_hardware(platform, ios_evidence=hardware_evidence)
    if supplied_profile is not None and supplied_profile != verified_hardware.get("profileID"):
        raise PublicationError("supplied hardware profile conflicts with live hardware evidence")
    warnings = sorted({warning for take in takes for warning in take.get("warnings", [])})
    status = "passedWithWarnings" if warnings else "passed"
    if crash_delta is None or crash_delta.get("passed") is not True:
        raise PublicationError("an observed crash-delta verdict is required before publication")
    evidence: dict[str, Any] = {
        "validatorSchemaVersion": 1,
        "telemetrySchemaVersion": telemetry_schema,
        "qcAlgorithmVersion": qc_algorithm,
        "validatorPassed": True,
        "crashDeltaPassed": True,
        "crashCount": int(crash_delta.get("count", 0)),
        "expectedTakeCount": len(takes),
        "actualTakeCount": len(takes),
        "resultBundleDigest": "not-applicable",
        "rawTelemetryDigest": raw_digest,
        "screenshotDigests": [],
    }
    if trace is not None:
        evidence["trace"] = trace
    if memory_evidence is not None:
        evidence.update(memory_evidence)
    history_record: dict[str, Any] = {
        # v3 when every take carries the phase-13 quality-registry identity;
        # v2 for pre-registry evidence. The outer evidence manifest below
        # keeps its own independent schema version.
        "schemaVersion": history_record_schema_version(takes),
        "run": {
            "id": run_id,
            "kind": kind,
            "platform": platform,
            "label": effective_label,
            "startedAt": started_at,
            "finishedAt": finished_at,
            "status": status,
            "matrixScope": matrix_scope,
            "warnings": warnings,
            "rtfDefinition": rtf_semantics.STANDARD_RTF_DEFINITION,
            **({"ttfcDefinition": ttfc_definition} if ttfc_definition else {}),
            **({"classification": classification} if classification else {}),
            **({"runtimePolicy": runtime_policy} if runtime_policy is not None else {}),
        },
        "toolchain": {"optimization": optimization, **(toolchain_identity or {})},
        "hardware": {
            **verified_hardware,
            **runtime_hardware,
        },
        "source": source,
        "inputs": inputs or {},
        "evidence": evidence,
        "takes": takes,
    }
    if models is not None:
        history_record["models"] = models
    outer: dict[str, Any] = {
        "schemaVersion": 2,
        "benchmarkKind": kind,
        "platform": platform,
        "runID": run_id,
        "status": status,
        "matrixScope": matrix_scope,
        "expectedTakeCount": len(takes),
        "actualTakeCount": len(takes),
        "telemetrySchemaVersion": telemetry_schema,
        "qcAlgorithmVersion": qc_algorithm,
        "crashDeltaPassed": True,
        "crashCount": int(crash_delta.get("count", 0)),
        "rawTelemetryDigest": raw_digest,
        "historyRecord": history_record,
    }
    outer["optimization"] = optimization
    if local_probe is not None:
        outer["localHardwareProbe"] = local_probe
    if executable_paths is not None:
        outer["executableRelativePaths"] = executable_paths
    # BKL-22: only an armed run's manifest names its keys, so an unarmed run
    # writes the manifest it always wrote.
    if engine_rows is not None and (armed := armed_runtime_overrides(engine_rows)):
        outer[ARMED_RUNTIME_OVERRIDES_FIELD] = armed
    return outer


def write_and_record(
    artifact_dir: Path,
    manifest: dict[str, Any],
    *,
    defer_record: bool = False,
) -> Path:
    if "localHardwareProbe" in manifest and not defer_record:
        raise PublicationError("a local hardware probe cannot publish history")
    manifest_path = artifact_dir / "benchmark-evidence.json"
    atomic_json(manifest_path, manifest)
    if defer_record:
        return manifest_path
    completed = subprocess.run(
        [sys.executable, str(HISTORY_SCRIPT), "record", "--artifact-dir", str(artifact_dir)],
        cwd=ROOT, text=True, capture_output=True, check=False,
    )
    if completed.returncode:
        detail = completed.stderr.strip() or completed.stdout.strip() or "unknown registry failure"
        repair = shlex.join([
            sys.executable,
            "scripts/benchmark_history.py",
            "record",
            "--artifact-dir",
            str(artifact_dir),
        ])
        raise PublicationError(f"history publication failed: {detail}\nrepair: {repair}")
    if completed.stderr.strip():
        # Registry advisories (for example a sampled peak below the exact MLX
        # peak) never fail publication but must stay visible to the operator.
        print(completed.stderr.strip(), file=sys.stderr)
    return manifest_path


def bench_matrix_cells(modes: list[str], variants: list[str], lengths: list[str], warm: int) -> list[str]:
    """The ordered cells a plain `vocello bench` matrix runs (BenchCommand.swift).

    Per mode and variant: one cold take on the medium length (the first length
    when medium is absent) for every mode but Clone, then `warm` takes per
    length. Delivery cells are not part of a plain matrix."""
    cold_length = "medium" if "medium" in lengths else (lengths[0] if lengths else None)
    cells: list[str] = []
    for mode in modes:
        for variant in variants:
            if mode != "clone" and cold_length is not None:
                cells.append(f"{mode}/{variant}/{cold_length}/cold#0")
            for length in lengths:
                cells.extend(f"{mode}/{variant}/{length}/warm#{repetition}" for repetition in range(warm))
    return cells


def engine_matrix_hash(
    cells: list[Any], telemetry_mode: Any, streaming: Any, seed: Any,
    *, profile_kind: str | None = None,
) -> str:
    """`inputs.matrixHash` of an engine run: its ordered cells, telemetry mode,
    streaming and sampling seed. The seed is part of the matrix, so seeding the
    gate bench is a new baseline identity. A macOS Instruments profile adds its
    profile kind (audit #50): the instruments a trace records are what perturb
    its takes, so a witness, CPU or memory profile never shares a lineage with
    another kind even over the same cells and seed."""
    identity: dict[str, Any] = {
        "cells": list(cells),
        "telemetryMode": telemetry_mode,
        "streaming": streaming,
        "seed": seed,
    }
    if profile_kind is not None:
        identity["profileKind"] = profile_kind
    return digest_bytes(canonical_bytes(identity))


def expected_identity_command(args: argparse.Namespace) -> Path:
    """Partial evidence a gate preflight predicts before any build or take.

    Everything the baseline identity binds that is knowable up front: the
    verified hardware profile, the host OS and toolchain, the optimization the
    gate builds, and the matrix hash of the exact bench it will run; plus the
    source commit, which seeding must keep clean. Models, corpus and evidence
    versions are only known once the takes exist."""
    if args.platform not in {"macos", "ios"}:
        raise PublicationError("expected-identity supports macos and ios only")
    if args.warm < 0:
        raise PublicationError("--warm must be a non-negative whole number")
    split = lambda value: [item for item in value.split(",") if item]  # noqa: E731
    cells = bench_matrix_cells(split(args.modes), split(args.variants), split(args.lengths), args.warm)
    if not cells:
        raise PublicationError("the bench matrix is empty")
    host = macos_host_identity()
    source = history_git_state()
    if args.platform == "macos":
        hardware = {
            "profileID": verify_canonical_hardware("macos")["profileID"],
            **{key: host[key] for key in HOST_IDENTITY_HARDWARE_KEYS},
        }
    else:
        hardware = {
            "profileID": str(canonical_hardware_profile("ios")["id"]),
        }
    payload = {
        "schemaVersion": 1,
        "purpose": "gate-bench-preflight",
        "historyRecord": {
            "run": {
                "kind": "engine-generation",
                "platform": args.platform,
                "matrixScope": canonical_engine_matrix_scope([{"cell": cell} for cell in cells]),
            },
            "hardware": hardware,
            "toolchain": {
                "optimization": "-O",
                **{key: host[key] for key in HOST_IDENTITY_TOOLCHAIN_KEYS},
            },
            "inputs": {
                "matrixHash": engine_matrix_hash(cells, args.telemetry_mode, not args.no_stream, args.seed),
            },
            "source": {"commit": source.get("commit"), "dirty": source.get("dirty")},
        },
    }
    atomic_json(args.output, payload)
    return args.output


def write_memory_observations(args: argparse.Namespace, evidence: list[TakeMemoryEvidence]) -> None:
    if not getattr(args, "memory_observations", False):
        return
    if not args.defer_record or not evidence or any(take.observations is None for take in evidence):
        raise PublicationError("local memory observations require complete frozen sidecars and deferred recording")
    atomic_json(args.artifact_dir / "memory-observations.json", {
        "schemaVersion": 1, "runID": args.run_id, "unit": "MiB",
        "takes": [
            {"takeIndex": index, "sidecarDigest": item.sidecar_digest, "observations": item.observations}
            for index, item in enumerate(evidence, start=1)
        ],
    })


def requested_memory_limit(args: argparse.Namespace, rows: list[dict[str, Any]]) -> int | None:
    """Require the policy the benchmark requested, including unforced control runs."""
    profile = getattr(args, "expected_memory_profile", None)
    limit = getattr(args, "expected_limit_mb", None)
    if profile is not None:
        budgets = {"iphone14pro": 3600, "iphone15pro": 5000}
        if limit is not None or profile not in budgets:
            raise PublicationError("unknown or conflicting memory profile")
        limit = budgets[profile]
    if limit is not None and (not args.defer_record or not getattr(args, "memory_observations", False)
                              or type(limit) is not int or not 0 < limit <= (2**64 - 1) // 1_048_576):
        raise PublicationError("a memory clamp requires a valid local limit and observed readings")
    if not rows:
        raise PublicationError("no engine rows to verify the requested process budget")
    for row in rows:
        notes = _as_dict(row.get("notes"))
        expected = str(limit) if limit is not None else None
        if notes.get("memoryProfile") != profile or notes.get("simulatedProcessLimitMB") != expected:
            raise PublicationError("engine did not apply the exact requested memory profile and process limit")
    return limit


def engine_command(args: argparse.Namespace, *, kind: str = "engine-generation", trace: dict[str, Any] | None = None) -> Path:
    results = load_json(args.results)
    if results.get("schemaVersion") != 1 or results.get("runID") != args.run_id:
        raise PublicationError("bench-results.json identity or schema does not match the requested run")
    result_takes = results.get("takes")
    if not isinstance(result_takes, list) or not result_takes:
        raise PublicationError("bench-results.json contains no takes")
    telemetry_mode = results.get("telemetryMode")
    streaming = results.get("streaming")
    seed = results.get("seed")
    if telemetry_mode not in {"lightweight", "verbose"} or not isinstance(streaming, bool):
        raise PublicationError("bench-results.json lacks exact telemetry/streaming configuration")
    if telemetry_mode != "verbose":
        raise PublicationError("memory-qualified benchmark publication requires telemetryMode=verbose")
    if seed is not None and (not isinstance(seed, int) or isinstance(seed, bool) or seed < 0):
        raise PublicationError("bench-results.json has an invalid sampling seed")
    generation_ids: list[str] = []
    for index, take in enumerate(result_takes, start=1):
        if not isinstance(take, dict) or take.get("takeIndex") != index:
            raise PublicationError("bench-results take indices must be contiguous and one-based")
        generation_id = take.get("generationID")
        if not isinstance(generation_id, str) or not generation_id or generation_id.lower() in {item.lower() for item in generation_ids}:
            raise PublicationError("bench-results generation IDs must be unique non-empty strings")
        generation_ids.append(generation_id)
    selected = rows_by_generation(load_engine_rows(args.diagnostics), generation_ids)
    selected_app = (
        correlated_ios_app_rows(
            diagnostics=args.diagnostics,
            engine_rows=selected,
            takes=result_takes,
            run_id=args.run_id,
        )
        if args.platform == "ios" else []
    )
    takes = [
        engine_take(index, result_take, row, args.output_dir, run_id=args.run_id, platform=args.platform)
        for index, (result_take, row) in enumerate(zip(result_takes, selected), start=1)
    ]
    if seed is not None:
        # `--seed` applies to every take; publish it on each take (the schema's
        # take-level field) only once the engine's own receipt agrees (audit
        # #13). The engine writes `samplingSeed` for every seeded request, so a
        # missing receipt is broken telemetry, never an unconfirmed seed.
        for take, row in zip(takes, selected):
            notes = _as_dict(row.get("notes"))
            observed = notes.get("samplingSeed")
            if observed is None:
                raise PublicationError(
                    f"generation {take['generationID']} has no samplingSeed receipt "
                    f"for the requested seed {seed}"
                )
            if uint64_value(observed) != seed:
                raise PublicationError(
                    f"generation {take['generationID']} sampled with seed {observed}, "
                    f"not the requested {seed}"
                )
            source = notes.get("samplingSeedSource")
            if source is not None and source != "requested":
                raise PublicationError(
                    f"generation {take['generationID']} used a {source} seed, not the requested {seed}"
                )
            take["seed"] = seed
    if selected_app:
        for take in takes:
            take["layers"] = ["engine", "app"]
    hardware_evidence = (
        ios_run_hardware_evidence(args.diagnostics, args.run_id)
        if args.platform == "ios" else None
    )
    try:
        qualified_memory, memory_run = qualify_memory_rows(
            rows=selected,
            diagnostics=args.diagnostics,
            platform=args.platform,
            app_rows=selected_app if args.platform == "ios" else None,
            require_app_layer=(args.platform == "ios"),
            observations=bool(getattr(args, "memory_observations", False)),
        )
    except MemoryEvidenceError as error:
        raise PublicationError(str(error)) from error
    apply_memory_qualification(takes, qualified_memory)
    if kind == "instrument-profile":
        label_instrumented_takes(takes, trace)
    retention_evidence: dict[str, Any] = {}
    memory_policy_digest = "not-applicable"
    if kind == "memory-qualification":
        retention_evidence, memory_policy_digest = memory_retention_evidence(
            results, takes, args.platform
        )
    delivery_takes = [take for take in result_takes if take.get("delivery")]
    prosody_path = args.diagnostics / "bench-prosody.json"
    prosody_rows: list[dict[str, Any]] = []
    analysis_profile_digest = "not-applicable"
    if delivery_takes:
        try:
            loaded = json.loads(prosody_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as error:
            raise PublicationError(f"delivery benchmark lacks valid prosody evidence: {error}") from error
        if not isinstance(loaded, list):
            raise PublicationError("bench-prosody.json must be an array")
        prosody_rows = [row for row in loaded if isinstance(row, dict)]
        profile_digests = {
            digest for row in prosody_rows
            if isinstance((digest := row.get("profileDigest")), str)
        }
        if len(profile_digests) != 1:
            raise PublicationError("delivery prosody rows do not share one analysis profile")
        analysis_profile_digest = profile_digests.pop()
        if (
            len(analysis_profile_digest) != 64
            or any(character not in "0123456789abcdef" for character in analysis_profile_digest)
        ):
            raise PublicationError("delivery prosody analysis profile digest is invalid")
        fold_delivery_prosody(result_takes, takes, prosody_rows, run_id=args.run_id)
    telemetry_schema = max(
        int(row.get("schemaVersion", 0)) for row in [*selected, *selected_app]
    )
    qc_algorithm = max(int((row.get("audioQC") or {}).get("algorithmVersion", 1)) for row in selected)
    raw_digest_payload: dict[str, Any] = {
        "telemetry": selected,
        "prosody": prosody_rows,
        "sampleSidecars": memory_run["digestPayload"],
    }
    if selected_app:
        raw_digest_payload["appTelemetry"] = selected_app
    raw_digest = digest_bytes(canonical_bytes(raw_digest_payload))
    started_at = str(results.get("startedAt"))
    finished_at = str(results.get("finishedAt"))
    matrix_scope = (
        "instrumented" if kind == "instrument-profile"
        else canonical_engine_matrix_scope(result_takes)
    )
    fixture_digests = results.get("fixtureDigests")
    if not isinstance(fixture_digests, dict):
        raise PublicationError("bench-results fixtureDigests must be an object")
    require_fixture_cross_check(takes, fixture_digests, source="bench-results")
    if kind == "memory-qualification" and args.platform == "ios" and any(
        f"QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_{field}_SHA256" in os.environ for field in ("AUDIO", "TRANSCRIPT")
    ):
        if not args.defer_record or not getattr(args, "memory_observations", False):
            raise PublicationError("pinned memory observations must remain local")
        verify_probe_conditioning(
            {"mode": "clone", "fixtureDigest": fixture_digests.get("clone")},
            [row for row in selected if row.get("mode") == "clone"], audio_only=False,
        )
    if args.platform == "macos":
        executed = results.get("executableSHA256")
        if not isinstance(executed, str) or len(executed) != 64:
            raise PublicationError(
                "bench-results.json lacks executableSHA256; rebuild the CLI "
                "(scripts/build.sh cli-optimized) and rerun the bench"
            )
        optimization = validated_macos_cli_optimization(executed_sha256=executed)
    else:
        executed_ios = results.get("executableSHA256")
        optimization = validated_ios_app_optimization(
            executed_sha256=executed_ios if isinstance(executed_ios, str) and executed_ios else None,
        )
    # The OS and toolchain that measured this run, from its own pre-run snapshot,
    # so the baseline identity never comes from tools installed later.
    host = snapshot_host_identity(args.snapshot) if args.platform == "macos" else {}
    runtime_hardware = {
        **hardware_context(selected),
        **{key: host[key] for key in HOST_IDENTITY_HARDWARE_KEYS if key in host},
    }
    manifest = record_shell(
        kind=kind, platform=args.platform, run_id=args.run_id,
        label=str(results.get("label") or args.label or args.run_id),
        started_at=started_at, finished_at=finished_at, matrix_scope=matrix_scope,
        artifact_dir=args.artifact_dir, snapshot=args.snapshot, takes=takes,
        raw_digest=raw_digest, telemetry_schema=telemetry_schema,
        qc_algorithm=qc_algorithm, trace=trace,
        inputs={
            "corpusHash": prompt_corpus_digest(selected),
            "matrixHash": engine_matrix_hash(
                [take.get("cell") for take in result_takes], telemetry_mode, streaming, seed,
                profile_kind=(
                    str(getattr(args, "profile_kind", "cpu"))
                    if kind == "instrument-profile" else None
                ),
            ),
            "analysisProfileHash": (
                memory_policy_digest if kind == "memory-qualification"
                else analysis_profile_digest
            ),
        },
        hardware=runtime_hardware,
        toolchain_identity={key: host[key] for key in HOST_IDENTITY_TOOLCHAIN_KEYS if key in host},
        hardware_evidence=hardware_evidence,
        models=exact_models(args.platform, takes),
        crash_delta=crash_delta_from_snapshot(
            args.snapshot,
            expected_scope="macos" if args.platform == "macos" else "ios",
            diagnostics=args.diagnostics if args.platform == "ios" else None,
        ),
        executable_paths={"vocello": "build/vocello"} if args.platform == "macos" else {"Vocello": "build/cache/xcode/ios-device/Build/Products/Release-iphoneos/Vocello.app/Vocello"},
        optimization=optimization,
        classification=engine_record_classification(kind, args.platform, takes, selected),
        memory_evidence={**compact_memory_evidence(memory_run), **retention_evidence},
        ttfc_definition=engine_ttfc_definition(args.platform, takes, selected),
        runtime_policy=runtime_policy_provenance(selected),
        engine_rows=selected,
    )
    write_memory_observations(args, qualified_memory)
    return write_and_record(
        args.artifact_dir, manifest,
        defer_record=bool(getattr(args, "defer_record", False)),
    )


def engine_ttfc_definition(
    platform: str, takes: list[dict[str, Any]], rows: list[dict[str, Any]] | None = None,
) -> str | None:
    """What `ttfcMS` means in a bench-results record (audit #59).

    bench-results.json comes from `vocello bench` on macOS, whose firstChunkMS
    is its stream observer's first chunk measured from its own submission, and
    from the iOS device runner, whose firstChunkMS is the engine recorder's
    first-chunk mark measured from prepare entry.
    """
    if not any("ttfcMS" in (take.get("metrics") or {}) for take in takes):
        return None
    if platform == "ios" and rows:
        versions = {_as_dict(row.get("notes")).get("streamDeliveryMeasurement") for row in rows}
        if versions == {rtf_semantics.PREVIEW_MEASUREMENT}:
            return rtf_semantics.TTFC_ENGINE_PREPARE_TO_PREVIEW
        if versions != {None}:
            raise PublicationError("mixed iOS first-chunk measurement versions")
    return {
        "macos": rtf_semantics.TTFC_CLI_SUBMIT_TO_FIRST_CHUNK,
        "ios": rtf_semantics.TTFC_ENGINE_PREPARE_TO_FIRST_CHUNK,
    }[platform]


def _ios_sentinel_takes(sentinel: dict[str, Any]) -> list[dict[str, Any]]:
    """Normalize either a single-take or multi-take iOS device-diagnostics sentinel."""
    raw_takes = sentinel.get("takes")
    if isinstance(raw_takes, list) and raw_takes:
        normalized: list[dict[str, Any]] = []
        seen_ids: set[str] = set()
        for index, raw in enumerate(raw_takes, start=1):
            if not isinstance(raw, dict):
                raise PublicationError("iOS sentinel take entry must be a JSON object")
            take_index = raw.get("takeIndex", index)
            if isinstance(take_index, bool) or take_index != index:
                raise PublicationError("iOS sentinel take indices must be contiguous and one-based")
            generation_id = raw.get("generationID")
            mode = raw.get("mode") or sentinel.get("mode")
            variant = raw.get("variant") or sentinel.get("variant", "speed")
            if (
                not isinstance(generation_id, str) or not generation_id
                or generation_id.lower() in seen_ids
                or not isinstance(mode, str) or not mode
                or not isinstance(variant, str) or not variant
            ):
                raise PublicationError("iOS sentinel take lacks unique generation, mode or variant identity")
            seen_ids.add(generation_id.lower())
            cell = raw.get("cell")
            if not isinstance(cell, str) or not cell:
                cell = f"{mode}/{variant}/device"
            normalized.append({
                "takeIndex": index,
                "generationID": generation_id,
                "cell": cell,
                "mode": mode,
                "modelID": raw.get("modelID") or sentinel.get("modelID"),
                "variant": variant,
                "warmState": raw.get("warmState"),
                "length": raw.get("length") or "not-applicable",
                "wallSeconds": raw.get("wallSeconds"),
                "audioSeconds": raw.get("durationSeconds"),
                "fixtureDigest": raw.get("fixtureDigest") or sentinel.get("fixtureDigest"),
            })
        return normalized

    generation_id = sentinel.get("generationID")
    mode = sentinel.get("mode")
    variant = sentinel.get("variant", "speed")
    if (
        not isinstance(generation_id, str) or not generation_id
        or not isinstance(mode, str) or not mode
        or not isinstance(variant, str) or not variant
    ):
        raise PublicationError("iOS sentinel has no generation ID")
    cell = sentinel.get("cell")
    if not isinstance(cell, str) or not cell:
        cell = f"{mode}/{variant}/device"
    return [{
        "takeIndex": 1,
        "generationID": generation_id,
        "cell": cell,
        "mode": mode,
        "modelID": sentinel.get("modelID"),
        "variant": variant,
        "warmState": None,
        "length": sentinel.get("length") or "not-applicable",
        "wallSeconds": sentinel.get("wallSeconds"),
        "audioSeconds": sentinel.get("durationSeconds"),
        "fixtureDigest": sentinel.get("fixtureDigest"),
    }]


def verify_probe_conditioning(sentinel: dict[str, Any], rows: list[dict[str, Any]], *, audio_only: bool) -> None:
    """A saved voice must resolve to the selected, pinned fixture on every measured request."""
    if sentinel.get("mode") != "clone":
        if audio_only or any(row.get("mode") == "clone" for row in rows):
            raise PublicationError("unexpected Clone hardware probe")
        return
    audio = os.environ.get("QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256")
    text = os.environ.get("QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256")
    if (not rows or not quality_parity.sha(audio) or not quality_parity.sha(text)
            or sentinel.get("fixtureDigest") != audio):
        raise PublicationError("hardware probe lacks the pinned enrollment fixture")
    for row in rows:
        receipt = _as_dict(row.get("requestReceipt"))
        keys = active_runtime_override_keys(row)
        if (row.get("mode") != "clone" or (quality_parity.AUDIO_ONLY in keys) != audio_only
                or receipt.get("referenceAudioDigest") != audio
                or not quality_parity.sha(receipt.get("normalizedReferenceAudioDigest"))):
            raise PublicationError("hardware probe used another Clone reference or conditioning policy")
        size = receipt.get("referenceTranscriptCharacters")
        if audio_only:
            matches = (receipt.get("conditioningMode") == "clone_audio_only" and size == 0
                       and receipt.get("referenceTranscriptDigest") is None
                       and receipt.get("referenceTranscriptSource") == "none")
        else:
            matches = (receipt.get("conditioningMode") == "clone_transcript_backed" and isinstance(size, int)
                       and size > 0 and receipt.get("referenceTranscriptDigest") == text
                       and receipt.get("referenceTranscriptSource") == "sidecar")
        if type(size) is not int or not matches:
            raise PublicationError("hardware probe did not use the requested Clone transcript policy")


def probe_observation(
    option: str, source: Path, sentinel: dict[str, Any], rows: list[dict[str, Any]], *, audio_only: bool = False
) -> dict[str, Any]:
    """Local, single-take observations. The armed keys still prevent later publication."""
    from summarize_generation_telemetry import metal_submission_summary

    if option not in ("parity", "feedback", "counters") or len(rows) != 1 or sentinel.get("takes"):
        raise PublicationError("Metal observation requires exactly one hardware probe take")
    row = rows[0]
    mode = sentinel.get("mode")
    switch = quality_parity.SWITCH if option == "parity" else "QWENVOICE_METAL4_TIMING"
    receipt = _as_dict(row.get("requestReceipt"))
    if (mode not in ("custom", "design", "clone") or mode != row.get("mode")
            or not row.get("generationID") or row.get("generationID") != sentinel.get("generationID")
            or row.get("finishReason") != "eos" or sentinel.get("finishReason") != "eos"
            or sentinel.get("seed") != 19790615 or receipt.get("seed") != sentinel["seed"]
            or receipt.get("seedSource") != "requested"
            or sorted(active_runtime_override_keys(row)) != quality_parity.probe_keys(mode, switch, audio_only=audio_only)):
        raise PublicationError("unexpected phone input, seed or Metal observation environment")
    profile = row.get("metal4SubmissionProfile")
    if option != "parity":
        summary = metal_submission_summary(profile)
        if (not summary or not summary["complete"] or not isinstance(profile, dict)
                or profile.get("requestedTimestampHeap") is not (option == "counters")
                or len(profile["submissions"]) != summary["observed"]
                or (summary["frames"] > 0) != (option == "counters")
                or _as_dict(row.get("notes")).get("metal4Parity")):
            raise PublicationError("requested GPU timing did not cover the complete take")
        return {"kind": option, "timings": summary}

    audio = _as_dict(sentinel.get("outputEvidence"))
    path = source.parent / "output.wav"
    if (profile is not None or audio.get("artifactRelativePath") != "output.wav"
            or path.is_symlink() or not path.is_file() or path.stat().st_size != audio.get("byteCount")
            or not 0 < path.stat().st_size <= 256 * 1024 * 1024
            or audio.get("sha256") != _as_dict(row.get("notes")).get("samplingWAVDigest")):
        raise PublicationError("missing or inconsistent marked device output")
    try:
        import io
        data = path.read_bytes()
        with wave.open(io.BytesIO(data), "rb") as stream:
            pcm = stream.readframes(stream.getnframes())
        evidence = quality_parity.evidence(row, {
            "finishReason": sentinel.get("finishReason"), "seed": sentinel["seed"],
            "generatedCodeCount": _as_dict(row.get("timingsMS")).get("qwen_generated_code_count"),
            "pcmSHA256": hashlib.sha256(pcm).hexdigest(),
        }, data, mode, phone=True, audio_only=audio_only)
    except (quality_parity.ParityError, wave.Error, OSError, EOFError, ValueError, TypeError) as error:
        raise PublicationError("incomplete Metal parity evidence on the phone") from error
    if (audio.get("frameCount") != evidence["frames"] or audio.get("sampleRate") != 24000
            or audio.get("channelCount") != 1):
        raise PublicationError("the sentinel and measured output disagree")
    return {"kind": option, "parity": evidence}


def endurance_observation(
    sentinel: dict[str, Any], rows: list[dict[str, Any]], memory: list[TakeMemoryEvidence]
) -> dict[str, Any]:
    """Single local engine process only. No render, energy or eligibility verdict."""
    from lib.quality_parity import REQUEST, sha

    takes = sentinel.get("takes")
    length = sentinel.get("promptCharacters")
    model = sentinel.get("modelID")
    if (not isinstance(takes, list) or len(takes) != 41 or len(rows) != 41 or len(memory) != 41
            or type(sentinel.get("seed")) is not int or sentinel["seed"] != 19790615
            or not isinstance(model, str) or not model or sentinel.get("variant") != "speed"
            or type(length) is not int or not 600 <= length <= 900):
        raise PublicationError("endurance requires the complete fixed-seed sequence and long input")

    def positive(value: Any) -> float:
        if type(value) not in (float, int) or value <= 0 or value > 86400 or not math.isfinite(value):
            raise PublicationError("invalid endurance duration")
        return float(value)

    warm: list[float] = []
    sequence = positive(sentinel.get("enduranceSeconds"))
    cold = seconds = cold_seconds = audio = 0.0
    codes = normalized = 0
    process = _row_process_id(rows[0])
    previous_uptime = 0.0
    starts: list[str] = []
    peaks: list[str] = []
    stages: list[str] = []
    identity: tuple[Any, ...] | None = None
    for i, (raw, row, measurement) in enumerate(zip(takes, rows, memory, strict=True)):
        take = _as_dict(raw)
        expected = "warm" if i else "cold"
        proof = _as_dict(take.get("repeatProof"))
        receipt = _as_dict(row.get("requestReceipt"))
        notes = _as_dict(row.get("notes"))
        output = _as_dict(row.get("outputMetrics"))
        qc = _as_dict(row.get("audioQC"))
        summary = _as_dict(row.get("summary"))
        env = _as_dict(summary.get("runEnvironment"))
        peak = _as_dict(summary.get("thermalState")).get("worst")
        frames = proof.get("frames")
        codes = _as_dict(row.get("timingsMS")).get("qwen_generated_code_count")
        thermal = proof.get("thermalState")
        normalized = receipt.get("normalizedTargetTextCharacters")
        seed = _as_dict(receipt.get("samplingPolicy")).get("effectiveSeed")
        uptime = finite_number(env.get("uptimeSeconds"))
        if (type(take.get("takeIndex")) is not int or take["takeIndex"] != i + 1
                or process is None or _row_process_id(row) != process
                or uptime is None or uptime <= previous_uptime
                or row.get("generationID") != take.get("generationID")
                or row.get("generationID") != measurement.generation_id
                or row.get("mode") not in ("custom", "design", "clone") or row["mode"] != sentinel.get("mode")
                or row["mode"] != take.get("mode") or take.get("length") != "long"
                or take.get("variant") != "speed" or take.get("modelID") != model
                or row.get("modelID") != model or receipt.get("modelID") != model
                or row.get("warmState") != expected or take.get("warmState") != expected
                or row.get("finishReason") != "eos" or take.get("finishReason") != "eos"
                or type(codes) is not int or codes <= 0
                or type(normalized) is not int or not 600 <= normalized <= 900
                or row.get("usedStreaming") is not True or receipt.get("streaming") is not True
                or type(seed) is not int or seed != 19790615
                or notes.get("samplingSeedAgreement") != "matched"
                or any(notes.get(name) != "19790615" for name in ("samplingPlannedSeed", "samplingObservedSeed"))
                or not all(sha(receipt.get(key)) for key in (
                    "normalizedTargetTextDigest", "modelIntegrityManifestDigest", "speechTokenizerDigest"))
                or (row["mode"] == "clone" and not sha(receipt.get("normalizedReferenceAudioDigest")))
                or not sha(proof.get("fileSHA256")) or notes.get("samplingWAVDigest") != proof["fileSHA256"]
                or not sha(proof.get("pcmSHA256")) or type(frames) is not int or not 0 < frames <= 86400 * 24000
                or output.get("readableWAV") is not True or output.get("atomicallyPublished") is not True
                or qc.get("verdict") not in ("pass", "warn") or qc.get("writtenOutputVerdict") not in ("pass", "warn")
                or thermal not in ("nominal", "fair", "serious") or proof.get("lowPower") is not False
                or peak not in ("nominal", "fair", "serious")
                or env.get("thermalState") not in ("nominal", "fair", "serious")
                or env.get("lowPowerModeEnabled") is not False):
            raise PublicationError(f"endurance evidence missing or inconsistent at take {i + 1}")
        current = (tuple(receipt.get(key) for key in REQUEST), normalized, codes, frames, proof["pcmSHA256"])
        if identity is not None and identity != current:
            raise PublicationError(f"endurance request, code count or published audio changed at take {i + 1}")
        identity = current
        wall = positive(take.get("wallSeconds"))
        audio = frames / 24000
        if (abs(positive(take.get("durationSeconds")) - audio) > 1 / 24000
                or abs(positive(output.get("durationSeconds")) - audio) > 1 / 24000):
            raise PublicationError("endurance duration disagrees with the published output")
        starts.append(env["thermalState"])
        peaks.append(peak)
        stages.append(thermal)
        previous_uptime = uptime
        if i:
            warm.append(wall / audio)
            seconds += wall
        else:
            cold = wall / audio
            cold_seconds = wall
    if sequence < cold_seconds + seconds:
        raise PublicationError("endurance sequence is shorter than the sum of its takes")
    last = _as_dict(sentinel.get("outputEvidence"))
    final_proof = _as_dict(takes[-1].get("repeatProof"))
    if (last.get("sha256") != final_proof.get("fileSHA256") or last.get("frameCount") != final_proof.get("frames")
            or last.get("sampleRate") != 24000 or type(last.get("channelCount")) is not int or last["channelCount"] != 1):
        raise PublicationError("endurance final output disagrees with the repeated file evidence")
    return {
        "schemaVersion": 1, "runID": sentinel["runID"], "scope": "headless-engine-only",
        "normalizedTargetTextCharacters": normalized, "codesPerTake": codes, "audioSecondsPerTake": audio,
        "sequenceSeconds": sequence, "betweenTakesAndVerificationSeconds": sequence - (cold_seconds + seconds),
        "eligibleForPromotion": False, "warmCount": len(warm), "coldRTF": cold, "warmSeconds": seconds,
        "warmP95RTF": sorted(warm)[37], "warmMaximumRTF": max(warm),
        "firstTenMeanRTF": sum(warm[:10]) / 10, "lastTenMeanRTF": sum(warm[-10:]) / 10,
        "perTakeStartThermal": starts, "perTakeWorstThermal": peaks, "perTakeEndThermal": stages,
        "perWarmRTF": warm,
        "memoryWarningTakes": sum(bool(entry.warnings) for entry in memory),
        "pressureEvents": sum(entry.metrics["memoryPressureEventCount"] for entry in memory),
        "fastQCWarningTakes": sum("warn" in (entry["audioQC"]["verdict"], entry["audioQC"]["writtenOutputVerdict"])
                                   for entry in rows),
        "sentinelSHA256": digest_bytes(canonical_bytes(sentinel)),
    }


def ios_engine_command(
    args: argparse.Namespace,
    *,
    kind: str = "engine-generation",
    trace: dict[str, Any] | None = None,
) -> Path:
    sentinel = load_json(args.sentinel)
    if sentinel.get("runID") != args.run_id or sentinel.get("status") != "ok":
        raise PublicationError("iOS sentinel does not describe this successful run")
    sentinel_takes = _ios_sentinel_takes(sentinel)
    generation_ids = [item["generationID"] for item in sentinel_takes]
    rows = rows_by_generation(load_engine_rows(args.diagnostics), generation_ids)
    for row in rows:
        successful_row(row)

    local_probe = getattr(args, "floor_probe", None)
    audio_only = getattr(args, "audio_only", False)
    if audio_only and not local_probe:
        raise PublicationError("audio-only measurements require a local physical probe")
    endurance = getattr(args, "endurance", False)
    if endurance and (not local_probe or kind != "engine-generation" or not args.memory_observations):
        raise PublicationError("endurance requires a local physical probe with memory observations")
    if not endurance and ("enduranceSeconds" in sentinel or any(
        "repeatProof" in take for take in sentinel.get("takes") or [] if isinstance(take, dict)
    )):
        raise PublicationError("unexpected endurance evidence in a regular benchmark")
    limit = requested_memory_limit(args, rows)
    observe = getattr(args, "observe", None)
    if observe and (not local_probe or endurance):
        raise PublicationError("instrumentation requires a single-take designated local probe")
    if local_probe is not None:
        expected = [quality_parity.SWITCH if observe == "parity" else "QWENVOICE_METAL4_TIMING"] if observe else []
        if audio_only:
            expected.append(quality_parity.AUDIO_ONLY)
        if not args.defer_record or uses_forced_memory_profile(rows) or armed_runtime_overrides(rows) != sorted(expected):
            raise PublicationError("hardware probes must be local and unforced")
        if not re.fullmatch(r"[a-f0-9]{64}", str(sentinel.get("executableSHA256", ""))):
            raise PublicationError("hardware probe did not identify the executed app")
        validate_probe_limits(local_probe, rows)
        verify_probe_conditioning(sentinel, rows, audio_only=audio_only)

    take_sources: list[dict[str, Any]] = []
    fixture_digests: dict[str, str] = {}
    for item, row in zip(sentinel_takes, rows, strict=True):
        mode = str(item["mode"])
        model_id = str(row.get("modelID", item.get("modelID") or "not-applicable"))
        variant = str(item.get("variant") or "speed")
        warm_state = str(item.get("warmState") or row.get("warmState", "unknown"))
        take_sources.append({
            "generationID": item["generationID"],
            "cell": item["cell"],
            "mode": mode,
            "modelID": model_id,
            "variant": variant,
            "warmState": warm_state,
            "length": str(item.get("length") or "not-applicable"),
            "wallSeconds": item.get("wallSeconds"),
            "audioSeconds": item.get("audioSeconds"),
        })
        fixture_digest = item.get("fixtureDigest")
        if isinstance(fixture_digest, str) and fixture_digest:
            fixture_digests[mode] = fixture_digest

    selected_app = correlated_ios_app_rows(
        diagnostics=args.diagnostics,
        engine_rows=rows,
        takes=take_sources,
        run_id=args.run_id,
    )
    takes = [
        {**engine_take(index, take_source, row, None, run_id=args.run_id, platform="ios"), "layers": ["engine", "app"]}
        for index, (take_source, row) in enumerate(zip(take_sources, rows, strict=True), start=1)
    ]
    try:
        qualified_memory, memory_run = qualify_memory_rows(
            rows=rows,
            diagnostics=args.diagnostics,
            platform="ios",
            app_rows=selected_app,
            require_app_layer=True,
            observations=bool(getattr(args, "memory_observations", False)),
            simulated_limit_mb=limit,
        )
    except MemoryEvidenceError as error:
        raise PublicationError(str(error)) from error
    apply_memory_qualification(takes, qualified_memory)
    if kind == "instrument-profile":
        label_instrumented_takes(takes, trace)
    require_fixture_cross_check(
        takes,
        fixture_digests,
        source="iOS sentinel",
    )
    inputs: dict[str, Any] = {"corpusHash": prompt_corpus_digest(rows)}
    if kind == "instrument-profile":
        inputs["matrixHash"] = engine_matrix_hash(
            [take["cell"] for take in takes],
            "verbose",
            True,
            sentinel.get("seed"),
            profile_kind=getattr(args, "profile_kind", "cpu"),
        )
    executed_sha = sentinel.get("executableSHA256")
    manifest = record_shell(
        kind=kind, platform="ios", run_id=args.run_id,
        label=args.label or args.run_id,
        started_at=str(sentinel.get("startedAt")), finished_at=str(sentinel.get("finishedAt")),
        matrix_scope="instrumented" if kind == "instrument-profile" else "focused",
        artifact_dir=args.artifact_dir, snapshot=args.snapshot,
        takes=takes, raw_digest=digest_bytes(canonical_bytes({
            "telemetry": rows,
            "appTelemetry": selected_app,
            "sampleSidecars": memory_run["digestPayload"],
        })),
        telemetry_schema=max(
            int(candidate.get("schemaVersion", 0)) for candidate in [*rows, *selected_app]
        ),
        qc_algorithm=max(int((row.get("audioQC") or {}).get("algorithmVersion", 1)) for row in rows),
        inputs=inputs,
        trace=trace,
        hardware=hardware_context(rows),
        hardware_evidence=[sentinel],
        models=exact_models("ios", takes),
        crash_delta=crash_delta_from_snapshot(
            args.snapshot, expected_scope="ios", diagnostics=args.diagnostics
            if getattr(args, "crash_diagnostics", None) is None else args.crash_diagnostics
        ),
        executable_paths={"Vocello": "build/cache/xcode/ios-device/Build/Products/Release-iphoneos/Vocello.app/Vocello"},
        optimization=validated_ios_app_optimization(
            executed_sha256=executed_sha if isinstance(executed_sha, str) and executed_sha else None,
        ),
        classification="exploratory" if local_probe else engine_record_classification(kind, "ios", takes, rows),
        local_probe=local_probe,
        ttfc_definition=engine_ttfc_definition("ios", takes, rows),
        memory_evidence=compact_memory_evidence(memory_run),
        runtime_policy=runtime_policy_provenance(rows),
        engine_rows=rows,
    )
    if observe:
        manifest["localMetal4Observation"] = probe_observation(
            observe, args.sentinel, sentinel, rows, audio_only=audio_only
        )
    if endurance:
        observation = endurance_observation(sentinel, rows, qualified_memory)
        atomic_json(args.artifact_dir / "endurance.json", observation)
        print(f"Local endurance: {observation['warmCount']} warm takes, p95 RTF {observation['warmP95RTF']:.3f}, "
              f"{observation['pressureEvents']} pressure events, {observation['fastQCWarningTakes']} QC warnings",
              file=sys.stderr)
    write_memory_observations(args, qualified_memory)
    return write_and_record(
        args.artifact_dir, manifest,
        defer_record=bool(getattr(args, "defer_record", False)),
    )


def selected_language_cells(matrix_path: Path, subset: str) -> list[dict[str, Any]]:
    matrix = load_json(matrix_path)
    cells = matrix.get("cells")
    if not isinstance(cells, list):
        raise PublicationError("language matrix has no cells")
    selected = cells if subset == "full" else [cell for cell in cells if cell.get("quick")]
    if not selected:
        raise PublicationError("language matrix selection is empty")
    return selected


def language_corpus_scripts(corpus_path: Path) -> dict[str, str]:
    payload = load_json(corpus_path)
    languages = payload.get("languages")
    if not isinstance(languages, list) or not languages:
        raise PublicationError("language corpus has no scripts")
    scripts: dict[str, str] = {}
    for entry in languages:
        if not isinstance(entry, dict):
            raise PublicationError("language corpus contains a malformed script")
        language_id = entry.get("id")
        script = entry.get("script")
        if (
            not isinstance(language_id, str)
            or re.fullmatch(r"[a-z][a-z0-9_-]{1,31}", language_id) is None
            or not isinstance(script, str)
            or not script.strip()
            or language_id in scripts
        ):
            raise PublicationError("language corpus contains an invalid or duplicate script")
        scripts[language_id] = script
    return scripts


def language_corpus_fixtures(corpus_path: Path) -> dict[str, dict[str, str]]:
    payload = load_json(corpus_path)
    languages = payload.get("languages")
    if not isinstance(languages, list) or not languages:
        raise PublicationError("language corpus has no mode fixtures")
    fixtures: dict[str, dict[str, str]] = {}
    for entry in languages:
        if not isinstance(entry, dict):
            raise PublicationError("language corpus contains a malformed mode fixture")
        language_id = entry.get("id")
        speaker_id = entry.get("customSpeakerID")
        design_instruction = entry.get("designInstruction")
        if (
            not isinstance(language_id, str)
            or re.fullmatch(r"[a-z][a-z0-9_-]{1,31}", language_id) is None
            or language_id in fixtures
            or not isinstance(speaker_id, str)
            or SAFE_CUSTOM_SPEAKER.fullmatch(speaker_id) is None
            or not isinstance(design_instruction, str)
            or not design_instruction
            or design_instruction != design_instruction.strip()
            or len(design_instruction) > 240
        ):
            raise PublicationError("language corpus contains an invalid or duplicate mode fixture")
        fixtures[language_id] = {
            "customSpeakerID": speaker_id,
            "designInstruction": design_instruction,
            "designInstructionDigest": digest_bytes(design_instruction.encode("utf-8")),
        }
    return fixtures


def uint64_value(value: Any) -> int | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int) and 0 <= value <= UINT64_MAX:
        return value
    if isinstance(value, str) and value.isascii() and value.isdecimal():
        parsed = int(value)
        return parsed if parsed <= UINT64_MAX else None
    return None


def load_language_plan(
    args: argparse.Namespace,
    cells: list[dict[str, Any]],
) -> dict[str, Any] | None:
    plan_path = getattr(args, "plan", None)
    if args.platform == "ios" and plan_path is None:
        raise PublicationError("iOS language publication requires the immutable run plan")
    if plan_path is None:
        return None
    plan = load_json(Path(plan_path))
    unsigned = dict(plan)
    plan_digest = unsigned.pop("planDigest", None)
    if (
        plan.get("schemaVersion") != 1
        or plan.get("kind") != "languageBenchmark"
        or plan.get("runID") != args.run_id
        or not isinstance(plan_digest, str)
        or plan_digest != digest_bytes(canonical_bytes(unsigned))
    ):
        raise PublicationError("language run plan identity or digest is invalid")
    if plan.get("matrixDigest") != digest_file(args.matrix):
        raise PublicationError("language run plan matrix digest does not match")
    if plan.get("corpusDigest") != digest_file(args.corpus):
        raise PublicationError("language run plan corpus digest does not match")
    if plan.get("subset") != args.subset or plan.get("requireEveryTakePass") is not True:
        raise PublicationError("language run plan scope or success policy does not match")
    if plan.get("seedPolicy") != LANGUAGE_SEED_POLICY:
        raise PublicationError("language run plan seed policy does not match the tracked contract")
    if plan.get("samplingVariation") != LANGUAGE_SAMPLING_VARIATION:
        raise PublicationError(
            "language run plan sampling variation does not match the tracked contract"
        )
    if plan.get("cohortID") is not None or plan.get("cohortDigest") is not None:
        raise PublicationError("diagnostic language cohorts are intentionally unpublished")
    takes = plan.get("takes")
    if not isinstance(takes, list) or len(takes) != len(cells) or plan.get("takeCount") != len(cells):
        raise PublicationError("language run plan must contain exactly one take per selected cell")
    expected_ids = [str(cell.get("id")) for cell in cells]
    if [take.get("cellID") if isinstance(take, dict) else None for take in takes] != expected_ids:
        raise PublicationError("language run plan cell ordering does not match the matrix")
    seen_children: set[str] = set()
    group_counts: dict[str, int] = {}
    corpus_fixtures = language_corpus_fixtures(args.corpus)
    for index, (take, cell) in enumerate(zip(takes, cells), start=1):
        if not isinstance(take, dict) or take.get("takeIndex") != index:
            raise PublicationError("language run plan take indexes must be one-based and ordered")
        child = take.get("childRunID")
        if (
            not isinstance(child, str)
            or child != f"{args.run_id}--{cell['id']}"
            or child in seen_children
        ):
            raise PublicationError("language run plan contains an invalid child run identity")
        seen_children.add(child)
        seed = uint64_value(take.get("seed"))
        if seed is None or seed != take.get("seed"):
            raise PublicationError(f"language cell {cell['id']} has an invalid planned seed")
        if take.get("seedIndex") is not None or seed != stable_default_seed(cell):
            raise PublicationError(
                f"language cell {cell['id']} does not use its deterministic tracked seed"
            )
        variation = take.get("samplingVariation")
        if variation != LANGUAGE_SAMPLING_VARIATION:
            raise PublicationError(
                f"language cell {cell['id']} must use expressive sampling variation"
            )
        if (
            take.get("mode") != cell.get("mode")
            or take.get("variant", "speed") != cell.get("variant", "speed")
            or take.get("uiHint", "auto") != cell.get("uiHint", "auto")
            or take.get("scriptLang") != cell.get("scriptLang")
            or take.get("expectedHint") != cell.get("expectedHint")
            or bool(take.get("skipOutputVerification"))
            != bool(cell.get("skipOutputVerification"))
            or take.get("expectedOutcome", "pass") != cell.get("expectedOutcome", "pass")
            or take.get("promptEquivalenceGroup") != cell.get("promptEquivalenceGroup")
        ):
            raise PublicationError(f"language cell {cell['id']} plan identity does not match the matrix")
        fixture = corpus_fixtures.get(str(cell.get("scriptLang")))
        if fixture is None:
            raise PublicationError(
                f"language cell {cell['id']} has no corpus-owned mode fixture"
            )
        if take.get("mode") == "custom":
            fixture_matches = (
                take.get("customSpeakerID") == fixture["customSpeakerID"]
                and take.get("designInstruction") is None
                and take.get("designInstructionDigest") is None
            )
        elif take.get("mode") == "design":
            fixture_matches = (
                take.get("customSpeakerID") is None
                and take.get("designInstruction") == fixture["designInstruction"]
                and take.get("designInstructionDigest")
                == fixture["designInstructionDigest"]
            )
        else:
            fixture_matches = False
        if not fixture_matches:
            raise PublicationError(
                f"language cell {cell['id']} mode fixture does not match the corpus"
            )
        group = take.get("promptEquivalenceGroup")
        if group is not None:
            if not isinstance(group, str) or re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}", group) is None:
                raise PublicationError(f"language cell {cell['id']} has an invalid prompt group")
            group_counts[group] = group_counts.get(group, 0) + 1
        matrix_seed = cell.get("seed")
        if matrix_seed is not None and seed != uint64_value(matrix_seed):
            raise PublicationError(f"language cell {cell['id']} plan seed does not match the matrix")
        matrix_variation = cell.get("samplingVariation")
        if matrix_variation is not None and variation != matrix_variation:
            raise PublicationError(
                f"language cell {cell['id']} plan variation does not match the matrix"
            )
    expected_groups = sorted(group_counts)
    if plan.get("promptEquivalenceGroups") != expected_groups:
        raise PublicationError("language run plan prompt-equivalence groups do not match the matrix")
    if any(count < 2 for count in group_counts.values()):
        raise PublicationError("language run plan prompt-equivalence groups require paired cells")
    return plan


def validate_language_sampling_identity(
    *,
    cell_id: str,
    planned_take: dict[str, Any],
    sentinel: dict[str, Any],
    engine_row: dict[str, Any],
) -> int:
    if sentinel.get("schemaVersion") not in LANGUAGE_SENTINEL_SCHEMAS:
        raise PublicationError(f"language cell {cell_id} lacks sentinel schema v2/v3 evidence")
    seed = uint64_value(planned_take.get("seed"))
    notes = _as_dict(engine_row.get("notes"))
    if seed is None or uint64_value(sentinel.get("seed")) != seed:
        raise PublicationError(f"language cell {cell_id} sentinel seed does not match the plan")
    if uint64_value(notes.get("samplingSeed")) != seed:
        raise PublicationError(f"language cell {cell_id} engine seed does not match the plan")
    variation = planned_take.get("samplingVariation")
    if sentinel.get("samplingVariation") != variation:
        raise PublicationError(f"language cell {cell_id} sentinel variation does not match the plan")
    if notes.get("samplingVariation") != variation:
        raise PublicationError(f"language cell {cell_id} engine variation does not match the plan")
    requested_hint = planned_take.get("uiHint", "auto")
    expected_source = "auto" if requested_hint == "auto" else "explicit"
    if sentinel.get("requestedLanguageHint") != requested_hint:
        raise PublicationError(f"language cell {cell_id} requested hint does not match the plan")
    if sentinel.get("languageHintSource") != expected_source:
        raise PublicationError(f"language cell {cell_id} hint source does not match the plan")
    return seed


def validate_language_mode_fixture_identity(
    *,
    cell_id: str,
    planned_take: dict[str, Any],
    sentinel: dict[str, Any],
) -> None:
    """Bind the actual privacy-safe mode fixture to the immutable run plan."""
    mode = planned_take.get("mode")
    if mode == "custom":
        speaker_id = planned_take.get("customSpeakerID")
        if (
            not isinstance(speaker_id, str)
            or SAFE_CUSTOM_SPEAKER.fullmatch(speaker_id) is None
            or planned_take.get("designInstruction") is not None
            or planned_take.get("designInstructionDigest") is not None
        ):
            raise PublicationError(f"language cell {cell_id} has an invalid planned Custom fixture")
        if sentinel.get("customSpeakerID") != speaker_id:
            raise PublicationError(
                f"language cell {cell_id} Custom speaker does not match the plan"
            )
        if sentinel.get("fixtureDigest") is not None:
            raise PublicationError(
                f"language cell {cell_id} Custom sentinel has an unexpected fixture digest"
            )
        return
    if mode == "design":
        instruction = planned_take.get("designInstruction")
        instruction_digest = planned_take.get("designInstructionDigest")
        if (
            planned_take.get("customSpeakerID") is not None
            or not isinstance(instruction, str)
            or not instruction
            or instruction != instruction.strip()
            or len(instruction) > 240
            or not isinstance(instruction_digest, str)
            or SAFE_DIGEST.fullmatch(instruction_digest) is None
            or digest_bytes(instruction.encode("utf-8")) != instruction_digest
        ):
            raise PublicationError(f"language cell {cell_id} has an invalid planned Design fixture")
        if sentinel.get("customSpeakerID") is not None:
            raise PublicationError(
                f"language cell {cell_id} Design sentinel has an unexpected Custom speaker"
            )
        if sentinel.get("fixtureDigest") != instruction_digest:
            raise PublicationError(
                f"language cell {cell_id} Design fixture digest does not match the plan"
            )
        return
    raise PublicationError(f"language cell {cell_id} has an unsupported planned mode fixture")


def validate_macos_planned_row(
    *,
    cell_id: str,
    planned_take: dict[str, Any],
    engine_row: dict[str, Any],
) -> None:
    """Bind a macOS engine row to its immutable plan take (audit #88).

    The macOS lane writes no per-take sentinel, so the engine row itself must
    carry the planned seed, variation and corpus fixture: the Built-in Voice
    speaker note for Custom, the typed fixture digest of the brief for Design.
    Any drift, or a row that predates the speaker note, refuses publication.
    """
    notes = _as_dict(engine_row.get("notes"))
    mode = planned_take.get("mode")
    if engine_row.get("mode") != mode:
        raise PublicationError(f"language cell {cell_id} telemetry mode does not match the plan")
    seed = uint64_value(planned_take.get("seed"))
    if seed is None or uint64_value(notes.get("samplingSeed")) != seed:
        raise PublicationError(f"language cell {cell_id} engine seed does not match the plan")
    if notes.get("samplingVariation") != planned_take.get("samplingVariation"):
        raise PublicationError(f"language cell {cell_id} engine variation does not match the plan")
    if mode == "custom":
        speaker_id = planned_take.get("customSpeakerID")
        if not isinstance(speaker_id, str) or SAFE_CUSTOM_SPEAKER.fullmatch(speaker_id) is None:
            raise PublicationError(f"language cell {cell_id} has an invalid planned Custom fixture")
        if notes.get("customSpeakerID") != speaker_id:
            raise PublicationError(f"language cell {cell_id} Custom speaker does not match the plan")
        return
    if mode == "design":
        instruction_digest = planned_take.get("designInstructionDigest")
        identity = engine_row.get("modelRuntimeIdentity")
        observed = (
            identity.get("fixtureDigest") if isinstance(identity, dict) else None
        ) or notes.get("fixtureDigest")
        if (
            not isinstance(instruction_digest, str)
            or SAFE_DIGEST.fullmatch(instruction_digest) is None
            or observed != instruction_digest
        ):
            raise PublicationError(
                f"language cell {cell_id} Design fixture digest does not match the plan"
            )
        return
    raise PublicationError(f"language cell {cell_id} has an unsupported planned mode fixture")


def validate_equivalent_outputs(cells: list[dict[str, Any]], takes: list[dict[str, Any]]) -> None:
    """Group members that share a seed are one audio (audit #86 part 1).

    Members of one prompt-equivalence group share the resolved prompt; those
    that also share a seed produce byte-identical WAVs on deterministic MLX, so
    every such member that publishes a file digest must publish the same one.
    Since seed identity v2 (part 2) a normal plan's Auto take draws its own
    seed and is an independent sample, so this compares nothing in a normal
    run. The shared resolved prompt digest proves Auto resolution instead: the
    iPhone sentinel's (`validate_prompt_equivalence`) and, on the Mac, which
    writes no sentinel, the engine row's (`validate_engine_prompt_equivalence`).
    """
    grouped: dict[tuple[str, int], dict[str, str]] = {}
    for cell, take in zip(cells, takes):
        group = cell.get("promptEquivalenceGroup")
        seed = take.get("seed")
        digest = (take.get("output") or {}).get("fileDigest")
        if (
            not isinstance(group, str)
            or not group
            or not isinstance(seed, int)
            or not isinstance(digest, str)
            or not is_sha256(digest)
        ):
            continue
        grouped.setdefault((group, seed), {})[str(cell.get("id"))] = digest
    for (group, seed), members in sorted(grouped.items()):
        if len(members) >= 2 and len(set(members.values())) != 1:
            raise PublicationError(
                f"language prompt-equivalence group {group} seed {seed} produced different audio: "
                + ", ".join(sorted(members))
            )


def validate_engine_prompt_equivalence(
    cells: list[dict[str, Any]], rows: list[dict[str, Any]],
) -> None:
    """The Mac's proof that an Auto take resolved to its pinned twin's prompt.

    Since seed identity v2 an Auto take draws its own seed, so its audio no
    longer matches the pinned take's, and the macOS lane writes no sentinel.
    The engine stamps each Custom and Design row with the digest of its
    request-resolved prompt assembly (`notes.resolvedPromptAssemblyDigest`,
    the definition the iPhone sentinel records), and every member of a
    prompt-equivalence group must carry one and agree with the others.
    """
    grouped: dict[str, list[tuple[str, str]]] = {}
    for cell, row in zip(cells, rows):
        group = cell.get("promptEquivalenceGroup")
        if not isinstance(group, str) or not group:
            continue
        cell_id = str(cell.get("id"))
        notes = _as_dict(row.get("notes"))
        digest = notes.get("resolvedPromptAssemblyDigest")
        if not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None:
            raise PublicationError(
                f"language cell {cell_id} engine row lacks a resolved prompt digest"
            )
        grouped.setdefault(group, []).append((cell_id, digest))
    for group, members in sorted(grouped.items()):
        if len(members) < 2 or len({digest for _, digest in members}) != 1:
            raise PublicationError(
                f"language prompt-equivalence group {group} is inconsistent: "
                + ", ".join(cell_id for cell_id, _ in members)
            )


def validate_prompt_equivalence(
    *,
    planned_takes: list[dict[str, Any]],
    sentinels: dict[str, dict[str, Any]],
    rows_by_cell: dict[str, dict[str, Any]],
) -> None:
    # Keyed by group alone (seed identity v2): the prompt carries no seed.
    grouped: dict[str, list[tuple[str, str]]] = {}
    for take in planned_takes:
        group = take.get("promptEquivalenceGroup")
        if not isinstance(group, str):
            continue
        cell_id = str(take["cellID"])
        sentinel = sentinels[cell_id]
        digest = sentinel.get("resolvedPromptAssemblyDigest")
        if (
            sentinel.get("promptDigestScope") != "resolved"
            or not isinstance(digest, str)
            or re.fullmatch(r"[0-9a-f]{64}", digest) is None
        ):
            raise PublicationError(f"language cell {cell_id} lacks a resolved prompt digest")
        notes = rows_by_cell[cell_id].get("notes")
        engine_digest = notes.get("resolvedPromptAssemblyDigest") if isinstance(notes, dict) else None
        if engine_digest is not None and engine_digest != digest:
            raise PublicationError(f"language cell {cell_id} prompt digest disagrees across layers")
        if uint64_value(take.get("seed")) is None:
            raise PublicationError(f"language cell {cell_id} prompt group lacks a seed")
        grouped.setdefault(group, []).append((cell_id, digest))
    for group, members in grouped.items():
        if len(members) < 2 or len({digest for _, digest in members}) != 1:
            raise PublicationError(
                f"language prompt-equivalence group {group} is inconsistent"
            )


def sanitized_asr_evidence(
    *,
    cell: dict[str, Any],
    planned_take: dict[str, Any],
    sentinel: dict[str, Any],
    engine_row: dict[str, Any],
    parent_run_id: str,
    reference_script: str,
) -> dict[str, Any]:
    """Return the bounded, non-transcript ASR proof bound to one engine row."""
    cell_id = str(cell.get("id"))
    expected_child_run = planned_take.get("childRunID")
    if expected_child_run != f"{parent_run_id}--{cell_id}":
        raise PublicationError(f"language cell {cell_id} has invalid planned child identity")
    if sentinel.get("runID") != expected_child_run:
        raise PublicationError(f"language cell {cell_id} has the wrong child run ID")
    if sentinel.get("generationID") != engine_row.get("generationID"):
        raise PublicationError(f"language cell {cell_id} ASR evidence belongs to another generation")
    validate_language_sampling_identity(
        cell_id=cell_id,
        planned_take=planned_take,
        sentinel=sentinel,
        engine_row=engine_row,
    )
    verification = sentinel.get("outputVerification")
    if not isinstance(verification, dict):
        raise PublicationError(f"language cell {cell_id} lacks output-verification evidence")
    if (
        verification.get("schemaVersion") != LANGUAGE_OUTPUT_SCHEMA
        or verification.get("algorithmVersion") != LANGUAGE_OUTPUT_ALGORITHM
    ):
        raise PublicationError(f"language cell {cell_id} has unsupported output-verifier evidence")
    expected_language = cell.get("expectedHint")
    if verification.get("expectedLanguage") != expected_language:
        raise PublicationError(f"language cell {cell_id} has the wrong expected ASR language")
    detected_language = verification.get("detectedLanguage")
    if not isinstance(detected_language, str) or not re.fullmatch(r"[a-z][a-z0-9_-]{1,31}", detected_language):
        raise PublicationError(f"language cell {cell_id} has invalid detected-language evidence")
    language_score = finite_number(verification.get("languageMatchScore"))
    word_error_rate = finite_number(verification.get("wordErrorRate"))
    character_error_rate = finite_number(verification.get("characterErrorRate"))
    count_fields: dict[str, int] = {}
    for key in (
        "referenceTokenCount", "hypothesisTokenCount", "referenceCharacterCount",
        "hypothesisCharacterCount", "substitutions", "insertions", "deletions",
        "characterSubstitutions", "characterInsertions", "characterDeletions",
    ):
        value = verification.get(key)
        if isinstance(value, bool) or not isinstance(value, int) or value < 0:
            raise PublicationError(f"language cell {cell_id} has invalid {key}")
        count_fields[key] = value
    raw_boolean_fields = {
        key: verification.get(key) for key in ("languagePass", "accuracyPass", "pass")
    }
    expect_failure = cell.get("expectedOutcome") == "fail"
    if (
        language_score is None or not 0.0 <= language_score <= 1.0
        or (language_score < MIN_LANGUAGE_MATCH_SCORE and not expect_failure)
        or word_error_rate is None or word_error_rate < 0.0
        or character_error_rate is None or character_error_rate < 0.0
        or count_fields["referenceTokenCount"] <= 0
        or count_fields["referenceCharacterCount"] <= 0
    ):
        raise PublicationError(f"language cell {cell_id} has non-finite ASR scores")
    if any(not isinstance(value, bool) for value in raw_boolean_fields.values()):
        raise PublicationError(f"language cell {cell_id} has malformed ASR verdicts")
    boolean_fields: dict[str, bool] = {
        key: value for key, value in raw_boolean_fields.items() if isinstance(value, bool)
    }
    if verification.get("skipReason") is not None:
        raise PublicationError(
            f"language cell {cell_id} failed output verification (skipped: {verification.get('skipReason')})"
        )
    if expect_failure:
        # Negative control, an accuracy control since 2026-09-25 (audit #42):
        # the English-locked verification of a French take must have run and
        # failed on accuracy. Its language check is reported, not required: a
        # locked recognizer largely decides what language it "hears".
        if boolean_fields["pass"] is not False or not single_family_meets_expectation(
            boolean_fields["languagePass"], boolean_fields["accuracyPass"], expect_failure=True,
        ):
            raise PublicationError(f"language cell {cell_id} negative control did not fail verification")
    elif not all(boolean_fields.values()):
        raise PublicationError(f"language cell {cell_id} failed output verification")
    edit_count = sum(count_fields[key] for key in ("substitutions", "insertions", "deletions"))
    if not math.isclose(
        word_error_rate,
        edit_count / count_fields["referenceTokenCount"],
        rel_tol=1e-9,
        abs_tol=1e-12,
    ):
        raise PublicationError(f"language cell {cell_id} WER does not match its edit counts")

    recognition = verification.get("recognition")
    if not isinstance(recognition, dict) or (
        recognition.get("schemaVersion") != ASR_EVIDENCE_SCHEMA
        or recognition.get("algorithmVersion") != ASR_EVIDENCE_ALGORITHM
    ):
        raise PublicationError(f"language cell {cell_id} has unsupported recognition evidence")
    locale = recognition.get("selectedLocaleIdentifier")
    if not isinstance(locale, str) or SAFE_LOCALE.fullmatch(locale) is None:
        raise PublicationError(f"language cell {cell_id} has invalid locale evidence")
    if not locale_matches_expected_language(locale, str(expected_language)):
        raise PublicationError(
            f"language cell {cell_id} locale does not match expected language"
        )
    if (
        recognition.get("expectedLanguage") != expected_language
        or recognition.get("authorizationStatus") != "authorized"
        or recognition.get("recognizerAvailable") is not True
        or recognition.get("supportsOnDeviceRecognition") is not True
        or recognition.get("requiredPassCount") != ASR_REQUIRED_PASS_COUNT
        or recognition.get("evidenceConsistency") is not True
        or recognition.get("consensusStatus") != "consistent"
    ):
        raise PublicationError(f"language cell {cell_id} failed the on-device consensus contract")
    recognition_duration = finite_number(recognition.get("recognitionDurationSeconds"))
    repetitions = recognition.get("repetitions")
    if recognition_duration is None or recognition_duration <= 0 or not isinstance(repetitions, list):
        raise PublicationError(f"language cell {cell_id} has malformed recognition timing")
    if len(repetitions) != ASR_REQUIRED_PASS_COUNT:
        raise PublicationError(f"language cell {cell_id} lacks exactly three recognition passes")
    transcripts: list[str] = []
    pass_duration = 0.0
    for index, repetition in enumerate(repetitions, start=1):
        if not isinstance(repetition, dict):
            raise PublicationError(f"language cell {cell_id} has malformed recognition passes")
        duration = finite_number(repetition.get("recognitionDurationSeconds"))
        segment_start = finite_number(repetition.get("segmentStartSeconds"))
        segment_end = finite_number(repetition.get("segmentEndSeconds"))
        timing_coverage = finite_number(repetition.get("timingCoverageSeconds"))
        average_confidence = finite_number(repetition.get("averageConfidence"))
        minimum_confidence = finite_number(repetition.get("minimumConfidence"))
        transcript = repetition.get("transcript")
        segment_count = repetition.get("segmentCount")
        if (
            repetition.get("passIndex") != index
            or repetition.get("localeIdentifier") != locale
            or repetition.get("authorizationStatus") != "authorized"
            or repetition.get("recognizerAvailable") is not True
            or repetition.get("supportsOnDeviceRecognition") is not True
            or repetition.get("finalResultStatus") != "finalResult"
            or duration is None or duration <= 0
            or not isinstance(transcript, str) or not transcript.strip() or transcript != transcript.strip()
            or isinstance(segment_count, bool)
            or not isinstance(segment_count, int)
            or segment_count <= 0
            or segment_start is None or segment_start < 0
            or segment_end is None or segment_end <= segment_start
            or timing_coverage is None or timing_coverage <= 0
            or not math.isclose(
                timing_coverage, segment_end - segment_start, rel_tol=1e-9, abs_tol=1e-9
            )
            or average_confidence is None or not 0 <= average_confidence <= 1
            or minimum_confidence is None or not 0 <= minimum_confidence <= 1
            or minimum_confidence > average_confidence
            or repetition.get("errorDomain") is not None
            or repetition.get("errorCode") is not None
        ):
            raise PublicationError(f"language cell {cell_id} recognition pass {index} is invalid")
        pass_duration += duration
        transcripts.append(transcript)
    if (
        len(set(transcripts)) != 1
        or recognition.get("transcript") != transcripts[0]
        or verification.get("transcript") != transcripts[0]
        or not math.isclose(recognition_duration, pass_duration, rel_tol=1e-9, abs_tol=1e-9)
    ):
        raise PublicationError(f"language cell {cell_id} recognition consensus is inconsistent")
    word_metrics, character_metrics = recomputed_accuracy(
        reference_script, transcripts[0], str(expected_language), version=LANGUAGE_ACCURACY_METRIC_VERSION,
    )
    recomputed_fields = {
        "referenceTokenCount": word_metrics["referenceCount"],
        "hypothesisTokenCount": word_metrics["hypothesisCount"],
        "referenceCharacterCount": character_metrics["referenceCount"],
        "hypothesisCharacterCount": character_metrics["hypothesisCount"],
        "substitutions": word_metrics["substitutions"],
        "insertions": word_metrics["insertions"],
        "deletions": word_metrics["deletions"],
        "characterSubstitutions": character_metrics["substitutions"],
        "characterInsertions": character_metrics["insertions"],
        "characterDeletions": character_metrics["deletions"],
    }
    if count_fields != recomputed_fields or not math.isclose(
        word_error_rate, word_metrics["errorRate"], rel_tol=1e-9, abs_tol=1e-12
    ) or not math.isclose(
        character_error_rate, character_metrics["errorRate"], rel_tol=1e-9, abs_tol=1e-12
    ):
        raise PublicationError(f"language cell {cell_id} metrics do not match corpus and consensus")
    expected_accuracy_metric = primary_accuracy_metric(
        str(expected_language), version=LANGUAGE_ACCURACY_METRIC_VERSION,
    )
    accuracy_metric = verification.get("accuracyMetric")
    accuracy_threshold = finite_number(verification.get("accuracyThreshold"))
    accuracy_value = finite_number(verification.get("accuracyValue"))
    expected_threshold = MAX_ACCURACY_ERROR_RATE
    # The gated score is recomputed under the current version (v2: the
    # segmentation-aware word rate); the app must report the same value.
    primary_score = primary_accuracy_score(
        word_metrics, character_metrics, str(expected_language), version=LANGUAGE_ACCURACY_METRIC_VERSION,
    )
    segmentation_aware = finite_number(verification.get("segmentationAwareWordErrorRate"))
    if (
        segmentation_aware is None
        or not math.isclose(
            segmentation_aware, float(word_metrics["segmentationAwareErrorRate"]),
            rel_tol=1e-9, abs_tol=1e-12,
        )
        or verification.get("wordBoundaryOnlyEdits") != word_metrics["wordBoundaryOnlyEdits"]
    ):
        raise PublicationError(f"language cell {cell_id} segmentation-aware WER does not match its transcript")
    if (
        verification.get("accuracyMetricVersion") != LANGUAGE_ACCURACY_METRIC_VERSION
        or accuracy_metric != expected_accuracy_metric
        or accuracy_threshold is None
        or not math.isclose(accuracy_threshold, expected_threshold, rel_tol=0, abs_tol=1e-12)
        or accuracy_value is None
        or not math.isclose(accuracy_value, primary_score, rel_tol=1e-9, abs_tol=1e-12)
        or verification.get("accuracyPass") != (primary_score <= expected_threshold)
        or (primary_score > expected_threshold and not expect_failure)
    ):
        raise PublicationError(f"language cell {cell_id} has an invalid primary accuracy gate")
    primary_metrics = character_metrics if expected_accuracy_metric == "characterErrorRate" else word_metrics
    deletion_run = int(primary_metrics["longestDeletionRun"])
    reported_run = verification.get("longestDeletionRun")
    if reported_run is not None and reported_run != deletion_run:
        raise PublicationError(f"language cell {cell_id} deletion run does not match its transcript")
    return {
        "cell": cell_id,
        "generationID": str(engine_row.get("generationID")),
        "expectedLanguage": str(expected_language),
        "detectedLanguage": detected_language,
        "longestDeletionRun": deletion_run,
        "selectedLocaleIdentifier": locale,
        "outputVerifierSchemaVersion": LANGUAGE_OUTPUT_SCHEMA,
        "outputVerifierAlgorithm": LANGUAGE_OUTPUT_ALGORITHM,
        "recognitionSchemaVersion": ASR_EVIDENCE_SCHEMA,
        "recognitionAlgorithm": ASR_EVIDENCE_ALGORITHM,
        "recognitionPassCount": ASR_REQUIRED_PASS_COUNT,
        "recognitionDurationSeconds": recognition_duration,
        "authorizationVerified": True,
        "recognizerAvailable": True,
        "onDeviceRecognition": True,
        "consensusStatus": "consistent",
        "evidenceConsistency": True,
        "languageMatchScore": language_score,
        "wordErrorRate": word_error_rate,
        "characterErrorRate": character_error_rate,
        "accuracyMetric": expected_accuracy_metric,
        "accuracyMetricVersion": LANGUAGE_ACCURACY_METRIC_VERSION,
        "accuracyThreshold": expected_threshold,
        "primaryAccuracyScore": primary_score,
        "segmentationAwareWordErrorRate": float(word_metrics["segmentationAwareErrorRate"]),
        "wordBoundaryOnlyEdits": int(word_metrics["wordBoundaryOnlyEdits"]),
        # Fillers the script does not hold (normalization v2 and later, AQ-02):
        # counted, never erased and never gated.
        "excessFillerCount": int(filler_counts(
            reference_script, transcripts[0], str(expected_language),
            normalization=ACCURACY_METRIC_NORMALIZATIONS[LANGUAGE_ACCURACY_METRIC_VERSION],
        )["excessFillerCount"]),
        **count_fields,
        **boolean_fields,
    }


def language_output_evidence(
    sentinel: dict[str, Any], output_path: Path, cell_id: str
) -> dict[str, Any]:
    output = sentinel.get("outputEvidence")
    if not isinstance(output, dict) or output.get("artifactRelativePath") != "output.wav":
        raise PublicationError(f"language cell {cell_id} lacks bounded output evidence")
    digest = output.get("sha256")
    byte_count = output.get("byteCount")
    duration = finite_number(output.get("durationSeconds"))
    sample_rate = finite_number(output.get("sampleRate"))
    channels = output.get("channelCount")
    frames = output.get("frameCount")
    try:
        stat = output_path.stat()
        with wave.open(str(output_path), "rb") as stream:
            actual_sample_rate = stream.getframerate()
            actual_channels = stream.getnchannels()
            actual_frames = stream.getnframes()
    except (OSError, EOFError, wave.Error) as error:
        raise PublicationError(f"language cell {cell_id} output.wav is unreadable: {error}") from error
    actual_duration = actual_frames / actual_sample_rate if actual_sample_rate > 0 else 0.0
    if (
        not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None
        or isinstance(byte_count, bool) or not isinstance(byte_count, int) or byte_count <= 0
        or duration is None or duration <= 0
        or sample_rate is None or sample_rate <= 0 or not sample_rate.is_integer()
        or isinstance(channels, bool) or not isinstance(channels, int) or channels <= 0
        or isinstance(frames, bool) or not isinstance(frames, int) or frames <= 0
        or not math.isclose(duration, frames / sample_rate, rel_tol=1e-6, abs_tol=1e-6)
        or stat.st_size != byte_count
        or digest_file(output_path) != digest
        or actual_sample_rate != int(sample_rate)
        or actual_channels != channels
        or actual_frames != frames
        or not math.isclose(actual_duration, duration, rel_tol=1e-6, abs_tol=1e-6)
    ):
        raise PublicationError(f"language cell {cell_id} has invalid output metadata")
    return {
        "readableWAV": True,
        "atomicPublish": True,
        "durationSeconds": duration,
        "sampleRate": int(sample_rate),
        "channels": channels,
        "frames": frames,
        "fileDigest": digest,
    }


QC_LANGUAGE_EVIDENCE_SCHEMA = "vocello.qc.language-evidence/1"
QC_RECOGNIZER_KEYS = ("modelID", "runtimeSHA256", "modelIdentitySHA256", "configSHA256")


def load_qc_recognitions(path: Path, *, run_id: str, platform: str) -> dict[str, Any]:
    """The QC v2 language evidence (`qc.py language-bench evidence`), checked for identity and shape only.

    Every recognition is re-qualified and re-scored per cell by
    `sanitized_qc_evidence`; the producer's own verdicts are never read.
    """
    payload = load_json(path)
    if (
        payload.get("schema") != QC_LANGUAGE_EVIDENCE_SCHEMA
        or payload.get("runID") != run_id
        or payload.get("platform") != platform
        or payload.get("generationProcessExited") is not True
        or not isinstance(payload.get("cells"), dict)
    ):
        raise PublicationError("QC v2 recognition evidence does not belong to this run")
    recognizers = payload.get("recognizers")
    if (
        payload.get("recognitionAlgorithm") != QC_ASR_ALGORITHM
        or payload.get("families") != list(QC_RECOGNITION_FAMILIES)
        or not isinstance(recognizers, dict) or set(recognizers) != set(QC_RECOGNITION_FAMILIES)
        or any(
            not isinstance(recognizers[family], dict)
            or not SAFE_QC_MODEL_ID.fullmatch(str(recognizers[family].get("modelID")))
            or not all(is_sha256(recognizers[family].get(key)) for key in QC_RECOGNIZER_KEYS[1:])
            for family in QC_RECOGNITION_FAMILIES
        )
    ):
        raise PublicationError("QC v2 recognition evidence names an unsupported recognizer")
    return payload


def record_detected_language(take: dict[str, Any], family: str, detected: Any) -> None:
    """Publish the language one family detected for the take (audit #42)."""
    if isinstance(detected, str) and re.fullmatch(r"[a-z][a-z0-9-]{1,31}", detected):
        take.setdefault("detectedLanguages", {})[family] = detected


def flag_deletion_run(take: dict[str, Any], run: int, *, family: str, negative_control: bool) -> None:
    """Warn (never fail) when a recognizer deleted a run of consecutive units (audit #84).

    A negative control is expected to fail recognition, so its runs are not
    flagged."""
    if negative_control or run < DELETION_RUN_WARNING_LENGTH:
        return
    take["warnings"] = sorted(set(take.get("warnings", [])) | {f"language.deletion_run:{family}"})


def sanitized_qc_evidence(
    *,
    cell: dict[str, Any],
    engine_row: dict[str, Any],
    entry: dict[str, Any],
    reference_script: str,
    expected_audio_sha256: Any,
    duration_seconds: Any,
    recognizers: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    """Re-qualify, re-score and vote one cell's two QC v2 recognitions (Qwen3-ASR and Whisper large-v3).

    The audio digest must be the digest the engine published (macOS engine row)
    or the sentinel bound (iOS output evidence); each recognition must come from
    the run's one recognizer per family; WER/CER are recomputed from each
    transcript; and the two families must meet the take's declared outcome per
    channel (`lib.language_metrics.qc_take_verdict`: the negative control is a
    language control).
    """
    cell_id = str(cell.get("id"))
    expected_language = str(cell.get("expectedHint"))
    if not is_sha256(expected_audio_sha256):
        raise PublicationError(f"language cell {cell_id} has no published WAV digest to bind recognitions to")
    duration = finite_number(duration_seconds)
    if duration is None or duration <= 0:
        raise PublicationError(f"language cell {cell_id} has no output duration to bind recognitions to")
    if entry.get("generationID") != engine_row.get("generationID") or entry.get("audioSHA256") != expected_audio_sha256:
        raise PublicationError(f"language cell {cell_id} QC v2 recognitions belong to other audio")
    raw_recognitions = entry.get("recognitions")
    for recognition in raw_recognitions if isinstance(raw_recognitions, list) else []:
        family = recognition.get("modelFamily") if isinstance(recognition, dict) else None
        recognizer = recognizers.get(family) if isinstance(family, str) else None
        if recognizer is None or recognition.get("modelID") != recognizer["modelID"] or recognition.get(
            "provenance"
        ) != {key: recognizer[key] for key in QC_RECOGNIZER_KEYS[1:]}:
            raise PublicationError(
                f"language cell {cell_id} QC v2 recognition does not come from the run's recognizer"
            )
    expect_failure = cell.get("expectedOutcome") == "fail"
    verdict = qc_take_verdict(
        raw_recognitions, audio_sha256=expected_audio_sha256, script=reference_script,
        language=expected_language, duration_seconds=duration, expect_failure=expect_failure,
        accuracy_metric_version=LANGUAGE_ACCURACY_METRIC_VERSION,
    )
    if verdict["status"] == "unqualified":
        detail = "; ".join(f"{family}: {', '.join(sorted(set(issues)))}"
                           for family, issues in sorted(verdict["issues"].items()))
        raise PublicationError(f"language cell {cell_id} QC v2 recognition is unqualified: {detail}")
    recognitions = raw_recognitions if isinstance(raw_recognitions, list) else []
    agreement = verdict["consensus"]
    if agreement["outcome"] != "met":
        detail = ", ".join(f"{channel}={agreement['statuses'][channel]}" for channel in agreement["expected"])
        detected = ", ".join(
            f"{family}={recognition.get('detectedLanguage')}" for family, recognition in sorted(
                (item["modelFamily"], item) for item in recognitions)
        )
        raise PublicationError(
            f"language cell {cell_id} QC v2 recognizer families did not agree on "
            + ("the language control's failure" if expect_failure else "a pass")
            + f" per channel: {detail} (detected {detected})"
        )
    families: dict[str, dict[str, Any]] = {}
    for recognition in recognitions:
        family = recognition["modelFamily"]
        scored = verdict["verdicts"][family]
        families[family] = {
            "detectedLanguage": str(recognition.get("detectedLanguage")),
            "languageMatchScore": float(recognition["languageMatchScore"]),
            "wordErrorRate": scored["wordErrorRate"],
            "segmentationAwareWordErrorRate": scored["segmentationAwareWordErrorRate"],
            "wordBoundaryOnlyEdits": int(scored["wordBoundaryOnlyEdits"]),
            "excessFillerCount": int(scored["excessFillerCount"]),
            "characterErrorRate": scored["characterErrorRate"],
            "accuracyMetric": scored["accuracyMetric"],
            "accuracyThreshold": scored["accuracyThreshold"],
            "primaryAccuracyScore": scored["errorRate"],
            "languagePass": scored["languagePass"],
            "accuracyPass": scored["accuracyPass"],
            "longestDeletionRun": int(scored["longestDeletionRun"]),
            "provenance": dict(recognition["provenance"]),
        }
    first = families[QC_RECOGNITION_FAMILIES[0]]
    return {
        "cell": cell_id,
        "generationID": str(engine_row.get("generationID")),
        "expectedLanguage": expected_language,
        "accuracyMetric": first["accuracyMetric"],
        "accuracyThreshold": first["accuracyThreshold"],
        "families": families,
        "consensus": agreement,
        "channelConsensus": dict(agreement["statuses"]),
    }


def qc_take_metrics(evidence: dict[str, Any]) -> dict[str, float]:
    """Each QC family's per-take metrics, `<prefix><Metric>` (`QC_FAMILY_METRIC_PREFIXES`)."""
    metrics: dict[str, float] = {}
    for family, values in evidence["families"].items():
        prefix = QC_FAMILY_METRIC_PREFIXES[family]
        metrics.update({
            f"{prefix}WordErrorRate": values["wordErrorRate"],
            f"{prefix}CharacterErrorRate": values["characterErrorRate"],
            f"{prefix}PrimaryAccuracyScore": values["primaryAccuracyScore"],
            f"{prefix}LanguageMatchScore": values["languageMatchScore"],
            f"{prefix}LanguagePass": 1.0 if values["languagePass"] else 0.0,
            f"{prefix}AccuracyPass": 1.0 if values["accuracyPass"] else 0.0,
            f"{prefix}LongestDeletionRun": float(values["longestDeletionRun"]),
            f"{prefix}SegmentationAwareWordErrorRate": values["segmentationAwareWordErrorRate"],
            f"{prefix}WordBoundaryOnlyEdits": float(values["wordBoundaryOnlyEdits"]),
            f"{prefix}ExcessFillerCount": float(values["excessFillerCount"]),
        })
    return metrics


def language_command(args: argparse.Namespace) -> Path:
    cells = selected_language_cells(args.matrix, args.subset)
    output_verified = args.output_gate == "pass"
    independent_gate = args.output_gate == "independent"
    recognitions_path = getattr(args, "recognitions", None)
    if independent_gate and recognitions_path is None:
        raise PublicationError("--output-gate independent requires --recognitions")
    if recognitions_path is not None and args.output_gate == "not-performed":
        raise PublicationError("--recognitions contradicts --output-gate not-performed")
    content_verified = output_verified or independent_gate
    corpus_scripts = language_corpus_scripts(args.corpus) if content_verified else {}
    if content_verified:
        missing_scripts = sorted({
            str(cell.get("scriptLang")) for cell in cells
            if not cell.get("skipOutputVerification")
            and str(cell.get("scriptLang")) not in corpus_scripts
        })
        if missing_scripts:
            raise PublicationError(
                "language corpus is missing selected scripts: " + ", ".join(missing_scripts)
            )
    expected_ids = [str(cell.get("id")) for cell in cells]
    plan = load_language_plan(args, cells)
    planned_takes = plan.get("takes") if isinstance(plan, dict) else None
    # iOS binds each take through its device sentinel; the macOS lane has none
    # and binds the plan to the engine rows themselves (audit #88).
    ios_plan = planned_takes is not None and args.platform == "ios"
    if args.platform == "macos" and content_verified and planned_takes is None:
        raise PublicationError(
            "macOS language verification requires the immutable run plan that carries "
            "each cell's corpus fixture"
        )
    if planned_takes is not None and getattr(args, "design_fixture_digest", None):
        raise PublicationError(
            "--design-fixture-digest contradicts the run plan's corpus-owned Design fixture"
        )
    rows = [
        row for row in load_engine_rows(args.diagnostics)
        if (row.get("notes") or {}).get("benchRunID") == args.run_id
    ]
    selected: list[dict[str, Any]] = []
    selected_app: list[dict[str, Any]] = []
    sentinels: dict[str, dict[str, Any]] = {}
    selected_sentinel_paths: dict[str, Path] = {}
    if ios_plan and planned_takes is not None:
        by_generation: dict[str, list[dict[str, Any]]] = {}
        for row in rows:
            by_generation.setdefault(str(row.get("generationID")), []).append(row)
        app_rows = [
            row for row in load_app_rows(args.diagnostics)
            if (row.get("notes") or {}).get("benchRunID") == args.run_id
        ] if args.platform == "ios" else []
        app_by_generation: dict[str, list[dict[str, Any]]] = {}
        for row in app_rows:
            app_by_generation.setdefault(str(row.get("generationID")), []).append(row)
        expected_children = {str(take["childRunID"]) for take in planned_takes}
        sentinel_paths: dict[str, list[Path]] = {child: [] for child in expected_children}
        unexpected_children: set[str] = set()
        prefix = f"{args.run_id}--"
        for path in args.diagnostics.rglob("device-diagnostics-done.json"):
            child = path.parent.name
            if child in sentinel_paths:
                sentinel_paths[child].append(path)
            elif child.startswith(prefix):
                unexpected_children.add(child)
        if unexpected_children:
            raise PublicationError(
                "language run has unexpected sentinels: " + ", ".join(sorted(unexpected_children))
            )
        selected_generations: set[str] = set()
        for cell, planned_take in zip(cells, planned_takes):
            cell_id = str(cell["id"])
            child = str(planned_take["childRunID"])
            paths = sentinel_paths[child]
            if len(paths) != 1:
                raise PublicationError(
                    f"language cell {cell_id} has {len(paths)} exact sentinels; expected one"
                )
            sentinel = load_json(paths[0])
            generation_id = sentinel.get("generationID")
            if sentinel.get("runID") != child or not isinstance(generation_id, str):
                raise PublicationError(f"language cell {cell_id} sentinel identity is invalid")
            if generation_id in selected_generations:
                raise PublicationError("language run reuses one generation across multiple cells")
            matches = by_generation.get(generation_id, [])
            if len(matches) != 1:
                raise PublicationError(
                    f"language cell {cell_id} generation has {len(matches)} rows; expected one"
                )
            row = matches[0]
            notes = _as_dict(row.get("notes"))
            if notes.get("benchCell") != cell_id or row.get("mode") != planned_take.get("mode"):
                raise PublicationError(f"language cell {cell_id} telemetry identity is invalid")
            expected_hint = str(cell.get("expectedHint"))
            if notes.get("languageHint") != expected_hint:
                raise PublicationError(f"language cell {cell_id} has the wrong resolved hint")
            if sentinel.get("status") != "ok":
                raise PublicationError(f"language cell {cell_id} sentinel did not complete")
            successful_row(row)
            validate_language_sampling_identity(
                cell_id=cell_id,
                planned_take=planned_take,
                sentinel=sentinel,
                engine_row=row,
            )
            validate_language_mode_fixture_identity(
                cell_id=cell_id,
                planned_take=planned_take,
                sentinel=sentinel,
            )
            if args.platform == "ios":
                app_matches = app_by_generation.get(generation_id, [])
                if len(app_matches) != 1:
                    raise PublicationError(
                        f"language cell {cell_id} generation has {len(app_matches)} app rows; expected one"
                    )
                app_row = app_matches[0]
                validate_language_app_row(
                    app_row, run_id=args.run_id, cell_id=cell_id, planned_take=planned_take
                )
                selected_app.append(app_row)
            selected.append(row)
            sentinels[cell_id] = sentinel
            selected_sentinel_paths[cell_id] = paths[0]
            selected_generations.add(generation_id)
        unexpected_generations = sorted(set(by_generation) - selected_generations)
        if unexpected_generations:
            raise PublicationError(
                "language run has unexpected generations: " + ", ".join(unexpected_generations)
            )
        unexpected_app_generations = sorted(set(app_by_generation) - selected_generations)
        if unexpected_app_generations:
            raise PublicationError(
                "language run has unexpected app generations: "
                + ", ".join(unexpected_app_generations)
            )
    else:
        by_cell: dict[str, list[dict[str, Any]]] = {}
        for row in rows:
            by_cell.setdefault(str((row.get("notes") or {}).get("benchCell")), []).append(row)
        for cell in cells:
            cell_id = str(cell.get("id"))
            matches = by_cell.get(cell_id, [])
            if len(matches) != 1:
                raise PublicationError(f"language cell {cell_id} has {len(matches)} rows; expected one")
            row = matches[0]
            successful_row(row)
            expected_hint = str(cell.get("expectedHint"))
            if (row.get("notes") or {}).get("languageHint") != expected_hint:
                raise PublicationError(f"language cell {cell_id} has the wrong resolved hint")
            selected.append(row)
        unexpected = sorted(set(by_cell) - set(expected_ids))
        if unexpected:
            raise PublicationError(f"language run has unexpected cells: {', '.join(unexpected)}")
        if planned_takes is not None:
            for cell, planned_take, row in zip(cells, planned_takes, selected):
                validate_macos_planned_row(
                    cell_id=str(cell["id"]), planned_take=planned_take, engine_row=row,
                )
    takes = [minimal_take(index, cell_id, row) for index, (cell_id, row) in enumerate(zip(expected_ids, selected), start=1)]
    if not ios_plan:
        # macOS takes follow the immutable plan's seeds (audit #88), bound to
        # every engine row above; a plan-free hint-only run keeps a seed only
        # when it is the cell's tracked seed.
        for index, (cell, row, take) in enumerate(zip(cells, selected, takes)):
            observed = uint64_value((row.get("notes") or {}).get("samplingSeed"))
            if planned_takes is not None:
                take["seed"] = int(planned_takes[index]["seed"])
            elif observed is not None and observed == stable_default_seed(cell):
                take["seed"] = observed
            # The engine's digest of the published WAV (audit #86): macOS
            # language takes now name their audio as iOS takes do.
            wav_digest = (row.get("notes") or {}).get("samplingWAVDigest")
            if is_sha256(wav_digest):
                take["output"]["fileDigest"] = wav_digest
        # The Auto take's own seed leaves no shared audio to compare, so the
        # engine rows' resolved prompt digests prove Auto resolution (BT-05).
        validate_engine_prompt_equivalence(cells, selected)
    if ios_plan and planned_takes is not None:
        validate_prompt_equivalence(
            planned_takes=planned_takes,
            sentinels=sentinels,
            rows_by_cell={str(cell["id"]): row for cell, row in zip(cells, selected)},
        )
        for cell, planned_take, take in zip(cells, planned_takes, takes):
            cell_id = str(cell["id"])
            take["seed"] = int(planned_take["seed"])
            if args.platform == "ios":
                take["layers"] = ["engine", "app"]
                take["layerCompleteness"] = "complete"
            take["output"] = language_output_evidence(
                sentinels[cell_id], selected_sentinel_paths[cell_id].parent / "output.wav", cell_id
            )
    validate_equivalent_outputs(cells, takes)
    asr_evidence: list[dict[str, Any]] = []
    if output_verified:
        if not ios_plan or planned_takes is None:
            raise PublicationError("output verification publication requires an immutable run plan")
        for cell, planned_take, row, take in zip(cells, planned_takes, selected, takes):
            if cell.get("skipOutputVerification"):
                continue
            cell_id = str(cell.get("id"))
            sentinel = sentinels.get(cell_id)
            if not isinstance(sentinel, dict) or sentinel.get("status") != "ok":
                raise PublicationError(f"language cell {cell_id} lacks successful output-verification evidence")
            evidence = sanitized_asr_evidence(
                cell=cell,
                planned_take=planned_take,
                sentinel=sentinel,
                engine_row=row,
                parent_run_id=args.run_id,
                reference_script=corpus_scripts[str(cell["scriptLang"])],
            )
            asr_evidence.append(evidence)
            if cell.get("expectedOutcome") == "fail":
                take["expectedOutcome"] = "fail"
            take["accuracyMetric"] = evidence["accuracyMetric"]
            take["accuracyThreshold"] = evidence["accuracyThreshold"]
            take["metrics"].update({
                "wordErrorRate": evidence["wordErrorRate"],
                "characterErrorRate": evidence["characterErrorRate"],
                "languageMatchScore": evidence["languageMatchScore"],
                "outputLanguagePass": 1.0 if evidence.get("languagePass", True) else 0.0,
                "outputAccuracyPass": 1.0 if evidence.get("accuracyPass", True) else 0.0,
                "referenceTokenCount": float(evidence["referenceTokenCount"]),
                "hypothesisTokenCount": float(evidence["hypothesisTokenCount"]),
                "referenceCharacterCount": float(evidence["referenceCharacterCount"]),
                "hypothesisCharacterCount": float(evidence["hypothesisCharacterCount"]),
                "substitutions": float(evidence["substitutions"]),
                "insertions": float(evidence["insertions"]),
                "deletions": float(evidence["deletions"]),
                "characterSubstitutions": float(evidence["characterSubstitutions"]),
                "characterInsertions": float(evidence["characterInsertions"]),
                "characterDeletions": float(evidence["characterDeletions"]),
                "recognitionPassCount": float(evidence["recognitionPassCount"]),
                "recognitionDurationSeconds": evidence["recognitionDurationSeconds"],
                "primaryAccuracyScore": evidence["primaryAccuracyScore"],
                "accuracyThreshold": evidence["accuracyThreshold"],
                "longestDeletionRun": float(evidence["longestDeletionRun"]),
                "segmentationAwareWordErrorRate": evidence["segmentationAwareWordErrorRate"],
                "wordBoundaryOnlyEdits": float(evidence["wordBoundaryOnlyEdits"]),
                "excessFillerCount": float(evidence["excessFillerCount"]),
            })
            record_detected_language(take, "apple-speech", evidence.get("detectedLanguage"))
            flag_deletion_run(take, evidence["longestDeletionRun"], family="apple-speech",
                              negative_control=cell.get("expectedOutcome") == "fail")
    qc_evidence: list[dict[str, Any]] = []
    qc_recognizers: dict[str, dict[str, Any]] | None = None
    if recognitions_path is not None:
        recognitions = load_qc_recognitions(
            recognitions_path, run_id=args.run_id, platform=args.platform,
        )
        # One recognizer per family for the whole run: every cell's recognitions
        # must name the producer's recognizer identity for its family.
        qc_recognizers = {
            family: {key: recognitions["recognizers"][family][key] for key in QC_RECOGNIZER_KEYS}
            for family in QC_RECOGNITION_FAMILIES
        }
        # Takes are keyed by the take's child run ID (both platforms run a plan);
        # a cell ID is accepted for a plan-free run.
        child_by_cell = {
            str(planned.get("cellID")): str(planned.get("childRunID")) for planned in (planned_takes or [])
        }
        for cell, row, take in zip(cells, selected, takes):
            if cell.get("skipOutputVerification"):
                continue
            cell_id = str(cell.get("id"))
            child = child_by_cell.get(cell_id)
            qc_entry = recognitions["cells"].get(child) if child else None
            if qc_entry is None:
                qc_entry = recognitions["cells"].get(cell_id)
            if qc_entry is None:
                raise PublicationError(f"language cell {cell_id} lacks QC v2 recognition evidence")
            if qc_entry.get("cellID", cell_id) != cell_id:
                raise PublicationError(f"language cell {cell_id} QC v2 recognition names another cell")
            output = take.get("output") or {}
            expected_digest = output.get("fileDigest") or (row.get("notes") or {}).get("samplingWAVDigest")
            evidence = sanitized_qc_evidence(
                cell=cell, engine_row=row, entry=qc_entry,
                reference_script=corpus_scripts[str(cell["scriptLang"])],
                expected_audio_sha256=expected_digest, duration_seconds=output.get("durationSeconds"),
                recognizers=qc_recognizers,
            )
            qc_evidence.append(evidence)
            negative_control = cell.get("expectedOutcome") == "fail"
            if negative_control:
                # The history validator inverts the gate for a negative control:
                # the take is evidence only if its verification failed.
                take["expectedOutcome"] = "fail"
            take.setdefault("accuracyMetric", evidence["accuracyMetric"])
            take.setdefault("accuracyThreshold", evidence["accuracyThreshold"])
            take["metrics"].update(qc_take_metrics(evidence))
            for family, values in sorted(evidence["families"].items()):
                record_detected_language(take, family, values["detectedLanguage"])
                flag_deletion_run(take, values["longestDeletionRun"], family=family,
                                  negative_control=negative_control)
            take["channelConsensus"] = evidence["channelConsensus"]
    families = sorted(
        ({"apple-speech"} if asr_evidence else set()) | (set(QC_RECOGNITION_FAMILIES) if qc_evidence else set())
    )
    # Run-level counts live once in evidence.languageVerification (see
    # record_shell below); per-take metrics carry only that take's verdicts.
    output_cells = [cell for cell in cells if not cell.get("skipOutputVerification")]
    language_verification_counts = {
        "hintCellsPassed": len(cells),
        "hintCellsExpected": len(cells),
        "outputCellsPassed": len(output_cells) if content_verified else 0,
        "outputCellsExpected": len(output_cells) if content_verified else 0,
        "negativeControlsConfirmed": (
            sum(1 for cell in output_cells if cell.get("expectedOutcome") == "fail")
            if content_verified else 0
        ),
    }
    # Language benchmarks are generation benchmarks, not metadata-only checks.
    # New schema-v2 publication therefore binds the same exact schema-v8 raw
    # memory sidecars as UI and engine lanes. iOS is a single process, so its
    # engine sample stream owns app+engine memory even though frontend timing
    # remains correlated through the separate app telemetry row.
    try:
        qualified_memory, memory_run = qualify_memory_rows(
            rows=selected,
            diagnostics=args.diagnostics,
            platform=args.platform,
            require_app_layer=False,
        )
    except MemoryEvidenceError as error:
        raise PublicationError(f"language memory qualification failed: {error}") from error
    apply_memory_qualification(takes, qualified_memory)
    matrix_scope = "focused" if content_verified else "partial"
    started = args.started_at
    finished = args.finished_at or utc_now()
    fixture_digests: dict[str, str] = {}
    if args.platform == "ios" and any(take["mode"] == "design" for take in takes):
        design_digests = {
            str(sentinels.get(cell_id, {}).get("fixtureDigest"))
            for cell_id, take in zip(expected_ids, takes)
            if take["mode"] == "design" and sentinels.get(cell_id, {}).get("fixtureDigest")
        }
        if len(design_digests) != 1:
            raise PublicationError(
                "iOS language design cells must expose one consistent payload fixture digest"
            )
        fixture_digests["design"] = design_digests.pop()
    elif planned_takes is not None:
        # The plan owns the one corpus Design brief (audit #88).
        planned_design = {
            str(planned.get("designInstructionDigest"))
            for planned in planned_takes if planned.get("mode") == "design"
        }
        if len(planned_design) > 1:
            raise PublicationError("language run plan Design cells do not share one corpus brief")
        if planned_design:
            fixture_digests["design"] = planned_design.pop()
    elif getattr(args, "design_fixture_digest", None):
        fixture_digests["design"] = args.design_fixture_digest
    require_fixture_cross_check(takes, fixture_digests, source=f"{args.platform} language runner")
    analysis_profile: dict[str, Any] | None = None
    if asr_evidence or qc_evidence:
        evidence_by_cell = {evidence["cell"]: evidence for evidence in asr_evidence}
        qc_by_cell = {evidence["cell"]: evidence for evidence in qc_evidence}
        analysis_takes: list[dict[str, Any]] = []
        planned_by_cell = {
            str(planned.get("cellID")): planned for planned in (planned_takes or [])
        }
        for cell, take in zip(cells, takes):
            cell_id = str(cell["id"])
            planned = planned_by_cell.get(cell_id, {})
            entry: dict[str, Any] = {
                "cell": cell_id,
                "seed": take.get("seed"),
                "samplingVariation": planned.get("samplingVariation", LANGUAGE_SAMPLING_VARIATION),
                "promptEquivalenceGroup": planned.get("promptEquivalenceGroup"),
                "outputVerificationRequired": not bool(cell.get("skipOutputVerification")),
                "customSpeakerID": planned.get("customSpeakerID"),
                "designInstructionDigest": planned.get("designInstructionDigest"),
            }
            evidence = evidence_by_cell.get(cell_id)
            if evidence is not None:
                entry.update({
                    "expectedLanguage": evidence["expectedLanguage"],
                    "selectedLocaleIdentifier": evidence["selectedLocaleIdentifier"],
                    "accuracyMetricVersion": evidence["accuracyMetricVersion"],
                    "accuracyMetric": evidence["accuracyMetric"],
                    "accuracyThreshold": evidence["accuracyThreshold"],
                    "outputVerifierSchemaVersion": evidence["outputVerifierSchemaVersion"],
                    "outputVerifierAlgorithm": evidence["outputVerifierAlgorithm"],
                    "recognitionSchemaVersion": evidence["recognitionSchemaVersion"],
                    "recognitionAlgorithm": evidence["recognitionAlgorithm"],
                    "requiredPassCount": evidence["recognitionPassCount"],
                })
            qc_cell = qc_by_cell.get(cell_id)
            if qc_cell is not None and qc_recognizers is not None:
                entry["qcRecognition"] = {
                    "algorithm": QC_ASR_ALGORITHM,
                    "families": {
                        family: {"modelID": qc_recognizers[family]["modelID"], "provenance": values["provenance"]}
                        for family, values in sorted(qc_cell["families"].items())
                    },
                    "accuracyMetric": qc_cell["accuracyMetric"],
                    "accuracyThreshold": qc_cell["accuracyThreshold"],
                }
            analysis_takes.append(entry)
        analysis_profile = {
            "contract": "autonomous-language-output-v3" if asr_evidence else QC_OUTPUT_ALGORITHM,
            "seedPolicy": plan.get("seedPolicy") if isinstance(plan, dict) else LANGUAGE_SEED_POLICY,
            "takes": analysis_takes,
        }
        if qc_evidence:
            analysis_profile["families"] = families
    selected_digest_payload: dict[str, Any] = {
        "telemetry": selected,
        "outputVerification": asr_evidence,
        "memorySidecars": memory_run["digestPayload"],
    }
    if selected_app:
        selected_digest_payload["appTelemetry"] = selected_app
    if qc_evidence:
        selected_digest_payload["qcRecognition"] = qc_evidence
    if analysis_profile is not None:
        selected_digest_payload["analysisProfile"] = analysis_profile
    inputs = {"matrixHash": digest_file(args.matrix), "corpusHash": digest_file(args.corpus)}
    if analysis_profile is not None:
        inputs["analysisProfileHash"] = digest_bytes(canonical_bytes(analysis_profile))
    manifest = record_shell(
        kind="language", platform=args.platform, run_id=args.run_id,
        label=args.label or args.run_id, started_at=started, finished_at=finished,
        matrix_scope=matrix_scope, artifact_dir=args.artifact_dir, snapshot=args.snapshot,
        takes=takes, raw_digest=digest_bytes(canonical_bytes(selected_digest_payload)),
        telemetry_schema=max(int(row.get("schemaVersion", 0)) for row in selected),
        qc_algorithm=max(int((row.get("audioQC") or {}).get("algorithmVersion", 1)) for row in selected),
        inputs=inputs,
        hardware=hardware_context(selected),
        hardware_evidence=[
            sentinels[cell_id] for cell_id in expected_ids if cell_id in sentinels
        ] if args.platform == "ios" else None,
        models=exact_models(args.platform, takes),
        crash_delta=crash_delta_from_snapshot(
            args.snapshot,
            expected_scope="macos" if args.platform == "macos" else "ios",
            diagnostics=(getattr(args, "crash_diagnostics", None) or args.diagnostics)
            if args.platform == "ios" else None,
        ),
        executable_paths={"vocello": "build/vocello"} if args.platform == "macos" else {"Vocello": "build/cache/xcode/ios-device/Build/Products/Release-iphoneos/Vocello.app/Vocello"},
        optimization=(
            validated_macos_cli_optimization() if args.platform == "macos"
            else validated_ios_app_optimization()
        ),
        classification=("exploratory" if uses_forced_memory_profile(selected) else None),
        memory_evidence=compact_memory_evidence(memory_run),
        engine_rows=selected,
    )
    language_verification: dict[str, Any] = dict(language_verification_counts)
    if asr_evidence:
        language_verification.update({
            "outputSchemaVersion": LANGUAGE_OUTPUT_SCHEMA,
            "outputAlgorithm": LANGUAGE_OUTPUT_ALGORITHM,
            "recognitionSchemaVersion": ASR_EVIDENCE_SCHEMA,
            "recognitionAlgorithm": ASR_EVIDENCE_ALGORITHM,
            "accuracyMetricVersion": LANGUAGE_ACCURACY_METRIC_VERSION,
            "requiredPassCount": ASR_REQUIRED_PASS_COUNT,
        })
    elif qc_evidence:
        # The two QC v2 families on the Mac (language measurement version 6).
        language_verification.update({
            "outputSchemaVersion": QC_OUTPUT_SCHEMA,
            "outputAlgorithm": QC_OUTPUT_ALGORITHM,
            "recognitionSchemaVersion": QC_RECOGNITION_SCHEMA,
            "recognitionAlgorithm": QC_ASR_ALGORITHM,
            "accuracyMetricVersion": LANGUAGE_ACCURACY_METRIC_VERSION,
            "requiredPassCount": QC_REQUIRED_PASS_COUNT,
        })
    if families:
        language_verification["families"] = families
        # Relabelled (audit #42): what each family's language check observes.
        language_verification["languageCheckKinds"] = {
            family: LANGUAGE_CHECK_KINDS[family] for family in families
        }
    if language_verification_counts["negativeControlsConfirmed"]:
        # The control is an accuracy control (audit #42, 2026-09-25) for Apple
        # Speech alone, and a language control when the QC v2 families vote.
        language_verification["negativeControlKind"] = (
            LANGUAGE_CONTROL_KIND if qc_evidence else NEGATIVE_CONTROL_KIND
        )
    channel_takes = [
        (take["channelConsensus"], take.get("expectedOutcome") == "fail")
        for take in takes if isinstance(take.get("channelConsensus"), dict)
    ]
    if qc_evidence and channel_takes:
        # The two QC v2 families voted every scored take per channel: publish
        # the run's verdict per channel beside the per-take statuses.
        language_verification["channelConsensusAlgorithm"] = QC_CHANNEL_CONSENSUS_ALGORITHM
        language_verification["channelVerdicts"] = run_channel_verdicts(channel_takes, LANGUAGE_CONTROL_KIND)
    if qc_evidence and qc_recognizers is not None:
        language_verification.update({
            "qcRecognitionAlgorithm": QC_ASR_ALGORITHM,
            "qcRecognizers": {
                family: {key: qc_recognizers[family][key]
                         for key in ("modelID", "modelIdentitySHA256", "runtimeSHA256")}
                for family in QC_RECOGNITION_FAMILIES
            },
        })
    manifest["historyRecord"]["evidence"]["languageVerification"] = language_verification
    return write_and_record(
        args.artifact_dir, manifest,
        defer_record=bool(getattr(args, "defer_record", False)),
    )


def telemetry_overhead_command(args: argparse.Namespace) -> Path:
    raise PublicationError(
        "telemetry-overhead is an observer-effect diagnostic and cannot publish "
        "schema-v2 history without memory-complete evidence for the telemetry-off lane"
    )


def _legacy_telemetry_overhead_record(args: argparse.Namespace) -> Path:
    """Retained parser for old local verdict fixtures; not history-publishable."""
    verdict = load_json(args.verdict)
    if verdict.get("status") != "pass" or verdict.get("schemaVersion") != 2:
        raise PublicationError("telemetry-overhead verdict is not successful schema v2 evidence")
    summary = verdict.get("summary")
    if not isinstance(summary, dict) or summary.get("pcmParity") is not True or summary.get("failures"):
        raise PublicationError("telemetry-overhead parity or threshold gate did not pass")
    telemetry_schema = summary.get("telemetrySchemaVersion")
    model_id = summary.get("modelID")
    model_runtime_identity = summary.get("modelRuntimeIdentity")
    if not isinstance(telemetry_schema, int) or telemetry_schema < 8 or model_id != "pro_custom_speed":
        raise PublicationError("telemetry-overhead lacks schema-v8 Custom Speed identity")
    typed_identity = runtime_identity({
        "schemaVersion": telemetry_schema,
        "modelID": model_id,
        "modelRuntimeIdentity": model_runtime_identity,
    }, mode="custom", model_id=model_id)
    results = summary.get("results")
    if not isinstance(results, dict):
        raise PublicationError("telemetry-overhead results are missing")
    expected_pcm_keys = {
        f"r{rotation}-t{measured}"
        for rotation in range(1, 4) for measured in range(1, 3)
    }
    empty_pcm_digest = hashlib.sha256(b"").hexdigest()
    pcm_maps: dict[str, dict[str, str]] = {}
    for mode in ("off", "lightweight", "verbose"):
        pcm = (results.get(mode) or {}).get("pcmSHA256")
        if not isinstance(pcm, dict) or set(pcm) != expected_pcm_keys:
            raise PublicationError(
                f"telemetry-overhead mode {mode} lacks six exact PCM digests"
            )
        normalized = {str(key): str(value) for key, value in pcm.items()}
        if any(
            not re.fullmatch(r"[0-9a-f]{64}", value) or value == empty_pcm_digest
            for value in normalized.values()
        ):
            raise PublicationError(
                f"telemetry-overhead mode {mode} contains empty or invalid PCM evidence"
            )
        pcm_maps[mode] = normalized
    if any(pcm_maps[mode] != pcm_maps["off"] for mode in ("lightweight", "verbose")):
        raise PublicationError("telemetry-overhead PCM digest maps do not have exact parity")
    ordered_samples: list[dict[str, Any]] = []
    for mode in ("off", "lightweight", "verbose"):
        samples = (results.get(mode) or {}).get("samples")
        if not isinstance(samples, list) or len(samples) != 6:
            raise PublicationError(f"telemetry-overhead mode {mode} does not contain six measured takes")
        for sample in samples:
            ordered_samples.append({**sample, "telemetryMode": mode})
    ordered_samples.sort(key=lambda sample: (
        int(sample.get("rotation", 0)),
        int(sample.get("modeOrder", 0)),
        int(sample.get("measuredTake", 0)),
    ))
    contexts = summary.get("machineContext")
    context_by_lane: dict[tuple[int, int, str], dict[str, Any]] = {}
    if isinstance(contexts, list):
        for context in contexts:
            if isinstance(context, dict):
                context_by_lane[(
                    int(context.get("rotation", 0)),
                    int(context.get("order", 0)),
                    str(context.get("mode", "")),
                )] = context
    thermal_rank = {"nominal": 0, "fair": 1, "serious": 2, "critical": 3, "unknown": -1}
    takes: list[dict[str, Any]] = []
    for index, sample in enumerate(ordered_samples, start=1):
        mode = str(sample["telemetryMode"])
        rotation = int(sample["rotation"])
        mode_order = int(sample["modeOrder"])
        measured_take = int(sample["measuredTake"])
        context = context_by_lane.get((rotation, mode_order, mode), {})
        before = _as_dict(context.get("before"))
        after = _as_dict(context.get("after"))
        environment = _as_dict(sample.get("environment"))
        audio_seconds = finite_number(sample.get("audioSeconds"))
        rtf = finite_number(sample.get("rtf"))
        ttfc = finite_number(sample.get("ttfcMS"))
        if audio_seconds is None or audio_seconds <= 0 or rtf is None or rtf <= 0 or ttfc is None or ttfc < 0:
            raise PublicationError(
                f"telemetry-overhead mode {mode} contains empty audio or invalid timing"
            )
        take_metrics = {
            "rtf": rtf,
            "ttfcMS": ttfc,
            "audioSeconds": audio_seconds,
        }
        load = environment.get("loadAverage1Minute")
        if (value := finite_number(load)) is not None:
            take_metrics["loadAverage1M"] = value
        elif isinstance(before.get("loadAverage"), list) and before["loadAverage"] \
                and (value := finite_number(before["loadAverage"][0])) is not None:
            take_metrics["loadAverage1M"] = value
        if (value := finite_number(environment.get("freeStorageBytes"))) is not None:
            take_metrics["freeStorageBytes"] = value
        elif (value := finite_number(before.get("freeStorageBytes"))) is not None:
            take_metrics["freeStorageBytes"] = value
        if (value := finite_number(environment.get("uptimeSeconds"))) is not None:
            take_metrics["uptimeSeconds"] = value
        elif (value := finite_number(before.get("uptimeSeconds"))) is not None:
            take_metrics["uptimeSeconds"] = value
        if isinstance(environment.get("lowPowerModeEnabled"), bool):
            take_metrics["lowPowerMode"] = 1.0 if environment["lowPowerModeEnabled"] else 0.0
        elif isinstance(before.get("lowPowerMode"), bool):
            take_metrics["lowPowerMode"] = 1.0 if before["lowPowerMode"] else 0.0
        thermal_values = [
            str(value).lower() for value in (
                environment.get("thermalState"), before.get("thermalState"), after.get("thermalState")
            )
            if str(value).lower() in thermal_rank
        ]
        take_thermal = max(thermal_values, key=lambda value: thermal_rank[value]) if thermal_values else "unknown"
        takes.append({
                "takeIndex": index,
                "generationID": str(sample.get("generationID")),
                "cell": f"rotation-{rotation}/order-{mode_order}/{mode}/take-{measured_take}",
                "mode": "custom",
                "modelID": "pro_custom_speed",
                "variant": "speed",
                "warmState": "warm",
                "length": "medium",
                "finishReason": "completed",
                "status": "passed",
                "output": {
                    "readableWAV": True,
                    "atomicPublish": True,
                    "durationSeconds": audio_seconds,
                    "fileDigest": pcm_maps[mode][f"r{rotation}-t{measured_take}"],
                },
                "metrics": take_metrics,
                "thermalState": take_thermal,
                "warnings": [],
                **typed_identity,
            })
    overhead_hardware: dict[str, Any] = {}
    if isinstance(contexts, list) and contexts and isinstance(contexts[0], dict):
        before = contexts[0].get("before")
        if isinstance(before, dict):
            load = before.get("loadAverage")
            if isinstance(load, list) and load and (value := finite_number(load[0])) is not None:
                overhead_hardware["loadAverage1M"] = value
            if (value := finite_number(before.get("freeStorageBytes"))) is not None:
                overhead_hardware["freeStorageBytes"] = int(value)
            if (value := finite_number(before.get("uptimeSeconds"))) is not None:
                overhead_hardware["uptimeSeconds"] = value
    manifest = record_shell(
        kind="telemetry-overhead", platform="macos", run_id=str(verdict.get("runID")),
        label=str(verdict.get("runID")), started_at=str(verdict.get("startedAt")),
        finished_at=str(verdict.get("completedAt")), matrix_scope="focused",
        artifact_dir=args.artifact_dir, snapshot=args.snapshot, takes=takes,
        raw_digest=digest_file(args.verdict), telemetry_schema=telemetry_schema,
        qc_algorithm="not-applicable",
        inputs={"matrixHash": digest_bytes(canonical_bytes({
            "seed": summary.get("seed"),
            "modeOrderRotations": summary.get("modeOrderRotations"),
            "warmupTakesPerModePerRotation": summary.get("warmupTakesPerModePerRotation"),
            "measuredWarmTakesPerModePerRotation": summary.get("measuredWarmTakesPerModePerRotation"),
        }))},
        hardware=overhead_hardware,
        models=exact_models("macos", takes),
        crash_delta=crash_delta_from_snapshot(args.snapshot, expected_scope="macos"),
        executable_paths={"vocello": "build/vocello"},
        optimization="-Onone",
        # Every take's ttfcMS is `vocello bench` firstChunkMS (audit #59).
        ttfc_definition=rtf_semantics.TTFC_CLI_SUBMIT_TO_FIRST_CHUNK,
    )
    return write_and_record(args.artifact_dir, manifest)


def _xml_tag(element: ET.Element) -> str:
    return element.tag.rsplit("}", 1)[-1].lower().replace("_", "-")


def _pid_from_text(value: str | None) -> int | None:
    if not value:
        return None
    token = value.strip()
    try:
        return int(token, 0)
    except ValueError:
        pass
    for pattern in (r"\bpid\s*[=:]\s*(\d+)\b", r"\((\d+)\)\s*$"):
        match = re.search(pattern, token, re.IGNORECASE)
        if match:
            return int(match.group(1))
    return None


def _element_pid(element: ET.Element) -> int | None:
    attributes = {
        key.rsplit("}", 1)[-1].lower().replace("_", "-"): value
        for key, value in element.attrib.items()
    }
    for key in ("pid", "process-id", "process-identifier"):
        if (pid := _pid_from_text(attributes.get(key))) is not None:
            return pid
    if _xml_tag(element) in {"pid", "process-id", "process-identifier", "process"}:
        for key in ("fmt", "formatted", "value", "name"):
            if (pid := _pid_from_text(attributes.get(key))) is not None:
                return pid
        return _pid_from_text(element.text)
    return None


def _row_process_pid(row: ET.Element, references: dict[str, int]) -> int | None:
    if (direct := _element_pid(row)) is not None:
        return direct
    observed: set[int] = set()
    for element in row.iter():
        tag = _xml_tag(element)
        if tag not in {"pid", "process-id", "process-identifier", "process"}:
            continue
        if (pid := _element_pid(element)) is not None:
            observed.add(pid)
        reference = element.get("ref")
        if reference in references:
            observed.add(references[reference])
    return next(iter(observed)) if len(observed) == 1 else None


_TRACE_NUMERIC_TAGS = frozenset({
    "sample-time", "weight", "cycle-weight", "start-time", "duration", "event-time",
})
_SIGNPOST_EVENT_TYPES = {"begin": "begin", "end": "end", "event": "point", "point": "point"}


class _TraceTableScan:
    """One streaming pass over one exported xctrace table (audit #100).

    xctrace writes each repeated value once, with an ``id``, and later rows
    point back to it with ``ref``. References always point backwards, so one
    pass that remembers what each ``id`` resolved to can drop every row once it
    is read instead of holding the whole document. Resolved text is kept only
    for signpost tables, where the correlation and interval names live.
    """

    def __init__(
        self,
        *,
        schema: str,
        run_id: str,
        target_pid: int,
        expected_correlations: set[tuple[str, int, str]],
    ) -> None:
        self.schema = schema
        self.run_id = run_id
        self.target_pid = target_pid
        self.expected_correlations = expected_correlations
        self.signposts = "signpost" in schema.lower()
        # Older xctrace exports name the paired-interval table
        # os-signpost-interval; Xcode 27's names it OSSignpostIntervals.
        self.intervals = schema.lower() in {"os-signpost-interval", "ossignpostintervals"}
        self.events = schema.lower() == "os-signpost"
        self.cpu = schema in {"cpu-profile", "time-profile"}
        self.rows = 0
        self.cpu_sample_times_ns: list[float] = []
        self.cpu_weights_ns: list[float] = []
        self.cpu_cycle_weights: list[float] = []
        # (sample time ns, cycle weight) of each target CPU Profiler row with
        # both values, and the target CPU rows missing either (audit #97).
        self.cpu_cycle_samples: list[tuple[float, float]] = []
        self.cpu_unresolved_rows = 0
        self.correlated_rows = 0
        self.observed_correlations: set[tuple[str, int, str]] = set()
        self.event_counts = {"begin": 0, "end": 0, "point": 0}
        # (name, subsystem, start ns, duration ns, correlation or None)
        self.interval_rows: list[tuple[str, str, float, float, tuple[str, int, str] | None]] = []
        self._columns: list[str] = []
        self._text_by_id: dict[str, str] = {}
        self._number_by_id: dict[tuple[str, str], float] = {}
        self._pid_by_id: dict[str, int] = {}

    def _resolved_text(self, element: ET.Element) -> str:
        reference = element.get("ref")
        if reference is not None:
            return self._text_by_id.get(reference, "")
        rendered = element.get("fmt")
        if rendered:
            return rendered
        pieces = [element.text.strip()] if element.text and element.text.strip() else []
        pieces.extend(
            value for child in element if (value := self._resolved_text(child))
        )
        return " ".join(pieces)

    def _number(self, element: ET.Element | None) -> float | None:
        if element is None:
            return None
        reference = element.get("ref")
        if reference is not None:
            return self._number_by_id.get((element.tag.rsplit("}", 1)[-1], reference))
        try:
            return float((element.text or "").strip())
        except ValueError:
            return None

    def _remember(self, element: ET.Element) -> None:
        identifier = element.get("id")
        if not identifier:
            return
        tag = element.tag.rsplit("}", 1)[-1]
        if tag in _TRACE_NUMERIC_TAGS:
            try:
                self._number_by_id[(tag, identifier)] = float((element.text or "").strip())
            except ValueError:
                pass
        if _xml_tag(element) == "process":
            pid = _element_pid(element)
            if pid is None:
                for child in element:
                    if (pid := _element_pid(child)) is not None:
                        break
            if pid is not None:
                self._pid_by_id[identifier] = pid
        if self.signposts:
            self._text_by_id[identifier] = self._resolved_text(element)

    def _column(self, row: ET.Element, mnemonic: str, *tags: str) -> ET.Element | None:
        children = list(row)
        if self._columns and len(children) == len(self._columns) and mnemonic in self._columns:
            return children[self._columns.index(mnemonic)]
        return next(
            (child for child in children if child.tag.rsplit("}", 1)[-1] in tags), None
        )

    def _row(self, row: ET.Element) -> None:
        if _row_process_pid(row, self._pid_by_id) != self.target_pid:
            return
        self.rows += 1
        if self.cpu:
            fields = [("sample-time", self.cpu_sample_times_ns)]
            fields.append(
                ("cycle-weight", self.cpu_cycle_weights)
                if self.schema == "cpu-profile" else ("weight", self.cpu_weights_ns)
            )
            resolved: list[float | None] = []
            for tag, destination in fields:
                element = next(
                    (child for child in row.iter() if child.tag.rsplit("}", 1)[-1] == tag),
                    None,
                )
                value = self._number(element)
                resolved.append(value)
                if value is not None:
                    destination.append(value)
            if any(value is None for value in resolved):
                self.cpu_unresolved_rows += 1
            elif self.schema == "cpu-profile":
                sample_time, cycle_weight = resolved[0], resolved[1]
                if sample_time is not None and cycle_weight is not None:
                    self.cpu_cycle_samples.append((sample_time, cycle_weight))
        if not self.signposts:
            return
        serialized = self._resolved_text(row)
        correlation: tuple[str, int, str] | None = None
        generation = re.search(r"\bgenerationID=\s*([A-Za-z0-9._-]+)", serialized)
        take_index = re.search(r"\btakeIndex=\s*([1-9][0-9]*)", serialized)
        cell = re.search(r"\bcell=\s*([^\s<]+)", serialized)
        run = re.search(r"\brunID=\s*([A-Za-z0-9._-]+)", serialized)
        if (
            run is not None
            and run.group(1) == self.run_id
            and generation is not None
            and take_index is not None
            and cell is not None
        ):
            candidate = (generation.group(1), int(take_index.group(1)), cell.group(1))
            if candidate in self.expected_correlations:
                correlation = candidate
                self.correlated_rows += 1
                self.observed_correlations.add(candidate)
        if self.events:
            event = self._column(row, "event-type", "event-type")
            kind = _SIGNPOST_EVENT_TYPES.get(
                self._resolved_text(event).strip().lower() if event is not None else ""
            )
            if kind:
                self.event_counts[kind] += 1
        if self.intervals:
            # Columns by the export's own schema mnemonics; by value type only
            # when a row does not line up with its schema.
            start = self._number(self._column(row, "start", "start-time"))
            duration = self._number(self._column(row, "duration", "duration"))
            name_element = self._column(row, "name", "signpost-name", "name", "string")
            subsystem_element = self._column(row, "subsystem", "subsystem")
            if start is not None and duration is not None and name_element is not None:
                self.interval_rows.append((
                    self._resolved_text(name_element).strip(),
                    self._resolved_text(subsystem_element).strip()
                    if subsystem_element is not None else "",
                    start,
                    duration,
                    correlation,
                ))

    def scan(self, path: Path) -> None:
        parents: list[ET.Element] = []
        for event, element in ET.iterparse(path, events=("start", "end")):
            if event == "start":
                parents.append(element)
                continue
            parents.pop()
            tag = element.tag.rsplit("}", 1)[-1]
            if tag == "schema":
                self._columns = [
                    (column.findtext("mnemonic") or "").strip()
                    for column in element if column.tag.rsplit("}", 1)[-1] == "col"
                ]
            if tag == "row":
                self._row(element)
                # Drop the finished row; every id it defined is remembered.
                element.clear()
                if parents:
                    parents[-1].remove(element)
            else:
                self._remember(element)


def _toc_recorded_duration_seconds(toc: ET.ElementTree[Any]) -> float | None:
    """The trace's own recorded duration from its table of contents, not the
    requested time limit (audit #96)."""
    root = toc.getroot()
    if root is None:
        return None
    for summary in root.iter():
        if summary.tag.rsplit("}", 1)[-1].lower() != "summary":
            continue
        for child in summary:
            if child.tag.rsplit("}", 1)[-1].lower() != "duration":
                continue
            try:
                value = float((child.text or "").strip())
            except ValueError:
                return None
            return round(value, 3) if math.isfinite(value) and value > 0 else None
    return None


def extract_trace_data_summary(
    trace: Path,
    schemas: Iterable[str],
    *,
    run_id: str,
    target_pid: int,
    expected_correlations: set[tuple[str, int, str]],
    take_expectations: dict[tuple[str, int, str], dict[str, Any]] | None = None,
    require_complete_intervals: bool = False,
    require_cpu_samples: bool = True,
    forbid_cpu_samples: bool | None = None,
) -> dict[str, Any]:
    """`require_cpu_samples` is False for profile kinds that do not require a
    CPU sampler (`witness` and `metal`); `forbid_cpu_samples` defaults to
    `not require_cpu_samples` (witness) and is explicitly False for `metal` so
    ancillary CPU samples in a Metal System Trace never trip the witness guard.

    The CPU sampler table is CPU Profiler's cpu-profile (cycle weights) or Time
    Profiler's time-profile (sampled-time weights, the Mac lane since
    2026-09-26). Time Profiler's raw time-sample table is not read: its timer
    samples are the time-profile rows, without their weight."""
    relevant = sorted({
        schema for schema in schemas
        if re.fullmatch(r"[A-Za-z0-9._-]+", schema)
        and any(token in schema.lower() for token in (
            "cpu-profile", "time-profile", "signpost", "allocation", "vm", "energy", "gpu", "metal", "wakeup",
        ))
    })
    if not relevant:
        raise PublicationError("xctrace table-of-contents exposes no performance-data schema")

    rows_by_schema: dict[str, int] = {}
    cpu_weights_ns: list[float] = []
    cpu_cycle_weights: list[float] = []
    cpu_sample_times_ns: list[float] = []
    cpu_cycle_samples: list[tuple[float, float]] = []
    cpu_unresolved_rows = 0
    signpost_events = 0
    correlated_signposts = 0
    observed_correlations: set[tuple[str, int, str]] = set()
    event_counts = {"begin": 0, "end": 0, "point": 0}
    interval_count = 0
    engine_intervals: list[trace_intervals.Interval] = []
    correlated_intervals: dict[tuple[str, int, str], list[tuple[str, trace_intervals.Interval]]] = {}
    for schema in relevant:
        descriptor, temporary = tempfile.mkstemp(prefix="vocello-xctrace-", suffix=".xml")
        os.close(descriptor)
        try:
            completed = subprocess.run(
                [
                    "xcrun", "xctrace", "export", "--input", str(trace),
                    "--xpath", f'/trace-toc/run[@number="1"]/data/table[@schema="{schema}"]',
                    "--output", temporary,
                ],
                text=True,
                capture_output=True,
                check=False,
            )
            if completed.returncode:
                detail = completed.stderr.strip() or completed.stdout.strip() or "unknown export failure"
                raise PublicationError(f"could not export xctrace schema {schema}: {detail}")
            scan = _TraceTableScan(
                schema=schema, run_id=run_id, target_pid=target_pid,
                expected_correlations=expected_correlations,
            )
            try:
                scan.scan(Path(temporary))
            except (OSError, ET.ParseError) as error:
                raise PublicationError(f"xctrace schema {schema} exported invalid XML") from error
            rows_by_schema[schema] = scan.rows
            cpu_sample_times_ns.extend(scan.cpu_sample_times_ns)
            cpu_weights_ns.extend(scan.cpu_weights_ns)
            cpu_cycle_weights.extend(scan.cpu_cycle_weights)
            cpu_cycle_samples.extend(scan.cpu_cycle_samples)
            cpu_unresolved_rows += scan.cpu_unresolved_rows
            if scan.signposts:
                signpost_events += scan.rows
                correlated_signposts += scan.correlated_rows
                observed_correlations |= scan.observed_correlations
            for kind, count in scan.event_counts.items():
                event_counts[kind] += count
            if scan.intervals:
                interval_count += scan.rows
            for name, subsystem, start, duration, correlation in scan.interval_rows:
                interval = trace_intervals.Interval(name, start, duration)
                if correlation is not None:
                    correlated_intervals.setdefault(correlation, []).append((name, interval))
                if trace_intervals.is_engine_interval(name, subsystem):
                    engine_intervals.append(interval)
        finally:
            Path(temporary).unlink(missing_ok=True)

    captured_rows = sum(rows_by_schema.values())
    if captured_rows == 0:
        raise PublicationError("xctrace exported no performance data rows")
    if forbid_cpu_samples is None:
        forbid_cpu_samples = not require_cpu_samples
    if require_cpu_samples:
        if not ({"cpu-profile", "time-profile"} & set(relevant)):
            raise PublicationError("trace lacks an exportable CPU Profiler or Time Profiler table")
        if not cpu_sample_times_ns:
            raise PublicationError("CPU profile trace contains no target-process samples")
    elif forbid_cpu_samples and cpu_sample_times_ns:
        raise PublicationError("a witness profile records no CPU sampler, but its trace has CPU samples")
    correlation_fields_verified = correlated_signposts > 0
    if signpost_events == 0 or not correlation_fields_verified:
        raise PublicationError("trace lacks a run/generation/take/cell-correlated signpost")
    missing_correlations = expected_correlations - observed_correlations
    if missing_correlations:
        raise PublicationError(
            f"trace lacks exact signpost correlation for {len(missing_correlations)} profiled take(s)"
        )
    summary: dict[str, Any] = {
        "capturedRowsBySchema": rows_by_schema,
        "capturedDataRowCount": captured_rows,
        # Every target-PID row of every signpost table (points, interval rows
        # and arguments), kept under its historical name; the versioned counts
        # below say what the rows were (audit #96).
        "signpostEventCount": signpost_events,
        "correlatedSignpostEventCount": correlated_signposts,
        "correlationFieldsVerified": correlation_fields_verified,
    }
    if require_cpu_samples:
        summary["cpuSampleCount"] = len(cpu_sample_times_ns)
        summary["cpuSampleSpanMS"] = round(
            (max(cpu_sample_times_ns) - min(cpu_sample_times_ns)) / 1_000_000.0, 6
        ) if len(cpu_sample_times_ns) >= 2 else 0.0
        if cpu_weights_ns:
            summary["cpuSampleWeightMS"] = round(sum(cpu_weights_ns) / 1_000_000.0, 6)
        if cpu_cycle_weights:
            summary["cpuCycleWeight"] = int(sum(cpu_cycle_weights))
    if take_expectations is None:
        return summary
    if set(take_expectations) != expected_correlations:
        raise PublicationError("profile take expectations do not match the profiled takes")
    takes, orphans = trace_intervals.interval_statistics(
        correlated=correlated_intervals,
        engine_intervals=engine_intervals,
        expectations=take_expectations,
    )
    incomplete = [take for take in takes if not take["complete"]]
    if require_complete_intervals and incomplete:
        detail = ", ".join(
            f"take {take['takeIndex']} has {take['loopIntervalCount']} of "
            f"{take['expectedLoopIntervalCount']}"
            for take in incomplete
        )
        raise PublicationError(
            f"trace lost decode-loop signpost intervals: {detail}"
        )
    summary.update({
        "signpostSummaryVersion": trace_intervals.SIGNPOST_SUMMARY_VERSION,
        "signpostIntervalCount": interval_count,
        "signpostBeginCount": event_counts["begin"],
        "signpostEndCount": event_counts["end"],
        "signpostPointCount": event_counts["point"],
        "orphanIntervalCount": orphans,
        "intervalStatistics": {
            "version": trace_intervals.INTERVAL_STATISTICS_VERSION,
            "takes": takes,
        },
    })
    if cpu_cycle_samples:
        # Cycles per rusage CPU-second per take, and the rows the sums lost
        # (audit #97). Reports only; an implausible take is warned on.
        summary["cpuPlausibility"] = trace_cpu.cpu_plausibility(
            samples=cpu_cycle_samples,
            unresolved_rows=cpu_unresolved_rows,
            correlated=correlated_intervals,
            expectations=take_expectations,
        )
    return summary


def _memory_trace_export_evidence(rows_by_schema: dict[str, int]) -> dict[str, Any]:
    """Describe target-PID memory rows without confusing TOC labels with data.

    Xcode currently exposes Allocations and VM Tracker as configured tracks even
    when it does not expose their backing data as an exportable table.  A table
    advertised in the trace TOC is exportable, however, and in that case a
    memory profile is only valid when the table contains rows owned by the
    requested PID.  `extract_trace_data_summary` has already applied that PID
    filter, so zero here also covers the wrong-PID-only case.
    """

    allocation_schemas = {
        name: count for name, count in rows_by_schema.items()
        if "allocation" in name.lower()
    }
    vm_schemas = {
        name: count for name, count in rows_by_schema.items()
        if (
            name.lower().startswith("vm")
            or "vm-tracker" in name.lower()
            or "vm_tracker" in name.lower()
            or "virtual-memory" in name.lower()
            or "virtual_memory" in name.lower()
        )
    }
    allocation_rows = sum(allocation_schemas.values())
    vm_rows = sum(vm_schemas.values())
    if allocation_schemas and allocation_rows <= 0:
        raise PublicationError(
            "memory profile exposes Allocations tables but contains no target-PID rows"
        )
    if vm_schemas and vm_rows <= 0:
        raise PublicationError(
            "memory profile exposes VM Tracker tables but contains no target-PID rows"
        )
    return {
        "allocationDataExportStatus": "targetRows" if allocation_schemas else "notExportable",
        "allocationTargetRowCount": allocation_rows,
        "vmTrackerDataExportStatus": "targetRows" if vm_schemas else "notExportable",
        "vmTrackerTargetRowCount": vm_rows,
    }


def require_vm_tracker_auto_snapshot_disabled(trace: Path) -> None:
    """Reject macOS memory traces that can suspend their own telemetry source.

    A standalone VM Tracker instrument added to a Blank trace enables automatic
    snapshots. Those snapshots stop the exact target process, so its in-process
    500 ms sampler cannot observe the interval and correctly reports missed
    deadlines. Apple's Allocations template contains the same Allocations and
    VM Tracker tracks with ``XRVMInstrumentKey_autoSnapshot`` disabled. Inspect
    the captured template rather than trusting the requested template name.
    """

    template = trace / "form.template"
    if not template.is_file():
        raise PublicationError("memory trace is missing its captured Instruments template")
    try:
        with template.open("rb") as stream:
            archive = plistlib.load(stream)
    except (OSError, plistlib.InvalidFileException) as error:
        raise PublicationError("memory trace contains an invalid captured Instruments template") from error
    objects = archive.get("$objects") if isinstance(archive, dict) else None
    if not isinstance(objects, list):
        raise PublicationError("memory trace template is not a keyed Instruments archive")
    key_indexes = {
        index for index, value in enumerate(objects)
        if value == "XRVMInstrumentKey_autoSnapshot"
    }
    observed: list[bool] = []
    for value in objects:
        if not isinstance(value, dict):
            continue
        keys = value.get("NS.keys")
        values = value.get("NS.objects")
        if not isinstance(keys, list) or not isinstance(values, list) or len(keys) != len(values):
            continue
        for key, setting in zip(keys, values, strict=True):
            if not isinstance(key, plistlib.UID) or key.data not in key_indexes:
                continue
            resolved = objects[setting.data] if isinstance(setting, plistlib.UID) else setting
            if not isinstance(resolved, bool):
                raise PublicationError("VM Tracker automatic-snapshot setting is not boolean")
            observed.append(resolved)
    if not observed:
        raise PublicationError("memory trace does not expose the VM Tracker automatic-snapshot setting")
    if any(observed):
        raise PublicationError(
            "VM Tracker automatic snapshots are enabled and can invalidate sampler coverage"
        )


def _build_relative_artifact(path: Path, *, suffix: str, description: str) -> str:
    try:
        relative = path.resolve().relative_to(ROOT.resolve())
    except ValueError as error:
        raise PublicationError(
            f"{description} must remain under the repository's untracked build directory"
        ) from error
    if not relative.parts or relative.parts[0] != "build" or relative.suffix != suffix:
        raise PublicationError(
            f"{description} must be a {suffix} artifact under the repository build directory"
        )
    return relative.as_posix()


def write_trace_summary_artifact(
    args: argparse.Namespace,
    *,
    trace_digest: str,
    original_ephemeral_path: str,
    trace_summary: dict[str, Any],
) -> dict[str, Any]:
    """Freeze compact trace evidence before history publication and retention.

    The platform runner owns deletion.  This function records the intended
    post-publication policy but deliberately leaves the raw bundle untouched;
    therefore a failed manifest or history step always preserves the trace.
    """

    retention_policy = getattr(args, "retention_policy", "summaryOnly")
    if retention_policy not in TRACE_RETENTION_POLICIES:
        raise PublicationError(f"unsupported trace retention policy: {retention_policy!r}")
    profile_kind = getattr(args, "profile_kind", "cpu")
    if retention_policy == "keptByDefault" and profile_kind not in {"memory", "metal"}:
        raise PublicationError("only memory or metal profiles keep their raw trace by default")
    raw_trace_retained = retention_policy in RETAINED_TRACE_POLICIES
    template = Path(args.template).name
    capture_settings = {
        "profileKind": profile_kind,
        "template": template,
        "requestedDurationSeconds": float(args.duration),
        "targetProcess": str(args.target_process),
        "exactPID": True,
    }
    capture_settings_digest = digest_bytes(canonical_bytes(capture_settings))

    configured_summary = getattr(args, "summary_artifact", None)
    summary_path = (
        Path(configured_summary)
        if configured_summary is not None
        else args.trace.with_name(f"{args.trace.stem}-summary.json")
    )
    if not summary_path.is_absolute():
        summary_path = ROOT / summary_path
    try:
        summary_path.resolve().relative_to(args.trace.resolve())
    except ValueError:
        pass
    else:
        raise PublicationError("trace summary artifact must live outside the raw trace bundle")
    summary_reference = _build_relative_artifact(
        summary_path, suffix=".json", description="trace summary artifact"
    )
    summary_payload = {
        "schemaVersion": 1,
        "runID": str(args.run_id),
        "traceDigest": trace_digest,
        "originalEphemeralPath": original_ephemeral_path,
        "retentionPolicy": retention_policy,
        # Intended durable state after successful history publication. The
        # runner retains the raw trace and writes failure metadata if any later
        # validation/publication step fails before this policy is finalized.
        "rawTraceRetained": raw_trace_retained,
        "captureSettings": capture_settings,
        "captureSettingsDigest": capture_settings_digest,
        "validated": True,
        "traceSummary": trace_summary,
    }
    atomic_json(summary_path, summary_payload)
    return {
        "originalEphemeralPath": original_ephemeral_path,
        "summaryArtifact": {
            "path": summary_reference,
            "digest": digest_file(summary_path),
        },
        "rawTraceRetained": raw_trace_retained,
        "retentionPolicy": retention_policy,
        "captureSettings": capture_settings,
        "captureSettingsDigest": capture_settings_digest,
    }


def trace_evidence(
    args: argparse.Namespace,
    *,
    expected_correlations: set[tuple[str, int, str]],
    require_disabled_vm_auto_snapshot: bool = False,
    take_expectations: dict[tuple[str, int, str], dict[str, Any]] | None = None,
    require_complete_intervals: bool = False,
) -> dict[str, Any]:
    if not expected_correlations:
        raise PublicationError("profile publication has no expected take correlation")
    if not args.trace.is_dir():
        raise PublicationError(f"trace is missing: {args.trace}")
    if not args.toc.is_file() or args.toc.stat().st_size == 0:
        raise PublicationError("xctrace table-of-contents export is missing or empty")
    try:
        toc = ET.parse(args.toc)
    except (OSError, ET.ParseError) as error:
        raise PublicationError(f"xctrace table-of-contents is invalid XML: {error}") from error
    artifact_reference = _build_relative_artifact(
        args.trace, suffix=".trace", description="trace"
    )
    table_count = sum(
        element.tag.rsplit("}", 1)[-1].lower() == "table"
        for element in toc.getroot().iter()
    )
    if table_count == 0:
        raise PublicationError("xctrace table-of-contents contains no captured data tables")
    process_entries: list[tuple[str, int | None]] = []
    for element in toc.getroot().iter():
        tag = element.tag.rsplit("}", 1)[-1].lower()
        if tag != "process":
            continue
        attributes = {
            key.rsplit("}", 1)[-1].lower().replace("_", "-"): value
            for key, value in element.attrib.items()
        }
        name = next(
            (attributes[key] for key in ("name", "process-name", "executable", "path") if attributes.get(key)),
            None,
        )
        pid_raw = next(
            (attributes[key] for key in ("pid", "process-id", "process-identifier") if attributes.get(key)),
            None,
        )
        if name is None:
            for child in element:
                child_tag = child.tag.rsplit("}", 1)[-1].lower().replace("_", "-")
                if child_tag in {"name", "process-name", "executable", "path"} and child.text:
                    name = child.text.strip()
                    break
        if pid_raw is None:
            for child in element:
                child_tag = child.tag.rsplit("}", 1)[-1].lower().replace("_", "-")
                if child_tag in {"pid", "process-id", "process-identifier"} and child.text:
                    pid_raw = child.text.strip()
                    break
        pid: int | None = None
        if pid_raw is not None:
            try:
                pid = int(pid_raw, 0)
            except ValueError:
                pid = None
        if name:
            process_entries.append((Path(name).name, pid))
    matching_processes = [entry for entry in process_entries if entry[0] == args.target_process]
    if not matching_processes:
        raise PublicationError(
            f"xctrace table-of-contents does not contain target process {args.target_process!r}"
        )
    requested_pid = getattr(args, "target_pid", None)
    if requested_pid is not None and not any(pid == requested_pid for _, pid in matching_processes):
        raise PublicationError(
            f"xctrace table-of-contents does not contain target PID {requested_pid}"
        )
    if requested_pid is None:
        matching_pids = {pid for _, pid in matching_processes if pid is not None}
        if len(matching_pids) != 1:
            raise PublicationError(
                "xctrace table-of-contents does not resolve the target process to one exact PID"
            )
        target_pid = next(iter(matching_pids))
    else:
        target_pid = requested_pid
    schemas: set[str] = set()
    signpost_schemas: set[str] = set()
    for element in toc.getroot().iter():
        tag = element.tag.rsplit("}", 1)[-1].lower()
        if tag not in {"table", "schema"}:
            continue
        name = next(
            (value for key, value in element.attrib.items() if key.rsplit("}", 1)[-1].lower() in {"schema", "name", "id"}),
            tag,
        )
        # Keep the table's own spelling: the export XPath is case-sensitive
        # (Xcode 27 names its interval table OSSignpostIntervals).
        token = str(name).strip()
        schemas.add(token)
        if "signpost" in token.lower():
            signpost_schemas.add(token)
    profile_kind = getattr(args, "profile_kind", "cpu")
    track_details: dict[str, set[str]] = {}
    for element in toc.getroot().iter():
        if element.tag.rsplit("}", 1)[-1].lower() != "track":
            continue
        name = str(element.attrib.get("name") or "").strip().lower()
        if not name:
            continue
        track_details[name] = {
            str(child.attrib.get("name") or "").strip().lower()
            for child in element.iter()
            if child.tag.rsplit("}", 1)[-1].lower() == "detail"
        }
    if profile_kind == "memory":
        if "allocations" not in track_details:
            raise PublicationError("memory profile lacks the Allocations track")
        if "vm tracker" not in track_details:
            raise PublicationError("memory profile lacks the VM Tracker track")
        if "allocations list" not in track_details["allocations"]:
            raise PublicationError("memory profile lacks the Allocations List detail")
        if "regions map" not in track_details["vm tracker"]:
            raise PublicationError("memory profile lacks the VM Tracker Regions Map detail")
        if require_disabled_vm_auto_snapshot:
            require_vm_tracker_auto_snapshot_disabled(args.trace)
    elif profile_kind == "metal":
        has_metal_track = any("metal" in name or "gpu" in name for name in track_details)
        has_metal_schema = any("metal" in token.lower() or "gpu" in token.lower() for token in schemas)
        if not has_metal_track and not has_metal_schema:
            raise PublicationError("metal profile lacks Metal System Trace tracks or schemas")
    extracted = extract_trace_data_summary(
        args.trace,
        schemas,
        run_id=str(args.run_id),
        target_pid=target_pid,
        expected_correlations=expected_correlations,
        take_expectations=take_expectations,
        require_complete_intervals=require_complete_intervals,
        require_cpu_samples=profile_kind not in {"witness", "metal"},
        forbid_cpu_samples=profile_kind == "witness",
    )
    if profile_kind == "witness" and "signpostSummaryVersion" not in extracted:
        raise PublicationError("a witness profile publishes per-take signpost interval statistics")
    if "signpostSummaryVersion" in extracted:
        recorded = _toc_recorded_duration_seconds(toc)
        if recorded is not None:
            extracted["recordedDurationSeconds"] = recorded
    if profile_kind == "memory":
        allocation_files = list(args.trace.glob(f"Trace*.run/event_data_{target_pid}.oa"))
        allocation_target_bytes = sum(
            path.stat().st_size for path in allocation_files if path.is_file()
        )
        if allocation_target_bytes <= 0:
            raise PublicationError("memory profile contains no exact-PID allocation event data")
        exported_memory = _memory_trace_export_evidence(extracted["capturedRowsBySchema"])
        extracted = {
            **extracted,
            "memoryTraceEvidenceVersion": 2,
            "allocationTargetDataBytes": allocation_target_bytes,
            # These are deliberately named as TOC-presence facts.  They do not
            # claim that xctrace exported target-process rows.
            "allocationTrackPresent": True,
            "allocationListPresent": True,
            "vmTrackerTrackPresent": True,
            "vmTrackerRegionMapPresent": True,
            **exported_memory,
        }
    trace_digest = digest_bytes(canonical_bytes([
        [path.relative_to(args.trace).as_posix(), digest_file(path)]
        for path in sorted(args.trace.rglob("*")) if path.is_file()
    ]))
    summary = {
        "artifact": artifact_reference,
        "tocDigest": digest_file(args.toc),
        "tableCount": table_count,
        "schemaCount": len(schemas),
        "signpostSchemaCount": len(signpost_schemas),
        "processCount": len(set(process_entries)),
        "targetProcess": args.target_process,
        "targetPIDVerified": True,
        **extracted,
    }
    retention = write_trace_summary_artifact(
        args,
        trace_digest=trace_digest,
        original_ephemeral_path=artifact_reference,
        trace_summary=summary,
    )
    return {
        "digest": trace_digest,
        "template": Path(args.template).name,
        "durationSeconds": float(args.duration),
        "validated": True,
        "summary": summary,
        **retention,
    }


def _profile_correlations(args: argparse.Namespace, *, ios: bool) -> set[tuple[str, int, str]]:
    if ios:
        sentinel = load_json(args.sentinel)
        if sentinel.get("runID") != args.run_id:
            raise PublicationError("iOS profile sentinel lacks exact signpost identity")
        try:
            takes = _ios_sentinel_takes(sentinel)
        except PublicationError as error:
            raise PublicationError("iOS profile sentinel lacks exact signpost identity") from error
        expected_ios = {
            (str(take["generationID"]), int(take["takeIndex"]), str(take["cell"]))
            for take in takes
        }
        if len(expected_ios) != len(takes):
            raise PublicationError("iOS profile correlations are not unique")
        return expected_ios

    results = load_json(args.results)
    takes = results.get("takes")
    if results.get("runID") != args.run_id or not isinstance(takes, list) or not takes:
        raise PublicationError("profile bench results lack exact signpost identity")
    expected: set[tuple[str, int, str]] = set()
    for index, take in enumerate(takes, start=1):
        if not isinstance(take, dict) or take.get("takeIndex") != index:
            raise PublicationError("profile bench take indices are not exact")
        generation_id = take.get("generationID")
        cell = take.get("cell")
        if not isinstance(generation_id, str) or not generation_id or not isinstance(cell, str) or not cell:
            raise PublicationError("profile bench take lacks generation or cell identity")
        expected.add((generation_id, index, cell))
    if len(expected) != len(takes):
        raise PublicationError("profile bench correlations are not unique")
    return expected


def _profile_take_expectations(
    args: argparse.Namespace, correlations: set[tuple[str, int, str]],
) -> dict[tuple[str, int, str], dict[str, Any]]:
    """Each profiled take's generated tokens, end reason and JSONL timings,
    from its own engine row. The tokens and the end reason size the interval
    completeness check: an EOS take ran tokens + 1 decode steps, a take that
    hit the token cap (a QC warning, still published) ran tokens. The timings
    are the witness the trace sums are compared with."""
    ordered = sorted(correlations, key=lambda correlation: correlation[1])
    rows = rows_by_generation(
        load_engine_rows(args.diagnostics), [correlation[0] for correlation in ordered]
    )
    expectations: dict[tuple[str, int, str], dict[str, Any]] = {}
    for correlation, row in zip(ordered, rows):
        timings = _as_dict(row.get("timingsMS"))
        derived = _as_dict(row.get("derivedMetrics"))
        tokens = timings.get("qwen_generated_code_count", derived.get("generatedTokenCount"))
        if isinstance(tokens, bool) or not isinstance(tokens, int) or tokens < 1:
            raise PublicationError(
                f"generation {correlation[0]} has no generated-token count to size its "
                "signpost completeness check"
            )
        notes = _as_dict(row.get("notes"))
        end_reason = notes.get("generation_end_reason")
        if not isinstance(end_reason, str) or (
            end_reason not in trace_intervals.LOOP_STEPS_BEYOND_TOKENS
        ):
            raise PublicationError(
                f"generation {correlation[0]} records no eos or token_cap end reason to size "
                "its signpost completeness check"
            )
        summary = _as_dict(row.get("summary"))
        resources = _as_dict(summary.get("processResourceUsage"))
        user_cpu_ms = finite_number(resources.get("userCPUTimeMS"))
        system_cpu_ms = finite_number(resources.get("systemCPUTimeMS"))
        expectations[correlation] = {
            "generatedTokens": tokens, "endReason": end_reason, "timingsMS": timings,
            # The take's rusage CPU time, for the cycle plausibility (audit #97).
            "cpuSeconds": (
                (user_cpu_ms + system_cpu_ms) / 1_000.0
                if user_cpu_ms is not None and system_cpu_ms is not None else None
            ),
        }
    return expectations


def profile_command(args: argparse.Namespace) -> Path:
    correlations = _profile_correlations(args, ios=False)
    trace = trace_evidence(
        args,
        expected_correlations=correlations,
        require_disabled_vm_auto_snapshot=args.profile_kind == "memory",
        take_expectations=_profile_take_expectations(args, correlations),
        # A macOS profile publishes its per-take interval statistics only when
        # every take kept 36 decode-loop intervals per step it ran (audit #12).
        require_complete_intervals=True,
    )
    return engine_command(args, kind="instrument-profile", trace=trace)


def ios_profile_command(args: argparse.Namespace) -> Path:
    correlations = _profile_correlations(args, ios=True)
    trace = trace_evidence(
        args,
        expected_correlations=correlations,
        # The iPhone memory profile passes the same VM auto-snapshot guard as
        # the Mac (audit #51).
        require_disabled_vm_auto_snapshot=args.profile_kind == "memory",
        take_expectations=_profile_take_expectations(args, correlations),
        # iPhone traces have dropped intervals under load (34.5-34.75 per step);
        # the take is published with `complete: false` rather than refused.
        require_complete_intervals=False,
    )
    return ios_engine_command(args, kind="instrument-profile", trace=trace)


def prosody_command(args: argparse.Namespace) -> Path:
    result = load_json(args.results)
    if result.get("status") != "pass" or result.get("analysisFailureCount") != 0:
        raise PublicationError("prosody calibration did not pass without analysis failures")
    if int(result.get("goodClipCount", 0)) < 2 or int(result.get("badClipCount", 0)) < 2:
        raise PublicationError("prosody calibration corpus lacks the required good/bad clips")
    profile = load_json(args.profile)
    profile_digest = digest_file(args.profile)
    if result.get("profileDigest") != profile_digest:
        raise PublicationError("prosody result does not identify the published profile")
    thresholds = profile.get("thresholds")
    flag_rates = result.get("flagRates")
    if not isinstance(thresholds, dict) or not isinstance(flag_rates, dict):
        raise PublicationError("prosody calibration lacks threshold or flag-rate evidence")
    metric_sources = {
        "analyzerAlgorithmVersion": result.get(
            "analyzerAlgorithmVersion",
            profile.get("analyzer_algorithm_version", 1),
        ),
        "goodClipCount": result.get("goodClipCount"),
        "badClipCount": result.get("badClipCount"),
        "targetFalsePositiveRate": result.get("targetFalsePositiveRate"),
        "observedFalsePositiveRate": flag_rates.get("false_positive_rate"),
        "observedTruePositiveRate": flag_rates.get("true_positive_rate"),
        "goodFlagRate": flag_rates.get("good_flag_rate"),
        "badFlagRate": flag_rates.get("bad_flag_rate"),
        "monotoneF0StdThresholdHz": thresholds.get("monotone_f0_std_hz"),
        "monotoneTurningPointsThresholdPerSecond": thresholds.get("monotone_turning_points_per_sec"),
        "rushedSyllableRateThresholdHz": thresholds.get("rushed_syllable_rate_hz"),
        "rushedMaximumPauseRatio": thresholds.get("rushed_max_pause_ratio"),
        "flatEnvelopeRoughnessThreshold": thresholds.get("flat_envelope_roughness"),
        "flatRateCVThreshold": thresholds.get("flat_rate_cv"),
        "maximumPauseThresholdSeconds": thresholds.get("pause_max_seconds"),
        "maximumPauseRatioThreshold": thresholds.get("pause_ratio_max"),
    }
    metrics = {key: finite_number(value) for key, value in metric_sources.items()}
    if any(value is None for value in metrics.values()):
        raise PublicationError("prosody calibration contains non-finite aggregate evidence")
    run_id = str(result.get("runID"))
    take = {
        "takeIndex": 1,
        "generationID": f"{run_id}-analysis",
        "cell": "prosody-calibration/corpus",
        "mode": "not-applicable",
        "modelID": "not-applicable",
        "variant": "not-applicable",
        "warmState": "not-applicable",
        "length": "not-applicable",
        "finishReason": "completed",
        "status": "passed",
        "metrics": metrics,
        "warnings": [],
    }
    combined_digest = digest_bytes(canonical_bytes({
        "results": result,
        "profileDigest": profile_digest,
    }))
    manifest = record_shell(
        kind="prosody-calibration", platform="macos", run_id=run_id,
        label=run_id, started_at=str(result.get("startedAt")),
        finished_at=str(result.get("finishedAt")), matrix_scope="focused",
        artifact_dir=args.artifact_dir, snapshot=args.snapshot, takes=[take],
        raw_digest=combined_digest, telemetry_schema="not-applicable", qc_algorithm="not-applicable",
        inputs={
            "corpusHash": str(result.get("corpusDigest")),
            "analysisProfileHash": profile_digest,
        },
        # Calibration analyzes an existing labeled corpus and launches no app or
        # engine process. Its crash delta is therefore explicitly not applicable;
        # the registry's boolean means that this benchmark introduced no target crash.
        crash_delta={"passed": True, "count": 0},
        executable_paths={},
        optimization="not-applicable",
    )
    return write_and_record(args.artifact_dir, manifest)


def verify_hardware_command(args: argparse.Namespace) -> str:
    """Profile ID of the live host when it is the canonical benchmark profile.

    `scripts/ui_test.sh` runs this before a macOS benchmark build so a run on
    any other Mac never produces a record labelled with the canonical profile.
    """
    evidence = None
    if args.platform == "ios":
        if args.diagnostics is None or not args.run_id:
            raise PublicationError(
                "iOS hardware verification requires --diagnostics and --run-id sentinel evidence"
            )
        evidence = ios_run_hardware_evidence(args.diagnostics, args.run_id)
    elif args.diagnostics is not None or args.run_id:
        raise PublicationError("--diagnostics and --run-id apply to --platform ios only")
    return verify_canonical_hardware(args.platform, ios_evidence=evidence)["profileID"]


def add_snapshot(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--snapshot", type=Path, required=True)
    parser.add_argument("--artifact-dir", type=Path, required=True)


def add_engine(parser: argparse.ArgumentParser) -> None:
    add_snapshot(parser)
    parser.add_argument("--platform", choices=("macos", "ios"), required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--results", type=Path, required=True)
    parser.add_argument("--diagnostics", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path)
    parser.add_argument("--label", default="")
    parser.add_argument(
        "--defer-record", action="store_true",
        help="write validated benchmark-evidence.json without updating tracked history",
    )


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    snapshot = subparsers.add_parser("snapshot", help="capture pre-run Git provenance")
    snapshot.add_argument("--output", type=Path, required=True)
    snapshot.add_argument("--crash-scope", choices=("macos", "ios", "none"), required=True)
    snapshot.add_argument("--crash-diagnostics", type=Path)

    engine = subparsers.add_parser("engine", help="publish a vocello bench run")
    add_engine(engine)

    memory = subparsers.add_parser(
        "memory-qualification", help="publish a retained-memory qualification run"
    )
    add_engine(memory)
    memory.add_argument("--memory-observations", action="store_true")

    ios_engine = subparsers.add_parser("ios-engine", help="publish one physical-iPhone headless run")
    add_snapshot(ios_engine)
    ios_engine.add_argument("--run-id", required=True)
    ios_engine.add_argument("--sentinel", type=Path, required=True)
    ios_engine.add_argument("--diagnostics", type=Path, required=True)
    ios_engine.add_argument("--crash-diagnostics", type=Path)
    ios_engine.add_argument("--label", default="")
    ios_engine.add_argument("--defer-record", action="store_true")
    ios_engine.add_argument("--floor-probe", choices=("iphone15", "iphone15pro", "iphone17pro"))
    ios_engine.add_argument("--audio-only", action="store_true")
    activity = ios_engine.add_mutually_exclusive_group()
    activity.add_argument("--observe", choices=("parity", "feedback", "counters"))
    activity.add_argument("--endurance", action="store_true")
    ios_engine.add_argument("--memory-observations", action="store_true")
    expected = ios_engine.add_mutually_exclusive_group()
    expected.add_argument("--expected-memory-profile", choices=("iphone14pro", "iphone15pro"))
    expected.add_argument("--expected-limit-mb", type=int)

    language = subparsers.add_parser("language", help="publish a gated language matrix")
    add_snapshot(language)
    language.add_argument("--platform", choices=("macos", "ios"), required=True)
    language.add_argument("--run-id", required=True)
    language.add_argument("--diagnostics", type=Path, required=True)
    language.add_argument("--crash-diagnostics", type=Path)
    language.add_argument("--matrix", type=Path, required=True)
    language.add_argument("--corpus", type=Path, required=True)
    language.add_argument("--plan", type=Path)
    language.add_argument("--subset", choices=("quick", "full"), required=True)
    language.add_argument(
        "--output-gate", choices=("pass", "independent", "not-performed"), required=True,
        help="pass: in-app Apple Speech verification; independent: the Mac's QC v2 recognizer families only",
    )
    language.add_argument(
        "--recognitions", type=Path,
        help="untracked QC v2 language evidence from `qc.py language-bench evidence` "
             "(required for independent, optional with pass)",
    )
    language.add_argument("--started-at", required=True)
    language.add_argument("--finished-at")
    language.add_argument("--label", default="")
    language.add_argument("--design-fixture-digest")
    language.add_argument("--defer-record", action="store_true")

    overhead = subparsers.add_parser(
        "telemetry-overhead",
        help="reject schema-v2 publication of the local-only rotated parity lane",
    )
    add_snapshot(overhead)
    overhead.add_argument("--verdict", type=Path, required=True)

    profile = subparsers.add_parser("profile", help="publish a validated Instruments capture")
    add_engine(profile)
    profile.add_argument("--trace", type=Path, required=True)
    profile.add_argument("--toc", type=Path, required=True)
    profile.add_argument("--template", required=True)
    profile.add_argument("--duration", type=float, required=True)
    profile.add_argument("--target-process", required=True)
    profile.add_argument("--target-pid", type=int)
    # witness: os_signpost alone (audit #50); metal: Metal System Trace + os_signpost (DW-04).
    profile.add_argument("--profile-kind", choices=("cpu", "memory", "metal", "witness"), default="cpu")
    profile.add_argument(
        "--retention-policy", choices=TRACE_RETENTION_POLICIES,
        default="summaryOnly",
    )
    profile.add_argument("--summary-artifact", type=Path)

    ios_profile = subparsers.add_parser("ios-profile", help="publish a validated physical-iPhone Instruments capture")
    add_snapshot(ios_profile)
    ios_profile.add_argument("--run-id", required=True)
    ios_profile.add_argument("--sentinel", type=Path, required=True)
    ios_profile.add_argument("--diagnostics", type=Path, required=True)
    ios_profile.add_argument("--crash-diagnostics", type=Path)
    ios_profile.add_argument("--label", default="")
    ios_profile.add_argument("--trace", type=Path, required=True)
    ios_profile.add_argument("--toc", type=Path, required=True)
    ios_profile.add_argument("--template", required=True)
    ios_profile.add_argument("--duration", type=float, required=True)
    ios_profile.add_argument("--target-process", required=True)
    ios_profile.add_argument("--target-pid", type=int)
    ios_profile.add_argument("--profile-kind", choices=("cpu", "memory", "metal", "witness"), default="cpu")
    ios_profile.add_argument(
        "--retention-policy", choices=TRACE_RETENTION_POLICIES,
        default="summaryOnly",
    )
    ios_profile.add_argument("--summary-artifact", type=Path)
    ios_profile.add_argument("--defer-record", action="store_true")

    verify = subparsers.add_parser(
        "verify-hardware",
        help="prove the live host is the canonical benchmark profile and print its ID",
    )
    verify.add_argument("--platform", choices=("macos", "ios"), required=True)
    verify.add_argument(
        "--diagnostics", type=Path,
        help="iOS only: diagnostics root holding the run-scoped sentinel manifest",
    )
    verify.add_argument("--run-id", help="iOS only: the run whose sentinel manifest to read")

    expected = subparsers.add_parser(
        "expected-identity",
        help="write the baseline identity a gate bench will have, before building or running it",
    )
    expected.add_argument("--platform", choices=("macos", "ios"), required=True)
    expected.add_argument("--modes", required=True, help="comma list, as passed to vocello bench")
    expected.add_argument("--variants", required=True, help="comma list, as passed to vocello bench")
    expected.add_argument("--lengths", required=True, help="comma list, as passed to vocello bench")
    expected.add_argument("--warm", type=int, required=True)
    expected.add_argument("--seed", type=int, help="the bench's --seed, when it passes one")
    expected.add_argument("--telemetry-mode", default="verbose")
    expected.add_argument("--no-stream", action="store_true")
    expected.add_argument("--output", type=Path, required=True)

    prosody = subparsers.add_parser("prosody", help="publish a successful calibration corpus")
    add_snapshot(prosody)
    prosody.add_argument("--results", type=Path, required=True)
    prosody.add_argument("--profile", type=Path, required=True)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    try:
        if args.command == "snapshot":
            capture_snapshot(args.output, args.crash_scope, args.crash_diagnostics)
            print(args.output)
        elif args.command == "engine":
            print(engine_command(args))
        elif args.command == "memory-qualification":
            print(engine_command(args, kind="memory-qualification"))
        elif args.command == "ios-engine":
            print(ios_engine_command(args))
        elif args.command == "language":
            print(language_command(args))
        elif args.command == "telemetry-overhead":
            print(telemetry_overhead_command(args))
        elif args.command == "profile":
            print(profile_command(args))
        elif args.command == "ios-profile":
            print(ios_profile_command(args))
        elif args.command == "prosody":
            print(prosody_command(args))
        elif args.command == "verify-hardware":
            print(verify_hardware_command(args))
        elif args.command == "expected-identity":
            print(expected_identity_command(args))
        return 0
    except (PublicationError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"benchmark publication: FAIL: {error}", file=sys.stderr)
        if args.command not in {"snapshot", "verify-hardware", "expected-identity"} and "repair:" not in str(error):
            print(f"repair: {shlex.join([sys.executable, str(Path(__file__).resolve()), *sys.argv[1:]])}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
