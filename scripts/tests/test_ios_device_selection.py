#!/usr/bin/env python3
"""scripts/ios_device.sh picks the physical iPhone and its own run's engine rows.

The pulled diagnostics mirror holds every run's subtree (smoke, benchmark and diagnostics runs
mirror there too), so the first generations.jsonl a search returns can be another run's, and
Xcode 27's CoreDevice lists Simulator runtimes as paired devices beside the phone. The iPhone
memory qualification of 2026-10-20 failed both ways (CONV-21). The helpers run as shipped, from
the sourced lane, over trees and device lists shaped like that window's.
"""

from __future__ import annotations

import json
from pathlib import Path
import subprocess
import unittest

from shell_stubs import ROOT, LaneShell, quote

DEVICE_LIST = r'''
[[ "$1 $2 $3" == "devicectl list devices" ]] || exit 97
while (( $# )); do case "$1" in --json-output) output="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s\n' "$QV_DEVICE_LIST" >"$output"
'''


class RunDiagnosticsDirTests(unittest.TestCase):
    def setUp(self) -> None:
        self.shell = LaneShell(self, "ios_device.sh")
        self.dest = self.shell.path / "device-diagnostics"

    def write_rows(self, directory: Path) -> None:
        (directory / "engine").mkdir(parents=True, exist_ok=True)
        (directory / "engine" / "generations.jsonl").write_text("{}\n", encoding="utf-8")

    def resolve(self, run: str) -> str:
        sentinel = self.dest / run / "memory-qualification-result.json"
        sentinel.parent.mkdir(parents=True, exist_ok=True)
        sentinel.write_text("{}", encoding="utf-8")
        result = self.shell.run(f"run_diagnostics_dir {quote(self.dest)} {quote(sentinel)}")
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_reads_the_rows_beside_its_own_sentinel_among_other_runs(self) -> None:
        self.write_rows(self.dest)
        for other in ("ios-xcui-smoke-20261020-160313-80e6aba4", "ios-xcui-smoke-20261014-002614-3f711b56"):
            self.write_rows(self.dest / other)
        run = "ios-memory-qualification-20261020-174011-67cdd64d"
        self.write_rows(self.dest / run)
        self.assertEqual(self.resolve(run), str(self.dest / run))

    def test_without_rows_of_its_own_it_reads_the_whole_mirror(self) -> None:
        self.write_rows(self.dest)
        self.write_rows(self.dest / "ios-xcui-smoke-20261020-160313-80e6aba4")
        self.assertEqual(self.resolve("ios-logs-20261020-130125"), str(self.dest))


