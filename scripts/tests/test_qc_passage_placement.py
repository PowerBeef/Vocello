"""Known placements and all optimal substring boundaries. A gap is not necessarily added speech."""
from __future__ import annotations

from itertools import product
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock

import quality_screen as screen
from qc import long_phones, omission_controls as oc, passage_loss, passage_placement as pl, sound_choices, store
from qc.review_contract import MultimodalError
from qc.speech_cache import identity


class PlacementTests(unittest.TestCase):
    def test_bounds_include_every_tie_against_an_exhaustive_search(self):
        lists = [list(s) for size in range(1, 4) for s in product("ab", repeat=size)]
        for part, observed in product(lists, repeat=2):
            choices = [(screen.edit_distance(part, observed[a:b]), a, b)
                       for a in range(len(observed)+1) for b in range(a, len(observed)+1)]
            cost = min(choices)[0]
            lower = min(a for c, a, _ in choices if c == cost)
            upper = max(b for c, _, b in choices if c == cost)
            self.assertEqual(pl.locate([part], observed), [(cost, lower, upper)])

    def test_each_exact_intervention_with_unambiguous_symbols(self):
        group = []
        for i in range(5):
            units = [str(i)] * 6
            group.append({"words": units, "phones": units, "heard": {k: units for k in pl.ROLES}})
        views = {k: pl.trial(group, [group[i] for i in v]) for k, v in oc.ARMS.items()}
        for name, modes in pl._summary([{"views": views}]).items():
            for family, r in modes.items():
                self.assertEqual((r["measured"], r["exact"]), (1, 1), (name, family))
        group[0]["heard"]["phones"] = []
        row = pl.trial(group, group[:4])
        self.assertIsNone(row["phones"])
        self.assertIsNone(row["both"])
        self.assertIsNotNone(row["words"])

    def test_competing_locations_mixed_evidence_and_strict_boundaries(self):
        parts = [list("aaaa"), list("bbbb")]
        tied = pl.signals(parts, list("bbbbaaaabbbb"))
        assert tied
        self.assertEqual((tied["gaps"], tied["swaps"]), ([], []))
        half = pl.signals(parts, list("aaaabb"))
        assert half
        self.assertEqual(half["absent"], [1])
        pair = pl.agree([tied, half])
        assert pair
        self.assertEqual(pair["mixed"], [1])
        self.assertEqual(pair["absent"], [])
        self.assertIsNone(pl.agree([tied, None]))
        for n in range(1, 4):
            r = pl.signals(parts, list("aaaa" + "x"*n + "bbbb"))
            assert r
            self.assertEqual(r["gaps"], [] if n < 2 else [(0, 1)])
        self.assertIsNone(pl.locate(parts, []))
        self.assertIsNone(pl.locate([[]], ["1"]))
        self.assertIsNone(pl.locate([["1"] * 1001], ["1"] * 1000))
        self.assertIsNone(pl.locate([["1"]], ["1"] * 4097))

    def test_replay_binds_both_sequence_and_earlier_measurement(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp).resolve())
            streams = {str(i): ["a"]*4 for i in range(4)}
            cases = [([["a"]*4, ["b"]*4], [], streams)]
            parent = {"sequences": identity(cases), "rows": [{"sentence": 1, "alert": False},
                                                              {"sentence": 2, "alert": True}]}
            args = (layout, "study-1", "abc", parent, cases)
            result = pl.korean(*args, record=True)
            self.assertEqual(result["alerts"]["absent"], 1)
            self.assertTrue(result["neverGates"])
            self.assertEqual(result, pl.korean(*args, record=False))
            with self.assertRaises(MultimodalError):
                pl.korean(*args, record=True)
            parent["other"] = 2
            with self.assertRaises(MultimodalError):
                pl.korean(*args, record=False)
            streams["0"] = ["b"]*4
            with self.assertRaises(MultimodalError):
                pl.korean(*args, record=False)

    def test_new_session_only_on_an_existing_parent(self):
        with self.assertRaises(MultimodalError):
            sound_choices.analyze(Mock(), "x", "y", create=False, placement_session="new")
        with self.assertRaises(MultimodalError):
            sound_choices.analyze(Mock(), "x", "y", create=True, omissions_session="z", placement_session="new")
        with self.assertRaises(MultimodalError):
            passage_loss.analyze(Mock(), "t", "x", "y", "z", fill=False, record_placement=True)
        with self.assertRaises(MultimodalError):
            long_phones.analyze(Mock(), "r", "x", subset_session="z", placement_session="z")
        with self.assertRaises(MultimodalError):
            long_phones.analyze(Mock(), "r", "x", placement_session="z")
