"""Exact gallery probabilities and matched duration comparisons."""
import itertools
import unittest

import numpy as np

from qc import speaker_gallery as gallery
from qc.review_contract import MultimodalError


def recording(x, y, complete=True):
    v = np.asarray([x, y], dtype=float)
    return {"whole": v, "middle4s": v if complete else None}


class GalleryTests(unittest.TestCase):
    def test_exact_without_replacement_matches_all_subsets(self):
        for n in range(1, 10):
            for wrong in range(n + 1):
                for size in range(1, n + 1):
                    counts = [min(v) < wrong for v in itertools.combinations(range(n), size)]
                    self.assertAlmostEqual(gallery._probability(n, wrong, size), sum(counts) / len(counts))
        for args in ((0, 0, 1), (1, -1, 1), (1, 2, 1), (2, 1, 0)):
            with self.assertRaises(MultimodalError):
                gallery._probability(*args)

    def test_one_rival_without_a_window_and_ties(self):
        bank = {str(i): recording(0., 1.) for i in range(8)}
        bank["p"] = recording(1., 0.)
        bank["r"] = recording(1., 0., False)
        query = recording(1., 0.)
        all_scores = gallery._compare(bank, query, "p", "whole", .8, full_windows=False)
        assert all_scores
        self.assertAlmostEqual(all_scores["absent"]["1"], 1 / 9)
        self.assertAlmostEqual(all_scores["absent"]["8"], 8 / 9)
        self.assertAlmostEqual(all_scores["first"], 1 / 9)
        tie = gallery._compare(bank, query, "p", "whole", 1., full_windows=False)
        assert tie
        self.assertEqual(tie["wrong"], 0)
        self.assertFalse(tie["acceptedTarget"])
        selected = gallery._compare(bank, query, "p", "whole", .8, full_windows=True)
        assert selected
        self.assertEqual(selected["absent"]["8"], 0.)
        bank.pop("6")
        self.assertIsNone(gallery._compare(bank, query, "p", "whole", .8, full_windows=True))

    def test_reversals_use_the_same_people_and_never_substitute_a_short_recording(self):
        a, b = recording(1., 0.), recording(0., 1.)
        group = {str(i): (a, b) for i in range(8)}
        group["x"] = (a, recording(1., 0., False))
        out = gallery._cohort(group, {"whole": .4, "middle4s": .4})
        first, reverse = out["original"], out["reverse"]
        self.assertEqual(first["paired"]["eligible"], 9)
        self.assertEqual(first["all"]["expectedAbsent"]["8"], .1111111)
        self.assertEqual(reverse["paired"]["expectedAbsent"]["8"], .8888889)
        self.assertEqual(first["all"]["accepted"], reverse["all"]["accepted"])
        self.assertEqual(first["matched"]["eligible"], 8)
        self.assertEqual(first["center"]["eligible"], 8)
        self.assertEqual(reverse["matched"]["eligible"], 0)
        self.assertIsNone(reverse["restricted"]["expectedAbsent"]["1"])

    def test_undefined_cutoffs_stop_the_comparison(self):
        summary = {"rivals": 8, "views": {"whole": {"cutExclusive": .4}, "middle4s": {"cutExclusive": None}}}
        with self.assertRaises(MultimodalError):
            gallery.evidence({}, {"summary": summary})