class DiagnosticsLaunchEnvironmentTests(unittest.TestCase):
    """What a diagnostics launch carries from the host's environment into the app."""

    def launch_environment(self, host: dict[str, str]) -> dict[str, str]:
        shell = LaneShell(self, "ios_device.sh")
        result = shell.run("device_diagnostics_env_json 'custom:speed:hello' run-1", env=host)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_launch_notes_keep_the_diagnostics_fixture_out_of_the_console(self) -> None:
        for command in ("cmd_launch", "cmd_console"):
            with self.subTest(command=command):
                shell = LaneShell(self, "ios_device.sh")
                shell.tool("xcrun", "exit 0")
                spec = "custom:speed:" + "fixture-marker-" * 45
                result = shell.run("resolve_device() { echo test-phone; }\n" + command + " " + quote(spec))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("fixture-marker", result.stdout + result.stderr)
                [call] = shell.calls_to("xcrun")
                self.assertEqual(json.loads(call[call.index("-e") + 1])["QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC"], spec)

    def test_forwards_the_tuning_prefixes_and_the_three_named_mlx_keys(self) -> None:
        environment = self.launch_environment({
            "QWENVOICE_TALKER_TEMP": "0.8",
            "QVOICE_IOS_MEMORY_PROFILE": "iphone15pro",
            "MLX_MAX_OPS_PER_BUFFER": "40",
            "MLX_MAX_MB_PER_BUFFER": "40",
            "MLX_ENABLE_TF32": "0",
        })
        self.assertEqual(environment["QWENVOICE_TALKER_TEMP"], "0.8")
        self.assertEqual(environment["QVOICE_IOS_MEMORY_PROFILE"], "iphone15pro")
        self.assertEqual(environment["MLX_MAX_OPS_PER_BUFFER"], "40")
        self.assertEqual(environment["MLX_MAX_MB_PER_BUFFER"], "40")
        self.assertEqual(environment["MLX_ENABLE_TF32"], "0")

    def test_keeps_its_own_keys_and_forwards_nothing_else_of_the_host(self) -> None:
        environment = self.launch_environment({
            "QVOICE_IOS_DEVICE_RUN_ID": "another-run",
            "QWENVOICE_DEBUG": "0",
            "MLX_SOMETHING_ELSE": "1",
            "HOME_SECRET": "never",
        })
        self.assertEqual(environment["QVOICE_IOS_DEVICE_RUN_ID"], "run-1")
        self.assertEqual(environment["QWENVOICE_DEBUG"], "1")
        self.assertEqual(environment["QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC"], "custom:speed:hello")
        self.assertNotIn("MLX_SOMETHING_ELSE", environment)
        self.assertNotIn("HOME_SECRET", environment)
        self.assertNotIn("PATH", environment)

    def test_forwards_only_registered_keys_never_the_build_paths_or_worker_session(self) -> None:
        # BKL-70: sourcing the lane exports scripts/lib/build_paths.sh's absolute build-output
        # paths (QVOICE_BUILD_ROOT, QVOICE_ARTIFACTS_IOS, ...); with the worker session and the
        # lane's own host-side knobs they stay on the Mac. Only registered keys cross.
        registry = json.loads((ROOT / "config/runtime-debug-knobs.json").read_text(encoding="utf-8"))
        registered = {key for group in registry["groups"] for key in group["keys"]}
        environment = self.launch_environment({
            "QVOICE_WORKER_SESSION": "f" * 64,
            "QVOICE_IOS_BENCH_TIMEOUT": "900",
            "QWENVOICE_DEVELOPMENT_TEAM": "TEAMID",
            "QVOICE_LAUNCH_RUN_ID": "host-only",
            "QVOICE_IOS_MODEL_MANAGEMENT_RUN_ID": "run-identity",
            "QWENVOICE_FORCE_MEMORY_CLASS": "constrained",
        })
        for key in ("QVOICE_WORKER_SESSION", "QVOICE_IOS_BENCH_TIMEOUT", "QWENVOICE_DEVELOPMENT_TEAM",
                    "QVOICE_LAUNCH_RUN_ID", "QVOICE_BUILD_ROOT", "QVOICE_ARTIFACTS_IOS",
                    "QVOICE_XCODE_IOS_DERIVED", "QVOICE_NATIVE_LOCK"):
            with self.subTest(key=key):
                self.assertNotIn(key, environment)
        self.assertEqual(environment["QVOICE_IOS_MODEL_MANAGEMENT_RUN_ID"], "run-identity")
        self.assertEqual(environment["QWENVOICE_FORCE_MEMORY_CLASS"], "constrained")
        mlx = {"MLX_MAX_OPS_PER_BUFFER", "MLX_MAX_MB_PER_BUFFER", "MLX_ENABLE_TF32"}
        self.assertLessEqual(set(environment), registered | mlx)
        self.assertFalse([value for value in environment.values() if value.startswith("/")])

    def test_the_build_paths_were_exported_where_the_launch_reads_its_environment(self) -> None:
        # The case above proves something only if the sourced lane really exports them.
        shell = LaneShell(self, "ios_device.sh")
        result = shell.run('printf "%s\\n" "${QVOICE_BUILD_ROOT:?}" "$(printenv QVOICE_ARTIFACTS_IOS)"')
        self.assertEqual(result.returncode, 0, result.stderr)
        root, artifacts = result.stdout.splitlines()
        self.assertTrue(root.startswith("/") and artifacts.startswith("/"), result.stdout)


