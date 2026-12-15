"""The speaker comparison keeps adverse outcomes and never selects from synthesized speech."""

import copy
from pathlib import Path
import sys
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import clone_choices as choices  # noqa: E402


def fixture():
    speakers = {}
    for n in range(3):
        def pair(number, seed):
            row = {"ordinal": number, "seedSet": seed, "mode": "fixed", "outcome": "generated", "gross": False,
                   "usable": 2, "rates": [0., 0.], "anchorSimilarity": .7, "wholeSimilarity": .8,
                   "anchorFirst": True, "worst": .5}
            return row, dict(row, anchorSimilarity=.65, worst=.6)
        speakers[n] = {"control": [pair(n, seed) for seed in (40, 41)],
                       "targets": [pair(i, seed) for i in ([n+4] if n != 2 else [6, 7]) for seed in (40, 41)]}
    return speakers


class CloneChoiceTests(unittest.TestCase):
    def test_preference_excludes_anchor_and_abstains_on_disagreement(self):
        row = {"rates": [.1, .1], "usable": 2, "identifiedTarget": [True, True], "truncated": [False, False],
               "edges": "whole", "phones": {k: {"confidentAfter": 0} for k in ("phones", "phonesB")},
               "voicedAfterSeconds": {"pitchA": .1, "pitchB": .1}}
        a = choices._input(dict(row, margin=-1))
        self.assertEqual(a, choices._input(dict(row, margin=1, anchorSimilarity=1)))
        self.assertFalse(choices._prefer(a, a))
        self.assertFalse(choices._prefer(a, choices._input(dict(row, rates=[.0, .11]))))
        self.assertTrue(choices._prefer(a, choices._input(dict(row, rates=[.0, .1]))))
        missing = choices._input(dict(row, usable=1, rates=[None, .0]))
        self.assertTrue(choices._prefer(missing, a))
        self.assertFalse(choices._prefer(a, missing))

    def test_one_mapping_across_seeds_and_controls_keeps_every_attempt(self):
        sample = fixture()
        refused, paired = sample[2]["targets"][-1]
        refused.update(gross=True, outcome="refused")
        for field in ("worst", "anchorSimilarity", "wholeSimilarity", "usable", "rates"):
            del refused[field]
        original, alternate = sample[1]["targets"][0]
        original.update(gross=True, usable=1, rates=[None, .9])
        sample[0]["control"][1][1].update(gross=True, rates=[1., 1.])
        rows = choices._grid(sample, [False, True, True])
        self.assertEqual(len(rows), 8)
        self.assertEqual(rows[0]["targets"]["refused"], 1)
        self.assertEqual(rows[0]["targets"]["gross"], 2)
        self.assertEqual(rows[-1]["control"]["newGross"], 1)
        preferred, = [r for r in rows if r["inputChoice"]]
        self.assertEqual(preferred["targets"]["attempts"], 8)
        self.assertEqual(preferred["targets"]["gross"], 0)
        self.assertEqual(preferred["control"]["gross"], 0)
        self.assertEqual(preferred["targets"]["anchor"]["pairs"], 7)
        self.assertEqual(preferred["targets"]["pairedDual"], 6)
        self.assertEqual(preferred["targets"]["anchor"]["lower"], 5)
        self.assertEqual(preferred["control"]["anchor"]["lower"], 4)
        self.assertEqual(preferred["control"]["worstSupported"]["higher"], 4)

    def test_population_keeps_all_references_separate_from_three_selected(self):
        sources = [{"index": i, "rates": [0., 0.], "usable": 2, "identifiedTarget": [True, True],
                    "truncated": [False, False], "edges": "partial" if i in (1, 2) else "whole",
                    "phones": {k: {"confidentAfter": 0} for k in ("phones", "phonesB")},
                    "voicedAfterSeconds": {"pitchA": .1, "pitchB": .1}} for i in range(1, 49)]
        attempts = [{"reference": i, "seedSet": seed, "ordinal": (i-1)*4+n, "limit": False,
                     "usable": 2, "screenHigh": i == 3 and n == 1, "cross": n == 1}
                    for i in range(1, 49) for seed in (40, 41) for n in (1, 2, 3, 4)]
        attempts[0] = {"reference": 1, "seedSet": 40, "ordinal": 1, "limit": True, "cross": True}
        fixture = {"references": sources, "attempts": attempts}
        groups = choices._population(fixture)
        self.assertEqual([r["references"] for r in groups], [1, 2, 1, 44])
        self.assertEqual([r["gross"] for r in groups], [1, 0, 0, 2])
        self.assertEqual(groups[0]["dual"], 7)
        self.assertEqual(groups[0]["grossWithDual"], 0)
        self.assertEqual(groups[3]["referencesWithGross"], 1)
        attempts.pop()
        with self.assertRaises(ValueError):
            choices._population(fixture)

    def test_reject_reseed_dropped_control_and_duplicate_case(self):
        data = fixture()
        for change in ("reseed", "drop", "duplicate"):
            other = copy.deepcopy(data)
            if change == "reseed":
                other[0]["targets"][0][1]["seedSet"] = 42
            elif change == "drop":
                other[2]["control"].pop()
            else:
                other[2]["control"] = other[0]["control"]
            with self.assertRaises(ValueError):
                choices._grid(other, [False] * 3)
