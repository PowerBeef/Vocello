import CoreGraphics
import Foundation
import XCTest

enum VocelloiOSTab: String, CaseIterable {
    case studio
    case voices
    case history
    case settings

    var identifier: String { "rootTab_\(rawValue)" }
}

/// Physical-device-only UI-test base. Every XCTest method receives its own
/// application session; no process, observer, or mutable fixture is shared
/// between tests.
@MainActor
class VocelloiOSUITestCase: XCTestCase {
    private(set) var session: VocelloUIApplicationSession!
    private var pendingAutoplayPreferenceRestore: Bool?
    private var pendingInterfaceLanguageRestore: String?
    /// The App Language the session last chose, so a restore to the same choice is skipped.
    private var selectedInterfaceLanguage: String?
    /// RF-15: the session drives the installed distribution candidate black-box.
    private(set) var isCandidateSession = false
    /// RF-15 first launch: the maintainer authorized walking a fresh install's onboarding.
    private var isFirstLaunchAuthorized = false
    /// Whether this session walked the onboarding pages, which only a fresh install shows.
    private(set) var didWalkFirstLaunch = false
    private var pendingJourneyRestores: [() -> Void] = []
    /// RF-59: a launch over an earlier Vocello's models opens on the model-update prompt, which
    /// covers the tab dock. Only the update journey accepts it; any other session fails on it.
    private var acceptsModelUpdatePrompt = false
    /// Whether this session's launch accepted the model-update prompt.
    private(set) var didAcceptModelUpdatePrompt = false

    var app: XCUIApplication { session.app }

    /// A measured lane (benchmark, delivery cohort, UI performance) keeps XCTest's
    /// one-second wait cadence for its whole run, so the pauses around each take or window,
    /// and the records taken under them, stay comparable with earlier baselines.
    class var keepsSteadyWaitCadence: Bool { false }

    func beginSession(
        additionalEnvironment: [String: String] = [:],
        additionalArguments: [String] = [],
        acceptingModelUpdatePrompt: Bool = false
    ) {
        continueAfterFailure = false
        VocelloUIWait.resetCadence(steady: Self.keepsSteadyWaitCadence)
        assertToggleNormalizerContract()
        pendingAutoplayPreferenceRestore = nil
        pendingJourneyRestores = []
        isCandidateSession = false
        isFirstLaunchAuthorized = false
        didWalkFirstLaunch = false
        acceptsModelUpdatePrompt = acceptingModelUpdatePrompt
        didAcceptModelUpdatePrompt = false
        session = VocelloUIApplicationSession()
        launchApp(
            additionalEnvironment: additionalEnvironment,
            additionalArguments: additionalArguments
        )
        // A persisted in-app override wins over AppleLanguages. Use the genuine picker,
        // recording its original choice before mutation, so existing locale fixtures remain honest.
        selectInterfaceLanguageForTest("system")
        select(tab: .studio)
    }

    static let candidateBundleIdentifier = "com.patricedery.vocello"