class ResolveDeviceTests(unittest.TestCase):
    PHONE = {
        "identifier": "physical-phone",
        "hardwareProperties": {"reality": "physical", "deviceType": "iPhone"},
        "deviceProperties": {"name": "A paired iPhone"},
        "connectionProperties": {"pairingState": "paired", "transportType": "localNetwork",
                                 "tunnelState": "disconnected"},
        "capabilities": [{"featureIdentifier": "com.apple.coredevice.feature.connectdevice"}],
    }
    # A familiar name must never influence discovery.
    SIMULATED = {
        "identifier": "simulated-runtime",
        "hardwareProperties": {"reality": "simulated"},
        "deviceProperties": {"name": "iPhone 17 Pro"},
        "connectionProperties": {"pairingState": "paired"},
    }

    def resolve(self, devices: list[dict]) -> subprocess.CompletedProcess[str]:
        shell = LaneShell(self, "ios_device.sh")
        shell.tool("xcrun", DEVICE_LIST)
        return shell.run(
            "unset QVOICE_IOS_DEVICE_ID\nresolve_device\n",
            env={"QV_DEVICE_LIST": json.dumps({"result": {"devices": devices}})},
        )

    def test_a_simulated_runtime_is_never_chosen_or_counted(self) -> None:
        result = self.resolve([self.SIMULATED, self.PHONE])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "physical-phone")

    def test_only_a_simulated_runtime_finds_no_iphone(self) -> None:
        result = self.resolve([self.SIMULATED])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no paired iPhone found", result.stderr)

    def test_discovery_prefers_a_reachable_wireless_phone_to_stale_pairings_and_tablets(self) -> None:
        stale = {**self.PHONE, "identifier": "old", "capabilities": []}
        tablet = {**self.PHONE, "identifier": "tablet",
                  "hardwareProperties": {"deviceType": "iPad", "reality": "physical"}}
        picked = self.resolve([stale, tablet, self.PHONE])
        self.assertEqual((picked.returncode, picked.stdout.strip()), (0, "physical-phone"))
        self.assertNotEqual(self.resolve([stale, tablet]).returncode, 0)

    def test_never_chooses_by_name_or_prints_names_and_identifiers(self) -> None:
        second = {**self.PHONE, "identifier": "another-phone", "deviceProperties": {"name": "iPhone 17 Pro"}}
        result = self.resolve([self.PHONE, second])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("QVOICE_IOS_DEVICE_ID", result.stderr)
        self.assertNotIn("another-phone", result.stderr)
        self.assertNotIn("iPhone 17 Pro", result.stderr)
        self.assertFalse(result.stdout.strip())


