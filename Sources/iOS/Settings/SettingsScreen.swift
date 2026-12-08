import SwiftUI
import UIKit
import UniformTypeIdentifiers
import QwenVoiceCore
import VocelloiOSPolicies

/// Typed Settings copy shared by the hub and its destinations.
@MainActor enum IOSSettingsText {
    static var appLanguage: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.appLanguage", defaultValue: "App Language",
            comment: "Language of the interface, not generated speech.")
    }
    static var appLanguageDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.appLanguageDetail",
            defaultValue: "Changes the app interface, not the language of generated speech.",
            comment: "Explains the separate interface language preference.")
    }
    static var systemLanguage: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.systemLanguage", defaultValue: "System Default",
            comment: "Follow the operating system's preferred app language.")
    }
    static var builtIn: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.builtIn", defaultValue: "Built-in Voice",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var design: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.design", defaultValue: "Voice Design",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var clone: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.clone", defaultValue: "Voice Cloning",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var overview: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.overview", defaultValue: "Overview",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var studioModels: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.studioModels", defaultValue: "Studio Models",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var modelsDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.modelsDetail", defaultValue: "One private, on-device model powers each Studio mode. Install only the modes you use.",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var noModelFiles: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.noModelFiles", defaultValue: "No model files",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var install: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.install", defaultValue: "Install",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var remove: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.remove", defaultValue: "Remove",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var update: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.update", defaultValue: "Update",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var repair: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.repair", defaultValue: "Repair",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var retry: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.retry", defaultValue: "Retry",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var cancel: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.cancel", defaultValue: "Cancel",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var cancelDownload: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.cancelDownload", defaultValue: "Cancel download",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var cancelDownloadTitle: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.cancelDownloadTitle", defaultValue: "Cancel download?",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var cancelDownloadConfirm: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.cancelDownloadConfirm", defaultValue: "Cancel Download",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var keepDownload: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.keepDownload", defaultValue: "Keep Download",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static func downloadModelTitle(_ name: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.downloadModelTitle", defaultValue: "Download %1$@?",
               comment: "Voice Models confirmation before a model download starts (RF-41); substitution is the localized model name."), name)
    }
    static func downloadModelDetailWiFi(_ size: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.downloadModelDetailWiFi", defaultValue: "The download is up to %1$@ and uses Wi-Fi only.",
               comment: "Voice Models download confirmation while Download over cellular is off (RF-41); substitution is a formatted size such as 2.05 GB."), size)
    }
    static func downloadModelDetailCellular(_ size: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.downloadModelDetailCellular", defaultValue: "The download is up to %1$@ and can use Wi-Fi or cellular data.",
               comment: "Voice Models download confirmation while Download over cellular is on (RF-41); substitution is a formatted size such as 2.05 GB."), size)
    }
    static var cancelDownloadDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.cancelDownloadDetail", defaultValue: "Canceling removes the downloaded data. You can download it again from scratch.",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    /// A5-01: the engine was generating, running a long-form project, or loading
    /// a model, so a removal kept the model's files.
    static var removeModelBusyTitle: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.removeModelBusyTitle", defaultValue: "Generation in Progress",
               comment: "Alert title when a voice model cannot be removed because a generation or model load is running. Presentation only.")
    }
    static var removeModelBusyMessage: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.removeModelBusyMessage",
               defaultValue: "Wait for the current generation to finish, or cancel it, before removing a model.",
               comment: "Alert message when a voice model cannot be removed because a generation or model load is running; nothing was removed. Presentation only.")
    }
    static var checking: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.checking", defaultValue: "Checking…",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var notInstalled: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.notInstalled", defaultValue: "Not Installed",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var updateAvailable: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.updateAvailable", defaultValue: "Update Available",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var updateRequired: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.updateRequired", defaultValue: "Update Required",
               comment: "Voice Models row status when the mode's model from an earlier Vocello must be replaced by the current one (RF-59); localized display only.")
    }
    static func updateModelTitle(_ name: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.updateModelTitle", defaultValue: "Update %1$@?",
               comment: "Voice Models confirmation before the update of one model starts (RF-59, RF-41 Guideline 4.2.3(ii)); %1$@ is the localized mode name."), name)
    }
    static var modelUpdatePromptTitle: String {
        IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.promptTitle", defaultValue: "Update Voice Models?",
               comment: "iOS alert asking before the model update downloads (RF-59, RF-41 Guideline 4.2.3(ii)). Presentation only.")
    }
    static var modelUpdatePromptReason: String {
        IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.promptReason", defaultValue: "Vocello now uses one improved model per mode. Your earlier models are replaced, then removed.",
               comment: "iOS model update alert, first paragraph (RF-59); followed by the download size and network line. Presentation only.")
    }
    static var modelUpdatePromptReasonLowSpace: String {
        IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.promptReasonLowSpace", defaultValue: "Vocello now uses one improved model per mode. To make room, your earlier models are removed first.",
               comment: "iOS model update alert, first paragraph when the phone lacks space to keep the earlier models during the update (RF-59). Presentation only.")
    }
    static var modelUpdateConfirm: String {
        IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.update", defaultValue: "Update",
               comment: "iOS model update alert button that starts the update (RF-59). Presentation only.")
    }
    static var modelUpdateLater: String {
        IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.later", defaultValue: "Later",
               comment: "iOS model update alert button that leaves the update for later (RF-59). Presentation only.")
    }
    static var modelUpdateBannerTitle: String {
        IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.bannerTitle", defaultValue: "Updating Voice Models",
               comment: "iOS banner title while the model update runs (RF-59). Presentation only.")
    }
    static func modelUpdateBannerProgress(_ completed: String, _ total: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.bannerProgress", defaultValue: "%1$@ of %2$@ ready. Generation in a mode resumes as soon as its model is ready.",
               comment: "iOS banner detail while the model update runs (RF-59); %1$@ models done, %2$@ total. Presentation only."), completed, total)
    }
    static var modelUpdateDoneTitle: String {
        IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.doneTitle", defaultValue: "Voice Models Updated",
               comment: "iOS banner title once every model is updated (RF-59). Presentation only.")
    }
    static func modelUpdateDoneMessage(_ size: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.ios.modelUpdate.doneMessage", defaultValue: "Your earlier models were removed, freeing %1$@.",
               comment: "iOS banner detail once every model is updated (RF-59); %1$@ is the disk space freed, already formatted."), size)
    }
    static var repairNeeded: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.repairNeeded", defaultValue: "Repair Needed",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var retryNeeded: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.retryNeeded", defaultValue: "Retry Needed",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var queued: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.queued", defaultValue: "Queued",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    /// Model downloads use cellular only after the opt-in (RF-35): with it off, each
    /// request stays on Wi-Fi, so a waiting download waits for Wi-Fi (PA-21, IOS-08).
    static var waitingForWiFi: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.waitingForWiFi", defaultValue: "Waiting for Wi-Fi",
               comment: "Model download status: the transfer is paused until the phone is on Wi-Fi. Shown while Download over cellular is off.")
    }
    static var waitingForConnection: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.waitingForConnection", defaultValue: "Waiting for a connection",
               comment: "Model download status while Download over cellular is on: the transfer is paused until a network is available.")
    }
    static var downloadsNeedWiFi: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.downloadsNeedWiFi", defaultValue: "Models download over Wi-Fi only. On cellular, a download waits until you're back on Wi-Fi.",
               comment: "Explains before and during a model download that models download over Wi-Fi only; on cellular the download waits. Presentation only.")
    }
    static var cellularDownloads: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.cellularDownloads", defaultValue: "Download over cellular",
               comment: "Voice Models switch (RF-35): lets model downloads use cellular data. Off by default.")
    }
    static var cellularDownloadsDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.cellularDownloadsDetail", defaultValue: "About 2.2 GB per model, which may count against your data plan. A change applies to downloads you start afterwards.",
               comment: "Subtitle of the Download over cellular switch: the data cost, and that turning it on or off applies to downloads started afterwards.")
    }
    static var cellularDownloadsAllowed: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.cellularDownloadsAllowed", defaultValue: "Models download over Wi-Fi or cellular data.",
               comment: "Voice Models notice while the Download over cellular switch is on.")
    }
    static var cellularWaitingNotice: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.cellularWaitingNotice", defaultValue: "The download continues when a network is available. One started before you allowed cellular data waits for Wi-Fi.",
               comment: "Detail of a model download waiting for a connection while Download over cellular is on; a download started before the switch keeps waiting for Wi-Fi.")
    }
    static var finishing: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.finishing", defaultValue: "Finishing",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var downloading: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.downloading", defaultValue: "Downloading",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var retrying: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.retrying", defaultValue: "Retrying",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var verifying: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.verifying", defaultValue: "Verifying",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var installing: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.installing", defaultValue: "Installing",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var cancelling: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.cancelling", defaultValue: "Cancelling",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var removing: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.removing", defaultValue: "Removing",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var severalGB: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.severalGB", defaultValue: "several GB",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var onDeviceModel: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.onDeviceModel", defaultValue: "On-device model",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var on: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.on", defaultValue: "On",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static var off: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.off", defaultValue: "Off",
               comment: "Settings and model management presentation; no change to stored identities.")
    }
    static func storageUsed(_ value: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.storageUsed",
            defaultValue: "%@ used", comment: "Settings formatted presentation; preserve all substitutions."), value)
    }
    static func modelStatus(_ value: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.modelStatus",
            defaultValue: "%@ model status", comment: "Settings formatted presentation; preserve all substitutions."), value)
    }
    static func modelAction(_ first: String, _ second: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.modelAction",
            defaultValue: "%1$@ %2$@ model", comment: "Settings formatted presentation; preserve all substitutions."), first, second)
    }
    static func modelProgress(_ value: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.modelProgress",
            defaultValue: "%@ model download progress", comment: "Settings formatted presentation; preserve all substitutions."), value)
    }
    static func modelSetup(_ value: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.modelSetup",
            defaultValue: "%@ model setup in progress", comment: "Settings formatted presentation; preserve all substitutions."), value)
    }
    static func modeName(_ mode: GenerationMode) -> String {
        switch mode {
        case .custom: builtIn
        case .design: design
        case .clone: clone
        }
    }

    static var title: String { IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.title", defaultValue: "Settings") }
    static var modelsIntro: String { IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.modelsIntro", defaultValue: "Manage your voice models and where finished audio is saved.") }
    static var accessibilityIntro: String { IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.accessibilityIntro", defaultValue: "Adapt Vocello’s interface to your accessibility preferences.") }
    static var tagline: String { IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.tagline", defaultValue: "Your voice, locally.") }
    static func versionIdentity(_ version: String, build: String) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.polish.versionIdentity",
            defaultValue: "Version %1$@ (%2$@)", comment: "Installed app version and build; never hardcode release numbers."), version, build)
    }

    static var audio: String { IOSAppLanguage.shared.presentation.settingsAudio }
    static var audioSummary: String { IOSAppLanguage.shared.presentation.settingsAudioSummary }
    static var modelsFiles: String { IOSAppLanguage.shared.presentation.settingsModelsFiles }
    static var modelsFilesSummary: String { IOSAppLanguage.shared.presentation.settingsModelsFilesSummary }
    static var privacyPermissions: String { IOSAppLanguage.shared.presentation.settingsPrivacyPermissions }
    static var privacyPermissionsSummary: String { IOSAppLanguage.shared.presentation.settingsPrivacyPermissionsSummary }
    static var accessibility: String { IOSAppLanguage.shared.presentation.settingsAccessibility }
    static var accessibilitySummary: String { IOSAppLanguage.shared.presentation.settingsAccessibilitySummary }
    static var about: String { IOSAppLanguage.shared.presentation.settingsAbout }
    static var aboutSummary: String { IOSAppLanguage.shared.presentation.settingsAboutSummary }
    static var back: String { IOSAppLanguage.shared.presentation.settingsBack }
    static var backModelsFiles: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.backModelsFiles", defaultValue: "Back to Models & Files",
               comment: "Settings backModelsFiles; preserve product and consent meaning.")
    }
    static var backAbout: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.backAbout", defaultValue: "Back to About",
               comment: "Settings backAbout; preserve product and consent meaning.")
    }
    static var historyOnly: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.historyOnly", defaultValue: "History only",
               comment: "Settings historyOnly; preserve product and consent meaning.")
    }
    static var autoPlay: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.autoPlay", defaultValue: "Play generated audio",
               comment: "Settings autoPlay; preserve product and consent meaning.")
    }
    static var autoPlayDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.autoPlayDetail", defaultValue: "Automatically play each finished take.",
               comment: "Settings autoPlayDetail; preserve product and consent meaning.")
    }
    static var voiceModels: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.voiceModels", defaultValue: "Voice Models",
               comment: "Settings voiceModels; preserve product and consent meaning.")
    }
    static var voiceModelsDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.voiceModelsDetail", defaultValue: "One private model per Studio mode.",
               comment: "Settings voiceModelsDetail; preserve product and consent meaning.")
    }
    static var voiceModelsHint: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.voiceModelsHint", defaultValue: "Opens Voice Models",
               comment: "Settings voiceModelsHint; preserve product and consent meaning.")
    }
    static var savedOutputs: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputs", defaultValue: "Saved outputs",
               comment: "Settings savedOutputs; preserve product and consent meaning.")
    }
    static var savedOutputsDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputsDetail", defaultValue: "History or a folder in Files.",
               comment: "Settings savedOutputsDetail; preserve product and consent meaning.")
    }
    static var savedOutputsHint: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputsHint", defaultValue: "Opens saved output options",
               comment: "Settings savedOutputsHint; preserve product and consent meaning.")
    }
    static var keepInHistory: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.keepInHistory", defaultValue: "Keep in History",
               comment: "Settings keepInHistory; preserve product and consent meaning.")
    }
    static var chooseFolder: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.chooseFolder", defaultValue: "Choose Files folder…",
               comment: "Settings chooseFolder; preserve product and consent meaning.")
    }
    static var savedOutputsFolderUnavailable: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputsFolderUnavailable",
               defaultValue: "Vocello can’t open this folder anymore. Choose it again.",
               comment: "Saved outputs row when the chosen Files folder can no longer be opened; takes stay in History.")
    }
    static var savedOutputsCopyFailed: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputsCopyFailed",
               defaultValue: "The last take wasn’t copied to this folder. Choose it again.",
               comment: "Saved outputs row when the last automatic copy into the chosen Files folder failed.")
    }
    static var savedOutputsAccessUnverified: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputsAccessUnverified",
               defaultValue: "Purchase access was still being checked, so the last take stayed in History. Export it from History.",
               comment: "Saved outputs row when a Design or Clone take finished before purchase access was verified, so it was not copied to the folder.")
    }
    static var savedOutputsFolderFailedTitle: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputsFolderFailedTitle",
               defaultValue: "Couldn’t use this folder",
               comment: "Alert title when the folder picked for saved outputs cannot be kept.")
    }
    static var savedOutputsFolderFailedMessage: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.savedOutputsFolderFailedMessage",
               defaultValue: "Choose another folder in Files. Takes stay in History.",
               comment: "Alert message when the folder picked for saved outputs cannot be kept.")
    }
    static var reduceMotion: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.reduceMotion", defaultValue: "Reduce Motion",
               comment: "Settings reduceMotion; preserve product and consent meaning.")
    }
    static var reduceMotionDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.reduceMotionDetail", defaultValue: "Use simpler transitions and movement.",
               comment: "Settings reduceMotionDetail; preserve product and consent meaning.")
    }
    static var reduceTransparency: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.reduceTransparency", defaultValue: "Reduce Transparency",
               comment: "Settings reduceTransparency; preserve product and consent meaning.")
    }
    static var reduceTransparencyDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.reduceTransparencyDetail", defaultValue: "Use more opaque navigation surfaces.",
               comment: "Settings reduceTransparencyDetail; preserve product and consent meaning.")
    }
    static var cloneConsent: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.cloneConsent", defaultValue: "I own or have permission to clone the voices I use",
               comment: "Settings cloneConsent; preserve product and consent meaning.")
    }
    static var cloneConsentDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.cloneConsentDetail", defaultValue: "Required for Voice Cloning.",
               comment: "Settings cloneConsentDetail; preserve product and consent meaning.")
    }
    static var cloneConsentRevocation: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.cloneConsentRevocation", defaultValue: "Turning this off stops new voice cloning and saving. Existing saved voices stay on this device and can be deleted anytime in Voices.",
               comment: "Explains what happens when the voice-cloning consent toggle is turned off.")
    }
    static var cloneDisclosure: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.cloneDisclosure", defaultValue: "If you publish audio of a cloned real voice, disclose that it is AI-generated. Applicable laws or platform rules may require this disclosure.",
               comment: "Settings cloneDisclosure; preserve product and consent meaning.")
    }
    static var cloneDisclosureHint: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.cloneDisclosureHint", defaultValue: "AI-generated audio disclosure. If you publish audio of a cloned real voice, disclose that it is AI-generated. Applicable laws or platform rules may require this disclosure.",
               comment: "Settings cloneDisclosureHint; preserve product and consent meaning.")
    }
    static var watermarkTransparency: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.watermarkTransparency", defaultValue: "Generated speech carries an inaudible AudioSeal watermark and WAV metadata identifying it as Vocello audio, with no personal identifiers. Reference clips and live previews are not marked.",
               comment: "Settings transparency note explaining AudioSeal watermarking and WAV provenance metadata.")
    }
    static var privacyHint: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.privacyHint", defaultValue: "Opens the Vocello Privacy Policy",
               comment: "Settings privacyHint; preserve product and consent meaning.")
    }
    static var termsHint: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.termsHint", defaultValue: "Opens the Vocello Terms of Use",
               comment: "VoiceOver hint for the Settings Terms of Use row.")
    }
    static var reportIssue: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.reportIssue", defaultValue: "Report an Issue",
               comment: "Settings About row title for reporting bugs or AI misuse on the support page.")
    }
    static var reportIssueDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.reportIssueDetail", defaultValue: "Opens the support page to report a problem or misuse. Vocello never uploads audio or logs.",
               comment: "Settings About row subtitle explaining privacy-first issue and misuse reporting.")
    }
    static var reportIssueHint: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.reportIssueHint", defaultValue: "Opens the Vocello support and issue reporting page",
               comment: "VoiceOver hint for the Settings Report an Issue row.")
    }
    static var permissions: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.permissions", defaultValue: "Permissions",
               comment: "Settings permissions; preserve product and consent meaning.")
    }
    static var permissionsDetail: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.permissionsDetail", defaultValue: "Microphone and speech recognition.",
               comment: "Settings permissionsDetail; preserve product and consent meaning.")
    }
    static var systemSettings: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.systemSettings", defaultValue: "iOS Settings",
               comment: "Settings systemSettings; preserve product and consent meaning.")
    }
    static var permissionsHint: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.permissionsHint", defaultValue: "Leaves Vocello and opens iOS Settings",
               comment: "Settings permissionsHint; preserve product and consent meaning.")
    }
    static var version: String {
        IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.version", defaultValue: "Version",
               comment: "Settings version; preserve product and consent meaning.")
    }
    static func modelsReady(_ ready: Int, total: Int) -> String {
        IOSAppLanguage.shared.format(IOSAppLanguage.shared.localized(localized: "vocello.settings.refinement.modelsReady",
            defaultValue: "%d of %d ready", comment: "Installed model count out of total available models."), ready, total)
    }
}

