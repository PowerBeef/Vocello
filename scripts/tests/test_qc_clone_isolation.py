"""The Clone probe holds the request constant and keeps observed harms alongside improvements."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_render, clone_isolation as probe, multimodal, store  # noqa: E402


def fixture(seed):
    voices = [{"voice": v, "language": v, "audioSHA256": v, "transcript": "example",
               "clipID": v, "source": "fixture"} for v in ("english", "french")]
    takes = []
    for n in range(1, 93):
        original = n not in (62, 75, 25)
        ref = voices[int(not original)]
        target = "french" if n in (4, 32, 90, 92) else ref["language"]
        takes.append({"text": f"item {n}", "language": target, "takeID": str(n), "scriptID": n,
                      "voice": ref["voice"], "referenceLanguage": ref["language"],
                      "seed": seed * 100 + n, "crossLanguage": ref["language"] != target})
    return {"variant": "speed", "takes": takes, "voices": voices}


class IsolationTests(unittest.TestCase):
    def setUp(self):
        self.rule = store.read_json(store.Layout().config / probe.CONTRACT)
        self.plans = {n: fixture(n) for n in (40, 41)}
        self.cells = probe._cells(self.plans, self.rule)

    def test_every_cell_keeps_target_and_seed_and_repeat_precedes_input_changes(self):
        self.assertTrue(self.rule["neverGates"])
        self.assertEqual([name for name, _, _ in self.cells[:3]], ["base", "repeat", "noise"])
        self.assertEqual(sum(len(rows) for _, _, rows in self.cells), 51)
        self.assertEqual(self.cells[0][2], [dict(r, repeat=0) for r in self.cells[1][2]])
        cases = set()
        for name, mode, rows in self.cells:
            for row in rows:
                n = row["ordinal"]
                original = self.plans[row["seedSet"]]["takes"][n - 1]
                candidate = row["request"]
                for k in ("text", "language", "takeID", "scriptID", "seed"):
                    self.assertEqual(original[k], candidate[k])
                self.assertEqual(candidate["voice"] != original["voice"], name.startswith(("swap", "both")))
                cases.add((n, candidate["seed"], candidate["voice"], mode))
        self.assertEqual(len(cases), 44)
        self.plans[40]["takes"][61]["language"] = "english"
        with self.assertRaises(multimodal.MultimodalError):
            probe._cells(self.plans, self.rule)

    def test_engine_mode_transcript_and_seed_are_bound_before_pairing(self):
        entry = self.cells[0][2][0]
        item = entry["request"]
        receipt = {"generationID": "G", "retryAttempt": 0, "conditioningMode": probe.TEXT,
                   "seedSource": "requested", "seed": item["seed"], "samplingPolicy": {"effectiveSeed": item["seed"]},
                   "language": "english", "finalModelLanguage": "english", "referenceAudioDigest": "english",
                   "normalizedTargetTextCharacters": len(item["text"]),
                   "normalizedTargetTextDigest": store.sha256_text(item["text"]),
                   "referenceTranscriptDigest": store.sha256_text("example"), "referenceTranscriptCharacters": 7}
        def bind(r, mode):
            return probe._request({"generationID": "G", "mode": "clone", "requestReceipt": r}, entry, mode)
        original = bind(receipt, probe.TEXT)
        audio = dict(receipt, conditioningMode=probe.AUDIO, referenceTranscriptCharacters=0)
        with self.assertRaises(multimodal.MultimodalError):
            bind(audio, probe.AUDIO)
        del audio["referenceTranscriptDigest"]
        self.assertEqual(original, bind(audio, probe.AUDIO))
        self.assertNotEqual(original, bind(dict(audio, variation="other"), probe.AUDIO))
        for changes in ({"seed": 2}, {"referenceAudioDigest": "other"}, {"conditioningMode": probe.TEXT},
                        {"referenceTranscriptCharacters": 1}, {"retryAttempt": 1}, {"finalModelLanguage": "french"}):
            with self.assertRaises(multimodal.MultimodalError):
                bind(dict(audio, **changes), probe.AUDIO)

    def test_isolated_enrollment_uses_exclusive_audio_only_flag_and_retains_refusal(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d).resolve()
            sample = base / "sample.wav"
            sample.write_bytes(b"fixture")
            voice = self.plans[40]["voices"][0]
            voice.update(audio=str(sample), audioSHA256=store.audio_sha256(sample))
            ref = self.cells[0][2][0]
            ref["reference"]["audioSHA256"] = voice["audioSHA256"]
            err = {"error": {"code": "generation_failed", "detail": {"reason": "generation.incomplete"}}}
            for mode in (probe.TEXT, probe.AUDIO):
                home = base / mode
                with (patch.object(probe.screen, "CORPORA", base),
                      patch.object(probe.screen, "build_plan", return_value=self.plans[40]),
                      patch.object(bridge_render, "validate_audio_source", return_value=sample),
                      patch.object(bridge_render, "_invoke", side_effect=[(0, {"ok": True}), (1, err)]) as invoke):
                    rows = bridge_render._arm(store.Layout(base), home, Path("fixture"), [ref], base, clone_probe=mode)
                    args, env = invoke.call_args_list[0].args
                    self.assertEqual("--audio-only" in args, mode == probe.AUDIO)
                    self.assertEqual("--transcript" in args, mode == probe.TEXT)
                    self.assertEqual("example" in args, mode == probe.TEXT)
                    self.assertEqual(env[probe.parity.SWITCH], "1")
                    self.assertIn(str(home / "data"), args)
                    self.assertEqual(rows[0]["outcome"], "refused")
                    self.assertEqual(rows[0]["evidence"]["reason"], "generation.incomplete")
                    with self.assertRaises(FileExistsError):
                        bridge_render._arm(store.Layout(base), home, Path("fixture"), [ref], base, clone_probe=mode)
                    self.assertEqual(invoke.call_count, 2)

    def test_experiment_stops_before_next_arm_on_unverified_control(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve() / "session"
            arms = {40: {}, 41: {}}
            error = multimodal.MultimodalError("drift")
            with (patch.object(probe.screen, "arm_identity", return_value={}),
                  patch.object(probe.screen, "verify_arm_end"),
                  patch.object(probe, "_build", return_value={}),
                  patch.object(bridge_render, "check_models", return_value=root / "models"),
                  patch.object(bridge_render, "_arm") as launch,
                  patch.object(probe, "_bind", side_effect=error),
                  self.assertRaisesRegex(multimodal.MultimodalError, "drift")):
                probe._observe(store.Layout(), root, {}, self.rule, self.cells, self.plans, arms, "head", render=True)
            self.assertEqual(launch.call_count, 1)
            self.assertTrue((root / "build.json").exists())
            self.assertFalse((root / "takes.json").exists())

    def test_report_keeps_caps_and_refusals_and_lost_similarity_visible(self):
        a = {"mode": probe.TEXT, "ordinal": 4, "seedSet": 40, "requestSHA256": "target", "enrollmentSHA256": "voice",
             "outcome": "generated", "usable": 2, "gross": True, "bothOther": True, "bothSource": True,
             "warned": False, "truncated": [False, False], "wholeSimilarity": 0.75, "rates": [0.6, 1.0]}
        b = dict(a, mode=probe.AUDIO, gross=False, rates=[0, 0], wholeSimilarity=0.35, bothOther=False, bothSource=False)
        result = probe._paired([(a, b), (dict(a, gross=False), dict(b, outcome="refused", gross=True)),
                                (dict(a, usable=1, truncated=[True, False]), b)])
        self.assertEqual((result["newGross"], result["newRefusals"], result["resolvedGross"]), (1, 1, 2))
        self.assertEqual((result["similarityLower"], result["lowerDespiteFewerEdits"]), (2, 1))
        self.assertEqual((result["before"]["bothHighUsable"], result["before"]["truncated"]), (1, 1))
        for changes in ({"requestSHA256": "other"}, {"seedSet": 41}, {"enrollmentSHA256": "also-changed"},
                        {"mode": probe.TEXT}):
            with self.assertRaises(multimodal.MultimodalError):
                probe._paired([(a, dict(b, **changes))])
