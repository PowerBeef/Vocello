import Foundation
import Metal

// FP32 products, convolutions and sums of the speech decoder, the watermark and the
// voice analysis, dispatched as MLX did.

/// `x` times a weight, plus a bias when the layer has one. Weights are stored as
/// `[outputs, inputs]`, except the mel filters, which are not transposed.
struct ExactDenseProduct {
    private let product: ExactDispatch
    private let sum: ExactDispatch?
    private let choice: ExactKernelRules.DenseProduct
    /// Space the parts of a split product need.
    let partBytes: Int

    /// `rows` may be a tile of a larger product. MLX chose from the whole one, so
    /// the choice comes from the caller.
    init(
        _ library: ExactKernelLibrary, _ parameters: ExactParameters, _ choice: ExactKernelRules.DenseProduct,
        rows: Int, inputs: Int, outputs: Int, biased: Bool, transposed: Bool = true
    ) throws {
        self.choice = choice
        let (m, n, k) = (Int32(rows), Int32(outputs), Int32(inputs))
        let order = transposed ? "nt" : "nn", weightRow = transposed ? k : n
        switch choice {
        case .vector:
            guard rows == 1, transposed else { throw Metal4Error.invalidInput("A vector product takes one row.") }
            let none = try parameters.add(Int64(0)), one = try parameters.add(Int32(1))
            let unit = try parameters.add(Float(1))
            product = try ExactDispatch(
                library.pipeline("gemv_float32_bm4_bn1_sm1_sn32_tm4_tn4_nc0_axpby\(biased ? 1 : 0)"),
                [
                    (4, try parameters.add(k)), (5, try parameters.add(n)), (6, try parameters.add(k)),
                    (7, unit), (8, unit), (9, one), (10, one), (11, none), (12, none), (13, none), (14, one),
                ],
                groups: ((outputs + 15) / 16, 1, 1), per: (32, 1, 4)
            )
            (sum, partBytes) = (nil, 0)
        case .whole(let rowBlock, let inputBlock):
            let down = (rows + rowBlock - 1) / rowBlock
            (product, sum, partBytes) = (try whole(
                "nax_", (rowBlock, 128, inputBlock), across: 4,
                swizzle: library.rules.usesLargeProductBlocks ? 2 : down <= 3 ? 0 : 1
            ), nil, 0)
        case .steelWhole(let rowBlock, let outputBlock, let inputBlock):
            (product, sum, partBytes) = (
                try whole("", (rowBlock, outputBlock, inputBlock), across: 2, swizzle: 0), nil, 0
            )
        case .split(let block, let inputBlock, let part):
            let across = (outputs + block - 1) / block, down = (rows + block - 1) / block
            let count = (inputs + part - 1) / part, swizzle = down <= 3 ? 0 : 1
            let groups = (across << swizzle) * ((down + (1 << swizzle) - 1) >> swizzle) * count
            product = try ExactDispatch(
                library.pipeline(
                    "steel_gemm_splitk_nax_\(order)_float32_float32_bm\(block)_bn\(block)_bk\(inputBlock)_wm\(block / 32)_wn\(block / 32)",
                    [.flag(200, rows.isMultiple(of: block)), .flag(201, outputs.isMultiple(of: block))]
                ),
                [(3, try parameters.add([
                    m, n, k, k, weightRow, n, Int32(across), Int32(down), Int32(count), m * n, Int32(part),
                    Int32(swizzle), Int32(part / inputBlock),
                ]))],
                groups: (groups, 1, 1), per: (32, block / 32, block / 32)
            )
            (sum, partBytes) = (try total(count), count * rows * outputs * 4)
        case .steelSplit(let rowBlock, let outputBlock, let count):
            let across = (outputs + outputBlock - 1) / outputBlock, down = (rows + rowBlock - 1) / rowBlock
            let steps = inputs / 16 / count
            let even = rows.isMultiple(of: rowBlock) && outputs.isMultiple(of: outputBlock)
            product = try ExactDispatch(
                library.pipeline(
                    "steel_gemm_splitk_\(order)_float32_float32_bm\(rowBlock)_bn\(outputBlock)_bk16_wm2_wn2"
                        + "_MN_\(even ? "t" : "n")aligned_K_\(inputs.isMultiple(of: 16) ? "t" : "n")aligned"
                ),
                [(3, try parameters.add([
                    m, n, k, k, weightRow, n, Int32(across), Int32(down), Int32(count), m * n, Int32(steps * 16),
                    0, Int32(steps),
                ]))],
                groups: (across, down, count), per: (32, 2, 2)
            )
            (sum, partBytes) = (try total(count), count * rows * outputs * 4)
        }

        /// One product over the whole input, with `across` SIMD groups along a tile's outputs.
        func whole(
            _ family: String, _ block: (rows: Int, outputs: Int, inputs: Int), across lanes: Int, swizzle: Int
        ) throws -> ExactDispatch {
            let across = (outputs + block.outputs - 1) / block.outputs, down = (rows + block.rows - 1) / block.rows
            let area = Int64(rows * outputs), height = block.rows / 32
            var fixed = [(4, try parameters.add([
                m, n, k, k, weightRow, n, Int32(across), Int32(down), 0, 0, 0, 0,
                Int32(truncatingIfNeeded: area), Int32(truncatingIfNeeded: area >> 32),
                Int32(swizzle), Int32(inputs / block.inputs), 1, 0,
            ]))]
            if biased {
                let one = Int32(bitPattern: Float(1).bitPattern)
                fixed.append((5, try parameters.add([Int32(0), 1, 0, 0, one, one])))
            }
            return try ExactDispatch(
                library.pipeline(
                    "steel_gemm_fused_\(family)\(order)_float32_float32"
                        + "_bm\(block.rows)_bn\(block.outputs)_bk\(block.inputs)_wm\(height)_wn\(lanes)",
                    [
                        .flag(10, false), .flag(100, biased), .flag(110, false),
                        .flag(200, rows.isMultiple(of: block.rows)), .flag(201, outputs.isMultiple(of: block.outputs)),
                        .flag(202, inputs.isMultiple(of: block.inputs)),
                    ]
                ),
                fixed, groups: (across << swizzle, (down + (1 << swizzle) - 1) >> swizzle, 1), per: (32, lanes, height)
            )
        }

        /// The sum of the parts of a split product.
        func total(_ count: Int) throws -> ExactDispatch {
            var fixed = [
                (2, try parameters.add(Int32(count))), (3, try parameters.add(m * n)), (4, try parameters.add(n)),
            ]
            if biased {
                let unit = try parameters.add(Float(1))
                fixed += [(6, try parameters.add(Int32(0))), (7, try parameters.add(Int32(1))), (8, unit), (9, unit)]
            }
            return try ExactDispatch(
                library.pipeline("steel_gemm_splitk_accum_float32_float32\(biased ? "_axbpy" : "")"), fixed,
                threads: (outputs, rows, 1), per: (32, 8, 1)
            )
        }
    }

