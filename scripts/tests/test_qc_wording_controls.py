"""Alter the expected script independently of both recognizers."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import features, wording_controls as w  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class WordingTests(unittest.TestCase):
    @staticmethod
    def source(tag="a", start=1, count=6, lang="english"):
        units = [chr(97 + (i % 26)) for i in range(start, start + count)]
        return {"token": tag, "language": lang, "text": " ".join(units) + "."}

    def test_donor_is_nearest_distinct_script_independent_of_order(self):
        a, b, c = self.source(), self.source("b", 8), self.source("c", 11, 10)
        duplicate = dict(a, token="d")
        short = self.source("e", 10, 2)
        rows = [a, b, c, duplicate, short]
        pairs = w._pair(rows)
        self.assertEqual(pairs, w._pair(rows[::-1]))
        self.assertEqual(pairs["a"], b)
        self.assertNotIn("e", pairs)
        with self.assertRaises(MultimodalError):
            w._pair([a, dict(b, language="french")])

    def test_exact_readings_recover_changes_and_cut_points(self):
        for lang in ("english", "japanese", "korean"):
            a, b = self.source(lang=lang), self.source("b", 10, lang=lang)
            changes = w._variants(a, b)
            words = features.normalize_text(a["text"], lang)
            self.assertEqual(set(changes), set(w.CASES))
            for key, edit in changes.items():
                target = features.normalize_text(edit["text"], lang)
                joint = w._joint(target, [words, words], edit)
                assert joint is not None
                self.assertEqual(joint["identical"], key in ("original", "normalized"))
                if edit.get("size"):
                    self.assertEqual(joint["atEdit"], edit["size"])
            self.assertEqual(features.normalize_text(changes["normalized"]["text"], lang), words)
            self.assertNotIn(" ", changes["normalized"]["text"] if lang == "japanese" else "")

    def test_tied_repeats_are_not_assigned_to_one_occurrence(self):
        xs = ["a", "b"]
        self.assertIsNone(w._joint(xs, [xs], {}))
        self.assertIsNone(w._joint(xs, [xs, []], {}))
        report = w._joint(["a", "b", "b"], [xs, xs], {"start": 2, "size": 1})
        assert report is not None
        self.assertEqual(report["atEdit"], 0)
        self.assertFalse(report["identical"])

    def test_partial_phonetic_cache_cannot_be_scored_as_quiet(self):
        alarm = {"features": [{"name": k, "direction": "high"} for k in w.FIELDS]}
        edit = self.source()
        asrs = {k: {"text": edit["text"]} for k in w.ROLES}
        with (patch.object(w.features, "asr_phonetic_features", return_value={}),
              patch.object(w.detectors, "human_reference_best", return_value=(0., "", {}))):
            row = w._score(w.store.Layout(), "english", edit, asrs, {}, alarm, {"features": dict.fromkeys(w.FIELDS)})
        self.assertEqual(row["result"], "unavailable")
        self.assertTrue(row["joint"]["identical"])

    def test_paired_alarms_exclude_original_alerts_missing_and_short_inputs(self):
        def row(old, new):
            return {"tests": {"original": {"joint": {"identical": True, "unmatched": 0}, "result": old},
                              "different": {"joint": None, "result": new}}}

        rows = [row("alarm", "alarm"), row("quiet", "alarm"), row("quiet", "unavailable"), row("quiet", "quiet")]
        rows[-1]["tests"].pop("different")
        data = w._count(rows)["different"]
        self.assertEqual([data[k] for k in ("eligible", "excluded", "cleanPairs", "newAlarms")], [3, 1, 1, 1])
        self.assertEqual(data["alarms"], {"alarm": 2, "unavailable": 1})
