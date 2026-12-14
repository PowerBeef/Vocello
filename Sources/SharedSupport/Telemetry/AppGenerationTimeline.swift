import Foundation
import QwenVoiceCore

/// Collects the **user-perceived** generation milestones — submit → first chunk
/// delivered → playback scheduled → completion — and writes the app-layer row
/// of the unified telemetry artifact, keyed by the app-minted `generationID` so it
/// joins the middle/engine rows.
///
/// `@MainActor` because every hook site already runs on the main actor
/// (`AudioPlayerViewModel`, the generate coordinators), so recording a milestone is
/// a synchronous dictionary write with no actor hop on the hot chunk path.
/// Submission, completion and failure `await` the app-layer `NativeTelemetrySampler`
/// and `GenerationTelemetryJSONLSink.shared` so rows and raw sample sidecars are
/// durable before callers publish or advance to the next take.
///
/// Lives in `SharedSupport` so both the macOS and iOS app surfaces use it; the
/// per-target `AppPaths` resolves the correct app-support directory in each build.
@MainActor
final class AppGenerationTimeline {
    static let shared = AppGenerationTimeline()

    #if !os(iOS) || VOCELLO_INTERNAL_DIAGNOSTICS
    enum PreviewRoute: String {
        case speaker, receiver, wired, wireless, airplay, other
    }

    /// App-queue frames after trimming. These diagnostic observations neither
    /// own audio buffers nor participate in deciding when playback starts.
    private final class Preview {
        var chunks: [String] = []
        var interrupted = false
        var observedNS: Int?
        var estimatedNS: Int?
        var route: PreviewRoute?
        var outputLatencyUS: Int?
        var ioDurationUS: Int?

        var notes: [String: String] {
            guard !chunks.isEmpty else { return [:] }
            var result = [
                "previewEnqueueNSFramesHzV1": chunks.joined(separator: "|"),
                "previewDiscontinuous": interrupted ? "1" : "0",
            ]
            if let route { result["previewRoute"] = route.rawValue }
            if let observedNS { result["previewNodeProgressObservedNS"] = String(observedNS) }
            if let estimatedNS { result["previewNodeOriginEstimateNS"] = String(estimatedNS) }
            if let outputLatencyUS { result["previewOutputLatencyUS"] = String(outputLatencyUS) }
            if let ioDurationUS { result["previewIODurationUS"] = String(ioDurationUS) }
            return result
        }
    }
    #endif

    private struct Marks {
        let submittedAt: ContinuousClock.Instant
        /// Wall-clock twin of `submittedAt` (ms since 1970) so evidence recorded
        /// by another process on the same host (the played-audio capture) can
        /// be placed on this row's timeline without guessing the click-to-submit
        /// latency of the UI driver. Correlation only, never a throughput figure.
        let submittedAtEpochMS: Int
        /// The benchmark take identity at submit (audit #74). The runner moves
        /// the shared current-take file to the next take once this take has
        /// completed, which can precede this row's write, so the row keeps the
        /// identity its take was submitted under instead of re-reading the file.
        let benchNotes: [String: String]
        var firstChunkAt: ContinuousClock.Instant?
        var playbackScheduledAt: ContinuousClock.Instant?
        var mode: String?
        var playbackHealth = PlaybackHealthAccumulator()
        #if !os(iOS) || VOCELLO_INTERNAL_DIAGNOSTICS
        let preview = Preview()
        #endif
        let memorySampler: NativeTelemetrySampler?
        let telemetryMode: NativeTelemetryMode
    }

    private var marksByID: [String: Marks] = [:]
    /// Generations currently holding a `MainThreadStallWatchdog` session —
    /// kept separately from `marksByID` so the watchdog refcount stays
    /// balanced through evictions and failures.
    private var watchdogSessions: Set<String> = []
    private let clock = ContinuousClock()
    /// Backstop against unbounded growth if a `completed` is ever missed.
    private static let maxTrackedGenerations = 16

    private let appSupportDirectoryProvider: @Sendable () -> URL
    private let telemetryEnabledProvider: @Sendable () -> Bool
    private let telemetryModeProvider: @Sendable () -> NativeTelemetryMode
    private let recordWriter: (@Sendable (GenerationTelemetryRecord, URL, String) async -> Void)?
    private let rawSamplesWriter: (@Sendable ([TelemetrySample], String, URL, String) async -> Void)?

