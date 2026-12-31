import Combine
import Foundation
@testable import QwenVoiceCore
import VocelloDesktopCore
import VocelloQwen3Core
import VocelloSharedPolicies
import Synchronization
import XCTest
import os

/// Thrown by `StoreFixtureEngine` when a test makes its cancellation barrier fail.
private struct StoreFixtureCancellationFailure: Error {}

/// Thrown by `StoreFixtureEngine` for work these tests never route to the engine.
private struct StoreFixtureUnexpectedCall: Error {}

/// App-memory headroom reported by the store's injected snapshot provider, in MiB.
/// With `IOSMemoryBudgetPolicy.iPhoneShippingDefault`, 768 MiB or more is healthy,
/// 384..<768 MiB guarded and less than 384 MiB critical. Shared with
/// `IOSLongFormProjectRunnerTests`.
final class MemoryHeadroomDial: Sendable {
    static let healthy: UInt64 = 4_096
    static let guarded: UInt64 = 512
    static let critical: UInt64 = 128

    private let megabytes: OSAllocatedUnfairLock<UInt64>

    init(megabytes: UInt64) {
        self.megabytes = OSAllocatedUnfairLock(initialState: megabytes)
    }

    func set(_ value: UInt64) {
        megabytes.withLock { $0 = value }
    }

    func snapshot() -> IOSMemorySnapshot {
        let headroom = megabytes.withLock { $0 }
        return IOSMemorySnapshot(
            processRole: .app,
            totalDeviceRAMBytes: 8 * 1_073_741_824,
            availableHeadroomBytes: headroom * 1_048_576,
            residentBytes: nil,
            physFootprintBytes: nil,
            compressedBytes: nil,
            gpuAllocatedBytes: nil,
            gpuRecommendedWorkingSetBytes: nil,
            hasUnifiedMemory: true
        )
    }
}

/// A fake engine host behind the real `AnyTTSEngineBackend` and `TTSEngineStore`.
/// It records every call that reaches it and can hold a generation open until the
/// test releases or cancels it, so the store's ownership is observable mid-take.
/// `IOSLongFormProjectRunnerTests` subclasses it to write each take's WAV.
@MainActor
class StoreFixtureEngine: TTSEngineRuntimeControlling, ActiveGenerationCancellable {
    struct BandTransition: Equatable {
        let from: IOSMemoryPressureBand
        let to: IOSMemoryPressureBand
    }

    let modelRegistry: any ModelRegistry
    @Published var loadState: EngineLoadState = .idle
    @Published var clonePreparationState: ClonePreparationState = .idle
    @Published var latestEvent: GenerationEvent?
    @Published var isReady = true
    @Published var visibleErrorMessage: String?

    var unsupportedModes: Set<GenerationMode> = []
    var holdsGeneration = false
    var failsCancellation = false
    private(set) var generateRequests: [GenerationRequest] = []
    private(set) var loadedModelIDs: [String] = []
    private(set) var cancellationReasons: [GenerationCancellationReason] = []
    private(set) var trimLevels: [NativeMemoryTrimLevel] = []
    private(set) var proactiveWarmAllowances: [Bool] = []
    private(set) var bandTransitions: [BandTransition] = []
    private(set) var prewarmCount = 0
    private(set) var prefetchCount = 0
    private(set) var ensureLoadedCount = 0
    private(set) var clonePrimeCount = 0
    private(set) var proactiveWorkCancellationCount = 0
    private(set) var clearGenerationActivityCount = 0
    private var pendingGeneration: CheckedContinuation<GenerationResult, any Error>?
    private var pendingRequest: GenerationRequest?
    /// A prefetch that loads the model as the real engine does: `.starting`
    /// while it runs, `.loaded` when it ends.
    var prefetchLoadsModel = false
    /// Holds a prefetch open until `releasePrefetch()`.
    var holdsPrefetch = false
    private var pendingPrefetch: CheckedContinuation<Void, Never>?
    /// Whether the calling task was cancelled when each prefetch ended.
    private(set) var prefetchSawCancellation: [Bool] = []

    var isHoldingPrefetch: Bool { pendingPrefetch != nil }

    func releasePrefetch() {
        let pending = pendingPrefetch
        pendingPrefetch = nil
        pending?.resume()
    }

    init(modelRegistry: any ModelRegistry) {
        self.modelRegistry = modelRegistry
    }

    static func unsupportedReason(for mode: GenerationMode) -> String {
        "fixture refuses \(mode.rawValue)"
    }

    /// Completes the held generation with its successful result.
    func releaseGeneration() {
        guard let pendingGeneration, let pendingRequest else { return }
        self.pendingGeneration = nil
        self.pendingRequest = nil
        pendingGeneration.resume(returning: Self.result(for: pendingRequest))
    }

    private static func result(for request: GenerationRequest) -> GenerationResult {
        GenerationResult(
            audioPath: request.outputPath,
            durationSeconds: 1,
            streamSessionDirectory: nil,
            usedStreaming: false
        )
    }

    func supportDecision(for request: GenerationRequest) -> GenerationSupportDecision {
        unsupportedModes.contains(request.mode)
            ? .unsupported(reason: Self.unsupportedReason(for: request.mode))
            : .supported(.nativeMLX)
    }

    func start() {}
    func stop() {}
    func initialize(appSupportDirectory: URL) async throws {}
    func ping() async throws -> Bool { true }

    func loadModel(id: String) async throws {
        loadedModelIDs.append(id)
    }

    /// Holds an unload open until `releaseUnload()`.
    var holdsUnload = false
    private var pendingUnload: CheckedContinuation<Void, Never>?
    private(set) var unloadCount = 0

    var isHoldingUnload: Bool { pendingUnload != nil }

    func releaseUnload() {
        let pending = pendingUnload
        pendingUnload = nil
        pending?.resume()
    }

    func unloadModel() async throws {
        unloadCount += 1
        if holdsUnload {
            await withCheckedContinuation { pendingUnload = $0 }
        }
        loadState = .idle
    }

    func prepareAudio(_ request: AudioPreparationRequest) async throws -> AudioNormalizationResult {
        throw StoreFixtureUnexpectedCall()
    }

    func ensureModelLoadedIfNeeded(id: String) async { ensureLoadedCount += 1 }
    func prewarmModelIfNeeded(for request: GenerationRequest) async { prewarmCount += 1 }
    func ensureCloneReferencePrimed(modelID: String, reference: CloneReference) async throws { clonePrimeCount += 1 }
    func cancelClonePreparationIfNeeded() async {}
    var onCancelProactiveWork: (() async -> Void)?
    func cancelProactiveModelWork() async {
        proactiveWorkCancellationCount += 1
        await onCancelProactiveWork?()
    }

    func generate(_ request: GenerationRequest) async throws -> GenerationResult {
        generateRequests.append(request)
        guard holdsGeneration else { return Self.result(for: request) }
        pendingRequest = request
        return try await withCheckedThrowingContinuation { continuation in
            pendingGeneration = continuation
        }
    }

    func cancelActiveGeneration(reason: GenerationCancellationReason) async throws {
        cancellationReasons.append(reason)
        if failsCancellation {
            throw StoreFixtureCancellationFailure()
        }
        if let pendingGeneration {
            self.pendingGeneration = nil
            pendingRequest = nil
            pendingGeneration.resume(throwing: CancellationError())
        }
    }

    func listPreparedVoices() async throws -> [PreparedVoice] { [] }

    func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?
    ) async throws -> PreparedVoiceCandidate {
        throw StoreFixtureUnexpectedCall()
    }

    func commitPreparedVoiceCandidate(id: UUID) async throws -> PreparedVoice {
        throw StoreFixtureUnexpectedCall()
    }

    func discardPreparedVoiceCandidate(id: UUID) async throws {}

    func enrollPreparedVoice(name: String, audioPath: String, transcript: String?) async throws -> PreparedVoice {
        throw StoreFixtureUnexpectedCall()
    }

    func deletePreparedVoice(id: String) async throws {}

    func importReferenceAudio(from sourceURL: URL) throws -> ImportedReferenceAudio {
        throw StoreFixtureUnexpectedCall()
    }

    func exportGeneratedAudio(from sourceURL: URL, to destinationURL: URL) throws -> ExportedDocument {
        throw StoreFixtureUnexpectedCall()
    }

    func clearGenerationActivity() { clearGenerationActivityCount += 1 }
    func clearVisibleError() { visibleErrorMessage = nil }

    func prefetchInteractiveReadinessIfNeeded(
        for request: GenerationRequest
    ) async -> InteractivePrefetchDiagnostics? {
        prefetchCount += 1
        if prefetchLoadsModel {
            loadState = .starting
        }
        if holdsPrefetch {
            await withCheckedContinuation { pendingPrefetch = $0 }
        }
        let cancelled = Task.isCancelled
        prefetchSawCancellation.append(cancelled)
        if prefetchLoadsModel {
            // As MLXTTSEngine does when the runtime holds no weights, a cold
            // load cancelled from .starting reports .idle.
            loadState = cancelled ? .idle : .loaded(modelID: request.modelID)
        }
        // As MLXTTSEngine does, a warm that ran reports its diagnostics and a
        // cancelled one reports none.
        return cancelled ? nil : InteractivePrefetchDiagnostics(timingsMS: [:], booleanFlags: [:], requestKey: nil)
    }

    func setVisibleError(_ message: String?) { visibleErrorMessage = message }

    func setAllowsProactiveWarmOperations(_ allow: Bool) {
        proactiveWarmAllowances.append(allow)
    }

    func recordApplicationMemoryWarning(reason: String) async {}

    func recordMemoryBudgetTransition(
        from previousBand: IOSMemoryPressureBand,
        to currentBand: IOSMemoryPressureBand,
        reason: String
    ) async {
        bandTransitions.append(BandTransition(from: previousBand, to: currentBand))
    }

    func trimMemory(level: NativeMemoryTrimLevel, reason: String) async {
        trimLevels.append(level)
    }
}

/// The streaming shape of every production engine (`MLXTTSEngine`): the store
/// skips its snapshot chunk forwarding for it.
@MainActor
private final class StreamingStoreFixtureEngine: StoreFixtureEngine, nonisolated TTSEngineEventStreaming {
    /// The events of every generation, in order.
    nonisolated let streamed = Mutex<[GenerationEvent]>([])

    nonisolated func events(for generationID: UUID) -> AsyncStream<GenerationEvent> {
        let events = streamed.withLock { $0 }
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }
}

@MainActor
private final class SnapshotRecorder {
    var snapshots: [TTSEngineFrontendState] = []
}

