"""Independent exhaustive tracebacks and bounded synthetic audio. Never synthesize or play."""

from __future__ import annotations

from itertools import product
from pathlib import Path
import sys
import unittest

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import speech_support as support, text_coverage as text  # noqa: E402


def best_paths(left, right):
    """Enumerate every edit script independently of the production DP."""
    paths = []
    def visit(i, j, ops):
        if i == len(left) and j == len(right):
            paths.append(ops)
        if i < len(left):
            visit(i + 1, j, ops + (text.DELETE,))
        if j < len(right):
            visit(i, j + 1, ops + (text.INSERT,))
        if i < len(left) and j < len(right):
            visit(i + 1, j + 1, ops + (text.MATCH if left[i] == right[j] else text.SUBSTITUTE,))
    visit(0, 0, ())
    cost = min(len(p) - p.count(text.MATCH) for p in paths)
    return [p for p in paths if len(p) - p.count(text.MATCH) == cost]


class AlignmentTests(unittest.TestCase):
    def test_every_decision_and_internal_cut_on_all_small_strings(self):
        words = [list(v) for n in range(1, 4) for v in product("ab", repeat=n)]
        for ref, heard in product(words, repeat=2):
            paths = best_paths(ref, heard)
            align = text.Alignment(ref, heard)
            summary = align.summary({})
            for key, kind in (("deletions", text.DELETE), ("insertions", text.INSERT),
                              ("substitutions", text.SUBSTITUTE)):
                counts = [p.count(kind) for p in paths]
                self.assertEqual(summary[key], [min(counts), max(counts)])
            possible = bytearray(len(ref))
            windows = {}
            for path in paths:
                progress = [0]
                for step in path:
                    if step != text.INSERT:
                        possible[progress[-1]] |= step
                    progress.append(progress[-1] + int(step != text.INSERT))
                for i, a in enumerate(progress):
                    for j, b in enumerate(progress):
                        if a >= b or (not a and i) or (b == len(ref) and j != len(path)):
                            continue
                        ops = path[i:j]
                        windows.setdefault((a, b), []).append((len(ops) - ops.count(text.MATCH), ops.count(text.DELETE)))
            self.assertEqual(align.options, possible)
            for span, costs in windows.items():
                bounds = align.bounds(*span)
                for index, field in enumerate(("edits", "deletions")):
                    values = [v[index] for v in costs]
                    self.assertEqual(bounds[field], [min(values), max(values)])

    def test_ambiguous_deletion_is_never_pinned_to_one_token(self):
        aligned = text.Alignment(list("aaa"), list("aa"))
        self.assertEqual(list(aligned.options), [text.MATCH | text.DELETE] * 3)
        self.assertEqual(aligned.bounds(1, 2)["edits"], [0, 1])
        output = {"text": "one red three"}
        result = text.compare("one two three", "english", 3.0, dict(asrA=output, asrB=output))
        self.assertEqual(result["joint"]["middle"]["forcedSubstitutionBoth"], 1)
        self.assertEqual(result["joint"]["middle"]["forcedDeletionBoth"], 0)
        self.assertEqual(result["recognizers"]["asrA"]["edits"], 1)

    def test_unreliable_or_overlong_recognitions_abstain(self):
        for other in ({}, {"text": ""}, {"text": "!"}, {"text": "abc", "truncated": True},
                      {"text": "a" * 5000}, {"text": "abc", "words": [{"start": 0, "end": 5}]},
                      {"text": "abc", "languageWindows": [{"start": 0, "end": 1}]},
                      {"text": "abc", "words": [{"start": -1, "end": 1}]},
                      {"text": "abc", "words": [{"start": float("nan"), "end": 1}]}):
            result = text.compare("abc", "korean", 2, {"asrA": {"text": "a"}, "asrB": other})
            self.assertIsNone(result["joint"])
            self.assertIsNotNone(result["recognizers"]["asrA"])
        with self.assertRaises(ValueError):
            text.Alignment(["x"] * 1001, ["x"] * 1000)
        with self.assertRaises(ValueError):
            text.Alignment(["x"], ["x"]).bounds(0, 2)

    def test_sentence_punctuation_and_normalized_progress(self):
        result = text.regions("가나. 다? 라! 마바。 ", "korean")
        self.assertEqual(result["lastThree"], (2, 6))
        self.assertEqual(result["lastSentence"], (4, 6))
        self.assertEqual(result["last"], (4, 6))
        self.assertEqual(text.regions("?", "english"), {})


