from __future__ import annotations

import importlib.util
import plistlib
import shutil
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "ios_device_eligibility",
    SCRIPTS / "ios_device_eligibility.py",
)
assert SPEC and SPEC.loader
module = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = module
SPEC.loader.exec_module(module)


class IOSDeviceEligibilityTests(unittest.TestCase):
    def fixture(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for relative in [
            module.INFO_PLIST,
            module.POLICY_SOURCE,
            module.BOOTSTRAP_SOURCE,
            module.PROJECT,
            module.RELEASE_VERIFIER,
        ]:
            source = module.ROOT / relative
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, destination)
        return temporary, root

    def test_live_contract_passes(self) -> None:
        result = module.validate()
        self.assertEqual(result["status"], "PASS")
        self.assertEqual(
            result["requiredCapabilities"],
            ["arm64", "iphone-performance-gaming-tier"],
        )

    def test_candidate_plist_is_scoped_and_does_not_change_distribution(self) -> None:
        temporary, root = self.fixture()
        self.addCleanup(temporary.cleanup)
        root = root.resolve()
        original = (root / module.INFO_PLIST).read_bytes()
        module.write_probe_plist(root)
        self.assertEqual((root / module.INFO_PLIST).read_bytes(), original)
        public = plistlib.loads(original)
        probe = plistlib.loads((root / module.PROBE_PLIST).read_bytes())
        self.assertEqual(probe, {**public, "UIRequiredDeviceCapabilities": ["arm64", "metal"],
                                 "VocelloInternalPhoneProbe": "iPhone15,4"})
        signed = {"get-task-allow": True, "com.apple.developer.kernel.increased-memory-limit": True}
        module.verify_probe_app(probe, "iphone15", signed)
        module.verify_probe_app(public, "iphone15pro", signed)
        module.verify_probe_app(public, None, {})
        for info, target, receipt in (
            (probe, None, signed), (probe, "iphone15pro", signed), (public, "iphone15", signed),
            (probe, "iphone15", {**signed, "get-task-allow": False}),
            (probe, "iphone15", {"get-task-allow": True}),
            ({**probe, "VocelloInternalPhoneProbe": "iPhone15,5"}, "iphone15", signed),
            ({**public, "VocelloInternalPhoneProbe": "iPhone15,4"}, None, signed),
            ({**public, "UIRequiredDeviceCapabilities": {"arm64": True}}, None, signed),
        ):
            with self.assertRaises(module.EligibilityError):
                module.verify_probe_app(info, target, receipt)
        (root / module.INFO_PLIST).write_bytes(plistlib.dumps({**public, module.PROBE_MARKER: ""}))
        with self.assertRaisesRegex(module.EligibilityError, "internal probe marker"):
            module.validate(root)

    def test_internal_plist_refuses_a_redirected_scratch_directory(self) -> None:
        temporary, root = self.fixture()
        self.addCleanup(temporary.cleanup)
        root = root.resolve()
        (root / "build").symlink_to(root / "Sources", target_is_directory=True)
        with self.assertRaisesRegex(module.EligibilityError, "owned scratch"):
            module.write_probe_plist(root)

    def test_probe_requires_the_exact_unlocked_phone(self) -> None:
        device = {"identifier": "fixture", "productType": "iPhone15,4", "pairingState": "paired",
                  "reachable": True, "lock": {"deviceLocked": False}}
        module.require_destination("iphone15", "fixture", device)
        for change in ({"productType": "iPhone15,5"}, {"productType": "iPhone16,1"},
                       {"identifier": "other"}, {"pairingState": "unknown"}, {"reachable": False},
                       {"lock": {}}, {"lock": {"deviceLocked": True}}):
            with self.assertRaises(module.EligibilityError):
                module.require_destination("iphone15", "fixture", {**device, **change})
        with self.assertRaises(module.EligibilityError):
            module.require_destination("iphone15", "", device)

    def test_missing_or_extra_capability_fails_closed(self) -> None:
        for capabilities in [
            ["arm64"],
            ["arm64", "gps", "iphone-performance-gaming-tier"],
        ]:
            temporary, root = self.fixture()
            self.addCleanup(temporary.cleanup)
            path = root / module.INFO_PLIST
            payload = plistlib.loads(path.read_bytes())
            payload["UIRequiredDeviceCapabilities"] = capabilities
            path.write_bytes(plistlib.dumps(payload))
            with self.assertRaisesRegex(module.EligibilityError, "require exactly"):
                module.validate(root)

    def test_game_mode_opt_out_is_required(self) -> None:
        for value in [None, True]:
            temporary, root = self.fixture()
            self.addCleanup(temporary.cleanup)
            path = root / module.INFO_PLIST
            payload = plistlib.loads(path.read_bytes())
            if value is None:
                payload.pop("LSSupportsGameMode", None)
            else:
                payload["LSSupportsGameMode"] = value
            path.write_bytes(plistlib.dumps(payload))
            with self.assertRaisesRegex(module.EligibilityError, "LSSupportsGameMode"):
                module.validate(root)

        temporary, root = self.fixture()
        self.addCleanup(temporary.cleanup)
        verifier = root / module.RELEASE_VERIFIER
        verifier.write_text(
            verifier.read_text(encoding="utf-8").replace("LSSupportsGameMode", "RemovedGameMode"),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.EligibilityError, "Game Mode opt-out"):
            module.validate(root)

    def test_runtime_policy_drift_fails_closed(self) -> None:
        temporary, root = self.fixture()
        self.addCleanup(temporary.cleanup)
        path = root / module.POLICY_SOURCE
        path.write_text(
            path.read_text(encoding="utf-8").replace(
                '"iphone-performance-gaming-tier"', '"gps"'
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.EligibilityError, "omits"):
            module.validate(root)

        shutil.copy2(module.ROOT / module.POLICY_SOURCE, path)
        path.write_text(
            path.read_text(encoding="utf-8").replace(
                "minimumSupportedMemoryBytes", "removedMemoryFloor"
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.EligibilityError, "runtime RAM floor"):
            module.validate(root)

    def test_bootstrap_project_and_archive_verifier_are_required(self) -> None:
        temporary, root = self.fixture()
        self.addCleanup(temporary.cleanup)
        bootstrap = root / module.BOOTSTRAP_SOURCE
        bootstrap.write_text(
            bootstrap.read_text(encoding="utf-8").replace(
                "physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory", "removedMemoryArg"
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.EligibilityError, "runtime hardware guard"):
            module.validate(root)

        shutil.copy2(module.ROOT / module.BOOTSTRAP_SOURCE, bootstrap)
        bootstrap.write_text(
            bootstrap.read_text(encoding="utf-8").replace(
                "IOSDeviceEligibilityPolicy.isSupportedMachineIdentifier", "Removed.check"
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.EligibilityError, "runtime hardware guard"):
            module.validate(root)

        shutil.copy2(module.ROOT / module.BOOTSTRAP_SOURCE, bootstrap)
        project = root / module.PROJECT
        project.write_text(
            project.read_text(encoding="utf-8").replace(
                module.POLICY_SOURCE.as_posix(), "removed.swift", 1
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.EligibilityError, "VocelloiOSPolicies|both host"):
            module.validate(root)

        shutil.copy2(module.ROOT / module.PROJECT, project)
        project.write_text(project.read_text(encoding="utf-8").replace("          - Info.plist\n", "", 1),
                           encoding="utf-8")
        with self.assertRaisesRegex(module.EligibilityError, "shipping hardware policy"):
            module.validate(root)
        shutil.copy2(module.ROOT / module.PROJECT, project)
        verifier = root / module.RELEASE_VERIFIER
        verifier.write_text(
            verifier.read_text(encoding="utf-8").replace(
                "UIRequiredDeviceCapabilities", "RemovedCapabilities"
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.EligibilityError, "release verifier"):
            module.validate(root)


if __name__ == "__main__":
    unittest.main()
