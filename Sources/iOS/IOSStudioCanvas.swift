import SwiftUI
import QwenVoiceCore
import VocelloiOSPolicies

private enum IOSStudioCanvasLayout {
    static let tabDockReservation: CGFloat = 97
    // The existing reservation already leaves a small visible gap below the CTA.
    // Add only the remainder to match the 10-point selector-to-CTA spacing.
    static let tabDockClearance: CGFloat = 7
    static let compactDockAreaHeight: CGFloat = 64
    static let completeDockAreaHeight: CGFloat = 135
    static let cadenceNoticeExtraHeight: CGFloat = 58
    /// Extra dock height when the completed card carries the "Save as voice" button (Voice Design),
    /// matching the card's added button row so the dock expands instead of overlapping the chips.
    static let saveAsVoiceExtraHeight: CGFloat = 52
    static let dockBottomPadding: CGFloat = 8
}

struct IOSStudioSetupPrompt {
    let message: String
    let symbol: String
    let action: (@MainActor () -> Void)?

    init(
        message: String,
        symbol: String = "sparkles",
        action: (@MainActor () -> Void)? = nil
    ) {
        self.message = message
        self.symbol = symbol
        self.action = action
    }
}

/// Unified Studio surface from design_references/Vocello iOS/studio.jsx.
/// Lays out (top → bottom): composer pad, setup-chip row, dock area with
/// idle / generating / complete states. The composer metadata indicates
/// automatic long-form routing; the dock area carries the Generate CTA,
/// the generating waveform, or the inline player depending on
/// `genState`.
///
/// Per-mode views provide the setup-chip row content via the
/// `setupChips` view builder and own the actual generation logic
/// through the closures. The canvas is stateless from a generation
/// point of view; it just renders the current `genState`.
struct IOSStudioCanvas<SetupChips: View>: View {
    let mode: GenerationMode
    @Binding var script: String
    let placeholder: String
    let modeMetaLabel: String
    let tint: Color
    let genState: IOSStudioGenState
    let errorMessage: String?
    /// Foreground-exit notice (PA-15): what leaving the app stopped. Shown in
    /// the idle dock until dismissed or a new attempt starts.
    let backgroundNotice: String?
    /// Actionable setup guidance shown above the chips when a mode prerequisite
    /// (voice brief, cloning permission, reference clip) still needs input.
    let setupPrompt: IOSStudioSetupPrompt?
    let canGenerate: Bool
    let modelInstalled: Bool
    let modelDisplayName: String
    /// RF-59: the install button reads "Update" for an earlier Vocello's model.
    let modelNeedsUpdate: Bool
    let selectedLanguage: Qwen3SupportedLanguage
    let setupChips: SetupChips
    let onGenerate: @MainActor () -> Void
    let onCancel: @MainActor () -> Void
    let onInstallModel: @MainActor () -> Void
    let onPlayerDismiss: @MainActor () -> Void
    let onPlayerExpand: (@MainActor () -> Void)?
    /// When provided (Voice Design), the completed player card shows a "Save as voice" button.
    let onSaveAsVoice: (@MainActor () -> Void)?
    let onErrorDismiss: (@MainActor () -> Void)?
    let onBackgroundNoticeDismiss: (@MainActor () -> Void)?
    // Batch generation was removed from iOS (2026-07-02): the affordance was dead UI —
    // `onBatch` was nil at every call site because the native in-process engine doesn't
    // support batch (Jetsam risk). macOS batch is unaffected. If it returns, it must be
    // a sequential streaming implementation validated on device.

