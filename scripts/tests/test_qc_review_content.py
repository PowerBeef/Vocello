"""Content diagnostics never turn partial recognition into a usable full-file reading."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import multimodal, review_content as review, store  # noqa: E402


def outputs(a: str, b: str) -> dict[str, dict[str, object]]:
    return {"asrA": {"text": a, "language": "english"}, "asrB": {"text": b, "language": "english"}}


class ContentReviewTests(unittest.TestCase):
    def test_substitutions_and_strict_boundary_keep_language_labels_separate(self):
        take = {"text": "ab cd", "language": "french"}
        evidence = outputs("ab uv", "xy cd")
        self.assertEqual(review.classify(take, 1, evidence), ("bothHigh", True, "outOfScope"))
        evidence["asrA"].update(text="ab cd", language="unknown")
        self.assertEqual(review.classify(take, 1, evidence), ("split", False, "outOfScope"))
        evidence["asrB"]["text"] = "ab cd"
        self.assertEqual(review.classify(take, 1, evidence), ("below", False, "outOfScope"))

    def test_caps_missing_invalid_times_and_empty_readings(self):
        take = {"text": "a b c", "language": "french"}
        for other, expected in (({"truncated": True}, "truncated"), ({"text": ""}, "unavailable"),
                                ({"text": "..."}, "unavailable"),
                                ({"words": [{"start": 0, "end": 5}]}, "unavailable")):
            evidence = outputs("x", "y")
            evidence["asrA"].update(other)
            self.assertEqual(review.classify(take, 1, evidence), (expected, False, "unavailable"))
        self.assertEqual(review.classify(take, 1, {})[0], "unavailable")

    def test_terminal_loss_can_escape_whole_file_threshold(self):
        head, end = "가" * 32, "나" * 10
        source = {"language": "korean", "text": head + ". " + end}
        evidence = outputs(head, head)
        self.assertEqual(review.classify(source, 1, evidence)[::2], ("below", "review"))
        evidence["asrB"]["text"] = head + end
        self.assertEqual(review.classify(source, 1, evidence)[-1], "noTrigger")
        self.assertEqual(review.classify(dict(source, text=head + end), 1, evidence)[-1], "outOfScope")

    def test_row_counts_selection_and_alert_overlap_without_control_leakage(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "sample.wav"
            with wave.open(str(path), "wb") as dst:
                dst.setparams((1, 2, 24000, 0, "NONE", ""))
                dst.writeframes(b"\x01\x00" * 2400)
            base = {"audio": str(path), "audioSHA256": store.sha256_file(path), "text": "a b", "language": "french"}
            takes = [dict(base, token=key, control=(key == "z")) for key in "abcz"]
            cache = Mock(digests={})
            cache.read.side_effect = [outputs("c d", "c d"), outputs("a b", "a b"), {}]
            plan = {"takes": [takes[0], takes[3]], "flags": {
                k: {"assessment": {"content.asr": {"decision": "pass"}},
                    "flags": [{"level": "warn" if k == "b" else "report-only"}]} for k in "abc"}}
            summary = review.summarize(takes, plan, cache)
            self.assertEqual(cache.read.call_count, 3)
            self.assertEqual(summary["controlsExcluded"], 1)
            self.assertEqual(summary["fullEdits"]["bothHigh"]["contentPass"], 1)
            self.assertEqual(summary["fullEdits"]["unavailable"]["rows"], 1)
            self.assertEqual(summary["bothNonTarget"]["rows"], 2)
            self.assertEqual(summary["reviewUnion"], {"rows": 3, "selected": 1, "noWarnOrFail": 2, "contentPass": 3})
            path.write_bytes(b"changed")
            with self.assertRaises(multimodal.MultimodalError):
                review.summarize(takes, plan, cache)
