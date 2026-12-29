import Foundation
import Metal

/// The FP32 speech encoder as shipped 3.2.1 ran it on a Clone reference: 24 kHz
/// samples in, 16 codes out for each frame.
///
/// 3.2.1 analysed a reference whole, and the number of rows selects MLX's kernels.
/// The convolutions see only the past, so this runs them in parts with the kernels
/// of the whole, which gives the same values in less memory.
final class ExactMimiEncoder {
    /// 3.2.1 computed 32 codebooks and kept 16. Each depends only on those before it.
    static let codebooks = 16
    static let samplesPerFrame = 1_920

    private let library: ExactKernelLibrary
    private let runtime: Metal4Runtime
    private let network: Network
    private let residency: any MTLResidencySet
    private let fixed: [any MTLBuffer]

    init(weights: MappedSafetensors, library: ExactKernelLibrary) throws {
        self.library = library
        runtime = library.runtime
        network = try Network(weights, library.runtime)
        fixed = [weights.buffer, network.prepared]
        residency = try library.runtime.makeResidencySet(buffers: fixed, label: "Exact.Encoder")
        runtime.attachResidencySet(residency)
        let parameters = try ExactParameters(runtime)
        try runtime.submitAndWait(temporaryBuffers: [parameters.buffer], retainedBuffers: fixed) { encoder, table in
            try ExactPass(encoder: encoder, table: table).order(network.filters, library, parameters)
        }
    }

    deinit { runtime.detachResidencySet(residency) }

    /// The 16 codes of each frame of a trimmed 24 kHz reference.
    func encode(_ samples: [Float]) throws -> [[UInt32]] {
        // A temporary buffer that is read or filled stays in the surrounding pool.
        try autoreleasepool { try encodeInPool(samples) }
    }

    private func encodeInPool(_ samples: [Float]) throws -> [[UInt32]] {
        guard ExactSpeakerEncoder.sampleRange.contains(samples.count), samples.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("The exact speech encoder does not support this reference.")
        }
        let work = try Workspace(runtime, samples: samples.count, history: network.historyCount)
        for first in stride(from: 0, to: samples.count, by: Workspace.tile) {
            let count = min(Workspace.tile, samples.count - first)
            samples.withUnsafeBufferPointer { source in
                if let address = source.baseAddress {
                    _ = unsafe memcpy(work.b.contents(), address + first, count * 4)
                }
            }
            try submit(work) { try $0.shorten(network, first: first, count) }
        }
        try submit(work) { try $0.transform(network) }
        try submit(work) { try $0.quantise(network) }

        let codes = unsafe UnsafeBufferPointer(
            start: work.codes.contents().assumingMemoryBound(to: UInt32.self), count: work.frames * Self.codebooks
        )
        return (0 ..< work.frames).map { frame in
            (0 ..< Self.codebooks).map { unsafe codes[$0 * work.frames + frame] }
        }
    }

    private func submit(_ work: Workspace, _ body: (Step) throws -> Void) throws {
        try Task.checkCancellation()
        let parameters = try ExactParameters(runtime, capacity: 65_536)
        try runtime.submitAndWait(
            temporaryBuffers: work.buffers + [parameters.buffer], retainedBuffers: fixed
        ) { encoder, table in
            try body(Step(
                work: work, pass: ExactPass(encoder: encoder, table: table),
                layers: ExactLayerBuilder(
                    library: library, parameters: parameters, epsilon: Network.epsilon, scalar: .float32
                )
            ))
        }
    }
}

// MARK: - Network

extension ExactMimiEncoder {
    /// A convolution that sees only the past. The rows before its input start at
    /// `history` in the reference's buffer.
    struct Convolution {
        let inputs, outputs, taps, stride, history: Int
        let filter: UInt64
        let bias: UInt64?
        var padding: Int { taps - stride }
    }

    struct Stage { let first, second, shorten: Convolution }

    struct TransformerLayer {
        let inputNorm, postNorm: (weight: UInt64, bias: UInt64)
        let query, key, value, output, up, down: UInt64
        let attentionScale, activationScale: UInt64
    }

