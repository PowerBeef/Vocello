import Foundation
import Metal

/// The FP32 speech decoder as shipped 3.2.1 streamed it: codes in, 24 kHz samples
/// out, with the state that each step leaves for the next one.
///
/// The number of frames in a step selects MLX's kernels, so the same codes in
/// other steps can round differently. `referenceSteps` and `takeSteps` give the
/// steps of 3.2.1.
///
/// Not a product path yet. The engine does not call it.
final class ExactMimiDecoder {
    static let samplesPerFrame = 1_920
    static let codebooks = 16
    /// 3.2.1 never decoded more frames in one step.
    static let largestStep = 25

    /// The steps in which 3.2.1 decoded the voice codes of a Clone before a streamed take,
    /// and everything when it did not stream.
    static func referenceSteps(_ frames: Int) -> [Int] { steps(frames, first: largestStep, later: largestStep) }

    /// Frames in the first step of a streamed take in 3.2.1, which depend on the device.
    enum FirstStep: Int {
        /// Macs with more than 10 GB of memory.
        case usual = 4
        /// iPhones, iPads and smaller Macs.
        case constrained = 7
    }

    /// The steps in which 3.2.1 streamed a take. Later ones were twice as long as the
    /// first, except for a Built-in Voice.
    static func takeSteps(_ frames: Int, first: FirstStep, builtInVoice: Bool) -> [Int] {
        steps(
            frames, first: takeStep(after: 0, first: first, builtInVoice: builtInVoice),
            later: takeStep(after: first.rawValue, first: first, builtInVoice: builtInVoice)
        )
    }

    /// The length of the step that follows this many frames of a streamed take. Only the last can be shorter.
    static func takeStep(after frames: Int, first: FirstStep, builtInVoice: Bool) -> Int {
        first.rawValue * (frames == 0 || builtInVoice ? 1 : 2)
    }

    private static func steps(_ frames: Int, first: Int, later: Int) -> [Int] {
        var steps: [Int] = []
        var left = frames
        while left > 0 {
            steps.append(min(left, steps.isEmpty ? first : later))
            left -= steps[steps.count - 1]
        }
        return steps
    }

    /// The state after the codes of one voice sample.
    private struct Voice {
        let codes: [[UInt32]]
        let cache, history: [UInt8]
        var byteCount: Int { cache.count + history.count }
    }

    /// How much is kept of recent voices: 528 KiB for each, and 64 KiB for each frame of
    /// its sample.
    struct VoiceLimits {
        var voices, bytes: Int
        /// The limits of 3.2.1.
        #if os(iOS)
        static let shipped = VoiceLimits(voices: 1, bytes: 48 << 20)
        #else
        static let shipped = VoiceLimits(voices: 4, bytes: 96 << 20)
        #endif
    }

    private let library: ExactKernelLibrary
    private let runtime: Metal4Runtime
    private let network: Network
    private let cache: ExactKeyValueCache
    private let inverseFrequencies: any MTLBuffer
    private let residency: any MTLResidencySet
    private var workspace: Workspace?
    /// The step that the GPU decodes now.
    private var running: (ticket: Metal4Runtime.SubmissionTicket, work: Workspace)?
    private(set) var offset = 0
    /// The most recent last.
    private var voices: [Voice] = []
    private let voiceLimits: VoiceLimits
    /// The mapped weights and what is computed from them. Metal 4 commands do not
    /// keep their buffers alive.
    private let fixed: [any MTLBuffer]

    init(
        weights: MappedSafetensors, library: ExactKernelLibrary, cacheStep: Int = 256, voiceLimits: VoiceLimits = .shipped
    ) throws {
        self.library = library
        self.voiceLimits = voiceLimits
        self.runtime = library.runtime
        let network = try Network(weights, library.runtime)
        self.network = network
        cache = ExactKeyValueCache(
            library.runtime, layers: network.layers.count, heads: Network.heads, rowBytes: Network.headDim * 4,
            step: cacheStep
        )
        inverseFrequencies = try library.runtime.makeSharedBuffer(
            byteCount: Network.headDim / 2 * 4, label: "Exact.DecoderFrequencies"
        )
        fixed = [weights.buffer, network.prepared, network.history, inverseFrequencies]
        residency = try library.runtime.makeResidencySet(buffers: fixed, label: "Exact.Decoder")
        runtime.attachResidencySet(residency)
        try prepare()
        reset()
    }

    deinit {
        settle()
        runtime.detachResidencySet(residency)
    }

    /// Waits for a step that nobody will read.
    private func settle() {
        if let running { runtime.settle(running.ticket) }
        running = nil
    }

