import SwiftUI

/// Live/completed output for all Studio modes over the shared audio owner.
/// A stale result never controls or displays an error from another take.
struct MacStudioPlayerCard: View {
    enum Phase: Equatable {
        case live(IOSStudioLivePreviewItem)
        case complete(IOSStudioInlinePlayerItem)

        var isLive: Bool {
            if case .live = self { return true }
            return false
        }

        var voiceName: String {
            switch self {
            case .live(let item): item.voiceName
            case .complete(let item): item.voiceName
            }
        }

        var modeLabel: String {
            switch self {
            case .live(let item): item.modeLabel
            case .complete(let item): item.modeLabel
            }
        }

        var completedItem: IOSStudioInlinePlayerItem? {
            if case .complete(let item) = self { return item }
            return nil
        }

        var accessibilityIdentifier: String {
            switch self {
            case .live:
                "studio_livePreview_card"
            case .complete(let item):
                "studio_inlinePlayer_generation_\(item.generationID.uuidString.lowercased())"
            }
        }
    }

    @Environment(AudioPlayerViewModel.self) private var audioPlayer
    /// Owns Save As: the copy can outlast this card, and the shell shows its
    /// failure wherever the user is by then.
    @Environment(MacAppModel.self) private var appModel
    let phase: Phase
    let tint: Color
    let onDismiss: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    var canRetry = true
    var onSaveAsVoice: (() -> Void)? = nil

    @State private var isConfirmingDismiss = false

