"""A factorial Design comparison must preserve wording and expose order effects."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import combined_design as panel, review_reserve, store, voice_plan  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


def fixture() -> dict:
    def reading(pitch, pace, order):
        v = {"available": True, "elapsedRate": 4. + pace}
        return {"outcome": "generated", "content": "dualExact", "registerST": 3 * pitch + .25 * order,
                "seconds": 10. if pace == 0 else 8., "packing": {"phones": v, "phonesB": v}}
    return {k: reading(*k) for k in panel.KEYS}


class CombinedDesignTests(unittest.TestCase):
    def test_direction_on_every_edge_with_both_decoders(self):
        group = fixture()
        table = panel._combined([group], True)
        self.assertEqual((table["complete"], table["towardAll"], table["aboveOrderAll"]), (1, 1, 1))
        self.assertEqual(table["orderToward"], 2)
        self.assertEqual(table["pitch"]["medianSTorPercent"], 3.)
        self.assertEqual(table["pace"]["medianSTorPercent"], 25.)
        self.assertEqual(table["pace"]["fasterAndDenser"], 4)
        group[1, 1, 0]["packing"]["phonesB"] = {"available": False}
        self.assertEqual(panel._combined([group], True)["pace"]["densityPairs"], 3)

    def test_order_changes_may_exceed_correct_signals_or_reverse_a_corner(self):
        group = fixture()
        for (p, s, o), sample in group.items():
            sample["registerST"] += 4 * o
        summary = panel._combined([group], True)
        self.assertEqual((summary["aboveOrderAll"], summary["towardAll"]), (0, 1))
        group[1, 0, 1]["registerST"] = 2
        summary = panel._combined([group], True)
        self.assertEqual(summary["orderToward"], 1)
        self.assertEqual(summary["towardAll"], 0)
        self.assertEqual(summary["pitch"]["toward"], 3)

    def test_losses_unavailable_and_refused_keep_separate_denominators(self):
        group = fixture()
        group[0, 0, 0]["content"] = "dualEdited"
        self.assertEqual(panel._combined([group], False)["complete"], 1)
        self.assertEqual(panel._combined([group], True)["complete"], 0)
        self.assertEqual(panel._combined([group], True)["pitch"]["paired"], 3)
        group[0, 0, 1] = {"outcome": "refused"}
        self.assertEqual(panel._combined([group], False)["orderAvailable"], 1)
        self.assertEqual(panel._combined([group], True)["orderAvailable"], 0)
        del group[1, 0, 1]["registerST"]
        self.assertEqual(panel._combined([group], True)["pitch"]["paired"], 2)
        group.pop((0, 0, 1))
        with self.assertRaises(MultimodalError):
            panel._combined([group], False)

    def test_inputs_separate_order_from_instructions(self):
        book = {"traits": {"pitch": ["A", "B"], "pace": ["C", "D"]}, "frames": {"design": "{}"}}
        draws = [r for lang in voice_plan.LANGUAGES for i in range(2)
                 for r in panel._group({"language": lang, "script": [i], "text": str(i)}, i, book)]
        self.assertEqual(len({r["id"] for r in draws}), 160)
        self.assertEqual(len({r["seed"] for r in draws}), 20)
        self.assertEqual(len({r["brief"] for r in draws}), 8)
        outcomes = {r["id"]: {"outcome": "generated", "result": {
            "finalModelLanguage": r["language"], "conditioningMode": "voice_design",
            "targetTextDigest": store.sha256_text(r["text"]), "deliveryInstructionDigest": store.sha256_text(r["brief"])}}
                    for r in draws}
        self.assertEqual(panel.bind(draws, outcomes)["verifiedInputs"], 160)
        outcomes[draws[0]["id"]] = outcomes[draws[1]["id"]]
        with self.assertRaises(MultimodalError):
            panel.bind(draws, outcomes)

    def test_scripts_skip_used_reserved_numbers_and_non_calibration(self):
        good = [chr(97 + i) * 8 for i in range(5)]
        pool = [{"id": j, "length": j, "language": "english", "split": "calibration", "text": t,
                 "textSHA256": store.sha256_text(t)} for j, t in enumerate([*good, "X", "Y", "Z1", "W"])]
        pool[-1]["split"] = "confirmation"
        blocked = {review_reserve._compact("Y", "english")}
        rows = panel._passages(pool, {5}, blocked, "english")
        self.assertEqual({r["text"] for r in rows}, {good[1], good[3]})
        with self.assertRaises(MultimodalError):
            panel._passages(pool, {0, 1, 5}, blocked, "english")
