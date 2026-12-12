import Foundation
import QwenVoiceCore

/// Shared transfer-fraction accounting for both macOS (`ModelManagerViewModel`, `MacModelRow`)
/// and iOS (`IOSModelProgressPresentation`, `IOSModelInstallerViewModel`): subtracts
/// preverified shared bytes from numerator and denominator when a known catalog size exceeds
/// `reusedBytes`.
struct ModelTransferAccounting: Equatable, Sendable {
    let completedBytes: Int64
    let totalBytes: Int64
    let reusedBytes: Int64
    let fraction: Double

    static func compute(
        durableBytes: Int64,
        catalogBytes: Int64?,
        reusedBytes: Int64 = 0
    ) -> ModelTransferAccounting? {
        guard let catalogBytes, catalogBytes > 0 else { return nil }
        let clampedDurable = min(max(durableBytes, 0), catalogBytes)
        let clampedReused = max(reusedBytes, 0)
        let effectiveReused = clampedReused > 0 && catalogBytes > clampedReused ? clampedReused : 0
        let transferTotal = catalogBytes - effectiveReused
        let transferCompleted = effectiveReused > 0
            ? max(0, clampedDurable - effectiveReused)
            : clampedDurable
        let fraction = min(max(Double(transferCompleted) / Double(transferTotal), 0), 1)
        return ModelTransferAccounting(
            completedBytes: transferCompleted,
            totalBytes: transferTotal,
            reusedBytes: effectiveReused,
            fraction: fraction
        )
    }
}

/// Typed presentation vocabulary for user-visible status and dynamic error text.
///
/// English is the source language; French catalog copy is maintained alongside it. New presentation
/// strings enter through this vocabulary and `Localizable.xcstrings`, which
/// gives translators stable semantic keys, context, substitutions, and plural
/// rules before any broad translation work begins.
struct VocelloPresentationText: Sendable {
    let localization: VocelloLocalization

    init(localization: VocelloLocalization = VocelloLocalization()) {
        self.localization = localization
    }
    var settingsAudio: String {
        localization.string(localized: "vocello.settings.refinement.audio", defaultValue: "Audio",
               comment: "Settings audio; preserve product and consent meaning.")
    }
    var settingsAudioSummary: String {
        localization.string(localized: "vocello.settings.refinement.audioSummary", defaultValue: "Playback",
               comment: "Settings audioSummary; preserve product and consent meaning.")
    }
    var settingsModelsFiles: String {
        localization.string(localized: "vocello.settings.refinement.modelsFiles", defaultValue: "Models & Files",
               comment: "Settings modelsFiles; preserve product and consent meaning.")
    }
    var settingsModelsFilesSummary: String {
        localization.string(localized: "vocello.settings.refinement.modelsFilesSummary", defaultValue: "Voice models and saved outputs",
               comment: "Settings modelsFilesSummary; preserve product and consent meaning.")
    }
    var settingsPrivacyPermissions: String {
        localization.string(localized: "vocello.settings.refinement.privacyPermissions", defaultValue: "Privacy & Permissions",
               comment: "Settings privacyPermissions; preserve product and consent meaning.")
    }
    var settingsPrivacyPermissionsSummary: String {
        localization.string(localized: "vocello.settings.refinement.privacyPermissionsSummary", defaultValue: "Voice consent and permissions",
               comment: "Settings privacyPermissionsSummary; preserve product and consent meaning.")
    }
    var settingsAccessibility: String {
        localization.string(localized: "vocello.settings.refinement.accessibility", defaultValue: "Accessibility",
               comment: "Settings accessibility; preserve product and consent meaning.")
    }
    var settingsAccessibilitySummary: String {
        localization.string(localized: "vocello.settings.refinement.accessibilitySummary", defaultValue: "Motion and transparency",
               comment: "Settings accessibilitySummary; preserve product and consent meaning.")
    }
    var settingsAbout: String {
        localization.string(localized: "vocello.settings.refinement.about", defaultValue: "About",
               comment: "Settings about; preserve product and consent meaning.")
    }
    var settingsAboutSummary: String {
        localization.string(localized: "vocello.settings.refinement.aboutSummary", defaultValue: "Support and app information",
               comment: "Settings aboutSummary; preserve product and consent meaning.")
    }
    var settingsBack: String {
        localization.string(localized: "vocello.settings.refinement.back", defaultValue: "Back to Settings",
               comment: "Settings back; preserve product and consent meaning.")
    }

    // Navigation vocabulary used by both platform adapters.
    var tabVoices: String {
        localization.string(localized: "vocello.ui.tabVoices", defaultValue: "Voices",
               comment: "Bottom navigation tab for saved voices.")
    }
    var modeBuiltIn: String {
        localization.string(localized: "vocello.ui.modeBuiltIn", defaultValue: "Built-in",
               comment: "Compact Studio selector for built-in voices; presentation only.")
    }
    var modeDesign: String {
        localization.string(localized: "vocello.ui.modeDesign", defaultValue: "Design",
               comment: "Compact Studio selector for voice design; presentation only.")
    }
    var modeClone: String {
        localization.string(localized: "vocello.ui.modeClone", defaultValue: "Clone",
               comment: "Compact Studio selector for voice cloning; presentation only.")
    }

    func playerSubtitle(_ subtitle: String, duration: String) -> String {
        localization.format(localization.string(localized: "vocello.presentation.playerSubtitle",
            defaultValue: "%1$@ · %2$@",
            comment: "Complete user-facing playerSubtitle message. Preserve substitution identities."), subtitle, duration)
    }

    func downloadedBytes(_ bytes: String) -> String {
        localization.format(localization.string(localized: "vocello.presentation.downloadedBytes",
            defaultValue: "%1$@ downloaded",
            comment: "Complete user-facing downloadedBytes message. Preserve substitution identities."), bytes)
    }

    var downloadFinishing: String {
        localization.string(localized: "vocello.presentation.downloadFinishing", defaultValue: "Download complete — finishing setup.",
               comment: "User-facing downloadFinishing message.")
    }

    func downloadTransfer(_ percent: Int, completed: String, total: String) -> String {
        localization.format(localization.string(localized: "vocello.presentation.downloadTransfer",
            defaultValue: "%1$lld%% · %2$@ of %3$@",
            comment: "Complete user-facing downloadTransfer message. Preserve substitution identities."), percent, completed, total)
    }

    func downloadAccessibility(_ percent: Int, completed: Int64, total: Int64) -> String {
        localization.format(localization.string(localized: "vocello.presentation.downloadAccessibility",
            defaultValue: "%1$lld%% — %2$lld of %3$lld bytes",
            comment: "Complete user-facing downloadAccessibility message. Preserve substitution identities."), percent, completed, total)
    }

