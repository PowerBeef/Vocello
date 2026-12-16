"""Check the local edit witnesses against complete sets of shortest paths, including ties."""
import itertools
import unittest

from qc import text_coverage as tc, word_locations as loc


def _paths(target, heard):
    """Brute force for short strings. No predecessor matrix or tie-breaking."""
    found = []

    def step(i, j, edits, units, extras):
        if i == len(target) and j == len(heard):
            found.append((edits, units, extras))
            return
        if i < len(target) and j < len(heard):
            same = target[i] == heard[j]
            step(i + 1, j + 1, edits + int(not same), units + [None if same else (heard[j],)], extras)
        if i < len(target):
            step(i + 1, j, edits + 1, units + [()], extras)
        if j < len(heard):
            step(i, j + 1, edits + 1, units, {**extras, i: extras.get(i, ()) + (j,)})

    step(0, 0, 0, [], {})
    best = min(p[0] for p in found)
    return [p for p in found if p[0] == best]


class WordLocationTests(unittest.TestCase):
    def test_alignments_match_all_exhaustive_two_symbol_cases(self):
        strings = [list(x) for n in range(1, 4) for x in itertools.product("ab", repeat=n)]
        for a, b in itertools.product(strings, repeat=2):
            best = _paths(a, b)
            alignment = tc.Alignment(a, b)
            for i in range(len(a)):
                edits = {p[1][i] for p in best}
                self.assertEqual(loc._single(alignment, b, i), edits.pop() if len(edits) == 1 else None)
            for cut in range(len(a) + 1):
                windows = {p[2].get(cut, ()) for p in best}
                indices = windows.pop() if len(windows) == 1 else ()
                self.assertEqual(loc._extra(alignment, b, cut), tuple(b[j] for j in indices) or None)

    def test_identical_localized_difference_is_distinct_from_disagreement(self):
        mismatch = loc._locations(list("abc"), [list("axc"), list("ayc")], .1)
        assert mismatch is not None
        self.assertTrue(loc._hit(mismatch, "mismatch", (1, 1)))
        self.assertFalse(loc._hit(mismatch, "sameEdit"))
        missing = loc._locations(list("abcccde"), [list("accce")] * 2, 0.)
        assert missing is not None
        self.assertTrue(loc._hit(missing, "sameEdit"))
        self.assertFalse(loc._hit(missing, "soundAlsoDiffers"))
        self.assertFalse(loc._hit(missing, "phrase"))
        self.assertEqual(missing["missing"], [1, 5])
        self.assertNotIn("abc", str(mismatch))

    def test_ambiguous_repetitions_missing_scores_and_insertion_boundaries(self):
        repeated = loc._locations(list("aab"), [list("ab")] * 2, .1)
        assert repeated is not None
        self.assertFalse(loc._hit(repeated, "mismatch"))
        self.assertIsNone(loc._locations(list("a"), [[]] * 2, None))
        self.assertIsNone(loc._locations(list("a"), [list("xy")], None))
        extra = loc._locations(list("ab"), [list("xabzz")] * 2, None)
        assert extra is not None
        self.assertEqual(extra["extras"], {"0": 1, "2": 2})
        self.assertTrue(loc._hit(extra, "phrase", (2, 0)))
        self.assertFalse(loc._hit(extra, "phrase", (0, 0)))
        self.assertFalse(loc._hit(extra, "sameEdit", (0, 2)))
        self.assertIsNone(loc._hit(extra, "soundAlsoDiffers"))
        self.assertEqual(loc._original([extra, None])["views"]["soundAlsoDiffers"]["supported"], 0)

    def test_exclusions_and_first_attempts_survive_subgroup_filters(self):
        clean = loc._locations(list("ab"), [list("ab")] * 2, 0.)
        changed = loc._locations(list("aX"), [list("ab")] * 2, .3)
        rows = [{"tests": {"original": original, "substitution": new}, "spans": {"substitution": [1, 1]}}
                for original, new in [(clean, changed), (changed, clean), (clean, None), (None, changed)]]
        result = loc._challenged(rows, "substitution")
        self.assertEqual((result["planned"], result["aligned"]), (4, 2))
        self.assertEqual(result["views"]["sameEdit"], {"exact": 1, "locatedWhenExact": 1, "supported": 2,
                                                       "cleanPairs": 1, "located": 1, "newFlags": 1})

    def test_common_denominator_keeps_mixed_baseline_and_counts_both_transitions(self):
        def read(s, whole, sound):
            entry = loc._locations(list(s), [list("abc")] * 2, sound)
            assert entry
            return {**entry, "whole": whole}

        exact = read("abc", "quiet", 0.)
        off_site = read("xbc", "alarm", .4)
        wanted = read("axc", "quiet", .2)
        rows = [{"tests": {"original": a, "substitution": b}, "spans": {"substitution": [1, 1]}}
                for a, b in ((exact, wanted), (off_site, wanted), (wanted, off_site), (exact, None),
                             (exact, read("axc", "quiet", None)), (wanted, read("axy", "unavailable", .4)))]
        x = loc._same_cases(rows, "substitution")
        self.assertEqual((x["planned"], x["all"]["n"], x["exact"]["n"], x["inexact"]["n"]), (6, 3, 1, 2))
        self.assertEqual(x["all"]["views"]["whole"],
                         {"quietBoth": 1, "both": 0, "appeared": 1, "disappeared": 1, "located": None})
        self.assertEqual(x["inexact"]["views"]["sameEdit"]["located"], 1)
        self.assertEqual(x["inexact"]["views"]["sameEdit"]["both"], 2)
        self.assertEqual(x["all"]["views"]["sameEdit"]["appeared"], 1)
