import Foundation
@testable import QwenVoiceCore
import XCTest

/// Thrown by `LongFormFixtureEngine` for a take the test scripts to fail.
private struct LongFormFixtureEngineFailure: LocalizedError {
    var errorDescription: String? { "fixture engine failure" }
}

/// The store's fake engine (`StoreFixtureEngine`), publishing a real 24 kHz
/// PCM16 WAV at the request's output path when a take ends: a steady tone that
/// passes the persisted-WAV QC, or silence that fails it. A take can instead
/// throw, or be held open until the test releases it or the cancellation
/// barrier ends it. Like the engine's atomic publication, a cancelled take
/// leaves no file.
@MainActor
final class LongFormFixtureEngine: StoreFixtureEngine {
    enum Take: Equatable {
        case speech
        case silence
        case failure
    }

    /// Outcome by take index over the engine's life; unlisted takes speak.
    var scriptedTakes: [Int: Take] = [:]
    /// Pre-watermark Fast QC report attached to a take's `GenerationResult`, by take index.
    var scriptedAudioQC: [Int: AudioQCReport] = [:]
    /// Take indices held open until `releaseGeneration()` or the barrier.
    var heldTakes: Set<Int> = []
    /// Every request that reached the engine, including failed takes.
    private(set) var takeRequests: [GenerationRequest] = []
    /// Thrown in place of a saved-voice deletion while set.
    var voiceDeletionError: (any Error)?
    /// Every saved voice the engine deleted.
    private(set) var deletedVoiceIDs: [String] = []

    override func deletePreparedVoice(id: String) async throws {
        if let voiceDeletionError {
            throw voiceDeletionError
        }
        deletedVoiceIDs.append(id)
    }

    override func generate(_ request: GenerationRequest) async throws -> GenerationResult {
        let index = takeRequests.count
        takeRequests.append(request)
        let take = scriptedTakes[index] ?? .speech
        if take == .failure {
            throw LongFormFixtureEngineFailure()
        }
        holdsGeneration = heldTakes.contains(index)
        let result = try await super.generate(request)
        try Self.write(take, to: request.outputPath)
        guard let audioQC = scriptedAudioQC[index] else {
            return result
        }
        return GenerationResult(
            audioPath: result.audioPath,
            durationSeconds: result.durationSeconds,
            streamSessionDirectory: result.streamSessionDirectory,
            usedStreaming: result.usedStreaming,
            finishReason: result.finishReason,
            diagnosticTimingsMS: result.diagnosticTimingsMS,
            diagnosticBooleanFlags: result.diagnosticBooleanFlags,
            diagnosticStringFlags: result.diagnosticStringFlags,
            telemetrySummary: result.telemetrySummary,
            audioQC: audioQC,
            completionReceipt: result.completionReceipt
        )
    }