    /// Forgets everything decoded so far, but not the recent voices.
    func reset() {
        // The GPU may still be writing the history.
        settle()
        cache.reset()
        offset = 0
        _ = unsafe memset(network.history.contents(), 0, network.history.length)
    }

    /// Starts a Clone with the codes of its voice sample. Like 3.2.1 it keeps the state
    /// they leave, so the next take of a recent voice does not decode them again. After an
    /// error the decoder has decoded nothing.
    func start(voice codes: [[UInt32]]) throws {
        reset()
        guard !codes.isEmpty else { return }
        do {
            if let known = voices.firstIndex(where: { $0.codes == codes }) {
                try Task.checkCancellation()
                try runtime.requireNotPoisoned()
                voices.append(voices.remove(at: known))
                return try autoreleasepool { try restore(voices[voices.count - 1]) }
            }
            for count in Self.referenceSteps(codes.count) {
                try Task.checkCancellation()
                _ = try decode(Array(codes[offset ..< offset + count]))
            }
        } catch {
            reset()
            throw error
        }
        // Older voices make room first. The new one stays even when it is larger than the limit.
        let size = cache.byteCount(rows: offset) + network.history.length
        while !voices.isEmpty,
              voices.count >= voiceLimits.voices || voices.reduce(size, { $0 + $1.byteCount }) > voiceLimits.bytes {
            voices.removeFirst()
        }
        voices.append(autoreleasepool { currentState(codes) })
    }

    /// Decodes a whole take from a fresh state, as 3.2.1 did without streaming. The voice
    /// codes of a Clone and the take are one list there, so a step can hold the end of one
    /// and the start of the other, and the state of a recent voice is of no use. A Clone
    /// without a transcript has no voice codes. Returns the samples of the take, and leaves
    /// the decoder as it was after `reset`.
    func decodeWhole(_ take: [[UInt32]], voice: [[UInt32]] = []) throws -> [Float] {
        reset()
        guard !take.isEmpty else { return [] }
        defer { reset() }
        let codes = voice + take
        // Growing step by step would hold the old and the new cache at once.
        try autoreleasepool { try cache.reserve(codes.count, keeping: 0) }
        var samples: [Float] = []
        samples.reserveCapacity(take.count * Self.samplesPerFrame)
        for count in Self.referenceSteps(codes.count) {
            try Task.checkCancellation()
            let ofVoice = min(count, max(0, voice.count - offset))
            let step = try decode(Array(codes[offset ..< offset + count]))
            samples += step.dropFirst(ofVoice * Self.samplesPerFrame)
        }
        return samples
    }

    /// Gives the memory of recent voices back.
    func forgetVoices() { voices = [] }

    private func currentState(_ codes: [[UInt32]]) -> Voice {
        let history = unsafe UnsafeRawBufferPointer(start: network.history.contents(), count: network.history.length)
        return unsafe Voice(codes: codes, cache: cache.copy(rows: offset), history: [UInt8](history))
    }

    private func restore(_ voice: Voice) throws {
        try cache.restore(voice.cache, rows: voice.codes.count)
        voice.history.withUnsafeBytes { source in
            if let address = source.baseAddress {
                _ = unsafe memcpy(network.history.contents(), address, source.count)
            }
        }
        offset = voice.codes.count
    }

    /// Decodes the next step, given as the 16 codes of each frame. An error before the
    /// GPU starts leaves the state as it was. After a later one the runtime refuses all
    /// work, so the decoder cannot continue from a state that is half written.
    func decode(_ frames: [[UInt32]]) throws -> [Float] {
        try begin(frames)
        return try finish()
    }

    /// Gives the next step to the GPU, which can run other work beside it. The step before
    /// must have been finished.
    func begin(_ frames: [[UInt32]]) throws {
        // A temporary buffer that is read or filled stays in the surrounding pool.
        try autoreleasepool { try beginInPool(frames) }
    }

    /// Whether `finish` has nothing to wait for.
    var hasFinished: Bool { running.map { runtime.hasCompleted($0.ticket) } ?? true }

    /// Waits for the step that was begun last and returns its samples. Without one there are none.
    func finish() throws -> [Float] {
        guard let (ticket, work) = running else { return [] }
        running = nil
        try runtime.waitForSubmission(ticket)
        return autoreleasepool { work.b.read(work.frames * Self.samplesPerFrame) }
    }