    /// RF-15: begins a session on the installed distribution candidate (a TestFlight
    /// build), black-box. The runner launches it by bundle identifier with no
    /// environment, and with arguments only for standard UIKit preferences such as
    /// Dynamic Type; the visible App Language picker, not `-AppleLanguages`, pins
    /// English, and every exit path restores the original choice. The approved
    /// candidate identity the runner was handed is attached to every journey.
    /// `firstLaunch` is the maintainer-authorized RF-15 first-launch row: a fresh install's
    /// onboarding is walked through its own pages instead of failing the journey.
    func beginCandidateSession(additionalArguments: [String] = [], firstLaunch: Bool = false) throws {
        continueAfterFailure = false
        VocelloUIWait.resetCadence(steady: Self.keepsSteadyWaitCadence)
        assertToggleNormalizerContract()
        let encoded = try XCTUnwrap(ProcessInfo.processInfo.environment["VOCELLO_CANDIDATE_IDENTITY"],
                                    "Candidate journeys run only through ui_test.sh --preinstalled-candidate")
        let identity = try XCTUnwrap(Data(base64Encoded: encoded))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: identity) as? [String: Any])
        XCTAssertEqual(fields["evidenceClass"] as? String, "preinstalled-candidate-black-box")
        XCTAssertEqual(fields["bundleIdentifier"] as? String, Self.candidateBundleIdentifier)
        let attachment = XCTAttachment(data: identity, uniformTypeIdentifier: "public.json")
        attachment.name = "preinstalled-candidate-identity.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        pendingAutoplayPreferenceRestore = nil
        pendingJourneyRestores = []
        isCandidateSession = true
        isFirstLaunchAuthorized = firstLaunch
        didWalkFirstLaunch = false
        acceptsModelUpdatePrompt = false
        didAcceptModelUpdatePrompt = false
        session = VocelloUIApplicationSession(
            app: XCUIApplication(bundleIdentifier: Self.candidateBundleIdentifier)
        )
        launchApp(additionalArguments: additionalArguments)
        selectInterfaceLanguageForTest("en")
        select(tab: .studio)
    }

    /// XCTest's stop-on-failure abort bypasses Swift `defer`, which is how most
    /// journeys end their session. Releasing it here (idempotent) restores the
    /// Auto-play and interface-language preferences on every exit path.
    override func tearDown() async throws {
        attachFailureScreenshotIfFailed()
        endSession()
        try await super.tearDown()
    }

    /// Registers a journey's own restoration (a Studio language, a throwaway voice),
    /// which endSession runs first, newest first, on every exit path.
    func registerSessionRestore(_ restore: @escaping () -> Void) {
        pendingJourneyRestores.append(restore)
    }

    func endSession() {
        defer {
            session?.terminate()
            session = nil
            pendingAutoplayPreferenceRestore = nil
            pendingInterfaceLanguageRestore = nil
            selectedInterfaceLanguage = nil
            pendingJourneyRestores = []
        }
        // The software keyboard covers the floating tab dock, so a journey that
        // ended mid-entry (a History search an interruption cut short) submits
        // its field before the restores navigate to Settings (CONV-21).
        if session != nil, app.keyboards.firstMatch.exists,
           app.textFields["historySearchField"].firstMatch.exists {
            dismissHistorySearchKeyboardIfNeeded()
        }
        if session != nil, app.state == .runningForeground {
            let restores = pendingJourneyRestores
            pendingJourneyRestores = []
            restores.reversed().forEach { $0() }
        }
        restorePendingAutoplayPreference()
        // A phone already on the pinned language needs no trip back to App Language.
        if let original = pendingInterfaceLanguageRestore, original != selectedInterfaceLanguage, session != nil {
            let previousTab = VocelloiOSTab.allCases.first { element($0.identifier).isSelected }
            selectInterfaceLanguageForTest(original)
            if let previousTab { select(tab: previousTab) }
        }
    }

    func openAppLanguageSettings() {
        openSettingsRoot()
        let row = element("iosSettings_appLanguageRow")
        XCTAssertTrue(VocelloUISettingsReveal.perform(row, in: app, swipingUp: true, requirement: .navigation))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: row, timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("screen_settings_appLanguage"), timeout: 20))
    }

    /// The App Language root row's value for each option (`IOSUILanguage.nativeName`).
    private static let interfaceLanguageNativeNames = [
        "en": "English", "fr": "Français", "es": "Español", "de": "Deutsch", "it": "Italiano",
        "pt-BR": "Português (Brasil)", "zh-Hans": "简体中文", "ja": "日本語", "ko": "한국어", "ru": "Русский",
    ]

    func selectInterfaceLanguageForTest(_ language: String) {
        // The Settings root row's value already names the selection: a session whose
        // App Language is the one it pins needs neither the page nor a restore.
        // Development launches pin -AppleLanguages (en), so "system" reads in English there.
        let native = language == "system" && !isCandidateSession
            ? "System Default" : Self.interfaceLanguageNativeNames[language]
        if let native {
            openSettingsRoot()
            let row = element("iosSettings_appLanguageRow")
            if VocelloUIWait.exists(row, timeout: 20), (row.value as? String) == native {
                if pendingInterfaceLanguageRestore == nil {
                    let attachment = XCTAttachment(string: "Original App Language: \(language) (Settings row)")
                    attachment.name = "interface-language-restoration-baseline"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                selectedInterfaceLanguage = language
                return
            }
        }
        openAppLanguageSettings()
        // The page lists every option at once, so one snapshot reads them all.
        let prefix = "iosSettings_appLanguageOption_"
        let selected = Set(buttonSnapshots(prefix: prefix).filter(\.isSelected).map(\.identifier))
        XCTAssertEqual(selected.count, 1, "Must observe exactly one original interface language before mutation")
        guard let original = selected.first.map({ String($0.dropFirst(prefix.count)) }) else { return }
        if pendingInterfaceLanguageRestore == nil {
            pendingInterfaceLanguageRestore = original
            let attachment = XCTAttachment(string: "Original App Language: \(original)")
            attachment.name = "interface-language-restoration-baseline"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let option = element("iosSettings_appLanguageOption_\(language)")
        XCTAssertTrue(VocelloUIWait.exists(option, timeout: 20))
        // Until the new choice is confirmed, the session's restore must not be skipped.
        selectedInterfaceLanguage = nil
        var swipedOptionsUp = false
        if !option.isSelected {
            // The page's only text outside a control is its title, so the bounded reveal finds
            // no text to drag it toward and never scrolls (ios-xcui-localization-20261117-161921-
            // 89c62b0a and 162702-4c15d69f, the 日本語 row 5 pt under the dock's edge). A swipe on
            // the scroll view holding the options lifts the lower ones (a swipe on the 20-point
            // title moves too little: 163118-1d3d5704); a choice then needs to be tappable, its
            // centre clear above the dock, not fully visible.
            var revealed = VocelloUISettingsReveal.perform(option, in: app, swipingUp: true, requirement: .navigation)
            if !revealed {
                appLanguageOptions.swipeUp(velocity: .slow)
                swipedOptionsUp = true
                revealed = VocelloUISettingsReveal.perform(option, in: app, swipingUp: true, requirement: .navigation)
            }
            let dock = element("rootTabDock")
            let tappableInPlace = option.isHittable && (!dock.exists || option.frame.midY < dock.frame.minY - 4)
            XCTAssertTrue(revealed || tappableInPlace, "The \(language) option must be revealed or tappable in place")
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: option, timeout: 20))
        }
        XCTAssertTrue(VocelloUIWait.condition("interface language selected", timeout: 10) {
            option.exists && option.isSelected
        })
        selectedInterfaceLanguage = language
        let back = element("iosSettings_appLanguageBackButton")
        // Once a swipe has lifted the lower options, Back sits above the window and the bounded
        // reveal has no text to drag (163600-8de8348d), so the page swipes back down first. A swipe
        // the page cannot follow lands as a tap on the option under it, so only a page that swiped
        // up swipes down, and the choice is confirmed again before Back.
        if !revealSettingsElement(back, swipingUp: false) {
            let scrolledPastBack = swipedOptionsUp || (back.exists && back.frame.minY < 0)
            XCTAssertTrue(scrolledPastBack, "Back must be revealed on a page that was not scrolled past it")
            appLanguageOptions.swipeDown(velocity: .slow)
            XCTAssertTrue(VocelloUIWait.condition("the \(language) choice to stay selected", timeout: 5) {
                option.exists && option.isSelected
            })
            XCTAssertTrue(revealSettingsElement(back, swipingUp: false))
        }
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: back, timeout: 20))
        XCTAssertTrue(VocelloUIWait.disappears(element("screen_settings_appLanguage"), timeout: 20))
    }

    /// The App Language page's scroll view, found by the options it holds.
    private var appLanguageOptions: XCUIElement {
        app.scrollViews.containing(.button, identifier: "iosSettings_appLanguageOption_en").firstMatch
    }

    /// A failed test keeps a named screenshot of the screen as it was when it stopped
    /// (stop-on-failure leaves the app untouched until teardown), for review.
    func attachFailureScreenshotIfFailed() {
        guard let run = testRun, run.failureCount + run.unexpectedExceptionCount > 0, session != nil else { return }
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "failure-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    struct ElementSnapshot {
        let identifier: String
        let isSelected: Bool
        let frame: CGRect
    }

    /// The elements `include` accepts, read from one accessibility snapshot instead of an
    /// `exists` and an attribute query per control. A snapshot taken mid-animation can
    /// fail, so it is retried briefly.
    func elementSnapshots(where include: (XCUIElementSnapshot) -> Bool) -> [ElementSnapshot] {
        strictElementSnapshots(where: include) ?? []
    }

    /// As `elementSnapshots`, but nil when no snapshot could be taken, for callers that
    /// must not read a failure as an empty screen (the History census).
    func strictElementSnapshots(where include: (XCUIElementSnapshot) -> Bool) -> [ElementSnapshot]? {
        var root: XCUIElementSnapshot?
        _ = VocelloUIWait.settles("an accessibility snapshot", timeout: 5) {
            root = try? self.app.snapshot()
            return root != nil
        }
        var found: [ElementSnapshot] = []
        func walk(_ node: XCUIElementSnapshot) {
            if include(node) {
                found.append(ElementSnapshot(identifier: node.identifier, isSelected: node.isSelected, frame: node.frame))
            }
            node.children.forEach(walk)
        }
        guard let root else {
            VocelloUIFailureEvidence.capture(reason: "no accessibility snapshot of the app")
            return nil
        }
        walk(root)
        return found
    }

    /// The buttons whose identifier starts with `prefix`, from one snapshot.
    func buttonSnapshots(prefix: String, excluding excluded: Set<String> = []) -> [ElementSnapshot] {
        elementSnapshots {
            $0.elementType == .button && $0.identifier.hasPrefix(prefix) && !excluded.contains($0.identifier)
        }
    }

    /// Launches the production UI. First-run onboarding is completed through
    /// its visible Skip control, or on an authorized candidate first launch
    /// through each of its pages; no onboarding bypass environment is injected.
    /// `additionalArguments` reach `UserDefaults` through the standard
    /// `NSArgumentDomain` (`-key value`), the same mechanism a user-typed
    /// `defaults` override uses; they configure production preferences only.
    func launchApp(
        additionalEnvironment: [String: String] = [:],
        additionalArguments: [String] = []
    ) {
        launchProcess(additionalEnvironment: additionalEnvironment, additionalArguments: additionalArguments)
        completeVisibleOnboardingIfNeeded()
        XCTAssertTrue(VocelloUIWait.exists(element(VocelloiOSTab.studio.identifier), timeout: 30))
        // Fail fast, with a full-screen screenshot, when a system alert or
        // overlay is covering the app instead of surfacing later as cryptic
        // "not hittable" timeouts.
        VocelloUIWait.assertForegroundUnobstructed(
            app,
            probe: element(VocelloiOSTab.studio.identifier)
        )
        select(tab: .studio)
        XCTAssertTrue(VocelloUIWait.exists(element("generateSection_custom"), timeout: 30))
        XCTAssertTrue(VocelloUIWait.exists(element("textInput_textEditor"), timeout: 30))
    }

    /// AUD-01: begins a session whose first startup pass fails on purpose
    /// (`QVOICE_IOS_FORCE_STARTUP_FAILURE_ONCE`, a registered internal-diagnostics
    /// knob), so the journey starts on the startup failure screen, not the Studio.
    func beginSessionAtForcedStartupFailure() {
        continueAfterFailure = false
        VocelloUIWait.resetCadence(steady: Self.keepsSteadyWaitCadence)
        assertToggleNormalizerContract()
        pendingAutoplayPreferenceRestore = nil
        isCandidateSession = false
        session = VocelloUIApplicationSession()
        launchProcess(additionalEnvironment: ["QVOICE_IOS_FORCE_STARTUP_FAILURE_ONCE": "1"])
    }

    /// Launches the app in an isolated RF-59 upgrade profile without invoking
    /// `acceptModelUpdatePromptAtLaunch` or `assertForegroundUnobstructed`, so
    /// the test owns inspecting and answering the `"Update Voice Models?"` alert.
    func launchAppForExplicitModelUpdatePrompt(
        additionalEnvironment: [String: String] = [:],
        additionalArguments: [String] = []
    ) {
        launchProcess(additionalEnvironment: additionalEnvironment, additionalArguments: additionalArguments)
        let skip = element("onboarding_skip")
        let studio = element(VocelloiOSTab.studio.identifier)
        let alert = app.alerts.firstMatch
        XCTAssertTrue(
            VocelloUIWait.condition("visible onboarding, tab dock or model-update alert", timeout: 30) {
                skip.exists || studio.exists || alert.exists
            }
        )
        if skip.exists {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: skip, timeout: 15))
            XCTAssertTrue(VocelloUIWait.disappears(element("onboarding_cta"), timeout: 20))
        }
    }

    /// Launches the app process and waits for the foreground, without waiting for
    /// the Studio (a forced startup failure stops before it).
    func launchProcess(
        additionalEnvironment: [String: String] = [:],
        additionalArguments: [String] = []
    ) {
        if isCandidateSession {
            XCTAssertTrue(additionalEnvironment.isEmpty, "A candidate launch carries no environment")
            session.launch(environment: [:], arguments: additionalArguments)
            XCTAssertTrue(
                VocelloUIWait.condition("Vocello to enter the foreground", timeout: 30) {
                    self.app.state == .runningForeground
                }
            )
            return
        }
        var environment = [
            "QWENVOICE_DEBUG": "1",
            "QWENVOICE_NATIVE_TELEMETRY_MODE": "verbose",
        ]
        for (key, value) in additionalEnvironment {
            environment[key] = value
        }

        // Existing lifecycle assertions use English status copy. Pin only this process's
        // language instead of depending on the phone language; localization walks opt in
        // to another language explicitly. NSArgumentDomain does not persist this choice.
        let arguments = additionalArguments.contains("-AppleLanguages")
            ? additionalArguments
            : ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"] + additionalArguments
        session.launch(environment: environment, arguments: arguments)
        XCTAssertTrue(
            VocelloUIWait.condition("Vocello to enter the foreground", timeout: 30) {
                self.app.state == .runningForeground
            }
        )
    }

    func element(_ identifier: String) -> XCUIElement {
        VocelloUIWait.element(app, id: identifier)
    }

    func completeVisibleOnboardingIfNeeded() {
        let skip = element("onboarding_skip")
        let studio = element(VocelloiOSTab.studio.identifier)
        let alert = app.alerts.firstMatch
        XCTAssertTrue(
            VocelloUIWait.condition("visible onboarding, the main tab dock or an alert", timeout: 30) {
                skip.exists || (studio.exists && studio.isHittable) || alert.exists
            }
        )
        // The app decides on the update prompt in a launch task, so it can follow the dock: the
        // update journey gives it a moment before the session's own tab taps run under it.
        if !skip.exists, !alert.exists, acceptsModelUpdatePrompt {
            _ = VocelloUIWait.settles("the model-update prompt", timeout: 10) { alert.exists }
        }
        if !skip.exists, alert.exists {
            acceptModelUpdatePromptAtLaunch(alert: alert, dock: studio)
            return
        }
        guard skip.exists else { return }
        // A candidate is upgrade-tested; first-launch acceptance is its own approved session.
        guard !isCandidateSession || isFirstLaunchAuthorized else {
            XCTFail("Complete authorized first-launch acceptance separately")
            return
        }
        if isCandidateSession {
            walkOnboardingThroughItsPages()
            return
        }

        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: skip, timeout: 15))
        XCTAssertTrue(VocelloUIWait.disappears(element("onboarding_cta"), timeout: 20))
    }

    /// An alert's button by its accessibility identifier where the platform keeps it, else by
    /// its English label inside the open alert, optionally only the alert that also holds the
    /// `sibling` button. iOS 27 drops the identifiers of SwiftUI alert buttons: the model-update
    /// prompt in ios-xcui-smoke-20261117-155308-d2c20ab5 exposes only its labels. The fallback is
    /// English only: development launches pin `-AppleLanguages en`, but a saved App Language wins
    /// over it, and candidate launches pin nothing, so on another language it finds nothing.
    func alertButton(id: String, englishLabel: String, inAlertWith sibling: String? = nil) -> XCUIElement {
        let byIdentifier = element(id)
        if byIdentifier.exists { return byIdentifier }
        let alerts = sibling.map {
            app.alerts.containing(NSPredicate(format: "elementType == %lu AND label == %@",
                                              XCUIElement.ElementType.button.rawValue, $0))
        } ?? app.alerts
        return alerts.buttons[englishLabel].firstMatch
    }

    /// RF-59: the update journey accepts the launch prompt, which starts every mode's update;
    /// any other session stops here rather than start a multi-gigabyte download it never asked for,
    /// and an unexpected alert at launch fails with its title rather than a timeout.
    private func acceptModelUpdatePromptAtLaunch(alert: XCUIElement, dock: XCUIElement) {
        let prompt = alertButton(id: "iosModelUpdatePromptConfirm", englishLabel: "Update")
        guard prompt.exists, acceptsModelUpdatePrompt else {
            VocelloUIScreenshot.attach(app, named: "ios-launch-alert")
            if !prompt.exists {
                XCTFail("An alert covers the app at launch: \(alert.label) (the update prompt is matched in English only)")
            } else if isCandidateSession {
                XCTFail("The model-update prompt covers the candidate: models from an earlier Vocello are "
                    + "installed. Answer the prompt in the installed candidate, then run the journey again.")
            } else {
                XCTFail("The model-update prompt covers the app: models from an earlier Vocello are installed. "
                    + "Run scripts/ui_test.sh ios smoke --scenario update-models first.")
            }
            return
        }
        VocelloUIScreenshot.attach(app, named: "ios-update-models-prompt")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: prompt, timeout: 10))
        didAcceptModelUpdatePrompt = true
        XCTAssertTrue(
            VocelloUIWait.condition("the main tab dock after the model-update prompt", timeout: 30) {
                dock.exists && dock.isHittable
            }
        )
    }

    /// RF-15 first launch: every onboarding page through its primary action, never Skip. Each
    /// page's action has its own title, so a tap is proven by the title changing or the
    /// onboarding closing; the device's interface language does not matter.
    private func walkOnboardingThroughItsPages() {
        let cta = element("onboarding_cta")
        XCTAssertTrue(VocelloUIWait.exists(cta, timeout: 30))
        var page = 0
        while cta.exists, page < 6 {
            page += 1
            VocelloUIScreenshot.attach(app, named: "candidate-first-launch-onboarding-\(page)")
            let title = cta.label
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: cta, timeout: 20))
            XCTAssertTrue(VocelloUIWait.condition("onboarding page \(page) to advance or finish", timeout: 20) {
                !cta.exists || cta.label != title
            })
        }
        XCTAssertTrue(VocelloUIWait.disappears(cta, timeout: 20), "Onboarding must finish through its own pages")
        XCTAssertEqual(page, 3, "The shipped onboarding has three pages, each with its own action")
        didWalkFirstLaunch = true
    }

    func select(tab: VocelloiOSTab) {
        let control = element(tab.identifier)
        XCTAssertTrue(VocelloUIWait.exists(control, timeout: 20))
        if !control.isSelected {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: control, timeout: 20))
        }
        XCTAssertTrue(
            VocelloUIWait.condition("tab \(tab.rawValue) to become selected", timeout: 15) {
                control.exists && control.isSelected
            }
        )
    }

    func select(mode: VocelloUIBenchMatrix.Mode) {
        select(tab: .studio)
        let control = element("generateSection_\(mode.rawValue)")
        XCTAssertTrue(VocelloUIWait.exists(control, timeout: 20))
        if !control.isSelected {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: control, timeout: 20))
        }
        XCTAssertTrue(
            VocelloUIWait.condition("Studio mode \(mode.rawValue) to become selected", timeout: 15) {
                control.exists && control.isSelected
            }
        )
        XCTAssertTrue(VocelloUIWait.exists(element(modeVisibleControlIdentifier(mode)), timeout: 20))
    }

    /// Follow genuine Settings navigation, including the tab's retained destination.
    func openSettingsRoot() {
        select(tab: .settings)
        let backIDs = ["iosAttributionDetailBackButton", "iosSettings_voiceModelsBackButton", "iosSettings_openSourceBackButton"]
            + ["audio", "appLanguage", "modelsFiles", "privacyPermissions", "accessibility", "about"].map { "iosSettings_\($0)BackButton" }
        for _ in 0..<3 {
            // A snapshot finds the retained pages' Back controls, the deepest page's first,
            // once the tab shows either a pushed page or its own root.
            var showing = Set<String>()
            _ = VocelloUIWait.settles("Settings to show a page", timeout: 10) {
                showing = Set(self.elementSnapshots { backIDs.contains($0.identifier) }.map(\.identifier))
                let root = self.element("screen_settings")
                return !showing.isEmpty || (root.exists && root.isHittable)
            }
            guard let backID = backIDs.first(where: showing.contains) else { break }
            let back = element(backID)
            XCTAssertTrue(revealSettingsElement(back, swipingUp: false))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: back, timeout: 20))
            XCTAssertTrue(VocelloUIWait.disappears(back, timeout: 20))
        }
        XCTAssertTrue(VocelloUIWait.exists(element("screen_settings"), timeout: 20))
    }

    func openSettingsPage(for identifier: String) {
        let category: String
        switch identifier {
        case "iosSettings_autoPlayToggle": category = "audio"
        case "iosSettings_voiceModelsRow", "iosSettings_savedOutputsRow": category = "modelsFiles"
        case "voiceCloning_consentAcknowledgment", "iosSettings_privacyPolicyRow", "iosSettings_termsRow", "iosSettings_openIOSSettingsRow": category = "privacyPermissions"
        case "iosSettings_reduceMotionToggle", "iosSettings_reduceTransparencyToggle": category = "accessibility"
        case "iosSettings_supportRow", "iosSettings_reportIssueRow", "iosSettings_openSourceRow", "iosSettings_sourceCodeRow", "iosSettings_versionLabel": category = "about"
        case "iosSettings_cellularDownloadsToggle": openVoiceModels(); return
        default: openSettingsRoot(); return
        }
        select(tab: .settings)
        if element("screen_settings_\(category)").exists { return }
        openSettingsRoot()
        let row = element("iosSettings_\(category)Row")
        XCTAssertTrue(VocelloUISettingsReveal.perform(row, in: app, swipingUp: true, requirement: .navigation))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: row, timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("screen_settings_\(category)"), timeout: 20))
    }

    /// Install, Update and Studio's install button ask before a model download starts (RF-41,
    /// Guideline 4.2.3(ii)); this confirms the alert the tap just presented.
    func confirmModelDownload() {
        XCTAssertTrue(VocelloUIWait.condition("the download confirmation", timeout: 30) {
            self.alertButton(id: "iosModelDownloadConfirmButton", englishLabel: "Download").exists
        }, "The download confirmation must appear")
        let confirm = alertButton(id: "iosModelDownloadConfirmButton", englishLabel: "Download")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: confirm, timeout: 20))
    }

    /// Dismisses the download confirmation with its Cancel button (RF-41).
    func dismissModelDownloadConfirmation() {
        XCTAssertTrue(VocelloUIWait.condition("the download confirmation", timeout: 30) {
            self.alertButton(id: "iosModelDownloadDismissButton", englishLabel: "Cancel", inAlertWith: "Download").exists
        }, "The download confirmation must appear")
        let dismiss = alertButton(id: "iosModelDownloadDismissButton", englishLabel: "Cancel", inAlertWith: "Download")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: dismiss, timeout: 20))
    }

    /// RF-41: no transfer starts while the confirmation waits or after it is dismissed. Not
    /// starting is the expected outcome, so a short settle window stands in for a wait.
    func assertNoModelTransferStarts(_ modelID: String) {
        let started = VocelloUIWait.settles("\(modelID) to start a download nobody confirmed", timeout: 3) {
            self.element("iosModelProgress_\(modelID)").exists
                || self.element("iosModelPhaseActivity_\(modelID)").exists
                || self.element("iosModelCancel_\(modelID)").exists
        }
        XCTAssertFalse(started, "\(modelID) must not download before its confirmation")
    }

    func openVoiceModels() {
        select(tab: .settings)
        if element("screen_voiceModels").exists { return }

        openSettingsPage(for: "iosSettings_voiceModelsRow")
        let row = element("iosSettings_voiceModelsRow")
        XCTAssertTrue(VocelloUIWait.exists(row, timeout: 20))
        XCTAssertTrue(VocelloUISettingsReveal.perform(row, in: app, swipingUp: false, requirement: .navigation))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: row, timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("screen_voiceModels"), timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("iosSettings_voiceModelsBackButton"), timeout: 20))
    }

    func leaveVoiceModels() {
        guard element("screen_voiceModels").exists else { return }
        let back = element("iosSettings_voiceModelsBackButton")
        XCTAssertTrue(VocelloUIWait.exists(back, timeout: 20))
        XCTAssertTrue(revealSettingsElement(back, swipingUp: false))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: back, timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("screen_settings_modelsFiles"), timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("iosSettings_voiceModelsRow"), timeout: 20))
    }

    func assertSettingsLandingArchitecture() {
        openSettingsRoot()
        XCTAssertTrue(VocelloUIWait.exists(element("screen_settings"), timeout: 20))

        for category in ["audio", "appLanguage", "modelsFiles", "privacyPermissions", "accessibility", "about"] {
            let row = element("iosSettings_\(category)Row")
            XCTAssertTrue(revealSettingsElement(row, swipingUp: true))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: row, timeout: 20))
            XCTAssertTrue(VocelloUIWait.exists(element("screen_settings_\(category)"), timeout: 20))
            let back = element("iosSettings_\(category)BackButton")
            XCTAssertTrue(VocelloUIWait.exists(back, timeout: 20))
            XCTAssertGreaterThanOrEqual(back.frame.height, 44)
            VocelloUIScreenshot.attach(app, named: "ios-settings-\(category)")
            openSettingsRoot()
        }
        XCTAssertTrue(revealSettingsElement(element("iosSettings_exportPurchaseRow"), swipingUp: true))

        for identifier in [
            "iosSettings_autoPlayToggle",
            "iosSettings_voiceModelsRow",
            "iosSettings_savedOutputsRow",
            "iosSettings_reduceMotionToggle",
            "iosSettings_reduceTransparencyToggle",
        ] {
            openSettingsPage(for: identifier)
            XCTAssertTrue(VocelloUIWait.exists(element(identifier), timeout: 20))
        }
        VocelloUIScreenshot.attach(app, named: "ios-settings-landing-audio-models")

        openSettingsPage(for: "voiceCloning_consentAcknowledgment")
        let consent = element("voiceCloning_consentAcknowledgment")
        XCTAssertTrue(VocelloUIWait.exists(consent, timeout: 20))
        XCTAssertTrue(revealSettingsElement(consent, swipingUp: true))
        for identifier in [
            "iosSettings_privacyPolicyRow",
            "iosSettings_termsRow",
            "iosSettings_openIOSSettingsRow",
            "iosSettings_supportRow",
            "iosSettings_reportIssueRow",
            "iosSettings_openSourceRow",
            "iosSettings_sourceCodeRow",
            "iosSettings_versionLabel",
        ] {
            openSettingsPage(for: identifier)
            XCTAssertTrue(VocelloUIWait.exists(element(identifier), timeout: 20))
        }
        VocelloUIScreenshot.attach(app, named: "ios-settings-landing-privacy-about")

        openSettingsPage(for: "iosSettings_openSourceRow")
        let attributions = element("iosSettings_openSourceRow")
        XCTAssertTrue(revealSettingsElement(attributions, swipingUp: true))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: attributions, timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("screen_openSourceLicenses"), timeout: 20))
        XCTAssertFalse(element("iosAttributionLoadError").exists)
        XCTAssertTrue(VocelloUIWait.exists(element("iosAttributionRow_vocello"), timeout: 20))
        VocelloUIScreenshot.attach(app, named: "ios-settings-open-source-licenses")
        assertModelAttributionRows()
        let openSourceBack = element("iosSettings_openSourceBackButton")
        XCTAssertTrue(revealSettingsElement(openSourceBack, swipingUp: false))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: openSourceBack, timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("screen_settings_about"), timeout: 20))

        openSettingsPage(for: "iosSettings_autoPlayToggle")
        XCTAssertTrue(revealSettingsElement(element("iosSettings_autoPlayToggle"), swipingUp: false))
    }

    /// RF-59: verify every shipped hybrid model artifact has an attribution row
    /// under Open Source & Licenses and drills into its detail view cleanly.
    /// Iterates in rendered order (`third_party_attributions.json`) so reveals
    /// scroll strictly downward without reversing direction.
    func assertModelAttributionRows() {
        for artifactID in ["pro_clone-speed", "pro_custom-speed", "pro_design-speed"] {
            let row = element("iosModelAttributionRow_\(artifactID)")
            XCTAssertTrue(revealSettingsElement(row, swipingUp: true))
            XCTAssertTrue(VocelloUIWait.exists(row, timeout: 20))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: row, timeout: 20))
            let detailBack = element("iosAttributionDetailBackButton")
            XCTAssertTrue(VocelloUIWait.exists(detailBack, timeout: 20))
            XCTAssertTrue(VocelloUIWait.exists(element("iosAttributionSourceLink"), timeout: 20))
            if artifactID == "pro_custom-speed" {
                VocelloUIScreenshot.attach(app, named: "ios-settings-model-attribution-\(artifactID)")
            }
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: detailBack, timeout: 20))
            XCTAssertTrue(VocelloUIWait.exists(element("screen_openSourceLicenses"), timeout: 20))
        }
    }

    /// Voice Models exposes each installed package with one non-color-dependent `Ready` status
    /// and a visible 44-point Remove action.
    func assertVisibleModelReadiness() {
        openVoiceModels()
        for modelID in ["pro_custom", "pro_design", "pro_clone"] {
            let status = app.staticTexts["iosModelStatus_\(modelID)"].firstMatch
            XCTAssertTrue(VocelloUIWait.exists(status, timeout: 60))
            XCTAssertTrue(VocelloUIWait.value(status, contains: "Ready", timeout: 20),
                          "Generation QA requires current Ready models; resolve Download, Update or Repair in Voice Models first")

            let installedControl = element("iosModelDelete_\(modelID)")
            XCTAssertTrue(VocelloUIWait.exists(installedControl, timeout: 60))
            XCTAssertTrue(revealSettingsElement(installedControl, swipingUp: true))
            XCTAssertTrue(installedControl.isHittable)

            for unavailableState in ["Download", "Repair", "Cancel", "Retry"] {
                XCTAssertFalse(
                    self.element("iosModel\(unavailableState)_\(modelID)").exists,
                    "Installed model \(modelID) must not expose its \(unavailableState) control"
                )
            }
        }
        VocelloUIScreenshot.attach(app, named: "ios-settings-voice-models-ready")
        leaveVoiceModels()
    }

    /// Benchmarks require a real `play()` scheduling event so the typed
    /// frontend row can report playback latency and buffer health. Exercise
    /// the genuine visible Settings control and return the user's original
    /// preference so the caller can restore it after the matrix.
    @discardableResult
    func ensureAutoplayEnabled() -> Bool {
        select(tab: .settings)
        openSettingsPage(for: "iosSettings_autoPlayToggle")
        let toggle = element("iosSettings_autoPlayToggle")
        XCTAssertTrue(VocelloUIWait.exists(toggle, timeout: 20))
        XCTAssertTrue(revealSettingsElement(toggle, swipingUp: false))
        guard let wasEnabled = VocelloUIToggle.state(of: toggle) else {
            XCTFail("Auto-play toggle exposed an unknown value; refusing to mutate it")
            return true
        }
        if !wasEnabled {
            // Register the rollback before touching the production control.
            // If the tap or its assertion aborts, endSession still owns the
            // original preference and restores it through this same UI.
            pendingAutoplayPreferenceRestore = wasEnabled
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: toggle, timeout: 20))
            XCTAssertTrue(
                VocelloUIWait.condition("Auto-play toggle to become enabled", timeout: 15) {
                    VocelloUIToggle.state(of: toggle) == true
                }
            )
        }
        return wasEnabled
    }

    func restoreAutoplayPreference(originallyEnabled: Bool) {
        guard !originallyEnabled else { return }
        pendingAutoplayPreferenceRestore = originallyEnabled
        restorePendingAutoplayPreference()
    }

    /// Clone acceptance uses the same persistent preference as production.
    /// Establish it through the genuine visible Settings row before any
    /// relaunch so every benchmark session starts from an explicit consent
    /// state without a hidden launch override.
    func ensureCloneConsentEnabled() {
        select(tab: .settings)
        openSettingsPage(for: "voiceCloning_consentAcknowledgment")
        let consent = element("voiceCloning_consentAcknowledgment")
        XCTAssertTrue(VocelloUIWait.exists(consent, timeout: 20))
        XCTAssertTrue(revealSettingsElement(consent, swipingUp: true))
        guard let consentState = VocelloUIToggle.state(of: consent) else {
            XCTFail("Clone consent exposed an unknown value; refusing to mutate it")
            return
        }
        if !consentState {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: consent, timeout: 20))
            XCTAssertTrue(
                VocelloUIWait.condition("Clone consent to become enabled", timeout: 15) {
                    VocelloUIToggle.state(of: consent) == true
                }
            )
        }
    }

    /// Idempotent visible-UI cleanup. The benchmark's explicit defer normally
    /// calls this first; endSession repeats it only when an earlier assertion
    /// prevented that defer from being registered or completed.
    private func restorePendingAutoplayPreference() {
        guard pendingAutoplayPreferenceRestore == false, session != nil else { return }
        if element("voiceBrief_editor").exists {
            let confirm = element("voiceBrief_confirm")
            if confirm.exists, confirm.isEnabled {
                _ = VocelloUIPrimaryAction.perform(on: confirm, timeout: 10)
            } else {
                element("voiceBrief_editor").swipeDown()
            }
            _ = VocelloUIWait.settles("voice brief sheet to close before restoring autoplay", timeout: 10) {
                !self.element("voiceBrief_editor").exists
            }
        }
        select(tab: .settings)
        openSettingsPage(for: "iosSettings_autoPlayToggle")
        let toggle = element("iosSettings_autoPlayToggle")
        XCTAssertTrue(VocelloUIWait.exists(toggle, timeout: 20))
        XCTAssertTrue(revealSettingsElement(toggle, swipingUp: false))
        guard let currentState = VocelloUIToggle.state(of: toggle) else {
            XCTFail("Auto-play toggle exposed an unknown value; refusing to restore it blindly")
            return
        }
        if currentState {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: toggle, timeout: 20))
            XCTAssertTrue(
                VocelloUIWait.condition("Auto-play toggle to restore disabled", timeout: 15) {
                    VocelloUIToggle.state(of: toggle) == false
                }
            )
        }
        if VocelloUIToggle.state(of: toggle) == false {
            pendingAutoplayPreferenceRestore = nil
        }
    }

    func revealSettingsElement(_ target: XCUIElement, swipingUp: Bool) -> Bool {
        VocelloUISettingsReveal.perform(target, in: app, swipingUp: swipingUp)
    }

    /// AUD-09: smoke and the clone benchmark use the benchmark clone voice but
    /// never create it. An absent voice is a missing fixture, reported with its
    /// enrollment route rather than as a generic timeout.
    static let absentCloneFixtureMessage = """
        Absent fixture: Saved Voices has no "\(VocelloUIBenchMatrix.cloneVoiceID)", and this lane never \
        creates it. Enroll it first (scripts/ui_test.sh ios enroll-clone-fixture after staging the \
        reference WAV and .txt sidecar in the app's Documents, or headless scripts/ios_device.sh \
        enroll-clone-fixture), then rerun. On an installed candidate, run its clone-voice row \
        (scripts/ui_test.sh ios smoke --preinstalled-candidate DIR --scenario clone-voice) instead.
        """

    @discardableResult
    func assertRequiredCloneVoice() -> XCUIElement {
        select(tab: .voices)
        let savedVoice = element("voicesRow_saved_\(VocelloUIBenchMatrix.cloneVoiceID)")
        // The raw wait: the shared waits record their own generic failure on timeout.
        if !savedVoice.waitForExistence(timeout: 60) {
            XCTFail(Self.absentCloneFixtureMessage)
        }
        XCTAssertTrue(
            VocelloUIWait.condition("benchmark clone voice to be visible", timeout: 20) {
                savedVoice.exists && savedVoice.isHittable
            }
        )
        return savedVoice
    }

    func prepare(mode: VocelloUIBenchMatrix.Mode) {
        switch mode {
        case .custom:
            select(mode: .custom)
        case .design:
            select(mode: .design)
            setExactVoiceDesignBrief()
        case .clone:
            let savedVoice = assertRequiredCloneVoice()
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: savedVoice, timeout: 20))
            XCTAssertTrue(
                VocelloUIWait.condition("saved voice handoff to select Clone mode", timeout: 30) {
                    let clone = self.element("generateSection_clone")
                    return clone.exists && clone.isSelected
                }
            )
            let selectedReference = element("studioChip_reference")
            XCTAssertTrue(VocelloUIWait.exists(selectedReference, timeout: 30))
            // Proactive priming is a best-effort optimization. The production
            // Generate action performs required preparation on demand.
            XCTAssertTrue(
                VocelloUIWait.label(
                    selectedReference,
                    contains: VocelloUIBenchMatrix.cloneVoiceID,
                    timeout: 30
                ),
                "The visible Clone reference must match the exact benchmark voice"
            )
        }

        XCTAssertFalse(
            element("textInput_installModelButton").exists,
            "The selected mode must use its visibly installed model"
        )
    }

    func replaceScript(with text: String) {
        let editor = element("textInput_textEditor")
        XCTAssertTrue(VocelloUIWait.exists(editor, timeout: 20))
        let clear = element("textInput_clearButton")
        if text.isEmpty {
            if clear.exists {
                XCTAssertTrue(VocelloUIPrimaryAction.perform(on: clear, timeout: 20))
                XCTAssertTrue(
                    VocelloUIWait.condition("composer to clear through its visible control", timeout: 15) {
                        let value = editor.value as? String
                        return !clear.exists && (value == nil || value?.isEmpty == true)
                    }
                )
            }
        } else if (editor.value as? String) != text {
            if clear.exists {
                XCTAssertTrue(VocelloUIPrimaryAction.perform(on: clear, timeout: 20))
                XCTAssertTrue(
                    VocelloUIWait.condition("composer to clear through its visible control", timeout: 15) {
                        let value = editor.value as? String
                        return !clear.exists && (value == nil || value?.isEmpty == true)
                    }
                )
            }
            // Return is Done on this editor: typed with the script, it dismisses the
            // keyboard in the same call instead of a second keyboard round trip.
            // Measured lanes keep the separate Return, so their pauses before a take stay as before.
            XCTAssertTrue(VocelloUITextEntry.replace(
                in: editor, with: text, submit: !Self.keepsSteadyWaitCadence, timeout: 20))
        }

        XCTAssertTrue(
            VocelloUIWait.condition("composer to contain the entered script", timeout: 15) {
                if text.isEmpty {
                    let value = editor.value as? String
                    return !clear.exists && (value == nil || value?.isEmpty == true)
                }
                return (editor.value as? String) == text
            }
        )

        if text.isEmpty {
            XCTAssertFalse(element("textInput_longFormIndicator").exists)
        }

        // The production editor configures Return as Done, so this is a semantic
        // keyboard dismissal rather than a coordinate tap. After a submitted entry the
        // keyboard may still be animating out; only one that stays needs a Return.
        let keyboardGone = VocelloUIWait.settles("the keyboard to leave", timeout: 2) {
            !self.app.keyboards.firstMatch.exists
        }
        if !keyboardGone, app.keyboards.firstMatch.exists {
            editor.typeText("\n")
        }
        XCTAssertTrue(
            VocelloUIWait.condition("software keyboard to dismiss", timeout: 15) {
                !self.app.keyboards.firstMatch.exists
            }
        )
    }

    /// Starts a real production generation and proves that streaming has
    /// reached both its visible live player and its genuine Cancel control.
    func startGenerationAndWaitForLivePreview() {
        let generate = element("textInput_generateButton")
        let liveCancel = element("studio_livePreview_cancel")
        let livePlayer = element("studio_livePreview_playPause")
        let completedPlayer = element("studio_inlinePlayer_playPause")
        let generationError = element("textInput_generationError")

        XCTAssertTrue(VocelloUIWait.enabled(generate, timeout: 60))
        XCTAssertFalse(completedPlayer.exists, "Cancellation proof must start without a completed player")
        XCTAssertFalse(generationError.exists, "Cancellation proof must not begin from an error state")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: generate, timeout: 20))
        XCTAssertTrue(
            VocelloUIWait.condition("streaming generation to expose live player and Cancel", timeout: 120) {
                liveCancel.exists
                    && liveCancel.isHittable
                    && livePlayer.exists
                    && !generationError.exists
            }
        )
    }

    /// Cancels through the visible production control and proves the composer
    /// has reached a terminal, reusable state without retaining either player.
    func cancelActiveGenerationAndAssertTerminalUI() {
        let generate = element("textInput_generateButton")
        let liveCancel = element("studio_livePreview_cancel")
        let livePlayer = element("studio_livePreview_playPause")
        let completedPlayer = element("studio_inlinePlayer_playPause")
        let generationError = element("textInput_generationError")

        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: liveCancel, timeout: 20))
        XCTAssertTrue(
            VocelloUIWait.condition("cancelled generation to return to reusable terminal UI", timeout: 60) {
                !liveCancel.exists
                    && !livePlayer.exists
                    && !completedPlayer.exists
                    && generate.exists
                    && generate.isEnabled
                    && !generationError.exists
            }
        )
    }

    /// Starts a real production generation and waits for the runtime memory
    /// policy to cancel it. Since U23 (e9286e8f) such a take says why: the
    /// localized "stopped to free memory" notice holds the action slot until the
    /// next take starts. Typed cause and cancel-before-unload ordering are
    /// validated from pulled device diagnostics by `scripts/ui_test.sh`.
    func startGenerationAndWaitForAutomaticMemoryPressureTerminal() {
        let generate = element("textInput_generateButton")
        let cancel = element("textInput_cancelButton")
        let livePlayer = element("studio_livePreview_playPause")
        let completedPlayer = element("studio_inlinePlayer_playPause")
        let generationError = element("textInput_generationError")

        XCTAssertTrue(VocelloUIWait.enabled(generate, timeout: 60))
        XCTAssertFalse(completedPlayer.exists)
        XCTAssertFalse(generationError.exists)
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: generate, timeout: 20))

        // The one-shot guard may cancel and fully unload before XCUITest can
        // obtain its next accessibility snapshot. Do not require that brief
        // loading state to remain visible. The run-scoped diagnostics gate
        // proves the Generate tap produced the ordered critical signal,
        // typed cancellation, and full unload; the checks below prove the UI
        // returned cleanly and that the runtime can generate again afterward.
        XCTAssertTrue(
            VocelloUIWait.condition("memory-pressure stop notice", timeout: 120) {
                generationError.exists && !cancel.exists && !livePlayer.exists && !completedPlayer.exists
            }
        )
        XCTAssertTrue(
            VocelloUIWait.label(generationError, contains: "free memory", timeout: 10),
            "A take the engine stops for memory must say so (U23)"
        )
        XCTAssertFalse(completedPlayer.exists, "Memory-pressure cancellation must not surface an output")
    }

    func replaceHistorySearch(with query: String) {
        select(tab: .history)
        // SwiftUI propagates the container identifier to the decorative
        // magnifying-glass image as well as the underlying UITextField. Query
        // the genuine editable control explicitly so the image can never win
        // an `.any.firstMatch` lookup.
        let searchField = app.textFields["historySearchField"].firstMatch
        XCTAssertTrue(VocelloUIWait.exists(searchField, timeout: 30))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: searchField, timeout: 20))
        XCTAssertTrue(VocelloUIWait.condition("History keyboard ready", timeout: 15) {
            searchField.isHittable && self.app.keyboards.firstMatch.exists
        })
        // A tap can put the caret in the middle of the existing query. Counting
        // backspaces from there leaves a suffix, especially before a long query.
        // Use the production search-only Clear button (not History's delete menu)
        // and prove empty state before one non-retried replacement.
        let clear = app.buttons["historySearchField"].firstMatch
        if clear.exists {
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: clear, timeout: 20))
        }
        // IOSSearchField exposes Clear exactly when its bound text is nonempty.
        // An empty native field can report nil, an empty string or a placeholder;
        // the actual production button's disappearance is the empty-state proof.
        XCTAssertTrue(VocelloUIWait.condition("History search to clear", timeout: 15) {
            searchField.isHittable && self.app.keyboards.firstMatch.exists && !clear.exists
        })
        // Empty queries are proven by the conditional Clear control, not a
        // native accessibility value that may instead contain a placeholder.
        guard !query.isEmpty else { return }
        searchField.typeText(query)
        XCTAssertTrue(
            VocelloUIWait.condition("History search to match the requested token", timeout: 15) {
                (searchField.value as? String) == query
            }
        )
    }

    /// Reveals one exact saved voice through the production search field before
    /// returning its row and overflow menu. Saved rows live in a lazy stack, so
    /// `exists` alone is not activation evidence: an off-screen descendant can
    /// exist with an invalid hit point. The filtered row must expose finite,
    /// unobscured 44-point activation geometry before a destructive journey may
    /// continue.
    func revealSavedVoiceControls(
        named voiceName: String,
        timeout: TimeInterval = 30
    ) -> (row: XCUIElement, menu: XCUIElement)? {
        select(tab: .voices)
        let searchField = app.textFields["voicesSearchField"].firstMatch
        guard VocelloUIWait.exists(searchField, timeout: timeout) else { return nil }
        guard VocelloUITextEntry.replace(in: searchField, with: voiceName, timeout: 20) else {
            return nil
        }

        let row = element("voicesRow_saved_\(voiceName)")
        guard row.waitForExistence(timeout: 5) else {
            clearVoicesSearch()
            return nil
        }

        let menu = element("voicesRowMenu_\(voiceName)")
        guard VocelloUIWait.condition(
            "saved voice row and menu to expose valid activation geometry",
            timeout: timeout,
            evaluate: {
                let rowFrame = row.frame
                let menuFrame = menu.frame
                return row.exists
                    && menu.exists
                    && menu.isEnabled
                    && self.isValidActivationFrame(rowFrame)
                    && self.isValidActivationFrame(menuFrame)
                    && row.isHittable
                    && menu.isHittable
            }
        ) else {
            return nil
        }
        return (row, menu)
    }

    func clearVoicesSearch() {
        let searchField = app.textFields["voicesSearchField"].firstMatch
        guard searchField.exists else { return }
        XCTAssertTrue(VocelloUITextEntry.replace(in: searchField, with: "", timeout: 20))
        if app.keyboards.firstMatch.exists {
            // The floating tab dock is fully covered by the software keyboard.
            // Submit the genuine search field and prove the keyboard is gone
            // before a caller attempts a tab transition.
            searchField.typeText("\n")
            XCTAssertTrue(
                VocelloUIWait.condition("Voices search keyboard to dismiss", timeout: 15) {
                    !self.app.keyboards.firstMatch.exists
                }
            )
        }
    }

    private func isValidActivationFrame(_ frame: CGRect) -> Bool {
        !frame.isNull
            && !frame.isInfinite
            && frame.origin.x.isFinite
            && frame.origin.y.isFinite
            && frame.width.isFinite
            && frame.height.isFinite
            && frame.width >= 44
            && frame.height >= 44
    }

    func historyRows() -> XCUIElementQuery {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "historyRow_"))
    }

    /// Uses only visible production state: enabled Generate before the action,
    /// the completed inline player after it, and no visible generation error.
    /// `startingFromNotice`: the previous take ended in a notice that holds the
    /// action slot (U23's memory stop); tapping it is Retry with the current script.
    func generateAndWaitForCompletedPlayer(
        timeout: TimeInterval,
        startingFromNotice: Bool = false,
        failTestOnVisibleError: Bool = true,
        onVisibleError: ((String) -> Void)? = nil
    ) -> String {
        let generate = element("textInput_generateButton")
        let cancel = element("textInput_cancelButton")
        let livePlayer = element("studio_livePreview_playPause")
        let completedPlayer = element("studio_inlinePlayer_playPause")
        let generationError = element("textInput_generationError")
        let replacesCompletedPlayer = completedPlayer.exists

        if startingFromNotice {
            XCTAssertTrue(VocelloUIWait.enabled(generationError, timeout: 60))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: generationError, timeout: 20))
            // The new attempt clears the notice; until it does, a stale notice
            // must not read as this take's terminal error.
            XCTAssertTrue(VocelloUIWait.disappears(generationError, timeout: 30))
        } else {
            XCTAssertTrue(VocelloUIWait.enabled(generate, timeout: 60))
            XCTAssertFalse(generationError.exists, "Generate must not begin from an error state")
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: generate, timeout: 20))
        }
        // The take is the measured window of the benchmark lanes: keep its wait cadence.
        VocelloUIWait.withSteadyCadence {
            XCTAssertTrue(
                VocelloUIWait.condition("generation to visibly start", timeout: 30) {
                    cancel.exists || livePlayer.exists || !generate.exists || !generate.isEnabled
                }
            )
            if replacesCompletedPlayer {
                XCTAssertTrue(
                    VocelloUIWait.condition("previous completed player to enter the next generation", timeout: 30) {
                        !completedPlayer.exists
                    }
                )
            }
            XCTAssertTrue(
                VocelloUIWait.condition("generation to finish or expose an error", timeout: timeout) {
                    completedPlayer.exists || generationError.exists
                }
            )
        }
        if generationError.exists {
            // Preserve the genuine visible terminal state before the assertion
            // unwinds the test session. XCTest's automatic hierarchy snapshots
            // can otherwise stop at the preceding Generating frame.
            VocelloUIScreenshot.attach(app, named: "ios-generation-visible-error")
            let visibleError = [
                generationError.label,
                generationError.value as? String,
            ]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
            onVisibleError?(visibleError.isEmpty ? "Visible generation error" : visibleError)
            if failTestOnVisibleError {
                XCTFail("Generation exposed its visible error control: \(visibleError)")
            }
            return ""
        }
        XCTAssertTrue(VocelloUIWait.exists(completedPlayer, timeout: 5))
        XCTAssertTrue(
            VocelloUIWait.condition("completed player to replace live generation UI", timeout: 20) {
                completedPlayer.exists && !livePlayer.exists && !cancel.exists && !generationError.exists
            }
        )
        let prefix = "studio_inlinePlayer_generation_"
        let identifiedCard = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
            .firstMatch
        XCTAssertTrue(VocelloUIWait.exists(identifiedCard, timeout: 10))
        let generationID = String(identifiedCard.identifier.dropFirst(prefix.count))
        XCTAssertNotNil(UUID(uuidString: generationID), "Completed player must expose its genuine generation UUID")
        return generationID
    }

    /// Clears a completed take through its visible production controls, then
    /// proves the Studio composer is ready for the next warm take.
    func dismissCompletedPlayerAndAssertGenerateReady() {
        let player = element("studio_inlinePlayer_playPause")
        let dismiss = element("studio_inlinePlayer_dismiss")
        let confirm = element("studio_inlinePlayer_dismissConfirm")
        XCTAssertTrue(VocelloUIWait.exists(player, timeout: 10))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: dismiss, timeout: 15))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: confirm, timeout: 15))
        XCTAssertTrue(VocelloUIWait.disappears(player, timeout: 20))
        XCTAssertTrue(VocelloUIWait.enabled(element("textInput_generateButton"), timeout: 30))
        XCTAssertFalse(element("textInput_generationError").exists)
    }

    /// Read-only census of the filtered production list, including lazy rows.
    /// The search term narrows results but NEVER grants mutation authority.
    func historyRowCensus(expectedScript: String) -> [String]? {
        select(tab: .history)
        let search = app.textFields["historySearchField"].firstMatch
        guard VocelloUIWait.exists(search, timeout: 20) else { return nil }
        if (search.value as? String) != expectedScript {
            replaceHistorySearch(with: expectedScript)
        }
        dismissHistorySearchKeyboardIfNeeded()
        // History debounces search. Poll for a stable visible result, rather
        // than sleeping or treating the editor's value as completed filtering.
        var lastSignature = ""
        var stableSince = ProcessInfo.processInfo.systemUptime
        guard VocelloUIWait.condition("History search results to settle", timeout: 15, evaluate: {
            let signature = self.historyViewportSignature() ?? "<no snapshot>"
            if signature != lastSignature {
                lastSignature = signature
                stableSince = ProcessInfo.processInfo.systemUptime
            }
            return ProcessInfo.processInfo.systemUptime - stableSince >= 0.75
        }) else { return nil }

        let scroll = app.scrollViews.firstMatch
        guard VocelloUIWait.exists(scroll, timeout: 10) else { return nil }
        // Establish the leading edge first, even after a previous census left
        // the lazy list at its end. Exhaustion is an observed viewport condition.
        var reachedTop = false
        for _ in 0..<64 {
            guard let before = historyViewportSignature() else { return censusSnapshotFailed() }
            scroll.swipeDown()
            guard let after = historyViewportSignature() else { return censusSnapshotFailed() }
            if after == before { reachedTop = true; break }
        }
        guard reachedTop else {
            XCTFail("History census could not establish the top within its safety bound")
            return nil
        }
        var identifiers = Set<String>()
        for _ in 0..<64 {
            let rowPrefix = "historyRow_"
            guard let rows = strictElementSnapshots(where: { $0.identifier.hasPrefix(rowPrefix) }) else {
                return censusSnapshotFailed()
            }
            let ids = rows.map { String($0.identifier.dropFirst(rowPrefix.count)) }
            guard Set(ids).count == ids.count,
                  ids.allSatisfy({ $0.range(of: #"^generation-[1-9][0-9]*$"#, options: .regularExpression) != nil }) else {
                XCTFail("History census contains duplicate or non-persisted row identities")
                return nil
            }
            identifiers.formUnion(ids)
            guard let before = historyViewportSignature() else { return censusSnapshotFailed() }
            guard ids.isEmpty || !before.isEmpty else {
                XCTFail("History rows exist but no row action is visible; census cannot prove exhaustion")
                return nil
            }
            scroll.swipeUp()
            guard let after = historyViewportSignature() else { return censusSnapshotFailed() }
            if after == before { return identifiers.sorted() }
        }
        XCTFail("History census exceeded its bound; no History mutation is authorized")
        return nil
    }

    /// A census that cannot read the screen proves nothing about History.
    private func censusSnapshotFailed() -> [String]? {
        XCTFail("History census could not take an accessibility snapshot")
        return nil
    }

    /// The History rows in view, from one snapshot: each tappable row's identifier and
    /// geometry where it lies wholly inside the window above the tab dock. Querying
    /// `isHittable` and the frame row by row cost several requests per row per look.
    func historyViewportSignature() -> String? {
        let dock = element("rootTabDock")
        let bottom = dock.exists ? dock.frame.minY : app.windows.firstMatch.frame.maxY
        return strictElementSnapshots { $0.identifier.hasPrefix("historyRowTap_") }?
            .filter { !$0.frame.isEmpty && $0.frame.minY >= 0 && $0.frame.maxY <= bottom }
            .sorted { $0.frame.minY < $1.frame.minY }
            .map { "\($0.identifier):\(Int($0.frame.minY)):\(Int($0.frame.height))" }
            .joined(separator: "|")
    }

    func revealHistoryRow(_ rowID: String) -> XCUIElement? {
        let row = element("historyRowTap_\(rowID)")
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<64 {
            if row.exists && row.isHittable { return row }
            guard let before = historyViewportSignature() else { break }
            scroll.swipeDown()
            if historyViewportSignature() == before { break }
        }
        XCTFail("The exact observed History row is not reachable")
        return nil
    }

    /// The genuine full-player transcript of one History row, read before the player
    /// closes again; `beforeClosing` sees it while the player is still open. Nil when
    /// the row or its player cannot be reached or the transcript has no text value.
    func historyTranscript(rowID: String, beforeClosing: ((String) -> Void)? = nil) -> String? {
        guard let rowAction = revealHistoryRow(rowID),
              VocelloUIPrimaryAction.perform(on: rowAction, timeout: 20) else { return nil }
        let transcript = element("iosPlayer_transcript")
        guard VocelloUIWait.exists(transcript, timeout: 20) else { return nil }
        let observed = transcript.value as? String
        beforeClosing?(observed ?? "<missing String value>")
        guard VocelloUIPrimaryAction.perform(on: element("iosPlayer_close"), timeout: 20),
              VocelloUIWait.disappears(transcript, timeout: 20) else { return nil }
        guard let observed else {
            XCTFail("History row \(rowID) shows no transcript text")
            return nil
        }
        return observed
    }

    /// Verify the genuine full-player transcript before any menu mutation.
    func verifyHistoryTranscript(rowID: String, expectedScript: String) -> Bool {
        let observed = historyTranscript(rowID: rowID) { observed in
            guard observed != expectedScript else { return }
            // Capture before dismissing: failure teardown cannot recover a value that
            // has already left the accessibility tree. Attachments stay private.
            let attachment = XCTAttachment(string: observed)
            attachment.name = "history-transcript-mismatch-\(rowID).txt"
            attachment.lifetime = .keepAlways
            self.add(attachment)
        }
        guard let observed else { return false }
        guard observed == expectedScript else {
            XCTFail("Observed History row full transcript differs from the frozen plan")
            return false
        }
        return true
    }

    func dismissHistorySearchKeyboardIfNeeded() {
        guard app.keyboards.firstMatch.exists else { return }
        let searchField = app.textFields["historySearchField"].firstMatch
        XCTAssertTrue(searchField.exists)
        searchField.typeText("\n")
        XCTAssertTrue(
            VocelloUIWait.condition("History search keyboard to dismiss", timeout: 15) {
                !self.app.keyboards.firstMatch.exists
            }
        )
    }

    func timeout(for take: VocelloUIBenchMatrix.Take) -> TimeInterval {
        switch take.length {
        case .long: return take.warmState == .cold ? 360 : 300
        case .medium: return take.warmState == .cold ? 300 : 240
        case .short: return take.warmState == .cold ? 240 : 180
        }
    }

    private func setExactVoiceDesignBrief() {
        XCTAssertTrue(
            VocelloUIPrimaryAction.perform(on: element("studioChip_voiceBrief"), timeout: 20)
        )
        let editor = element("voiceBrief_editor")
        XCTAssertTrue(VocelloUIWait.exists(editor, timeout: 20))
        if ((editor.value as? String) ?? "") != VocelloUIBenchMatrix.voiceDesignBrief {
            XCTAssertTrue(
                VocelloUITextEntry.replace(
                    in: editor,
                    with: VocelloUIBenchMatrix.voiceDesignBrief,
                    timeout: 20
                )
            )
            XCTAssertTrue(
                VocelloUIWait.condition("voice-design brief to match the benchmark fixture", timeout: 15) {
                    (editor.value as? String) == VocelloUIBenchMatrix.voiceDesignBrief
                }
            )
        }
        let confirm = element("voiceBrief_confirm")
        XCTAssertTrue(VocelloUIWait.enabled(confirm, timeout: 15))
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: confirm, timeout: 15))
        XCTAssertTrue(VocelloUIWait.disappears(confirm, timeout: 20))
    }

    private func modeVisibleControlIdentifier(_ mode: VocelloUIBenchMatrix.Mode) -> String {
        switch mode {
        case .custom: return "studioChip_voice"
        case .design: return "studioChip_voiceBrief"
        case .clone: return "studioChip_reference"
        }
    }

    /// These pure checks run inside every selected physical-device lane, so a
    /// platform bridging change cannot silently turn an unknown value into a tap.
    private func assertToggleNormalizerContract() {
        XCTAssertEqual(VocelloUIToggle.state(from: true), true)
        XCTAssertEqual(VocelloUIToggle.state(from: false), false)
        XCTAssertEqual(VocelloUIToggle.state(from: NSNumber(value: 1)), true)
        XCTAssertEqual(VocelloUIToggle.state(from: NSNumber(value: 0)), false)
        XCTAssertEqual(VocelloUIToggle.state(from: "1"), true)
        XCTAssertEqual(VocelloUIToggle.state(from: "0"), false)
        XCTAssertNil(VocelloUIToggle.state(from: "Activé"))
        XCTAssertNil(
            VocelloUIToggle.mutationRequired(currentValue: "Activé", desiredState: true),
            "An unknown localized value must never authorize a mutation"
        )
    }

    func collectAccessibilityAuditIssues(
        on surface: String,
        for types: XCUIAccessibilityAuditType = .all
    ) throws -> [String] {
        var found: [String] = []
        try app.performAccessibilityAudit(for: types) { issue in
            let identifier = issue.element?.identifier ?? ""
            let idLabel = identifier.isEmpty ? "-" : identifier
            var parts = [
                "\(surface): \(issue.compactDescription) [\(idLabel)]",
                "audit=\(issue.auditType.rawValue)",
            ]
            if let element = issue.element {
                let frame = element.frame
                let rect = "\(Int(frame.origin.x.rounded())),\(Int(frame.origin.y.rounded())),\(Int(frame.size.width.rounded()))x\(Int(frame.size.height.rounded()))"
                parts.append("type=\(element.elementType.rawValue)")
                parts.append("frame=(\(rect))")
            }
            found.append(parts.joined(separator: " "))
            return true
        }
        return found
    }
}
