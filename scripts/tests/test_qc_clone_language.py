"""Keep prompted speech recognition diagnostic, local and blind to all target words."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock

import quality_screen as screen
from qc import clone_language as probe, crossed_clone as study, language_probe, voice_plan as plan
from qc.review_contract import MultimodalError


class CloneLanguageTests(unittest.TestCase):
    def setUp(self):
        self.words = {"x": ("french", "a b"), "y": ("french", "c d"), "z": ("french", "e f"),
                      "k": ("korean", "u v")}
        self.outputs = {r: {"reading": "a b", "limited": False} for r in probe.ROLES}
        self.sample = {"row": {"text": "a b", "audio": "clip", "audioSHA256": "digest", "reference": "source"},
                       "state": {"content": "dualSevere", "seconds": 3., "votes": "target/source"},
                       "pair": "p1", "script": "x", "route": plan.ROUTES[1], "language": "french"}
        self.sound = {"within": "correct", "global": "split"}

    def test_inputs_and_negative_controls(self):
        self.assertEqual(probe._input(self.sample), {"audio": "clip", "audioSHA256": "digest", "language": "french"})
        target = probe._result(self.sample, self.outputs, self.words, self.sound)
        self.assertEqual(target["after"], "dualExact")
        self.assertEqual(target["decoy"], 0)
        control = probe._result({**self.sample, "route": "negative", "script": "k"}, self.outputs, self.words,
                                self.sound)
        self.assertEqual(control["matched"], 1)
        self.assertEqual(control["response"], {"dualExact": 1, "dualSevere": 2})
        rival = probe._result({**self.sample, "script": "z"}, self.outputs, self.words, self.sound)
        self.assertEqual((rival["after"], rival["decoy"]), ("dualSevere", 1))
        self.outputs["asrA"]["limited"] = True
        self.assertEqual(probe._result(self.sample, self.outputs, self.words, self.sound)["after"], "NOT_ASSESSED")

    def test_worker_cannot_take_a_prompt_or_unrelated_recording(self):
        self.assertEqual(tuple(language_probe.MODELS.values()), screen.ASR_MODELS)
        with TemporaryDirectory() as d:
            repo = Path(d).resolve()
            model = repo / "build/cache/qc/models" / screen.ASR_MODELS[0]
            model.mkdir(parents=True)
            clip = repo / "build/private/qc/multimodal/example/reuse/in.wav"
            item = {**probe._input(self.sample), "audio": str(clip)}
            job = {"role": "asrA", "modelDir": str(model), "options": {}, "items": [item]}
            language_probe._validate(job, repo)
            for changed in ({"items": [dict(item, text="unexpected")]}, {"options": {"context": "unexpected"}},
                            {"items": [dict(item, audio=str(repo / "other.wav"))]}, {"role": "asrB"}):
                with self.assertRaises(ValueError):
                    language_probe._validate({**job, **changed}, repo)

    def test_prior_losses_and_new_gains_use_the_same_pair(self):
        transcript = probe._result(self.sample, self.outputs, self.words, self.sound)
        audio = {**transcript, "route": plan.ROUTES[0], "before": "dualExact", "after": "dualEdited"}
        half = {**audio, "pair": "p2"}
        view = probe._summary([audio, transcript, half])["study"]["french"]
        self.assertEqual((view["paired"], view["unpaired"], view["gained"], view["lost"]), (1, 1, 1, 0))
        self.assertEqual(view["transcript"]["sourceEither"]["rescued"], 1)
        self.assertEqual(view["audio"]["all"]["lost"], 2)
        self.assertEqual(view["audio"]["all"]["within"], {"correct": 2})
        with self.assertRaises(MultimodalError):
            probe._summary([audio, transcript, audio])

    def test_missing_foil_and_conflicting_decoders(self):
        x, y = {"a": -3., "b": -2.}, {"a": -4., "b": -1.}
        candidates = {"a", "b"}

        def vote(last):
            return probe._votes({"phones": x, "phonesB": {**y, "b": last}}, candidates)

        self.assertEqual([vote(v) for v in (-1., -5., -4., None)], ["b", "split", "tie", "missing"])

    def test_language_check_cannot_start_a_generation_or_select_unverified_audio(self):
        for args in ({"step": "plan", "language_session": "new"}, {"step": "report", "create_language": True},
                     {"step": "collect", "language_session": "new", "repeat_of": "old", "stage": "reuse"},
                     {"step": "report", "repeat_of": "old", "stage": "references", "language_session": "new"},
                     {"step": "report", "repeat_of": "old", "stage": "reuse", "language_session": "old"}):
            with self.assertRaises(MultimodalError):
                params: dict = args
                study.analyze(Mock(), "s", "r", "p", **params)
