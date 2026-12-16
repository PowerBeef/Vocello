"""Primary and secondary speaker decisions must preserve the same trials and eligible inputs."""
from __future__ import annotations

from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock
import wave

import numpy as np

from qc import calibrate, speaker_verifier, store, verifier_public as public, verifier_voices as voice
from qc import voice_measure, wespeaker_cache as cache, wespeaker_inference as runner
from qc.review_contract import MultimodalError


class VerifierTests(unittest.TestCase):
    def test_abstain_on_tie_or_equal_cutoff_and_ignore_true_when_absent(self):
        self.assertEqual(public.winner([1., .8, .4], .5), 0)
        self.assertEqual(public.winner([.8, .8, .4], .5, absent=True), 1)
        self.assertIsNone(public.winner([.8, .8, .4], .5))
        self.assertIsNone(public.winner([1., .5, .4], .5, absent=True))
        self.assertIsNone(public.winner([1., .8, .8], .5, absent=True))

    def test_require_identical_winners_for_consensus_and_no_evaluation_fit(self):
        dev = [{"split": calibrate.CALIBRATION, "scores": {k: [1., i/100] for k in public.METHODS}}
               for i in range(100)]
        rows = [{"split": calibrate.CHECK,
                 "scores": {"primary": [.96, .97, .2], "secondary": [.88, .6, .98], "average": [.92, .785, .59]}}]
        cuts = public._cuts(dev + 500 * rows)
        self.assertEqual(cuts, dict.fromkeys(public.METHODS, .94))
        rates = public._compare(rows, cuts)["methods"]
        self.assertEqual(rates["agree"]["falseLost"], 1)
        self.assertEqual(rates["agree"]["acceptedAbsent"], 0)
        self.assertEqual(rates["primary"]["wrongPresent"], 1)
        self.assertEqual(rates["secondary"]["wrongPresent"], 1)
        self.assertEqual(rates["agree"]["rejectedPresent"], 1)

    def test_identical_gallery_replays_both_ways(self):
        keys = [str(i) for i in range(12)]
        bank = {p: [{"whole": v}, {"whole": v}] for p, v in zip(keys, np.eye(len(keys)), strict=True)}
        takes = {p: [p + "-a", p + "-b"] for p in keys}
        rows = [{"person": k, "language": "spanish", "split": "a", "takes": takes[k],
                 "whole": {"match": 1., "strongestRival": 0.}} for k in keys]
        vec = {s: bank[k][0]["whole"].tolist() for k in keys for s in takes[k]}
        cases = {("spanish", "a"): bank}
        values = public._assignments(cases, vec, {"trials": rows}, reverse=False)
        self.assertEqual(values, public._assignments(cases, vec, {"trials": rows}, reverse=True))
        for item in values:
            self.assertEqual(item["scores"], dict.fromkeys(public.METHODS, [1.] + [0.] * 8))
        rows[0]["whole"]["match"] = .5
        with self.assertRaises(MultimodalError):
            public._assignments(cases, vec, {"trials": rows}, reverse=False)

    def test_missing_alternative_does_not_make_identification_easier(self):
        group = [{"mode": "clone", "route": "r", "profile": k, "id": str(k),
                  "refLanguage": "french", "stage": "reuse", "cell": "c"} for k in range(2)]
        records = {"0": {"reference": "ref1"}, "1": {"reference": None}}
        choices = voice_measure.galleries(group, records, {"0": {}})
        self.assertEqual(choices, {"0": (0, {0: "ref1", 1: None}, 2)})
        v = [1., 0.]
        self.assertIsNone(voice_measure._rank(v, 0, {0: v, 1: None}, 2))
        self.assertIsNone(voice_measure._rank(v, 0, {0: v}, 2))

    def test_voice_gains_do_not_erase_lost_words(self):
        a = {"status": "generated", "reference": "ref", "matched": "same", "anchor": .7, "second": .5,
             "content": "dualExact", "mode": "clone", "route": voice.voice_plan.ROUTES[0], "key": "X"}
        b = dict(a, anchor=.8, second=.56, content="dualSevere", route=voice.voice_plan.ROUTES[1])
        out = voice._pairs([a, b])
        self.assertEqual(out["exactLostBothHigher"], 1)
        self.assertEqual(voice._pairs([a, dict(b, reference="other")])["changedReference"], 1)
        self.assertEqual(voice._pairs([a, dict(b, status="refused")])["shared"], 0)
        self.assertEqual(voice._pairs([a, dict(b, second=.45)])["bothHigher"], 0)
        with self.assertRaises(MultimodalError):
            voice._pairs([a, dict(b, matched="diff")])

    def test_each_condition_changes_exactly_one_requested_axis(self):
        bank = {x: ([float(x[0]), float(1-x[0])], [float(x[1]), float(1-x[1])])
                for x in voice.product((0, 1), repeat=3)}
        self.assertEqual([[voice._contrast(bank, j, i) for j in range(3)] for i in range(2)],
                         [[0., 1., 1.], [1., 0., 1.]])

    def test_private_files_wrong_model_and_truncated_vectors_are_blocked(self):
        with tempfile.TemporaryDirectory() as name:
            root = Path(name).resolve()
            f = root / "clip.wav"
            pcm = np.arange(9_600, dtype="<i2")
            with wave.open(str(f), "wb") as output:
                output.setparams((1, 2, 16_000, 0, "NONE", "not compressed"))
                output.writeframes(pcm.tobytes())
            digest = store.sha256_file(f)
            signal, rate = runner.signal(f, digest)
            np.testing.assert_array_equal(signal, pcm)
            self.assertEqual(rate, 16_000)
            with self.assertRaises(ValueError):
                runner.signal(f, "x" * 64)
            with self.assertRaises(MultimodalError):
                cache._check_model(f)
            with self.assertRaises(MultimodalError):
                cache.inputs(store.Layout(root), [{"audio": str(f), "control": True, "mode": "human",
                                                   "family": "human:b", "reference": None}], {})
            path = root / "test.bin"
            for seq in ([1.] * 255, [0.] * 256, [np.nan] * 256):
                np.array(seq, dtype="<f4").tofile(path)
                with self.assertRaises(MultimodalError):
                    cache.read_vectors(path, {"a": "a"})
            np.ones(256, dtype="<f4").tofile(path)
            self.assertEqual(cache.read_vectors(path, {"a": "a"}), {"a": [1.] * 256})

    def test_unexpected_sessions_cannot_start_collection(self):
        with self.assertRaises(MultimodalError):
            speaker_verifier.analyze(Mock(), "data", "new", "run", "base",
                                     dict.fromkeys(speaker_verifier.PANELS, "same"), create=True)
