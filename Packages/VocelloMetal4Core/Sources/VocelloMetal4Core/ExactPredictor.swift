import Foundation
import Metal

/// The code predictor as shipped 3.2.1 computed it. For each frame it draws the
/// codes after the first and adds up the frame's code embeddings.
///
/// Every pass of a frame is encoded in one submission, and the GPU picks each code.
/// Weights stay in the mapped model file, as for `ExactTalker`.
///
/// Not a product path yet. The engine does not call it.
final class ExactPredictor {
    struct Output {
        /// Codes 1 and up of the frame.
        let codes: [UInt32]
        /// Sum of all the frame's code embeddings, in BF16.
        let embedding: [UInt16]
    }

    let passes: Int
    private let engine: Metal4TalkerEngine
    private let runtime: Metal4Runtime
    private let sampler: ExactSampler
    private let plans: [Plan]
    private let takeCode: ExactDispatch
    /// BF16 embedding tables, one for each pass.
    private let embeddings: [UInt64]
    private let work: Workspace
    /// The fixed parameters and the mask. Plans hold only their addresses.
    private let fixed: [any MTLBuffer]
    private let residency: any MTLResidencySet

    init(engine: Metal4TalkerEngine, library: ExactKernelLibrary, settings: ExactSampler.Settings) throws {
        let shape = engine.configuration
        guard shape.cpHeadDim == 128, shape.cpNumQHeads.isMultiple(of: 4), shape.cpNumKVHeads.isMultiple(of: 4) else {
            throw Metal4Error.invalidInput("Exact predictor supports the Qwen3-TTS 1.7B head layout only.")
        }
        // 3.2.1 used another sampler for these, which is not ported.
        guard settings.repetitionPenalty == 1, settings.topK < shape.cpVocabSize else {
            throw Metal4Error.invalidInput("Exact predictor supports plain temperature and top-k draws only.")
        }
        guard let projection = engine.mtpProjection, let layer = engine.cpLayers.first, let head = engine.cpLMHeads.first,
              engine.cpLayers.allSatisfy({
                  $0.qProj.hasFormat(of: layer.qProj) && $0.oProj.hasFormat(of: layer.oProj)
                      && $0.kProj.hasFormat(of: layer.kProj) && $0.vProj.hasFormat(of: layer.kProj)
                      && $0.gateProj.hasFormat(of: layer.gateProj) && $0.upProj.hasFormat(of: layer.gateProj)
                      && $0.downProj.hasFormat(of: layer.downProj)
              }), engine.cpLMHeads.allSatisfy({ $0.hasFormat(of: head) }) else {
            throw Metal4Error.invalidInput("Exact predictor requires the same weight format in every layer.")
        }
        guard engine.cpNorm.isBF16, engine.cpLayers.allSatisfy({ layer in
            [layer.inputNorm, layer.qNorm, layer.kNorm, layer.postNorm].allSatisfy(\.isBF16)
        }) else {
            throw Metal4Error.invalidInput("Exact predictor requires BF16 normalisation weights.")
        }
        let passes = engine.cpLMHeads.count
        embeddings = engine.cpCodecEmbeddings.prefix(passes).compactMap { embedding in
            guard case .dense(let table, isF32: false) = embedding.encoding, embedding.dim == shape.hiddenSize else { return nil }
            return table
        }
        guard embeddings.count == passes else {
            throw Metal4Error.invalidInput("Exact predictor requires a BF16 embedding table for every code.")
        }
        let capacity = passes + 1
        let parameters = try ExactParameters(engine.runtime)
        let layers = ExactLayerBuilder(library: library, parameters: parameters, epsilon: shape.rmsNormEps)
        let mask = try ExactLayerBuilder.causalMask(engine.runtime, rows: 2)
        // The first pass has two rows: the Talker's state and the first code. The
        // others share everything but their position.
        let first = try StepPlan(library, layers, shape, projection, layer, head, rows: 2)
        let next = try StepPlan(library, layers, shape, projection, layer, head, rows: 1)
        plans = try (0 ..< passes).map { pass in
            try Plan(
                step: pass == 0 ? first : next, library, layers, shape,
                rows: pass == 0 ? 2 : 1, first: pass == 0 ? 0 : pass + 1, capacity: capacity, mask: pass == 0 ? mask : nil
            )
        }
        takeCode = try ExactDispatch(
            library.pipeline("vocello_exact_take_code"), [(4, try parameters.add(UInt32(shape.hiddenSize)))],
            threads: (shape.hiddenSize, 1, 1), per: (256, 1, 1)
        )
        sampler = try ExactSampler(
            library, parameters, vocabulary: shape.cpVocabSize, settings: settings, constants: .source
        )
        work = try Workspace(
            engine.runtime, shape, passes: passes, capacity: capacity,
            parts: max(first.partBytes, next.partBytes), sampler: sampler
        )
        fixed = [parameters.buffer, mask]
        residency = try engine.runtime.makeResidencySet(
            buffers: work.buffers + fixed, label: "Exact.Predictor"
        )
        self.passes = passes
        self.engine = engine
        self.runtime = engine.runtime
        runtime.attachResidencySet(residency)
    }

