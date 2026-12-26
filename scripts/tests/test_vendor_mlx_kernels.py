#!/usr/bin/env python3
from __future__ import annotations

from pathlib import Path
import shutil
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

import vendor_mlx_kernels as vendor  # noqa: E402


class VendoredKernelTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.folder = self.root / vendor.UPSTREAM
        shutil.copytree(ROOT / vendor.UPSTREAM, self.folder)

    def test_repository_copy_is_byte_for_byte_upstream(self):
        self.assertEqual(vendor.check(ROOT), [])

    def test_edited_missing_and_unlisted_files_are_reported(self):
        with (self.folder / "utils.h").open("a", encoding="utf-8") as stream:
            stream.write("// local change\n")
        (self.folder / "reduce.h").unlink()
        (self.folder / "extra.h").write_text("", encoding="utf-8")
        problems = "\n".join(vendor.check(self.root))
        self.assertIn("utils.h was edited", problems)
        self.assertIn("reduce.h is missing", problems)
        self.assertIn("extra.h is not in the manifest", problems)

    def test_a_missing_manifest_is_reported(self):
        (self.folder / vendor.MANIFEST).unlink()
        self.assertEqual(len(vendor.check(self.root)), 1)


if __name__ == "__main__":
    unittest.main()
