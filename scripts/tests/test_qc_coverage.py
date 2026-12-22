"""QC coverage policy: absence of a qualified decision cannot silently pass."""
import contextlib
import io
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np
from qc import assessment, detectors, features, fidelity, forensics, input_report, lanes, store


class CoverageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.layout = store.Layout(Path(self.temp.name))
        self.config = detectors.load_config()
        store.write_json_atomic(self.layout.config / "detectors.json", self.config)

    def tearDown(self):
        self.temp.cleanup()

    def baseline(self):
        return {item["name"]: features.feature(-23 if item["name"] == "level.lufs" else
                    -3 if item["name"] == "level.true_peak_dbtp" else
                    -80 if item["name"] == "pause.nonspeech_level_db" else 0)
                for detector in self.config["detectors"] for item in detector["features"]
                if item["name"].split(".")[0] in ("signal", "pause", "engine", "level")}

    def score(self, values):
        self.rows = [{"token": "one", "language": "french", "features": values},
                     {"token": "two", "language": "french", "features": self.baseline()}]
        return lanes.score_run(self.layout, self.config, self.rows, {}, lane="clone-lane")

    def qualified(self, decision="pass", lane="clone-lane", missing=False):
        # Real scoring against deterministic local fits. The advisory detector
        # deliberately crosses a warning threshold on both takes.
        values = self.baseline()
        for detector in self.config["detectors"]:
            for item in detector["features"]:
                values.setdefault(item["name"], features.feature(0))
        values.update({"pitch.agreeing_seconds": features.feature(2),
                       "pitch.reference_agreeing_seconds": features.feature(2)})
        self.rows = [{"token": token, "language": "french", "features": dict(values)} for token in ("one", "two")]
        if missing:
            self.rows[1]["features"].pop("pause.longest_gap_seconds")
        models = {role: {"id": name, "runnerSHA256": "test-runner"} for role, name in self.config["models"].items()}
        fits, evaluated = {}, {}
        for detector in self.config["detectors"]:
            name = detector["id"]
            hit = name == "level.loudness" or (decision != "pass" and name == "signal.artifacts")
            model = {"weights": [0] * len(detector["features"]), "intercept": 2 if hit else -2, "cut": .5}
            fits[name] = {"models": {"french": model}}
            level = decision if name == "signal.artifacts" and decision != "pass" else "warn"
            evaluated[name] = {"languages": {"french": {"level": level}}}
        path = self.layout.config / "thresholds-v1.json"
        store.write_json_atomic(path, {"schema": "vocello.qc.thresholds/2", "version": 1, "models": models,
                                       "scoringSHA256": detectors.scoring_identity(self.layout)["sha256"],
                                       "normalization": {}, "detectors": fits})
        store.write_json_atomic(self.layout.root / "benchmarks/qc/eval-v1.json",
                                {"version": 1, "thresholdsSHA256": store.sha256_file(path), "detectors": evaluated})
        return lanes.score_run(self.layout, self.config, self.rows, models, lane=lane)

    def write(self, flags, lane="clone-lane"):
        flags.update(run="clone-test", lane=lane)
        directory = self.layout.runs / "clone-test"
        scoring = detectors.scoring_identity(self.layout)
        rows = getattr(self, "rows", [{"token": "one", "language": "french", "features": self.baseline()}])
        controls = {take["token"] for take in flags["takes"] if take.get("control")}
        store.write_json_atomic(directory / "flags.json", flags)
        store.write_json_atomic(directory / "features.json", {
            "schema": lanes.FEATURES_SCHEMA, "run": flags["run"], "lane": lane, "takes": rows,
            "scoringSHA256": flags["scoringSHA256"], "models": flags.get("modelIdentities", {}),
            "scoring": {"files": scoring["files"], "norms": scoring["norms"]},
            "detectorsSHA256": detectors.config_digest(self.layout)})
        store.write_json_atomic(directory / "takes.json", {"schema": store.TAKES_SCHEMA, "takes": [
            {"token": row["token"], "language": row["language"], "control": row["token"] in controls}
            for row in rows]})
        return directory

    @contextlib.contextmanager
    def runners(self, identity="test-runner"):
        with patch.object(lanes.models, "load_registry", return_value=[
                {"id": name} for name in self.config["models"].values()]), \
             patch.object(lanes.runtime, "runner_identity", return_value=identity):
            yield

    def gate(self, flags, lane="clone-lane", **options):
        self.write(flags, lane)
        with contextlib.redirect_stdout(io.StringIO()) as output:
            code = lanes.gate(self.layout, lane, "clone-test", **options)
        return code, output.getvalue()

    def test_cli_gate_binds_qualification_and_preserves_detected_warnings(self):
        from qc import fit

        spec = importlib.util.spec_from_file_location("qc_cli", Path(__file__).parents[1] / "qc.py")
        assert spec and spec.loader
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        directory = self.write(self.qualified("warn"))
        args = ["gate", "--lane", "clone-lane", "--run", "clone-test", "--json"]
        for status, expected in (("unverified", 4), ("current", 3), ("stale", 4)):
            if status == "current":
                receipt = dict(fit.calibration_identity(self.layout),
                               flagsSHA256=store.sha256_file(directory / "flags.json"))
                store.write_json_atomic(directory / "calibration.json", receipt)
            elif status == "stale":
                store.write_json_atomic(self.layout.root / "benchmarks/qc/eval-v1.json", {})
            with self.runners(), contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(cli.main(args, layout=self.layout), expected)
            data = json.loads(out.getvalue())
            self.assertEqual(data["detectedDefects"], "warn")
            self.assertEqual(data["exitCode"], expected)
            if expected == 4:
                self.assertEqual(data["calibrationStatus"], status)

    def test_summary_uses_effective_coverage_and_drops_private_take_data(self):
        spec = importlib.util.spec_from_file_location("qc_cli", Path(__file__).parents[1] / "qc.py")
        assert spec and spec.loader
        cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cli)
        flags = self.score(self.baseline())
        self.gate(flags)
        directory = self.layout.runs / "clone-test"
        features_doc = store.read_json(directory / "features.json")
        for row in features_doc["takes"]:
            row["phoneticEvidence"] = "private-fixture"
        for stale in (False, True):
            if stale:
                features_doc["scoringSHA256"] = "different"
            store.write_json_atomic(directory / "features.json", features_doc)
            before = {f.name: f.read_bytes() for f in directory.iterdir()}
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(cli.main(["report", "--run", "clone-test", "--summary"], layout=self.layout), 0)
            report = json.loads(out.getvalue())
            self.assertEqual(report["takes"], 2)
            self.assertEqual(report["currentScoringIdentity"], not stale)
            self.assertEqual(report["requiredDecisions"]["prosody.pitch"]["not-assessed"], 2)
            self.assertEqual(report["coverage"], "not-assessed" if stale else "incomplete")
            self.assertNotIn("private-fixture", out.getvalue())
            self.assertNotIn("clone-test", out.getvalue())
            self.assertNotIn("token", out.getvalue())
            self.assertEqual(before, {f.name: f.read_bytes() for f in directory.iterdir()})

    def test_input_inventory_separates_recorded_and_current_results(self):
        flags = self.qualified()
        folder = self.write(flags)
        manifest = store.load_takes(folder / "takes.json")
        events = []
        for i, take in enumerate(manifest["takes"]):
            take.update(audioSHA256=str(i) * 64, text="private-text")
            events.append(dict(token=take["token"], audioSHA256=take["audioSHA256"],
                               durationSeconds=120 + i))
        store.write_json_atomic(folder / "takes.json", manifest)
        store.write_json_atomic(folder / "events.json", dict(run="clone-test", takes=events,
                                                            scoringSHA256=flags["scoringSHA256"]))
        primary, secondary = (self.config["models"][k] for k in ("phones", "phonesB"))
        for name, digit, err in ((secondary, "1", "audio-too-long"), (primary, "1", "private-error")):
            store.write_result(self.layout.results_dir(name), model=name, runner_sha="test-runner",
                               audio_sha=digit * 64, variant=None, duration_seconds=121, error=err)
        before = {f.name: f.read_bytes() for f in folder.iterdir()}
        with self.runners():
            value = input_report.inspect(self.layout, "clone-test")
            self.assertTrue(value["neverGates"])
            self.assertEqual(value["roles"]["phonesB"]["currentCache"], {"lengthError": 1, "absent": 1})
            self.assertFalse(value["roles"]["phonesB"]["scheduled"])
            self.assertEqual(value["currentPhonePairs"], [
                {"duration": "overLimit", "phones": "otherError", "phonesB": "lengthError", "count": 1},
                {"duration": "withinLimit", "phones": "absent", "phonesB": "absent", "count": 1}])
            self.assertNotIn("private-", json.dumps(value))
            self.assertEqual(before, {f.name: f.read_bytes() for f in folder.iterdir()})
        with self.runners("later"):
            stale = input_report.inspect(self.layout, "clone-test")
            self.assertEqual(stale["roles"]["phonesB"]["currentCache"]["stale"], 1)
            self.assertNotIn("languageChecks", stale)
        events[1]["audioSHA256"] = "a" * 64
        store.write_json_atomic(folder / "events.json", dict(run="clone-test", takes=events,
                                                            scoringSHA256=flags["scoringSHA256"]))
        with self.runners(), self.assertRaises(ValueError):
            input_report.inspect(self.layout, "clone-test")

    def test_input_inventory_rejects_changed_keys_and_incomplete_outputs(self):
        model = {"id": "phones.demo", "variant": True}
        take = {"audioSHA256": "a" * 64, "text": "private-input"}
        key = store.take_variant(model, take)
        path = store.write_result(self.layout.results_dir(model["id"]), model=model["id"], runner_sha="current",
                                  audio_sha=take["audioSHA256"], variant=key, duration_seconds=1, outputs={"phones": []})
        def status(**updates):
            return input_report._record(self.layout, model, dict(take, **updates), "current")[0]
        self.assertEqual(status(), "missingPhoneArtifact")
        self.assertEqual(status(text="changed"), "absent")
        store.write_json_atomic(path, dict(store.read_json(path), error="private-contradiction"))
        self.assertEqual(status(), "malformed")
        with self.assertRaises(ValueError):
            status(audioSHA256="../private")
        path.unlink()
        path.symlink_to(self.layout.root / "private")
        with self.assertRaises(ValueError):
            status()

    def test_short_voicing_is_not_full_coverage_even_when_features_exist(self):
        fields = self.baseline() | {"pitch.agreeing_seconds": features.feature(.01)}
        for detector in self.config["detectors"]:
            if detector["id"] == "prosody.pitch":
                fields.update({f["name"]: features.feature(.01) for f in detector["features"]})
        item = {"qualification": "qualified", "inputStatus": "partial", "required": True,
                "missingFeatures": ["pitch.reference_agreeing_seconds"],
                "reasons": ["missing-pitch-coverage", "insufficient-agreeing-voiced-duration"]}
        result = input_report._observations({"a": {"features": fields}}, {
            "a": {"assessment": {"prosody.pitch": item}}}, {"a": {}}, self.config)
        self.assertEqual(result["insufficientVoicedDuration"], 1)
        self.assertEqual(result["featureAndCalibrationStatus"], {"partial/qualified": 1})
        self.assertEqual(result["requiredFeaturesMissing"], {"pitch.reference_agreeing_seconds": 1})

    def test_language_conflict_is_a_report_only_observation(self):
        key = "asr.language_mismatch_min"
        row = {"language": "chinese", "assessment": {"language.wrong": {"decision": "warn"}}}
        fields = {key: features.feature(.000005), "asr.script_mismatch_min": features.feature(0)}
        outputs = {"asrA": {"language": "zh"}, "asrB": {"language": "chinese"}}
        ref = {"features": {key: [0, .000004]}}
        check = input_report._disagreement(outputs, row, fields, ref)
        self.assertEqual(check["aboveLanguageRangeWithZeroScriptMismatch"], 1)
        self.assertEqual(row["assessment"]["language.wrong"]["decision"], "warn")
        outputs.pop("asrB")
        self.assertNotIn("bothMatchDespiteFlag", input_report._disagreement(outputs, row, fields, ref))

    def test_missing_clone_inputs_are_not_assessed_not_pass(self):
        flags = self.score(self.baseline())
        self.assertFalse(flags["errors"])
        self.assertEqual(flags["assessment"]["execution"], "complete")
        clone = flags["takes"][0]["assessment"]["prosody.pitch"]
        self.assertEqual(clone["decision"], "not-assessed")
        self.assertIn("pitch.register_offset_st", clone["missingFeatures"])
        code, output = self.gate(flags)
        self.assertEqual(code, 4)
        self.assertIn("NOT_ASSESSED", output)
        self.assertEqual(self.gate(flags, legacy_exit=True)[0], 0)

    def test_octave_reference_mismatch_without_qualified_cut_is_uncertain(self):
        values = self.baseline()
        values.update({item["name"]: features.feature(12 if "register" in item["name"] else 0)
                       for detector in self.config["detectors"] if detector["id"] == "prosody.pitch"
                       for item in detector["features"]})
        values.update({"pitch.agreeing_seconds": features.feature(2),
                       "pitch.reference_agreeing_seconds": features.feature(2)})
        flags = self.score(values)
        self.assertEqual(flags["takes"][0]["assessment"]["prosody.pitch"]["decision"], "uncertain")
        self.assertEqual(flags["takes"][0]["flags"], [])
        self.assertEqual(self.gate(flags)[0], 4)

    def test_short_agreement_is_coverage_failure_even_if_threshold_qualified(self):
        detector = next(d for d in self.config["detectors"] if d["id"] == "prosody.pitch")
        values = {item["name"]: features.feature(0) for item in detector["features"]}
        values.update({"pitch.agreeing_seconds": features.feature(.1),
                       "pitch.reference_agreeing_seconds": features.feature(.1)})
        result = assessment.dimension(detector, values, {}, qualified=True, relevant=True, control=False)
        self.assertEqual(result["decision"], "not-assessed")
        self.assertIn("insufficient-agreeing-voiced-duration", result["reasons"])

    def test_partial_nonfinite_features_do_not_count_as_coverage(self):
        detector = next(d for d in self.config["detectors"] if d["id"] == "identity.drift")
        values = {"speaker.whole_distance": {"value": float("nan")},
                  "speaker.window_range": {"value": 0}}
        result = assessment.dimension(detector, values, {}, qualified=True, relevant=True, control=False)
        self.assertEqual(result["inputStatus"], "partial")
        self.assertEqual(result["decision"], "not-assessed")

    def test_runner_failure_is_execution_error_even_with_report_only_features(self):
        flags = self.score(self.baseline())
        flags["models"] = {"pitchA": {"failed": 1, "exitCode": 0}}
        flags["assessment"] = assessment.summarize(flags["takes"], flags["errors"], flags["models"])
        code, text = self.gate(flags)
        self.assertEqual(code, 2)
        self.assertIn(": ERROR;", text)
        self.assertEqual(self.gate(flags, legacy_exit=True)[0], 0)

    def test_stale_scoring_and_legacy_reports_cannot_be_accepted(self):
        flags = self.score(self.baseline())
        flags["scoringSHA256"] = "stale"
        code, text = self.gate(flags, json_output=True)
        self.assertEqual(code, 4)
        self.assertIn("stale-scoring-identity", text)
        flags.pop("assessment")
        flags["schema"] = "vocello.qc.flags/1"
        self.assertEqual(self.gate(flags)[0], 4)
        self.assertEqual(self.gate(flags, legacy_exit=True)[0], 0)

    def test_explicit_complete_assessed_decisions_keep_pass_warn_fail_exits(self):
        with self.runners():
            for decision, expected in (("pass", 0), ("warn", 3), ("fail", 1)):
                flags = self.qualified(decision)
                self.assertEqual(self.gate(flags)[0], expected)
                status, output = self.gate(flags, json_output=True)
                self.assertEqual((status, json.loads(output)["assessment"]["decision"]), (expected, decision))

    def test_advisory_loudness_is_visible_but_never_needed_in_any_lane(self):
        with self.runners():
            for lane in self.config["lanes"]:
                with self.subTest(lane=lane):
                    flags = self.qualified(lane=lane)
                    for take in flags["takes"]:
                        self.assertFalse(take["assessment"]["level.loudness"]["required"])
                        self.assertIsNotNone(take["scores"]["level.loudness"])
                        self.assertIn(("level.loudness", "report-only"),
                                      [(flag["detector"], flag["level"]) for flag in take["flags"]])
                    self.assertEqual(self.gate(flags, lane)[0], lanes.EXIT_PASS)
                    self.assertEqual(self.gate(self.qualified(lane=lane, missing=True), lane)[0],
                                     lanes.EXIT_NOT_ASSESSED)

    def test_qualified_failure_precedes_incomplete_coverage_and_warning_waits(self):
        with self.runners():
            for level, expected in (("fail", 1), ("warn", 4)):
                flags = self.qualified(level, missing=True)
                code, output = self.gate(flags, json_output=True)
                self.assertEqual(code, expected)
                summary = json.loads(output)["assessment"]
                self.assertEqual(summary["decision"], "fail" if level == "fail" else "not-assessed")
                self.assertEqual(summary["coverage"], "incomplete")
                self.assertEqual(summary, lanes.report(self.layout, "clone-test")["assessment"])

    def test_contradictory_assessments_fail_as_evidence_errors(self):
        with self.runners():
            for level, decision in (("fail", "pass"), ("pass", "warn"), ("pass", "fail"),
                                    ("warn", "fail"), ("fail", "warn"), ("pass", "unknown")):
                with self.subTest(flag=level, decision=decision):
                    flags = self.qualified(level)
                    flags["takes"][0]["assessment"]["signal.artifacts"]["decision"] = decision
                    flags["assessment"] = assessment.summarize(flags["takes"], [])
                    code, output = self.gate(flags, json_output=True)
                    self.assertEqual(code, lanes.EXIT_ERROR)
                    self.assertEqual(json.loads(output)["assessment"]["execution"], "error")
                    with self.assertRaises(ValueError):
                        lanes.report(self.layout, "clone-test")
            flags = self.qualified()
            flags["assessment"]["decision"] = "fail"
            self.assertEqual(self.gate(flags, json_output=True)[0], 2)
            self.assertEqual(self.gate(flags, legacy_exit=True)[0], 0)
            flags = self.qualified()
            flags["takes"][0]["flags"][0]["level"] = "loud"
            self.assertEqual(self.gate(flags, json_output=True)[0], 2)

    def test_run_loader_requires_the_same_takes_and_current_coverage(self):
        with self.runners():
            for filename in ("features.json", "flags.json", "takes.json"):
                for mutation in ("missing", "truncate", "duplicate", "unrelated", "swap-control"):
                    with self.subTest(file=filename, mutation=mutation):
                        folder = self.write(self.qualified())
                        path = folder / filename
                        document = store.read_json(path)
                        rows = document["takes"]
                        if mutation == "missing":
                            path.unlink()
                        else:
                            if mutation == "truncate":
                                rows.pop()
                            elif mutation == "duplicate":
                                rows.append(rows[0])
                            elif mutation == "swap-control":
                                rows[0]["control"] = True
                            else:
                                rows[0]["token"] = "other"
                            store.write_json_atomic(path, document)
                        self.assertEqual(lanes.gate(self.layout, "clone-lane", folder.name, json_output=True), 2)
                        with self.assertRaises((ValueError, OSError)):
                            lanes.report(self.layout, folder.name)
            for filename, key in (("features.json", "run"), ("features.json", "lane"),
                                  ("flags.json", "run"), ("features.json", "detectorsSHA256"),
                                  ("features.json", "models")):
                with self.subTest(file=filename, key=key):
                    folder = self.write(self.qualified())
                    doc = store.read_json(folder / filename)
                    doc[key] = "wrong"
                    store.write_json_atomic(folder / filename, doc)
                    self.assertEqual(lanes.gate(self.layout, "clone-lane", folder.name, json_output=True), 2)
                    with self.assertRaises(ValueError):
                        lanes.report(self.layout, folder.name)
            for key in ("delete", "unrequire", "empty"):
                flags = self.qualified()
                entry = flags["takes"][1]["assessment"]
                if key == "delete":
                    del entry["signal.artifacts"]
                elif key == "unrequire":
                    entry["signal.artifacts"]["required"] = False
                else:
                    entry.clear()
                flags["assessment"] = assessment.summarize(flags["takes"], [])
                self.assertEqual(self.gate(flags, json_output=True)[0], 2)
            folder = self.write(self.qualified())
            doc = store.read_json(folder / "features.json")
            doc["scoringSHA256"] = "different"
            store.write_json_atomic(folder / "features.json", doc)
            self.assertEqual(lanes.gate(self.layout, "clone-lane", folder.name, json_output=True), 4)
            self.assertEqual(lanes.report(self.layout, folder.name)["assessment"]["decision"], "not-assessed")

    def test_empty_but_consistent_screen_has_no_assessed_result(self):
        self.rows = []
        flags = lanes.score_run(self.layout, self.config, [], {}, lane="clone-lane")
        self.assertEqual(self.gate(flags)[0], 4)
        self.assertEqual(lanes.report(self.layout, "clone-test")["assessment"]["requiredDimensions"], 0)

    def test_control_take_does_not_create_required_quality_dimensions(self):
        flags = lanes.score_run(self.layout, self.config,
                    [{"token": "one", "language": "french", "features": self.baseline()}], {},
                    lane="clone-lane", controls={"one"})
        self.assertEqual(flags["assessment"]["requiredDimensions"], 0)
        self.assertEqual(self.gate(flags)[0], 4)  # a control-only run cannot accept a clone

    def test_previously_qualified_decision_abstains_after_runner_change(self):
        flags = self.qualified()
        with self.runners():
            self.assertEqual(self.gate(flags)[0], 0)
        with self.runners(identity="new"):
            code, text = self.gate(flags, json_output=True)
            self.assertEqual(code, 4)
            self.assertIn("stale-or-missing-runner-identity", text)
            self.assertEqual(self.gate(self.qualified("fail"))[0], 4)
            report = lanes.report(self.layout, "clone-test")
            self.assertEqual(report["takes"][0]["assessment"]["identity.drift"]["qualification"], "stale")
            self.assertEqual(report["takes"][0]["recordedAssessment"]["identity.drift"]["decision"], "pass")

