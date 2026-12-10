from __future__ import annotations

import copy
import importlib.util
import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "ios_release_analyzer_warnings",
    ROOT / "scripts/ios_release_analyzer_warnings.py",
)
assert SPEC and SPEC.loader
module = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(module)


class IOSReleaseAnalyzerWarningPolicyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.policy = module.load_policy()

    def test_checked_in_policy_is_valid(self) -> None:
        self.assertEqual(module.validate_policy(self.policy), [])

    def test_shipped_icon_sets_have_no_unassigned_image_files(self) -> None:
        for catalog in (ROOT / "Sources/Assets.xcassets").glob("*.appiconset"):
            with self.subTest(catalog=catalog.name):
                contents = json.loads((catalog / "Contents.json").read_text())
                assigned = {image["filename"] for image in contents["images"] if "filename" in image}
                present = {path.name for path in catalog.iterdir() if path.suffix.lower() == ".png"}
                self.assertEqual(present, assigned)

    def test_unassigned_icon_warning_is_not_accepted(self) -> None:
        result = module.analyze_log(
            '/opt/work/QwenVoice/Sources/Assets.xcassets:./AppIcon.appiconset/(null)[2d][AppIcon-1024.png]: '
            'warning: The app icon set "AppIcon" has an unassigned child.\n', self.policy
        )
        self.assertEqual(result["status"], "FAIL")

    def test_registered_warning_passes_without_leaking_absolute_path(self) -> None:
        log = (
            "libtool: warning: file /opt/work/QwenVoice/build/CNIOWindows.o has no symbols\n"
        )
        result = module.analyze_log(log, self.policy)
        self.assertEqual(result["status"], "PASS")
        self.assertNotIn("/opt/work", str(result))

    def test_unknown_application_warning_fails_closed(self) -> None:
        result = module.analyze_log(
            "/opt/work/QwenVoice/Sources/iOS/App.swift:4:2: warning: unsafe behavior\n",
            self.policy,
        )
        self.assertEqual(result["status"], "FAIL")
        self.assertEqual(result["unexpected"][0]["source"], "Sources/iOS/App.swift")

    def test_app_intents_tool_warning_is_registered(self) -> None:
        result = module.analyze_log(
            "appintentsmetadataprocessor[12:34] warning: Metadata extraction skipped. "
            "No AppIntents.framework dependency found.\n",
            self.policy,
        )
        self.assertEqual(result["status"], "PASS")
        self.assertEqual(result["registeredCounts"]["no-app-intents-framework"], 1)

    def test_xcode_27_app_intents_wording_is_registered(self) -> None:
        result = module.analyze_log(
            "appintentsmetadataprocessor[12:34] warning: Metadata extraction skipped, "
            "no AppIntents.framework dependency found\n",
            self.policy,
        )
        self.assertEqual(result["status"], "PASS")

    def test_package_checkout_warning_is_a_dependency_not_repository_source(self) -> None:
        checkouts = "/opt/work/QwenVoice/build/cache/xcode/source-packages/checkouts"
        policy = copy.deepcopy(self.policy)
        policy["allowedWarnings"].append({
            "id": "fixture-dependency-warning",
            "source": "dependency:yyjson",
            "messageContains": "a C++17 extension [-Wc++17-extensions]",
            "maximumCount": 1,
            "reason": "Synthetic fixture verifying dependency-scoped allowance matching.",
            "removalCondition": "Fixture only.",
        })
        result = module.analyze_log(
            f"{checkouts}/yyjson/src/yyjson.c:80:3: "
            "warning: inline variables are a C++17 extension [-Wc++17-extensions]\n"
            f"{checkouts}/swift-transformers/Sources/Hub/Hub.swift:3:1: warning: unsafe behavior\n",
            policy,
        )
        self.assertEqual(result["registeredCounts"]["fixture-dependency-warning"], 1)
        self.assertEqual(result["unexpected"], [
            {"source": "dependency:swift-transformers", "message": "unsafe behavior"},
        ])

    def test_a_shared_folder_in_two_groups_is_no_longer_allowed(self) -> None:
        # BKL-32: the generated project gives each shared folder one group (createIntermediateGroups),
        # so the warning class left the policy and the warning fails a Release log again.
        line = (
            "2026-10-24 16:48:20.089 xcodebuild[1:2] warning:  The file reference for "
            '"Sources/iOS/Studio" is a member of multiple groups ("iOS" and "")\n'
        )
        self.assertNotIn(
            "generated-project-shared-folder-groups",
            [row["id"] for row in self.policy["allowedWarnings"]],
        )
        result = module.analyze_log(line, self.policy)
        self.assertEqual(result["status"], "FAIL")
        self.assertEqual(len(result["unexpected"]), 1)

    def test_retired_mlx_warnings_are_no_longer_allowed(self) -> None:
        result = module.analyze_log(
            "/opt/work/QwenVoice/Packages/VocelloQwen3Core/Sources/MLXAudioCore/Generation/GenerationTypes.swift:272:10: "
            "warning: associated value 'audio' of 'Sendable'-conforming enum 'AudioGeneration' "
            "has non-Sendable type 'MLXArray'\n",
            self.policy,
        )
        self.assertEqual(result["status"], "FAIL")
        self.assertEqual(len(result["unexpected"]), 1)
        self.assertNotIn("mlx-completion-tensor-sendability", result["registeredCounts"])

    def test_allowance_count_cannot_grow_silently(self) -> None:
        row = self.policy["allowedWarnings"][0]
        line = "libtool: warning: file /opt/work/QwenVoice/build/CNIOWindows.o has no symbols\n"
        result = module.analyze_log(line * (row["maximumCount"] + 1), self.policy)
        self.assertEqual(result["status"], "FAIL")
        self.assertEqual(result["exceeded"][0]["id"], row["id"])

    def test_duplicate_id_is_rejected(self) -> None:
        policy = copy.deepcopy(self.policy)
        policy["allowedWarnings"][1]["id"] = policy["allowedWarnings"][0]["id"]
        self.assertIn("duplicate warning id", "\n".join(module.validate_policy(policy)))


if __name__ == "__main__":
    unittest.main()
