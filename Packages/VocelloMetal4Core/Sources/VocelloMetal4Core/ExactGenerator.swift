import Foundation
import Metal

/// Generates the codes of one request as shipped 3.2.1 did, from its prompt
/// and seed. Nothing is replayed: each frame reads only what this path produced.
///
/// A frame is one GPU submission, from the Talker's pass to the embedding that the next
/// frame starts from. The CPU knows everything else about a frame beforehand, so the next
/// one is already waiting on the GPU when a frame ends.
final class ExactGenerator {
    struct Settings: Equatable {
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
    /// Frames on the GPU at once: the one that runs and the one that follows it.
    static let framesInFlight = 2

    /// What the CPU writes for a frame before it runs, and reads after it.
    private struct Slot {
        let parameters: ExactParameters
        /// Random bits for every draw.
        let bits: any MTLBuffer
        /// Every code, then the point of the first draw.
        let codes: any MTLBuffer
        var buffers: [any MTLBuffer] { [parameters.buffer, bits, codes] }
    }

    /// The request that is being spoken.
    private struct Take {
        var random: ExactRandomState
        /// BF16 rows that are added to the code embeddings: one for each of the first
        /// frames, then the pad for all the others.
        let text: any MTLBuffer
        let lastText: Int
        let residency: any MTLResidencySet
        /// Frames given to the GPU, and those of them that the CPU has not read.
        var submitted = 0
        var waiting: [Metal4Runtime.SubmissionTicket] = []
    }

    /// Whether the model ended the last speech, rather than the frame limit.
    private(set) var ended = false
    /// Rows of the last prompt.
    private(set) var promptRows = 0
    private var take: Take?

    let runtime: Metal4Runtime
    private let engine: Metal4TalkerEngine
    private let library: ExactKernelLibrary
    let settings: Settings
    private let prompt: ExactPrompt
    private let talker: ExactTalker
    private let predictor: ExactPredictor
    private let sampler: ExactSampler
    /// Copies one row, and adds two.
    private let copyRow, addRows: ExactDispatch
    /// One byte for each token: 1 cannot be drawn, 2 was spoken and is penalised.
    private let flags: any MTLBuffer
    private let zero: UInt64
    private let slots: [Slot]
    private let fixed: [any MTLBuffer]
    private let residency: any MTLResidencySet

    init(
        engine: Metal4TalkerEngine, library: ExactKernelLibrary, config: Metal4Qwen3Config, settings: Settings = Settings()
    ) throws {
        let runtime = engine.runtime, vocabulary = engine.configuration.vocabSize, width = engine.configuration.hiddenSize
        self.engine = engine
        self.runtime = runtime
        self.library = library
        self.settings = settings
        prompt = try ExactPrompt(engine: engine, library: library, config: config)
        guard prompt.firstCodes.rows >= vocabulary, vocabulary > Self.controlTokens else {
            throw Metal4Error.invalidInput("Exact generator needs an embedding for every code of the Talker.")
        }
        talker = try ExactTalker(engine: engine, library: library)
        let predictor = try ExactPredictor(engine: engine, library: library, settings: settings.predictor)
        self.predictor = predictor
        let parameters = try ExactParameters(runtime)
        sampler = try ExactSampler(library, parameters, vocabulary: vocabulary, settings: settings.talker, constants: .arrays)
        copyRow = try ExactDispatch(
            library.pipeline("vocello_exact_take_rows"), [(3, try parameters.add([UInt32(width), 0]))],
            threads: (width, 1, 1), per: (256, 1, 1)
        )
        addRows = try ExactDispatch(library.pipeline("vocello_exact_add"), threads: (width, 1, 1), per: (256, 1, 1))
        zero = try parameters.add(UInt32(0))
        flags = try runtime.makeSharedBuffer(byteCount: vocabulary, label: "Exact.Generator.Flags")
        slots = try (0 ..< Self.framesInFlight).map { _ in
            Slot(
                parameters: try ExactParameters(runtime),
                bits: try runtime.makeSharedBuffer(byteCount: (1 + predictor.passes) * 4, label: "Exact.Generator.Bits"),
                codes: try runtime.makeSharedBuffer(byteCount: (2 + predictor.passes) * 4, label: "Exact.Generator.Codes")
            )
        }
        fixed = slots.flatMap(\.buffers) + [flags, parameters.buffer]
        residency = try runtime.makeResidencySet(buffers: fixed, label: "Exact.Generator")
        runtime.attachResidencySet(residency)
    }

    deinit {
        stop()
        runtime.detachResidencySet(residency)
    }

    /// Every frame of a request.
    func run(_ request: ExactPrompt.Request, seed: UInt64) throws -> Output {
        defer { stop() }
        try start(request, seed: seed)
        var frames: [[UInt32]] = []
        while let frame = try next() { frames.append(frame) }
        return Output(frames: frames, ended: ended)
    }

