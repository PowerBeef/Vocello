import SwiftUI
import QwenVoiceCore

// Bottom-sheet bundle from design_references/Vocello iOS/sheets.jsx. Each
// sheet wraps `IOSBottomSheet` (the shared chrome) and presents a focused
// picker / confirmation surface. Sheets are independent — call sites
// present them via `.sheet(isPresented:)` and bind the relevant state.

// MARK: - Emotion preset palette

/// Shared dot-color palette for `EmotionPreset`s, matching `tokens.css`
/// `--emotion-{name}`. Used by `IOSDeliveryPickerSheet` for per-cell
/// dots AND by the Studio's delivery setup chip so the chip's avatar
/// reflects the currently-selected preset's color identity.
enum IOSEmotionPresetPalette {
    static func dotColor(forID id: String?) -> Color {
        switch id {
        case "happy":     return Color(red: 0.95, green: 0.78, blue: 0.30)  // #F2C74D
        case "sad":       return Color(red: 0.55, green: 0.62, blue: 0.78)  // #8C9EC7
        case "angry":     return Color(red: 0.78, green: 0.32, blue: 0.20)  // #C75233
        case "fearful":   return Color(red: 0.62, green: 0.50, blue: 0.78)  // #9E80C7
        case "surprised": return Color(red: 0.38, green: 0.72, blue: 0.72)  // #61B8B8
        case "whisper":   return Color(red: 0.62, green: 0.62, blue: 0.66)  // #9E9EA8
        case "calm":      return Color(red: 0.62, green: 0.74, blue: 0.62)  // #9EBD9E
        default:          return .white.opacity(0.55)                       // neutral / unknown
        }
    }
}

// MARK: - Delivery picker

/// Preset grid (2 columns over `EmotionPreset.all`), plus an in-sheet custom-tone
/// editor surfaced by "Use a custom tone instead". Drives a
/// `DeliveryInputState`-shaped binding (selected preset id + custom text).
struct IOSDeliveryPickerSheet: View {
    @Binding var selectedPresetID: String
    @Binding var intensity: EmotionIntensity
    @Binding var customText: String
    let contentLanguage: Qwen3SupportedLanguage
    let tint: Color
    /// Optional escape hatch: when set, a small "Use custom tone…" link sits
    /// below the intensity row. Tapping it switches the sheet to the custom-tone
    /// editor without closing the panel.
    var onUseCustomTone: (() -> Void)?
    var onDismiss: (() -> Void)?
    var presentation: IOSBottomSheetPresentationStyle = .system

    // Local source of truth for the sheet's own UI. This sheet is presented as a
    // stored `AnyView` via `appModel.presentBottomPanel`, and the host
    // (`RootView.bottomPanelOverlay`) only rebuilds that AnyView when RootView
    // itself re-renders — which it does NOT on a draft change (it observes
    // `bottomPanelItem`, not `customVoiceDraft`). So writing only through the
    // `@Binding`s left the open sheet frozen: the checkmark didn't move and the
    // Intensity row never appeared even though the model updated. Driving the UI
    // off local `@State` (and writing through to the bindings) keeps the sheet
    // reactive regardless of the host's observation path. Only the sheet's own
    // taps mutate the selection while it's open, so local state can't drift.
    @State private var localPresetID: String
    @State private var localIntensity: EmotionIntensity

    /// Tracks whether the sheet is currently showing the custom-tone editor.
    /// Toggling back to the preset grid is allowed via the editor's back button.
    @State private var isCustomToneEditorVisible = false

    @Environment(\.dismiss) private var dismiss

    init(
        selectedPresetID: Binding<String>,
        intensity: Binding<EmotionIntensity>,
        customText: Binding<String>,
        contentLanguage: Qwen3SupportedLanguage,
        tint: Color,
        onUseCustomTone: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        presentation: IOSBottomSheetPresentationStyle = .system
    ) {
        self._selectedPresetID = selectedPresetID
        self._intensity = intensity
        self._customText = customText
        self.contentLanguage = contentLanguage
        self.tint = tint
        self.onUseCustomTone = onUseCustomTone
        self.onDismiss = onDismiss
        self.presentation = presentation
        self._localPresetID = State(initialValue: selectedPresetID.wrappedValue)
        self._localIntensity = State(initialValue: intensity.wrappedValue)
    }

    private var columns: [GridItem] {
        // 2-column grid per design_references/Vocello iOS/sheets.jsx
        // DeliverySheet ("gridTemplateColumns: 'repeat(2, 1fr)'"). Each
        // cell is wide enough to carry name + description text.
        Array(repeating: GridItem(.flexible(), spacing: 10), count: 2)
    }

    private var intensityDisabled: Bool {
        localPresetID == "neutral"
    }

