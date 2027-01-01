import AVFoundation
import Foundation
#if os(iOS) && VOCELLO_INTERNAL_DIAGNOSTICS
import Darwin
#endif

/// Carries the engine of a live preview off the main actor, to start it in the background and to
/// end it. Xcode 27's SDK declares AVAudioEngine Sendable. The one of Xcode 26.6, which builds the
/// security scan, does not. While a start is under way the main actor only schedules buffers, which
/// does not wait, or retires the graph, which gives up its own reference before the teardown.
private struct LivePreviewEngineTransfer: @unchecked Sendable {
    let engine: AVAudioEngine
}

/// What the live preview asks of an audio graph: one player node's queue, clock and transport
/// (RF-61, audit finding T9). `AVLivePreviewAudioGraph` is the shipping one; a test supplies its
/// own, so the order buffers are scheduled in and the playhead arithmetic run without audio
/// hardware.
@MainActor
protocol LivePreviewAudioGraph: AnyObject {
    var isNodePlaying: Bool { get }
    var isRunning: Bool { get }
    /// Whether the node is still attached, so a graph a panic path tore down is rebuilt.
    var isIntact: Bool { get }
    /// The node's own player time, nil while it is not playing. A pause keeps it and the next
    /// play continues from it; only a stop returns it to zero.
    var nodeSeconds: TimeInterval? { get }
    /// Appends to the node's queue. `onPlayedBack` fires off the main actor.
    func schedule(_ buffer: AVAudioPCMBuffer, onPlayedBack: (@Sendable () -> Void)?)
    func startIfNeeded() throws
    /// Whether a background start is under way. The graph then counts as neither running nor
    /// playing.
    var isStarting: Bool { get }
    /// Starts the engine off the main actor and reports there whether it runs. A graph retired
    /// meanwhile reports nothing.
    func startInBackground(onFinish: @escaping @MainActor (Bool) -> Void)
    func playNode()
    func pauseNode()
    /// Stops the node, which empties its queue and returns its player time to zero, and resets
    /// the engine.
    func stopNodeAndReset()
    func observeConfigurationChange(_ handler: @escaping @MainActor () -> Void)
    func stopObservingConfigurationChange()
    /// The one-way hand-over of the graph to its background teardown.
    func retire()
}

/// The AVFAudio graph: an engine and one player node connected to its main mixer. After `retire`
/// it holds neither, so the background teardown owns the engine alone.
///
/// Nearly every call to the engine or its node waits for a start that is under way, so the main
/// actor asks neither of them anything until it has finished. Scheduling a buffer does not wait.
@MainActor
final class AVLivePreviewAudioGraph: LivePreviewAudioGraph {
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var configurationObserver: NSObjectProtocol?
    private var backgroundStart: Task<Bool, Never>?

    init(format: AVAudioFormat) {
        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        self.engine = engine
        self.playerNode = playerNode
    }

    /// Runs on the main actor even when the last reference goes elsewhere (an
    /// `isolated deinit` hops there instead of trapping like `assumeIsolated`).
    isolated deinit {
        stopObservingConfigurationChange()
    }

    var isStarting: Bool { backgroundStart != nil }

    var isNodePlaying: Bool { !isStarting && playerNode?.isPlaying ?? false }

    var isRunning: Bool { !isStarting && engine?.isRunning ?? false }

    var isIntact: Bool {
        guard let engine, let playerNode else { return false }
        return isStarting || engine.attachedNodes.contains(playerNode)
    }

    #if !os(iOS) || VOCELLO_INTERNAL_DIAGNOSTICS
    /// A render quantum can be timestamped in the future. Take the unsigned
    /// distance first and restore the sign after converting host ticks.
    static func elapsed(
        playerSeconds: Double, renderTick: UInt64, observationTick: UInt64,
        seconds: (UInt64) -> Double
    ) -> Double? {
        guard playerSeconds.isFinite, playerSeconds > 0 else { return nil }
        let lag = observationTick >= renderTick
            ? seconds(observationTick - renderTick)
            : -seconds(renderTick - observationTick)
        let elapsed = playerSeconds + lag
        return elapsed.isFinite && elapsed > 0 ? elapsed : nil
    }
    #endif

