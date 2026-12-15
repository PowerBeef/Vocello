"""Public same-speaker study. All fixtures are synthetic and stay off the model lane."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import clone_isolation, clone_speaker as study, store  # noqa: E402


class SameSpeakerTests(unittest.TestCase):
    def test_registration_is_pinned_to_pilot(self):
        layout = store.Layout()
        rule = store.read_json(layout.config / study.CONTRACT)
        self.assertTrue(rule["neverGates"])
        self.assertEqual(rule["binding"]["pilotSHA256"], study.identity(store.read_json(layout.config / rule["pilot"])))

    def test_same_speaker_selection_excludes_controls_duplicates_and_unrelated_people(self):
        original = {"speaker": "s", "sampleRate": 24000, "language": "english", "split": "dev", "gender": "x",
                    "durationSeconds": 12, "clipID": "o", "wavSHA256": "o", "text": "orig", "clippedSamples": 0}
        def clip(i, **extra):
            return {**original, "clipID": i, "wavSHA256": i, "text": i, **extra}
        rows = [original, clip("held"), clip("text", text="Held!"), clip("other", speaker="b"),
                clip("test", split="test"), clip("clip", clippedSamples=1), clip("tiny", durationSeconds=9.999),
                clip("dup", duplicates=["d"]), clip("y", durationSeconds=13), clip("x", durationSeconds=11),
                clip("later", durationSeconds=14)]
        def choose(candidates):
            return study._choose(original, candidates, {"held", "o"}, {study._key("english", "held")})
        for pool in (rows, rows[::-1]):
            self.assertEqual([r["clipID"] for r in choose(pool)], ["x", "y"])
        with self.assertRaises(ValueError):
            choose(rows[:-2])

    def test_source_coverage_language_and_late_voice_abstain_without_replacement(self):
        tracks = {"phones": {"confidentAfter": 2}, "phonesB": {"confidentAfter": 2}}
        source = {"rates": [0.25, 0.0], "usable": 2, "truncated": [False, False], "margin": 0.3, "edges": "whole",
                  "phones": tracks, "voicedAfterSeconds": {"pitchA": 0.1, "pitchB": 0.3}, "identifiedTarget": [True, None]}
        self.assertEqual(study._eligible(source), [])
        for reason, changed in (("late", {"voicedAfterSeconds": {"pitchA": 0.2, "pitchB": 0.3}}),
                                ("anchor", {"margin": 0}), ("coverage", {"edges": "partial"}),
                                ("coverage", {"phones": {}}), ("language", {"identifiedTarget": [None, None]}),
                                ("language", {"identifiedTarget": [True, False]}), ("text", {"rates": [0.251, 0]}),
                                ("text", {"truncated": [True, False]})):
            with self.subTest(reason=reason):
                self.assertIn(reason, study._eligible({**source, **changed}))

    def test_reproduction_first_then_both_seeds_and_old_content_for_each_eligible_speaker(self):
        def cells(seed):
            return [{"request": {"referenceLanguage": "english", "voice": str(i % 3), "text": str(i), "seed": seed + i},
                     "reference": {"audioSHA256": "old"}} for i in range(7)]
        pilot = [(name, clone_isolation.TEXT, cells(seed)) for name, seed in (("base", 10), ("repeat", 10), ("noise", 20))]
        alt = {str(i): {"voice": f"alt{i}", "language": "english", "audioSHA256": "new", "clipID": i,
                        "transcript": "script", "source": "corpus"} for i in range(3)}
        groups = study._cells(pilot, alt)
        self.assertEqual(groups[:3], pilot)
        self.assertEqual(sum(len(entries) for _, _, entries in groups), 35)
        for i, seed in enumerate((10, 20)):
            self.assertEqual([e["request"]["seed"] for e in groups[3+i][2]], list(range(seed, seed+7)))
            self.assertEqual([e["request"]["text"] for e in groups[3+i][2]], [str(j) for j in range(7)])
        checked = {f"alt{i}": {"heldFor": [] if i == 0 else ["coverage"]} for i in range(3)}
        partial = study._filtered(groups, checked)
        self.assertEqual([len(entries) for _, _, entries in partial], [7, 7, 7, 3, 3])
        checked["alt0"]["heldFor"] = ["anchor"]
        self.assertEqual(study._filtered(groups, checked), pilot)

    def test_matched_anchor_is_separate_from_enrollment_and_refusals(self):
        a = {"seedSet": 40, "ordinal": 4, "requestSHA256": "x", "enrollmentSHA256": "a", "outcome": "generated",
             "mode": "text", "gross": True, "usable": 2, "bothOther": True, "bothSource": False, "warned": False,
             "truncated": [False, False], "rates": [1, 1], "duration": 5.0, "anchorSimilarity": 0.6,
             "anchorFirst": True, "wholeSimilarity": 0.75, "worst": None}
        b = dict(a, enrollmentSHA256="b", anchorSimilarity=0.5, wholeSimilarity=0.8, rates=[0, 0], gross=False)
        refused = dict(b, outcome="refused", gross=True, seedSet=41)
        row = study._changes([(a, b), (dict(a, seedSet=41, gross=False), refused)])
        self.assertEqual((row["newRefusals"], row["newGross"], row["resolvedGross"]), (1, 1, 1))
        self.assertEqual((row["anchor"]["lower"], row["own"]["higher"], row["worstSupported"]["pairs"]), (1, 1, 0))
        with self.assertRaises(ValueError):
            study._changes([(a, dict(b, seedSet=41))])
