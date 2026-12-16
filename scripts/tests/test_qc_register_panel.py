"""Independent register panel tests, without model or private study inputs."""
from __future__ import annotations

from collections import Counter
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import register_panel as study, store, voice_matrix, voice_plan as plan  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class RegisterPanelTests(unittest.TestCase):
    def panel(self):
        rows = store.read_json(store.Layout().root / "config/audio-qc-script-pool.json")["entries"]
        people = [f"v{n}" for n in range(9)]
        book = {"profiles": ["p0", "p1"], "frames": {"custom": "b{}", "design": "a{}"},
                "traits": {k: (["0", "1"] if k != "accent" else {l: ["0", "1"] for l in plan.LANGUAGES})
                           for k in plan.TRAITS}}
        old = [row for lang in plan.LANGUAGES for row in plan._requests(lang, rows, people, book)]
        reserved = {key for r in old + plan._short(old, rows) for key in r["script"]}
        draws = plan._pitch_panel(old, rows, book, people)
        self.assertTrue(reserved.isdisjoint(key for r in draws for key in r["script"]))
        return draws

    def test_same_seed_and_text_with_separate_gallery_and_two_real_instructions(self):
        draws = self.panel()
        self.assertEqual(Counter(r["mode"] for r in draws), {"design": 20, "custom": 360})
        for key in {r["pair"] for r in draws}:
            sample = {r["cell"]: r for r in draws if r["pair"] == key}
            self.assertEqual(len({r["seed"] for r in sample.values()}), 1)
            self.assertEqual(len({r["text"] for k, r in sample.items() if k != "second"}), 1)
            field = "delivery" if "plain" in sample else "brief"
            self.assertNotEqual(sample["low"][field], sample["high"][field])
            if "plain" in sample:
                self.assertNotIn("delivery", sample["plain"])
                self.assertNotEqual(sample["plain"]["text"], sample["second"]["text"])
        for short, stage in [(True, "voices"), (False, "references"), (False, "reuse")]:
            with self.assertRaises(MultimodalError):
                voice_matrix.analyze(store.Layout(), "test", "test", "report", stage, short=short, pitch_panel=True)

    def test_digest_and_seed_checks_do_not_hide_a_refusal(self):
        draws = self.panel()
        outcomes = {d["id"]: {"outcome": "generated", "result": {
            "targetTextDigest": store.sha256_text(d["text"]), "seed": str(d["seed"]),
            "deliveryInstructionDigest": store.sha256_text(d["cell"])}} for d in draws}
        low, high = (next(d["id"] for d in draws if d["cell"] == k) for k in ("low", "high"))
        self.assertEqual(study.bind(draws, outcomes)["verifiedInputs"], 290)
        original = outcomes[low]["result"]
        for k, value in (("seed", "wrong"), ("targetTextDigest", "a" * 64),
                         ("deliveryInstructionDigest", outcomes[high]["result"]["deliveryInstructionDigest"])):
            outcomes[low] = {"outcome": "generated", "result": dict(original, **{k: value})}
            with self.assertRaises(MultimodalError):
                study.bind(draws, outcomes)
        outcomes[low] = {"outcome": "refused"}
        self.assertEqual(study.bind(draws, outcomes)["verifiedInputs"], 289)

    def test_small_increases_text_edits_and_incomplete_triples_stay_separate(self):
        draws = self.panel()
        def score(row):
            return {"outcome": "generated", "content": "dualExact", "rank": {"result": "correct"},
                    "registerST": {"high": .4, "low": -2., "plain": 0., "second": 1.}[row["cell"]],
                    "finishReason": "eos", "phoneErrorRate": 0., "missing": [], "languageAgreement": "expected"}
        scores = {r["id"]: score(r) for r in draws}
        first, second, third = [r["id"] for r in draws if r["cell"] == "high" and r["mode"] == "custom"][:3]
        scores[first]["rank"]["result"] = "swapped"
        scores[second]["content"] = "dualEdited"
        scores[third] = {"outcome": "refused"}
        result = study.summarize(draws, scores)["pitch"]["custom"]
        self.assertEqual(result["ordered"]["matched"]["increasing"], 88)
        self.assertEqual(result["edges"]["highPlain"]["all"]["withinOneST"], 89)
        self.assertEqual(result["edges"]["plainLow"]["all"]["atLeastOneST"], 90)
        self.assertEqual(result["edges"]["highLow"]["matchedVoiceAndText"]["available"], 87)
        self.assertEqual(result["sides"]["high"]["outcomes"]["refused"], 1)
