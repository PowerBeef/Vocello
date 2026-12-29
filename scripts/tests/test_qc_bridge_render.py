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


class CalibrationContextTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.layout = store.Layout(Path(tmp.name))
        limits = {"warnFalseAlarmRate": 0.02, "warnFalseAlarmUpper": 0.06}
        levels = {"humanReference": limits}
        store.write_json_atomic(self.layout.config / "detectors.json", {"levels": levels})
        self.thresholds = self.layout.config / "thresholds-v1.json"
        self.eval = self.layout.root / "benchmarks/qc/eval-v1.json"
        measures = {"english": {"n": 100, "rate": 0.03, "upper": 0.08},
                    "korean": {"n": 115, "rate": 0.0174, "upper": 0.0614}}
        detector = {"languages": {lang: {"check": m} for lang, m in measures.items()},
                    "reportOnlyLanguages": {"japanese": "no human controls"}}
        store.write_json_atomic(self.thresholds, {
            "version": 1, "method": "human-reference", "scoringSHA256": "identity",
            "controls": {"languages": {k: {"takes": 200} for k in measures}},
            "detectors": {"pause": detector}})
        self.evaluation = {
            "version": 1, "thresholds": self.thresholds.name, "thresholdsSHA256": store.sha256_file(self.thresholds),
            "scoringSHA256": "identity", "levels": levels,
            "detectors": {"pause": {"languages": {
                k: {"level": "report-only", "humanFalseAlarms": m} for k, m in measures.items()}}}}
        store.write_json_atomic(self.eval, self.evaluation)
        self.flags = {
            "thresholds": self.thresholds.name, "thresholdsApplied": True, "levelsFromEval": True,
            "modelIdentities": {}, "scoringSHA256": "identity",
            "takes": [{"language": lang, "assessment": {
                "pause": {"required": True, "qualification": "uncalibrated", "inputStatus": status},
                "qualified": {"required": True, "qualification": "qualified"},
                "optional": {"required": False}}}
                      for lang, status in (("english", "complete"), ("english", "partial"),
                                           ("japanese", "complete"), ("korean", "complete"))]}

    def test_replacing_evaluation_bytes_invalidates_retained_qualification(self):
        from qc import fit

        directory = self.layout.runs / "test"
        flags = directory / "flags.json"
        store.write_json_atomic(flags, {"thresholds": self.thresholds.name, "levelsFromEval": True})
        self.assertEqual(fit.calibration_status(self.layout, directory), "unverified")
        receipt = dict(fit.calibration_identity(self.layout), flagsSHA256=store.sha256_file(flags))
        store.write_json_atomic(directory / "calibration.json", receipt)
        self.assertEqual(fit.calibration_status(self.layout, directory), "current")
        store.write_json_atomic(self.eval, dict(self.evaluation, version=12))
        self.assertEqual(fit.calibration_status(self.layout, directory), "stale")

    def test_counts_unqualified_once_even_when_inputs_are_missing(self):
        context = review_queue.calibration_context(self.layout, self.flags)
        self.assertEqual(context["status"], "current-reference")
        self.assertEqual(context["counts"], {"falseAlarmRate": 2, "noHumanControls": 1, "upperBoundOnly": 1})
        self.assertEqual(context["byLanguageAndDetector"]["english/pause"]["inputsIncomplete"], 1)

    def test_no_reason_inferred_from_stale_or_inconsistent_evidence(self):
        for change in ({"levelsFromEval": False}, {"thresholdsApplied": False}, {"scoringSHA256": "other"}):
            self.assertEqual(review_queue.calibration_context(self.layout, dict(self.flags, **change)),
                             {"status": "unavailable"})
        self.evaluation["detectors"]["pause"]["languages"]["english"]["humanFalseAlarms"]["rate"] = 0.0
        store.write_json_atomic(self.eval, self.evaluation)
        self.assertEqual(review_queue.calibration_context(self.layout, self.flags)["counts"]["unexplained"], 2)
        store.write_json_atomic(self.eval, dict(self.evaluation, thresholdsSHA256="wrong"))
        self.assertEqual(review_queue.calibration_context(self.layout, self.flags), {"status": "unavailable"})