    func downloadRemaining(_ seconds: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.downloadRemaining",
            defaultValue: "about %1$llds remaining",
            comment: "Complete user-facing downloadRemaining message. Preserve substitution identities."), seconds)
    }

    func downloadRetry(_ count: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.downloadRetry",
            defaultValue: "Preparing retry %1$lld. Verified files will be reused.",
            comment: "Complete user-facing downloadRetry message. Preserve substitution identities."), count)
    }

    func downloadRetryReason(_ count: Int, reason: String) -> String {
        localization.format(localization.string(localized: "vocello.presentation.downloadRetryReason",
            defaultValue: "Preparing retry %1$lld: %2$@. Verified files will be reused.",
            comment: "Complete user-facing downloadRetryReason message. Preserve substitution identities."), count, reason)
    }

    var longFormGuidance: String {
        localization.string(localized: "vocello.presentation.longFormGuidance", defaultValue: "Long-form script — Vocello plans segments, streams each one, and joins them into a single take.",
               comment: "User-facing longFormGuidance message.")
    }

    /// Shown before a Korean long-form project starts (RF-60). It wraps; keep
    /// it near two caption lines on the iPhone.
    var longFormKoreanCaution: String {
        localization.string(localized: "vocello.presentation.longFormKoreanCaution", defaultValue: "Long Korean scripts often fail a quality check partway through. Shorter scripts are more reliable.",
               comment: "Caution under a long Korean script before its long-form project starts. Keep it to two short sentences.")
    }

    var longFormLimit: String {
        localization.string(localized: "vocello.presentation.longFormLimit", defaultValue: "At the single-take limit; keep typing for a long-form project.",
               comment: "User-facing longFormLimit message.")
    }

    func charactersRemaining(_ count: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.charactersRemaining",
            defaultValue: "%1$lld characters remaining for a single take.",
            comment: "Complete user-facing charactersRemaining message. Preserve substitution identities."), count)
    }

    func shortenScript(_ limit: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.shortenScript",
            defaultValue: "Shorten the script to %1$lld characters or less.",
            comment: "Complete user-facing shortenScript message. Preserve substitution identities."), limit)
    }

    func shortenScriptTitle(_ limit: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.shortenScriptTitle",
            defaultValue: "Shorten script to %1$lld chars",
            comment: "Complete user-facing shortenScriptTitle message. Preserve substitution identities."), limit)
    }

    var preparingLongForm: String {
        localization.string(localized: "vocello.presentation.preparingLongForm", defaultValue: "Preparing long-form project…",
               comment: "User-facing preparingLongForm message.")
    }

    func regeneratingSegment(_ number: Int, total: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.regeneratingSegment",
            defaultValue: "Regenerating segment %1$lld of %2$lld…",
            comment: "Complete user-facing regeneratingSegment message. Preserve substitution identities."), number, total)
    }

    func reusingSegment(_ number: Int, total: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.reusingSegment",
            defaultValue: "Reusing segment %1$lld of %2$lld…",
            comment: "Complete user-facing reusingSegment message. Preserve substitution identities."), number, total)
    }

    func generatingSegment(_ number: Int, total: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.generatingSegment",
            defaultValue: "Generating segment %1$lld of %2$lld…",
            comment: "Complete user-facing generatingSegment message. Preserve substitution identities."), number, total)
    }

    func coolingDownBeforeSegment(_ number: Int, total: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.coolingDownBeforeSegment",
            defaultValue: "Paused to cool down. Segment %1$lld of %2$lld starts on its own.",
            comment: "Complete user-facing coolingDownBeforeSegment message. Preserve substitution identities."), number, total)
    }

    func generatedSegmentPending(_ number: Int, total: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.generatedSegmentPending",
            defaultValue: "Generated segment %1$lld of %2$lld; project not yet saved",
            comment: "Complete user-facing generatedSegmentPending message. Preserve substitution identities."), number, total)
    }

    func joiningSegments(_ count: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.joiningSegments",
            defaultValue: "Joining %1$lld segments…",
            comment: "Complete user-facing joiningSegments message. Preserve substitution identities."), count)
    }

    var done: String {
        localization.string(localized: "vocello.presentation.done", defaultValue: "Done",
               comment: "User-facing done message.")
    }

    var oldSegmentQC: String {
        localization.string(localized: "vocello.presentation.oldSegmentQC", defaultValue: "A previously generated segment no longer passes audio quality checks.",
               comment: "User-facing oldSegmentQC message.")
    }

    func segmentQCRejected(_ number: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.segmentQCRejected",
            defaultValue: "Segment %1$lld did not pass its audio quality check, so its take was not kept. Resume the project to generate a new take.",
            comment: "Long-form: one segment's new take failed the audio quality check and was discarded; Resume generates it again on a fresh seed. The number is the segment's position."), number)
    }

    var joinedQCRejected: String {
        localization.string(localized: "vocello.presentation.joinedQCRejected",
            defaultValue: "The joined project did not pass its audio quality check, so it was not saved. Regenerate the segment that sounds wrong to join the project again.",
            comment: "Long-form: the segments passed but their joined output failed the audio quality check; regenerating one segment joins the project again.")
    }

    var longFormJoinFailed: String {
        localization.string(localized: "vocello.presentation.longFormJoinFailed",
            defaultValue: "Vocello couldn't join the segments into one file. The generated segments are kept, so you can try again.",
            comment: "Long-form: writing the joined output file failed after every segment was generated; the segments are kept and the join can be tried again (Resume, or another regeneration).")
    }

    var longFormSegmentHistoryQueued: String {
        localization.string(localized: "vocello.presentation.longFormSegmentHistoryQueued",
            defaultValue: "History couldn't save this segment yet. Its take is kept and will be saved when History is available again; resume the project to continue.",
            comment: "Long-form: a segment's take passed its checks but History could not save it right away; the take is durably queued and saved later, and Resume reuses it.")
    }

    var segmentNotInProject: String {
        localization.string(localized: "vocello.presentation.segmentNotInProject", defaultValue: "The segment to regenerate is not part of this completed project.",
               comment: "User-facing segmentNotInProject message.")
    }

    var regeneratedQCRejected: String {
        localization.string(localized: "vocello.presentation.regeneratedQCRejected",
            defaultValue: "The new take did not pass its audio quality check, so the previous take is unchanged. Regenerate the segment to try another take.",
            comment: "Long-form: a regenerated segment's new take failed the audio quality check; the segment keeps its previous take.")
    }

    var regeneratedJoinedQCRejected: String {
        localization.string(localized: "vocello.presentation.regeneratedJoinedQCRejected",
            defaultValue: "After regeneration, the joined project did not pass its audio quality check, so the previous project is unchanged.",
            comment: "Long-form: after a segment was regenerated, the rejoined output failed the audio quality check; the previously saved project stays as it was.")
    }

    func segmentMissing(_ number: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.segmentMissing",
            defaultValue: "Segment %1$lld has no generated audio to join.",
            comment: "Complete user-facing segmentMissing message. Preserve substitution identities."), number)
    }
    var exportRecoveryFiles: String {
        localization.string(localized: "vocello.history.export_recovery_files",
               defaultValue: "Export Recovery Files",
               comment: "User-directed export of retained audio and private recovery journals; not an upload or repair.")
    }

    var longFormRecoveryDetail: String {
        localization.string(localized: "vocello.history.long_form_recovery_detail",
               defaultValue: "Long-form recovery is incomplete. Unrelated clips remain readable; project changes are blocked. Retry a temporary storage failure, or export recovery files for repair. These private files may contain script text and local paths. Exporting does not repair or delete them.",
               comment: "Explains non-destructive recovery and the privacy implications of exporting an unresolved project journal.")
    }

    var longFormSegmentHistoryFailed: String {
        localization.string(localized: "vocello.long_form.segment_history_failed",
               defaultValue: "The segment audio was generated, but History could not finish saving it. Open History to retry storage or export the retained audio before quitting. The project has not been accepted.",
               comment: "Successful segment synthesis is distinct from History persistence and whole-project acceptance.")
    }

    func recoveryExportFailure(_ count: Int) -> String {
        localization.format(localization.string(localized: "vocello.history.recovery_export_failure",
            defaultValue: "%lld recovery files could not be exported.",
            comment: "Number of recovery files that failed a user-directed local export; originals remain retained."), count)
    }

    var historyDeleteFailedTitle: String {
        localization.string(localized: "vocello.history.delete_failed_title",
               defaultValue: "Not Deleted",
               comment: "History: alert title when a single take could not be deleted. Presentation only.")
    }

    /// The delete confirmation for a long-form project (A4): its segments and
    /// their audio go with it.
    func historyDeleteProjectDetail(_ segmentCount: Int) -> String {
        localization.format(localization.string(localized: "vocello.presentation.historyDeleteProjectDetail",
            defaultValue: "This permanently deletes the long-form project, its %1$lld segments and their audio files.",
            comment: "History: delete confirmation body for a long-form project; %1$lld is the number of segments deleted with it (plural). Presentation only."), segmentCount)
    }

    var historyRemovalUnrecorded: String {
        localization.string(localized: "vocello.history.removal_unrecorded",
               defaultValue: "Nothing was deleted: Vocello couldn't mark this take's audio for removal. Try again.",
               comment: "History: a take's audio could not be listed for removal, so neither the take nor its audio was deleted; the database is fine and the user can retry.")
    }

    var historyUnqueuedTitle: String {
        localization.string(localized: "vocello.history.unqueued_title",
               defaultValue: "Audio ready — History not saved",
               comment: "Successful synthesis with a failure to durably queue its History record; not an engine failure.")
    }

    var historyUnqueuedDetail: String {
        localization.string(localized: "vocello.history.unqueued_detail",
               defaultValue: "Audio is still available. Retry saving or export it before quitting; recovery has not been safely queued.",
               comment: "Warning that unqueued History identity is held only in app-session memory, not crash-safe storage.")
    }

    var retryHistorySave: String {
        localization.string(localized: "vocello.history.retry_save",
               defaultValue: "Retry History Save",
               comment: "Retries storage only, never speech generation.")
    }

    var exportAudio: String {
        localization.string(localized: "vocello.history.export_audio",
               defaultValue: "Export Audio",
               comment: "Explicit system share/export action for finished audio.")
    }

    var dismissPlayerDetail: String {
        localization.string(localized: "vocello.player.dismiss_detail",
               defaultValue: "This closes the player without deleting the audio file. Saved takes can be replayed from History.",
               comment: "Player dismissal does not guarantee that the take's History write succeeded.")
    }

    var longFormSaveFailed: String {
        localization.string(localized: "vocello.long_form.save_failed",
               defaultValue: "The long-form project could not be saved safely. The previous accepted project is unchanged.",
               comment: "Long-form transaction rolled back without changing the prior accepted project.")
    }

    var longFormRecoveryRequired: String {
        localization.string(localized: "vocello.long_form.recovery_required",
               defaultValue: "Long-form storage needs recovery. Open History and retry before changing this project. Its saved takes are kept.",
               comment: "A long-form transaction needs reconciliation before the project can change; the project's takes already saved in History are never deleted by it.")
    }

    var longFormAcceptanceInterrupted: String {
        localization.string(localized: "vocello.long_form.acceptance_interrupted",
               defaultValue: "Saving this project to History was interrupted. Vocello finishes saving it when the app is active again, and its audio has been kept.",
               comment: "History was suspended while a finished long-form project was being saved; it completes automatically after the app returns and its audio is never deleted.")
    }

    var historyClearPendingTitle: String {
        localization.string(localized: "vocello.history.clear_pending_title",
               defaultValue: "Clearing History did not finish",
               comment: "History recovery banner title when a clear of History was interrupted and still has to finish.")
    }

    var historyClearPendingDetail: String {
        localization.string(localized: "vocello.history.clear_pending_detail",
               defaultValue: "Retry to finish clearing History. Takes saved after the clear started are kept.",
               comment: "History recovery banner detail for an interrupted clear; Retry resumes it and never removes takes saved after it started.")
    }

    var historyClearFailedDetail: String {
        localization.string(localized: "vocello.history.clear_failed_detail",
               defaultValue: "History could not be cleared safely, so Vocello stopped without deleting anything more. If History shows that clearing did not finish, retry there.",
               comment: "Alert message when clearing History was refused or failed part-way; nothing more is deleted, and History's banner offers Retry when an interrupted clear still has to finish.")
    }

    var historyUnreadableAudioRemovals: String {
        localization.string(localized: "vocello.history.unreadable_audio_removals",
               defaultValue: "Vocello could not read its list of audio files from deleted takes, so it did not delete them. Retry to dismiss this notice.",
               comment: "History recovery banner detail: a private list of audio files waiting for deletion was unreadable, so those files stay on the device; Retry dismisses the notice and deletes no audio.")
    }

    /// A2-02: queued History records that cannot be read or verified block a
    /// clear until the user discards them.
    func historyUnverifiableRecords(_ count: Int) -> String {
        localization.format(localization.string(localized: "vocello.history.unverifiable_records_detail",
            defaultValue: "%lld recovery records can't be verified, so History can't be cleared and the audio of deleted takes stays on this device. Retry, or discard the damaged records.",
            comment: "History recovery banner detail; %lld is the number of damaged recovery records. They block clearing History and removing audio of deleted takes until the user retries or discards them."), count)
    }

    var discardUnverifiableRecords: String {
        localization.string(localized: "vocello.history.discard_unverifiable_records",
               defaultValue: "Discard…",
               comment: "History recovery banner button that asks to confirm setting aside damaged recovery records; a confirmation follows.")
    }

    func discardUnverifiableRecordsTitle(_ count: Int) -> String {
        localization.format(localization.string(localized: "vocello.history.discard_unverifiable_records_title",
            defaultValue: "Discard %lld damaged records?",
            comment: "Confirmation title before damaged History recovery records are set aside; %lld is their number."), count)
    }

    var discardUnverifiableRecordsDetail: String {
        localization.string(localized: "vocello.history.discard_unverifiable_records_detail",
               defaultValue: "Vocello can't read this recovery data, so the takes it describes can't be added to History. Discarding sets it aside so History can be cleared again. No audio is deleted.",
               comment: "Confirmation message before damaged History recovery records are set aside: their takes stay out of History, clearing works again, and no audio file is deleted.")
    }

    var discardLongFormRecoveryTitle: String {
        localization.string(localized: "vocello.history.discard_long_form_recovery_title",
               defaultValue: "Discard long-form recovery data?",
               comment: "Confirmation title before long-form recovery data that Retry cannot use is set aside.")
    }

    var discardLongFormRecoveryDetail: String {
        localization.string(localized: "vocello.history.discard_long_form_recovery_detail",
               defaultValue: "Vocello can't use this recovery data, so changes to History stay blocked. Discarding sets it aside on this device, with any audio it names, so History works again. Export it first if you may need it.",
               comment: "Confirmation message before unusable long-form recovery data is set aside: History works again, and the data and any audio it names stay on the device.")
    }

    var historyDiscardFailedTitle: String {
        localization.string(localized: "vocello.history.discard_failed_title",
               defaultValue: "Not Discarded",
               comment: "History: alert title when a confirmed Discard of recovery data set nothing aside (for example, storage is full). Presentation only.")
    }

    var discardUnverifiableRecordsConfirm: String {
        localization.string(localized: "vocello.history.discard_unverifiable_records_confirm",
               defaultValue: "Discard",
               comment: "Destructive confirmation button that sets aside damaged History recovery records; no audio is deleted.")
    }

    var longFormSegmentGenerated: String {
        localization.string(localized: "vocello.long_form.segment_generated",
               defaultValue: "Generated",
               comment: "Segment audio exists, but whole-project acceptance may still be pending.")
    }

    enum Status: Sendable {
        case ready
        case generationFailed
        case checkingDownloadedFiles
        case makingModelAvailableOffline
    }

    enum EnrollmentTranscriptionStatus: Sendable {
        case awaitingAudio
        case sidecarReady
        case transcribing
        case automaticReady
        case automaticPartial
        case manualReady
        case permissionDenied
        case unavailable
        case empty
        case cancelled
        case audioOnlyConfirmed
    }

    /// Why the shared player could not play (A5). The player records the
    /// case; a screen reads its copy through `playbackFailureMessage(_:)`, so
    /// the message follows the interface language.
    enum PlaybackFailure: Error, Equatable, Sendable {
        case couldNotStart
        case livePreviewUndecodable
        case stoppedUnexpectedly
        case audioFileMissing
        /// An audio error the system reported, in the system's own words.
        case system(String)

        /// A thrown playback error: its typed case, or the system's description.
        init(_ error: any Error) {
            self = (error as? PlaybackFailure) ?? .system(error.localizedDescription)
        }
    }

    func playbackFailureMessage(_ failure: PlaybackFailure) -> String {
        switch failure {
        case .couldNotStart:
            return localization.string(localized: "vocello.presentation.playbackCouldNotStart",
                defaultValue: "Playback could not start.",
                comment: "Player error when audio playback cannot begin. Presentation only.")
        case .livePreviewUndecodable:
            return localization.string(localized: "vocello.presentation.playbackLivePreviewUndecodable",
                defaultValue: "Live audio preview could not decode the latest chunk.",
                comment: "Player error when a chunk of the streaming preview of a take being generated cannot be decoded. Presentation only.")
        case .stoppedUnexpectedly:
            return localization.string(localized: "vocello.presentation.playbackStoppedUnexpectedly",
                defaultValue: "Playback stopped unexpectedly.",
                comment: "Player error when audio playback ends because of a decoding failure. Presentation only.")
        case .audioFileMissing:
            return localization.string(localized: "vocello.presentation.playbackAudioFileMissing",
                defaultValue: "Audio file not found.",
                comment: "Player error when the audio file of a take is no longer on disk. Presentation only.")
        case .system(let description):
            return description
        }
    }

    func status(_ status: Status) -> String {
        switch status {
        case .ready:
            return localization.string(localized: "vocello.status.ready",
                defaultValue: "Ready",
                comment: "Terminal status for an installed on-device voice model."
            )
        case .generationFailed:
            return localization.string(localized: "vocello.status.generation_failed",
                defaultValue: "Generation failed",
                comment: "Title shown when speech generation cannot complete."
            )
        case .checkingDownloadedFiles:
            return localization.string(localized: "vocello.status.checking_downloaded_files",
                defaultValue: "Checking downloaded files",
                comment: "Indeterminate model-install phase after all transfer bytes arrive."
            )
        case .makingModelAvailableOffline:
            return localization.string(localized: "vocello.status.making_model_available_offline",
                defaultValue: "Making the model available offline",
                comment: "Indeterminate model-install publication phase."
            )
        }
    }

    func enrollmentTranscriptionStatus(
        _ status: EnrollmentTranscriptionStatus
    ) -> String {
        switch status {
        case .awaitingAudio:
            return localization.string(localized: "vocello.enrollment.transcription.awaiting_audio",
                defaultValue: "Choose or record an audio clip to begin on-device transcription.",
                comment: "Enrollment status before a reference audio clip has been selected."
            )
        case .sidecarReady:
            return localization.string(localized: "vocello.enrollment.transcription.sidecar_ready",
                defaultValue: "Transcript loaded from the matching text file.",
                comment: "Enrollment status when an imported audio file had a neighboring transcript sidecar."
            )
        case .transcribing:
            return localization.string(localized: "vocello.enrollment.transcription.in_progress",
                defaultValue: "Transcribing on this device…",
                comment: "Enrollment status while local speech recognition processes the reference clip."
            )
        case .automaticReady:
            return localization.string(localized: "vocello.enrollment.transcription.automatic_ready",
                defaultValue: "Automatic transcript ready. Review it before saving.",
                comment: "Enrollment status after on-device speech recognition supplied editable text."
            )
        case .automaticPartial:
            return localization.string(localized: "vocello.enrollment.transcription.automatic_partial",
                defaultValue: "The transcript may not cover the whole clip. Complete or correct it, or use audio only.",
                comment: "Enrollment status when the recognized text does not reach both ends of the clip's speech."
            )
        case .manualReady:
            return localization.string(localized: "vocello.enrollment.transcription.manual_ready",
                defaultValue: "Your transcript is ready.",
                comment: "Enrollment status after the user edits or enters the transcript."
            )
        case .permissionDenied:
            return localization.string(localized: "vocello.enrollment.transcription.permission_denied",
                defaultValue: "Speech recognition is unavailable. Enter a transcript or use audio only.",
                comment: "Enrollment recovery when speech-recognition authorization is unavailable."
            )
        case .unavailable:
            return localization.string(localized: "vocello.enrollment.transcription.unavailable",
                defaultValue: "On-device transcription is unavailable. Enter a transcript or use audio only.",
                comment: "Enrollment recovery when on-device speech recognition cannot run."
            )
        case .empty:
            return localization.string(localized: "vocello.enrollment.transcription.empty",
                defaultValue: "No automatic transcript was found. Enter one or use audio only.",
                comment: "Enrollment recovery when recognition completes without usable text."
            )
        case .cancelled:
            return localization.string(localized: "vocello.enrollment.transcription.cancelled",
                defaultValue: "Transcription stopped. Enter a transcript or use audio only.",
                comment: "Enrollment recovery after automatic transcription is cancelled."
            )
        case .audioOnlyConfirmed:
            return localization.string(localized: "vocello.enrollment.transcription.audio_only_confirmed",
                defaultValue: "Audio-only enrollment selected. The transcript will remain empty.",
                comment: "Enrollment status after explicit confirmation to save without a transcript."
            )
        }
    }

    var importReferenceAudioTitle: String {
        localization.string(localized: "vocello.enrollment.import_audio",
            defaultValue: "Import audio file",
            comment: "Action that opens Files to choose a voice-cloning reference clip."
        )
    }

    var importReferenceAudioDetail: String {
        localization.string(localized: "vocello.enrollment.import_audio.detail",
            defaultValue: "Choose a WAV, MP3, AIFF, or M4A file from Files.",
            comment: "Supported-format description below the reference-audio import action."
        )
    }

    var referenceLanguageTitle: String {
        localization.string(localized: "vocello.enrollment.reference_language",
            defaultValue: "Reference language",
            comment: "Enrollment field describing the language spoken in the saved reference clip."
        )
    }

    var referenceLanguageConfirmation: String {
        localization.string(localized: "vocello.enrollment.reference_language.confirmation",
            defaultValue: "Confirm the language spoken in this reference.",
            comment: "Enrollment guidance when automatic reference-language detection is inconclusive."
        )
    }

    var referenceLanguageDetail: String {
        localization.string(localized: "vocello.enrollment.reference_language.detail",
            defaultValue: "Used only to describe this saved reference.",
            comment: "Enrollment guidance clarifying that reference language does not select future output language."
        )
    }

    var referenceLanguagePlaceholder: String {
        localization.string(localized: "vocello.enrollment.reference_language.placeholder",
            defaultValue: "Choose a language",
            comment: "Placeholder option for an unconfirmed reference-clip language."
        )
    }

    var generatedReferenceTranscriptNotice: String {
        localization.string(localized: "vocello.enrollment.generated_transcript_notice",
            defaultValue: "The generation script describes the request. Review the words actually spoken in this clip.",
            comment: "Explains why a generated reference is transcribed again before saving a voice."
        )
    }

    var reviewReferenceTranscript: String {
        localization.string(localized: "vocello.clone.review_transcript",
            defaultValue: "Use this reviewed transcript",
            comment: "Explicit confirmation of the reference transcript before voice cloning."
        )
    }

    var useAudioOnly: String {
        localization.string(localized: "vocello.enrollment.use_audio_only",
            defaultValue: "Use audio only",
            comment: "Explicit enrollment action used when no transcript is available."
        )
    }

    var useAudioOnlyHint: String {
        localization.string(localized: "vocello.enrollment.use_audio_only.hint",
            defaultValue: "Save this reference without transcript-backed delivery.",
            comment: "VoiceOver hint for the explicit audio-only enrollment action."
        )
    }

    func installModel(named modelName: String) -> String {
        let format = localization.string(localized: "vocello.error.install_model",
            defaultValue: "Install “%1$@” in Settings to generate audio.",
            comment: "Studio error. The substitution is the display name of a missing voice model."
        )
        return localization.format(format, modelName)
    }

    func longFormPlanningFailed(details: String) -> String {
        let format = localization.string(localized: "vocello.error.long_form_planning_failed",
            defaultValue: "Long-form planning failed: %1$@",
            comment: "Studio error. The substitution is a localized, non-sensitive planning error."
        )
        return localization.format(format, details)
    }

    var cloningConsentRequired: String {
        localization.string(localized: "vocello.error.cloning_consent_required",
            defaultValue: "Enable voice-cloning consent in Settings → Privacy & Permissions before generating.",
            comment: "Studio error shown when Voice Cloning consent has not been acknowledged."
        )
    }

    var cloningConsentRequiredToSaveVoice: String {
        localization.string(localized: "vocello.error.cloning_consent_required_to_save_voice",
            defaultValue: "Enable voice-cloning consent in Settings → Privacy & Permissions before saving a voice.",
            comment: "Saved-voice error shown when a voice is saved before Voice Cloning consent has been acknowledged."
        )
    }

    /// PA-17: the copy the core consent policy raises when it refuses clone
    /// generation or saved-voice enrollment below the views.
    var voiceCloningConsentRefusalCopy: VoiceCloningConsentPolicy.RefusalCopy {
        VoiceCloningConsentPolicy.RefusalCopy(
            generation: cloningConsentRequired,
            enrollment: cloningConsentRequiredToSaveVoice
        )
    }

    var referenceAudioRequired: String {
        localization.string(localized: "vocello.error.reference_audio_required",
            defaultValue: "Select a reference audio file before generating.",
            comment: "Voice Cloning error shown when no reference clip is selected."
        )
    }

    var savedVoicesStoreBusy: String {
        localization.string(localized: "vocello.error.saved_voices_busy",
            defaultValue: "Another Vocello process is updating Saved Voices. Try again in a moment.",
            comment: "Saved Voices error. Another Vocello process, such as the command-line tool, holds the shared saved-voice store for a moment; retrying later succeeds and nothing was lost."
        )
    }

    var savedVoiceOperationFailed: String {
        localization.string(localized: "vocello.error.saved_voice_operation_failed",
            defaultValue: "Couldn't update Saved Voices. Try again.",
            comment: "Fallback path-free error copy when a Saved Voices operation fails without a more specific typed reason."
        )
    }

    var startupOperationFailed: String {
        localization.string(localized: "vocello.error.startup_failed",
            defaultValue: "Vocello couldn't finish starting up. Try again.",
            comment: "Fallback path-free error copy when app startup fails without a more specific typed reason."
        )
    }

    var batchCancellationFallback: String {
        localization.string(localized: "vocello.error.batch_cancel_failed",
            defaultValue: "The engine couldn't finish resetting cleanly.",
            comment: "Fallback path-free detail shown when cancelling a Mac batch fails to reset the engine."
        )
    }

    /// Saved Voice failures keep the engine's typed busy state distinct; a
    /// typed reference-audio or storage failure (a conversion's
    /// `AudioPreparationError` among them) reads as its path-free interface
    /// copy; untyped failures fall back to localized path-free copy so raw
    /// system error paths never reach the interface (R321-06 / M-2).
    func savedVoiceErrorMessage(_ error: Error) -> String {
        if (error as? TTSEngineError) == .savedVoiceStoreBusy {
            return savedVoicesStoreBusy
        }
        if let reason = GenerationFailurePresentationReason(error) {
            return generationFailureMessage(reason)
        }
        return savedVoiceOperationFailed
    }

    /// Localized, path-free detail for long-form script planning errors (R321-06 / M-2).
    func longFormPlanningErrorMessage(_ error: Error) -> String {
        if let planningError = error as? LongFormPlanningError {
            switch planningError {
            case .protectedSpanExceedsTokenLimit, .tokenLimitCannotFitGrapheme:
                return localization.string(localized: "vocello.error.long_form_planning_span_too_long",
                    defaultValue: "A single section or word is too long for one segment. Split it and try again.",
                    comment: "Long-form planning error when an individual protected span or grapheme exceeds one segment's token limit."
                )
            case .invalidAlgorithmVersion, .invalidTokenEstimatorVersion, .invalidRuntimeTokenLimit,
                 .invalidRevision, .sourceMappingUnavailable, .invalidManifestSchema, .invalidManifest:
                return localization.string(localized: "vocello.error.long_form_planning_generic",
                    defaultValue: "This script couldn't be prepared for long-form speech. Try shortening or splitting long sections.",
                    comment: "Generic path-free error when long-form script planning fails."
                )
            }
        }
        if let reason = GenerationFailurePresentationReason(error) {
            return generationFailureMessage(reason)
        }
        return localization.string(localized: "vocello.error.long_form_planning_generic",
            defaultValue: "This script couldn't be prepared for long-form speech. Try shortening or splitting long sections.",
            comment: "Generic path-free error when long-form script planning fails."
        )
    }

    /// Path-free detail when cancelling a batch run fails to reset the engine (R321-06 / M-2).
    func batchCancellationErrorDetail(_ error: Error) -> String {
        if let reason = GenerationFailurePresentationReason(error) {
            return generationFailureMessage(reason)
        }
        return batchCancellationFallback
    }

    /// Path-free, localized copy for app startup failures (R321-06 / M-2).
    func startupFailureMessage(for error: Error) -> String {
        if let reason = GenerationFailurePresentationReason(error) {
            return generationFailureMessage(reason)
        }
        return startupOperationFailed
    }

    /// Interface copy for a failure the engine or a generation run surfaces
    /// (PA-20): typed failures resolve to a path-free
    /// `GenerationFailurePresentationReason`, so the memory-pressure,
    /// runtime-failure, generation-limit and audio-quality copy the engine keeps
    /// in English for the CLI and diagnostics reaches the interface language.
    /// An error without a typed reason keeps its own description (host copy such
    /// as a consent refusal is already localized); raw detail stays in the
    /// failure journal.
    func generationFailureMessage(_ error: Error) -> String {
        guard let reason = GenerationFailurePresentationReason(error) else {
            return error.localizedDescription
        }
        return generationFailureMessage(reason)
    }

    func generationFailureMessage(_ reason: GenerationFailurePresentationReason) -> String {
        switch reason {
        case .memoryPressure:
            return localization.string(localized: "vocello.error.generation_memory_pressure",
                defaultValue: "There was not enough memory to finish this take, so it was not saved. Close other apps, then retry to generate a new take.",
                comment: "Studio error after MLX or Metal ran out of memory mid-take.")
        case .runtimeFailure:
            return localization.string(localized: "vocello.error.generation_runtime_failed",
                defaultValue: "The on-device voice engine hit an internal error, so this take was not saved. Retry to generate a new take.",
                comment: "Studio error after the on-device voice engine failed while a take was generating.")
        case .preparationFailure:
            return localization.string(localized: "vocello.error.generation_preparation_failed",
                defaultValue: "The on-device voice engine couldn't prepare the voice model. Try again; if it keeps failing, repair the model in Settings.",
                comment: "Error when the voice engine failed while loading or warming a model, before any take started.")
        case .generationLimit:
            return localization.string(localized: "vocello.error.generation_incomplete",
                defaultValue: "This take reached its generation limit before it finished, so the incomplete audio was not saved. Retry to generate a new take.",
                comment: "Studio error when a take reached the model's generation limit before it finished.")
        case .scriptTooLongForTake:
            return localization.string(localized: "vocello.error.generation_script_too_long",
                defaultValue: "This script is too long to speak in one take. Shorten it, or split it into shorter takes.",
                comment: "Studio error when a script is far too long for one take, refused before generation starts.")
        case .disallowedVoiceImitation:
            return localization.string(localized: "vocello.error.disallowed_voice_imitation",
                defaultValue: "Voice instructions cannot request celebrity imitation or impersonation of a real person. Describe vocal qualities instead.",
                comment: "Studio error when a Voice Design brief or delivery instruction asks to imitate a celebrity or real person.")
        case .noAudioProduced:
            return localization.string(localized: "vocello.error.generation_no_audio",
                defaultValue: "The model produced no audio for this script, so nothing was saved. Check that the script has words to speak, then retry.",
                comment: "Studio error when the model ended a take before producing any audio, typically for a script with nothing to speak (only punctuation or symbols).")
        case .audioSilentGap:
            return localization.string(localized: "vocello.error.audio_qc_silent_gap",
                defaultValue: "The generated audio contained an unusually long silent gap and was not saved. Retry to generate a new take.",
                comment: "Studio error when the audio-quality check found an unusually long silence.")
        case .audioNoSpeech:
            return localization.string(localized: "vocello.error.audio_qc_no_speech",
                defaultValue: "The generated audio did not contain usable speech and was not saved. Retry to generate a new take.",
                comment: "Studio error when the audio-quality check found no usable speech.")
        case .audioUnstable:
            return localization.string(localized: "vocello.error.audio_qc_unstable",
                defaultValue: "The generated audio was unstable or distorted and was not saved. Retry to generate a new take.",
                comment: "Studio error when the audio-quality check found unstable or distorted audio.")
        case .audioQualityRejected:
            return localization.string(localized: "vocello.error.audio_qc_rejected",
                defaultValue: "The generated audio did not pass its mandatory quality check and was not saved. Retry to generate a new take.",
                comment: "Studio error when the mandatory audio-quality check rejected a take.")
        case .insufficientMemory:
            return localization.string(localized: "vocello.error.insufficient_memory",
                defaultValue: "Vocello needs more available memory before loading this model. Close background apps and try again.",
                comment: "Error when too little memory was free to load a voice model.")
        case .engineNotReady:
            return localization.string(localized: "vocello.error.engine_not_ready",
                defaultValue: "The voice engine is still starting. Try again in a moment.",
                comment: "Error when generation was requested before the voice engine finished starting.")
        case .engineBusy:
            return localization.string(localized: "vocello.error.engine_busy",
                defaultValue: "The voice engine is busy with another take or freeing memory. Wait for it to finish, then try again.",
                comment: "Error when a take was requested while another take was generating or the app was freeing memory. Nothing was lost; retrying once the engine is idle succeeds.")
        case .engineReleasingMemory:
            return localization.string(localized: "vocello.error.engine_releasing_memory",
                defaultValue: "The voice engine started freeing memory before this take could begin. Wait a moment, then try again.",
                comment: "Error when the app began freeing memory just as a take was about to start, so the take was not started. Nothing was lost; retrying shortly succeeds.")
        case .savedVoiceStoreBusy:
            return savedVoicesStoreBusy
        case .modelUnavailable:
            return localization.string(localized: "vocello.error.model_unavailable",
                defaultValue: "This voice model is missing or incomplete. Repair or reinstall it in Settings.",
                comment: "Error when the installed voice model files are missing or incomplete.")
        case .referenceAudioMissing:
            return localization.string(localized: "vocello.error.reference_audio_missing",
                defaultValue: "The reference audio file is no longer available. Choose it again.",
                comment: "Voice Cloning error when the reference audio file was moved or deleted.")
        case .referenceAudioUnsupported:
            return localization.string(localized: "vocello.error.reference_audio_unsupported",
                defaultValue: "This audio format can't be used as a reference. Choose another audio file.",
                comment: "Voice Cloning error when the reference audio format cannot be decoded.")
        case .referenceAudioTooLong:
            return localization.string(localized: "vocello.error.reference_audio_too_long",
                defaultValue: "This reference audio is too long or too large to prepare. Choose a shorter clip.",
                comment: "Voice Cloning error when the reference audio exceeds the preparation limits.")
        case .referenceAudioUnreadable:
            return localization.string(localized: "vocello.error.reference_audio_unreadable",
                defaultValue: "Vocello couldn't read this reference audio. Choose another audio file.",
                comment: "Voice Cloning error when the reference audio could not be read.")
        case .referenceAudioSilent:
            return localization.string(localized: "vocello.error.reference_audio_silent",
                defaultValue: "This reference audio is silent. Choose another clip.",
                comment: "Voice Cloning error when the reference audio holds no audible sound.")
        case .storageFull:
            return localization.string(localized: "vocello.error.storage_full",
                defaultValue: "There isn't enough storage space to save this take. Free up space, then try again.",
                comment: "Error when the device ran out of storage while saving a take.")
        case .storageUnavailable:
            return localization.string(localized: "vocello.error.storage_unavailable",
                defaultValue: "Vocello couldn't write the audio file. Check that the output folder is available, then try again.",
                comment: "Error when the app could not create or write an audio file.")
        }
    }

    /// U23: Studio notice when the app stopped a take on its own to free memory
    /// (the critical memory guard, an iPhone memory warning or the engine's
    /// critical memory trim), never for a Stop the user pressed.
    var generationStoppedToFreeMemory: String {
        localization.string(localized: "vocello.error.generation_stopped_memory_pressure",
            defaultValue: "Vocello stopped this take to free memory, so it was not saved. Close other apps, then try again.",
            comment: "Studio notice, also announced to VoiceOver, when the app stopped a take on its own because the device ran critically low on memory (not a Stop the user pressed). The unfinished take was discarded, never saved to History.")
    }

    func cancellationCouldNotFinish(details: String) -> String {
        let format = localization.string(localized: "vocello.error.cancellation_not_finished",
            defaultValue: "Cancellation could not finish safely: %1$@",
            comment: "Studio error. The substitution explains why the engine cancellation barrier failed."
        )
        return localization.format(format, details)
    }

    /// Studio notice shown on return after leaving the foreground cancelled a
    /// short-form take (PA-15). The take is discarded, never saved to History.
    var backgroundTakeStopped: String {
        localization.string(localized: "vocello.presentation.backgroundTakeStopped",
            defaultValue: "Generation stopped when Vocello left the screen. The unfinished take was discarded.",
            comment: "Studio notice shown when the user returns after leaving the app (Home, app switch or lock) stopped a take. The unfinished audio was deleted and is not in History."
        )
    }

    /// Studio notice shown on return after leaving the foreground stopped a
    /// long-form project (PA-15). Completed segments are kept for Resume.
    var backgroundLongFormStopped: String {
        localization.string(localized: "vocello.presentation.backgroundLongFormStopped",
            defaultValue: "Long-form stopped when Vocello left the screen. Finished segments are kept; choose Resume project to continue.",
            comment: "Studio notice shown when the user returns after leaving the app stopped a long-form project. 'Resume project' must match the translated Resume project button label."
        )
    }

    // MARK: VoiceOver generation announcements (PA-20, IOS-12)

    var announceGenerationStarted: String {
        localization.string(localized: "vocello.presentation.announceGenerationStarted", defaultValue: "Generating take.",
               comment: "VoiceOver announcement when a Studio take or long-form project starts generating.")
    }

    var announceTakeReady: String {
        localization.string(localized: "vocello.presentation.announceTakeReady", defaultValue: "Take ready.",
               comment: "VoiceOver announcement when a Studio take or project is ready to play.")
    }

    func announceGenerationFailed(_ message: String) -> String {
        localization.format(localization.string(localized: "vocello.presentation.announceGenerationFailed",
            defaultValue: "Generation failed. %1$@",
            comment: "VoiceOver announcement when Studio generation failed; %1$@ is the localized error."), message)
    }

    var announceGenerationStopped: String {
        localization.string(localized: "vocello.presentation.announceGenerationStopped", defaultValue: "Generation stopped.",
               comment: "VoiceOver announcement when Studio generation was stopped.")
    }

    /// iPhone model inventory status for an installed model whose required
    /// files are missing (A9-04).
    func modelInstallationIncomplete(missingFileCount count: Int) -> String {
        let format = localization.string(localized: "vocello.models.installation_incomplete",
            defaultValue: "Installation incomplete: missing %lld required files.",
            comment: "Status under an iPhone voice model whose installed folder lacks required files; the count is how many files are missing. Repairing the model downloads them again."
        )
        return localization.format(format, count)
    }

    /// iPhone model inventory status when a listed model has no asset
    /// descriptor (A9-04; also the installer's copy).
    var modelDescriptorMissing: String {
        localization.string(localized: "vocello.ui.missingDescriptor", defaultValue: "Missing model descriptor.",
               comment: "iOS interface: Missing model descriptor.. Presentation only.")
    }

    /// Localized, path-free error copy for model download and installation failures.
    func modelDeliveryErrorMessage(_ error: Error, failureClass: ModelUpdateFailure? = nil) -> String {
        modelDeliveryErrorMessage(failureClass ?? ModelUpdateFailure.classify(error))
    }

    func modelDeliveryErrorMessage(_ failureClass: ModelUpdateFailure) -> String {
        switch failureClass {
        case .space:
            return localization.string(localized: "vocello.error.model_download_space",
                defaultValue: "Not enough storage space to download this model. Free up space and try again.",
                comment: "Model download failure when the device does not have enough free storage.")
        case .verification:
            return localization.string(localized: "vocello.error.model_download_verification",
                defaultValue: "The downloaded files could not be verified. Tap Retry to download again.",
                comment: "Model download failure when integrity or SHA-256 verification fails.")
        case .network:
            return localization.string(localized: "vocello.error.model_download_network",
                defaultValue: "The download couldn't complete over this network. Check your connection and try again.",
                comment: "Model download failure caused by a network or server error.")
        case .other:
            return localization.string(localized: "vocello.error.model_download_failed",
                defaultValue: "The model download couldn't finish. Tap Retry to try again.",
                comment: "Generic model download failure fallback without raw system error text.")
        }
    }

    /// Localized, path-free error copy when deleting an installed model's files fails on disk.
    var modelRemovalFailed: String {
        localization.string(localized: "vocello.error.model_removal_failed",
            defaultValue: "Couldn't remove this model's files. Try again.",
            comment: "Error copy when removing a downloaded model's files from disk fails.")
    }

    var modelDownloadStalled: String {
        localization.string(localized: "vocello.models.stalled",
            defaultValue: "No progress for 20 seconds.",
            comment: "Model download status suffix when no bytes have arrived for 20 seconds.")
    }

    /// Localized, privacy-safe retry reason mapped from `HuggingFaceDownloader.RetryReason`
    /// so neither macOS nor iOS exposes raw English `statusMessage` text during retries.
    func downloadRetryReasonDetail(_ reason: HuggingFaceDownloader.RetryReason) -> String? {
        switch reason {
        case .network:
            return localization.string(localized: "vocello.models.retry_reason.network",
                defaultValue: "Connection interrupted",
                comment: "Short retry reason when a model download retries after a dropped network connection.")
        case .http429:
            return localization.string(localized: "vocello.models.retry_reason.http_429",
                defaultValue: "Server rate limit reached",
                comment: "Short retry reason when a model download retries after an HTTP 429 rate-limit response.")
        case .http5xx, .httpOther:
            return localization.string(localized: "vocello.models.retry_reason.http_server",
                defaultValue: "Server temporarily unavailable",
                comment: "Short retry reason when a model download retries after a server HTTP error.")
        case .integrity:
            return localization.string(localized: "vocello.models.retry_reason.integrity",
                defaultValue: "File verification check failed",
                comment: "Short retry reason when a model download retries after a SHA-256 integrity mismatch.")
        case .rangeResponse, .shortRange, .chunkAssembly:
            return localization.string(localized: "vocello.models.retry_reason.stream_reset",
                defaultValue: "Download stream reset",
                comment: "Short retry reason when a model download retries after a partial range or chunk reset.")
        case .configuration:
            return localization.string(localized: "vocello.models.retry_reason.configuration",
                defaultValue: "Download setup error",
                comment: "Short retry reason when a model download retries after a transfer setup failure.")
        case .cancelled:
            return nil
        }
    }

    var modelDeliveryPersistenceFailed: String {
        localization.string(localized: "vocello.models.delivery_persistence_failed",
            defaultValue: "Vocello couldn’t save the model download status. Check the available storage.",
            comment: "Model download status shown when saving the final transfer state to disk fails.")
    }

    var modelCancelPersistenceFailed: String {
        localization.string(localized: "vocello.models.cancel_persistence_failed",
            defaultValue: "Vocello couldn't save the cancellation state. The download and staged files were preserved. Retry Cancel after checking available storage.",
            comment: "Model download status shown when saving cancellation state to disk fails.")
    }

    var modelCancelReconciliationFailed: String {
        localization.string(localized: "vocello.models.cancel_reconciliation_failed",
            defaultValue: "Vocello couldn't reconcile a model that completed during cancellation. The installed files were preserved. Restart Vocello before retrying.",
            comment: "Model download status shown when reconciling a model that finished installing during cancellation fails.")
    }

    func downloadReusedShared(_ formattedBytes: String) -> String {
        let format = localization.string(localized: "vocello.models.reused_shared",
            defaultValue: "%1$@ already installed",
            comment: "Model download progress note explaining preverified shared bytes already on device; %1$@ is the formatted byte size."
        )
        return localization.format(format, formattedBytes)
    }

    /// Representative plural contract. Product surfaces can adopt the same
    /// pattern without concatenating independently localized fragments.
    func readyModelCount(_ count: Int) -> String {
        let format = localization.string(localized: "vocello.models.ready_count",
            defaultValue: "%lld models ready",
            comment: "Summary count of installed on-device voice models."
        )
        return localization.format(format, count)
    }
}

