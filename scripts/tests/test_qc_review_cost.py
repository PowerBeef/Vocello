"""Synthetic controls for the review-cost replay. No cut fitting or new audio."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import review_cost as cost  # noqa: E402


class ReviewCostTests(unittest.TestCase):
    def test_current_bounds_are_minimal_not_a_budget_for_sequential_sampling(self):
        limits = {"warnFalseAlarmRate": 0.02, "warnFalseAlarmUpper": 0.06}
        for k in range(4):
            n = cost._check_n(k, limits)
            def passes(total):
                rate = cost.fit.weighted_rate([i < k for i in range(total)], [1.0] * total)
                return rate["rate"] <= 0.02 and rate["upper"] <= 0.06
            self.assertTrue(passes(n))
            self.assertFalse(passes(n - 1))
        self.assertGreater(cost._check_n(2, limits), 115)
        with self.assertRaises(ValueError):
            cost._check_n(-1, limits)

    def test_planning_does_not_treat_excess_alerts_as_imprecision(self):
        bad = {"required": 12, "reason": "falseAlarmRate"}
        close = {"required": 4, "reason": "upperBoundOnly", "controls": {"check": {"n": 115, "upper": 0.0614},
                                                                          "flagged": 2}}
        report = cost._planning({"byLanguageAndDetector": {"high": bad, "close": close}},
                                {"warnFalseAlarmRate": 0.02, "warnFalseAlarmUpper": 0.06}, 150)
        self.assertEqual(set(report["upperBoundOnly"]), {"close"})
        self.assertEqual(report["decisions"]["falseAlarmRate"], 12)
        self.assertGreater(report["upperBoundOnly"]["close"]["oneMoreAlertMinimumN"], 115)

    def test_human_rate_has_no_imputation_and_counts_each_union_once(self):
        rows = [cost._row("truncated", False, "unavailable", current=True, family="a"),
                cost._row("bothHigh", True, "review", current=False, family="a"),
                cost._row("below", True, "outOfScope", current=None, family="b"),
                cost._row("split", False, "outOfScope", current=False, family="c"),
                cost._row("unavailable", False, "unavailable", current=False, family="b")]
        result = cost._summarize(rows)
        counts = result["events"]
        self.assertEqual((result["rows"], result["twoUsable"], counts["union"]), (5, 3, 4))
        self.assertEqual((result["families"], result["familiesWithAlerts"], result["largestFamilyAlertCount"]), (3, 2, 2))
        self.assertEqual(result["bothHighRateWhenUsable"]["n"], 3)
        self.assertEqual(result["reviewRate"]["rate"], 0.8)
        self.assertEqual((counts["unionWithoutCurrentFlag"], counts["unionWithoutCurrentScore"]), (2, 1))
        self.assertEqual(counts["bothHighWithoutCurrentFlag"], 1)
        self.assertEqual(counts["bothHighNonTarget"], 1)
        with self.assertRaises(ValueError):
            cost._row("unavailable", True, "unavailable", current=None, family="a")

    def test_fresh_files_from_an_existing_person_never_count_as_new_speakers(self):
        def clip(name, sha, **overrides):
            return {"language": "korean", "speaker": name, "text": "test", "durationSeconds": 10,
                    "wavSHA256": sha, **overrides}
        corpus = {"clips": [clip("a", "used"), clip("a", "fresh"), clip("b", "other"), clip("b", "another"),
                            clip("c", "dev"), clip("d", "bad", clippedSamples=1)]}
        with patch.object(cost.controls, "DEFAULT_SOURCES", ("mock:korean",)), \
                patch.object(cost.controls, "_manifest", return_value=(corpus, None)), \
                patch.object(cost.calibrate, "half_for_family",
                             side_effect=lambda f: "calibration" if f.endswith(":c") else "check"):
            result = cost._inventory({"human:mock:a"}, {"used"})["korean"]
        self.assertEqual(result, {"otherClipsOnCheckSide": 3, "newCheckSpeakers": 1, "clipsFromNewCheckSpeakers": 2})
