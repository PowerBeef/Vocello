import Foundation
import Metal

/// The AudioSeal watermark as shipped 3.2.1 added it to a finished reading, in
/// FP32 although the weights are stored in FP16.
///
/// The convolutions ran over windows of the reading and the recurrent layers over
/// all of it. The size of a window selects MLX's kernels, so other windows can
/// round differently.
///
/// Between readings only the mapped weight file stays.
public final class ExactAudioSeal {
    /// The 16 bits that every published Vocello file carries.
    static let payload: UInt16 = 0x56C0
    static let samplesPerFrame = 320

    /// Frames that a pass writes, and the frames around them that it reads.
    struct Window: Equatable {
        let written, read: Range<Int>

        static let core = 64, margin = 8

        static func covering(_ frames: Int) -> [Window] {
            guard frames > core + 2 * margin else { return [Window(written: 0 ..< frames, read: 0 ..< frames)] }
            return stride(from: 0, to: frames, by: core).map { first in
                let end = min(first + core, frames)
                return Window(written: first ..< end, read: max(0, first - margin) ..< min(end + margin, frames))
            }
        }
    }

    private static let channels = 32, hidden = 512, latent = 128, strides = [2, 4, 5, 8]
    /// Rows that one submission projects and then steps through a recurrent layer.
    private static let block = 256
    private let library: ExactKernelLibrary
    private let runtime: Metal4Runtime
    private let file: MappedSafetensors
    private let residency: any MTLResidencySet
    public private(set) var isHibernated = false

    public convenience init(weightsURL: URL, runtime: Metal4Runtime) throws {
        try self.init(weightsURL: weightsURL, library: .shared(by: runtime))
    }

    init(weightsURL: URL, library: ExactKernelLibrary) throws {
        self.library = library
        runtime = library.runtime
        file = try MappedSafetensors(url: weightsURL, device: library.runtime.device)
        // Refuses a file with other layers now, not after the first reading.
        _ = try Encoder(Weights(file, .encoder, library.runtime))
        _ = try Decoder(Weights(file, .decoder, library.runtime))
        residency = try library.runtime.makeResidencySet(buffers: [file.buffer], label: "Exact.Watermark")
        runtime.attachResidencySet(residency)
        file.retainResidency()
    }

    deinit { runtime.detachResidencySet(residency) }

    public func wake() {
        guard isHibernated else { return }
        runtime.attachResidencySet(residency)
        file.retainResidency()
        isHibernated = false
    }

    /// Lets the system drop the pages of the weight file.
    public func hibernate() {
        guard !isHibernated else { return }
        runtime.detachResidencySet(residency)
        file.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        isHibernated = true
    }

