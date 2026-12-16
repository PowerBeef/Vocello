"""Every subset of a tiny script is tractable as an independent check."""
import itertools
import unittest
from unittest.mock import Mock

import quality_screen
from qc import korean_subsets as study, long_phones
from qc.review_contract import MultimodalError


def oracle(text, heard, index, price):
    best = [float("inf"), float("inf")]
    for kept in itertools.product((0, 1), repeat=len(text)):
        reading = [p for j, row in enumerate(text) if kept[j] for p in row]
        drop = sum(len(row) for j, row in enumerate(text) if not kept[j])
        cost = price * drop + study.UNIT * quality_screen.edit_distance(reading, heard)
        which = kept[index]
        best[which] = min(best[which], cost)
    return best[1] - best[0], min(best)


class KoreanSubsetTests(unittest.TestCase):
    def test_all_prices_and_neighbors_match_full_enumeration(self):
        sentences = [list(s) for s in ("a", "ba", "aab", "bb")]
        controls = [list(s) for s in ("ab", "ab", "aaa", "aa")]
        for length in range(1, 5):
            for speech in itertools.product("ab", repeat=length):
                heard = list(speech)
                costs = study.costs(sentences, controls, heard)
                assert costs is not None
                for i, row in enumerate(costs):
                    with_extra = sentences[:i] + [controls[i]] + sentences[i:]
                    for j, price in enumerate(study.PRICES):
                        margin, best = oracle(sentences, heard, i, price)
                        rival, _ = oracle(with_extra, heard, i, price)
                        self.assertEqual([row["target"][j], row["rival"][j], row["best"][j]],
                                         [margin, rival, best])

    def test_runs_of_losses_are_distinct_from_neighboring_retained_sentences(self):
        targets = [list(x) for x in ("aa", "bb", "cc", "dd")]
        out = study.costs(targets, [["x"]] * 4, list("aadd"))
        assert out is not None
        for j, row in enumerate(out):
            expected = "keep" if j in (0, 3) else "omit"
            votes = study.agreement(dict.fromkeys(range(4), row))
            self.assertEqual(votes["target"], [expected] * len(study.PRICES))
            self.assertEqual(votes["rival"], ["omit"] * len(study.PRICES))

    def test_ties_and_incomplete_inputs_cannot_convict_a_sentence(self):
        out = study.costs([["a"], ["a"]], [["b"], ["b"]], ["a"])
        assert out is not None
        for entry in out:
            self.assertFalse(any(entry["target"]))
            scores = dict.fromkeys(range(4), entry)
            self.assertEqual(set(study.agreement(scores)["target"]), {"mixed"})
            self.assertEqual(set(study.agreement({**scores, 1: None})["target"]), {"missing"})
        with self.assertRaises(MultimodalError):
            study.costs([["a"]], [], ["b"])
        for text in ([], ["b"] * 4097):
            self.assertIsNone(study.costs([["a"]], [["b"]], text))

    def test_cannot_start_from_an_unverified_omission_session(self):
        for s, parent, score, record in (("new", None, False, False), ("old", "old", False, True),
                                         ("new", "old", True, False), (None, "old", False, True)):
            with self.assertRaises(MultimodalError):
                long_phones.analyze(Mock(), "run", "orig", sentences="report", omission_session=parent,
                                    score_omissions=score, subset_session=s, record_subsets=record)
