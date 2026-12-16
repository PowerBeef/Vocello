"""Tiny precision fixtures. No model reads or memory-heavy captures."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import store  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402
from qwen3_dense import CP, ReferenceFailure  # noqa: E402
import qwen3_sensitivity as study  # noqa: E402


class SensitivityTests(unittest.TestCase):
    def test_fixed_sample_is_causal_and_includes_the_last_real_group(self):
        self.assertEqual(study._positions(4), [0, 1, 2, 3])
        self.assertEqual(study._positions(17), [0, 5, 11, 16])
        for invalid in (0, 3, 4097):
            with self.assertRaises(ReferenceFailure):
                study._positions(invalid)

    def test_payload_only_counts_predictor_q4_changes_and_requires_every_component(self):
        leaf = "talker." + CP
        keys = [leaf + "small_to_mtp_projection", *(leaf + f"lm_head.{n}" for n in range(15))]
        for i in range(5):
            layer = leaf + f"model.layers.{i}."
            keys.extend(layer + "self_attn." + letter + "_proj" for letter in "qkvo")
            keys.extend(layer + "mlp." + name + "_proj" for name in ("up", "gate", "down"))
        bits = {k: 4 for k in keys} | {"talker.codec_head": 4, "talker.model.text_embedding": 8}
        header = {k + ".weight": {"dtype": "BF16", "shape": [2, 64]} for k in keys}
        sizes, names = study._payload(bits, header)
        self.assertEqual(len(names), 51)
        self.assertEqual(sizes["predictor"], 51 * 64)
        self.assertEqual(sizes["layers"], sizes["attention"] + sizes["feedForward"])
        self.assertEqual(sizes["predictor"], sizes["heads"] + sizes["layers"] + sizes["projection"])
        with self.assertRaises(ReferenceFailure):
            study._payload(bits | {keys[0]: 8}, header)
        del bits[keys[-1]]
        with self.assertRaises(ReferenceFailure):
            study._payload(bits, header)
        with self.assertRaises(ReferenceFailure):
            study._component("model.layers.0.self_attn.q_proj")

    def test_distance_and_grouping_preserve_head_position_and_report_control_changes(self):
        original = np.zeros((4, 15, 2048), dtype=np.float32)
        shifted = original.copy()
        shifted[2, 14, 42] = 100.
        different, same = study._distance(original, shifted), study._distance(original, original)
        sample = {"steps": 7, "differentRawBest": 4, "differentDraws": 1, "sampleTV": {"mean": .5},
                  "firstDrawSame": True, "maxEOSChange": .1, "paths": [{"finalDrawEOS": v} for v in (True, False)],
                  "rawTV": {"mean": .1}}
        data = {"residual": {"installed": different} | {k: same for k in (*study.ARMS, "uniform", "talker")},
                "primary": sample, "higher": {**sample, "firstDrawSame": False},
                "control": {"steps": 7, "differentDraws": 1}}
        report = study._summary([data, data])
        arm = report["residual"]["installed"]
        self.assertEqual((arm["rows"], arm["changed"]), (120, 2))
        self.assertEqual(arm["changedByPosition"], [0, 0, 2, 0])
        self.assertEqual(arm["changedByHead"], [0] * 14 + [2])
        self.assertEqual(report["residual"]["predictor"]["closerHistories"], 2)
        self.assertEqual(report["primary"]["nativeFP32ControlDrawChanges"], 2)
        self.assertEqual(report["higher"]["changedFirstDraws"], 2)
        self.assertEqual(report["primary"]["changedFinalStops"], 2)
        self.assertEqual(report["residual"]["talker"]["closerHistories"], 2)
        with self.assertRaises(ReferenceFailure):
            study._summary([{**data, "control": {"steps": 1}}])
        shifted[2, 3, 7] = np.nan
        with self.assertRaises(ReferenceFailure):
            study._distance(original, shifted)
        with self.assertRaises(ReferenceFailure):
            study._distance(original[:3], original[:3])

    def test_requires_private_output_directory_before_replay(self):
        with tempfile.TemporaryDirectory() as tmp, self.assertRaises(MultimodalError):
            study.run(store.Layout(Path(tmp).resolve()), "source", "pack", "capture", [], "../invalid")
