"""Compare the closed-form speaker study with explicit enumeration on small examples."""
from itertools import combinations
import unittest

from qc import calibrate, rival_sets as sets, verifier_public as public
from qc.review_contract import MultimodalError


class RivalSetTests(unittest.TestCase):
    def test_probabilities_match_every_unique_winner_including_disagreement_and_ties(self):
        a = [.69, .68, .72, .75, .69, .84, .84, .84, .24, .27]
        b = [.6, .64, .71, .75, .8, .68, .84, .82, .2, .1]
        half = [(x + y) / 2 for x, y in zip(a, b, strict=True)]
        data = {"primary": a, "secondary": b, "average": half}
        cuts = {"primary": .68, "secondary": .64, "average": .7}
        for count in sets.SIZES:
            subsets = list(combinations(range(1, len(a)), count))
            comparisons = [{"scores": {k: [v[i] for i in (0, *positions)] for k, v in data.items()}}
                           for positions in subsets]
            actual = public._compare(comparisons, cuts)["methods"]
            for key in sets.METHODS:
                expected = sets.measure(sets.counts(data, key), key, cuts, count)
                for short, field in (("right", "acceptedCorrect"), ("wrong", "wrongPresent"),
                                     ("out", "rejectedPresent"), ("absent", "acceptedAbsent")):
                    self.assertAlmostEqual(expected[short], actual[key][field]/len(subsets))

    def test_threshold_respects_unequal_gallery_sizes_and_equal_scores(self):
        def row(v):
            return {"split": calibrate.CALIBRATION, "counts": {"primary": sets.counts({"primary": v}, "primary")}}

        dev = [row([1., .8, .5]), row([1., .9, .8, .6, .55])]
        # The first rival from the second gallery is 1/8 of the query-weighted mass.
        self.assertEqual(sets.calibrate_cut(dev, "primary", .125, 1), .8)
        self.assertEqual(sets.calibrate_cut(dev, "primary", .124, 1), .9)
        self.assertEqual(sets.calibrate_cut(dev, "primary", .5, 1), .6)
        with self.assertRaises(MultimodalError):
            sets.calibrate_cut([dict(dev[0], split=calibrate.CHECK)], "primary", .5, 1)

    def test_single_and_agreement_boundaries_do_not_mix(self):
        cuts, adjusted = (dict.fromkeys(public.METHODS, value) for value in (.5, .8))
        scores = dict.fromkeys(public.METHODS, [.9, .6, .7])
        rows = [{"counts": {k: sets.counts(scores, k) for k in sets.METHODS}}]
        estimate = sets._summarize(rows, adjusted, 1, fixed=cuts)["methods"]
        self.assertEqual(estimate["agree"]["absent"], 1.)
        self.assertEqual(estimate["average"]["absent"], 0.)
        self.assertEqual(estimate["agree"]["right"], 1.)
        with self.assertRaises(MultimodalError):
            sets.counts({"primary": [1., float("nan")]}, "primary")
        with self.assertRaises(MultimodalError):
            sets.measure(sets.counts(scores, "agree"), "agree", cuts, 3)