    /// A finished 24 kHz reading with its watermark.
    public func watermark(pcm: [Float]) throws -> [Float] {
        guard pcm.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("Only finite samples can be marked.")
        }
        wake()
        return try mark(pcm)
    }

    /// The whole reading with its watermark. 3.2.1 read the samples back from its
    /// 16-bit file first, so they must already be rounded to that format.
    func mark(_ samples: [Float]) throws -> [Float] {
        guard !samples.isEmpty else { return [] }
        // A temporary buffer that is read or filled stays in the surrounding pool. The weights of the
        // encoder go before those of the decoder come.
        return try autoreleasepool {
            let work = try Workspace(runtime, samples: samples.count)
            try autoreleasepool { try analyse(samples, work) }
            return try autoreleasepool { try synthesise(samples, work) }
        }
    }

    // MARK: Stages

    /// The samples to one row for each frame in `work.sequence`, with the message added.
    private func analyse(_ samples: [Float], _ work: Workspace) throws {
        let weights = try Weights(file, .encoder, runtime), network = try Encoder(weights)
        try submit(work, weights) { step in
            try step.widen(weights)
            // 3.2.1 added the 16 rows of the message on the GPU, in the order of its kernel.
            step.step(
                try .columnSums(library, step.parameters, "float32", rows: 16, width: Self.latent),
                [network.messageRows, network.message]
            )
        }
        let rowBytes = Self.hidden * 4
        for window in work.windows {
            try Task.checkCancellation()
            let first = window.read.lowerBound * Self.samplesPerFrame
            let count = min(window.read.upperBound * Self.samplesPerFrame, samples.count) - first
            samples.withUnsafeBufferPointer { source in
                if let address = source.baseAddress {
                    _ = unsafe memcpy(work.b.contents(), address + first, count * 4)
                }
            }
            try submit(work, weights) { step in
                let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
                var rows = count
                try step.convolve(network.entry, b, spare: a, out: x, rows, activates: false)
                for (residual, shorten) in network.stages {
                    try step.add(residual, to: x, a, b, rows)
                    try step.convolve(shorten, x, spare: a, out: x, rows)
                    rows = shorten.rows(rows)
                }
            }
            _ = unsafe memcpy(
                work.sequence.contents().advanced(by: window.written.lowerBound * rowBytes),
                work.x.contents().advanced(by: (window.written.lowerBound - window.read.lowerBound) * rowBytes),
                window.written.count * rowBytes
            )
        }
        try recur(network.cells, weights, work)
        try submit(work, weights) { step in
            let (from, spare) = (work.sequence.gpuAddress, work.state.gpuAddress)
            try step.convolve(network.narrow, from, spare: spare, out: from, work.frames)
            try step.addBias(network.message, to: from, work.frames, Self.latent)
        }
    }

    /// The rows to what the watermark adds to each sample. Returns the samples with it.
    private func synthesise(_ samples: [Float], _ work: Workspace) throws -> [Float] {
        let weights = try Weights(file, .decoder, runtime), network = try Decoder(weights)
        try submit(work, weights) { step in
            try step.widen(weights)
            let (from, spare) = (work.sequence.gpuAddress, work.state.gpuAddress)
            try step.convolve(network.widen, from, spare: spare, out: from, work.frames, activates: false)
        }
        try recur(network.cells, weights, work)

        var marked = samples
        for window in work.windows {
            try Task.checkCancellation()
            try submit(work, weights) { step in
                let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
                var signal = work.sequence.gpuAddress.floats(window.read.lowerBound * Self.hidden)
                var rows = window.read.count
                for (lengthen, residual) in network.stages {
                    // The filter reaches past both ends, where it reads zeros. MLX's product had those rows too.
                    try step.pad(signal, a, lengthen.inputs, rows * lengthen.inputs, lengthen.inputs)
                    let finish = ExactFinish(signal: x)
                    step.step(
                        try step.layers.joinedUpsampling(lengthen, rows: rows + 1, counted: rows, finish: finish),
                        finish.arrays(a.floats(lengthen.inputs), lengthen.filter, lengthen.bias)
                    )
                    rows *= lengthen.stride
                    // Only now 3.2.1 dropped them.
                    let extra = lengthen.taps - lengthen.stride
                    signal = x.floats((extra - extra / 2) * lengthen.outputs)
                    try step.add(residual, to: signal, a, b, rows)
                }
                try step.convolve(network.exit, signal, spare: a, out: b, rows)
            }
            let first = window.written.lowerBound * Self.samplesPerFrame
            let count = min(window.written.count * Self.samplesPerFrame, samples.count - first)
            let skipped = (window.written.lowerBound - window.read.lowerBound) * Self.samplesPerFrame
            let delta = unsafe UnsafeBufferPointer(
                start: work.b.contents().assumingMemoryBound(to: Float.self), count: skipped + count
            )
            for index in 0 ..< count {
                marked[first + index] = unsafe Metal4AudioSealGenerator.markedSample(
                    samples[first + index], delta: delta[skipped + index]
                )
            }
        }
        return marked
    }

    /// Two recurrent layers over the whole reading, then their input added again. The result
    /// replaces `work.sequence`.
    private func recur(_ layers: [Cell], _ weights: Weights, _ work: Workspace) throws {
        let hidden = Self.hidden, gates = 4 * hidden, frames = work.frames
        let matrix = try runtime.makeSharedBuffer(byteCount: gates * hidden * 4, label: "Exact.WatermarkMatrix")
        // For each layer the row before, which changes places with the new one, and the cell. The kernel holds them
        // times 2^64, because some GPUs take the smallest FP32 numbers for zero.
        let zeros = [Float](repeating: 0, count: 3 * layers.count * hidden)
        let cells = try runtime.makeSharedBuffer(copying: zeros, label: "Exact.WatermarkCells")
        let choice = try ExactKernelRules.denseProduct(rows: frames, inputs: hidden, outputs: gates)
        let (sequence, state, projected) = (work.sequence.gpuAddress, work.state.gpuAddress, work.a.gpuAddress)
        for (index, layer) in layers.enumerated() {
            let source = index == 0 ? sequence : state
            let own = (0 ..< 3).map { cells.gpuAddress.floats((3 * index + $0) * hidden) }
            for first in stride(from: 0, to: frames, by: Self.block) {
                try Task.checkCancellation()
                let rows = min(Self.block, frames - first)
                try submit(work, weights, [matrix, cells]) { step in
                    if first == 0 { try step.widen(layer.input(to: matrix.gpuAddress)) }
                    // The rows of a layer replace its input only once that input is projected.
                    try step.multiply(
                        choice, source.floats(first * hidden), matrix.gpuAddress, nil, projected, rows,
                        inputs: hidden, outputs: gates
                    )
                    try step.addBias(layer.bias, to: projected, rows, gates)
                    let advance = try ExactDispatch(
                        library.pipeline("vocello_exact_recur", threads: nil), groups: (hidden, 1, 1), per: (32, 1, 1)
                    )
                    for row in first ..< first + rows {
                        step.step(advance, [
                            layer.recurrent, own[row % 2], projected.floats((row - first) * gates), own[2],
                            state.floats(row * hidden), own[1 - row % 2],
                        ])
                    }
                }
            }
        }
        try submit(work, weights) { step in
            try step.each("vocello_exact_add_float", [state, sequence, sequence], frames * hidden)
        }
    }

    private func submit(
        _ work: Workspace, _ weights: Weights, _ buffers: [any MTLBuffer] = [], _ body: (Step) throws -> Void
    ) throws {
        let parameters = try ExactParameters(runtime, capacity: 65_536)
        try runtime.submitAndWait(
            temporaryBuffers: work.buffers + [weights.buffer, parameters.buffer] + buffers, retainedBuffers: [file.buffer]
        ) { encoder, table in
            try body(Step(
                pass: ExactPass(encoder: encoder, table: table),
                layers: ExactLayerBuilder(library: library, parameters: parameters, epsilon: 0, scalar: .float32)
            ))
        }
    }
}

