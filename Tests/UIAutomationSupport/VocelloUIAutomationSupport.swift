import Foundation
import XCTest
#if os(iOS)
import UIKit
#endif

#if os(iOS)
@MainActor
enum VocelloUISettingsReveal {
    static func viewport(in app: XCUIApplication) -> CGRect? {
        let dock = VocelloUIWait.element(app, id: "rootTabDock")
        guard dock.exists else { return nil }
        let statusBar = app.statusBars.firstMatch
        return VocelloUIRevealRequirement.viewport(
            window: app.windows.firstMatch.frame,
            statusBar: statusBar.exists ? statusBar.frame : nil, dock: dock.frame)
    }

    /// The target's frame once two reads 0.15 s apart agree, or the last read after about
    /// 1.8 s. A control whose layout is still moving (the rows below a model download that
    /// just started) reports a new frame on every read, and the containment check below
    /// compares two reads. The pause is fixed, not the shared wait cadence, so measured
    /// lanes and eager journeys settle alike.
    private static func settledFrame(of target: XCUIElement) -> CGRect? {
        var previous: CGRect? = target.exists ? target.frame : nil
        for _ in 0..<12 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
            let current: CGRect? = target.exists ? target.frame : nil
            if current == previous { return current }
            previous = current
        }
        return previous
    }

    /// Frames of the activatable controls in `container`, from one snapshot.
    private static func controlFrames(in container: XCUIElement) -> [CGRect] {
        let types: Set<XCUIElement.ElementType> = [
            .button, .switch, .toggle, .link, .textField, .textView, .slider, .stepper, .segmentedControl,
        ]
        guard let root = try? container.snapshot() else { return [] }
        var frames: [CGRect] = []
        func walk(_ node: XCUIElementSnapshot) {
            if types.contains(node.elementType) { frames.append(node.frame) }
            node.children.forEach(walk)
        }
        walk(root)
        return frames
    }

    static func perform(_ target: XCUIElement, in app: XCUIApplication, swipingUp: Bool,
                        requirement: VocelloUIRevealRequirement = .fullVisibility) -> Bool {
        var search = VocelloUIRevealSearch(preferred: swipingUp ? .up : .down)
        var observations: [String] = []
        var succeeded = false
        defer {
            if !succeeded {
                // Test-target evidence only. No labels, values, user content, or app hooks.
                // Keep each sampled predicate: a later screenshot cannot explain an earlier frame.
                XCTContext.runActivity(named: "Settings reveal failure") { activity in
                    let dock = VocelloUIWait.element(app, id: "rootTabDock")
                    let statusBar = app.statusBars.firstMatch
                    let finalFrames = [
                        "requirement=\(requirement); appState=\(app.state.rawValue)",
                        "finalWindow=\(app.windows.firstMatch.frame)",
                        "finalDock=\(dock.exists ? String(describing: dock.frame) : "missing")",
                        "finalStatusBar=\(statusBar.exists ? String(describing: statusBar.frame) : "missing")",
                    ]
                    let attachment = XCTAttachment(string: (finalFrames + observations).joined(separator: "\n"))
                    attachment.name = "settings-reveal-observations"
                    attachment.lifetime = .keepAlways
                    activity.add(attachment)
                }
            }
        }
        while app.state == .runningForeground {
            guard let visible = viewport(in: app) else {
                observations.append("viewport unavailable")
                return false
            }
            let frame = settledFrame(of: target)
            let hittable = frame != nil && target.isHittable
            let required = frame.map { requirement.requiredFrame($0, visible: visible) }
            let geometrySatisfied = frame.map { requirement.satisfied(by: $0, visible: visible) } ?? false
            observations.append("attempt=\(search.attempts); frame=\(String(describing: frame)); "
                + "required=\(String(describing: required)); viewport=\(visible); "
                + "hittable=\(hittable); geometrySatisfied=\(geometrySatisfied)")
            if hittable && geometrySatisfied {
                succeeded = true
                return true
            }
            guard let delta = search.nextScroll(target: required, visible: visible) else {
                observations.append("scroll stopped: no progress, impossible geometry, or exhausted budget")
                return false
            }
            guard target.exists else {
                observations.append("target absent; cannot prove containing scroll view")
                return false
            }
            // Resolve the genuine containing scroll view, never the dock or an
            // arbitrary first element. Its center must be within the safe viewport.
            let containers = app.scrollViews.allElementsBoundByIndex.filter { container in
                guard container.exists, container.isHittable,
                      VocelloUIRevealRequirement.valid(container.frame),
                      visible.contains(CGPoint(x: container.frame.midX, y: container.frame.midY)) else {
                    return false
                }
                // SwiftUI Label can propagate the same identifier to its image and
                // text. Bind containment to the already resolved element's type,
                // not every descendant carrying the presentation identifier.
                let matches = container.descendants(matching: target.elementType)
                    .matching(identifier: target.identifier)
                observations.append("containerMatches=\(matches.count); targetType=\(target.elementType.rawValue)")
                return !target.identifier.isEmpty && matches.count == 1
                    && matches.element.frame == frame
            }
            guard containers.count == 1, let container = containers.first else {
                observations.append("scroll container missing, ambiguous, or dock-obscured")
                return false
            }
            // Pointer scroll events compile for iOS but fail on touch-only iPhones.
            // Text descendants are genuine visible content, not hidden test anchors.
            // Their complete frames, not just centers/hittability, must clear the dock.
            let texts = container.staticTexts.allElementsBoundByIndex.filter {
                $0.exists && $0.isHittable
            }
            // Cache each text's frame once so directional filtering stays O(N)
            // in IPC accessibility snapshots rather than O(N^2) on long pages
            // like OpenSourceLicensesScreen.
            let textEntries = texts.map { (element: $0, frame: $0.frame) }
            // A swipe the scroll view cannot follow (near its end, with bounce off) lands
            // as a tap on whatever control holds the anchor: on a toggle row's caption it
            // flipped Download over cellular on every swipe (2026-10-25, run
            // 20261025-173415-0398b5f1). Text outside every control goes first.
            let controls = controlFrames(in: container)
            let freeEntries = textEntries.filter { entry in
                let center = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
                return !controls.contains { $0.contains(center) }
            }
            let touchSafe = VocelloUITouchScrollAnchor.touchSafeRect(in: visible) ?? visible
            let visibleEntries = textEntries.filter { entry in
                touchSafe.contains(CGPoint(x: entry.frame.midX, y: entry.frame.midY))
            }
            let wanted = delta < 0 ? delta - 12 : delta + 12
            let minimumPartialDrag = min(abs(wanted), 44)
            let destinationFor: ((element: XCUIElement, frame: CGRect)) -> (XCUIElement, CGFloat)? = { candidate in
                let offsets = visibleEntries.compactMap { entry -> (XCUIElement, CGFloat)? in
                    let offset = entry.frame.midY - candidate.frame.midY
                    guard offset * wanted > 0 else { return nil }
                    return (entry.element, offset)
                }
                // The nearest text at least the wanted distance away, else the farthest.
                let farEnough = offsets.filter { abs($0.1) >= abs(wanted) }.min { abs($0.1) < abs($1.1) }
                return farEnough ?? offsets.max(by: { abs($0.1) < abs($1.1) })
            }
            let hasFullDrag: ((element: XCUIElement, frame: CGRect)) -> Bool = { candidate in
                guard let dest = destinationFor(candidate) else { return false }
                return abs(dest.1) >= abs(wanted)
            }
            let hasUsablePartialDrag: ((element: XCUIElement, frame: CGRect)) -> Bool = { candidate in
                guard let dest = destinationFor(candidate) else { return false }
                return abs(dest.1) >= minimumPartialDrag
            }
            let tallFreeFallback = VocelloUITouchScrollAnchor.tallSwipeIndex(
                frames: freeEntries.map(\.frame), visible: visible, desiredDelta: delta
            ).map { freeEntries[$0] }
            let tallAnyFallback = tallFreeFallback ?? VocelloUITouchScrollAnchor.tallSwipeIndex(
                frames: textEntries.map(\.frame), visible: visible, desiredDelta: delta
            ).map { textEntries[$0] }
            // If the previous bounded drag made zero progress, escalate directly to a
            // control-free tall-text swipe when available rather than repeating a stalled drag
            // or risking accidental activation on an interactive control at scroll-end.
            if search.stationarySamples > 0, let fallback = tallFreeFallback {
                observations.append("stationaryEscalationTallTextSwipe; stationary=\(search.stationarySamples); frame=\(fallback.frame); desiredDeltaY=\(delta)")
                XCTContext.runActivity(named: "Settings bounded touch scroll") { activity in
                    let attachment = XCTAttachment(string: observations.joined(separator: "\n"))
                    attachment.name = "settings-touch-scroll-observations"
                    attachment.lifetime = .keepAlways
                    activity.add(attachment)
                    if delta < 0 {
                        fallback.element.swipeUp(velocity: .slow)
                    } else {
                        fallback.element.swipeDown(velocity: .slow)
                    }
                }
                continue
            }
            // Exhaust control-free anchors before falling back to text inside controls.
            var anchors = freeEntries.filter(hasFullDrag)
            var chosen = VocelloUITouchScrollAnchor.index(
                frames: anchors.map(\.frame), visible: visible, desiredDelta: delta)
            if chosen == nil {
                chosen = VocelloUITouchScrollAnchor.centerSafeIndex(
                    frames: anchors.map(\.frame), visible: visible, desiredDelta: delta)
            }
            if chosen == nil {
                observations.append("no full-distance control-free touch anchor; falling back to text inside a control")
                anchors = textEntries.filter(hasFullDrag)
                chosen = VocelloUITouchScrollAnchor.index(
                    frames: anchors.map(\.frame), visible: visible, desiredDelta: delta)
            }
            if chosen == nil {
                anchors = freeEntries.filter(hasUsablePartialDrag)
                chosen = VocelloUITouchScrollAnchor.index(
                    frames: anchors.map(\.frame), visible: visible, desiredDelta: delta)
                if chosen == nil {
                    chosen = VocelloUITouchScrollAnchor.centerSafeIndex(
                        frames: anchors.map(\.frame), visible: visible, desiredDelta: delta)
                }
            }
            if chosen == nil {
                anchors = textEntries.filter(hasUsablePartialDrag)
                chosen = VocelloUITouchScrollAnchor.index(
                    frames: anchors.map(\.frame), visible: visible, desiredDelta: delta)
            }
            guard let index = chosen else {
                // At doubled-string AX-XXXL, a single row's text can span most of the
                // visible viewport above the tab dock, leaving no second visible text to
                // drag toward. Swipe the tall visible text element directly (never raw
                // coordinates and never a short caption).
                guard let fallback = tallAnyFallback else {
                    observations.append("no fully visible bounded touch anchor in owning scroll view")
                    return false
                }
                observations.append("fallbackTallTextSwipe; frame=\(fallback.frame); desiredDeltaY=\(delta)")
                XCTContext.runActivity(named: "Settings bounded touch scroll") { activity in
                    let attachment = XCTAttachment(string: observations.joined(separator: "\n"))
                    attachment.name = "settings-touch-scroll-observations"
                    attachment.lifetime = .keepAlways
                    activity.add(attachment)
                    if delta < 0 {
                        fallback.element.swipeUp(velocity: .slow)
                    } else {
                        fallback.element.swipeDown(velocity: .slow)
                    }
                }
                continue
            }
            let anchor = anchors[index]
            observations.append("desiredDeltaY=\(delta); touchAnchorFrame=\(anchor.frame); containerFrame=\(container.frame)")
            // Persist before the event: an Objective-C XCTest exception can bypass Swift defer.
            XCTContext.runActivity(named: "Settings bounded touch scroll") { activity in
                let attachment = XCTAttachment(string: observations.joined(separator: "\n"))
                attachment.name = "settings-touch-scroll-observations"
                attachment.lifetime = .keepAlways
                activity.add(attachment)
                // Drag from the anchor to a second visible text about the wanted distance
                // away (plus the touch slop), held before release so it does not fling.
                // Both ends are exact elements. An element swipe on a 20-point caption moved
                // too little to start a scroll at all (2026-10-25, run 20261025-175901-ac6439cf).
                guard let destination = destinationFor(anchor) else {
                    observations.append("no visible text to drag the anchor toward")
                    return
                }
                observations.append("dragOffsetY=\(destination.1)")
                anchor.element.press(forDuration: 0.05, thenDragTo: destination.0, withVelocity: .slow, thenHoldForDuration: 0.2)
            }
        }
        return false
    }
}
#endif

