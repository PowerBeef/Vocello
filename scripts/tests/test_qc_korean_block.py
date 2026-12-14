"""Korean block diagnostics must preserve output failures even on overlapping batch work."""

from __future__ import annotations

import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_block as block, long_form_spans, multimodal, store  # noqa: E402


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
