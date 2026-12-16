"""Exact one-position decisions, both directions, independent of ASR spelling."""
import itertools
import unittest

import numpy as np

from qc import sound_choices as s, text_coverage as tc


class SoundChoiceTests(unittest.TestCase):
    def test_counterfactual_realigns_like_independent_full_distances(self):
        strings = [list(t) for n in range(1, 4) for t in itertools.product("xy", repeat=n)]
        for a, b in itertools.product(strings, repeat=2):
            probes = [{"index": i, "other": "x" if v == "y" else "y"} for i, v in enumerate(a)]
            before = tc.Alignment(a, b).distance
            self.assertEqual(int(s._prefix(np.asarray(a), np.asarray(b))[-1, -1]), before)
            changes = [tc.Alignment(a[:i] + [probe["other"]] + a[i + 1:], b).distance - before
                       for i, probe in enumerate(probes)]
            self.assertEqual(s._votes(a, b, probes), changes)
        self.assertIsNone(s._votes(["a"], [], []))
        self.assertIsNone(s._votes(["x"] * 1024, ["x"] * 1024, []))

    def test_opportunities_do_not_look_at_recognitions_or_optional_phones(self):
        symbols = list("pbpbp")
        selection = s._select(symbols, [True, False, False, True, True], "a" * 64)
        probes = [r for r in selection if r["pair"] == "pb"]
        self.assertEqual([r["index"] for r in probes], [2, 1])
        self.assertEqual(s._votes(symbols, symbols, probes), [1, 1])
        self.assertEqual(s._votes(symbols, list("ppbbp"), probes), [-1, -1])
        self.assertEqual(s._select(symbols, [True] * len(symbols), "e" * 64), [])

    def test_weight_each_direction_equally_even_with_ties_or_missing_scores(self):
        def row(side, x, y):
            return {"language": "english", "probes": [{"kind": "voicing", "pair": "pb", "side": side,
                                                       "phones": x, "phonesB": y}]}
        rows = [row(0, 1, 1)] * 50 + [row(1, -1, -1)] * 5 + [row(1, 1, None), row(1, 0, 0),
                                                            row(1, 0, 1), row(1, 1, -1), row(1, 1, 1)]
        result = s._summarize(rows, "joint")
        self.assertEqual(result["balancedCells"], 1)
        self.assertAlmostEqual(result["originalShare"], .55)
        self.assertAlmostEqual(result["alternativeShare"], .25)
        self.assertEqual(result["outcomes"], {"original": 51, "alternative": 5, "tie": 1,
                                              "opposed": 1, "mixed": 1, "missing": 1})
        self.assertIsNone(s._summarize(rows[:-1], "joint")["originalShare"])

    def test_retains_distinct_rhotics_and_both_decoders_can_abstain(self):
        take = {"language": "french", "audioSHA256": "a" * 64}
        readings = {"phones": ["ʁ", "ɹ"]}
        rows = s._extended(take, readings, {"phones": readings})
        choices = [p for p in rows if p["pair"] == "ɹʁ"]
        self.assertEqual(len(choices), 2)
        self.assertTrue(all(r["phones"] == 1 and r["phonesB"] is None for r in choices))
