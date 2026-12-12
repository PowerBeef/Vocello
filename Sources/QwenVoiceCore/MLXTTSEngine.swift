import AVFoundation
import Combine
import Foundation
import os
import Synchronization
internal import VocelloMetal4Core
import VocelloQwen3Core

/// One-way revocation travels with the admitted operation across suspensions.
/// A later foreground transition must never revive work that already lost admission.
final class ProactiveModelAdmission: Sendable {
    private let revoked = Mutex(false)

    func cancel() {
        revoked.withLock { $0 = true }
    }

    func check() throws {
        if revoked.withLock({ $0 }) || Task.isCancelled { throw CancellationError() }
    }
}

/// Batch offsets refer to the submitted array. A consumer can stop the
/// remaining publications independently of failures already seen on earlier
/// slots. Neither stop nor failure invalidates a successful sibling.
public struct GenerationBatchFailure: LocalizedError {
    public let failures: [Int: any Error]
    public let consumerError: (any Error)?
    public let consumerIndex: Int?
    public let stopped: Bool
    public let fatalIndex: Int?

    public init(
        failures: [Int: any Error],
        consumerError: (any Error)? = nil,
        consumerIndex: Int? = nil,
        stopped: Bool = false,
        fatalIndex: Int? = nil
    ) {
        self.failures = failures
        self.consumerError = consumerError
        self.consumerIndex = consumerIndex
        self.stopped = stopped
        self.fatalIndex = fatalIndex
    }

    public var primary: (any Error)? {
        consumerError ?? fatalIndex.flatMap { failures[$0] } ?? failures.keys.min().flatMap { failures[$0] }
    }

    public var errorDescription: String? { primary?.localizedDescription }

    /// A later stop cannot change a refusal already recorded for another take.
    func reason(at index: Int, cancelled: Bool) -> GenerationTerminalReason {
        if failures[index] != nil { return .failed }
        return cancelled || stopped ? .cancelled : .superseded
    }

    func terminal(
        at index: Int, id: UUID, cancelled: Bool, cancellationReason: GenerationCancellationReason?
    ) -> GenerationEvent {
        if let failure = failures[index] { return .failed(failure.localizedDescription) }
        let reason = reason(at: index, cancelled: cancelled)
        return .cancelled(GenerationCancellationSummary(
            generationID: id, reason: reason == .superseded ? .superseded : (cancellationReason ?? .user)
        ))
    }
}

/// Engine-protocol-level error type. Adopted by every conformer of
/// `TTSEngine` and by every throwing function on that protocol once the
/// typed-throws sweep is complete. Conformers catch downstream typed
/// errors (e.g. `AudioPreparationError`, `DocumentIOError`) and rethrow
/// them as `.generationFailed(<localized description>)`. Every host runs the
/// engine in-process; the type stays `Codable` for telemetry and diagnostics.
public enum TTSEngineError: LocalizedError, Equatable {
    case notInitialized
    case unknownModel(String)
    case modelUnavailable(String)
    case unsupportedRequest(String)
    /// Prompt or delivery instruction explicitly asked to imitate a real person or celebrity (RF-73 / D2).
    /// Typed so the apps localize the refusal while the CLI and diagnostics retain the English description.
    case disallowedVoiceImitation(String)
    case generationFailed(String)
    case insufficientMemory(String)
    /// Another Vocello process (the app or the CLI, which share one support
    /// root) holds the Saved Voice store's cross-process lock. Retryable;
    /// interface copy comes from `VocelloPresentationText`.
    case savedVoiceStoreBusy
    /// The host store refused to start a generation while the engine was busy
    /// (A9-01). Typed so the apps present it in the interface language; the
    /// description keeps the English text for the CLI and diagnostics.
    case generationAdmissionRefused(GenerationAdmissionRefusal)

    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "The native MLX engine has not been initialized yet."
        case .savedVoiceStoreBusy:
            return PreparedVoiceRepositoryError.storeBusy.errorDescription
        case .generationAdmissionRefused(let refusal):
            return refusal.message
        case .unknownModel(let modelID):
            return "The native MLX engine could not find model '\(modelID)'."
        case .modelUnavailable(let message),
             .unsupportedRequest(let message),
             .disallowedVoiceImitation(let message),
             .generationFailed(let message),
             .insufficientMemory(let message):
            return message
        }
    }
}

/// Why the host store refused to admit a generation (A9-01). Retryable once
/// the engine is idle again; nothing was started or lost.
public enum GenerationAdmissionRefusal: String, Equatable, Sendable {
    /// Another generation or a memory-relief action already owns the engine.
    case engineBusy = "engine_busy"
    /// A critical memory-relief action claimed the engine while admission
    /// was still sampling memory.
    case releasingMemory = "releasing_memory"

    /// English text for the CLI and diagnostics; the apps present catalog copy.
    public var message: String {
        switch self {
        case .engineBusy:
            return "The engine is already generating audio or releasing memory. Wait for it to finish before starting another generation."
        case .releasingMemory:
            return "The engine began releasing memory before generation could start. Wait for it to finish and try again."
        }
    }
}

/// Source-compatibility alias for the prior name. Existing call sites
/// that reference `MLXTTSEngineError.<case>` continue to work; the type
/// they see is now `TTSEngineError`. Retained for the duration of the
/// typed-throws sweep so individual files can migrate incrementally.
public typealias MLXTTSEngineError = TTSEngineError

/// Why engine initialization deferred Saved Voice reconciliation (F-25). The store is
/// shared with other Vocello processes through a non-blocking cross-process
/// lock, so a busy or unreconcilable store never fails engine start: built-in
/// and designed voices stay available, every Saved Voice operation reconciles
/// again under the lock, and the first one that succeeds clears the issue.
/// Path-free by construction: it carries a category, never an error message,
/// journal name, voice name or filesystem path.
enum SavedVoiceStoreStartupIssue: Equatable, Sendable {
    /// Another process held the store lock during initialization.
    case storeBusy
    /// Reconciliation failed for another reason; the store keeps its journals.
    case reconciliationFailed(SavedVoiceStoreFailureCategory)

    var diagnosticCode: String {
        switch self {
        case .storeBusy: "saved_voices.store_busy"
        case .reconciliationFailed(let category): "saved_voices.reconcile_failed.\(category.rawValue)"
        }
    }
}

enum SavedVoiceStoreFailureCategory: String, Equatable, Sendable {
    /// An interpretable journal is ambiguous; its files are retained for retry.
    case recoveryRequired = "recovery_required"
    /// Store contents failed validation outside a quarantinable journal.
    case invalidStore = "invalid_store"
    /// A filesystem operation failed (permissions, space, I/O).
    case filesystem
    case unknown
}

@MainActor
public final class MLXTTSEngine: TTSEngineRuntimeControlling, NativeMemoryReporting, nonisolated TTSEngineEventStreaming, ActiveGenerationCancellable, TTSEngineBatchGenerating, TTSEngineHibernating {
    private static let lightweightWarmupText = "Hi."
    public static var lightweightWarmupTextForUI: String { lightweightWarmupText }

    /// Audio extensions the saved-voice store accepts on disk. Mirrors the
    /// UTType allowlist exposed by the file pickers in
    /// `SavedVoiceSheet.swift` (macOS) and `IOSGenerationModeViews.swift`
    /// (iOS). Used by `enrollPreparedVoice` to keep the source extension
    /// (so MP3/M4A bytes don't get a `.wav` filename slapped on), and by
    /// the list/delete paths to find each voice's audio file regardless
    /// of which format the user imported. `wav` stays the fallback for
    /// inputs whose extension is empty or unrecognized — preserves the
    /// pre-existing behavior for the seed/bootstrap fixtures.
    nonisolated static let supportedSavedVoiceAudioExtensions: Set<String> = ["wav", "mp3", "aiff", "m4a"]

    typealias StreamingSessionFactory = (
        UUID,
        Int,
        GenerationRequest,
        UnsafeSpeechGenerationModel,
        VocelloQwen3SynthesisRequest,
        VocelloQwen3CloneHandle?,
        GenerationCancellationIngress,
        URL,
        EngineWarmState,
        [String: Int],
        [String: Bool],
        [String: String],
        Bool,
        NativeTelemetryRecorder?,
        NativeTelemetrySampler?,
        NativeTelemetryTerminalPolicy,
        NativeLoadCapabilityProfile,
        NativeMemoryPolicy,
        [String: NativeMLXMemorySnapshot],
        GenerationRequestReceipt,
        AudioMarkingConfiguration?
    ) -> any GenerationOutputAdapting

    public let modelRegistry: any ModelRegistry
    public let modelAssetStore: any ModelAssetStore
    public let inferenceBackend: NativeInferenceBackend

    public var preferredParallelBatchSize: Int {
        NativeInferenceBackend.resolvedParallelBatchSize(backend: inferenceBackend)
    }

    public var supportsFastHibernation: Bool {
        inferenceBackend == .metal4
    }

    public var isModelHibernated: Bool {
        metal4IsIdleHibernated
    }

    private func setMetal4IdleHibernated(_ hibernated: Bool) {
        guard metal4IsIdleHibernated != hibernated else { return }
        objectWillChange.send()
        metal4IsIdleHibernated = hibernated
    }

    @Published public private(set) var loadState: EngineLoadState = .idle
    @Published public private(set) var clonePreparationState: ClonePreparationState = .idle
    @Published public private(set) var unloadEpoch: UInt64 = 0
    /// Most-recent event seen by the engine. Retained for snapshot
    /// consumers (UI bindings via the `TTSEngine` protocol —
    /// `TTSEngineStore` (macOS + iOS), the
    /// `TTSEngineFrontendState.latestEvent` field) that read the
    /// "what state is the engine in right now" view of generation
    /// activity. **NOT** the chunk-delivery transport — that role
    /// belongs to the `events` `AsyncStream` below: a single published
    /// slot can be overwritten before a sampler reads it, which once
    /// dropped the last audio chunk of every streaming generation
    /// (audit Finding #1, in the since-retired XPC service host).
    @Published public private(set) var latestEvent: GenerationEvent?

    /// One bounded stream is allocated for each caller-minted generation ID.
    /// This prevents old backlog from consuming a later generation's capacity
    /// and makes terminal delivery accounting generation-exact.
    nonisolated private let eventRouter = GenerationScopedEventRouter()
    private let activeGenerationCoordinator = ActiveGenerationCoordinator()
    private let criticalMemoryReliefAdmission = CriticalMemoryReliefAdmission()

    public var isReady: Bool {
        isInitialized
            && !criticalMemoryReliefAdmission.isClosed
            && activeModelOperation?.kind.isGeneration != true
            && loadState.isReady
    }

    public var sidebarStatus: EngineLoadState {
        loadState
    }

    /// Returns the id of the currently loaded model, or `nil` when no model
    /// is loaded (idle / starting / failed states). API-parity surface for
    /// the legacy `NativeMLXMacEngine` shape so call sites that previously
    /// reached into `runtime.currentLoadedModelID()` can move to the engine
    /// directly. Derives from `loadState.currentModelID` — covers both
    /// `.loaded(modelID:)` and `.running(modelID:_:_:)`.
    public func currentLoadedModelID() async -> String? {
        loadState.currentModelID
    }

