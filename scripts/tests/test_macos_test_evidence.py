"""Exercise native lane evidence with fake commands; never build or run XCTest.

The shipped functions run from the sourced scripts/macos_test.sh (scripts/tests/shell_stubs.py).
"""
from __future__ import annotations

import io
import json
import os
import shlex
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

from shell_stubs import LaneShell

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lib import metal_test_evidence as metal, xctest_summary  # noqa: E402
from workflow_diagnostics import triage  # noqa: E402

COMPLETE = """Test Suite 'Selected tests' started at now.
Test Case '-[ExampleTests testExample]' passed (0.001 seconds).
Test Suite 'Selected tests' passed at now.
 Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds
"""


class MetalTestEvidenceTests(unittest.TestCase):
    def lane(self, args="", log=COMPLETE, status=0, quiet=0):
        shell = LaneShell(self, "macos_test.sh")
        shell.helper("scripts/lane_ledger.py", "exit 0")
        shell.file("fixture.log", log)
        binary = shell.file(
            "build/cache/swiftpm/vocello-metal4-core/out/Products/Release/"
            "VocelloMetal4CoreTests.xctest/Contents/MacOS/VocelloMetal4CoreTests", "fixture binary",
        )
        shell.tool("swift", f'case "$*" in *--show-bin-path*) echo {shlex.quote(str(binary.parents[3]))} ;;\n'
                   f'  *) cat "$QV_SANDBOX/fixture.log" ;; esac\nexit {status}')
        result = shell.run(f"""qv_stub acquire_native_lock
qv_stub release_native_lock
qv_stub ensure_swiftpm_scratch_location
qv_stub require_quiet_host {quiet}
qv_stub assert_macho_arm64_only
QVOICE_MAC_TEST_DEADLINE_SECONDS=0
cmd_metal_test {args}
""")
        return shell, result

    def test_default_and_focused_runs_hold_lock_and_exclude_installed_models(self):
        shell, result = self.lane("--only ExampleTests/testExample")
        self.assertEqual(result.returncode, 0, result.stderr)
        [args] = shell.calls_to("swift", "test")
        self.assertIn("[.]ExampleTests/testExample$", args)
        self.assertIn("testRealInstalled|testPhase0Microbench", args)
        self.assertIn("release", args)
        self.assertTrue(args[args.index("--scratch-path") + 1].endswith("/swiftpm/vocello-metal4-core"))
        self.assertLess(shell.index("acquire_native_lock"), shell.index("swift"))
        self.assertLess(shell.index("swift"), shell.index("release_native_lock"))
        self.assertNotIn("require_quiet_host", shell.names())
        [verdict] = shell.build.rglob("verdict.txt")
        self.assertIn("metal_summary=0", verdict.read_text())
        self.assertLess(shell.index("assert_macho_arm64_only"), shell.index("release_native_lock"))
        [binary] = shell.build.rglob("Contents/MacOS/VocelloMetal4CoreTests")
        receipt = json.loads(verdict.with_name("metal-execution.json").read_text())
        self.assertEqual(receipt["testProductSHA256"], metal.jsonio.sha256_file(binary))
        self.assertEqual(receipt["audioSealParity"], {"synthetic": "not-selected", "installed": "not-selected"})

    def test_retained_metal_run_cannot_borrow_parity_or_a_different_passing_result(self):
        shell, result = self.lane("--only ExampleTests")
        self.assertEqual(result.returncode, 0, result.stderr)
        [verdict] = shell.build.rglob("verdict.txt")
        record = verdict.with_name("metal-execution.json")
        summary = verdict.with_name("metal.test-results.json")
        self.assertEqual(triage(verdict.parent)["verdict"], "PASS")
        for path, old, new in (
            (record, "not-selected", "passed"),
            (verdict, "installed not-selected", "installed passed"),
            (verdict, "selection=ExampleTests", "selection=all"),
            (verdict, "installed=0", "installed=1"),
            (summary, "testExample", "testOther"),
        ):
            with self.subTest(file=path.name, before=old):
                original = path.read_text()
                self.assertIn(old, original)
                path.write_text(original.replace(old, new))
                self.assertNotEqual(triage(verdict.parent)["verdict"], "PASS")
                path.write_text(original)
        renamed = verdict.parent.rename(verdict.parent.with_name("mac-metal-other"))
        self.assertNotEqual(triage(renamed)["verdict"], "PASS")
        renamed.rename(verdict.parent)
        record.unlink()
        self.assertNotEqual(triage(verdict.parent)["verdict"], "PASS")

    def test_ci_cannot_select_installed_models_or_record_a_filtered_receipt(self):
        for args in ("--installed --ci", "--record-receipt --only Test", "--record-receipt --ci"):
            shell, result = self.lane(args)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("swift", shell.names())

    @staticmethod
    def two_toolchains() -> dict:
        """Real package inputs with two different pairs. The real pins may be equal, and the rules must hold either way."""
        return dict(metal.inputs(metal.ROOT), ciToolchain={"xcode": "27.2", "swift": "6.4.2"},
                    gpuToolchain={"xcode": "27.3", "swift": "6.4.4"})

    def test_gpu_recording_allows_only_exact_pairs_and_ci_stays_pinned(self):
        pins = json.loads((metal.ROOT / "config/toolchain.json").read_text(encoding="utf-8"))
        binding = metal.inputs(metal.ROOT)
        self.assertEqual(binding["ciToolchain"], {key: pins["native"][key]["version"] for key in ("xcode", "swift")})
        self.assertEqual(binding["gpuToolchain"], pins["metalReceipt"])
        binding = self.two_toolchains()
        native, local = binding["ciToolchain"], binding["gpuToolchain"]

        def check(pair, recording):
            outputs = [mock.Mock(stdout=f"Xcode {pair['xcode']}\nBuild version 27C47\n"),
                       mock.Mock(stdout=f"Apple Swift version {pair['swift']} (swiftlang)\nTarget: arm64\n")]
            with mock.patch.object(metal.subprocess, "run", side_effect=outputs):
                return metal.check_toolchain(binding, recording=recording)

        for recording in (True, False):
            self.assertEqual(check(native, recording), native)
            for bad in (dict(local, swift=native["swift"]), dict(native, swift=local["swift"]),
                        dict(local, swift="6.4.40"), dict(local, xcode="27.3 beta"), dict(local, xcode="27.4")):
                with self.subTest(bad=bad, recording=recording), self.assertRaises(ValueError):
                    check(bad, recording)
        self.assertEqual(check(local, True), local)
        with self.assertRaises(ValueError):
            check(local, False)

    def test_record_rejects_compiler_change_between_approved_pairs_and_ci_recording(self):
        pins = self.two_toolchains()
        before = io.StringIO()
        with mock.patch.dict(os.environ, {"CI": ""}), mock.patch.object(
            metal, "inputs", side_effect=lambda root: dict(pins)
        ), mock.patch.object(
            metal, "check_toolchain", side_effect=[pins["gpuToolchain"], pins["ciToolchain"]]
        ), mock.patch.object(metal.jsonio, "atomic_json") as write:
            with mock.patch.object(sys, "argv", ["verifier", "fingerprint-record"]), redirect_stdout(before):
                self.assertEqual(metal.main(), 0)
            args = ["verifier", "record", "--before", before.getvalue().strip(), "--summary", "unused"]
            error = io.StringIO()
            with mock.patch.object(sys, "argv", args), redirect_stderr(error):
                self.assertEqual(metal.main(), 3)
                self.assertIn("Metal inputs changed", error.getvalue())
                os.environ["CI"] = "true"
                self.assertEqual(metal.main(), 3)
                self.assertIn("CI cannot record", error.getvalue())
            write.assert_not_called()

    def test_gpu_result_requires_both_dispatches_and_an_identical_fallback(self):
        cpu, gpu = metal.roster()

        def summary(*verdicts):
            names = (*metal.GPU_TESTS, metal.NAX_TEST, sorted(cpu)[0])
            selected = dict(zip(names, verdicts))
            selected[metal.SYNTHETIC_PARITY] = verdicts[0]
            if len(verdicts) == 4 and set(verdicts) != {"skipped"}:
                selected = {n: selected.get(n, "passed") for n in cpu | gpu}
            return xctest_summary.summarize(
                runtime_log(*[(name.replace("/", " "), result) for name, result in selected.items()]),
                require_complete=True,
            )

        source = self.two_toolchains()
        receipt, direct = metal.validate(summary(*(["passed"] * 4)), source)
        self.assertTrue(direct)
        self.assertEqual(receipt["passed"], len(cpu | gpu))
        with self.assertRaisesRegex(ValueError, "inventory"):
            metal.validate(summary("passed", "passed"), source)
        with self.assertRaisesRegex(ValueError, "CPU"):
            metal.validate(summary("skipped", "skipped", "passed", "skipped"), source, fallback=receipt)
        for unavailable in (summary("skipped", "skipped", "skipped", "passed"),
                            summary("passed", "passed", "skipped", "passed")):
            for pair in (source["gpuToolchain"], source["ciToolchain"]):
                recorded = dict(receipt, gpuToolchain=pair)
                self.assertEqual(metal.validate(unavailable, source, fallback=recorded), (recorded, False))
            for invalid in (None, {}, dict(receipt, passed=3), dict(receipt, skipped=False),
                            dict(receipt, packageSHA256="2" * 64), dict(receipt, testsSHA256="3" * 64),
                            dict(receipt, ciToolchain=source["gpuToolchain"]), dict(receipt, schemaVersion=1),
                            dict(receipt, gpuToolchain={"xcode": "27.3", "swift": "6.4.2"}),
                            dict(receipt, gpuToolchain={"xcode": "27.2", "swift": "6.4.4"})):
                with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                    metal.validate(unavailable, source, fallback=invalid)
        # A Metal 4 Mac without accelerators skips every accelerator test and nothing else.
        rows = {n: "skipped" if n in metal.ACCELERATOR_TESTS else "passed" for n in cpu | gpu}
        log = runtime_log(*[(name.replace("/", " "), result) for name, result in rows.items()])
        self.assertEqual(metal.validate(xctest_summary.summarize(log, require_complete=True), source,
                                        fallback=receipt), (receipt, False))
        for partial in (summary("passed", "skipped", "passed", "passed"),
                        summary("failed", "skipped", "skipped", "passed"),
                        summary("skipped", "skipped", "skipped", "failed"),
                        summary("passed", "passed", "skipped", "failed"),
                        summary("skipped", "skipped", "skipped", "skipped"),
                        summary("passed"), summary("skipped", "skipped", "passed")):
            with self.assertRaises(ValueError):
                metal.validate(partial, source, fallback=receipt)
        shell, result = self.lane("--ci", log=COMPLETE)
        self.assertEqual(result.returncode, 3)
        self.assertIn("missing required Metal", result.stderr)
        self.assertNotIn("--installed", shell.calls_to("swift")[0])

    def test_installed_requires_host_and_selection_is_literal(self):
        for args in ("--installed", "--only '.*'"):
            shell, result = self.lane(args, quiet=1)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("swift", shell.names())
        cpu, gpu = metal.roster()
        log = runtime_log(*[(n.replace("/", " "), "passed") for n in cpu | gpu | {metal.INSTALLED_PARITY}])
        shell, result = self.lane("--installed", log)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLess(shell.index("require_quiet_host"), shell.index("swift"))
        self.assertNotIn("--skip", shell.calls_to("swift")[0])

        [verdict] = shell.build.rglob("verdict.txt")
        self.assertIn("audioseal_parity=synthetic passed, installed passed", verdict.read_text())
        receipt = json.loads(verdict.with_name("metal-execution.json").read_text())
        self.assertEqual(receipt["audioSealParity"], {"synthetic": "passed", "installed": "passed"})
        self.assertEqual(receipt["summaryFileSHA256"],
                         metal.jsonio.sha256_file(verdict.with_name("metal.test-results.json")))
        self.assertEqual(receipt["inputsSHA256"], metal.jsonio.sha256_json(metal.inputs(metal.ROOT)))

    def test_parity_requires_a_passing_case_in_the_current_selection(self):
        synthetic = (metal.SYNTHETIC_PARITY.replace("/", " "), "passed")
        installed = metal.INSTALLED_PARITY.replace("/", " ")
        for cases in [(synthetic,), (synthetic, (installed, "skipped")), (synthetic, (installed, "failed"))]:
            with self.subTest(cases=cases):
                shell, result = self.lane("--installed", runtime_log(*cases))
                self.assertEqual(result.returncode, 3, result.stderr)
                self.assertFalse(list(shell.build.rglob("metal-execution.json")))
        shell, result = self.lane("--only AudioSealMetal4Tests", runtime_log(synthetic))
        self.assertEqual(result.returncode, 3)
        shell, result = self.lane("--only " + metal.SYNTHETIC_PARITY, runtime_log(synthetic))
        self.assertEqual(result.returncode, 0, result.stderr)
        [verdict] = shell.build.rglob("verdict.txt")
        self.assertIn("audioseal_parity=synthetic passed, installed not-selected", verdict.read_text())
        _, mismatch = self.lane("--only AudioSealMetal4Tests", log=COMPLETE)
        self.assertEqual(mismatch.returncode, 3)
        fallback = metal.parity_outcomes({metal.SYNTHETIC_PARITY: "skipped"},
                                         installed=False, only=None, matching_receipt=True)
        self.assertEqual(fallback, {"synthetic": "skipped-matching-mac-receipt", "installed": "not-selected"})

    def test_empty_skipped_failed_and_nonzero_runs_cannot_pass(self):
        for log, status in (("", 0), (runtime_log(("ExampleTests testExample", "skipped")), 0),
                            (runtime_log(("ExampleTests testExample", "failed")), 0), (COMPLETE, 42)):
            shell, result = self.lane(log=log, status=status)
            self.assertEqual(result.returncode, status or 3, result.stderr)
            self.assertIn("release_native_lock", shell.names())
            self.assertTrue(list(shell.build.rglob("verdict.txt")))


