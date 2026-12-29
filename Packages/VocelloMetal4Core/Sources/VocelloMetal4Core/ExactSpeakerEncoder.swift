import Foundation
import Metal

/// The speaker encoder as shipped 3.2.1 ran it on a Clone reference: 24 kHz samples
/// in, one vector out. It runs in FP32 although the weights are stored in BF16.
///
/// The reference must already have its silent ends trimmed. The number of rows
/// selects MLX's kernels, so a reference is always analysed whole.
final class ExactSpeakerEncoder {
    /// Samples of a window, between the starts of two windows, and mirrored at each end.
    static let length = 1_024, hop = 256, padding = 384
    static let bins = 128
    /// Values of the vector.
    static let width = Network.output
    /// Fewer samples make fewer than five rows, too few to mirror four of them. There 3.2.1 stopped
    /// with an error. Vocello prepares at most two minutes.
    static let sampleRange = 1_280 ... 120 * 24_000

    /// Rows of the analysis, one for each window that fits in the mirrored samples.
    static func rows(_ samples: Int) -> Int { (samples + 2 * padding - length) / hop + 1 }

    private let library: ExactKernelLibrary
    private let runtime: Metal4Runtime
    private let network: Network
    private let window, filters: any MTLBuffer
    private let residency: any MTLResidencySet
    private var fixed: [any MTLBuffer] { [network.weights, window, filters] }

    init(weights: MappedSafetensors, library: ExactKernelLibrary) throws {
        self.library = library
        runtime = library.runtime
        (network, window, filters) = try autoreleasepool {
            (
                try Network(weights, library.runtime),
                try library.runtime.makeSharedBuffer(copying: Self.hann(), label: "Exact.SpeakerWindow"),
                try library.runtime.makeSharedBuffer(copying: Self.melFilters(), label: "Exact.SpeakerFilters")
            )
        }
        residency = try library.runtime.makeResidencySet(
            buffers: [network.weights, window, filters], label: "Exact.Speaker"
        )
        runtime.attachResidencySet(residency)
    }

    deinit { runtime.detachResidencySet(residency) }

    /// The vector of a trimmed 24 kHz reference.
    func embed(_ samples: [Float]) throws -> [Float] {
        // A temporary buffer that is read or filled stays in the surrounding pool.
        try autoreleasepool { try embedInPool(samples) }
    }

    private func embedInPool(_ samples: [Float]) throws -> [Float] {
        guard Self.sampleRange.contains(samples.count), samples.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("The exact speaker encoder does not support this reference.")
        }
        let rows = Self.rows(samples.count)
        let input = try runtime.makeSharedBuffer(copying: samples, label: "Exact.SpeakerInput")
        let work = try Workspace(runtime, rows: rows)
        try submit(work, [input]) { try $0.features(input.gpuAddress, samples.count, window, filters) }
        try submit(work) { try $0.blocks(network) }
        try submit(work) { try $0.pool(network) }
        return unsafe [Float](UnsafeBufferPointer(
            start: work.vectors.contents().assumingMemoryBound(to: Float.self), count: Self.width
        ))
    }

    private func submit(
        _ work: Workspace, _ buffers: [any MTLBuffer] = [], _ body: (Step) throws -> Void
    ) throws {
        try Task.checkCancellation()
        let parameters = try ExactParameters(runtime, capacity: 65_536)
        try runtime.submitAndWait(
            temporaryBuffers: buffers + work.buffers + [parameters.buffer], retainedBuffers: fixed
        ) { encoder, table in
            try body(Step(
                work: work, pass: ExactPass(encoder: encoder, table: table),
                layers: ExactLayerBuilder(library: library, parameters: parameters, epsilon: 0, scalar: .float32)
            ))
        }
    }

    // MARK: Tables

    /// The periodic Hann window, in the FP32 steps of 3.2.1.
    static func hann() -> [Float] {
        (0 ..< length).map { index in
            Float(0.5) - Float(0.5) * cos(2 * Float.pi * Float(index) / Float(length))
        }
    }

    /// Slaney's triangular filters, `[frequencies, bins]`, in the FP32 steps of 3.2.1.
    static func melFilters() -> [Float] {
        let rate: Float = 24_000, highest: Float = 12_000
        let step: Float = 200.0 / 3.0, knee: Float = 1_000
        let kneeMel = knee / step, logStep = log(Float(6.4)) / 27.0
        func mel(_ frequency: Float) -> Float {
            frequency < knee ? frequency / step : kneeMel + log(frequency / knee) / logStep
        }
        func frequency(_ mel: Float) -> Float {
            mel < kneeMel ? step * mel : knee * exp(logStep * (mel - kneeMel))
        }
        let (first, last) = (mel(0), mel(highest))
        let points = (0 ..< bins + 2).map { frequency(first + Float($0) * (last - first) / Float(bins + 1)) }
        return (0 ... length / 2).flatMap { index in
            let place = Float(index) * rate / Float(length)
            return (0 ..< bins).map { bin -> Float in
                let (low, center, high) = (points[bin], points[bin + 1], points[bin + 2])
                let weight: Float = if place >= low && place < center {
                    (place - low) / (center - low)
                } else if place >= center && place <= high {
                    (high - place) / (high - center)
                } else {
                    0
                }
                return weight * (2.0 / (high - low))
            }
        }
    }
}

