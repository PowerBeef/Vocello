import Foundation
import Metal

/// The AudioSeal watermark as shipped 3.2.1 added it to a finished reading, in
/// FP32 although the weights are stored in FP16.
///
/// The convolutions ran over windows of the reading and the recurrent layers over
/// all of it. The size of a window selects MLX's kernels, so other windows can
/// round differently.
///
/// Not a product path yet. The engine does not call it.
final class ExactAudioSeal {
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

    private static let hidden = Network.hidden
    private let library: ExactKernelLibrary
    private let runtime: Metal4Runtime
    private let network: Network
    private let residency: any MTLResidencySet

    init(weightsURL: URL, library: ExactKernelLibrary) throws {
        self.library = library
        runtime = library.runtime
        network = try autoreleasepool { try Network(SafetensorsFile(url: weightsURL), library.runtime) }
        residency = try library.runtime.makeResidencySet(buffers: [network.weights], label: "Exact.Watermark")
        runtime.attachResidencySet(residency)
        let parameters = try ExactParameters(runtime)
        try runtime.submitAndWait(temporaryBuffers: [parameters.buffer], retainedBuffers: [network.weights]) { encoder, table in
            // 3.2.1 added the 16 rows of the message on the GPU, in the order of its kernel.
            ExactPass(encoder: encoder, table: table).run(
                try .columnSums(library, parameters, "float32", rows: 16, width: Network.latent),
                [network.messageRows, network.message]
            )
        }
    }

    deinit { runtime.detachResidencySet(residency) }

    /// The whole reading with its watermark. 3.2.1 read the samples back from its
    /// 16-bit file first, so they must already be rounded to that format.
    func mark(_ samples: [Float]) throws -> [Float] {
        // A temporary buffer that is read or filled stays in the surrounding pool.
        try autoreleasepool { try markInPool(samples) }
    }

