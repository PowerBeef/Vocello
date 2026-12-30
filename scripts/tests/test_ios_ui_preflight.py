"""The iPhone UI readiness preflight (audit P1-2) over the shipped ui_test.sh function."""

from __future__ import annotations

import hashlib
import json
import unittest

from shell_stubs import UIFunctionShell, quote


def probe(**fields: object) -> dict[str, object]:
    value: dict[str, object] = {
        "reachable": True, "identifier": "fixture-device", "availableForDevelopment": True,
        "lock": {"state": "known", "deviceLocked": False},
    }
    value.update(fields)
    return value


class IOSCrashSnapshotTests(unittest.TestCase):
    """The list of crash reports on the phone before and after a run."""

    def snapshot(self, copy: str):
        shell = UIFunctionShell(self)
        shell.tool("xcrun", 'while (( $# )); do case "$1" in --destination) out="$2" ;; esac; shift; done\n' + copy)
        completed = shell.run(
            ("snapshot_ios_crashes",),
            "device=fixture-device BUNDLE_ID_IOS=fixture.app\nsnapshot_ios_crashes \"$PWD/before\"\n",
        )
        hashes = shell.path / "before/hashes.txt"
        return completed, hashes.read_text(encoding="utf-8") if hashes.exists() else None

    def test_a_phone_without_a_crash_folder_has_no_crashes(self) -> None:
        source = "Library/Caches/Vocello/diagnostics/crashes"
        for message in (f"Failed to retrieve the file node for {source} (CoreDeviceError error 7000)",
                        f"There is nothing at the path ?{source}? on the device. (CoreDeviceError error 7005)"):
            with self.subTest(message=message):
                completed, hashes = self.snapshot(f"echo {quote(message)} >&2; exit 1")
                self.assertEqual((completed.returncode, hashes), (0, ""), completed.stderr)

    def test_a_failed_transfer_is_not_an_empty_list(self) -> None:
        completed, hashes = self.snapshot("echo timeout >&2; exit 1")
        self.assertEqual((completed.returncode, hashes), (1, None))
        self.assertIn("could not collect the iPhone crash snapshot", completed.stderr)

    def test_each_report_gets_its_hash(self) -> None:
        completed, hashes = self.snapshot('mkdir -p "$out/crashes"; printf report >"$out/crashes/one.ips"')
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(hashes, f"{hashlib.sha256(b'report').hexdigest()}  crashes/one.ips\n")


class IOSUIPreflightTests(unittest.TestCase):
    def run_preflight(self, reported: dict[str, object], team: str = "TEAMFIXTURE",
                      mirroring: bool = False, signing_ok: bool = True):
        shell = UIFunctionShell(self)
        shell.helper("scripts/lib/ios_signing_identity.py", "exit 0" if signing_ok else "exit 1")
        # Always stubbed: the real check would read this Mac's process list.
        body = (
            f"ROOT_DIR={quote(shell.path)}\n"
            "lane=smoke\n"
            "no_publish=0\n"
            f"ios_mirroring_running() {{ return {0 if mirroring else 1}; }}\n"
            f"ios_probe() {{ echo probed >&2; printf '%s' {quote(json.dumps(reported))}; }}\n"
            f"derive_team() {{ printf '%s' {quote(team)}; [[ -n {quote(team)} ]]; }}\n"
            "device='' team=''\n"
            'ios_ui_preflight\n'
            'printf "device=%s team=%s\\n" "$device" "$team"\n'
        )
        return shell.run(("ios_ui_preflight",), body)

    def test_a_ready_phone_sets_the_device_and_team(self) -> None:
        completed = self.run_preflight(probe())
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("device=fixture-device team=TEAMFIXTURE", completed.stdout)

    def test_open_iphone_mirroring_refuses_before_the_probe(self) -> None:
        # The phone reports unlocked, as it did under Mirroring in runs 221807-222344.
        completed = self.run_preflight(probe(), mirroring=True)
        self.assertEqual(completed.returncode, 1)
        self.assertIn("iPhone Mirroring is open", completed.stderr)
        self.assertNotIn("probed", completed.stderr)
        self.assertNotIn("device=", completed.stdout)

    def test_each_unready_state_fails_before_the_lane_goes_on(self) -> None:
        cases = {
            "locked": (probe(lock={"state": "known", "deviceLocked": True}), "is locked"),
            "unreachable": (probe(reachable=False), "not reachable through CoreDevice"),
            "developer mode": (probe(availableForDevelopment=False), "Developer Mode"),
        }
        for name, (reported, message) in cases.items():
            with self.subTest(name):
                completed = self.run_preflight(reported)
                self.assertEqual(completed.returncode, 1)
                self.assertIn("ui-preflight: ", completed.stderr)
                self.assertIn(message, completed.stderr)
                self.assertNotIn("device=", completed.stdout)

    def test_an_unknown_lock_state_proceeds_with_a_note(self) -> None:
        completed = self.run_preflight(probe(lock={"state": "unknown"}))
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("does not report the lock state", completed.stderr)
        self.assertIn("device=fixture-device", completed.stdout)

    def test_a_missing_team_fails(self) -> None:
        completed = self.run_preflight(probe(), team="")
        self.assertEqual(completed.returncode, 1)
        self.assertIn("no Apple Development team", completed.stderr)

    def test_an_unusable_signing_identity_fails(self) -> None:
        completed = self.run_preflight(probe(), signing_ok=False)
        self.assertEqual(completed.returncode, 1)
        self.assertIn("no usable Apple Development signing identity", completed.stderr)


if __name__ == "__main__":
    unittest.main()
