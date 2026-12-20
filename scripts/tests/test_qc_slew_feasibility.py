"""The offline feasibility calculation never changes PCM or an existing verdict."""
from __future__ import annotations

import itertools
import json
from pathlib import Path
import sys
import unittest

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import slew_feasibility  # noqa: E402
from qc.multimodal import MultimodalError  # noqa: E402


class SlewFeasibilityTests(unittest.TestCase):
    def test_matches_exhaustive_short_sequences(self):
        for samples in itertools.product((-.9, -.1, .26, .74), repeat=5):
            x = np.array(samples, dtype=np.float32)
            before = x.copy()
            result = slew_feasibility.bounds(x)
            limit = result["relaxedStep"]
            minimum = next(
                n for n in range(len(x)) if any(
                    all(abs(float(x[j]) - float(x[i])) <= limit * (j - i)
                        for i, j in itertools.combinations(kept, 2))
                    for kept in itertools.combinations(range(len(x)), len(x) - n)
                )
            )
            self.assertEqual(result["minimumChanges"], minimum)
            gap = max(abs(float(x[j]) - float(x[i])) - limit * (j - i)
                      for i, j in itertools.combinations(range(len(x)), 2))
            self.assertAlmostEqual(result["minimumPeakChange"], max(gap, 0) / 2)
            self.assertTrue(result["neverGates"])
            self.assertTrue(np.array_equal(x, before))
            json.dumps(result, allow_nan=False)

    def test_distinct_constraints_and_shared_endpoints(self):
        x = np.zeros(2000, np.float32)
        x[50] = .85
        one = slew_feasibility.bounds(x)
        self.assertEqual(one["minimumChanges"], 1)
        self.assertFalse(one["aboveWarningFraction"])
        x[92] = -.85
        two = slew_feasibility.bounds(x)
        self.assertEqual(two["minimumChanges"], 2)
        self.assertTrue(two["aboveWarningFraction"])
        self.assertEqual(slew_feasibility.bounds(np.array([-.9, 0, .9], np.float32))["minimumChanges"], 2)

    def test_step_boundary_and_nonqualifying_inputs(self):
        step = np.float32(.42)
        self.assertEqual(slew_feasibility.bounds(np.array([0., step], np.float32))["minimumChanges"], 0)
        self.assertEqual(slew_feasibility.bounds(np.zeros(2, np.float32))["minimumPeakChange"], 0)
        with self.assertRaises(MultimodalError):
            slew_feasibility.bounds(np.zeros(8))
        for value in ([], [0.], [1., 0.], [0., np.nan], [np.inf, 0.], [[0., .3]]):
            with self.assertRaises(MultimodalError):
                slew_feasibility.bounds(np.array(value, np.float32))
