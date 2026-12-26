"""Storage accounting, free-space limits and isolated replay lifetimes."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from lib.storage_preflight import GIB, PreflightError, check_lane, developer_limits
import project_storage
import replay_build as replay


class StorageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def test_reserve_and_hosted_runner(self):
        def ready(gib, lane="development-build"):
            return check_lane(root=ROOT, lane=lane, available_bytes=gib * GIB)["ready"]

        with patch.dict(os.environ, GITHUB_ACTIONS="true", RUNNER_ENVIRONMENT="self-hosted"):
            self.assertFalse(ready(21))
            self.assertTrue(ready(22))
            self.assertFalse(ready(23, "language-benchmark"))
            self.assertTrue(ready(24, "language-benchmark"))
        with patch.dict(os.environ, GITHUB_ACTIONS="true", RUNNER_ENVIRONMENT="github-hosted"):
            self.assertTrue(ready(8))
            self.assertFalse(ready(7))

    def test_invalid_limits(self):
        policy = json.loads((ROOT / "config/build-output-policy.json").read_text())
        for key, value in (("minimumFreeGiB", True), ("preferredFreeGiB", 20),
                           ("replayBudgetGiB", -1), ("privateTargetGiB", [65, 50])):
            with self.subTest(key=key), self.assertRaises(PreflightError):
                developer_limits({"developerStorage": {**policy["developerStorage"], key: value}})

    def test_counts_one_inode_and_skips_links(self):
        root = self.root / "build/cache/replay"
        root.mkdir(parents=True)
        source = root / "file"
        source.write_bytes(os.urandom(8192))
        os.link(source, root / "hardlink")
        (root / "loop").symlink_to(self.root)
        (root / "broken").symlink_to(self.root / "missing")
        with patch.object(project_storage, "private_reader", return_value=lambda path: 512):
            data = project_storage.inventory(self.root)
        self.assertEqual(data["total"], data["groups"]["build/cache/replay"])
        self.assertEqual(data["total"]["files"], 1)
        size = source.stat().st_blocks * 512
        self.assertEqual(data["total"]["sharedBytes"], size - 512)
        with patch.object(project_storage, "private_reader", return_value=lambda path: None):
            self.assertEqual(replay.cache_size(self.root), size)
        with self.assertRaises(ValueError):
            project_storage.inventory(root / "loop")

    def test_budget_failures_and_bounded_eviction(self):
        with patch.object(replay, "cache_size", return_value=0), \
                patch.object(shutil, "disk_usage") as disk:
            disk.return_value.free = 23 * GIB - 1
            with self.assertRaisesRegex(ValueError, "reserve"):
                replay.check_budget(self.root, 20 * GIB, 5 * GIB)
            disk.return_value.free = 23 * GIB
            self.assertEqual(replay.check_budget(self.root, 20 * GIB, 5 * GIB), 0)
        metal = self.root / "metal"
        target = replay.OPTIMIZED / "Build/Intermediates.noindex"
        for slot in [metal, self.root / "mlx"]:
            (slot / target).mkdir(parents=True)
        product = metal / replay.OPTIMIZED / "Build/Products"
        product.mkdir()
        with patch.object(replay, "cache_size", return_value=6 * GIB):
            with self.assertRaisesRegex(ValueError, "budget"):
                replay.check_budget(self.root, 20 * GIB, 5 * GIB)
            replay.trim_verified(self.root, metal, 5 * GIB)
        self.assertFalse((metal / target).exists())
        self.assertTrue((self.root / "mlx" / target).exists())
        self.assertTrue(product.exists())

    def test_patch_rejects_out_of_scope_changes(self):
        for name in ["scripts/dev.sh", "Packages/Package.swift", "Sources/../file.swift"]:
            with self.subTest(name=name), self.assertRaises(ValueError):
                replay.patch_paths(f"--- a/{name}\n+++ b/{name}\n@@ -1 +1 @@\n-x\n+y\n".encode())

    def test_mlx_patch_allows_host_sources_only(self):
        base = "Source/Cmlx/mlx/mlx/"
        def change(name):
            return f"--- a/{name}\n+++ b/{name}\n@@ -1 +1 @@\n-x\n+y\n".encode()
        name = base + "backend/metal/eval.cpp"
        self.assertEqual(replay.patch_paths(change(name), replay.mlx_host_source), [name])
        for name in [base + "backend/metal/kernels/quantized.h", base + "backend/metal/jit/includes.h",
                     base + "backend/metal/kernels/quantized.metal", "Package.swift", "Sources/MLX/Ops.swift"]:
            with self.subTest(name=name), self.assertRaises(ValueError):
                replay.patch_paths(change(name), replay.mlx_host_source)

    def test_mlx_checkout_is_restored_after_failure_and_refused_when_dirty(self):
        def run(*args):
            subprocess.run(["git", "-C", str(self.root), *args], check=True, capture_output=True)
        source = self.root / "eval.cpp"
        source.write_text("original\n")
        source.chmod(0o444)
        run("init", "-q")
        run("add", "eval.cpp")
        run("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "seed")

        def apply(*_args, data):
            source.unlink()
            source.write_bytes(data)
            return b""

        with patch.object(replay, "ROOT", self.root), patch.object(replay, "git", side_effect=apply):
            with self.assertRaisesRegex(ValueError, "fixture"):
                with replay.patched_package(self.root, b"patched\n", ["eval.cpp"]):
                    self.assertEqual(source.read_text(), "patched\n")
                    raise ValueError("fixture")
            self.assertEqual(source.read_text(), "original\n")
            self.assertEqual(source.stat().st_mode & 0o777, 0o444)
            source.unlink()
            source.write_text("left behind\n")
            with self.assertRaisesRegex(ValueError, "local changes"), \
                    replay.patched_package(self.root, b"", []):
                self.fail("a changed checkout must be refused")

    def test_slot_reuse_and_failure_preserve_cache(self):
        # Supply an empty archive stand-in. No compiler, source checkout or network.
        with patch.object(replay.subprocess, "Popen") as popen, patch.object(replay.subprocess, "run"):
            popen.return_value.__enter__.return_value.wait.return_value = 0
            with replay.checkout(self.root, "abc", b"", []) as work:
                (work / "build").mkdir()
                (work / "build/receipt").write_bytes(b"before")
                (work / "scratch.swift").touch()
            with self.assertRaisesRegex(ValueError, "fixture"):
                with replay.checkout(self.root, "abc", b"", []) as work:
                    self.assertFalse((work / "scratch.swift").exists())
                    self.assertEqual((work / "build/receipt").read_bytes(), b"before")
                    (work / "build/failure").touch()
                    raise ValueError("fixture")
            self.assertTrue((self.root / "build/failure").exists())
            (self.root / "work").mkdir()
            with self.assertRaisesRegex(ValueError, "interrupted"), \
                    replay.checkout(self.root, "abc", b"", []):
                self.fail("unexpected checkout")

    def test_optional_product_copy_includes_adjacent_bundles(self):
        release = self.root / replay.OPTIMIZED / "Build/Products/Release"
        bundle = release / "VocelloMetal4Shaders.bundle"
        bundle.mkdir(parents=True)
        binary = release / "vocello"
        binary.write_bytes(b"synthetic")
        binary.chmod(0o700)
        (self.root / "build/vocello").symlink_to(binary)
        (release / "vocello.provenance.json").write_text("{}")
        with self.assertRaisesRegex(ValueError, "shader"):
            replay.verify_products(self.root, "metal", self.root, False)
        (bundle / "default.metallib").write_bytes(b"library")
        hashes = replay.verify_products(self.root, "metal", self.root, True)
        self.assertEqual(len(hashes), 3)
        for name, sha in hashes.items():
            self.assertEqual(replay.digest(self.root / "products" / name), sha)
