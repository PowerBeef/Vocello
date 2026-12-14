"""No acoustic model execution. Test the auxiliary phone comparison with synthetic alignments."""
from __future__ import annotations

from contextlib import nullcontext
from itertools import product
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_phonemes as bp, store  # noqa: E402
from qc import bridge_japanese as ja  # noqa: E402


def sample(sequence: str) -> dict:
    return {"phones": [dict(phone=p, start=i / 10, end=(i + 1) / 10) for i, p in enumerate(sequence)]}


def measures(a: str, b: str) -> dict:
    ref = list("pakata")
    return {"g2p": {"phones": ref, "words": [{"phones": ref}]}, "phones": sample(a), "phonesB": sample(b)}


class PhoneBridgeTests(unittest.TestCase):
    def test_sentence_bounds_match_every_optimal_partition_on_short_sequences(self):
        words = [list(seq) for n in range(1, 4) for seq in product("ab", repeat=n)]
        for first, second, heard in product(words, repeat=3):
            rates = ja.sentence_bounds(first, second, heard)
            optimum = bp.screen.edit_distance(first + second, heard)
            possible = [(bp.screen.edit_distance(first, heard[:i]), bp.screen.edit_distance(second, heard[i:]))
                        for i in range(len(heard) + 1)]
            optimal = [p for p in possible if sum(p) == optimum]
            for name, denominator, costs in zip(("first", "second"), (len(first), len(second)), zip(*optimal)):
                self.assertEqual(rates[name], {"lower": min(costs) / denominator, "upper": max(costs) / denominator})

    def test_unavailable_and_ambiguous_are_distinct(self):
        rates = ja.sentence_bounds(["a"], ["a"], ["a"])
        summary = ja._bounds_summary([rates], 3, 2)
        self.assertEqual((summary["available"], summary["matchedPairs"]), (2, 1))
        self.assertEqual(summary["first"]["ambiguous"], 1)
        self.assertEqual((summary["first"]["meanLower"], summary["first"]["meanUpper"]), (0, 1))
        self.assertNotIn("first", ja._bounds_summary([], 1, 0))
        with self.assertRaises(ValueError):
            ja.sentence_bounds(["a"], ["b"], [])
        self.assertGreater(ja.sentence_bounds(["a"], ["b"], list("xxxab"))["first"]["lower"], 1)

    def test_directions_require_four_readers_on_the_same_draw_and_disjoint_bounds(self):
        roles = (*ja.screen.ASR_MODELS, "phones", "phonesB")
        def bounds(low, high):
            return {s: {"lower": low, "upper": high} for s in ("first", "second")}
        data = {arm: {role: {"a": bounds(.1, .2), "b": bounds(.4, .5),
                             "c": bounds(.1, .3), "d": bounds(.1, .2)} for role in roles}
                for arm in bp.ARMS}
        for role in roles:
            data["candidate"][role].update(a=bounds(.3, .6), b=bounds(0, .3), c=bounds(.4, .5))
        data["candidate"]["phones"]["c"]["first"]["lower"] = .3
        del data["stable"]["phonesB"]["d"]
        result = ja._paired_directions(data, {"a", "b", "c", "d"})
        self.assertEqual(result["matched"], 3)
        self.assertEqual(result["missing"], 1)
        self.assertEqual(result["first"], {"allHigher": 1, "allLower": 1, "mixedOrOverlapping": 1})
        self.assertEqual(result["second"]["allHigher"], 2)

    def test_linked_sessions_require_composing_references_and_paired_scores(self):
        roles = ja.screen.ASR_MODELS
        registry = {m: {"kind": "asr"} for m in roles}
        identities = {m: "id" for m in roles}

        def inputs(case):
            paired = {"case": case, "stable": True, "candidate": True}
            packet = {"pairs": {"k": paired}, "summary": {"renderSHA256": "same"}}
            captured = {(arm, "k"): ({"cell": case, "text": "ab", "audioSHA256": arm}, measures("pakata", "pakata"))
                        for arm in bp.ARMS}
            return Path(), packet, captured

        first = inputs("japanese-repeat")
        later = inputs("whole")
        for i, (text, expected) in enumerate((("a", "pak"), ("b", "ata")), 1):
            later[2]["stable", str(i)] = ({"cell": f"sentence-{i}", "text": text}, {"g2p": {"phones": list(expected)}})
        scores = {"summary": {"renderSHA256": "same", "evaluatorSHA256": identities},
                  "scores": {arm: {"k": {"errorRate": dict.fromkeys(roles, 0)}} for arm in bp.ARMS}}

        def cached(_layout, model, audio, _variant, _identity):
            return {"outputs": {"text": "ab", "language": "japanese",
                                "truncated": model == roles[0] and audio == "candidate"}}

        with (patch.object(ja.screen, "scoring_identities", return_value=(registry, identities)),
              patch.object(store, "read_json", return_value=scores), patch.object(store, "read_result", side_effect=cached)):
            result = ja.sentence_comparison(store.Layout(), first, later)
            self.assertEqual(result["whole"]["pairedErrorDirection"]["missing"], 1)
            stable = result["whole"]["arms"]["stable"]
            self.assertEqual(stable[roles[0]], {"planned": 1, "available": 1, "matchedPairs": 0})
            self.assertEqual(stable[roles[1]]["first"]["meanUpper"], 0)
            self.assertEqual(stable["phonesB"]["second"]["maxUpper"], 0)
            later[2]["stable", "2"][0]["text"] = "x"
            with self.assertRaisesRegex(ValueError, "compose"):
                ja.sentence_comparison(store.Layout(), first, later)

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
                read.assert_called_once_with(layout, directory, fill=False, japanese=None)
                with self.assertRaisesRegex(ValueError, "original and follow-up"):
                    bp.analyze(layout, "fixture", sentences_from="fixture")
                with self.assertRaisesRegex(ValueError, "receipt"):
                    bp.analyze(layout, "fixture", sentences_from="other")
                self.assertTrue(bp.analyze(layout, "fixture", fill=True)["retainedReceipt"])
                self.assertTrue(bp.analyze(layout, "fixture")["retainedReceipt"])
                with self.assertRaisesRegex(ValueError, "preserve"):
                    bp.analyze(layout, "fixture", fill=True)
                analysis["pairs"]["drift"] = True
                with self.assertRaisesRegex(ValueError, "changed"):
                    bp.analyze(layout, "fixture")
