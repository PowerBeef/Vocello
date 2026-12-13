import Foundation
import XCTest

/// Inspect a previously observed row without generation, pinning, deletion, or
/// seed adoption. A successful observation is not a speech-quality verdict.
@MainActor
final class VocelloiOSHistoryObservationUITests: VocelloiOSUITestCase {

    func testRetainedHistoryTranscript() throws {
        let environment = ProcessInfo.processInfo.environment
        let rowID = try XCTUnwrap(environment["QVOICE_IOS_HISTORY_OBSERVATION_ROW_ID"])
        let runID = try XCTUnwrap(environment["QVOICE_IOS_SMOKE_RUN_ID"])
        XCTAssertNotNil(rowID.range(of: "^generation-[0-9]+$", options: .regularExpression))
        beginSession()
        replaceHistorySearch(with: "An evening by the harbor.")
        dismissHistorySearchKeyboardIfNeeded()
        let row = try XCTUnwrap(revealHistoryRow(rowID))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: row, timeout: 20))
        let transcript = element("iosPlayer_transcript")
        XCTAssertTrue(VocelloUIWait.exists(transcript, timeout: 20))
        let observed = try XCTUnwrap(transcript.value as? String)
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "runID": runID, "rowID": rowID,
            "observedTranscript": observed,
        ], options: [.sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "history-transcript-observation"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("iosPlayer_close"), timeout: 20))
        XCTAssertTrue(VocelloUIWait.disappears(transcript, timeout: 20))
        replaceHistorySearch(with: "")
        dismissHistorySearchKeyboardIfNeeded()
        select(tab: .studio)
    }
}

/// Explicit operator cleanup, isolated from every Vocello acceptance journey.
/// No product launch environment or hidden app UI participates in this action.
@MainActor
final class VocelloiOSScreenProtectionUITests: XCTestCase {
    override func tearDown() async throws {
        // XCTest assertion failures can abort before a Swift defer executes.
        XCUIDevice.shared.press(.home)
        try await super.tearDown()
    }

    func testConfiguredAutoLockAction() throws {
        continueAfterFailure = false
        let action = ProcessInfo.processInfo.environment["QVOICE_IOS_SCREEN_PROTECTION_ACTION"]
        guard action == "inspect" || action == "enable" else {
            XCTFail("Use the explicit screen-protection lane; authorization is missing")
            return
        }
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        defer { XCUIDevice.shared.press(.home) }
        XCTAssertTrue(VocelloUIWait.condition("Settings foreground", timeout: 20) {
            settings.state == .runningForeground
        })

        func cell(_ names: [String]) -> XCUIElement {
            // iOS 26 Settings places the accessible name on a Button inside an
            // anonymous Cell. Match the actual named control, not its wrapper.
            let labels = names.map { name in
                NSPredicate(format: "label == %@ OR label BEGINSWITH %@", name, name + ",")
            }
            return settings.descendants(matching: .any).matching(NSCompoundPredicate(
                orPredicateWithSubpredicates: [NSPredicate(format: "identifier IN %@", names)] + labels
            )).firstMatch
        }
        func tap(_ control: XCUIElement) {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: control, timeout: 15))
        }
        let display = cell(["DISPLAY", "Display & Brightness", "Luminosité et affichage", "Affichage et luminosité"])
        let autoLock = cell(["AUTOLOCK", "Auto-Lock", "Verrouillage automatique"])
        // The observed French picker uses a nonbreaking space and a seconds ID.
        let threeMinutes = cell(["180", "3 minutes", "3\u{00A0}minutes", "3 Minutes", "3 min"])
        func onAutoLockPage() -> Bool {
            settings.navigationBars["Auto-Lock"].exists
                || settings.navigationBars["Verrouillage automatique"].exists
                || settings.navigationBars["Verrouillage auto."].exists
        }

        // Settings can reopen an unrelated subpage. Only navigate back or scroll;
        // never touch another setting to reach Display & Brightness.
        var rootRewound = false
        for _ in 0..<12 {
            if autoLock.exists || onAutoLockPage() { break }
            if display.exists && display.isHittable {
                tap(display)
                XCTAssertTrue(VocelloUIWait.exists(autoLock, timeout: 15))
                break
            }
            let atRoot = settings.navigationBars["Settings"].exists
                || settings.navigationBars["Réglages"].exists
            if atRoot {
                if !rootRewound {
                    for _ in 0..<4 { settings.swipeDown() }
                    rootRewound = true
                } else {
                    settings.swipeUp()
                }
            } else {
                let back = settings.navigationBars.buttons.firstMatch
                XCTAssertTrue(VocelloUIWait.exists(back, timeout: 10))
                tap(back)
            }
        }
        if !onAutoLockPage() {
            for _ in 0..<6 {
                if autoLock.exists && autoLock.isHittable { break }
                settings.swipeUp()
            }
            XCTAssertTrue(VocelloUIWait.exists(autoLock, timeout: 15))
            tap(autoLock)
        }
        XCTAssertTrue(VocelloUIWait.condition("Auto-Lock settings page", timeout: 15) {
            onAutoLockPage()
        })
        XCTAssertTrue(VocelloUIWait.exists(threeMinutes, timeout: 15))
        XCTAssertTrue(threeMinutes.isEnabled, "Three-minute Auto-Lock is restricted or unavailable")
        VocelloUIScreenshot.attach(settings, named: "ios-auto-lock-before-\(action!)")

        if action == "enable" {
            tap(threeMinutes)
        }
        // Read back the parent row after leaving the picker: a tap alone never
        // proves the setting persisted. Inspect follows the same read-only path.
        tap(settings.navigationBars.buttons.firstMatch)
        XCTAssertTrue(VocelloUIWait.exists(autoLock, timeout: 15))
        if action == "enable" {
            XCTAssertTrue(VocelloUIWait.condition("three-minute Auto-Lock readback", timeout: 15) {
                let value = String(describing: autoLock.value ?? "")
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
                return value == "3 minutes" || value == "3 min"
                    || autoLock.staticTexts["3 minutes"].exists
                    || autoLock.staticTexts["3\u{00A0}minutes"].exists
            })
        }
        let evidence: [String: Any] = [
            "schemaVersion": 1,
            "action": action!,
            "autoLockValue": String(describing: autoLock.value ?? ""),
            "threeMinuteOptionAvailable": true,
            "threeMinutesVerified": action == "enable",
        ]
        let attachment = XCTAttachment(
            data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]),
            uniformTypeIdentifier: "public.json"
        )
        attachment.name = "screen-protection.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        VocelloUIScreenshot.attach(settings, named: "ios-auto-lock-readback-\(action!)")
    }
}

