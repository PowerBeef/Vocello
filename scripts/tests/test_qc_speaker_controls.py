"""Deterministic controls for open- and closed-set speaker checks."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import calibrate, speaker_controls as study, store  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class SpeakerControlTests(unittest.TestCase):
    def test_fill_checks_every_control_before_running_only_the_speaker_model(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            layout = store.Layout(root)
            folder = root / "build/cache/audio-qc-corpora"
            folder.mkdir(parents=True)
            clip = folder / "control.wav"
            clip.write_bytes(b"input")
            link = folder / "link.wav"
            link.symlink_to(clip)
            sample = {"audio": str(clip), "audioSHA256": store.audio_sha256(clip)}
            cache = Mock(evaluators={"speaker": {"id": "local"}})
            valid = {"status": "ok", "model": "local"}
            with (patch.object(study.models, "verify_models") as verify,
                  patch.object(study.korean_content, "_evaluate", return_value={}) as evaluate):
                for invalid in (dict(sample, audioSHA256="changed"), dict(sample, audio=str(link)),
                                dict(sample, audio=str(root / "unrelated.wav"))):
                    with self.assertRaises(MultimodalError):
                        study._fill(layout, cache, [sample, invalid])
                    evaluate.assert_not_called()
                verify.assert_not_called()
                for rows in ([], [valid, dict(valid, status="missing")], [valid, dict(valid, model="other")]):
                    verify.return_value = rows
                    with self.assertRaises(MultimodalError):
                        study._fill(layout, cache, [sample])
                    evaluate.assert_not_called()
                verify.return_value = [dict(valid, path=str(i)) for i in range(15)]
                study._fill(layout, cache, [sample])
                verify.assert_called_with(layout, [cache.evaluators["speaker"]])
                evaluate.assert_called_once_with(layout, cache, ("speaker",), [sample])
            with self.assertRaises(MultimodalError):
                study.analyze(layout, "controls", "test", create=False, fill=True)

    @staticmethod
    def row(k, person, script, language="english"):
        who = f"human:source:{person}"
        return {"audioSHA256": study.identity(k), "family": who, "voice": who, "language": language, "text": script,
                "mode": "human", "control": True, "reference": None, "referenceSHA256": None}

    def test_cross_language_ids_singletons_and_repeated_scripts_are_not_independent_trials(self):
        rows = [self.row(k, k // 2, str(k), "french" if k == 1 else "english") for k in range(7)]
        rows.append(self.row(7, 3, "６."))
        groups, counts = study._groups(rows)
        self.assertEqual(study._groups(rows[::-1]), (groups, counts))
        self.assertEqual(counts["multipleLanguages"], 1)
        self.assertEqual(counts["repeatedScriptExcluded"], 1)
        self.assertEqual(counts["familiesWithPairs"], 2)
        self.assertEqual(counts["familiesWithoutPairs"], 1)
        self.assertEqual(len({v["audioSHA256"] for g in groups.values() for p in g.values() for v in p}), 4)
        for bad in (rows[0], dict(self.row(8, 4, "8"), mode="clone"), dict(self.row(9, 4, "9"), control=False)):
            with self.assertRaises(MultimodalError):
                study._groups([*rows, bad])

    def test_same_bank_with_and_without_expected_speaker_and_missing_inputs(self):
        pair = np.array([1., 0.])
        other = np.array([0., 1.])
        bank = {str(i): other for i in range(8)}
        target = bank | {"target": pair}
        self.assertEqual(study._trial("target", target, pair),
                         {"match": 1., "oneRival": 0., "strongestRival": 0., "rank": "first"})
        self.assertIsNone(study._trial("target", target, None))
        self.assertIsNone(study._trial("target", target | {"1": None}, pair))
        self.assertIsNone(study._trial("target", bank, pair))
        for query, rank in ((other, "other"), (pair + other, "tie")):
            trial = study._trial("target", target, query)
            if trial is None:
                self.fail("full bank")
            self.assertEqual(trial["rank"], rank)

    def test_cut_ties_missing_rows_and_held_out_scores(self):
        def score(v):
            return {"strongestRival": v, "oneRival": 0., "match": .5, "rank": "first" if v < .5 else "tie"}

        def item(v, half=calibrate.CALIBRATION):
            return {"whole": score(v), "middle4s": None, "language": "english", "split": half}
        self.assertIsNone(study._cut([score(.1)] * 99 + [None] * 50))
        data = [item(.5)] * 6 + [item(.4)] * 94 + [item(1., calibrate.CHECK)] * 30
        report = study._summarize(data, {})["views"]
        self.assertEqual(report["whole"]["cutExclusive"], .5)
        self.assertEqual(report["whole"]["calibration"]["atCut"]["acceptedAbsent"], 0)
        self.assertEqual(report["whole"]["check"]["atCut"]["acceptedAbsent"], 30)
        self.assertEqual(report["whole"]["check"]["atCut"]["missedTarget"], 30)
        self.assertIsNone(report["middle4s"]["check"]["atCut"])
        self.assertEqual(report["middle4s"]["check"]["unavailable"], 30)

    def test_middle_is_a_complete_fixed_window_chosen_by_time_without_scoring(self):
        data = {"whole": [1., 0.],
                "windows": [{"start": i, "end": i + 4, "embedding": [i, 1.]} for i in range(3)]}
        np.testing.assert_array_equal(study._views(data, 6.)["middle4s"], np.array([1., 1.]) / np.sqrt(2))
        self.assertIsNone(study._views(data, 3.9)["middle4s"])
        self.assertIsNone(study._views(data, 5.)["middle4s"])
        for bad in (None, [1., np.nan], [0., 0.], [[1., 2.]]):
            self.assertIsNone(study._vector(bad))
