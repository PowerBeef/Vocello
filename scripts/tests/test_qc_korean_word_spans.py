"""Synthetic section tests. Never credit a particular deletion using one arbitrary traceback."""
from __future__ import annotations

from itertools import product
import json
import unittest

import quality_screen as screen
from qc import detectors, korean_word_spans as spans, text_coverage as tc


def readings(a: str, b: str | None = None) -> dict[str, dict]:
    return {"asrA": {"text": a}, "asrB": {"text": a if b is None else b}}


class WordSpansTests(unittest.TestCase):
    def test_terminal_loss_inside_a_word_before_the_last_sentence(self):
        text = "가나 다라. 마바 사아!"
        result = spans.localize(text, 2., readings("가나 다"))
        record = result["observations"]
        self.assertTrue(result["neverGates"])
        self.assertEqual(record["suffix"], 5)
        self.assertEqual(record["deleted"], list(range(3, 8)))
        self.assertEqual([(r["sentence"], r["word"], r["start"], r["end"], r["deleted"])
                          for r in record["words"]], [(0, 0, 0, 2, 0), (0, 1, 2, 4, 1),
                                                      (1, 0, 4, 6, 2), (1, 1, 6, 8, 2)])
        self.assertNotIn("가", json.dumps(result, ensure_ascii=False))
        self.assertNotIn("qc/korean_word_spans.py", detectors.SCORING_SOURCES)

    def test_shared_loss_needs_every_path_in_both_recognizers(self):
        tied = spans.localize("가 가 나", 1., readings("가 나"))["observations"]
        self.assertEqual(tied["unmatched"], [])
        self.assertEqual(tied["words"][0]["bounds"], [[0, 1], [0, 1]])
        self.assertEqual(tied["words"][1]["matched"], 0)
        disagree = spans.localize("가 나 다", 1., readings("가 라 다", "가 다"))["observations"]
        self.assertEqual(disagree["unmatched"], [1])
        self.assertEqual(disagree["substituted"], [])
        self.assertEqual(disagree["deleted"], [])
        self.assertEqual(disagree["words"][1]["bounds"], [[0, 0], [1, 1]])

    def test_not_every_deleted_word_is_part_of_the_suffix(self):
        result = spans.localize("가 나 다 라 마", 3., readings("가 다 바"))["observations"]
        self.assertIn(1, result["deleted"])
        self.assertEqual(result["suffix"], 0)
        exact = spans.localize("가나\t…  다라.", 3., readings("가 나다 라"))["observations"]
        self.assertEqual([r["matched"] for r in exact["words"]], [2, 2])
        self.assertEqual(exact["unmatched"], [])

    def test_missing_truncated_or_invalid_recognition_is_not_a_deletion(self):
        cut = readings("가")
        cut["asrB"]["truncated"] = True
        for raw in (None, {}, cut, readings("가", ""), readings("가", "나" * 4097)):
            self.assertIsNone(spans.localize("가 나", 1., raw)["observations"])
        for seconds in (0, float("inf"), True):
            with self.assertRaises(ValueError):
                spans.localize("가", seconds, readings("가"))
        with self.assertRaises(ValueError):
            spans.localize("…!", 1., readings("가"))

    def test_fragments_must_reconstruct_the_sentence_phones(self):
        text = "가, 나 다."
        cache = {text: list("abcd"), "가,": ["a"], "나 다.": list("bcd"), "가, 나": list("abc"), "다.": ["d"]}
        self.assertEqual(spans.phone_cuts(text, cache.get), [0, 1, 3, 4])
        cache["나 다."] = list("xcd")
        self.assertEqual(spans.phone_cuts(text, cache.get), [0, None, 3, 4])
        cache.pop("다.")
        self.assertEqual(spans.phone_cuts(text, cache.get), [0, None, None, 4])
        cache.pop(text)
        self.assertEqual(spans.phone_cuts(text, cache.get), [None] * 4)

    def test_incompatible_boundary_order_withholds_the_entire_mapping(self):
        cache = {"가 나 다": list("abc"), "가": list("ab"), "나 다": ["c"], "가 나": ["a"], "다": list("bc")}
        self.assertEqual(spans.phone_cuts("가 나 다", cache.get), [None] * 4)

    def test_prefix_ties_and_full_distances_against_independent_edit_distance(self):
        for words in ([["가"], ["나"]], [list("ab"), ["c"], list("bc")]):
            for n in range(1, 5):
                for case in product("abc", repeat=n):
                    seen = list(case)
                    costs = [screen.edit_distance(sum(words[:i], []), seen) for i in range(len(words) + 1)]
                    actual = spans.prefix_costs(words, seen)
                    self.assertTrue(actual["neverGates"])
                    self.assertEqual(actual["all"], costs)
                    self.assertEqual(actual["best"], [i for i, c in enumerate(costs) if c == min(costs)])
                    self.assertEqual(actual["delta"], costs[-1] - min(costs))
        with self.assertRaises(ValueError):
            spans.prefix_costs([["a"]], [])
        with self.assertRaises(ValueError):
            spans.prefix_costs([["a"] * 1001], ["x"] * (tc.MAX_CELLS // 1000))
