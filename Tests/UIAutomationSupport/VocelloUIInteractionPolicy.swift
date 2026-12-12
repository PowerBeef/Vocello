import CoreGraphics
import Foundation

#if os(macOS)
/// One launch owns one capture decision. An interruption while the probe
/// is waiting must survive a later successful hit test in the same launch.
struct VocelloWindowCapturePolicy {
    private enum State { case awaitingProbe, allowed, blocked }
    private var state = State.awaitingProbe

    mutating func recordProbe(unobstructed: Bool) {
        if !unobstructed {
            state = .blocked
        } else if state == .awaitingProbe {
            state = .allowed
        }
    }

    var isAllowed: Bool { state == .allowed }

    func permitsCapture(foreground: Bool, window: Bool) -> Bool {
        isAllowed && foreground && window
    }
}
#endif

/// Visibility and actionability are different claims. Layout checks always require
/// the whole frame. An explicitly selected navigation control may be activated only
/// when its central 44-point band is safely inside the viewport (plus XCUI hittability).
enum VocelloUIRevealRequirement {
    case fullVisibility, navigation

    func requiredFrame(_ frame: CGRect, visible: CGRect) -> CGRect {
        guard self == .navigation, frame.height > 44 else { return frame }
        return CGRect(x: frame.minX, y: frame.midY - 22, width: frame.width, height: 44)
    }

    func satisfied(by frame: CGRect, visible: CGRect) -> Bool {
        guard Self.valid(frame), Self.valid(visible) else { return false }
        return visible.contains(requiredFrame(frame, visible: visible))
    }

    static func valid(_ frame: CGRect) -> Bool {
        !frame.isEmpty && !frame.isNull && !frame.isInfinite
            && [frame.minX, frame.minY, frame.maxX, frame.maxY].allSatisfy(\.isFinite)
    }

    static func viewport(window: CGRect, statusBar: CGRect?, dock: CGRect) -> CGRect? {
        guard valid(window), valid(dock), window.intersects(dock) else { return nil }
        let top = statusBar.flatMap { valid($0) ? max(window.minY, $0.maxY) : nil } ?? window.minY
        let bottom = dock.minY - 4
        guard bottom > top else { return nil }
        return CGRect(x: window.minX, y: top, width: window.width, height: bottom - top)
    }
}

/// Layout bounds a rendered control must respect under long strings. The pseudo-localized
/// readiness journey (2026-09-13) rendered a saved-voice chip one character per line
/// (30 × 340 pt) and pushed its action buttons past the window; both are frame facts
/// the accessibility snapshot exposes, so the lane asserts them instead of a reviewer.
enum VocelloUILayoutBounds {
    /// A single-line label: a valid frame no taller than `maxHeight` and at least `minWidth` wide.
    static func singleLine(_ frame: CGRect, maxHeight: CGFloat, minWidth: CGFloat) -> Bool {
        guard VocelloUIRevealRequirement.valid(frame) else { return false }
        return frame.height <= maxHeight && frame.width >= minWidth
    }

    /// Horizontal containment only: rows below the fold are legitimately outside the window
    /// vertically, while overflow past the right edge is the collapse signal.
    static func horizontallyWithin(_ frame: CGRect, window: CGRect, tolerance: CGFloat = 1) -> Bool {
        guard VocelloUIRevealRequirement.valid(frame), VocelloUIRevealRequirement.valid(window) else { return false }
        return frame.minX >= window.minX - tolerance && frame.maxX <= window.maxX + tolerance
    }

    /// Containment on both axes, for a control that has no scroll view under it
    /// and therefore no legitimate reason to be below the fold. The Studio dock
    /// is the case this exists for: its column does not scroll, so a dock whose
    /// bottom edge is past the window's is not off-screen, it is unreachable.
    ///
    /// This is the shape of the defect an audit found and no test could: at the
    /// window minimum the app declares, a Studio column with a finished take
    /// needs more height than the minimum allows, and the dock is what pays.
    static func fullyWithin(_ frame: CGRect, window: CGRect, tolerance: CGFloat = 1) -> Bool {
        guard horizontallyWithin(frame, window: window, tolerance: tolerance) else { return false }
        return frame.minY >= window.minY - tolerance && frame.maxY <= window.maxY + tolerance
    }
}

/// Test-only bounded search. Geometry comes from the current accessibility snapshot,
/// not coordinates to tap or assumptions about the retained scroll position.
struct VocelloUIRevealSearch {
    /// The finger's direction. The Settings reveal performs it as an element-to-element drag.
    enum Swipe { case up, down }
    private(set) var attempts = 0
    let preferred: Swipe
    private var previousFrame: CGRect?
    private var previousDirection: Swipe?
    private(set) var stationarySamples = 0
    private var stepLimit: CGFloat = 120

