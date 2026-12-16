"""Same speakers, different comparison statistics. Previously viewed controls never qualify a release."""
from __future__ import annotations

import unittest
from unittest.mock import Mock

import numpy as np

from qc import calibrate, speaker_normalization as study
from qc.review_contract import MultimodalError


class NormalizationTests(unittest.TestCase):
    def test_cohort_excludes_the_target_and_all_rivals_before_scoring(self):
        people = {str(i) for i in range(21)}
        assigned = [str(i) for i in range(9)]
        group = study.cohort_ids(people, assigned, "italian")
        self.assertEqual(set(group), people - set(assigned))
        self.assertEqual(group, study.cohort_ids(people, assigned[::-1], "italian"))
        self.assertFalse(study.cohort_ids(people - {group[0]}, assigned, "italian"))
        with self.assertRaises(MultimodalError):
            study.cohort_ids(people, assigned + [assigned[0]], "english")

    def test_both_directions_use_the_same_background_and_population_standard_deviation(self):
        t = np.array([1., 0.])
        q = np.array([.6, .8])
        angles = np.linspace(.1, 1.4, 12)
        dev = [np.array([np.cos(z), np.sin(z)]) for z in angles]
        result = study.scores(t, [q], dev)
        assert result is not None
        self.assertEqual(result, study.scores(q, [t], dev))
        self.assertEqual(result["raw"], [.6])
        values = np.asarray([[float(i @ p) for p in dev] for i in (t, q)])
        offsets = .6 - values.mean(axis=1)
        self.assertAlmostEqual(result["centered"][0], float(offsets.mean()), places=6)
        self.assertAlmostEqual(result["symmetric"][0], float((offsets / values.std(axis=1)).mean()), places=6)
        for cohort in (dev[:-1], [t] * 12, [np.full(2, np.nan)] * 12):
            self.assertIsNone(study.scores(t, [q], cohort))

    def test_false_accepts_absent_and_present_are_distinct_and_ties_are_visible(self):
        a = study._decision([.9, .51, .2], .5)
        self.assertTrue(a["acceptedAbsent"] and a["acceptedCorrect"])
        self.assertFalse(a["wrongPresent"])
        b = study._decision([.5, .5, .4], .5)
        self.assertTrue(b["tied"] and b["missedTarget"])
        self.assertFalse(b["acceptedAbsent"] or b["acceptedCorrect"])
        self.assertTrue(study._decision([.8, 1., .1], .5)["wrongPresent"])
        self.assertFalse(study._decision([.8, 1., 1.], .5)["wrongPresent"])

    def test_held_values_cannot_move_a_cut_and_changes_are_paired(self):
        dev = [{"scores": {k: [1., v / 100] for k in study.METHODS}, "split": calibrate.CALIBRATION}
               for v in range(100)]
        tied = {"split": calibrate.CHECK, "scores": {"raw": [.8, .99], "centered": [1., .6],
                                                    "symmetric": [.94, .94]}}
        cuts = study._cuts(dev + [tied] * 100)
        self.assertEqual(cuts, study._cuts(dev))
        self.assertEqual(cuts["raw"], {"0": .99, "1": .98, "5": .94})
        report = study._report([tied, {"scores": None}], cuts)
        self.assertEqual([report["pairs"], report["assessed"]], [2, 1])
        self.assertEqual(report["methods"]["centered"]["5"]["acceptedAbsentLost"], 1)
        self.assertEqual(report["methods"]["centered"]["5"]["acceptedCorrectNew"], 1)
        self.assertEqual(report["methods"]["symmetric"]["5"]["tied"], 1)

    def test_only_from_completed_public_speaker_comparison(self):
        for fill, gallery, parent in ((True, None, "old"), (False, "old", "old"), (False, None, "new")):
            with self.assertRaises(MultimodalError):
                study.sc.analyze(Mock(), "run", "new", create=True, fill=fill,
                                 normalize_from=parent, gallery_from=gallery)
