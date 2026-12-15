"""Private Korean ballots keep outcome groups and scripts hidden until the full second pass."""
from __future__ import annotations

import io
from pathlib import Path
import sys
import tempfile
import unittest
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_panel as panel, multimodal, store  # noqa: E402


def audio(path, offset):
    with wave.open(str(path), "wb") as wav:
        wav.setparams((1, 2, 24000, 0, "NONE", ""))
        wav.writeframes(b"".join(bytes((i, offset)) * 24000 for i in range(24)))


class KoreanPanelTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name).resolve()
        self.root = self.base / "session"
        self.rows = []
        for n, kind in enumerate(("original", "secondary", "join")):
            path = self.base / f"{kind}.wav"
            audio(path, n)
            take = {"audio": str(path), "audioSHA256": store.audio_sha256(path), "text": "private-script"}
            self.rows.append({"case": n, "kind": kind, "center": 24000 * 12 if kind == "join" else None,
                              "take": take, "outcome": "refused" if n == 1 else "generated"})

    def study(self, step="blind"):
        return panel._study(self.root, self.rows, "evidence", step)

    def vote(self, step):
        for slot in ("a", "b", "c"):
            path = self.root / step / f"{slot}.json"
            value = store.read_json(path)
            for item in value["items"]:
                item["vote"] = value["choices"][int(slot == "b")]
            store.write_json_atomic(path, value)

    def test_exact_context_and_equal_crops_for_tail_and_join(self):
        path = Path(self.rows[0]["take"]["audio"])
        for center, first in ((None, 8), (24000 * 12, 4)):
            data, offset, frames = panel._clip(path.read_bytes(), center)
            self.assertEqual((offset, frames), (first * 24000, 24 * 24000))
            with wave.open(io.BytesIO(data)) as src:
                self.assertEqual(src.getnframes(), 16 * 24000)
                self.assertEqual(src.readframes(1), bytes((first, 0)))
                src.setpos(src.getnframes() - 1)
                self.assertEqual(src.readframes(1), bytes((first + 15, 0)))
        for center in (0, 24000 * 18):
            with self.assertRaises(multimodal.MultimodalError):
                panel._clip(path.read_bytes(), center)

    def test_no_early_unblinding_and_no_join_script(self):
        summary = self.study()
        self.assertEqual(summary["focusSeconds"], 48)
        self.assertEqual(summary["fullFidelitySeconds"], 48)
        with self.assertRaises(FileExistsError):
            self.study()
        blind = store.read_json(self.root / "blind/a.json")
        for item in blind["items"]:
            self.assertEqual(set(item), {"token", "audio", "context", "vote"})
            self.assertIsNone(item["vote"])
        self.assertNotIn("private-script", str(blind))
        with self.assertRaises(multimodal.MultimodalError):
            self.study("fidelity")
        self.assertFalse((self.root / "fidelity").exists())
        self.vote("blind")
        self.study("fidelity")
        full = store.read_json(self.root / "fidelity/b.json")
        self.assertEqual(len(full["items"]), 2)
        self.assertTrue(all(v["audio"].startswith("context/") and v["intendedText"] for v in full["items"]))
        with self.assertRaises(multimodal.MultimodalError):
            self.study("report")
        self.vote("fidelity")
        result = self.study("report")
        self.assertEqual(set(result["fidelity"]), {"original", "secondary"})
        self.assertEqual(result["blind"]["join"]["majority"], {"acceptable": 1})
        self.assertTrue(result["neverGates"])
        path = self.root / "blind/a.json"
        blind = store.read_json(path)
        blind["items"][0]["vote"] = "uncertain"
        store.write_json_atomic(path, blind)
        with self.assertRaises(multimodal.MultimodalError):
            self.study("report")

    def test_no_reuse_of_changed_audio_key_or_text(self):
        self.study()
        self.vote("blind")
        self.rows[1]["take"]["text"] = "changed"
        with self.assertRaises(multimodal.MultimodalError):
            self.study("fidelity")
        self.rows[1]["take"]["text"] = "private-script"
        for folder in ("focus", "context"):
            path = next((self.root / folder).glob("*.wav"))
            saved = path.read_bytes()
            path.write_bytes(saved[:-2])
            with self.assertRaises(multimodal.MultimodalError):
                self.study("fidelity")
            path.write_bytes(saved)
        key = self.root / "key.json"
        store.write_json_atomic(key, dict(store.read_json(key), source="other"))
        with self.assertRaises(multimodal.MultimodalError):
            self.study("fidelity")
