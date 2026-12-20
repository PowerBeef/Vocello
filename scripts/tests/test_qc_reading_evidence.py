"""Synthetic pairs only. Ambiguous paths and missing evidence cannot imply regression."""
from __future__ import annotations

from dataclasses import replace
import json
from pathlib import Path
import sys
from typing import Any
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc.reading_evidence import ReadingTake, repeated_readings, unit_observations  # noqa: E402


def heard(a: str, b: str | None = None) -> dict[str, dict[str, Any]]:
    return {"asrA": {"text": a}, "asrB": {"text": a if b is None else b}}


def reading(seed, a="red green blue", b=None):
    return ReadingTake("fixed speaker", seed, "english", "red green blue", "generated", 2.0, heard(a, b))


class ReadingEvidenceTests(unittest.TestCase):
    def test_recognizer_insertions_do_not_create_a_shared_target_error(self):
        result = unit_observations("red green", "english", 2., heard("red blue green"))
        self.assertEqual(result["edits"], [1, 1])
        self.assertFalse(result["exact"])
        self.assertEqual(result["forced"]["unmatched"], [])

    def test_paths_and_units(self):
        tied = unit_observations("a a b", "english", 1., heard("a b"))
        self.assertEqual(tied["edits"], [1, 1])
        self.assertEqual(tied["forced"]["unmatched"], [])
        different = unit_observations("a b c", "english", 1., heard("a x c", "a c"))
        self.assertEqual(different["forced"], {"unmatched": [1], "deleted": [], "substituted": []})
        chinese = unit_observations("山水林", "chinese", 1., heard("山林"))
        self.assertEqual(chinese["forced"]["deleted"], [1])
        self.assertEqual(chinese["units"], 3)
        self.assertEqual(unit_observations("ab", "english", 1., heard("ab", "xy"))["forced"]["unmatched"], [])
        self.assertNotIn("山", json.dumps(chinese, ensure_ascii=False))
        self.assertTrue(chinese["neverGates"])

    def test_only_use_unambiguous_word_end_times(self):
        outputs = heard("山水林花")
        words = [{"text": "山水", "start": 0., "end": 1.}, {"text": "林花", "start": 1., "end": 2.}]
        outputs["asrB"]["words"] = words

        def read():
            return unit_observations("山水林花", "chinese", 2., outputs)

        self.assertEqual(read()["boundaries"], {"asrB": {"50": 1., "90": 2., "100": 2.}})
        words[1]["start"] = .95
        self.assertEqual(read()["boundaries"], {})
        words[1].update(text="花", start=1.)
        self.assertEqual(read()["boundaries"], {})
        words[1].update(text="林花", start=1.)
        outputs["asrA"]["text"] = "山"
        self.assertEqual(read()["boundaries"], {})
        outputs["asrB"]["truncated"] = True
        self.assertIsNone(read()["forced"])
        self.assertIsNone(unit_observations("x", "english", 1., heard(""))["exact"])

    def test_same_position_must_recur_and_be_absent_in_baseline(self):
        old = [reading(s) for s in range(4)]
        new = [reading(2, "red blue"), reading(0, "red blue"), reading(3), reading(1, "red green")]
        report = repeated_readings(list(range(4)), old, new)
        self.assertEqual(report["bothExact"], [4, 1])
        self.assertEqual(report["losses"], 3)
        self.assertEqual(report["recurringCandidateOnly"]["deleted"], [1])
        self.assertNotIn("red blue", json.dumps(report, allow_nan=False))
        old[3] = reading(3, "red blue")
        report = repeated_readings(list(range(4)), old, new)
        self.assertEqual(report["recurringCandidateOnly"]["unmatched"], [])
        self.assertEqual(report["gains"], 1)
        self.assertEqual(report["losses"], 3)

    def test_refusals_empty_and_interrupted_slots_stay_in_denominator(self):
        new = [reading(s, "red blue") for s in range(3)]
        for outcome in ("refused", "failed", "missingReference", "interrupted", "generated"):
            missing = replace(reading(1), outcome=outcome, outputs=None, seconds=None)
            result = repeated_readings([0, 1, 2], [reading(0), missing, reading(2)], new)
            self.assertEqual((result["planned"], result["paired"]), (3, 2))
            self.assertIsNone(result["recurringCandidateOnly"])
            self.assertEqual(result["unassessed"], [1, 0])
            self.assertTrue(result["neverGates"])

    def test_mixed_conditions_and_duplicate_or_missing_seeds_fail_closed(self):
        one, two = reading(1), reading(2)
        for wrong in (one, replace(two, conditioning="other"), replace(two, language="french"),
                      replace(two, text="other"), replace(two, seed=True), replace(two, outcome="refused")):
            with self.assertRaises(ValueError):
                repeated_readings([1, 2], [one, two], [one, wrong])
        for seeds in ([], [1], [1, True], [1, 1], [1, 2, 3], [1, -1], [1, 2**64]):
            with self.assertRaises(ValueError):
                repeated_readings(seeds, [one, two], [one, two])
    def test_segmentations_include_tied_matches_even_when_edit_count_is_unchanged(self):
        for intended, observed in [("sun rise", "sunrise"), ("sunrise", "sun rise"),
                                   ("blue bird song", "bluebird song"), ("a b c d", "abcd"),
                                   ("ab cd", "a bcd")]:
            result = unit_observations(intended, "english", 2., heard(observed))
            self.assertEqual(result["edits"], [0, 0])
            self.assertTrue(result["exact"])
            self.assertEqual(result["forced"]["unmatched"], [])
        result = unit_observations("a a", "english", 2., heard("a aa"))
        self.assertEqual(result["edits"], [1, 1])
        self.assertEqual(result["forced"]["unmatched"], [])
        result = unit_observations("sun rise red", "english", 2., heard("sunrise blue"))
        self.assertEqual(result["forced"]["substituted"], [2])
        self.assertFalse(unit_observations("a b c d e", "english", 2., heard("abcde"))["exact"])

    def test_existing_site_cannot_become_new_just_by_changing_edit_type(self):
        prior = [reading(0, "red yellow blue"), reading(1)]
        new = [reading(0, "red blue"), reading(1, "red blue")]
        result = repeated_readings([0, 1], prior, new)
        self.assertEqual(result["sharedIndices"]["deleted"], [{}, {"1": 2}])
        self.assertEqual(json.loads(json.dumps(result)), result)
        self.assertEqual(result["recurringCandidateOnly"]["deleted"], [])

    def test_unavailable_timing_scores_and_invalid_inputs(self):
        for value in [0., float("nan"), float("inf"), -1., True]:
            self.assertIsNone(unit_observations("x", "english", value, heard("x"))["edits"])
        for language, text in [("unspecified", "x"), ("english", ""), ("english", " ")]:
            with self.assertRaises(ValueError):
                unit_observations(text, language, 1., heard("x"))
        for bad in [replace(reading(1), conditioning=" "), replace(reading(1), outcome="unrecognized"),
                    replace(reading(1), language="unspecified"), replace(reading(1), text=" ")]:
            with self.assertRaises(ValueError):
                repeated_readings([1], [bad], [bad])
