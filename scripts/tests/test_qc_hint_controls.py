"""Test the observed detector, matching labels and abstentions separately."""
import unittest

from qc import detectors, hint_controls as hints


class HintTests(unittest.TestCase):
    def compare(self, voices, expected):
        name = "asr.language_mismatch_min"
        rule = {"features": [{"name": name, "direction": "higher"}]}
        ref = {"features": {name: [0.] * len(detectors.QUANTILE_GRID)}, "cut": 1.}
        return hints._classify(voices, expected, rule, ref)

    def test_extreme_rank_can_accompany_agreeing_language_labels(self):
        a = {"language": "zh", "languageProbs": {"zh": .99997}}
        r = self.compare([a, a], "chinese")
        self.assertEqual((r["detector"], r["label"]), ("alert", "agreeExpected"))
        r = self.compare([a, a], "japanese")
        self.assertEqual((r["detector"], r["label"]), ("alert", "agreeOther"))

    def test_missing_and_disputed_labels_never_count_as_agreement(self):
        self.assertEqual(self.compare([{}, {"language": "en"}], "english")["label"], "unavailable")
        r = self.compare([{"language": "en"}, {"language": "fr"}], "english")
        self.assertEqual((r["detector"], r["label"]), ("quiet", "disagree"))
        counts = hints._summary([r | {"actual": "english", "expected": desired}
                                 for desired in ("french", "english", "korean")])
        self.assertEqual(counts["clean"]["quiet-disagree"], 1)
        self.assertEqual(counts["swapped"]["quiet-disagree"], 2)
