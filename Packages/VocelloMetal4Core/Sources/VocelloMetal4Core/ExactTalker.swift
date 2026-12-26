import Foundation
import Metal

/// The 28-layer Talker as shipped 3.2.1 computed it: BF16 activations and cache,
/// and the same product, attention and normalisation kernels in the same places.
///
/// Weights stay in the mapped model file that `Metal4TalkerEngine` validated, so
/// this path adds no weight memory. The steps between MLX's kernels are joined
/// into fewer dispatches that keep each BF16 rounding.
///
/// Not a product path yet. The engine does not call it.
final class ExactTalker {
    struct Output {
        /// Final normalised state of the last row, in BF16.
        let hidden: [UInt16]
        /// Codec scores of the last row, in BF16.
        let logits: [UInt16]
    }

    static let cacheStep = 256

    private let cacheStep: Int
    private let engine: Metal4TalkerEngine
    private let library: ExactKernelLibrary
    private let runtime: Metal4Runtime
    private let inverseFrequencies: any MTLBuffer
    private var cache: Cache?
    private(set) var offset = 0

    /// BF16 keys and values for each layer, `[heads, capacity, headDim]`.
    private struct Cache {
        let capacity: Int
        let keys: [any MTLBuffer]
        let values: [any MTLBuffer]
        let residency: any MTLResidencySet
    }

    init(engine: Metal4TalkerEngine, library: ExactKernelLibrary, cacheStep: Int = ExactTalker.cacheStep) throws {
        let shape = engine.configuration
        guard shape.headDim == 128, shape.numQHeads * shape.headDim == shape.hiddenSize else {
            throw Metal4Error.invalidInput("Exact Talker supports the Qwen3-TTS 1.7B head layout only.")
        }
        // One plan serves every layer, so every layer must have the first one's format.
        guard let first = engine.talkerLayers.first, engine.talkerLayers.allSatisfy({ layer in
            layer.qProj.hasFormat(of: first.qProj) && layer.oProj.hasFormat(of: first.oProj)
                && layer.kProj.hasFormat(of: first.kProj) && layer.vProj.hasFormat(of: first.kProj)
                && layer.gateProj.hasFormat(of: first.gateProj) && layer.upProj.hasFormat(of: first.gateProj)
                && layer.downProj.hasFormat(of: first.downProj)
        }) else {
            throw Metal4Error.invalidInput("Exact Talker requires the same weight format in every layer.")
        }
        for layer in engine.talkerLayers {
            for norm in [layer.inputNorm, layer.qNorm, layer.kNorm, layer.postNorm] where !norm.isBF16 {
                throw Metal4Error.invalidInput("Exact Talker requires BF16 normalisation weights.")
            }
        }
        guard engine.talkerNorm.isBF16 else {
            throw Metal4Error.invalidInput("Exact Talker requires BF16 normalisation weights.")
        }
        self.engine = engine
        self.cacheStep = max(1, cacheStep)
        self.library = library
        self.runtime = engine.runtime

        let half = shape.headDim / 2
        let frequencies = try runtime.makeSharedBuffer(byteCount: half * 4, label: "Exact.InverseFrequencies")
        let parameters = try ExactParameters(runtime)
        let dispatch = try ExactDispatch(
            library.pipeline("vocello_exact_inverse_frequencies"),
            [(1, try parameters.add(shape.ropeTheta)), (2, try parameters.add(UInt32(half)))],
            threads: (half, 1, 1), per: (half, 1, 1)
        )
        try runtime.submitAndWait(temporaryBuffers: [frequencies, parameters.buffer]) { encoder, table in
            dispatch.encode(encoder, table, [frequencies.gpuAddress])
        }
        self.inverseFrequencies = frequencies
    }

    deinit { reset() }

    func reset() {
        if let cache { runtime.detachResidencySet(cache.residency) }
        cache = nil
        offset = 0
    }

