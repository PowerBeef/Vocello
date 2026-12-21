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

from qc.clone_endings import shared_ending  # noqa: E402
from qc.phrase_evidence import paired_edges, shared_phrase  # noqa: E402


def evidence(text, pieces=None, *, first=None):
    items = text.split() if pieces is None else pieces
    seconds = float(len(items))
    words = [{"text": token, "start": i, "end": i + 1} for i, token in enumerate(items)]
    track = {"frames": int(50 * seconds), "frameSeconds": .02,
             "phones": [{"phone": "a", "start": .02, "end": seconds - .02}]}
    return seconds, {"asrA": {"text": first if first is not None else text},
                     "asrB": {"text": text, "words": words}, "phones": track, "phonesB": deepcopy(track)}


class PhraseEvidenceTests(unittest.TestCase):
    def test_longer_ending_keeps_identical_words_and_the_original_end(self):
        text = "one two three four five six seven"
        left, right = evidence(text), evidence(text)
        for i, row in enumerate(right[1]["asrB"]["words"]):
            row.update(start=i * .75, end=(i + 1) * .75)
        for seconds, first in [(3.0, 3), (4.5, 1)]:
            result = shared_ending(text, "english", left, right, minimum=seconds)
            self.assertTrue(result["neverGates"])
            self.assertEqual(result["timing"], "strict")
            ending = result["ending"]
            self.assertEqual((ending["start"], ending["end"]), (first, 7))
            self.assertEqual([(r["start"], r["end"]) for r in ending["regions"]],
                             [(first, 7), (.75 * first, 5.25)])
            self.assertNotIn("seven", json.dumps(result))

    def test_ending_cannot_use_interior_duplicate_or_missing_final_words(self):
        text = "one two three four"
        for other in (evidence("one two three"), evidence(text, first=text + " five"),
                      evidence(text, first=text + " " + text)):
            self.assertIsNone(shared_ending(text, "english", evidence(text), other, minimum=3.)["ending"])
        self.assertIsNone(shared_ending(text, "english", evidence(text), evidence(text), minimum=4.5)["ending"])

    def test_regrouped_duration_does_not_split_a_timing_fragment(self):
        text = "one two three four five"
        # The start of "three" lies inside the recorded fragment "twothree".
        other = evidence(text, ["one", "twothree", "four", "five"])
        result = shared_ending(text, "english", evidence(text), other, minimum=3.)
        self.assertEqual(result["timing"], "regrouped")
        self.assertEqual(result["ending"]["start"], 1)
        other[1]["asrB"]["words"][1]["text"] = "twosix"
        self.assertIsNone(shared_ending(text, "english", evidence(text), other, minimum=3.)["ending"])

    def test_both_phone_tracks_must_cover_the_ending(self):
        text = "one two three four five"
        arm = evidence(text)
        arm[1]["phonesB"]["phones"][0]["end"] = .04
        self.assertTrue(shared_phrase(text, "english", arm, arm)["phrase"]["final"])
        self.assertIsNone(shared_ending(text, "english", arm, arm, minimum=3.)["ending"])
        arm[1]["phonesB"]["truncated"] = True
        self.assertIsNone(shared_ending(text, "english", arm, arm, minimum=3.)["timing"])
        for invalid in (True, 1.49, float("nan"), 61.):
            with self.assertRaises(ValueError):
                shared_ending(text, "english", arm, arm, minimum=invalid)

    def test_disjoint_edges_and_equal_time_windows(self):
        text = "one two red green blue gold"
        arm = evidence(text)
        other = evidence(text)
        # Faster opening forces the same extra word on both recordings.
        for i, item in enumerate(other[1]["asrB"]["words"]):
            item.update(start=i * .7, end=(i + 1) * .7)
        result = paired_edges(text, "english", arm, other)
        self.assertTrue(result["neverGates"])
        self.assertEqual(result["opening"]["end"], 3)
        self.assertEqual(result["phrase"]["start"], 3)
        for bounds in result["fixed"]:
            self.assertLessEqual(bounds["opening"][1], bounds["ending"][0])
            for start, end in bounds.values():
                self.assertAlmostEqual(end - start, 1.5)
        self.assertNotIn("blue", json.dumps(result, allow_nan=False))

    def test_no_credit_for_overlap_insertion_missing_ending_or_regrouping(self):
        text = "red blue green yellow"
        arm = evidence(text)
        for candidate in (evidence("orange " + text), evidence(text, first="orange " + text),
                          evidence("red blue green"), evidence(text, ["r", "ed", "blue", "green", "yellow"]),
                          evidence("red blue red blue green yellow")):
            result = paired_edges(text, "english", arm, candidate)
            self.assertIsNone(result["opening"])
            self.assertIsNone(result["fixed"])
        short = "one two three"
        self.assertIsNone(paired_edges(short, "english", evidence(short), evidence(short))["fixed"])

    def test_no_fixed_window_when_opening_lacks_phone_support(self):
        text = "red blue green yellow"
        arm = evidence(text)
        for key in ("phones", "phonesB"):
            arm[1][key]["phones"][0]["start"] = 2.1
        result = paired_edges(text, "english", evidence(text), arm)
        self.assertTrue(result["phrase"]["final"])
        self.assertIsNone(result["opening"])
        self.assertIsNone(result["fixed"])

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