    #if os(iOS) && VOCELLO_INTERNAL_DIAGNOSTICS
    /// Estimate on the existing progress tick. No tap or render-thread callback.
    var elapsedFromNodeOrigin: Double? {
        guard let node = playerNode, node.isPlaying,
              let rendered = node.lastRenderTime, rendered.isHostTimeValid,
              let player = node.playerTime(forNodeTime: rendered), player.isSampleTimeValid,
              player.sampleTime > 0, player.sampleRate > 0 else { return nil }
        return Self.elapsed(
            playerSeconds: Double(player.sampleTime) / player.sampleRate,
            renderTick: rendered.hostTime, observationTick: mach_absolute_time(),
            seconds: { AVAudioTime.seconds(forHostTime: $0) }
        )
    }
    #endif

    var nodeSeconds: TimeInterval? {
        guard !isStarting, let playerNode,
              let lastRenderTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: lastRenderTime),
              playerTime.sampleRate > 0 else { return nil }
        return Double(playerTime.sampleTime) / playerTime.sampleRate
    }

    func schedule(_ buffer: AVAudioPCMBuffer, onPlayedBack: (@Sendable () -> Void)?) {
        guard let onPlayedBack else {
            playerNode?.scheduleBuffer(buffer)
            return
        }
        playerNode?.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable _ in
            onPlayedBack()
        }
    }

    func startIfNeeded() throws {
        backgroundStart = nil
        guard let engine, !engine.isRunning else { return }
        try engine.start()
    }

    func startInBackground(onFinish: @escaping @MainActor (Bool) -> Void) {
        guard let engine, !isStarting else { return }
        let transfer = LivePreviewEngineTransfer(engine: engine)
        let start = Task.detached(priority: .userInitiated) { @concurrent in
            do {
                try transfer.engine.start()
                return true
            } catch {
                return false
            }
        }
        backgroundStart = start
        Task { [weak self] in
            let started = await start.value
            guard let self, self.backgroundStart == start else { return }
            self.backgroundStart = nil
            onFinish(started)
        }
    }

    func playNode() {
        playerNode?.play()
    }

    func pauseNode() {
        guard !isStarting else { return }
        playerNode?.pause()
    }

    func stopNodeAndReset() {
        playerNode?.stop()
        engine?.reset()
    }

    func observeConfigurationChange(_ handler: @escaping @MainActor () -> Void) {
        stopObservingConfigurationChange()
        guard let engine else { return }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                handler()
            }
        }
    }

    func stopObservingConfigurationChange() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil
    }

    /// The reference-counted detach is intentional: the node is attached to the engine, and
    /// letting both go triggers ARC teardown of the attached nodes, avoiding stale-graph
    /// assertions on the next attach.
    func retire() {
        stopObservingConfigurationChange()
        let unfinishedStart = backgroundStart
        backgroundStart = nil
        if unfinishedStart == nil { playerNode?.stop() }
        let retired = engine.map(LivePreviewEngineTransfer.init)
        playerNode = nil
        engine = nil
        guard let retired else { return }
        Task.detached(priority: .utility) { @concurrent in
            _ = await unfinishedStart?.value
            retired.engine.stop()
            retired.engine.reset()
        }
    }
}

/// The live-preview audio graph (W2-D, 2026-08 UI review): AVAudioEngine +
/// player-node lifecycle and the FIFO scheduled-buffer bookkeeping,
/// extracted from the ~1,700-line `AudioPlayerViewModel`. The engine owns
/// mechanics only — session identity, staleness guards, published UI state,
/// timers, and telemetry stay with the owning view model, which calls back
/// through the completion hook it passes to `enqueue`.
///
/// Received audio waits in this queue until the owner releases it to the node. When generation
/// cannot keep up, the last of it stays back (`releaseThroughLastPause`), so that the node runs
/// dry in a pause of the speech and not in the middle of a word.
@MainActor
final class LiveStreamingPlaybackEngine {
    private struct HeldBuffer {
        let buffer: AVAudioPCMBuffer
        let seconds: TimeInterval
        /// The frame in the latest pause of the speech that this buffer holds.
        var lastPauseFrame: Int?
        let sessionID: String?
        let onDataPlayedBack: @MainActor (String?) -> Void
    }

