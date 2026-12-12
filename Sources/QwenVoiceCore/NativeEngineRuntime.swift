import CryptoKit
import Foundation
import VocelloQwen3Core
import OSLog

enum NativeRuntimeStage: String, Codable, Sendable {
    case requestValidation
    case preparedCacheValidation
    case preparedCacheRebuild
    case tokenizerPreparation
    case upstreamModelLoad
    case prewarm
    case clonePreparation
    case streamStartup
    case firstChunk
    case streamGenerationEnded
    case streamCompleted
    case streamFailed
    case unload

    var description: String {
        switch self {
        case .requestValidation:
            return "request validation"
        case .preparedCacheValidation:
            return "prepared cache validation"
        case .preparedCacheRebuild:
            return "prepared cache rebuild"
        case .tokenizerPreparation:
            return "tokenizer preparation"
        case .upstreamModelLoad:
            return "native model load"
        case .prewarm:
            return "model warm-up"
        case .clonePreparation:
            return "clone preparation"
        case .streamStartup:
            return "generation startup"
        case .firstChunk:
            return "first stream chunk"
        case .streamGenerationEnded:
            return "stream generation ended"
        case .streamCompleted:
            return "generation completion"
        case .streamFailed:
            return "generation failure"
        case .unload:
            return "runtime unload"
        }
    }

    /// Whether the stage runs before a take starts streaming (validation, model
    /// load, warm-up, clone preparation or unload). Interface copy for a runtime
    /// failure here speaks of preparing the model, not of a lost take.
    var precedesGeneration: Bool {
        switch self {
        case .requestValidation, .preparedCacheValidation, .preparedCacheRebuild,
             .tokenizerPreparation, .upstreamModelLoad, .prewarm, .clonePreparation, .unload:
            return true
        case .streamStartup, .firstChunk, .streamGenerationEnded, .streamCompleted, .streamFailed:
            return false
        }
    }
}

/// Why the mandatory final audio-quality check rejected a take, from its QC
/// flags. One classification selects both the engine's English message and the
/// interface copy the app hosts present (`GenerationFailurePresentationReason`).
enum NativeAudioQualityRejection: Sendable, Equatable {
    case silentGap
    case noSpeech
    case unstable
    case unclassified

    init(flags: [String]) {
        if flags.contains(where: { $0.hasPrefix("dropout:") }) {
            self = .silentGap
        } else if flags.contains("near_silent") || flags.contains("silent") || flags.contains("empty") {
            self = .noSpeech
        } else if flags.contains("nonfinite") || flags.contains("clipping") || flags.contains("clicks") {
            self = .unstable
        } else {
            self = .unclassified
        }
    }

    /// The flags a rejection error carries as its comma-joined diagnostic detail.
    init(diagnosticDetail: String?) {
        self.init(flags: (diagnosticDetail ?? "").split(separator: ",").map(String.init))
    }
}

enum NativeRuntimeFailureCode: String, Sendable {
    case runtimeFailed = "runtime.failed"
    case audioQualityRejected = "audio.quality_rejected"
    case generationIncomplete = "generation.incomplete"
    /// The script certainly cannot finish in one take's codec-token budget,
    /// refused before generation (CORE-19).
    case scriptTooLongForTake = "generation.script_too_long"
    /// MLX or Metal could not allocate memory (a captured
    /// `VocelloQwen3RuntimeFailure.allocation`), retryable or not.
    case memoryPressure = "runtime.memory_pressure"
}

/// `message` is the engine's English text for the CLI and diagnostics. App hosts
/// present catalog copy in the interface language instead, keyed on the typed
/// `GenerationFailurePresentationReason` this error resolves to (PA-20).
struct NativeRuntimeError: LocalizedError, Sendable {
    let stage: NativeRuntimeStage
    let message: String
    let underlyingDescription: String?
    /// Interface reason of the typed error this one wraps (an unreadable clone
    /// reference, a full disk, a missing model), so a wrapped cause is not
    /// presented as an internal engine failure. Path-free.
    let wrappedPresentationReason: GenerationFailurePresentationReason?
    /// Typed disposition of the wrapped error, captured when the error is
    /// wrapped so terminal and allocation-retry decisions never read the
    /// wrapped error's text.
    let underlyingDisposition: NativeGenerationErrorDisposition
    /// The owned runtime's typed MLX failure behind this error, if any. The
    /// engine unloads the model after one, because MLX stopped mid-evaluation.
    let runtimeFailure: VocelloQwen3RuntimeFailure?
    let failureCode: NativeRuntimeFailureCode
    let diagnosticDetail: String?

    /// `disposition` overrides the one derived from `underlying`; it is set
    /// only where the product knows more than the wrapped error (an allocation
    /// failure after audio was published is not retryable).
    init(
        stage: NativeRuntimeStage,
        message: String,
        underlying: Error? = nil,
        failureCode: NativeRuntimeFailureCode = .runtimeFailed,
        diagnosticDetail: String? = nil,
        disposition: NativeGenerationErrorDisposition? = nil
    ) {
        self.stage = stage
        self.message = message
        self.underlyingDescription = underlying.map { String(reflecting: $0) }
        self.wrappedPresentationReason = underlying.flatMap {
            GenerationFailurePresentationReason.wrapped($0, stage: stage)
        }
        self.underlyingDisposition = disposition
            ?? underlying.map(NativeGenerationTerminalClassifier.disposition(of:))
            ?? .failure
        self.runtimeFailure = underlying.flatMap(
            NativeGenerationTerminalClassifier.capturedRuntimeFailure(in:)
        )
        self.failureCode = failureCode
        self.diagnosticDetail = diagnosticDetail
    }

    var errorDescription: String? {
        message
    }

    static func wrapping(
        _ error: Error,
        stage: NativeRuntimeStage,
        message: String
    ) -> NativeRuntimeError {
        if let runtimeError = error as? NativeRuntimeError {
            return runtimeError
        }
        if let runtimeFailure = error as? VocelloQwen3RuntimeFailure {
            // Reached before any audio was published (load, prewarm, clone
            // conditioning, generation startup); post-publication failures are
            // mapped where the product knows audio already reached the listener.
            return capturedRuntimeFailure(runtimeFailure, stage: stage, audioPublished: false)
        }
        return NativeRuntimeError(
            stage: stage,
            message: "\(message) (\(stage.description)). \(error.localizedDescription)",
            underlying: error
        )
    }

    /// Product error for an MLX failure the owned runtime captured, with
    /// user-facing copy instead of the facade type's generic description.
    ///
    /// Only an allocation failure before any audio reached the listener is
    /// eligible for the single allocation retry: the retry re-runs the take
    /// under the same generation ID and would restart transport sequencing and
    /// frame offsets over preview audio the listener already heard. After
    /// publication the failure stays typed (`memoryPressure`) for telemetry but
    /// ends the take.
    static func capturedRuntimeFailure(
        _ runtimeFailure: VocelloQwen3RuntimeFailure,
        stage: NativeRuntimeStage,
        audioPublished: Bool
    ) -> NativeRuntimeError {
        switch runtimeFailure {
        case .allocation:
            return NativeRuntimeError(
                stage: stage,
                message: "There was not enough memory to finish this take, so it was not saved. Close other apps, then retry to generate a new take.",
                underlying: runtimeFailure,
                failureCode: .memoryPressure,
                disposition: audioPublished ? .failure : .allocationFailure
            )
        case .mlx:
            return NativeRuntimeError(
                stage: stage,
                message: "The on-device voice engine hit an internal error, so this take was not saved. Retry to generate a new take.",
                underlying: runtimeFailure,
                failureCode: .runtimeFailed,
                disposition: .failure
            )
        }
    }

    /// Maps a captured `VocelloQwen3RuntimeFailure` to its product error;
    /// any other error is returned unchanged.
    static func mappingCapturedRuntimeFailure(
        _ error: Error,
        stage: NativeRuntimeStage,
        audioPublished: Bool
    ) -> Error {
        guard let runtimeFailure = error as? VocelloQwen3RuntimeFailure else { return error }
        return capturedRuntimeFailure(runtimeFailure, stage: stage, audioPublished: audioPublished)
    }

    var telemetryNotes: [String: String] {
        var notes = ["nativeRuntimeFailureCode": failureCode.rawValue]
        if failureCode == .audioQualityRejected,
           let diagnosticDetail,
           diagnosticDetail.range(
               of: #"^[a-z0-9_:(),.-]+(?:,[a-z0-9_:(),.-]+)*$"#,
               options: .regularExpression
           ) != nil {
            notes["audioQCFlags"] = diagnosticDetail
        }
        return notes
    }

    /// CORE-19: refused at request validation, before any model work, when
    /// even a fast delivery of the script would overrun the take's budget.
    static func scriptTooLongForTake() -> NativeRuntimeError {
        NativeRuntimeError(
            stage: .requestValidation,
            message: "This script is too long to speak in one take. Shorten it, or split it into shorter takes.",
            failureCode: .scriptTooLongForTake,
            diagnosticDetail: "script_exceeds_single_take_budget"
        )
    }

    static func maximumTokenLimit() -> NativeRuntimeError {
        NativeRuntimeError(
            stage: .streamGenerationEnded,
            message: "This take reached its generation limit before it finished, so the incomplete audio was not saved. Retry to generate a new take.",
            failureCode: .generationIncomplete,
            diagnosticDetail: "maximum_tokens_before_eos"
        )
    }
}

/// Controls whether an attempt owns the durable terminal engine row. The first
/// attempt in allocation recovery defers only a retryable allocation failure;
/// the retry (or any non-retryable terminal) publishes normally. This prevents
/// two contradictory engine rows from sharing one public generation UUID.
enum NativeTelemetryTerminalPolicy: Sendable {
    case publish
    case deferRetryableAllocationFailure
}

/// How a generation error ends the take, decided from the error's type only.
enum NativeGenerationErrorDisposition: Sendable, Equatable {
    /// A typed cancellation: the take emits `.cancelled`, never `.failed`.
    case cancellation
    /// MLX or Metal could not allocate memory; eligible for the single
    /// allocation retry.
    case allocationFailure
    /// Any other failure.
    case failure
}

/// Typed terminal classification for generation errors. Every decision reads
/// the error's type (or the typed disposition a `NativeRuntimeError` captured
/// when it wrapped one), never its message, so rewording an error can neither
/// turn a failure into a cancellation nor trigger or suppress the allocation
/// retry.
enum NativeGenerationTerminalClassifier {
    static func disposition(of error: Error) -> NativeGenerationErrorDisposition {
        if error is CancellationError || (error as? GenerationBatchFailure)?.stopped == true {
            return .cancellation
        }
        if let runtimeError = error as? NativeRuntimeError {
            return runtimeError.underlyingDisposition
        }
        if let runtimeFailure = error as? VocelloQwen3RuntimeFailure {
            switch runtimeFailure {
            case .allocation:
                return .allocationFailure
            case .mlx:
                return .failure
            }
        }
        if let sessionError = error as? VocelloQwen3SessionError,
           case .audioChannelCancelled = sessionError {
            return .cancellation
        }
        if let preparationError = error as? AudioPreparationError,
           case .cancelled = preparationError {
            return .cancellation
        }
        if let downloadError = error as? HuggingFaceDownloader.DownloadError,
           case .cancelled = downloadError {
            return .cancellation
        }
        if let remoteError = error as? RemoteErrorPayload, remoteError.code == .cancelled {
            return .cancellation
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return .cancellation
        }
        if let cocoaError = error as? CocoaError, cocoaError.code == .userCancelled {
            return .cancellation
        }
        return .failure
    }

    static func reason(for error: Error) -> GenerationTerminalReason {
        disposition(of: error) == .cancellation ? .cancelled : .failed
    }

    /// The owned runtime's typed MLX failure behind `error`, if any.
    static func capturedRuntimeFailure(in error: Error) -> VocelloQwen3RuntimeFailure? {
        if let runtimeFailure = error as? VocelloQwen3RuntimeFailure {
            return runtimeFailure
        }
        return (error as? NativeRuntimeError)?.runtimeFailure
    }

    static func isRetryableAllocationFailure(_ error: Error) -> Bool {
        disposition(of: error) == .allocationFailure
    }

    static func shouldPublish(
        error: Error,
        policy: NativeTelemetryTerminalPolicy
    ) -> Bool {
        switch policy {
        case .publish:
            return true
        case .deferRetryableAllocationFailure:
            return !isRetryableAllocationFailure(error)
        }
    }
}

/// Attempt-local so an allocation retry cannot inherit an earlier receipt.
/// A prepared take already owns the exact policy and runtime identity. For
/// earlier failures use only what was observed up to the failed boundary.
struct GenerationAttemptEvidence: Sendable {
    var warmState: EngineWarmState
    var resolvedReceipt: GenerationRequestReceipt?
    var observedModelIdentity: ModelRuntimeIdentity?

    func failureReceipt(
        request: GenerationRequest,
        generationID: UUID,
        samplingConfiguration: VocelloQwen3SamplingConfiguration,
        retryAttempt: Int,
        operationGeneration: UInt64,
        resolvedInstruction: String? = nil,
        instructionLanguage: DeliveryInstructionLanguage? = nil
    ) -> GenerationRequestReceipt {
        resolvedReceipt ?? GenerationRequestReceipt(
            request: request,
            resolvedInstruction: resolvedInstruction,
            instructionLanguage: instructionLanguage,
            modelRuntimeIdentity: observedModelIdentity,
            samplingPolicy: Self.samplingPolicy(samplingConfiguration),
            samplingEOSSuppressionFrames: samplingConfiguration.eosSuppressionFrames,
            generationID: generationID,
            effectiveSeed: samplingConfiguration.effectiveSeed,
            warmState: warmState,
            predecessorIdentityDigest: BenchRunContext.telemetryNotes()["startupPredecessorIdentityDigest"],
            retryAttempt: retryAttempt,
            operationGeneration: operationGeneration
        )
    }

    static func samplingPolicy(
        _ configuration: VocelloQwen3SamplingConfiguration
    ) -> Qwen3SamplingPolicy {
        Qwen3SamplingPolicy(
            algorithmVersion: configuration.algorithmVersion,
            effectiveSeed: configuration.effectiveSeed,
            talker: SamplingStage(
                temperature: Double(configuration.talker.temperature),
                topP: Double(configuration.talker.topP),
                topK: configuration.talker.topK,
                minP: Double(configuration.talker.minP)
            ),
            subtalker: SamplingStage(
                temperature: Double(configuration.subtalker.temperature),
                topP: Double(configuration.subtalker.topP),
                topK: configuration.subtalker.topK,
                minP: Double(configuration.subtalker.minP)
            ),
            repetitionPenalty: Double(configuration.repetitionPenalty),
            maximumCodecTokens: configuration.maxNewTokens
        )
    }
}

