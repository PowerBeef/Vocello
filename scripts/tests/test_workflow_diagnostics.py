"""Host inventory and finished-run triage stay read-only and fail closed."""
from __future__ import annotations

import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("workflow_diagnostics", ROOT / "scripts/workflow_diagnostics.py")
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
WORKFLOW_SPEC = importlib.util.spec_from_file_location("development_workflow", ROOT / "scripts/development_workflow.py")
assert WORKFLOW_SPEC and WORKFLOW_SPEC.loader
WORKFLOW = importlib.util.module_from_spec(WORKFLOW_SPEC)
WORKFLOW_SPEC.loader.exec_module(WORKFLOW)


class TriageTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="vocello retained run ")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def write(self, relative, content):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content if isinstance(content, str) else json.dumps(content), encoding="utf-8")
        return path

    def run_metadata(self, status="passed", code=0):
        self.write("run.json", {"runID": "run-1", "status": status, "exitCode": code, "finishedAt": "2026-10-10T00:00:00Z"})

    def ledger(self, states=None, status="passed"):
        states = states or {"xcuitest": 0, "diagnostics": 0, "restore-state": 0}
        results = {step: {"status": "passed" if code == 0 else "failed", "exitCode": code}
                   for step, code in states.items() if code is not None}
        self.write("required-steps.json", {"runID": "run-1", "status": status, "completedAt": "finished",
                   "expectedSteps": [{"id": step, "required": True} for step in states], "results": results})

    def snapshot(self):
        return {p.relative_to(self.root).as_posix(): p.read_bytes() for p in self.root.rglob("*") if p.is_file()}

    def screenshot_report(self, expected_exit):
        with mock.patch.object(WORKFLOW, "_load", return_value=MODULE), redirect_stdout(io.StringIO()) as stream:
            self.assertEqual(WORKFLOW.main(["triage", str(self.root), "--screenshots", "--json"]), expected_exit)
        self.assertNotIn("private", stream.getvalue())
        self.assertNotIn(str(self.root), stream.getvalue())
        return json.loads(stream.getvalue())

    def test_screenshot_positions_include_late_failures_without_labels(self):
        frames = []
        for position in range(1, 20):
            name = f"{position}-private.png"
            self.write("screenshots/" + name, "private contents")
            frames.append({"file": name, "source": "named" if position < 18 else "automatic",
                           "failure": position == 19, "test": "private label"})
        self.write("screenshots/index.json", {"schemaVersion": 1, "screenshots": frames})
        before = self.snapshot()
        report = self.screenshot_report(0)
        self.assertEqual(report["indexed"], 19)
        self.assertEqual(report["positions"], {"named": list(range(1, 18)), "failure": [19],
                                               "automatic": [18], "unavailable": []})
        self.assertEqual(before, self.snapshot())

    def test_legacy_named_failures_are_grouped_without_rewriting_the_index_or_printing_names(self):
        frames = []
        for position, name in enumerate(["failure--[Suite testPrivate]", "window-at-failure",
                                         "app-at-failure", "failure-recovery", None, {"invalid": True}], 1):
            filename = f"{position:03}.png"
            self.write("screenshots/" + filename, "private contents")
            frames.append({"file": filename, "source": "named", "name": name, "failure": False})
        self.write("screenshots/index.json", {"schemaVersion": 1, "screenshots": frames})
        before = self.snapshot()
        report = self.screenshot_report(0)
        self.assertEqual(report["positions"], {"named": [4, 5, 6], "failure": [1, 2, 3],
                                               "automatic": [], "unavailable": []})
        self.assertNotIn("testPrivate", json.dumps(report))
        self.assertEqual(before, self.snapshot())

    def test_screenshot_gaps_and_untrusted_paths_never_count_as_reviewable(self):
        outside = self.write("private.png", "private contents")
        index = self.write("screenshots/index.json", {"schemaVersion": 1, "screenshots": []})
        self.assertEqual(self.screenshot_report(1)["indexed"], 0)
        (index.parent / "linked.png").symlink_to(outside)
        self.write("screenshots/empty.png", "")
        self.write("screenshots/frame.jpg", "image")
        entries = [{"file": name, "source": "named", "failure": False} for name in
                   ("frame.jpg", "frame.jpg", "../private.png", str(outside), "linked.png", "missing.png", "empty.png")]
        self.write("screenshots/index.json", {"schemaVersion": 1, "screenshots": entries + [None]})
        self.assertEqual(self.screenshot_report(1)["positions"]["unavailable"], list(range(2, 9)))
        for invalid in ("bad json", {}, {"schemaVersion": 2, "screenshots": entries}):
            self.write("screenshots/index.json", invalid)
            with self.assertRaises(ValueError):
                MODULE.screenshot_inventory(self.root)
        index.unlink()
        index.symlink_to(outside)
        with self.assertRaises(ValueError):
            MODULE.screenshot_inventory(self.root)

    def test_metal_requires_both_terminal_codes_and_a_complete_summary(self):
        self.write("verdict.txt", "metal=0\nmetal_summary=0\n")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
        self.write("metal.test-results.json", self.summary_fixture())
        self.assertEqual(MODULE.triage(self.root)["verdict"], "PASS")
        self.write("verdict.txt", "metal=0\nmetal_summary=3\n")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "failure-unclassified")
        self.write("verdict.txt", "metal=0\n")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")

    @staticmethod
    def summary_fixture():
        return {"schemaVersion": 1, "complete": True, "consistent": True,
                "tests": [{"suite": "Demo", "test": "works", "verdict": "passed"}],
                "counts": {"passed": 1, "failed": 0, "skipped": 0, "total": 1},
                "executed": {"total": 1, "skipped": 0, "failureAssertions": 0}}

    def test_modern_host_needs_both_summaries_and_both_collection_codes(self):
        codes = "test_build=0\ncore=0\nruntime=0\ncore_summary=0\nruntime_summary=0\n"
        self.write("verdict.txt", codes)
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
        for name, expected in (("core", "incomplete"), ("runtime", "PASS")):
            self.write(f"{name}.test-results.json", self.summary_fixture())
            self.assertEqual(MODULE.triage(self.root)["verdict"], expected)
        self.write("verdict.txt", codes.replace("core_summary=0\n", ""))
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")

    def test_host_and_metal_totals_must_match_rows_before_passing(self):
        sample = self.summary_fixture()
        counts = sample["counts"]
        for kind, codes in (("core", "build=0\ncore=0\ncore_summary=0\n"), ("metal", "metal=0\nmetal_summary=0\n")):
            self.write("verdict.txt", codes)
            filename = kind + ".test-results.json"
            for change in (
                {"complete": False}, {"consistent": 1}, {"schemaVersion": True}, {"counts": []},
                {"counts": dict(counts, passed=True)}, {"counts": dict(counts, total=1.0)},
                {"counts": dict(counts, failed=1)}, {"counts": dict(counts, skipped=-1)},
                {"counts": dict(counts, passed=9, total=9), "tests": []},
                {"tests": [None]}, {"tests": [{"verdict": []}]},
                {"tests": [dict(sample["tests"][0], verdict="invalid")]},
                {"tests": sample["tests"] * 2, "counts": dict(counts, passed=2, total=2),
                 "executed": dict(sample["executed"], total=2)},
                {"executed": dict(sample["executed"], failureAssertions=1)},
                {"swiftTesting": {"tests": 1, "trailers": 1, "total": 1}},
                {"expected": {"met": True, "count": 1, "skipped": ["case"], "missing": []}},
            ):
                with self.subTest(kind=kind, change=change):
                    self.write(filename, {**sample, **change})
                    self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
            self.write(filename, {**sample, "tests": [dict(sample["tests"][0], verdict="failed")]})
            self.assertEqual(MODULE.triage(self.root)["verdict"], "product-failure")
            combined = {**sample, "counts": dict(counts, total=2, skipped=1),
                        "tests": sample["tests"] + [{"suite": "swift-testing", "test": "case", "verdict": "skipped"}],
                        "swiftTesting": {"tests": 1, "total": 1, "trailers": 1}}
            self.write(filename, combined)
            self.assertEqual(MODULE.triage(self.root)["verdict"], "PASS")
            (self.root / filename).unlink()

    def test_duplicate_exit_code_cannot_overwrite_failure_or_interruption(self):
        for extra, verdict in (("core=1", "incomplete"), ("core=0", "incomplete"),
                               ("core=143", "interrupted"), ("core=bad", "incomplete"),
                               ("core=" + "9" * 5000, "incomplete")):
            with self.subTest(extra=extra[:12]):
                for text in (f"{extra}\nbuild=0\ncore=0\n", f"build=0\ncore=0\n{extra}\n"):
                    self.write("verdict.txt", text)
                    self.assertEqual(MODULE.triage(self.root)["verdict"], verdict)
        self.write("verdict.txt", "build=1\ncore=1\ncore=0\n")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "failure-unclassified")
        self.write("verdict.txt", "build=0\ncore=0\n")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "PASS")

    def test_complete_recorded_pass_is_readonly(self):
        self.run_metadata()
        self.ledger()
        self.write("diagnostics/manifest.json", {"status": "passed"})
        before = self.snapshot()
        with mock.patch.object(MODULE.subprocess, "run", side_effect=AssertionError("no subprocesses in triage")):
            report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "PASS")
        self.assertTrue(report["readOnly"])
        self.assertIn("diagnostics/manifest.json", report["artifacts"])
        self.assertEqual(before, self.snapshot())

    def test_passed_test_cases_do_not_prove_run_completion(self):
        self.write("test-results.json", {"tests": [{"test": "example", "verdict": "passed"}], "consistent": True})
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
        self.run_metadata()
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")

    def test_product_failure_names_the_test_without_copying_private_failure_text(self):
        self.run_metadata("failed", 1)
        self.ledger({"xcuitest": 1})
        self.write("test-results.json", {"tests": [{"suite": "StudioTests", "test": "testCancel", "verdict": "failed",
                                                   "failureText": "private prompt content"}]})
        report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "product-failure")
        self.assertEqual(report["failedTests"][0]["test"], "testCancel")
        self.assertNotIn("private prompt content", json.dumps(report))

    def classification(self, filename, status):
        self.write("xcodebuild.log", "retained automation failure log")
        self.write("xcresult-test-summary.json", {"totalTestCount": 0})
        self.write(filename, {"runID": "run-1", "status": status,
                   "xcodebuildLogSHA256": hashlib.sha256((self.root / "xcodebuild.log").read_bytes()).hexdigest(),
                   "xcresultSummarySHA256": hashlib.sha256((self.root / "xcresult-test-summary.json").read_bytes()).hexdigest()})

    def test_bound_infrastructure_classification_preserves_failure(self):
        self.run_metadata("failed", 1)
        self.ledger({"xcuitest": 1})
        self.classification("xcui-bootstrap-classification.json", "infrastructure_bootstrap_failure")
        report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "infrastructure-failure")
        self.assertEqual(report["failedSteps"][0]["step"], "xcuitest")
        self.assertEqual(report["recordedStatus"], "failed")

    def test_a_refused_ui_preflight_is_an_infrastructure_failure(self):
        self.run_metadata("failed", 1)
        self.write("required-steps.json", {
            "runID": "run-1", "status": "failed", "completedAt": "finished",
            "expectedSteps": [{"id": "xcuitest", "required": True}, {"id": "ui-preflight", "required": False}],
            "results": {"ui-preflight": {"status": "failed", "exitCode": 1}},
        })
        report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "infrastructure-failure")
        self.assertEqual(report["failedSteps"][0]["step"], "ui-preflight")
        self.assertEqual(report["missingRequiredSteps"], ["xcuitest"])

    def test_a_passed_ui_preflight_does_not_classify_a_later_failure(self):
        self.run_metadata("failed", 1)
        self.write("required-steps.json", {
            "runID": "run-1", "status": "failed", "completedAt": "finished",
            "expectedSteps": [{"id": "xcuitest", "required": True}, {"id": "ui-preflight", "required": False}],
            "results": {"ui-preflight": {"status": "passed", "exitCode": 0}, "xcuitest": {"status": "failed", "exitCode": 65}},
        })
        self.assertEqual(MODULE.triage(self.root)["verdict"], "failure-unclassified")

    def test_stale_infrastructure_classification_cannot_override_failure(self):
        self.run_metadata("failed", 1)
        self.ledger({"xcuitest": 1})
        self.classification("xcui-bootstrap-classification.json", "infrastructure_bootstrap_failure")
        self.write("xcodebuild.log", "changed log")
        report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "failure-unclassified")
        self.assertTrue(any("unbound" in issue for issue in report["issues"]))

    def test_external_notification_and_signal_interruptions_are_distinct(self):
        self.run_metadata("failed", 1)
        self.ledger({"xcuitest": 1})
        self.classification("xcui-external-interruption-classification.json", "infrastructure_external_interruption")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "external-interruption")
        (self.root / "xcui-external-interruption-classification.json").unlink()
        self.run_metadata("failed", 143)
        self.assertEqual(MODULE.triage(self.root)["verdict"], "interrupted")

    def test_restoration_failure_and_missing_restoration_block_pass(self):
        for code in (1, None):
            with self.subTest(code=code):
                self.run_metadata()
                self.ledger({"xcuitest": 0, "restore-state": code})
                report = MODULE.triage(self.root)
                self.assertEqual(report["verdict"], "restoration-gap")

    def test_missing_required_diagnostics_block_pass(self):
        self.run_metadata()
        self.ledger({"xcuitest": 0, "diagnostics": None})
        report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "incomplete")
        self.assertEqual(report["missingRequiredSteps"], ["diagnostics"])

    def test_nonterminal_or_contradictory_metadata_blocks_pass(self):
        self.ledger()
        for metadata in ({"status": "running", "exitCode": None}, {"status": "passed", "exitCode": None},
                         {"status": "passed", "exitCode": 0, "finishedAt": None}):
            with self.subTest(metadata=metadata):
                self.write("run.json", metadata)
                self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")

    def test_native_test_verdicts_and_inconclusive_gate_are_preserved(self):
        self.write("verdict.txt", "test_build=0\ncore=0\nruntime=0\n")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "PASS")
        self.write("verdict.txt", "test_build=1\ncore=1\nruntime=0\n")
        report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "failure-unclassified")
        self.assertEqual({row["step"] for row in report["failedSteps"]}, {"test_build", "core"})
        self.write("verdict.txt", "GATE: INCONCLUSIVE\n")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "inconclusive")

    def test_collection_failure_blocks_native_pass_but_preserves_native_failure(self):
        for code, expected in ((0, "incomplete"), (1, "failure-unclassified"), (143, "interrupted")):
            with self.subTest(code=code):
                self.write("verdict.txt", f"test_build=0\ncore={code}\nruntime=0\ncore_summary=0\nruntime_summary=1\n")
                report = MODULE.triage(self.root)
                self.assertEqual(report["verdict"], expected)
                self.assertTrue(any("runtime_summary" in issue for issue in report["issues"]))
                self.assertFalse(any(entry["step"] == "runtime_summary" for entry in report["failedSteps"]))

    def test_diagnosed_failure_with_zero_exit_code_remains_product_failure(self):
        self.run_metadata("diagnosedFailure", 0)
        self.ledger()
        self.assertEqual(MODULE.triage(self.root)["verdict"], "product-failure")

    def diagnostic_verdict(self, status="pass"):
        return {"schemaVersion": 2, "runID": "telemetry-overhead-fixture", "status": status,
                "completedAt": "2026-10-10T00:00:00Z", "inconclusiveReasons": [],
                "summary": {"failures": []}}

    def test_local_telemetry_verdicts_are_readonly_and_preserve_outcomes(self):
        for status, expected in (("pass", "PASS"), ("fail", "failure-unclassified"),
                                 ("inconclusive", "inconclusive")):
            with self.subTest(status=status):
                data = self.diagnostic_verdict(status)
                data["summary"]["failures"] = ["private diagnostic detail"] if status == "fail" else []
                self.write("verdict.json", data)
                before = self.snapshot()
                with mock.patch.object(MODULE.subprocess, "run", side_effect=AssertionError("no rerun")):
                    report = MODULE.triage(self.root)
                self.assertEqual(report["verdict"], expected)
                self.assertEqual(report["runID"], data["runID"])
                self.assertIn("verdict.json", report["evidence"])
                self.assertNotIn("private diagnostic detail", json.dumps(report))
                self.assertEqual(before, self.snapshot())

    def test_incomplete_or_contradictory_diagnostic_verdict_cannot_pass(self):
        for changes in ({"completedAt": None}, {"schemaVersion": 99}, {"status": []},
                        {"runID": "unknown-lane"}, {"summary": []},
                        {"summary": {"failures": ["failure"]}}, {"inconclusiveReasons": ["busy"]}):
            with self.subTest(changes=changes):
                self.write("verdict.json", self.diagnostic_verdict() | changes)
                self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
        self.write("verdict.json", self.diagnostic_verdict())
        self.run_metadata()
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete", "a diagnostic cannot mask missing UI ledger")

    def test_malformed_evidence_blocks_pass(self):
        self.run_metadata()
        self.ledger()
        self.write("test-results.json", "{partial")
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
        self.write("test-results.json", {"tests": [], "consistent": False})
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")

    def test_malformed_run_and_ledger_field_types_do_not_crash_or_pass(self):
        self.ledger()
        for metadata in ({"status": [], "exitCode": []}, {"status": "passed", "exitCode": False, "finishedAt": "now"}):
            with self.subTest(metadata=metadata):
                self.write("run.json", metadata)
                self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
        self.run_metadata()
        self.write("required-steps.json", {"status": "passed", "expectedSteps": [{"id": "test", "required": True}],
                   "results": {"test": {"status": {}, "exitCode": 0}}})
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")

    def test_crash_collection_failure_is_not_invented_as_a_product_crash(self):
        self.run_metadata("failed", 1)
        self.ledger({"crash-delta": 1})
        self.write("new-crashes.txt", "crash marker was never armed")
        report = MODULE.triage(self.root)
        self.assertEqual(report["verdict"], "failure-unclassified")
        self.assertIn("new-crashes.txt", report["evidence"])

    def test_step_manifest_missing_or_digest_drift_blocks_pass(self):
        self.run_metadata()
        self.ledger()
        path = self.root / "required-steps.json"
        data = json.loads(path.read_text())
        data["results"]["xcuitest"].update({"manifest": "steps/xcuitest.json", "manifestSHA256": "0" * 64})
        self.write("required-steps.json", data)
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")
        self.write("steps/xcuitest.json", {"outcome": "completed"})
        self.assertEqual(MODULE.triage(self.root)["verdict"], "incomplete")

    def test_missing_directory_is_an_error(self):
        with self.assertRaises(ValueError):
            MODULE.triage(self.root / "missing")