/// A per-test application session. Callers own the instance and must not share it
/// across test methods.
@MainActor
public final class VocelloUIApplicationSession {
    public let app: XCUIApplication

    public init() {
        self.app = XCUIApplication()
    }

    public init(app: XCUIApplication) {
        self.app = app
    }

    /// Starts a clean host-app process using Xcode's configured UI-test target.
    public func launch(
        environment: [String: String],
        arguments: [String] = []
    ) {
        VocelloUIFailureEvidence.observedApp = nil
        app.terminate()
        app.launchEnvironment = environment
        #if os(macOS)
        // RF-23: Sparkle asks about automatic update checks on the second
        // launch, over the window. Its own defaults key, set for this launch
        // only, answers it without a test hook in the app.
        app.launchArguments = arguments + ["-SUEnableAutomaticChecks", "NO"]
        #else
        app.launchArguments = arguments
        #endif
        #if os(macOS)
        VocelloUIFailureEvidence.resetWindowCapture()
        #endif
        app.launch()
        VocelloUIFailureEvidence.observedApp = app
    }

    public func terminate() {
        if VocelloUIFailureEvidence.observedApp === app { VocelloUIFailureEvidence.observedApp = nil }
        app.terminate()
    }
}

/// Preserve the observed app's accessibility tree and any safe failure frame.
/// On Mac the application itself can span the desktop. Only capture a window.
@MainActor
public enum VocelloUIFailureEvidence {
    /// The app under observation; set by `VocelloUIApplicationSession.launch`.
    public static var observedApp: XCUIApplication?

