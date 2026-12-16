"""The four readings share audio. Test alignment against independently rescored full strings."""
import itertools
import unittest
from unittest.mock import Mock

import quality_screen
from qc import korean_omissions as study, long_phones
from qc.review_contract import MultimodalError


class OmissionTests(unittest.TestCase):
    def test_every_boundary_realigns_with_repeated_symbols(self):
        target = [list(w) for w in ("ba", "a", "aab")]
        rivals = [list(w) for w in ("bb", "ba", "aba")]
        for count in range(1, 7):
            for seq in itertools.product("ab", repeat=count):
                heard = list(seq)
                result = study.contrasts(target, rivals, heard)
                assert result is not None
                for i, item in enumerate(result):
                    prefix = sum(target[:i], [])
                    suffix = sum(target[i + 1:], [])
                    for label, replacement in (("full", target[i]), ("drop", []), ("replace", rivals[i]),
                                               ("insert", rivals[i] + target[i])):
                        self.assertEqual(item[label], quality_screen.edit_distance(prefix + replacement + suffix, heard))

    def test_empty_oversized_or_unmatched_inputs_do_not_vote(self):
        for a, b, c in [([[]], [["u"]], ["a"]), ([["a"]], [["u"]], []), ([["a"]], [["u"]], ["a"] * 4097)]:
            self.assertIsNone(study.contrasts(a, b, c))
        with self.assertRaises(MultimodalError):
            study.contrasts([["a"]], [], ["a"])

    def test_complete_sentences_and_rivals_from_different_projects(self):
        self.assertEqual(study._parts("가. 나?! 다"), ["가.", "나?!", "다"])
        sequences = {"a": ["a"], "b": ["a"], "c": ["c", "d"], "d": ["d", "d", "d"]}
        result = study._choose(sequences, [["a"], ["b", "c"], ["a"], ["d"]])
        self.assertEqual(result[0, "a"], "c")
        self.assertEqual(result[0, "a"], result[2, "a"])
        with self.assertRaises(MultimodalError):
            study._choose({"a": ["a"], "b": ["a"]}, [["a"], ["b"]])

    def test_shift_against_same_script_excludes_identical_recordings_and_keeps_ties(self):
        def item(alert, wav, costs):
            names = ["window-phones", "window-phonesB", "isolated-phones", "isolated-phonesB"]
            return {"project": 1, "position": "x", "alert": alert, "wav": wav,
                    "tracks": {k: {"full": 5, "drop": c, "replace": 7, "insert": 8, "length": 20}
                               for k, c in zip(names, costs, strict=True)}}
        rows = [item(True, "a", [3] * 4), item(False, "a", [4] * 4), item(False, "b", [6] * 4),
                item(False, "c", [3] * 4), item(False, "d", [2, 4, 5, 6]), item(False, "e", [1] * 4)]
        q = study._same_script(rows)
        self.assertEqual([q[k] for k in ("pairs", "strongerAll", "weakerAll", "equalAll", "mixed")], [4, 1, 1, 1, 1])
        stats = study._counts(rows)
        self.assertEqual(stats["pattern"], {"omit": 4, "keep": 1, "undecided": 1})
        self.assertEqual(stats["tenPercent"], 3)
        self.assertEqual(stats["tieOnDrop"], 1)
        self.assertEqual(stats["rejectInsertion"], 6)
        rows[0]["tracks"]["window-phones"] = None
        self.assertEqual(study._joint(rows[0]), {"pattern": "missing"})

    def test_scoring_requires_parent_replay_and_own_identifier(self):
        for extra, mode, score in ((None, None, True), ("new", None, False),
                                   ("a", "report", False), ("new", "score", False)):
            with self.assertRaises(MultimodalError):
                long_phones.analyze(Mock(), "run", "a", sentences=mode, omission_session=extra,
                                    score_omissions=score)
