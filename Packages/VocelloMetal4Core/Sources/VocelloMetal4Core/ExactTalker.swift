import Foundation
import Metal

/// The 28-layer Talker as shipped 3.2.1 computed it: BF16 activations and cache,
/// and the same product, attention and normalisation kernels in the same places.
///
/// Weights stay in the mapped model file that `Metal4TalkerEngine` validated, so
/// this path adds no weight memory. The steps between MLX's kernels are joined
/// into fewer dispatches that keep each BF16 rounding.
///
/// A pass over one row can be submitted before the pass that writes this row has
/// finished, so the GPU goes from one to the next without the CPU.
final class ExactTalker {
    struct Output {
        /// Final normalised state of the last row, in BF16.
        let hidden: [UInt16]
        /// Codec scores of the last row, in BF16.
        let logits: [UInt16]
    }

    static let cacheStep = 128
    /// The rows that one submission takes through all layers. A longer prompt gets several, each with a part of
    /// the layers, because the system stops GPU work that runs for many seconds, and an old GPU is slow.
    private static let rowsAtOnce = 128

    private let engine: Metal4TalkerEngine
    private let library: ExactKernelLibrary
    private let runtime: Metal4Runtime
    private let inverseFrequencies: any MTLBuffer
    private let cache: ExactKeyValueCache
    /// Orders the passes, which share the cache and the buffers for one row.
    private let chain: Metal4Runtime.Chain
    /// What every pass over one row shares.
    private let row: (step: StepPlan, work: Workspace)
    private let fixed: [any MTLBuffer]
    private let residency: any MTLResidencySet
    private(set) var offset = 0

    init(engine: Metal4TalkerEngine, library: ExactKernelLibrary, cacheStep: Int = ExactTalker.cacheStep) throws {
        try library.requireRuntime(of: engine)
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
        self.cache = ExactKeyValueCache(
            engine.runtime, layers: shape.numLayers, heads: shape.numKVHeads, rowBytes: shape.headDim * 2, step: cacheStep
        )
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
        let step = try StepPlan(engine, library, parameters, rows: 1)
        let work = try Workspace(runtime, shape, rows: 1, step: step)
        row = (step, work)
        fixed = work.buffers + [parameters.buffer, frequencies]
        chain = try runtime.makeChain("Exact.Talker")
        residency = try runtime.makeResidencySet(buffers: fixed, label: "Exact.Talker")
        runtime.attachResidencySet(residency)
    }

    deinit { runtime.detachResidencySet(residency) }

    /// Forgets every row. Passes that are still on the GPU keep the memory they use.
    func reset() {
        cache.reset()
        offset = 0
    }

    /// Waits for every submitted pass.
    func finish() throws {
        if let last = chain.last { try runtime.waitForSubmission(last) }
    }

    /// The same for cleanup, whatever their result.
    func settle() {
        if let last = chain.last { runtime.settle(last) }
    }

    /// Runs `rows` BF16 embeddings after everything already in the cache.
    func run(embeddings: [UInt16], rows: Int) throws -> Output {
        // A buffer that is read or filled stays in the surrounding pool.
        try autoreleasepool {
            let parameters = try ExactParameters(runtime), shape = engine.configuration
            let work = try submit(
                embeddings, rows: rows, parameters, temporaryBuffers: [parameters.buffer], retainedBuffers: []
            ) { _, _, _ in }.work
            try finish()
            return Output(
                hidden: work.norm.read(shape.hiddenSize, atByte: (rows - 1) * shape.hiddenSize * 2),
                logits: work.logits.read(shape.vocabSize, atByte: (rows - 1) * shape.vocabSize * 2)
            )
        }
    }

    /// Where a pass without embeddings reads its row, in BF16. The submission before it has
    /// to write the row there, after its own pass.
    var nextRow: UInt64 { row.work.state.gpuAddress }

    /// Submits a pass and does not wait for it.
    ///
    /// - Parameters:
    ///   - embeddings: BF16 rows, or nil for the one that the submission before this wrote.
    ///   - parameters: used by this pass alone until it has finished.
    ///   - progress: asked between the submissions of a long prompt whether to go on.
    ///   - then: encodes what follows the pass in the same submission, from the addresses of
    ///     the last row's final state and codec scores.
    func submit(
        _ embeddings: [UInt16]?, rows: Int, _ parameters: ExactParameters,
        retainedBuffers: [any MTLBuffer], progress: ExactProgress? = nil,
        then: (ExactPass, _ hidden: UInt64, _ logits: UInt64) -> Void
    ) throws -> Metal4Runtime.SubmissionTicket {
        try submit(
            embeddings, rows: rows, parameters, temporaryBuffers: [], retainedBuffers: retainedBuffers,
            progress: progress, then: then
        ).ticket
    }

