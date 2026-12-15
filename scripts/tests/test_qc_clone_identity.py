"""Synthetic checks of speaker margins and the ordered local Clone listening tasks."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import clone_identity as analysis, clone_isolation, clone_panel as panel, multimodal, store  # noqa: E402


class MarginTests(unittest.TestCase):
    def test_closest_other_recording_is_separate_from_same_language_competitor(self):
        values = {"own": [1, 0], "other": [0, 1], "close": [0.8, 0.6]}
        languages = {"own": "en", "other": "en", "close": "fr"}
        result = analysis._rank("own", [2, 0], values, languages)
        self.assertAlmostEqual(result["margin"], 0.2)
        self.assertEqual(result["sameLanguageMargin"], 1)
        self.assertLess(analysis._rank("own", [0, 1], values, languages)["margin"], 0)
        self.assertEqual(analysis._rank("own", [1, 0], dict(values, close=[1, 0]), languages)["margin"], 0)
        for bad in ([0, 0], [1], [float("nan"), 2]):
            with self.assertRaises(multimodal.MultimodalError):
                analysis._rank("own", bad, values, languages)

    def test_compare_only_complete_pairs_without_dropping_a_refusal_from_planned(self):
        rule = {"targets": [4], "control": [1]}
        current = {"base-4": ("a", [1, 0]), "speaker40-4": ("a", [0.8, 0.6]),
                   "swap40-4": ("b", [0, 1]), "both40-4": ("b", [0.6, 0.8]),
                   "speaker41-4": ("a", [1, 0])}
        ranks = {k: dict(own=p, margin=p, sameLanguageMargin=p, supported=None)
                 for k, (_, (p, _)) in current.items()}
        result = analysis._contrasts(rule, current, ranks)
        self.assertEqual(result["targets"]["planned"], 2)
        self.assertEqual(result["targets"]["bothDelivered"], 1)
        self.assertEqual(result["targets"]["supported"]["pairs"], 0)
        self.assertEqual(result["targets"]["own"], {"pairs": 1, "higher": 0, "lower": 1, "medianDelta": -0.2})
        self.assertEqual(result["betweenRecordingsSameScript"]["higher"], 1)
        self.assertIsNone(result["controls"]["margin"]["medianDelta"])
        current["speaker40-4"] = ("b", [1, 0])
        with self.assertRaises(multimodal.MultimodalError):
            analysis._contrasts(rule, current, ranks)

    def test_conflict_excludes_a_capped_asr_and_keeps_report_only_separate(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp))
            path = layout.runs / "run" / "flags.json"
            passed = {"assessment": {"content.asr": {"decision": "pass"}},
                      "flags": [{"detector": "language.wrong", "level": "report-only"}]}
            store.write_json_atomic(path, {"takes": [dict(passed, takeID="a"), dict(passed, takeID="b")]})
            report = {"source": {"documentsSHA256": {"flags.json": store.sha256_file(path)}},
                      "rows": [{"id": "a", "outcome": "generated", "usable": 2, "rates": [0.5, 1.0]},
                               {"id": "b", "outcome": "generated", "usable": 1, "rates": [None, 1.0]},
                               {"outcome": "refused"}]}
            self.assertEqual(analysis._conflicts(layout, "run", report),
                             {"bothHighUsable": 1, "contentPass": 1, "languageReportOnlyOnPass": 1})
            store.write_json_atomic(path, {"takes": []})
            with self.assertRaises(multimodal.MultimodalError):
                analysis._conflicts(layout, "run", report)


class ListeningTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "panel"
        self.rule = store.read_json(store.Layout().config / clone_isolation.CONTRACT)
        self.rows, self.takes = [], []
        for i, arm in enumerate(("base", "noise", "speaker40", "speaker41")):
            seed = 40 + i % 2
            for n in self.rule["targets"] + self.rule["control"]:
                key = f"{arm}-{n}"
                mode = clone_isolation.TEXT if i < 2 else clone_isolation.AUDIO
                outcome = "refused" if (n, arm) == (92, "noise") else "generated"
                self.rows.append({"arm": arm, "id": key, "seedSet": seed, "ordinal": n,
                                  "mode": mode, "outcome": outcome})
                if outcome == "generated":
                    voice = {1: 1, 4: 1, 29: 2, 32: 2}.get(n, 3)
                    ref, ref_digest = self.wav(voice)
                    path, digest = self.wav(len(self.rows) + 5)
                    self.takes.append({"takeID": key, "voice": str(voice), "mode": "clone",
                                       "seed": n * 100 + seed, "text": "hidden test text", "language": "french",
                                       "audio": path, "audioSHA256": digest, "reference": ref, "referenceSHA256": ref_digest})

    def wav(self, value):
        path = self.base / f"{value}.wav"
        with wave.open(str(path), "wb") as dest:
            dest.setparams((1, 2, 24000, 0, "NONE", ""))
            dest.writeframes(bytes((value, 0)) * 2400)
        return str(path), store.audio_sha256(path)

    def study(self, stage, receipt="original"):
        selected = panel.select(self.rule, self.rows, self.takes)
        return panel.study(None if stage == "plan" else self.root, selected, receipt, stage)

    def vote(self, stage):
        for slot in "abc":
            path = self.root / stage / f"{slot}.json"
            ballot = store.read_json(path)
            for item in ballot["items"]:
                item["vote"] = ballot["choices"][0]
            store.write_json_atomic(path, ballot)

    def test_order_hidden_metadata_and_counterbalanced_identity(self):
        plan = self.study("plan")
        self.assertFalse(self.root.exists())
        self.assertEqual((plan["clips"], plan["unpairedClips"], plan["refused"], plan["identityPairs"]), (21, 1, 1, 10))
        self.assertEqual(plan["identitySeconds"], 3)
        self.study("blind")
        with self.assertRaises(FileExistsError):
            self.study("blind")
        first = store.read_json(self.root / "blind/a.json")
        self.assertTrue(all(set(v) == {"token", "audio", "vote"} and v["vote"] is None for v in first["items"]))
        for stage, later in (("blind", "fidelity"), ("fidelity", "identity")):
            self.assertFalse((self.root / "references").exists())
            with self.assertRaises(multimodal.MultimodalError):
                self.study(later)
            self.assertFalse((self.root / later).exists())
            self.vote(stage)
            self.study(later)
        self.assertEqual(len(list((self.root / "references").glob("*.wav"))), 3)
        items = store.read_json(self.root / "key.json")["items"]
        sides = {}
        for slot in "abc":
            ballot = store.read_json(self.root / f"identity/{slot}.json")
            for forbidden in ("hidden test text", "clone_audio_only", "clone_transcript_backed", "target", "control"):
                self.assertNotIn(forbidden, str(ballot))
            a = 0
            for trial in ballot["items"]:
                left, right = [items[Path(trial[k]).stem] for k in ("first", "second")]
                self.assertEqual(left["pair"], right["pair"])
                self.assertEqual(left["anchor"], Path(trial["reference"]).stem)
                self.assertNotEqual(left["mode"], right["mode"])
                sides.setdefault(trial["token"], set()).add(left["mode"])
                a += int(left["mode"] == clone_isolation.TEXT)
                trial["vote"] = "first" if left["mode"] == clone_isolation.TEXT else "second"
            self.assertEqual(a, 5)
            store.write_json_atomic(self.root / f"identity/{slot}.json", ballot)
        self.assertEqual(len(sides), 10)
        self.assertTrue(all(len(x) == 2 for x in sides.values()))
        result = self.study("report")
        self.assertEqual(result["similarity"]["target"]["majority"], {clone_isolation.TEXT: 7})
        self.assertEqual(result["similarity"]["control"]["majority"], {clone_isolation.TEXT: 3})
        self.assertEqual(result["fidelity"]["target"][clone_isolation.AUDIO], {"faithful": 8})
        self.assertTrue(result["neverGates"])
        self.assertEqual(result["independentEvaluation"], "NOT_ASSESSED")
        next((self.root / "references").glob("*.wav")).write_bytes(b"changed")
        with self.assertRaises(multimodal.MultimodalError):
            self.study("report")

    def test_reject_private_drift_and_changed_votes(self):
        self.takes[0]["personal"] = True
        with self.assertRaises(multimodal.MultimodalError):
            self.study("plan")
        del self.takes[0]["personal"]
        self.takes[0]["seed"] += 1
        with self.assertRaises(multimodal.MultimodalError):
            self.study("plan")
        self.takes[0]["seed"] -= 1
        self.study("blind")
        self.vote("blind")
        with self.assertRaises(multimodal.MultimodalError):
            self.study("fidelity", receipt="changed")
        self.study("fidelity")
        self.vote("fidelity")
        path = self.root / "blind/a.json"
        ballot = store.read_json(path)
        ballot["items"][0]["vote"] = "uncertain"
        store.write_json_atomic(path, ballot)
        with self.assertRaises(multimodal.MultimodalError):
            self.study("identity")
        self.assertFalse((self.root / "references").exists())
        next((self.root / "audio").glob("*.wav")).write_bytes(b"changed")
        with self.assertRaises(multimodal.MultimodalError):
            self.study("report")
