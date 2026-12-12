import Foundation
import VocelloCLICore
import XCTest
@testable import QwenVoiceCore
import VocelloQwen3Core

final class GenerationTerminalDiagnosticEvidenceTests: XCTestCase {
    private let digestA = String(repeating: "a", count: 64)
    private let digestB = String(repeating: "b", count: 64)

    func testRejectionCaptureRequiresItsOwnOptInAndNeverStartsACodecTrace() throws {
        let id = UUID()
        let request = GenerationRequest(
            modelID: "pro_custom", text: "Example.", outputPath: "pending.wav",
            payload: .custom(speakerID: "vivian", deliveryStyle: nil), captureRejectedAudio: true
        ).withSeed(13).withGenerationID(id)
        XCTAssertEqual(request.captureRejectedAudio, true)
        XCTAssertNil(request.captureCodecTrace)
        let runID = "diagnostic-run"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("staging.wav")
        let bytes = Data(repeating: 9, count: 300)
        try bytes.write(to: input)
        let directory = try StartupReliabilityDiagnosticEvidence.evidenceDirectory(
            appSupportDirectory: root, runID: runID, generationID: id
        )
        for (rejection, debug, run) in [(false, "1", runID), (true, "0", runID), (true, "1", ""), (true, "1", runID)] {
            let diagnostics = Metal4SynthesisDiagnostics(
                clock: .init(), captureRequested: false, captureRejectedAudio: rejection,
                environment: ["QWENVOICE_DEBUG": debug, "QVOICE_MAC_BENCH_RUN_ID": run]
            )
            diagnostics.generated(Array(repeating: 2, count: 16))
            diagnostics.decoded(end: 1, sampleCount: 1_920)
            XCTAssertTrue(diagnostics.persist(directory: root, generationID: id).isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            diagnostics.rejected(failingAudioQC(), stagedURL: input, directory: root, generationID: id)
            let notes = diagnostics.persist(directory: root, generationID: id)
            XCTAssertFalse(notes.keys.contains { $0.hasPrefix("codecTrace") })
            if rejection, debug == "1", run == runID, RuntimeDebugGate.internalDiagnosticsAvailable {
                XCTAssertEqual(notes["rejectedAudioByteCount"], String(bytes.count))
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["rejected.wav"])
                XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("rejected.wav")), bytes)
            } else {
                XCTAssertTrue(notes.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            }
        }
    }

    func testBenchKeepsOnlyVerifiedAudioForThisRejectionAndCannotReplaceEarlierEvidence() throws {
        let error = StreamingExecutionContext.finalAudioQCRejectionError(flags: ["dropout:2725ms"])
        XCTAssertEqual(CLIFailure.rowCode(for: error), .qcRejected)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let outputs = root.appendingPathComponent("outputs/bench", isDirectory: true)
        let log = root.appendingPathComponent("diagnostics/engine/generations.jsonl")
        let global = root.appendingPathComponent("cache/stream_sessions/failed-audio-qc/failed-qc-latest.wav")
        for directory in [outputs, log.deletingLastPathComponent(), global.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("different generation".utf8).write(to: global)
        let id = UUID()
        let runID = "delivery-test"
        let cell = "custom/speed/medium/warm#0"
        func retain() -> CLIBenchmarkRejection {
            CLIBenchmarkRejection.retain(
                generationID: id, runID: runID, takeIndex: 1, cell: cell, dataDirectory: root, outputs: outputs
            )
        }
        // The global fallback and a different generation's telemetry are both immaterial.
        XCTAssertEqual(retain().status, "unavailable")
        let bytes = Data(repeating: 5, count: 256)
        let staged = root.appendingPathComponent("staging.wav")
        try bytes.write(to: staged)
        let failedQC = failingAudioQC(duration: 9.400_000_32)
        let captured = try StartupReliabilityDiagnosticEvidence.persistRejectedAudio(
            from: staged, appSupportDirectory: root, runID: runID, generationID: id,
            durationSeconds: failedQC.durationSeconds
        )
        let source = try StartupReliabilityDiagnosticEvidence.evidenceDirectory(
            appSupportDirectory: root, runID: runID, generationID: id
        ).appendingPathComponent("rejected.wav")
        let notes = captured.telemetryNotes.merging(
            ["benchRunID": runID, "benchCell": cell, "benchTakeIndex": "1"]
        ) { _, value in value }
        let request = GenerationRequest(
            mode: .custom, modelID: "pro_custom_speed", text: "Test", outputPath: staged.path,
            shouldStream: false, payload: .custom(speakerID: "aiden", deliveryStyle: nil), generationID: id
        )
        func record(
            generation: UUID? = nil, changes: [String: String] = [:], finish: String = "failed", qc: Bool = true,
            retry: Int = 0
        ) throws -> Data {
            let receipt = GenerationRequestReceipt(
                request: request, generationID: generation ?? id, effectiveSeed: 1,
                warmState: .cold, predecessorIdentityDigest: nil, retryAttempt: retry, operationGeneration: 7
            )
            let record = GenerationTelemetryRecord(
                generationID: (generation ?? id).uuidString, layer: .engine, recordedAt: "2026-12-12T10:00:00Z",
                finishReason: finish, notes: notes.merging(changes) { _, rhs in rhs },
                audioQC: qc ? failedQC : nil, requestReceipt: receipt
            )
            return try JSONEncoder().encode(record) + Data([10])
        }
        try record(generation: UUID()).write(to: log)
        XCTAssertNil(retain().fileName)
        let valid = try record()
        let recovered = try record(finish: "eos", qc: false, retry: 1)
        let key = id.uuidString
        func selected(_ data: Data) throws -> GenerationTelemetryRecord? {
            let grouped = try CLIBenchmarkRun.engineRows(
                in: String(decoding: data, as: UTF8.self), runID: runID, generationIDs: [key]
            )
            return CLIBenchmarkRun.terminal(grouped[key] ?? [], generationID: key)
        }
        let unrelated = Data("{\"generationID\":\"\(UUID().uuidString)\",\n".utf8)
        XCTAssertEqual(try selected(unrelated + recovered + valid)?.finishReason, "eos")
        XCTAssertNil(try selected(valid + recovered + recovered))
        let broken = Data("{\"generationID\":\"\(key)\",\n".utf8)
        let foreign = Data(String(decoding: recovered, as: UTF8.self)
            .replacingOccurrences(of: "\"layer\":\"engine\"", with: "\"layer\":\"app\"").utf8)
        let invalid = Data(String(decoding: recovered, as: UTF8.self)
            .replacingOccurrences(of: "\"retryAttempt\":1", with: "\"retryAttempt\":\"one\"").utf8)
        func conflictingHeader(_ header: String) -> Data {
            Data("{\"generationID\":\(header),\"requestReceipt\":{\"generationID\":\"\(key)\",\"retryAttempt\":1}}\n".utf8)
        }
        for bad in try [broken, invalid, foreign, record(changes: ["benchRunID": "other"], retry: 1),
                        conflictingHeader("null"), conflictingHeader("\"\""), conflictingHeader("\"\(UUID().uuidString)\"")] {
            XCTAssertThrowsError(try selected(valid + bad))
            XCTAssertThrowsError(try selected(bad + valid))
            try (valid + bad).write(to: log)
            XCTAssertEqual(retain().status, "unverifiable")
        }
        for ineligible in try [record(changes: ["benchRunID": "other"]), record(changes: ["benchCell": "other"]),
                               record(changes: ["benchTakeIndex": "2"]), record(finish: "cancelled"), record(qc: false),
                               record(changes: ["rejectedAudioSHA256": digestA]),
                               record(changes: ["rejectedAudioDurationSeconds": "9.399999"]),
                               record(changes: ["rejectedAudioSchemaVersion": "2"]), valid + valid,
                               valid + recovered, recovered + valid] {
            try ineligible.write(to: log)
            XCTAssertEqual(retain().status, "unverifiable")
        }
        try (record(retry: 1) + record(qc: false)).write(to: log)
        try Data(repeating: 2, count: bytes.count).write(to: source)
        XCTAssertEqual(retain().status, "unverifiable")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outputs.path).isEmpty)
        try bytes.write(to: source)
        let kept = retain()
        XCTAssertEqual(kept.status, "retained")
        XCTAssertEqual(kept.byteCount, bytes.count)
        XCTAssertEqual(kept.sha256, captured.sha256)
        let output = outputs.appendingPathComponent(try XCTUnwrap(kept.fileName))
        XCTAssertEqual(try Data(contentsOf: output), bytes)
        let earlier = Data("prior retained bytes".utf8)
        try earlier.write(to: output)
        XCTAssertEqual(retain().status, "write-failed")
        XCTAssertEqual(try Data(contentsOf: output), earlier)
        XCTAssertEqual(try Data(contentsOf: global), Data("different generation".utf8))
    }

    /// Opt in only on the lead, against a new isolated copy of the synthetic
    /// failure fixture. The ordinary unit suite never reads installed weights.
    @MainActor
    func testBenchFailureReceiptsWithLocalModelFixture() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires an isolated, lead-only local model fixture")
        }
        guard env["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled(),
              TelemetryGate.resolvedEnabled, NativeTelemetryMode.current() == .verbose,
              let runID = env["QVOICE_MAC_BENCH_RUN_ID"],
              let cell = env["QVOICE_MAC_BENCH_CELL"], env["QVOICE_MAC_BENCH_TAKE_INDEX"] == "4"
        else { return XCTFail("Expected the isolated lead-only verbose fixture configuration") }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let outputs = root.appendingPathComponent("outputs/bench", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: root.appendingPathComponent("diagnostics").path),
              !FileManager.default.fileExists(atPath: outputs.path)
        else { return XCTFail("Choose a new evidence directory") }
        struct Fixture: Decodable {
            let speaker: String
            let text: String
            let requestLanguage: String
            let seed: UInt64
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("fixture.json")))
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        let manifest = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
        let registry = try ContractBackedModelRegistry(manifestURL: manifest)
            .expandedForPlatform(.macOS, deviceClass: NativeMemoryPolicyResolver.deviceClass(), includeBaseAliases: true)
        let engine = try NativeRuntimeFactory.make(
            registry: registry, paths: .rooted(at: root), storeVersionSeed: "receipt-test"
        ).engine
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)
        let ids = (0 ..< 4).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            if index == 1 { try await engine.unloadModel() }
            let isQC = index == 3
            let request = GenerationRequest(
                modelID: "pro_custom_speed",
                text: isQC ? fixture.text : String(repeating: "test ", count: 5_000),
                outputPath: outputs.appendingPathComponent("\(index).wav").path,
                shouldStream: isQC, languageHint: fixture.requestLanguage,
                payload: .custom(speakerID: fixture.speaker, deliveryStyle: nil),
                generationID: id, seed: fixture.seed, captureRejectedAudio: true
            )
            let events = engine.events(for: id)
            let drain = Task {
                for await event in events {
                    switch event {
                    case .completed, .cancelled, .failed: return
                    default: continue
                    }
                }
            }
            defer { drain.cancel() }
            do {
                _ = try await engine.generate(request)
                XCTFail("Expected a preparation refusal or a fixed-seed Fast QC rejection")
            } catch {
                XCTAssertEqual(CLIFailure.rowCode(for: error) == .qcRejected, isQC)
            }
        }
        let log = root.appendingPathComponent("diagnostics/engine/generations.jsonl")
        let rows = try Data(contentsOf: log).split(separator: 10).map {
            try JSONDecoder().decode(GenerationTelemetryRecord.self, from: Data($0))
        }
        let journal = GenerationFailureDiagnosticLogger.shared.read(appSupportDirectory: root)
        let receipts = journal.compactMap(\.requestReceipt)
        XCTAssertEqual(journal.count, rows.count)
        XCTAssertTrue(rows.compactMap(\.requestReceipt) == receipts, "Engine and journal must bind the same complete receipts")
        XCTAssertTrue(receipts.allSatisfy { $0.samplingPolicy != nil })
        XCTAssertNotNil(receipts.last?.modelRuntimeIdentity)
        let states: [EngineWarmState] = [.cold, .cold, .warm, .warm]
        XCTAssertEqual(rows.map(\.generationID), ids.map(\.uuidString))
        XCTAssertEqual(receipts.map(\.generationID), ids.map(\.uuidString))
        XCTAssertEqual(rows.compactMap { $0.requestReceipt?.warmState }, states)
        XCTAssertEqual(receipts.map(\.warmState), states)
        XCTAssertEqual(receipts.map(\.retryAttempt), [0, 0, 0, 0])
        XCTAssertEqual(receipts.map(\.operationGeneration), [1, 2, 3, 4])
        XCTAssertEqual(rows.compactMap { $0.requestReceipt?.operationGeneration }, receipts.map(\.operationGeneration))
        for row in rows {
            XCTAssertTrue(row.stageMarks.contains { $0.stage == "startup.model_loaded" })
            XCTAssertEqual(row.finishReason, "failed")
            XCTAssertNil(row.notes["codecTraceStatus"])
        }
        let kept = CLIBenchmarkRejection.retain(
            generationID: ids[3], runID: runID, takeIndex: 4, cell: cell, dataDirectory: root, outputs: outputs
        )
        XCTAssertEqual(kept.status, "retained")
        XCTAssertEqual(kept.sha256, rows.last?.notes["rejectedAudioSHA256"])
        XCTAssertGreaterThan(kept.byteCount ?? 0, 44)
    }

    func testFailedAudioQCIsOnePostGenerationRootWithBoundArtifacts() {
        let evidence = GenerationTerminalDiagnosticEvidence(
            requestReceipt: nil,
            audioQC: failingAudioQC(),
            notes: [
                "nativeRuntimeFailureCode": "audio_quality_rejected",
                "codecTraceSHA256": digestA,
                "codecTraceByteCount": "2048",
                "codecTraceFrameCount": "12",
                "codecTraceCodeGroupsMinimum": "0",
                "codecTraceCodeGroupsMaximum": "31",
                "codecTraceComplete": "true",
                "codecTraceChunkRanges": "0:4,4:12",
                "rejectedAudioSHA256": digestB,
                "rejectedAudioByteCount": "96044",
                "rejectedAudioDurationSeconds": "2.0",
            ],
            stageNames: [
                GenerationStartupBoundary.firstDecodedAudioFrame.telemetryStage,
                GenerationStartupBoundary.firstPublishedStreamChunk.telemetryStage,
            ]
        )

        XCTAssertEqual(evidence.classification, .postGenerationQC)
        XCTAssertEqual(evidence.failureCode, "audio_quality_rejected")
        XCTAssertEqual(evidence.diagnosticArtifacts.map(\.kind), [.codecTrace, .rejectedAudio])
        XCTAssertEqual(
            evidence.diagnosticArtifacts.first?.codecChunkRanges,
            [
                StartupReliabilityCodecFrameRange(start: 0, endExclusive: 4),
                StartupReliabilityCodecFrameRange(start: 4, endExclusive: 12),
            ]
        )
    }

    func testMalformedArtifactNotesFailClosedWithoutLosingRootClassification() {
        let evidence = GenerationTerminalDiagnosticEvidence(
            requestReceipt: nil,
            audioQC: failingAudioQC(),
            notes: [
                "nativeRuntimeFailureCode": "contains private text!",
                "codecTraceSHA256": "not-a-digest",
                "codecTraceByteCount": "-1",
                "codecTraceFrameCount": "12",
                "codecTraceCodeGroupsMinimum": "0",
                "codecTraceCodeGroupsMaximum": "31",
                "codecTraceComplete": "yes",
                "codecTraceChunkRanges": "0:13",
            ],
            stageNames: []
        )

        XCTAssertEqual(evidence.classification, .postGenerationQC)
        XCTAssertNil(evidence.failureCode)
        XCTAssertTrue(evidence.diagnosticArtifacts.isEmpty)
    }

    func testDecodedAudioWithoutQCFailureIsPostGenerationFailure() {
        let evidence = GenerationTerminalDiagnosticEvidence(
            requestReceipt: nil,
            audioQC: nil,
            notes: ["nativeRuntimeFailureCode": "writer_failed"],
            stageNames: [GenerationStartupBoundary.firstDecodedAudioFrame.telemetryStage]
        )

        XCTAssertEqual(evidence.classification, .postGenerationFailure)
        XCTAssertEqual(evidence.failureCode, "writer_failed")
    }

    func testStartupAndUnknownBoundariesRemainDistinct() {
        let startup = GenerationTerminalDiagnosticEvidence(
            requestReceipt: nil,
            audioQC: nil,
            notes: [:],
            stageNames: [GenerationStartupBoundary.modelLoaded.telemetryStage]
        )
        let unknown = GenerationTerminalDiagnosticEvidence(
            requestReceipt: nil,
            audioQC: nil,
            notes: [:],
            stageNames: []
        )

        XCTAssertEqual(startup.classification, .preAudioStartup)
        XCTAssertEqual(unknown.classification, .unmaterializedUnknown)
    }

    func testSnapshotChoosesLatestTerminalRowWithinTheSameAttempt() {
        let earlier = GenerationTelemetryRecord(
            generationID: "generation",
            layer: .engine,
            recordedAt: "2026-08-31T12:00:00Z",
            notes: ["nativeRuntimeFailureCode": "early_failure"]
        )
        let later = GenerationTelemetryRecord(
            generationID: "generation",
            layer: .engine,
            recordedAt: "2026-08-31T12:00:01Z",
            notes: ["nativeRuntimeFailureCode": "audio_quality_rejected"],
            audioQC: failingAudioQC()
        )

        let snapshot = GenerationTerminalDiagnosticEvidence.snapshot(from: [earlier, later])

        XCTAssertEqual(snapshot?.classification, .postGenerationQC)
        XCTAssertEqual(snapshot?.failureCode, "audio_quality_rejected")
    }

    func testFinalizedFailureTimingsRetainModelTerminalDiagnostics() {
        let diagnostics = VocelloQwen3GenerationDiagnostics(
            timingsMilliseconds: [
                "custom_target_token_count": 11,
                "custom_effective_max_tokens": 73,
                "qwen_token_loop_total": 9_100,
            ]
        )

        let merged = StreamingExecutionContext.finalizedGenerationTimings(
            base: ["qwen_token_loop_total": 1, "load_model": 800],
            modelDiagnostics: diagnostics,
            signpost: ["native_generation_stream_ms": 9_250],
            includeModelDiagnostics: true
        )

        XCTAssertEqual(merged["custom_target_token_count"], 11)
        XCTAssertEqual(merged["custom_effective_max_tokens"], 73)
        XCTAssertEqual(merged["qwen_token_loop_total"], 9_100)
        XCTAssertEqual(merged["load_model"], 800)
        XCTAssertEqual(merged["native_generation_stream_ms"], 9_250)
    }

    func testModelTerminalNotesAreExplicitlyAllowlisted() {
        let notes = StreamingExecutionContext.modelTerminalDiagnosticNotes(
            booleanFlags: [
                "generation_ended_by_eos": true,
                "custom_generation_hit_token_cap": false,
                "future_unreviewed_flag": true,
            ],
            stringFlags: [
                "generation_end_reason": "eos",
                "custom_generation_end_reason": "eos",
                "design_generation_end_reason": "unexpected-value",
                "future_private_string": "/Users/example/reference.wav",
            ]
        )

        XCTAssertEqual(notes["generation_ended_by_eos"], "true")
        XCTAssertEqual(notes["custom_generation_hit_token_cap"], "false")
        XCTAssertEqual(notes["generation_end_reason"], "eos")
        XCTAssertEqual(notes["custom_generation_end_reason"], "eos")
        XCTAssertNil(notes["design_generation_end_reason"])
        XCTAssertNil(notes["future_unreviewed_flag"])
        XCTAssertFalse(notes.values.contains { $0.contains("/Users/") })
    }

    private func failingAudioQC(duration: Double = 9.4) -> AudioQCReport {
        AudioQCReport(
            instabilityVerdict: .pass,
            writtenOutputVerdict: .fail,
            verdict: .fail,
            flags: ["dropout:2725ms"],
            rmsDBFS: -24,
            peak: 0.62,
            clippedSamples: 0,
            hotSamples: 0,
            nonFiniteSamples: 0,
            clickEvents: 0,
            longestSilenceMS: 2_725,
            durationSeconds: duration,
            longestSilenceStartMS: 3_100
        )
    }
}
