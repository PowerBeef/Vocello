"""This short diagnosis must never displace the complete study or make a release decision."""
from collections import Counter
import unittest

from qc import store, voice_pairs, voice_plan as full, voice_rotation as brief
from qc.review_contract import MultimodalError


class RotationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = store.Layout().root
        bank = store.read_json(root / "config/audio-qc-script-pool.json")["entries"]
        cls.people = store.read_json(root / "Sources/Resources/qwenvoice_contract.json")["speakers"]["Built-in"]
        accents = {lang: ["0", "1"] for lang in full.LANGUAGES}
        book = {"profiles": ["p0", "p1"], "frames": {"custom": "a{}", "design": "b{}"},
                "traits": {key: (["0", "1"] if key != "accent" else accents) for key in full.TRAITS}}
        primary = [r for lang in full.LANGUAGES for r in full._requests(lang, bank, cls.people, book)]
        full._validate(primary)
        cls.panels = (primary, full._short(primary, bank), full._pitch_panel(primary, bank, book, cls.people))

    people: list[str]
    panels: tuple[list[dict], list[dict], list[dict]]

    @staticmethod
    def accurate():
        return {"outcome": "generated", "content": "dualExact", "finishReason": "eos", "seconds": 4,
                "languageAgreement": "expected"}

    def test_literal_subset_all_rotations_and_retained_problems(self):
        valid = {r["id"]: r for panel in self.panels for r in panel}
        all_ids = set()
        for n in range(1, 10):
            draws = brief.select(*self.panels, self.people, n)
            ids = {r["id"] for r in draws}
            all_ids.update(ids)
            self.assertLessEqual(len(draws), 118)
            self.assertEqual(draws, [valid[r["id"]] for r in draws])
            self.assertTrue(brief.OTHER <= ids)
            self.assertTrue({"italian-ono_anna-neutral", "italian-design-pace-1", "french-ryan-auto",
                             "japanese-clone1-japanese-clone_audio_only",
                             "french-clone0-korean-clone_transcript_backed"} <= ids)
            for lang in full.LANGUAGES:
                self.assertEqual({r["mode"] for r in draws if r["stage"] != "references" and r["language"] == lang},
                                 {"custom", "design", "clone"})
            failures = {r["id"]: {"outcome": "refused"} for r in draws}
            self.assertEqual(voice_pairs.comparisons(draws, failures)["transcript"]["planned"], 14)
            result = brief.summary(draws, failures, n)
            self.assertEqual(len(result["undelivered"]), len(draws))
            self.assertFalse(result["releaseEvidence"])
        self.assertTrue({r["id"] for r in self.panels[0] if r["cell"] in {"0", "1", "instructed"}} <= all_ids)
        for wrong in (True, 0, 10):
            with self.assertRaises(MultimodalError):
                brief.select(*self.panels, self.people, wrong)

    def test_cannot_substitute_reference_or_assume_script_is_correct(self):
        draws = brief.select(*self.panels, self.people, 1)
        scores = {r["id"]: self.accurate() for r in draws if r["stage"] == "references"}
        picked = brief.selections(draws, scores)
        self.assertEqual(Counter(picked.values())["korean-s1-5-ref"], 6)
        self.assertEqual(picked["japanese-clone1-japanese-clone_audio_only"], "japanese-ref1-2-reference")
        for change in ({"outcome": "refused"}, {"seconds": 31}, {"content": "singleEdited"}, {"finishReason": None}):
            updated = scores | {"japanese-ref1-2-reference": self.accurate() | change}
            result = brief.selections(draws, updated)
            self.assertEqual({k for k, value in result.items() if value is None},
                             {"japanese-clone1-japanese-" + route for route in full.ROUTES})
        scores.pop("korean-s1-5-ref")
        with self.assertRaises(MultimodalError):
            brief.selections(draws, scores)

    def test_report_keeps_partial_denominator_and_requires_support_for_pitch(self):
        draws = brief.select(*self.panels, self.people, 3)
        pair = brief.PITCH[0]
        low, high = pair + "-low", pair + "-high"
        rows = {low: self.accurate() | {"registerST": 2}, high: self.accurate() | {"registerST": -1}}
        report = brief.summary(draws, rows, 3)
        self.assertEqual(report["observed"]["attempts"], 2)
        self.assertEqual(report["totalPlanned"], len(draws))
        self.assertEqual(report["highMinusLowST"], {pair: -3})
        rows[low]["content"] = "dualSevere"
        report = brief.summary(draws, rows, 3)
        self.assertEqual(report["large"], [low])
        self.assertIsNone(report["highMinusLowST"][pair])
        rows[low] = self.accurate()
        self.assertIsNone(brief.summary(draws, rows, 3)["highMinusLowST"][pair])
        with self.assertRaises(MultimodalError):
            brief.summary(draws, {high: rows[high]}, 3)