@MainActor enum IOSSettingsCategory: String, nonisolated CaseIterable {
    case audio, appLanguage, modelsFiles, privacyPermissions, accessibility, about
    var title: String {
        switch self {
        case .audio: IOSSettingsText.audio
        case .appLanguage: IOSSettingsText.appLanguage
        case .modelsFiles: IOSSettingsText.modelsFiles
        case .privacyPermissions: IOSSettingsText.privacyPermissions
        case .accessibility: IOSSettingsText.accessibility
        case .about: IOSSettingsText.about
        }
    }
    var subtitle: String {
        switch self {
        case .audio: IOSSettingsText.audioSummary
        case .appLanguage: IOSSettingsText.appLanguageDetail
        case .modelsFiles: IOSSettingsText.modelsFilesSummary
        case .privacyPermissions: IOSSettingsText.privacyPermissionsSummary
        case .accessibility: IOSSettingsText.accessibilitySummary
        case .about: IOSSettingsText.aboutSummary
        }
    }
    var hint: String { subtitle }
    var symbol: String {
        switch self {
        case .audio: "waveform"
        case .appLanguage: "globe"
        case .modelsFiles: "internaldrive"
        case .privacyPermissions: "hand.raised"
        case .accessibility: "accessibility"
        case .about: "info.circle"
        }
    }
    var linkID: String { "iosSettings_\(rawValue)Row" }
    var screenID: String { "screen_settings_\(rawValue)" }
    var backID: String { "iosSettings_\(rawValue)BackButton" }
}

