import Foundation

/// Speaks a request as shipped 3.2.1 streamed it: codes from the generator, samples from
/// the decoder. The GPU decodes every step after the first beside the frames that follow it.
///
/// Not a product path yet. The engine does not call it.
final class ExactSpeech {
    private let generator: ExactGenerator
    private let decoder: ExactMimiDecoder
    private let firstStep: ExactMimiDecoder.FirstStep

    init(generator: ExactGenerator, decoder: ExactMimiDecoder, firstStep: ExactMimiDecoder.FirstStep) throws {
        // A step of the decoder besides the frames.
        try generator.runtime.allowInFlightSubmissions(ExactGenerator.framesInFlight + 1)
        (self.generator, self.decoder, self.firstStep) = (generator, decoder, firstStep)
    }

    /// Speaks one take and hands out the samples of each step, in order, as soon as they
    /// exist. The GPU is idle afterwards, also after a cancellation or an error that `hear`
    /// throws. Only a GPU that stopped answering may still be busy, and its runtime refuses all work.
    func run(
        _ request: ExactPrompt.Request, seed: UInt64, hear: ([Float]) throws -> Void
    ) throws -> ExactGenerator.Output {
        defer {
            generator.stop()
            decoder.reset()
        }
        decoder.reset()
        try generator.start(request, seed: seed)
        if case .clone(_, let codes) = request.text {
            try decoder.start(voice: codes.map { $0.map(UInt32.init(bitPattern:)) })
        }
        let builtInVoice = if case .token = request.speaker { true } else { false }
        func step(after frames: Int) -> Int {
            ExactMimiDecoder.takeStep(after: frames, first: firstStep, builtInVoice: builtInVoice)
        }
        let first = step(after: 0)
        var frames: [[UInt32]] = [], begun = 0

        func collect() throws {
            let samples = try decoder.finish()
            if !samples.isEmpty { try hear(samples) }
        }
        func decodeRest() throws {
            try collect()
            guard begun < frames.count else { return }
            try decoder.begin(Array(frames[begun...]))
            begun = frames.count
        }
        // Nothing runs beside the first step, because that would delay the first sound.
        while let frame = try generator.next(ahead: frames.count + 1 == first ? 0 : ExactGenerator.framesInFlight - 1) {
            frames.append(frame)
            if decoder.hasFinished { try collect() }
            if frames.count - begun == step(after: begun) { try decodeRest() }
            if frames.count == first { try collect() }
        }
        try decodeRest()
        try collect()
        try Task.checkCancellation()
        return ExactGenerator.Output(frames: frames, ended: generator.ended)
    }
}
