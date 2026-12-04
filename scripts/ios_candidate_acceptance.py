#!/usr/bin/env python3
"""Fail-closed preinstalled-candidate helpers for scripts/ui_test.sh, not a UI driver."""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

import release_evidence
import ios_startup_reliability
from lib import jsonio  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = "com.patricedery.vocello"
TARGET = "VocelloiOSCandidateUITests"
RUNNER_ID = BUNDLE_ID + ".candidateuitests.xctrunner"
TEST = TARGET + "/VocelloiOSCandidateAcceptanceUITests/testPreinstalledCandidateNavigation"
JOURNEYS = TARGET + "/VocelloiOSCandidateJourneyUITests/"
# RF-15 rows, each a black-box journey on the installed candidate; "all" runs every row.
SCENARIOS = {
    "navigation": [TEST],
    "modes": [JOURNEYS + "testTakesInEachModeAndLanguage"],
    "clone-voice": [JOURNEYS + "testBenchmarkCloneVoiceFromDesignTake"],
    "voice-lifecycle": [JOURNEYS + "testDesignedVoiceSaveAndDelete"],
    "one-word": [JOURNEYS + "testOneWordScript"],
    "record-then-play": [JOURNEYS + "testRecordThenPlay"],
    "long-form": [JOURNEYS + "testLongFormAndSegmentRegeneration"],
    "accessibility": [JOURNEYS + "testAccessibilityAuditsAndLargestText"],
}
SCENARIOS["all"] = [test for name in list(SCENARIOS) for test in SCENARIOS[name]]
# A fresh install's first launch is its own maintainer-authorized row, never part of `all`:
# XCTest runs tests in name order, so it could not run before the rows that need a set-up app.
SCENARIOS["first-launch"] = [JOURNEYS + "testFirstLaunchOnboardingAndModels"]
# RF-66: single continuous English walkthrough for App Review screen-recording capture.
SCENARIOS["review-demo"] = [JOURNEYS + "testAppReviewDemoWalkthrough"]
# The installed binary is fixed, so a runner from a later commit still tests it
# faithfully when nothing the app is built from changed since the candidate's commit:
# its sources, its package and pins, and the project spec that sets its targets.
PRODUCT_PREFIXES = ("Sources/", "QwenVoice.xcodeproj/")
PRODUCT_FILES = ("project.yml",)
PACKAGE_MANIFEST_FILES = ("Package.swift", "Package.resolved")


def is_product_input(path: str) -> bool:
    if path.startswith(PRODUCT_PREFIXES) or path in PRODUCT_FILES:
        return True
    if path.startswith("Packages/"):
        parts = Path(path).parts
        if len(parts) < 3:
            return True
        return parts[2] == "Sources" or parts[2] in PACKAGE_MANIFEST_FILES or parts[2].startswith("Package@")
    return False


COLON_PATH_ERROR_RE = re.compile(r"(?:NSFilePath|NSURL)\s*=\s*[^\r\n]*:[^\r\n]*(?:spindump|CrashReporter)", re.IGNORECASE)


def _is_colon_filename_transfer_error(log_text: str) -> bool:
    """iOS 27.2+ writes `HH:MM.spindump.txt` in systemCrashLogs; macOS Cocoa maps `:` to `/`
    and aborts recursive `devicectl device copy from --source .` with NSCocoaErrorDomain 260."""
    return "NSCocoaErrorDomain error 260" in log_text and (
        bool(COLON_PATH_ERROR_RE.search(log_text))
        or bool(re.search(r"NSFilePath\s*=\s*/[^\r\n]*:", log_text))
    )


def _safe_relative_crash_path(raw_path: str) -> Path:
    relative = Path(raw_path)
    if not raw_path or relative.is_absolute() or ".." in relative.parts:
        raise ValueError(f"unsafe systemCrashLogs relativePath: {raw_path!r}")
    return relative


