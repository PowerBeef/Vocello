import Foundation
import os

/// Follows one take for its caller: asks whether to go on, measures the parts, and marks them for
/// Instruments and the telemetry.
final class ExactProgress {
    /// How long the caller waited for the prompt with the first frame, for the later frames and for the decoder.
    private(set) var firstFrame = Duration.zero, laterFrames = Duration.zero, decoder = Duration.zero
    /// Samples of the take so far.
    private(set) var samples = 0

    private let runtime: Metal4Runtime
    private let observer: Metal4Qwen3Synthesizer.SynthesisObserver?
    private let isCancelled: () -> Bool
    private let log = Metal4Qwen3Signposts.makeStepLog()
    private var frames = 0

    init(
        _ runtime: Metal4Runtime, observer: Metal4Qwen3Synthesizer.SynthesisObserver? = nil,
        isCancelled: @escaping () -> Bool = { false }
    ) {
        (self.runtime, self.observer, self.isCancelled) = (runtime, observer, isCancelled)
    }

    func check() throws {
        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }
    }

    func mark(_ stage: Metal4SubmissionProfile.Boundary) { runtime.markStartup(stage) }

    /// Builds the prompt. The GPU then already makes the first frame.
    func prompt(_ start: () throws -> Void) throws {
        let began = ContinuousClock.now
        try start()
        firstFrame += began.elapsed
        mark(.promptEnd)
    }

    /// Waits for the next frame of the take, or nil at its end.
    func frame(_ next: () throws -> [UInt32]?) throws -> [UInt32]? {
        try check()
        let start = ContinuousClock.now
        guard frames > 0 else {
            let frame = try Metal4Qwen3Signposts.measure("Metal4 Prefill Frame", log: log, next)
            firstFrame += start.elapsed
            if frame != nil { mark(.firstCode) }
            return count(frame)
        }
        defer { laterFrames += start.elapsed }
        return count(try Metal4Qwen3Signposts.measure("Metal4 Decode Frame", log: log, next))
    }

    private func count(_ frame: [UInt32]?) -> [UInt32]? {
        guard let frame else { return nil }
        observer?.generated(frame.map(Int32.init(bitPattern:)), at: frames)
        frames += 1
        return frame
    }

    func decoding<Result>(_ work: () throws -> Result) throws -> Result {
        let start = ContinuousClock.now
        defer { decoder += start.elapsed }
        return try Metal4Qwen3Signposts.measure("Audio Decoder", log: log, work)
    }

    /// Counts the samples of a step. Those of a voice sample do not belong to the take.
    func decoded(_ count: Int) {
        guard count > 0 else { return }
        samples += count
        observer?.onDecode(samples / ExactMimiDecoder.samplesPerFrame, count)
    }

    /// Hands out the samples of a step, unless the take was cancelled in the meantime.
    func hand(_ step: [Float], to hear: ([Float]) throws -> Void) throws {
        try check()
        guard !step.isEmpty else { return }
        decoded(step.count)
        try hear(step)
    }

    /// The take is complete. The decoder's cache still has its size, the Talker's is already gone.
    func end(cacheRows: Int) { observer?.beforeStateRelease?(cacheRows) }
}
