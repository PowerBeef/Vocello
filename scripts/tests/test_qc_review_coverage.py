"""Diagnostic triage may explain gaps but never clear a decision."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import detectors, fit, review_coverage as coverage, store  # noqa: E402


class CoverageTriageTests(unittest.TestCase):
    def test_phrasing_is_source_only_and_keeps_uncertain_boundaries(self):
        for text, label in (
            ("One short line?!", "unmarked"), ("「一文。」", "unmarked"),
            ("一。二。", "sentenceCandidate"), ("a\nb", "sentenceCandidate"),
            ("1.5", "sentenceCandidate"), ("a，b", "phraseCandidate"),
            ("a—b", "phraseCandidate"), ("a/b", "ambiguous"), ("...", "unknown"),
        ):
            with self.subTest(label=label):
                self.assertEqual(coverage._phrasing(text), label)

    def test_missing_pause_does_not_set_expectation_or_erase_an_alert(self):
        item = {"required": True, "inputStatus": "partial", "qualification": "uncalibrated",
                "decision": "not-assessed", "missingFeatures": ["pause.excerpt_phones", "pause.nonspeech_level_db"]}
        source = {"takeID": "one", "token": "private", "text": "First. Second.", "language": "english"}
        flags = {"takes": [{**source, "assessment": {"pause.anomalous": item}}]}
        rows = {"private": {"features": {"pause.longest_gap_seconds": {"value": 0}}}}
        with (patch.object(store, "load_takes", return_value={"takes": [source]}),
              patch.object(coverage.review_queue, "_screen_context",
                           return_value=({"private": {}}, {"planSHA256": "test"})) as context):
            plan = coverage._pause_plan(store.Layout(), "test", flags, rows, 0.4)
            self.assertEqual(plan["strata"]["sentenceCandidate"], {"required": 1, "noGap": 1, "alsoUnqualified": 1})
            self.assertNotIn("private", str(plan))
            self.assertNotIn("First", str(plan))
            item["decision"] = "warn"
            plan = coverage._pause_plan(store.Layout(), "test", flags, rows, 0.4)
            self.assertEqual(plan["strata"]["sentenceCandidate"]["preserveDetection"], 1)
            context.return_value = ({}, {})
            with self.assertRaisesRegex(ValueError, "verified screen"):
                coverage._pause_plan(store.Layout(), "test", flags, rows, 0.4)

    def test_short_and_absent_gaps_do_not_hide_detections_or_missing_features(self):
        item = {"decision": "not-assessed", "missingFeatures": ["pause.excerpt_phones"]}
        gap = {"value": 0.39, "start": 0, "end": 0.39}
        features = {"pause.longest_gap_seconds": gap, "pause.nonspeech_level_db": {"value": -23}}

        def route():
            return coverage._route("pause.anomalous", item, features, 0.4)

        self.assertEqual(route(), "shortGap")
        item["decision"] = "warn"
        self.assertEqual(route(), "preserveDetection")
        item["decision"] = "not-assessed"
        features["pause.excerpt_phones"] = {"value": float("nan")}
        self.assertEqual(route(), "inspectInputs")
        del features["pause.excerpt_phones"]
        gap.update(value=0.4, end=0.4)
        self.assertEqual(route(), "inspectInputs")
        gap.update(value=0.0)
        self.assertEqual(route(), "inspectInputs")
        del features["pause.nonspeech_level_db"]
        item["missingFeatures"].append("pause.nonspeech_level_db")
        self.assertEqual(route(), "noGap")
        item["missingFeatures"].append("pause.voiced_blips")
        self.assertEqual(route(), "inspectInputs")

    def test_calibration_replay_uses_one_leading_feature_and_counts_families(self):
        rule = {"features": [{"name": n, "direction": "higher"} for n in ("a", "b")]}
        rows = [{"family": f, "features": {n: {"value": v} for n in ("a", "b")}}
                for f, v in (("private1", 1), ("private1", 1), ("private2", 0))]
        rate = fit.weighted_rate([True, True, False], [1.0] * 3)
        ref = {"cut": 0.9, "measured": {"a": 3, "b": 3}, "check": dict(rate, speakers=2),
               "features": {n: [0.0] * len(detectors.QUANTILE_GRID) for n in ("a", "b")}}
        result = coverage._drivers(rule, ref, rows)
        self.assertEqual(result["leadingFeatures"], {"a": 2})
        self.assertEqual(result["flaggedSpeakers"], 1)
        self.assertEqual(result["largestSpeakerCount"], 2)
        self.assertNotIn("private", str(result))
        ref["check"]["upper"] = 0.1
        with self.assertRaisesRegex(ValueError, "reproduces"):
            coverage._drivers(rule, ref, rows)

    def test_duplicate_and_stale_runs_rejected(self):
        with self.assertRaisesRegex(ValueError, "distinct"):
            coverage.summarize(store.Layout(), ["one", "one"], explain=False)
        with patch.object(coverage.lanes, "_load_run", return_value=({}, {}, {}, False, {})):
            with self.assertRaisesRegex(ValueError, "current"):
                coverage.summarize(store.Layout(), ["example"], explain=False)
        with tempfile.TemporaryDirectory() as name:
            layout = store.Layout(Path(name))
            with self.assertRaisesRegex(ValueError, "private"):
                coverage._private_run(layout, "../other")
            layout.runs.mkdir(parents=True)
            (layout.runs / "link").symlink_to(layout.root)
            with self.assertRaisesRegex(ValueError, "private"):
                coverage._private_run(layout, "link")

    def test_missing_pause_and_calibration_overlap_count_once(self):
        layout = store.Layout()
        path = fit.latest_thresholds(layout)
        assert path
        flags = {"takes": [{"token": "private", "language": "japanese", "assessment": {
            "pause.anomalous": {"qualification": "uncalibrated", "inputStatus": "partial",
                                "decision": "not-assessed", "required": True,
                                "missingFeatures": ["pause.excerpt_phones", "pause.nonspeech_level_db"]}}}]}
        rows = {"private": {"features": {"pause.longest_gap_seconds": {"value": 0}}}}
        assessment = {"execution": "complete", "decision": "not-assessed", "coverage": "incomplete"}
        context = {"status": "current-reference", "thresholdsSHA256": store.sha256_file(path),
                   "evaluationSHA256": "eval", "counts": {"noHumanControls": 1},
                   "byLanguageAndDetector": {"japanese/pause.anomalous": {
                       "required": 1, "inputsIncomplete": 1, "reason": "noHumanControls"}}}
        with (patch.object(coverage.lanes, "_load_run", return_value=(flags, {}, rows, True, assessment)),
              patch.object(coverage.review_queue, "calibration_context", return_value=context),
              patch.object(store, "sha256_file", return_value=context["thresholdsSHA256"])):
            data = coverage.summarize(layout, ["first", "second"], explain=False)
            self.assertEqual(data["requiredDecisions"]["strictIncomplete"], 2)
            self.assertEqual(data["missingInputRoutes"], {"noGap": 2})
            self.assertEqual(data["unqualified"], {"noHumanControls": 2})
            self.assertNotIn("private", str(data))
            context["status"] = "unavailable"
            with self.assertRaisesRegex(ValueError, "unavailable"):
                coverage.summarize(layout, ["first"], explain=False)
