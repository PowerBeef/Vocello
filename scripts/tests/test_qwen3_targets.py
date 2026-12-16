"""Loss alignment and adapter isolation, independent of installed Torch, model downloads or GPU."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qwen3_dense import ReferenceFailure  # noqa: E402
from qwen3_packing import compact, encode, expand  # noqa: E402
from qwen3_targets import EOS, IGNORE, RANK, adapters, targets  # noqa: E402
from qwen3_transfer import compare, response, slopes, transport  # noqa: E402


class SupervisionTests(unittest.TestCase):
    def test_each_directional_probe_needs_the_correct_sign_magnitude_and_resolution(self):
        probes = [(.1, 4., 5.), (.05, 4.25, 4.75)]
        self.assertEqual(slopes(5., probes)["relativeErrors"], [0., 0.])
        for bad in [probes[::-1], probes[:1], [probes[0], (.05, 4.75, 4.25)], [(.1, 4., 4.8), probes[1]],
                    [probes[0], (.05, 4.25, np.nan)]]:
            with self.assertRaises(ReferenceFailure):
                slopes(5., bad)
        with self.assertRaises(ReferenceFailure):
            slopes(0., probes)

    def test_projection_norms_mark_zero_denominators_and_orthogonal_updates(self):
        a = np.asarray([[3, 4]], dtype="f")
        zero = np.zeros_like(a)
        self.assertIsNone(response(zero, a)["ratio"])
        self.assertIsNone(response(zero, a)["relativeError"])
        self.assertIsNone(response(a, zero)["cosine"])
        self.assertEqual(response(a, zero)["relativeError"], 1)
        self.assertEqual(response(a, -2 * a)["cosine"], -1)
        self.assertEqual(response(a, -2 * a)["ratio"], 2)
        self.assertEqual(response(a, np.asarray([[4, -3]], dtype="f"))["cosine"], 0.)
        for bad in (zero.T, a + np.inf, a.astype(float)):
            with self.assertRaises(ReferenceFailure):
                response(a, bad)

    def test_small_and_large_q8_updates_are_referenced_to_the_unchanged_export(self):
        x = expand(compact(np.linspace(-1., 1., 128, dtype="f").reshape(2, 64)))
        zero = encode(x, 8, "away")
        probe = np.eye(64, dtype="f")
        delta = np.zeros_like(x)
        delta[0, 0] = .00001
        vanished = transport(zero, x, x + delta, probe, "away")
        self.assertEqual(vanished["changed"], 0)
        self.assertEqual(vanished["packing"]["relativeError"], 1)
        self.assertIsNone(vanished["projections"]["cosine"])
        delta[0, 0] = -.2
        result = transport(zero, x, x + delta, probe, "away")
        self.assertEqual(result["groups"], 2)
        self.assertEqual(result["changedScales"], 1)
        self.assertGreater(result["changedDespiteNoRoundChange"], 0)
        self.assertEqual(result["packing"], result["projections"])
        self.assertGreater(result["changedCodes"], 0)

    def test_lower_objective_cannot_conceal_code_and_stop_regressions(self):
        base = {"primaryHits": 2, "residualHits": 30, "primaryCE": 4., "residualCE": .5, "objective": 4.15}
        trial = dict(base, objective=1., residualHits=29, stopGreedy=True, freeRun={
            "stopped": False, "groups": 4, "matchedCodes": [16, 7]})
        report = compare(base, trial)
        self.assertTrue(report["objectiveOnlyWouldMiss"])
        self.assertEqual(report["exceptions"], ["residualHits", "freeStop", "freeCodes"])
        trial.update(residualHits=30, freeRun={"stopped": True, "groups": 2, "matchedCodes": [16, 16]})
        self.assertFalse(compare(base, trial)["objectiveOnlyWouldMiss"])

    def test_prefix_is_not_a_label_and_stop_appears_once_before_padding(self):
        first, second = np.arange(32).reshape((2, 16)), np.arange(160, 240).reshape(5, 16)
        trial = targets([15, 24], [first, second])
        self.assertEqual(trial.primary[0].tolist(), [IGNORE] * 14 + [0, 16, EOS] + [IGNORE] * 12)
        self.assertEqual(trial.primary[1].tolist(), [IGNORE] * 23 + [160, 176, 192, 208, 224, EOS])
        self.assertEqual(trial.frame_positions.tolist(), [[0, 14], [0, 15]] + [[1, 23 + i] for i in range(5)])
        for i, row in enumerate(np.vstack((first, second))):
            self.assertEqual(trial.earlier[i].tolist(), row[:15].tolist())
            self.assertEqual(trial.residual[i].tolist(), row[1:].tolist())
        self.assertEqual(trial.residual.size, 105)
        self.assertEqual(int(np.count_nonzero(trial.primary == EOS)), 2)

    def test_last_residual_never_enters_same_frame_inputs(self):
        x = np.arange(64).reshape(4, 16)
        a = targets([20], [x])
        x[1, 15] += 1
        b = targets([20], [x])
        np.testing.assert_array_equal(a.earlier, b.earlier)
        np.testing.assert_array_equal(a.primary, b.primary)
        self.assertEqual(np.argwhere(a.residual != b.residual).tolist(), [[1, 14]])

    def test_invalid_codec_and_alignment_fail_before_supervision(self):
        good = np.zeros((2, 16), dtype=int)
        for bad in (good + 2048, good - 1, good.astype(float), good[:0], good[:, :-1], good[None]):
            with self.assertRaises(ReferenceFailure):
                targets([2], [bad])
        for prefixes in ([], [True], [2, 2], [0], [8193]):
            with self.assertRaises(ReferenceFailure):
                targets(prefixes, [good])

    def test_adapter_match_is_anchored_and_fails_closed_on_shape_or_precision_drift(self):
        header = {f"talker.model.layers.{i}.self_attn.{part}_proj.weight": {"dtype": "BF16", "shape": [width, 2048]}
                  for i in range(28) for part, width in (("q", 2048), ("v", 1024))}
        key = next(iter(header))
        for unrelated in ("talker.code_predictor.model.layers.0.self_attn.q_proj.weight",
                          "talker.model.layers.28.self_attn.q_proj.weight", key + ".scales",
                          key.replace("q_proj", "o_proj"), "extra." + key):
            header[unrelated] = header[key]
        selected = adapters(header)
        self.assertEqual(len(selected), 56)
        self.assertEqual(RANK * sum(x + y for x, y in selected.values()), 1605632)
        for bad in ({"dtype": "U32", "shape": [2048, 2048]}, {"dtype": "BF16", "shape": [2048, 1024]}):
            with self.assertRaises(ReferenceFailure):
                adapters({**header, key: bad})
        del header[key]
        with self.assertRaises(ReferenceFailure):
            adapters(header)
