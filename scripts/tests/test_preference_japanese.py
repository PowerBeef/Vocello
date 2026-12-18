"""Artificial spelling and phone contrasts. No study data or models."""
from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import preference_japanese as study  # noqa: E402
from qc import preference_japanese as ja  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class ReadingTests(unittest.TestCase):
    def test_each_voice_withheld_and_punctuation_preserved(self):
        pairs = [("Aあ", "Aあ")] * 3
        text, meta = study.alternate("A、亜。", pairs)
        self.assertEqual(text, "A、あ。")
        self.assertEqual(meta["minimumOtherVoices"], 2)
        self.assertEqual(meta["forced"], 6)
        self.assertIsNone(study.alternate("A亜", pairs[:2])[0])
        self.assertIsNone(study.alternate("A亜", pairs + [("Aい", "Aあ")])[0])
        self.assertIsNone(study.alternate("A亜", [("A亜", "A亜")] * 4)[0])

    def test_ambiguous_indices_and_multiple_changes(self):
        self.assertEqual(ja.forced("亜", "ああ"), {})
        self.assertIsNone(ja.shared_change("亜亜", [("ああ", "ああ")] * 3))
        self.assertIsNone(ja.shared_change("亜", [("ア", "ア")] * 3))
        with self.assertRaises(MultimodalError):
            ja.substitute("Ａ亜", 1, "あ")

    def test_brackets(self):
        self.assertIsNone(ja.span([1], [1]))
        self.assertEqual(ja.span([1, 2, 3], [1, 3]), dict(start=1, stop=2, added=0))
        self.assertEqual(ja.span([2], [2, 3]), dict(start=1, stop=1, added=1))
        self.assertEqual(ja.span([1, 2], [3, 2]), dict(start=0, stop=1, added=1))

    def test_all_ctc_segmentations_and_abstention(self):
        scores = np.log(np.array([[.1, .4, .3, .2], [.25, .25, .25, .25]]))
        labels = ["a", "b", "ab"]
        result = ja.likelihood(scores, labels, ["a", "b"])
        self.assertIsNotNone(result)
        assert result is not None
        # a+b, ab+blank, blank+ab and ab+ab.
        self.assertAlmostEqual(np.exp(result[0]), (.4 + .2 + .1 + .2) * .25)
        self.assertEqual(result[1], 2)
        self.assertIsNone(ja.likelihood(scores, labels, ["a", "p"]))
        self.assertIsNone(ja.likelihood(scores, ["a", "aa", "aaa"], ["a"] * 18))

    def test_scores_must_agree(self):
        def fit(cost, score):
            return dict(paths=[dict(cost=2, logProbability=-9), dict(cost=cost, logProbability=score)])
        pair = dict(phones=fit(1, -4), phonesB=fit(1, -8))
        self.assertEqual(ja.direction(pair, 0), "same")
        self.assertEqual(ja.direction(pair, 1), "alternative")
        for change, want in ((fit(3, -4), "mixed"), (fit(2, -4), "mixed"), (fit(1, None), "unavailable")):
            self.assertEqual(ja.direction(dict(pair, phonesB=change), 1), want)
        with self.assertRaises(MultimodalError):
            ja.direction({"phones": fit(1, -4)}, 1)