class EvidenceTests(unittest.TestCase):
    def track(self, value, n=100):
        return {"outputs": {"hopSeconds": .01, "f0Hz": [value] * n}}

    def test_signed_shift_reference_duration_and_range_are_descriptive(self):
        reference = {"r": {"pitchA": self.track(100), "pitchB": self.track(100)}}
        context = features.build_context(reference, {})
        values = features.pitch_features({"referenceSHA256": "r"},
                       {"pitchA": self.track(200), "pitchB": self.track(200)}, context, {})
        self.assertEqual(values["pitch.register_offset_signed_st"]["value"], 12)
        self.assertEqual(values["pitch.agreeing_seconds"]["value"], 1)
        self.assertEqual(values["pitch.reference_agreeing_seconds"]["value"], 1)
        self.assertEqual(values["pitch.range_p10_p90_st"]["value"], 0)
        values = features.pitch_features({"referenceSHA256": "r"},
                       {"pitchA": self.track(50), "pitchB": self.track(50)}, context, {})
        self.assertEqual(values["pitch.register_offset_signed_st"]["value"], -12)

    def test_silent_or_disagreeing_trackers_do_not_hide_missing_coverage(self):
        for a, b in ((None, None), (100, 200)):
            values = features.pitch_features({}, {"pitchA": self.track(a), "pitchB": self.track(b)}, {}, {})
            self.assertEqual(values["pitch.agreeing_seconds"]["value"], 0)
            self.assertIsNone(values["pitch.register_offset_signed_st"]["value"])

    def test_french_rhotic_and_inserted_vowel_survive_narrow_evidence(self):
        heard = {"phones": [{"phone": p, "start": i * .05, "end": (i+1) * .05}
                              for i, p in enumerate(("ɹ", "ãː", "ə", "p"))]}
        evidence = forensics.french(["ʁ", "ãː", "p"], {"phones": heard, "phonesB": heard})
        self.assertEqual(evidence["inputStatus"], "complete")
        self.assertEqual(evidence["nativeAccentDecision"], "not-assessed")
        events = evidence["agreedEvents"]
        self.assertTrue(any(e["expected"] == "ʁ" and e["recognized"] == "ɹ" for e in events))
        self.assertTrue(any(e["operation"] == "ins" and e["recognized"] == "ə" for e in events))
        self.assertEqual(evidence["expectedTokens"][1], "ãː")
        self.assertEqual(forensics.french(["ʁ"], {"phones": heard})["inputStatus"], "partial")
        self.assertEqual(forensics.french(None, {})["inputStatus"], "unavailable")

    def test_no_temporal_consensus_for_distinct_local_events(self):
        evidence = forensics.french(["ʁ"], {
            "phones": {"phones": [{"phone": "ɹ", "start": 0, "end": .05}]},
            "phonesB": {"phones": [{"phone": "ɹ", "start": 1, "end": 1.05}]}})
        self.assertEqual(evidence["agreedEvents"], [])

    def test_local_vowel_acoustics_retain_quiet_unvoiced_evidence(self):
        profile = {"time": np.array([0, .01, .02]), "level": np.array([-30, -44, -44]),
                   "periodicity": np.array([.9, .1, .1]), "centroid": np.array([800, 5000, 5000])}
        value = forensics.local_acoustics({"phones": {"phones": [
            {"phone": "y", "start": .01, "end": .03}, {"phone": "t", "start": 0, "end": .01}]}}, profile, -30)
        windows = value["roles"]["phones"]["windows"]
        self.assertEqual(len(windows), 1)
        self.assertEqual(windows[0]["levelRelativeSpeechDb"], -14)
        self.assertEqual(windows[0]["medianPeriodicity"], .1)
        self.assertEqual(value["decision"], "not-assessed")

    def test_malformed_pitch_results_abstain_without_aborting_analysis(self):
        malformed = {"outputs": {"hopSeconds": 0, "f0Hz": [100]}}
        value = features.pitch_features({}, {"pitchA": malformed, "pitchB": malformed}, {}, {})
        self.assertTrue(all(v["value"] is None for v in value.values()))
        self.assertEqual(features.build_context({"x": {"pitchA": malformed, "pitchB": malformed}}, {}),
                         {"referencePitch": {}, "referencePitchSummary": {}})
        self.assertFalse(fidelity.pitch_section((malformed["outputs"], malformed["outputs"]), None)["available"])

    def test_invalid_speaker_vector_is_unavailable(self):
        self.assertIsNone(features._cosine_distance([float("nan")], [1]))
        self.assertIsNone(features._cosine_distance([0], [1]))


if __name__ == "__main__":
    unittest.main()
