import AVFoundation
import Observation
import QwenVoiceCore
import Synchronization
import XCTest
import VocelloSharedPolicies

/// The player's live preview driven as the app drives it, on a fake audio graph (RF-61, audit
/// findings A2, A3 and T9): streamed chunks arrive as notifications, the node "plays" them, the
/// queue runs dry and more audio arrives. These fail if the view model stops holding an underrun
/// through the engine, schedules anything on resume, or adds to the engine's playhead.
@MainActor
final class AudioPlayerLivePreviewTests: XCTestCase {
    private static let sampleRate = 24_000
    private static let chunkSeconds = 1.5
    private static var chunkFrames: Int { Int(chunkSeconds * Double(sampleRate)) }

    private var graphs: [FakeLivePreviewGraph] = []
    /// The output hardware of the next graphs starts only when a test says so.
    private var holdsEngineStarts = false
    private var player: AudioPlayerViewModel!
    private var clock = SimulatedClock()
    /// The playback evidence of the takes that a test submits to it.
    private let records = EvidenceRecords()
    private lazy var timeline = AppGenerationTimeline(
        telemetryEnabledProvider: { true },
        telemetryModeProvider: { .off },
        recordWriter: { [records] record, _, _ in records.rows.withLock { $0.append(record) } }
    )
    private let operationID = UUID()
    private let generationID = UUID()
    private var nextFrameOffset: Int64 = 0

    override func setUp() async throws {
        graphs = []
        holdsEngineStarts = false
        nextFrameOffset = 0
        _ = makeTimedPlayer(outputLatencyFrames: 0)
        player.beginGenerationPlayback(operationID: operationID, mode: .custom)
        player.prepareStreamingPreview(
            title: "take", shouldAutoPlay: true, generationID: generationID, playbackOperationID: operationID
        )
    }

    override func tearDown() async throws {
        player = nil
        graphs = []
    }

    /// One streamed chunk of silence, delivered the way the engine store delivers it. The
    /// player observes on the main queue, so the chunk lands once that queue has run.
    private func deliverChunk() async {
        let queuedBefore = player.livePreviewQueueDepth
        let chunk = GenerationChunk(
            generationID: generationID,
            requestID: 1,
            mode: "custom",
            title: "take",
            chunkPath: nil,
            isFinal: false,
            chunkDurationSeconds: Self.chunkSeconds,
            cumulativeDurationSeconds: nil,
            streamSessionDirectory: nil,
            previewAudio: StreamingAudioChunk(
                generationID: generationID,
                requestID: 1,
                sampleRate: Self.sampleRate,
                frameOffset: nextFrameOffset,
                frameCount: Self.chunkFrames,
                pcm16LE: Data(count: Self.chunkFrames * MemoryLayout<Int16>.stride),
                isFinal: false
            )
        )
        nextFrameOffset += Int64(Self.chunkFrames)
        NotificationCenter.default.post(name: .generationChunkReceived, object: nil, userInfo: ["chunk": chunk])
        await settle { player.livePreviewQueueDepth != queuedBefore }
    }