    private func submit(
        _ embeddings: [UInt16]?, rows: Int, _ parameters: ExactParameters,
        temporaryBuffers: [any MTLBuffer], retainedBuffers: [any MTLBuffer], progress: ExactProgress? = nil,
        then: (ExactPass, _ hidden: UInt64, _ logits: UInt64) -> Void
    ) throws -> (ticket: Metal4Runtime.SubmissionTicket, work: Workspace) {
        let shape = engine.configuration, keys = offset + rows
        guard rows > 0, embeddings.map({ $0.count == rows * shape.hiddenSize }) ?? (rows == 1 && offset > 0) else {
            throw Metal4Error.shapeMismatch("Exact Talker embeddings do not match their row count.")
        }
        // 3.2.1 sends several rows only for the prompt, on an empty cache.
        guard rows == 1 || offset == 0 else {
            throw Metal4Error.invalidInput("Exact Talker runs one row at a time after the prompt.")
        }
        guard keys <= shape.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Exact Talker sequence is longer than the model allows.")
        }
        engine.wake()
        // The CPU is about to use memory of the passes before this one.
        if embeddings != nil || keys > cache.capacity { try finish() }
        try cache.reserve(keys, keeping: offset)
        let step = try rows == 1 ? row.step : StepPlan(engine, library, parameters, rows: rows)
        let plan = try Plan(self, step, parameters, rows: rows, keys: keys)
        let work = try rows == 1 ? row.work : Workspace(runtime, shape, rows: rows, step: step)
        if let embeddings { work.state.write(embeddings) }

        let layers = engine.talkerLayers.count, share = max(1, layers * Self.rowsAtOnce / max(rows, Self.rowsAtOnce))
        func submit(_ part: Range<Int>) throws -> Metal4Runtime.SubmissionTicket {
            try runtime.submitAsync(
                temporaryBuffers: temporaryBuffers + plan.buffers + (rows == 1 ? [] : work.buffers),
                retainedBuffers: retainedBuffers + fixed + [engine.mapped.buffer] + cache.keys + cache.values,
                chain: chain, phase: rows == 1 ? .decode : .prefill
            ) { encoder, table in
                let pass = ExactPass(encoder: encoder, table: table)
                encode(pass, plan: plan, work: work, layers: part)
                guard part.upperBound == layers else { return }
                then(
                    pass, work.norm.gpuAddress + UInt64((rows - 1) * shape.hiddenSize * 2),
                    work.logits.gpuAddress + UInt64((rows - 1) * shape.vocabSize * 2)
                )
            }
        }
        var first = 0
        while first + share < layers {
            _ = try submit(first ..< first + share)
            first += share
            if let progress { try progress.check() } else { try Task.checkCancellation() }
        }
        let ticket = try submit(first ..< layers)
        offset = keys
        return (ticket, work)
    }

    // MARK: - Encoding

    /// The first part of the layers begins with the rotary phase and the last one ends with the scores. Ends
    /// with a barrier.
    private func encode(_ pass: ExactPass, plan: Plan, work: Workspace, layers: Range<Int>) {
        let step = plan.step
        func barrier() { pass.barrier() }
        func run(_ dispatch: ExactDispatch, _ buffers: [any MTLBuffer]) { pass.run(dispatch, buffers.map(\.gpuAddress)) }
        func norm(
            _ dispatch: ExactDispatch, _ weights: Metal4TalkerEngine.NormWeights, _ x: any MTLBuffer, _ out: any MTLBuffer
        ) {
            pass.run(dispatch, [x.gpuAddress, weights.addr, out.gpuAddress])
        }
        func products(
            _ list: [(ExactLinear, Metal4TalkerEngine.LinearWeights, x: any MTLBuffer, out: any MTLBuffer, parts: (any MTLBuffer)?)]
        ) {
            pass.products(list.map { ($0.0, $0.1, x: $0.x.gpuAddress, out: $0.out.gpuAddress, parts: $0.parts?.gpuAddress) })
        }

        if layers.lowerBound == 0 { run(plan.rotaryTable, [inverseFrequencies, work.cosine, work.sine]) }
        for index in layers {
            let layer = engine.talkerLayers[index], keys = cache.keys[index], values = cache.values[index]
            norm(step.stateNorm, layer.inputNorm, work.state, work.norm)
            barrier()
            products([
                (step.query, layer.qProj, work.norm, work.query, work.partsA),
                (step.keyValue, layer.kProj, work.norm, work.key, work.partsB),
                (step.keyValue, layer.vProj, work.norm, work.value, work.partsC),
            ])
            norm(step.queryNorm, layer.qNorm, work.query, work.query)
            norm(step.keyNorm, layer.kNorm, work.key, work.key)
            run(plan.storeValues, [work.value, values])
            barrier()
            run(step.rotateQuery, [work.query, work.cosine, work.sine, work.turnedQuery])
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
            case .twoPass(let first, let second, let partial):
                run(first, [work.turnedQuery, keys, values] + partial)
                barrier()
                run(second, partial + [work.attended])
                barrier()
            }
            products([(step.output, layer.oProj, work.attended, work.projected, work.partsA)])
            run(step.add, [work.state, work.projected, work.state])
            barrier()
            norm(step.stateNorm, layer.postNorm, work.state, work.norm)
            barrier()
            products([
                (step.expand, layer.gateProj, work.norm, work.gate, work.partsA),
                (step.expand, layer.upProj, work.norm, work.up, work.partsB),
            ])
            run(step.activate, [work.gate, work.up, work.gate])
            barrier()
            products([(step.contract, layer.downProj, work.gate, work.projected, work.partsA)])
            run(step.add, [work.state, work.projected, work.state])
            barrier()
        }
        guard layers.upperBound == engine.talkerLayers.count else { return }
        norm(step.stateNorm, engine.talkerNorm, work.state, work.norm)
        barrier()
        products([(step.head, engine.codecHead, work.norm, work.logits, work.partsA)])
    }
}