// Default-locale callers retain their existing interface.
extension VocelloPresentationText {
    static var downloadFinishing: String { Self().downloadFinishing }
    static var longFormGuidance: String { Self().longFormGuidance }
    static var longFormLimit: String { Self().longFormLimit }
    static var preparingLongForm: String { Self().preparingLongForm }
    static var done: String { Self().done }
    static var oldSegmentQC: String { Self().oldSegmentQC }
    static var segmentNotInProject: String { Self().segmentNotInProject }
    static var exportRecoveryFiles: String { Self().exportRecoveryFiles }
    static var longFormRecoveryDetail: String { Self().longFormRecoveryDetail }
    static var longFormSegmentHistoryFailed: String { Self().longFormSegmentHistoryFailed }
    static var historyUnqueuedTitle: String { Self().historyUnqueuedTitle }
    static var historyUnqueuedDetail: String { Self().historyUnqueuedDetail }
    static var retryHistorySave: String { Self().retryHistorySave }
    static var exportAudio: String { Self().exportAudio }
    static var dismissPlayerDetail: String { Self().dismissPlayerDetail }
    static var longFormSaveFailed: String { Self().longFormSaveFailed }
    static var longFormRecoveryRequired: String { Self().longFormRecoveryRequired }
    static var longFormAcceptanceInterrupted: String { Self().longFormAcceptanceInterrupted }
    static var longFormSegmentGenerated: String { Self().longFormSegmentGenerated }
    static var importReferenceAudioTitle: String { Self().importReferenceAudioTitle }
    static var importReferenceAudioDetail: String { Self().importReferenceAudioDetail }
    static var referenceLanguageTitle: String { Self().referenceLanguageTitle }
    static var referenceLanguageConfirmation: String { Self().referenceLanguageConfirmation }
    static var referenceLanguageDetail: String { Self().referenceLanguageDetail }
    static var referenceLanguagePlaceholder: String { Self().referenceLanguagePlaceholder }
    static var generatedReferenceTranscriptNotice: String { Self().generatedReferenceTranscriptNotice }
    static var reviewReferenceTranscript: String { Self().reviewReferenceTranscript }
    static var useAudioOnly: String { Self().useAudioOnly }
    static var useAudioOnlyHint: String { Self().useAudioOnlyHint }
    static var cloningConsentRequired: String { Self().cloningConsentRequired }
    static var referenceAudioRequired: String { Self().referenceAudioRequired }
    static func playerSubtitle(_ subtitle: String, duration: String) -> String { Self().playerSubtitle(subtitle, duration: duration) }
    static func downloadedBytes(_ bytes: String) -> String { Self().downloadedBytes(bytes) }
    static func downloadTransfer(_ percent: Int, completed: String, total: String) -> String { Self().downloadTransfer(percent, completed: completed, total: total) }
    static func downloadAccessibility(_ percent: Int, completed: Int64, total: Int64) -> String { Self().downloadAccessibility(percent, completed: completed, total: total) }
    static func downloadRemaining(_ seconds: Int) -> String { Self().downloadRemaining(seconds) }
    static func downloadRetry(_ count: Int) -> String { Self().downloadRetry(count) }
    static func downloadRetryReason(_ count: Int, reason: String) -> String { Self().downloadRetryReason(count, reason: reason) }
    static func charactersRemaining(_ count: Int) -> String { Self().charactersRemaining(count) }
    static func shortenScript(_ limit: Int) -> String { Self().shortenScript(limit) }
    static func shortenScriptTitle(_ limit: Int) -> String { Self().shortenScriptTitle(limit) }
    static func regeneratingSegment(_ number: Int, total: Int) -> String { Self().regeneratingSegment(number, total: total) }
    static func reusingSegment(_ number: Int, total: Int) -> String { Self().reusingSegment(number, total: total) }
    static func generatingSegment(_ number: Int, total: Int) -> String { Self().generatingSegment(number, total: total) }
    static func coolingDownBeforeSegment(_ number: Int, total: Int) -> String { Self().coolingDownBeforeSegment(number, total: total) }
    static func generatedSegmentPending(_ number: Int, total: Int) -> String { Self().generatedSegmentPending(number, total: total) }
    static func joiningSegments(_ count: Int) -> String { Self().joiningSegments(count) }
    static func segmentQCRejected(_ number: Int) -> String { Self().segmentQCRejected(number) }
    static func segmentMissing(_ number: Int) -> String { Self().segmentMissing(number) }
    static func recoveryExportFailure(_ count: Int) -> String { Self().recoveryExportFailure(count) }
    static func status(_ status: Status) -> String { Self().status(status) }
    static func enrollmentTranscriptionStatus(
        _ status: EnrollmentTranscriptionStatus
    ) -> String { Self().enrollmentTranscriptionStatus(status) }
    static func installModel(named modelName: String) -> String { Self().installModel(named: modelName) }
    static func longFormPlanningFailed(details: String) -> String { Self().longFormPlanningFailed(details: details) }
    static func cancellationCouldNotFinish(details: String) -> String { Self().cancellationCouldNotFinish(details: details) }
    static var backgroundTakeStopped: String { Self().backgroundTakeStopped }
    static var backgroundLongFormStopped: String { Self().backgroundLongFormStopped }
    static func readyModelCount(_ count: Int) -> String { Self().readyModelCount(count) }
}
