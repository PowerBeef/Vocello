import Foundation
import Observation
import QwenVoiceCore
import OSLog

/// Manages model install state, repairability, download, and delete flows.
@MainActor
@Observable
final class ModelManagerViewModel {

    struct DownloadProgress: Equatable, Sendable {
        enum Phase: String, Equatable, Sendable {
            case queued
            case waitingForConnectivity
            case downloading
            case retrying
            case verifying
            case installing
            case cancelling
        }

        let downloadedBytes: Int64
        let totalBytes: Int64?
        let preverifiedBytes: Int64
        let completedFiles: Int
        let totalFiles: Int?
        let bytesPerSecond: Int64?
        let isStalled: Bool
        let estimatedSecondsRemaining: Double?
        let retryCount: Int
        let retryReason: HuggingFaceDownloader.RetryReason?
        let phase: Phase

        var transferAccounting: ModelTransferAccounting? {
            ModelTransferAccounting.compute(
                durableBytes: downloadedBytes,
                catalogBytes: totalBytes,
                reusedBytes: preverifiedBytes
            )
        }

        static let initial = DownloadProgress(
            downloadedBytes: 0,
            totalBytes: nil,
            preverifiedBytes: 0,
            completedFiles: 0,
            totalFiles: nil,
            bytesPerSecond: nil,
            isStalled: false,
            estimatedSecondsRemaining: nil,
            retryCount: 0,
            retryReason: nil,
            phase: .downloading
        )
    }

    enum ModelStatus: Equatable {
        case checking
        case notDownloaded(message: String?)
        case downloading(progress: DownloadProgress)
        case repairAvailable(sizeBytes: Int, missingRequiredPaths: [String], message: String?)
        case updateAvailable(sizeBytes: Int, stalePaths: [String], message: String? = nil)
        /// RF-59: the mode's model from an earlier Vocello must be replaced; nothing usable is
        /// installed (`ModelUpdatePlan`). Unlike `updateAvailable`, the mode cannot generate.
        case updateRequired(message: String?)
        case downloaded(sizeBytes: Int)
    }

    enum ModelPackageStatusKind: Equatable {
        case checking
        case ready
        case notInstalled
        case needsRepair
        case updateAvailable
        case updateRequired
        case downloading
    }

    struct ModelPackagePresentation: Equatable {
        let kind: ModelPackageStatusKind
        let label: String
        let detail: String?
    }

    struct ModelSetupSummary: Equatable {
        let installedRecommendedCount: Int
        let totalRecommendedCount: Int

        var text: String {
            if installedRecommendedCount == totalRecommendedCount {
                return MacInterfaceText.modelsRecommendedReady
            }
            return MacInterfaceText.modelsRecommendedInstalled(String(installedRecommendedCount), String(totalRecommendedCount))
        }
    }

    enum SetupKind: Equatable, Sendable {
        case install
        /// RF-59: replacing the models of an earlier Vocello.
        case update
    }

    struct RecommendedSetupProgress: Equatable {
        let kind: SetupKind
        let completedCount: Int
        let totalCount: Int
        let currentModelID: String?

        var fraction: Double {
            guard totalCount > 0 else { return 0 }
            return Double(completedCount) / Double(totalCount)
        }
    }

