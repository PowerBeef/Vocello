"""Whole-passage repetition must be judged against the requested number of readings."""
import unittest

from qc import repeated_reading as rr, text_coverage as tc


class RepeatedReadingTests(unittest.TestCase):
    def test_two_copies_do_not_convict_an_explicitly_doubled_script(self):
        text = list("abcdefghijklmno")
        heard = {role: text * 2 for role in rr.sounds.ROLES}
        self.assertEqual(rr._pair(text, heard)["result"], "both")
        self.assertEqual(rr._pair(text * 2, heard)["result"], "neither")
        heard["phonesB"] = text
        self.assertEqual(rr._pair(text, heard)["result"], "one")
        heard["phonesB"] = []
        self.assertEqual(rr._pair(text, heard)["result"], "unavailable")
        self.assertEqual(rr._pair(text[:10], heard)["result"], "unavailable")

    def test_search_can_realign_but_requires_both_parts(self):
        a = list("abccdeffgghijj")
        for b in (a + a[2:], a + list("zzzzzzzzzzzzzz"), a[2:] + a[1:10], a + a + a):
            result = rr._compare(a, b)
            assert result is not None
            self.assertEqual(result["two"], tc.Alignment(2 * a, b).distance)
            self.assertEqual(result["one"], tc.Alignment(a, b).distance)
        self.assertTrue((rr._compare(a, a + a[2:]) or {})["twice"])
        self.assertFalse((rr._compare(a, a + list("zzzzzzzzzzzzzz")) or {})["twice"])

    def test_a_different_speaker_and_script_are_used_for_each_follow_up(self):
        held = [{"neutral": {"language": lang, "speaker": str(who), "text": "before"}}
                for lang in rr.voice_plan.LANGUAGES for who in (0, 1)]
        draws = [{"mode": "custom", "language": lang, "speaker": str(who), "cell": case,
                  "text": "once" if case != "second" else "twice"}
                 for lang in rr.voice_plan.LANGUAGES for who in range(9) for case in ("low", "high", "second")]
        selected = rr._new_groups({"draws": draws}, held)
        self.assertEqual(len(selected), 20)
        self.assertEqual(selected, rr._new_groups({"draws": draws[::-1]}, held))
        self.assertFalse({r["neutral"]["speaker"] for r in selected} & {"0", "1"})

    def test_failed_pairs_remain_in_the_denominator(self):
        rows = [{"arm": "retake", "excluded": "samePCM"},
                {"arm": "retake", "single": {"result": "both"}, "full": {"result": "neither"}}]
        summary = rr._challenges_summary(rows)["retake"]
        self.assertEqual(summary["single"]["attempts"], 2)
        self.assertEqual(summary["full"]["results"], {"excluded": 1, "neither": 1})