    /// Half a second at 24 kHz: a 250 Hz tone (a whole number of periods) at
    /// about -15 dBFS, or digital silence.
    private static func write(_ take: Take, to path: String) throws {
        let sampleRate = 24_000
        let samples: [Int16] = (0..<12_000).map { frame in
            guard take == .speech else { return 0 }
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

/// Records the shared-player calls the runner and its coordinator make.
@MainActor
private final class LongFormFixturePlayer: IOSLongFormAudioPlayback {
    enum Call: Equatable {
        case beginGenerationPlayback
        case setLivePreviewEstimate
        case prepareStreamingPreview(generationID: UUID?)
        case completeStreamingPreview(audioPath: String, shouldAutoPlay: Bool)
        case abortLivePreview
        case finishGenerationPreview
    }

    private(set) var calls: [Call] = []
    /// Runs when the run closes the last segment's live session, right before
    /// it joins the segments.
    var onFinishGenerationPreview: (@MainActor () -> Void)?

    func beginGenerationPlayback(operationID: UUID, mode: GenerationMode) {
        calls.append(.beginGenerationPlayback)
    }

    func setLivePreviewEstimate(_ estimate: LivePreviewEstimate?) {
        calls.append(.setLivePreviewEstimate)
    }

    func prepareStreamingPreview(
        title: String,
        shouldAutoPlay: Bool,
        generationID: UUID?,
        playbackOperationID: UUID?
    ) {
        calls.append(.prepareStreamingPreview(generationID: generationID))
    }

    func completeStreamingPreview(
        result: GenerationResult,
        title: String,
        shouldAutoPlay: Bool,
        playbackOperationID: UUID?
    ) {
        calls.append(.completeStreamingPreview(audioPath: result.audioPath, shouldAutoPlay: shouldAutoPlay))
    }

    func abortLivePreviewIfNeeded() {
        calls.append(.abortLivePreview)
    }

    func finishGenerationPreview(playbackOperationID: UUID) {
        calls.append(.finishGenerationPreview)
        onFinishGenerationPreview?()
    }
}

/// Platform hooks that record the side effects the apps route elsewhere.
@MainActor
private final class LongFormFixtureHooks: IOSLongFormPlatformHooks {
    private(set) var finalizedGenerationIDs: [UUID] = []
    private(set) var acceptedJoinedPaths: [String] = []
    private(set) var successCount = 0
    private(set) var warningCount = 0

    var presentation: VocelloPresentationText { IOSAppLanguage.shared.presentation }

    func waveformSeed(for text: String) -> Int { text.count }

    func segmentTitle(index: Int, total: Int) -> String { "Segment \(index + 1) of \(total)" }

    var longFormModeLabel: String { "Long-form" }

    var longFormProjectTitle: String { "Long-form project" }

    func segmentTelemetryFinalized(generationID: UUID, publishedAudioURL: URL?) {
        finalizedGenerationIDs.append(generationID)
    }

    func projectAccepted(_ saved: Generation, joinedAudioPath: String) {
        acceptedJoinedPaths.append(joinedAudioPath)
    }

    func notifySuccess() { successCount += 1 }

    func notifyWarning() { warningCount += 1 }
}

/// The shared services over a private History on real SQLite: segment rows are
/// saved the way the outbox commits them, and the joined project goes through
/// the real long-form acceptance unless the test makes it throw.
@MainActor
private final class LongFormFixtureServices: IOSLongFormProjectServices {
    enum TimelineEvent: Equatable {
        case submitted(UUID)
        case completed(UUID)
        case failed(UUID, GenerationTerminalReason)
    }

    let database: DatabaseService
    let outputsRoot: URL
    var shouldAutoPlay = false
    /// Thrown in place of History acceptance of the joined project.
    var acceptanceError: LongFormAcceptanceError?
    var onSubmitted: (@MainActor () -> Void)?
    /// Runs once a take is recorded completed (before its QC), with the
    /// number of takes completed before it.
    var onRecordCompleted: (@MainActor (Int) async -> Void)?
    /// Runs during a segment's History write, once its row is saved, with the
    /// number of writes before it.
    var onPersist: (@MainActor (Int) async -> Void)?
    /// The outcome a segment History write reports, by write index; unlisted
    /// writes report `.saved`. The row is saved either way, as the durable
    /// outbox commits a `.queuedForRecovery` row on its next reconcile.
    var persistOutcomes: [Int: GenerationHistoryPersistenceOutcome] = [:]
    /// Holds History acceptance of the joined project until `releaseAcceptance()`.
    var holdsAcceptance = false
    private(set) var isHoldingAcceptance = false
    private(set) var timeline: [TimelineEvent] = []
    private(set) var persistenceCallers: [String] = []
    private(set) var acceptanceCandidates: [LongFormHistoryAcceptance] = []
    private var outputCount = 0
    private var completedCount = 0
    private var pendingAcceptance: CheckedContinuation<Void, Never>?

    init(database: DatabaseService, outputsRoot: URL) {
        self.database = database
        self.outputsRoot = outputsRoot
    }

    func segmentOutputPath(subfolder: String, index: Int) -> String {
        let directory = outputsRoot.appendingPathComponent(subfolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        outputCount += 1
        return directory.appendingPathComponent("take-\(outputCount).wav").path
    }

    func recordSubmitted(id: UUID, mode: String, index: Int) async {
        timeline.append(.submitted(id))
        onSubmitted?()
    }

    func recordCompleted(
        id: UUID,
        mode: String,
        usedStreaming: Bool,
        finishReason: String?,
        summary: TelemetrySummary?
    ) async {
        timeline.append(.completed(id))
        let index = completedCount
        completedCount += 1
        await onRecordCompleted?(index)
    }

    func recordFailed(id: UUID, finishReason: GenerationTerminalReason) async {
        timeline.append(.failed(id, finishReason))
    }

    func persistSegment(_ record: Generation, caller: String) async -> GenerationHistoryPersistenceOutcome {
        let index = persistenceCallers.count
        persistenceCallers.append(caller)
        do {
            _ = try await database.saveGenerationAsync(record)
        } catch {
            return .unableToQueue
        }
        await onPersist?(index)
        return persistOutcomes[index] ?? .saved
    }

    func acceptLongFormProject(_ candidate: LongFormHistoryAcceptance) async throws -> Generation {
        acceptanceCandidates.append(candidate)
        if holdsAcceptance {
            isHoldingAcceptance = true
            await withCheckedContinuation { pendingAcceptance = $0 }
            isHoldingAcceptance = false
        }
        if let acceptanceError {
            throw acceptanceError
        }
        return try await database.acceptLongFormProject(candidate)
    }

    func releaseAcceptance() {
        holdsAcceptance = false
        pendingAcceptance?.resume()
        pendingAcceptance = nil
    }
}

/// Holds a runner outcome produced inside a task.
@MainActor
private final class LongFormOutcomeBox {
    var outcome: IOSLongFormOutcome?
}

/// Holds a cancellation barrier started from inside a fixture hook.
@MainActor
private final class LongFormBarrierBox {
    var barrier: Task<Void, Never>?
}

/// What a Mac Saved Voices delete saw from inside a project's run.
@MainActor
private final class MacSavedVoiceDeletionProbe {
    var sawActiveTake: Bool?
    var sawProjectRunning: Bool?
    var refusal: MacSavedVoiceDeletion.Refusal?
}

/// PA-19: the long-form coordinator and runner both apps share, compiled by path
/// and driven over the store's fake engine, a player recorder and a private
/// History on real SQLite. Covers one sequential take per segment and History
/// acceptance of the joined output, cancellation mid-project and resume, a take
/// that finishes after the cancellation request, a failed and a QC-rejected
/// segment, an acceptance left to recovery (PA-30) or refused,
/// single-segment regeneration, and the Mac Saved Voices delete that waits for
/// a running project or line batch and releases a retained project (BKL-13).
@MainActor
final class IOSLongFormProjectRunnerTests: XCTestCase {
    /// Three sentences of nine planner tokens each: one segment per sentence
    /// under a twelve-token limit.
    private static let script = "Gulls circled the pier. Rain fell on the harbor. Lamps lit the long quay."

    @MainActor
    private struct Fixture {
        let engine: LongFormFixtureEngine
        let store: TTSEngineStore
        let database: DatabaseService
        let services: LongFormFixtureServices
        let hooks: LongFormFixtureHooks
        let player: LongFormFixturePlayer
        let studio: StudioGenerationCoordinator
        let request: IOSLongFormProjectRequest

        var plan: LongFormPlan { request.plan }

        var pendingSegments: [IOSLongFormSegmentState] {
            request.lines.enumerated().map { index, line in
                IOSLongFormSegmentState(index: index, line: line, status: .pending)
            }
        }

        /// No test reads the test machine's own thermal state: the default
        /// pause never holds, and the heat tests script theirs.
        func makeCoordinator(heatPause: LongFormHeatPause = .never) -> IOSLongFormCoordinator {
            IOSLongFormCoordinator(hooks: hooks, services: services, heatPause: heatPause)
        }

        func makeRunner(cancellation: IOSLongFormCancellationState) -> IOSLongFormProjectRunner {
            IOSLongFormProjectRunner(
                ttsEngine: store,
                audioPlayer: player,
                cancellationState: cancellation,
                hooks: hooks,
                services: services,
                heatPause: .never
            )
        }
    }

    private func makeFixture() throws -> Fixture {
        let created = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSLongFormProjectRunner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: created) }
        let root = created.resolvingSymlinksInPath()

        let contractURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
        let registry = try ContractBackedModelRegistry(manifestURL: contractURL)
        let model = try XCTUnwrap(registry.models.first { $0.mode == .custom })
        let engine = LongFormFixtureEngine(modelRegistry: registry)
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

        let plan = try LongFormPlanner.plan(
            spokenTextPlan: try SpokenTextPlanner.plan(originalText: Self.script),
            configuration: LongFormPlanningConfiguration(runtimeTokenLimit: 12, baseSeed: 19)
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
        XCTAssertEqual(
            request.lines,
            ["Gulls circled the pier.", "Rain fell on the harbor.", "Lamps lit the long quay."],
            "The fixture plans one segment per sentence"
        )

        let historyRoot = root.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: historyRoot, withIntermediateDirectories: true)
        let database = DatabaseService(rootDirectory: historyRoot)
        return Fixture(
            engine: engine,
            store: store,
            database: database,
            services: LongFormFixtureServices(
                database: database,
                outputsRoot: root.appendingPathComponent("outputs", isDirectory: true)
            ),
            hooks: LongFormFixtureHooks(),
            player: LongFormFixturePlayer(),
            studio: StudioGenerationCoordinator(mode: .custom),
            request: request
        )
    }

    /// Runs the whole project on a fresh runner under one Studio attempt.
    private func runProject(
        _ f: Fixture,
        cancellation: IOSLongFormCancellationState = IOSLongFormCancellationState()
    ) async throws -> IOSLongFormOutcome {
        let attempt = try XCTUnwrap(f.studio.start(live: nil))
        return await f.makeRunner(cancellation: cancellation).run(
            request: f.request,
            initialSegments: f.pendingSegments,
            priorReplacements: [],
            onProgress: { _ in },
            onSegmentsUpdated: { _ in },
            studioCoordinator: f.studio,
            studioAttempt: attempt
        )
    }

    /// Lets the main actor run the coordinator's task, the store's state syncs
    /// and the detached QC passes.
    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(10),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                return
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func rows(_ f: Fixture, role: String) throws -> [Generation] {
        try f.database.fetchAllGenerations().filter { $0.longFormRole == role }
    }

    // MARK: - A whole project

    func testNewStudioProjectWaitsForThePreviousForegroundExitToFinish() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        let hold = f.store.beginRuntimeRelease()
        await f.store.setForegroundActive(false)?.value
        f.store.setForegroundActive(true)
        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        XCTAssertFalse(coordinator.isProcessing)
        XCTAssertFalse(f.studio.isGenerating)
        XCTAssertTrue(f.engine.takeRequests.isEmpty)
        f.store.endRuntimeRelease(hold)
        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        XCTAssertTrue(coordinator.isProcessing)
        await waitUntil("the fresh project to finish") { !coordinator.isProcessing }
        XCTAssertEqual(f.engine.takeRequests.count, f.request.lines.count)
    }

    func testExitBetweenSubmissionAndAdmissionPreservesResumeSeed() async throws {
        try await checkExitDuringSubmission(withReleaseHold: true)
        try await checkExitDuringSubmission(withReleaseHold: false)
    }

    private func checkExitDuringSubmission(withReleaseHold: Bool) async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        let box = LongFormBarrierBox()
        let store = f.store
        let player = f.player
        let studio = f.studio
        var release: UInt64?
        f.services.onSubmitted = {
            if withReleaseHold { release = store.beginRuntimeRelease() }
            box.barrier = coordinator.startCancellation(
                ttsEngine: store, audioPlayer: player, studioCoordinator: studio, reason: .shutdown
            )
        }
        coordinator.start(request: f.request, ttsEngine: store, audioPlayer: player, studioCoordinator: studio)
        await waitUntil("the exit to claim the segment") { box.barrier != nil }
        await box.barrier?.value
        f.services.onSubmitted = nil
        XCTAssertFalse(coordinator.isProcessing)
        XCTAssertTrue(f.engine.takeRequests.isEmpty)
        guard case .cancelled(let stopped) = coordinator.outcome else { return XCTFail("Expected a stopped project") }
        XCTAssertEqual(stopped.first?.status, .cancelled)
        let id = try XCTUnwrap(stopped.first?.generationID)
        XCTAssertEqual(f.services.timeline, [.submitted(id), .failed(id, .cancelled)])
        if withReleaseHold {
            coordinator.resume(ttsEngine: store, audioPlayer: player, studioCoordinator: studio)
            XCTAssertFalse(coordinator.isProcessing)
            store.endRuntimeRelease(try XCTUnwrap(release))
        }
        coordinator.resume(ttsEngine: store, audioPlayer: player, studioCoordinator: studio)
        await waitUntil("the resumed project") { !coordinator.isProcessing }
        XCTAssertEqual(f.engine.takeRequests.first?.seed, f.plan.segments.first?.evidence.effectiveSubseed)
    }

    func testAProjectRunsOneTakePerSegmentInOrderAndAcceptsOneJoinedRow() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        XCTAssertTrue(coordinator.isProcessing)
        XCTAssertTrue(f.studio.isGenerating)
        XCTAssertEqual(coordinator.lastMode, .custom)
        await waitUntil("the project to finish") { !coordinator.isProcessing }

        guard case .completed(let segments, let joinedAudioPath, _) = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        // One ordinary streaming take per segment, in plan order, on its planned sub-seed.
        let takes = f.engine.takeRequests
        XCTAssertEqual(takes.map(\.text), f.request.lines)
        XCTAssertEqual(takes.map(\.seed), f.plan.segments.map { Optional($0.evidence.effectiveSubseed) })
        XCTAssertTrue(takes.allSatisfy { $0.shouldStream && $0.mode == .custom && $0.modelID == f.request.model.id })
        XCTAssertTrue(takes.allSatisfy { $0.longFormSegment == true }, "Segments keep trailing text (RF-21)")
        let generationIDs = takes.compactMap(\.generationID)
        XCTAssertEqual(Set(generationIDs).count, 3, "Every take has its own identity")
        // Each take is submitted only once the previous one completed.
        XCTAssertEqual(f.services.timeline, generationIDs.flatMap { id -> [LongFormFixtureServices.TimelineEvent] in
            [.submitted(id), .completed(id)]
        })
        XCTAssertEqual(f.hooks.finalizedGenerationIDs, generationIDs)
        XCTAssertEqual(f.services.persistenceCallers, Array(repeating: "IOSLongFormSegment", count: 3))
        XCTAssertEqual(segments.map(\.audioPath), takes.map { Optional($0.outputPath) })
        XCTAssertEqual(segments.map(\.generationID), generationIDs.map { Optional($0) })
        XCTAssertTrue(segments.allSatisfy { $0.qualityReport?.passed == true })

