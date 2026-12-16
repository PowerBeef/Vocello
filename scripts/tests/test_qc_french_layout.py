"""Regression checks for the registered layout comparison and the separate speech witnesses."""
from __future__ import annotations

import copy
import hashlib
from pathlib import Path
import tempfile
import unittest

import quality_screen as screen
from qc import french_checks as checks, french_layout as layout, french_reading, reading_screen, store, voice_plan
from qc.review_contract import MultimodalError


def fixture():
    rule = screen.read_json(screen.CONFIG)["diagnostics"]["french-clone"]
    rows = [{"language": "french", "text": str(i), "textSHA256": store.sha256_text(str(i))} for i in range(8)]
    draws = french_reading.requests(rule, rows, 1)
    plain = {"input": "p", "finish": "eos", "pcm": "a"}
    baseline = {"bindings": {d["id"]: plain for d in draws}, "pins": {"build": "A"}}
    note = {"Reference": "q", "ReferenceFrames": 11, "TargetTokens": 5, "Prompt": "p", "PrefillRows": 32}
    control = {"bindings": {d["id"]: dict(plain, trace=note) for d in draws}, "pins": {"build": "B"}}
    candidate = copy.deepcopy(control)
    for d in draws:
        if d["route"] == voice_plan.ROUTES[1]:
            candidate["bindings"][d["id"]].update(pcm="b", trace=dict(note, Prompt="w", PrefillRows=21))
    for record in (baseline, candidate):
        scores = {}
        for d in draws:
            affected = d["refLanguage"] == "korean" and d["route"] == voice_plan.ROUTES[1]
            errors = 7 if affected and record is baseline else 0
            scores[d["id"]] = {"content": "dualSevere" if errors else "dualExact", "outcome": "generated",
                               "languageAgreement": "expected", "votes": "target/target", "sourceLabel": False,
                               "finishReason": "eos", "overlap": {"result": "noSharedPhrase"}, "rank": None,
                               "pcm": record["bindings"][d["id"]]["pcm"], "seconds": 3., "anchor": .65,
                               "coverage": {"joint": {}, "units": 10,
                                            "recognizers": {k: {"edits": errors} for k in ("asrA", "asrB")}}}
        record["scores"] = {"measurements": scores, "errors": 0, "runnerFailures": 0, "runners": {}}
        record["summary"] = french_reading.describe(draws, scores)
    return rule, draws, {"base": baseline, "control": control, "candidate": candidate}, {
        "investigate": True, "drift": {"asrA": .1, "asrB": .1, "exact": 1}}