// MARK: - Layers

extension ExactSpeakerEncoder {
    /// A convolution that keeps the number of rows, by mirroring the ends of its input.
    struct Convolution {
        let inputs, outputs, taps, dilation: Int
        let filter, bias: UInt64
        var padding: Int { (taps - 1) * dilation / 2 }
    }

    struct Block {
        let entry, exit: Convolution
        /// One for each group of channels after the first.
        let groups: [Convolution]
        let squeeze, excite: Convolution
    }

    /// Every layer with the address of its FP32 weights.
    final class Network {
        static let channels = 512, groupChannels = 64, joined = 1_536, attention = 128, output = 2_048
        static let dilations = [2, 3, 4]

        let weights: any MTLBuffer
        let entry: Convolution
        let blocks: [Block]
        let join, score, spread, last: Convolution

        init(_ file: MappedSafetensors, _ runtime: Metal4Runtime) throws {
            let prefix = "speaker_encoder."
            let count = file.tensors.values.reduce(0) { $0 + ($1.name.hasPrefix(prefix) ? $1.elementCount : 0) }
            guard count > 0 else { throw Metal4Error.missingTensor("\(prefix)fc.weight") }
            let buffer = try runtime.makeSharedBuffer(byteCount: count * 4, label: "Exact.SpeakerWeights")
            var used = 0

            func place(_ name: String, _ shape: [Int]) throws -> UInt64 {
                let view = try file.tensor(prefix + name)
                guard view.dtype == .bf16, view.shape == shape, view.isAligned(to: 2) else {
                    throw Metal4Error.invalidSafetensors("A speaker encoder tensor has an unexpected type, shape or place.")
                }
                guard used + view.elementCount <= count else {
                    throw Metal4Error.invalidSafetensors("The speaker encoder has unexpected layers.")
                }
                // Straight into the buffer. The allocator keeps temporary arrays of this size after their release.
                let source = unsafe file.buffer.contents().advanced(by: view.byteOffset).assumingMemoryBound(to: UInt16.self)
                let target = unsafe buffer.contents().advanced(by: used * 4).assumingMemoryBound(to: UInt32.self)
                for index in 0 ..< view.elementCount { unsafe target[index] = UInt32(source[index]) << 16 }
                defer { used += view.elementCount }
                return buffer.gpuAddress.floats(used)
            }
            func convolution(
                _ name: String, _ inputs: Int, _ outputs: Int, taps: Int = 1, dilation: Int = 1
            ) throws -> Convolution {
                Convolution(
                    inputs: inputs, outputs: outputs, taps: taps, dilation: dilation,
                    filter: try place("\(name).weight", [outputs, taps, inputs]),
                    bias: try place("\(name).bias", [outputs])
                )
            }

            let (channels, joined) = (Self.channels, Self.joined)
            entry = try convolution("blocks.0.conv", ExactSpeakerEncoder.bins, channels, taps: 5)
            blocks = try Self.dilations.enumerated().map { index, dilation in
                let name = "blocks.\(index + 1)"
                return Block(
                    entry: try convolution("\(name).tdnn1.conv", channels, channels),
                    exit: try convolution("\(name).tdnn2.conv", channels, channels),
                    groups: try (0 ..< channels / Self.groupChannels - 1).map { group in
                        try convolution(
                            "\(name).res2net_block.blocks.\(group).conv", Self.groupChannels, Self.groupChannels,
                            taps: 3, dilation: dilation
                        )
                    },
                    squeeze: try convolution("\(name).se_block.conv1", channels, Self.attention),
                    excite: try convolution("\(name).se_block.conv2", Self.attention, channels)
                )
            }
            join = try convolution("mfa.conv", joined, joined)
            score = try convolution("asp.tdnn.conv", 3 * joined, Self.attention)
            spread = try convolution("asp.conv", Self.attention, joined)
            last = try convolution("fc", 2 * joined, Self.output)
            weights = buffer
        }
    }

