"""Tiny synthetic fixtures for the parent conversion. No installed model is required."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import qwen3_export as ex  # noqa: E402
import qwen3_precision as precision  # noqa: E402
from qc import store  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402
from qwen3_dense import ReferenceFailure, Weights  # noqa: E402
from qwen3_packing import ARITHMETIC, compact, encode, expand, recipe  # noqa: E402


class PackingTests(unittest.TestCase):
    def test_sources_and_transport_cannot_redirect_out_of_private_storage(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            layout = store.Layout(root)
            with self.assertRaises(MultimodalError):
                ex.verify(layout, "../another")
            with self.assertRaises(MultimodalError):
                ex.run(layout, "source", "../outside", "division", "export")
            source = layout.private / "source"
            source.mkdir(parents=True)
            (source / "parents").symlink_to(root, target_is_directory=True)
            (layout.private / "transport").symlink_to(root, target_is_directory=True)
            with self.assertRaisesRegex(ReferenceFailure, "source location"):
                ex.verify(layout, "source")
            with self.assertRaisesRegex(ReferenceFailure, "output folder"):
                ex.run(layout, "source", "trial", "division", "export")
            self.assertFalse((root / "trial").exists())

    def test_even_bfloat_ties_overflow_and_finite_contract(self):
        raw = np.array([0x3F808000, 0x3F818000, 0xBF808000, 0xBF818000, 0x00000000], "<u4")
        self.assertEqual(compact(raw.view("<f4")).tolist(), [0x3F80, 0x3F82, 0xBF80, 0xBF82, 0])
        exact = np.asarray([0xBFA0, 0, 0x3F80, 0x7F7F], "<u2")
        np.testing.assert_array_equal(compact(expand(exact)), exact)
        for value in (np.inf, np.nan, np.finfo(np.float32).max):
            with self.assertRaises(ReferenceFailure):
                compact(np.asarray([value], "<f4"))

    def test_known_codes_sign_symmetry_offsets_and_little_endian_words(self):
        grid = np.tile(np.arange(16, dtype=np.float32), 4)
        x = np.stack([grid, -grid, np.zeros(64, dtype=np.float32)])
        for policy in ARITHMETIC:
            block = encode(x, 4, policy)
            self.assertEqual(block.words.shape, (3, 8))
            self.assertEqual(int(block.words[0, 0]), 0x89ABCDEF)
            self.assertEqual(int(block.words[1, 7]), 0x01234567)
            np.testing.assert_array_equal(expand(block.scales)[:2, 0], [-1., 1.])
            np.testing.assert_array_equal(expand(block.offsets)[:, 0], [15., -15., 0.])
            np.testing.assert_array_equal(block.decode(4), x)
        x8 = np.tile(np.array([0, 1, 2, 255], dtype=np.float32), (1, 16))
        b = encode(x8, 8)
        self.assertEqual(int(b.words[0, 0]), 0x00FDFEFF)
        np.testing.assert_array_equal(b.decode(8), x8)
        duplicate = np.full((1, 64), -1., dtype=np.float32)
        np.testing.assert_array_equal(encode(duplicate, 4).decode(4), duplicate)

    def test_quantization_has_independent_groups_and_invalid_shapes_are_rejected(self):
        x = np.random.default_rng(482).normal(size=(4, 128)).astype("<f4")
        x[:, -64:] *= 1000
        for bits in (4, 8):
            result = encode(x, bits)
            np.testing.assert_array_equal(result.decode(bits)[:, :64], encode(x[:, :64], bits).decode(bits))
            self.assertLess(np.linalg.norm(result.decode(bits) - x), .2 * np.linalg.norm(x))
        for value, bits in ((x[:, :63], 8), (x, 5), (x[:0], 4), (x.ravel(), 4), (x.astype(float), 4)):
            with self.assertRaises(ReferenceFailure):
                encode(value, bits)

    def test_small_real_file_roundtrip_and_speaker_axis_order(self):
        x = np.tile(np.arange(16, dtype=np.float32), (2, 4))
        y = np.arange(18, dtype="<u2").reshape(3, 2, 3)
        a, b = "talker.example", "speaker_encoder.conv.weight"
        tensors = {a + ".weight": {"dtype": "BF16", "shape": list(x.shape)},
                   b: {"dtype": "BF16", "shape": list(y.shape)}}
        shapes, header, n = ex._format(tensors, {a: 4})
        self.assertEqual(len(header) % 8, 0)
        self.assertEqual(json.loads(header[8:]), shapes)
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            # Supply an upstream [output, input, kernel] layout.
            raw = {b: {"dtype": "BF16", "shape": [3, 3, 2]}, a + ".weight": tensors[a + ".weight"]}
            _, original_header, size = ex._format(raw, {})
            parent = ex._destination(folder / "parent", original_header, size)
            ex.view(parent, a + ".weight")[:] = compact(x)
            ex.view(parent, b)[:] = y
            path = folder / "converted"
            out = ex._destination(path, header, n)
            record = ex._export(parent, out, out, {a: 4}, "division")
            self.assertEqual(record["transposed"], 1)
            reopened = Weights(path)
            np.testing.assert_array_equal(ex.view(reopened, b), y.transpose(0, 2, 1))
            np.testing.assert_array_equal(reopened.matrix("example"), x)
            self.assertEqual(ex._compare(out, reopened), ({}, {}))
            wrong = ex._destination(folder / "different", header, n)
            self.assertGreater(len(ex._compare(wrong, reopened)[0]), 0)
            with self.assertRaises(FileExistsError):
                ex._destination(path, header, n)

    def test_precise_recipe_rejects_incomplete_overrides(self):
        with self.assertRaises(ReferenceFailure):
            recipe({"quantization_config": {}, "quantization": {}}, {})


    def test_precision_excludes_early_stop_and_keeps_all_fifteen_residual_choices(self):
        primary = np.zeros((2, 3072))
        residual = np.zeros((2, 15, 2048))
        altered = primary.copy()
        altered[:, precision.EOS] = 99
        changed = residual.copy()
        changed[1, -1, 8] = 40
        metrics = precision.differences("design", (primary, residual), (altered, changed))
        totals = precision.aggregate([metrics])
        self.assertEqual(totals["primary"]["tv"]["max"], 0.)
        self.assertEqual(totals["residual"]["rows"], 30)
        self.assertEqual(totals["residual"]["changed"], 1)

    def test_predictor_teacher_never_conditions_on_current_or_future_target(self):
        class Tiny(Weights):
            def __init__(self):
                pass
            def codec(self, ids, level=0):
                return np.array([ids])
            def stack(self, x, *, predictor=False, observe=None):
                return np.cumsum(x, axis=0)
            def linear(self, x, name, **kw):
                return x
        codes = np.arange(16)
        actual = precision.residual(Tiny(), np.array([15]), codes)
        self.assertEqual(actual[:, 0].tolist(), (15 + np.cumsum(codes[:15])).tolist())
        codes[-1] += 20
        np.testing.assert_array_equal(actual, precision.residual(Tiny(), np.array([15]), codes))
        codes[-2] += 20
        other = precision.residual(Tiny(), np.array([15]), codes)
        np.testing.assert_array_equal(actual[:-1], other[:-1])
        self.assertEqual(other[-1, 0] - actual[-1, 0], 20)
