#!/usr/bin/env python3
"""Bounded cleanup for repository-owned build outputs.

The machine-readable build-output policy owns every normal target.  This
command is deliberately conservative: inventory is the default, cleanup tiers
are explicit, tracked files are never removed, and unresolved evidence is
preserved.
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import fcntl
import fnmatch
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import shutil
import stat
import subprocess
import time
import sys
from typing import Any, Iterable, Iterator


LIB_DIRECTORY = Path(__file__).resolve().parent / "lib"
if str(LIB_DIRECTORY) not in sys.path:
    sys.path.insert(0, str(LIB_DIRECTORY))

from build_artifact_retention import (
    UI_COMPACT_FILENAME,
    analyze_ui_artifacts,
)
from profile_trace_retention import (
    RetentionError,
    failed_profile_payload_candidates,
    profile_capture_time,
    valid_failed_profile_for_compaction,
)
from lib import jsonio  # noqa: E402


REPO_ROOT = Path(__file__).resolve().parents[1]
POLICY_PATH = REPO_ROOT / "config" / "build-output-policy.json"
HISTORY_HELPER = REPO_ROOT / "scripts" / "benchmark_history.py"
DEBUG_MODELS = Path.home() / "Library" / "Application Support" / "QwenVoice-Debug" / "models"
SHIPPED_MODELS = Path.home() / "Library" / "Application Support" / "QwenVoice" / "models"
# The host analysis lock (`hostAnalysisLock`) the retired v1 delivery analysis held;
# the confirmation-cache prune still takes it exclusively before deleting.
HOST_ANALYSIS_LOCK_NAME = "delivery-analysis-supervisor.lock"
CONFIRMATION_ENTRY = "delivery-analysis-cache"
CONFIRMATION_DIRECTORY = "confirmation"
# The one-time removal of the retired v1 audio QC data (`--qc-v1`).
QC_V1_KEY = "qcV1Cleanup"
QC_V1_TARGET_KEYS = {
    "id", "root", "names", "onlyPrefixes", "keep", "keepPrefixes", "keepFiles",
    "keepUntilPresent", "keepCreatedOnOrAfter",
}
CACHE_ALIASES = {
    "macos": "xcode-macos-derived-data",
    "macos-optimized": "xcode-macos-optimized-derived-data",
    "macos-tsan": "xcode-macos-tsan-derived-data",
    "ios": "xcode-ios-device-derived-data",
    "packages": "xcode-source-packages",
    "runtime": "swiftpm-mlx-audio-runtime",
}


# What `--qc-judging-data` removes: a policy entry, and one child of it or the whole entry.
QC_JUDGING_TARGETS: tuple[tuple[str, str | None], ...] = (
    ("qc-cache", "models"),
    ("qc-cache", "runtimes"),
    ("audio-qc-corpora-cache", None),
    ("delivery-analysis-cache", None),
)

# What `--retired-research` may remove: studies of the private store and these two folders of old takes.
RESEARCH_STORE_ENTRY = "qc-private"
RESEARCH_ARCHIVES = "archives"
RESEARCH_ARTIFACTS: tuple[tuple[str, str], ...] = (
    ("artifacts-macos", "quality-screen"),
    ("artifacts-macos", "metal4-audit"),
)
# Never a study: the maintainer's labels and what the QC tools still read.
RESEARCH_PROTECTED = frozenset({
    "batches", "bridge-panels", "confirm", "jobs", "labels", "listener-guides", "manifests", "queues", "runs",
})


class CleanupError(RuntimeError):
    pass


def load_json(path: Path) -> dict[str, Any]:
    return jsonio.load_json(path, error=CleanupError)


def load_policy() -> dict[str, Any]:
    policy = load_json(POLICY_PATH)
    if policy.get("schemaVersion") != 1 or policy.get("buildRoot") != "build":
        raise CleanupError("unsupported build-output policy")
    entries = policy.get("entries")
    if not isinstance(entries, list) or not entries:
        raise CleanupError("build-output policy has no entries")
    seen: set[str] = set()
    for entry in entries:
        if not isinstance(entry, dict):
            raise CleanupError("build-output policy entry must be an object")
        path = entry.get("path")
        if not isinstance(path, str) or not path.startswith("build/"):
            raise CleanupError(f"invalid managed build path: {path!r}")
        resolved = (REPO_ROOT / path).resolve(strict=False)
        try:
            resolved.relative_to((REPO_ROOT / "build").resolve(strict=False))
        except ValueError as error:
            raise CleanupError(f"managed path escapes build/: {path}") from error
        if path in seen:
            raise CleanupError(f"duplicate managed build path: {path}")
        seen.add(path)
    child_retention = policy.get("childRetention")
    ui_retention = child_retention.get("uiResults") if isinstance(child_retention, dict) else None
    profile_retention = child_retention.get("profiles") if isinstance(child_retention, dict) else None
    if not (
        isinstance(child_retention, dict)
        and child_retention.get("schemaVersion") == 1
        and isinstance(ui_retention, dict)
        and ui_retention.get("entry") == "artifacts-ui-tests"
        and ui_retention.get("metadataFilename") == "run.json"
        and ui_retention.get("pinFilename") == "retention-pin.json"
        and {"smoke", "benchmark", "model-download"}.issubset(
            set(ui_retention.get("lanes") or ())
        )
        and isinstance(ui_retention.get("keepPassingPerPlatformLane"), int)
        and ui_retention["keepPassingPerPlatformLane"] >= 1
        and isinstance(ui_retention.get("keepUnresolvedFailuresPerPlatformLane"), int)
        and ui_retention["keepUnresolvedFailuresPerPlatformLane"] >= 1
    ):
        raise CleanupError("build-output policy has no valid child UI retention contract")
    if not (
        isinstance(profile_retention, dict)
        and profile_retention.get("entries") == ["artifacts-macos", "artifacts-ios"]
        and profile_retention.get("markerFilename") == "profile-retention.json"
        and profile_retention.get("pinFilename") == "retention-pin.json"
        and isinstance(profile_retention.get("keepFailedPerPlatformKind"), int)
        and not isinstance(profile_retention.get("keepFailedPerPlatformKind"), bool)
        and profile_retention["keepFailedPerPlatformKind"] >= 1
        and isinstance(profile_retention.get("maximumCompactedDiagnosticBytes"), int)
        and not isinstance(profile_retention.get("maximumCompactedDiagnosticBytes"), bool)
        and isinstance(profile_retention.get("maximumDiagnosticLogBytes"), int)
        and not isinstance(profile_retention.get("maximumDiagnosticLogBytes"), bool)
        and profile_retention["maximumCompactedDiagnosticBytes"]
        >= profile_retention["maximumDiagnosticLogBytes"] >= 1
    ):
        raise CleanupError("build-output policy has no valid profile retention contract")
    # Optional: the v1 audio QC confirmation caches retire with v1 (`--qc-v1`).
    confirmation = child_retention.get("analysisConfirmation")
    idle_hours = confirmation.get("minimumIdleHours") if isinstance(confirmation, dict) else None
    if confirmation is not None and not (
        isinstance(confirmation, dict)
        and confirmation.get("entry") == CONFIRMATION_ENTRY
        and confirmation.get("directory") == CONFIRMATION_DIRECTORY
        and isinstance(idle_hours, int)
        and not isinstance(idle_hours, bool)
        and idle_hours >= 1
        and any(
            isinstance(entry, dict)
            and entry.get("id") == CONFIRMATION_ENTRY
            and entry.get("class") == "cache"
            for entry in entries
        )
    ):
        raise CleanupError("build-output policy has no valid confirmation cache retention contract")
    heavy_preflight = policy.get("heavyLanePreflight")
    if not (
        isinstance(heavy_preflight, dict)
        and heavy_preflight.get("schemaVersion") == 1
        and isinstance(heavy_preflight.get("lanes"), dict)
        and heavy_preflight["lanes"]
    ):
        raise CleanupError("build-output policy has no valid heavy-lane preflight contract")
    entry_ids = {entry.get("id") for entry in entries}
    if not set(CACHE_ALIASES.values()) <= entry_ids:
        raise CleanupError("build-output policy is missing a selectable cache entry")
    return policy


def allocated_bytes(path: Path) -> int:
    if not path.exists() and not path.is_symlink():
        return 0
    try:
        if path.is_symlink() or path.is_file():
            return path.lstat().st_blocks * 512
    except FileNotFoundError:
        return 0
    total = 0
    for parent, directories, files in os.walk(path, followlinks=False):
        parent_path = Path(parent)
        kept: list[str] = []
        for name in directories:
            child = parent_path / name
            try:
                if child.is_symlink():
                    total += child.lstat().st_blocks * 512
                else:
                    kept.append(name)
            except FileNotFoundError:
                continue
        directories[:] = kept
        for name in files:
            try:
                total += (parent_path / name).lstat().st_blocks * 512
            except FileNotFoundError:
                continue
    return total


def human_bytes(value: int) -> str:
    units = ("B", "KiB", "MiB", "GiB", "TiB")
    amount = float(value)
    index = 0
    while amount >= 1024 and index < len(units) - 1:
        amount /= 1024
        index += 1
    return f"{amount:.0f}{units[index]}" if index == 0 else f"{amount:.2f}{units[index]}"


canonical_digest = jsonio.sha256_json


file_digest = jsonio.sha256_file


def trace_digest(trace: Path) -> str:
    rows = [
        [path.relative_to(trace).as_posix(), file_digest(path)]
        for path in sorted(trace.rglob("*"))
        if path.is_file() and not path.is_symlink()
    ]
    return canonical_digest(rows)


atomic_json = jsonio.atomic_json


def tracked_paths_below(path: Path) -> list[str]:
    try:
        relative = path.relative_to(REPO_ROOT).as_posix()
    except ValueError:
        return []
    result = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "ls-files", "-z", "--", relative],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return [part.decode("utf-8", "replace") for part in result.stdout.split(b"\0") if part]


def assert_repository_target(path: Path, *, allow_build_root: bool = False) -> None:
    root = REPO_ROOT.resolve()
    build = (REPO_ROOT / "build").resolve(strict=False)
    absolute = Path(os.path.abspath(path))
    if REPO_ROOT.is_symlink() or not REPO_ROOT.is_dir():
        raise CleanupError("repository root must be a real directory")
    try:
        absolute.relative_to(build)
    except ValueError as error:
        raise CleanupError(f"cleanup target escapes repository build root: {absolute}") from error
    if absolute == build and not allow_build_root:
        raise CleanupError("build root removal requires the explicit clobber path")
    current = REPO_ROOT
    for component in absolute.relative_to(REPO_ROOT).parts[:-1]:
        current /= component
        if current.is_symlink():
            raise CleanupError(f"cleanup target crosses a symlink: {current}")
    tracked = tracked_paths_below(absolute)
    if tracked:
        raise CleanupError(
            "refusing cleanup target containing tracked files: " + ", ".join(tracked[:5])
        )
    try:
        absolute.parent.resolve(strict=False).relative_to(root)
    except ValueError as error:
        raise CleanupError(f"cleanup target parent escapes repository: {absolute}") from error


class Cleaner:
    def __init__(self, *, dry_run: bool) -> None:
        self.dry_run = dry_run
        self.planned = 0

    def remove(self, path: Path, *, allow_build_root: bool = False, reason: str = "policy") -> None:
        if not path.exists() and not path.is_symlink():
            return
        assert_repository_target(path, allow_build_root=allow_build_root)
        size = allocated_bytes(path)
        self.planned += size
        verb = "would-remove" if self.dry_run else "removed"
        print(f"{verb}: bytes={size} human={human_bytes(size)} path={path} reason={reason}")
        if self.dry_run:
            return
        if path.is_symlink() or path.is_file():
            path.unlink()
        else:
            shutil.rmtree(path)


def policy_entries(policy: dict[str, Any], *, cleanup: str | None = None) -> list[dict[str, Any]]:
    result = [entry for entry in policy["entries"] if isinstance(entry, dict)]
    if cleanup is not None:
        result = [entry for entry in result if entry.get("cleanup") == cleanup]
    return result


def managed_path(entry: dict[str, Any]) -> Path:
    return REPO_ROOT / str(entry["path"])


def flatten_strings(value: Any) -> Iterable[str]:
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for child in value.values():
            yield from flatten_strings(child)
    elif isinstance(value, list):
        for child in value:
            yield from flatten_strings(child)


def matching_external_derived_data(policy: dict[str, Any]) -> list[Path]:
    external = policy.get("externalXcodeDerivedData") or {}
    root = Path(os.path.expanduser(str(external.get("path", ""))))
    if not root.is_dir():
        return []
    exact_paths = {
        str((REPO_ROOT / "QwenVoice.xcodeproj").resolve()),
        str(REPO_ROOT.resolve()),
    }
    matches: list[Path] = []
    for candidate in sorted(root.iterdir()):
        info = candidate / "info.plist"
        if candidate.is_symlink() or not candidate.is_dir() or not info.is_file():
            continue
        try:
            with info.open("rb") as stream:
                payload = plistlib.load(stream)
        except (OSError, plistlib.InvalidFileException):
            continue
        values = set(flatten_strings(payload))
        normalized_values = set(values)
        for value in values:
            if value.startswith("/"):
                normalized_values.add(str(Path(value).resolve(strict=False)))
        if normalized_values & exact_paths:
            matches.append(candidate)
    return matches


def inventory(policy: dict[str, Any]) -> None:
    repository_bytes = allocated_bytes(REPO_ROOT)
    print("==> Build-output inventory")
    print(
        f"inventory: id=repository class=source bytes={repository_bytes} "
        f"human={human_bytes(repository_bytes)} path={REPO_ROOT} policy=never-remove"
    )
    for entry in policy_entries(policy):
        path = managed_path(entry)
        size = allocated_bytes(path)
        print(
            "inventory: "
            f"id={entry.get('id')} class={entry.get('class')} bytes={size} "
            f"human={human_bytes(size)} path={path} cleanup={entry.get('cleanup')} "
            f"owner={json.dumps(entry.get('owner'), ensure_ascii=True)}"
        )
    confirmation = confirmation_directory(policy)
    if confirmation is not None and confirmation.is_dir() and not confirmation.is_symlink():
        now = time.time()
        for child in sorted(confirmation.iterdir()):
            if child.is_symlink() or not child.is_dir():
                continue
            size, newest = tree_state(child)
            print(
                f"confirmation-cache: name={child.name} bytes={size} human={human_bytes(size)} "
                f"idleHours={max(0.0, (now - newest) / 3600):.1f} path={child} "
                "cleanup=prune-confirmation-caches"
            )
    for link in policy.get("publicLinks") or []:
        path = REPO_ROOT / str(link.get("path"))
        target = os.readlink(path) if path.is_symlink() else "not-a-symlink"
        print(f"public-link: path={path} target={target}")
    for candidate in matching_external_derived_data(policy):
        size = allocated_bytes(candidate)
        print(
            f"external-xcode: bytes={size} human={human_bytes(size)} "
            f"path={candidate} action=report-only"
        )
    print(
        f"models: debugBytes={allocated_bytes(DEBUG_MODELS)} shippedBytes={allocated_bytes(SHIPPED_MODELS)} "
        "shippedPolicy=never-remove"
    )


def valid_ui_history(run_id: str, platform: str) -> bool:
    record = REPO_ROOT / "benchmarks" / "runs" / "ui-generation" / f"{run_id}.json"
    try:
        payload = load_json(record)
    except CleanupError:
        return False
    run = payload.get("run") or {}
    if not (
        run.get("id") == run_id
        and run.get("kind") == "ui-generation"
        and run.get("platform") == platform
        and run.get("status") in {"passed", "passedWithWarnings"}
    ):
        return False
    result = subprocess.run(
        [sys.executable, str(HISTORY_HELPER), "validate", str(record)],
        cwd=REPO_ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return result.returncode == 0


def valid_profile_history(
    run: Path, *, platform: str, kind: str, trace: Path | None = None
) -> bool:
    record = REPO_ROOT / "benchmarks" / "runs" / "instrument-profile" / f"{run.name}.json"
    try:
        payload = load_json(record)
    except CleanupError:
        return False
    identity = payload.get("run") or {}
    if not (
        identity.get("id") == run.name
        and identity.get("kind") == "instrument-profile"
        and identity.get("platform") == platform
        and identity.get("status") in {"passed", "passedWithWarnings"}
    ):
        return False
    validation = subprocess.run(
        [sys.executable, str(HISTORY_HELPER), "validate", str(record)],
        cwd=REPO_ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if validation.returncode != 0:
        return False
    if trace is None:
        return True
    trace_evidence = (payload.get("evidence") or {}).get("trace") or {}
    return bool(
        trace_evidence.get("validated") is True
        and trace_evidence.get("digest") == trace_digest(trace)
    )


def valid_profile_marker(
    marker: dict[str, Any], *, run: Path, trace: Path, platform: str, kind: str
) -> bool:
    try:
        capture = profile_capture_time(run.name, platform, kind)
    except RetentionError:
        return False
    return bool(
        marker.get("schemaVersion") == 1
        and marker.get("runID") == run.name
        and marker.get("platform") == platform
        and marker.get("profileKind") == kind
        and marker.get("captureTime") == capture
        and marker.get("originalEphemeralPath") == trace.relative_to(REPO_ROOT).as_posix()
    )


def valid_profile_failure_summary(
    run: Path, trace: Path, *, platform: str, kind: str
) -> bool:
    try:
        summary = load_json(run / "profile-failure-summary.json")
    except CleanupError:
        return False
    return bool(
        summary.get("schemaVersion") == 1
        and summary.get("runID") == run.name
        and summary.get("platform") == platform
        and summary.get("profileKind") == kind
        and summary.get("status") == "failed"
        and summary.get("rawTraceRetained") is True
        and summary.get("originalEphemeralPath") == trace.relative_to(REPO_ROOT).as_posix()
    )


def compact_ui_result(cleaner: Cleaner, path: Path, *, reason: str) -> None:
    metadata = load_json(path / "run.json")
    assert_repository_target(path)
    size = allocated_bytes(path)
    cleaner.planned += size
    verb = "would-compact" if cleaner.dry_run else "compacted"
    print(f"{verb}: bytes={size} human={human_bytes(size)} path={path} reason={reason}")
    if cleaner.dry_run:
        return
    safe_metadata = {
        key: metadata.get(key)
        for key in (
            "schemaVersion", "platform", "lane", "runID", "status", "startedAt",
            "finishedAt", "exitCode", "modes", "lengths", "warm", "label",
        )
        if key in metadata
    }
    summary = {
        "schemaVersion": 1,
        "runID": metadata.get("runID"),
        "platform": metadata.get("platform"),
        "lane": metadata.get("lane"),
        "status": metadata.get("status"),
        "reason": reason,
        "originalAllocatedBytes": size,
        "resultBundleWasPresent": any(path.glob("*.xcresult")),
        "benchmarkEvidenceWasPresent": (path / "benchmark-evidence.json").is_file(),
        "compactedAt": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
    }
    # Publish the compact lifecycle capsule before removing any heavy child. If
    # the process is interrupted, a later run sees the capsule and never loses
    # the run identity merely because compaction was partial.
    atomic_json(path / "run.json", safe_metadata)
    atomic_json(path / UI_COMPACT_FILENAME, summary)
    for child in list(path.iterdir()):
        if child.name in {"run.json", UI_COMPACT_FILENAME}:
            continue
        if child.is_symlink() or child.is_file():
            child.unlink(missing_ok=True)
        elif child.is_dir():
            shutil.rmtree(child)


def prune_ui(
    cleaner: Cleaner,
    ui_root: Path,
    *,
    keep_passing: int,
    keep_failures: int,
    lanes: Iterable[str],
) -> None:
    decisions = analyze_ui_artifacts(
        repo_root=REPO_ROOT,
        ui_root=ui_root,
        keep_passing=keep_passing,
        keep_unresolved_failures=keep_failures,
        lanes=lanes,
        history_validator=valid_ui_history,
    )
    for decision in decisions:
        path = REPO_ROOT / decision.path
        if decision.action == "remove":
            cleaner.remove(path, reason=decision.reason)
        elif decision.action == "compact":
            compact_ui_result(cleaner, path, reason=decision.reason)
        else:
            print(f"ui-result-preserved: path={path} reason={decision.reason}")


def compact_profile_trace(
    cleaner: Cleaner,
    *,
    run: Path,
    trace: Path,
    marker: dict[str, Any],
    reason: str,
) -> None:
    candidates, retained_files = failed_profile_payload_candidates(
        root=REPO_ROOT, artifact_dir=run
    )
    discarded_bytes = sum(allocated_bytes(candidate) for candidate in candidates)
    summary_path = run / "profile-failure-summary.json"
    if cleaner.dry_run:
        for candidate in candidates:
            cleaner.remove(candidate, reason=reason)
        return
    compacted_at = dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")
    if marker.get("retentionPolicy") != "failedCompactionPending":
        marker["rawTraceRetained"] = True
        marker["retentionPolicy"] = "failedCompactionPending"
        marker["compactionStartedAt"] = compacted_at
        atomic_json(run / "profile-retention.json", marker)
        summary = load_json(summary_path)
        summary["rawTraceRetained"] = True
        summary["retentionPolicy"] = "failedCompactionPending"
        summary["compactionStartedAt"] = compacted_at
        atomic_json(summary_path, summary)
    for candidate in candidates:
        cleaner.remove(candidate, reason=reason)
    if summary_path.is_file():
        summary = load_json(summary_path)
        summary["rawTraceRetained"] = False
        summary["retentionPolicy"] = "failedCompacted"
        summary["compactedAt"] = compacted_at
        summary["discardedPayloadBytes"] = discarded_bytes
        summary["retainedDiagnosticFiles"] = retained_files
        atomic_json(summary_path, summary)
    marker["rawTraceRetained"] = False
    marker["retentionPolicy"] = "failedCompacted"
    marker["compactedAt"] = compacted_at
    atomic_json(run / "profile-retention.json", marker)


def compact_named_profile_failure(
    cleaner: Cleaner, root: Path, run_id: str
) -> None:
    if not run_id or "/" in run_id or run_id in {".", ".."}:
        raise CleanupError("--compact-profile-failure requires one safe run ID")
    matches = [
        root / platform / "profiles" / run_id
        for platform in ("macos", "ios")
        if (root / platform / "profiles" / run_id).is_dir()
    ]
    if len(matches) != 1:
        raise CleanupError(f"expected exactly one failed profile run named {run_id}, found {len(matches)}")
    run = matches[0]
    marker = load_json(run / "profile-retention.json")
    summary = load_json(run / "profile-failure-summary.json")
    trace = run / f"{run_id}.trace"
    toc = run / "trace-toc.xml"
    pin_path = run / "retention-pin.json"
    pin = load_json(pin_path) if pin_path.is_file() else None
    if pin and pin.get("schemaVersion") == 1 and pin.get("pinned") is True:
        raise CleanupError(f"failed profile is explicitly pinned: {run_id}")
    latest = (
        marker.get("schemaVersion") == 1
        and marker.get("runID") == run_id
        and marker.get("status") == "failed"
        and marker.get("rawTraceRetained") is True
        and marker.get("retentionPolicy") == "failedLatest"
    )
    already_compacted = (
        marker.get("schemaVersion") == 1
        and marker.get("runID") == run_id
        and marker.get("status") == "failed"
        and marker.get("rawTraceRetained") is False
        and marker.get("retentionPolicy") == "failedCompacted"
    )
    pending = (
        marker.get("schemaVersion") == 1
        and marker.get("runID") == run_id
        and marker.get("status") == "failed"
        and marker.get("rawTraceRetained") is True
        and marker.get("retentionPolicy") == "failedCompactionPending"
    )
    if (latest or pending) and not valid_failed_profile_for_compaction(
        root=REPO_ROOT,
        marker_path=run / "profile-retention.json",
        value=marker,
    ):
        raise CleanupError(f"failed profile retention identity is incomplete: {run_id}")
    if not (latest or pending or already_compacted):
        raise CleanupError(f"failed profile retention marker is not compactable: {run_id}")
    summary_state_valid = (
        summary.get("rawTraceRetained") is (False if already_compacted else True)
    )
    if pending:
        summary_state_valid = summary_state_valid or (
            summary.get("rawTraceRetained") is False
            and summary.get("retentionPolicy") == "failedCompacted"
        )
    if not (
        summary.get("schemaVersion") == 1
        and summary.get("runID") == run_id
        and summary.get("status") == "failed"
        and summary_state_valid
    ):
        raise CleanupError(f"failed profile summary is incomplete: {run_id}")
    if not toc.is_file() or toc.stat().st_size == 0:
        raise CleanupError(f"failed profile has no compact trace table of contents: {run_id}")
    if latest and (not trace.is_dir() or trace.is_symlink()):
        raise CleanupError(f"failed profile raw trace is missing or unsafe: {run_id}")
    if already_compacted and trace.exists():
        raise CleanupError(f"compacted failed profile unexpectedly regained a raw trace: {run_id}")
    compact_profile_trace(
        cleaner,
        run=run,
        trace=trace,
        marker=marker,
        reason="acknowledged-failed-profile",
    )


def compact_profile_failures(
    cleaner: Cleaner, root: Path, *, keep_failures: int
) -> None:
    for platform in ("macos", "ios"):
        profiles = root / platform / "profiles"
        if not profiles.is_dir() or profiles.is_symlink():
            continue
        failed: dict[str, list[tuple[str, Path, Path, dict[str, Any]]]] = {}
        latest_published: dict[str, str] = {}
        for run in sorted(profiles.iterdir()):
            marker_path = run / "profile-retention.json"
            if run.is_symlink() or not run.is_dir() or not marker_path.is_file():
                continue
            try:
                marker = load_json(marker_path)
            except CleanupError:
                continue
            if marker.get("retentionPolicy") == "failedCompactionPending":
                pin_path = run / "retention-pin.json"
                pin = load_json(pin_path) if pin_path.is_file() else None
                if pin and pin.get("schemaVersion") == 1 and pin.get("pinned") is True:
                    print(f"profile-retained: path={run} reason=explicitly-pinned")
                elif valid_failed_profile_for_compaction(
                    root=REPO_ROOT, marker_path=marker_path, value=marker
                ):
                    compact_profile_trace(
                        cleaner,
                        run=run,
                        trace=run / f"{run.name}.trace",
                        marker=marker,
                        reason="resume-interrupted-profile-compaction",
                    )
                else:
                    print(
                        f"profile-retained: path={run} "
                        "reason=invalid-pending-compaction"
                    )
                continue
            kind = marker.get("profileKind")
            trace = run / f"{run.name}.trace"
            if kind not in {"cpu", "memory"}:
                if trace.is_dir() and not trace.is_symlink():
                    print(f"profile-retained: path={trace} reason=invalid-retention-marker")
                continue
            if not valid_profile_marker(
                marker, run=run, trace=trace, platform=platform, kind=kind
            ):
                if trace.is_dir() and not trace.is_symlink():
                    print(f"profile-retained: path={trace} reason=invalid-retention-marker")
                continue
            capture = marker["captureTime"]
            if marker.get("status") == "published":
                if not valid_profile_history(run, platform=platform, kind=kind):
                    if trace.is_dir() and not trace.is_symlink():
                        print(f"profile-retained: path={trace} reason=missing-history-proof")
                    continue
                latest_published[kind] = max(latest_published.get(kind, ""), capture)
            if not trace.is_dir() or trace.is_symlink():
                continue
            pin_path = run / "retention-pin.json"
            pin = load_json(pin_path) if pin_path.is_file() else None
            if pin and pin.get("schemaVersion") == 1 and pin.get("pinned") is True:
                print(f"profile-retained: path={trace} reason=explicitly-pinned")
                continue
            if marker.get("status") == "failed":
                if not (
                    marker.get("retentionPolicy") == "failedLatest"
                    and marker.get("rawTraceRetained") is True
                    and valid_profile_failure_summary(
                        run, trace, platform=platform, kind=kind
                    )
                ):
                    print(f"profile-retained: path={trace} reason=invalid-failure-proof")
                    continue
                failed.setdefault(kind, []).append((capture, run, trace, marker))
                continue
            if marker.get("status") == "local" and marker.get("retentionPolicy") == "keptExplicitly":
                print(f"profile-retained: path={trace} reason=kept-local")
                continue
            if marker.get("status") != "published":
                print(f"profile-retained: path={trace} reason=invalid-retention-state")
                continue
            if marker.get("retentionPolicy") == "keptExplicitly":
                print(f"profile-retained: path={trace} policy=keptExplicitly")
                continue
            # A memory profile keeps its raw trace by default: the trace is its
            # only allocation and VM evidence (audit #69).
            if marker.get("retentionPolicy") == "keptByDefault" and kind == "memory":
                print(f"profile-retained: path={trace} policy=keptByDefault")
                continue
            if not (
                marker.get("retentionPolicy") == "summaryOnly"
                and marker.get("rawTraceRetained") is True
            ):
                print(f"profile-retained: path={trace} reason=invalid-retention-state")
                continue
            if not valid_profile_history(
                run, platform=platform, kind=kind, trace=trace
            ):
                print(f"profile-retained: path={trace} reason=invalid-history-proof")
                continue
            cleaner.remove(trace, reason="published-profile-summary")
            if not cleaner.dry_run:
                marker["rawTraceRetained"] = False
                marker["retentionPolicy"] = "summaryOnly"
                atomic_json(marker_path, marker)
        for kind, candidates in failed.items():
            ordered = sorted(candidates, key=lambda item: (item[0], item[1].name), reverse=True)
            published_capture = latest_published.get(kind)
            retained_unpinned = 0
            for capture, run, trace, marker in ordered:
                pin_path = run / "retention-pin.json"
                pin = load_json(pin_path) if pin_path.is_file() else None
                if pin and pin.get("schemaVersion") == 1 and pin.get("pinned") is True:
                    print(f"profile-retained: path={trace} reason=explicitly-pinned")
                    continue
                resolved = published_capture is not None and published_capture > capture
                if retained_unpinned < keep_failures and not resolved:
                    retained_unpinned += 1
                    print(f"profile-retained: path={trace} reason=latest-unresolved-failure")
                    continue
                compact_profile_trace(
                    cleaner,
                    run=run,
                    trace=trace,
                    marker=marker,
                    reason=("resolved-by-newer-profile-pass" if resolved else "superseded-failed-profile"),
                )


def remove_models(cleaner: Cleaner) -> None:
    if not DEBUG_MODELS.exists() and not DEBUG_MODELS.is_symlink():
        return
    if DEBUG_MODELS == SHIPPED_MODELS:
        raise CleanupError("debug and shipped model paths unexpectedly match")
    size = allocated_bytes(DEBUG_MODELS)
    cleaner.planned += size
    verb = "would-remove" if cleaner.dry_run else "removed"
    print(f"{verb}: bytes={size} human={human_bytes(size)} path={DEBUG_MODELS} reason=models")
    if cleaner.dry_run:
        return
    if DEBUG_MODELS.is_symlink() or DEBUG_MODELS.is_file():
        DEBUG_MODELS.unlink()
    else:
        shutil.rmtree(DEBUG_MODELS)


def remove_selected_caches(
    cleaner: Cleaner, policy: dict[str, Any], aliases: list[str]
) -> None:
    selected_aliases = set(aliases)
    if "all" in selected_aliases:
        if len(selected_aliases) != 1:
            raise CleanupError("--cache all cannot be combined with another cache selector")
        selected_ids = set(CACHE_ALIASES.values())
    else:
        selected_ids = {CACHE_ALIASES[alias] for alias in selected_aliases}
    entries = {entry.get("id"): entry for entry in policy_entries(policy)}
    links = validated_public_links(policy, selected_ids)
    selected_paths = [managed_path(entries[entry_id]) for entry_id in sorted(selected_ids)]
    assert_no_active_build(policy)
    assert_paths_idle(selected_paths)
    for entry_id in sorted(selected_ids):
        entry = entries.get(entry_id)
        if not entry or entry.get("class") != "cache":
            raise CleanupError(f"cache selector does not resolve to a cache entry: {entry_id}")
        cleaner.remove(managed_path(entry), reason=f"selected-cache-{entry_id}")
    for link_path in links:
        cleaner.remove(link_path, reason="selected-cache-public-link")


def validated_public_links(
    policy: dict[str, Any], selected_entry_ids: set[str]
) -> list[Path]:
    """Fail closed before cache cleanup if a public product is not the governed symlink."""

    entries = {entry.get("id"): entry for entry in policy_entries(policy)}
    result: list[Path] = []
    for link in policy.get("publicLinks") or []:
        # A link may point into its primary arena or one of its alternates
        # (build/vocello follows whichever CLI built last).
        candidates = [link.get("targetEntry"), *(link.get("alternateTargetEntries") or [])]
        if not any(candidate in selected_entry_ids for candidate in candidates):
            continue
        for candidate in candidates:
            if candidate not in entries:
                raise CleanupError(f"public link references unknown cache entry: {candidate}")
        link_path = REPO_ROOT / str(link["path"])
        if not link_path.exists() and not link_path.is_symlink():
            continue
        if not link_path.is_symlink():
            raise CleanupError(
                f"refusing to remove non-symlink public product during cache cleanup: {link_path}"
            )
        actual = (link_path.parent / os.readlink(link_path)).resolve(strict=False)
        targeted = next(
            (candidate for candidate in candidates
             if actual == (managed_path(entries[candidate]) / str(link["targetSuffix"])).resolve(strict=False)),
            None,
        )
        if targeted is None:
            raise CleanupError(
                f"public product does not target the selected cache: {link_path}"
            )
        if targeted in selected_entry_ids:
            # The link points into the arena being removed: it goes with it.
            result.append(link_path)
        # Otherwise it points into an arena that stays; leave it untouched.
    return result


def _live_lock_owner(lock: Path, label: str) -> int | None:
    """Return the PID of a live lock owner, or None for an absent or stale lock."""
    if not lock.exists():
        return None
    if lock.is_symlink() or not lock.is_dir():
        raise CleanupError(f"{label} is malformed: {lock}")
    try:
        pid = int((lock / "pid").read_text(encoding="utf-8").strip())
    except (OSError, ValueError) as error:
        try:
            age = time.time() - lock.stat().st_mtime
        except OSError:
            return None
        if age > 30:
            return None  # abandoned mid-creation; the next build reclaims it
        raise CleanupError(f"{label} is being created: {lock}; retry cleanup") from error
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return None
    except PermissionError:
        pass
    try:
        recorded = (lock / "started").read_text(encoding="utf-8").strip()
    except OSError:
        recorded = ""
    if recorded:
        current = subprocess.run(
            ["ps", "-o", "lstart=", "-p", str(pid)],
            capture_output=True, text=True, check=False,
            env={**os.environ, "LC_ALL": "C", "TZ": "UTC0"},
        ).stdout.strip()
        if recorded != current:
            return None  # the PID was recycled; the recorded owner is gone
    return pid


def host_native_lock(policy: dict[str, Any]) -> Path:
    contract = policy.get("hostNativeLock")
    if not isinstance(contract, dict) or not isinstance(contract.get("defaultPath"), str):
        raise CleanupError("build-output policy is missing the host native lock")
    override = os.environ.get(str(contract.get("env", "")), "")
    if override and Path(override).is_absolute():
        return Path(override)
    return Path(contract["defaultPath"]).expanduser()


def assert_no_active_build(policy: dict[str, Any]) -> None:
    lock = host_native_lock(policy)
    try:
        owner = Path((lock / "checkout").read_text(encoding="utf-8").strip())
    except OSError:
        owner = REPO_ROOT
    # Another checkout or worktree may build while this one is cleaned.
    same_checkout = owner.resolve(strict=False) == REPO_ROOT.resolve(strict=False)
    pid = _live_lock_owner(lock, "host native lock") if same_checkout else None
    if pid is not None:
        if same_checkout:
            raise CleanupError(
                f"a repository build still owns the native lock (pid {pid}); retry cleanup later"
            )
    entries = {entry.get("id"): entry for entry in policy_entries(policy)}
    packages = entries.get("xcode-source-packages")
    if not packages:
        raise CleanupError("build-output policy is missing the package-store owner")
    # Transition: a build started before the host-wide lock still holds the
    # legacy per-checkout lock.
    legacy = managed_path(packages) / ".qwenvoice-package-store.lock"
    pid = _live_lock_owner(legacy, "shared package-store lock")
    if pid is not None:
        raise CleanupError(
            f"a repository build still owns the shared package store (pid {pid}); retry cleanup later"
        )


def open_file_holders(lsof: str, path: Path) -> bool:
    """Whether any process holds a file open under `path`.

    Judged by the PIDs lsof prints, never by its exit status: lsof exits 1
    after any partial error (a process it may not inspect) even when it listed
    the holders, so the status alone would read a busy tree as idle.
    """
    probe = subprocess.run(
        [lsof, "-t", "+D", str(path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        check=False,
    )
    return bool(probe.stdout.strip())


def assert_paths_idle(paths: Iterable[Path]) -> None:
    lsof = shutil.which("lsof")
    existing = [path for path in paths if path.exists() and not path.is_symlink()]
    if not existing:
        return
    if lsof is None:
        raise CleanupError("lsof is required to verify that selected build paths are idle")
    for path in existing:
        if open_file_holders(lsof, path):
            raise CleanupError(f"build output appears to be in use: {path}")


def open_path_below(paths: Iterable[Path]) -> Path | None:
    """The first of `paths` that holds an open file, from one host-wide lsof listing."""
    lsof = shutil.which("lsof")
    if lsof is None:
        raise CleanupError("lsof is required to verify that selected build paths are idle")
    probe = subprocess.run([lsof, "-n", "-P", "-Fn"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    opened = {line[1:] for line in os.fsdecode(probe.stdout).splitlines() if line.startswith("n/")}
    if not opened:
        raise CleanupError("lsof listed no open files, so idle build paths cannot be verified")
    for path in paths:
        root = str(path.resolve())
        if any(name == root or name.startswith(root + "/") for name in opened):
            return path
    return None


def path_in_use(path: Path) -> bool:
    """Whether any process holds a file open under `path` (lsof, required)."""
    lsof = shutil.which("lsof")
    if lsof is None:
        raise CleanupError("lsof is required to verify that a cleanup target is idle")
    return open_file_holders(lsof, path)


def host_analysis_lock_root(policy: dict[str, Any]) -> Path:
    """The host-wide analysis lock root; an absolute override is for tests only."""
    contract = policy.get("hostAnalysisLock")
    if not isinstance(contract, dict) or not isinstance(contract.get("defaultPath"), str):
        raise CleanupError("build-output policy is missing the host analysis lock")
    override = os.environ.get(str(contract.get("env", "")), "")
    if override and Path(override).is_absolute():
        return Path(override)
    return Path(contract["defaultPath"]).expanduser()


@contextlib.contextmanager
def exclusive_analysis_lock(policy: dict[str, Any]) -> Iterator[None]:
    """Hold the host analysis lock exclusively, without waiting.

    An audio QC orchestrator holds it shared for its whole run and every worker
    it launches inherits that descriptor; a generator or standalone analyzer
    holds it exclusively. Taking it here therefore proves that none of them
    runs, and keeps any from starting (an orchestrator refuses a busy host)
    until the lock is released.
    """
    root = host_analysis_lock_root(policy)
    root.mkdir(parents=True, exist_ok=True)
    with (root / HOST_ANALYSIS_LOCK_NAME).open("a+b") as handle:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise CleanupError(
                "an audio QC orchestrator, generator or analyzer holds the host analysis lock; "
                "retry once it has finished"
            ) from None
        try:
            yield
        finally:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def confirmation_directory(policy: dict[str, Any]) -> Path | None:
    contract = policy["childRetention"].get("analysisConfirmation")
    if contract is None:
        return None
    entries = {entry.get("id"): entry for entry in policy_entries(policy)}
    return managed_path(entries[contract["entry"]]) / contract["directory"]


def tree_state(path: Path) -> tuple[int, float]:
    """Allocated bytes and the newest modification time of a tree, the root included, never following links."""
    newest = path.lstat().st_mtime
    for parent, directories, files in os.walk(path, followlinks=False):
        for name in (*directories, *files):
            try:
                newest = max(newest, (Path(parent) / name).lstat().st_mtime)
            except FileNotFoundError:
                continue
    return allocated_bytes(path), newest


def prune_confirmation_caches(
    cleaner: Cleaner, policy: dict[str, Any], *, older_than_hours: float | None
) -> None:
    """Remove idle per-panel confirmation cache roots, `<analysis cache>/confirmation/<name>`.

    A root goes only while the host analysis lock is held exclusively (no
    orchestrator, generator or analyzer runs or starts), when no process holds a
    file open under it (lsof) and when nothing in it changed for
    `older_than_hours`. Only real directories directly under the confirmation
    directory are candidates: the analysis cache's own `audio`, `layers` and
    `external-models`, and anything reached through a symlink, are never
    touched. A dry run only probes the lock, so it never holds off an
    orchestrator while it walks the roots.
    """
    root = confirmation_directory(policy)
    if root is None:
        raise CleanupError("build-output policy has no confirmation cache retention contract")
    if older_than_hours is None:
        older_than_hours = policy["childRetention"]["analysisConfirmation"]["minimumIdleHours"]
    cache = root.parent
    for path in (cache, root):
        if path.is_symlink():
            raise CleanupError(f"refusing to prune through a symlink: {path}")
    if not root.exists():
        print(f"confirmation-cache: none path={root}")
        return
    if not root.is_dir():
        raise CleanupError(f"the confirmation cache directory is not a directory: {root}")
    if root.resolve().parent != cache.resolve():
        raise CleanupError(f"the confirmation cache directory escapes its cache: {root}")
    if cleaner.dry_run:
        with exclusive_analysis_lock(policy):
            pass  # a probe: the same refusal, without holding off an orchestrator during the walk
        held: contextlib.AbstractContextManager[None] = contextlib.nullcontext()
    else:
        held = exclusive_analysis_lock(policy)
    with held:
        now = time.time()
        for child in sorted(root.iterdir()):
            if child.is_symlink() or not child.is_dir():
                print(f"confirmation-retained: path={child} reason=not-a-cache-root")
                continue
            if child.resolve().parent != root.resolve():
                print(f"confirmation-retained: path={child} reason=escapes-confirmation-directory")
                continue
            _size, newest = tree_state(child)
            idle_hours = max(0.0, (now - newest) / 3600)
            if idle_hours < older_than_hours:
                print(
                    f"confirmation-retained: path={child} idleHours={idle_hours:.1f} "
                    f"minimumIdleHours={older_than_hours:g} reason=recently-modified"
                )
                continue
            if path_in_use(child):
                print(f"confirmation-retained: path={child} reason=in-use")
                continue
            cleaner.remove(child, reason="idle-confirmation-cache")


def _build_path(value: Any, label: str) -> Path:
    """A repository path under build/: relative, without '.', '..' or a trailing slash."""
    if not isinstance(value, str) or not value.startswith("build/") or value.endswith("/"):
        raise CleanupError(f"{label} must be a relative path under build/: {value!r}")
    if any(part in {".", ".."} for part in PurePosixPath(value).parts):
        raise CleanupError(f"{label} must not contain '.' or '..': {value!r}")
    return REPO_ROOT / value


def _plain_names(value: Any, label: str) -> list[str]:
    if value is None:
        return []
    if not isinstance(value, list) or not all(
        isinstance(name, str) and name and "/" not in name and name not in {".", ".."}
        for name in value
    ):
        raise CleanupError(f"{label} must be a list of plain names")
    return list(value)


def qc_v1_contract(policy: dict[str, Any]) -> dict[str, Any]:
    """The validated `qcV1Cleanup` contract: its locks, the QC v2 cache it protects and its targets."""
    contract = policy.get(QC_V1_KEY)
    if not isinstance(contract, dict) or contract.get("schemaVersion") != 1:
        raise CleanupError(f"build-output policy has no schema-v1 {QC_V1_KEY} contract")
    lock = contract.get("analysisLock")
    if not (
        isinstance(lock, dict)
        and isinstance(lock.get("defaultPath"), str)
        and lock["defaultPath"].startswith("~/Library/Caches/")
        and ".." not in PurePosixPath(lock["defaultPath"]).parts
        and isinstance(lock.get("env"), str)
        and isinstance(lock.get("name"), str)
        and lock["name"] not in {"", ".", ".."}
        and "/" not in lock["name"]
    ):
        raise CleanupError(f"{QC_V1_KEY}.analysisLock must name one lock file under ~/Library/Caches/")
    override = os.environ.get(lock["env"], "")
    lock_root = Path(override) if override and Path(override).is_absolute() else Path(lock["defaultPath"]).expanduser()
    entry_paths = [managed_path(entry) for entry in policy_entries(policy)]
    targets = contract.get("targets")
    if not isinstance(targets, list) or not targets:
        raise CleanupError(f"{QC_V1_KEY}.targets must be a non-empty list")
    parsed: list[dict[str, Any]] = []
    for index, target in enumerate(targets):
        label = f"{QC_V1_KEY}.targets[{index}]"
        if not isinstance(target, dict) or not isinstance(target.get("id"), str) or not target["id"]:
            raise CleanupError(f"{label} must be an object with an id")
        if any(target["id"] == other["id"] for other in parsed):
            raise CleanupError(f"duplicate {QC_V1_KEY} target: {target['id']}")
        unknown = sorted(set(target) - QC_V1_TARGET_KEYS)
        if unknown:
            raise CleanupError(f"{label} has unknown keys: {', '.join(unknown)}")
        root = _build_path(target.get("root"), f"{label}.root")
        # Stay inside the policy roots: a target is a registered entry or lies inside one.
        if not any(root == entry or entry in root.parents for entry in entry_paths):
            raise CleanupError(f"{label}.root is outside every registered build-output entry: {target['root']}")
        until = target.get("keepUntilPresent") or {}
        if not isinstance(until, dict):
            raise CleanupError(f"{label}.keepUntilPresent must map a name to a build path")
        _plain_names(list(until), f"{label}.keepUntilPresent")
        cutoff = target.get("keepCreatedOnOrAfter")
        cutoff_epoch = None
        if cutoff is not None:
            try:
                # Local midnight: the date is the maintainer's calendar day.
                cutoff_epoch = dt.datetime.combine(dt.date.fromisoformat(str(cutoff)), dt.time()).timestamp()
            except ValueError as error:
                raise CleanupError(f"{label}.keepCreatedOnOrAfter must be an ISO date") from error
        keep_files = _plain_names(target.get("keepFiles"), f"{label}.keepFiles")
        parsed.append({
            "id": target["id"],
            "root": root,
            "names": _plain_names(target.get("names"), f"{label}.names"),
            "onlyPrefixes": _plain_names(target.get("onlyPrefixes"), f"{label}.onlyPrefixes"),
            "keep": set(_plain_names(target.get("keep"), f"{label}.keep")),
            "keepPrefixes": _plain_names(target.get("keepPrefixes"), f"{label}.keepPrefixes"),
            "keepFiles": keep_files,
            "keepUntilPresent": {
                name: _build_path(path, f"{label}.keepUntilPresent.{name}") for name, path in until.items()
            },
            "keepCreatedOnOrAfter": cutoff_epoch,
        })
    return {
        "runLock": _build_path(contract.get("runLock"), f"{QC_V1_KEY}.runLock"),
        "linkedFrom": _build_path(contract.get("linkedFrom"), f"{QC_V1_KEY}.linkedFrom"),
        "analysisLock": lock_root / lock["name"],
        "targets": parsed,
    }


@contextlib.contextmanager
def exclusive_lock(path: Path, *, hold: bool, busy: str) -> Iterator[None]:
    """Take `path` exclusively without waiting, then hold it for the block or release it at once.

    An absent lock file has no holder. A probe (`hold=False`) never creates one;
    a held lock is created only beside an existing parent, so the lock of a tool
    that never ran on this host is not invented.
    """
    if not path.exists() and not path.is_symlink() and (not hold or not path.parent.is_dir()):
        yield
        return
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise CleanupError(f"lock is not a regular file: {path}")
    with path.open("a+b") as handle:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise CleanupError(busy) from None
        if not hold:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        try:
            yield
        finally:
            if hold:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def qc_v2_link_index(root: Path) -> tuple[set[tuple[int, int]], list[Path]]:
    """What QC v2 still reaches through its cache: hard-linked inodes and resolved link or venv targets.

    `qc.py models fetch --seed-dir` hard-links (or copies) a verified file from
    the v1 cache; a source that shares an inode with a file under the QC v2
    cache, or that a symbolic link or a venv `home` there resolves into, is
    still in use. Nothing is followed while walking.
    """
    inodes: set[tuple[int, int]] = set()
    targets: list[Path] = []
    if not root.is_dir() or root.is_symlink():
        return inodes, targets
    for parent, directories, files in os.walk(root, followlinks=False):
        parent_path = Path(parent)
        for name in (*directories, *files):
            path = parent_path / name
            try:
                status = path.lstat()
            except FileNotFoundError:
                continue
            if stat.S_ISLNK(status.st_mode):
                targets.append(Path(os.path.realpath(path)))
            elif stat.S_ISREG(status.st_mode):
                if status.st_nlink > 1:
                    inodes.add((status.st_dev, status.st_ino))
                if name == "pyvenv.cfg":
                    try:
                        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
                    except OSError:
                        continue
                    for line in lines:
                        key, _, value = line.partition("=")
                        if key.strip() == "home" and value.strip():
                            targets.append(Path(os.path.realpath(value.strip())))
    return inodes, targets


def qc_v1_scan(path: Path, inodes: set[tuple[int, int]]) -> dict[str, Any]:
    """Allocated bytes (as `allocated_bytes` counts them), the multiply-linked files and how many
    of them QC v2 shares, of a file or a tree, never following a link."""
    scan: dict[str, Any] = {"bytes": 0, "sharedBytes": 0, "qcV2Files": 0, "linked": {}}
    walked = [path]
    if path.is_dir() and not path.is_symlink():
        walked = []
        for parent, directories, files in os.walk(path, followlinks=False):
            walked.extend(Path(parent) / name for name in (*directories, *files))
    for item in walked:
        try:
            status = item.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISDIR(status.st_mode):
            continue
        blocks = status.st_blocks * 512
        scan["bytes"] += blocks
        if stat.S_ISREG(status.st_mode) and status.st_nlink > 1:
            key = (status.st_dev, status.st_ino)
            scan["sharedBytes"] += blocks
            scan["qcV2Files"] += key in inodes
            found = scan["linked"].setdefault(key, [0, status.st_nlink, blocks])
            found[0] += 1
    return scan


def created_at(path: Path) -> float:
    """When a path was created (its birth time where the filesystem records one, else its own mtime)."""
    status = path.lstat()
    return float(getattr(status, "st_birthtime", status.st_mtime))


def qc_v1_keep_reason(
    target: dict[str, Any], child: Path, scan: dict[str, Any], link_targets: list[Path]
) -> str | None:
    name = child.name
    if name in target["keep"]:
        return "kept-by-name"
    if any(name.startswith(prefix) for prefix in target["keepPrefixes"]):
        return "kept-by-prefix"
    if child.is_file() and any(fnmatch.fnmatchcase(name, pattern) for pattern in target["keepFiles"]):
        return "kept-file"
    until = target["keepUntilPresent"].get(name)
    if until is not None and not (until.exists() or until.is_symlink()):
        return f"kept-until-present:{until.relative_to(REPO_ROOT).as_posix()}"
    cutoff = target["keepCreatedOnOrAfter"]
    if cutoff is not None and created_at(child) >= cutoff:
        return "created-on-or-after-cutoff"
    if scan["qcV2Files"]:
        return f"qc-v2-hard-links:{scan['qcV2Files']}"
    resolved = Path(os.path.realpath(child))
    if any(link == resolved or resolved in link.parents for link in link_targets):
        return "qc-v2-links-into-it"
    return None


def remove_qc_v1(cleaner: Cleaner, policy: dict[str, Any]) -> None:
    """Remove the retired v1 audio QC data that `qcV1Cleanup` names, keeping what QC v2 still uses.

    Refuses while a `qc.py` run holds the QC v2 run lock or a v1 orchestrator,
    generator or analyzer holds the analysis lock; a real run holds both for its
    whole length, so neither starts meanwhile. A dry run only probes them. Every
    candidate is a direct child of a target root: symbolic links are kept, never
    followed, and a child with a file open (lsof), on a keep rule or still linked
    from the QC v2 cache is kept and listed.
    """
    contract = qc_v1_contract(policy)
    # Every root is checked before anything goes, so one bad root removes nothing.
    for target in contract["targets"]:
        root = target["root"]
        relative_root = root.relative_to(REPO_ROOT).as_posix()
        if any(path.is_symlink() for path in (root, *root.parents) if REPO_ROOT in path.parents):
            raise CleanupError(f"refusing to clean through a symlink: {relative_root}")
        if root.exists() and not root.is_dir():
            raise CleanupError(f"qc-v1 target root is not a directory: {relative_root}")
    hold = not cleaner.dry_run
    with exclusive_lock(
        contract["runLock"], hold=hold,
        busy=f"a qc.py run holds {contract['runLock'].relative_to(REPO_ROOT)}; retry once it has finished",
    ), exclusive_lock(
        contract["analysisLock"], hold=hold,
        busy="a v1 audio QC orchestrator, generator or analyzer holds the host analysis lock; "
        "retry once it has finished",
    ):
        inodes, link_targets = qc_v2_link_index(contract["linkedFrom"])
        # Bytes the removal frees: a file with other hard links counts once, and only when
        # every one of its links goes with it.
        reclaimable = 0
        linked: dict[tuple[int, int], list[int]] = {}
        for target in contract["targets"]:
            root = target["root"]
            relative_root = root.relative_to(REPO_ROOT).as_posix()
            if not root.is_dir():
                print(f"qc-v1-target: id={target['id']} root={relative_root} state=absent")
                continue
            removed = kept = 0
            for child in sorted(root.iterdir(), key=lambda item: item.name):
                if target["names"] and child.name not in target["names"]:
                    continue
                if target["onlyPrefixes"] and not any(
                    child.name.startswith(prefix) for prefix in target["onlyPrefixes"]
                ):
                    continue
                if child.is_symlink():
                    print(f"qc-v1-kept: bytes=0 path={child} reason=symlink-not-followed")
                    continue
                scan = qc_v1_scan(child, inodes)
                reason = qc_v1_keep_reason(target, child, scan, link_targets)
                if reason is None and path_in_use(child):
                    reason = "in-use"
                if reason is not None:
                    kept += scan["bytes"]
                    print(
                        f"qc-v1-kept: bytes={scan['bytes']} human={human_bytes(scan['bytes'])} "
                        f"path={child} reason={reason}"
                    )
                    continue
                if scan["sharedBytes"]:
                    # Bytes in hard-linked files: freed only if every link goes too (summary).
                    print(f"qc-v1-shared: sharedBytes={scan['sharedBytes']} path={child}")
                removed += scan["bytes"]
                reclaimable += scan["bytes"] - scan["sharedBytes"]
                for key, (count, links, blocks) in scan["linked"].items():
                    linked.setdefault(key, [0, links, blocks])[0] += count
                cleaner.remove(child, reason=f"qc-v1-{target['id']}")
            print(
                f"qc-v1-target: id={target['id']} root={relative_root} "
                f"removeBytes={removed} removeHuman={human_bytes(removed)} "
                f"keptBytes={kept} keptHuman={human_bytes(kept)}"
            )
        reclaimable += sum(blocks for count, links, blocks in linked.values() if count >= links)
        print(
            f"qc-v1-summary: allocatedBytes={cleaner.planned} reclaimableBytes={reclaimable} "
            f"reclaimableHuman={human_bytes(reclaimable)}"
        )


def remove_qc_judging_data(cleaner: Cleaner, policy: dict[str, Any]) -> None:
    """Remove the offline judges' models, runtimes and corpora, and nothing else.

    Cached results, work files and every private study stay. All checks run before
    the first removal: both audio QC locks are free, no target is reached through a
    symlink and no process has a file open in one.
    """
    entries = {entry["id"]: managed_path(entry) for entry in policy_entries(policy)}
    targets = [entries[name] / child if child else entries[name] for name, child in QC_JUDGING_TARGETS]
    for target in targets:
        relative = target.relative_to(REPO_ROOT).as_posix()
        if any(path.is_symlink() for path in (target, *target.parents) if REPO_ROOT in path.parents):
            raise CleanupError(f"refusing to clean through a symlink: {relative}")
        if target.exists() and not target.is_dir():
            raise CleanupError(f"judging-data target is not a directory: {relative}")
    contract = qc_v1_contract(policy)
    hold = not cleaner.dry_run
    with exclusive_lock(
        contract["runLock"], hold=hold,
        busy=f"a qc.py run holds {contract['runLock'].relative_to(REPO_ROOT)}; retry once it has finished",
    ), exclusive_lock(
        contract["analysisLock"], hold=hold, busy="an audio QC analyzer holds the host analysis lock; "
        "retry once it has finished",
    ):
        assert_paths_idle(targets)
        for target in targets:
            cleaner.remove(target, reason="qc-judging-data")


def research_state(path: Path) -> dict[str, int]:
    """Entries, bytes and newest change of a study: what its list records, and what a removal compares."""
    entries = size = newest = 0
    for parent, directories, files in os.walk(path, followlinks=False):
        links = [name for name in directories if os.path.islink(os.path.join(parent, name))]
        for name in (*files, *links):
            info = os.lstat(os.path.join(parent, name))
            entries += 1
            size += info.st_size
            newest = max(newest, info.st_mtime_ns)
    return {"entries": entries, "bytes": size, "newestChangeNs": newest}


def retired_research_targets(policy: dict[str, Any], list_path: Path) -> list[tuple[Path, dict[str, int]]]:
    """The validated targets of a private list, each with the state the list recorded."""
    entries = {entry["id"]: managed_path(entry) for entry in policy_entries(policy)}
    store = entries[RESEARCH_STORE_ENTRY]
    archives = store / RESEARCH_ARCHIVES
    artifacts = {entries[name] / child for name, child in RESEARCH_ARTIFACTS}
    list_path = list_path.parent.resolve() / list_path.name
    if archives not in list_path.parents:
        raise CleanupError(f"the list must be inside {archives.relative_to(REPO_ROOT)}")
    assert_repository_target(list_path)
    payload = load_json(list_path)
    if payload.get("schemaVersion") != 1 or payload.get("kind") != "retired-research":
        raise CleanupError("the list is not a schema-v1 retired-research list")
    # The notes and the index of every file must be safe beside the list before anything goes.
    saved = [list_path]
    for key in ("notes", "index"):
        record = payload.get(key)
        if not isinstance(record, dict) or len(_plain_names([record.get("name")], f"list.{key}.name")) != 1:
            raise CleanupError(f"the list names no {key} file")
        path = list_path.parent / record["name"]
        if path.is_symlink() or not path.is_file() or file_digest(path) != record.get("sha256"):
            raise CleanupError(f"the saved {key} file is missing or differs from the list: {path.name}")
        saved.append(path)
    targets: list[tuple[Path, dict[str, int]]] = []
    for index, record in enumerate(payload.get("targets") or []):
        path = _build_path(record.get("path"), f"list.targets[{index}].path")
        relative = path.relative_to(REPO_ROOT).as_posix()
        if store in path.parents:
            inside = path.relative_to(store).parts
            allowed = inside[0] not in RESEARCH_PROTECTED and inside != (RESEARCH_ARCHIVES,)
        else:
            allowed = path in artifacts
        if not allowed:
            raise CleanupError(f"not a study: {relative}")
        if any(path == other or path in other.parents or other in path.parents for other, _ in targets):
            raise CleanupError(f"listed twice: {relative}")
        if any(path in item.parents for item in saved):
            raise CleanupError(f"target holds the saved notes: {relative}")
        state = {key: record.get(key) for key in ("entries", "bytes", "newestChangeNs")}
        if not all(type(value) is int and value >= 0 for value in state.values()):
            raise CleanupError(f"the list records no state for {relative}")
        targets.append((path, state))
    if not targets:
        raise CleanupError("the list names no targets")
    return targets


def remove_retired_research(cleaner: Cleaner, policy: dict[str, Any], list_path: Path) -> None:
    """Remove the finished studies that a private list names, and nothing else.

    All checks run before the first removal: the saved notes and index match the list,
    no build or QC run is active, no process has a file open in a target, and no target
    gained or changed a file since the list was written. A study that is already gone is
    skipped, so an interrupted removal can run again.
    """
    targets = retired_research_targets(policy, list_path)
    for target, recorded in targets:
        assert_repository_target(target)
        relative = target.relative_to(REPO_ROOT).as_posix()
        if target.is_symlink() or (target.exists() and not target.is_dir()):
            raise CleanupError(f"study is not a directory: {relative}")
        found = research_state(target)
        if any(found[key] > recorded[key] for key in recorded):
            raise CleanupError(f"study changed since the list was written: {relative}")
    contract = qc_v1_contract(policy)
    with exclusive_lock(
        contract["runLock"], hold=not cleaner.dry_run,
        busy=f"a qc.py run holds {contract['runLock'].relative_to(REPO_ROOT)}; retry once it has finished",
    ):
        assert_no_active_build(policy)
        holder = open_path_below([target for target, _ in targets])
        if holder is not None:
            raise CleanupError(f"study appears to be in use: {holder}")
        for target, _ in targets:
            cleaner.remove(target, reason="retired-research")


def remove_external_xcode(cleaner: Cleaner, policy: dict[str, Any]) -> None:
    lsof = shutil.which("lsof")
    for candidate in matching_external_derived_data(policy):
        if lsof is not None and open_file_holders(lsof, candidate):
            raise CleanupError(f"external Xcode DerivedData appears to be in use: {candidate}")
        size = allocated_bytes(candidate)
        cleaner.planned += size
        verb = "would-remove" if cleaner.dry_run else "removed"
        print(
            f"{verb}: bytes={size} human={human_bytes(size)} path={candidate} "
            "reason=exact-project-external-xcode"
        )
        if not cleaner.dry_run:
            shutil.rmtree(candidate)


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_argument_group("cleanup modes")
    modes.add_argument("--routine", action="store_true")
    modes.add_argument("--aggressive", action="store_true")
    modes.add_argument("--prune-ui-results", action="store_true")
    modes.add_argument("--dist", action="store_true")
    modes.add_argument("--models", action="store_true")
    modes.add_argument(
        "--cache",
        action="append",
        choices=(*CACHE_ALIASES.keys(), "all"),
        help="remove only the selected persistent cache; may be repeated",
    )
    modes.add_argument(
        "--compact-profile-failure",
        metavar="RUN_ID",
        help="discard one acknowledged failed raw trace after validating its compact summary",
    )
    modes.add_argument(
        "--prune-confirmation-caches",
        action="store_true",
        help="remove idle audio QC confirmation cache roots (build/cache/delivery-analysis/confirmation/<name>) "
        "while no orchestrator, generator or analyzer runs",
    )
    modes.add_argument(
        "--qc-v1",
        action="store_true",
        help="remove the retired v1 audio QC models, caches, corpora and evidence that the policy's "
        "qcV1Cleanup names, keeping what QC v2 still links to; --dry-run prints the plan, removal requires --yes",
    )
    modes.add_argument(
        "--qc-judging-data",
        action="store_true",
        help="remove the offline audio QC judges' models, runtimes and corpora (build/cache/qc/models, "
        "build/cache/qc/runtimes, build/cache/audio-qc-corpora, build/cache/delivery-analysis); speaker "
        "corpora cannot be rebuilt by the current tools; --dry-run prints the plan, removal requires --yes",
    )
    modes.add_argument(
        "--retired-research",
        type=Path,
        metavar="LIST",
        help="remove the finished private studies that LIST names (a JSON file in build/private/qc/archives "
        "with their saved notes and index), refusing if one changed since; --dry-run prints the plan, "
        "removal requires --yes",
    )
    modes.add_argument("--external-xcode", action="store_true")
    modes.add_argument("--clobber", action="store_true")
    parser.add_argument("--ui-keep", type=int, default=1)
    parser.add_argument(
        "--quick",
        action="store_true",
        help="with --prune-ui-results: skip the repository-wide size measurement and inventory, "
        "which walk the whole tree; a UI lane prunes this way after every run",
    )
    parser.add_argument(
        "--older-than-hours",
        type=float,
        metavar="HOURS",
        help="with --prune-confirmation-caches: how long nothing in a root must have changed "
        "(default: the policy's minimumIdleHours; 0 drops the age condition, never the lock or lsof checks)",
    )
    parser.add_argument("--yes", action="store_true")
    parser.add_argument("--dry-run", "-n", action="store_true")
    args = parser.parse_args()
    if args.ui_keep < 1:
        parser.error("--ui-keep must be at least 1")
    if args.older_than_hours is not None:
        if not args.prune_confirmation_caches:
            parser.error("--older-than-hours is valid only with --prune-confirmation-caches")
        if not args.older_than_hours >= 0:
            parser.error("--older-than-hours must be zero or more")
    selected = sum(
        bool(value)
        for value in (
            args.routine, args.aggressive, args.prune_ui_results, args.dist,
            args.models, bool(args.cache), bool(args.compact_profile_failure),
            args.prune_confirmation_caches, args.qc_v1, args.qc_judging_data,
            bool(args.retired_research), args.external_xcode, args.clobber,
        )
    )
    if args.aggressive and args.routine:
        selected -= 1
    if selected > 1:
        parser.error("cleanup modes are mutually exclusive")
    if args.ui_keep != 1 and not args.prune_ui_results:
        parser.error("--ui-keep is valid only with --prune-ui-results")
    if args.quick and not args.prune_ui_results:
        parser.error("--quick is valid only with --prune-ui-results")
    if (args.external_xcode or args.clobber) and not args.yes:
        parser.error("--external-xcode and --clobber require --yes")
    if args.qc_v1 and not (args.dry_run or args.yes):
        parser.error("--qc-v1 requires --dry-run to print the plan or --yes to remove")
    if args.qc_judging_data and not (args.dry_run or args.yes):
        parser.error("--qc-judging-data requires --dry-run to print the plan or --yes to remove")
    if args.retired_research and not (args.dry_run or args.yes):
        parser.error("--retired-research requires --dry-run to print the plan or --yes to remove")
    if args.yes and not (
        args.external_xcode or args.clobber or args.qc_v1 or args.qc_judging_data or args.retired_research
    ):
        parser.error(
            "--yes is valid only with --external-xcode, --clobber, --qc-v1, --qc-judging-data or --retired-research"
        )
    return args


def main() -> int:
    args = parse_arguments()
    try:
        policy = load_policy()
        # A lane's per-run prune touches only the UI results; measuring and
        # listing the whole tree three times cost it ~27 s on every run.
        before = 0 if args.quick else allocated_bytes(REPO_ROOT)
        if not args.quick:
            inventory(policy)
        any_mode = any(
            (
                args.routine, args.aggressive, args.prune_ui_results, args.dist,
                args.models, bool(args.cache), bool(args.compact_profile_failure),
                args.prune_confirmation_caches, args.qc_v1, args.qc_judging_data,
                bool(args.retired_research), args.external_xcode, args.clobber,
            )
        )
        if not any_mode:
            if args.dry_run:
                print("dryRun=true (inventory only; no cleanup mode selected)")
            return 0
        cleaner = Cleaner(dry_run=args.dry_run)
        by_env = {entry.get("env"): entry for entry in policy_entries(policy)}
        ui_retention = policy["childRetention"]["uiResults"]
        if args.prune_ui_results:
            prune_ui(
                cleaner,
                managed_path(by_env["QVOICE_ARTIFACTS_UI_TESTS"]),
                keep_passing=args.ui_keep,
                keep_failures=ui_retention["keepUnresolvedFailuresPerPlatformLane"],
                lanes=ui_retention["lanes"],
            )
        elif args.routine or args.aggressive:
            cleanup_entries = policy_entries(policy, cleanup="routine")
            if args.aggressive:
                cleanup_entries += policy_entries(policy, cleanup="aggressive")
            assert_no_active_build(policy)
            assert_paths_idle(managed_path(entry) for entry in cleanup_entries)
            aggressive_links = (
                validated_public_links(
                    policy,
                    {
                        entry.get("id")
                        for entry in policy_entries(policy, cleanup="aggressive")
                    },
                )
                if args.aggressive
                else []
            )
            for entry in policy_entries(policy, cleanup="routine"):
                cleaner.remove(managed_path(entry), reason="routine")
            compact_profile_failures(
                cleaner,
                REPO_ROOT / "build" / "artifacts",
                keep_failures=policy["childRetention"]["profiles"][
                    "keepFailedPerPlatformKind"
                ],
            )
            prune_ui(
                cleaner,
                managed_path(by_env["QVOICE_ARTIFACTS_UI_TESTS"]),
                keep_passing=ui_retention["keepPassingPerPlatformLane"],
                keep_failures=ui_retention["keepUnresolvedFailuresPerPlatformLane"],
                lanes=ui_retention["lanes"],
            )
            if args.aggressive:
                for entry in policy_entries(policy, cleanup="aggressive"):
                    cleaner.remove(managed_path(entry), reason="aggressive")
                for link_path in aggressive_links:
                    cleaner.remove(link_path, reason="aggressive-public-link")
        elif args.dist:
            for entry in policy_entries(policy, cleanup="dist"):
                cleaner.remove(managed_path(entry), reason="distribution")
        elif args.models:
            remove_models(cleaner)
        elif args.cache:
            remove_selected_caches(cleaner, policy, args.cache)
        elif args.compact_profile_failure:
            compact_named_profile_failure(
                cleaner,
                REPO_ROOT / "build" / "artifacts",
                args.compact_profile_failure,
            )
        elif args.prune_confirmation_caches:
            prune_confirmation_caches(cleaner, policy, older_than_hours=args.older_than_hours)
        elif args.qc_v1:
            remove_qc_v1(cleaner, policy)
        elif args.qc_judging_data:
            remove_qc_judging_data(cleaner, policy)
        elif args.retired_research:
            remove_retired_research(cleaner, policy, args.retired_research)
        elif args.external_xcode:
            remove_external_xcode(cleaner, policy)
        elif args.clobber:
            cleaner.remove(REPO_ROOT / "build", allow_build_root=True, reason="clobber")
            for migration in policy.get("migrations") or []:
                source = REPO_ROOT / str(migration.get("source", ""))
                if source.parts[-1:] == (".build",) and source.exists():
                    if tracked_paths_below(source):
                        raise CleanupError(f"clobber refuses tracked generated path: {source}")
                    size = allocated_bytes(source)
                    cleaner.planned += size
                    verb = "would-remove" if cleaner.dry_run else "removed"
                    print(f"{verb}: bytes={size} human={human_bytes(size)} path={source} reason=clobber")
                    if not cleaner.dry_run:
                        shutil.rmtree(source)

        if args.quick:
            print("==> Cleanup summary")
            print(f"plannedReclaimBytes={cleaner.planned}")
            print(f"dryRun={'true' if args.dry_run else 'false'}")
            return 0
        after = before if args.dry_run else allocated_bytes(REPO_ROOT)
        reclaimed = max(0, before - after)
        print("==> Cleanup summary")
        print(f"repositoryBytesBefore={before}")
        print(f"plannedReclaimBytes={cleaner.planned}")
        print(f"dryRun={'true' if args.dry_run else 'false'}")
        if not args.dry_run:
            print(f"repositoryReclaimedBytes={reclaimed}")
            print(f"repositoryBytesAfter={after}")
        print(f"shippedModelsPreserved={SHIPPED_MODELS}")
        return 0
    except CleanupError as error:
        print(f"build cleanup error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