    /// Three arrays of 1,536 channels for each row, which every stage shares.
    private final class Workspace {
        /// Rows of the pooling's input that one dispatch takes, in whole kernel blocks.
        static let tile = 512

        let rows: Int
        let x, a, b, scratch, parts, vectors: any MTLBuffer
        var buffers: [any MTLBuffer] { [x, a, b, scratch, parts, vectors] }

        init(_ runtime: Metal4Runtime, rows: Int) throws {
            func make(_ bytes: Int, _ label: String) throws -> any MTLBuffer {
                try runtime.makeSharedBuffer(byteCount: bytes, label: "Exact.Speaker\(label)")
            }
            self.rows = rows
            // The longest filter reads two rows past each end of 128 channels, and four of 64.
            let shared = (rows + 1) * Network.joined * 4
            x = try make(shared, "X")
            a = try make(shared, "A")
            b = try make(shared, "B")
            scratch = try make(min(rows, Self.tile) * 3 * Network.joined * 4, "Scratch")
            // The scores of a tile, the 32 sums of a long column, or the parts of the mel
            // product, which MLX splits below 257 rows, or 514 without the accelerators.
            parts = try make(3 * Self.tile * ExactSpeakerEncoder.bins * 4, "Parts")
            vectors = try make(4 * 2 * Network.joined * 4, "Vectors")
        }
    }

    private enum Activation: UInt32 { case relu, reluTanh, sigmoid }

    /// Encodes the stages. All arrays are FP32 `[rows, channels]`.
    private struct Step: ExactFloatSteps {
        let work: Workspace
        let pass: ExactPass
        let layers: ExactLayerBuilder

        var scratch: any MTLBuffer { work.scratch }
        var parts: (any MTLBuffer)? { work.parts }
        private var rows: Int { work.rows }