    /// Ends with a barrier.
    func encode(_ pass: ExactPass, x: UInt64, weight: UInt64, bias: UInt64?, out: UInt64, parts: UInt64) {
        // The kernels leave the bias argument unread when the layer has none.
        let bias = bias ?? x
        switch choice {
        case .vector:
            pass.run(product, [weight, x, bias, out])
        case .whole, .steelWhole:
            pass.run(product, [x, weight, bias, out])
        case .split, .steelSplit:
            pass.run(product, [x, weight, parts])
            pass.barrier()
            // The fixed parameters replace arguments 2 to 4.
            if let sum { pass.run(sum, [parts, out, bias, bias, bias, bias]) }
        }
        pass.barrier()
    }
}

extension ExactLayerBuilder {
    /// A convolution without padding to `[rows, outputs]`, bound as input, filter and
    /// output. `rows` may be a part of the `whole` output, from which MLX chose.
    func convolution(
        rows: Int, inputs: Int, outputs: Int, taps: Int, dilation: Int = 1, stride: Int = 1, whole: Int? = nil
    ) throws -> ExactDispatch {
        let block = try library.rules.convolutionBlocks(rows: whole ?? rows, inputs: inputs, outputs: outputs)
        let source = (rows - 1) * stride + (taps - 1) * dilation + 1
        let (c, o, step) = (Int32(inputs), Int32(outputs), Int32(inputs * dilation))
        let shape: [Int32] = [
            1, c, o, Int32(source), 1, Int32(taps), 1, Int32(rows), 1,
            Int32(stride), 1, 0, 0, Int32(dilation), 1, 1, 1, 0,
            Int32(source) * c, 0, c, 0, 0, 0, 1, 0,
            Int32(taps) * c, 0, c, 0, 0, 0, 1, 0,
            Int32(rows) * o, 0, o, 0, 0, 0, 1, 0,
            1, 0,
        ]
        let across = (outputs + block.outputs - 1) / block.outputs, down = (rows + block.rows - 1) / block.rows
        let tiles: [Int32] = [
            Int32(rows), o, Int32(taps) * c, Int32((taps * inputs + 15) / 16),
            0, step, 16 - Int32(taps - 1) * step, Int32(across), Int32(down), 0,
        ]
        let (tall, wide) = block.outputs == 8 ? (4, 1) : (2, 2)
        return try ExactDispatch(
            library.pipeline(
                "implicit_gemm_conv_2d_float32_bm\(block.rows)_bn\(block.outputs)_bk16_wm\(tall)_wn\(wide)"
                    + (inputs == 1 ? "_channel_1_filter_l" : "_channel_l_filter_s")
            ),
            [(3, try parameters.add(shape)), (4, try parameters.add(tiles))],
            groups: (across, down, 1), per: (32, wide, tall)
        )
    }

