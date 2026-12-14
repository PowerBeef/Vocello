#!/usr/bin/env python3
"""Validate iOS App Store installation eligibility against the runtime hardware floor."""

from __future__ import annotations

import argparse
import os
import plistlib
import subprocess
import tempfile
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent.parent
INFO_PLIST = Path("Sources/iOS/Info.plist")
POLICY_SOURCE = Path("Sources/iOSSupport/Services/IOSDeviceEligibilityPolicy.swift")
BOOTSTRAP_SOURCE = Path("Sources/iOS/IOSAppBootstrap.swift")
PROJECT = Path("project.yml")
RELEASE_VERIFIER = Path("scripts/verify_ios_release_artifacts.py")
EXPECTED_CAPABILITIES = ("arm64", "iphone-performance-gaming-tier")
PROBE_MODELS = {"iphone17pro": "iPhone18,1", "iphone15pro": "iPhone16,1", "iphone15": "iPhone15,4"}
PROBE_MARKER = "VocelloInternalPhoneProbe"
PROBE_PLIST = Path("build/scratch/transient/iphone15-probe/Info.plist")


class EligibilityError(ValueError):
    pass


def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as error:
        raise EligibilityError(f"cannot read {path.name}") from error


def validate(root: Path = ROOT) -> dict[str, object]:
    try:
        info = plistlib.loads((root / INFO_PLIST).read_bytes())
    except (OSError, plistlib.InvalidFileException) as error:
        raise EligibilityError("cannot read the iOS Info.plist") from error
    capabilities = info.get("UIRequiredDeviceCapabilities")
    if not isinstance(capabilities, list) or not all(isinstance(item, str) for item in capabilities):
        raise EligibilityError("UIRequiredDeviceCapabilities must be a string array")
    if tuple(sorted(capabilities)) != tuple(sorted(EXPECTED_CAPABILITIES)):
        raise EligibilityError(
            "Info.plist must require exactly arm64 and iphone-performance-gaming-tier"
        )
    # The gaming-tier capability makes iOS treat the app as a game and announce Game Mode at
    # every launch; Vocello is not a game, so it opts out (RF-37).
    if info.get("LSSupportsGameMode") is not False:
        raise EligibilityError("Info.plist must set LSSupportsGameMode to NO")
    if PROBE_MARKER in info:
        raise EligibilityError("internal probe marker in the distribution plist")

    policy = _read(root / POLICY_SOURCE)
    for literal in EXPECTED_CAPABILITIES:
        if f'"{literal}"' not in policy:
            raise EligibilityError(f"Swift eligibility policy omits {literal}")
    required_identifiers = ('identifier == "iPhone16,1"', 'identifier == "iPhone16,2"')
    if any(fragment not in policy for fragment in required_identifiers):
        raise EligibilityError("Swift eligibility policy does not admit both iPhone 15 Pro identifiers")
    if '(majorVersion ?? 0) >= 17' not in policy:
        raise EligibilityError("Swift eligibility policy does not admit later iPhone generations")
    if 'identifier.hasPrefix("iPad")' not in policy:
        raise EligibilityError("Swift eligibility policy does not admit eligible gaming-tier iPads")
    if 'minimumHardwareModel = "iPhone 15 Pro"' not in policy:
        raise EligibilityError("Swift minimum hardware model differs from the governed floor")
    if "minimumSupportedMemoryBytes" not in policy:
        raise EligibilityError("Swift eligibility policy does not pair iPad16+ with a runtime RAM floor")

    bootstrap = _read(root / BOOTSTRAP_SOURCE)
    if (
        "IOSDeviceEligibilityPolicy.isSupportedMachineIdentifier(" not in bootstrap
        or "machineIdentifier()" not in bootstrap
        or "physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory" not in bootstrap
    ):
        raise EligibilityError("runtime hardware guard does not delegate to the governed policy")
    if "IOSDeviceEligibilityPolicy.minimumHardwareModel" not in bootstrap:
        raise EligibilityError("unsupported-device copy does not use the governed minimum model")

    project = _read(root / PROJECT)
    if ("QVOICE_IOS_APP_INFO_PLIST: Sources/iOS/Info.plist" not in project
            or "INFOPLIST_FILE: $(QVOICE_IOS_APP_INFO_PLIST)" not in project
            or "- path: Sources/iOS\n        excludes:\n          - Info.plist\n" not in project
            or "VOCELLO_IPHONE15_PROBE" in project
            or project.count("$(QVOICE_IOS_PROBE_SWIFT_FLAG)") != 1):
        raise EligibilityError("the project must default to the shipping hardware policy")
    if ("#if VOCELLO_IPHONE15_PROBE" not in bootstrap
            or "#if !VOCELLO_INTERNAL_DIAGNOSTICS || !QVOICE_DEVICE_DIAGNOSTICS" not in bootstrap
            or 'machineIdentifier() == "iPhone15,4"' not in bootstrap
            or PROBE_MARKER not in bootstrap):
        raise EligibilityError("the development-only hardware probe is not isolated")
    source_path = POLICY_SOURCE.as_posix()
    compiled_in_ios_policies = (
        project.count(source_path) == 1
        and project.count("- target: VocelloiOSPolicies") == 3
    )
    if not compiled_in_ios_policies and project.count(source_path) != 2:
        raise EligibilityError(
            "eligibility policy must compile in VocelloiOSPolicies (linked by VocelloiOS, host and generic-iOS logic tests)"
        )

    verifier = _read(root / RELEASE_VERIFIER)
    if "REQUIRED_DEVICE_CAPABILITIES" not in verifier or "UIRequiredDeviceCapabilities" not in verifier:
        raise EligibilityError("release verifier does not enforce archived device capabilities")
    if "LSSupportsGameMode" not in verifier:
        raise EligibilityError("release verifier does not enforce the archived Game Mode opt-out")
    if PROBE_MARKER not in verifier:
        raise EligibilityError("release verifier does not reject internal probes")

    return {
        "schemaVersion": 1,
        "status": "PASS",
        "minimumHardware": "iPhone 15 Pro or newer",
        "requiredCapabilities": list(EXPECTED_CAPABILITIES),
        "gameMode": False,
        "runtimeGuard": True,
        "archiveVerification": True,
    }