    /// Runs `rows` BF16 embeddings after everything already in the cache.
    func run(embeddings: [UInt16], rows: Int) throws -> Output {
        let shape = engine.configuration
        guard rows > 0, embeddings.count == rows * shape.hiddenSize else {
            throw Metal4Error.shapeMismatch("Exact Talker embeddings do not match their row count.")
        }
        // 3.2.1 sends several rows only for the prompt, on an empty cache.
        guard rows == 1 || offset == 0 else {
            throw Metal4Error.invalidInput("Exact Talker runs one row at a time after the prompt.")
        }
        guard offset + rows <= shape.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Exact Talker sequence is longer than the model allows.")
        }
        engine.wake()
        let cache = try reserve(offset + rows)
        let plan = try Plan(self, rows: rows, keys: offset + rows, capacity: cache.capacity)
        let work = try Workspace(runtime, shape, rows: rows, plan: plan, embeddings: embeddings)

        try runtime.submitAndWait(
            temporaryBuffers: work.buffers + [plan.parameters.buffer, inverseFrequencies],
            retainedBuffers: [engine.mapped.buffer]
        ) { encoder, table in
            encode(encoder, table, plan: plan, work: work, cache: cache)
        }
        offset += rows
        return Output(
            hidden: Self.lastRow(of: work.norm, rows: rows, width: shape.hiddenSize),
            logits: Self.lastRow(of: work.logits, rows: rows, width: shape.vocabSize)
        )
    }

    // MARK: - Encoding

    private func encode(
        _ encoder: any MTL4ComputeCommandEncoder, _ table: any MTL4ArgumentTable,
        plan: Plan, work: Workspace, cache: Cache
    ) {
        func barrier() {
            encoder.barrier(
                afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device
            )
        }
        func run(_ dispatch: ExactDispatch, _ buffers: [any MTLBuffer]) {
            dispatch.encode(encoder, table, buffers.map(\.gpuAddress))
        }
        func norm(_ dispatch: ExactDispatch, _ weights: Metal4TalkerEngine.NormWeights, _ x: any MTLBuffer, _ out: any MTLBuffer) {
            dispatch.encode(encoder, table, [x.gpuAddress, weights.addr, out.gpuAddress])
        }
        /// Independent products together, then the partition sums they need.
        func products(_ list: [(Linear, Metal4TalkerEngine.LinearWeights, x: any MTLBuffer, out: any MTLBuffer, parts: (any MTLBuffer)?)]) {
            for (linear, weights, x, out, parts) in list {
                let target = linear.sum == nil ? out : parts ?? out
                linear.product.encode(encoder, table, Linear.addresses(weights) + [x.gpuAddress, target.gpuAddress])
            }
            barrier()
            let sums = list.filter { $0.0.sum != nil }
            for (linear, _, _, out, parts) in sums {
                if let sum = linear.sum, let parts { run(sum, [parts, out]) }
            }
            if !sums.isEmpty { barrier() }
        }

        run(plan.rotaryTable, [inverseFrequencies, work.cosine, work.sine])
        for (index, layer) in engine.talkerLayers.enumerated() {
            let keys = cache.keys[index], values = cache.values[index]
            norm(plan.stateNorm, layer.inputNorm, work.state, work.norm)
            barrier()
            products([
                (plan.query, layer.qProj, work.norm, work.query, work.partsA),
                (plan.keyValue, layer.kProj, work.norm, work.key, work.partsB),
                (plan.keyValue, layer.vProj, work.norm, work.value, work.partsC),
            ])
            norm(plan.queryNorm, layer.qNorm, work.query, work.query)
            norm(plan.keyNorm, layer.kNorm, work.key, work.key)
            run(plan.storeValues, [work.value, values])
            barrier()
            run(plan.rotateQuery, [work.query, work.cosine, work.sine, work.turnedQuery])
            run(plan.rotateKey, [work.key, work.cosine, work.sine, keys])
            barrier()
            switch plan.attention {
            case .direct(let attention, let join):
                let out = join == nil ? work.attended : work.query
                run(attention, [work.turnedQuery, keys, values, out])
                barrier()
                if let join {
                    run(join, [work.query, work.attended])
                    barrier()
                }
            case .twoPass(let first, let second):
                run(first, [work.turnedQuery, keys, values] + work.passes)
                barrier()
                run(second, work.passes + [work.attended])
                barrier()
            }
            products([(plan.output, layer.oProj, work.attended, work.projected, work.partsA)])
            run(plan.add, [work.state, work.projected, work.state])
            barrier()
            norm(plan.stateNorm, layer.postNorm, work.state, work.norm)
            barrier()
            products([
                (plan.expand, layer.gateProj, work.norm, work.gate, work.partsA),
                (plan.expand, layer.upProj, work.norm, work.up, work.partsB),
            ])
            run(plan.activate, [work.gate, work.up, work.gate])
            barrier()
            products([(plan.contract, layer.downProj, work.gate, work.projected, work.partsA)])
            run(plan.add, [work.state, work.projected, work.state])
            barrier()
        }
        norm(plan.stateNorm, engine.talkerNorm, work.state, work.norm)
        barrier()
        products([(plan.head, engine.codecHead, work.norm, work.logits, work.partsA)])
    }

    // MARK: - Cache

    private func reserve(_ rows: Int) throws -> Cache {
        if let cache, cache.capacity >= rows { return cache }
        let shape = engine.configuration
        let capacity = (rows + cacheStep - 1) / cacheStep * cacheStep
        let rowBytes = shape.headDim * 2
        func make(_ old: [any MTLBuffer]?, _ label: String) throws -> [any MTLBuffer] {
            try (0 ..< shape.numLayers).map { layer in
                let buffer = try runtime.makeSharedBuffer(
                    byteCount: shape.numKVHeads * capacity * rowBytes, label: label
                )
                if let old, let previous = cache {
                    for head in 0 ..< shape.numKVHeads {
                        _ = unsafe memcpy(
                            buffer.contents().advanced(by: head * capacity * rowBytes),
                            old[layer].contents().advanced(by: head * previous.capacity * rowBytes),
                            offset * rowBytes
                        )
                    }
                }
                return buffer
            }
        }
        let keys = try make(cache?.keys, "Exact.Keys")
        let values = try make(cache?.values, "Exact.Values")
        let residency = try runtime.makeResidencySet(buffers: keys + values, label: "Exact.Cache")
        if let cache { runtime.detachResidencySet(cache.residency) }
        runtime.attachResidencySet(residency)
        let grown = Cache(capacity: capacity, keys: keys, values: values, residency: residency)
        cache = grown
        return grown
    }

    private static func lastRow(of buffer: any MTLBuffer, rows: Int, width: Int) -> [UInt16] {
        unsafe [UInt16](unsafeUninitializedCapacity: width) { target, count in
            if let address = target.baseAddress {
                _ = unsafe memcpy(address, buffer.contents().advanced(by: (rows - 1) * width * 2), width * 2)
            }
            count = width
        }
    }
}

