"""Synthetic paired-edge controls, no external or media operations."""
from pathlib import Path
import sys
import unittest

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_cuts as cuts  # noqa: E402


def track(start, end):
    return {"frames": 1000, "frameSeconds": .02, "phones": [{"phone": "a", "start": start, "end": end}]}


class KoreanCutTests(unittest.TestCase):
    def test_trim_relative_edge_and_single_recognizer_hold(self):
        trim = cuts.RATE
        sources = {"phones": track(.95, 1.05), "phonesB": track(3., 4.)}
        pcm = np.zeros(cuts.RATE * 21)
        edge = cuts._edge(pcm, 2 * cuts.RATE, trim, len(pcm) - trim, sources)
        self.assertEqual(edge["touching"], [True, False])
        self.assertEqual(edge["status"], "hold")
        self.assertEqual(cuts._edge(pcm, trim, trim, len(pcm) - trim, sources)["status"], "unknown")
        self.assertEqual(cuts._edge(pcm, 0, trim, len(pcm) - trim, sources)["status"], "originalEdge")

    def test_hold_active_boundaries_and_recheck_both_ends_after_each_shift(self):
        pcm = np.zeros(cuts.RATE * 20)
        both = {"phones": track(3., 4.), "phonesB": track(17.75, 17.97)}
        pcm[2 * cuts.RATE] = .99
        shift = cuts._window(pcm, 0, len(pcm), both, "middle")
        self.assertFalse(shift["clear"])
        self.assertEqual(shift["original"][0]["guard"], [False, False])
        self.assertGreater(shift["suggestedShiftFrames"], 0)
        self.assertLessEqual(shift["suggestedShiftFrames"], cuts.RATE)
        pcm[:] = .2
        self.assertIsNone(cuts._window(pcm, 0, len(pcm), both, "middle")["suggestedShiftFrames"])

    def test_never_move_an_ending_or_permit_truncated_support(self):
        pcm = np.zeros(cuts.RATE * 20)
        both = {"phones": track(3.99, 4.01), "phonesB": track(6., 7.)}
        row = cuts._window(pcm, 0, len(pcm), both, "end")
        self.assertEqual(row["original"][-1]["status"], "originalEdge")
        self.assertIsNone(row["suggestedShiftFrames"])
        both["phonesB"]["truncated"] = True
        with self.assertRaises(ValueError):
            cuts._window(pcm, 0, len(pcm), both, "middle")