    #if os(macOS)
    /// A known obstruction rules out pixels until a new session launches.
    /// The tree still belongs to Vocello. Do not inspect the blocking dialog.
    static var windowPolicy = VocelloWindowCapturePolicy()

    static func resetWindowCapture() {
        observedApp = nil
        windowPolicy = VocelloWindowCapturePolicy()
    }
    #endif

    private static let maxTreeDumpBytes = 48_000

    public static func capture(reason: String) {
        XCTContext.runActivity(named: "Failure evidence: \(reason)") { activity in
            #if os(macOS)
            if let window = observedApp?.windows.firstMatch,
               let shot = VocelloUIScreenshot.windowCapture(window) {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = "window-at-failure"
                attachment.lifetime = .keepAlways
                activity.add(attachment)
            }
            #else
            if let app = observedApp, let shot = VocelloUIScreenshot.foregroundCapture(app) {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = "app-at-failure"
                attachment.lifetime = .keepAlways
                activity.add(attachment)
            }
            #endif

            if let app = observedApp {
                var tree = app.debugDescription
                if tree.utf8.count > maxTreeDumpBytes {
                    tree = String(tree.prefix(maxTreeDumpBytes)) + "\n…[truncated]"
                }
                let dump = XCTAttachment(string: tree)
                dump.name = "element-tree-at-failure"
                dump.lifetime = .keepAlways
                activity.add(dump)
            }
        }
    }
}

/// Leave unrelated modals to the maintainer. On Mac, also stop window capture
/// before reporting an obstruction so neither the dialog nor its text is attached.
@MainActor
public enum VocelloUIInterruptionSentinel {
    public static func install(on testCase: XCTestCase) {
        testCase.addUIInterruptionMonitor(withDescription: "unrelated modal UI sentinel") { element in
            #if os(macOS)
            VocelloUIFailureEvidence.windowPolicy.recordProbe(unobstructed: false)
            VocelloUIFailureEvidence.capture(reason: "blocked by unrelated modal UI")
            #else
            var summary = element.debugDescription
            if summary.count > 300 {
                summary = String(summary.prefix(300)) + "…"
            }
            VocelloUIFailureEvidence.capture(reason: "blocked by unrelated modal UI: \(summary)")
            #endif
            return false
        }
    }
}

/// Predicate-backed waits used by both Apple-platform UI-test targets.
@MainActor
public enum VocelloUIWait {
    /// Nesting depth of `withSteadyCadence`; while positive, waits keep XCTest's own
    /// one-second predicate polling.
    private static var steadyCadenceDepth = 0

    /// Runs `body` with XCTest's own one-second wait cadence. Measured windows (iPhone
    /// UI performance, a take from Generate to its completed player) keep the harness
    /// load their earlier records were taken under, so a new record stays comparable.
    public static func withSteadyCadence<T>(_ body: () throws -> T) rethrows -> T {
        steadyCadenceDepth += 1
        defer { steadyCadenceDepth -= 1 }
        return try body()
    }

    /// Sets the cadence at a session's start: steady for a whole measured lane (iPhone or
    /// Mac benchmark, perf, delivery cohort), eager
    /// otherwise. Stop-on-failure skips `withSteadyCadence`'s `defer`, so this also clears
    /// a window an earlier test left open.
    public static func resetCadence(steady: Bool) {
        steadyCadenceDepth = steady ? 1 : 0
    }

