"""Build independent tiny fixtures for the free-form control receipts."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import store, voice_plan, voice_render as render  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class VoiceInputTests(unittest.TestCase):
    def test_native_text_and_instruction_digests_bind_every_delivery(self):
        spec = {"text": "a’b", "seed": 73, "mode": "design", "brief": "a.", "hint": "auto"}
        receipt = {"modelID": "pro_design_speed", "variant": "speed", "mode": "design",
                   "conditioningMode": "voice_design", "modelIntegrityManifestDigest": "b" * 64,
                   "storedLanguageSelection": "auto", "finalModelLanguage": "english", "seed": "73",
                   "targetTextDigest": store.sha256_text("a'b"), "deliveryInstructionDigest": store.sha256_text("a. c"),
                   "referenceAudioDigest": None, "referenceTranscriptDigest": None}
        rule = ("c", ["z"], True)
        render._verify_input(spec, receipt, None, rule)
        for key in receipt:
            with self.subTest(key=key), self.assertRaises(MultimodalError):
                render._verify_input(spec, dict(receipt, **{key: "x"}), None, rule)
        bare = dict(receipt, deliveryInstructionDigest=store.sha256_text("a"))
        render._verify_input(spec, dict(bare, finalModelLanguage="korean"), None, rule)
        render._verify_input(spec, bare, None, ("c", ["a"], True))
        with self.assertRaises(MultimodalError):
            render._verify_input(spec, bare, None, rule)
        custom = dict(receipt, modelID="pro_custom_speed", mode="custom", conditioningMode="custom_voice",
                      deliveryInstructionDigest=store.sha256_text("c"))
        render._verify_input(dict(spec, mode="custom"), custom, None, rule)
        render._verify_input(dict(spec, mode="custom", delivery="a."), dict(custom,
                             deliveryInstructionDigest=receipt["deliveryInstructionDigest"]), None, rule)

    def test_only_the_transcript_route_has_a_script_digest(self):
        ref = {"audioSHA256": "d" * 64, "text": " b’x  "}
        for i, route in enumerate(voice_plan.ROUTES):
            spec = {"text": "a", "seed": 9, "mode": "clone", "hint": "english", "route": route}
            receipt = {"modelID": "pro_clone_speed", "variant": "speed", "mode": "clone", "conditioningMode": route,
                       "modelIntegrityManifestDigest": "b" * 64, "storedLanguageSelection": "english",
                       "finalModelLanguage": "english", "seed": "9", "targetTextDigest": store.sha256_text("a"),
                       "deliveryInstructionDigest": None, "referenceAudioDigest": ref["audioSHA256"],
                       "referenceTranscriptDigest": store.sha256_text("b’x") if i else None}
            rule = ("c", [], True)
            render._verify_input(spec, receipt, ref, rule)
            with self.assertRaises(MultimodalError):
                render._verify_input(spec, receipt, None, rule)
            with self.assertRaises(MultimodalError):
                render._verify_input(spec, receipt, dict(ref, audioSHA256="e" * 64), rule)
            with self.assertRaises(MultimodalError):
                render._verify_input(spec, dict(receipt, referenceTranscriptDigest=store.sha256_text("b'x")), ref, rule)
