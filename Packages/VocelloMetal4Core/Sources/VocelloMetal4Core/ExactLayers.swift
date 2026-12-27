import Foundation
import Metal

// Pieces that the exact Talker and the exact predictor share.

/// Encodes prepared dispatches into one compute encoder.
struct ExactPass {
    let encoder: any MTL4ComputeCommandEncoder
    let table: any MTL4ArgumentTable

    typealias Product = (
        ExactLinear, Metal4TalkerEngine.LinearWeights, x: UInt64, out: UInt64, parts: UInt64?
    )

    func barrier() {
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
    }

    func run(_ dispatch: ExactDispatch, _ tensors: [UInt64]) { dispatch.encode(encoder, table, tensors) }

    /// Independent products together, then the partition sums and biases they need.
    /// Ends with a barrier.
    func products(_ list: [Product]) {
        for (linear, weights, x, out, parts) in list {
            let target = linear.sum == nil ? out : parts ?? out
            run(linear.product, ExactLinear.addresses(weights) + [x, target])
        }
        barrier()
        let sums = list.filter { $0.0.sum != nil }
        for (linear, _, _, out, parts) in sums {
            if let sum = linear.sum, let parts { run(sum, [parts, out]) }
        }
        if !sums.isEmpty { barrier() }
        let biased = list.filter { $0.0.bias != nil }
        for (linear, weights, _, out, _) in biased {
            if let bias = linear.bias { run(bias, [out, weights.addBiasAddr]) }
        }
        if !biased.isEmpty { barrier() }
    }
}

extension Metal4TalkerEngine.LinearWeights {
    /// The kernels read only this from a projection, besides its addresses.
    func hasFormat(of other: Self) -> Bool {
        let same = switch (encoding, other.encoding) {
        case (.q4(_, _, _, let a), .q4(_, _, _, let b)), (.q8(_, _, _, let a), .q8(_, _, _, let b)): a == b
        default: false
        }
        return same && !hasAddBias && !other.hasAddBias
            && inFeatures == other.inFeatures && outFeatures == other.outFeatures
    }
}

extension Metal4TalkerEngine.EmbeddingWeights {
    /// The address of a BF16 table with rows of this width.
    func bfloatTable(width: Int) -> UInt64? {
        guard case .dense(let table, isF32: false) = encoding, dim == width else { return nil }
        return table
    }
}

extension Metal4TalkerEngine {
    /// Copies bytes of the mapped model file. 3.2.1 read the same rows with a file handle.
    func copyWeights(at address: UInt64, count: Int, to target: UnsafeMutableRawPointer) {
        let offset = Int(address - mapped.buffer.gpuAddress)
        precondition(offset >= 0 && count >= 0 && offset + count <= mapped.buffer.length)
        _ = unsafe memcpy(target, mapped.buffer.contents().advanced(by: offset), count)
    }
}

/// A quantized product and, when the input is split, the sum of its parts.
struct ExactLinear {
    let product: ExactDispatch
    let sum: ExactDispatch?
    let partBytes: Int
    let bias: ExactDispatch?

    static func addresses(_ weights: Metal4TalkerEngine.LinearWeights) -> [UInt64] {
        switch weights.encoding {
        case .q4(let weight, let scales, let biases, _), .q8(let weight, let scales, let biases, _):
            [weight, scales, biases]
        case .dense(let weight, _):
            [weight]
        }
    }

