import Combine
import Dispatch
import Metal
import SwiftUI
import UIKit
import QwenVoiceCore
import VocelloSharedPolicies
import VocelloiOSPolicies

/// iOS app entry point.
///
/// **On-device-capable.** Heavy generation runs **in-process in the app** via
/// `NativeRuntimeFactory` (see `IOSAppBootstrap.makeBackend`) — the app process gets
/// the `com.apple.developer.kernel.increased-memory-limit` entitlement's raised limit,
/// whereas the (since-removed) `VocelloEngineExtension` did not and was jetsam-killed
/// loading the model. In local `QVOICE_DEVICE_DIAGNOSTICS` builds, the headless
/// `IOSDeviceDiagnosticsRunner` drives explicit non-UI device diagnostics;
/// shipping App Store builds compile it out completely (Guideline 2.5.19).
@main
struct QVoiceiOSApp: App {
    private let appLanguage = IOSAppLanguage.shared
    @StateObject private var deps: IOSAppDependenciesContainer
    @UIApplicationDelegateAdaptor private var appDelegate: IOSAppDelegate
    @State private var audioPlayer = AudioPlayerViewModel()
    @State private var savedVoicesViewModel = SavedVoicesViewModel()
    @State private var runtimeReleaseCoordinator = RuntimeReleaseCoordinator()
    /// AUD-01: opened files wait here until the root view can present them.
    @State private var externalImports = IOSExternalImportInbox()
    /// PA-15: background time, Studio cancellation/notice and the screen-awake hold.
    @State private var backgroundGeneration = IOSBackgroundGenerationController()
    @State private var didInitializeEngine = false
    /// Engine initialization failed; the next return to the foreground retries it (AUD-01).
    @State private var engineStartFailed = false
    private let memoryBudgetPolicy = IOSMemoryBudgetPolicy.iPhoneShippingDefault
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // RF-65 / R321-02: raise MLX's Metal command-buffer budget only on pre-NAX
        // phone GPUs (`applegpu_g<18>p`, A17 Pro / A18 / A18 Pro) before any subsystem
        // touches MLX and lazily initializes mlx::core::metal::Device.
        IOSMLXMetalSubmissionBudget.applyDefaultsIfUnset(
            gpuArchitectureName: MTLCreateSystemDefaultDevice()?.architecture.name
        )
        // PA-30: audio written from here on is never offered as a leftover of
        // an earlier History clear, so a take in flight is never removed.
        _ = IOSLeftoverAudioCleanup.sessionStart
        _deps = StateObject(wrappedValue: IOSAppDependenciesContainer())
        // PA-21: the playback category is set without activating the session;
        // players activate it through the owner when playback actually starts.
        IOSAudioSessionOwner.shared.prepareForLaunch()
        // AUD-02: a call, Siri or a lost output pauses every player.
        IOSPlaybackExclusivity.observeSessionEvents()
        configureNativeRuntimeMemoryCacheIfNeeded()
        IOSCrashObserver.shared.start()
        IOSMetricKitMemoryReporter.shared.start()
        // IOS-22: the app-switcher privacy cover covers presented sheets too.
        IOSAppSwitcherPrivacyCoverWindows.shared.install()
        // UI-perf lane hooks (compiled out of distribution builds under Guideline 2.5.19;
        // active only when VOCELLO_INTERNAL_DIAGNOSTICS + QWENVOICE_DEBUG + registered knobs are set).
        #if VOCELLO_INTERNAL_DIAGNOSTICS
        IOSUIPerfHistorySeeder.seedIfConfigured()
        IOSUIPerfFrameProbe.startIfConfigured()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let error = deps.startupError {
                    IOSStartupFailureView(
                        error: error,
                        isRetrying: deps.isStarting,
                        onRetry: { deps.retry() }
                    )
                } else if let modelRegistry = deps.registry, let engine = deps.engine, let manager = deps.modelManager, let installer = deps.modelInstaller {
                    if IOSDeviceSupport.isSupportedHardware {
                        QVoiceiOSRootView(
                            modelRegistry: modelRegistry,
                            ttsEngine: engine,
                            backgroundGeneration: backgroundGeneration
                        )
                            .environmentObject(engine)
                            .environment(audioPlayer)
                            .environment(audioPlayer.playbackProgress)
                            .environment(manager)
                            .environment(savedVoicesViewModel)
                            .environment(installer)
                            .environment(externalImports)
                            .onAppear {
                                setupAppSupport()
                                reconcilePendingHistory()
                                Task {
                                    await engine.refreshMemoryContext(reason: "appear", source: "app")
                                }
                                startEngineIfNeeded()
                            }
                            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                                Task { @MainActor in
                                    await engine.recordApplicationMemoryWarning(reason: "memory_warning")
                                    handleMemoryPressure(reason: "memory_warning", severity: .critical)
                                }
                            }
                            .onReceive(
                                NotificationCenter.default
                                    .publisher(for: ProcessInfo.thermalStateDidChangeNotification)
                                    .receive(on: DispatchQueue.main)
                            ) { _ in
                                let thermalState = ProcessInfo.processInfo.thermalState
                                if thermalState == .serious || thermalState == .critical {
                                    let reason = "thermal_\(thermalState.rawValue)"
                                    handleMemoryPressure(reason: reason, severity: .warning)
                                }
                            }
                            .onReceive(engine.performanceActivityUpdates.removeDuplicates()) { isGenerating in
                                // The screen stays awake while generating, including
                                // between the segments of a long-form run.
                                backgroundGeneration.updateScreenAwake(isGenerating: isGenerating)
                            }
                            .onReceive(engine.$hasActiveGeneration) { hasActiveGeneration in
                                guard !hasActiveGeneration else { return }
                                // `@Published` emits before the property is written, so
                                // pass the emitted value instead of re-reading the store.
                                executeDeferredMemoryPressureReliefIfNeeded(
                                    hasActiveGeneration: hasActiveGeneration
                                )
                                executeDeferredRuntimeReleaseIfNeeded(
                                    hasActiveGeneration: hasActiveGeneration
                                )
                            }
                            .onReceive(NotificationCenter.default.publisher(for: .ttsEngineMemoryContextDidChange)) { _ in
                                // P03-02: the store's post-generation refresh can report
                                // critical after the take finished, so keep the heard
                                // position for the final-file handoff; a cancelled take
                                // still clears the player through its own abort.
                                if engine.currentMemoryContext().pressureBand == .critical {
                                    audioPlayer.relieveLivePreviewForMemoryPressure()
                                }
                            }
                            .onReceive(engine.$engineLifecycleState.removeDuplicates()) { lifecycleState in
                                switch lifecycleState {
                                case .interrupted, .invalidated:
                                    audioPlayer.abortLivePreviewIfNeeded()
                                case .connected:
                                    executeDeferredMemoryPressureReliefIfNeeded()
                                    executeDeferredRuntimeReleaseIfNeeded()
                                case .idle, .launching, .recovering, .failed:
                                    break
                                }
                            }
                    } else {
                        IOSUnsupportedDeviceView(reason: IOSDeviceSupport.unsupportedReason)
                    }
                } else {
                    IOSStartupProgressView()
                }
            }
            .preferredColorScheme(.dark)
            .environment(\.locale, appLanguage.interfaceLocale)
            // AUD-01: received here, above the startup and failure screens, so a
            // file that launches the app is not lost while startup runs.
            .onOpenURL { externalImports.queue.enqueue($0) }
            .task { await IOSExportCommerce.shared.refresh() }
        }
        .onChange(of: scenePhase) { _, newValue in
            handleScenePhaseChange(newValue)
        }
    }

    private func startEngineIfNeeded() {
        guard !didInitializeEngine, let engine = deps.engine else { return }
        didInitializeEngine = true
        // Evidence cleanup is a host-authorized diagnostics action and does not
        // require a native runtime. Perform it before engine startup so cleanup
        // remains reliable after memory-pressure or initialization failures.
        #if QVOICE_DEVICE_DIAGNOSTICS
        if IOSStartupReliabilityRunner.runCleanupIfRequested() {
            return
        }
        #endif
        // BG-01: the store may first exist after the scene already left (a
        // background relaunch, or leaving during startup); those phase changes
        // found no engine to tell.
        engine.applyLaunchForegroundState(
            isInBackground: UIApplication.shared.applicationState == .background
        )
        engine.start()
        Task {
            do {
                try await engine.initialize(appSupportDirectory: AppPaths.appSupportDir)
                await engine.refreshMemoryContext(reason: "engine_initialized", source: "app")
                if TelemetryGate.resolvedEnabled {
                    print("[QVoiceiOSApp] Engine initialized.")
                }
                // Headless, non-UI on-device diagnostics runner. Compiled only into
                // device-diagnostics builds (`scripts/ios_device.sh`).
                #if QVOICE_DEVICE_DIAGNOSTICS
                IOSDeviceDiagnosticsRunner.runIfRequested(engine: engine)
                #endif
            } catch {
                didInitializeEngine = false
                engineStartFailed = true
                if TelemetryGate.resolvedEnabled {
                    print("[QVoiceiOSApp] Engine initialization failed: \(DiagnosticPrivacy.summary(of: error))")
                }
                let presentation = IOSAppLanguage.shared.presentation
                engine.setVisibleError(IOSInterfaceText.engineStartFailed(presentation.generationFailureMessage(error)))
            }
        }
    }

    private func handleScenePhaseChange(_ scenePhase: ScenePhase) {
        switch scenePhase {
        case .active:
            // PA-21: claims take effect again. Until now a late live chunk or an
            // interruption ending in the background could not reactivate the session.
            IOSAudioSessionOwner.shared.enterForeground()
            appLanguage.refreshSystemLanguage()
            Task { await IOSExportCommerce.shared.refresh() }
            if engineStartFailed {
                engineStartFailed = false
                startEngineIfNeeded()
            }
            if let engine = deps.engine {
                Task {
                    // BG-01: proactive model work may run again.
                    await engine.setForegroundActive(true)
                    await engine.refreshMemoryContext(reason: "scene_active", source: "app")
                }
            }
            // PA-15: the user is back, so an in-flight foreground exit never
            // requests its release, a release still deferred for it must never
            // fire, and background time is no longer needed. Tell the user what
            // the exit stopped. IOS-11: History takes locks again, and a write the
            // suspension deferred commits now.
            if backgroundGeneration.returnToForeground() {
                reconcilePendingHistory()
            }
            runtimeReleaseCoordinator.cancelPendingRelease(
                reason: IOSBackgroundGenerationPolicy.releaseReason
            )
            backgroundGeneration.presentNoticesOnReturn()
            executeDeferredMemoryPressureReliefIfNeeded()
            executeDeferredRuntimeReleaseIfNeeded()
        case .background:
            // Stop every registered player and recorder synchronously before
            // handing the audio session back to the system (R321-06 / H-5).
            // We declare no background-audio mode, so playback can't continue
            // backgrounded anyway; the next playback or recording reactivates it.
            IOSPlaybackExclusivity.handle(.appEnteredBackground)
            IOSAudioSessionOwner.shared.enterBackground()
            handleForegroundExit()
        case .inactive:
            // BG-01: Apple directs apps to stop submitting GPU work once they
            // are deactivated, so proactive model work stops here; a running
            // take is the foreground exit's to stop.
            if let engine = deps.engine {
                Task { await engine.setForegroundActive(false) }
            }
        @unknown default:
            break
        }
    }

    /// PA-15: iOS refuses GPU work once the app is suspended, so an active
    /// generation is cancelled before that happens. Ordered: open the exit and
    /// request background time, cancel through the typed barrier (`.shutdown`;
    /// a single take is discarded, a long-form project keeps its completed
    /// segments), await that barrier, then request the runtime release
    /// explicitly, unless the user came back meanwhile. Background time ends
    /// when the last release of the exit completes, on return, or on expiry.
    private func handleForegroundExit() {
        let plan = IOSBackgroundGenerationPolicy.backgroundPlan(
            hasActiveGeneration: deps.engine?.hasActiveGeneration ?? false,
            studioWork: backgroundGeneration.studioWork,
            hasInFlightPreparationOrLoadedModel: deps.engine?.hasInFlightPreparationOrLoadedModel ?? false
        )
        let exitEpoch = backgroundGeneration.beginForegroundExit(
            requestsBackgroundTime: plan.requestsBackgroundTime
        )
        guard let engine = deps.engine else {
            _ = backgroundGeneration.foregroundExitBarrierReturned(exitEpoch)
            return
        }
        Task { @MainActor in
            // BG-01: no proactive model work in the background, even when the
            // scene skipped .inactive.
            await engine.setForegroundActive(false)
            var studioCancelled = false
            if let interruption = plan.studioInterruption {
                studioCancelled = await backgroundGeneration.interruptStudio(
                    interruption,
                    reason: plan.cancellationReason,
                    ttsEngine: engine,
                    audioPlayer: audioPlayer
                )
            }
            // Engine work no Studio attempt owns, a Studio attempt that did not
            // accept the cancellation, or one whose barrier failed and left the
            // engine running, still has to stop before suspension.
            let needsEngineCancellation = plan.cancelsUnownedEngineGeneration
                || (plan.studioInterruption != nil && !studioCancelled)
                || engine.hasActiveGeneration
            if needsEngineCancellation, engine.hasActiveGeneration {
                do {
                    try await engine.cancelActiveGeneration(reason: plan.cancellationReason)
                } catch {
                    engine.clearVisibleError()
                }
            }
            guard backgroundGeneration.foregroundExitBarrierReturned(exitEpoch) else { return }
            releaseRuntime(
                reason: plan.releaseReason,
                hasActiveGeneration: engine.hasActiveGeneration
            )
        }
    }

    private func releaseRuntime(reason: String, hasActiveGeneration: Bool) {
        let action = runtimeReleaseCoordinator.requestRelease(
            reason: reason,
            hasActiveGeneration: hasActiveGeneration
        )

        switch action {
        case .none:
            break
        case .deferred:
            break
        case .execute(let executeReason, let wasDeferred):
            performRuntimeRelease(reason: executeReason, wasDeferred: wasDeferred)
        }
    }

    private func executeDeferredRuntimeReleaseIfNeeded(hasActiveGeneration: Bool? = nil) {
        let action = runtimeReleaseCoordinator.executeDeferredReleaseIfReady(
            hasActiveGeneration: hasActiveGeneration ?? deps.engine?.hasActiveGeneration ?? false
        )

        guard case .execute(let reason, let wasDeferred) = action else {
            return
        }

        performRuntimeRelease(reason: reason, wasDeferred: wasDeferred)
    }

    private func handleMemoryPressure(
        reason: String,
        severity: MemoryPressureSeverity = .warning
    ) {
        let action = runtimeReleaseCoordinator.requestCacheRelief(
            reason: reason,
            severity: severity,
            hasActiveGeneration: deps.engine?.hasActiveGeneration ?? false
        )

        switch action {
        case .none:
            break
        case .deferred:
            break
        case .execute(let executeReason, let cancelActiveGeneration):
            let forcedTrimLevel: NativeMemoryTrimLevel? = severity == .critical
                ? .fullUnload
                : nil
            if cancelActiveGeneration {
                performMemoryPressureReliefAfterCancellingGeneration(
                    reason: executeReason
                )
            } else {
                performMemoryPressureRelief(
                    reason: executeReason,
                    forcedTrimLevel: forcedTrimLevel
                )
            }
        }
    }

    private func executeDeferredMemoryPressureReliefIfNeeded(hasActiveGeneration: Bool? = nil) {
        let action = runtimeReleaseCoordinator.executeDeferredCacheReliefIfReady(
            hasActiveGeneration: hasActiveGeneration ?? deps.engine?.hasActiveGeneration ?? false
        )

        guard case .execute(let reason, _) = action else {
            return
        }

        performMemoryPressureRelief(reason: reason)
    }

    private func performMemoryPressureReliefAfterCancellingGeneration(
        reason: String
    ) {
        guard let engine = deps.engine else {
            performMemoryPressureRelief(reason: reason, forcedTrimLevel: .fullUnload)
            return
        }

        Task { @MainActor in
            let outcome = await engine.performCriticalMemoryPressureRelief(reason: reason)
            switch outcome {
            case .completed, .alreadyInFlight:
                audioPlayer.abortLivePreviewIfNeeded()
            case .cancellationFailed:
                // Stopping audible preview is safe, but engine state and MLX
                // ownership remain intact when the terminal barrier failed.
                // A later pressure observation may retry cancellation.
                audioPlayer.abortLivePreviewIfNeeded()
                engine.clearVisibleError()
            }
        }
    }

    private func performMemoryPressureRelief(
        reason: String,
        forcedTrimLevel: NativeMemoryTrimLevel? = nil
    ) {
        guard let engine = deps.engine else {
            clearNativeRuntimeCacheIfAvailable()
            return
        }

        Task { @MainActor in
            await applyMemoryPressureRelief(
                engine: engine,
                reason: reason,
                forcedTrimLevel: forcedTrimLevel
            )
        }
    }

    private func applyMemoryPressureRelief(
        engine: TTSEngineStore,
        reason: String,
        forcedTrimLevel: NativeMemoryTrimLevel? = nil
    ) async {
        let context = await engine.refreshMemoryContext(reason: reason, source: "app_pressure")
        let trimLevel = forcedTrimLevel ?? memoryBudgetPolicy.trimLevelForPressureEvent(
            context: context,
            isBackgroundTransition: false
        )
        await engine.trimMemory(level: trimLevel, reason: reason)
        if trimLevel == .fullUnload {
            audioPlayer.abortLivePreviewIfNeeded()
            engine.clearGenerationActivity()
        }
        if TelemetryGate.resolvedEnabled {
            print("[QVoiceiOSApp] Applied \(trimLevel.rawValue) due to \(reason)")
        }
    }

    private func configureNativeRuntimeMemoryCacheIfNeeded() {
        NativeMemoryPolicyResolver.apply(
            NativeMemoryPolicyResolver.policy(
                deviceClass: .iPhonePro,
                mode: .custom,
                isBatch: false
            )
        )
    }

    private func clearNativeRuntimeCacheIfAvailable() {
        NativeMemoryPolicyResolver.clearAllocatorCache()
    }

    private func performRuntimeRelease(reason: String, wasDeferred: Bool) {
        guard let engine = deps.engine else { return }
        Task { @MainActor in
            defer {
                let followUpAction = runtimeReleaseCoordinator.completeRelease(
                    hasActiveGeneration: engine.hasActiveGeneration
                )
                var followUpReleaseExecutes = false
                if case .execute(let nextReason, let nextWasDeferred) = followUpAction {
                    followUpReleaseExecutes = true
                    performRuntimeRelease(reason: nextReason, wasDeferred: nextWasDeferred)
                }
                // Only the last release of the foreground exit ends its grant;
                // an earlier release must not end a newer one.
                backgroundGeneration.runtimeReleaseCompleted(
                    followUpReleaseExecutes: followUpReleaseExecutes,
                    pendingReleaseReason: runtimeReleaseCoordinator.pendingReason
                )
            }

            await engine.cancelClonePreparationIfNeeded()
            if engine.hasActiveGeneration {
                do {
                    // A generation that began after the foreground exit is a shutdown too.
                    try await engine.cancelActiveGeneration(
                        reason: reason == IOSBackgroundGenerationPolicy.releaseReason ? .shutdown : .user
                    )
                } catch {
                    engine.clearVisibleError()
                }
            }
            if reason == IOSBackgroundGenerationPolicy.releaseReason, engine.supportsFastHibernation {
                await engine.hibernateModel(reason: reason)
            } else {
                do {
                    try await engine.unloadModel()
                } catch {
                    engine.clearVisibleError()
                }
            }
            audioPlayer.abortLivePreviewIfNeeded()
            engine.clearGenerationActivity()
            if TelemetryGate.resolvedEnabled {
                print("[QVoiceiOSApp] Released runtime due to \(reason)")
            }
        }
    }

    private func setupAppSupport() {
        let fileManager = FileManager.default
        let outputSubdirectories = Set(TTSModel.all.map(\.outputSubfolder))
        let directories = [
            AppPaths.appSupportDir,
            AppPaths.modelsDir,
            AppPaths.modelDownloadRootDir,
            AppPaths.modelDownloadStagingDir,
            AppPaths.outputsDir,
            AppPaths.voicesDir,
            AppPaths.appSupportDir.appendingPathComponent("cache", isDirectory: true),
            AppPaths.importedReferenceAudioDir,
            AppPaths.preparedAudioDir,
            AppPaths.normalizedCloneReferenceDir,
            AppPaths.streamSessionsDir,
            AppPaths.nativeMLXCacheDir,
        ] + outputSubdirectories.sorted().map {
            AppPaths.outputsDir.appendingPathComponent($0, isDirectory: true)
        }

        for directory in directories {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        try? IOSModelDeliverySupport.excludeFromBackup(AppPaths.modelsDir)
        try? IOSModelDeliverySupport.excludeFromBackup(AppPaths.modelDownloadRootDir)
        try? IOSModelDeliverySupport.excludeFromBackup(AppPaths.modelDownloadStagingDir)
        // Regenerable intermediates (prepared/normalized audio, stream sessions, MLX
        // cache, imported-reference staging) must not bloat the user's iCloud backup.
        // User content — outputs/, voices/, history.sqlite — stays backed up.
        try? IOSModelDeliverySupport.excludeFromBackup(
            AppPaths.appSupportDir.appendingPathComponent("cache", isDirectory: true)
        )
    }

    private func reconcilePendingHistory() {
        Task { @concurrent in
            let result = await GenerationHistoryRecovery.reconcile()
            guard !result.committed.isEmpty || result.snapshot.needsAttention else { return }
            await MainActor.run {
                NotificationCenter.default.post(name: .generationSaved, object: nil)
                NotificationCenter.default.post(name: .generationHistoryRecoveryChanged, object: nil)
            }
        }
    }
}