    deinit { runtime.detachResidencySet(residency) }

    /// - Parameters:
    ///   - hidden: the Talker's final state for this frame, in BF16.
    ///   - firstCode: the embedding of the code drawn from the Talker's scores, in BF16.
    ///   - bits: one draw for each pass, in order.
    func run(hidden: [UInt16], firstCode: [UInt16], bits: [UInt32]) throws -> Output {
        let width = engine.configuration.hiddenSize
        guard hidden.count == width, firstCode.count == width, bits.count == passes else {
            throw Metal4Error.shapeMismatch("Exact predictor inputs do not match the model.")
        }
        engine.wake()
        try runtime.requireIdle()
        Self.copy(hidden, to: work.input, at: 0)
        Self.copy(firstCode, to: work.input, at: width)
        Self.copy(firstCode, to: work.total, at: 0)
        Self.copy(bits, to: work.bits, at: 0)
        try runtime.submitAndWait(retainedBuffers: work.buffers + fixed + [engine.mapped.buffer]) { encoder, table in
            let pass = ExactPass(encoder: encoder, table: table)
            for index in 0 ..< passes { encode(pass, index) }
        }
        return Output(codes: Self.read(work.codes, passes), embedding: Self.read(work.total, width))
    }

    /// The scores and the drawn point of a pass in the last frame.
    func trace(pass: Int) -> (logits: [UInt16], point: Float) {
        let count = engine.configuration.cpVocabSize
        let logits: [UInt16] = Self.read(work.logits, count, at: (pass + 1) * count)
        return (logits, Self.read(work.points, 1, at: pass)[0])
    }

    // MARK: - Encoding

    private func encode(_ pass: ExactPass, _ index: Int) {
        let plan = plans[index], step = plan.step, shape = engine.configuration
        func run(_ dispatch: ExactDispatch, _ buffers: [any MTLBuffer]) { pass.run(dispatch, buffers.map(\.gpuAddress)) }
        func norm(
            _ dispatch: ExactDispatch, _ weights: Metal4TalkerEngine.NormWeights, _ x: any MTLBuffer, _ out: any MTLBuffer
        ) {
            pass.run(dispatch, [x.gpuAddress, weights.addr, out.gpuAddress])
        }
        func product(
            _ linear: ExactLinear, _ weights: Metal4TalkerEngine.LinearWeights,
            _ x: any MTLBuffer, _ out: any MTLBuffer, part: Int = 0
        ) -> ExactPass.Product {
            (linear, weights, x: x.gpuAddress, out: out.gpuAddress, parts: work.parts?[part].gpuAddress)
        }

        if let projection = engine.mtpProjection {
            pass.products([product(step.project, projection, work.input, work.state)])
        }
        for (number, layer) in engine.cpLayers.enumerated() {
            let keys = work.keys[number], values = work.values[number]
            norm(step.stateNorm, layer.inputNorm, work.state, work.norm)
            pass.barrier()
            pass.products([
                product(step.query, layer.qProj, work.norm, work.query),
                product(step.keyValue, layer.kProj, work.norm, work.key, part: 1),
                product(step.keyValue, layer.vProj, work.norm, work.value, part: 2),
            ])
            norm(step.queryNorm, layer.qNorm, work.query, work.query)
            norm(step.keyNorm, layer.kNorm, work.key, work.key)
            run(plan.storeValues, [work.value, values])
            pass.barrier()
            run(plan.rotateQuery, [work.query, work.turnedQuery])
            pass.run(plan.rotateKey, [work.key.gpuAddress, keys.gpuAddress + plan.keyOffset])
            pass.barrier()
            run(plan.attention, [work.turnedQuery, keys, values, plan.join == nil ? work.attended : work.query])
            pass.barrier()
            if let join = plan.join {
                run(join, [work.query, work.attended])
                pass.barrier()
            }
            pass.products([product(step.output, layer.oProj, work.attended, work.projected)])
            run(step.add, [work.state, work.projected, work.state])
            pass.barrier()
            norm(step.stateNorm, layer.postNorm, work.state, work.norm)
            pass.barrier()
            pass.products([
                product(step.expand, layer.gateProj, work.norm, work.gate),
                product(step.expand, layer.upProj, work.norm, work.up, part: 1),
            ])
            run(step.activate, [work.gate, work.up, work.gate])
            pass.barrier()
            pass.products([product(step.contract, layer.downProj, work.gate, work.projected)])
            run(step.add, [work.state, work.projected, work.state])
            pass.barrier()
        }
        norm(step.stateNorm, engine.cpNorm, work.state, work.norm)
        pass.barrier()
        // Scores of pass p fill row p + 1, so the first pass writes rows 0 and 1.
        let row = UInt64(shape.cpVocabSize * 2), scores = work.logits.gpuAddress + UInt64(index + 1) * row
        pass.products([(
            step.head, engine.cpLMHeads[index], x: work.norm.gpuAddress,
            out: index == 0 ? work.logits.gpuAddress : scores, parts: work.parts?[0].gpuAddress
        )])
        let word = UInt64(index * 4), code = work.codes.gpuAddress + word
        sampler.encode(
            pass, work.sampling, logits: scores, flags: work.flags.gpuAddress,
            bits: work.bits.gpuAddress + word, token: code, point: work.points.gpuAddress + word
        )
        pass.run(takeCode, [code, embeddings[index], work.input.gpuAddress, work.total.gpuAddress])
        pass.barrier()
    }

