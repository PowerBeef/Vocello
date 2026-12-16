"""Contrast development thresholds without choosing them on the later recordings."""
from fractions import Fraction as F
import unittest
from unittest.mock import Mock

from qc import long_phones, passage_loss, passage_placement as pl, phone_reference_controls as local, sound_choices
from qc.review_contract import MultimodalError


class PhoneReferenceTests(unittest.TestCase):
    def test_equal_balanced_accuracy_uses_the_more_conservative_cut(self):
        data = [(F(1, 5), F(2, 5)), (F(3, 5), F(4, 5))]
        y = local.threshold(data)
        self.assertEqual((y["limit"], y["positive"], y["negative"]), ([1, 5], 1, 0))
        self.assertFalse(local.threshold([(F(1), F(0))]*2)["usable"])
        self.assertIsNone(pl.signals([list("a")], list("a"), {"usable": False}))
        with self.assertRaises(MultimodalError):
            local.threshold([(F(0), F(2))]*10)

    def test_full_replacement_is_different_from_a_deletion(self):
        group = []
        for symbol in "abcde":
            group.append({"phones": [symbol]*5, "words": [symbol]*5, "language": "korean",
                          "heard": {k: [symbol]*5 if k in pl.control.ASR else [symbol]*2+["z"]*3 for k in pl.ROLES}})
        rules = {k: local.fit([group], k) for k in pl.korean_content.ROLES}
        for r in rules.values():
            self.assertEqual(r["limit"], [3, 5])
            self.assertEqual((r["positive"], r["negative"], r["fixedPositive"], r["fixedNegative"]), (4, 0, 0, 0))
        ref = {"languages": {"korean": {"roles": rules}}}
        earlier, after = [pl.trial(group, group[:4], policy) for policy in (None, ref)]
        self.assertEqual(earlier["words"], after["words"])
        self.assertEqual(earlier["phones"]["absent"], [0, 1, 2, 3])
        self.assertEqual(after["phones"]["found"], [0, 1, 2, 3])
        substituted = pl.trial(group, [group[i] for i in pl.control.ARMS["replacement"]], ref)
        self.assertEqual(substituted["phones"]["absent"], [1])

    def test_no_independent_session_or_other_source_can_silently_change_a_replay(self):
        with self.assertRaises(MultimodalError):
            sound_choices.analyze(Mock(), "a", "b", create=False, omissions_session="c", placement_session="d",
                                  phone_reference="e")
        with self.assertRaises(MultimodalError):
            passage_loss.analyze(Mock(), "a", "b", "c", "d", fill=True, phone_reference="e")
        with self.assertRaises(MultimodalError):
            long_phones.analyze(Mock(), "a", "b", phone_reference="z")