    var body: some View {
        let shape = VocelloShape.stage()

        VStack(alignment: .leading, spacing: MacTheme.Spacing.snug) {
            if ownsAudio {
                MacStudioWaveformRow(tint: tint, isLive: phase.isLive)
            }
            controlsRow

            if phase.completedItem != nil, let onSaveAsVoice {
                Button(action: onSaveAsVoice) {
                    Label(MacInterfaceText.historySaveToSavedVoices, systemImage: "person.crop.circle.badge.plus")
                }
                .buttonStyle(MacSettingsActionButtonStyle(tint: tint, prominence: .primary))
                .accessibilityIdentifier("voiceDesign_saveVoiceButton")
            }

            if let notice = phase.completedItem?.cadenceNotice {
                cadenceNoticeRow(notice)
            }

            if let playbackError = displayedPlaybackError {
                Text(playbackError)
                    .macType(.caption)
                    .foregroundStyle(MacTheme.Status.guarded)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, MacTheme.Spacing.lg)
        .padding(.top, MacTheme.Spacing.lg)
        .padding(.bottom, MacTheme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { shape.fill(Color(red: 13 / 255, green: 14 / 255, blue: 18 / 255).opacity(0.85)) }
        .overlay { shape.stroke(Color.white.opacity(0.10), lineWidth: VocelloTheme.Stroke.hairline) }
        .shadow(
            color: VocelloTheme.Elevation.cardColor,
            radius: VocelloTheme.Elevation.cardRadius,
            x: 0,
            y: VocelloTheme.Elevation.cardY
        )
        .transition(
            unsafe AppLaunchConfiguration.current.animationsEnabled
                ? .move(edge: .bottom).combined(with: .opacity)
                : .identity
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(phase.accessibilityIdentifier)
        .confirmationDialog(
            MacInterfaceText.studioDismissTake,
            isPresented: $isConfirmingDismiss,
            titleVisibility: .visible
        ) {
            Button(MacInterfaceText.playerClose, role: .destructive) {
                // Stop the shared player too, so dismissing never leaves audio
                // playing with no visible card.
                if ownsAudio || displayedPlaybackError != nil { audioPlayer.dismiss() }
                onDismiss()
            }
            .accessibilityIdentifier("studio_inlinePlayer_dismissConfirm")
            Button(MacInterfaceText.cancel, role: .cancel) {}
        } message: {
            Text(MacInterfaceText.studioDismissTakeDetail)
        }
    }

    /// Reading or dismissing an old result must not affect another playing take.
    private var ownsAudio: Bool {
        switch phase {
        case .live(let item): audioPlayer.presentsPreview(of: item.generationID)
        case .complete(let item): audioPlayer.currentFilePath == item.audioURL.path
        }
    }

    /// The player's failure for this card's audio, in the interface language.
    private var displayedPlaybackError: String? {
        let failure: VocelloPresentationText.PlaybackFailure?
        if let item = phase.completedItem {
            failure = audioPlayer.playbackError(forFile: item.audioURL.path)
        } else {
            failure = ownsAudio ? audioPlayer.playbackError : nil
        }
        return failure.map { MacInterfaceText.presentation.playbackFailureMessage($0) }
    }

    private var playPauseButton: some View {
        Button {
            AppLaunchConfiguration.performAnimated(MacTheme.Motion.stateChange) {
                if let item = phase.completedItem, !ownsAudio {
                    audioPlayer.playFile(item.audioURL.path, title: item.voiceName, presentationContext: .generatePreview,
                                         generationMode: item.mode)
                } else {
                    audioPlayer.togglePlayPause()
                }
            }
        } label: {
            Image(systemName: ownsAudio && audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: MacControl.field.glyph, weight: .semibold))
                .foregroundStyle(MacTheme.Text.onAccent)
                .macControlSquare(.field)
                .background {
                    Circle().fill(
                        LinearGradient(
                            colors: [tint, tint.mix(with: .black, by: 0.20, in: .perceptual)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
                .overlay { Circle().stroke(Color.white.opacity(0.18), lineWidth: VocelloTheme.Stroke.hairline) }
        }
        .buttonStyle(.plain)
        .disabled(phase.isLive && !audioPlayer.hasAudio)
        .accessibilityLabel(ownsAudio && audioPlayer.isPlaying ? MacInterfaceText.playerPause : MacInterfaceText.playerPlay)
        .accessibilityIdentifier(
            phase.isLive ? "studio_livePreview_playPause" : "studio_inlinePlayer_playPause"
        )
    }

    private var controlsRow: some View {
        HStack(spacing: MacTheme.Spacing.snug) {
            playPauseButton

            VStack(alignment: .leading, spacing: MacTheme.Spacing.xs) {
                Text(phase.voiceName)
                    .macType(.rowTitle)
                    .foregroundStyle(MacTheme.Text.primary)
                    .lineLimit(1)
                HStack(spacing: MacTheme.Spacing.tight) {
                    Text(phase.modeLabel)
                        .macType(.rowMeta)
                        .foregroundStyle(MacTheme.Text.secondary)
                        .lineLimit(1)
                    if phase.isLive {
                        HStack(spacing: MacTheme.Spacing.xs) {
                            Circle().fill(tint).frame(width: 6, height: 6)
                            Text(MacInterfaceText.playerLive)
                                .macType(.badge)
                                .foregroundStyle(MacTheme.Text.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("studio_livePreview_badge")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if phase.isLive {
                Button {
                    onCancel()
                } label: {
                    Label(MacInterfaceText.cancel, systemImage: "stop.fill")
                        .macType(.buttonLabel)
                        .foregroundStyle(MacTheme.Text.primary)
                        .padding(.horizontal, MacTheme.Spacing.md)
                        .macControlHeight(.icon)
                        .background { VocelloShape.pill().fill(Color.white.opacity(0.06)) }
                        .overlay { VocelloShape.pill().stroke(Color.white.opacity(0.12), lineWidth: VocelloTheme.Stroke.hairline) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(MacInterfaceText.studioStopGenerating)
                .accessibilityIdentifier("textInput_cancelButton")
            } else if let item = phase.completedItem {
                MacIconButton(
                    symbol: "arrow.clockwise",
                    label: MacInterfaceText.studioGenerateAgain,
                    accessibilityIdentifier: "studio_inlinePlayer_retry",
                    size: MacControl.icon.height,
                    action: onRetry
                )
                .disabled(!canRetry)
                MacIconButton(
                    symbol: "square.and.arrow.down",
                    label: MacInterfaceText.historySaveAs,
                    accessibilityIdentifier: "studio_inlinePlayer_saveAs",
                    // One Save As or recovery export copy at a time.
                    isEnabled: !appModel.fileCopy.isCopying,
                    size: MacControl.icon.height,
                    action: { appModel.saveCopy(of: item.audioURL.path) }
                )
                MacIconButton(
                    symbol: "folder",
                    label: MacInterfaceText.revealInFinder,
                    accessibilityIdentifier: "studio_inlinePlayer_reveal",
                    size: MacControl.icon.height,
                    action: { MacHistoryFileActions.revealInFinder(item.audioURL.path) }
                )
                MacIconButton(
                    symbol: "xmark",
                    label: MacInterfaceText.playerClose,
                    accessibilityIdentifier: "studio_inlinePlayer_dismiss",
                    size: MacControl.icon.height,
                    action: { isConfirmingDismiss = true }
                )
            }
        }
        .appAnimation(MacTheme.Motion.stateChange, value: phase.isLive)
    }

    private func cadenceNoticeRow(_ notice: IOSStudioCadenceNotice) -> some View {
        HStack(alignment: .top, spacing: MacTheme.Spacing.sm) {
            Image(systemName: "waveform.path.badge.minus")
                .macType(.rowTitle)
                .foregroundStyle(MacTheme.Status.guarded)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: MacTheme.Spacing.xs) {
                Text(MacInterfaceText.studioUnusualPacing)
                    .macType(.rowTitle)
                    .foregroundStyle(MacTheme.Text.primary)
                Text(MacInterfaceText.studioReviewTake)
                    .macType(.rowMeta)
                    .foregroundStyle(MacTheme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, MacTheme.Spacing.snug)
        .padding(.vertical, MacTheme.Spacing.sm)
        .background {
            VocelloShape.input()
                .fill(MacTheme.Status.guarded.opacity(0.10))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("studio_inlinePlayer_cadenceNotice")
    }
}

/// The per-tick slice of the card: only this row subscribes to the playback
/// progress object, so the card chrome does not re-render on every tick.
private struct MacStudioWaveformRow: View {
    @Environment(AudioPlayerViewModel.self) private var audioPlayer
    @Environment(AudioPlayerViewModel.PlaybackProgress.self) private var playbackProgress
    let tint: Color
    /// Names the scrubber for the card it is in. The row appears in the live
    /// preview and whenever this completed take owns the shared transport.
    let isLive: Bool

    private var percentValue: String {
        "\(Int((playbackProgress.progress * 100).rounded())) %"
    }

    var body: some View {
        let currentProgress = playbackProgress.progress
        let samples = audioPlayer.waveformSamples
        HStack(spacing: MacTheme.Spacing.sm) {
            Text(playbackProgress.formattedCurrentTime)
                .macType(.counter)
                .foregroundStyle(MacTheme.Text.secondary)
                .frame(width: 34, alignment: .leading)

            GeometryReader { geo in
                MacWaveformBars(
                    samples: samples,
                    progress: currentProgress,
                    tint: tint,
                    barCount: 56
                )
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard audioPlayer.canSeek else { return }
                    audioPlayer.seek(to: max(0, min(1, location.x / geo.size.width)))
                }
            }
            .macControlHeight(.icon)
            .opacity(audioPlayer.canSeek ? 1.0 : 0.8)
            .appAnimation(MacTheme.Motion.waveformMorph, value: audioPlayer.canSeek)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(MacInterfaceText.playerPosition)
            .accessibilityValue(percentValue)
            .accessibilityIdentifier(isLive ? "studio_livePreview_scrubber" : "studio_inlinePlayer_scrubber")
            .accessibilityAdjustableAction { direction in
                guard audioPlayer.canSeek else { return }
                let step = 0.05
                let target = direction == .increment
                    ? min(1.0, playbackProgress.progress + step)
                    : max(0.0, playbackProgress.progress - step)
                audioPlayer.seek(to: target)
            }

            Text(audioPlayer.durationDisplay.macText)
                .macType(.counter)
                .foregroundStyle(MacTheme.Text.secondary)
                .contentTransition(.opacity)
                .frame(width: 34, alignment: .trailing)
                .lineLimit(1)
                .appAnimation(MacTheme.Motion.waveformMorph, value: audioPlayer.durationDisplay)
        }
    }
}