    private var graph: (any LivePreviewAudioGraph)?
    /// The graph of the take that was submitted last. Its engine starts while the take is being
    /// generated, and `configure` takes it over at the take's first chunk.
    private var prepared: (graph: any LivePreviewAudioGraph, format: AVAudioFormat)?
    /// What the owner does once the engine that starts in the background runs or has failed.
    private var onEngineStarted: (@MainActor (Bool) -> Void)?
    private let makeGraph: @MainActor (AVAudioFormat) -> any LivePreviewAudioGraph
    private(set) var format: AVAudioFormat?
    /// Maps the node's clock to the position the listener has heard.
    private var playhead = LivePreviewPlayhead()

    /// Frames of the silent buffer that leads resumed playback after an underrun.
    static let leadingSilenceFrames: AVAudioFrameCount = 1024

    init(makeGraph: @escaping @MainActor (AVAudioFormat) -> any LivePreviewAudioGraph = {
        AVLivePreviewAudioGraph(format: $0)
    }) {
        self.makeGraph = makeGraph
    }

    /// Buffers the node has and has not played yet.
    private(set) var scheduledCount = 0
    private(set) var scheduledSeconds: TimeInterval = 0
    private var scheduledDurations: [TimeInterval] = []
    /// Received buffers the node does not have yet, in order.
    private var held: [HeldBuffer] = []
    private(set) var heldSeconds: TimeInterval = 0
    /// Whether the audio the node was given so far ends in a pause of the speech.
    private(set) var scheduledAudioEndsInPause = false

    /// Received buffers that have not been played, held ones included.
    var queuedCount: Int { scheduledCount + held.count }

    /// Received audio that has not been played, held audio included. A buffer
    /// counts until it has played to its end.
    ///
    /// Distinct from the view model's `livePreviewDuration`, the monotonic
    /// total of received audio. Audit Finding #3 (May 2026): reading that
    /// total as the queue's depth claimed seconds of audio after an underrun
    /// while the queue held one fresh chunk, and playback resumed and stopped
    /// over and over.
    var queuedAudioSeconds: TimeInterval { scheduledSeconds + heldSeconds }

    /// `queuedAudioSeconds` less what the node has played of its current buffer.
    var unplayedSeconds: TimeInterval { unplayedScheduledSeconds + heldSeconds }

    private var unplayedScheduledSeconds: TimeInterval {
        let playedOfCurrentBuffer = heardSeconds.map { max(0, $0 - playhead.playedSeconds) } ?? 0
        return max(0, scheduledSeconds - playedOfCurrentBuffer)
    }

    /// Called on the main actor when the output hardware changes under the
    /// current graph (`AVAudioEngineConfigurationChange`, MAC-18): the engine
    /// has stopped itself and may have dropped what the node had queued. The
    /// owner decides how playback continues.
    var onConfigurationChange: (@MainActor () -> Void)?

    #if os(iOS) && VOCELLO_INTERNAL_DIAGNOSTICS
    var elapsedFromNodeOrigin: Double? {
        guard scheduledCount > 0 else { return nil }
        return (graph as? AVLivePreviewAudioGraph)?.elapsedFromNodeOrigin
    }
    #endif

    var isConfigured: Bool {
        graph != nil
    }

    var isNodePlaying: Bool {
        graph?.isNodePlaying ?? false
    }

    var isEngineRunning: Bool {
        graph?.isRunning ?? false
    }

    /// The position the listener has heard, nil until the node has a render time.
    ///
    /// The node's player time alone is not that position. It survives `pause()` and continues on
    /// the next `play()`, so nothing is added on a resume: adding the heard position there, as
    /// the owner did until 2026-11-15, counted it twice (audit finding A3). It also keeps running
    /// while the node waits on an empty queue, which `holdForUnderrun` corrects.
    var heardSeconds: TimeInterval? {
        guard let nodeSeconds = graph?.nodeSeconds else { return nil }
        // With nothing queued, everything scheduled has been heard, and the clock of a node
        // that plays an empty queue (Play pressed during an underrun) measures only the wait.
        if scheduledCount == 0 { return playhead.playedSeconds }
        return playhead.heardSeconds(nodeSeconds: nodeSeconds)
    }

