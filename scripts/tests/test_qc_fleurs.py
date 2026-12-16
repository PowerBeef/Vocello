"""A research split cannot supply fictional per-speaker labels or release thresholds."""
from __future__ import annotations

from io import BytesIO
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import wave

from qc import detectors, features, fleurs
from qc.review_contract import MultimodalError


class FleursControlsTests(unittest.TestCase):
    def test_order_independent_and_never_reuses_a_sentence_or_withheld_text(self):
        rows = [[str(i // 2), f"{i}.wav", value, value, "", "25600", "FEMALE"]
                for i, value in enumerate(["a", "a", "b", "b", "c", "c", "d"])]
        a = fleurs._select(rows, "english", {"c"}, 3)
        self.assertEqual(a, fleurs._select(rows[::-1], "english", {"c"}, 3))
        self.assertEqual({r["text"] for r in a.values()}, {"a", "b", "d"})
        with self.assertRaises(MultimodalError):
            fleurs._select(rows, "english", {"c"}, 4)
        for edits in ({"1": "../1.wav"}, {"5": "0"}, {"0": "?"}, {"2": "  "}):
            altered = rows[0].copy()
            for key, value in edits.items():
                altered[int(key)] = value
            with self.assertRaises(MultimodalError):
                fleurs._select([altered], "english", set(), 1)

    def test_only_members_of_the_requested_partition_are_read(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "sample.tar.gz"
            audio = BytesIO()
            with wave.open(audio, "wb") as stream:
                stream.setparams((1, 2, 16_000, 0, "NONE", ""))
                stream.writeframes(bytes(1600))
            chosen = {"1.wav": {"id": "verified", "samples": 800}}
            for name in ("train/1.wav", "../1.wav", "test/2.wav", "test/1.wav"):
                with tarfile.open(archive, "w:gz") as tar:
                    member = tarfile.TarInfo(name)
                    member.size = len(audio.getvalue())
                    tar.addfile(member, BytesIO(audio.getvalue()))
                if name == "test/1.wav":
                    fleurs._copy(archive, "test", chosen, root)
                    self.assertEqual((root / "verified.wav").read_bytes(), audio.getvalue())
                else:
                    with self.assertRaises(MultimodalError):
                        fleurs._copy(archive, "test", chosen, root)
                    self.assertFalse((root / "verified.wav").exists())

    def test_holdout_features_cannot_influence_reference_and_missing_is_explicit(self):
        config = detectors.load_config()
        key = "language.wrong"
        with patch.dict(fleurs.LANGUAGES, {"ja_jp": "japanese"}, clear=True):
            takes, rows = [], {}
            for i in range(80):
                split = "test" if i >= 40 else "train"
                takes.append({"language": "japanese", "split": split, "category": "FEMALE",
                              "token": str(i), "family": "fleurs:" + split})
                values = {"asr.language_mismatch_min": features.feature(i / 100)}
                if split == "test":
                    values["asr.script_mismatch_min"] = features.feature(0)
                rows[str(i)] = {"features": values}
            ref = fleurs._study(config, takes, rows)["japanese"]["detectors"][key]
            self.assertIn("asr.script_mismatch_min", ref["unreferenced"])
            self.assertEqual(ref["complete"]["train"], 0)
            self.assertEqual(ref["usable"]["train"]["count"], 40)
            del rows["42"]["features"]["asr.language_mismatch_min"]
            changed = fleurs._study(config, takes, rows)["japanese"]["detectors"][key]
            self.assertEqual(ref["usable"]["train"], changed["usable"]["train"])
            self.assertEqual(changed["usable"]["test"]["count"], 39)
            self.assertNotIn("speakers", str(changed))
