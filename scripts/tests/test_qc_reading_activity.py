"""Synthetic controls for the offline Korean sentence activity comparison."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc.reading_activity import activity, compare  # noqa: E402


def measure(pos, widths, units, mask, **kwargs):
    return compare(np.asarray(pos), widths, units, np.asarray(mask),
                   **{"trailing": True, "finished": True, **kwargs})


class ReadingActivityTests(unittest.TestCase):
    def test_complete_groups_loudest_cell_peak_and_floor(self):
        x = np.zeros((4, 1920))
        x[0, -1] = -.002
        x[1, :240] = .002
        x[2, -240:] = -.0011
        x[3, 1200:1440] = -.01
        for floor, expected in ((None, [1, 1, 1, 1]), (-50, [0, 0, 0, 1]), (-55, [0, 1, 0, 1]), (-60, [0, 1, 1, 1])):
            mask = activity(x.ravel(), 24_000, rms_dbfs=floor)
            self.assertEqual(mask.dtype.kind, "b")
            self.assertEqual(mask.tolist(), expected)

    def test_reject_misaligned_or_unscaled_audio(self):
        for samples in (np.zeros(0), np.zeros(1921), np.zeros((1, 1920)), np.zeros(1920, np.int16),
                        np.full(1920, np.inf), np.full(1920, -1.01), np.full(1920, np.nan)):
            with self.assertRaises(ValueError):
                activity(samples, 24_000)
        with self.assertRaises(ValueError):
            activity(np.zeros(1920), 16_000)
        with self.assertRaises(ValueError):
            activity(np.zeros(1920), 24_000, rms_dbfs=-49)

    def test_quiet_middle_visit_and_short_turn_have_different_support(self):
        # Equal active time per normalized unit among the spoken sentences, unequal BPE widths.
        pos = np.repeat([0, 2, 3, 7, 8], [16, 16, 4, 24, 20])
        out = measure(pos, [2, 1, 4, 1, 2], [8, 8, 2, 12, 10], pos != 2)
        self.assertEqual(out["groups"], [16, 16, 4, 24, 20])
        self.assertEqual(out["activeGroups"], [16, 0, 4, 24, 20])
        t = out["terminal"]
        self.assertEqual(t["referenceSentences"], [0, 1, 3, 4])
        self.assertEqual(t["unvisitedSentences"], [])
        self.assertEqual(t["activePerUnitRatio"], [1, 0, 1, 1, 1])
        self.assertEqual(t["groupsPerUnitRatio"], [1] * 5)
        self.assertTrue(json.loads(json.dumps(out, allow_nan=False))["neverGates"])

    def test_leave_self_and_unvisited_out_of_median(self):
        pos = np.repeat([0, 1, 2, 3], [8, 16, 24, 32])
        t = measure(pos, [1] * 5, [8] * 5, pos >= 0)["terminal"]
        self.assertEqual(t["referenceSentences"], [0, 1, 2, 3])
        self.assertEqual(t["unvisitedSentences"], [4])
        self.assertTrue(t["unreached90"])
        self.assertEqual(t["groupsPerUnitRatio"], [1 / 3, 2 / 3, 1.5, 2.0, 0.0])

    def test_pause_increases_elapsed_groups_without_adding_activity(self):
        pos = np.repeat(np.arange(4), [8, 33, 8, 8])
        active = np.ones(pos.size, bool)
        active[12:37] = False
        t = measure(pos, [1] * 4, [8] * 4, active)["terminal"]
        self.assertEqual(t["activePerUnitRatio"], [1] * 4)
        self.assertEqual(t["groupsPerUnitRatio"], [1, 33 / 8, 1, 1])

    def test_missing_support_is_neither_success_nor_a_zero_ratio(self):
        for pos in ([np.nan] * 24, [1.] * 23 + [np.nan], [0.]*10 + [np.nan]*3 + [2.]*30):
            self.assertIsNone(measure(pos, [1]*3, [8]*3, np.ones(len(pos), bool))["terminal"])
        pos = np.repeat(np.arange(4), 8)
        self.assertIsNone(measure(pos, [1]*4, [8]*4, pos >= 0, finished=False)["terminal"])
        t = measure(pos, [1]*4, [8]*4, pos < 0)["terminal"]
        self.assertEqual(t["activePerUnitRatio"], [None]*4)
        self.assertEqual(t["groupsPerUnitRatio"], [1]*4)
        t = measure(pos, [1]*4, [8, 8, 8, 2], pos >= 0)["terminal"]
        self.assertEqual(t["activePerUnitRatio"], [None, None, None, 4])

    def test_offset_never_wraps_or_fills_missing_positions(self):
        pos = [np.nan, 0, 0.5, 1, 1.5, 2, 2]
        mask = [True, False, True, False, False, False, True]
        for offset, totals, active in [(0, [2, 2, 2], [1, 0, 1]), (2, [2, 2, 0], [0, 1, 0]),
                                       (-2, [1, 2, 2], [1, 1, 0])]:
            out = measure(pos, [1]*3, [1]*3, mask, offset=offset)
            self.assertEqual(out["groups"], totals)
            self.assertEqual(out["activeGroups"], active)

    def test_reject_invalid_units_masks_offsets_or_extra_eos_frame(self):
        pos = np.arange(3)
        for units, mask, offset in [([1]*2, pos >= 0, 0), ([1, 0, 1], pos >= 0, 0),
                                    ([1, True, 1], pos >= 0, 0), ([1]*3, pos, 0),
                                    ([1]*3, [False]*4, 0), ([1]*3, pos >= 0, -3), ([1]*3, pos >= 0, True)]:
            with self.assertRaises(ValueError):
                measure(pos, [1]*3, units, mask, offset=offset)
        with self.assertRaises(ValueError):
            measure([0, 1, 3], [1]*3, [1]*3, pos >= 0)

    def test_offset_counts_match_an_independent_frame_loop(self):
        # A fractional median can straddle a sentence boundary. Missing votes never
        # inherit a neighbor, and changing the lag cannot replace the terminal test.
        pos = np.array([np.nan] * 6 + [0., .5, 1., 1.5, 2., 2.5, 3., 3.5, 4., 4.5, 5.] * 3)
        widths = [1, 2, 1, 2]
        mask = np.arange(len(pos)) % 4 == 2
        for lag in range(-2, 3):
            out = measure(pos, widths, [9, 15, 2, 10], mask, offset=lag)
            totals, observed = [0] * 4, [0] * 4
            for j, token in enumerate(pos):
                if not np.isfinite(token) or not 0 <= j + lag < len(pos):
                    continue
                sentence = next(i for i, end in enumerate([1, 3, 4, 6]) if token < end)
                totals[sentence] += 1
                observed[sentence] += int(mask[j + lag])
            self.assertEqual(out["groups"], totals)
            self.assertEqual(out["activeGroups"], observed)
            self.assertEqual(out["terminal"]["unvisitedSentences"], [0, 2])
        self.assertIsNone(measure(pos, widths, [9, 15, 2, 10], mask, trailing=False)["terminal"])

    def test_unsupported_closing_vote_withholds_all_pace_comparisons(self):
        pos = np.repeat([0., 1., 2., 3.], 16)
        pos[-1] = np.nan
        out = measure(pos, [1]*4, [8]*4, np.isfinite(pos))
        self.assertEqual(out["activeGroups"], [16, 16, 16, 15])
        self.assertIsNone(out["terminal"])
