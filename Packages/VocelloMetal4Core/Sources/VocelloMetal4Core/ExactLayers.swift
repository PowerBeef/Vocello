import Foundation
import Metal

// Pieces that the exact Talker, predictor and speech decoder share.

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
        let choice = try ExactKernelRules.product(rows: rows, inputs: inputs, outputs: outputs)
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
        case .accelerated where !library.usesAccelerators:
            product = try ExactDispatch(
                try library.pipeline("vocello_exact_quantized_product_\(bits)", threads: nil), fixed,
                groups: (outputs / 32, (rows + 63) / 64, 1), per: (128, 1, 1)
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
            sum = try ExactDispatch.columnSums(library, parameters, "bfloat16", rows: count, width: stride)
            partBytes = count * stride * 2
        }
    }
}

extension ExactDispatch {
    /// The sum of each column of `[rows, width]`, bound as input and output.
    static func columnSums(
        _ library: ExactKernelLibrary, _ parameters: ExactParameters, _ scalar: String, rows: Int, width: Int
    ) throws -> ExactDispatch {
        // MLX sums fewer than 32 rows with its small column kernel.
        guard rows < 32 else {
            throw Metal4Error.invalidInput("Exact kernels do not support a column sum over this many rows.")
        }
        // The threads that share a column decide which rows are added first.
        let lanes = min(8, rows)
        return try ExactDispatch(
            library.pipeline("col_reduce_small_1_reduce_sum\(scalar)"),
            [
                (2, try parameters.add(UInt64(rows))), (3, try parameters.add(Int64(width))),
                (4, try parameters.add(Int32(1))), (5, try parameters.add(Int64(width))),
                (6, try parameters.add(Int32(1))), (7, try parameters.add(Int32(rows))),
                (8, try parameters.add(Int64(width))), (9, try parameters.add(Int32(1))),
                (10, try parameters.add(UInt64(1))),
            ],
            groups: (((width + 3) / 4 + 31) / 32, 1, 1), per: (32, lanes, 1)
        )
    }
}

/// The number format of a path, with its names in MLX's and Vocello's kernels.
enum ExactScalar {
    case bfloat16, float32

    var blockName: String { self == .bfloat16 ? "bfloat16" : "float32" }
    var vectorName: String { self == .bfloat16 ? "bfloat16_t" : "float" }
    var suffix: String { self == .bfloat16 ? "" : "_float" }
}

/// Keys and values of every layer, `[heads, capacity, dim]`. They grow by whole
/// steps, as MLX's own cache does.
final class ExactKeyValueCache {
    private(set) var capacity = 0
    private(set) var keys: [any MTLBuffer] = []
    private(set) var values: [any MTLBuffer] = []
    private var residency: (any MTLResidencySet)?
    private let runtime: Metal4Runtime
    private let (layers, heads, rowBytes, step): (Int, Int, Int, Int)

    init(_ runtime: Metal4Runtime, layers: Int, heads: Int, rowBytes: Int, step: Int) {
        self.runtime = runtime
        (self.layers, self.heads, self.rowBytes, self.step) = (layers, heads, rowBytes, max(1, step))
    }

    deinit { reset() }

    func reset() {
        if let residency { runtime.detachResidencySet(residency) }
        (residency, keys, values, capacity) = (nil, [], [], 0)
    }

    /// Makes room for `rows` in all, and keeps the first `used`. The GPU must have finished with
    /// this cache, but other work can be running.
    ///
    /// Each buffer gives its old memory back before the next one grows, so the old and the new
    /// cache are never there together. After an error the cache is empty and keeps nothing.
    func reserve(_ rows: Int, keeping used: Int) throws {
        guard rows > capacity else { return }
        guard used <= capacity else {
            throw Metal4Error.invalidInput("The exact cache lost its rows in an error.")
        }
        if used == 0 { reset() }
        let room = (rows + step - 1) / step * step
        do {
            // The set stays the same, because one that is detached beside other work keeps its buffers
            // until that work ends.
            let set = try residency ?? runtime.makeResidencySet(buffers: [], label: "Exact.Cache")
            runtime.attachResidencySet(set)
            residency = set
            try grow(&keys, "Exact.Keys", in: set, to: room, keeping: used)
            try grow(&values, "Exact.Values", in: set, to: room, keeping: used)
            capacity = room
        } catch {
            reset()
            throw error
        }
    }

