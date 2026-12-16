"""Anonymous cue checks for the two-vowel prominence study."""
import unittest

import numpy as np

from qc import phones, word_prominence as test


def dictionary(*items):
    return {"words": [{"phones": phones.segment_ipa(s), "ipa": s} for s in items],
            "phones": [p for s in items for p in phones.segment_ipa(s)]}


class ProminenceTests(unittest.TestCase):
    def test_consonant_onset_and_internal_marks_do_not_become_phones(self):
        sequence, pairs = test._targets(dictionary("ˈkata", "kˈata", "kaˈta", "katˈa"))
        self.assertEqual([a["mark"] for a in pairs], [0, 0, 1, 1])
        self.assertEqual(len({v["form"] for v in pairs}), 1)
        self.assertEqual([sequence[i] for v in pairs for i in v["indices"]], ["a"] * 8)

    def test_unknown_secondary_adjacent_and_conflicting_marks_abstain(self):
        _, pairs = test._targets(dictionary("ˈka", "kata", "ˌkatˈa", "ˈkatˈa", "kˈai", "kataˈ", "ˈkataka"))
        self.assertFalse(pairs)

    def test_alignment_does_not_see_vowel_quality_and_requires_a_unique_time(self):
        def packet(seq):
            return {"phones": [{"phone": p, "start": i / 10, "end": i / 10 + .02}
                               for i, p in enumerate(seq)]}
        vowels = test._centers(list("katap"), packet("ketip"), 1.)
        self.assertEqual(set(vowels), {1, 3})
        self.assertEqual(vowels[1][1], "e")
        self.assertAlmostEqual(vowels[1][2], .1)
        self.assertFalse(test._centers(list("ta"), packet("tae"), 1.))
        self.assertFalse(test._centers(list("ta"), dict(packet("ta"), truncated=True), 1.))
        self.assertFalse(test._centers(list("ta"), packet("ta"), .05))

    def test_pitch_time_and_amplitude_separate_with_a_fixed_gain(self):
        audio = np.full(16000, .2)
        audio[2600:3800] = .4
        track = np.full(100, np.nan)
        track[18:23], track[48:53] = 4., 1.
        pair = {"indices": [0, 2], "mark": 1, "form": "x"}
        view = {0: (.2, "a", .18), 2: (.5, "e", .1)}
        a = test._compare(pair, [view] * 2, audio, 16000, track)
        b = test._compare(pair, [view] * 2, audio / 3, 16000, track)
        self.assertEqual(a, b)
        self.assertAlmostEqual(a["level"], 6.0206, places=5)
        self.assertEqual([a[k] for k in ("pitch", "spacing", "shift")], [3., .08, 0.])
        self.assertIsNone(test._compare(pair, [view] * 2, audio, 16000, np.array([]))["pitch"])
        wrong = {**view, 0: (.1, "a", .18)}
        self.assertEqual(test._compare(pair, [view, wrong], audio, 16000, track)["status"], "time")
        self.assertEqual(test._compare(pair, [view, {}], audio, 16000, track)["status"], "alignment")

    def test_new_forms_and_positions_need_both_directions(self):
        def item(mark, level, form):
            return {"status": "aligned", "vowels": [["a", "i"], ["e", "u"]], "mark": mark,
                    "form": form, "level": level, "pitch": 0., "shift": 0., "spacing": None}
        prior = test._prior([item(0, 1., "known")])
        self.assertGreater(test._quality(prior, [["a", "i"], ["e", "u"]]) or 0, 0)
        self.assertIsNone(test._quality(prior, [["a", "i"], ["i", "a"]]))
        pairs = [item(0, 1., "known"), item(1, 1., "x"), item(0, 2., "y"), item(0, 0., "z")]
        self.assertIsNone(test._direction(pairs[:1], "level")["balanced"])
        result = test._report([{"tested": 4, "pairs": pairs}], {"known"}, prior)
        self.assertEqual(result["fresh"], 3)
        self.assertEqual(result["byCue"]["level"]["balanced"], .375)
        self.assertEqual(result["byCue"]["vowel"]["balanced"], .5)
        self.assertEqual(result["byCue"]["pitch"]["balanced"], .5)
        self.assertEqual(result["common"], 0)
