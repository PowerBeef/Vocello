import Combine
import Foundation
import os
import XCTest
@testable import QwenVoiceCore
import VocelloMetal4Core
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

        /// When true, `events(for:)` returns an open stream that never yields a
        /// terminal event (used to prove `TTSEngineStore.generateBatch` never
        /// deadlocks when `generateBatch` throws).
        var leavesEventStreamOpenOnError = false
        var batchErrorToThrow: (any Error)?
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
        func loadModel(id: String) async throws {}
        func unloadModel() async throws { unloadCount += 1 }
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
            return results
        }

        func hibernateModel(reason: String) async {
            hibernateReasons.append(reason)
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

        init(database: DatabaseService, outputsRoot: URL) {
            self.database = database
            self.outputsRoot = outputsRoot
        }

        func segmentOutputPath(subfolder: String) -> String {
            let dir = outputsRoot.appendingPathComponent(subfolder, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            counter += 1
            return dir.appendingPathComponent("wave-\(counter).wav").path
        }

        func recordSubmitted(id: UUID, mode: String) async { submittedIDs.append(id) }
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

    func testInferenceBackendResolutionHonorsDebugGateAndHardwareCapability() {
        // Default nil metal4Available with empty env stays `.mlx` without touching Metal.
        XCTAssertEqual(NativeInferenceBackend.resolved(environment: [:]), .mlx)
        XCTAssertEqual(
            NativeInferenceBackend.resolved(environment: [:], metal4Available: true),
            .mlx
        )
        // Without QWENVOICE_DEBUG=1, production-affecting knob stays inert.
        XCTAssertEqual(
            NativeInferenceBackend.resolved(
                environment: ["QWENVOICE_INFERENCE_BACKEND": "metal4"],
                metal4Available: true
            ),
            .mlx
        )
        // With debug gate + Metal 4 hardware, resolves to .metal4.
        XCTAssertEqual(
            NativeInferenceBackend.resolved(
                environment: [
                    "QWENVOICE_DEBUG": "1",
                    "QWENVOICE_INFERENCE_BACKEND": "metal4",
                ],
                metal4Available: true
            ),
            .metal4
        )
        // Without Metal 4 hardware, falls back safely to .mlx.
        XCTAssertEqual(
            NativeInferenceBackend.resolved(
                environment: [
                    "QWENVOICE_DEBUG": "1",
                    "QWENVOICE_INFERENCE_BACKEND": "metal4",
                ],
                metal4Available: false
            ),
            .mlx
        )
    }

    func testParallelBatchSizePolicyMatchesDeviceTiers() {
        XCTAssertEqual(
            NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: .highMemoryMac, backend: .metal4),
            4
        )
        XCTAssertEqual(
            NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: .mid16GBMac, backend: .metal4),
            4
        )
        XCTAssertEqual(
            NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: .floor8GBMac, backend: .metal4),
            1
        )
        XCTAssertEqual(
            NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: .iPhonePro, backend: .metal4),
            1
        )
        XCTAssertEqual(
            NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: .highMemoryMac, backend: .mlx),
            1
        )
        XCTAssertEqual(
            NativeInferenceBackend.resolvedParallelBatchSize(deviceClass: .mid16GBMac, backend: .mlx),
            1
        )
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
        XCTAssertFalse(prod.mimiEncoderSplitHalfRotary)
        XCTAssertTrue(prod.trimReferenceEdges)
        XCTAssertEqual(prod.referenceTrailingSilenceSamples, 0)
        XCTAssertTrue(prod.primeCloneDecoder)
        XCTAssertTrue(prod.iclTargetSpaceOnlyBeforeSpacedScripts)

        // Without QWENVOICE_DEBUG=1, all A/B knobs stay inert at production defaults.
        let unGated = Metal4GenerationBridge.ReferenceParityOptions.resolved(environment: [
            "QWENVOICE_DECODER_WINDOW": "on",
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
            "QWENVOICE_ENCODER_ROTARY": "split-half",
            "QWENVOICE_REFERENCE_EDGES": "as-given",
            "QWENVOICE_REFERENCE_PADDING": "half-second",
            "QWENVOICE_CLONE_DECODER_HISTORY": "cold",
            "QWENVOICE_ICL_TARGET_SPACE": "every-target",
        ])
        XCTAssertEqual(ab.mimiDecoderSlidingWindow, 72)
        XCTAssertTrue(ab.mimiEncoderSplitHalfRotary)
        XCTAssertFalse(ab.trimReferenceEdges)
        XCTAssertEqual(ab.referenceTrailingSilenceSamples, 12_000)
        XCTAssertFalse(ab.primeCloneDecoder)
        XCTAssertFalse(ab.iclTargetSpaceOnlyBeforeSpacedScripts)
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
                    await cancellation.request()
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
    }

    func testMetal4TokenizerLoaderSynthesizesCacheWithoutTouchingModelDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Metal4TokenizerTest-\(UUID().uuidString)", isDirectory: true)
        let modelDir = root.appendingPathComponent("model", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let vocabJSON = """
        {"h":0,"e":1,"l":2,"o":3,"he":4,"ll":5,"hel":6,"hell":7,"hello":8,"<|im_start|>":9}
        """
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

        let cachedFiles = try FileManager.default.contentsOfDirectory(
            atPath: cacheDir.appendingPathComponent("metal4_tokenizers").path
        )
        XCTAssertEqual(cachedFiles.count, 1)
        XCTAssertTrue(cachedFiles[0].hasSuffix(".json"))

        let encoded = tokenizer.encode(text: "hello")
        XCTAssertEqual(encoded, [8])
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
}
