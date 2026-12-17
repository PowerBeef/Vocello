"""No private media or models needed to check the pilot structure."""
from collections import Counter
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import preference_pilot as pilot  # noqa: E402
from qc import preference_evidence as evidence, preference_plan as design, store  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


def panel():
    return design.draws({lang: [f"{lang}-{i}" for i in range(10)] for lang in store.LANGUAGES},
                        {"profiles": ["A", "B"], "traits": {"pitch": ["a", "b"], "pace": ["c", "d"]},
                         "frames": {"custom": "{}", "design": "{}"}})


class PilotTests(unittest.TestCase):
    def test_population_and_counterfactuals(self):
        rows = panel()
        self.assertEqual(panel(), rows)
        self.assertEqual(len(set(r["text"] for r in rows)), 100)
        self.assertEqual(Counter(r["stage"] for r in rows), {"references": 40, "reuse": 170, "voices": 340})
        primary = [r for r in rows if r.get("slot") == 1]
        self.assertEqual(len({r["group"] for r in primary}), 120)
        self.assertEqual(len({r["seed"] for r in primary}), 60)
        contacts = [r for r in rows if r.get("slot") == 0]
        self.assertEqual(len({(r["language"], r["mode"]) for r in contacts}), 30)
        counts = Counter(r["speaker"] for r in primary if r["mode"] == "custom" and r["cell"] == "0")
        self.assertEqual(sorted(counts.values()), [2]*7 + [3]*2)
        for r in primary:
            if r["mode"] == "clone" and r["cross"] and r["language"] == "french":
                self.assertEqual(r["refLanguage"], "korean")
            group = [other for other in rows if other.get("group") == r["group"]]
            self.assertEqual(len({other["seed"] for other in group}), 4)
            self.assertTrue(all({k: v for k, v in other.items() if k not in {"seed", "slot", "id"}} ==
                                {k: v for k, v in r.items() if k not in {"seed", "slot", "id"}} for other in group))

    def test_ineligible_reference_disables_both_routes_and_repeats(self):
        rows = panel()
        good = {"finishReason": "eos", "content": "dualExact", "seconds": 5,
                "rank": {"target": .8, "result": "correct"}}
        scores = {r["id"]: dict(good) for r in rows if r["stage"] == "references"}
        self.assertEqual(len(set(evidence.selections(rows, scores).values())), 20)
        scores["korean-source-1-1"]["rank"] = {"target": .8, "result": "swapped"}
        scores["english-source-0-0"]["content"] = "singleEdited"
        picks = evidence.selections(rows, scores)
        self.assertEqual(sum(v is None for v in picks.values()), 17)
        self.assertIsNone(picks["french-clone-1-1-1"])

    def test_repeat_fail_closed(self):
        rows = panel()
        results = {r["id"]: {"outcome": "generated", "result": {"generationID": r["id"]},
                             "pcm": str(r["seed"])} for r in rows}
        self.assertEqual(pilot.repeat_check(rows, results), {"generated": 30})
        results["french-design-0-0-0"]["pcm"] = "changed"
        with self.assertRaises(MultimodalError):
            pilot.repeat_check(rows, results)

    def test_delivery_requires_matched_words_and_correct_direction(self):
        rows = [r for r in panel() if r.get("slot") == 1 and r["mode"] == "custom"]
        scores = {r["id"]: {"content": "dualExact", "registerST": float(r["cell"])} for r in rows}
        self.assertEqual(evidence.delivery(rows, scores)["custom-pitch"], {"planned": 20, "reverse": 10, "requested": 10})
        scores[rows[0]["id"]]["content"] = "singleEdited"
        self.assertEqual(evidence.delivery(rows, scores)["custom-pitch"]["unavailable"], 1)
