import Foundation
import QwenVoiceCore

/// What a model deletion needs from the in-process engine (MAC-20, A5-01).
@MainActor
protocol ModelDeletionEngineCoordinating: AnyObject {
    /// A take is generating.
    var hasActiveGeneration: Bool { get }
    /// A line batch or long-form project holds the engine for its whole run,
    /// including the moments between two takes, when no take is generating.
    var hasSustainedPerformanceActivity: Bool { get }
    /// A published load, warm or clone-reference prime is under way. A cold
    /// load publishes `.starting`, which names no model, so it holds off the
    /// deletion of any model. A model-only warm publishes nothing while it
    /// loads, which is why an engine that names no model is unloaded first.
    var hasModelOperationInFlight: Bool { get }
    /// The model the engine reports as loaded. `nil` does not prove that no
    /// weights are resident (a model-only warm in flight, or weights a failure
    /// left behind under `.failed` or a dismissed `.idle`).
    var loadedModelID: String? { get }
    func unloadModel() async throws
}

/// Both apps host the engine on this store, so both hand it to their model
/// deletion: the Mac's model manager and the iPhone's model installer.
extension TTSEngineStore: ModelDeletionEngineCoordinating {
    var hasModelOperationInFlight: Bool {
        ModelDeletionSequence.showsModelOperation(
            loadState: loadState,
            clonePreparationPhase: clonePreparationState.phase
        )
    }

    var loadedModelID: String? { loadState.currentModelID }
}

/// The engine side of a model deletion on both platforms (MAC-20; the iPhone
/// since A5-01), driven over a fake engine in `VocelloCoreTests`.
///
/// A model's files are never removed while the engine generates, holds a line
/// batch or long-form project between two takes, or loads, warms or primes a
/// model. Unless another model is reported loaded, the engine is unloaded
/// first: the explicit unload waits out a model-only warm that publishes no
/// state and releases weights a failure left resident. Every await lets a take
/// or a warm start, so the engine is read again after each one, and the files
/// are removed in the same main-actor turn as the read after the unload. A
/// model-only warm that starts after the unload returns stays invisible to the
/// store; closing that needs an engine-side deletion lease.
enum ModelDeletionSequence {
    enum Failure: Equatable, Sendable {
        /// The model's download could not be stopped (the iPhone could not
        /// record its cancellation); the download and the files were kept, and
        /// the model's row already shows why.
        case downloadStop
        /// The engine refused to release the model's weights (a generation got
        /// there first); the files were kept.
        case engineRelease
        /// The files could not be removed.
        case fileRemoval
    }

    enum Outcome: Equatable, Sendable {
        case deleted
        /// The engine is busy with a take, a multi-take run or a model load;
        /// the model's files were kept.
        case blockedByActiveGeneration
        case failed(Failure)

        /// A busy engine, including an unload it refused, shows the localized
        /// "Generation in Progress" alert. A download or removal failure is
        /// reported on the model's row instead.
        var showsEngineBusyAlert: Bool {
            switch self {
            case .blockedByActiveGeneration, .failed(.engineRelease):
                true
            case .deleted, .failed(.downloadStop), .failed(.fileRemoval):
                false
            }
        }
    }

    /// What the engine allows for one model right now.
    enum EngineGate: Equatable, Sendable {
        /// Generating, between the takes of a multi-take run, or loading.
        case busy
        /// This model is reported loaded, or no model is: the weights may be
        /// resident, so release them first.
        case mayHoldWeights
        /// Another model is reported loaded; nothing reads this model's files.
        case clear
    }

    @MainActor
    static func gate(for modelID: String, engine: (any ModelDeletionEngineCoordinating)?) -> EngineGate {
        guard let engine else { return .clear }
        if engine.hasActiveGeneration
            || engine.hasSustainedPerformanceActivity
            || engine.hasModelOperationInFlight {
            return .busy
        }
        switch engine.loadedModelID {
        case nil, modelID?:
            return .mayHoldWeights
        default:
            return .clear
        }
    }

    /// The load states in which the engine is still loading or priming: a cold
    /// load's `.starting` and every `.running` state, plus a clone reference
    /// being prepared.
    static func showsModelOperation(
        loadState: EngineLoadState,
        clonePreparationPhase: ClonePreparationPhase
    ) -> Bool {
        if clonePreparationPhase == .preparing { return true }
        switch loadState {
        case .starting, .running:
            return true
        case .idle, .loaded, .failed:
            return false
        }
    }

