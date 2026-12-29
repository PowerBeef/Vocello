import Foundation
import Metal

// The speech decoder's convolutions and upsamplings and the watermark's upsamplings, whose kernels also
// do the steps that followed them in 3.2.1. MLX had a kernel for every step. These round after each
// step too and add in MLX's order, so no value changes.

/// What a joined kernel does with each sum once it has added the bias.
struct ExactFinish {
    /// The snake activation of the result, which the next layer reads.
    struct Activation { let rate, share, out: UInt64 }

    let signal: UInt64
    /// Adds the signal in memory to the result.
    var adds = false
    /// Writes the result to the signal.
    var keeps = true
    var activation: Activation?

    fileprivate var constants: [ExactKernelLibrary.Constant] {
        [.flag(0, adds), .flag(1, keeps), .flag(2, activation != nil)]
    }

    /// The arguments of a joined kernel. It does not read those of the steps it leaves out.
    func arrays(_ source: UInt64, _ filter: UInt64, _ bias: UInt64) -> [UInt64] {
        [
            source, filter, bias, signal, activation?.rate ?? bias, activation?.share ?? bias, activation?.out ?? bias,
        ]
    }
}

/// A transposed convolution that turns each row into `stride` rows.
struct ExactUpsampling {
    let inputs, outputs, taps, stride: Int
    let filter, bias: UInt64
    /// The filter is in MLX's order, `[output, tap, input]`. A model file has `[input, output, tap]`.
    let isOrdered: Bool

    /// Each output row reads two input rows, through two taps. One pass over the inputs can take both if
    /// MLX summed them in different parts, and the second one in no more than two.
    func takesBothRows(_ parts: (size: Int, count: Int)) -> Bool {
        func place(_ tap: Int, _ input: Int) -> Int { min((tap * inputs + input) / parts.size, parts.count - 1) }
        return taps == 2 * stride && (stride ..< taps).allSatisfy { tap in
            let first = place(tap, 0)
            return place(tap - stride, inputs - 1) < first && place(tap, inputs - 1) <= first + 1
        }
    }
}

extension ExactLayerBuilder {
    /// A convolution without padding to `[rows, outputs]`. The filter is in the order of the model
    /// file, `[output, input, tap]`.
    func joinedConvolution(
        rows: Int, inputs: Int, outputs: Int, taps: Int, dilation: Int, finish: ExactFinish
    ) throws -> ExactDispatch {
        // This refuses shapes that MLX gave to other kernels.
        _ = try ExactKernelRules.convolutionBlocks(rows: rows, inputs: inputs, outputs: outputs)
        guard inputs.isMultiple(of: 16), outputs.isMultiple(of: 16), (1 ... 7).contains(taps), dilation > 0 else {
            throw Metal4Error.invalidInput("Exact kernels do not support this convolution.")
        }
        // A SIMD group computes 32 rows. Several of them read a long filter faster together.
        let sharing = taps > 1 && rows > 32 ? 4 : 1
        return try ExactDispatch(
            library.pipeline("vocello_exact_convolve\(sharing > 1 ? "_shared" : "")", finish.constants, threads: nil),
            [(7, try parameters.add([rows, outputs, inputs, taps, dilation].map(Int32.init)))],
            groups: (outputs / 16, (rows + 32 * sharing - 1) / (32 * sharing), 1), per: (32 * sharing, 1, 1)
        )
    }

    /// An upsampling of the `rows` input rows from its first argument on. A filter longer than the
    /// stride also reads the row before them. MLX chose its kernel from the `counted` input rows of
    /// 3.2.1, which had no row of zeros where the reading starts or ends.
    func joinedUpsampling(
        _ layer: ExactUpsampling, rows: Int, counted: Int, finish: ExactFinish
    ) throws -> ExactDispatch {
        let (inputs, outputs, taps, stride) = (layer.inputs, layer.outputs, layer.taps, layer.stride)
        // The short filters of a file are read where they are, like the ordered ones.
        let isShared = !layer.isOrdered && taps > stride
        // For a stride of two, a shared kernel has fewer threads than rows to read.
        guard rows > 0, counted > 0, inputs.isMultiple(of: 32), outputs.isMultiple(of: 32),
              stride > 1, taps == stride || taps == 2 * stride, !isShared || (3 ... 8).contains(stride) else {
            throw Metal4Error.invalidInput("Exact kernels do not support this upsampling.")
        }
        let parts = try ExactKernelRules.denseProduct(
            rows: (counted - 1) * stride + taps, inputs: taps * inputs, outputs: outputs
        ).parts(of: taps * inputs)
        let constant = isShared ? ExactKernelLibrary.Constant.flag(4, layer.takesBothRows(parts)) : .flag(3, layer.isOrdered)
        let accelerated = library.usesAccelerators
        let name = "vocello_exact_upsample" + (isShared ? "_shared" : "") + (accelerated ? "_accelerated" : "")
        // A threadgroup makes 32 rows of one phase, or of all phases when these share the filter.
        let wide = isShared ? (accelerated ? 16 : 8) : 32
        let threads = isShared ? (accelerated ? 32 : 16) * stride : accelerated ? 32 : 64
        return try ExactDispatch(
            library.pipeline(name, finish.constants + [constant], threads: nil),
            [(7, try parameters.add([rows, outputs, inputs, taps, stride, parts.size, parts.count].map(Int32.init)))],
            groups: (outputs / wide, (rows + 31) / 32, isShared ? 1 : stride), per: (threads, 1, 1)
        )
    }
}