// MARK: - Plan

extension ExactTalker {
    fileprivate enum AttentionPlan {
        case direct(ExactDispatch, join: ExactDispatch?)
        case twoPass(ExactDispatch, ExactDispatch, partial: [any MTLBuffer])
    }

    /// The dispatches that depend only on the number of rows. The layers differ only in
    /// their addresses.
    fileprivate struct StepPlan {
        let stateNorm, queryNorm, keyNorm, rotateQuery, add, activate: ExactDispatch
        let query, keyValue, output, expand, contract, head: ExactLinear

        init(
            _ engine: Metal4TalkerEngine, _ library: ExactKernelLibrary, _ parameters: ExactParameters, rows: Int
        ) throws {
            let shape = engine.configuration, (heads, dim) = (shape.numQHeads, shape.headDim)
            guard let layer = engine.talkerLayers.first else {
                throw Metal4Error.invalidInput("Exact Talker has no layers.")
            }
            let layers = ExactLayerBuilder(library: library, parameters: parameters, epsilon: shape.rmsNormEps)
            func linear(_ weights: Metal4TalkerEngine.LinearWeights) throws -> ExactLinear {
                try ExactLinear(library, parameters, weights, rows: rows)
            }
            stateNorm = try layers.norm(rows: rows, width: shape.hiddenSize)
            queryNorm = try layers.norm(rows: rows * heads, width: dim)
            keyNorm = try layers.norm(rows: rows * shape.numKVHeads, width: dim)
            rotateQuery = try ExactDispatch(
                library.pipeline("vocello_exact_rotate"), [(4, try layers.layout(heads, dim, stride: rows, first: 0))],
                threads: (dim, rows, heads), per: (dim, 1, 1)
            )
            add = try layers.elementwise("vocello_exact_add", rows * shape.hiddenSize)
            activate = try layers.elementwise("vocello_exact_swiglu", rows * shape.intermediateSize)
            query = try linear(layer.qProj)
            keyValue = try linear(layer.kProj)
            output = try linear(layer.oProj)
            expand = try linear(layer.gateProj)
            contract = try linear(layer.downProj)
            head = try linear(engine.codecHead)
        }
    }