    /// Idempotent: if a prior pre-warm or chunk-arrival call already
    /// configured the engine with this exact format, skip the expensive
    /// allocation + attach + connect path. A graph that was prepared for this
    /// format is taken over, whether or not its engine runs yet.
    func configure(with format: AVAudioFormat) {
        if let graph, let existingFormat = self.format, existingFormat == format {
            // Belt-and-suspenders: the engine could have been torn down
            // between pre-warm and chunk arrival (e.g. a panic path called
            // `engine.stop()`); confirm it's still running a valid graph
            // before reusing.
            if graph.isIntact {
                return
            }
        }

        if graph != nil {
            discardGraph()
        }

        let graph: any LivePreviewAudioGraph
        if let prepared, prepared.format == format, prepared.graph.isIntact {
            graph = prepared.graph
            self.prepared = nil
        } else {
            discardPreparedGraph()
            graph = makeGraph(format)
        }
        self.graph = graph
        self.format = format
        playhead = LivePreviewPlayhead()
        // Only the live graph's change counts; a retired graph's late
        // notification changes nothing.
        graph.observeConfigurationChange { [weak self, weak graph] in
            guard let self, let graph, self.graph === graph else { return }
            self.onConfigurationChange?()
        }
    }

    /// Adds a decoded chunk to the queue. The node gets it with the next release. The
    /// session ID is captured here: the completion callback
    /// is hopped to MainActor via a `Task`, which can be delayed — by the
    /// time it runs, the owner's session may have moved on
    /// (warm-after-cold). The owner receives the captured ID and applies
    /// its own staleness guards before calling `drainCompletedBuffer`.
    func enqueue(
        _ buffer: AVAudioPCMBuffer,
        chunkAudioSeconds: TimeInterval,
        lastPauseFrame: Int? = nil,
        sessionID: String?,
        onDataPlayedBack: @escaping @MainActor (String?) -> Void
    ) {
        held.append(HeldBuffer(
            buffer: buffer,
            seconds: chunkAudioSeconds,
            lastPauseFrame: lastPauseFrame,
            sessionID: sessionID,
            onDataPlayedBack: onDataPlayedBack
        ))
        heldSeconds += chunkAudioSeconds
    }

    /// Gives the node everything in the queue.
    func releaseAll() {
        guard !held.isEmpty else { return }
        let released = held
        clearHeldAudio()
        scheduledAudioEndsInPause = false
        for next in released { schedule(next) }
    }

    /// Gives the node the queue up to the latest pause of the speech and keeps the rest, because
    /// the queue will run dry before the take ends. Everything goes when keeping it would do
    /// harm: the node has nothing to play, it would run dry in the middle of a phrase, or no
    /// pause has come for a long time.
    func releaseThroughLastPause(supply: LivePreviewSupply) {
        if let index = held.lastIndex(where: { $0.lastPauseFrame != nil }) {
            let released = held.prefix(index)
            let (beforePause, afterPause) = Self.split(held[index])
            let kept = [afterPause].compactMap(\.self) + held.dropFirst(index + 1)
            clearHeldAudio()
            for next in released { schedule(next) }
            if let beforePause { schedule(beforePause) }
            held = kept
            heldSeconds = kept.reduce(0) { $0 + $1.seconds }
            scheduledAudioEndsInPause = true
        }
        let nodeRunsDryInPhrase = !scheduledAudioEndsInPause && unplayedScheduledSeconds < supply.leadSeconds
        if scheduledCount == 0 || nodeRunsDryInPhrase || heldSeconds > LivePreviewSupply.longestHold {
            releaseAll()
        }
    }

    /// Gives the node the audio kept back when a chunk is so late that the node would stop in the
    /// middle of a phrase. By the time its last buffer reports back, the gap is already audible.
    func releaseBeforePhraseRunsDry() {
        guard !held.isEmpty, !scheduledAudioEndsInPause,
              unplayedScheduledSeconds < LivePreviewSupply.latestRelease else { return }
        releaseAll()
    }

