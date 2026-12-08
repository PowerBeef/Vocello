import AVFoundation
import Foundation
import Observation
import QwenVoiceCore
#if os(iOS)
import VocelloiOSPolicies
#endif

/// Records a 10–20 s reference clip as a 24 kHz mono Int16 PCM WAV for Voice Cloning enrollment,
/// exposing a live amplitude history that drives the level meters on both platforms (iOS
/// `IOSRecordingOverlay`, macOS `MacRecordVoiceSheet`). Does its own permission request;
/// callers don't need to pre-check microphone access.
@MainActor
@Observable
final class ReferenceClipRecorder: NSObject {
    static let minDuration: Double = 10.0
    static let maxDuration: Double = 20.0

    /// The one rule for "this recording can be used", on both platforms.
    static func meetsMinimumDuration(_ elapsed: Double) -> Bool {
        elapsed >= minDuration
    }

    /// Posted just before capture starts (macOS), so the app's player pauses
    /// instead of playing into the new reference (MAC-14). On iOS the one
    /// session owner and `IOSPlaybackExclusivity` do this.
    nonisolated static let willStartRecordingNotification = Notification.Name("ReferenceClipRecorderWillStartRecording")

    private(set) var isRecording: Bool = false
    private(set) var elapsed: Double = 0
    private(set) var amplitude: Double = 0
    /// Rolling history of recent mic levels (oldest → newest, 0…1) that drives the live
    /// level meter so the user can SEE their voice being heard + recorded.
    private(set) var levels: [Double] = []
    var showsPermissionAlert: Bool = false
    private(set) var permissionDenied: Bool = false
    private(set) var lastSavedURL: URL?
    /// True when the in-progress recording was ended by an audio-session
    /// interruption (incoming call, Siri, another app taking the mic) rather
    /// than the user stopping it. The capture up to that point is finalized +
    /// saved (so the take isn't silently lost); the UI surfaces a notice.
    /// Cleared on the next `start()` / `reset()`.
    private(set) var wasInterrupted: Bool = false
    /// True when the last `start()` attempt couldn't begin capturing —
    /// typically no input device (Macs without a microphone) or a hardware
    /// failure. Cleared on the next successful start or `reset()`.
    private(set) var recordingFailed: Bool = false

    /// Whether the system reports any audio-input hardware at all. Always
    /// true on iPhone; on a Mac without a microphone the record UI should
    /// disable capture and explain instead of failing silently.
    static var hasAvailableInputDevice: Bool {
        if virtualMicrophoneURL != nil { return true }
        return AVCaptureDevice.default(for: .audio) != nil
    }

    /// Registered debug-knob virtual microphone for machines without an input
    /// device: when the master runtime gate is enabled and
    /// `QWENVOICE_FAKE_MIC_WAV` points at a readable audio file, `start()`
    /// simulates capture — elapsed time and meter levels come from the clip's
    /// real amplitude envelope — and `stopAndSave()` delivers a copy of the
    /// clip, so the record→review→enroll flow runs end-to-end with no input
    /// hardware and no mic TCC prompt. Inert in production: the knob is
    /// registered in `config/runtime-debug-knobs.json` and ignored unless
    /// `QWENVOICE_DEBUG` enables the master gate.
    static var virtualMicrophoneURL: URL? {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        return nil
        #else
        guard let path = RuntimeDebugGate.value(for: "QWENVOICE_FAKE_MIC_WAV"),
              !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
        #endif
    }

    /// ~80 ms/sample × 48 ≈ a 3.8 s scrolling window.
    private let maxLevels = 48

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var meteringTimer: Timer?
    @ObservationIgnored private var startedAt: Date?
    /// Active virtual-microphone session (see `virtualMicrophoneURL`).
    @ObservationIgnored private var virtualSource: (url: URL, duration: Double, envelope: [Double])?
    /// `start()` is awaiting microphone permission or audio-session activation.
    @ObservationIgnored private var isStartingCapture = false
    /// Advanced by every stop, so a start whose permission prompt or session
    /// activation finishes after the user cancelled never begins capturing.
    @ObservationIgnored private var captureGeneration: UInt64 = 0
    #if os(iOS)
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    /// Hold on the audio session while capturing (PA-21).
    @ObservationIgnored private var recordingClaim: IOSAudioSessionClaim?
    #endif

