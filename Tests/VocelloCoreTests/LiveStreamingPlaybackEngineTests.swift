import AVFoundation
import XCTest

/// The live preview's audio graph without audio hardware (RF-61, audit findings A2, A3 and T9).
/// The node's clock follows what `AVAudioPlayerNode` was measured to do on macOS 27.2: it runs
/// only while the node plays, a pause keeps it, and a stop returns it to zero.
@MainActor
final class FakeLivePreviewGraph: LivePreviewAudioGraph {
    enum Scheduled: Equatable {
        case audio(frames: AVAudioFrameCount)
        case silence(frames: AVAudioFrameCount)
    }

    private(set) var scheduled: [Scheduled] = []
    /// The scheduled 16-bit audio, without the silences.
    private(set) var samples: [Int16] = []
    private(set) var isNodePlaying = false
    private(set) var isRunning = false
    private(set) var retired = false
    var isIntact = true
    private var clock: TimeInterval = 0
    private var configurationHandler: (@MainActor () -> Void)?
    /// What the node still has to play, in the order it was scheduled.
    private var queue: [(frames: Int, onPlayedBack: (@Sendable () -> Void)?)] = []
    private var playedFramesOfHead = 0
    /// A real output reports a buffer as played only after its latency.
    var outputLatencyFrames = 0
    private var renderedFrames = 0
    /// Frames the node played with nothing scheduled, not even a silence.
    private(set) var emptyFrames = 0
    private var playedBack: [(due: Int, report: @Sendable () -> Void)] = []

    var nodeSeconds: TimeInterval? { isNodePlaying ? clock : nil }

    func schedule(_ buffer: AVAudioPCMBuffer, onPlayedBack: (@Sendable () -> Void)?) {
        // The engine queues its leading silence without a completion; every chunk has one.
        scheduled.append(
            onPlayedBack == nil ? .silence(frames: buffer.frameLength) : .audio(frames: buffer.frameLength)
        )
        queue.append((Int(buffer.frameLength), onPlayedBack))
        if onPlayedBack != nil, let data = unsafe buffer.int16ChannelData?[0] {
            unsafe samples.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        }
    }

    /// The node plays its oldest queued chunk to the end: the clock advances by its length and
    /// its completion fires, as AVFAudio does off the main actor.
    func playOldestChunk(seconds: TimeInterval) {
        guard isNodePlaying, let chunk = queue.firstIndex(where: { $0.onPlayedBack != nil }) else { return }
        clock += seconds
        let onPlayedBack = queue[chunk].onPlayedBack
        queue.removeFirst(chunk + 1)
        onPlayedBack?()
    }

    /// Render time passes and the node plays its queue frame by frame, silence included. Its
    /// clock runs on when the queue is empty. Returns the frames of audio it played.
    func render(frames: Int, sampleRate: Double) -> Int {
        guard isNodePlaying else { return 0 }
        clock += Double(frames) / sampleRate
        renderedFrames += frames
        var remaining = frames
        var audio = 0
        while remaining > 0, let head = queue.first {
            let played = min(remaining, head.frames - playedFramesOfHead)
            remaining -= played
            playedFramesOfHead += played
            if head.onPlayedBack != nil { audio += played }
            if playedFramesOfHead == head.frames {
                queue.removeFirst()
                playedFramesOfHead = 0
                if let report = head.onPlayedBack {
                    playedBack.append((renderedFrames + outputLatencyFrames, report))
                }
            }
        }
        emptyFrames += remaining
        while let next = playedBack.first, next.due <= renderedFrames {
            playedBack.removeFirst()
            next.report()
        }
        return audio
    }

    func startIfNeeded() throws { isRunning = true }

    /// A background start finishes at once unless a test holds it.
    var holdsBackgroundStart = false
    private var finishStart: (@MainActor (Bool) -> Void)?
    var isStarting: Bool { finishStart != nil }

