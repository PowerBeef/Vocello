"""Loss alignment and adapter isolation, independent of installed Torch, model downloads or GPU."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qwen3_dense import ReferenceFailure  # noqa: E402
from qwen3_targets import EOS, IGNORE, RANK, adapters, targets  # noqa: E402


class SupervisionTests(unittest.TestCase):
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