// MARK: - Layers

extension ExactAudioSeal {
    /// A convolution that sees both sides of each row. Zeros surround its input.
    struct Convolution {
        let inputs, outputs, taps, stride: Int
        let filter, bias: UInt64

        /// The last row may need zeros past the end of the input.
        func rows(_ rows: Int) -> Int { (rows + stride - 1) / stride }
    }

    /// Two activated convolutions, whose result is added to their input.
    struct Residual { let first, second: Convolution }

    /// The gates of a recurrent layer. Their weights `[4 * hidden, hidden]` for the input and for the
    /// row before stay in the file.
    struct Cell {
        let inputs, recurrent, bias: UInt64

        func input(to target: UInt64) -> ExactFilter {
            .vector(from: inputs, to: target, count: 4 * hidden * hidden)
        }
    }

    private struct Step: ExactFloatSteps {
        let pass: ExactPass
        let layers: ExactLayerBuilder
        /// MLX never split a product of these shapes.
        var parts: (any MTLBuffer)? { nil }

        func widen(_ weights: Weights) throws {
            try pass.order(weights.copies, library, parameters)
            pass.barrier()
            for (bias, other) in weights.sums {
                try each("vocello_exact_add_float", [bias, other, bias], 4 * hidden)
            }
        }

        func widen(_ matrix: ExactFilter) throws {
            try pass.order([matrix], library, parameters)
            pass.barrier()
        }

        /// ELU of `count` values, or a copy, between zeros.
        func pad(
            _ source: UInt64, _ out: UInt64, _ before: Int, _ count: Int, _ after: Int, activates: Bool = true
        ) throws {
            try each(
                "vocello_exact_pad", [source, out], before + count + after,
                [(2, try parameters.add([UInt32(before), UInt32(count), activates ? 1 : 0]))]
            )
        }

        /// `spare` takes the padded input, so `out` may be `source`.
        func convolve(
            _ layer: Convolution, _ source: UInt64, spare: UInt64, out: UInt64, _ rows: Int, activates: Bool = true
        ) throws {
            let made = layer.rows(rows), padding = layer.taps - layer.stride
            let before = padding - padding / 2, after = padding / 2 + made * layer.stride - rows
            try pad(
                source, spare, before * layer.inputs, rows * layer.inputs, after * layer.inputs, activates: activates
            )
            step(
                try layers.convolution(
                    rows: made, inputs: layer.inputs, outputs: layer.outputs, taps: layer.taps, stride: layer.stride
                ),
                [spare, layer.filter, out]
            )
            try addBias(layer.bias, to: out, made, layer.outputs)
        }

