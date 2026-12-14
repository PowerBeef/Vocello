"""No acoustic model execution. Test the auxiliary phone comparison with synthetic alignments."""
from __future__ import annotations

from contextlib import nullcontext
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_phonemes as bp, store  # noqa: E402


def sample(sequence: str) -> dict:
    return {"phones": [dict(phone=p, start=i / 10, end=(i + 1) / 10) for i, p in enumerate(sequence)]}


def measures(a: str, b: str) -> dict:
    ref = list("pakata")
    return {"g2p": {"phones": ref, "words": [{"phones": ref}]}, "phones": sample(a), "phonesB": sample(b)}


class PhoneBridgeTests(unittest.TestCase):
    def test_two_recognizers_localize_insertions_and_disagreement(self):
        with patch.object(bp.phones, "default_distance", return_value=(bp.phones.coarse_distance, "panphon")):
            for location, sequence in (("First", "mpakata"), ("Middle", "pakmata"), ("Last", "pakatam")):
                result = bp.measure("japanese", measures(sequence, sequence), Path())
                self.assertIsNotNone(result)
                assert result
                self.assertEqual(result["phones"]["per"], 0.1667)
                self.assertEqual(result["agreement"]["inserted" + location], 1)
                self.assertNotIn(sequence, store.canonical_json(result))
            result = bp.measure("french", measures("pakatam", "pakata"), Path())
            assert result
            self.assertEqual(result["agreement"]["insertionRate"], 0.0)
            self.assertEqual(result["phonesB"]["per"], 0.0)
            self.assertGreater(result["phones"]["insertionRate"], 0.0)

    def test_missing_evidence_never_becomes_zero_error(self):
        self.assertIsNone(bp.measure("japanese", {}, Path()))
        self.assertIsNone(bp.measure("japanese", measures("", "pakata"), Path()))
        for bad in (-0.1, float("nan"), True, 7.0):
            inputs = measures("pakata", "pakata")
            inputs["phones"]["phones"][0]["start"] = bad
            with self.assertRaisesRegex(ValueError, "timing"):
                bp.measure("japanese", inputs, Path())
        inputs = measures("pakata", "pakata")
        inputs["g2p"]["words"] = []
        with self.assertRaisesRegex(ValueError, "inconsistent"):
            bp.measure("japanese", inputs, Path())
        with patch.object(bp.phones, "default_distance", return_value=(bp.phones.coarse_distance, "coarse")):
            with self.assertRaisesRegex(ValueError, "distance"):
                bp.measure("japanese", measures("pakata", "pakata"), Path())

    def test_only_french_and_japanese_first_draws_and_only_complete_pairs(self):
        plan, left, right = [], [], []
        for i, (lang, name, repeat) in enumerate([
            ("french", "french-cross-a", 0), ("french", "french-same-b", 0),
            ("japanese", "whole", 0), ("japanese", "whole", 1), ("english", "design", 0)
        ]):
            plan.append({"request": {"language": lang}, "case": name, "repeat": repeat})
            left.append({"takeID": str(i), "outcome": "generated"})
            right.append({"takeID": str(i), "outcome": "refused" if i == 2 else "generated"})
        pairs = bp._selected(plan, {"stable": left, "candidate": right})
        self.assertEqual([r["case"] for r in pairs.values()], ["french-cross", "french-same", "whole"])
        def rates(x, y):
            return {"phones": {"per": x}, "phonesB": {"per": y}}
        pairs["0"].update(stable=rates(0.3, 0.2), candidate=rates(0.4, 0.25))
        pairs["1"].update(stable=rates(0.1, 0.2), candidate=rates(0.1, 0.1))
        pairs["2"].update(stable=rates(0.9, 0.9))
        group = bp._aggregate(list(pairs.values()))
        self.assertEqual(group["stable"]["available"], 3)
        self.assertEqual(group["matchedPairs"], 2)
        self.assertEqual(group["outcomes"]["generated/refused"], 1)
        self.assertEqual(group["stable"]["matchedMeans"]["phones"]["per"], 0.2)
        self.assertEqual(group["phoneErrorDirection"], {"bothHigher": 1, "mixedOrTied": 1})
        self.assertNotIn("matchedMeans", bp._aggregate([pairs["2"]])["stable"])

    def test_replay_is_read_only_and_must_reproduce_exact_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp))
            directory = bp.session_dir(layout, "fixture")
            directory.mkdir(parents=True)
            analysis = {"summary": {"neverGates": True}, "pairs": {}}
            with (patch.object(bp.screen, "git_value", side_effect=lambda *args: "HEAD" if args[0] == "rev-parse" else ""),
                  patch.object(bp.screen, "screen_host", return_value=nullcontext()),
                  patch.object(bp.runtime, "run_lock", return_value=nullcontext()),
                  patch.object(bp, "_read", return_value=(analysis, {})) as read):
                self.assertFalse(bp.analyze(layout, "fixture")["retainedReceipt"])
                read.assert_called_once_with(layout, directory, fill=False)
                self.assertTrue(bp.analyze(layout, "fixture", fill=True)["retainedReceipt"])
                self.assertTrue(bp.analyze(layout, "fixture")["retainedReceipt"])
                with self.assertRaisesRegex(ValueError, "preserve"):
                    bp.analyze(layout, "fixture", fill=True)
                analysis["pairs"]["drift"] = True
                with self.assertRaisesRegex(ValueError, "changed"):
                    bp.analyze(layout, "fixture")
