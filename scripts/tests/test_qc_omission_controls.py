"""Composed evidence is a test of the aligner. It cannot stand in for rescoring a long WAV."""
from __future__ import annotations

from copy import deepcopy
import unittest
from unittest.mock import Mock

from qc import omission_controls as oc, sound_choices
from qc.review_contract import MultimodalError


def sample(i: int, lang: str = "korean") -> dict:
    seq = [str(i)] * 10
    return {"id": str(i), "language": lang, "words": seq, "phones": seq,
            "heard": {k: seq for k in oc.ASR + oc.ko.ROLES}}


class PassageControlsTests(unittest.TestCase):
    def test_hash_draw_is_disjoint_and_ignores_recognition_results(self):
        samples = [sample(i) for i in range(14)]
        samples[-1]["words"] = []
        samples[-2]["words"] = samples[-3]["words"]
        baseline, skipped = oc.groups(samples)
        self.assertEqual(skipped, {"empty": 1, "repeat": 1, "remainder": 2})
        self.assertEqual(len(baseline), 2)
        self.assertEqual(len({row["id"] for group in baseline for row in group}), 10)
        revised, _ = oc.groups([{**q, "heard": {}} for q in samples[::-1]])
        self.assertEqual([[x["id"] for x in rows] for rows in baseline],
                         [[x["id"] for x in rows] for rows in revised])
        with self.assertRaises(MultimodalError):
            oc.groups(samples + [samples[0]])

    def test_joint_and_individual_flags_locate_known_passage_losses(self):
        trial = oc.evaluate([sample(i) for i in range(5)])
        for arm, expected in {"intact": [], "middle": [1], "last": [3], "double": [1, 2]}.items():
            for key in oc.SOURCES:
                self.assertEqual(trial[arm][key], expected, (arm, key))
        # A competing passage can replace every word without any net loss of length.
        self.assertEqual(trial["replacement"]["words"], [1])
        self.assertEqual(trial["extra"]["words"], [])
        self.assertEqual(trial["reordered"]["words"], [])

    def test_too_short_for_word_count_and_ties_are_never_relabelled_as_misses(self):
        a, b = ["z"] * 7, ["x"] * 10
        self.assertEqual(oc._word_flags([a, b], [b, b]), [])
        self.assertEqual(oc._word_flags([b, b], [b, b]), [])
        self.assertEqual(oc._word_flags([a, b], [a, a + b]), [])
        self.assertIsNone(oc._word_flags([a, b], [a, []]))

    def test_common_denominators_and_both_types_of_error(self):
        base = oc.evaluate([sample(i) for i in range(5)])
        copy = deepcopy(base)
        copy["middle"]["words"] = None
        base["double"]["words"] = [1, 3]
        r = oc._summary([copy, base])
        self.assertEqual(r["middle"]["assessed"]["single"], 2)
        self.assertEqual(r["middle"]["shared"], 1)
        cell = r["double"]["methods"]["words"]
        self.assertEqual([cell[k] for k in ("missing", "missingFlagCount", "retainedFlagCount", "flagsOnRetained",
                                             "allMissingFound", "exact")], [4, 3, 1, 1, 1, 1])

    def test_missing_track_matters_only_when_that_passage_is_measured(self):
        packets = [sample(i) for i in range(5)]
        packets[1]["heard"]["phonesB"] = []
        result = oc.evaluate(packets)
        self.assertIsNone(result["intact"]["10"])
        self.assertEqual(result["middle"]["10"], [1])
        packets[2]["language"] = "english"
        with self.assertRaises(MultimodalError):
            oc.trial(packets, packets)

    def test_do_not_overwrite_the_parent_or_mix_studies(self):
        for source, trial in (("parent", None), ("original", None), ("new", "posterior"), ("", None)):
            with self.assertRaises(MultimodalError):
                sound_choices.analyze(Mock(), "parent", "original", create=True,
                                      posterior_session=trial, omissions_session=source)