    private func cancelIdleUnload() {
        idleUnloadToken = nil
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnloadIfNeeded(modelID: String, isBatch: Bool) {
        guard let mode = modelRegistry.model(id: modelID)?.mode else { return }
        scheduleIdleUnloadIfNeeded(modelID: modelID, mode: mode, isBatch: isBatch)
    }

    /// The capability profile a take or a prime of `modelID` loads, from its
    /// registry mode (U19); a model the registry does not know loads every
    /// capability, as before.
    private func loadCapabilityProfile(forModelID modelID: String) -> NativeLoadCapabilityProfile {
        Self.loadCapabilityProfile(for: modelRegistry.model(id: modelID)?.mode)
    }

    nonisolated static func loadCapabilityProfile(for mode: GenerationMode?) -> NativeLoadCapabilityProfile {
        switch mode {
        case .custom: .customOnly
        case .design: .designOnly
        case .clone: .cloneOnly
        case nil: .fullCapabilities
        }
    }

    private func applyMemoryPolicyIfKnown(modelID: String, isBatch: Bool) {
        guard let mode = modelRegistry.model(id: modelID)?.mode else { return }
        allocatorControl.applyPolicy(
            NativeMemoryPolicyResolver.policy(mode: mode, isBatch: isBatch)
        )
    }

    private func scheduleIdleUnloadIfNeeded(
        modelID: String,
        mode: GenerationMode,
        isBatch: Bool
    ) {
        let policy = NativeMemoryPolicyResolver.policy(mode: mode, isBatch: isBatch)
        scheduleIdleUnloadIfNeeded(modelID: modelID, policy: policy)
    }

    /// `pressureLevel` is a trim this schedule answers; without one the
    /// kernel monitor's current level decides.
    private func scheduleIdleUnloadIfNeeded(
        modelID: String,
        policy: NativeMemoryPolicy,
        pressureLevel: NativeMemoryTrimLevel? = nil
    ) {
        cancelIdleUnload()
        guard let policyDelay = policy.unloadAfterIdleSeconds else { return }

        // Adaptive shortening: under memory pressure the two tiers with a
        // two-minute window (the 8 GB Mac and the iPhone) release the model
        // sooner, 30 s under a soft trim and 10 s under a hard one. The user
        // re-pays the load (about a second) on the next take, which is the
        // right trade when memory is tight. The level is the kernel
        // monitor's when the window is armed, or the soft trim that re-arms
        // a running window (`applyMemoryPressureTrim`). Override (used by
        // tests) still wins over the adaptive value.
        let adaptiveDelay = Self.adaptiveIdleUnloadDelay(
            policyDelay: policyDelay,
            deviceClass: policy.deviceClass,
            pressureLevel: pressureLevel ?? memoryPressureMonitor.currentLevel
        )
        let delay = max(idleUnloadDelayOverride ?? adaptiveDelay, 0)
        let token = UUID()
        idleUnloadToken = token
        idleUnloadTask = Task { [weak self] in
            let nanoseconds = UInt64((delay * 1_000_000_000).rounded())
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled else { return }
            await self?.performIdleUnloadIfStillIdle(modelID: modelID, token: token)
        }
    }

    /// The idle-unload window a tier keeps at a pressure level (RF-47).
    /// floor8GBMac and iPhonePro, whose window is two minutes, fall to 30 s
    /// under a soft trim and 10 s under a hard trim or full unload.
    /// mid16GBMac (10 minutes) and highMemoryMac (30 minutes) keep their
    /// baseline; under pressure they rely on the kernel-pressure trims rather
    /// than churn loads.
    nonisolated static func adaptiveIdleUnloadDelay(
        policyDelay: Double,
        deviceClass: NativeDeviceMemoryClass,
        pressureLevel: NativeMemoryTrimLevel?
    ) -> Double {
        guard deviceClass == .floor8GBMac || deviceClass == .iPhonePro else { return policyDelay }
        switch pressureLevel {
        case .softTrim:
            return min(policyDelay, 30.0)
        case .hardTrim, .fullUnload:
            return min(policyDelay, 10.0)
        case nil:
            return policyDelay
        }
    }

    private func performIdleUnloadIfStillIdle(modelID: String, token: UUID) async {
        guard idleUnloadToken == token else { return }
        // A model published `.loaded` unloads to `.idle`; weights a failure
        // left resident unload under the failure, which stays published (PA-32).
        let retainsFailure: Bool
        if canIdleUnload(modelID: modelID) {
            retainsFailure = false
        } else if canIdleUnloadAfterFailure() {
            retainsFailure = true
        } else {
            return
        }
        // Idle unload shares the memory-relief admission gate. The check above
        // proved no model operation is in flight, and closing the gate keeps
        // one from starting (and publishing a model) while this one releases.
        // The token and task are cleared first so closing the gate does not
        // cancel the task running this unload.
        let startedIn = stopGeneration
        idleUnloadToken = nil
        idleUnloadTask = nil
        closeAdmissionForCriticalMemoryRelief()
        if let metal4Engine {
            let deviceClass = NativeMemoryPolicyResolver.deviceClass()
            if retainsFailure || deviceClass != .iPhonePro {
                // On macOS, idle unload must transition `loadState` to `.idle`
                // and increment `unloadEpoch` so `EngineHostLeaseKeeper`
                // releases the host lease for `vocello` CLI and model deletion.
                // On failure (PA-32), drop resident weights completely.
                await metal4Engine.unload()
                if !wasStopped(since: startedIn) {
                    metal4PrimedClone = nil
                    setMetal4IdleHibernated(false)
                    unloadEpoch &+= 1
                    if retainsFailure {
                        if clonePreparationState.phase == .primed {
                            clonePreparationState = .idle
                        }
                    } else if canIdleUnload(modelID: modelID) {
                        loadState = .idle
                        clonePreparationState = .idle
                        visibleErrorMessage = nil
                    }
                }
            } else if canIdleUnload(modelID: modelID) {
                // On iOS (no cross-process EngineHostLease), Metal 4 fast
                // hibernation (~5 ms detach + MADV_DONTNEED) drops GPU
                // residency while keeping metadata ready for ~22 ms wake.
                let didHibernate = await metal4Engine.hibernate()
                if !wasStopped(since: startedIn) {
                    metal4PrimedClone = nil
                    setMetal4IdleHibernated(didHibernate)
                    clonePreparationState = .idle
                    visibleErrorMessage = nil
                }
            }
        } else {
            await runtime.unloadModel()
            unloadEpoch &+= 1
            if retainsFailure {
                // The failed load state, its message and a failed clone
                // preparation stay until the user's next action. The unload
                // dropped the runtime's primed references, so a primed state left
                // from before the failure would now be false.
                if clonePreparationState.phase == .primed {
                    clonePreparationState = .idle
                }
            } else if canIdleUnload(modelID: modelID) {
                loadState = .idle
                clonePreparationState = .idle
                visibleErrorMessage = nil
            }
        }
        publishCriticalMemoryReliefCompletion()
    }

    private func canIdleUnload(modelID: String) -> Bool {
        Self.idleUnloadAllowed(
            loadState: loadState,
            modelID: modelID,
            hasActiveModelOperation: activeModelOperation != nil,
            clonePreparationPhase: clonePreparationState.phase
        )
    }

    /// A model published `.loaded` with no operation in flight idle-unloads.
    /// A primed reference is a cache, not ownership (U18): a successful prime
    /// arms the idle unload, which must be able to run, and the unload drops
    /// the prime with the weights. Only an in-progress preparation owns the
    /// model. PA-32 retains errors separately while the load state is failed.
    nonisolated static func idleUnloadAllowed(
        loadState: EngineLoadState,
        modelID: String,
        hasActiveModelOperation: Bool,
        clonePreparationPhase: ClonePreparationPhase
    ) -> Bool {
        guard case .loaded(let loadedModelID) = loadState,
              loadedModelID == modelID,
              !hasActiveModelOperation else {
            return false
        }
        switch clonePreparationPhase {
        case .idle, .primed, .failed:
            return true
        case .preparing:
            return false
        }
    }

    /// The runtime drops every primed reference whenever it loads a model,
    /// unloads, hard-trims or invalidates saved-voice caches. A published
    /// `.primed` it no longer backs is stale: the reference shows as ready and
    /// the next take skips its on-demand prime (U18). Re-derived after the
    /// operations that can load another model.
    private func reconcilePrimedClonePreparationWithRuntime() async {
        // A new resident load supersedes the previous failed preparation. Its
        // visible error has its own lifetime (PA-32) and need not retain weights.
        if case .loaded = loadState, clonePreparationState.phase == .failed {
            clonePreparationState = .idle
            metal4PrimedClone = nil
            return
        }
        guard clonePreparationState.phase == .primed,
              let key = clonePreparationState.identityKey else { return }
        let prior = metal4PrimedClone
        let stillPrimed: Bool
        if let metal4Engine {
            if let prior, prior.uiIdentityKey == key {
                stillPrimed = await metal4Engine.hasClonePrompt(prior.promptIdentity)
            } else {
                stillPrimed = false
            }
        } else {
            stillPrimed = await runtime.isClonePrimed(uiIdentityKey: key)
        }
        // Re-read after the hop: a newer prime may have replaced the state.
        guard !stillPrimed, metal4PrimedClone == prior,
              clonePreparationState.phase == .primed,
              clonePreparationState.identityKey == key else { return }
        metal4PrimedClone = nil
        clonePreparationState = .idle
    }

    /// PA-32 (maintainer decision 2026-09-25): a non-cancelled failure that
    /// leaves weights resident (a clone prime whose reference cannot be
    /// conditioned, a failed load or prewarm, a generation failure that is not
    /// a captured MLX failure) publishes `.failed`, which `canIdleUnload`
    /// refuses, so only critical relief, a later model operation or `stop()`
    /// released those weights. They now unload after the normal idle window
    /// on every tier, and the failure stays published until the user's next
    /// action replaces it (a generation, load, warm or prime) or dismisses it
    /// (`clearVisibleError`). A captured MLX failure has already unloaded
    /// the model, so the runtime reports nothing resident and nothing is armed.
    private func scheduleIdleUnloadAfterFailure() async {
        await reconcilePrimedClonePreparationWithRuntime()
        guard isInitialized, let modelID = await activeLoadedModelID() else { return }
        // Re-checked after the runtime hop: `stop()` may have reset the engine,
        // relief may hold admission (its reopening re-arms this), or a newer
        // operation may already own the idle unload.
        guard isInitialized,
              idleUnloadToken == nil,
              !criticalMemoryReliefAdmission.isClosed,
              publishedStateAllowsIdleUnloadAfterFailure,
              let mode = modelRegistry.model(id: modelID)?.mode
        else {
            return
        }
        scheduleIdleUnloadIfNeeded(modelID: modelID, mode: mode, isBatch: false)
    }

    /// The published states a failure-retaining idle unload leaves in place:
    /// the failure itself, or the idle state a dismissal left over weights
    /// that are still resident. A prime in progress owns the model.
    private var publishedStateAllowsIdleUnloadAfterFailure: Bool {
        guard clonePreparationState.phase != .preparing else { return false }
        switch loadState {
        case .failed, .idle:
            return true
        case .starting, .loaded, .running:
            return false
        }
    }

    private func canIdleUnloadAfterFailure() -> Bool {
        isInitialized
            && activeModelOperation == nil
            && publishedStateAllowsIdleUnloadAfterFailure
    }

    private func beginUserModelOperation(_ kind: ModelOperationKind) async throws -> UUID {
        try Task.checkCancellation()
        while true {
            // Preserve the existing immediate rejection when a generation is
            // already active, even if critical relief has also been latched.
            if activeModelOperation?.kind.isGeneration == true {
                throw MLXTTSEngineError.generationFailed(
                    "The engine is already working on audio. Wait for it to finish or cancel it before starting another generation."
                )
            }

            // This check and the operation assignment below both execute on
            // MainActor without an intervening suspension once the latch is
            // open. Critical pressure therefore cannot enter between them.
            try await criticalMemoryReliefAdmission.waitUntilOpen()

            guard let active = activeModelOperation else {
                let id = UUID()
                objectWillChange.send()
                activeModelOperation = ActiveModelOperation(id: id, kind: kind)
                return id
            }
            if active.kind.isGeneration {
                throw MLXTTSEngineError.generationFailed(
                    "The engine is already working on audio. Wait for it to finish or cancel it before starting another generation."
                )
            }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        continuation.resume()
                        return
                    }
                    modelOperationWaiters.append(
                        ModelOperationWaiter(id: waiterID, continuation: continuation)
                    )
                }
            } onCancel: {
                Task { @MainActor in
                    self.cancelModelOperationWaiter(id: waiterID)
                }
            }
            try Task.checkCancellation()
        }
    }

    private func cancelModelOperationWaiter(id: UUID) {
        guard let index = modelOperationWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = modelOperationWaiters.remove(at: index)
        waiter.continuation.resume()
    }

    private func beginProactiveModelOperation(_ kind: ModelOperationKind) -> UUID? {
        guard allowsProactiveWarmOperations,
              criticalMemoryReliefAdmission.allowsProactiveOperation,
              activeModelOperation == nil else {
            return nil
        }
        let id = UUID()
        objectWillChange.send()
        activeModelOperation = ActiveModelOperation(id: id, kind: kind, admission: ProactiveModelAdmission())
        return id
    }

    private func finishModelOperation(id: UUID) {
        guard activeModelOperation?.id == id else { return }
        objectWillChange.send()
        activeModelOperation = nil
        let waiters = modelOperationWaiters
        modelOperationWaiters.removeAll()
        let quiescenceWaiters = modelOperationQuiescenceWaiters
        modelOperationQuiescenceWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
        for waiter in quiescenceWaiters {
            waiter.resume()
        }
    }

    /// Every call takes one hold on the shared relief latch and must be paired
    /// with exactly one `publishCriticalMemoryReliefCompletion()`.
    private func closeAdmissionForCriticalMemoryRelief() {
        cancelIdleUnload()
        if !criticalMemoryReliefAdmission.isClosed {
            objectWillChange.send()
        }
        criticalMemoryReliefAdmission.close()
    }

    /// Relief callers suspended until the current load, prime or prewarm ends.
    var pendingModelOperationReliefCount: Int { modelOperationQuiescenceWaiters.count }

    private func waitForModelOperationsToQuiesce() async {
        while activeModelOperation != nil {
            await withCheckedContinuation { continuation in
                modelOperationQuiescenceWaiters.append(continuation)
            }
        }
    }

    private func publishCriticalMemoryReliefCompletion() {
        guard criticalMemoryReliefAdmission.isClosed else { return }
        objectWillChange.send()
        criticalMemoryReliefAdmission.reopen()
        rearmIdleUnloadIfResident()
    }

    /// A saved-voice deletion, prebuild or relief temporarily cancels the
    /// timer even if a previous failure left resident weights behind.
    /// Closing admission cancels a pending idle unload, and a relief that keeps
    /// the model resident (a hard trim, or a full unload that a later load
    /// superseded) would otherwise leave it loaded for good: `generate` schedules
    /// idle unload before the store's post-generation hard trim runs. Once the
    /// last relief holder reopens admission, a model that is still loaded and
    /// idle gets its idle unload back. So do weights a failure left resident
    /// behind `.failed`, or behind the `.idle` its dismissal published (PA-32);
    /// the runtime says whether any are.
    private func rearmIdleUnloadIfResident() {
        guard !criticalMemoryReliefAdmission.isClosed, idleUnloadToken == nil else { return }
        // B-01: only iOS skips idle-unload after fast hibernation. On macOS,
        // mapped weight files still hold `EngineHostLease` until full unload,
        // so idle unload must stay armed to transition `.loaded` -> `.idle`
        // and release the `app` flock lease for `vocello` CLI and deletion.
        if metal4IsIdleHibernated, NativeMemoryPolicyResolver.deviceClass() == .iPhonePro {
            return
        }
        switch loadState {
        case .loaded(let modelID):
            guard canIdleUnload(modelID: modelID) else { return }
            scheduleIdleUnloadIfNeeded(modelID: modelID, isBatch: false)
        case .failed, .idle:
            guard canIdleUnloadAfterFailure() else { return }
            Task { [weak self] in
                await self?.scheduleIdleUnloadAfterFailure()
            }
        case .starting, .running:
            return
        }
    }

    public private(set) var visibleErrorMessage: String?

    /// Interface copy for an error the engine surfaces (`visibleErrorMessage`, a
    /// failed load state, a failed clone preparation). App hosts install their
    /// interface-language mapper (PA-20); without one (the CLI) the error's own
    /// English description is used. Diagnostics never read this copy.
    public var visibleErrorDescription: (@MainActor (Error) -> String)?

    private let audioPreparationService: any AudioPreparationService
    private let documentIO: any DocumentIO
    private let hubCacheDirectory: URL
    private let streamSessionsDirectory: URL
    private let telemetryRecorder: NativeTelemetryRecorder?
    private let diagnosticAppSupportBox: DiagnosticAppSupportBox
    private let runtime: NativeEngineRuntime
    private let metal4Engine: Metal4SpeechEngineActor?
    private let speakerNativeLanguages: [String: String]
    private var metal4PrimedClone: Metal4GenerationBridge.PrimedClone?
    private var metal4IsIdleHibernated = false
    private var nextMetal4RequestID = 1
    private let streamingSessionFactory: StreamingSessionFactory
    private let idleUnloadDelayOverride: Double?
    private let allocatorControl: NativeMLXAllocatorControl
    private var isInitialized = false
    /// Counts `stop()` calls. `stop()` resets the published state without
    /// waiting for a load or warm in flight, so one that was suspended across
    /// it resumes on an engine it no longer owns. It compares the value it
    /// started with (`wasStopped(since:)`) after each suspension and publishes
    /// nothing when a stop came in between. A count, not `isInitialized`,
    /// because the engine may have been initialized again meanwhile.
    private var stopGeneration: UInt64 = 0
    private var appSupportDirectoryURL: URL?
    private var voicesDirectory: URL?
    private var preparedVoiceRepository: PreparedVoiceRepository?
    /// Set when `initialize` could not reconcile the Saved Voice store; cleared
    /// by the next successful Saved Voice operation or by `stop()`.
    private(set) var savedVoiceStoreStartupIssue: SavedVoiceStoreStartupIssue?
    /// Journals the startup reconciliation quarantined or left for a newer
    /// build; nil when startup could not reconcile. Counts only.
    private(set) var savedVoiceStoreStartupSummary: PreparedVoiceReconciliationSummary?
    private var allowsProactiveWarmOperations = true
    /// The commit-time saved-voice prompt prebuild in flight (BG-01).
    private let clonePromptPrebuilds = ProactiveTaskChain()
    private var idleUnloadTask: Task<Void, Never>?
    private var idleUnloadToken: UUID?
    private var activeModelOperation: ActiveModelOperation?
    private var modelOperationWaiters: [ModelOperationWaiter] = []
    private var modelOperationQuiescenceWaiters: [CheckedContinuation<Void, Never>] = []
    private var nextOperationGeneration: UInt64 = 1

    private struct ModelOperationWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private enum ModelOperationKind: String {
        case generation
        case explicitLoad
        case explicitUnload
        case proactiveLoad
        case proactivePrewarm
        case clonePriming
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        case diagnosticCodecReplay
        case diagnosticCodecRoundTrip
        #endif
        /// A saved voice's files are being removed; no prime or prebuild of it
        /// may run meanwhile (U26).
        case savedVoiceDeletion

        var isGeneration: Bool {
            switch self {
            case .generation:
                return true
            case .explicitLoad, .explicitUnload, .proactiveLoad, .proactivePrewarm, .clonePriming,
                 .savedVoiceDeletion:
                return false
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            case .diagnosticCodecReplay, .diagnosticCodecRoundTrip:
                return false
            #endif
            }
        }
    }

    private struct ActiveModelOperation {
        let id: UUID
        let kind: ModelOperationKind
        var admission: ProactiveModelAdmission?
    }

    /// Kernel memory-pressure monitor. On every Mac tier this subscribes to
    /// kernel pressure events and forwards them as trim levels to
    /// `runtime.trimMemory(...)`; the high-memory tier joined with AUD-10 so
    /// weights a warm left resident answer pressure there too. On iOS the
    /// in-process engine starts the same monitor for the iPhonePro
    /// tier so the app process running MLX can shed cache on kernel pressure.
    private var memoryPressureMonitor: NativeMemoryPressureMonitor
    private var memoryPressureTask: Task<Void, Never>?
    private var stopCleanupTask: Task<Void, Never>?
    private let latestEventCoalescer = LatestEventCoalescer()
    private var latestEventDrainTask: Task<Void, Never>?
    private let qwenPreparedLoadProfile: NativeQwenPreparedLoadProfile

    public convenience init(
        modelRegistry: any ModelRegistry,
        modelAssetStore: any ModelAssetStore,
        audioPreparationService: any AudioPreparationService,
        documentIO: any DocumentIO,
        hubCacheDirectory: URL,
        streamSessionsDirectory: URL,
        telemetryRecorder: NativeTelemetryRecorder? = nil,
        customPrewarmPolicy: NativeCustomPrewarmPolicy = .eager,
        qwenPreparedLoadProfile: NativeQwenPreparedLoadProfile = .fullCapabilities,
        inferenceBackend: NativeInferenceBackend = .metal4
    ) {
        let diagnosticAppSupportBox = DiagnosticAppSupportBox()
        let loadCoordinator = MLXModelLoadCoordinator(
            modelAssetStore: modelAssetStore,
            hubCacheDirectory: hubCacheDirectory,
            modelLoader: { @concurrent descriptor, preparedMetadata, capabilityProfile in
                let resolvedProfile = Self.resolvedPreparedLoadProfile(
                    requestedCapabilityProfile: capabilityProfile,
                    explicitProfile: qwenPreparedLoadProfile
                )
                await Self.recordDiagnosticEvent(
                    "engine-loader-before-tts-load-model",
                    details: [
                        "descriptorID": descriptor.id,
                        "modelType": preparedMetadata.modelType ?? "",
                        "preparedDirectory": preparedMetadata.preparedDirectory.path,
                        "sourceDirectory": preparedMetadata.sourceDirectory?.path ?? "",
                        "modelRepo": descriptor.model.huggingFaceRepo,
                        "nativeLoadCapabilityProfile": capabilityProfile.rawValue,
                        "qwenPreparedLoadProfile": Self.diagnosticLabel(for: resolvedProfile),
                        "trustedPreparedCheckpoint": preparedMetadata.trustedPreparedCheckpoint ? "true" : "false",
                    ].merging(preparedMetadata.qwenRuntimeProfile.diagnosticStringFlags()) { _, rhs in rhs },
                    appSupportDirectoryURL: diagnosticAppSupportBox.url
                )
                let base = try await MLXModelLoadCoordinator.loadPreparedActorModel(
                        descriptor.vocelloQwen3PreparedBundle(
                            directory: preparedMetadata.preparedDirectory,
                            modelType: preparedMetadata.modelType,
                            trustedPreparedCheckpoint: preparedMetadata.trustedPreparedCheckpoint
                        ),
                        loadBehavior: Self.qwenPreparedLoadBehavior(
                            for: resolvedProfile,
                            trustPreparedCheckpoint: preparedMetadata.trustedPreparedCheckpoint,
                            preparedDirectoryAlreadyValidated: true,
                            speechTokenizerContentIdentity: preparedMetadata.speechTokenizerContentIdentity
                        ),
                        verboseDiagnosticSink: { @concurrent action, details in
                            await Self.recordDiagnosticEvent(
                                action,
                                details: details,
                                appSupportDirectoryURL: diagnosticAppSupportBox.url
                            )
                        }
                    )
                await Self.recordDiagnosticEvent(
                    "engine-loader-after-tts-load-model",
                    details: [
                        "descriptorID": descriptor.id,
                        "modelType": preparedMetadata.modelType ?? "",
                        "preparedDirectory": preparedMetadata.preparedDirectory.path,
                        "modelRepo": descriptor.model.huggingFaceRepo,
                        "nativeLoadCapabilityProfile": capabilityProfile.rawValue,
                        "qwenPreparedLoadProfile": Self.diagnosticLabel(for: resolvedProfile),
                        "trustedPreparedCheckpoint": preparedMetadata.trustedPreparedCheckpoint ? "true" : "false",
                    ].merging(preparedMetadata.qwenRuntimeProfile.diagnosticStringFlags()) { _, rhs in rhs },
                    appSupportDirectoryURL: diagnosticAppSupportBox.url
                )
                return base
            },
            telemetryRecorder: nil,
            diagnosticEventSink: { @concurrent action, details in
                await Self.recordDiagnosticEvent(
                    action,
                    details: details,
                    appSupportDirectoryURL: diagnosticAppSupportBox.url
                )
            }
        )
        self.init(
            modelRegistry: modelRegistry,
            modelAssetStore: modelAssetStore,
            audioPreparationService: audioPreparationService,
            documentIO: documentIO,
            streamSessionsDirectory: streamSessionsDirectory,
            loadCoordinator: loadCoordinator,
            telemetryRecorder: telemetryRecorder,
            customPrewarmPolicy: customPrewarmPolicy,
            diagnosticAppSupportBox: diagnosticAppSupportBox,
            streamingSessionFactory: Self.makeStreamingSessionFactory(
                pcmScratchBuffer: PCM16ScratchBuffer(),
                diagnosticAppSupportBox: diagnosticAppSupportBox
            ),
            qwenPreparedLoadProfile: qwenPreparedLoadProfile,
            hubCacheDirectory: hubCacheDirectory,
            inferenceBackend: inferenceBackend,
            useMetal4Backend: true
        )
    }

    private static func makeStreamingSessionFactory(
        pcmScratchBuffer: PCM16ScratchBuffer,
        diagnosticAppSupportBox: DiagnosticAppSupportBox
    ) -> StreamingSessionFactory {
        { generationID, requestID, request, model, actorRequest, cloneHandle, cancellationIngress, streamSessionsDirectory, warmState, timingOverridesMS, booleanFlags, stringFlags, wasPrimed, telemetryRecorder, telemetrySampler, telemetryTerminalPolicy, loadCapabilityProfile, memoryPolicy, mlxMemorySnapshots, requestReceipt, markingConfiguration in
            GenerationOutputAdapter(
                generationID: generationID,
                requestID: requestID,
                request: request,
                model: model,
                actorRequest: actorRequest,
                cloneHandle: cloneHandle,
                cancellationIngress: cancellationIngress,
                streamSessionsDirectory: streamSessionsDirectory,
                warmState: warmState,
                timingOverridesMS: timingOverridesMS,
                booleanFlags: booleanFlags,
                stringFlags: stringFlags,
                wasPrimed: wasPrimed,
                telemetryRecorder: telemetryRecorder,
                telemetrySampler: telemetrySampler,
                telemetryTerminalPolicy: telemetryTerminalPolicy,
                loadCapabilityProfile: loadCapabilityProfile,
                memoryPolicy: memoryPolicy,
                mlxMemorySnapshots: mlxMemorySnapshots,
                requestReceipt: requestReceipt,
                pcmScratchBuffer: pcmScratchBuffer,
                diagnosticAppSupportBox: diagnosticAppSupportBox,
                markingConfiguration: markingConfiguration
            )
        }
    }

    init(
        modelRegistry: any ModelRegistry,
        modelAssetStore: any ModelAssetStore,
        audioPreparationService: any AudioPreparationService,
        documentIO: any DocumentIO,
        streamSessionsDirectory: URL,
        loadCoordinator: any MLXModelCoordinating,
        telemetryRecorder: NativeTelemetryRecorder? = nil,
        customPrewarmPolicy: NativeCustomPrewarmPolicy = .eager,
        diagnosticAppSupportBox: DiagnosticAppSupportBox = DiagnosticAppSupportBox(),
        streamingSessionFactory: @escaping StreamingSessionFactory,
        idleUnloadDelayOverride: Double? = nil,
        allocatorControl: NativeMLXAllocatorControl = .live,
        qwenPreparedLoadProfile: NativeQwenPreparedLoadProfile = .fullCapabilities,
        hubCacheDirectory: URL = FileManager.default.temporaryDirectory,
        inferenceBackend: NativeInferenceBackend = .metal4,
        useMetal4Backend: Bool = false
    ) {
        self.modelRegistry = modelRegistry
        self.modelAssetStore = modelAssetStore
        self.inferenceBackend = inferenceBackend
        self.audioPreparationService = audioPreparationService
        self.documentIO = documentIO
        self.hubCacheDirectory = hubCacheDirectory
        self.streamSessionsDirectory = streamSessionsDirectory
        self.telemetryRecorder = telemetryRecorder
        self.diagnosticAppSupportBox = diagnosticAppSupportBox
        self.idleUnloadDelayOverride = idleUnloadDelayOverride
        self.allocatorControl = allocatorControl
        self.qwenPreparedLoadProfile = qwenPreparedLoadProfile
        let speakerLanguages: [String: String] = Dictionary(
            modelRegistry.allSpeakers.compactMap { speaker -> (String, String)? in
                guard let language = speaker.nativeLanguage else { return nil }
                return (speaker.id.lowercased(), language)
            },
            uniquingKeysWith: { first, _ in first }
        )
        self.speakerNativeLanguages = speakerLanguages
        self.metal4Engine = useMetal4Backend ? Metal4SpeechEngineActor() : nil
        self.runtime = NativeEngineRuntime(
            loadCoordinator: loadCoordinator,
            audioPreparationService: audioPreparationService,
            lightweightWarmupText: Self.lightweightWarmupText,
            // The idle compatibility runtime also stops during Metal shutdown.
            // It must never append its own unload to a completed Metal take.
            telemetryRecorder: useMetal4Backend ? nil : telemetryRecorder,
            customPrewarmPolicy: customPrewarmPolicy,
            speakerNativeLanguages: speakerLanguages,
            diagnosticAppSupportBox: diagnosticAppSupportBox,
            diagnosticEventSink: { @concurrent action, details in
                await Self.recordDiagnosticEvent(
                    action,
                    details: details,
                    appSupportDirectoryURL: diagnosticAppSupportBox.url
                )
            },
            allocatorControl: allocatorControl
        )
        self.streamingSessionFactory = streamingSessionFactory
        self.memoryPressureMonitor = NativeMemoryPressureMonitor()
        startLatestEventDrainTaskIfNeeded()
    }

    private func startLatestEventDrainTaskIfNeeded() {
        guard latestEventDrainTask == nil else { return }
        let coalescer = latestEventCoalescer
        latestEventDrainTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await coalescer.waitForUpdate()
                guard let self else { return }
                if let event = coalescer.take() {
                    latestEvent = event
                }
            }
        }
    }

    public func supportDecision(for request: GenerationRequest) -> GenerationSupportDecision {
        guard request.batchIndex == nil, request.batchTotal == nil else {
            return .unsupported(reason: "Batch generation is not available in the native-only app.")
        }

        if request.mode == .clone || {
            if case .clone = request.payload { return true }
            return false
        }() {
            guard qwenPreparedLoadProfile == .fullCapabilities else {
                return .unsupported(reason: "Voice Cloning requires more available memory on this device.")
            }
        }

        switch request.payload {
        case .custom, .design, .clone:
            return .supported(.nativeMLX)
        }
    }

    public func start() {}

    public func stop() {
        cancelIdleUnload()
        latestEventDrainTask?.cancel()
        latestEventDrainTask = nil
        latestEventCoalescer.clear()
        let previousMemoryPressureTask = memoryPressureTask
        previousMemoryPressureTask?.cancel()
        memoryPressureTask = nil
        memoryPressureMonitor.stop()
        memoryPressureMonitor = NativeMemoryPressureMonitor()
        let runtime = runtime
        let metal4Engine = metal4Engine
        let activeGenerationCoordinator = activeGenerationCoordinator
        let previousCleanupTask = stopCleanupTask
        stopCleanupTask = Task.detached(priority: .utility) { @concurrent in
            await previousCleanupTask?.value
            // If a critical response was already in progress, let it finish
            // its fail-closed trim and reopen publication before this engine
            // instance can be initialized again.
            // A pending trim may itself be queued behind a full Metal preview.
            await activeGenerationCoordinator.cancelCurrent(reason: .shutdown)
            await previousMemoryPressureTask?.value
            await runtime.configure(normalizedCloneReferenceDirectory: nil, voicesDirectory: nil)
            await runtime.stop()
            await metal4Engine?.unload()
        }
        metal4PrimedClone = nil
        setMetal4IdleHibernated(false)
        activeModelOperation?.admission?.cancel()
        isInitialized = false
        stopGeneration &+= 1
        unloadEpoch &+= 1
        appSupportDirectoryURL = nil
        diagnosticAppSupportBox.url = nil
        voicesDirectory = nil
        preparedVoiceRepository = nil
        savedVoiceStoreStartupIssue = nil
        savedVoiceStoreStartupSummary = nil
        latestEvent = nil
        loadState = .idle
        visibleErrorMessage = nil
        clonePreparationState = .idle
    }

    /// Subscribe to kernel memory-pressure events so the process running
    /// MLX can softTrim / hardTrim ahead of allocation failures. Idempotent;
    /// every tier responds, the high-memory Mac included (AUD-10).
    private func startMemoryPressureMonitorIfNeeded() {
        guard memoryPressureTask == nil else { return }
        let deviceClass = NativeMemoryPolicyResolver.deviceClass()
        memoryPressureMonitor.start()
        let activeGenerationCoordinator = activeGenerationCoordinator
        let reasonPrefix = deviceClass == .iPhonePro ? "ios_memory_pressure" : "macos_memory_pressure"
        let responseExecutor = NativeMemoryPressureResponseExecutor(
            recordObservation: { @concurrent [weak self] level in
                await self?.recordMemoryPressureObserved(level: level)
            },
            cancelActiveGeneration: { @concurrent reason in
                // `cancelCurrent` returns only after the registered task's
                // terminal barrier. A critical hard trim therefore cannot
                // clear MLX state while generation is still using it.
                await activeGenerationCoordinator.cancelCurrent(reason: reason)
            },
            trim: { @concurrent [weak self] level, reason in
                await self?.applyMemoryPressureTrim(level: level, reason: reason)
            },
            closeAdmissionForCriticalRelief: { @concurrent [weak self] in
                await self?.closeAdmissionForCriticalMemoryRelief()
            },
            awaitModelOperationsQuiesced: { @concurrent [weak self] in
                await self?.waitForModelOperationsToQuiesce()
            },
            publishCriticalReliefCompletion: { @concurrent [weak self] in
                await self?.publishCriticalMemoryReliefCompletion()
            }
        )
        memoryPressureTask = Task { [memoryPressureMonitor, responseExecutor] in
            for await level in memoryPressureMonitor.events {
                await responseExecutor.execute(
                    level: level,
                    reason: "\(reasonPrefix)_\(level.rawValue)"
                )
            }
            await responseExecutor.finishPendingSoftTrim()
        }
    }

    public func initialize(appSupportDirectory: URL) async throws {
        if let stopCleanupTask {
            await stopCleanupTask.value
            self.stopCleanupTask = nil
        }

        let voicesDirectory = appSupportDirectory.appendingPathComponent("voices", isDirectory: true)
        let preparedVoiceRepository = PreparedVoiceRepository(
            appSupportDirectory: appSupportDirectory,
            supportedAudioExtensions: Self.supportedSavedVoiceAudioExtensions
        )
        let normalizedCloneReferenceDirectory = Self.normalizedCloneReferenceDirectory(in: appSupportDirectory)
        let streamSessionsDirectory = self.streamSessionsDirectory
        try await Task.detached(priority: .utility) { @concurrent in
            try FileManager.default.createDirectory(
                at: streamSessionsDirectory,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: voicesDirectory,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: normalizedCloneReferenceDirectory,
                withIntermediateDirectories: true
            )
        }.value

        // Startup never waits on, or fails because of, the shared Saved Voice
        // store (F-25): the app and the CLI share it, and another process may
        // hold its lock or leave journals this build cannot recover yet.
        var startupDiagnostics: [String: String] = [:]
        do {
            let summary = try await preparedVoiceRepository.reconcile()
            savedVoiceStoreStartupIssue = nil
            savedVoiceStoreStartupSummary = summary
            if summary != PreparedVoiceReconciliationSummary() {
                startupDiagnostics["code"] = summary.diagnosticCode
            }
        } catch {
            let issue = Self.savedVoiceStoreStartupIssue(for: error)
            savedVoiceStoreStartupIssue = issue
            savedVoiceStoreStartupSummary = nil
            startupDiagnostics["code"] = issue.diagnosticCode
        }
        if !startupDiagnostics.isEmpty {
            await Self.recordDiagnosticEvent(
                "saved_voice_store_startup",
                details: startupDiagnostics,
                appSupportDirectoryURL: appSupportDirectory
            )
        }

        appSupportDirectoryURL = appSupportDirectory
        diagnosticAppSupportBox.url = appSupportDirectory
        self.voicesDirectory = voicesDirectory
        self.preparedVoiceRepository = preparedVoiceRepository
        await runtime.configure(
            normalizedCloneReferenceDirectory: normalizedCloneReferenceDirectory,
            voicesDirectory: voicesDirectory
        )
        Self.scheduleStartupStorageReclamation(
            modelsDirectory: modelAssetStore.rootDirectory,
            voicesDirectory: voicesDirectory,
            normalizedCloneReferenceDirectory: normalizedCloneReferenceDirectory,
            outputsDirectory: appSupportDirectory.appendingPathComponent("outputs", isDirectory: true)
        )
        startLatestEventDrainTaskIfNeeded()
        startMemoryPressureMonitorIfNeeded()
        isInitialized = true
        loadState = .idle
        clonePreparationState = .idle
    }

    /// Once per engine start (app launch, every CLI command), off the startup
    /// path: reclaim shared model components no installed model references and
    /// `trash/`/`staging/` leftovers from interrupted operations, and trim the
    /// transient clone-prompt artifacts to their retention bound. Both are best
    /// effort and protect in-flight work; a model delete does the same
    /// reclamation immediately.
    ///
    /// CORE-15: it also removes what a crash or jetsam kill stranded mid-write,
    /// once untouched for an hour (live work is far younger): a take's hidden
    /// staging WAV under `outputs/` (backed up on the iPhone), an interrupted
    /// prepared-model overlay rebuild, and a saved-voice enrollment conversion.
    nonisolated private static func scheduleStartupStorageReclamation(
        modelsDirectory: URL,
        voicesDirectory: URL,
        normalizedCloneReferenceDirectory: URL,
        outputsDirectory: URL
    ) {
        Task.detached(priority: .background) { @concurrent () async in
            await SharedStorageBackgroundActivity.runBestEffort(
                reason: "vocello.startup.storage-reclamation"
            ) { _ in
                _ = try? SharedModelComponentStore(modelsRoot: modelsDirectory)
                    .reclaimUnreferencedComponents()
            }
            NativePreparedCloneConditioningCache.pruneTransientClonePromptArtifacts(
                in: voicesDirectory
            )
            sweepAbandonedConversionTemporaries(in: normalizedCloneReferenceDirectory)
            PreparedModelOverlay.removeAbandonedRebuilds(modelsRoot: modelsDirectory)
            GenerationOutputStagingSweep.removeAbandonedStagingFiles(under: outputsDirectory)
        }
    }

    /// A conversion killed mid-write leaves `.<stem>.converting-<uuid>.wav` beside its
    /// target, and an enrollment interrupted between its conversion and the candidate copy
    /// leaves `saved-voice-import-<uuid>.wav`; remove those older than an hour (a live
    /// conversion is far younger).
    nonisolated static func sweepAbandonedConversionTemporaries(
        in directory: URL,
        olderThan age: TimeInterval = 3600,
        now: Date = Date()
    ) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            let isConversionTemporary = name.hasPrefix(".") && name.contains(".converting-") && name.hasSuffix(".wav")
            guard isConversionTemporary || isSavedVoiceConversionName(name) else { continue }
            // An unreadable date keeps the file, as the other sweeps do.
            guard let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate else { continue }
            if now.timeIntervalSince(modified) > age {
                try? fileManager.removeItem(at: entry)
            }
        }
    }

    public func ping() async throws -> Bool {
        isReady
    }

    public nonisolated func events(for generationID: UUID) -> AsyncStream<GenerationEvent> {
        #if os(iOS)
        let capacity = 96
        #else
        let capacity = 256
        #endif
        return eventRouter.stream(for: generationID, capacity: capacity)
    }

    public func loadModel(id: String) async throws {
        try ensureInitialized()
        let startedIn = stopGeneration
        let operationID = try await beginUserModelOperation(.explicitLoad)
        defer { finishModelOperation(id: operationID) }
        // The wait for the operation slot may have spanned a `stop()`.
        guard !wasStopped(since: startedIn) else { throw CancellationError() }
        cancelIdleUnload()
        do {
            loadState = .starting
            applyMemoryPolicyIfKnown(modelID: id, isBatch: false)
            if metal4Engine != nil {
                _ = try await ensureMetal4ModelLoaded(
                    id: id,
                    capabilityProfile: loadCapabilityProfile(forModelID: id)
                )
            } else {
                _ = try await runtime.loadModel(
                    id: id,
                    capabilityProfile: loadCapabilityProfile(forModelID: id)
                )
            }
            guard !wasStopped(since: startedIn) else { throw CancellationError() }
            loadState = .loaded(modelID: id)
            // A load of the model already resident keeps its primed reference.
            if clonePreparationState.phase == .primed {
                await reconcilePrimedClonePreparationWithRuntime()
                guard !wasStopped(since: startedIn) else { throw CancellationError() }
            } else {
                clonePreparationState = .idle
            }
            visibleErrorMessage = nil
            scheduleIdleUnloadIfNeeded(modelID: id, isBatch: false)
        } catch let error where Self.isModelOperationCancellation(error) {
            await settleCancelledModelOperation(startedIn: startedIn)
            throw CancellationError()
        } catch {
            // A load that failed after `stop()` reset the engine publishes no
            // failure on it.
            guard !wasStopped(since: startedIn) else { throw error }
            // No silent Quality→Speed downgrade: a model load that fails
            // (including an 8-bit allocation failure on a memory-constrained
            // Mac) surfaces the real error. "Quality" always means the 8-bit
            // model — never a quietly-substituted Speed model.
            handle(error)
            await scheduleIdleUnloadAfterFailure()
            throw error
        }
    }

    public func unloadModel() async throws {
        let operationID = try await beginUserModelOperation(.explicitUnload)
        defer { finishModelOperation(id: operationID) }
        cancelIdleUnload()
        if let metal4Engine {
            await metal4Engine.unload()
            metal4PrimedClone = nil
            setMetal4IdleHibernated(false)
        } else {
            await runtime.unloadModel()
        }
        unloadEpoch &+= 1
        loadState = .idle
        clonePreparationState = .idle
        visibleErrorMessage = nil
    }

    public func hibernateModel(reason: String) async {
        guard let metal4Engine else {
            try? await unloadModel()
            return
        }
        let startedIn = stopGeneration
        closeAdmissionForCriticalMemoryRelief()
        await waitForModelOperationsToQuiesce()
        guard !wasStopped(since: startedIn) else {
            publishCriticalMemoryReliefCompletion()
            return
        }
        let didHibernate = await metal4Engine.hibernate()
        if !wasStopped(since: startedIn) {
            metal4PrimedClone = nil
            setMetal4IdleHibernated(didHibernate)
            clonePreparationState = .idle
        }
        publishCriticalMemoryReliefCompletion()
    }

    public func prepareAudio(_ request: AudioPreparationRequest) async throws -> AudioNormalizationResult {
        try await audioPreparationService.normalizeAudio(request)
    }

    public func ensureModelLoadedIfNeeded(id: String) async {
        // B-33 / BG-01: a proactive load honours the same gate as every other
        // proactive operation (closed in the background and at a bad band).
        guard allowsProactiveWarmOperations else { return }
        guard let operationID = beginProactiveModelOperation(.proactiveLoad) else { return }
        defer { finishModelOperation(id: operationID) }
        cancelIdleUnload()
        let startedIn = stopGeneration
        do {
            let shouldPublishStarting = loadState.currentModelID != id
            if shouldPublishStarting {
                loadState = .starting
            }
            applyMemoryPolicyIfKnown(modelID: id, isBatch: false)
            if metal4Engine != nil {
                _ = try await ensureMetal4ModelLoaded(
                    id: id,
                    capabilityProfile: loadCapabilityProfile(forModelID: id)
                )
            } else {
                _ = try await runtime.loadModel(
                    id: id,
                    capabilityProfile: loadCapabilityProfile(forModelID: id)
                )
            }
            // `stop()` reset the engine while the load was suspended: the
            // stopped engine must not show the model as loaded.
            guard !wasStopped(since: startedIn) else { return }
            loadState = .loaded(modelID: id)
            await reconcilePrimedClonePreparationWithRuntime()
            guard !wasStopped(since: startedIn) else { return }
            scheduleIdleUnloadIfNeeded(modelID: id, isBatch: false)
        } catch let error where Self.isModelOperationCancellation(error) {
            await settleCancelledModelOperation(startedIn: startedIn)
        } catch {
            guard !wasStopped(since: startedIn) else { return }
            handle(error)
            await reconcilePrimedClonePreparationWithRuntime()
            await scheduleIdleUnloadAfterFailure()
        }
    }

    public func prewarmModelIfNeeded(for request: GenerationRequest) async {
        guard allowsProactiveWarmOperations else { return }
        guard case .supported = supportDecision(for: request) else { return }
        guard let operationID = beginProactiveModelOperation(.proactivePrewarm) else { return }
        defer { finishModelOperation(id: operationID) }
        cancelIdleUnload()
        let startedIn = stopGeneration
        do {
            try ensureInitialized()
            let previousLoadState = loadState
            let shouldPublishStarting = previousLoadState.currentModelID != request.modelID
            if shouldPublishStarting {
                loadState = .starting
            }
            if metal4Engine != nil {
                _ = try await ensureMetal4ModelLoaded(
                    id: request.modelID,
                    capabilityProfile: loadCapabilityProfile(forModelID: request.modelID)
                )
            } else {
                _ = try await runtime.prepareInteractiveReadiness(for: request)
            }
            // `stop()` reset the engine while the warm was suspended: the
            // stopped engine must not show the model as loaded.
            guard !wasStopped(since: startedIn) else { return }
            loadState = .loaded(modelID: request.modelID)
            visibleErrorMessage = nil
            await reconcilePrimedClonePreparationWithRuntime()
            guard !wasStopped(since: startedIn) else { return }
            scheduleIdleUnloadIfNeeded(modelID: request.modelID, mode: request.mode, isBatch: false)
        } catch let error where Self.isModelOperationCancellation(error) {
            await settleCancelledModelOperation(startedIn: startedIn)
        } catch {
            guard !wasStopped(since: startedIn) else { return }
            handle(error)
            await scheduleIdleUnloadAfterFailure()
        }
    }

    @discardableResult
    public func prefetchInteractiveReadinessIfNeeded(
        for request: GenerationRequest
    ) async -> InteractivePrefetchDiagnostics? {
        await prefetchInteractiveReadinessIfNeeded(for: request, customPrewarmDepth: nil)
    }

    @discardableResult
    public func prefetchInteractiveReadinessIfNeeded(
        for request: GenerationRequest,
        customPrewarmDepth: String?
    ) async -> InteractivePrefetchDiagnostics? {
        guard allowsProactiveWarmOperations else { return nil }
        guard case .supported = supportDecision(for: request) else { return nil }
        guard let operationID = beginProactiveModelOperation(.proactivePrewarm) else { return nil }
        defer { finishModelOperation(id: operationID) }
        cancelIdleUnload()
        let startedIn = stopGeneration
        do {
            try ensureInitialized()
            let previousLoadState = loadState
            let shouldPublishStarting = previousLoadState.currentModelID != request.modelID
            if shouldPublishStarting {
                loadState = .starting
            }
            let diagnostics: InteractivePrefetchDiagnostics?
            if metal4Engine != nil {
                let prefetchStart = ContinuousClock.now
                let loadOutcome = try await ensureMetal4ModelLoaded(
                    id: request.modelID,
                    capabilityProfile: loadCapabilityProfile(forModelID: request.modelID)
                )
                let elapsed = prefetchStart.duration(to: .now)
                let elapsedMS = max(
                    0,
                    Int(
                        (Double(elapsed.components.seconds) * 1_000.0
                            + Double(elapsed.components.attoseconds) / 1e15).rounded()
                    )
                )
                diagnostics = InteractivePrefetchDiagnostics(
                    timingsMS: ["metal4_model_load_ms": elapsedMS],
                    booleanFlags: [
                        "metal4_native_backend": true,
                        "cold_load": loadOutcome.didColdLoad,
                    ],
                    requestKey: "metal4|\(request.modelID)|\(request.mode.rawValue)",
                    preparation: .metal4Loaded(requested: .dedicatedPrewarm)
                )
            } else {
                diagnostics = try await runtime.prepareInteractiveReadiness(
                    for: request,
                    customPrewarmDepth: customPrewarmDepth
                )
            }
            // `stop()` reset the engine while the warm was suspended: the
            // stopped engine must not show the model as loaded.
            guard !wasStopped(since: startedIn) else { return nil }
            loadState = .loaded(modelID: request.modelID)
            visibleErrorMessage = nil
            await reconcilePrimedClonePreparationWithRuntime()
            guard !wasStopped(since: startedIn) else { return diagnostics }
            scheduleIdleUnloadIfNeeded(modelID: request.modelID, mode: request.mode, isBatch: false)
            return diagnostics
        } catch {
            // Background prefetch should not interrupt the active UI with an
            // eager surfaced error. The regular generate path will still
            // report actionable failures if the model cannot be used.
            // A warm that ended early (its intent changed, or it failed)
            // settles through the runtime like a cancelled load: weights it or
            // an earlier load left resident publish `.loaded` and get back the
            // idle unload this warm cancelled, so they never sit without one
            // (AUD-10). A failure published meanwhile keeps its resident
            // weights' idle unload (PA-32); any other state this warm did not
            // publish (`stop()` reset it meanwhile) is left alone.
            guard !wasStopped(since: startedIn) else { return nil }
            switch loadState {
            case .starting, .loaded:
                await settleCancelledModelOperation(startedIn: startedIn)
            case .failed:
                await scheduleIdleUnloadAfterFailure()
            case .idle, .running:
                break
            }
            return nil
        }
    }

    public func ensureCloneReferencePrimed(modelID: String, reference: CloneReference) async throws {
        guard allowsProactiveWarmOperations else { return }
        try ensureInitialized()
        guard let operationID = beginProactiveModelOperation(.clonePriming) else { return }
        defer { finishModelOperation(id: operationID) }
        let startedIn = stopGeneration
        cancelIdleUnload()

        let requestedTranscript = NativePreparedCloneConditioningCache.normalizedTranscript(
            reference.transcript
        )
        let uiIdentityKey = GenerationSemantics.cloneReferenceIdentityKey(
            modelID: modelID,
            refAudio: reference.audioPath,
            refText: requestedTranscript,
            storedTranscriptBypassed: reference.bypassesStoredTranscript
        )
        clonePreparationState = ClonePreparationState(
            phase: .preparing,
            identityKey: uiIdentityKey
        )
        loadState = .running(
            modelID: modelID,
            label: EngineActivityLabels.preparingVoiceReference,
            fraction: nil
        )

        do {
            let resolvedIdentityKey: String
            if let metal4Engine {
                guard let admission = activeModelOperation?.admission else { throw CancellationError() }
                try await Metal4GenerationBridge.validateOneOffCloneReferenceIfNeeded(reference)
                try admission.check()
                _ = try await ensureMetal4ModelLoaded(id: modelID, capabilityProfile: .cloneOnly)
                try admission.check()
                guard let appSupportDirectoryURL else {
                    throw MLXTTSEngineError.notInitialized
                }
                let primed = try await Metal4GenerationBridge.primeCloneReference(
                    modelID: modelID,
                    reference: reference,
                    actor: metal4Engine,
                    audioPreparationService: audioPreparationService,
                    normalizedCloneReferenceDirectory: Self.normalizedCloneReferenceDirectory(in: appSupportDirectoryURL),
                    voicesDirectory: voicesDirectory,
                    parityOptions: Metal4GenerationBridge.ReferenceParityOptions.resolved(),
                    skipOneOffValidation: true,
                    admission: admission
                )
                try admission.check()
                metal4PrimedClone = primed
                resolvedIdentityKey = primed.uiIdentityKey
            } else {
                let result = try await runtime.primeCloneReference(
                    modelID: modelID,
                    reference: reference
                )
                resolvedIdentityKey = result.uiIdentityKey
            }
            // A prime that outlived `stop()` publishes nothing on the stopped engine.
            guard !wasStopped(since: startedIn) else { throw CancellationError() }
            clonePreparationState = ClonePreparationState(
                phase: .primed,
                identityKey: resolvedIdentityKey
            )
            loadState = .loaded(modelID: modelID)
            visibleErrorMessage = nil
            if metal4Engine != nil {
                await reconcilePrimedClonePreparationWithRuntime()
                guard !wasStopped(since: startedIn) else { throw CancellationError() }
            }
            scheduleIdleUnloadIfNeeded(modelID: modelID, mode: .clone, isBatch: false)
        } catch let error where Self.isModelOperationCancellation(error) {
            // A raw cancellation, or one the runtime wrapped (a model load
            // inside priming that an unload superseded), is not a failure.
            // It settles through the runtime like a cancelled load: whatever
            // model is still resident publishes `.loaded` and gets back the
            // idle unload this prime cancelled (AUD-10).
            await unloadAfterCapturedRuntimeFailureIfNeeded(error)
            if !wasStopped(since: startedIn) {
                clonePreparationState = .idle
            }
            await settleCancelledModelOperation(startedIn: startedIn)
            throw CancellationError()
        } catch let error where Self.isCloneReferenceRejection(error) {
            // The reference was refused before any model was loaded (too long
            // or silent). That is a fact about the clip, shown where the clip
            // is chosen, not an engine failure: the engine's state returns to
            // what it was, as after a cancelled prime, so later warms are not
            // refused and the resident model keeps its idle unload (a failed
            // preparation published beside a loaded model would hold the
            // weights: `idleUnloadAllowed`).
            if !wasStopped(since: startedIn) {
                clonePreparationState = .idle
            }
            await settleCancelledModelOperation(startedIn: startedIn)
            throw error
        } catch {
            // A captured MLX failure gets product copy, and the model it may
            // have left half-evaluated is unloaded under the priming lease.
            // The unload resets clone preparation, so the failed state is set
            // after it.
            let surfacedError = NativeRuntimeError.mappingCapturedRuntimeFailure(
                error,
                stage: .clonePreparation,
                audioPublished: false
            )
            await unloadAfterCapturedRuntimeFailureIfNeeded(error)
            guard !wasStopped(since: startedIn) else { throw surfacedError }
            clonePreparationState = ClonePreparationState(
                phase: .failed,
                identityKey: uiIdentityKey,
                message: presentedDescription(of: surfacedError)
            )
            handle(surfacedError)
            await scheduleIdleUnloadAfterFailure()
            throw surfacedError
        }
    }

    public func cancelClonePreparationIfNeeded() async {
        if activeModelOperation?.kind == .clonePriming {
            activeModelOperation?.admission?.cancel()
        }
        let operationID = activeModelOperation?.id
        await runtime.cancelClonePreparation()
        guard activeModelOperation?.id == operationID else { return }
        metal4PrimedClone = nil
        clonePreparationState = .idle
        if activeModelOperation?.kind == .clonePriming,
           case .running(let modelID, _, _) = loadState {
            loadState = modelID.map { .loaded(modelID: $0) } ?? .idle
        }
    }

    /// BG-01: iOS refuses GPU work from the background, and Apple directs apps
    /// to stop submitting it when they deactivate. Stops the commit-time prompt
    /// prebuilds and a proactive clone prime; each settles its own published
    /// state at its next cancellation point, so nothing here rewrites a running
    /// take's state. The admission check also runs on the Metal executor.
    public func cancelProactiveModelWork() async {
        activeModelOperation?.admission?.cancel()
        clonePromptPrebuilds.cancelAll()
        await runtime.cancelClonePreparation()
    }

    public func generate(_ request: GenerationRequest) async throws -> GenerationResult {
        let request = request.generationID == nil ? request.withGenerationID(UUID()) : request
        let deliveryGenerationID = request.generationID!
        eventRouter.beginGeneration(deliveryGenerationID)
        let cancellationIngress = GenerationCancellationIngress()
        let gate = GenerationTaskStartGate()
        let task = Task { @MainActor [self] in
            await gate.wait()
            try Task.checkCancellation()
            // The internal benchmark seed policy (audit #29) returns the request
            // unchanged unless its registered knob is set under internal
            // diagnostics. It runs only once the generation is registered, so a
            // rejected generate never consumes a scheduled cell.
            return try await performGenerate(
                BenchSeedPolicy.applying(to: request),
                cancellationIngress: cancellationIngress
            )
        }
        let registration: ActiveGenerationCoordinator.Registration
        do {
            registration = try await activeGenerationCoordinator.register(
                cancel: { reason in
                    cancellationIngress.request(reason)
                    task.cancel()
                },
                waitForTermination: { @concurrent in _ = await task.result }
            )
        } catch {
            task.cancel()
            await gate.open()
            _ = await task.result
            let terminal = GenerationEvent.failed(error.localizedDescription)
            await yieldEvent(terminal, generationID: deliveryGenerationID)
            let delivery = eventRouter.snapshot(for: deliveryGenerationID)
            await recordEventDeliveryLossIfNeeded(delivery, request: request)
            _ = eventRouter.snapshot(for: deliveryGenerationID, consuming: true)
            throw error
        }
        await gate.open()
        if Task.isCancelled {
            task.cancel()
        }
        do {
            let result = try await withTaskCancellationHandler(
                operation: { try await task.value },
                onCancel: {
                    cancellationIngress.request(.user)
                    task.cancel()
                }
            )
            await activeGenerationCoordinator.finish(registration)
            _ = eventRouter.snapshot(for: deliveryGenerationID, consuming: true)
            return result
        } catch {
            let coordinatorCancellationReason = await activeGenerationCoordinator.finish(registration)
            let cancellationReason = cancellationIngress.reason ?? coordinatorCancellationReason
            var delivery = eventRouter.snapshot(for: deliveryGenerationID)
            if delivery.terminalYielded == 0 {
                let terminal: GenerationEvent
                if NativeGenerationTerminalClassifier.reason(for: error) == .cancelled {
                    terminal = .cancelled(
                        GenerationCancellationSummary(
                            generationID: deliveryGenerationID,
                            reason: cancellationReason ?? .user
                        )
                    )
                } else {
                    terminal = .failed(error.localizedDescription)
                }
                await yieldEvent(terminal, generationID: deliveryGenerationID)
                delivery = eventRouter.snapshot(for: deliveryGenerationID)
                await recordEventDeliveryLossIfNeeded(delivery, request: request)
            }
            _ = eventRouter.snapshot(for: deliveryGenerationID, consuming: true)
            throw error
        }
    }

    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
    public func replayStartupReliabilityCodecTrace(
        request: GenerationRequest,
        frames: [[Int32]],
        incrementalRanges: [StartupReliabilityCodecFrameRange]
    ) async throws -> StartupReliabilityCodecReplayResult {
        try ensureInitialized()
        guard TelemetryGate.resolvedEnabled, request.captureCodecTrace == true else {
            throw MLXTTSEngineError.unsupportedRequest(
                "Codec replay is available only to gated startup-reliability diagnostics."
            )
        }
        let operationID = try await beginUserModelOperation(.diagnosticCodecReplay)
        defer { finishModelOperation(id: operationID) }
        cancelIdleUnload()
        let wasLoaded = loadState == .loaded(modelID: request.modelID)
        do {
            let replay: StartupReliabilityCodecReplayResult
            if let metal4Engine {
                let capabilityProfile = loadCapabilityProfile(forModelID: request.modelID)
                _ = try await ensureMetal4ModelLoaded(
                    id: request.modelID,
                    capabilityProfile: capabilityProfile
                )
                replay = try await metal4Engine.replayCodecTrace(
                    frames: frames,
                    incrementalRanges: incrementalRanges
                )
            } else {
                replay = try await runtime.replayStartupReliabilityCodecTrace(
                    request: request,
                    frames: frames,
                    incrementalRanges: incrementalRanges
                )
            }
            loadState = .loaded(modelID: request.modelID)
            // A replay that loaded its model dropped any primed clone reference,
            // as loadModel does; a stale state would keep idle unload refused.
            if !wasLoaded { clonePreparationState = .idle }
            scheduleIdleUnloadIfNeeded(modelID: request.modelID, mode: request.mode, isBatch: false)
            return replay
        } catch {
            await unloadAfterCapturedRuntimeFailureIfNeeded(error)
            await settleCancelledModelOperation()
            if Self.isModelOperationCancellation(error) { throw CancellationError() }
            throw error
        }
    }

    /// Diagnostics-only codec round trip (audio QC population N2): mono 24 kHz
    /// PCM through `modelID`'s speech tokenizer, encoded as the clone path
    /// encodes a reference and decoded on the production non-streaming
    /// schedule. Only internal-diagnostics builds with `QWENVOICE_DEBUG` serve
    /// it, and only a model with a speech-tokenizer encoder (Base).
    public func codecRoundTrip(
        modelID: String,
        samples: [Float]
    ) async throws -> DiagnosticCodecRoundTripResult {
        try ensureInitialized()
        guard RuntimeDebugGate.isEnabled() else {
            throw MLXTTSEngineError.unsupportedRequest(
                "The codec round trip is available only to gated internal diagnostics."
            )
        }
        let operationID = try await beginUserModelOperation(.diagnosticCodecRoundTrip)
        defer { finishModelOperation(id: operationID) }
        cancelIdleUnload()
        do {
            let result: DiagnosticCodecRoundTripResult
            if let metal4Engine {
                let loadResult = try await ensureMetal4ModelLoaded(
                    id: modelID,
                    capabilityProfile: .cloneOnly
                )
                let parity = Metal4GenerationBridge.ReferenceParityOptions.resolved()
                let roundTrip = try await metal4Engine.codecRoundTrip(
                    samples: samples,
                    trailingSilenceSamples: parity.referenceTrailingSilenceSamples
                )
                result = DiagnosticCodecRoundTripResult(
                    codes: roundTrip.codes,
                    audio: roundTrip.audio,
                    sampleRate: roundTrip.sampleRate,
                    didLoadModel: loadResult.didColdLoad
                )
            } else {
                result = try await runtime.codecRoundTrip(modelID: modelID, samples: samples)
            }
            loadState = .loaded(modelID: modelID)
            // Loading the model dropped any primed clone reference, as loadModel
            // does; a stale state would keep idle unload refused.
            if result.didLoadModel { clonePreparationState = .idle }
            scheduleIdleUnloadIfNeeded(modelID: modelID, mode: .clone, isBatch: false)
            return result
        } catch {
            // A diagnostic publishes no visible error. A captured runtime failure
            // unloads the model it may have left half-evaluated; otherwise the
            // model stays resident and gets back the idle unload this
            // operation cancelled, as a cancelled warm or prime does (AUD-10).
            await unloadAfterCapturedRuntimeFailureIfNeeded(error)
            await settleCancelledModelOperation()
            if Self.isModelOperationCancellation(error) { throw CancellationError() }
            throw error
        }
    }

    public func startupReliabilityRuntimeOwnershipSnapshot()
        async -> StartupReliabilityRuntimeOwnershipSnapshot {
        StartupReliabilityRuntimeOwnershipSnapshot(
            modelOperationInFlight: activeModelOperation != nil,
            generationReservationInFlight: await activeGenerationCoordinator.hasActiveGeneration
        )
    }
    #endif

    private func performGenerate(
        _ request: GenerationRequest,
        cancellationIngress: GenerationCancellationIngress
    ) async throws -> GenerationResult {
        let operationID = try await beginUserModelOperation(.generation)
        defer { finishModelOperation(id: operationID) }
        return try await generate(
            request,
            cancellationIngress: cancellationIngress
        )
    }

    public func cancelActiveGeneration(reason: GenerationCancellationReason) async throws {
        await activeGenerationCoordinator.cancelCurrent(reason: reason)
    }

    private func generate(
        _ request: GenerationRequest,
        cancellationIngress: GenerationCancellationIngress
    ) async throws -> GenerationResult {
        try ensureInitialized()
        do {
            try GenerationSemantics.validateOutputOwnership(for: request)
            try GenerationSemantics.validateDeliveryInstructionIdentity(for: request)
        } catch {
            throw MLXTTSEngineError.unsupportedRequest(error.localizedDescription)
        }
        let startedIn = stopGeneration
        cancelIdleUnload()
        let decision = supportDecision(for: request)
        guard case .supported = decision else {
            throw MLXTTSEngineError.unsupportedRequest(
                decision.unsupportedReason
                    ?? "The requested generation path is not supported by the native MLX engine."
            )
        }

        let deliveryGenerationID = request.generationID ?? UUID()
        let operationGeneration = nextOperationGeneration
        nextOperationGeneration &+= 1
        // One logical request owns one immutable random state, including the
        // existing allocation-recovery attempt. Resolving again after unload
        // would silently change an unpinned seed while claiming to retry the
        // same take.
        let samplingConfiguration = Qwen3TalkerSamplingOverride.samplingConfiguration(for: request)
        let initialWarmState: EngineWarmState = loadState.currentModelID == request.modelID
            ? .warm
            : .cold
        eventRouter.beginGeneration(deliveryGenerationID)

        do {
            let result = try await runGenerationAttempt(
                request,
                telemetryTerminalPolicy: .deferRetryableAllocationFailure,
                cancellationIngress: cancellationIngress,
                retryAttempt: 0,
                operationGeneration: operationGeneration,
                samplingConfiguration: samplingConfiguration
            )
            guard !wasStopped(since: startedIn) else { throw CancellationError() }
            loadState = .loaded(modelID: request.modelID)
            visibleErrorMessage = nil
            // A take that loaded its model dropped a reference primed for
            // another one (U18).
            await reconcilePrimedClonePreparationWithRuntime()
            guard !wasStopped(since: startedIn) else { throw CancellationError() }
            let delivery = eventRouter.snapshot(for: deliveryGenerationID)
            await recordEventDeliveryLossIfNeeded(delivery, request: request)
            let deliveryAnnotated = Self.annotatingEventDelivery(result, delivery: delivery)
            let annotated = Self.annotatingAllocationRetry(
                deliveryAnnotated,
                streamingUsed: request.shouldStream,
                attempted: false,
                succeeded: false,
                cleanupMS: nil
            )
            scheduleIdleUnloadIfNeeded(
                modelID: request.modelID,
                mode: request.mode,
                isBatch: request.batchTotal != nil
            )
            return annotated
        } catch {
            // A user-initiated cancel is not an error. Reset state fully (the
            // engine must never stay stranded in .running — see the engine
            // invariants) but surface NO error: no visibleErrorMessage, no
            // .failed event, so the sidebar never flashes "Error" after the
            // user pressed Cancel. Mirrors the clone-preparation catch above.
            // Cancellation is checked before the allocation retry, so a
            // cancelled take is never re-run.
            if Self.isCancelledGenerationTerminal(
                error,
                cancellationReason: cancellationIngress.reason,
                isTaskCancelled: Task.isCancelled
            ) {
                await settleCancelledGeneration(
                    error: error,
                    request: request,
                    cancellationIngress: cancellationIngress,
                    deliveryGenerationID: deliveryGenerationID,
                    startedIn: startedIn
                )
                throw CancellationError()
            }
            if NativeGenerationTerminalClassifier.isRetryableAllocationFailure(error) {
                // Public engine telemetry deliberately keeps one terminal row per
                // generation. Preserve the deferred first attempt in the bounded
                // local journal so diagnostic runs can still prove exact 0 -> 1
                // allocation-recovery accounting without changing that contract.
                GenerationFailureDiagnosticLogger.shared.log(
                    surfacedMessage: "The native runtime is preparing one allocation retry.",
                    stage: NativeRuntimeStage.streamStartup.description,
                    underlyingError: error,
                    request: request,
                    receipt: Self.failureReceipt(
                        request: request,
                        generationID: deliveryGenerationID,
                        effectiveSeed: samplingConfiguration.effectiveSeed,
                        warmState: initialWarmState,
                        retryAttempt: 0,
                        operationGeneration: operationGeneration
                    ),
                    appSupportDirectory: diagnosticAppSupportBox.url
                )
                if wasStopped(since: startedIn) {
                    await settleCancelledGeneration(
                        error: CancellationError(),
                        request: request,
                        cancellationIngress: cancellationIngress,
                        deliveryGenerationID: deliveryGenerationID,
                        startedIn: startedIn
                    )
                    throw CancellationError()
                }
                let cleanupStartedAt = ContinuousClock.now
                allocatorControl.clearCache()
                if let metal4Engine {
                    await metal4Engine.unload()
                    metal4PrimedClone = nil
                    setMetal4IdleHibernated(false)
                } else {
                    await runtime.unloadModel(forMemoryRelief: true)
                }
                unloadEpoch &+= 1
                if wasStopped(since: startedIn) {
                    await settleCancelledGeneration(
                        error: CancellationError(),
                        request: request,
                        cancellationIngress: cancellationIngress,
                        deliveryGenerationID: deliveryGenerationID,
                        startedIn: startedIn
                    )
                    throw CancellationError()
                }
                let cleanupMS = cleanupStartedAt.elapsedMilliseconds
                do {
                    let retryResult = try await runGenerationAttempt(
                        request,
                        telemetryTerminalPolicy: .publish,
                        cancellationIngress: cancellationIngress,
                        retryAttempt: 1,
                        operationGeneration: operationGeneration,
                        samplingConfiguration: samplingConfiguration
                    )
                    guard !wasStopped(since: startedIn) else { throw CancellationError() }
                    loadState = .loaded(modelID: request.modelID)
                    visibleErrorMessage = nil
                    // The retry's cleanup unloaded, which dropped any prime (U18).
                    await reconcilePrimedClonePreparationWithRuntime()
                    guard !wasStopped(since: startedIn) else { throw CancellationError() }
                    let delivery = eventRouter.snapshot(for: deliveryGenerationID)
                    await recordEventDeliveryLossIfNeeded(delivery, request: request)
                    let deliveryAnnotated = Self.annotatingEventDelivery(retryResult, delivery: delivery)
                    let annotated = Self.annotatingAllocationRetry(
                        deliveryAnnotated,
                        streamingUsed: request.shouldStream,
                        attempted: true,
                        succeeded: true,
                        cleanupMS: cleanupMS
                    )
                    scheduleIdleUnloadIfNeeded(
                        modelID: request.modelID,
                        mode: request.mode,
                        isBatch: request.batchTotal != nil
                    )
                    return annotated
                } catch {
                    if Self.isCancelledGenerationTerminal(
                        error,
                        cancellationReason: cancellationIngress.reason,
                        isTaskCancelled: Task.isCancelled
                    ) {
                        await settleCancelledGeneration(
                            error: error,
                            request: request,
                            cancellationIngress: cancellationIngress,
                            deliveryGenerationID: deliveryGenerationID,
                            startedIn: startedIn
                        )
                        throw CancellationError()
                    }
                    let unloadedAfterRetry = await unloadAfterCapturedRuntimeFailureIfNeeded(error)
                    let surfacedError = Self.surfacedGenerationError(
                        error,
                        allocationRetryAttempted: true
                    )
                    GenerationFailureDiagnosticLogger.shared.log(
                        surfacedMessage: surfacedError.localizedDescription,
                        stage: surfacedError.stage.description,
                        underlyingError: error,
                        request: request,
                        receipt: Self.failureReceipt(
                            request: request,
                            generationID: deliveryGenerationID,
                            effectiveSeed: samplingConfiguration.effectiveSeed,
                            warmState: .cold,
                            retryAttempt: 1,
                            operationGeneration: operationGeneration
                        ),
                        appSupportDirectory: diagnosticAppSupportBox.url
                    )
                    await handleGenerationFailure(
                        surfacedError,
                        request: request,
                        unloaded: unloadedAfterRetry,
                        startedIn: startedIn
                    )
                    let failureEvent = GenerationEvent.failed(surfacedError.localizedDescription)
                    await yieldEvent(failureEvent, generationID: deliveryGenerationID)
                    if !wasStopped(since: startedIn) {
                        latestEvent = failureEvent
                    }
                    let delivery = eventRouter.snapshot(for: deliveryGenerationID)
                    await recordEventDeliveryLossIfNeeded(delivery, request: request)
                    if !wasStopped(since: startedIn) {
                        await scheduleIdleUnloadAfterFailure()
                    }
                    throw surfacedError
                }
            }
            let unloadedAfterFailure = await unloadAfterCapturedRuntimeFailureIfNeeded(error)
            let surfacedError = Self.surfacedGenerationError(
                error,
                allocationRetryAttempted: false
            )
            GenerationFailureDiagnosticLogger.shared.log(
                surfacedMessage: surfacedError.localizedDescription,
                stage: surfacedError.stage.description,
                underlyingError: error,
                request: request,
                receipt: Self.failureReceipt(
                    request: request,
                    generationID: deliveryGenerationID,
                    effectiveSeed: samplingConfiguration.effectiveSeed,
                    warmState: initialWarmState,
                    retryAttempt: 0,
                    operationGeneration: operationGeneration
                ),
                appSupportDirectory: diagnosticAppSupportBox.url
            )
            await handleGenerationFailure(
                surfacedError,
                request: request,
                unloaded: unloadedAfterFailure,
                startedIn: startedIn
            )
            let failureEvent = GenerationEvent.failed(surfacedError.localizedDescription)
            await yieldEvent(failureEvent, generationID: deliveryGenerationID)
            if !wasStopped(since: startedIn) {
                latestEvent = failureEvent
            }
            let delivery = eventRouter.snapshot(for: deliveryGenerationID)
            await recordEventDeliveryLossIfNeeded(delivery, request: request)
            if !wasStopped(since: startedIn) {
                await scheduleIdleUnloadAfterFailure()
            }
            throw surfacedError
        }
    }

    /// Article 50 marking context for a generation: the catalog-delivered
    /// marking weights live inside the request's installed model directory
    /// (a required uniform artifact file, so the active model's folder always
    /// carries them once delivery completes).
    private func markingConfiguration(for request: GenerationRequest) -> AudioMarkingConfiguration? {
        guard let descriptor = modelAssetStore.descriptor(id: request.modelID) else {
            return nil
        }
        return AudioMarkingConfiguration.resolve(
            modelDirectory: modelAssetStore.localRoot(for: descriptor),
            modelID: request.modelID,
            mode: request.mode.rawValue
        )
    }

    nonisolated static func attemptWarmState(
        loadState: EngineLoadState, modelID: String, retryAttempt: Int
    ) -> EngineWarmState {
        // The allocation retry unloads the engine while the UI remains running.
        retryAttempt == 0 && loadState.currentModelID == modelID ? .warm : .cold
    }

    private func runGenerationAttempt(
        _ request: GenerationRequest,
        telemetryTerminalPolicy: NativeTelemetryTerminalPolicy,
        cancellationIngress: GenerationCancellationIngress,
        retryAttempt: Int,
        operationGeneration: UInt64,
        samplingConfiguration: VocelloQwen3SamplingConfiguration
    ) async throws -> GenerationResult {
        // The per-generation stage recorder is created inside `prepareGeneration`
        // (started before model load) and returned in `prepared` so the session's
        // memory sampler shares its start clock — see NativeEngineRuntime.
        let initialWarmState = Self.attemptWarmState(
            loadState: loadState, modelID: request.modelID, retryAttempt: retryAttempt
        )
        loadState = .running(
            modelID: request.modelID,
            label: request.engineActivityLabel,
            fraction: nil
        )

        if let metal4Engine {
            return try await runMetal4GenerationAttempt(
                request,
                actor: metal4Engine,
                initialWarmState: initialWarmState,
                telemetryTerminalPolicy: telemetryTerminalPolicy,
                cancellationIngress: cancellationIngress,
                retryAttempt: retryAttempt,
                operationGeneration: operationGeneration,
                samplingConfiguration: samplingConfiguration
            )
        }

        let prepared = try await runtime.prepareGeneration(
            for: request,
            telemetryTerminalPolicy: telemetryTerminalPolicy,
            retryAttempt: retryAttempt,
            operationGeneration: operationGeneration,
            fixedSamplingConfiguration: samplingConfiguration
        )
        let session = streamingSessionFactory(
            prepared.generationID,
            prepared.requestID,
            request,
            prepared.model,
            prepared.actorRequest,
            prepared.cloneHandle,
            cancellationIngress,
            streamSessionsDirectory,
            prepared.warmState,
            prepared.timingOverridesMS,
            prepared.booleanFlags,
            prepared.stringFlags,
            prepared.wasPrimed,
            prepared.telemetryRecorder,
            prepared.telemetrySampler,
            prepared.telemetryTerminalPolicy,
            prepared.loadCapabilityProfile,
            prepared.memoryPolicy,
            prepared.mlxMemorySnapshots,
            prepared.requestReceipt,
            markingConfiguration(for: request)
        )
        let deliveryGenerationID = request.generationID ?? prepared.generationID
        return try await session.run { @concurrent [weak self] event in
            // Yield to the generation-scoped stream BEFORE the @Published
            // slot. The stream is the chunk-delivery transport; the slot is
            // for snapshot consumers.
            await self?.yieldEvent(event, generationID: deliveryGenerationID)
            self?.latestEventCoalescer.push(event.withoutPreviewAudioPayload())
        }
    }

    nonisolated private static func failureReceipt(
        request: GenerationRequest,
        generationID: UUID,
        effectiveSeed: UInt64,
        warmState: EngineWarmState,
        retryAttempt: Int,
        operationGeneration: UInt64
    ) -> GenerationRequestReceipt {
        return GenerationRequestReceipt(
            request: request,
            generationID: generationID,
            effectiveSeed: effectiveSeed,
            warmState: warmState,
            predecessorIdentityDigest: BenchRunContext.telemetryNotes()[
                "startupPredecessorIdentityDigest"
            ],
            retryAttempt: retryAttempt,
            operationGeneration: operationGeneration
        )
    }

    /// Typed cancellation, raw or wrapped by the runtime: a model load that an
    /// unload superseded (the coordinator's load epoch) throws a raw
    /// `CancellationError` that `NativeEngineRuntime` wraps in a
    /// `NativeRuntimeError`, so a plain `is CancellationError` check misses it.
    nonisolated static func isModelOperationCancellation(_ error: Error) -> Bool {
        NativeGenerationTerminalClassifier.reason(for: error) == .cancelled
    }

    /// A model load, prewarm, warm prefetch or clone prime that ended
    /// cancelled is not a failure and surfaces no error: the unload that
    /// superseded it owns the outcome. The published state is re-derived from
    /// what the runtime still holds, and a model still resident gets back the
    /// idle unload the operation cancelled.
    ///
    /// `startedIn` is the `stopGeneration` the operation began in. Nothing is
    /// published when `stop()` reset the engine since then, or while this asks
    /// the runtime what it holds: the runtime may still report the model until
    /// the stop's own cleanup has unloaded it.
    private func settleCancelledModelOperation(startedIn: UInt64? = nil) async {
        let startedIn = startedIn ?? stopGeneration
        let residentModelID = await activeLoadedModelID()
        guard !wasStopped(since: startedIn) else { return }
        if let modelID = residentModelID {
            loadState = .loaded(modelID: modelID)
            await reconcilePrimedClonePreparationWithRuntime()
            guard !wasStopped(since: startedIn) else { return }
            scheduleIdleUnloadIfNeeded(modelID: modelID, isBatch: false)
        } else {
            loadState = .idle
            clonePreparationState = .idle
        }
    }

    /// Settles a cancelled generation attempt (initial or allocation-retry) by
    /// deriving `loadState` from what `runtime` actually holds (RB-03, matching
    /// `settleCancelledModelOperation`) rather than trusting `request.modelID`.
    /// When `stop()` ran since `startedIn`, published state and idle unload are
    /// left untouched while the `.cancelled` event still closes the transport.
    private func settleCancelledGeneration(
        error: Error,
        request: GenerationRequest,
        cancellationIngress: GenerationCancellationIngress,
        deliveryGenerationID: UUID,
        startedIn: UInt64
    ) async {
        // A runtime failure recorded while the take unwound unloads the model
        // before the terminal, as the failure path does, so the load state
        // never claims a model that is gone.
        let unloaded = await unloadAfterCapturedRuntimeFailureIfNeeded(error)
        let residentModelID: String? = unloaded ? nil : await activeLoadedModelID()
        if !wasStopped(since: startedIn) {
            if let residentModelID {
                loadState = .loaded(modelID: residentModelID)
                await reconcilePrimedClonePreparationWithRuntime()
            } else {
                loadState = .idle
                clonePreparationState = .idle
            }
        }
        // Preserve the UI's no-visible-error cancellation contract while still
        // closing the service-layer transport accumulator.
        let coordinatorReason = await activeGenerationCoordinator.currentCancellationReason
        let reason = cancellationIngress.reason ?? coordinatorReason ?? .user
        await yieldEvent(
            .cancelled(
                GenerationCancellationSummary(
                    generationID: request.generationID,
                    reason: reason
                )
            ),
            generationID: deliveryGenerationID
        )
        let delivery = eventRouter.snapshot(for: deliveryGenerationID)
        await recordEventDeliveryLossIfNeeded(delivery, request: request)
        if !wasStopped(since: startedIn) {
            rearmIdleUnloadAfterCancelledTake(request, residentModelID: residentModelID)
        }
    }

    /// A cancelled take is not a failure: the model it leaves resident keeps
    /// the idle unload the take cancelled, as a cancelled warm or prime does
    /// (AUD-10), instead of staying loaded until the next model operation.
    private func rearmIdleUnloadAfterCancelledTake(
        _ request: GenerationRequest,
        residentModelID: String?
    ) {
        guard let residentModelID else { return }
        if residentModelID == request.modelID {
            scheduleIdleUnloadIfNeeded(
                modelID: residentModelID,
                mode: request.mode,
                isBatch: request.batchTotal != nil
            )
        } else {
            scheduleIdleUnloadIfNeeded(modelID: residentModelID, isBatch: false)
        }
    }

    /// After MLX raised an error mid-generation the loaded model may hold
    /// half-evaluated state, so it is unloaded before the next admission, as a
    /// failed load or prewarm already is. The caller still holds the
    /// generation's model-operation lease and the runtime's generation lease
    /// was released by product finalization, exactly as for the allocation
    /// retry's cleanup. A take that ended cancelled surfaces no runtime
    /// failure, so the runtime actor's record of one on the loaded model is
    /// consulted as well.
    @discardableResult
    private func unloadAfterCapturedRuntimeFailureIfNeeded(_ error: Error, fatalBatchFault: Bool = false) async -> Bool {
        if let metal4Engine {
            guard fatalBatchFault || Self.requiresUnloadAfterFailure(error) || Self.isFatalMetal4Error(error) else {
                return false
            }
            await metal4Engine.unload()
            metal4PrimedClone = nil
            setMetal4IdleHibernated(false)
            unloadEpoch &+= 1
            clonePreparationState = .idle
            return true
        }
        let runtimeObservedFailure: Bool
        if Self.requiresUnloadAfterFailure(error) {
            runtimeObservedFailure = false
        } else {
            guard await runtime.requiresUnloadAfterRuntimeFailure() else { return false }
            runtimeObservedFailure = true
        }
        allocatorControl.clearCache()
        // Drop Mac Qwen3 runtime caches on any allocation failure (retryable or
        // post-publication non-retryable), and also when cancellation won over a
        // runtime failure recorded on the model actor (where `error` is
        // CancellationError and may mask an allocation failure).
        let forMemoryRelief = NativeGenerationTerminalClassifier.capturedRuntimeFailure(in: error) == .allocation
            || NativeGenerationTerminalClassifier.isRetryableAllocationFailure(error)
            || runtimeObservedFailure
        await runtime.unloadModel(forMemoryRelief: forMemoryRelief)
        unloadEpoch &+= 1
        clonePreparationState = .idle
        return true
    }

    /// Whether a generation failure left MLX state that must not be reused.
    nonisolated static func requiresUnloadAfterFailure(_ error: Error) -> Bool {
        NativeGenerationTerminalClassifier.capturedRuntimeFailure(in: error) != nil
    }

    /// Cancellation wins over every other terminal: a typed cancellation
    /// error, an accepted cancellation reason or a cancelled task ends the
    /// take `.cancelled`, never `.failed` and never retried, even when MLX
    /// recorded a failure while the take unwound.
    nonisolated static func isCancelledGenerationTerminal(
        _ error: Error,
        cancellationReason: GenerationCancellationReason?,
        isTaskCancelled: Bool
    ) -> Bool {
        NativeGenerationTerminalClassifier.reason(for: error) == .cancelled
            || cancellationReason != nil
            || isTaskCancelled
    }

    nonisolated static func surfacedGenerationError(
        _ error: Error,
        allocationRetryAttempted: Bool
    ) -> NativeRuntimeError {
        if let runtimeError = error as? NativeRuntimeError {
            return runtimeError
        }
        // U29: the model ended the take before any audio, which is not a
        // startup failure. The wrapped typed cause gives the interface its
        // reason (`noAudioProduced`) and the journal its code, and the English
        // text carries no internal error description.
        if case .noAudioProduced? = error as? VocelloQwen3GenerationOutputFailure {
            return NativeRuntimeError(
                stage: .streamGenerationEnded,
                message: "The model produced no audio for this script, so nothing was saved. Check that the script has words to speak, then retry.",
                underlying: error,
                diagnosticDetail: "end_before_first_audio_frame"
            )
        }
        // RF-73 / D2: a prompt-contract impersonation refusal is request validation,
        // never a runtime startup error. Preserving its message keeps CLI/journal
        // reporting accurate while its wrapped typed reason drives 10-language app copy.
        if case .disallowedVoiceImitation(let refusalMessage)? = error as? TTSEngineError {
            return NativeRuntimeError(
                stage: .requestValidation,
                message: refusalMessage,
                underlying: error
            )
        }
        if case .disallowedVoiceImitation(let refusalMessage)? = error as? Qwen3TTSRuntimeProfileError {
            return NativeRuntimeError(
                stage: .requestValidation,
                message: refusalMessage,
                underlying: error
            )
        }
        let message = allocationRetryAttempted
            ? "The native runtime could not start audio generation after one allocation retry."
            : "The native runtime could not start audio generation."
        return NativeRuntimeError.wrapping(
            error,
            stage: .streamStartup,
            message: message
        )
    }

    @discardableResult
    @concurrent nonisolated private func yieldEvent(
        _ event: GenerationEvent,
        generationID: UUID
    ) async -> Bool {
        await eventRouter.yield(event, for: generationID)
    }

    private func recordEventDeliveryLossIfNeeded(
        _ delivery: GenerationEventDeliverySnapshot,
        request: GenerationRequest
    ) async {
        guard delivery.droppedTotal > 0
            || delivery.terminatedYields > 0
            || (delivery.subscriberPresent && delivery.unobserved > 0)
            || !delivery.accountingIsExact
            || !delivery.terminalDeliveryComplete else { return }
        await Self.recordDiagnosticEvent(
            "generation_event_delivery_loss",
            details: [
                "generationID": request.generationID?.uuidString ?? "unscoped",
                "droppedChunks": String(delivery.droppedChunks),
                "droppedProgress": String(delivery.droppedProgress),
                "droppedTerminals": String(delivery.droppedTerminals),
                "terminatedYields": String(delivery.terminatedYields),
                "unobservedYields": String(delivery.unobserved),
                "terminalYielded": String(delivery.terminalYielded),
                "terminalEnqueued": String(delivery.terminalEnqueued),
                "accountingExact": String(delivery.accountingIsExact),
            ],
            appSupportDirectoryURL: diagnosticAppSupportBox.url
        )
    }

    private static func annotatingEventDelivery(
        _ result: GenerationResult,
        delivery: GenerationEventDeliverySnapshot
    ) -> GenerationResult {
        var booleans = result.diagnosticBooleanFlags
        booleans["eventDeliveryComplete"] = (!delivery.subscriberPresent
            || (delivery.droppedTotal == 0
                && delivery.terminatedYields == 0
                && delivery.unobserved == 0
                && delivery.terminalDeliveryComplete))
            && delivery.accountingIsExact
        booleans["eventDeliverySubscriberPresent"] = delivery.subscriberPresent
        booleans["eventDeliveryAccountingExact"] = delivery.accountingIsExact
        var strings = result.diagnosticStringFlags
        strings["eventDeliveryYieldedCount"] = String(delivery.yielded)
        strings["eventDeliveryAcceptedCount"] = String(delivery.accepted)
        strings["eventDeliveryUnobservedCount"] = String(delivery.unobserved)
        strings["eventDeliveryDroppedChunkCount"] = String(delivery.droppedChunks)
        strings["eventDeliveryDroppedProgressCount"] = String(delivery.droppedProgress)
        strings["eventDeliveryDroppedTerminalCount"] = String(delivery.droppedTerminals)
        strings["eventDeliveryTerminatedYieldCount"] = String(delivery.terminatedYields)
        strings["eventDeliveryTerminalYieldedCount"] = String(delivery.terminalYielded)
        strings["eventDeliveryTerminalEnqueuedCount"] = String(delivery.terminalEnqueued)
        strings["eventDeliveryMinimumRemainingCapacity"] = delivery.minimumRemainingCapacity
            .map(String.init) ?? "unknown"
        return GenerationResult(
            audioPath: result.audioPath,
            durationSeconds: result.durationSeconds,
            streamSessionDirectory: result.streamSessionDirectory,
            usedStreaming: result.usedStreaming,
            finishReason: result.finishReason,
            diagnosticTimingsMS: result.diagnosticTimingsMS,
            diagnosticBooleanFlags: booleans,
            diagnosticStringFlags: strings,
            telemetrySummary: result.telemetrySummary,
            audioQC: result.audioQC,
            completionReceipt: result.completionReceipt
        )
    }

    static func annotatingAllocationRetry(
        _ result: GenerationResult,
        streamingUsed: Bool,
        attempted: Bool,
        succeeded: Bool,
        cleanupMS: Int?
    ) -> GenerationResult {
        var booleans = result.diagnosticBooleanFlags
        booleans["allocationRetryAttempted"] = attempted
        booleans["allocationRetrySucceeded"] = attempted && succeeded
        booleans["allocationRetryStreamingUsed"] = streamingUsed
        var timings = result.diagnosticTimingsMS
        if let cleanupMS {
            timings["allocationRetryCleanupMS"] = cleanupMS
        }
        return GenerationResult(
            audioPath: result.audioPath,
            durationSeconds: result.durationSeconds,
            streamSessionDirectory: result.streamSessionDirectory,
            usedStreaming: result.usedStreaming,
            finishReason: result.finishReason,
            diagnosticTimingsMS: timings,
            diagnosticBooleanFlags: booleans,
            diagnosticStringFlags: result.diagnosticStringFlags,
            telemetrySummary: result.telemetrySummary,
            audioQC: result.audioQC,
            completionReceipt: result.completionReceipt
        )
    }

    public func listPreparedVoices() async throws -> [PreparedVoice] {
        try ensureInitialized()
        let repository = try requirePreparedVoiceRepository()
        let records: [PreparedVoiceStorageRecord]
        do {
            records = try await repository.list()
            clearSavedVoiceStoreStartupIssue(after: repository)
        } catch {
            throw Self.preparedVoiceEngineError(error)
        }
        // CORE-16: each voice's quality warnings open its audio file; that runs
        // off the main actor, not once per saved voice on it.
        return await SavedVoiceAudioReads.preparedVoices(from: records)
    }

    /// Reads saved voices directly from `appSupportDirectory` without booting an
    /// engine or acquiring a host engine lease (R321-05 / M-7). Retries briefly
    /// if another Vocello process holds `.voice-store.lock` for a moment.
    @concurrent
    public nonisolated static func readPreparedVoices(
        in appSupportDirectory: URL,
        maxBusyAttempts: Int = 5,
        busyRetryDelay: Duration = .milliseconds(50)
    ) async throws -> [PreparedVoice] {
        let fileManager = FileManager.default
        let voicesDirectory = appSupportDirectory.appendingPathComponent("voices", isDirectory: true)
        let transactionsDirectory = appSupportDirectory.appendingPathComponent("voice-transactions", isDirectory: true)
        let hasStore = fileManager.fileExists(atPath: voicesDirectory.path)
            || fileManager.fileExists(atPath: transactionsDirectory.path)
        guard hasStore else { return [] }
        let repository = PreparedVoiceRepository(
            appSupportDirectory: appSupportDirectory,
            supportedAudioExtensions: Self.supportedSavedVoiceAudioExtensions
        )
        let attempts = max(1, maxBusyAttempts)
        var lastError: (any Error)?
        for attempt in 1 ... attempts {
            try Task.checkCancellation()
            do {
                let records = try await repository.listReadOnly()
                return await SavedVoiceAudioReads.preparedVoices(from: records)
            } catch let error as PreparedVoiceRepositoryError where error == .storeBusy && attempt < attempts {
                lastError = error
                try await Task.sleep(for: busyRetryDelay)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Self.preparedVoiceEngineError(error)
            }
        }
        throw Self.preparedVoiceEngineError(lastError ?? PreparedVoiceRepositoryError.storeBusy)
    }

    /// The saved-voice list's warnings: the stored file's header only
    /// (duration and source sample rate), so listing stays one cheap read per
    /// voice. The signal checks ran when the voice was enrolled.
    nonisolated static func savedReferenceQualityWarnings(forAudioAt path: String) -> [String] {
        CloneReferenceQuality.warnings(forReferenceAt: URL(fileURLWithPath: path), depth: .header)
    }

    /// Enrollment's warnings, shown to the user before the voice is kept
    /// (G-09, G-10): the full check of the clip as the user gave it, before
    /// any conversion the store makes of it.
    nonisolated static func enrollmentReferenceQualityWarnings(forOriginalAt path: String) -> [String] {
        CloneReferenceQuality.warnings(forReferenceAt: URL(fileURLWithPath: path))
    }

    /// `cache/normalized_clone_refs` under an engine root: normalized clone references,
    /// and the transient conversions of saved-voice enrollment.
    nonisolated static func normalizedCloneReferenceDirectory(in appSupportDirectory: URL) -> URL {
        appSupportDirectory.appendingPathComponent("cache/normalized_clone_refs", isDirectory: true)
    }

    nonisolated static let savedVoiceConversionPrefix = "saved-voice-import-"

    /// Where enrollment converts a source whose format the saved-voice store does not
    /// name (MAC-09); `nil` when the store keeps the source as it is.
    nonisolated static func savedVoiceConversionURL(for sourceURL: URL, in directory: URL) -> URL? {
        guard !supportedSavedVoiceAudioExtensions.contains(sourceURL.pathExtension.lowercased()) else {
            return nil
        }
        return directory.appendingPathComponent(
            "\(savedVoiceConversionPrefix)\(UUID().uuidString).wav",
            isDirectory: false
        )
    }

    /// Exactly `saved-voice-import-<UUID>.wav`: a normalized reference is named
    /// `<stem>_<fingerprint>.wav`, so no reference name matches.
    nonisolated static func isSavedVoiceConversionName(_ name: String) -> Bool {
        guard name.hasPrefix(savedVoiceConversionPrefix), name.hasSuffix(".wav") else { return false }
        let identifier = name.dropFirst(savedVoiceConversionPrefix.count).dropLast(4)
        return UUID(uuidString: String(identifier)) != nil
    }

    public func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?
    ) async throws -> PreparedVoiceCandidate {
        try await preparePreparedVoiceCandidate(
            name: name,
            audioPath: audioPath,
            transcript: transcript,
            replacingVoiceID: replacingVoiceID,
            enrollmentMetadata: nil
        )
    }

    public func preparePreparedVoiceCandidate(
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
            replacingVoiceID: replacingVoiceID,
            enrollmentMetadata: enrollmentMetadata,
            heldForReview: true
        )
    }

    /// Interactive surfaces hold their candidate for review; a one-shot
    /// enrollment commits it in the same call (F-01).
    private func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?,
        enrollmentMetadata: PreparedVoiceEnrollmentMetadata?,
        heldForReview: Bool
    ) async throws -> PreparedVoiceCandidate {
        try ensureInitialized()
        let requestedURL = URL(fileURLWithPath: audioPath)
        let repository = try requirePreparedVoiceRepository()
        // MAC-09: the store keeps a voice's audio under its own extension, so a
        // format it does not name (FLAC, Ogg, AIF, CAF) is converted to canonical
        // WAV first instead of being copied byte for byte under a `.wav` name.
        // The conversion runs off the main actor and is removed once the
        // candidate holds its copy; a typed preparation error surfaces as is.
        var sourceURL = requestedURL
        var conversionURL: URL?
        // Registered before the conversion runs, so a cancellation thrown after
        // its publish rename still removes the converted copy.
        defer {
            if let conversionURL {
                try? FileManager.default.removeItem(at: conversionURL)
            }
        }
        if let appSupportDirectoryURL,
           let target = Self.savedVoiceConversionURL(
               for: requestedURL,
               in: Self.normalizedCloneReferenceDirectory(in: appSupportDirectoryURL)
           ) {
            conversionURL = target
            sourceURL = try await audioPreparationService.normalizeAudio(
                AudioPreparationRequest(inputURL: requestedURL, outputURL: target)
            ).normalizedURL
        }
        let warnings = await SavedVoiceAudioReads.enrollmentQualityWarnings(forOriginalAt: requestedURL.path)
        do {
            let candidate = try await repository.prepare(
                name: name,
                audioURL: sourceURL,
                transcript: transcript,
                qualityWarnings: warnings,
                enrollmentMetadata: enrollmentMetadata,
                replacingVoiceID: replacingVoiceID,
                heldForReview: heldForReview
            )
            clearSavedVoiceStoreStartupIssue(after: repository)
            return candidate
        } catch {
            throw Self.preparedVoiceEngineError(error)
        }
    }

    public func commitPreparedVoiceCandidate(id: UUID) async throws -> PreparedVoice {
        try ensureInitialized()
        let repository = try requirePreparedVoiceRepository()
        let record: PreparedVoiceStorageRecord
        do {
            record = try await repository.commit(id: id)
            clearSavedVoiceStoreStartupIssue(after: repository)
        } catch {
            throw Self.preparedVoiceEngineError(error)
        }
        let voice = Self.preparedVoice(from: record)
        prebuildClonePromptIfPossible(for: voice)
        return voice
    }

    public func discardPreparedVoiceCandidate(id: UUID) async throws {
        try ensureInitialized()
        do {
            let repository = try requirePreparedVoiceRepository()
            try await repository.discard(id: id)
            clearSavedVoiceStoreStartupIssue(after: repository)
        } catch {
            throw Self.preparedVoiceEngineError(error)
        }
    }

    /// F-01: the candidate of a review surface that has closed. Nothing is left
    /// to show a failure to, so the repository remembers a discard it cannot
    /// do now and finishes it on its next operation.
    public func discardAbandonedPreparedVoiceCandidate(id: UUID) async {
        do {
            try ensureInitialized()
            let repository = try requirePreparedVoiceRepository()
            try await repository.discard(id: id, abandoned: true)
            clearSavedVoiceStoreStartupIssue(after: repository)
        } catch {
            // Remembered by the repository when it got that far; otherwise the
            // candidate expires on its own.
        }
    }

    /// Compatibility route for non-interactive callers such as the CLI and
    /// device diagnostics. Interactive UI must prepare, review, then commit.
    public func enrollPreparedVoice(
        name: String,
        audioPath: String,
        transcript: String?
    ) async throws -> PreparedVoice {
        let candidate = try await preparePreparedVoiceCandidate(
            name: name,
            audioPath: audioPath,
            transcript: transcript,
            replacingVoiceID: nil,
            enrollmentMetadata: nil,
            heldForReview: false
        )
        do {
            return try await commitPreparedVoiceCandidate(id: candidate.id)
        } catch {
            try? await discardPreparedVoiceCandidate(id: candidate.id)
            throw error
        }
    }

    public func deletePreparedVoice(id: String) async throws {
        try ensureInitialized()
        guard !(await activeGenerationCoordinator.hasActiveGeneration) else {
            throw MLXTTSEngineError.generationFailed(
                "Wait for the current generation to finish before deleting this voice."
            )
        }
        await cancelClonePreparationIfNeeded()
        // U26: a prime or the commit-time prebuild of this voice persists its
        // clone prompt after its last cancellation check, which would put
        // `<id>.clone_prompt` back after the files go. The deletion waits for
        // the running model operation and holds one of its own, so neither
        // starts again until the voice is gone.
        let operationID: UUID
        do {
            operationID = try await beginUserModelOperation(.savedVoiceDeletion)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MLXTTSEngineError.generationFailed(
                "Wait for the current generation to finish before deleting this voice."
            )
        }
        cancelIdleUnload()
        defer {
            finishModelOperation(id: operationID)
            rearmIdleUnloadIfResident()
        }
        if let metal4Engine {
            await metal4Engine.clearTransientCaches()
            metal4PrimedClone = nil
        } else {
            await runtime.invalidatePreparedVoiceCaches()
        }
        // The prime that was waited for may have published `.primed`.
        await reconcilePrimedClonePreparationWithRuntime()
        // Captured with no suspension before the call below resolves the same
        // repository, so the identity check sees the store that was used.
        let repository = preparedVoiceRepository
        do {
            try await requirePreparedVoiceRepository().delete(id: id)
            clearSavedVoiceStoreStartupIssue(after: repository)
        } catch {
            throw Self.preparedVoiceEngineError(error)
        }
    }

    nonisolated fileprivate static func preparedVoice(from record: PreparedVoiceStorageRecord) -> PreparedVoice {
        PreparedVoice(
            id: record.id,
            name: record.name,
            audioPath: record.audioURL.path,
            hasTranscript: record.hasTranscript,
            qualityWarnings: savedReferenceQualityWarnings(forAudioAt: record.audioURL.path),
            enrollmentMetadata: record.enrollmentMetadata,
            enrollmentMetadataUnreadable: record.enrollmentMetadataUnreadable,
            audioProvenanceMode: record.audioProvenanceMode
        )
    }

    /// The runtime's refusal of a one-off clone reference before a prime loads
    /// anything. Only that: a failure of preparation itself comes after the
    /// load, wrapped, and stays a failure.
    nonisolated static func isCloneReferenceRejection(_ error: Error) -> Bool {
        error is CloneReferenceQuality.Rejection
    }

    /// Keeps the retryable busy state typed across the engine boundary so
    /// callers can present it instead of a generic failure.
    nonisolated static func preparedVoiceEngineError(_ error: Error) -> TTSEngineError {
        if let engineError = error as? TTSEngineError {
            return engineError
        }
        if (error as? PreparedVoiceRepositoryError) == .storeBusy {
            return .savedVoiceStoreBusy
        }
        return .generationFailed(error.localizedDescription)
    }

    nonisolated static func savedVoiceStoreStartupIssue(for error: Error) -> SavedVoiceStoreStartupIssue {
        switch error {
        case PreparedVoiceRepositoryError.storeBusy:
            return .storeBusy
        case PreparedVoiceRepositoryError.recoveryRequired:
            return .reconciliationFailed(.recoveryRequired)
        case is PreparedVoiceRepositoryError, is DecodingError:
            return .reconciliationFailed(.invalidStore)
        case is CocoaError, is POSIXError:
            return .reconciliationFailed(.filesystem)
        default:
            return .reconciliationFailed(.unknown)
        }
    }

    /// Clears the startup issue after a successful Saved Voice operation, but
    /// only when that operation used the current store: a `stop()` or a
    /// re-initialization during the await replaced it, and a stale success
    /// must not erase the new store's state.
    private func clearSavedVoiceStoreStartupIssue(after repository: PreparedVoiceRepository?) {
        guard let repository, repository === preparedVoiceRepository else { return }
        savedVoiceStoreStartupIssue = nil
    }

    private func prebuildClonePromptIfPossible(for voice: PreparedVoice) {
        guard voice.hasTranscript,
              let activeCloneModelID = loadState.currentModelID,
              modelRegistry.model(id: activeCloneModelID)?.mode == .clone,
              allowsProactiveWarmOperations else {
            return
        }
        let cloneReference = Self.savedVoicePrebuildReference(for: voice)
        // BG-01: chained, so leaving the foreground cancels every prebuild and a
        // newer save waits for a running one instead of losing both.
        clonePromptPrebuilds.append { [weak self] in
            guard let self, self.allowsProactiveWarmOperations,
                  let operationID = self.beginProactiveModelOperation(.clonePriming) else {
                return
            }
            // P04-05: an idle unload due meanwhile would decline (an operation
            // is in flight) and never re-arm; it is re-armed once this ends.
            self.cancelIdleUnload()
            defer {
                self.finishModelOperation(id: operationID)
                self.rearmIdleUnloadIfResident()
            }
            if let metal4Engine = self.metal4Engine {
                guard let appSupportDirectoryURL = self.appSupportDirectoryURL,
                      let admission = self.activeModelOperation?.admission else { return }
                guard (try? await self.ensureMetal4ModelLoaded(
                    id: activeCloneModelID,
                    capabilityProfile: .cloneOnly
                )) != nil else { return }
                _ = try? await Metal4GenerationBridge.primeCloneReference(
                    modelID: activeCloneModelID,
                    reference: cloneReference,
                    actor: metal4Engine,
                    audioPreparationService: self.audioPreparationService,
                    normalizedCloneReferenceDirectory: Self.normalizedCloneReferenceDirectory(
                        in: appSupportDirectoryURL
                    ),
                    voicesDirectory: self.voicesDirectory,
                    parityOptions: Metal4GenerationBridge.ReferenceParityOptions.resolved(),
                    admission: admission
                )
                await self.reconcilePrimedClonePreparationWithRuntime()
            } else {
                await self.runtime.prebuildSavedVoiceClonePrompt(
                    modelID: activeCloneModelID,
                    reference: cloneReference
                )
            }
        }
    }

    /// Stored text remains sidecar-owned during prebuild, so publication can
    /// reject same-audio replacements that changed the saved transcript. Only
    /// an explicit caller override is allowed to bypass that sidecar check.
    nonisolated static func savedVoicePrebuildReference(for voice: PreparedVoice) -> CloneReference {
        CloneReference(audioPath: voice.audioPath, preparedVoiceID: voice.id)
    }

    public func importReferenceAudio(from sourceURL: URL) throws -> ImportedReferenceAudio {
        try documentIO.importReferenceAudio(from: sourceURL)
    }

    public func exportGeneratedAudio(from sourceURL: URL, to destinationURL: URL) throws -> ExportedDocument {
        try documentIO.exportGeneratedAudio(from: sourceURL, to: destinationURL)
    }

    public func clearGenerationActivity() {
        latestEvent = nil
        if case .running(let modelID, _, _) = loadState {
            loadState = modelID.map { .loaded(modelID: $0) } ?? .idle
        }
    }

    public func clearVisibleError() {
        visibleErrorMessage = nil
        if case .failed = loadState {
            loadState = .idle
        }
    }

    public func setVisibleError(_ message: String?) {
        visibleErrorMessage = message
        if let message {
            loadState = .failed(message: message)
        } else if case .failed = loadState {
            loadState = .idle
        }
    }

    public func setAllowsProactiveWarmOperations(_ allow: Bool) {
        allowsProactiveWarmOperations = allow
        if !allow {
            activeModelOperation?.admission?.cancel()
            clonePromptPrebuilds.cancelAll()
        }
    }

    public func captureMemorySnapshot(role: IOSMemoryProcessRole) async -> IOSMemorySnapshot? {
        IOSMemorySnapshot.capture(role: role)
    }

    struct Metal4TelemetrySession: Sendable {
        let generationID: UUID
        let operationGeneration: UInt64
        let recorder: NativeTelemetryRecorder?
        let sampler: NativeTelemetrySampler?
        let diagnosticAppSupportBox: DiagnosticAppSupportBox
    }

    /// The main actor owns membership. Enqueue each observation for every open
    /// slot before the first sampler suspension. A terminal slot rejects later
    /// observations, including those for siblings still being published.
    private var metal4Telemetry: [UUID: Metal4TelemetrySession] = [:]

    private func recordMetal4MemoryEvent<M: NativeTelemetryMetadata>(
        _ metadata: M, boundary: String
    ) async -> [NativeTelemetrySampler] {
        let samplers = metal4Telemetry.values.compactMap { session -> NativeTelemetrySampler? in
            guard session.recorder?.recordMetal4Memory(
                metadata, generationID: session.generationID, operationGeneration: session.operationGeneration
            ) == true else { return nil }
            return session.sampler
        }
        for sampler in samplers { await sampler.captureBoundary(boundary) }
        return samplers
    }

    func recordMemoryPressureObserved(level: NativeMemoryTrimLevel) async {
        guard metal4Engine != nil else {
            await runtime.recordMemoryPressureObserved(level: level)
            return
        }
        _ = await recordMetal4MemoryEvent(
            MemoryPressureMetadata(level: level, source: .kernel), boundary: "memory_pressure_signal"
        )
    }

    func finishMetal4Telemetry(_ session: Metal4TelemetrySession) {
        session.recorder?.sealMetal4Memory()
        if metal4Telemetry[session.generationID]?.recorder === session.recorder {
            metal4Telemetry.removeValue(forKey: session.generationID)
        }
    }

    public func recordApplicationMemoryWarning(reason: String) async {
        guard metal4Engine != nil else {
            await runtime.recordApplicationMemoryWarning(reason: reason)
            return
        }
        _ = await recordMetal4MemoryEvent(
            MemoryWarningMetadata(reason: reason, source: .uiApplication), boundary: "application_memory_warning"
        )
    }

    public func recordMemoryBudgetTransition(
        from previousBand: IOSMemoryPressureBand,
        to currentBand: IOSMemoryPressureBand,
        reason: String
    ) async {
        guard previousBand != currentBand else { return }
        guard metal4Engine != nil else {
            await runtime.recordMemoryBudgetTransition(from: previousBand, to: currentBand, reason: reason)
            return
        }
        _ = await recordMetal4MemoryEvent(
            MemoryBudgetTransitionMetadata(previousBand: previousBand, currentBand: currentBand, reason: reason),
            boundary: "memory_budget_transition"
        )
    }

    /// Caller-requested relief (iOS memory warnings, the memory-budget
    /// policy, post-generation trims). A soft trim only drops reclaimable
    /// caches. A hard trim or full unload releases state that an in-flight
    /// load, prewarm or clone prime would otherwise publish back afterwards, so
    /// it takes the same admission gate as kernel critical relief: close
    /// admission, wait out the running model operation, trim, then reopen.
    /// Cancelling an active generation stays the caller's decision; this waits
    /// for it rather than trimming under it.
    public func trimMemory(level: NativeMemoryTrimLevel, reason: String) async {
        let startedIn = stopGeneration
        guard level != .softTrim else {
            await applyMemoryPressureTrim(level: level, reason: reason, startedIn: startedIn)
            return
        }
        closeAdmissionForCriticalMemoryRelief()
        await waitForModelOperationsToQuiesce()
        if !wasStopped(since: startedIn) {
            await applyMemoryPressureTrim(level: level, reason: reason, startedIn: startedIn)
        }
        publishCriticalMemoryReliefCompletion()
    }

    private func applyMemoryPressureTrim(
        level: NativeMemoryTrimLevel,
        reason: String,
        startedIn: UInt64? = nil
    ) async {
        let startedIn = startedIn ?? stopGeneration
        if level == .fullUnload {
            cancelIdleUnload()
        }
        if let metal4Engine {
            let targets = await recordMetal4MemoryEvent(
                MemoryTrimMetadata(level: level, reason: reason, source: MemoryTrimMetadata.source(for: reason)),
                boundary: "before_memory_trim"
            )
            guard !wasStopped(since: startedIn) else { return }
            switch level {
            case .softTrim:
                await metal4Engine.clearTransientCaches()
                guard !wasStopped(since: startedIn) else { return }
                await reconcilePrimedClonePreparationWithRuntime()
                guard !wasStopped(since: startedIn) else { return }
                if idleUnloadToken != nil, case .loaded(let modelID) = loadState,
                   canIdleUnload(modelID: modelID),
                   let mode = modelRegistry.model(id: modelID)?.mode {
                    scheduleIdleUnloadIfNeeded(
                        modelID: modelID,
                        policy: NativeMemoryPolicyResolver.policy(mode: mode, isBatch: false),
                        pressureLevel: .softTrim
                    )
                }
            case .hardTrim:
                let didHibernate = await metal4Engine.hibernate()
                guard !wasStopped(since: startedIn) else { return }
                metal4PrimedClone = nil
                setMetal4IdleHibernated(didHibernate)
                clonePreparationState = .idle
            case .fullUnload:
                await metal4Engine.unload()
                guard !wasStopped(since: startedIn) else { return }
                metal4PrimedClone = nil
                setMetal4IdleHibernated(false)
                unloadEpoch &+= 1
                loadState = .idle
                clonePreparationState = .idle
                visibleErrorMessage = nil
            }
            for sampler in targets { await sampler.captureBoundary("after_memory_trim") }
            return
        }
        let didApply = await runtime.trimMemory(level: level, reason: reason)
        guard !wasStopped(since: startedIn) else { return }
        guard didApply else {
            // The caller's Task was cancelled while waiting on the prewarm gate,
            // so the runtime did not unload. Reconcile `loadState` with reality
            // and re-arm idle unload if weights are still resident (R321-04 / H-2).
            let loadedModelID = await runtime.loadedModelID()
            guard !wasStopped(since: startedIn) else { return }
            if let loadedModelID {
                switch loadState {
                case .idle:
                    loadState = .loaded(modelID: loadedModelID)
                case .loaded(let published) where published != loadedModelID:
                    loadState = .loaded(modelID: loadedModelID)
                default:
                    break
                }
                if level == .fullUnload,
                   canIdleUnload(modelID: loadedModelID),
                   let mode = modelRegistry.model(id: loadedModelID)?.mode {
                    scheduleIdleUnloadIfNeeded(
                        modelID: loadedModelID,
                        policy: NativeMemoryPolicyResolver.policy(mode: mode, isBatch: false)
                    )
                }
            } else if case .loaded = loadState {
                loadState = .idle
                clonePreparationState = .idle
            }
            return
        }

        switch level {
        case .softTrim:
            // A soft trim keeps the model. An idle window already running
            // was armed before the pressure arrived: restart it on the
            // shorter window the tier keeps under a soft trim (RF-47).
            if idleUnloadToken != nil, case .loaded(let modelID) = loadState,
               canIdleUnload(modelID: modelID),
               let mode = modelRegistry.model(id: modelID)?.mode {
                scheduleIdleUnloadIfNeeded(
                    modelID: modelID,
                    policy: NativeMemoryPolicyResolver.policy(mode: mode, isBatch: false),
                    pressureLevel: .softTrim
                )
            }
        case .hardTrim:
            clonePreparationState = .idle
        case .fullUnload:
            unloadEpoch &+= 1
            loadState = .idle
            clonePreparationState = .idle
            visibleErrorMessage = nil
        }
    }

    private func requireVoicesDirectory() throws -> URL {
        guard let voicesDirectory else {
            throw MLXTTSEngineError.notInitialized
        }
        return voicesDirectory
    }

    private func requirePreparedVoiceRepository() throws -> PreparedVoiceRepository {
        guard let preparedVoiceRepository else {
            throw MLXTTSEngineError.notInitialized
        }
        return preparedVoiceRepository
    }

    private func ensureInitialized() throws {
        guard isInitialized else {
            throw MLXTTSEngineError.notInitialized
        }
    }

    /// Whether `stop()` ran since `generation` was read from `stopGeneration`.
    private func wasStopped(since generation: UInt64) -> Bool {
        stopGeneration != generation
    }

    /// A take that failed for want of storage (a full disk, an output folder
    /// that refuses writes) leaves the engine ready when weights remain
    /// resident: the visible error names the storage and `loadState` reflects
    /// the actual resident model reported by `runtime.loadedModelID()` (RB-03,
    /// BKL-33), never claiming `request.modelID` when a load-time failure left
    /// nothing resident or left another model resident. Every other generation
    /// failure marks the engine failed, as before.
    private func handleGenerationFailure(
        _ error: Error,
        request: GenerationRequest,
        unloaded: Bool,
        startedIn: UInt64
    ) async {
        guard !wasStopped(since: startedIn) else { return }
        guard Self.isStorageFailure(error) else {
            handle(error)
            return
        }
        visibleErrorMessage = presentedDescription(of: error)
        let residentModelID: String? = unloaded ? nil : await activeLoadedModelID()
        guard !wasStopped(since: startedIn) else { return }
        guard let residentModelID else {
            loadState = .idle
            clonePreparationState = .idle
            return
        }
        loadState = .loaded(modelID: residentModelID)
        await reconcilePrimedClonePreparationWithRuntime()
        guard !wasStopped(since: startedIn) else { return }
        // The take cancelled the idle unload, and the failure path re-arms it
        // only over a failed or idle state, so the model kept here arms it.
        if residentModelID == request.modelID {
            scheduleIdleUnloadIfNeeded(
                modelID: residentModelID,
                mode: request.mode,
                isBatch: request.batchTotal != nil
            )
        } else {
            scheduleIdleUnloadIfNeeded(modelID: residentModelID, isBatch: false)
        }
    }

    /// Whether `error` is about where the take goes rather than the engine.
    nonisolated static func isStorageFailure(_ error: Error) -> Bool {
        switch GenerationFailurePresentationReason(error) {
        case .storageFull?, .storageUnavailable?:
            return true
        default:
            return false
        }
    }

    private func handle(_ error: Error) {
        let message = presentedDescription(of: error)
        visibleErrorMessage = message
        loadState = .failed(message: message)
    }

    private func presentedDescription(of error: Error) -> String {
        visibleErrorDescription?(error) ?? error.localizedDescription
    }

    public func generateBatch(
        _ requests: [GenerationRequest],
        onSegmentCompleted: (@MainActor @Sendable (Int, GenerationResult) async throws -> Void)? = nil
    ) async throws -> [GenerationResult] {
        guard !requests.isEmpty else { return [] }
        try GenerationRequest.validateBatchDestinations(requests)
        let uniqueModelIDs = Set(requests.map(\.modelID))
        guard let metal4Engine,
              preferredParallelBatchSize > 1,
              requests.count > 1,
              uniqueModelIDs.count == 1,
              let sharedModelID = uniqueModelIDs.first else {
            var results: [GenerationResult] = []
            results.reserveCapacity(requests.count)
            for (index, request) in requests.enumerated() {
                try Task.checkCancellation()
                let result = try await generate(request)
                results.append(result)
                if let onSegmentCompleted {
                    try await onSegmentCompleted(index, result)
                }
            }
            return results
        }

        let normalizedRequests = requests.map { request in
            request.generationID == nil ? request.withGenerationID(UUID()) : request
        }
        let deliveryIDs = normalizedRequests.compactMap(\.generationID)
        for deliveryID in deliveryIDs {
            eventRouter.beginGeneration(deliveryID)
        }

        let cancellationIngress = GenerationCancellationIngress()
        let gate = GenerationTaskStartGate()
        let batchWidth = preferredParallelBatchSize
        let task = Task { @MainActor [self] in
            await gate.wait()
            try Task.checkCancellation()
            let operationID = try await beginUserModelOperation(.generation)
            defer { finishModelOperation(id: operationID) }
            return try await performMetal4BatchGenerate(
                normalizedRequests.map { BenchSeedPolicy.applying(to: $0) },
                sharedModelID: sharedModelID,
                batchSize: batchWidth,
                actor: metal4Engine,
                cancellationIngress: cancellationIngress,
                onSegmentCompleted: onSegmentCompleted
            )
        }

        let registration: ActiveGenerationCoordinator.Registration
        do {
            registration = try await activeGenerationCoordinator.register(
                cancel: { reason in
                    cancellationIngress.request(reason)
                    task.cancel()
                },
                waitForTermination: { @concurrent in _ = await task.result }
            )
        } catch {
            task.cancel()
            await gate.open()
            _ = await task.result
            let terminal = GenerationEvent.failed(error.localizedDescription)
            for (index, deliveryID) in deliveryIDs.enumerated() {
                await yieldEvent(terminal, generationID: deliveryID)
                let delivery = eventRouter.snapshot(for: deliveryID)
                await recordEventDeliveryLossIfNeeded(delivery, request: normalizedRequests[index])
                _ = eventRouter.snapshot(for: deliveryID, consuming: true)
            }
            throw error
        }

        await gate.open()
        if Task.isCancelled {
            task.cancel()
        }

        do {
            let results = try await withTaskCancellationHandler(
                operation: { try await task.value },
                onCancel: {
                    cancellationIngress.request(.user)
                    task.cancel()
                }
            )
            await activeGenerationCoordinator.finish(registration)
            var annotatedResults: [GenerationResult] = []
            annotatedResults.reserveCapacity(results.count)
            for (index, result) in results.enumerated() {
                let deliveryID = deliveryIDs[index]
                let delivery = eventRouter.snapshot(for: deliveryID, consuming: true)
                await recordEventDeliveryLossIfNeeded(delivery, request: normalizedRequests[index])
                annotatedResults.append(Self.annotatingEventDelivery(result, delivery: delivery))
            }
            return annotatedResults
        } catch {
            let coordinatorCancellationReason = await activeGenerationCoordinator.finish(registration)
            let cancellationReason = cancellationIngress.reason ?? coordinatorCancellationReason
            let isCancelled = Self.isCancelledGenerationTerminal(
                error,
                cancellationReason: cancellationReason,
                isTaskCancelled: Task.isCancelled
            )
            for (index, deliveryID) in deliveryIDs.enumerated() {
                var delivery = eventRouter.snapshot(for: deliveryID)
                if delivery.terminalYielded == 0 {
                    let terminal: GenerationEvent
                    if let batch = error as? GenerationBatchFailure {
                        terminal = batch.terminal(
                            at: index, id: deliveryID, cancelled: isCancelled, cancellationReason: cancellationReason
                        )
                    } else if isCancelled {
                        terminal = .cancelled(GenerationCancellationSummary(
                            generationID: deliveryID, reason: cancellationReason ?? .user
                        ))
                    } else {
                        terminal = .failed(error.localizedDescription)
                    }
                    await yieldEvent(terminal, generationID: deliveryID)
                    delivery = eventRouter.snapshot(for: deliveryID)
                    await recordEventDeliveryLossIfNeeded(delivery, request: normalizedRequests[index])
                }
                _ = eventRouter.snapshot(for: deliveryID, consuming: true)
            }
            if let batch = error as? GenerationBatchFailure,
               batch.failures.isEmpty, let consumer = batch.consumerError { throw consumer }
            throw error
        }
    }

    // MARK: - Metal 4 Backend Helpers

    /// Whether a Metal 4 error indicates GPU/device state that must be reset
    /// before the next take rather than reusing the active synthesizer.
    nonisolated private static func isFatalMetal4Error(_ error: Error) -> Bool {
        guard let metalError = error as? Metal4Error else { return false }
        switch metalError {
        case .noMetalDevice,
             .metal4Unsupported,
             .resourceCreationFailed,
             .shaderLibraryUnavailable,
             .shaderCompilationFailed,
             .missingShaderFunction,
             .pipelineCreationFailed,
             .gpuExecutionTimeout,
             .gpuStillBusy,
             .gpuExecutionFailed:
            return true
        case .ioFailed, .invalidSafetensors, .missingTensor, .shapeMismatch, .invalidInput:
            return false
        }
    }

    private func activeLoadedModelID() async -> String? {
        if let metal4Engine {
            return await metal4Engine.loadedModelID()
        }
        return await runtime.loadedModelID()
    }

    func makeMetal4GenerationTelemetry(
        generationID: UUID, operationGeneration: UInt64, memoryPolicy: NativeMemoryPolicy
    ) -> Metal4TelemetrySession {
        // An injected recorder is an explicit instrumentation request. A fresh
        // clock and stage history are essential for every retry and batch slot.
        let recorder: NativeTelemetryRecorder?
        if telemetryRecorder != nil || NativeTelemetryWorkPlan.buildsRecorder(
            telemetryEnabled: TelemetryGate.resolvedEnabled,
            mode: NativeTelemetryMode.current()
        ) {
            recorder = NativeTelemetryRecorder(
                clock: NativeTelemetryClock(), completedOperationObserver: telemetryRecorder
            )
        } else {
            recorder = nil
        }
        let sampler: NativeTelemetrySampler? = {
            guard let recorder,
                  let sampleIntervalMS = NativeTelemetryMode.current().sampleIntervalMS(
                      for: memoryPolicy.deviceClass
                  ) else { return nil }
            return NativeTelemetrySampler(
                clock: recorder.clock,
                sampleIntervalMS: sampleIntervalMS,
                processRole: .engine,
                boundaryRequirements: TelemetryBoundaryRequirement.engineGeneration
            )
        }()
        // stop() clears the engine's shared destination immediately. Keep the
        // original directory until this operation's cancellation barrier drains.
        let destination = DiagnosticAppSupportBox()
        destination.url = diagnosticAppSupportBox.url
        let session = Metal4TelemetrySession(
            generationID: generationID, operationGeneration: operationGeneration, recorder: recorder,
            sampler: sampler, diagnosticAppSupportBox: destination
        )
        if recorder != nil { metal4Telemetry[generationID] = session }
        return session
    }

    private func ensureMetal4ModelLoaded(
        id: String,
        capabilityProfile: NativeLoadCapabilityProfile,
        isBatch: Bool = false
    ) async throws -> (descriptor: ModelAssetDescriptor, modelDirectory: URL, didColdLoad: Bool) {
        guard let metal4Engine else {
            throw MLXTTSEngineError.notInitialized
        }
        applyMemoryPolicyIfKnown(modelID: id, isBatch: isBatch)
        let startedIn = stopGeneration
        guard let descriptor = modelAssetStore.descriptor(id: id) else {
            throw MLXTTSEngineError.unknownModel(id)
        }
        guard case .available = modelAssetStore.state(for: descriptor) else {
            throw MLXTTSEngineError.modelUnavailable(
                "Model '\(descriptor.name)' is not installed locally."
            )
        }
        let modelDirectory = modelAssetStore.localRoot(for: descriptor)
        let resolvedProfile = Self.resolvedPreparedLoadProfile(
            requestedCapabilityProfile: capabilityProfile,
            explicitProfile: qwenPreparedLoadProfile
        )
        let loadsCloneEncoders = (resolvedProfile == .fullCapabilities)
        let parity = Metal4GenerationBridge.ReferenceParityOptions.resolved()
        let mimiWeightPrecision: Metal4MimiDecoder.WeightPrecision = parity.mimiDecoderDerivedFP16Cache
            ? .derivedFP16Cache(directoryURL: Metal4SpeechEngineActor.defaultDerivedWeightsCacheDirectory())
            : .fp32
        let admission = activeModelOperation?.admission
        try admission?.check()
        let didColdLoad = try await metal4Engine.ensureLoaded(
            modelID: id,
            modelDirectory: modelDirectory,
            loadsCloneEncoders: loadsCloneEncoders,
            hubCacheDirectory: hubCacheDirectory,
            slidingWindow: parity.mimiDecoderSlidingWindow,
            splitHalfRotary: parity.mimiEncoderSplitHalfRotary,
            mimiDecoderWeightPrecision: mimiWeightPrecision,
            admission: admission
        )
        guard !wasStopped(since: startedIn) else {
            throw CancellationError()
        }
        setMetal4IdleHibernated(false)
        if didColdLoad {
            metal4PrimedClone = nil
        }
        try admission?.check()
        return (descriptor, modelDirectory, didColdLoad)
    }

    private func allocateMetal4RequestID() -> Int {
        let allocated = nextMetal4RequestID
        nextMetal4RequestID &+= 1
        if nextMetal4RequestID <= 0 {
            nextMetal4RequestID = 1
        }
        return allocated
    }

    private func validateMetal4Reference(_ request: GenerationRequest) async throws {
        guard case .clone(let reference) = request.payload else { return }
        do {
            try await Metal4GenerationBridge.validateOneOffCloneReferenceIfNeeded(reference)
        } catch let rejection as CloneReferenceQuality.Rejection {
            throw NativeRuntimeError.wrapping(
                rejection, stage: .clonePreparation, message: rejection.localizedDescription
            )
        }
    }

    private func runMetal4GenerationAttempt(
        _ request: GenerationRequest,
        actor: Metal4SpeechEngineActor,
        initialWarmState: EngineWarmState,
        telemetryTerminalPolicy: NativeTelemetryTerminalPolicy,
        cancellationIngress: GenerationCancellationIngress,
        retryAttempt: Int,
        operationGeneration: UInt64,
        samplingConfiguration: VocelloQwen3SamplingConfiguration
    ) async throws -> GenerationResult {
        guard let appSupportDirectoryURL else {
            throw MLXTTSEngineError.notInitialized
        }
        let memoryPolicy = NativeMemoryPolicyResolver.policy(
            mode: request.mode,
            isBatch: request.batchTotal != nil
        )
        applyMemoryPolicyIfKnown(modelID: request.modelID, isBatch: request.batchTotal != nil)
        let resolvedGenerationID = request.generationID ?? UUID()
        let session = makeMetal4GenerationTelemetry(
            generationID: resolvedGenerationID, operationGeneration: operationGeneration, memoryPolicy: memoryPolicy
        )
        defer { finishMetal4Telemetry(session) }
        let genTelemetryRecorder = session.recorder
        let genTelemetrySampler = session.sampler
        await genTelemetrySampler?.start()
        await genTelemetrySampler?.captureBoundary("before_preparation")
        await genTelemetryRecorder?.mark(stage: GenerationStartupBoundary.requestValidated.telemetryStage)
        await genTelemetryRecorder?.mark(stage: GenerationStartupBoundary.memoryAdmitted.telemetryStage)

        let item: Metal4GenerationBridge.PreparedSynthesisItem
        let prepareCorrelation = Metal4RuntimeSignposts.Correlation.current(
            generationID: resolvedGenerationID
        )
        let prepareSignpostID = Metal4RuntimeSignposts.signposter.makeSignpostID()
        let prepareSignpost = Metal4RuntimeSignposts.signposter.beginInterval(
            "Native Prepare Generation",
            id: prepareSignpostID,
            "runID=\(prepareCorrelation.runID, privacy: .public) generationID=\(prepareCorrelation.generationID, privacy: .public) takeIndex=\(prepareCorrelation.takeIndex, privacy: .public) cell=\(prepareCorrelation.cell, privacy: .public)"
        )
        var prepareIntervalClosed = false
        func closePrepareInterval() {
            guard !prepareIntervalClosed else { return }
            prepareIntervalClosed = true
            Metal4RuntimeSignposts.signposter.endInterval(
                "Native Prepare Generation",
                prepareSignpost,
                "runID=\(prepareCorrelation.runID, privacy: .public) generationID=\(prepareCorrelation.generationID, privacy: .public) takeIndex=\(prepareCorrelation.takeIndex, privacy: .public) cell=\(prepareCorrelation.cell, privacy: .public)"
            )
        }
        defer { closePrepareInterval() }
        var preparationWarmState = initialWarmState
        do {
            try await validateMetal4Reference(request)
            try cancellationIngress.checkCancellation()
            let capabilityProfile = loadCapabilityProfile(forModelID: request.modelID)
            await genTelemetryRecorder?.mark(stage: GenerationStartupBoundary.modelLoadStarted.telemetryStage)
            await genTelemetrySampler?.captureBoundary("before_model_load")
            let (descriptor, modelDirectory, didColdLoad) = try await ensureMetal4ModelLoaded(
                id: request.modelID,
                capabilityProfile: capabilityProfile,
                isBatch: request.batchTotal != nil
            )
            await genTelemetryRecorder?.mark(stage: GenerationStartupBoundary.modelLoaded.telemetryStage)
            await genTelemetrySampler?.captureBoundary("after_model_load")
            let warmState: EngineWarmState = didColdLoad ? .cold : .warm
            preparationWarmState = warmState
            let parity = Metal4GenerationBridge.ReferenceParityOptions.resolved()
            await genTelemetrySampler?.captureBoundary("before_mode_preparation")
            await genTelemetryRecorder?.mark(stage: GenerationStartupBoundary.modePreparationStarted.telemetryStage)
            item = try await Metal4GenerationBridge.prepareItem(
                request: request,
                resolvedGenerationID: resolvedGenerationID,
                modelDescriptor: descriptor,
                modelDirectory: modelDirectory,
                actor: actor,
                audioPreparationService: audioPreparationService,
                normalizedCloneReferenceDirectory: Self.normalizedCloneReferenceDirectory(
                    in: appSupportDirectoryURL
                ),
                voicesDirectory: voicesDirectory,
                speakerNativeLanguages: speakerNativeLanguages,
                samplingConfiguration: samplingConfiguration,
                parityOptions: parity,
                warmState: warmState,
                operationGeneration: operationGeneration,
                requestID: allocateMetal4RequestID(),
                loadCapabilityProfile: capabilityProfile,
                retryAttempt: retryAttempt,
                telemetryRecorder: genTelemetryRecorder,
                telemetrySampler: genTelemetrySampler,
                telemetryTerminalPolicy: telemetryTerminalPolicy,
                diagnosticAppSupportBox: session.diagnosticAppSupportBox,
                skipOneOffValidation: true
            )
            await genTelemetrySampler?.captureBoundary("prewarm_skipped")
            await genTelemetryRecorder?.mark(stage: GenerationStartupBoundary.modePreparationCompleted.telemetryStage)
            await genTelemetrySampler?.captureBoundary("after_mode_preparation")
            await genTelemetrySampler?.captureBoundary("after_preparation")
            closePrepareInterval()
        } catch {
            closePrepareInterval()
            let isCancelled = Self.isCancelledGenerationTerminal(
                error,
                cancellationReason: cancellationIngress.reason,
                isTaskCancelled: Task.isCancelled
            )
            await Metal4GenerationBridge.writePreparationFailureTelemetry(
                request: request,
                generationID: resolvedGenerationID,
                samplingConfiguration: samplingConfiguration,
                warmState: preparationWarmState,
                retryAttempt: retryAttempt,
                operationGeneration: operationGeneration,
                telemetryRecorder: genTelemetryRecorder,
                telemetrySampler: genTelemetrySampler,
                telemetryTerminalPolicy: telemetryTerminalPolicy,
                diagnosticAppSupportBox: session.diagnosticAppSupportBox,
                error: error,
                isCancelled: isCancelled
            )
            throw error
        }
        return try await Metal4GenerationBridge.runSingle(
            item: item,
            actor: actor,
            cancellationIngress: cancellationIngress,
            emitEvent: { @concurrent [weak self] genID, event in
                let accepted = await self?.yieldEvent(event, generationID: genID)
                self?.latestEventCoalescer.push(event.withoutPreviewAudioPayload())
                return accepted == true
            }
        )
    }

    private func performMetal4BatchGenerate(
        _ requests: [GenerationRequest],
        sharedModelID: String,
        batchSize: Int,
        actor: Metal4SpeechEngineActor,
        cancellationIngress: GenerationCancellationIngress,
        onSegmentCompleted: (@MainActor @Sendable (Int, GenerationResult) async throws -> Void)?
    ) async throws -> [GenerationResult] {
        try ensureInitialized()
        guard let appSupportDirectoryURL else {
            throw MLXTTSEngineError.notInitialized
        }
        for request in requests {
            do {
                try GenerationSemantics.validateOutputOwnership(for: request)
                try GenerationSemantics.validateDeliveryInstructionIdentity(for: request)
            } catch {
                throw MLXTTSEngineError.unsupportedRequest(error.localizedDescription)
            }
            let decision = supportDecision(for: request)
            guard case .supported = decision else {
                throw MLXTTSEngineError.unsupportedRequest(
                    decision.unsupportedReason
                        ?? "The requested generation path is not supported by the native Metal 4 engine."
                )
            }
        }

        let startedIn = stopGeneration
        cancelIdleUnload()
        let firstRequest = requests[0]
        let initialWarmState: EngineWarmState = loadState.currentModelID == sharedModelID ? .warm : .cold
        let firstSamplingConfiguration = Qwen3TalkerSamplingOverride.samplingConfiguration(for: firstRequest)
        loadState = .running(
            modelID: sharedModelID,
            label: firstRequest.engineActivityLabel,
            fraction: nil
        )

        // All admitted slots share the load. Observe its real interval before
        // preparing individual modes so load failure, pressure and cancellation
        // have a generation-scoped receipt even if no synthesis item exists.
        let sessions = requests.map { request in
            let generation = nextOperationGeneration
            nextOperationGeneration &+= 1
            return makeMetal4GenerationTelemetry(
                generationID: request.generationID ?? UUID(), operationGeneration: generation,
                memoryPolicy: NativeMemoryPolicyResolver.policy(mode: request.mode, isBatch: true)
            )
        }
        defer { for session in sessions { finishMetal4Telemetry(session) } }
        let sampling = requests.enumerated().map { index, request in
            index == 0 ? firstSamplingConfiguration : Qwen3TalkerSamplingOverride.samplingConfiguration(for: request)
        }
        var batchWasCold = initialWarmState == .cold
        var preparedItems: [Metal4GenerationBridge.PreparedSynthesisItem] = []
        var enteredRunBatch = false
        var preparingIndex: Int?
        do {
            applyMemoryPolicyIfKnown(modelID: sharedModelID, isBatch: true)
            for session in sessions {
                await session.sampler?.start()
                await session.sampler?.captureBoundary("before_preparation")
                await session.recorder?.mark(stage: GenerationStartupBoundary.requestValidated.telemetryStage)
                await session.recorder?.mark(stage: GenerationStartupBoundary.memoryAdmitted.telemetryStage)
            }
            for (index, request) in requests.enumerated() {
                try cancellationIngress.checkCancellation()
                preparingIndex = index
                try await validateMetal4Reference(request)
            }
            preparingIndex = nil
            try cancellationIngress.checkCancellation()
            for session in sessions {
                await session.sampler?.captureBoundary("before_model_load")
                await session.recorder?.mark(stage: GenerationStartupBoundary.modelLoadStarted.telemetryStage)
            }
            let capabilityProfile = loadCapabilityProfile(forModelID: sharedModelID)
            let (descriptor, modelDirectory, didColdLoad) = try await ensureMetal4ModelLoaded(
                id: sharedModelID,
                capabilityProfile: capabilityProfile,
                isBatch: true
            )
            batchWasCold = didColdLoad
            for session in sessions {
                await session.recorder?.mark(stage: GenerationStartupBoundary.modelLoaded.telemetryStage)
                await session.sampler?.captureBoundary("after_model_load")
            }
            let parity = Metal4GenerationBridge.ReferenceParityOptions.resolved()
            let normalizedCloneDir = Self.normalizedCloneReferenceDirectory(in: appSupportDirectoryURL)
            preparedItems.reserveCapacity(requests.count)

            for (index, request) in requests.enumerated() {
                try cancellationIngress.checkCancellation()
                preparingIndex = index
                let session = sessions[index]
                let opGen = session.operationGeneration
                let samplingConfig = sampling[index]
                let warmState: EngineWarmState = didColdLoad ? .cold : .warm
                let itemRecorder = session.recorder
                let itemSampler = session.sampler
                await itemSampler?.captureBoundary("before_mode_preparation")
                await itemRecorder?.mark(stage: GenerationStartupBoundary.modePreparationStarted.telemetryStage)
                let resolvedItemGenID = session.generationID
                let itemPrepareCorrelation = Metal4RuntimeSignposts.Correlation.current(
                    generationID: resolvedItemGenID
                )
                let itemPrepareID = Metal4RuntimeSignposts.signposter.makeSignpostID()
                let itemPrepareState = Metal4RuntimeSignposts.signposter.beginInterval(
                    "Native Prepare Generation",
                    id: itemPrepareID,
                    "runID=\(itemPrepareCorrelation.runID, privacy: .public) generationID=\(itemPrepareCorrelation.generationID, privacy: .public) takeIndex=\(itemPrepareCorrelation.takeIndex, privacy: .public) cell=\(itemPrepareCorrelation.cell, privacy: .public)"
                )
                var itemPrepareClosed = false
                func closeItemPrepare() {
                    guard !itemPrepareClosed else { return }
                    itemPrepareClosed = true
                    Metal4RuntimeSignposts.signposter.endInterval(
                        "Native Prepare Generation",
                        itemPrepareState,
                        "runID=\(itemPrepareCorrelation.runID, privacy: .public) generationID=\(itemPrepareCorrelation.generationID, privacy: .public) takeIndex=\(itemPrepareCorrelation.takeIndex, privacy: .public) cell=\(itemPrepareCorrelation.cell, privacy: .public)"
                    )
                }
                defer { closeItemPrepare() }
                let item = try await Metal4GenerationBridge.prepareItem(
                    request: request,
                    resolvedGenerationID: resolvedItemGenID,
                    modelDescriptor: descriptor,
                    modelDirectory: modelDirectory,
                    actor: actor,
                    audioPreparationService: audioPreparationService,
                    normalizedCloneReferenceDirectory: normalizedCloneDir,
                    voicesDirectory: voicesDirectory,
                    speakerNativeLanguages: speakerNativeLanguages,
                    samplingConfiguration: samplingConfig,
                    parityOptions: parity,
                    warmState: warmState,
                    operationGeneration: opGen,
                    requestID: allocateMetal4RequestID(),
                    loadCapabilityProfile: capabilityProfile,
                    retryAttempt: 0,
                    telemetryRecorder: itemRecorder,
                    telemetrySampler: itemSampler,
                    telemetryTerminalPolicy: .publish,
                    diagnosticAppSupportBox: session.diagnosticAppSupportBox,
                    streamingOverride: index == 0 ? request.shouldStream : false,
                    skipOneOffValidation: true
                )
                await itemSampler?.captureBoundary("prewarm_skipped")
                await itemRecorder?.mark(stage: GenerationStartupBoundary.modePreparationCompleted.telemetryStage)
                await itemSampler?.captureBoundary("after_mode_preparation")
                await itemSampler?.captureBoundary("after_preparation")
                closeItemPrepare()
                preparedItems.append(item)
            }

            preparingIndex = nil
            let itemsToRun = preparedItems
            preparedItems = []
            enteredRunBatch = true
            let results = try await Metal4GenerationBridge.runBatch(
                items: itemsToRun,
                batchSize: batchSize,
                actor: actor,
                cancellationIngress: cancellationIngress,
                emitEvent: { @concurrent [weak self] genID, event in
                    let accepted = await self?.yieldEvent(event, generationID: genID)
                    self?.latestEventCoalescer.push(event.withoutPreviewAudioPayload())
                    return accepted == true
                },
                onSegmentPublished: { @concurrent idx, result in
                    if let onSegmentCompleted {
                        try await onSegmentCompleted(idx, result)
                    }
                }
            )
            guard !wasStopped(since: startedIn) else { throw CancellationError() }
            loadState = .loaded(modelID: sharedModelID)
            visibleErrorMessage = nil
            await reconcilePrimedClonePreparationWithRuntime()
            guard !wasStopped(since: startedIn) else { throw CancellationError() }
            scheduleIdleUnloadIfNeeded(
                modelID: sharedModelID,
                mode: firstRequest.mode,
                isBatch: true
            )
            return results
        } catch {
            let isCancelled = Self.isCancelledGenerationTerminal(
                error,
                cancellationReason: cancellationIngress.reason,
                isTaskCancelled: Task.isCancelled
            )
            // A consumer stop (e.g. queued History persistence) and per-slot
            // refusals are not startup failures. The bridge has already sealed
            // their individual receipts and handled fatal runtime errors.
            let batch = error as? GenerationBatchFailure
            if enteredRunBatch, let batch, batch.fatalIndex == nil {
                if !wasStopped(since: startedIn) {
                    loadState = .loaded(modelID: sharedModelID)
                    visibleErrorMessage = nil
                    await reconcilePrimedClonePreparationWithRuntime()
                    if !wasStopped(since: startedIn) {
                        scheduleIdleUnloadIfNeeded(modelID: sharedModelID, mode: firstRequest.mode, isBatch: true)
                    }
                }
                throw batch
            }
            if !enteredRunBatch {
                // A shared preparation failure ends every slot at once, even
                // though serial sink writes can outlive this generation.
                for session in sessions { session.recorder?.sealMetal4Memory() }
                for (index, session) in sessions.enumerated() {
                    await Metal4GenerationBridge.writePreparationFailureTelemetry(
                        request: requests[index],
                        generationID: session.generationID,
                        samplingConfiguration: sampling[index],
                        warmState: batchWasCold ? .cold : .warm,
                        retryAttempt: 0,
                        operationGeneration: session.operationGeneration,
                        telemetryRecorder: session.recorder,
                        telemetrySampler: session.sampler,
                        telemetryTerminalPolicy: .publish,
                        diagnosticAppSupportBox: session.diagnosticAppSupportBox,
                        error: error,
                        isCancelled: isCancelled,
                        superseded: !isCancelled && preparingIndex != nil && preparingIndex != index
                    )
                }
            }
            if isCancelled, batch?.fatalIndex == nil {
                let unloaded = await unloadAfterCapturedRuntimeFailureIfNeeded(error)
                let residentModelID: String? = unloaded ? nil : await activeLoadedModelID()
                if !wasStopped(since: startedIn) {
                    if let residentModelID {
                        loadState = .loaded(modelID: residentModelID)
                        await reconcilePrimedClonePreparationWithRuntime()
                        if !wasStopped(since: startedIn) {
                            rearmIdleUnloadAfterCancelledTake(firstRequest, residentModelID: residentModelID)
                        }
                    } else {
                        loadState = .idle
                        clonePreparationState = .idle
                    }
                }
                throw CancellationError()
            }
            let runtimeFailure = batch?.primary ?? error
            let unloadedAfterFailure = await unloadAfterCapturedRuntimeFailureIfNeeded(
                runtimeFailure, fatalBatchFault: batch?.fatalIndex != nil
            )
            let surfacedError = Self.surfacedGenerationError(
                runtimeFailure,
                allocationRetryAttempted: false
            )
            let failedIndex = preparingIndex ?? 0
            if !enteredRunBatch {
                GenerationFailureDiagnosticLogger.shared.log(
                    surfacedMessage: surfacedError.localizedDescription,
                    stage: surfacedError.stage.description,
                    underlyingError: error,
                    request: requests[failedIndex],
                    receipt: Self.failureReceipt(
                        request: requests[failedIndex],
                        generationID: sessions[failedIndex].generationID,
                        effectiveSeed: sampling[failedIndex].effectiveSeed,
                        warmState: batchWasCold ? .cold : .warm,
                        retryAttempt: 0,
                        operationGeneration: sessions[failedIndex].operationGeneration
                    ),
                    appSupportDirectory: sessions[failedIndex].diagnosticAppSupportBox.url
                )
            }
            await handleGenerationFailure(
                surfacedError,
                request: firstRequest,
                unloaded: unloadedAfterFailure,
                startedIn: startedIn
            )
            if !wasStopped(since: startedIn) {
                latestEvent = .failed(surfacedError.localizedDescription)
                await scheduleIdleUnloadAfterFailure()
            }
            if let batch { throw batch }
            if !enteredRunBatch, let preparingIndex {
                throw GenerationBatchFailure(failures: [preparingIndex: surfacedError])
            }
            throw surfacedError
        }
    }

    nonisolated private static func diagnosticDetailsString(from details: [String: String]) -> String {
        details
            .keys
            .sorted()
            .map { key in
                "\(key)=\(details[key] ?? "")"
            }
            .joined(separator: "\n")
    }

    nonisolated private static func diagnosticLabel(
        for profile: NativeQwenPreparedLoadProfile
    ) -> String {
        switch profile {
        case .fullCapabilities:
            return "full_capabilities"
        case .withoutCloneEncoders:
            return "without_clone_encoders"
        case .streamingOnly:
            return "without_clone_encoders"
        }
    }

    nonisolated static func resolvedPreparedLoadProfile(
        requestedCapabilityProfile: NativeLoadCapabilityProfile,
        explicitProfile: NativeQwenPreparedLoadProfile
    ) -> NativeQwenPreparedLoadProfile {
        switch explicitProfile {
        case .withoutCloneEncoders, .streamingOnly:
            return .withoutCloneEncoders
        case .fullCapabilities:
            return NativeQwenPreparedLoadProfile(capabilityProfile: requestedCapabilityProfile)
        }
    }

    /// The owned package cannot see this binary's compile conditions, so every
    /// load attests the internal diagnostics capability from the product gate;
    /// distribution builds attest false and the package's load-time overrides
    /// stay inert even with `QWENVOICE_DEBUG` set.
    nonisolated static func qwenPreparedLoadBehavior(
        for profile: NativeQwenPreparedLoadProfile,
        trustPreparedCheckpoint: Bool,
        preparedDirectoryAlreadyValidated: Bool = false,
        speechTokenizerContentIdentity: String? = nil
    ) -> VocelloQwen3LoadBehavior {
        switch profile {
        case .fullCapabilities:
            return VocelloQwen3LoadBehavior(
                trustPreparedCheckpoint: trustPreparedCheckpoint,
                preparedDirectoryAlreadyValidated: preparedDirectoryAlreadyValidated,
                speechTokenizerContentIdentity: speechTokenizerContentIdentity,
                internalDiagnosticsAvailable: RuntimeDebugGate.internalDiagnosticsAvailable
            )
        case .withoutCloneEncoders, .streamingOnly:
            return VocelloQwen3LoadBehavior(
                trustPreparedCheckpoint: trustPreparedCheckpoint,
                preparedDirectoryAlreadyValidated: preparedDirectoryAlreadyValidated,
                loadSpeakerEncoder: false,
                loadSpeechTokenizerEncoder: false,
                skipSpeechTokenizerEval: true,
                speechTokenizerContentIdentity: speechTokenizerContentIdentity,
                internalDiagnosticsAvailable: RuntimeDebugGate.internalDiagnosticsAvailable
            )
        }
    }

    @concurrent nonisolated private static func recordDiagnosticEvent(
        _ name: String,
        details: [String: String],
        appSupportDirectoryURL: URL?
    ) async {
        guard TelemetryGate.resolvedEnabled else { return }
        await NativeDiagnosticEventJSONLWriter.shared.record(
            name: name,
            details: details,
            appSupportDirectoryURL: appSupportDirectoryURL
        )
    }
}