    init(
        _ library: ExactKernelLibrary, _ parameters: ExactParameters,
        _ weights: Metal4TalkerEngine.LinearWeights, rows: Int
    ) throws {
        let bits: Int
        let groupSize: Int
        switch weights.encoding {
        case .q4(_, _, _, let size): (bits, groupSize) = (4, size)
        case .q8(_, _, _, let size): (bits, groupSize) = (8, size)
        case .dense: (bits, groupSize) = (0, 0)
        }
        guard groupSize == ExactKernelRules.groupSize, !weights.hasAddBias || weights.addBiasIsBF16 else {
            throw Metal4Error.invalidInput("Exact kernels require projections in groups of 64 with BF16 biases.")
        }
        let (inputs, outputs) = (weights.inFeatures, weights.outFeatures)
        bias = weights.hasAddBias ? try ExactDispatch(
            library.pipeline("vocello_exact_add_bias"), [(2, try parameters.add(UInt32(outputs)))],
            threads: (rows * outputs, 1, 1), per: (256, 1, 1)
        ) : nil
        let suffix = "bfloat16_t_gs_64_b_\(bits)"
        var fixed = [(5, try parameters.add(Int32(inputs))), (6, try parameters.add(Int32(outputs)))]
        let choice = try library.rules.product(rows: rows, inputs: inputs, outputs: outputs)
        if choice != .vector { fixed.append((7, try parameters.add(Int32(rows)))) }

        switch choice {
        case .vector:
            product = try ExactDispatch(
                try library.pipeline("affine_qmv_fast_\(suffix)_batch_0"), fixed,
                groups: (rows, (outputs + 7) / 8, 1), per: (32, 2, 1)
            )
            (sum, partBytes) = (nil, 0)
        case .wide(let count):
            product = try ExactDispatch(
                try library.pipeline("affine_qmv_wide_\(suffix)_nv_\(count)_kl_8_batch_0"), fixed,
                groups: ((rows + count - 1) / count, (outputs + 7) / 8, 1), per: (32, 2, 1)
            )
            (sum, partBytes) = (nil, 0)
        case .steel:
            product = try ExactDispatch(
                try library.pipeline("affine_qmm_t_\(suffix)_alN_true_batch_0"), fixed,
                groups: (outputs / 32, (rows + 31) / 32, 1), per: (32, 2, 2)
            )
            (sum, partBytes) = (nil, 0)
        case .accelerated(let block):
            product = try ExactDispatch(
                try library.pipeline("affine_qmm_t_nax_\(suffix)_bm\(block)_bn64_bk64_wm2_wn2_alN_true_batch_0"), fixed,
                groups: ((outputs + 63) / 64, (rows + block - 1) / block, 1), per: (32, 2, 2)
            )
            (sum, partBytes) = (nil, 0)
        case .split(let count):
            let stride = rows * outputs
            fixed += [(8, try parameters.add(Int32(inputs / count))), (9, try parameters.add(Int32(stride)))]
            product = try ExactDispatch(
                try library.pipeline("affine_qmm_t_splitk_\(suffix)_alN_true"), fixed,
                groups: (outputs / 32, (rows + 31) / 32, count), per: (32, 2, 2)
            )
            // MLX sums fewer than 32 partitions with its small column kernel.
            guard count < 32 else {
                throw Metal4Error.invalidInput("Exact kernels do not support this many partitions.")
            }
            let state = try library.pipeline("col_reduce_small_1_reduce_sumbfloat16")
            let lanes = min(8, min(state.maxTotalThreadsPerThreadgroup / 32, count))
            sum = try ExactDispatch(
                state,
                [
                    (2, try parameters.add(UInt64(count))), (3, try parameters.add(Int64(stride))),
                    (4, try parameters.add(Int32(1))), (5, try parameters.add(Int64(stride))),
                    (6, try parameters.add(Int32(1))), (7, try parameters.add(Int32(count))),
                    (8, try parameters.add(Int64(stride))), (9, try parameters.add(Int32(1))),
                    (10, try parameters.add(UInt64(1))),
                ],
                groups: ((stride / 4 + 31) / 32, 1, 1), per: (32, lanes, 1)
            )
            partBytes = count * stride * 2
        }
    }
}

/// Prepares the layer kernels, with their fixed parameters in one shared buffer.
struct ExactLayerBuilder {
    let library: ExactKernelLibrary
    let parameters: ExactParameters
    let epsilon: Float

    func norm(rows: Int, width: Int) throws -> ExactDispatch {
        let threads = (width / 4 + 31) / 32 * 32
        return try ExactDispatch(
            try library.pipeline("rmsbfloat16"),
            [
                (3, try parameters.add(epsilon)), (4, try parameters.add(UInt32(width))),
                (5, try parameters.add(UInt32(1))),
            ],
            threads: (rows * threads, 1, 1), per: (threads, 1, 1)
        )
    }

    /// Heads, head width, rows reserved for each head, first row to write.
    func layout(_ heads: Int, _ dim: Int, stride: Int, first: Int) throws -> UInt64 {
        try parameters.add([UInt32(heads), UInt32(dim), UInt32(stride), UInt32(first)])
    }

    func elementwise(_ name: String, _ count: Int) throws -> ExactDispatch {
        try ExactDispatch(library.pipeline(name), threads: (count, 1, 1), per: (256, 1, 1))
    }

