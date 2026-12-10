import Combine
import Foundation

public struct TTSEngineFrontendState: Equatable, Sendable {
    public let isReady: Bool
    public let lifecycleState: EngineLifecycleState
    public let loadState: EngineLoadState
    public let clonePreparationState: ClonePreparationState
    public let latestEvent: GenerationEvent?
    public let visibleErrorMessage: String?
    public let unloadEpoch: UInt64
    public let isModelHibernated: Bool

    public init(
        isReady: Bool,
        lifecycleState: EngineLifecycleState,
        loadState: EngineLoadState,
        clonePreparationState: ClonePreparationState,
        latestEvent: GenerationEvent?,
        visibleErrorMessage: String?,
        unloadEpoch: UInt64 = 0,
        isModelHibernated: Bool = false
    ) {
        self.isReady = isReady
        self.lifecycleState = lifecycleState
        self.loadState = loadState
        self.clonePreparationState = clonePreparationState
        self.latestEvent = latestEvent
        self.visibleErrorMessage = visibleErrorMessage
        self.unloadEpoch = unloadEpoch
        self.isModelHibernated = isModelHibernated
    }

    public init(
        snapshot: TTSEngineSnapshot,
        latestEvent: GenerationEvent? = nil,
        lifecycleState: EngineLifecycleState? = nil,
        unloadEpoch: UInt64 = 0,
        isModelHibernated: Bool = false
    ) {
        let resolvedLifecycleState = lifecycleState
            ?? Self.defaultLifecycleState(
                isReady: snapshot.isReady,
                loadState: snapshot.loadState,
                visibleErrorMessage: snapshot.visibleErrorMessage
            )
        self.init(
            isReady: snapshot.isReady,
            lifecycleState: resolvedLifecycleState,
            loadState: snapshot.loadState,
            clonePreparationState: snapshot.clonePreparationState,
            latestEvent: latestEvent,
            visibleErrorMessage: snapshot.visibleErrorMessage,
            unloadEpoch: unloadEpoch,
            isModelHibernated: isModelHibernated
        )
    }

    public func updating(
        latestEvent: GenerationEvent? = nil,
        lifecycleState: EngineLifecycleState? = nil
    ) -> TTSEngineFrontendState {
        TTSEngineFrontendState(
            isReady: isReady,
            lifecycleState: lifecycleState ?? self.lifecycleState,
            loadState: loadState,
            clonePreparationState: clonePreparationState,
            latestEvent: latestEvent ?? self.latestEvent,
            visibleErrorMessage: visibleErrorMessage,
            unloadEpoch: unloadEpoch,
            isModelHibernated: isModelHibernated
        )
    }

    public func withoutPreviewAudioPayload() -> TTSEngineFrontendState {
        TTSEngineFrontendState(
            isReady: isReady,
            lifecycleState: lifecycleState,
            loadState: loadState,
            clonePreparationState: clonePreparationState,
            latestEvent: latestEvent?.withoutPreviewAudioPayload(),
            visibleErrorMessage: visibleErrorMessage,
            unloadEpoch: unloadEpoch,
            isModelHibernated: isModelHibernated
        )
    }

    private static func defaultLifecycleState(
        isReady: Bool,
        loadState: EngineLoadState,
        visibleErrorMessage: String?
    ) -> EngineLifecycleState {
        if isReady {
            return .connected
        }
        if case .starting = loadState {
            if let visibleErrorMessage,
               !visibleErrorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .recovering
            }
            return .launching
        }
        if let visibleErrorMessage,
           !visibleErrorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failed
        }
        return .idle
    }
}

@MainActor
public protocol TTSEngine: ObservableObject {
    var modelRegistry: any ModelRegistry { get }
    var loadState: EngineLoadState { get }
    var clonePreparationState: ClonePreparationState { get }
    var latestEvent: GenerationEvent? { get }
    var isReady: Bool { get }
    var visibleErrorMessage: String? { get }
    var unloadEpoch: UInt64 { get }