        /// Samples to the logarithm of 128 mel bands, in `work.x`.
        func features(_ samples: UInt64, _ count: Int, _ window: any MTLBuffer, _ filters: any MTLBuffer) throws {
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            let (length, bins) = (ExactSpeakerEncoder.length, ExactSpeakerEncoder.bins)
            let frequencies = length / 2 + 1
            try dispatch(
                "vocello_exact_frames", [samples, window.gpuAddress, x],
                [(3, try parameters.add([
                    UInt32(count), UInt32(length), UInt32(ExactSpeakerEncoder.hop), UInt32(ExactSpeakerEncoder.padding),
                ]))],
                threads: (length, rows, 1), per: (256, 1, 1)
            )
            // One radix-2 step, then three of radix 8. Each transform takes two rows.
            let steps = [Int32](arrayLiteral: 0, 0, 3, 0, 0, 0, 0, 0, 1) + [Int32](repeating: 0, count: 9)
            step(
                try ExactDispatch(
                    library.pipeline(
                        "fft_mem_1024_float_float2",
                        [.flag(0, false), .flag(1, true), .integer(2, 8), .integer(3, Int32(length))]
                            + steps.enumerated().map { .integer(4 + $0.offset, $0.element) }
                    ),
                    [(2, try parameters.add(Int32(length))), (3, try parameters.add(Int32(rows)))],
                    threads: ((rows + 1) / 2, 1, length / 8), per: (1, 1, length / 8)
                ),
                [x, a]
            )
            try each("vocello_exact_magnitude", [a, b], rows * frequencies)
            let choice = try library.rules.denseProduct(
                rows: rows, inputs: frequencies, outputs: bins, transposed: false
            )
            let product = try ExactDenseProduct(
                library, parameters, choice, rows: rows, inputs: frequencies, outputs: bins, biased: false,
                transposed: false
            )
            guard product.partBytes <= work.parts.length else {
                throw Metal4Error.invalidInput("A split product exceeds its buffer.")
            }
            product.encode(pass, x: b, weight: filters.gpuAddress, bias: nil, out: x, parts: work.parts.gpuAddress)
            try each("vocello_exact_log_mel", [x], rows * bins)
        }

        /// The mel bands in `work.x` to the joined result of the three blocks, also there.
        func blocks(_ network: Network) throws {
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            let (channels, narrow) = (Network.channels, Network.groupChannels)
            // `a` holds three arrays of 512 channels. Four rows of a group can go before `spare`.
            let whole = rows * channels
            let state = a, inner = a.floats(whole), made = a.floats(2 * whole)
            let spare = b, fresh = b.floats(whole + 8 * channels)
            let vector = work.vectors.gpuAddress

            try mirror(x, plus: nil, to: spare, network.entry, stride: ExactSpeakerEncoder.bins)
            try convolve(network.entry, spare, fresh, into: state, rows)
            for (index, block) in network.blocks.enumerated() {
                try convolve(block.entry, state, fresh, into: inner, rows)
                try dispatch(
                    "vocello_exact_copy_channels", [inner, made],
                    [(2, try parameters.add([UInt32(channels), UInt32(channels)]))],
                    threads: (narrow, rows, 1), per: (narrow, 1, 1)
                )
                for (group, layer) in block.groups.enumerated() {
                    // From the second one on, a group also takes the result of the one before it.
                    try mirror(
                        inner.floats((group + 1) * narrow), plus: group == 0 ? nil : made.floats(group * narrow),
                        to: spare, layer, stride: channels
                    )
                    try convolve(layer, spare, fresh, into: made.floats((group + 1) * narrow), rows, stride: channels)
                }
                try convolve(block.exit, made, fresh, into: inner, rows)
                try means(of: inner, to: vector, rows, channels)
                try convolve(block.squeeze, vector, fresh, into: vector, 1)
                try convolve(block.excite, vector, fresh, into: vector, 1, .sigmoid)
                try dispatch(
                    "vocello_exact_excite", [inner, vector, state, x.floats(index * channels)],
                    [(4, try parameters.add(UInt32(Network.joined)))],
                    threads: (channels, rows, 1), per: (256, 1, 1)
                )
            }
        }