    var body: some View {
        IOSBottomSheetSurface(
            title: isCustomToneEditorVisible ? IOSInterfaceText.customTone : IOSInterfaceText.delivery,
            tint: tint,
            presentation: presentation,
            onDismiss: onDismiss,
            headerLeading: {
                if isCustomToneEditorVisible {
                    Button {
                        IOSAccessibleAnimation.perform(Theme.Motion.stateChange) {
                            isCustomToneEditorVisible = false
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Theme.Text.primary)
                            .frame(width: 40, height: 40)
                            .background {
                                Circle()
                                    .fill(Color.white.opacity(0.06))
                            }
                            // The circle is 40; what it catches is 44. A drawn size
                            // and a touch target are separate decisions and this
                            // control had only made the first one.
                            .frame(width: Theme.HitTarget.minimum, height: Theme.HitTarget.minimum)
                            .contentShape(Circle())
                            .overlay {
                                Circle()
                                    .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(IOSInterfaceText.back)
                    .accessibilityIdentifier("deliveryPickerSheet_customTone_back")
                }
            },
            headerTrailing: {
                Button {
                    closeSheet()
                } label: {
                    Text(IOSInterfaceText.confirm)
                        .iosScaledFont(size: 17, weight: .semibold, relativeTo: .headline)
                        .foregroundStyle(Theme.Text.primary)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 40)
                        .background {
                            Capsule(style: .continuous)
                                .fill(tint.opacity(0.18))
                        }
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(tint.opacity(0.35), lineWidth: 0.8)
                        }
                        // A12-07: a 40 pt capsule that catches 44.
                        .frame(minHeight: Theme.HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("deliveryPicker_confirm")
            }
        ) {
            if isCustomToneEditorVisible {
                customToneEditorBody
            } else {
                presetPickerBody
            }
        }
    }

    private var presetPickerBody: some View {
        IOSScrollView(bottomFadeHeight: 0) {
            VStack(alignment: .leading, spacing: 18) {
                // The measured split (DP-12): distinct deliveries listeners
                // actually identify, then directional hints framed honestly.
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader(IOSInterfaceText.distinctDeliveries)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(EmotionPreset.all.filter { !$0.isDirectionalHint }) { preset in
                            cell(for: preset)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader(IOSInterfaceText.directionalHints)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(EmotionPreset.all.filter(\.isDirectionalHint)) { preset in
                            cell(for: preset)
                        }
                    }

                    Text(StudioPromptContent.directionalHintAdvisory(in: contentLanguage))
                        .iosScaledFont(size: 12, relativeTo: .caption)
                        .foregroundStyle(Theme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("deliveryPickerSheet_hintAdvisory")
                }

                // Intensity row retired 2026-08-02. DP-3 measured `strong` at
                // nearly double the recognisability of `normal` and showed the
                // two tiers are not separable from each other, so every preset
                // now ships its strong copy and there is nothing to choose.
                // `intensityButton` and its identifiers are kept for the delivery
                // matrix harness and for restoring the row if that changes.

                if let onUseCustomTone {
                    Button {
                        onUseCustomTone()
                        IOSAccessibleAnimation.perform(Theme.Motion.stateChange) {
                            isCustomToneEditorVisible = true
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "slider.horizontal.3")
                                .iosScaledFont(size: 13, weight: .semibold, relativeTo: .subheadline)
                            Text(IOSInterfaceText.useCustomTone)
                                .font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(tint)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background {
                            Capsule(style: .continuous)
                                .fill(Theme.accentWash(tint).opacity(0.6))
                        }
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(tint.opacity(0.30), lineWidth: 0.9)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("deliveryPickerSheet_customTone")
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
    }

    private var customToneEditorBody: some View {
        IOSScrollView(bottomFadeHeight: 0) {
            VStack(alignment: .leading, spacing: 16) {
                composedInstructionEditor

                if DeliveryInstructionAdvisor.hasDurationDirective(customText) {
                    durationDirectiveAdvisory
                }

                customToneGuidance

                customToneExamples

                HStack {
                    Spacer(minLength: 0)
                    customToneCounter
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .onChange(of: customText) { _, newValue in
            let limit = IOSGenerationTextLimitPolicy.deliveryInstructionLimit
            if newValue.count > limit {
                customText = String(newValue.prefix(limit))
            }
        }
        .onAppear {
            placeholderExampleIndex = Int.random(in: 0..<placeholderExamples.count)
        }
    }

    // MARK: - Custom tone guidance

    private let placeholderExamples: [String] = [
        IOSInterfaceText.tonePlaceholderCalm,
        IOSInterfaceText.tonePlaceholderNews,
        IOSInterfaceText.tonePlaceholderWhisper,
        IOSInterfaceText.tonePlaceholderGentle,
    ]

    @State private var placeholderExampleIndex = 0


    private var customToneGuidance: some View {
        Text(IOSInterfaceText.toneGuidance)
            .iosScaledFont(size: 13, weight: .regular, relativeTo: .footnote)
            .foregroundStyle(Theme.Text.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var durationDirectiveAdvisory: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
            Text(IOSInterfaceText.timingAdvisory)
                .iosScaledFont(size: 13, weight: .medium, relativeTo: .footnote)
                .foregroundStyle(Theme.Text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("deliveryPickerSheet_customTone_durationAdvisory")
    }

    // MARK: - Composed instruction editor

    /// Compact editable field for the delivery instruction. Tapping it focuses
    /// the text view directly, so there is no separate disclosure or secondary
    /// editor. The field sits at the top of the sheet so the keyboard never
    /// covers it.
    private var composedInstructionEditor: some View {
        ZStack(alignment: .topLeading) {
            IOSDeliveryCustomTextEditor(
                text: $customText,
                tintColor: UIColor(tint)
            )

            if customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(placeholderExamples[placeholderExampleIndex])
                    .iosScaledFont(size: 15, weight: .medium, relativeTo: .body)
                    .foregroundStyle(Theme.Text.tertiary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: 120)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.accentWash(tint).opacity(0.22))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(tint.opacity(0.32), lineWidth: 0.8)
        }
        // The inner UITextView already carries the accessibility identifier;
        // don't apply it to the wrapper to avoid a duplicate StaticText element
        // that shadows the real text view in UI tests.
    }

    private let customToneExamplesList: [String] = [
        IOSInterfaceText.toneExampleCalm,
        IOSInterfaceText.toneExampleNews,
        IOSInterfaceText.toneExampleWhisper,
        IOSInterfaceText.toneExampleGentle,
    ]

    private var customToneExamples: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(IOSInterfaceText.examples)
                .iosScaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
                .foregroundStyle(Theme.Text.secondary)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(customToneExamplesList, id: \.self) { example in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .iosScaledFont(size: 13, weight: .bold, relativeTo: .footnote)
                            .foregroundStyle(tint)
                        Text(example)
                            .iosScaledFont(size: 13, weight: .medium, relativeTo: .footnote)
                            .foregroundStyle(Theme.Text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(12)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.accentWash(tint).opacity(0.18))
            }
        }
        .accessibilityIdentifier("deliveryPickerSheet_customTone_examples")
    }

    private var customToneCounter: some View {
        let limit = IOSGenerationTextLimitPolicy.deliveryInstructionLimit
        let remaining = limit - customText.count
        return Text("\(customText.count)/\(limit)")
            .iosScaledFont(size: 12, weight: .medium, monospacedDigit: true, relativeTo: .caption)
            .foregroundStyle(
                customText.count >= limit
                    ? tint
                    : remaining <= 50
                        ? .orange
                        : Theme.Text.tertiary
            )
            .accessibilityIdentifier("deliveryPickerSheet_customTone_charCount")
    }

    private func closeSheet() {
        onDismiss?()
        dismiss()
    }

    /// Multi-line custom-tone editor backed by a `UITextView` with
    /// scroll-bounce disabled and focus-driven tint chrome. Mirrors
    /// `IOSBriefTextEditor` used by the Voice Design brief sheet.
    private struct IOSDeliveryCustomTextEditor: UIViewRepresentable {
        @Binding var text: String
        var tintColor: UIColor

        func makeUIView(context: Context) -> UITextView {
            let view = UITextView()
            view.delegate = context.coordinator
            view.accessibilityIdentifier = "deliveryPickerSheet_customTone_editor"
            view.backgroundColor = .clear
            // Scales with Dynamic Type (PA-20, IOS-13), like the Studio script editor.
            view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 16, weight: .medium))
            view.adjustsFontForContentSizeCategory = true
            view.textColor = Theme.Text.primaryUIColor
            view.tintColor = tintColor
            view.isScrollEnabled = true
            view.bounces = false
            view.alwaysBounceVertical = false
            view.showsVerticalScrollIndicator = true
            view.textContainerInset = UIEdgeInsets(top: 18, left: 16, bottom: 8, right: 16)
            view.textContainer.lineFragmentPadding = 0
            view.autocapitalizationType = .sentences
            view.autocorrectionType = .default
            view.smartQuotesType = .yes
            view.smartDashesType = .yes
            return view
        }

        func updateUIView(_ view: UITextView, context: Context) {
            if view.text != text { view.text = text }
            if view.tintColor != tintColor { view.tintColor = tintColor }
        }

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: IOSDeliveryCustomTextEditor
            init(_ parent: IOSDeliveryCustomTextEditor) { self.parent = parent }

            func textViewDidChange(_ textView: UITextView) {
                if parent.text != textView.text { parent.text = textView.text }
            }
        }
    }

    /// Two-line description per delivery preset, lifted from
    /// `design_references/Vocello iOS/data.js` `deliveries[]`. Hand-wired
    /// here instead of as a `description` field on `EmotionPreset` to
    /// keep the iOSSupport model layer untouched.
    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .iosScaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
            .tracking(0.8)
            .foregroundStyle(Theme.Text.secondary)
    }

    /// Mode-tinted dot color per preset. Delegates to the shared
    /// `IOSEmotionPresetPalette` so the Studio's delivery chip can pick
    /// up the same color identity.
    private func dotColor(for preset: EmotionPreset) -> Color {
        IOSEmotionPresetPalette.dotColor(forID: preset.id)
    }

    /// Per-preset 2-column delivery cell.
    /// Per `design_references/Vocello iOS/sheets.jsx` lines 124-147 +
    /// `app.css`: borderless rounded square, colored dot + name on the
    /// first line, small description text below.
    private func cell(for preset: EmotionPreset) -> some View {
        let isSelected = preset.id == localPresetID
        let dot = dotColor(for: preset)
        return Button {
            localPresetID = preset.id      // drive the sheet UI instantly
            selectedPresetID = preset.id   // write through to the draft (chip + generation)
            // A new pick ships the preset's shipped tier (DP-8 strong anchor;
            // happy/angry ship normal per DP-22 branch (a), maintainer call
            // 2026-08-15) — same reset contract as macOS selectPreset, so a
            // tier from an older draft never leaks into a new pick.
            localIntensity = preset.shippedIntensity
            intensity = preset.shippedIntensity
            IOSHaptics.selection()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(dot)
                        .frame(width: 8, height: 8)
                    Text(StudioPromptContent.delivery(preset, in: contentLanguage).name)
                        .iosScaledFont(size: 14, weight: .semibold, relativeTo: .footnote)
                        .foregroundStyle(Theme.Text.primary)
                    Spacer(minLength: 0)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(dot)
                    }
                }

                Text(StudioPromptContent.delivery(preset, in: contentLanguage).detail)
                    .iosScaledFont(size: 12, weight: .regular, relativeTo: .caption)
                    .foregroundStyle(Theme.Text.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        isSelected
                            ? dot.opacity(0.14)
                            : Color.white.opacity(0.03)
                    )
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        isSelected ? dot.opacity(0.60) : Color.white.opacity(0.10),
                        lineWidth: 0.5
                    )
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("deliveryPickerPreset_\(preset.id)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func intensityButton(_ level: EmotionIntensity) -> some View {
        let isSelected = level == localIntensity
        return Button {
            localIntensity = level   // drive the sheet UI instantly
            intensity = level        // write through to the draft
            IOSHaptics.selection()
        } label: {
            Text(level == .normal ? IOSInterfaceText.normal : IOSInterfaceText.strong)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isSelected ? Theme.Text.primary : Theme.Text.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background {
                    Capsule(style: .continuous)
                        .fill(isSelected ? Theme.accentWash(tint) : Theme.Surface.glassSurfaceMuted.opacity(0.55))
                }
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(isSelected ? tint.opacity(0.32) : Color.white.opacity(0.10), lineWidth: 0.8)
                }
                // A12-07: the 36 pt capsule catches a 44 pt target.
                .frame(minHeight: Theme.HitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("deliveryPickerIntensity_\(level)")
        // VoiceOver must hear which tier is active (IUI-4 X7; matches the
        // preset cards above).
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Qwen language picker

struct IOSQwenLanguagePickerSheet: View {
    @Binding var selectedLanguage: Qwen3SupportedLanguage
    let tint: Color
    var includesAuto = true
    /// Detected prompt language to float to the top + badge as recommended (`nil`/`.auto` = none).
    var recommended: Qwen3SupportedLanguage? = nil
    var onDismiss: (() -> Void)?
    var presentation: IOSBottomSheetPresentationStyle = .system

    @Environment(\.dismiss) private var dismiss

    private var languages: [Qwen3SupportedLanguage] {
        includesAuto ? Qwen3SupportedLanguage.allCases : Qwen3SupportedLanguage.selectableCases
    }

    private func isRecommended(_ language: Qwen3SupportedLanguage) -> Bool {
        guard let recommended, recommended != .auto else { return false }
        return language == recommended
    }

    var body: some View {
        IOSBottomSheetSurface(
            title: IOSInterfaceText.language,
            tint: tint,
            presentation: presentation,
            onDismiss: onDismiss,
            headerTrailing: {
                Button {
                    closeSheet()
                } label: {
                    Text(IOSInterfaceText.confirm)
                        .iosScaledFont(size: 17, weight: .semibold, relativeTo: .headline)
                        .foregroundStyle(Theme.Text.primary)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 40)
                        .background {
                            Capsule(style: .continuous)
                                .fill(tint.opacity(0.18))
                        }
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(tint.opacity(0.35), lineWidth: 0.8)
                        }
                        // A12-07: a 40 pt capsule that catches 44.
                        .frame(minHeight: Theme.HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("languagePicker_confirm")
            }
        ) {
            // Sheet floats above the dock — no bottom fade needed.
            IOSScrollView(bottomFadeHeight: 0) {
                LazyVStack(alignment: .leading, spacing: 4) {
                    let recommendedLanguages = languages.filter(isRecommended)
                    let others = languages.filter { !isRecommended($0) }
                    if !recommendedLanguages.isEmpty {
                        sectionHeader(IOSInterfaceText.recommended)
                        ForEach(recommendedLanguages, id: \.self) { languageButton($0) }
                        sectionHeader(IOSInterfaceText.allLanguages)
                    }
                    ForEach(others, id: \.self) { languageButton($0) }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .iosScaledFont(size: 10, weight: .semibold, relativeTo: .caption2)
            .tracking(0.7)
            .foregroundStyle(Theme.Text.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    /// Leading badge mirroring the voice picker's avatar: a tinted circle with the language's
    /// 2-letter code (globe for Auto).
    @ViewBuilder
    private func leadingBadge(_ language: Qwen3SupportedLanguage) -> some View {
        ZStack {
            Circle().fill(tint.opacity(0.18))
            if language == .auto {
                Image(systemName: "globe")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            } else {
                Text(IOSVoicePickerLanguage.tag(for: language.displayName) ?? "")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 44, height: 44)
    }

    private func languageButton(_ language: Qwen3SupportedLanguage) -> some View {
        let isSelected = selectedLanguage == language
        return Button {
            selectedLanguage = language
            IOSHaptics.selection()
        } label: {
            HStack(alignment: .center, spacing: 12) {
                leadingBadge(language)

                VStack(alignment: .leading, spacing: 1) {
                    // While a language is detected, the Auto row reads
                    // "French (Auto)" — Auto keeps meaning "follow detection".
                    // (The Studio chip stays compact with just the effective
                    // name; this full-width row has the room to spell out the
                    // state.) The detected row itself is tagged via its
                    // subtitle.
                    Text(autoRowTitle(language))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.Text.primary)
                    Text(rowSubtitle(language))
                        .font(.caption)
                        .foregroundStyle(Theme.Text.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                // Recommendation is conveyed by the "Recommended" section header + top placement
                // (no per-row badge — it duplicated the header and truncated on narrow rows).

                // Always reserve the checkmark slot (invisible when unselected) so rows stay aligned.
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(tint)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 18)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(isSelected ? Theme.accentWash(tint) : Color.clear)
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.white.opacity(0.06))
                    .frame(height: 0.5)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("languagePicker_\(language.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func autoRowTitle(_ language: Qwen3SupportedLanguage) -> String {
        guard language == .auto, let recommended, recommended != .auto else {
            return IOSInterfaceText.languageName(language)
        }
        return IOSInterfaceText.languageAuto(IOSInterfaceText.languageName(recommended))
    }

    private func rowSubtitle(_ language: Qwen3SupportedLanguage) -> String {
        if language == .auto {
            return IOSInterfaceText.inferLanguage
        }
        if isRecommended(language) {
            return IOSInterfaceText.detectedText
        }
        return IOSInterfaceText.languagePath(IOSInterfaceText.languageName(language))
    }

    private func closeSheet() {
        onDismiss?()
        dismiss()
    }
}

// MARK: - Voice picker

/// Speaker picker for Custom mode. Caller passes the available speaker
/// catalog (id + display name + optional language tag) and a selection
/// binding. Optional recent-voices carousel sits above the alphabetical
/// list.
struct IOSVoicePickerSheet: View {
    let speakers: [IOSVoicePickerOption]
    @Binding var selectedID: String
    let tint: Color
    var onDismiss: (() -> Void)?
    var presentation: IOSBottomSheetPresentationStyle = .system

    @Environment(\.dismiss) private var dismiss
    @State private var search: String = ""
    @State private var previewer = IOSVoicePreviewPlayer()
    /// Local provisional selection. The binding is only committed when the
    /// user taps the Confirm header button.
    @State private var pendingSelectedID: String
    /// R3-FU G.2.1 (2026-05-21): selected language tag, or
    /// `IOSVoicePickerSheet.allFilterID` for "show everything". Matches
    /// the design's filter-chip behaviour where the first chip ("All")
    /// is a sentinel value and the rest are concrete language tags.
    @State private var selectedFilter: String = IOSVoicePickerSheet.allFilterID

    init(
        speakers: [IOSVoicePickerOption],
        selectedID: Binding<String>,
        tint: Color,
        onDismiss: (() -> Void)? = nil,
        presentation: IOSBottomSheetPresentationStyle = .system
    ) {
        self.speakers = speakers
        self._selectedID = selectedID
        self.tint = tint
        self.onDismiss = onDismiss
        self.presentation = presentation
        self._pendingSelectedID = State(initialValue: selectedID.wrappedValue)
    }

    /// Sentinel id for the "All" chip. Real language tags are short
    /// uppercase strings ("EN", "ZH", …) so any non-matching marker
    /// works; using a leading "*" keeps it grep-friendly and impossible
    /// to collide with a future tag.
    private static let allFilterID = "*all"

    /// Distinct language tags present in the speakers list, sorted in
    /// stable order. Drives the filter chip row so the sheet
    /// self-extends when the contract gets a new language.
    private var distinctLanguageTags: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for option in speakers {
            guard let tag = option.languageTag, !tag.isEmpty else { continue }
            if seen.insert(tag).inserted {
                ordered.append(tag)
            }
        }
        return ordered.sorted()
    }

    /// Filter chip row, including the leading "All" chip.
    private var availableFilters: [(id: String, label: String)] {
        var out: [(id: String, label: String)] = [(IOSVoicePickerSheet.allFilterID, IOSInterfaceText.all)]
        for tag in distinctLanguageTags {
            out.append((tag, IOSVoicePickerSheet.label(for: tag)))
        }
        return out
    }

    private static func label(for tag: String) -> String {
        switch tag {
        case "EN":    return IOSInterfaceText.english
        case "EN-UK": return IOSInterfaceText.british
        case "ZH":    return IOSInterfaceText.chinese
        case "JA":    return IOSInterfaceText.japanese
        case "KO":    return IOSInterfaceText.korean
        case "ES":    return IOSInterfaceText.spanish
        case "FR":    return IOSInterfaceText.french
        case "DE":    return IOSInterfaceText.german
        case "IT":    return IOSInterfaceText.italian
        case "PT":    return IOSInterfaceText.portuguese
        default:      return tag    // unknown tag → render verbatim
        }
    }

    private var filtered: [IOSVoicePickerOption] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return speakers.filter { option in
            if selectedFilter != IOSVoicePickerSheet.allFilterID,
               option.languageTag != selectedFilter {
                return false
            }
            if !q.isEmpty {
                return option.name.lowercased().contains(q)
                    || (option.subtitle ?? "").lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        IOSBottomSheetSurface(
            title: IOSInterfaceText.voice,
            tint: tint,
            presentation: presentation,
            onDismiss: onDismiss,
            headerTrailing: {
                Button {
                    confirmSelection()
                } label: {
                    Text(IOSInterfaceText.confirm)
                        .iosScaledFont(size: 17, weight: .semibold, relativeTo: .headline)
                        .foregroundStyle(Theme.Text.primary)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 40)
                        .background {
                            Capsule(style: .continuous)
                                .fill(tint.opacity(0.18))
                        }
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(tint.opacity(0.35), lineWidth: 0.8)
                        }
                        // A12-07: a 40 pt capsule that catches 44.
                        .frame(minHeight: Theme.HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("voicePicker_confirm")
            }
        ) {
            VStack(alignment: .leading, spacing: 14) {
                IOSSearchField(text: $search, placeholder: IOSInterfaceText.searchVoices)
                    .padding(.horizontal, 20)

                if availableFilters.count > 1 {
                    filterChipRow
                        .padding(.horizontal, 20)
                }

                IOSScrollView(bottomFadeHeight: 0) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        let recommended = filtered.filter(\.isRecommended)
                        let others = filtered.filter { !$0.isRecommended }
                        if !recommended.isEmpty {
                            sectionHeader(IOSInterfaceText.recommended)
                            ForEach(recommended) { row(for: $0) }
                            if !others.isEmpty { sectionHeader(IOSInterfaceText.allVoices) }
                        }
                        ForEach(others) { row(for: $0) }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
        }
        // Phase 3 (2026-05-21): stop any in-flight preview when the
        // sheet dismisses or a voice is selected. Without this the
        // preview audio would keep playing under the studio screen.
        .onDisappear {
            previewer.stop()
        }
        .onAppear {
            pendingSelectedID = selectedID
        }
        .onChange(of: selectedID) { _, newID in
            pendingSelectedID = newID
        }
    }

    /// Horizontal filter chip row matching `app.css .vc-filter-row` +
    /// `.vc-filter-chip` styling (32pt capsule pills, neutral inactive
    /// surface, white-elevated active surface).
    private var filterChipRow: some View {
        HStack(spacing: 8) {
            ForEach(availableFilters, id: \.id) { filter in
                IOSVoicePickerFilterChip(
                    label: filter.label,
                    // A12-10: the identifier comes from the stable filter id
                    // ("all" or the contract's language tag), never from the
                    // label, which follows the App Language.
                    identifierSuffix: filter.id == IOSVoicePickerSheet.allFilterID ? "all" : filter.id,
                    isActive: selectedFilter == filter.id,
                    action: {
                        selectedFilter = filter.id
                        IOSHaptics.selection()
                    }
                )
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .iosScaledFont(size: 10, weight: .semibold, relativeTo: .caption2)
            .tracking(0.7)
            .foregroundStyle(Theme.Text.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func row(for option: IOSVoicePickerOption) -> some View {
        let isSelected = option.id == pendingSelectedID
        let isPreviewing = previewer.currentlyPlayingID == option.id
        // Two SIBLING Buttons (select + preview) — never nested. Nesting a Button inside
        // another Button's label is a SwiftUI hit-testing trap that swallowed the row's
        // select tap; siblings each consume their own taps. The leading select Button
        // marks the provisional choice (the binding is committed by the Confirm header);
        // the trailing preview Button previews WITHOUT selecting/closing. Each carries a
        // stable accessibilityIdentifier so the UI loop can drive them independently.
        return HStack(alignment: .center, spacing: 12) {
            Button {
                previewer.stop()
                pendingSelectedID = option.id
                IOSHaptics.selection()
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    IOSVoiceAvatar(seed: option.id, initials: option.initials, diameter: 44)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(option.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.Text.primary)
                        if let subtitle = option.subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(Theme.Text.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    // R3 G.2 (2026-05-21): per design_references/Vocello iOS/
                    // sheets.jsx VoicePickerSheet row, the trailing cluster
                    // carries a small uppercase language pill so users can
                    // tell English / British / Japanese voices apart at a
                    // glance. Nil tag hides the pill.
                    // Recommendation is conveyed by the "Recommended" section header + top
                    // placement; rows keep their language pill (no per-row "Recommended" badge).
                    if let tag = option.languageTag, !tag.isEmpty {
                        Text(tag.uppercased())
                            .iosScaledFont(size: 10, weight: .semibold, relativeTo: .caption2)
                            .tracking(0.4)
                            .foregroundStyle(Theme.Text.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background {
                                Capsule(style: .continuous)
                                    .fill(Color.white.opacity(0.08))
                            }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(option.name)\(option.subtitle.map { ", \($0)" } ?? "")")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("voicePickerRow_\(option.id)")

            // Phase 3 G.2.3 (2026-05-21): per-row preview play button — a sibling Button,
            // so it previews without triggering the select Button beside it.
            Button {
                previewer.toggle(voiceID: option.id)
                IOSHaptics.selection()
            } label: {
                IOSPlayerIconButtonChrome(
                    symbol: isPreviewing ? "pause.fill" : "play.fill",
                    isActive: isPreviewing,
                    size: 40,
                    symbolSize: 16
                )
                // A12-07: the 40 pt chrome catches a 44 pt target.
                .frame(width: Theme.HitTarget.minimum, height: Theme.HitTarget.minimum)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPreviewing ? IOSInterfaceText.stopPreview : IOSInterfaceText.previewVoice)
            .accessibilityIdentifier("voicePickerPreview_\(option.id)")

            // Always reserve the checkmark slot (invisible when unselected) so the play button +
            // badge/pill stay aligned across selected and unselected rows.
            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(tint)
                .opacity(isSelected ? 1 : 0)
                .frame(width: 18)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(isSelected ? Theme.accentWash(tint) : Color.clear)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.06))
                .frame(height: 0.5)
        }
    }

    private func confirmSelection() {
        previewer.stop()
        selectedID = pendingSelectedID
        IOSHaptics.selection()
        closeSheet()
    }

    private func closeSheet() {
        onDismiss?()
        dismiss()
    }
}

/// Filter chip used inside the voice picker sheet's language row.
/// Mirrors `app.css .vc-filter-chip` styling: 32pt capsule, neutral
/// background when inactive, white-elevated background when active.
private struct IOSVoicePickerFilterChip: View {
    let label: String
    /// Stable, language-independent suffix of the accessibility identifier.
    let identifierSuffix: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .iosScaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
                .foregroundStyle(isActive ? Theme.Text.primary : Theme.Text.secondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .frame(maxWidth: .infinity)
                .background {
                    Capsule(style: .continuous)
                        .fill(isActive ? Color.white.opacity(0.10) : Color.white.opacity(0.03))
                }
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(
                            isActive ? Color.white.opacity(0.18) : Color.white.opacity(0.10),
                            lineWidth: 0.5
                        )
                }
                // A12-07: the 32 pt pill catches a 44 pt target.
                .frame(minHeight: Theme.HitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("voicePickerFilterChip_\(identifierSuffix)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// Maps the contract's `nativeLanguage` strings ("English", "Chinese", …)
/// to the short uppercase tags the picker pill renders. Adding a new
/// language to the contract should add a case here.
enum IOSVoicePickerLanguage {
    static func tag(for nativeLanguage: String?) -> String? {
        guard let nativeLanguage, !nativeLanguage.isEmpty else { return nil }
        switch nativeLanguage.lowercased() {
        case "english":       return "EN"
        case "british":       return "EN-UK"
        case "japanese":      return "JA"
        case "chinese":       return "ZH"
        case "korean":        return "KO"
        case "spanish":       return "ES"
        case "french":        return "FR"
        case "german":        return "DE"
        case "italian":       return "IT"
        case "portuguese":    return "PT"
        default:
            // Fall back: first 2 letters uppercased ("Hindi" → "HI").
            return String(nativeLanguage.prefix(2)).uppercased()
        }
    }
}

struct IOSVoicePickerOption: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String?
    /// Optional 2-3 character language tag rendered as a pill in the row's
    /// trailing cluster. Per `design_references/Vocello iOS/sheets.jsx`
    /// VoicePickerSheet row: `<span class="vc-pill">{v.lang}</span>`.
    /// Caller passes "EN" / "EN-UK" / "JA" / "ZH" / "Saved" etc. Nil hides
    /// the pill.
    let languageTag: String?
    /// Highlighted as recommended for the typed prompt's detected language.
    var isRecommended: Bool

    init(
        id: String,
        name: String,
        subtitle: String?,
        languageTag: String? = nil,
        isRecommended: Bool = false
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.languageTag = languageTag
        self.isRecommended = isRecommended
    }

    var initials: String {
        let words = name.split(separator: " ")
        if words.count >= 2 {
            return "\(words[0].prefix(1))\(words[1].prefix(1))"
        }
        return String(name.prefix(2))
    }
}

// MARK: - Reference clip picker

/// Rebuilds its content whenever Saved Voices publishes. A bottom panel is
/// built from a closure outside its presenter's body, so without this a Retry
/// from the load-failure card would never replace the card with the list.
struct IOSSavedVoicesObservingHost<Content: View>: View {
    @Environment(SavedVoicesViewModel.self) private var savedVoicesViewModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

/// The Studio reference's transcript review (Clone conditioning is an explicit
/// reviewed decision): its status, the editable transcript, and Review or Use
/// Audio Only while a decision is pending. It lives in the Reference panel the
/// reference chip opens (RF-24), so the Clone canvas keeps the layout of the
/// other two modes instead of a section stacked under it. It reads the draft
/// through its binding, so the panel follows the review as it changes.
struct IOSReferenceTranscriptReviewSection: View {
    @Binding var draft: VoiceCloningDraft
    /// Stops an automatic transcription still running for this reference.
    let cancelTranscription: () -> Void
    @FocusState private var isTranscriptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(draft.referenceReview.status(using: IOSAppLanguage.shared.presentation).message)
                .font(.caption)
                .foregroundStyle(Theme.Text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("voiceCloning_referenceReviewStatus")
            TextField(IOSInterfaceText.transcriptPlaceholder, text: Binding(
                get: { draft.referenceTranscript },
                set: {
                    cancelTranscription()
                    draft.referenceTranscript = $0
                }
            ), axis: .vertical)
                .font(.subheadline)
                .foregroundStyle(Theme.Text.primary)
                .lineLimit(2...6)
                .focused($isTranscriptFocused)
                // The enrollment sheet's field chrome, in Clone's tint.
                .iosSelectionFieldChrome(tint: Theme.Brand.modeClone, isFocused: isTranscriptFocused)
                .accessibilityIdentifier("voiceCloning_transcriptInput")
            if !draft.isReferenceReady {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { decisionButtons }
                    VStack(alignment: .leading, spacing: 10) { decisionButtons }
                }
            }
        }
    }

    @ViewBuilder
    private var decisionButtons: some View {
        let text = IOSAppLanguage.shared.presentation
        if draft.trimmedReferenceTranscript != nil {
            Button(text.reviewReferenceTranscript) {
                cancelTranscription()
                draft.reviewReferenceTranscript()
            }
            .iosAdaptiveUtilityButtonStyle(tint: Theme.Brand.modeClone)
            .accessibilityIdentifier("voiceCloning_reviewTranscriptButton")
        }
        Button(text.useAudioOnly) {
            cancelTranscription()
            draft.confirmAudioOnly()
        }
        .iosAdaptiveUtilityButtonStyle(tint: Theme.Brand.modeClone)
        .accessibilityIdentifier("voiceCloning_useAudioOnlyButton")
    }
}

/// Sources for a clone reference clip: record on-device or pick a saved voice.
struct IOSReferenceClipSheet: View {
    let savedVoices: [IOSVoicePickerOption]
    @Binding var selectedSavedVoiceID: String?
    var onRequestRecord: () -> Void
    var onRequestImport: () -> Void
    var onDismiss: (() -> Void)?
    var presentation: IOSBottomSheetPresentationStyle = .system
    /// A failed Saved Voices load, shown with Retry instead of as an empty list
    /// (PA-30; the Voices tab does the same since PA-21).
    var savedVoicesLoadError: String? = nil
    var onRetrySavedVoices: (() -> Void)? = nil
    /// The current reference's transcript review, above the sources (RF-24).
    var transcriptReview: IOSReferenceTranscriptReviewSection? = nil

    var body: some View {
        IOSBottomSheetSurface(
            title: IOSInterfaceText.referenceClip,
            tint: Theme.Brand.modeClone,
            presentation: presentation,
            onDismiss: onDismiss
        ) {
            IOSScrollView(bottomFadeHeight: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    if let transcriptReview {
                        savedVoicesHeader(IOSInterfaceText.transcript)
                        transcriptReview
                    }

                    sourcePicker

                    if savedVoices.isEmpty, let savedVoicesLoadError {
                        savedVoicesLoadErrorCard(savedVoicesLoadError)
                    }

                    if !savedVoices.isEmpty {
                        let recommended = savedVoices.filter(\.isRecommended)
                        let others = savedVoices.filter { !$0.isRecommended }
                        if recommended.isEmpty {
                            savedVoicesHeader(IOSInterfaceText.savedVoices)
                            ForEach(others) { row(for: $0) }
                        } else {
                            savedVoicesHeader(IOSInterfaceText.recommended)
                            ForEach(recommended) { row(for: $0) }
                            if !others.isEmpty {
                                savedVoicesHeader(IOSInterfaceText.allVoices)
                                ForEach(others) { row(for: $0) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
    }

    private var sourcePicker: some View {
        VStack(spacing: 8) {
            sourceRow(
                symbol: "mic.fill",
                title: IOSInterfaceText.recordNewClip,
                detail: IOSInterfaceText.captureSample,
                accessibilityIdentifier: "referenceClip_recordNewClip",
                action: onRequestRecord
            )
            sourceRow(
                symbol: "folder.fill",
                title: IOSAppLanguage.shared.presentation.importReferenceAudioTitle,
                detail: IOSAppLanguage.shared.presentation.importReferenceAudioDetail,
                accessibilityIdentifier: "referenceClip_importAudioFile",
                action: onRequestImport
            )
        }
    }

    private func sourceRow(
        symbol: String,
        title: String,
        detail: String,
        accessibilityIdentifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Theme.Brand.modeClone.opacity(0.2))
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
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
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Text.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(Theme.Surface.glassSurfaceMuted.opacity(0.6))
            }
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.8)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func savedVoicesLoadErrorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            IOSEmptyStateCard(
                title: IOSInterfaceText.savedVoicesLoadFailed,
                message: message,
                symbolName: "exclamationmark.triangle",
                tint: .orange
            )
            if let onRetrySavedVoices {
                Button(IOSInterfaceText.retry, action: onRetrySavedVoices)
                    .iosAdaptiveUtilityButtonStyle(tint: Theme.Brand.modeClone)
                    .accessibilityIdentifier("referenceClip_savedVoicesRetryButton")
            }
        }
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("referenceClip_savedVoicesErrorState")
    }

    private func savedVoicesHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .iosScaledFont(size: 10, weight: .semibold, relativeTo: .caption2)
            .tracking(0.7)
            .foregroundStyle(Theme.Text.tertiary)
            .padding(.top, 6)
    }

    private func row(for option: IOSVoicePickerOption) -> some View {
        let isSelected = option.id == selectedSavedVoiceID
        return Button {
            selectedSavedVoiceID = option.id
            IOSHaptics.selection()
        } label: {
            HStack(alignment: .center, spacing: 12) {
                IOSVoiceAvatar(seed: option.id, initials: option.initials, diameter: 36)

                VStack(alignment: .leading, spacing: 1) {
                    Text(option.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.Text.primary)
                    if let subtitle = option.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.Text.secondary)
                    }
                }

                Spacer(minLength: 8)

                // Recommendation is conveyed by the "Recommended" section header + top placement.

                // Always reserve the checkmark slot (invisible when unselected) so recommended
                // rows stay aligned across selected and unselected rows.
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.Brand.modeClone)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(isSelected ? Theme.accentWash(Theme.Brand.modeClone) : Color.clear)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("referenceClipRow_\(option.id)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Bank delivery picker

struct IOSBankDeliveryOption: Identifiable, Equatable {
    /// Concrete saved-voice id of the bank member this delivery selects.
    let id: String
    /// "Neutral" for the persona's base anchor, else the preset label.
    let label: String
}

/// Delivery selector for an emotion reference bank: one persona, one row per
/// curated member. Selecting a row hands the concrete member voice back to
/// the ordinary saved-voice apply path — the sheet itself owns no clone
/// state.
struct IOSBankDeliveryPickerSheet: View {
    let personaName: String
    let options: [IOSBankDeliveryOption]
    let selectedVoiceID: String?
    var onSelect: (String) -> Void
    var onDismiss: (() -> Void)?
    var presentation: IOSBottomSheetPresentationStyle = .system

    var body: some View {
        IOSBottomSheetSurface(
            title: IOSInterfaceText.delivery,
            tint: Theme.Brand.modeClone,
            presentation: presentation,
            onDismiss: onDismiss
        ) {
            IOSScrollView(bottomFadeHeight: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(IOSInterfaceText.voiceBankDetail(personaName))
                        .font(.caption)
                        .foregroundStyle(Theme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(options) { row(for: $0) }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
    }

    private func row(for option: IOSBankDeliveryOption) -> some View {
        let isSelected = option.id == selectedVoiceID
        return Button {
            IOSHaptics.selection()
            onSelect(option.id)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                IOSVoiceAvatar(seed: option.id, initials: option.label, diameter: 36)

                Text(option.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.Text.primary)

                Spacer(minLength: 8)

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.Brand.modeClone)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(isSelected ? Theme.accentWash(Theme.Brand.modeClone) : Color.clear)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("bankDeliveryRow_\(option.id)")
    }
}

// MARK: - Delete model sheet

/// Destructive-confirmation sheet for removing an installed model.
/// Matches the reference's compact model row + red destructive CTA.
struct IOSDeleteModelSheet: View {
    let modelName: String
    let sizeLabel: String
    var presentation: IOSBottomSheetPresentationStyle = .system
    var onConfirm: () -> Void
    var onCancel: () -> Void

    static let detentHeight: CGFloat = 300

    var body: some View {
        IOSBottomSheetSurface(
            title: IOSInterfaceText.deleteModelQuestion,
            tint: destructiveRed,
            presentation: presentation,
            onDismiss: onCancel
        ) {
            sheetContent
        }
    }

    private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            modelSummary
                .padding(.top, 4)
                .padding(.bottom, 20)

            VStack(spacing: 10) {
                deleteButton
                cancelButton
            }
            .padding(.bottom, 8)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var destructiveRed: Color {
        Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255)
    }

    private var destructiveRedDark: Color {
        Color(red: 197 / 255, green: 37 / 255, blue: 26 / 255)
    }

    private var modelSummary: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(destructiveRed.opacity(0.12))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(destructiveRed.opacity(0.32), lineWidth: 0.5)
                Image(systemName: "trash")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(destructiveRed)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(modelName)
                    .iosScaledFont(size: 16, weight: .semibold, relativeTo: .callout)
                    .tracking(-0.08)
                    .foregroundStyle(Theme.Text.primary)
                    .lineLimit(1)

                Text(IOSInterfaceText.freesStorage(sizeLabel))
                    .iosScaledFont(size: 13, relativeTo: .footnote)
                    .foregroundStyle(Theme.Text.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var deleteButton: some View {
        Button {
            IOSHaptics.warning()
            onConfirm()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "trash")
                    .iosScaledFont(size: 17, weight: .semibold, relativeTo: .headline)
                Text(IOSInterfaceText.deleteModel)
                    .iosScaledFont(size: 17, weight: .semibold, relativeTo: .headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 56)
            .background {
                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [destructiveRed, destructiveRedDark],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
            .overlay {
                Capsule(style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("deleteModelSheet_confirm")
    }

    private var cancelButton: some View {
        Button {
            onCancel()
        } label: {
            Text(IOSInterfaceText.cancel)
                .iosScaledFont(size: 17, weight: .semibold, relativeTo: .headline)
                .foregroundStyle(Theme.Text.primary)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 56)
                .background {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.05))
                }
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Inline voice-cloning consent sheet (RF-73 / A1)

/// One-time inline permission sheet surfaced on the first voice-cloning action
/// (Record, Import, Save as voice, or Studio Clone setup) when consent is not
/// yet recorded. Matches `IOSDeleteModelSheet`'s compact bottom-sheet chrome
/// with Voice Cloning's terracotta tint and shared `IOSPrimaryCTAButton`.
struct IOSVoiceCloningConsentSheet: View {
    var presentation: IOSBottomSheetPresentationStyle = .system
    var onConfirm: () -> Void
    var onCancel: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let termsURL = URL(string: "https://vocello.vercel.app/terms/")!
    private let tint = Theme.Brand.modeClone

    private var usesScrollContainer: Bool {
        switch presentation {
        case .system:
            return true
        case .edgeToEdge(_, let height):
            return height != nil || dynamicTypeSize >= .xxLarge
        }
    }

    var body: some View {
        IOSBottomSheetSurface(
            title: IOSInterfaceText.voiceCloningConsentTitle,
            tint: tint,
            presentation: presentation,
            onDismiss: onCancel
        ) {
            if usesScrollContainer {
                IOSScrollView(bottomFadeHeight: 0) {
                    sheetContent
                }
            } else {
                sheetContent
            }
        }
    }

    private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            summaryRow
                .padding(.top, 4)
                .padding(.bottom, 12)

            Link(destination: Self.termsURL) {
                Text(IOSAppLanguage.shared.presentation.exportTerms)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(tint)
                    .frame(minHeight: Theme.HitTarget.minimum, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("voiceCloning_inlineConsentTerms")
            .padding(.bottom, 12)

            VStack(spacing: 10) {
                IOSPrimaryCTAButton(
                    title: IOSInterfaceText.voiceCloningConsentContinue,
                    symbol: "checkmark",
                    tint: tint,
                    isEnabled: true
                ) {
                    IOSHaptics.success()
                    onConfirm()
                }
                .accessibilityLabel(IOSInterfaceText.voiceCloningConsentContinue)
                .accessibilityIdentifier("voiceCloning_inlineConsentContinue")

                cancelButton
            }
            .padding(.bottom, 8)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var summaryRow: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(tint.opacity(0.14))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(tint.opacity(0.34), lineWidth: 0.5)
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(IOSInterfaceText.voiceCloningConsentSummary)
                    .iosScaledFont(size: 16, weight: .semibold, relativeTo: .callout)
                    .tracking(-0.08)
                    .foregroundStyle(Theme.Text.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(IOSInterfaceText.voiceCloningConsentDetail)
                    .iosScaledFont(size: 13, relativeTo: .footnote)
                    .foregroundStyle(Theme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cancelButton: some View {
        Button {
            onCancel()
        } label: {
            Text(IOSInterfaceText.cancel)
                .iosScaledFont(size: 17, weight: .semibold, relativeTo: .headline)
                .foregroundStyle(Theme.Text.primary)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 56)
                .background {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.05))
                }
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("voiceCloning_inlineConsentCancel")
    }
}