    /// FP32 layer normalisation, bound as input, weight, bias and output.
    func layerNorm(rows: Int, width: Int, epsilon: Float) throws -> ExactDispatch {
        let threads = (width / 8 + 31) / 32 * 32
        let one = try parameters.add(UInt32(1))
        return try ExactDispatch(
            library.pipeline("layer_normfloat32"),
            [(4, try parameters.add(epsilon)), (5, try parameters.add(UInt32(width))), (6, one), (7, one)],
            threads: (rows * threads, 1, 1), per: (threads, 1, 1)
        )
    }

    /// The sum of each FP32 row, from `[rows, width]`.
    func rowSums(rows: Int, width: Int) throws -> ExactDispatch {
        // MLX has another kernel for narrower rows.
        guard rows > 0, width > 64 else {
            throw Metal4Error.invalidInput("Exact kernels do not support this row sum.")
        }
        // The number of threads decides which values are added first.
        let threads = width <= 512 ? 32 : width <= 1_024 ? 128 : min(1_024, ((width + 3) / 4 + 31) / 32 * 32)
        if rows >= 32 {
            return try ExactDispatch(
                library.pipeline("row_reduce_simple_sumfloat32"),
                [(2, try parameters.add(UInt64(width))), (3, try parameters.add(Int64(rows)))],
                threads: (threads, (rows + 3) / 4, 1), per: (threads, 1, 1)
            )
        }
        let none = try parameters.add(Int64(0))
        return try ExactDispatch(
            library.pipeline("row_reduce_looped_1_reduce_sumfloat32"),
            [
                (2, try parameters.add(Int64(width))), (3, try parameters.add(Int64(1))),
                (4, try parameters.add(Int32(rows))), (5, try parameters.add(Int64(width))),
                (6, try parameters.add(Int32(1))), (7, none), (8, none), (9, none),
            ],
            threads: (threads, rows, 1), per: (threads, 1, 1)
        )
    }

