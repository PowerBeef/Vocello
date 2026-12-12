import Foundation
import Network
import QwenVoiceCore
import VocelloiOSPolicies

// `IOSModelDeliverySnapshot` lives beside the pure progress mapping in
// `Sources/iOSSupport/Services/IOSModelDownloadProgressMapping.swift` (RF-19).

/// Schema-v1 compatibility record. It is decoded only by the one-time migration and is never
/// written again. The absolute target path is reduced to its final folder name before v2 storage.
private struct IOSLegacyInFlightDownloadRecord: Codable, Sendable {
    let modelID: String
    let artifactVersion: String
    let backgroundSessionIdentifier: String
    let repo: String
    let revision: String
    let targetFolderPath: String
    let totalBytes: Int64
}

private struct IOSLegacyInFlightDownloadsDocument: Codable, Sendable {
    let schemaVersion: Int
    let downloads: [IOSLegacyInFlightDownloadRecord]
}

/// Owns one bundle-aware background URLSession for the whole iOS app lifetime. One model runs at
/// a time, queued requests are durable, and task adoption occurs inside `HuggingFaceDownloader`
/// before any missing task is created.
@MainActor
final class IOSModelDownloadCoordinator {
    struct InFlightDownload {
        let operation: HuggingFaceDownloader.RepositoryOperation
        var modelID: String { operation.request.modelID }
        var logicalRequestID: String { operation.request.logicalRequestID }
        var operationGeneration: UInt64 { operation.generation }
        let task: Task<Void, Never>
        let targetDir: URL
        let stagingRoot: URL
        let totalBytes: Int64
        var reusedBytes: Int64
        let requestAllowsCellular: Bool
        var lastReportedPhase: IOSModelDeliverySnapshot.Phase
        var lastPublishedPhase: IOSModelDeliverySnapshot.Phase
        var lastReportedBytes: Int64
        var lastReportedTotalBytes: Int64
        let targetWasAvailableAtStart: Bool
    }

    typealias SnapshotSink = @MainActor (IOSModelDeliverySnapshot) -> Void

    /// One model transfers at a time; installs and starts claim their slot before any await (E-01).
    private var admission = IOSModelDownloadAdmission(maxConcurrentModels: 1)
    private let modelAssetStore: LocalModelAssetStore
    private let configuration: IOSModelDeliveryConfiguration
    private let fileManager: FileManager
    private let snapshotSink: SnapshotSink
    private let catalogSession: URLSession
    private let ledgerStore: IOSModelDownloadLedgerStore
    private let diagnosticsStore: ModelDownloadDiagnosticsStore
    private var inflight: [String: InFlightDownload] = [:]
    private var pending: [ModelDescriptor] = []
    private var cachedCatalog: IOSModelCatalogDocument?
    private var cachedProductionCatalog: ProductionModelCatalog?
    private var operationGeneration: UInt64 = 0
    private var lastLedgerProgressWrite: [String: TimeInterval] = [:]
    /// Prevents already-enqueued progress callbacks from weakening a durable
    /// cancellation while its URLSession task barrier is still draining.
    private var cancellationBarriers: Set<String> = []
    private var diagnosticsHeartbeat: Task<Void, Never>?
    /// The transfer the heartbeat follows; another model's cancellation never stops it (A5-04).
    private var diagnosticsHeartbeatOwner = IOSModelDownloadHeartbeatOwnership()
    private var lastDiagnosticProgressTrace:
        [String: (uptime: TimeInterval, phase: IOSModelDeliverySnapshot.Phase, bytes: Int64)] = [:]
    private var lastDiagnosticSnapshotTrace:
        [String: (uptime: TimeInterval, phase: IOSModelDeliverySnapshot.Phase, bytes: Int64)] = [:]
    /// A clean retry can invalidate bytes that an earlier attempt had durably counted. Once that
    /// happens, progress for this logical request follows the downloader's exact durable total
    /// instead of the older ledger high-water mark.
    private var retryProgressResetModels: Set<String> = []
    /// Owns UIKit background-session completion-handler gating across initial restore,
    /// `beginDownload` → `runDownload` handoff, terminal ledger writes, and Model 2 task
    /// submission so iOS never suspends the app before durable postprocessing settles (RB-08).
    private var backgroundCompletionCoordinator = IOSBackgroundSessionCompletionCoordinator()
    /// Waiters awaiting a `.preparing` or `.starting` admission window to finish unwinding so
    /// `stopDownloadBeforeDeletion` never races `install`/`beginDownload` (RB-10).
    private var admissionSettlementWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Observes live Wi-Fi/cellular availability on the main queue (strictly FIFO)
    /// so background `URLSession` transfers project `.waitingForConnectivity` honestly
    /// when Wi-Fi is required and absent (R321-07 / BKL-39).
    private let pathMonitor = NWPathMonitor()
    private var currentNetworkState: IOSModelDownloadNetworkState = .unknownSatisfied

    private lazy var downloader: HuggingFaceDownloader = makeSharedDownloader()

    private var hasAnyActiveWork: Bool {
        !inflight.isEmpty
            || !pending.isEmpty
            || !admission.startingModelIDs.isEmpty
            || !admission.preparingModelIDs.isEmpty
    }

    /// Synchronous truth for whether `modelID` is preparing, queued, starting, or actively
    /// transferring in this coordinator (RB-06).
    func isActiveOrPending(_ modelID: String) -> Bool {
        hasDownload(for: modelID) || admission.isClaimed(modelID)
    }

    /// Whether the durable download ledger records the current artifact version of `modelID` as
    /// `.failed` (NET-1 / RB-06). A superseded artifact from an earlier app version (marked
    /// `.failed` during launch restore) is ignored so 3.0 → 3.1 upgrades still prompt.
    func isLedgerRequestFailed(_ modelID: String) -> Bool {
        guard let currentArtifactVersion = modelAssetStore.descriptor(id: modelID)?.model.artifactVersion else {
            return false
        }
        return (try? ledgerStore.load().isCurrentArtifactFailed(
            modelID: modelID,
            artifactVersion: currentArtifactVersion
        )) ?? false
    }

    /// Eagerly instantiates the shared background `URLSession` so `nsurlsessiond` reassociates
    /// background tasks immediately on launch/background wake (RB-08).
    private func reconnectBackgroundSessionIfNeeded() {
        _ = downloader
    }

    private func beginCoordinatorPostprocessing() {
        backgroundCompletionCoordinator.beginPostprocessing()
    }

    private func endCoordinatorPostprocessing() {
        if backgroundCompletionCoordinator.endPostprocessing() {
            IOSModelDeliveryBackgroundEventRelay.complete(
                forOwnedSessionIdentifier: configuration.backgroundSessionIdentifier
            )
        }
    }

    private func finishInitialRestore() {
        if backgroundCompletionCoordinator.endInitialRestore(hasWork: hasAnyActiveWork) {
            IOSModelDeliveryBackgroundEventRelay.complete(
                forOwnedSessionIdentifier: configuration.backgroundSessionIdentifier
            )
        }
    }

    private func handleBackgroundTasksSubmitted(_ operation: HuggingFaceDownloader.RepositoryOperation?) {
        guard let operation else { return }
        if backgroundCompletionCoordinator.tasksSubmitted(
            for: operation, active: inflight[operation.request.modelID]?.operation
        ) {
            IOSModelDeliveryBackgroundEventRelay.complete(
                forOwnedSessionIdentifier: configuration.backgroundSessionIdentifier
            )
        }
    }

    private func handleBackgroundSessionDidFinishEvents(identifier: String) {
        guard identifier == configuration.backgroundSessionIdentifier else { return }
        if backgroundCompletionCoordinator.sessionDidFinishEvents(
            hasPendingOrInFlightWork: hasAnyActiveWork
        ) {
            IOSModelDeliveryBackgroundEventRelay.complete(
                forOwnedSessionIdentifier: configuration.backgroundSessionIdentifier
            )
        }
    }

    private func notifyAdmissionSettled(for modelID: String) {
        guard !admission.isClaimed(modelID),
              let waiters = admissionSettlementWaiters.removeValue(forKey: modelID) else {
            return
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitUntilAdmissionSettled(for modelID: String) async {
        guard admission.isClaimed(modelID) else { return }
        await withCheckedContinuation { continuation in
            admissionSettlementWaiters[modelID, default: []].append(continuation)
        }
    }

    init(
        modelAssetStore: LocalModelAssetStore,
        configuration: IOSModelDeliveryConfiguration = .default(),
        fileManager: FileManager = .default,
        snapshotSink: @escaping SnapshotSink
    ) {
        self.modelAssetStore = modelAssetStore
        self.configuration = configuration
        self.fileManager = fileManager
        self.snapshotSink = snapshotSink
        self.catalogSession = URLSession(configuration: .ephemeral)
        self.ledgerStore = IOSModelDownloadLedgerStore(
            fileURL: AppPaths.modelDeliveryStateFile,
            fileManager: fileManager
        )
        self.diagnosticsStore = ModelDownloadDiagnosticsStore(
            directory: AppPaths.modelDownloadDiagnosticsDir,
            // Dual-write into the devicectl-pullable caches mirror: the App
            // Group primary cannot be pulled, which previously left download
            // slowness untriageable from the host.
            mirrorDirectory: IOSPullableDiagnosticsMirror.pullableRoot?
                .appendingPathComponent("model-downloads", isDirectory: true),
            fileManager: fileManager
        )
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let state = IOSModelDownloadNetworkState(
                isSatisfied: path.status == .satisfied,
                usesWiFiOrEthernet: path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet),
                usesCellular: path.usesInterfaceType(.cellular)
            )
            MainActor.assumeIsolated {
                self?.handleNetworkStateChange(state)
            }
        }
        pathMonitor.start(queue: .main)
    }

