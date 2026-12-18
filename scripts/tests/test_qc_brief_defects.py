"""In-memory regression checks for brief waveform defects."""
import unittest

import numpy as np

from qc import brief_defects as study, detectors


def backgrounds():
    t = np.arange(24000) / 24000
    noise = np.diff(np.random.default_rng(74).normal(size=len(t) + 2), n=2) * .024
    return (np.sin(2 * np.pi * 231 * t) * .12, noise, np.where(t < .5, noise, 0.),
            noise * np.exp(-((t - .5) / .004) ** 2))


class BurstTests(unittest.TestCase):
    def test_sharp_background_and_bursts_between_blocks(self):
        for x in backgrounds():
            self.assertEqual(study.bursts(x, 24000), [])
            for width in (12, 48, 120):
                y = x.copy()
                start = 11997
                y[start:start + width] = np.random.default_rng(219).choice([.25, -.25], size=width)
                saved = y.copy()
                found = study.bursts(y, 24000)
                self.assertTrue(any(a < start + width and start < b for a, b in found), (width, found))
                np.testing.assert_array_equal(y, saved)

    def test_distant_events_stay_separate_and_impulses_are_not_bursts(self):
        x = backgrounds()[0]
        x[12000] = -.8
        x[14000:14002] = [.8, -.8]
        self.assertEqual(study.bursts(x, 24000), [])
        for center in (4801, 19003):
            x[center:center + 55] = np.random.default_rng(center).normal(0, .12, 55)
        self.assertEqual(len(study.bursts(x, 24000)), 2)

    def test_only_normalized_mono_with_context(self):
        for bad in (np.zeros(300), np.zeros((480, 2)), np.full(481, np.nan), np.ones(500, int), np.full(481, 2.)):
            with self.assertRaises(ValueError):
                study.bursts(bad, 24000)
        with self.assertRaises(ValueError):
            study.bursts(np.zeros(2000), 16000)
        self.assertNotIn("qc/brief_defects.py", detectors.SCORING_SOURCES)


class DropoutTests(unittest.TestCase):
    def test_enclosed_digital_and_low_floor_gaps(self):
        for x in backgrounds()[:2]:
            y = x.copy()
            y[3001:3049] = 0
            y[14300:14420] = np.random.default_rng(1).uniform(-.0004, .0004, 120)
            before = y.copy()
            gaps = study.micro_dropouts(y, 24000)
            self.assertEqual(len(gaps), 2)
            for (a, b), (start, end) in zip(gaps, [(3001, 3049), (14300, 14420)], strict=True):
                self.assertTrue(a <= start < end <= b and b - a <= end - start + 2)
            np.testing.assert_array_equal(before, y)

    def test_fades_padding_long_pauses_and_quiet_closures_abstain(self):
        for x in backgrounds():
            self.assertEqual(study.micro_dropouts(x, 24000), [])
        x = np.full(24000, .08)
        x[:120] = x[-120:] = 0
        x[500:2500] = 0
        x[4999:5006] = 0
        x[6990:7140] = .001
        x[7014:7110] = 0
        x[10000:10120] = 0
        envelope = np.linspace(0, 1, 140) ** 2
        x[9860:10000] *= envelope[::-1]
        x[10120:10260] *= envelope
        self.assertEqual(study.micro_dropouts(x, 24000), [])


class ComparisonTests(unittest.TestCase):
    def test_intervals_distinguish_near_from_half_overlap(self):
        from qc import brief_controls as controls
        self.assertTrue(controls._near([(1120, 1121)], 980, 1001))
        self.assertFalse(controls._near([(1121, 1122)], 980, 1001))
        self.assertFalse(controls._localized([(999, 1000)], 980, 1000))
        self.assertTrue(controls._localized([(985, 995)], 980, 1000))
        self.assertFalse(controls._localized([(985, 994)], 980, 1000))

    def test_edits_are_repeatable_and_do_not_escape_the_region(self):
        from qc import brief_controls as controls
        x = np.ones(1000) * .123
        for label, width in controls._EXTRA.items():
            y, a, b = controls._variant(x, 700, label, 31)
            np.testing.assert_array_equal(controls._variant(x, 700, label, 31)[0], y)
            self.assertEqual(b - a, width)
            self.assertTrue(np.all(x[:a] == y[:a]) and np.all(x[b:] == y[b:]))
            if label.startswith("soft"):
                self.assertAlmostEqual(float(np.mean(y[a:b] ** 2)), .01)
            else:
                self.assertLessEqual(np.max(np.abs(y[a:b])), .0004)

    def test_overlap_gets_no_credit_and_an_edge_click_is_not_a_localized_gap(self):
        from unittest.mock import patch
        from qc import brief_controls as controls
        x = np.ones(24000) * .1
        observed = {name: [] for name in controls._CHECKS}
        observed["prediction"] = [(480, 481)]
        with patch.object(controls, "_events", return_value=observed):
            first = controls._trial(x, 500, "gap48", 1, observed, {})
            edge = controls._trial(x, 500, "gap48", 1, {}, {})
            observed["dropout"] = [(476, 524)]
            both = controls._trial(x, 500, "gap48", 1, {}, {})
        result = controls._counts([first, edge, both])
        self.assertEqual(result, {"attempts": 3, "paired": 2, "unchanged": 0, "overlap": 1,
                                  "previous": 2, "combined": 2, "target": 1, "localized": 1})