    /// The vectors assigned to each entry, summed, and their number.
    struct Codebook { let sum, usage: UInt64 }

    /// Every layer with its weight addresses. Products read the mapped file. Filters
    /// longer than one tap are copied, because MLX reads them in another order.
    final class Network {
        static let filters = 64, hidden = 512, heads = 8, headDim = 64, expanded = 2_048
        static let entries = 2_048, entryWidth = 256
        static let epsilon: Float = 1e-5, rotaryBase: Float = 10_000
        static let strides = [4, 5, 6, 8]

        let prepared: any MTLBuffer
        /// Values that the convolutions keep between two parts of a reference.
        let historyCount: Int
        let entry, last, halve: Convolution
        let stages: [Stage]
        let layers: [TransformerLayer]
        let firstProjection, restProjection: Convolution
        let codebooks: [Codebook]
        let filters: [ExactFilter]

        init(_ weights: MappedSafetensors, _ runtime: Metal4Runtime) throws {
            let prefix = "encoder."
            let copied = weights.tensors.values.filter { view in
                view.name.hasPrefix(prefix) && view.name.hasSuffix(".conv.weight") && (view.shape.last ?? 1) > 1
            }
            guard !copied.isEmpty else { throw Metal4Error.missingTensor("\(prefix)encoder.layers.0.conv.weight") }
            let copies = try runtime.makeSharedBuffer(
                byteCount: copied.reduce(0) { $0 + $1.byteLength }, label: "Exact.EncoderFilters"
            )
            prepared = copies
            var (used, kept) = (0, 0)
            var filters: [ExactFilter] = []

            func tensor(_ name: String, _ shape: [Int]) throws -> UInt64 {
                let view = try weights.tensor(prefix + name)
                guard view.dtype == .f32, view.shape == shape, view.isAligned(to: 4) else {
                    throw Metal4Error.invalidSafetensors("A speech encoder tensor has an unexpected type, shape or place.")
                }
                return try weights.gpuAddress(for: view)
            }
            func convolution(
                _ name: String, _ inputs: Int, _ outputs: Int, taps: Int, stride: Int = 1,
                biased: Bool = true, streams: Bool = true
            ) throws -> Convolution {
                let source = try tensor("\(name).weight", [outputs, inputs, taps])
                var filter = source
                // One tap is already in order.
                if taps > 1 {
                    filter = copies.gpuAddress.floats(used)
                    used += outputs * inputs * taps
                    guard used * 4 <= copies.length else {
                        throw Metal4Error.invalidSafetensors("The speech encoder has unexpected layers.")
                    }
                    filters.append(ExactFilter(
                        source: source, target: filter, outputs: outputs, taps: taps, inputs: inputs,
                        outputStride: inputs * taps, inputStride: taps
                    ))
                }
                defer { kept += streams ? (taps - stride) * inputs : 0 }
                return Convolution(
                    inputs: inputs, outputs: outputs, taps: taps, stride: stride, history: kept, filter: filter,
                    bias: biased ? try tensor("\(name).bias", [outputs]) : nil
                )
            }

            entry = try convolution("encoder.layers.0.conv", 1, Self.filters, taps: 7)
            stages = try Self.strides.enumerated().map { index, stride in
                let width = Self.filters << index
                let name = "encoder.layers.\(1 + 3 * index).block"
                return Stage(
                    first: try convolution("\(name).1.conv", width, width / 2, taps: 3),
                    second: try convolution("\(name).3.conv", width / 2, width, taps: 1),
                    shorten: try convolution(
                        "encoder.layers.\(3 + 3 * index).conv", width, 2 * width, taps: 2 * stride, stride: stride
                    )
                )
            }
            last = try convolution("encoder.layers.14.conv", 2 * Self.hidden, Self.hidden, taps: 3)
            layers = try (0 ..< 8).map { index in
                let name = "encoder_transformer.layers.\(index)"
                let hidden = Self.hidden
                func norm(_ part: String) throws -> (UInt64, UInt64) {
                    (try tensor("\(name).\(part).weight", [hidden]), try tensor("\(name).\(part).bias", [hidden]))
                }
                func projection(_ part: String) throws -> UInt64 {
                    try tensor("\(name).self_attn.\(part)_proj.weight", [hidden, hidden])
                }
                return TransformerLayer(
                    inputNorm: try norm("input_layernorm"), postNorm: try norm("post_attention_layernorm"),
                    query: try projection("q"), key: try projection("k"), value: try projection("v"),
                    output: try projection("o"),
                    up: try tensor("\(name).mlp.fc1.weight", [Self.expanded, hidden]),
                    down: try tensor("\(name).mlp.fc2.weight", [hidden, Self.expanded]),
                    attentionScale: try tensor("\(name).self_attn_layer_scale.scale", [hidden]),
                    activationScale: try tensor("\(name).mlp_layer_scale.scale", [hidden])
                )
            }
            halve = try convolution(
                "downsample.conv", Self.hidden, Self.hidden, taps: 4, stride: 2, biased: false, streams: false
            )
            func quantizer(_ kind: String) -> String { "quantizer.\(kind)_residual_vector_quantizer" }
            func projection(_ kind: String) throws -> Convolution {
                try convolution("\(quantizer(kind)).input_proj", Self.hidden, Self.entryWidth, taps: 1, biased: false)
            }
            firstProjection = try projection("semantic")
            restProjection = try projection("acoustic")
            codebooks = try (0 ..< ExactMimiEncoder.codebooks).map { book in
                let name = "\(quantizer(book == 0 ? "semantic" : "acoustic")).layers.\(max(0, book - 1)).codebook"
                return Codebook(
                    sum: try tensor("\(name).embed_sum", [Self.entries, Self.entryWidth]),
                    usage: try tensor("\(name).cluster_usage", [Self.entries])
                )
            }
            self.filters = filters
            historyCount = kept
        }
    }