    init(
        mode: GenerationMode,
        script: Binding<String>,
        placeholder: String,
        modeMetaLabel: String,
        tint: Color,
        genState: IOSStudioGenState,
        errorMessage: String? = nil,
        backgroundNotice: String? = nil,
        setupPrompt: IOSStudioSetupPrompt? = nil,
        canGenerate: Bool,
        modelInstalled: Bool,
        modelDisplayName: String,
        modelNeedsUpdate: Bool = false,
        selectedLanguage: Qwen3SupportedLanguage = .auto,
        @ViewBuilder setupChips: () -> SetupChips,
        onGenerate: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void,
        onInstallModel: @escaping @MainActor () -> Void,
        onPlayerDismiss: @escaping @MainActor () -> Void,
        onPlayerExpand: (@MainActor () -> Void)? = nil,
        onSaveAsVoice: (@MainActor () -> Void)? = nil,
        onErrorDismiss: (@MainActor () -> Void)? = nil,
        onBackgroundNoticeDismiss: (@MainActor () -> Void)? = nil
    ) {
        self.mode = mode
        self._script = script
        self.placeholder = placeholder
        self.modeMetaLabel = modeMetaLabel
        self.tint = tint
        self.genState = genState
        self.errorMessage = errorMessage
        self.backgroundNotice = backgroundNotice
        self.setupPrompt = setupPrompt
        self.canGenerate = canGenerate
        self.modelInstalled = modelInstalled
        self.modelDisplayName = modelDisplayName
        self.modelNeedsUpdate = modelNeedsUpdate
        self.selectedLanguage = selectedLanguage
        self.setupChips = setupChips()
        self.onGenerate = onGenerate
        self.onCancel = onCancel
        self.onInstallModel = onInstallModel
        self.onPlayerDismiss = onPlayerDismiss
        self.onPlayerExpand = onPlayerExpand
        self.onSaveAsVoice = onSaveAsVoice
        self.onErrorDismiss = onErrorDismiss
        self.onBackgroundNoticeDismiss = onBackgroundNoticeDismiss
    }