    /// Polls `evaluate` until it holds or `timeout` passes. It checks at once, then backs
    /// off from 0.1 s to XCTest's one second: `XCTNSPredicateExpectation` and
    /// `waitForExistence` poll about once a second, so a wait for a control that is already
    /// on screen cost a full second (on the iPhone) or two (on the Mac, 778 waits in one
    /// smoke run). Steady-cadence windows keep XCTest's own waiter.
    private static func poll(timeout: TimeInterval, evaluate: @escaping () -> Bool) -> Bool {
        if steadyCadenceDepth == 0 {
            let deadline = Date(timeIntervalSinceNow: timeout)
            var interval: TimeInterval = 0.1
            while true {
                if evaluate() { return true }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return false }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: min(interval, remaining)))
                interval = min(interval * 2, 1.0)
            }
        }
        let predicate = NSPredicate { _, _ in evaluate() }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: NSObject())
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Resolves an element by stable accessibility identifier. Prefer passing
    /// the genuine element `type` (and, for sheet/popover flows, a narrower
    /// `scope`) — a typed, scoped query prunes the accessibility-tree walk
    /// that makes unscoped `.any` lookups slow, and keeps snapshots small
    /// enough to succeed while the UI is animating (e.g. the recording level
    /// meter invalidates the tree ~12×/s). `.any` remains correct for
    /// identifiers SwiftUI attaches to non-obvious element classes.
    public static func element(
        _ app: XCUIApplication,
        id: String,
        type: XCUIElement.ElementType = .any,
        in scope: XCUIElement? = nil
    ) -> XCUIElement {
        let root: XCUIElement = scope ?? app
        return root.descendants(matching: type)[id].firstMatch
    }

    /// Asserts the app's window is frontmost and actually receiving hit-tests
    /// by probing a control that is always present on the platform's root
    /// screen. A failure almost always means a foreign window or a system
    /// permission dialog is covering the app.
    @discardableResult
    public static func assertForegroundUnobstructed(
        _ app: XCUIApplication,
        probe: XCUIElement,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let unobstructed = poll(timeout: timeout) { probe.exists && probe.isHittable }
        #if os(macOS)
        VocelloUIFailureEvidence.windowPolicy.recordProbe(
            unobstructed: unobstructed && app === VocelloUIFailureEvidence.observedApp
        )
        #endif
        if !unobstructed {
            VocelloUIFailureEvidence.capture(reason: "app window obscured or not frontmost")
            XCTFail(
                "App window is obscured or not receiving hit-tests — a system permission dialog "
                    + "or foreign window may be covering it.",
                file: file,
                line: line
            )
        }
        return unobstructed
    }

    @discardableResult
    public static func exists(
        _ element: XCUIElement,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let result = steadyCadenceDepth == 0
            ? poll(timeout: timeout) { element.exists }
            : element.waitForExistence(timeout: timeout)
        if !result {
            VocelloUIFailureEvidence.capture(reason: "element never existed: \(element)")
            XCTFail("Expected element to exist within \(timeout)s: \(element)", file: file, line: line)
        }
        return result
    }

    @discardableResult
    public static func disappears(
        _ element: XCUIElement,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        condition(
            "element to disappear: \(element)",
            timeout: timeout,
            file: file,
            line: line
        ) {
            !element.exists
        }
    }

    @discardableResult
    public static func enabled(
        _ element: XCUIElement,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        condition(
            "element to become enabled: \(element)",
            timeout: timeout,
            file: file,
            line: line
        ) {
            element.exists && element.isEnabled
        }
    }

    @discardableResult
    public static func value(
        _ element: XCUIElement,
        contains expected: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        condition(
            "element value to contain '\(expected)': \(element)",
            timeout: timeout,
            file: file,
            line: line
        ) {
            guard element.exists, let value = element.value as? String else { return false }
            return value.localizedCaseInsensitiveContains(expected)
        }
    }

    @discardableResult
    public static func label(
        _ element: XCUIElement,
        contains expected: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        condition(
            "element label to contain '\(expected)': \(element)",
            timeout: timeout,
            file: file,
            line: line
        ) {
            element.exists && element.label.localizedCaseInsensitiveContains(expected)
        }
    }

    /// Waits on live UI state without fixed sleeps or private test markers.
    @discardableResult
    public static func condition(
        _ description: String,
        timeout: TimeInterval,
        onTimeout: (() -> Void)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        evaluate: @escaping () -> Bool
    ) -> Bool {
        guard poll(timeout: timeout, evaluate: evaluate) else {
            // Capture specialized evidence before stop-on-failure aborts the test.
            onTimeout?()
            VocelloUIFailureEvidence.capture(reason: description)
            XCTFail("Timed out after \(timeout)s waiting for \(description)", file: file, line: line)
            return false
        }
        return true
    }

    /// Waits like `condition`, but treats a timeout as an answer rather than a
    /// failure. Use it only where not happening is a legitimate outcome the
    /// caller acts on -- an edge drag that missed, a frame that has finished
    /// settling -- never as a way to soften an assertion that should fail.
    public static func settles(
        _ description: String,
        timeout: TimeInterval,
        evaluate: @escaping () -> Bool
    ) -> Bool {
        poll(timeout: timeout, evaluate: evaluate)
    }

    /// Waits for `evaluate` like `condition`, but also gives up early when the
    /// visible `progress` signature has not changed for `stallBudget` seconds.
    /// Long generations legitimately take many minutes; a run whose UI stops
    /// changing for that long is stuck, and waiting out a 10- or 15-minute
    /// ceiling only delays the diagnosis.
    public static func progressing(
        _ description: String,
        timeout: TimeInterval,
        stallBudget: TimeInterval = 120,
        pollInterval: TimeInterval = 1.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        progress: @escaping () -> String,
        evaluate: @escaping () -> Bool
    ) -> Bool {
        let started = Date()
        var lastSignature = progress()
        var lastChange = started
        while true {
            if evaluate() { return true }
            let now = Date()
            if now.timeIntervalSince(started) >= timeout {
                VocelloUIFailureEvidence.capture(reason: description)
                XCTFail("Timed out after \(timeout)s waiting for \(description)", file: file, line: line)
                return false
            }
            let signature = progress()
            if signature != lastSignature {
                lastSignature = signature
                lastChange = now
            } else if now.timeIntervalSince(lastChange) >= stallBudget {
                VocelloUIFailureEvidence.capture(reason: "\(description) (stalled)")
                XCTFail(
                    "No visible progress for \(Int(stallBudget))s while waiting for \(description) "
                    + "(last signature: \(signature))",
                    file: file, line: line
                )
                return false
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: pollInterval))
        }
    }
}

/// Normalizes the stable boolean and English values XCTest returns for genuine
/// Toggle and Switch controls. Unknown or localized strings remain unknown so
/// callers can fail closed instead of mutating a preference blindly.
@MainActor
public enum VocelloUIToggle {
    public static func state(of toggle: XCUIElement) -> Bool? {
        state(from: toggle.value)
    }

    public static func state(from rawValue: Any?) -> Bool? {
        if let value = rawValue as? Bool { return value }
        if let value = rawValue as? NSNumber { return value.boolValue }
        guard let value = rawValue as? String else { return nil }
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "on", "true", "selected": return true
        case "0", "off", "false", "not selected": return false
        default: return nil
        }
    }

    /// Returns whether a primary action is required, or `nil` when XCTest's
    /// value is not trustworthy enough to make a mutation decision.
    public static func mutationRequired(currentValue: Any?, desiredState: Bool) -> Bool? {
        guard let currentState = state(from: currentValue) else { return nil }
        return currentState != desiredState
    }
}