        // One joined History row next to the three segment rows, all in the project.
        let segmentRows = try rows(f, role: "segment")
        XCTAssertEqual(Set(segmentRows.map(\.audioPath)), Set(takes.map(\.outputPath)))
        XCTAssertEqual(
            Set(segmentRows.compactMap(\.seed)),
            Set(f.plan.segments.map { Int64(bitPattern: $0.evidence.effectiveSubseed) })
        )
        let joinedRows = try rows(f, role: "joined")
        XCTAssertEqual(joinedRows.map(\.audioPath), [joinedAudioPath])
        XCTAssertEqual(joinedRows.first?.text, f.request.lines.joined(separator: " "))
        XCTAssertEqual(try f.database.fetchAllGenerations().count, 4)
        XCTAssertTrue(
            try f.database.fetchAllGenerations().allSatisfy { $0.longFormProjectID == f.request.historyProjectID }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: joinedAudioPath))

        // The accepted manifest records every segment's identity, seed and QC.
        let candidate = try XCTUnwrap(f.services.acceptanceCandidates.last)
        XCTAssertEqual(f.services.acceptanceCandidates.count, 1)
        XCTAssertEqual(try Data(contentsOf: candidate.manifestURL), try candidate.manifest.canonicalJSONData())
        XCTAssertEqual(candidate.manifest.plan.planDigest, f.plan.evidence.planDigest)
        XCTAssertTrue(f.request.historyProjectID.hasPrefix(f.plan.evidence.planDigest + "."))
        XCTAssertEqual(
            candidate.manifestURL.lastPathComponent,
            "long_form_manifest_\(f.request.projectDigestPrefix)_\(f.request.projectStartID).json"
        )
        XCTAssertEqual(candidate.manifest.execution?.segments.map(\.qcPassed), [true, true, true])
        XCTAssertEqual(candidate.manifest.execution?.segments.map(\.generationID), generationIDs.map { Optional($0) })
        XCTAssertEqual(
            candidate.manifest.execution?.segments.map(\.effectiveSeed),
            f.plan.segments.map { Optional($0.evidence.effectiveSubseed) }
        )
        XCTAssertEqual(candidate.manifest.assembly?.segmentCount, 3)
        XCTAssertNil(candidate.manifest.replacements)
        XCTAssertEqual(candidate.ownedAudioURLs.map(\.path), [joinedAudioPath])

        // Live narration per take, then the joined output reaches the player and the dock.
        var expectedCalls: [LongFormFixturePlayer.Call] = [.beginGenerationPlayback]
        for id in generationIDs {
            expectedCalls.append(.setLivePreviewEstimate)
            expectedCalls.append(.prepareStreamingPreview(generationID: id))
        }
        expectedCalls.append(.finishGenerationPreview)
        expectedCalls.append(.completeStreamingPreview(audioPath: joinedAudioPath, shouldAutoPlay: false))
        XCTAssertEqual(f.player.calls, expectedCalls)
        XCTAssertEqual(f.hooks.acceptedJoinedPaths, [joinedAudioPath])
        XCTAssertEqual(f.hooks.successCount, 1)
        XCTAssertEqual(f.hooks.warningCount, 0)
        XCTAssertFalse(f.studio.isGenerating)
        XCTAssertNil(f.studio.errorMessage)
        XCTAssertEqual(f.studio.lastCompletedOutput?.audioURL.path, joinedAudioPath)
        XCTAssertEqual(f.studio.lastCompletedOutput?.transcript, f.request.lines.joined(separator: " "))
        XCTAssertFalse(coordinator.canResume)
        XCTAssertTrue(coordinator.canRegenerateSegments)
        XCTAssertEqual(coordinator.progress, IOSLongFormProgressSnapshot())
        XCTAssertFalse(f.store.hasActiveGeneration)
        XCTAssertFalse(f.store.hasSustainedPerformanceActivity, "The run released its fixed-refresh hold")
    }

    // MARK: - Cancellation and resume

    // MARK: - Heat pause (RF-48)

    /// A scripted thermal state for the heat pause: the readings it will
    /// return in order (the last one repeats), and what the run showed and
    /// had generated at each wait.
    @MainActor
    private final class ScriptedHeat {
        var readings: [ProcessInfo.ThermalState]
        private(set) var waits = 0
        private(set) var messagesWhileWaiting: [String] = []
        private(set) var takesStartedAtEachWait: [Int] = []
        var onWait: (@MainActor () -> Void)?
        /// The coordinator whose progress line is read at each wait.
        var coordinator: IOSLongFormCoordinator?

        init(_ readings: [ProcessInfo.ThermalState]) { self.readings = readings }

        func pause(
            takeCount: @escaping @MainActor () -> Int,
            maximumPause: Duration = .seconds(180)
        ) -> LongFormHeatPause {
            LongFormHeatPause(
                thermalState: { [self] in readings.count > 1 ? readings.removeFirst() : (readings.first ?? .nominal) },
                wait: { [self] _ in
                    await MainActor.run {
                        waits += 1
                        messagesWhileWaiting.append(coordinator?.progress.statusMessage ?? "")
                        takesStartedAtEachWait.append(takeCount())
                        onWait?()
                    }
                },
                pollInterval: .seconds(2),
                maximumPause: maximumPause
            )
        }
    }

    func testAHotDeviceHoldsTheNextSegmentUntilItCoolsAndSaysWhy() async throws {
        let f = try makeFixture()
        // Read once before segment 2 (hot), then twice more in the wait loop
        // (hot, hot), then cool for the rest of the run.
        let heat = ScriptedHeat([.serious, .critical, .serious, .fair])
        let made = f.makeCoordinator(heatPause: heat.pause(takeCount: { f.engine.takeRequests.count }))
        heat.coordinator = made

        made.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to finish") { !made.isProcessing }

        guard case .completed = made.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: made.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.map(\.text), f.request.lines, "every segment is still generated, in order")
        XCTAssertEqual(heat.waits, 2, "two hot readings in the wait loop, then it cooled")
        XCTAssertEqual(heat.takesStartedAtEachWait, [1, 1], "the pause sits between segments 1 and 2, never inside a take")
        XCTAssertEqual(
            heat.messagesWhileWaiting,
            Array(repeating: f.hooks.presentation.coolingDownBeforeSegment(2, total: 3), count: 2),
            "the progress line says why the run is waiting"
        )
    }

    func testTheFirstSegmentIsNeverHeldAndAHotDeviceStopsHoldingAtTheCeiling() async throws {
        let f = try makeFixture()
        // Hot for the whole run: the first take starts at once, and each
        // later segment waits out the ceiling (three two-second waits of six
        // seconds) and then starts anyway.
        let heat = ScriptedHeat([.critical])
        let made = f.makeCoordinator(
            heatPause: heat.pause(takeCount: { f.engine.takeRequests.count }, maximumPause: .seconds(6))
        )
        heat.coordinator = made

        made.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to finish") { !made.isProcessing }

        guard case .completed = made.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: made.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.count, 3)
        XCTAssertEqual(heat.takesStartedAtEachWait, [1, 1, 1, 2, 2, 2], "no wait before the first take; three per later segment")
    }

    func testStopDuringAHeatPauseCancelsTheProjectWithoutStartingTheNextTake() async throws {
        let f = try makeFixture()
        let heat = ScriptedHeat([.serious])
        let made = f.makeCoordinator(heatPause: heat.pause(takeCount: { f.engine.takeRequests.count }))
        heat.coordinator = made
        var stopAccepted: Bool?
        heat.onWait = {
            guard stopAccepted == nil else { return }
            stopAccepted = made.cancel(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        }

        made.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !made.isProcessing }

        XCTAssertEqual(stopAccepted, true)
        guard case .cancelled(let segments) = made.outcome else {
            return XCTFail("Expected a cancelled project, got \(String(describing: made.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.count, 1, "the held segment's take never starts")
        XCTAssertEqual(segments.filter(\.isSaved).count, 1, "the finished segment is kept")
        XCTAssertEqual(segments.dropFirst().map(\.status), [.cancelled, .cancelled], "the held segments are cancelled, not failed")
        XCTAssertEqual(f.services.timeline.count, 2, "only the finished take was submitted and completed")
        XCTAssertTrue(made.canResume, "a project stopped in a pause resumes like any other")
        // The stop request is recorded asynchronously, so the pause may poll
        // once more before it sees it: at most one further two-second wait.
        XCTAssertLessThanOrEqual(heat.waits, 2)
    }

    func testCancellingMidProjectKeepsTheSavedSegmentAndResumeFinishesWithoutRegeneratingIt() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.engine.heldTakes = [1]

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the second take to reach the engine") { f.engine.generateRequests.count == 2 }
        let barrier = try XCTUnwrap(coordinator.startCancellation(
            ttsEngine: f.store,
            audioPlayer: f.player,
            studioCoordinator: f.studio,
            reason: .user
        ))
        XCTAssertFalse(
            coordinator.cancel(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio),
            "A duplicate cancellation is rejected"
        )
        await barrier.value
        await waitUntil("the run to stop") { !coordinator.isProcessing }

        XCTAssertEqual(f.engine.cancellationReasons, [.user], "The engine barrier ends the held take")
        guard case .cancelled(let stopped) = coordinator.outcome else {
            return XCTFail("Expected a cancelled project, got \(String(describing: coordinator.outcome))")
        }
        let firstTake = f.engine.takeRequests[0]
        let cancelledTake = f.engine.takeRequests[1]
        XCTAssertEqual(stopped.map(\.status), [.saved(audioPath: firstTake.outputPath), .cancelled, .cancelled])
        XCTAssertEqual(f.engine.takeRequests.count, 2, "The third segment never reaches the engine")
        let cancelledID = try XCTUnwrap(cancelledTake.generationID)
        XCTAssertEqual(f.services.timeline.last, .failed(cancelledID, .cancelled))
        XCTAssertEqual(f.services.persistenceCallers.count, 1, "The cancelled take never reaches the History write")
        XCTAssertEqual(try f.database.fetchAllGenerations().map(\.audioPath), [firstTake.outputPath])
        XCTAssertTrue(f.services.acceptanceCandidates.isEmpty, "A cancelled project is never accepted")
        XCTAssertTrue(f.player.calls.contains(.abortLivePreview))
        XCTAssertFalse(f.studio.isGenerating)
        XCTAssertNil(f.studio.errorMessage)
        XCTAssertNil(f.studio.lastCompletedOutput)
        XCTAssertEqual(f.hooks.warningCount, 0, "A cancellation is not a failure")
        XCTAssertFalse(f.store.hasActiveGeneration)
        XCTAssertTrue(coordinator.canResume)

        f.engine.heldTakes = []
        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        XCTAssertTrue(coordinator.isProcessing)
        await waitUntil("the resumed project to finish") { !coordinator.isProcessing }

        guard case .completed(let segments, let joinedAudioPath, _) = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        let takes = f.engine.takeRequests
        let lines = f.request.lines
        XCTAssertEqual(takes.map(\.text), [lines[0], lines[1], lines[1], lines[2]], "Resume regenerates only what is missing")
        XCTAssertTrue(takes.allSatisfy { $0.longFormSegment == true }, "A resumed segment keeps trailing text (RF-21)")
        XCTAssertEqual(
            takes[2].seed,
            f.plan.segments[1].evidence.effectiveSubseed,
            "A stopped segment never failed on its seed, so its retake keeps the planned one"
        )
        XCTAssertEqual(segments[0], stopped[0], "The saved take is reused as it was")
        XCTAssertEqual(segments.map(\.audioPath), [firstTake.outputPath, takes[2].outputPath, takes[3].outputPath])
        XCTAssertTrue(segments.allSatisfy { $0.qualityReport?.passed == true }, "The reused take is verified again")
        XCTAssertEqual(Set(try rows(f, role: "segment").map(\.audioPath)), Set(segments.compactMap(\.audioPath)))
        XCTAssertEqual(try rows(f, role: "joined").map(\.audioPath), [joinedAudioPath])
        XCTAssertEqual(try f.database.fetchAllGenerations().count, 4)
        XCTAssertEqual(f.studio.lastCompletedOutput?.audioURL.path, joinedAudioPath)
        XCTAssertFalse(coordinator.canResume)
    }

    func testATakeThatFinishesAfterTheCancellationRequestNeverReachesHistory() async throws {
        let f = try makeFixture()
        f.engine.heldTakes = [1]
        let cancellation = IOSLongFormCancellationState()
        let attempt = try XCTUnwrap(f.studio.start(live: nil))
        let runner = f.makeRunner(cancellation: cancellation)
        let request = f.request
        let initialSegments = f.pendingSegments
        let studio = f.studio
        let box = LongFormOutcomeBox()
        let run = Task {
            box.outcome = await runner.run(
                request: request,
                initialSegments: initialSegments,
                priorReplacements: [],
                onProgress: { _ in },
                onSegmentsUpdated: { _ in },
                studioCoordinator: studio,
                studioAttempt: attempt
            )
        }
        await waitUntil("the second take to reach the engine") { f.engine.generateRequests.count == 2 }

        // The foreground-exit order (PA-15): the cancellation is recorded first,
        // and the engine still hands back the take it finished.
        cancellation.request()
        f.engine.releaseGeneration()
        await run.value

        guard case .cancelled(let segments) = box.outcome else {
            return XCTFail("Expected a cancelled project, got \(String(describing: box.outcome))")
        }
        let firstTake = f.engine.takeRequests[0]
        let finishedTake = f.engine.takeRequests[1]
        XCTAssertEqual(segments.map(\.status), [.saved(audioPath: firstTake.outputPath), .cancelled, .cancelled])
        XCTAssertFalse(FileManager.default.fileExists(atPath: finishedTake.outputPath), "The finished take is discarded")
        let finishedID = try XCTUnwrap(finishedTake.generationID)
        XCTAssertEqual(Array(f.services.timeline.suffix(2)), [.submitted(finishedID), .failed(finishedID, .cancelled)])
        XCTAssertEqual(f.hooks.finalizedGenerationIDs.last, finishedID)
        XCTAssertEqual(try f.database.fetchAllGenerations().map(\.audioPath), [firstTake.outputPath])
        XCTAssertEqual(f.engine.takeRequests.count, 2)
        XCTAssertEqual(f.player.calls.last, .abortLivePreview)
        XCTAssertFalse(f.store.hasSustainedPerformanceActivity)
    }

    // MARK: - Failed segments

    func testAFailedSegmentTakeStopsTheProjectWithItsMessage() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.engine.scriptedTakes = [1: .failure]

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !coordinator.isProcessing }

        let message = f.hooks.presentation.generationFailureMessage(LongFormFixtureEngineFailure())
        guard case .failed(let segments, let failure) = coordinator.outcome else {
            return XCTFail("Expected a failed project, got \(String(describing: coordinator.outcome))")
        }
        let firstTake = f.engine.takeRequests[0]
        XCTAssertEqual(failure, message)
        XCTAssertEqual(segments.map(\.status), [.saved(audioPath: firstTake.outputPath), .failed(message: message), .pending])
        XCTAssertEqual(f.engine.takeRequests.count, 2, "Nothing runs after the failed segment")
        let failedID = try XCTUnwrap(f.engine.takeRequests[1].generationID)
        XCTAssertEqual(Array(f.services.timeline.suffix(2)), [.submitted(failedID), .failed(failedID, .failed)])
        XCTAssertEqual(try f.database.fetchAllGenerations().map(\.audioPath), [firstTake.outputPath])
        XCTAssertTrue(f.services.acceptanceCandidates.isEmpty)
        XCTAssertEqual(f.studio.errorMessage, message)
        XCTAssertFalse(f.studio.isGenerating)
        XCTAssertNil(f.studio.lastCompletedOutput)
        XCTAssertEqual(f.hooks.warningCount, 1)
        XCTAssertEqual(f.hooks.successCount, 0)
        XCTAssertTrue(coordinator.canResume, "The saved segment keeps the project resumable")
    }

    func testASegmentThatFailsQCIsDiscardedAndStopsTheProject() async throws {
        let f = try makeFixture()
        f.engine.scriptedTakes = [1: .silence]

        let outcome = try await runProject(f)

        guard case .failed(let segments, let message) = outcome else {
            return XCTFail("Expected a failed project, got \(outcome)")
        }
        let report = try XCTUnwrap(segments[1].qualityReport)
        XCTAssertFalse(report.passed)
        // Interface-language copy, never the gate's English check ids (L14-05).
        XCTAssertEqual(message, f.hooks.presentation.segmentQCRejected(2))
        XCTAssertEqual(segments[1].status, .failed(message: message))
        XCTAssertFalse(message.contains("persisted_wav"))
        XCTAssertEqual(segments[0].qualityReport?.passed, true)
        XCTAssertEqual(segments[2].status, .pending)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: f.engine.takeRequests[1].outputPath),
            "The rejected take is deleted"
        )
        XCTAssertEqual(try f.database.fetchAllGenerations().map(\.audioPath), [f.engine.takeRequests[0].outputPath])
        XCTAssertEqual(f.engine.takeRequests.count, 2)
        XCTAssertEqual(f.player.calls.last, .abortLivePreview)
        XCTAssertTrue(f.services.acceptanceCandidates.isEmpty)
    }

    // MARK: - History acceptance

    func testAnInterruptedAcceptanceLeavesTheJoinedOutputToRecovery() async throws {
        let f = try makeFixture()
        f.services.acceptanceError = .interrupted

        let outcome = try await runProject(f)

        guard case .failed(let segments, let message) = outcome else {
            return XCTFail("Expected a failed project, got \(outcome)")
        }
        XCTAssertEqual(message, f.hooks.presentation.longFormAcceptanceInterrupted)
        XCTAssertEqual(segments.map(\.isSaved), [true, true, true], "The project stays resumable")
        let candidate = try XCTUnwrap(f.services.acceptanceCandidates.last)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: candidate.joined.audioPath),
            "Recovery owns the joined output and completes it after resume (PA-30)"
        )
        XCTAssertEqual(candidate.ownedAudioURLs.map(\.path), [candidate.joined.audioPath])
        XCTAssertTrue(f.hooks.acceptedJoinedPaths.isEmpty)
    }

    func testARefusedAcceptanceDiscardsTheJoinedCandidateAndKeepsTheSegments() async throws {
        let f = try makeFixture()
        f.services.acceptanceError = .invalidCandidate

        let outcome = try await runProject(f)

        guard case .failed(let segments, let message) = outcome else {
            return XCTFail("Expected a failed project, got \(outcome)")
        }
        XCTAssertEqual(message, f.hooks.presentation.longFormSaveFailed)
        let candidate = try XCTUnwrap(f.services.acceptanceCandidates.last)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.joined.audioPath), "The candidate is discarded")
        let segmentPaths = segments.compactMap(\.audioPath)
        XCTAssertEqual(segmentPaths.count, 3)
        XCTAssertTrue(segmentPaths.allSatisfy { FileManager.default.fileExists(atPath: $0) }, "Saved takes stay for Resume")
        XCTAssertTrue(try rows(f, role: "joined").isEmpty)
        XCTAssertEqual(try rows(f, role: "segment").count, 3)
    }

    // MARK: - Regeneration

    func testRegeneratingASegmentRecordsItsLineageAndSupersedesTheJoinedRow() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to finish") { !coordinator.isProcessing }
        guard case .completed(let original, let originalJoinedPath, _) = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }

        coordinator.regenerateSegment(index: 1, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        XCTAssertTrue(coordinator.isRegeneratingSegment)
        await waitUntil("the replacement to finish") { !coordinator.isProcessing }
        XCTAssertFalse(coordinator.isRegeneratingSegment)

        guard case .completed(let segments, let joinedAudioPath, _) = coordinator.outcome else {
            return XCTFail("Expected the replaced project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.count, 4, "Only the chosen segment is regenerated")
        let replacementTake = try XCTUnwrap(f.engine.takeRequests.last)
        XCTAssertEqual(replacementTake.text, f.request.lines[1])
        XCTAssertEqual(segments[0], original[0])
        XCTAssertEqual(segments[2], original[2])
        XCTAssertEqual(segments[1].audioPath, replacementTake.outputPath)
        XCTAssertNotEqual(joinedAudioPath, originalJoinedPath)

        // Replacement lineage: revision 2 on a fresh, recorded seed.
        XCTAssertEqual(coordinator.replacements.count, 1)
        let replacement = try XCTUnwrap(coordinator.replacements.first)
        XCTAssertEqual(replacement.segmentID, f.plan.segments[1].segmentID)
        XCTAssertEqual(replacement.revision, 2)
        XCTAssertTrue(replacement.qcPassed)
        XCTAssertEqual(replacementTake.seed, replacement.effectiveSeed)
        XCTAssertEqual(segments[1].historyRecord?.seed, Int64(bitPattern: replacement.effectiveSeed))
        let candidate = try XCTUnwrap(f.services.acceptanceCandidates.last)
        XCTAssertEqual(candidate.manifest.replacements, [replacement])
        XCTAssertEqual(try Data(contentsOf: candidate.manifestURL), try candidate.manifest.canonicalJSONData())

        // The new joined row supersedes the old one, and the replacement take the
        // one it replaced (U13): the project lists exactly its accepted takes,
        // and the replaced take stays in History on its own.
        let replacedTakePath = try XCTUnwrap(original[1].audioPath)
        XCTAssertEqual(try rows(f, role: "joined").map(\.audioPath), [joinedAudioPath])
        XCTAssertEqual(
            Set(try rows(f, role: "superseded").map(\.audioPath)),
            [originalJoinedPath, replacedTakePath]
        )
        XCTAssertEqual(Set(try rows(f, role: "segment").map(\.audioPath)), Set(segments.compactMap(\.audioPath)))
        XCTAssertEqual(try rows(f, role: "segment").count, f.plan.segments.count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacedTakePath), "History still references the replaced take")
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalJoinedPath))
        XCTAssertEqual(f.hooks.acceptedJoinedPaths, [originalJoinedPath, joinedAudioPath])
        XCTAssertEqual(f.studio.lastCompletedOutput?.audioURL.path, joinedAudioPath)
        XCTAssertTrue(coordinator.canRegenerateSegments)
    }

    /// F-01: deleting the saved voice a retained project reads ends its Resume
    /// and Regenerate; its History stays, and another voice's deletion leaves it.
    func testDeletingTheProjectsSavedVoiceReleasesItsRetainedProject() async throws {
        let f = try makeFixture()
        let base = f.request
        let request = IOSLongFormProjectRequest(
            mode: base.mode, model: base.model, plan: base.plan, voice: base.voice, emotion: base.emotion,
            deliveryInstructionCellID: base.deliveryInstructionCellID, languageHint: base.languageHint,
            voiceDescription: base.voiceDescription, refAudio: "/saved/voice-1.wav", refText: nil,
            preparedVoiceID: "voice-1"
        )
        let coordinator = f.makeCoordinator()
        coordinator.start(request: request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to finish") { !coordinator.isProcessing }
        XCTAssertTrue(coordinator.canRegenerateSegments)

        coordinator.releaseRetainedProject(usingSavedVoiceID: "voice-2")
        XCTAssertTrue(coordinator.canRegenerateSegments, "Another voice's deletion leaves the project")

        coordinator.releaseRetainedProject(usingSavedVoiceID: "voice-1")
        XCTAssertFalse(coordinator.canRegenerateSegments)
        XCTAssertFalse(coordinator.canResume)
        XCTAssertEqual(try rows(f, role: "joined").count, 1, "Its History stays")
    }

    /// U09: a regenerated take that fails its QC stops its own live preview,
    /// and the completed project stays as it was.
    func testARegeneratedTakeThatFailsQCStopsItsLivePreview() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to finish") { !coordinator.isProcessing }
        let original = coordinator.outcome
        f.engine.scriptedTakes = [3: .silence]

        coordinator.regenerateSegment(index: 1, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the replacement to stop") { !coordinator.isProcessing }

        let candidate = try XCTUnwrap(f.engine.takeRequests.last)
        XCTAssertEqual(f.engine.takeRequests.count, 4)
        XCTAssertEqual(f.player.calls.last, .abortLivePreview, "The rejected candidate's preview stops with it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.outputPath))
        XCTAssertEqual(coordinator.outcome, original, "The completed project is unchanged")
        XCTAssertEqual(f.studio.errorMessage, f.hooks.presentation.regeneratedQCRejected)
        XCTAssertTrue(coordinator.canRegenerateSegments)
        XCTAssertTrue(coordinator.replacements.isEmpty)
    }

    // MARK: - Retakes (U10)

    /// Sampling is seed-deterministic, so a failed segment retaken on the seed
    /// it failed on fails again. Each Resume derives a fresh seed from the
    /// failed one, records it, and keeps the segments already saved.
    func testResumeRetakesAFailedSegmentOnAFreshRecordedSeed() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.engine.scriptedTakes = [1: .silence, 2: .failure]
        let planned = f.plan.segments.map(\.evidence.effectiveSubseed)

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !coordinator.isProcessing }
        guard case .failed = coordinator.outcome else {
            return XCTFail("Expected a QC-failed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertTrue(coordinator.canResume)
        XCTAssertFalse(coordinator.canRegenerateSegments, "A missing segment is resumed, not regenerated")

        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the first resume to stop") { !coordinator.isProcessing }
        guard case .failed = coordinator.outcome else {
            return XCTFail("Expected the scripted engine failure, got \(String(describing: coordinator.outcome))")
        }

        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the second resume to finish") { !coordinator.isProcessing }
        guard case .completed(let segments, _, _) = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }

        let takes = f.engine.takeRequests
        let lines = f.request.lines
        let firstRetake = StudioRetakeSeed.after(planned[1])
        let secondRetake = StudioRetakeSeed.after(firstRetake)
        XCTAssertEqual(takes.map(\.text), [lines[0], lines[1], lines[1], lines[1], lines[2]])
        XCTAssertEqual(takes.map(\.seed), [planned[0], planned[1], firstRetake, secondRetake, planned[2]])
        XCTAssertNotEqual(firstRetake, planned[1])
        XCTAssertNotEqual(secondRetake, firstRetake, "Every retake draws again")

        // The seed actually used is recorded on the segment's History row and
        // in the accepted manifest, so the take stays reproducible.
        XCTAssertEqual(segments[1].historyRecord?.seed, Int64(bitPattern: secondRetake))
        let segmentRow = try XCTUnwrap(try rows(f, role: "segment").first { $0.audioPath == segments[1].audioPath })
        XCTAssertEqual(segmentRow.seed, Int64(bitPattern: secondRetake))
        let candidate = try XCTUnwrap(f.services.acceptanceCandidates.last)
        XCTAssertEqual(candidate.manifest.execution?.segments.map(\.effectiveSeed), [planned[0], secondRetake, planned[2]])
        XCTAssertEqual(try rows(f, role: "segment").count, 3, "The saved first segment was never generated again")
        XCTAssertEqual(try rows(f, role: "joined").count, 1)
    }

    /// A project whose joined output History refused has every segment saved:
    /// Resume would rebuild the same join, so it can regenerate a segment.
    func testAFailedProjectWithEverySegmentSavedCanRegenerateASegment() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.services.acceptanceError = .invalidCandidate

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !coordinator.isProcessing }
        guard case .failed(let stopped, _) = coordinator.outcome else {
            return XCTFail("Expected a failed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertTrue(stopped.allSatisfy(\.isSaved))
        XCTAssertTrue(coordinator.canResume)
        XCTAssertTrue(coordinator.canRegenerateSegments)

        f.services.acceptanceError = nil
        coordinator.regenerateSegment(index: 2, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the replacement to finish") { !coordinator.isProcessing }

        guard case .completed(let segments, let joinedAudioPath, _) = coordinator.outcome else {
            return XCTFail("Expected the replaced project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.count, 4)
        XCTAssertEqual(coordinator.replacements.map(\.segmentID), [f.plan.segments[2].segmentID])
        XCTAssertEqual(segments[2].audioPath, f.engine.takeRequests.last?.outputPath)
        XCTAssertEqual(try rows(f, role: "joined").map(\.audioPath), [joinedAudioPath])
        XCTAssertEqual(try rows(f, role: "segment").count, 3)
        XCTAssertFalse(coordinator.canResume)
    }

    // MARK: - Pinned seed (U11)

    func testAPinnedSeedPlansTheSameProjectOnTheSameSubseeds() throws {
        let pinned = try IOSLongFormCoordinator.plan(originalText: Self.script, baseSeed: 7)
        let again = try IOSLongFormCoordinator.plan(originalText: Self.script, baseSeed: 7)
        let other = try IOSLongFormCoordinator.plan(originalText: Self.script, baseSeed: 8)
        XCTAssertEqual(pinned.evidence.planDigest, again.evidence.planDigest)
        XCTAssertEqual(pinned.segments.map(\.evidence.effectiveSubseed), again.segments.map(\.evidence.effectiveSubseed))
        XCTAssertNotEqual(pinned.segments.map(\.evidence.effectiveSubseed), other.segments.map(\.evidence.effectiveSubseed))
    }

    /// The same script and pinned seed plan the same digest for any voice, so
    /// a new Generate on that plan is a project of its own: History keeps the
    /// earlier project whole, and the new one starts its own lineage.
    func testANewProjectOnTheSamePlanIdentityIsAProjectOfItsOwn() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the first project to finish") { !coordinator.isProcessing }
        coordinator.regenerateSegment(index: 0, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the replacement to finish") { !coordinator.isProcessing }
        guard case .completed(let first, let firstJoinedPath, _) = coordinator.outcome else {
            return XCTFail("Expected the replaced first project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(coordinator.replacements.count, 1)

        let second = IOSLongFormProjectRequest(
            mode: .custom,
            model: f.request.model,
            plan: f.plan,
            voice: "ryan",
            emotion: nil,
            deliveryInstructionCellID: nil,
            languageHint: "en",
            voiceDescription: nil,
            refAudio: nil,
            refText: nil,
            preparedVoiceID: nil
        )
        XCTAssertNotEqual(second.historyProjectID, f.request.historyProjectID)
        coordinator.start(request: second, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the second project to finish") { !coordinator.isProcessing }

        guard case .completed(let segments, let joinedAudioPath, _) = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertTrue(coordinator.replacements.isEmpty)
        XCTAssertNil(f.services.acceptanceCandidates.last?.manifest.replacements)
        XCTAssertEqual(
            Array(f.engine.takeRequests.suffix(3)).map(\.seed),
            f.plan.segments.map { Optional($0.evidence.effectiveSubseed) }
        )

        func projectRows(_ projectID: String, role: String) throws -> Set<String> {
            Set(try rows(f, role: role).filter { $0.longFormProjectID == projectID }.map(\.audioPath))
        }
        XCTAssertEqual(try projectRows(second.historyProjectID, role: "segment"), Set(segments.compactMap(\.audioPath)))
        XCTAssertEqual(try projectRows(second.historyProjectID, role: "joined"), [joinedAudioPath])
        XCTAssertEqual(
            try projectRows(f.request.historyProjectID, role: "segment"),
            Set(first.compactMap(\.audioPath)),
            "The earlier project keeps its own takes"
        )
        XCTAssertEqual(try projectRows(f.request.historyProjectID, role: "joined"), [firstJoinedPath])
        XCTAssertEqual(try rows(f, role: "superseded").count, 2, "Only what the earlier regeneration replaced")
        XCTAssertEqual(Set(f.services.acceptanceCandidates.map(\.manifestURL)).count, 2, "Each project keeps its manifest")
    }

    /// A take that passed QC and failed only to save did not fail on its
    /// seed: Resume retakes it on the same one, and the storage failure never
    /// overwrites the engine's completed boundary.
    func testATakeThatFailedOnlyToSaveKeepsItsSeedOnResume() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.services.persistOutcomes = [1: .unableToQueue]

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !coordinator.isProcessing }
        guard case .failed(_, let message) = coordinator.outcome else {
            return XCTFail("Expected a failed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(message, f.hooks.presentation.longFormSegmentHistoryFailed)
        let failedID = try XCTUnwrap(f.engine.takeRequests[1].generationID)
        XCTAssertFalse(f.services.timeline.contains(.failed(failedID, .failed)), "The completed take stays completed")

        f.services.persistOutcomes = [:]
        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the resumed project to finish") { !coordinator.isProcessing }
        guard case .completed = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        let takes = f.engine.takeRequests
        XCTAssertEqual(takes.count, 4)
        XCTAssertEqual(takes[2].text, f.request.lines[1])
        XCTAssertEqual(takes[2].seed, f.plan.segments[1].evidence.effectiveSubseed)
    }

    func testResumeRefusesChangedBytesAndRetainsTheOriginalSeedForRegeneration() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.services.persistOutcomes = [1: .queuedForRecovery]
        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the history queue to stop generation") { !coordinator.isProcessing }
        guard case .failed(let rows, _) = coordinator.outcome else { return XCTFail() }
        let file = URL(fileURLWithPath: try XCTUnwrap(rows[0].audioPath))
        var bytes = try Data(contentsOf: file)
        bytes.append(contentsOf: [0, 0])
        try bytes.write(to: file, options: .atomic)
        let missing = await IOSLongFormProjectRunner.publicationDigest(path: file.path + ".missing", receipt: nil)
        XCTAssertNil(missing)
        let lacksProof = await IOSLongFormProjectRunner.matchesPublication(path: file.path, digest: nil)
        XCTAssertFalse(lacksProof)

        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the changed take to be rejected") { !coordinator.isProcessing }
        guard case .failed(let stopped, let message) = coordinator.outcome else { return XCTFail() }
        XCTAssertEqual(message, f.hooks.presentation.oldSegmentQC)
        XCTAssertTrue(stopped[0].isFailed)
        XCTAssertTrue(stopped[1].isSaved)
        XCTAssertEqual(f.engine.takeRequests.count, 2)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        f.services.persistOutcomes = [:]
        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the replacement to finish") { !coordinator.isProcessing }
        guard case .completed = coordinator.outcome else { return XCTFail() }
        XCTAssertEqual(f.engine.takeRequests.count, 4)
        XCTAssertEqual(f.engine.takeRequests[0].seed, f.engine.takeRequests[2].seed)
        XCTAssertNotEqual(f.engine.takeRequests[0].outputPath, f.engine.takeRequests[2].outputPath)
    }

    /// A segment History write that lands only in the durable outbox keeps the
    /// take: the project stops with copy that says it is kept, and Resume
    /// reuses it.
    func testASegmentQueuedForHistoryIsKeptAndResumeReusesIt() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.services.persistOutcomes = [1: .queuedForRecovery]

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !coordinator.isProcessing }
        guard case .failed(let stopped, let message) = coordinator.outcome else {
            return XCTFail("Expected a stopped project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(message, f.hooks.presentation.longFormSegmentHistoryQueued)
        XCTAssertEqual(stopped.map(\.isSaved), [true, true, false])

        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the resumed project to finish") { !coordinator.isProcessing }
        guard case .completed = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.count, 3, "The queued take is reused")
        XCTAssertEqual(try rows(f, role: "segment").count, 3)
    }

    // MARK: - Script language (U03)

    /// G-02: a long-form clone project keeps the draft's audio-only intent on
    /// every segment, and a project that never stated it keeps the stored
    /// transcript (the CLI's `--voice`).
    func testCloneSegmentsCarryWhetherTheStoredTranscriptIsIgnored() throws {
        let f = try makeFixture()
        let plan = try LongFormPlanner.plan(
            spokenTextPlan: try SpokenTextPlanner.plan(originalText: "One sentence here. Another sentence there."),
            configuration: LongFormPlanningConfiguration(runtimeTokenLimit: 12, baseSeed: 3)
        )
        for ignores in [true, false] {
            let request = IOSLongFormProjectRequest(
                mode: .clone, model: f.request.model, plan: plan, voice: "Voice", emotion: nil,
                deliveryInstructionCellID: nil, languageHint: Qwen3SupportedLanguage.english.rawValue,
                voiceDescription: nil, refAudio: "/voices/Voice.wav", refText: nil, preparedVoiceID: "Voice",
                ignoresStoredTranscript: ignores)
            for index in request.lines.indices {
                let segment = request.makeGenerationRequest(
                    segmentIndex: index, outputPath: "/tmp/segment-\(index).wav", generationID: UUID())
                guard case .clone(let reference) = segment.payload else { return XCTFail("Expected a clone payload") }
                XCTAssertEqual(reference.ignoresStoredTranscript, ignores)
                XCTAssertEqual(reference.bypassesStoredTranscript, ignores)
            }
        }
    }

    /// Auto resolves one language over the whole script: a kanji-only heading
    /// isolated as its own segment is spoken in the script's Japanese, never
    /// detected on its own as Chinese. An explicit selection is kept.
    func testAutoResolvesOneLanguageForTheWholeScript() throws {
        let f = try makeFixture()
        let script = "第一章\n\n駅に着いた。もう夜だった。人がまだ多かった。私は静かに歩いた。"
        let plan = try LongFormPlanner.plan(
            spokenTextPlan: try SpokenTextPlanner.plan(originalText: script),
            configuration: LongFormPlanningConfiguration(runtimeTokenLimit: 12, baseSeed: 3)
        )
        func request(language: String) -> IOSLongFormProjectRequest {
            IOSLongFormProjectRequest(
                mode: .custom,
                model: f.request.model,
                plan: plan,
                voice: "ono_anna",
                emotion: nil,
                deliveryInstructionCellID: nil,
                languageHint: language,
                voiceDescription: nil,
                refAudio: nil,
                refText: nil,
                preparedVoiceID: nil
            )
        }

        let auto = request(language: Qwen3SupportedLanguage.auto.rawValue)
        XCTAssertEqual(auto.lines.first, "第一章", "The heading is a segment of its own")
        XCTAssertGreaterThan(auto.lines.count, 1)
        let hints = auto.lines.indices.map { index in
            auto.makeGenerationRequest(
                segmentIndex: index,
                outputPath: "/tmp/segment-\(index).wav",
                generationID: UUID()
            ).languageHint
        }
        XCTAssertEqual(hints, Array(repeating: Qwen3SupportedLanguage.japanese.rawValue, count: auto.lines.count))
        XCTAssertEqual(
            auto.makeGenerationRequest(segmentIndex: 0, outputPath: "/tmp/segment-0.wav", generationID: UUID())
                .longFormSegment,
            true,
            "A segment keeps the trailing-text layout (RF-21)"
        )

        let french = request(language: Qwen3SupportedLanguage.french.rawValue)
        XCTAssertEqual(french.languageHint, Qwen3SupportedLanguage.french.rawValue, "An explicit selection is kept")
    }

    // MARK: - Stop during save (U24)

    /// A Stop accepted while a finished take is being checked wins: nothing
    /// is queued for History yet, so the take is discarded.
    func testAStopAcceptedWhileATakeIsCheckedDiscardsIt() async throws {
        let f = try makeFixture()
        let cancellation = IOSLongFormCancellationState()
        f.services.onRecordCompleted = { index in
            if index == 1 { cancellation.request() }
        }

        let outcome = try await runProject(f, cancellation: cancellation)

        guard case .cancelled(let segments) = outcome else {
            return XCTFail("Expected a cancelled project, got \(outcome)")
        }
        let firstTake = f.engine.takeRequests[0]
        let checkedTake = f.engine.takeRequests[1]
        XCTAssertEqual(segments.map(\.status), [.saved(audioPath: firstTake.outputPath), .cancelled, .cancelled])
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkedTake.outputPath), "The checked take is discarded")
        XCTAssertEqual(f.services.persistenceCallers.count, 1, "The stopped take never reaches the History write")
        XCTAssertEqual(try f.database.fetchAllGenerations().map(\.audioPath), [firstTake.outputPath])
        XCTAssertEqual(f.engine.takeRequests.count, 2)
        XCTAssertEqual(f.player.calls.last, .abortLivePreview)
    }

    /// A Stop that cancels a segment's History write leaves the row in the
    /// durable outbox, which commits it: the project keeps that take, and
    /// Resume reuses it instead of saving the segment a second time.
    func testAStopDuringASegmentHistoryWriteKeepsTheTakeAndResumeReusesIt() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        let box = LongFormBarrierBox()
        let store = f.store
        let player = f.player
        let studio = f.studio
        f.services.persistOutcomes = [1: .queuedForRecovery]
        f.services.onPersist = { index in
            guard index == 1 else { return }
            box.barrier = coordinator.startCancellation(
                ttsEngine: store,
                audioPlayer: player,
                studioCoordinator: studio,
                reason: .user
            )
        }

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !coordinator.isProcessing }
        await box.barrier?.value
        XCTAssertNotNil(box.barrier, "The Stop was accepted")

        guard case .cancelled(let stopped) = coordinator.outcome else {
            return XCTFail("Expected a cancelled project, got \(String(describing: coordinator.outcome))")
        }
        let takes = f.engine.takeRequests
        XCTAssertEqual(stopped.map(\.status), [
            .saved(audioPath: takes[0].outputPath),
            .saved(audioPath: takes[1].outputPath),
            .cancelled,
        ])
        XCTAssertFalse(f.studio.isGenerating)

        f.services.onPersist = nil
        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the resumed project to finish") { !coordinator.isProcessing }

        guard case .completed(let segments, let joinedAudioPath, _) = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.count, 3, "Resume generates only the segment that never ran")
        XCTAssertEqual(segments[1], stopped[1], "The take the outbox holds is reused as it was")
        let segmentRows = try rows(f, role: "segment")
        XCTAssertEqual(segmentRows.count, 3, "One History row per segment")
        XCTAssertEqual(Set(segmentRows.map(\.audioPath)), Set(segments.compactMap(\.audioPath)))
        XCTAssertEqual(try rows(f, role: "joined").map(\.audioPath), [joinedAudioPath])
    }

    /// The single-take rule (A1-01) on long-form: once History accepts the
    /// joined project, a Stop is refused, so the project the user hears about
    /// is the one History holds.
    func testAStopDuringHistoryAcceptanceIsRefusedAndTheProjectCompletes() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        f.services.holdsAcceptance = true

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("History acceptance to start") { f.services.isHoldingAcceptance }

        XCTAssertNil(
            coordinator.startCancellation(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio, reason: .user),
            "A Stop is refused while History accepts the project"
        )
        XCTAssertNil(
            coordinator.startCancellation(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio, reason: .shutdown),
            "So is leaving the foreground"
        )
        XCTAssertFalse(coordinator.cancel(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio))
        f.services.releaseAcceptance()
        await waitUntil("the project to finish") { !coordinator.isProcessing }

        guard case .completed(_, let joinedAudioPath, _) = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(try rows(f, role: "joined").map(\.audioPath), [joinedAudioPath])
        XCTAssertEqual(f.studio.lastCompletedOutput?.audioURL.path, joinedAudioPath)
        XCTAssertNil(f.studio.errorMessage)
        XCTAssertTrue(f.engine.cancellationReasons.isEmpty)
        XCTAssertFalse(f.player.calls.contains(.abortLivePreview))
        XCTAssertEqual(f.player.calls.last, .completeStreamingPreview(audioPath: joinedAudioPath, shouldAutoPlay: false))
    }

    /// A Stop accepted before History acceptance begins wins: the project
    /// stops, never fails, and History holds no joined row.
    func testAStopBeforeHistoryAcceptanceCancelsTheProjectAndSavesNoJoinedRow() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        let box = LongFormBarrierBox()
        let store = f.store
        let player = f.player
        let studio = f.studio
        f.player.onFinishGenerationPreview = {
            box.barrier = coordinator.startCancellation(
                ttsEngine: store,
                audioPlayer: player,
                studioCoordinator: studio,
                reason: .user
            )
        }

        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the project to stop") { !coordinator.isProcessing }
        await box.barrier?.value
        XCTAssertNotNil(box.barrier, "The Stop was accepted")

        guard case .cancelled(let segments) = coordinator.outcome else {
            return XCTFail("Expected a cancelled project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertTrue(segments.allSatisfy(\.isSaved), "The saved takes stay for Resume")
        XCTAssertTrue(f.services.acceptanceCandidates.isEmpty, "History acceptance never starts")
        XCTAssertTrue(try rows(f, role: "joined").isEmpty)
        XCTAssertNil(f.studio.errorMessage)
        XCTAssertNil(f.studio.lastCompletedOutput)
        XCTAssertFalse(f.studio.isGenerating)
        XCTAssertTrue(coordinator.canResume)
    }

    // MARK: - Mac Saved Voices delete (BKL-13)

    /// The fixture's project carrying the saved voice `voiceID`, as a Clone
    /// project started on a saved voice does; only its identity matters here.
    private static func savedVoiceRequest(
        _ base: IOSLongFormProjectRequest,
        voiceID: String
    ) -> IOSLongFormProjectRequest {
        IOSLongFormProjectRequest(
            mode: base.mode, model: base.model, plan: base.plan, voice: base.voice, emotion: base.emotion,
            deliveryInstructionCellID: base.deliveryInstructionCellID, languageHint: base.languageHint,
            voiceDescription: base.voiceDescription, refAudio: "/saved/\(voiceID).wav", refText: nil,
            preparedVoiceID: voiceID
        )
    }

    /// A running project reads its saved voice again for every segment, and
    /// between two segments no take is active for the engine to refuse the
    /// delete by: the Mac delete waits all the same, and neither the voice nor
    /// the project changes.
    func testTheMacDeleteWaitsForAProjectBetweenItsTakes() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        let store = f.store
        let probe = MacSavedVoiceDeletionProbe()
        f.services.onPersist = { index in
            guard index == 0 else { return }
            // The first take has returned and the second has not started.
            probe.sawActiveTake = store.hasActiveGeneration
            probe.sawProjectRunning = coordinator.isProcessing
            do {
                try await MacSavedVoiceDeletion(engine: store, longForm: coordinator, isLineBatchProcessing: false, isStudioTakeRunning: false)
                    .delete(voiceID: "voice-1")
            } catch let refusal as MacSavedVoiceDeletion.Refusal {
                probe.refusal = refusal
            } catch {
                XCTFail("Expected the delete to wait, got \(error)")
            }
        }

        coordinator.start(
            request: Self.savedVoiceRequest(f.request, voiceID: "voice-1"),
            ttsEngine: f.store,
            audioPlayer: f.player,
            studioCoordinator: f.studio
        )
        await waitUntil("the project to finish") { !coordinator.isProcessing }

        XCTAssertEqual(probe.sawActiveTake, false, "No take is active between two segments")
        XCTAssertEqual(probe.sawProjectRunning, true)
        XCTAssertEqual(probe.refusal, .generationUsingVoices)
        XCTAssertTrue(f.engine.deletedVoiceIDs.isEmpty, "The delete never reached the engine")
        guard case .completed = coordinator.outcome else {
            return XCTFail("Expected a completed project, got \(String(describing: coordinator.outcome))")
        }
        XCTAssertEqual(f.engine.takeRequests.count, 3)
        XCTAssertTrue(coordinator.canRegenerateSegments, "The project keeps its voice")
    }

    /// A Mac line batch reads its saved voice for every line, between which no
    /// take is active either: the delete waits while it runs.
    func testTheMacDeleteWaitsForARunningLineBatch() async throws {
        let f = try makeFixture()
        let deletion = MacSavedVoiceDeletion(
            engine: f.store,
            longForm: f.makeCoordinator(),
            isLineBatchProcessing: true,
            isStudioTakeRunning: false
        )
        XCTAssertFalse(f.store.hasActiveGeneration)
        XCTAssertTrue(deletion.isGenerationUsingVoices)

        do {
            try await deletion.delete(voiceID: "voice-1")
            XCTFail("The delete must wait for the line batch")
        } catch {
            XCTAssertEqual(error as? MacSavedVoiceDeletion.Refusal, .generationUsingVoices)
        }
        XCTAssertTrue(f.engine.deletedVoiceIDs.isEmpty)
    }

    /// A Studio Clone take primes its saved voice before the engine reserves
    /// the take, so no take is active yet: the delete waits all the same.
    func testTheMacDeleteWaitsForAStudioTakeTheEngineHasNotReserved() async throws {
        let f = try makeFixture()
        let deletion = MacSavedVoiceDeletion(
            engine: f.store,
            longForm: f.makeCoordinator(),
            isLineBatchProcessing: false,
            isStudioTakeRunning: true
        )
        XCTAssertFalse(f.store.hasActiveGeneration)
        XCTAssertTrue(deletion.isGenerationUsingVoices)

        do {
            try await deletion.delete(voiceID: "voice-1")
            XCTFail("The delete must wait for the Studio take")
        } catch {
            XCTAssertEqual(error as? MacSavedVoiceDeletion.Refusal, .generationUsingVoices)
        }
        XCTAssertTrue(f.engine.deletedVoiceIDs.isEmpty)
    }

    /// Once the Mac deletes the saved voice a retained project reads, the
    /// project can neither resume nor regenerate a segment, and its History
    /// stays; a delete the engine refused, or another voice's, leaves it.
    func testTheMacDeleteReleasesTheRetainedProjectThatReadsTheVoice() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        // History refuses the joined output, so the stopped project has every
        // segment saved and could both resume and regenerate one (U10).
        f.services.acceptanceError = .invalidCandidate
        coordinator.start(
            request: Self.savedVoiceRequest(f.request, voiceID: "voice-1"),
            ttsEngine: f.store,
            audioPlayer: f.player,
            studioCoordinator: f.studio
        )
        await waitUntil("the project to stop") { !coordinator.isProcessing }
        XCTAssertTrue(coordinator.canResume)
        XCTAssertTrue(coordinator.canRegenerateSegments)
        f.services.acceptanceError = nil

        let deletion = MacSavedVoiceDeletion(engine: f.store, longForm: coordinator, isLineBatchProcessing: false, isStudioTakeRunning: false)
        XCTAssertFalse(deletion.isGenerationUsingVoices)
        f.engine.voiceDeletionError = LongFormFixtureEngineFailure()
        do {
            try await deletion.delete(voiceID: "voice-1")
            XCTFail("The engine refused the delete")
        } catch {
            XCTAssertNil(error as? MacSavedVoiceDeletion.Refusal)
        }
        XCTAssertTrue(coordinator.canResume, "A voice the engine kept keeps its project")

        f.engine.voiceDeletionError = nil
        try await deletion.delete(voiceID: "voice-2")
        XCTAssertTrue(coordinator.canResume, "Another voice's deletion leaves the project")
        XCTAssertTrue(coordinator.canRegenerateSegments)

        try await deletion.delete(voiceID: "voice-1")
        XCTAssertEqual(f.engine.deletedVoiceIDs, ["voice-2", "voice-1"])
        XCTAssertFalse(coordinator.canResume)
        XCTAssertFalse(coordinator.canRegenerateSegments)
        coordinator.resume(ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        coordinator.regenerateSegment(index: 0, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        XCTAssertFalse(coordinator.isProcessing, "Neither starts on the deleted voice")
        XCTAssertEqual(f.engine.takeRequests.count, 3)
        XCTAssertEqual(try rows(f, role: "segment").count, 3, "Its History stays")
    }

    // MARK: - Pre-watermark Fast QC reuse (RF-69)

    /// RF-69: freshly generated long-form segments consume `result.audioQC`
    /// directly instead of re-scoring the post-watermark WAV without
    /// `speakingRateText`, while preserving the file-based fallback when
    /// `result.audioQC` is nil.
    func testRunConsumesResultAudioQCWithoutReevaluatingPublishedWAV() async throws {
        let f = try makeFixture()
        let warnQC = AudioQCReport(
            verdict: .warn,
            flags: ["speaking_rate_slow"],
            rmsDBFS: -18.0,
            dcOffset: 0.0,
            peak: 0.5,
            clippedSamples: 0,
            hotSamples: 0,
            nonFiniteSamples: 0,
            clickEvents: 0,
            longestSilenceMS: 123,
            durationSeconds: 1.25,
            speakingRateTextUnits: 20,
            secondsPerTextUnit: 0.25
        )
        f.engine.scriptedAudioQC = [0: warnQC]

        let outcome = try await runProject(f)
        guard case .completed(let segments, _, _) = outcome else {
            return XCTFail("Expected a completed project, got \(outcome)")
        }
        XCTAssertEqual(segments[0].qualityReport?.passed, true)
        XCTAssertEqual(segments[0].qualityReport?.warnings, ["speaking_rate_slow"])
        XCTAssertEqual(segments[0].qualityReport?.metrics["longest_silence_ms"], 123)
        XCTAssertEqual(segments[1].qualityReport?.passed, true, "nil audioQC falls back to persisted-WAV QC")
        XCTAssertEqual(segments[1].qualityReport?.warnings, [])
        let manifest = try XCTUnwrap(f.services.acceptanceCandidates.last?.manifest)
        XCTAssertEqual(manifest.execution?.segments.first?.qcWarnings, ["speaking_rate_slow"])

        // A failing pre-watermark `result.audioQC` rejects the segment even
        // when the WAV on disk would pass file-only re-evaluation.
        let failingFixture = try makeFixture()
        failingFixture.engine.scriptedTakes = [0: .speech]
        failingFixture.engine.scriptedAudioQC = [
            0: AudioQCReport(
                verdict: .fail,
                flags: ["speaking_rate_fast"],
                rmsDBFS: -16.0,
                dcOffset: 0.0,
                peak: 0.5,
                clippedSamples: 0,
                hotSamples: 0,
                nonFiniteSamples: 0,
                clickEvents: 0,
                longestSilenceMS: 0,
                durationSeconds: 0.2
            ),
        ]
        let rejected = try await runProject(failingFixture)
        guard case .failed(let failedSegments, let message) = rejected else {
            return XCTFail("Expected QC failure from result.audioQC, got \(rejected)")
        }
        XCTAssertEqual(message, failingFixture.hooks.presentation.segmentQCRejected(1))
        XCTAssertEqual(failedSegments[0].qualityReport?.passed, false)
        XCTAssertEqual(failedSegments[0].qualityReport?.checks.first?.message, "speaking_rate_fast")
        let rejectedPath = try XCTUnwrap(failingFixture.engine.takeRequests.first?.outputPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejectedPath))
    }

    /// RF-69: `regenerateSegment` consumes `result.audioQC` when present for
    /// both warnings (recording them in replacement evidence) and rejections.
    func testRegenerateSegmentConsumesResultAudioQCWithoutReevaluatingPublishedWAV() async throws {
        let f = try makeFixture()
        let coordinator = f.makeCoordinator()
        coordinator.start(request: f.request, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the initial project to finish") { !coordinator.isProcessing }

        let warnQC = AudioQCReport(
            verdict: .warn,
            flags: ["speaking_rate_slow"],
            rmsDBFS: -18.5,
            dcOffset: 0.0,
            peak: 0.5,
            clippedSamples: 0,
            hotSamples: 0,
            nonFiniteSamples: 0,
            clickEvents: 0,
            longestSilenceMS: 210,
            durationSeconds: 2.0
        )
        f.engine.scriptedTakes[3] = .speech
        f.engine.scriptedAudioQC[3] = warnQC
        coordinator.regenerateSegment(index: 1, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the warned replacement to finish") { !coordinator.isProcessing }

        XCTAssertEqual(coordinator.segments[1].qualityReport?.warnings, ["speaking_rate_slow"])
        XCTAssertEqual(coordinator.replacements.last?.qcWarnings, ["speaking_rate_slow"])
        let acceptedAfterWarn = coordinator.outcome

        let failQC = AudioQCReport(
            verdict: .fail,
            flags: ["speaking_rate_fast"],
            rmsDBFS: -16.0,
            dcOffset: 0.0,
            peak: 0.5,
            clippedSamples: 0,
            hotSamples: 0,
            nonFiniteSamples: 0,
            clickEvents: 0,
            longestSilenceMS: 0,
            durationSeconds: 0.2
        )
        f.engine.scriptedTakes[4] = .speech
        f.engine.scriptedAudioQC[4] = failQC
        coordinator.regenerateSegment(index: 1, ttsEngine: f.store, audioPlayer: f.player, studioCoordinator: f.studio)
        await waitUntil("the rejected replacement to stop") { !coordinator.isProcessing }

        XCTAssertEqual(coordinator.outcome, acceptedAfterWarn, "The prior accepted project stays untouched")
        XCTAssertEqual(f.studio.errorMessage, f.hooks.presentation.regeneratedQCRejected)
        XCTAssertEqual(coordinator.replacements.count, 1)
    }
}
