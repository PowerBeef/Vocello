"""Causal all-pass simulation and defect guardrails on synthetic inputs."""
import unittest
from unittest.mock import patch

import numpy as np

from qc import detectors, mandarin_phase as phase
from qc.review_contract import MultimodalError


class PhaseTests(unittest.TestCase):
    def test_identity_magnitude_and_causal_tail(self):
        x = np.zeros(2400, dtype=np.float32)
        x[31] = 1
        y = phase._phase(x)
        self.assertEqual(y.shape, x.shape)
        np.testing.assert_array_equal(y[:31], 0)
        np.testing.assert_array_equal(y[31:34], [.5, .75, -.375])
        np.testing.assert_allclose(np.abs(np.fft.rfft(y.astype(float))), 1, atol=1e-12, rtol=0)
        np.testing.assert_array_equal(phase._phase(x[::-1].copy())[:2368], 0)

    def test_recurrence_and_gain(self):
        x = np.random.default_rng(174).normal(0, .03, 4000).astype(np.float32)
        y = phase._phase(x)
        np.testing.assert_allclose(y[1:] + .5*y[:-1], x[:-1] + .5*x[1:], atol=2e-8)
        np.testing.assert_allclose(phase._levels(2*x, [1200]) - phase._levels(x, [1200]), 20*np.log10(2))
        self.assertNotIn("qc/mandarin_phase.py", detectors.SCORING_SOURCES)

    def test_invalid_source_and_incomplete_windows(self):
        for x in ([], [np.nan], [np.inf], [[1]]):
            with self.assertRaises(MultimodalError):
                phase._phase(np.asarray(x, dtype=np.float32))
        with self.assertRaises(MultimodalError):
            phase._levels(np.zeros(600), [500])

    def test_injection_precedes_filter_and_unassessed_results_stay_separate(self):
        x = np.zeros(2400, dtype=np.float32)
        with patch.object(phase.impulse, "_detect", return_value={}), \
             patch.object(phase.impulse, "_trial", return_value={"status": "overlap"}) as trial:
            self.assertEqual(phase._spikes(x, x, [500], {}, phase=True), ["overlap"])
            expected = phase._phase(phase.impulse._inject(x, 500, .95))
            np.testing.assert_array_equal(trial.call_args.args[1], phase.impulse._limit(expected)[0])
        self.assertFalse(x.any())

    def test_new_alerts_do_not_merge_two_into_one_or_credit_a_different_family(self):
        old, new = np.zeros(600), np.ones(600)

        def events(samples, family, params):
            if family != "impulse":
                return {}
            if samples is old:
                return {"a": [(200, 201)], "b": []}
            return {"a": [(202, 203), (205, 206)], "b": [(200, 201)]}

        with patch.object(phase.parent, "_events", side_effect=events):
            self.assertEqual(phase._new_alerts(old, new, {}), 2)