    /// The place of the smallest value of each FP32 row, from `[rows, width]`.
    func smallest(rows: Int, width: Int) throws -> ExactDispatch {
        let state = try library.pipeline("argmin_float32")
        let threads = (min((width + 3) / 4, state.maxTotalThreadsPerThreadgroup) + 31) / 32 * 32
        return try ExactDispatch(
            state,
            [
                (2, try parameters.add(Int32(rows))), (3, try parameters.add(Int64(width))),
                (4, try parameters.add(Int64(1))), (5, try parameters.add(UInt64(1))),
                (6, try parameters.add(Int64(1))), (7, try parameters.add(UInt64(width))),
            ],
            threads: (threads, rows, 1), per: (threads, 1, 1)
        )
    }

    /// The softmax of each FP32 row, from `[rows, width]`, bound as input and output.
    func softmax(rows: Int, width: Int) throws -> ExactDispatch {
        let block = width <= 4_096
        let state = try library.pipeline(block ? "block_softmax_float32" : "looped_softmax_float32")
        let threads = block ? ((width + 3) / 4 + 31) / 32 * 32 : state.maxTotalThreadsPerThreadgroup
        return try ExactDispatch(
            state, [(2, try parameters.add(Int32(width)))], threads: (rows * threads, 1, 1), per: (threads, 1, 1)
        )
    }
}

/// A filter to put in MLX's order, `[output, tap, input]`, from the order of its file.
struct ExactFilter {
    let source, target: UInt64
    let outputs, taps, inputs, outputStride, inputStride: Int
}

extension ExactPass {
    func order(_ filters: [ExactFilter], _ library: ExactKernelLibrary, _ parameters: ExactParameters) throws {
        for filter in filters {
            try run(
                ExactDispatch(
                    library.pipeline("vocello_exact_order_filter"),
                    [(2, try parameters.add([UInt32(filter.outputStride), UInt32(filter.inputStride)]))],
                    threads: (filter.inputs, filter.taps, filter.outputs), per: (64, 1, 4)
                ),
                [filter.source, filter.target]
            )
        }
    }
}

/// A transposed convolution that turns each row into `stride` rows.
struct ExactUpsampling {
    let inputs, outputs, taps, stride: Int
    let filter, bias: UInt64
    /// The last row of the step before, when a streamed filter spans two rows.
    let context: UInt64?
}

/// Encodes FP32 layers over `[rows, channels]`. Each dispatch ends with a barrier.
protocol ExactFloatSteps {
    var pass: ExactPass { get }
    var layers: ExactLayerBuilder { get }
    /// Space for the laid out input of an upsampling, and for the parts of a split product.
    var scratch: any MTLBuffer { get }
    var parts: any MTLBuffer { get }
}

extension ExactFloatSteps {
    var library: ExactKernelLibrary { layers.library }
    var parameters: ExactParameters { layers.parameters }

    func multiply(
        _ choice: ExactKernelRules.DenseProduct, _ source: UInt64, _ weight: UInt64, _ bias: UInt64?,
        _ out: UInt64, _ rows: Int, inputs: Int, outputs: Int
    ) throws {
        let product = try ExactDenseProduct(
            library, parameters, choice, rows: rows, inputs: inputs, outputs: outputs, biased: bias != nil
        )
        guard product.partBytes <= parts.length else {
            throw Metal4Error.invalidInput("A split product exceeds its buffer.")
        }
        product.encode(pass, x: source, weight: weight, bias: bias, out: out, parts: parts.gpuAddress)
    }