    private func beginInPool(_ frames: [[UInt32]]) throws {
        let count = frames.count
        guard running == nil else {
            throw Metal4Error.invalidInput("The exact speech decoder takes one step at a time.")
        }
        guard (1 ... Self.largestStep).contains(count) else {
            throw Metal4Error.invalidInput("The exact speech decoder takes 1 to \(Self.largestStep) frames.")
        }
        guard frames.allSatisfy({ $0.count == Self.codebooks && $0.allSatisfy { $0 < UInt32(Network.entries) } }) else {
            throw Metal4Error.invalidInput("Speech codes are outside their codebooks.")
        }
        let work: Workspace
        if let workspace, workspace.frames == count {
            work = workspace
        } else {
            workspace = nil
            work = try Workspace(runtime, frames: count)
            workspace = work
        }
        let codes = try runtime.makeSharedBuffer(
            copying: (0 ..< Self.codebooks).flatMap { book in frames.map { $0[book] } }, label: "Exact.Codes"
        )
        let keys = offset + count
        try cache.reserve(keys, keeping: offset)
        let mask = count == 1 ? nil : try Self.causalMask(runtime, rows: count, keys: keys)
        let parameters = try ExactParameters(runtime, capacity: 65_536)
        let ticket = try runtime.submitAsync(
            temporaryBuffers: work.buffers + [codes, parameters.buffer] + (mask.map { [$0] } ?? []),
            retainedBuffers: fixed + cache.keys + cache.values
        ) { encoder, table in
            let step = Step(
                decoder: self, work: work, pass: ExactPass(encoder: encoder, table: table),
                layers: ExactLayerBuilder(
                    library: library, parameters: parameters, epsilon: Network.epsilon, scalar: .float32
                )
            )
            try step.run(codes: codes, mask: mask, keys: keys)
        }
        offset = keys
        running = (ticket, work)
    }

    /// 3.2.1 multiplied "is later" by -1e9, so allowed positions hold negative zero.
    static func causalMask(_ runtime: Metal4Runtime, rows: Int, keys: Int) throws -> any MTLBuffer {
        var values = [Float](repeating: -0.0, count: rows * keys)
        for row in 0 ..< rows - 1 {
            for key in keys - rows + row + 1 ..< keys { values[row * keys + key] = -1e9 }
        }
        return try runtime.makeSharedBuffer(copying: values, label: "Exact.DecoderMask")
    }

    /// Puts the filters in MLX's order and computes what never changes.
    private func prepare() throws {
        let parameters = try ExactParameters(runtime)
        try runtime.submitAndWait(temporaryBuffers: [parameters.buffer], retainedBuffers: fixed) { encoder, table in
            let pass = ExactPass(encoder: encoder, table: table)
            try pass.order(network.filters, library, parameters)
            for snake in network.snakes {
                try pass.run(
                    ExactDispatch(
                        library.pipeline("vocello_exact_snake_table"), threads: (snake.width, 1, 1), per: (32, 1, 1)
                    ),
                    [snake.alpha, snake.beta, snake.rate, snake.share]
                )
            }
            let half = Network.headDim / 2
            try pass.run(
                ExactDispatch(
                    library.pipeline("vocello_exact_inverse_frequencies"),
                    [(1, try parameters.add(Network.rotaryBase)), (2, try parameters.add(UInt32(half)))],
                    threads: (half, 1, 1), per: (half, 1, 1)
                ),
                [inverseFrequencies.gpuAddress]
            )
        }
    }
}

// MARK: - Network

extension ExactMimiDecoder {
    typealias Upsampling = ExactUpsampling

    struct Dense {
        let inputs, outputs: Int
        let weight: UInt64
        let bias: UInt64?
    }

    /// A convolution that sees only the past. `history` keeps the rows before its input.
    struct Convolution {
        let inputs, outputs, taps, dilation: Int
        let filter, bias, history: UInt64
        var padding: Int { (taps - 1) * dilation }
    }

    struct Snake {
        let width: Int
        let alpha, beta, rate, share: UInt64
    }

    struct TransformerLayer {
        let inputNorm, postNorm, attentionScale, activationScale: UInt64
        let query, key, value, output, gate, up, down: Dense
    }

    /// Two short filters around a wide product, for each upsampled row.
    struct ConvNeXt {
        let upsampling: Upsampling
        let depthwise: Convolution
        let normWeight, normBias, gamma: UInt64
        let expand, contract: Dense
    }

    struct Residual {
        let first, second: Snake
        let wide, narrow: Convolution
    }

    struct Block {
        let snake: Snake
        let upsampling: Upsampling
        let residuals: [Residual]
    }

    /// Every layer with its weight addresses. Products read the mapped file. Filters
    /// longer than one tap are copied, because MLX reads them in another order.
    final class Network {
        static let entries = 2_048, heads = 16, headDim = 64, hidden = 512, expanded = 1_024, latent = 1_024
        static let epsilon: Float = 1e-5, rotaryBase: Float = 10_000
        static let widths = [1_536, 768, 384, 192, 96], rates = [8, 5, 4, 3], dilations = [1, 3, 9]