    init(
        appSupportDirectoryProvider: @escaping @Sendable () -> URL = { AppPaths.appSupportDir },
        telemetryEnabledProvider: @escaping @Sendable () -> Bool = { TelemetryGate.appProcessIntendedEnabled },
        telemetryModeProvider: @escaping @Sendable () -> NativeTelemetryMode = { TelemetryGate.appProcessIntendedMode },
        recordWriter: (@Sendable (GenerationTelemetryRecord, URL, String) async -> Void)? = nil,
        rawSamplesWriter: (@Sendable ([TelemetrySample], String, URL, String) async -> Void)? = nil
    ) {
        self.appSupportDirectoryProvider = appSupportDirectoryProvider
        self.telemetryEnabledProvider = telemetryEnabledProvider
        self.telemetryModeProvider = telemetryModeProvider
        self.recordWriter = recordWriter
        self.rawSamplesWriter = rawSamplesWriter
    }

    private func persistRecord(
        _ record: GenerationTelemetryRecord,
        appSupportDirectory: URL,
        subdirectory: String
    ) async {
        if let recordWriter {
            await recordWriter(record, appSupportDirectory, subdirectory)
        } else {
            await GenerationTelemetryJSONLSink.shared.write(
                record: record,
                appSupportDirectory: appSupportDirectory,
                subdirectory: subdirectory
            )
        }
    }

    private func persistRawSamples(
        _ samples: [TelemetrySample],
        generationID: String,
        appSupportDirectory: URL,
        subdirectory: String
    ) async {
        if let rawSamplesWriter {
            await rawSamplesWriter(samples, generationID, appSupportDirectory, subdirectory)
        } else {
            await GenerationTelemetryJSONLSink.shared.writeRawSamples(
                samples,
                generationID: generationID,
                appSupportDirectory: appSupportDirectory,
                subdirectory: subdirectory
            )
        }
    }

    func recordSubmitted(id: UUID?, mode: String?) async {
        guard telemetryEnabledProvider() else { return }
        guard let key = id?.uuidString else { return }
        if marksByID.count >= Self.maxTrackedGenerations {
            let evictedSamplers = marksByID.values.compactMap(\.memorySampler)
            marksByID.removeAll(keepingCapacity: true)
            for _ in watchdogSessions { MainThreadStallWatchdog.shared.end() }
            watchdogSessions.removeAll(keepingCapacity: true)
            for sampler in evictedSamplers {
                await sampler.captureBoundary("app_terminal")
                _ = await sampler.stop(stageMarks: [])
            }
        }
        let telemetryMode = telemetryModeProvider()
        let memorySampler = Self.makeAppMemorySampler(mode: telemetryMode)
        let benchNotes = BenchRunContext.telemetryNotes()
        marksByID[key] = Marks(
            submittedAt: clock.now,
            submittedAtEpochMS: Int((Date().timeIntervalSince1970 * 1000).rounded()),
            benchNotes: benchNotes,
            mode: mode,
            memorySampler: memorySampler,
            telemetryMode: telemetryMode
        )
        if watchdogSessions.insert(key).inserted {
            MainThreadStallWatchdog.shared.begin()
        }
        if let memorySampler {
            await memorySampler.start()
            await memorySampler.captureBoundary("app_submit")
        }
    }

