import Combine
import Foundation
import OSLog
import QwenVoiceCore
import VocelloSharedPolicies

extension Notification.Name {
    static let ttsEngineMemoryContextDidChange = Notification.Name("TTSEngineStoreMemoryContextDidChange")
}

enum IOSNativeDeviceFeatureGate {
    static func unsupportedReason(for mode: GenerationMode) -> String? {
        switch mode {
        case .custom, .design, .clone:
            return nil
        }
    }

    static func isModeSupported(
        _ mode: GenerationMode,
        declaredModes: Set<GenerationMode>
    ) -> Bool {
        declaredModes.contains(mode) && unsupportedReason(for: mode) == nil
    }

    static func unavailableMessage(for model: ModelDescriptor) -> String? {
        unsupportedReason(for: model.mode)
    }

    static func allowsModelDownloads(for model: ModelDescriptor) -> Bool {
        model.iosDownloadEligible && unavailableMessage(for: model) == nil
    }
}

@MainActor
final class TTSEngineStore: nonisolated ObservableObject, TTSEngine {
    private static let memoryLogger = Logger(
        subsystem: "com.patricedery.vocello",
        category: "MemoryGuard"
    )

    @Published private(set) var loadState: EngineLoadState = .idle
    @Published private(set) var clonePreparationState: ClonePreparationState = .idle
    @Published private(set) var latestEvent: GenerationEvent?
    @Published private(set) var hasActiveGeneration = false
    /// Held across multi-take work (a long-form project run: segments, QC,
    /// assembly) so the fixed-refresh glass performance gate stays engaged for
    /// the whole run instead of flickering between segments. Mirrors the macOS
    /// `TTSEngineStore.hasSustainedPerformanceActivity` refcount.
    @Published private(set) var hasSustainedPerformanceActivity = false
    @Published private(set) var engineLifecycleState: EngineLifecycleState = .idle

    /// Combined performance-activity signal for the flip-scoped root-shell
    /// gate model (IUI-5 P2, mirroring the macOS `performanceActivityUpdates`).
    /// Emits the new value on every underlying publish; subscribers dedupe.
    var performanceActivityUpdates: AnyPublisher<Bool, Never> {
        $hasActiveGeneration
            .combineLatest($hasSustainedPerformanceActivity)
            .map { $0 || $1 }
            .eraseToAnyPublisher()
    }

    /// Imperative bridge for shells that must react to engine state without
    /// observing this whole object in a view body (the macOS root shell
    /// subscribes with `onReceive`; W1-D/W2-A). Fires once per applied
    /// frontend-state change, after the published properties are updated.
    let snapshotUpdates = PassthroughSubject<TTSEngineFrontendState, Never>()

    let modelRegistry: any ModelRegistry
    let supportsSavedVoiceMutation: Bool
    let supportsModelManagementMutation: Bool
    let supportedModes: Set<GenerationMode>

    var isReady: Bool { frontendState.isReady && !runtimeReleaseInFlight }
    var runtimeReleaseInFlight: Bool { generationOwnership.runtimeReleaseInFlight }
    var visibleErrorMessage: String? { frontendState.visibleErrorMessage }
    var preferredParallelBatchSize: Int { backend.preferredParallelBatchSize }
    var supportsFastHibernation: Bool { backend.supportsFastHibernation }
    var isModelHibernated: Bool { frontendState.isModelHibernated }
    /// Whether the engine has proactive loads, clone priming, or resident weights
    /// that require a finite `UIBackgroundTask` to cancel/unload cleanly before
    /// iOS suspends the process (RB-04). Tracks `inFlightPreparationDepth` too
    /// because cold `ensureModelLoadedIfNeeded` leaves `loadState == .idle`
    /// while `runtime.loadModel` is suspended on the GPU.
    var hasInFlightPreparationOrLoadedModel: Bool {
        IOSBackgroundGenerationPolicy.requiresBackgroundReleaseTime(
            loadState: loadState,
            clonePreparationState: clonePreparationState,
            hasInFlightPreparation: inFlightPreparationDepth > 0,
            isModelHibernated: frontendState.isModelHibernated
        )
    }
    private(set) var frontendState: TTSEngineFrontendState
    private var inFlightPreparationDepth = 0

    private let backend: AnyTTSEngineBackend
    private let memoryBudgetPolicy: IOSMemoryBudgetPolicy
    private let memorySnapshotProvider: @Sendable () -> IOSMemorySnapshot
    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
    private let diagnosticsRecorder: IOSDeviceDiagnosticsRecorder?
    #endif
    private(set) var latestMemoryContext: IOSMemoryContext
    private var changeObserver: AnyCancellable?
    /// Single authority for generation admission, completion, the post-cancellation release and
    /// the critical-memory claim. Every write goes through it; `hasActiveGeneration` mirrors the
    /// held scope at the same statements as before and is additionally raised by backend
    /// activity in `syncFromSnapshot`.
    private var generationOwnership = IOSGenerationOwnershipAuthority()
    private var activeGenerationDepth: Int { generationOwnership.activeGenerationDepth }
    private var criticalMemoryActionInFlight: Bool { generationOwnership.criticalMemoryActionInFlight }
    private var sustainedPerformanceDepth = 0
    private var lastForwardedChunkIdentity: GenerationChunkDeliveryIdentity?
    private var activeGenerationMemoryGuardTask: Task<Void, Never>?
    private var activeGenerationPeakMemoryContext: IOSMemoryContext?
    private var lastLoggedMemoryBand: IOSMemoryPressureBand?
    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
    private var debugForceCriticalOnceArmed = false
    #endif
    /// Sustained-load thermal policy (roadmap P3): serious/critical thermal state
    /// gates PROACTIVE warm work (prewarm, clone priming) so the device can cool
    /// between takes. A take itself is never thermally blocked here. A
    /// long-form run waits between its segments while the device is hot
    /// (`LongFormHeatPause`, the maintainer's decision of 2026-11-10, RF-48);
    /// that is the run's own policy, not this gate's.
    /// `QVOICE_IOS_THERMAL_GATE=off` disables the gate.
    private var latestThermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    /// nonisolated(unsafe): written once during MainActor init, read only in deinit
    /// (when no other references remain) — satisfies strict concurrency for the
    /// non-Sendable NSObjectProtocol token.
    nonisolated(unsafe) private var thermalObserverToken: NSObjectProtocol?