    private func markInPool(_ samples: [Float]) throws -> [Float] {
        guard !samples.isEmpty else { return [] }
        let frames = (samples.count + Self.samplesPerFrame - 1) / Self.samplesPerFrame
        let windows = Window.covering(frames)
        let work = try Workspace(runtime, frames: windows.map(\.read.count).max() ?? 0)
        let rowBytes = Self.hidden * 4
        let sequence = try runtime.makeSharedBuffer(byteCount: frames * rowBytes, label: "Exact.WatermarkSequence")
        // Also takes the padded input of the convolutions between the recurrent layers.
        let state = try runtime.makeSharedBuffer(
            byteCount: (frames + Network.frameTaps - 1) * rowBytes, label: "Exact.WatermarkState"
        )

        for window in windows {
            try Task.checkCancellation()
            try analyse(samples, window, work)
            _ = unsafe memcpy(
                sequence.contents().advanced(by: window.written.lowerBound * rowBytes),
                work.x.contents().advanced(by: (window.written.lowerBound - window.read.lowerBound) * rowBytes),
                window.written.count * rowBytes
            )
        }
        try recur(network.encoderCells, sequence, state, frames, work)
        try submit(work, [sequence, state]) { step in
            let (from, to) = (sequence.gpuAddress, state.gpuAddress)
            try step.convolve(network.narrow, from, spare: to, out: from, frames)
            try step.addBias(network.message, to: from, frames, Network.latent)
            try step.convolve(network.widen, from, spare: to, out: from, frames, activates: false)
        }
        try recur(network.decoderCells, sequence, state, frames, work)

        var marked = samples
        for window in windows {
            try Task.checkCancellation()
            try synthesise(sequence, window, work)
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

    // MARK: Stages

    /// The samples of a window to one row for each frame, in `work.x`.
    private func analyse(_ samples: [Float], _ window: Window, _ work: Workspace) throws {
        let first = window.read.lowerBound * Self.samplesPerFrame
        let count = min(window.read.upperBound * Self.samplesPerFrame, samples.count) - first
        samples.withUnsafeBufferPointer { source in
            if let address = source.baseAddress {
                _ = unsafe memcpy(work.b.contents(), address + first, count * 4)
            }
        }
        try submit(work) { step in
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            var rows = count
            try step.convolve(network.entry, b, spare: a, out: x, rows, activates: false)
            for (residual, shorten) in network.encoder {
                try step.add(residual, to: x, a, b, rows)
                try step.convolve(shorten, x, spare: a, out: x, rows)
                rows = shorten.rows(rows)
            }
        }
    }

    /// The rows of a window to what the watermark adds to its samples, in `work.b`.
    private func synthesise(_ sequence: any MTLBuffer, _ window: Window, _ work: Workspace) throws {
        try submit(work, [sequence]) { step in
            let (x, a, b) = (work.x.gpuAddress, work.a.gpuAddress, work.b.gpuAddress)
            var signal = sequence.gpuAddress.floats(window.read.lowerBound * Self.hidden)
            var rows = window.read.count
            for (lengthen, residual) in network.decoder {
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
    }

    /// Two recurrent layers over the whole reading, then their input added again.
    /// `state` is working space, and the result replaces `sequence`.
    private func recur(
        _ layers: [Cell], _ sequence: any MTLBuffer, _ state: any MTLBuffer, _ frames: Int, _ work: Workspace
    ) throws {
        // Rows that one submission projects and then steps through.
        let block = 256, gates = 4 * Self.hidden
        let projected = try runtime.makeSharedBuffer(byteCount: min(block, frames) * gates * 4, label: "Exact.WatermarkGates")
        let recurrent = try runtime.makeSharedBuffer(byteCount: gates * 4, label: "Exact.WatermarkRecurrent")
        let start = try runtime.makeSharedBuffer(copying: [Float](repeating: 0, count: Self.hidden), label: "Exact.WatermarkStart")
        let choice = try library.rules.denseProduct(rows: frames, inputs: Self.hidden, outputs: gates, transposed: true)
        for (index, layer) in layers.enumerated() {
            let source = index == 0 ? sequence.gpuAddress : state.gpuAddress
            let cell = try runtime.makeSharedBuffer(copying: [Float](repeating: 0, count: Self.hidden), label: "Exact.WatermarkCell")
            for first in stride(from: 0, to: frames, by: block) {
                try Task.checkCancellation()
                let rows = min(block, frames - first)
                try submit(work, [sequence, state, projected, recurrent, start, cell]) { step in
                    // The rows of a layer replace its input only once that input is projected.
                    try step.multiply(
                        choice, source.floats(first * Self.hidden), layer.input, nil, projected.gpuAddress, rows,
                        inputs: Self.hidden, outputs: gates
                    )
                    try step.addBias(layer.bias, to: projected.gpuAddress, rows, gates)
                    let product = try ExactDenseProduct(
                        library, step.parameters, .vector, rows: 1, inputs: Self.hidden, outputs: gates, biased: false
                    )
                    let advance = try ExactDispatch(
                        library.pipeline("vocello_exact_recur"), threads: (Self.hidden, 1, 1), per: (Self.hidden, 1, 1)
                    )
                    for row in first ..< first + rows {
                        let out = state.gpuAddress.floats(row * Self.hidden)
                        product.encode(
                            step.pass, x: row == 0 ? start.gpuAddress : out - UInt64(Self.hidden * 4),
                            weight: layer.recurrent, bias: nil, out: recurrent.gpuAddress, parts: 0
                        )
                        step.step(advance, [
                            projected.gpuAddress.floats((row - first) * gates), recurrent.gpuAddress, cell.gpuAddress, out,
                        ])
                    }
                }
            }
        }
        try submit(work, [sequence, state]) { step in
            let address = sequence.gpuAddress
            try step.each("vocello_exact_add_float", [state.gpuAddress, address, address], frames * Self.hidden)
        }
    }

    private func submit(
        _ work: Workspace, _ buffers: [any MTLBuffer] = [], _ body: (Step) throws -> Void
    ) throws {
        let parameters = try ExactParameters(runtime, capacity: 65_536)
        try runtime.submitAndWait(
            temporaryBuffers: buffers + work.buffers + [parameters.buffer], retainedBuffers: [network.weights]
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

    /// Weights `[4 * hidden, hidden]` for the input and for the row before.
    struct Cell { let input, recurrent, bias: UInt64 }

    private struct Step: ExactFloatSteps {
        let pass: ExactPass
        let layers: ExactLayerBuilder
        /// MLX never split a product of these shapes.
        var parts: (any MTLBuffer)? { nil }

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

    /// Buffers for the largest window. `x`, `a` and `b` hold its samples in 32
    /// channels, with room for the ends of a filter.
    private final class Workspace {
        let x, a, b: any MTLBuffer
        var buffers: [any MTLBuffer] { [x, a, b] }

        init(_ runtime: Metal4Runtime, frames: Int) throws {
            func make(_ bytes: Int, _ label: String) throws -> any MTLBuffer {
                try runtime.makeSharedBuffer(byteCount: bytes, label: "Exact.Watermark\(label)")
            }
            let shared = (frames * ExactAudioSeal.samplesPerFrame + 16) * Network.channels * 4
            x = try make(shared, "X")
            a = try make(shared, "A")
            b = try make(shared, "B")
        }
    }

    /// Every layer with its weight addresses. The filters are in MLX's order,
    /// `[output, tap, input]`, which is not the order of the file.
    final class Network {
        static let channels = 32, hidden = 512, latent = 128
        static let strides = [2, 4, 5, 8]
        /// Filter length of the convolutions between the recurrent layers.
        static let frameTaps = 7

        let weights: any MTLBuffer
        let entry, narrow, widen, exit: Convolution
        let encoder: [(Residual, Convolution)]
        let decoder: [(ExactUpsampling, Residual)]
        let encoderCells, decoderCells: [Cell]
        /// The 16 rows that the payload selects, and their sum.
        let messageRows, message: UInt64

        init(_ file: SafetensorsFile, _ runtime: Metal4Runtime) throws {
            let sum = "msg_processor.msg_processor.weight"
            let count = file.tensors.values.reduce(0) { $0 + $1.elementCount }
            let buffer = try runtime.makeSharedBuffer(byteCount: count * 4, label: "Exact.WatermarkWeights")
            let target = unsafe buffer.contents().assumingMemoryBound(to: Float.self)
            var used = 0

            (
                entry, narrow, widen, exit, encoder, decoder, encoderCells, decoderCells, messageRows, message
            ) = try unsafe file.withMappedBytes { base in
                func read(_ name: String, _ shape: [Int]) throws -> [Float] {
                    guard try file.tensor(name).shape == shape else {
                        throw Metal4Error.invalidSafetensors("A watermark tensor has an unexpected shape.")
                    }
                    return try unsafe file.readFloatArray(named: name, from: base)
                }
                func place(_ count: Int, _ value: (Int) -> Float) throws -> UInt64 {
                    guard used + count <= buffer.length / 4 else {
                        throw Metal4Error.invalidSafetensors("The watermark has unexpected layers.")
                    }
                    for index in 0 ..< count { unsafe target[used + index] = value(index) }
                    defer { used += count }
                    return buffer.gpuAddress.floats(used)
                }
                func filter(_ values: [Float], _ outputs: Int, _ taps: Int, _ inputs: Int, transposed: Bool) throws -> UInt64 {
                    try place(values.count) { index in
                        let (output, tap, input) = (index / (taps * inputs), index / inputs % taps, index % inputs)
                        return values[(transposed ? input * outputs + output : output * inputs + input) * taps + tap]
                    }
                }
                func convolution(_ name: String, _ inputs: Int, _ outputs: Int, taps: Int, stride: Int = 1) throws -> Convolution {
                    let name = "\(name).conv.conv.inner_conv", bias = try read("\(name).bias", [outputs])
                    return Convolution(
                        inputs: inputs, outputs: outputs, taps: taps, stride: stride,
                        filter: try filter(
                            read("\(name).weight", [outputs, inputs, taps]), outputs, taps, inputs, transposed: false
                        ),
                        bias: try place(outputs) { bias[$0] }
                    )
                }
                func upsampling(_ name: String, _ inputs: Int, _ outputs: Int, stride: Int) throws -> ExactUpsampling {
                    let name = "\(name).convtr.convtr.inner_conv", bias = try read("\(name).bias", [outputs])
                    return ExactUpsampling(
                        inputs: inputs, outputs: outputs, taps: 2 * stride, stride: stride,
                        filter: try filter(
                            read("\(name).weight", [inputs, outputs, 2 * stride]), outputs, 2 * stride, inputs, transposed: true
                        ),
                        bias: try place(outputs) { bias[$0] }, isOrdered: true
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
                        let shape = [4 * Self.hidden, Self.hidden]
                        let input = try read("\(name).lstm.weight_ih_l\(layer)", shape)
                        let recurrent = try read("\(name).lstm.weight_hh_l\(layer)", shape)
                        let one = try read("\(name).lstm.bias_ih_l\(layer)", [shape[0]])
                        let other = try read("\(name).lstm.bias_hh_l\(layer)", [shape[0]])
                        return Cell(
                            input: try place(input.count) { input[$0] }, recurrent: try place(recurrent.count) { recurrent[$0] },
                            bias: try place(one.count) { one[$0] + other[$0] }
                        )
                    }
                }

                let table = try read(sum, [32, Self.latent])
                let rows = (0 ..< 16).map { 2 * $0 + Int(ExactAudioSeal.payload >> (15 - $0)) & 1 }
                let widths = Self.strides.indices.map { Self.channels << $0 }
                return (
                    entry: try convolution("encoder.model.0", 1, Self.channels, taps: 7),
                    narrow: try convolution("encoder.model.15", Self.hidden, Self.latent, taps: Self.frameTaps),
                    widen: try convolution("decoder.model.0", Self.latent, Self.hidden, taps: Self.frameTaps),
                    exit: try convolution("decoder.model.15", Self.channels, 1, taps: 7),
                    encoder: try zip(widths, Self.strides).enumerated().map { index, stage in
                        (
                            try residual("encoder.model.\(1 + 3 * index)", stage.0),
                            try convolution(
                                "encoder.model.\(3 + 3 * index)", stage.0, 2 * stage.0, taps: 2 * stage.1, stride: stage.1
                            )
                        )
                    },
                    decoder: try zip(widths, Self.strides).reversed().enumerated().map { index, stage in
                        (
                            try upsampling("decoder.model.\(3 + 3 * index)", 2 * stage.0, stage.0, stride: stage.1),
                            try residual("decoder.model.\(4 + 3 * index)", stage.0)
                        )
                    },
                    encoderCells: try cells("encoder.model.13"), decoderCells: try cells("decoder.model.1"),
                    messageRows: try place(16 * Self.latent) { table[rows[$0 / Self.latent] * Self.latent + $0 % Self.latent] },
                    message: try place(Self.latent) { _ in 0 }
                )
            }
            weights = buffer
        }
    }
}