/// Pushed into the Settings tab's existing stack; never creates another navigation shell.
private struct IOSSettingsDetailPage<Content: View>: View {
    @Environment(\.iosDockHeight) private var dockHeight
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    let category: IOSSettingsCategory
    @ViewBuilder let content: Content

    var body: some View {
        @Bindable var appModel = appModel
        IOSStudioShellScreen(selectedTab: $appModel.tab, activeTab: .settings,
                             tint: IOSAppTab.settings.dockAccent(studioMode: .custom)) {
            IOSScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    HStack(spacing: 8) {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Theme.Text.primary)
                                .frame(width: 44, height: 44)
                                .background(Theme.Surface.panelMuted, in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(IOSSettingsText.back)
                        .accessibilityIdentifier(category.backID)
                        Text(category.title)
                            .font(.headline)
                            .foregroundStyle(Theme.Text.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier(category.screenID)
                        Spacer(minLength: 0)
                    }
                    content
                }
                .padding(.horizontal, Theme.Spacing.lg)
                .padding(.top, Theme.Spacing.md)
                .padding(.bottom, max(IOSStudioShellMetrics.dockFadeHeight, dockHeight) + Theme.Spacing.lg)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}


/// Compact Settings hub using the existing tab shell and grouped destinations.
struct SettingsScreen: View {
    @Environment(\.iosDockHeight) private var dockHeight
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(AppModel.self) private var appModel
    @Environment(ModelManagerViewModel.self) private var modelManager
    @Environment(\.openURL) private var openURL
    @Environment(\.iosTabIsActive) private var isTabActive

    @AppStorage("autoPlay") private var autoPlay = true
    @AppStorage(VoiceCloningConsentPolicy.recordedConsentDefaultsKey) private var cloneConsentAcknowledged = false
    @AppStorage(IOSAppDefaults.reduceMotionEnabledKey) private var reduceMotionEnabled = false
    @AppStorage(IOSAppDefaults.reduceTransparencyEnabledKey) private var reduceTransparencyEnabled = false
    @AppStorage(IOSSavedOutputsDestination.displayNameKey) private var savedOutputsName = ""
    @AppStorage(IOSSavedOutputsDestination.exportIssueKey) private var savedOutputsIssue = ""

    @State private var isSavedOutputsDialogPresented = false
    @State private var isFolderPickerPresented = false
    @State private var isSavedOutputsFolderFailurePresented = false
    @State private var isExportPurchasePresented = false
    /// PA-30: audio earlier History clears left, offered once in Models & Files.
    @State private var leftoverAudio: IOSLeftoverAudioAnalysis.Leftovers?
    @State private var isLeftoverAudioConfirmationPresented = false
    @State private var isRemovingLeftoverAudio = false
    @State private var isLeftoverAudioFailurePresented = false
    @State private var leftoverAudioFailureMessage = ""

    private var readyModelCount: Int {
        TTSModel.all.reduce(into: 0) { total, model in
            switch effectiveStatus(for: model) {
            case .installed, .updateAvailable:
                total += 1
            default:
                break
            }
        }
    }

    private var modelReadinessSummary: String {
        IOSSettingsText.modelsReady(readyModelCount, total: TTSModel.all.count)
    }

    private var savedOutputsSummary: String {
        savedOutputsName.isEmpty ? IOSSettingsText.historyOnly : savedOutputsName
    }

    /// IOS-25: the last automatic copy's failure, shown on the row with a
    /// warning symbol until a copy lands or the folder changes.
    private var savedOutputsIssueMessage: String? {
        switch IOSSavedOutputsDestination.ExportIssue(rawValue: savedOutputsIssue) {
        case .folderUnavailable: IOSSettingsText.savedOutputsFolderUnavailable
        case .copyFailed: IOSSettingsText.savedOutputsCopyFailed
        case .accessUnverified: IOSSettingsText.savedOutputsAccessUnverified
        case nil: nil
        }
    }

    var body: some View {
        @Bindable var appModel = appModel

        IOSStudioShellScreen(
            selectedTab: $appModel.tab,
            activeTab: .settings,
            tint: IOSAppTab.settings.dockAccent(studioMode: .custom)
        ) {
            IOSScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    Text(IOSSettingsText.title)
                        .font(.headline)
                        .foregroundStyle(Theme.Text.primary)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("iosSettings_title")
                    IOSSettingsSection {
                        categoryLink(.audio) { audioSection }
                        IOSSettingsDivider()
                        categoryLink(.appLanguage) { appLanguageSection }
                        IOSSettingsDivider()
                        NavigationLink(value: IOSSettingsModelNavigation.Destination.modelsAndFiles) {
                            categoryLabel(.modelsFiles)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("iosSettings_modelsFilesRow")
                        .accessibilityLabel(IOSSettingsCategory.modelsFiles.title)
                        .accessibilityValue(modelReadinessSummary)
                        .accessibilityHint(IOSSettingsCategory.modelsFiles.hint)
                    }
                    exportPurchaseSection
                    IOSSettingsSection {
                        categoryLink(.privacyPermissions) { privacySection }
                        IOSSettingsDivider()
                        categoryLink(.accessibility) { accessibilitySection }
                        IOSSettingsDivider()
                        categoryLink(.about) { aboutSection }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("screen_settings")
                .padding(.horizontal, Theme.Spacing.lg)
                .padding(.top, Theme.Spacing.md)
                .padding(.bottom, max(IOSStudioShellMetrics.dockFadeHeight, dockHeight) + Theme.Spacing.lg)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $isExportPurchasePresented) { IOSExportPurchaseSheet() }
        .navigationDestination(for: IOSSettingsModelNavigation.Destination.self) { destination in
            switch destination {
            case .modelsAndFiles: modelsAndFilesDestination
            case .voiceModels: VoiceModelsScreen()
            }
        }
        .task(id: isTabActive) {
            guard isTabActive else { return }
            await modelManager.refresh()
        }
    }

    private func categoryLink<Content: View>(
        _ category: IOSSettingsCategory, @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationLink {
            IOSSettingsDetailPage(category: category, content: content)
        } label: {
            categoryLabel(category)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(category.linkID)
        .accessibilityLabel(category.title)
        .accessibilityValue(categorySummary(category))
        .accessibilityHint(category.hint)
    }

    private func categoryLabel(_ category: IOSSettingsCategory) -> some View {
        IOSSettingsNavigationRow(symbol: category.symbol, title: category.title,
                                 subtitle: categorySummary(category), value: "")
    }

    private func categorySummary(_ category: IOSSettingsCategory) -> String {
        switch category {
        case .appLanguage: selectedLanguageName
        case .modelsFiles: modelReadinessSummary
        case .about: IOSSettingsText.versionIdentity(IOSSettingsSupportInfo.version, build: IOSSettingsSupportInfo.build)
        case .audio, .privacyPermissions, .accessibility: category.subtitle
        }
    }

    private var selectedLanguageName: String {
        IOSUILanguage(rawValue: IOSAppLanguage.shared.selection)?.nativeName ?? IOSSettingsText.systemLanguage
    }

    private var appLanguageSection: some View {
        IOSSettingsSection {
            appLanguageOption(IOSAppLanguage.system, name: IOSSettingsText.systemLanguage)
            ForEach(IOSAppLanguage.shared.availableLanguages, id: \.rawValue) { language in
                IOSSettingsDivider()
                appLanguageOption(language.rawValue, name: language.nativeName)
            }
        }
    }

    private func appLanguageOption(_ identifier: String, name: String) -> some View {
        let selected = IOSAppLanguage.shared.selection == identifier
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout())
        return Button { IOSAppLanguage.shared.select(identifier) } label: {
            layout {
                Text(verbatim: name)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Spacing.sm)
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .font(.body)
            .foregroundStyle(Theme.Text.primary)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .padding(Theme.Spacing.md)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("iosSettings_appLanguageOption_\(identifier)")
    }

    private var modelsAndFilesDestination: some View {
        IOSSettingsDetailPage(category: .modelsFiles) { modelsAndFilesSection }
        .confirmationDialog(
            IOSSettingsText.savedOutputs,
            isPresented: $isSavedOutputsDialogPresented,
            titleVisibility: .visible
        ) {
            Button(IOSSettingsText.keepInHistory) { IOSSavedOutputsDestination.clearFolder() }
            Button(IOSSettingsText.chooseFolder) { isFolderPickerPresented = true }
            Button(IOSSettingsText.cancel, role: .cancel) {}
        } message: {
            Text(IOSAppLanguage.shared.presentation.exportFolderDetail)
        }
        .fileImporter(
            isPresented: $isFolderPickerPresented,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            // IOS-25: a folder that cannot be kept is reported, not dropped.
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    try IOSSavedOutputsDestination.setFolder(url)
                } catch {
                    isSavedOutputsFolderFailurePresented = true
                }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    isSavedOutputsFolderFailurePresented = true
                }
            }
        }
        .alert(IOSSettingsText.savedOutputsFolderFailedTitle, isPresented: $isSavedOutputsFolderFailurePresented) {
            Button(IOSInterfaceText.ok, role: .cancel) {}
                .accessibilityIdentifier("iosSettings_savedOutputsFolderFailureDismiss")
        } message: {
            Text(IOSSettingsText.savedOutputsFolderFailedMessage)
        }
        .task { await refreshLeftoverAudio() }
        .alert(
            IOSInterfaceText.leftoverAudioConfirmTitle,
            isPresented: $isLeftoverAudioConfirmationPresented,
            presenting: leftoverAudio
        ) { leftovers in
            Button(IOSInterfaceText.leftoverAudioRemove, role: .destructive) { removeLeftoverAudio(leftovers) }
                .accessibilityIdentifier("iosSettings_leftoverAudioRemove")
            Button(IOSInterfaceText.leftoverAudioKeep) { keepLeftoverAudio() }
                .accessibilityIdentifier("iosSettings_leftoverAudioKeep")
            Button(IOSInterfaceText.cancel, role: .cancel) {}
                .accessibilityIdentifier("iosSettings_leftoverAudioCancel")
        } message: { leftovers in
            Text(IOSInterfaceText.leftoverAudioConfirmMessage(
                count: leftovers.count,
                size: IOSSettingsFormatters.fileSize(leftovers.byteCount)
            ))
        }
        .alert(IOSInterfaceText.leftoverAudioNotRemoved, isPresented: $isLeftoverAudioFailurePresented) {
            Button(IOSInterfaceText.ok, role: .cancel) {}
                .accessibilityIdentifier("iosSettings_leftoverAudioFailureDismiss")
        } message: {
            Text(leftoverAudioFailureMessage)
        }
    }

    /// Finds the audio earlier History clears left, unless the one-time review
    /// is done or History cannot be read fully (then nothing is offered).
    private func refreshLeftoverAudio() async {
        leftoverAudio = await IOSLeftoverAudioCleanup.pendingOffer()
    }

    /// Removes only what the user confirmed and History still does not use.
    /// A failure is never silent; what could not be removed stays offered.
    private func removeLeftoverAudio(_ confirmed: IOSLeftoverAudioAnalysis.Leftovers) {
        guard !isRemovingLeftoverAudio else { return }
        isRemovingLeftoverAudio = true
        Task {
            let outcome = await IOSLeftoverAudioCleanup.remove(confirmed)
            if let outcome {
                if outcome.failedCount > 0 {
                    leftoverAudioFailureMessage = IOSInterfaceText.leftoverAudioFailed(outcome.failedCount)
                    isLeftoverAudioFailurePresented = true
                }
            } else {
                leftoverAudioFailureMessage = IOSInterfaceText.leftoverAudioUnavailable
                isLeftoverAudioFailurePresented = true
            }
            await refreshLeftoverAudio()
            isRemovingLeftoverAudio = false
        }
    }

    /// Keep Files ends the offer for good; the audio stays where it is.
    private func keepLeftoverAudio() {
        IOSLeftoverAudioCleanup.markReviewed()
        leftoverAudio = nil
    }

    private var audioSection: some View {
        IOSSettingsSection {
            IOSSettingsToggleRow(
                symbol: "play.fill",
                title: IOSSettingsText.autoPlay,
                subtitle: IOSSettingsText.autoPlayDetail,
                accessibilityIdentifier: "iosSettings_autoPlayToggle",
                isOn: $autoPlay
            )
        }
    }

    private var exportPurchaseSection: some View {
        IOSSettingsSection(accent: Theme.Brand.gold) {
            Button { isExportPurchasePresented = true } label: {
                IOSSettingsNavigationRow(
                symbol: IOSExportCommerce.shared.access == .unlocked ? "checkmark.circle" : "square.and.arrow.up",
                title: IOSAppLanguage.shared.presentation.exportUnlockTitle,
                subtitle: exportSummary,
                value: "",
                tint: Theme.Brand.gold
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("iosSettings_exportPurchaseRow")
            .accessibilityLabel(IOSAppLanguage.shared.presentation.exportUnlockTitle)
            .accessibilityValue(exportSummary)
            .accessibilityHint(IOSAppLanguage.shared.presentation.exportOptionsHint)
        }
    }

    private var exportSummary: String {
        switch IOSExportCommerce.shared.access {
        case .unlocked: IOSAppLanguage.shared.presentation.exportUnlocked
        case .checking: IOSAppLanguage.shared.presentation.exportChecking
        case .locked: IOSAppLanguage.shared.presentation.exportRootSummary
        }
    }

    private var modelsAndFilesSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            contextNote(IOSSettingsText.modelsIntro)
            IOSSettingsSection {
                NavigationLink(value: IOSSettingsModelNavigation.Destination.voiceModels) {
                    IOSSettingsNavigationRow(
                        symbol: "internaldrive",
                        title: IOSSettingsText.voiceModels,
                        subtitle: IOSSettingsText.voiceModelsDetail,
                        value: modelReadinessSummary
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosSettings_voiceModelsRow")
                .accessibilityLabel(IOSSettingsText.voiceModels)
                .accessibilityValue(modelReadinessSummary)
                .accessibilityHint(IOSSettingsText.voiceModelsHint)

                IOSSettingsDivider()
                IOSSettingsValueRow(
                    symbol: savedOutputsIssueMessage == nil ? "bookmark" : "exclamationmark.triangle",
                    title: IOSSettingsText.savedOutputs,
                    subtitle: savedOutputsIssueMessage ?? IOSSettingsText.savedOutputsDetail,
                    accessibilityIdentifier: "iosSettings_savedOutputsRow",
                    value: savedOutputsSummary,
                    // The label replaces the subtitle, so VoiceOver hears the
                    // failure with the folder.
                    accessibilityValue: savedOutputsIssueMessage.map { [savedOutputsSummary, $0].joined(separator: ", ") },
                    accessibilityHint: IOSSettingsText.savedOutputsHint,
                    action: { isSavedOutputsDialogPresented = true }
                )

                if let leftoverAudio {
                    let files = IOSInterfaceText.leftoverAudioFiles(leftoverAudio.count)
                    let size = IOSSettingsFormatters.fileSize(leftoverAudio.byteCount)
                    IOSSettingsDivider()
                    IOSSettingsValueRow(
                        symbol: "trash",
                        title: IOSInterfaceText.leftoverAudioTitle,
                        subtitle: files,
                        accessibilityIdentifier: "iosSettings_leftoverAudioRow",
                        value: size,
                        // The label replaces the subtitle, so VoiceOver hears
                        // the file count with the size.
                        accessibilityValue: [files, size].joined(separator: ", "),
                        accessibilityHint: IOSInterfaceText.leftoverAudioHint,
                        action: { isLeftoverAudioConfirmationPresented = true }
                    )
                    .disabled(isRemovingLeftoverAudio)
                }
            }
        }
    }

    private var accessibilitySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            contextNote(IOSSettingsText.accessibilityIntro)
            IOSSettingsSection {
                IOSSettingsToggleRow(
                    symbol: "figure.walk.motion",
                    title: IOSSettingsText.reduceMotion,
                    subtitle: IOSSettingsText.reduceMotionDetail,
                    accessibilityIdentifier: "iosSettings_reduceMotionToggle",
                    isOn: $reduceMotionEnabled
                )

                IOSSettingsDivider()
                IOSSettingsToggleRow(
                    symbol: "rectangle.fill.on.rectangle.fill",
                    title: IOSSettingsText.reduceTransparency,
                    subtitle: IOSSettingsText.reduceTransparencyDetail,
                    accessibilityIdentifier: "iosSettings_reduceTransparencyToggle",
                    isOn: $reduceTransparencyEnabled
                )
            }
        }
    }

    private var privacySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            IOSSettingsSection {
                IOSSettingsToggleRow(
                    symbol: "hand.raised.fill",
                    title: IOSSettingsText.cloneConsent,
                    subtitle: IOSSettingsText.cloneConsentDetail,
                    accessibilityIdentifier: "voiceCloning_consentAcknowledgment",
                    isOn: $cloneConsentAcknowledged,
                    tint: Theme.Brand.modeClone
                )
            }

            contextNote(IOSSettingsText.cloneConsentRevocation)

            contextNote(IOSSettingsText.cloneDisclosure)
                .accessibilityLabel(IOSSettingsText.cloneDisclosureHint)

            contextNote(IOSSettingsText.watermarkTransparency)

            IOSSettingsSection {
                IOSSettingsValueRow(
                    symbol: "hand.raised.fill",
                    title: IOSAppLanguage.shared.presentation.exportPrivacy,
                    subtitle: nil,
                    accessibilityIdentifier: "iosSettings_privacyPolicyRow",
                    value: "",
                    accessibilityHint: IOSSettingsText.privacyHint,
                    action: { open("https://vocello.vercel.app/privacy/") }
                )

                IOSSettingsDivider()
                IOSSettingsValueRow(
                    symbol: "doc.text.fill",
                    title: IOSAppLanguage.shared.presentation.exportTerms,
                    subtitle: nil,
                    accessibilityIdentifier: "iosSettings_termsRow",
                    value: "",
                    accessibilityHint: IOSSettingsText.termsHint,
                    action: { open("https://vocello.vercel.app/terms/") }
                )

                IOSSettingsDivider()
                IOSSettingsValueRow(
                    symbol: "gearshape.fill",
                    title: IOSSettingsText.permissions,
                    subtitle: IOSSettingsText.permissionsDetail,
                    accessibilityIdentifier: "iosSettings_openIOSSettingsRow",
                    value: IOSSettingsText.systemSettings,
                    accessibilityHint: IOSSettingsText.permissionsHint,
                    action: { open(UIApplication.openSettingsURLString) }
                )
            }
        }
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(Theme.Branding.productName)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.Text.primary)
                    .accessibilityAddTraits(.isHeader)
                contextNote(IOSSettingsText.tagline)
                IOSSettingsVersionRow()
            }
            IOSSettingsSection {
                IOSSettingsValueRow(
                    symbol: "questionmark.circle.fill",
                    title: IOSAppLanguage.shared.localized(localized: "vocello.settings.help_support"),
                    subtitle: IOSAppLanguage.shared.localized(localized: "vocello.settings.help_support.subtitle"),
                    accessibilityIdentifier: "iosSettings_supportRow",
                    value: "",
                    accessibilityHint: IOSAppLanguage.shared.localized(localized: "vocello.settings.help_support.hint"),
                    action: { open("https://vocello.vercel.app/support/") }
                )

                IOSSettingsDivider()
                IOSSettingsValueRow(
                    symbol: "exclamationmark.bubble.fill",
                    title: IOSSettingsText.reportIssue,
                    subtitle: IOSSettingsText.reportIssueDetail,
                    accessibilityIdentifier: "iosSettings_reportIssueRow",
                    value: "",
                    accessibilityHint: IOSSettingsText.reportIssueHint,
                    action: { open("https://vocello.vercel.app/support/#report") }
                )

                IOSSettingsDivider()
                NavigationLink {
                    OpenSourceLicensesScreen()
                } label: {
                    IOSSettingsNavigationRow(
                        symbol: "chevron.left.forwardslash.chevron.right",
                        title: IOSAppLanguage.shared.localized(localized: "vocello.settings.open_source_licenses"),
                        subtitle: nil,
                        value: ""
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosSettings_openSourceRow")
                .accessibilityLabel(IOSAppLanguage.shared.localized(localized: "vocello.settings.open_source_licenses"))
                .accessibilityValue(IOSAppLanguage.shared.localized(localized: "vocello.settings.on_device"))
                .accessibilityHint(IOSAppLanguage.shared.localized(localized: "vocello.settings.open_source_licenses.hint"))

                IOSSettingsDivider()
                IOSSettingsValueRow(
                    symbol: "chevron.left.forwardslash.chevron.right",
                    title: IOSAppLanguage.shared.localized(localized: "vocello.settings.source_code"),
                    subtitle: nil,
                    accessibilityIdentifier: "iosSettings_sourceCodeRow",
                    value: "",
                    accessibilityHint: IOSAppLanguage.shared.localized(localized: "vocello.settings.source_code.hint"),
                    action: { open("https://github.com/PowerBeef/Vocello") }
                )

            }
        }
    }

    private func contextNote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Theme.Text.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func effectiveStatus(for model: TTSModel) -> ModelManagerViewModel.ModelStatus {
        modelManager.statuses[model.id] ?? .checking
    }

    private func open(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        openURL(url)
    }
}
