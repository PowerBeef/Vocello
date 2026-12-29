import Foundation
import Metal

/// Speaks as shipped Vocello 3.2.1 did on a Mac with neural accelerators: the same request and seed
/// give the same samples. It makes the same choices on every device.
///
/// It takes the requests of `Metal4Qwen3Synthesizer` and gives its results. A request that 3.2.1
/// could not get, or handled in a way that is not ported, is refused and never approximated.
///
/// It belongs to one owner that uses it on one queue, like its runtime.
public final class ExactSynthesizer {
    public typealias SynthesisRequest = Metal4Qwen3Synthesizer.SynthesisRequest
    public typealias SynthesisResult = Metal4Qwen3Synthesizer.SynthesisResult
    public typealias SynthesisObserver = Metal4Qwen3Synthesizer.SynthesisObserver

    public let runtime: Metal4Runtime
    public let config: Metal4Qwen3Config
    public let talker: Metal4TalkerEngine
    public private(set) var isHibernated = false

    private let tokenizer: any Metal4TextTokenizer
    private let library: ExactKernelLibrary
    private let decoderWeights: MappedSafetensors
    /// Maps the speech encoder. Only the analysis of a voice needs it.
    private let openEncoder: (() throws -> MappedSafetensors)?
    /// What a take needs besides the weights and the pipelines. Goes while the engine sleeps.
    private var generator: ExactGenerator?
    private var decoder: ExactMimiDecoder?
    private var settings = ExactGenerator.Settings()

    /// Maps a model and builds what its first take needs.
    ///
    /// - Parameter analysesVoices: whether voice samples will be analysed. Only the Clone model can.
    public convenience init(
        modelDirectory: URL, tokenizer: any Metal4TextTokenizer, runtime: Metal4Runtime, analysesVoices: Bool = false
    ) throws {
        let config = try Metal4Qwen3Config.load(fromModelDirectory: modelDirectory)
        let speech = try SafetensorsFile(url: modelDirectory.appending(path: "speech_tokenizer/model.safetensors"))
        func map(_ prefix: String) throws -> MappedSafetensors {
            try MappedSafetensors(file: speech, device: runtime.device, tensorPrefix: prefix)
        }
        try self.init(
            config: config, tokenizer: tokenizer,
            talker: Metal4TalkerEngine(
                mapped: MappedSafetensors(
                    url: modelDirectory.appending(path: "model.safetensors"), device: runtime.device
                ),
                runtime: runtime, config: config
            ),
            library: .shared(by: runtime), decoderWeights: map("decoder."),
            openEncoder: analysesVoices ? { try map("encoder.") } : nil
        )
    }

    init(
        config: Metal4Qwen3Config, tokenizer: any Metal4TextTokenizer, talker: Metal4TalkerEngine,
        library: ExactKernelLibrary, decoderWeights: MappedSafetensors, openEncoder: (() throws -> MappedSafetensors)? = nil
    ) throws {
        (self.config, self.tokenizer, self.talker, self.library) = (config, tokenizer, talker, library)
        (self.decoderWeights, self.openEncoder) = (decoderWeights, openEncoder)
        runtime = talker.runtime
        _ = try parts()
    }

    // MARK: - Memory

    /// Attaches the weights and builds what a take needs. An error comes back from the take, which
    /// tries again.
    public func wake() {
        guard isHibernated else { return }
        talker.wake()
        isHibernated = false
        _ = try? parts()
    }

    /// Makes sure that the first take after this has nothing left to build.
    public func warmResidency() throws {
        wake()
        _ = try parts()
    }

    /// Keeps only the parsed files and the pipelines, and lets the system drop the pages of the weights.
    public func hibernate() {
        // Both first wait for their work on the GPU.
        generator = nil
        if decoder != nil {
            decoder = nil
            decoderWeights.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        } else {
            decoderWeights.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        }
        talker.hibernate()
        isHibernated = true
    }

    /// Gives back what only makes a later take start sooner.
    public func clearTransientCaches() { decoder?.trim() }

    private func parts() throws -> (generator: ExactGenerator, decoder: ExactMimiDecoder) {
        if decoder == nil {
            decoder = try ExactMimiDecoder(weights: decoderWeights, library: library)
            decoderWeights.retainResidency()
        }
        if generator?.settings != settings {
            generator = nil
            generator = try ExactGenerator(engine: talker, library: library, config: config, settings: settings)
        }
        guard let generator, let decoder else { throw Metal4Error.resourceCreationFailed("The exact engine is missing.") }
        return (generator, decoder)
    }

    // MARK: - Speech

