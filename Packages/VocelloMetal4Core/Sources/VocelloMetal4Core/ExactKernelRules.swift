import Foundation

/// The kernel that MLX in shipped 3.2.1 chose for each product, convolution and
/// attention call. Different kernels round differently, so the choice is part of
/// the result.
///
/// MLX also chose by GPU and system, so 3.2.1 did not speak the same on every device.
/// These are its choices on a GPU with neural accelerators from macOS and iOS 26.2 on,
/// except the largest ones. They are the reference for every device, and
/// `ExactKernelLibrary` keeps to them without the accelerators too. Ported from
/// `quantized.cpp`, `matmul.cpp`, `conv.cpp` and `scaled_dot_product_attention.cpp`
/// of the pinned MLX; see `docs/reference/mlx-guide.md`.
enum ExactKernelRules {
    static let groupSize = 64

    enum Product: Equatable, Sendable {
        /// One matrix-vector product per row.
        case vector
        /// A few rows that share each weight read.
        case wide(rowsPerGroup: Int)
        /// The input width cut into partitions whose BF16 results are summed.
        case split(partitions: Int)
        /// The whole product on the accelerators.
        case accelerated(rowBlock: Int)
    }

    static func product(rows: Int, inputs: Int, outputs: Int) throws -> Product {
        // MLX has other kernels for 64 and 128 inputs, and for output widths that
        // are not whole tiles. No Qwen3-TTS projection uses either.
        guard rows > 0, inputs > 128, inputs.isMultiple(of: 512), outputs > 0, outputs.isMultiple(of: 32) else {
            throw Metal4Error.invalidInput("Exact kernels do not support this projection shape.")
        }
        let widest = max(inputs, outputs)
        if rows < (widest <= 2_048 ? 33 : widest <= 4_096 ? 25 : 13) {
            guard rows >= 2 else { return .vector }
            let groups = (rows + 4) / 5
            return .wide(rowsPerGroup: (rows + groups - 1) / groups)
        }
        let tiles = (outputs / 32) * ((rows + 31) / 32)
        var partitions = min(max(1, 512 / tiles), inputs / groupSize)
        while partitions > 1, !inputs.isMultiple(of: partitions * groupSize) { partitions -= 1 }
        if partitions > 1 { return .split(partitions: partitions) }
        // Its tiles are 64 wide, and MLX has another kernel for a partial tile.
        guard outputs.isMultiple(of: 64) else {
            throw Metal4Error.invalidInput("Exact kernels do not support this projection shape.")
        }
        return .accelerated(rowBlock: rows <= 32 ? 32 : 64)
    }

    enum DenseProduct: Equatable, Sendable {
        /// One matrix-vector product.
        case vector
        /// The input width cut into parts on the accelerators, whose results are summed.
        case split(block: Int, inputBlock: Int, part: Int)
        /// The whole product on the accelerators.
        case whole

        /// The parts into which MLX cut an input of this width. The last one can be shorter.
        func parts(of inputs: Int) -> (size: Int, count: Int) {
            guard case .split(_, _, let part) = self else { return (inputs, 1) }
            return (part, (inputs + part - 1) / part)
        }
    }

    /// The FP32 products of the speech decoder, the watermark and the voice analysis.
    /// Other shapes take kernels that no recording covers.
    static func denseProduct(rows: Int, inputs: Int, outputs: Int) throws -> DenseProduct {
        // The mel filters read 513 frequencies.
        guard rows > 0, inputs > 64, inputs.isMultiple(of: 64) || inputs == 513,
              outputs > 0, outputs.isMultiple(of: 32) else {
            throw Metal4Error.invalidInput("Exact kernels do not support this FP32 product.")
        }
        if rows == 1 {
            guard inputs < 16 * outputs, outputs < 4_096 else {
                throw Metal4Error.invalidInput("Exact kernels do not support this FP32 product.")
            }
            return .vector
        }
        let widest = max(rows, outputs)
        guard inputs >= 3 * widest || (widest <= 1_024 && inputs > 2 * widest) else { return .whole }
        let small = (rows + outputs) / 2 < 512 || inputs <= 4_096
        let part = inputs <= 1_024 ? inputs / 2 : inputs <= 2_048 ? 1_024 : inputs <= 4_096 ? 2_048 : 4_096
        return .split(block: small ? 64 : 128, inputBlock: small ? 256 : 512, part: part)
    }

    /// Tile sizes of an FP32 convolution: output rows, then output channels.
    static func convolutionBlocks(rows: Int, inputs: Int, outputs: Int) throws -> (rows: Int, outputs: Int) {
        // MLX has other kernels for two to four inputs.
        guard rows > 0, inputs == 1 || (inputs > 0 && inputs.isMultiple(of: 16)), outputs > 0,
              outputs <= 16 || outputs.isMultiple(of: 16) else {
            throw Metal4Error.invalidInput("Exact kernels do not support this convolution.")
        }
        let block = rows >= 8_192 && inputs >= 64 ? 64 : 32
        return (block, outputs <= 16 ? 8 : block == 64 || outputs >= 64 ? 64 : 32)
    }

    /// Bits of each FP32 factor that MLX kept in the rotary phase product. For
    /// several rows it used the neural accelerators, whose TF32 format drops the
    /// low 13 bits, so 3.2.1 placed prompt rows slightly off their true angle. One
    /// row took a vector kernel in full FP32.
    static func phaseFactorMask(rows: Int) -> UInt32 { rows > 1 ? 0xFFFF_E000 : 0xFFFF_FFFF }

    enum Attention: Equatable, Sendable {
        case vector
        case twoPass(blocks: Int)
        /// On the accelerators.
        case accelerated
    }

    static func attention(rows: Int, keys: Int, queryHeads: Int, keyHeads: Int) -> Attention {
        guard rows <= 8 else { return .accelerated }
        guard keyHeads < queryHeads, keys >= 4_096 else { return .vector }
        return .twoPass(blocks: queryHeads / keyHeads * rows >= 4 ? 64 : 32)
    }
}