    func supportDecision(for request: GenerationRequest) -> GenerationSupportDecision
    func start()
    func stop()
    func initialize(appSupportDirectory: URL) async throws
    func ping() async throws -> Bool
    func loadModel(id: String) async throws
    func unloadModel() async throws
    func prepareAudio(_ request: AudioPreparationRequest) async throws -> AudioNormalizationResult
    func ensureModelLoadedIfNeeded(id: String) async
    func prewarmModelIfNeeded(for request: GenerationRequest) async
    func ensureCloneReferencePrimed(modelID: String, reference: CloneReference) async throws
    func cancelClonePreparationIfNeeded() async
    /// BG-01: stops the proactive model work in flight (a clone prime, the
    /// saved-voice prompt prebuild) when the app stops being active. A running
    /// take's state is untouched, unlike `cancelClonePreparationIfNeeded`
    /// (B-10); in-flight work settles at its next cancellation point. No
    /// default: each engine names its own proactive work.
    func cancelProactiveModelWork() async
    func generate(_ request: GenerationRequest) async throws -> GenerationResult
    func listPreparedVoices() async throws -> [PreparedVoice]
    func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?
    ) async throws -> PreparedVoiceCandidate
    func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?,
        enrollmentMetadata: PreparedVoiceEnrollmentMetadata?
    ) async throws -> PreparedVoiceCandidate
    func commitPreparedVoiceCandidate(id: UUID) async throws -> PreparedVoice
    func discardPreparedVoiceCandidate(id: UUID) async throws
    /// The candidate of a review surface that has closed (F-01): nothing is left
    /// to show a failure to, so the store finishes a discard it cannot do now.
    func discardAbandonedPreparedVoiceCandidate(id: UUID) async
    func enrollPreparedVoice(name: String, audioPath: String, transcript: String?) async throws -> PreparedVoice
    func deletePreparedVoice(id: String) async throws
    func importReferenceAudio(from sourceURL: URL) throws -> ImportedReferenceAudio
    func exportGeneratedAudio(from sourceURL: URL, to destinationURL: URL) throws -> ExportedDocument
    func clearGenerationActivity()
    func clearVisibleError()
}

/// Engines that expose the full, ordered `GenerationEvent` stream — with each chunk's
/// preview PCM payload **intact** (the `latestEvent` snapshot strips it, and coalescing
/// drops intermediate chunks). In-process consumers (`TTSEngineStore` in the macOS and
/// iOS apps, and the CLI) drain this to play or follow streamed audio during generation.
/// A subscribed generation always closes with exactly one `.completed`, `.cancelled`, or
/// `.failed` event, including preflight/admission failures.
public protocol TTSEngineEventStreaming: AnyObject {
    func events(for generationID: UUID) -> AsyncStream<GenerationEvent>
}

public extension TTSEngine {
    /// Monotonic counter incremented when the engine actually unloads resident
    /// weights (`unloadModel()`, `trimMemory(.fullUnload)`, `stop()`, or an
    /// internal failure/idle unload). `clearVisibleError()` does not increment
    /// it because weights may remain resident.
    var unloadEpoch: UInt64 { 0 }

    /// Engines without a store that remembers discards drop the failure.
    func discardAbandonedPreparedVoiceCandidate(id: UUID) async {
        try? await discardPreparedVoiceCandidate(id: id)
    }

    func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?,
        enrollmentMetadata: PreparedVoiceEnrollmentMetadata?
    ) async throws -> PreparedVoiceCandidate {
        try await preparePreparedVoiceCandidate(
            name: name,
            audioPath: audioPath,
            transcript: transcript,
            replacingVoiceID: replacingVoiceID
        )
    }
}

public struct StartupReliabilityCodecFrameRange: Codable, Hashable, Sendable {
    public let start: Int
    public let endExclusive: Int

    public init(start: Int, endExclusive: Int) {
        self.start = start
        self.endExclusive = endExclusive
    }
}

public struct StartupReliabilityCodecReplayResult: Sendable {
    public let incrementalAudio: [Float]
    public let fullAudio: [Float]
    public let sampleRate: Int

    public init(incrementalAudio: [Float], fullAudio: [Float], sampleRate: Int) {
        self.incrementalAudio = incrementalAudio
        self.fullAudio = fullAudio
        self.sampleRate = sampleRate
    }
}

/// A diagnostic codec round trip (audio QC population N2): the speech-tokenizer
/// codes, frames x codebooks, and their production non-streaming decode trimmed
/// to the input's sample count. `didLoadModel` records whether this call loaded
/// the model, so a job can prove it ran on one load.
public struct DiagnosticCodecRoundTripResult: Sendable {
    public let codes: [[Int32]]
    public let audio: [Float]
    public let sampleRate: Int
    public let didLoadModel: Bool

