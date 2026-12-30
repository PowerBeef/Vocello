#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
CHECKER = ROOT / "scripts/attribution_manifest.py"
FILES = (
    "config/third-party-attribution-policy.json",
    "config/licenses/Apache-2.0.txt",
    "config/licenses/MIT-terms.txt",
    "config/licenses/Unicode-3.0.txt",
    "config/language-normalization/hant-hans-v1.json",
    "config/language-normalization/hant-hans-v1.txt",
    "config/notices/sparkle.txt",
    "config/notices/swift-asn1.txt",
    "config/notices/swift-crypto.txt",
    "config/notices/swift-nio.txt",
    "QwenVoice.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
    "Packages/VocelloQwen3Core/Package.swift",
    "Packages/VocelloQwen3Core/LICENSE",
    "Packages/VocelloQwen3Core/NOTICES.md",
    "Packages/VocelloQwen3Core/ORIGINS.md",
    "Sources/Resources/qwenvoice_production_model_catalog.json",
    "Sources/Resources/third_party_attributions.json",
    "project.yml",
    "LICENSE",
)


UPSTREAM = Path("Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactKernels/Upstream")


class AttributionManifestTests(unittest.TestCase):
    def fixture(self, root: Path) -> None:
        for relative in FILES:
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / relative, target)
        shutil.copytree(ROOT / UPSTREAM, root / UPSTREAM)

    def run_checker(self, root: Path, command: str = "validate") -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(CHECKER), command, "--root", str(root)],
            text=True,
            capture_output=True,
            check=False,
        )

    def test_accepts_exact_resolutions_and_catalog(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.fixture(root)
            result = self.run_checker(root)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_missing_and_duplicate_package_policy(self) -> None:
        for mutation in ("missing", "duplicate"):
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.fixture(root)
                path = root / "config/third-party-attribution-policy.json"
                value = json.loads(path.read_text())
                if mutation == "missing":
                    value["packages"].pop()
                else:
                    value["packages"].append(dict(value["packages"][0]))
                path.write_text(json.dumps(value), encoding="utf-8")
                result = self.run_checker(root)
            self.assertNotEqual(result.returncode, 0)

    def test_rejects_resolution_license_and_model_card_drift(self) -> None:
        mutations = {
            "resolution": lambda root: self.mutate_revision(root),
            "license": lambda root: (root / "config/licenses/Apache-2.0.txt").write_text("changed", encoding="utf-8"),
            "model card": lambda root: self.mutate_model_card(root),
            # Compiled-in Unicode-3.0 data must be the bytes its manifest attributes.
            "data": lambda root: (root / "config/language-normalization/hant-hans-v1.txt").write_text(
                "6C23 6C14\n", encoding="utf-8"),
            # So must the MLX kernels that the shader bundles are compiled from.
            "source": lambda root: (root / UPSTREAM / "rms_norm.metal").write_text("changed", encoding="utf-8"),
            "source license": lambda root: (root / UPSTREAM / "LICENSE").write_text("changed", encoding="utf-8"),
        }
        for label, mutate in mutations.items():
            with self.subTest(label=label), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.fixture(root)
                mutate(root)
                result = self.run_checker(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue("stale" in result.stderr or "drifts" in result.stderr, result.stderr)

    def test_rebuild_is_deterministic_and_resolves_pending_rights(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.fixture(root)
            output = root / "Sources/Resources/third_party_attributions.json"
            output.unlink()
            first = self.run_checker(root, "rebuild")
            first_bytes = output.read_bytes()
            second = self.run_checker(root, "rebuild")
            second_bytes = output.read_bytes()
            value = json.loads(output.read_text())
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(first_bytes, second_bytes)
        self.assertEqual(value["summary"]["pendingContentRightsCount"], 0)
        sparkle = next(row for row in value["components"] if row["id"] == "sparkle")
        self.assertEqual(sparkle.get("platforms"), ["macOS"])
        # The MIT notice that MLX's kernels need, wherever the exact shader bundles ship.
        mlx = next(row for row in value["components"] if row["id"] == "mlx")
        self.assertEqual((mlx["licenseID"], mlx["platforms"]), ("MIT", ["macOS", "iOS"]))
        self.assertEqual(mlx["copyrightNotice"], "Copyright © 2023 Apple Inc.")
        self.assertIn(mlx["copyrightNotice"], (ROOT / UPSTREAM / "LICENSE").read_text(encoding="utf-8"))
        # Two of its files have other authors, whose licences ask for their notices as well.
        for words in ("Norbert Juffa", "Redistributions in binary form must reproduce the above copyright",
                      "IS PROVIDED BY THE COPYRIGHT HOLDERS", "NVIDIA Corporation", "Filipe RNC Maia"):
            self.assertIn(words, mlx["notice"])

    def test_another_author_in_vendored_source_is_named_or_refused(self) -> None:
        def rebuilt(source: str) -> tuple[subprocess.CompletedProcess[str], str]:
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.fixture(root)
                (root / UPSTREAM / "another.h").write_text(source, encoding="utf-8")
                manifest = root / UPSTREAM / "MANIFEST.json"
                value = json.loads(manifest.read_text(encoding="utf-8"))
                value["files"]["another.h"] = hashlib.sha256(source.encode()).hexdigest()
                manifest.write_text(json.dumps(value), encoding="utf-8")
                stale, result = self.run_checker(root), self.run_checker(root, "rebuild")
                built = json.loads((root / "Sources/Resources/third_party_attributions.json").read_text(encoding="utf-8"))
            if "Another Author" in source:
                self.assertNotEqual(stale.returncode, 0)
            return result, next(row["notice"] for row in built["components"] if row["id"] == "mlx")

        for line in ("Copyright (c) 2031 Another Author", "Copyright 2031 Another Author", "COPYRIGHT © 2030-31, Another Author"):
            with self.subTest(line=line):
                result, notice = rebuilt(f"#pragma once\n\n// {line}\n//\n//  Terms.\nint x;\n// Not a notice.\n")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(notice.startswith("The shader bundles"))
                self.assertIn(f"another.h:\n\n{line}\n\n Terms.\n\n", notice)
                self.assertNotIn("Not a notice", notice)
                result, _ = rebuilt(f"/*\n * {line}\n */\nint x;\n")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("another.h names another copyright holder", result.stderr)
        result, notice = rebuilt("/* Copyright © 2031 Apple Inc. */\nint x;\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("another.h", notice)

    def test_every_model_names_each_base_it_was_built_from(self) -> None:
        """A hybrid takes tensors from two conversions; the manifest names both plus Meta AudioSeal (RF-61 / RF-73)."""
        manifest = json.loads((ROOT / "Sources/Resources/third_party_attributions.json").read_text())
        qwen_models = [model for model in manifest["modelArtifacts"] if model["repo"].startswith("PowerBeef02/")]
        self.assertEqual(len(qwen_models), 3)
        for model in qwen_models:
            with self.subTest(model=model["repo"]):
                bases = [(model["baseRepo"], model["baseRevision"])] + [
                    (row["baseRepo"], row["baseRevision"]) for row in model["additionalBases"]]
                self.assertEqual(sorted(repo.rsplit("-", 1)[1] for repo, _ in bases), ["4bit", "8bit"])
                self.assertTrue(all(len(revision) == 40 for _, revision in bases))
                self.assertTrue(all(row["contribution"] for row in model["additionalBases"]))
                self.assertEqual(len(model["builtFrom"]), 2)
                self.assertTrue(model["redistributionDecision"])
                self.assertFalse(model["redistributionDecision"].startswith("pending"))

        audioseal = next((m for m in manifest["modelArtifacts"] if m["id"] == "meta-audioseal-wm16"), None)
        self.assertIsNotNone(audioseal)
        assert audioseal is not None
        self.assertEqual(audioseal["licenseID"], "MIT")
        self.assertEqual(audioseal["repo"], "facebook/audioseal")
        self.assertEqual(audioseal["copyrightNotice"], "Copyright (c) Meta Platforms, Inc. and affiliates.")
        self.assertEqual(len(audioseal["modelCardSHA256"]), 64)

    def test_rejects_an_unpinned_duplicate_or_undecided_model_lineage(self) -> None:
        def short_revision(card: dict) -> None:
            card["additionalBases"][0]["baseRevision"] = card["additionalBases"][0]["baseRevision"][:8]

        def duplicate_base(card: dict) -> None:
            card["additionalBases"][0]["baseRepo"] = card["baseRepo"]

        def no_contribution(card: dict) -> None:
            card["additionalBases"][0]["contribution"] = " "

        def no_base(card: dict) -> None:
            del card["baseRepo"]

        def self_parent(card: dict) -> None:
            card["builtFrom"][0]["repo"] = card["repo"]

        def no_decision(card: dict) -> None:
            del card["redistributionDecision"]

        mutations = {
            "exact baseRevision": short_revision, "twice": duplicate_base, "contributed": no_contribution,
            "names no baseRepo": no_base, "other than itself": self_parent,
            "carries no redistributionDecision": no_decision,
        }
        for expected, mutate in mutations.items():
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.fixture(root)
                path = root / "config/third-party-attribution-policy.json"
                value = json.loads(path.read_text())
                mutate(value["modelCards"][0])
                path.write_text(json.dumps(value), encoding="utf-8")
                result = self.run_checker(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(expected, result.stderr)

    def test_rejects_invalid_platforms_and_auxiliary_model_drift(self) -> None:
        def bad_platform(root: Path) -> None:
            path = root / "config/third-party-attribution-policy.json"
            value = json.loads(path.read_text())
            value["packages"][0]["platforms"] = ["visionOS"]
            path.write_text(json.dumps(value), encoding="utf-8")

        def bad_source_platform(root: Path) -> None:
            path = root / "config/third-party-attribution-policy.json"
            value = json.loads(path.read_text())
            value["sourceComponents"][0]["platforms"] = []
            path.write_text(json.dumps(value), encoding="utf-8")

        def missing_aux_file(root: Path) -> None:
            path = root / "Sources/Resources/qwenvoice_production_model_catalog.json"
            value = json.loads(path.read_text())
            value["artifacts"][0]["files"] = [
                f for f in value["artifacts"][0]["files"]
                if f["relativePath"] != "marking/audioseal_wm16_generator_fp16.safetensors"
            ]
            path.write_text(json.dumps(value), encoding="utf-8")

        def mismatched_aux_digest(root: Path) -> None:
            path = root / "Sources/Resources/qwenvoice_production_model_catalog.json"
            value = json.loads(path.read_text())
            for row in value["artifacts"][0]["files"]:
                if row["relativePath"] == "marking/audioseal_wm16_generator_fp16.safetensors":
                    row["sha256"] = "0" * 64
            path.write_text(json.dumps(value), encoding="utf-8")

        for label, mutate, expected in [
            ("bad-platform", bad_platform, "platforms"),
            ("bad-source-platform", bad_source_platform, "platforms"),
            ("missing-aux", missing_aux_file, "missing from catalog artifact"),
            ("mismatched-aux", mismatched_aux_digest, "digest differs across catalog artifacts"),
        ]:
            with self.subTest(label=label), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.fixture(root)
                mutate(root)
                result = self.run_checker(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(expected, result.stderr)

    @staticmethod
    def mutate_revision(root: Path) -> None:
        path = root / "QwenVoice.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        value = json.loads(path.read_text())
        value["pins"][0]["state"]["revision"] = "0" * 40
        path.write_text(json.dumps(value), encoding="utf-8")

    @staticmethod
    def mutate_model_card(root: Path) -> None:
        path = root / "Sources/Resources/qwenvoice_production_model_catalog.json"
        value = json.loads(path.read_text())
        readme = next(row for row in value["artifacts"][0]["files"] if row["relativePath"] == "README.md")
        readme["sha256"] = "0" * 64
        path.write_text(json.dumps(value), encoding="utf-8")


if __name__ == "__main__":
    unittest.main()