/// Scrolls until an element becomes hittable, and says so when it never does.
/// `VocelloUIPrimaryAction` requires hittability and neither platform's tap
/// auto-scrolls. A silent `false` used to let a later, unrelated assertion
/// take the blame; every miss is now reported at the reveal site.
@MainActor
public enum VocelloUIScroll {
    #if os(macOS)
    /// Wheel-scrolls a container (e.g. the Settings form whose clone-consent
    /// toggle is deliberately last) until the element is hittable.
    ///
    /// The budget is the container, not a step count. A fixed count encodes a
    /// guess about how tall a screen is, and that guess expired: once UIF-05
    /// put Settings on the type scale, the pseudo-localized page grew past the
    /// old 8 x 120 pt budget and the localization lane failed to reach a
    /// consent toggle that a user scrolls to without trouble. So this scrolls
    /// while the element is still travelling and stops when the container has
    /// nothing left to give. `maxAttempts` is only a runaway guard.
    @discardableResult
    public static func intoView(
        _ element: XCUIElement,
        in container: XCUIElement,
        maxAttempts: Int = 60,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        var lastTop = CGFloat.greatestFiniteMagnitude
        var stalledScrolls = 0
        var missingScrolls = 0
        var scrolls = 0
        var reachedEnd = false
        while scrolls < maxAttempts {
            if element.exists && element.isHittable { return true }
            container.scroll(byDeltaX: 0, deltaY: -120)
            scrolls += 1

            // An element that never appears needs its own budget. It used to
            // `continue` straight past the stall bookkeeping below, which froze
            // `stalledScrolls` at zero — so the one case this loop exists to
            // fail fast on, a target that is not there at all, was the one case
            // that always paid the full runaway budget before failing.
            guard element.exists else {
                missingScrolls += 1
                if missingScrolls >= 8 {
                    reachedEnd = true
                    break
                }
                continue
            }
            missingScrolls = 0
            let top = element.frame.minY
            // A point of tolerance: the window server rounds to backing pixels.
            if top < lastTop - 1 {
                stalledScrolls = 0
            } else {
                stalledScrolls += 1
            }
            lastTop = top
            // Two scrolls that moved nothing mean the container is at its end
            // and the element is genuinely unreachable, not merely far away.
            if stalledScrolls >= 2 {
                reachedEnd = true
                break
            }
        }
        let revealed = element.exists && element.isHittable
        if !revealed {
            VocelloUIFailureEvidence.capture(reason: "reveal \(element.identifier)")
            let why: String
            if missingScrolls >= 8 {
                why = "it never appeared in \(scrolls) scrolls — check the identifier and the container"
            } else if reachedEnd {
                why = "the container stopped scrolling with it still out of reach"
            } else {
                why = "the \(maxAttempts)-scroll runaway guard fired first"
            }
            XCTFail(
                "Could not scroll \(element.identifier) into view after \(scrolls) scrolls: \(why)",
                file: file,
                line: line
            )
        }
        return revealed
    }
    #else
    /// Swipes up on the surface (the app by default) until the element is
    /// hittable; the shared reveal for plain scroll surfaces. Settings rows use
    /// `VocelloUISettingsReveal`, whose bounded drags keep clear of toggles.
    @discardableResult
    public static func reveal(
        _ element: XCUIElement,
        in surface: XCUIElement,
        maxAttempts: Int = 16,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        for _ in 0 ..< maxAttempts {
            if element.exists && element.isHittable { return true }
            surface.swipeUp()
        }
        let revealed = element.exists && element.isHittable
        if !revealed {
            VocelloUIFailureEvidence.capture(reason: "reveal \(element.identifier)")
            XCTFail("Could not reveal \(element.identifier) after \(maxAttempts) swipes",
                    file: file, line: line)
        }
        return revealed
    }
    #endif
}

/// The platform-native primary activation gesture, always against an exact element.
@MainActor
public enum VocelloUIPrimaryAction {
    @discardableResult
    public static func perform(
        on element: XCUIElement,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        guard VocelloUIWait.condition(
            "element to become hittable for its primary action: \(element)",
            timeout: timeout,
            file: file,
            line: line,
            evaluate: { element.exists && element.isEnabled && element.isHittable }
        ) else {
            return false
        }

        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
        return true
    }
}

/// Deterministic text replacement without coordinate taps or label-based queries.
@MainActor
public enum VocelloUITextEntry {
    @discardableResult
    /// `submit` types Return after the text in the same call, for a field whose Return
    /// is Done or Search: one keyboard round trip instead of two.
    public static func replace(
        in element: XCUIElement,
        with text: String,
        submit: Bool = false,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        guard VocelloUIPrimaryAction.perform(
            on: element,
            timeout: timeout,
            file: file,
            line: line
        ) else {
            return false
        }

        #if os(macOS)
        element.typeKey("a", modifierFlags: .command)
        element.typeKey(.delete, modifierFlags: [])
        #else
        if let currentValue = element.value as? String, !currentValue.isEmpty {
            // BKL-16: tapping a populated iOS UITextView often places the caret at the start,
            // where plain backspaces delete nothing. Triple-tap selects each paragraph before
            // deleting, with a double-tap + backspace fallback for any short residual token.
            if element.elementType == .textView {
                for _ in 0..<3 {
                    guard let remaining = element.value as? String, !remaining.isEmpty else { break }
                    element.tap(withNumberOfTaps: 3, numberOfTouches: 1)
                    element.typeText(XCUIKeyboardKey.delete.rawValue)
                }
                if let remaining = element.value as? String, !remaining.isEmpty {
                    element.doubleTap()
                    element.typeText(XCUIKeyboardKey.delete.rawValue)
                }
                if let remaining = element.value as? String, !remaining.isEmpty {
                    element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: remaining.count + 4))
                }
            } else {
                element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count))
            }
        }
        #endif
        element.typeText(submit ? text + "\n" : text)
        return true
    }
}

#if os(macOS)
/// Cursor parking for measurement scenarios (§K): after a positioning click
/// the pointer rests on the control it clicked and Liquid Glass hover
/// effects animate at display refresh for as long as it stays there. Parking
/// at the screen corner removes the hover surface without touching the app.
public enum VocelloUICursor {
    public static func park() {
        CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: CGPoint(x: 2, y: 2),
            mouseButton: .left
        )?.post(tap: .cghidEventTap)
    }
}
#endif

/// Scenario wall-clock markers for the macOS UI-perf lane. The test process
/// prints one base64 JSON line per scenario window; the runner's log capture
/// preserves it and `scripts/check_macos_ui_perf.py` joins the windows
/// against the in-app frame probe's continuous rows (same transport as the
/// bench take manifest).
public struct VocelloUIPerfScenarioMarker: Codable {
    public let schemaVersion: Int
    public let scenario: String
    public let windowStartEpochMS: Int64
    public let windowEndEpochMS: Int64
    public let actionCount: Int
    /// Optional sub-windows of a scenario that repeats one cycle of actions;
    /// the checker reports a hitch rate per cycle (audit #34(b)). Omitted from
    /// the JSON when nil, so markers without cycles are unchanged.
    public let cycles: [VocelloUIPerfCycle]?
    /// Optional named spans inside the window (audit #32): the harness's own
    /// accessibility queries (`query`) apart from the actions and the app's
    /// reaction to them (`action`), so the checker can say how much of the
    /// window's hitch time fell while the harness queried. Omitted when nil.
    public let phases: [VocelloUIPerfPhase]?