    // MARK: - Memory

    private static func copy<T: BitwiseCopyable>(_ values: [T], to buffer: any MTLBuffer, at index: Int) {
        let stride = MemoryLayout<T>.stride
        values.withUnsafeBytes { source in
            if let address = source.baseAddress {
                _ = unsafe memcpy(buffer.contents().advanced(by: index * stride), address, source.count)
            }
        }
    }

    private static func read<T: BitwiseCopyable>(_ buffer: any MTLBuffer, _ count: Int, at index: Int = 0) -> [T] {
        let stride = MemoryLayout<T>.stride
        return unsafe [T](unsafeUninitializedCapacity: count) { target, used in
            if let address = target.baseAddress {
                _ = unsafe memcpy(address, buffer.contents().advanced(by: index * stride), count * stride)
            }
            used = count
        }
    }
}

// MARK: - Plan

extension ExactPredictor {
    /// The dispatches that depend only on the number of rows.
    fileprivate struct StepPlan {
        let project, query, keyValue, output, expand, contract, head: ExactLinear
        let stateNorm, queryNorm, keyNorm, add, activate: ExactDispatch
        var partBytes: Int { [project, query, keyValue, output, expand, contract, head].map(\.partBytes).max() ?? 0 }

        init(
            _ library: ExactKernelLibrary, _ layers: ExactLayerBuilder, _ shape: Metal4TalkerEngine.Configuration,
            _ projection: Metal4TalkerEngine.LinearWeights, _ layer: Metal4TalkerEngine.DecoderLayerWeights,
            _ scores: Metal4TalkerEngine.LinearWeights, rows: Int
        ) throws {
            func linear(_ weights: Metal4TalkerEngine.LinearWeights) throws -> ExactLinear {
                try ExactLinear(library, layers.parameters, weights, rows: rows)
            }
            project = try linear(projection)
            query = try linear(layer.qProj)
            keyValue = try linear(layer.kProj)
            output = try linear(layer.oProj)
            expand = try linear(layer.gateProj)
            contract = try linear(layer.downProj)
            head = try linear(scores)
            stateNorm = try layers.norm(rows: rows, width: shape.cpHiddenSize)
            queryNorm = try layers.norm(rows: rows * shape.cpNumQHeads, width: shape.cpHeadDim)
            keyNorm = try layers.norm(rows: rows * shape.cpNumKVHeads, width: shape.cpHeadDim)
            add = try layers.elementwise("vocello_exact_add", rows * shape.cpHiddenSize)
            activate = try layers.elementwise("vocello_exact_swiglu", rows * shape.cpIntermediateSize)
        }
    }