    isolated deinit {
        pathMonitor.pathUpdateHandler = nil
        pathMonitor.cancel()
    }

    private func handleNetworkStateChange(_ state: IOSModelDownloadNetworkState) {
        guard currentNetworkState != state else { return }
        currentNetworkState = state
        refreshActiveConnectivityPresentation()
    }

    private func refreshActiveConnectivityPresentation() {
        for modelID in Array(inflight.keys) {
            guard var active = inflight[modelID],
                  !cancellationBarriers.contains(active.modelID),
                  active.lastReportedPhase == .downloading || active.lastReportedPhase == .waitingForConnectivity else {
                continue
            }
            let effectivePhase = IOSModelDownloadConnectivityPolicy.effectiveDisplayPhase(
                reportedPhase: active.lastReportedPhase,
                networkState: currentNetworkState,
                requestAllowsCellular: active.requestAllowsCellular
            )
            guard effectivePhase != active.lastPublishedPhase else { continue }
            active.lastPublishedPhase = effectivePhase
            inflight[modelID] = active
            publishSnapshot(
                modelID: active.modelID,
                phase: effectivePhase,
                downloadedBytes: active.lastReportedBytes,
                totalBytes: active.lastReportedTotalBytes,
                reusedBytes: active.reusedBytes,
                message: nil,
                generation: active.operationGeneration
            )
        }
    }

    func install(model: ModelDescriptor) async throws {
        guard model.iosDownloadEligible else {
            throw IOSModelDeliveryError.notEligibleForIOS(modelID: model.id)
        }
        // E-01: claimed before the first await (the catalog, then the delivery plan, which
        // hashes the shared component), so a second tap while this one prepares is ignored
        // like a tap on a queued, starting or running model.
        guard admission.claimPreparation(of: model.id, hasDownload: hasDownload(for: model.id)) else {
            return
        }
        cancellationBarriers.remove(model.id)
        let queuedRequest: IOSModelDownloadLedger.Request
        do {
            queuedRequest = try await persistQueuedRequest(for: model)
        } catch {
            if cancellationBarriers.contains(model.id) {
                // RB-10: tombstone any pre-existing ledger entry (e.g. a prior `.failed`
                // retry) before discarding staging so stale receivedBytes never outlive it.
                if persistCancellationStatusIfPresent(modelID: model.id, status: .deleted) {
                    discardStaging(modelID: model.id)
                    cancellationBarriers.remove(model.id)
                    publishTerminal(modelID: model.id, phase: .deleted)
                } else {
                    publishCancellationPersistenceFailure(modelID: model.id)
                }
                admission.releasePreparation(of: model.id)
                notifyAdmissionSettled(for: model.id)
                return
            }
            admission.releasePreparation(of: model.id)
            notifyAdmissionSettled(for: model.id)
            throw error
        }
        // RB-10: if the user cancelled while `persistQueuedRequest` hashed shared components,
        // tombstone the request and never enqueue or start a transfer.
        if cancellationBarriers.contains(model.id) {
            if persistCancellationStatusIfPresent(modelID: model.id, status: .deleted) {
                discardStaging(modelID: model.id)
                cancellationBarriers.remove(model.id)
                publishTerminal(modelID: model.id, phase: .deleted)
            } else {
                publishCancellationPersistenceFailure(modelID: model.id)
            }
            admission.releasePreparation(of: model.id)
            notifyAdmissionSettled(for: model.id)
            return
        }
        if queuedRequest.retryCount > 0 {
            retryProgressResetModels.insert(model.id)
        } else {
            retryProgressResetModels.remove(model.id)
        }
        diagnosticsStore.recordEvent(
            layer: "coordinator",
            event: "request-queued",
            modelID: model.id,
            logicalRequestID: queuedRequest.logicalRequestID,
            artifactVersion: queuedRequest.artifactVersion,
            phase: IOSModelDeliverySnapshot.Phase.queued.rawValue,
            durableBytes: queuedRequest.receivedBytes,
            totalBytes: queuedRequest.totalBytes,
            expectedFileCount: queuedRequest.expectedFiles.count,
            verifiedFileCount: queuedRequest.verifiedFiles.count,
            ledgerStatus: queuedRequest.status.rawValue
        )
        // The model joins the queue before releasing preparation so there is zero gap where
        // `isActiveOrPending` could return false between prepare and queue ownership.
        pending.append(model)
        admission.releasePreparation(of: model.id)
        notifyAdmissionSettled(for: model.id)
        publishSnapshot(for: model, phase: .queued, downloadedBytes: queuedRequest.receivedBytes)
        await startPendingDownloads()
    }

    /// Install's preparation: checks the model against the catalog and the authenticated
    /// delivery plan and the free space, then records its request as queued in the ledger.
    private func persistQueuedRequest(
        for model: ModelDescriptor
    ) async throws -> IOSModelDownloadLedger.Request {
        try prepareDirectories()
        let entry = try IOSModelDeliverySupport.matchingCatalogEntry(
            for: model,
            in: try await fetchCatalog(),
            configuration: configuration
        )
        let delivery = try await productionDeliveryPlan(for: model, matching: entry)
        if cancellationBarriers.contains(model.id) {
            throw IOSModelDeliveryError.cancelled
        }
        let downloadPaths = Set(delivery.filesToDownload.map(\.path))
        let bytesToFetch = resolveFiles(entry: entry)
            .filter { downloadPaths.contains($0.path) }
            .reduce(Int64(0)) { $0 + $1.size }
        let totalBytes = entry.totalBytes > 0
            ? entry.totalBytes
            : entry.files.reduce(Int64(0)) { $0 + $1.sizeBytes }

        var ledger = try loadLedgerRecoveringUnusableDocument()
        let replacement = makeLedgerRequest(model: model, entry: entry, totalBytes: totalBytes)
        let index = ledger.requests.firstIndex(where: { $0.modelID == model.id })
        let queuedRequest = index.map { ledger.requests[$0].queuedForExplicitInstall(replacing: replacement) }
            ?? replacement
        // IOS-20, as at the transfer's start: only the bytes still to fetch. A Retry resumes
        // the staging NET-1 kept, so checking the whole artifact could refuse it on a phone
        // that holds most of the bytes already.
        try IOSModelDeliverySupport.ensureSufficientDiskSpace(
            requiredBytes: IOSModelDeliverySupport.bytesStillToFetch(
                planBytes: bytesToFetch,
                totalBytes: totalBytes,
                receivedBytes: queuedRequest.receivedBytes
            ),
            at: AppPaths.appSupportDir,
            fileManager: fileManager
        )
        if let index {
            ledger.requests[index] = queuedRequest
        } else {
            ledger.requests.append(queuedRequest)
        }
        try ledgerStore.saveQueuedRequests(&ledger)
        guard let saved = ledgerRequest(model.id, in: ledger) else {
            throw IOSModelDownloadLedgerError.invalidDocument
        }
        return saved
    }

