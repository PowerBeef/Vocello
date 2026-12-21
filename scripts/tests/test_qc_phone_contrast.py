"""Synthetic phone tracks, with no model weights or ASR calls."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import phone_contrast as pc  # noqa: E402


def reading(seq: str, optional=()) -> dict:
    return {"phones": list(seq), "words": [{"phones": list(seq), "optional": list(optional)}]}


def track(seq: str) -> dict:
    return {"frameSeconds": 0.02, "frames": 50, "phones": [
        {"phone": p, "start": i / 10, "end": (i + 1) / 10} for i, p in enumerate(seq)
    ]}


class PhoneContrastTests(unittest.TestCase):
    def setUp(self):
        self.data = {"g2p": reading("ata"), "phones": track("ata"), "phonesB": track("ata")}
        self.distance = patch.object(pc.phones, "default_distance",
                                     return_value=(lambda a, b: float(a != b), "panphon"))
        self.distance.start()
        self.addCleanup(self.distance.stop)

    def compare(self, other):
        return pc.contrast("german", 1., self.data, other, Path("."))

    def test_target_alternative_and_disagreement(self):
        other = reading("ada")
        self.assertEqual(self.compare(other), {"neverGates": True, "equivalent": False,
                                              "direction": "target", "deltas": [1., 1.]})
        self.data["phonesB"] = track("ada")
        self.assertEqual(self.compare(other)["direction"], "inconclusive")
        self.data["phones"] = track("ada")
        self.assertEqual(self.compare(other)["direction"], "alternative")
        self.assertEqual(self.compare(other)["deltas"], [-1., -1.])

    def test_homophones_optional_phones_and_ties(self):
        self.assertEqual(self.compare(reading("ata"))["direction"], "equivalent")
        self.assertEqual(self.compare(reading("ata", [1]))["direction"], "inconclusive")
        self.assertEqual(self.compare(reading("anta", [1]))["deltas"], [0., 0.])
        self.assertEqual(self.compare(reading("anta"))["deltas"], [1., 1.])
        self.data["phonesB"] = track("aka")
        self.assertEqual(self.compare(reading("ada"))["direction"], "inconclusive")

    def test_withhold_incomplete_tracks_and_distance_fallback(self):
        with patch.object(pc.phones, "default_distance", return_value=(None, "coarse")):
            self.assertIsNone(self.compare(reading("aka"))["direction"])
        for corrupt in [{}, {"phones": []}, {"truncated": True}, {"frames": 30}]:
            self.data["phonesB"] = {**track("ata"), **corrupt} if corrupt else {}
            self.assertIsNone(self.compare(reading("aka"))["deltas"])

    def test_rounding_each_operation_cannot_break_a_tie(self):
        self.data.update(g2p=reading("ab"), phones=track("xx"), phonesB=track("xx"))
        weights = {"a": .33334, "b": .33334, "d": .33336, "k": .33332}
        with patch.object(pc.phones, "default_distance",
                          return_value=(lambda a, b: weights[a], "panphon")):
            self.assertEqual(self.compare(reading("dk"))["direction"], "inconclusive")

    def test_invalid_site_and_budget(self):
        for invalid in [reading("ata", [3]), reading("t", [0]),
                        {"phones": ["a"], "words": [{"phones": ["t"]}]}]:
            with self.assertRaises(ValueError):
                self.compare(invalid)
        with patch.object(pc.text_coverage, "MAX_CELLS", 8):
            self.assertIsNone(self.compare(reading("ada"))["direction"])
        with self.assertRaises(ValueError):
            pc.contrast("german", float("nan"), self.data, reading("ata"), Path("."))

    def site(self, index):
        return pc.site_operations("german", 1., self.data, index, Path("."))

    def test_lower_whole_cost_after_removal_need_not_mean_a_missing_phone(self):
        # Matching k after dropping a costs 1. Dropping k from the *hypothesis*
        # lets a replace k for less. Both tracks nevertheless match k exactly.
        self.data.update(g2p=reading("ak"), phones=track("k"), phonesB=track("k"))
        with patch.object(pc.phones, "default_distance",
                          return_value=(lambda a, b: .3 * (a != b), "panphon")):
            self.assertEqual(self.compare(reading("a"))["direction"], "alternative")
            self.assertEqual(self.site(1), {"neverGates": True, "operations": {
                "phones": ["match"], "phonesB": ["match"]}})

    def test_one_track_can_substitute_while_the_other_deletes(self):
        self.data.update(g2p=reading("aka"), phones=track("aa"), phonesB=track("ata"))
        self.assertEqual(self.site(1)["operations"], {"phones": ["delete"], "phonesB": ["sub"]})
        self.data.update(g2p=reading("akk"), phones=track("ak"), phonesB=track("akk"))
        for index in (1, 2):
            self.assertEqual(self.site(index)["operations"],
                             {"phones": ["match", "delete"], "phonesB": ["match"]})

    def test_site_preserves_optional_neighbors_and_withholds_incomplete_evidence(self):
        self.data.update(g2p=reading("akk", [1]), phones=track("ak"), phonesB=track("ak"))
        self.assertEqual(self.site(2)["operations"], {"phones": ["match"], "phonesB": ["match"]})
        for index in (-1, True, 1, 3):
            with self.assertRaises(ValueError):
                self.site(index)
        with patch.object(pc.phones, "default_distance", return_value=(None, "coarse")):
            self.assertIsNone(self.site(2)["operations"])
        with patch.object(pc.text_coverage, "MAX_CELLS", 5):
            self.assertIsNone(self.site(2)["operations"])
        self.data["phonesB"]["truncated"] = True
        self.assertIsNone(self.site(2)["operations"])

    def test_all_optimal_site_operations_against_exhaustive_short_paths(self):
        # Enumerate all edits, including insertions at either edge. Use non-unit
        # substitutions and free optional deletions to distinguish weighted paths.
        def distance(a, b):
            return 0. if a == b else .5

        for word in ("a", "aa", "ak", "aka", "akk"):
            for heard in ("a", "k", "ka", "ak", "kk", "kak"):
                for optional in ([False] * len(word), [i == 0 for i in range(len(word))]):
                    def paths(i, j):
                        if i == len(word):
                            yield len(heard) - j, []
                            return
                        for cost, ops in paths(i + 1, j):
                            yield cost + int(not optional[i]), ["delete", *ops]
                        if j < len(heard):
                            for cost, ops in paths(i, j + 1):
                                yield cost + 1, ops
                            for cost, ops in paths(i + 1, j + 1):
                                yield (cost + distance(word[i], heard[j]),
                                       ["match" if word[i] == heard[j] else "sub", *ops])

                    candidates = list(paths(0, 0))
                    best = min(cost for cost, _ in candidates)
                    for index, skip in enumerate(optional):
                        if skip:
                            continue
                        expected = {ops[index] for cost, ops in candidates if cost == best}
                        found = pc._site_operations(list(word), optional, list(heard), index, distance)
                        self.assertEqual(set(found), expected, (word, heard, index, optional))