    /// MLX's fast rotary step, from [rows, heads, dim] to [heads, stride, dim]. The
    /// Talker does not use it: 3.2.1 rotated its rows with separate BF16 steps.
    ///
    /// MLX has another kernel for one row. It computes the same expressions, but it
    /// cannot write into a cache with room for more rows.
    func rotary(heads: Int, dim: Int, rows: Int, first: Int, stride: Int, base: Float) throws -> ExactDispatch {
        try ExactDispatch(
            library.pipeline("rope_bfloat16", [.flag(1, true), .flag(2, false), .flag(3, false)]),
            [
                (2, try parameters.add(Int32(first))), (3, try parameters.add(Float(1))),
                (4, try parameters.add([Int64(dim), Int64(heads * dim), 1])),
                (5, try parameters.add([Int64(stride * dim), Int64(dim), 1])),
                (6, try parameters.add(Int64(0))), (7, try parameters.add(Int32(heads))),
                (10, try parameters.add(log2(base))),
            ],
            threads: (dim / 2, rows, heads / 4), per: (dim / 2, rows, heads / 4)
        )
    }

    /// Attention for one to eight rows, and the step that restores row order.
    func vectorAttention(
        heads: Int, keyHeads: Int, dim: Int, rows: Int, keys: Int, capacity: Int, mask: (any MTLBuffer)?
    ) throws -> (product: ExactDispatch, join: ExactDispatch?) {
        let headStride = UInt64(capacity * dim), rowStride = UInt64(dim)
        var bound = [
            (4, try parameters.add(Int32(heads / keyHeads))), (5, try parameters.add(Int32(keys))),
            (6, try parameters.add(headStride)), (7, try parameters.add(rowStride)),
            (8, try parameters.add(headStride)), (9, try parameters.add(rowStride)),
            (10, try parameters.add(1 / Float(dim).squareRoot())),
        ]
        if let mask {
            bound += [
                (12, mask.gpuAddress), (13, try parameters.add(Int32(1))),
                (14, try parameters.add(Int32(rows))), (15, try parameters.add(Int32(0))),
            ]
        }
        let product = try ExactDispatch(
            library.pipeline("sdpa_vector_bfloat16_t_128_128", Self.vectorConstants(masked: mask != nil)),
            bound, groups: (heads, rows, 1), per: (1_024, 1, 1)
        )
        // One row is already in the layout that the next product reads.
        return (product, rows == 1 ? nil : try ExactDispatch(
            library.pipeline("vocello_exact_join_heads"), [(2, try layout(heads, dim, stride: rows, first: 0))],
            threads: (dim, rows, heads), per: (dim, 1, 1)
        ))
    }

    static func vectorConstants(masked: Bool) -> [ExactKernelLibrary.Constant] {
        [
            .flag(20, masked), .flag(21, false), .flag(22, false),
            .flag(23, false), .flag(24, masked), .flag(25, false),
        ]
    }

    /// 3.2.1 multiplied "is later" by -1e9 and cast it to BF16, so allowed
    /// positions hold negative zero.
    static func causalMask(_ runtime: Metal4Runtime, rows: Int) throws -> any MTLBuffer {
        let blocked = bfloat16(-1e9), allowed = bfloat16(-0.0)
        var values = [UInt16](repeating: allowed, count: rows * rows)
        for row in 0 ..< rows {
            for column in row + 1 ..< max(rows, row + 1) { values[row * rows + column] = blocked }
        }
        return try runtime.makeSharedBuffer(copying: values, label: "Exact.Mask")
    }

    /// The sum of two BF16 values, rounded once. FP32 is wide enough that rounding
    /// its sum to BF16 gives the same bits as a single BF16 addition.
    static func sum(_ a: UInt16, _ b: UInt16) -> UInt16 {
        bfloat16(Float(bitPattern: UInt32(a) << 16) + Float(bitPattern: UInt32(b) << 16))
    }

    /// Nearest BF16 value, ties to even.
    static func bfloat16(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        guard !value.isNaN else { return 0x7FC0 }
        let rest = bits & 0xFFFF
        let top = UInt16(bits >> 16)
        return rest > 0x8000 || (rest == 0x8000 && top & 1 == 1) ? top + 1 : top
    }
}
