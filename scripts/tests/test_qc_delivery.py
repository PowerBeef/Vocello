"""Distinguish local contrasts from aggregate, missing and unsupported measurements."""
from pathlib import Path
import tempfile
import unittest

import numpy as np

from qc import delivery as d, instruments as i, pitch, speech_controls
from qc.review_contract import MultimodalError


class DeliveryTests(unittest.TestCase):
    def test_separate_pitch_panel_changes_the_frequencies_and_binds_the_waveforms(self):
        self.assertTrue(set(i.PROBE_HZ).isdisjoint(f for values in i.REGISTERS.values() for f in values))
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory).resolve()
            examples = i._probes(folder, create=True)
            self.assertEqual(len(examples), 59)
            self.assertEqual(i._probes(folder, create=False), examples)
            path = Path(examples[0]["audio"])
            buf = bytearray(path.read_bytes())
            buf[-150] ^= 1
            path.write_bytes(buf)
            with self.assertRaises(MultimodalError):
                i._probes(folder, create=False)

    def test_withheld_correct_pitch_is_never_a_gain_and_missed_octaves_are_retained(self):
        f0 = np.full(240, 116.)
        f0[40:60] *= 2
        f0[80:90] = np.nan
        flags = np.zeros(240, dtype=bool)
        flags[30:55] = True
        values = i._tally(pitch.Track(.01, f0), flags, "damped", 116)
        self.assertEqual((values["frames"], values["supported"], values["retained"]), (216, 206, 181))
        self.assertEqual((values["correctDropped"], values["within50Retained"]), (10, 176))
        self.assertEqual((values["octaveBefore"], values["octaveAfter"]), (20, 5))
        null = i._tally(pitch.Track(.01, f0), flags, "bandNoise", 0)
        self.assertEqual(null["falseVoicedRetained"], 181)
        self.assertEqual(null["within50Retained"], 0)

    def test_every_declared_contour_has_the_intended_direction_and_finite_support(self):
        t = np.arange(240) * d.STEP
        for shape in i.SHAPES:
            with self.subTest(shape=shape):
                clean = i.truth(shape, 95, t)
                self.assertEqual(d.contour(pitch.Track(.01, clean), .12, 2.28)["shape"], shape)
                clean[84:156] = np.nan  # both endpoints voiced, center absent
                self.assertEqual(d.contour(pitch.Track(.01, clean), .12, 2.28)["shape"], d.UNAVAILABLE)
        self.assertEqual(d.contour(pitch.Track(.01, t), .01, 9.)["shape"], d.UNAVAILABLE)

    def test_periodicity_must_corroborate_both_trackers(self):
        samples = i._signal("level", 150, "development")
        reported = {"pitchA": pitch_map(150), "pitchB": pitch_map(150)}
        track, info = d.supported_pitch(samples, i.RATE, reported)
        self.assertGreater(info["supported"], 200)
        self.assertEqual(d.contour(track, .12, 2.28)["shape"], "level")
        reported["pitchB"] = pitch_map(300)
        _, disagreement = d.supported_pitch(samples, i.RATE, reported)
        self.assertEqual(disagreement["pairOctaves"], 240)
        self.assertEqual(disagreement["supported"], 0)
        reported["pitchA"] = pitch_map(300)
        _, witness = d.supported_pitch(samples, i.RATE, reported)
        self.assertGreater(witness["witnessOctaves"], 200)
        self.assertEqual(witness["supported"], 0)
        with self.assertRaises(ValueError):
            d.supported_pitch(samples[:-8000], i.RATE, reported)

    def test_same_rate_different_local_packing_and_quiet_interval(self):
        ordinary = d.local_density([(n + .5) / 5 for n in range(20)], 4.)
        burst = d.local_density([(n + .5) / 10 for n in range(20)], 4.)
        self.assertEqual(ordinary["elapsedRate"], burst["elapsedRate"])
        self.assertEqual(burst["fastestRate"], 2 * ordinary["fastestRate"])
        self.assertEqual(burst["slowestRate"], 0)
        self.assertFalse(d.packing({}, 3.)["available"])
        with self.assertRaises(ValueError):
            d.local_density([0, .4, .4, 1.2], 2.)

    def test_only_a_coherent_half_frequency_comb_marks_an_ambiguous_octave(self):
        for f0 in (70, 90, 105, 150, 175, 210, 300):
            for case in ("weakOdd", "level", "missingFundamental", "sine"):
                audio = i._signal(case, f0, "development")
                suspect = d.subharmonics(audio, i.RATE, pitch.Track(.01, np.full(240, f0 * (
                    2. if case == "weakOdd" else 1.))))
                self.assertEqual(int(suspect[12:-12].sum()), 216 if case == "weakOdd" else 0)

    def test_time_warp_removes_uniform_speed_and_tracks_local_shifts(self):
        def track(seconds, mapping):
            return {"frameSeconds": .02, "frames": round(seconds / .02), "phones": [
                {"phone": str(j), "start": mapping(j / 10), "end": mapping(j / 10) + .02}
                for j in range(40)]}
        original = track(4., lambda t: t)
        quick = track(2., lambda t: t / 2)
        packed = track(4., lambda t: t / 1.5 if t < 2 else 2 / 1.5 + (t - 2) / .75)
        steady = d.pace(original, quick, 4., 2.)
        early = d.pace(original, packed, 4., 4.)
        self.assertEqual(steady["globalRateRatio"], 2.)
        self.assertEqual(steady["peakDisplacementSeconds"], 0.)
        self.assertLess(early["normalizedShifts"][1], -.12)
        self.assertEqual(speech_controls._movement({"phones": early, "phonesB": early}), "early")
        self.assertEqual(speech_controls._movement({"phones": early, "phonesB": steady}), "uncertain")
        self.assertEqual(speech_controls._movement({"phones": early, "phonesB": {}}), d.UNAVAILABLE)
        for t in original["phones"]:
            t["phone"] = "other"
        self.assertEqual(d.pace(original, quick, 4., 2.)["status"], d.UNAVAILABLE)

    def test_transposition_pairs_only_present_frames(self):
        src = pitch.Track(.01, np.full(225, 150.))
        dst = pitch.Track(.01, np.full(200, 150. * 9 / 8))
        dst.f0[:10] = np.nan
        result = speech_controls.pitch_delta(src, dst, 9 / 8)
        self.assertLess(result["matched"], 225)
        self.assertEqual(result["matched"], result["within50"])
        self.assertEqual(result["gross"], 0)
        self.assertAlmostEqual(result["medianCents"], 203.91, places=2)

    def test_targets_keep_raw_marks_and_only_compare_representable_alternatives(self):
        for left, right in (("i", "iː"), ("ɹ", "ʁ"), ("a1", "a2"), ("ˈai", "aˈi"), ("ɾ", "r")):
            vocab = {left, right}
            self.assertEqual(d.contrast([left], [[left]], [[right]], vocab), "target")
            self.assertEqual(d.contrast([right], [[left]], [[right]], vocab), "alternative")
            self.assertEqual(d.contrast([left], [[left]], [[right]], {left}), d.UNAVAILABLE)
        self.assertEqual(d.contrast(["s"], [["θ"], ["s"]], [["ʃ"]], {"s", "θ", "ʃ"}), "target")
        self.assertEqual(d.contrast(["i1"], [["i1"]], [["i2"]], {"a2", "i1"}), d.UNAVAILABLE)
        self.assertEqual(d.contrast(["ã"], [["ã"]], [["a"]], {"a", "̃"}), "target")
        with self.assertRaises(ValueError):
            d.contrast(["a"], [["a"]], [["a"]], {"a"})

    def test_probe_set_reopens_exact_audio_and_rejects_changes(self):
        with tempfile.TemporaryDirectory() as root:
            examples = i._examples(Path(root), create=True)
            self.assertEqual(len(examples), 63)
            self.assertEqual(examples, i._examples(Path(root), create=False))
            changed = Path(examples[0]["audio"])
            changed.write_bytes(Path(examples[-1]["audio"]).read_bytes())
            with self.assertRaises(MultimodalError):
                i._examples(Path(root), create=False)


def pitch_map(hz):
    return {"hopSeconds": .01, "f0Hz": [hz] * 240}
