import SwiftUI
import UniformTypeIdentifiers
import QwenVoiceCore
import VocelloSharedPolicies

/// Unified Voices tab from design_references/Vocello iOS/screens.jsx
/// (Voices section). Combines built-in speakers from the TTSContract with
/// saved (cloned) voices from SavedVoicesViewModel under one search +
/// filter chrome. Tapping a built-in speaker routes to Studio Custom mode
/// preselected; tapping a saved voice routes to Studio Clone mode with
/// the existing PendingVoiceCloningHandoff plumbing.
///
/// Wired in QVoiceiOSRootView's `.voices` case. Rows include the reference
/// play affordance: bundled previews and saved-voice playback present
/// the full player sheet so no persistent rail appears in app chrome.
struct IOSVoicesView: View {
    @Binding var selectedTab: IOSAppTab
    let onSelectBuiltInSpeaker: (SpeakerDescriptor) -> Void
    let onSelectSavedVoice: (Voice) -> Void
    /// Surface the record → name → enroll flow (the call-site presents it + handles the handoff).
    let onRecordNewVoice: () -> Void
    /// Continue an imported reference through the same name → enroll flow as a recording.
    let onImportNewVoice: (ImportedReferenceAudio) -> Void

    @EnvironmentObject private var ttsEngine: TTSEngineStore
    @Environment(SavedVoicesViewModel.self) private var savedVoicesViewModel
    @Environment(AppModel.self) private var appModel
    @Environment(\.presentIOSPlayerSheet) private var presentPlayerSheet

    @State private var search: String = ""
    @State private var filter: VoiceFilter = .all
    @State private var isAudioImporterPresented = false
    @State private var importErrorMessage: String?
    @State private var voiceToDelete: Voice?
    @State private var deletingVoiceID: String?
    @State private var deleteErrorMessage: String?
    @State private var previewErrorMessage: String?