    /// Lets the completions' hops back to the main actor run.
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<400 where !condition() {
            await Task.yield()
        }
    }

    private func deliverChunksUntilPlaying(limit: Int = 12) async -> Int {
        var delivered = 0
        while !player.isPlaying, delivered < limit {
            await deliverChunk()
            delivered += 1
        }
        return delivered
    }

    func testAnUnderrunHoldsThroughTheEngineAndTheResumedTakeKeepsItsPlayhead() async throws {
        let firstBatch = await deliverChunksUntilPlaying()
        XCTAssertTrue(player.isPlaying, "the prebuffer fills and the preview starts on its own")
        // The chunk's own format replaced the graph the preview was pre-warmed with.
        let graph = try XCTUnwrap(graphs.last)
        XCTAssertTrue(graph.isNodePlaying)
        let audio = FakeLivePreviewGraph.Scheduled.audio(frames: AVAudioFrameCount(Self.chunkFrames))
        XCTAssertEqual(graph.scheduled, Array(repeating: audio, count: firstBatch))

        // The node plays everything it has; generation has fallen behind.
        for _ in 0..<firstBatch { graph.playOldestChunk(seconds: Self.chunkSeconds) }
        await settle { !player.isPlaying }
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(graph.isNodePlaying, "the underrun holds the node")
        XCTAssertEqual(player.livePreviewPhase, .buffering)
        let silence = FakeLivePreviewGraph.Scheduled.silence(frames: LiveStreamingPlaybackEngine.leadingSilenceFrames)
        XCTAssertEqual(graph.scheduled.last, silence, "the leading silence is queued while the queue is empty")
        let heardAtUnderrun = Double(firstBatch) * Self.chunkSeconds

        // More audio arrives and the preview resumes by itself.
        let secondBatch = await deliverChunksUntilPlaying()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(
            graph.scheduled,
            Array(repeating: audio, count: firstBatch) + [silence] + Array(repeating: audio, count: secondBatch),
            "nothing but the new chunks is scheduled on resume, and the silence leads them"
        )

        // The node plays its silence and half a second of the new audio.
        graph.advance(Double(LiveStreamingPlaybackEngine.leadingSilenceFrames) / Double(Self.sampleRate) + 0.5)
        player.updatePlaybackProgress()
        XCTAssertEqual(
            player.currentTime, heardAtUnderrun + 0.5, accuracy: 1e-6,
            "the regression: the playhead doubled after an underrun"
        )
    }

    func testAUserPauseAndPlayKeepThePlayheadAndScheduleNothing() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let graph = try XCTUnwrap(graphs.last)
        graph.advance(1.25)
        player.updatePlaybackProgress()
        XCTAssertEqual(player.currentTime, 1.25, accuracy: 1e-6)

        player.pause()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(graph.isNodePlaying)
        graph.advance(5)
        player.updatePlaybackProgress()
        XCTAssertEqual(player.currentTime, 1.25, accuracy: 1e-6, "a paused take keeps its position")

        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(graph.isNodePlaying)
        player.updatePlaybackProgress()
        XCTAssertEqual(player.currentTime, 1.25, accuracy: 1e-6, "the regression: 2.5 s after one pause")
        graph.advance(0.25)
        player.updatePlaybackProgress()
        XCTAssertEqual(player.currentTime, 1.5, accuracy: 1e-6)
        XCTAssertEqual(
            graph.scheduled,
            Array(repeating: .audio(frames: AVAudioFrameCount(Self.chunkFrames)), count: delivered),
            "a resume with audio queued schedules no silence"
        )
    }

    /// An output-device change stops the real engine, which drops what the node had queued and
    /// fires no completion. A paused preview that kept its graph would resume past audio nobody
    /// heard and never drain, so it is handed to the take's file at the heard position instead.
    func testAnOutputChangeUnderAPausedPreviewRetiresItsGraphAtTheHeardPosition() async throws {
        _ = await deliverChunksUntilPlaying()
        let graph = try XCTUnwrap(graphs.last)
        graph.advance(1.25)
        player.updatePlaybackProgress()
        player.pause()

        graph.reportConfigurationChange()
        XCTAssertTrue(graph.retired, "the regression: a paused preview kept a graph whose queue was gone")
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentTime, 1.25, accuracy: 1e-6, "the heard position is kept for the file")
        XCTAssertEqual(player.livePreviewPhase, .buffering)
        XCTAssertEqual(player.livePreviewQueueDepth, 0)

        // Play before the take completes plays nothing from the retired graph, and the take's
        // later chunks build no new one: the file continues from the heard position.
        let graphCount = graphs.count
        player.play()
        XCTAssertFalse(player.isPlaying)
        await deliverChunk()
        XCTAssertEqual(graphs.count, graphCount)
        XCTAssertFalse(graph.isNodePlaying)
        XCTAssertEqual(player.currentTime, 1.25, accuracy: 1e-6)
    }

    func testAnOutputChangeUnderAnUnderrunHoldRetiresItsGraphToo() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let graph = try XCTUnwrap(graphs.last)
        graph.advance(1.0)
        player.updatePlaybackProgress()
        for _ in 0..<delivered { graph.playOldestChunk(seconds: 0) }
        await settle { !player.isPlaying }
        XCTAssertFalse(graph.isNodePlaying, "the underrun holds the node")
        let heard = player.currentTime
        XCTAssertEqual(heard, 1.0, accuracy: 1e-6)

        graph.reportConfigurationChange()
        XCTAssertTrue(graph.retired)
        XCTAssertEqual(player.currentTime, heard, accuracy: 1e-6)
        let graphCount = graphs.count
        await deliverChunk()
        XCTAssertEqual(graphs.count, graphCount, "the rest of the take waits for its file")
        XCTAssertFalse(player.isPlaying)
    }

    /// A preview that never played has given its node nothing, so nothing was dropped: it keeps
    /// its graph and plays from it.
    func testAnOutputChangeBeforeThePreviewPlaysKeepsItsGraph() async throws {
        player.pause()
        await deliverChunk()
        XCTAssertFalse(player.isPlaying, "a held take waits for Play")
        let graph = try XCTUnwrap(graphs.last)
        graph.reportConfigurationChange()
        XCTAssertFalse(graph.retired)
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(graph.isNodePlaying)
    }

    /// Regression test: in live mode the playhead timer ticks at 3 Hz (333 ms), while streamed
    /// chunks arrive every ~85-150 ms. Re-arming `startTimer()` on every chunk invalidated the
    /// timer before it ever fired, keeping `currentTime` at 0:00 and `progress` at 0% until
    /// generation completed. Also pins `appendLiveChunk` keeping `.playing` when queued audio
    /// dips below the initial prebuffer threshold while the node is actively playing.
    func testRapidlyArrivingChunksDoNotStarveTheLivePlayheadTimer() async throws {
        let longPrompt = String(repeating: "The morning train left the station on schedule. ", count: 6)
        player.setLivePreviewEstimate(LivePreviewEstimate(text: longPrompt))
        player.prepareStreamingPreview(
            title: "take", shouldAutoPlay: true, generationID: generationID, playbackOperationID: operationID
        )

        let prebuffered = await deliverChunksUntilPlaying()
        XCTAssertTrue(player.isPlaying)
        let graph = try XCTUnwrap(graphs.last)

        // Drain down to a single 1.5 s queued chunk (below the 3.25 s smooth-first prebuffer)
        // while the node continues playing, then deliver a new chunk: phase must stay `.playing`.
        for _ in 0..<max(0, prebuffered - 1) {
            graph.playOldestChunk(seconds: 0.05)
        }
        await settle { player.livePreviewQueueDepth == 1 }
        await deliverChunk()
        XCTAssertEqual(player.livePreviewPhase, .playing)

        // Deliver 10 chunks 80 ms apart (~800 ms, spanning two full 333 ms 3 Hz ticks), advancing
        // the fake graph before each sleep so timer firing order has generous CI/TSan slack.
        for _ in 0..<10 {
            graph.advance(0.08)
            try await Task.sleep(for: .milliseconds(80))
            await deliverChunk()
            XCTAssertEqual(player.livePreviewPhase, .playing)
        }

        XCTAssertGreaterThan(
            player.currentTime, 0.3,
            "the 3 Hz RunLoop timer must fire while chunks arrive every 80 ms"
        )
        XCTAssertGreaterThan(
            player.playbackProgress.progress, 0,
            "the live waveform bar must advance while generation is still in flight"
        )
    }

    private func writeSilentWAV(durationSeconds: TimeInterval) throws -> URL {
        let sampleRate = 8_000.0
        let frameCount = AVAudioFrameCount(durationSeconds * sampleRate)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-preview-test-\(UUID().uuidString).wav")
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        try file.write(from: buffer)
        return url
    }

    /// Regression test: live-preview bar progress scales against the text estimate (floored by
    /// generated duration), never steps backward when chunks extend `duration` or when
    /// `completeStreamingPreview` hands over to a longer final file, glides to its true place
    /// while the audio plays on, and follows a backward `seek(to:)` during the drain at once.
    func testLiveProgressAdvancesMonotonicallyAcrossChunksAndFinalHandoff() async throws {
        let finalWAV = try writeSilentWAV(durationSeconds: 25.0)
        defer { try? FileManager.default.removeItem(at: finalWAV) }

        _ = makeTimedPlayer(outputLatencyFrames: 0)
        player.beginGenerationPlayback(operationID: operationID, mode: .custom)
        // ~16.7-second prompt estimate; chunks arrive much faster than real time.
        let longPrompt = String(repeating: "The morning train left the station on schedule. ", count: 5)
        player.setLivePreviewEstimate(LivePreviewEstimate(text: longPrompt))
        player.prepareStreamingPreview(
            title: "take", shouldAutoPlay: true, generationID: generationID, playbackOperationID: operationID
        )

        _ = await deliverChunksUntilPlaying()
        let graph = try XCTUnwrap(graphs.last)

        var previousProgress = player.playbackProgress.progress
        for _ in 0..<6 {
            graph.advance(0.35)
            player.updatePlaybackProgress()
            let afterTick = player.playbackProgress.progress
            XCTAssertGreaterThan(afterTick, previousProgress, "each heard tick advances the bar")
            previousProgress = afterTick

            // A new 1.5 s chunk arrives faster than real time, extending `duration`.
            await deliverChunk()
            XCTAssertGreaterThanOrEqual(
                player.playbackProgress.progress, previousProgress,
                "a newly arrived chunk must never step the playhead bar backward"
            )
            previousProgress = player.playbackProgress.progress
        }

        // Complete streaming against a 25.0 s final WAV while live buffers are still draining:
        // the bar keeps its place, then glides to the one under the real length.
        let result = GenerationResult(
            audioPath: finalWAV.path,
            durationSeconds: 25.0,
            streamSessionDirectory: nil,
            usedStreaming: true
        )
        player.completeStreamingPreview(
            result: result,
            title: "take",
            shouldAutoPlay: true,
            playbackOperationID: operationID
        )
        XCTAssertEqual(player.playbackProgress.progress, previousProgress, accuracy: 1e-9)

        // The bar moves on, though at less than its normal speed.
        graph.advance(1.5)
        player.updatePlaybackProgress()
        XCTAssertGreaterThan(player.playbackProgress.progress, previousProgress + 0.01)

        // Re-verify backward seek during the post-completion live-buffer drain window: reset a
        // fresh session whose bar still glides and seek backward to 5%.
        let secondOperationID = UUID()
        let secondGenerationID = UUID()
        player.beginGenerationPlayback(operationID: secondOperationID, mode: .custom)
        player.claimGenerationStream(secondGenerationID, operationID: secondOperationID)
        player.setLivePreviewEstimate(LivePreviewEstimate(text: longPrompt))
        player.prepareStreamingPreview(
            title: "take-2", shouldAutoPlay: true, generationID: secondGenerationID, playbackOperationID: secondOperationID
        )
        XCTAssertFalse(player.isPlaying)
        nextFrameOffset = 0
        while !player.isPlaying {
            let chunk = GenerationChunk(
                generationID: secondGenerationID,
                requestID: 2,
                mode: "custom",
                title: "take-2",
                chunkPath: nil,
                isFinal: false,
                chunkDurationSeconds: Self.chunkSeconds,
                cumulativeDurationSeconds: nil,
                streamSessionDirectory: nil,
                previewAudio: StreamingAudioChunk(
                    generationID: secondGenerationID,
                    requestID: 2,
                    sampleRate: Self.sampleRate,
                    frameOffset: nextFrameOffset,
                    frameCount: Self.chunkFrames,
                    pcm16LE: Data(count: Self.chunkFrames * MemoryLayout<Int16>.stride),
                    isFinal: false
                )
            )
            nextFrameOffset += Int64(Self.chunkFrames)
            let before = player.livePreviewQueueDepth
            NotificationCenter.default.post(name: .generationChunkReceived, object: nil, userInfo: ["chunk": chunk])
            await settle { player.livePreviewQueueDepth != before }
        }
        let secondGraph = try XCTUnwrap(graphs.last)
        secondGraph.advance(4.0)
        player.updatePlaybackProgress()
        let heldBeforeSeek = player.playbackProgress.progress
        XCTAssertGreaterThan(heldBeforeSeek, 0.2)

        player.completeStreamingPreview(
            result: result,
            title: "take-2",
            shouldAutoPlay: true,
            playbackOperationID: secondOperationID
        )
        XCTAssertEqual(player.playbackProgress.progress, heldBeforeSeek, accuracy: 1e-9)

        // Seeking backward to 5% while live buffers are still queued switches to the final file
        // with the bar at that exact place. Because autoPlay starts the real
        // AVAudioPlayer immediately, allow bounded forward advancement (e.g. under TSan).
        player.seek(to: 0.05)
        XCTAssertGreaterThanOrEqual(player.playbackProgress.progress, 0.05 - 1e-3)
        XCTAssertLessThan(player.playbackProgress.progress, 0.12)
        XCTAssertLessThan(player.playbackProgress.progress, heldBeforeSeek - 0.05)

        player.stop()
        XCTAssertEqual(player.currentTime, 0, accuracy: 1e-9)
        XCTAssertEqual(player.playbackProgress.progress, 0, accuracy: 1e-9)
    }

    private func completeTake(at url: URL, durationSeconds: TimeInterval) {
        player.completeStreamingPreview(
            result: GenerationResult(
                audioPath: url.path,
                durationSeconds: durationSeconds,
                streamSessionDirectory: nil,
                usedStreaming: true
            ),
            title: "take",
            shouldAutoPlay: true,
            playbackOperationID: operationID
        )
    }

    private func liveItem(generationID: UUID?) -> IOSStudioLivePreviewItem {
        IOSStudioLivePreviewItem(
            voiceName: "Aiden",
            modeLabel: "Built-in Voice",
            mode: .custom,
            transcript: "take",
            waveformSeed: 7,
            estimatedAudioDuration: 2,
            generationID: generationID
        )
    }

    /// A take heard to its end stays at its end when its file takes over, like a file that played
    /// out. The position used to jump back to 0:00. Play starts the take over.
    func testAPreviewHeardToItsEndRestsThereAndPlayStartsItOver() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let length = Double(delivered) * Self.chunkSeconds
        let finalWAV = try writeSilentWAV(durationSeconds: length)
        defer { try? FileManager.default.removeItem(at: finalWAV) }
        let graph = try XCTUnwrap(graphs.last)
        graph.advance(length / 2)
        player.updatePlaybackProgress()
        completeTake(at: finalWAV, durationSeconds: length)
        XCTAssertTrue(player.isLiveStream, "the preview plays on")

        for _ in 0..<delivered { graph.playOldestChunk(seconds: Self.chunkSeconds) }
        await settle { !player.isLiveStream }
        XCTAssertFalse(player.isLiveStream)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentTime, length, accuracy: 1e-3)
        XCTAssertEqual(player.playbackProgress.progress, 1, accuracy: 1e-3)

        player.play()
        // A Mac without a sound output refuses to play, and says so.
        XCTAssertTrue(player.isPlaying || player.playbackError == .couldNotStart)
        if player.isPlaying {
            XCTAssertLessThan(player.currentTime, 0.5, "Play starts a finished take over")
            XCTAssertLessThan(player.playbackProgress.progress, 0.5)
        }
        player.stop()
    }

    /// Pause can land between a line's last sample and the word that it was heard. The line then
    /// rests at its end, and the lines behind it still wait for Play.
    func testALinePausedAfterItsLastSampleKeepsTheLinesBehindIt() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let length = Double(delivered) * Self.chunkSeconds
        let file = try writeSilentWAV(durationSeconds: length)
        defer { try? FileManager.default.removeItem(at: file) }
        completeTake(at: file, durationSeconds: length)
        await announceLine(UUID())
        let graph = try XCTUnwrap(graphs.last)
        for _ in 0..<delivered { graph.playOldestChunk(seconds: Self.chunkSeconds) }
        player.pause()
        await settle { !player.isLiveStream }
        XCTAssertEqual(player.currentFilePath, file.path)
        XCTAssertEqual(player.currentTime, length, accuracy: 1e-3)

        await announceLine(UUID())
        XCTAssertEqual(player.currentFilePath, file.path, "a later line must not push out the waiting one")
        XCTAssertFalse(player.isLiveStream)
        player.dismiss()
    }

    /// The next line of the operation: announced, and its first audio delivered.
    private func announceLine(_ id: UUID) async {
        player.prepareStreamingPreview(
            title: "line", shouldAutoPlay: true, generationID: id, playbackOperationID: operationID
        )
        post([Int16](repeating: 0, count: Self.chunkFrames), at: 0, of: id)
        for _ in 0..<20 { await Task.yield() }
    }

    /// The playhead moves calmly while the engine works, and smoothly once nothing is generated.
    func testThePlayheadTicksSlowlyOnlyWhileAudioIsGenerated() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let length = Double(delivered) * Self.chunkSeconds
        let file = try writeSilentWAV(durationSeconds: length)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(player.desiredTimerInterval, 1.0 / 3.0)
        completeTake(at: file, durationSeconds: length)
        XCTAssertTrue(player.isLiveStream)
        XCTAssertEqual(player.desiredTimerInterval, 0.1)
        player.setLivePreviewEstimate(LivePreviewEstimate(text: "The next take has been submitted."))
        XCTAssertEqual(player.desiredTimerInterval, 1.0 / 3.0)
        player.setLivePreviewEstimate(nil)
        XCTAssertEqual(player.desiredTimerInterval, 0.1)
        await announceLine(UUID())
        XCTAssertEqual(player.desiredTimerInterval, 1.0 / 3.0, "the next line waits")
        player.dismiss()
    }

    /// The real waveform and length arrive together when the take is finished, not at its last sample.
    func testTheFinalWaveformArrivesWhileThePreviewStillPlays() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let length = Double(delivered) * Self.chunkSeconds
        let finalWAV = try writeSilentWAV(durationSeconds: length)
        defer { try? FileManager.default.removeItem(at: finalWAV) }
        XCTAssertTrue(player.waveformSamples.isEmpty)
        XCTAssertEqual(player.durationDisplay, .live)

        completeTake(at: finalWAV, durationSeconds: length)
        XCTAssertEqual(player.durationDisplay, .time(AudioPlayerViewModel.formatTime(length)))
        for _ in 0..<200 where player.waveformSamples.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(player.waveformSamples.isEmpty)
        XCTAssertTrue(player.isLiveStream, "the preview still plays")
        player.dismiss()
        XCTAssertTrue(player.waveformSamples.isEmpty)
    }

    /// Studio went back to its generating bar between a preview that had become the final file and
    /// the saved take: with Auto-play off, and for a take too short to start its preview.
    func testStudioKeepsThePreviewCardWhileTheTakeIsSaved() async throws {
        let coordinator = StudioGenerationCoordinator(mode: .custom)
        let attempt = try XCTUnwrap(coordinator.start(live: liveItem(generationID: generationID)))
        XCTAssertNil(coordinator.liveItem(shownBy: player), "nothing to show before the first audio")
        player.pause()
        await deliverChunk()
        XCTAssertEqual(coordinator.liveItem(shownBy: player)?.generationID, generationID)

        let finalWAV = try writeSilentWAV(durationSeconds: Self.chunkSeconds)
        defer { try? FileManager.default.removeItem(at: finalWAV) }
        completeTake(at: finalWAV, durationSeconds: Self.chunkSeconds)
        XCTAssertFalse(player.isLiveStream, "the file took over at once")
        XCTAssertEqual(
            coordinator.liveItem(shownBy: player)?.generationID, generationID,
            "the card stays while the take is being saved"
        )
        XCTAssertTrue(coordinator.finish(attempt: attempt))
        XCTAssertNil(coordinator.liveItem(shownBy: player))

        // The finished take is still loaded when the next one starts: its card does not come back.
        XCTAssertNotNil(coordinator.start(live: liveItem(generationID: UUID())))
        XCTAssertNil(coordinator.liveItem(shownBy: player))
        // Nor for a part of a batch or a long project, which has no ID of its own.
        XCTAssertFalse(player.presentsPreview(of: nil))

        player.dismiss()
        XCTAssertFalse(player.presentsPreview(of: generationID))
    }

    /// A finished take can still play on when the next one is submitted. It is not the next one's preview.
    func testAnEarlierPreviewIsNotShownAsTheNextTake() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let length = Double(delivered) * Self.chunkSeconds
        let file = try writeSilentWAV(durationSeconds: length)
        defer { try? FileManager.default.removeItem(at: file) }
        completeTake(at: file, durationSeconds: length)
        XCTAssertTrue(player.isLiveStream)
        XCTAssertTrue(player.presentsPreview(of: generationID))

        let coordinator = StudioGenerationCoordinator(mode: .custom)
        XCTAssertNotNil(coordinator.start(live: liveItem(generationID: UUID())))
        XCTAssertNil(coordinator.liveItem(shownBy: player))
        player.dismiss()
    }

    /// The forecast and the real length differ: the bar neither jumps nor stops at the change.
    func testTheBarMovesEvenlyAcrossTheChangeToTheRealLength() async throws {
        let finalWAV = try writeSilentWAV(durationSeconds: 25)
        defer { try? FileManager.default.removeItem(at: finalWAV) }
        _ = await deliverChunksUntilPlaying()
        for _ in 0..<8 { await deliverChunk() }
        let graph = try XCTUnwrap(graphs.last)
        graph.advance(3)
        player.updatePlaybackProgress()
        var previous = player.playbackProgress.progress
        XCTAssertGreaterThan(previous, 3.0 / 25, "the short forecast put the bar ahead")

        completeTake(at: finalWAV, durationSeconds: 25)
        XCTAssertEqual(player.playbackProgress.progress, previous, accuracy: 1e-9)
        for _ in 0..<30 {
            graph.advance(0.25)
            player.updatePlaybackProgress()
            let now = player.playbackProgress.progress
            XCTAssertGreaterThan(now, previous, "the bar used to stand still until the audio caught up")
            XCTAssertLessThanOrEqual(now - previous, 1.5 * 0.25 / 25 + 1e-9)
            previous = now
        }
    }

    /// The engine says that the stream has ended before the file is ready. The length is known from there on.
    func testTheEndOfTheStreamGivesTheLengthWithoutMovingTheBar() async throws {
        let take = try await stream(seconds: 12, forecast: 20, work: 0.4, chunk: 0.32, clock: makeTimedPlayer())
        player.updatePlaybackProgress()
        let shown = player.playbackProgress.progress
        XCTAssertGreaterThan(shown, 0)
        XCTAssertLessThan(shown, player.currentTime / 12, "the long forecast holds the bar back")
        XCTAssertTrue(player.playbackProgress.isLiveStreaming)

        postStreamEnd(of: take.id)
        XCTAssertFalse(player.playbackProgress.isLiveStreaming)
        XCTAssertEqual(player.playbackProgress.progress, shown, accuracy: 1e-9)
        await playOn(take.graph) { !player.isPlaying }
        XCTAssertEqual(player.playbackProgress.progress, 1, accuracy: 1e-3)
        player.dismiss()
    }

    /// A waiting line whose stream has ended starts with its real length.
    func testAPromotedLineWhoseStreamEndedKnowsItsLength() async throws {
        let delivered = await deliverChunksUntilPlaying()
        let next = UUID()
        await announceLine(next)
        postStreamEnd(of: next)
        let graph = try XCTUnwrap(graphs.last)
        XCTAssertTrue(player.playbackProgress.isLiveStreaming)
        for _ in 0..<delivered { graph.playOldestChunk(seconds: Self.chunkSeconds) }
        await settle { !player.playbackProgress.isLiveStreaming }
        XCTAssertTrue(player.isLiveStream, "the waiting line took over")
        XCTAssertFalse(player.playbackProgress.isLiveStreaming)
        XCTAssertEqual(player.duration, Self.chunkSeconds, accuracy: 1e-3)
        player.dismiss()
    }

    /// R321-03: calling `updatePlaybackProgress()` while the heard playhead has not moved
    /// must not trigger a redundant `@Observable` `currentTime` mutation.
    func testUpdatePlaybackProgressSkipsRedundantObservationOnEqualTime() async throws {
        while !player.isPlaying {
            await deliverChunk()
        }
        let graph = try XCTUnwrap(graphs.last)
        graph.advance(1.25)
        player.updatePlaybackProgress()
        XCTAssertEqual(player.currentTime, 1.25, accuracy: 1e-9)

        let mutatedOnEqualTick = Mutex(false)
        withObservationTracking {
            _ = player.currentTime
        } onChange: {
            mutatedOnEqualTick.withLock { $0 = true }
        }
        player.updatePlaybackProgress()
        XCTAssertFalse(
            mutatedOnEqualTick.withLock { $0 },
            "equal-time tick must not emit a redundant Observation change"
        )

        let mutatedOnAdvance = Mutex(false)
        withObservationTracking {
            _ = player.currentTime
        } onChange: {
            mutatedOnAdvance.withLock { $0 = true }
        }
        graph.advance(0.25)
        player.updatePlaybackProgress()
        XCTAssertTrue(
            mutatedOnAdvance.withLock { $0 },
            "advancing heardSeconds must emit an Observation change"
        )
        XCTAssertEqual(player.currentTime, 1.5, accuracy: 1e-9)
        player.stop()
    }

    // MARK: - The start of the output hardware

    /// Submits the take again as Studio does, on an output that starts when the test says so.
    private func submitWithASlowOutput(operationID: UUID? = nil) throws -> FakeLivePreviewGraph {
        holdsEngineStarts = true
        nextFrameOffset = 0
        let operationID = operationID ?? self.operationID
        player.beginGenerationPlayback(operationID: operationID, mode: .custom)
        player.claimGenerationStream(generationID, operationID: operationID)
        player.setLivePreviewEstimate(LivePreviewEstimate(text: "A short take."))
        return try XCTUnwrap(graphs.last)
    }

    /// The window stands still while the output hardware starts on the main actor.
    func testTheOutputStartsBeforeTheFirstSoundAndHoldsNothingUp() async throws {
        player.dismiss()
        graphs = []
        let graph = try submitWithASlowOutput()
        XCTAssertTrue(graph.isStarting, "the hardware starts as soon as the take is submitted")
        for _ in 0..<4 { await deliverChunk() }
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(graph.isRunning, "the player must not start it a second time, on the main actor")
        graph.finishBackgroundStart()
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(graph.isNodePlaying)
        XCTAssertEqual(graph.samples.count, 4 * Self.chunkFrames)
        XCTAssertEqual(graphs.count, 1, "the take plays on the output that was prepared for it")
    }

    func testAPreparedOutputWaitsForThePrebuffer() async throws {
        player.dismiss()
        graphs = []
        let graph = try submitWithASlowOutput()
        graph.finishBackgroundStart()
        XCTAssertTrue(graph.isRunning)
        XCTAssertFalse(player.isPlaying, "nothing has arrived yet")
        _ = await deliverChunksUntilPlaying()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(graphs.count, 1)
    }

    /// A take of its own replaces the one that plays, so its output does not wait for it.
    func testTheNextTakeIsPreparedWhileAnotherOnePlays() async throws {
        _ = await deliverChunksUntilPlaying()
        let playing = try XCTUnwrap(graphs.last)
        let next = try submitWithASlowOutput(operationID: UUID())
        XCTAssertFalse(next === playing)
        XCTAssertTrue(next.isStarting)
        XCTAssertTrue(playing.isNodePlaying, "the take that plays goes on")
    }

    func testAnOutputIsReleasedWhenItsTakeEndsWithoutASound() throws {
        let file = try writeSilentWAV(durationSeconds: 1)
        defer { try? FileManager.default.removeItem(at: file) }
        let operationID = self.operationID
        let ends: [(String, (AudioPlayerViewModel) -> Void)] = [
            ("cancelled", { $0.abortLivePreviewIfNeeded() }),
            ("finished without a stream", { $0.setLivePreviewEstimate(nil) }),
            ("the end of a long text", { $0.finishGenerationPreview(playbackOperationID: operationID) }),
            ("another recording", { $0.playFile(file.path, title: "earlier") }),
            ("dismissed", { $0.dismiss() }),
        ]
        for (name, end) in ends {
            player.dismiss()
            let graph = try submitWithASlowOutput()
            XCTAssertFalse(graph.retired, name)
            end(player)
            XCTAssertTrue(graph.retired, name)
        }
        let count = graphs.count
        player.setLivePreviewEstimate(LivePreviewEstimate(text: "The next line of a dismissed operation."))
        XCTAssertEqual(graphs.count, count, "nobody will hear it, so nothing is prepared")
    }

    func testAPauseWhileTheOutputStartsWins() async throws {
        player.dismiss()
        let graph = try submitWithASlowOutput()
        for _ in 0..<4 { await deliverChunk() }
        player.pause()
        graph.finishBackgroundStart()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(graph.isNodePlaying)
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(graph.samples.count, 4 * Self.chunkFrames)
    }

    func testAnOutputThatDoesNotStartIsReportedAndTriedAgain() async throws {
        player.dismiss()
        let graph = try submitWithASlowOutput()
        for _ in 0..<4 { await deliverChunk() }
        graph.finishBackgroundStart(started: false)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNotNil(player.playbackError)
        await deliverChunk()
        XCTAssertTrue(graph.isStarting)
        graph.finishBackgroundStart()
        XCTAssertTrue(player.isPlaying)
        XCTAssertNil(player.playbackError)
        XCTAssertEqual(graph.samples.count, 5 * Self.chunkFrames)
    }

    /// A line shorter than the prebuffer plays once the next one arrives, also when its output
    /// is not ready yet.
    func testALineWaitingForTheOutputIsNotDroppedForTheNextOne() async throws {
        player.dismiss()
        let graph = try submitWithASlowOutput()
        await deliverChunk()
        XCTAssertFalse(player.isPlaying)
        player.prepareStreamingPreview(
            title: "next", shouldAutoPlay: true, generationID: UUID(), playbackOperationID: operationID
        )
        XCTAssertFalse(graph.retired)
        graph.finishBackgroundStart()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(graph.samples.count, Self.chunkFrames)
    }

    /// Play gave the node its audio, and the stopped engine may have dropped it.
    func testAnOutputChangeWhileTheOutputStartsForPlayRetiresItsGraph() async throws {
        player.dismiss()
        let graph = try submitWithASlowOutput()
        await deliverChunk()
        player.play()
        graph.reportConfigurationChange()
        XCTAssertTrue(graph.retired)
        graph.finishBackgroundStart()
        XCTAssertFalse(player.isPlaying)
    }

    /// A take paused when its result arrives waits in its file, and the output is free.
    func testAPausedTakeReleasesTheOutputWhenItsResultArrives() async throws {
        let take = try await stream(seconds: 4, work: 0.2, chunk: 0.32, clock: makeTimedPlayer())
        player.updatePlaybackProgress()
        player.pause()
        let heard = player.currentTime
        XCTAssertGreaterThan(heard, 0)
        let file = try writeSilentWAV(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: file) }
        complete(take, with: file)
        XCTAssertEqual(take.graph?.retired, true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentTime, heard, accuracy: 0.05)
        XCTAssertTrue(player.presentsPreview(of: take.id), "the card stays")
    }

    /// An engine left running holds the sound output and keeps the Mac from sleeping.
    func testTheOutputIsReleasedWhenTheFileTakesOver() async throws {
        let take = try await stream(seconds: 4, work: 0.2, chunk: 0.32, clock: makeTimedPlayer())
        XCTAssertEqual(take.graph?.isRunning, true)
        let file = try writeSilentWAV(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: file) }
        complete(take, with: file)
        await playOn(take.graph) { !player.isPlaying }
        XCTAssertEqual(take.graph?.retired, true)
    }

    // MARK: - One preview for every speed

    private struct SimulatedTake {
        /// The first chunk's arrival to the first sound; nil when it never started by itself.
        var startedAfter: TimeInterval?
        /// Where in the take the preview stopped, and the audio the player still had then.
        var stops: [(heard: TimeInterval, queuedChunks: Int)] = []
        /// Where the node ran out of audio while it played, and how much had arrived by then.
        var gaps: [(heard: TimeInterval, received: TimeInterval)] = []
        let id: UUID
        let operationID: UUID
        var graph: FakeLivePreviewGraph?
        var samples: [Int16] = []
        var sent = 0
        var chunksAtStart = 0
        var received: [Int16] { Array(samples.prefix(sent)) }
    }

    /// Speech with a pause of a quarter second about every two seconds.
    private static func speech(seconds: TimeInterval, pauses: Bool) -> [Int16] {
        (0..<Int(seconds * Double(sampleRate))).map { frame in
            let phrase = frame % 48_000
            return pauses && phrase >= 42_000 ? Int16(frame % 5) : (frame % 60 < 30 ? 5_000 : -5_000)
        }
    }

    /// Whether the audio around a stop is quiet.
    private static func isPause(at heard: TimeInterval) -> Bool {
        let phrase = Int((heard * Double(sampleRate)).rounded()) % 48_000
        return phrase >= 42_000 || phrase == 0
    }

    /// Streams a take whose generation needs `work` seconds for each second of speech, and lets
    /// the node play in steps of 20 ms, until the last chunk has arrived or, with `untilStopped`,
    /// until the preview stops. `forecast` is the length its text suggests, when that is not its
    /// real one.
    private func stream(
        seconds: TimeInterval, forecast: TimeInterval? = nil, work: Double, chunk: TimeInterval, pauses: Bool = true,
        stall: (after: TimeInterval, seconds: TimeInterval)? = nil, untilStopped: Bool = false,
        playsBeforeFirstChunk: Bool = false, measured: Bool = false, clock: SimulatedClock
    ) async throws -> SimulatedTake {
        let id = UUID()
        let operation = UUID()
        player.beginGenerationPlayback(operationID: operation, mode: .custom)
        player.setLivePreviewEstimate(
            LivePreviewEstimate(text: String(repeating: "word ", count: Int(((forecast ?? seconds) * 2.45).rounded())))
        )
        player.prepareStreamingPreview(
            title: "take", shouldAutoPlay: true, generationID: id, playbackOperationID: operation
        )
        if playsBeforeFirstChunk { player.play() }
        if measured { await timeline.recordSubmitted(id: id, mode: "custom") }
        var take = SimulatedTake(id: id, operationID: operation)
        take.samples = Self.speech(seconds: seconds, pauses: pauses)
        let first = clock.seconds
        var arrival = first
        var sent = 0
        var heardFrames = 0
        var steps = 0
        var chunks = 0
        var wasPlaying = false
        while sent < take.samples.count {
            if clock.seconds >= arrival {
                let size = min(Int((sent == 0 ? 0.32 : chunk) * Double(Self.sampleRate)), take.samples.count - sent)
                let durationBefore = player.duration
                post(Array(take.samples[sent..<(sent + size)]), at: sent, of: id)
                await settle { player.duration > durationBefore }
                sent += size
                chunks += 1
                arrival += chunk * work
                if let stall, Double(sent) / Double(Self.sampleRate) > stall.after,
                   Double(sent - size) / Double(Self.sampleRate) <= stall.after {
                    arrival += stall.seconds
                }
                if player.isPlaying, take.startedAfter == nil {
                    take.startedAfter = clock.seconds - first
                    take.chunksAtStart = chunks
                }
            }
            wasPlaying = player.isPlaying
            clock.seconds += 0.02
            steps += 1
            // The playhead ticks three times a second.
            if wasPlaying, steps.isMultiple(of: 17) { player.updatePlaybackProgress() }
            let emptyBefore = graphs.last?.emptyFrames ?? 0
            heardFrames += graphs.last?.render(frames: 480, sampleRate: Double(Self.sampleRate)) ?? 0
            let heard = Double(heardFrames) / Double(Self.sampleRate)
            if wasPlaying, take.startedAfter != nil, graphs.last?.emptyFrames != emptyBefore,
               take.gaps.last?.heard != heard {
                take.gaps.append((heard, Double(sent) / Double(Self.sampleRate)))
            }
            for _ in 0..<6 { await Task.yield() }
            if wasPlaying, !player.isPlaying {
                take.stops.append((heard, player.livePreviewQueueDepth))
                if untilStopped { break }
            }
        }
        take.graph = graphs.last
        take.sent = sent
        return take
    }

    private func post(_ samples: [Int16], at offset: Int, of id: UUID) {
        let audio = StreamingAudioChunk(
            generationID: id,
            requestID: 1,
            sampleRate: Self.sampleRate,
            frameOffset: Int64(offset),
            frameCount: samples.count,
            pcm16LE: samples.reduce(into: Data(capacity: samples.count * 2)) { data, sample in
                let bits = UInt16(bitPattern: sample)
                data.append(UInt8(bits & 0xFF))
                data.append(UInt8(bits >> 8))
            },
            isFinal: false
        )
        let chunk = GenerationChunk(
            generationID: id,
            requestID: 1,
            mode: "custom",
            title: "take",
            chunkPath: nil,
            isFinal: false,
            chunkDurationSeconds: Double(samples.count) / Double(Self.sampleRate),
            cumulativeDurationSeconds: nil,
            streamSessionDirectory: nil,
            previewAudio: audio
        )
        NotificationCenter.default.post(name: .generationChunkReceived, object: nil, userInfo: ["chunk": chunk])
    }

    /// The engine's word that a stream has ended, seconds before the result on a slow device.
    private func postStreamEnd(of id: UUID) {
        let end = GenerationChunk(
            generationID: id, requestID: 1, mode: "custom", title: "take", chunkPath: nil, isFinal: true,
            chunkDurationSeconds: 0, cumulativeDurationSeconds: nil, streamSessionDirectory: nil
        )
        NotificationCenter.default.post(name: .generationChunkReceived, object: nil, userInfo: ["chunk": end])
    }

    private func complete(_ take: SimulatedTake, with file: URL) {
        player.completeStreamingPreview(
            result: GenerationResult(
                audioPath: file.path, durationSeconds: Double(take.samples.count) / Double(Self.sampleRate),
                streamSessionDirectory: nil, usedStreaming: true
            ),
            title: "take",
            shouldAutoPlay: true,
            playbackOperationID: take.operationID
        )
    }

    /// What a benchmark reads about the playback of a measured take.
    private func evidence(of take: SimulatedTake) async throws -> GenerationTelemetryRecord {
        await timeline.recordCompleted(
            id: take.id, mode: "custom", usedStreaming: true, finishReason: "completed", summary: nil
        )
        return try XCTUnwrap(records.rows.withLock { $0.last })
    }

    /// Plays what the node has, until `condition` holds.
    private func playOn(_ graph: FakeLivePreviewGraph?, until condition: () -> Bool) async {
        for _ in 0..<3_000 where !condition() {
            _ = graph?.render(frames: 480, sampleRate: Double(Self.sampleRate))
            for _ in 0..<6 { await Task.yield() }
        }
    }

    /// A player whose chunks are timed by the test. Its output reports 0.2 s late, as over Bluetooth.
    private func makeTimedPlayer(outputLatencyFrames: Int = 4_800) -> SimulatedClock {
        let clock = SimulatedClock()
        self.clock = clock
        player = AudioPlayerViewModel(
            livePlayback: LiveStreamingPlaybackEngine { [weak self] _ in
                let graph = FakeLivePreviewGraph()
                graph.outputLatencyFrames = outputLatencyFrames
                graph.holdsBackgroundStart = self?.holdsEngineStarts ?? false
                self?.graphs.append(graph)
                return graph
            },
            uptime: { clock.seconds },
            timeline: timeline
        )
        return clock
    }

    func testAFastDeviceStartsAlmostAtOnceAndNeverStops() async throws {
        for work in [0.2, 0.41] {
            let clock = makeTimedPlayer()
            let first = try await stream(seconds: 12, work: work, chunk: 0.32, clock: clock)
            XCTAssertLessThan(try XCTUnwrap(first.startedAfter), 0.6, "work \(work)")
            XCTAssertTrue(first.stops.isEmpty)
            let whole = FakeLivePreviewGraph.Scheduled.audio(frames: 7_680)
            XCTAssertEqual(first.graph?.scheduled.dropLast().allSatisfy { $0 == whole }, true, "no chunk is cut")
            XCTAssertEqual(first.graph?.samples, first.samples)

            // The next take knows the device: it starts from its second chunk.
            let second = try await stream(seconds: 12, work: work, chunk: 0.32, clock: clock)
            XCTAssertEqual(try XCTUnwrap(second.startedAfter), 0.32 * work, accuracy: 0.03, "work \(work)")
            XCTAssertTrue(second.stops.isEmpty)
        }
    }

    func testADeviceNearRealTimeStartsEarlyAndNeverStops() async throws {
        for (work, latest) in [(0.6, 1.0), (0.8, 1.6), (0.95, 4.0)] {
            let take = try await stream(seconds: 16, work: work, chunk: 0.64, clock: makeTimedPlayer())
            XCTAssertLessThan(try XCTUnwrap(take.startedAfter), latest, "work \(work)")
            XCTAssertTrue(take.stops.isEmpty, "work \(work)")
        }
    }

    func testASlowDevicePlaysAShortTakeWithoutAStop() async throws {
        for work in [1.1, 1.45, 1.8] {
            let take = try await stream(seconds: 9, work: work, chunk: 0.64, clock: makeTimedPlayer())
            XCTAssertTrue(take.stops.isEmpty, "work \(work)")
            XCTAssertLessThan(try XCTUnwrap(take.startedAfter), 9 * work, "work \(work): before generation ends")
        }
    }

    func testASlowDeviceStopsALongTakeOnlyInPausesOfTheSpeech() async throws {
        for (work, chunk) in [(1.45, 0.32), (1.45, 0.64), (1.8, 0.64)] {
            let take = try await stream(seconds: 60, work: work, chunk: chunk, clock: makeTimedPlayer())
            XCTAssertNotNil(take.startedAfter)
            XCTAssertFalse(take.stops.isEmpty, "work \(work): 12 s of audio cannot cover this take")
            XCTAssertLessThanOrEqual(take.stops.count, 3)
            for stop in take.stops {
                XCTAssertTrue(Self.isPause(at: stop.heard), "work \(work), chunk \(chunk): stopped at \(stop.heard) s")
            }
            let played = try XCTUnwrap(take.graph?.samples)
            XCTAssertEqual(played, Array(take.samples.prefix(played.count)), "cutting loses and repeats nothing")
        }
    }

    /// Speech without a pause, or a chunk that comes seconds late, must not leave audio unplayed.
    func testThePreviewNeverStopsInAPhraseWithAudioLeft() async throws {
        let steady = try await stream(
            seconds: 60, work: 1.45, chunk: 0.64, pauses: false, clock: makeTimedPlayer()
        )
        XCTAssertFalse(steady.stops.isEmpty)
        XCTAssertTrue(steady.stops.allSatisfy { $0.queuedChunks == 0 })

        for (after, pauses) in [(16.0, true), (22, true), (28, true), (16, false), (19, false), (22, false), (25, false)] {
            let take = try await stream(
                seconds: 45, work: 1.45, chunk: 0.64, pauses: pauses, stall: (after, 6), clock: makeTimedPlayer()
            )
            XCTAssertFalse(take.gaps.isEmpty, "6 s without a chunk cannot go unheard")
            for gap in take.gaps where !(pauses && Self.isPause(at: gap.heard)) {
                XCTAssertEqual(gap.heard, gap.received, accuracy: 0.03, "stall after \(after) s: a gap at \(gap.heard) s")
            }
        }
    }

    /// A long take on a slow device, playing, with its last phrase kept back.
    private func streamKeepingAudioBack() async throws -> SimulatedTake {
        let take = try await stream(seconds: 25, forecast: 60, work: 1.8, chunk: 0.64, clock: makeTimedPlayer())
        XCTAssertTrue(player.isPlaying)
        XCTAssertLessThan(try XCTUnwrap(take.graph).samples.count, take.samples.count)
        return take
    }

    /// The same take, stopped in a pause of the speech with its next phrase kept back.
    private func streamUntilStopped() async throws -> SimulatedTake {
        let take = try await stream(
            seconds: 60, work: 1.8, chunk: 0.64, untilStopped: true, clock: makeTimedPlayer()
        )
        XCTAssertFalse(player.isPlaying)
        XCTAssertGreaterThan(player.livePreviewQueueDepth, 0)
        XCTAssertLessThan(try XCTUnwrap(take.graph).samples.count, take.sent)
        return take
    }

    func testTheEndOfTheStreamReleasesTheAudioKeptBack() async throws {
        let playing = try await streamKeepingAudioBack()
        postStreamEnd(of: playing.id)
        await settle { playing.graph?.samples.count == playing.samples.count }
        XCTAssertEqual(playing.graph?.samples, playing.samples, "the last phrase does not wait for the result")
        XCTAssertTrue(player.isPlaying)

        let stopped = try await streamUntilStopped()
        postStreamEnd(of: stopped.id)
        await settle { player.isPlaying }
        XCTAssertTrue(player.isPlaying, "nothing more comes, so there is nothing to wait for")
        XCTAssertEqual(stopped.graph?.samples, stopped.received)
    }

    func testAShortTakeOfASlowDeviceStartsWhenItsStreamEnds() async throws {
        let take = try await stream(seconds: 2, work: 1.8, chunk: 0.64, clock: makeTimedPlayer())
        XCTAssertNil(take.startedAfter)
        postStreamEnd(of: take.id)
        await settle { player.isPlaying }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(take.graph?.samples, take.samples)
    }

    func testTheEndOfTheStreamRespectsAPause() async throws {
        let take = try await streamKeepingAudioBack()
        player.pause()
        let length = player.duration
        postStreamEnd(of: take.id)
        await settle { false }
        XCTAssertFalse(player.isPlaying, "only Play ends a pause")
        XCTAssertEqual(player.duration, length)
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(take.graph?.samples, take.samples)
    }

    /// Marking and checking the file can take longer than the last audio lasts.
    func testATakeHeardToItsEndBeforeItsResultWasNotInterrupted() async throws {
        let take = try await stream(seconds: 12, work: 0.8, chunk: 0.64, measured: true, clock: makeTimedPlayer())
        postStreamEnd(of: take.id)
        await playOn(take.graph) { !player.isPlaying }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.livePreviewPhase, .finalizing)
        XCTAssertEqual(player.currentTime, 12, accuracy: 0.001)
        XCTAssertEqual(player.livePreviewQueueDepth, 0)
        XCTAssertEqual(take.graph?.samples, take.samples)
        let evidence = try await evidence(of: take)
        XCTAssertEqual(evidence.counters["playbackUnderruns"], 0)
        XCTAssertEqual(evidence.counters["playbackStartBufferedChunks"], take.chunksAtStart)
    }

    func testAStopOfTheSpeechIsAnUnderrunOfTheNode() async throws {
        let take = try await stream(seconds: 60, work: 1.8, chunk: 0.64, measured: true, clock: makeTimedPlayer())
        XCTAssertFalse(take.stops.isEmpty)
        XCTAssertTrue(take.stops.allSatisfy { $0.queuedChunks > 0 }, "the next phrase waits at each stop")
        let evidence = try await evidence(of: take)
        XCTAssertEqual(evidence.counters["playbackUnderruns"], take.stops.count)
        XCTAssertEqual(evidence.counters["playbackStartBufferedChunks"], take.chunksAtStart)
    }

    func testThePlayerMayBeReleasedOnABackgroundThread() async {
        weak var released: AudioPlayerViewModel?
        let lastUse: Task<Void, Never>
        do {
            let extra = AudioPlayerViewModel()
            released = extra
            lastUse = Task.detached {
                try? await Task.sleep(for: .milliseconds(50))
                withExtendedLifetime(extra) {}
            }
        }
        await lastUse.value
        await settle { released == nil }
        XCTAssertNil(released)
    }

    /// Play in the seconds between the last sound and the file plays the take again.
    func testPlayAfterTheLastSoundReplaysTheTakeFromItsFile() async throws {
        let file = try writeSilentWAV(durationSeconds: 4)
        defer { try? FileManager.default.removeItem(at: file) }
        enum Request: CaseIterable { case none, play, playThenPause }
        for request in Request.allCases {
            let take = try await stream(seconds: 4, work: 0.4, chunk: 0.32, clock: makeTimedPlayer())
            postStreamEnd(of: take.id)
            await playOn(take.graph) { !player.isPlaying }
            if request != .none { player.play() }
            XCTAssertFalse(player.isPlaying, "there is no sound before the file is here")
            if request == .playThenPause { player.pause() }
            complete(take, with: file)
            // A Mac without a sound output refuses to play, and says so.
            XCTAssertEqual(
                player.isPlaying || player.playbackError == .couldNotStart, request == .play, "\(request)"
            )
            if request == .play {
                XCTAssertLessThan(player.currentTime, 1, "the take starts over")
            } else {
                XCTAssertEqual(player.currentTime, 4, accuracy: 0.01, "\(request): a heard take rests at its end")
            }
            player.stop()
        }
    }

    func testTheResultReleasesTheAudioKeptBack() async throws {
        let file = try writeSilentWAV(durationSeconds: 25)
        defer { try? FileManager.default.removeItem(at: file) }
        let playing = try await streamKeepingAudioBack()
        complete(playing, with: file)
        XCTAssertEqual(playing.graph?.samples, playing.samples)

        let stopped = try await streamUntilStopped()
        complete(stopped, with: file)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(stopped.graph?.samples, stopped.received)
    }

    func testPlayReleasesEverythingThatIsThere() async throws {
        // Before the first sound.
        let early = try await stream(seconds: 6.4, forecast: 60, work: 1.8, chunk: 0.64, clock: makeTimedPlayer())
        XCTAssertNil(early.startedAfter, "6 s of audio are not enough for a minute at this speed")
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(early.graph?.samples, early.samples)

        // After a pause by the listener.
        let paused = try await streamKeepingAudioBack()
        player.pause()
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(paused.graph?.samples, paused.samples)

        // After a stop.
        let stopped = try await streamUntilStopped()
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(stopped.graph?.samples, stopped.received)
    }

    func testPlayBeforeTheFirstChunkDoesNotSilenceTheTake() async throws {
        let take = try await stream(
            seconds: 12, work: 0.4, chunk: 0.32, playsBeforeFirstChunk: true, clock: makeTimedPlayer()
        )
        XCTAssertLessThan(try XCTUnwrap(take.startedAfter), 1)
        XCTAssertTrue(take.stops.isEmpty)
        XCTAssertEqual(take.graph?.samples, take.samples)
    }

    /// The next take of a batch or a long text means that the stream before it has ended.
    func testTheNextTakeOfAnOperationLosesNothingThatWasKeptBack() async throws {
        enum State: CaseIterable { case playing, paused, stopped }
        for state in State.allCases {
            let first = state == .stopped ? try await streamUntilStopped() : try await streamKeepingAudioBack()
            if state == .paused { player.pause() }
            let nextID = UUID()
            player.setLivePreviewEstimate(LivePreviewEstimate(text: String(repeating: "word ", count: 150)))
            player.prepareStreamingPreview(
                title: "next", shouldAutoPlay: true, generationID: nextID, playbackOperationID: first.operationID
            )
            XCTAssertEqual(first.graph?.samples, first.received, "\(state)")
            XCTAssertEqual(player.isPlaying, state != .paused, "\(state)")
            if state == .paused { player.play() }

            // The next take waits, complete and too short for a start buffer, and plays once the
            // first one has ended. The engine was as slow with it.
            let next = Self.speech(seconds: 6.4, pauses: true)
            for start in stride(from: 0, to: next.count, by: 15_360) {
                post(Array(next[start..<(start + 15_360)]), at: start, of: nextID)
                clock.seconds += 0.64 * 1.8
            }
            postStreamEnd(of: nextID)
            for _ in 0..<50 { await Task.yield() }
            XCTAssertTrue(graphs.last === first.graph, "\(state): the first take is not cut off")
            await playOn(first.graph) { graphs.last !== first.graph }
            XCTAssertEqual(graphs.last?.samples, next, "\(state)")
            XCTAssertTrue(player.isPlaying, "\(state): its stream has ended, so 6.4 s are enough")
        }
    }

    /// Real takes run from two thirds to a third more than their forecast.
    func testATakeThatOutlastsItsForecastStillStopsOnlyInPauses() async throws {
        for (seconds, forecast, work) in [(60.0, 45.0, 1.45), (60, 45, 1.3), (40, 60, 1.45)] {
            let take = try await stream(
                seconds: seconds, forecast: forecast, work: work, chunk: 0.64, clock: makeTimedPlayer()
            )
            XCTAssertFalse(take.stops.isEmpty, "forecast \(forecast), work \(work)")
            for stop in take.stops {
                XCTAssertTrue(Self.isPause(at: stop.heard), "forecast \(forecast): stopped at \(stop.heard) s")
            }
        }
    }
}

private final class EvidenceRecords: Sendable {
    let rows = Mutex<[GenerationTelemetryRecord]>([])
}

@MainActor
private final class SimulatedClock {
    var seconds: TimeInterval = 100
}
