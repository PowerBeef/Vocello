"""CI lane routing (scripts/ci/classify_changes.py): per-lane green bases, not the previous push."""

from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("classify_changes", ROOT / "scripts/ci/classify_changes.py")
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def git(cwd: Path, *arguments: str) -> str:
    return subprocess.run(
        ["git", *arguments], cwd=cwd, capture_output=True, text=True, check=True,
        env={"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
             "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
             "HOME": str(cwd), "PATH": "/usr/bin:/bin"},
    ).stdout.strip()


class RoutingTests(unittest.TestCase):
    def test_agent_configuration_routes_to_python_without_native_lanes(self) -> None:
        for path in (".agents/hooks.json", ".agents/plugins/vocello/skills/vocello-ios-validation/SKILL.md",
                     ".agents/plugins/vocello/agents/vocello-xcresult-triage.md",
                     ".agents/plugins/vocello/rules/native.md",
                     "docs/reference/native-engineering.md", "docs/reference/tooling-and-evidence.md",
                     ".claude/settings.json", ".claude/skills/vocello-debug", "CLAUDE.md",
                     ".codex/hooks.json", ".codex/config.toml", "AGENTS.md",
                     ".agents/skills/vocello-workflows/SKILL.md",
                     ".agents/skills/vocello-debug", ".codex/agents/vocello-swift-review.toml"):
            with self.subTest(path=path):
                lanes = MODULE.classify([path])
                self.assertTrue(lanes["python"])
                self.assertFalse(lanes["swift"] or lanes["ios"] or lanes["website"])

    def test_generation_signature_helper_routes_both_native_consumers(self) -> None:
        lanes = MODULE.classify(["scripts/project_generation.py"])
        self.assertTrue(lanes["swift"] and lanes["ios"] and lanes["python"])

    def test_standalone_metal_inputs_require_the_swift_job(self) -> None:
        for path in ("Packages/VocelloMetal4Core/Sources/Test/Shaders/K.metal",
                     "Packages/VocelloMetal4Core/Tests/Test/GPUTests.swift",
                     "scripts/lib/metal_test_evidence.py", "config/metal4-synthetic-receipt.json"):
            with self.subTest(path=path):
                self.assertTrue(MODULE.classify([path])["swift"])

    def test_tsan_policy_routes_to_swift_lane(self) -> None:
        lanes = MODULE.classify(["config/tsan-policy.json"])
        self.assertTrue(lanes["swift"])

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.repo = Path(self.temp.name)
        git(self.repo, "init", "-q", "-b", "main")
        self.shas = {}
        self.commit("c0", "README.md")
        self.commit("c1", "Sources/Services/Thing.swift")   # macOS-only Swift
        self.commit("c2", "scripts/tool.py")                 # Python and Swift lanes
        self.commit("c3", "docs/note.md")                    # docs only
        self.head = self.shas["c3"]

    def tearDown(self) -> None:
        self.temp.cleanup()

    def commit(self, name: str, path: str) -> None:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(name + "\n", encoding="utf-8")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", name)
        self.shas[name] = git(self.repo, "rev-parse", "HEAD")

    def history(self, **passed_at: str) -> list[dict]:
        """One completed run per named commit, with the given job conclusions."""
        runs = []
        for name, jobs in passed_at.items():
            runs.append({"headSha": self.shas[name], "conclusion": "success",
                         "jobs": {MODULE.LANE_JOBS[lane]: "success" for lane in jobs.split(",") if lane}})
        return runs

    def test_docs_only_push_still_runs_the_lanes_a_cancelled_run_owed(self) -> None:
        # Swift last passed at c0, Python at c2 (the c1/c2 push was cancelled for Swift).
        history = [
            {"headSha": self.shas["c2"], "conclusion": "cancelled",
             "jobs": {MODULE.LANE_JOBS["python"]: "success", MODULE.LANE_JOBS["swift"]: "cancelled"}},
            *self.history(c0="swift,ios,python,website"),
        ]
        lanes, reason = MODULE.route_push(self.head, self.shas["c2"], history, cwd=str(self.repo))
        self.assertTrue(lanes["swift"], reason)
        self.assertFalse(lanes["ios"], reason)        # Sources/Services is macOS-only
        self.assertFalse(lanes["python"], reason)     # nothing Python since c2
        self.assertFalse(lanes["website"], reason)
        self.assertFalse(lanes["workflows"], reason)

    def test_an_unavailable_history_runs_every_lane(self) -> None:
        lanes, reason = MODULE.route_push(self.head, self.shas["c2"], MODULE.HISTORY_UNAVAILABLE, cwd=str(self.repo))
        self.assertTrue(all(lanes.values()), reason)
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "ci-history.json"
            marker.write_text('{"unavailable": true}', encoding="utf-8")
            self.assertEqual(MODULE.load_history(str(marker)), MODULE.HISTORY_UNAVAILABLE)
            marker.write_text("not json", encoding="utf-8")
            self.assertEqual(MODULE.load_history(str(marker)), MODULE.HISTORY_UNAVAILABLE)
            marker.write_text("[]", encoding="utf-8")
            self.assertEqual(MODULE.load_history(str(marker)), [])
            self.assertIsNone(MODULE.load_history(str(Path(directory) / "absent.json")))

    def test_previous_push_routing_would_have_skipped_everything(self) -> None:
        lanes, _ = MODULE.route_push(self.head, self.shas["c2"], None, cwd=str(self.repo))
        self.assertFalse(any(lanes[lane] for lane in ("swift", "ios", "python", "website")))

    def test_a_lane_with_no_prior_green_run_always_runs(self) -> None:
        history = self.history(c2="python")
        lanes, reason = MODULE.route_push(self.head, self.shas["c2"], history, cwd=str(self.repo))
        self.assertTrue(lanes["swift"] and lanes["ios"] and lanes["website"], reason)
        self.assertFalse(lanes["python"], reason)

    def test_history_heads_that_are_not_ancestors_are_ignored(self) -> None:
        history = [{"headSha": "f" * 40, "conclusion": "success",
                    "jobs": {job: "success" for job in MODULE.LANE_JOBS.values()}}]
        lanes, _ = MODULE.route_push(self.head, "", history, cwd=str(self.repo))
        self.assertTrue(all(lanes[lane] for lane in ("swift", "ios", "python", "website")))

    def test_unknowable_diff_without_history_runs_everything(self) -> None:
        lanes, reason = MODULE.route_push(self.head, "0" * 40, None, cwd=str(self.repo))
        self.assertTrue(all(lanes.values()), reason)

    def test_workflow_changes_force_the_native_lanes(self) -> None:
        self.commit("c4", ".github/workflows/ci.yml")
        history = self.history(c3="swift,ios,python,website")
        lanes, _ = MODULE.route_push(self.shas["c4"], self.shas["c3"], history, cwd=str(self.repo))
        self.assertTrue(lanes["workflows"] and lanes["swift"] and lanes["ios"] and lanes["python"])

    def test_a_stale_website_base_never_forces_native_lanes(self) -> None:
        # The PR template changed at c4; every native lane passed there, but the
        # website lane last ran at c0. A docs push at c5 must not rerun the Mac lanes.
        self.commit("c4", ".github/pull_request_template.md")
        self.commit("c5", "docs/other.md")
        history = self.history(c4="swift,ios,python", c0="website")
        lanes, reason = MODULE.route_push(self.shas["c5"], self.shas["c4"], history, cwd=str(self.repo))
        for lane in ("swift", "ios", "python", "workflows", "website"):
            self.assertFalse(lanes[lane], f"{lane}: {reason}")

    def test_a_workflow_change_already_proven_by_a_lanes_green_base_does_not_rerun_it(self) -> None:
        self.commit("c4", ".github/workflows/ci.yml")
        self.commit("c5", "docs/other.md")
        history = self.history(c4="swift", c2="python,ios")
        lanes, reason = MODULE.route_push(self.shas["c5"], self.shas["c4"], history, cwd=str(self.repo))
        self.assertFalse(lanes["swift"], reason)
        self.assertTrue(lanes["python"] and lanes["ios"] and lanes["workflows"], reason)

    def test_a_lane_skipped_inside_a_green_run_advances_its_base(self) -> None:
        skipped_green = [{"headSha": self.shas["c2"], "conclusion": "success",
                          "jobs": {MODULE.LANE_JOBS["website"]: "skipped", MODULE.LANE_JOBS["python"]: "success"}}]
        bases = MODULE.lane_bases(skipped_green, self.head, cwd=str(self.repo))
        self.assertEqual(bases["website"], self.shas["c2"])
        skipped_cancelled = [{"headSha": self.shas["c2"], "conclusion": "cancelled",
                              "jobs": {MODULE.LANE_JOBS["website"]: "skipped"}}]
        self.assertIsNone(MODULE.lane_bases(skipped_cancelled, self.head, cwd=str(self.repo))["website"])

    def test_a_pull_request_run_never_advances_a_lane_base(self) -> None:
        # PA-23: a PR run skips every native job inside a green run; merged, its
        # head becomes an ancestor of main, but it proves nothing about the Mac lanes.
        pr_run = [{"headSha": self.shas["c2"], "conclusion": "success", "event": "pull_request",
                   "jobs": {MODULE.LANE_JOBS["swift"]: "skipped", MODULE.LANE_JOBS["python"]: "success"}}]
        bases = MODULE.lane_bases(pr_run, self.head, cwd=str(self.repo))
        self.assertEqual(set(bases.values()), {None})
        push_run = [{**pr_run[0], "event": "push"}]
        self.assertEqual(MODULE.lane_bases(push_run, self.head, cwd=str(self.repo))["swift"], self.shas["c2"])

    def test_a_pull_request_routes_on_its_diff_against_the_base(self) -> None:
        self.commit("c4", "website/src/App.tsx")
        lanes, reason = MODULE.route_pull_request(self.shas["c4"], self.shas["c3"], cwd=str(self.repo))
        self.assertEqual({lane for lane, on in lanes.items() if on}, {"website"}, reason)
        lanes, reason = MODULE.route_pull_request(self.shas["c4"], "", cwd=str(self.repo))
        self.assertTrue(all(lanes.values()), reason)


    def test_a_failed_sanitizer_keeps_the_swift_lane_owed(self) -> None:
        # c2's deterministic tests passed but its TSan job failed; swift last
        # fully passed at c0, so a docs-only push at c3 must still run it.
        tsan = MODULE.LANE_COMPANION_JOBS["swift"][0]
        history = [
            {"headSha": self.shas["c2"], "conclusion": "failure",
             "jobs": {MODULE.LANE_JOBS["swift"]: "success", tsan: "failure",
                      MODULE.LANE_JOBS["python"]: "success"}},
            {"headSha": self.shas["c0"], "conclusion": "success",
             "jobs": {MODULE.LANE_JOBS["swift"]: "success", tsan: "success"}},
        ]
        bases = MODULE.lane_bases(history, self.head, cwd=str(self.repo))
        self.assertEqual(bases["swift"], self.shas["c0"])
        self.assertEqual(bases["python"], self.shas["c2"])
        lanes, reason = MODULE.route_push(self.head, self.shas["c2"], history, cwd=str(self.repo))
        self.assertTrue(lanes["swift"], reason)

    def test_a_macos_ui_test_push_compiles_the_bundle_without_the_suites_or_tsan(self) -> None:
        # PA-06: only the macOS XCUITest sources changed since every lane last
        # passed; the macOS job runs for the bundle compile, TSan does not.
        self.commit("c4", "Tests/VocelloMacUITests/VocelloMacSmokeUITests.swift")
        history = self.history(c3="swift,ios,python,website,macos_ui")
        lanes, reason = MODULE.route_push(self.shas["c4"], self.shas["c3"], history, cwd=str(self.repo))
        self.assertEqual({lane for lane, on in lanes.items() if on}, {"macos_ui"}, reason)

    def test_a_macos_ui_only_run_proves_the_swift_lane_at_its_head(self) -> None:
        # The macOS job passed with its deterministic steps routed off and the
        # TSan job skipped inside a green run: swift had nothing to prove there,
        # so both bases advance and a later docs push reruns nothing native.
        self.commit("c4", "Tests/VocelloMacUITests/VocelloMacSmokeUITests.swift")
        self.commit("c5", "docs/other.md")
        tsan = MODULE.LANE_COMPANION_JOBS["swift"][0]
        history = [{"headSha": self.shas["c4"], "conclusion": "success",
                    "jobs": {MODULE.LANE_JOBS["macos_ui"]: "success", tsan: "skipped"}}]
        bases = MODULE.lane_bases(history, self.shas["c5"], cwd=str(self.repo))
        self.assertEqual(bases["swift"], self.shas["c4"])
        self.assertEqual(bases["macos_ui"], self.shas["c4"])
        # A failed UI-bundle compile keeps macos_ui owed and never advances swift.
        failed = [{"headSha": self.shas["c4"], "conclusion": "failure",
                   "jobs": {MODULE.LANE_JOBS["macos_ui"]: "failure", tsan: "skipped"}},
                  *self.history(c3="swift,macos_ui")]
        lanes, reason = MODULE.route_push(self.shas["c5"], self.shas["c4"], failed, cwd=str(self.repo))
        self.assertTrue(lanes["macos_ui"], reason)
        self.assertFalse(lanes["swift"], reason)


