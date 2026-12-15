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
        exact = cuts._edge(pcm, 5 * cuts.RATE, trim, len(pcm) - trim, sources)
        self.assertEqual(exact["touching"], [False, True])
        self.assertEqual(exact["status"], "hold")

    def test_shortest_common_duration_then_center_then_earlier(self):
        h = cuts.HOP
        options = [({0, h, 2 * h}, {0, h, 2 * h}), ({h, 2 * h}, {h, 2 * h})]
        self.assertEqual(cuts._match(options), {"frames": cuts.SIZE + 2 * h,
                                                "addedFrames": [{"before": h, "after": h}] * 2})
        options[0] = ({0, 2 * h}, {0, 2 * h})
        self.assertEqual(cuts._match(options), {"frames": cuts.SIZE + 2 * h,
                                                "addedFrames": [{"before": 2 * h, "after": 0},
                                                                {"before": h, "after": h}]})
        self.assertIsNone(cuts._match([({h}, {0}), ({2 * h}, {0})]))
        self.assertIsNone(cuts._match([({cuts.MAX_ADDED}, {h})] * 2))

    def test_ending_pair_keeps_every_sample_and_checks_both_guards(self):
        pcm = np.zeros(cuts.RATE * 20)
        start = len(pcm) - cuts.SIZE
        broad = {"phones": track(3.8, 4.1), "phonesB": track(8., 10.)}
        narrow = {"phones": track(3.97, 4.), "phonesB": track(8., 10.)}
        a, b = (cuts._extensions(pcm, 0, len(pcm), v, start) for v in (broad, narrow))
        self.assertEqual(a[1], {0})
        self.assertEqual(b[1], {0})
        self.assertGreater(min(a[0]), min(b[0]))
        self.assertEqual(cuts._match([a, b]), {"frames": cuts.SIZE + min(a[0]),
                                               "addedFrames": [{"before": min(a[0]), "after": 0}] * 2})
        pcm[:] = .3
        self.assertIsNone(cuts._match([a, cuts._extensions(pcm, 0, len(pcm), narrow, start)]))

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