    init(preferred: Swipe) {
        self.preferred = preferred
    }

    /// Desired content movement (negative Y reveals content below), used to
    /// choose a small touch anchor. This is not a pointer event or a promise of
    /// exact UIKit displacement; every touch must be followed by a fresh snapshot.
    mutating func nextScroll(target: CGRect?, visible: CGRect) -> CGFloat? {
        guard VocelloUIRevealRequirement.valid(visible) else { return nil }
        let validTarget = target.flatMap { VocelloUIRevealRequirement.valid($0) ? $0 : nil }
        if let frame = validTarget {
            guard frame.height <= visible.height, frame.width <= visible.width,
                  frame.minX >= visible.minX, frame.maxX <= visible.maxX,
                  !visible.contains(frame) else { return nil }
            if let previousFrame, abs(frame.minY - previousFrame.minY) < 0.5,
               abs(frame.height - previousFrame.height) < 0.5 {
                stationarySamples += 1
            } else {
                stationarySamples = 0
            }
            guard stationarySamples < 3 else { return nil }
        } else {
            stationarySamples = 0
        }
        previousFrame = validTarget
        guard let direction = next(target: validTarget, visible: visible) else { return nil }
        if let previousDirection, direction != previousDirection {
            stepLimit = max(4, stepLimit / 2)
        }
        previousDirection = direction
        let distance: CGFloat
        if let frame = validTarget {
            let gap = direction == .up ? frame.maxY - visible.maxY : visible.minY - frame.minY
            // Aim inside the fitting interval instead of balancing on its edge.
            distance = gap + min(8, (visible.height - frame.height) / 2)
        } else {
            distance = stepLimit
        }
        let magnitude = min(distance, stepLimit, visible.height / 4)
        guard magnitude.isFinite, magnitude > 0 else { return nil }
        return direction == .up ? -magnitude : magnitude
    }

    mutating func next(target: CGRect?, visible: CGRect) -> Swipe? {
        guard attempts < 20 else { return nil }
        attempts += 1
        if let target, VocelloUIRevealRequirement.valid(target) {
            if target.minY < visible.minY { return .down }
            if target.maxY > visible.maxY { return .up }
        }
        // Some virtualized/offscreen elements expose no usable frame. Search both
        // directions within one fixed budget; never repeat an entire test attempt.
        return attempts <= 10 ? preferred : (preferred == .up ? .down : .up)
    }
}

/// Picks the reveal's touch anchor inside the touch-safe viewport:
/// - `index`: prefers a completely visible text descendant bounded to half the viewport.
/// - `centerSafeIndex`: strictly interior-centered fallback for oversized AX-XXXL
///   paragraphs dragged via `press(forDuration:thenDragTo:)`, which touches `(midX, midY)`.
/// - `tallSwipeIndex`: direct tall-text swipe candidate whose `[0.25, 0.75]` vertical
///   swipe span stays inside the touch-safe viewport.
enum VocelloUITouchScrollAnchor {
    /// Touch-safe viewport bounds for scroll endpoints. When XCUI omits the status bar
    /// on Dynamic Island / notched phones (`visible.minY < 44` on a full-height viewport),
    /// inset the top edge to 64 pt so drags never start or end behind system chrome.
    static func touchSafeRect(in visible: CGRect) -> CGRect? {
        guard VocelloUIRevealRequirement.valid(visible) else { return nil }
        let topInset: CGFloat = (visible.minY < 44 && visible.height >= 400)
            ? max(8, 64 - visible.minY)
            : 8
        let safe = CGRect(
            x: visible.minX + 4,
            y: visible.minY + topInset,
            width: visible.width - 8,
            height: visible.height - topInset - 8
        )
        return VocelloUIRevealRequirement.valid(safe) ? safe : nil
    }

    static func index(frames: [CGRect], visible: CGRect, desiredDelta: CGFloat) -> Int? {
        guard let safe = touchSafeRect(in: visible), desiredDelta.isFinite,
              desiredDelta != 0 else { return nil }
        // The anchor's size does not set the drag distance, so a nearly visible target
        // must not exclude otherwise safe large-text labels.
        let maximumHeight = max(120, (visible.height - 16) / 2)
        return frames.indices.filter { index in
            let frame = frames[index]
            return VocelloUIRevealRequirement.valid(frame) && safe.contains(frame)
                && frame.width >= 44 && frame.height >= 12 && frame.height <= maximumHeight
        }.sorted { lhs, rhs in
            // Stay away from system-edge overlays. XCUI can omit the status bar
            // while reporting a partially clipped heading as hittable; preferring
            // the largest label then repeats a gesture that never moves content.
            let lhsDistance = abs(frames[lhs].midY - safe.midY)
            let rhsDistance = abs(frames[rhs].midY - safe.midY)
            if lhsDistance != rhsDistance { return lhsDistance < rhsDistance }
            if frames[lhs].height != frames[rhs].height { return frames[lhs].height > frames[rhs].height }
            return lhs < rhs
        }.first
    }

