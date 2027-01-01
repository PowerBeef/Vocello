import AppKit
import CoreGraphics
import Foundation
import XCTest

enum VocelloMacScreen: String, CaseIterable {
    case customVoice
    case voiceDesign
    case voiceCloning
    case history
    case voices
    case settings

    var sidebarID: String { "sidebar_\(rawValue)" }

    var screenID: String { "screen_\(rawValue)" }
}

@MainActor
class VocelloMacUITestCase: XCTestCase {
    private(set) var session: VocelloUIApplicationSession!
    private var pendingAutoplayPreferenceRestore: Bool?
    private var pendingInterfaceLanguageRestore: String?
    /// The interface language the session last confirmed, so an unchanged one is not
    /// restored at teardown (a Settings round trip per test).
    private var currentInterfaceLanguage: String?
    /// Studio modes whose visible variant the benchmark switched to Speed, with
    /// the variant kind to restore.
    private var pendingVariantRestore: [VocelloMacScreen: String] = [:]
    private static let interfaceLanguageNames = [
        "system": "System Default", "en": "English", "fr": "Français", "es": "Español",
        "de": "Deutsch", "it": "Italiano", "pt-BR": "Português (Brasil)", "zh-Hans": "简体中文",
        "ja": "日本語", "ko": "한국어", "ru": "Русский",
    ]

    var app: XCUIApplication { session.app }

    var additionalLaunchEnvironment: [String: String] { [:] }

    /// A measured lane (benchmark, perf) keeps XCTest's one-second wait cadence for its
    /// whole run, so the pauses around each take or window, and the records taken under
    /// them, stay comparable with earlier baselines.
    class var keepsSteadyWaitCadence: Bool { false }

    /// Lanes whose evidence depends on the click and typing paths keep them: perf times
    /// those paths, the benchmark keeps its sidebar clicks as its baselines ran them (it
    /// pastes its scripts outside its timed windows), marketing captures the sidebar as a
    /// click leaves it, and the auto-language lane types its tracked sentence. Everyone else navigates with
    /// ⌘1–⌘6 and pastes scripts.
    class var keepsClickAndTypePaths: Bool { keepsSteadyWaitCadence }

    func beginSession(
        additionalArguments: [String] = [],
        englishInterface: Bool = true,
        appSupportDirectory: URL? = nil
    ) {
        // A shortcut can be the runner's first event. Set up AppKit's WindowServer
        // connection before XCTest resolves its display, even with automatic captures off.
        _ = NSApplication.shared
        continueAfterFailure = false
        VocelloUIWait.resetCadence(steady: Self.keepsSteadyWaitCadence)
        session = VocelloUIApplicationSession()
        VocelloUIInterruptionSentinel.install(on: self)
        var environment = additionalLaunchEnvironment
        if let appSupportDirectory {
            environment["QWENVOICE_APP_SUPPORT_DIR"] = appSupportDirectory.path
        }
        launchApp(additionalEnvironment: environment, additionalArguments: additionalArguments)
        if englishInterface {
            preserveInterfaceLanguage()
            if currentInterfaceLanguage != "en" { selectInterfaceLanguage("en") }
            navigate(to: .customVoice)
        }
    }

    func endSession() {
        cleanUpPerTest()
        session?.terminate()
        session = nil
    }

    /// XCTest's stop-on-failure abort bypasses Swift `defer`, which is how most
    /// journeys end their session. Releasing it here (idempotent) restores the
    /// visible Auto-play preference and terminates the app on every exit path.
    override func tearDown() async throws {
        attachFailureScreenshotIfFailed()
        endSession()
        try await super.tearDown()
    }

    func cleanUpPerTest() {
        if session != nil {
            // Escape dismisses an open menu and is harmless otherwise. Avoid
            // enumerating the entire History accessibility tree just to ask.
            app.typeKey(.escape, modifierFlags: [])
        }
        if let original = pendingInterfaceLanguageRestore, session != nil {
            pendingInterfaceLanguageRestore = nil
            if original != currentInterfaceLanguage { selectInterfaceLanguage(original) }
        }
        restorePendingAutoplayPreference()
        restorePendingVariantChoices()
    }