    private func grow(
        _ buffers: inout [any MTLBuffer], _ label: String, in set: any MTLResidencySet, to room: Int, keeping used: Int
    ) throws {
        for layer in 0 ..< layers {
            // A buffer whose contents are touched stays in the surrounding pool.
            try autoreleasepool {
                let buffer = try runtime.makeSharedBuffer(byteCount: heads * room * rowBytes, label: label)
                set.addAllocation(buffer)
                if used == 0 {
                    buffers.append(buffer)
                } else {
                    for head in 0 ..< heads {
                        _ = unsafe memcpy(
                            buffer.contents().advanced(by: head * room * rowBytes),
                            buffers[layer].contents().advanced(by: head * capacity * rowBytes),
                            used * rowBytes
                        )
                    }
                    set.removeAllocation(buffers[layer])
                    buffers[layer] = buffer
                }
                // Until then the set holds the old buffer.
                set.commit()
            }
        }
    }

    /// The size of what `copy` writes.
    func byteCount(rows: Int) -> Int { 2 * layers * heads * rows * rowBytes }

    /// Copies the first `rows` of every head to the start of `target`, without the room after them.
    func copy(rows: Int, to target: any MTLBuffer) {
        precondition(
            (1 ... max(1, capacity)).contains(rows) && !keys.isEmpty && target.length >= byteCount(rows: rows),
            "The cache does not hold these rows, or they do not fit"
        )
        move(rows: rows, target, saving: true)
    }

    /// Starts again with the rows that `copy` wrote.
    func restore(rows: Int, from source: any MTLBuffer) throws {
        reset()
        guard source.length >= byteCount(rows: rows) else {
            throw Metal4Error.shapeMismatch("Saved keys and values do not match their row count.")
        }
        try reserve(rows, keeping: 0)
        move(rows: rows, source, saving: false)
    }

    private func move(rows: Int, _ saved: any MTLBuffer, saving: Bool) {
        let part = rows * rowBytes
        for (index, buffer) in (keys + values).enumerated() {
            for head in 0 ..< heads {
                let place = unsafe saved.contents().advanced(by: (index * heads + head) * part)
                let row = unsafe buffer.contents().advanced(by: head * capacity * rowBytes)
                _ = unsafe saving ? memcpy(place, row, part) : memcpy(row, place, part)
            }
        }
    }
}

/// Prepares the layer kernels, with their fixed parameters in one shared buffer.
struct ExactLayerBuilder {
    let library: ExactKernelLibrary
    let parameters: ExactParameters
    let epsilon: Float
    var scalar = ExactScalar.bfloat16

    /// The norms and the rotary step divide by this size in strict math. MLX's fast math gives the same result only
    /// where the quotient is exact.
    func requireExactQuotient(_ size: Int) throws {
        guard size > 0, size & (size - 1) == 0 else {
            throw Metal4Error.invalidInput("Exact kernels need a power of two instead of \(size).")
        }
    }

    func norm(rows: Int, width: Int) throws -> ExactDispatch {
        try requireExactQuotient(width)
        let threads = (width / 4 + 31) / 32 * 32
        return try ExactDispatch(
            try library.pipeline("rmsbfloat16", threads: 1_024),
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
    /// Talker does not use it: 3.2.1 rotated its rows with separate BF16 steps. It turns
    /// the two halves of a row against each other, or pairs of neighbours.
    ///
    /// MLX has another kernel for one row. It computes the same expressions, but it
    /// cannot write into a cache with room for more rows.
    func rotary(
        heads: Int, dim: Int, rows: Int, first: Int, stride: Int, base: Float, pairs: Bool = false
    ) throws -> ExactDispatch {
        try requireExactQuotient(dim / 2)
        let per = (dim / 2, min(rows, 16), heads / 4)
        return try ExactDispatch(
            library.pipeline("rope_\(scalar.blockName)", [.flag(2, pairs), .flag(3, false)], threads: 1_024),
            [
                (2, try parameters.add(Int32(first))), (3, try parameters.add(Float(1))),
                (4, try parameters.add([Int64(dim), Int64(heads * dim), 1])),
                (5, try parameters.add([Int64(stride * dim), Int64(dim), 1])),
                (6, try parameters.add(Int64(0))), (7, try parameters.add(Int32(heads))),
                (10, try parameters.add(log2(base))),
            ],
            threads: (dim / 2, rows, heads / 4), per: per
        )
    }

    /// Attention for one to eight rows, and the step that restores row order. A `causal` row sees
    /// itself and the rows before it, without a mask.
    func vectorAttention(
        heads: Int, keyHeads: Int, dim: Int, rows: Int, keys: Int, capacity: Int, mask: (any MTLBuffer)?,
        causal: Bool = false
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
                (14, try parameters.add(Int32(keys))), (15, try parameters.add(Int32(0))),
            ]
        }
        let product = try ExactDispatch(
            library.pipeline(
                "sdpa_vector_\(scalar.vectorName)_\(dim)_\(dim)",
                Self.vectorConstants(masked: mask != nil, causal: causal && rows > 1), threads: 1_024
            ),
            bound, groups: (heads, rows, 1), per: (1_024, 1, 1)
        )
        return (product, try joinHeads(heads: heads, dim: dim, rows: rows))
    }

