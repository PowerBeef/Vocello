"""Narrow acoustic comparisons must not be mistaken for judgments of speech or people."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import acted_controls as acted, cue_controls as cues  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class CueControlsTests(unittest.TestCase):
    def test_pairwise_direction_changes_with_order_and_leaves_speakers_and_texts_out(self):
        rows = [{"speaker": i, "script": i, "measurements": {"a": [2, 4, 2, -24], "b": [2, 4, 2, -26]}}
                for i in range(9)]
        held = rows[0]
        comparison = acted._compare(held, rows, "a", "b")
        self.assertEqual(comparison, {"withLevel": "correct", "withoutLevel": "tie", "eligibleTraining": 8,
                                      "sensitiveToGain": True})
        reordered = dict(held, measurements={"a": held["measurements"]["b"], "b": held["measurements"]["a"]})
        self.assertEqual(acted._compare(reordered, rows, "a", "b")["withLevel"], "reversed")
        for key in ("speaker", "script"):
            self.assertEqual(acted._compare(dict(held, **{key: 1}), rows, "a", "b")["withLevel"], acted.MISSING)

    def test_spectral_cue_is_unavailable_on_silence_and_low_frequency_vibration(self):
        rate = 24_000
        t = np.arange(rate) / rate
        for f in (0, 250):
            self.assertIsNone(cues._center(np.sin(2 * np.pi * f * t), rate, .4))
        for f in (3500, 6300):
            score = cues._center(.1 * np.sin(2 * np.pi * f * t), rate, .4)
            if score is None:
                self.fail("missing sibilant center")
            self.assertAlmostEqual(score, f, delta=5)

    def test_same_speaker_cannot_supply_eight_calibration_votes(self):
        a = {"class": 1, "hz": 3600, "fricative": True}
        b = {"class": 0, "hz": 6100, "fricative": False}
        dev = [{"speaker": i, "half": "development", "sibilants": [a, b] * 5} for i in range(8)]
        probe = {"speaker": 9, "half": "test", "sibilants": [a, b, dict(a, hz=None)]}
        self.assertEqual(cues._spectral_summary(dev[:-1] + [probe], False)["assessed"], 0)
        result = cues._spectral_summary(dev + [probe], False)
        self.assertEqual((result["eligible"], result["assessed"], result["correct"]), (3, 2, 2))
        self.assertEqual(cues._spectral_summary(dev + [probe], True)["assessed"], 0)

    def test_held_centers_never_influence_fit_and_missing_tones_stay_in_denominator(self):
        dev = [{"speaker": j, "half": "development", "initial": {"tone": str(i), "values": [i] * 3}}
               for j in range(8) for i in range(1, 5)]
        probes = [{"speaker": 8, "half": "test", "exposure": "other",
                   "initial": {"tone": str(i), "values": [i] * 3 if i < 4 else None}} for i in range(1, 6)]
        result = cues._distribution(dev + probes, "initial")["test"]["other"]
        for row in result.values():
            self.assertEqual((row["eligible"], row["assessed"], row["correct"]), (4, 3, 3))
            self.assertIsNone(row["recallMean"])
        with self.assertRaises(MultimodalError):
            cues._distribution(dev + [dict(probes[0], speaker=0)], "initial")