    /// Buffers for one reference. The parts of the convolutions and the later stages
    /// share the first three.
    final class Workspace {
        /// Samples that one pass of the convolutions takes. Whole frames, so that no
        /// layer but the last pass needs rows past its input.
        static let tile = 48 * ExactMimiEncoder.samplesPerFrame

        let samples, rows, frames: Int
        let x, a, b, state, history, codes, scratch, parts: any MTLBuffer
        var buffers: [any MTLBuffer] { [x, a, b, state, history, codes, scratch, parts] }

        init(_ runtime: Metal4Runtime, samples: Int, history count: Int) throws {
            func make(_ floats: Int, _ label: String) throws -> any MTLBuffer {
                try runtime.makeSharedBuffer(byteCount: floats * 4, label: "Exact.Encoder\(label)")
            }
            self.samples = samples
            rows = Network.strides.reduce(samples) { ($0 + $1 - 1) / $1 }
            frames = (rows + 1) / 2
            let shared = max((min(samples, Self.tile) + 8) * Network.filters, 8 * rows * Network.hidden)
            x = try make(shared, "X")
            a = try make(shared, "A")
            b = try make(shared, "B")
            state = try make(rows * Network.hidden, "State")
            // Zeros come before the first sample.
            history = try runtime.makeSharedBuffer(
                copying: [Float](repeating: 0, count: count), label: "Exact.EncoderHistory"
            )
            codes = try make(frames * ExactMimiEncoder.codebooks, "Codes")
            // One codebook with its squares, and the length of every entry.
            scratch = try make(Network.entries * (2 * Network.entryWidth + 1), "Entries")
            // The parts of a transformer layer's products. Without the accelerators a short
            // reference takes up to eight.
            parts = try make(max(2 * rows, 256) * Network.hidden, "Parts")
        }
    }
}

// MARK: - Stages

extension ExactMimiEncoder {
    /// Encodes the stages. All arrays are FP32 `[rows, channels]`.
    private struct Step: ExactFloatSteps {
        let work: Workspace
        let pass: ExactPass
        let layers: ExactLayerBuilder

