"""Synthetic word and phone times. No audio or model execution."""
from __future__ import annotations

from copy import deepcopy
import json
from pathlib import Path
import sys
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc.phrase_evidence import shared_phrase  # noqa: E402


def evidence(text, pieces=None, *, first=None):
    items = text.split() if pieces is None else pieces
    seconds = float(len(items))
    words = [{"text": token, "start": i, "end": i + 1} for i, token in enumerate(items)]
    track = {"frames": int(50 * seconds), "frameSeconds": .02,
             "phones": [{"phone": "a", "start": .02, "end": seconds - .02}]}
    return seconds, {"asrA": {"text": first if first is not None else text},
                     "asrB": {"text": text, "words": words}, "phones": track, "phonesB": deepcopy(track)}


class PhraseEvidenceTests(unittest.TestCase):
    def test_latest_and_shortest_shared_span_end_to_end(self):
        text = "red blue green yellow"
        result = shared_phrase(text, "english", evidence(text), evidence("red orange blue green yellow"))
        self.assertTrue(result["neverGates"])
        self.assertEqual(result["timing"], "strict")
        span = result["phrase"]
        self.assertTrue(span["final"])
        self.assertEqual((span["start"], span["end"]), (2, 4))
        self.assertEqual([r["start"] for r in span["regions"]], [2, 3])
        self.assertNotIn("green", json.dumps(result, allow_nan=False))

    def test_earlier_match_cannot_clear_missing_or_repeated_ending(self):
        text = "red blue green"
        for variant in (evidence("red blue"), evidence(text, first="red blue"),
                        evidence(text + " yellow")):
            span = shared_phrase(text, "english", evidence(text), variant)["phrase"]
            self.assertFalse(span["final"])
        pair = evidence("red blue red blue")
        self.assertIsNone(shared_phrase("red blue", "english", pair, pair)["phrase"])

    def test_regroup_only_literal_fragments_without_claiming_an_interior_boundary(self):
        text = "sunrise blue"
        arm = evidence(text, ["sun", "rise", "blue"])
        group = shared_phrase(text, "english", arm, evidence(text))
        self.assertEqual(group["timing"], "regrouped")
        self.assertEqual(group["phrase"]["regions"][0]["start"], 0)
        self.assertTrue(group["phrase"]["final"])
        arm = evidence("red blue green", ["redblue", "green"])
        region = shared_phrase("red blue green", "english", arm, arm)["phrase"]
        self.assertEqual((region["start"], region["end"]), (0, 3))
        for parts in (["sun", "raise", "blue"], ["Sun", "rise", "blue"],
                      ["s", "u", "n", "r", "ise", "blue"]):
            self.assertIsNone(shared_phrase(text, "english", evidence(text, parts), arm)["timing"])

    def test_invalid_or_insufficient_time_and_phone_support(self):
        text = "red blue"
        arm = evidence(text)
        for field in ("asrA", "asrB", "phones", "phonesB"):
            broken = deepcopy(arm)
            broken[1][field]["truncated"] = True
            self.assertIsNone(shared_phrase(text, "english", arm, broken)["timing"])
        for end in (0, .4, float("nan"), 1.1):
            a = deepcopy(arm)
            a[1]["asrB"]["words"][0]["end"] = end
            if end == .4:
                a[1]["asrB"]["words"][1].update(start=.4, end=1.49)
            self.assertIsNone(shared_phrase(text, "english", a, arm)["phrase"])
        for role in ("phones", "phonesB"):
            arm[1][role]["phones"][0]["end"] = .04
        self.assertIsNone(shared_phrase(text, "english", arm, arm)["phrase"])
        for language, target in (("chinese", "山水"), ("unknown", text), ("english", "x " * 129)):
            with self.assertRaises(ValueError):
                shared_phrase(target, language, arm, arm)

    def test_missing_track_or_overlong_clip_has_no_timing(self):
        arm = evidence("red blue")
        broken = deepcopy(arm)
        del broken[1]["phonesB"]
        for variant in (broken, (61., arm[1])):
            result = shared_phrase("red blue", "english", arm, variant)
            self.assertIsNone(result["timing"])
            self.assertIsNone(result["phrase"])