def _snapshot_crashes_per_file(device: str, destination: Path, raw: Path) -> None:
    shutil.rmtree(raw)
    raw.mkdir()
    inventory_path = destination / "inventory.json"
    with (destination / "inventory.log").open("wb") as log:
        subprocess.run(
            ["xcrun", "devicectl", "device", "info", "files", "--device", device,
             "--domain-type", "systemCrashLogs", "--json-output", str(inventory_path), "--quiet"],
            stdout=log, stderr=log, check=True, timeout=60,
        )
    entries = read_json(inventory_path).get("result", {}).get("files")
    if not isinstance(entries, list):
        raise ValueError("systemCrashLogs inventory is missing")
    transferable: list[Path] = []
    skipped: list[dict] = []
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        resources = entry.get("resources") or {}
        if resources.get("isDirectory") or resources.get("isSymbolicLink"):
            continue
        raw_rel = entry.get("relativePath") or entry.get("name") or ""
        if not isinstance(raw_rel, str) or not raw_rel:
            continue
        if ":" in raw_rel:
            meta = entry.get("metadata") or {}
            skipped.append({
                "relativePath": raw_rel,
                "size": meta.get("size"),
                "lastModDate": meta.get("lastModDate"),
            })
            continue
        transferable.append(_safe_relative_crash_path(raw_rel))
    release_evidence.atomic_write(
        destination / "skipped-untransferable.json",
        json.dumps(sorted(skipped, key=lambda item: item["relativePath"]), indent=2).encode(),
    )

    def copy_one(relative: Path) -> None:
        target = raw / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["xcrun", "devicectl", "device", "copy", "from", "--device", device,
             "--domain-type", "systemCrashLogs", "--source", relative.as_posix(),
             "--destination", str(target), "--timeout", "30", "--quiet"],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True, timeout=45,
        )

    with ThreadPoolExecutor(max_workers=4) as pool:
        for _ in pool.map(copy_one, transferable):
            pass


def snapshot_crashes(device: str, destination: Path) -> None:
    """Use system reports, never distribution-app private container access."""
    destination.mkdir(parents=True, exist_ok=False)
    raw = destination / "raw"
    raw.mkdir()
    log_path = destination / "collection.log"
    try:
        with log_path.open("wb") as log:
            subprocess.run(["xcrun", "devicectl", "device", "copy", "from", "--device", device,
                            "--domain-type", "systemCrashLogs", "--source", ".",
                            "--destination", str(raw), "--timeout", "60", "--quiet"],
                           stdout=log, stderr=log, check=True, timeout=75)
    except subprocess.CalledProcessError:
        log_text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.is_file() else ""
        if not _is_colon_filename_transfer_error(log_text):
            raise
        _snapshot_crashes_per_file(device, destination, raw)
    hashes = sorted({digest(path) for path in raw.rglob("*") if path.is_file()})
    release_evidence.atomic_write(destination / "hashes.json", json.dumps(hashes).encode())


def crash_delta(before: Path, after: Path, output: Path) -> dict:
    old = set(json.loads((before / "hashes.json").read_text()))
    current = {digest(path): path for path in (after / "raw").rglob("*") if path.is_file()}
    if set(current) != set(json.loads((after / "hashes.json").read_text())):
        raise ValueError("crash snapshot drift")
    delta = output.parent / "new-system-reports"
    delta.mkdir(exist_ok=False)
    for sha in current.keys() - old:
        release_evidence.atomic_write(delta / f"{sha}.ips", current[sha].read_bytes())
    summary = ios_startup_reliability.sanitize_system_crashes(
        delta, output.parent / "candidate-crash-summary.json", {"Vocello", BUNDLE_ID, RUNNER_ID, TARGET + "-Runner"})
    return {"schemaVersion": 1, "newReportCount": len(current.keys() - old),
            "newReportSHA256": sorted(current.keys() - old), "sanitized": summary,
            # Unclassified system reports are not silently counted as a clean run.
            "status": "passed" if not current.keys() - old else "requires-review"}


digest = jsonio.sha256_file


def read_json(path: Path) -> dict:
    value = json.loads(path.read_text())
    if not isinstance(value, dict):
        raise ValueError("expected an object")
    return value


def candidate_identity(directory: Path, root: Path = ROOT) -> dict:
    # Reuse the complete command-bound artifact validator. A hand-authored PASS
    # or a build number alone is never permission to qualify a candidate.
    evidence = release_evidence.validate(directory)
    release = evidence["release"]
    if release["platform"] != "ios":
        raise ValueError("candidate evidence is not iOS")
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
    dirty = subprocess.check_output(["git", "status", "--porcelain"], cwd=root, text=True).strip()
    if dirty:
        raise ValueError("candidate tests require a clean source tree")
    relation = runner_relation(release["commitSHA"], commit, root)
    verified = read_json(directory / release_evidence.IOS_ARTIFACT_VERIFICATION_NAME)
    expected = verified["expectedIdentity"]
    if expected["bundleIdentifier"] != BUNDLE_ID:
        raise ValueError("unexpected candidate bundle identifier")
    return {
        "schemaVersion": 1, "evidenceClass": "preinstalled-candidate-black-box",
        "sourceCommit": release["commitSHA"], "runnerCommit": commit, "runnerRelation": relation,
        "tag": release["tag"], "bundleIdentifier": BUNDLE_ID,
        "marketingVersion": expected["marketingVersion"], "buildNumber": expected["buildNumber"],
        "releaseEvidenceSHA256": digest(directory / release_evidence.EVIDENCE_NAME),
        "artifactVerificationSHA256": digest(directory / release_evidence.IOS_ARTIFACT_VERIFICATION_NAME),
        "ipaSHA256": verified["artifact"]["ipaSHA256"],
        "bindingMethod": "unique-version-build-and-non-development-origin",
        "installedBinaryDigestObserved": False,
    }


