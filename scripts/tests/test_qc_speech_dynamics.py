"""Synthetic tests for fixed-draw speech trajectories."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import speech_dynamics as analysis  # noqa: E402


class DynamicsTests(unittest.TestCase):
    def test_full_sliding_windows_ignore_eos_and_partial_tail(self):
        codes = [[n] + [i] * 15 for i, n in enumerate((3, 4, 4, 4, 5, 6, 6))]
        trace = {"codes": codes, "entropy": [1] * 7 + [10], "eos": [0.1] * 7 + [1],
                 "teacherForced": [{"rank": 8}] * 7 + [{"rank": 1}]}
        pcm = np.full(analysis.SAMPLES * 7, 0.1)
        result = analysis._window(trace, pcm, 3, True)
        assert result is not None
        self.assertEqual((result["from"], result["to"], result["minLeading"]), (1, 4, 1))
        self.assertEqual((result["dominantFrames"], result["distinctFrames"]), (3, 3))
        self.assertEqual(result["residualDistinct"], [3] * 15)
        self.assertEqual(result["decoderDBFS"], -20)
        all_frames = analysis._window(trace, pcm, 7, False)
        assert all_frames is not None
        self.assertEqual((all_frames["peakEOS"], all_frames["rawMeanEntropy"]), (0.1, 1))
        self.assertIsNone(all_frames["bestEOSRank"])
        self.assertIsNone(analysis._window(trace, pcm, 8, False))
        with self.assertRaises(ValueError):
            analysis._window(trace, pcm[:-1], 7, True)

    def test_shared_prefix_and_residual_split_do_not_equal_a_leading_split(self):
        a = [[1] * 16, [2] * 16]
        b = [[1, 5] + [1] * 14, [3] * 16]
        row = analysis._divergence(a, b)
        self.assertEqual((row["anyFrame"], row["group"], row["leadingFrame"]), (0, 1, 1))
        self.assertFalse(analysis._divergence(a, a[:1])["sameLength"])
        self.assertIsNone(analysis._divergence(a, a[:1])["anyFrame"])
        item = {"codes": a, "tokenDigest": "x", "prefillDigest": "y", "trailingDigest": "z", "stepZeroLogits": [1]}
        cohort = {i: dict(item) for i in range(10)}
        self.assertEqual(len(analysis._compare_whole(cohort)["pairs"]), 45)
        cohort[1]["prefillDigest"] = "changed"
        with self.assertRaises(ValueError):
            analysis._compare_whole(cohort)

    def test_unassigned_time_keeps_edges_and_does_not_count_deletion_placeholders(self):
        seq = [{"op": "eq", "start": 0.1, "end": 0.4}, {"op": "del", "start": 0.4, "end": 0.7},
               {"op": "ins", "start": 0.7, "end": 0.8}, {"op": "sub", "start": 0.8, "end": 1.0}]
        row = analysis._elapsed(seq, 1.5)
        self.assertEqual((row["insertedSeconds"], row["alignedSeconds"], row["unassignedSeconds"]), (0.1, 0.5, 0.9))
        self.assertEqual((row["detected"], row["insertions"], row["longestUnassignedSeconds"]), (3, 1, 0.5))
        with self.assertRaises(ValueError):
            analysis._elapsed(seq, 0.9)
        with self.assertRaises(ValueError):
            analysis._elapsed(seq[::-1], 1.5)

    def test_pair_deltas_are_taken_before_medians(self):
        def timing(x):
            return {"phones": {"seconds": x, "alignedSeconds": x, "insertedSeconds": 0, "unassignedSeconds": 0,
                               "longestUnassignedSeconds": 0, "detected": 2, "insertions": 0},
                    "phonesB": {"seconds": x, "alignedSeconds": x, "insertedSeconds": 0, "unassignedSeconds": 0,
                                "longestUnassignedSeconds": 0, "detected": 2, "insertions": 0},
                    "duration": x, "neitherTrackSeconds": 0, "quietSeconds": {str(k): 0 for k in (-60, -55, -50, -45)}}
        result = analysis._contrast([{"timing": {"candidate": timing(a), "stable": timing(b)}}
                                     for a, b in [(8, 1), (3, 6), (1, 2)]])
        self.assertEqual(result["phones"]["seconds"], -1)