    func startInBackground(onFinish: @escaping @MainActor (Bool) -> Void) {
        guard !isStarting else { return }
        finishStart = onFinish
        if !holdsBackgroundStart { finishBackgroundStart() }
    }

    func finishBackgroundStart(started: Bool = true) {
        guard let onFinish = finishStart else { return }
        finishStart = nil
        isRunning = started
        onFinish(started)
    }

    func playNode() { isNodePlaying = true }

    func pauseNode() { isNodePlaying = false }

    func stopNodeAndReset() {
        isNodePlaying = false
        clock = 0
        scheduled.removeAll()
        queue.removeAll()
        playedBack.removeAll()
        playedFramesOfHead = 0
    }

    func observeConfigurationChange(_ handler: @escaping @MainActor () -> Void) {
        configurationHandler = handler
    }

    func stopObservingConfigurationChange() { configurationHandler = nil }

    func retire() {
        retired = true
        finishStart = nil
        isRunning = false
        isNodePlaying = false
    }

    /// Render time passes: the node's clock advances only while it plays.
    func advance(_ seconds: TimeInterval) {
        if isNodePlaying { clock += seconds }
    }

    /// The output hardware changed under this graph. A retired graph can still say so, late.
    func reportConfigurationChange() { configurationHandler?() }
}

@MainActor
final class LiveStreamingPlaybackEngineTests: XCTestCase {
    private static let sampleRate = 24_000.0

    private func makeEngine() -> (LiveStreamingPlaybackEngine, () -> [FakeLivePreviewGraph]) {
        var graphs: [FakeLivePreviewGraph] = []
        let engine = LiveStreamingPlaybackEngine { _ in
            let graph = FakeLivePreviewGraph()
            graphs.append(graph)
            return graph
        }
        return (engine, { graphs })
    }

