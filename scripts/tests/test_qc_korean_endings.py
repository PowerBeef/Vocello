"""Known synthetic transcripts for the offline Korean ending comparison."""
import unittest

from qc import detectors, korean_endings as review, text_coverage as tc
from qc.review_contract import MultimodalError


class EndingsTests(unittest.TestCase):
    def test_one_pass_matches_independent_full_realignments(self):
        for left, right in (("", ""), ("ab", "bbab"), ("", "abc"), ("aa", "")):
            parts = [list(x) for x in ("ab", "bbc", "cd", "ba")]
            for heard in ("abcdef", "bbbb", "ab", "abcabbc", "abcabc", "abbbc", "zzzzzz"):
                expected = [tc.Alignment(list(left) + sum(parts[:k], []) + list(right), list(heard)).distance
                            for k in range(len(parts), 0, -1)]
                self.assertEqual(review._costs(list(left), parts, list(right), list(heard)), expected)

    def test_later_section_is_never_dropped_or_credited_to_the_first(self):
        parts = [["가"], ["나"], ["다"]]
        joined = review._costs([], parts, list("라마"), list("가라마"))
        isolated = review._costs([], parts, [], ["가"])
        self.assertEqual(joined, [2, 1, 0])
        self.assertEqual(review._summarize([joined, isolated] * 2),
                         {"status": "review", "minimumMargin": 1, "trailingSentences": 2, "minimumEditReduction": 2})

    def test_consensus_requires_unique_minimum_in_all_four_views(self):
        full = [[1, 2, 4]] * 4
        self.assertEqual(review._summarize(full)["status"], "full")
        self.assertEqual(review._summarize(full[:3] + [[1, 1, 4]]), {"status": "tie"})
        self.assertEqual(review._summarize(full[:3] + [[1, 0, 4]]), {"status": "disagreement"})
        self.assertEqual(review._summarize([[7]] * 4), {"status": "noAlternative"})
        with self.assertRaises(MultimodalError):
            review._summarize(full[:3])

    def test_invalid_or_unbounded_measurements_never_pass(self):
        for sentences, heard in (([[]], ["a"]), ([["a"]], []), ([["a"] * 1100], ["a"] * 1100)):
            with self.assertRaises(MultimodalError):
                review._costs([], sentences, [], heard)
        self.assertNotIn("qc/korean_endings.py", detectors.SCORING_SOURCES)