        let prepared, history: any MTLBuffer
        /// The sum and the usage of each codebook.
        let codebooks: [UInt64]
        let firstProjection, restProjection, entry, initial, last: Convolution
        let input, output: Dense
        let layers: [TransformerLayer]
        let norm: UInt64
        let upsamplings: [ConvNeXt]
        let blocks: [Block]
        let lastSnake: Snake
        let filters: [ExactFilter]
        let snakes: [Snake]

        init(_ weights: MappedSafetensors, _ runtime: Metal4Runtime) throws {
            func shape(_ name: String) throws -> [Int] { try weights.tensor("decoder.\(name)").shape }
            // Room for every reordered filter and both values of every snake.
            let copied = weights.tensors.values.filter { view in
                view.name.hasPrefix("decoder.") && (
                    view.name.hasSuffix(".alpha") || view.name.hasSuffix(".beta")
                        || (view.name.hasSuffix(".conv.weight") && (view.shape.last ?? 1) > 1))
            }
            let copies = try runtime.makeSharedBuffer(
                byteCount: copied.reduce(0) { $0 + $1.byteLength }, label: "Exact.DecoderFilters"
            )
            let lookback = Self.widths.dropFirst().reduce(0) { $0 + 6 * (1 + 3 + 9) * $1 }
                + Self.widths.dropLast().reduce(0, +)
            let kept = try runtime.makeSharedBuffer(
                byteCount: (2 * Self.hidden + 3 * 6 * Self.latent + lookback + 6 * 96) * 4, label: "Exact.DecoderHistory"
            )
            (prepared, history) = (copies, kept)
            var (copiesUsed, keptUsed) = (0, 0)
            var filters: [ExactFilter] = []
            var snakes: [Snake] = []

            func take(_ buffer: any MTLBuffer, _ used: inout Int, _ floats: Int) throws -> UInt64 {
                let start = used
                used += floats * 4
                guard used <= buffer.length else {
                    throw Metal4Error.invalidSafetensors("The speech decoder has unexpected layers.")
                }
                return buffer.gpuAddress + UInt64(start)
            }
            func tensor(_ name: String, _ shape: [Int]) throws -> UInt64 {
                let view = try weights.tensor("decoder.\(name)")
                guard view.dtype == .f32, view.shape == shape else {
                    throw Metal4Error.invalidSafetensors("A speech decoder tensor has an unexpected shape.")
                }
                return try weights.gpuAddress(for: view)
            }
            func dense(_ name: String, _ inputs: Int, _ outputs: Int, biased: Bool) throws -> Dense {
                Dense(
                    inputs: inputs, outputs: outputs, weight: try tensor("\(name).weight", [outputs, inputs]),
                    bias: biased ? try tensor("\(name).bias", [outputs]) : nil
                )
            }
            func filter(_ name: String, outputs: Int, inputs: Int, taps: Int, transposed: Bool) throws -> UInt64 {
                let source = try tensor(name, transposed ? [inputs, outputs, taps] : [outputs, inputs, taps])
                // One tap is already in order.
                guard taps > 1 else { return source }
                let target = try take(copies, &copiesUsed, outputs * inputs * taps)
                filters.append(ExactFilter(
                    source: source, target: target, outputs: outputs, taps: taps, inputs: inputs,
                    outputStride: transposed ? taps : inputs * taps, inputStride: transposed ? outputs * taps : taps
                ))
                return target
            }
            func convolution(
                _ name: String, _ inputs: Int, _ outputs: Int, taps: Int, dilation: Int = 1, biased: Bool = true
            ) throws -> Convolution {
                let padding = (taps - 1) * dilation
                return Convolution(
                    inputs: inputs, outputs: outputs, taps: taps, dilation: dilation,
                    filter: try filter("\(name).weight", outputs: outputs, inputs: inputs, taps: taps, transposed: false),
                    bias: biased ? try tensor("\(name).bias", [outputs]) : 0,
                    history: padding == 0 ? 0 : try take(kept, &keptUsed, padding * inputs)
                )
            }
            func snake(_ name: String, _ width: Int) throws -> Snake {
                let made = Snake(
                    width: width, alpha: try tensor("\(name).alpha", [width]), beta: try tensor("\(name).beta", [width]),
                    rate: try take(copies, &copiesUsed, width), share: try take(copies, &copiesUsed, width)
                )
                snakes.append(made)
                return made
            }
            func upsampling(_ name: String, _ inputs: Int, _ outputs: Int, taps: Int, stride: Int) throws -> Upsampling {
                Upsampling(
                    inputs: inputs, outputs: outputs, taps: taps, stride: stride,
                    filter: try filter("\(name).weight", outputs: outputs, inputs: inputs, taps: taps, transposed: true),
                    bias: try tensor("\(name).bias", [outputs]),
                    context: taps == stride ? nil : try take(kept, &keptUsed, inputs)
                )
            }

            codebooks = try (0 ..< ExactMimiDecoder.codebooks).flatMap { book in
                let name = book == 0 ? "quantizer.rvq_first.vq.layers.0" : "quantizer.rvq_rest.vq.layers.\(book - 1)"
                return [
                    try tensor("\(name)._codebook.embedding_sum", [Self.entries, Self.hidden / 2]),
                    try tensor("\(name)._codebook.cluster_usage", [Self.entries]),
                ]
            }
            func projection(_ name: String) throws -> Convolution {
                try convolution("quantizer.\(name).output_proj", Self.hidden / 2, Self.hidden, taps: 1, biased: false)
            }
            firstProjection = try projection("rvq_first")
            restProjection = try projection("rvq_rest")
            entry = try convolution("pre_conv.conv", Self.hidden, Self.latent, taps: 3)

            input = try dense("pre_transformer.input_proj", Self.latent, Self.hidden, biased: true)
            layers = try (0 ..< 8).map { index in
                let name = "pre_transformer.layers.\(index)"
                let width = Self.heads * Self.headDim
                return TransformerLayer(
                    inputNorm: try tensor("\(name).input_layernorm.weight", [Self.hidden]),
                    postNorm: try tensor("\(name).post_attention_layernorm.weight", [Self.hidden]),
                    attentionScale: try tensor("\(name).self_attn_layer_scale.scale", [Self.hidden]),
                    activationScale: try tensor("\(name).mlp_layer_scale.scale", [Self.hidden]),
                    query: try dense("\(name).self_attn.q_proj", Self.hidden, width, biased: false),
                    key: try dense("\(name).self_attn.k_proj", Self.hidden, width, biased: false),
                    value: try dense("\(name).self_attn.v_proj", Self.hidden, width, biased: false),
                    output: try dense("\(name).self_attn.o_proj", width, Self.hidden, biased: false),
                    gate: try dense("\(name).mlp.gate_proj", Self.hidden, Self.expanded, biased: false),
                    up: try dense("\(name).mlp.up_proj", Self.hidden, Self.expanded, biased: false),
                    down: try dense("\(name).mlp.down_proj", Self.expanded, Self.hidden, biased: false)
                )
            }
            norm = try tensor("pre_transformer.norm.weight", [Self.hidden])
            output = try dense("pre_transformer.output_proj", Self.hidden, Self.latent, biased: true)

            upsamplings = try (0 ..< 2).map { index in
                let width = Self.latent
                let name = "upsample.\(index)"
                return ConvNeXt(
                    upsampling: try upsampling("\(name).0.conv", width, width, taps: 2, stride: 2),
                    depthwise: Convolution(
                        inputs: width, outputs: width, taps: 7, dilation: 1,
                        filter: try tensor("\(name).1.dwconv.conv.weight", [width, 1, 7]),
                        bias: try tensor("\(name).1.dwconv.conv.bias", [width]),
                        history: try take(kept, &keptUsed, 6 * width)
                    ),
                    normWeight: try tensor("\(name).1.norm.weight", [width]),
                    normBias: try tensor("\(name).1.norm.bias", [width]),
                    gamma: try tensor("\(name).1.gamma", [width]),
                    expand: try dense("\(name).1.pwconv1", width, 4 * width, biased: true),
                    contract: try dense("\(name).1.pwconv2", 4 * width, width, biased: true)
                )
            }

            initial = try convolution("decoder.0.conv", Self.latent, Self.widths[0], taps: 7)
            blocks = try Self.rates.enumerated().map { index, rate in
                let name = "decoder.\(index + 1).block"
                let (wide, narrow) = (Self.widths[index], Self.widths[index + 1])
                return Block(
                    snake: try snake("\(name).0", wide),
                    upsampling: try upsampling("\(name).1.conv", wide, narrow, taps: 2 * rate, stride: rate),
                    residuals: try Self.dilations.enumerated().map { unit, dilation in
                        let name = "\(name).\(unit + 2)"
                        return Residual(
                            first: try snake("\(name).act1", narrow), second: try snake("\(name).act2", narrow),
                            wide: try convolution("\(name).conv1.conv", narrow, narrow, taps: 7, dilation: dilation),
                            narrow: try convolution("\(name).conv2.conv", narrow, narrow, taps: 1)
                        )
                    }
                )
            }
            lastSnake = try snake("decoder.5", 96)
            last = try convolution("decoder.6.conv", 96, 1, taps: 7)
            self.filters = filters
            self.snakes = snakes
        }
    }

