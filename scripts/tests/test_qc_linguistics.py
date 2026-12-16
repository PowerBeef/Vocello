"""Surface contrasts and abstention tests. No corpus, model or playback required."""
import unittest

import numpy as np

from qc import linguistics as lg
from qc.review_contract import MultimodalError


def heard(a, b):
    return {name: {"phones": [{"phone": p, "start": .2 + .2 * i, "end": .22 + .2 * i}
                              for i, p in enumerate(tokens)]} for name, tokens in zip(lg.PHONES, (a, b), strict=True)}


class LinguisticControlTests(unittest.TestCase):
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
