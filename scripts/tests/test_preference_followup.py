"""Synthetic edge cases for diagnostic probes. No development speech or evaluator required."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import preference_gallery as gallery  # noqa: E402
from qc import preference_enrollment as enrollment, preference_probes as probes  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class WordingTests(unittest.TestCase):
    def test_blocks_preserve_other_errors(self):
        text = list("abcdefghijk")
        heard = list("abcdefghijx")
        blocks = list(probes.windows(text, (text, heard), "z"))
        self.assertEqual(len(blocks), 2)
        for b in blocks:
            self.assertEqual(b, dict(substitution="original", omit="original", add="original",
                                     same="tie", neither="abstain"))
        self.assertFalse(any(probes.span_vote(text, (heard, heard), 0, len(text))))

    def test_reversal_split_and_missing(self):
        text = list("abcde")
        rival = list("abzde")
        for inputs, want in (((rival, rival), "changed"), ((text, rival), "abstain"), ((None, text), "abstain")):
            self.assertEqual(next(probes.windows(text, inputs, "z"))["substitution"], want)
        with self.assertRaises(MultimodalError):
            next(probes.windows(text, (text, text), "c"))

    def test_cut_ambiguity_and_internal_insertion(self):
        text = list("abcdefghij")
        self.assertEqual(probes.span_vote(text, (list("abcdexfghij"), list("abxcdefghij")), 0, 5), (None, False))
        self.assertEqual(probes.span_vote(list("aaaaaa"), (list("aaaaa"), None), 0, 5), (None, None))


class SpeechTests(unittest.TestCase):
    def test_pace_requires_exact_and_both_instruments(self):
        fast = dict(exact=True, active=1., seconds=2., rates=[8, 7])
        slow = dict(exact=True, active=1.4, seconds=3., rates=[6, 5])
        self.assertEqual(probes.pace_class(slow, fast), "supported")
        for change, result in (({"active": 1.}, "durationOnly"), ({"rates": [6, 7]}, "densityConflict"),
                               ({"active": None}, "unavailable"), ({"rates": None}, "unavailable"),
                               ({"seconds": 1.9}, "noDurationContrast"), ({"exact": False}, "unavailable")):
            self.assertEqual(probes.pace_class({**slow, **change}, fast), result)

    def test_shared_phone_errors_ignore_near_optional_and_insertions(self):
        def sample(index):
            ops = [dict(op=op, expectedIndex=i, cost=0) for i, op in enumerate(("sub", "skip", "ins"))]
            ops.append(dict(op="del", expectedIndex=index))
            values = dict(expectedCount=4, substitutions=0, deletions=1, insertions=1, per=.5, skips=1)
            return dict(distance="panphon", expected=list("abcde"), ops=ops, features=values)
        pair = [dict(phones=sample(3), phonesB=sample(3)), dict(phones=sample(4), phonesB=sample(4))]
        found = probes.contrast(pair)
        self.assertEqual((found["new"], found["resolved"]), ([3], [4]))
        pair[0]["phonesB"] = sample(4)
        self.assertEqual(probes.contrast(pair)["new"], [])
        pair[0]["phonesB"]["expected"] = []
        with self.assertRaises(MultimodalError):
            probes.contrast(pair)


class SpeakerTests(unittest.TestCase):
    def test_independent_probes_cannot_rescue_a_failed_enrollment(self):
        ok = dict(both=True, rival=False)
        tests = {"neutral": ok, "second": ok}
        self.assertEqual(gallery.classify(True, tests, []), "supported")
        self.assertEqual(gallery.classify(False, tests, []), "excluded")
        self.assertEqual(gallery.classify(True, tests, [ok, dict(ok, rival=True)]), "rival")
        self.assertEqual(gallery.classify(True, tests, [dict(ok, both=False), ok]), "unconfirmed")
        self.assertEqual(gallery.classify(True, dict(tests, neutral={"missing": "refused"}), []), "incomplete")
        with self.assertRaises(MultimodalError):
            gallery.classify(True, {"second": ok}, [])

    def test_adversarial_gallery_and_absent_target(self):
        same = ([1, 0], [1, 0])
        other = ([0, 1], [0, 1])

        def trial(rival, target=same, size=2, cuts=(.5, .5)):
            return enrollment.trial(same, {0: target, 1: rival}, 0, size, cuts)

        self.assertTrue(trial(other)["both"])
        self.assertFalse(trial(other)["rival"])
        self.assertTrue(trial(([1, 1], [1, 1]))["rival"])
        self.assertTrue(trial(same, other)["wrong"])
        self.assertFalse(trial(same)["both"])
        self.assertFalse(trial(other, cuts=(.5, 1.))["both"])
        self.assertFalse(trial(([1, 1], [0, 1]))["rival"])
        with self.assertRaises(MultimodalError):
            trial(other, size=3)
        with self.assertRaises(ValueError):
            trial(([0, 0], [0, 1]))