class SwiftPMProductTests(unittest.TestCase):
    def test_only_the_requested_current_arm64_product_can_supply_evidence(self):
        for layout, arch, success in (([], 0, False), (["TestTarget"], 0, True), (["Aggregate"], 0, True),
                                      (["TestTarget", "Aggregate"], 0, False), (["TestTarget"], 1, False)):
            with self.subTest(layout=layout, arch=arch):
                shell = LaneShell(self, "macos_test.sh")
                for name in layout:
                    shell.file(f"cache/bin/{name}.xctest/Contents/MacOS/{name}", "test")
                shell.tool("swift", 'echo "$QV_SANDBOX/cache/bin"')
                result = shell.run(f"""
qv_stub assert_macho_arm64_only {arch}
swiftpm_test_product pkg "$QV_SANDBOX/cache" debug TestTarget Aggregate
""")
                self.assertEqual(result.returncode == 0, success, result.stderr)
                if success:
                    self.assertTrue(result.stdout.strip().endswith(f"Contents/MacOS/{layout[0]}"))

    def test_moved_swift_build_products_get_the_same_location_check_as_classic_scratch(self):
        shell = LaneShell(self, "macos_test.sh")
        shell.file("cache/out/Products/Debug/fixture", "old path")
        shell.file("cache/.qvoice-scratch-location-v1", "old-location")
        shell.tool("swift", "exit 0")
        result = shell.run("""
ensure_swiftpm_scratch_location pkg "$QV_SANDBOX/cache"
ensure_swiftpm_scratch_location pkg "$QV_SANDBOX/cache"
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        [command] = shell.calls_to("swift", "package")
        self.assertIn("clean", command)
        self.assertIn(str(shell.path / "cache"), command)


class MacTestEvidenceTests(unittest.TestCase):
    def test_coverage_exports_the_host_binary_once(self):
        shell = LaneShell(self, "macos_test.sh")
        shell.file("evidence/profraw/run.profraw", "profile")
        binary = shell.file("bin/VocelloCoreTests.xctest/Contents/MacOS/VocelloCoreTests", "binary")
        binary.chmod(0o755)
        shell.tool("xcrun", """echo '{"data": []}'""")
        result = shell.run('write_mac_coverage "$QV_SANDBOX/evidence" "$QV_SANDBOX/bin"')
        self.assertEqual(result.returncode, 0, result.stderr)
        [export] = shell.calls_to("xcrun", "llvm-cov")
        self.assertEqual(export.count(str(binary)), 1)

    def test_runtime_capture_separates_diagnostics_and_preserves_exit(self):
        shell = LaneShell(self, "macos_test.sh")
        log = shell.path / "runtime streams" / "runtime.log"
        log.parent.mkdir()
        command = [sys.executable, "-c",
                   "import sys; sys.stdout.write(\"Test Case '-[A testOne]' \"); sys.stdout.flush(); "
                   "sys.stderr.write('warning: package diagnostic\\n'); sys.stderr.flush(); "
                   "sys.stdout.write('passed (0.001 seconds).\\n'); sys.exit(42)"]
        result = shell.run(f"run_runtime_test_command {shlex.quote(str(log))} {shlex.join(command)}\n")
        self.assertEqual(result.returncode, 42)
        self.assertEqual(log.read_text(), "Test Case '-[A testOne]' passed (0.001 seconds).\n")
        self.assertEqual((log.parent / "runtime.stderr.log").read_text(), "warning: package diagnostic\n")

    def run_core(self, log_text, native_status=0):
        shell = LaneShell(self, "macos_test.sh")
        root = shell.path / "core evidence"
        (root / "tests").mkdir(parents=True)
        fixture = root / "fixture.log"
        if log_text is not None:
            fixture.write_text(log_text)
        body = f"""QVOICE_ARTIFACTS_MACOS={shlex.quote(str(root))}
qv_stub build_mac_test_bundles
run_mac_test_bundle() {{
  if [[ -f {shlex.quote(str(fixture))} ]]; then cp {shlex.quote(str(fixture))} "$2"; fi
  return {native_status}
}}
cmd_core_test --only ExampleTests
"""
        result = shell.run(body)
        verdict = (root / "tests/core-test.verdict.txt").read_text()
        summary = root / "tests/core-test.test-results.json"
        return result.returncode, verdict, json.loads(summary.read_text()) if summary.exists() else None

    def test_next_invocation_finishes_before_the_first_summary_is_read(self):
        shell = LaneShell(self, "macos_test.sh")
        shell.file("first.log", COMPLETE)
        shell.file("second.log", COMPLETE.replace("testExample", "testOther"))
        result = shell.run("""
qv_stub build_mac_test_bundles
run_mac_test_bundle() {
  if [[ "$4" == "ExampleTests/testExample" ]]; then
    cp "$QV_SANDBOX/first.log" "$2"
    # Force the overlap deterministically, without running two native commands.
    (cmd_core_test --only ExampleTests/testOther)
    cp "$QVOICE_ARTIFACTS_MACOS/tests/core-test.log" "$QV_SANDBOX/during.log"
  else
    cp "$QV_SANDBOX/second.log" "$2"
  fi
}
cmd_core_test --only ExampleTests/testExample
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        runs = list(shell.build.rglob("mac-core-*/verdict.txt"))
        self.assertEqual(len(runs), 2)
        self.assertIn("testOther", (shell.path / "during.log").read_text())
        tests = runs[0].parent.parent
        self.assertEqual((tests / "core-test.log").read_text(), COMPLETE)
        latest = (tests / "core-test-latest").resolve()
        self.assertIn(latest, [run.parent for run in runs])
        self.assertEqual((tests / "core-test.verdict.txt").resolve(), latest / "verdict.txt")
        self.assertEqual((tests / "core-test.test-results.json").resolve(), latest / "core.test-results.json")
        observed = {json.loads(run.with_name("core.test-results.json").read_text())["tests"][0]["test"] for run in runs}
        self.assertEqual(observed, {"testExample", "testOther"})

    def test_complete_pass(self):
        code, verdict, summary = self.run_core(COMPLETE)
        self.assertEqual(code, 0)
        self.assertIn("core=0\ncore_summary=0", verdict)
        self.assertTrue(summary["complete"])

    def test_native_pass_with_partial_evidence_fails_collection(self):
        code, verdict, summary = self.run_core("Test Case '-[ExampleTests testExample]' passed (0.001 seconds).\n")
        self.assertEqual(code, 3)
        self.assertIn("core=0\ncore_summary=3", verdict)
        self.assertFalse(summary["complete"])

    def test_missing_evidence_is_not_success(self):
        code, verdict, summary = self.run_core(None)
        self.assertEqual(code, 2)
        self.assertIn("core_summary=2", verdict)
        self.assertIsNone(summary)

    def test_collection_failure_does_not_replace_native_failure_or_interruption(self):
        for native_status in (42, 130, 143):
            with self.subTest(native_status=native_status):
                code, verdict, _ = self.run_core("incomplete diagnostic", native_status)
                self.assertEqual(code, native_status)
                self.assertIn(f"core={native_status}\ncore_summary=3", verdict)


FAILED = COMPLETE.replace("passed (0.001", "failed (0.001").replace(
    "'Selected tests' passed", "'Selected tests' failed").replace("0 failures", "1 failure")


class BenchFailureFixtureTests(unittest.TestCase):
    only = "GenerationTerminalDiagnosticEvidenceTests/testBenchFailureReceiptsWithLocalModelFixture"

    def lane(self, args, *, lead=1, quiet=0, receipt=True, coverage=0, tsan=0, checker=0):
        shell = LaneShell(self, "macos_test.sh")
        selection = args.split("--only ")[1].split()[0] if "--only " in args else self.only
        shell.file("fixture.log", COMPLETE.replace("ExampleTests testExample", selection.replace("/", " ")))
        result = shell.run(f"""
export VOCELLO_TEST_BENCH_FIXTURE="$QV_SANDBOX/local" QVOICE_LEAD_ONLY={lead}
export QVOICE_COVERAGE={coverage} QWENVOICE_ENABLE_TSAN={tsan} QVOICE_MAIN_THREAD_CHECKER={checker}
qv_stub require_build_free_space
qv_stub require_quiet_host {quiet}
build_mac_test_bundles() {{
  qv_record build_mac_test_bundles "$@"
  if [[ "$QVOICE_XCODE_MACOS_DERIVED" == "$QVOICE_XCODE_MACOS_OPTIMIZED_DERIVED" ]]; then
    qv_record optimized "${{QVOICE_OWNED_DEV_SETTINGS[@]}}"
    mkdir -p "$QVOICE_XCODE_MACOS_DERIVED"
    if [[ {int(receipt)} == 1 ]]; then
      echo '{{"optimization":"O"}}' > "$QVOICE_XCODE_MACOS_DERIVED/last-build.json"
    fi
  fi
}}
cmd_test() {{ [[ -z "${{VOCELLO_TEST_BENCH_FIXTURE+x}}" ]]; }}
run_mac_test_bundle() {{
  [[ "$VOCELLO_TEST_BENCH_FIXTURE" == "$QV_SANDBOX/local" ]] || return 1
  if [[ "$4" == Metal4HostIntegrationTests/* || "$4" == LongFormRejoinTests/* ]]; then
    [[ "$QVOICE_XCODE_MACOS_DERIVED" == "$QVOICE_XCODE_MACOS_OPTIMIZED_DERIVED" ]] || return 1
    [[ -s "$(dirname "$2")/build-receipt.json" ]] || return 1
  fi
  qv_record run_mac_test_bundle "$4"
  cp "$QV_SANDBOX/fixture.log" "$2"
}}
main {args}
""")
        return shell, result

    def test_fixture_needs_an_exclusive_quiet_single_run(self):
        for args, lead, quiet in [
            ("core-test", 1, 0), (f"core-test --only {self.only},AnotherTest", 1, 0),
            (f"core-test --only {self.only} --repeat 2", 1, 0),
            (f"core-test --only {self.only}", 0, 0), (f"core-test --only {self.only}", 1, 1),
        ]:
            with self.subTest(args=args, lead=lead, quiet=quiet):
                shell, result = self.lane(args, lead=lead, quiet=quiet)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("build_mac_test_bundles", shell.names())
        shell, result = self.lane(f"core-test --only {self.only}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLess(shell.index("require_quiet_host"), shell.index("build_mac_test_bundles"))
        self.assertIn("isolated local model fixture", result.stderr)
        self.assertNotIn("(no models)", result.stderr)
        self.assertNotIn("optimized", shell.names())

    def test_optimized_model_fixtures_are_exclusive_and_lead_only(self):
        self.check_optimized_fixture("LongFormRejoinTests/testPairedSectionsWithLocalFixture")
        for selection in ("TokenizerModelTransitions", "SpeechTrace", "Qwen3Reference", "TextInfluence"):
            with self.subTest(selection=selection):
                self.check_optimized_fixture(f"Metal4HostIntegrationTests/testMetal4{selection}WithLocalFixture")

    def check_optimized_fixture(self, only: str) -> None:
        for suffix, lead, quiet in [("", 0, 0), ("", 1, 1), (",AnotherTest", 1, 0), (" --repeat 2", 1, 0)]:
            _, result = self.lane(f"core-test --only {only}{suffix}", lead=lead, quiet=quiet)
            self.assertNotEqual(result.returncode, 0)
        shell, result = self.lane(f"core-test --only {only}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(shell.calls_to("run_mac_test_bundle"), [[only]])
        self.assertLess(shell.index("require_quiet_host"), shell.index("build_mac_test_bundles"))
        self.assertIn("isolated local model fixture", result.stderr)
        [settings] = shell.calls_to("optimized")
        self.assertIn("QVOICE_OWNED_SWIFT_OPTIMIZATION=-O", settings)
        self.assertIn("QVOICE_OWNED_SWIFT_COMPILATION_MODE=wholemodule", settings)
        for receipt, tsan, coverage, checker in ((False, 0, 0, 0), (True, 1, 0, 0), (True, 0, 1, 0), (True, 0, 0, 1)):
            shell, result = self.lane(
                f"core-test --only {only}", receipt=receipt, tsan=tsan, coverage=coverage, checker=checker
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("run_mac_test_bundle", shell.names())

    def test_deterministic_lane_cannot_inherit_an_ambient_fixture(self):
        shell, result = self.lane("test")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("require_quiet_host", shell.names())


class CoreTestRepeatTests(unittest.TestCase):
    """`core-test --repeat N` builds once and stops at the first failing iteration."""

    def run_repeat(self, repeat: str, fail_on: int | None) -> tuple[int, str, int, list[list[str]], str]:
        shell = LaneShell(self, "macos_test.sh")
        root = shell.path / "repeat evidence"
        (root / "tests").mkdir(parents=True)
        count = shell.path / "iterations"
        passing, failing = shell.path / "pass.log", shell.path / "fail.log"
        passing.write_text(COMPLETE)
        failing.write_text(FAILED)
        body = f"""QVOICE_ARTIFACTS_MACOS={shlex.quote(str(root))}
qv_stub build_mac_test_bundles
run_mac_test_bundle() {{
  local n=$(( $(cat {shlex.quote(str(count))} 2>/dev/null || echo 0) + 1 ))
  echo "$n" > {shlex.quote(str(count))}
  echo "$n" > "${{2%.log}}.main-thread-checker.txt"
  if [[ "$n" == "{fail_on or 0}" ]]; then cp {shlex.quote(str(failing))} "$2"; return 1; fi
  cp {shlex.quote(str(passing))} "$2"
}}
cmd_core_test --only ExampleTests --repeat {shlex.quote(repeat)}
"""
        result = shell.run(body)
        verdict_path = root / "tests/core-test.verdict.txt"
        verdict = verdict_path.read_text() if verdict_path.exists() else ""
        runs = int(count.read_text()) if count.exists() else 0
        if runs:
            self.assertEqual((root / "tests/core-test.main-thread-checker.txt").read_text().strip(), str(runs))
        if runs > 1:
            self.assertEqual(len(list((root / "tests/core-test-latest").glob("iteration-*.json"))), runs)
            prior = root / "tests/core-test-latest/previous/core.main-thread-checker.txt"
            self.assertEqual(prior.read_text().strip(), str(runs - 1))
        return result.returncode, verdict, runs, shell.calls_to("build_mac_test_bundles"), result.stderr

    def test_every_iteration_passing_runs_all_of_them_after_one_build(self) -> None:
        code, verdict, runs, builds, stderr = self.run_repeat("4", None)
        self.assertEqual((code, runs, len(builds)), (0, 4, 1), stderr)
        self.assertIn("core=0\ncore_summary=0\nrepeat=4\niterations=4\n", verdict)
        self.assertIn("core-test PASS (4 of 4 iterations)", stderr)

    def test_the_first_failure_stops_the_run_and_keeps_its_log(self) -> None:
        code, verdict, runs, _builds, stderr = self.run_repeat("10", 3)
        self.assertEqual((code, runs), (1, 3), stderr)
        self.assertIn("core=1\ncore_summary=0\nrepeat=10\niterations=3\n", verdict)
        self.assertIn("core-test FAIL on iteration 3 of 10", stderr)

    def test_a_single_run_keeps_the_original_verdict(self) -> None:
        code, verdict, runs, _builds, stderr = self.run_repeat("1", None)
        self.assertEqual((code, runs), (0, 1), stderr)
        self.assertEqual(verdict, "build=0\ncore=0\ncore_summary=0\n")

    def test_a_count_that_is_not_positive_is_refused_before_building(self) -> None:
        for repeat in ("0", "-2", "many", "10000"):
            with self.subTest(repeat=repeat):
                code, _verdict, runs, builds, stderr = self.run_repeat(repeat, None)
                self.assertNotEqual(code, 0)
                self.assertEqual((runs, builds), (0, []))
                self.assertIn("--repeat must be a count", stderr)


def runtime_log(*cases: tuple[str, str]) -> str:
    """A `swift test` log of Qwen3RuntimeTests holding the given (test, verdict) cases."""
    lines = ["Test Suite 'Selected tests' started at now."]
    lines += [
        f"Test Case '-[Qwen3RuntimeTests.{test}]' {verdict} (0.001 seconds)." for test, verdict in cases
    ]
    skipped = sum(1 for _, verdict in cases if verdict == "skipped")
    failed = sum(1 for _, verdict in cases if verdict == "failed")
    lines.append(f"Test Suite 'Selected tests' {'failed' if failed else 'passed'} at now.")
    lines.append(
        f"\t Executed {len(cases)} tests, with "
        + (f"{skipped} tests skipped and " if skipped else "")
        + f"{failed} failures (0 unexpected) in 0.010 seconds"
    )
    return "\n".join(lines) + "\n"


class HostScopeTests(unittest.TestCase):
    """A facade build has no authority to report installed Metal parity."""

    def run_lane(self, runtime_text: str) -> tuple[int, str, str]:
        """The real `cmd_test` over stand-in bundles and a `swift` that prints `runtime_text`."""
        shell = LaneShell(self, "macos_test.sh")
        root = shell.path / "evidence"
        core = shell.path / "core.log"
        core.write_text(COMPLETE, encoding="utf-8")
        runtime = shell.path / "runtime-fixture.log"
        runtime.write_text(runtime_text, encoding="utf-8")
        product = shell.file(
            "build/cache/swiftpm/mlx-audio-runtime/out/Products/Debug/"
            "Qwen3RuntimeTests.xctest/Contents/MacOS/Qwen3RuntimeTests", "fixture binary",
        )
        products = product.parents[3]
        shell.tool(
            "swift",
            'case "$*" in\n'
            f'  *--show-bin-path*) echo {shlex.quote(str(products))} ;;\n'
            f'  test\\ *) cat {shlex.quote(str(runtime))} ;;\n'
            "esac\nexit 0",
        )
        body = f"""QVOICE_ARTIFACTS_MACOS={shlex.quote(str(root))}
mkdir -p {shlex.quote(str(products))}
qv_stub build_mac_test_bundles
run_mac_test_bundle() {{ cp {shlex.quote(str(core))} "$2"; }}
qv_stub acquire_native_lock
qv_stub release_native_lock
qv_stub ensure_swiftpm_scratch_location
qv_stub assert_macho_arm64_only
qv_stub write_build_provenance
cmd_test
"""
        completed = shell.run(body)
        [verdict] = list((root / "tests").glob("mac-test-*/verdict.txt"))
        [args] = shell.calls_to("swift", "test")
        self.assertNotIn("--build-system", args)
        self.assertNotIn("--skip-build", args)
        self.assertIn(str(product), shell.calls_to("write_build_provenance")[0])
        self.assertLess(shell.index("assert_macho_arm64_only"), shell.index("release_native_lock"))
        return completed.returncode, verdict.read_text(encoding="utf-8"), completed.stderr

    def test_host_scope_ignores_legacy_or_unrelated_audioseal_rows(self) -> None:
        for text in (runtime_log(("FacadeTests testHostContracts", "passed")),
                     runtime_log((metal.INSTALLED_PARITY.replace("/", " "), "passed"))):
            code, verdict, stderr = self.run_lane(text)
            self.assertEqual(code, 0, stderr)
            self.assertIn("runtime=0\n", verdict)
            self.assertIn("audioseal_parity=outside host suite (use metal-test)\n", verdict)
            self.assertIn("test verdict: PASS", stderr)


class GateCrashDeltaTests(unittest.TestCase):
    """audit step 45: the gate's crash delta holds hang and spin reports too."""

    def test_a_new_hang_report_fails_the_gates_crash_delta(self) -> None:
        shell = LaneShell(self, "macos_test.sh")
        reports = shell.home / "Library/Logs/DiagnosticReports"
        reports.mkdir(parents=True)
        system = shell.path / "system-reports"
        system.mkdir()
        gate = shell.path / "gate"
        gate.mkdir()
        marker = gate / ".crash-marker"
        marker.write_text("", encoding="utf-8")
        armed_at = 1_800_000_000
        os.utime(marker, (armed_at, armed_at))
        # A report from before the run never counts.
        earlier = reports / "Vocello-2026-11-01-090000.ips"
        earlier.write_text("stand-in crash report", encoding="utf-8")
        os.utime(earlier, (armed_at - 60, armed_at - 60))
        body = (
            "qv_stub cmd_crashes\nstatus=0\n"
            f"gate_crash_delta {shlex.quote(str(gate))} {shlex.quote(str(marker))} || status=$?\n"
            'echo "status=$status"\n'
        )
        environment = {"QVOICE_CRASH_DELTA_SETTLE_SECONDS": "0", "QVOICE_SYSTEM_DIAGNOSTIC_REPORTS": str(system)}
        completed = shell.run(body, env=environment)
        self.assertIn("status=0", completed.stdout, completed.stderr)
        self.assertFalse((gate / "new-crashes.txt").exists())
        hang = system / "Vocello_2026-11-15-101502_host.hang"
        hang.write_text("stand-in hang report", encoding="utf-8")
        os.utime(hang, (armed_at + 10, armed_at + 10))
        completed = shell.run(body, env=environment)
        self.assertIn("status=1", completed.stdout, completed.stderr)
        self.assertEqual((gate / "new-crashes.txt").read_text(encoding="utf-8"), f"{hang}\n")


if __name__ == "__main__":
    unittest.main()
