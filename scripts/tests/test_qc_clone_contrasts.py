"""Synthetic Clone enrollment boundaries, conditioning and protected-sequence evidence."""

from __future__ import annotations

from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import clone_contrasts as study, clone_support, multimodal, numeric_sequence, review_queue, store  # noqa: E402


class CloneSupportTests(unittest.TestCase):
    def test_bind_failure_and_success_to_the_same_reference_and_effective_seed(self):
        spec = {"text": "test", "seed": 10, "language": "french", "crossLanguage": True}
        voice = {"audioSHA256": "original", "transcript": "abc", "language": "english"}
        receipt = {"generationID": "A", "retryAttempt": 0, "seed": 10, "samplingPolicy": {"effectiveSeed": 10},
                   "normalizedTargetTextDigest": store.sha256_text("test"), "normalizedTargetTextCharacters": 4,
                   "referenceAudioDigest": "original", "normalizedReferenceAudioDigest": "normalized",
                   "referenceTranscriptDigest": store.sha256_text("abc"), "referenceTranscriptCharacters": 3,
                   "conditioningMode": "clone_transcript_backed", "language": "french", "finalModelLanguage": "french"}
        notes = {"metal4ReferenceSHA256": "prompt", "metal4ReferenceFrames": "20"}
        terminal = {"generationID": "A", "requestReceipt": receipt, "notes": notes, "finishReason": "eos"}
        result = {"seed": 10, "outcome": "generated", "generationID": "a", "referenceAudioDigest": "normalized"}
        prompts = {}
        def bind(row, record):
            return study._bound(spec, row, record, voice, {"original": 1, "normalized": 1},
                                {"normalized": {"estimatedFrames": 20}}, prompts)
        self.assertFalse(bind(result, terminal)["limit"])
        failure = dict(terminal, finishReason="failed", notes={"nativeRuntimeFailureCode": "generation.incomplete"})
        failed = {"seed": 10, "outcome": "refused", "reason": "generation.incomplete",
                  "boundGenerationLimit": True, "boundRequest": study.screen.parity.request_key(failure)}
        self.assertTrue(bind(failed, failure)["limit"])
        for change in ({"outcome": "failed"}, {"boundGenerationLimit": False}, {"boundRequest": "wrong"}):
            with self.assertRaises(multimodal.MultimodalError):
                bind(dict(failed, **change), failure)
        for change in ({"retryAttempt": 1}, {"samplingPolicy": {"effectiveSeed": 11}},
                       {"referenceTranscriptDigest": "wrong"}, {"conditioningMode": "speaker_only"}):
            with self.assertRaises(multimodal.MultimodalError):
                bind(failed, dict(failure, requestReceipt=dict(receipt, **change)))
        with self.assertRaises(multimodal.MultimodalError):
            bind(dict(failed, reason="unknown"), failure)
        for field in ({"metal4ReferenceSHA256": "other"}, {"metal4ReferenceFrames": "21"}):
            with self.assertRaises(multimodal.MultimodalError):
                bind(result, dict(terminal, notes=dict(notes, **field)))

    def test_trim_bounds_have_two_margins_and_a_partial_final_frame(self):
        active = np.ones(12001, dtype=np.float32)
        values = np.r_[np.zeros(4800), active, np.zeros(6000)]
        self.assertEqual(clone_support.trim_edges(values), (2400, 19440))
        self.assertEqual(clone_support.trim_edges(active), (0, 12001))
        self.assertEqual(clone_support.trim_edges(np.zeros(500)), (0, 500))
        self.assertEqual(clone_support.trim_edges(np.zeros(5000) + 0.0001), (0, 5000))
        with self.assertRaises(multimodal.MultimodalError):
            clone_support.trim_edges(np.array([np.nan]))

    def test_audible_span_ignores_padding_and_partial_words_stay_unknown(self):
        x = np.r_[np.zeros(48000), np.ones(96000) * 0.1, np.zeros(48000)]
        timed = {"text": "word", "words": [{"start": 2.5, "end": 5.0}]}
        def span(v):
            return clone_support.edges(x, 24000, {"asrB": v})
        self.assertEqual(span(timed)["edges"], "whole")
        self.assertEqual(span(dict(timed, truncated=True))["edges"], "unknown")
        self.assertEqual(span(dict(timed, words=[]))["edges"], "unknown")
        self.assertEqual(span(dict(timed, words=[{"start": 3, "end": 9}]))["edges"], "unknown")
        self.assertEqual(clone_support.edges(x * 0, 24000, {"asrB": timed})["edges"], "unknown")
        partial = span(dict(timed, words=[{"start": 2.5, "end": 3.25}]))
        self.assertEqual(partial["edges"], "partial")
        self.assertEqual(partial["activeAfterSeconds"]["-40"], 2.5)
        self.assertIsNone(partial["phones"]["phones"])
        self.assertIsNone(partial["voicedAfterSeconds"]["pitchB"])

    def test_distinguishes_late_voice_from_energy_alone(self):
        x = np.ones(24000) * 0.1
        pitch = {"threshold": 0.5, "hopSeconds": 0.02, "confidence": [0.9] * 50, "f0Hz": [100.0] * 50}
        phones = {"frames": 50, "frameSeconds": 0.02,
                  "phones": [{"start": 0.68, "end": 0.82, "prob": 0.8, "phone": "a"}]}
        result = clone_support.edges(x, 24000, {
            "asrB": {"text": "word", "words": [{"start": 0, "end": 0.25}]},
            "pitchA": pitch, "pitchB": dict(pitch, f0Hz=[None] * 50),
            "phones": phones, "phonesB": dict(phones, truncated=True)})
        self.assertEqual(result["phones"]["phones"]["confidentAfter"], 1)
        self.assertIsNone(result["phones"]["phonesB"])
        self.assertEqual(result["voicedAfterSeconds"], {"pitchA": 0.5, "pitchB": 0.0})

    def test_text_must_match_the_verified_digest(self):
        receipt = {"normalizedTargetTextCharacters": 5, "normalizedTargetTextDigest": store.sha256_text("a'b c")}
        self.assertEqual(clone_support.verified_text({"text": "a’b  c"}, receipt), "a'b c")
        with self.assertRaises(ValueError):
            clone_support.verified_text({"text": "a’x  c"}, receipt)

    def test_other_language_requires_two_present_labels_and_may_differ_from_the_source(self):
        t = {"language": "french", "text": "a b c"}
        a = {"text": "d e f", "language": "english"}
        for other in ("german", "english", "unknown", " ", None):
            outputs = {"asrA": a, "asrB": dict(a, language=other)}
            result = clone_support.recognition(t, 2.0, outputs, source="english")
            self.assertEqual(result["bothSource"], other == "english")
            self.assertEqual(result["bothOther"], other in ("english", "german"))

    def test_split_language_and_truncation_cannot_become_agreement(self):
        t = {"language": "french", "text": "a b c", "referenceText": "d e f"}
        first = {"text": "d e f", "language": "english"}
        for truncated in (False, True):
            other = dict(first, language="german", truncated=truncated)
            observation = clone_support.recognition(t, 4, {"asrA": first, "asrB": other})
            self.assertEqual(observation["bothOther"], not truncated)
            self.assertFalse(observation["sameOther"])
            self.assertEqual(observation["trigrams"].get("sharedWithReference"), None if truncated else 1)
            tally = study._tally([dict(observation, limit=False, screenHigh=True, screenSplit=False), {"limit": True}])
            self.assertEqual(tally["limits"], 1)
            self.assertEqual(tally["screenBothHigh"], 1)
            self.assertEqual(tally["bothHigh"], int(not truncated))
            self.assertEqual(tally["planned"], 2)