    public init(codes: [[Int32]], audio: [Float], sampleRate: Int, didLoadModel: Bool) {
        self.codes = codes
        self.audio = audio
        self.sampleRate = sampleRate
        self.didLoadModel = didLoadModel
    }
}

public struct StartupReliabilityRuntimeOwnershipSnapshot: Hashable, Codable, Sendable {
    public let modelOperationInFlight: Bool
    public let generationReservationInFlight: Bool

    public init(modelOperationInFlight: Bool, generationReservationInFlight: Bool) {
        self.modelOperationInFlight = modelOperationInFlight
        self.generationReservationInFlight = generationReservationInFlight
    }
}

#if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
/// Diagnostics-only runtime ownership probe. It exposes only booleans and does
/// not grant access to the operation, reservation, model, or MLX state.
@MainActor
public protocol StartupReliabilityRuntimeOwnershipReporting: AnyObject {
    func startupReliabilityRuntimeOwnershipSnapshot()
        async -> StartupReliabilityRuntimeOwnershipSnapshot
}

/// Diagnostics-only capability implemented by the in-process native engine.
/// It is intentionally separate from `TTSEngine`: replay is not a product
/// feature and must never become an ordinary engine requirement.
@MainActor
public protocol StartupReliabilityCodecReplaying: AnyObject {
    func replayStartupReliabilityCodecTrace(
        request: GenerationRequest,
        frames: [[Int32]],
        incrementalRanges: [StartupReliabilityCodecFrameRange]
    ) async throws -> StartupReliabilityCodecReplayResult
}
#endif

@MainActor
public protocol TTSEngineRuntimeControlling: TTSEngine {
    func prefetchInteractiveReadinessIfNeeded(
        for request: GenerationRequest
    ) async -> InteractivePrefetchDiagnostics?
    func setVisibleError(_ message: String?)
    func setAllowsProactiveWarmOperations(_ allow: Bool)
    func recordApplicationMemoryWarning(reason: String) async
    func recordMemoryBudgetTransition(
        from previousBand: IOSMemoryPressureBand,
        to currentBand: IOSMemoryPressureBand,
        reason: String
    ) async
    func trimMemory(level: NativeMemoryTrimLevel, reason: String) async
}

@MainActor
public protocol NativeMemoryReporting: AnyObject {
    func captureMemorySnapshot(role: IOSMemoryProcessRole) async -> IOSMemorySnapshot?
}

@MainActor
public protocol ActiveGenerationCancellable: AnyObject {
    func cancelActiveGeneration(reason: GenerationCancellationReason) async throws
}

public extension ActiveGenerationCancellable {
    func cancelActiveGeneration() async throws {
        try await cancelActiveGeneration(reason: .user)
    }
}

/// Optional capability implemented by engines that support native parallel
/// multi-segment synthesis (`B = 2..4` continuous batching on 16 GB+ Macs
/// under Metal 4; `R400-05`).
@MainActor
public protocol TTSEngineBatchGenerating: AnyObject {
    /// Preferred parallel batch width for this host (`4` on 16 GB+ Macs under
    /// Metal 4; `1` on 8 GB Macs, iOS, and MLX).
    var preferredParallelBatchSize: Int { get }

    /// Synthesizes `requests` in parallel up to `preferredParallelBatchSize`,
    /// preserving per-segment bit-identity with `B = 1` and delivering
    /// published results in strict original order `0..<requests.count`.
    func generateBatch(
        _ requests: [GenerationRequest],
        onSegmentCompleted: (@MainActor @Sendable (Int, GenerationResult) async throws -> Void)?
    ) async throws -> [GenerationResult]
}

/// Optional capability implemented by engines that support fast GPU residency
/// hibernation (`~5 ms` detach + `MADV_DONTNEED`, `~22 ms` wake on next take;
/// `R400-05`).
@MainActor
public protocol TTSEngineHibernating: AnyObject {
    var supportsFastHibernation: Bool { get }
    var isModelHibernated: Bool { get }
    func hibernateModel(reason: String) async
}

public extension TTSEngineHibernating {
    var isModelHibernated: Bool { false }
}
