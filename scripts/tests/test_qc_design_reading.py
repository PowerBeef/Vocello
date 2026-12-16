"""Japanese Design controls use the same text and seed, with a separate voice-distance check."""
from __future__ import annotations

import copy
import unittest

import quality_screen as screen
from qc import design_reading as study, store
from qc.review_contract import MultimodalError


def fixture():
    rule = {"name": "example", "seedSet": 1, "noiseSeedSet": 2, "version": 1}
    return {"rule": rule, "draws": [
        dict(id=str(i), text=str(i), language="japanese", hint="japanese", mode="design", pair=str(i),
             seed=screen.take_seed(rule, 1, str(i)), cell="design", stage="voices", brief=str(i % 2))
        for i in range(12)]}


def results():
    groups = {"repeat": {}}
    for arm in ("original", "alternate", "label", "label-alternate"):
        n = {"original": 4, "alternate": 5}.get(arm, 9)
        row = {"long": False, "words": "dualExact", "kana": "bothExact"}
        groups[arm] = {"rows": {k: row.copy() if k < n else dict(row, words="dualEdited", kana="oneExact")
                                for k in range(12)},
                       "runs": {"voices": {"run": arm}},
                       "summary": {"design": {"words": {"dualExact": n}, "kana": {"bothExact": n},
                                              "measured": 12, "language": {"expected": 12},
                                              "edit": dict.fromkeys(("asrA", "asrB"), 1 - n / 12)}}}
    return groups


class DesignStudyTests(unittest.TestCase):
    def test_only_voice_label_and_seed_can_vary(self):
        plan = fixture()
        saved = copy.deepcopy(plan)
        original, repeat, other, first, second = [study.requests(plan, arm) for arm in study.ARMS]
        self.assertEqual(original, repeat)
        self.assertEqual(plan, saved)
        for a, b, c, d in zip(original, other, first, second, strict=True):
            self.assertNotEqual(a["seed"], b["seed"])
            self.assertNotEqual(c["brief"], a["brief"])
            self.assertEqual(c, dict(a, brief=c["brief"]))
            self.assertEqual(d, dict(b, brief=c["brief"]))
        for bad in ({"mode": "clone"}, {"language": "other"}, {"seed": -1}, {"text": "3"}):
            changed = copy.deepcopy(plan)
            changed["draws"][0].update(bad)
            with self.assertRaises(MultimodalError):
                study.requests(changed, "label")

    def test_voice_changes_and_missing_evidence_block_results(self):
        hashes = {k: {"x": "a"} for k in study.ARMS}
        hashes["label"]["x"] = "b"
        vectors = {"a": [1, 0], "b": [0, 1]}
        distances = study.drift(vectors, hashes)
        self.assertEqual(distances, {"matched": 1, "label": 1., "labelAlternate": 0., "betweenSeeds": 0.})
        arms = results()
        both = dict.fromkeys(("primary", "second"), distances)
        self.assertEqual(study.assess(arms, {}, .02)["stop"], ["incomplete"])
        self.assertEqual(study.assess(arms, both, .02)["stop"], ["incomplete"])
        distances["matched"] = 12
        self.assertEqual(study.assess(arms, both, .02)["stop"], ["voice"])
        distances["label"] = 0.
        self.assertEqual(study.assess(arms, both, .02)["stop"], [])
        arms["alternate"]["summary"]["design"]["measured"] -= 1
        del arms["alternate"]["rows"][1]
        comparison = study.assess(arms, both, .02)
        self.assertEqual(comparison["stop"], ["incomplete"])
        self.assertEqual(comparison["paired"]["label-alternate"]["matched"], 11)
        self.assertEqual(comparison["paired"]["label-alternate"]["additionalDeliveries"], 1)

    def test_reading_comparison_excludes_refusals_and_unassessed_texts_from_both_means(self):
        plan = fixture()
        arms = results()
        for d in plan["draws"]:
            d["profile"] = int(d["id"]) % 2
        for name in study.ARMS:
            if name == "repeat":
                continue
            rows = arms[name]["rows"]
            for i, row in rows.items():
                row.update(script=store.sha256_text(str(i)), errors={"asrA": 0., "asrB": 0.},
                           controlsExact=0, controlsKana=2)
            arms[name]["rows"] = {str(k): v for k, v in rows.items()}
        del arms["alternate"]["rows"]["9"]
        arms["alternate"]["rows"]["10"]["errors"] = {}
        arms["label-alternate"]["rows"]["9"]["errors"]["asrA"] = 1.
        arms["label-alternate"]["rows"]["10"]["errors"]["asrA"] = 1.
        arms["label-alternate"]["rows"]["11"].update(errors={"asrA": .5, "asrB": 0.}, kana="unavailable")
        before = copy.deepcopy(arms)
        detail = study.paired_readings(plan, arms)
        self.assertEqual(arms, before)
        self.assertEqual(detail["measuredAllFour"], 10)
        self.assertEqual(detail["edits"]["label"]["matched"], 12)
        change = detail["edits"]["label-alternate"]
        self.assertEqual(change["matched"], 10)
        self.assertEqual(change["means"]["label-alternate"]["asrA"], .05)
        self.assertEqual(detail["neverExact"], [{"position": 12, "profile": 1, "recordedExact": 0,
                                                "recordedKana": 2, "designKana": 0, "unavailableKana": 1}])
        arms["alternate"]["rows"] = {}
        empty = study.paired_readings(plan, arms)
        self.assertEqual(empty["edits"]["label-alternate"], {"matched": 0, "means": {}})
        self.assertEqual(empty["neverExact"], [])
        arms["original"]["rows"]["0"]["script"] = "different"
        with self.assertRaises(MultimodalError):
            study.paired_readings(plan, arms)

    def test_distances_compare_the_same_texts_across_all_four_sets(self):
        hashes = {k: {"a": "x", "b": "x"} for k in study.ARMS if k != "repeat"}
        del hashes["alternate"]["b"]
        hashes["label"]["b"] = "y"
        drift = study.drift({"x": [0, 1], "y": [1, 0]}, hashes)
        self.assertEqual(drift["matched"], 1)
        self.assertEqual(drift["label"], 0.)

    def test_either_seed_can_reject_a_candidate(self):
        arms = results()
        zero = {"label": 0., "labelAlternate": 0., "betweenSeeds": 0., "matched": 12}
        bank = dict.fromkeys(("primary", "second"), zero)
        arms["label-alternate"]["rows"][0].update(words="dualSevere", long=True)
        arms["label-alternate"]["summary"]["design"]["edit"]["asrB"] = 1
        arms["label"]["rows"] = arms["alternate"]["rows"]
        report = study.assess(arms, bank, .02)
        self.assertTrue(report["neverGates"])
        self.assertEqual(report["stop"], ["edit", "kana", "safety", "words"])
        self.assertEqual(report["paired"]["label-alternate"]["newSevere"], 1)
        self.assertEqual(report["paired"]["label"]["words"], {"gain": 1, "loss": 0})