// MARK: - Plan

private extension Metal4TalkerEngine.LinearWeights {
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

extension ExactTalker {
    /// A quantized product and, when the input is split, the sum of its parts.
    struct Linear {
        let product: ExactDispatch
        let sum: ExactDispatch?
        let partBytes: Int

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
            guard groupSize == ExactKernelRules.groupSize, !weights.hasAddBias else {
                throw Metal4Error.invalidInput("Exact Talker requires bias-free projections in groups of 64.")
            }
            let (inputs, outputs) = (weights.inFeatures, weights.outFeatures)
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
                    throw Metal4Error.invalidInput("Exact Talker does not support this many partitions.")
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

    enum AttentionPlan {
        case direct(ExactDispatch, join: ExactDispatch?)
        case twoPass(ExactDispatch, ExactDispatch)
    }

    /// Every dispatch of one pass. The layers differ only in their addresses.
    fileprivate struct Plan {
        let parameters: ExactParameters
        let rotaryTable, stateNorm, queryNorm, keyNorm: ExactDispatch
        let rotateQuery, rotateKey, storeValues, add, activate: ExactDispatch
        let query, keyValue, output, expand, contract, head: Linear
        let attention: AttentionPlan
        let mask: (any MTLBuffer)?
        let passBlocks: Int

        init(_ talker: ExactTalker, rows: Int, keys: Int, capacity: Int) throws {
            let shape = talker.engine.configuration
            let library = talker.library
            guard let layer = talker.engine.talkerLayers.first else {
                throw Metal4Error.invalidInput("Exact Talker has no layers.")
            }
            let fixed = try ExactParameters(talker.runtime)
            parameters = fixed
            let (heads, keyHeads, dim) = (shape.numQHeads, shape.numKVHeads, shape.headDim)

            func rms(rows: Int, width: Int) throws -> ExactDispatch {
                let threads = (width / 4 + 31) / 32 * 32
                return try ExactDispatch(
                    try library.pipeline("rmsbfloat16"),
                    [
                        (3, try fixed.add(shape.rmsNormEps)), (4, try fixed.add(UInt32(width))),
                        (5, try fixed.add(UInt32(1))),
                    ],
                    threads: (rows * threads, 1, 1), per: (threads, 1, 1)
                )
            }
            /// Heads, head width, rows reserved for each head, first row to write.
            func layout(_ heads: Int, _ stride: Int, _ first: Int) throws -> UInt64 {
                try fixed.add([UInt32(heads), UInt32(dim), UInt32(stride), UInt32(first)])
            }
            func elementwise(_ name: String, _ count: Int) throws -> ExactDispatch {
                try ExactDispatch(library.pipeline(name), threads: (count, 1, 1), per: (256, 1, 1))
            }

            rotaryTable = try ExactDispatch(
                library.pipeline("vocello_exact_rotary_table"),
                [(3, try fixed.add([UInt32(keys - rows), UInt32(dim / 2), library.rules.phaseFactorMask(rows: rows)]))],
                threads: (dim, rows, 1), per: (dim, 1, 1)
            )
            stateNorm = try rms(rows: rows, width: shape.hiddenSize)
            queryNorm = try rms(rows: rows * heads, width: dim)
            keyNorm = try rms(rows: rows * keyHeads, width: dim)
            let rotate = try library.pipeline("vocello_exact_rotate")
            rotateQuery = try ExactDispatch(
                rotate, [(4, try layout(heads, rows, 0))], threads: (dim, rows, heads), per: (dim, 1, 1)
            )
            let cached = try layout(keyHeads, capacity, keys - rows)
            rotateKey = try ExactDispatch(rotate, [(4, cached)], threads: (dim, rows, keyHeads), per: (dim, 1, 1))
            storeValues = try ExactDispatch(
                library.pipeline("vocello_exact_split_heads"), [(2, cached)],
                threads: (dim, rows, keyHeads), per: (dim, 1, 1)
            )
            add = try elementwise("vocello_exact_add", rows * shape.hiddenSize)
            activate = try elementwise("vocello_exact_swiglu", rows * shape.intermediateSize)
            query = try Linear(library, fixed, layer.qProj, rows: rows)
            keyValue = try Linear(library, fixed, layer.kProj, rows: rows)
            output = try Linear(library, fixed, layer.oProj, rows: rows)
            expand = try Linear(library, fixed, layer.gateProj, rows: rows)
            contract = try Linear(library, fixed, layer.downProj, rows: rows)
            head = try Linear(library, fixed, talker.engine.codecHead, rows: rows)

            let mask = rows > 1 ? try Self.causalMask(talker.runtime, rows: rows) : nil
            self.mask = mask
            let choice = library.rules.attention(rows: rows, keys: keys, queryHeads: heads, keyHeads: keyHeads)
            let scale = 1 / Float(dim).squareRoot()
            let group = Int32(heads / keyHeads)
            let headStride = UInt64(capacity * dim), rowStride = UInt64(dim)
            switch choice {
            case .vector:
                var bound = [
                    (4, try fixed.add(group)), (5, try fixed.add(Int32(keys))),
                    (6, try fixed.add(headStride)), (7, try fixed.add(rowStride)),
                    (8, try fixed.add(headStride)), (9, try fixed.add(rowStride)), (10, try fixed.add(scale)),
                ]
                if let mask {
                    bound += [
                        (12, mask.gpuAddress), (13, try fixed.add(Int32(1))),
                        (14, try fixed.add(Int32(rows))), (15, try fixed.add(Int32(0))),
                    ]
                }
                let attention = try ExactDispatch(
                    library.pipeline("sdpa_vector_bfloat16_t_128_128", Self.vectorConstants(masked: mask != nil)),
                    bound, groups: (heads, rows, 1), per: (1_024, 1, 1)
                )
                // One row is already in the layout that the next product reads.
                self.attention = .direct(attention, join: rows == 1 ? nil : try ExactDispatch(
                    library.pipeline("vocello_exact_join_heads"), [(2, try layout(heads, rows, 0))],
                    threads: (dim, rows, heads), per: (dim, 1, 1)
                ))
                passBlocks = 0
            case .twoPass(let blocks):
                // MLX has another first pass for eight query heads per key head.
                guard rows == 1, heads != 8 * keyHeads else {
                    throw Metal4Error.invalidInput("Exact Talker does not support this long prompt.")
                }
                let first = try ExactDispatch(
                    library.pipeline(
                        "sdpa_vector_2pass_1_bfloat16_t_128_128",
                        Self.vectorConstants(masked: false) + [.integer(26, Int32(blocks))]
                    ),
                    [
                        (7, try fixed.add(Int32(keys))), (8, try fixed.add(headStride)),
                        (9, try fixed.add(rowStride)), (10, try fixed.add(headStride)),
                        (11, try fixed.add(rowStride)), (12, try fixed.add(scale)),
                    ],
                    groups: (keyHeads, 1, blocks), per: (32, heads / keyHeads, 1)
                )
                let second = try ExactDispatch(
                    library.pipeline("sdpa_vector_2pass_2_bfloat16_t_128"),
                    [(4, try fixed.add(Int32(blocks)))], groups: (heads, 1, 1), per: (1_024, 1, 1)
                )
                self.attention = .twoPass(first, second)
                passBlocks = blocks
            case .accelerated, .steel:
                guard let mask else {
                    throw Metal4Error.invalidInput("Exact Talker prompt attention requires its mask.")
                }
                let (queryBlock, keyBlock) = choice == .accelerated ? (64, 32) : (32, 16)
                let shapeInfo: [Int32] = [
                    1, Int32(heads), Int32(dim), Int32(rows), Int32(keys), group, Int32(bitPattern: scale.bitPattern),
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
                let words = shapeInfo + strides.flatMap {
                    [Int32(truncatingIfNeeded: $0), Int32(truncatingIfNeeded: $0 >> 32)]
                }
                let attention = try ExactDispatch(
                    library.pipeline(
                        "steel_attention_bfloat16_bq\(queryBlock)_bk\(keyBlock)_bd128_wm4_wn1_maskbfloat16",
                        [
                            .flag(200, rows.isMultiple(of: queryBlock)), .flag(201, keys.isMultiple(of: keyBlock)),
                            .flag(300, true), .flag(301, false), .flag(302, false),
                        ]
                    ),
                    [(4, try fixed.add(words)), (5, try fixed.add([Int64(0), 0, Int64(rows)])), (6, mask.gpuAddress)],
                    groups: ((rows + queryBlock - 1) / queryBlock, heads, 1), per: (32, 4, 1)
                )
                self.attention = .direct(attention, join: nil)
                passBlocks = 0
            }
        }

        private static func vectorConstants(masked: Bool) -> [ExactKernelLibrary.Constant] {
            [
                .flag(20, masked), .flag(21, false), .flag(22, false),
                .flag(23, false), .flag(24, masked), .flag(25, false),
            ]
        }

        /// 3.2.1 multiplied "is later" by -1e9 and cast it to BF16, so allowed
        /// positions hold negative zero.
        private static func causalMask(_ runtime: Metal4Runtime, rows: Int) throws -> any MTLBuffer {
            let blocked = ExactTalker.bfloat16(-1e9), allowed = ExactTalker.bfloat16(-0.0)
            var values = [UInt16](repeating: allowed, count: rows * rows)
            for row in 0 ..< rows {
                for column in row + 1 ..< max(rows, row + 1) { values[row * rows + column] = blocked }
            }
            return try runtime.makeSharedBuffer(copying: values, label: "Exact.Mask")
        }
    }

    /// Nearest BF16 value, ties to even.
    static func bfloat16(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        guard !value.isNaN else { return 0x7FC0 }
        let rest = bits & 0xFFFF
        let top = UInt16(bits >> 16)
        return rest > 0x8000 || (rest == 0x8000 && top & 1 == 1) ? top + 1 : top
    }

    /// Working buffers of one pass, all BF16.
    fileprivate struct Workspace {
        let state, norm, cosine, sine, query, key, value, turnedQuery: any MTLBuffer
        let attended, projected, gate, up, logits: any MTLBuffer
        let partsA, partsB, partsC: (any MTLBuffer)?
        let passes: [any MTLBuffer]
        let buffers: [any MTLBuffer]

        init(
            _ runtime: Metal4Runtime, _ shape: Metal4TalkerEngine.Configuration,
            rows: Int, plan: Plan, embeddings: [UInt16]
        ) throws {
            var all: [any MTLBuffer] = []
            func make(_ values: Int, _ label: String, width: Int = 2) throws -> any MTLBuffer {
                let buffer = try runtime.makeSharedBuffer(byteCount: values * width, label: "Exact.\(label)")
                all.append(buffer)
                return buffer
            }
            func parts(_ bytes: Int, _ label: String) throws -> (any MTLBuffer)? {
                bytes == 0 ? nil : try make(bytes / 2, label)
            }
            let state = try runtime.makeSharedBuffer(copying: embeddings, label: "Exact.State")
            all.append(state)
            self.state = state
            let hidden = rows * shape.hiddenSize
            let keyed = rows * shape.numKVHeads * shape.headDim
            norm = try make(hidden, "Norm")
            cosine = try make(rows * shape.headDim, "Cosine")
            sine = try make(rows * shape.headDim, "Sine")
            query = try make(hidden, "Query")
            key = try make(keyed, "Key")
            value = try make(keyed, "Value")
            turnedQuery = try make(hidden, "TurnedQuery")
            attended = try make(hidden, "Attended")
            projected = try make(hidden, "Projected")
            gate = try make(rows * shape.intermediateSize, "Gate")
            up = try make(rows * shape.intermediateSize, "Up")
            logits = try make(rows * shape.vocabSize, "Logits")
            partsA = try parts(
                [plan.query, plan.output, plan.expand, plan.contract, plan.head].map(\.partBytes).max() ?? 0, "PartsA"
            )
            partsB = try parts(max(plan.keyValue.partBytes, plan.expand.partBytes), "PartsB")
            partsC = try parts(plan.keyValue.partBytes, "PartsC")
            if plan.passBlocks > 0 {
                let entries = shape.numQHeads * plan.passBlocks
                passes = [
                    try make(entries * shape.headDim, "PassValues"),
                    try make(entries, "PassSums", width: 4), try make(entries, "PassMaxima", width: 4),
                ]
            } else {
                passes = []
            }
            if let mask = plan.mask { all.append(mask) }
            buffers = all
        }
    }
}