    /// Finish a failed/cancelled frontend session durably. Failure rows carry
    /// only bounded lifecycle/counter data; no raw error or user content.
    func recordFailed(
        id: UUID?,
        finishReason: GenerationTerminalReason = .failed
    ) async {
        guard telemetryEnabledProvider() else { return }
        guard let key = id?.uuidString else { return }
        let now = clock.now
        let marks = marksByID.removeValue(forKey: key)
        var counters: [String: Int] = [:]
        let hadWatchdogSession = watchdogSessions.remove(key) != nil
        guard marks != nil || hadWatchdogSession else { return }
        if hadWatchdogSession {
            counters = MainThreadStallWatchdog.shared.end()?.asCounters ?? [:]
        }
        var timingsMS: [String: Int] = [:]
        if let marks {
            counters["playbackChunksReceived"] = marks.playbackHealth.chunksReceived
            counters["playbackContinuityFailures"] = marks.playbackHealth.continuityFailures
            counters["playbackUnderruns"] = marks.playbackHealth.underruns
            if let startChunks = marks.playbackHealth.startBufferedChunks {
                counters["playbackStartBufferedChunks"] = startChunks
            }
            if let minimumAudioMS = marks.playbackHealth.minimumQueuedAudioMS {
                timingsMS["playbackMinimumQueuedAudioMS"] = minimumAudioMS
            }
            timingsMS["submitToCompletedMS"] = Self.milliseconds(from: marks.submittedAt, to: now)
            if let firstChunkAt = marks.firstChunkAt {
                timingsMS["submitToFirstChunkMS"] = Self.milliseconds(from: marks.submittedAt, to: firstChunkAt)
            }
            if let playbackScheduledAt = marks.playbackScheduledAt {
                timingsMS["submitToPlaybackScheduledMS"] = Self.milliseconds(
                    from: marks.submittedAt,
                    to: playbackScheduledAt
                )
            }
        }
        let appMemorySummary = await finishAppMemoryCapture(
            marks: marks,
            generationID: key
        )
        let record = GenerationTelemetryRecord(
            generationID: key,
            layer: .app,
            recordedAt: ISO8601DateFormatter().string(from: Date()),
            mode: marks?.mode,
            finishReason: finishReason.rawValue,
            summary: appMemorySummary,
            timingsMS: timingsMS,
            counters: counters,
            notes: appNotes(marks),
            frontendMetrics: GenerationTelemetryCompatibilityAdapter.frontend(
                timingsMS: timingsMS,
                counters: counters,
                playbackStartSource: marks?.playbackHealth.startSource
            )
        )
        await persistRecord(
            record,
            appSupportDirectory: appSupportDirectoryProvider(),
            subdirectory: "app"
        )
    }

    /// `id` is the player's session id string (== `generationID.uuidString` whenever
    /// the app minted one, which it now always does). First call per id wins.
    func recordFirstChunk(id: String?) {
        guard let id, var marks = marksByID[id], marks.firstChunkAt == nil else { return }
        marks.firstChunkAt = clock.now
        marksByID[id] = marks
    }

    /// Records the instant a frontend player accepts a successful `play()` call.
    /// This is intentionally named "scheduled": without an acoustic loopback we
    /// cannot prove when a listener first heard a rendered sample. `source` keeps
    /// live PCM queue depth distinct from finalized-file buffer semantics.
    func recordPlaybackScheduled(
        id: String?,
        source: FrontendPlaybackStartSource,
        queuedChunks: Int,
        queuedAudioSeconds: TimeInterval
    ) {
        guard let id, var marks = marksByID[id], marks.playbackScheduledAt == nil else { return }
        marks.playbackScheduledAt = clock.now
        marks.playbackHealth.playbackScheduled(
            source: source,
            queuedChunks: queuedChunks,
            queuedAudioMS: Self.audioMilliseconds(queuedAudioSeconds)
        )
        marksByID[id] = marks
    }

    #if !os(iOS) || VOCELLO_INTERNAL_DIAGNOSTICS
    func recordEnqueuedFrames(id: String?, frames: Int, rate: Double) {
        guard let id, let marks = marksByID[id] else { return }
        guard frames > 0, let hz = Int(exactly: rate), hz > 0, marks.preview.chunks.count < 384 else {
            marks.preview.interrupted = true
            return
        }
        let ns = Self.nanoseconds(from: marks.submittedAt, to: clock.now)
        marks.preview.chunks.append("\(ns),\(frames),\(hz)")
    }

    func invalidatePreviewTiming(id: String?) {
        if let id { marksByID[id]?.preview.interrupted = true }
    }

    func recordPreviewRouteChange(id: String?, activatingSameOutput: Bool) {
        guard let id, let marks = marksByID[id] else { return }
        // Claiming the session can deliver categoryChange between enqueue
        // and the first player tick, even when the output did not change.
        if activatingSameOutput, marks.preview.observedNS == nil { return }
        marks.preview.interrupted = true
    }

    func needsNodeTiming(id: String?) -> Bool {
        guard let id, let marks = marksByID[id] else { return false }
        return marks.playbackHealth.startSource == .liveStream && !marks.preview.interrupted
            && marks.preview.observedNS == nil && !marks.preview.chunks.isEmpty
    }

