"""The two speaker-window widths share targets, centers and denominators."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import speaker_intervals as probe  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class SpeakerIntervalTests(unittest.TestCase):
    def setUp(self):
        self.a, self.b = [1., 0.], [0., 1.]
        self.anchors = [{"middle4s": np.array(k)} for k in (self.a, self.b)]
        self.full = {"windows": [{"start": i, "end": i + 4, "embedding": self.b if i == 3 else self.a}
                                 for i in range(7)]}
        self.crops = {i: {"whole": self.b if i in (9, 10) else self.a} for i in probe.CENTERS}

    def estimate(self):
        return probe._estimate(self.full, self.crops, self.anchors)

    def test_offsets_are_real_samples_and_boundaries_are_preserved(self):
        for rate in (16000, 24000):
            pcm = np.arange(10 * rate)
            outputs = probe.crops(pcm, rate)
            self.assertEqual(len(outputs), 13)
            for k, clip in outputs.items():
                self.assertEqual(len(clip), rate)
                self.assertEqual((clip[0], clip[-1]), ((int(k) - 1) * rate / 2, (int(k) + 1) * rate / 2 - 1))
            with self.assertRaises(MultimodalError):
                probe.crops(pcm[1:], rate)

    def test_blind_minimum_and_two_grids(self):
        row = self.estimate()
        self.assertEqual(set(row), set(probe.VIEWS))
        self.assertEqual(row["oneScan"]["center"], row["fourScan"]["center"])
        self.assertEqual(row["oneScan"]["center"], 5.)
        self.assertEqual(row["offsetScan"]["center"], 4.5)
        self.assertEqual(row["late"]["target"], 1.)
        self.assertEqual(row["early"]["other"], 1.)
        self.crops[11]["whole"] = [0., -1.]
        offset = self.estimate()["offsetScan"]
        self.assertIsNone(offset["center"])
        self.assertIsNone(offset["other"])
        self.assertEqual(offset["target"], 0.)

    def test_partial_data_withholds_every_width(self):
        self.crops.pop(15)
        self.assertFalse(self.estimate())
        self.crops[15] = {"whole": [1., float("nan")]}
        self.assertFalse(self.estimate())
        self.crops[15] = {"whole": [1.]}
        with self.assertRaises(MultimodalError):
            self.estimate()
        self.crops[15] = {"whole": self.a}
        self.full["windows"][-1]["start"] = 5
        self.assertFalse(self.estimate())

    def test_pooled_order_is_distinct_from_matched_drops(self):
        different = self.estimate()
        self.crops[10]["whole"] = self.a
        same = self.estimate()
        rows = [{"language": "french", "results": {"same1": same, "different1": diff}}
                for diff in (different, same, {})]
        result = probe.summary(rows, {}, 3)
        self.assertEqual((result["paired"], result["unavailable"]), (2, 1))
        middle = result["views"]["oneCenter"]
        self.assertEqual((middle["lowerWhenSwapped"], middle["tied"], middle["pairwiseAUC"]), (1, 1, .75))
        self.assertEqual(result["views"]["oneScan"]["same"]["ambiguousPosition"], 2)
        self.assertEqual(result["views"]["oneScan"]["different"]["preferOther"], 1)
        self.assertIsNone(probe.summary([], {}, 0)["views"]["oneScan"]["pairwiseAUC"])
