#!/usr/bin/env python3
"""Unit tests for ios_coredevice_probe.py — offline JSON fixtures only."""

from __future__ import annotations

import json
import sys
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "lib"))

import ios_coredevice_probe as probe  # noqa: E402

FIXTURES = ROOT / "Tests" / "DeviceProbeFixtures"


class CoreDeviceProbeTests(unittest.TestCase):
    def test_connected_device(self) -> None:
        data = json.loads((FIXTURES / "devicectl-list-connected.json").read_text())
        dev = probe.pick_device(data, "00000000-0000-0000-0000-000000000001")
        self.assertIsNotNone(dev)
        summary = probe.summarize_device(dev)
        self.assertTrue(summary["availableForDevelopment"])
        self.assertEqual(summary["tunnelState"], "connected")

    def test_two_connected_devices_are_ambiguous_without_an_explicit_id(self) -> None:
        data = json.loads((FIXTURES / "devicectl-list-connected.json").read_text())
        devices = data["result"]["devices"]
        twin = json.loads(json.dumps(devices[0]))
        twin["identifier"] = "00000000-0000-0000-0000-000000000002"
        devices.append(twin)
        with self.assertRaisesRegex(probe.AmbiguousDeviceError, "QVOICE_IOS_DEVICE_ID"):
            probe.pick_device(data, None)
        # The explicit knob resolves it, by argument or by environment.
        self.assertEqual(probe.pick_device(data, twin["identifier"])["identifier"], twin["identifier"])
        import os
        with unittest.mock.patch.dict(os.environ, {"QVOICE_IOS_DEVICE_ID": twin["identifier"]}):
            self.assertEqual(probe.pick_device(data, None)["identifier"], twin["identifier"])
        # A single connected phone still needs no selection.
        devices.pop()
        self.assertEqual(probe.pick_device(data, None)["identifier"], devices[0]["identifier"])

    def test_physical_phone_wins_over_paired_simulator_entries(self) -> None:
        data = json.loads((FIXTURES / "devicectl-list-connected.json").read_text())
        devices = data["result"]["devices"]
        physical = devices[0]["identifier"]
        simulated = json.loads(json.dumps(devices[0]))
        simulated["identifier"] = "00000000-0000-0000-0000-00000000000A"
        simulated["hardwareProperties"] = dict(simulated.get("hardwareProperties") or {}, reality="simulated")
        simulated["connectionProperties"] = {"pairingState": "paired", "tunnelState": "disconnected",
                                             "transportType": "sameMachine"}
        devices.append(simulated)
        # The paired simulator neither makes the physical phone ambiguous nor is selectable.
        self.assertEqual(probe.pick_device(data, None)["identifier"], physical)
        self.assertIsNone(probe.pick_device(data, simulated["identifier"]))

    def test_unavailable_device(self) -> None:
        data = json.loads((FIXTURES / "devicectl-list-unavailable.json").read_text())
        dev = probe.pick_device(data, "00000000-0000-0000-0000-000000000001")
        self.assertIsNotNone(dev)
        summary = probe.summarize_device(dev)
        self.assertFalse(summary["availableForDevelopment"])

    def test_paired_network_device_with_connect_capability_is_reachable(self) -> None:
        device = {
            "identifier": "device",
            "connectionProperties": {
                "tunnelState": "disconnected",
                "pairingState": "paired",
                "transportType": "localNetwork",
            },
            "capabilities": [
                {"featureIdentifier": "com.apple.coredevice.feature.connectdevice"}
            ],
        }
        self.assertTrue(probe.summarize_device(device)["availableForDevelopment"])

    def test_wireless_probe_checks_the_live_link_and_sanitizes_the_summary(self) -> None:
        inventory = json.loads((FIXTURES / "devicectl-list-unavailable.json").read_text())
        phone = inventory["result"]["devices"][0]
        phone["capabilities"] = [{"featureIdentifier": "com.apple.coredevice.feature.connectdevice"}]
        for lock, expected in (({"state": "known", "deviceLocked": False}, True),
                               ({"state": "unknown", "error": "private failure"}, False)):
            with unittest.mock.patch.object(probe, "list_devices_json", return_value=inventory), \
                    unittest.mock.patch.object(probe, "query_lock_state", return_value=lock) as call:
                core = probe.probe_coredevice(phone["identifier"])
                call.assert_called_once_with(phone["identifier"])
                self.assertEqual(core["reachable"], expected)
                summary = probe.connection_status(core)
                self.assertIn("Wi-Fi", summary)
                for private in (phone["identifier"], phone["deviceProperties"]["name"], "private failure"):
                    self.assertNotIn(private, summary)

    def test_unpaired_and_non_phone_targets_are_ineligible_even_with_live_tunnels(self) -> None:
        data = json.loads((FIXTURES / "devicectl-list-connected.json").read_text())
        phone = data["result"]["devices"][0]
        phone["connectionProperties"]["pairingState"] = "unpaired"
        self.assertIsNone(probe.pick_device(data))
        phone["hardwareProperties"]["deviceType"] = "iPad"
        self.assertIsNone(probe.pick_device(data, phone["identifier"]))

    def test_lock_state_locked_fixture_shape(self) -> None:
        raw = json.loads((FIXTURES / "lockState-locked.json").read_text())
        lock = raw["result"]["lockState"]
        self.assertFalse(lock["unlockedSinceBoot"])
        self.assertTrue(lock["passcodeRequired"])

    def test_current_lock_is_not_historical_unlock(self) -> None:
        # A normally used phone has unlockedSinceBoot=true even after Auto-Lock.
        for nested in (False, True):
            for required in (True, False):
                with self.subTest(nested=nested, required=required):
                    fields = {"unlockedSinceBoot": True, "passcodeRequired": required}
                    raw = {"result": {"lockState": fields} if nested else fields}
                    result = probe.summarize_lock_state(raw)
                    self.assertEqual(result["state"], "known")
                    self.assertIs(result["deviceLocked"], required)
                    self.assertIs(result["unlockedSinceBoot"], True)

    def test_missing_or_malformed_current_lock_remains_unknown(self) -> None:
        for value in (None, "false", "true", 0, 1):
            with self.subTest(value=value):
                result = probe.summarize_lock_state({"result": {
                    "unlockedSinceBoot": True, "passcodeRequired": value,
                }})
                self.assertEqual(result["state"], "unknown")
                self.assertIsNone(result["deviceLocked"])

    def test_automation_readiness_does_not_use_lock_state(self) -> None:
        core = {
            "reachable": True,
            "lock": {"state": "known", "deviceLocked": True, "unlockedSinceBoot": False},
        }
        ready, blockers = probe.automation_blockers(verdict="READY", coredevice=core)
        self.assertTrue(ready)
        self.assertEqual(blockers, [])

    def test_headless_lane_does_not_use_lock_state(self) -> None:
        core = {
            "reachable": True,
            "lock": {"state": "known", "deviceLocked": True},
        }
        ready, blockers = probe.automation_blockers(verdict="READY", coredevice=core)
        self.assertTrue(ready)
        self.assertEqual(blockers, [])

    def test_automation_device_unreachable(self) -> None:
        ready, blockers = probe.automation_blockers(
            verdict="DEVICE_UNREACHABLE", coredevice={"reachable": False}
        )
        self.assertFalse(ready)
        self.assertIn("device_unreachable", blockers)


if __name__ == "__main__":
    raise SystemExit(unittest.main())
