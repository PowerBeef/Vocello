"""Exhaustive tiny CTC paths and accounting for the regional comparison."""
from __future__ import annotations

import itertools
import math
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import long_phones, phones, regional_likelihood as study  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class RegionalLikelihoodTests(unittest.TestCase):
    def test_all_segmentations_raw_repetitions_and_folded_boundaries(self):
        labels = ["", "a", "i", "ai", "a", ""]
        matrix = np.random.default_rng(743).random((4, len(labels)))
        matrix /= matrix.sum(axis=1)[:, None]
        brute = {}
        for path in itertools.product(range(len(labels)), repeat=4):
            value = math.prod(matrix[j, token] for j, token in enumerate(path))
            text = "".join(labels[t] for j, t in enumerate(path) if j == 0 or t != path[j - 1])
            brute[text] = brute.get(text, 0.) + value
        self.assertAlmostEqual(sum(brute.values()), 1.)
        for text, value in brute.items():
            if text:
                score, reason = study._mass(np.log(matrix), labels, [0, 5], text)
                self.assertEqual(reason, "complete")
                assert score is not None
                self.assertAlmostEqual(score, math.log(value), places=11)

    def test_one_segmentation_agrees_with_reference_ctc(self):
        scores = np.log(np.array([[.1, .8, .1], [.3, .3, .4], [.2, .7, .1], [.5, .3, .2]]))
        for target in [[1], [2, 1], [1, 1, 2], [2, 1, 2]]:
            text = "".join(str(j) for j in target)
            value, why = study._mass(scores, ["", "1", "2"], [0], text)
            self.assertEqual(why, "complete")
            assert value is not None
            self.assertAlmostEqual(value, phones.ctc_log_likelihood(scores, target), places=11)

    def test_direction_normalization_and_exact_coverage(self):
        post = {"logprobs": np.log([[.1, .1, .8], [.3, .2, .5]]), "vocab": ["<blk>", "a", "i"]}
        value, why = study.contrast(post, [["a"], ["i"]])
        self.assertEqual(why, "complete")
        assert value is not None
        self.assertAlmostEqual(value, math.log(.69 / .07) / 2, places=8)
        self.assertEqual(study.contrast(post, [["i"], ["a"]])[0], -value)
        for first, reason in ((["i"], "indistinguishable"), (["a", "v"], "unsupported"),
                              (["a", "a"], "impossible")):
            self.assertEqual(study.contrast(post, [first, ["i"]]), (None, reason))
        with patch.object(study, "CELLS", 7):
            self.assertEqual(study.contrast(post, [["a", "i"], ["i"]]), (None, "budget"))
        with self.assertRaises(MultimodalError):
            study.contrast(dict(post, logprobs=post["logprobs"] - 1), [["a"], ["i"]])
        with self.assertRaises(MultimodalError):
            study.contrast(dict(post, vocab=["<blk>", "a", "a"]), [["a"], ["i"]])

    def test_restrict_to_shared_cohort_and_both_encoder_clocks(self):
        def records(states):
            return {i: {"language": "spanish", "controls": {"aboveRate": x}} for i, x in enumerate(states)}
        table = study.matched(records([True, False, True, False, True]), records([None, True, True, False, False]),
                              "spanish")
        self.assertEqual(table, {"texts": 5, "shared": 4, "excluded": 1, "decodedOnly": 1, "posteriorOnly": 1,
                                 "both": 1, "neither": 1})
        for role, expected in (("phones", 496), ("phonesB", 499)):
            self.assertEqual(long_phones._frames(role, 220500 + 110, 22050), expected)
            self.assertEqual(long_phones._frames(role, 220500 + 111, 22050), expected + 1)
            with self.assertRaises(MultimodalError):
                long_phones._frames(role, 1, 0)