    /// Buffers for steps of one length. Every stage shares the first three, which
    /// fit the longest look-back and all rows of the last block.
    final class Workspace {
        static let scratchLimit = 32 << 20

        let frames: Int
        let x, a, b, scratch, parts: any MTLBuffer
        var buffers: [any MTLBuffer] { [x, a, b, scratch, parts] }

        init(_ runtime: Metal4Runtime, frames: Int) throws {
            func make(_ bytes: Int, _ label: String) throws -> any MTLBuffer {
                try runtime.makeSharedBuffer(byteCount: bytes, label: "Exact.Decoder\(label)")
            }
            self.frames = frames
            let shared = (6 * 9 + frames * ExactMimiDecoder.samplesPerFrame) * 96 * 4
            x = try make(shared, "X")
            a = try make(shared, "A")
            b = try make(shared, "B")
            // The unfolded input of the first and the last block, whichever is larger.
            let needed = max((4 * frames + 2) * 8 * 16 * 1_536, (640 * frames + 2) * 3 * 6 * 192) * 4
            scratch = try make(min(needed, Self.scratchLimit), "Scratch")
            parts = try make(8 << 20, "Parts")
        }
    }
}

// MARK: - One step

extension ExactMimiDecoder {
    /// Encodes one streaming step. All arrays are FP32 `[rows, channels]`.
    private struct Step: ExactFloatSteps {
        let decoder: ExactMimiDecoder
        let work: Workspace
        let pass: ExactPass
        let layers: ExactLayerBuilder