        func add(_ residual: Residual, to signal: UInt64, _ a: UInt64, _ b: UInt64, _ rows: Int) throws {
            try convolve(residual.first, signal, spare: a, out: b, rows)
            try convolve(residual.second, b, spare: a, out: b, rows)
            try each("vocello_exact_add_float", [signal, b, signal], rows * residual.second.outputs)
        }
    }

    /// Buffers for one reading.
    private final class Workspace {
        let frames: Int
        let windows: [Window]
        /// A row for each frame. `state` also takes the padded input of the convolutions between the
        /// recurrent layers.
        let sequence, state: any MTLBuffer
        /// They hold the samples of a window in 32 channels, with room for the ends of a filter. `a` also
        /// takes the gates of a block of rows.
        let x, a, b: any MTLBuffer
        var buffers: [any MTLBuffer] { [sequence, state, x, a, b] }

        init(_ runtime: Metal4Runtime, samples: Int) throws {
            func make(_ floats: Int, _ label: String) throws -> any MTLBuffer {
                try runtime.makeSharedBuffer(byteCount: floats * 4, label: "Exact.Watermark\(label)")
            }
            frames = (samples + samplesPerFrame - 1) / samplesPerFrame
            windows = Window.covering(frames)
            sequence = try make(frames * hidden, "Sequence")
            state = try make((frames + Decoder.taps - 1) * hidden, "State")
            let longest = windows.map(\.read.count).max() ?? 0
            let shared = max((longest * samplesPerFrame + 16) * channels, min(block, frames) * 4 * hidden)
            x = try make(shared, "X")
            a = try make(shared, "A")
            b = try make(shared, "B")
        }
    }

    /// From the samples to one row for each frame.
    private struct Encoder {
        let entry, narrow: Convolution
        let stages: [(Residual, Convolution)]
        let cells: [Cell]
        /// The 16 rows that the payload selects, and room for their sum.
        let messageRows, message: UInt64

        init(_ weights: Weights) throws {
            entry = try weights.convolution("model.0", 1, channels, taps: 7)
            stages = try strides.enumerated().map { index, stride in
                let width = channels << index
                return (
                    try weights.residual("model.\(1 + 3 * index)", width),
                    try weights.convolution("model.\(3 + 3 * index)", width, 2 * width, taps: 2 * stride, stride: stride)
                )
            }
            cells = try weights.cells("model.13")
            narrow = try weights.convolution("model.15", hidden, latent, taps: Decoder.taps)
            (messageRows, message) = try weights.message()
        }
    }

    /// From the rows with the message to what is added to each sample.
    private struct Decoder {
        /// Filter length of the convolutions between the recurrent layers.
        static let taps = 7
        let widen, exit: Convolution
        let stages: [(ExactUpsampling, Residual)]
        let cells: [Cell]

        init(_ weights: Weights) throws {
            widen = try weights.convolution("model.0", latent, hidden, taps: Self.taps)
            cells = try weights.cells("model.1")
            stages = try strides.enumerated().reversed().enumerated().map { place, stage in
                let width = channels << stage.offset
                return (
                    try weights.upsampling("model.\(3 + 3 * place)", 2 * width, width, stride: stage.element),
                    try weights.residual("model.\(4 + 3 * place)", width)
                )
            }
            exit = try weights.convolution("model.15", channels, 1, taps: 7)
        }
    }

    /// The weights of one half of the network, for one reading. 3.2.1 widened all of them to FP32. The
    /// copies hold the filters in MLX's order, `[output, tap, input]`, which is not that of the file.
    private final class Weights {
        enum Half: String { case encoder, decoder }

        let buffer: any MTLBuffer
        private(set) var copies: [ExactFilter] = []
        /// Biases for the GPU to add once they are copied. The sum replaces the first.
        private(set) var sums: [(UInt64, UInt64)] = []
        private let file: MappedSafetensors
        private let half: Half
        private var used = 0