class BridgeTests(unittest.TestCase):
    def test_current_candidate_binds_receipt_without_replacing_historical_pins(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp))
            cli = bridge._candidate(layout)
            shaders = [cli.parent / f"{name}.bundle/Contents/Resources/default.metallib" for name in bridge.SHADER_BUNDLES]
            for shader in shaders:
                shader.parent.mkdir(parents=True)
            shaders[0].write_bytes(b"shaders")
            cli.write_bytes(b"metal")
            provenance = cli.with_name(cli.name + ".provenance.json")
            provenance.write_bytes(b"first")
            historical = {"stableCommit": "release", "candidateCommit": "historical",
                          "artifacts": {"stableCLI": "stable", "candidateCLI": "old"}}
            with patch.object(bridge.screen, "require_screen_build", return_value={"optimization": "-O"}):
                result = bridge.current_contract(layout, historical, "new")
                self.assertEqual(result["artifacts"]["stableCLI"], "stable")
                self.assertEqual(result["artifacts"]["candidateCLI"], store.sha256_file(cli))
                self.assertEqual(result["engines"]["candidate"]["buildReceiptSHA256"], store.sha256_file(provenance))
                self.assertEqual(historical["artifacts"]["candidateCLI"], "old")
                # An older build has one shader library. Each of the others changes what is bound, and both are needed.
                bound = [result["artifacts"]["candidateShaders"]]
                self.assertEqual(bound, [store.sha256_file(shaders[0])])
                for alone in shaders[1:]:
                    alone.write_bytes(b"exact")
                    with self.assertRaisesRegex(ValueError, "one of the two exact shader libraries is missing"):
                        bridge.current_contract(layout, historical, "new")
                    alone.unlink()
                shaders[1].write_bytes(b"base")
                for shader, content in [(shaders[2], b"fast"), (shaders[2], b"other"), (shaders[1], b"changed")]:
                    shader.write_bytes(content)
                    bound.append(bridge.current_contract(layout, historical, "new")["artifacts"]["candidateShaders"])
                self.assertEqual(len(set(bound)), 4)
                provenance.write_bytes(b"replaced")
                self.assertNotEqual(result, bridge.current_contract(layout, historical, "new"))
                with self.assertRaisesRegex(ValueError, "distinct Metal candidate"):
                    bridge.current_contract(layout, historical, "release")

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
        self.assertEqual(result["requiredDecisions"]["strictIncomplete"], 4)
        self.assertEqual(result["incompleteCauses"], {"qualifiedMissing": 3, "unqualifiedMissing": 1})
        self.assertEqual(review_queue.pause_scope(feature(float("nan"))["features"]), "segmentation-unavailable")
        self.assertEqual(review_queue.pause_scope(feature(True)["features"]), "segmentation-unavailable")

    def test_no_interior_gap_is_distinct_from_an_unmeasured_excerpt(self):
        missing = ["pause.excerpt_phones", "pause.nonspeech_level_db"]
        decision = {"required": True, "qualification": "qualified", "decision": "not-assessed",
                    "inputStatus": "partial", "missingFeatures": missing}
        flags = {"t": {"assessment": {"pause.anomalous": decision}}}
        features = {"t": {"features": {"pause.longest_gap_seconds": {"value": 0.0}}}}
        result = review_queue.coverage(flags, features)
        self.assertEqual(result["partialPauseEvidence"], {"noInteriorGap": 1})
        self.assertEqual(result["requiredDecisions"]["strictIncomplete"], 1)
        self.assertEqual(decision["decision"], "not-assessed")
        gap = {"pause.longest_gap_seconds": {"value": 0.4, "start": 0.1, "end": 0.5},
               "pause.nonspeech_level_db": {"value": -30}}
        self.assertEqual(review_queue.pause_scope(gap), "required-excerpt-unavailable")
        gap["pause.excerpt_phones"] = {"value": 0, "start": 0.2, "end": 0.6}
        self.assertEqual(review_queue.pause_scope(gap), "excerpt-timing-mismatch")
        with self.assertRaises(ValueError):
            review_queue.pause_scope(gap, minimum=float("nan"))

    def test_cloned_speech_groups_separate_model_route_and_recognition(self):
        source = {"language": "french", "seed": 3, "referenceLanguage": "english", "crossLanguage": True}
        plan = {"a": source, "b": dict(source, referenceLanguage="french", crossLanguage=False)}
        rows = {"a": {"seed": 3, "outcome": "generated", "finalModelLanguage": "french"},
                "b": {"seed": 3, "outcome": "refused"}}
        groups, _ = review_queue._screen_groups({"mode": "clone"}, plan, rows)
        self.assertEqual(groups["french/clone-cross"]["modelLanguage"], {"target": 1})
        self.assertEqual(groups["french/clone-cross"]["recognizerLabels"], {})
        self.assertEqual(groups["french/clone-same"]["attempts"], {"refused": 1})
        with self.assertRaisesRegex(ValueError, "pairing"):
            review_queue._screen_groups({"mode": "clone"}, {"a": dict(source, crossLanguage=False)}, rows)

    def test_screen_edits_require_the_same_input_model_and_cached_transcript(self):
        import quality_screen as screen

        models = dict.fromkeys(screen.ASR_MODELS, "locked")
        with tempfile.TemporaryDirectory() as folder:
            layout = store.Layout(Path(folder))
            arm = layout.root / "arms/base"
            example = {"takeID": "a", "language": "english", "mode": "custom", "voice": "one",
                       "scriptID": "s", "seed": 1, "text": "a"}
            plan = {"takes": [example], "planSHA256": "p", "voices": []}
            take = dict(example, token="test", family="s", audio=str(arm / "wav/a.wav"), audioSHA256="sha")
            store.write_json_atomic(arm / "takes.json", {"arm": "base", "takes": [
                {"takeID": "a", "seed": 1, "outcome": "generated", "pcmSHA256": "pcm", "wav": "wav/a.wav"}]})
            scores = {"arm": "base", "runners": models, "planSHA256": "p",
                      "takesSHA256": store.sha256_file(arm / "takes.json"),
                      "scores": {"a": {"errorRate": dict.fromkeys(models, 0.0)}}}
            store.write_json_atomic(arm / "scores.json", scores)
            with (patch.object(screen, "checked_plan", return_value=plan),
                  patch.object(screen, "scoring_identities", return_value=(models, models)),
                  patch.object(screen, "pcm_digest", return_value="pcm"), patch.object(store, "take_variant"),
                  patch.object(store, "read_result", return_value={"outputs": {"text": "a"}}) as cached):
                def read(row):
                    return review_queue._screen_context(layout, [row])[0]["test"]["asr"]
                self.assertEqual(read(take), "lower")
                cached.return_value = None
                self.assertEqual(read(take), "unavailable")
                cached.return_value = {"outputs": {"text": "b"}}
                with self.assertRaisesRegex(ValueError, "edits"):
                    read(take)
                for change in ({"seed": 2}, {"text": "b"}, {"language": "french"}, {"referenceText": "other"}):
                    with self.assertRaisesRegex(ValueError, "source|conditioning"):
                        read(dict(take, **change))
                store.write_json_atomic(arm / "scores.json", dict(scores, runners=dict.fromkeys(models, "different")))
                with self.assertRaisesRegex(ValueError, "binding"):
                    read(take)


