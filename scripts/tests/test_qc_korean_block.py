"""Korean block diagnostics must preserve output failures even on overlapping batch work."""

from __future__ import annotations

import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_block as block, long_form_spans, multimodal, store  # noqa: E402
from qc import korean_content as content, speech_support  # noqa: E402


class AssembledContentTests(unittest.TestCase):
    def test_aborted_run_cannot_supply_cached_evidence_even_if_the_files_exist(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp).resolve())
            cache = object.__new__(content.Cache)
            cache.layout = layout
            for assessment in ({}, {"runnerFailures": [{"role": "phones", "reason": "runner-failed"}]}):
                flags = {"errors": [], "assessment": assessment}
                with mock.patch("qc.lanes._load_run", return_value=(flags, {}, {}, True, {})), \
                        self.assertRaises(multimodal.MultimodalError):
                    cache.retained("run", "korean")

    def test_exact_bytes_bound_to_a_content_range_not_an_inserted_pause(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            full, clip = home / "full.wav", home / "part.wav"
            raw = bytes([1, 2, 0, 0, 3, 4, 5, 6, 0, 0])
            with wave.open(str(full), "wb") as writer:
                writer.setparams((1, 2, 24000, 0, "NONE", ""))
                writer.writeframes(raw)
            content._slice(full, 2, 4, clip, create=True)
            content._slice(full, 2, 4, clip, create=False)
            with wave.open(str(clip), "rb") as reader:
                self.assertEqual(reader.readframes(2), raw[4:8])
            with self.assertRaises(FileExistsError):
                content._slice(full, 2, 4, clip, create=True)
            for a, b in ((1, 3), (2, 6), (0, content.MAX_FRAMES + 1), (0, 0)):
                with self.assertRaises(multimodal.MultimodalError):
                    content._slice(full, a, b, clip, create=False)
            clip.unlink()
            clip.symlink_to(full)
            with self.assertRaises(multimodal.MultimodalError):
                content._slice(full, 0, 5, clip, create=False)

    def test_support_requires_both_tracks_and_the_same_terminal_span(self):
        last = {"unmatchedBoth": 16, "units": 18}
        tracks = {"phones": {"tailSeconds": 6.0}, "phonesB": {"tailSeconds": 7.0}}
        regions = {"lastSentence": last, "lastThree": last}
        self.assertEqual(speech_support.ending(tracks, regions), "review")
        self.assertEqual(speech_support.ending({"phones": tracks["phones"]}, regions), "unavailable")
        self.assertEqual(speech_support.ending(tracks, dict(regions, lastThree=None)), "unavailable")
        self.assertEqual(speech_support.ending(tracks, dict(regions, lastThree=dict(last, units=96))), "noTrigger")
        self.assertEqual(content.content_review(dict(regions, lastThree=dict(last, units=96))), "review")
        self.assertEqual(content.content_review({"lastSentence": {"units": 10, "unmatchedBoth": 7}}), "noTrigger")
        self.assertEqual(content.content_review({"lastSentence": {"units": 18, "unmatchedBoth": 8}}), "noTrigger")
        self.assertEqual(content.content_review({"lastSentence": {"units": 16, "unmatchedBoth": 8}}), "review")
        self.assertEqual(content.content_review({"lastSentence": None}), "unavailable")


class KoreanBlockTests(unittest.TestCase):
    def setUp(self):
        self.request = {"speaker": "test", "language": "korean"}
        self.span = long_form_spans.Span("ab", 0, 2, 9, "part")
        self.item = {"generationID": "id", "usedStreaming": False, "finishReason": "failed",
                     "notes": {"nativeRuntimeFailureCode": "audio.quality_rejected"},
                     "audioQC": {"writtenOutputVerdict": "fail", "flags": ["dropout: example"],
                                 "durationSeconds": 5.0, "longestSilenceMS": 2500, "longestSilenceStartMS": 1000},
                     "requestReceipt": {"language": "korean", "finalModelLanguage": "korean", "generationID": "id",
                                        "normalizedTargetTextDigest": store.sha256_text("ab"), "streaming": False,
                                        "normalizedTargetTextCharacters": 2, "retryAttempt": 0, "seed": 9,
                                        "speakerID": "test", "conditioningMode": "custom_voice",
                                        "modelIntegrityManifestDigest": "digest", "speechTokenizerDigest": "a",
                                        "modelRuntimeIdentity": {}, "samplingPolicy": {"effectiveSeed": 9}}}

    def test_rejection_requires_an_exact_request_and_failed_terminal(self):
        result = block._terminal(self.item, self.request, self.span, 1, None)
        self.assertEqual(result["categories"], ["dropout"])
        self.assertEqual(result["writtenQC"], "fail")
        self.assertNotIn("example", json.dumps(result))
        for part, key, value in (("requestReceipt", "normalizedTargetTextDigest", "x"),
                                 ("requestReceipt", "retryAttempt", 1), ("requestReceipt", "seed", 8),
                                 ("audioQC", "writtenOutputVerdict", "warn"),
                                 ("audioQC", "longestSilenceStartMS", -1),
                                 ("notes", "nativeRuntimeFailureCode", "other")):
            with self.subTest(key=key), self.assertRaises(multimodal.MultimodalError):
                item = copy.deepcopy(self.item)
                item[part][key] = value
                block._terminal(item, self.request, self.span, 1, None)

    def test_recovered_second_segment_must_link_to_its_own_generation(self):
        self.item["finishReason"] = "eos"
        self.item["audioQC"]["writtenOutputVerdict"] = "warn"
        saved = {"generationID": "ID", "effectiveSeed": "9", "durationSeconds": 5.0, "segmentID": "part"}
        self.assertEqual(block._terminal(self.item, self.request, self.span, 1, saved)["index"], 1)
        for change in ({"generationID": "first"}, {"effectiveSeed": "10"}, {"durationSeconds": 4.8}):
            with self.assertRaises(multimodal.MultimodalError):
                block._terminal(self.item, self.request, self.span, 1, saved | change)
        with self.assertRaises(multimodal.MultimodalError):
            block._terminal(self.item, self.request, self.span, 0, saved)

    def test_duplicate_terminals_and_causes_cannot_be_silently_merged(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            path = root / "data/diagnostics/engine/generations.jsonl"
            path.parent.mkdir(parents=True)
            value = json.dumps(self.item) + "\n"
            path.write_text(value)
            self.assertEqual(set(block._terminals(root)), {9})
            path.write_text(value * 2)
            with self.assertRaises(multimodal.MultimodalError):
                block._terminals(root)