    private struct InstallMetadata: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let modelID: String
        let huggingFaceRepo: String
        let huggingFaceRevision: String?
        let completedAtUTC: String
        let resolvedPath: String
        let sizeBytes: Int
        let requiredRelativePaths: [String]
        let downloadedRelativePaths: [String]
        let missingRequiredPaths: [String]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case modelID = "model_id"
            case huggingFaceRepo = "hugging_face_repo"
            case huggingFaceRevision = "hugging_face_revision"
            case completedAtUTC = "completed_at_utc"
            case resolvedPath = "resolved_path"
            case sizeBytes = "size_bytes"
            case requiredRelativePaths = "required_relative_paths"
            case downloadedRelativePaths = "downloaded_relative_paths"
            case missingRequiredPaths = "missing_required_paths"
        }
    }

    private nonisolated static let installMetadataFilename = ".qwenvoice-install-metadata.json"

    /// Bundled production catalog, loaded once for the stale-artifact probe.
    /// A missing/malformed catalog disables update detection only — the
    /// authenticated delivery path still fail-closes any actual download.
    private nonisolated static let productionCatalog: ProductionModelCatalog? = {
        guard let url = Bundle.main.url(
            forResource: "qwenvoice_production_model_catalog",
            withExtension: "json"
        ) else { return nil }
        return try? ProductionModelCatalog(contentsOf: url)
    }()

    private(set) var statuses: [String: ModelStatus] = [:]
    private(set) var modelInfoByID: [String: ModelInfo] = [:]
    private(set) var activeVariantRevision = 0
    /// "Prefer lower-memory models" in Settings, persisted under the legacy
    /// `QwenVoice.PreferSpeedEverywhere` key. When on, a mode without an
    /// explicit package choice resolves to its Speed package.
    private(set) var prefersLowerMemoryModels: Bool
    private(set) var recommendedSetupProgress: RecommendedSetupProgress?
    /// RF-59: the modes whose model from an earlier Vocello needs its update (`ModelUpdateLedger`).
    private(set) var updatePlan: ModelUpdatePlan = .empty
    /// RF-59: set once every mode's update is done in this session: the bytes the removal of the
    /// earlier models freed. The banner shows it until dismissed.
    private(set) var modelUpdateCompletion: Int64?
    @ObservationIgnored private var modelUpdateFreedBytes: Int64 = 0
    @ObservationIgnored private var sessionHadModelUpdate = false
    /// The modes the plan held at launch: the banner counts the finished ones against them.
    @ObservationIgnored private var sessionUpdateModeCount = 0
    @ObservationIgnored private var modelUpdateCompletionShown = false
    /// A download's failure class, recorded in the update ledger when the download completes.
    @ObservationIgnored private var pendingUpdateFailures: [String: ModelUpdateFailure] = [:]
    /// Too little room for the update while earlier models hold some (at launch, on the user's
    /// Update, or after a download failed for want of space).
    private(set) var modelUpdateNeedsRoom = false
    /// The earlier models are being removed so the update fits: their shared blobs stay pinned, and
    /// the banner's and Settings' buttons wait.
    private(set) var modelUpdateMakingRoom = false
    /// The last "Remove Earlier Models and Update" removed nothing, so the offer stays and the
    /// banner says why (A9). Cleared when the removal is tried again and whenever the offer goes.
    private(set) var modelUpdateRoomNotMade = false
    /// The bundled contract's registry for this Mac (no base aliases), for the update plan and the
    /// retired-folder reclamation.
    @ObservationIgnored private let updateRegistry: ContractBackedModelRegistry?
    /// Every model id the contract names on this Mac, base aliases included (the CLI uses them): a
    /// clone prompt cache for any other id is a retired model's.
    @ObservationIgnored private let currentModelIDs: Set<String>
    @ObservationIgnored private var clonePromptCachesChecked = false

    private let fileManager: FileManager
    private let modelsDirectory: URL
    /// The user's Mac memory tier, computed once at init and
    /// surfaced for UI surfaces that frame download recommendations.
    let deviceClass: NativeDeviceMemoryClass
    private var downloaders: [String: HuggingFaceDownloader] = [:]
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var stateEpochs: [String: Int] = [:]
    private var lastProgressPublishTimes: [String: ContinuousClock.Instant] = [:]
    private var refreshTask: Task<Void, Never>?
    /// A refresh asked for while one is in flight (a mutation finished during the
    /// launch content pass): the running task makes one more pass before it ends.
    private var refreshRequestedDuringFlight = false
    /// Bumped whenever a model's files change under this view model (download,
    /// delete, cancel). A refresh pass skips models mutated after it started, so a
    /// long content-digest pass never overwrites a newer mutation (PA-11).
    private var mutationGenerations: [String: Int] = [:]
    private var recommendedSetupTask: Task<Void, Never>?
    /// Identity of the current recommended setup; a cancelled setup's task
    /// never clears the state of the one that replaced it (MAC-19).
    @ObservationIgnored private var recommendedSetupID: UUID?
    /// The previous setup's download cancellations: a restarted setup waits
    /// for them, so they cannot cancel the downloads it starts (MAC-19).
    @ObservationIgnored private var recommendedSetupCancellation: Task<Void, Never>?
    /// The in-process engine a model deletion coordinates with (MAC-20).
    @ObservationIgnored private weak var engine: (any ModelDeletionEngineCoordinating)?
    private var lastFailureMessages: [String: String] = [:]
    /// Maximum number of models downloaded at the same time. Each model runs its own
    /// downloader/URLSession (4 concurrent files), so this bounds the total bandwidth
    /// and parallelism across simultaneous downloads.
    private static let maxConcurrentModelDownloads = 2
    /// Model IDs whose download is actively running (has an in-flight URLSession).
    private var inflightModelDownloads = Set<String>()
    /// Models waiting for a download slot, in launch order.
    private var pendingModelDownloads: [TTSModel] = []

    init(
        fileManager: FileManager = .default,
        modelsDirectory: URL = QwenVoiceApp.modelsDir,
        deviceClass: NativeDeviceMemoryClass = NativeMemoryPolicyResolver.deviceClass()
    ) {
        self.fileManager = fileManager
        self.modelsDirectory = modelsDirectory
        self.deviceClass = deviceClass
        self.prefersLowerMemoryModels = MacModelVariantPreferences.preferSpeedEverywhere()
        self.updateRegistry = Self.makeUpdateRegistry(manifestURL: TTSContract.manifestURL)
        self.currentModelIDs = TTSContract.manifestURL
            .flatMap { try? ContractBackedModelRegistry(manifestURL: $0) }
            .map { Set($0.expandedForPlatform(.macOS, deviceClass: nil, includeBaseAliases: true).models.map(\.id)) }
            ?? []

        for model in TTSModel.all {
            modelInfoByID[model.id] = localModelInfo(for: model)
        }
        // RF-59: recorded before the first frame, so a mode an earlier Vocello installed reads
        // "Update required" from the start (a few small files, never model weights).
        let installed = Set(TTSModel.all.filter { modelInfoByID[$0.id]?.complete == true }.map(\.id))
        updatePlan = Self.reconcileUpdatePlan(
            registry: updateRegistry, in: modelsDirectory, installed: installed, change: .none
        )
        sessionHadModelUpdate = !updatePlan.isEmpty
        sessionUpdateModeCount = updatePlan.modes.count
        for model in TTSModel.all {
            statuses[model.id] = status(for: model, info: info(for: model), failureMessage: nil)
        }
    }

    func refresh() async {
        if let refreshTask {
            refreshRequestedDuringFlight = true
            await refreshTask.value
            return
        }

        let task = Task { @MainActor in
            let interval = AppPerformanceSignposts.begin("Model Status Refresh")
            let wallStart = DispatchTime.now().uptimeNanoseconds
            repeat {
                refreshRequestedDuringFlight = false
                await performRefresh()
            } while refreshRequestedDuringFlight
            AppPerformanceSignposts.end(interval)
            if DebugMode.isEnabled {
                let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - wallStart) / 1_000_000)
                ModelManagerLog.logger.info(
                    "[Performance][ModelManagerViewModel] refresh_wall_ms=\(elapsedMs, privacy: .public)"
                )
            }
        }

        refreshTask = task
        await task.value
        refreshTask = nil
    }

    func info(for model: TTSModel) -> ModelInfo {
        modelInfoByID[model.id] ?? localModelInfo(for: model)
    }

    func isAvailable(_ model: TTSModel) -> Bool {
        if case .downloading = statuses[model.id] {
            return false
        }
        return info(for: model).isAvailable
    }

    func isLikelyInstalled(_ model: TTSModel) -> Bool {
        let snapshot = info(for: model)
        return snapshot.downloaded
    }

    func primaryActionTitle(for model: TTSModel) -> String? {
        guard !isAvailable(model) else { return nil }
        return info(for: model).requiresRepair ? "Repair Model" : "Download Model"
    }

    func isActive(_ model: TTSModel) -> Bool {
        activeVariant(for: model.mode)?.id == model.id
    }

    func variant(for mode: GenerationMode, kind: TTSModelVariantKind) -> TTSModel? {
        variants(for: mode).first { $0.variantKind == kind }
    }

    func hasInstalledVariant(for mode: GenerationMode) -> Bool {
        variants(for: mode).contains(where: isAvailable)
    }

    func generationActiveVariant(for mode: GenerationMode) -> TTSModel? {
        if let active = activeVariant(for: mode), isAvailable(active) {
            return active
        }
        return installedFallbackVariant(for: mode)
    }

    func isGenerationVariantSelectable(for mode: GenerationMode, kind: TTSModelVariantKind) -> Bool {
        guard let model = variant(for: mode, kind: kind) else { return false }
        return isAvailable(model)
    }

    /// Replaces a known explicit choice whose package is no longer installed
    /// with the installed fallback (`MacModelVariantResolution`). Otherwise the
    /// fallback is only returned, not stored, so the default keeps following
    /// the lower-memory preference and the hardware recommendation once
    /// packages are installed.
    @discardableResult
    func reconcileGenerationVariantSelectionIfNeeded(for mode: GenerationMode) -> TTSModel? {
        guard let active = activeVariant(for: mode) else { return nil }
        guard !isAvailable(active) else { return active }
        let modeModels = variants(for: mode)
        let replacementID = variantResolution(for: mode).fallbackReplacingExplicitChoice { variantID in
            modeModels.contains { $0.variantID == variantID && isAvailable($0) }
        }
        if let replacementID, let replacement = modeModels.first(where: { $0.variantID == replacementID }) {
            use(replacement)
            return replacement
        }
        return installedFallbackVariant(for: mode) ?? active
    }

    /// Turning the preference on clears every stored per-mode choice, so each
    /// mode resolves to Speed at that moment; picks made afterwards still win.
    func setPrefersLowerMemoryModels(_ value: Bool) {
        guard value != prefersLowerMemoryModels else { return }
        MacModelVariantPreferences.setPreferSpeedEverywhere(value)
        if value {
            for mode in GenerationMode.allCases {
                MacModelVariantPreferences.clearSelectedVariantID(for: mode)
            }
        }
        prefersLowerMemoryModels = value
        activeVariantRevision += 1
    }

    /// Another Vocello process (the CLI) changed the package preferences: re-read
    /// them, so the active package and its controls follow (RF-28).
    func reloadVariantPreferences() {
        prefersLowerMemoryModels = MacModelVariantPreferences.preferSpeedEverywhere()
        activeVariantRevision += 1
    }

    /// Returns all active variants for a generation mode in picker order.
    func variants(for mode: GenerationMode) -> [TTSModel] {
        TTSModel.all
            .filter { $0.mode == mode }
            .sorted { lhs, rhs in
                variantSortIndex(lhs.variantKind) < variantSortIndex(rhs.variantKind)
            }
    }

    /// Whether `mode` offers a package choice. RF-59 ships one model per mode, so the Speed/Quality
    /// switch and its preference only appear for a contract that offers two.
    func offersVariantChoice(for mode: GenerationMode) -> Bool {
        variants(for: mode).count > 1
    }

    var offersAnyVariantChoice: Bool {
        GenerationMode.allCases.contains(where: offersVariantChoice)
    }

    /// Legacy helper retained for call sites that still need the original
    /// two-package projection. New UI should use `variants(for:)`.
    func pairedVariants(
        for mode: GenerationMode
    ) -> (speed: TTSModel?, quality: TTSModel?) {
        let modelsForMode = TTSModel.all.filter { $0.mode == mode }
        let speed = modelsForMode.first { $0.variantKind == .speed }
        let quality = modelsForMode.first { $0.variantKind == .quality }
        return (speed, quality)
    }

    func activeVariant(for mode: GenerationMode) -> TTSModel? {
        let modeModels = variants(for: mode)
        guard let variantID = variantResolution(for: mode).activeVariantID else {
            return recommendedVariant(for: mode) ?? modeModels.first
        }
        return modeModels.first { $0.variantID == variantID }
    }

    /// The stored explicit per-mode choice, the lower-memory preference and the
    /// hardware recommendation for `mode`, resolved in that order.
    func variantResolution(for mode: GenerationMode) -> MacModelVariantResolution {
        let modeModels = variants(for: mode)
        return MacModelVariantResolution(
            variantIDs: modeModels.compactMap(\.variantID),
            explicitVariantID: explicitVariantID(for: mode),
            prefersLowerMemory: prefersLowerMemoryModels,
            lowerMemoryVariantID: modeModels.first { $0.variantKind == .speed }?.variantID,
            hardwareRecommendedVariantID: recommendedVariant(for: mode)?.variantID
        )
    }

    private func explicitVariantID(for mode: GenerationMode) -> String? {
        // The choice lives in UserDefaults, which Observation cannot see; the
        // revision is its observable proxy, so a view that resolves the active
        // variant (the toolbar's Speed/Quality switch) redraws when a pick
        // changes it, not only on the next unrelated model-status change.
        _ = activeVariantRevision
        return MacModelVariantPreferences.selectedVariantID(for: mode)
    }

    func recommendedVariant(for mode: GenerationMode) -> TTSModel? {
        let modeModels = variants(for: mode)
        for preferredKind in recommendedVariantKinds {
            if let model = modeModels.first(where: { $0.variantKind == preferredKind }) {
                return model
            }
        }
        return modeModels.first { $0.isHardwareRecommended } ?? modeModels.first
    }

    private func installedFallbackVariant(for mode: GenerationMode) -> TTSModel? {
        let modeModels = variants(for: mode)
        let fallbackID = variantResolution(for: mode).installedFallbackVariantID { variantID in
            modeModels.contains { $0.variantID == variantID && isAvailable($0) }
        }
        guard let fallbackID else { return nil }
        return modeModels.first { $0.variantID == fallbackID }
    }

    func isHardwareRecommended(_ model: TTSModel) -> Bool {
        recommendedVariant(for: model.mode)?.id == model.id
    }

    func modelSetupSummary() -> ModelSetupSummary {
        let recommendedModels = GenerationMode.allCases.compactMap(recommendedVariant)
        let readyCount = recommendedModels.filter(isAvailable).count

        return ModelSetupSummary(
            installedRecommendedCount: readyCount,
            totalRecommendedCount: recommendedModels.count
        )
    }

    func recommendedSetupCandidates() -> [TTSModel] {
        GenerationMode.allCases.compactMap { mode in
            guard let recommended = recommendedVariant(for: mode) else { return nil }
            if isAvailable(recommended) {
                return nil
            }
            return recommended
        }
    }

    func packagePresentation(for model: TTSModel) -> ModelPackagePresentation {
        let status = statuses[model.id] ?? .checking

        switch status {
        case .checking:
            return ModelPackagePresentation(
                kind: .checking,
                label: MacInterfaceText.modelsChecking,
                detail: MacInterfaceText.modelsCheckingDetail
            )
        case .notDownloaded(let message):
            return ModelPackagePresentation(
                kind: .notInstalled,
                label: MacInterfaceText.modelsNotInstalled,
                detail: message
            )
        case .downloading(let progress):
            return ModelPackagePresentation(
                kind: .downloading,
                label: progress.phase.displayLabel,
                detail: downloadDetail(for: progress)
            )
        case .repairAvailable(_, let missingRequiredPaths, let message):
            return ModelPackagePresentation(
                kind: .needsRepair,
                label: MacInterfaceText.modelsNeedsRepair,
                detail: message ?? repairDetail(missingRequiredPaths: missingRequiredPaths)
            )
        case .updateAvailable(_, _, let message):
            return ModelPackagePresentation(
                kind: .updateAvailable,
                label: MacInterfaceText.modelsUpdateAvailable,
                detail: message ?? MacInterfaceText.modelsUpdateAvailableDetail
            )
        case .updateRequired(let message):
            return ModelPackagePresentation(
                kind: .updateRequired,
                label: MacInterfaceText.modelsUpdateRequired,
                detail: message ?? MacInterfaceText.modelsUpdateRequiredDetail(MacInterfaceText.modeName(model.mode))
            )
        case .downloaded:
            return ModelPackagePresentation(
                kind: .ready,
                label: MacInterfaceText.statusReady,
                detail: nil
            )
        }
    }

    func activeVariantLabel(for model: TTSModel) -> String {
        // RF-59: a mode with one model has no tier to name ("Custom Voice Model", never
        // "Custom Voice Speed (1.7B 4-bit)").
        guard offersVariantChoice(for: model.mode) else { return MacInterfaceText.workflowModel }
        let kind = model.variantKind?.displayName ?? MacInterfaceText.modeName(model.mode)
        let bits = model.variantKind?.bitDepthLabel
        guard let bits, !bits.isEmpty else { return kind }
        return "\(kind) (\(bits))"
    }

    func generationVariantDisplayName(for model: TTSModel) -> String {
        "\(MacInterfaceText.modeName(model.mode)) \(activeVariantLabel(for: model))"
    }

    func generationVariantStatusLabel(for model: TTSModel) -> String {
        let presentation = packagePresentation(for: model)
        switch presentation.kind {
        case .checking:
            return MacInterfaceText.modelsChecking
        case .ready:
            return MacInterfaceText.statusReady
        case .notInstalled:
            return MacInterfaceText.download
        case .needsRepair:
            return MacInterfaceText.modelsRepair
        case .updateAvailable, .updateRequired:
            return MacInterfaceText.modelsUpdate
        case .downloading:
            return presentation.label
        }
    }

    func modePurpose(for mode: GenerationMode) -> String {
        switch mode {
        case .custom:
            return MacInterfaceText.modelsPurposeCustom
        case .design:
            return MacInterfaceText.modelsPurposeDesign
        case .clone:
            return MacInterfaceText.modelsPurposeClone
        }
    }

    /// `true` when running this variant on the current Mac is
    /// likely to overrun memory and either fail or thrash badly.
    /// Today the risky combination is the Quality (8-bit)
    /// variant on `.floor8GBMac`. The cached `deviceClass` is
    /// computed once at init from `ProcessInfo.physicalMemory`,
    /// so this lookup stays cheap. If we add a
    /// `recommendedMemoryGB` field to the manifest later, this
    /// is the single seam to extend.
    func isHardwareRisky(_ model: TTSModel) -> Bool {
        guard deviceClass == .floor8GBMac else { return false }
        return model.variantKind == .quality
    }

    private var recommendedVariantKinds: [TTSModelVariantKind] {
        switch deviceClass {
        case .floor8GBMac, .iPhonePro:
            return [.speed, .quality]
        case .mid16GBMac, .highMemoryMac:
            return [.quality, .speed]
        }
    }

    private func variantSortIndex(_ kind: TTSModelVariantKind?) -> Int {
        guard let kind,
              let index = TTSModelVariantKind.allCases.firstIndex(of: kind) else {
            return Int.max
        }
        return index
    }

    /// Localized "1.6 GB" / "3.2 GB" string for model download
    /// controls.
    /// size column. Source of truth depends on install state:
    ///   * `.downloaded` / `.repairAvailable` use the resolved
    ///     `info.sizeBytes` (real on-disk size).
    ///   * `.notDownloaded` falls back to
    ///     `model.estimatedDownloadBytes` from the manifest.
    ///   * `.downloading` is handled by the row's progress
    ///     subview, not this column; returns `nil`.
    ///   * `.checking` returns `nil` (we don't yet know).
    /// Returns `nil` when no source has a value, so the UI can
    /// elide the column instead of rendering an em-dash.
    func sizeText(for model: TTSModel) -> String? {
        switch statuses[model.id] {
        case .downloaded(let sizeBytes),
             .repairAvailable(let sizeBytes, _, _),
             .updateAvailable(let sizeBytes, _, _):
            guard sizeBytes > 0 else { return nil }
            return Self.formattedFileSize(Int64(sizeBytes))
        case .notDownloaded, .updateRequired:
            guard let estimated = model.estimatedDownloadBytes, estimated > 0 else {
                return nil
            }
            return Self.formattedFileSize(estimated)
        case .downloading, .checking, .none:
            return nil
        }
    }

    func setUpRecommendedModels() {
        runSetup(candidates: recommendedSetupCandidates(), kind: .install)
    }

    /// Downloads `candidates` through the bounded queue and reports their aggregate progress in the
    /// Settings summary (a recommended setup, or the RF-59 model update).
    private func runSetup(candidates: [TTSModel], kind: SetupKind) {
        guard recommendedSetupTask == nil else { return }
        guard !candidates.isEmpty else { return }

        recommendedSetupProgress = RecommendedSetupProgress(
            kind: kind,
            completedCount: 0,
            totalCount: candidates.count,
            currentModelID: candidates.first?.id
        )

        let setupID = UUID()
        recommendedSetupID = setupID
        let pendingCancellation = recommendedSetupCancellation
        recommendedSetupTask = Task { @MainActor [weak self] in
            // MAC-19: a setup cancelled a moment ago is still cancelling its
            // downloads; starting before it finishes would have them cancelled.
            await pendingCancellation?.value
            guard let self, !Task.isCancelled else { return }

            // Launch every candidate up front; `startPendingDownloads` caps how many
            // run concurrently. `download(_:)` returns immediately, so this no longer
            // serializes models one at a time.
            for model in candidates {
                guard !Task.isCancelled else { break }
                if !isAvailable(model) {
                    await download(model)
                }
            }

            // Observe completions until every candidate is installed or no longer
            // downloading (installed, failed, or cancelled).
            while !Task.isCancelled {
                let completedCount = candidates.filter { isAvailable($0) }.count
                let activeCount = candidates.filter {
                    !isAvailable($0) && isDownloadActive($0.id)
                }.count
                recommendedSetupProgress = RecommendedSetupProgress(
                    kind: kind,
                    completedCount: completedCount,
                    totalCount: candidates.count,
                    currentModelID: candidates.first { !isAvailable($0) }?.id
                )
                if completedCount >= candidates.count || activeCount == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(400))
            }

            // A cancelled setup's loop also ends here; only the current
            // setup clears the shared state.
            guard recommendedSetupID == setupID else { return }
            recommendedSetupTask = nil
            recommendedSetupProgress = nil
            recommendedSetupID = nil
        }
    }

    func cancelRecommendedSetup() {
        recommendedSetupTask?.cancel()
        // Several candidates can be in flight at once; cancel (discard) them all.
        // The next setup waits for this before it starts any download (MAC-19).
        let candidates = recommendedSetupCandidates()
        let previousCancellation = recommendedSetupCancellation
        recommendedSetupCancellation = Task { [weak self] in
            await previousCancellation?.value
            for model in candidates {
                await self?.cancelDownload(model)
            }
        }
        recommendedSetupTask = nil
        recommendedSetupProgress = nil
        recommendedSetupID = nil
    }

    // MARK: - Model update (RF-59)

    /// What the model update banner shows: nothing, a running update, an update that has not started
    /// or was stopped, or the note once every mode is updated.
    typealias ModelUpdateBanner = ModelUpdateBannerState

    /// What Studio's install button shows for a mode whose model needs its update.
    enum StudioModelUpdate: Equatable {
        case required
        case updating(fraction: Double?)
    }

    /// `QWENVOICE_MODEL_UPDATE_AUTOSTART=off` (registered, internal diagnostics only) keeps the
    /// update from starting on its own, so a UI test can see the states before any download.
    private static let automaticModelUpdateDisabled: Bool = {
        RuntimeDebugGate.value(for: "QWENVOICE_MODEL_UPDATE_AUTOSTART")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "off"
    }()

    /// The models the update still has to install, one per mode in the plan.
    private var modelUpdateCandidates: [TTSModel] {
        updatePlan.modes.compactMap(recommendedVariant(for:)).filter { !isAvailable($0) }
    }

    /// Some mode's model from an earlier Vocello still needs its update.
    var hasPendingModelUpdate: Bool {
        !modelUpdateCandidates.isEmpty
    }

    func needsModelUpdate(_ model: TTSModel) -> Bool {
        updatePlan.needsUpdate(model.mode) && !isAvailable(model)
    }

    /// Starts the update on its own after launch (`MacModelUpdateAutoStart`): for the modes the user
    /// has not stopped and whose last attempt did not fail, on an unmetered network
    /// (`NetworkPathCost`), with room for the downloads that run at once. Short of room while the
    /// earlier models hold some, the banner offers to remove them first; otherwise it offers the update.
    func startModelUpdateIfNeeded() async {
        guard !Self.automaticModelUpdateDisabled, recommendedSetupTask == nil else { return }
        let models = modelUpdateCandidates
        guard !models.isEmpty, let facts = await modelUpdateDiskFacts() else { return }
        let network = await NetworkPathCost.current()
        switch modelUpdateDecision(for: models, facts: facts, userInitiated: false,
                                   networkAllowsAutomaticDownloads: network.allowsAutomaticDownloads) {
        case .none:
            return
        case .needsRoom:
            modelUpdateNeedsRoom = true
        case .start(let modelIDs):
            runSetup(candidates: models.filter { modelIDs.contains($0.id) }, kind: .update)
        }
    }

    /// The banner's and Settings' Update: resumes every stopped or failed mode and updates them all,
    /// unless the disk lacks the room while earlier models hold some (or a download already failed
    /// for want of space): then the banner offers to remove them first.
    func startModelUpdate() async {
        guard !modelUpdateMakingRoom else { return }
        let models = modelUpdateCandidates
        if !models.isEmpty, let facts = await modelUpdateDiskFacts(),
           case .needsRoom = modelUpdateDecision(for: models, facts: facts, userInitiated: true,
                                                 networkAllowsAutomaticDownloads: true) {
            modelUpdateNeedsRoom = true
            return
        }
        await beginModelUpdate()
    }

    private func beginModelUpdate() async {
        if updatePlan.modes.contains(where: { updatePlan.changeBeforeUpdating($0) != nil }) {
            await changeUpdatePlan(.resumeAll)
        }
        modelUpdateNeedsRoom = false
        modelUpdateRoomNotMade = false
        let candidates = modelUpdateCandidates.filter { !isDownloadActive($0.id) }
        guard recommendedSetupTask == nil else {
            // Another setup runs: queue the update's downloads beside it.
            for model in candidates { await download(model) }
            return
        }
        runSetup(candidates: candidates, kind: .update)
    }

    /// The banner's offer on a disk too full for the update: removes the earlier models first (their
    /// shared blobs pinned, so the new models still reuse them), then updates. While it runs no
    /// refresh drops those pins, and a second click does nothing.
    func makeRoomAndStartModelUpdate() async {
        guard !modelUpdateMakingRoom, let registry = updateRegistry else { return }
        // RF-69: never remove retired model folders while another Vocello engine
        // host (such as the CLI) holds a lease and may still have them loaded.
        guard !MacEngineHostCoordinator.shared.refusesModelDeletion else {
            modelUpdateRoomNotMade = true
            return
        }
        modelUpdateMakingRoom = true
        modelUpdateRoomNotMade = false
        defer { modelUpdateMakingRoom = false }
        let modelsDirectory = modelsDirectory
        let ownLease = MacEngineHostCoordinator.shared.ownLease
        let installed = Set(TTSModel.all.filter { info(for: $0).complete }.map(\.id))
        let result = await Task.detached(priority: .userInitiated) { @concurrent in
            guard EngineHostLease.liveHosts(excluding: ownLease).isEmpty else {
                return RetiredModelReclamation.nothing
            }
            return registry.removeRetiredFoldersBeforeUpdate(in: modelsDirectory) { installed.contains($0.id) }
        }.value
        modelUpdateFreedBytes += result.freedBytes
        for (folder, reason) in result.failed.sorted(by: { $0.key < $1.key }) {
            ModelManagerLog.logger.error(
                "[ModelManagerViewModel] earlier model folder \(folder, privacy: .public) kept: \(reason, privacy: .private)"
            )
        }
        // Nothing went (the plan could not be recorded, or no folder could be deleted): the disk is
        // still short, so the offer stays, and the banner says the removal did not happen.
        guard MacModelUpdateAutoStart.afterMakingRoom(result) == .startUpdate else {
            modelUpdateRoomNotMade = true
            return
        }
        await beginModelUpdate()
    }

    /// Disk facts the update decision reads, gathered off the main actor.
    private struct ModelUpdateDiskFacts: Sendable {
        let availableBytes: Int64?
        let holdsEarlierModels: Bool
        let reusableSharedBytesByModelID: [String: Int64]
    }

    private func modelUpdateDiskFacts() async -> ModelUpdateDiskFacts? {
        guard let registry = updateRegistry else { return nil }
        let modelsDirectory = modelsDirectory
        let catalog = Self.productionCatalog
        return await Task.detached(priority: .utility) { @concurrent () async -> ModelUpdateDiskFacts in
            let reusableSharedBytes = catalog?.reusableSharedComponentBytesByModelID(
                for: registry.models,
                platform: .macOS,
                modelsRoot: modelsDirectory
            ) ?? [:]
            return ModelUpdateDiskFacts(
                availableBytes: ModelDeliverySpace.availableBytes(at: modelsDirectory),
                holdsEarlierModels: !RetiredModelReclamation.presentFolders(of: registry.models, in: modelsDirectory).isEmpty,
                reusableSharedBytesByModelID: reusableSharedBytes
            )
        }.value
    }

    private func modelUpdateDecision(
        for models: [TTSModel], facts: ModelUpdateDiskFacts, userInitiated: Bool, networkAllowsAutomaticDownloads: Bool
    ) -> MacModelUpdateAutoStart.Decision {
        MacModelUpdateAutoStart.decide(
            candidates: models.map { model in
                let reusable = max(Int64(0), facts.reusableSharedBytesByModelID[model.id] ?? 0)
                let effectiveBytes = max(Int64(0), (model.estimatedDownloadBytes ?? 0) - reusable)
                return MacModelUpdateAutoStart.Candidate(
                    modelID: model.id, estimatedBytes: effectiveBytes,
                    paused: updatePlan.isPaused(model.mode), active: isDownloadActive(model.id),
                    failure: updatePlan.failure(model.mode)
                )
            },
            userInitiated: userInitiated,
            networkAllowsAutomaticDownloads: networkAllowsAutomaticDownloads,
            availableBytes: facts.availableBytes,
            holdsEarlierModels: facts.holdsEarlierModels,
            concurrentDownloads: Self.maxConcurrentModelDownloads
        )
    }

    /// Nothing while every remaining mode was stopped by the user: the rows and Studio still offer
    /// the update, but the banner no longer asks.
    var modelUpdateBanner: ModelUpdateBanner? {
        ModelUpdateBannerState.derive(
            remaining: modelUpdateCandidates.map { model in
                var fraction: Double?
                if case .downloading(let progress) = statuses[model.id] {
                    fraction = progress.transferAccounting?.fraction
                }
                return ModelUpdateBannerState.Remaining(
                    paused: updatePlan.isPaused(model.mode), active: isDownloadActive(model.id), fraction: fraction
                )
            },
            sessionModeCount: sessionUpdateModeCount,
            completionFreedBytes: modelUpdateCompletion,
            needsRoom: modelUpdateNeedsRoom
        )
    }

    func studioModelUpdate(for mode: GenerationMode) -> StudioModelUpdate? {
        guard let model = recommendedVariant(for: mode), needsModelUpdate(model) else { return nil }
        guard case .downloading(let progress) = statuses[model.id] else { return .required }
        guard let accounting = progress.transferAccounting else { return .updating(fraction: nil) }
        return .updating(fraction: min(1, accounting.fraction))
    }

    /// Studio's readiness title and detail while the mode has no usable model.
    func missingModelReadiness(for mode: GenerationMode, displayName: String) -> (title: String, detail: String) {
        switch studioModelUpdate(for: mode) {
        case .updating:
            return (MacInterfaceText.readinessUpdatingModel, MacInterfaceText.readinessUpdatingModelDetail)
        case .required:
            return (MacInterfaceText.readinessUpdateModel,
                    MacInterfaceText.modelsUpdateRequiredDetail(MacInterfaceText.modeName(mode)))
        case nil:
            return (MacInterfaceText.readinessInstallActiveModel,
                    MacInterfaceText.readinessInstallActiveModelDetail(displayName))
        }
    }

    func dismissModelUpdateCompletion() {
        modelUpdateCompletion = nil
    }

    /// The banner's Not Now: stops every remaining mode, as Cancel would; the rows and Studio still
    /// offer the update.
    func postponeModelUpdate() async {
        for mode in updatePlan.modes where !updatePlan.isPaused(mode) {
            await changeUpdatePlan(.pause(mode))
        }
        // After the pauses: the banner goes at once instead of offering the update meanwhile.
        modelUpdateNeedsRoom = false
        modelUpdateRoomNotMade = false
    }

    private func changeUpdatePlan(_ change: ModelUpdateLedger.Change) async {
        let registry = updateRegistry
        let modelsDirectory = modelsDirectory
        let installed = Set(TTSModel.all.filter { info(for: $0).complete }.map(\.id))
        updatePlan = await Task.detached(priority: .userInitiated) { @concurrent in
            Self.reconcileUpdatePlan(registry: registry, in: modelsDirectory, installed: installed, change: change)
        }.value
        // A download in flight owns its row; every other row follows the new plan.
        for model in TTSModel.all where !isDownloadActive(model.id) {
            statuses[model.id] = status(for: model, info: info(for: model), failureMessage: lastFailureMessages[model.id])
        }
    }

    private func noteModelUpdateCompletionIfDone() {
        guard sessionHadModelUpdate, updatePlan.isEmpty, !modelUpdateCompletionShown else { return }
        modelUpdateCompletionShown = true
        modelUpdateCompletion = modelUpdateFreedBytes
    }

    private func downloadDetail(for progress: DownloadProgress) -> String? {
        if progress.isStalled {
            return MacInterfaceText.modelsStalled
        }
        var details: [String] = []
        if let accounting = progress.transferAccounting {
            let downloaded = Self.formattedFileSize(accounting.completedBytes)
            let total = Self.formattedFileSize(accounting.totalBytes)
            details.append(MacInterfaceText.modelsBytesProgress(downloaded, total))
            if accounting.reusedBytes > 0 {
                details.append(
                    MacInterfaceText.presentation.downloadReusedShared(Self.formattedFileSize(accounting.reusedBytes))
                )
            }
        } else if let totalFiles = progress.totalFiles, totalFiles > 0 {
            details.append(MacInterfaceText.modelsFilesProgress(String(progress.completedFiles), String(totalFiles)))
        }
        if let bytesPerSecond = progress.bytesPerSecond, bytesPerSecond > 0,
           progress.phase == .downloading {
            details.append(MacInterfaceText.modelsTransferRate(Self.formattedFileSize(bytesPerSecond)))
        }
        if let eta = progress.estimatedSecondsRemaining, eta.isFinite,
           progress.phase == .downloading {
            details.append(MacInterfaceText.modelsEtaSeconds(String(max(1, Int(eta.rounded())))))
        }
        if progress.phase == .retrying, progress.retryCount > 0 {
            if let reason = progress.retryReason.flatMap(MacInterfaceText.presentation.downloadRetryReasonDetail) {
                details.append(
                    MacInterfaceText.presentation.downloadRetryReason(progress.retryCount, reason: reason)
                )
            } else {
                details.append(MacInterfaceText.modelsRetryReuse(String(progress.retryCount)))
            }
        }
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    private func repairDetail(missingRequiredPaths: [String]) -> String {
        if missingRequiredPaths.isEmpty {
            return MacInterfaceText.modelsFolderIncomplete
        }
        if missingRequiredPaths.count == 1 {
            return MacInterfaceText.modelsOneFileMissing
        }
        return MacInterfaceText.modelsFilesMissing(String(missingRequiredPaths.count))
    }

    /// Sizes follow the interface language, not the process locale (PA-20).
    private nonisolated static func formattedFileSize(_ bytes: Int64) -> String {
        MacInterfaceLanguage.current.fileSize(bytes, allowedUnits: [.gb, .mb])
    }

    func use(_ model: TTSModel) {
        guard let variantID = model.variantID else { return }
        MacModelVariantPreferences.setSelectedVariantID(variantID, for: model.mode)
        activeVariantRevision += 1
    }

    func recoveryDetail(for model: TTSModel) -> String {
        let snapshot = info(for: model)
        let displayName = generationVariantDisplayName(for: model)
        if snapshot.requiresRepair {
            if !snapshot.missingRequiredPaths.isEmpty {
                return MacInterfaceText.modelsRepairToFinish(displayName)
            }
            return MacInterfaceText.modelsRepairToKeepUsing(displayName, MacInterfaceText.modeName(model.mode))
        }
        if updatePlan.needsUpdate(model.mode) {
            return MacInterfaceText.modelsUpdateRequiredDetail(MacInterfaceText.modeName(model.mode))
        }
        return MacInterfaceText.modelsInstallToEnable(displayName, MacInterfaceText.modeName(model.mode))
    }

    /// Request a model download. Returns immediately; the download runs on the bounded
    /// queue so multiple models download concurrently (up to
    /// `maxConcurrentModelDownloads`). A model already queued or downloading is a no-op.
    func download(_ model: TTSModel) async {
        let modelID = model.id
        guard !isDownloadActive(modelID) else { return }
        if let change = updatePlan.changeBeforeUpdating(model.mode) {
            await changeUpdatePlan(change)
            // A second click, or a setup, may have queued it while the ledger was written.
            guard !isDownloadActive(modelID) else { return }
        }

        lastFailureMessages.removeValue(forKey: modelID)
        statuses[modelID] = .downloading(progress: .initial)
        pendingModelDownloads.append(model)
        startPendingDownloads()
    }

    /// `true` when `modelID` is queued or actively downloading.
    private func isDownloadActive(_ modelID: String) -> Bool {
        inflightModelDownloads.contains(modelID)
            || pendingModelDownloads.contains { $0.id == modelID }
    }

    /// Launch queued downloads until the concurrency cap is reached.
    private func startPendingDownloads() {
        while inflightModelDownloads.count < Self.maxConcurrentModelDownloads,
              let next = pendingModelDownloads.first {
            pendingModelDownloads.removeFirst()
            beginModelDownload(next)
        }
    }

    /// Start one model's download after it has claimed a concurrency slot.
    private func beginModelDownload(_ model: TTSModel) {
        let modelID = model.id
        let downloadPlan: (
            catalog: ProductionModelCatalog,
            artifact: ProductionModelCatalog.Artifact
        )
        do {
            downloadPlan = try TTSContract.productionDownloadPlan(for: model)
        } catch {
            let failure = ModelUpdateFailure.classify(error)
            let message = MacInterfaceText.modelDeliveryErrorMessage(error, failureClass: failure)
            lastFailureMessages[modelID] = message
            // No download ran, so no completion records it: recorded here.
            Task { await recordUpdateFailure(of: model, failure) }
            // Reuse the last full snapshot: a fresh main-actor snapshot is size-only
            // and would hide a digest failure the background pass already found.
            statuses[modelID] = status(
                for: model,
                info: modelInfoByID[modelID] ?? localModelInfo(for: model),
                failureMessage: message
            )
            startPendingDownloads()
            return
        }
        let epoch = beginEpoch(for: modelID)
        inflightModelDownloads.insert(modelID)

        let targetDir = model.installDirectory(in: modelsDirectory)
        let modelsDirectory = self.modelsDirectory

        // A replacement must not register tasks until the previous downloader's cancellation
        // callbacks have finished. Preserve staging for retry, but serialize session ownership.
        let staleDownloader = downloaders.removeValue(forKey: modelID)
        let staleTask = downloadTasks.removeValue(forKey: modelID)
        staleTask?.cancel()

        try? fileManager.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        let diagnostics = ModelDownloadDiagnosticsStore(
            directory: modelsDirectory
                .deletingLastPathComponent()
                .appendingPathComponent("diagnostics/model-downloads", isDirectory: true)
        )
        let downloader = HuggingFaceDownloader(
            progressHandler: { [weak self] progress in
                diagnostics.record(progress: progress)
                Task { @MainActor [weak self] in
                    self?.publishDownloadProgressIfCurrent(
                        epoch: epoch,
                        modelID: modelID,
                        progress: progress
                    )
                }
            },
            transferMetricsHandler: { diagnostics.record(metrics: $0) },
            rangeRetryHandler: { diagnostics.record(rangeRetry: $0) },
            artifactURLPolicy: downloadPlan.catalog.downloadURLPolicy
        )
        downloaders[modelID] = downloader

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if let staleDownloader {
                await staleDownloader.cancel()
                await staleTask?.value
            }
            guard self.isCurrentEpoch(epoch, for: modelID) else { return }
            let targetExistsBeforePlan = self.fileManager.fileExists(atPath: targetDir.path)
            if targetExistsBeforePlan {
                if self.isDeletionBlockedByAnotherEngineHost {
                    self.lastFailureMessages[modelID] = MacInterfaceText.modelsUpdateBlockedEngineHost
                    self.pendingUpdateFailures[modelID] = .other
                    await self.handleMutationCompletion(for: modelID)
                    return
                }
                if ModelDeletionSequence.gate(for: modelID, engine: self.engine) == .busy {
                    self.lastFailureMessages[modelID] = MacInterfaceText.modelsUpdateBlockedBusy
                    self.pendingUpdateFailures[modelID] = .other
                    await self.handleMutationCompletion(for: modelID)
                    return
                }
            }
            let delivery: ProductionModelCatalog.ArtifactDeliveryPlan
            do {
                let catalog = downloadPlan.catalog
                let artifact = downloadPlan.artifact
                delivery = try await Task.detached(priority: .utility) { @concurrent in
                    let plan = try catalog.deliveryPlan(for: artifact, modelsRoot: modelsDirectory)
                    // RF-69: preflight free space for single-row downloads using the
                    // same `ModelDeliverySpace.minimumFreeBytes(forFetching:)` rule
                    // as bulk updates so low-space downloads fail fast before transfer.
                    let bytesToFetch = plan.filesToDownload.reduce(Int64(0)) { $0 + $1.size }
                    try ModelDownloadSpacePreflight.ensureSufficientFreeSpace(
                        bytesToFetch: bytesToFetch,
                        at: modelsDirectory
                    )
                    return plan
                }.value
            } catch {
                guard self.isCurrentEpoch(epoch, for: modelID) else { return }
                let failure = ModelUpdateFailure.classify(error)
                self.lastFailureMessages[modelID] = MacInterfaceText.modelDeliveryErrorMessage(
                    error,
                    failureClass: failure
                )
                self.pendingUpdateFailures[modelID] = failure
                await self.handleMutationCompletion(for: modelID)
                return
            }
            guard self.isCurrentEpoch(epoch, for: modelID) else { return }
            let overwriteOutcome = await ModelDeletionSequence.prepareForOverwrite(
                modelID: modelID,
                targetExists: self.fileManager.fileExists(atPath: targetDir.path),
                engine: self.engine,
                externalHostBusy: { self.isDeletionBlockedByAnotherEngineHost },
                unloadFailed: { error in
                    if DebugMode.isEnabled {
                        let summary = DiagnosticPrivacy.summary(of: error).description
                        ModelManagerLog.logger.error(
                            "[ModelManagerViewModel] unload before repair/update failed: \(summary, privacy: .public)"
                        )
                    }
                }
            )
            guard self.isCurrentEpoch(epoch, for: modelID) else { return }
            switch overwriteOutcome {
            case .proceed:
                break
            case .cancelled:
                await self.handleMutationCompletion(for: modelID)
                return
            case .blockedByExternalHost:
                self.lastFailureMessages[modelID] = MacInterfaceText.modelsUpdateBlockedEngineHost
                self.pendingUpdateFailures[modelID] = .other
                await self.handleMutationCompletion(for: modelID)
                return
            case .blockedByActiveGeneration:
                self.lastFailureMessages[modelID] = MacInterfaceText.modelsUpdateBlockedBusy
                self.pendingUpdateFailures[modelID] = .other
                await self.handleMutationCompletion(for: modelID)
                return
            case .failedEngineRelease:
                self.lastFailureMessages[modelID] = MacInterfaceText.modelsUpdateBlockedUnloadFailed
                self.pendingUpdateFailures[modelID] = .other
                await self.handleMutationCompletion(for: modelID)
                return
            }
            await self.runModelDownload(
                model: model,
                epoch: epoch,
                downloader: downloader,
                targetDir: targetDir,
                diagnostics: diagnostics,
                artifact: downloadPlan.artifact,
                delivery: delivery
            )
        }
        downloadTasks[modelID] = task
    }

    private struct OverwriteBlockedError: Error {
        let outcome: ModelDeletionSequence.OverwriteOutcome
    }

    private func prepareForPreInstallOverwrite(
        modelID: String,
        epoch: Int,
        targetDir: URL
    ) async -> ModelDeletionSequence.OverwriteOutcome {
        guard isCurrentEpoch(epoch, for: modelID) else {
            return .cancelled
        }
        return await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: fileManager.fileExists(atPath: targetDir.path),
            engine: engine,
            externalHostBusy: { self.isDeletionBlockedByAnotherEngineHost },
            unloadFailed: { error in
                if DebugMode.isEnabled {
                    let summary = DiagnosticPrivacy.summary(of: error).description
                    ModelManagerLog.logger.error(
                        "[ModelManagerViewModel] pre-install unload failed: \(summary, privacy: .public)"
                    )
                }
            }
        )
    }

    /// Runs one model's repo download to completion and reconciles status. The
    /// concurrency slot is released in `handleMutationCompletion` when this returns.
    private func runModelDownload(
        model: TTSModel,
        epoch: Int,
        downloader: HuggingFaceDownloader,
        targetDir: URL,
        diagnostics: ModelDownloadDiagnosticsStore,
        artifact: ProductionModelCatalog.Artifact,
        delivery: ProductionModelCatalog.ArtifactDeliveryPlan
    ) async {
        do {
            let modelID = model.id
            let transferAccounting = try await downloader.downloadFiles(
                delivery.filesToDownload,
                repo: artifact.repo,
                revision: artifact.revision,
                to: targetDir,
                requestIdentity: ModelDownloadRequestIdentity(
                    logicalRequestID: UUID().uuidString,
                    modelID: modelID,
                    artifactVersion: artifact.artifactVersion
                ),
                installedFiles: delivery.installedFiles,
                sharedComponentPlan: delivery.sharedComponentPlan,
                beforeInstall: { [weak self] in
                    guard let self else { throw CancellationError() }
                    let gateOutcome = await self.prepareForPreInstallOverwrite(
                        modelID: modelID,
                        epoch: epoch,
                        targetDir: targetDir
                    )
                    switch gateOutcome {
                    case .proceed:
                        return
                    case .cancelled:
                        throw CancellationError()
                    case .blockedByExternalHost, .blockedByActiveGeneration, .failedEngineRelease:
                        throw OverwriteBlockedError(outcome: gateOutcome)
                    }
                }
            )
            guard isCurrentEpoch(epoch, for: model.id) else { return }
            let postDownloadSnapshot = localModelInfo(for: model)
            if !postDownloadSnapshot.complete {
                lastFailureMessages[model.id] = MacInterfaceText.modelsDownloadIncomplete
                pendingUpdateFailures[model.id] = .verification
            } else {
                lastFailureMessages.removeValue(forKey: model.id)
                persistInstallMetadata(for: model, snapshot: postDownloadSnapshot)
                diagnostics.recordSuccess(
                    expectedBytes: model.estimatedDownloadBytes ?? Int64(postDownloadSnapshot.sizeBytes),
                    reusedBytes: transferAccounting.reusedVerifiedBytes
                )
            }
        } catch is CancellationError {
            guard isCurrentEpoch(epoch, for: model.id) else { return }
        } catch let blocked as OverwriteBlockedError {
            guard isCurrentEpoch(epoch, for: model.id) else { return }
            switch blocked.outcome {
            case .blockedByExternalHost:
                lastFailureMessages[model.id] = MacInterfaceText.modelsUpdateBlockedEngineHost
            case .blockedByActiveGeneration:
                lastFailureMessages[model.id] = MacInterfaceText.modelsUpdateBlockedBusy
            case .failedEngineRelease:
                lastFailureMessages[model.id] = MacInterfaceText.modelsUpdateBlockedUnloadFailed
            case .proceed, .cancelled:
                break
            }
            pendingUpdateFailures[model.id] = .other
        } catch let dlError as HuggingFaceDownloader.DownloadError {
            guard isCurrentEpoch(epoch, for: model.id) else { return }
            switch dlError {
            case .cancelled:
                lastFailureMessages.removeValue(forKey: model.id)
            default:
                diagnostics.recordFailure(classification: "download", error: dlError)
                let failure = ModelUpdateFailure.classify(dlError)
                lastFailureMessages[model.id] = MacInterfaceText.modelDeliveryErrorMessage(
                    dlError,
                    failureClass: failure
                )
                pendingUpdateFailures[model.id] = failure
            }
        } catch {
            guard isCurrentEpoch(epoch, for: model.id) else { return }
            diagnostics.recordFailure(classification: "download", error: error)
            let failure = ModelUpdateFailure.classify(error)
            lastFailureMessages[model.id] = MacInterfaceText.modelDeliveryErrorMessage(
                error,
                failureClass: failure
            )
            pendingUpdateFailures[model.id] = failure
        }
        await handleMutationCompletion(for: model.id)
    }

    /// Stop the in-flight download for `modelID` and clear its tracking, without changing
    /// the model's status. Shared by cancel + delete. Awaits the downloader's cancellation
    /// and the run itself, so the old run has released its staging lock and stopped writing
    /// before callers delete staging or start the next download (CORE-13).
    private func stopAndClear(for modelID: String) async {
        _ = beginEpoch(for: modelID)
        pendingModelDownloads.removeAll { $0.id == modelID }
        let downloader = downloaders.removeValue(forKey: modelID)
        let task = downloadTasks.removeValue(forKey: modelID)
        task?.cancel()
        inflightModelDownloads.remove(modelID)
        lastProgressPublishTimes.removeValue(forKey: modelID)
        if let downloader {
            await downloader.cancel()
        }
        await task?.value
    }

    /// Cancel an in-flight download and discard its staged partial so the next download
    /// starts fresh from zero (a true cancel — no paused state, no silent resume).
    func cancelDownload(_ model: TTSModel) async {
        // RF-59: a stopped update stays stopped across launches until the user updates again.
        if updatePlan.needsUpdate(model.mode) {
            await changeUpdatePlan(.pause(model.mode))
        }
        await stopAndClear(for: model.id)
        HuggingFaceDownloader.discardStaging(forTargetDirectory: model.installDirectory(in: modelsDirectory))
        await handleMutationCompletion(for: model.id)
    }

    /// Connects the in-process engine, so deleting a model neither pulls files
    /// from under a running generation nor leaves the weights loaded (MAC-20).
    func attachEngine(_ engine: any ModelDeletionEngineCoordinating) {
        self.engine = engine
    }

    typealias DeletionOutcome = ModelDeletionSequence.Outcome

    /// RF-61: another Vocello engine host (the `vocello` command line, or
    /// another copy of the app) holds a lease. A lease names no model, so that
    /// host may have any of them loaded, and `delete` keeps the files while
    /// this is true. The screen reads it first, to say why.
    var isDeletionBlockedByAnotherEngineHost: Bool {
        MacEngineHostCoordinator.shared.refusesModelDeletion
    }

    /// MAC-20 / RF-69: never removes files the engine or another engine host is
    /// using. A take, a line batch or long-form project between two takes, a
    /// load, warm or prime, or another host's lease blocks the deletion before
    /// downloads stop, after downloads stop, and right before removing files;
    /// unless another model is loaded the engine is unloaded first, and a
    /// refused unload keeps the files (`ModelDeletionSequence`).
    @discardableResult
    func delete(_ model: TTSModel) async -> DeletionOutcome {
        let modelDir = model.installDirectory(in: modelsDirectory)
        var stoppedDownloads = false
        var removalError: (any Error)?
        let outcome = await ModelDeletionSequence.run(
            modelID: model.id,
            engine: engine,
            externalHostBusy: { isDeletionBlockedByAnotherEngineHost },
            stopDownloads: {
                await stopAndClear(for: model.id)
                stoppedDownloads = true
                return true
            },
            removeFiles: {
                // Staging first: its reuse pins would otherwise keep the blobs
                // the delete releases. The downloader is already stopped, and a
                // blocked deletion never gets here, so it keeps a partial
                // download.
                HuggingFaceDownloader.discardStaging(forTargetDirectory: modelDir)
                do {
                    try SharedModelComponentStore(modelsRoot: modelsDirectory).deleteModel(
                        modelFolder: modelDir.lastPathComponent,
                        reclamation: .background
                    )
                    return true
                } catch {
                    removalError = error
                    return false
                }
            },
            unloadFailed: { error in
                if DebugMode.isEnabled {
                    let summary = DiagnosticPrivacy.summary(of: error).description
                    ModelManagerLog.logger.error(
                        "[ModelManagerViewModel] unload before delete failed: \(summary, privacy: .public)"
                    )
                }
            }
        )
        switch outcome {
        case .deleted:
            break
        case .failed(.fileRemoval):
            if let removalError, DebugMode.isEnabled {
                let summary = DiagnosticPrivacy.summary(of: removalError).description
                ModelManagerLog.logger.error(
                    "[ModelManagerViewModel] model file removal failed: \(summary, privacy: .public)"
                )
            }
            lastFailureMessages[model.id] = MacInterfaceText.presentation.modelRemovalFailed
            await handleMutationCompletion(for: model.id)
            return outcome
        case .blockedByActiveGeneration, .failed(.engineRelease), .failed(.downloadStop):
            // The files are intact; a download this deletion stopped reports
            // the package's state again.
            if stoppedDownloads {
                await handleMutationCompletion(for: model.id)
            }
            return outcome
        }
        lastFailureMessages.removeValue(forKey: model.id)
        removeInstallMetadata(for: model)

        // Audit Finding B (May 2026 dual-variant cleanup): if the
        // user just deleted their currently-active variant, the
        // variant preference is now stale. Without this fixup, the
        // generate flow would compute `activeModel = <deleted variant>`,
        // `isModelAvailable = false`, and silently disable the
        // Generate button — the user has no obvious way to recover
        // short of clicking Use on the surviving variant.
        //
        // Recovery policy:
        //   1. If another variant of the same mode is still on
        //      disk, reassign the preference to it (smoothest UX —
        //      Generate stays enabled).
        //   2. Otherwise clear the preference so the
        //      hardware-recommended variant becomes Active again
        //      (its row will show as not-yet-installed but the
        //      readiness banner now points the user at a sensible
        //      next step).
        reconcileActiveVariantAfterDeletion(of: model)

        Task {
            await handleMutationCompletion(for: model.id)
        }
        return .deleted
    }

    private func reconcileActiveVariantAfterDeletion(of model: TTSModel) {
        guard let deletedVariantID = model.variantID else { return }

        let preferenceVariantID = MacModelVariantPreferences.selectedVariantID(for: model.mode)
        guard preferenceVariantID == deletedVariantID else { return }

        // Find a sibling variant of the same mode that is still
        // installed (folder exists AND required files complete).
        let siblingInstalled = TTSModel.all.first { candidate in
            candidate.mode == model.mode
                && candidate.id != model.id
                && candidate.variantID != nil
                && candidate.isAvailable(in: modelsDirectory, fileManager: fileManager)
        }

        if let siblingInstalled, let siblingVariantID = siblingInstalled.variantID {
            MacModelVariantPreferences.setSelectedVariantID(siblingVariantID, for: model.mode)
        } else {
            MacModelVariantPreferences.clearSelectedVariantID(for: model.mode)
        }
        activeVariantRevision += 1
    }

    private func performRefresh() async {
        let modelsDirectory = modelsDirectory
        let startedGenerations = mutationGenerations
        let registry = updateRegistry
        // Retired models' clone prompt caches: checked once per launch, and when earlier folders go.
        let checkClonePromptCaches = !clonePromptCachesChecked
        clonePromptCachesChecked = true
        let currentModelIDs = currentModelIDs
        let voicesDirectory = AppPaths.voicesDir
        let allowsRetiredReclaim = !MacEngineHostCoordinator.shared.refusesModelDeletion
        let ownLease = MacEngineHostCoordinator.shared.ownLease
        let (snapshots, plan, reclaimed, holdsEarlierModels) = await Task.detached(priority: .utility) { @concurrent in
            let snapshots = Self.fetchSnapshots(in: modelsDirectory)
            // RF-59: the plan first (the retired folders are its only evidence), then the reclaim.
            let plan = Self.reconcileUpdatePlan(
                registry: registry, in: modelsDirectory,
                installed: Set(snapshots.filter(\.complete).map(\.id)), change: .none
            )
            // RF-69: never reclaim retired folders while another Vocello engine host
            // holds a lease (re-checked after digest verification right before removal).
            let reclaimed: RetiredModelReclamation
            if allowsRetiredReclaim, EngineHostLease.liveHosts(excluding: ownLease).isEmpty {
                reclaimed = Self.reclaimRetiredFolders(in: modelsDirectory, registry: registry, snapshots: snapshots)
            } else {
                reclaimed = .nothing
            }
            if !currentModelIDs.isEmpty, checkClonePromptCaches || !reclaimed.removed.isEmpty {
                for cache in RetiredClonePromptCaches.remove(in: voicesDirectory, currentModelIDs: currentModelIDs) {
                    ModelManagerLog.logger.info(
                        "[ModelManagerViewModel] removed a retired model's clone prompt cache \(cache, privacy: .private)"
                    )
                }
            }
            let holdsEarlierModels = registry.map {
                !RetiredModelReclamation.presentFolders(of: $0.models, in: modelsDirectory).isEmpty
            } ?? false
            return (snapshots, plan, reclaimed, holdsEarlierModels)
        }.value
        updatePlan = plan
        modelUpdateFreedBytes += reclaimed.freedBytes
        // Nothing left to remove: the banner no longer offers to make room.
        if !holdsEarlierModels, !modelUpdateMakingRoom {
            modelUpdateNeedsRoom = false
            modelUpdateRoomNotMade = false
        }
        releaseModelUpdatePinsIfUnused()
        applySnapshots(snapshots, startedGenerations: startedGenerations)
        noteModelUpdateCompletionIfDone()
    }

    /// RF-59: once any mode's model has verified (the content-digest pass just run), every retired
    /// Speed and Quality folder goes through the shared component store. Off the main actor.
    private nonisolated static func reclaimRetiredFolders(
        in modelsDirectory: URL, registry: ContractBackedModelRegistry?, snapshots: [ModelInfo]
    ) -> RetiredModelReclamation {
        let verified = Set(snapshots.filter { $0.deepIntegrityStatus == "verified" }.map(\.id))
        guard !verified.isEmpty, let registry else { return .nothing }
        let result = registry.reclaimRetiredFolders(in: modelsDirectory) { verified.contains($0.id) }
        for folder in result.removed {
            ModelManagerLog.logger.info("[ModelManagerViewModel] reclaimed retired model folder \(folder, privacy: .public)")
        }
        for (folder, reason) in result.failed.sorted(by: { $0.key < $1.key }) {
            ModelManagerLog.logger.error(
                "[ModelManagerViewModel] retired model folder \(folder, privacy: .public) kept: \(reason, privacy: .private)"
            )
        }
        return result
    }

    /// The bundled contract's registry for this Mac without base aliases, the one the model ids of
    /// `TTSModel.all` come from.
    private nonisolated static func makeUpdateRegistry(manifestURL: URL?) -> ContractBackedModelRegistry? {
        guard let manifestURL else { return nil }
        return try? ContractBackedModelRegistry(manifestURL: manifestURL)
            .expandedForPlatform(.macOS, deviceClass: nil, includeBaseAliases: false)
    }

    /// RF-59: the update plan reconciled with the models `installed` (complete current installs),
    /// or the recorded plan when the ledger cannot be written.
    private nonisolated static func reconcileUpdatePlan(
        registry: ContractBackedModelRegistry?, in modelsDirectory: URL,
        installed: Set<String>, change: ModelUpdateLedger.Change
    ) -> ModelUpdatePlan {
        guard let registry else { return ModelUpdateLedger.read(in: modelsDirectory) }
        do {
            return try registry.reconcileModelUpdatePlan(in: modelsDirectory, change: change) {
                installed.contains($0.id)
            }
        } catch {
            ModelManagerLog.logger.error(
                "[ModelManagerViewModel] model update plan not recorded: \(String(describing: error), privacy: .private)"
            )
            return ModelUpdateLedger.read(in: modelsDirectory)
        }
    }

    /// The only content-digest pass: detached, off the main actor. The launch
    /// refresh from ContentView runs it once in the background.
    private nonisolated static func fetchSnapshots(in modelsDirectory: URL) -> [ModelInfo] {
        TTSModel.all.map { model in
            localModelInfo(for: model, modelsDirectory: modelsDirectory, depth: .contentDigest)
        }
    }

    private func applySnapshots(_ snapshots: [ModelInfo], startedGenerations: [String: Int]) {
        let snapshotByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })

        for model in TTSModel.all {
            let id = model.id
            // A model mutated while this pass ran keeps its newer local snapshot; the
            // follow-up pass requested by the mutation verifies it.
            if mutationGenerations[id, default: 0] != startedGenerations[id, default: 0] { continue }
            if let snapshot = snapshotByID[id] { modelInfoByID[id] = snapshot }
            // A download in flight owns its row status — don't let a disk snapshot refresh
            // overwrite it.
            if case .downloading = statuses[id] { continue }

            let snapshot = snapshotByID[id] ?? localModelInfo(for: model)
            if snapshot.complete {
                if !snapshot.updateAvailable {
                    lastFailureMessages.removeValue(forKey: id)
                }
                persistInstallMetadata(for: model, snapshot: snapshot)
            }
            statuses[id] = status(for: model, info: snapshot, failureMessage: lastFailureMessages[id])
        }
    }

    private func status(for model: TTSModel, info: ModelInfo, failureMessage: String?) -> ModelStatus {
        if info.updateAvailable {
            return .updateAvailable(
                sizeBytes: info.sizeBytes,
                stalePaths: info.staleCatalogPaths,
                message: failureMessage
            )
        }
        if info.complete {
            return .downloaded(sizeBytes: info.sizeBytes)
        }
        if info.requiresRepair {
            return .repairAvailable(
                sizeBytes: info.sizeBytes,
                missingRequiredPaths: info.missingRequiredPaths,
                message: failureMessage ?? info.deepIntegrityMessage
            )
        }
        if updatePlan.needsUpdate(model.mode) {
            return .updateRequired(message: failureMessage)
        }
        return .notDownloaded(message: failureMessage)
    }

    /// Pins made to remove the earlier models first serve that removal and the update downloads
    /// after it (a setup waiting to start them included). Checked and dropped on the main actor, so
    /// no removal or setup can begin between the check and the release; the release unlinks a
    /// handful of hard links.
    private func releaseModelUpdatePinsIfUnused() {
        guard ModelUpdatePins.mayRelease(
            makingRoom: modelUpdateMakingRoom, setupPending: recommendedSetupTask != nil,
            updateDownloadActive: modelUpdateCandidates.contains { isDownloadActive($0.id) }
        ) else { return }
        updateRegistry?.releaseModelUpdatePins(in: modelsDirectory)
    }

    private func recordUpdateFailure(of model: TTSModel, _ failure: ModelUpdateFailure) async {
        guard let change = updatePlan.changeAfterFailure(model.mode, failure) else { return }
        await changeUpdatePlan(change)
        // Out of room while earlier models hold some: the banner offers to remove them now.
        if failure == .space, let facts = await modelUpdateDiskFacts(), facts.holdsEarlierModels {
            modelUpdateNeedsRoom = true
        }
    }

    private func handleMutationCompletion(for modelID: String) async {
        // RF-59: a failed update waits for the user's Update; no launch restarts it.
        if let failure = pendingUpdateFailures.removeValue(forKey: modelID), let model = TTSModel.model(id: modelID) {
            await recordUpdateFailure(of: model, failure)
        }
        mutationGenerations[modelID, default: 0] += 1
        downloaders.removeValue(forKey: modelID)
        downloadTasks.removeValue(forKey: modelID)
        lastProgressPublishTimes.removeValue(forKey: modelID)
        inflightModelDownloads.remove(modelID)
        if let model = TTSModel.model(id: modelID) {
            applyLocalSnapshot(for: model)
        } else {
            statuses[modelID] = .checking
        }
        // A slot just freed up — launch the next queued download, if any.
        startPendingDownloads()
        scheduleRefreshIfPossible()
    }

    /// Main-actor snapshot: manifest, identity and sizes only, never a content
    /// digest, so launch and status updates never read gigabytes on the main
    /// thread (PA-11). The detached refresh verifies digests.
    private func localModelInfo(for model: TTSModel) -> ModelInfo {
        Self.localModelInfo(for: model, modelsDirectory: modelsDirectory, depth: .manifestSizes)
    }

    nonisolated static func localModelInfo(
        for model: TTSModel,
        modelsDirectory: URL,
        depth: ModelAssetIntegrityDepth
    ) -> ModelInfo {
        let fileManager = FileManager.default
        let modelDirectory = model.installDirectory(in: modelsDirectory)
        let rootExists = fileManager.fileExists(atPath: modelDirectory.path)
        let missingRequiredPaths = rootExists
            ? model.requiredRelativePaths.filter {
                !fileManager.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
            }
            : []
        let presenceComplete = rootExists && missingRequiredPaths.isEmpty
        let deepIntegrity: ModelAssetDeepIntegrity?
        if presenceComplete {
            let coreMode = QwenVoiceCore.GenerationMode(rawValue: model.mode.rawValue)!
            let modelDescriptor = ModelDescriptor(
                id: model.id,
                name: model.name,
                tier: model.tier,
                folder: model.folder,
                mode: coreMode,
                huggingFaceRepo: model.huggingFaceRepo,
                huggingFaceRevision: model.huggingFaceRevision,
                artifactVersion: model.artifactVersion,
                iosDownloadEligible: false,
                estimatedDownloadBytes: model.estimatedDownloadBytes,
                outputSubfolder: model.outputSubfolder,
                requiredRelativePaths: model.requiredRelativePaths,
                qwen3Capabilities: model.qwen3Capabilities
            )
            let descriptor = ModelAssetDescriptor(
                model: modelDescriptor,
                version: "status",
                artifacts: model.requiredRelativePaths.map {
                    ModelAssetArtifact(relativePath: $0, scope: .modelSpecific)
                }
            )
            let store = LocalModelAssetStore(
                rootDirectory: modelsDirectory,
                descriptors: [descriptor],
                storeVersionSeed: "status"
            )
            deepIntegrity = store.deepIntegrity(for: descriptor, depth: depth)
        } else {
            deepIntegrity = nil
        }
        let deepFailedRelativePaths: [String]
        let deepStatus: String?
        let deepMessage: String?
        switch deepIntegrity {
        case .failed(let message, let failedRelativePaths):
            deepStatus = "failed"
            deepMessage = message
            deepFailedRelativePaths = failedRelativePaths
        case .verified:
            deepStatus = "verified"
            deepMessage = nil
            deepFailedRelativePaths = []
        case .unavailable(let reason):
            deepStatus = reason
            deepMessage = nil
            deepFailedRelativePaths = []
        case nil:
            deepStatus = nil
            deepMessage = nil
            deepFailedRelativePaths = []
        }
        let complete = presenceComplete && deepFailedRelativePaths.isEmpty
        let effectiveMissingRequiredPaths = (missingRequiredPaths + deepFailedRelativePaths).sorted()
        // Update detection: a complete install may still predate the current
        // catalog pin. Byte-count probe only — repair re-verifies every digest
        // through the ordinary authenticated delivery plan.
        var staleCatalogPaths: [String] = []
        if complete,
           let catalog = Self.productionCatalog,
           let artifact = try? catalog.artifactMatchingMacOSDescriptor(
               folder: model.folder,
               repo: model.huggingFaceRepo,
               revision: model.huggingFaceRevision,
               artifactVersion: model.artifactVersion,
               estimatedDownloadBytes: model.estimatedDownloadBytes,
               requiredRelativePaths: model.requiredRelativePaths
           ) {
            staleCatalogPaths = catalog.installedFileSizeMismatches(
                for: artifact,
                modelsRoot: modelsDirectory,
                fileManager: fileManager
            )
        }
        let metadata = rootExists ? readInstallMetadata(for: model, in: modelDirectory) : nil
        let sizeBytes: Int
        if presenceComplete,
           let metadata,
           metadataMatchesCurrentModel(metadata, model: model, resolvedPath: modelDirectory.path) {
            sizeBytes = metadata.sizeBytes
        } else {
            sizeBytes = rootExists ? Self.directorySize(url: modelDirectory) : 0
        }

        return ModelInfo(
            id: model.id,
            name: model.name,
            folder: model.folder,
            mode: model.mode,
            tier: model.tier,
            outputSubfolder: model.outputSubfolder,
            huggingFaceRepo: model.huggingFaceRepo,
            requiredRelativePaths: model.requiredRelativePaths,
            resolvedPath: rootExists ? modelDirectory.path : nil,
            downloaded: rootExists,
            complete: complete,
            repairable: rootExists && !complete,
            missingRequiredPaths: effectiveMissingRequiredPaths,
            staleCatalogPaths: staleCatalogPaths,
            sizeBytes: sizeBytes,
            deepIntegrityStatus: deepStatus,
            deepIntegrityMessage: deepMessage,
            mlxAudioVersion: nil,
            supportsStreaming: true,
            supportsPreparedClone: model.mode == .clone,
            supportsCloneStreaming: model.mode == .clone,
            supportsBatch: true
        )
    }

    private func applyLocalSnapshot(for model: TTSModel) {
        let snapshot = localModelInfo(for: model)
        modelInfoByID[model.id] = snapshot
        if snapshot.complete {
            if !snapshot.updateAvailable {
                lastFailureMessages.removeValue(forKey: model.id)
            }
            persistInstallMetadata(for: model, snapshot: snapshot)
        } else if !snapshot.downloaded {
            removeInstallMetadata(for: model)
        }
        statuses[model.id] = status(
            for: model,
            info: snapshot,
            failureMessage: lastFailureMessages[model.id]
        )
    }

    private func scheduleRefreshIfPossible() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refresh()
        }
    }

    private func installMetadataURL(for model: TTSModel) -> URL {
        Self.installMetadataURL(for: model, modelsDirectory: modelsDirectory)
    }

    private nonisolated static func installMetadataURL(
        for model: TTSModel,
        modelsDirectory: URL
    ) -> URL {
        model.installDirectory(in: modelsDirectory)
            .appendingPathComponent(Self.installMetadataFilename, isDirectory: false)
    }

    private func persistInstallMetadata(for model: TTSModel, snapshot: ModelInfo) {
        guard snapshot.complete, let resolvedPath = snapshot.resolvedPath else { return }

        let metadata = InstallMetadata(
            schemaVersion: 1,
            modelID: model.id,
            huggingFaceRepo: model.huggingFaceRepo,
            huggingFaceRevision: model.huggingFaceRevision,
            completedAtUTC: ISO8601DateFormatter().string(from: Date()),
            resolvedPath: resolvedPath,
            sizeBytes: snapshot.sizeBytes,
            requiredRelativePaths: model.requiredRelativePaths,
            downloadedRelativePaths: model.requiredRelativePaths,
            missingRequiredPaths: snapshot.missingRequiredPaths
        )

        guard let data = try? JSONEncoder().encode(metadata) else { return }
        try? data.write(to: installMetadataURL(for: model), options: .atomic)
    }

    private func removeInstallMetadata(for model: TTSModel) {
        try? fileManager.removeItem(at: installMetadataURL(for: model))
    }

    private nonisolated static func readInstallMetadata(
        for model: TTSModel,
        in modelDirectory: URL
    ) -> InstallMetadata? {
        let url = modelDirectory.appendingPathComponent(installMetadataFilename, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(InstallMetadata.self, from: data)
    }

    private nonisolated static func metadataMatchesCurrentModel(
        _ metadata: InstallMetadata,
        model: TTSModel,
        resolvedPath: String
    ) -> Bool {
        metadata.schemaVersion == 1
            && metadata.modelID == model.id
            && metadata.huggingFaceRepo == model.huggingFaceRepo
            && metadata.huggingFaceRevision == model.huggingFaceRevision
            && metadata.resolvedPath == resolvedPath
            && metadata.requiredRelativePaths == model.requiredRelativePaths
            && metadata.missingRequiredPaths.isEmpty
    }

    private func downloadedRelativePaths(in directory: URL) -> [String] {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var paths: [String] = []
        for case let fileURL as URL in enumerator {
            guard let isRegularFile = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile,
                  isRegularFile == true else {
                continue
            }
            let relativePath = fileURL.path.replacingOccurrences(of: directory.path + "/", with: "")
            paths.append(relativePath)
        }
        return paths.sorted()
    }

    private func beginEpoch(for modelID: String) -> Int {
        let nextEpoch = (stateEpochs[modelID] ?? 0) + 1
        stateEpochs[modelID] = nextEpoch
        return nextEpoch
    }

    private func isCurrentEpoch(_ epoch: Int, for modelID: String) -> Bool {
        stateEpochs[modelID] == epoch
    }

    private nonisolated static func directorySize(url: URL) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == installMetadataFilename {
                continue
            }
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += size
            }
        }
        return total
    }

    private func publishDownloadProgressIfCurrent(
        epoch: Int,
        modelID: String,
        progress: HuggingFaceDownloader.RepositoryProgress
    ) {
        guard isCurrentEpoch(epoch, for: modelID) else { return }
        guard case .downloading = statuses[modelID] else { return }

        let now = ContinuousClock.now
        if let lastPublish = lastProgressPublishTimes[modelID],
           now - lastPublish < .milliseconds(100) {
            return
        }
        lastProgressPublishTimes[modelID] = now

        statuses[modelID] = .downloading(
            progress: DownloadProgress(
                downloadedBytes: progress.downloadedBytes,
                totalBytes: progress.totalBytes > 0 ? progress.totalBytes : nil,
                preverifiedBytes: progress.preverifiedBytes,
                completedFiles: progress.completedFiles,
                totalFiles: progress.totalFiles > 0 ? progress.totalFiles : nil,
                bytesPerSecond: progress.bytesPerSecond,
                isStalled: progress.isStalled,
                estimatedSecondsRemaining: progress.estimatedSecondsRemaining,
                retryCount: progress.retryCount,
                retryReason: progress.retryReason,
                phase: DownloadProgress.Phase(progress.phase)
            )
        )
    }
}

