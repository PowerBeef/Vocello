"""Location checks must retain tied paths, missing material and the original references."""
from itertools import product
from pathlib import Path
import tempfile
import unittest

from qc import clone_positions as positions, crossed_clone, store
from qc.review_contract import MultimodalError


def brute(x, y):
    def align(a, b):
        if not a:
            yield len(b), []
        else:
            for cost, mapping in align(a[1:], b):
                yield 1 + cost, [None] + mapping
            if b:
                for cost, mapping in align(a, b[1:]):
                    yield 1 + cost, mapping
                for cost, mapping in align(a[1:], b[1:]):
                    yield int(a[0] != b[0]) + cost, [b[0]] + mapping
    trials = list(align(x, y))
    best = min(d for d, _ in trials)
    return [set(p) for p in zip(*(v for c, v in trials if c == best), strict=True)]


class PositionTests(unittest.TestCase):
    def test_all_tied_paths_match_full_enumeration(self):
        strings = [list(v) for n in (1, 2, 3) for v in product("ab", repeat=n)]
        for x, y in product(strings, repeat=2):
            self.assertEqual(positions.possible(x, y), brute(x, y), (x, y))

    def test_joint_deletion_requires_both_and_no_matching_path(self):
        self.assertEqual(positions.joint(list("aab"), [list("ab"), list("ab")]),
                         ["uncertain", "uncertain", "match"])
        self.assertEqual(positions.joint(list("abc"), [list("ac"), list("ac")]),
                         ["match", "deletion", "match"])
        self.assertEqual(positions.joint(list("abc"), [list("axc"), list("axc")]),
                         ["match", "replacement", "match"])
        self.assertEqual(positions.joint(list("abc"), [list("axc"), list("ayc")]),
                         ["match", "other", "match"])
        self.assertEqual(positions.joint(["a"], [[], ["a"]]), ["missing"])
        self.assertEqual(positions.transition("match", "deletion"), "lost-deletion")
        self.assertEqual(positions.transition("match", "uncertain"), "uncertain")
        self.assertEqual(positions.transition("replacement", "match"), "gained-replacement")
        self.assertEqual(positions.transition("missing", "match"), "missing")

    def test_recurrence_is_not_determined_by_one_profile_or_the_old_recordings(self):
        rows = []
        for i in range(8):
            cohort = "repeated" if i < 4 else "english" if i < 6 else "korean"
            changed = [i in (0, 1, 4, 5, 6), i in (0, 2, 5, 6, 7), i in (0, 4, 5, 6, 7)]
            rows.append({"group": cohort, "profile": i % 2, "anchor": i, "script": "p",
                         "words": ["lost-other" if c else "retained" for c in changed]})
        tally = positions.recurrence(rows, "words")
        self.assertEqual(tally["positions"], 3)
        self.assertEqual(tally["lost"], 1)
        self.assertEqual(tally["lostBoth_english"], 1)
        self.assertEqual(tally["lostAny_korean"], 1)
        self.assertEqual(tally["lostBoth_korean"], 0)
        rows[3]["anchor"] = 0
        with self.assertRaises(MultimodalError):
            positions.recurrence(rows, "words")

    def test_controls_require_separate_sessions_and_completed_generation(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp).resolve())
            for step, other, hint in (("score", "new", None), ("report", "crossed", None),
                                      ("report", "new", "hint"), ("report", None, None)):
                with self.assertRaises(MultimodalError):
                    crossed_clone.analyze(layout, "source", "follow", "short", step, stage="reuse",
                                          repeat_of="crossed", language_session=hint,
                                          position_session=other, record_positions=True)