    public init(
        scenario: String,
        windowStartEpochMS: Int64,
        windowEndEpochMS: Int64,
        actionCount: Int,
        cycles: [VocelloUIPerfCycle]? = nil,
        phases: [VocelloUIPerfPhase]? = nil
    ) {
        self.schemaVersion = 1
        self.scenario = scenario
        self.windowStartEpochMS = windowStartEpochMS
        self.windowEndEpochMS = windowEndEpochMS
        self.actionCount = actionCount
        self.cycles = cycles
        self.phases = phases
    }

    public func emit() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        print("VOCELLO_UIPERF_SCENARIO=\(data.base64EncodedString())")
        // stdout is fully buffered under the runner's pipe; a crash later in
        // the run must not take the markers of completed scenarios with it.
        unsafe fflush(stdout)
    }
}

/// One repeated cycle inside a marked UI-perf window, in wall-clock epoch
/// milliseconds; cycles are ordered, disjoint and inside their window.
public struct VocelloUIPerfCycle: Codable {
    public let startEpochMS: Int64
    public let endEpochMS: Int64

    public init(startEpochMS: Int64, endEpochMS: Int64) {
        self.startEpochMS = startEpochMS
        self.endEpochMS = endEpochMS
    }
}

/// One named span inside a marked UI-perf window (audit #32), in wall-clock
/// epoch milliseconds; phases are ordered, disjoint and inside their window.
public struct VocelloUIPerfPhase: Codable {
    public let name: String
    public let startEpochMS: Int64
    public let endEpochMS: Int64

    public init(name: String, startEpochMS: Int64, endEpochMS: Int64) {
        self.name = name
        self.startEpochMS = startEpochMS
        self.endEpochMS = endEpochMS
    }
}

/// Named spans of one measured window, in wall-clock epoch milliseconds
/// (audit #32); appended in order, so they are disjoint and ordered.
/// Shared by both macOS and iOS UI-perf suites.
@MainActor
public final class VocelloPerfPhaseLog {
    public private(set) var phases: [VocelloUIPerfPhase] = []

    public init() {}

    public func append(_ name: String, from start: Int64, to end: Int64) {
        phases.append(VocelloUIPerfPhase(name: name, startEpochMS: start, endEpochMS: max(start, end)))
    }
}

/// Where one UI-perf scenario's lane time went (audit #82): wall-clock epoch
/// stamps from the scenario's launch to the end of its measured window, printed
/// as one `VOCELLO_UIPERF_SETUP=<base64>` line the checker folds into the report.
public struct VocelloUIPerfSetupMarker: Codable {
    public let schemaVersion: Int
    public let scenario: String
    /// Ordered stamps: `launchStart`, `launchReady`, `settled`, `windowStart`,
    /// `windowEnd` (a scenario may add its own setup steps between them).
    public let stamps: [String: Int64]
    /// How many History entries the scenario's profile held, when the scenario seeded it
    /// (RF-61, audit finding T11): a History scenario's frame cost depends on it.
    public let archiveCount: Int?

    public init(scenario: String, stamps: [String: Int64], archiveCount: Int? = nil) {
        self.schemaVersion = 1
        self.scenario = scenario
        self.stamps = stamps
        self.archiveCount = archiveCount
    }

    public func emit() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        print("VOCELLO_UIPERF_SETUP=\(data.base64EncodedString())")
        unsafe fflush(stdout)
    }
}

/// Frame assertions for controls that must stay legible under long strings. Failures attach the
/// same evidence as `VocelloUIWait` and name the identifier and frame in the message.
@MainActor
public enum VocelloUILayoutAssert {
    public static func assertSingleLine(
        _ element: XCUIElement,
        maxHeight: CGFloat,
        minWidth: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard element.exists else {
            VocelloUIFailureEvidence.capture(reason: "layout subject missing: \(element)")
            XCTFail("Layout subject does not exist: \(element)", file: file, line: line)
            return
        }
        let frame = element.frame
        guard VocelloUILayoutBounds.singleLine(frame, maxHeight: maxHeight, minWidth: minWidth) else {
            VocelloUIFailureEvidence.capture(reason: "collapsed or wrapped control \(element.identifier)")
            XCTFail(
                "\(element.identifier) is not a single legible line: frame \(frame) "
                + "(expected height <= \(maxHeight), width >= \(minWidth))",
                file: file, line: line
            )
            return
        }
    }

    public static func assertWithinWindow(
        _ element: XCUIElement,
        of app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard element.exists else {
            VocelloUIFailureEvidence.capture(reason: "layout subject missing: \(element)")
            XCTFail("Layout subject does not exist: \(element)", file: file, line: line)
            return
        }
        let window = app.windows.firstMatch.frame
        let frame = element.frame
        guard VocelloUILayoutBounds.horizontallyWithin(frame, window: window) else {
            VocelloUIFailureEvidence.capture(reason: "control outside the window \(element.identifier)")
            XCTFail(
                "\(element.identifier) overflows the window horizontally: frame \(frame), window \(window)",
                file: file, line: line
            )
            return
        }
    }

    /// Containment on both axes. Use it only for a control with nothing
    /// scrollable above it, because below the fold is a legitimate place for a
    /// list row and an unreachable one for a dock.
    public static func assertFullyWithinWindow(
        _ element: XCUIElement,
        of app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard element.exists else {
            VocelloUIFailureEvidence.capture(reason: "layout subject missing: \(element)")
            XCTFail("Layout subject does not exist: \(element)", file: file, line: line)
            return
        }
        let window = app.windows.firstMatch.frame
        let frame = element.frame
        guard VocelloUILayoutBounds.fullyWithin(frame, window: window) else {
            VocelloUIFailureEvidence.capture(reason: "control clipped by the window \(element.identifier)")
            XCTFail(
                "\(element.identifier) does not fit the window: frame \(frame), window \(window). "
                + "Nothing scrolls above it, so the part outside cannot be reached.",
                file: file, line: line
            )
            return
        }
    }
}

