"""Preference invariants without model files, recordings or new generation."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import preference as p, preference_controls as controls  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


def sample(slot, edits, **fields):
    return dict({"status": "ok", "group": "g", "cell": "c", "seconds": 4., "slot": slot,
                 "pcm": str(slot), "a": edits, "b": edits, "guard": True}, **fields)


class PreferenceTests(unittest.TestCase):
    def test_blind_nomination_preserves_losses_without_reselection(self):
        base, other = sample(1, 1, b=0), sample(2, 0, b=1)
        report = p.summarize({"g": [base, other]})
        self.assertEqual(report["groups"]["g"]["candidate"], 2)
        self.assertEqual(report["total"]["loss"], 1)
        self.assertEqual(report["total"]["abstain"], 1)
        self.assertEqual(report, p.summarize({"g": [other, base]}))

    def test_preference_and_invariance(self):
        a, b = sample(1, 0), sample(2, 2)
        self.assertEqual(p.evaluate([a, b])["outcome"], "prefer")
        self.assertEqual(p.evaluate([a, b]), p.evaluate([b, a]))
        for change in ({"gain": .4}, {"gain": 2}, {"seconds": 3.9}):
            self.assertEqual(p.evaluate([a, dict(b, **change)])["candidate"], 1)
        for change in ({"guard": False}, {"b": None}, {"a": None}, {"seconds": 6},
                       {"status": "refused"}, {"status": "missing"}, {"b": 0}):
            self.assertEqual(p.evaluate([a, dict(b, **change)])["outcome"], "abstain")
        self.assertEqual(p.evaluate([a, dict(b, pcm=a["pcm"])])["outcome"], "tie")
        self.assertEqual(p.evaluate([a, sample(2, 0, seconds=5)])["outcome"], "tie")
        self.assertEqual(p.evaluate([dict(a, status="refused"), dict(b, status="blocked")])["outcome"], "rejectBoth")

    def test_multiple_winners_and_invalid_samples(self):
        self.assertIsNone(p.evaluate([sample(i, i % 2) for i in range(1, 5)])["candidate"])
        for rows in ([sample(1, 0)], [sample(1, 0), sample(1, 0)], [sample(1, 0), sample(3, 1)],
                     [sample(1, 0), sample(2, 1, group="h")], [sample(1, 0), sample(2, 1, seconds=float("nan"))]):
            with self.assertRaises(MultimodalError):
                p.evaluate(rows)

    def test_controls(self):
        right, wrong = (True, True), (False, False)
        self.assertEqual(controls.votes(right, wrong), "original")
        self.assertEqual(controls.votes(wrong, right), "changed")
        self.assertEqual(controls.votes(right, right), "tie")
        for other in ((True, False), (False, True), (False, None)):
            self.assertEqual(controls.votes(right, other), "abstain")
        self.assertEqual(p.interval(0, 10), [0., .27754])
        self.assertIsNone(p.interval(0, 0))