    /// Selects a genuine menu item by its stable identifier, then reads its visible value.
    func selectInterfaceLanguage(_ identifier: String) {
        // Until the new choice is confirmed, teardown must not skip its restore.
        currentInterfaceLanguage = nil
        openSettingsCategory("appLanguage")
        let picker = element("settings_appLanguage")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: picker, timeout: 20))
        let choice = element("settings_appLanguageOption_\(identifier)", type: .menuItem)
        XCTAssertTrue(VocelloUIWait.exists(choice, timeout: 10))
        // AppKit aligns a popup with its selected row. Earlier choices can be
        // above the display when Russian is selected; keyboard navigation scrolls
        // the genuine menu until the target is visible, without coordinate clicks.
        let menu = picker.descendants(matching: .menu).firstMatch
        if !choice.isHittable, menu.exists {
            let direction: XCUIKeyboardKey = choice.frame.midY < menu.frame.midY ? .upArrow : .downArrow
            for _ in 0..<Self.interfaceLanguageNames.count {
                if choice.isHittable { break }
                app.typeKey(direction, modifierFlags: [])
            }
        }
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: choice, timeout: 10))
        if VocelloUIWait.value(picker, contains: Self.interfaceLanguageNames[identifier]!, timeout: 10) {
            currentInterfaceLanguage = identifier
        }
    }

    func preserveInterfaceLanguage() {
        openSettingsCategory("appLanguage")
        let picker = element("settings_appLanguage")
        guard let value = picker.value as? String,
              let identifier = Self.interfaceLanguageNames.first(where: { $0.value == value })?.key else {
            XCTFail("Cannot preserve the visible interface-language selection")
            return
        }
        pendingInterfaceLanguageRestore = identifier
        currentInterfaceLanguage = identifier
        // Explicit recovery after an interrupted prior journey. The runner
        // still restores through the real Settings picker, never defaults writes.
        if let recovery = ProcessInfo.processInfo.environment["QVOICE_MAC_RESTORE_INTERFACE_LANGUAGE"] {
            XCTAssertNotNil(Self.interfaceLanguageNames[recovery], "Unknown recovery language")
            pendingInterfaceLanguageRestore = recovery
        }
    }

    func launchApp(
        additionalEnvironment: [String: String] = [:],
        additionalArguments: [String] = []
    ) {
        var environment = [
            "QWENVOICE_DEBUG": "1",
            "QWENVOICE_NATIVE_TELEMETRY_MODE": "verbose",
            // RF-59: the debug root's models folder links the host's real one, which may hold an
            // earlier Vocello's folders; the model update never starts on its own in a lane unless
            // a journey turns it on (test15, on an isolated profile).
            "QWENVOICE_MODEL_UPDATE_AUTOSTART": "off",
        ]
        for (key, value) in additionalEnvironment {
            environment[key] = value
        }

        // The journeys read a few English values ("Ready", "N characters"), and
        // since 2026-09-14 the catalog carries French, so a French-system host
        // would otherwise render the app in French. Pin the process language
        // through the argument domain (never persisted; `-AppleLanguages` here is
        // Foundation's launch override, not an app-side mutation) so every lane
        // sees the same English strings regardless of the host's settings.
        session.launch(
            environment: environment,
            arguments: Self.englishLaunchArguments + ["-ApplePersistenceIgnoreState", "YES"] + additionalArguments
        )
        guard VocelloUIWait.exists(app.windows.firstMatch, timeout: 30) else { return }
        // Stop without a window capture when a system permission
        // dialog or foreign window is covering the app — otherwise every
        // later interaction times out with a cryptic "not hittable" error.
        guard VocelloUIWait.assertForegroundUnobstructed(app, probe: button("sidebar_studio")) else { return }
        navigate(to: .customVoice)
    }

    static let englishLaunchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]

    func relaunchApp(additionalEnvironment: [String: String], additionalArguments: [String] = []) {
        session.terminate()
        launchApp(additionalEnvironment: additionalEnvironment, additionalArguments: additionalArguments)
    }

    func element(
        _ id: String,
        type: XCUIElement.ElementType = .any,
        in scope: XCUIElement? = nil
    ) -> XCUIElement {
        VocelloUIWait.element(app, id: id, type: type, in: scope)
    }

    /// Typed button lookup — prunes the accessibility-tree walk versus an
    /// unscoped `.any` query. Use for every control that is a genuine button.
    func button(_ id: String, in scope: XCUIElement? = nil) -> XCUIElement {
        element(id, type: .button, in: scope)
    }

    /// Whether a menu bar command is enabled, read with its menu open, which is when
    /// AppKit validates the items and how a user finds them; the menu closes again.
    /// Commands bound to app state (Stop follows a running take, Navigate waits for
    /// a line batch) are how the app's observation of that state is checked. The menu
    /// bar exposes a closed menu's items too, so only a hittable item proves the menu
    /// opened: until then nothing is read and no Escape is sent, which would otherwise
    /// reach the key window (a batch sheet cancels its run on Escape). Nil when the
    /// menu did not open or has no such command.
    func menuCommandIsEnabled(_ title: String, inMenu menuTitle: String) -> Bool? {
        let menuBarItem = app.menuBars.menuBarItems[menuTitle]
        // Smoke journeys can finish both takes before XCTest's first one-second polls
        // of the bar and command. Use the lane's cadence and keep the open-menu proof.
        guard VocelloUIWait.settles("menu bar item to appear", timeout: 10, evaluate: {
            menuBarItem.exists
        }) else { return nil }
        menuBarItem.click()
        let item = menuBarItem.menus.firstMatch.menuItems[title]
        let opened = VocelloUIWait.settles("open menu to expose its command", timeout: 5) {
            item.exists && item.isHittable
        }
        guard opened else {
            if menuBarItem.isSelected { app.typeKey(.escape, modifierFlags: []) }
            return nil
        }
        let isEnabled = item.isEnabled
        app.typeKey(.escape, modifierFlags: [])
        return isEnabled
    }

    /// A live query across the dock transition, preserving both production IDs.
    /// On Built-in Voice, the completed card's Retry replaces idle Generate.
    var generationAction: XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "identifier IN %@",
            ["textInput_generateButton", "studio_inlinePlayer_retry", "textInput_generationError"]
        )).firstMatch
    }

    /// The Navigate menu's shortcut for each destination (`QwenVoiceApp.swift`).
    private static let navigationKeys: [VocelloMacScreen: String] = [
        .customVoice: "1", .voiceDesign: "2", .voiceCloning: "3", .history: "4", .voices: "5", .settings: "6",
    ]

    /// Goes to `screen` with its ⌘1–⌘6 Navigate command, which a user reaches the same
    /// way, falling back to the sidebar when the command is unavailable (navigation is
    /// locked while a batch runs, or a sheet holds the window). `viaSidebar` clicks the
    /// sidebar rows themselves; the navigation journey keeps that path covered, and the
    /// measured lanes always click, since their windows time the sidebar path.
    func navigate(to screen: VocelloMacScreen, viaSidebar: Bool = false) {
        let sidebar = button(screen.sidebarID)
        let destination = element(screen.screenID)
        var arrived = false
        if !viaSidebar, !Self.keepsClickAndTypePaths, let key = Self.navigationKeys[screen] {
            app.typeKey(key, modifierFlags: .command)
            arrived = VocelloUIWait.settles("\(screen.rawValue) to open from its shortcut", timeout: 3) {
                destination.exists && sidebar.isSelected
            }
        }
        if !arrived {
            if !viaSidebar, !Self.keepsClickAndTypePaths {
                XCTContext.runActivity(named: "⌘ shortcut for \(screen.rawValue) unavailable; using the sidebar") { _ in }
            }
            if [.customVoice, .voiceDesign, .voiceCloning].contains(screen) {
                XCTAssertTrue(VocelloUIPrimaryAction.perform(on: button("sidebar_studio"), timeout: 20))
            }
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: sidebar, timeout: 20))
        }
        XCTAssertTrue(VocelloUIWait.exists(destination, timeout: 20))
        XCTAssertTrue(
            // The trait, which the app now sets instead of spelling the word
            // out in an accessibility value a French user would hear in
            // English. XCUITest reads the same attribute VoiceOver does.
            VocelloUIWait.condition("sidebar destination to become selected", timeout: 10) {
                sidebar.isSelected
            }
        )
    }

    func openSettingsOverview() {
        navigate(to: .settings)
        let back = button("settings_backButton")
        if back.exists {
            for _ in 0..<8 {
                if back.isHittable { break }
                element("screen_settings").scroll(byDeltaX: 0, deltaY: 500)
            }
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: back, timeout: 20))
        }
        XCTAssertTrue(VocelloUIWait.exists(button("settings_category_audio"), timeout: 20))
    }

    func openSettingsCategory(_ category: String) {
        openSettingsOverview()
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: button("settings_category_\(category)"), timeout: 20))
        XCTAssertTrue(VocelloUIWait.exists(element("settings_detail_\(category)"), timeout: 20))
    }

    /// Requires the three visible Speed package rows to report Ready. This is
    /// deliberately not replaced by a headless inventory check.
    func assertVisibleSpeedModelReadiness() {
        openSettingsCategory("modelsFiles")
        XCTAssertTrue(
            VocelloUIWait.exists(element("settings_modelDownloadsSummary"), timeout: 60)
        )
        for id in [
            "settings_packageStatus_pro_custom_speed",
            "settings_packageStatus_pro_design_speed",
            "settings_packageStatus_pro_clone_speed",
        ] {
            XCTAssertTrue(VocelloUIWait.value(element(id), contains: "Ready", timeout: 60))
        }
    }

    /// Makes Speed the active variant of each measured Studio mode through the
    /// visible toolbar switch, before the first take (audit #17). The 16 GB tier
    /// recommends Quality, so an installed Quality package would otherwise run
    /// every take, and the checker refuses those only after the whole matrix.
    /// The stored per-mode choice survives the take relaunches; the original
    /// visible choice is restored when the session ends. Never toggles "Prefer
    /// lower-memory models", which clears every stored choice. Since RF-59 a mode
    /// has one model and shows no switch: that model runs every take, so there is
    /// nothing to select.
    func selectVisibleSpeedVariant(for modes: [VocelloUIBenchMatrix.Mode]) {
        for mode in modes {
            let screen = Self.studioScreen(for: mode)
            navigate(to: screen)
            let speed = button("\(screen.rawValue)_speedVariantButton")
            guard VocelloUIWait.settles("\(screen.rawValue) package switch", timeout: 3, evaluate: { speed.exists }) else {
                continue
            }
            if speed.isSelected { continue }
            let original = Self.variantKinds.first { kind in
                let candidate = button("\(screen.rawValue)_\(kind)VariantButton")
                return candidate.exists && candidate.isSelected
            }
            if let original { pendingVariantRestore[screen] = original }
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: speed, timeout: 20))
            XCTAssertTrue(
                VocelloUIWait.condition("\(screen.rawValue) Speed variant to become active", timeout: 15) {
                    speed.isSelected
                }
            )
        }
    }

    private func restorePendingVariantChoices() {
        guard session != nil else { return }
        for (screen, kind) in pendingVariantRestore.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            navigate(to: screen)
            let original = button("\(screen.rawValue)_\(kind)VariantButton")
            if !original.isSelected {
                XCTAssertTrue(VocelloUIPrimaryAction.perform(on: original, timeout: 20))
                XCTAssertTrue(
                    VocelloUIWait.condition("\(screen.rawValue) \(kind) variant to be restored", timeout: 15) {
                        original.isSelected
                    }
                )
            }
            if original.isSelected { pendingVariantRestore[screen] = nil }
        }
    }

    private static let variantKinds = ["speed", "quality", "compact_speed", "compact_quality"]

    private static func studioScreen(for mode: VocelloUIBenchMatrix.Mode) -> VocelloMacScreen {
        switch mode {
        case .custom: .customVoice
        case .design: .voiceDesign
        case .clone: .voiceCloning
        }
    }

    /// Benchmarks require one genuine player scheduling event. Use the visible
    /// production preference and restore the user's original value afterward;
    /// telemetry must never synthesize this milestone.
    @discardableResult
    func ensureAutoplayEnabled() -> Bool {
        openSettingsCategory("audio")
        let toggle = element("preferences_autoPlayToggle")
        XCTAssertTrue(VocelloUIWait.exists(toggle, timeout: 20))
        guard let wasEnabled = VocelloUIToggle.state(of: toggle) else {
            XCTFail("Could not read the visible Auto-play toggle state")
            return true
        }
        if !wasEnabled {
            pendingAutoplayPreferenceRestore = false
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
        pendingAutoplayPreferenceRestore = false
        restorePendingAutoplayPreference()
    }

    /// Establish the persistent Clone consent through the same visible
    /// Settings control users operate. This is deliberately not a launch
    /// environment shortcut or seeded application state.
    func ensureCloneConsentEnabled() {
        openSettingsCategory("cloning")
        let consent = element("voiceCloning_consentAcknowledgment")
        XCTAssertTrue(VocelloUIWait.exists(consent, timeout: 20))
        // The focused consent page retains the full disclosure and can scroll
        // with longer localized text.
        _ = VocelloUIScroll.intoView(consent, in: element("screen_settings"))
        guard let consentState = VocelloUIToggle.state(of: consent) else {
            XCTFail("Could not read the visible Clone consent state")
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

    private func restorePendingAutoplayPreference() {
        guard pendingAutoplayPreferenceRestore == false, session != nil else { return }
        openSettingsCategory("audio")
        let toggle = element("preferences_autoPlayToggle")
        XCTAssertTrue(VocelloUIWait.exists(toggle, timeout: 20))
        if VocelloUIToggle.state(of: toggle) != false {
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

    func assertSavedCloneVoice() {
        navigate(to: .voices)
        XCTAssertTrue(
            VocelloUIWait.exists(
                element("voicesRow_\(VocelloUIBenchMatrix.cloneVoiceID)"),
                timeout: 20
            ),
            "Absent fixture: Saved Voices has no \"\(VocelloUIBenchMatrix.cloneVoiceID)\", and this lane "
                + "never creates it; run scripts/macos_test.sh models ensure, then rerun"
        )
        XCTAssertTrue(
            VocelloUIWait.exists(
                element("voicesRow_use_\(VocelloUIBenchMatrix.cloneVoiceID)"),
                timeout: 20
            )
        )
    }

    /// Every visible Saved Voices row keeps a single-line name, status chip and
    /// warning pill, and its action buttons stay inside the window. Under the
    /// pseudo-localized launch this is the check that catches a collapsed row
    /// (2026-09-13: a chip rendered one character per line at 30 × 340 pt).
    func assertSavedVoicesLayoutIntact(minimumStatusWidth: CGFloat? = 60) {
        navigate(to: .voices)
        let window = app.windows.firstMatch.frame
        let excluded = ["_use_", "_play_", "_delete_", "_more_", "_transcriptStatus", "_qualityWarning", "_replaceReference"]
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "identifier BEGINSWITH %@", "voicesRow_"),
            NSCompoundPredicate(notPredicateWithSubpredicate: NSCompoundPredicate(
                orPredicateWithSubpredicates: excluded.map { NSPredicate(format: "identifier CONTAINS %@", $0) }
            )),
        ])
        let names = app.staticTexts.matching(predicate).allElementsBoundByIndex
        var checked = 0
        for name in names {
            let identifier = name.identifier
            guard identifier.hasPrefix("voicesRow_"), name.frame.intersects(window) else { continue }
            let voiceID = String(identifier.dropFirst("voicesRow_".count))
            checked += 1
            VocelloUILayoutAssert.assertSingleLine(name, maxHeight: 30, minWidth: 40)
            let status = element("\(identifier)_transcriptStatus", type: .staticText)
            VocelloUILayoutAssert.assertSingleLine(
                status, maxHeight: 30, minWidth: minimumStatusWidth ?? status.frame.height
            )
            let warning = button("\(identifier)_qualityWarning")
            if warning.exists {
                VocelloUILayoutAssert.assertSingleLine(warning, maxHeight: 30, minWidth: 24)
            }
            for action in ["voicesRow_use_\(voiceID)", "voicesRow_play_\(voiceID)"] {
                VocelloUILayoutAssert.assertWithinWindow(button(action), of: app)
            }
            VocelloUILayoutAssert.assertWithinWindow(
                element("voicesRow_more_\(voiceID)", type: .menuButton), of: app
            )
        }
        XCTAssertGreaterThan(checked, 0, "no visible Saved Voices row was checked; the query cannot pass vacuously")
    }

    /// The three Speed package rows keep single-line status and badge labels and
    /// their action slot inside the window.
    func assertSettingsPackageRowsLayoutIntact(minimumStatusWidth: CGFloat? = 30) {
        openSettingsCategory("modelsFiles")
        for id in ["pro_custom_speed", "pro_design_speed", "pro_clone_speed"] {
            XCTAssertTrue(VocelloUIScroll.intoView(
                element("settings_packageStatus_\(id)"), in: element("screen_settings")
            ))
            let status = element("settings_packageStatus_\(id)")
            VocelloUILayoutAssert.assertSingleLine(
                status, maxHeight: 24, minWidth: minimumStatusWidth ?? status.frame.height
            )
            let badge = element("settings_packageBadge_\(id)", type: .staticText)
            if badge.exists {
                VocelloUILayoutAssert.assertSingleLine(
                    badge, maxHeight: 24, minWidth: minimumStatusWidth ?? badge.frame.height
                )
            }
            let manage = button("settings_manage_\(id)")
            if manage.exists {
                VocelloUILayoutAssert.assertWithinWindow(manage, of: app)
            }
        }
    }

    /// Layout assertions belong at the size where layout fails. They used to run
    /// at whatever size the scene restored to, which is why every narrow-window
    /// defect of the UI-fidelity plan was found by eye and none by a test.
    ///
    /// Call this once per journey, not once per assertion: on an untrusted
    /// runner each call is two edge drags worth roughly a minute, and three
    /// separately-pinned assertions buy nothing a single pin does not.
    ///
    /// Returns the frame actually reached, which on a machine that cannot size
    /// the window is not the one asked for. Every assertion below it is true at
    /// whatever size it got; the activity records which size that was, so a
    /// reader can tell a run that measured the minimum from one that did not.
    @discardableResult
    func pinToNarrowestWindow() -> CGRect {
        let chrome = windowChromeHeight()
        let frame = VocelloUIWindowFrame.require(
            app,
            width: VocelloUIWindowFrame.Width.minimum,
            height: VocelloUIWindowFrame.Height.minimum + chrome
        )
        let contentHeight = frame.height - windowChromeHeight()
        XCTAssertEqual(frame.width, VocelloUIWindowFrame.Width.minimum, accuracy: 6)
        XCTAssertEqual(contentHeight, VocelloUIWindowFrame.Height.minimum, accuracy: 6,
                       "Minimum content size must be reached, not merely requested")
        XCTContext.runActivity(
            named: "Minimum content \(Int(frame.width))x\(Int(contentHeight)); "
                + "outer frame \(Int(frame.width))x\(Int(frame.height)); chrome \(Int(chrome))"
        ) { _ in }
        return frame
    }

    /// The SwiftUI content floor excludes the system toolbar/title bar.
    /// Measure the actual chrome; never bake one OS's toolbar height into tests.
    func windowChromeHeight() -> CGFloat {
        let window = app.windows.firstMatch
        let toolbar = window.toolbars.firstMatch
        XCTAssertTrue(toolbar.exists, "Main window must expose its native toolbar")
        let height = toolbar.frame.maxY - window.frame.minY
        XCTAssertGreaterThan(height, 0)
        XCTAssertLessThan(height, window.frame.height / 2)
        return height
    }

    func assertStudioSizeMatrix(_ name: String, completed: Bool = false, failed: Bool = false) {
        for (size, width, height) in [
            ("minimum", VocelloUIWindowFrame.Width.minimum, VocelloUIWindowFrame.Height.minimum),
            ("default", VocelloUIWindowFrame.Width.standard, VocelloUIWindowFrame.Height.standard),
            ("wide", VocelloUIWindowFrame.Width.wide, VocelloUIWindowFrame.Height.standard),
        ] {
            let frame: CGRect
            if size == "minimum" {
                frame = pinToNarrowestWindow()
            } else {
                let available = VocelloUIWindowFrame.availableFrame(for: app)
                let outerHeight = height + windowChromeHeight()
                frame = VocelloUIWindowFrame.require(app, width: width, height: outerHeight)
                XCTAssertEqual(frame.height, min(outerHeight, available.height), accuracy: 6,
                               "Reach the requested height or the display's actual usable limit")
                if size == "default" {
                    XCTAssertEqual(frame.width, width, accuracy: 6)
                } else {
                    XCTAssertEqual(frame.width, available.width, accuracy: 6)
                    XCTAssertGreaterThan(frame.width, VocelloUIWindowFrame.Width.standard,
                                         "Wide acceptance requires a display wider than the default window")
                }
            }
            // NSTextView is the scrolling document, not the visible editor.
            // Its AX frame may extend above the window after typing long text.
            let viewport = app.scrollViews.containing(.any, identifier: "textInput_textEditor").firstMatch
            VocelloUILayoutAssert.assertFullyWithinWindow(viewport, of: app)
            let install = button("textInput_installModelButton")
            VocelloUILayoutAssert.assertFullyWithinWindow(install.exists ? install : generationAction, of: app)
            VocelloUILayoutAssert.assertFullyWithinWindow(element("textInput_modeMetaLabel"), of: app)
            XCTAssertLessThanOrEqual(viewport.frame.maxY, element("textInput_modeMetaLabel").frame.minY + 2,
                                     "Script must scroll inside its editor without covering setup")
            if completed {
                VocelloUILayoutAssert.assertFullyWithinWindow(button("studio_inlinePlayer_playPause"), of: app)
            }
            if failed {
                VocelloUILayoutAssert.assertFullyWithinWindow(button("textInput_generationError"), of: app)
                XCTAssertTrue(button("textInput_generationError").isHittable)
            }
            VocelloUIScreenshot.attach(app.windows.firstMatch,
                named: "mac-\(name)-\(size)-\(Int(frame.width))x\(Int(frame.height))")
        }
    }

    /// Nothing in the Studio column scrolls. The composer flexes and everything
    /// under it — the chip rows, the mode footer, the dock — is fixed, so when
    /// the column needs more height than the window has, the dock is what falls
    /// off the bottom, and a control off the bottom of a column that does not
    /// scroll is not below the fold, it is gone.
    ///
    /// An audit found exactly that: at the 560 pt height the app declares as its
    /// minimum, Voice Design's column needs about 633 pt and Voice Cloning about
    /// 603 once a take has finished. Nothing caught it because no assertion had
    /// ever measured the dock, and none had ever run at the minimum.
    func assertStudioDockFitsAtMinimumWindow() {
        for screen in [VocelloMacScreen.customVoice, .voiceDesign, .voiceCloning] {
            navigate(to: screen)
            VocelloUILayoutAssert.assertFullyWithinWindow(
                generationAction, of: app
            )
        }
    }

    /// History's first geometry assertion. It had none of any kind — and
    /// `assertHistoryRows` counts rows, it does not measure them — so the
    /// densest surface in the app, the one whose metadata line carries four
    /// facts on one line, was the only library screen nothing watched.
    ///
    /// The row title is allowed two lines; the metadata beneath it is not,
    /// because that is where the duration lives and a wrapped date pushes it
    /// out of view.
    ///
    /// It measures a **filtered** History, and the filter is not a convenience:
    /// History renders every generation the machine has ever produced, and each
    /// `MacHistoryItemCard` carries `.accessibilityElement(children: .contain)`,
    /// so the card's identifier reaches every child and the accessibility tree
    /// is a large multiple of a row count that only ever grows. The first
    /// version of this walked that tree with `descendants(matching: .any)` and
    /// hung a lane for eighty-two minutes; the second used a typed query and
    /// still timed out resolving it, because the tree, not the predicate, is
    /// what is unbounded. `assertHistoryRows` has always filtered first, and
    /// this is the same discipline: narrow the list, then measure it.
    ///
    /// (That History loads and renders an unbounded row set is a product
    /// finding, not a test one. It is recorded against the History persistence
    /// work rather than worked around further here.)
    ///
    /// The labels are matched on their own identifiers because the row's does
    /// not reach them. `.accessibilityElement(children: .contain)` keeps a
    /// child's identity rather than lending it the container's -- which is the
    /// opposite of what the untyped query's behaviour suggested, and the
    /// reason `historyRow_title_<id>` and `historyRow_meta_<id>` exist.
    func assertHistoryRowsLayoutIntact(filteredTo text: String) {
        let search = element("history_searchField", type: .searchField)
        // Usually called right after `assertHistoryRows` with the same filter: keep it.
        if !(element("screen_history").exists && (search.value as? String) == text) {
            navigate(to: .history)
            XCTAssertTrue(VocelloUITextEntry.replace(in: search, with: text, timeout: 20))
            XCTAssertTrue(
                VocelloUIWait.value(search, contains: text, timeout: 10),
                "typed history filter text must land in the search field"
            )
        }

        let playButtons = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "historyRow_play_")
        )
        // Rows load asynchronously after `screen_history` exists, so an
        // immediate query measures an empty list. A non-failing wait, because
        // a filter that matches nothing is a legitimate state, not a layout
        // failure.
        _ = VocelloUIWait.settles("History rows to load", timeout: 20) {
            playButtons.firstMatch.exists
        }

        let window = app.windows.firstMatch.frame
        // Only the rows on screen. History scrolls, so a row below the fold is
        // a legitimate state and its geometry is not meaningful to measure.
        let visibleRowIDs = playButtons.allElementsBoundByIndex
            .filter { $0.frame.intersects(window) }
            .map(\.identifier)
            .filter { $0.hasPrefix("historyRow_play_") }
            .map { String($0.dropFirst("historyRow_play_".count)) }

        var checked = 0
        var unmeasured: [String] = []
        for rowID in visibleRowIDs {
            // Matched on the identifier alone, not on an element type. The
            // metadata line is `.accessibilityElement(children: .ignore)`, so
            // what the tree exposes for it is a combined element rather than
            // the `staticText` the words suggest, and guessing that type wrong
            // is a silent empty match. Bounded because the list is filtered:
            // an exact-identifier lookup over one row resolves immediately.
            let title = element("historyRow_title_\(rowID)")
            let metadata = element("historyRow_meta_\(rowID)")
            guard title.exists, metadata.exists else {
                // Say which one is missing. A bare row id sends the next
                // reader back to the app to find out, and this assertion has
                // already cost two lane runs to answers that were one word.
                unmeasured.append("\(rowID)(title=\(title.exists) meta=\(metadata.exists))")
                continue
            }
            checked += 1

            // The metadata line is `lineLimit(1)` at 12 pt: it must truncate
            // under a doubled string, never wrap. That is where the duration
            // lives, and a wrapped date pushes it out of view.
            VocelloUILayoutAssert.assertSingleLine(metadata, maxHeight: 24, minWidth: 40)
            // The title above it is `lineLimit(2)` at 13 pt.
            VocelloUILayoutAssert.assertSingleLine(title, maxHeight: 44, minWidth: 40)
            for control in [title, metadata, button("historyRow_play_\(rowID)")] {
                VocelloUILayoutAssert.assertWithinWindow(control, of: app)
            }
        }

        // An empty History is legitimate and must not fail. A visible row whose
        // labels this could not find is not: that is the vacuous pass this
        // guards against, the failure mode that looks exactly like success.
        // It has already earned its keep once -- the first version of this
        // assumed the card's identifier reached its labels, found nothing, and
        // would have reported a clean pass over zero measurements.
        XCTAssertTrue(
            unmeasured.isEmpty,
            "\(unmeasured.count) of \(visibleRowIDs.count) visible History row(s) exposed no "
            + "measurable text: \(unmeasured). historyRow_title_<id> and historyRow_meta_<id> "
            + "must exist in MacHistoryItemCard, or this is watching nothing."
        )
        XCTContext.runActivity(
            named: "History rows measured: \(checked) of \(visibleRowIDs.count) visible"
        ) { _ in }
    }

    /// `waitsForPanel: false` keeps the benchmark's time between setup and Generate as
    /// its earlier records had it.
    func prepare(mode: VocelloUIBenchMatrix.Mode, waitsForPanel: Bool = true) {
        switch mode {
        case .custom:
            navigate(to: .customVoice)
        case .design:
            navigate(to: .voiceDesign)
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: button("studioChip_voiceBrief"), timeout: 20))
            let brief = element("voiceDesign_voiceDescriptionField")
            if (brief.value as? String) != VocelloUIBenchMatrix.voiceDesignBrief {
                XCTAssertTrue(
                    VocelloUITextEntry.replace(
                        in: brief,
                        with: VocelloUIBenchMatrix.voiceDesignBrief,
                        timeout: 20
                    )
                )
            }
            XCTAssertTrue(
                VocelloUIWait.value(
                    brief,
                    contains: VocelloUIBenchMatrix.voiceDesignBrief,
                    timeout: 10
                )
            )
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: button("voiceBrief_confirm"), timeout: 20))
            if waitsForPanel { assertPanelClosed(button("voiceBrief_confirm")) }
        case .clone:
            navigate(to: .voices)
            let useButton = element("voicesRow_use_\(VocelloUIBenchMatrix.cloneVoiceID)")
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: useButton, timeout: 20))
            XCTAssertTrue(VocelloUIWait.exists(element("screen_voiceCloning"), timeout: 20))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: button("studioChip_reference"), timeout: 20))
            XCTAssertTrue(VocelloUIWait.exists(element("voiceCloning_activeReference"), timeout: 20))
            XCTAssertTrue(VocelloUIPrimaryAction.perform(on: button("cloneReference_confirm"), timeout: 20))
            if waitsForPanel { assertPanelClosed(button("cloneReference_confirm")) }
        }
    }

    /// A click while a panel is closing trips the interruption sentinel, which then
    /// refuses every window image until the next launch. AppKit can still take the
    /// click after the panel leaves the app query, so its absence must hold.
    private func assertPanelClosed(_ confirm: XCUIElement) {
        assertStaysAbsent(confirm, "The panel must close before the next Studio action")
    }

    func replaceScript(with text: String) {
        let editor = element("textInput_textEditor")
        if (editor.value as? String) != text {
            if Self.keepsClickAndTypePaths {
                XCTAssertTrue(VocelloUITextEntry.replace(in: editor, with: text, timeout: 20))
            } else {
                pasteIntoEditor(editor, text)
            }
        }
        XCTAssertTrue(VocelloUIWait.condition("script to match entered text", timeout: 10, onTimeout: {
            let observed = editor.value as? String
            let expectedBytes = Array(text.utf8)
            let observedBytes = Array((observed ?? "").utf8)
            let prefix = zip(expectedBytes, observedBytes).prefix { $0 == $1 }.count
            let values: [String: Any] = [
                "expected": text,
                "observed": observed as Any? ?? NSNull(),
                "expectedCharacters": text.count,
                "observedCharacters": observed?.count as Any? ?? NSNull(),
                "firstDifferingUTF8Offset": prefix,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys]) {
                let evidence = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
                evidence.name = "script-entry-mismatch"
                evidence.lifetime = .keepAlways
                self.add(evidence)
            }
        }) {
            editor.value as? String == text
        })
    }

    /// Replaces the editor's text with a paste, which lands in one step where typing a
    /// script cost about 391 s per smoke run. The general pasteboard's previous items,
    /// every type of each, are put back afterwards unless something else wrote it
    /// meanwhile; items marked concealed or transient are never put back. Empty text is
    /// select-all and delete.
    func pasteIntoEditor(_ editor: XCUIElement, _ text: String) {
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: editor, timeout: 20))
        editor.typeKey("a", modifierFlags: .command)
        guard !text.isEmpty else {
            editor.typeKey(.delete, modifierFlags: [])
            return
        }
        let pasteboard = NSPasteboard.general
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let unrestorable: Set<NSPasteboard.PasteboardType> = [
            NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"), transient,
        ]
        // Reading another app's pasteboard can raise a system prompt that would stop an
        // unattended lane, so the previous contents are kept only when access is allowed.
        let saved: [NSPasteboardItem] = pasteboard.accessBehavior != .alwaysAllow ? [] :
            (pasteboard.pasteboardItems ?? []).compactMap { item in
                guard unrestorable.isDisjoint(with: item.types) else { return nil }
                let copy = NSPasteboardItem()
                for type in item.types {
                    if let data = item.data(forType: type) { copy.setData(data, forType: type) }
                }
                return copy
            }
        // This host only, marked transient, so Universal Clipboard and clipboard managers
        // skip the test text.
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let written = pasteboard.setString(text, forType: .string)
            && pasteboard.setData(Data(), forType: transient)
        let pastedChangeCount = pasteboard.changeCount
        defer {
            if pasteboard.changeCount == pastedChangeCount {
                pasteboard.clearContents()
                if !saved.isEmpty { pasteboard.writeObjects(saved) }
            }
        }
        // Never paste what is not the script: a failed write, or a copy made meanwhile.
        guard written, pasteboard.changeCount == pastedChangeCount else {
            XCTFail("Could not stage the script on the pasteboard")
            return
        }
        editor.typeKey("v", modifierFlags: .command)
        _ = VocelloUIWait.settles("pasted script to land", timeout: 10) { editor.value as? String == text }
    }

    /// Asserts `element` is absent now or within `settle` seconds and stays absent for
    /// `hold` seconds. A single read right after an action passed only because the old
    /// one-second waits let animations finish first.
    func assertStaysAbsent(
        _ element: XCUIElement, _ message: String, settle: TimeInterval = 5, hold: TimeInterval = 1,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let absent = VocelloUIWait.settles("absence of \(element)", timeout: settle) { !element.exists }
        let reappeared = absent && VocelloUIWait.settles("\(element) to reappear", timeout: hold) { element.exists }
        XCTAssertTrue(absent && !reappeared, message, file: file, line: line)
    }

    /// Unique identifiers under `root` whose identifier starts with `prefix`, from one
    /// accessibility snapshot rather than one request per element.
    /// Nil when no snapshot could be taken, which must never read as an empty list.
    func uniqueIdentifiers(under root: XCUIElement, prefix: String, excluding fragments: [String] = []) -> Set<String>? {
        guard let snapshot = try? root.snapshot() else { return nil }
        var found = Set<String>()
        func walk(_ node: XCUIElementSnapshot) {
            let id = node.identifier
            if id.hasPrefix(prefix), !fragments.contains(where: { id.contains($0) }) { found.insert(id) }
            node.children.forEach(walk)
        }
        walk(snapshot)
        return found
    }

    func assertReadyToGenerate(mode: VocelloUIBenchMatrix.Mode) {
        let readinessID: String
        switch mode {
        case .custom: readinessID = "customVoice_readiness"
        case .design: readinessID = "voiceDesign_readiness"
        case .clone: readinessID = "voiceCloning_readiness"
        }
        XCTAssertTrue(
            // The readiness note's accessibilityValue is human-readable for
            // VoiceOver: "Ready" when generation can start, "Waiting"
            // otherwise (capital R distinguishes the states).
            VocelloUIWait.value(element(readinessID), contains: "Ready", timeout: 60)
        )
        XCTAssertTrue(VocelloUIWait.enabled(generationAction, timeout: 60))
    }

    /// Starts a generation and waits until the visible Cancel control owns the
    /// run — the precondition for mid-generation cancellation coverage.
    func startGenerationAndAwaitCancelControl(mode: VocelloUIBenchMatrix.Mode) {
        assertReadyToGenerate(mode: mode)
        XCTAssertTrue(
            VocelloUIPrimaryAction.perform(on: generationAction, timeout: 30)
        )
        XCTAssertTrue(
            VocelloUIWait.exists(button("textInput_cancelButton"), timeout: 30),
            "the visible Cancel control must appear once generation starts"
        )
    }

    /// Clicks the visible mid-generation Cancel and asserts the engine resets
    /// cleanly: Generate re-enabled, Cancel gone, and no visible backend error
    /// or crash badge — user cancellation is not a failure.
    func cancelActiveGenerationAndAssertCleanReset() {
        let generate = generationAction
        let cancel = button("textInput_cancelButton")
        let backendError = element("sidebar_backendStatus_error")
        let backendCrash = element("sidebar_backendStatus_crashed")
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: cancel, timeout: 10))
        XCTAssertTrue(
            VocelloUIWait.condition(
                "cancelled generation to reset to a reusable Generate control",
                timeout: 60
            ) {
                generate.exists && generate.isEnabled && !cancel.exists
            }
        )
        XCTAssertFalse(backendError.exists, "User cancellation must never surface a backend error")
        XCTAssertFalse(backendCrash.exists, "User cancellation must never surface a backend crash")
    }

    /// Filters History by `text` and asserts the visible generation-row count
    /// converges to `expected` (0 means the shared empty/no-results state).
    /// The identifier lives on a genuine NSSearchField; an unscoped `.any`
    /// lookup resolves its representable wrapper first and typed text lands
    /// nowhere, so this queries the search field itself and asserts the text
    /// landed. The row predicate excludes per-row action controls, whose
    /// identifiers also start with `historyRow_`.
    func assertHistoryRows(matching text: String, expected: Int) {
        navigate(to: .history)
        let search = element("history_searchField", type: .searchField)
        XCTAssertTrue(VocelloUITextEntry.replace(in: search, with: text, timeout: 20))
        XCTAssertTrue(
            VocelloUIWait.value(search, contains: text, timeout: 10),
            "typed history filter text must land in the search field"
        )
        // `screen_history` names both the filter chip row and the outline holding the
        // rows, and the first match is the chip row, so the rows are read from the window
        // (the list is filtered by now, so the snapshot stays small).
        let history = element("screen_history")
        let window = app.windows.firstMatch
        // SwiftUI propagates each row's identifier onto every child element
        // (play button, text fields, trailing group), so the raw match count
        // is a multiple of the visible rows. Count unique identifiers — one
        // per logical row — from one snapshot of the filtered screen per poll.
        // The zero case needs no empty-state probe: the "No results found"
        // unavailable view exposes no row identifiers.
        let excluded = ["_saveVoice_", "_saveAs_", "_delete_", "_play_", "_title_", "_meta_"]
        let count = { () -> Int? in
            guard history.exists else { return nil }
            return self.uniqueIdentifiers(under: window, prefix: "historyRow_", excluding: excluded)?.count
        }
        XCTAssertTrue(
            VocelloUIWait.condition(
                "history to show exactly \(expected) row(s) for '\(text)'",
                timeout: 30
            ) { count() == expected }
        )
        // Rows load asynchronously, so zero rows must hold, not be read once (a cancelled
        // or failed take must not land in History a moment later).
        if expected == 0 {
            XCTAssertFalse(
                VocelloUIWait.settles("a row to appear for '\(text)'", timeout: 2.5) { (count() ?? 0) > 0 },
                "History must stay empty for '\(text)'"
            )
        }
    }

    /// Player visibility is first-chunk proof; the re-enabled Generate control
    /// is the visible completion condition.
    /// Returns whether the take completed. It always does, or the test has failed, unless
    /// `refusalIsAnOutcome`: then a take that ends on its retryable error returns false and the
    /// caller records it (the benchmark, RF-61 and decision D-5: a take the mandatory audio check
    /// refuses is a product outcome, and the rest of the matrix is still measured).
    @discardableResult
    func generateAndWaitForCompletion(
        mode: VocelloUIBenchMatrix.Mode,
        timeout: TimeInterval,
        refusalIsAnOutcome: Bool = false,
        onBeforeGenerate: (() -> Void)? = nil,
        onAfterGenerateClick: (() -> Void)? = nil
    ) -> Bool {
        assertReadyToGenerate(mode: mode)
        let generate = generationAction
        let cancel = button("textInput_cancelButton")
        let player = button("studio_inlinePlayer_playPause")
        let backendError = element("sidebar_backendStatus_error")
        let backendCrash = element("sidebar_backendStatus_crashed")
        // A completed card names its take (`studio_inlinePlayer_generation_<id>`).
        // A warm short take on a fast Mac can start and finish between two polls,
        // leaving Generate enabled again, so a card for a take that was not
        // there before the click also proves the generation started.
        let completedCards = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "studio_inlinePlayer_generation_")
        )
        let cardsBeforeClick = Set(completedCards.allElementsBoundByIndex.map(\.identifier))

        // The played-audio capture stamps its submit time here, right before the
        // genuine click, so first-audible latency is measured on one clock.
        onBeforeGenerate?()
        XCTAssertTrue(VocelloUIPrimaryAction.perform(on: generate, timeout: 30))
        // ...and again once the click call returned: the app's submit lies between.
        onAfterGenerateClick?()
        XCTAssertTrue(
            VocelloUIWait.condition("generation to visibly start", timeout: 30) {
                cancel.exists || !generate.exists || !generate.isEnabled
                    || !Set(completedCards.allElementsBoundByIndex.map(\.identifier))
                        .subtracting(cardsBeforeClick).isEmpty
            }
        )
        // Diagnostic: hide the app (the genuine ⌘H user action) for the take
        // so its window stops compositing, isolating window-compositing cost
        // from the engine's GPU work. AX queries keep working while hidden;
        // the app is reactivated before the visible completion assertions.
        let hideDuringTake = ProcessInfo.processInfo
            .environment["QVOICE_MAC_BENCH_HIDE_DURING_TAKE"] == "1"
        if hideDuringTake {
            app.typeKey("h", modifierFlags: .command)
        }
        // Diagnostic (§K): after clicking Generate the pointer rests on the
        // control it just clicked, and Liquid Glass hover effects animate at
        // display refresh under the cursor for the whole take. Parking the
        // pointer at the screen corner removes the hover surface without
        // touching the app, isolating hover-animation compositor cost.
        if ProcessInfo.processInfo.environment["QVOICE_MAC_BENCH_PARK_CURSOR"] == "1" {
            CGEvent(
                mouseEventSource: nil,
                mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 2, y: 2),
                mouseButton: .left
            )?.post(tap: .cghidEventTap)
        }
        // Completion is this take's own card, not any player: an earlier take's card,
        // or the retryable error button that shares Generate's slot, cannot pass for it.
        // The new checks sit behind the old gate, so polls during the take query what
        // they always did; measured lanes keep the old predicate exactly.
        let generationError = button("textInput_generationError")
        let measured = Self.keepsSteadyWaitCadence
        XCTAssertTrue(
            VocelloUIWait.condition(
                "generation to complete with Generate enabled and the player visible",
                timeout: timeout
            ) {
                guard generate.exists && generate.isEnabled && !cancel.exists else { return false }
                if measured {
                    // The refusal is read only once the take is over and no player came
                    // (RF-61): a take the audio check refused ends the wait at once instead
                    // of timing out, and no poll during a take queries anything new.
                    return (player.exists && !backendError.exists && !backendCrash.exists)
                        || generationError.exists
                }
                if generationError.exists || backendError.exists || backendCrash.exists { return true }
                return player.exists
                    && !Set(completedCards.allElementsBoundByIndex.map(\.identifier))
                        .subtracting(cardsBeforeClick).isEmpty
            }
        )
        if hideDuringTake {
            app.activate()
            _ = VocelloUIWait.condition("app to return to the foreground", timeout: 15) {
                self.app.state == .runningForeground && generate.isHittable
            }
        }
        XCTAssertFalse(backendError.exists, "Generation must not expose a backend error")
        XCTAssertFalse(backendCrash.exists, "Generation must not expose a backend crash")
        if refusalIsAnOutcome, generationError.exists {
            return false
        }
        XCTAssertFalse(
            generationError.exists,
            "Generation must not end on its retryable error (the mandatory audio check refused the take, or it failed)"
        )
        return true
    }

    /// Waits until the visible Studio or sidebar player stops playing. The control
    /// is labelled with the action it will perform, so "Play" means playback
    /// is not running. The label is read rather than a value because the state
    /// words the app used to publish were hardcoded English; every lane pins
    /// `-AppleLanguages (en)`, so the label here is deterministic.
    ///
    /// Outside the measured lanes the player must first be seen playing (RF-61, audit
    /// finding T3): a take that never started used to read as one that had finished. The
    /// measured lanes keep their wait as their baselines ran it, and their played-audio
    /// gate answers for a silent take.
    func waitForPlaybackToFinish(timeout: TimeInterval) -> Bool {
        let inline = button("studio_inlinePlayer_playPause")
        let control = inline.exists ? inline : button("sidebarPlayer_playPause")
        if !Self.keepsSteadyWaitCadence {
            XCTAssertTrue(
                waitForPlaybackToStart(timeout: 5),
                "A finished take must start playing before its playback can be said to have ended"
            )
        }
        return VocelloUIWait.condition("playback to finish", timeout: timeout) {
            !control.exists || control.label == "Play"
        }
    }

    /// Whether the visible player reaches its playing state: the control reads "Pause",
    /// the action it would perform. Autoplay starts a moment after completion, and the
    /// label reads "Play" until then.
    func waitForPlaybackToStart(timeout: TimeInterval) -> Bool {
        let inline = button("studio_inlinePlayer_playPause")
        let control = inline.exists ? inline : button("sidebarPlayer_playPause")
        return VocelloUIWait.settles("playback to start", timeout: timeout) {
            control.exists && control.label == "Pause"
        }
    }

    /// A failed test keeps a named screenshot of the window as it was when it stopped
    /// (stop-on-failure leaves the app untouched until teardown), for review.
    func attachFailureScreenshotIfFailed() {
        guard let run = testRun, run.failureCount + run.unexpectedExceptionCount > 0,
              let window = session?.app.windows.firstMatch,
              let screenshot = VocelloUIScreenshot.windowCapture(window) else { return }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "failure-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func timeout(for take: VocelloUIBenchMatrix.Take) -> TimeInterval {
        switch take.length {
        case .long: return take.warmState == .cold ? 360 : 300
        case .medium: return take.warmState == .cold ? 240 : 180
        case .short: return take.warmState == .cold ? 180 : 120
        }
    }
}