        var scratch: any MTLBuffer { work.scratch }
        var parts: any MTLBuffer { work.parts }
        private var network: Network { decoder.network }

        /// Leaves the samples in `work.b`.
        func run(codes: any MTLBuffer, mask: (any MTLBuffer)?, keys: Int) throws {
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            var rows = work.frames

            // Codes to the transformer's input.
            let half = rows * Network.hidden / 2, whole = rows * Network.hidden
            try look(up: codes.gpuAddress, books: 0 ..< 1, to: b)
            try look(up: codes.gpuAddress, books: 1 ..< codebooks, to: b.floats(half))
            try convolve(network.firstProjection, b, a, rows)
            try convolve(network.restProjection, b.floats(half), a.floats(whole), rows)
            try each("vocello_exact_add_float", [a, a.floats(whole), x.floats(2 * Network.hidden)], whole)
            try convolve(network.entry, x, a, rows)
            try transform(a, to: x, scratch: b, mask: mask, keys: keys)

            // Two rows from each, twice. Each target keeps room for six rows of history.
            let room = 6 * Network.latent
            try refine(network.upsamplings[0], x, into: a, spare: x, rows)
            try refine(network.upsamplings[1], a.floats(room), into: x, spare: a, 2 * rows)
            rows *= 4

            try convolve(network.initial, x, b, rows)
            var signal = b
            for block in network.blocks {
                signal = try grow(block, signal, rows)
                rows *= block.upsampling.stride
                for residual in block.residuals { try add(residual, to: signal, rows) }
            }
            try activate(network.lastSnake, signal, a.floats(network.last.padding * network.last.inputs), rows)
            try convolve(network.last, a, x, rows)
            try each("vocello_exact_clip", [x, b], rows)
        }

        // MARK: Stages

        private func look(up codes: UInt64, books: Range<Int>, to out: UInt64) throws {
            let (width, rows) = (Network.hidden / 2, work.frames)
            let table = try parameters.add(Array(network.codebooks[2 * books.lowerBound ..< 2 * books.upperBound]))
            try dispatch(
                "vocello_exact_codebooks", [codes + UInt64(books.lowerBound * rows * 4), table, out],
                [(3, try parameters.add([UInt32(width), UInt32(books.count), UInt32(rows)]))],
                threads: (width, rows, 1), per: (width, 1, 1)
            )
        }

