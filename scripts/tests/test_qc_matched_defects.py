"""Regression cases for paired short-event measurements."""
import unittest
from unittest.mock import patch

import numpy as np

from qc import detectors, matched_controls as controls, matched_defects as study

RATE = 24000


class DetectorTests(unittest.TestCase):
    def test_sibilant_click_sidelobes_and_local_burst(self):
        sharp = np.diff(np.random.default_rng(59).normal(size=12002), n=2) * .025
        for x in (sharp, .1 * np.sin(.06 * np.arange(12000)), np.zeros(12000)):
            for pattern in ([], [.75], [-.85, .8]):
                y = x.copy()
                y[6500:6500 + len(pattern)] = pattern
                self.assertEqual(study.short_noise(y, RATE), [])
            y[6500:6515] = np.random.default_rng(13).normal(0, .15, 15)
            saved = y.copy()
            self.assertTrue(controls.study._localized(study.short_noise(y, RATE), 6500, 6515))
            np.testing.assert_array_equal(saved, y)

    def test_quiet_digital_and_low_level_gaps(self):
        x = np.random.default_rng(82).choice([-.00035, .00035], size=2400)
        x[190:214] = x[2000:2009] = 0
        x[600:636] = np.random.default_rng(81).uniform(-.00009, .00009, 36)
        x[1250:1286] = .00008
        saved = x.copy()
        self.assertEqual(study.quiet_gaps(x, RATE), [(190, 214), (600, 636)])
        np.testing.assert_array_equal(saved, x)

    def test_edges_long_closure_fade_and_missing_contrast(self):
        x = np.full(3000, .0003)
        x[:65] = x[-65:] = x[500:645] = x[1200:1248] = x[2300:2350] = 0
        x[1100:1200] *= np.linspace(1, 0, 100) ** 2
        x[1248:1348] *= np.linspace(0, 1, 100) ** 2
        x[2350:2600] = .00004
        self.assertEqual(study.quiet_gaps(x, RATE), [])

    def test_outside_scoring_and_normalized_native_pcm_only(self):
        for check in (study.short_noise, study.quiet_gaps):
            for x, rate in ((np.zeros(480), 16000), (np.ones(480) * np.nan, RATE), (np.zeros((480, 2)), RATE)):
                with self.assertRaises(ValueError):
                    check(x, rate)
        for name in ("matched_controls", "matched_defects"):
            self.assertNotIn(f"qc/{name}.py", detectors.SCORING_SOURCES)


class MatchedTests(unittest.TestCase):
    def test_all_edits_repeatable_bounded_and_quantized(self):
        x = np.full(2400, .007)
        for edits in controls._EDITS.values():
            for edit, (width, _) in edits.items():
                y, a, b = controls._variant(x, 777, edit, 2000)
                self.assertEqual(b - a, width)
                np.testing.assert_array_equal(y, controls._variant(x, 777, edit, 2000)[0])
                np.testing.assert_array_equal(y[a:b] * 32768, np.rint(y[a:b] * 32768))
                self.assertTrue(np.all(y[:a] == x[:a]) and np.all(y[b:] == x[b:]))
                self.assertTrue(np.all(x == .007))

    def test_ambiguous_trials_get_no_credit_and_old_hits_count_once(self):
        x = np.full(1200, .0005)
        hits = {"original": [(588, 612)], "priority": [(588, 612)], "extra": []}
        with patch.object(controls, "_events", return_value=hits):
            trials = [controls._trial(x, 600, "gap", "zero24", 3, {}),
                      controls._trial(x, 600, "gap", "zero24", 3, {"extra": [(650, 690)]}),
                      controls._trial(x * 0, 600, "gap", "zero24", 3, {}),
                      controls._trial(x * .01, 600, "gap", "floor36", 3, {})]
        self.assertTrue(trials[0]["quiet"])
        self.assertEqual(controls._counts(trials), {"attempts": 4, "paired": 1, "previous": 1, "priority": 1,
                                                    "extra": 0, "combined": 1, "promoted": 0,
                                                    "overlap": 1, "unchanged": 1, "noAttenuation": 1})
