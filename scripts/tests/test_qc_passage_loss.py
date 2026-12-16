"""Content-free waveform and cohort checks for the synthetic passage study."""
from __future__ import annotations

from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock
import wave

import numpy as np

from qc import passage_loss as pl
from qc.review_contract import MultimodalError


class AssembledLossTests(unittest.TestCase):
    def test_rotate_roles_without_cherry_picking_and_fail_on_duplicate_text(self):
        panels = []
        for i, kind in enumerate(("neutral", "low")):
            draws = [{"mode": "custom", "cell": k, "language": lang, "speaker": str(s),
                      "id": k + str(i), "text": str(i) + k} for lang in pl.voice_plan.LANGUAGES
                     for s in range(9) for k in (kind, "second")]
            panels.append({"draws": draws})
        ordered = pl.blocks(*panels)
        self.assertEqual(len(ordered), 90)
        self.assertEqual(len({v[0] for v in ordered[:4]}), 4)
        panels[1]["draws"].reverse()
        self.assertEqual(pl.blocks(*panels), ordered)
        panels[0]["draws"][0]["text"] = panels[0]["draws"][1]["text"]
        with self.assertRaises(MultimodalError):
            pl.blocks(*panels)

    def test_exact_source_bytes_pause_count_and_tampering(self):
        with tempfile.TemporaryDirectory() as private:
            root = Path(private).resolve()
            items, source = [], []
            for i in range(4):
                f = root / f"sample-{i}.wav"
                pcm = np.array([-32768, 32767, -199, 7, 500+i] * 200, dtype="<i2").tobytes()
                with wave.open(str(f), "wb") as output:
                    output.setparams((1, 2, pl.RATE, 0, "NONE", "not compressed"))
                    output.writeframes(pcm)
                items.append({"audio": str(f), "audioSHA256": pl.store.audio_sha256(f),
                              "control": True, "mode": "custom", "text": str(i), "language": "korean"})
                source.append(pcm)
            rows = pl._prepare(root, 0, items, create=True)
            self.assertEqual(rows, pl._prepare(root, 0, items, create=False))
            self.assertEqual(pl._frames(Path(rows["double"]["audio"])), source[0] + bytes(9600) + source[3])
            self.assertEqual(pl._frames(Path(rows["last"]["audio"])), bytes(9600).join(source[:3]))
            self.assertEqual(set(rows), set(pl.ARMS))
            raw = Path(rows["middle"]["audio"])
            raw.write_bytes(raw.read_bytes()[:-2] + bytes(2))
            with self.assertRaises(MultimodalError):
                pl._prepare(root, 0, items, create=False)
            items[0]["mode"] = "clone"
            with self.assertRaises(MultimodalError):
                pl._prepare(root, 1, items, create=True)

    def test_context_shift_counts_only_on_the_same_inputs(self):
        def sample() -> dict:
            return {k: {n: [] for n in pl.oc.SOURCES} for k in pl.ARMS}
        a, b = sample(), sample()
        a["double"]["words"] = [1, 2]
        b["last"]["50"] = [3]
        b["intact"]["words"] = None
        score = pl.summary([{"separate": a, "whole": b}])
        self.assertEqual(score["paired"]["intact"]["50"]["shared"], 0)
        self.assertEqual(score["paired"]["double"]["words"]["lostExact"], 1)
        self.assertEqual(score["paired"]["last"]["50"]["newExact"], 1)
        with self.assertRaises(MultimodalError):
            pl.analyze(Mock(), "source", "new", "new", "other", fill=True)