class FrenchLayoutTests(unittest.TestCase):
    def test_boundary_only_accepts_codec_padding_in_the_transcript_path(self):
        rule, draws, arms, floor = fixture()
        for d in draws:
            if d["route"] == voice_plan.ROUTES[1]:
                t = arms["candidate"]["bindings"][d["id"]]["trace"]
                t.update(Reference="new", ReferenceFrames=17, PrefillRows=38)
        result = layout.evaluate(rule, draws, arms, floor, padding=True)
        self.assertEqual(result["verifiedStructures"], 64)
        self.assertFalse(result["stop"])
        self.assertFalse(layout.evaluate(rule, draws, arms, floor)["investigateFurther"])
        target = next(d for d in draws if d["route"] == voice_plan.ROUTES[1])
        control, trial = [arms[k]["bindings"][target["id"]] for k in ("control", "candidate")]
        for added in (5, 6, 7, 8):
            trial["trace"].update(ReferenceFrames=11+added, PrefillRows=32+added)
            self.assertEqual(layout.compare_trace(target, control, trial, padding=True) is None, added in (6, 7))
        for field, value in (("TargetTokens", 99), ("PrefillRows", 32), ("Prompt", "p"), ("Reference", "q")):
            trial["trace"].update(ReferenceFrames=18, PrefillRows=39)
            altered = dict(trial, trace={**trial["trace"], field: value})
            self.assertEqual(layout.compare_trace(target, control, altered, padding=True), "wrongPadding")

    def test_either_source_or_verifier_can_block_a_boundary_trial(self):
        rule, _, _, _ = fixture()
        data = {k: {"layout": {"speakerMeasured": 16, "medianChange": [-.02, .01]}} for k in rule["sourceLanguages"]}
        witness = {"arms": {"candidate": data}}
        result = {"stop": []}
        self.assertTrue(layout.include_witness(result, witness, rule)["investigateFurther"])
        data["korean"]["layout"]["medianChange"][1] = -.021
        data["french"]["layout"]["speakerMeasured"] = 15
        actual = layout.include_witness({"stop": ["prior"]}, witness, rule)
        self.assertEqual(actual["stop"], ["french-speakerCheck", "korean-speakerCheck", "prior"])
        self.assertFalse(actual["investigateFurther"])

    def test_boundary_must_have_separate_evidence_and_use_its_own_steps(self):
        for step, padding, verify in (("padding", None, None), ("padding", "control", None),
                                      ("compare", "trial", None), ("report", "trial", "witness")):
            with self.assertRaises(MultimodalError):
                reading_screen.analyze(store.Layout(), "s", "short", "control", step, padding=padding, verify=verify)

    def test_deferred_sessions_cannot_relabel_another_trial_or_omit_the_witness(self):
        for step, padding, deferred, verify in (
            ("deferred", None, None, None), ("deferred", None, "d", None), ("padding", None, "d", None),
            ("deferred", "p", None, None), ("compare", "p", "d", "v"),
            ("compare", None, "d", None), ("compare", None, "d", "d"),
            ("report", None, "d", "v"), ("compare", None, "control", "v"),
        ):
            with self.assertRaises(MultimodalError):
                reading_screen.analyze(store.Layout(), "s", "short", "control", step,
                                       padding=padding, deferred=deferred, verify=verify)

    def test_archived_arms_cannot_generate(self):
        bundle = {"plan": {"draws": [], "picks": {}}, "pins": {}}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            for arm in ("control", "candidate"):
                for deferred in (False, True):
                    with self.assertRaises(MultimodalError):
                        reading_screen._arm(store.Layout(), root, "head", bundle, {}, arm, create=True,
                                            replay={}, deferred=deferred)
            self.assertEqual(list(root.iterdir()), [])

    def test_structural_change_and_negative_controls(self):
        inputs = fixture()
        self.assertTrue(layout.evaluate(*inputs)["investigateFurther"])
        rule, draws, arms, floor = inputs
        self.assertEqual(arms["base"]["summary"]["korean"]["textsWithNetLoss"], 8)
        for index, change in ((0, {"pcm": "mismatch"}), (1, {"input": "p2"}),
                              (1, {"trace": arms["control"]["bindings"][draws[1]["id"]]["trace"]}),
                              (1, {"refused": "stop"})):
            edited = copy.deepcopy(arms)
            edited["candidate"]["bindings"][draws[index]["id"]].update(change)
            self.assertFalse(layout.evaluate(rule, draws, edited, floor)["investigateFurther"])
        arms["control"]["bindings"][draws[1]["id"]]["pcm"] = "wrong"
        with self.assertRaises(MultimodalError):
            layout.evaluate(*inputs)

    def test_refusals_without_audio_or_scores_block_both_language_groups(self):
        rule, draws, arms, floor = fixture()
        candidate = arms["candidate"]
        for d in draws:
            if d["route"] == voice_plan.ROUTES[1]:
                candidate["bindings"][d["id"]] = {"refused": "audio.quality_rejected.no_speech"}
                candidate["scores"]["measurements"][d["id"]] = {"outcome": "refused"}
        candidate["summary"] = french_reading.describe(draws, candidate["scores"]["measurements"])
        result = layout.evaluate(rule, draws, arms, floor)
        self.assertEqual(result["verifiedStructures"], 32)
        self.assertEqual(result["effects"], {})
        self.assertEqual(result["stop"], ["french-incomplete", "korean-incomplete", "refused"])
        witness = {"arms": {"candidate": {k: {"layout": checks.pairs([])} for k in rule["sourceLanguages"]}}}
        verified = layout.include_witness(result, witness, rule)
        self.assertFalse(verified["investigateFurther"])
        self.assertEqual(set(verified["stop"]) - set(result["stop"]), {"french-speakerCheck", "korean-speakerCheck"})

    def test_no_pooled_win_can_hide_lost_voice_or_french_control(self):
        rule, draws, arms, floor = fixture()
        for d in draws:
            if d["refLanguage"] == "french":
                arms["candidate"]["scores"]["measurements"][d["id"]]["anchor"] = .55
        arms["candidate"]["summary"]["french"]["transcript"]["exact"] -= 1
        floor["drift"]["asrA"] = .7
        stops = layout.evaluate(rule, draws, arms, floor)["stop"]
        self.assertEqual(set(stops), {"french-voice", "french-wording", "korean-asrA"})

    def test_bind_override_value_and_prompt(self):
        key = screen.parity.SWITCH
        notes = {"metal4Parity": "v1", "metal4PrefillRows": "21", "metal4ReferenceFrames": "11",
                 "metal4TargetTokens": "5", **{"metal4" + k + "SHA256": "f" * 64
                                                for k in ("Reference", "Prompt", "Codes", "Decoder")}}
        digest = hashlib.sha256(f"{len(key)}:{key}1:1".encode()).hexdigest()
        self.assertEqual(layout.trace(notes, digest, layout.TRACE)["PrefillRows"], 21)
        switches = layout.TRACE | layout.DEFERRED
        data = "".join(f"{len(s)}:{s}" for k in sorted(switches) for s in (k, switches[k]))
        delayed = hashlib.sha256(data.encode()).hexdigest()
        self.assertEqual(layout.trace(notes, delayed, switches)["PrefillRows"], 21)
        with self.assertRaises(MultimodalError):
            layout.trace(notes, delayed, layout.TRACE | layout.ALTERNATE)
        with self.assertRaises(MultimodalError):
            layout.trace(notes, digest, {key: "0"})
        with self.assertRaises(MultimodalError):
            layout.trace(dict(notes, metal4PromptSHA256=""), digest, layout.TRACE)

    def test_independent_verification_refuses_unbound_waveform(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            path = root / "outside.wav"
            path.write_bytes(b"outside")
            t = {"mode": "design", "audio": str(path), "control": True, "takeID": "take"}
            with self.assertRaises(MultimodalError):
                checks.inputs(store.Layout(root), "session", {"base": {"refs": {"take": t}}})

    def test_joint_positions_and_missing_speaker_do_not_turn_into_two_votes(self):
        a = {"script": "x", "profile": 0, "source": "korean", "words": ["match", "uncertain"],
             "sounds": ["missing"], "anchor": .3, "second": .4}
        b = dict(a, words=["deletion", "replacement"], sounds=["match"], anchor=.5, second=.6)
        result = checks.pairs([(a, b), (a, dict(b, second=None))])
        self.assertEqual((result["paired"], result["speakerMeasured"], result["bothCloser"]), (2, 1, 1))
        self.assertEqual(result["words"], {"lost-deletion": 2, "uncertain": 2})
        self.assertEqual(result["sounds"], {"missing": 2})
        with self.assertRaises(MultimodalError):
            checks.pairs([(a, dict(b, script="y"))])