    /// Builds the prompt and gives the first frame to the GPU.
    func start(_ request: ExactPrompt.Request, seed: UInt64, progress: ExactProgress? = nil) throws {
        stop()
        ended = false
        let start = try prompt.build(request)
        promptRows = start.rows
        do {
            // Reading or filling a buffer keeps it in the surrounding pool.
            try autoreleasepool {
                flags.write(Self.marks(sampler.vocabulary, end: engine.configuration.codecEosTokenId))
                let text = try runtime.makeSharedBuffer(copying: start.following + start.pad, label: "Exact.Generator.Text")
                let set = try runtime.makeResidencySet(buffers: [text], label: "Exact.Generator.Text")
                runtime.attachResidencySet(set)
                take = Take(
                    random: ExactRandomState(seed: seed), text: text,
                    lastText: start.following.count / engine.configuration.hiddenSize, residency: set
                )
                if settings.maximumFrames > 0 { try submit(start, progress: progress) }
            }
        } catch {
            stop()
            throw error
        }
    }

    /// Every code group of the next frame, or nil when the speech is over. The GPU can then
    /// still be busy with a frame that nobody needs. An error or a cancellation ends the speech.
    ///
    /// - Parameter ahead: how many frames after this one the GPU may already have.
    func next(ahead: Int = framesInFlight - 1) throws -> [UInt32]? {
        do {
            try Task.checkCancellation()
            return try autoreleasepool { try nextInPool(ahead) }
        } catch {
            stop()
            throw error
        }
    }

    /// Ends the speech and waits until the GPU has finished with it. After a fault or a timeout
    /// the runtime refuses all further work.
    func stop() {
        drop()
        talker.settle()
    }

    private func nextInPool(_ ahead: Int) throws -> [UInt32]? {
        while let take, take.waiting.count <= ahead, take.waiting.count < slots.count,
              take.submitted < settings.maximumFrames { try submit() }
        guard var take, !take.waiting.isEmpty else {
            drop()
            return nil
        }
        let slot = slots[(take.submitted - take.waiting.count) % slots.count]
        try runtime.waitForSubmission(take.waiting.removeFirst())
        self.take = take
        let codes: [UInt32] = slot.codes.read(1 + predictor.passes)
        // 3.2.1 also drew the other codes of this last frame, then discarded them.
        guard Int(codes[0]) != engine.configuration.codecEosTokenId else {
            ended = true
            drop()
            return nil
        }
        guard Int(codes[0]) < sampler.vocabulary - Self.controlTokens else {
            throw Metal4Error.gpuExecutionFailed("The Talker's scores are not numbers.")
        }
        return codes
    }

    /// Frames that are still on the GPU keep the memory they use.
    private func drop() {
        guard let take else { return }
        self.take = nil
        talker.reset()
        runtime.detachResidencySet(take.residency)
    }

    /// The flags of the first frame.
    static func marks(_ vocabulary: Int, end: Int) -> [UInt8] {
        var marks = [UInt8](repeating: 0, count: vocabulary)
        for token in vocabulary - controlTokens ..< vocabulary { marks[token] = 1 }
        marks[end] = 1
        return marks
    }

    // MARK: - One frame

    /// Gives the next frame to the GPU. Only the first one has a prompt.
    private func submit(_ start: ExactPrompt.Output? = nil, progress: ExactProgress? = nil) throws {
        guard var take else { return }
        let slot = slots[take.submitted % slots.count], rowBytes = engine.configuration.hiddenSize * 2
        slot.bits.write((0 ... predictor.passes).map { _ in take.random.next() })
        slot.parameters.clear()
        let nextCanEnd = take.submitted + 1 >= Self.minimumFrames
        let mark = try ExactDispatch(
            library.pipeline("vocello_exact_mark"),
            [(2, try slot.parameters.add([UInt32(engine.configuration.codecEosTokenId), nextCanEnd ? 1 : 0]))],
            threads: (1, 1, 1), per: (1, 1, 1)
        )
        let text = take.text.gpuAddress + UInt64(min(take.submitted, take.lastText) * rowBytes)
        let ticket = try talker.submit(
            start?.embeddings, rows: start?.rows ?? 1, slot.parameters,
            retainedBuffers: fixed + predictor.buffers + [take.text], progress: progress
        ) { pass, hidden, logits in
            let first = slot.codes.gpuAddress, table = prompt.firstCodes.address
            pass.run(copyRow, [zero, hidden, predictor.input])
            sampler.encode(
                pass, logits: logits, flags: flags.gpuAddress, bits: slot.bits.gpuAddress,
                token: first, point: first + UInt64(1 + predictor.passes) * 4
            )
            pass.run(mark, [first, flags.gpuAddress])
            pass.run(copyRow, [first, table, predictor.input + UInt64(rowBytes)])
            pass.run(copyRow, [first, table, predictor.total])
            pass.barrier()
            predictor.encode(pass, bits: slot.bits.gpuAddress + 4, codes: first + 4)
            pass.run(addRows, [predictor.total, text, talker.nextRow])
            // The next submission reads this row.
            pass.barrier()
        }
        take.waiting.append(ticket)
        take.submitted += 1
        self.take = take
    }
}