def require_destination(probe: str, selected: str, core: dict[str, Any]) -> None:
    """Use only an explicitly designated, paired, responsive physical phone."""
    if not selected or core.get("identifier") != selected or core.get("productType") != PROBE_MODELS[probe]:
        raise EligibilityError("the selected physical iPhone does not match the requested experiment")
    if (core.get("reachable") is not True or core.get("pairingState") != "paired"
            or (core.get("lock") or {}).get("deviceLocked") is not False):
        raise EligibilityError("the designated iPhone must be paired, responding and unlocked")


def write_probe_plist(root: Path) -> None:
    """Only the app target in the explicitly requested A16 test consumes this file."""
    validate(root)
    target = root / PROBE_PLIST
    if target.resolve() != target or target.is_symlink():
        raise EligibilityError("the internal plist must stay inside the owned scratch directory")
    info = plistlib.loads((root / INFO_PLIST).read_bytes())
    info["UIRequiredDeviceCapabilities"] = ["arm64", "metal"]
    info[PROBE_MARKER] = PROBE_MODELS["iphone15"]
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as stream:
        plistlib.dump(info, stream)
    Path(stream.name).replace(target)


def verify_probe_app(info: dict[str, Any], probe: str | None, entitlements: dict[str, Any]) -> None:
    candidate = probe == "iphone15"
    capabilities = ("arm64", "metal") if candidate else EXPECTED_CAPABILITIES
    actual = info.get("UIRequiredDeviceCapabilities")
    if (not isinstance(actual, list) or not all(isinstance(item, str) for item in actual)
            or tuple(sorted(actual)) != capabilities
            or info.get("LSSupportsGameMode") is not False
            or (candidate and info.get(PROBE_MARKER) != PROBE_MODELS["iphone15"])
            or (not candidate and PROBE_MARKER in info)):
        raise EligibilityError("unexpected installation requirements or internal probe marker")
    if probe and (entitlements.get("get-task-allow") is not True
                  or entitlements.get("com.apple.developer.kernel.increased-memory-limit") is not True):
        raise EligibilityError("the experiment requires development signing and the increased memory limit")


def check_install(app: Path, probe: str | None) -> None:
    info = plistlib.loads((app / "Info.plist").read_bytes())
    entitlements = {}
    if probe:
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(app)], check=True, capture_output=True)
        signed = subprocess.run(
            ["/usr/bin/codesign", "-d", "--entitlements", ":-", str(app)], check=True, capture_output=True
        )
        entitlements = plistlib.loads(signed.stdout)
    if not isinstance(info, dict) or not isinstance(entitlements, dict):
        raise EligibilityError("invalid product metadata")
    verify_probe_app(info, probe, entitlements)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("validate", "prepare-probe", "check-install"))
    parser.add_argument("--probe", choices=tuple(PROBE_MODELS))
    parser.add_argument("--app", type=Path)
    parser.add_argument("--root", type=Path, default=ROOT)
    arguments = parser.parse_args()
    root = arguments.root.resolve()
    try:
        if arguments.command == "prepare-probe" and not arguments.probe:
            parser.error("prepare-probe requires --probe")
        if arguments.command != "validate" and arguments.probe:
            from lib.ios_coredevice_probe import probe_coredevice

            selected = os.environ.get("QVOICE_IOS_DEVICE_ID", "")
            if not selected:
                raise EligibilityError("set QVOICE_IOS_DEVICE_ID to the designated physical iPhone")
            require_destination(arguments.probe, selected, probe_coredevice(selected))
        if arguments.command == "prepare-probe":
            if arguments.probe == "iphone15":
                write_probe_plist(root)
            else:
                validate(root)
            return 0
        if arguments.command == "check-install":
            if not arguments.app:
                parser.error("check-install requires --app")
            check_install(arguments.app, arguments.probe)
            return 0
        result = validate(root)
    except (OSError, plistlib.InvalidFileException, subprocess.SubprocessError):
        print("iOS device eligibility: cannot verify the local product or its signature")
        return 1
    except EligibilityError as error:
        print(f"iOS device eligibility: FAIL\n{error}")
        return 1
    required_capabilities = result["requiredCapabilities"]
    assert isinstance(required_capabilities, list)
    capability_labels = [str(item) for item in required_capabilities]
    print(
        "iOS device eligibility: PASS "
        f"({', '.join(capability_labels)}; {result['minimumHardware']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