        private func transform(
            _ source: UInt64, to out: UInt64, scratch: UInt64, mask: (any MTLBuffer)?, keys: Int
        ) throws {
            let (rows, hidden, heads, dim) = (work.frames, Network.hidden, Network.heads, Network.headDim)
            let cache = decoder.cache
            // The working arrays take a small part of the space that the last block needs.
            var next = scratch
            func array(_ width: Int) -> UInt64 {
                defer { next = next.floats(rows * width) }
                return next
            }
            let state = array(hidden), norm = array(hidden), sums = array(1), cosine = array(dim), sine = array(dim)
            let query = array(heads * dim), key = array(heads * dim), value = array(heads * dim)
            let turned = array(heads * dim), attended = array(heads * dim)
            let gate = array(Network.expanded), up = array(Network.expanded)

            let square = try layers.elementwise("vocello_exact_square", rows * hidden)
            let total = try layers.rowSums(rows: rows, width: hidden)
            let scale = try ExactDispatch(
                library.pipeline("vocello_exact_rms_scale"),
                [(4, try parameters.add([
                    UInt32(hidden), (1 / Float(hidden)).bitPattern, layers.epsilon.bitPattern,
                ]))],
                threads: (hidden, rows, 1), per: (256, 1, 1)
            )
            func normalise(_ weight: UInt64) {
                step(square, [state, norm])
                step(total, [norm, sums])
                step(scale, [state, sums, weight, norm])
            }
            let stored = try layers.layout(heads, dim, stride: cache.capacity, first: keys - rows)
            let rotate = try library.pipeline("vocello_exact_rotate_float")
            let rotateQuery = try ExactDispatch(
                rotate, [(4, try layers.layout(heads, dim, stride: rows, first: 0))], threads: (dim, rows, heads), per: (dim, 1, 1)
            )
            let rotateKey = try ExactDispatch(rotate, [(4, stored)], threads: (dim, rows, heads), per: (dim, 1, 1))
            let storeValue = try ExactDispatch(
                library.pipeline("vocello_exact_split_heads_float"), [(2, stored)],
                threads: (dim, rows, heads), per: (dim, 1, 1)
            )
            let attention: (product: ExactDispatch, join: ExactDispatch?)
            // What the first of two passes leaves for the second.
            var second: ExactDispatch?, partial: [UInt64] = []
            let choice = library.rules.attention(rows: rows, keys: keys, queryHeads: heads, keyHeads: heads)
            switch choice {
            case .vector:
                attention = try layers.vectorAttention(
                    heads: heads, keyHeads: heads, dim: dim, rows: rows, keys: keys, capacity: cache.capacity, mask: mask
                )
            case .accelerated, .steel:
                guard let mask else { throw Metal4Error.invalidInput("Attention over several rows requires its mask.") }
                attention = (try layers.blockAttention(
                    heads: heads, keyHeads: heads, dim: dim, rows: rows, keys: keys, capacity: cache.capacity,
                    mask: mask, accelerated: choice == .accelerated
                ), nil)
            case .twoPass(let blocks):
                // Max and Ultra GPUs change kernels from 1,024 frames on.
                let passes = try layers.twoPassAttention(
                    heads: heads, keyHeads: heads, dim: dim, rows: rows, keys: keys, capacity: cache.capacity,
                    blocks: blocks, mask: mask
                )
                attention = (passes.first, passes.join)
                second = passes.second
                partial = [array(heads * blocks * dim), array(heads * blocks), array(heads * blocks)]
            }
            guard next <= scratch + UInt64(work.b.length) else {
                throw Metal4Error.invalidInput("The exact speech decoder does not support a take this long on this GPU.")
            }

            try multiply(network.input, source, state, rows)
            try dispatch(
                "vocello_exact_rotary_table_float", [decoder.inverseFrequencies.gpuAddress, cosine, sine],
                [(3, try parameters.add([
                    UInt32(keys - rows), UInt32(dim / 2), library.rules.phaseFactorMask(rows: rows),
                ]))],
                threads: (dim, rows, 1), per: (dim, 1, 1)
            )
            for (index, layer) in network.layers.enumerated() {
                let keyCache = cache.keys[index].gpuAddress, valueCache = cache.values[index].gpuAddress
                normalise(layer.inputNorm)
                try multiply(layer.query, norm, query, rows)
                try multiply(layer.key, norm, key, rows)
                try multiply(layer.value, norm, value, rows)
                pass.run(rotateQuery, [query, cosine, sine, turned])
                pass.run(rotateKey, [key, cosine, sine, keyCache])
                step(storeValue, [value, valueCache])
                let perHead = attention.join == nil ? attended : query
                if let second {
                    step(attention.product, [turned, keyCache, valueCache] + partial)
                    step(second, partial + [perHead])
                } else {
                    step(attention.product, [turned, keyCache, valueCache, perHead])
                }
                if let join = attention.join { step(join, [query, attended]) }
                try multiply(layer.output, attended, norm, rows)
                try add(norm, scaledBy: layer.attentionScale, to: state, rows, hidden)
                normalise(layer.postNorm)
                try multiply(layer.gate, norm, gate, rows)
                try multiply(layer.up, norm, up, rows)
                try each("vocello_exact_swiglu_float", [gate, up, gate], rows * Network.expanded)
                try multiply(layer.down, gate, norm, rows)
                try add(norm, scaledBy: layer.activationScale, to: state, rows, hidden)
            }
            normalise(network.norm)
            try multiply(network.output, norm, out, rows)
        }

