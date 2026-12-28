import Foundation
import Metal

/// The kernel that MLX in shipped 3.2.1 chose for each product, convolution and
/// attention call. Different kernels round differently, so the choice is part of
/// the result. Ported from `quantized.cpp`, `matmul.cpp`, `conv.cpp` and
/// `scaled_dot_product_attention.cpp` of the pinned MLX; see
/// `docs/reference/mlx-guide.md`.
struct ExactKernelRules: Sendable, Equatable {
    /// GPU generation from the architecture name, such as 18 in `applegpu_g18g`.
    let generation: Int
    /// Size letter from the same name: `p` phone, `g` base, `s` Max, `d` Ultra.
    let size: Character
    /// MLX used the neural accelerators from macOS and iOS 26.2 on newer GPUs.
    let usesAccelerator: Bool
    /// MLX gave these GPUs other blocks for a whole FP32 product. Its source also names
    /// a size `c`, but only there.
    var usesLargeProductBlocks: Bool { size == "s" || size == "c" || size == "d" }

    static let groupSize = 64

    init(architecture: String, systemHasAccelerator: Bool) throws {
        let name = Array(architecture)
        guard name.count >= 3, let size = name.last,
              let tens = name[name.count - 3].wholeNumberValue,
              let ones = name[name.count - 2].wholeNumberValue,
              tens * 10 + ones >= 13 else {
            throw Metal4Error.invalidInput("Exact kernels do not know this GPU architecture.")
        }
        self.generation = tens * 10 + ones
        self.size = size
        self.usesAccelerator = systemHasAccelerator && generation >= (size == "p" ? 18 : 17)
    }

    init(device: any MTLDevice) throws {
        var available = false
        if #available(macOS 26.2, iOS 26.2, *) { available = true }
        try self.init(architecture: device.architecture.name, systemHasAccelerator: available)
    }

    enum Product: Equatable, Sendable {
        /// One matrix-vector product per row.
        case vector
        /// A few rows that share each weight read.
        case wide(rowsPerGroup: Int)
        /// The input width cut into partitions whose BF16 results are summed.
        case split(partitions: Int)
        case accelerated(rowBlock: Int)
        case steel
    }

    /// Rows at which MLX leaves the vector kernels.
    func rowLimit(inputs: Int, outputs: Int) -> Int {
        let widest = max(inputs, outputs)
        let limits: (Int, Int, Int)
        if generation >= 17, size != "d" {
            limits = (33, 25, 13)
        } else if generation >= 15, size != "d" {
            limits = (13, 15, 13)
        } else if size == "d" {
            limits = (32, 18, 12)
        } else {
            limits = (14, 10, 6)
        }
        return widest <= 2_048 ? limits.0 : widest <= 4_096 ? limits.1 : limits.2
    }

    func product(rows: Int, inputs: Int, outputs: Int) throws -> Product {
        // MLX has other kernels for 64 and 128 inputs, and for output widths that
        // are not whole tiles. No Qwen3-TTS projection uses either.
        guard rows > 0, inputs > 128, inputs.isMultiple(of: 512), outputs > 0, outputs.isMultiple(of: 32) else {
            throw Metal4Error.invalidInput("Exact kernels do not support this projection shape.")
        }
        if rows < rowLimit(inputs: inputs, outputs: outputs) {
            guard rows >= 2, generation >= 15 else { return .vector }
            let groups = (rows + 4) / 5
            return .wide(rowsPerGroup: (rows + groups - 1) / groups)
        }
        let tiles = (outputs / 32) * ((rows + 31) / 32)
        var partitions = min(max(1, 512 / tiles), inputs / Self.groupSize)
        while partitions > 1, !inputs.isMultiple(of: partitions * Self.groupSize) { partitions -= 1 }
        if partitions > 1 { return .split(partitions: partitions) }
        guard usesAccelerator else { return .steel }
        // Its tiles are 64 wide, and MLX has another kernel for a partial tile.
        guard outputs.isMultiple(of: 64) else {
            throw Metal4Error.invalidInput("Exact kernels do not support this projection shape.")
        }
        return .accelerated(rowBlock: rows <= 32 ? 32 : 64)
    }

    enum DenseProduct: Equatable, Sendable {
        /// One matrix-vector product.
        case vector
        /// The input width cut into parts whose results are summed.
        case split(block: Int, inputBlock: Int, part: Int)
        case whole(rowBlock: Int, inputBlock: Int)
        /// The same two without the accelerators.
        case steelSplit(rowBlock: Int, outputBlock: Int, partitions: Int)
        case steelWhole(rowBlock: Int, outputBlock: Int, inputBlock: Int)

