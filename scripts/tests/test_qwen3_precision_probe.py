"""Separate precision search from retest and account only for changed matrix bytes."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock

from qc import store
import qwen3_precision_probe as probe
from qwen3_dense import ReferenceFailure


class ProbeTests(unittest.TestCase):
    def test_changed_native_control_or_mismatched_capture_refused_before_opening_weights(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp).resolve())
            root = layout.private / "sensitivity"
            prior = root / "prior" / "result.json"
            prior.parent.mkdir(parents=True)
            for changes, capture in ((1, "original"), (0, "other")):
                store.write_json_atomic(prior, {
                    "schema": "vocello.qwen3.sensitivity/1", "neverGates": True, "capture": capture,
                    "uniformSHA256": "same", "export": "same", "additionalPackedBytesPerParent": {},
                    "summary": {"primary": {"nativeFP32ControlDrawChanges": changes}},
                })
                with self.assertRaisesRegex(ReferenceFailure, "different parent comparison"):
                    probe.Study(layout, "prior", root / "new", root / "unused", Mock(), Mock(), Mock(),
                                "original", "same", "same", {})
                self.assertFalse((root / "new").exists())

    def test_complete_non_duplicated_component_choices(self):
        m = probe.inventory()
        self.assertEqual(len(m), 102)
        self.assertTrue(all(k <= m["predictor"] for k in m.values()))
        self.assertEqual(len(m["predictor"]), 51)
        self.assertEqual(len(m["attention-123"]), 12)
        self.assertEqual(len(m["attention-q-o"]), 10)
        self.assertEqual(len(m["mlp-gate-up"]), 10)
        self.assertEqual(m["attention-1"] | m["mlp-1"], m["block-1"])
        self.assertEqual(m["only-2-up"] & m["block-1"], set())
        self.assertEqual(len(m["only-5-k"] & m["attention-k"]), 1)
        self.assertEqual(probe.payload({"talker.a.weight": {"shape": [7, 128], "dtype": "BF16"}},
                                       frozenset({"a"})), 448)
        with self.assertRaises(ReferenceFailure):
            probe.payload({"talker.a.weight": {"shape": [7, 32], "dtype": "BF16"}}, frozenset({"a"}))

    def test_unseen_positions_may_not_reuse_a_search_measurement(self):
        self.assertEqual(probe.new_positions(32, [0, 10, 21, 31]), [4, 12, 20, 28])
        with self.assertRaises(ReferenceFailure):
            probe.new_positions(32, [4, 10, 21, 31])

    def test_only_mean_distance_counted_and_zero_change_can_win(self):
        costs = {"installed": 0, "needle": 2 * probe.MIB, "next": 3 * probe.MIB, "smaller": probe.MIB}
        rows = [{k: {"meanTV": v, "different": mistakes} for k, v, mistakes in
                 (("installed", .5, 0), ("needle", .25, 60), ("next", .25, 2), ("smaller", .5, 0))}]
        initial = probe.summary(rows)
        self.assertEqual(probe.pick(initial, costs)["1"], "installed")
        self.assertEqual(probe.pick(initial, costs)["3"], "needle")
        self.assertEqual(initial["needle"]["closer"], 1)
        self.assertEqual(initial["needle"]["different"], 60)
