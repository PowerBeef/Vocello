"""The pre-limiter diagnostic only consumes aligned, below-ceiling waveforms."""
import json
import unittest

import numpy as np

from qc import impulse_controls as impulse, waveform_origin
from qc.multimodal import MultimodalError


class OriginTests(unittest.TestCase):
    def test_raw_steps_can_cause_following_corrections_and_mask_a_return(self):
        x = np.zeros(24000, dtype=np.float32)
        x[99] = -.1
        x[100:102] = .85
        x[999] = -.1
        x[1000] = .85
        y = impulse._limit(x)[0]
        row = waveform_origin.localize(x, y, y, [100, 1800])
        self.assertEqual(row["rawSteps"], 4)
        self.assertEqual(row["unconstrainedSteps"], 1)
        a, b = row["clusters"]
        self.assertEqual((a["direct"], a["carry"], a["start"], a["end"]), (2, 1, 100, 103))
        self.assertEqual((a["joinDistance"], b["joinDistance"]), (0, 800))
        self.assertEqual(row["constrained"], 4)
        json.dumps(row, allow_nan=False)

    def test_compare_stages_without_treating_a_split_as_a_continuous_pause(self):
        x = np.full(24000, .03, dtype=np.float32)
        x[2000:22000] = 0
        limited = impulse._limit(x)[0]
        marked = limited.copy()
        marked[12000] = .01
        info = waveform_origin.localize(x, limited, marked, [])
        self.assertFalse(info["clusters"])
        pauses = info["pauses"]
        self.assertEqual(pauses["decoder"]["longest"], (2000, 22000))
        self.assertEqual(pauses["decoder"], pauses["limited"])
        self.assertEqual(pauses["marked"]["ranges"], [(2000, 12000), (12001, 22000)])
        self.assertTrue(info["neverGates"])

    def test_reject_unmatched_limited_signal_bad_boundaries_and_ceiling(self):
        x = np.zeros(24000, dtype=np.float32)
        for joins in [[1, 1], [2, 1], [0], [24000]]:
            with self.assertRaises(MultimodalError):
                waveform_origin.localize(x, x, x, joins)
        for other in [x[1:], x + .25, x + np.nan]:
            with self.assertRaises(MultimodalError):
                waveform_origin.localize(x, other, x, [])
        for invalid in [x.astype(float), x + np.inf, x + 1.]:
            with self.assertRaises(MultimodalError):
                waveform_origin.localize(invalid, x, x, [])