    /// One pass: the shared dispatches and those that depend on its position.
    fileprivate struct Plan {
        let step: StepPlan
        let rotateQuery, rotateKey, storeValues, attention: ExactDispatch
        let join: ExactDispatch?
        /// Bytes from the start of a key cache to this pass's first row.
        let keyOffset: UInt64

        init(
            step: StepPlan, _ library: ExactKernelLibrary, _ layers: ExactLayerBuilder,
            _ shape: Metal4TalkerEngine.Configuration,
            rows: Int, first: Int, capacity: Int, mask: (any MTLBuffer)?
        ) throws {
            let (heads, keyHeads, dim) = (shape.cpNumQHeads, shape.cpNumKVHeads, shape.cpHeadDim)
            self.step = step
            keyOffset = UInt64(first * dim * 2)
            rotateQuery = try layers.rotary(heads: heads, dim: dim, rows: rows, first: first, stride: rows, base: shape.ropeTheta)
            rotateKey = try layers.rotary(
                heads: keyHeads, dim: dim, rows: rows, first: first, stride: capacity, base: shape.ropeTheta
            )
            storeValues = try ExactDispatch(
                library.pipeline("vocello_exact_split_heads"),
                [(2, try layers.layout(keyHeads, dim, stride: capacity, first: first))],
                threads: (dim, rows, keyHeads), per: (dim, 1, 1)
            )
            (attention, join) = try layers.vectorAttention(
                heads: heads, keyHeads: keyHeads, dim: dim, rows: rows, keys: first + rows, capacity: capacity, mask: mask
            )
        }
    }

    /// Buffers kept between frames. A frame overwrites every cache row before it
    /// reads it, so nothing is cleared.
    fileprivate struct Workspace {
        let input, state, norm, query, key, value, turnedQuery: any MTLBuffer
        let attended, projected, gate, up, logits: any MTLBuffer
        let total, bits, codes, points, flags: any MTLBuffer
        let keys, values: [any MTLBuffer]
        let parts: [any MTLBuffer]?
        let sampling: ExactSampler.Scratch
        let buffers: [any MTLBuffer]

        init(
            _ runtime: Metal4Runtime, _ shape: Metal4TalkerEngine.Configuration,
            passes: Int, capacity: Int, parts partBytes: Int, sampler: ExactSampler
        ) throws {
            var all: [any MTLBuffer] = []
            func make(_ label: String, _ bytes: Int) throws -> any MTLBuffer {
                let buffer = try runtime.makeSharedBuffer(byteCount: bytes, label: "Exact.Predictor.\(label)")
                all.append(buffer)
                return buffer
            }
            // Two rows of BF16 values.
            func rows(_ label: String, _ width: Int) throws -> any MTLBuffer { try make(label, 2 * width * 2) }
            let queryWidth = shape.cpNumQHeads * shape.cpHeadDim, keyWidth = shape.cpNumKVHeads * shape.cpHeadDim
            input = try rows("Input", shape.hiddenSize)
            state = try rows("State", shape.cpHiddenSize)
            norm = try rows("Norm", shape.cpHiddenSize)
            query = try rows("Query", queryWidth)
            key = try rows("Key", keyWidth)
            value = try rows("Value", keyWidth)
            turnedQuery = try rows("TurnedQuery", queryWidth)
            attended = try rows("Attended", queryWidth)
            projected = try rows("Projected", shape.cpHiddenSize)
            gate = try rows("Gate", shape.cpIntermediateSize)
            up = try rows("Up", shape.cpIntermediateSize)
            logits = try make("Logits", (passes + 1) * shape.cpVocabSize * 2)
            total = try make("Total", shape.hiddenSize * 2)
            bits = try make("Bits", passes * 4)
            codes = try make("Codes", passes * 4)
            points = try make("Points", passes * 4)
            // No code is suppressed or penalised.
            flags = try runtime.makeSharedBuffer(copying: [UInt8](repeating: 0, count: shape.cpVocabSize), label: "Exact.Flags")
            all.append(flags)
            keys = try (0 ..< shape.cpNumLayers).map { _ in try make("Keys", capacity * keyWidth * 2) }
            values = try (0 ..< shape.cpNumLayers).map { _ in try make("Values", capacity * keyWidth * 2) }
            parts = partBytes == 0 ? nil : try (0 ..< 3).map { _ in try make("Parts", partBytes) }
            sampling = try sampler.makeScratch(runtime)
            buffers = all + sampling.all
        }
    }
}