/// Screenshots are retained in the xcresult; no out-of-band coordinate metadata is used.
@MainActor
public enum VocelloUIScreenshot {
    #if os(macOS)
    /// An application screenshot can cover the entire Mac display. Even when
    /// a caller erases the query type, capture only a real foreground window.
    static func windowCapture(_ window: XCUIElement) -> XCUIScreenshot? {
        guard let app = VocelloUIFailureEvidence.observedApp else { return nil }
        func eligible() -> Bool {
            guard VocelloUIFailureEvidence.windowPolicy.isAllowed else { return false }
            // An accessibility query can synchronously fire the interruption monitor.
            let isWindow = window.exists && window.elementType == .window
            let foreground = app.state == .runningForeground
            return VocelloUIFailureEvidence.windowPolicy.permitsCapture(foreground: foreground, window: isWindow)
        }
        guard eligible() else { return nil }
        let screenshot = window.screenshot()
        guard eligible() else { return nil }
        return screenshot
    }
    #else
    /// The Home Screen, another app or a lock screen can replace the test target
    /// during a background transition. Never fall back to the whole device screen.
    static func foregroundCapture(_ app: XCUIApplication) -> XCUIScreenshot? {
        guard app.state == .runningForeground else { return nil }
        let image = app.screenshot()
        guard app.state == .runningForeground else { return nil }
        return image
    }
    #endif

    public static func attach(
        _ app: XCUIApplication,
        named name: String,
        lifetime: XCTAttachment.Lifetime = .keepAlways
    ) {
        #if os(macOS)
        attach(app.windows.firstMatch, named: name, lifetime: lifetime)
        #else
        guard let shot = foregroundCapture(app) else { return }
        XCTContext.runActivity(named: "Screenshot: \(name)") { activity in
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = name
            attachment.lifetime = lifetime
            activity.add(attachment)
        }
        #endif
    }

    public static func attach(
        _ element: XCUIElement,
        named name: String,
        lifetime: XCTAttachment.Lifetime = .keepAlways
    ) {
        #if os(macOS)
        guard let screenshot = windowCapture(element) else {
            XCTFail("No unobstructed Vocello window for \(name)")
            return
        }
        #else
        guard element.exists else { return }
        let screenshot = element.screenshot()
        #endif
        XCTContext.runActivity(named: "Screenshot: \(name)") { activity in
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = name
            attachment.lifetime = lifetime
            activity.add(attachment)
        }
    }

    #if os(iOS)
    /// Captures a previously sampled element frame from a fresh app screenshot. Long-running
    /// model-delivery phases can transition between an `exists` check and `element.screenshot()`;
    /// cropping the stable application screenshot avoids turning that honest state transition
    /// into an XCUITest snapshot failure while preserving quantitative pixels for host analysis.
    @discardableResult
    public static func attach(
        _ app: XCUIApplication,
        cropping frame: CGRect,
        named name: String,
        lifetime: XCTAttachment.Lifetime = .keepAlways
    ) -> Bool {
        let appFrame = app.frame
        let screenshot = app.screenshot()
        return attach(
            screenshot,
            appFrame: appFrame,
            cropping: frame,
            named: name,
            lifetime: lifetime
        )
    }

    /// Crops multiple evidence attachments from one immutable application screenshot. Reusing
    /// the same pixels keeps row and progress evidence temporally aligned even when the transfer
    /// completes while XCTest is exporting attachments.
    @discardableResult
    public static func attach(
        _ screenshot: XCUIScreenshot,
        appFrame: CGRect,
        cropping frame: CGRect,
        named name: String,
        lifetime: XCTAttachment.Lifetime = .keepAlways
    ) -> Bool {
        guard frame.width > 0,
              frame.height > 0,
              appFrame.width > 0,
              appFrame.height > 0 else {
            return false
        }

        guard let source = screenshot.image.cgImage else { return false }
        let scaleX = CGFloat(source.width) / appFrame.width
        let scaleY = CGFloat(source.height) / appFrame.height
        let sourceBounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let requested = CGRect(
            x: (frame.minX - appFrame.minX) * scaleX,
            y: (frame.minY - appFrame.minY) * scaleY,
            width: frame.width * scaleX,
            height: frame.height * scaleY
        ).integral.intersection(sourceBounds)
        guard requested.width >= 1,
              requested.height >= 1,
              let cropped = source.cropping(to: requested) else {
            return false
        }

        let image = UIImage(
            cgImage: cropped,
            scale: screenshot.image.scale,
            orientation: screenshot.image.imageOrientation
        )
        XCTContext.runActivity(named: "Screenshot: \(name)") { activity in
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = lifetime
            activity.add(attachment)
        }
        return true
    }
    #endif
}

/// Canonical UI-driven benchmark corpus and ordering shared by Apple UI-test targets.
public enum VocelloUIBenchMatrix {
    public enum Mode: String, CaseIterable, Sendable {
        case custom
        case design
        case clone
    }

    public enum Length: String, CaseIterable, Sendable {
        case short
        case medium
        case long
    }

    public enum WarmState: String, Sendable {
        case cold
        case warm
    }

    public struct Take: Equatable, Sendable {
        public let mode: Mode
        public let length: Length
        public let warmState: WarmState
        public let repetition: Int
        public let text: String

        public var cellID: String {
            "\(mode.rawValue)/\(length.rawValue)/\(warmState.rawValue)#\(repetition)"
        }
    }

    public struct Configuration: Equatable, Sendable {
        public let modes: [Mode]
        public let lengths: [Length]
        public let warmRepetitions: Int
        /// Warm repetitions per `mode/length` that override `warmRepetitions`
        /// (a declared matrix version of `config/ui-bench-matrix.json`, audit
        /// #30); empty for the uniform matrix.
        public let warmAllocation: [String: Int]

        public init(
            modes: [Mode] = Mode.allCases,
            lengths: [Length] = Length.allCases,
            warmRepetitions: Int = 3,
            warmAllocation: [String: Int] = [:]
        ) throws {
            guard !modes.isEmpty else { throw ConfigurationError.emptyModes }
            guard !lengths.isEmpty else { throw ConfigurationError.emptyLengths }
            guard Set(modes.map(\.rawValue)).count == modes.count else {
                throw ConfigurationError.duplicateValue("mode")
            }
            guard Set(lengths.map(\.rawValue)).count == lengths.count else {
                throw ConfigurationError.duplicateValue("length")
            }
            guard warmRepetitions >= 1 else {
                throw ConfigurationError.invalidWarmRepetitions(warmRepetitions)
            }
            let cells = Set(Mode.allCases.flatMap { mode in
                Length.allCases.map { "\(mode.rawValue)/\($0.rawValue)" }
            })
            for (cell, repetitions) in warmAllocation {
                guard cells.contains(cell), repetitions >= 1 else {
                    throw ConfigurationError.invalidAllocation("\(cell)=\(repetitions)")
                }
            }
            self.modes = modes
            self.lengths = lengths
            self.warmRepetitions = warmRepetitions
            self.warmAllocation = warmAllocation
        }

