from __future__ import annotations

import copy
import json
from pathlib import Path
import tempfile
import unittest

import quality_screen
from qc import fresh_text, french_reading as study, reading_screen as screen, store, voice_plan
from qc.review_contract import MultimodalError


def rule():
    return quality_screen.read_json(quality_screen.CONFIG)["diagnostics"]["french-clone"]


def sample(i: int):
    text = f"unit {chr(65 + i) * 3}."
    return {"length": 8 + i, "language": "french", "text": text, "textSHA256": store.sha256_text(text)}


def groups(loss=9, rate=.45):
    def group(amount, value):
        return {"loss": amount, "measured": 16, "transcript": {"measured": 16, "edit": dict(asrA=value, asrB=value)},
                "audio": {"measured": 16, "edit": dict(asrA=.1, asrB=.1)}}
    return {"korean": group(loss, rate), "french": group(2, .16)}


class ReadingTests(unittest.TestCase):
    def test_disjoint_length_draw_has_no_fallback(self):
        rows = [sample(i) for i in range(4)]
        self.assertEqual(fresh_text.select(rows, {"unita"}, [[8, 10, 1], [11, 12, 1]]), [rows[1], rows[-1]])
        with self.assertRaises(MultimodalError):
            fresh_text.select(rows, {"unit"}, [[8, 11, 1]])
        self.assertFalse(fresh_text.eligible("no 2."))
        self.assertFalse(fresh_text.eligible("no. next."))
        self.assertFalse(fresh_text.eligible("non  printable."))

    def test_both_routes_sources_profiles_and_seeds_fixed(self):
        spec = rule()
        self.assertTrue(spec["recorded"] and spec["requiresSelfTest"])
        draws, noise = (study.requests(spec, [sample(i) for i in range(8)], seed) for seed in (1, 2))
        self.assertEqual([dict(r, seed=0) for r in draws], [dict(r, seed=0) for r in noise])
        self.assertTrue({r["seed"] for r in draws}.isdisjoint(r["seed"] for r in noise))
        self.assertEqual(len(draws), 64)
        for seed in {r["seed"] for r in draws}:
            items = [r for r in draws if r["seed"] == seed]
            self.assertEqual(len({(r["profile"], r["text"]) for r in items}), 1)
            self.assertEqual({(r["refLanguage"], r["route"]) for r in items},
                             {(k, m) for k in ("korean", "french") for m in voice_plan.ROUTES})
        with self.assertRaises(MultimodalError):
            study.requests(spec, [sample(0)] * 8, 1)

    def test_floor_requires_cross_language_loss_on_both_models_beyond_its_drift(self):
        self.assertTrue(study.floor(rule(), groups(), groups(10))["investigate"])
        for changed in (groups(1), groups(4), groups(9, .2)):
            self.assertFalse(study.floor(rule(), groups(), changed)["investigate"])
        for missing in ("audio", "transcript"):
            changed = groups()
            changed["french"][missing]["measured"] -= 1
            self.assertFalse(study.floor(rule(), groups(), changed)["investigate"])
        changed = groups()
        changed["korean"]["transcript"]["edit"]["asrA"] = .08
        self.assertFalse(study.floor(rule(), groups(), changed)["investigate"])
        changed = groups()
        changed["french"]["loss"] = 10
        self.assertFalse(study.floor(rule(), groups(), changed)["investigate"])

    def test_arm_identity_and_missing_scores_block_layout_trial(self):
        baseline = {"bindings": {"key": {"pcm": "a", "input": "expected"}}, "summary": groups(),
                    "scores": dict(run="test", errors=0, runnerFailures=0, runners={})}
        original = {"base": baseline, "repeat": copy.deepcopy(baseline), "noise": copy.deepcopy(baseline)}
        clean = screen.compare(rule(), original)
        self.assertTrue(clean["neverGates"] and clean["repeat"] and clean["floor"]["investigate"])
        for arm, field, value in (("repeat", "pcm", "b"), ("noise", "input", "other")):
            changed = copy.deepcopy(original)
            changed[arm]["bindings"]["key"][field] = value
            self.assertFalse(screen.compare(rule(), changed)["floor"]["investigate"])
        for field in ("errors", "runnerFailures"):
            changed = copy.deepcopy(original)
            changed["base"]["scores"][field] = 1
            self.assertFalse(screen.compare(rule(), changed)["floor"]["investigate"])

    def test_engine_receipt_is_per_take_and_includes_prepared_input(self):
        draw = {"id": "test", "mode": "clone", "seed": 1, "language": "french"}
        result = {"generationID": "abc", "modelIntegrityManifestDigest": "1" * 64,
                  "targetTextDigest": "2" * 64, "conditioningMode": voice_plan.ROUTES[0],
                  "referenceTranscriptDigest": None, "referenceAudioDigest": "3" * 64,
                  "finishReason": "eos", "finalModelLanguage": "french"}
        outcome = {"test": {"outcome": "generated", "pcm": "4" * 64, "result": result}}
        receipt = {**result, "normalizedTargetTextDigest": result["targetTextDigest"], "samplingPolicy": {},
                   "seedSource": "requested", "seed": 1, "normalizedReferenceAudioDigest": "5" * 64}
        provenance = {"internalDiagnosticsAvailable": True, "masterGateRequested": True, "activeOverrideKeys": []}
        raw = {"generationID": "ABC", "requestReceipt": receipt, "outputMetrics": {"atomicallyPublished": True},
               "summary": {"runEnvironment": {"runtimeDebugProvenance": provenance}},
               "notes": {"samplingSeedAgreement": "matched", "inferenceBackend": "metal4"}}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            log = root / "data/diagnostics/engine/generations.jsonl"
            log.parent.mkdir(parents=True)
            log.write_text(json.dumps(raw))
            original = screen._bindings(root, [draw], outcome, {})
            receipt["normalizedReferenceAudioDigest"] = "6" * 64
            log.write_text(json.dumps(raw))
            self.assertNotEqual(original, screen._bindings(root, [draw], outcome, {}))
            with self.assertRaises(MultimodalError):
                screen._bindings(root, [draw], outcome, {"unseen": "1"})
            log.write_text((json.dumps(raw) + "\n") * 2)
            with self.assertRaises(MultimodalError):
                screen._bindings(root, [draw], outcome, {})
