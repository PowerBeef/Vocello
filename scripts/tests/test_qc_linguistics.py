"""Surface contrasts and abstention tests. No corpus, model or playback required."""
import unittest
from unittest.mock import Mock, patch

import numpy as np

from qc import instruments, linguistics as lg, tone_boundaries as boundaries
from qc.review_contract import MultimodalError


def heard(a, b):
    return {name: {"phones": [{"phone": p, "start": .2 + .2 * i, "end": .22 + .2 * i}
                              for i, p in enumerate(tokens)]} for name, tokens in zip(lg.PHONES, (a, b), strict=True)}


class LinguisticControlTests(unittest.TestCase):
    def test_same_clock_for_waveform_and_both_resampled_trackers(self):
        sample = instruments._signal("level", 150, "development")
        parts = {k: {**track, "frames": 120, "frameSeconds": .02}
                 for k, track in heard(["a", "s", "i"], ["a", "s", "i"]).items()}
        cache = Mock()
        cache.read.return_value = {**parts, "pitchA": {"hopSeconds": .01, "f0Hz": [150] * 240},
                                   "pitchB": {"hopSeconds": .005, "f0Hz": [150] * 480}}
        item = {"speaker": 0, "half": "test", "syllables": ["a1", "i2"],
                "take": {"audio": "fake", "audioSHA256": "fixed"}}
        with patch.object(lg.features, "read_wav", return_value=(sample, instruments.RATE)):
            result = boundaries._measure(item, cache)
        self.assertEqual(result["initial"]["values"], [0., 0., 0.])
        self.assertEqual(result["final"]["values"], [0., 0., 0.])

    def test_aligned_vowels_are_not_enough_without_voicing_and_local_periodicity(self):
        clean = heard(["a", "i"], ["a", "i"])
        curve = np.full(90, np.nan)
        region = boundaries._region(clean, 0, len(curve))
        self.assertEqual(boundaries._segment(curve, curve, region)["missing"], "baseline")
        curve[16:27] = np.linspace(1., 4., 11)
        curve[34:70] = 0.
        result = boundaries._segment(curve, curve, region)
        self.assertEqual((result["start"], result["end"]), (16, 27))
        self.assertEqual(sorted(result["values"]), result["values"])
        self.assertEqual(boundaries._segment(curve, curve * np.nan, region)["missing"], "witness")
        self.assertEqual(boundaries._segment(curve, curve, None)["missing"], "anchor")
        self.assertIsNone(boundaries._region(heard(["t", "s"], ["a", "i"]), -1, len(curve)))
        self.assertIsNone(boundaries._region(heard(["a", "e"], ["s", "a", "e"]), 0, len(curve)))

    def test_summary_includes_abstentions_minority_classes_and_the_majority_comparator(self):
        def item(label, speaker, half, values):
            return {"speaker": speaker, "half": half, "initial": {"tone": label, "values": values}}
        dev = [item(k, i, "development", [int(k)] * 3) for k in lg.TONES for i in range(8)]
        test = [item(k, 90, "test", [int(k)] * 3) for k in lg.TONES]
        test += [item("1", 91, "test", [2] * 3), item("2", 91, "test", None), item("5", 92, "test", [0] * 3)]
        result = boundaries._summary("initial", dev + test)
        self.assertEqual((result["testEligible"], result["assessed"], result["correct"]), (6, 5, 4))
        self.assertEqual(result["largestClassAssessed"], 2)
        self.assertEqual(result["testNeutralToneExcluded"], 1)
        self.assertEqual(result["balancedRecallAssessed"], .875)

    def test_curl_marker_is_not_punctuation_and_missing_units_are_not_correct(self):
        sample = heard(["ʈ", "ʂ", "s", "sʰ"], ["ts.", "s", "ts.h"])
        result = lg._onsets(["zh1", "a3", "s1", "ch2"], sample)
        self.assertEqual(result["targets"], [1, 0, 1])
        self.assertEqual(result["phonesB"], [1, 0, 1])
        self.assertEqual(result["both"], [1, 0, None])
        result = lg._onsets(["zh1", "s1", "ch2"], heard(["ʂ", "s"], ["ts.", "s", "ts.h"]))
        self.assertEqual(result["both"], [None] * 3)
        self.assertEqual(result["phonesB"], result["targets"])

    def test_windows_require_matching_nuclei_and_supported_ends(self):
        phones = heard(["a", "m", "o"], ["ɑ", "m", "ɔ"])
        track = np.linspace(-2, 2, 100)
        first = lg._tone_window(phones, track, 0)
        last = lg._tone_window(phones, track, -1)
        if first is None or last is None:
            self.fail("matching boundary nuclei need usable contours")
        self.assertLess(first[1], 0)
        self.assertGreater(last[1], 0)
        track[13:20] = np.nan
        self.assertIsNone(lg._tone_window(phones, track, 0))
        phones["phonesB"]["phones"][-1]["start"] += .15
        self.assertIsNone(lg._tone_window(phones, track, -1))

    def test_speaker_separation_and_confusion_include_abstentions(self):
        training = [{"half": "development", "tone": str(i), "values": [i, 0, i], "speaker": n}
                    for n in range(8) for i in range(1, 5)]
        testing = [{"half": "test", "tone": key, "values": value, "speaker": 9} for key, value in
                   [("1", [1, 0, 1]), ("1", [2, 0, 2]), ("1", None), ("2", [2.5, 0, 2.5]), ("5", [3, 0, 3])]]
        result = lg._tone_report(training + testing)
        self.assertEqual(result["testMatrix"]["1"], {"1": 1, "2": 1, lg.MISSING: 1})
        self.assertEqual(result["testMatrix"]["2"], {lg.MISSING: 1})
        self.assertEqual(result["testNeutralToneExcluded"], 1)
        self.assertEqual(lg._tone_report(training[1:] + testing)["testMatrix"]["1"], {lg.MISSING: 3})
        with self.assertRaises(MultimodalError):
            lg._tone_report(training + [{**testing[0], "speaker": 2}])

    def test_overlapping_clips_do_not_multiply_regional_pairs(self):
        items = [{"pair": 0, "region": region, "onsets": {"targets": [1], "both": [int(region == "north")]}}
                 for region in ("north", "south")]
        few = lg._regional(items * 2, "both")["northMinusSouthRetroflexRetention"]
        self.assertEqual(few["missing"], 1)
        found = lg._regional(items * 6, "both")["northMinusSouthRetroflexRetention"]
        self.assertEqual((found["planned"], found["higher"], found["medianDelta"]), (1, 1, 1))
        self.assertEqual(lg._sign([(3, 2)] * 6 + [(1, 1), (None, 2)])["unadjustedSignP"], .03125)
