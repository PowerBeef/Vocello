"""Only measure unambiguous Japanese vowel pairs with independent position and pitch support."""
import unittest

import numpy as np

from qc import japanese_moras as words, japanese_nuclei as jp


class JapaneseNucleiTests(unittest.TestCase):
    def test_projection_excludes_special_boundaries_and_compounds(self):
        self.assertEqual(words.moras("キャット"), ["a", "", "o"])
        self.assertEqual(words.moras("ティーン"), ["i", "", ""])
        self.assertIsNone(words.moras("ェ"))
        self.assertIsNone(words.moras("ア1"))
        self.assertIsNone(words.moras("ッョ"))
        noun = ("ミカタ", "名詞", "普通名詞", "1")
        particle = ("ノ", "助詞", "", "")
        example = words.project([noun, particle, ("テーガケ", *noun[1:3], "3")])
        self.assertEqual(example["moras"], 8)
        self.assertEqual(example["sequence"], list("iaaoeae"))
        self.assertEqual([(v["index"], v["boundary"], v["fall"]) for v in example["positions"]],
                         [(0, 1, True), (1, 2, False), (5, 3, True)])
        self.assertEqual(words.project([noun, noun])["positions"], [])
        self.assertEqual(words.project([("ニカ", *noun[1:3], "1,0")])["positions"], [])
        flat = words.project([("カタ", *noun[1:3], "0")])
        self.assertFalse(flat["positions"][0]["fall"])

    def test_unique_positions_and_mutual_support(self):
        heard = [{"phone": c, "start": (i + 1) / 10, "end": (i + 1) / 10 + .04} for i, c in enumerate("ɯma")]
        centers = jp._centers(list("ua"), heard, 1.)
        self.assertEqual(set(centers), {0, 1})
        self.assertAlmostEqual(centers[1], .32)
        self.assertEqual(set(jp._centers(list("uaa"), heard, 1.)), {0})
        self.assertEqual(jp._centers(list("ua"), heard, .1), {})
        values = np.r_[np.full(20, 2.), np.full(50, 1.)]

        def observe(other, signal=values):
            return jp._measure({"index": 0}, centers, other, signal)

        self.assertEqual(observe({})["status"], "alignment")
        self.assertEqual(observe({0: .2, 1: .32})["status"], "disagreement")
        self.assertEqual(observe(centers, np.full(43, np.nan))["status"], "pitch")
        too_fast = {0: .11, 1: .16}
        self.assertEqual(jp._measure({"index": 0}, too_fast, too_fast, values)["status"], "spacing")
        self.assertEqual(observe(centers)["delta"], 1.)
        self.assertEqual(observe(centers)["late"], 0.)
        self.assertIsNone(observe(centers)["early"])

    def test_equal_scores_and_single_label_never_create_evidence(self):
        row = {"boundary": 1, "nuclei": "ea", "fall": False, "delta": 1.}
        events = [row, dict(row, fall=True), dict(row, fall=True, delta=2.),
                  dict(row, nuclei="ia", delta=3.), dict(row, delta=None)]
        self.assertEqual(jp._compare(events, matched=True)["auc"], .75)
        self.assertEqual(jp._compare(events)["auc"], .375)
        self.assertIsNone(jp._compare([row])["auc"])
        self.assertEqual(jp._compare([], matched=True)["pairs"], 0)
