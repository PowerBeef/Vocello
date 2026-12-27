import Foundation
import Metal

// FP32 products and convolutions of the speech decoder, dispatched as MLX did.

/// `x` times a transposed weight, plus a bias when the layer has one.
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
        rows: Int, inputs: Int, outputs: Int, biased: Bool
    ) throws {
        self.choice = choice
        let (m, n, k) = (Int32(rows), Int32(outputs), Int32(inputs))
        let large = library.rules.size == "s" || library.rules.size == "d"
        switch choice {
        case .vector:
            guard rows == 1 else { throw Metal4Error.invalidInput("A vector product takes one row.") }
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
            let across = (outputs + 127) / 128, down = (rows + rowBlock - 1) / rowBlock
            let swizzle = large ? 2 : down <= 3 ? 0 : 1
            let area = Int64(rows * outputs)
            var fixed = [(4, try parameters.add([
                m, n, k, k, k, n, Int32(across), Int32(down), 0, 0, 0, 0,
                Int32(truncatingIfNeeded: area), Int32(truncatingIfNeeded: area >> 32),
                Int32(swizzle), Int32(inputs / inputBlock), 1, 0,
            ]))]
            if biased {
                let one = Int32(bitPattern: Float(1).bitPattern)
                fixed.append((5, try parameters.add([Int32(0), 1, 0, 0, one, one])))
            }
            let width = rowBlock / 32
            product = try ExactDispatch(
                library.pipeline(
                    "steel_gemm_fused_nax_nt_float32_float32_bm\(rowBlock)_bn128_bk\(inputBlock)_wm\(width)_wn4",
                    [
                        .flag(10, false), .flag(100, biased), .flag(110, false),
                        .flag(200, rows.isMultiple(of: rowBlock)), .flag(201, outputs.isMultiple(of: 128)),
                        .flag(202, inputs.isMultiple(of: inputBlock)),
                    ]
                ),
                fixed, groups: (across << swizzle, (down + (1 << swizzle) - 1) >> swizzle, 1), per: (32, 4, width)
            )
            (sum, partBytes) = (nil, 0)
        case .split(let block, let inputBlock, let part):
            let across = (outputs + block - 1) / block, down = (rows + block - 1) / block
            let count = (inputs + part - 1) / part, swizzle = down <= 3 ? 0 : 1
            let groups = (across << swizzle) * ((down + (1 << swizzle) - 1) >> swizzle) * count
            product = try ExactDispatch(
                library.pipeline(
                    "steel_gemm_splitk_nax_nt_float32_float32_bm\(block)_bn\(block)_bk\(inputBlock)_wm\(block / 32)_wn\(block / 32)",
                    [.flag(200, rows.isMultiple(of: block)), .flag(201, outputs.isMultiple(of: block))]
                ),
                [(3, try parameters.add([
                    m, n, k, k, k, n, Int32(across), Int32(down), Int32(count), m * n, Int32(part),
                    Int32(swizzle), Int32(part / inputBlock),
                ]))],
                groups: (groups, 1, 1), per: (32, block / 32, block / 32)
            )
            var fixed = [
                (2, try parameters.add(Int32(count))), (3, try parameters.add(m * n)), (4, try parameters.add(n)),
            ]
            if biased {
                let unit = try parameters.add(Float(1))
                fixed += [(6, try parameters.add(Int32(0))), (7, try parameters.add(Int32(1))), (8, unit), (9, unit)]
            }
            sum = try ExactDispatch(
                library.pipeline("steel_gemm_splitk_accum_float32_float32\(biased ? "_axbpy" : "")"), fixed,
                threads: (outputs, rows, 1), per: (32, 8, 1)
            )
            partBytes = count * rows * outputs * 4
        }
    }

    /// Ends with a barrier.
    func encode(_ pass: ExactPass, x: UInt64, weight: UInt64, bias: UInt64?, out: UInt64, parts: UInt64) {
        // The kernels leave the bias argument unread when the layer has none.
        let bias = bias ?? x
        switch choice {
        case .vector:
            pass.run(product, [weight, x, bias, out])
        case .whole:
            pass.run(product, [x, weight, bias, out])
        case .split:
            pass.run(product, [x, weight, parts])
            pass.barrier()
            // The fixed parameters replace arguments 2 to 4.
            if let sum { pass.run(sum, [parts, out, bias, bias, bias, bias]) }
        }
        pass.barrier()
    }
}

extension ExactLayerBuilder {
    /// A convolution without padding from `[rows, inputs]`, bound as input, filter and output.
    func convolution(rows: Int, inputs: Int, outputs: Int, taps: Int, dilation: Int) throws -> ExactDispatch {
        let block = try library.rules.convolutionBlocks(rows: rows, inputs: inputs, outputs: outputs)
        let source = rows + (taps - 1) * dilation
        let (c, o, step) = (Int32(inputs), Int32(outputs), Int32(inputs * dilation))
        let shape: [Int32] = [
            1, c, o, Int32(source), 1, Int32(taps), 1, Int32(rows), 1,
            1, 1, 0, 0, Int32(dilation), 1, 1, 1, 0,
            Int32(source) * c, 0, c, 0, 0, 0, 1, 0,
            Int32(taps) * c, 0, c, 0, 0, 0, 1, 0,
            Int32(rows) * o, 0, o, 0, 0, 0, 1, 0,
            1, 0,
        ]
        let across = (outputs + block.outputs - 1) / block.outputs, down = (rows + block.rows - 1) / block.rows
        let tiles: [Int32] = [
            Int32(rows), o, Int32(taps) * c, Int32(taps * inputs / 16),
            0, step, 16 - Int32(taps - 1) * step, Int32(across), Int32(down), 0,
        ]
        let (tall, wide) = block.outputs == 8 ? (4, 1) : (2, 2)
        return try ExactDispatch(
            library.pipeline(
                "implicit_gemm_conv_2d_float32_bm\(block.rows)_bn\(block.outputs)_bk16_wm\(tall)_wn\(wide)_channel_l_filter_s"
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
        // From 32 rows MLX uses another kernel, and the thread count depends on the width.
        guard rows < 32, width == 512 else {
            throw Metal4Error.invalidInput("Exact kernels do not support this row sum.")
        }
        let none = try parameters.add(Int64(0))
        return try ExactDispatch(
            library.pipeline("row_reduce_looped_1_reduce_sumfloat32"),
            [
                (2, try parameters.add(Int64(width))), (3, try parameters.add(Int64(1))),
                (4, try parameters.add(Int32(rows))), (5, try parameters.add(Int64(width))),
                (6, try parameters.add(Int32(1))), (7, none), (8, none), (9, none),
            ],
            threads: (32, rows, 1), per: (32, 1, 1)
        )
    }
}