    /// One pass: the shared dispatches and those that depend on its place in the cache.
    fileprivate struct Plan {
        let step: StepPlan
        let rotaryTable, rotateKey, storeValues: ExactDispatch
        let attention: AttentionPlan
        /// Buffers that no other pass uses.
        let buffers: [any MTLBuffer]

        init(_ talker: ExactTalker, _ step: StepPlan, _ parameters: ExactParameters, rows: Int, keys: Int) throws {
            let shape = talker.engine.configuration, library = talker.library, capacity = talker.cache.capacity
            let (heads, keyHeads, dim) = (shape.numQHeads, shape.numKVHeads, shape.headDim)
            let layers = ExactLayerBuilder(library: library, parameters: parameters, epsilon: shape.rmsNormEps)
            self.step = step
            rotaryTable = try ExactDispatch(
                library.pipeline("vocello_exact_rotary_table"),
                [(3, try parameters.add([UInt32(keys - rows), UInt32(dim / 2), ExactKernelRules.phaseFactorMask(rows: rows)]))],
                threads: (dim, rows, 1), per: (dim, 1, 1)
            )
            let cached = try layers.layout(keyHeads, dim, stride: capacity, first: keys - rows)
            rotateKey = try ExactDispatch(
                library.pipeline("vocello_exact_rotate"), [(4, cached)], threads: (dim, rows, keyHeads), per: (dim, 1, 1)
            )
            storeValues = try ExactDispatch(
                library.pipeline("vocello_exact_split_heads"), [(2, cached)],
                threads: (dim, rows, keyHeads), per: (dim, 1, 1)
            )

            var mask: (any MTLBuffer)?, partial: [any MTLBuffer] = []
            switch ExactKernelRules.attention(rows: rows, keys: keys, queryHeads: heads, keyHeads: keyHeads) {
            case .vector:
                mask = rows > 1 ? try ExactLayerBuilder.causalMask(talker.runtime, rows: rows) : nil
                let attention = try layers.vectorAttention(
                    heads: heads, keyHeads: keyHeads, dim: dim, rows: rows, keys: keys, capacity: capacity, mask: mask
                )
                self.attention = .direct(attention.product, join: attention.join)
            case .twoPass(let blocks):
                guard rows == 1 else {
                    throw Metal4Error.invalidInput("Exact Talker does not support this long prompt.")
                }
                let attention = try layers.twoPassAttention(
                    heads: heads, keyHeads: keyHeads, dim: dim, keys: keys, capacity: capacity, blocks: blocks
                )
                partial = try [("Values", dim * 2), ("Sums", 4), ("Maxima", 4)].map { label, bytes in
                    try talker.runtime.makeSharedBuffer(byteCount: heads * blocks * bytes, label: "Exact.Pass\(label)")
                }
                self.attention = .twoPass(attention.first, attention.second, partial: partial)
            case .accelerated:
                let attention = try layers.blockAttention(
                    heads: heads, keyHeads: keyHeads, dim: dim, rows: rows, keys: keys, capacity: capacity
                )
                self.attention = .direct(attention, join: nil)
            }
            buffers = partial + (mask.map { [$0] } ?? [])
        }
    }

    /// Working buffers for one number of rows, all BF16.
    fileprivate struct Workspace {
        let state, norm, cosine, sine, query, key, value, turnedQuery: any MTLBuffer
        let attended, projected, gate, up, logits: any MTLBuffer
        let partsA, partsB, partsC: (any MTLBuffer)?
        let buffers: [any MTLBuffer]

        init(
            _ runtime: Metal4Runtime, _ shape: Metal4TalkerEngine.Configuration, rows: Int, step: StepPlan
        ) throws {
            var all: [any MTLBuffer] = []
            func make(_ values: Int, _ label: String) throws -> any MTLBuffer {
                let buffer = try runtime.makeSharedBuffer(byteCount: values * 2, label: "Exact.\(label)")
                all.append(buffer)
                return buffer
            }
            func parts(_ linears: [ExactLinear], _ label: String) throws -> (any MTLBuffer)? {
                let bytes = linears.map(\.partBytes).max() ?? 0
                return bytes == 0 ? nil : try make(bytes / 2, label)
            }
            let hidden = rows * shape.hiddenSize
            let keyed = rows * shape.numKVHeads * shape.headDim
            state = try make(hidden, "State")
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
            partsA = try parts([step.query, step.output, step.expand, step.contract, step.head], "PartsA")
            partsB = try parts([step.keyValue, step.expand], "PartsB")
            partsC = try parts([step.keyValue], "PartsC")
            buffers = all
        }
    }
}