class JapaneseReadoutTests(unittest.TestCase):
    def test_group_excludes_repeats_but_keeps_refusals_and_missing_readings(self):
        from qc import bridge_japanese as detail

        models = detail.screen.ASR_MODELS
        generated = {"takeID": "chosen", "outcome": "generated", "durationSeconds": 8.5,
                     "fastQC": {"writtenOutputVerdict": "pass", "instabilityVerdict": "warn", "verdict": "warn"}}
        refused = {"takeID": "other", "outcome": "refused"}
        item = {"request": {"language": "japanese"}, "case": "example", "repeat": 0}
        data = [{"audio": "mock.wav", "takeID": "chosen", "audioSHA256": "a" * 64, "text": "private original"}]
        scores = {"chosen": {"errorRate": dict.fromkeys(models, 0.6)}}
        cache = {"outputs": {"language": "japanese", "languageWindows": [{"language": "japanese"}],
                             "text": "private recognition"}}
        reads = {"reader": "test", "rates": [{"kana": 0.1, "ipa": 0.15}] * 2}
        import numpy as np
        with (patch("qc.multimodal_audio.read_wav_mono_float", return_value=(np.ones(2400), 24000)),
              patch.object(detail.store, "take_variant", return_value=None),
              patch.object(detail.store, "read_result", side_effect=[cache, {"outputs": {}}, cache, {"outputs": {}}]),
              patch.object(detail, "_readings", return_value=reads)):
            result = detail.details(store.Layout(), [item, dict(item, repeat=1), item],
                                    {"stable": [generated, generated, refused], "candidate": [refused, refused, generated]},
                                    {"stable": data, "candidate": data}, dict.fromkeys(models), dict.fromkeys(models),
                                    {"stable": scores, "candidate": scores})
        self.assertNotIn("private", str(result))
        group = result["cases"]["example"]
        self.assertEqual(group["stableToCandidate"], {"bothHigh/refused": 1, "refused/bothHigh": 1})
        for arm in ("stable", "candidate"):
            self.assertEqual(group[arm]["firstDraws"], 2)
            self.assertEqual(group[arm]["bothHighByFastQC"], {"warn": 1})
            self.assertEqual(group[arm]["writtenOutput"], {"pass": 1})
            self.assertEqual(group[arm]["instability"], {"warn": 1})
            self.assertEqual(group[arm]["models"][models[0]]["kana"]["mean"], 0.1)
            self.assertIsNone(group[arm]["models"][models[1]]["ipa"]["mean"])
            self.assertEqual(group[arm]["models"][models[1]]["language"], {"missing": 1})

    def test_whole_language_does_not_override_missing_or_conflicting_windows(self):
        from qc.bridge_japanese import _language, _stats

        row = {"language": "japanese", "languageWindows": [{"language": "japanese"}]}
        self.assertEqual(_language(row), "japaneseThroughout")
        self.assertEqual(_language(dict(row, languageWindows=[])), "wholeFileOnly")
        self.assertEqual(_language(dict(row, languageWindows=[{"language": "french"}])), "otherOrMixed")
        self.assertEqual(_stats([None, -1, True, 0, float("nan")]), {"mean": 0, "median": 0, "n": 1, "missing": 4})


class BridgeAnalysisTests(unittest.TestCase):
    def test_cache_replay_requires_original_render_evaluators_and_scores(self):
        from qc.bridge_analysis import verify_replay

        scores = {"stable": {"attempt": {"errorRate": {"model": 0.0}}}}
        stored = {"summary": {"renderSHA256": "render", "evaluatorSHA256": {"model": "pinned"}}, "scores": scores}
        verify_replay(stored, "render", {"model": "pinned"}, scores)
        for render, identity, proposed in (("other", "pinned", scores), ("render", "new", scores),
                                           ("render", "pinned", {})):
            with self.assertRaisesRegex(ValueError, "retained evidence"):
                verify_replay(stored, render, {"model": identity}, proposed)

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
