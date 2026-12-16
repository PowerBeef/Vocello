"""Only unambiguous changes may be proposed. No arbitrary alignment or missing view can vote."""
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import review_reserve, word_evidence as probe, word_locations as loc  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class WordEvidenceTests(unittest.TestCase):
    def changes(self, target, a, b):
        pair = [a, b]
        pos = loc._locations(target, pair, None)
        assert pos is not None
        return probe.alternatives(target, pair, pos)

    def test_only_one_position_changes_with_distant_disagreement(self):
        target = list("abcdefg")
        self.assertEqual(self.changes(target, list("axcdefz"), list("axcdefz")),
                         [(1, 1, list("axcdefg")), (6, 1, list("abcdefz"))])
        self.assertEqual(self.changes(target, list("axcdefz"), list("axcdefw")),
                         [(1, 1, list("axcdefg"))])
        self.assertEqual(self.changes(target, list("acdefg"), list("acdefg")), [(1, 1, list("acdefg"))])
        self.assertEqual(self.changes(target, list("pqabcdefg"), list("pqabcdefg")), [(0, 0, list("pqabcdefg"))])
        self.assertEqual(self.changes(target, list("abcdefgz"), list("abcdefgz")), [(7, 0, list("abcdefgz"))])
        self.assertEqual(self.changes(list("aab"), list("ab"), list("ab")), [])
        self.assertEqual(self.changes(list("ab"), list("aab"), list("aab")), [])

    def test_unrelated_agreement_cannot_count_as_the_known_intervention(self):
        row = {"language": "english", "text": "a b c d e"}
        heard = [list("abcdx")] * 2
        cases = {"original": row, "substitution": {"text": "a b y d e"}, "extra": {"text": "a b d e"}}
        base = {k: loc._locations(v["text"].split(), heard, None) for k, v in cases.items()}
        forbidden = {review_reserve._compact("a b c d x", "english")}
        strings, trials = probe._plan((row, heard, cases, base), forbidden)
        self.assertNotIn("a b c d x", {v["text"] for v in strings.values()})
        self.assertIsNone(trials["original"][0][1])
        for k in ("extra", "substitution"):
            self.assertEqual(sorted(p[2] for p in trials[k]), [False, True])

    def test_order_and_complete_direction(self):
        source = {"a": ["a"], "b": ["i"]}
        costs: dict = {role: {"a": (1, 5.), "b": (0, 4.)} for role in ("phones", "phonesB")}
        self.assertTrue(probe._compare("a", "b", source, costs)["both"])
        self.assertFalse(probe._compare("b", "a", source, costs)["both"])
        self.assertIsNone(probe._compare("a", "a", source, costs)["both"])
        costs["phonesB"]["b"] = (0, 5.)
        self.assertFalse(probe._compare("a", "b", source, costs)["both"])
        costs["phonesB"]["b"] = (0, None)
        values = probe._compare("a", "b", source, costs)
        self.assertTrue(values["decoded"])
        self.assertIsNone(values["posterior"])
        self.assertIsNone(values["both"])

    def test_no_support_is_distinct_from_no_edit(self):
        item: dict = {v: True for v in probe.VIEWS}
        rows = [{"tests": {"original": v}} for v in
                ([], [dict(item, position=False)], [dict(item, position=True, both=None, posterior=None)],
                 [dict(item, position=True)])]
        result = probe._counts([*rows, {"tests": {}}], "original")
        self.assertEqual([result[k] for k in ("planned", "aligned", "shared")], [5, 4, 3])
        self.assertEqual(result["views"]["both"], {"signals": 1, "missing": 1, "matched": 1})
        self.assertEqual(result["views"]["sameEdit"], {"signals": 2, "missing": 0, "matched": 1})

    def test_costs_and_missing_evidence(self):
        mat = np.log(np.array([[.1, .8, .1], [.3, .3, .4], [.5, .4, .1]]))
        a = probe._scores(["a"], ["a"], (mat, ["", "a", "i"], [0]))
        b = probe._scores(["i"], ["a"], (mat, ["", "a", "i"], [0]))
        self.assertEqual((a[0], b[0]), (0., 1.))
        assert a[1] is not None and b[1] is not None
        self.assertLess(a[1], b[1])
        self.assertEqual(probe._scores([], ["a"], None), (None, None))
        for options in ({"fill": True}, {"phone_session": "same"}, {"phone_session": "new", "create": True}):
            with self.assertRaises(MultimodalError):
                opts: dict = {"create": False, **options}
                loc.analyze(Mock(), "source", "same", "signals", "wording", "voices", **opts)