class WirelessBenchmarkTests(unittest.TestCase):
    def test_hardware_probe_has_no_automatic_or_publishable_route(self) -> None:
        for arguments, environment in (
            ("--endurance", {}),
            ("--no-publish --floor-probe iphone15 --endurance --observe feedback custom:speed:" + "x" * 650,
             {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --endurance", {}),
            ("--no-publish --floor-probe iphone15 --endurance", {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --floor-probe iphone15 --endurance custom:speed:" + "x" * 599,
             {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --floor-probe iphone15 --endurance custom:speed:" + "x" * 901,
             {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish", {"QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES": "endurance40"}),
            ("--floor-probe iphone15", {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --floor-probe iphone15", {"QVOICE_IOS_DEVICE_ID": ""}),
            ("--no-publish --floor-probe iphone15 --memory-profile iphone14pro",
             {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --floor-probe other", {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --observe feedback", {}),
            ("--no-publish --audio-only clone:speed:example", {}),
            ("--no-publish --floor-probe iphone15 --audio-only", {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --floor-probe iphone15", {"QVOICE_IOS_CLONE_AUDIO_ONLY": "1"}),
            ("--no-publish --floor-probe iphone15 --observe bogus", {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            # The exact engine has nothing for these to observe.
            ("--no-publish --floor-probe iphone15 --observe parity", {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --floor-probe iphone15 --observe counters", {"QVOICE_IOS_DEVICE_ID": "test-phone"}),
            ("--no-publish --floor-probe iphone15 --observe feedback --observe feedback", {}),
            ("--no-publish --floor-probe iphone15 --observe feedback", {"QWENVOICE_METAL4_TIMING": "feedback"}),
            ("--no-publish --floor-probe iphone15", {"QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED": "1"}),
            ("clone:speed: --voice-id example --no-publish --floor-probe iphone15", {}),
            ("--memory-profile iphone14pro", {}),
            ("--no-publish --memory-profile iphone15", {}),
            ("--no-publish --memory-profile=", {}),
            ("--no-publish --memory-profile iphone14pro --memory-profile iphone15pro", {}),
            ("--no-publish --memory-profile iphone14pro", {"QVOICE_IOS_SIMULATED_PROCESS_LIMIT_MB": "2048"}),
            ("--no-publish", {"QVOICE_IOS_SIMULATED_PROCESS_LIMIT_MB": "18446744073709551615"}),
        ):
            with self.subTest(arguments=arguments):
                shell = LaneShell(self, "ios_device.sh")
                result = shell.run(
                    "qv_stub require_team\nqv_stub cmd_build\nqv_stub cmd_install\ncmd_bench " + arguments,
                    env=environment,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("cmd_build", shell.names())
                self.assertNotIn("cmd_install", shell.names())
                self.assertNotIn("xcrun", shell.names())

    def test_explicit_probe_checks_the_product_before_app_installation(self) -> None:
        for status in (0, 1):
            with self.subTest(status=status):
                shell = LaneShell(self, "ios_device.sh")
                shell.tool("git", "exit 0")
                shell.tool("xcrun", "exit 0")
                check = "scripts/ios_device_eligibility.py"
                shell.helper(check, f'if [[ "$1" == check-install ]]; then exit {status}; fi')
                result = shell.run(
                    'resolve_device() { echo test-phone; }\n'
                    'cmd_build() { mkdir -p "$APP_PATH"; qv_record cmd_build "$@"; }\n'
                    'cmd_prepare_floor_probe iphone15',
                    env={"QVOICE_IOS_DEVICE_ID": "test-phone"},
                )
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(shell.calls_to("cmd_build"), [["--optimized", "--device-diagnostics"]])
                self.assertLess(shell.index(check, "prepare-probe"), shell.index("cmd_build"))
                [install] = shell.calls_to(check, "check-install")
                self.assertEqual(install[-2:], ["--probe", "iphone15"])
                self.assertEqual("xcrun" in shell.names(), not status)

    def test_mirroring_is_not_a_device_command(self) -> None:
        shell = LaneShell(self, "ios_device.sh")
        result = shell.run("main mirroring stop")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown subcommand", result.stderr)
        self.assertNotIn("osascript", shell.names())

    def test_crash_transfer_is_scoped_and_distinguishes_missing_from_unreachable(self) -> None:
        source = "Library/Caches/Vocello/diagnostics/crashes"
        missing = f"Failed to retrieve the file node for {source}"
        code = "CoreDeviceError error 7000"
        since_27_3 = f"There is nothing at the path ?{source}? on the device. (CoreDeviceError error 7005)"
        for reason, ok in (("", True), (f"{missing} ({code})", True), (since_27_3, True),
                           ("timeout", False), (missing, False), (code, False)):
            with self.subTest(reason=reason):
                shell = LaneShell(self, "ios_device.sh")
                shell.tool("xcrun", r'''
while (( $# )); do
  case "$1" in --destination) out="$2"; shift 2 ;; *) shift ;; esac
done
if [[ -n "$REASON" ]]; then echo "$REASON" >&2; exit 1; fi
printf 'report\n' >"$out/report.json"
''')
                result = shell.run(
                    'resolve_device() { echo test-phone; }\npull_app_crash_reports "$QV_SANDBOX/snapshot"',
                    env={"REASON": reason},
                )
                self.assertEqual(result.returncode == 0, ok, result.stderr)
                [args] = shell.calls_to("xcrun")
                self.assertEqual(args[args.index("--source") + 1], source)
                self.assertEqual((shell.path / "snapshot/crashes/report.json").exists(), not reason)

    def test_endurance_timeout_omits_prompt_and_clone_identifier(self) -> None:
        shell = LaneShell(self, "ios_device.sh")
        shell.tool("git", "exit 0")
        shell.helper("scripts/ios_device_eligibility.py", "exit 0")
        shell.helper("scripts/lib/ios_coredevice_probe.py", "exit 0")
        result = shell.run(r"""
for step in require_team cmd_build cmd_install capture_benchmark_source pull_app_crash_reports \
        snapshot_device_process_exit_baseline report_clone_consent_advice
do qv_stub "$step"; done
resolve_device() { echo test-phone; }
cmd_launch() { echo "$QVOICE_LAUNCH_RUN_ID"; }
read_devicectl_launch_pid() { echo 1234; }
wait_device_diagnostics_sentinel() { return 1; }
cmd_bench --no-publish --floor-probe iphone17pro --endurance --voice-id private-voice clone:speed:""" +
                           "private-marker" * 48, env={
                               "QVOICE_IOS_DEVICE_ID": "test-phone",
                               "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256": "a" * 64,
                               "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256": "b" * 64,
                           })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No diagnostics sentinel", result.stderr)
        self.assertNotIn("private-marker", result.stdout + result.stderr)
        self.assertNotIn("private-voice", result.stdout + result.stderr)

    def test_local_mode_keeps_validation_but_does_not_record_history(self) -> None:
        for args, publish in (("--no-publish", False), ("", True),
                              ("--no-publish --floor-probe iphone17pro --endurance custom:speed:" + "x" * 650, False),
                              ("--no-publish --memory-profile=iphone14pro", False),
                              ("--no-publish --memory-profile iphone15pro", False),
                              ("--no-publish --floor-probe iphone15", False),
                              ("clone:speed:example --voice-id prepared --no-publish --floor-probe iphone15"
                               " --audio-only --observe feedback", False),
                              ("--no-publish --floor-probe iphone15 --observe feedback", False)):
            with self.subTest(args=args):
                shell = LaneShell(self, "ios_device.sh")
                shell.tool("git", "exit 0")
                shell.helper("scripts/ios_device_eligibility.py", "exit 0")
                shell.helper("scripts/lib/ios_coredevice_probe.py", "exit 0")
                shell.helper("scripts/publish_benchmark_history.py", "exit 0")
                shell.helper("scripts/summarize_generation_telemetry.py", "exit 0")
                previous = shell.build / "artifacts/diagnostics/ios/device-diagnostics/previous.json"
                previous.parent.mkdir(parents=True, exist_ok=True)
                previous.write_text("retain")
                sentinel = shell.file("take/done.json", '{"status":"ok"}')
                shell.file("take/engine/generations.jsonl", "{}\n")
                result = shell.run(r"""
for step in require_team cmd_build cmd_install capture_benchmark_source pull_app_crash_reports \
        snapshot_device_process_exit_baseline report_clone_consent_advice record_benchmark_history
do qv_stub "$step"; done
resolve_device() { echo 'test-phone'; }
cmd_launch() {
  printf '%s' "${QVOICE_IOS_CLONE_AUDIO_ONLY:-}" >"$QV_SANDBOX/audio-only"
  printf '%s|%s' "$QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED" "$QWENVOICE_METAL4_TIMING" >"$TEST_OBSERVE"
  printf '%s\n' "${QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES:-}:${QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED:-}" >"$QV_SANDBOX/warm"
  printf '%s\n' "$QVOICE_LAUNCH_RUN_ID"
}
read_devicectl_launch_pid() { echo 1234; }
wait_device_diagnostics_sentinel() { printf '%s\n' "$TEST_SENTINEL"; }
cmd_bench """ + args, env={"TEST_SENTINEL": str(sentinel), "QVOICE_IOS_DEVICE_ID": "test-phone",
                           "TEST_OBSERVE": str(shell.path / "observe"), "QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED": "",
                           "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256": "a" * 64,
                           "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256": "b" * 64,
                           "QWENVOICE_METAL4_TIMING": ""})
                self.assertEqual(result.returncode, 0, result.stderr)
                [build] = shell.calls_to("cmd_build")
                self.assertEqual("--device-diagnostics" in build, "--floor-probe" in args or "--memory-profile" in args)
                [validation] = shell.calls_to("scripts/publish_benchmark_history.py", "ios-engine")
                self.assertEqual(previous.read_text(), "retain")
                self.assertEqual("--floor-probe" in validation, "--floor-probe" in args)
                self.assertEqual("--audio-only" in validation, "--audio-only" in args)
                self.assertEqual((shell.path / "audio-only").read_text(), "1" if "--audio-only" in args else "")
                observed = args.partition("--observe ")[-1]
                self.assertEqual("--observe" in validation, bool(observed))
                if observed:
                    self.assertEqual(validation[validation.index("--observe") + 1], observed)
                self.assertEqual((shell.path / "observe").read_text(),
                                 ("19790615" if "--floor-probe" in args else "") + "|" + observed)
                self.assertEqual("--endurance" in validation, "--endurance" in args)
                self.assertEqual((shell.path / "warm").read_text().strip(),
                                 ("endurance40" if "--endurance" in args else "") + ":"
                                 + ("19790615" if "--floor-probe" in args else ""))
                self.assertEqual("--memory-observations" in validation, not publish)
                self.assertEqual("--expected-memory-profile" in validation, "--memory-profile" in args)
                if "--memory-profile" in args:
                    self.assertIn(validation[validation.index("--expected-memory-profile") + 1], args)
                self.assertIn("scripts/summarize_generation_telemetry.py", shell.names())
                self.assertIn("--defer-record", shell.calls()[shell.index("scripts/publish_benchmark_history.py")])
                self.assertEqual("record_benchmark_history" in shell.names(), publish)


class LeadOnlyFlagPositionTests(unittest.TestCase):
    def test_accepts_lead_only_before_or_after_subcommand(self) -> None:
        shell = LaneShell(self, "ios_device.sh")
        for invocation in ("main --lead-only help", "main help --lead-only"):
            with self.subTest(invocation=invocation):
                result = shell.run(
                    f'unset QVOICE_LEAD_ONLY\n{invocation} >/dev/null 2>&1\nprintf "%s" "${{QVOICE_LEAD_ONLY:-}}"\n'
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), "1")


if __name__ == "__main__":
    unittest.main()