    private func schedule(_ next: HeldBuffer) {
        if scheduledCount == 0, let graph, graph.isNodePlaying {
            // The node is playing an empty queue: Play was pressed during an underrun, before
            // this chunk arrived. Its clock ran while nothing was heard, so the playhead is
            // anchored again to what was played.
            playhead.underrun(nodeSeconds: graph.nodeSeconds, leadingSilenceSeconds: 0)
        }
        scheduledCount += 1
        scheduledDurations.append(next.seconds)
        scheduledSeconds += next.seconds
        let sessionID = next.sessionID
        let onDataPlayedBack = next.onDataPlayedBack
        graph?.schedule(next.buffer) { @Sendable in
            // AVFAudio invokes completion handlers on its own queue, so keep
            // the callback nonisolated and hop back to MainActor explicitly.
            Task { @MainActor in
                onDataPlayedBack(sessionID)
            }
        }
    }

    private func clearHeldAudio() {
        held.removeAll(keepingCapacity: true)
        heldSeconds = 0
    }

    /// Cuts a buffer at its last pause. A side without audio is nil. A buffer that cannot be cut
    /// stays whole and goes to the node.
    private static func split(_ whole: HeldBuffer) -> (beforePause: HeldBuffer?, afterPause: HeldBuffer?) {
        let frames = Int(whole.buffer.frameLength)
        guard let cut = whole.lastPauseFrame, cut < frames else { return (whole, nil) }
        guard cut > 0 else {
            var uncut = whole
            uncut.lastPauseFrame = nil
            return (nil, uncut)
        }
        func part(_ range: Range<Int>) -> HeldBuffer? {
            guard let buffer = copy(whole.buffer, frames: range) else { return nil }
            return HeldBuffer(
                buffer: buffer,
                seconds: whole.seconds * Double(range.count) / Double(frames),
                lastPauseFrame: nil,
                sessionID: whole.sessionID,
                onDataPlayedBack: whole.onDataPlayedBack
            )
        }
        guard let before = part(0..<cut), let after = part(cut..<frames) else { return (whole, nil) }
        return (before, after)
    }

    /// The streamed chunks are 16-bit mono; nil for anything else.
    private static func copy(_ source: AVAudioPCMBuffer, frames: Range<Int>) -> AVAudioPCMBuffer? {
        guard source.format.commonFormat == .pcmFormatInt16, source.format.channelCount == 1,
              frames.lowerBound >= 0, frames.upperBound <= Int(source.frameLength),
              let copy = AVAudioPCMBuffer(
                  pcmFormat: source.format, frameCapacity: AVAudioFrameCount(frames.count)
              ),
              let from = unsafe source.int16ChannelData?[0],
              let to = unsafe copy.int16ChannelData?[0] else { return nil }
        copy.frameLength = AVAudioFrameCount(frames.count)
        unsafe to.update(from: from + frames.lowerBound, count: frames.count)
        return copy
    }

    /// Decrements the scheduled count and the audio-second queue depth in
    /// lock-step. AVAudioEngine plays scheduled buffers FIFO, so the head
    /// of `scheduledDurations` is the buffer that just completed
    /// (`.dataPlayedBack`). Callers apply session-staleness guards FIRST —
    /// a stale completion must never reach this bookkeeping.
    func drainCompletedBuffer() {
        scheduledCount = max(0, scheduledCount - 1)
        if !scheduledDurations.isEmpty {
            let drained = scheduledDurations.removeFirst()
            scheduledSeconds = scheduledDurations.isEmpty ? 0 : max(0, scheduledSeconds - drained)
            playhead.bufferPlayed(seconds: drained)
        }
    }

