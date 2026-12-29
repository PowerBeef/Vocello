import Foundation

/// Speaks a request as shipped 3.2.1 streamed it: codes from the generator, samples from
/// the decoder. The GPU decodes every step after the first beside the frames that follow it.
final class ExactSpeech {
    private let generator: ExactGenerator
    private let decoder: ExactMimiDecoder
    private let firstStep: ExactMimiDecoder.FirstStep

    /// - Parameter firstStep: only matters for `run`.
    init(
        generator: ExactGenerator, decoder: ExactMimiDecoder, firstStep: ExactMimiDecoder.FirstStep = .usual
    ) throws {
        // A step of the decoder besides the frames.
        try generator.runtime.allowInFlightSubmissions(ExactGenerator.framesInFlight + 1)
        (self.generator, self.decoder, self.firstStep) = (generator, decoder, firstStep)
    }

    /// Speaks one take and hands out the samples of each step, in order, as soon as they
    /// exist. The GPU is idle afterwards, also after a cancellation or an error that `hear`
    /// throws. Only a GPU that stopped answering may still be busy, and its runtime refuses all work.
    func run(
        _ request: ExactPrompt.Request, seed: UInt64, progress: ExactProgress? = nil, hear: ([Float]) throws -> Void
    ) throws -> ExactGenerator.Output {
        let progress = progress ?? ExactProgress(generator.runtime)
        defer {
            generator.stop()
            decoder.reset()
        }
        decoder.reset()
        try progress.prompt { try generator.start(request, seed: seed, progress: progress) }
        if case .clone(_, let codes) = request.text {
            // The GPU already makes the first frame.
            progress.mark(.primeBegin)
            try progress.decoding { try decoder.start(voice: codes.map { $0.map(UInt32.init(bitPattern:)) }, progress: progress) }
            progress.mark(.primeEnd)
        }
        progress.mark(.prefillBegin)
        let builtInVoice = if case .token = request.speaker { true } else { false }
        func step(after frames: Int) -> Int {
            ExactMimiDecoder.takeStep(after: frames, first: firstStep, builtInVoice: builtInVoice)
        }
        let first = step(after: 0)
        var frames: [[UInt32]] = [], begun = 0, isDecoding = false

        func collect() throws {
            guard isDecoding else { return }
            isDecoding = false
            try progress.hand(progress.decoding { try decoder.finish() }, to: hear)
        }
        func decodeRest() throws {
            try collect()
            guard begun < frames.count else { return }
            try progress.decoding { try decoder.begin(Array(frames[begun...])) }
            (begun, isDecoding) = (frames.count, true)
        }
        func next() throws -> [UInt32]? {
            // Nothing runs beside the first step, because that would delay the first sound.
            let ahead = frames.count + 1 == first ? 0 : ExactGenerator.framesInFlight - 1
            return try progress.frame { try generator.next(ahead: ahead) }
        }
        while let frame = try next() {
            frames.append(frame)
            if decoder.hasFinished { try collect() }
            if frames.count - begun == step(after: begun) { try decodeRest() }
            if frames.count == first { try collect() }
        }
        try decodeRest()
        try collect()
        try progress.check()
        progress.end(cacheRows: decoder.cacheRows)
        return ExactGenerator.Output(frames: frames, ended: generator.ended)
    }

    /// Speaks one take as 3.2.1 did without streaming: every frame, then all samples.
    func runWhole(
        _ request: ExactPrompt.Request, seed: UInt64, progress: ExactProgress? = nil
    ) throws -> (output: ExactGenerator.Output, samples: [Float]) {
        let progress = progress ?? ExactProgress(generator.runtime)
        defer { generator.stop() }
        try progress.prompt { try generator.start(request, seed: seed, progress: progress) }
        progress.mark(.prefillBegin)
        var frames: [[UInt32]] = []
        while let frame = try progress.frame({ try generator.next() }) { frames.append(frame) }
        // The Talker's memory goes before the decoder needs its own.
        generator.stop()
        let voice: [[UInt32]] = if case .clone(_, let codes) = request.text {
            codes.map { $0.map(UInt32.init(bitPattern:)) }
        } else { [] }
        let samples = try progress.decoding { try decoder.decodeWhole(frames, voice: voice, progress: progress) }
        return (ExactGenerator.Output(frames: frames, ended: generator.ended), samples)
    }
}