    // The built-in speaker list is a static constant — sort it once, not on
    // every body evaluation (iOS readiness audit, fix #25).
    private static let builtInSorted: [SpeakerDescriptor] = TTSContract.allSpeakerDescriptors
        .sorted { lhs, rhs in
            lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

    private var builtIn: [SpeakerDescriptor] { Self.builtInSorted }

    private var saved: [Voice] {
        savedVoicesViewModel.voices.sorted { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Bank membership by naming convention; every voice stays listed (each
    /// member has its own preview-worthy reference clip) — the caption just
    /// tells the truth about which rows are one persona. Cached (IUI-5 P6):
    /// the catalog was previously rebuilt per saved-voice row, O(n²) as the
    /// library grows.
    private var bankCatalog: VoiceBankCatalog {
        IOSVoiceBankCatalogCache.catalog(for: saved.map { (id: $0.id, name: $0.name) })
    }

    private func savedRowCaption(_ voice: Voice, bankCatalog: VoiceBankCatalog) -> String {
        guard let persona = bankCatalog.persona(containing: voice.id) else {
            return IOSInterfaceText.clonedReference
        }
        let delivery = persona.presetID(for: voice.id)
            .map { IOSInterfaceText.presetName($0) } ?? IOSInterfaceText.neutral
        return IOSInterfaceText.voiceBank(delivery)
    }

    private var filteredBuiltIn: [SpeakerDescriptor] {
        guard filter != .saved else { return [] }
        return builtIn.filter(matchesSearch)
    }

    private var filteredSaved: [Voice] {
        guard filter != .builtIn else { return [] }
        return saved.filter(matchesSearch)
    }

    var body: some View {
        IOSStudioShellScreen(
            selectedTab: $selectedTab,
            activeTab: .voices,
            tint: IOSAppTab.voices.dockAccent(studioMode: .custom)
        ) {
            IOSScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    IOSSearchField(text: $search, placeholder: IOSInterfaceText.searchVoices)
                        .accessibilityIdentifier("voicesSearchField")
                        .padding(.horizontal, 20)
                        .padding(.bottom, 10)

                    IOSFilterChipRow(
                        options: VoiceFilter.allCases,
                        selection: $filter,
                        tint: Theme.Brand.library,
                        label: \.label,
                        accessibilityIdentifier: { "voicesFilter_\($0.rawValue)" }
                    )

                    if filter != .builtIn {
                        // One catalog lookup per body, threaded into the rows
                        // (IUI-5 P6) instead of one rebuild per row.
                        let bankCatalog = self.bankCatalog

                        voicesSectionHeading(IOSInterfaceText.yourVoices)

                        if let savedVoicesLoadError {
                            savedVoicesLoadErrorCard(savedVoicesLoadError)
                        }

                        VStack(spacing: 0) {
                            LazyVStack(spacing: 0) {
                            ForEach(filteredSaved, id: \.id) { voice in
                                savedRow(voice, bankCatalog: bankCatalog)
                            }
                            }
                            saveACallCard
                        }
                    }

                    if filter != .saved {
                        voicesSectionHeading(IOSInterfaceText.builtInSpeakers)

                        LazyVStack(spacing: 0) {
                            ForEach(filteredBuiltIn, id: \.id) { speaker in
                                builtInRow(speaker)
                            }
                        }
                    }

                    if filteredBuiltIn.isEmpty && filteredSaved.isEmpty && savedVoicesLoadError == nil {
                        IOSEmptyStateCard(
                            title: IOSInterfaceText.nothingMatches,
                            message: IOSInterfaceText.voiceSearchDetail,
                            symbolName: "magnifyingglass",
                            tint: Theme.Brand.library
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.bottom, 12)
            }
            // Engine initialization finishes asynchronously after the screen can
            // first appear. Key the task to readiness so an early no-op is retried
            // instead of leaving Saved Voices empty for the rest of the session.
            .task(id: ttsEngine.isReady) {
                await savedVoicesViewModel.ensureLoaded(using: ttsEngine)
            }
        }
        .onDisappear { savedVoicesViewModel.cancelBusyRetry() }
        .accessibilityIdentifier("screen_voices")
        .fileImporter(
            isPresented: $isAudioImporterPresented,
            allowedContentTypes: IOSReferenceAudioImportPolicy.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            handleAudioImport(result)
        }
        .fileDialogDefaultDirectory(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        .alert(
            IOSInterfaceText.importFailed,
            isPresented: Binding(
                get: { importErrorMessage != nil },
                set: { if !$0 { importErrorMessage = nil } }
            )
        ) {
            Button(IOSInterfaceText.ok, role: .cancel) { importErrorMessage = nil }
        } message: {
            Text(importErrorMessage ?? IOSInterfaceText.importFailedDetail)
        }
        .alert(
            IOSInterfaceText.deleteVoiceQuestion,
            isPresented: Binding(
                get: { voiceToDelete != nil },
                set: { if !$0 { voiceToDelete = nil } }
            ),
            presenting: voiceToDelete
        ) { voice in
            Button(IOSInterfaceText.cancel, role: .cancel) { voiceToDelete = nil }
            Button(IOSInterfaceText.deleteAction, role: .destructive) {
                deleteSavedVoice(voice)
            }
            .accessibilityIdentifier("voicesDeleteConfirm_\(voice.id)")
        } message: { voice in
            Text(deleteConfirmationMessage(for: voice))
        }
        .alert(
            IOSInterfaceText.deleteFailed,
            isPresented: Binding(
                get: { deleteErrorMessage != nil },
                set: { if !$0 { deleteErrorMessage = nil } }
            )
        ) {
            Button(IOSInterfaceText.ok, role: .cancel) { deleteErrorMessage = nil }
        } message: {
            Text(deleteErrorMessage ?? IOSInterfaceText.deleteFailedDetail)
        }
        .alert(
            previewErrorMessage ?? IOSInterfaceText.previewUnavailable,
            isPresented: Binding(
                get: { previewErrorMessage != nil },
                set: { if !$0 { previewErrorMessage = nil } }
            )
        ) {
            Button(IOSInterfaceText.ok, role: .cancel) { previewErrorMessage = nil }
        }
    }

    private func handleAudioImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let sourceURL = urls.first else { return }
            // Keep the picker-provided URL intact so LocalDocumentIO can consume its
            // security-scoped grant before materializing both audio and any .txt sidecar.
            // The copy runs off the main actor and refuses an oversized file (CORE-16).
            Task {
                do {
                    let imported = try await IOSReferenceAudioImportPolicy.importReference(
                        from: sourceURL,
                        into: AppPaths.importedReferenceAudioDir
                    )
                    importErrorMessage = nil
                    onImportNewVoice(imported)
                } catch {
                    importErrorMessage = IOSReferenceAudioImportPolicy.failureMessage(
                        for: error,
                        presentation: IOSAppLanguage.shared.presentation
                    ) ?? IOSInterfaceText.importFailedDetail
                }
            }
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled {
                importErrorMessage = IOSReferenceAudioImportPolicy.failureMessage(
                    for: error,
                    presentation: IOSAppLanguage.shared.presentation
                ) ?? IOSInterfaceText.importFailedDetail
            }
        }
    }

    /// A failed Saved Voices load must not look like an empty library (IOS-07).
    /// Shown while no saved voice is listed; a busy store retries on its own.
    private var savedVoicesLoadError: String? {
        guard savedVoicesViewModel.voices.isEmpty, !savedVoicesViewModel.isLoading else { return nil }
        return savedVoicesViewModel.loadErrorMessage(IOSAppLanguage.shared.presentation)
    }

    private func savedVoicesLoadErrorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            IOSEmptyStateCard(
                title: IOSInterfaceText.savedVoicesLoadFailed,
                message: message,
                symbolName: "exclamationmark.triangle",
                tint: .orange
            )
            Button(IOSInterfaceText.retry) {
                Task { await savedVoicesViewModel.refresh(using: ttsEngine) }
            }
            .iosAdaptiveUtilityButtonStyle(tint: Theme.Brand.library)
            .accessibilityIdentifier("voices_retryButton")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voices_errorState")
    }

    private func voicesSectionHeading(_ title: String) -> some View {
        Text(title.uppercased())
            .iosScaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
            .tracking(0.88)
            .foregroundStyle(Theme.Text.secondary)
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 6)
    }

    // MARK: - Save-a-voice CTA

    private var saveACallCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(IOSInterfaceText.saveNewVoice)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.Text.primary)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 8)

            newVoiceActionRow(
                title: IOSInterfaceText.recordVoice,
                detail: IOSInterfaceText.captureDetail,
                symbol: "mic.fill",
                accessibilityIdentifier: "voices_saveNewVoice"
            ) {
                IOSHaptics.selection()
                appModel.requireVoiceCloningConsent {
                    onRecordNewVoice()
                }
            }

            Divider()
                .overlay(Color.white.opacity(0.08))
                .padding(.leading, 66)

            newVoiceActionRow(
                title: IOSAppLanguage.shared.presentation.importReferenceAudioTitle,
                detail: IOSAppLanguage.shared.presentation.importReferenceAudioDetail,
                symbol: "folder.fill",
                accessibilityIdentifier: "voices_importAudioFile"
            ) {
                IOSHaptics.selection()
                appModel.requireVoiceCloningConsent {
                    isAudioImporterPresented = true
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.02))
                }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func newVoiceActionRow(
        title: String,
        detail: String,
        symbol: String,
        accessibilityIdentifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Theme.Brand.modeClone.opacity(0.16))
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.Brand.modeClone)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.Text.primary)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(Theme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Text.tertiary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityIdentifier)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }

    // MARK: - Rows

    private func builtInRow(_ speaker: SpeakerDescriptor) -> some View {
        HStack(spacing: 12) {
            Button {
                IOSHaptics.selection()
                onSelectBuiltInSpeaker(speaker)
            } label: {
                HStack(spacing: 12) {
                    IOSVoiceAvatar(
                        seed: speaker.id,
                        initials: speaker.displayName,
                        diameter: 44
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        Text(speaker.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.Text.primary)
                        if let detail = builtInSubtitle(for: speaker) {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(Theme.Text.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            if let tag = IOSVoicePickerLanguage.tag(for: speaker.nativeLanguage) {
                // A12-11: the row's only language cue scales with Dynamic
                // Type like its neighbours (the voice picker's pill recipe).
                Text(tag)
                    .iosScaledFont(size: 10, weight: .semibold, relativeTo: .caption2)
                    .tracking(0.4)
                    .foregroundStyle(Theme.Text.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(minHeight: 20)
                    .background {
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    }
            }

            voicePreviewButton(
                isPlaying: false,
                action: {
                    guard let item = IOSPlayerSheetItem.fromBuiltInPreview(speaker: speaker) else {
                        previewErrorMessage = IOSInterfaceText.previewUnavailable
                        return
                    }
                    presentPreview(item)
                }
            )

        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.04))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .accessibilityIdentifier("voicesRow_\(speaker.id)")
    }

    private func savedRow(_ voice: Voice, bankCatalog: VoiceBankCatalog) -> some View {
        HStack(spacing: 12) {
            Button {
                IOSHaptics.selection()
                onSelectSavedVoice(voice)
            } label: {
                HStack(spacing: 12) {
                    IOSVoiceAvatar(
                        seed: voice.id,
                        initials: voice.name,
                        diameter: 44
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        Text(voice.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.Text.primary)
                        Text(savedRowCaption(voice, bankCatalog: bankCatalog))
                            .font(.caption)
                            .foregroundStyle(Theme.Text.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("voicesRow_saved_\(voice.id)")

            Spacer(minLength: 8)

            voicePreviewButton(
                isPlaying: false,
                action: {
                    guard let item = IOSPlayerSheetItem.from(savedVoice: voice) else {
                        previewErrorMessage = IOSInterfaceText.previewUnavailable
                        return
                    }
                    presentPreview(item)
                }
            )
            .accessibilityIdentifier("voicesPreview_saved_\(voice.id)")

            savedVoiceActionsMenu(voice)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.04))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private func voicePreviewButton(isPlaying: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            IOSPlayerIconButtonChrome(
                symbol: isPlaying ? "pause.fill" : "play.fill",
                isActive: isPlaying,
                size: 40,
                symbolSize: 16
            )
            // 44 pt HIG hit target around the 40 pt visual (IUI-4 X8).
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? IOSInterfaceText.stopPreview : IOSInterfaceText.previewVoice)
    }

    /// A take, a Studio attempt that holds its mode (a Clone take primes its
    /// saved voice before the engine reserves it, BKL-18) or a long-form project
    /// may still read a saved voice: a long-form Clone project reads it again
    /// for every segment, between which no take is active (F-01).
    private var isGenerationUsingVoices: Bool {
        StudioModeSwitchPolicy.mayReadSavedVoices(
            hasActiveGeneration: ttsEngine.hasActiveGeneration,
            busyMode: appModel.studioBusyMode,
            isLongFormProcessing: appModel.longForm.isProcessing
        )
    }

    @ViewBuilder
    private func savedVoiceActionsMenu(_ voice: Voice) -> some View {
        if deletingVoiceID == voice.id {
            ProgressView()
                .controlSize(.small)
                .frame(width: 44, height: 44)
                .accessibilityLabel(IOSInterfaceText.deletingVoice(voice.name))
        } else {
            Menu {
                Button(role: .destructive) {
                    voiceToDelete = voice
                } label: {
                    Label(IOSInterfaceText.deleteVoice, systemImage: "trash")
                }
                .disabled(isGenerationUsingVoices)
                .accessibilityIdentifier("voicesDelete_\(voice.id)")
            } label: {
                IOSPlayerIconButtonChrome(
                    symbol: "ellipsis",
                    isActive: false,
                    size: 40,
                    symbolSize: 16
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("voicesRowMenu_\(voice.id)")
            .accessibilityLabel(IOSInterfaceText.actionsForVoice(voice.name))
            .accessibilityHint(
                isGenerationUsingVoices
                    ? IOSInterfaceText.waitDelete
                    : IOSInterfaceText.voiceActionsHint
            )
        }
    }

    private func deleteConfirmationMessage(for voice: Voice) -> String {
        guard let persona = bankCatalog.persona(containing: voice.id) else {
            return IOSInterfaceText.deleteVoicePermanent(voice.name)
        }
        if persona.baseVoiceID == voice.id {
            return IOSInterfaceText.deleteVoiceBase(voice.name)
        }
        return IOSInterfaceText.deleteVoiceVariant(voice.name)
    }

    private func deleteSavedVoice(_ voice: Voice) {
        guard deletingVoiceID == nil else { return }
        guard !isGenerationUsingVoices else {
            voiceToDelete = nil
            deleteErrorMessage = IOSInterfaceText.waitCurrentDelete
            return
        }
        voiceToDelete = nil
        deletingVoiceID = voice.id

        if appModel.playerSheetItem?.audioURL.standardizedFileURL
            == URL(fileURLWithPath: voice.wavPath).standardizedFileURL {
            appModel.playerSheetItem = nil
        }

        Task {
            do {
                try await ttsEngine.deletePreparedVoice(id: voice.id)
                if appModel.voiceCloningDraft.selectedSavedVoiceID == voice.id {
                    appModel.voiceCloningDraft.clearReference()
                }
                if appModel.pendingVoiceCloningHandoff?.savedVoiceID == voice.id {
                    appModel.pendingVoiceCloningHandoff = nil
                }
                appModel.longForm.releaseRetainedProject(usingSavedVoiceID: voice.id)
                savedVoicesViewModel.removeVoiceFromVisibleState(id: voice.id)
                await savedVoicesViewModel.refresh(using: ttsEngine)
                IOSHaptics.success()
            } catch {
                deleteErrorMessage = IOSAppLanguage.shared.presentation.savedVoiceErrorMessage(error)
                IOSHaptics.warning()
            }
            deletingVoiceID = nil
        }
    }

    // MARK: - Helpers

    private func builtInSubtitle(for speaker: SpeakerDescriptor) -> String? {
        if let detail = speaker.shortDescription, !detail.isEmpty { return detail }
        if let lang = speaker.nativeLanguage, !lang.isEmpty {
            return speaker.isEnglishNative ? "\(lang) - English native" : lang
        }
        return speaker.group.capitalized
    }

    private func matchesSearch(_ speaker: SpeakerDescriptor) -> Bool {
        guard !search.isEmpty else { return true }
        let q = search.lowercased()
        if speaker.displayName.lowercased().contains(q) { return true }
        if (speaker.shortDescription ?? "").lowercased().contains(q) { return true }
        if (speaker.nativeLanguage ?? "").lowercased().contains(q) { return true }
        return false
    }

    private func matchesSearch(_ voice: Voice) -> Bool {
        guard !search.isEmpty else { return true }
        return voice.name.lowercased().contains(search.lowercased())
    }

    @MainActor
    private func presentPreview(_ item: IOSPlayerSheetItem) {
        IOSHaptics.selection()
        presentPlayerSheet(item)
    }
}

// MARK: - Bank catalog cache

/// Single-entry memo for `VoiceBankCatalog.build` (IUI-5 P6). The catalog is
/// a pure function of the saved-voice (id, name) list; the Voices list and
/// the Studio clone composer each rebuilt it multiple times per body
/// evaluation. Key comparison is a flat string-array equality — cheap next
/// to the build's grouping — and the cache is MainActor-isolated state.
@MainActor
enum IOSVoiceBankCatalogCache {
    private static var cachedKey: [String] = []
    private static var cached: VoiceBankCatalog?

    static func catalog(for voices: [(id: String, name: String)]) -> VoiceBankCatalog {
        let key = voices.flatMap { [$0.id, $0.name] }
        if let cached, key == cachedKey {
            return cached
        }
        let built = VoiceBankCatalog.build(voices: voices)
        cachedKey = key
        cached = built
        return built
    }
}

// MARK: - Filter

private enum VoiceFilter: String, Identifiable, CaseIterable, Hashable {
    case all
    case builtIn
    case saved

    var id: String { rawValue }

    @MainActor var label: String {
        switch self {
        case .all: return IOSInterfaceText.all
        case .builtIn: return IOSInterfaceText.modeBuiltIn
        case .saved: return IOSInterfaceText.saved
        }
    }
}