    /// Holds a node whose queue ran dry until more audio arrives (an underrun).
    ///
    /// The node is paused and a short zero-filled buffer is queued, so the first real buffer of
    /// the resumed playback does not clip. It is queued here, while the queue is empty, and
    /// therefore plays before the chunks that follow. Until 2026-11-15 it was queued on resume,
    /// behind the audio already waiting, where it put 43 ms of silence in the middle of the take
    /// (audit finding A2). The playhead is anchored to what was actually played: the node's clock
    /// ran on between the last buffer's end and this call, and will run through the silence.
    func holdForUnderrun() {
        guard let graph else { return }
        let nodeSeconds = graph.nodeSeconds
        graph.pauseNode()
        var silenceSeconds: TimeInterval = 0
        if let format, format.sampleRate > 0,
           let silentBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.leadingSilenceFrames) {
            // AVAudioPCMBuffer is zero-filled on creation.
            silentBuffer.frameLength = Self.leadingSilenceFrames
            graph.schedule(silentBuffer, onPlayedBack: nil)
            silenceSeconds = Double(Self.leadingSilenceFrames) / format.sampleRate
        }
        playhead.underrun(nodeSeconds: nodeSeconds, leadingSilenceSeconds: silenceSeconds)
    }

    func startEngineIfNeeded() throws {
        try graph?.startIfNeeded()
    }

    /// Whether the owner waits for `startEngineInBackground` to report.
    var isEngineStartAwaited: Bool { onEngineStarted != nil }

    /// Starts the output hardware without holding up the main actor, or waits for the start that
    /// is under way. A graph that is stopped or discarded meanwhile reports nothing.
    func startEngineInBackground(onFinish: @escaping @MainActor (Bool) -> Void) {
        guard let graph else { return }
        onEngineStarted = onFinish
        if !graph.isStarting { startInBackground(graph) }
    }

    /// Makes the graph of a take that will deliver this format and starts its engine.
    func prepareGraph(for format: AVAudioFormat) {
        if let prepared, prepared.format == format, prepared.graph.isIntact { return }
        discardPreparedGraph()
        let graph = makeGraph(format)
        prepared = (graph, format)
        startInBackground(graph)
    }

    /// The take it was prepared for does not need it any more.
    func discardPreparedGraph() {
        prepared?.graph.retire()
        prepared = nil
    }

    private func startInBackground(_ graph: any LivePreviewAudioGraph) {
        graph.startInBackground { [weak self, weak graph] started in
            guard let self, let graph, self.graph === graph, let onEngineStarted else { return }
            self.onEngineStarted = nil
            onEngineStarted(started)
        }
    }

    func playNode() {
        graph?.playNode()
    }

    /// A user or system pause. The node keeps its queue and its clock, so the next `playNode`
    /// continues where this stopped and schedules nothing.
    func pauseNode() {
        graph?.pauseNode()
    }

    /// Silences the player immediately and resets node state. The engine remains owned by this
    /// object until `discardGraph`, which performs the potentially blocking hardware stop away
    /// from the user-interactive main actor.
    func stopAndReset() {
        onEngineStarted = nil
        if graph?.isStarting == true {
            discardGraph()
        } else {
            graph?.stopNodeAndReset()
        }
        playhead = LivePreviewPlayhead()
    }

    /// Zeroes the FIFO bookkeeping (continuity-failure and session-reset
    /// paths).
    func resetBookkeeping() {
        scheduledCount = 0
        scheduledSeconds = 0
        scheduledDurations.removeAll(keepingCapacity: true)
        clearHeldAudio()
        scheduledAudioEndsInPause = false
        playhead = LivePreviewPlayhead()
    }

    /// Forgets the configured format without discarding the graph — the
    /// next `configure` rebuilds against whatever format arrives.
    func clearFormat() {
        format = nil
    }

    /// Phase 4 fix: nil out the audio graph so the next session's first
    /// chunk triggers `configure` to rebuild a fresh engine + player node.
    /// Without this, `engine.reset()` (in `stopAndReset`) leaves the engine
    /// in a state where `engine.start()` throws on the next session — the
    /// owner's catch silently sets a playback error and the user falls
    /// through to file playback once generation ends, losing the
    /// perceived-speed win.
    ///
    /// The reference-counted detach is intentional: `playerNode` is
    /// attached to `engine`. Letting both go to nil triggers ARC teardown
    /// of the attached nodes, avoiding stale-graph assertions on the next
    /// attach.
    func discardGraph() {
        onEngineStarted = nil
        let retired = graph
        graph = nil
        retired?.retire()
    }
}