class DoctorTests(unittest.TestCase):
    def test_codex_inventory_distinguishes_configuration_from_activation(self):
        configured = MODULE.codex_inventory(ROOT)
        self.assertTrue(configured["hooksConfigured"])
        self.assertTrue(configured["projectConfigPresent"])
        self.assertIn("PostToolUse", configured["hookEvents"])
        self.assertIn("vocello-workflows", configured["skills"])
        self.assertEqual(configured["hookActivation"], "unconfirmed")
        self.assertIn("vocello-audio-qc", configured["skills"])
        self.assertIn("vocello-swift-review.toml", configured["agentDefinitions"])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".codex").mkdir()
            for content in ("[]", "not json", '{"hooks": {"PreToolUse": []}}'):
                (root / ".codex/hooks.json").write_text(content)
                self.assertFalse(MODULE.codex_inventory(root)["hooksConfigured"])

    def test_inventory_uses_only_readonly_probes_and_does_not_claim_active_hooks(self):
        with tempfile.TemporaryDirectory(prefix="vocello doctor ") as directory:
            root = Path(directory)
            (root / ".agents").mkdir()
            (root / ".agents/hooks.json").write_text(
                '{"vocello-guards": {"SessionStart": [{"type": "command", "command": "true"}]}}'
            )
            calls = []
            def fake_run(command, **kwargs):
                calls.append(command)
                self.assertTrue(set(command[1:]) <= {"--version", "version", "--help"})
                self.assertLessEqual(kwargs["timeout"], 5)
                return subprocess.CompletedProcess(command, 0, "1.2.3\n", "")
            with mock.patch.object(MODULE.shutil, "which", side_effect=lambda tool: None if tool == "xcode-select" else f"/tools/{tool}"), \
                    mock.patch.object(MODULE.subprocess, "run", side_effect=fake_run), \
                    mock.patch.object(MODULE.Path, "home", return_value=root):
                report = MODULE.doctor(root)
            self.assertTrue(report["readOnly"])
            self.assertTrue({"ruff", "periphery", "pyright"} <= report["tools"].keys())
            self.assertTrue(report["antigravity"]["hooksConfigured"])
            self.assertEqual(report["antigravity"]["hookActivation"], "unconfirmed")
            self.assertIn("session-only", report["antigravity"]["mcpAvailability"])
            self.assertEqual(sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()), [".agents/hooks.json"])
            self.assertTrue(calls)

    def test_malformed_or_hookless_settings_do_not_claim_hooks(self):
        for content in (
            "not JSON",
            "[]",
            "{}",
            '{"vocello-guards": {"enabled": false, "SessionStart": [{"type": "command", "command": "true"}]}}',
            '{"vocello-guards": {"SessionStart": []}}',
        ):
            with self.subTest(content=content), tempfile.TemporaryDirectory() as directory, \
                    mock.patch.object(MODULE.shutil, "which", return_value=None), \
                    mock.patch.object(MODULE.Path, "home", return_value=Path(directory)):
                root = Path(directory)
                (root / ".agents").mkdir()
                (root / ".agents/hooks.json").write_text(content)
                report = MODULE.doctor(root)
                self.assertTrue(report["antigravity"]["hooksFilePresent"])
                self.assertFalse(report["antigravity"]["hooksConfigured"])
                self.assertEqual(report["antigravity"]["hooksError"] is not None, content in ("not JSON", "[]"))

    def test_missing_optional_tools_are_reported_without_installing(self):
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(MODULE.shutil, "which", return_value=None), \
                mock.patch.object(MODULE.Path, "home", return_value=Path(directory)), \
                mock.patch.object(MODULE.subprocess, "run", side_effect=AssertionError("nothing to probe")):
            report = MODULE.doctor(Path(directory))
        self.assertFalse(report["tools"]["agy"]["available"])
        self.assertFalse(report["xcode"]["available"])
        self.assertFalse(report["antigravity"]["hooksConfigured"])
        self.assertFalse(report["antigravity"]["hooksFilePresent"])

    def test_running_python_and_package_versions_are_reported(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "config").mkdir()
            (root / "config/toolchain.json").write_text(json.dumps({"native": {
                "pytest": {"version": "9.1.1"}, "pytest-xdist": {"version": "3.8.0"}, "numpy": {"version": "2.4.6"}}}))
            with mock.patch.object(MODULE.shutil, "which", return_value=None), \
                    mock.patch.object(MODULE.Path, "home", return_value=root), \
                    mock.patch.object(MODULE.importlib.metadata, "version", side_effect=lambda name: {"pytest": "9.1.1", "pytest-xdist": "3.8.0", "numpy": "2.0.0"}[name]), \
                    mock.patch.object(MODULE.importlib.util, "find_spec", return_value=object()):
                report = MODULE.doctor(root)
                problems = MODULE.python_dependency_problems(root)
            self.assertEqual(report["tools"]["python3"]["path"], sys.executable)
            self.assertEqual(report["pythonSelection"]["executable"], sys.executable)
            self.assertTrue(report["pythonModuleDetails"]["pytest"]["matchesPin"])
            self.assertFalse(report["pythonModuleDetails"]["numpy"]["matchesPin"])
            self.assertEqual(problems, ["numpy 2.0.0 (required 2.4.6)"])

    def test_major_pins_report_matching_and_drifting_versions(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "config").mkdir()
            (root / "config/toolchain.json").write_text(json.dumps({"website": {"node": {"version": "24"}, "npm": {"version": "11"}}}))
            def fake_run(command, **kwargs):
                return subprocess.CompletedProcess(command, 0, "v24.21.0" if command[0].endswith("node") else "12.0.0", "")
            with mock.patch.object(MODULE.shutil, "which", side_effect=lambda tool: f"/tools/{tool}" if tool in {"node", "npm"} else None), \
                    mock.patch.object(MODULE.Path, "home", return_value=root), \
                    mock.patch.object(MODULE.subprocess, "run", side_effect=fake_run):
                report = MODULE.doctor(root)
            self.assertTrue(report["tools"]["node"]["matchesPin"])
            self.assertEqual(report["tools"]["node"]["pinPolicy"], "major")
            self.assertFalse(report["tools"]["npm"]["matchesPin"])

    def test_playwright_browser_cache_follows_the_override_then_the_platform(self):
        root, home = Path("/repository"), Path("/home/someone")
        for platform, environ, expected in (
                ("darwin", {}, home / "Library/Caches/ms-playwright"),
                ("linux", {}, home / ".cache/ms-playwright"),
                ("linux", {"XDG_CACHE_HOME": "/cache"}, Path("/cache/ms-playwright")),
                ("darwin", {"PLAYWRIGHT_BROWSERS_PATH": "/elsewhere/browsers"}, Path("/elsewhere/browsers")),
                ("darwin", {"PLAYWRIGHT_BROWSERS_PATH": "0"},
                 root / "website/node_modules/playwright-core/.local-browsers")):
            with self.subTest(platform=platform, environ=environ), mock.patch.object(MODULE.sys, "platform", platform):
                self.assertEqual(MODULE.playwright_browser_cache(root, environ, home), expected)

    def playwright_manifest(self, root):
        path = root / "website/node_modules/playwright-core/browsers.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"browsers": [
            {"name": "chromium", "revision": "1217"},
            {"name": "chromium-headless-shell", "revision": "1217"},
            {"name": "webkit", "revision": "2227", "revisionOverrides": {"fixture-arm64": "2200"}},
        ]}))
        return path

    def test_playwright_prefers_explicit_then_local_and_rejects_incomplete_or_stale_builds(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = self.playwright_manifest(root)
            local = manifest.parent / ".local-browsers"
            for name in ("chromium-1218", "chromium_headless_shell-1217", "webkit_fixture_arm64_special-2200"):
                (local / name).mkdir(parents=True)
                if "headless" not in name:
                    (local / name / "INSTALLATION_COMPLETE").touch()
            report = MODULE.playwright_browsers(root, {"PLAYWRIGHT_HOST_PLATFORM_OVERRIDE": "fixture-arm64"})
            self.assertEqual(report["cache"], str(local))
            self.assertTrue(report["installCommand"].startswith("PLAYWRIGHT_BROWSERS_PATH=0 "))
            self.assertEqual(report["missing"], ["chromium", "chromium headless shell"])
            self.assertEqual(MODULE.playwright_browser_cache(root, {"PLAYWRIGHT_BROWSERS_PATH": "/other"}), Path("/other"))
            manifest.write_text("invalid")
            self.assertFalse(MODULE.playwright_browsers(root, {})["manifestReady"])
            manifest.unlink()
            self.assertFalse(MODULE.playwright_browsers(root, {})["available"])

    def test_playwright_browsers_are_found_by_their_cache_directories(self):
        with tempfile.TemporaryDirectory(prefix="vocello playwright ") as directory:
            self.playwright_manifest(Path(directory))
            cache = Path(directory) / "ms-playwright"
            environ = {"PLAYWRIGHT_BROWSERS_PATH": str(cache)}
            report = MODULE.playwright_browsers(Path(directory), environ)
            self.assertEqual(report["missing"], ["chromium", "chromium headless shell", "webkit"])  # no cache at all
            self.assertFalse(report["available"])
            self.assertEqual(report["cache"], str(cache))
            self.assertEqual(report["installCommand"], "npm --prefix website exec playwright install chromium webkit")
            self.assertIn("maintainer's word", report["installNote"])
            # The headless shell is its own build, a file is not a build, other tools do not count.
            (cache / "chromium_headless_shell-1217").mkdir(parents=True)
            (cache / "chromium_headless_shell-1217/INSTALLATION_COMPLETE").touch()
            (cache / "ffmpeg-1011").mkdir()
            (cache / "webkit-2227").write_text("")
            report = MODULE.playwright_browsers(Path(directory), environ)
            self.assertEqual(report["present"], {"chromium": False, "chromium headless shell": True, "webkit": False})
            (cache / "webkit-2227").unlink()
            for name in ("chromium-1217", "webkit-2227"):
                (cache / name).mkdir()
                (cache / name / "INSTALLATION_COMPLETE").touch()
            report = MODULE.playwright_browsers(Path(directory), environ)
            self.assertEqual(report["missing"], [])
            self.assertTrue(report["available"])

    def test_doctor_reports_the_website_browsers_as_a_capability_line(self):
        with tempfile.TemporaryDirectory(prefix="vocello doctor ") as directory:
            root = Path(directory)
            self.playwright_manifest(root)
            cache = root / "ms-playwright"
            (cache / "chromium-1217").mkdir(parents=True)
            (cache / "chromium-1217/INSTALLATION_COMPLETE").touch()

            def lines():
                with mock.patch.object(MODULE.shutil, "which", return_value=None), \
                        mock.patch.object(MODULE.Path, "home", return_value=root), \
                        mock.patch.dict(MODULE.os.environ, {"PLAYWRIGHT_BROWSERS_PATH": str(cache)}), \
                        redirect_stdout(io.StringIO()) as stream:
                    report = MODULE.doctor(root)
                    MODULE.print_report(report)
                return report, [line for line in stream.getvalue().splitlines() if line.startswith("Playwright")]

            report, printed = lines()
            self.assertEqual(report["websiteBrowsers"]["missing"], ["chromium headless shell", "webkit"])
            self.assertEqual(len(printed), 1)
            self.assertIn("missing chromium headless shell, webkit", printed[0])
            self.assertIn("npm --prefix website exec playwright install chromium webkit", printed[0])
            self.assertIn("maintainer's word", printed[0])
            for name in ("chromium_headless_shell-1217", "webkit-2227"):
                (cache / name).mkdir()
                (cache / name / "INSTALLATION_COMPLETE").touch()
            report, printed = lines()
            self.assertTrue(report["websiteBrowsers"]["available"])
            self.assertEqual(printed, ["Playwright browsers: chromium, chromium headless shell, webkit present "
                                       "(npm --prefix website run check)"])
            self.assertIn("ios", report)
            self.assertEqual(report["ios"]["platformSupport"]["status"], "unavailable")
            self.assertEqual(report["ios"]["signing"]["reason"], "unavailable")

    def test_doctor_and_triage_route_without_workflow_execution(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(WORKFLOW, "run_commands") as run:
            for command in (["doctor", "--json"], ["triage", directory, "--json"]):
                with mock.patch.object(WORKFLOW, "_load", return_value=MODULE), \
                        mock.patch.object(MODULE, "doctor", return_value={"readOnly": True}), redirect_stdout(io.StringIO()) as stream:
                    self.assertEqual(WORKFLOW.main(command), 0)
                    self.assertTrue(json.loads(stream.getvalue())["readOnly"])
            run.assert_not_called()