    /// Node origin is inferred from a positive render clock. Neither the host
    /// clock nor the route latency establishes first audible sound.
    func recordNodeProgress(
        id: String?, secondsFromOrigin: Double, route: PreviewRoute, outputLatency: Double, ioDuration: Double
    ) {
        guard needsNodeTiming(id: id), let id, let marks = marksByID[id], let scheduled = marks.playbackScheduledAt,
              let offset = Int(exactly: (secondsFromOrigin * 1e9).rounded()), offset > 0 else { return }
        let now = Self.nanoseconds(from: marks.submittedAt, to: clock.now)
        let preview = marks.preview
        preview.observedNS = now
        preview.route = route
        if now - offset >= Self.nanoseconds(from: marks.submittedAt, to: scheduled) {
            preview.estimatedNS = now - offset
        }
        if outputLatency >= 0 { preview.outputLatencyUS = Int(exactly: (outputLatency * 1e6).rounded()) }
        if ioDuration > 0 { preview.ioDurationUS = Int(exactly: (ioDuration * 1e6).rounded()) }
    }
    #endif

    private func appNotes(_ marks: Marks?) -> [String: String] {
        let base = currentTaskQOSNotes()
            .merging(marks?.benchNotes ?? BenchRunContext.telemetryNotes()) { current, _ in current }
        #if !os(iOS) || VOCELLO_INTERNAL_DIAGNOSTICS
        if let marks, !marks.preview.chunks.isEmpty {
            return base.merging(marks.preview.notes) { _, value in value }
        }
        #endif
        return base
    }

    func recordPlaybackChunk(
        id: String?,
        queuedAudioSeconds: TimeInterval
    ) {
        guard let id, var marks = marksByID[id] else { return }
        marks.playbackHealth.chunkReceived(queuedAudioMS: Self.audioMilliseconds(queuedAudioSeconds))
        marksByID[id] = marks
    }

    func recordPlaybackContinuityFailure(id: String?) {
        guard let id, var marks = marksByID[id] else { return }
        marks.playbackHealth.continuityFailed()
        marksByID[id] = marks
    }

    func recordPlaybackUnderrun(id: String?) {
        guard let id, var marks = marksByID[id] else { return }
        marks.playbackHealth.underrun()
        marksByID[id] = marks
    }

    func recordPlaybackQueueDepth(id: String?, queuedAudioSeconds: TimeInterval) {
        guard let id, var marks = marksByID[id] else { return }
        marks.playbackHealth.queueDrained(queuedAudioMS: Self.audioMilliseconds(queuedAudioSeconds))
        marksByID[id] = marks
    }