        /// The warm repetitions of one mode and length under this matrix.
        public func warmRepetitions(mode: Mode, length: Length) -> Int {
            warmAllocation["\(mode.rawValue)/\(length.rawValue)"] ?? warmRepetitions
        }

        public init(
            environment: [String: String],
            keyPrefix: String
        ) throws {
            let modes = try Self.parseList(
                environment["\(keyPrefix)_MODES"],
                defaultValue: Mode.allCases,
                type: Mode.self,
                kind: "mode"
            )
            let lengths = try Self.parseList(
                environment["\(keyPrefix)_LENGTHS"],
                defaultValue: Length.allCases,
                type: Length.self,
                kind: "length"
            )
            let warm: Int
            if let raw = environment["\(keyPrefix)_WARM"], !raw.isEmpty {
                guard let parsed = Int(raw) else { throw ConfigurationError.invalidInteger(raw) }
                warm = parsed
            } else {
                warm = 3
            }
            let allocation = try Self.parseAllocation(environment["\(keyPrefix)_ALLOCATION"])
            try self.init(modes: modes, lengths: lengths, warmRepetitions: warm, warmAllocation: allocation)
        }

        /// `custom/short=5,custom/long=2` (scripts/ui_bench_allocation.py's
        /// runner form); empty or absent for the uniform matrix.
        private static func parseAllocation(_ raw: String?) throws -> [String: Int] {
            var allocation: [String: Int] = [:]
            for component in (raw ?? "").split(separator: ",") {
                let entry = component.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !entry.isEmpty else { continue }
                let parts = entry.split(separator: "=", omittingEmptySubsequences: false)
                guard parts.count == 2, let repetitions = Int(parts[1]),
                      allocation[String(parts[0])] == nil else {
                    throw ConfigurationError.invalidAllocation(entry)
                }
                allocation[String(parts[0])] = repetitions
            }
            return allocation
        }

        private static func parseList<Value: RawRepresentable>(
            _ raw: String?,
            defaultValue: [Value],
            type: Value.Type,
            kind: String
        ) throws -> [Value] where Value.RawValue == String {
            guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return defaultValue
            }
            return try raw.split(separator: ",").map { component in
                let value = String(component).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let parsed = Value(rawValue: value) else {
                    throw ConfigurationError.unknownValue(kind: kind, value: value)
                }
                return parsed
            }
        }
    }

    public enum ConfigurationError: Error, CustomStringConvertible {
        case emptyModes
        case emptyLengths
        case duplicateValue(String)
        case invalidWarmRepetitions(Int)
        case invalidInteger(String)
        case unknownValue(kind: String, value: String)
        case invalidAllocation(String)

        public var description: String {
            switch self {
            case .emptyModes:
                return "benchmark mode list is empty"
            case .emptyLengths:
                return "benchmark length list is empty"
            case .duplicateValue(let kind):
                return "benchmark \(kind) list contains a duplicate"
            case .invalidWarmRepetitions(let value):
                return "benchmark warm repetition count must be at least 1, got \(value)"
            case .invalidInteger(let value):
                return "benchmark integer is invalid: \(value)"
            case .unknownValue(let kind, let value):
                return "unknown benchmark \(kind): \(value)"
            case .invalidAllocation(let entry):
                return "benchmark matrix allocation entry is invalid: \(entry)"
            }
        }
    }

    /// The app's registered benchmark seed-policy knob (`BenchSeedPolicy`,
    /// audit #29) and, for a process that runs several takes without a
    /// current-take file (the iPhone), its ordered cell schedule.
    public static let seedPolicyAppKey = "QWENVOICE_BENCH_SEED_POLICY"
    public static let seedCellsAppKey = "QWENVOICE_BENCH_SEED_CELLS"

    /// The seed policy the runner selected through `<prefix>_SEED_POLICY`, or
    /// nil for random per-take seeds (`generated` or absent).
    public static func seedPolicy(environment: [String: String], keyPrefix: String) -> String? {
        guard let raw = environment["\(keyPrefix)_SEED_POLICY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty, raw != "generated" else {
            return nil
        }
        return raw
    }

    public static let voiceDesignBrief =
        "A warm, calm middle-aged male narrator with a clear, measured pace."
    public static let cloneVoiceID = "A_warm_elderly_woman"

    #if os(iOS)
    // This text sits exactly at 150 characters — the on-device cap in force when it
    // was chosen. The limit is 900 now (memory-qualified 2026-07-24), but the cell
    // text stays fixed so benchmark history remains comparable across the change.
    private static let longBenchmarkText =
        "The morning train slipped quietly out of the station, carrying sleepy travelers toward the coast while grey water shimmered beyond the fogged windows."
    #else
    private static let longBenchmarkText =
        "The morning train slipped quietly out of the station, carrying a handful of sleepy travelers toward the coast. Outside the fogged windows, pale fields gave way to grey water, and the rhythm of the rails settled into a steady, hypnotic hum. By the time the sun finally broke through, most of the passengers had drifted into an unhurried silence."
    #endif

    public static let corpus: [(length: Length, text: String)] = [
        (.short, "The train left the station at dawn."),
        (.medium, "The morning train slipped quietly out of the station, carrying a handful of sleepy travelers toward the coast."),
        (.long, longBenchmarkText),
    ]

    public static let defaultConfiguration = try! Configuration()

    public static let defaultTakes: [Take] = {
        let result = takes(configuration: defaultConfiguration)
        precondition(result.count == 29, "The canonical Vocello UI benchmark must contain 29 takes")
        return result
    }()

    public static func text(for length: Length) -> String {
        guard let entry = corpus.first(where: { $0.length == length }) else {
            preconditionFailure("Missing UI benchmark corpus entry for \(length.rawValue)")
        }
        return entry.text
    }

    /// Custom and Design each begin with one cold medium take. Clone has no
    /// cold take. Every selected mode then runs the configured warm length grid.
    public static func takes(configuration: Configuration) -> [Take] {
        var result: [Take] = []
        let coldLength = configuration.lengths.contains(.medium)
            ? Length.medium
            : configuration.lengths[0]

        for mode in configuration.modes {
            if mode != .clone {
                result.append(
                    Take(
                        mode: mode,
                        length: coldLength,
                        warmState: .cold,
                        repetition: 0,
                        text: text(for: coldLength)
                    )
                )
            }
            for length in configuration.lengths {
                for repetition in 0..<configuration.warmRepetitions(mode: mode, length: length) {
                    result.append(
                        Take(
                            mode: mode,
                            length: length,
                            warmState: .warm,
                            repetition: repetition,
                            text: text(for: length)
                        )
                    )
                }
            }
        }
        return result
    }
}