    init(
        backend: AnyTTSEngineBackend,
        memoryBudgetPolicy: IOSMemoryBudgetPolicy = .iPhoneShippingDefault,
        memorySnapshotProvider: @escaping @Sendable () -> IOSMemorySnapshot = { IOSMemorySnapshot.capture(role: .app) }
    ) {
        self.backend = backend
        self.memoryBudgetPolicy = memoryBudgetPolicy
        self.memorySnapshotProvider = memorySnapshotProvider
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        self.diagnosticsRecorder = IOSDeviceDiagnosticsRecorder.makeIfEnabled()
        #endif
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
        // Runtime test knob (off unless QVOICE_IOS_MEMORY_GUARD_FORCE_CRITICAL_ONCE is set).
        // Compiled out of shipping iOS builds (Guideline 2.5.19).
        self.debugForceCriticalOnceArmed = Self.debugForceCriticalOnceEnabled()
        #endif
        let initialAppSnapshot = memorySnapshotProvider()
        self.latestMemoryContext = memoryBudgetPolicy.context(
            appSnapshot: initialAppSnapshot,
            reason: "init",
            source: "store"
        )
        self.modelRegistry = backend.modelRegistry
        self.supportsSavedVoiceMutation = backend.supportsSavedVoiceMutation
        self.supportsModelManagementMutation = backend.supportsModelManagementMutation
        self.supportedModes = backend.supportedModes
        let initialSnapshot = backend.snapshot()
        self.frontendState = initialSnapshot.withoutPreviewAudioPayload()
        syncFromSnapshot(initialSnapshot)
        applyMemoryPolicyContext(latestMemoryContext, notify: false)
        changeObserver = backend.stateDidChange
            .sink { [weak self] in
                Task { @MainActor [weak self] in
                    self?.syncFromBackend()
                }
            }
        startThermalObservation()
    }

    deinit {
        activeGenerationMemoryGuardTask?.cancel()
        if let thermalObserverToken = unsafe thermalObserverToken {
            NotificationCenter.default.removeObserver(thermalObserverToken)
        }
    }