        /// The joined blocks in `work.x` to the vector, in `work.vectors`.
        func pool(_ network: Network) throws {
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            let width = Network.joined, vectors = work.vectors.gpuAddress
            let mean = vectors, deviation = vectors.floats(width), sums = vectors.floats(2 * width)
            let epsilon = Float(1e-12).bitPattern
            let across = (width, rows, 1), group = (256, 1, 1)
            let total = try layers.rowSums(rows: width, width: rows)

            try convolve(network.join, x, b, into: a, rows)
            try means(of: a, to: mean, rows, width)
            try dispatch("vocello_exact_squared_distance", [a, mean, b], [], threads: across, per: group)
            step(total, [b, sums])
            try each(
                "vocello_exact_deviation", [sums, deviation], width,
                [(2, try parameters.add([Float(1 / Double(rows)).bitPattern, epsilon]))]
            )
            // The scores of every row, from tiles that keep the wide input small.
            for first in stride(from: 0, to: rows, by: Workspace.tile) {
                let count = min(Workspace.tile, rows - first)
                try dispatch(
                    "vocello_exact_statistics", [a.floats(first * width), mean, deviation, scratch.gpuAddress], [],
                    threads: (width, count, 1), per: group
                )
                let layer = network.score
                try convolve(
                    layer, scratch.gpuAddress, work.parts.gpuAddress, into: b.floats(first * layer.outputs), count,
                    .reluTanh, whole: rows
                )
            }
            step(
                try layers.convolution(rows: rows, inputs: network.spread.inputs, outputs: width, taps: 1),
                [b, network.spread.filter, x]
            )
            try dispatch("vocello_exact_bias_to_channels", [x, network.spread.bias, b], [], threads: across, per: group)
            step(try layers.softmax(rows: width, width: rows), [b, b])

            let plain = try parameters.add(UInt32(0)), centred = try parameters.add(UInt32(1))
            try dispatch("vocello_exact_weigh", [a, b, mean, x], [(4, plain)], threads: across, per: group)
            step(total, [x, mean])
            try dispatch("vocello_exact_weigh", [a, b, mean, x], [(4, centred)], threads: across, per: group)
            step(total, [x, sums])
            try each(
                "vocello_exact_deviation", [sums, deviation], width,
                [(2, try parameters.add([Float(0).bitPattern, epsilon]))]
            )
            let last = network.last
            step(
                try layers.convolution(rows: 1, inputs: last.inputs, outputs: last.outputs, taps: 1),
                [vectors, last.filter, sums]
            )
            try addBias(last.bias, to: sums, 1, last.outputs)
            try copy(sums, vectors, last.outputs)
        }

        // MARK: Layers

        private func mirror(
            _ source: UInt64, plus other: UInt64?, to out: UInt64, _ layer: Convolution, stride: Int
        ) throws {
            try dispatch(
                "vocello_exact_mirror", [source, other ?? source, out],
                [(3, try parameters.add([
                    UInt32(rows), UInt32(layer.padding), UInt32(layer.inputs), UInt32(stride), other == nil ? 0 : 1,
                ]))],
                threads: (layer.inputs, rows + 2 * layer.padding, 1), per: (64, 4, 1)
            )
        }

        /// `spare` takes the products, so `out` may be `source`. Each row of `out` may
        /// be a part of a longer one.
        private func convolve(
            _ layer: Convolution, _ source: UInt64, _ spare: UInt64, into out: UInt64, _ rows: Int,
            _ activation: Activation = .relu, stride: Int? = nil, whole: Int? = nil
        ) throws {
            step(
                try layers.convolution(
                    rows: rows, inputs: layer.inputs, outputs: layer.outputs, taps: layer.taps,
                    dilation: layer.dilation, whole: whole
                ),
                [source, layer.filter, spare]
            )
            try dispatch(
                "vocello_exact_activate", [spare, layer.bias, out],
                [(3, try parameters.add([
                    UInt32(layer.outputs), UInt32(stride ?? layer.outputs), activation.rawValue,
                ]))],
                threads: (layer.outputs, rows, 1), per: (64, 4, 1)
            )
        }
    }
}
