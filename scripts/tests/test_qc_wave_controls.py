"""In-memory local signal controls with known event intervals."""
import unittest

import numpy as np

from qc import wave_controls as study
from qc.review_contract import MultimodalError


class WaveControlTests(unittest.TestCase):
    def test_equal_duration_gaps_use_overlap_instead_of_length_only(self):
        self.assertTrue(study._overlap({"start": .9, "end": 1.9}, 1, 1))
        self.assertFalse(study._overlap({"start": 2, "end": 3}, 1, 1))
        self.assertFalse(study._overlap({"start": 0, "end": 4}, 1, 1))
        self.assertFalse(study._overlap({"start": None, "end": None}, 1, 1))

    def test_flat_peak_follows_level_but_not_a_silent_section(self):
        plateau = np.array([.1, .9, .9, .9, .5, 0., 0., 0., 0.])
        for gain in (.01, -.5, 1.):
            self.assertEqual(study._plateau(plateau * gain), 3)
        self.assertEqual(study._plateau(np.zeros(100)), 0)
        self.assertEqual(study._plateau(np.linspace(-1., 1., 100)), 0)

    def test_controls_make_the_requested_edits_without_modifying_the_source(self):
        rate = 16000
        t = np.arange(rate * 2) / rate
        pcm = .9 * np.sin(2 * np.pi * 149 * t)
        saved = pcm.copy()
        base = study._measure(pcm, rate, {})
        score = study._study(pcm, rate, {}, base)
        np.testing.assert_array_equal(pcm, saved)
        self.assertTrue(score["dropLocated"])
        self.assertTrue(score["paddingStable"])
        self.assertTrue(score["peak"]["normalized"]["anyNearFull"])
        self.assertFalse(score["peak"]["limited"]["anyNearFull"])
        self.assertGreater(score["peak"]["limited"]["longestPlateau"], 2)
        with self.assertRaises(MultimodalError):
            study._study(np.zeros(rate), rate, {}, base)
        with self.assertRaises(MultimodalError):
            study._study(pcm[:10], rate, {}, base)