/// PA-19: the shared engine store both apps host, driven through the real
/// `AnyTTSEngineBackend` over a fake engine. Covers generation ownership and
/// admission, typed cancellation through the engine barrier, memory admission and
/// post-generation trim, proactive-warm gating, critical-pressure relief and the
/// frontend state the shells read.
@MainActor
final class TTSEngineStoreTests: XCTestCase {
    private var contractURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
    }

    private func makeEngine() throws -> StoreFixtureEngine {
        StoreFixtureEngine(modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL))
    }

    private func makeStore<Engine: TTSEngine & AnyObject>(
        engine: Engine,
        dial: MemoryHeadroomDial
    ) -> TTSEngineStore {
        let backend = AnyTTSEngineBackend(
            engine: engine,
            supportsSavedVoiceMutation: true,
            supportsModelManagementMutation: true,
            supportedModes: [.custom, .design, .clone],
            voiceCloningConsent: { VoiceCloningConsentPolicy(isConsentRecorded: true) }
        )
        return TTSEngineStore(
            backend: backend,
            memoryBudgetPolicy: .iPhoneShippingDefault,
            memorySnapshotProvider: { dial.snapshot() }
        )
    }

    private func request(_ mode: GenerationMode = .custom) -> GenerationRequest {
        let payload: GenerationRequest.Payload
        switch mode {
        case .custom:
            payload = .custom(speakerID: "aiden", deliveryStyle: nil)
        case .design:
            payload = .design(voiceDescription: "A clear narrator.", deliveryStyle: nil)
        case .clone:
            payload = .clone(reference: CloneReference(audioPath: "/nonexistent/pa19-reference.wav", transcript: "Hello."))
        }
        return GenerationRequest(
            mode: mode,
            modelID: "pro_\(mode.rawValue)",
            text: "Engine store fixture.",
            outputPath: "/nonexistent/pa19-\(UUID().uuidString).wav",
            shouldStream: false,
            payload: payload
        )
    }

    /// Lets the main actor run the store's queued state syncs and task continuations.
    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(2),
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

    private func assertGenerationRefused(
        by store: TTSEngineStore,
        _ request: GenerationRequest,
        file: StaticString = #filePath,
        line: UInt = #line,
        where matches: (TTSEngineError) -> Bool
    ) async {
        do {
            _ = try await store.generate(request)
            XCTFail("Expected the store to refuse the generation", file: file, line: line)
        } catch let error as TTSEngineError {
            XCTAssertTrue(matches(error), "Unexpected refusal \(error)", file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    /// A9-01: the busy refusal is typed, so the apps localize it.
    private static func isEngineBusyRefusal(_ error: TTSEngineError) -> Bool {
        error == .generationAdmissionRefused(.engineBusy)
    }

    private static func isInsufficientMemory(_ error: TTSEngineError) -> Bool {
        if case .insufficientMemory = error { return true }
        return false
    }

    // MARK: - Generation ownership

    func testGenerationHoldsOwnershipUntilTheEngineReturnsAndRefusesAnOverlappingTake() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        engine.holdsGeneration = true
        XCTAssertFalse(store.hasActiveGeneration)

        let first = request()
        let generation = Task { try await store.generate(first) }
        await waitUntil("the engine to receive the take") { engine.generateRequests.count == 1 }

        XCTAssertTrue(store.hasActiveGeneration)
        // The store mints the generation identity the engine events are keyed by.
        XCTAssertNotNil(engine.generateRequests.first?.generationID)
        await assertGenerationRefused(by: store, request(), where: Self.isEngineBusyRefusal)
        XCTAssertEqual(engine.generateRequests.count, 1, "An overlapping take never reaches the engine")

        engine.releaseGeneration()
        let result = try await generation.value
        XCTAssertEqual(result.audioPath, first.outputPath)
        XCTAssertFalse(store.hasActiveGeneration)
        // A healthy band needs no post-generation trim.
        XCTAssertEqual(engine.trimLevels, [])

        engine.holdsGeneration = false
        _ = try await store.generate(request())
        XCTAssertEqual(engine.generateRequests.count, 2, "Admission reopens once the take returned")
    }

    func testTransientInactivitySuspendsOnlyProactiveWorkUntilCleanupFinishes() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let (parked, completion) = AsyncStream<Void>.makeStream()
        defer { completion.finish() }
        engine.onCancelProactiveWork = { for await _ in parked {} }
        let cleanup = store.setForegroundActive(false)
        await waitUntil("proactive cleanup to start") { engine.proactiveWorkCancellationCount == 1 }
        store.setForegroundActive(true)
        XCTAssertFalse(store.runtimeReleaseInFlight)
        await store.prewarmModelIfNeeded(for: request())
        XCTAssertEqual(engine.prewarmCount, 0)
        _ = try await store.generate(request())
        XCTAssertEqual(engine.generateRequests.count, 1)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, false)
        completion.finish()
        await cleanup?.value
        XCTAssertEqual(engine.proactiveWarmAllowances.last, true)
    }

    func testForegroundReturnCannotAdmitATakeDuringSuspendedRuntimeRelease() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = RuntimeReleaseCoordinator()
        let reason = IOSBackgroundGenerationPolicy.releaseReason
        let barrier = store.beginRuntimeRelease()
        let cleanup = store.setForegroundActive(false)
        XCTAssertEqual(
            coordinator.requestRelease(reason: reason, hasActiveGeneration: store.hasActiveGeneration),
            .execute(reason: reason, wasDeferred: false)
        )
        let release = store.beginRuntimeRelease()
        store.endRuntimeRelease(barrier)
        let (parked, completion) = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            for await _ in parked {}
            _ = coordinator.completeRelease(hasActiveGeneration: store.hasActiveGeneration)
            store.endRuntimeRelease(release)
        }

        store.setForegroundActive(true)
        await cleanup?.value
        XCTAssertFalse(coordinator.cancelPendingRelease(reason: reason))
        XCTAssertTrue(coordinator.isReleaseInFlight)
        XCTAssertFalse(store.isReady)
        XCTAssertTrue(store.isForegroundActive)
        XCTAssertFalse(store.hasActiveGeneration)
        await assertGenerationRefused(by: store, request(), where: Self.isEngineBusyRefusal)
        await store.prewarmModelIfNeeded(for: request())
        XCTAssertEqual(engine.prewarmCount, 0)
        XCTAssertTrue(engine.generateRequests.isEmpty)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, false)
        completion.finish()
        await task.value
        _ = try await store.generate(request())
        XCTAssertEqual(engine.generateRequests.count, 1)
        XCTAssertFalse(coordinator.isReleaseInFlight)
    }

    func testUnsupportedRequestIsRefusedBeforeTheEngineOrAnyOwnership() async throws {
        let engine = try makeEngine()
        engine.unsupportedModes = [.design]
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))

        XCTAssertEqual(
            store.supportDecision(for: request(.design)),
            .unsupported(reason: StoreFixtureEngine.unsupportedReason(for: .design))
        )
        await assertGenerationRefused(by: store, request(.design)) { error in
            error == .unsupportedRequest(StoreFixtureEngine.unsupportedReason(for: .design))
        }
        XCTAssertTrue(engine.generateRequests.isEmpty)
        XCTAssertFalse(store.hasActiveGeneration)
    }

    func testBackendActivityClosesAdmissionExceptWhilePreparingAVoiceReference() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))

        engine.loadState = .running(modelID: "pro_custom", label: "Generating", fraction: nil)
        await waitUntil("the store to mirror backend activity") { store.hasActiveGeneration }
        await assertGenerationRefused(by: store, request(), where: Self.isEngineBusyRefusal)
        XCTAssertTrue(engine.generateRequests.isEmpty)

        engine.loadState = .running(
            modelID: "pro_clone",
            label: EngineActivityLabels.preparingVoiceReference,
            fraction: nil
        )
        await waitUntil("reference preparation to leave admission open") { !store.hasActiveGeneration }
        _ = try await store.generate(request())
        XCTAssertEqual(engine.generateRequests.count, 1)
    }

    // MARK: - Cancellation barrier

    func testCancellationBarrierReleasesOwnershipAndCarriesTheTypedReason() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        engine.holdsGeneration = true

        let take = request()
        let generation = Task { try await store.generate(take) }
        await waitUntil("the engine to receive the take") { engine.generateRequests.count == 1 }

        try await store.cancelActiveGeneration(reason: .shutdown)
        XCTAssertEqual(engine.cancellationReasons, [.shutdown])
        XCTAssertFalse(store.hasActiveGeneration, "The returned barrier releases ownership")

        do {
            _ = try await generation.value
            XCTFail("A cancelled take must not produce a result")
        } catch is CancellationError {
            // The engine's typed cancellation reaches the caller unchanged.
        }
        XCTAssertFalse(store.hasActiveGeneration)
        XCTAssertEqual(engine.trimLevels, [])
    }

    func testFailedCancellationBarrierKeepsOwnershipAndAdmissionClosed() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        engine.holdsGeneration = true
        engine.failsCancellation = true

        let take = request()
        let generation = Task { try await store.generate(take) }
        await waitUntil("the engine to receive the take") { engine.generateRequests.count == 1 }

        do {
            try await store.cancelActiveGeneration()
            XCTFail("The failing barrier must surface its error")
        } catch is StoreFixtureCancellationFailure {
            // Termination was not proven.
        }
        XCTAssertEqual(engine.cancellationReasons, [.user])
        XCTAssertTrue(store.hasActiveGeneration, "Ownership stays until termination is proven")
        await assertGenerationRefused(by: store, request(), where: Self.isEngineBusyRefusal)

        engine.releaseGeneration()
        _ = try await generation.value
        XCTAssertFalse(store.hasActiveGeneration)
    }

    // MARK: - Memory admission, trim and proactive warm

    func testCriticalMemoryRefusesModelLoadAndGenerationBeforeTheEngine() async throws {
        let engine = try makeEngine()
        let dial = MemoryHeadroomDial(megabytes: MemoryHeadroomDial.critical)
        let store = makeStore(engine: engine, dial: dial)
        XCTAssertEqual(store.currentMemoryContext().pressureBand, .critical)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, false)

        do {
            try await store.loadModel(id: "pro_custom")
            XCTFail("A critical band must refuse model admission")
        } catch let error as TTSEngineError {
            XCTAssertTrue(Self.isInsufficientMemory(error), "\(error)")
        }
        XCTAssertEqual(engine.loadedModelIDs, [])
        await assertGenerationRefused(by: store, request(), where: Self.isInsufficientMemory)
        XCTAssertTrue(engine.generateRequests.isEmpty)
        XCTAssertFalse(store.hasActiveGeneration)

        dial.set(MemoryHeadroomDial.healthy)
        _ = try await store.generate(request())
        XCTAssertEqual(engine.generateRequests.count, 1)
        XCTAssertTrue(
            engine.bandTransitions.contains(.init(from: .critical, to: .healthy)),
            "The engine hears about the band change"
        )
        XCTAssertEqual(store.currentMemoryContext().pressureBand, .healthy)
    }

    func testGuardedMemoryAdmitsTheTakeHardTrimsAfterItAndBlocksProactiveWarm() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.guarded))
        XCTAssertEqual(store.currentMemoryContext().pressureBand, .guarded)

        _ = try await store.generate(request())
        XCTAssertEqual(engine.generateRequests.count, 1, "Guarded pressure still admits generation")
        XCTAssertEqual(engine.trimLevels, [.hardTrim])
        XCTAssertFalse(store.hasActiveGeneration)

        await store.prewarmModelIfNeeded(for: request())
        let prefetched = await store.prefetchInteractiveReadinessIfNeeded(for: request())
        await store.ensureModelLoadedIfNeeded(id: "pro_custom")
        XCTAssertNil(prefetched)
        XCTAssertEqual(engine.prewarmCount, 0)
        XCTAssertEqual(engine.prefetchCount, 0)
        XCTAssertEqual(engine.ensureLoadedCount, 0)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, false)
    }

    /// The store's thermal gate blocks proactive warm on a throttled host.
    private func skipIfThermalGateBlocksProactiveWarm() throws {
        let thermal = ProcessInfo.processInfo.thermalState
        try XCTSkipIf(
            thermal == .serious || thermal == .critical,
            "The store's thermal gate blocks proactive warm on a throttled host"
        )
    }

    func testHealthyMemoryLetsProactiveWarmReachTheEngine() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))

        await store.prewarmModelIfNeeded(for: request())
        _ = await store.prefetchInteractiveReadinessIfNeeded(for: request())
        await store.ensureModelLoadedIfNeeded(id: "pro_custom")
        XCTAssertEqual(engine.prewarmCount, 1)
        XCTAssertEqual(engine.prefetchCount, 1)
        XCTAssertEqual(engine.ensureLoadedCount, 1)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, true)
    }

    /// BG-01: iOS refuses GPU work once the app stops being active, so losing the
    /// foreground refuses every proactive path and cancels the work in flight,
    /// once; coming back restores the memory-band gate.
    func testLosingTheForegroundRefusesProactiveWorkAndCancelsWhatIsInFlight() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))

        await store.setForegroundActive(false)?.value
        XCTAssertFalse(store.isForegroundActive)
        XCTAssertEqual(engine.proactiveWorkCancellationCount, 1)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, false)

        await store.prewarmModelIfNeeded(for: request())
        _ = await store.prefetchInteractiveReadinessIfNeeded(for: request())
        await store.ensureModelLoadedIfNeeded(id: "pro_custom")
        try await store.ensureCloneReferencePrimed(
            modelID: "pro_clone",
            reference: CloneReference(audioPath: "/nonexistent/bg01-reference.wav", transcript: "Hello.")
        )
        XCTAssertEqual(engine.prewarmCount, 0)
        XCTAssertEqual(engine.prefetchCount, 0)
        XCTAssertEqual(engine.ensureLoadedCount, 0)
        XCTAssertEqual(engine.clonePrimeCount, 0)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, false, "A later sync keeps the engine gate closed")

        await store.setForegroundActive(false)?.value
        XCTAssertEqual(engine.proactiveWorkCancellationCount, 1, "Staying inactive cancels nothing more")

        await store.setForegroundActive(true)?.value
        XCTAssertEqual(engine.proactiveWarmAllowances.last, true)
        await store.ensureModelLoadedIfNeeded(id: "pro_custom")
        XCTAssertEqual(engine.ensureLoadedCount, 1)
        XCTAssertEqual(engine.proactiveWorkCancellationCount, 1, "Coming back cancels nothing")
    }

    /// BG-01 review: an engine started in the background (a relaunch for the
    /// download relay, or a user who left during startup) starts without the
    /// permit, so proactive work waits for the scene to become active; a launch
    /// through `.inactive` keeps it.
    func testAnEngineStartedInTheBackgroundRefusesProactiveWorkUntilActive() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))

        store.applyLaunchForegroundState(isInBackground: false)
        XCTAssertTrue(store.isForegroundActive, "A launch through .inactive keeps the permit")

        store.applyLaunchForegroundState(isInBackground: true)
        XCTAssertFalse(store.isForegroundActive)
        XCTAssertEqual(engine.proactiveWarmAllowances.last, false)
        XCTAssertEqual(engine.proactiveWorkCancellationCount, 0, "Nothing runs before the start")
        await store.ensureModelLoadedIfNeeded(id: "pro_custom")
        XCTAssertEqual(engine.ensureLoadedCount, 0)

        await store.setForegroundActive(true)?.value
        await store.ensureModelLoadedIfNeeded(id: "pro_custom")
        XCTAssertEqual(engine.ensureLoadedCount, 1)
    }

    // MARK: - Critical-pressure relief

    func testCriticalReliefWithoutAGenerationFullyUnloadsOnce() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))

        let outcome = await store.performCriticalMemoryPressureRelief(reason: "pa19_app_pressure")
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(engine.cancellationReasons, [], "Nothing to cancel")
        XCTAssertEqual(engine.trimLevels, [.fullUnload])
        XCTAssertEqual(engine.clearGenerationActivityCount, 1)
        XCTAssertFalse(store.hasActiveGeneration)
    }

    func testCriticalReliefDuringATakeCancelsThroughTheBarrierBeforeUnloading() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        engine.holdsGeneration = true

        let take = request()
        let generation = Task { try await store.generate(take) }
        await waitUntil("the engine to receive the take") { engine.generateRequests.count == 1 }

        let outcome = await store.performCriticalMemoryPressureRelief(reason: "pa19_app_pressure")
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(engine.cancellationReasons, [.memoryPressure])
        XCTAssertEqual(engine.trimLevels, [.fullUnload])
        XCTAssertFalse(store.hasActiveGeneration, "Ownership returns only after the awaited unload")

        do {
            _ = try await generation.value
            XCTFail("The relieved take must not produce a result")
        } catch is CancellationError {
            // Cancelled for memory pressure.
        }
        XCTAssertEqual(engine.trimLevels, [.fullUnload], "A cancelled take is not trimmed again")
    }

    func testCriticalReliefNeverUnloadsWhenTheBarrierFails() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        engine.holdsGeneration = true
        engine.failsCancellation = true

        let take = request()
        let generation = Task { try await store.generate(take) }
        await waitUntil("the engine to receive the take") { engine.generateRequests.count == 1 }

        let outcome = await store.performCriticalMemoryPressureRelief(reason: "pa19_app_pressure")
        XCTAssertEqual(outcome, .cancellationFailed)
        XCTAssertEqual(engine.trimLevels, [], "No unload may race compute that was not proven stopped")
        XCTAssertTrue(store.hasActiveGeneration)

        engine.releaseGeneration()
        _ = try await generation.value
        XCTAssertFalse(store.hasActiveGeneration)
    }

    // MARK: - Frontend state

    func testSustainedPerformanceActivityIsReferenceCounted() throws {
        let store = makeStore(engine: try makeEngine(), dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        XCTAssertFalse(store.hasSustainedPerformanceActivity)

        store.beginSustainedPerformanceActivity()
        store.beginSustainedPerformanceActivity()
        store.endSustainedPerformanceActivity()
        XCTAssertTrue(store.hasSustainedPerformanceActivity, "One holder remains")
        store.endSustainedPerformanceActivity()
        XCTAssertFalse(store.hasSustainedPerformanceActivity)
        store.endSustainedPerformanceActivity()
        XCTAssertFalse(store.hasSustainedPerformanceActivity, "An unmatched end cannot go negative")
        store.beginSustainedPerformanceActivity()
        XCTAssertTrue(store.hasSustainedPerformanceActivity)
    }

    func testBackendStateChangesReachThePublishedFrontendState() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        XCTAssertEqual(store.engineLifecycleState, .connected)

        engine.loadState = .loaded(modelID: "pro_custom")
        await waitUntil("the loaded model to reach the store") {
            store.loadState == .loaded(modelID: "pro_custom")
        }
        XCTAssertTrue(store.isReady)

        engine.isReady = false
        engine.visibleErrorMessage = "The fixture engine failed."
        await waitUntil("the failure to reach the store") {
            store.visibleErrorMessage == "The fixture engine failed."
        }
        XCTAssertFalse(store.isReady)
        XCTAssertEqual(store.engineLifecycleState, .failed)

        store.clearVisibleError()
        XCTAssertNil(store.visibleErrorMessage)
        XCTAssertEqual(store.engineLifecycleState, .idle)
    }

    /// The documented contract of `snapshotUpdates` ("fires once per applied
    /// frontend-state change"), which the macOS root shell's warmup coordinator
    /// relies on to see busy, idle, loaded and failed transitions. The send
    /// used to sit after the chunk-forwarding guards, so it never fired for an
    /// ordinary state change or for the streaming `MLXTTSEngine` (PA-31).
    func testSnapshotUpdatesFireForAnAppliedFrontendChange() async throws {
        let engine = try makeEngine()
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let recorder = SnapshotRecorder()
        let subscription = store.snapshotUpdates.sink { recorder.snapshots.append($0) }
        defer { subscription.cancel() }

        engine.loadState = .loaded(modelID: "pro_design")
        await waitUntil("the loaded model to reach the store") {
            store.loadState == .loaded(modelID: "pro_design")
        }

        await waitUntil("the snapshot bridge to report the change", timeout: .milliseconds(300)) {
            !recorder.snapshots.isEmpty
        }
        XCTAssertEqual(recorder.snapshots.last?.loadState, .loaded(modelID: "pro_design"))
    }

    /// The same contract with the streaming engine every app runs, whose store
    /// returns before the snapshot chunk forwarding (PA-31).
    func testSnapshotUpdatesFireForTheStreamingEngine() async throws {
        let engine = StreamingStoreFixtureEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL)
        )
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let recorder = SnapshotRecorder()
        let subscription = store.snapshotUpdates.sink { recorder.snapshots.append($0) }
        defer { subscription.cancel() }

        engine.loadState = .loaded(modelID: "pro_design")
        await waitUntil("the snapshot bridge to report the change") {
            recorder.snapshots.last?.loadState == .loaded(modelID: "pro_design")
        }
    }

    /// The live preview reads both: the audio, and that no more will come.
    func testTheStoreForwardsTheAudioAndTheEndOfAStream() async throws {
        let engine = StreamingStoreFixtureEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL)
        )
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let id = UUID()
        func chunk(isFinal: Bool, audio: StreamingAudioChunk? = nil) -> GenerationEvent {
            .chunk(GenerationChunk(
                generationID: id, requestID: 1, mode: "custom", title: "take", chunkPath: nil, isFinal: isFinal,
                chunkDurationSeconds: 0.32, cumulativeDurationSeconds: nil, streamSessionDirectory: nil,
                previewAudio: audio
            ))
        }
        let audio = StreamingAudioChunk(
            generationID: id, requestID: 1, sampleRate: 24_000, frameOffset: 0, frameCount: 4,
            pcm16LE: Data(count: 8), isFinal: false
        )
        engine.streamed.withLock {
            $0 = [chunk(isFinal: false, audio: audio), chunk(isFinal: false), chunk(isFinal: true)]
        }
        let received = Mutex<[GenerationChunk]>([])
        let observer = NotificationCenter.default.addObserver(
            forName: .generationChunkReceived, object: store, queue: nil
        ) { notification in
            guard let chunk = notification.userInfo?["chunk"] as? GenerationChunk else { return }
            received.withLock { $0.append(chunk) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        _ = try await store.generate(request().withGenerationID(id))
        let chunks = received.withLock { $0 }
        XCTAssertEqual(chunks.map(\.isFinal), [false, true], "progress without audio is not for the player")
        XCTAssertEqual(chunks.map { $0.previewAudio == nil }, [false, true])
    }

    // MARK: - macOS warmup coordinator over the store's snapshot bridge (PA-31)

    private func warmupCoordinator(_ deviceClass: NativeDeviceMemoryClass) -> MacGenerationWarmupCoordinator {
        MacGenerationWarmupCoordinator(
            debounce: .milliseconds(1),
            customVoiceDebounce: .milliseconds(1),
            designDebounce: .milliseconds(1),
            cloneDebounce: .milliseconds(1),
            modeTransitionDebounce: .milliseconds(1),
            admissionPolicy: MacWarmupAdmissionPolicy(mode: .off, deviceClass: deviceClass)
        )
    }

    private func customWarmContext(
        _ deviceClass: NativeDeviceMemoryClass,
        speaker: String = "aiden"
    ) -> MacGenerationWarmupCoordinator.WarmupContext {
        MacGenerationWarmupCoordinator.WarmupContext(
            mode: .custom,
            modelID: "pro_custom",
            isModelAvailable: true,
            identity: .custom(
                speakerID: speaker,
                deliveryStyle: nil,
                deliveryInstructionCellID: nil,
                languageHint: "en"
            ),
            deviceClass: deviceClass
        )
    }

    /// A cold warm publishes `.starting`; the coordinator, which now sees every
    /// snapshot, must not cancel its own dispatched warm for it, and the
    /// finished warm counts as complete.
    func testAWarmKeepsRunningThroughTheBusyStateItPublishes() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.holdsPrefetch = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }
        let context = customWarmContext(.mid16GBMac)

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await waitUntil("the warm to reach the engine") { engine.isHoldingPrefetch }
        await waitUntil("the store to publish the cold load") { store.loadState == .starting }
        engine.releasePrefetch()
        await waitUntil("the warm to end") { engine.prefetchSawCancellation.count == 1 }
        await coordinator.waitForScheduledWarmupCompletion()

        XCTAssertEqual(engine.prefetchSawCancellation, [false])
        await waitUntil("the model to load") { store.loadState == .loaded(modelID: "pro_custom") }
        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 1, "A completed warm is not repeated for the same intent")
    }

    /// A keystroke that leaves the warm context unchanged keeps the running warm.
    func testTheSameIntentKeepsTheRunningWarm() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.holdsPrefetch = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }
        let context = customWarmContext(.mid16GBMac)

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await waitUntil("the warm to reach the engine") { engine.isHoldingPrefetch }
        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        engine.releasePrefetch()
        await waitUntil("the warm to end") { engine.prefetchSawCancellation.count == 1 }
        await coordinator.waitForScheduledWarmupCompletion()

        XCTAssertEqual(engine.prefetchSawCancellation, [false])
        XCTAssertEqual(engine.prefetchCount, 1)
    }

    /// An intent that flips away and back while a warm runs (A, B, A, or a
    /// trip out of Studio and back) still ends warm for A.
    func testAnIntentThatFlipsBackDuringAWarmStillEndsWarm() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.holdsPrefetch = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }
        let context = customWarmContext(.mid16GBMac)

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await waitUntil("the warm to reach the engine") { engine.isHoldingPrefetch }
        coordinator.scheduleWarmupIfNeeded(
            context: customWarmContext(.mid16GBMac, speaker: "serena"),
            snapshot: store.snapshot,
            ttsEngineStore: store
        )
        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        engine.holdsPrefetch = false
        engine.releasePrefetch()

        await waitUntil("the flipped-back intent to warm again") { engine.prefetchSawCancellation.count == 2 }
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchSawCancellation, [true, false])
        XCTAssertEqual(engine.prefetchCount, 2)
    }

    /// Leaving Studio while a cold warm runs keeps it (no intent is not a
    /// different warm intent), and nothing warms afterwards.
    func testLeavingStudioDuringAWarmKeepsItAndWarmsNothingElse() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.holdsPrefetch = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }

        coordinator.scheduleWarmupIfNeeded(
            context: customWarmContext(.mid16GBMac),
            snapshot: store.snapshot,
            ttsEngineStore: store
        )
        await waitUntil("the warm to reach the engine") { engine.isHoldingPrefetch }
        coordinator.scheduleWarmupIfNeeded(context: nil, snapshot: store.snapshot, ttsEngineStore: store)
        engine.releasePrefetch()

        await waitUntil("the warm to end") { engine.prefetchSawCancellation.count == 1 }
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchSawCancellation, [false])
        XCTAssertEqual(engine.prefetchCount, 1)
    }

    /// A change of intent cancels the stale warm, which does not count as
    /// complete, and the new intent warms as soon as it ends.
    func testAChangeOfIntentCancelsTheStaleWarmAndWarmsTheNewIntent() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.holdsPrefetch = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }
        let context = customWarmContext(.mid16GBMac)

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await waitUntil("the warm to reach the engine") { engine.isHoldingPrefetch }
        let newIntent = customWarmContext(.mid16GBMac, speaker: "serena")
        coordinator.scheduleWarmupIfNeeded(context: newIntent, snapshot: store.snapshot, ttsEngineStore: store)
        engine.holdsPrefetch = false
        engine.releasePrefetch()

        await waitUntil("the new intent to warm without another request") {
            engine.prefetchSawCancellation.count == 2
        }
        XCTAssertEqual(engine.prefetchSawCancellation, [true, false])
        await waitUntil("the model to load") { store.loadState == .loaded(modelID: "pro_custom") }
        coordinator.scheduleWarmupIfNeeded(context: newIntent, snapshot: store.snapshot, ttsEngineStore: store)
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 2, "The new intent's warm completed")
    }

    /// A transition unloads the other model, then warms this one; the same
    /// intent arriving during the unload (a keystroke, a download progress
    /// tick) must not abort the second half.
    func testTheSameIntentDuringATransitionStillWarmsTheNewModel() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.holdsUnload = true
        engine.loadState = .loaded(modelID: "pro_design")
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        await waitUntil("the other model to reach the store") { store.loadState == .loaded(modelID: "pro_design") }
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }
        let context = customWarmContext(.mid16GBMac)

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await waitUntil("the transition to unload the other model") { engine.isHoldingUnload }
        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        engine.releaseUnload()

        await waitUntil("the new model to warm") { engine.prefetchSawCancellation.count == 1 }
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchSawCancellation, [false])
        XCTAssertEqual(engine.unloadCount, 1)
        XCTAssertEqual(engine.prefetchCount, 1)
    }

    /// On every tier a take and the idle unload after it keep the completed
    /// warm, so an unchanged composer (or a download progress tick) does not
    /// reload the model: the unload sticks.
    func testACompletedWarmSurvivesATakeAndAnIdleUnload() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        for deviceClass in [NativeDeviceMemoryClass.floor8GBMac, .mid16GBMac, .highMemoryMac] {
            try await assertCompletedWarmSurvivesATakeAndAnIdleUnload(deviceClass)
        }
    }

    private func assertCompletedWarmSurvivesATakeAndAnIdleUnload(_ deviceClass: NativeDeviceMemoryClass) async throws {
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(deviceClass)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }
        let context = customWarmContext(deviceClass)

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await waitUntil("the warm to end") { engine.prefetchSawCancellation.count == 1 }
        await waitUntil("the model to load") { store.loadState == .loaded(modelID: "pro_custom") }

        engine.loadState = .running(modelID: "pro_custom", label: "Generating", fraction: nil)
        await waitUntil("the take to reach the store") { store.hasActiveGeneration }
        engine.loadState = .idle
        await waitUntil("the idle unload to reach the store") { store.loadState == .idle }

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 1, "The unload sticks on \(deviceClass)")
    }

    /// A14-08: an intent that arrives while the engine is starting at launch
    /// is not dropped: the first ready snapshot warms it, with no further
    /// draft change.
    func testAnIntentKeptWhileTheEngineStartsWarmsOnceItIsReady() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.isReady = false
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }

        await waitUntil("the starting engine to reach the store") { !store.snapshot.isReady }
        coordinator.scheduleWarmupIfNeeded(
            context: customWarmContext(.mid16GBMac),
            snapshot: store.snapshot,
            ttsEngineStore: store
        )
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 0, "Nothing warms while the engine starts")

        engine.isReady = true
        await waitUntil("the kept intent to warm once the engine is ready") { engine.prefetchCount == 1 }
        await waitUntil("the warm to end") { engine.prefetchSawCancellation.count == 1 }
        XCTAssertEqual(engine.prefetchSawCancellation, [false])
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 1, "The retried intent warms once")
    }

    /// A14-08: an intent that arrives during a take warms when the take ends
    /// with its model still loaded.
    func testAnIntentKeptDuringATakeWarmsWhenTheTakeEndsLoaded() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }

        engine.loadState = .running(modelID: "pro_custom", label: "Generating", fraction: nil)
        await waitUntil("the busy engine to reach the store") { store.hasActiveGeneration }
        coordinator.scheduleWarmupIfNeeded(
            context: customWarmContext(.mid16GBMac),
            snapshot: store.snapshot,
            ttsEngineStore: store
        )
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 0, "Nothing warms during the take")

        engine.loadState = .loaded(modelID: "pro_custom")
        await waitUntil("the kept intent to warm once the take ends") { engine.prefetchCount == 1 }
    }

    /// AUD-10 holds for a kept intent: a busy period that ends in an unload
    /// (the store's critical-band relief during a take, or the idle unload,
    /// which closes admission while the model is still loaded) drops it, so
    /// the retry never reloads what was just released.
    func testAKeptIntentNeverUndoesAnUnloadThatEndsTheBusyPeriod() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        for (label, busy) in [
            ("a take relieved by a full unload", (ready: true, state: EngineLoadState.running(modelID: "pro_custom", label: "Generating", fraction: nil))),
            ("the idle unload", (ready: false, state: EngineLoadState.loaded(modelID: "pro_custom"))),
        ] {
            let engine = try makeEngine()
            engine.prefetchLoadsModel = true
            let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
            let coordinator = warmupCoordinator(.mid16GBMac)
            let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }

            engine.loadState = busy.state
            engine.isReady = busy.ready
            await waitUntil("\(label): the busy engine to reach the store") {
                store.loadState == busy.state && store.snapshot.isReady == busy.ready
            }
            coordinator.scheduleWarmupIfNeeded(
                context: customWarmContext(.mid16GBMac),
                snapshot: store.snapshot,
                ttsEngineStore: store
            )
            engine.loadState = .idle
            engine.isReady = true
            await waitUntil("\(label): the unload to reach the store") {
                store.loadState == .idle && store.snapshot.isReady
            }
            await coordinator.waitForScheduledWarmupCompletion()
            XCTAssertEqual(engine.prefetchCount, 0, "\(label): the unload sticks")
            subscription.cancel()
        }
    }

    /// A14-53: a warm the store refused (its memory band) while the model was
    /// loaded is not a completed warm, so the same intent warms once the store
    /// admits it.
    func testAWarmTheStoreRefusedIsNotCompleteAndWarmsOnceAdmitted() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.loadState = .loaded(modelID: "pro_custom")
        let dial = MemoryHeadroomDial(megabytes: MemoryHeadroomDial.guarded)
        let store = makeStore(engine: engine, dial: dial)
        await waitUntil("the loaded model to reach the store") { store.loadState == .loaded(modelID: "pro_custom") }
        let coordinator = warmupCoordinator(.mid16GBMac)
        let context = customWarmContext(.mid16GBMac)

        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 0, "The guarded band refuses the warm")

        dial.set(MemoryHeadroomDial.healthy)
        coordinator.scheduleWarmupIfNeeded(context: context, snapshot: store.snapshot, ttsEngineStore: store)
        await waitUntil("the admitted warm to reach the engine") { engine.prefetchCount == 1 }
    }

    /// A14-08 stays inside AUD-10: an intent kept while the engine was busy
    /// warms only when that work ends; a failure drops it, so dismissing the
    /// failure does not warm, and nothing warms from an idle unload.
    func testAKeptIntentIsDroppedByAFailureAndNeverWarmsFromAnIdleUnload() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }

        engine.loadState = .running(modelID: nil, label: "Generating", fraction: nil)
        await waitUntil("the busy engine to reach the store") { store.hasActiveGeneration }
        coordinator.scheduleWarmupIfNeeded(
            context: customWarmContext(.mid16GBMac),
            snapshot: store.snapshot,
            ttsEngineStore: store
        )
        engine.loadState = .failed(message: "The take failed.")
        await waitUntil("the failure to reach the store") { store.loadState == .failed(message: "The take failed.") }
        engine.loadState = .idle
        await waitUntil("the dismissal to reach the store") { store.loadState == .idle }
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 0, "A failure drops the kept intent")
    }

    /// A14-53 stays inside AUD-10: a warm the store refused is not complete,
    /// but it is not retried by the idle unload that follows, so the unload
    /// sticks until the next Studio request.
    func testAWarmTheStoreRefusedIsNotRetriedByTheIdleUnload() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        engine.loadState = .loaded(modelID: "pro_custom")
        let dial = MemoryHeadroomDial(megabytes: MemoryHeadroomDial.guarded)
        let store = makeStore(engine: engine, dial: dial)
        await waitUntil("the loaded model to reach the store") { store.loadState == .loaded(modelID: "pro_custom") }
        let coordinator = warmupCoordinator(.mid16GBMac)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }

        coordinator.scheduleWarmupIfNeeded(
            context: customWarmContext(.mid16GBMac),
            snapshot: store.snapshot,
            ttsEngineStore: store
        )
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 0, "The guarded band refuses the warm")

        dial.set(MemoryHeadroomDial.healthy)
        engine.loadState = .idle
        await waitUntil("the idle unload to reach the store") { store.loadState == .idle }
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 0, "The unload sticks")
        XCTAssertEqual(store.loadState, .idle)
    }

    /// AUD-10: browsing History, Saved Voices or Settings carries no warm
    /// intent (the shell passes no context there), so on every Mac tier it
    /// neither warms a cold engine nor reloads weights an idle unload
    /// released. Entering Studio is the intent that warms.
    func testNavigationWithoutAStudioIntentNeverWarms() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        for deviceClass in [NativeDeviceMemoryClass.floor8GBMac, .mid16GBMac, .highMemoryMac] {
            try await assertNavigationWithoutAStudioIntentNeverWarms(deviceClass)
        }
    }

    private func assertNavigationWithoutAStudioIntentNeverWarms(_ deviceClass: NativeDeviceMemoryClass) async throws {
        let engine = try makeEngine()
        engine.prefetchLoadsModel = true
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let coordinator = warmupCoordinator(deviceClass)
        let subscription = store.snapshotChanges.sink { coordinator.observe(snapshot: $0) }
        defer { subscription.cancel() }

        browseOutsideStudio(coordinator, store: store)
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 0, "Browsing a cold engine warms nothing on \(deviceClass)")
        XCTAssertEqual(engine.ensureLoadedCount, 0)
        XCTAssertEqual(store.loadState, .idle)

        coordinator.scheduleWarmupIfNeeded(
            context: customWarmContext(deviceClass),
            snapshot: store.snapshot,
            ttsEngineStore: store
        )
        await waitUntil("entering Studio to warm") { engine.prefetchSawCancellation.count == 1 }
        await waitUntil("the model to load") { store.loadState == .loaded(modelID: "pro_custom") }

        engine.loadState = .idle
        await waitUntil("the idle unload to reach the store") { store.loadState == .idle }
        browseOutsideStudio(coordinator, store: store)
        await coordinator.waitForScheduledWarmupCompletion()
        XCTAssertEqual(engine.prefetchCount, 1, "Browsing does not reload the released weights on \(deviceClass)")
        XCTAssertEqual(engine.ensureLoadedCount, 0)
    }

    /// A destination change, a download progress tick or a variant change
    /// outside Studio each schedule with no context.
    private func browseOutsideStudio(_ coordinator: MacGenerationWarmupCoordinator, store: TTSEngineStore) {
        for _ in 0..<3 {
            coordinator.scheduleWarmupIfNeeded(context: nil, snapshot: store.snapshot, ttsEngineStore: store)
        }
    }

    // MARK: - PA-32: weights a failure leaves resident still unload after idle

    /// The real `MLXTTSEngine` behind the store, over a load coordinator whose
    /// loads keep an unloaded runtime actor resident and whose warm, prewarm
    /// and prime requests end where the test says, before MLX (TSan lane).
    private struct ResidentWeights {
        let voicesDirectory: URL
        let engine: MLXTTSEngine
        let store: TTSEngineStore
        let loads: ResidentLoadCoordinator
        let reported: SnapshotRecorder
    }

    /// Long enough that the load's own idle unload cannot fire before the
    /// operation under test cancels it; the tier windows themselves are held
    /// by `testEveryMemoryTierIdleUnloadsAResidentModel`.
    private static let residentIdleWindow = 1.0

    private func withResidentWeights(
        _ resident: String,
        warmRequests: ResidentLoadCoordinator.WarmRequests,
        _ body: @MainActor (ResidentWeights) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-pa32-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let loads = ResidentLoadCoordinator(warmRequests: warmRequests)
        let engine = MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(
                rootDirectory: root.appendingPathComponent("models", isDirectory: true),
                descriptors: []
            ),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(
                importedReferenceDirectory: root.appendingPathComponent("imported", isDirectory: true)
            ),
            streamSessionsDirectory: root.appendingPathComponent("streams", isDirectory: true),
            loadCoordinator: loads,
            streamingSessionFactory: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                fatalError("Every PA-32 take fails before it streams.")
            },
            idleUnloadDelayOverride: Self.residentIdleWindow,
            // Stay off MLX: this bundle runs under the ThreadSanitizer lane.
            allocatorControl: .inert
        )
        defer { engine.stop() }
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        let reported = SnapshotRecorder()
        let subscription = store.snapshotUpdates.sink { reported.snapshots.append($0) }
        defer { subscription.cancel() }

        try await store.initialize(appSupportDirectory: root)
        try await store.loadModel(id: resident)
        XCTAssertEqual(store.loadState, .loaded(modelID: resident))
        try await body(ResidentWeights(
            voicesDirectory: root.appendingPathComponent("voices", isDirectory: true),
            engine: engine, store: store, loads: loads, reported: reported
        ))
    }

    /// Returns once `loads` holds the operation's load; fails, rather than
    /// hangs, when the operation never reaches it (the store's gates refused it).
    private func waitUntilBodyLoadIsHeld(by loads: ResidentLoadCoordinator) async {
        let held = expectation(description: "the operation's load is held")
        Task {
            await loads.waitUntilBodyLoadIsHeld()
            held.fulfill()
        }
        await fulfillment(of: [held], timeout: 10)
    }

    /// Waits out the idle window until the coordinator logs an event after
    /// `before`, which must be the idle unload alone: the operation under
    /// test left the weights resident, and only the idle window released
    /// them. Then waits for the engine to reopen admission and the store to
    /// report where it settled.
    private func waitForIdleUnload(
        _ weights: ResidentWeights,
        after before: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        var events = await weights.loads.events
        while events.count == before.count, ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            events = await weights.loads.events
        }
        XCTAssertEqual(
            events,
            before + ["unload"],
            "The resident weights unload once, after the idle window",
            file: file,
            line: line
        )
        await waitUntil("the unload to reopen admission", file: file, line: line) { weights.engine.isReady }
        await waitUntil("the store to report the settled engine", file: file, line: line) {
            weights.store.isReady
                && weights.store.loadState == weights.engine.loadState
                && weights.store.visibleErrorMessage == weights.engine.visibleErrorMessage
        }
        XCTAssertEqual(
            weights.reported.snapshots.last,
            weights.store.frontendState,
            "The snapshot bridge reported the settled state",
            file: file,
            line: line
        )
    }

    /// The failure is published with the weights still resident, after the
    /// coordinator saw exactly `eventsAtFailure`, and it is still published
    /// after the idle unload released them. Returns its copy.
    @discardableResult
    private func assertFailureOutlivesIdleUnload(
        _ weights: ResidentWeights,
        eventsAtFailure: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> String {
        await waitUntil("the store to report the failure", file: file, line: line) {
            if case .failed = weights.store.loadState { return true }
            return false
        }
        let failedState = weights.store.loadState
        let message = try XCTUnwrap(weights.store.visibleErrorMessage, file: file, line: line)
        XCTAssertTrue(
            weights.reported.snapshots.contains { $0.loadState == failedState },
            "The snapshot bridge reported the failure",
            file: file,
            line: line
        )
        let atFailure = await weights.loads.events
        XCTAssertEqual(
            atFailure,
            eventsAtFailure,
            "The failure ended the operation where expected, with the weights still resident",
            file: file,
            line: line
        )

        try await waitForIdleUnload(weights, after: atFailure, file: file, line: line)
        XCTAssertEqual(weights.store.loadState, failedState, "The failure outlives the unload", file: file, line: line)
        XCTAssertEqual(weights.store.visibleErrorMessage, message, file: file, line: line)
        return message
    }

    func testRecoveredCloneFailureReleasesTheResidentModelAndHostLease() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        try await withResidentWeights("pro_clone", warmRequests: .proceed) { weights in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let host = MacEngineHostCoordinator(
                folder: directory, deviceClass: .floor8GBMac, tierIsDiagnostic: false, failureWindow: .seconds(60)
            )
            defer { host.releaseLease() }
            host.attach(weights.store)
            do {
                try await weights.store.ensureCloneReferencePrimed(
                    modelID: "pro_clone",
                    reference: CloneReference(audioPath: directory.appendingPathComponent("missing.wav").path, transcript: nil)
                )
                XCTFail("A missing reference must fail")
            } catch let error as NativeRuntimeError {
                XCTAssertEqual(error.stage, .clonePreparation)
            }
            XCTAssertEqual(weights.store.clonePreparationState.phase, .failed)
            await weights.store.ensureModelLoadedIfNeeded(id: "pro_custom")
            XCTAssertEqual(weights.store.loadState, .loaded(modelID: "pro_custom"))
            XCTAssertEqual(weights.store.clonePreparationState.phase, .idle)
            XCTAssertTrue(host.holdsLease)
            let events = await weights.loads.events
            try await waitForIdleUnload(weights, after: events)
            XCTAssertEqual(weights.store.loadState, .idle)
            XCTAssertFalse(host.holdsLease)
            XCTAssertTrue(EngineHostLease.liveHosts(in: directory).isEmpty)
        }
    }

    func testDeletingASavedVoiceRearmsFailureIdleUnloadAndReleasesHostLease() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        try await withResidentWeights("pro_clone", warmRequests: .proceed) { weights in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let host = MacEngineHostCoordinator(
                folder: folder, deviceClass: .floor8GBMac, tierIsDiagnostic: false, failureWindow: .seconds(60)
            )
            defer { host.releaseLease() }
            host.attach(weights.store)
            do {
                try await weights.store.ensureCloneReferencePrimed(
                    modelID: "pro_clone",
                    reference: CloneReference(audioPath: folder.appendingPathComponent("missing.wav").path, transcript: nil)
                )
                XCTFail("A missing reference must fail")
            } catch let error as NativeRuntimeError {
                XCTAssertEqual(error.stage, .clonePreparation)
            }
            XCTAssertTrue(host.holdsLease)
            // Use the actual repository and the normal operation fence.
            let voice = weights.voicesDirectory.appendingPathComponent("other.wav")
            try AtomicPCM16WAVWriter.write(
                pcmSamples: Array(repeating: 100, count: 24_000), sampleRate: 24_000, outputURL: voice
            )
            try await weights.store.deletePreparedVoice(id: "other")
            XCTAssertFalse(FileManager.default.fileExists(atPath: voice.path))
            let events = await weights.loads.events
            try await waitForIdleUnload(weights, after: events)
            XCTAssertFalse(host.holdsLease)
            XCTAssertTrue(EngineHostLease.liveHosts(in: folder).isEmpty)
        }
    }

    /// A clone prime whose reference cannot be conditioned publishes a failed
    /// preparation and keeps the clone model resident; the weights still go
    /// after the idle window, and the failure stays until leaving Clone
    /// (the screen cancels preparation on a mode change) or a dismissal.
    /// DW-03: the prime runs its body (lookup, load) and fails for real at
    /// clone conditioning of the missing reference.
    func testAFailedClonePrimeUnloadsItsWeightsAfterIdleAndStaysVisible() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        try await withResidentWeights("pro_clone", warmRequests: .proceed) { weights in
            do {
                try await weights.store.ensureCloneReferencePrimed(
                    modelID: "pro_clone",
                    reference: CloneReference(audioPath: "/nonexistent/pa32-reference.wav", transcript: "Hello.")
                )
                XCTFail("The prime must fail")
            } catch let error as NativeRuntimeError {
                XCTAssertEqual(error.stage, .clonePreparation, "The prime failed inside its body, at clone conditioning")
            } catch {
                XCTFail("A failed prime surfaces the runtime's failure, not \(error)")
            }

            try await assertFailureOutlivesIdleUnload(weights, eventsAtFailure: ["load", "capabilities", "load"])
            XCTAssertEqual(weights.store.clonePreparationState.phase, .failed)

            await weights.store.cancelClonePreparationIfNeeded()
            XCTAssertEqual(weights.store.clonePreparationState, .idle, "Leaving Clone clears the failed preparation")
            weights.store.clearVisibleError()
            XCTAssertEqual(weights.store.loadState, .idle)
            XCTAssertNil(weights.store.visibleErrorMessage)
        }
    }

    /// A prewarm whose descriptor lookup fails, before its body loads or
    /// warms anything, keeps the resident model behind `.failed`; the weights
    /// still unload, and the Mac warmup coordinator still refuses to warm
    /// from the kept failure. (A failure inside the body releases the model
    /// at once: `testAPrewarmThatEndsInsideItsBodySettlesFromWhatTheRuntimeHolds`.)
    func testAFailedPrewarmUnloadsItsWeightsAfterIdleAndStaysVisible() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        try await withResidentWeights("pro_custom", warmRequests: .failDescriptorLookup) { weights in
            await weights.store.prewarmModelIfNeeded(for: request())
            try await assertFailureOutlivesIdleUnload(weights, eventsAtFailure: ["load", "capabilities"])

            let warmup = warmupCoordinator(.mid16GBMac)
            let subscription = weights.store.snapshotChanges.sink { warmup.observe(snapshot: $0) }
            defer { subscription.cancel() }
            warmup.scheduleWarmupIfNeeded(
                context: customWarmContext(.mid16GBMac),
                snapshot: weights.store.snapshot,
                ttsEngineStore: weights.store
            )
            await warmup.waitForScheduledWarmupCompletion()
            let events = await weights.loads.events
            XCTAssertEqual(events, ["load", "capabilities", "unload"], "No warm starts from .failed")
            if case .failed = weights.store.loadState {} else {
                XCTFail("The kept failure blocks the warm: \(weights.store.loadState)")
            }
        }
    }

    /// A take that fails short of a captured MLX failure keeps its model
    /// resident; the weights still unload after the idle window and the
    /// failed take stays visible. The prompt contract refuses this take
    /// before any lookup, so the failure is the runtime's, not the fake's.
    func testAFailedTakeUnloadsItsWeightsAfterIdleAndStaysVisible() async throws {
        try await withResidentWeights("pro_custom", warmRequests: .failDescriptorLookup) { weights in
            do {
                _ = try await weights.store.generate(Self.takeRefusedByThePromptContract())
                XCTFail("The take must fail")
            } catch is CancellationError {
                XCTFail("A failed take is not a cancellation")
            } catch {}
            XCTAssertFalse(weights.store.hasActiveGeneration)
            try await assertFailureOutlivesIdleUnload(weights, eventsAtFailure: ["load"])
        }
    }

    /// The user's next action ends a kept failure: a dismissal clears it, the
    /// next take replaces it with its own outcome, and a model load for the
    /// next mode publishes that model.
    func testTheNextUserActionEndsAFailureTheIdleUnloadKept() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        try await withResidentWeights("pro_custom", warmRequests: .failDescriptorLookup) { weights in
            await weights.store.prewarmModelIfNeeded(for: request())
            try await assertFailureOutlivesIdleUnload(weights, eventsAtFailure: ["load", "capabilities"])

            weights.store.clearVisibleError()
            XCTAssertEqual(weights.store.loadState, .idle)
            XCTAssertNil(weights.store.visibleErrorMessage)
            XCTAssertEqual(weights.reported.snapshots.last?.loadState, .idle, "The store reports the dismissal")
            XCTAssertNil(weights.reported.snapshots.last?.visibleErrorMessage)
        }
        try await withResidentWeights("pro_custom", warmRequests: .failDescriptorLookup) { weights in
            await weights.store.prewarmModelIfNeeded(for: request())
            let kept = try await assertFailureOutlivesIdleUnload(weights, eventsAtFailure: ["load", "capabilities"])

            do {
                _ = try await weights.store.generate(Self.takeRefusedByThePromptContract())
                XCTFail("The fixture take fails")
            } catch {}
            await waitUntil("the store to report the take's outcome") {
                weights.store.visibleErrorMessage == weights.engine.visibleErrorMessage
            }
            XCTAssertNotNil(weights.store.visibleErrorMessage)
            XCTAssertNotEqual(weights.store.visibleErrorMessage, kept, "The next take replaced the kept failure")

            try await weights.store.loadModel(id: "pro_design")
            await waitUntil("the store to report the next mode's model") {
                weights.store.loadState == .loaded(modelID: "pro_design")
            }
            XCTAssertNil(weights.store.visibleErrorMessage)
            XCTAssertEqual(weights.reported.snapshots.last?.loadState, .loaded(modelID: "pro_design"))
        }
    }

    /// A cancelled prime or prewarm is not a failure: it publishes no error,
    /// its resident model stays `.loaded`, and the idle unload publishes
    /// `.idle` as for any loaded model. DW-03: each is cancelled inside its
    /// body, once its descriptor lookup returned and while its load is in
    /// flight: the prime through its preparation token (leaving Clone), the
    /// prewarm through its task. The runtime's own check after the load ends
    /// each, so the coordinator's log shows nothing unloaded before the idle
    /// window. (A cancellation at the prewarm step itself keeps the model
    /// too since BKL-73: `testAPrewarmCancelledAtItsPrewarmStepKeepsItsModel`.)
    func testACancelledPrimeOrPrewarmIsNotAFailure() async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        try await withResidentWeights("pro_clone", warmRequests: .holdBodyLoad) { weights in
            let store = weights.store
            let prime = Task { @MainActor () -> (any Error)? in
                do {
                    try await store.ensureCloneReferencePrimed(
                        modelID: "pro_clone",
                        reference: CloneReference(audioPath: "/nonexistent/pa32-reference.wav", transcript: "Hello.")
                    )
                    return nil
                } catch {
                    return error
                }
            }
            await waitUntilBodyLoadIsHeld(by: weights.loads)
            await store.cancelClonePreparationIfNeeded()
            await weights.loads.releaseHeldLoad()
            let outcome = await prime.value
            XCTAssertNotNil(outcome as? CancellationError, "The prime must end cancelled, not \(String(describing: outcome))")
            try await assertCancellationIsNotAFailure(weights, resident: "pro_clone")
        }
        try await withResidentWeights("pro_custom", warmRequests: .holdBodyLoad) { weights in
            let store = weights.store
            let warmRequest = request()
            let prewarm = Task { @MainActor in
                await store.prewarmModelIfNeeded(for: warmRequest)
            }
            await waitUntilBodyLoadIsHeld(by: weights.loads)
            prewarm.cancel()
            await weights.loads.releaseHeldLoad()
            await prewarm.value
            try await assertCancellationIsNotAFailure(weights, resident: "pro_custom")
        }
    }

    func testCloneHandoffWaitsForTheCancelledPrimeAndKeepsOnlyTheLatestSelection() async {
        let handoff = ClonePrimingHandoff()
        let (blocked, release) = AsyncStream<Void>.makeStream()
        let drain = Task { for await _ in blocked {} }
        defer { release.finish() }
        var calls: [String] = []
        let old = Task { @MainActor in
            await handoff.perform {
                calls.append("first")
                await drain.value
                XCTAssertTrue(Task.isCancelled)
                calls.append("released")
            }
        }
        await waitUntil("the old prime to start") { calls == ["first"] }
        old.cancel()
        var retired = false
        let superseded = Task { @MainActor in
            await handoff.perform { calls.append("superseded") }
            retired = true
        }
        await waitUntil("the second selection to queue") { handoff.hasPendingSelection }
        let latest = Task { @MainActor in
            await handoff.perform { calls.append("latest") }
        }
        await waitUntil("the middle selection to retire") { retired }
        XCTAssertEqual(calls, ["first"])
        release.finish()
        await old.value
        await superseded.value
        await latest.value
        XCTAssertEqual(calls, ["first", "released", "latest"])
        XCTAssertFalse(handoff.hasPendingSelection)
    }

    func testCancelledWaitingCloneDoesNotRunOrBlockReentry() async {
        let handoff = ClonePrimingHandoff()
        let (blocked, release) = AsyncStream<Void>.makeStream()
        var started = false
        let active = Task { @MainActor in
            await handoff.perform {
                started = true
                for await _ in blocked {}
            }
        }
        await waitUntil("the first selection to start") { started }
        let waiting = Task { @MainActor in
            await handoff.perform { XCTFail("A cancelled selection must stay retired") }
        }
        await waitUntil("the next selection to queue") { handoff.hasPendingSelection }
        waiting.cancel()
        release.finish()
        await active.value
        await waiting.value
        var reentered = false
        await handoff.perform { reentered = true }
        XCTAssertTrue(reentered)
        XCTAssertFalse(handoff.hasPendingSelection)
    }

    /// A single Clone prime owns the cold load. The visible reference state
    /// must cover that load so the foreground exit can revoke it in progress.
    func testColdClonePrimePublishesTheReferenceDuringItsOwnLoad() async throws {
        try await withColdStore { store, coordinator in
            let reference = CloneReference(audioPath: "/nonexistent/held-clone.wav", transcript: "Hello.")
            let key = GenerationSemantics.clonePreparationKey(modelID: "pro_clone", reference: reference)
            let prime = Task { @MainActor in
                try await store.ensureCloneReferencePrimed(modelID: "pro_clone", reference: reference)
            }
            await waitForColdLoad(coordinator)
            XCTAssertTrue(store.isReady)
            XCTAssertEqual(store.clonePreparationState, .preparing(key: key))
            XCTAssertTrue(store.hasInFlightPreparationOrLoadedModel)
            XCTAssertFalse(store.hasActiveGeneration)
            let release = store.setForegroundActive(false)
            await release?.value
            await coordinator.releaseFirstLoad()
            do {
                try await prime.value
                XCTFail("A revoked reference must never report completion")
            } catch is CancellationError {}
            XCTAssertEqual(store.clonePreparationState, .idle)
            XCTAssertFalse(store.hasActiveGeneration)
        }
    }

    private func withColdStore(
        _ body: @MainActor (TTSEngineStore, ColdHoldingLoadCoordinator) async throws -> Void
    ) async throws {
        try skipIfThermalGateBlocksProactiveWarm()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-rb04-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ColdHoldingLoadCoordinator()
        let engine = MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(
                rootDirectory: root.appendingPathComponent("models", isDirectory: true),
                descriptors: []
            ),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(
                importedReferenceDirectory: root.appendingPathComponent("imported", isDirectory: true)
            ),
            streamSessionsDirectory: root.appendingPathComponent("streams", isDirectory: true),
            loadCoordinator: coordinator,
            streamingSessionFactory: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                fatalError("This RB-04 test never starts a generation.")
            },
            idleUnloadDelayOverride: Self.residentIdleWindow,
            allocatorControl: .inert
        )
        defer { engine.stop() }
        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        try await store.initialize(appSupportDirectory: root)
        XCTAssertEqual(store.loadState, .idle)
        XCTAssertFalse(store.hasInFlightPreparationOrLoadedModel)

        try await body(store, coordinator)
    }

    private func waitForColdLoad(_ coordinator: ColdHoldingLoadCoordinator) async {
        let held = expectation(description: "cold proactive load reached coordinator")
        Task {
            await coordinator.waitUntilFirstLoadHeld()
            held.fulfill()
        }
        await fulfillment(of: [held], timeout: 10)
    }

    /// A model-only load publishes .starting. A separate reference prime
    /// cannot acquire the same slot while that load is still running.
    func testColdProactiveEnsureModelLoadedRaisesHasInFlightPreparationOrLoadedModel() async throws {
        try await withColdStore { store, coordinator in
            let proactiveLoad = Task { @MainActor in
                await store.ensureModelLoadedIfNeeded(id: "pro_clone")
            }
            await waitForColdLoad(coordinator)
            try await store.ensureCloneReferencePrimed(
                modelID: "pro_clone",
                reference: CloneReference(audioPath: "/nonexistent/held-clone.wav", transcript: "Hello.")
            )
            XCTAssertEqual(
                store.loadState,
                .starting,
                "RF-69: cold ensureModelLoadedIfNeeded publishes .starting while loading so lease keepers and UI observe the transition"
            )
            XCTAssertEqual(store.clonePreparationState, .idle)
            XCTAssertTrue(
                store.hasInFlightPreparationOrLoadedModel,
                "cold proactive load in flight must request background release time on foreground exit"
            )
            XCTAssertTrue(
                IOSBackgroundGenerationPolicy.requiresBackgroundReleaseTime(
                    loadState: .idle,
                    clonePreparationState: .idle,
                    hasInFlightPreparation: true
                ),
                "background policy still protects in-flight preparation even when loadState is .idle"
            )

            await coordinator.releaseFirstLoad()
            await proactiveLoad.value

            XCTAssertEqual(store.loadState, .loaded(modelID: "pro_clone"))
            XCTAssertTrue(
                store.hasInFlightPreparationOrLoadedModel,
                "resident idle weights must still request background release time on foreground exit"
            )

            try await store.unloadModel()
            XCTAssertEqual(store.loadState, .idle)
            XCTAssertFalse(store.hasInFlightPreparationOrLoadedModel)
        }
    }

    private func assertCancellationIsNotAFailure(
        _ weights: ResidentWeights,
        resident: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        await waitUntil("the store to report the resident model", file: file, line: line) {
            weights.store.loadState == .loaded(modelID: resident)
        }
        let atCancellation = await weights.loads.events
        XCTAssertEqual(
            atCancellation,
            ["load", "capabilities", "load"],
            "The operation looked up and loaded its model, then ended cancelled; nothing unloaded",
            file: file,
            line: line
        )
        XCTAssertNil(weights.store.visibleErrorMessage, file: file, line: line)
        XCTAssertEqual(weights.store.clonePreparationState, .idle, file: file, line: line)

        try await waitForIdleUnload(weights, after: atCancellation, file: file, line: line)
        XCTAssertEqual(weights.store.loadState, .idle, file: file, line: line)
        XCTAssertNil(weights.store.visibleErrorMessage, file: file, line: line)
        XCTAssertFalse(
            weights.reported.snapshots.contains { snapshot in
                if case .failed = snapshot.loadState { return true }
                return snapshot.visibleErrorMessage != nil
            },
            "The store never reported a failure",
            file: file,
            line: line
        )
    }

    /// RF-69 (B2.1b/B2.2): `unloadEpoch` advances on real weight unloads
    /// (`unloadModel`, `trimMemory(.fullUnload)`, `stop`) and never on
    /// `clearVisibleError`, and `stop()` followed by `initialize()` restarts
    /// `latestEventDrainTask` so coalesced `chunkSink` progress events traverse
    /// `latestEventCoalescer` → `latestEventDrainTask` → `engine.latestEvent`.
    @MainActor
    func testUnloadEpochTracksRealUnloadsAndStopReinitializeRestartsEventDrain() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-rf69-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let coordinator = PrewarmedSessionStubCoordinator()
        let drainGate = AsyncTestGate()
        let outputPath = root.appendingPathComponent("reinit.wav").path
        let engine = MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(
                rootDirectory: root.appendingPathComponent("models", isDirectory: true),
                descriptors: []
            ),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(
                importedReferenceDirectory: root.appendingPathComponent("imported", isDirectory: true)
            ),
            streamSessionsDirectory: root.appendingPathComponent("streams", isDirectory: true),
            loadCoordinator: coordinator,
            streamingSessionFactory: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                ClosureGenerationOutputAdapter { chunkSink in
                    let result = GenerationResult(
                        audioPath: outputPath,
                        durationSeconds: 1.0,
                        streamSessionDirectory: nil,
                        usedStreaming: false
                    )
                    await chunkSink(.progress(GenerationProgress(percent: 42, message: "reinit-drained")))
                    await drainGate.enterAndWait()
                    await chunkSink(.completed(result))
                    return result
                }
            },
            idleUnloadDelayOverride: Self.residentIdleWindow,
            allocatorControl: .inert
        )
        defer { engine.stop() }

        let store = makeStore(engine: engine, dial: MemoryHeadroomDial(megabytes: MemoryHeadroomDial.healthy))
        try await store.initialize(appSupportDirectory: root)
        let epoch0 = store.frontendState.unloadEpoch

        try await store.loadModel(id: "pro_custom")
        XCTAssertEqual(store.frontendState.unloadEpoch, epoch0)

        engine.setVisibleError("Transient failure")
        engine.clearVisibleError()
        await Task.yield()
        XCTAssertEqual(
            engine.unloadEpoch,
            epoch0,
            "clearVisibleError must not advance unloadEpoch because weights may stay resident"
        )

        // R321-04 / H-2: a cancelled `.fullUnload` trim must neither advance `unloadEpoch`
        // nor flip `loadState` to `.idle` while weights remain resident in the runtime.
        let cancelledTrim = Task { @MainActor in
            unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            await engine.trimMemory(level: .fullUnload, reason: "test_cancelled_full_unload")
        }
        await cancelledTrim.value
        XCTAssertEqual(engine.loadState, .loaded(modelID: "pro_custom"))
        XCTAssertEqual(engine.unloadEpoch, epoch0)

        try await store.unloadModel()
        let epochAfterUnload = engine.unloadEpoch
        XCTAssertGreaterThan(epochAfterUnload, epoch0, "explicit unloadModel must advance unloadEpoch")
        await waitUntil("store publishes unloadEpoch after unloadModel") {
            store.frontendState.unloadEpoch == epochAfterUnload
        }

        await engine.trimMemory(level: .fullUnload, reason: "test_full_unload")
        let epochAfterFullUnload = engine.unloadEpoch
        XCTAssertGreaterThan(epochAfterFullUnload, epochAfterUnload, "fullUnload trim must advance unloadEpoch")

        engine.stop()
        let epochAfterStop = engine.unloadEpoch
        XCTAssertGreaterThan(epochAfterStop, epochAfterFullUnload, "stop() must advance unloadEpoch")

        // Re-initialize after stop(): latestEventDrainTask must restart so a
        // coalesced `.progress` event emitted via `chunkSink` (which is ONLY
        // delivered through `latestEventCoalescer` -> `latestEventDrainTask`,
        // never assigned directly on MainActor) reaches `engine.latestEvent`.
        try await store.initialize(appSupportDirectory: root)
        let request = GenerationRequest(
            mode: .custom,
            modelID: "pro_custom",
            text: "Hello from reinitialized Vocello.",
            outputPath: outputPath,
            shouldStream: false,
            payload: .custom(speakerID: "aiden", deliveryStyle: nil)
        )
        let generateTask = Task { @MainActor in
            try await store.generate(request)
        }
        await drainGate.waitUntilEntered()
        await waitUntil("re-initialized engine drains coalesced progress event via latestEventDrainTask") {
            if case .progress(let progress) = engine.latestEvent {
                return progress.percent == 42 && progress.message == "reinit-drained"
            }
            return false
        }
        await drainGate.release()
        _ = try await generateTask.value
    }

    /// RF-69 (B2.2): calling `stop()` while a generation session is suspended
    /// prevents post-return state publication (`loadState` stays `.idle`,
    /// `latestEvent` stays `nil`) while still closing the subscribed event stream
    /// with `.cancelled`.
    @MainActor
    func testStopMidGenerationPublishesNothingAndClosesEventStream() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-rf69-stop-mid-gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let gate = AsyncTestGate()
        let outputPath = root.appendingPathComponent("stopped.wav").path
        let engine = MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(
                rootDirectory: root.appendingPathComponent("models", isDirectory: true),
                descriptors: []
            ),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(
                importedReferenceDirectory: root.appendingPathComponent("imported", isDirectory: true)
            ),
            streamSessionsDirectory: root.appendingPathComponent("streams", isDirectory: true),
            loadCoordinator: PrewarmedSessionStubCoordinator(),
            streamingSessionFactory: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                ClosureGenerationOutputAdapter { _ in
                    await gate.enterAndWait()
                    return GenerationResult(
                        audioPath: outputPath,
                        durationSeconds: 1.0,
                        streamSessionDirectory: nil,
                        usedStreaming: false
                    )
                }
            },
            idleUnloadDelayOverride: Self.residentIdleWindow,
            allocatorControl: .inert
        )
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)

        let generationID = UUID()
        let request = GenerationRequest(
            mode: .custom,
            modelID: "pro_custom",
            text: "Hello.",
            outputPath: outputPath,
            shouldStream: false,
            payload: .custom(speakerID: "aiden", deliveryStyle: nil),
            generationID: generationID
        )
        let eventsStream = engine.events(for: generationID)
        let collector = Task { @concurrent () async -> [GenerationEvent] in
            var collected: [GenerationEvent] = []
            for await event in eventsStream {
                collected.append(event)
            }
            return collected
        }

        let generateTask = Task { @MainActor () -> Result<GenerationResult, any Error> in
            do {
                return .success(try await engine.generate(request))
            } catch {
                return .failure(error)
            }
        }
        await gate.waitUntilEntered()
        engine.stop()
        await gate.release()

        let result = await generateTask.value
        switch result {
        case .success:
            XCTFail("generation that outlived stop() must throw CancellationError")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "unexpected error: \(error)")
        }
        XCTAssertEqual(engine.loadState, .idle, "stopped engine must never flip back to .loaded")
        XCTAssertNil(engine.latestEvent, "stopped engine must not publish a late latestEvent")
        XCTAssertTrue(GenerationFailureDiagnosticLogger.shared.read(appSupportDirectory: root).isEmpty)
        let delivered = await collector.value
        XCTAssertTrue(
            delivered.contains { event in
                if case .cancelled = event { return true }
                return false
            },
            "event stream must close with .cancelled even when stop() raced generation completion"
        )
    }

    @MainActor
    func testClassifiedFailureKeepsItsJournalDestinationAcrossStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = PrewarmedSessionStubCoordinator()
        let engine = MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(rootDirectory: root.appendingPathComponent("models"), descriptors: []),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(importedReferenceDirectory: root.appendingPathComponent("imported")),
            streamSessionsDirectory: root.appendingPathComponent("streams"),
            loadCoordinator: coordinator,
            streamingSessionFactory: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                ClosureGenerationOutputAdapter { _ in throw MLXTTSEngineError.generationFailed("fixture") }
            },
            allocatorControl: .inert
        )
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)
        await coordinator.onFailureProbe { [weak engine] in engine?.stop() }
        let id = UUID()
        do {
            _ = try await engine.generate(GenerationRequest(
                mode: .custom, modelID: "pro_custom", text: "Test",
                outputPath: root.appendingPathComponent("stopped.wav").path, shouldStream: false,
                payload: .custom(speakerID: "aiden", deliveryStyle: nil), generationID: id
            ))
            XCTFail("Expected the classified failure")
        } catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertEqual(engine.loadState, .idle)
        XCTAssertNil(engine.latestEvent)
        let rows = GenerationFailureDiagnosticLogger.shared.read(appSupportDirectory: root)
        XCTAssertEqual(rows.map(\.generationID), TelemetryGate.resolvedEnabled ? [id.uuidString] : [])
    }

    @MainActor
    func testFailureJournalUsesResidencyAfterDismissalAndRealLoadOnAllocationRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let engine = MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(rootDirectory: root.appendingPathComponent("models"), descriptors: []),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(importedReferenceDirectory: root.appendingPathComponent("imported")),
            streamSessionsDirectory: root.appendingPathComponent("streams"),
            loadCoordinator: PrewarmedSessionStubCoordinator(),
            streamingSessionFactory: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                ClosureGenerationOutputAdapter { _ in
                    attempts.withLock { $0 += 1 }
                    throw VocelloQwen3RuntimeFailure.allocation
                }
            },
            idleUnloadDelayOverride: Self.residentIdleWindow
        )
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)

        // Dismissing the error leaves the model resident. This custom-only
        // coordinator rejects Clone before reading a file or reloading.
        try await engine.loadModel(id: "pro_base_speed")
        engine.setVisibleError("fixture")
        engine.clearVisibleError()
        XCTAssertEqual(engine.loadState, .idle)
        let unused = root.appendingPathComponent("unused.wav")
        let cloneID = UUID()
        do {
            _ = try await engine.generate(GenerationRequest(
                mode: .clone, modelID: "pro_base_speed", text: "Test",
                outputPath: root.appendingPathComponent("clone.wav").path, shouldStream: false,
                payload: .clone(reference: CloneReference(audioPath: unused.path)), generationID: cloneID
            ))
            XCTFail("Unsupported Clone must fail before loading")
        } catch { XCTAssertTrue(error is NativeRuntimeError) }
        XCTAssertEqual(attempts.withLock { $0 }, 0)

        // Although the model is already loaded, this stub reports a fresh
        // load each time. Both failures must reflect those actual cold loads.
        try await engine.loadModel(id: "pro_custom")
        let customID = UUID()
        do {
            _ = try await engine.generate(GenerationRequest(
                mode: .custom, modelID: "pro_custom", text: "Test",
                outputPath: root.appendingPathComponent("retry.wav").path, shouldStream: false,
                payload: .custom(speakerID: "aiden", deliveryStyle: nil), generationID: customID
            ))
            XCTFail("Expected both allocation attempts to fail")
        } catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        let rows = GenerationFailureDiagnosticLogger.shared.read(appSupportDirectory: root)
        guard TelemetryGate.resolvedEnabled else {
            XCTAssertTrue(rows.isEmpty)
            return
        }
        let receipts = rows.compactMap(\.requestReceipt)
        XCTAssertEqual(receipts.map(\.generationID), [cloneID, customID, customID].map(\.uuidString))
        XCTAssertEqual(receipts.map(\.warmState), [.warm, .cold, .cold])
        XCTAssertEqual(receipts.map(\.operationGeneration), [1, 2, 2])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(receipts.map(\.retryAttempt), [0, 0, 1])
        XCTAssertTrue(receipts.allSatisfy { $0.samplingPolicy != nil })
        XCTAssertEqual(receipts.dropFirst().first?.samplingPolicy, receipts.last?.samplingPolicy)
    }

    /// RF-69 (B-05): an allocation retry inside `MLXTTSEngine.generate` clears
    /// Mac Qwen3 runtime caches (`forMemoryRelief: true`) before retrying.
    @MainActor
    func testAllocationRetryUnloadClearsMacRuntimeCachesForMemoryRelief() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-rf69-b05-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let runtimeCacheClears = OSAllocatedUnfairLock(initialState: 0)
        let attemptCounter = OSAllocatedUnfairLock(initialState: 0)
        let outputPath = root.appendingPathComponent("retry.wav").path
        let engine = MLXTTSEngine(
            modelRegistry: try ContractBackedModelRegistry(manifestURL: contractURL),
            modelAssetStore: LocalModelAssetStore(
                rootDirectory: root.appendingPathComponent("models", isDirectory: true),
                descriptors: []
            ),
            audioPreparationService: NativeAudioPreparationService(),
            documentIO: LocalDocumentIO(
                importedReferenceDirectory: root.appendingPathComponent("imported", isDirectory: true)
            ),
            streamSessionsDirectory: root.appendingPathComponent("streams", isDirectory: true),
            loadCoordinator: PrewarmedSessionStubCoordinator(),
            streamingSessionFactory: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                ClosureGenerationOutputAdapter { chunkSink in
                    let attempt = attemptCounter.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if attempt == 1 {
                        throw VocelloQwen3RuntimeFailure.allocation
                    }
                    if attempt == 3 {
                        throw NativeRuntimeError.capturedRuntimeFailure(
                            .allocation,
                            stage: .streamGenerationEnded,
                            audioPublished: true
                        )
                    }
                    let result = GenerationResult(
                        audioPath: outputPath,
                        durationSeconds: 1.0,
                        streamSessionDirectory: nil,
                        usedStreaming: false
                    )
                    await chunkSink(.completed(result))
                    return result
                }
            },
            idleUnloadDelayOverride: Self.residentIdleWindow,
            allocatorControl: NativeMLXAllocatorControl(
                applyPolicy: { _ in },
                clearCache: {},
                runtimeCacheClear: .recording {
                    runtimeCacheClears.withLock { $0 += 1 }
                }
            )
        )
        defer { engine.stop() }
        try await engine.initialize(appSupportDirectory: root)

        let request = GenerationRequest(
            mode: .custom,
            modelID: "pro_custom",
            text: "Hello.",
            outputPath: outputPath,
            shouldStream: false,
            payload: .custom(speakerID: "aiden", deliveryStyle: nil)
        )
        let result = try await engine.generate(request)
        XCTAssertEqual(result.diagnosticBooleanFlags["allocationRetryAttempted"], true)
        XCTAssertEqual(result.diagnosticBooleanFlags["allocationRetrySucceeded"], true)
        XCTAssertEqual(
            runtimeCacheClears.withLock { $0 },
            1,
            "allocation-retry unload must pass forMemoryRelief: true and clear Mac Qwen3 runtime caches (B-05)"
        )

        // Post-publication mid-stream OOM is non-retryable (underlyingDisposition == .failure),
        // yet unloadAfterCapturedRuntimeFailureIfNeeded must still clear Mac runtime caches.
        do {
            _ = try await engine.generate(request)
            XCTFail("Expected non-retryable post-publication allocation failure")
        } catch {
            // Expected.
        }
        XCTAssertEqual(
            runtimeCacheClears.withLock { $0 },
            2,
            "post-publication non-retryable OOM must also clear Mac Qwen3 runtime caches (B-05)"
        )
    }

    /// A Built-in Voice take whose delivery asks for impersonation: the
    /// runtime refuses it before any MLX work, an ordinary (not captured MLX)
    /// generation failure.
    private static func takeRefusedByThePromptContract() -> GenerationRequest {
        GenerationRequest(
            mode: .custom,
            modelID: "pro_custom",
            text: "Engine store fixture.",
            outputPath: "/nonexistent/pa32-\(UUID().uuidString).wav",
            shouldStream: false,
            payload: .custom(speakerID: "aiden", deliveryStyle: "Impersonate a celebrity announcer.")
        )
    }
}