    /// The attention of one row in two passes, for many keys. The first pass leaves a partial
    /// result of `dim` values, a sum and a maximum for each block of every head.
    func twoPassAttention(
        heads: Int, keyHeads: Int, dim: Int, keys: Int, capacity: Int, blocks: Int
    ) throws -> (first: ExactDispatch, second: ExactDispatch) {
        // MLX has another first pass for eight query heads per key head.
        guard heads != 8 * keyHeads else {
            throw Metal4Error.invalidInput("Exact attention does not support this many keys.")
        }
        let headStride = UInt64(capacity * dim), rowStride = UInt64(dim)
        let first = try ExactDispatch(
            library.pipeline(
                "sdpa_vector_2pass_1_\(scalar.vectorName)_\(dim)_\(dim)",
                Self.vectorConstants(masked: false) + [.integer(26, Int32(blocks))]
            ),
            [
                (7, try parameters.add(Int32(keys))), (8, try parameters.add(headStride)),
                (9, try parameters.add(rowStride)), (10, try parameters.add(headStride)),
                (11, try parameters.add(rowStride)), (12, try parameters.add(1 / Float(dim).squareRoot())),
            ],
            groups: (keyHeads, 1, blocks), per: (32, heads / keyHeads, 1)
        )
        let second = try ExactDispatch(
            library.pipeline("sdpa_vector_2pass_2_\(scalar.vectorName)_\(dim)", threads: 1_024),
            [(4, try parameters.add(Int32(blocks)))], groups: (heads, 1, 1), per: (1_024, 1, 1)
        )
        return (first, second)
    }

    /// One row is already in the layout that the next product reads.
    private func joinHeads(heads: Int, dim: Int, rows: Int) throws -> ExactDispatch? {
        rows == 1 ? nil : try ExactDispatch(
            library.pipeline("vocello_exact_join_heads\(scalar.suffix)"), [(2, try layout(heads, dim, stride: rows, first: 0))],
            threads: (dim, rows, heads), per: (dim, 1, 1)
        )
    }

    /// Attention for more rows, which it writes as `[rows, heads, dim]`. A row sees itself and the
    /// rows before it. 3.2.1 had a mask for that in the Talker and the speech decoder, which gives
    /// the same values.
    func blockAttention(
        heads: Int, keyHeads: Int, dim: Int, rows: Int, keys: Int, capacity: Int
    ) throws -> ExactDispatch {
        let (queryBlock, keyBlock) = (64, 32)
        let shape: [Int32] = [
            1, Int32(heads), Int32(dim), Int32(rows), Int32(keys), Int32(heads / keyHeads),
            Int32(bitPattern: (1 / Float(dim).squareRoot()).bitPattern),
            Int32((rows + queryBlock - 1) / queryBlock), Int32((keys + keyBlock - 1) / keyBlock),
            Int32(rows / queryBlock), Int32(keys / keyBlock),
            Int32(rows % queryBlock), Int32(keys % keyBlock), Int32(keys - rows),
        ]
        let strides: [Int64] = [
            Int64(heads * rows * dim), Int64(rows * dim), Int64(dim),
            Int64(keyHeads * capacity * dim), Int64(capacity * dim), Int64(dim),
            Int64(keyHeads * capacity * dim), Int64(capacity * dim), Int64(dim),
            Int64(rows * heads * dim), Int64(dim), Int64(heads * dim),
        ]
        let words = shape + strides.flatMap { [Int32(truncatingIfNeeded: $0), Int32(truncatingIfNeeded: $0 >> 32)] }
        let name = scalar.blockName, bound = [(4, try parameters.add(words))]
        guard library.usesAccelerators else {
            return try ExactDispatch(
                library.pipeline("vocello_exact_attention_\(name)", threads: nil), bound,
                groups: ((rows + 3) / 4, heads, 1), per: (32, 1, 1)
            )
        }
        return try ExactDispatch(
            library.pipeline(
                "steel_attention_\(name)_bq\(queryBlock)_bk\(keyBlock)_bd\(dim)_wm4_wn1_mask\(name)",
                [
                    .flag(200, rows.isMultiple(of: queryBlock)), .flag(201, keys.isMultiple(of: keyBlock)),
                    .flag(300, false), .flag(301, true), .flag(302, false),
                ],
                threads: nil
            ),
            bound, groups: ((rows + queryBlock - 1) / queryBlock, heads, 1), per: (32, 4, 1)
        )
    }

    static func vectorConstants(masked: Bool, causal: Bool = false) -> [ExactKernelLibrary.Constant] {
        [
            .flag(20, masked), .flag(21, false), .flag(22, causal),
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