        init(_ file: MappedSafetensors, _ half: Half, _ runtime: Metal4Runtime) throws {
            (self.file, self.half) = (file, half)
            // Room for all but the recurrent matrices, and for the message with its sum.
            let count = file.tensors.reduce(17 * latent) { count, tensor in
                let isCopied = tensor.key.hasPrefix("\(half.rawValue).") && !tensor.key.contains(".lstm.weight_")
                return count + (isCopied ? tensor.value.elementCount : 0)
            }
            buffer = try runtime.makeSharedBuffer(byteCount: count * 4, label: "Exact.WatermarkWeights")
        }

        /// The address of a tensor in the file.
        private func tensor(_ name: String, _ shape: [Int]) throws -> UInt64 {
            let view = try file.tensor(name)
            guard view.dtype == .f16, view.shape == shape, view.isAligned(to: 2) else {
                throw Metal4Error.invalidSafetensors("A watermark tensor has an unexpected type, shape or place.")
            }
            return try file.gpuAddress(for: view)
        }

        private func place(_ count: Int) throws -> UInt64 {
            guard used + count <= buffer.length / 4 else {
                throw Metal4Error.invalidSafetensors("The watermark has unexpected layers.")
            }
            defer { used += count }
            return buffer.gpuAddress.floats(used)
        }

        private func vector(_ source: UInt64, _ count: Int) throws -> UInt64 {
            let target = try place(count)
            copies.append(.vector(from: source, to: target, count: count))
            return target
        }

        private func filter(
            _ name: String, _ outputs: Int, _ taps: Int, _ inputs: Int, transposed: Bool = false
        ) throws -> UInt64 {
            let source = try tensor(name, transposed ? [inputs, outputs, taps] : [outputs, inputs, taps])
            let target = try place(outputs * taps * inputs)
            copies.append(ExactFilter(
                source: source, target: target, outputs: outputs, taps: taps, inputs: inputs,
                outputStride: transposed ? taps : inputs * taps, inputStride: transposed ? outputs * taps : taps, isHalf: true
            ))
            return target
        }

        func convolution(_ name: String, _ inputs: Int, _ outputs: Int, taps: Int, stride: Int = 1) throws -> Convolution {
            let name = "\(half.rawValue).\(name).conv.conv.inner_conv"
            return Convolution(
                inputs: inputs, outputs: outputs, taps: taps, stride: stride,
                filter: try filter("\(name).weight", outputs, taps, inputs),
                bias: try vector(tensor("\(name).bias", [outputs]), outputs)
            )
        }

        func upsampling(_ name: String, _ inputs: Int, _ outputs: Int, stride: Int) throws -> ExactUpsampling {
            let name = "\(half.rawValue).\(name).convtr.convtr.inner_conv"
            return ExactUpsampling(
                inputs: inputs, outputs: outputs, taps: 2 * stride, stride: stride,
                filter: try filter("\(name).weight", outputs, 2 * stride, inputs, transposed: true),
                bias: try vector(tensor("\(name).bias", [outputs]), outputs), isOrdered: true
            )
        }

        func residual(_ name: String, _ width: Int) throws -> Residual {
            Residual(
                first: try convolution("\(name).block.1", width, width / 2, taps: 3),
                second: try convolution("\(name).block.3", width / 2, width, taps: 1)
            )
        }

        func cells(_ name: String) throws -> [Cell] {
            try (0 ..< 2).map { layer in
                let name = "\(half.rawValue).\(name).lstm", gates = 4 * hidden
                let bias = try vector(tensor("\(name).bias_ih_l\(layer)", [gates]), gates)
                sums.append((bias, try vector(tensor("\(name).bias_hh_l\(layer)", [gates]), gates)))
                return Cell(
                    inputs: try tensor("\(name).weight_ih_l\(layer)", [gates, hidden]),
                    recurrent: try tensor("\(name).weight_hh_l\(layer)", [gates, hidden]), bias: bias
                )
            }
        }

        func message() throws -> (rows: UInt64, sum: UInt64) {
            let table = try tensor("msg_processor.msg_processor.weight", [32, latent])
            // The copies lie one after the other.
            let rows = try (0 ..< 16).map { bit in
                let row = 2 * bit + Int(payload >> (15 - bit)) & 1
                return try vector(table + UInt64(row * latent * 2), latent)
            }
            return (rows[0], try place(latent))
        }
    }
}
