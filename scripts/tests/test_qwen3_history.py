"""Check stored-history math without production weights, audio or GPU access."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import store  # noqa: E402
import qwen3_history as history  # noqa: E402


class TalkerHistoryTests(unittest.TestCase):
    def test_only_the_first_different_book_has_a_common_prefix(self):
        control = np.zeros((5, 15), dtype=int)
        other = control.copy()
        other[1, 14], other[3, :3], other[4, 0] = 2047, 2, 1
        row = history.residual_changes(control, other)
        self.assertEqual(row["firstDifferentBook"], [2] + [0] * 13 + [1])
        self.assertEqual((row["changedGroups"], row["firstGroup"], row["allDifferentPositions"]), (3, 1, 5))
        self.assertIsNone(history.residual_changes(control, control)["firstGroup"])
        for invalid in (other[:-1], other + 1, other - 1, other.astype(float)):
            with self.assertRaises(ValueError):
                history.residual_changes(control, invalid)

    def test_predictor_binds_all_four_arms_and_requires_an_exact_control(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            native = root / "native"
            native.mkdir()
            store.write_json_atomic(root / "trace-0.json", {"codes": [[4] + [1] * 15]})
            def record(label, value):
                path = native / f"predictor-0-{label}.json"
                data = json.dumps([[value] + [1] * 14]).encode()
                path.write_bytes(data)
                path.with_suffix(".json.sha256").write_bytes(hashlib.sha256(data).digest())
                return path
            def read():
                return history.predictor(root, [{"frames": 1, "traceSHA256": "a"}])[0]
            for label, value in zip(("fp16-fp16", "fp16-fp32", "fp32-fp16", "fp32-fp32"), (1, 2, 1, 2)):
                record(label, value)
            row = read()
            self.assertEqual(row["varyPredictorAtFullTalker"]["changedGroups"], 1)
            self.assertEqual(row["varyTalkerAtFullPredictor"]["changedGroups"], 0)
            self.assertEqual(row["vsRecorded"]["fp16-fp32"]["firstDifferentBook"][0], 1)
            for invalid in (True, 1.0, -1, 2048):
                record("fp16-fp32", invalid)
                with self.assertRaisesRegex(ValueError, "invalid predictor history"):
                    read()
            record("fp16-fp32", 2)
            path = record("fp16-fp16", 2)
            with self.assertRaisesRegex(ValueError, "isolated predictor differs"):
                read()
            path.write_bytes(b"[]")
            with self.assertRaisesRegex(ValueError, "changed predictor"):
                read()

    def test_random123_and_cumulative_order(self):
        self.assertEqual(history.philox(0, 0), 0x6627E8D5)
        # Independent full-width products with the round key derived by index.
        self.assertEqual(history.philox(0, 19), 0xA0F814D1)
        self.assertEqual(history.philox(1 << 32, 0), 0xFDDE3E0B)
        self.assertEqual(history.philox(0xFEDCBA9876543210, 19), 0x11655137)
        p = np.zeros((1, 2049))
        p[0, [0, 500, 999, 2048]] = .25
        self.assertEqual(history.draw(p, 0).tolist(), [500])
        p[0, 0] = p[0, 500] = p[0, 999] = 0
        p[0, -1] = 1
        self.assertEqual(history.draw(p, 0).tolist(), [2150])
        for seed in (-1, 2**64, True):
            with self.assertRaises(ValueError):
                history.philox(seed, 0)

    def test_repetition_once_only_after_use_and_both_signs(self):
        scores = np.zeros((4, 3072), dtype=np.float32)
        scores[:, :2] = 3
        scores[:, 2:4] = -1
        scores[:, 4:] = -10
        raw, sampled = history.distribution(scores, np.array([0, 0, 2]))
        self.assertTrue(np.all(raw[:, 0] == raw[:, 1]))
        self.assertEqual(sampled[0, 0], sampled[0, 1])
        np.testing.assert_allclose(sampled[1:, 0] / sampled[1:, 1], np.exp((3/1.05 - 3)/.9), rtol=1e-6)
        self.assertTrue(np.all(sampled[:3, 2] == sampled[:3, 3]))
        self.assertAlmostEqual(sampled[3, 2] / sampled[3, 3], np.exp(-.05/.9), places=6)

    def test_reserved_ids_prohibited_and_top_k_ties_included(self):
        scores = np.full((3, 3072), -5., dtype=np.float32)
        scores[:, :49] = 2
        scores[:, 49:52] = 1
        scores[:, 2048:] = 9
        raw, p = history.distribution(scores, np.array([111, 450]))
        self.assertEqual(np.sum(p > 0, axis=1).tolist(), [52, 52, 50])
        self.assertTrue(np.all(raw[:, -1] > .9))
        self.assertTrue(np.all(p[:2, -1] == 0))
        self.assertGreater(p[2, -1], .9)
        self.assertEqual(p[2, 49], 0)
        with self.assertRaises(ValueError):
            history.distribution(scores, np.array([0, 2048]))
        with self.assertRaises(ValueError):
            history.distribution(scores, np.array([0]))
        scores[1, 3050] = np.nan
        with self.assertRaises(ValueError):
            history.distribution(scores, np.array([1, 2]))

    def test_changes_include_stop_and_keep_observed_history(self):
        scores = np.full((3, 3072), -120.)
        scores[0, 1] = scores[1, 4] = scores[2, 2150] = 40
        codes = np.array([1, 4])
        repeat = history.compare(scores, scores, codes, 5)
        self.assertIsNone(repeat["firstDifferentDraw"])
        self.assertEqual(repeat["steps"], 3)
        self.assertEqual(repeat["paths"][0]["offRecordedDraw"], 0)
        self.assertEqual(repeat["rawTV"]["max"], 0)
        other = scores.copy()
        other[0, 2] = other[2, 12] = 160
        different = history.compare(scores, other, codes, 5)
        self.assertEqual(different["firstDifferentDraw"], 0)
        self.assertEqual(different["differentDraws"], 2)
        self.assertTrue(different["paths"][0]["finalDrawEOS"])
        self.assertFalse(different["paths"][1]["finalDrawEOS"])
        self.assertEqual(different["maxEOSChange"], 1)

    def test_hash_and_order_are_mandatory(self):
        with tempfile.TemporaryDirectory() as temp:
            layout = store.Layout(Path(temp).resolve())
            root = layout.private / "multimodal" / "test"
            plan = root / "speech-plan.json"
            store.write_json_atomic(plan, {"takes": [{}] * 4})
            store.write_json_atomic(root / "source.json", {"planSHA256": store.sha256_file(plan)})
            items = [{"session": "test", "index": i} for i in range(4)]
            _, inputs = history.sources(layout, ["test"], items)
            self.assertEqual(len(inputs), 4)
            with self.assertRaises(ValueError):
                history.sources(layout, ["test"], items[::-1])
            store.write_json_atomic(plan, {"takes": [1] * 4})
            with self.assertRaises(ValueError):
                history.sources(layout, ["test"], items)
            logits = root / "talker-0-fp16.f32"
            data = bytes(3 * 3072 * 4)
            logits.write_bytes(data)
            (root / (logits.name + ".sha256")).write_bytes(hashlib.sha256(data).digest())
            self.assertEqual(history.read_logits(root, 0, "fp16", 2)[0].shape, (3, 3072))
            logits.write_bytes(bytes([1]) + data[1:])
            with self.assertRaises(ValueError):
                history.read_logits(root, 0, "fp16", 2)
            with self.assertRaises(ValueError):
                history.read_logits(root, 0, "fp16", 3)