def runner_relation(candidate: str, head: str, root: Path) -> str:
    if head == candidate:
        return "exact"
    ancestor = subprocess.run(["git", "merge-base", "--is-ancestor", candidate, head], cwd=root)
    if ancestor.returncode != 0:
        raise ValueError("the runner source does not descend from the candidate commit")
    # Without renames a move out of Sources/ names both paths; -z keeps every byte.
    changed = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z", candidate, head],
                                      cwd=root, text=True).split("\0")
    if any(is_product_input(path) for path in changed if path):
        raise ValueError("product inputs changed since the candidate commit")
    return "test-only-descendant"


def installed_identity(apps: dict, expected: dict, attestation: str | None = None) -> dict:
    """The installed candidate's identity. Its origin is proven by CoreDevice (`builtByDeveloper` false)
    or, where CoreDevice reports the maintainer's own TestFlight build as a developer app, by the
    maintainer's recorded attestation; version and build are checked either way."""
    rows = apps.get("result", {}).get("apps")
    if not isinstance(rows, list):
        raise ValueError("CoreDevice application inventory is missing")
    matches = [row for row in rows if isinstance(row, dict) and row.get("bundleIdentifier") == BUNDLE_ID]
    if len(matches) != 1:
        raise ValueError("candidate application is missing or ambiguous")
    app = matches[0]
    if (app.get("version") != expected["marketingVersion"]
            or app.get("bundleVersion") != expected["buildNumber"]):
        raise ValueError("installed candidate version/build differs from approved evidence")
    # CoreDevice's `devicectl device info apps` names the origin `builtByDeveloper` (Xcode 27.1);
    # a row without it is of unknown origin, and unknown origin fails closed. On a phone paired for
    # development it also reports the team's own TestFlight build as a developer app (2026-10-24),
    # so only the maintainer's attestation, recorded with the observed value, can stand in for it.
    observed = app.get("builtByDeveloper")
    value = {"bundleIdentifier": BUNDLE_ID, "marketingVersion": app["version"],
             "buildNumber": app["bundleVersion"], "builtByDeveloper": observed}
    if observed is False:
        return {**value, "originProof": "coredevice"}
    if attestation is None:
        raise ValueError("development installation or unknown application origin is prohibited")
    if not attestation.strip() or len(attestation) > 300 or any(c in attestation for c in "\r\n\0"):
        raise ValueError("an origin attestation is one line of at most 300 characters")
    return {**value, "originProof": "maintainer-attestation", "originAttestation": attestation.strip()}


def validate_results(summary: dict, attachments: Path, identity: dict, scenario: str = "navigation") -> dict:
    expected = sorted(test.split("/", 1)[1] for test in SCENARIOS[scenario])
    tests = summary.get("tests")
    if (not isinstance(tests, list) or not all(isinstance(test, dict) for test in tests)
            or sorted(f"{test.get('suite')}/{test.get('test')}" for test in tests) != expected
            or any(test.get("verdict") != "passed" for test in tests)):
        raise ValueError("every candidate journey in the scenario must execute and pass exactly once")
    matched = []
    for path in attachments.rglob("*"):
        if not path.is_file() or path.stat().st_size > 65536:
            continue
        try:
            if json.loads(path.read_bytes()) == identity:
                matched.append(digest(path))
        except (ValueError, UnicodeError):
            continue
    if not matched:
        raise ValueError("candidate runner identity attachment was not collected")
    return {"schemaVersion": 2, "evidenceClass": "preinstalled-candidate-black-box",
            "scenario": scenario, "scope": "visible-ui-journeys-only", "status": "passed",
            "tests": expected, "testCount": len(expected),
            "identityAttachmentSHA256": sorted(set(matched))}


