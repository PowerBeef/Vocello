import Foundation
import XCTest

/// RF-15 rows on the installed distribution candidate (the processed TestFlight
/// build), selected by `scripts/ui_test.sh ios smoke --preinstalled-candidate
/// <verified-release-dir> --scenario <row>`. Black-box: no diagnostics, telemetry
/// or container access, so each row proves only what its visible UI shows. The
/// benchmark clone voice is a fixture the phone already holds; only the clone-voice
/// row creates it, from a Voice Design take, after a fresh install.
@MainActor
final class VocelloiOSCandidateJourneyUITests: VocelloiOSUITestCase {
    /// RF-15 first launch (`--scenario first-launch`, run before the other rows on a fresh
    /// install): onboarding through its own pages, then the three shipping models installed
    /// from Voice Models. Nothing here raises a permission prompt, so it runs unattended.
    /// Everything goes through visible controls and nothing is staged in the app's container.
    /// On a phone already set up it confirms each step instead of repeating it, and the kept
    /// `first-launch-outcome` attachment records which, so only a run that walked onboarding
    /// counts as first-launch evidence.
    func testFirstLaunchOnboardingAndModels() throws {
        try beginCandidateSession(firstLaunch: true)
        defer { endSession() }
        let walkedOnboarding = didWalkFirstLaunch
        VocelloUIScreenshot.attach(app, named: walkedOnboarding
            ? "candidate-first-launch-studio" : "candidate-first-launch-already-set-up")
        let started = installMissingShippingModels()
        assertVisibleModelReadiness()
        let downloaded = started.map { "\"\($0)\"" }.joined(separator: ", ")
        let outcome = XCTAttachment(
            string: "{\"walkedOnboarding\": \(walkedOnboarding), \"modelsDownloaded\": [\(downloaded)]}"
        )
        outcome.name = "first-launch-outcome"
        outcome.lifetime = .keepAlways
        add(outcome)
    }

    /// RF-15 clone voice (`--scenario clone-voice`, after first-launch): the benchmark clone
    /// voice saved from a Voice Design take of its own brief, then handed to Clone as its
    /// reference. Save as Voice transcribes the take, so on a fresh install iOS asks for
    /// Speech Recognition here, and the maintainer answers that prompt: the row never does.
    /// With the voice already saved it only confirms the handoff.
    func testBenchmarkCloneVoiceFromDesignTake() throws {
        try beginCandidateSession()
        defer { endSession() }
        ensureCloneConsentEnabled()
        let voiceName = VocelloUIBenchMatrix.cloneVoiceID
        // Search, not a raw lookup: Saved Voices is a lazy list.
        if revealSavedVoiceControls(named: voiceName, timeout: 10) != nil {
            clearVoicesSearch()
        } else {
            select(tab: .studio)
            prepare(mode: .design)
            replaceScript(with: "The harbor was quiet at dawn, and the old boats rocked gently while "
                + "the fishermen talked about the weather and the long season ahead.")
            XCTAssertFalse(generateAndWaitForCompletedPlayer(timeout: 300).isEmpty)
            saveCompletedTakeAsVoice(named: voiceName)
            VocelloUIScreenshot.attach(app, named: "candidate-clone-voice-saved")
        }
        // The saved voice must hand off to Clone as the benchmark reference.
        prepare(mode: .clone)
        VocelloUIScreenshot.attach(app, named: "candidate-clone-voice-ready")
    }

