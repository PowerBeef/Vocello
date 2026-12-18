"""Pulse and quiet closure diagnostics on generated signals only."""
import unittest

import numpy as np

from qc import brief_defects, detectors, pulse_controls as controls, pulse_review as review


class PulseReviewTests(unittest.TestCase):
    def test_same_period_and_comparable_energy_required_on_both_sides(self):
        x = np.zeros(1200)
        pattern = np.random.default_rng(47).normal(0, .15, 48)
        x[480:528] = x[288:336] = pattern
        self.assertEqual(review._burst_label(x, 480, 528), "broadband")
        x[672:720] = pattern * .1
        self.assertFalse(review._repeats(x, 480, 528))
        x[672:720] = pattern
        self.assertEqual(review._burst_label(x, 480, 528), "recurrent")
        x[480:528] = np.random.default_rng(82).normal(0, .15, 48)
        self.assertEqual(review._burst_label(x, 480, 528), "broadband")

    def test_preserves_all_original_intervals_without_mutating_audio(self):
        x = np.zeros(2400)
        x[201:249] = np.sin(np.arange(48) * .25) * .25
        x[1800:1848] = np.random.default_rng(82).normal(0, .15, 48)
        saved = x.copy()
        events = review.burst_review(x, 24000)
        self.assertEqual([(a, b) for a, b, _ in events], brief_defects.bursts(x, 24000))
        self.assertEqual({label for _, _, label in events}, {"limitedSpectrum", "broadband"})
        np.testing.assert_array_equal(saved, x)
        for fn in (review.dropouts, review.burst_review):
            with self.assertRaises(ValueError):
                fn(x, 16000)
        for file in ("pulse_review", "pulse_controls"):
            self.assertNotIn(f"qc/{file}.py", detectors.SCORING_SOURCES)

    def test_quiet_silence_and_residual_noise_use_different_edges(self):
        x = np.full(1600, .002)
        x[100:124] = 0.
        x[300:330] = .0004
        x[500:700] = .02
        x[580:620] = .0004
        x[800:1000] = .001
        x[880:920] = 0.
        saved = x.copy()
        self.assertEqual(review.dropouts(x, 24000), [(100, 124), (580, 620)])
        self.assertEqual(brief_defects.micro_dropouts(x, 24000), [(580, 620)])
        np.testing.assert_array_equal(saved, x)

    def test_edges_fades_and_long_pauses_abstain(self):
        x = np.full(2400, .04)
        x[:52] = x[-52:] = x[300:309] = x[500:645] = x[1000:1100] = 0
        x[900:1000] *= np.linspace(1, 0, 100) ** 2
        x[1100:1200] *= np.linspace(0, 1, 100) ** 2
        self.assertEqual(review.dropouts(x, 24000), [])


class ControlTests(unittest.TestCase):
    def test_quietest_complete_agreed_window_without_fallback(self):
        x = np.ones(2400) * .003
        x[600:720] = 0
        tracks = {k: {"phones": [{"phone": "t", "start": .015, "end": .035}]} for k in ("phones", "phonesB")}
        self.assertEqual(controls._quiet_stop(x, tracks), 660)
        tracks["phonesB"]["phones"][0]["start"] = .031
        self.assertIsNone(controls._quiet_stop(x, tracks))
        tracks["phonesB"]["phones"] = [{"phone": "ts", "start": .015, "end": .035}]
        self.assertIsNone(controls._quiet_stop(x, tracks))

    def test_gains_losses_and_exclusions_are_separate(self):
        x = np.full(1000, .002)
        trials = [controls._trial(x, 500, "gap", "gap24", 1, []),
                  controls._trial(x, 500, "gap", "gap24", 1, [(550, 562)]),
                  controls._trial(x * 0, 500, "gap", "gap24", 1, []),
                  {"status": "paired", "previous": True, "revised": False}]
        self.assertEqual(controls._counts(trials), {"attempts": 4, "paired": 2, "unchanged": 1, "overlap": 1,
                                                   "previous": 1, "revised": 1, "lost": 1, "gained": 1})