    /// Cancels only after the intent is durable. Returning `false` means the
    /// coordinator deliberately preserved the task/staging rather than claim a
    /// cancellation that a later launch could undo.
    @discardableResult
    func cancel(modelID: String) async -> Bool {
        traceCurrentState(layer: "coordinator", event: "cancellation-requested", modelID: modelID)
        let pendingIndex = pending.firstIndex(where: { $0.id == modelID })
        switch admission.cancelTarget(
            for: modelID,
            isPending: pendingIndex != nil,
            isActive: inflight[modelID] != nil
        ) {
        case .pending:
            guard let pendingIndex else { return true }
            cancellationBarriers.insert(modelID)
            let outcome = IOSModelDownloadCancellationSequence.cancelPending(
                persistIntent: {
                    persistCancellationStatus(
                        modelID: modelID,
                        status: IOSModelDownloadProgressMapping.userCancelIntentStatus
                    )
                },
                // A5-03: still queued, so still cancellable; the row keeps its Cancel control.
                keepCancellable: {
                    publishSnapshot(
                        modelID: modelID,
                        phase: .queued,
                        downloadedBytes: ledgerReceivedBytes(modelID: modelID),
                        totalBytes: modelAssetStore.descriptor(id: modelID)?.model.estimatedDownloadBytes,
                        message: IOSAppLanguage.shared.presentation.modelCancelPersistenceFailed,
                        generation: beginOperation()
                    )
                },
                dequeue: { pending.remove(at: pendingIndex) },
                persistTombstone: { persistCancellationStatus(modelID: modelID, status: .deleted) },
                discardStaging: { discardStaging(modelID: modelID) },
                publishDeleted: { publishTerminal(modelID: modelID, phase: .deleted) }
            )
            switch outcome {
            case .intentPersistenceFailed:
                cancellationBarriers.remove(modelID)
                return false
            case .tombstonePersistenceFailed:
                publishCancellationPersistenceFailure(modelID: modelID)
                return false
            case .deleted:
                // A queued model never owns the heartbeat of the download in flight (A5-04).
                stopDiagnosticsHeartbeat(for: modelID)
                cancellationBarriers.remove(modelID)
                return true
            }
        case .starting:
            // RB-10: `beginDownload` popped `modelID` from `pending` and is awaiting catalog /
            // 682 MB SHA-256 verification before inserting into `inflight`. Persist cancel intent
            // and arm the barrier so `beginDownload` aborts cleanly after its await.
            cancellationBarriers.insert(modelID)
            let outcome = IOSModelDownloadCancellationSequence.cancelStarting(
                persistIntent: {
                    persistCancellationStatus(
                        modelID: modelID,
                        status: IOSModelDownloadProgressMapping.userCancelIntentStatus
                    )
                },
                keepCancellable: {
                    publishSnapshot(
                        modelID: modelID,
                        phase: .queued,
                        downloadedBytes: ledgerReceivedBytes(modelID: modelID),
                        totalBytes: modelAssetStore.descriptor(id: modelID)?.model.estimatedDownloadBytes,
                        message: IOSAppLanguage.shared.presentation.modelCancelPersistenceFailed,
                        generation: beginOperation()
                    )
                },
                publishCancelling: {
                    publishSnapshot(
                        modelID: modelID,
                        phase: .cancelling,
                        downloadedBytes: ledgerReceivedBytes(modelID: modelID),
                        totalBytes: modelAssetStore.descriptor(id: modelID)?.model.estimatedDownloadBytes,
                        message: nil,
                        generation: beginOperation()
                    )
                }
            )
            if outcome == .intentPersistenceFailed {
                cancellationBarriers.remove(modelID)
                return false
            }
            return true
        case .preparing:
            // RB-10: `install(model:)` is preparing its request before writing the ledger entry.
            // Arm the barrier so `install` tombstones and discards once preparation returns.
            cancellationBarriers.insert(modelID)
            publishSnapshot(
                modelID: modelID,
                phase: .cancelling,
                downloadedBytes: ledgerReceivedBytes(modelID: modelID),
                totalBytes: modelAssetStore.descriptor(id: modelID)?.model.estimatedDownloadBytes,
                message: nil,
                generation: beginOperation()
            )
            return true
        case .none:
            reconcileNoOpCancellation(modelID: modelID)
            return true
        case .active:
            break
        }
        guard let active = inflight[modelID] else {
            reconcileNoOpCancellation(modelID: modelID)
            return true
        }

        cancellationBarriers.insert(modelID)
        let outcome = await IOSModelDownloadCancellationSequence.cancelActive(
            persistIntent: {
                persistCancellationStatus(
                    modelID: modelID,
                    status: IOSModelDownloadProgressMapping.userCancelIntentStatus
                )
            },
            // A5-03: the transfer keeps running under its own generation, so the row keeps its
            // Cancel control and says why; a failure row would offer only Retry, a no-op here.
            keepCancellable: {
                publishSnapshot(
                    modelID: modelID,
                    phase: .downloading,
                    downloadedBytes: ledgerReceivedBytes(modelID: modelID),
                    totalBytes: active.totalBytes,
                    reusedBytes: active.reusedBytes,
                    message: IOSAppLanguage.shared.presentation.modelCancelPersistenceFailed,
                    generation: active.operationGeneration
                )
            },
            publishCancelling: {
                publishSnapshot(
                    modelID: modelID,
                    phase: .cancelling,
                    downloadedBytes: ledgerReceivedBytes(modelID: modelID),
                    totalBytes: active.totalBytes,
                    message: nil,
                    generation: active.operationGeneration
                )
            },
            drainTask: {
                await downloader.cancel()
                active.task.cancel()
                await active.task.value
                inflight.removeValue(forKey: modelID)
            },
            rollbackRacedInstallation: { rollbackRacedInstallationIfNeeded(active) },
            persistTombstone: { persistCancellationStatus(modelID: modelID, status: .deleted) },
            removeStaging: {
                try? fileManager.removeItem(at: active.stagingRoot)
                discardStaging(modelID: modelID)
            },
            publishDeleted: { publishTerminal(modelID: modelID, phase: .deleted) }
        )
        switch outcome {
        case .intentPersistenceFailed:
            cancellationBarriers.remove(modelID)
            return false
        case .racedInstallationRollbackFailed:
            reconcileInstalledAfterCancellationCleanupFailure(active)
            await startPendingDownloads()
            return false
        case .tombstonePersistenceFailed:
            publishCancellationPersistenceFailure(modelID: modelID)
            await startPendingDownloads()
            return false
        case .deleted:
            traceCurrentState(layer: "coordinator", event: "cancellation-completed", modelID: modelID, outcome: "deleted")
            stopDiagnosticsHeartbeat(for: modelID)
            cancellationBarriers.remove(modelID)
            await startPendingDownloads()
            return true
        }
    }

    /// A deletion's first step, run once the engine allowed it (`ModelDeletionSequence`, A5-01):
    /// a download of the model (including one in `.preparing` or `.starting`, RB-10) is cancelled
    /// and awaited until settled. `false` means its cancellation could not be recorded; the
    /// download and the files stay, and the row already shows why.
    func stopDownloadBeforeDeletion(modelID: String) async -> Bool {
        traceCurrentState(layer: "coordinator", event: "delete-requested", modelID: modelID)
        guard isActiveOrPending(modelID) else { return true }
        guard await cancel(modelID: modelID) else { return false }
        await waitUntilAdmissionSettled(for: modelID)
        if hasDownload(for: modelID) {
            guard await cancel(modelID: modelID) else { return false }
        }
        return !isActiveOrPending(modelID)
    }

    /// A deletion's last step, synchronous so it shares the main-actor turn of the deletion
    /// sequence's last engine read. Returns `false`, removing nothing, when a download of the
    /// model started meanwhile (including `.preparing` / `.starting`, RB-10): the row shows that
    /// download.
    func removeInstalledFiles(of model: ModelDescriptor) throws -> Bool {
        guard !isActiveOrPending(model.id) else { return false }
        let generation = beginOperation()
        publishSnapshot(
            modelID: model.id,
            phase: .deleting,
            downloadedBytes: 0,
            totalBytes: nil,
            message: nil,
            generation: generation
        )
        let targetDir = model.installDirectory(in: AppPaths.modelsDir)
        // Staging first: its reuse pins would otherwise keep the blobs the delete releases.
        discardStaging(modelID: model.id)
        try IOSBackgroundTime.holdSync("vocello.model-delivery.delete") {
            try SharedModelComponentStore(modelsRoot: AppPaths.modelsDir).deleteModel(
                modelFolder: targetDir.lastPathComponent,
                reclamation: .background
            )
        }
        let warning = saveTerminalStatus(modelID: model.id, status: .deleted)
        publishTerminal(modelID: model.id, phase: .deleted, message: warning)
        traceCurrentState(layer: "filesystem", event: "delete-completed", modelID: model.id, outcome: "target-absent")
        return true
    }

    private func hasDownload(for modelID: String) -> Bool {
        inflight[modelID] != nil || pending.contains(where: { $0.id == modelID })
    }

    func restoreInFlightDownloadsIfNeeded() async {
        // RB-08: eagerly reconnect the background URLSession on launch / background wake before
        // running catalog or SHA-256 work so `nsurlsessiond` immediately reassociates tasks.
        reconnectBackgroundSessionIfNeeded()
        beginCoordinatorPostprocessing()
        defer { finishInitialRestore() }
        do {
            try prepareDirectories()
            try await migrateV1IfNeeded()
            var ledger = try loadLedgerRecoveringUnusableDocument()
            var restored: [(model: ModelDescriptor, receivedBytes: Int64)] = []

            for index in ledger.requests.indices {
                let request = ledger.requests[index]
                let descriptor = modelAssetStore.descriptor(id: request.modelID)?.model
                let currentDescriptor = descriptor?.artifactVersion == request.artifactVersion
                    ? descriptor
                    : nil
                // NET-1: a failed request stays failed, with its staging, until an explicit
                // Retry; only interrupted live work restarts on its own.
                switch request.restoreAction(
                    artifactIsCurrent: currentDescriptor != nil,
                    targetIsInstalled: currentDescriptor?.isAvailable(
                        in: AppPaths.modelsDir,
                        fileManager: fileManager
                    ) ?? false
                ) {
                case .discard:
                    discardStaging(modelID: request.modelID)
                    ledger.requests[index].status = .deleted
                case .markFailed:
                    // A Retry starts this artifact over, so its stale staging could only
                    // leak into the new install (E-03).
                    discardStaging(modelID: request.modelID)
                    ledger.requests[index].status = .failed
                case .markInstalled:
                    discardStaging(modelID: request.modelID)
                    ledger.requests[index].status = .installed
                case .keepFailed:
                    pruneStaleStagingVersions(modelID: request.modelID, keeping: request.artifactVersion)
                case .keepInstalled:
                    discardStaging(modelID: request.modelID)
                case .requeue:
                    guard let currentDescriptor else { continue }
                    pruneStaleStagingVersions(modelID: request.modelID, keeping: request.artifactVersion)
                    if request.retryCount > 0 {
                        retryProgressResetModels.insert(request.modelID)
                    }
                    ledger.requests[index].status = .queued
                    restored.append((model: currentDescriptor, receivedBytes: request.receivedBytes))
                }
            }
            try ledgerStore.saveQueuedRequests(&ledger)
            pending = restored.map(\.model)
            // RB-06: publish `.queued` snapshots for every restored request before starting
            // downloads so Models 2 & 3 render Cancel controls, `startModelUpdateIfNeeded` sees
            // them as active, and `reclaimAfterInstall` keeps update pins alive.
            for item in restored {
                publishSnapshot(for: item.model, phase: .queued, downloadedBytes: item.receivedBytes)
            }
            if restored.isEmpty {
                await downloader.cancelAllSessionTasks()
            } else {
                await startPendingDownloads()
            }
        } catch {
            diagnosticsStore.recordFailure(classification: "ledger-restore", error: error)
            await downloader.cancelAllSessionTasks()
        }
    }

    func resumeBackgroundEventsIfNeeded() async {
        // RB-08: eagerly reconnect the background URLSession on background wake, but never
        // flush UIKit's completion handler before `restoreInFlightDownloadsIfNeeded()` completes.
        reconnectBackgroundSessionIfNeeded()
        let hasLedgerActiveWork: Bool
        do {
            hasLedgerActiveWork = try loadLedgerRecoveringUnusableDocument().requests.contains(where: {
                ![.installed, .failed, .deleted].contains($0.status)
            })
        } catch {
            diagnosticsStore.recordFailure(
                classification: "background-event-reconciliation",
                error: error
            )
            return
        }
        guard backgroundCompletionCoordinator.canCompleteIdleWake(
            hasLedgerActiveWork: hasLedgerActiveWork,
            hasCoordinatorWork: hasAnyActiveWork
        ) else {
            return
        }
        IOSModelDeliveryBackgroundEventRelay.complete(
            forOwnedSessionIdentifier: configuration.backgroundSessionIdentifier
        )
    }

