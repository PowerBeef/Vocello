import AVFoundation
import SwiftUI

/// Full-screen reference-clip capture surface from the iOS design reference
/// prototype (design_references/Vocello iOS/chrome.jsx RecordingOverlay).
/// Records a 24 kHz mono PCM WAV using AVAudioRecorder, shows a live
/// amplitude meter, and gates the "Use this clip" CTA to the 10-20s window
/// required by the Voice Cloning reference contract.
///
/// Consumers present this as a `.fullScreenCover` and receive the completed
/// WAV file URL via `onComplete`. The view does its own permission request;
/// callers don't need to pre-check microphone access.
struct IOSRecordingOverlay: View {
    /// A precondition the caller surfaces before the user records (PA-17: saving
    /// the clip as a voice needs voice-cloning consent). Nil shows nothing.
    var notice: String? = nil
    var onComplete: (URL) -> Void
    var onCancel: () -> Void

    @State private var recorder = ReferenceClipRecorder()
    /// When true, the clip was handed to `onComplete` — skip `stopWithoutSaving` on
    /// `.onDisappear` so the temp WAV survives until the caller stashes/imports it.
    @State private var didHandOffClip = false

    @Environment(\.iosReduceMotionEnabled) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            IOSModeBackdrop(tint: Theme.Brand.modeClone, intensity: .warm)
            Color(red: 13 / 255, green: 14 / 255, blue: 18 / 255)
                .opacity(0.70)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                // A12-51: the original layout while it fits; at accessibility
                // text sizes, where the guidance and status outgrow the
                // screen, the stage scrolls between the pinned top bar and
                // controls instead of clipping.
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 0) {
                        captureStage
                        Spacer()
                    }
                    IOSScrollView(bottomFadeHeight: 0) {
                        captureStage
                            .padding(.vertical, 12)
                    }
                }
                controls
            }
            .padding(.horizontal, 24)
            .padding(.top, 56)
            .padding(.bottom, 60)
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(true)
        .task {
            await recorder.requestPermissionIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Clear the denied state without a relaunch if the user granted
            // mic access in iOS Settings and returned (mirrors macOS).
            if newPhase == .active {
                recorder.refreshPermissionState()
            }
        }
        .onDisappear {
            guard !didHandOffClip else { return }
            recorder.stopWithoutSaving()
        }
        .alert(IOSInterfaceText.microphoneDenied, isPresented: $recorder.showsPermissionAlert) {
            Button(IOSInterfaceText.openSettings) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button(IOSInterfaceText.cancel, role: .cancel) {
                onCancel()
            }
        } message: {
            Text(IOSInterfaceText.microphoneDetail)
        }
    }

    private func handOffClip(at url: URL) {
        didHandOffClip = true
        onComplete(url)
    }

    // MARK: - Top bar

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            closeRow
            // Its own full-width row, never truncated, so the Settings path
            // survives accessibility text sizes and longer translations.
            if let notice {
                IOSCompactInlineNotice(
                    message: notice,
                    symbolName: "hand.raised",
                    tint: Theme.Brand.modeClone,
                    lineLimit: nil
                )
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("iosRecord_consentRequired")
            }
        }
    }

    private var closeRow: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)

            Button {
                recorder.stopWithoutSaving()
                onCancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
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
            .accessibilityIdentifier("iosRecord_close")
            .accessibilityLabel(IOSInterfaceText.close)
        }
    }

    // MARK: - Capture stage

    private var progressColor: Color {
        if recorder.elapsed >= ReferenceClipRecorder.minDuration && recorder.elapsed <= ReferenceClipRecorder.maxDuration {
            return Theme.Brand.modeClone
        }
        if recorder.elapsed > ReferenceClipRecorder.maxDuration {
            return Color.orange
        }
        return Theme.Text.tertiary
    }

    private var captureStage: some View {
        VStack(spacing: 28) {
            VStack(spacing: 28) {
                Text(phaseLabel.uppercased())
                    .iosScaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
                    .tracking(1.56)
                    .foregroundStyle(Theme.Text.secondary)

                Text(timeString)
                    .iosScaledFont(size: 56, weight: .bold, design: .monospaced, relativeTo: .largeTitle)
                    .tracking(-1.12)
                    .foregroundStyle(progressColor)
                    .monospacedDigit()
                    // At the largest accessibility sizes the scaled jumbo
                    // numeral approaches full screen width; shrink-to-fit
                    // beats wrapping a running timer onto two lines.
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)

                Text(IOSInterfaceText.recordGuidance)
                    .iosScaledFont(size: 14, weight: .medium, relativeTo: .footnote)
                    .foregroundStyle(Theme.Text.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 280)
            }

            // LIVE level meter driven by the real mic amplitude — bars rise when you speak
            // and fall when silent, so you can see your voice is heard + recorded.
            IOSLiveLevelMeter(
                levels: recorder.levels,
                tint: Theme.Brand.modeClone,
                isActive: recorder.isRecording
            )
            .frame(height: 96)
            .opacity(recorder.isRecording ? 1 : (recorder.elapsed > 0 ? 0.8 : 0.4))

            Text(statusLabel)
                .iosScaledFont(size: 14, weight: .medium, relativeTo: .footnote)
                .foregroundStyle(Theme.Text.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var phaseLabel: String {
        if recorder.isRecording { return IOSInterfaceText.recording }
        if recorder.elapsed > 0 { return IOSInterfaceText.captured }
        return IOSInterfaceText.referenceClip
    }

    private var statusLabel: String {
        if recorder.wasInterrupted && !recorder.isRecording && recorder.elapsed > 0 {
            return IOSInterfaceText.recordInterrupted
        }
        if recorder.recordingFailed && !recorder.isRecording && recorder.elapsed == 0 {
            return IOSInterfaceText.recordFailed
        }
        if !recorder.isRecording && recorder.elapsed == 0 {
            return IOSInterfaceText.recordBegin
        }
        if !ReferenceClipRecorder.meetsMinimumDuration(recorder.elapsed) {
            // Stopped short, nothing is recording any more: say what to do next.
            return recorder.isRecording ? IOSInterfaceText.recordMinimum : IOSInterfaceText.recordTooShort
        }
        if recorder.elapsed <= ReferenceClipRecorder.maxDuration {
            return IOSInterfaceText.recordEnough
        }
        return IOSInterfaceText.recordMaximum
    }

    private var timeString: String {
        let total = max(0, Int(recorder.elapsed.rounded(.down)))
        return unsafe String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: - Controls

    private var controls: some View {
        HStack(spacing: 12) {
            if recorder.isRecording {
                IOSPrimaryCTAButton(
                    title: IOSInterfaceText.stop,
                    symbol: "stop.fill",
                    tint: Theme.Brand.modeClone,
                    isEnabled: true,
                    action: {
                        // A clip under the minimum stays here, where Retake and
                        // the disabled "need 10 seconds" control say why, as on
                        // the Mac (G-10). Only a usable clip goes on to review.
                        if let url = recorder.stopAndSave(),
                           ReferenceClipRecorder.meetsMinimumDuration(recorder.elapsed) {
                            handOffClip(at: url)
                        }
                    }
                )
                .accessibilityIdentifier("iosRecord_stop")
            } else if recorder.elapsed > 0 {
                // A12-02: the capsule, its size and the content shape live
                // inside the label (the plain button's hit region), so the
                // whole drawn capsule responds, not only the word.
                Button(action: { recorder.reset() }) {
                    Text(IOSInterfaceText.retake)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.Text.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 52)
                        .background {
                            Capsule(style: .continuous)
                                .fill(Theme.Surface.glassSurfaceMuted)
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosRecord_retake")

                let canUse = ReferenceClipRecorder.meetsMinimumDuration(recorder.elapsed)
                IOSPrimaryCTAButton(
                    title: canUse ? IOSInterfaceText.useClip : IOSInterfaceText.need10,
                    symbol: canUse ? "checkmark" : nil,
                    tint: Theme.Brand.modeClone,
                    isEnabled: canUse,
                    action: {
                        if let url = recorder.lastSavedURL {
                            handOffClip(at: url)
                        }
                    }
                )
                .accessibilityIdentifier("iosRecord_use")
            } else {
                IOSPrimaryCTAButton(
                    title: IOSInterfaceText.record,
                    symbol: "mic.fill",
                    tint: Theme.Brand.modeClone,
                    isEnabled: !recorder.permissionDenied,
                    action: {
                        Task { await recorder.start() }
                    }
                )
                .accessibilityIdentifier("iosRecord_start")
            }
        }
    }
}

// MARK: - Live level meter

/// A clean scrolling level meter for the recorder: each bar is a recent mic-amplitude sample
/// (newest on the right), centered so it reads as a waveform. It's driven by the REAL input
/// (`recorder.levels`), so it visibly rises when the user speaks and falls when silent —
/// honest feedback that the voice is being heard + recorded. Data-driven (no decorative
/// animation), so it stays truthful under Reduce Motion.
struct IOSLiveLevelMeter: View {
    let levels: [Double]
    let tint: Color
    var isActive: Bool = true

    private let barCount = 48
    private let spacing: CGFloat = 3

    var body: some View {
        GeometryReader { geo in
            let barWidth = max(2.5, (geo.size.width - spacing * CGFloat(barCount - 1)) / CGFloat(barCount))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(0..<barCount, id: \.self) { i in
                    let level = sample(at: i)
                    let height = max(3, geo.size.height * CGFloat(0.04 + 0.96 * level))
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [tint, tint.opacity(0.55)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: barWidth, height: height)
                        .opacity(opacity(at: i))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
        }
    }

    /// Bar index 0 = left/oldest … `barCount-1` = right/newest; left-pad with silence until
    /// the buffer fills so the live edge scrolls in from the right.
    private func sample(at index: Int) -> Double {
        let offsetFromNewest = (barCount - 1) - index
        let srcIndex = levels.count - 1 - offsetFromNewest
        guard srcIndex >= 0, srcIndex < levels.count else { return 0 }
        return min(1, max(0, levels[srcIndex]))
    }

    /// Gentle left-fade so the live leading edge (the current voice) reads brightest.
    private func opacity(at index: Int) -> Double {
        guard isActive else { return 0.3 }
        let t = Double(index) / Double(max(1, barCount - 1))
        return 0.4 + 0.6 * t
    }
}