    override init() {
        super.init()
        #if os(iOS)
        IOSPlaybackExclusivity.register(self, handlesSessionEvents: true) { [weak self] in
            self?.handleBackgroundOrExclusivityStop()
        }
        #endif
    }

    deinit {
        MainActor.assumeIsolated {
            #if os(iOS)
            if let interruptionObserver {
                NotificationCenter.default.removeObserver(interruptionObserver)
            }
            IOSAudioSessionOwner.shared.release(recordingClaim)
            #endif
            meteringTimer?.invalidate()
        }
    }

    /// Re-read the system permission state without prompting — call when the
    /// app becomes active again so a grant made in System Settings clears the
    /// denied UI without a relaunch.
    func refreshPermissionState() {
        guard Self.virtualMicrophoneURL == nil else {
            permissionDenied = false
            return
        }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            permissionDenied = false
        case .denied:
            permissionDenied = true
        case .undetermined:
            break
        @unknown default:
            break
        }
    }

    func requestPermissionIfNeeded() async {
        guard Self.virtualMicrophoneURL == nil else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .undetermined:
            _ = await AVAudioApplication.requestRecordPermission()
        case .denied:
            permissionDenied = true
            showsPermissionAlert = true
        case .granted:
            permissionDenied = false
        @unknown default:
            break
        }
    }

    func start() async {
        guard !isRecording, !isStartingCapture else { return }

        if let virtualURL = Self.virtualMicrophoneURL {
            #if os(macOS)
            NotificationCenter.default.post(name: Self.willStartRecordingNotification, object: self)
            #endif
            startVirtualCapture(from: virtualURL)
            return
        }

        isStartingCapture = true
        defer { isStartingCapture = false }
        let generation = captureGeneration

        switch AVAudioApplication.shared.recordPermission {
        case .denied:
            permissionDenied = true
            showsPermissionAlert = true
            return
        case .undetermined:
            let granted = await AVAudioApplication.requestRecordPermission()
            guard generation == captureGeneration, !isRecording else { return }
            guard granted else {
                permissionDenied = true
                showsPermissionAlert = true
                return
            }
        case .granted:
            break
        @unknown default:
            return
        }

        #if os(iOS)
        // Activation blocks behind every queued session step, so it runs off the
        // main actor; capture starts only once the session is configured. A
        // second start or a stop while it runs wins over this one.
        let activation: Result<IOSAudioSessionClaim, any Error>
        do {
            activation = .success(try await referenceClipActivateRecordingSession(renewing: recordingClaim))
        } catch {
            activation = .failure(error)
        }
        guard generation == captureGeneration, !isRecording else {
            if case .success(let claim) = activation, claim != recordingClaim {
                IOSAudioSessionOwner.shared.release(claim)
            }
            return
        }
        #endif

        do {
            #if os(iOS)
            // The one session owner (PA-21) applies `.record`/`.measurement`; recording
            // outranks playback until this claim is released, and every player pauses.
            recordingClaim = try activation.get()
            IOSPlaybackExclusivity.didStartPlayback(self)
            #else
            NotificationCenter.default.post(name: Self.willStartRecordingNotification, object: self)
            #endif

            let url = makeOutputURL()
            // 24 kHz mono Int16 PCM matches the Vocello clone-reference
            // contract; AVAudioRecorder writes a WAV (since the extension
            // is .wav) and the platform handles any required downsampling
            // from the hardware rate.
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: 24_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false
            ]
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            recorder.delegate = self
            guard recorder.record(forDuration: Self.maxDuration + 0.5) else {
                try? FileManager.default.removeItem(at: url)
                recordingFailed = true
                releaseRecordingClaim()
                return
            }

            self.recorder = recorder
            self.isRecording = true
            self.recordingFailed = false
            self.wasInterrupted = false
            self.startedAt = Date()
            self.elapsed = 0
            self.amplitude = 0
            self.levels = []
            startMetering()
            #if os(iOS)
            registerInterruptionObserver()
            #endif
        } catch {
            isRecording = false
            recordingFailed = true
            releaseRecordingClaim()
        }
    }

    private func releaseRecordingClaim() {
        #if os(iOS)
        IOSAudioSessionOwner.shared.release(recordingClaim)
        recordingClaim = nil
        #endif
    }

    #if os(iOS)
    /// Observe audio-session interruptions while recording. An incoming call,
    /// Siri, or another app grabbing the input stops hardware capture; without
    /// this the recorder would sit in a stale `isRecording` state and the take
    /// would be silently dropped. On `.began` we finalize + save whatever was
    /// captured and flag `wasInterrupted` so the UI can explain.
    private func registerInterruptionObserver() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            // Extract the Sendable raw value before the actor hop — the
            // Notification itself is not Sendable (Swift 6 strict concurrency).
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleAudioSessionInterruption(typeRaw: typeRaw)
            }
        }
    }

    private func removeInterruptionObserver() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
    }

    private func handleAudioSessionInterruption(typeRaw: UInt?) {
        guard isRecording,
              let typeRaw,
              AVAudioSession.InterruptionType(rawValue: typeRaw) == .began else { return }
        wasInterrupted = true
        _ = stopAndSave()
    }

    /// Stops an active capture (saving speech recorded so far) or cancels an
    /// in-flight start when the app moves to the background or another player
    /// takes the audio session (R321-06 / H-5).
    private func handleBackgroundOrExclusivityStop() {
        if isRecording {
            let captured = max(elapsed, startedAt.map { Date().timeIntervalSince($0) } ?? 0)
            if captured > 0 {
                elapsed = captured
                wasInterrupted = true
                _ = stopAndSave()
            } else {
                stopWithoutSaving()
            }
        } else if isStartingCapture {
            captureGeneration &+= 1
            releaseRecordingClaim()
        }
    }
    #endif

    @discardableResult
    func stopAndSave() -> URL? {
        if let virtualSource {
            meteringTimer?.invalidate()
            meteringTimer = nil
            isRecording = false
            let dest = makeOutputURL()
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: virtualSource.url, to: dest)
                lastSavedURL = dest
                return dest
            } catch {
                recordingFailed = true
                return nil
            }
        }
        captureGeneration &+= 1
        guard let recorder else { return nil }
        recorder.stop()
        meteringTimer?.invalidate()
        meteringTimer = nil
        isRecording = false
        #if os(iOS)
        removeInterruptionObserver()
        #endif
        releaseRecordingClaim()
        lastSavedURL = recorder.url
        return recorder.url
    }

    func stopWithoutSaving() {
        if virtualSource != nil {
            // Mirror the real path: the in-progress/saved file is discarded
            // (callers stash a copy before dismissal, exactly like the
            // hardware flow).
            if let lastSavedURL {
                try? FileManager.default.removeItem(at: lastSavedURL)
            }
            virtualSource = nil
        }
        recorder?.stop()
        if let url = recorder?.url {
            try? FileManager.default.removeItem(at: url)
        }
        recorder = nil
        meteringTimer?.invalidate()
        meteringTimer = nil
        isRecording = false
        elapsed = 0
        amplitude = 0
        levels = []
        captureGeneration &+= 1
        #if os(iOS)
        removeInterruptionObserver()
        #endif
        releaseRecordingClaim()
    }

    func reset() {
        stopWithoutSaving()
        lastSavedURL = nil
        recordingFailed = false
        wasInterrupted = false
    }

    private func startMetering() {
        meteringTimer?.invalidate()
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.tickMeter()
            }
        }
    }

    /// Begin a simulated capture session driven by the virtual-microphone
    /// clip: same published-state lifecycle as the hardware path, with meter
    /// levels read from the clip's amplitude envelope so the UI stays honest.
    private func startVirtualCapture(from url: URL) {
        guard let file = try? AVAudioFile(forReading: url) else {
            recordingFailed = true
            return
        }
        let sampleRate = max(file.fileFormat.sampleRate, 1)
        let duration = Double(file.length) / sampleRate
        let envelope = Self.amplitudeEnvelope(of: file, windowSeconds: 0.08)
        virtualSource = (url, duration, envelope)
        isRecording = true
        recordingFailed = false
        wasInterrupted = false
        startedAt = Date()
        elapsed = 0
        amplitude = 0
        levels = []
        startMetering()
    }

    /// RMS per `windowSeconds` window across the whole file, mapped to the
    /// same 0…1 visual range the dBFS metering path produces.
    private static func amplitudeEnvelope(of file: AVAudioFile, windowSeconds: Double) -> [Double] {
        let format = file.processingFormat
        let windowFrames = AVAudioFrameCount(max(1, format.sampleRate * windowSeconds))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: windowFrames) else {
            return []
        }
        var envelope: [Double] = []
        file.framePosition = 0
        while file.framePosition < file.length {
            buffer.frameLength = 0
            guard (try? file.read(into: buffer, frameCount: windowFrames)) != nil,
                  buffer.frameLength > 0,
                  let channel = unsafe buffer.floatChannelData?[0] else { break }
            var sum: Double = 0
            for i in 0..<Int(buffer.frameLength) {
                let sample = unsafe Double(channel[i])
                sum += sample * sample
            }
            let rms = (sum / Double(buffer.frameLength)).squareRoot()
            // Speech RMS sits around 0.05–0.3; scale + soft gamma so the bars
            // move through most of the meter's range like live input does.
            envelope.append(min(1.0, pow(rms * 4.0, 0.8)))
        }
        return envelope
    }

    private func tickMeter() {
        if let virtualSource {
            guard let startedAt else { return }
            elapsed = Date().timeIntervalSince(startedAt)
            let index = Int(elapsed / 0.08)
            amplitude = index < virtualSource.envelope.count
                ? virtualSource.envelope[index]
                : 0
            levels.append(amplitude)
            if levels.count > maxLevels {
                levels.removeFirst(levels.count - maxLevels)
            }
            if elapsed >= min(virtualSource.duration, Self.maxDuration + 0.4) {
                // Clip exhausted or hardware cap reached; auto-stop and keep it.
                _ = stopAndSave()
            }
            return
        }
        guard let recorder, let startedAt else { return }
        recorder.updateMeters()
        // averagePower is in dBFS (-160 ... 0). Map to 0...1 with light
        // gamma so the meter feels visually responsive without overshooting
        // on loud speech.
        let dB = Double(recorder.averagePower(forChannel: 0))
        let normalized = pow(max(0, (dB + 50) / 50), 1.4)
        amplitude = min(1.0, normalized)
        levels.append(amplitude)
        if levels.count > maxLevels {
            levels.removeFirst(levels.count - maxLevels)
        }
        elapsed = Date().timeIntervalSince(startedAt)
        if elapsed >= Self.maxDuration + 0.4 {
            // Hardware cap reached; auto-stop and keep the WAV.
            _ = stopAndSave()
        }
    }

    /// The delegate's finish, on the main actor. Only the current recorder
    /// counts: a replaced or discarded one changes nothing.
    fileprivate func recorderDidFinish(_ finished: ObjectIdentifier, url: URL, successfully flag: Bool) {
        guard let recorder, ObjectIdentifier(recorder) == finished else { return }
        meteringTimer?.invalidate()
        meteringTimer = nil
        isRecording = false
        if flag {
            lastSavedURL = url
        }
        #if os(iOS)
        removeInterruptionObserver()
        #endif
        releaseRecordingClaim()
    }

    nonisolated static func makeUniqueOutputURL(
        in directory: URL = ReferenceClipRecordingStash.captureDirectory,
        now: Date = Date(),
        token: String = String(UUID().uuidString.prefix(8))
    ) -> URL {
        let stamp = ISO8601DateFormatter().string(from: now)
            .replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("reference-\(stamp)-\(token).wav", isDirectory: false)
    }

    private func makeOutputURL() -> URL {
        let tmp = ReferenceClipRecordingStash.captureDirectory
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return Self.makeUniqueOutputURL(in: tmp)
    }
}

extension ReferenceClipRecorder: nonisolated AVAudioRecorderDelegate {
    /// The recorder also stops itself at `record(forDuration:)`'s cap, which can
    /// come before the metering timer's own stop after a main-thread hitch. The
    /// overlay then offers the clip without calling a stop, so this is where the
    /// capture's session claim and interruption observer end (PA-21); both
    /// releases are idempotent with `stopAndSave()`. A stale callback from a
    /// recorder that was replaced or discarded changes nothing.
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let finished = ObjectIdentifier(recorder)
        let url = recorder.url
        Task { @MainActor [weak self] in
            self?.recorderDidFinish(finished, url: url, successfully: flag)
        }
    }
}

#if os(iOS)
/// Claims the session for capture off the main actor: activation is a blocking
/// call that waits behind every queued session step (PA-21).
@concurrent
private func referenceClipActivateRecordingSession(
    renewing claim: IOSAudioSessionClaim?
) async throws -> IOSAudioSessionClaim {
    try IOSAudioSessionOwner.shared.activate(.recording, renewing: claim)
}
#endif