/// Physical-device smoke journeys and the scenarios `scripts/ui_test.sh ios smoke
/// --scenario` selects. Full smoke runs four: `testPhysicalDeviceSmokeJourney` (one
/// app session that cancels one active streamed Custom generation, then completes
/// exactly one), record-then-play, the Studio dock layout and the long-form project.
@MainActor
final class VocelloiOSSmokeUITests: VocelloiOSUITestCase {
    func testSettingsAccessibilityLayoutWalk() {
        addTeardownBlock { @MainActor [self] in
            if session != nil { endSession() }
        }
        defer {
            if session != nil { endSession() }
        }
        let categories: [(name: String, arguments: [String])] = [
            (
                name: "Default",
                arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
            ),
            (
                name: "French-Default",
                arguments: ["-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR",
                            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
            ),
            (
                name: "AX-L",
                arguments: [
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL",
                ]
            ),
            (
                name: "AX-XXXL",
                arguments: [
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
                ]
            ),
            (
                name: "Pseudo-AX-XXXL",
                arguments: [
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
                    "-NSDoubleLocalizedStrings", "YES",
                    "-NSShowNonLocalizedStrings", "YES",
                ]
            ),
        ]

        for category in categories {
            beginSession(additionalArguments: category.arguments)

            if category.name == "Default" {
                let editor = element("textInput_textEditor")
                let originalDraft = editor.value as? String
                // Prepared for the next authorized physical-device run; interface
                // switching must never replace the current speech draft.
                let languages = [
                    ("fr", "Réglages"), ("es", "Ajustes"), ("de", "Einstellungen"),
                    ("it", "Impostazioni"), ("pt-BR", "Ajustes"), ("zh-Hans", "设置"),
                    ("ja", "設定"), ("ko", "설정"), ("ru", "Настройки"), ("en", "Settings"),
                ]
                for (locale, title) in languages {
                    selectInterfaceLanguageForTest(locale)
                    XCTAssertEqual(element("iosSettings_title").label, title)
                    VocelloUIScreenshot.attach(app, named: "ios-app-language-\(locale)")
                    // Relaunch the same app, not a new test session: the saved choice must survive.
                    app.terminate()
                    app.launch()
                    XCTAssertTrue(VocelloUIWait.exists(element("rootTab_settings"), timeout: 30))
                    openAppLanguageSettings()
                    XCTAssertTrue(element("iosSettings_appLanguageOption_\(locale)").isSelected)
                    select(tab: .studio)
                    XCTAssertEqual(editor.value as? String, originalDraft)
                }
                selectInterfaceLanguageForTest("system")
            }

            select(tab: .settings)
            let settings = element("screen_settings")
            openSettingsRoot()
            XCTAssertTrue(VocelloUIWait.exists(settings, timeout: 20))
            XCTAssertTrue(VocelloUIWait.exists(element("iosSettings_title"), timeout: 20))
            VocelloUIScreenshot.attach(app, named: "ios-settings-\(category.name)-overview")
            if category.name == "French-Default" {
                XCTAssertEqual(element("iosSettings_title").label, "Réglages")
                for (id, title) in [
                    ("rootTab_studio", "Studio"), ("rootTab_voices", "Voix"),
                    ("rootTab_history", "Historique"), ("rootTab_settings", "Réglages"),
                ] {
                    XCTAssertEqual(element(id).label, title,
                                   "The genuine dock must display French without changing its identifiers")
                }
            }
            openSettingsPage(for: "iosSettings_autoPlayToggle")
            let autoplay = element("iosSettings_autoPlayToggle")
            XCTAssertTrue(VocelloUIWait.exists(autoplay, timeout: 20))
            assertAboveTabDock(autoplay, named: "Play generated audio", category: category.name)
            assertAccessibilityControl(autoplay, named: "Play generated audio", category: category.name)
            VocelloUIScreenshot.attach(app, named: "ios-settings-\(category.name)-autoplay")
            XCTAssertTrue(VocelloUIWait.exists(element("screen_settings_audio"), timeout: 20))
            VocelloUIScreenshot.attach(app, named: "ios-settings-\(category.name)-landing")

            openSettingsPage(for: "iosSettings_versionLabel")
            let version = element("iosSettings_versionLabel")
            XCTAssertTrue(VocelloUIWait.exists(version, timeout: 20))
            XCTAssertFalse((version.value as? String ?? "").isEmpty, "About must expose the installed version and build")
            XCTAssertTrue(revealSettingsElement(version, swipingUp: true))
            assertAboveTabDock(version, named: "Version", category: category.name)
            VocelloUIScreenshot.attach(app, named: "ios-settings-\(category.name)-about")

            openVoiceModels()
            XCTAssertTrue(VocelloUIWait.exists(element("iosSettings_storageRow"), timeout: 20))
            let back = element("iosSettings_voiceModelsBackButton")
            assertAccessibilityControl(back, named: "Voice Models Back", category: category.name)

            // Label exposes its identifier on both the decorative image and text.
            // Check the complete readable status, never the non-hittable icon.
            let cloneStatus = app.staticTexts["iosModelStatus_pro_clone"].firstMatch
            XCTAssertTrue(VocelloUIWait.exists(cloneStatus, timeout: 60))
            XCTAssertTrue(revealSettingsElement(cloneStatus, swipingUp: true))
            assertAboveTabDock(cloneStatus, named: "Voice Cloning status", category: category.name)
            VocelloUIScreenshot.attach(app, named: "ios-settings-\(category.name)-voice-models")

            endSession()
        }
    }

    func testPhysicalDeviceSmokeJourney() {
        let runnerEnvironment = ProcessInfo.processInfo.environment
        // Xcode forwards inherited TEST_RUNNER_* variables to the remote test
        // runner after removing that transport prefix.
        guard let runID = runnerEnvironment["QVOICE_IOS_SMOKE_RUN_ID"],
              !runID.isEmpty else {
            XCTFail("Physical-device smoke requires a run-scoped diagnostics identity")
            return
        }
        let diagnosticsEnvironment = [
            "QVOICE_IOS_DEVICE_RUN_ID": runID,
            "QVOICE_MAC_BENCH_RUN_ID": runID,
        ]
        beginSession(additionalEnvironment: diagnosticsEnvironment)
        defer { endSession() }

        XCTAssertTrue(VocelloUIWait.exists(element("generateSection_custom"), timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("textInput_textEditor"), timeout: 20))
        // AUD-09: the journey needs the benchmark clone voice and never creates
        // it. On a store without it, smoke stops here, before it changes any
        // setting or History, with the enrollment route.
        _ = assertRequiredCloneVoice()

        for mode in VocelloUIBenchMatrix.Mode.allCases {
            select(mode: mode)
        }

        for tab in VocelloiOSTab.allCases {
            select(tab: tab)
        }

        assertSettingsLandingArchitecture()
        assertVisibleModelReadiness()
        ensureCloneConsentEnabled()
        VocelloUIScreenshot.attach(app, named: "ios-smoke-models-ready")

        _ = assertRequiredCloneVoice()
        VocelloUIScreenshot.attach(app, named: "ios-smoke-clone-voice-ready")

        _ = ensureAutoplayEnabled()
        prepare(mode: .custom)
        let nonce = String(
            UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
        ).lowercased()
        let cancellationToken = "cancel\(nonce)"
        let memoryCancellationToken = "memory\(nonce)"
        let completionToken = "complete\(nonce)"
        let cancellationPrefix = "Cancellation \(cancellationToken). "
        let cancellationPrompt = cancellationPrefix + String(
            VocelloUIBenchMatrix.text(for: .long)
                .prefix(150 - cancellationPrefix.count)
        )
        let completionPrompt = "Completion \(completionToken). The train left the station at dawn."

        replaceScript(with: cancellationPrompt)
        startGenerationAndWaitForLivePreview()
        VocelloUIScreenshot.attach(app, named: "ios-smoke-cancellation-active")
        cancelActiveGenerationAndAssertTerminalUI()
        VocelloUIScreenshot.attach(app, named: "ios-smoke-cancellation-terminal")

        // Relaunch once with the registered one-shot debug policy. The visible
        // UI starts a normal production generation; the app's real memory guard
        // must cancel it, await terminal ownership, unload, and remain reusable.
        launchApp(
            additionalEnvironment: diagnosticsEnvironment.merging([
                "QVOICE_IOS_MEMORY_GUARD_FORCE_CRITICAL_ONCE": "1",
            ]) { _, override in override }
        )
        prepare(mode: .custom)
        let memoryPrefix = "Memory \(memoryCancellationToken). "
        let memoryPrompt = memoryPrefix + String(
            VocelloUIBenchMatrix.text(for: .long)
                .prefix(150 - memoryPrefix.count)
        )
        replaceScript(with: memoryPrompt)
        startGenerationAndWaitForAutomaticMemoryPressureTerminal()
        VocelloUIScreenshot.attach(app, named: "ios-smoke-memory-pressure-terminal")

        // The memory notice holds the action slot; its Retry starts the next take.
        replaceScript(with: completionPrompt)
        _ = generateAndWaitForCompletedPlayer(timeout: 240, startingFromNotice: true)
        VocelloUIScreenshot.attach(app, named: "ios-smoke-custom-complete")

        replaceHistorySearch(with: completionToken)
        XCTAssertTrue(
            VocelloUIWait.condition("completed generation to appear exactly once in History", timeout: 30) {
                self.historyRows().count == 1
            },
            "The completed Custom take must appear exactly once in History"
        )

        replaceHistorySearch(with: cancellationToken)
        XCTAssertTrue(VocelloUIWait.exists(element("history_noMatchesState"), timeout: 30))
        XCTAssertEqual(historyRows().count, 0, "A cancelled take must never be committed to History")

        replaceHistorySearch(with: memoryCancellationToken)
        XCTAssertTrue(VocelloUIWait.exists(element("history_noMatchesState"), timeout: 30))
        XCTAssertEqual(
            historyRows().count,
            0,
            "A memory-pressure-cancelled take must never be committed to History"
        )
        VocelloUIScreenshot.attach(app, named: "ios-smoke-history")
        // The search keyboard covers the tab dock that session teardown uses.
        replaceHistorySearch(with: "")
        dismissHistorySearchKeyboardIfNeeded()
        select(tab: .studio)
    }

    /// AUD-01 device proof of the startup Retry (`smoke --scenario startup-retry`):
    /// the registered knob fails the first startup pass, the failure screen shows
    /// its reason with Retry, and Retry reaches the Studio without a relaunch.
    /// Only a build with the internal-diagnostics capability honors the knob.
    func testStartupFailureOffersRetry() {
        beginSessionAtForcedStartupFailure()
        defer { endSession() }

        XCTAssertTrue(VocelloUIWait.exists(element("startup_errorState"), timeout: 60))
        VocelloUIScreenshot.attach(app, named: "ios-startup-failure")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("startup_retryButton"), timeout: 20))
        completeVisibleOnboardingIfNeeded()
        XCTAssertTrue(VocelloUIWait.exists(element(VocelloiOSTab.studio.identifier), timeout: 60))
        XCTAssertFalse(element("startup_errorState").exists)
        // The app restores the last tab, which an earlier journey may have left.
        select(tab: .studio)
        XCTAssertTrue(VocelloUIWait.exists(element("generateSection_custom"), timeout: 30))
        VocelloUIScreenshot.attach(app, named: "ios-startup-retry-studio")
    }

    /// PA-15 foreground-exit proof: leaving the app mid-take cancels the
    /// attempt through the typed barrier with the `shutdown` reason before iOS
    /// suspends GPU work, the take never reaches History, the return notice
    /// shows, and the runtime generates again. The typed reason and ordering
    /// are validated from pulled run-scoped diagnostics by `scripts/ui_test.sh`.
    func testForegroundExitCancelsGeneration() {
        let runnerEnvironment = ProcessInfo.processInfo.environment
        guard let runID = runnerEnvironment["QVOICE_IOS_SMOKE_RUN_ID"],
              !runID.isEmpty else {
            XCTFail("Foreground-exit proof requires a run-scoped diagnostics identity")
            return
        }
        beginSession(additionalEnvironment: [
            "QVOICE_IOS_DEVICE_RUN_ID": runID,
            "QVOICE_MAC_BENCH_RUN_ID": runID,
        ])
        defer { endSession() }

        XCTAssertTrue(VocelloUIWait.exists(element("textInput_textEditor"), timeout: 20))
        // Only a usable Built-in model is required (Generate enabled, checked
        // when the take starts); an installed model with a newer catalog
        // revision available still proves the lifecycle.
        _ = ensureAutoplayEnabled()
        prepare(mode: .custom)
        let nonce = String(
            UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
        ).lowercased()
        let exitToken = "background\(nonce)"
        let completionToken = "resume\(nonce)"
        let exitPrefix = "Background \(exitToken). "
        let exitPrompt = exitPrefix + String(
            VocelloUIBenchMatrix.text(for: .long).prefix(150 - exitPrefix.count)
        )

        replaceScript(with: exitPrompt)
        startGenerationAndWaitForLivePreview()
        VocelloUIScreenshot.attach(app, named: "ios-foreground-exit-active")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(
            VocelloUIWait.condition("app to leave the foreground", timeout: 20) {
                self.app.state != .runningForeground
            }
        )
        // Long enough for the barrier, the deferred release and suspension.
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "background dwell")], timeout: 10)
        app.activate()
        XCTAssertTrue(
            VocelloUIWait.condition("app to return to the foreground", timeout: 30) {
                self.app.state == .runningForeground
            }
        )

        let generate = element("textInput_generateButton")
        let notice = element("textInput_backgroundNotice")
        XCTAssertTrue(
            VocelloUIWait.exists(notice, timeout: 30),
            "Returning after a foreground exit must show the interruption notice"
        )
        XCTAssertFalse(element("studio_livePreview_cancel").exists)
        XCTAssertFalse(element("studio_inlinePlayer_playPause").exists,
                       "The interrupted take must be discarded, never published")
        XCTAssertFalse(element("textInput_generationError").exists,
                       "A foreground-exit cancellation is not a failure")
        VocelloUIScreenshot.attach(app, named: "ios-foreground-exit-returned")
        // The notice holds the action slot, like the error bar, until the
        // user dismisses it; Generate then returns.
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: notice, timeout: 20))
        XCTAssertTrue(VocelloUIWait.enabled(generate, timeout: 60))

        replaceScript(with: "Resume \(completionToken). The train left the station at dawn.")
        _ = generateAndWaitForCompletedPlayer(timeout: 240)
        VocelloUIScreenshot.attach(app, named: "ios-foreground-exit-reused")

        replaceHistorySearch(with: completionToken)
        XCTAssertTrue(
            VocelloUIWait.condition("completed take to appear exactly once in History", timeout: 30) {
                self.historyRows().count == 1
            }
        )
        replaceHistorySearch(with: exitToken)
        XCTAssertTrue(VocelloUIWait.exists(element("history_noMatchesState"), timeout: 30))
        XCTAssertEqual(historyRows().count, 0,
                       "A take cancelled by leaving the foreground must never reach History")
        // The search keyboard covers the tab dock that session teardown uses.
        replaceHistorySearch(with: "")
        dismissHistorySearchKeyboardIfNeeded()
        select(tab: .studio)
    }

    /// BG-01 device check (engine review BG-1, `smoke --scenario background-warmup`):
    /// iOS can reject background GPU work. Choosing a saved voice starts the Clone load and
    /// reference prime, and the composer's readiness row shows the prime as
    /// "Preparing reference". Each pass launches a fresh process, leaves the
    /// foreground as soon as the row shows the prime (or once it is ready), returns
    /// after a dwell and requires the process to still be running; the lane's crash
    /// delta must stay empty. At least one pass must leave with the prime in flight, and
    /// the passes stop at the first that did.
    func testLeavingDuringCloneWarmupKeepsTheAppRunning() {
        guard let runID = ProcessInfo.processInfo.environment["QVOICE_IOS_SMOKE_RUN_ID"],
              !runID.isEmpty else {
            XCTFail("Clone warm-up requires a run-scoped diagnostics identity")
            return
        }
        var observations: [String] = []
        for pass in 1...3 {
            beginSession(additionalEnvironment: ["QVOICE_IOS_DEVICE_RUN_ID": runID])
            let savedVoice = assertRequiredCloneVoice()
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: savedVoice, timeout: 20))
            let clone = element("generateSection_clone")
            XCTAssertTrue(
                VocelloUIWait.condition("saved voice handoff to select Clone mode", timeout: 30) {
                    clone.exists && clone.isSelected
                }
            )
            let meta = element("textInput_modeMetaLabel")
            // Read the label only once per poll. A second read can see Ready
            // while the first still saw the selection before preparation began.
            var phases = Set<String>()
            let observed = leaveWhenFirst(timeout: 30) {
                guard meta.exists else {
                    phases.insert("missing")
                    return nil
                }
                let label = meta.label
                if label.contains("Preparing reference") { return "preparing" }
                if label.contains("Reference ready") { return "ready" }
                // Keep a bounded diagnostic, never arbitrary accessibility text.
                if label.contains("Prepares on generate") { phases.insert("fallback") }
                else if label.contains("Reference selected") { phases.insert("selected") }
                else if label.contains("Loading voice") { phases.insert("loading") }
                else if label == "Voice cloning" { phases.insert("empty") }
                else { phases.insert("other") }
                return nil
            }
            guard let observed else {
                let summary = phases.sorted().joined(separator: ", ")
                observations.append("pass \(pass): no warm-up (\(summary))")
                attachObservations(observations, named: "background-warmup-observations")
                VocelloUIScreenshot.attach(app, named: "ios-background-warmup-unobserved")
                XCTFail("Clone never showed preparation or readiness. Observed states: \(summary)")
                return
            }
            observations.append("pass \(pass): \(observed)")
            assertSurvivesBackgroundDwell(during: "the Clone warm-up, pass \(pass) (\(observed))")
            // Foreground state can lead the animation that uncovers Studio.
            // Require a hittable control on the returned screen before capture.
            VocelloUIWait.withSteadyCadence {
                XCTAssertTrue(VocelloUIWait.condition("Clone usable after the return", timeout: 30) {
                    clone.exists && clone.isSelected && clone.isHittable && meta.exists && meta.isHittable
                })
            }
            VocelloUIScreenshot.attach(app, named: "ios-background-warmup-pass\(pass)")
            endSession()
            // One pass that left with the prime in flight and survived is the proof;
            // the others exist only for when timing let the prime finish first.
            if observed == "preparing" { break }
        }
        attachObservations(observations, named: "background-warmup-observations")
        XCTAssertTrue(
            observations.contains { $0.hasSuffix("preparing") },
            "No pass left with the proactive prime in flight: \(observations)"
        )
    }

    /// BG-01 path c (`smoke --scenario background-warmup`): Generate on a cold
    /// Built-in model, then leave while the take loads and warms (Stop shown, no
    /// live preview yet). The foreground exit cancels the take (PA-15), but model
    /// load and warm have no cancellation checkpoint, so they can keep running in
    /// the background. Each pass launches a fresh process so the model is cold;
    /// the process must survive the dwell, and at least one pass must leave before
    /// the live preview starts.
    func testLeavingDuringColdTakeWarmupKeepsTheAppRunning() {
        var observations: [String] = []
        for pass in 1...3 {
            beginSession()
            prepare(mode: .custom)
            replaceScript(with: "Background check \(pass). The train left the station at dawn.")
            let generate = element("textInput_generateButton")
            let cancel = element("textInput_cancelButton")
            let livePlayer = element("studio_livePreview_playPause")
            XCTAssertTrue(VocelloUIWait.enabled(generate, timeout: 60))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: generate, timeout: 20))
            let observed = leaveWhenFirst(timeout: 30) {
                if livePlayer.exists { return "streaming" }
                return cancel.exists ? "preparing" : nil
            }
            guard let observed else {
                observations.append("pass \(pass): timeout")
                attachObservations(observations, named: "background-cold-take-observations")
                XCTFail("The cold take never showed Stop or a live player")
                return
            }
            observations.append("pass \(pass): \(observed)")
            assertSurvivesBackgroundDwell(during: "a cold take's warm-up, pass \(pass) (\(observed))")
            // PA-15: the interrupted take is discarded and its notice holds the action slot.
            let notice = element("textInput_backgroundNotice")
            if VocelloUIWait.exists(notice, timeout: 30) {
                XCTAssertTrue(VocelloUIPrimaryAction.perform(on: notice, timeout: 20))
            }
            XCTAssertTrue(VocelloUIWait.enabled(generate, timeout: 60))
            VocelloUIScreenshot.attach(app, named: "ios-background-cold-take-pass\(pass)")
            endSession()
            // One pass that left during the warm-up and survived is the proof.
            if observed == "preparing" { break }
        }
        attachObservations(observations, named: "background-cold-take-observations")
        XCTAssertTrue(
            observations.contains { $0.hasSuffix("preparing") },
            "No pass left before the live preview started: \(observations)"
        )
    }

    /// Press Home only after the visible control supplies a state. On timeout
    /// keep the app in front so failure evidence describes the original condition.
    private func leaveWhenFirst(timeout: TimeInterval, observe: () -> String?) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let state = observe() {
                XCUIDevice.shared.press(.home)
                return state
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        return nil
    }

    private func assertSurvivesBackgroundDwell(during context: String) {
        XCTAssertTrue(
            VocelloUIWait.condition("app to leave the foreground", timeout: 20) {
                self.app.state != .runningForeground
            }
        )
        // Long enough for a rejected command buffer to end the process.
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "background dwell")], timeout: 15)
        XCTAssertNotEqual(app.state, .notRunning, "Leaving the foreground during \(context) ended the process")
        app.activate()
        XCTAssertTrue(
            VocelloUIWait.condition("app to return to the foreground", timeout: 30) {
                self.app.state == .runningForeground
            }
        )
    }

    private func attachObservations(_ observations: [String], named name: String) {
        let attachment = XCTAttachment(string: observations.joined(separator: "\n"))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Maintenance on the paired iPhone, on explicit request only
    /// (`smoke --scenario update-models`): updates every model that offers it
    /// and waits until each reads Ready. After an update from an earlier Vocello
    /// (RF-59) the app asks once at launch for every model together; the test
    /// accepts that genuine prompt. Otherwise it taps each row's Update and
    /// confirms. No generation.
    func testUpdateInstalledModels() {
        // RF-59: over an earlier Vocello's models the prompt opens at launch, covering the dock, so
        // the session accepts it there (it also waits a moment for one that follows the dock); a
        // prompt that arrives after the session has started is accepted below.
        beginSession(acceptingModelUpdatePrompt: true)
        defer { endSession() }
        let modelIDs = ["pro_custom", "pro_design", "pro_clone"]
        var updated: [String] = []
        var promptAccepted = didAcceptModelUpdatePrompt
        if !promptAccepted, VocelloUIWait.settles("model update prompt", timeout: 15, evaluate: {
            self.alertButton(id: "iosModelUpdatePromptConfirm", englishLabel: "Update").exists
        }) {
            VocelloUIScreenshot.attach(app, named: "ios-update-models-prompt")
            let prompt = alertButton(id: "iosModelUpdatePromptConfirm", englishLabel: "Update")
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: prompt, timeout: 10))
            promptAccepted = true
        }
        openVoiceModels()
        for modelID in modelIDs {
            if promptAccepted {
                // The prompt started this model's update if its row now offers Cancel.
                let cancel = element("iosModelCancel_\(modelID)")
                if VocelloUIWait.settles("\(modelID) update started", timeout: 10, evaluate: { cancel.exists }) {
                    updated.append(modelID)
                }
                continue
            }
            let update = element("iosModelUpdate_\(modelID)")
            guard update.waitForExistence(timeout: 10) else { continue }
            XCTAssertTrue(revealSettingsElement(update, swipingUp: true))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: update, timeout: 20))
            confirmModelDownload()
            updated.append(modelID)
        }
        XCTAssertFalse(promptAccepted && updated.isEmpty, "the update prompt started no model")
        VocelloUIScreenshot.attach(app, named: "ios-update-models-started")
        // A mode an earlier Vocello never installed stays Not Installed: only updated models are awaited.
        for modelID in updated.isEmpty ? modelIDs : updated {
            let status = app.staticTexts["iosModelStatus_\(modelID)"].firstMatch
            var lastKeepAlive = Date()
            XCTAssertTrue(
                VocelloUIWait.condition("\(modelID) to read Ready", timeout: 3600) {
                    // A no-op touch on the status label once a minute keeps the
                    // phone from auto-locking during multi-gigabyte downloads.
                    if Date().timeIntervalSince(lastKeepAlive) > 60, status.isHittable {
                        status.tap()
                        lastKeepAlive = Date()
                    }
                    return ((status.value as? String) ?? status.label).contains("Ready")
                },
                "\(modelID) did not finish updating"
            )
            XCTAssertFalse(element("iosModelUpdate_\(modelID)").exists,
                           "\(modelID) still offers an update after it reads Ready")
        }
        print("[update-models] updated=\(updated.joined(separator: ","))")
        VocelloUIScreenshot.attach(app, named: "ios-update-models-ready")
        // The update ends on a note of the space the earlier models freed, above every tab until it
        // is tapped; on 2026-11-17 it took the tap meant for Back (ios-xcui-smoke-20261117-155556-
        // 1f3a0484), so the journey dismisses it through its own control first.
        // The note follows only a launch-planned update, and it appears after the earlier models
        // are reclaimed, so it is required after the prompt and otherwise given a moment.
        let done = element("iosModelUpdateBanner_done")
        let noteShown = promptAccepted
            ? VocelloUIWait.exists(done, timeout: 30)
            : VocelloUIWait.settles("the update's completion note", timeout: 15) { done.exists }
        XCTAssertTrue(noteShown || !promptAccepted, "The update must end on its completion note")
        if noteShown {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: done, timeout: 10))
            XCTAssertTrue(VocelloUIWait.disappears(done, timeout: 10))
        }
        leaveVoiceModels()
    }

    private func assertAccessibilityControl(
        _ control: XCUIElement,
        named name: String,
        category: String
    ) {
        XCTAssertGreaterThanOrEqual(
            control.frame.height + 0.01,
            44,
            "\(name) must retain a 44-point target at \(category)"
        )
        XCTAssertGreaterThanOrEqual(control.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(control.frame.maxX, app.frame.maxX)
    }

    private func assertAboveTabDock(
        _ element: XCUIElement,
        named name: String,
        category: String
    ) {
        XCTAssertTrue(VocelloUISettingsReveal.perform(element, in: app, swipingUp: true,
                                                      requirement: .fullVisibility))
        guard let visible = VocelloUISettingsReveal.viewport(in: app) else {
            XCTFail("Missing whole-dock viewport at \(category)"); return
        }
        XCTAssertTrue(VocelloUIRevealRequirement.fullVisibility.satisfied(by: element.frame, visible: visible),
                      "\(name) must be fully visible above the whole tab dock at \(category)")
        XCTAssertGreaterThanOrEqual(element.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(element.frame.maxX, app.frame.maxX)
    }

    /// RF-24: every Studio mode keeps its setup dock against the tab dock. Clone
    /// once stacked its reference transcript review under the canvas, which
    /// pushed Generate up, squeezed the script and slid under the tab dock; the
    /// review now lives in the Reference panel. Each mode is prepared with its
    /// benchmark setup (Clone with the benchmark voice, so the reference is set);
    /// an idle Generate must sit just above the tab dock. The text size is
    /// pinned to the default, since accessibility sizes reserve a taller dock.
    /// Nothing is generated or saved; the transcript edit stays in the draft,
    /// which keeps only the saved voice and reloads its transcript.
    func testStudioModesKeepTheirDockLayout() {
        beginSession(additionalArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"])
        defer { endSession() }

        for mode in VocelloUIBenchMatrix.Mode.allCases {
            prepare(mode: mode)
            let generate = element("textInput_generateButton")
            let tabDock = element("rootTabDock")
            XCTAssertTrue(VocelloUIWait.exists(generate, timeout: 20), "\(mode.rawValue) must offer Generate")
            XCTAssertTrue(VocelloUIWait.exists(tabDock, timeout: 20))
            let gap = tabDock.frame.minY - generate.frame.maxY
            let measurement = XCTAttachment(string: "\(mode.rawValue): Generate to tab dock gap \(gap) pt")
            measurement.name = "ios-studio-layout-gap-\(mode.rawValue)"
            measurement.lifetime = .keepAlways
            add(measurement)
            XCTAssertTrue(
                (0...48).contains(gap),
                "\(mode.rawValue): Generate must sit just above the tab dock; the gap is \(gap) pt"
            )
            VocelloUIScreenshot.attach(app, named: "ios-studio-layout-\(mode.rawValue)")
        }

        // Clone's canvas carries no transcript; the Reference panel reviews it.
        XCTAssertFalse(element("voiceCloning_transcriptInput").exists, "The Clone canvas must not carry the transcript")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("studioChip_reference"), timeout: 20))
        XCTAssertTrue(
            VocelloUIWait.exists(element("voiceCloning_transcriptInput"), timeout: 20),
            "The Reference panel must review the selected reference's transcript"
        )
        XCTAssertTrue(element("voiceCloning_referenceReviewStatus").exists)
        VocelloUIScreenshot.attach(app, named: "ios-studio-layout-clone-reference-panel")
        // The panel is built once in a stored closure; an edit must reach the
        // draft and come back, or the field would freeze as a closure-bound
        // picker once did.
        let transcript = element("voiceCloning_transcriptInput")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: transcript, timeout: 20))
        transcript.typeText(" layoutcheck")
        XCTAssertTrue(
            VocelloUIWait.condition("the panel's transcript to follow the edit", timeout: 10) {
                ((transcript.value as? String) ?? "").contains("layoutcheck")
            }
        )
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: element("bottomSheet_close"), timeout: 20))
        XCTAssertTrue(
            VocelloUIWait.condition("the Reference panel to close", timeout: 20) {
                !self.element("voiceCloning_transcriptInput").exists
            }
        )

        // RF-60: a script past the single-take budget that resolves to Korean shows its caution
        // under the script beside the long-form marker, before Generate; clearing it removes both.
        select(mode: .custom)
        let korean = String(repeating: "오늘은 날씨가 맑고 바람이 시원해서 산책하기 좋은 날입니다. ", count: 40)
        replaceScript(with: korean)
        let caution = element("textInput_koreanLongFormCaution")
        XCTAssertTrue(VocelloUIWait.exists(caution, timeout: 20), "A Korean long-form script must show its caution")
        XCTAssertTrue(element("textInput_longFormIndicator").exists, "The Korean script must route to long form")
        VocelloUIScreenshot.attach(app, named: "ios-studio-korean-long-form-caution")
        replaceScript(with: "")
        XCTAssertTrue(VocelloUIWait.disappears(caution, timeout: 20), "Clearing the script must remove the caution")
    }

    /// AUD-02: record a clip from Clone's reference, then play it in the review the save sheet shows,
    /// in one journey. The session moves from recording to playback through its
    /// one owner; the review's play control changes while the clip plays and
    /// changes back only when the player reaches the clip's end, so a player
    /// that could not play never passes. It proves playback to the end, not
    /// that anyone heard it. Microphone and speech prompts stay human-answered:
    /// the recorder asks as it opens and the review as it appears, so those two
    /// taps wait long enough for a first run's answer. Nothing is saved.
    func testRecordThenPlayReviewsTheClip() {
        beginSession()
        defer { endSession() }
        recordThenPlayReview()
    }

    /// Long-form project journey: a script above the 900-character single-take
    /// limit routes to the sequential-streaming project path — planner
    /// segments, per-segment takes, joined output, and a grouped History
    /// project with a working per-segment disclosure. Mirrors the macOS
    /// `test06_LongFormProjectJourney` acceptance semantics on the paired
    /// physical iPhone.
    func testZLongFormProjectJourney() {
        let runnerEnvironment = ProcessInfo.processInfo.environment
        guard let runID = runnerEnvironment["QVOICE_IOS_SMOKE_RUN_ID"],
              !runID.isEmpty else {
            XCTFail("Physical-device smoke requires a run-scoped diagnostics identity")
            return
        }
        beginSession(additionalEnvironment: [
            "QVOICE_IOS_DEVICE_RUN_ID": runID,
            "QVOICE_MAC_BENCH_RUN_ID": runID,
        ])
        defer { endSession() }
        runLongFormProjectJourney()
    }
}