class AcousticTests(unittest.TestCase):
    rate = 1000
    script = "가나다라마. 바사아자차. 카타파하."

    def setUp(self):
        # Deterministic nonzero room tone after a short active region.
        self.audio = np.r_[np.full(3000, 0.1), np.full(7000, 0.0003)]
        self.words = {"text": "가나다"}
        self.phones = {"frameSeconds": 0.02, "frames": 500, "phones": [{"phone": "a", "start": 0.0, "end": 3.0}]}
        self.outputs = {"asrA": self.words, "asrB": self.words, "phones": self.phones, "phonesB": self.phones}

    def evaluate(self, samples=None, **changes):
        return support.assess(self.script, "korean", self.audio if samples is None else samples, self.rate,
                              {**self.outputs, **changes})

    def test_omitted_terminal_phrase_with_nonzero_tail_and_gain_variation(self):
        for scale in (1.0, 0.1, 0.01):
            result = self.evaluate(self.audio * scale)
            self.assertEqual(result["terminalReview"], "review")
            self.assertEqual(result["acoustics"]["relativeLowEnergy"]["any"]["seconds"], 7)
            self.assertEqual(result["acoustics"]["tracks"]["phones"]["tailSeconds"], 7)

    def test_quiet_speech_breath_pauses_and_a_last_syllable(self):
        full = {"text": self.script}
        for tail in (0.0, 0.001, 0.015):
            quiet = np.r_[np.full(3000, 0.1), np.full(7000, tail)]
            self.assertEqual(self.evaluate(quiet, asrA=full)["terminalReview"], "noTrigger")
            self.assertEqual(self.evaluate(quiet * 0.005, asrA=full, asrB=full)["terminalReview"], "noTrigger")
        late = dict(self.phones, phones=self.phones["phones"] + [{"phone": "i", "start": 9.9, "end": 9.94}])
        self.assertEqual(self.evaluate(phonesB=late)["terminalReview"], "noTrigger")
        gap = np.r_[self.audio[:8000], self.audio[:2000]]
        result = support.acoustic(gap, self.rate, self.outputs)
        self.assertEqual(result["lowEnergy"]["-50"]["interior"]["seconds"], 5)
        skipped = support.acoustic(gap, self.rate, self.outputs, ((3000, 8000),))
        self.assertEqual(skipped["lowEnergy"]["-50"]["interior"]["seconds"], 0)
        with self.assertRaises(ValueError):
            support.acoustic(gap, self.rate, {}, ((50, 10001),))

    def test_bad_or_incomplete_tracks_abstain(self):
        for broken in ({}, {"phones": []}, dict(self.phones, frames=200), dict(self.phones, truncated=True),
                       dict(self.phones, frames=True), dict(self.phones, frameSeconds=float("inf")),
                       dict(self.phones, phones=[{"start": 1, "end": 12, "phone": "u"}]),
                       dict(self.phones, phones=self.phones["phones"] * 2)):
            self.assertEqual(self.evaluate(phones=broken)["terminalReview"], "unavailable")
        self.assertEqual(self.evaluate(asrB={})["terminalReview"], "unavailable")
        self.assertIsNone(support.track(dict(self.phones, frames=6000), 150.0))

    def test_low_support_cannot_remove_the_worst_window(self):
        speaker = {"whole": [1, 0], "windows": [{"start": 0, "end": 2, "embedding": [1, 0]},
                                                {"start": 7, "end": 9, "embedding": [0, 1]}]}
        row = self.evaluate(speaker=speaker)["acoustics"]["speaker"]
        self.assertEqual(row["worst"]["similarity"], 0)
        self.assertEqual(row["worstSupported"]["similarity"], 1)
        self.assertEqual(row["lowSupport"], 1)
        absent = self.evaluate(phonesB={}, speaker=speaker)["acoustics"]["speaker"]
        self.assertIsNone(absent["lowSupport"])
        self.assertIsNone(absent["worstSupported"])