    /// Fallback for oversized AX-XXXL paragraphs whose bottom extends past the dock
    /// while their center `(midX, midY)` sits safely inside the scrollable viewport.
    /// `press(forDuration:thenDragTo:)` touches the center, so a center-safe paragraph
    /// clears both the top system edge and the tab dock.
    static func centerSafeIndex(frames: [CGRect], visible: CGRect, desiredDelta: CGFloat) -> Int? {
        guard let safe = touchSafeRect(in: visible), desiredDelta.isFinite,
              desiredDelta != 0 else { return nil }
        let interior = safe.height > 48 ? safe.insetBy(dx: 0, dy: 16) : safe
        return frames.indices.filter { index in
            let frame = frames[index]
            return VocelloUIRevealRequirement.valid(frame)
                && frame.width >= 44 && frame.height >= 12
                && interior.contains(CGPoint(x: frame.midX, y: frame.midY))
        }.sorted { lhs, rhs in
            let lhsDistance = abs(frames[lhs].midY - safe.midY)
            let rhsDistance = abs(frames[rhs].midY - safe.midY)
            if lhsDistance != rhsDistance { return lhsDistance < rhsDistance }
            if frames[lhs].height != frames[rhs].height { return frames[lhs].height > frames[rhs].height }
            return lhs < rhs
        }.first
    }

    /// Picks a tall (`>= 80 pt`) text element for direct `swipeUp`/`swipeDown` fallback
    /// when its swipe start point (`0.75` for `swipeUp`, `0.25` for `swipeDown`) sits
    /// inside `touchSafeRect` (never starting on the dock or inside top system chrome).
    /// Prefers fully contained text first, then elements whose full `[0.25, 0.75]` span
    /// clears `touchSafeRect`, while still admitting viewport-spanning Pseudo-AX-XXXL
    /// paragraphs whose height exceeds `touchSafeRect.height`.
    static func tallSwipeIndex(frames: [CGRect], visible: CGRect, desiredDelta: CGFloat) -> Int? {
        guard let safe = touchSafeRect(in: visible), desiredDelta.isFinite,
              desiredDelta != 0 else { return nil }
        return frames.indices.filter { index in
            let frame = frames[index]
            guard VocelloUIRevealRequirement.valid(frame),
                  frame.width >= 44, frame.height >= 80 else { return false }
            let startY = desiredDelta < 0
                ? frame.minY + frame.height * 0.75
                : frame.minY + frame.height * 0.25
            return safe.contains(CGPoint(x: frame.midX, y: startY))
        }.sorted { lhs, rhs in
            let lhsContained = safe.contains(frames[lhs])
            let rhsContained = safe.contains(frames[rhs])
            if lhsContained != rhsContained { return lhsContained }
            let lhsSpan = safe.contains(CGPoint(x: frames[lhs].midX, y: frames[lhs].minY + frames[lhs].height * 0.25))
                && safe.contains(CGPoint(x: frames[lhs].midX, y: frames[lhs].minY + frames[lhs].height * 0.75))
            let rhsSpan = safe.contains(CGPoint(x: frames[rhs].midX, y: frames[rhs].minY + frames[rhs].height * 0.25))
                && safe.contains(CGPoint(x: frames[rhs].midX, y: frames[rhs].minY + frames[rhs].height * 0.75))
            if lhsSpan != rhsSpan { return lhsSpan }
            let lhsDistance = abs(frames[lhs].midY - safe.midY)
            let rhsDistance = abs(frames[rhs].midY - safe.midY)
            if lhsDistance != rhsDistance { return lhsDistance < rhsDistance }
            if frames[lhs].height != frames[rhs].height { return frames[lhs].height > frames[rhs].height }
            return lhs < rhs
        }.first
    }
}

/// Each restoration dimension must be observed, not inferred from process exit.
struct VocelloUIPurchaseRestoration: Codable {
    enum Outcome: String, Codable {
        case restored, notRequired, skippedBackground, baselineMissing, failed

        var satisfied: Bool { self == .restored || self == .notRequired }
    }
    var transactionsCleared = false
    var tab: Outcome = .notRequired
    var historyFilter: Outcome = .notRequired
    /// Studio mode, Design brief and script the exports scenario changed for its own take.
    var studio: Outcome = .notRequired
    var appStopped = false

    var complete: Bool {
        transactionsCleared && tab.satisfied && historyFilter.satisfied && studio.satisfied && appStopped
    }
}
