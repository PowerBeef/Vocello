"""The development bridge never installs anything or promotes a partial arm."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_render as bridge, review_queue, store  # noqa: E402


class BridgeTests(unittest.TestCase):
    def test_japanese_followup_is_bound_and_separate_from_discovery(self):
        from collections import Counter

        layout = store.Layout()
        contract, attempts = bridge.review_bridge.workload(layout, japanese=True)
        self.assertEqual(len(attempts), 18)
        self.assertTrue(contract["neverGates"])
        first = {(r["case"], r["seedSet"]): r["request"] for r in attempts if not r["repeat"]}
        self.assertEqual(Counter(case for case, _ in first),
                         {"whole": 8, "length-control": 4, "sentence-1": 2, "sentence-2": 2})
        self.assertEqual({seed for case, seed in first if case == "whole"}, set(range(42, 50)))
        self.assertEqual(len({r["seed"] for (case, _), r in first.items() if case == "whole"}), 8)
        self.assertTrue(all(r["route"] == "never" and "reference" not in r for r in attempts))
        for seed in (40, 41):
            panel = bridge.screen.build_plan(bridge.screen.load_screen("metal4-parity-single-ends"), seed)
            original = panel["takes"][53]
            halves = [first[f"sentence-{n}", seed] for n in (1, 2)]
            self.assertEqual("".join(t["text"] for t in halves), original["text"])
            self.assertTrue(all(t["seed"] == original["seed"] for t in halves))
        for seed in range(42, 46):
            a, b = first["whole", seed], first["length-control", seed]
            self.assertEqual(a["seed"], b["seed"])
            self.assertEqual(len(a["text"]), len(b["text"]))
            self.assertNotEqual(a["text"], b["text"])
        with patch.object(bridge.review_bridge, "japanese_requests", return_value=[]):
            with self.assertRaisesRegex(ValueError, "drift"):
                bridge.review_bridge.workload(layout, japanese=True)

    def test_rejects_changed_package_before_expansion(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            release = root / "build/artifacts/quality-promotion/v3.2.1/release"
            release.mkdir(parents=True)
            (release / "Vocello-macos26-cli.pkg").write_bytes(b"changed")
            with patch.object(bridge, "_check") as check, self.assertRaisesRegex(ValueError, "unexpected stable"):
                bridge.binaries(store.Layout(root), {"artifacts": {"stablePackage": "0" * 64}}, root)
            check.assert_not_called()

    def test_seed_and_routing(self):
        request = {"mode": "custom", "speaker": "test", "language": "english", "text": "1", "seed": 42,
                   "variation": "expressive", "voice": "test"}
        row = {"request": request, "variant": "speed", "route": "never"}
        def args(item):
            return bridge.command(Path("vocello"), item, Path("output.wav"), ["--no-input"])
        single = args(row)
        self.assertEqual(single[single.index("--long-form") + 1], "never")
        long = args(dict(row, route=None))
        self.assertEqual(long[long.index("--long-form") + 1], "always")
        cloned = args(dict(row, reference={}))
        self.assertIn("--confirm-consent", cloned)
        self.assertNotIn("--language", cloned)
        for argv in (single, long, cloned):
            self.assertEqual(argv[argv.index("--seed") + 1], "42")

    def test_preserves_refusal_and_stops_on_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / "stable"
            attempts = [{"case": "test", "seedSet": 40, "repeat": i, "request": {"seed": 8}} for i in range(3)]
            with (patch.object(bridge.screen, "load_screen"), patch.object(bridge.screen, "build_plan", return_value={"voices": []}),
                  patch.object(bridge, "command", return_value=[]),
                  patch.object(bridge, "_invoke", side_effect=[(1, {"error": {"code": "qc_rejected"}}), (124, {})]),
                  self.assertRaisesRegex(ValueError, "partial bridge")):
                bridge._arm(store.Layout(root), path, root / "cli", attempts, root / "models")
            self.assertEqual([r["outcome"] for r in store.read_json(path / "outcomes.json")], ["refused", "failed"])

    def test_short_gap_never_reclassifies_detections_or_missing_evidence(self):
        def feature(length):
            return {"features": {"pause.longest_gap_seconds": {"value": length, "start": 0, "end": length},
                                  "pause.nonspeech_level_db": {"value": -40}}}
        def flag(decision, qualified):
            return {"assessment": {"pause.anomalous": {"decision": decision, "inputStatus": "partial",
                    "missingFeatures": ["pause.excerpt_phones"], "required": True, "qualification": qualified}}}
        flags = {str(i): flag("warn" if i == 1 else "not-assessed", "uncalibrated" if i == 2 else "qualified")
                 for i in range(4)}
        features = {k: feature(0.399 if k != "3" else 0.4) for k in flags}
        result = review_queue.coverage(flags, features)
        self.assertEqual(result["partialPauseEvidence"],
                         {"shortGapOnly": 1, "preserveDetection": 1, "unqualified": 1, "otherMissing": 1})
        self.assertEqual(result["requiredDecisions"]["missing"], 4)
        self.assertEqual(review_queue.pause_scope(feature(float("nan"))["features"]), "segmentation-unavailable")
        self.assertEqual(review_queue.pause_scope(feature(True)["features"]), "segmentation-unavailable")


class BridgeAnalysisTests(unittest.TestCase):
    def test_digit_grouping_keeps_leading_zeroes_and_abstains_on_words(self):
        from qc.bridge_analysis import _digit_grouping

        for heard, status in [(None, "unavailable"), ("0 1 2", "sameUnits"), ("012", "sameDigitsRegrouped"),
                              ("12", "differentDigits"), ("021", "differentDigits"), ("", "needsReview"),
                              ("zero 1 2", "needsReview")]:
            with self.subTest(status=status):
                self.assertEqual(_digit_grouping("0 1 2", heard, "english"), status)

    def test_refusals_and_repeats_do_not_inflate_pair_count(self):
        from qc import bridge_analysis as analysis

        models = bridge.screen.ASR_MODELS
        attempts = [{"case": "first", "seedSet": 40, "repeat": 0}, {"case": "first", "seedSet": 40, "repeat": 1},
                    {"case": "second", "seedSet": 41, "repeat": 0}]
        rows = [{"outcome": "generated", "pcmSHA256": "abc", "takeID": k} for k in ("one", "two", "three")]
        other = [*rows[:2], {"outcome": "refused", "takeID": "three"}]
        left: dict[str, dict] = {k: {"errorRate": dict.fromkeys(models, 0.2)} for k in ("one", "two", "three")}
        right: dict[str, dict] = {k: {"errorRate": dict(zip(models, [0.1, 0.9]))} for k in ("one", "two")}
        summary = analysis.summary(other, right, attempts)
        self.assertEqual(summary["exactRepeatPCM"], 1)
        self.assertEqual(summary["split"], 2)
        self.assertEqual(summary["refused"], 1)
        cases = analysis.first_draw_cases(other, right, attempts)
        self.assertEqual(cases["first"]["split"], 1)
        self.assertEqual(cases["second"]["refused"], 1)
        left["one"]["speakerSimilarityWorstWindow"] = 0.75
        right["one"]["speakerSimilarityWorstWindow"] = 0.5
        right["one"]["speakerSimilarityLate"] = 0.5
        result = analysis.paired_metrics({"stable": rows, "candidate": other},
                                         {"stable": left, "candidate": right}, attempts)
        self.assertEqual(result["firstDraws"], 2)
        self.assertEqual(result["sharedGenerated"], 1)
        self.assertEqual(result["errorRate"]["betterFamily"]["n"], 1)
        self.assertEqual(result["errorRate"][models[1]]["increased"], 1)
        self.assertIsNone(result["cloneSimilarity"]["meanDelta"])
        self.assertEqual(result["cloneWorstWindow"]["meanDelta"], -0.25)
        self.assertEqual(result["cloneLate"]["n"], 0)
        self.assertIsNone(result["cloneLate"]["meanDelta"])
        self.assertIsNone(analysis._rates({"errorRate": {models[0]: 0.2}}))

    def test_omitted_or_reseeded_attempts_are_invalid(self):
        from qc import bridge_analysis as analysis

        plan = [{"case": "a", "seedSet": 40, "repeat": 0, "request": {"seed": 6}}]
        row = {"takeID": "a-40-0", "outcome": "refused", "seed": 6, "exit": 1}
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(analysis._inputs(Path(folder), "stable", plan, [row], {}), [])
            for rows in ([], [dict(row, seed=5)], [dict(row, exit=0)], [row, row]):
                with self.assertRaises(ValueError):
                    analysis._inputs(Path(folder), "stable", plan, rows, {})