        /// The parts into which MLX cut an input of this width. The last one can have another size.
        func parts(of inputs: Int) -> (size: Int, count: Int) {
            switch self {
            case .split(_, _, let part): (part, (inputs + part - 1) / part)
            case .steelSplit(_, _, let partitions): (inputs / 16 / partitions * 16, partitions)
            case .vector, .whole, .steelWhole: (inputs, 1)
            }
        }
    }

    /// The FP32 products of the speech decoder, the watermark and the voice analysis.
    /// Other shapes take kernels that no recording covers.
    func denseProduct(rows: Int, inputs: Int, outputs: Int, transposed: Bool) throws -> DenseProduct {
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
        guard usesAccelerator else {
            return steelProduct(rows: rows, inputs: inputs, outputs: outputs, transposed: transposed)
        }
        let widest = max(rows, outputs)
        if inputs >= 3 * widest || (widest <= 1_024 && inputs > 2 * widest) {
            let small = (rows + outputs) / 2 < 512 || inputs <= 4_096
            let part = inputs <= 1_024 ? inputs / 2 : inputs <= 2_048 ? 1_024 : inputs <= 4_096 ? 2_048 : 4_096
            return .split(block: small ? 64 : 128, inputBlock: small ? 256 : 512, part: part)
        }
        guard usesLargeProductBlocks else { return .whole(rowBlock: 128, inputBlock: 512) }
        return .whole(rowBlock: 64, inputBlock: inputs >= 8_192 && inputs > rows + outputs ? 64 : 256)
    }

    private func steelProduct(rows: Int, inputs: Int, outputs: Int, transposed: Bool) -> DenseProduct {
        func tiles(_ size: Int) -> Int { ((rows + size - 1) / size) * ((outputs + size - 1) / size) }
        let steps = inputs / 16
        if tiles(16) <= (size == "s" || size == "d" ? 2_048 : 1_024), steps >= 8, inputs >= max(rows, outputs) {
            // The next power of two of the steps for each tile, from 2 to 32.
            var partitions = 2
            while partitions < 32, partitions < steps / tiles(32) { partitions *= 2 }
            return .steelSplit(rowBlock: rows < 40 ? 16 : 32, outputBlock: outputs < 40 ? 16 : 32, partitions: partitions)
        }
        let narrow = DenseProduct.steelWhole(rowBlock: 64, outputBlock: 32, inputBlock: 32)
        let square = DenseProduct.steelWhole(rowBlock: 64, outputBlock: 64, inputBlock: 16)
        if size == "d" {
            guard rows * outputs < 1 << 20 else { return square }
            return transposed ? .steelWhole(rowBlock: 32, outputBlock: 64, inputBlock: 16) : narrow
        }
        return transposed && !usesLargeProductBlocks ? narrow : square
    }

    /// Tile sizes of an FP32 convolution: output rows, then output channels.
    func convolutionBlocks(rows: Int, inputs: Int, outputs: Int) throws -> (rows: Int, outputs: Int) {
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
    func phaseFactorMask(rows: Int) -> UInt32 {
        usesAccelerator && rows > 1 ? 0xFFFF_E000 : 0xFFFF_FFFF
    }

    enum Attention: Equatable, Sendable {
        case vector
        case twoPass(blocks: Int)
        case accelerated
        case steel
    }

    func attention(rows: Int, keys: Int, queryHeads: Int, keyHeads: Int) -> Attention {
        guard rows <= 8 else { return usesAccelerator ? .accelerated : .steel }
        let large = size == "d" || size == "s"
        guard (large && keys >= 1_024) || (keyHeads < queryHeads && keys >= 4_096) else { return .vector }
        let lanes = queryHeads / keyHeads * rows
        switch size {
        case "s":
            guard keys > 1_024, lanes > 4 else { return .twoPass(blocks: 64) }
            return .twoPass(blocks: keys <= 8_192 ? 128 : keys <= 32_768 ? 256 : keys <= 65_536 ? 512 : 1_024)
        case "d":
            if lanes <= 2, keys > 8_192 { return .twoPass(blocks: 256) }
            guard lanes >= 6, keys >= 16_384 else { return .twoPass(blocks: 128) }
            return .twoPass(blocks: keys < 65_536 ? 512 : 1_024)
        default:
            return .twoPass(blocks: lanes >= 4 ? 64 : 32)
        }
    }
}
