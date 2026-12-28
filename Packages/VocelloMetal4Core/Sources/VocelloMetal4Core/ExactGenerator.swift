import Foundation
import Metal

/// Generates the codes of one request as shipped 3.2.1 did, from its prompt
/// and seed. Nothing is replayed: each frame reads only what this path produced.
///
/// Not a product path yet. The engine does not call it.
final class ExactGenerator {
    struct Settings {
        var talker = ExactSampler.Settings(repetitionPenalty: 1.05)
        var predictor = ExactSampler.Settings()
        /// Frames after which 3.2.1 stopped a request that had not ended.
        var maximumFrames = 2_048
    }

    struct Output {
        /// Every code group of each frame, the Talker's code first.
        let frames: [[UInt32]]
        /// The model ended the speech, rather than the frame limit.
        let ended: Bool
    }

    /// 3.2.1 did not let the speech end before this many frames.
    static let minimumFrames = 2
    /// Tokens at the end of the Talker's vocabulary that are not speech.
    static let controlTokens = 1_024

    private let engine: Metal4TalkerEngine
    private let settings: Settings
    private let prompt: ExactPrompt
    private let talker: ExactTalker
    private let predictor: ExactPredictor
    private let sampler: ExactSampler
    private let scratch: ExactSampler.Scratch
    private let parameters: ExactParameters
    /// Scores, flags, the random bits, and the drawn token with its point.
    private let logits, flags, bits, drawn: any MTLBuffer

    init(
        engine: Metal4TalkerEngine, library: ExactKernelLibrary, config: Metal4Qwen3Config, settings: Settings = Settings()
    ) throws {
        let runtime = engine.runtime, vocabulary = engine.configuration.vocabSize
        self.engine = engine
        self.settings = settings
        prompt = try ExactPrompt(engine: engine, library: library, config: config)
        talker = try ExactTalker(engine: engine, library: library)
        predictor = try ExactPredictor(engine: engine, library: library, settings: settings.predictor)
        parameters = try ExactParameters(runtime)
        sampler = try ExactSampler(library, parameters, vocabulary: vocabulary, settings: settings.talker, constants: .arrays)
        scratch = try sampler.makeScratch(runtime)
        logits = try runtime.makeSharedBuffer(byteCount: vocabulary * 2, label: "Exact.Generator.Logits")
        flags = try runtime.makeSharedBuffer(byteCount: vocabulary, label: "Exact.Generator.Flags")
        bits = try runtime.makeSharedBuffer(byteCount: 4, label: "Exact.Generator.Bits")
        drawn = try runtime.makeSharedBuffer(byteCount: 8, label: "Exact.Generator.Drawn")
    }

    func run(_ request: ExactPrompt.Request, seed: UInt64) throws -> Output {
        let start = try prompt.build(request)
        let width = engine.configuration.hiddenSize
        var random = ExactRandomState(seed: seed)
        var spoken = Set<UInt32>(), frames: [[UInt32]] = []
        talker.reset()
        defer { talker.reset() }
        var step = (embeddings: start.embeddings, rows: start.rows)
        while frames.count < settings.maximumFrames {
            try Task.checkCancellation()
            // Reading a buffer keeps it, and the mapped model, in the surrounding pool.
            let ended = try autoreleasepool {
                let state = try talker.run(embeddings: step.embeddings, rows: step.rows)
                let first = try draw(state.logits, random.next(), spoken: spoken, canEnd: frames.count >= Self.minimumFrames)
                // 3.2.1 also drew the other codes of this last frame, then discarded them.
                if Int(first) == engine.configuration.codecEosTokenId { return true }
                let rest = try predictor.run(
                    hidden: state.hidden, firstCode: prompt.firstCode(first), bits: (0 ..< predictor.passes).map { _ in random.next() }
                )
                let next = frames.count * width
                let text = next < start.following.count ? start.following[next ..< next + width] : start.pad[...]
                step = (zip(rest.embedding, text).map(ExactLayerBuilder.sum), 1)
                frames.append([first] + rest.codes)
                spoken.insert(first)
                return false
            }
            if ended { return Output(frames: frames, ended: true) }
        }
        return Output(frames: frames, ended: false)
    }

    /// One flag byte for each token: 1 cannot be drawn, 2 was spoken and is penalised.
    static func marks(_ vocabulary: Int, end: Int, spoken: Set<UInt32>, canEnd: Bool) -> [UInt8] {
        var marks = [UInt8](repeating: 0, count: vocabulary)
        for token in vocabulary - controlTokens ..< vocabulary { marks[token] = 1 }
        marks[end] = canEnd ? 0 : 1
        for token in spoken { marks[Int(token)] |= 2 }
        return marks
    }

    /// Draws the first code of a frame from the Talker's scores.
    private func draw(_ scores: [UInt16], _ random: UInt32, spoken: Set<UInt32>, canEnd: Bool) throws -> UInt32 {
        try engine.runtime.requireIdle()
        let marks = Self.marks(sampler.vocabulary, end: engine.configuration.codecEosTokenId, spoken: spoken, canEnd: canEnd)
        scores.withUnsafeBytes { source in
            if let address = source.baseAddress { _ = unsafe memcpy(logits.contents(), address, source.count) }
        }
        marks.withUnsafeBytes { source in
            if let address = source.baseAddress { _ = unsafe memcpy(flags.contents(), address, source.count) }
        }
        unsafe bits.contents().storeBytes(of: random, as: UInt32.self)
        try engine.runtime.submitAndWait(
            temporaryBuffers: scratch.all + [logits, flags, bits, drawn, parameters.buffer]
        ) { encoder, table in
            sampler.encode(
                ExactPass(encoder: encoder, table: table), scratch, logits: logits.gpuAddress, flags: flags.gpuAddress,
                bits: bits.gpuAddress, token: drawn.gpuAddress, point: drawn.gpuAddress + 4
            )
        }
        return unsafe drawn.contents().load(as: UInt32.self)
    }
}
