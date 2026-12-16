"""Exhaustive tiny CTC paths and accounting for the regional comparison."""
from __future__ import annotations

import itertools
import json
import math
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import long_phones, phones, regional_likelihood as study  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class RegionalLikelihoodTests(unittest.TestCase):
    def test_boundary_sharing_recovers_long_readings_under_the_same_budget(self):
        labels = [""] + ["a", "i"] * 6
        scores = np.log(np.random.default_rng(1213).dirichlet(np.ones(len(labels)), size=24))
        target = "ai" * 9
        expected, why = study._mass(scores, labels, [0], target, compact=False)
        self.assertEqual(why, "complete")
        # 19 blank states, 108 emitting states. No adjacent equal raw IDs.
        limit = 24 * (19 + 108)
        with patch.object(study, "CELLS", limit):
            self.assertEqual(study._mass(scores, labels, [0], target, compact=False), (None, "budget"))
            value, reason = study._mass(scores, labels, [0], target)
            self.assertEqual(reason, "complete")
            assert value is not None and expected is not None
            self.assertAlmostEqual(value, expected, places=11)
        with patch.object(study, "CELLS", limit - 1):
            self.assertEqual(study._mass(scores, labels, [0], target), (None, "budget"))

    def test_extreme_repeated_symbol_cannot_cancel_a_rare_different_raw_id(self):
        # An unstable total-minus-excluded calculation would produce zero here.
        scores = np.asarray([[-np.inf, 0., -620.], [-np.inf, 0., -730.]])
        expected = float(np.logaddexp(-620., -730.))
        for compact in (True, False):
            score, why = study._mass(scores, ["", "a", "a"], [0], "aa", compact=compact)
            self.assertEqual(why, "complete")
            self.assertEqual(score, expected)
            self.assertEqual(study._mass(scores[:, :2], ["", "a"], [0], "aa", compact=compact),
                             (None, "impossible"))

    def test_every_prefix_matches_full_graph_with_duplicate_ids_and_long_labels(self):
        rng = np.random.default_rng(20261216)
        labels = ["", "a", "ab", "b", "a", "", "aa", "ba", "bb", "aa", "aba", "b", "b"]
        for text in ["aabbabaab" * 4, "a" * 27, "abaabbab" * 3, "baba" * 7]:
            scores = np.log(rng.dirichlet(np.ones(len(labels)), size=81))
            scores[::5, ::3] = -np.inf
            old, new = {}, {}
            a, b = [study._mass(scores, labels, [0, 5], text, prefixes=out, compact=compact)
                    for out, compact in ((old, False), (new, True))]
            self.assertEqual(a[1], b[1])
            assert a[0] is not None and b[0] is not None
            self.assertAlmostEqual(a[0], b[0], places=10)
            for key in ("blank", "active"):
                np.testing.assert_allclose(old[key], new[key], atol=1e-10, rtol=0)

    def test_replay_uses_only_the_recorded_scheme_in_the_right_study(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory).resolve() / "score.json"
            self.assertEqual(study.revision("study/2", target, create=True), ("study/2", True))
            with self.assertRaises(MultimodalError):
                study.revision("study/2", target, create=False)
            for schema in ["study/1", "study/2", "study/3", "other/1"]:
                target.write_text(json.dumps({"analysis": {"schema": schema}}))
                with self.assertRaises(MultimodalError):
                    study.revision("study/2", target, create=True)
                if schema in ("study/1", "study/2"):
                    self.assertEqual(study.revision("study/2", target, create=False), (schema, schema == "study/2"))
                else:
                    with self.assertRaises(MultimodalError):
                        study.revision("study/2", target, create=False)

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
