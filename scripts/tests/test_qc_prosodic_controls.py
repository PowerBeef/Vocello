"""Deterministic prepared stimuli and diagnostic lexical cues. No model or Arrow dependency."""
import io
import itertools
import unittest
import wave

import numpy as np

from qc import prosodic_controls as study, prosodic_inputs as source
from qc.review_contract import MultimodalError


def synthetic(x, width=2, rate=48000):
    pcm = np.rint(x * 32768).astype("<i2")
    blob = io.BytesIO()
    frames = pcm.tobytes() if width == 2 else (pcm.astype("<i4") << 8).view("u1").reshape(-1, 4)[:, :3].tobytes()
    with wave.open(blob, "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(width)
        out.setframerate(rate)
        out.writeframes(frames)
    return blob.getvalue()


class ProsodicInputsTests(unittest.TestCase):
    def test_width_time_origin_and_alias_suppression(self):
        n = np.arange(48000)/48000
        x = .6*np.cos(2*np.pi*110*n)
        a, clipped = source.convert(synthetic(x), 2)
        b, _ = source.convert(synthetic(x, 3), 3)
        self.assertTrue(np.array_equal(a, b))
        self.assertEqual((len(a), clipped), (16000, 0))
        self.assertLess(float(np.max(np.abs(a[100:-100] - 32768*x[::3][100:-100]))), 2)
        high, _ = source.convert(synthetic(.6*np.cos(2*np.pi*11000*n)), 2)
        self.assertLess(int(np.max(np.abs(high[100:-100]))), 3)
        with self.assertRaises(MultimodalError):
            source.convert(synthetic(x, rate=24000), 2)
        with self.assertRaises(MultimodalError):
            source.convert(synthetic(x), 3)

    def test_mora_count_includes_the_nasal_and_closure_but_not_glides(self):
        self.assertEqual(source.moras("きゃん"), 2)
        self.assertEqual(source.moras("きって"), 3)
        with self.assertRaises(MultimodalError):
            source.moras("x")

    def test_missing_target_frames_and_timing_are_respected(self):
        audio = np.ones(16000)*.2
        audio[6400:] *= .5
        track = np.full(100, 3.)
        track[40:] = 1.
        row = {"start": .2, "end": .6, "units": 2}
        center = study.measure(audio, track, row, 1, 0)
        self.assertEqual(center["pitch"], 2.)
        self.assertAlmostEqual(center["level"], 6.0206, places=4)
        self.assertEqual(study.measure(audio, track, row, 2, 0)["pitch"], 0.)
        track[20:38] = np.nan
        self.assertIsNone(study.measure(audio, track, row, 1, 0)["pitch"])
        self.assertEqual(study.interval(audio, track, -.001, .1), (None, None))

    def test_label_selection_and_timing_never_drop_only_the_less_convenient_replication(self):
        def captured(label, a, missing=False):
            obs = {"2": {str(t): {"pitch": None if missing and t == 40 else a, "level": a}
                         for t in study.SHIFTS}}
            return {"speaker": "s", "lexical": "l", "context": "c", "label": label, "observed": obs}
        rows = [captured(0, 1.), captured(2, 3., True), captured(2, 5.)]
        values = study._paired(rows)
        self.assertEqual(values[0]["pair"], "2-0")
        self.assertEqual(values[0]["pitch"]["0"], 3.)
        self.assertIsNone(values[0]["pitch"]["40"])
        self.assertEqual(study._paired_summary(values)["pitch"]["shifts"]["0"]["pairs"], 0)
        self.assertEqual(study._paired_summary(values)["level"]["shifts"]["0"]["pairs"], 1)

    def test_person_and_form_partitions_and_cutoffs_are_independent(self):
        items = [{"speaker": s, "lexical": w} for s, w in itertools.product(range(10), range(15))]
        one, two = study.partition(items)
        self.assertEqual((len(one), len(two)), (35, 40))
        self.assertTrue({r["speaker"] for r in one}.isdisjoint(r["speaker"] for r in two))
        self.assertTrue({r["lexical"] for r in one}.isdisjoint(r["lexical"] for r in two))

        def trial(word, value):
            return {"label": word, "observed": {"1": {"0": {"pitch": value}}}}
        dev = study._decide([trial(1, 2), trial(2, 1)], "pitch", None)
        self.assertEqual(dev["cut"], 1)
        test = study._decide([trial(1, 1), trial(0, 1), trial(2, None)], "pitch", dev["cut"])
        self.assertEqual(test["frozen"]["balanced"], .5)
        self.assertEqual(test["auc"], .5)
        self.assertEqual(test["missing"], 1)
