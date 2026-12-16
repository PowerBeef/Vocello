"""Speaker switch controls with known positions. Tiny fixtures never use the runner."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import speaker_changes as study  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class SpeakerChangesTests(unittest.TestCase):
    def test_intervention_bounds_level_and_absent_material(self):
        rate = 16000
        n = rate * 10
        x, y = np.full(n, .25), np.full(n, -.5)
        for seconds in (1, 2, 4):
            edge = rate * (10 - seconds) // 2
            z = study._patch(x, y, rate, seconds)
            self.assertIsNotNone(z)
            assert z is not None
            self.assertTrue(np.array_equal(z[:edge + 1], x[:edge + 1]))
            self.assertTrue(np.array_equal(z[-edge:], x[-edge:]))
            self.assertAlmostEqual(float(z[edge + rate // 5]), -.25)
            self.assertEqual(z[n // 2], 0.)
            self.assertEqual(z[n // 2 - 1], 0.)
            self.assertIsNone(study._patch(x, y * 0, rate, seconds))
            self.assertIsNone(study._patch(x * 0, y, rate, seconds))
        with self.assertRaises(MultimodalError):
            study._patch(x, y, rate, 3)
        with self.assertRaises(MultimodalError):
            study._patch(x, y[:-1], rate, 1)
        self.assertTrue((x == .25).all())

    def test_missing_windows_and_ties_are_explicit(self):
        a, b = [1., 0.], [0., 1.]
        anchors = [dict.fromkeys(("whole", "middle4s"), np.array(k)) for k in (a, b)]
        cuts = {"whole": .6, "middle4s": .3}
        spans = [{"start": i, "end": i + 4, "embedding": b if i == 3 else a} for i in range(7)]
        out = {"whole": a, "windows": spans}
        result = study._estimate(out, anchors, cuts)
        self.assertFalse(result["whole"]["reject"])
        self.assertTrue(result["worst"]["rival"])
        self.assertTrue(result["middle"]["reject"])
        self.assertEqual(result["worst"]["position"], 3)
        spans[6]["embedding"] = b
        self.assertIsNone(study._estimate(out, anchors, cuts)["worst"]["position"])
        spans.reverse()
        self.assertEqual(list(study._estimate(out, anchors, cuts)), ["whole"])
        self.assertFalse(study._estimate({}, anchors, cuts))
        self.assertIsNone(study._estimate(out, anchors, dict(cuts, whole=None))["whole"]["reject"])

    def test_pairing_preserves_incomplete_trials_and_keeps_two_decisions_separate(self):
        def trial(score, other):
            return {"middle": {"same": score, "reject": score <= .5, "rival": score < other, "tie": score == other}}

        complete = {"clean": trial(.7, .2), "same2": trial(.5, .3), "different2": trial(.4, .8)}
        summary = study._summary([{"results": complete}, {"results": dict(complete, clean={})}], 2, "middle")
        self.assertEqual((summary["planned"], summary["paired"], summary["unavailable"]), (2, 1, 1))
        self.assertEqual(summary["same"]["reject"], 1)
        self.assertEqual(summary["same"]["preferOther"], 0)
        self.assertEqual(summary["different"]["preferOther"], 1)
        self.assertEqual(summary["medianDrop"], .1)
        self.assertIsNone(study._summary([], 4, "whole")["medianDrop"])

    def test_rate_preservation_round_trip_and_changed_audio(self):
        x = np.linspace(-.32, .78, 241)
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            for rate in (16000, 24000):
                desc = study._variant(folder, str(rate), x, rate, create=True)
                self.assertEqual(desc, study._variant(folder, str(rate), x, rate, create=False))
                for create in (True, False):
                    with self.assertRaises(MultimodalError):
                        study._variant(folder, str(rate), -x, rate, create=create)
