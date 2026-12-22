import Combine
import CryptoKit
import Foundation
import Metal
import os
import Synchronization
import XCTest
@testable import QwenVoiceCore
import VocelloMetal4Core
import VocelloQwen3Core
import VocelloSharedPolicies

@MainActor
final class Metal4HostIntegrationTests: XCTestCase {
    private struct SyntheticBatchFailure: LocalizedError {
        var errorDescription: String? { "synthetic batch failure" }
    }

    private struct StubModelRegistry: ModelRegistry {
        let models: [ModelDescriptor] = []
        let defaultSpeaker = SpeakerDescriptor(group: "English", id: "serena")
        let groupedSpeakers: [String: [SpeakerDescriptor]] = [:]
        let allSpeakers: [SpeakerDescriptor] = []

        func model(for mode: GenerationMode) -> ModelDescriptor? { nil }
        func model(id: String) -> ModelDescriptor? { nil }
    }

    @MainActor
    private final class BatchHibernatingMockEngine:
        TTSEngineRuntimeControlling,
        TTSEngineBatchGenerating,
        TTSEngineHibernating,
        nonisolated TTSEngineEventStreaming
    {
        let modelRegistry: any ModelRegistry
        let loadState: EngineLoadState = .loaded(modelID: "custom")
        let clonePreparationState: ClonePreparationState = .idle
        let latestEvent: GenerationEvent? = nil
        let isReady = true
        let visibleErrorMessage: String? = nil

        let preferredParallelBatchSize: Int
        let supportsFastHibernation: Bool
        @Published private(set) var isModelHibernated = false

        /// When true, `events(for:)` returns an open stream that never yields a
        /// terminal event (used to prove `TTSEngineStore.generateBatch` never
        /// deadlocks when `generateBatch` throws).
        var leavesEventStreamOpenOnError = false
        var batchErrorToThrow: (any Error)?
        var skippedFailedOffsetsInBatch: Set<Int> = []
        var partialBatchTrailingError: (any Error)?
        var writeWAVOnBatch = false
        var silenceWaveOffsets: Set<Int> = []
        var onBeforeSegmentCallback: (@MainActor (Int) async -> Void)?

        private(set) var batchCalls: [[GenerationRequest]] = []
        private(set) var singleCalls: [GenerationRequest] = []
        private(set) var hibernateReasons: [String] = []
        private(set) var unloadCount = 0

        nonisolated private let eventRouter = GenerationScopedEventRouter()

        init(
            modelRegistry: any ModelRegistry = StubModelRegistry(),
            preferredParallelBatchSize: Int = 4,
            supportsFastHibernation: Bool = true
        ) {
            self.modelRegistry = modelRegistry
            self.preferredParallelBatchSize = preferredParallelBatchSize
            self.supportsFastHibernation = supportsFastHibernation
        }

        nonisolated func events(for generationID: UUID) -> AsyncStream<GenerationEvent> {
            eventRouter.stream(for: generationID, capacity: 16)
        }

        func supportDecision(for request: GenerationRequest) -> GenerationSupportDecision {
            .supported(.nativeMLX)
        }
        func start() {}
        func stop() {}
        func initialize(appSupportDirectory: URL) async throws {}
        func ping() async throws -> Bool { true }
        func loadModel(id: String) async throws {
            isModelHibernated = false
        }
        func unloadModel() async throws {
            unloadCount += 1
            isModelHibernated = false
        }
        func prepareAudio(_ request: AudioPreparationRequest) async throws -> AudioNormalizationResult {
            throw TTSEngineError.unsupportedRequest("unused")
        }
        func ensureModelLoadedIfNeeded(id: String) async {}
        func prewarmModelIfNeeded(for request: GenerationRequest) async {}
        func ensureCloneReferencePrimed(modelID: String, reference: CloneReference) async throws {}
        func cancelClonePreparationIfNeeded() async {}
        func cancelProactiveModelWork() async {}

        func generate(_ request: GenerationRequest) async throws -> GenerationResult {
            singleCalls.append(request)
            let result = GenerationResult(
                audioPath: request.outputPath,
                durationSeconds: 1.0,
                streamSessionDirectory: nil,
                usedStreaming: request.shouldStream
            )
            if let id = request.generationID {
                await eventRouter.yield(.completed(result), for: id)
            }
            return result
        }

        func generateBatch(
            _ requests: [GenerationRequest],
            onSegmentCompleted: (@MainActor @Sendable (Int, GenerationResult) async throws -> Void)?
        ) async throws -> [GenerationResult] {
            batchCalls.append(requests)
            if let error = batchErrorToThrow {
                if !leavesEventStreamOpenOnError, let id0 = requests.first?.generationID {
                    await eventRouter.yield(.failed(error.localizedDescription), for: id0)
                }
                throw error
            }
            var results: [GenerationResult] = []
            for (index, request) in requests.enumerated() {
                if skippedFailedOffsetsInBatch.contains(index) {
                    continue
                }
                if writeWAVOnBatch {
                    try Self.writeWAV(
                        silence: silenceWaveOffsets.contains(index),
                        to: request.outputPath
                    )
                }
                let result = GenerationResult(
                    audioPath: request.outputPath,
                    durationSeconds: 0.5,
                    streamSessionDirectory: nil,
                    usedStreaming: index == 0 ? request.shouldStream : false
                )
                if let id = request.generationID {
                    await eventRouter.yield(.completed(result), for: id)
                }
                results.append(result)
                await onBeforeSegmentCallback?(index)
                if let onSegmentCompleted {
                    try await onSegmentCompleted(index, result)
                }
            }
            if let trailingError = partialBatchTrailingError {
                throw trailingError
            }
            return results
        }

        func hibernateModel(reason: String) async {
            hibernateReasons.append(reason)
            isModelHibernated = true
        }

        func listPreparedVoices() async throws -> [PreparedVoice] { [] }
        func preparePreparedVoiceCandidate(
            name: String,
            audioPath: String,
            transcript: String?,
            replacingVoiceID: String?
        ) async throws -> PreparedVoiceCandidate {
            throw TTSEngineError.unsupportedRequest("unused")
        }
        func commitPreparedVoiceCandidate(id: UUID) async throws -> PreparedVoice {
            throw TTSEngineError.unsupportedRequest("unused")
        }
        func discardPreparedVoiceCandidate(id: UUID) async throws {}
        func enrollPreparedVoice(name: String, audioPath: String, transcript: String?) async throws -> PreparedVoice {
            throw TTSEngineError.unsupportedRequest("unused")
        }
        func deletePreparedVoice(id: String) async throws {}
        func importReferenceAudio(from sourceURL: URL) throws -> ImportedReferenceAudio {
            throw TTSEngineError.unsupportedRequest("unused")
        }
        func exportGeneratedAudio(from sourceURL: URL, to destinationURL: URL) throws -> ExportedDocument {
            throw TTSEngineError.unsupportedRequest("unused")
        }
        func clearGenerationActivity() {}
        func clearVisibleError() {}
        func prefetchInteractiveReadinessIfNeeded(for request: GenerationRequest) async -> InteractivePrefetchDiagnostics? { nil }
        func setVisibleError(_ message: String?) {}
        func setAllowsProactiveWarmOperations(_ allow: Bool) {}
        func recordApplicationMemoryWarning(reason: String) async {}
        func recordMemoryBudgetTransition(
            from previousBand: IOSMemoryPressureBand,
            to currentBand: IOSMemoryPressureBand,
            reason: String
        ) async {}
        func trimMemory(level: NativeMemoryTrimLevel, reason: String) async {}

        private static func writeWAV(silence: Bool, to path: String) throws {
            let sampleRate = 24_000
            let samples: [Int16] = (0 ..< 12_000).map { frame in
                guard !silence else { return 0 }
                let phase = 2 * Double.pi * 250 * Double(frame) / Double(sampleRate)
                return Int16((sin(phase) * 8_000).rounded())
            }
            try AtomicPCM16WAVWriter.write(
                pcmSamples: samples,
                sampleRate: sampleRate,
                outputURL: URL(fileURLWithPath: path)
            )
        }
    }

    @MainActor
    private final class WaveLongFormPlayer: IOSLongFormAudioPlayback {
        private(set) var preparedGenerationIDs: [UUID?] = []
        private(set) var abortedCount = 0
        func beginGenerationPlayback(operationID: UUID, mode: GenerationMode) {}
        func setLivePreviewEstimate(_ estimate: LivePreviewEstimate?) {}
        func prepareStreamingPreview(
            title: String,
            shouldAutoPlay: Bool,
            generationID: UUID?,
            playbackOperationID: UUID?
        ) {
            preparedGenerationIDs.append(generationID)
        }
        func completeStreamingPreview(
            result: GenerationResult,
            title: String,
            shouldAutoPlay: Bool,
            playbackOperationID: UUID?
        ) {}
        func abortLivePreviewIfNeeded() { abortedCount += 1 }
        func finishGenerationPreview(playbackOperationID: UUID) {}
    }

    @MainActor
    private final class WaveLongFormHooks: IOSLongFormPlatformHooks {
        private(set) var finalizedIDs: [UUID] = []
        var presentation: VocelloPresentationText { IOSAppLanguage.shared.presentation }
        func waveformSeed(for text: String) -> Int { text.count }
        func segmentTitle(index: Int, total: Int) -> String { "Segment \(index + 1) of \(total)" }
        var longFormModeLabel: String { "Long-form" }
        var longFormProjectTitle: String { "Long-form project" }
        func segmentTelemetryFinalized(generationID: UUID, publishedAudioURL: URL?) {
            finalizedIDs.append(generationID)
        }
        func projectAccepted(_ saved: Generation, joinedAudioPath: String) {}
        func notifySuccess() {}
        func notifyWarning() {}
    }

    @MainActor
    private final class WaveLongFormServices: IOSLongFormProjectServices {
        let database: DatabaseService
        let outputsRoot: URL
        var shouldAutoPlay = false
        private(set) var submittedIDs: [UUID] = []
        private(set) var completedIDs: [UUID] = []
        private(set) var failedRecords: [(UUID, GenerationTerminalReason)] = []
        private var counter = 0
        var queueOnCompletedCount: Int?
        private(set) var allocatedIndices: [Int] = []

        init(database: DatabaseService, outputsRoot: URL) {
            self.database = database
            self.outputsRoot = outputsRoot
        }

        func segmentOutputPath(subfolder: String, index: Int) -> String {
            let dir = outputsRoot.appendingPathComponent(subfolder, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            counter += 1
            allocatedIndices.append(index)
            return dir.appendingPathComponent("wave-\(counter).wav").path
        }

        func recordSubmitted(id: UUID, mode: String, index: Int) async { submittedIDs.append(id) }
        func recordCompleted(
            id: UUID,
            mode: String,
            usedStreaming: Bool,
            finishReason: String?,
            summary: TelemetrySummary?
        ) async {
            completedIDs.append(id)
        }
        func recordFailed(id: UUID, finishReason: GenerationTerminalReason) async {
            failedRecords.append((id, finishReason))
        }
        func persistSegment(_ record: Generation, caller: String) async -> GenerationHistoryPersistenceOutcome {
            if completedIDs.count == queueOnCompletedCount { return .queuedForRecovery }
            do {
                _ = try await database.saveGenerationAsync(record)
                return .saved
            } catch {
                return .unableToQueue
            }
        }
        func acceptLongFormProject(_ candidate: LongFormHistoryAcceptance) async throws -> Generation {
            try await database.acceptLongFormProject(candidate)
        }
    }

    private var contractURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
    }