/// CORE-16: saved-voice audio reads the engine keeps off the main actor: one
/// header read (`AVAudioFile`) per saved voice when listing, and the signal of
/// one clip's opening when a voice is enrolled.
private enum SavedVoiceAudioReads {
    @concurrent
    static func enrollmentQualityWarnings(forOriginalAt path: String) async -> [String] {
        MLXTTSEngine.enrollmentReferenceQualityWarnings(forOriginalAt: path)
    }

    @concurrent
    static func preparedVoices(from records: [PreparedVoiceStorageRecord]) async -> [PreparedVoice] {
        records.map(MLXTTSEngine.preparedVoice(from:))
    }
}

private actor NativeDiagnosticEventJSONLWriter {
    static let shared = NativeDiagnosticEventJSONLWriter()

    private let encoder: JSONEncoder
    private let dateFormatter = ISO8601DateFormatter()

    private init() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
    }

    func record(
        name: String,
        details: [String: String],
        appSupportDirectoryURL: URL?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (name, details, appSupportDirectoryURL, environment)
        return
        #else
        guard NativeTelemetryMode.current(environment: environment) != .off,
              TelemetryGate.resolvedEnabled else {
            return
        }
        guard let appSupportDirectoryURL else {
            return
        }
        guard let runID = Self.safeRunID(from: environment["QVOICE_IOS_DEVICE_RUN_ID"]) else {
            return
        }

        let diagnosticsDirectory = appSupportDirectoryURL
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
        let url = diagnosticsDirectory.appendingPathComponent("native-events.jsonl", isDirectory: false)
        let record = NativeDiagnosticEventRecord(
            event: name,
            recordedAt: dateFormatter.string(from: Date()),
            processUptimeSeconds: ProcessInfo.processInfo.systemUptime,
            runID: runID,
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "unknown",
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            processName: ProcessInfo.processInfo.processName,
            // Loader and runtime events name prepared and source model
            // directories by absolute path (AUD-08).
            details: DiagnosticPrivacy.redactedDetails(details)
        )

        do {
            try FileManager.default.createDirectory(
                at: diagnosticsDirectory,
                withIntermediateDirectories: true
            )
            var data = try encoder.encode(record)
            data.append(0x0A)
            try append(data, to: url)
        } catch {
            print("[NativeDiagnosticEventJSONLWriter] Could not write native event '\(name)': \(DiagnosticPrivacy.summary(of: error))")
        }
        #endif
    }

    private func append(_ data: Data, to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
    }

    private static func safeRunID(from rawValue: String?) -> String? {
        guard let rawValue = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty else {
            return nil
        }
        let safe = rawValue.map { character -> Character in
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                return character
            }
            return "_"
        }
        .reduce(into: "") { $0.append($1) }
        return safe.isEmpty ? nil : safe
    }
}

