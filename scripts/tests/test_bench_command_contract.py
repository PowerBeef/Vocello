#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock


REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"
sys.path.insert(0, str(SCRIPTS))

import bench_delivery_prosody as prosody


class BenchCommandSourceContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.source = (REPO / "Sources" / "VocelloCLI" / "BenchCommand.swift").read_text(
            encoding="utf-8"
        )
        cls.deliveries_source = (
            REPO / "Sources" / "VocelloCLI" / "DeliveriesCommand.swift"
        ).read_text(encoding="utf-8")

    def test_matrix_axes_use_strict_allowlist_validation(self) -> None:
        for option in ("modes", "variants", "lengths"):
            self.assertIn(f'args.string("{option}"),\n            option: "{option}"', self.source)
            self.assertIn(f'wasBareFlag: args.flag("{option}")', self.source)
        validator_start = self.source.index("private static func parseMatrixAxis(")
        validator = self.source[validator_start : self.source.index("static func printHelp()", validator_start)]
        self.assertIn("omittingEmptySubsequences: false", validator)
        self.assertIn("a comma-list value is required", validator)
        self.assertIn("!allowedSet.contains($0)", validator)
        self.assertIn("duplicate values are not allowed", validator)
        self.assertNotIn("skip unknown mode", self.source)

    def test_analysis_preflight_precedes_diagnostic_cleanup_and_runtime(self) -> None:
        selection = self.source.index("try CLIBenchmarkRun.analysisPython(")
        self.assertLess(selection, self.source.index("try clearDiagnosticsIfSafe("))
        self.assertLess(selection, self.source.index("let runtime = try await CLIRuntime.bootstrap("))
        self.assertEqual(self.source.count("python: python,"), 5)
        self.assertNotIn('"python3", script.path', self.source)
        self.assertNotIn('"python3", publisher.path', self.source)
        self.assertNotIn('"python3", historyScript.path', self.source)

    def test_current_run_prosody_precedes_summary_and_receives_manifest(self) -> None:
        manifest = self.source.index("try writeResultsManifest(")
        prosody_call = self.source.index("try runDeliveryProsodyAnalysis(", manifest)
        summary_call = self.source.index("try runSummarizer(", manifest)
        self.assertLess(prosody_call, summary_call)
        self.assertIn('"--results-manifest", resultsManifest.path', self.source)

    def test_headless_cli_summary_is_explicitly_engine_only(self) -> None:
        summarizer = self.source[self.source.index("private static func runSummarizer"):]
        self.assertIn('"--run-id", runID,', summarizer)
        self.assertIn('"--evidence-manifest", evidenceManifest.path,', summarizer)
        self.assertIn('"--engine-only",', summarizer)

    def test_history_is_frozen_summarized_then_recorded(self) -> None:
        evidence = self.source.index("try prepareEngineHistoryEvidence(")
        summary = self.source.index("try runSummarizer(", evidence)
        record = self.source.index("try recordEngineHistory(", summary)
        self.assertLess(evidence, summary)
        self.assertLess(summary, record)
        preparation = self.source[self.source.index("private static func prepareEngineHistoryEvidence"):]
        self.assertIn('"--defer-record",', preparation)

    def test_missing_checkout_tools_retain_local_results(self) -> None:
        self.assertIn("if summarizerScript == nil, !noSummary, !telemetryOff", self.source)
        self.assertIn("if summarizerScript != nil {", self.source)
        self.assertIn("benchmark history not published; local manifest", self.source)

    def test_label_is_validated_before_runtime_or_generation_work(self) -> None:
        run_start = self.source.index("static func run(_ args: Args) async throws")
        label = self.source.index('let label = try validatedBenchmarkLabel(args.string("label"))', run_start)
        data_directory = self.source.index("let resolvedDataDir", label)
        generation = self.source.index("let runtime = try await CLIRuntime.bootstrap", data_directory)
        self.assertLess(label, data_directory)
        self.assertLess(label, generation)
        self.assertIn(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$", self.source)

    def test_memory_qualification_is_a_fixed_verbose_retention_protocol(self) -> None:
        self.assertIn('args.string("memory-qualification")', self.source)
        self.assertIn('rawPolicy == "retained-memory-v1"', self.source)
        self.assertIn('modes == ["custom", "design", "clone"]', self.source)
        self.assertIn('variants == ["speed"]', self.source)
        self.assertIn('lengths == ["medium"]', self.source)
        self.assertIn("warm == 3", self.source)
        self.assertIn("telemetryVerbose", self.source)
        self.assertIn("expectedTakeCount: 11", self.source)
        self.assertIn("let memoryQualification: BenchMemoryQualification?", self.source)
        self.assertIn('publisherSubcommand: memoryQualification == nil', self.source)
        self.assertIn('"memory-qualification"', self.source)
        self.assertIn('memoryQualification != nil && mode == .clone && n == 0', self.source)
        self.assertIn('let retainedWarmState', self.source)
        self.assertIn('intendedWarmState: retainedWarmState', self.source)

    def test_history_producing_benchmarks_default_to_verbose_memory_evidence(self) -> None:
        self.assertIn('args.string("telemetry") ?? "verbose"', self.source)
        self.assertIn("telemetryOff || telemetryVerbose || noSummary", self.source)
        self.assertIn("schema-v2 memory evidence", self.source)

    def test_ordinary_clone_warm_measurements_await_load_without_hidden_take(self) -> None:
        unload = self.source.index("try await runtime.engine.unloadModel()")
        preparation = self.source.index("if mode == .clone, memoryQualification == nil {", unload)
        loop = self.source.index("for len in lengths {", preparation)
        block = self.source[preparation:loop]
        self.assertIn("try await runtime.engine.loadModel(id: modelID)", block)
        self.assertNotIn("try?", block)
        self.assertNotIn("await take(", block)
        self.assertNotIn(".generate(", block)
        self.assertNotIn("Task {", block)
        self.assertNotIn("try? await runtime.engine.unloadModel()", self.source)

    def test_zero_warm_is_an_explicit_cold_only_diagnostic_contract(self) -> None:
        self.assertIn("parsedWarm >= 0", self.source)
        self.assertIn("--warm must be a non-negative whole number", self.source)
        self.assertIn('warm == 0, modes.contains("clone")', self.source)
        self.assertIn('warm == 0, !deliveryItems.isEmpty', self.source)
        self.assertIn("Zero is", self.source)
        self.assertNotIn("let warm = max(1", self.source)

    def test_delivery_runs_archive_their_evidence(self) -> None:
        # 2026-08-04 audit: fixed per-cell filenames overwrote 17/18ths of the
        # DP-10 sweep's audio. Delivery runs must retain WAVs + manifests in a
        # per-run archive, fail-closed for the required files.
        self.assertIn("private static func archiveDeliveryEvidence(", self.source)
        self.assertIn("try archiveDeliveryEvidence(", self.source)
        self.assertIn("outputs/bench-archive", self.source)
        self.assertIn("evidence archive: missing required file", self.source)
        archive = self.source.index("try archiveDeliveryEvidence(")
        analyze = self.source.index("try runDeliveryProsodyAnalysis(")
        self.assertLess(archive, analyze)
        self.assertLess(analyze, self.source.index('try archiveAnalysis("bench-prosody.json"'))
        self.assertIn("createDirectory(at: archive, withIntermediateDirectories: false)", self.source)
        self.assertNotIn("removeItem(at: destination)", self.source)
        self.assertIn("expectedDigest: failure.rejectedOutputSHA256", self.source)
        self.assertIn("captureRejectedAudio: continueDeliveryFailures && !telemetryOff && mode != .clone", self.source)

    def test_delivery_cells_echo_their_instruction_and_default_to_strong(self) -> None:
        # Prompt-echo provenance (audit hardening item 2) plus the DP-8
        # ship-strong contract for bare preset names and the default set.
        self.assertIn("let deliveryInstruction: String?", self.source)
        self.assertIn("deliveryInstruction: item.instruction", self.source)
        self.assertIn("resolved an empty instruction", self.source)
        self.assertIn("use normal | strong", self.source)
        self.assertNotIn("subtle | normal | strong", self.source)
        self.assertIn(
            '["happy.strong", "calm.strong", "whisper.strong"]', self.source
        )

    def test_custom_speaker_is_validated_and_recorded_before_generation(self) -> None:
        self.assertIn('args.string("speaker")', self.source)
        self.assertIn("knownCustomSpeakerIDs.contains(customSpeakerID)", self.source)
        self.assertIn("customSpeakerID: modes.contains(\"custom\")", self.source)
        self.assertIn('"customSpeaker": sha256(Data(customSpeakerID.utf8))', self.source)
        self.assertNotIn(
            "payload(for: mode, customSpeaker: runtime.defaultSpeakerID", self.source
        )

    def test_delivery_diagnostic_retains_typed_failures_and_continues(self) -> None:
        self.assertIn('args.flag("continue-delivery-failures")', self.source)
        self.assertIn("--continue-delivery-failures requires --no-summary", self.source)
        self.assertIn("let deliveryFailures: [BenchDeliveryFailure]", self.source)
        self.assertIn("let referenceFailures: [BenchReferenceFailure]", self.source)
        self.assertIn("deliveryFailures.append(captured)", self.source)
        self.assertIn("referenceFailures.append(referenceFailure(", self.source)
        self.assertNotIn("failed-qc-latest.wav", self.source)
        self.assertIn("CLIFailure.rowCode(for: error) == .qcRejected", self.source)
        self.assertIn("CLIBenchmarkRejection.retain(", self.source)
        self.assertLess(self.source.index("Delivery evidence already exists"), self.source.index("try clearDiagnosticsIfSafe("))
        self.assertIn("deliveryInstructionDigest", self.source)
        self.assertIn('reasonCode = "fast_qc_dropout"', self.source)
        self.assertIn("These runs cannot publish to history.", self.source)
        self.assertEqual(self.source.count("guard continueDeliveryFailures, error is BenchTakeExecutionFailure"), 3)
        self.assertLess(self.source.index("try CLIBenchmarkRun.checkForStop(error)"),
                        self.source.index("throw BenchTakeExecutionFailure("))
        self.assertLess(self.source.index("try CLIBenchmarkRun(dataDirectory:"),
                        self.source.index("try clearDiagnosticsIfSafe("))
        self.assertIn('resultsManifest: deliveryArchive.appendingPathComponent("bench-results.json")', self.source)
        self.assertIn('let wavURL = archive.appendingPathComponent(entry.deliveryWav)', self.source)

    def test_shipped_delivery_roster_comes_from_product_tier_policy(self) -> None:
        self.assertIn('args.flag("shipped-only")', self.deliveries_source)
        self.assertIn("for preset in EmotionPreset.all", self.deliveries_source)
        self.assertIn("let intensity = preset.shippedIntensity", self.deliveries_source)
        self.assertIn("One row per product-visible preset, including instructed", self.deliveries_source)


class BenchDeliveryProsodyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.data_dir = Path(self.temporary.name) / "data"
        self.diagnostics = self.data_dir / "diagnostics"
        self.bench_dir = self.data_dir / "outputs" / "bench"
        self.bench_dir.mkdir(parents=True)
        self.manifest = self.diagnostics / "benchmark-runs" / "run-current" / "bench-results.json"
        self.manifest.parent.mkdir(parents=True)

    @staticmethod
    def take(
        index: int,
        generation_id: str,
        name: str,
        *,
        delivery: str | None,
        mode: str = "custom",
        model: str = "pro_custom_speed",
        instruction: str | None = None,
    ) -> dict[str, object]:
        row: dict[str, object] = {
            "takeIndex": index,
            "generationID": generation_id,
            "outputFileName": name,
            "mode": mode,
            "modelID": model,
            "length": "medium",
            "warmState": "warm",
            "repetition": 0,
            "delivery": delivery,
        }
        if delivery is not None:
            row["deliveryInstruction"] = (
                instruction if instruction is not None else f"Speak {delivery}."
            )
        return row

    def write_manifest(
        self,
        takes: list[dict[str, object]],
        *,
        custom_speaker_id: str | None = "aiden",
    ) -> None:
        self.manifest.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "runID": "run-current",
                    "label": "unit",
                    "customSpeakerID": custom_speaker_id,
                    "seed": 9320,
                    "takes": takes,
                }
            ),
            encoding="utf-8",
        )
        for take in takes:
            (self.bench_dir / str(take["outputFileName"])).touch()

    def test_engine_counts_and_durations_require_unambiguous_numbers(self) -> None:
        self.assertEqual(prosody.note_count("0"), 0)
        self.assertEqual(prosody.note_count(47), 47)
        self.assertIs(prosody.rejection_duration_matches({"durationSeconds": 1},
                      {"rejectedAudioDurationSeconds": "1.000000"}), True)
        for invalid in (True, False, -1, "1.5", "", None, 3.1, [], {}):
            with self.subTest(invalid=invalid):
                self.assertIsNone(prosody.note_count(invalid))
                self.assertFalse(prosody.rejection_duration_matches(
                    {"durationSeconds": invalid}, {"rejectedAudioDurationSeconds": "1.000000"}))
                self.assertFalse(prosody.rejection_duration_matches(
                    {"durationSeconds": 1}, {"rejectedAudioDurationSeconds": invalid}))

    def test_unparsable_engine_rows_are_reported_not_swallowed(self) -> None:
        """Audit #104: a truncated telemetry line is counted on stderr."""
        takes = [self.take(1, "neutral-gen", "custom_pro_custom_speed_medium_warm_0.wav", delivery=None)]
        self.write_engine_rows(takes)
        rows_path = self.diagnostics / "engine" / "generations.jsonl"
        rows_path.write_text(rows_path.read_text(encoding="utf-8") + '{"generationID": "trunc\n[]\n',
                             encoding="utf-8")
        with mock.patch("sys.stderr", new_callable=io.StringIO) as stderr:
            provenance = prosody.load_engine_provenance(self.diagnostics, "run-current")
        self.assertEqual(set(provenance), {"neutral-gen"})
        self.assertTrue(stderr.getvalue().strip())

    def test_analysis_preserves_custom_speaker_identity(self) -> None:
        takes = [
            self.take(1, "neutral-gen", "custom_pro_custom_speed_medium_warm_0.wav", delivery=None),
            self.take(
                2,
                "delivery-gen",
                "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav",
                delivery="happy.strong",
            ),
        ]
        self.write_manifest(takes, custom_speaker_id="vivian")
        self.write_engine_rows(takes)
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            rows = prosody.analyze_run(self.diagnostics, self.manifest)
        self.assertEqual(rows[0]["speakerID"], "vivian")

    def test_historical_manifest_without_speaker_remains_readable(self) -> None:
        takes = [
            self.take(1, "neutral-gen", "custom_pro_custom_speed_medium_warm_0.wav", delivery=None),
            self.take(
                2,
                "delivery-gen",
                "custom_pro_custom_speed_medium_warm_d-calm.strong_0.wav",
                delivery="calm.strong",
            ),
        ]
        self.write_manifest(takes, custom_speaker_id=None)
        manifest = json.loads(self.manifest.read_text(encoding="utf-8"))
        manifest.pop("customSpeakerID")
        self.manifest.write_text(json.dumps(manifest), encoding="utf-8")
        self.write_engine_rows(takes)
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            rows = prosody.analyze_run(self.diagnostics, self.manifest)
        self.assertIsNone(rows[0]["speakerID"])

    def write_engine_rows(
        self,
        takes: list[dict[str, object]],
        prompt_chars: dict[str, int] | None = None,
        instruct_receipts: dict[str, dict[str, object] | None] | None = None,
    ) -> None:
        """Engine telemetry rows carrying the provenance the sidecar joins on.

        By default a delivery take gets an instruction receipt whose digest
        matches its manifest echo (a correctly plumbed instruction); pass
        ``instruct_receipts={generation_id: None}`` to drop the receipt or a
        dict to override its fields."""
        import hashlib as _hashlib
        engine_dir = self.diagnostics / "engine"
        engine_dir.mkdir(parents=True, exist_ok=True)
        lines = []
        for take in takes:
            generation_id = str(take["generationID"])
            default_chars = 300 if take.get("delivery") else 200
            notes: dict[str, object] = {
                "benchRunID": "run-current",
                "promptChars": (prompt_chars or {}).get(
                    generation_id, default_chars
                ),
                "promptDigest": f"digest-{generation_id}",
                "samplingObservedSeed": "9320",
            }
            if take.get("delivery"):
                echo = str(take.get("deliveryInstruction") or "")
                receipt: dict[str, object] | None = {
                    "instructChars": len(echo),
                    "instructDigest": _hashlib.sha256(echo.encode("utf-8")).hexdigest(),
                }
                if instruct_receipts is not None and generation_id in instruct_receipts:
                    receipt = instruct_receipts[generation_id]
                if receipt is not None:
                    notes.update(receipt)
            lines.append(json.dumps({"generationID": generation_id, "notes": notes}))
        (engine_dir / "generations.jsonl").write_text(
            "\n".join(lines) + "\n", encoding="utf-8"
        )

    @staticmethod
    def metrics(path: str) -> dict[str, float]:
        instructed = "_d-" in Path(path).name
        return {
            "durationSec": 2.5,
            "f0_std_hz": 30.0 if instructed else 20.0,
            "rate_cv": 0.4 if instructed else 0.3,
            "pause_ratio": 0.1 if instructed else 0.2,
            "energy_roughness": 0.25 if instructed else 0.2,
            # Full analyzer fields consumed by the per-take prosody gate.
            "f0_turning_points_per_sec": 2.0,
            "rate_syllable_rate_hz": 4.0,
            "pauses_pause_speech_ratio": 0.1 if instructed else 0.2,
            "energy_envelope_roughness": 0.25 if instructed else 0.2,
            "rate_local_rate_cv": 0.4 if instructed else 0.3,
            "pauses_max_pause_seconds": 0.4,
        }

    def test_archive_uses_its_own_bytes_even_after_a_later_run_reuses_both_names(self) -> None:
        names = ["custom_pro_custom_speed_medium_warm_0.wav",
                 "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"]
        takes = [self.take(1, "neutral", names[0], delivery=None),
                 self.take(2, "delivery", names[1], delivery="happy.strong")]
        self.write_manifest(takes)
        self.write_engine_rows(takes)
        archive = self.data_dir / "outputs" / "bench-archive" / "run-current"
        archive.mkdir(parents=True)
        saved = archive / self.manifest.name
        saved.write_bytes(self.manifest.read_bytes())
        log = self.diagnostics / "engine/generations.jsonl"
        rows = [json.loads(line) for line in log.read_text().splitlines()]
        for row, name in zip(rows, names):
            content = f"archived {name}".encode()
            row["notes"]["samplingWAVDigest"] = hashlib.sha256(content).hexdigest()
            (archive / name).write_bytes(content)
            (self.bench_dir / name).write_bytes(b"newer seed")
        log.write_text("".join(json.dumps(row) + "\n" for row in rows))
        for manifest in (saved, self.manifest):
            with mock.patch.object(prosody, "analyze", side_effect=self.metrics) as analyze:
                self.assertEqual(len(prosody.analyze_run(self.diagnostics, manifest)), 1)
                self.assertEqual({Path(call.args[0]).parent.resolve() for call in analyze.call_args_list},
                                 {archive.resolve()})
        self.bench_dir.rename(self.bench_dir.with_name("old"))
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            self.assertEqual(len(prosody.analyze_run(self.diagnostics, saved)), 1)
        (archive / names[1]).write_bytes(b"mismatched")
        with self.assertRaisesRegex(ValueError, "WAV does not match the engine digest"):
            prosody.analyze_run(self.diagnostics, saved)
        (archive / names[1]).unlink()
        with self.assertRaisesRegex(ValueError, "output is missing"):
            prosody.analyze_run(self.diagnostics, saved)
        saved.write_text(saved.read_text().replace("run-current", "different"))
        with self.assertRaisesRegex(ValueError, "archive folder"):
            prosody.analyze_run(self.diagnostics, saved)
        with self.assertRaisesRegex(ValueError, "live manifest"):
            prosody.analyze_run(self.diagnostics, self.manifest)

    def test_missing_prompt_is_allowed_only_outside_the_final_selected_pair(self) -> None:
        takes = [self.take(1, "neutral", "custom_pro_custom_speed_medium_warm_0.wav", delivery=None),
                 self.take(2, "delivery", "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav",
                           delivery="happy.strong")]
        self.write_manifest(takes)
        payload = json.loads(self.manifest.read_text())
        payload["deliveryFailures"] = [{
            "takeIndex": 3, "generationID": "unrelated", "delivery": "sad.strong",
            "reasonCode": "generation_failed", "deliveryInstructionDigest": "c" * 64,
            "errorDigest": "a" * 64, "rejectedOutputStatus": "not-qc-rejection",
        }]
        payload["referenceFailures"] = [{
            "takeIndex": 4, "generationID": "missing", "mode": "custom", "modelID": "pro_custom_speed",
            "length": "medium", "warmState": "cold", "repetition": 0, "reasonCode": "fast_qc_failure",
            "qualityFlags": [], "errorDigest": "b" * 64, "rejectedOutputStatus": "unavailable",
        }]
        self.manifest.write_text(json.dumps(payload))
        self.write_engine_rows(takes)
        log = self.diagnostics / "engine/generations.jsonl"
        neutral, delivery = [json.loads(line) for line in log.read_text().splitlines()]
        delivery["requestReceipt"] = {"retryAttempt": 1}
        prior = {"generationID": "delivery", "finishReason": "failed", "notes": {"benchRunID": "run-current"}}
        unrelated = {**prior, "generationID": "unrelated"}
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            for rows in ([neutral, prior, delivery, unrelated], [neutral, delivery, prior, unrelated]):
                log.write_text("".join(json.dumps(row) + "\n" for row in rows))
                self.assertEqual(len(prosody.analyze_run(self.diagnostics, self.manifest)), 1)
            log.write_text("".join(json.dumps(row) + "\n" for row in [neutral, prior, unrelated]))
            with self.assertRaisesRegex(ValueError, "promptChars"):
                prosody.analyze_run(self.diagnostics, self.manifest)
            log.write_text("".join(json.dumps(row) + "\n" for row in [neutral, delivery, delivery]))
            with self.assertRaisesRegex(ValueError, "no engine telemetry row"):
                prosody.analyze_run(self.diagnostics, self.manifest)

    def test_a_broken_selected_retry_cannot_promote_an_earlier_attempt(self) -> None:
        takes = [self.take(1, "neutral", "custom_pro_custom_speed_medium_warm_0.wav", delivery=None),
                 self.take(2, "delivery", "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav",
                           delivery="happy.strong")]
        self.write_manifest(takes)
        self.write_engine_rows(takes)
        log = self.diagnostics / "engine/generations.jsonl"
        good = log.read_text()
        later = {**json.loads(good.splitlines()[1]), "requestReceipt": {"retryAttempt": 1, "generationID": "delivery"}}
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            for bad in ('{"generationID":"delivery",', json.dumps({**later, "layer": "app"}),
                        json.dumps({**later, "notes": {}}), json.dumps({**later, "notes": "broken"}),
                        *(json.dumps({**later, "generationID": key}) for key in (None, "", "other"))):
                for text in (bad + "\n" + good, good + bad + "\n"):
                    with self.subTest(row=bad, first=text.startswith(bad)):
                        log.write_text(text)
                        with self.assertRaisesRegex(ValueError, "selected benchmark generation"):
                            prosody.analyze_run(self.diagnostics, self.manifest)
            log.write_text('{"generationID":"unrelated",\n' + good)
            with mock.patch("sys.stderr", new_callable=io.StringIO) as stderr:
                self.assertEqual(len(prosody.analyze_run(self.diagnostics, self.manifest)), 1)
                self.assertIn("1 engine telemetry row", stderr.getvalue())

    def test_analysis_ignores_stale_shared_outputs(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="happy.strong"),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(takes)
        # These valid-looking older files must never be discovered without a
        # corresponding current-run manifest entry.
        (self.bench_dir / "design_pro_design_speed_medium_warm_0.wav").touch()
        (self.bench_dir / "design_pro_design_speed_medium_warm_d-calm.normal_0.wav").touch()

        with mock.patch.object(prosody, "analyze", side_effect=self.metrics) as analyzer:
            results = prosody.analyze_run(self.diagnostics, self.manifest)

        self.assertEqual(len(results), 1)
        self.assertEqual(results[0]["runID"], "run-current")
        self.assertEqual(results[0]["generationID"], "delivery-current")
        self.assertEqual(results[0]["neutralGenerationID"], "neutral-current")
        self.assertEqual(results[0]["deliveryWav"], delivery)
        self.assertEqual(results[0]["neutralWav"], neutral)
        # Prompt provenance rides every row (audit hardening item 2).
        self.assertEqual(results[0]["seed"], 9320)
        self.assertEqual(results[0]["runLabel"], "unit")
        self.assertEqual(results[0]["instructEcho"], "Speak happy.strong.")
        self.assertEqual(results[0]["promptChars"], 300)
        self.assertEqual(results[0]["neutralPromptChars"], 200)
        self.assertEqual(results[0]["promptDigest"], "digest-delivery-current")
        analyzed_names = {Path(call.args[0]).name for call in analyzer.call_args_list}
        self.assertEqual(analyzed_names, {neutral, delivery})
        # Per-take prosody gate verdict rides the sidecar row, computed from
        # the same single analysis pass (no extra analyze calls).
        gate = results[0]["qualityGate"]
        self.assertIs(gate["passed"], True)
        self.assertEqual(gate["flags"], [])
        self.assertIn("f0_std_hz", gate["metrics"])
        self.assertEqual(len(analyzer.call_args_list), 2)
        # Gate v3 (audit #39): the row carries its cell's verdict; one take of
        # a cell is too few to judge, so this run leaves it to the campaign.
        cell = results[0]["deliveryCellGate"]
        self.assertEqual(cell["algorithm"], "delivery-cell-adherence-v1")
        self.assertEqual(cell["status"], "insufficient")
        self.assertLessEqual(cell["takeCount"], 1)
        self.assertEqual(results[0]["deliveryGate"]["algorithmVersion"], 3)

    def test_paired_prosody_effect_uses_the_deltas_and_the_legacy_key_is_kept(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="happy.strong"),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(takes)
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            row = prosody.analyze_run(self.diagnostics, self.manifest)[0]
        # Deltas of the fixture pair: +10 Hz F0 std, +0.1 rate CV, -0.1 pause
        # ratio, +0.05 roughness; with the built-in divisors (10, 0.1, 0.05,
        # 0.05) each term contributes 1, 1, 2 and 1.
        self.assertEqual(
            (row["dF0Std"], row["dRateCV"], row["dPauseRatio"], row["dRoughness"]),
            (10.0, 0.1, -0.1, 0.05),
        )
        self.assertEqual(row["pairedProsodyEffect"], 5.0)
        # Exactly reproducible from the deltas the row (and a record) publishes.
        self.assertEqual(
            row["pairedProsodyEffect"],
            round(prosody.prosody_effect({
                "f0_std_hz": row["dF0Std"], "rate_cv": row["dRateCV"],
                "pause_ratio": row["dPauseRatio"], "energy_roughness": row["dRoughness"],
            }), 2),
        )
        # The legacy key keeps its historical meaning: the instructed take's
        # absolute expressiveness (30/10 + 0.4/0.1 - 0.1/0.05 + 0.25/0.05).
        self.assertEqual(row["prosodyEffect"], 10.0)

    def test_quality_gate_flags_ride_the_sidecar_row(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-calm.normal_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="calm.normal"),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(takes)

        def monotone_metrics(path: str) -> dict[str, float]:
            metrics = dict(self.metrics(path))
            metrics["f0_std_hz"] = 0.1
            metrics["f0_turning_points_per_sec"] = 0.1
            return metrics

        with mock.patch.object(prosody, "analyze", side_effect=monotone_metrics):
            results = prosody.analyze_run(self.diagnostics, self.manifest)
        gate = results[0]["qualityGate"]
        self.assertIs(gate["passed"], False)
        self.assertIn("monotone", gate["flags"])

    def test_missing_current_run_neutral_fails(self) -> None:
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        self.write_manifest([self.take(1, "delivery-current", delivery, delivery="happy.strong")])
        with self.assertRaisesRegex(ValueError, "no neutral reference"):
            prosody.analyze_run(self.diagnostics, self.manifest)

    def test_instruction_that_did_not_reach_the_engine_fails(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="happy.strong"),
        ]
        self.write_manifest(takes)
        # No engine-side instruction receipt means the instruction never
        # entered the request: exactly the silent plumbing null the provenance
        # check exists to catch. (Prompt lengths are equal by design — the
        # script text never includes the instruction — so they prove nothing.)
        self.write_engine_rows(takes, instruct_receipts={"delivery-current": None})
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            with self.assertRaisesRegex(ValueError, "did not reach the engine"):
                prosody.analyze_run(self.diagnostics, self.manifest)

    def test_receipt_digest_mismatch_fails(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="happy.strong"),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(
            takes,
            instruct_receipts={
                "delivery-current": {"instructChars": 12, "instructDigest": "deadbeef"}
            },
        )
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            with self.assertRaisesRegex(ValueError, "does not match"):
                prosody.analyze_run(self.diagnostics, self.manifest)

    def test_neutral_cell_with_receipt_passes_and_prompt_lengths_are_ignored(self) -> None:
        # DP-18: the neutral preset's cell is an ordinary instructed take under
        # receipt semantics — its instruction is real even though the prompt
        # lengths tie the reference's (the script never includes instructions).
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-neutral.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="neutral.strong"),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(
            takes, prompt_chars={"neutral-current": 200, "delivery-current": 200}
        )
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            results = prosody.analyze_run(self.diagnostics, self.manifest)
        self.assertEqual(len(results), 1)
        self.assertEqual(results[0]["delivery"], "neutral.strong")

    def test_receipt_on_the_neutral_reference_fails(self) -> None:
        # An instruction on the reference poisons every paired delta.
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="happy.strong"),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(
            takes,
            instruct_receipts={
                "neutral-current": {"instructChars": 20, "instructDigest": "aa"}
            },
        )
        # The fixture writer only stamps receipts on delivery takes; force one
        # onto the reference row by rewriting it with a delivery marker first.
        import hashlib as _hashlib
        engine_dir = self.diagnostics / "engine"
        echo = "Speak happy.strong."
        rows = [
            {"generationID": "neutral-current", "notes": {
                "benchRunID": "run-current", "promptChars": 200,
                "promptDigest": "digest-neutral-current",
                "samplingObservedSeed": "9320",
                "instructChars": 20, "instructDigest": "aa"}},
            {"generationID": "delivery-current", "notes": {
                "benchRunID": "run-current", "promptChars": 300,
                "promptDigest": "digest-delivery-current",
                "samplingObservedSeed": "9320",
                "instructChars": len(echo),
                "instructDigest": _hashlib.sha256(echo.encode()).hexdigest()}},
        ]
        (engine_dir / "generations.jsonl").write_text(
            "\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8"
        )
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            with self.assertRaisesRegex(ValueError, "reference is not neutral"):
                prosody.analyze_run(self.diagnostics, self.manifest)

    def test_missing_engine_row_fails(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(2, "delivery-current", delivery, delivery="happy.strong"),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(takes[:1])
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            with self.assertRaisesRegex(ValueError, "no engine telemetry row"):
                prosody.analyze_run(self.diagnostics, self.manifest)

    def test_empty_delivery_instruction_fails(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(
                2, "delivery-current", delivery, delivery="happy.strong", instruction="  "
            ),
        ]
        self.write_manifest(takes)
        self.write_engine_rows(takes)
        with mock.patch.object(prosody, "analyze", side_effect=self.metrics):
            with self.assertRaisesRegex(ValueError, "empty deliveryInstruction"):
                prosody.analyze_run(self.diagnostics, self.manifest)

    def test_filename_manifest_disagreement_fails(self) -> None:
        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        take = self.take(1, "neutral-current", neutral, delivery=None)
        take["length"] = "long"
        self.write_manifest([take])
        with self.assertRaisesRegex(ValueError, "disagrees with manifest fields"):
            prosody.collect_run_outputs(self.bench_dir, self.manifest)

    def test_manifest_allows_take_gaps_only_when_typed_failures_fill_them(self) -> None:
        import hashlib as _hashlib

        neutral = "custom_pro_custom_speed_medium_warm_0.wav"
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [
            self.take(1, "neutral-current", neutral, delivery=None),
            self.take(3, "delivery-current", delivery, delivery="happy.strong"),
        ]
        self.write_manifest(takes)
        payload = json.loads(self.manifest.read_text(encoding="utf-8"))
        payload["deliveryFailures"] = [{
            "takeIndex": 2,
            "generationID": "failed-current",
            "delivery": "sad.strong",
            "reasonCode": "fast_qc_dropout",
            "deliveryInstructionDigest": _hashlib.sha256(b"Speak sadly.").hexdigest(),
            "errorDigest": "a" * 64,
        }]
        self.manifest.write_text(json.dumps(payload), encoding="utf-8")
        manifest, outputs = prosody.collect_run_outputs(self.bench_dir, self.manifest)
        self.assertEqual(len(outputs), 2)
        self.assertEqual(manifest["deliveryFailures"][0]["takeIndex"], 2)

        payload["deliveryFailures"] = []
        self.manifest.write_text(json.dumps(payload), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "attempt indices must be contiguous"):
            prosody.collect_run_outputs(self.bench_dir, self.manifest)

    def test_rejected_warm_reference_remains_an_explicit_acoustic_pair(self) -> None:
        delivery = "custom_pro_custom_speed_medium_warm_d-happy.strong_0.wav"
        takes = [self.take(2, "delivery-current", delivery, delivery="happy.strong")]
        self.write_manifest(takes)
        rejected = "rejected_neutral-rejected.wav"
        contents = b"test WAV bytes"
        (self.bench_dir / rejected).write_bytes(contents)
        payload = json.loads(self.manifest.read_text(encoding="utf-8"))
        payload["referenceFailures"] = [{
            "takeIndex": 1,
            "generationID": "neutral-rejected",
            "mode": "custom",
            "modelID": "pro_custom_speed",
            "length": "medium",
            "warmState": "warm",
            "repetition": 0,
            "reasonCode": "fast_qc_dropout",
            "qualityFlags": ["dropout:excess2(3/1)"],
            "errorDigest": "b" * 64,
            "cell": "custom/speed/medium/warm#0",
            "rejectedOutputFileName": rejected,
            "rejectedOutputStatus": "retained",
            "rejectedOutputByteCount": len(contents),
            "rejectedOutputSHA256": hashlib.sha256(contents).hexdigest(),
        }]
        self.manifest.write_text(json.dumps(payload), encoding="utf-8")
        _, outputs = prosody.collect_run_outputs(self.bench_dir, self.manifest)
        instructed = next(row for row in outputs if row["delivery"])
        neutral = prosody.find_neutral(outputs, instructed)
        self.assertIsNotNone(neutral)
        self.assertTrue(neutral["referenceRejected"])
        self.assertEqual(neutral["referenceQualityFlags"], ["dropout:excess2(3/1)"])

        row = payload["referenceFailures"][0]
        engine = {
            "layer": "engine", "finishReason": "failed", "audioQC": {"verdict": "fail", "durationSeconds": 4.80000012},
            "generationID": row["generationID"],
            "notes": {"benchRunID": payload["runID"], "benchCell": row["cell"],
                      "benchTakeIndex": "1", "promptChars": "50",
                      "rejectedAudioSchemaVersion": "1", "rejectedAudioDurationSeconds": "4.800000",
                      "rejectedAudioSHA256": row["rejectedOutputSHA256"],
                      "rejectedAudioByteCount": str(len(contents))},
        }
        path = self.diagnostics / "engine/generations.jsonl"
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps(engine))
        prosody.check_rejection_receipts(payload, prosody.load_engine_provenance(self.diagnostics, payload["runID"]))
        later_pass = {**engine, "finishReason": "eos", "requestReceipt": {"retryAttempt": 1}}
        for rows in ([engine, engine], [later_pass, engine], [engine, later_pass]):
            path.write_text("\n".join(json.dumps(item) for item in rows))
            with self.assertRaisesRegex(ValueError, "matching engine rejection evidence"):
                prosody.check_rejection_receipts(payload, prosody.load_engine_provenance(self.diagnostics, payload["runID"]))
        for changes in ({"rejectedAudioSchemaVersion": "2"}, {"rejectedAudioDurationSeconds": "4.799999"},
                        {"rejectedAudioDurationSeconds": "NaN"}, {"benchCell": "mismatch"}, {"benchRunID": "stale"}):
            path.write_text(json.dumps({**engine, "notes": {**engine["notes"], **changes}}))
            with self.assertRaisesRegex(ValueError, "matching engine rejection evidence"):
                prosody.check_rejection_receipts(payload, prosody.load_engine_provenance(self.diagnostics, payload["runID"]))
        engine["notes"]["benchTakeIndex"] = "2"
        path.write_text(json.dumps(engine))
        with self.assertRaisesRegex(ValueError, "matching engine rejection evidence"):
            prosody.check_rejection_receipts(payload, prosody.load_engine_provenance(self.diagnostics, payload["runID"]))
        for key, bad in (("generationID", "other"), ("reasonCode", "cancelled"), ("rejectedOutputByteCount", True),
                         ("rejectedOutputSHA256", None), ("rejectedOutputStatus", "unavailable")):
            with self.subTest(key=key):
                self.manifest.write_text(json.dumps({**payload, "referenceFailures": [{**row, key: bad}]}))
                with self.assertRaisesRegex(ValueError, "rejected WAV"):
                    prosody.collect_run_outputs(self.bench_dir, self.manifest)
        self.manifest.write_text(json.dumps(payload))
        (self.bench_dir / rejected).write_bytes(b"x" * len(contents))
        with self.assertRaisesRegex(ValueError, "differs from its receipt"):
            prosody.collect_run_outputs(self.bench_dir, self.manifest)

    def test_sidecar_write_replaces_stale_content_atomically(self) -> None:
        self.diagnostics.mkdir(parents=True, exist_ok=True)
        output = self.diagnostics / "bench-prosody.json"
        output.write_text("stale", encoding="utf-8")
        rows = [{"runID": "run-current", "generationID": "delivery-current"}]
        written = prosody.write_results(self.diagnostics, rows)
        self.assertEqual(written, output)
        self.assertEqual(json.loads(output.read_text(encoding="utf-8")), rows)
        self.assertEqual(list(self.diagnostics.glob(".bench-prosody-*.json")), [])


if __name__ == "__main__":
    unittest.main()