    /// MLX lays out the input of every output row, then multiplies. This does the
    /// same in tiles of whole kernel blocks, which bounds the memory it takes.
    func upsample(_ layer: ExactUpsampling, _ source: UInt64, _ out: UInt64, _ rows: Int) throws {
        let count = (rows - 1) * layer.stride + layer.taps
        let width = layer.taps * layer.inputs
        let choice = try library.rules.denseProduct(rows: count, inputs: width, outputs: layer.outputs, transposed: true)
        var fit = scratch.length / (width * 4)
        if case .steelSplit(_, _, let partitions) = choice {
            fit = min(fit, parts.length / (partitions * layer.outputs * 4))
        }
        let tile = fit >= count ? count : fit / 128 * 128
        guard tile > 0 else { throw Metal4Error.invalidInput("An upsampling exceeds its buffers.") }
        for first in stride(from: 0, to: count, by: tile) {
            let part = min(tile, count - first)
            try dispatch(
                "vocello_exact_unfold", [source, scratch.gpuAddress],
                [(2, try parameters.add([
                    UInt32(layer.inputs), UInt32(layer.stride), UInt32(rows), UInt32(first),
                ]))],
                threads: (layer.inputs, layer.taps, part), per: (64, 2, 2)
            )
            try multiply(
                choice, scratch.gpuAddress, layer.filter, nil, out.floats(first * layer.outputs), part,
                inputs: width, outputs: layer.outputs
            )
        }
        try addBias(layer.bias, to: out, count, layer.outputs)
    }

    /// The mean of each column of `[rows, width]`. `parts` takes the sums of a long column.
    func means(of source: UInt64, to out: UInt64, _ rows: Int, _ width: Int) throws {
        guard rows >= 32, width >= 32, width < 32 * 1_024 else {
            throw Metal4Error.invalidInput("Exact kernels do not support this column mean.")
        }
        let one = try parameters.add(Int32(1)), unit = try parameters.add(UInt64(1))
        func reduction(_ rows: Int) throws -> [(index: Int, address: UInt64)] {
            let across = try parameters.add(Int64(width))
            return [
                (2, try parameters.add(UInt64(rows))), (3, across), (4, one),
                (5, try parameters.add(Int64(rows * width))), (6, one), (7, try parameters.add(Int32(rows))),
                (8, across), (9, one), (10, unit),
            ]
        }
        func looped(_ rows: Int) throws -> ExactDispatch {
            try ExactDispatch(
                library.pipeline("col_reduce_looped_1_32_32_reduce_sumfloat32"), try reduction(rows),
                threads: ((width + 31) / 32 * 256, 1, 1), per: (256, 1, 1)
            )
        }
        if rows > 256 {
            guard 32 * width * 4 <= parts.length else {
                throw Metal4Error.invalidInput("The sums of a column exceed their buffer.")
            }
            step(try ExactDispatch(
                library.pipeline("col_reduce_2pass_1_32_32_reduce_sumfloat32"),
                try reduction(rows) + [(11, unit)],
                threads: ((width + 31) / 32 * 256, 32, 1), per: (256, 1, 1)
            ), [source, parts.gpuAddress])
            step(try looped(32), [parts.gpuAddress, out])
        } else {
            step(try looped(rows), [source, out])
        }
        try each("vocello_exact_scale", [out], width, [(1, try parameters.add(Float(1 / Double(rows))))])
    }

    func addBias(_ bias: UInt64, to out: UInt64, _ rows: Int, _ width: Int) throws {
        try each("vocello_exact_add_bias_float", [out, bias], rows * width, [(2, try parameters.add(UInt32(width)))])
    }

    func copy(_ source: UInt64, _ out: UInt64, _ count: Int) throws {
        try each("vocello_exact_copy", [source, out], count)
    }

    func each(
        _ name: String, _ arrays: [UInt64], _ count: Int, _ fixed: [(index: Int, address: UInt64)] = []
    ) throws {
        try dispatch(name, arrays, fixed, threads: (count, 1, 1), per: (256, 1, 1))
    }

    func dispatch(
        _ name: String, _ arrays: [UInt64], _ fixed: [(index: Int, address: UInt64)],
        threads: (Int, Int, Int), per group: (Int, Int, Int)
    ) throws {
        step(try ExactDispatch(library.pipeline(name), fixed, threads: threads, per: group), arrays)
    }

    func step(_ dispatch: ExactDispatch, _ arrays: [UInt64]) {
        pass.run(dispatch, arrays)
        pass.barrier()
    }
}

extension UInt64 {
    /// The address of an FP32 value that many places further.
    func floats(_ count: Int) -> UInt64 { self + UInt64(count * 4) }
}