struct NativePreparedGeneration: Sendable {
    let generationID: UUID
    let requestID: Int
    let model: UnsafeSpeechGenerationModel
    let actorRequest: VocelloQwen3SynthesisRequest
    let cloneHandle: VocelloQwen3CloneHandle?
    let warmState: EngineWarmState
    let timingOverridesMS: [String: Int]
    let booleanFlags: [String: Bool]
    let stringFlags: [String: String]
    let cloneConditioning: ResolvedCloneConditioning?
    let wasPrimed: Bool
    let loadCapabilityProfile: NativeLoadCapabilityProfile
    let qwen3Capabilities: Qwen3TTSModelCapabilities
    let memoryPolicy: NativeMemoryPolicy
    let mlxMemorySnapshots: [String: NativeMLXMemorySnapshot]
    /// The per-generation telemetry recorder (nil when telemetry is gated off).
    /// Carried to the streaming session so its sampler shares the same start clock
    /// and its stage marks join the model-load/prewarm marks recorded here.
    let telemetryRecorder: NativeTelemetryRecorder?
    /// Prestarted before model load so memory/resource sampling covers cold load,
    /// conditioning, prewarm, synthesis, finalization, and trim on one clock.
    let telemetrySampler: NativeTelemetrySampler?
    let telemetryTerminalPolicy: NativeTelemetryTerminalPolicy
    let requestReceipt: GenerationRequestReceipt
}

/// What the backend can do, what this operation asked it to do, and the
/// deepest stage actually reached. A missing receipt proves neither outcome.
public struct GenerationPreparationReceipt: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case modelLoad = "model_load"
        case dedicatedPrewarm = "dedicated_prewarm"
    }

    public enum Status: String, Sendable {
        case unsupported, disabled, completed, incomplete, inconsistent
    }

    public let supported: Stage
    public let requested: Stage
    public let completed: Stage

    public init(supported: Stage, requested: Stage, completed: Stage) {
        self.supported = supported
        self.requested = requested
        self.completed = completed
    }

    public static func metal4Loaded(requested: Stage) -> Self {
        Self(supported: .modelLoad, requested: requested, completed: .modelLoad)
    }

    public var dedicatedPrewarm: Status {
        if completed == .dedicatedPrewarm {
            return supported == .dedicatedPrewarm && requested == .dedicatedPrewarm ? .completed : .inconsistent
        }
        if supported == .modelLoad { return .unsupported }
        return requested == .modelLoad ? .disabled : .incomplete
    }

    public var confirmsLoadOnly: Bool {
        requested == .modelLoad && completed == .modelLoad
            && (dedicatedPrewarm == .unsupported || dedicatedPrewarm == .disabled)
    }

    var telemetryNotes: [String: String] {
        [
            "preparationSupported": supported.rawValue,
            "preparationRequested": requested.rawValue,
            "preparationCompleted": completed.rawValue,
        ]
    }

    public init?(notes: [String: String]) {
        guard let supported = notes["preparationSupported"].flatMap(Stage.init(rawValue:)),
              let requested = notes["preparationRequested"].flatMap(Stage.init(rawValue:)),
              let completed = notes["preparationCompleted"].flatMap(Stage.init(rawValue:)) else { return nil }
        self.init(supported: supported, requested: requested, completed: completed)
    }
}

public struct InteractivePrefetchDiagnostics: Codable, Equatable, Sendable {
    public let timingsMS: [String: Int]
    public let booleanFlags: [String: Bool]
    public let requestKey: String?
    public let preparation: GenerationPreparationReceipt?

    public init(
        timingsMS: [String: Int],
        booleanFlags: [String: Bool],
        requestKey: String?,
        preparation: GenerationPreparationReceipt? = nil
    ) {
        self.preparation = preparation
        self.timingsMS = timingsMS
        self.booleanFlags = booleanFlags
        self.requestKey = requestKey
    }
}

struct NativeClonePrimeResult: Sendable {
    let uiIdentityKey: String
}