class ClassificationTests(unittest.TestCase):
    def lanes(self, path: str) -> set[str]:
        return {lane for lane, on in MODULE.classify([path]).items() if on}

    def test_only_push_ci_inputs_are_workflow_changes(self) -> None:
        for path in (".github/pull_request_template.md", ".github/dependabot.yml", ".github/CODEOWNERS",
                     ".github/workflows/nightly.yml", ".github/workflows/release.yml"):
            self.assertNotIn("workflows", self.lanes(path), path)
            self.assertFalse(self.lanes(path) & {"swift", "ios"}, path)
        for path in (".github/workflows/ci.yml", ".github/actions/native-toolchain/action.yml",
                     "scripts/ci/classify_changes.py"):
            self.assertEqual(self.lanes(path) & {"workflows", "swift", "ios", "python"},
                             {"workflows", "swift", "ios", "python"}, path)
        self.assertEqual(self.lanes(".github/workflows/nightly.yml"), {"python"})

    def test_inert_paths_route_nowhere(self) -> None:
        for path in ("Packages/VocelloQwen3Core/README.md", "Packages/VocelloQwen3Core/UPSTREAM.md",
                     "benchmarks/OPTIMIZATION.md", "benchmarks/LEGACY_HISTORY.md",
                     "benchmarks/README.md", "docs/reference/cli.md", "CONTRIBUTING.md"):
            self.assertEqual(self.lanes(path), set(), path)
        self.assertEqual(self.lanes("config/roadmap.json"), {"python"})
        self.assertEqual(self.lanes("scripts/tests/test_foo.py"), {"python"})
        self.assertEqual(self.lanes("scripts/hooks/policy_guard.sh"), {"python"})
        self.assertEqual(self.lanes("Sources/Resources/qwenvoice_production_model_catalog.json"), {"swift", "python"})

    def test_compile_and_contract_inputs_still_route(self) -> None:
        expected = {
            "Packages/VocelloQwen3Core/Sources/MLXAudioTTS/X.swift": {"swift", "ios"},
            "Packages/VocelloQwen3Core/Tests/Qwen3RuntimeTests/Qwen3DecoderPartitionTests.swift": {"swift"},
            "config/public-product-facts.json": {"python", "website"},
            "Packages/VocelloQwen3Core/Package.resolved": {"swift", "ios"},
            "Packages/VocelloQwen3Core/Package.swift": {"swift", "ios"},
            "Packages/VocelloQwen3Core/SEMANTIC_DELTAS.json": {"python"},
            "Sources/Resources/Localizable.xcstrings": {"swift", "ios", "python"},
            "Sources/iOS/TTSEngineStore.swift": {"swift", "ios"},
            "Sources/Views/ContentView.swift": {"swift"},
            "scripts/lib/build_cache.sh": {"swift", "ios", "python"},
            "scripts/lib/jsonio.py": {"swift", "ios", "python", "research"},
            "scripts/lib/language_metrics.py": {"python", "research"},
            "scripts/lib/audio_qc.py": {"python", "research"},
            "scripts/macos_test.sh": {"swift", "python"},
            "scripts/build_ui_test_bundles.sh": {"swift", "ios", "python"},
            "scripts/ui_test.sh": {"python"},
            "scripts/privacy_scan.py": {"python"},
            "config/test-quarantine.json": {"swift", "python"},
            "config/ios-memory-budget-policy.json": {"swift", "python"},
            "scripts/tests/fixtures/language_normalization.json": {"swift", "python"},
            "scripts/tests/fixtures/audio_qc_codec_loop.json": {"swift", "python", "research"},
            "config/language-normalization/hant-hans-v1.txt": {"swift", "python"},
            "config/audio-qc-stage0-calibration.json": {"swift", "python"},
            "config/audio-qc-stage0-observations.json": {"swift", "python"},
            "scripts/tests/fixtures/audio_qc_stage0_observations.json": {"swift", "python", "research"},
            "config/orchestration-contract.json": {"python"},
            "scripts/tests/test_benchmark_history.py": {"python"},
            "scripts/tests/conftest.py": {"python"},
            "benchmarks/runs/ui-generation/x.json": {"python"},
            "benchmarks/schema-v3.json": {"python"},
            "README.md": set(),
            "website/PRODUCT.md": {"website"},
            "config/toolchain.json": {"swift", "ios", "python"},
            "config/quality-promotion-contract.json": {"python"},
            "project.yml": {"swift", "ios", "python"},
            "QwenVoice.xcodeproj/project.pbxproj": {"swift", "ios"},
            "scripts/build_foundation_targets.sh": {"ios", "python"},
            "scripts/delivery_quality_gate.py": {"python", "research"},
            # QC v2 routes to the Python lane by path, never research-only.
            "scripts/qc.py": {"python"},
            "scripts/qc/store.py": {"python", "research"},
            "scripts/qc/runners/fcpe.py": {"python", "research"},
            "config/qc/models.json": {"python"},
            "config/qc/runtimes/onnx.txt": {"python"},
            "scripts/tests/test_qc_core.py": {"python"},
        }
        for path, lanes in expected.items():
            self.assertEqual(self.lanes(path), lanes, path)

    def test_evidence_fixtures_and_publication_code_skip_the_native_lanes(self) -> None:
        # Audit #91: the macOS job runs no Python test and reads no benchmark
        # evidence; the Linux contracts job validates every record on every push
        # and the Python lane runs the registry tests.
        for path in ("benchmarks/runs/engine-generation/x.json", "benchmarks/baselines/mac-gate-bench.json",
                     "benchmarks/hardware-profiles.json", "benchmarks/schema-v2.json",
                     "scripts/tests/fixtures/telemetry_variants.jsonl", "scripts/benchmark_history.py",
                     "scripts/publish_benchmark_history.py", "scripts/lib/build_provenance.py",
                     "scripts/lib/rtf.py"):
            self.assertEqual(self.lanes(path) & {"swift", "ios", "macos_ui"}, set(), path)
            self.assertIn("python", self.lanes(path), path)

    def test_qc_research_consumers_follow_module_dependencies(self):
        for path in ("corpora", "runtime", "store", "fidelity"):
            with self.subTest(path=path):
                self.assertIn("research", self.lanes(f"scripts/qc/{path}.py"))
        self.assertIn("research", self.lanes("scripts/qc/removed.py"))

    def test_native_lanes_follow_the_imports_of_their_python_drivers(self) -> None:
        # A synthetic scripts/ tree, so the test pins how imports are followed
        # rather than what any real driver happens to import today.
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "scripts/lib").mkdir(parents=True)
            sources = {
                "scripts/driver.py": "import os\nfrom lib import alpha\n\ndef later():\n    import helper\n",
                "scripts/helper.py": "",
                "scripts/lib/alpha.py": "import lib.beta\n",
                "scripts/lib/beta.py": "try:\n    import gamma\nexcept ImportError:\n    pass\n",
                "scripts/lib/gamma.py": "import driver\n",
                "scripts/unrelated.py": "",
                "scripts/lib/unrelated.py": "",
            }
            for path, text in sources.items():
                (root / path).write_text(text, encoding="utf-8")
            MODULE.python_import_closure.cache_clear()
            try:
                with mock.patch.object(MODULE, "REPO_ROOT", root), \
                        mock.patch.object(MODULE, "MACOS_LANE_SCRIPTS", ("scripts/driver.py", "scripts/run.sh")):
                    closure = MODULE.python_import_closure(MODULE.MACOS_LANE_SCRIPTS)
                    routed = {path for path in sources if MODULE._is_swift(path)}
            finally:
                MODULE.python_import_closure.cache_clear()
        loaded = {"scripts/driver.py", "scripts/helper.py", "scripts/lib/alpha.py", "scripts/lib/beta.py",
                  "scripts/lib/gamma.py"}
        self.assertEqual(closure, loaded)
        self.assertEqual(routed, loaded)

    def test_every_module_a_native_driver_loads_routes_to_its_lane(self) -> None:
        for drivers, lane in ((MODULE.MACOS_LANE_SCRIPTS, "swift"), (MODULE.IOS_BUILD_SCRIPTS, "ios")):
            for path in MODULE.python_import_closure(drivers):
                self.assertIn(lane, self.lanes(path), path)

    def test_xcuitest_only_sources_skip_the_swift_lane(self) -> None:
        # PA-06: no deterministic bundle or TSan subset compiles the XCUITest
        # targets. The shared support module stays a swift input because
        # VocelloCoreTests compiles part of it.
        expected = {
            "Tests/VocelloMacUITests/VocelloMacSmokeUITests.swift": {"macos_ui"},
            "Tests/VocelloMacUITests/Info.plist": {"macos_ui"},
            "Tests/VocelloiOSUITests/VocelloiOSSmokeUITests.swift": {"ios_ui"},
            "Tests/UIAutomationSupport/VocelloUIInteractionPolicy.swift": {"swift", "ios", "macos_ui", "ios_ui"},
            "Tests/VocelloCoreTests/CLIExecutionTests.swift": {"swift"},
            "Tests/VocelloiOSLogicTests/X.swift": {"swift", "ios"},
            "Sources/VocelloDesktopCore/DesktopAppPresence.swift": {"swift"},
            "Sources/DesktopShared/EngineHostLease.swift": {"swift"},
            "Sources/ContentView.swift": {"swift"},
            "scripts/verify_ios_release_artifacts.py": {"ios", "python"},
            "config/xcode-schemes/VocelloiOSLogic.xcscheme.template": {"swift", "ios", "python"},
        }
        for path, lanes in expected.items():
            self.assertEqual(self.lanes(path), lanes, path)
        self.assertTrue(MODULE.classify([])["macos_ui"])
        self.assertTrue(MODULE.classify([])["ios_ui"])


if __name__ == "__main__":
    unittest.main()