class NumericEvidenceTests(unittest.TestCase):
    def test_literals_verbal_forms_and_uncertain_syntax(self):
        for value, form in (("0 1 2", "sameUnits"), ("０ ١ 2", "sameUnits"), ("01 2", "sameDigitsRegrouped"),
                            ("12", "differentDigits"), ("021", "differentDigits"), ("zero 1 two", "verbalOrdered"),
                            ("Zero, one, two.", "verbalOrdered"), ("zero, three, two.", "verbalDifferent"),
                            ("0-12", "hyphenatedOrdered"), ("1-2", "hyphenatedDifferent"),
                            ("0, 1, 2.", "indeterminate"), ("0--1-2", "indeterminate"),
                            ("zero one three", "verbalDifferent"), ("oh 1 2", "indeterminate"), (None, "missing")):
            with self.subTest(form=form):
                self.assertEqual(numeric_sequence.observe("0 1 2", value, "english")["form"], form)
        self.assertEqual(numeric_sequence.observe("0 1 2", "012", "english", truncated=True)["grouping"], "unavailable")
        for protected in ("0.12", "0,12", "0-12", "-012", "+012", "−012", "$012", "012%", "A012", "0/12", "1²"):
            for a, b in ((protected, "012"), ("0 1 2", protected)):
                self.assertEqual(numeric_sequence.observe(a, b, "english")["grouping"], "needsReview")

    def test_review_never_claims_numeric_fidelity_from_punctuation_stripping(self):
        meta = {"asrB": {"id": "test", "runnerSHA256": "test"}}
        t = {"audioSHA256": "test", "text": "value -12.5", "language": "english"}
        with (patch("qc.models.load_registry", return_value=[{"id": "test"}]),
              patch("qc.store.take_variant", return_value=None),
              patch("qc.store.read_result") as read):
            read.return_value = {"outputs": {"text": "value 12.5"}}
            item = review_queue.cached_alignments(store.Layout(), t, meta)["asrB"]
            self.assertIsNone(item["screenNormalized"]["numericSequenceMatches"])
            self.assertEqual(item["numericEvidence"]["form"], "requiresContext")
            read.return_value = {"outputs": {"text": "value", "truncated": True}}
            self.assertEqual(review_queue.cached_alignments(store.Layout(), t, meta)["asrB"]["status"], "unassessed")
