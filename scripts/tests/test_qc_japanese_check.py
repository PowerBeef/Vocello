"""An extra pitch observation needs a new passage and the original dictionary criterion."""
from unittest import TestCase
from unittest.mock import patch

from qc import fleurs, japanese_check as more
from qc.review_contract import MultimodalError


class JapaneseCheckTests(TestCase):
    def test_later_passages_do_not_depend_on_metadata_order(self):
        rows = [[str(i), f"{i}.wav", t, t, "", "12000", "MALE"] for i, t in enumerate("abcdefgh")]
        initial = fleurs._select(rows[::-1], "japanese", {"d"}, 3)
        whole = fleurs._select(rows, "japanese", {"d"}, 7)
        self.assertEqual(initial, dict(list(whole.items())[:3]))
        self.assertFalse(set(initial) & set(list(whole)[3:]))
        self.assertEqual(len(whole), 7)

    def test_separation_checks_all_public_texts_and_file_identity(self):
        a = {"language": "japanese", "text": "abc", "token": "a", "audioSHA256": "aa", "control": True}
        b = dict(a, text="def", token="b", audioSHA256="bb")
        more._separate([a], [b])
        for field in ("token", "text", "audioSHA256"):
            with self.subTest(field=field), self.assertRaises(MultimodalError):
                more._separate([a], [b | {field: a[field]}])
        with self.assertRaises(MultimodalError):
            more._separate([a], [b | {"control": False}])

    @patch.object(more, "RESAMPLES", 100)
    def test_resampling_keeps_positions_in_one_passage_together(self):
        a = {"fall": True, "delta": 1.}
        b = {"fall": False, "delta": -1.}
        c = dict(a, delta=None)
        mixed = more._resample([{"positions": [a, b]}, {"positions": [c]}])
        self.assertEqual(mixed["valid"], 100)
        self.assertEqual(mixed["range"], [1., 1.])
        self.assertEqual(mixed["passages"], 1)
        separate = [{"positions": [a]}, {"positions": [b]}]
        self.assertEqual(more._resample(separate), more._resample(separate))
        self.assertTrue(0 < more._resample(separate)["valid"] < 100)
        self.assertIsNone(more._resample([{"positions": [a]}])["range"])
        self.assertEqual(more._resample([{"positions": [c]}])["attempts"], 0)