private extension ModelManagerViewModel.DownloadProgress.Phase {
    var displayLabel: String {
        switch self {
        case .queued:
            return MacInterfaceText.modelsPhaseQueued
        case .waitingForConnectivity:
            return MacInterfaceText.modelsPhaseWaitingForNetwork
        case .downloading:
            return MacInterfaceText.modelsPhaseDownloading
        case .retrying:
            return MacInterfaceText.modelsPhaseRetrying
        case .verifying:
            return MacInterfaceText.modelsPhaseVerifying
        case .installing:
            return MacInterfaceText.modelsPhaseInstalling
        case .cancelling:
            return MacInterfaceText.modelsPhaseCancelling
        }
    }

    init(_ phase: HuggingFaceDownloader.DownloadPhase) {
        switch phase {
        case .queued:
            self = .queued
        case .waitingForConnectivity:
            self = .waitingForConnectivity
        case .downloading:
            self = .downloading
        case .retrying:
            self = .retrying
        case .verifying:
            self = .verifying
        case .installing:
            self = .installing
        case .cancelling:
            self = .cancelling
        }
    }
}

/// Unified-log channel for this file (DW-03: no console `print`). Values marked
/// public are code-owned numbers and typed error summaries.
private enum ModelManagerLog {
    static let logger = Logger(subsystem: "com.qwenvoice.app", category: "models")
}
