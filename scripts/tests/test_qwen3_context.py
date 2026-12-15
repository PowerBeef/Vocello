"""Decoder history diagnostics on generated synthetic waves only."""
from __future__ import annotations

import hashlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import qwen3_context as context  # noqa: E402
import qwen3_reference as reference  # noqa: E402
from qc import store  # noqa: E402


class ContextEvidenceTests(unittest.TestCase):
    def test_mutually_exclusive_modes_need_a_saved_trace(self):
        layout = store.Layout()
        with patch.dict("os.environ", {"QVOICE_LEAD_ONLY": "1"}):
            for kw in (dict(talker_history=True), dict(decoder_context=True), dict(predictor_history=True)):
                with self.assertRaisesRegex(ValueError, "saved trace"):
                    reference.run(layout, "test", [], **kw)
            with self.assertRaisesRegex(ValueError, "one history"):
                reference.run(layout, "test", ["trace"], talker_history=True, decoder_context=True)
            with self.assertRaisesRegex(ValueError, "one history"):
                reference.run(layout, "test", ["trace"], predictor_history=True, decoder_context=True)

    def test_context_windows_and_block_starts_are_exact(self):
        # Four samples per frame lets every test exercise multiple boundaries.
        with patch.object(context, "SAMPLES", 4):
            for frames in (1, 72, 73, 300, 301, 325, 600, 601, 905):
                full = np.ones(4 * frames)
                data = {"original": full.copy(), "full": full, "window72": full.copy()}
                data["original"][-1] = .8
                data["window72"][72 * 4:] = 2
                if frames > 300:
                    data["full-restart"] = np.full((frames - 300) * 4, .5)
                    data["window72-restart"] = np.full((frames - 300) * 4, 3)
                row = context.compare(data)
                self.assertEqual(row["prefix"]["frames"], min(frames, 72))
                self.assertEqual(row["prefix"]["peakDelta"], 0)
                self.assertAlmostEqual(row["partition"]["peakDelta"], .2)
                self.assertEqual("window" in row, frames > 72)
                if frames > 72:
                    self.assertEqual(row["window"]["frames"], frames - 72)
                    self.assertEqual(row["window"]["relativeRMS"], 1)
                self.assertEqual("restartFull" in row, frames > 300)
                if frames > 300:
                    self.assertEqual(row["combined"]["frames"], frames - 300)
                    self.assertEqual(row["combined"]["rmsDelta"], 2)
                    self.assertEqual(row["restartFull"]["rmsDelta"], .5)
                    self.assertEqual(row["restartWindow"]["relativeRMS"], .5)
                    self.assertEqual([x["frame"] for x in row["edges"]], list(range(300, frames, 300)))
                    self.assertEqual(row["edges"][-1]["window"]["frames"], min(25, (frames - 1) % 300 + 1))

    def test_reset_errors_stay_at_their_own_boundary(self):
        with patch.object(context, "SAMPLES", 1):
            x = np.zeros(601)
            y = x[300:].copy()
            y[25], y[300] = 2, 5
            data = {"full": x, "window72": x, "original": x, "full-restart": y, "window72-restart": y * 0}
            row = context.compare(data)
            self.assertEqual([t["full"]["peakDelta"] for t in row["edges"]], [0, 5])
            self.assertIsNone(row["restartFull"]["relativeRMS"])
            with self.assertRaises(ValueError):
                context.compare({**data, "window72-restart": y[:-1]})
            with self.assertRaises(ValueError):
                context.compare({k: v[:300] for k, v in data.items()})

    def test_hash_length_and_finite_checks(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = root / "context-0-full.f32"
            sha = path.with_name(path.name + ".sha256")
            wave = np.ones(1920, dtype="<f4")
            wave.tofile(path)
            sha.write_bytes(hashlib.sha256(wave.tobytes()).digest())
            read = context.read_array
            samples, digest = read(root, 0, "full", 1)
            np.testing.assert_array_equal(samples, wave)
            self.assertEqual(digest, store.sha256_file(path))
            with self.assertRaises(ValueError):
                read(root, 0, "full", 2)
            wave[-1] = np.nan
            wave.tofile(path)
            with self.assertRaisesRegex(ValueError, "changed"):
                read(root, 0, "full", 1)
            sha.write_bytes(hashlib.sha256(wave.tobytes()).digest())
            with self.assertRaisesRegex(ValueError, "invalid"):
                read(root, 0, "full", 1)