        /// Doubles the rows. The result follows six rows of history in `target`.
        private func refine(
            _ layer: ConvNeXt, _ source: UInt64, into target: UInt64, spare: UInt64, _ rows: Int
        ) throws {
            let width = Network.latent, count = 2 * rows, history = layer.depthwise.padding * width
            let fresh = target.floats(history), work = work.b.gpuAddress
            try upsample(layer.upsampling, source, fresh, rows)
            try copy(layer.depthwise.history, target, history)
            try dispatch(
                "vocello_exact_depthwise", [target, layer.depthwise.filter, layer.depthwise.bias, work],
                [(4, try parameters.add([UInt32(width), UInt32(layer.depthwise.taps)]))],
                threads: (width, count, 1), per: (256, 1, 1)
            )
            try copy(target.floats(count * width), layer.depthwise.history, history)
            step(
                try layers.layerNorm(rows: count, width: width, epsilon: 1e-6),
                [work, layer.normWeight, layer.normBias, work]
            )
            try multiply(layer.expand, work, spare, count)
            try each("vocello_exact_gelu", [spare], count * 4 * width)
            try multiply(layer.contract, spare, work, count)
            try add(work, scaledBy: layer.gamma, to: fresh, count, width)
        }

        /// Upsamples into `work.x` and returns where the new rows start.
        private func grow(_ block: Block, _ source: UInt64, _ rows: Int) throws -> UInt64 {
            let layer = block.upsampling
            let (x, a) = (work.x.gpuAddress, work.a.gpuAddress)
            let fresh = a.floats(layer.inputs)
            try activate(block.snake, source, fresh, rows)
            guard let context = layer.context else {
                throw Metal4Error.invalidInput("A decoder block needs the row before its input.")
            }
            // Only the first step has nothing before it. 3.2.1 recomputed the rows of
            // the context in every other step and dropped them.
            let continues = decoder.offset > 0
            if continues { try copy(context, a, layer.inputs) }
            try upsample(layer, continues ? a : fresh, x, rows + (continues ? 1 : 0))
            try copy(fresh.floats((rows - 1) * layer.inputs), context, layer.inputs)
            return continues ? x.floats(layer.stride * layer.outputs) : x
        }

        private func add(_ residual: Residual, to signal: UInt64, _ rows: Int) throws {
            let (a, b) = (work.a.gpuAddress, work.b.gpuAddress)
            let width = residual.wide.inputs
            try activate(residual.first, signal, a.floats(residual.wide.padding * width), rows)
            try convolve(residual.wide, a, b, rows)
            try activate(residual.second, b, a, rows)
            try convolve(residual.narrow, a, b, rows)
            try each("vocello_exact_add_float", [signal, b, signal], rows * width)
        }

        // MARK: Layers

        private func multiply(_ layer: Dense, _ source: UInt64, _ out: UInt64, _ rows: Int) throws {
            let choice = try library.rules.denseProduct(
                rows: rows, inputs: layer.inputs, outputs: layer.outputs, transposed: true
            )
            try multiply(
                choice, source, layer.weight, layer.bias, out, rows, inputs: layer.inputs, outputs: layer.outputs
            )
        }

        /// `source` keeps room for the layer's history in front of its `rows` new rows.
        private func convolve(_ layer: Convolution, _ source: UInt64, _ out: UInt64, _ rows: Int) throws {
            let history = layer.padding * layer.inputs
            if history > 0 { try copy(layer.history, source, history) }
            step(
                try layers.convolution(
                    rows: rows, inputs: layer.inputs, outputs: layer.outputs, taps: layer.taps, dilation: layer.dilation
                ),
                [source, layer.filter, out]
            )
            if history > 0 { try copy(source.floats(rows * layer.inputs), layer.history, history) }
            if layer.bias != 0 { try addBias(layer.bias, to: out, rows, layer.outputs) }
        }

        private func activate(_ snake: Snake, _ source: UInt64, _ out: UInt64, _ rows: Int) throws {
            try each(
                "vocello_exact_snake", [source, snake.rate, snake.share, out],
                rows * snake.width, [(4, try parameters.add(UInt32(snake.width)))]
            )
        }

        private func add(
            _ source: UInt64, scaledBy scale: UInt64, to out: UInt64, _ rows: Int, _ width: Int
        ) throws {
            try each(
                "vocello_exact_add_scaled", [out, source, scale], rows * width, [(3, try parameters.add(UInt32(width)))]
            )
        }
    }
}