    // Plain @State (NOT @FocusState): this drives `IOSFlexibleTextEditor`'s
    // UIKit first-responder binding directly, set by the text view's
    // begin/end-editing delegate callbacks. A @FocusState here would never
    // hold its value (it isn't attached to any SwiftUI view via `.focused(...)`),
    // so it reverted to false after a tap and the editor's updateUIView then
    // immediately called resignFirstResponder — the keyboard never stayed up.
    // The sibling composers in IOSGenerationModeViews use the same @State pattern.
    @State private var isScriptFocused = false
    // Honor Reduce Motion for the generating waveform (.claude/rules/native.md iOS UI conventions);
    // injected at RootView. When on, the dock waveform renders frozen.
    @Environment(\.iosReduceMotionEnabled) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // B.3 closed (2026-05-21): composer is now `flex: 1` per the
        // design's `.vc-composer-pad`. The R5 / Phase 2 attempts kept
        // failing because SwiftUI's stock `TextEditor` doesn't
        // negotiate with `.frame(maxHeight: .infinity)` cleanly. The
        // fix that finally worked: a thin UIViewRepresentable<UITextView>
        // (`IOSFlexibleTextEditor` in `Sources/iOS/Studio/`) whose
        // `intrinsicContentSize.height` is `UIView.noIntrinsicMetric`.
        // With that out of the way, composerPad asks for the canvas's
        // leftover height via `.layoutPriority(1)` + maxHeight infinity;
        // chips + dock keep their natural sizes and pin against the
        // bottom safe-area inset chain owned by RootView (Phase 2).
        VocelloStudioLayout {
            if dynamicTypeSize.isAccessibilitySize {
                IOSScrollView(bottomFadeHeight: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        composerPad
                        if let setupPrompt, showsSetupPrompt {
                            setupMessageRow(setupPrompt)
                                .padding(.bottom, 8)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                composerPad
            }
        } setup: {
            VStack(alignment: .leading, spacing: 8) {
                if !dynamicTypeSize.isAccessibilitySize,
                   let setupPrompt,
                   showsSetupPrompt {
                    setupMessageRow(setupPrompt)
                }
                setupRow
            }
                // Lock voice/delivery/language changes while a take is generating
                // (the in-flight request already captured its config; mutating mid-
                // generation is confusing). Re-enabled at .complete for the next take.
                .disabled(isGenerationActive)
                .opacity(isGenerationActive ? 0.5 : 1)
                .iosAppAnimation(Theme.Motion.stateChange, value: isGenerationActive)
        } dock: {
            dockArea
                .padding(.horizontal, 16)
                .padding(.bottom, IOSStudioCanvasLayout.dockBottomPadding)
                .frame(
                    minHeight: dockAreaHeight,
                    maxHeight: usesFlexibleDockHeight ? nil : dockAreaHeight,
                    alignment: .bottom
                )
        }
        // Bottom clearance: NavigationStack inside RootView doesn't
        // propagate the bottom chrome's safeAreaInset reservation to
        // the canvas cleanly. The React reference reserves 97 pt for
        // the tab dock; Studio's CTA / inline player then bottom-align
        // above that reservation, with a separate gap before the tab dock.
        .padding(
            .bottom,
            (dynamicTypeSize.isAccessibilitySize
                ? 132
                : IOSStudioCanvasLayout.tabDockReservation)
                + IOSStudioCanvasLayout.tabDockClearance
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Keep the composer layout fixed: the keyboard OVERLAYS the bottom
        // (chips + Generate + tab dock stay put, covered) instead of reflowing
        // the whole canvas up into a cramped strip. The composer is the top,
        // flex element so the text you're typing stays visible above the keyboard.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .iosAppAnimation(Theme.Motion.stateChange, value: genState)
    }

    /// A take is actively generating (request in flight or live-streaming).
    /// `.complete` is excluded — reviewing a finished take, the user may retune
    /// the chips for the next generation.
    private var isGenerationActive: Bool {
        switch genState {
        case .generating, .live: return true
        case .idle, .complete: return false
        }
    }

    private var showsSetupPrompt: Bool {
        genState == .idle
            && errorMessage == nil
            && backgroundNotice == nil
            && modelInstalled
    }

    private var usesFlexibleDockHeight: Bool {
        genState == .idle || dynamicTypeSize.isAccessibilitySize
    }

    private var dockAreaHeight: CGFloat {
        switch genState {
        case .complete(let item):
            // Grow to fit the "Save as voice" button (Voice Design) so the dock expands + pushes the
            // chips up, instead of the taller card overflowing upward over them.
            return IOSStudioCanvasLayout.completeDockAreaHeight
                + (onSaveAsVoice != nil ? IOSStudioCanvasLayout.saveAsVoiceExtraHeight : 0)
                + (item.cadenceNotice != nil ? cadenceNoticeExtraHeight : 0)
        case .live:
            // Base height (no save button while streaming) so the live→complete morph stays smooth.
            return IOSStudioCanvasLayout.completeDockAreaHeight
        default:
            return IOSStudioCanvasLayout.compactDockAreaHeight
        }
    }

    private var cadenceNoticeExtraHeight: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 112 : IOSStudioCanvasLayout.cadenceNoticeExtraHeight
    }

    // MARK: - Composer pad

    // R2 (2026-05-21): composer rewritten to match
    // `design_references/Vocello iOS/app.css` `.vc-composer-pad` +
    // `.vc-script`:
    //
    //   .vc-composer-pad { flex: 1; padding: 4px 20px 0; min-height: 0 }
    //   .vc-script       { background: transparent; border: none;
    //                      font: 500 22px/30px var(--font-display);
    //                      letter-spacing: -0.01em; padding: 8px 0 }
    //   .vc-script-meta  { font: 500 12px/14px; color: var(--fg-2);
    //                      letter-spacing: 0.02em }
    //
    // No card background, no border. The composer fills available
    // vertical space (canvas body removed its trailing Spacer for
    // exactly this reason). The meta row sits flush below the editor
    // with the mode label on the left and the counter on the right.
    private var composerPad: some View {
        // One measure of the script per render, for both long-form indicators.
        let limitState = IOSGenerationTextLimitPolicy.state(
            for: script,
            mode: mode,
            language: selectedLanguage
        )
        let textEditor = IOSFlexibleTextEditor(
            text: $script,
            font: UIFontMetrics(forTextStyle: .title2).scaledFont(
                for: UIFont.systemFont(ofSize: 22, weight: .medium)
            ),
            textColor: Theme.Text.primaryUIColor,
            tintColor: UIColor(tint),
            isFocused: Binding(
                get: { isScriptFocused },
                set: { isScriptFocused = $0 }
            )
        )
        .accessibilityIdentifier("textInput_textEditor")

        return VStack(alignment: .leading, spacing: 0) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    // Size the AX composer to the full unwrapped placeholder or script so the
                    // whole visible placeholder focuses the editor and the outer IOSScrollView
                    // handles vertical scrolling without a 200 pt nested-scroll trap.
                    ZStack(alignment: .topLeading) {
                        if script.isEmpty {
                            Text(placeholder)
                                .font(.title2.weight(.medium))
                                .tracking(-0.22)
                                .foregroundStyle(Theme.Text.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 8)
                                .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
                                .allowsHitTesting(false)
                        } else {
                            Text(script + "\n")
                                .font(.title2.weight(.medium))
                                .tracking(-0.22)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
                                .opacity(0)
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay {
                        textEditor
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                } else {
                    ZStack(alignment: .topLeading) {
                        if script.isEmpty {
                            Text(placeholder)
                                .font(.title2.weight(.medium))
                                .tracking(-0.22)            // letter-spacing -0.01em ≈ -0.22pt at 22pt
                                .foregroundStyle(Theme.Text.tertiary)
                                .padding(.top, 8)
                                .allowsHitTesting(false)
                        }
                        textEditor
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .onChange(of: script) { _, newValue in
                let clamped = IOSGenerationTextLimitPolicy.clamped(newValue, mode: mode)
                if newValue != clamped {
                    script = clamped
                }
            }

            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        modeMetaText
                        HStack {
                            clearScriptButton
                            Spacer()
                            longFormIndicator(limitState)
                        }
                    }
                } else {
                    HStack {
                        modeMetaText
                        Spacer()
                        clearScriptButton
                        longFormIndicator(limitState)
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 10)

            koreanLongFormCaution(limitState)
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : .infinity)
    }

    private var modeMetaText: some View {
        Text(modeMetaLabel)
            .font(.caption.weight(.medium))
            .tracking(0.24)
            .foregroundStyle(Theme.Text.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("textInput_modeMetaLabel")
    }

    @ViewBuilder
    private var clearScriptButton: some View {
        if !script.isEmpty {
            Button {
                script = ""
                isScriptFocused = false
            } label: {
                Text(IOSInterfaceText.clearScript)
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.Text.secondary)
            .accessibilityLabel(IOSInterfaceText.clearScript)
            .accessibilityIdentifier(IOSAccessibilityIdentifier.TextInput.clearButton)
        }
    }

    @ViewBuilder
    private func longFormIndicator(_ limitState: IOSGenerationTextLimitPolicy.State) -> some View {
        if limitState.routesToLongForm {
            Label(IOSInterfaceText.longForm, systemImage: "text.alignleft")
                .font(.caption.weight(.medium))
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityHint(IOSAppLanguage.shared.presentation.longFormGuidance)
                .accessibilityIdentifier("textInput_longFormIndicator")
        }
    }

    /// Shown before a Korean long-form project starts (RF-60), and hidden
    /// while a take runs: those projects stop at a failed segment far more
    /// often than any other language.
    @ViewBuilder
    private func koreanLongFormCaution(_ limitState: IOSGenerationTextLimitPolicy.State) -> some View {
        if limitState.warnsKoreanLongForm, !isGenerationActive {
            Label {
                Text(IOSAppLanguage.shared.presentation.longFormKoreanCaution)
                    .foregroundStyle(Theme.Text.secondary)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 10)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("textInput_koreanLongFormCaution")
        }
    }

    // MARK: - Setup row

    @ViewBuilder
    private func setupMessageRow(_ prompt: IOSStudioSetupPrompt) -> some View {
        let content = HStack(spacing: 10) {
            Image(systemName: prompt.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background {
                    Circle().fill(tint.opacity(0.14))
                }
                .accessibilityHidden(true)

            Text(prompt.message)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.Text.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if prompt.action != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: Theme.HitTarget.minimum, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.accentSurface(tint))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.accentStroke(tint), lineWidth: Theme.Stroke.hairline)
        }
        .padding(.horizontal, 16)

        if let action = prompt.action {
            Button {
                IOSHaptics.selection()
                action()
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("textInput_setupAction")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("textInput_setupNotice")
        }
    }

    private var setupRow: some View {
        // Equal-width selector pills that fill the row. The same horizontal
        // padding (16) as the dock area means the 2-or-3 pills together span
        // exactly the Generate button's width below.
        HStack(alignment: .center, spacing: 8) {
            setupChips
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    // MARK: - Dock area

    @ViewBuilder
    private var dockArea: some View {
        // The player card is a TOP-LEVEL `if let` (not a `switch` branch) so it keeps one
        // stable view identity while `playerPhase` stays non-nil — i.e. the `.live → .complete`
        // change morphs the card's content in place instead of running the card's transition
        // (slide out / slide in). The transition fires only on the true entrance
        // (generating → card) and exit (card → idle).
        if let phase = genState.playerPhase {
            IOSStudioPlayerCard(
                phase: phase,
                tint: tint,
                onDismiss: onPlayerDismiss,
                onCancel: onCancel,
                onRetry: onGenerate,
                onExpand: onPlayerExpand,
                onSaveAsVoice: onSaveAsVoice
            )
            .id("studioPlayerCard")
        } else {
            switch genState {
            case .idle where errorMessage != nil:
                errorBar
            case .idle where backgroundNotice != nil:
                backgroundNoticeBar
            case .idle where !modelInstalled:
                installCTA
            case .idle:
                generateCTA
            default:
                generatingBar   // .generating (player states handled above)
            }
        }
    }

    private var installCTA: some View {
        IOSPrimaryCTAButton(
            title: modelNeedsUpdate
                ? IOSInterfaceText.updateModel(modelDisplayName)
                : IOSInterfaceText.installModel(modelDisplayName),
            symbol: modelNeedsUpdate ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.down.circle.fill",
            tint: tint,
            isEnabled: true,
            action: onInstallModel
        )
        .accessibilityIdentifier("textInput_installModelButton")
    }

    private var errorBar: some View {
        Button {
            if canGenerate {
                IOSHaptics.impact(.medium)
                onGenerate()
            } else {
                IOSHaptics.selection()
                onErrorDismiss?()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background {
                        Circle().fill(tint.opacity(0.14))
                    }
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(IOSAppLanguage.shared.presentation.status(.generationFailed))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.Text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(errorMessage ?? IOSInterfaceText.tryAgain)
                        .font(.caption)
                        .foregroundStyle(Theme.Text.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: canGenerate ? "arrow.clockwise" : "xmark")
                    .font(.system(size: canGenerate ? 15 : 13, weight: .semibold))
                    .foregroundStyle(canGenerate ? Theme.Text.primary : Theme.Text.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.white.opacity(0.04))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(tint.opacity(0.30), lineWidth: 0.7)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(canGenerate ? IOSInterfaceText.tryAgain : IOSInterfaceText.dismiss)
        .accessibilityIdentifier("textInput_generationError")
    }

    /// Tapping acknowledges the notice and restores the Generate action; a
    /// stopped long-form project is resumed from its setup chip.
    private var backgroundNoticeBar: some View {
        Button {
            onBackgroundNoticeDismiss?()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background {
                        Circle().fill(tint.opacity(0.14))
                    }
                    .accessibilityHidden(true)

                Text(verbatim: backgroundNotice ?? "")
                    .font(.caption)
                    .foregroundStyle(Theme.Text.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.Text.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 56)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.white.opacity(0.04))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(tint.opacity(0.30), lineWidth: 0.7)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(IOSInterfaceText.dismiss)
        .accessibilityIdentifier("textInput_backgroundNotice")
    }

    private var generateCTA: some View {
        IOSPrimaryCTAButton(
            title: IOSInterfaceText.generate,
            symbol: "sparkles",
            tint: tint,
            isEnabled: canGenerate,
            action: {
                IOSHaptics.impact(.medium)
                onGenerate()
            }
        )
        .accessibilityIdentifier("textInput_generateButton")
    }

    private var generatingBar: some View {
        HStack(spacing: 10) {
            IOSWaveformBars(
                seed: 42,
                barCount: 28,
                tint: tint,
                progress: 1.0,
                isAnimating: true
            )
            .frame(height: 32)

            VStack(alignment: .trailing, spacing: 2) {
                Text(IOSInterfaceText.generating)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Text.primary)
                Text(generatingSubline)
                    .font(.caption2)
                    .foregroundStyle(Theme.Text.secondary)
            }

            Button {
                onCancel()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.Text.primary)
                    .frame(width: 44, height: 44)
                    .background {
                        Circle().fill(Theme.Surface.glassSurfaceMuted.opacity(0.7))
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(IOSInterfaceText.stopGenerating)
            .accessibilityIdentifier("textInput_cancelButton")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: 56)
        .background {
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.04))
        }
        .overlay {
            Capsule(style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
        }
    }

    private var generatingSubline: String {
        switch mode {
        case .custom: return IOSInterfaceText.renderingAudio
        case .design: return IOSInterfaceText.designingVoice
        case .clone: return IOSInterfaceText.cloningVoice
        }
    }
}

// MARK: - Generation state

enum IOSStudioGenState: Equatable {
    case idle
    case generating
    /// Live streaming preview is audible while generation is still in flight —
    /// the dock shows a player card (progressing waveform + play/pause + cancel)
    /// that seamlessly becomes the `.complete` card when generation finishes.
    case live(IOSStudioLivePreviewItem)
    case complete(IOSStudioInlinePlayerItem)

    /// Maps the two player-bearing states to the unified card's phase. `nil` for
    /// idle/generating. Used by the dock to render ONE `IOSStudioPlayerCard` for both
    /// `.live` and `.complete` (stable view identity ⇒ the transition morphs in place).
    var playerPhase: IOSStudioPlayerCard.Phase? {
        switch self {
        case .live(let item): return .live(item)
        case .complete(let item): return .complete(item)
        case .idle, .generating: return nil
        }
    }
}

// MARK: - iOS presentation of the shared Studio payloads (StudioGenerationItems.swift)

extension IOSStudioInlinePlayerItem {
    @MainActor var playerSheetItem: IOSPlayerSheetItem {
        IOSPlayerSheetItem(
            audioURL: audioURL,
            transcript: transcript,
            voiceName: voiceName,
            modeLabel: modeLabel,
            modeTint: Theme.Brand.modeColor(mode),
            subtitle: IOSInterfaceText.justNow,
            avatarSeed: voiceName,
            avatarInitials: voiceName,
            waveformSeed: waveformSeed,
            exportProvenance: IOSExportProvenance(generationMode: mode.rawValue)
        )
    }
}

extension IOSStudioCadenceNotice {
    @MainActor var title: String { IOSInterfaceText.unusualPacing }
    @MainActor var message: String { IOSInterfaceText.reviewTake }
}