actor NativeEngineRuntime {
    private static let signposter = OSSignposter(
        subsystem: "com.qwenvoice.engine",
        category: "runtime"
    )
    private static let logger = Logger(
        subsystem: "com.qwenvoice.engine",
        category: "runtime"
    )

    private enum DesignConditioningWarmSource: String, Sendable {
        case prefetch
        case generation
    }

    private let loadCoordinator: any MLXModelCoordinating
    private let audioPreparationService: any AudioPreparationService
    private let preparedCloneConditioningCache: NativePreparedCloneConditioningCache
    private let lightweightWarmupText: String
    /// Swapped per generation in `prepareGeneration` so stage marks land on a fresh
    /// recorder whose start clock matches the session's memory sampler.
    private var telemetryRecorder: NativeTelemetryRecorder?
    /// Retained so asynchronous pressure/warning/trim events can force a
    /// same-clock memory boundary sample while a generation is active.
    private var activeTelemetrySampler: NativeTelemetrySampler?
    private let customPrewarmPolicy: NativeCustomPrewarmPolicy
    private let speakerNativeLanguages: [String: String]
    private let diagnosticEventSink: (@Sendable @concurrent (String, [String: String]) async -> Void)?
    private let diagnosticAppSupportBox: DiagnosticAppSupportBox?

    private var normalizedCloneReferenceDirectory: URL?
    private var voicesDirectory: URL?
    private var activeModelID: String?
    private var primedCloneReferenceKeys: Set<GenerationSemantics.CloneReferenceIdentity> = []
    /// The UI identity keys the primes in `primedCloneReferenceKeys` published;
    /// cleared with them.
    private var primedCloneUIIdentityKeys: Set<String> = []
    private var clonePrimeTimingOverridesMS: [GenerationSemantics.CloneReferenceIdentity: [String: Int]] = [:]
    private var activeClonePrimeToken: UUID?
    private var activeDesignConditioningWarmIdentity: GenerationSemantics.DesignConditioningIdentity?
    private var activeDesignConditioningWarmSource: DesignConditioningWarmSource?
    private var activeDesignStreamStepWarmIdentity: GenerationSemantics.DesignConditioningIdentity?
    private var activeDesignStreamStepWarmSource: DesignConditioningWarmSource?
    private var activeCloneConditioningIdentity: GenerationSemantics.CloneReferenceIdentity?
    private var nextRequestID = 1

    /// Monitor-style gate that serializes Voice Design / Custom prewarm
    /// work across actor suspension points. The actor mutex alone
    /// doesn't suffice because the prewarm body does
    /// `try await model.prewarm{Custom,VoiceDesign}(...)`, which
    /// releases exclusive actor access while the upstream MLX call
    /// runs. Without this gate, two callers (e.g.,
    /// `prefetchInteractiveReadinessIfNeeded` from the UI's fire-and-
    /// forget warm-up and `prepareGeneration` from a user submit) can
    /// both reach MLX's KV cache slice updates simultaneously — the
    /// cache isn't thread-safe and trips an MLX assertion. See crash
    /// report `~/Library/Logs/DiagnosticReports/QwenVoiceEngineService-2026-05-15-162429.ips`
    /// for the failing call stacks.
    private let prewarmSlot = PrewarmSlotGate()
    /// MLX allocator side effects of caller trims; `.live` outside lifecycle tests.
    private let allocatorControl: NativeMLXAllocatorControl
    /// Optional factory overriding per-generation `NativeTelemetryRecorder` creation in seam tests.
    private let telemetryRecorderFactory: (@Sendable () -> NativeTelemetryRecorder?)?

    init(
        loadCoordinator: any MLXModelCoordinating,
        audioPreparationService: any AudioPreparationService,
        preparedCloneConditioningCache: NativePreparedCloneConditioningCache? = nil,
        lightweightWarmupText: String,
        telemetryRecorder: NativeTelemetryRecorder? = nil,
        telemetryRecorderFactory: (@Sendable () -> NativeTelemetryRecorder?)? = nil,
        customPrewarmPolicy: NativeCustomPrewarmPolicy = .eager,
        speakerNativeLanguages: [String: String] = [:],
        diagnosticAppSupportBox: DiagnosticAppSupportBox? = nil,
        diagnosticEventSink: (@Sendable @concurrent (String, [String: String]) async -> Void)? = nil,
        allocatorControl: NativeMLXAllocatorControl = .live
    ) {
        self.allocatorControl = allocatorControl
        self.loadCoordinator = loadCoordinator
        self.audioPreparationService = audioPreparationService
        self.preparedCloneConditioningCache = preparedCloneConditioningCache
            ?? NativePreparedCloneConditioningCache(allocatorControl: allocatorControl)
        self.lightweightWarmupText = lightweightWarmupText
        self.telemetryRecorder = telemetryRecorder
        self.telemetryRecorderFactory = telemetryRecorderFactory
        self.customPrewarmPolicy = customPrewarmPolicy
        self.speakerNativeLanguages = speakerNativeLanguages
        self.diagnosticAppSupportBox = diagnosticAppSupportBox
        self.diagnosticEventSink = diagnosticEventSink
    }

    func configure(normalizedCloneReferenceDirectory: URL?, voicesDirectory: URL? = nil) {
        self.normalizedCloneReferenceDirectory = normalizedCloneReferenceDirectory
        self.voicesDirectory = voicesDirectory
    }

    func stop() async {
        activeClonePrimeToken = nil
        await loadCoordinator.unloadModel()
        activeModelID = nil
        await clearCloneState()
        await clearQwen3MemoryCachesIfNeeded()
        await telemetryRecorder?.mark(stage: .unload)
    }

    /// A load outside a take or a prime. The engine passes the profile of the
    /// model's own mode, the one its takes and primes load (U19): a Base model
    /// loaded `.cloneOnly` cannot serve `.fullCapabilities`, so the old default
    /// reloaded identical weights from disk and dropped the primed reference.
    func loadModel(
        id: String,
        capabilityProfile: NativeLoadCapabilityProfile = .fullCapabilities
    ) async throws -> NativeModelLoadResult {
        try await loadModel(
            id: id,
            capabilityProfile: capabilityProfile,
            preserveActiveClonePrimeToken: false
        )
    }

    /// The model this runtime last loaded and has not unloaded since, if any.
    /// A load that ends cancelled (an unload superseded it) leaves `nil`.
    func loadedModelID() -> String? {
        activeModelID
    }

    /// `forMemoryRelief` is true only for the full unload a memory trim asked
    /// for. On a Mac that unload also drops the runtime caches, which an idle
    /// or explicit unload keeps (`clearQwen3MemoryCachesIfNeeded`).
    func unloadModel(forMemoryRelief: Bool = false) async {
        // DW-03: a trace-visible full unload for the requests routed through
        // here (memory relief, idle unload, delete). stop(), a model switch
        // inside a load and a failed load or prewarm release the weights
        // through the coordinator directly and emit no event. Model IDs are
        // catalog identifiers.
        let unloadedModelID = activeModelID ?? "none"
        Self.signposter.emitEvent(
            "Native Model Unload",
            "model=\(unloadedModelID, privacy: .public)"
        )
        await loadCoordinator.unloadModel()
        activeModelID = nil
        await clearCloneState()
        await clearQwen3MemoryCachesIfNeeded(forMemoryRelief: forMemoryRelief)
        await telemetryRecorder?.mark(stage: .unload)
        await activeTelemetrySampler?.captureBoundary("memory_unload")
        await telemetryRecorder?.mark(
            metadata: MemoryUnloadMetadata(reason: "runtime_unload", source: .runtime)
        )
    }

    /// Whether the loaded model observed an MLX failure during a generation,
    /// including one that ended cancelled and therefore surfaced no error.
    func requiresUnloadAfterRuntimeFailure() async -> Bool {
        await loadCoordinator.requiresUnloadAfterRuntimeFailure()
    }

    func replayStartupReliabilityCodecTrace(
        request: GenerationRequest,
        frames: [[Int32]],
        incrementalRanges: [StartupReliabilityCodecFrameRange]
    ) async throws -> StartupReliabilityCodecReplayResult {
        guard TelemetryGate.resolvedEnabled, request.captureCodecTrace == true else {
            throw NativeRuntimeError(
                stage: .requestValidation,
                message: "Codec replay requires the gated startup-reliability trace request."
            )
        }
        // The cold CLI replay does not pass through prepareGeneration. Apply
        // the same host allocator policy before loading, not after the peak.
        let policy = NativeMemoryPolicyResolver.policy(mode: request.mode, isBatch: false)
        allocatorControl.applyPolicy(policy)
        try Task.checkCancellation()
        try recordCodecReplayLoadMemory(stage: "before_load")
        let loadResult = try await loadModel(
            id: request.modelID,
            capabilityProfile: NativeLoadCapabilityProfile(for: request),
            preserveActiveClonePrimeToken: false,
            signpostGenerationID: request.generationID
        )
        try Task.checkCancellation()
        try recordCodecReplayLoadMemory(stage: "after_load")
        return try await loadResult.model.replayCodecTrace(
            frames: frames,
            incrementalRanges: incrementalRanges,
            memory: NativeMemoryPolicyResolver.memoryConfiguration(for: policy)
        )
    }

    /// Diagnostic codec round trip (audio QC population N2) on `modelID`,
    /// loaded with the clone capability profile so a Base model brings its
    /// speech-tokenizer encoder. A loaded model that can serve it is reused.
    func codecRoundTrip(
        modelID: String,
        samples: [Float]
    ) async throws -> DiagnosticCodecRoundTripResult {
        guard RuntimeDebugGate.isEnabled() else {
            throw NativeRuntimeError(
                stage: .requestValidation,
                message: "The codec round trip requires the internal diagnostics gate."
            )
        }
        // Like the cold replay: the host allocator policy applies before loading.
        let policy = NativeMemoryPolicyResolver.policy(mode: .clone, isBatch: false)
        allocatorControl.applyPolicy(policy)
        try Task.checkCancellation()
        let loadResult = try await loadModel(
            id: modelID,
            capabilityProfile: .cloneOnly,
            preserveActiveClonePrimeToken: false
        )
        try Task.checkCancellation()
        return try await loadResult.model.codecRoundTrip(
            samples: samples,
            memory: NativeMemoryPolicyResolver.memoryConfiguration(for: policy),
            didLoadModel: loadResult.didLoad
        )
    }

    private func recordCodecReplayLoadMemory(stage: String) throws {
        let snapshot = NativeMemoryPolicyResolver.rawAllocatorSnapshot()
        let data = try JSONSerialization.data(withJSONObject: [
            "event": "codec_replay_memory", "stage": stage,
            "timestampUnixMS": Int64(Date().timeIntervalSince1970 * 1_000),
            "activeBytes": snapshot.activeBytes, "cacheBytes": snapshot.cacheBytes,
            "peakBytes": snapshot.peakBytes, "cacheLimitBytes": snapshot.cacheLimitBytes
        ], options: [.sortedKeys])
        // Immediate, privacy-safe stderr survives supervisor termination.
        try FileHandle.standardError.write(contentsOf: data + Data([0x0A]))
    }

    /// Stamp the raw kernel memory-pressure signal onto the active generation's
    /// timeline. Distinct from `trimMemory`'s `memory_trim` mark, which records the
    /// trim *action* — and which is skipped when `acquirePrewarmSlot()` throws on a
    /// contended slot. This is a pure stage mark (no slot acquisition, no cache
    /// mutation), so a pressure moment is captured even when the resulting trim
    /// defers. No-op when no per-generation recorder is active.
    func recordMemoryPressureObserved(level: NativeMemoryTrimLevel) async {
        await activeTelemetrySampler?.captureBoundary("memory_pressure_signal")
        await telemetryRecorder?.mark(
            metadata: MemoryPressureMetadata(level: level, source: .kernel)
        )
    }

    func recordApplicationMemoryWarning(reason: String) async {
        await activeTelemetrySampler?.captureBoundary("application_memory_warning")
        await telemetryRecorder?.mark(
            metadata: MemoryWarningMetadata(reason: reason, source: .uiApplication)
        )
    }

    func recordMemoryBudgetTransition(
        from previousBand: IOSMemoryPressureBand,
        to currentBand: IOSMemoryPressureBand,
        reason: String
    ) async {
        guard previousBand != currentBand else { return }
        await activeTelemetrySampler?.captureBoundary("memory_budget_transition")
        await telemetryRecorder?.mark(
            metadata: MemoryBudgetTransitionMetadata(
                previousBand: previousBand,
                currentBand: currentBand,
                reason: reason,
                source: .runtime
            )
        )
    }

    @discardableResult
    func trimMemory(level: NativeMemoryTrimLevel, reason: String) async -> Bool {
        // Serialize trims with in-flight MLX prewarm bodies so a kernel
        // pressure event cannot clear prepared-component caches while a
        // suspended `await model.prewarm*` is still running. Only register
        // the release when the slot was actually acquired: on a throw
        // (cancellation) `acquirePrewarmSlot()` does NOT hold the slot, so an
        // unconditional `defer { releasePrewarmSlot() }` would release a slot
        // owned by another task — freeing the gate or waking a
        // waiter while a real holder is still inside MLX prewarm, which
        // reintroduces the concurrent KV-cache assertion crash this gate
        // exists to prevent.
        do {
            _ = try await acquirePrewarmSlot()
        } catch {
            return false
        }
        defer { releasePrewarmSlot() }

        await activeTelemetrySampler?.captureBoundary("before_memory_trim")
        let eventSource = MemoryTrimMetadata.source(for: reason)
        await telemetryRecorder?.mark(
            metadata: MemoryTrimMetadata(level: level, reason: reason, source: eventSource)
        )
        // DW-03: the trim action on the trace beside its `memory_trim` mark.
        // The level is an enum case and every reason is a code-owned constant.
        Self.signposter.emitEvent(
            "Native Memory Trim",
            "level=\(level.rawValue, privacy: .public) reason=\(reason, privacy: .public)"
        )

        switch level {
        case .softTrim:
            await preparedCloneConditioningCache.softTrim(retainingMostRecent: 1)
            allocatorControl.clearCache()
        case .hardTrim:
            await preparedCloneConditioningCache.clear()
            await loadCoordinator.clearPrewarmState()
            activeDesignConditioningWarmIdentity = nil
            activeDesignConditioningWarmSource = nil
            activeDesignStreamStepWarmIdentity = nil
            activeDesignStreamStepWarmSource = nil
            activeCloneConditioningIdentity = nil
            primedCloneReferenceKeys.removeAll()
            primedCloneUIIdentityKeys.removeAll()
            clonePrimeTimingOverridesMS.removeAll()
            allocatorControl.clearCache()
            await clearQwen3MemoryCachesIfNeeded(forMemoryRelief: true)
        case .fullUnload:
            await unloadModel(forMemoryRelief: true)
        }
        await activeTelemetrySampler?.captureBoundary("after_memory_trim")
        return true
    }

    func prepareInteractiveReadiness(
        for request: GenerationRequest,
        customPrewarmDepth: String? = nil
    ) async throws -> InteractivePrefetchDiagnostics {
        try GenerationSemantics.validateDeliveryInstructionIdentity(for: request)
        try GenerationSemantics.validateQwenPromptContract(for: request)
        let descriptorCapabilities = try await loadCoordinator.qwen3Capabilities(for: request.modelID)
        try Self.validateCloneConditioningCapability(
            for: request,
            capabilities: descriptorCapabilities
        )
        let memoryPolicy = NativeMemoryPolicyResolver.policy(
            mode: request.mode,
            isBatch: false
        )
        allocatorControl.applyPolicy(memoryPolicy)
        let requestMemory = NativeMemoryPolicyResolver.memoryConfiguration(for: memoryPolicy)
        let prefetchStartedAt = ContinuousClock.now
        let identity = runtimePrewarmIdentity(for: request)
        let loadResult = try await loadModel(
            id: request.modelID,
            capabilityProfile: NativeLoadCapabilityProfile(for: request),
            preserveActiveClonePrimeToken: false
        )
        let model = loadResult.model.bound(
            to: Qwen3TalkerSamplingOverride.samplingConfiguration(for: request),
            memory: requestMemory
        )
        await model.resetPreparationDiagnostics()
        var booleanFlags = loadResult.booleanFlags
        var timingsMS: [String: Int] = [
            "interactive_prefetch_load_model_ms": loadResult.didLoad ? prefetchStartedAt.elapsedMilliseconds : 0
        ]
        var conditioningPrepareMS = 0
        var requestKey: String?
        var requested: GenerationPreparationReceipt.Stage = .dedicatedPrewarm
        var completed: GenerationPreparationReceipt.Stage = .modelLoad

        switch request.payload {
        case .custom:
            if shouldSkipDedicatedCustomPrewarm(for: request, model: model) {
                booleanFlags["custom_dedicated_prewarm_skipped"] = true
                requested = .modelLoad
            } else {
                let genericWarmReady: Bool
                if let identity, activeModelID == request.modelID {
                    genericWarmReady = await loadCoordinator.isPrewarmed(identityKey: identity.cacheKey)
                } else {
                    genericWarmReady = false
                }
                if genericWarmReady {
                    completed = .dedicatedPrewarm
                } else {
                    let warm = try await ensureWarmStateIfNeeded(
                        for: request,
                        model: model,
                        customPrewarmDepth: customPrewarmDepth
                    )
                    // Only the completed model operation supplies this timer.
                    // A skipped or unidentifiable request has no such proof.
                    if warm["prewarm_model"] != nil { completed = .dedicatedPrewarm }
                    booleanFlags.merge(await model.latestPreparationBooleanFlags()) { _, rhs in rhs }
                }
                requestKey = identity?.cacheKey
                timingsMS.merge(await model.latestPreparationTimingsMS()) { _, rhs in rhs }
            }
        case .design:
            let conditioningStartedAt = ContinuousClock.now
            let warmState = try await ensureDesignConditioningWarmStateIfNeeded(
                for: request,
                model: model,
                source: .prefetch
            )
            if warmState.prewarmed || warmState.reused { completed = .dedicatedPrewarm }
            conditioningPrepareMS = warmState.prewarmed ? conditioningStartedAt.elapsedMilliseconds : 0
            requestKey = warmState.requestKey.isEmpty ? nil : warmState.requestKey
            booleanFlags.merge(await model.latestPreparationBooleanFlags()) { _, rhs in rhs }
            booleanFlags["design_conditioning_reused"] = warmState.reused
            booleanFlags["design_conditioning_prefetch_hit"] = warmState.prefetchHit
            booleanFlags["interactive_design_prefetch_hit"] = warmState.prefetchHit
            booleanFlags["design_conditioning_prewarmed"] = warmState.prewarmed
            booleanFlags["design_stream_step_prewarmed"] = warmState.streamStepPrewarmed
            booleanFlags["design_stream_step_prefetch_hit"] = warmState.streamStepPrefetchHit
            timingsMS["prewarm_slot_wait_ms"] = warmState.prewarmSlotWaitMS
            if let streamStepWarmMS = await model.latestPreparationTimingsMS()["design_stream_step_warm_ms"] {
                timingsMS["design_stream_step_warm_ms"] = streamStepWarmMS
            }
        case .clone:
            requested = .modelLoad
        }

        timingsMS["interactive_prefetch_conditioning_prepare_ms"] = conditioningPrepareMS
        timingsMS["interactive_prefetch_total_ms"] = prefetchStartedAt.elapsedMilliseconds
        return InteractivePrefetchDiagnostics(
            timingsMS: timingsMS,
            booleanFlags: booleanFlags,
            requestKey: requestKey,
            preparation: .init(supported: .dedicatedPrewarm, requested: requested, completed: completed)
        )
    }

    func prepareGeneration(
        for request: GenerationRequest,
        telemetryTerminalPolicy: NativeTelemetryTerminalPolicy = .publish,
        retryAttempt: Int = 0,
        operationGeneration: UInt64 = 0,
        fixedSamplingConfiguration: VocelloQwen3SamplingConfiguration? = nil,
        evidence: inout GenerationAttemptEvidence
    ) async throws -> NativePreparedGeneration {
        try GenerationSemantics.validateQwenPromptContract(for: request)
        let generationID = request.generationID ?? UUID()
        // Resolve a complete immutable policy once at the host boundary. The
        // effective seed is always present and the package owns a fresh MLX
        // random state for the request; no process-global RNG or sampling
        // override is mutated here.
        let samplingConfiguration = fixedSamplingConfiguration
            ?? Qwen3TalkerSamplingOverride.samplingConfiguration(for: request)
        // CORE-19: refuse a take that cannot finish before loading or spending
        // its whole token budget on it.
        if SingleTakeCodecBudget.certainlyExceeds(
            text: request.text,
            maximumCodecTokens: samplingConfiguration.maxNewTokens
        ) {
            throw NativeRuntimeError.scriptTooLongForTake()
        }
        evidence.warmState = activeModelID == request.modelID ? .warm : .cold
        // Fresh per-generation stage recorder, started at prepare entry (before model
        // load / prewarm) so the full backend timeline is measured from one origin.
        // Propagate to the load coordinator so its cache/tokenizer/model-load marks
        // share this recorder, and carry it to the session (same start clock as its
        // memory sampler). Nil — and therefore zero overhead — when telemetry is off;
        // the work plan's `writesSink` needs this recorder, so no engine row follows.
        let telemetryRecorder: NativeTelemetryRecorder? = if let telemetryRecorderFactory {
            telemetryRecorderFactory()
        } else if NativeTelemetryWorkPlan.buildsRecorder(
            telemetryEnabled: TelemetryGate.resolvedEnabled,
            mode: NativeTelemetryMode.current()
        ) {
            NativeTelemetryRecorder(clock: NativeTelemetryClock())
        } else {
            nil
        }
        self.telemetryRecorder = telemetryRecorder
        await loadCoordinator.setTelemetryRecorder(telemetryRecorder)
        await telemetryRecorder?.mark(stage: GenerationStartupBoundary.requestValidated.telemetryStage)
        let memoryPolicy = NativeMemoryPolicyResolver.policy(
            mode: request.mode,
            isBatch: request.batchTotal != nil
        )
        allocatorControl.applyPolicy(memoryPolicy)
        await telemetryRecorder?.mark(stage: GenerationStartupBoundary.memoryAdmitted.telemetryStage)
        let requestMemory = NativeMemoryPolicyResolver.memoryConfiguration(for: memoryPolicy)
        NativeMemoryPolicyResolver.resetPeakMemory()
        let telemetrySampler: NativeTelemetrySampler? = {
            guard let telemetryRecorder,
                  let sampleIntervalMS = NativeTelemetryMode.current().sampleIntervalMS(
                      for: memoryPolicy.deviceClass
                  ) else { return nil }
            return NativeTelemetrySampler(
                clock: telemetryRecorder.clock,
                sampleIntervalMS: sampleIntervalMS,
                processRole: .engine,
                boundaryRequirements: TelemetryBoundaryRequirement.engineGeneration
            )
        }()
        activeTelemetrySampler = telemetrySampler
        await telemetrySampler?.start()
        await telemetrySampler?.captureBoundary("before_preparation")
        var receiptCapabilities: Qwen3TTSModelCapabilities?
        do {
        let benchNotes = BenchRunContext.telemetryNotes()
        let benchRunID = benchNotes["benchRunID"] ?? "not-bench"
        let benchTakeIndex = benchNotes["benchTakeIndex"] ?? "not-bench"
        let benchCell = benchNotes["benchCell"] ?? "not-bench"
        let prepareSignpostID = Self.signposter.makeSignpostID()
        let prepareSignpost = Self.signposter.beginInterval(
            "Native Prepare Generation",
            id: prepareSignpostID,
            "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
        )
        let prepareStartedAt = ContinuousClock.now
        // The interval closes where `native_prepare_generation_ms` is read, so
        // Instruments and the JSONL row time the same span (audit #48); the
        // defer only closes it on a throwing path.
        var prepareIntervalClosed = false
        func closePrepareInterval() {
            guard !prepareIntervalClosed else { return }
            prepareIntervalClosed = true
            Self.signposter.endInterval(
                "Native Prepare Generation",
                prepareSignpost,
                "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
            )
        }
        defer { closePrepareInterval() }
        let descriptorCapabilities = try await loadCoordinator.qwen3Capabilities(for: request.modelID)
        receiptCapabilities = descriptorCapabilities
        try Self.validateCloneConditioningCapability(
            for: request,
            capabilities: descriptorCapabilities
        )
        if case .clone(let reference) = request.payload {
            do {
                try await preparedCloneConditioningCache.requireUsableOneOffReferenceBeforeLoad(reference)
            } catch {
                // Named at the stage it belongs to, as the same refusal is
                // when it comes from conditioning after the load.
                throw NativeRuntimeError.wrapping(
                    error,
                    stage: .clonePreparation,
                    message: "The native runtime could not prepare the clone reference"
                )
            }
        }
        await recordDiagnosticEvent(
            "runtime-prepare-before-load-model",
            request: request,
            capabilities: descriptorCapabilities
        )
        let loadStartedAt = ContinuousClock.now
        let loadCapabilityProfile = NativeLoadCapabilityProfile(for: request)
        await telemetryRecorder?.mark(stage: GenerationStartupBoundary.modelLoadStarted.telemetryStage)
        await telemetrySampler?.captureBoundary("before_model_load")

        var mlxMemorySnapshots: [String: NativeMLXMemorySnapshot] = [
            "before_load": NativeMemoryPolicyResolver.stageSnapshot()
        ]
        let loadResult = try await loadModel(
            id: request.modelID,
            capabilityProfile: loadCapabilityProfile,
            preserveActiveClonePrimeToken: false,
            signpostGenerationID: generationID
        )
        evidence.warmState = loadResult.didLoad ? .cold : .warm
        evidence.observedModelIdentity = loadResult.modelRuntimeIdentity
        await telemetryRecorder?.mark(stage: GenerationStartupBoundary.modelLoaded.telemetryStage)
        await telemetrySampler?.captureBoundary("after_model_load")
        mlxMemorySnapshots["after_load"] = NativeMemoryPolicyResolver.stageSnapshot()
        await recordDiagnosticEvent(
            "runtime-prepare-after-load-model",
            request: request,
            capabilities: loadResult.qwen3Capabilities,
            extra: [
                "didLoad": loadResult.didLoad ? "true" : "false",
                "nativeLoadCapabilityProfile": loadCapabilityProfile.rawValue,
                "memoryPolicy": memoryPolicy.name,
            ]
        )
        let model = loadResult.model.bound(
            to: samplingConfiguration,
            memory: requestMemory
        )
        await model.resetPreparationDiagnostics()
        await recordDiagnosticEvent(
            "runtime-prepare-after-reset-preparation-diagnostics",
            request: request,
            capabilities: loadResult.qwen3Capabilities
        )
        var timingOverridesMS = loadResult.timingsMS
        var booleanFlags = loadResult.booleanFlags
        var stringFlags = loadResult.stringFlags
        stringFlags["sampling_algorithm_version"] = String(samplingConfiguration.algorithmVersion)
        stringFlags["sampling_effective_seed"] = String(samplingConfiguration.effectiveSeed)
        stringFlags["sampling_talker_top_k"] = String(samplingConfiguration.talker.topK)
        stringFlags["sampling_subtalker_top_k"] = String(samplingConfiguration.subtalker.topK)

        if loadResult.didLoad {
            timingOverridesMS["load_model"] = loadStartedAt.elapsedMilliseconds
        }
        // The request-resolved prompt digest the iPhone diagnostics sentinel also
        // stamps, for Custom and Design: an Auto language take draws its own seed
        // (seed identity v2), so matching its pinned twin's prompt digest is what
        // proves Auto resolved to the pinned language on the Mac, where no
        // sentinel exists. Request-level by definition, like the sentinel's: no
        // spoken-text normalization and no speaker-native delivery variant.
        // Clone prompts depend on a resolved transcript and stay out. Only an
        // engine row reads it, and a row needs the telemetry recorder; computed
        // after the load timing so it never counts as model load.
        if telemetryRecorder != nil {
            switch request.payload {
            case .custom, .design:
                if let promptDigest = GenerationSemantics.promptAssemblyDigest(
                    GenerationSemantics.qwen3PromptAssembly(
                        for: request,
                        capabilities: descriptorCapabilities
                    )
                ) {
                    stringFlags["resolved_prompt_assembly_digest"] = promptDigest
                }
            case .clone:
                break
            }
        }

        let cloneConditioning: ResolvedCloneConditioning?
        let wasPrimed: Bool
        await telemetryRecorder?.mark(stage: GenerationStartupBoundary.prewarmStarted.telemetryStage)
        await telemetrySampler?.captureBoundary("before_mode_preparation")
        switch request.payload {
        case .clone(let reference):
            var conditioning = try await resolveCloneConditioning(
                modelID: request.modelID,
                reference: reference,
                sampleRate: model.sampleRate,
                signpostGenerationID: generationID
            )
            // The prompt carries no target language (U17), so the one a prime
            // or the saved-voice prebuild built serves this take.
            conditioning = try await preparedCloneConditioningCache.resolveVoiceClonePrompt(
                for: conditioning,
                modelID: request.modelID,
                model: model,
                voicesDirectory: voicesDirectory,
                modelRuntimeIdentity: loadResult.modelRuntimeIdentity
            )
            cloneConditioning = conditioning
            mlxMemorySnapshots["after_clone_conditioning"] = NativeMemoryPolicyResolver.stageSnapshot()
            wasPrimed = primedCloneReferenceKeys.contains(conditioning.internalIdentity)
            timingOverridesMS.merge(conditioning.timingsMS) { current, _ in current }
            booleanFlags["clone_prompt_artifact_hit"] = conditioning.timingsMS["clone_prompt_artifact_load"] != nil
            booleanFlags["clone_prompt_memory_hit"] = conditioning.clonePromptCacheHit == true
                && conditioning.timingsMS["clone_prompt_artifact_load"] == nil
            booleanFlags["clone_prompt_built"] = conditioning.timingsMS["clone_prompt_build"] != nil
            booleanFlags["clone_transcript_backed"] = conditioning.conditioningMode.usesTranscript
            booleanFlags["clone_x_vector_only"] = conditioning.conditioningMode.isXVectorOnly
            booleanFlags["clone_reference_was_primed"] = wasPrimed
            stringFlags["clone_transcript_mode"] = conditioning.transcriptMode.rawValue
            stringFlags["clone_conditioning_mode"] = conditioning.conditioningMode.identifier
            stringFlags["qwen3_supports_x_vector_only_clone"] = loadResult.qwen3Capabilities
                .supportsXVectorOnlyClone ? "true" : "false"
            stringFlags["clone_prompt_artifact_scope"] = conditioning.preparedVoiceID == nil
                ? "transient_reference"
                : "saved_voice"
            let cloneConditioningReused = conditioning.cloneConditioningReused
                || activeCloneConditioningIdentity == conditioning.internalIdentity
            booleanFlags["clone_conditioning_reused"] = cloneConditioningReused
            activeCloneConditioningIdentity = conditioning.internalIdentity
            if wasPrimed,
               let primeTimings = clonePrimeTimingOverridesMS[conditioning.internalIdentity] {
                await telemetrySampler?.captureBoundary("prewarm_skipped")
                timingOverridesMS.merge(primeTimings) { current, _ in current }
            } else {
                await telemetrySampler?.captureBoundary("before_prewarm")
                let prewarmTimings = try await ensureWarmStateIfNeeded(
                    for: request,
                    model: model,
                    cloneConditioning: conditioning
                )
                await telemetrySampler?.captureBoundary("after_prewarm")
                timingOverridesMS.merge(prewarmTimings) { _, rhs in rhs }
                booleanFlags.merge(await model.latestPreparationBooleanFlags()) { _, rhs in rhs }
            }
            mlxMemorySnapshots["after_prewarm"] = NativeMemoryPolicyResolver.stageSnapshot()
            booleanFlags["clone_optimized_handler_used"] = model.supportsOptimizedVoiceClone
        case .custom:
            await recordDiagnosticEvent(
                "runtime-prepare-custom-entered",
                request: request,
                capabilities: loadResult.qwen3Capabilities,
                extra: [
                    "supportsDedicatedCustomVoice": model.supportsDedicatedCustomVoice ? "true" : "false",
                    "customPrewarmPolicy": customPrewarmPolicyLabel,
                ]
            )
            cloneConditioning = nil
            wasPrimed = false
            if shouldSkipDedicatedCustomPrewarm(for: request, model: model) {
                booleanFlags["custom_dedicated_prewarm_skipped"] = true
                await telemetrySampler?.captureBoundary("prewarm_skipped")
                await recordDiagnosticEvent(
                    "runtime-prepare-custom-skip-dedicated-prewarm",
                    request: request,
                    capabilities: loadResult.qwen3Capabilities
                )
            } else {
                // For short Built-in Voice prompts (~one sentence or less),
                // skip the decoder-bucket precompile inside prewarm. The
                // vendor exposes three depths — `.full`,
                // `.skipDecoderBucket`, `.skipStreamStep` — and the
                // bucket precompile is the largest cost in the prewarm
                // pass. For long prompts it's worth doing up front (we
                // amortize it across many tokens); for short prompts the
                // decoder compiles on first decode without measurable
                // user-visible delay. Same audio output either way —
                // only WHERE the compile cost lands changes. Threshold
                // is the warm-short bucket cutoff (~30 chars) so it
                // matches the bench harness's warm-short cell.
                let customPrewarmDepth = Self.customPrewarmDepth(for: request)
                await telemetrySampler?.captureBoundary("before_prewarm")
                let prewarmTimings = try await ensureWarmStateIfNeeded(
                    for: request,
                    model: model,
                    customPrewarmDepth: customPrewarmDepth
                )
                await telemetrySampler?.captureBoundary("after_prewarm")
                timingOverridesMS.merge(prewarmTimings) { _, rhs in rhs }
                booleanFlags.merge(await model.latestPreparationBooleanFlags()) { _, rhs in rhs }
            }
            mlxMemorySnapshots["after_prewarm"] = NativeMemoryPolicyResolver.stageSnapshot()
            booleanFlags["custom_dedicated_handler_used"] = model.supportsDedicatedCustomVoice
        case .design:
            cloneConditioning = nil
            wasPrimed = false
            await telemetrySampler?.captureBoundary("before_prewarm")
            let warmState = try await ensureDesignConditioningWarmStateIfNeeded(
                for: request,
                model: model,
                source: .generation
            )
            await telemetrySampler?.captureBoundary("after_prewarm")
            timingOverridesMS.merge(await model.latestPreparationTimingsMS()) { _, rhs in rhs }
            timingOverridesMS["prewarm_slot_wait_ms"] = warmState.prewarmSlotWaitMS
            booleanFlags.merge(await model.latestPreparationBooleanFlags()) { _, rhs in rhs }
            let warmBucket = warmState.bucket
            booleanFlags["design_conditioning_reused"] = warmState.reused
            booleanFlags["design_conditioning_prefetch_hit"] = warmState.prefetchHit
            booleanFlags["interactive_design_prefetch_hit"] = warmState.prefetchHit
            booleanFlags["design_conditioning_prewarmed"] = warmState.prewarmed
            booleanFlags["design_stream_step_prewarmed"] = warmState.streamStepPrewarmed
            booleanFlags["design_stream_step_prefetch_hit"] = warmState.streamStepPrefetchHit
            booleanFlags["design_warm_bucket_short"] = warmBucket == .short
            booleanFlags["design_warm_bucket_long"] = warmBucket == .long
            booleanFlags["design_optimized_handler_used"] = model.supportsOptimizedVoiceDesign
            stringFlags["design_conditioning_request_key"] = warmState.requestKey
            mlxMemorySnapshots["after_prewarm"] = NativeMemoryPolicyResolver.stageSnapshot()
        }
        await telemetrySampler?.captureBoundary("after_mode_preparation")
        await telemetryRecorder?.mark(stage: GenerationStartupBoundary.prewarmCompleted.telemetryStage)

        if cloneConditioning?.cloneCacheHit != nil {
            booleanFlags["prepared_clone_cache_hit"] = cloneConditioning?.cloneCacheHit ?? false
        }
        if let referenceWarnings = cloneConditioning?.referenceQualityWarnings,
           !referenceWarnings.isEmpty {
            stringFlags["clone_reference_warnings"] = referenceWarnings.joined(separator: ",")
        }

        await recordDiagnosticEvent(
            "runtime-prepare-before-return",
            request: request,
            capabilities: loadResult.qwen3Capabilities,
            extra: [
                "customDedicatedHandlerUsed": booleanFlags["custom_dedicated_handler_used"] == true ? "true" : "false",
                "customDedicatedPrewarmSkipped": booleanFlags["custom_dedicated_prewarm_skipped"] == true ? "true" : "false",
                "designOptimizedHandlerUsed": booleanFlags["design_optimized_handler_used"] == true ? "true" : "false",
                "cloneOptimizedHandlerUsed": booleanFlags["clone_optimized_handler_used"] == true ? "true" : "false",
            ]
        )

        timingOverridesMS["native_prepare_generation_ms"] = prepareStartedAt.elapsedMilliseconds
        closePrepareInterval()
        Self.recordGenerationPlanShadow(
            request: request,
            generationID: generationID,
            modelRuntimeIdentity: loadResult.modelRuntimeIdentity,
            qwen3Capabilities: loadResult.qwen3Capabilities,
            memoryPolicy: memoryPolicy,
            samplingConfiguration: samplingConfiguration,
            cloneConditioning: cloneConditioning,
            speakerNativeLanguage: speakerNativeLanguage(for: request),
            booleanFlags: &booleanFlags,
            stringFlags: &stringFlags
        )
        let actorRequest = try Self.makeActorRequest(
            request: request,
            generationID: generationID,
            capabilities: loadResult.qwen3Capabilities,
            memoryPolicy: memoryPolicy,
            samplingConfiguration: samplingConfiguration,
            requestMemory: requestMemory,
            cloneConditioning: cloneConditioning,
            speakerNativeLanguage: speakerNativeLanguage(for: request),
            captureIntrospection: telemetryRecorder != nil
        )
        let cloneHandle: VocelloQwen3CloneHandle?
        if case .voiceClone = actorRequest.input {
            guard let cloneConditioning,
                  let resolvedHandle = cloneConditioning.cloneHandle else {
                throw MLXTTSEngineError.unsupportedRequest(
                    "Voice Cloning requires validated schema-3 conditioning before generation."
                )
            }
            cloneHandle = resolvedHandle
        } else {
            cloneHandle = nil
        }
        await telemetrySampler?.captureBoundary("after_preparation")
        let predecessorDigest = BenchRunContext.telemetryNotes()["startupPredecessorIdentityDigest"]
        let referenceAudioDigest: String?
        let normalizedReferenceAudioDigest: String?
        if let reference = cloneConditioning?.normalizedReference {
            referenceAudioDigest = try? SamplingTakeEvidence.sha256FileDigest(at: reference.sourceURL)
            normalizedReferenceAudioDigest = try? SamplingTakeEvidence.sha256FileDigest(at: reference.normalizedURL)
        } else {
            referenceAudioDigest = nil
            normalizedReferenceAudioDigest = nil
        }
        let requestReceipt = GenerationRequestReceipt(
            request: request,
            resolvedInstruction: resolvedInstruction(from: actorRequest),
            instructionLanguage: resolvedInstructionLanguage(
                for: request,
                capabilities: loadResult.qwen3Capabilities
            ),
            modelFacingText: actorRequest.text,
            modelFacingLanguage: actorRequest.language,
            conditioningMode: receiptConditioningMode(
                actorRequest: actorRequest,
                cloneConditioning: cloneConditioning
            ),
            referenceTranscript: cloneConditioning?.resolvedTranscript,
            referenceAudioDigest: referenceAudioDigest,
            normalizedReferenceAudioDigest: normalizedReferenceAudioDigest,
            referenceTranscriptSource: cloneConditioning?.transcriptMode.rawValue,
            modelRuntimeIdentity: loadResult.modelRuntimeIdentity,
            samplingPolicy: GenerationAttemptEvidence.samplingPolicy(samplingConfiguration),
            samplingEOSSuppressionFrames: samplingConfiguration.eosSuppressionFrames,
            generationID: generationID,
            effectiveSeed: samplingConfiguration.effectiveSeed,
            warmState: loadResult.didLoad ? .cold : .warm,
            predecessorIdentityDigest: predecessorDigest,
            retryAttempt: retryAttempt,
            operationGeneration: operationGeneration
        )
        if let language = requestReceipt.instructionLanguage {
            stringFlags["delivery_instruction_language"] = language
        }
        if let language = requestReceipt.modelFacingInstructionLanguage {
            stringFlags["request_receipt_model_facing_instruction_language"] = language
        }
        if let digest = requestReceipt.instructionDigest {
            stringFlags["delivery_instruction_digest"] = digest
        }
        if let deliveryID = requestReceipt.deliveryID {
            stringFlags["delivery_instruction_cell_id"] = deliveryID
        }
        stringFlags["request_receipt_schema_version"] = String(requestReceipt.schemaVersion)
        if let value = requestReceipt.storedLanguageSelection {
            stringFlags["request_receipt_stored_language_selection"] = value
        }
        if let value = requestReceipt.detectedTargetLanguage {
            stringFlags["request_receipt_detected_target_language"] = value
        }
        if let value = requestReceipt.finalModelLanguage {
            stringFlags["request_receipt_final_model_language"] = value
        }
        if let value = requestReceipt.languageTokenMode {
            stringFlags["request_receipt_language_token_mode"] = value
        }
        if let value = requestReceipt.conditioningMode {
            stringFlags["request_receipt_conditioning_mode"] = value
        }
        if let value = requestReceipt.normalizedTargetTextDigest {
            stringFlags["request_receipt_target_text_digest"] = value
        }
        if let value = requestReceipt.normalizedTargetTextCharacters {
            stringFlags["request_receipt_target_text_characters"] = String(value)
        }
        if let value = requestReceipt.modelArtifactVersion {
            stringFlags["request_receipt_model_artifact_version"] = value
        }
        if let value = requestReceipt.modelIntegrityManifestDigest {
            stringFlags["request_receipt_model_integrity_manifest_digest"] = value
        }
        if let value = requestReceipt.speechTokenizerDigest {
            stringFlags["request_receipt_speech_tokenizer_digest"] = value
        }
        if let referenceTranscriptLanguage = requestReceipt.referenceTranscriptLanguage {
            stringFlags["request_receipt_reference_transcript_language"] = referenceTranscriptLanguage
        }
        if let referenceTranscriptDigest = requestReceipt.referenceTranscriptDigest {
            stringFlags["request_receipt_reference_transcript_digest"] = referenceTranscriptDigest
        }
        if let referenceTranscriptCharacters = requestReceipt.referenceTranscriptCharacters {
            stringFlags["request_receipt_reference_transcript_characters"] = String(
                referenceTranscriptCharacters
            )
        }
        if let referenceAudioDigest = requestReceipt.referenceAudioDigest {
            stringFlags["request_receipt_reference_audio_digest"] = referenceAudioDigest
        }
        return NativePreparedGeneration(
            // Reuse the app-minted ID so app/middle/engine telemetry rows correlate;
            // fall back to a fresh UUID for callers (e.g. internal batch) passing nil.
            generationID: generationID,
            requestID: takeNextRequestID(),
            model: model,
            actorRequest: actorRequest,
            cloneHandle: cloneHandle,
            warmState: loadResult.didLoad ? .cold : .warm,
            timingOverridesMS: timingOverridesMS,
            booleanFlags: booleanFlags,
            stringFlags: stringFlags,
            cloneConditioning: cloneConditioning,
            wasPrimed: wasPrimed,
            loadCapabilityProfile: loadResult.capabilityProfile,
            qwen3Capabilities: loadResult.qwen3Capabilities,
            memoryPolicy: memoryPolicy,
            mlxMemorySnapshots: mlxMemorySnapshots,
            telemetryRecorder: telemetryRecorder,
            telemetrySampler: telemetrySampler,
            telemetryTerminalPolicy: telemetryTerminalPolicy,
            requestReceipt: requestReceipt
        )
        } catch {
            // The failure journal also covers attempts with deferred or absent
            // telemetry. Keep the resolved instruction even on those paths.
            evidence.resolvedReceipt = evidence.failureReceipt(
                request: request,
                generationID: generationID,
                samplingConfiguration: samplingConfiguration,
                retryAttempt: retryAttempt,
                operationGeneration: operationGeneration,
                resolvedInstruction: receiptCapabilities.flatMap {
                    resolvedInstruction(for: request, capabilities: $0)
                },
                instructionLanguage: receiptCapabilities.flatMap {
                    resolvedInstructionLanguage(for: request, capabilities: $0)
                }
            )
            await telemetrySampler?.captureBoundary("preparation_failed")
            await telemetryRecorder?.mark(
                metadata: StreamFailureMessageMetadata(message: error.localizedDescription)
            )
            let stageMarks = await telemetryRecorder?.snapshot() ?? []
            let stopped = await telemetrySampler?.stop(stageMarks: stageMarks)
            let summary = stopped?.summary ?? TelemetrySummary.empty(stageMarks: stageMarks)
            if NativeGenerationTerminalClassifier.shouldPublish(
                error: error,
                policy: telemetryTerminalPolicy
            ), NativeTelemetryWorkPlan(
                mode: NativeTelemetryMode.current(),
                recorderPresent: telemetryRecorder != nil,
                sampleIntervalAvailable: telemetrySampler != nil
            ).writesSink,
               let appSupportDirectory = diagnosticAppSupportBox?.url {
                var failureNotes = GenerationTelemetryPrivacy.failureNotes(
                    message: error.localizedDescription
                ).merging(BenchRunContext.telemetryNotes()) { current, _ in current }
                // Every take samples as Expressive (RF-58); the note stays for older readers.
                failureNotes["samplingVariation"] = Qwen3SamplingVariation.expressive.rawValue
                failureNotes["samplingAlgorithmVersion"] = String(
                    samplingConfiguration.algorithmVersion
                )
                failureNotes["samplingSeed"] = String(samplingConfiguration.effectiveSeed)
                failureNotes["samplingSeedSource"] = request.seed == nil ? "generated" : "requested"
                let record = GenerationTelemetryRecord(
                    generationID: generationID.uuidString,
                    layer: .engine,
                    recordedAt: ISO8601DateFormatter().string(from: Date()),
                    mode: request.modeIdentifier,
                    modelID: request.modelID,
                    warmState: evidence.warmState,
                    finishReason: NativeGenerationTerminalClassifier.reason(for: error).rawValue,
                    stageMarks: stageMarks,
                    summary: summary,
                    thermalState: summary.thermalState,
                    notes: failureNotes,
                    requestReceipt: evidence.resolvedReceipt
                )
                await GenerationTelemetryJSONLSink.shared.write(
                    record: record,
                    appSupportDirectory: appSupportDirectory,
                    subdirectory: "engine"
                )
                if NativeTelemetryMode.current().persistsRawSamples,
                   let samples = stopped?.samples,
                   !samples.isEmpty {
                    await GenerationTelemetryJSONLSink.shared.writeRawSamples(
                        samples,
                        generationID: generationID.uuidString,
                        appSupportDirectory: appSupportDirectory,
                        subdirectory: "engine"
                    )
                }
            }
            throw error
        }
    }

    static func makeActorRequest(
        request: GenerationRequest,
        generationID: UUID,
        capabilities: Qwen3TTSModelCapabilities,
        memoryPolicy: NativeMemoryPolicy,
        samplingConfiguration: VocelloQwen3SamplingConfiguration,
        requestMemory: VocelloQwen3MemoryConfiguration,
        cloneConditioning: ResolvedCloneConditioning?,
        speakerNativeLanguage: String?,
        captureIntrospection: Bool = NativeTelemetryWorkPlan.buildsRecorder(
            telemetryEnabled: TelemetryGate.resolvedEnabled,
            mode: NativeTelemetryMode.current()
        )
    ) throws -> VocelloQwen3SynthesisRequest {
        let effectiveInterval = NativeMemoryPolicyResolver.effectiveStreamingInterval(
            requested: request.streamingInterval,
            request: request,
            policy: memoryPolicy
        )
        let chunkPolicy = StreamChunkPolicy.currentShippingDefault(
            for: request.mode,
            effectiveStreamingInterval: effectiveInterval
        )
        // Phase 10 close-out: every take speaks the same conservatively
        // normalized text long-form segments already receive. The planner is
        // deterministic and idempotent, so text normalized upstream (long-form
        // segments, batch lines) passes through unchanged, and the fixed bench
        // corpus is normalization-invariant by contract (core-tested).
        let spokenText: String
        do {
            spokenText = try SpokenTextPlanner.plan(originalText: request.text).spokenText
        } catch {
            throw MLXTTSEngineError.unsupportedRequest(
                "Spoken-text planning rejected the script: \(error)"
            )
        }
        let prompt = GenerationSemantics.qwen3PromptAssembly(
            for: request,
            capabilities: capabilities,
            resolvedCloneTranscript: cloneConditioning?.resolvedTranscript,
            spokenText: spokenText,
            speakerNativeLanguage: speakerNativeLanguage
        )
        let input: VocelloQwen3SynthesisInput
        switch request.payload {
        case .custom:
            input = .customVoice(
                speakerID: prompt.speakerID ?? GenerationSemantics.canonicalCustomWarmSpeaker,
                deliveryInstruction: prompt.instruct
            )
        case .design:
            input = .voiceDesign(description: prompt.instruct ?? "")
        case .clone:
            guard let conditioningDigest = cloneConditioning?.internalIdentity.digest else {
                throw MLXTTSEngineError.unsupportedRequest(
                    "Voice Cloning needs a validated conditioning identity."
                )
            }
            input = .voiceClone(referenceID: conditioningDigest)
        }
        return VocelloQwen3SynthesisRequest(
            generationID: generationID,
            text: spokenText,
            language: prompt.language,
            input: input,
            sampling: samplingConfiguration,
            memory: requestMemory,
            chunking: VocelloQwen3StreamChunkConfiguration(
                firstCodecFrames: chunkPolicy.firstCodecFrames,
                laterCodecFrames: chunkPolicy.laterCodecFrames,
                pendingFrameLimit: chunkPolicy.pendingFrameLimit,
                materializationLeadSteps: chunkPolicy.materializationLeadSteps
            ),
            executionStyle: request.shouldStream ? .streaming : .qualityFirst,
            captureCodecTrace: request.captureCodecTrace == true,
            captureIntrospection: captureIntrospection
        )
    }

    func primeCloneReference(
        modelID: String,
        reference: CloneReference
    ) async throws -> NativeClonePrimeResult {
        let capabilities = try await loadCoordinator.qwen3Capabilities(for: modelID)
        try Self.validateCloneConditioningCapability(
            reference: reference,
            capabilities: capabilities
        )
        // Before the load and before the allocator policy: a refused clip
        // costs neither (a proactive prime follows every draft edit).
        try await preparedCloneConditioningCache.requireUsableOneOffReferenceBeforeLoad(reference)
        let memoryPolicy = NativeMemoryPolicyResolver.policy(
            mode: .clone,
            isBatch: false
        )
        allocatorControl.applyPolicy(memoryPolicy)
        let token = UUID()
        activeClonePrimeToken = token
        defer {
            if activeClonePrimeToken == token {
                activeClonePrimeToken = nil
            }
        }

        let loadStartedAt = ContinuousClock.now
        let loadResult = try await loadModel(
            id: modelID,
            capabilityProfile: .cloneOnly,
            preserveActiveClonePrimeToken: true
        )
        // Priming must run under the same request-scoped memory configuration
        // as a real generation. The unbound wrapper falls back to
        // `.compatibilityDefault`, whose unbounded token-loop accumulation
        // spiked an iPhone prime from ~2.0 GB to ~5.1 GB resident and tripped
        // the memory-warning full unload of the just-loaded model.
        let model = loadResult.model.bound(
            to: loadResult.model.samplingConfiguration,
            memory: NativeMemoryPolicyResolver.memoryConfiguration(for: memoryPolicy)
        )
        try ensureActiveClonePrimeToken(token)

        let conditioning = try await resolveCloneConditioning(
            modelID: modelID,
            reference: reference,
            sampleRate: model.sampleRate
        )
        // Already primed: the prompt and the prewarm it needs are in place, so
        // the prompt is not adopted from disk again (P05-04).
        if primedCloneReferenceKeys.contains(conditioning.internalIdentity) {
            try ensureActiveClonePrimeToken(token)
            primedCloneUIIdentityKeys.insert(conditioning.uiIdentityKey)
            return NativeClonePrimeResult(uiIdentityKey: conditioning.uiIdentityKey)
        }
        // Only the prewarm below takes a language; it warms the kernels the
        // take runs, and the prompt itself is language-independent (U17).
        let cloneLanguage = GenerationSemantics.qwenLanguageHint(
            for: GenerationRequest(
                mode: .clone,
                modelID: modelID,
                text: lightweightWarmupText,
                outputPath: "",
                shouldStream: false,
                payload: .clone(reference: reference)
            ),
            resolvedCloneTranscript: conditioning.resolvedTranscript
        )
        let resolvedConditioning = try await preparedCloneConditioningCache.resolveVoiceClonePrompt(
            for: conditioning,
            modelID: modelID,
            model: model,
            voicesDirectory: voicesDirectory,
            modelRuntimeIdentity: loadResult.modelRuntimeIdentity
        )
        try ensureActiveClonePrimeToken(token)

        if primedCloneReferenceKeys.contains(resolvedConditioning.internalIdentity) {
            primedCloneUIIdentityKeys.insert(resolvedConditioning.uiIdentityKey)
            return NativeClonePrimeResult(uiIdentityKey: resolvedConditioning.uiIdentityKey)
        }

        activeCloneConditioningIdentity = resolvedConditioning.internalIdentity

        var timingOverrides = loadResult.timingsMS
        timingOverrides.merge(resolvedConditioning.timingsMS) { _, rhs in rhs }
        if loadResult.didLoad {
            timingOverrides["load_model"] = loadStartedAt.elapsedMilliseconds
        }

        let primeTimings = try await primeCloneConditioning(
            model: model,
            conditioning: resolvedConditioning,
            language: cloneLanguage,
            token: token
        )
        timingOverrides.merge(primeTimings) { _, rhs in rhs }
        clonePrimeTimingOverridesMS[resolvedConditioning.internalIdentity] = timingOverrides
        primedCloneReferenceKeys.insert(resolvedConditioning.internalIdentity)
        primedCloneUIIdentityKeys.insert(resolvedConditioning.uiIdentityKey)
        return NativeClonePrimeResult(uiIdentityKey: resolvedConditioning.uiIdentityKey)
    }

    func cancelClonePreparation() {
        activeClonePrimeToken = nil
    }

    /// Whether the reference a prime published under `uiIdentityKey` is still
    /// primed here. A model load, an unload, a hard trim or a saved-voice
    /// invalidation drops every primed reference, so the engine re-derives
    /// its published `.primed` state from this (U18).
    func isClonePrimed(uiIdentityKey: String) -> Bool {
        primedCloneUIIdentityKeys.contains(uiIdentityKey)
    }

    /// A saved reference is about to disappear or be replaced. Clear every
    /// clone-derived in-memory identity before the filesystem mutation so no
    /// later request can reuse conditioning or a clone handle backed by stale
    /// bytes. The cache is intentionally cleared as one isolation-domain
    /// operation; its small bounded capacity makes this safer than attempting
    /// partial identity reconstruction from a user-facing voice ID.
    func invalidatePreparedVoiceCaches() async {
        await clearCloneState()
    }

    func prebuildSavedVoiceClonePrompt(
        modelID: String,
        reference: CloneReference
    ) async {
        guard reference.preparedVoiceID != nil else { return }
        if let activeModelID, activeModelID != modelID {
            return
        }

        do {
            // BG-01: the prebuild's Task is cancelled when the app stops being
            // active; each step below is GPU work iOS would refuse.
            try Task.checkCancellation()
            let capabilities = try await loadCoordinator.qwen3Capabilities(for: modelID)
            try Self.validateCloneConditioningCapability(
                reference: reference,
                capabilities: capabilities
            )
            try Task.checkCancellation()
            let loadResult = try await loadModel(
                id: modelID,
                capabilityProfile: .cloneOnly,
                preserveActiveClonePrimeToken: true
            )
            try Task.checkCancellation()
            let conditioning = try await resolveCloneConditioning(
                modelID: modelID,
                reference: reference,
                sampleRate: loadResult.model.sampleRate
            )
            try Task.checkCancellation()
            // Keyed without a language, like every prompt, so the first take of
            // the new voice in any language adopts it (U17).
            _ = try await preparedCloneConditioningCache.resolveVoiceClonePrompt(
                for: conditioning,
                modelID: modelID,
                model: loadResult.model,
                voicesDirectory: voicesDirectory,
                modelRuntimeIdentity: loadResult.modelRuntimeIdentity
            )
        } catch {
            return
        }
    }

    private func loadModel(
        id: String,
        capabilityProfile: NativeLoadCapabilityProfile = .fullCapabilities,
        preserveActiveClonePrimeToken: Bool,
        signpostGenerationID: UUID? = nil
    ) async throws -> NativeModelLoadResult {
        let benchNotes = BenchRunContext.telemetryNotes()
        let runID = benchNotes["benchRunID"] ?? "not-bench"
        let takeIndex = benchNotes["benchTakeIndex"] ?? "not-bench"
        let cell = benchNotes["benchCell"] ?? "not-bench"
        let generationID = signpostGenerationID?.uuidString ?? "not-generation"
        let loadSignpost = Self.signposter.beginInterval(
            "Native Model Load",
            "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
        )
        let loadStartedAt = ContinuousClock.now
        defer {
            Self.signposter.endInterval(
                "Native Model Load",
                loadSignpost,
                "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
            )
        }
        do {
#if os(iOS)
            if let previousModelID = activeModelID, previousModelID != id {
                Self.logger.notice(
                    "Clearing iOS model-switch caches before load; from=\(previousModelID, privacy: .public), to=\(id, privacy: .public), profile=\(capabilityProfile.rawValue, privacy: .public)"
                )
                await telemetryRecorder?.mark(
                    metadata: ModelSwitchCacheClearMetadata(
                        fromModelID: previousModelID,
                        toModelID: id,
                        capabilityProfile: capabilityProfile
                    )
                )
                await loadCoordinator.unloadModel()
                activeModelID = nil
                await clearCloneState(preserveActiveClonePrimeToken: preserveActiveClonePrimeToken)
                await clearQwen3MemoryCachesIfNeeded()
                allocatorControl.clearCache()
                await recordDiagnosticEvent(
                    "runtime-load-model-preswitch-cache-clear",
                    extra: [
                        "fromModelID": previousModelID,
                        "toModelID": id,
                        "nativeLoadCapabilityProfile": capabilityProfile.rawValue,
                    ]
                )
            }
#endif
            let loadResult = try await loadCoordinator.loadModel(
                id: id,
                capabilityProfile: capabilityProfile
            )
            if loadResult.didLoad {
                activeModelID = id
                await clearCloneState(preserveActiveClonePrimeToken: preserveActiveClonePrimeToken)
            }
            var mutableLoadResult = loadResult
            mutableLoadResult.timingsMS["native_model_load_ms"] = loadStartedAt.elapsedMilliseconds
            return mutableLoadResult
        } catch {
            await loadCoordinator.unloadModel()
            activeModelID = nil
            await clearCloneState(preserveActiveClonePrimeToken: preserveActiveClonePrimeToken)
            await clearQwen3MemoryCachesIfNeeded(
                forMemoryRelief: NativeGenerationTerminalClassifier.isRetryableAllocationFailure(error)
            )
            throw NativeRuntimeError.wrapping(
                error,
                stage: .upstreamModelLoad,
                message: "The native runtime could not load model '\(id)'"
            )
        }
    }

    private func resolveCloneConditioning(
        modelID: String,
        reference: CloneReference,
        sampleRate: Int,
        signpostGenerationID: UUID? = nil
    ) async throws -> ResolvedCloneConditioning {
        let benchNotes = BenchRunContext.telemetryNotes()
        let runID = benchNotes["benchRunID"] ?? "not-bench"
        let takeIndex = benchNotes["benchTakeIndex"] ?? "not-bench"
        let cell = benchNotes["benchCell"] ?? "not-bench"
        let generationID = signpostGenerationID?.uuidString ?? "not-generation"
        let conditioningSignpost = Self.signposter.beginInterval(
            "Native Clone Conditioning",
            "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
        )
        let conditioningStartedAt = ContinuousClock.now
        defer {
            Self.signposter.endInterval(
                "Native Clone Conditioning",
                conditioningSignpost,
                "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
            )
        }
        do {
            await telemetryRecorder?.mark(stage: .clonePreparation)
            var conditioning = try await preparedCloneConditioningCache.resolve(
                modelID: modelID,
                reference: reference,
                sampleRate: sampleRate,
                audioPreparationService: audioPreparationService,
                normalizedCloneReferenceDirectory: try requireNormalizedCloneReferenceDirectory()
            )
            conditioning.timingsMS["native_clone_conditioning_ms"] = conditioningStartedAt.elapsedMilliseconds
            return conditioning
        } catch {
            throw NativeRuntimeError.wrapping(
                error,
                stage: .clonePreparation,
                message: "The native runtime could not prepare the clone reference"
            )
        }
    }

    /// Whether a prewarm that ended in `error` gives up the model it warmed.
    /// A cancelled warm (a superseded or abandoned one) leaves the weights, the
    /// clone state and the runtime caches as they were, so the next take does
    /// not pay a full reload for a warm nobody waits on; nothing it would have
    /// marked is marked, so the next request warms again (BKL-73). Every other
    /// failure releases the model, as before.
    static func prewarmFailureReleasesModel(_ error: any Error) -> Bool {
        NativeGenerationTerminalClassifier.disposition(of: error) != .cancellation
    }

    /// The question both warm catches ask: a cancelled warm still gives up its
    /// model when MLX recorded a runtime failure while the warm unwound, so no
    /// later take runs on a half-evaluated model (the package contract the
    /// generation path keeps through `unloadAfterCapturedRuntimeFailureIfNeeded`).
    private func warmFailureReleasesModel(_ error: any Error) async -> Bool {
        if Self.prewarmFailureReleasesModel(error) {
            return true
        }
        return await loadCoordinator.requiresUnloadAfterRuntimeFailure()
    }

    private func ensureWarmStateIfNeeded(
        for request: GenerationRequest,
        model: UnsafeSpeechGenerationModel,
        cloneConditioning: ResolvedCloneConditioning? = nil,
        customPrewarmDepth: String? = nil
    ) async throws -> [String: Int] {
        if shouldSkipDedicatedCustomPrewarm(for: request, model: model) {
            return [:]
        }
        // Serialize with any concurrent prewarm in flight. See
        // `acquirePrewarmSlot` for the rationale. The slot covers the
        // entire body including the `try await model.prewarm*(...)`
        // suspension — that's what makes it safe against actor
        // reentrancy.
        let prewarmSlotWaitMS = try await acquirePrewarmSlot()
        defer { releasePrewarmSlot() }
        try Task.checkCancellation()

        let benchNotes = BenchRunContext.telemetryNotes()
        let runID = benchNotes["benchRunID"] ?? "not-bench"
        let takeIndex = benchNotes["benchTakeIndex"] ?? "not-bench"
        let cell = benchNotes["benchCell"] ?? "not-bench"
        let generationID = request.generationID?.uuidString ?? "not-generation"
        let prewarmSignpost = Self.signposter.beginInterval(
            "Native Explicit Prewarm",
            "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
        )
        let explicitPrewarmStartedAt = ContinuousClock.now
        defer {
            Self.signposter.endInterval(
                "Native Explicit Prewarm",
                prewarmSignpost,
                "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
            )
        }

        let identity: GenerationSemantics.PrewarmIdentity
        switch request.payload {
        case .custom, .design:
            guard let requestIdentity = runtimePrewarmIdentity(for: request) else {
                return [
                    "prewarm_slot_wait_ms": prewarmSlotWaitMS,
                    "native_explicit_prewarm_ms": explicitPrewarmStartedAt.elapsedMilliseconds,
                ]
            }
            identity = requestIdentity
        case .clone:
            guard let cloneConditioning else {
                throw NativeRuntimeError(
                    stage: .clonePreparation,
                    message: "Clone generation needs resolved native clone conditioning."
                )
            }
            identity = .clone(cloneConditioning.internalIdentity)
        }
        let identityKey = identity.cacheKey

        guard !(await loadCoordinator.isPrewarmed(identityKey: identityKey)) else {
            // Already prewarmed — record the hit so bench traces can
            // distinguish "warm cell really skipped prewarm" from "warm
            // cell paid a fast prewarm." Pairs with the analogous event
            // in `ensureDesignConditioningWarmStateIfNeeded`.
            Self.signposter.emitEvent(
                "Native Prewarm Cache Hit",
                "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
            )
            return [
                "prewarm_slot_wait_ms": prewarmSlotWaitMS,
                "native_explicit_prewarm_ms": explicitPrewarmStartedAt.elapsedMilliseconds,
            ]
        }

        let prewarmStartedAt = ContinuousClock.now
        do {
            await telemetryRecorder?.mark(stage: .prewarm)
            switch request.payload {
            case .custom:
                let capabilities = try await loadCoordinator.qwen3Capabilities(for: request.modelID)
                let prompt = GenerationSemantics.qwen3PromptAssembly(
                    for: request,
                    capabilities: capabilities,
                    speakerNativeLanguage: speakerNativeLanguage(for: request)
                )
                try await model.prewarmCustomVoice(
                    text: lightweightWarmupText,
                    language: prompt.language,
                    speaker: prompt.speakerID ?? GenerationSemantics.canonicalCustomWarmSpeaker,
                    instruct: prompt.instruct,
                    customPrewarmDepth: customPrewarmDepth
                )
            case .design:
                let language = GenerationSemantics.qwenLanguageHint(for: request)
                try await model.prewarmVoiceDesign(
                    text: lightweightWarmupText,
                    language: language,
                    voiceDescription: GenerationSemantics.canonicalDesignWarmInstruction()
                )
            case .clone:
                guard let cloneConditioning else {
                    throw NativeRuntimeError(
                        stage: .clonePreparation,
                        message: "Clone generation needs resolved native clone conditioning."
                    )
                }
                guard let cloneHandle = cloneConditioning.cloneHandle else {
                    throw NativeRuntimeError(
                        stage: .clonePreparation,
                        message: "Clone generation needs optimized Qwen3 clone conditioning."
                    )
                }
                let language = GenerationSemantics.qwenLanguageHint(
                    for: request,
                    resolvedCloneTranscript: cloneConditioning.resolvedTranscript
                )
                try await model.prewarmVoiceClone(
                    text: lightweightWarmupText,
                    language: language,
                    cloneHandle: cloneHandle
                )
            }
            await loadCoordinator.markPrewarmed(identityKey: identityKey)
            var timings = await model.latestPreparationTimingsMS()
            timings["prewarm_model"] = prewarmStartedAt.elapsedMilliseconds
            timings["prewarm_slot_wait_ms"] = prewarmSlotWaitMS
            timings["native_explicit_prewarm_ms"] = explicitPrewarmStartedAt.elapsedMilliseconds
            return timings
        } catch {
            await releaseModelAfterWarmFailure(error)
            throw NativeRuntimeError.wrapping(
                error,
                stage: .prewarm,
                message: "The native runtime could not warm model '\(request.modelID)'"
            )
        }
    }

    private func releaseModelAfterWarmFailure(_ error: any Error) async {
        guard await warmFailureReleasesModel(error) else { return }
        await loadCoordinator.unloadModel()
        activeModelID = nil
        await clearCloneState()
        let forMemoryRelief = NativeGenerationTerminalClassifier.capturedRuntimeFailure(in: error) == .allocation
            || NativeGenerationTerminalClassifier.isRetryableAllocationFailure(error)
        await clearQwen3MemoryCachesIfNeeded(forMemoryRelief: forMemoryRelief)
    }

    /// Wait until no other prewarm body is running, then take the slot.
    /// Returns the time (ms) spent queued behind an in-flight prewarm, or `0`
    /// when the slot was free. Pair with `releasePrewarmSlot()` via `defer`
    /// registered after this returns; when it throws, the caller does not
    /// hold the slot (see `PrewarmSlotGate`).
    ///
    /// The actor mutex by itself isn't enough: prewarm bodies suspend
    /// while waiting on `model.prewarm*(...)` (which calls into MLX
    /// on a cooperative executor) and the actor is free to dispatch
    /// another message during that window. Without this gate, two
    /// callers can both end up inside MLX's KV cache slice updates and
    /// trip the C++-side assertion that crashed the bench cycle at
    /// sample #38 (Voice Design / Quality cold 3).
    private func acquirePrewarmSlot() async throws -> Int {
        try await prewarmSlot.acquire()
    }

    /// Release the prewarm slot, handing it to the oldest queued waiter.
    private func releasePrewarmSlot() {
        prewarmSlot.release()
    }

    private func shouldSkipDedicatedCustomPrewarm(
        for request: GenerationRequest,
        model: UnsafeSpeechGenerationModel
    ) -> Bool {
        guard case .custom = request.payload else {
            return false
        }
        guard model.supportsDedicatedCustomVoice else {
            return false
        }
        return customPrewarmPolicy == .skipDedicatedCustomPrewarm
    }

    /// Picks a prewarm depth based on prompt length. The vendor's
    /// `Qwen3CustomVoicePrewarmDepth` enum has three options
    /// (`.full`, `.skipDecoderBucket`, `.skipStreamStep`) and accepts
    /// the raw string. `nil` resolves to `.full` (the default — used
    /// for medium / long prompts that benefit from the decoder bucket
    /// precompile being done up front).
    ///
    /// For short prompts (≤ shortPromptCharacterThreshold), return
    /// `"skip-decoder-bucket"` — the decoder will compile on first
    /// decode instead. Output is identical; only the latency
    /// distribution changes. Worth doing for short prompts because
    /// the prewarm cost matters more relative to the total generation
    /// time at that scale (warm-short bench cell has ~0.9 s of
    /// fixed overhead per the May 2026 baseline).
    ///
    /// Only Built-in Voice today; Voice Design and Voice Cloning use a
    /// different prewarm entry point that doesn't surface this depth
    /// parameter to the public API.
    private static func customPrewarmDepth(for request: GenerationRequest) -> String? {
        guard case .custom = request.payload else { return nil }
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= shortPromptCharacterThreshold {
            return "skip-decoder-bucket"
        }
        return nil
    }

    /// Roughly the warm-short bucket cutoff used in the bench
    /// runbooks. Prompts at or below this length are eligible for
    /// the lighter prewarm depth.
    private static let shortPromptCharacterThreshold = 30

    private var customPrewarmPolicyLabel: String {
        switch customPrewarmPolicy {
        case .eager:
            return "eager"
        case .skipDedicatedCustomPrewarm:
            return "skipDedicatedCustomPrewarm"
        }
    }

    private static func validateCloneConditioningCapability(
        for request: GenerationRequest,
        capabilities: Qwen3TTSModelCapabilities
    ) throws {
        guard case .clone(let reference) = request.payload else { return }
        try validateCloneConditioningCapability(
            reference: reference,
            capabilities: capabilities
        )
    }

    private static func validateCloneConditioningCapability(
        reference: CloneReference,
        capabilities: Qwen3TTSModelCapabilities
    ) throws {
        guard capabilities.supportsVoiceClone else {
            throw Qwen3TTSRuntimeProfileError.unsupportedCapability(
                "The selected model does not declare Voice Cloning support."
            )
        }
        let conditioningMode = NativePreparedCloneConditioningCache
            .anticipatedConditioningMode(for: reference)
        if conditioningMode.isXVectorOnly,
           !capabilities.supportsXVectorOnlyClone {
            throw Qwen3TTSRuntimeProfileError.unsupportedCapability(
                "The selected model does not declare audio-only x-vector clone conditioning support."
            )
        }
    }

    private func recordDiagnosticEvent(
        _ action: String,
        extra: [String: String]
    ) async {
        guard let diagnosticEventSink else {
            return
        }
        await diagnosticEventSink(action, extra)
    }

    private func recordDiagnosticEvent(
        _ action: String,
        request: GenerationRequest,
        capabilities: Qwen3TTSModelCapabilities,
        extra: [String: String] = [:]
    ) async {
        guard let diagnosticEventSink else {
            return
        }

        var details: [String: String] = [
            "mode": request.mode.rawValue,
            "modelID": request.modelID,
            "textLength": String(request.text.count),
        ]
        let prompt = GenerationSemantics.qwen3PromptAssembly(
            for: request,
            capabilities: capabilities,
            speakerNativeLanguage: speakerNativeLanguage(for: request)
        )
        details["qwen3_prompt_mode"] = prompt.mode.rawValue
        details["qwen3_prompt_language"] = prompt.language
        details["qwen3_uses_instruction_control"] = prompt.usesInstructionControl ? "true" : "false"
        details["qwen3_clone_uses_transcript"] = prompt.cloneUsesTranscript ? "true" : "false"

        switch request.payload {
        case .custom(let speakerID, let deliveryStyle):
            details["speaker"] = speakerID
            if let deliveryStyle {
                details.merge(Self.privateTextMetadata(deliveryStyle, prefix: "deliveryStyle")) { _, rhs in rhs }
            }
        case .design(let voiceDescription, let deliveryStyle):
            details["voiceDescriptionLength"] = String(voiceDescription.count)
            if let deliveryStyle {
                details.merge(Self.privateTextMetadata(deliveryStyle, prefix: "deliveryStyle")) { _, rhs in rhs }
            }
        case .clone:
            break
        }

        details.merge(extra) { _, rhs in rhs }
        await diagnosticEventSink(action, details)
    }

    private static func privateTextMetadata(
        _ value: String,
        prefix: String
    ) -> [String: String] {
        let digest = SHA256.hash(data: Data(value.utf8))
            .map { unsafe String(format: "%02x", $0) }
            .joined()
        return [
            "\(prefix)Length": String(value.count),
            "\(prefix)Digest": digest,
        ]
    }

    private func primeCloneConditioning(
        model: UnsafeSpeechGenerationModel,
        conditioning: ResolvedCloneConditioning,
        language: String,
        token: UUID
    ) async throws -> [String: Int] {
        let startedAt = ContinuousClock.now
        guard let cloneHandle = conditioning.cloneHandle else {
            throw NativeRuntimeError(
                stage: .clonePreparation,
                message: "Clone priming needs optimized Qwen3 clone conditioning."
            )
        }
        // Priming warms the clone path with the exact same actor prewarm the
        // in-take warm path uses (`ensureWarmStateIfNeeded` → `prewarmVoiceClone`).
        // Phase 14a's bounded completion generation (`primeVoiceClone`) was
        // measured on iPhone spiking resident memory from ~2.0 GB to ~5.1 GB
        // during the warmup — enough to trip the memory-warning full unload of
        // the model it had just loaded — while the prewarm route stays within
        // the ordinary generation envelope (~300 ms, no spike).
        let warmupText = lightweightWarmupText
        return try await primeCloneConditioningUnderPrewarmSlot(
            identity: conditioning.internalIdentity,
            token: token,
            startedAt: startedAt,
            prewarm: { @concurrent () async throws in
                try await model.prewarmVoiceClone(
                    text: warmupText,
                    language: language,
                    cloneHandle: cloneHandle
                )
            },
            timings: { @concurrent () async -> [String: Int] in
                await model.latestPreparationTimingsMS()
            }
        )
    }

    /// Number of callers currently queued behind the active `prewarmSlot`
    /// holder; exposed internally for deterministic seam tests.
    var prewarmSlotWaiterCount: Int {
        prewarmSlot.waiterCount
    }

    /// Serializes clone priming against memory trims (`trimMemory`) and in-take
    /// prewarms via `prewarmSlot` (RB-02), matching `ensureWarmStateIfNeeded`
    /// and `ensureDesignConditioningWarmStateIfNeeded`. Registers `defer` only
    /// after `acquirePrewarmSlot()` succeeds so a cancelled waiter never
    /// releases another holder's slot.
    func primeCloneConditioningUnderPrewarmSlot(
        identity: GenerationSemantics.CloneReferenceIdentity,
        token: UUID? = nil,
        startedAt: ContinuousClock.Instant = .now,
        prewarm: @Sendable @concurrent () async throws -> Void,
        timings: @Sendable @concurrent () async -> [String: Int] = { @concurrent () async -> [String: Int] in [:] }
    ) async throws -> [String: Int] {
        if let token {
            try ensureActiveClonePrimeToken(token)
        }
        let prewarmSlotWaitMS = try await acquirePrewarmSlot()
        defer { releasePrewarmSlot() }
        if let token {
            try ensureActiveClonePrimeToken(token)
        }
        try await prewarm()
        if let token {
            try ensureActiveClonePrimeToken(token)
        }
        await loadCoordinator.markPrewarmed(
            identityKey: GenerationSemantics.PrewarmIdentity.clone(identity).cacheKey
        )

        var collectedTimings = await timings()
        collectedTimings["prime_clone_reference"] = startedAt.elapsedMilliseconds
        if prewarmSlotWaitMS > 0 {
            collectedTimings["prewarm_slot_wait_ms"] = prewarmSlotWaitMS
        }
        return collectedTimings
    }

    private struct DesignConditioningWarmState: Sendable {
        let bucket: GenerationSemantics.DesignWarmBucket
        let requestKey: String
        let reused: Bool
        let prefetchHit: Bool
        let prewarmed: Bool
        let streamStepPrewarmed: Bool
        let streamStepPrefetchHit: Bool
        /// Time (ms) spent waiting for the serialized prewarm slot before
        /// any design-conditioning work ran. Captured here because this path
        /// is contended between prefetch and generation.
        let prewarmSlotWaitMS: Int
    }

    private func ensureDesignConditioningWarmStateIfNeeded(
        for request: GenerationRequest,
        model: UnsafeSpeechGenerationModel,
        source: DesignConditioningWarmSource
    ) async throws -> DesignConditioningWarmState {
        // Acquire the prewarm slot before any model state inspection.
        // Two paths reach this method concurrently
        // (`prefetchInteractiveReadinessIfNeeded` and
        // `prepareGeneration`) and without the slot they race on
        // MLX's KV cache during `model.prewarmVoiceDesign(...)`. After
        // we release, the second caller acquires and re-inspects
        // `activeDesignConditioningWarmIdentity` — which we'll have set
        // if we did real prewarm work — so the second caller takes
        // the cache-hit `reused` path instead of re-running prewarm.
        let prewarmSlotWaitMS = try await acquirePrewarmSlot()
        defer { releasePrewarmSlot() }
        try Task.checkCancellation()

        guard case .design(let voiceDescription, let deliveryStyle) = request.payload else {
            return DesignConditioningWarmState(
                bucket: .short,
                requestKey: "",
                reused: false,
                prefetchHit: false,
                prewarmed: false,
                streamStepPrewarmed: false,
                streamStepPrefetchHit: false,
                prewarmSlotWaitMS: prewarmSlotWaitMS
            )
        }

        let trimmedVoiceDescription = voiceDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let warmBucket = GenerationSemantics.designWarmBucket(for: request.text)
        guard !trimmedVoiceDescription.isEmpty else {
            return DesignConditioningWarmState(
                bucket: warmBucket,
                requestKey: "",
                reused: false,
                prefetchHit: false,
                prewarmed: false,
                streamStepPrewarmed: false,
                streamStepPrefetchHit: false,
                prewarmSlotWaitMS: prewarmSlotWaitMS
            )
        }

        let capabilities = try await loadCoordinator.qwen3Capabilities(for: request.modelID)
        let prompt = GenerationSemantics.qwen3PromptAssembly(
            for: request,
            capabilities: capabilities,
            speakerNativeLanguage: speakerNativeLanguage(for: request)
        )
        let language = prompt.language
        guard let conditioningWarmIdentity = GenerationSemantics.designConditioningIdentity(for: request) else {
            return DesignConditioningWarmState(
                bucket: warmBucket,
                requestKey: "",
                reused: false,
                prefetchHit: false,
                prewarmed: false,
                streamStepPrewarmed: false,
                streamStepPrefetchHit: false,
                prewarmSlotWaitMS: prewarmSlotWaitMS
            )
        }
        let reused = activeDesignConditioningWarmIdentity == conditioningWarmIdentity
        if reused {
            // Cache hit — the active design conditioning matches what
            // this request needs. Emit a signpost so bench traces can
            // count hits vs misses, and skip the prewarm work below.
            let notes = BenchRunContext.telemetryNotes()
            let runID = notes["benchRunID"] ?? "not-bench"
            let takeIndex = notes["benchTakeIndex"] ?? "not-bench"
            let cell = notes["benchCell"] ?? "not-bench"
            let generationID = request.generationID?.uuidString ?? "not-generation"
            Self.signposter.emitEvent(
                "Native Design Conditioning Reuse",
                "runID=\(runID, privacy: .public) generationID=\(generationID, privacy: .public) takeIndex=\(takeIndex, privacy: .public) cell=\(cell, privacy: .public)"
            )
            await markDesignWarmSatisfied(
                for: request,
                conditioningWarmIdentity: conditioningWarmIdentity
            )
            return DesignConditioningWarmState(
                bucket: warmBucket,
                requestKey: conditioningWarmIdentity.cacheKey,
                reused: true,
                prefetchHit: activeDesignConditioningWarmSource == .prefetch,
                prewarmed: false,
                streamStepPrewarmed: false,
                streamStepPrefetchHit: activeDesignStreamStepWarmIdentity == conditioningWarmIdentity
                    && activeDesignStreamStepWarmSource == .prefetch,
                prewarmSlotWaitMS: prewarmSlotWaitMS
            )
        }

        // The incoming voice description doesn't match the active warm
        // key. Before re-prewarming for the new key, release the old
        // conditioning state explicitly so MLX can free its tensors.
        // Without this clear, the old design tensors stay resident
        // alongside the new ones during the prewarm window — peak RSS
        // briefly holds both. On `floor8GBMac` that overhead can push
        // the runtime into pressure. The actual MLX free still happens
        // when `clearCacheAfterGeneration` fires post-generation, but
        // *also* doing it here narrows the high-water window.
        if activeDesignConditioningWarmIdentity != nil {
            activeDesignConditioningWarmIdentity = nil
            activeDesignConditioningWarmSource = nil
            activeDesignStreamStepWarmIdentity = nil
            activeDesignStreamStepWarmSource = nil
            allocatorControl.clearCache()
        }

        let warmText = GenerationSemantics.canonicalDesignWarmText(for: warmBucket)
        let warmInstruction = prompt.instruct
            ?? GenerationSemantics.designInstruction(
                voiceDescription: voiceDescription,
                emotion: deliveryStyle ?? ""
            )
        do {
            try await model.prewarmVoiceDesign(
                text: warmText,
                language: language,
                voiceDescription: warmInstruction
            )
            activeDesignConditioningWarmIdentity = conditioningWarmIdentity
            activeDesignConditioningWarmSource = source
            let streamStepPrewarmed = await model.latestPreparationBooleanFlags()["design_stream_step_prewarmed"] == true
            if streamStepPrewarmed {
                activeDesignStreamStepWarmIdentity = conditioningWarmIdentity
                activeDesignStreamStepWarmSource = source
            } else {
                activeDesignStreamStepWarmIdentity = nil
                activeDesignStreamStepWarmSource = nil
            }
            await markDesignWarmSatisfied(
                for: request,
                conditioningWarmIdentity: conditioningWarmIdentity
            )
            return DesignConditioningWarmState(
                bucket: warmBucket,
                requestKey: conditioningWarmIdentity.cacheKey,
                reused: false,
                prefetchHit: false,
                prewarmed: true,
                streamStepPrewarmed: streamStepPrewarmed,
                streamStepPrefetchHit: false,
                prewarmSlotWaitMS: prewarmSlotWaitMS
            )
        } catch {
            await releaseModelAfterWarmFailure(error)
            throw NativeRuntimeError.wrapping(
                error,
                stage: .prewarm,
                message: "The native runtime could not warm the design conditioning for '\(request.modelID)'"
            )
        }
    }

    private func markDesignWarmSatisfied(
        for request: GenerationRequest,
        conditioningWarmIdentity: GenerationSemantics.DesignConditioningIdentity
    ) async {
        await loadCoordinator.markPrewarmed(identityKey: conditioningWarmIdentity.cacheKey)
        if let identity = runtimePrewarmIdentity(for: request) {
            await loadCoordinator.markPrewarmed(identityKey: identity.cacheKey)
        }
    }

    private func runtimePrewarmIdentity(
        for request: GenerationRequest
    ) -> GenerationSemantics.PrewarmIdentity? {
        switch request.payload {
        case .custom:
            let delivery = GenerationSemantics.resolvedDeliveryInstruction(
                for: request,
                speakerNativeLanguage: speakerNativeLanguage(for: request)
            )
            let finalInstruction = GenerationSemantics.englishDictionReinforcedInstruction(
                baseInstruction: delivery.instruction,
                language: GenerationSemantics.qwenLanguageHint(for: request)
            )
            return GenerationSemantics.prewarmIdentity(
                for: request,
                resolvedCustomInstruction: finalInstruction
            )
        case .design:
            return GenerationSemantics.prewarmIdentity(
                modelID: request.modelID,
                mode: request.mode
            )
        case .clone:
            return nil
        }
    }

    private func speakerNativeLanguage(for request: GenerationRequest) -> String? {
        guard case .custom(let speakerID, _) = request.payload else { return nil }
        return speakerNativeLanguages[
            speakerID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        ]
    }

    private func resolvedInstruction(
        for request: GenerationRequest,
        capabilities: Qwen3TTSModelCapabilities
    ) -> String? {
        GenerationSemantics.qwen3PromptAssembly(
            for: request,
            capabilities: capabilities,
            speakerNativeLanguage: speakerNativeLanguage(for: request)
        ).instruct
    }

    private func resolvedInstructionLanguage(
        for request: GenerationRequest,
        capabilities: Qwen3TTSModelCapabilities
    ) -> DeliveryInstructionLanguage? {
        GenerationSemantics.qwen3PromptAssembly(
            for: request,
            capabilities: capabilities,
            speakerNativeLanguage: speakerNativeLanguage(for: request)
        ).instructionLanguage
    }

    private func resolvedInstruction(
        from actorRequest: VocelloQwen3SynthesisRequest
    ) -> String? {
        switch actorRequest.input {
        case .customVoice(_, let instruction):
            return instruction
        case .voiceDesign(let description):
            return description
        case .voiceClone:
            return nil
        }
    }

    private func receiptConditioningMode(
        actorRequest: VocelloQwen3SynthesisRequest,
        cloneConditioning: ResolvedCloneConditioning?
    ) -> String {
        switch actorRequest.input {
        case .customVoice:
            return "custom_voice"
        case .voiceDesign:
            return "voice_design"
        case .voiceClone:
            return cloneConditioning?.resolvedTranscript == nil
                ? "clone_audio_only"
                : "clone_transcript_backed"
        }
    }

    private func clearCloneState(
        preserveActiveClonePrimeToken: Bool = false
    ) async {
        await preparedCloneConditioningCache.clear()
        activeDesignConditioningWarmIdentity = nil
        activeDesignConditioningWarmSource = nil
        activeDesignStreamStepWarmIdentity = nil
        activeDesignStreamStepWarmSource = nil
        activeCloneConditioningIdentity = nil
        primedCloneReferenceKeys.removeAll()
        primedCloneUIIdentityKeys.removeAll()
        clonePrimeTimingOverridesMS.removeAll()
        if !preserveActiveClonePrimeToken {
            activeClonePrimeToken = nil
        }
    }

    /// Drops the Qwen3 runtime caches (the resident speech tokenizer, text
    /// tokenizers, conditioning prefixes, decoder buckets and primed decoder
    /// state) where the device and the cause call for it.
    ///
    /// The iPhone clears them at every unload, failed load and trim, to stay
    /// under its memory limit. A Mac keeps them across an idle unload, an
    /// explicit unload and a failed load, so the next load of the same weights
    /// stays fast, and clears them only for memory relief: a hard trim, or the
    /// full unload a pressure band asked for (`trimMemory`).
    private func clearQwen3MemoryCachesIfNeeded(forMemoryRelief: Bool = false) async {
        guard Self.clearsRuntimeCaches(
            deviceClass: NativeMemoryPolicyResolver.deviceClass(),
            forMemoryRelief: forMemoryRelief
        ) else { return }
        switch allocatorControl.runtimeCacheClear {
        case .live:
            await VocelloQwen3Runtime.clearRuntimeCaches()
        case .recording(let record):
            record()
        }
    }

    static func clearsRuntimeCaches(
        deviceClass: NativeDeviceMemoryClass,
        forMemoryRelief: Bool
    ) -> Bool {
        deviceClass == .iPhonePro || forMemoryRelief
    }

    private func ensureActiveClonePrimeToken(_ token: UUID) throws {
        if Task.isCancelled || activeClonePrimeToken != token {
            throw CancellationError()
        }
    }

    private func requireNormalizedCloneReferenceDirectory() throws -> URL {
        guard let normalizedCloneReferenceDirectory else {
            throw MLXTTSEngineError.notInitialized
        }
        return normalizedCloneReferenceDirectory
    }

    private func takeNextRequestID() -> Int {
        defer { nextRequestID += 1 }
        return nextRequestID
    }

    /// Build the immutable generation plan in shadow mode from values already
    /// resolved by the shipping path. Failure is diagnostic-only: it never
    /// starts model work and cannot reject an otherwise valid generation.
    private static func recordGenerationPlanShadow(
        request: GenerationRequest,
        generationID: UUID,
        modelRuntimeIdentity: ModelRuntimeIdentity,
        qwen3Capabilities: Qwen3TTSModelCapabilities,
        memoryPolicy: NativeMemoryPolicy,
        samplingConfiguration: VocelloQwen3SamplingConfiguration,
        cloneConditioning: ResolvedCloneConditioning?,
        speakerNativeLanguage: String?,
        booleanFlags: inout [String: Bool],
        stringFlags: inout [String: String]
    ) {
        guard let repository = modelRuntimeIdentity.modelRepository,
              let revision = modelRuntimeIdentity.huggingFaceRevision,
              let artifactVersion = modelRuntimeIdentity.artifactVersion,
              let integrityDigest = modelRuntimeIdentity.integrityManifestDigest,
              let runtimeProfile = modelRuntimeIdentity.runtimeProfileSignature else {
            booleanFlags["generation_plan_shadow_match"] = false
            stringFlags["generation_plan_shadow_status"] = "unavailable_model_identity"
            return
        }

        let effectiveInterval = NativeMemoryPolicyResolver.effectiveStreamingInterval(
            requested: request.streamingInterval,
            request: request,
            policy: memoryPolicy
        )
        do {
            let talkerKVWindow = NativeMemoryPolicyResolver
                .resolvedTalkerKVGeneratedWindow()
            let chunkPolicy = StreamChunkPolicy.currentShippingDefault(
                for: request.mode,
                effectiveStreamingInterval: effectiveInterval
            )
            let samplingPolicy = GenerationAttemptEvidence.samplingPolicy(samplingConfiguration)
            let outputPolicy = ProductOutputPlan(
                destinationPath: request.outputPath,
                shouldStream: request.shouldStream,
                batchIndex: request.batchIndex,
                batchTotal: request.batchTotal,
                publicationPolicyVersion: 1
            )
            let qualityPolicy = ProductQualityPolicy(
                reviewPolicyID: "fast",
                algorithmVersion: AudioQCReport.currentAlgorithmVersion
            )
            let shadowMemoryPolicy = RuntimeMemoryPolicy(
                tier: memoryPolicy.deviceClass,
                clearCacheAfterGeneration: memoryPolicy.clearCacheAfterGeneration,
                talkerKVGeneratedWindow: talkerKVWindow,
                retentionPolicy: memoryPolicy.unloadAfterIdleSeconds == nil
                    ? .retainUntilPressure
                    : .retainUntilIdle
            )
            // Resolve the values used by the shipping runtime independently
            // from the shadow mapper. The mapper may evolve, but it cannot
            // validate itself by producing both sides of this comparison.
            let shippingPrompt = GenerationSemantics.qwen3PromptAssembly(
                for: request,
                capabilities: qwen3Capabilities,
                resolvedCloneTranscript: cloneConditioning?.resolvedTranscript,
                speakerNativeLanguage: speakerNativeLanguage
            )
            let shippingConditioning: CoreConditioningPlan
            switch request.payload {
            case .custom:
                guard let speakerID = shippingPrompt.speakerID else {
                    throw GenerationPlanShadowMappingError.missingResolvedConditioning(.custom)
                }
                shippingConditioning = .custom(
                    speakerID: speakerID,
                    deliveryInstruction: shippingPrompt.instruct
                )
            case .design:
                guard let instruction = shippingPrompt.instruct else {
                    throw GenerationPlanShadowMappingError.missingResolvedConditioning(.design)
                }
                shippingConditioning = .design(voiceDescription: instruction)
            case .clone:
                guard let digest = cloneConditioning?.internalIdentity.digest else {
                    throw GenerationPlanShadowMappingError.missingCloneConditioningDigest
                }
                shippingConditioning = .clone(conditioningDigest: digest)
            }
            let modelIdentity = CoreModelIdentity(
                modelID: modelRuntimeIdentity.resolvedModelID,
                repository: repository,
                revision: revision,
                artifactVersion: artifactVersion,
                integrityManifestDigest: integrityDigest,
                runtimeProfileSignature: runtimeProfile
            )
            let projection = try GenerationPlanShadowMapper.project(
                GenerationPlanShadowInputs(
                    request: request,
                    resolvedGenerationID: generationID,
                    modelIdentity: modelIdentity,
                    modelCapabilities: qwen3Capabilities,
                    nativeMemoryPolicy: memoryPolicy,
                    talkerKVGeneratedWindow: talkerKVWindow,
                    chunkPolicy: chunkPolicy,
                    samplingPolicy: samplingPolicy,
                    outputPolicy: outputPolicy,
                    qualityPolicy: qualityPolicy,
                    cloneConditioningDigest: cloneConditioning?.internalIdentity.digest,
                    resolvedCloneTranscript: cloneConditioning?.resolvedTranscript,
                    speakerNativeLanguage: speakerNativeLanguage
                ),
                shipping: GenerationShippingResolutionSnapshot(
                    originalText: request.text,
                    spokenText: request.text,
                    generationID: generationID,
                    mode: request.mode,
                    modelFacingText: shippingPrompt.text,
                    language: shippingPrompt.language,
                    model: modelIdentity,
                    conditioning: shippingConditioning,
                    sampling: samplingPolicy,
                    chunking: chunkPolicy,
                    memory: shadowMemoryPolicy,
                    output: outputPolicy,
                    quality: qualityPolicy
                )
            )
            let identities = projection.plan.dependencyIdentities
            booleanFlags["generation_plan_shadow_match"] = projection.comparison.matches
            stringFlags["generation_plan_shadow_status"] = projection.comparison.matches
                ? "match"
                : "drift"
            stringFlags["generation_plan_shadow_drift_codes"] = projection.comparison
                .diagnosticCodes.joined(separator: ",")
            stringFlags["generation_plan_shadow_complete_digest"] = identities.complete
            stringFlags["generation_plan_shadow_sampling_digest"] = identities.sampling
            stringFlags["generation_plan_shadow_chunking_digest"] = identities.chunking
            stringFlags["generation_plan_shadow_memory_digest"] = identities.memory
            stringFlags["generation_plan_shadow_output_digest"] = identities.output
            stringFlags["generation_plan_shadow_quality_digest"] = identities.quality
            stringFlags["generation_plan_shadow_evidence_digest"] = try projection.plan
                .evidenceIdentity.canonicalDigest()
        } catch let error as GenerationPlanShadowMappingError {
            booleanFlags["generation_plan_shadow_match"] = false
            stringFlags["generation_plan_shadow_status"] = "mapping_error"
            switch error {
            case .missingCloneConditioningDigest:
                stringFlags["generation_plan_shadow_error_code"] = "missing_clone_digest"
            case .unexpectedCloneConditioningDigest:
                stringFlags["generation_plan_shadow_error_code"] = "unexpected_clone_digest"
            case .missingResolvedConditioning(let mode):
                stringFlags["generation_plan_shadow_error_code"] =
                    "missing_\(mode.rawValue)_conditioning"
            }
        } catch {
            booleanFlags["generation_plan_shadow_match"] = false
            stringFlags["generation_plan_shadow_status"] = "unavailable"
            stringFlags["generation_plan_shadow_error_code"] = "contract_validation"
        }
    }

}
