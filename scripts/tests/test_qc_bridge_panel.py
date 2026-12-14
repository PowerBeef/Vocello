"""Synthetic paired listening. No study votes or personal recordings."""
from pathlib import Path
import sys
import tempfile
import unittest
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_panel as panel, store  # noqa: E402


class BridgePanelTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)
        self.root = self.path / "trial"
        self.rows = []
        for i, arm in enumerate(panel.ARMS):
            path = self.path / f"{arm}.wav"
            with wave.open(str(path), "wb") as out:
                out.setparams((1, 2, 24000, 0, "NONE", ""))
                out.writeframes(bytes([i, 0]) * 2400)
            self.rows.append({"arm": arm, "case": "whole", "pair": "one", "asr": "split", "render": "receipt",
                              "take": {"audio": str(path), "audioSHA256": store.sha256_file(path),
                                       "language": "japanese", "text": "fixture"}})
        self.copies, duration = panel._copies(self.rows)
        self.assertEqual(duration, 0.2)

    def step(self, phase):
        return panel._study(self.root, self.rows, self.copies, phase)

    def vote(self, phase):
        for slot in "abc":
            path = self.root / phase / f"{slot}.json"
            doc = store.read_json(path)
            for item in doc["items"]:
                if phase == "blind":
                    self.assertEqual(set(item), {"token", "audio", "vote"})
                    self.assertNotIn("fixture", str(doc))
                    self.assertTrue((self.root / item["audio"]).is_file())
                else:
                    self.assertEqual(item["intendedText"], "fixture")
                item["vote"] = doc["choices"][0 if slot != "c" else 2]
            store.write_json_atomic(path, doc)

    def test_two_pass_with_bound_votes(self):
        self.step("blind")
        with self.assertRaises(FileExistsError):
            self.step("blind")
        with self.assertRaises(panel.MultimodalError):
            self.step("fidelity")
        self.assertFalse((self.root / "fidelity").exists())
        self.vote("blind")
        self.step("fidelity")
        with self.assertRaises(panel.MultimodalError):
            self.step("report")
        self.vote("fidelity")
        report = self.step("report")
        self.assertEqual(report["fidelityPairs"]["whole"], {"faithful/faithful": 1})
        self.assertEqual(report["blindPairs"]["whole"], {"acceptable/acceptable": 1})
        self.assertTrue(report["blind"]["neverGates"])
        path = self.root / "blind/c.json"
        doc = store.read_json(path)
        doc["items"][0]["vote"] = "objectionable"
        store.write_json_atomic(path, doc)
        with self.assertRaises(panel.MultimodalError):
            self.step("report")

    def test_script_and_playback_drift(self):
        self.step("blind")
        self.vote("blind")
        self.rows[0]["take"]["text"] = "changed"
        with self.assertRaisesRegex(panel.MultimodalError, "study changed"):
            self.step("fidelity")
        self.rows[0]["take"]["text"] = "fixture"
        next((self.root / "audio").glob("*.wav")).write_bytes(b"changed")
        with self.assertRaisesRegex(panel.MultimodalError, "playback"):
            self.step("fidelity")

    def test_links_and_duplicates(self):
        self.root.symlink_to(self.path, target_is_directory=True)
        with self.assertRaisesRegex(panel.MultimodalError, "linked"):
            self.step("blind")
        with self.assertRaisesRegex(panel.MultimodalError, "duplicate"):
            panel._study(self.path / "dupes", [self.rows[0]] * 2, self.copies, "blind")

    def test_only_shared_non_script_trigrams_and_missing_inputs(self):
        take = {"text": "a b c", "language": "french", "referenceText": "a b c d e f"}
        self.assertEqual(panel.overlap(take, ["a b c", "a b c"])["sharedWithReference"], 0)
        self.assertEqual(panel.overlap(take, ["d e f", "d e f"])["sharedWithReference"], 1)
        self.assertEqual(panel.overlap(take, ["d e f", "d e g"])["sharedOutsideScript"], 0)
        self.assertEqual(panel.overlap(take, ["a b c", None]), {"unavailable": 1})
        self.assertEqual(panel.overlap({"text": "あいう", "language": "japanese"},
                                      ["いうえ", "いうえ"])["sharedOutsideScript"], 1)

    def test_ambiguous_and_asymmetric_votes_remain_separate(self):
        items = {"a": self.rows[0], "b": self.rows[1]}
        votes = [{"a": "uncertain", "b": "mismatch"}] * 3
        self.assertEqual(panel._paired(items, votes)["whole"], {"unresolved/mismatch": 1})