private struct NativeDiagnosticEventRecord: Codable {
    let event: String
    let recordedAt: String
    let processUptimeSeconds: Double
    let runID: String
    let bundleIdentifier: String
    let processIdentifier: Int32
    let processName: String
    let details: [String: String]
}

final class DiagnosticAppSupportBox: Sendable {
    private let storage = Mutex<URL?>(nil)

    var url: URL? {
        get {
            storage.withLock { $0 }
        }
        set {
            storage.withLock { $0 = newValue }
        }
    }
}

/// BG-01: proactive operations that run one after another. A newer operation
/// waits for the running one instead of cancelling it: a cancelled prompt
/// prebuild still holds the engine's proactive lease until its next
/// cancellation point, so the newer one would be refused and both prompts lost.
/// Cancelling the chain cancels every operation in it.
@MainActor
final class ProactiveTaskChain {
    private var tail: Task<Void, Never>?

    func append(_ operation: @escaping @MainActor () async -> Void) {
        let previous = tail
        tail = Task { @MainActor in
            await withTaskCancellationHandler {
                await previous?.value
            } onCancel: {
                previous?.cancel()
            }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    /// The cancelled tail stays: an operation appended later waits for the
    /// cancelled ones to wind down, then runs.
    func cancelAll() {
        tail?.cancel()
    }

    /// Waits for the operations appended so far to settle.
    func settle() async {
        await tail?.value
    }
}

#if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
extension MLXTTSEngine: StartupReliabilityCodecReplaying, StartupReliabilityRuntimeOwnershipReporting {}
#endif
