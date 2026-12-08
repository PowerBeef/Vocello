import AVFoundation
import Observation
import QwenVoiceCore
import SwiftUI
import OSLog
import VocelloiOSPolicies

/// Lightweight AVAudioPlayer wrapper that plays per-voice sample WAVs
/// bundled at `Sources/Resources/voice-previews/{id}.wav`. Used by the
/// voice picker sheet to preview ~2.5 s of each voice without leaving
/// the picker.
///
/// One instance lives in `IOSVoicePickerSheet` as `@State` so
/// preview state survives filter + search re-renders but resets when
/// the sheet dismisses.
@MainActor
@Observable
final class IOSVoicePreviewPlayer: NSObject {
    /// The voice id currently previewing, or `nil` when no audio is
    /// playing. Drives the play↔pause icon swap in the row's preview
    /// button.
    private(set) var currentlyPlayingID: String?

    @ObservationIgnored private var player: AVAudioPlayer?
    /// Mixable hold on the audio session while a sample plays (PA-21). The
    /// owner restores the default category when it is released, so mixing
    /// never leaks into later playback.
    @ObservationIgnored private var sessionClaim: IOSAudioSessionClaim?
    /// Monotonic fence incremented on every stop so an invalidated start never
    /// fires after exclusivity/background teardown (R321-06 / H-5).
    @ObservationIgnored private var previewGeneration: UInt64 = 0

    override init() {
        super.init()
        IOSPlaybackExclusivity.register(self) { [weak self] in
            self?.stop()
        }
    }

    /// The picker can be dismissed while a sample plays. Releasing twice (after
    /// `stop()`) changes nothing, and AVAudioPlayer holds its delegate
    /// unowned, so it is cleared before the player goes away.
    deinit {
        MainActor.assumeIsolated {
            player?.delegate = nil
            player?.stop()
            IOSAudioSessionOwner.shared.release(sessionClaim)
        }
    }

    /// Toggles preview for the given voice id. If the same voice is
    /// already previewing, stops it; otherwise stops any in-flight
    /// preview and starts the new one.
    func toggle(voiceID: String) {
        if currentlyPlayingID == voiceID {
            stop()
        } else {
            play(voiceID: voiceID)
        }
    }

    /// Resolves the voice id to a bundled WAV under `voice-previews/`
    /// and plays it. Returns silently when the WAV is missing — the
    /// asset set may be incomplete during development.
    func play(voiceID: String) {
        // Keep the session claim: switching samples renews it instead of
        // deactivating and reactivating the session between two previews.
        stopPlayer()

        guard let url = Bundle.main.url(
            forResource: voiceID,
            withExtension: "wav",
            subdirectory: "voice-previews"
        ) ?? Bundle.main.url(
            forResource: voiceID,
            withExtension: "wav"
        ) else {
            // No bundled sample for this voice. Fail-safe; the picker
            // simply doesn't preview. Runtime diagnostics flag missing
            // assets during sample generation.
            if TelemetryGate.resolvedEnabled {
                IOSVoicePreviewLog.logger.error(
                    "[IOSVoicePreviewPlayer] No sample WAV for voice id '\(voiceID, privacy: .public)' under voice-previews/"
                )
            }
            stop()
            return
        }

        do {
            let generation = previewGeneration
            // The claim never blocks the main actor; AVAudioPlayer activates
            // the session itself if it plays before the owner's steps run.
            sessionClaim = IOSAudioSessionOwner.shared.activateAsync(.mixablePreview, renewing: sessionClaim)
            IOSPlaybackExclusivity.didStartPlayback(self)
            guard generation == previewGeneration else {
                stop()
                return
            }

            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            guard generation == previewGeneration else {
                player.delegate = nil
                stop()
                return
            }
            self.player = player
            self.currentlyPlayingID = voiceID
            guard player.play() else {
                stop()
                return
            }
        } catch {
            if TelemetryGate.resolvedEnabled {
                let summary = DiagnosticPrivacy.summary(of: error).description
                IOSVoicePreviewLog.logger.error(
                    "[IOSVoicePreviewPlayer] Failed to play '\(voiceID, privacy: .public)': \(summary, privacy: .public)"
                )
            }
            stop()
        }
    }

    func stop() {
        stopPlayer()
        IOSAudioSessionOwner.shared.release(sessionClaim)
        sessionClaim = nil
    }

    private func stopPlayer() {
        previewGeneration &+= 1
        player?.delegate = nil
        player?.stop()
        player = nil
        currentlyPlayingID = nil
    }
}

extension IOSVoicePreviewPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.player,
                  ObjectIdentifier(current) == finished else { return }
            self.stop()
        }
    }
}

/// Unified-log channel for this file (DW-03: no console `print`). Voice IDs here
/// are the bundled built-in speaker IDs, so they are public.
private enum IOSVoicePreviewLog {
    static let logger = Logger(subsystem: "com.patricedery.vocello", category: "voice-preview")
}