    /// Speaks one take.
    ///
    /// - Parameters:
    ///   - onAudioChunk: gets the samples of each decoding step in order, or all of them at once
    ///     when the request does not stream.
    ///   - retainAudio: false leaves the samples out of the result. Only for a request that streams.
    public func synthesize(
        _ request: SynthesisRequest, onAudioChunk: (([Float]) throws -> Void)? = nil, retainAudio: Bool = true,
        observer: SynthesisObserver? = nil, isCancelled: (() -> Bool)? = nil
    ) throws -> SynthesisResult {
        let firstStep = try check(request)
        guard retainAudio || (request.streaming && onAudioChunk != nil) else {
            throw Metal4Error.invalidInput("Without a listener for every step the samples would be lost.")
        }
        let start = ContinuousClock.now
        let progress = ExactProgress(runtime, observer: observer, isCancelled: isCancelled ?? { false })
        try progress.check()

        progress.mark(.wakeBegin)
        settings = Self.settings(request)
        wake()
        let (generator, decoder) = try parts()
        progress.mark(.wakeEnd)

        // `ExactSpeech` ends this part when the GPU has the prompt.
        progress.mark(.promptBegin)
        let (prompt, scriptTokens) = try ExactPrompt.Request.make(request, config: config) { text in
            progress.mark(.tokenizeBegin)
            defer { progress.mark(.tokenizeEnd) }
            return tokenizer.encode(text: text)
        }
        try progress.check()

        let speech = try ExactSpeech(generator: generator, decoder: decoder, firstStep: firstStep)
        let seed = request.talkerSampling.seed, output: ExactGenerator.Output
        var audio: [Float] = []
        if request.streaming {
            output = try speech.run(prompt, seed: seed, progress: progress) { step in
                if retainAudio { audio += step }
                try onAudioChunk?(step)
            }
        } else {
            (output, audio) = try speech.runWhole(prompt, seed: seed, progress: progress)
            try progress.check()
            if !audio.isEmpty { try onAudioChunk?(audio) }
        }
        return SynthesisResult(
            audio: audio, decodedSampleCount: progress.samples, sampleRate: config.sampleRate,
            codes: output.frames.map { $0.map(Int32.init(bitPattern:)) },
            // This path computes neither.
            entropies: [], eosProbabilities: [],
            finishReason: output.ended ? .endOfSequence : .maximumTokens,
            prefillSeqLen: generator.promptRows, targetTokenCount: scriptTokens,
            prefillMilliseconds: Metal4Qwen3Synthesizer.ms(progress.firstFrame),
            decodeMilliseconds: Metal4Qwen3Synthesizer.ms(progress.laterFrames),
            mimiMilliseconds: Metal4Qwen3Synthesizer.ms(progress.decoder),
            watermarkMilliseconds: 0, totalMilliseconds: Metal4Qwen3Synthesizer.ms(start.elapsed)
        )
    }

    /// Speaks several takes, one after the other as 3.2.1 did. Only the first one's steps are handed out.
    public func synthesizeBatch(
        _ requests: [SynthesisRequest], batchSize: Int = 1, onSegment0AudioChunk: (([Float]) throws -> Void)? = nil,
        onSegmentCompleted: ((Int, SynthesisResult) throws -> Void)? = nil, observers: [SynthesisObserver?] = [],
        isCancelled: (() -> Bool)? = nil
    ) throws -> [SynthesisResult] {
        guard observers.isEmpty || observers.count == requests.count else {
            throw Metal4Error.invalidInput("Observation count must match the batch request count.")
        }
        guard (1 ... 4).contains(batchSize) else {
            throw Metal4Error.invalidInput("synthesizeBatch batchSize must be in 1...4 (got \(batchSize)).")
        }
        for request in requests { _ = try check(request) }
        return try requests.enumerated().map { index, request in
            let result = try synthesize(
                request, onAudioChunk: index == 0 ? onSegment0AudioChunk : nil,
                observer: observers.isEmpty ? nil : observers[index], isCancelled: isCancelled
            )
            try onSegmentCompleted?(index, result)
            return result
        }
    }

    private static func settings(_ request: SynthesisRequest) -> ExactGenerator.Settings {
        func sampler(_ sampling: Metal4TalkerEngine.SamplingConfig) -> ExactSampler.Settings {
            .init(
                temperature: sampling.temperature, topK: sampling.topK, repetitionPenalty: sampling.repetitionPenalty
            )
        }
        return .init(
            talker: sampler(request.talkerSampling), predictor: sampler(request.subtalkerSampling),
            maximumFrames: request.maxNewTokens
        )
    }

