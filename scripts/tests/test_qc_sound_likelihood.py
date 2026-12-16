"""Compare the shared forward/backward algorithm with direct enumeration and complete rescoring."""
import itertools
import math
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import regional_likelihood as ctc, sound_likelihood as sounds  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class SoundLikelihoodTests(unittest.TestCase):
    def test_every_single_change_matches_raw_enumeration(self):
        labels = ["", "a", "i", "ai", "a", "", "ia", "ii"]
        matrix = np.random.default_rng(426).random((4, len(labels)))
        matrix /= matrix.sum(axis=1)[:, None]
        brute: dict[str, float] = {}
        for path in itertools.product(range(len(labels)), repeat=4):
            probability = math.prod(matrix[j, token] for j, token in enumerate(path))
            word = "".join(labels[t] for j, t in enumerate(path) if j == 0 or t != path[j - 1])
            brute[word] = brute.get(word, 0.) + probability
        self.assertAlmostEqual(sum(brute.values()), 1.)
        for word in brute:
            if not word:
                continue
            probes = [(i, "i" if ch == "a" else "a") for i, ch in enumerate(word)]
            values, _ = sounds.changes(np.log(matrix), labels, [0, 5], word, probes)
            legacy, _ = sounds.changes(np.log(matrix), labels, [0, 5], word, probes, compact=False)
            self.assertEqual(values, legacy)
            for (i, other), score in zip(probes, values, strict=True):
                changed = word[:i] + other + word[i + 1:]
                if not brute.get(changed):
                    self.assertIsNone(score)
                    continue
                assert score is not None
                self.assertAlmostEqual(score, math.log(brute[word] / brute[changed]), places=6)

    def test_reuse_works_with_diacritics_long_tokens_and_zero_probabilities(self):
        labels = ["", "i", "a", "o", "o", "ã", "ião", "̃", "oa", "iii", "õ", "ĩa", ""]
        scores = np.log(np.random.default_rng(595).random((135, len(labels))))
        scores[::3, 1::2] = -np.inf
        scores -= np.logaddexp.reduce(scores, axis=1)[:, None]
        word = "iiãoaiãoii" * 4
        probes = [(j, "o" if ch == "i" else "i") for j, ch in enumerate(word) if ch != "̃"]
        x, _ = ctc._mass(scores, labels, [0, 12], word)
        assert x is not None
        values, _ = sounds.changes(scores, labels, [0, 12], word, probes)
        for (i, other), score in zip(probes, values, strict=True):
            y, _ = ctc._mass(scores, labels, [0, 12], word[:i] + other + word[i + 1:])
            assert y is not None and score is not None
            self.assertAlmostEqual(score, x - y, places=6)

    def test_missing_is_not_a_vote_or_a_tie(self):
        x = np.log(np.ones((3, 3)) / 3)
        args = x, ["", "a", "b"], [0]
        values, why = sounds.changes(*args, "a", [(0, "b"), (0, "c")])
        self.assertEqual(why, "compared")
        self.assertEqual(values, [0, None])
        self.assertEqual([sounds._vote(n) for n in (2, 0, None, -1)], [1, 0, None, -1])
        self.assertEqual(sounds.changes(*args, "aaa", [(0, "b")]), ([None], "impossible"))
        self.assertEqual(sounds.changes(*args, "c", [(0, "b")]), ([None], "unsupported"))
        with patch.object(ctc, "CELLS", 2):
            self.assertEqual(sounds.changes(*args, "a", [(0, "b")]), ([None], "budget"))
        with self.assertRaises(MultimodalError):
            sounds.changes(*args, "a", [(0, "a")])
        with self.assertRaises(MultimodalError):
            sounds.changes(*args, "a", [(1, "b")])

    def test_compare_the_same_probes_before_balancing(self):
        left, right = [], []
        for side, i in itertools.product((0, 1), range(10)):
            x = {"index": i, "pair": "iu", "other": "ui"[side], "side": side, "phones": 1, "phonesB": 1}
            left.append(x)
            right.append(dict(x, phonesB=-1 if side else 1))

        def group(probes):
            return [{"language": "korean", "input": "test", "probes": probes}]

        def matched():
            return sounds._matched(group(left), group(right))["all"]

        self.assertEqual(matched()["posterior"]["originalShare"], .5)
        right[0]["phones"] = None
        self.assertEqual(matched()["decoded"]["directions"], 19)
        self.assertIsNone(matched()["decoded"]["originalShare"])
        right[0]["other"] = "x"
        with self.assertRaises(MultimodalError):
            matched()