    private func memoryEventEngine(root: URL, observer: NativeTelemetryRecorder) throws -> MLXTTSEngine {
        MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(rootDirectory: root.appendingPathComponent("models"), descriptors: []),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(importedReferenceDirectory: root.appendingPathComponent("imports")),
            hubCacheDirectory: root.appendingPathComponent("hub"),
            streamSessionsDirectory: root.appendingPathComponent("streams"),
            telemetryRecorder: observer
        )
    }

    private func checkMemoryReport(_ url: URL) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        child.currentDirectoryURL = contractURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        child.arguments = ["python3", "-c", #"""
import json, pathlib, sys
sys.path.insert(0, 'scripts')
import benchmark_memory as m
rows = [json.loads(line) for line in pathlib.Path(sys.argv[1]).read_text().splitlines()]
assert len(rows) == 2
for index, row in enumerate(rows):
    report = m._memory_warnings_and_failures(row)
    assert report.pressure_event_count == 1 + index and report.trim_count == 1
    assert 'memory.pressure.soft_trim' in report.warnings and 'memory.pressure.guarded' in report.warnings
    assert 'application memory warning was recorded' in report.failures
    assert ('memory pressure signal reached hardTrim' in report.failures) == bool(index)
    assert not any('do not match' in reason for reason in report.failures)
"""#, url.path]
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
    }

    func testMetalMemoryEventsFollowActiveSlotsThroughFailureAndCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let observer = NativeTelemetryRecorder(clock: .init())
        let engine = try memoryEventEngine(root: root, observer: observer)
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)
        let sessions = [UInt64(77), 78].map {
            engine.makeMetal4GenerationTelemetry(
                generationID: UUID(), operationGeneration: $0,
                memoryPolicy: NativeMemoryPolicyResolver.policy(mode: .custom, isBatch: true)
            )
        }
        defer { for session in sessions { engine.finishMetal4Telemetry(session) } }
        for session in sessions {
            await session.sampler?.start()
            await session.recorder?.mark(stage: GenerationStartupBoundary.requestValidated.telemetryStage)
        }
        await engine.recordMemoryPressureObserved(level: .softTrim)
        await engine.recordApplicationMemoryWarning(reason: "application_memory_warning")
        await engine.recordMemoryBudgetTransition(from: .healthy, to: .healthy, reason: "no_change")
        await engine.recordMemoryBudgetTransition(from: .healthy, to: .guarded, reason: "available_memory")
        await engine.trimMemory(level: .softTrim, reason: "macos_memory_pressure_softTrim")
        for (index, session) in sessions.enumerated() {
            let request = GenerationRequest(
                mode: .custom, modelID: "pro_custom_speed", text: "Test", outputPath: root.appendingPathComponent("\(index).wav").path,
                shouldStream: false, payload: .custom(speakerID: "serena", deliveryStyle: nil),
                generationID: session.generationID, seed: 19790615
            )
            if index == 1 { engine.stop() }
            XCTAssertEqual(session.diagnosticAppSupportBox.url, root)
            await Metal4GenerationBridge.writePreparationFailureTelemetry(
                request: request, generationID: session.generationID,
                samplingConfiguration: Qwen3TalkerSamplingOverride.samplingConfiguration(for: request),
                warmState: .warm, retryAttempt: index, operationGeneration: session.operationGeneration,
                telemetryRecorder: session.recorder, telemetrySampler: session.sampler,
                telemetryTerminalPolicy: .publish, diagnosticAppSupportBox: session.diagnosticAppSupportBox,
                error: SyntheticBatchFailure(), isCancelled: index == 1
            )
            // A finished slot may remain registered until the entire batch unwinds.
            await engine.recordMemoryPressureObserved(level: .hardTrim)
            let marks = await session.recorder?.snapshot() ?? []
            let latest = await observer.snapshot()
            XCTAssertEqual(latest, marks)
            XCTAssertEqual(marks.compactMap(\.sequence), Array(0 ..< 5 + index))
            XCTAssertEqual(marks.dropFirst().map(\.stage), [
                "memory_pressure", "memory_warning", "memory_budget_transition", "memory_trim",
            ] + (index == 1 ? ["memory_pressure"] : []))
            for mark in marks.dropFirst() {
                XCTAssertEqual(mark.metadata["generationID"], session.generationID.uuidString)
                XCTAssertEqual(mark.metadata["operationGeneration"], String(session.operationGeneration))
            }
            if let result = await session.sampler?.stop(stageMarks: marks) {
                let boundaries = result.samples.compactMap(\.boundary)
                XCTAssertTrue(boundaries.contains("before_memory_trim"))
                XCTAssertTrue(boundaries.contains("after_memory_trim"))
            }
        }
        let first = await sessions[0].recorder?.snapshot()
        XCTAssertEqual(first?.count, 5)
        let sink = root.appendingPathComponent("diagnostics/engine/generations.jsonl")
        guard TelemetryGate.resolvedEnabled, NativeTelemetryMode.current() != .off else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sink.path))
            return
        }
        let rows = try Data(contentsOf: sink).split(separator: 10).map {
            try JSONDecoder().decode(GenerationTelemetryRecord.self, from: Data($0))
        }
        XCTAssertEqual(rows.map(\.finishReason), ["failed", "cancelled"])
        XCTAssertEqual(rows.map { $0.requestReceipt?.retryAttempt }, [0, 1])
        XCTAssertEqual(rows.map { $0.requestReceipt?.warmState }, [.warm, .warm])
        XCTAssertEqual(rows.map(\.warmState), [.warm, .warm])
        XCTAssertEqual(rows.map { $0.requestReceipt?.operationGeneration }, [77, 78])
        XCTAssertEqual(rows.map(\.generationID), sessions.map { $0.generationID.uuidString })
        for row in rows {
            let trim = try XCTUnwrap(row.memoryMetrics?.events.first { $0.kind == .trimAction })
            XCTAssertEqual(trim.source, .kernel)
            XCTAssertEqual(trim.reasonCode, "macos_memory_pressure_softTrim")
            XCTAssertEqual(trim.trimLevel, .softTrim)
        }
        try checkMemoryReport(sink)
    }

    func testBatchObservesOneLoadIncludingTransientMemoryOnEverySlotClock() async throws {
        let sessions = (0 ..< 3).map { index in
            let recorder = NativeTelemetryRecorder(clock: .init())
            return MLXTTSEngine.Metal4TelemetrySession(
                generationID: UUID(), operationGeneration: UInt64(42 + index), recorder: recorder,
                sampler: NativeTelemetrySampler(clock: recorder.clock, sampleIntervalMS: 5, processRole: .engine),
                diagnosticAppSupportBox: DiagnosticAppSupportBox()
            )
        }
        for session in sessions { await session.sampler?.start() }
        var calls = 0
        let loaded = await MLXTTSEngine.observeBatchModelLoad(sessions: sessions) {
            calls += 1
            let transient = Data(repeating: 0x5A, count: 8 * 1_024 * 1_024)
            defer { withExtendedLifetime(transient) {} }
            await Task.yield()
            for session in sessions { await session.sampler?.captureBoundary("transient_load_fixture") }
            return 7
        }
        XCTAssertEqual(loaded, 7)
        XCTAssertEqual(calls, 1)
        // Stop all three detached sampling loops before any throwing assertion.
        var results: [([NativeTelemetryStageMark], TelemetrySummary, [TelemetrySample])] = []
        for session in sessions {
            let marks = await session.recorder?.snapshot() ?? []
            if let result = await session.sampler?.stop(stageMarks: marks) {
                results.append((marks, result.summary, result.samples))
            }
        }
        XCTAssertEqual(results.count, sessions.count)
        for (index, (marks, summary, samples)) in results.enumerated() {
            XCTAssertEqual(marks.map(\.stage), ["startup.model_load_started", "startup.model_loaded"])
            for mark in marks {
                XCTAssertEqual(mark.metadata["batchModelLoadOwner"], sessions[0].generationID.uuidString)
                XCTAssertEqual(mark.metadata["batchModelLoadRole"], index == 0 ? "owner" : "shared")
            }
            XCTAssertEqual(samples.compactMap(\.boundary), [
                "before_model_load", "transient_load_fixture", "after_model_load"
            ])
            let transient = try XCTUnwrap(samples.first { $0.boundary == "transient_load_fixture" })
            let instant = try XCTUnwrap(transient.tNS)
            XCTAssertLessThanOrEqual(try XCTUnwrap(marks.first?.tNS), instant)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(marks.last?.tNS), instant)
            let footprint = try XCTUnwrap(transient.physFootprintMB)
            XCTAssertGreaterThan(footprint, 0)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(summary.physFootprintPeakMB), footprint)
            XCTAssertEqual(transient.stage, "startup.model_load_started")
        }
    }

    func testMissingMetalModelRetainsColdReceiptsForAllAdmittedSlots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let observer = NativeTelemetryRecorder(clock: .init())
        let engine = try memoryEventEngine(root: root, observer: observer)
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)
        let requests = (0 ..< 4).map { index in
            GenerationRequest(
                mode: .custom, modelID: "pro_custom_speed", text: "Test",
                outputPath: root.appendingPathComponent("\(index).wav").path, shouldStream: false,
                payload: .custom(speakerID: "serena", deliveryStyle: nil), generationID: UUID(), seed: 19790615
            )
        }
        for request in requests.prefix(2) {
            do {
                _ = try await engine.generate(request)
                XCTFail("An empty model store cannot generate")
            } catch { XCTAssertFalse(error is CancellationError) }
        }
        do {
            _ = try await engine.generateBatch(Array(requests.dropFirst(2)))
            XCTFail("An empty model store cannot generate a batch")
        } catch { XCTAssertFalse(error is CancellationError) }
        let marks = await observer.snapshot()
        XCTAssertTrue(marks.contains { $0.stage == "startup.model_load_started" })
        XCTAssertFalse(marks.contains { $0.stage == "startup.model_loaded" })
        let sink = root.appendingPathComponent("diagnostics/engine/generations.jsonl")
        guard TelemetryGate.resolvedEnabled, NativeTelemetryMode.current() != .off else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sink.path))
            return
        }
        let rows = try Data(contentsOf: sink).split(separator: 10).map {
            try JSONDecoder().decode(GenerationTelemetryRecord.self, from: Data($0))
        }
        let count = engine.preferredParallelBatchSize > 1 ? 4 : 3
        // Only the owner journals a shared model-load failure.
        let journal = GenerationFailureDiagnosticLogger.shared.read(appSupportDirectory: root)
        XCTAssertEqual(journal.count, 3)
        XCTAssertTrue(journal.map(\.requestReceipt) == rows.prefix(3).map(\.requestReceipt))
        XCTAssertTrue(journal.allSatisfy { $0.requestReceipt?.samplingPolicy != nil })
        XCTAssertEqual(rows.map(\.generationID), requests.prefix(count).compactMap { $0.generationID?.uuidString })
        XCTAssertEqual(rows.compactMap { $0.requestReceipt?.operationGeneration }, (1 ... count).map { UInt64($0) })
        for (index, row) in rows.enumerated() {
            XCTAssertEqual(row.warmState, .cold)
            XCTAssertEqual(row.requestReceipt?.warmState, .cold)
            XCTAssertEqual(row.requestReceipt?.retryAttempt, 0)
            XCTAssertEqual(row.finishReason, "failed")
            let load = try XCTUnwrap(row.stageMarks.first { $0.stage == "startup.model_load_started" })
            if index >= 2, count == 4 {
                XCTAssertEqual(load.metadata["batchModelLoadOwner"], requests[2].generationID?.uuidString)
                XCTAssertEqual(load.metadata["batchModelLoadRole"], index == 2 ? "owner" : "shared")
            } else {
                XCTAssertNil(load.metadata["batchModelLoadOwner"])
            }
            XCTAssertFalse(row.stageMarks.contains { $0.stage == "startup.model_loaded" })
        }
    }

    func testSilentReferenceStopsBatchBeforeLoadingAndOnlyFailsItsOwnSlot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let observer = NativeTelemetryRecorder(clock: .init())
        let engine = try memoryEventEngine(root: root, observer: observer)
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)
        let silent = root.appendingPathComponent("silent.wav")
        try AtomicPCM16WAVWriter.write(pcmSamples: Array(repeating: 0, count: 48_000), sampleRate: 24_000, outputURL: silent)
        let parallel = engine.preferredParallelBatchSize > 1
        let requests = (0 ..< 2).map { index in
            let reference = CloneReference(
                audioPath: silent.path, preparedVoiceID: parallel && index == 0 ? "prepared" : nil
            )
            return GenerationRequest(
                mode: .clone, modelID: "pro_base_speed", text: "Test",
                outputPath: root.appendingPathComponent("\(index).wav").path, shouldStream: false,
                payload: .clone(reference: reference), generationID: UUID(), seed: 19790615
            )
        }
        do {
            _ = try await engine.generateBatch(requests)
            XCTFail("A near-silent one-off reference must fail before loading")
        } catch let failure as GenerationBatchFailure {
            XCTAssertTrue(parallel)
            XCTAssertEqual(failure.failures.keys.sorted(), [1])
        } catch {
            XCTAssertFalse(parallel)
            XCTAssertFalse(error is CancellationError)
        }
        let latest = await observer.snapshot()
        XCTAssertTrue(latest.contains { $0.stage == "startup.memory_admitted" })
        XCTAssertFalse(latest.contains { $0.stage == "startup.model_load_started" })
        guard TelemetryGate.resolvedEnabled, NativeTelemetryMode.current() != .off else { return }
        let sink = root.appendingPathComponent("diagnostics/engine/generations.jsonl")
        let rows = try Data(contentsOf: sink).split(separator: 10).map {
            try JSONDecoder().decode(GenerationTelemetryRecord.self, from: Data($0))
        }
        XCTAssertEqual(rows.map(\.finishReason), parallel ? ["superseded", "failed"] : ["failed"])
        XCTAssertEqual(rows.last?.generationID, requests[parallel ? 1 : 0].generationID?.uuidString)
        XCTAssertFalse(rows.flatMap(\.stageMarks).contains { $0.stage == "startup.model_load_started" })
    }

    func testInferenceBackendResolutionAlwaysSelectsMetal4() {
        XCTAssertEqual(
            NativeInferenceBackend.resolved(environment: [:], metal4Available: true),
            .metal4
        )
        XCTAssertEqual(
            NativeInferenceBackend.resolved(environment: [:], metal4Available: false),
            .metal4
        )
        XCTAssertFalse(NativeInferenceBackend.supportsMetal4Hardware(device: nil))
    }

    func testMetal4MemoryAllocatorBackendNilDeviceAndDefaultInitAreSafe() {
        let nilBackend = Metal4MemoryAllocatorBackend(device: nil)
        nilBackend.apply(cacheLimitBytes: 64 * 1_048_576, memoryLimitBytes: nil)
        let snap = nilBackend.rawSnapshot()
        XCTAssertEqual(snap.activeBytes, 0)
        XCTAssertEqual(snap.cacheBytes, 0)
        XCTAssertEqual(snap.peakBytes, 0)
        XCTAssertEqual(snap.cacheLimitBytes, 64 * 1_048_576)
        XCTAssertEqual(nilBackend.resetPeakMemory(), 0)
        // Default lazy device construction is safe without querying GPU memory.
        let defaultBackend = Metal4MemoryAllocatorBackend()
        defaultBackend.clearCache()
    }

    func testSubmissionProfileRequiresExplicitOptInAndAnInternalBuild() throws {
        func profile(_ mode: String, debug: String) -> Metal4SubmissionProfile? {
            Metal4SynthesisDiagnostics(
                clock: .init(), captureRequested: false,
                environment: ["QWENVOICE_METAL4_TIMING": mode, "QWENVOICE_DEBUG": debug]
            ).timing
        }
        XCTAssertNil(profile("feedback", debug: "0"))
        XCTAssertNil(profile("unknown", debug: "1"))
        let feedback = profile("feedback", debug: "1")
        let counters = profile("counters", debug: "1")
        if RuntimeDebugGate.internalDiagnosticsAvailable {
            XCTAssertEqual(feedback?.snapshot().requestedTimestampHeap, false)
            XCTAssertEqual(counters?.snapshot().requestedTimestampHeap, true)
        } else {
            XCTAssertNil(feedback)
            XCTAssertNil(counters)
        }
        var record = GenerationTelemetryRecord(
            generationID: "profile", layer: .engine, recordedAt: "2026-12-13T00:00:00Z",
            mode: "custom", modelID: "fixture", warmState: .warm, usedStreaming: true,
            finishReason: "eos", stageMarks: [], summary: .empty(stageMarks: []), thermalState: nil,
            timingsMS: [:], counters: [:], notes: [:]
        )
        XCTAssertNil(record.metal4SubmissionProfile)
        record.metal4SubmissionProfile = Metal4SubmissionProfile(originUptime: 0, sampleFrames: true).snapshot()
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(GenerationTelemetryRecord.self, from: data)
        XCTAssertEqual(decoded.metal4SubmissionProfile?.requestedTimestampHeap, true)
    }

    func testParityDigestsRequireOptInAndDistinguishEachBoundary() throws {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try Data([1, 2]).write(to: stage)
        func notes(
            debug: String = "1", enabled: String = "1", prompt: Float? = 1, speaker: Float = 2,
            code: Int32 = 0, audio: Float = 0, width: Int = 16, reference: Int32? = nil,
            entropy: [Float] = [1, 2], eos: [Float] = [0, 1], suppressedAt: Int? = nil,
            chunks: [[Float]]? = nil, expectedSamples: Int = 3
        ) -> [String: String] {
            let diagnostics = Metal4SynthesisDiagnostics(
                clock: .init(), captureRequested: false,
                environment: ["QWENVOICE_DEBUG": debug, "QWENVOICE_METAL4_PARITY": enabled]
            )
            let extraction = diagnostics.referenceObserver
            if debug == "0" || enabled == "0" { XCTAssertNil(extraction) }
            extraction?(.entry, 128)
            extraction?(.created, 3_072)
            extraction?(.created, 2_048)
            extraction?(.completed, 256)
            if let prompt {
                diagnostics.recordPrompt(.init(
                    inputEmbeddings: [prompt], seqLen: 1, trailingTextEmbeddings: [[0]],
                    ttsPadEmbedding: [0], refCodes: nil, refFrameCount: 0, targetTokenCount: 1,
                    prefixCacheHit: false
                ))
            }
            for chunk in chunks ?? [] { diagnostics.observeRawPCM(chunk) }
            let result = Metal4Qwen3Synthesizer.SynthesisResult(
                audio: chunks == nil ? [audio, -0.5, 0.25] : [],
                decodedSampleCount: chunks == nil ? nil : expectedSamples,
                sampleRate: 24_000, codes: [Array(repeating: code, count: width)],
                entropies: entropy, eosProbabilities: eos, finishReason: .endOfSequence, prefillSeqLen: 1,
                targetTokenCount: 1, eosSuppressionStartFrame: suppressedAt, prefillMilliseconds: 0, decodeMilliseconds: 0,
                mimiMilliseconds: 0, watermarkMilliseconds: 0, totalMilliseconds: 0
            )
            let mode = Metal4Qwen3Synthesizer.SynthesisMode.voiceClone(.init(
                speakerEmbedding: [speaker], refCodes: reference.map { Array(repeating: $0, count: 16) },
                refFrameCount: reference == nil ? 0 : 1, refText: reference == nil ? nil : "Fixture",
                iclMode: reference != nil
            ))
            let first = diagnostics.parityNotes(result: result, mode: mode, stagingURL: stage)
            if chunks != nil, first["metal4Parity"] == "v1" {
                let second = diagnostics.parityNotes(result: result, mode: mode, stagingURL: stage)
                XCTAssertEqual(second, ["metal4Parity": "incomplete"])
            }
            return first
        }
        XCTAssertEqual(notes(debug: "0"), [:])
        XCTAssertEqual(notes(enabled: "0"), [:])
        let original = notes()
        guard RuntimeDebugGate.internalDiagnosticsAvailable else {
            XCTAssertTrue(original.isEmpty)
            return
        }
        XCTAssertEqual(original["metal4Parity"], "v1")
        XCTAssertEqual(original["metal4PrefillRows"], "1")
        XCTAssertEqual(original["metal4TargetTokens"], "1")
        XCTAssertEqual(original["metal4ReferenceFrames"], "0")
        XCTAssertEqual(original["metal4ReferenceMetalPeakBytes"], "3072")
        XCTAssertEqual(original["metal4ReferenceMetalAllocations"], "2")
        XCTAssertEqual(notes(), original)
        let fragments: [[Float]] = [[0, -0.5], [0.25]]
        XCTAssertEqual(notes(chunks: fragments), original)
        XCTAssertEqual(notes(enabled: "0", chunks: fragments), [:])
        XCTAssertNotEqual(notes(chunks: [[0.25], [0, -0.5]])["metal4DecoderSHA256"], original["metal4DecoderSHA256"])
        for invalid in [notes(chunks: []), notes(chunks: [[0, -0.5]]), notes(chunks: fragments, expectedSamples: 2)] {
            XCTAssertEqual(invalid, ["metal4Parity": "incomplete"])
        }
        for invalid in [notes(prompt: nil), notes(prompt: .nan), notes(speaker: .nan),
                        notes(entropy: [1]), notes(eos: [0]), notes(entropy: [1, .infinity]),
                        notes(eos: [0, .nan]), notes(suppressedAt: -1), notes(suppressedAt: 2),
                        notes(audio: .infinity), notes(width: 15)] {
            XCTAssertEqual(invalid, ["metal4Parity": "incomplete"])
        }
        let reference = notes(reference: 0)
        XCTAssertEqual(reference["metal4ReferenceFrames"], "1")
        let changedReference = notes(reference: 1)
        XCTAssertEqual(changedReference.keys.filter { changedReference[$0] != reference[$0] }, ["metal4ReferenceSHA256"])
        try FileManager.default.removeItem(at: stage)
        XCTAssertEqual(notes(), ["metal4Parity": "incomplete"])
        try Data([1, 3]).write(to: stage)
        let changedStage = notes()
        try Data([1, 2]).write(to: stage)
        for (field, changed) in [
            ("Prompt", notes(prompt: Float(1).nextUp)), ("Reference", notes(speaker: Float(2).nextUp)),
            ("Introspection", notes(entropy: [1, Float(2).nextUp])),
            ("Introspection", notes(eos: [0, Float(1).nextDown])), ("Introspection", notes(suppressedAt: 0)),
            ("Codes", notes(code: 1)), ("Decoder", notes(audio: -0.0)), ("Unmarked", changedStage)
        ] {
            let key = "metal4\(field)SHA256"
            XCTAssertEqual(original[key]?.count, 64)
            XCTAssertEqual(changed.keys.filter { changed[$0] != original[$0] }, [key])
        }
    }

    func testMetal4AllocationsCoverPreviewlessDecodeAndIsolateBatchMarking() throws {
        typealias Tracker = Metal4GenerationBridge.AllocatorStageTracker
        let snapshot: @Sendable () -> NativeMLXMemorySnapshot = {
            // The compatibility backend can include a previous row's peak.
            .init(activeMB: 8, cacheMB: 0, peakMB: 120)
        }
        let first = Tracker(enabled: true, snapshotProvider: snapshot)
        let other = Tracker(enabled: true, snapshotProvider: snapshot)
        let disabled = Tracker(enabled: false, snapshotProvider: snapshot)
        XCTAssertNil(Tracker.bufferObserver([disabled], marking: true))
        let observation = Metal4SynthesisDiagnostics(clock: .init(), captureRequested: false)
        let synth = try XCTUnwrap(Tracker.bufferObserver([first, other], marking: false))
        let mib = 1_048_576
        synth(.entry, 8 * mib)
        synth(.created, 40 * mib)
        observation.decoded(end: 0, sampleCount: 0, tracking: first)
        XCTAssertNil(first.snapshot()?["first_decoded"])
        observation.decoded(end: 7, sampleCount: 13440, tracking: first)
        XCTAssertEqual(first.snapshot()?["first_decoded"]?.peakMB, 40)
        XCTAssertNil(first.snapshot()?["first_chunk"])
        XCTAssertNil(observation.timeline)
        synth(.completed, 8 * mib)
        first.record("before_marking")
        let mark = try XCTUnwrap(Tracker.bufferObserver([first], marking: true))
        mark(.entry, 8 * mib)
        mark(.created, 48 * mib)
        mark(.created, 12 * mib)
        mark(.completed, 8 * mib)
        first.record("after_marking")
        other.record("before_marking")
        XCTAssertEqual(first.snapshot()?["before_marking"]?.peakMB, 40)
        XCTAssertEqual(first.snapshot()?["after_marking"]?.peakMB, 48)
        XCTAssertEqual(other.snapshot()?["before_marking"]?.peakMB, 40)
        XCTAssertNil(other.snapshot()?["marking_allocation"])
    }

    func testMetal4AllocatorStageTrackerCapturesRequiredRetainedMemoryStages() async {
        let limits = ["metal4MaxBufferBytes": "4096"]
        let disabled = Metal4GenerationBridge.AllocatorStageTracker(enabled: false, deviceLimits: limits) {
            XCTFail("disabled tracker must not query allocator snapshot")
            return NativeMLXMemorySnapshot(activeMB: 0, cacheMB: 0, peakMB: 0)
        }
        disabled.record("before_stream")
        XCTAssertNil(disabled.snapshot())
        XCTAssertTrue(disabled.deviceLimits.isEmpty)
        let tracker = Metal4GenerationBridge.AllocatorStageTracker(enabled: true, deviceLimits: limits)
        XCTAssertEqual(tracker.deviceLimits, limits)
        let unloaded = Metal4SpeechEngineActor()
        let context = await unloaded.renderContext(captureLimits: true)
        XCTAssertTrue(context.limits.isEmpty)
        XCTAssertEqual(context.sampleRate, 24_000)

        let step = OSAllocatedUnfairLock(initialState: 0)
        let enabled = Metal4GenerationBridge.AllocatorStageTracker(enabled: true) {
            let count = step.withLock { value -> Int in
                value += 1
                return value
            }
            return NativeMLXMemorySnapshot(
                activeMB: Double(count * 100),
                cacheMB: 0,
                peakMB: Double(count * 110)
            )
        }
        // Empty enabled tracker returns nil before any stage is recorded.
        XCTAssertNil(enabled.snapshot())

        let expectedStages = [
            "before_stream",
            "first_chunk",
            "before_marking",
            "after_marking",
            "after_final_write",
            "after_stream",
            "after_generation_trim",
        ]
        await withTaskGroup(of: Void.self) { group in
            for stage in expectedStages {
                group.addTask {
                    enabled.record(stage)
                }
            }
        }
        let captured = enabled.snapshot()
        XCTAssertEqual(captured?.count, 7)
        let metrics = GenerationMemoryMetrics(
            summary: TelemetrySummary.empty(stageMarks: []),
            stageMarks: [],
            mlxMemoryByStage: captured
        )
        XCTAssertEqual(metrics.mlxStageCount, 7)
        for stage in expectedStages {
            XCTAssertTrue(metrics.mlxStageNames.contains(stage), "missing \(stage)")
        }

        // Verify success telemetry metadata populates qwen_generated_code_count and generation_end_reason.
        let eosMeta = Metal4GenerationBridge.makeSuccessTelemetryMetadata(
            prefillMilliseconds: 169.4,
            decodeMilliseconds: 3604.6,
            mimiMilliseconds: 1102.8,
            totalMilliseconds: 5061.2,
            generatedCodeCount: 121,
            finishReason: .eos,
            eosSuppressionFrames: 12,
            eosSuppressionStartFrame: 48
        )
        XCTAssertEqual(eosMeta.timingsMS["qwen_generated_code_count"], 121)
        XCTAssertEqual(eosMeta.timingsMS["talker_eos_suppression_frames"], 12)
        XCTAssertEqual(eosMeta.timingsMS["talker_eos_suppression_start_frame"], 48)
        XCTAssertEqual(eosMeta.endReasonNote, "eos")
        XCTAssertEqual(eosMeta.baseSuccessNotes["generation_end_reason"], "eos")
        XCTAssertEqual(eosMeta.baseSuccessNotes["inferenceBackend"], "metal4")

        let capMeta = Metal4GenerationBridge.makeSuccessTelemetryMetadata(
            prefillMilliseconds: 100,
            decodeMilliseconds: 200,
            mimiMilliseconds: 50,
            totalMilliseconds: 350,
            generatedCodeCount: 99,
            finishReason: .maxTokens,
            eosSuppressionFrames: nil,
            eosSuppressionStartFrame: nil
        )
        XCTAssertEqual(capMeta.timingsMS["qwen_generated_code_count"], 99)
        XCTAssertNil(capMeta.timingsMS["talker_eos_suppression_frames"])
        XCTAssertEqual(capMeta.endReasonNote, "token_cap")
        XCTAssertEqual(capMeta.baseSuccessNotes["generation_end_reason"], "token_cap")

        let record = GenerationTelemetryRecord(
            generationID: UUID().uuidString,
            layer: .engine,
            recordedAt: "2026-12-10T08:00:00Z",
            mode: "custom",
            modelID: "pro_custom",
            warmState: .warm,
            usedStreaming: true,
            finishReason: GenerationFinishReason.eos.rawValue,
            stageMarks: [],
            summary: TelemetrySummary.empty(stageMarks: []),
            thermalState: nil,
            timingsMS: eosMeta.timingsMS,
            counters: ["chunkCount": 17, "codecFrames": 121],
            notes: eosMeta.baseSuccessNotes,
            derivedMetrics: nil,
            mlxMemoryByStage: captured,
            chunkTimeline: nil,
            audioQC: nil,
            modelRuntimeIdentity: nil,
            streamingTelemetryV9: nil,
            requestReceipt: nil,
            engineIntrospection: nil
        )
        XCTAssertEqual(record.notes["generation_end_reason"], "eos")
        XCTAssertEqual(record.timingsMS["qwen_generated_code_count"], 121)
        XCTAssertEqual(record.memoryMetrics?.mlxStageCount, 7)
        XCTAssertEqual(
            record.backendMetrics?.counters.first(where: { $0.key == .generatedCodes })?.value,
            121
        )
    }

    func testMetal4TierTelemetryNotesPopulateDeliveryReceiptAndPromptDigest() throws {
        let instruction = "Speak in an upbeat, enthusiastic voice."
        let expectedInstructDigest = SHA256.hash(data: Data(instruction.utf8))
            .map { unsafe String(format: "%02x", $0) }.joined()
        let transformedText = "Release  ready."
        let spokenPlan = try SpokenTextPlanner.plan(originalText: transformedText)
        XCTAssertGreaterThan(spokenPlan.transformationCount, 0)

        let instructedRequest = GenerationRequest(
            modelID: "pro_custom_speed",
            text: transformedText,
            outputPath: "/tmp/out.wav",
            shouldStream: true,
            payload: .custom(speakerID: " serena ", deliveryStyle: instruction),
            seed: 42
        )
        let neutralRequest = GenerationRequest(
            modelID: "pro_custom_speed",
            text: "Hello world.",
            outputPath: "/tmp/out.wav",
            shouldStream: true,
            payload: .custom(speakerID: "serena", deliveryStyle: ""),
            seed: 42
        )
        let designDescription = "A warm, steady radio narrator."
        let designRequest = GenerationRequest(
            modelID: "pro_design_speed",
            text: "Hello world.",
            outputPath: "/tmp/out.wav",
            shouldStream: true,
            payload: .design(voiceDescription: designDescription, deliveryStyle: instruction),
            seed: 42
        )
        let sampling = VocelloQwen3SamplingConfiguration(
            algorithmVersion: 2,
            effectiveSeed: 42,
            talker: .init(temperature: 0.9, topP: 1.0, topK: 50, minP: 0),
            subtalker: .init(temperature: 0.9, topP: 1.0, topK: 50, minP: 0),
            repetitionPenalty: 1.05,
            maxNewTokens: 2048
        )
        let policy = NativeMemoryPolicyResolver.policy(
            mode: .custom,
            isBatch: false
        )
        let summary = TelemetrySummary.empty(stageMarks: [])
        let expectedDigest = String(repeating: "a", count: 64)
        let emulation = NativeHostMemoryEmulation(physicalMemoryBytes: 8 * 1_073_741_824)

        // Observability knob works without QWENVOICE_DEBUG=1; QVOICE_IOS_MEMORY_PROFILE requires QWENVOICE_DEBUG=1.
        let instructedNotes = Metal4GenerationBridge.makeTierTelemetryNotes(
            request: instructedRequest,
            spokenText: spokenPlan.spokenText,
            samplingConfiguration: sampling,
            memoryPolicy: policy,
            summary: summary,
            resolvedPromptAssemblyDigest: expectedDigest,
            environment: [
                "QWENVOICE_BENCH_DELIVERY": "happy.strong",
                "QVOICE_IOS_MEMORY_PROFILE": "iphone-15-pro",
            ],
            simulatedProcessLimitBytes: 4_096 * 1_048_576,
            hostMemoryEmulation: emulation
        )
        XCTAssertEqual(instructedNotes["instructChars"], String(instruction.count))
        XCTAssertEqual(instructedNotes["instructDigest"], expectedInstructDigest)
        XCTAssertEqual(instructedNotes["customSpeakerID"], "serena")
        XCTAssertEqual(instructedNotes["deliveryInstructionChars"], String(instruction.count))
        XCTAssertEqual(instructedNotes["delivery"], "happy.strong")
        XCTAssertEqual(instructedNotes["resolvedPromptAssemblyDigest"], expectedDigest)
        XCTAssertEqual(instructedNotes["spokenTextTransformations"], String(spokenPlan.transformationCount))
        XCTAssertEqual(instructedNotes["spokenTextDigest"], spokenPlan.spokenTextDigest)
        XCTAssertEqual(instructedNotes["simulatedProcessLimitMB"], "4096")
        XCTAssertNil(instructedNotes["memoryProfile"], "memoryProfile must stay gated behind QWENVOICE_DEBUG=1")
        XCTAssertEqual(instructedNotes["simulatedPhysicalMemoryMB"], String(emulation.physicalMemoryMB))
        XCTAssertEqual(instructedNotes["simulatedMetalWorkingSetMB"], String(emulation.metalWorkingSetMB))

        let debugProfileNotes = Metal4GenerationBridge.makeTierTelemetryNotes(
            request: designRequest,
            spokenText: "Hello world.",
            samplingConfiguration: sampling,
            memoryPolicy: policy,
            summary: summary,
            resolvedPromptAssemblyDigest: expectedDigest,
            environment: [
                "QWENVOICE_DEBUG": "1",
                "QVOICE_IOS_MEMORY_PROFILE": "iphone-15-pro",
                "QWENVOICE_BENCH_DELIVERY": "",
            ],
            simulatedProcessLimitBytes: 4_096 * 1_048_576,
            hostMemoryEmulation: nil
        )
        XCTAssertEqual(debugProfileNotes["memoryProfile"], "iphone-15-pro")
        XCTAssertEqual(debugProfileNotes["voiceDescriptionChars"], String(designDescription.count))
        XCTAssertEqual(debugProfileNotes["deliveryInstructionChars"], String(instruction.count))
        XCTAssertNil(debugProfileNotes["customSpeakerID"])
        XCTAssertNil(debugProfileNotes["delivery"])
        XCTAssertNil(debugProfileNotes["simulatedPhysicalMemoryMB"])

        let neutralNotes = Metal4GenerationBridge.makeTierTelemetryNotes(
            request: neutralRequest,
            spokenText: "Hello world.",
            samplingConfiguration: sampling,
            memoryPolicy: policy,
            summary: summary,
            resolvedPromptAssemblyDigest: nil,
            environment: [:],
            simulatedProcessLimitBytes: nil,
            hostMemoryEmulation: nil
        )
        XCTAssertEqual(neutralNotes["customSpeakerID"], "serena")
        XCTAssertNil(neutralNotes["instructChars"])
        XCTAssertNil(neutralNotes["instructDigest"])
        XCTAssertNil(neutralNotes["deliveryInstructionChars"])
        XCTAssertNil(neutralNotes["delivery"])
        XCTAssertNil(neutralNotes["resolvedPromptAssemblyDigest"])
        XCTAssertNil(neutralNotes["spokenTextTransformations"])
        XCTAssertNil(neutralNotes["simulatedProcessLimitMB"])
    }

    func testMetal4ModelRuntimeIdentityPopulatesCanonicalQuantizationAndFixtureDigest() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("metal4-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let registry = try ContractBackedModelRegistry(manifestURL: contractURL)
        let store = LocalModelAssetStore(
            modelRegistry: registry,
            rootDirectory: tempDir,
            storeVersionSeed: "test"
        )
        let designDescriptor = try XCTUnwrap(store.descriptor(id: "pro_design"))
        let cloneDescriptor = try XCTUnwrap(store.descriptor(id: "pro_clone"))
        let customDescriptor = try XCTUnwrap(store.descriptor(id: "pro_custom"))

        let customReq = GenerationRequest(
            modelID: "pro_custom",
            text: "Hello world.",
            outputPath: tempDir.appendingPathComponent("custom.wav").path,
            payload: .custom(speakerID: "aiden", deliveryStyle: nil)
        )
        let customIdent = Metal4GenerationBridge.makeModelRuntimeIdentity(
            for: customDescriptor,
            modelDirectory: tempDir,
            capabilityProfile: .customOnly,
            request: customReq
        )
        XCTAssertEqual(customIdent.quantization, "hybrid")
        XCTAssertNil(customIdent.fixtureDigest)

        // Synthetic non-hybrid descriptor reads config.json quantization bits into canonical "4-bit".
        let fourBitDir = tempDir.appendingPathComponent("synthetic-4bit", isDirectory: true)
        try FileManager.default.createDirectory(at: fourBitDir, withIntermediateDirectories: true)
        try Data("{\"quantization\":{\"bits\":4,\"group_size\":64}}".utf8)
            .write(to: fourBitDir.appendingPathComponent("config.json"))
        let syntheticBase = customDescriptor.model
        let fourBitModel = ModelDescriptor(
            id: "synthetic_custom",
            name: "Synthetic Custom",
            tier: syntheticBase.tier,
            folder: "Qwen3-TTS-CustomVoice-Base",
            mode: syntheticBase.mode,
            huggingFaceRepo: "example/Qwen3-TTS-CustomVoice-Base",
            huggingFaceRevision: syntheticBase.huggingFaceRevision,
            artifactVersion: syntheticBase.artifactVersion,
            iosDownloadEligible: syntheticBase.iosDownloadEligible,
            estimatedDownloadBytes: syntheticBase.estimatedDownloadBytes,
            outputSubfolder: syntheticBase.outputSubfolder,
            requiredRelativePaths: syntheticBase.requiredRelativePaths,
            variants: [],
            qwen3Capabilities: syntheticBase.qwen3Capabilities
        )
        let fourBitAsset = ModelAssetDescriptor(
            model: fourBitModel,
            version: "test",
            artifacts: []
        )
        let fourBitIdent = Metal4GenerationBridge.makeModelRuntimeIdentity(
            for: fourBitAsset,
            modelDirectory: fourBitDir,
            capabilityProfile: .customOnly,
            request: customReq
        )
        XCTAssertEqual(fourBitIdent.quantization, "4-bit")

        let brief = "A warm, friendly narrator."
        let expectedBriefSHA = SHA256.hash(data: Data(brief.utf8))
            .map { unsafe String(format: "%02x", $0) }.joined()
        let designReq = GenerationRequest(
            modelID: "pro_design",
            text: "Hello world.",
            outputPath: tempDir.appendingPathComponent("design.wav").path,
            payload: .design(voiceDescription: brief, deliveryStyle: nil)
        )
        let designIdent = Metal4GenerationBridge.makeModelRuntimeIdentity(
            for: designDescriptor,
            modelDirectory: tempDir,
            capabilityProfile: .designOnly,
            request: designReq
        )
        XCTAssertEqual(designIdent.fixtureDigest, expectedBriefSHA)

        let refFileURL = tempDir.appendingPathComponent("ref.wav")
        let refBytes = Data("synthetic-reference-wav-bytes".utf8)
        try refBytes.write(to: refFileURL)
        let expectedDiskRefSHA = SHA256.hash(data: refBytes)
            .map { unsafe String(format: "%02x", $0) }.joined()
        let explicitRefDigest = String(repeating: "a", count: 64)
        let cloneReq = GenerationRequest(
            modelID: "pro_clone",
            text: "Hello world.",
            outputPath: tempDir.appendingPathComponent("clone.wav").path,
            payload: .clone(
                reference: CloneReference(
                    audioPath: refFileURL.path,
                    transcript: "Sample."
                )
            )
        )
        let clonePassthroughIdent = Metal4GenerationBridge.makeModelRuntimeIdentity(
            for: cloneDescriptor,
            modelDirectory: tempDir,
            capabilityProfile: .fullCapabilities,
            request: cloneReq,
            referenceAudioDigest: explicitRefDigest
        )
        XCTAssertEqual(clonePassthroughIdent.fixtureDigest, explicitRefDigest)

        let cloneFallbackIdent = Metal4GenerationBridge.makeModelRuntimeIdentity(
            for: cloneDescriptor,
            modelDirectory: tempDir,
            capabilityProfile: .fullCapabilities,
            request: cloneReq,
            referenceAudioDigest: nil
        )
        XCTAssertEqual(cloneFallbackIdent.fixtureDigest, expectedDiskRefSHA)
    }

    func testMetal4StreamingChunkPopulatesNonNilRequestIDForAudioPlayerLivePreview() throws {
        let genID = UUID()
        let scratch = PCM16ScratchBuffer()
        let samples: [Int16] = [100, -200, 300, -400]

        let chunk = try XCTUnwrap(
            Metal4GenerationBridge.makeStreamingChunk(
                generationID: genID,
                requestID: 42,
                mode: "custom",
                spokenText: "Hello live preview on Metal 4.",
                sampleRate: 24_000,
                frameOffset: 1_920,
                totalFramesWritten: 1_924,
                pcmSamples: samples,
                scratchBuffer: scratch,
                chunkSequence: 1,
                itemStreams: true,
                suppressesPreview: false
            )
        )
        XCTAssertEqual(chunk.generationID, genID)
        XCTAssertEqual(chunk.requestID, 42)
        XCTAssertEqual(chunk.previewAudio?.generationID, genID)
        XCTAssertEqual(chunk.previewAudio?.requestID, 42)
        XCTAssertEqual(chunk.previewAudio?.frameOffset, 1_920)
        XCTAssertEqual(chunk.previewAudio?.frameCount, 4)
        XCTAssertEqual(chunk.previewAudio?.pcm16LE.count, 8)
        XCTAssertEqual(chunk.chunkSequence, 1)
        XCTAssertEqual(chunk.isFinal, false)

        let suppressed = try XCTUnwrap(
            Metal4GenerationBridge.makeStreamingChunk(
                generationID: genID,
                requestID: 43,
                mode: "custom",
                spokenText: "Suppressed preview.",
                sampleRate: 24_000,
                frameOffset: 0,
                totalFramesWritten: 4,
                pcmSamples: samples,
                scratchBuffer: scratch,
                chunkSequence: 0,
                itemStreams: true,
                suppressesPreview: true
            )
        )
        XCTAssertEqual(suppressed.requestID, 43)
        XCTAssertNil(suppressed.previewAudio)

        let observations = Metal4SynthesisDiagnostics(clock: .init(), captureRequested: false)
        XCTAssertFalse(observations.published(.chunk(suppressed)))
        XCTAssertEqual(observations.eventCount, 1)
        XCTAssertNotNil(observations.firstEventUptimeNS)
        XCTAssertNil(observations.timeline)
        XCTAssertTrue(observations.marks.isEmpty)
        XCTAssertTrue(observations.published(.chunk(chunk)))
        XCTAssertFalse(observations.published(.chunk(chunk)))
        XCTAssertEqual(observations.timeline?.map(\.chunkIndex), [0, 1])
        XCTAssertEqual(observations.marks.count, 1)
        XCTAssertEqual(observations.marks.first?.tNS, observations.timeline?.first?.arrivalNS)

        func row(streaming: Bool, count: Int, notes: [String: String],
                 marks: [NativeTelemetryStageMark]) -> GenerationTelemetryRecord {
            GenerationTelemetryRecord(
                generationID: genID.uuidString, layer: .engine, recordedAt: "2026-12-12T00:00:00Z",
                mode: "custom", modelID: "pro_custom", warmState: .warm, usedStreaming: streaming,
                finishReason: "eos", stageMarks: marks, summary: .empty(stageMarks: marks), thermalState: nil,
                timingsMS: [:], counters: ["chunkCount": count], notes: notes, chunkTimeline: observations.timeline
            )
        }
        let versioned = Metal4GenerationBridge.measurementNotes
        let legacy = [NativeTelemetryStageMark(tMS: 456, stage: "firstChunk")]
        let valid = row(streaming: true, count: 2, notes: versioned, marks: observations.marks)
        let decoded = try JSONDecoder().decode(GenerationTelemetryRecord.self, from: JSONEncoder().encode(valid))
        XCTAssertEqual(try XCTUnwrap(decoded.firstPublishedChunkMS), observations.timeline?.first?.arrivalMS)
        XCTAssertNil(row(streaming: true, count: 0, notes: versioned, marks: observations.marks).firstPublishedChunkMS)
        XCTAssertNil(row(streaming: false, count: 2, notes: versioned, marks: observations.marks).firstPublishedChunkMS)
        XCTAssertNil(row(streaming: true, count: 2, notes: versioned, marks: legacy).firstPublishedChunkMS)
        XCTAssertEqual(row(streaming: true, count: 2, notes: [:], marks: legacy).firstPublishedChunkMS, 456)
        let repeated = observations.marks + observations.marks
        XCTAssertNil(row(streaming: true, count: 2, notes: versioned, marks: repeated).firstPublishedChunkMS)
        for (index, arrival) in [(3, 999), (1, -1)] {
            var value = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
            var timeline = try XCTUnwrap(value["chunkTimeline"] as? [[String: Any]])
            timeline[1]["chunkIndex"] = index
            timeline[1]["arrivalMS"] = arrival
            value["chunkTimeline"] = timeline
            let invalid = try JSONDecoder().decode(
                GenerationTelemetryRecord.self, from: JSONSerialization.data(withJSONObject: value)
            )
            XCTAssertNil(invalid.firstPublishedChunkMS)
        }

        XCTAssertNil(
            Metal4GenerationBridge.makeStreamingChunk(
                generationID: genID,
                requestID: 44,
                mode: "custom",
                spokenText: "Non-streaming.",
                sampleRate: 24_000,
                frameOffset: 0,
                totalFramesWritten: 4,
                pcmSamples: samples,
                scratchBuffer: scratch,
                chunkSequence: 0,
                itemStreams: false,
                suppressesPreview: false
            )
        )
    }

    func testMetal4RunsOneRequestAtATimeOnEveryDeviceTier() {
        for tier: NativeDeviceMemoryClass in [.highMemoryMac, .mid16GBMac, .floor8GBMac, .iPhonePro] {
            XCTAssertEqual(NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: tier), 1, "\(tier)")
        }
        XCTAssertEqual(NativeInferenceBackend.resolvedParallelBatchSize(), 1)
    }

    func testProductionWidthPreservesStreamingOnLaterRequestsAndExplicitOptOut() async throws {
        let mock = BatchHibernatingMockEngine(
            preferredParallelBatchSize: NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: .highMemoryMac)
        )
        let backend = AnyTTSEngineBackend(
            engine: mock, supportsSavedVoiceMutation: false, supportsModelManagementMutation: false,
            supportedModes: [.custom], voiceCloningConsent: { VoiceCloningConsentPolicy(isConsentRecorded: true) }
        )
        let dial = MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy)
        let store = TTSEngineStore(
            backend: backend, memoryBudgetPolicy: .iPhoneShippingDefault, memorySnapshotProvider: { dial.snapshot() }
        )
        let flags = [true, true, false]
        let requests = flags.enumerated().map { index, stream in
            GenerationRequest(
                mode: .custom, modelID: "custom", text: "Test", outputPath: "/tmp/section-\(index).wav",
                shouldStream: stream, payload: .custom(speakerID: "serena", deliveryStyle: nil),
                generationID: UUID(), seed: UInt64(index + 1), longFormSegment: true
            )
        }
        var completed: [Int] = []
        let results = try await store.generateBatch(requests) { index, _ in
            XCTAssertEqual(mock.singleCalls.count, index + 1)
            completed.append(index)
        }
        XCTAssertTrue(mock.batchCalls.isEmpty)
        XCTAssertEqual(mock.singleCalls.map(\.shouldStream), flags)
        XCTAssertEqual(mock.singleCalls.map(\.generationID), requests.map(\.generationID))
        XCTAssertEqual(results.map(\.usedStreaming), flags)
        XCTAssertEqual(completed, [0, 1, 2])
    }

    /// CPU-only allocator tracking test (TSan-safe; never initializes a live MTLDevice).
    func testMetal4MemoryAllocatorBackendTracksRiseDropPeakAndReset() {
        let currentBytes = OSAllocatedUnfairLock(initialState: 100 * 1_048_576)
        let allocator = Metal4MemoryAllocatorBackend {
            currentBytes.withLock { $0 }
        }

        let snap1 = allocator.rawSnapshot()
        XCTAssertEqual(snap1.activeBytes, 100 * 1_048_576)
        XCTAssertEqual(snap1.peakBytes, 100 * 1_048_576)
        XCTAssertEqual(snap1.cacheBytes, 0)

        // Rise to 250 MiB, then drop to 80 MiB: peak retains 250 MiB.
        currentBytes.withLock { $0 = 250 * 1_048_576 }
        XCTAssertEqual(allocator.rawSnapshot().peakBytes, 250 * 1_048_576)

        currentBytes.withLock { $0 = 80 * 1_048_576 }
        allocator.clearCache()
        let afterDrop = allocator.rawSnapshot()
        XCTAssertEqual(afterDrop.activeBytes, 80 * 1_048_576)
        XCTAssertEqual(afterDrop.peakBytes, 250 * 1_048_576)

        // Resetting peak snaps high-water back to current active bytes.
        let activeAfterReset = allocator.resetPeakMemory()
        XCTAssertEqual(activeAfterReset, 80 * 1_048_576)
        XCTAssertEqual(allocator.rawSnapshot().peakBytes, 80 * 1_048_576)

        allocator.apply(cacheLimitBytes: 128 * 1_048_576, memoryLimitBytes: 512 * 1_048_576)
        XCTAssertEqual(allocator.rawSnapshot().cacheLimitBytes, 128 * 1_048_576)
    }

    func testReferenceParityOptionsProductionDefaultsAndDebugOverrides() {
        let prod = Metal4GenerationBridge.ReferenceParityOptions.resolved(environment: [:])
        XCTAssertEqual(prod, .production)
        XCTAssertNil(prod.mimiDecoderSlidingWindow)
        XCTAssertTrue(prod.mimiDecoderDerivedFP16Cache)
        XCTAssertFalse(prod.mimiEncoderSplitHalfRotary)
        XCTAssertTrue(prod.trimReferenceEdges)
        XCTAssertEqual(prod.referenceTrailingSilenceSamples, 0)
        XCTAssertTrue(prod.primeCloneDecoder)
        XCTAssertTrue(prod.iclTargetSpaceOnlyBeforeSpacedScripts)

        // Without QWENVOICE_DEBUG=1, all A/B knobs stay inert at production defaults.
        let unGated = Metal4GenerationBridge.ReferenceParityOptions.resolved(environment: [
            "QWENVOICE_DECODER_WINDOW": "on",
            "QWENVOICE_MIMI_DECODER_WEIGHTS": "fp32",
            "QWENVOICE_ENCODER_ROTARY": "split-half",
            "QWENVOICE_REFERENCE_EDGES": "as-given",
            "QWENVOICE_REFERENCE_PADDING": "half-second",
            "QWENVOICE_CLONE_DECODER_HISTORY": "cold",
            "QWENVOICE_ICL_TARGET_SPACE": "every-target",
        ])
        XCTAssertEqual(unGated, .production)

        let ab = Metal4GenerationBridge.ReferenceParityOptions.resolved(environment: [
            "QWENVOICE_DEBUG": "1",
            "QWENVOICE_DECODER_WINDOW": "on",
            "QWENVOICE_MIMI_DECODER_WEIGHTS": "fp32",
            "QWENVOICE_ENCODER_ROTARY": "split-half",
            "QWENVOICE_REFERENCE_EDGES": "as-given",
            "QWENVOICE_REFERENCE_PADDING": "half-second",
            "QWENVOICE_CLONE_DECODER_HISTORY": "cold",
            "QWENVOICE_ICL_TARGET_SPACE": "every-target",
        ])
        XCTAssertEqual(ab.mimiDecoderSlidingWindow, 72)
        XCTAssertFalse(ab.mimiDecoderDerivedFP16Cache)
        XCTAssertTrue(ab.mimiEncoderSplitHalfRotary)
        XCTAssertFalse(ab.trimReferenceEdges)
        XCTAssertEqual(ab.referenceTrailingSilenceSamples, 12_000)
        XCTAssertFalse(ab.primeCloneDecoder)
        XCTAssertFalse(ab.iclTargetSpaceOnlyBeforeSpacedScripts)

        // Unrecognized values for QWENVOICE_MIMI_DECODER_WEIGHTS stay at the adopted derived FP16 cache default.
        let bogusMimi = Metal4GenerationBridge.ReferenceParityOptions.resolved(environment: [
            "QWENVOICE_DEBUG": "1",
            "QWENVOICE_MIMI_DECODER_WEIGHTS": "fp8",
        ])
        XCTAssertTrue(bogusMimi.mimiDecoderDerivedFP16Cache)

        // Derived weights cache directory must live under Caches (Guideline 2.23) and LoadKey must
        // distinguish .fp32 vs .derivedFP16Cache so toggling precision reloads cleanly.
        let derivedDir = Metal4SpeechEngineActor.defaultDerivedWeightsCacheDirectory()
        XCTAssertTrue(derivedDir.path.contains("Caches"), "Derived FP16 cache must live under Caches (got \(derivedDir.path))")
        XCTAssertEqual(derivedDir.lastPathComponent, "DerivedWeights")
        let keyFP32 = Metal4SpeechEngineActor.LoadKey(
            modelID: "pro_custom",
            modelDirectory: URL(fileURLWithPath: "/tmp/m"),
            loadsCloneEncoders: false,
            slidingWindow: nil,
            splitHalfRotary: false,
            mimiDecoderWeightPrecision: .fp32
        )
        let keyFP16 = Metal4SpeechEngineActor.LoadKey(
            modelID: "pro_custom",
            modelDirectory: URL(fileURLWithPath: "/tmp/m"),
            loadsCloneEncoders: false,
            slidingWindow: nil,
            splitHalfRotary: false,
            mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: derivedDir)
        )
        XCTAssertNotEqual(keyFP32, keyFP16)
    }

    func testAnyBackendForwardsBatchHibernationAndEnforcesCloneConsentOnEveryBatchItem() async throws {
        let suiteName = "Metal4HostIntegrationTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mock = BatchHibernatingMockEngine(preferredParallelBatchSize: 4, supportsFastHibernation: true)
        let backend = AnyTTSEngineBackend(
            engine: mock,
            supportsSavedVoiceMutation: true,
            supportsModelManagementMutation: true,
            supportedModes: [.custom, .design, .clone],
            voiceCloningConsent: {
                VoiceCloningConsentPolicy(
                    defaults: defaults,
                    refusalCopy: VoiceCloningConsentPolicy.RefusalCopy(
                        generation: "Consent required.",
                        enrollment: "Consent required."
                    )
                )
            }
        )

        XCTAssertEqual(backend.preferredParallelBatchSize, 4)
        XCTAssertTrue(backend.supportsFastHibernation)

        await backend.hibernateModel(reason: "app_entered_background")
        XCTAssertEqual(mock.hibernateReasons, ["app_entered_background"])
        XCTAssertEqual(mock.unloadCount, 0)

        let customReq = GenerationRequest(
            mode: .custom,
            modelID: "custom",
            text: "First line.",
            outputPath: "/tmp/line0.wav",
            shouldStream: true,
            payload: .custom(speakerID: "serena", deliveryStyle: nil)
        )
        let cloneReq = GenerationRequest(
            mode: .clone,
            modelID: "clone",
            text: "Second line.",
            outputPath: "/tmp/line1.wav",
            shouldStream: false,
            payload: .clone(reference: CloneReference(audioPath: "/tmp/ref.wav", transcript: nil, preparedVoiceID: nil))
        )
        do {
            _ = try await backend.generateBatch([customReq, cloneReq])
            XCTFail("Expected VoiceCloningConsentRequiredError")
        } catch is VoiceCloningConsentRequiredError {
            XCTAssertTrue(mock.batchCalls.isEmpty)
        }

        let customReq2 = GenerationRequest(
            mode: .custom,
            modelID: "custom",
            text: "Second line.",
            outputPath: "/tmp/line2.wav",
            shouldStream: false,
            payload: .custom(speakerID: "serena", deliveryStyle: nil)
        )
        var callbackOrder: [Int] = []
        let results = try await backend.generateBatch([customReq, customReq2]) { index, _ in
            callbackOrder.append(index)
        }
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(callbackOrder, [0, 1])
        XCTAssertEqual(mock.batchCalls.count, 1)
        XCTAssertEqual(mock.batchCalls[0].count, 2)
        XCTAssertTrue(mock.singleCalls.isEmpty)
    }

    func testTTSEngineStoreGenerateBatchDelegatesHibernatesAndCancelsChunkDrainerOnThrow() async throws {
        let mock = BatchHibernatingMockEngine(preferredParallelBatchSize: 4, supportsFastHibernation: true)
        let backend = AnyTTSEngineBackend(
            engine: mock,
            supportsSavedVoiceMutation: true,
            supportsModelManagementMutation: true,
            supportedModes: [.custom, .design, .clone],
            voiceCloningConsent: { VoiceCloningConsentPolicy(isConsentRecorded: true) }
        )
        let dial = MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy)
        let store = TTSEngineStore(
            backend: backend,
            memoryBudgetPolicy: .iPhoneShippingDefault,
            memorySnapshotProvider: { dial.snapshot() }
        )

        XCTAssertEqual(store.preferredParallelBatchSize, 4)
        XCTAssertTrue(store.supportsFastHibernation)

        await store.hibernateModel(reason: "background_transition")
        XCTAssertEqual(mock.hibernateReasons, ["background_transition"])
        XCTAssertEqual(mock.unloadCount, 0)

        let req0 = GenerationRequest(
            mode: .custom,
            modelID: "custom",
            text: "Line one.",
            outputPath: "/tmp/store-b0.wav",
            shouldStream: true,
            payload: .custom(speakerID: "serena", deliveryStyle: nil)
        )
        let req1 = GenerationRequest(
            mode: .custom,
            modelID: "custom",
            text: "Line two.",
            outputPath: "/tmp/store-b1.wav",
            shouldStream: false,
            payload: .custom(speakerID: "serena", deliveryStyle: nil)
        )
        do {
            _ = try await store.generateBatch([req0, req0])
            XCTFail("A collision must fail before the backend receives work")
        } catch TTSEngineError.unsupportedRequest {
            XCTAssertTrue(mock.batchCalls.isEmpty)
            XCTAssertFalse(store.hasActiveGeneration)
        }
        var receivedOffsets: [Int] = []
        let results = try await store.generateBatch([req0, req1]) { offset, _ in
            receivedOffsets.append(offset)
        }
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(receivedOffsets, [0, 1])
        XCTAssertEqual(mock.batchCalls.count, 1)
        XCTAssertFalse(store.hasActiveGeneration)

        // Deadlock regression test: if generateBatch throws without yielding a
        // terminal event on req0's stream, TTSEngineStore cancels the chunk
        // drainer promptly and releases generation ownership.
        mock.leavesEventStreamOpenOnError = true
        mock.batchErrorToThrow = SyntheticBatchFailure()
        do {
            _ = try await store.generateBatch([req0, req1])
            XCTFail("Expected SyntheticBatchFailure")
        } catch is SyntheticBatchFailure {
            XCTAssertFalse(store.hasActiveGeneration)
        }
    }

    func testIOSLongFormProjectRunnerParallelWaveHappyFailureAndCancellationCleanup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4WaveLongForm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = try ContractBackedModelRegistry(manifestURL: contractURL)
        let model = try XCTUnwrap(registry.models.first { $0.mode == .custom })
        let script = "Gulls circled the pier. Rain fell on the harbor. Lamps lit the long quay."
        let plan = try LongFormPlanner.plan(
            spokenTextPlan: try SpokenTextPlanner.plan(originalText: script),
            configuration: LongFormPlanningConfiguration(runtimeTokenLimit: 12, baseSeed: 42)
        )
        XCTAssertEqual(plan.segments.count, 3)

        func makeHarness() throws -> (
            BatchHibernatingMockEngine,
            WaveLongFormServices,
            WaveLongFormHooks,
            IOSLongFormProjectRunner,
            IOSLongFormCancellationState,
            IOSLongFormProjectRequest,
            StudioGenerationCoordinator,
            StudioGenerationAttemptToken
        ) {
            let subRoot = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let historyRoot = subRoot.appendingPathComponent("history", isDirectory: true)
            try FileManager.default.createDirectory(at: historyRoot, withIntermediateDirectories: true)
            let db = DatabaseService(rootDirectory: historyRoot)
            let engine = BatchHibernatingMockEngine(
                modelRegistry: registry,
                preferredParallelBatchSize: 4,
                supportsFastHibernation: true
            )
            engine.writeWAVOnBatch = true
            let backend = AnyTTSEngineBackend(
                engine: engine,
                supportsSavedVoiceMutation: true,
                supportsModelManagementMutation: true,
                supportedModes: [.custom, .design, .clone],
                voiceCloningConsent: { VoiceCloningConsentPolicy(isConsentRecorded: true) }
            )
            let dial = MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy)
            let store = TTSEngineStore(
                backend: backend,
                memoryBudgetPolicy: .iPhoneShippingDefault,
                memorySnapshotProvider: { dial.snapshot() }
            )
            let services = WaveLongFormServices(
                database: db,
                outputsRoot: subRoot.appendingPathComponent("outputs", isDirectory: true)
            )
            let hooks = WaveLongFormHooks()
            let player = WaveLongFormPlayer()
            let cancellation = IOSLongFormCancellationState()
            let runner = IOSLongFormProjectRunner(
                ttsEngine: store,
                audioPlayer: player,
                cancellationState: cancellation,
                hooks: hooks,
                services: services,
                heatPause: .never
            )
            let request = IOSLongFormProjectRequest(
                mode: .custom,
                model: model,
                plan: plan,
                voice: "aiden",
                emotion: nil,
                deliveryInstructionCellID: nil,
                languageHint: "en",
                voiceDescription: nil,
                refAudio: nil,
                refText: nil,
                preparedVoiceID: nil
            )
            let studio = StudioGenerationCoordinator(mode: .custom)
            let attempt = try XCTUnwrap(studio.start(live: nil))
            return (engine, services, hooks, runner, cancellation, request, studio, attempt)
        }

        // Case 1: Happy 3-segment parallel wave (one batch call, streaming only on seg 0).
        do {
            let (engine, services, _, runner, _, request, studio, attempt) = try makeHarness()
            let initial = request.lines.enumerated().map {
                IOSLongFormSegmentState(index: $0.offset, line: $0.element, status: .pending)
            }
            let outcome = await runner.run(
                request: request,
                initialSegments: initial,
                priorReplacements: [],
                onProgress: { _ in },
                onSegmentsUpdated: { _ in },
                studioCoordinator: studio,
                studioAttempt: attempt
            )
            guard case .completed(let segments, _, _) = outcome else {
                XCTFail("Expected completed outcome, got \(outcome)")
                return
            }
            XCTAssertEqual(engine.batchCalls.count, 1)
            XCTAssertEqual(engine.batchCalls[0].map(\.shouldStream), [true, false, false])
            XCTAssertEqual(segments.count, 3)
            XCTAssertTrue(segments.allSatisfy(\.isSaved))
            XCTAssertEqual(services.completedIDs.count, 3)
            XCTAssertTrue(services.failedRecords.isEmpty)
        }

        // Case 2: Segment 1 fails QC -> segment 0 saved, segment 1 failed,
        // segment 2 reset from `.running` back to `.pending` (no ghost running),
        // and `recordFailed` called exactly once for segment 2.
        do {
            let (engine, services, hooks, runner, _, request, studio, attempt) = try makeHarness()
            engine.silenceWaveOffsets = [1]
            let initial = request.lines.enumerated().map {
                IOSLongFormSegmentState(index: $0.offset, line: $0.element, status: .pending)
            }
            let outcome = await runner.run(
                request: request,
                initialSegments: initial,
                priorReplacements: [],
                onProgress: { _ in },
                onSegmentsUpdated: { _ in },
                studioCoordinator: studio,
                studioAttempt: attempt
            )
            guard case .failed(let segments, _) = outcome else {
                XCTFail("Expected failed outcome, got \(outcome)")
                return
            }
            XCTAssertTrue(segments[0].isSaved)
            XCTAssertTrue(segments[1].isFailed)
            XCTAssertEqual(segments[2].status, .pending)
            XCTAssertEqual(services.failedRecords.count, 1)
            XCTAssertEqual(Set(hooks.finalizedIDs).count, hooks.finalizedIDs.count)
        }

        // Case 3: Mid-wave cancellation right before segment 1 callback ->
        // no duplicate `recordFailed` or `segmentTelemetryFinalized` on segment 1.
        do {
            let (engine, services, hooks, runner, cancellation, request, studio, attempt) = try makeHarness()
            engine.onBeforeSegmentCallback = { offset in
                if offset == 1 {
                    cancellation.request()
                }
            }
            let initial = request.lines.enumerated().map {
                IOSLongFormSegmentState(index: $0.offset, line: $0.element, status: .pending)
            }
            let outcome = await runner.run(
                request: request,
                initialSegments: initial,
                priorReplacements: [],
                onProgress: { _ in },
                onSegmentsUpdated: { _ in },
                studioCoordinator: studio,
                studioAttempt: attempt
            )
            guard case .cancelled(let segments) = outcome else {
                XCTFail("Expected cancelled outcome, got \(outcome)")
                return
            }
            XCTAssertTrue(segments[0].isSaved)
            XCTAssertEqual(segments[1].status, .cancelled)
            XCTAssertEqual(segments[2].status, .cancelled)
            XCTAssertEqual(services.failedRecords.count, 2)
            XCTAssertEqual(Set(services.failedRecords.map(\.0)).count, 2)
            XCTAssertEqual(Set(hooks.finalizedIDs).count, hooks.finalizedIDs.count)
        }

        for count in 1 ... 3 {
            let (_, services, hooks, runner, _, request, studio, attempt) = try makeHarness()
            services.queueOnCompletedCount = count
            let initial = request.lines.enumerated().map {
                IOSLongFormSegmentState(index: $0.offset, line: $0.element, status: .pending)
            }
            let outcome = await runner.run(
                request: request, initialSegments: initial, priorReplacements: [],
                onProgress: { _ in }, onSegmentsUpdated: { _ in },
                studioCoordinator: studio, studioAttempt: attempt
            )
            guard case .failed(let rows, let message) = outcome else { return XCTFail() }
            XCTAssertEqual(message, hooks.presentation.longFormSegmentHistoryQueued)
            XCTAssertEqual(rows.filter(\.isSaved).map(\.index), Array(0 ..< count))
            XCTAssertTrue(rows.dropFirst(count).allSatisfy { $0.status == .pending })
            XCTAssertEqual(services.allocatedIndices, [0, 1, 2])
            XCTAssertTrue(services.failedRecords.allSatisfy { $0.1 == .superseded })
            XCTAssertEqual(rows.compactMap(\.generationID), services.submittedIDs)
        }

        do {
            let (engine, services, hooks, runner, _, request, studio, attempt) = try makeHarness()
            engine.skippedFailedOffsetsInBatch = [0, 2]
            engine.partialBatchTrailingError = GenerationBatchFailure(failures: [
                0: NativeRuntimeError.maximumTokenLimit(), 2: NativeRuntimeError.maximumTokenLimit()
            ])
            let initial = request.lines.enumerated().map {
                IOSLongFormSegmentState(index: $0.offset, line: $0.element, status: .pending)
            }
            let outcome = await runner.run(
                request: request, initialSegments: initial, priorReplacements: [],
                onProgress: { _ in }, onSegmentsUpdated: { _ in },
                studioCoordinator: studio, studioAttempt: attempt
            )
            guard case .failed(let rows, _) = outcome else { return XCTFail() }
            XCTAssertEqual(rows.filter(\.isFailed).map(\.index), [0, 2])
            XCTAssertTrue(rows[1].isSaved)
            XCTAssertEqual(rows.compactMap(\.generationID), services.submittedIDs)
            XCTAssertEqual(services.failedRecords.map(\.0), [services.submittedIDs[0], services.submittedIDs[2]])
            XCTAssertEqual(Set(hooks.finalizedIDs).count, 3)
        }

        // Case 4 (F-03): middle slot (offset 1) hits maximumTokenLimit while sibling slots 0 and 2
        // publish normally; slots 0 and 2 stay saved and only slot 1 fails (so Resume skips 0 & 2).
        do {
            let (engine, services, hooks, runner, _, request, studio, attempt) = try makeHarness()
            engine.skippedFailedOffsetsInBatch = [1]
            engine.partialBatchTrailingError = NativeRuntimeError.maximumTokenLimit()
            let initial = request.lines.enumerated().map {
                IOSLongFormSegmentState(index: $0.offset, line: $0.element, status: .pending)
            }
            let outcome = await runner.run(
                request: request,
                initialSegments: initial,
                priorReplacements: [],
                onProgress: { _ in },
                onSegmentsUpdated: { _ in },
                studioCoordinator: studio,
                studioAttempt: attempt
            )
            guard case .failed(let segments, _) = outcome else {
                XCTFail("Expected failed outcome on partial batch slot failure, got \(outcome)")
                return
            }
            XCTAssertTrue(segments[0].isSaved, "Sibling slot 0 must stay saved when slot 1 fails")
            XCTAssertTrue(segments[2].isSaved, "Sibling slot 2 must stay saved when slot 1 fails")
            if case .failed = segments[1].status {
                // Expected: only the truncated slot 1 fails.
            } else {
                XCTFail("Expected slot 1 to be marked failed, got \(segments[1].status)")
            }
            XCTAssertEqual(services.failedRecords.count, 1)
            XCTAssertEqual(Set(hooks.finalizedIDs).count, 3)
        }
    }

    #if os(macOS)
    func testReleaseOfPackedMarkerRequiresDrainedCloneWork() {
        func key(clone: Bool) -> Metal4SpeechEngineActor.LoadKey {
            .init(
                modelID: "fixture", modelDirectory: FileManager.default.temporaryDirectory,
                loadsCloneEncoders: clone, slidingWindow: nil, splitHalfRotary: true,
                mimiDecoderWeightPrecision: .fp32
            )
        }
        XCTAssertFalse(key(clone: false).shouldReleaseIdleMarker(drained: false))
        XCTAssertFalse(key(clone: false).shouldReleaseIdleMarker(drained: true))
        XCTAssertFalse(key(clone: true).shouldReleaseIdleMarker(drained: false))
        XCTAssertTrue(key(clone: true).shouldReleaseIdleMarker(drained: true))
    }

    /// Exercise the actor's real cache without exposing Metal ownership in the product.
    func testMetal4CloneMarkerLifetimeWithLocalFixture() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires a fresh, lead-only local model fixture")
        }
        guard environment["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled() else {
            return XCTFail("Use the isolated fixture lane")
        }

        let root = URL(fileURLWithPath: path, isDirectory: true)
        let cache = root.appendingPathComponent("marker-cache", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: cache, withIntermediateDirectories: false)
        let engine = Metal4SpeechEngineActor()
        func model(_ name: String) -> URL {
            root.appendingPathComponent("models/Qwen3-TTS-12Hz-1.7B-\(name)-hybrid-attn")
        }
        func load(clone: Bool, cold: Bool) async throws {
            let name = clone ? "Base" : "CustomVoice"
            let opened = try await engine.ensureLoaded(
                modelID: name, modelDirectory: model(name), loadsCloneEncoders: clone,
                hubCacheDirectory: cache, slidingWindow: nil, splitHalfRotary: false,
                mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: cache.appendingPathComponent("mimi"))
            )
            XCTAssertEqual(opened, cold)
        }

        // Use one URL and fixed-length synthetic PCM throughout. Changing
        // either could require new buffers even with the same cached marker.
        let weights = model("Base").appendingPathComponent("marking/audioseal_wm16_generator_fp16.safetensors")
        let signal = (0..<24_000).map { 0.1 * sin(Float($0) * 0.05) }
        var reference: [UInt32]?
        func mark(expectingAllocation: Bool) async throws {
            let created = Mutex(false)
            let out = try await engine.markPCM(signal, weightsURL: weights) { event, _ in
                if case .created = event { created.withLock { $0 = true } }
            }
            XCTAssertEqual(created.withLock { $0 }, expectingAllocation)
            XCTAssertEqual(out.count, signal.count)
            XCTAssertTrue(out != signal && out.allSatisfy(\.isFinite))
            if let reference {
                XCTAssertTrue(reference == out.map(\.bitPattern))
            } else {
                reference = out.map(\.bitPattern)
            }
        }

        try await load(clone: false, cold: true)
        try await mark(expectingAllocation: true)
        _ = try await engine.synthesizeSingle(.init(
            text: "One two three.", language: "english", mode: .customVoice(speaker: "ryan"),
            maxNewTokens: 4, minimumFramesBeforeEOS: 4
        ), isCancelled: { false })
        try await mark(expectingAllocation: false)

        try await load(clone: true, cold: true)
        try await mark(expectingAllocation: false)
        let entry = try await engine.extractClonePrompt(
            referenceAudio24kHz: signal, refText: nil, iclMode: false, conditioningDigest: "synthetic",
            trimAndFadeEdges: false, trailingSilenceSamples: 0
        )
        try await mark(expectingAllocation: true)
        try await load(clone: true, cold: false)
        try await mark(expectingAllocation: false)
        let request = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "One two three.", language: "english", mode: .voiceClone(entry.prompt),
            maxNewTokens: 4, minimumFramesBeforeEOS: 4
        )
        _ = try await engine.synthesizeSingle(request, isCancelled: { false })
        try await mark(expectingAllocation: true)
        let batch = try await engine.synthesizeBatch([request, request], batchSize: 2, isCancelled: { false })
        XCTAssertEqual(batch.count, 2)
        try await mark(expectingAllocation: true)
        try await mark(expectingAllocation: false)
        await engine.unload()
    }
    #endif

    /// The ordinary CLI cold cell deliberately unloads first. Keep a separate
    /// opt-in control for adjacent loads through the real model actor.
    func testMetal4TokenizerModelTransitionsWithLocalFixture() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires a fresh, lead-only local model fixture")
        }
        guard environment["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled() else {
            return XCTFail("Use the isolated fixture lane")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let cache = root.appendingPathComponent("transition-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        let engine = Metal4SpeechEngineActor()
        enum Load: String { case first, reopen, reuse, warm, resume }
        struct Row: Codable {
            let mode: String
            let load: String
            let setupMS: Double
            let tokenizerMS: Double?
            let firstCodeMS: Double
            let wakeMS: Double?
            let faults: Int?
            let pageins: Int?
        }
        var rows: [Row] = []
        var controls: [String: Metal4Qwen3Synthesizer.SynthesisResult] = [:]
        func take(_ design: Bool, _ kind: Load) async throws {
            let name = design ? "VoiceDesign" : "CustomVoice"
            let model = root.appendingPathComponent("models/Qwen3-TTS-12Hz-1.7B-\(name)-hybrid-attn")
            let profile = Metal4SubmissionProfile(
                originUptime: ProcessInfo.processInfo.systemUptime, sampleFrames: false
            )
            profile.mark(.loadBegin)
            let opened = try await engine.ensureLoaded(
                modelID: name, modelDirectory: model, loadsCloneEncoders: false,
                hubCacheDirectory: cache, slidingWindow: nil, splitHalfRotary: false,
                mimiDecoderWeightPrecision: .derivedFP16Cache(
                    directoryURL: cache.appendingPathComponent("mimi", isDirectory: true)
                ), timing: profile
            )
            profile.mark(.loadEnd)
            XCTAssertEqual(opened, kind != .warm && kind != .resume)
            let result = try await engine.synthesizeSingle(.init(
                text: "One two three.", language: "english",
                mode: design ? .voiceDesign(voiceDescription: "A clear adult voice.") : .customVoice(speaker: "ryan"),
                maxNewTokens: 4, minimumFramesBeforeEOS: 4, streaming: true, firstChunkFrames: 4
            ), timing: profile, isCancelled: { false })
            XCTAssertEqual(result.codes.count, 4)
            XCTAssertFalse(result.audio.isEmpty)
            if let expected = controls[name] {
                XCTAssertEqual(result.codes, expected.codes)
                XCTAssertTrue(result.audio.map(\.bitPattern) == expected.audio.map(\.bitPattern))
                XCTAssertEqual(result.finishReason, expected.finishReason)
                XCTAssertEqual(result.prefillSeqLen, expected.prefillSeqLen)
            } else {
                controls[name] = result
            }
            let marks = try XCTUnwrap(profile.snapshot().startup)
            typealias Boundary = Metal4SubmissionProfile.Boundary
            func mark(_ phase: Boundary) throws -> Metal4SubmissionProfile.Startup {
                try XCTUnwrap(marks.first { $0.stage == phase })
            }
            func span(_ a: Boundary, _ b: Boundary) throws -> Double {
                try mark(b).offsetMS - mark(a).offsetMS
            }
            let stages = marks.map(\.stage)
            XCTAssertEqual(stages.contains(.tokenizerReused), kind == .reuse)
            XCTAssertEqual(stages.contains(.tokenizerOpened), kind == .reopen || kind == .first)
            XCTAssertEqual(stages.contains(.tokenizerBegin), opened)
            XCTAssertEqual(stages.contains(.resumeBegin), kind == .resume)
            XCTAssertEqual(stages.contains(.resumeEnd), kind == .resume)
            let start = try mark(.loadBegin).process
            let end = try mark(.firstCode)
            func delta(_ key: KeyPath<Metal4SubmissionProfile.Faults, Int32>) -> Int? {
                guard let a = start?[keyPath: key], let b = end.process?[keyPath: key],
                      b >= a, a >= 0 else { return nil }
                return Int(b) - Int(a)
            }
            rows.append(try Row(
                mode: name, load: kind.rawValue, setupMS: span(.loadBegin, .loadEnd),
                tokenizerMS: opened ? span(.tokenizerBegin, .tokenizerEnd) : nil,
                firstCodeMS: end.offsetMS, wakeMS: kind == .resume ? span(.resumeBegin, .resumeEnd) : nil,
                faults: delta(\.faults), pageins: delta(\.pageins)
            ))
        }
        try await take(false, .first)
        try await take(false, .warm)
        let hibernated = await engine.hibernate()
        XCTAssertTrue(hibernated)
        try await take(false, .resume)
        try await take(true, .reopen)
        for turn in 0 ..< 4 {
            // Counterbalance a forced unload and an uninterrupted switch.
            for fresh in turn.isMultiple(of: 2) ? [true, false] : [false, true] {
                for design in [false, true] {
                    if fresh { await engine.unload() }
                    try await take(design, fresh ? .reopen : .reuse)
                }
            }
        }
        await engine.unload()
        XCTAssertEqual(rows.count, 20)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(rows).write(to: root.appendingPathComponent("transitions.json"), options: .atomic)
        try verifyTokenizerTables(
            cache: cache, source: root.appendingPathComponent("models/Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn")
        )
    }

    private func splitLegacyMerge(_ line: String) -> Bool {
        let fields = line.unicodeScalars.split(separator: " ", omittingEmptySubsequences: false)
        return fields.count == 2 && !fields[0].isEmpty && !fields[1].isEmpty
    }

    func testLegacyMergeValidationUsesOneScalarSpaceAndTwoNonemptyFields() {
        let pieces = ["", " ", "  ", "a b", "\0", "\t", "\n", "e\u{301}", "\u{301}", "\u{a0}", "界", "👩‍🔬", "#"]
        for left in pieces {
            for separator in pieces {
                for right in pieces {
                    let line = left + separator + right
                    XCTAssertEqual(Metal4TokenizerLoader.validLegacyMerge(line), splitLegacyMerge(line))
                }
            }
        }
        XCTAssertTrue(Metal4TokenizerLoader.validLegacyMerge("x \u{301}"))
        XCTAssertFalse(Metal4TokenizerLoader.validLegacyMerge("left  right"))
        XCTAssertFalse(Metal4TokenizerLoader.validLegacyMerge("a\u{a0}b"))
    }

    /// Swift string equality alone would miss a change in Unicode normalization.
    private func verifyVocabulary(_ model: [String: Any], source: Data) throws {
        let original = try XCTUnwrap(try JSONSerialization.jsonObject(with: source) as? [String: Int])
        let derived = try XCTUnwrap(model["vocab"] as? [String: Int])
        XCTAssertEqual(derived.count, original.count)
        XCTAssertTrue(original.allSatisfy { key, id in
            guard let index = derived.index(forKey: key) else { return false }
            let entry = derived[index]
            return entry.value == id && entry.key.utf8.elementsEqual(key.utf8)
        })
    }

    /// Replay both installed tables independently after measuring transitions.
    private func verifyTokenizerTables(cache: URL, source: URL) throws {
        let folder = cache.appendingPathComponent("metal4_tokenizers", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(files.count, 1)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        let model = try XCTUnwrap((json as? [String: Any])?["model"] as? [String: Any])
        try verifyVocabulary(model, source: Data(contentsOf: source.appendingPathComponent("vocab.json")))
        let expected = try String(contentsOf: source.appendingPathComponent("merges.txt"), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let lines = try XCTUnwrap(model["merges"] as? [String])
        XCTAssertGreaterThan(lines.count, 100_000)
        XCTAssertTrue(lines.elementsEqual(expected) { $0.utf8.elementsEqual($1.utf8) })
        XCTAssertTrue(lines.allSatisfy { Metal4TokenizerLoader.validLegacyMerge($0) == splitLegacyMerge($0) })
    }

    /// Opt-in Mac fixture. Compare completed speech from the public batch entry
    /// point with independent single requests using the same tokenizer and weights.
    func testMetal4BatchRowsWithLocalFixture() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires a fresh, lead-only local model fixture")
        }
        guard environment["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled() else {
            return XCTFail("Use the isolated fixture lane")
        }
        struct Plan: Decodable {
            struct Take: Decodable {
                let mode: String
                let speaker: String?
                let text: String
                let language: String
                let seed: UInt64
            }
            let screen: String
            let seedSet: Int
            let takes: [Take]
        }
        struct Fingerprint: Codable, Equatable {
            let complete: Bool
            let finish: String
            let frames: Int
            let samples: Int
            let promptRows: Int
            let codes: Data
            let decoder: Data
            let entropy: Data
            let eos: Data

            init(_ result: Metal4Qwen3Synthesizer.SynthesisResult) {
                func digest<T: BitwiseCopyable>(_ values: [T]) -> Data {
                    var hash = SHA256()
                    values.withBufferPointer { buffer in
                        unsafe hash.update(bufferPointer: UnsafeRawBufferPointer(buffer))
                    }
                    return Data(hash.finalize())
                }
                finish = result.finishReason.rawValue
                let frames = result.codes.count
                let samples = result.audio.count
                self.frames = frames
                self.samples = samples
                promptRows = result.prefillSeqLen
                complete = result.finishReason == .endOfSequence && frames > 0 && result.prefillSeqLen > 0 &&
                    result.codes.allSatisfy { $0.count == 16 } &&
                    result.entropies.count == frames + 1 && result.entropies.allSatisfy(\.isFinite) &&
                    result.eosProbabilities.count == frames + 1 &&
                    result.eosProbabilities.allSatisfy { $0.isFinite && (0 ... 1).contains($0) } &&
                    samples == result.decodedSampleCount && samples > 0 &&
                    result.sampleRate == 24_000 && result.audio.allSatisfy(\.isFinite)
                codes = digest(result.codes.flatMap { $0 })
                decoder = digest(result.audio)
                entropy = digest(result.entropies)
                eos = digest(result.eosProbabilities)
            }
        }
        struct Result: Encodable {
            let fixtureSHA256: Data
            let indices: [Int]
            let previewMS: Double
            let leadMS: Double
            let totalMS: Double
            let order: [Int]
            let batch: [Fingerprint]
            let single: [Fingerprint]
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let raw = try Data(contentsOf: root.appendingPathComponent("plan.json"))
        let digest = Data(SHA256.hash(data: raw))
        let plan = try JSONDecoder().decode(Plan.self, from: raw)
        let custom = plan.takes.indices.filter { plan.takes[$0].mode == "custom" }
        let groups = Dictionary(grouping: custom) { plan.takes[$0].speaker ?? "" }
        guard plan.screen == "metal4-parity-single-ends", plan.seedSet == 40,
              plan.takes.count == 144, custom.count == 120, groups[""] == nil,
              groups.values.allSatisfy({ $0.count.isMultiple(of: 4) }) else {
            return XCTFail("Expected the full seed-40 plan with complete four-row groups")
        }
        let cache = root.appendingPathComponent("batch-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        let engine = Metal4SpeechEngineActor()
        let model = root.appendingPathComponent("models/Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn")
        _ = try await engine.ensureLoaded(
            modelID: "CustomVoice", modelDirectory: model, loadsCloneEncoders: false,
            hubCacheDirectory: cache, slidingWindow: nil, splitHalfRotary: false,
            mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: cache.appendingPathComponent("mimi"))
        )
        var rows: [Result] = []
        for speaker in groups.keys.sorted() {
            let indices = try XCTUnwrap(groups[speaker])
            for offset in stride(from: 0, to: indices.count, by: 4) {
                let ids = Array(indices[offset ..< (offset + 4)])
                let requests = ids.map { index in
                    let take = plan.takes[index]
                    return Metal4Qwen3Synthesizer.SynthesisRequest(
                        text: take.text, language: take.language, mode: .customVoice(speaker: speaker),
                        talkerSampling: .init(repetitionPenalty: 1.05, seed: take.seed),
                        subtalkerSampling: .init(seed: take.seed &+ 0x9E37_79B9_7F4A_7C15), streaming: true
                    )
                }
                var single: [Fingerprint] = []
                for request in requests {
                    let output = try await engine.synthesizeSingle(request, isCancelled: { false })
                    single.append(Fingerprint(output))
                }
                let marks = Mutex<(preview: Double?, lead: Double?, order: [Int])>((nil, nil, []))
                let start = ProcessInfo.processInfo.systemUptime
                let results = try await engine.synthesizeBatch(
                    requests, batchSize: 4,
                    onSegment0AudioChunk: { chunk in
                        guard !chunk.isEmpty else { return }
                        marks.withLock { if $0.preview == nil { $0.preview = ProcessInfo.processInfo.systemUptime } }
                    },
                    onSegmentCompleted: { index, _ in
                        marks.withLock {
                            if index == 0 { $0.lead = ProcessInfo.processInfo.systemUptime }
                            $0.order.append(index)
                        }
                    },
                    isCancelled: { false }
                )
                let end = ProcessInfo.processInfo.systemUptime
                let (first, lead, order) = marks.withLock { ($0.preview, $0.lead, $0.order) }
                let preview = try XCTUnwrap(first)
                let finished = try XCTUnwrap(lead)
                let batch = results.map(Fingerprint.init)
                rows.append(Result(
                    fixtureSHA256: digest, indices: ids, previewMS: (preview - start) * 1_000,
                    leadMS: (finished - start) * 1_000, totalMS: (end - start) * 1_000,
                    order: order, batch: batch, single: single
                ))
                try JSONEncoder().encode(rows).write(to: root.appendingPathComponent("batch-rows.json"), options: .atomic)
                XCTAssertEqual(order.sorted(), [0, 1, 2, 3])
                XCTAssertTrue(start < preview && preview <= finished && finished <= end)
                XCTAssertEqual(batch.count, 4)
                XCTAssertTrue(single.allSatisfy(\.complete))
                XCTAssertTrue(batch.allSatisfy(\.complete))
                XCTAssertEqual(batch, single, "Different codes, sampling diagnostics or PCM in group \(rows.count)")
            }
        }
        XCTAssertEqual(rows.count, 30)
    }

    func testMetal4TokenizerLoaderSynthesizesCacheWithoutTouchingModelDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4TokenizerTest-\(UUID().uuidString)", isDirectory: true)
        let modelDir = root.appendingPathComponent("model", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let vocabJSON = #"""
        {"h":0,"e":1,"l":2,"o":3,"he":4,"ll":5,"hel":6,"hell":7,"hello":8,"<|im_start|>":9,
         "e\u0301":10,"\u754c":11,"\ud83d\ude03":12,"a\"b":13,"c\\d":14}
        """#
        let mergesTxt = "#version: 0.2\nh e\nl l\nhe ll\nhell o\n"
        let configJSON = """
        {"tokenizer_class":"Qwen2Tokenizer","added_tokens_decoder":{"9":{"content":"<|im_start|>","special":true}}}
        """
        try Data(vocabJSON.utf8).write(to: modelDir.appendingPathComponent("vocab.json"))
        try Data(mergesTxt.utf8).write(to: modelDir.appendingPathComponent("merges.txt"))
        try Data(configJSON.utf8).write(to: modelDir.appendingPathComponent("tokenizer_config.json"))

        let beforeFiles = Set(try FileManager.default.contentsOfDirectory(atPath: modelDir.path))
        let tokenizer = try await Metal4TokenizerLoader.load(
            fromModelDirectory: modelDir,
            cacheDirectory: cacheDir
        )
        let afterFiles = Set(try FileManager.default.contentsOfDirectory(atPath: modelDir.path))
        XCTAssertEqual(beforeFiles, afterFiles, "Verified model directory must remain untouched")
        XCTAssertFalse(tokenizer.reused)
        let shared = try await Metal4TokenizerLoader.load(
            fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: tokenizer
        )
        XCTAssertTrue(shared.reused)
        for text in ["hello", "hel lo", "hello\nhello", "hello!"] {
            XCTAssertEqual(shared.encode(text: text), tokenizer.encode(text: text))
        }

        let cachedFiles = try FileManager.default.contentsOfDirectory(
            atPath: cacheDir.appendingPathComponent("metal4_tokenizers").path
        )
        let cachedName = try XCTUnwrap(cachedFiles.first { $0.hasSuffix(".json") })
        let cached = cacheDir.appendingPathComponent("metal4_tokenizers").appendingPathComponent(cachedName)
        let checksum = cached.deletingPathExtension().appendingPathExtension("sha256")
        let original = try Data(contentsOf: cached)
        func canonical(_ bytes: Data) throws -> Data {
            try JSONSerialization.data(
                withJSONObject: JSONSerialization.jsonObject(with: bytes), options: .sortedKeys
            )
        }
        XCTAssertEqual(try Data(contentsOf: checksum), Data(SHA256.hash(data: original)))
        var invalidObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: original) as? [String: Any])
        var model = try XCTUnwrap(invalidObject["model"] as? [String: Any])
        XCTAssertEqual(model["merges"] as? [String], ["h e", "l l", "he ll", "hell o"])
        try verifyVocabulary(model, source: Data(vocabJSON.utf8))
        XCTAssertTrue(model["unk_token"] is NSNull)
        XCTAssertTrue(invalidObject["normalizer"] is NSNull)
        let split = try XCTUnwrap(invalidObject["pre_tokenizer"] as? [String: Any])
        let steps = try XCTUnwrap(split["pretokenizers"] as? [[String: Any]])
        XCTAssertEqual(steps.compactMap { $0["type"] as? String }, ["Split", "ByteLevel"])
        XCTAssertEqual(steps.last?["add_prefix_space"] as? Bool, false)
        XCTAssertEqual(steps.last?["use_regex"] as? Bool, false)
        XCTAssertEqual(tokenizer.encode(text: "<|im_start|>hello"), [9, 8])

        // Even a valid cache with a matching sidecar must match the live
        // byte identity. An older v1 writer may use a different key order.
        var alternate = original
        alternate.append(0x0a)
        try alternate.write(to: cached, options: .atomic)
        try Data(SHA256.hash(data: alternate)).write(to: checksum, options: .atomic)
        let reopened = try await Metal4TokenizerLoader.load(
            fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: tokenizer
        )
        XCTAssertFalse(reopened.reused)
        XCTAssertEqual(reopened.encode(text: "hello"), [8])
        XCTAssertEqual(try Data(contentsOf: cached), alternate)
        model["merges"] = [["single"]]
        invalidObject["model"] = model
        let invalidPair = try JSONSerialization.data(withJSONObject: invalidObject)
        model["merges"] = ["h  e"]
        invalidObject["model"] = model
        let invalidLine = try JSONSerialization.data(withJSONObject: invalidObject)
        for damage in [Data(original.prefix(70)), Data("{}".utf8), Data("unparseable".utf8), invalidPair, invalidLine] {
            try damage.write(to: cached, options: .atomic)
            if damage.count != 70 {
                // Simulate a prior producer with a good digest but invalid data.
                try Data(SHA256.hash(data: damage)).write(to: checksum, options: .atomic)
            }
            let repaired = try await Metal4TokenizerLoader.load(
                fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: tokenizer
            )
            XCTAssertFalse(repaired.reused)
            XCTAssertEqual(repaired.encode(text: "hello"), [8])
            let regenerated = try Data(contentsOf: cached)
            XCTAssertEqual(try canonical(regenerated), try canonical(original))
            XCTAssertEqual(try Data(contentsOf: checksum), Data(SHA256.hash(data: regenerated)))
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: modelDir.path)), beforeFiles)
        }
        let repairedBytes = try Data(contentsOf: cached)
        let changedConfig = modelDir.appendingPathComponent("tokenizer_config.json")
        try Data((configJSON + " ").utf8).write(to: changedConfig, options: .atomic)
        let reset = try await Metal4TokenizerLoader.load(
            fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: tokenizer
        )
        XCTAssertFalse(reset.reused)
        XCTAssertEqual(reset.encode(text: "hello"), tokenizer.encode(text: "hello"))
        // Populate both source entries with byte-identical valid v1 files.
        // The original adapter must still miss on source identity alone.
        let otherFiles = try FileManager.default.contentsOfDirectory(
            at: cached.deletingLastPathComponent(), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" && $0.lastPathComponent != cachedName }
        XCTAssertEqual(otherFiles.count, 1)
        let changedCache = try XCTUnwrap(otherFiles.first)
        XCTAssertEqual(try canonical(Data(contentsOf: changedCache)), try canonical(original))
        try original.write(to: changedCache, options: .atomic)
        try Data(SHA256.hash(data: original)).write(
            to: changedCache.deletingPathExtension().appendingPathExtension("sha256"), options: .atomic
        )
        let repopulated = try await Metal4TokenizerLoader.load(
            fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: tokenizer
        )
        XCTAssertFalse(repopulated.reused)
        let matching = try await Metal4TokenizerLoader.load(
            fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: repopulated
        )
        XCTAssertTrue(matching.reused)

        let direct = modelDir.appendingPathComponent("tokenizer.json")
        try original.write(to: direct)
        let supplied = try await Metal4TokenizerLoader.load(
            fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: tokenizer
        )
        XCTAssertFalse(supplied.reused)
        XCTAssertEqual(supplied.encode(text: "hello"), [8])
        let invalid = invalidPair
        try invalid.write(to: direct)
        do {
            _ = try await Metal4TokenizerLoader.load(
                fromModelDirectory: modelDir, cacheDirectory: cacheDir, reusing: tokenizer
            )
            XCTFail("A model-supplied tokenizer cannot fall back to the cache")
        } catch {
            XCTAssertEqual(try Data(contentsOf: direct), invalid)
            XCTAssertEqual(try Data(contentsOf: cached), repairedBytes)
        }

        let encoded = tokenizer.encode(text: "hello")
        XCTAssertEqual(encoded, [8])
    }

    func testMetal4TokenizerRejectsInvalidVocabularyBeforeCachePublication() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        try Data(#"{"tokenizer_class":"Qwen2Tokenizer"}"#.utf8)
            .write(to: root.appendingPathComponent("tokenizer_config.json"))
        try Data("a b\n".utf8).write(to: root.appendingPathComponent("merges.txt"))
        for input in [#"{"a":"1"}"#, #"{"a":true}"#, #"{"a":0.5}"#, #"{"a":null}"#, "[]", "{"] {
            try Data(input.utf8).write(to: root.appendingPathComponent("vocab.json"))
            do {
                _ = try await Metal4TokenizerLoader.load(fromModelDirectory: root, cacheDirectory: cache)
                XCTFail("A malformed vocabulary must not be loaded")
            } catch MLXTTSEngineError.modelUnavailable {
                let folder = cache.appendingPathComponent("metal4_tokenizers")
                XCTAssertTrue(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
            }
        }
    }

    func testMetal4TokenizerSnapshotSurvivesAConcurrentCacheReplacement() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("tokenizer.json")
        let config = root.appendingPathComponent("tokenizer_config.json")
        let original = Data("original".utf8)
        let digest = Data(SHA256.hash(data: original))
        try original.write(to: file)
        try Data("first".utf8).write(to: config)
        let scratch = try Metal4TokenizerLoader.withVerifiedSnapshot(
            file: file, checksum: digest, config: Data(contentsOf: config)
        ) { copiedFile, copiedConfig in
            try Data("other".utf8).write(to: file, options: .atomic)
            try Data("second".utf8).write(to: config, options: .atomic)
            XCTAssertEqual(try Data(contentsOf: copiedFile), original)
            XCTAssertEqual(try Data(contentsOf: copiedConfig), Data("first".utf8))
            return copiedFile.deletingLastPathComponent()
        }
        XCTAssertFalse(fm.fileExists(atPath: scratch.path))
        XCTAssertThrowsError(try Metal4TokenizerLoader.withVerifiedSnapshot(
            file: file, checksum: digest, config: Data(contentsOf: config)
        ) { _, _ in XCTFail("Changed bytes must not be parsed under a prior digest") })
    }

    func testMetal4GenerationBridgeValidatesCloneCapabilityAndCodecBudget() throws {
        let registry = try ContractBackedModelRegistry(manifestURL: contractURL)
        let customOnlyCaps = try XCTUnwrap(
            registry.models.first { $0.mode == .custom }?.qwen3Capabilities
        )
        let cloneReq = GenerationRequest(
            mode: .clone,
            modelID: "custom",
            text: "Hello.",
            outputPath: "/tmp/out.wav",
            shouldStream: false,
            payload: .clone(reference: CloneReference(audioPath: "/tmp/ref.wav", transcript: nil, preparedVoiceID: nil))
        )
        XCTAssertThrowsError(
            try Metal4GenerationBridge.validateCloneConditioningCapability(
                for: cloneReq,
                capabilities: customOnlyCaps
            )
        ) { error in
            XCTAssertTrue(error is Qwen3TTSRuntimeProfileError)
        }

        // CORE-19 budget check: extreme English script exceeds default single-take cap.
        let hugeText = String(repeating: "word ", count: 2_500)
        XCTAssertTrue(
            SingleTakeCodecBudget.certainlyExceeds(
                text: hugeText,
                maximumCodecTokens: 4_096
            )
        )
    }

    func testHibernatedEngineSkipsRedundantBackgroundReleaseTimeAndResetsOnReload() async throws {
        let mock = BatchHibernatingMockEngine(supportsFastHibernation: true)
        let backend = AnyTTSEngineBackend(
            engine: mock,
            supportsSavedVoiceMutation: true,
            supportsModelManagementMutation: true,
            supportedModes: [.custom, .design, .clone],
            voiceCloningConsent: { VoiceCloningConsentPolicy(isConsentRecorded: true) }
        )
        let store = TTSEngineStore(backend: backend)

        XCTAssertFalse(store.isModelHibernated)
        XCTAssertTrue(
            store.hasInFlightPreparationOrLoadedModel,
            "Awake loaded model needs a background release grant"
        )

        await store.hibernateModel(reason: "background")
        XCTAssertTrue(store.isModelHibernated)
        XCTAssertFalse(
            store.hasInFlightPreparationOrLoadedModel,
            "Already-hibernated Metal 4 model must not request redundant UIBackgroundTasks (B-01)"
        )

        try await store.loadModel(id: "custom")
        XCTAssertFalse(store.isModelHibernated)
        XCTAssertTrue(
            store.hasInFlightPreparationOrLoadedModel,
            "Woken/reloaded model must request background release time again"
        )
    }

    func testMetal4PrepareItemPopulatesAllReceiptFieldsAndPreservesEOSSuppressionFloor() async throws {
        let registry = try ContractBackedModelRegistry(manifestURL: contractURL)
        let customModel = try XCTUnwrap(registry.models.first { $0.mode == .custom })
        let descriptor = ModelAssetDescriptor(
            model: customModel,
            version: customModel.artifactVersion,
            artifacts: []
        )
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4PrepareReceipt-\(UUID().uuidString)", isDirectory: true)
        let modelDir = root.appendingPathComponent("model", isDirectory: true)
        let normDir = root.appendingPathComponent("norm", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: normDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configJSON = #"{"quantization":{"bits":4,"group_size":64}}"#
        try Data(configJSON.utf8).write(to: modelDir.appendingPathComponent("config.json"))
        let expectedTokenizerSHA = String(repeating: "a", count: 64)
        let manifest = ModelAssetIntegrityManifest(
            repo: customModel.huggingFaceRepo,
            revision: customModel.huggingFaceRevision ?? String(repeating: "b", count: 40),
            targetFolder: customModel.folder,
            createdAtUTC: "2026-12-10T00:00:00Z",
            files: [
                ModelAssetIntegrityManifest.FileEntry(
                    path: "speech_tokenizer/model.safetensors",
                    size: 128,
                    sha256: expectedTokenizerSHA
                ),
            ]
        )
        let manifestData = try JSONEncoder().encode(manifest)
        try manifestData.write(
            to: modelDir.appendingPathComponent(ModelAssetIntegrityManifest.filename)
        )

        let request = GenerationRequest(
            mode: .custom,
            modelID: descriptor.id,
            text: "Hello from Vocello four.",
            outputPath: root.appendingPathComponent("out.wav").path,
            shouldStream: true,
            languageHint: "english",
            payload: .custom(speakerID: "serena", deliveryStyle: "Warm and calm."),
            generationID: UUID(),
            seed: 12345
        )
        let actor = Metal4SpeechEngineActor()
        let audioPrep = NativeAudioPreparationService()
        let baseSampling = Qwen3TalkerSamplingOverride.samplingConfiguration(for: request)

        // B-03: eosSuppressionFrames = 0 must NEVER drop minimumFramesBeforeEOS below 2.
        let zeroSuppressSampling = VocelloQwen3SamplingConfiguration(
            algorithmVersion: baseSampling.algorithmVersion,
            effectiveSeed: baseSampling.effectiveSeed,
            talker: baseSampling.talker,
            subtalker: baseSampling.subtalker,
            repetitionPenalty: baseSampling.repetitionPenalty,
            maxNewTokens: baseSampling.maxNewTokens,
            eosSuppressionFrames: 0,
            referenceParity: baseSampling.referenceParity
        )
        let zeroItem = try await Metal4GenerationBridge.prepareItem(
            request: request,
            modelDescriptor: descriptor,
            modelDirectory: modelDir,
            actor: actor,
            audioPreparationService: audioPrep,
            normalizedCloneReferenceDirectory: normDir,
            voicesDirectory: nil,
            speakerNativeLanguages: ["serena": "english"],
            samplingConfiguration: zeroSuppressSampling,
            parityOptions: .production,
            warmState: .warm,
            operationGeneration: 7,
            loadCapabilityProfile: .customOnly,
            retryAttempt: 1,
            streamingOverride: false
        )
        XCTAssertEqual(zeroItem.synthesisRequest.minimumFramesBeforeEOS, 2)
        XCTAssertEqual(zeroItem.synthesisRequest.eosSuppressionFrames, 0)
        XCTAssertFalse(zeroItem.synthesisRequest.streaming, "S-02: streamingOverride must control synthesis streaming")
        XCTAssertTrue(Metal4GenerationBridge.retainsSingleTakeAudio(for: zeroItem.synthesisRequest))

        // B-04: verify all populated GenerationRequestReceipt provenance fields.
        let receipt = zeroItem.requestReceipt
        XCTAssertEqual(receipt.conditioningMode, "custom_voice")
        XCTAssertEqual(receipt.finalModelLanguage, "english")
        XCTAssertEqual(receipt.samplingEOSSuppressionFrames, 0)
        XCTAssertEqual(receipt.retryAttempt, 1)
        XCTAssertEqual(receipt.operationGeneration, 7)
        XCTAssertNotNil(receipt.samplingPolicy)
        XCTAssertEqual(receipt.samplingPolicy?.effectiveSeed, 12345)
        XCTAssertEqual(receipt.modelRuntimeIdentity?.resolvedModelID, descriptor.id)
        XCTAssertEqual(receipt.modelRuntimeIdentity?.quantization, "hybrid")
        XCTAssertNil(
            zeroItem.telemetry.resolvedPromptAssemblyDigest,
            "resolvedPromptAssemblyDigest stays nil when telemetryRecorder is nil"
        )

        // Verify prepareItem computes request-level resolvedPromptAssemblyDigest when a recorder is present,
        // matching GenerationSemantics.promptAssemblyDigest and keeping Auto vs pinned English identical.
        let recorder = NativeTelemetryRecorder(clock: NativeTelemetryClock())
        let recordedItem = try await Metal4GenerationBridge.prepareItem(
            request: request,
            modelDescriptor: descriptor,
            modelDirectory: modelDir,
            actor: actor,
            audioPreparationService: audioPrep,
            normalizedCloneReferenceDirectory: normDir,
            voicesDirectory: nil,
            speakerNativeLanguages: ["serena": "english"],
            samplingConfiguration: zeroSuppressSampling,
            parityOptions: .production,
            warmState: .warm,
            operationGeneration: 7,
            loadCapabilityProfile: .customOnly,
            retryAttempt: 0,
            telemetryRecorder: recorder,
            streamingOverride: false
        )
        let autoRequest = GenerationRequest(
            modelID: descriptor.id,
            text: request.text,
            outputPath: request.outputPath,
            shouldStream: true,
            languageHint: "auto",
            payload: request.payload,
            generationID: UUID(),
            seed: 12345
        )
        let autoItem = try await Metal4GenerationBridge.prepareItem(
            request: autoRequest,
            modelDescriptor: descriptor,
            modelDirectory: modelDir,
            actor: actor,
            audioPreparationService: audioPrep,
            normalizedCloneReferenceDirectory: normDir,
            voicesDirectory: nil,
            speakerNativeLanguages: ["serena": "english"],
            samplingConfiguration: zeroSuppressSampling,
            parityOptions: .production,
            warmState: .warm,
            operationGeneration: 7,
            loadCapabilityProfile: .customOnly,
            retryAttempt: 0,
            telemetryRecorder: recorder,
            streamingOverride: false
        )
        let capabilities = try XCTUnwrap(descriptor.model.qwen3Capabilities)
        let expectedPromptDigest = GenerationSemantics.promptAssemblyDigest(
            GenerationSemantics.qwen3PromptAssembly(
                for: request,
                capabilities: capabilities
            )
        )
        XCTAssertNotNil(expectedPromptDigest)
        XCTAssertEqual(recordedItem.telemetry.resolvedPromptAssemblyDigest, expectedPromptDigest)
        XCTAssertEqual(
            autoItem.telemetry.resolvedPromptAssemblyDigest,
            expectedPromptDigest,
            "Auto English must match pinned English prompt assembly digest"
        )
        let receiptFlags = Metal4GenerationBridge.makeRequestReceiptStringFlags(from: recordedItem.requestReceipt)
        XCTAssertEqual(receiptFlags["request_receipt_conditioning_mode"], "custom_voice")
        XCTAssertEqual(receiptFlags["request_receipt_final_model_language"], "english")
        XCTAssertEqual(receiptFlags["request_receipt_schema_version"], String(recordedItem.requestReceipt.schemaVersion))
        XCTAssertEqual(receiptFlags["delivery_instruction_digest"], recordedItem.requestReceipt.instructionDigest)

        let chunkEntry = Metal4GenerationBridge.makeChunkTelemetry(
            chunkIndex: 3,
            clock: recorder.clock
        )
        XCTAssertEqual(chunkEntry.chunkIndex, 3)
        XCTAssertGreaterThanOrEqual(chunkEntry.arrivalMS, 0)
        XCTAssertNotNil(chunkEntry.arrivalNS)
        XCTAssertNil(chunkEntry.talkerForwardMS)
        XCTAssertNil(chunkEntry.audioDecoderMS)
        let encodedChunk = try JSONEncoder().encode(chunkEntry)
        XCTAssertEqual(try JSONDecoder().decode(GenerationChunkTelemetry.self, from: encodedChunk), chunkEntry)
        XCTAssertFalse(String(decoding: encodedChunk, as: UTF8.self).contains("codePredictorMS"))
        XCTAssertEqual(receipt.modelRuntimeIdentity?.speechTokenizerDigest, expectedTokenizerSHA)
        XCTAssertEqual(receipt.modelRuntimeIdentity?.nativeLoadCapabilityProfile, NativeLoadCapabilityProfile.customOnly.rawValue)
        XCTAssertNotNil(receipt.modelRuntimeIdentity?.integrityManifestDigest)

        // B-03: positive eosSuppressionFrames plumbs watch-and-hold window while keeping floor at 2.
        let holdSampling = VocelloQwen3SamplingConfiguration(
            algorithmVersion: baseSampling.algorithmVersion,
            effectiveSeed: baseSampling.effectiveSeed,
            talker: baseSampling.talker,
            subtalker: baseSampling.subtalker,
            repetitionPenalty: baseSampling.repetitionPenalty,
            maxNewTokens: baseSampling.maxNewTokens,
            eosSuppressionFrames: 5,
            referenceParity: baseSampling.referenceParity
        )
        let holdItem = try await Metal4GenerationBridge.prepareItem(
            request: request,
            modelDescriptor: descriptor,
            modelDirectory: modelDir,
            actor: actor,
            audioPreparationService: audioPrep,
            normalizedCloneReferenceDirectory: normDir,
            voicesDirectory: nil,
            speakerNativeLanguages: ["serena": "english"],
            samplingConfiguration: holdSampling,
            parityOptions: .production,
            warmState: .cold,
            operationGeneration: 8
        )
        XCTAssertEqual(holdItem.synthesisRequest.minimumFramesBeforeEOS, 2)
        XCTAssertTrue(holdItem.synthesisRequest.streaming)
        XCTAssertNotNil(holdItem.markingConfiguration)
        XCTAssertFalse(holdItem.synthesisRequest.applyWatermark)
        XCTAssertFalse(Metal4GenerationBridge.retainsSingleTakeAudio(for: holdItem.synthesisRequest))
        let internalMark = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: holdItem.synthesisRequest.text, mode: holdItem.synthesisRequest.mode,
            streaming: true, applyWatermark: true
        )
        XCTAssertTrue(Metal4GenerationBridge.retainsSingleTakeAudio(for: internalMark))
        XCTAssertEqual(holdItem.synthesisRequest.eosSuppressionFrames, 5)
        XCTAssertEqual(holdItem.requestReceipt.samplingEOSSuppressionFrames, 5)
    }

    private actor SpyAudioPreparationService: AudioPreparationService {
        private(set) var callCount = 0
        private let afterNormalization: @Sendable () -> Void

        init(afterNormalization: @escaping @Sendable () -> Void = {}) {
            self.afterNormalization = afterNormalization
        }

        func normalizeAudio(_ request: AudioPreparationRequest) async throws -> AudioNormalizationResult {
            callCount += 1
            afterNormalization()
            return AudioNormalizationResult(
                sourcePath: request.inputURL.path,
                normalizedPath: request.inputURL.path,
                sampleRate: 24_000,
                channelCount: 1,
                frameCount: 24_000,
                durationSeconds: 1.0,
                byteSize: 48_044,
                wasAlreadyCanonical: true,
                fingerprint: "spy-fp"
            )
        }
    }

    /// Runs `operation` inside a task that is GUARANTEED already cancelled before
    /// `operation` begins, avoiding any scheduling race between Task start and `.cancel()`.
    private func runInsideAlreadyCancelledTask<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let task = Task<T, Error> {
            for await _ in stream {}
            return try await operation()
        }
        task.cancel()
        continuation.finish()
        return try await task.value
    }

    func testMetal4SpeechEngineActorChecksCancellationBeforeGPUDispatchAndCachesLookup() async throws {
        let actor = Metal4SpeechEngineActor()
        let missing = await actor.cachedClonePrompt(for: "nonexistent-digest")
        XCTAssertNil(missing)

        // S-05 / Should-Fix #6 & #9: deterministically pre-cancelled tasks must throw
        // CancellationError before touching weights or waking a hibernated synthesizer.
        do {
            _ = try await runInsideAlreadyCancelledTask {
                try await actor.extractClonePrompt(
                    referenceAudio24kHz: [0.1, 0.2, 0.3],
                    refText: "hello",
                    iclMode: true,
                    conditioningDigest: "cancel-digest",
                    trimAndFadeEdges: true,
                    trailingSilenceSamples: 0
                )
            }
            XCTFail("Expected CancellationError when task is cancelled before extractClonePrompt")
        } catch is CancellationError {
            // Expected
        }

        do {
            _ = try await runInsideAlreadyCancelledTask {
                try await actor.markPCM(
                    [0.1, 0.2],
                    weightsURL: URL(fileURLWithPath: "/nonexistent/audioseal.safetensors")
                )
            }
            XCTFail("Expected CancellationError when task is cancelled before markPCM")
        } catch is CancellationError {
            // Expected
        }

        let dummySynthReq = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "hi",
            language: "english",
            mode: .customVoice(speaker: "serena", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 4,
            minimumFramesBeforeEOS: 2,
            streaming: false,
            applyWatermark: false
        )
        do {
            _ = try await actor.synthesizeSingle(dummySynthReq, isCancelled: { true })
            XCTFail("Expected CancellationError when isCancelled() is true before synthesizeSingle")
        } catch is CancellationError {
            // Expected
        }
        do {
            _ = try await actor.synthesizeBatch([dummySynthReq], batchSize: 2, isCancelled: { true })
            XCTFail("Expected CancellationError when isCancelled() is true before synthesizeBatch")
        } catch is CancellationError {
            // Expected
        }
    }

    func testProactiveRevocationSurvivesNormalizationAndIsCheckedOnTheMetalActor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("synthetic.wav")
        try AtomicPCM16WAVWriter.write(
            pcmSamples: Array(repeating: 100, count: 24_000), sampleRate: 24_000, outputURL: audio
        )
        let admission = ProactiveModelAdmission()
        let spy = SpyAudioPreparationService { admission.cancel() }
        let actor = Metal4SpeechEngineActor()
        do {
            _ = try await Metal4GenerationBridge.primeCloneReference(
                modelID: "pro_clone", reference: CloneReference(audioPath: audio.path, transcript: nil),
                actor: actor, audioPreparationService: spy, normalizedCloneReferenceDirectory: directory,
                voicesDirectory: nil, parityOptions: .production, skipOneOffValidation: true, admission: admission
            )
            XCTFail("Revocation during normalization must stop priming")
        } catch is CancellationError {}
        let calls = await spy.callCount
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(Task.isCancelled)
        do {
            _ = try await actor.extractClonePrompt(
                referenceAudio24kHz: [0.1], refText: nil, iclMode: false,
                conditioningDigest: "blocked", trimAndFadeEdges: false,
                trailingSilenceSamples: 0, admission: admission
            )
            XCTFail("The actor must check admission before touching the model")
        } catch is CancellationError {}
        do {
            _ = try await actor.ensureLoaded(
                modelID: "pro_clone", modelDirectory: directory, loadsCloneEncoders: true,
                hubCacheDirectory: directory, slidingWindow: nil, splitHalfRotary: true, admission: admission
            )
            XCTFail("Revocation must also cover model admission")
        } catch is CancellationError {}
        XCTAssertNoThrow(try ProactiveModelAdmission().check())
        XCTAssertThrowsError(try admission.check())
    }

    func testPromptReadinessRequiresExactEntryAndEpochWithoutPromotingIt() {
        func makeEntry(_ digest: String) -> Metal4SpeechEngineActor.CachedClonePromptEntry {
            .init(
                identity: .init(conditioningDigest: digest, epoch: 2),
                prompt: .init(speakerEmbedding: [1], iclMode: false),
                referenceAudioDigest: nil, normalizedReferenceAudioDigest: nil
            )
        }
        var cache = Metal4SpeechEngineActor.ClonePromptCache(capacity: 2)
        let a = makeEntry("a")
        let b = makeEntry("b")
        cache.store(a)
        cache.store(b)
        XCTAssertFalse(cache.contains(a.identity, epoch: 3))
        XCTAssertTrue(cache.contains(a.identity, epoch: 2))
        cache.store(makeEntry("c"))
        XCTAssertFalse(cache.contains(a.identity, epoch: 2))
        XCTAssertEqual(cache.use("b")?.identity, b.identity)
        cache.store(makeEntry("a"))
        XCTAssertTrue(cache.contains(b.identity, epoch: 2))
        XCTAssertFalse(cache.contains(a.identity, epoch: 2))
        cache.clear()
        XCTAssertFalse(cache.contains(b.identity, epoch: 2))
        XCTAssertNil(cache.use("b"))
    }

    func testMetal4PrimeCloneReferencePropagatesUnreadableSidecarTranscriptError() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4Sidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Write a valid 24 kHz canonical WAV and a corrupt (non-UTF-8) sibling .txt sidecar.
        let audioURL = root.appendingPathComponent("saved_voice.wav")
        let samples: [Int16] = (0 ..< 24_000).map { i in
            Int16((sin(2 * Double.pi * 220 * Double(i) / 24_000) * 6_000).rounded())
        }
        try AtomicPCM16WAVWriter.write(pcmSamples: samples, sampleRate: 24_000, outputURL: audioURL)
        let sidecarURL = root.appendingPathComponent("saved_voice.txt")
        try Data([0xFF, 0xFE, 0x80, 0x81]).write(to: sidecarURL)

        let ref = CloneReference(
            audioPath: audioURL.path,
            transcript: nil,
            preparedVoiceID: "saved_voice"
        )
        let actor = Metal4SpeechEngineActor()
        let spyPrep = SpyAudioPreparationService()
        do {
            _ = try await Metal4GenerationBridge.primeCloneReference(
                modelID: "pro_clone",
                reference: ref,
                actor: actor,
                audioPreparationService: spyPrep,
                normalizedCloneReferenceDirectory: root,
                voicesDirectory: root,
                parityOptions: .production,
                skipOneOffValidation: true
            )
            XCTFail("S-04: corrupt UTF-8 sidecar transcript must throw instead of silently falling back to x-vector")
        } catch let error as NSError {
            XCTAssertFalse(error is MLXTTSEngineError, "Must fail at sidecar read, not later at actor.extractClonePrompt")
            XCTAssertEqual(error.domain, NSCocoaErrorDomain)
            XCTAssertTrue(
                [
                    CocoaError.fileReadCorruptFile.rawValue,
                    CocoaError.fileReadInapplicableStringEncoding.rawValue,
                ].contains(error.code),
                "Unexpected CocoaError code \(error.code) for corrupt UTF-8 sidecar"
            )
            let calls = await spyPrep.callCount
            XCTAssertEqual(calls, 0, "Sidecar read failure must abort before calling normalizeAudio")
        }
    }

    func testRunawaySilenceTrackerCatchesThreeSecondTailForBatchNonStreamingSegments() {
        // S-03: verifies the exact RunawaySilenceTracker check applied to batch segments 1..<N.
        let sampleRate = 24_000
        let speech = [Int16](repeating: 4_000, count: sampleRate / 2)
        let shortSilence = [Int16](repeating: 0, count: sampleRate / 2)
        let longSilence = [Int16](repeating: 0, count: sampleRate * 3 + 1_000)

        var okTracker = RunawaySilenceTracker()
        XCTAssertNil(okTracker.observeChunk(speech + shortSilence, streaming: true, sampleRate: sampleRate))

        var runawayTracker = RunawaySilenceTracker()
        let rejection = runawayTracker.observeChunk(
            speech + longSilence,
            streaming: true,
            sampleRate: sampleRate
        )
        XCTAssertNotNil(rejection)
        XCTAssertEqual(rejection?.failureCode, .audioQualityRejected)
    }

    func testMetal4RuntimeLoadsAOTPrecompiledMetallibWithoutRawMetalSources() throws {
        let testBundle = Bundle(for: Self.self)
        let shaderBundleURL = try XCTUnwrap(
            testBundle.url(forResource: "VocelloMetal4Shaders", withExtension: "bundle"),
            "VocelloMetal4Shaders.bundle must be embedded in the Xcode build output."
        )
        let shaderBundle = try XCTUnwrap(Bundle(url: shaderBundleURL))
        let metallibURL = try XCTUnwrap(
            shaderBundle.url(forResource: "default", withExtension: "metallib"),
            "VocelloMetal4Shaders.bundle must ship AOT-compiled default.metallib."
        )
        let attrs = try FileManager.default.attributesOfItem(atPath: metallibURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(fileSize, 64_000, "Compiled default.metallib must be non-empty.")

        let enumerator = FileManager.default.enumerator(at: shaderBundleURL, includingPropertiesForKeys: nil)
        while let fileURL = enumerator?.nextObject() as? URL {
            XCTAssertNotEqual(
                fileURL.pathExtension.lowercased(),
                "metal",
                "Shipped VocelloMetal4Shaders.bundle must not contain raw .metal source files."
            )
        }

        try NativeHelperProcess.skipUnderThreadSanitizer()
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 GPU device unavailable in this environment.")
        }
        let runtime = try Metal4Runtime(device: device)
        XCTAssertEqual(runtime.shaderLibrarySource, .precompiledMetallib)
        let functions = Set(runtime.availableFunctionNames())
        // Verify AOT kernels from all 5 MSL 4.0 shader files are linked into default.metallib.
        let requiredKernels = [
            "vocello_page_checksum",                      // CorePrimitives.metal
            "vocello_audioseal_conv1d_f32_w16",           // AudioSealKernels.metal
            "vocello_mimi_rmsnorm_f32",                   // MimiKernels.metal
            "vocello_ecapa_asp_pool_f32",                 // SpeakerEncoderKernels.metal
            "vocello_talker_rmsnorm_f32",                 // TalkerKernels.metal
        ]
        for kernel in requiredKernels {
            XCTAssertTrue(functions.contains(kernel), "Missing AOT kernel \(kernel) in default.metallib")
            _ = try runtime.pipeline(named: kernel)
        }

        // Execute a real AOT kernel from the precompiled metallib to prove GPU dispatch works.
        let checksumPipe = try runtime.pipeline(named: "vocello_page_checksum")
        let inputValues: [UInt32] = [0x1122_3344, 0x5566_7788, 0x99AA_BBCC, 0x0102_0304]
        let expected = inputValues.reduce(UInt32(0), ^)
        XCTAssertNotEqual(expected, 0)
        let inputBuf = try runtime.makeSharedBuffer(copying: inputValues, label: "AOTTest.Input")
        let outBuf = try runtime.makeSharedBuffer(copying: [UInt32(0xDEAD_BEEF)], label: "AOTTest.Out")
        let countBuf = try runtime.makeConstantBuffer(UInt64(1), label: "AOTTest.Count")
        try runtime.submitAndWait(temporaryBuffers: [inputBuf, outBuf, countBuf]) { encoder, args in
            args.setAddress(inputBuf.gpuAddress, index: 0)
            args.setAddress(outBuf.gpuAddress, index: 1)
            args.setAddress(countBuf.gpuAddress, index: 2)
            encoder.setComputePipelineState(checksumPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )
        }
        let observed = unsafe outBuf.contents().load(as: UInt32.self)
        XCTAssertEqual(observed, expected)
    }

    func testMetal4RuntimeSignpostCorrelationUsesBenchNotesOrStableFallbacks() {
        let genID = UUID()
        let fallback = Metal4RuntimeSignposts.Correlation.current(
            generationID: genID,
            benchNotes: [:]
        )
        XCTAssertEqual(fallback.runID, "not-bench")
        XCTAssertEqual(fallback.generationID, genID.uuidString)
        XCTAssertEqual(fallback.takeIndex, "not-bench")
        XCTAssertEqual(fallback.cell, "not-bench")

        let bench = Metal4RuntimeSignposts.Correlation.current(
            generationID: genID,
            benchNotes: [
                "benchRunID": "ios-metal-profile-01",
                "benchTakeIndex": "2",
                "benchCell": "custom/speed/medium/warm#0",
            ]
        )
        XCTAssertEqual(bench.runID, "ios-metal-profile-01")
        XCTAssertEqual(bench.generationID, genID.uuidString)
        XCTAssertEqual(bench.takeIndex, "2")
        XCTAssertEqual(bench.cell, "custom/speed/medium/warm#0")
        XCTAssertEqual(
            bench.nativeCorrelation.message,
            "runID=ios-metal-profile-01 generationID=\(genID.uuidString) takeIndex=2 cell=custom/speed/medium/warm#0"
        )
    }

    func testMetal4PrepareItemHonorsResolvedGenerationIDWhenRequestGenerationIDIsNil() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4ResolvedGenID-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = try ContractBackedModelRegistry(manifestURL: contractURL)
        let model = try XCTUnwrap(registry.models.first { $0.mode == .custom })
        let descriptor = ModelAssetDescriptor(
            model: model,
            version: model.artifactVersion,
            artifacts: []
        )
        let request = GenerationRequest(
            mode: .custom,
            modelID: model.id,
            text: "Checking correlated generation ID.",
            outputPath: root.appendingPathComponent("out.wav").path,
            shouldStream: true,
            payload: .custom(speakerID: "serena", deliveryStyle: nil),
            generationID: nil,
            seed: 12345
        )
        let resolvedGenID = UUID()
        let actor = Metal4SpeechEngineActor()
        let item = try await Metal4GenerationBridge.prepareItem(
            request: request,
            resolvedGenerationID: resolvedGenID,
            modelDescriptor: descriptor,
            modelDirectory: root,
            actor: actor,
            audioPreparationService: SpyAudioPreparationService(),
            normalizedCloneReferenceDirectory: root,
            voicesDirectory: root,
            speakerNativeLanguages: [:],
            samplingConfiguration: Qwen3TalkerSamplingOverride.samplingConfiguration(for: request),
            parityOptions: .production,
            warmState: .warm,
            operationGeneration: 1
        )
        XCTAssertEqual(item.generationID, resolvedGenID)
        XCTAssertEqual(item.requestReceipt.generationID, resolvedGenID.uuidString)
    }

    func testMetal4CodecRoundTripAndReplayTraceValidationAndCancellation() async throws {
        let actor = Metal4SpeechEngineActor()

        // Invalid codecRoundTrip inputs fail closed before needing a loaded synthesizer.
        do {
            _ = try await actor.codecRoundTrip(samples: [])
            XCTFail("Expected empty samples rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.codecRoundTrip(samples: [0.1, 0.2], trailingSilenceSamples: -1)
            XCTFail("Expected negative trailing silence rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.codecRoundTrip(samples: [0.1, .nan])
            XCTFail("Expected non-finite sample rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.codecRoundTrip(samples: [0.1], trailingSilenceSamples: Int.max)
            XCTFail("Expected overflow rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.codecRoundTrip(samples: [0.1, 0.2], trailingSilenceSamples: 0)
            XCTFail("Expected noLoadedModel when unloaded")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .noLoadedModel)
        }

        // Invalid replayCodecTrace inputs fail closed instead of silently clamping.
        do {
            _ = try await actor.replayCodecTrace(frames: [], incrementalRanges: [])
            XCTFail("Expected empty frames rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.replayCodecTrace(frames: [[1, 2], [3]], incrementalRanges: [])
            XCTFail("Expected ragged frames rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.replayCodecTrace(
                frames: [[1, 2], [3, 4]],
                incrementalRanges: [StartupReliabilityCodecFrameRange(start: 0, endExclusive: 5)]
            )
            XCTFail("Expected out-of-bounds range rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.replayCodecTrace(
                frames: [[1, 2], [3, 4]],
                incrementalRanges: [StartupReliabilityCodecFrameRange(start: 2, endExclusive: 1)]
            )
            XCTFail("Expected inverted range rejection")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .invalidCodecRoundTripInput)
        }

        do {
            _ = try await actor.replayCodecTrace(
                frames: [[1, 2]],
                incrementalRanges: [StartupReliabilityCodecFrameRange(start: 0, endExclusive: 1)]
            )
            XCTFail("Expected noLoadedModel when unloaded")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .noLoadedModel)
        }

        // Pre-cancelled task throws CancellationError deterministically before checking model state.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.cancelAll()
            group.addTask {
                _ = try await actor.codecRoundTrip(samples: [0.1, 0.2])
            }
            do {
                try await group.next()
                XCTFail("Expected CancellationError")
            } catch is CancellationError {
                // Expected
            }
        }
    }

    func testBatchDestinationsRejectAliasesBeforeGeneration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        func request(_ url: URL, id: UUID? = UUID()) -> GenerationRequest {
            GenerationRequest(
                mode: .custom, modelID: "fixture", text: "Test", outputPath: url.path, shouldStream: false,
                payload: .custom(speakerID: "serena", deliveryStyle: nil), generationID: id
            )
        }
        let original = request(root.appendingPathComponent("a.wav"))
        XCTAssertNoThrow(try GenerationRequest.validateBatchDestinations([original, request(root.appendingPathComponent("b.wav"))]))
        XCTAssertThrowsError(try GenerationRequest.validateBatchDestinations([
            original, request(root.appendingPathComponent("b.wav"), id: original.generationID),
        ]))
        for alternate in [original, request(alias.appendingPathComponent("a.wav")), request(root.appendingPathComponent("A.wav"))] {
            XCTAssertThrowsError(try GenerationRequest.validateBatchDestinations([original, alternate]))
        }
    }

    func testAFatalSlotRetainsEarlierFailuresAndDefersUntouchedSiblings() throws {
        var failures: [Int: any Error] = [:]
        try Metal4GenerationBridge.recordSlotFailure(
            NativeRuntimeError.maximumTokenLimit(), at: 0, failures: &failures,
            runtimeFaulted: false, cancelled: false
        )
        do {
            try Metal4GenerationBridge.recordSlotFailure(
                TTSEngineError.generationFailed("runtime"), at: 1, failures: &failures,
                runtimeFaulted: true, cancelled: true
            )
            XCTFail("A simultaneous cancellation must not hide a poisoned runtime")
        } catch let batch as GenerationBatchFailure {
            XCTAssertEqual(batch.fatalIndex, 1)
            XCTAssertEqual(batch.primary as? TTSEngineError, .generationFailed("runtime"))
            XCTAssertEqual((0 ..< 3).map { batch.reason(at: $0, cancelled: false) }, [.failed, .failed, .superseded])
            XCTAssertEqual((0 ..< 3).map { batch.reason(at: $0, cancelled: true) }, [.failed, .failed, .cancelled])
        }
        XCTAssertThrowsError(try Metal4GenerationBridge.recordSlotFailure(
            Metal4Error.gpuExecutionTimeout(eventValue: 42), at: 2, failures: &failures,
            runtimeFaulted: false, cancelled: true
        )) { error in
            XCTAssertEqual((error as? GenerationBatchFailure)?.fatalIndex, 2)
        }
    }

    func testMetal4GenerationBridgeRunBatchIsolatesSlotMaxTokensAndPublishesSiblings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4RunBatchIsolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = try ContractBackedModelRegistry(manifestURL: contractURL)
        let descriptor = try XCTUnwrap(registry.models.first { $0.mode == .custom })
        let sampleRate = 24_000
        let tone: [Float] = (0 ..< 12_000).map { idx in
            Float(sin(2.0 * Double.pi * 240.0 * Double(idx) / Double(sampleRate)) * 0.25)
        }

        let diagnosticsRoot = DiagnosticAppSupportBox()
        diagnosticsRoot.url = root
        let observer = NativeTelemetryRecorder(clock: .init())
        let engine = try memoryEventEngine(root: root, observer: observer)
        var registered: [MLXTTSEngine.Metal4TelemetrySession] = []
        defer {
            for session in registered { engine.finishMetal4Telemetry(session) }
            engine.stop()
        }
        func makePreparedItem(
            index: Int, text: String, streaming: Bool, diagnostic: Bool = false, suppress: Bool = false
        ) -> Metal4GenerationBridge.PreparedSynthesisItem {
            let genID = UUID()
            let outputURL = root.appendingPathComponent("slot-\(index).wav")
            let request = GenerationRequest(
                mode: .custom,
                modelID: descriptor.id,
                text: text,
                outputPath: outputURL.path,
                shouldStream: streaming,
                payload: .custom(speakerID: "serena", deliveryStyle: nil),
                generationID: genID,
                seed: UInt64(100 + index),
                suppressStreamingPreview: !diagnostic || suppress,
                captureCodecTrace: diagnostic
            )
            let synthReq = Metal4Qwen3Synthesizer.SynthesisRequest(
                text: text,
                language: "english",
                mode: .customVoice(speaker: "serena", instruct: nil),
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy(),
                maxNewTokens: 12,
                minimumFramesBeforeEOS: 2,
                streaming: streaming,
                applyWatermark: false
            )
            let memoryPolicy = NativeMemoryPolicyResolver.policy(
                deviceClass: .mid16GBMac,
                mode: .custom,
                isBatch: true
            )
            let samplingConfig = VocelloQwen3SamplingConfiguration(
                maxNewTokens: 12,
                temperature: 0.9,
                topP: 1.0,
                topK: 50,
                repetitionPenalty: 1.05,
                seed: UInt64(100 + index)
            )
            let assetDescriptor = ModelAssetDescriptor(
                model: descriptor,
                version: "test",
                artifacts: []
            )
            let identity = Metal4GenerationBridge.makeModelRuntimeIdentity(
                for: assetDescriptor,
                modelDirectory: root,
                capabilityProfile: .fullCapabilities,
                request: request,
                referenceAudioDigest: nil
            )
            let receipt = GenerationRequestReceipt(
                request: request,
                resolvedInstruction: nil,
                instructionLanguage: nil,
                modelFacingText: text,
                modelFacingLanguage: "english",
                conditioningMode: "custom_voice",
                referenceTranscript: nil,
                referenceAudioDigest: nil,
                normalizedReferenceAudioDigest: nil,
                referenceTranscriptSource: nil,
                modelRuntimeIdentity: identity,
                samplingPolicy: nil,
                samplingEOSSuppressionFrames: nil,
                generationID: genID,
                effectiveSeed: UInt64(100 + index),
                warmState: .warm,
                predecessorIdentityDigest: nil,
                retryAttempt: 0,
                operationGeneration: UInt64(index)
            )
            let session = diagnostic ? engine.makeMetal4GenerationTelemetry(
                generationID: genID, operationGeneration: UInt64(index), memoryPolicy: memoryPolicy
            ) : nil
            if let session { registered.append(session) }
            let clock = session?.recorder?.clock ?? NativeTelemetryClock()
            let telemetry = Metal4GenerationBridge.TelemetryContext(
                telemetryRecorder: session?.recorder,
                telemetrySampler: nil,
                telemetryTerminalPolicy: .publish,
                diagnosticAppSupportBox: diagnostic ? diagnosticsRoot : nil,
                memoryPolicy: memoryPolicy,
                loadCapabilityProfile: .fullCapabilities,
                modelRuntimeIdentity: identity,
                warmState: .warm,
                retryAttempt: 0,
                clonePromptCacheHit: nil,
                resolvedPromptAssemblyDigest: nil,
                observations: diagnostic ? Metal4SynthesisDiagnostics(
                    clock: clock, captureRequested: TelemetryGate.resolvedEnabled && NativeTelemetryMode.current() != .off,
                    environment: ["QWENVOICE_DEBUG": "1", "QVOICE_MAC_BENCH_RUN_ID": "batch-qc"]
                ) : nil
            )
            return Metal4GenerationBridge.PreparedSynthesisItem(
                request: request,
                generationID: genID,
                requestID: index + 1,
                spokenText: text,
                samplingConfiguration: samplingConfig,
                synthesisRequest: synthReq,
                markingConfiguration: nil,
                requestReceipt: receipt,
                telemetry: telemetry
            )
        }

        let makeSynthResult: @Sendable ([Float], Metal4Qwen3Synthesizer.FinishReason) -> Metal4Qwen3Synthesizer.SynthesisResult = {
            audio,
            finishReason in
            Metal4Qwen3Synthesizer.SynthesisResult(
                audio: audio,
                sampleRate: sampleRate,
                codes: [Array(repeating: 1, count: 16), Array(repeating: 2, count: 16)],
                entropies: [0.5, 0.5],
                eosProbabilities: [0.01, 0.99],
                finishReason: finishReason,
                prefillSeqLen: 8,
                targetTokenCount: 4,
                prefillMilliseconds: 1.0,
                decodeMilliseconds: 2.0,
                mimiMilliseconds: 1.0,
                watermarkMilliseconds: 0.0,
                totalMilliseconds: 4.0
            )
        }

        let expectedMaxTokens = NativeRuntimeError.maximumTokenLimit()

        // Drive the real final WAV judge and terminal sink. A silent follower
        // fails Fast QC without tripping the earlier three-second runaway guard.
        do {
            let items = (0 ..< 3).map {
                makePreparedItem(index: 70 + $0, text: "Test line.", streaming: $0 == 0, diagnostic: true)
            }
            let silence = [Float](repeating: 0, count: sampleRate)
            await engine.recordMemoryPressureObserved(level: .softTrim)
            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items, batchSize: 3, actor: Metal4SpeechEngineActor(),
                    cancellationIngress: GenerationCancellationIngress(),
                    emitEvent: { @concurrent _, _ in true },
                    onSegmentPublished: nil,
                    synthesizeBatchOverride: { _, _, lead, _ in
                        for item in items {
                            item.telemetry.observations?.generated(Array(repeating: 1, count: 16))
                            item.telemetry.observations?.decoded(end: 1, sampleCount: 1920)
                            item.telemetry.observations?.generated(Array(repeating: 2, count: 16))
                            item.telemetry.observations?.decoded(end: 2, sampleCount: 1920)
                        }
                        try lead?(tone)
                        return [makeSynthResult(tone, .endOfSequence), makeSynthResult(silence, .endOfSequence),
                                makeSynthResult(tone, .endOfSequence)]
                    }
                )
                XCTFail("Expected the silent slot to be refused")
            } catch let failure as GenerationBatchFailure {
                XCTAssertEqual(failure.failures.keys.sorted(), [1])
            }
            XCTAssertEqual(items[1].telemetry.observations?.rejection?.verdict, .fail)
            XCTAssertFalse(FileManager.default.fileExists(atPath: items[1].request.outputPath))
            let sink = root.appendingPathComponent("diagnostics/engine/generations.jsonl")
            if TelemetryGate.resolvedEnabled, NativeTelemetryMode.current() != .off {
                let rows = try Data(contentsOf: sink).split(separator: 10).map {
                    try JSONDecoder().decode(GenerationTelemetryRecord.self, from: Data($0))
                }
                XCTAssertEqual(rows.map(\.generationID), items.map { $0.generationID.uuidString })
                XCTAssertEqual(rows.map { $0.counters["chunkCount"] }, [1, 0, 0])
                let lastMarks = await observer.snapshot()
                XCTAssertEqual(lastMarks, rows.last?.stageMarks)
                XCTAssertTrue(lastMarks.contains { $0.stage == "startup.first_model_token" })
                for row in rows {
                    XCTAssertEqual(row.memoryMetrics?.events.map(\.kind), [.pressureSignal])
                    let mark = try XCTUnwrap(row.stageMarks.first { $0.stage == "memory_pressure" })
                    XCTAssertEqual(mark.metadata["generationID"], row.generationID)
                    XCTAssertEqual(mark.metadata["operationGeneration"], row.requestReceipt.map { String($0.operationGeneration) })
                }
                XCTAssertNotNil(rows[0].firstPublishedChunkMS)
                XCTAssertEqual(GenerationPreparationReceipt(notes: rows[0].notes), .metal4Loaded(requested: .modelLoad))
                XCTAssertNil(rows[1].chunkTimeline)
                XCTAssertNil(rows[2].firstPublishedChunkMS)
                XCTAssertEqual(rows[1].audioQC, items[1].telemetry.observations?.rejection)
                if RuntimeDebugGate.internalDiagnosticsAvailable {
                    for (slot, row) in zip(items, rows) {
                        XCTAssertEqual(row.notes["codecTraceStatus"], "complete")
                        let trace = try StartupReliabilityDiagnosticEvidence.loadCodecTrace(
                            appSupportDirectory: root, runID: "batch-qc", generationID: slot.generationID
                        )
                        XCTAssertEqual(trace.frames, makeSynthResult([], .endOfSequence).codes)
                        XCTAssertEqual(row.notes["codecTraceFrameCount"], row.counters["codecFrames"].map(String.init))
                    }
                    XCTAssertNotNil(rows[1].notes["rejectedAudioSHA256"])
                    XCTAssertNil(rows[0].notes["rejectedAudioSHA256"])
                }
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: sink.path))
            }
        }

        // A genuine metadata-only CLI stream passes both continuity gates
        // without producing a preview arrival. The second run has no listener.
        for accepted in [true, false] {
            let items = (0 ..< 2).map {
                makePreparedItem(index: 80 + $0, text: "Test line.", streaming: $0 == 0, diagnostic: true, suppress: true)
            }
            _ = try await Metal4GenerationBridge.runBatch(
                items: items, batchSize: 2, actor: Metal4SpeechEngineActor(),
                cancellationIngress: GenerationCancellationIngress(),
                emitEvent: { @concurrent _, _ in accepted }, onSegmentPublished: nil,
                synthesizeBatchOverride: { _, _, lead, _ in
                    try lead?(tone)
                    return [makeSynthResult(tone, .endOfSequence), makeSynthResult(tone, .endOfSequence)]
                }
            )
            XCTAssertEqual(items[0].telemetry.observations?.eventCount, accepted ? 1 : 0)
            XCTAssertNil(items[0].telemetry.observations?.timeline)
            if TelemetryGate.resolvedEnabled, NativeTelemetryMode.current() != .off {
                let sink = root.appendingPathComponent("diagnostics/engine/generations.jsonl")
                let rows = try Data(contentsOf: sink).split(separator: 10).map {
                    try JSONDecoder().decode(GenerationTelemetryRecord.self, from: Data($0))
                }
                let row = try XCTUnwrap(rows.first { $0.generationID == items[0].generationID.uuidString })
                XCTAssertNil(row.firstPublishedChunkMS)
                XCTAssertEqual(row.counters["chunkEventCount"], accepted ? 1 : 0)
                XCTAssertEqual(row.counters["firstStreamEventMS"] != nil, accepted)
                XCTAssertEqual(row.notes["firstStreamEventUptimeNS"] != nil, accepted)
                XCTAssertEqual(row.counters["chunkCount"], 0)
                XCTAssertNotEqual(row.notes["quality_registry_outcome"], "fail")
                XCTAssertNotNil(row.notes["quality_registry_outcome"])
                let events = try XCTUnwrap(GenerationTelemetryRecord.qualityChunkCount(
                    usedStreaming: row.usedStreaming, notes: row.notes, counters: row.counters, timelineCount: nil
                ))
                XCTAssertEqual(events, accepted ? 1 : 0)
                if accepted {
                    let fast = GenerationQualityReportProducer.fastReport(
                        generationID: items[0].generationID, finishReason: .eos, hitTokenCap: false,
                        audioQC: row.audioQC, wavDigest: nil, usedStreaming: true, chunkCount: events, audioChannel: nil
                    )
                    for gate in [GenerationQualityGateID.codecBehavior, .streamingContinuity] {
                        XCTAssertEqual(fast.results.first { $0.gate == gate }?.outcome, .pass)
                    }
                }
            }
        }

        // Case A: slot 1 hits maximumTokens while slots 0 (streamed) and 2 finish normally.
        do {
            let items = [
                makePreparedItem(index: 0, text: "First line.", streaming: true),
                makePreparedItem(index: 1, text: "Truncated middle line.", streaming: false),
                makePreparedItem(index: 2, text: "Third line.", streaming: false),
            ]
            let actor = Metal4SpeechEngineActor()
            let publishedIndices = Mutex<[Int]>([])
            let completedGenIDs = Mutex<[UUID]>([])

            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items,
                    batchSize: 3,
                    actor: actor,
                    cancellationIngress: GenerationCancellationIngress(),
                    emitEvent: { @concurrent (genID, event) async in
                        if case .completed = event {
                            completedGenIDs.withLock { $0.append(genID) }
                        }
                        return true
                    },
                    onSegmentPublished: { @concurrent (idx, _) async in
                        publishedIndices.withLock { $0.append(idx) }
                    },
                    synthesizeBatchOverride: { _, _, onSeg0Chunk, _ in
                        try onSeg0Chunk?(tone)
                        return [
                            makeSynthResult(tone, .endOfSequence),
                            makeSynthResult(tone, .maximumTokens),
                            makeSynthResult(tone, .endOfSequence),
                        ]
                    }
                )
                XCTFail("Expected NativeRuntimeError.maximumTokenLimit() after publishing sibling slots")
            } catch let failure as GenerationBatchFailure {
                XCTAssertEqual(failure.failures.count, 1)
                let error = try XCTUnwrap(failure.primary as? NativeRuntimeError)
                XCTAssertEqual(error.stage, expectedMaxTokens.stage)
                XCTAssertEqual(error.message, expectedMaxTokens.message)
            }

            XCTAssertEqual(publishedIndices.withLock { $0 }, [0, 2])
            XCTAssertEqual(completedGenIDs.withLock { $0 }, [items[0].generationID, items[2].generationID])
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[0].request.outputPath))
            XCTAssertFalse(FileManager.default.fileExists(atPath: items[1].request.outputPath))
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[2].request.outputPath))
        }

        // Case B: slot 0 streams audio then hits maximumTokens; seg0 partial WAV is discarded while slot 1 publishes.
        do {
            let items = [
                makePreparedItem(index: 10, text: "Truncated lead line.", streaming: true),
                makePreparedItem(index: 11, text: "Valid sibling line.", streaming: false),
            ]
            let actor = Metal4SpeechEngineActor()
            let publishedIndices = Mutex<[Int]>([])

            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items,
                    batchSize: 2,
                    actor: actor,
                    cancellationIngress: GenerationCancellationIngress(),
                    emitEvent: { @concurrent (_, _) async in true },
                    onSegmentPublished: { @concurrent (idx, _) async in
                        publishedIndices.withLock { $0.append(idx) }
                    },
                    synthesizeBatchOverride: { _, _, onSeg0Chunk, _ in
                        try onSeg0Chunk?(tone)
                        return [
                            makeSynthResult(tone, .maximumTokens),
                            makeSynthResult(tone, .endOfSequence),
                        ]
                    }
                )
                XCTFail("Expected NativeRuntimeError.maximumTokenLimit() for truncated slot 0")
            } catch let failure as GenerationBatchFailure {
                XCTAssertEqual(failure.failures.count, 1)
                let error = try XCTUnwrap(failure.primary as? NativeRuntimeError)
                XCTAssertEqual(error.stage, expectedMaxTokens.stage)
                XCTAssertEqual(error.message, expectedMaxTokens.message)
            }

            XCTAssertEqual(publishedIndices.withLock { $0 }, [1])
            XCTAssertFalse(FileManager.default.fileExists(atPath: items[0].request.outputPath))
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[1].request.outputPath))
            let rootEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
            XCTAssertFalse(
                rootEntries.contains(where: { $0.hasPrefix(".") || $0.hasSuffix(".tmp") }),
                "Failed streaming seg0 must not leak staged temp files: \(rootEntries)"
            )
        }

        // The live lead's runaway tail must not unwind the shared decode.
        // Another refusal remains independently identifiable after slot 2 succeeds.
        do {
            let items = (0 ..< 3).map { index in
                makePreparedItem(index: 40 + index, text: "Test line.", streaming: index == 0)
            }
            let published = Mutex<[Int]>([])
            let silence = [Float](repeating: 0, count: sampleRate * 4)
            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items, batchSize: 3, actor: Metal4SpeechEngineActor(),
                    cancellationIngress: GenerationCancellationIngress(),
                    emitEvent: { @concurrent _, _ in true },
                    onSegmentPublished: { @concurrent index, _ in
                        published.withLock { $0.append(index) }
                    },
                    synthesizeBatchOverride: { _, _, lead, _ in
                        try lead?(tone)
                        try lead?(silence)
                        try lead?(tone)
                        return [
                            makeSynthResult(tone + silence, .endOfSequence),
                            makeSynthResult(tone, .maximumTokens),
                            makeSynthResult(tone, .endOfSequence),
                        ]
                    }
                )
                XCTFail("Expected two independently rejected slots")
            } catch let batch as GenerationBatchFailure {
                XCTAssertEqual(batch.failures.keys.sorted(), [0, 1])
                XCTAssertEqual((batch.failures[0] as? NativeRuntimeError)?.failureCode, .audioQualityRejected)
                XCTAssertEqual((batch.failures[1] as? NativeRuntimeError)?.message, expectedMaxTokens.message)
            }
            XCTAssertEqual(published.withLock { $0 }, [2])
            XCTAssertEqual(items.map { FileManager.default.fileExists(atPath: $0.request.outputPath) }, [false, false, true])
        }

        // A consumer stop preserves the successful publication, with no invented audio failure.
        do {
            enum Consumer: Error { case queued }
            let items = (0 ..< 2).map { index in
                makePreparedItem(index: 50 + index, text: "Test line.", streaming: index == 0)
            }
            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items, batchSize: 2, actor: Metal4SpeechEngineActor(),
                    cancellationIngress: GenerationCancellationIngress(),
                    emitEvent: { @concurrent _, _ in true },
                    onSegmentPublished: { @concurrent _, _ in throw Consumer.queued },
                    synthesizeBatchOverride: { _, _, lead, _ in
                        try lead?(tone)
                        return [makeSynthResult(tone, .endOfSequence), makeSynthResult(tone, .endOfSequence)]
                    }
                )
                XCTFail("Expected the consumer stop")
            } catch let failure as GenerationBatchFailure {
                XCTAssertTrue(failure.failures.isEmpty)
                XCTAssertTrue(failure.consumerError is Consumer)
                XCTAssertEqual(failure.consumerIndex, 0)
                XCTAssertEqual(failure.reason(at: 1, cancelled: false), .superseded)
                let deferred = failure.terminal(at: 1, id: items[1].generationID, cancelled: false, cancellationReason: nil)
                XCTAssertEqual(deferred, .cancelled(.init(generationID: items[1].generationID, reason: .superseded)))
            }
            XCTAssertEqual(items.map { FileManager.default.fileExists(atPath: $0.request.outputPath) }, [true, false])
        }

        // Slot 0 has already failed when the consumer cancels on slot 1.
        // Its previous error cannot be inherited by the untouched third row.
        do {
            let items = (0 ..< 3).map { index in
                makePreparedItem(index: 60 + index, text: "Test line.", streaming: index == 0)
            }
            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items, batchSize: 3, actor: Metal4SpeechEngineActor(),
                    cancellationIngress: GenerationCancellationIngress(),
                    emitEvent: { @concurrent _, _ in true },
                    onSegmentPublished: { @concurrent _, _ in throw CancellationError() },
                    synthesizeBatchOverride: { _, _, lead, _ in
                        try lead?(tone)
                        return [
                            makeSynthResult(tone, .maximumTokens),
                            makeSynthResult(tone, .endOfSequence),
                            makeSynthResult(tone, .endOfSequence),
                        ]
                    }
                )
                XCTFail("Expected a mixed stop")
            } catch let failure as GenerationBatchFailure {
                XCTAssertTrue(failure.stopped)
                XCTAssertEqual(NativeGenerationTerminalClassifier.reason(for: failure), .cancelled)
                XCTAssertEqual(failure.reason(at: 0, cancelled: true), .failed)
                XCTAssertEqual(failure.reason(at: 2, cancelled: false), .cancelled)
                let original = failure.terminal(at: 0, id: items[0].generationID, cancelled: true, cancellationReason: .user)
                guard case .failed = original else { return XCTFail("a failure was lost") }
                let stopped = failure.terminal(at: 2, id: items[2].generationID, cancelled: false, cancellationReason: nil)
                XCTAssertEqual(stopped, .cancelled(.init(generationID: items[2].generationID, reason: .user)))
            }
        }

        // Case C: mid-slot cancellation takes priority over slot errors and stops publishing remaining slots.
        do {
            let items = [
                makePreparedItem(index: 20, text: "Lead line before cancel.", streaming: false),
                makePreparedItem(index: 21, text: "Cancelled sibling line.", streaming: false),
            ]
            let actor = Metal4SpeechEngineActor()
            let ingress = GenerationCancellationIngress()
            let publishedIndices = Mutex<[Int]>([])

            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items,
                    batchSize: 2,
                    actor: actor,
                    cancellationIngress: ingress,
                    emitEvent: { @concurrent (_, _) async in true },
                    onSegmentPublished: { @concurrent (idx, _) async in
                        publishedIndices.withLock { $0.append(idx) }
                        ingress.request(.user)
                    },
                    synthesizeBatchOverride: { _, _, onSeg0Chunk, _ in
                        try onSeg0Chunk?(tone)
                        return [
                            makeSynthResult(tone, .endOfSequence),
                            makeSynthResult(tone, .maximumTokens),
                        ]
                    }
                )
                XCTFail("Expected CancellationError when cancellation arrives mid-batch")
            } catch is CancellationError {
                // Expected: cancellation preempts sibling slot error.
            }

            XCTAssertEqual(publishedIndices.withLock { $0 }, [0])
            XCTAssertFalse(FileManager.default.fileExists(atPath: items[1].request.outputPath))
        }

        // Case D: fatal GPU timeout aborts the batch before publishing any slot.
        do {
            let items = [
                makePreparedItem(index: 30, text: "Timeout lead line.", streaming: false),
                makePreparedItem(index: 31, text: "Timeout sibling line.", streaming: false),
            ]
            let actor = Metal4SpeechEngineActor()
            let publishedIndices = Mutex<[Int]>([])

            do {
                _ = try await Metal4GenerationBridge.runBatch(
                    items: items,
                    batchSize: 2,
                    actor: actor,
                    cancellationIngress: GenerationCancellationIngress(),
                    emitEvent: { @concurrent (_, _) async in true },
                    onSegmentPublished: { @concurrent (idx, _) async in
                        publishedIndices.withLock { $0.append(idx) }
                    },
                    synthesizeBatchOverride: { _, _, _, _ in
                        throw Metal4Error.gpuExecutionTimeout(eventValue: 1)
                    }
                )
                XCTFail("Expected fatal GPU timeout to abort batch")
            } catch let error as Metal4Error {
                guard case .gpuExecutionTimeout(let eventValue) = error else {
                    return XCTFail("Expected gpuExecutionTimeout, got \(error)")
                }
                XCTAssertEqual(eventValue, 1)
            }

            XCTAssertEqual(publishedIndices.withLock { $0 }, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: items[0].request.outputPath))
            XCTAssertFalse(FileManager.default.fileExists(atPath: items[1].request.outputPath))
        }
    }
}