    func recordCompleted(
        id: UUID?,
        mode: String?,
        usedStreaming: Bool,
        finishReason: String?,
        summary _: TelemetrySummary?
    ) async {
        guard telemetryEnabledProvider() else { return }
        guard let key = id?.uuidString else { return }
        let now = clock.now
        let marks = marksByID.removeValue(forKey: key)

        // UI-responsiveness KPI: the report is only available when this is
        // the last active generation (overlapping generations share one
        // watchdog window, so per-generation attribution isn't meaningful —
        // the counters are simply omitted on all but the closing row).
        var counters: [String: Int] = [:]
        let hadWatchdogSession = watchdogSessions.remove(key) != nil
        guard marks != nil || hadWatchdogSession else { return }
        if hadWatchdogSession,
           let report = MainThreadStallWatchdog.shared.end() {
            counters = report.asCounters
        }

        var timingsMS: [String: Int] = [:]
        if let marks {
            counters["playbackChunksReceived"] = marks.playbackHealth.chunksReceived
            counters["playbackContinuityFailures"] = marks.playbackHealth.continuityFailures
            counters["playbackUnderruns"] = marks.playbackHealth.underruns
            if let startChunks = marks.playbackHealth.startBufferedChunks {
                counters["playbackStartBufferedChunks"] = startChunks
            }
            if let startAudioMS = marks.playbackHealth.startBufferedAudioMS {
                timingsMS["playbackStartBufferedAudioMS"] = startAudioMS
            }
            if let minimumAudioMS = marks.playbackHealth.minimumQueuedAudioMS {
                timingsMS["playbackMinimumQueuedAudioMS"] = minimumAudioMS
            }
            timingsMS["submittedAtEpochMS"] = marks.submittedAtEpochMS
            timingsMS["submitToCompletedMS"] = Self.milliseconds(from: marks.submittedAt, to: now)
            timingsMS["submitToCompletedNS"] = Self.nanoseconds(from: marks.submittedAt, to: now)
            if let firstChunkAt = marks.firstChunkAt {
                timingsMS["submitToFirstChunkMS"] = Self.milliseconds(from: marks.submittedAt, to: firstChunkAt)
                timingsMS["submitToFirstChunkNS"] = Self.nanoseconds(from: marks.submittedAt, to: firstChunkAt)
            }
            if let playbackScheduledAt = marks.playbackScheduledAt {
                timingsMS["submitToPlaybackScheduledMS"] = Self.milliseconds(
                    from: marks.submittedAt,
                    to: playbackScheduledAt
                )
                timingsMS["submitToPlaybackScheduledNS"] = Self.nanoseconds(
                    from: marks.submittedAt,
                    to: playbackScheduledAt
                )
            }
            if let firstChunkAt = marks.firstChunkAt,
               let playbackScheduledAt = marks.playbackScheduledAt {
                timingsMS["firstChunkToPlaybackScheduledMS"] = Self.milliseconds(
                    from: firstChunkAt,
                    to: playbackScheduledAt
                )
                timingsMS["firstChunkToPlaybackScheduledNS"] = Self.nanoseconds(
                    from: firstChunkAt,
                    to: playbackScheduledAt
                )
            }
        }

        let notes = appNotes(marks)
        let appMemorySummary = await finishAppMemoryCapture(
            marks: marks,
            generationID: key
        )
        let record = GenerationTelemetryRecord(
            generationID: key,
            layer: .app,
            recordedAt: ISO8601DateFormatter().string(from: Date()),
            mode: mode ?? marks?.mode,
            usedStreaming: usedStreaming,
            finishReason: finishReason,
            // Memory belongs to the process that sampled it. Both macOS and iOS
            // capture the app-layer memory series across submit→playback→terminal
            // so memory qualification merges engine + app into one process series.
            summary: appMemorySummary,
            timingsMS: timingsMS,
            counters: counters,
            notes: notes,
            frontendMetrics: GenerationTelemetryCompatibilityAdapter.frontend(
                timingsMS: timingsMS,
                counters: counters,
                playbackStartSource: marks?.playbackHealth.startSource
            )
        )
        let appSupportDirectory = appSupportDirectoryProvider()
        // A completed result is a durability boundary. Await the append before
        // callers schedule the cross-layer merge or a benchmark starts another
        // cold session; this no longer depends on frontend-only UI-test markers.
        await persistRecord(
            record,
            appSupportDirectory: appSupportDirectory,
            subdirectory: "app"
        )
    }

    private static func makeAppMemorySampler(mode: NativeTelemetryMode) -> NativeTelemetrySampler? {
        guard let sampleIntervalMS = mode.sampleIntervalMS(
            for: NativeMemoryPolicyResolver.deviceClass()
        ) else { return nil }
        return NativeTelemetrySampler(
            clock: NativeTelemetryClock(),
            sampleIntervalMS: sampleIntervalMS,
            processRole: .app,
            boundaryRequirements: TelemetryBoundaryRequirement.appGeneration
        )
    }

    private func finishAppMemoryCapture(
        marks: Marks?,
        generationID: String
    ) async -> TelemetrySummary? {
        guard let marks, let sampler = marks.memorySampler else { return nil }
        await sampler.captureBoundary("app_terminal")
        let result = await sampler.stop(stageMarks: [])
        if marks.telemetryMode.persistsRawSamples {
            await persistRawSamples(
                result.samples,
                generationID: generationID,
                appSupportDirectory: appSupportDirectoryProvider(),
                subdirectory: "app"
            )
        }
        return result.summary
    }

    private static func milliseconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Int {
        let duration = start.duration(to: end)
        let components = duration.components
        // 1 ms == 1e15 attoseconds.
        let millis = Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000
        return Int(millis.rounded())
    }

    private static func nanoseconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Int {
        let duration = start.duration(to: end)
        let components = duration.components
        let secondsNS = UInt64(components.seconds) * 1_000_000_000
        let attosecondsNS = UInt64(components.attoseconds / 1_000_000_000)
        return Int(min(UInt64(Int.max), secondsNS + attosecondsNS))
    }

    private static func audioMilliseconds(_ seconds: TimeInterval) -> Int {
        Int((max(seconds, 0) * 1_000).rounded())
    }
}
