"""Additional digital interventions in memory, no model or stage receipts needed."""
import unittest

import numpy as np

from qc import waveform_events as study
from qc.review_contract import MultimodalError


class WaveformEventsTests(unittest.TestCase):
    def test_second_gap_survives_a_longer_one_and_an_edge_fade_is_distinct(self):
        for rate in (16000, 24000):
            x = np.ones(rate * 2) * .2
            x[:rate // 5] = 0
            x[-rate // 5:] = 0
            x[rate // 2:rate] = 0
            width = 8 * rate // 100
            start = 3 * rate // 2
            x[start:start + width] = 0
            cuts = study._cuts(x, rate)
            self.assertEqual(cuts, [(rate // 2, rate), (start, start + width)])
            self.assertTrue(study._at(cuts, start, width))
            self.assertFalse(study._at(cuts, start + width, width))
            tapered = study._fade(x, rate, start, width)
            self.assertEqual(study._cuts(tapered, rate), [(rate // 2, rate)])

    def test_separate_excursions_are_not_merged_with_distant_or_sustained_events(self):
        rate = 24000
        x = np.ones(rate) * .1
        x[400] = 1.
        x[900] = -.8
        self.assertEqual(study._impulses(x, rate), [400, 900])
        self.assertEqual(study._impulses(np.zeros(rate), rate), [])
        self.assertEqual(study._impulses(np.full(rate, .2), rate), [])

    def test_interventions_do_not_modify_input_or_drop_an_unusable_file(self):
        rate = 16000
        x = np.sin(2 * np.pi * 203 * np.arange(rate) / rate) * .34
        original = x.copy()
        report = study._probe(x, rate)
        self.assertTrue(report["hard"])
        self.assertTrue(report["spike"])
        self.assertFalse(report["plateau"])
        self.assertFalse(report["nearFull"])
        self.assertTrue(np.array_equal(x, original))
        results = study._report([report, study._probe(np.zeros(100), rate)])
        self.assertEqual((results["attempts"], results["assessed"], results["unavailable"]), (2, 1, 1))
        with self.assertRaises(MultimodalError):
            study._probe(x, 8000)
        with self.assertRaises(MultimodalError):
            study._probe(x + np.nan, rate)