        var scratch: any MTLBuffer { work.scratch }
        var parts: (any MTLBuffer)? { work.parts }

        /// The convolutions over `count` samples in `work.b`, into their rows of `work.state`.
        func shorten(_ network: Network, first: Int, _ count: Int) throws {
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            // Rows of this part, of the whole, and where this part starts.
            var (rows, whole, start) = (count, work.samples, first)
            try convolve(network.entry, b, spare: a, into: x, rows, whole, activates: false)
            for stage in network.stages {
                try convolve(stage.first, x, spare: a, into: b, rows, whole)
                try convolve(stage.second, b, spare: a, into: b, rows, whole)
                try each("vocello_exact_add_float", [x, b, x], rows * stage.second.outputs)
                try convolve(stage.shorten, x, spare: a, into: x, rows, whole)
                let stride = stage.shorten.stride
                (rows, whole, start) = ((rows + stride - 1) / stride, (whole + stride - 1) / stride, start / stride)
            }
            let out = work.state.gpuAddress.floats(start * network.last.outputs)
            try convolve(network.last, x, spare: a, into: out, rows, whole)
        }

        /// Eight layers over every row of `work.state`, in place.
        func transform(_ network: Network) throws {
            let (rows, hidden, heads, dim) = (work.rows, Network.hidden, Network.heads, Network.headDim)
            let count = rows * hidden, state = work.state.gpuAddress
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            let (norm, query, key, value) = (x, a, a.floats(count), a.floats(2 * count))
            let (turnedQuery, turnedKey, split) = (b, b.floats(count), b.floats(2 * count))
            let wide = a

            let normalise = try layers.layerNorm(rows: rows, width: hidden, epsilon: Network.epsilon)
            let rotate = try layers.rotary(
                heads: heads, dim: dim, rows: rows, first: 0, stride: rows, base: Network.rotaryBase, pairs: true
            )
            let splitHeads = try ExactDispatch(
                library.pipeline("vocello_exact_split_heads_float"),
                [(2, try layers.layout(heads, dim, stride: rows, first: 0))],
                threads: (dim, rows, heads), per: (dim, 1, 1)
            )
            let attend: ExactDispatch, join: ExactDispatch?
            switch library.rules.attention(rows: rows, keys: rows, queryHeads: heads, keyHeads: heads) {
            case .vector:
                // A third of a second at most.
                (attend, join) = try layers.vectorAttention(
                    heads: heads, keyHeads: heads, dim: dim, rows: rows, keys: rows, capacity: rows, mask: nil, causal: true
                )
            case .accelerated, .steel:
                (attend, join) = (try layers.blockAttention(
                    heads: heads, keyHeads: heads, dim: dim, rows: rows, keys: rows, capacity: rows, mask: nil,
                    accelerated: library.rules.usesAccelerator
                ), nil)
            case .twoPass:
                throw Metal4Error.invalidInput("The exact speech encoder does not support this reference.")
            }
            // `joined` products that were one in 3.2.1, whose size chose the kernel.
            func product(
                _ source: UInt64, _ weight: UInt64, _ out: UInt64, _ inputs: Int, _ outputs: Int, joined: Int = 1
            ) throws {
                let choice = try library.rules.denseProduct(
                    rows: rows, inputs: inputs, outputs: joined * outputs, transposed: true
                )
                try multiply(choice, source, weight, nil, out, rows, inputs: inputs, outputs: outputs)
            }
            func add(_ source: UInt64, scaledBy scale: UInt64) throws {
                try each(
                    "vocello_exact_add_scaled", [state, source, scale], count, [(3, try parameters.add(UInt32(hidden)))]
                )
            }

            for layer in network.layers {
                step(normalise, [state, layer.inputNorm.weight, layer.inputNorm.bias, norm])
                for (weight, out) in [(layer.query, query), (layer.key, key), (layer.value, value)] {
                    try product(norm, weight, out, hidden, hidden, joined: 3)
                }
                pass.run(rotate, [query, turnedQuery])
                pass.run(rotate, [key, turnedKey])
                step(splitHeads, [value, split])
                step(attend, [turnedQuery, turnedKey, split, query])
                if let join { step(join, [query, key]) }
                try product(join == nil ? query : key, layer.output, norm, hidden, hidden)
                try add(norm, scaledBy: layer.attentionScale)
                step(normalise, [state, layer.postNorm.weight, layer.postNorm.bias, norm])
                try product(norm, layer.up, wide, hidden, Network.expanded)
                try each("vocello_exact_gelu", [wide], rows * Network.expanded)
                try product(wide, layer.down, norm, Network.expanded, hidden)
                try add(norm, scaledBy: layer.activationScale)
            }
        }