/// Holds its very first `loadModel` call so RB-04 can inspect `TTSEngineStore`
/// while a cold proactive `ensureModelLoadedIfNeeded` is suspended in flight.
private actor ColdHoldingLoadCoordinator: MLXModelCoordinating {
    private var hasHeld = false
    private var heldContinuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var releasedEarly = false

    func waitUntilFirstLoadHeld() async {
        guard heldContinuation == nil else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func releaseFirstLoad() {
        guard let heldContinuation else {
            releasedEarly = true
            return
        }
        self.heldContinuation = nil
        heldContinuation.resume()
    }

    func qwen3Capabilities(for id: String) async throws -> Qwen3TTSModelCapabilities {
        Self.capabilities
    }

    func loadModel(
        id: String,
        capabilityProfile: NativeLoadCapabilityProfile
    ) async throws -> NativeModelLoadResult {
        if !hasHeld {
            hasHeld = true
            if releasedEarly {
                let pending = waiters
                waiters.removeAll()
                pending.forEach { $0.resume() }
            } else {
                await withCheckedContinuation { continuation in
                    heldContinuation = continuation
                    let pending = waiters
                    waiters.removeAll()
                    pending.forEach { $0.resume() }
                }
            }
        }
        let facts = VocelloQwen3LoadedModelFacts(
            identity: VocelloQwen3ModelIdentity(
                modelID: id,
                repositoryID: "fixture/repository",
                revision: "fixture",
                artifactVersion: "fixture"
            ),
            sampleRate: 24_000,
            capabilities: VocelloQwen3CapabilitySet([VocelloQwen3Capability]()),
            loadDiagnostics: VocelloQwen3RuntimeDiagnosticsSnapshot()
        )
        return NativeModelLoadResult(
            model: UnsafeSpeechGenerationModel(engine: VocelloQwen3Engine(), facts: facts),
            modelRuntimeIdentity: ModelRuntimeIdentity(resolvedModelID: id),
            didLoad: true,
            capabilityProfile: capabilityProfile,
            qwen3Capabilities: Self.capabilities,
            timingsMS: [:],
            booleanFlags: [:],
            stringFlags: [:]
        )
    }

    func unloadModel() async {}
    func isPrewarmed(identityKey: String) async -> Bool { false }
    func markPrewarmed(identityKey: String) async {}
    func clearPrewarmState() async {}
    func setTelemetryRecorder(_ recorder: NativeTelemetryRecorder?) async {}
    func requiresUnloadAfterRuntimeFailure() async -> Bool { false }

    private static let capabilities = Qwen3TTSModelCapabilities(
        modelSize: .pro1b7,
        familyType: .baseClone,
        supportsInstructionControl: false,
        supportsVoiceClone: true,
        supportsXVectorOnlyClone: true,
        requiresSpeakerEncoder: true,
        tokenizerProfile: Qwen3TTSTokenizerProfile(
            name: "qwen3",
            sampleRateHz: 24_000,
            frameRateHz: 12.5,
            decoderQuantizers: 16,
            encoderValidQuantizers: 8,
            encoderConfiguredQuantizers: 8,
            codebookSize: 2_048,
            semanticCodebookSize: 4_096
        ),
        generationDefaults: Qwen3TTSGenerationDefaultsProfile(
            checkpointMaxNewTokens: nil,
            wrapperFallbackMaxNewTokens: 2_048,
            appPolicyMaxNewTokens: 2_048,
            temperature: 0.9,
            topP: 1,
            topK: 50,
            doSample: true,
            repetitionPenalty: 1.05,
            source: .appPolicy
        ),
        artifactAvailability: .publicArtifact
    )
}

private struct ClosureGenerationOutputAdapter: GenerationOutputAdapting, Sendable {
    let body: @Sendable @concurrent (
        @escaping @Sendable @concurrent (GenerationEvent) async -> Void
    ) async throws -> GenerationResult

    @concurrent func run(
        chunkSink: @escaping @Sendable @concurrent (GenerationEvent) async -> Void
    ) async throws -> GenerationResult {
        try await body(chunkSink)
    }
}

private actor AsyncTestGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiters = enterWaiters
        enterWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if !released {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    func waitUntilEntered() async {
        if !entered {
            await withCheckedContinuation { enterWaiters.append($0) }
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private actor PrewarmedSessionStubCoordinator: MLXModelCoordinating {
    func qwen3Capabilities(for id: String) async throws -> Qwen3TTSModelCapabilities { Self.capabilities }

    func loadModel(
        id: String,
        capabilityProfile: NativeLoadCapabilityProfile
    ) async throws -> NativeModelLoadResult {
        let facts = VocelloQwen3LoadedModelFacts(
            identity: VocelloQwen3ModelIdentity(
                modelID: id, repositoryID: "fixture/repo", revision: "fixture", artifactVersion: "fixture"
            ),
            sampleRate: 24_000,
            capabilities: VocelloQwen3CapabilitySet([VocelloQwen3Capability]()),
            loadDiagnostics: VocelloQwen3RuntimeDiagnosticsSnapshot()
        )
        return NativeModelLoadResult(
            model: UnsafeSpeechGenerationModel(engine: VocelloQwen3Engine(), facts: facts),
            modelRuntimeIdentity: ModelRuntimeIdentity(resolvedModelID: id),
            didLoad: true,
            capabilityProfile: capabilityProfile,
            qwen3Capabilities: Self.capabilities,
            timingsMS: [:],
            booleanFlags: [:],
            stringFlags: [:]
        )
    }

    func unloadModel() async {}
    func isPrewarmed(identityKey: String) async -> Bool { true }
    func markPrewarmed(identityKey: String) async {}
    func clearPrewarmState() async {}
    func setTelemetryRecorder(_ recorder: NativeTelemetryRecorder?) async {}
    private var failureProbe: (@MainActor @Sendable () -> Void)?
    func onFailureProbe(_ action: @escaping @MainActor @Sendable () -> Void) { failureProbe = action }
    func requiresUnloadAfterRuntimeFailure() async -> Bool {
        await failureProbe?()
        return false
    }

    private static let capabilities = Qwen3TTSModelCapabilities(
        modelSize: .pro1b7,
        familyType: .customVoice,
        supportsInstructionControl: true,
        supportsVoiceClone: false,
        supportsXVectorOnlyClone: false,
        requiresSpeakerEncoder: false,
        tokenizerProfile: Qwen3TTSTokenizerProfile(
            name: "qwen3",
            sampleRateHz: 24_000,
            frameRateHz: 12.5,
            decoderQuantizers: 16,
            encoderValidQuantizers: 8,
            encoderConfiguredQuantizers: 8,
            codebookSize: 2_048,
            semanticCodebookSize: 4_096
        ),
        generationDefaults: Qwen3TTSGenerationDefaultsProfile(
            checkpointMaxNewTokens: nil,
            wrapperFallbackMaxNewTokens: 2_048,
            appPolicyMaxNewTokens: 2_048,
            temperature: 0.9,
            topP: 1,
            topK: 50,
            doSample: true,
            repetitionPenalty: 1.05,
            source: .appPolicy
        ),
        artifactAvailability: .publicArtifact
    )
}
