"""Distinguish script repetition, signal repetition and unusable input."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import recurrence as rec, repeat_controls as controls  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class RepeatControlsTests(unittest.TestCase):
    def test_script_aware_nonoverlapping_evidence_needs_both(self):
        units = list("abcdef")
        self.assertIsNone(rec.repeated(units, [units], 3))
        self.assertIsNone(rec.repeated(units, [units, []], 3))
        self.assertEqual(rec.repeated(units, [units, units * 2], 3), {"width": 0, "extra": 0})
        self.assertEqual(rec.repeated(units, [units * 2] * 2, 3), {"width": 6, "extra": 1})
        self.assertEqual(rec.repeated(units * 2, [units * 2] * 2, 3), {"width": 0, "extra": 0})
        self.assertEqual(rec.repeated(units, [list("aaaaa")] * 2, 3), {"width": 0, "extra": 0})
        self.assertEqual(rec.repeated(units, [list("abcdef" * 2), list("uvwxy" * 2)], 3), {"width": 0, "extra": 0})

    def test_patch_requires_modulation_disjoint_support_and_valid_speech(self):
        for rate in (16_000, 24_000):
            t = np.arange(4 * rate) / rate
            self.assertIsNone(rec.acoustic(t * 0., rate))
            self.assertIsNone(rec.acoustic(np.sin(2 * np.pi * 200 * t), rate))
            self.assertIsNone(rec.acoustic(t[:2 * rate], rate))
            with self.assertRaises(MultimodalError):
                rec.acoustic(t + np.nan, rate)
            first = np.sin(2 * np.pi * (115 + 90 * t + 8 * np.sin(4 * t)) * t)
            copy = np.concatenate([first, first * .32])
            result = rec.acoustic(copy, rate, cut=4.)
            assert result
            self.assertGreater(result["score"], .98)
            self.assertLessEqual(result["spans"][0][1], 4.)
            self.assertGreaterEqual(result["spans"][1][0], 4.)
            self.assertIsNone(rec.acoustic(copy, rate, cut=.5))

    def test_cut_is_strict_and_a_missing_acoustic_measurement_is_not_a_success(self):
        rows = [{"acoustic": {"score": i / 100}} for i in range(100)]
        self.assertIsNone(controls._cut(rows[:99]))
        level = controls._cut(rows)
        self.assertEqual(level, .98)
        stats = controls._counts(rows + [{"excluded": "test"}], level)
        self.assertEqual(stats["acoustic"], {"above": 1, "belowOrEqual": 99, "unavailable": 1})
        self.assertEqual(stats["lexical"], {"unavailable": 101})
        self.assertEqual(stats["omitted"], {"test": 1})