    private func format() throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1))
    }

    private func enqueue(seconds: TimeInterval, on engine: LiveStreamingPlaybackEngine) throws {
        let frames = AVAudioFrameCount(seconds * Self.sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format(), frameCapacity: frames))
        buffer.frameLength = frames
        engine.enqueue(buffer, chunkAudioSeconds: seconds, sessionID: "take") { _ in }
        engine.releaseAll()
    }

    // MARK: - Audio kept back for a pause

    /// One second of 16-bit audio whose samples count up, so a cut shows what each part holds.
    private func hold(on engine: LiveStreamingPlaybackEngine, pauseAt frame: Int? = nil) throws {
        let format = try streamFormat()
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = 24_000
        let samples = try unsafe XCTUnwrap(buffer.int16ChannelData?[0])
        for index in 0..<24_000 { unsafe samples[index] = Int16(index) }
        engine.enqueue(buffer, chunkAudioSeconds: 1, lastPauseFrame: frame, sessionID: "take") { _ in }
    }

    private func streamFormat() throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Self.sampleRate, channels: 1, interleaved: false
        ))
    }

    /// A take that arrives at half the speed it plays.
    private func slowSupply() throws -> LivePreviewSupply {
        try XCTUnwrap(LivePreviewSupply(
            pace: 0.5, trust: 0.9, chunkSeconds: 0.32, receivedSeconds: 3, estimatedSeconds: 60
        ))
    }

    func testAudioAfterTheLastPauseStaysBackAndNoFrameIsLost() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try streamFormat())
        let graph = try XCTUnwrap(graphs().first)
        try hold(on: engine, pauseAt: 6_000)
        try hold(on: engine, pauseAt: 18_000)
        try hold(on: engine)
        XCTAssertEqual(graph.scheduled, [], "nothing reaches the node before a release")
        XCTAssertEqual(engine.queuedCount, 3)
        XCTAssertEqual(engine.queuedAudioSeconds, 3, accuracy: 1e-9)

        engine.releaseThroughLastPause(supply: try slowSupply())
        XCTAssertEqual(graph.scheduled, [.audio(frames: 24_000), .audio(frames: 18_000)])
        XCTAssertTrue(engine.scheduledAudioEndsInPause)
        XCTAssertEqual(engine.scheduledCount, 2)
        XCTAssertEqual(engine.heldSeconds, 1.25, accuracy: 1e-9)
        XCTAssertEqual(engine.queuedAudioSeconds, 3, accuracy: 1e-9)

        engine.releaseThroughLastPause(supply: try slowSupply())
        XCTAssertEqual(graph.scheduled.count, 2, "without a new pause the rest stays")

        engine.releaseAll()
        XCTAssertEqual(
            graph.scheduled,
            [.audio(frames: 24_000), .audio(frames: 18_000), .audio(frames: 6_000), .audio(frames: 24_000)]
        )
        XCTAssertEqual(graph.samples, (0..<3).flatMap { _ in (0..<24_000).map { Int16($0) } })
        XCTAssertFalse(engine.scheduledAudioEndsInPause)
        XCTAssertEqual(engine.heldSeconds, 0)
        XCTAssertEqual(engine.queuedAudioSeconds, 3, accuracy: 1e-9)
    }

    func testAPauseAtTheStartOfAChunkCutsNothing() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try streamFormat())
        let graph = try XCTUnwrap(graphs().first)
        for _ in 0..<2 { try hold(on: engine) }
        try hold(on: engine, pauseAt: 0)
        engine.releaseThroughLastPause(supply: try slowSupply())
        XCTAssertEqual(graph.scheduled, [.audio(frames: 24_000), .audio(frames: 24_000)])
        XCTAssertTrue(engine.scheduledAudioEndsInPause)
        engine.releaseAll()
        XCTAssertEqual(graph.scheduled.last, .audio(frames: 24_000))
    }

    func testAudioIsNotKeptBackWhereThatWouldStopThePlayback() throws {
        // Nothing to play without it.
        let (idle, idleGraphs) = makeEngine()
        idle.configure(with: try streamFormat())
        try hold(on: idle)
        idle.releaseThroughLastPause(supply: try slowSupply())
        XCTAssertEqual(try XCTUnwrap(idleGraphs().first).scheduled.count, 1)

        // The node would run dry in the middle of a phrase before the next chunk.
        try hold(on: idle)
        idle.releaseThroughLastPause(supply: try slowSupply())
        XCTAssertEqual(idle.heldSeconds, 0)

        // Enough left to play: the next chunk may still bring a pause.
        for _ in 0..<2 { try hold(on: idle) }
        idle.releaseAll()
        try hold(on: idle)
        idle.releaseThroughLastPause(supply: try slowSupply())
        XCTAssertEqual(idle.heldSeconds, 1, accuracy: 1e-9)

        // No pause for a long time.
        for _ in 0..<4 { try hold(on: idle) }
        idle.releaseThroughLastPause(supply: try slowSupply())
        XCTAssertEqual(idle.heldSeconds, 0)
        XCTAssertFalse(idle.scheduledAudioEndsInPause)
    }

    func testUnplayedAudioFollowsTheNodesClock() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try streamFormat())
        let graph = try XCTUnwrap(graphs().first)
        for _ in 0..<2 { try hold(on: engine) }
        engine.releaseAll()
        try hold(on: engine)
        engine.playNode()
        graph.advance(0.75)
        XCTAssertEqual(engine.queuedAudioSeconds, 3, accuracy: 1e-9)
        XCTAssertEqual(engine.unplayedSeconds, 2.25, accuracy: 1e-9)
        engine.resetBookkeeping()
        XCTAssertEqual(engine.queuedCount, 0)
        XCTAssertEqual(engine.unplayedSeconds, 0)
    }

    func testAUserPauseKeepsTheQueueAndThePlayhead() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try format())
        let graph = try XCTUnwrap(graphs().first)
        for _ in 0..<3 { try enqueue(seconds: 1, on: engine) }
        try engine.startEngineIfNeeded()
        engine.playNode()
        graph.advance(1.5)
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 1.5, accuracy: 1e-9)

        engine.pauseNode()
        graph.advance(4)
        XCTAssertNil(engine.heardSeconds, "a paused node has no clock to read; the owner keeps its last position")

        engine.playNode()
        // The regression: the owner added the heard position on resume, and the playhead read 3.0.
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 1.5, accuracy: 1e-9)
        graph.advance(0.5)
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 2.0, accuracy: 1e-9)
        XCTAssertEqual(
            graph.scheduled,
            Array(repeating: .audio(frames: 24_000), count: 3),
            "a resume with audio queued schedules nothing"
        )
        XCTAssertEqual(engine.scheduledCount, 3)
    }

    func testAnUnderrunQueuesItsSilenceAheadOfTheAudioThatFollows() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try format())
        let graph = try XCTUnwrap(graphs().first)
        for _ in 0..<2 { try enqueue(seconds: 1, on: engine) }
        try engine.startEngineIfNeeded()
        engine.playNode()
        graph.advance(2)
        engine.drainCompletedBuffer()
        engine.drainCompletedBuffer()
        XCTAssertEqual(engine.scheduledCount, 0)
        // The completion reaches the main actor a little after the audio ended, and the node's
        // clock ran on meanwhile.
        graph.advance(0.08)

        engine.holdForUnderrun()
        XCTAssertFalse(engine.isNodePlaying)
        let silence = FakeLivePreviewGraph.Scheduled.silence(frames: LiveStreamingPlaybackEngine.leadingSilenceFrames)
        XCTAssertEqual(graph.scheduled.last, silence)

        try enqueue(seconds: 1, on: engine)
        XCTAssertEqual(
            graph.scheduled.suffix(2),
            [silence, .audio(frames: 24_000)],
            "the silence leads the audio that follows the underrun, never trails audio already queued"
        )

        engine.playNode()
        let silenceSeconds = Double(LiveStreamingPlaybackEngine.leadingSilenceFrames) / Self.sampleRate
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 2.0, accuracy: 1e-9, "never below what was played")
        graph.advance(silenceSeconds)
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 2.0, accuracy: 1e-9)
        graph.advance(0.5)
        XCTAssertEqual(
            try XCTUnwrap(engine.heardSeconds), 2.5, accuracy: 1e-9,
            "neither the idle clock time nor the silence counts as heard audio"
        )
    }

    /// The one test on a real output, with silence. It is skipped on a Mac without one.
    func testARealOutputStartsWithoutHoldingUpTheMainActor() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Self.sampleRate, channels: 1, interleaved: false
        ))
        let probe = AVAudioEngine()
        let outputRate = probe.outputNode.outputFormat(forBus: 0).sampleRate
        withExtendedLifetime(probe) {}
        try XCTSkipIf(outputRate == 0, "no sound output")
        let graph = AVLivePreviewAudioGraph(format: format)
        var reports: [Bool] = []
        let clock = ContinuousClock()
        let begun = clock.now
        let asked = clock.measure {
            graph.startInBackground { reports.append($0) }
            XCTAssertTrue(graph.isStarting)
            XCTAssertTrue(graph.isIntact)
            XCTAssertFalse(graph.isRunning)
            XCTAssertFalse(graph.isNodePlaying)
            XCTAssertNil(graph.nodeSeconds)
            graph.pauseNode()
        }
        for _ in 0..<5_000 where graph.isStarting { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertLessThan(asked * 2, begun.duration(to: clock.now), "nothing may wait for the start")
        try XCTSkipIf(reports == [false], "the sound output of this Mac does not start")
        XCTAssertEqual(reports, [true])
        XCTAssertTrue(graph.isRunning)
        graph.playNode()
        XCTAssertTrue(graph.isNodePlaying)
        graph.retire()
        XCTAssertFalse(graph.isRunning)

        let cancelled = AVLivePreviewAudioGraph(format: format)
        cancelled.startInBackground { reports.append($0) }
        cancelled.retire()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(reports, [true], "a retired graph reports nothing")
    }

    func testAStopReturnsThePlayheadToZero() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try format())
        let graph = try XCTUnwrap(graphs().first)
        try enqueue(seconds: 1, on: engine)
        engine.playNode()
        graph.advance(1)
        engine.drainCompletedBuffer()
        engine.holdForUnderrun()

        // A stop alone forgets the anchor: the node's clock restarts at zero.
        engine.stopAndReset()
        XCTAssertEqual(engine.scheduledCount, 0, "the hold's silence was never counted as a queued chunk")
        try enqueue(seconds: 1, on: engine)
        engine.playNode()
        graph.advance(0.25)
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 0.25, accuracy: 1e-9)
    }

    func testResettingTheBookkeepingForgetsWhatWasPlayed() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try format())
        let graph = try XCTUnwrap(graphs().first)
        for _ in 0..<2 { try enqueue(seconds: 1, on: engine) }
        engine.playNode()
        graph.advance(1)
        engine.drainCompletedBuffer()
        engine.holdForUnderrun()
        XCTAssertEqual(engine.scheduledCount, 1)

        engine.resetBookkeeping()
        XCTAssertEqual(engine.scheduledCount, 0)
        XCTAssertEqual(engine.queuedAudioSeconds, 0)
        try enqueue(seconds: 1, on: engine)
        engine.playNode()
        XCTAssertEqual(
            try XCTUnwrap(engine.heardSeconds), 1, accuracy: 1e-9,
            "without an anchor the playhead is the node's clock again, here still at one second"
        )
    }

    func testPlayPressedDuringAnUnderrunDoesNotCountTheWaitAsHeard() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try format())
        let graph = try XCTUnwrap(graphs().first)
        for _ in 0..<2 { try enqueue(seconds: 1, on: engine) }
        engine.playNode()
        graph.advance(2)
        engine.drainCompletedBuffer()
        engine.drainCompletedBuffer()
        graph.advance(0.08)
        engine.holdForUnderrun()

        // The listener presses Play before the next chunk: the node plays its silence, then
        // an empty queue, and its clock runs for three seconds.
        engine.playNode()
        graph.advance(3)
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 2.0, accuracy: 1e-9, "nothing new was heard yet")
        try enqueue(seconds: 1, on: engine)
        XCTAssertEqual(try XCTUnwrap(engine.heardSeconds), 2.0, accuracy: 1e-9)
        graph.advance(0.25)
        XCTAssertEqual(
            try XCTUnwrap(engine.heardSeconds), 2.25, accuracy: 1e-9,
            "the regression: 5.21 s, which resumed the final file past audio nobody had heard"
        )
    }

    func testOnlyTheLiveGraphReportsAnOutputChange() throws {
        let (engine, graphs) = makeEngine()
        var changes = 0
        engine.onConfigurationChange = { changes += 1 }
        engine.configure(with: try format())
        let first = try XCTUnwrap(graphs().first)
        engine.configure(with: try format())
        XCTAssertEqual(graphs().count, 1, "an intact graph of the same format is reused")

        first.reportConfigurationChange()
        XCTAssertEqual(changes, 1)

        engine.discardGraph()
        XCTAssertTrue(first.retired)
        XCTAssertFalse(engine.isConfigured)
        engine.configure(with: try format())
        XCTAssertEqual(graphs().count, 2)
        first.reportConfigurationChange()
        XCTAssertEqual(changes, 1, "a retired graph's late notification changes nothing")
        try XCTUnwrap(graphs().last).reportConfigurationChange()
        XCTAssertEqual(changes, 2)
    }

    func testAGraphThatLostItsNodeIsRebuilt() throws {
        let (engine, graphs) = makeEngine()
        engine.configure(with: try format())
        try XCTUnwrap(graphs().first).isIntact = false
        engine.configure(with: try format())
        XCTAssertEqual(graphs().count, 2)
        XCTAssertTrue(try XCTUnwrap(graphs().first).retired)
    }
}
