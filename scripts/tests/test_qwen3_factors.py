"""The storage experiment must reproduce the prior run and compare only legal choices."""
from pathlib import Path
import tempfile
import unittest

import numpy as np

from qc import store
import qwen3_factors as factors
from qwen3_dense import ReferenceFailure
from qwen3_supervision import _prior, run
from qwen3_targets import EOS


class FactorTrialTests(unittest.TestCase):
    def test_two_initial_stops_and_unused_classes_do_not_change_legal_choices(self):
        left = np.zeros((7, 3072), dtype=np.float32)
        details = np.zeros((6, 15, 2048), dtype=np.float32)
        right = left.copy()
        right[:2, EOS] = 400
        right[:, EOS + 1] = 500
        out = factors.stability((left, details), (right, details))
        self.assertEqual(out["leading"]["maxTV"], 0)
        self.assertEqual(out["leading"]["changed"], 0)
        self.assertEqual(out["stop"][1]["count"], 0)
        self.assertEqual(right[1, EOS], 400)
        right[2, EOS] = 100
        extra = details.copy()
        extra[5, 14, 2047] = 1
        out = factors.stability((left, details), (right, extra))
        self.assertEqual(out["stop"][1], {"count": 1, "maxProbability": 1.})
        self.assertEqual(out["leading"]["changed"], 1)
        self.assertEqual(out["details"]["changed"], 1)
        self.assertEqual(out["details"]["positions"], 90)
        self.assertGreater(out["leading"]["maxTV"], .99)

    def test_missing_and_nonfinite_activations_refused(self):
        x = np.zeros((7, 3072), np.float32)
        y = np.zeros((6, 15, 2048), np.float32)
        for other in ((x[:-1], y), (x, y[:, :-1]), (x, y + np.inf), (x + np.nan, y)):
            with self.assertRaises(ReferenceFailure):
                factors.stability((x, y), other)

    def test_verified_control_rejects_changes_and_nested_comparisons(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp).resolve())
            target = layout.private / "supervision" / "control" / "result.json"
            target.parent.mkdir(parents=True)
            expected = {"schema": "s", "seed": 64, "torchLock": "t", "device": "cpu",
                        "audioQuality": "NOT_ASSESSED", "checks": {}, "transport": "e"}
            trial = {"recipe": {"name": "small"}}
            store.write_json_atomic(target, dict(expected, synthetic=trial))
            self.assertEqual(_prior(layout, "control", expected, "small"), (store.sha256_file(target), trial))
            with self.assertRaises(ReferenceFailure):
                _prior(layout, "control", expected, "exercise")
            for edit in ({"factors": {}}, {"transport": "other"}, {"checks": {"drift": True}}, {"seed": 0}):
                store.write_json_atomic(target, dict(expected, synthetic=trial, **edit))
                with self.assertRaises(ReferenceFailure):
                    _prior(layout, "control", expected, "small")
            for session, transport in (("unused", None), ("control", "pack")):
                with self.assertRaises(ReferenceFailure):
                    run(layout, "source", session, transport, factors_from="control")