    /// Refuses what 3.2.1 did in a way that is not ported, and what only the diagnostics of the other
    /// engine can do. Returns the first step of a take that streams.
    private func check(_ request: SynthesisRequest) throws -> ExactMimiDecoder.FirstStep {
        func require(_ isTrue: Bool, _ reason: String) throws {
            guard isTrue else { throw Metal4Error.invalidInput("The exact 3.2.1 engine \(reason).") }
        }
        try require(request.maxNewTokens > 0, "needs room for a frame")
        for sampling in [request.talkerSampling, request.subtalkerSampling] {
            try require(sampling.topP == 1 && sampling.minP == 0, "has no top-p or min-p sampling")
        }
        let draws = Self.settings(request)
        try draws.talker.check(.arrays, vocabulary: talker.configuration.vocabSize)
        try draws.predictor.check(.source, vocabulary: talker.configuration.cpVocabSize)
        try require(!request.talkerSampling.reinsertsEOSAfterFiltering, "filters the end token like any other")
        try require(
            request.minimumFramesBeforeEOS == ExactGenerator.minimumFrames && request.eosSuppressionFrames == nil,
            "never holds the end token back"
        )
        try require(request.kvWindow == nil, "keeps the whole context")
        try require(
            request.primeCloneDecoder && request.iclTargetSpaceOnlyBeforeSpacedScripts, "has only 3.2.1's way to start a Clone"
        )
        try require(!request.applyWatermark, "leaves the watermark to its host")
        guard request.streaming else {
            // A Clone gets its text by its transcript alone, whatever the request says.
            let isClone = if case .voiceClone = request.mode { true } else { false }
            try require(
                isClone || request.textConditioningMode == .fullTextNonStreaming, "streams the text only of a take that streams"
            )
            return .usual
        }
        let builtInVoice = if case .customVoice = request.mode { true } else { false }
        guard let first = ExactMimiDecoder.FirstStep(rawValue: request.firstChunkFrames),
              request.laterChunkFrames == ExactMimiDecoder.takeStep(
                after: first.rawValue, first: first, builtInVoice: builtInVoice
              ) else {
            throw Metal4Error.invalidInput("The exact 3.2.1 engine only decodes in the steps of 3.2.1.")
        }
        return first
    }

    // MARK: - Voices

    public var canEncodeReference: Bool { openEncoder != nil }

    /// Analyses the voice of a 24 kHz sample. With a transcript its silent ends are trimmed first, as
    /// 3.2.1 did, and the sample's codes become part of the voice.
    ///
    /// - Parameter beforeSubmit: runs before each part of the analysis, and stops it with an error.
    public func extractVoiceClonePrompt(
        referenceAudio24kHz: [Float], refText: String? = nil, iclMode: Bool = true, trimAndFadeEdges: Bool = true,
        trailingSilenceSamples: Int = 0, beforeSubmit: () throws -> Void = {}
    ) throws -> Metal4Qwen3VoiceClonePrompt {
        guard canEncodeReference, talker.mapped.tensors["speaker_encoder.blocks.0.conv.weight"] != nil else {
            throw Metal4Error.invalidInput("This model cannot analyse a voice.")
        }
        guard !referenceAudio24kHz.isEmpty, referenceAudio24kHz.allSatisfy(\.isFinite) else {
            throw Metal4Error.unusableVoiceSample("The voice sample has no usable audio.")
        }
        guard trimAndFadeEdges || !iclMode, trailingSilenceSamples == 0 else {
            throw Metal4Error.invalidInput("The exact 3.2.1 engine prepares a voice sample only as 3.2.1 did.")
        }
        let transcript = refText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = Metal4Qwen3ChatTemplateText.preparedForTemplate(transcript ?? "")
        guard !iclMode || !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Metal4Error.unusableVoiceSample("The transcript of the voice sample has no words.")
        }
        let sample = iclMode ? Metal4Qwen3ReferenceAudio.edgesTrimmedAndFaded(referenceAudio24kHz) : referenceAudio24kHz
        guard ExactSpeakerEncoder.sampleRange.contains(sample.count) else {
            throw Metal4Error.unusableVoiceSample("A voice sample must last between 0.06 seconds and 2 minutes.")
        }
        // The encoders and their memory go after their part.
        let values = try autoreleasepool {
            try beforeSubmit()
            return try ExactSpeakerEncoder(weights: talker.mapped, library: library).embed(sample)
        }
        guard iclMode else {
            return Metal4Qwen3VoiceClonePrompt(
                speakerEmbedding: values, refCodes: nil, refFrameCount: 0, refText: nil, iclMode: false
            )
        }
        let codes = try encodeReference(monoPCM: sample, beforeSubmit: beforeSubmit)
        return Metal4Qwen3VoiceClonePrompt(
            speakerEmbedding: values, refCodes: codes.codes, refFrameCount: codes.frameCount, refText: transcript, iclMode: true
        )
    }

    /// The 16 codes of each frame of a 24 kHz sample.
    public func encodeReference(
        monoPCM: [Float], beforeSubmit: () throws -> Void = {}
    ) throws -> Metal4MimiEncoder.EncodedCodes {
        guard let openEncoder else { throw Metal4Error.invalidInput("Speech tokenizer encoder is unavailable.") }
        return try autoreleasepool {
            try beforeSubmit()
            let frames = try ExactMimiEncoder(weights: openEncoder(), library: library).encode(monoPCM)
            return .init(
                codes: frames.flatMap { $0.map(Int32.init(bitPattern:)) }, frameCount: frames.count,
                numQuantizers: ExactMimiEncoder.codebooks
            )
        }
    }

    /// Decodes codes from a fresh state in the given steps. Only for diagnostics.
    public func decode(steps: [[[Int32]]]) throws -> [Float] {
        wake()
        let decoder = try parts().decoder
        decoder.reset()
        defer { decoder.reset() }
        var samples: [Float] = []
        for step in steps where !step.isEmpty {
            try Task.checkCancellation()
            samples += try decoder.decode(step.map { $0.map(UInt32.init(bitPattern:)) })
        }
        return samples
    }
}