    /// Deletes one model's files unless the engine (or another engine host) is using it.
    ///
    /// - Parameters:
    ///   - externalHostBusy: synchronous check for an external engine host lease
    ///     (for example, the `vocello` CLI on macOS). Checked before stopping
    ///     downloads, after stopping downloads, and again in the same main-actor
    ///     turn right before removing files so an external host cannot acquire a
    ///     lease mid-delete and lose live mmap'd weights.
    ///   - stopDownloads: stops the model's download; runs only once the engine
    ///     and external hosts allowed the deletion. `false` means the download
    ///     could not be stopped: nothing else happens. Staging belongs in
    ///     `removeFiles`, so a blocked deletion keeps a partial download.
    ///   - removeFiles: removes the staging and the installed files and reports
    ///     whether that worked; runs synchronously right after the last engine
    ///     and external-host reads.
    ///   - unloadFailed: receives the error of a refused unload, for diagnostics.
    @MainActor
    static func run(
        modelID: String,
        engine: (any ModelDeletionEngineCoordinating)?,
        externalHostBusy: () -> Bool = { false },
        stopDownloads: @concurrent () async -> Bool,
        removeFiles: () -> Bool,
        unloadFailed: (any Error) -> Void = { _ in }
    ) async -> Outcome {
        // Before anything changes: a busy engine or external host leaves everything as it was.
        guard !externalHostBusy(), gate(for: modelID, engine: engine) != .busy else {
            return .blockedByActiveGeneration
        }
        guard await stopDownloads() else { return .failed(.downloadStop) }
        guard !externalHostBusy() else { return .blockedByActiveGeneration }
        let gateAfterDownloads = gate(for: modelID, engine: engine)
        guard gateAfterDownloads != .busy else { return .blockedByActiveGeneration }
        if gateAfterDownloads == .mayHoldWeights, let engine {
            do {
                try await engine.unloadModel()
            } catch {
                unloadFailed(error)
                return .failed(.engineRelease)
            }
            // Nothing is resident after the unload, so only a take, a run or a
            // load that started meanwhile, or this model loaded again, keeps
            // the files.
            guard gate(for: modelID, engine: engine) != .busy, engine.loadedModelID != modelID else {
                return .blockedByActiveGeneration
            }
        }
        // Re-check external hosts in the same main-actor turn right before
        // removing files so a lease acquired during download cancellation or
        // model unload cannot have its files deleted out from under it.
        guard !externalHostBusy() else { return .blockedByActiveGeneration }
        // The last read and the removal share one main-actor turn, so nothing
        // can start in between.
        return removeFiles() ? .deleted : .failed(.fileRemoval)
    }

    /// Pre-mutation gate before repairing or updating an already-installed model
    /// directory on macOS (R321-09 / H-01), matching CLI `ModelsCommand.guardExistingInstallTarget`
    /// and `ModelDeletionSequence.run`.
    enum OverwriteOutcome: Equatable, Sendable {
        case proceed
        case cancelled
        case blockedByExternalHost
        case blockedByActiveGeneration
        case failedEngineRelease
    }

    @MainActor
    static func prepareForOverwrite(
        modelID: String,
        targetExists: Bool,
        engine: (any ModelDeletionEngineCoordinating)?,
        externalHostBusy: () -> Bool = { false },
        unloadFailed: (any Error) -> Void = { _ in }
    ) async -> OverwriteOutcome {
        guard targetExists else { return .proceed }
        guard !externalHostBusy() else { return .blockedByExternalHost }
        let initialGate = gate(for: modelID, engine: engine)
        guard initialGate != .busy else { return .blockedByActiveGeneration }
        if initialGate == .mayHoldWeights, let engine {
            do {
                try await engine.unloadModel()
            } catch is CancellationError {
                return .cancelled
            } catch {
                unloadFailed(error)
                return .failedEngineRelease
            }
            guard !externalHostBusy() else { return .blockedByExternalHost }
            guard gate(for: modelID, engine: engine) != .busy, engine.loadedModelID != modelID else {
                return .blockedByActiveGeneration
            }
        }
        guard !externalHostBusy() else { return .blockedByExternalHost }
        return .proceed
    }
}