    private func startPendingDownloads() async {
        // E-01: the start slot is claimed before `beginDownload` awaits the catalog and the
        // delivery plan, so a start still preparing counts against the limit and a second
        // model stays queued instead of running beside it on the shared downloader.
        while let model = pending.first,
              admission.claimStart(of: model.id, runningCount: inflight.count) {
            pending.removeFirst()
            await beginDownload(model)
        }
    }

    /// Finalizes a model whose Cancel arrived while `beginDownload` was awaiting catalog or
    /// 682 MB shared-component hashing (RB-10). Returns `true` when cancelled.
    private func finalizeCancelledStartIfNeeded(for model: ModelDescriptor) async -> Bool {
        guard cancellationBarriers.contains(model.id) else { return false }
        await downloader.cancelAllSessionTasks()
        if persistCancellationStatus(modelID: model.id, status: .deleted) {
            discardStaging(modelID: model.id)
            cancellationBarriers.remove(model.id)
            publishTerminal(modelID: model.id, phase: .deleted)
            traceCurrentState(layer: "coordinator", event: "cancellation-completed", modelID: model.id, outcome: "deleted")
        } else {
            publishCancellationPersistenceFailure(modelID: model.id)
        }
        return true
    }

    /// Starts `model`, whose start slot `startPendingDownloads` claimed. The claim ends when
    /// this returns: the transfer is in `inflight` by then, or its start failed/cancelled.
    private func beginDownload(_ model: ModelDescriptor) async {
        beginCoordinatorPostprocessing()
        defer {
            admission.releaseStart(of: model.id)
            notifyAdmissionSettled(for: model.id)
            endCoordinatorPostprocessing()
        }
        do {
            if await finalizeCancelledStartIfNeeded(for: model) { return }
            let catalog = try await fetchCatalog()
            if await finalizeCancelledStartIfNeeded(for: model) { return }
            let entry = try IOSModelDeliverySupport.matchingCatalogEntry(
                for: model,
                in: catalog,
                configuration: configuration
            )
            let delivery = try await productionDeliveryPlan(for: model, matching: entry)
            if await finalizeCancelledStartIfNeeded(for: model) { return }
            let installedFiles = resolveFiles(entry: entry)
            let downloadPaths = Set(delivery.filesToDownload.map(\.path))
            let files = installedFiles.filter { downloadPaths.contains($0.path) }
            let totalBytes = entry.totalBytes > 0
                ? entry.totalBytes
                : entry.files.reduce(Int64(0)) { $0 + $1.sizeBytes }
            let targetDir = model.installDirectory(in: AppPaths.modelsDir)

            var ledger = try ledgerStore.load()
            guard let request = ledgerRequest(model.id, in: ledger),
                  request.status == .queued, request.resumePermitID != nil else {
                throw IOSModelDownloadLedgerError.invalidDocument
            }
            // RF-69 (E-03/ER-10): key staging by (modelID, sanitizedArtifactVersion)
            // and prune any older version directories before checking free space or transferring.
            let stagingRoot = stagingRoot(modelID: model.id, artifactVersion: request.artifactVersion)
            pruneStaleStagingVersions(modelID: model.id, keeping: request.artifactVersion)
            // IOS-20: space is checked again when the transfer actually starts (after
            // a queue wait, or when a relaunch restores the request), for the bytes
            // still to fetch rather than the whole artifact. `receivedBytes` counts
            // against the whole artifact, reused shared components included.
            let bytesToFetch = files.reduce(Int64(0)) { $0 + $1.size }
            do {
                try IOSModelDeliverySupport.ensureSufficientDiskSpace(
                    requiredBytes: IOSModelDeliverySupport.bytesStillToFetch(
                        planBytes: bytesToFetch,
                        totalBytes: totalBytes,
                        receivedBytes: request.receivedBytes
                    ),
                    at: AppPaths.appSupportDir,
                    fileManager: fileManager
                )
            } catch {
                // A relaunch can leave this request's tasks live in the background
                // session; a request that fails here must not keep downloading.
                await downloader.cancelAllSessionTasks()
                throw error
            }
            if await finalizeCancelledStartIfNeeded(for: model) { return }
            let generation = beginOperation()
            let requestAllowsCellular = request.allowsCellular ?? IOSAppDefaults.cellularModelDownloadsAllowed
            updateRequest(model.id, in: &ledger) {
                $0.status = .downloading
                if $0.allowsCellular == nil {
                    $0.allowsCellular = requestAllowsCellular
                }
            }
            try ledgerStore.save(ledger)

            // RB-08 (Race B): synchronously claim `runDownload`'s submission hold BEFORE spawning
            // the unstructured Task so `postprocessingDepth` never drops to 0 across the handoff.
            let operation = HuggingFaceDownloader.RepositoryOperation(
                request: ModelDownloadRequestIdentity(
                    logicalRequestID: request.logicalRequestID,
                    modelID: request.modelID,
                    artifactVersion: request.artifactVersion
                ),
                generation: generation
            )
            backgroundCompletionCoordinator.beginSubmission(operation)
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runDownload(
                    model: model,
                    request: request,
                    files: files,
                    targetDir: targetDir,
                    stagingRoot: stagingRoot,
                    operation: operation,
                    totalBytes: totalBytes,
                    installedFiles: installedFiles,
                    sharedComponentPlan: delivery.sharedComponentPlan
                )
            }
            let reusedBytes = max(0, delivery.reusedComponentBytes)
            let initialPhase = IOSModelDownloadConnectivityPolicy.effectiveDisplayPhase(
                reportedPhase: .downloading,
                networkState: currentNetworkState,
                requestAllowsCellular: requestAllowsCellular
            )
            inflight[model.id] = InFlightDownload(
                operation: operation,
                task: task,
                targetDir: targetDir,
                stagingRoot: stagingRoot,
                totalBytes: totalBytes,
                reusedBytes: reusedBytes,
                requestAllowsCellular: requestAllowsCellular,
                lastReportedPhase: .downloading,
                lastPublishedPhase: initialPhase,
                lastReportedBytes: request.receivedBytes,
                lastReportedTotalBytes: totalBytes,
                targetWasAvailableAtStart: model.isAvailable(
                    in: AppPaths.modelsDir,
                    fileManager: fileManager
                )
            )
            publishSnapshot(
                modelID: model.id,
                phase: initialPhase,
                downloadedBytes: request.receivedBytes,
                totalBytes: totalBytes,
                reusedBytes: reusedBytes,
                message: nil,
                generation: generation,
                estimatedBytes: model.estimatedDownloadBytes
            )
            traceCurrentState(
                layer: "coordinator",
                event: "request-started",
                modelID: model.id,
                generation: generation
            )
            startDiagnosticsHeartbeat(modelID: model.id, generation: generation)
        } catch {
            if await finalizeCancelledStartIfNeeded(for: model) { return }
            let warning = saveTerminalStatus(modelID: model.id, status: .failed)
            let failureClass = ModelUpdateFailure.classify(error)
            publishFailed(
                modelID: model.id,
                message: warning ?? IOSAppLanguage.shared.presentation.modelDeliveryErrorMessage(
                    error,
                    failureClass: failureClass
                ),
                failureClass: failureClass
            )
        }
    }

    private func runDownload(
        model: ModelDescriptor,
        request: IOSModelDownloadLedger.Request,
        files: [HuggingFaceDownloader.RepoFile],
        targetDir: URL,
        stagingRoot: URL,
        operation: HuggingFaceDownloader.RepositoryOperation,
        totalBytes: Int64,
        installedFiles: [HuggingFaceDownloader.RepoFile],
        sharedComponentPlan: SharedComponentMigrationPlan?
    ) async {
        // `beginDownload` synchronously claimed the submission hold for `generation` before
        // spawning this Task (RB-08). That hold releases either once live tasks are handed off
        // to `nsurlsessiond` (`handleBackgroundTasksSubmitted`) or right after `downloadFiles`
        // settles below.
        let generation = operation.generation
        let downloadOutcome: Result<HuggingFaceDownloader.RepositoryTransferAccounting, any Error>
        do {
            let transferAccounting = try await downloader.downloadFiles(
                files,
                repo: request.repo,
                revision: request.revision,
                to: targetDir,
                requestIdentity: operation.request,
                operationGeneration: operation.generation,
                stagingRoot: stagingRoot,
                installedFiles: installedFiles,
                sharedComponentPlan: sharedComponentPlan
            )
            downloadOutcome = .success(transferAccounting)
        } catch {
            downloadOutcome = .failure(error)
        }

        // Hold postprocessing across terminal ledger write + Model 2 handoff (`startPendingDownloads`)
        // before releasing any remaining submission hold so depth stays >= 1 across the transition.
        beginCoordinatorPostprocessing()
        // The coordinator hold above prevents a flush until the terminal write settles.
        _ = backgroundCompletionCoordinator.finishSubmission(operation)
        defer { endCoordinatorPostprocessing() }

        switch downloadOutcome {
        case .success(let transferAccounting):
            guard inflight[model.id]?.operationGeneration == generation,
                  !cancellationBarriers.contains(model.id) else { return }
            inflight.removeValue(forKey: model.id)
            // Clean up any stale version subdirectories or empty model staging container on activation.
            discardStaging(modelID: model.id)
            let warning = saveTerminalStatus(modelID: model.id, status: .installed, receivedBytes: totalBytes)
            traceCurrentState(
                layer: "filesystem",
                event: "atomic-publication-completed",
                modelID: model.id,
                generation: generation,
                outcome: "installed"
            )
            diagnosticsStore.recordSuccess(
                expectedBytes: totalBytes,
                reusedBytes: transferAccounting.reusedVerifiedBytes
            )
            publishSnapshot(
                modelID: model.id,
                phase: .installed,
                downloadedBytes: totalBytes,
                totalBytes: totalBytes,
                message: warning,
                generation: generation
            )
            stopDiagnosticsHeartbeat(for: model.id)
        case .failure(let error):
            // E-02: the model's Cancel owns its outcome and a superseded run owns nothing.
            // Any other end is a failure the row shows with Retry, a `.cancelled` this
            // coordinator never asked for included, and the next queued model then starts.
            let isCancellation = ModelDownloadRetryPolicy.isCancellation(error)
            let runEnd = IOSModelDownloadProgressMapping.runEnd(
                runIsCurrent: inflight[model.id]?.operationGeneration == generation,
                userCancelIntent: cancellationBarriers.contains(model.id)
            )
            guard runEnd == .reportFailure else {
                if isCancellation {
                    traceCurrentState(
                        layer: "coordinator",
                        event: "request-cancelled",
                        modelID: model.id,
                        generation: generation
                    )
                    stopDiagnosticsHeartbeat(for: model.id)
                }
                return
            }
            let isTransferFailure = isCancellation || error is HuggingFaceDownloader.DownloadError
            let classification = isTransferFailure ? "transfer" : "filesystem"
            inflight.removeValue(forKey: model.id)
            let warning = saveTerminalStatus(modelID: model.id, status: .failed)
            diagnosticsStore.recordFailure(classification: classification, error: error)
            diagnosticsStore.recordEvent(
                layer: isTransferFailure ? "downloader" : "filesystem",
                event: "request-failed",
                modelID: model.id,
                logicalRequestID: request.logicalRequestID,
                operationGeneration: generation,
                artifactVersion: request.artifactVersion,
                errorClassification: classification,
                error: error
            )
            // A transfer the downloader ended as cancelled although no Cancel asked for it
            // (E-02) is a failure offered for Retry, never a silent cancellation. It carries
            // no message, so the row shows the localized delivery failure.
            let failureClass: ModelUpdateFailure = isCancellation ? .other : ModelUpdateFailure.classify(error)
            publishFailed(
                modelID: model.id,
                message: warning ?? (isCancellation
                    ? nil
                    : IOSAppLanguage.shared.presentation.modelDeliveryErrorMessage(
                        error,
                        failureClass: failureClass
                    )),
                failureClass: failureClass
            )
            stopDiagnosticsHeartbeat(for: model.id)
        }
        await startPendingDownloads()
    }

    private func makeSharedDownloader() -> HuggingFaceDownloader {
        var engineConfig = HuggingFaceDownloader.Configuration()
        engineConfig.maxConcurrentFiles = 6
        // Chunked transfers are the iOS default since 2026-08-11 (maintainer call,
        // recorded in docs/reference/model-delivery.md: the macOS controlled
        // comparison established the CDN's per-connection shaping and an 87% median
        // improvement on the identical code path, and the live canonical on-device
        // delivery confirmed multi-gigabyte installs completing in minutes where the
        // legacy single stream crawled at 2-6 MB/s). Range-qualified schema-v2 task
        // identities survive background relaunch adoption, chunk transfers fan out
        // to the daemon up front, and the completed-range sidecar makes the sparse
        // partial resumable across process death. 128 MiB ranges — larger than the
        // foreground 64 MiB — bound per-task daemon overhead and the background
        // scheduler's small-range throttling. The registered knob (inert without
        // QWENVOICE_DEBUG) keeps `legacy` as the regression-comparison arm.
        engineConfig.chunkLargeFiles = true
        engineConfig.chunkTargetSize = 128 * 1024 * 1024
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
        switch RuntimeDebugGate.value(for: "QVOICE_DOWNLOAD_ENGINE_PROFILE")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "legacy":
            engineConfig.chunkLargeFiles = false
        case "chunked", "chunked-multisession":
            // The default; multisession has no meaning on a background session
            // (every chunk task must ride the one persistent session).
            break
        case "chunked-bounded":
            // PA-29 comparison arm: at most four ranges per file in flight instead
            // of submitting every range to the daemon up front.
            engineConfig.backgroundInFlightRangeLimit = 4
        default:
            break
        }
        #endif

        let sessionConfig = URLSessionConfiguration.background(
            withIdentifier: configuration.backgroundSessionIdentifier
        )
        sessionConfig.isDiscretionary = false
        sessionConfig.waitsForConnectivity = true
        sessionConfig.sessionSendsLaunchEvents = true
        sessionConfig.httpMaximumConnectionsPerHost = 6
        // Multi-gigabyte model artifacts ride cellular only when the user opts in
        // (RF-35). Wi-Fi Assist silently reroutes flaky-Wi-Fi traffic over LTE and
        // collapsed these downloads to sub-MB/s, so the session allows cellular and
        // every request carries the opt-in: a request built while it is off stays
        // pinned to Wi-Fi regardless of OS-level assist settings (task metrics
        // recorded per transfer prove the path taken).
        sessionConfig.allowsCellularAccess = true
        engineConfig.cellularAccess = { IOSAppDefaults.cellularModelDownloadsAllowed }
        engineConfig.defersBackgroundEventCompletionToCaller = true

        return HuggingFaceDownloader(
            progressHandler: { [weak self] progress in
                Task { @MainActor [weak self] in self?.handleProgress(progress) }
            },
            sessionConfiguration: sessionConfig,
            engineConfiguration: engineConfig,
            durableTemporaryDirectory: AppPaths.modelDownloadDelegateFilesDir,
            // The diagnostics store is internally serialized. Record synchronously so the
            // terminal success summary cannot overtake URLSession's final task metrics.
            transferMetricsHandler: { [diagnosticsStore] metrics in
                diagnosticsStore.record(metrics: metrics)
            },
            verifiedArtifactHandler: { @concurrent [weak self] receipt, operation in
                await self?.recordVerifiedFile(receipt, operation: operation)
            },
            lifecycleEventHandler: { [diagnosticsStore] event in
                diagnosticsStore.recordEvent(
                    layer: "url-session",
                    event: event.event,
                    modelID: event.identity?.modelID,
                    logicalRequestID: event.identity?.logicalRequestID,
                    artifactVersion: event.identity?.artifactVersion,
                    durableBytes: event.transferredBytes,
                    totalBytes: event.identity?.expectedSize,
                    taskCount: event.taskCount,
                    taskID: event.taskID
                )
            },
            rangeRetryHandler: { [diagnosticsStore] event in
                diagnosticsStore.record(rangeRetry: event)
            },
            backgroundSessionCompletionHandler: { [weak self] identifier in
                Task { @MainActor [weak self] in
                    self?.handleBackgroundSessionDidFinishEvents(identifier: identifier)
                }
            },
            backgroundTasksSubmittedHandler: { [weak self] operation in
                Task { @MainActor [weak self] in
                    self?.handleBackgroundTasksSubmitted(operation)
                }
            },
            artifactURLPolicy: ModelArtifactURLPolicy(
                allowedInitialHosts: configuration.allowedHosts,
                allowedRedirectHostSuffixes: configuration.allowedRedirectHostSuffixes
            )
        )
    }

    private func currentDownload(
        for operation: HuggingFaceDownloader.RepositoryOperation?
    ) -> InFlightDownload? {
        guard let operation, let active = inflight[operation.request.modelID],
              IOSModelDownloadProgressMapping.accepts(
                  operation, active: active.operation, userCancelIntent: cancellationBarriers.contains(active.modelID)
              ) else { return nil }
        return active
    }

    private func handleProgress(_ progress: HuggingFaceDownloader.RepositoryProgress) {
        // E-02: a `.cancelling` the downloader reports while a failed file stops its
        // siblings maps to no update, so it can neither freeze the row at Cancelling nor
        // record `cancelRequested`; while the user's Cancel runs, nothing here does.
        guard let active = currentDownload(for: progress.operation),
              let descriptor = modelAssetStore.descriptor(id: active.modelID)?.model,
              descriptor.artifactVersion == active.operation.request.artifactVersion,
              let update = IOSModelDownloadProgressMapping.update(
                  for: progress.phase,
                  userCancelIntent: cancellationBarriers.contains(active.modelID)
              ) else { return }
        diagnosticsStore.record(progress: progress)
        let reportedPhase = update.displayPhase
        let phase = IOSModelDownloadConnectivityPolicy.effectiveDisplayPhase(
            reportedPhase: reportedPhase,
            networkState: currentNetworkState,
            requestAllowsCellular: active.requestAllowsCellular
        )
        if phase == .retrying {
            retryProgressResetModels.insert(active.modelID)
        }
        let visibleBytes = ModelDownloadProgressReconciler.visibleBytes(
            current: progress.downloadedBytes,
            persisted: ledgerReceivedBytes(modelID: active.modelID),
            total: active.totalBytes,
            persistedBytesAreValid: !retryProgressResetModels.contains(active.modelID)
        )
        let visibleTotalBytes = progress.totalBytes > 0 ? progress.totalBytes : active.totalBytes
        let actualReusedBytes = max(0, progress.preverifiedBytes)
        if var updated = inflight[active.modelID], updated.operationGeneration == active.operationGeneration {
            updated.reusedBytes = actualReusedBytes
            updated.lastReportedPhase = reportedPhase
            updated.lastPublishedPhase = phase
            updated.lastReportedBytes = visibleBytes
            updated.lastReportedTotalBytes = visibleTotalBytes
            inflight[active.modelID] = updated
        }
        let visibleSpeed: Int64? = {
            guard phase == .downloading,
                  visibleBytes < visibleTotalBytes,
                  let speed = progress.bytesPerSecond,
                  speed > 0 else { return nil }
            return speed
        }()
        let visibleETA = visibleSpeed.map { speed in
            Double(max(visibleTotalBytes - visibleBytes, 0)) / Double(speed)
        }
        if shouldTraceDiagnosticProgress(
            modelID: active.modelID,
            phase: phase,
            bytes: visibleBytes,
            totalBytes: visibleTotalBytes
        ) {
            diagnosticsStore.recordEvent(
                layer: "downloader",
                event: "progress",
                modelID: active.modelID,
                logicalRequestID: active.logicalRequestID,
                operationGeneration: active.operationGeneration,
                artifactVersion: descriptor.artifactVersion,
                phase: phase.rawValue,
                durableBytes: visibleBytes,
                totalBytes: visibleTotalBytes,
                verifiedFileCount: progress.completedFiles,
                errorClassification: phase == .retrying
                    ? (progress.retryReason?.rawValue ?? "unknown")
                    : nil
            )
        }
        guard persistProgressIfNeeded(
            operation: active.operation,
            status: update.ledgerStatus,
            bytes: visibleBytes,
            retryCount: progress.retryCount,
            allowByteRegression: retryProgressResetModels.contains(active.modelID)
        ) else { return }
        let localizedMessage: String? = switch phase {
        case .downloading where progress.isStalled:
            IOSAppLanguage.shared.presentation.modelDownloadStalled
        case .retrying:
            progress.retryReason.flatMap(IOSAppLanguage.shared.presentation.downloadRetryReasonDetail)
        default:
            nil
        }
        publishSnapshot(
            modelID: active.modelID,
            phase: phase,
            downloadedBytes: visibleBytes,
            totalBytes: visibleTotalBytes,
            reusedBytes: actualReusedBytes,
            bytesPerSecond: visibleSpeed,
            estimatedSecondsRemaining: visibleETA,
            retryCount: progress.retryCount,
            message: localizedMessage,
            generation: active.operationGeneration,
            estimatedBytes: descriptor.estimatedDownloadBytes
        )
    }

    private func shouldTraceDiagnosticProgress(
        modelID: String,
        phase: IOSModelDeliverySnapshot.Phase,
        bytes: Int64,
        totalBytes: Int64
    ) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let previous = lastDiagnosticProgressTrace[modelID]
        let shouldRecord = previous == nil
            || previous?.phase != phase
            || (bytes >= totalBytes && previous?.bytes != bytes)
            || now - (previous?.uptime ?? 0) >= 5
        if shouldRecord {
            lastDiagnosticProgressTrace[modelID] = (now, phase, bytes)
        }
        return shouldRecord
    }

    private func resolveFiles(entry: IOSModelCatalogEntry) -> [HuggingFaceDownloader.RepoFile] {
        entry.files.map { file in
            HuggingFaceDownloader.RepoFile(
                path: file.relativePath,
                size: file.sizeBytes,
                sha256: file.sha256,
                absoluteURL: try? IOSModelDeliverySupport.downloadURL(
                    for: file,
                    entry: entry,
                    configuration: configuration
                )
            )
        }
    }

    private func fetchCatalog() async throws -> IOSModelCatalogDocument {
        if let cachedCatalog { return cachedCatalog }
        let document: IOSModelCatalogDocument
        if configuration.catalogURL.isBundledModelCatalog {
            guard let url = Bundle.main.url(
                forResource: IOSModelDeliveryConfiguration.bundledCatalogResourceName,
                withExtension: IOSModelDeliveryConfiguration.bundledCatalogResourceExtension
            ) else {
                throw IOSModelDeliveryError.invalidCatalog("Bundled iPhone model catalog is missing.")
            }
            document = try JSONDecoder().decode(IOSModelCatalogDocument.self, from: Data(contentsOf: url))
        } else {
            let (data, response) = try await catalogSession.data(from: configuration.catalogURL)
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else {
                throw IOSModelDeliveryError.invalidCatalog("Catalog endpoint returned an unexpected response.")
            }
            document = try JSONDecoder().decode(IOSModelCatalogDocument.self, from: data)
        }
        cachedCatalog = document
        return document
    }

    private func productionDeliveryPlan(
        for model: ModelDescriptor,
        matching entry: IOSModelCatalogEntry
    ) async throws -> ProductionModelCatalog.ArtifactDeliveryPlan {
        let catalog: ProductionModelCatalog
        if let cachedProductionCatalog {
            catalog = cachedProductionCatalog
        } else {
            guard let url = Bundle.main.url(
                forResource: "qwenvoice_production_model_catalog",
                withExtension: "json"
            ) else {
                throw ProductionModelCatalog.Error.unreadable(
                    "Bundled production model catalog is missing."
                )
            }
            catalog = try ProductionModelCatalog(contentsOf: url)
            cachedProductionCatalog = catalog
        }
        let artifact = try catalog.artifactMatchingDescriptor(
            platform: .iOS,
            folder: model.folder,
            repo: model.huggingFaceRepo,
            revision: model.huggingFaceRevision,
            artifactVersion: model.artifactVersion,
            estimatedDownloadBytes: model.estimatedDownloadBytes,
            requiredRelativePaths: model.requiredRelativePaths
        )
        let productionFiles = Dictionary(uniqueKeysWithValues: artifact.files.map {
            ($0.relativePath, ($0.sizeBytes, $0.sha256))
        })
        guard artifact.totalBytes == entry.totalBytes,
              productionFiles.count == entry.files.count,
              entry.files.allSatisfy({ file in
                  guard let expected = productionFiles[file.relativePath] else { return false }
                  return expected.0 == file.sizeBytes && expected.1 == file.sha256
              }) else {
            throw ProductionModelCatalog.Error.descriptorMismatch(
                identity: artifact.identity,
                reason: "iPhone delivery catalog differs from the authenticated production catalog"
            )
        }
        let modelsRoot = AppPaths.modelsDir
        let outcome: Result<ProductionModelCatalog.ArtifactDeliveryPlan, any Error> =
            await IOSBackgroundTime.hold("vocello.model-delivery.plan") {
                await Task.detached(priority: .utility) { @concurrent () async -> Result<ProductionModelCatalog.ArtifactDeliveryPlan, any Error> in
                    Result { try catalog.deliveryPlan(for: artifact, modelsRoot: modelsRoot) }
                }.value
            }
        return try outcome.get()
    }

    private func makeLedgerRequest(
        model: ModelDescriptor,
        entry: IOSModelCatalogEntry,
        totalBytes: Int64
    ) -> IOSModelDownloadLedger.Request {
        IOSModelDownloadLedger.Request(
            logicalRequestID: UUID().uuidString,
            modelID: model.id,
            artifactVersion: model.artifactVersion,
            repo: model.huggingFaceRepo,
            revision: model.huggingFaceRevision ?? "main",
            targetFolder: model.installDirectory(in: AppPaths.modelsDir).lastPathComponent,
            expectedFiles: entry.files.map(\.relativePath).sorted(),
            verifiedFiles: [],
            retryCount: 0,
            receivedBytes: 0,
            totalBytes: totalBytes,
            status: .queued,
            allowsCellular: IOSAppDefaults.cellularModelDownloadsAllowed
        )
    }

    private func prepareDirectories() throws {
        for directory in [
            AppPaths.modelsDir,
            AppPaths.modelDownloadRootDir,
            AppPaths.modelDownloadStagingDir,
            AppPaths.modelDownloadDelegateFilesDir,
            AppPaths.modelDownloadDiagnosticsDir,
        ] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? IOSModelDeliverySupport.excludeFromBackup(directory)
        }
    }

    /// IOS-20: an unreadable or newer-schema ledger is set aside (and recorded as a
    /// typed diagnostic) instead of blocking every later install.
    private func loadLedgerRecoveringUnusableDocument() throws -> IOSModelDownloadLedger {
        let recovery = try ledgerStore.loadRecoveringUnusableDocument()
        if let reason = recovery.setAsideReason {
            diagnosticsStore.recordFailure(classification: "ledger-set-aside", error: reason)
        }
        return recovery.ledger
    }

    private func stagingContainer(modelID: String) -> URL {
        ModelDownloadStagingPaths.modelContainer(
            in: AppPaths.modelDownloadStagingDir,
            modelID: modelID
        )
    }

    private func stagingRoot(modelID: String, artifactVersion: String) -> URL {
        ModelDownloadStagingPaths.versionedStagingRoot(
            in: AppPaths.modelDownloadStagingDir,
            modelID: modelID,
            artifactVersion: artifactVersion
        )
    }

    private func pruneStaleStagingVersions(modelID: String, keeping artifactVersion: String) {
        _ = ModelDownloadStagingPaths.pruneStaleVersions(
            in: AppPaths.modelDownloadStagingDir,
            modelID: modelID,
            keepingArtifactVersion: artifactVersion,
            fileManager: fileManager
        )
    }

    private func discardStaging(modelID: String) {
        try? fileManager.removeItem(at: stagingContainer(modelID: modelID))
    }

    @discardableResult
    private func persistProgressIfNeeded(
        operation: HuggingFaceDownloader.RepositoryOperation,
        status: IOSModelDownloadLedger.Status,
        bytes: Int64,
        retryCount: Int,
        allowByteRegression: Bool = false
    ) -> Bool {
        let modelID = operation.request.modelID
        guard currentDownload(for: operation) != nil else { return false }
        do {
            var ledger = try ledgerStore.load()
            guard let index = ledger.requests.firstIndex(where: { $0.modelID == modelID }),
                  ledger.requests[index].logicalRequestID == operation.request.logicalRequestID,
                  ledger.requests[index].artifactVersion == operation.request.artifactVersion else {
                return false
            }
            let durableStatus = ledger.requests[index].status
            guard durableStatus != .cancelRequested, durableStatus != .deleted else {
                cancellationBarriers.insert(modelID)
                return false
            }

            guard durableStatus != .failed, durableStatus != .installed else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            let last = lastLedgerProgressWrite[modelID] ?? 0
            guard now - last >= 0.5 || status != .downloading else { return true }
            ledger.requests[index].status = status
            ledger.requests[index].receivedBytes = allowByteRegression
                ? min(max(0, bytes), ledger.requests[index].totalBytes)
                : max(ledger.requests[index].receivedBytes, bytes)
            ledger.requests[index].retryCount = max(ledger.requests[index].retryCount, retryCount)
            try ledgerStore.save(ledger)
            let request = ledger.requests[index]
            diagnosticsStore.recordEvent(
                layer: "ledger",
                event: "write",
                modelID: modelID,
                logicalRequestID: request.logicalRequestID,
                artifactVersion: request.artifactVersion,
                phase: status.rawValue,
                durableBytes: request.receivedBytes,
                totalBytes: request.totalBytes,
                expectedFileCount: request.expectedFiles.count,
                verifiedFileCount: request.verifiedFiles.count,
                ledgerStatus: request.status.rawValue,
                outcome: "saved"
            )
            lastLedgerProgressWrite[modelID] = now
            return true
        } catch {
            diagnosticsStore.recordFailure(classification: "ledger-write", error: error)
            return false
        }
    }

    private func recordVerifiedFile(
        _ receipt: VerifiedArtifactReceipt,
        operation: HuggingFaceDownloader.RepositoryOperation?
    ) {
        guard let active = currentDownload(for: operation),
              receipt.artifactVersion == active.operation.request.artifactVersion else { return }
        let modelID = active.modelID
        do {
            try persistLedgerUpdate(modelID: modelID) { request in
                guard request.logicalRequestID == active.logicalRequestID,
                      request.artifactVersion == receipt.artifactVersion,
                      request.restoreAction(artifactIsCurrent: true, targetIsInstalled: false) == .requeue else { return }
                request.verifiedFiles.removeAll { $0.relativePath == receipt.relativePath }
                request.verifiedFiles.append(.init(
                    relativePath: receipt.relativePath,
                    expectedSize: receipt.expectedSize,
                    sha256: receipt.expectedSHA256
                ))
                request.verifiedFiles.sort { $0.relativePath < $1.relativePath }
            }
            traceCurrentState(layer: "verification", event: "file-verified", modelID: modelID)
        } catch {
            diagnosticsStore.recordFailure(classification: "ledger-write", error: error)
        }
    }

    /// Critical cancellation transitions use this throwing path. Best-effort
    /// ledger updates are acceptable for progress diagnostics, but never for a
    /// state that authorizes task cancellation or destructive staging cleanup.
    private func persistLedgerUpdate(
        modelID: String,
        mutate: (inout IOSModelDownloadLedger.Request) -> Void
    ) throws {
        var ledger = try ledgerStore.load()
        guard ledger.requests.contains(where: { $0.modelID == modelID }) else {
            throw IOSModelDownloadLedgerError.invalidDocument
        }
        updateRequest(modelID, in: &ledger, mutate: mutate)
        try ledgerStore.save(ledger)
    }

    private func persistCancellationStatus(
        modelID: String,
        status: IOSModelDownloadLedger.Status
    ) -> Bool {
        do {
            try persistLedgerUpdate(modelID: modelID) { $0.status = status }
            return true
        } catch {
            diagnosticsStore.recordFailure(
                classification: "cancellation-ledger-write",
                error: error
            )
            return false
        }
    }

    /// Tombstones a pre-existing ledger record when cancelling during `.preparing` (where a
    /// brand-new install may not yet have written a ledger entry, whereas a Retry of a `.failed`
    /// install does, RB-10). Returns `true` when no record exists or the update was saved.
    private func persistCancellationStatusIfPresent(
        modelID: String,
        status: IOSModelDownloadLedger.Status
    ) -> Bool {
        do {
            var ledger = try ledgerStore.load()
            guard ledger.requests.contains(where: { $0.modelID == modelID }) else {
                return true
            }
            updateRequest(modelID, in: &ledger) { $0.status = status }
            try ledgerStore.save(ledger)
            return true
        } catch {
            diagnosticsStore.recordFailure(
                classification: "cancellation-ledger-write",
                error: error
            )
            return false
        }
    }

    private func publishCancellationPersistenceFailure(modelID: String) {
        publishSnapshot(
            modelID: modelID,
            phase: .failed,
            downloadedBytes: ledgerReceivedBytes(modelID: modelID),
            totalBytes: inflight[modelID]?.totalBytes
                ?? modelAssetStore.descriptor(id: modelID)?.model.estimatedDownloadBytes,
            message: IOSAppLanguage.shared.presentation.modelCancelPersistenceFailed,
            generation: beginOperation()
        )
    }

    /// The transfer may cross its synchronous atomic-install boundary just as
    /// cancellation arrives. Never tombstone that request while leaving a
    /// newly installed target behind.
    private func rollbackRacedInstallationIfNeeded(_ active: InFlightDownload) -> Bool {
        guard !active.targetWasAvailableAtStart,
              let model = modelAssetStore.descriptor(id: active.modelID)?.model,
              model.isAvailable(in: AppPaths.modelsDir, fileManager: fileManager) else {
            return true
        }
        do {
            try IOSBackgroundTime.holdSync("vocello.model-delivery.rollback") {
                try SharedModelComponentStore(modelsRoot: AppPaths.modelsDir).deleteModel(
                    modelFolder: active.targetDir.lastPathComponent,
                    reclamation: .background
                )
            }
            return true
        } catch {
            diagnosticsStore.recordFailure(
                classification: "cancellation-install-rollback",
                error: error
            )
            return false
        }
    }

    /// If rollback cannot remove a target that completed during cancellation,
    /// make the installed state durable before exposing it. A failed ledger
    /// write must never produce a false terminal-success snapshot.
    private func reconcileInstalledAfterCancellationCleanupFailure(_ active: InFlightDownload) {
        do {
            try persistLedgerUpdate(modelID: active.modelID) { request in
                request.status = .installed
                request.receivedBytes = max(request.receivedBytes, active.totalBytes)
                request.totalBytes = max(request.totalBytes, active.totalBytes)
            }
            cancellationBarriers.remove(active.modelID)
            publishSnapshot(
                modelID: active.modelID,
                phase: .installed,
                downloadedBytes: active.totalBytes,
                totalBytes: active.totalBytes,
                message: nil,
                generation: beginOperation()
            )
        } catch {
            diagnosticsStore.recordFailure(
                classification: "cancellation-install-reconcile",
                error: error
            )
            publishSnapshot(
                modelID: active.modelID,
                phase: .failed,
                downloadedBytes: active.totalBytes,
                totalBytes: active.totalBytes,
                message: IOSAppLanguage.shared.presentation.modelCancelReconciliationFailed,
                generation: beginOperation()
            )
        }
    }

    /// A completion can win the race with a user's Cancel tap. Re-publish the
    /// durable/current outcome instead of leaving an optimistic UI state behind.
    private func reconcileNoOpCancellation(modelID: String) {
        let durableStatus = try? ledgerStore.load().requests
            .first(where: { $0.modelID == modelID })?.status
        if durableStatus == .cancelRequested || durableStatus == .deleted {
            publishTerminal(modelID: modelID, phase: .deleted)
            return
        }
        if let model = modelAssetStore.descriptor(id: modelID)?.model,
           model.isAvailable(in: AppPaths.modelsDir, fileManager: fileManager) {
            publishSnapshot(
                modelID: modelID,
                phase: .installed,
                downloadedBytes: model.estimatedDownloadBytes ?? 0,
                totalBytes: model.estimatedDownloadBytes,
                message: nil,
                generation: beginOperation()
            )
            return
        }
        publishFailed(
            modelID: modelID,
            message: IOSAppLanguage.shared.presentation.modelDeliveryErrorMessage(.other)
        )
    }

    private func updateRequest(
        _ modelID: String,
        in ledger: inout IOSModelDownloadLedger,
        mutate: (inout IOSModelDownloadLedger.Request) -> Void
    ) {
        guard let index = ledger.requests.firstIndex(where: { $0.modelID == modelID }) else { return }
        mutate(&ledger.requests[index])
    }

    private func ledgerRequest(
        _ modelID: String,
        in ledger: IOSModelDownloadLedger
    ) -> IOSModelDownloadLedger.Request? {
        ledger.requests.first(where: { $0.modelID == modelID })
    }

    private func ledgerReceivedBytes(modelID: String) -> Int64 {
        (try? ledgerStore.load().requests.first(where: { $0.modelID == modelID })?.receivedBytes) ?? 0
    }

    /// Surface storage failures without undoing a completed install or deletion.
    private func saveTerminalStatus(
        modelID: String,
        status: IOSModelDownloadLedger.Status,
        receivedBytes: Int64? = nil
    ) -> String? {
        do {
            try ledgerStore.saveTerminal(modelID: modelID, status: status, receivedBytes: receivedBytes)
            return nil
        } catch {
            let classification = error is IOSModelDownloadLedgerStore.TerminalError
                ? "terminal-ledger-and-resume-permit" : "terminal-ledger-write"
            diagnosticsStore.recordFailure(classification: classification, error: error)
            return IOSAppLanguage.shared.presentation.modelDeliveryPersistenceFailed
        }
    }

    private func beginOperation() -> UInt64 {
        operationGeneration += 1
        return operationGeneration
    }

    private func publishSnapshot(
        for model: ModelDescriptor,
        phase: IOSModelDeliverySnapshot.Phase,
        downloadedBytes: Int64
    ) {
        publishSnapshot(
            modelID: model.id,
            phase: phase,
            downloadedBytes: downloadedBytes,
            totalBytes: model.estimatedDownloadBytes,
            message: nil,
            generation: beginOperation(),
            estimatedBytes: model.estimatedDownloadBytes
        )
    }

    private func publishSnapshot(
        modelID: String,
        phase: IOSModelDeliverySnapshot.Phase,
        downloadedBytes: Int64,
        totalBytes: Int64?,
        reusedBytes: Int64 = 0,
        bytesPerSecond: Int64? = nil,
        estimatedSecondsRemaining: Double? = nil,
        retryCount: Int = 0,
        message: String?,
        failureClass: ModelUpdateFailure? = nil,
        generation: UInt64,
        estimatedBytes: Int64? = nil
    ) {
        let snapshot = IOSModelDeliverySnapshot(
            modelID: modelID,
            phase: phase,
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
            estimatedBytes: estimatedBytes ?? modelAssetStore.descriptor(id: modelID)?.model.estimatedDownloadBytes,
            reusedBytes: reusedBytes,
            bytesPerSecond: bytesPerSecond,
            estimatedSecondsRemaining: estimatedSecondsRemaining,
            retryCount: retryCount,
            message: message,
            failureClass: failureClass,
            operationGeneration: generation
        )
        let now = ProcessInfo.processInfo.systemUptime
        let previousTrace = lastDiagnosticSnapshotTrace[modelID]
        if previousTrace == nil
            || previousTrace?.phase != phase
            || phase == .installed || phase == .failed || phase == .deleted
            || now - (previousTrace?.uptime ?? 0) >= 5 {
            lastDiagnosticSnapshotTrace[modelID] = (now, phase, downloadedBytes)
            diagnosticsStore.recordEvent(
                layer: "coordinator",
                event: "snapshot-published",
                modelID: modelID,
                logicalRequestID: inflight[modelID]?.logicalRequestID,
                operationGeneration: generation,
                artifactVersion: modelAssetStore.descriptor(id: modelID)?.model.artifactVersion,
                phase: phase.rawValue,
                durableBytes: downloadedBytes,
                totalBytes: totalBytes
            )
        }
        snapshotSink(snapshot)
    }

    private func startDiagnosticsHeartbeat(modelID: String, generation: UInt64) {
        diagnosticsHeartbeat?.cancel()
        diagnosticsHeartbeatOwner.claim(for: modelID)
        diagnosticsHeartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self,
                      self.inflight[modelID]?.operationGeneration == generation else { return }
                let activeTaskCount = await self.downloader.diagnosticActiveTaskCount()
                self.traceCurrentState(
                    layer: "coordinator",
                    event: "heartbeat",
                    modelID: modelID,
                    generation: generation,
                    taskCount: activeTaskCount
                )
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// Stops the heartbeat only when `modelID`'s transfer owns it (A5-04).
    private func stopDiagnosticsHeartbeat(for modelID: String) {
        guard diagnosticsHeartbeatOwner.release(for: modelID) else { return }
        diagnosticsHeartbeat?.cancel()
        diagnosticsHeartbeat = nil
    }

    private func traceCurrentState(
        layer: String,
        event: String,
        modelID: String,
        generation: UInt64? = nil,
        outcome: String? = nil,
        taskCount: Int? = nil
    ) {
        let request = try? ledgerStore.load().requests.first { $0.modelID == modelID }
        let model = modelAssetStore.descriptor(id: modelID)?.model
        let staging = stagingInventory(
            modelID: modelID,
            artifactVersion: request?.artifactVersion ?? model?.artifactVersion
        )
        diagnosticsStore.recordEvent(
            layer: layer,
            event: event,
            modelID: modelID,
            logicalRequestID: request?.logicalRequestID ?? inflight[modelID]?.logicalRequestID,
            operationGeneration: generation ?? inflight[modelID]?.operationGeneration,
            artifactVersion: request?.artifactVersion ?? model?.artifactVersion,
            phase: request?.status.rawValue,
            durableBytes: request?.receivedBytes,
            totalBytes: request?.totalBytes,
            expectedFileCount: request?.expectedFiles.count,
            verifiedFileCount: request?.verifiedFiles.count,
            taskCount: taskCount ?? (inflight[modelID] == nil ? 0 : 1),
            stagingFileCount: staging.fileCount,
            stagingBytes: staging.bytes,
            targetAvailable: model?.isAvailable(in: AppPaths.modelsDir, fileManager: fileManager),
            ledgerStatus: request?.status.rawValue,
            outcome: outcome
        )
    }

    private func stagingInventory(
        modelID: String,
        artifactVersion: String?
    ) -> (fileCount: Int, bytes: Int64) {
        let root = artifactVersion.map {
            stagingRoot(modelID: modelID, artifactVersion: $0)
        } ?? stagingContainer(modelID: modelID)
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            count += 1
            bytes += Int64(values.fileSize ?? 0)
        }
        return (count, bytes)
    }

    private func publishTerminal(
        modelID: String,
        phase: IOSModelDeliverySnapshot.Phase,
        message: String? = nil
    ) {
        publishSnapshot(
            modelID: modelID,
            phase: phase,
            downloadedBytes: 0,
            totalBytes: nil,
            message: message,
            generation: beginOperation()
        )
    }

    private func publishFailed(
        modelID: String,
        message: String?,
        failureClass: ModelUpdateFailure? = nil
    ) {
        publishSnapshot(
            modelID: modelID,
            phase: .failed,
            downloadedBytes: ledgerReceivedBytes(modelID: modelID),
            totalBytes: modelAssetStore.descriptor(id: modelID)?.model.estimatedDownloadBytes,
            message: message,
            failureClass: failureClass,
            generation: beginOperation()
        )
    }

    private func migrateV1IfNeeded() async throws {
        let legacyURL = AppPaths.iosInFlightDownloadsFile
        guard fileManager.fileExists(atPath: legacyURL.path) else { return }
        let data = try Data(contentsOf: legacyURL)
        let legacy = try JSONDecoder().decode(IOSLegacyInFlightDownloadsDocument.self, from: data)
        guard legacy.schemaVersion == 1 else {
            throw IOSModelDownloadLedgerError.unsupportedSchema(legacy.schemaVersion)
        }

        var ledger = try loadLedgerRecoveringUnusableDocument()
        for record in legacy.downloads {
            let legacyConfig = URLSessionConfiguration.background(
                withIdentifier: record.backgroundSessionIdentifier
            )
            let legacySession = URLSession(configuration: legacyConfig)
            let tasks = await withCheckedContinuation { continuation in
                legacySession.getAllTasks { continuation.resume(returning: $0) }
            }
            await withTaskGroup(of: Void.self) { group in
                for case let task as URLSessionDownloadTask in tasks {
                    group.addTask { @concurrent in
                        await withCheckedContinuation { continuation in
                            task.cancel { _ in continuation.resume() }
                        }
                    }
                }
            }
            guard await waitUntilSessionIsEmpty(legacySession) else {
                legacySession.invalidateAndCancel()
                throw IOSModelDownloadLedgerError.invalidDocument
            }
            legacySession.finishTasksAndInvalidate()

            guard let descriptor = modelAssetStore.descriptor(id: record.modelID)?.model,
                  descriptor.artifactVersion == record.artifactVersion,
                  let entry = try? IOSModelDeliverySupport.matchingCatalogEntry(
                    for: descriptor,
                    in: try await fetchCatalog(),
                    configuration: configuration
                  ) else { continue }
            try migrateLegacyStagingIfPresent(record: record)
            if !ledger.requests.contains(where: { $0.modelID == record.modelID }) {
                ledger.requests.append(makeLedgerRequest(
                    model: descriptor,
                    entry: entry,
                    totalBytes: record.totalBytes
                ))
            }
        }
        try ledgerStore.save(ledger)
        try fileManager.removeItem(at: legacyURL)
    }

    private func waitUntilSessionIsEmpty(_ session: URLSession) async -> Bool {
        for _ in 0..<100 {
            let tasks = await withCheckedContinuation { continuation in
                session.getAllTasks { continuation.resume(returning: $0) }
            }
            if tasks.isEmpty { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Move recoverable v1 partials into the single v2 staging hierarchy. Conflicting files are
    /// retained under `legacy-conflicts` for a clean revalidation instead of being discarded or
    /// trusted without hashing.
    private func migrateLegacyStagingIfPresent(record: IOSLegacyInFlightDownloadRecord) throws {
        let targetName = URL(fileURLWithPath: record.targetFolderPath).lastPathComponent
        guard !targetName.isEmpty else { return }
        let legacyRoot = AppPaths.modelsDir
            .appendingPathComponent(".qwenvoice-downloads", isDirectory: true)
            .appendingPathComponent(targetName, isDirectory: true)
        guard fileManager.fileExists(atPath: legacyRoot.path) else { return }

        let destinationRoot = stagingRoot(
            modelID: record.modelID,
            artifactVersion: record.artifactVersion
        )
        try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        guard let enumerator = fileManager.enumerator(
            at: legacyRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let legacyComponents = legacyRoot.standardizedFileURL.pathComponents
        for case let source as URL in enumerator {
            let values = try source.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let relativeComponents = source.standardizedFileURL.pathComponents
                .dropFirst(legacyComponents.count)
            guard !relativeComponents.isEmpty,
                  !relativeComponents.contains("..") else { continue }
            let relativePath = relativeComponents.joined(separator: "/")
            var destination = destinationRoot.appendingPathComponent(relativePath)
            if fileManager.fileExists(atPath: destination.path) {
                let sourceSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                let destinationSize = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -2
                if sourceSize == destinationSize {
                    try fileManager.removeItem(at: source)
                    continue
                }
                destination = destinationRoot
                    .appendingPathComponent("legacy-conflicts", isDirectory: true)
                    .appendingPathComponent("\(UUID().uuidString)-\(source.lastPathComponent)")
            }
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.moveItem(at: source, to: destination)
        }
        try? fileManager.removeItem(at: legacyRoot)
    }
}