    /// Starts every missing shipping model from its own Voice Models row, then waits for each
    /// it started to reach Ready, and returns them. A transfer that ends on Retry, Repair or
    /// Download fails the row.
    private func installMissingShippingModels() -> [String] {
        openVoiceModels()
        // Bottom row first: a download's row grows and shrinks with its progress text, which
        // moves every row below it, and a row below a live download cannot be revealed
        // reliably (2026-10-25, run 20261025-172241-c8c049cb). Starting upward, each reveal
        // only has rows above active downloads.
        let models = ["pro_clone", "pro_design", "pro_custom"]
        var started: [String] = []
        for modelID in models {
            let status = app.staticTexts["iosModelStatus_\(modelID)"].firstMatch
            XCTAssertTrue(VocelloUIWait.exists(status, timeout: 60))
            // Download (Install) for a model never fetched; Retry for one whose transfer was
            // cut off, such as when an earlier run's teardown force-quit the app mid-download.
            let start = ["Download", "Retry"].map { element("iosModel\($0)_\(modelID)") }.first { $0.exists }
            guard let start else { continue }
            // Only the control the row taps is revealed: at the end of the scroll the last
            // row's status line ends at the dock's edge, so revealing it is a sub-point race.
            XCTAssertTrue(VocelloUISettingsReveal.perform(
                start, in: app, swipingUp: modelID == "pro_clone", requirement: .navigation))
            started.append(modelID)
            let isNewDownload = start.identifier.hasPrefix("iosModelDownload_")
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: start, timeout: 20))
            // RF-41: Download asks first; Retry continues a download already confirmed.
            if isNewDownload { confirmModelDownload() }
            XCTAssertTrue(VocelloUIWait.condition("\(modelID) to start or queue", timeout: 120) {
                self.element("iosModelProgress_\(modelID)").exists
                    || self.element("iosModelPhaseActivity_\(modelID)").exists
                    || self.element("iosModelCancel_\(modelID)").exists
                    || self.element("iosModelDelete_\(modelID)").exists
            })
        }
        // The list is not lazy, so each row's controls exist off screen: the wait reads them
        // without revealing rows while downloads still move them.
        for modelID in started {
            var stoppedAt: String?
            XCTAssertTrue(VocelloUIWait.condition("\(modelID) to finish installing", timeout: 3_600) {
                if self.element("iosModelDelete_\(modelID)").exists { return true }
                for action in ["Retry", "Repair", "Download"] where self.element("iosModel\(action)_\(modelID)").exists {
                    stoppedAt = action
                    return true
                }
                return false
            })
            XCTAssertNil(stoppedAt, "\(modelID) stopped at \(stoppedAt ?? "") before Ready")
        }
        VocelloUIScreenshot.attach(app, named: "candidate-first-launch-models-ready")
        leaveVoiceModels()
        return started
    }

    /// A take in each mode in English and in French, each language chosen with
    /// Studio's own picker. Every mode's original language is read before anything
    /// changes and put back on every exit path.
    func testTakesInEachModeAndLanguage() throws {
        try beginCandidateSession()
        defer { endSession() }
        assertVisibleModelReadiness()
        ensureCloneConsentEnabled()
        for mode in VocelloUIBenchMatrix.Mode.allCases {
            select(mode: mode)
            let original = try XCTUnwrap(selectedStudioLanguage(), "Studio \(mode.rawValue) must show one selected language")
            registerSessionRestore { [unowned self] in
                self.select(mode: mode)
                self.chooseStudioLanguage(original)
            }
        }
        let scripts = [
            ("english", "The morning train crossed the valley while the fog lifted slowly over the river."),
            ("french", "Le train du matin traversait la vallée pendant que le brouillard se levait sur la rivière."),
        ]
        for mode in VocelloUIBenchMatrix.Mode.allCases {
            prepare(mode: mode)
            for (language, script) in scripts {
                chooseStudioLanguage(language)
                replaceScript(with: script)
                XCTAssertFalse(generateAndWaitForCompletedPlayer(timeout: 300).isEmpty)
                VocelloUIScreenshot.attach(app, named: "candidate-take-\(mode.rawValue)-\(language)")
                dismissCompletedPlayerAndAssertGenerateReady()
            }
        }
    }

    /// F-01: a voice saved from a Design take, then deleted from Voices. The fixed
    /// throwaway name lets a later run remove what a failed one left behind.
    func testDesignedVoiceSaveAndDelete() throws {
        try beginCandidateSession()
        defer { endSession() }
        ensureCloneConsentEnabled()
        deleteThrowawayVoiceIfPresent()
        prepare(mode: .design)
        replaceScript(with: "A calm voice for a quick candidate check, saved and then removed.")
        XCTAssertFalse(generateAndWaitForCompletedPlayer(timeout: 300).isEmpty)
        saveCompletedTakeAsVoice(named: Self.throwawayVoiceName) { [unowned self] in
            self.registerSessionRestore { [unowned self] in self.deleteThrowawayVoiceIfPresent() }
        }

        guard revealSavedVoiceControls(named: Self.throwawayVoiceName, timeout: 60) != nil else {
            XCTFail("The saved designed voice did not expose an activatable row and menu")
            return
        }
        VocelloUIScreenshot.attach(app, named: "candidate-designed-voice-saved")
        clearVoicesSearch()
        XCTAssertTrue(deleteThrowawayVoiceIfPresent(), "The saved voice must delete through its menu")
        select(tab: .studio)
    }

    /// Saves the completed take as a voice through the player's Save as Voice sheet.
    /// `beforeSave` runs once the sheet is ready, before the voice exists.
    private func saveCompletedTakeAsVoice(named name: String, beforeSave: () -> Void = {}) {
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("studio_inlinePlayer_saveAsVoice"), timeout: 20))

        let nameField = element("saveVoice_nameField")
        XCTAssertTrue(VocelloUIWait.exists(nameField, timeout: 30))
        XCTAssertTrue(VocelloUITextEntry.replace(in: nameField, with: name, timeout: 20))
        XCTAssertTrue(VocelloUIWait.condition("the voice name to read exactly", timeout: 15) {
            (nameField.value as? String) == name
        })
        // The keyboard covers the sheet's last control, Save.
        if app.keyboards.firstMatch.exists {
            nameField.typeText("\n")
            XCTAssertTrue(VocelloUIWait.condition("save-voice keyboard to dismiss", timeout: 15) {
                !self.app.keyboards.firstMatch.exists
            })
        }
        // Save waits for on-device recognition; a clip it cannot transcribe is
        // saved audio-only through the sheet's own choice.
        let save = element("saveVoice_saveButton")
        let audioOnly = element("saveVoice_useAudioOnlyButton")
        XCTAssertTrue(VocelloUIWait.condition("recognition to resolve", timeout: 180) {
            (save.exists && save.isEnabled) || audioOnly.exists
        })
        if !(save.exists && save.isEnabled), audioOnly.exists {
            VocelloUIScroll.reveal(audioOnly, in: app)
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: audioOnly, timeout: 20))
        }
        VocelloUIScroll.reveal(save, in: app)
        XCTAssertTrue(VocelloUIWait.enabled(save, timeout: 20))
        beforeSave()
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: save, timeout: 20))
        // A reference outside the recommended range asks Keep or Discard once the
        // candidate is prepared, which can take a while.
        let keep = element("voicesEnroll_keepDespiteWarning")
        XCTAssertTrue(VocelloUIWait.condition("the save to finish or ask about the reference", timeout: 60) {
            !nameField.exists || keep.exists
        })
        if keep.exists {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: keep, timeout: 20))
        }
        XCTAssertTrue(VocelloUIWait.disappears(nameField, timeout: 60))
    }

    private static let throwawayVoiceName = "RF15 Candidate Voice"

    @discardableResult
    private func deleteThrowawayVoiceIfPresent() -> Bool {
        deleteSavedVoiceIfPresent(named: Self.throwawayVoiceName)
    }

    @discardableResult
    private func deleteSavedVoiceIfPresent(named name: String) -> Bool {
        guard let controls = revealSavedVoiceControls(named: name, timeout: 10) else { return false }
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: controls.menu, timeout: 20))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("voicesDelete_\(name)"), timeout: 20))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("voicesDeleteConfirm_\(name)"), timeout: 20))
        let deleted = VocelloUIWait.disappears(controls.row, timeout: 60)
        XCTAssertTrue(deleted)
        clearVoicesSearch()
        return deleted
    }

    /// DA-04 (E4-01): a one-token script completes in every mode.
    func testOneWordScript() throws {
        try beginCandidateSession()
        defer { endSession() }
        ensureCloneConsentEnabled()
        for mode in VocelloUIBenchMatrix.Mode.allCases {
            prepare(mode: mode)
            replaceScript(with: "Hi")
            XCTAssertFalse(generateAndWaitForCompletedPlayer(timeout: 300).isEmpty)
            VocelloUIScreenshot.attach(app, named: "candidate-one-word-\(mode.rawValue)")
            dismissCompletedPlayerAndAssertGenerateReady()
        }
    }

    /// AUD-02: a clip recorded from Clone's reference plays to its end.
    func testRecordThenPlay() throws {
        try beginCandidateSession()
        defer { endSession() }
        recordThenPlayReview()
    }

    func testLongFormAndSegmentRegeneration() throws {
        try beginCandidateSession()
        defer { endSession() }
        runLongFormProjectJourney()
    }

    /// XCTest's accessibility audit on Studio, Settings and the purchase sheet, then
    /// Studio and Settings at the largest accessibility text size. Every issue is
    /// collected before the row fails, so one run lists them all. The hand VoiceOver
    /// pass stays a maintainer row (RF-15, 2026-10-24).
    func testAccessibilityAuditsAndLargestText() throws {
        var issues: [String] = []
        try beginCandidateSession()
        select(tab: .studio)
        issues += try accessibilityIssues(on: "studio")
        openSettingsRoot()
        issues += try accessibilityIssues(on: "settings")
        let purchaseRow = element("iosSettings_exportPurchaseRow")
        XCTAssertTrue(revealSettingsElement(purchaseRow, swipingUp: true))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: purchaseRow, timeout: 20))
        let close = element("exportPurchase_close")
        XCTAssertTrue(VocelloUIWait.exists(close, timeout: 30))
        XCTAssertTrue(
            VocelloUIWait.condition("export purchase sheet settled", timeout: 30) {
                let progress = self.element("exportPurchase_progress")
                guard !progress.exists else { return false }
                let buy = self.element("exportPurchase_buy")
                let unlocked = self.element("exportPurchase_unlocked")
                let reload = self.element("exportPurchase_reload")
                return (buy.exists && buy.isEnabled) || unlocked.exists || (reload.exists && reload.isEnabled)
            }
        )
        VocelloUIScreenshot.attach(app, named: "candidate-purchase-sheet")
        issues += try accessibilityIssues(on: "purchase-sheet")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: close, timeout: 20))
        XCTAssertTrue(VocelloUIWait.disappears(close, timeout: 20))
        endSession()

        // A pinned size is a single layout, so XCTest's Dynamic Type audit, which
        // varies it, would flag every label; check clipping at the size instead.
        try beginCandidateSession(additionalArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        defer { endSession() }
        for mode in VocelloUIBenchMatrix.Mode.allCases {
            select(mode: mode)
            XCTAssertTrue(VocelloUIWait.exists(element("textInput_generateButton"), timeout: 20))
            VocelloUIScreenshot.attach(app, named: "candidate-ax-xxxl-studio-\(mode.rawValue)")
            issues += try accessibilityIssues(on: "studio-\(mode.rawValue)-ax-xxxl", for: .textClipped)
        }
        openSettingsRoot()
        VocelloUIScreenshot.attach(app, named: "candidate-ax-xxxl-settings")
        issues += try accessibilityIssues(on: "settings-ax-xxxl", for: .textClipped)
        openSettingsPage(for: "iosSettings_autoPlayToggle")
        let autoplay = element("iosSettings_autoPlayToggle")
        XCTAssertTrue(revealSettingsElement(autoplay, swipingUp: false))
        XCTAssertGreaterThanOrEqual(autoplay.frame.height + 0.01, 44)
        VocelloUIScreenshot.attach(app, named: "candidate-ax-xxxl-settings-audio")
        issues += try accessibilityIssues(on: "settings-audio-ax-xxxl", for: .textClipped)

        let report = XCTAttachment(string: issues.isEmpty ? "No issues" : issues.joined(separator: "\n"))
        report.name = "candidate-accessibility-issues.txt"
        report.lifetime = .keepAlways
        add(report)
        XCTAssertTrue(issues.isEmpty, "Accessibility audit issues:\n" + issues.joined(separator: "\n"))
    }

    /// RF-66 (`--scenario review-demo`): a single, human-paced English product tour on the
    /// installed TestFlight candidate covering Built-in Voice, Voice Design + on-device speech
    /// transcription (`Save this voice`), Voices + Microphone recorder + Voice Cloning,
    /// Generation History, and Settings (Voice Models, Design & Clone Export, Privacy &
    /// Permissions, About, and Open Source & Licenses), with exact trim timestamps recorded
    /// before setup/teardown language restoration.
    func testAppReviewDemoWalkthrough() throws {
        try beginCandidateSession()
        defer { endSession() }

        ensureAutoplayEnabled()
        ensureCloneConsentEnabled()
        let demoVoiceName = "Studio Narrator"
        deleteSavedVoiceIfPresent(named: demoVoiceName)
        deleteSavedVoiceIfPresent(named: VocelloUIBenchMatrix.cloneVoiceID)
        for mode in VocelloUIBenchMatrix.Mode.allCases {
            select(mode: mode)
            let original = try XCTUnwrap(selectedStudioLanguage(), "Studio \(mode.rawValue) must show one selected language")
            if original != "auto" && original != "english" {
                let savedOriginal = original
                registerSessionRestore { [unowned self] in
                    self.select(mode: mode)
                    self.chooseStudioLanguage(savedOriginal)
                }
                chooseStudioLanguage("english")
            }
        }
        select(mode: .custom)
        if element("studio_inlinePlayer_playPause").exists {
            dismissCompletedPlayerAndAssertGenerateReady()
        }
        replaceScript(with: "")
        // Register last so `endSession()` runs it first before any tab-based language/autoplay restore.
        registerSessionRestore { [unowned self] in
            self.dismissAnyOpenDemoModal()
        }
        demoBeat(2.0)
        let demoStartEpoch = Date().timeIntervalSince1970

        // 1. Built-in Voice: generate & play through to completion.
        demoBeat(1.0)
        replaceScript(with: "Welcome to Vocello. Every voice is generated locally on your iPhone, with no cloud upload and no account.")
        demoBeat(0.9)
        XCTAssertFalse(generateAndWaitForCompletedPlayer(timeout: 300).isEmpty)
        playCompletedTakeOnceForDemo()
        demoBeat(1.2)
        dismissCompletedPlayerAndAssertGenerateReady()

        // 2. Voice Design + on-device Speech Recognition + saving "Studio Narrator".
        select(mode: .design)
        demoBeat(0.9)
        prepare(mode: .design)
        demoBeat(0.9)
        replaceScript(
            with: "Describe any voice in plain words, save the ones you like, and reuse them across every project. "
                + "Every voice runs locally on your iPhone with Apple silicon and MLX."
        )
        demoBeat(0.9)
        XCTAssertFalse(generateAndWaitForCompletedPlayer(timeout: 300).isEmpty)
        playCompletedTakeOnceForDemo()
        demoBeat(1.0)

        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("studio_inlinePlayer_saveAsVoice"), timeout: 20))
        let saveNameField = element("saveVoice_nameField")
        XCTAssertTrue(VocelloUIWait.exists(saveNameField, timeout: 30))
        XCTAssertTrue(VocelloUITextEntry.replace(in: saveNameField, with: demoVoiceName, timeout: 20))
        if app.keyboards.firstMatch.exists {
            saveNameField.typeText("\n")
            _ = VocelloUIWait.condition("save-voice keyboard to dismiss", timeout: 15) {
                !self.app.keyboards.firstMatch.exists
            }
        }
        let saveButton = element("saveVoice_saveButton")
        let audioOnly = element("saveVoice_useAudioOnlyButton")
        XCTAssertTrue(VocelloUIWait.condition("on-device speech recognition to resolve", timeout: 120) {
            (saveButton.exists && saveButton.isEnabled) || audioOnly.exists
        })
        if !(saveButton.exists && saveButton.isEnabled), audioOnly.exists {
            VocelloUIScroll.reveal(audioOnly, in: app)
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: audioOnly, timeout: 20))
        }
        demoBeat(2.2)
        VocelloUIScroll.reveal(saveButton, in: app)
        XCTAssertTrue(VocelloUIWait.enabled(saveButton, timeout: 20))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: saveButton, timeout: 20))
        let keepDespiteWarning = element("voicesEnroll_keepDespiteWarning")
        XCTAssertTrue(VocelloUIWait.condition("demo voice save to finish or ask about length", timeout: 90) {
            !saveNameField.exists || keepDespiteWarning.exists
        })
        if keepDespiteWarning.exists {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: keepDespiteWarning, timeout: 20))
        }
        XCTAssertTrue(VocelloUIWait.disappears(saveNameField, timeout: 90))
        demoBeat(0.8)
        dismissCompletedPlayerAndAssertGenerateReady()

        // 3. Voices library, Microphone recorder UI, and Voice Cloning with "Studio Narrator".
        select(tab: .voices)
        let savedDemoVoice = element("voicesRow_saved_\(demoVoiceName)")
        XCTAssertTrue(VocelloUIWait.exists(savedDemoVoice, timeout: 30))
        demoBeat(1.8)
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: savedDemoVoice, timeout: 20))
        XCTAssertTrue(
            VocelloUIWait.condition("saved voice handoff to select Clone mode", timeout: 30) {
                let clone = self.element("generateSection_clone")
                return clone.exists && clone.isSelected
            }
        )
        let selectedReference = element("studioChip_reference")
        XCTAssertTrue(VocelloUIWait.label(selectedReference, contains: demoVoiceName, timeout: 30))
        demoBeat(1.0)

        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: selectedReference, timeout: 20))
        let recordNewClip = element("referenceClip_recordNewClip")
        XCTAssertTrue(VocelloUIWait.exists(recordNewClip, timeout: 20))
        demoBeat(1.2)
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: recordNewClip, timeout: 20))
        let recordClose = element("iosRecord_close")
        XCTAssertTrue(VocelloUIWait.exists(recordClose, timeout: 20))
        demoBeat(2.0)
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: recordClose, timeout: 20))
        XCTAssertTrue(VocelloUIWait.disappears(recordClose, timeout: 20))
        let referenceSheetClose = element("bottomSheet_close")
        if referenceSheetClose.exists {
            _ = VocelloUIPrimaryAction.perform(on: referenceSheetClose, timeout: 10)
            _ = VocelloUIWait.disappears(referenceSheetClose, timeout: 10)
        }
        demoBeat(0.8)
        replaceScript(with: "Reference clips stay on your device, and every generated take carries an AudioSeal watermark.")
        demoBeat(0.9)
        XCTAssertFalse(generateAndWaitForCompletedPlayer(timeout: 300).isEmpty)
        playCompletedTakeOnceForDemo()
        demoBeat(1.4)

        // 4. Generation History & full take sheet (seed + settings).
        select(tab: .history)
        demoBeat(2.0)
        if let topRow = strictElementSnapshots(where: { $0.identifier.hasPrefix("historyRowTap_") })?
            .sorted(by: { $0.frame.minY < $1.frame.minY }).first {
            let rowControl = element(topRow.identifier)
            if rowControl.exists && rowControl.isHittable,
               VocelloUIPrimaryAction.perform(on: rowControl, timeout: 15),
               VocelloUIWait.exists(element("iosPlayer_transcript"), timeout: 15) {
                demoBeat(2.0)
                XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("iosPlayer_close"), timeout: 15))
                XCTAssertTrue(VocelloUIWait.disappears(element("iosPlayer_transcript"), timeout: 15))
            }
        }
        demoBeat(1.0)

        // 5. Settings: Voice Models, Design & Clone Export (IAP + Restore), Privacy & Permissions, About & Licenses.
        openSettingsRoot()
        demoBeat(1.6)

        openVoiceModels()
        demoBeat(2.4)
        leaveVoiceModels()

        openSettingsRoot()
        let purchaseRow = element("iosSettings_exportPurchaseRow")
        XCTAssertTrue(revealSettingsElement(purchaseRow, swipingUp: true))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: purchaseRow, timeout: 20))
        let purchaseClose = element("exportPurchase_close")
        XCTAssertTrue(VocelloUIWait.exists(purchaseClose, timeout: 30))
        XCTAssertTrue(
            VocelloUIWait.condition("export purchase sheet settled", timeout: 30) {
                let progress = self.element("exportPurchase_progress")
                guard !progress.exists else { return false }
                let buy = self.element("exportPurchase_buy")
                let unlocked = self.element("exportPurchase_unlocked")
                let reload = self.element("exportPurchase_reload")
                return (buy.exists && buy.isEnabled) || unlocked.exists || (reload.exists && reload.isEnabled)
            }
        )
        demoBeat(2.8)
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: purchaseClose, timeout: 20))
        XCTAssertTrue(VocelloUIWait.disappears(purchaseClose, timeout: 20))
        demoBeat(0.8)

        openSettingsPage(for: "voiceCloning_consentAcknowledgment")
        demoBeat(2.4)

        openSettingsPage(for: "iosSettings_versionLabel")
        demoBeat(2.0)
        let attributions = element("iosSettings_openSourceRow")
        if revealSettingsElement(attributions, swipingUp: true) {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: attributions, timeout: 20))
            XCTAssertTrue(VocelloUIWait.exists(element("screen_openSourceLicenses"), timeout: 20))
            demoBeat(2.0)
            let openSourceBack = element("iosSettings_openSourceBackButton")
            if revealSettingsElement(openSourceBack, swipingUp: false) {
                XCTAssertTrue(VocelloUIPrimaryAction.perform(on: openSourceBack, timeout: 20))
                XCTAssertTrue(VocelloUIWait.exists(element("screen_settings_about"), timeout: 20))
            }
        }

        select(tab: .studio)
        demoBeat(2.0)
        let demoEndEpoch = Date().timeIntervalSince1970
        let windowAttachment = XCTAttachment(
            string: "{\"startEpoch\": \(demoStartEpoch), \"endEpoch\": \(demoEndEpoch)}\n"
        )
        windowAttachment.name = "rf66-demo-window.json"
        windowAttachment.lifetime = .keepAlways
        add(windowAttachment)
    }

    private func dismissAnyOpenDemoModal() {
        if app.keyboards.firstMatch.exists, element("saveVoice_nameField").exists {
            element("saveVoice_nameField").typeText("\n")
            _ = VocelloUIWait.condition("save-voice keyboard to dismiss", timeout: 5) {
                !self.app.keyboards.firstMatch.exists
            }
        }
        for closeID in ["iosRecord_close", "iosPlayer_close", "exportPurchase_close", "bottomSheet_close"] {
            let close = element(closeID)
            if close.exists {
                _ = VocelloUIPrimaryAction.perform(on: close, timeout: 10)
                _ = VocelloUIWait.disappears(close, timeout: 10)
            }
        }
    }

    private func demoBeat(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func playCompletedTakeOnceForDemo() {
        let playPause = element("studio_inlinePlayer_playPause")
        XCTAssertTrue(VocelloUIWait.exists(playPause, timeout: 10))
        if playPause.label == "Pause" {
            _ = VocelloUIWait.condition("live auto-play to finish cleanly", timeout: 35) {
                playPause.exists && playPause.label == "Play"
            }
            return
        }
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: playPause, timeout: 15))
        _ = VocelloUIWait.condition("completed take playback to start", timeout: 10) {
            playPause.exists && playPause.label == "Pause"
        }
        _ = VocelloUIWait.condition("completed take playback to finish", timeout: 35) {
            playPause.exists && playPause.label == "Play"
        }
    }

    private func accessibilityIssues(
        on surface: String,
        for types: XCUIAccessibilityAuditType = .all
    ) throws -> [String] {
        try collectAccessibilityAuditIssues(on: surface, for: types)
    }

    /// The language Studio's picker shows selected for the current mode. The picker
    /// is an in-app panel whose list scrolls both ways (only its grabber and header
    /// drag it closed), and a detected language moves above "All languages", so every
    /// row is read top to bottom and exactly one language must be selected.
    private func selectedStudioLanguage() -> String? {
        openLanguagePicker()
        scrollLanguagePickerToTop()
        var selected = Set<String>()
        var lastSignature = ""
        for _ in 0..<12 {
            let visible = visibleLanguageRows()
            selected.formUnion(visible.selected)
            let signature = visible.rows.map(\.identifier).joined(separator: ",")
            if signature == lastSignature { break }
            lastSignature = signature
            swipeTarget(visible.rows, last: true)?.swipeUp()
        }
        closeLanguagePicker()
        guard selected.count == 1, let row = selected.first else { return nil }
        return String(row.dropFirst("languagePicker_".count))
    }

    /// Chooses the take language through Studio's chip and picker.
    private func chooseStudioLanguage(_ language: String) {
        openLanguagePicker()
        let option = element("languagePicker_\(language)")
        // The picker opens at its top, where most languages already show: scroll only
        // when the row is out of view.
        if !(option.exists && option.isHittable) {
            scrollLanguagePickerToTop()
            for _ in 0..<12 where !(option.exists && option.isHittable) {
                swipeTarget(visibleLanguageRows().rows, last: true)?.swipeUp()
            }
        }
        XCTAssertTrue(option.exists && option.isHittable, "The picker must list \(language)")
        if !option.isSelected {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: option, timeout: 20))
        }
        XCTAssertTrue(VocelloUIWait.condition("language \(language) to be selected", timeout: 10) {
            option.exists && option.isSelected
        })
        closeLanguagePicker()
        // The chip, not only the picker row, must show the choice the take will use.
        // Auto shows the detected language instead, so it is not checked here.
        if language != "auto" {
            let chip = element("studioChip_language")
            XCTAssertTrue(VocelloUIWait.condition("the language chip to show \(language)", timeout: 10) {
                chip.exists && chip.label.localizedCaseInsensitiveContains(language)
            })
        }
    }

    /// The picker's language rows in view, top to bottom, from one snapshot: those wholly
    /// inside the window below the panel's header. Querying `exists` and `isHittable`
    /// row by row cost dozens of queries, several seconds, per look. `selected` reads every
    /// row the list has realized, in view or not, so a swipe cannot carry the selected
    /// row past a look.
    private func visibleLanguageRows() -> (rows: [ElementSnapshot], selected: Set<String>) {
        let snapshots = elementSnapshots { $0.elementType == .button && $0.identifier.hasPrefix("languagePicker_") }
        guard let header = snapshots.first(where: { $0.identifier == "languagePicker_confirm" })?.frame else { return ([], []) }
        let languages = snapshots.filter { $0.identifier != "languagePicker_confirm" }
        let window = app.windows.firstMatch.frame
        let rows = languages
            .filter { !$0.frame.isEmpty && $0.frame.minY >= header.maxY && window.contains($0.frame) }
            .sorted { $0.frame.minY < $1.frame.minY }
        return (rows, Set(languages.filter(\.isSelected).map(\.identifier)))
    }

    /// The row in view nearest the requested end, to swipe the list by.
    private func swipeTarget(_ rows: [ElementSnapshot], last: Bool) -> XCUIElement? {
        (last ? rows.last : rows.first).map { app.buttons[$0.identifier].firstMatch }
    }

    private func scrollLanguagePickerToTop() {
        var lastSignature = ""
        for _ in 0..<12 {
            let visible = visibleLanguageRows()
            let signature = visible.rows.map(\.identifier).joined(separator: ",")
            if signature == lastSignature { return }
            lastSignature = signature
            swipeTarget(visible.rows, last: false)?.swipeDown()
        }
    }

    private func openLanguagePicker() {
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("studioChip_language"), timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("languagePicker_confirm"), timeout: 20))
    }

    private func closeLanguagePicker() {
        let confirm = element("languagePicker_confirm")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: confirm, timeout: 20))
        XCTAssertTrue(VocelloUIWait.disappears(confirm, timeout: 20))
    }
}
