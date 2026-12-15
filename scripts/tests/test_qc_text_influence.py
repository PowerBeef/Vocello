"""Counterfactual speech diagnostics must fail closed on stale, shifted or insensitive probes."""
from __future__ import annotations

import copy
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import text_influence as probe  # noqa: E402


def example():
    item = {"case": "fixture", "sourceIndex": 3, "frames": 63, "tokens": 10,
            "firstPadStep": 11, "sentences": ["first", "second"], "saved": True, "parent": None,
            "traceSHA256": "a" * 64}
    changes = [{"startToken": i, "endToken": i + 3, "variation": [0.] * 63, "logRatio": [0.] * 63}
               for i in (1, 6)]
    changes[1]["variation"][60] = .75
    changes[1]["logRatio"][60] = -2.5
    return item, {"traceSHA256": item["traceSHA256"], "repeatedLogits": True, "contrasts": changes}


class InfluenceTests(unittest.TestCase):
    def test_preserve_exact_tokens_and_punctuation(self):
        self.assertEqual(probe._parts("가?! 나.", "korean"), ["가?!", " 나."])
        self.assertEqual(probe._parts("あ。い？", "japanese"), ["あ。", "い？"])
        with self.assertRaises(ValueError):
            probe._parts(".가?", "korean")

    def test_keep_a_single_flat_region_but_require_any_effect_in_the_recording(self):
        item, response = example()
        result = probe._reading(item, response)
        self.assertEqual([w["frames"] for w in result["windows"]], [50, 13])
        a, b = result["sentences"]
        self.assertIsNone(a["whole"]["centerSeconds"])
        self.assertEqual(b["whole"]["centerSeconds"], 4.84)
        self.assertEqual(b["afterInput"]["frames"], 52)
        self.assertEqual(b["lastFour"]["frames"], 50)
        self.assertAlmostEqual(b["lastFour"]["meanTV"], .75 / 50)
        self.assertEqual(b["lastFour"]["sumLogRatio"], -2.5)
        self.assertNotIn("second", json.dumps(result))
        response["contrasts"][1]["variation"][60] = 0.
        response["contrasts"][1]["logRatio"][60] = 0.
        with self.assertRaises(ValueError):
            probe._reading(item, response)

    def test_window_peaks_skip_input_and_withhold_incomplete_spans(self):
        import numpy as np
        values = np.zeros(61)
        values[0:10] = 1.
        values[11:36] = .5
        peaks = probe._peaks(values, 10)
        self.assertEqual(peaks["2"], {"start": .88, "meanTV": .5})
        self.assertEqual(peaks["4"], {"start": .8, "meanTV": .25})
        self.assertIsNone(peaks["8"])

    def test_a_trailing_text_change_cannot_reach_an_earlier_step(self):
        item, response = example()
        for key in ("variation", "logRatio"):
            bad = copy.deepcopy(response)
            bad["contrasts"][1][key][5] = .1
            with self.assertRaises(ValueError):
                probe._reading(item, bad)
            # For full-text prompts, every sentence is present from step zero.
            prefill = probe._reading({**item, "firstPadStep": None}, bad)
            self.assertIsNone(prefill["sentences"][1]["afterInput"])

    def test_reject_unnormalized_or_missing_rows_and_replay_mismatch(self):
        item, response = example()
        for fields in ({"traceSHA256": "b" * 64}, {"repeatedLogits": False}, {"contrasts": []}):
            with self.assertRaises(ValueError):
                probe._reading(item, {**response, **fields})
        for fields in ({"endToken": 3}, {"startToken": 2}, {"variation": [0.] * 62},
                       {"logRatio": [0.] * 64}, {"variation": [0.] + [1.01] * 62},
                       {"variation": [0.] + [-.01] * 62}, {"logRatio": [float("nan")] * 63}):
            bad = copy.deepcopy(response)
            bad["contrasts"][0].update(fields)
            with self.assertRaises(ValueError):
                probe._reading(item, bad)

    def test_require_complete_receipts_and_bind_every_output_byte(self):
        item, response = example()
        plan = {"takes": [item], "language": "korean"}
        with tempfile.TemporaryDirectory() as work:
            path = Path(work).resolve()
            native = path / "native"
            native.mkdir()
            digest = "b" * 64
            (native / "complete.sha256").write_bytes(bytes.fromhex(digest))
            row = native / "contrast-0.json"
            row.write_text(json.dumps(response))
            (native / "results.sha256").write_bytes(hashlib.sha256(row.read_bytes()).digest())
            result = probe._read(path, plan, digest)
            self.assertTrue(result["neverGates"])
            self.assertEqual(result["independentEvaluation"], "NOT_ASSESSED")
            with self.assertRaises(ValueError):
                probe._read(path, plan, "c" * 64)
            row.write_text(row.read_text() + " ")
            with self.assertRaises(ValueError):
                probe._read(path, plan, digest)
