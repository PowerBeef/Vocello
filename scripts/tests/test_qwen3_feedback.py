"""Fixed-code tests for the optional Talker feedback probe."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import store  # noqa: E402
from qwen3_feedback import measure, propagation, replace  # noqa: E402
from qwen3_history import EOS, residual_changes  # noqa: E402


class FeedbackTests(unittest.TestCase):
    def setUp(self):
        self.codes = np.ones((21, 16), dtype=np.int32)
        self.alternate = self.codes[:, 1:].copy()
        self.alternate[[0, 7, 20], 4] = 2
        self.alternate[0, 13] = 3
        self.logits = np.full((22, 3072), -1000, dtype=np.float32)
        self.logits[:-1, 1] = 0
        self.logits[-1, EOS] = 0

    def test_injects_one_complete_group_or_all_while_forcing_first_codes(self):
        for mode, indices in [("first", [0]), ("all", [0, 7, 20])]:
            alt, use = replace(self.codes, self.alternate, mode)
            self.assertEqual(use.tolist(), indices)
            self.assertEqual(alt[0, 14], 3)
            np.testing.assert_array_equal(alt[:, 0], 1)
            np.testing.assert_array_equal(alt[use, 1:], self.alternate[use])
            np.testing.assert_array_equal(np.flatnonzero(alt[:, 5] == 2), use)
            np.testing.assert_array_equal(self.codes, 1)
        for v in (self.alternate.astype(float), self.alternate[:, :-1], self.alternate * -1):
            with self.assertRaises(ValueError):
                replace(self.codes, v, "first")

    def test_lag_is_relative_to_last_changed_group_including_stop(self):
        other = self.logits.copy()
        other[[1, 8, 21], 3] = 100
        other[7, EOS] = 100
        steps = np.array([0, 7, 20])
        out = propagation(self.logits, other, self.codes[:, 0], 7, steps)
        self.assertEqual(out["identicalPrefix"], 1)
        self.assertEqual([r["steps"] for r in out["lag"].values()], [3, 6, 11, 1])
        self.assertEqual(out["lag"]["next"]["differentDraws"], 3)
        self.assertEqual(out["lag"]["next"]["sumFilteredTV"], 3)
        self.assertEqual(out["baselineOffRecorded"], 0)
        self.assertEqual(out["differentDraws"], 4)
        self.assertEqual(out["earlyStopChanges"], 1)
        self.assertTrue(out["stopChanged"])
        json.dumps(out, allow_nan=False)
        with self.assertRaisesRegex(ValueError, "preceding logits"):
            propagation(self.logits, other, self.codes[:, 0], 7, steps[1:])
        for wrong in [[21], [-1], [7, 1], [1, 1], [1.1]]:
            with self.assertRaisesRegex(ValueError, "positions"):
                propagation(self.logits, other, self.codes[:, 0], 7, np.array(wrong))

    def test_empty_and_last_only_are_well_defined(self):
        for indices in [[], [20]]:
            out = propagation(self.logits, self.logits, self.codes[:, 0], 11, np.array(indices, dtype=int))
            self.assertEqual(out["lag"]["next"]["steps"], len(indices))
            self.assertEqual(out["identicalPrefix"], 22 - len(indices))
            self.assertIsNone(out["firstDifferentDraw"])

    def test_requires_verified_residuals_and_memoizes_identical_substitutions(self):
        codes = self.codes[:, 1:]
        arms = {"fp16-fp16": codes, "fp16-fp32": self.alternate,
                "fp32-fp16": codes, "fp32-fp32": self.alternate}
        digests = {}
        proof = {"frames": len(codes), "sha256": digests,
                 "vsRecorded": {k: residual_changes(codes, v) for k, v in arms.items()}}
        seen = []

        def compute(alt):
            seen.append(alt)
            return self.logits

        with tempfile.TemporaryDirectory() as directory:
            native = Path(directory)
            for label, values in arms.items():
                path = native / f"predictor-5-{label}.json"
                store.write_json_atomic(path, values.tolist())
                digests[label] = store.sha256_file(path)
                path.with_suffix(".json.sha256").write_bytes(bytes.fromhex(digests[label]))
            report = measure(native, 5, proof, self.codes, 10, self.logits, compute, "both")
            self.assertEqual(len(seen), 2)
            self.assertEqual(report["arms"]["fp32-fp16"]["first"]["edits"], 0)
            self.assertEqual(report["arms"]["fp32-fp32"]["all"]["edits"], 3)
            digests["fp16-fp32"] = "changed"
            with self.assertRaisesRegex(ValueError, "residual report"):
                measure(native, 5, proof, self.codes, 10, self.logits, compute, "first")
            (native / "predictor-5-fp16-fp32.json").write_bytes(b"[]")
            with self.assertRaisesRegex(ValueError, "changed predictor codes"):
                measure(native, 5, proof, self.codes, 10, self.logits, compute, "first")
