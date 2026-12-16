"""Toy Q8 fixture, domain mask, and path isolation. Does not invoke native tools."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import qwen3_precision_native as study  # noqa: E402
from qwen3_sensitivity import Uniform  # noqa: E402
from qwen3_dense import ReferenceFailure  # noqa: E402
from qwen3_packing import compact  # noqa: E402
from qc import store  # noqa: E402


class NativePrecisionTests(unittest.TestCase):
    def test_installed_parent_is_read_only_and_q8_is_written_into_a_new_file(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            header = {"talker.p.weight": {"dtype": "BF16", "shape": [4, 128]},
                      "talker.p.bias": {"dtype": "BF16", "shape": [4]}}
            _, body, size = study.transport._format(header, {})
            source = root / "original"
            parent = study.transport._destination(source, body, size)
            values = np.linspace(-1, 1, 512, dtype="<f4").reshape(4, 128)
            study.transport.view(parent, "talker.p.weight")[:] = compact(values)
            study.transport.view(parent, "talker.p.bias")[:] = compact(values[0, :4])
            parent.raw.flush()
            digest = store.sha256_file(source)
            target = root / "new"
            study._pack(parent, target, {"talker.p"})
            result = study.Weights(target)
            self.assertEqual(result.header["talker.p.weight"]["shape"], [4, 32])
            packed = study.transport._block(result, "talker.p", slice(None))
            np.testing.assert_array_equal(packed.decode(8), study.Parent(source, study.POLICY).matrix("p"))
            np.testing.assert_array_equal(Uniform(target).matrix("p"), packed.decode(8))
            np.testing.assert_array_equal(Uniform(target).matrix("p", [3, 0]), packed.decode(8)[[3, 0]])
            np.testing.assert_array_equal(result.tensor("p.bias"), parent.tensor("p.bias"))
            for file in (target, source):
                with self.assertRaises(ReferenceFailure):
                    study._pack(parent, file, {"talker.p"})
            self.assertEqual(store.sha256_file(source), digest)

    def test_first_two_rows_mask_eos_and_never_compare_raw_vocab_tail(self):
        logits = np.zeros((3, 2152))
        values = {"steps": [0, 1, 2], "logits": logits, "codes": np.zeros((2, 16), dtype=int)}
        changed = logits.copy()
        changed[:, 2150] = 100.
        changed[:, -1] = 200.
        measured = study._measure(values, dict(values, logits=changed))
        self.assertEqual(measured["topChanges"], 1)
        self.assertEqual(measured["legalTV"][:2], [0., 0.])
        self.assertGreater(measured["legalTV"][2], .99)
        with self.assertRaises(ReferenceFailure):
            study._measure(values, dict(values, steps=[1, 2, 3]))

    def test_only_private_local_fixture_subdirectories_without_links_are_allowed(self):
        with tempfile.TemporaryDirectory() as d:
            layout = store.Layout(Path(d).resolve())
            path = study._directory(layout, "probe-01")
            path.parent.mkdir(parents=True)
            path.symlink_to(layout.private, target_is_directory=True)
            for key in ("", "a/../b", ".", "probe-01", "A"):
                with self.assertRaises(ReferenceFailure):
                    study._directory(layout, key)
        with self.assertRaises(ReferenceFailure):
            study._summarize({})