    /// Track `ProcessInfo.thermalState` transitions: record them to diagnostics
    /// (they explain sustained-load RTF sag in pulled telemetry) and feed the
    /// proactive-warm gate. Recording is diagnostics-gated; the gate is always on
    /// unless QVOICE_IOS_THERMAL_GATE=off.
    private func startThermalObservation() {
        unsafe thermalObserverToken = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let state = ProcessInfo.processInfo.thermalState
                let previous = self.latestThermalState
                self.latestThermalState = state
                guard state != previous else { return }
                #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
                self.diagnosticsRecorder?.recordAction(
                    event: "thermal_state_changed",
                    reason: Self.thermalLabel(state),
                    context: self.latestMemoryContext,
                    message: "thermal \(Self.thermalLabel(previous)) → \(Self.thermalLabel(state))"
                )
                #endif
            }
        }
    }

    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
    #endif

    private var thermalAllowsProactiveWarm: Bool {
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
        if RuntimeDebugGate.value(for: "QVOICE_IOS_THERMAL_GATE") == "off" {
            return true
        }
        #endif
        switch latestThermalState {
        case .serious, .critical: return false
        default: return true
        }
    }

    /// Drain only the active generation's bounded stream. Per-generation
    /// subscriptions prevent stale chunks from a prior request from reaching
    /// live playback and let the engine account for every dropped event.
    private func chunkForwardingTask(for request: GenerationRequest) -> Task<Void, Never>? {
        guard let generationID = request.generationID,
              let events = backend.events(for: generationID) else {
            return nil
        }
        return Task { @MainActor [weak self] in
            for await event in events {
                guard let self else { return }
                guard case .chunk(let chunk) = event else { continue }
                guard chunk.previewAudio != nil || chunk.chunkPath != nil || chunk.isFinal else { continue }
                NotificationCenter.default.post(
                    name: .generationChunkReceived,
                    object: self,
                    userInfo: [
                        "chunk": chunk,
                        "generationID": chunk.generationID as Any,
                        "requestID": chunk.requestID as Any,
                        "title": chunk.title,
                        "chunkPath": chunk.chunkPath as Any,
                        "streamSessionDirectory": chunk.streamSessionDirectory as Any,
                        "cumulativeDurationSeconds": chunk.cumulativeDurationSeconds as Any,
                    ]
                )
            }
        }
    }

    func supportsMode(_ mode: GenerationMode) -> Bool {
        IOSNativeDeviceFeatureGate.isModeSupported(mode, declaredModes: supportedModes)
    }

    func start() {
        backend.start()
        syncFromBackend()
    }

    func stop() {
        stopActiveGenerationMemoryGuard(reason: "store_stop")
        backend.stop()
        syncFromBackend()
    }

    func initialize(appSupportDirectory: URL) async throws {
        try await backend.initialize(appSupportDirectory)
        syncFromBackend()
        await refreshMemoryContext(reason: "initialize", source: "store")
        notifyMemoryContextDidChange()
    }

    func ping() async throws -> Bool {
        let result = try await backend.ping()
        syncFromBackend()
        return result
    }

    func supportDecision(for request: GenerationRequest) -> GenerationSupportDecision {
        if let reason = IOSNativeDeviceFeatureGate.unsupportedReason(for: request.mode) {
            return .unsupported(reason: reason)
        }
        guard supportsMode(request.mode) else {
            return .unsupported(reason: "Voice Cloning requires more available memory on this device.")
        }
        return backend.supportDecision(for: request)
    }

    func loadModel(id: String) async throws {
        inFlightPreparationDepth += 1
        defer { inFlightPreparationDepth -= 1 }
        try await guardModelAdmission(shouldSurfaceError: false, reason: "load_model")
        try await backend.loadModel(id: id)
        syncFromBackend()
        await refreshMemoryContext(reason: "load_model_complete", source: "store")
        notifyMemoryContextDidChange()
    }

    func unloadModel() async throws {
        try await backend.unloadModel()
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordAction(
            event: "unload_model",
            reason: "explicit_unload",
            context: latestMemoryContext
        )
        #endif
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    func hibernateModel(reason: String) async {
        await backend.hibernateModel(reason: reason)
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordAction(
            event: "hibernate_model",
            reason: reason,
            context: latestMemoryContext
        )
        #endif
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    func prepareAudio(_ request: AudioPreparationRequest) async throws -> AudioNormalizationResult {
        let result = try await backend.prepareAudio(request)
        syncFromBackend()
        return result
    }

    func ensureModelLoadedIfNeeded(id: String) async {
        guard await allowsProactiveWarmOperations(reason: "ensure_model_loaded") else { return }
        inFlightPreparationDepth += 1
        defer { inFlightPreparationDepth -= 1 }
        await backend.ensureModelLoadedIfNeeded(id: id)
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    func prewarmModelIfNeeded(for request: GenerationRequest) async {
        guard await allowsProactiveWarmOperations(reason: "prewarm_model") else { return }
        inFlightPreparationDepth += 1
        defer { inFlightPreparationDepth -= 1 }
        await backend.prewarmModelIfNeeded(for: request)
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    func prefetchInteractiveReadinessIfNeeded(
        for request: GenerationRequest
    ) async -> InteractivePrefetchDiagnostics? {
        guard await allowsProactiveWarmOperations(reason: "prefetch_interactive_readiness") else { return nil }
        inFlightPreparationDepth += 1
        defer { inFlightPreparationDepth -= 1 }
        let diagnostics = await backend.prefetchInteractiveReadinessIfNeeded(for: request)
        syncFromBackend()
        notifyMemoryContextDidChange()
        return diagnostics
    }

    func ensureCloneReferencePrimed(modelID: String, reference: CloneReference) async throws {
        guard supportsMode(.clone) else { return }
        guard await allowsProactiveWarmOperations(reason: "clone_reference_prime") else { return }
        inFlightPreparationDepth += 1
        defer { inFlightPreparationDepth -= 1 }
        try await backend.ensureCloneReferencePrimed(modelID: modelID, reference: reference)
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    func cancelClonePreparationIfNeeded() async {
        await backend.cancelClonePreparationIfNeeded()
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    /// BG-01: whether the scene is active. iOS refuses GPU work from the
    /// background, and Apple directs apps to stop submitting it once they
    /// deactivate, so proactive model work (loads, warms, clone priming, the
    /// prompt prebuild) starts only while the scene is active and the last
    /// teardown has returned. Scene changes synchronously revoke permission
    /// before launching cleanup. The Mac app stays active.
    private(set) var isForegroundActive = true

    private var proactiveCleanupDepth = 0
    private var allowsForegroundWork: Bool {
        isForegroundActive && proactiveCleanupDepth == 0 && !generationOwnership.runtimeReleaseInFlight
    }

    func beginRuntimeRelease() -> UInt64 {
        objectWillChange.send()
        let hold = generationOwnership.beginRuntimeRelease()
        backend.setAllowsProactiveWarmOperations(false)
        return hold
    }

    func endRuntimeRelease(_ hold: UInt64) {
        objectWillChange.send()
        generationOwnership.endRuntimeRelease(hold)
        applyForegroundPermit()
    }

    private func applyForegroundPermit() {
        backend.setAllowsProactiveWarmOperations(
            allowsForegroundWork && memoryBudgetPolicy.allowsProactiveWarmOperations(for: latestMemoryContext.pressureBand)
        )
    }

    /// Capture the transition on the scene's main-actor turn. A delayed
    /// deactivation task must never turn off a later foreground permit.
    @discardableResult
    func setForegroundActive(_ active: Bool) -> Task<Void, Never>? {
        guard updateForegroundPermit(active), !active else { return nil }
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordAction(
            event: "proactive_work_cancelled",
            reason: "not_foreground",
            context: latestMemoryContext
        )
        #endif
        // Inactivity alone revokes only proactive work. A foreground exit
        // claims its own release hold before this call.
        proactiveCleanupDepth += 1
        return Task { @MainActor in
            defer {
                proactiveCleanupDepth -= 1
                applyForegroundPermit()
            }
            await cancelProactiveModelWork()
        }
    }

    /// BG-01: the permit at engine start. The store starts permitted, so an
    /// engine started in the background (a relaunch for the download relay, or
    /// a user who left during startup) has missed the phase changes that would
    /// have turned it off. A launch passing through `.inactive` keeps it: the
    /// next change, to active or to the background, settles it. Nothing
    /// proactive runs before the start, so nothing is cancelled.
    func applyLaunchForegroundState(isInBackground: Bool) {
        if isInBackground {
            updateForegroundPermit(false)
        }
    }

    @discardableResult
    private func updateForegroundPermit(_ active: Bool) -> Bool {
        guard isForegroundActive != active else { return false }
        isForegroundActive = active
        applyForegroundPermit()
        return true
    }

    /// BG-01: stops the clone prime and the prompt prebuild without touching a
    /// running take's state (the engine's own implementation; B-10).
    func cancelProactiveModelWork() async {
        await backend.cancelProactiveModelWork()
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    func cancelActiveGeneration(reason: GenerationCancellationReason = .user) async throws {
        try await backend.cancelActiveGeneration(reason: reason)
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        // Run-scoped device diagnostics only (inert otherwise): the typed
        // reason once the barrier has returned, which the foreground-exit
        // proof reads back.
        diagnosticsRecorder?.recordAction(
            event: "generation_cancel_barrier_returned",
            reason: reason.rawValue,
            context: nil
        )
        #endif
        // The backend call is the terminal barrier. Keep ownership intact if
        // it throws so no observer can mistake a cancellation request for
        // proven compute termination and begin trimming live MLX state.
        // A store-owned critical-memory action also retains ownership after
        // this barrier until its awaited full unload completes.
        guard generationOwnership.releaseGenerationAfterCancellationBarrier() else {
            syncFromBackend()
            notifyMemoryContextDidChange()
            return
        }
        hasActiveGeneration = false
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    /// Handles an application-level critical-memory notification through the
    /// same store-owned terminal barrier used by the active-generation guard.
    /// Callers must not perform a second trim or release generation ownership.
    func performCriticalMemoryPressureRelief(reason: String) async -> CriticalMemoryReliefOutcome {
        let requiresCancellation = hasActiveGeneration
        guard beginCriticalMemoryAction() else { return .alreadyInFlight }
        let context = await refreshMemoryContext(reason: reason, source: "app_pressure")
        return await enforceCriticalMemoryContext(
            context,
            actionAlreadyClaimed: true,
            requiresCancellation: requiresCancellation
        )
    }

    func generate(_ request: GenerationRequest) async throws -> GenerationResult {
        if case .unsupported(let reason) = supportDecision(for: request) {
            throw MLXTTSEngineError.unsupportedRequest(reason)
        }
        // PA-17: refuse clone generation without recorded consent before any
        // ownership, memory admission, cold-unload or event subscription work.
        try backend.admitVoiceCloning(for: request)
        guard generationOwnership.admitsGeneration(hasActiveGeneration: hasActiveGeneration) else {
            throw MLXTTSEngineError.generationAdmissionRefused(.engineBusy)
        }
        let epoch = generationOwnership.runtimeReleaseEpoch
        try await guardModelAdmission(shouldSurfaceError: true, reason: "generation_admission")
        // Admission captures live memory asynchronously. Revalidate ownership
        // because a critical-pressure action may have claimed the runtime while
        // that snapshot was in flight.
        guard epoch == generationOwnership.runtimeReleaseEpoch,
              generationOwnership.admitsGeneration(hasActiveGeneration: hasActiveGeneration) else {
            throw MLXTTSEngineError.generationAdmissionRefused(.releasingMemory)
        }
        generationOwnership.enterGeneration()
        hasActiveGeneration = generationOwnership.ownsGenerationScope
        startActiveGenerationMemoryGuard(reason: "generation_active")
        defer {
            switch generationOwnership.completeGeneration() {
            case .retainedByCriticalMemoryAction:
                // The memory-guard task owns this generation scope until its
                // cancellation barrier and awaited full unload both finish.
                // Cancelling that task here would make the UI appear idle
                // while MLX state is still being released.
                syncFromBackend()
            case .released:
                stopActiveGenerationMemoryGuard(reason: "generation_finished")
                logActiveGenerationPeakMemoryContext()
                activeGenerationPeakMemoryContext = nil
                hasActiveGeneration = generationOwnership.ownsGenerationScope
                syncFromBackend()
            }
        }

        // The physical-device XCUITest benchmark uses the shared debug policy
        // to guarantee the first Custom and Design cells are genuinely cold.
        // Consume it immediately before generation so any earlier production
        // warm work cannot silently change the recorded matrix classification.
        if BenchForceColdPolicy.shouldUnloadBeforeGeneration {
            try await unloadModel()
        }

        let request = request.generationID == nil
            ? request.withGenerationID(UUID())
            : request
        let chunkForwardingTask = chunkForwardingTask(for: request)
        let result: GenerationResult
        do {
            result = try await backend.generate(request)
            await chunkForwardingTask?.value
        } catch {
            if error is VoiceCloningConsentRequiredError {
                // Consent was withdrawn during admission and the backend refused the
                // request, so the engine never opened this generation's event stream
                // and it will never deliver a terminal event: stop the drain instead.
                chunkForwardingTask?.cancel()
            }
            await chunkForwardingTask?.value
            throw error
        }
        let postGenerationContext = await refreshMemoryContext(reason: "post_generation", source: "store")
        let postGenerationBand = postGenerationContext.pressureBand
        if let trimLevel = memoryBudgetPolicy.postGenerationTrimLevel(for: postGenerationBand) {
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            diagnosticsRecorder?.recordAction(
                event: "post_generation_trim",
                reason: "post_generation_\(postGenerationBand.rawValue)",
                context: postGenerationContext,
                trimLevel: trimLevel
            )
            #endif
            await backend.trimMemory(
                level: trimLevel,
                reason: "post_generation_\(postGenerationBand.rawValue)"
            )
        }
        syncFromBackend()
        notifyMemoryContextDidChange()
        return result
    }

    func generateBatch(
        _ requests: [GenerationRequest],
        onSegmentCompleted: (@MainActor @Sendable (Int, GenerationResult) async throws -> Void)? = nil
    ) async throws -> [GenerationResult] {
        guard !requests.isEmpty else { return [] }
        try GenerationRequest.validateBatchDestinations(requests)
        guard requests.count > 1, preferredParallelBatchSize > 1 else {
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

        for request in requests {
            if case .unsupported(let reason) = supportDecision(for: request) {
                throw MLXTTSEngineError.unsupportedRequest(reason)
            }
            try backend.admitVoiceCloning(for: request)
        }
        guard generationOwnership.admitsGeneration(hasActiveGeneration: hasActiveGeneration) else {
            throw MLXTTSEngineError.generationAdmissionRefused(.engineBusy)
        }
        let epoch = generationOwnership.runtimeReleaseEpoch
        try await guardModelAdmission(shouldSurfaceError: true, reason: "generation_batch_admission")
        guard epoch == generationOwnership.runtimeReleaseEpoch,
              generationOwnership.admitsGeneration(hasActiveGeneration: hasActiveGeneration) else {
            throw MLXTTSEngineError.generationAdmissionRefused(.releasingMemory)
        }
        generationOwnership.enterGeneration()
        hasActiveGeneration = generationOwnership.ownsGenerationScope
        startActiveGenerationMemoryGuard(reason: "generation_batch_active")
        defer {
            switch generationOwnership.completeGeneration() {
            case .retainedByCriticalMemoryAction:
                syncFromBackend()
            case .released:
                stopActiveGenerationMemoryGuard(reason: "generation_batch_finished")
                logActiveGenerationPeakMemoryContext()
                activeGenerationPeakMemoryContext = nil
                hasActiveGeneration = generationOwnership.ownsGenerationScope
                syncFromBackend()
            }
        }

        if BenchForceColdPolicy.shouldUnloadBeforeGeneration {
            try await unloadModel()
        }

        let normalizedRequests = requests.map { request in
            request.generationID == nil ? request.withGenerationID(UUID()) : request
        }
        let seg0ChunkForwardingTask = chunkForwardingTask(for: normalizedRequests[0])
        let results: [GenerationResult]
        do {
            results = try await backend.generateBatch(
                normalizedRequests,
                onSegmentCompleted: onSegmentCompleted
            )
            await seg0ChunkForwardingTask?.value
        } catch {
            // Always cancel the segment-0 chunk drainer once `backend.generateBatch`
            // has unwound on error: pre-loop cancellation, mixed-model fallback, or
            // a mock backend may throw before yielding a terminal event on id0.
            seg0ChunkForwardingTask?.cancel()
            await seg0ChunkForwardingTask?.value
            throw error
        }

        let postGenerationContext = await refreshMemoryContext(reason: "post_generation_batch", source: "store")
        let postGenerationBand = postGenerationContext.pressureBand
        if let trimLevel = memoryBudgetPolicy.postGenerationTrimLevel(for: postGenerationBand) {
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            diagnosticsRecorder?.recordAction(
                event: "post_generation_trim",
                reason: "post_generation_batch_\(postGenerationBand.rawValue)",
                context: postGenerationContext,
                trimLevel: trimLevel
            )
            #endif
            await backend.trimMemory(
                level: trimLevel,
                reason: "post_generation_batch_\(postGenerationBand.rawValue)"
            )
        }
        syncFromBackend()
        notifyMemoryContextDidChange()
        return results
    }

    func listPreparedVoices() async throws -> [PreparedVoice] {
        let voices = try await backend.listPreparedVoices()
        syncFromBackend()
        return voices
    }

    func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?
    ) async throws -> PreparedVoiceCandidate {
        let candidate = try await backend.preparePreparedVoiceCandidate(
            name: name,
            audioPath: audioPath,
            transcript: transcript,
            replacingVoiceID: replacingVoiceID
        )
        syncFromBackend()
        return candidate
    }

    func preparePreparedVoiceCandidate(
        name: String,
        audioPath: String,
        transcript: String?,
        replacingVoiceID: String?,
        enrollmentMetadata: PreparedVoiceEnrollmentMetadata?
    ) async throws -> PreparedVoiceCandidate {
        let candidate = try await backend.preparePreparedVoiceCandidate(
            name: name,
            audioPath: audioPath,
            transcript: transcript,
            replacingVoiceID: replacingVoiceID,
            enrollmentMetadata: enrollmentMetadata
        )
        syncFromBackend()
        return candidate
    }

    func commitPreparedVoiceCandidate(id: UUID) async throws -> PreparedVoice {
        let voice = try await backend.commitPreparedVoiceCandidate(id: id)
        syncFromBackend()
        return voice
    }

    func discardPreparedVoiceCandidate(id: UUID) async throws {
        try await backend.discardPreparedVoiceCandidate(id: id)
        syncFromBackend()
    }

    /// F-01: discards the candidate of a saved-voice surface that has closed.
    /// Nothing is left to show a failure to, and the store finishes a discard
    /// it could not do now on its next operation.
    func discardAbandonedPreparedVoiceCandidate(id: UUID) async {
        await backend.discardAbandonedPreparedVoiceCandidate(id: id)
        syncFromBackend()
    }

    func enrollPreparedVoice(name: String, audioPath: String, transcript: String?) async throws -> PreparedVoice {
        let voice = try await backend.enrollPreparedVoice(name: name, audioPath: audioPath, transcript: transcript)
        syncFromBackend()
        return voice
    }

    func deletePreparedVoice(id: String) async throws {
        try await backend.deletePreparedVoice(id: id)
        syncFromBackend()
    }

    // Protocol conformance only: the iPhone UI deliberately exposes no file-import
    // control (references come from the microphone or a saved Voice Design voice);
    // the headless fixture-enrollment diagnostics stage files directly instead.
    func importReferenceAudio(from sourceURL: URL) throws -> ImportedReferenceAudio {
        try backend.importReferenceAudio(from: sourceURL)
    }


    func exportGeneratedAudio(from sourceURL: URL, to destinationURL: URL) throws -> ExportedDocument {
        try backend.exportGeneratedAudio(from: sourceURL, to: destinationURL)
    }

    func beginSustainedPerformanceActivity() {
        sustainedPerformanceDepth += 1
        hasSustainedPerformanceActivity = true
    }

    func endSustainedPerformanceActivity() {
        sustainedPerformanceDepth = max(sustainedPerformanceDepth - 1, 0)
        hasSustainedPerformanceActivity = sustainedPerformanceDepth > 0
    }

    func clearGenerationActivity() {
        backend.clearGenerationActivity()
        syncFromBackend()
    }

    func clearVisibleError() {
        backend.clearVisibleError()
        syncFromBackend()
    }

    func setVisibleError(_ message: String?) {
        backend.setVisibleError(message)
        syncFromBackend()
    }

    nonisolated var memoryIndicatorBudgetPolicy: IOSMemoryBudgetPolicy {
        memoryBudgetPolicy
    }

    nonisolated var memoryIndicatorSnapshotProvider: @Sendable () -> IOSMemorySnapshot {
        memorySnapshotProvider
    }

    nonisolated func currentMemorySnapshot() -> IOSMemorySnapshot {
        memorySnapshotProvider()
    }

    func currentMemoryContext() -> IOSMemoryContext {
        latestMemoryContext
    }

    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
    /// Gated diagnostic snapshot for the startup reliability runner. The
    /// returned value contains only bounded state and memory scalars.
    func startupReliabilityQuiescenceSample(
        sequence: Int
    ) async -> IOSUnloadQuiescenceSample {
        let context = await refreshMemoryContext(
            reason: "startup_reliability_quiescence",
            source: "diagnostic_runner"
        )
        let ownership = await backend.startupReliabilityRuntimeOwnershipSnapshot()
        return IOSUnloadQuiescenceSample(
            sequence: sequence,
            capturedAtUptimeSeconds: ProcessInfo.processInfo.systemUptime,
            mlx: NativeMemoryPolicyResolver.snapshot(),
            process: context.appSnapshot,
            hasActiveGeneration: hasActiveGeneration,
            criticalMemoryActionInFlight: criticalMemoryActionInFlight,
            modelOperationInFlight: ownership.modelOperationInFlight,
            generationReservationInFlight: ownership.generationReservationInFlight,
            loadedModelID: loadState.currentModelID,
            engineLifecycle: engineLifecycleState.rawValue
        )
    }

    func replayStartupReliabilityCodecTrace(
        request: GenerationRequest,
        frames: [[Int32]],
        incrementalRanges: [StartupReliabilityCodecFrameRange]
    ) async throws -> StartupReliabilityCodecReplayResult {
        guard !hasActiveGeneration, !criticalMemoryActionInFlight else {
            throw MLXTTSEngineError.generationFailed(
                "The runtime is not idle for startup-reliability codec replay."
            )
        }
        let result = try await backend.replayStartupReliabilityCodecTrace(
            request: request,
            frames: frames,
            incrementalRanges: incrementalRanges
        )
        syncFromBackend()
        return result
    }
    #endif

    @discardableResult
    func refreshMemoryContext(reason: String, source: String = "store") async -> IOSMemoryContext {
        let previousBand = latestMemoryContext.pressureBand
        let appSnapshot = memorySnapshotProvider()
        // The engine runs IN-PROCESS (commit 7822a8a), so a context measures this single
        // app process. The old double-count failure mode — sampling the app twice (once as
        // the now-removed "engine extension") and tripping the aggregate-critical threshold
        // at ~2× the real footprint — is structurally gone.
        let context = memoryBudgetPolicy.context(
            appSnapshot: appSnapshot,
            reason: reason,
            source: source
        )
        let effectiveContext = contextApplyingDebugForcedBand(context)
        applyMemoryPolicyContext(effectiveContext)
        if previousBand != effectiveContext.pressureBand {
            await backend.recordMemoryBudgetTransition(
                from: previousBand,
                to: effectiveContext.pressureBand,
                reason: reason
            )
        }
        return effectiveContext
    }

    @discardableResult
    func refreshMemoryPolicy() -> IOSMemoryPressureBand {
        let context = memoryBudgetPolicy.context(
            appSnapshot: currentMemorySnapshot(),
            reason: "refresh_memory_policy",
            source: "store"
        )
        let effectiveContext = contextApplyingDebugForcedBand(context)
        applyMemoryPolicyContext(effectiveContext)
        return effectiveContext.pressureBand
    }

    func trimMemory(level: NativeMemoryTrimLevel, reason: String) async {
        await backend.trimMemory(level: level, reason: reason)
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordAction(
            event: "trim_memory",
            reason: reason,
            context: latestMemoryContext,
            trimLevel: level
        )
        #endif
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    func recordApplicationMemoryWarning(reason: String) async {
        await backend.recordApplicationMemoryWarning(reason: reason)
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordAction(
            event: "application_memory_warning",
            reason: reason,
            context: latestMemoryContext
        )
        #endif
    }

    private func notifyMemoryContextDidChange() {
        NotificationCenter.default.post(name: .ttsEngineMemoryContextDidChange, object: self)
    }

    private func syncFromBackend() {
        let snapshot = backend.snapshot()
        syncFromSnapshot(snapshot)
    }

    private func syncFromSnapshot(_ snapshot: TTSEngineFrontendState) {
        let rawLatestEvent = snapshot.latestEvent
        let retainedLatestEvent: GenerationEvent?
        if case .chunk = rawLatestEvent {
            // Streaming chunks are forwarded below through NotificationCenter
            // for playback. Publishing each one through this app-wide
            // ObservableObject invalidates every screen that observes engine
            // readiness, even when only the player needs the audio chunk.
            retainedLatestEvent = latestEvent
        } else {
            retainedLatestEvent = rawLatestEvent?.withoutPreviewAudioPayload()
        }
        let retainedSnapshot = TTSEngineFrontendState(
            isReady: snapshot.isReady,
            lifecycleState: snapshot.lifecycleState,
            loadState: snapshot.loadState,
            clonePreparationState: snapshot.clonePreparationState,
            latestEvent: retainedLatestEvent,
            visibleErrorMessage: snapshot.visibleErrorMessage,
            unloadEpoch: snapshot.unloadEpoch,
            isModelHibernated: snapshot.isModelHibernated
        )

        let frontendStateChanged = frontendState != retainedSnapshot
        if frontendStateChanged {
            frontendState = retainedSnapshot
        }
        if loadState != retainedSnapshot.loadState {
            loadState = retainedSnapshot.loadState
        }
        if clonePreparationState != retainedSnapshot.clonePreparationState {
            clonePreparationState = retainedSnapshot.clonePreparationState
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            // Pair warm-gate observations with the actual phase. Never persist
            // the identity key, which can contain the reference path and text.
            diagnosticsRecorder?.recordAction(
                event: "clone_preparation_state",
                reason: retainedSnapshot.clonePreparationState.phase.rawValue,
                context: latestMemoryContext
            )
            #endif
        }
        if latestEvent != retainedLatestEvent {
            latestEvent = retainedLatestEvent
        }
        if engineLifecycleState != retainedSnapshot.lifecycleState {
            engineLifecycleState = retainedSnapshot.lifecycleState
        }
        let snapshotHasActiveGeneration: Bool
        if case .running(_, let label, _) = retainedSnapshot.loadState,
           label != EngineActivityLabels.preparingVoiceReference {
            snapshotHasActiveGeneration = true
        } else {
            snapshotHasActiveGeneration = false
        }
        let nextHasActiveGeneration = activeGenerationDepth > 0 || snapshotHasActiveGeneration
        if hasActiveGeneration != nextHasActiveGeneration {
            hasActiveGeneration = nextHasActiveGeneration
        }
        applyForegroundPermit()
        // Before the chunk forwarding below, which returns early for a
        // streaming backend (every MLXTTSEngine) and when no new chunk arrived:
        // the bridge fires for every applied change (PA-31).
        if frontendStateChanged {
            snapshotUpdates.send(retainedSnapshot)
        }

        // When the backend exposes its full event stream, a generation-scoped task forwards chunks
        // (with preview PCM intact); the snapshot's `latestEvent` is coalesced + preview-stripped,
        // so skip the lossy snapshot forward to avoid posting payload-less duplicates.
        guard !backend.supportsGenerationEventStreaming else { return }

        guard let latestEvent = rawLatestEvent,
              let chunkIdentity = latestEvent.chunkDeliveryIdentity,
              lastForwardedChunkIdentity != chunkIdentity else {
            return
        }
        lastForwardedChunkIdentity = chunkIdentity

        if case .chunk(let chunk) = latestEvent {
            guard chunk.previewAudio != nil || chunk.chunkPath != nil else { return }
            NotificationCenter.default.post(
                name: .generationChunkReceived,
                object: self,
                userInfo: [
                    "chunk": chunk,
                    "generationID": chunk.generationID as Any,
                    "requestID": chunk.requestID as Any,
                    "title": chunk.title,
                    "chunkPath": chunk.chunkPath as Any,
                    "streamSessionDirectory": chunk.streamSessionDirectory as Any,
                    "cumulativeDurationSeconds": chunk.cumulativeDurationSeconds as Any,
                ]
            )
        }
    }

    private func canAdmitModel(shouldSurfaceError: Bool, reason: String) async -> Bool {
        do {
            try await guardModelAdmission(shouldSurfaceError: shouldSurfaceError, reason: reason)
            return true
        } catch {
            return false
        }
    }

    private func guardModelAdmission(shouldSurfaceError: Bool, reason: String) async throws {
        let context = await refreshMemoryContext(reason: reason, source: "admission")
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordMemoryContext(context, event: "model_admission_observed")
        #endif
        guard memoryBudgetPolicy.allowsModelAdmission(for: context) else {
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            diagnosticsRecorder?.recordAction(
                event: "model_admission_blocked",
                reason: reason,
                context: context
            )
            #endif
            let message = memoryBudgetPolicy.modelAdmissionBlockMessage(
                for: context,
                perProcessAdmissionBand: context.pressureBand,
                allowsAggregateGuardedAdmission: false
            )
            throw TTSEngineError.insufficientMemory(message)
        }
    }

    private func allowsProactiveWarmOperations(reason: String) async -> Bool {
        // BG-01: no proactive GPU work unless the scene is active.
        guard allowsForegroundWork else {
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            diagnosticsRecorder?.recordAction(
                event: "proactive_warm_blocked",
                reason: "\(reason)_not_foreground",
                context: latestMemoryContext
            )
            #endif
            return false
        }
        // Proactive warm + clone-reference priming are otherwise gated by the live memory band
        // (the real safety — see `memoryBudgetPolicy.allowsProactiveWarmOperations`). The
        // former blanket "disabled on Release hardware" default was a pre-entitlement
        // caution that silently blocked clone priming (and prewarm); with the
        // increased-memory entitlement + the band guard, warm when the band is healthy on
        // all build configs. `QVOICE_IOS_DISABLE_PROACTIVE_PREFETCH=1` is an
        // optional escape hatch to force it off (A/B / battery testing).
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
        if RuntimeDebugGate.value(for: "QVOICE_IOS_DISABLE_PROACTIVE_PREFETCH") == "1" {
            diagnosticsRecorder?.recordAction(
                event: "proactive_warm_blocked",
                reason: "\(reason)_env_disabled",
                context: latestMemoryContext,
                message: "Proactive warm disabled via QVOICE_IOS_DISABLE_PROACTIVE_PREFETCH."
            )
            return false
        }
        #endif
        // Sustained-load thermal gate (roadmap P3): don't add prewarm/priming heat
        // when the device is already serious/critical — generation still runs.
        if !thermalAllowsProactiveWarm {
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            diagnosticsRecorder?.recordAction(
                event: "proactive_warm_blocked",
                reason: "\(reason)_thermal_\(Self.thermalLabel(latestThermalState))",
                context: latestMemoryContext,
                message: "Proactive warm blocked by thermal state \(Self.thermalLabel(latestThermalState))."
            )
            #endif
            return false
        }
        let epoch = generationOwnership.runtimeReleaseEpoch
        let context = await refreshMemoryContext(reason: reason, source: "warm_gate")
        guard allowsForegroundWork, generationOwnership.runtimeReleaseEpoch == epoch else { return false }
        let allowed = memoryBudgetPolicy.allowsProactiveWarmOperations(for: context.pressureBand)
        if !allowed {
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            diagnosticsRecorder?.recordAction(
                event: "proactive_warm_blocked",
                reason: reason,
                context: context
            )
            #endif
        }
        return allowed
    }

    @discardableResult
    private func applyMemoryPolicyContext(
        _ context: IOSMemoryContext,
        notify: Bool = true
    ) -> IOSMemoryPressureBand {
        let band = context.pressureBand
        let previousBand = latestMemoryContext.pressureBand
        latestMemoryContext = context
        applyForegroundPermit()
        recordActiveGenerationPeakIfNeeded(context)
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordMemoryContext(context, event: "memory_context")
        if previousBand != band {
            diagnosticsRecorder?.recordMemoryContext(
                context,
                event: "memory_band_transition",
                previousBand: previousBand
            )
        }
        #else
        _ = previousBand
        #endif
        logMemoryContextTransitionIfNeeded(context)
        if notify {
            notifyMemoryContextDidChange()
        }
        return band
    }

    private func startActiveGenerationMemoryGuard(reason: String) {
        stopActiveGenerationMemoryGuard(reason: "restart")
        activeGenerationPeakMemoryContext = nil
        activeGenerationMemoryGuardTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let initialContext = await self.refreshMemoryContext(reason: reason, source: "active_generation_guard")
            if self.shouldEnforceCriticalMemoryContext(initialContext) {
                let outcome = await self.enforceCriticalMemoryContext(initialContext)
                if outcome == .completed {
                    return
                }
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, self.hasActiveGeneration else { break }
                let sampledContext = await self.refreshMemoryContext(
                    reason: "active_generation_sample",
                    source: "active_generation_guard"
                )
                let context = self.contextApplyingDebugCriticalOnceIfNeeded(sampledContext)
                if self.shouldEnforceCriticalMemoryContext(context) {
                    let outcome = await self.enforceCriticalMemoryContext(context)
                    if outcome == .completed {
                        break
                    }
                }
            }
        }
    }

    private func stopActiveGenerationMemoryGuard(reason: String) {
        activeGenerationMemoryGuardTask?.cancel()
        activeGenerationMemoryGuardTask = nil
    }

    private func enforceCriticalMemoryContext(
        _ context: IOSMemoryContext,
        actionAlreadyClaimed: Bool = false,
        requiresCancellation: Bool = true
    ) async -> CriticalMemoryReliefOutcome {
        if !actionAlreadyClaimed {
            guard beginCriticalMemoryAction() else { return .alreadyInFlight }
        }
        Self.memoryLogger.fault(
            "Critical iOS memory context during \(context.reason, privacy: .public); aggregate=\(context.aggregatePressureBand.rawValue, privacy: .public), worst=\(context.worstProcessRole?.rawValue ?? "unknown", privacy: .public), headroomMB=\(context.minimumHeadroomBytes.map(Self.megabytesString) ?? "unknown", privacy: .public), combinedFootprintMB=\(context.combinedPhysFootprintBytes.map(Self.megabytesString) ?? "unknown", privacy: .public)"
        )
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordAction(
            event: "critical_memory_action",
            reason: context.reason,
            context: context
        )
        #endif

        if !requiresCancellation {
            await applyCriticalFullUnload(context)
            completeCriticalMemoryAction()
            return .completed
        }

        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        var cancellationFailureMessage: String?
        #endif
        let outcome = await CriticalMemoryReliefExecutor.execute(
            cancel: { reason in
                do {
                    try await self.backend.cancelActiveGeneration(reason: reason)
                } catch {
                    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
                    cancellationFailureMessage = DiagnosticPrivacy.summary(of: error).description
                    #endif
                    throw error
                }
                #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
                self.diagnosticsRecorder?.recordAction(
                    event: "critical_generation_cancel",
                    reason: GenerationCancellationReason.memoryPressure.rawValue,
                    context: context
                )
                #endif
            },
            applyRelief: {
                await self.applyCriticalFullUnload(context)
            },
            releaseOwnership: {
                self.completeCriticalMemoryAction()
            }
        )

        if outcome == .cancellationFailed {
            backend.setVisibleError(nil)
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
            diagnosticsRecorder?.recordAction(
                event: "critical_generation_cancel_failed",
                reason: context.reason,
                context: context,
                message: cancellationFailureMessage
            )
            #endif
            // Never race a full unload against compute whose termination could
            // not be proven. Leave generation ownership intact, but release
            // the action claim so the still-running guard can retry later.
            generationOwnership.abandonCriticalMemoryActionAfterCancellationFailure()
            syncFromBackend()
            notifyMemoryContextDidChange()
        }

        return outcome
    }

    private func applyCriticalFullUnload(_ context: IOSMemoryContext) async {
        await CriticalMemoryFullUnloadSequence.execute(
            unload: {
                await backend.trimMemory(
                    level: .fullUnload,
                    reason: "critical_memory_context"
                )
            },
            recordUnloadCompleted: {
                #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
                // This event is a completion boundary: it is written only after the
                // awaited full unload returns.
                diagnosticsRecorder?.recordAction(
                    event: "critical_full_unload",
                    reason: "critical_memory_context",
                    context: context,
                    trimLevel: .fullUnload
                )
                #else
                _ = context
                #endif
            },
            clearGenerationActivity: { backend.clearGenerationActivity() }
        )
    }

    private func beginCriticalMemoryAction() -> Bool {
        // Preserve one store-owned generation scope even if the backend's
        // cancellation terminal races this MainActor task. `syncFromBackend`
        // therefore cannot re-enable generation while fullUnload is awaited.
        guard generationOwnership.beginCriticalMemoryAction() else { return false }
        hasActiveGeneration = true
        return true
    }

    private func completeCriticalMemoryAction() {
        logActiveGenerationPeakMemoryContext()
        activeGenerationPeakMemoryContext = nil
        generationOwnership.releaseGenerationScopeAfterCriticalUnload()
        hasActiveGeneration = false
        generationOwnership.completeCriticalMemoryAction()
        syncFromBackend()
        notifyMemoryContextDidChange()
    }

    private func shouldEnforceCriticalMemoryContext(_ context: IOSMemoryContext) -> Bool {
        // Critical pressure during an active generation cancels the generation and fully
        // unloads the model. The env-forced test path is retained for diagnostics.
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
        if context.reason.contains("debug_force_critical_once") {
            return true
        }
        #endif
        return context.pressureBand == .critical
    }

    private func recordActiveGenerationPeakIfNeeded(_ context: IOSMemoryContext) {
        guard hasActiveGeneration else { return }
        guard let currentPeak = activeGenerationPeakMemoryContext else {
            activeGenerationPeakMemoryContext = context
            return
        }
        if Self.isHigherPressure(context, than: currentPeak) {
            activeGenerationPeakMemoryContext = context
        }
    }

    private static func isHigherPressure(_ lhs: IOSMemoryContext, than rhs: IOSMemoryContext) -> Bool {
        if lhs.pressureBand.severityRank != rhs.pressureBand.severityRank {
            return lhs.pressureBand.severityRank > rhs.pressureBand.severityRank
        }
        let lhsFootprint = lhs.combinedPhysFootprintBytes ?? lhs.peakPhysFootprintBytes ?? lhs.peakResidentBytes ?? 0
        let rhsFootprint = rhs.combinedPhysFootprintBytes ?? rhs.peakPhysFootprintBytes ?? rhs.peakResidentBytes ?? 0
        return lhsFootprint > rhsFootprint
    }

    private func logMemoryContextTransitionIfNeeded(_ context: IOSMemoryContext) {
        guard lastLoggedMemoryBand != context.pressureBand else { return }
        lastLoggedMemoryBand = context.pressureBand
        Self.memoryLogger.notice(
            "iOS memory context \(context.pressureBand.rawValue, privacy: .public) from \(context.source, privacy: .public)/\(context.reason, privacy: .public); aggregate=\(context.aggregatePressureBand.rawValue, privacy: .public), worst=\(context.worstProcessRole?.rawValue ?? "unknown", privacy: .public), appFootprintMB=\(context.appSnapshot.physFootprintBytes.map(Self.megabytesString) ?? "unknown", privacy: .public), combinedFootprintMB=\(context.combinedPhysFootprintBytes.map(Self.megabytesString) ?? "unknown", privacy: .public), minHeadroomMB=\(context.minimumHeadroomBytes.map(Self.megabytesString) ?? "unknown", privacy: .public)"
        )
    }

    private func logActiveGenerationPeakMemoryContext() {
        guard let context = activeGenerationPeakMemoryContext else { return }
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        diagnosticsRecorder?.recordMemoryContext(context, event: "active_generation_peak")
        #endif
        Self.memoryLogger.notice(
            "iOS generation peak memory \(context.pressureBand.rawValue, privacy: .public); aggregate=\(context.aggregatePressureBand.rawValue, privacy: .public), worst=\(context.worstProcessRole?.rawValue ?? "unknown", privacy: .public), appFootprintMB=\(context.appSnapshot.physFootprintBytes.map(Self.megabytesString) ?? "unknown", privacy: .public), combinedFootprintMB=\(context.combinedPhysFootprintBytes.map(Self.megabytesString) ?? "unknown", privacy: .public), minHeadroomMB=\(context.minimumHeadroomBytes.map(Self.megabytesString) ?? "unknown", privacy: .public)"
        )
    }

    // Env-forced memory-band test knobs (below). Compiled out of shipping iOS builds unless
    // VOCELLO_INTERNAL_DIAGNOSTICS is set, and runtime-gated behind QWENVOICE_DEBUG=1.
    private func contextApplyingDebugForcedBand(_ context: IOSMemoryContext) -> IOSMemoryContext {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        return context
        #else
        guard let forcedBand = Self.debugForcedMemoryBand(),
              forcedBand.severityRank > context.pressureBand.severityRank else {
            return context
        }
        return Self.context(
            context,
            overridingBand: forcedBand,
            reason: "\(context.reason)_debug_force_\(forcedBand.rawValue)"
        )
        #endif
    }

    private func contextApplyingDebugCriticalOnceIfNeeded(_ context: IOSMemoryContext) -> IOSMemoryContext {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        return context
        #else
        guard debugForceCriticalOnceArmed else { return context }
        debugForceCriticalOnceArmed = false
        let forcedContext = Self.context(
            context,
            overridingBand: .critical,
            reason: "\(context.reason)_debug_force_critical_once"
        )
        applyMemoryPolicyContext(forcedContext)
        diagnosticsRecorder?.recordAction(
            event: "debug_force_critical_once",
            reason: forcedContext.reason,
            context: forcedContext
        )
        return forcedContext
        #endif
    }

    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
    private static func context(
        _ context: IOSMemoryContext,
        overridingBand band: IOSMemoryPressureBand,
        reason: String
    ) -> IOSMemoryContext {
        IOSMemoryContext(
            appSnapshot: context.appSnapshot,
            pressureBand: band,
            aggregatePressureBand: context.aggregatePressureBand,
            worstProcessRole: context.worstProcessRole ?? .app,
            reason: reason,
            source: context.source
        )
    }

    // Runtime diagnostics are inert unless the explicit repository debug mode is enabled.
    // This keeps the Release-only build topology without allowing an ambient environment
    // variable to alter production memory policy.
    private static func debugForcedMemoryBand(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> IOSMemoryPressureBand? {
        switch RuntimeDebugGate.value(
            for: "QVOICE_IOS_MEMORY_GUARD_FORCE_BAND",
            environment: environment
        )?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "guarded":
            return .guarded
        default:
            return nil
        }
    }

    private static func debugForceCriticalOnceEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        switch RuntimeDebugGate.value(
            for: "QVOICE_IOS_MEMORY_GUARD_FORCE_CRITICAL_ONCE",
            environment: environment
        )?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }
    #endif

    private static func megabytesString(_ bytes: UInt64) -> String {
        unsafe String(format: "%.1f", Double(bytes) / 1_048_576)
    }

}