        /// Half the rows of `work.state`, then their codes in `work.codes`.
        func quantise(_ network: Network) throws {
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            let (frames, layer) = (work.frames, network.halve)
            let (entries, width) = (Network.entries, Network.entryWidth)
            try dispatch(
                "vocello_exact_repeat_edges", [work.state.gpuAddress, x],
                [(2, try parameters.add([UInt32(work.rows), UInt32(layer.padding)]))],
                threads: (layer.inputs, layer.padding + frames * layer.stride, 1), per: (64, 4, 1)
            )
            step(
                try layers.convolution(
                    rows: frames, inputs: layer.inputs, outputs: layer.outputs, taps: layer.taps, stride: layer.stride
                ),
                [x, layer.filter, a]
            )

            let table = scratch.gpuAddress
            let squares = table.floats(entries * width), lengths = squares.floats(entries * width)
            let choice = try library.rules.denseProduct(rows: frames, inputs: width, outputs: entries, transposed: true)
            let length = try layers.rowSums(rows: entries, width: width)
            let nearest = try layers.smallest(rows: frames, width: entries)
            for (index, book) in network.codebooks.enumerated() {
                // The first codebook has its own projection. The others share the second.
                if index < 2 {
                    try convolve(
                        index == 0 ? network.firstProjection : network.restProjection, a, spare: x, into: b,
                        frames, frames, activates: false
                    )
                }
                let codes = work.codes.gpuAddress.floats(index * frames)
                try dispatch(
                    "vocello_exact_entries", [book.sum, book.usage, table, squares], [],
                    threads: (width, entries, 1), per: (width, 1, 1)
                )
                step(length, [squares, lengths])
                try multiply(choice, b, table, nil, x, frames, inputs: width, outputs: entries)
                try dispatch(
                    "vocello_exact_distances", [lengths, x], [], threads: (entries, frames, 1), per: (256, 1, 1)
                )
                step(nearest, [x, codes])
                // Nothing reads what the first and the last codebook leave.
                guard index > 0, index + 1 < network.codebooks.count else { continue }
                try dispatch(
                    "vocello_exact_remainder", [b, table, codes], [], threads: (width, frames, 1), per: (width, 1, 1)
                )
            }
        }

        /// One part of a layer, whose input follows the rows that the part before it
        /// left. `spare` takes that input, so `out` may be `source`.
        private func convolve(
            _ layer: Convolution, _ source: UInt64, spare: UInt64, into out: UInt64, _ rows: Int, _ whole: Int,
            activates: Bool = true
        ) throws {
            let made = (rows + layer.stride - 1) / layer.stride, before = layer.padding * layer.inputs
            try each(
                "vocello_exact_pad", [source, spare], before + made * layer.stride * layer.inputs,
                [(2, try parameters.add([UInt32(before), UInt32(rows * layer.inputs), activates ? 2 : 0]))]
            )
            if before > 0 {
                let history = work.history.gpuAddress.floats(layer.history)
                try copy(history, spare, before)
                try copy(spare.floats(rows * layer.inputs), history, before)
            }
            step(
                try layers.convolution(
                    rows: made, inputs: layer.inputs, outputs: layer.outputs, taps: layer.taps, stride: layer.stride,
                    whole: (whole + layer.stride - 1) / layer.stride
                ),
                [spare, layer.filter, out]
            )
            if let bias = layer.bias { try addBias(bias, to: out, made, layer.outputs) }
        }
    }
}