def runner_configuration(payload: dict, runner_info: dict, identity: dict, scenario: str = "navigation") -> dict:
    """Xcode's documented UseDestinationArtifacts prohibits installation during test."""
    if set(payload) != {TARGET, "__xctestrun_metadata__"}:
        raise ValueError("candidate xctestrun must contain only the standalone candidate runner")
    version = payload["__xctestrun_metadata__"].get("FormatVersion")
    if type(version) is not int or version != 1:
        raise ValueError("unsupported xctestrun version requires an explicit migration")
    if runner_info.get("CFBundleIdentifier") != RUNNER_ID:
        raise ValueError("refusing to install any bundle other than the candidate test runner")
    target = dict(payload[TARGET])
    if target.get("IsUITestBundle") is not True:
        raise ValueError("candidate runner must be a UI test bundle")
    # Any target app build dependency indicates the wrong scheme was used.
    if target.get("UITargetAppPath") or target.get("UITargetAppBundleIdentifier"):
        raise ValueError("candidate runner must be built without a target application")
    for path in target.get("DependentProductPaths", []):
        if f"{TARGET}-Runner.app" not in path:
            raise ValueError("candidate build contains a non-runner product dependency")
    for field in ("TestHostPath", "TestBundlePath", "UITargetAppPath", "DependentProductPaths"):
        target.pop(field, None)
    target.update({
        "UseDestinationArtifacts": True,
        "TestHostBundleIdentifier": RUNNER_ID,
        "TestBundleDestinationRelativePath": f"__TESTHOST__/PlugIns/{TARGET}.xctest",
        "UITargetAppBundleIdentifier": BUNDLE_ID,
        "OnlyTestIdentifiers": [test.split("/", 1)[1] for test in SCENARIOS[scenario]],
        "CommandLineArguments": [], "UITargetAppCommandLineArguments": [],
        "UITargetAppEnvironmentVariables": {},
        "EnvironmentVariables": {"VOCELLO_CANDIDATE_IDENTITY": base64.b64encode(
            json.dumps(identity, sort_keys=True).encode()).decode()},
        "TestingEnvironmentVariables": {
            "DYLD_FRAMEWORK_PATH": "__TESTHOST__/Frameworks",
            "DYLD_LIBRARY_PATH": "__TESTHOST__/Frameworks",
        },
    })
    # Repetition/retry settings must not survive a modified build scheme.
    for field in ("TestIterations", "RetryTestsOnFailure", "RunTestsUntilFailure", "MaximumTestRepetitions"):
        target.pop(field, None)
    return {TARGET: target, "__xctestrun_metadata__": payload["__xctestrun_metadata__"]}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    identity = sub.add_parser("identity")
    identity.add_argument("--evidence", required=True, type=Path)
    identity.add_argument("--output", required=True, type=Path)
    installed = sub.add_parser("installed")
    installed.add_argument("--apps", required=True, type=Path)
    installed.add_argument("--identity", required=True, type=Path)
    installed.add_argument("--output", required=True, type=Path)
    installed.add_argument("--origin-attestation")
    prepare = sub.add_parser("prepare-runner")
    prepare.add_argument("--xctestrun", required=True, type=Path)
    prepare.add_argument("--runner", required=True, type=Path)
    prepare.add_argument("--identity", required=True, type=Path)
    prepare.add_argument("--output", required=True, type=Path)
    prepare.add_argument("--scenario", choices=sorted(SCENARIOS), default="navigation")
    snapshot = sub.add_parser("snapshot-crashes")
    snapshot.add_argument("--device", required=True)
    snapshot.add_argument("--output", required=True, type=Path)
    delta = sub.add_parser("crash-delta")
    delta.add_argument("--before", required=True, type=Path)
    delta.add_argument("--after", required=True, type=Path)
    delta.add_argument("--output", required=True, type=Path)
    results = sub.add_parser("validate-results")
    results.add_argument("--summary", required=True, type=Path)
    results.add_argument("--attachments", required=True, type=Path)
    results.add_argument("--identity", required=True, type=Path)
    results.add_argument("--output", required=True, type=Path)
    results.add_argument("--scenario", choices=sorted(SCENARIOS), default="navigation")
    args = parser.parse_args()
    try:
        if args.output.exists():
            raise ValueError("refusing to overwrite retained candidate evidence")
        if args.command == "snapshot-crashes":
            snapshot_crashes(args.device, args.output)
            return 0
        if args.command == "validate-results":
            value = validate_results(read_json(args.summary), args.attachments, read_json(args.identity),
                                     args.scenario)
        elif args.command == "crash-delta":
            value = crash_delta(args.before, args.after, args.output)
        elif args.command == "identity":
            value = candidate_identity(args.evidence.resolve())
        elif args.command == "installed":
            value = installed_identity(read_json(args.apps), read_json(args.identity), args.origin_attestation)
        else:
            value = runner_configuration(plistlib.loads(args.xctestrun.read_bytes()),
                                         plistlib.loads((args.runner / "Info.plist").read_bytes()),
                                         read_json(args.identity), args.scenario)
            release_evidence.atomic_write(args.output, plistlib.dumps(value))
            print("Candidate runner: destination artifacts only; target installation disabled")
            return 0
        release_evidence.atomic_write(args.output, (json.dumps(value, indent=2, sort_keys=True) + "\n").encode())
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        # Account/device payloads and filesystem paths are never echoed.
        print(f"Candidate acceptance refused ({type(error).__name__}); inspect untracked inputs.")
        return 1
    if value.get("status") == "requires-review":
        print("New system crash reports require review; not a clean candidate run.")
        return 1
    print("Candidate check: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
