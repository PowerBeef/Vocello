"""In-memory local signal controls with known event intervals."""
import unittest

import numpy as np

from lib import audio_qc
from qc import wave_controls as study
from qc.review_contract import MultimodalError


class WaveControlTests(unittest.TestCase):
    def test_a_limited_sweep_and_an_isolated_impulse_are_distinct(self):
        rate = 24000
        t = np.arange(rate) / rate
        tone = .1 * np.sin(2 * np.pi * 180 * t)
        # A smooth 8–10.5 kHz sweep drives the slew limiter repeatedly.
        block = t[:rate // 10]
        sweep = .25 * np.sin(2 * np.pi * (8000 * block + 12500 * block**2)) * np.hanning(len(block))
        raw = np.concatenate((tone, sweep, np.zeros(rate // 4), tone))
        report = audio_qc.fast_qc(raw, signal=False)
        self.assertGreater(report["clickEvents"], 1)
        self.assertEqual(report["clickEventCount"], 1)
        self.assertEqual(report["lowEnergyClickEventCount"], 0)
        self.assertEqual(report["flagLevels"]["clicks"], "warn")
        self.assertEqual(report["writtenOutputVerdict"], "pass")

        _, pcm = audio_qc._limiter_pass(np, raw)
        written = pcm / 32768
        self.assertEqual(study._measure(written, rate, {})[study.CLICK]["value"], 0)
        position = rate + len(sweep) + rate // 8
        written[position] = .25
        spike = study._measure(written, rate, {})[study.CLICK]
        self.assertEqual(spike["value"], 1)
        self.assertAlmostEqual(spike["start"], position / rate, delta=.005)

    def test_gain_splits_a_near_silent_run_without_shortening_the_pause(self):
        rate = 24000
        tone = .1 * np.cos(2 * np.pi * 180 * np.arange(rate) / rate)
        gap = np.zeros(rate)
        # A quiet 10 ms patch crosses the offline sample floor after gain.
        # It remains below the Fast QC floor and well below the speech level.
        gap[rate // 2:rate // 2 + rate // 100] = 14 / 32768
        samples = np.concatenate((tone, gap, tone))
        for gain, longest in ((1., 1.), (1.25, .5)):
            with self.subTest(gain=gain):
                pcm = np.rint(samples * gain * 32768) / 32768
                measured = study._measure(pcm, rate, {})
                self.assertAlmostEqual(measured[study.DROP]["value"], longest, delta=.001)
                self.assertAlmostEqual(measured[study.PAUSE]["value"], 1., delta=.02)
                self.assertTrue(study._overlap(measured[study.PAUSE], 1., 1.))
                self.assertEqual(audio_qc.fast_qc(pcm, signal=False)["longestSilenceMS"], 1000)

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
