import Darwin
import Foundation
import Metal

/// Weight-sharing `B = 1..4` parallel batched decode session backed by `Metal4TalkerEngine`.
///
/// Each batch slot maintains its own independent KV cache slice, position offset, repetition
/// mask, committed codec embedding, and `Philox4x32-10` sampling stream. All active slots
/// decode simultaneously inside ONE Metal 4 command buffer per step using register-blocked
/// weight-sharing GEMVs (reading every Q4/Q8 weight word once from DRAM across up to 4 rows)
/// with the exact same per-element FP32 reduction order as `B = 1`, guaranteeing bit-identical
/// tokens and audio to single-stream `B = 1` synthesis.
public final class Metal4TalkerBatchSession {
    public struct RowDecodeInput: Sendable, Equatable {
        public let nextTextEmbed: [Float]
        public let talkerSampling: Metal4TalkerEngine.SamplingConfig
        public let subtalkerSampling: Metal4TalkerEngine.SamplingConfig
        public let stepIndex: Int
        public let allowsEOS: Bool
        public let isActive: Bool

        public init(
            nextTextEmbed: [Float],
            talkerSampling: Metal4TalkerEngine.SamplingConfig = .greedy(),
            subtalkerSampling: Metal4TalkerEngine.SamplingConfig = .greedy(),
            stepIndex: Int = 0,
            allowsEOS: Bool = true,
            isActive: Bool = true
        ) {
            self.nextTextEmbed = nextTextEmbed
            self.talkerSampling = talkerSampling
            self.subtalkerSampling = subtalkerSampling
            self.stepIndex = stepIndex
            self.allowsEOS = allowsEOS
            self.isActive = isActive
        }

        public static let inactive = RowDecodeInput(
            nextTextEmbed: [],
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            stepIndex: 0,
            allowsEOS: false,
            isActive: false
        )
    }

    // Mirror structs matching TalkerKernels.metal section 6 (all <= 64B).
    private struct TalkerBatchQKNormRoPEKVParams: BitwiseCopyable {
        var batchSize: UInt32
        var seqPerRow: UInt32
        var numQHeads: UInt32
        var numKVHeads: UInt32
        var headDim: UInt32
        var ropeTheta: Float
        var rmsNormEps: Float
        var kvCapacity: UInt32
        var kvKeep: UInt32
        var kvWindow: UInt32
        var flags: UInt32
        var activeMask: UInt32
        var pos0: UInt32
        var pos1: UInt32
        var pos2: UInt32
        var pos3: UInt32
    }

    private struct TalkerBatchSDPAParams: BitwiseCopyable {
        var batchSize: UInt32
        var seqPerRow: UInt32
        var numQHeads: UInt32
        var numKVHeads: UInt32
        var headDim: UInt32
        var kvCapacity: UInt32
        var kvKeep: UInt32
        var kvWindow: UInt32
        var scale: Float
        var kvIsFP32: UInt32
        var activeMask: UInt32
        var reserved: UInt32
        var pos0: UInt32
        var pos1: UInt32
        var pos2: UInt32
        var pos3: UInt32
    }

    private struct TalkerBatchSampleMeta: BitwiseCopyable {
        var batchSize: UInt32
        var activeMask: UInt32
        var codeGroupStride: UInt32
        var seenMaskStride: UInt32
    }

    private struct TalkerBatchCPFusedAttnParams: BitwiseCopyable {
        var batchSize: UInt32
        var seqPerRow: UInt32
        var numQHeads: UInt32
        var numKVHeads: UInt32
        var headDim: UInt32
        var ropeTheta: Float
        var rmsNormEps: Float
        var scale: Float
        var kvCapacity: UInt32
        var flags: UInt32
        var activeMask: UInt32
        var reserved: UInt32
        var pos0: UInt32
        var pos1: UInt32
        var pos2: UInt32
        var pos3: UInt32
    }

    /// Preallocated static parameter buffers for a given `activeSpan` (`1 ... batchSize`) so
    /// trailing inactive slots automatically shrink all GEMV/RMSNorm/CP dispatches with zero
    /// runtime allocations and 0-ULP bit-identity to full-batch execution.
    private struct SpanParamSet {
        let talkerLinParamBuf: any MTLBuffer
        let talkerFusedQKVParamBuf: any MTLBuffer
        let talkerLayerOffs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)]
        let codecHeadParamAddr: UInt64
        let talkerNormParamBuf: any MTLBuffer
        let talkerSwigluCntBuf: any MTLBuffer
        let vecAddCountBuf: any MTLBuffer

        let cpLinParamBuf: any MTLBuffer
        let cpFusedQKVParamBuf: any MTLBuffer // 0..cpLayers: pass 0 (2*R rows), cpLayers..2*cpLayers: pass 1 (R rows)
        let cpMTPPass0Off: UInt64
        let cpMTPPass1Off: UInt64
        let cpLayerPass0Offs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)]
        let cpLayerPass1Offs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)]
        let cpLMHeadOffs: [UInt64]
        let cpNormParamBuf: any MTLBuffer
        let cpEmbedParamBuf: any MTLBuffer
        let cpEmbedCode0CP0Off: UInt64
        let cpEmbedCode0NextOff: UInt64
        let cpEmbedPassOffs: [UInt64]
        let cpEmbedAccumOffs: [UInt64]
        let cpSwigluCntBuf: any MTLBuffer

        var allBuffers: [any MTLBuffer] {
            [
                talkerLinParamBuf, talkerFusedQKVParamBuf, talkerNormParamBuf,
                talkerSwigluCntBuf, vecAddCountBuf,
                cpLinParamBuf, cpFusedQKVParamBuf, cpNormParamBuf,
                cpEmbedParamBuf, cpSwigluCntBuf,
            ]
        }
    }

    public let batchSize: Int
    public let cacheMode: Metal4TalkerEngine.KVCacheMode
    public private(set) var isHibernated: Bool = false

    private let engine: Metal4TalkerEngine
    // Required only by batch dispatch. Compile and validate once per runtime,
    // before opening any slots or submitting work for the first batch.
    private let batchQKVGemvPipes: [any MTLComputePipelineState]
    private let batchQKNormRopeKVPipe: any MTLComputePipelineState
    private let batchGQASDPAPipe: any MTLComputePipelineState
    private let batchGQASDPADecodePipe: any MTLComputePipelineState
    private let batchSamplePipe: any MTLComputePipelineState
    private let batchCPFusedAttnPipe: any MTLComputePipelineState
    private let batchCPSampleAndEmbedPipe: any MTLComputePipelineState
    private var slotOffsets: [Int]
    private var hasValidNextCodecEmbed: [Bool]
    private(set) var kvCapacity: Int = 0
    var kvBuffersForTesting: [any MTLBuffer] { talkerKCaches + talkerVCaches }
    private var talkerKCaches: [any MTLBuffer] = []
    private var talkerVCaches: [any MTLBuffer] = []
    private var kvResidency: (any MTLResidencySet)?

    private let seenMaskStride: Int
    private let seenMasksBuf: any MTLBuffer
    private let committedCodecBufs: [any MTLBuffer]
    private let stagedCodecInBuf: any MTLBuffer
    private let stagedCodecOutBuf: any MTLBuffer
    private let nextTextInBuf: any MTLBuffer
    private let codesOutBuf: any MTLBuffer
    private let introspectOutBuf: any MTLBuffer

    // Persistent Talker B-row decode activations
    private let actA: any MTLBuffer
    private let actB: any MTLBuffer
    private let qBuf: any MTLBuffer
    private let kBuf: any MTLBuffer
    private let vBuf: any MTLBuffer
    private let sdpaBuf: any MTLBuffer
    private let mlpGateBuf: any MTLBuffer
    private let mlpUpBuf: any MTLBuffer
    private let logitsBuf: any MTLBuffer

    // Persistent CodePredictor B-row (up to 2*B on pass 0) scratch & KV caches
    private let cpKCaches: [any MTLBuffer]
    private let cpVCaches: [any MTLBuffer]
    private let cpEmbedInBuf: any MTLBuffer
    private let cpActA: any MTLBuffer
    private let cpActB: any MTLBuffer
    private let cpLastActBuf: any MTLBuffer
    private let cpQBuf: any MTLBuffer
    private let cpKBuf: any MTLBuffer
    private let cpVBuf: any MTLBuffer
    private let cpSDPABuf: any MTLBuffer
    private let cpGateBuf: any MTLBuffer
    private let cpUpBuf: any MTLBuffer
    private let cpLogitsBuf: any MTLBuffer

    // Persistent parameter buffers for zero-allocation dynamic activeSpan (1...batchSize) decode steps
    private let spanParams: [SpanParamSet] // indexed by (activeSpan - 1)
    private let talkerQKParamBuf: any MTLBuffer
    private let talkerSDPAParamBuf: any MTLBuffer
    private let talkerSampleSlotsBuf: any MTLBuffer
    private let talkerSampleMetaBuf: any MTLBuffer

    private let cpQKParamBuf: any MTLBuffer
    private let cpSDPAParamBuf: any MTLBuffer
    private let cpFusedAttnParamBuf: any MTLBuffer
    private let cpSampleSlotsBuf: any MTLBuffer // passCount * batchSize slots (64B each)
    private let cpSampleMetaBuf: any MTLBuffer
    private let cpSampleEmbedParamBuf: any MTLBuffer // 0: BF16, 64: F32
    private let batchSumCodecParamBuf: any MTLBuffer

    private let scratchBuffers: [any MTLBuffer]
    private let scratchResidency: any MTLResidencySet

    init(
        engine: Metal4TalkerEngine,
        batchSize: Int,
        cacheMode: Metal4TalkerEngine.KVCacheMode
    ) throws {
        guard batchSize >= 1 && batchSize <= 4 else {
            throw Metal4Error.invalidInput("Metal4TalkerBatchSession requires batchSize in 1...4 (got \(batchSize)).")
        }
        try engine.validateCacheMode(cacheMode)
        self.engine = engine
        self.batchSize = batchSize
        self.cacheMode = cacheMode
        self.slotOffsets = Array(repeating: 0, count: batchSize)
        self.hasValidNextCodecEmbed = Array(repeating: false, count: batchSize)

        let runtime = engine.runtime
        self.batchQKVGemvPipes = try (1 ... 4).map { try runtime.pipeline(named: "vocello_talker_batch_qkv_gemv_r\($0)_f32") }
        self.batchQKNormRopeKVPipe = try runtime.pipeline(named: "vocello_talker_batch_qk_norm_rope_kv_f32")
        self.batchGQASDPAPipe = try runtime.pipeline(named: "vocello_talker_batch_gqa_sdpa_f32")
        self.batchGQASDPADecodePipe = try runtime.pipeline(named: "vocello_talker_batch_gqa_sdpa_decode_f32")
        self.batchSamplePipe = try runtime.pipeline(named: "vocello_talker_batch_sample_and_introspect_f32")
        self.batchCPFusedAttnPipe = try runtime.pipeline(named: "vocello_talker_batch_cp_fused_qk_rope_kv_sdpa_f32")
        self.batchCPSampleAndEmbedPipe = try runtime.pipeline(named: "vocello_talker_batch_cp_sample_and_embed_f32")

        let cfg = engine.configuration
        let kvElemBytes = (cfg.kvCachePrecision == .fp32) ? 4 : 2
        let passCount = cfg.numCodeGroups - 1

        // Align per-slot seenMask stride to 16 bytes.
        let sStride = ((cfg.vocabSize + 15) / 16) * 16
        self.seenMaskStride = sStride
        let seenBuf = try runtime.makeSharedBuffer(byteCount: max(16, batchSize * sStride), label: "TalkerBatch.SeenMasks")
        _ = unsafe memset(seenBuf.contents(), 0, seenBuf.length)
        self.seenMasksBuf = seenBuf

        let rowHiddenBytes = max(16, cfg.hiddenSize * 4)
        var committed: [any MTLBuffer] = []
        committed.reserveCapacity(batchSize)
        for b in 0 ..< batchSize {
            let buf = try runtime.makeSharedBuffer(byteCount: rowHiddenBytes, label: "TalkerBatch.CommittedCodec.\(b)")
            _ = unsafe memset(buf.contents(), 0, buf.length)
            committed.append(buf)
        }
        self.committedCodecBufs = committed

        let tHiddenBytes = max(16, batchSize * cfg.hiddenSize * 4)
        let tQBytes = max(16, batchSize * cfg.numQHeads * cfg.headDim * 4)
        let tKVBytes = max(16, batchSize * cfg.numKVHeads * cfg.headDim * 4)
        let tInterBytes = max(16, batchSize * cfg.intermediateSize * 4)
        let tLogitsBytes = max(16, batchSize * cfg.vocabSize * 4)

        self.stagedCodecInBuf = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "TalkerBatch.StagedCodecIn")
        self.stagedCodecOutBuf = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "TalkerBatch.StagedCodecOut")
        self.nextTextInBuf = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "TalkerBatch.NextTextIn")
        self.codesOutBuf = try runtime.makeSharedBuffer(byteCount: max(16, batchSize * cfg.numCodeGroups * 4), label: "TalkerBatch.CodesOut")
        self.introspectOutBuf = try runtime.makeSharedBuffer(byteCount: max(16, batchSize * 8), label: "TalkerBatch.Introspect")

        self.actA = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "TalkerBatch.ActA")
        self.actB = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "TalkerBatch.ActB")
        self.qBuf = try runtime.makeSharedBuffer(byteCount: tQBytes, label: "TalkerBatch.Q")
        self.kBuf = try runtime.makeSharedBuffer(byteCount: tKVBytes, label: "TalkerBatch.K")
        self.vBuf = try runtime.makeSharedBuffer(byteCount: tKVBytes, label: "TalkerBatch.V")
        self.sdpaBuf = try runtime.makeSharedBuffer(byteCount: tQBytes, label: "TalkerBatch.SDPA")
        self.mlpGateBuf = try runtime.makeSharedBuffer(byteCount: tInterBytes, label: "TalkerBatch.Gate")
        self.mlpUpBuf = try runtime.makeSharedBuffer(byteCount: tInterBytes, label: "TalkerBatch.Up")
        self.logitsBuf = try runtime.makeSharedBuffer(byteCount: tLogitsBytes, label: "TalkerBatch.Logits")

        let cpKVCap = cfg.numCodeGroups + 1
        let cpKVBytes = max(16, batchSize * cpKVCap * cfg.cpNumKVHeads * cfg.cpHeadDim * kvElemBytes)
        var cpKs: [any MTLBuffer] = []
        var cpVs: [any MTLBuffer] = []
        for l in 0 ..< cfg.cpNumLayers {
            cpKs.append(try runtime.makeSharedBuffer(byteCount: cpKVBytes, label: "TalkerBatch.CP.K.\(l)"))
            cpVs.append(try runtime.makeSharedBuffer(byteCount: cpKVBytes, label: "TalkerBatch.CP.V.\(l)"))
        }
        self.cpKCaches = cpKs
        self.cpVCaches = cpVs

        let cpRowsMax = 2 * batchSize
        self.cpEmbedInBuf = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.hiddenSize * 4), label: "TalkerBatch.CP.EmbedIn")
        self.cpActA = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpHiddenSize * 4), label: "TalkerBatch.CP.ActA")
        self.cpActB = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpHiddenSize * 4), label: "TalkerBatch.CP.ActB")
        self.cpLastActBuf = try runtime.makeSharedBuffer(byteCount: max(16, batchSize * cfg.cpHiddenSize * 4), label: "TalkerBatch.CP.LastAct")
        self.cpQBuf = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpNumQHeads * cfg.cpHeadDim * 4), label: "TalkerBatch.CP.Q")
        self.cpKBuf = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpNumKVHeads * cfg.cpHeadDim * 4), label: "TalkerBatch.CP.K")
        self.cpVBuf = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpNumKVHeads * cfg.cpHeadDim * 4), label: "TalkerBatch.CP.V")
        self.cpSDPABuf = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpNumQHeads * cfg.cpHeadDim * 4), label: "TalkerBatch.CP.SDPA")
        self.cpGateBuf = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpIntermediateSize * 4), label: "TalkerBatch.CP.Gate")
        self.cpUpBuf = try runtime.makeSharedBuffer(byteCount: max(16, cpRowsMax * cfg.cpIntermediateSize * 4), label: "TalkerBatch.CP.Up")
        self.cpLogitsBuf = try runtime.makeSharedBuffer(byteCount: max(16, batchSize * cfg.cpVocabSize * 4), label: "TalkerBatch.CP.Logits")

        // Build persistent static parameter buffers for each activeSpan in 1...batchSize.
        var builtSpans: [SpanParamSet] = []
        builtSpans.reserveCapacity(batchSize)
        var spanBufs: [any MTLBuffer] = []
        spanBufs.reserveCapacity(batchSize * 10)
        for spanRows in 1 ... batchSize {
            let set = try Self.makeSpanParamSet(engine: engine, runtime: runtime, spanRows: spanRows)
            builtSpans.append(set)
            spanBufs.append(contentsOf: set.allBuffers)
        }
        self.spanParams = builtSpans

        self.talkerQKParamBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "TalkerBatch.QKP")
        self.talkerSDPAParamBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "TalkerBatch.SDPAP")
        self.talkerSampleSlotsBuf = try runtime.makeSharedBuffer(byteCount: batchSize * 64, label: "TalkerBatch.SampleSlots")
        self.talkerSampleMetaBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "TalkerBatch.SampleMeta")

        self.cpQKParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, passCount * 64), label: "TalkerBatch.CP.QKP")
        self.cpSDPAParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, passCount * 64), label: "TalkerBatch.CP.SDPAP")
        self.cpFusedAttnParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, passCount * 64), label: "TalkerBatch.CP.FusedAttnP")
        self.cpSampleSlotsBuf = try runtime.makeSharedBuffer(byteCount: max(64, passCount * batchSize * 64), label: "TalkerBatch.CP.SampleSlots")
        self.cpSampleMetaBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "TalkerBatch.CP.SampleMeta")
        self.cpSampleEmbedParamBuf = try engine.makeAlignedParamsBuffer([
            Metal4TalkerEngine.TalkerCPSampleEmbedParams(dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize), isF32: 0, reserved: 0),
            Metal4TalkerEngine.TalkerCPSampleEmbedParams(dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize), isF32: 1, reserved: 0),
        ], label: "TalkerBatch.CP.SampleEmbP")
        self.batchSumCodecParamBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "TalkerBatch.SumCodecP")

        let allScratch: [any MTLBuffer] = committed + cpKs + cpVs + spanBufs + [
            seenMasksBuf, stagedCodecInBuf, stagedCodecOutBuf, nextTextInBuf, codesOutBuf, introspectOutBuf,
            actA, actB, qBuf, kBuf, vBuf, sdpaBuf, mlpGateBuf, mlpUpBuf, logitsBuf,
            cpEmbedInBuf, cpActA, cpActB, cpLastActBuf, cpQBuf, cpKBuf, cpVBuf, cpSDPABuf, cpGateBuf, cpUpBuf, cpLogitsBuf,
            talkerQKParamBuf, talkerSDPAParamBuf, talkerSampleSlotsBuf, talkerSampleMetaBuf,
            cpQKParamBuf, cpSDPAParamBuf, cpFusedAttnParamBuf, cpSampleSlotsBuf, cpSampleMetaBuf, cpSampleEmbedParamBuf, batchSumCodecParamBuf,
        ]
        self.scratchBuffers = allScratch
        self.scratchResidency = try runtime.makeResidencySet(buffers: allScratch, label: "Vocello.TalkerBatch.ScratchRes")
        runtime.attachResidencySet(self.scratchResidency)
    }

    deinit {
        engine.runtime.drainCompletedSubmissions()
        if let kvRes = kvResidency {
            engine.runtime.detachResidencySet(kvRes)
        }
        if !isHibernated {
            engine.runtime.detachResidencySet(scratchResidency)
        }
    }

    /// Releases Talker KV caches and detaches scratch GPU residency for idle/background hibernation.
    public func hibernate() {
        engine.runtime.drainCompletedSubmissions()
        resetAll()
        guard !isHibernated else { return }
        engine.runtime.detachResidencySet(scratchResidency)
        isHibernated = true
    }

    /// Re-attaches batch scratch and underlying engine weight residency ahead of inference.
    public func wake() {
        engine.wake()
        guard isHibernated else { return }
        engine.runtime.attachResidencySet(scratchResidency)
        isHibernated = false
    }

    public func positionOffset(forSlot slot: Int) -> Int {
        guard slot >= 0 && slot < batchSize else { return 0 }
        return slotOffsets[slot]
    }

    public func isSlotReadyForDecode(_ slot: Int) -> Bool {
        guard slot >= 0 && slot < batchSize else { return false }
        return hasValidNextCodecEmbed[slot]
    }

    /// Resets a single slot so continuous batching can immediately prefill a new segment into it.
    public func resetSlot(_ slot: Int) throws {
        guard slot >= 0 && slot < batchSize else {
            throw Metal4Error.invalidInput("Batch slot \(slot) out of range 0..<\(batchSize).")
        }
        try engine.runtime.requireIdle()
        slotOffsets[slot] = 0
        hasValidNextCodecEmbed[slot] = false
        _ = unsafe memset(seenMasksBuf.contents().advanced(by: slot * seenMaskStride), 0, seenMaskStride)
        _ = unsafe memset(committedCodecBufs[slot].contents(), 0, committedCodecBufs[slot].length)
    }

    /// Resets all slots and releases Talker KV caches immediately without racing in-flight GPU work.
    public func resetAll() {
        engine.runtime.drainCompletedSubmissions()
        let isIdle = !engine.runtime.hasInFlightSubmissions
        for b in 0 ..< batchSize {
            slotOffsets[b] = 0
            hasValidNextCodecEmbed[b] = false
            if isIdle {
                _ = unsafe memset(committedCodecBufs[b].contents(), 0, committedCodecBufs[b].length)
            }
        }
        if isIdle {
            _ = unsafe memset(seenMasksBuf.contents(), 0, seenMasksBuf.length)
        }
        if let kvRes = kvResidency {
            engine.runtime.detachResidencySet(kvRes)
            kvResidency = nil
        }
        talkerKCaches = []
        talkerVCaches = []
        kvCapacity = 0
    }

    // MARK: - Per-Slot Prefill (Arbitrary Independent Prompt Lengths)

    /// Prefills one batch slot (`0 ..< batchSize`) with its own prompt length `seqLen` and
    /// produces Frame 0 (bit-identical to `Metal4TalkerEngine.generateFrame` on the same prompt).
    public func prefillSlot(
        _ slot: Int,
        inputEmbeddings: [Float],
        seqLen: Int,
        positionIDs3D: [Int32]? = nil,
        talkerSampling: Metal4TalkerEngine.SamplingConfig = .greedy(),
        subtalkerSampling: Metal4TalkerEngine.SamplingConfig = .greedy(),
        stepIndex: Int = 0,
        allowsEOS: Bool = true
    ) throws -> Metal4TalkerEngine.FrameResult {
        guard slot >= 0 && slot < batchSize else {
            throw Metal4Error.invalidInput("Batch slot \(slot) out of range 0..<\(batchSize).")
        }
        try engine.validateInputs(inputEmbeddings: inputEmbeddings, seqLen: seqLen, positionIDs3D: positionIDs3D)
        try engine.validateSampling(talkerSampling)
        try engine.validateSampling(subtalkerSampling)
        guard stepIndex >= 0 && stepIndex <= Int(UInt32.max) else {
            throw Metal4Error.invalidInput("stepIndex must be in 0...UInt32.max.")
        }

        let cfg = engine.configuration
        let runtime = engine.runtime
        guard seqLen <= cfg.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Prefill seqLen \(seqLen) exceeds maxPositionEmbeddings (\(cfg.maxPositionEmbeddings)).")
        }
        if case .rotating(let keep, let window) = cacheMode, seqLen > 1 && seqLen > keep + window {
            throw Metal4Error.invalidInput(
                "Rotating KV cache cannot prefill seqLen=\(seqLen) > keep+window (\(keep + window))."
            )
        }

        try runtime.requireIdle()

        wake()
        try resetSlot(slot)
        try ensureKVCapacity(requiredSlots: seqLen)

        let hBytes = try engine.checkedFloatBytes(try engine.checkedMul(seqLen, cfg.hiddenSize, label: "BatchPf.H"), label: "BatchPf.H")
        let qBytes = try engine.checkedFloatBytes(try engine.checkedMul(seqLen, cfg.numQHeads * cfg.headDim, label: "BatchPf.Q"), label: "BatchPf.Q")
        let kvBytes = try engine.checkedFloatBytes(try engine.checkedMul(seqLen, cfg.numKVHeads * cfg.headDim, label: "BatchPf.KV"), label: "BatchPf.KV")
        let mBytes = try engine.checkedFloatBytes(try engine.checkedMul(seqLen, cfg.intermediateSize, label: "BatchPf.M"), label: "BatchPf.M")

        let tActA = try runtime.makeSharedBuffer(byteCount: hBytes, label: "BatchPf.A")
        let tActB = try runtime.makeSharedBuffer(byteCount: hBytes, label: "BatchPf.B")
        let tQ = try runtime.makeSharedBuffer(byteCount: qBytes, label: "BatchPf.Q")
        let tK = try runtime.makeSharedBuffer(byteCount: kvBytes, label: "BatchPf.K")
        let tV = try runtime.makeSharedBuffer(byteCount: kvBytes, label: "BatchPf.V")
        let tSDPA = try runtime.makeSharedBuffer(byteCount: qBytes, label: "BatchPf.SDPA")
        let tGate = try runtime.makeSharedBuffer(byteCount: mBytes, label: "BatchPf.Gate")
        let tUp = try runtime.makeSharedBuffer(byteCount: mBytes, label: "BatchPf.Up")
        var tempBuffers: [any MTLBuffer] = [tActA, tActB, tQ, tK, tV, tSDPA, tGate, tUp]

        let pos3DBuf: any MTLBuffer
        if let p3d = positionIDs3D {
            pos3DBuf = try runtime.makeSharedBuffer(copying: p3d, label: "BatchPf.Pos3D")
            tempBuffers.append(pos3DBuf)
        } else {
            pos3DBuf = codesOutBuf
        }

        inputEmbeddings.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(tActA.contents(), base, src.count)
            }
        }

        // Build single-slot prefill params for Talker (rows = seqLen) + CP (pass 0 rows=2, pass 1..14 rows=1).
        let (kvKeep, kvWindow): (UInt32, UInt32) = switch cacheMode {
        case .linear: (0, 0)
        case .rotating(let keep, let window): (UInt32(keep), UInt32(window))
        }
        let kvIsFP32: UInt32 = (cfg.kvCachePrecision == .fp32) ? 1 : 0
        var qkFlags: UInt32 = engine.talkerLayers[0].qNorm.isBF16 ? 1 : 0
        if positionIDs3D != nil { qkFlags |= 2 }
        if kvIsFP32 != 0 { qkFlags |= 4 }

        var pfLinList: [Metal4TalkerEngine.TalkerLinearParams] = []
        func pushLin(_ rows: Int, _ w: Metal4TalkerEngine.LinearWeights, addRes: Bool = false) -> UInt64 {
            let idx = pfLinList.count
            pfLinList.append(engine.makeLinearParams(rows: rows, w: w, addResidual: addRes))
            return UInt64(idx * 64)
        }
        var pfLayerOffs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        for l in engine.talkerLayers {
            pfLayerOffs.append((
                q: pushLin(seqLen, l.qProj), k: pushLin(seqLen, l.kProj), v: pushLin(seqLen, l.vProj),
                o: pushLin(seqLen, l.oProj, addRes: true), gate: pushLin(seqLen, l.gateProj),
                up: pushLin(seqLen, l.upProj), down: pushLin(seqLen, l.downProj, addRes: true)
            ))
        }
        let pfHeadOff = pushLin(1, engine.codecHead)
        let pfMTP0Off = engine.mtpProjection.map { pushLin(2, $0) } ?? 0
        let pfMTP1Off = engine.mtpProjection.map { pushLin(1, $0) } ?? 0
        var pfCPOffs0: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        var pfCPOffs1: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        for l in engine.cpLayers {
            pfCPOffs0.append((
                q: pushLin(2, l.qProj), k: pushLin(2, l.kProj), v: pushLin(2, l.vProj), o: pushLin(2, l.oProj, addRes: true),
                gate: pushLin(2, l.gateProj), up: pushLin(2, l.upProj), down: pushLin(2, l.downProj, addRes: true)
            ))
            pfCPOffs1.append((
                q: pushLin(1, l.qProj), k: pushLin(1, l.kProj), v: pushLin(1, l.vProj), o: pushLin(1, l.oProj, addRes: true),
                gate: pushLin(1, l.gateProj), up: pushLin(1, l.upProj), down: pushLin(1, l.downProj, addRes: true)
            ))
        }
        var pfLMOffs: [UInt64] = []
        for h in engine.cpLMHeads { pfLMOffs.append(pushLin(1, h)) }

        let pfLinBuf = try engine.makeAlignedParamsBuffer(pfLinList, label: "BatchPf.LinP")
        let pfNormBuf = try engine.makeAlignedParamsBuffer([
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(seqLen), dim: UInt32(cfg.hiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(seqLen), dim: UInt32(cfg.hiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
            Metal4TalkerEngine.TalkerNormParams(rows: 2, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            Metal4TalkerEngine.TalkerNormParams(rows: 2, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
            Metal4TalkerEngine.TalkerNormParams(rows: 1, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            Metal4TalkerEngine.TalkerNormParams(rows: 1, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
        ], label: "BatchPf.NormP")
        let pfQKBuf = try runtime.makeConstantBuffer(
            Metal4TalkerEngine.TalkerQKNormRoPEKVParams(
                seqLen: UInt32(seqLen), numQHeads: UInt32(cfg.numQHeads), numKVHeads: UInt32(cfg.numKVHeads),
                headDim: UInt32(cfg.headDim), posOffset: 0, ropeTheta: cfg.ropeTheta, rmsNormEps: cfg.rmsNormEps,
                kvCapacity: UInt32(kvCapacity), kvKeep: kvKeep, kvWindow: kvWindow, flags: qkFlags,
                mropeH: UInt32(cfg.mropeSection[1]), mropeW: UInt32(cfg.mropeSection[2])
            ),
            label: "BatchPf.QKP"
        )
        let pfSDPABuf = try runtime.makeConstantBuffer(
            Metal4TalkerEngine.TalkerSDPAParams(
                seqLen: UInt32(seqLen), numQHeads: UInt32(cfg.numQHeads), numKVHeads: UInt32(cfg.numKVHeads),
                headDim: UInt32(cfg.headDim), posOffset: 0, kvCapacity: UInt32(kvCapacity),
                kvKeep: kvKeep, kvWindow: kvWindow, scale: 1.0 / sqrt(Float(cfg.headDim)), kvIsFP32: kvIsFP32
            ),
            label: "BatchPf.SDPAP"
        )
        let pfSwigluBuf = try engine.makeAlignedParamsBuffer(
            [UInt32(seqLen * cfg.intermediateSize), UInt32(2 * cfg.cpIntermediateSize), UInt32(cfg.cpIntermediateSize)],
            label: "BatchPf.SwiGLU"
        )

        let passCount = cfg.numCodeGroups - 1
        let cpKVCap = UInt32(cfg.numCodeGroups + 1)
        var cpQKFlags: UInt32 = engine.cpLayers[0].qNorm.isBF16 ? 1 : 0
        if kvIsFP32 != 0 { cpQKFlags |= 4 }
        var pfCPQKs: [Metal4TalkerEngine.TalkerQKNormRoPEKVParams] = []
        var pfCPSDPA: [Metal4TalkerEngine.TalkerSDPAParams] = []
        var pfCPFusedAttn: [Metal4TalkerEngine.TalkerCPFusedAttnParams] = []
        var pfSampleList: [Metal4TalkerEngine.TalkerSampleParams] = [
            engine.makeSampleParams(
                vocabSize: cfg.vocabSize, codecVocabSize: cfg.codecVocabSize, eosTokenId: UInt32(cfg.codecEosTokenId),
                allowsEOS: allowsEOS, suppressAboveCodec: true, sampling: talkerSampling, outCodeOffset: 0,
                updateSeenMask: false, computeIntrospect: true, stepCounter: UInt32(stepIndex), codebookIndex: 0
            ),
        ]
        let cpCleanSampling = Metal4TalkerEngine.SamplingConfig(
            temperature: subtalkerSampling.temperature, topP: subtalkerSampling.topP, topK: subtalkerSampling.topK,
            minP: subtalkerSampling.minP, repetitionPenalty: 1.0, seed: subtalkerSampling.seed, reinsertsEOSAfterFiltering: false
        )
        let cpScale: Float = 1.0 / sqrt(Float(cfg.cpHeadDim))
        for passIdx in 0 ..< passCount {
            let sLen: UInt32 = (passIdx == 0) ? 2 : 1
            let pOff: UInt32 = (passIdx == 0) ? 0 : UInt32(passIdx + 1)
            pfCPQKs.append(Metal4TalkerEngine.TalkerQKNormRoPEKVParams(
                seqLen: sLen, numQHeads: UInt32(cfg.cpNumQHeads), numKVHeads: UInt32(cfg.cpNumKVHeads),
                headDim: UInt32(cfg.cpHeadDim), posOffset: pOff, ropeTheta: cfg.ropeTheta, rmsNormEps: cfg.rmsNormEps,
                kvCapacity: cpKVCap, kvKeep: 0, kvWindow: 0, flags: cpQKFlags, mropeH: 0, mropeW: 0
            ))
            pfCPSDPA.append(Metal4TalkerEngine.TalkerSDPAParams(
                seqLen: sLen, numQHeads: UInt32(cfg.cpNumQHeads), numKVHeads: UInt32(cfg.cpNumKVHeads),
                headDim: UInt32(cfg.cpHeadDim), posOffset: pOff, kvCapacity: cpKVCap, kvKeep: 0, kvWindow: 0,
                scale: cpScale, kvIsFP32: kvIsFP32
            ))
            pfCPFusedAttn.append(Metal4TalkerEngine.TalkerCPFusedAttnParams(
                seqLen: sLen, numQHeads: UInt32(cfg.cpNumQHeads), numKVHeads: UInt32(cfg.cpNumKVHeads),
                headDim: UInt32(cfg.cpHeadDim), posOffset: pOff, ropeTheta: cfg.ropeTheta, rmsNormEps: cfg.rmsNormEps,
                scale: cpScale, kvCapacity: cpKVCap, flags: cpQKFlags
            ))
            pfSampleList.append(engine.makeSampleParams(
                vocabSize: cfg.cpVocabSize, codecVocabSize: cfg.cpVocabSize, eosTokenId: 0xFFFF_FFFF,
                allowsEOS: false, suppressAboveCodec: false, sampling: cpCleanSampling,
                outCodeOffset: UInt32(1 + passIdx), updateSeenMask: false, computeIntrospect: false,
                stepCounter: UInt32(stepIndex), codebookIndex: UInt32(1 + passIdx)
            ))
        }
        let pfCPQKBuf = try engine.makeAlignedParamsBuffer(pfCPQKs, label: "BatchPf.CP.QK")
        let pfCPSDPABuf = try engine.makeAlignedParamsBuffer(pfCPSDPA, label: "BatchPf.CP.SDPA")
        let pfCPFusedAttnBuf = try engine.makeAlignedParamsBuffer(pfCPFusedAttn, label: "BatchPf.CP.FusedAttn")
        let pfSampleBuf = try engine.makeAlignedParamsBuffer(pfSampleList, label: "BatchPf.Sample")

        let codecIsF32: UInt32 = if case .dense(_, let f32) = engine.codecEmbedding.encoding, f32 { 2 } else { 0 }
        var pfEmbList: [Metal4TalkerEngine.TalkerEmbedBF16Params] = [
            Metal4TalkerEngine.TalkerEmbedBF16Params(count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.vocabSize), tokenIndexOffset: 0, dstRowOffset: 1, flags: codecIsF32),
            Metal4TalkerEngine.TalkerEmbedBF16Params(count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.vocabSize), tokenIndexOffset: 0, dstRowOffset: 0, flags: codecIsF32),
        ]
        for passIdx in 1 ..< passCount {
            let eF32: UInt32 = if case .dense(_, let f32) = engine.cpCodecEmbeddings[passIdx - 1].encoding, f32 { 2 } else { 0 }
            pfEmbList.append(Metal4TalkerEngine.TalkerEmbedBF16Params(
                count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize),
                tokenIndexOffset: UInt32(passIdx), dstRowOffset: 0, flags: eF32
            ))
        }
        for idx in 0 ..< passCount {
            let eF32: UInt32 = if case .dense(_, let f32) = engine.cpCodecEmbeddings[idx].encoding, f32 { 2 } else { 0 }
            pfEmbList.append(Metal4TalkerEngine.TalkerEmbedBF16Params(
                count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize),
                tokenIndexOffset: UInt32(1 + idx), dstRowOffset: 0, flags: eF32 | 1
            ))
        }
        let pfEmbBuf = try engine.makeAlignedParamsBuffer(pfEmbList, label: "BatchPf.Emb")
        let pfSumBuf = try runtime.makeConstantBuffer(
            Metal4TalkerEngine.TalkerSumCodecEmbedsParams(
                dim: UInt32(cfg.hiddenSize), numGroups: UInt32(cfg.numCodeGroups),
                talkerVocab: UInt32(cfg.vocabSize), cpVocab: UInt32(cfg.cpVocabSize),
                flags: engine.codecEmbedSumFlags
            ),
            label: "BatchPf.SumCodec"
        )
        tempBuffers.append(contentsOf: [pfLinBuf, pfNormBuf, pfQKBuf, pfSDPABuf, pfSwigluBuf, pfCPQKBuf, pfCPSDPABuf, pfCPFusedAttnBuf, pfSampleBuf, pfEmbBuf, pfSumBuf])

        var retained: [any MTLBuffer] = [engine.mapped.buffer] + scratchBuffers + talkerKCaches + talkerVCaches
        if let offsBuf = engine.codecEmbedTablePtrsBuf {
            retained.append(offsBuf)
        }

        let kvElemBytes = (cfg.kvCachePrecision == .fp32) ? 4 : 2
        let kvSlotByteOffset = UInt64(slot * kvCapacity * cfg.numKVHeads * cfg.headDim * kvElemBytes)
        let lastHiddenByteOff = (seqLen - 1) * cfg.hiddenSize * 4
        let linBase = pfLinBuf.gpuAddress
        let normBase = pfNormBuf.gpuAddress
        let seenAddr = seenMasksBuf.gpuAddress + UInt64(slot * seenMaskStride)

        try runtime.submitAndWait(temporaryBuffers: tempBuffers, retainedBuffers: retained) { encoder, args in
            // 1. 28 Talker layers writing directly into slot `slot`'s KV cache slice!
            for (lIdx, layer) in engine.talkerLayers.enumerated() {
                let offs = pfLayerOffs[lIdx]
                let kSliceAddr = talkerKCaches[lIdx].gpuAddress + kvSlotByteOffset
                let vSliceAddr = talkerVCaches[lIdx].gpuAddress + kvSlotByteOffset
                if lIdx > 0 {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                }
                engine.encodeRMSNorm(encoder, args, inBuf: tActA, norm: layer.inputNorm, outBuf: tActB, rows: seqLen, paramAddr: normBase + (layer.inputNorm.isBF16 ? 0 : 64))
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                engine.encodeLinear(encoder, args, inAddr: tActB.gpuAddress, w: layer.qProj, outBuf: tQ, rows: seqLen, paramAddr: linBase + offs.q)
                engine.encodeLinear(encoder, args, inAddr: tActB.gpuAddress, w: layer.kProj, outBuf: tK, rows: seqLen, paramAddr: linBase + offs.k)
                engine.encodeLinear(encoder, args, inAddr: tActB.gpuAddress, w: layer.vProj, outBuf: tV, rows: seqLen, paramAddr: linBase + offs.v)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tQ.gpuAddress, index: 0)
                args.setAddress(tK.gpuAddress, index: 1)
                args.setAddress(tV.gpuAddress, index: 2)
                args.setAddress(layer.qNorm.addr, index: 3)
                args.setAddress(layer.kNorm.addr, index: 4)
                args.setAddress(pos3DBuf.gpuAddress, index: 5)
                args.setAddress(kSliceAddr, index: 6)
                args.setAddress(vSliceAddr, index: 7)
                args.setAddress(pfQKBuf.gpuAddress, index: 8)
                encoder.setComputePipelineState(engine.qkNormRopeKVPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: cfg.numQHeads + cfg.numKVHeads, height: seqLen, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tQ.gpuAddress, index: 0)
                args.setAddress(kSliceAddr, index: 1)
                args.setAddress(vSliceAddr, index: 2)
                args.setAddress(tSDPA.gpuAddress, index: 3)
                args.setAddress(pfSDPABuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(engine.gqaSDPAPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: cfg.numQHeads, height: seqLen, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                engine.encodeLinear(encoder, args, inAddr: tSDPA.gpuAddress, w: layer.oProj, outBuf: tActA, resBuf: tActA, rows: seqLen, paramAddr: linBase + offs.o)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                engine.encodeRMSNorm(encoder, args, inBuf: tActA, norm: layer.postNorm, outBuf: tActB, rows: seqLen, paramAddr: normBase + (layer.postNorm.isBF16 ? 0 : 64))

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                if seqLen <= 4,
                   case .q4(let gw, let gs, let gb, let ggs) = layer.gateProj.encoding,
                   case .q4(let uw, let us, let ub, let ugs) = layer.upProj.encoding,
                   ggs == ugs, !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias {
                    args.setAddress(tActB.gpuAddress, index: 0)
                    args.setAddress(gw, index: 1)
                    args.setAddress(gs, index: 2)
                    args.setAddress(gb, index: 3)
                    args.setAddress(uw, index: 4)
                    args.setAddress(us, index: 5)
                    args.setAddress(ub, index: 6)
                    args.setAddress(tGate.gpuAddress, index: 7)
                    args.setAddress(linBase + offs.gate, index: 8)
                    encoder.setComputePipelineState(engine.q4GateUpSwigluPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (cfg.intermediateSize + 7) / 8, height: seqLen, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                } else {
                    engine.encodeLinear(encoder, args, inAddr: tActB.gpuAddress, w: layer.gateProj, outBuf: tGate, rows: seqLen, paramAddr: linBase + offs.gate)
                    engine.encodeLinear(encoder, args, inAddr: tActB.gpuAddress, w: layer.upProj, outBuf: tUp, rows: seqLen, paramAddr: linBase + offs.up)
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    let total = seqLen * cfg.intermediateSize
                    args.setAddress(tGate.gpuAddress, index: 0)
                    args.setAddress(tUp.gpuAddress, index: 1)
                    args.setAddress(tGate.gpuAddress, index: 2)
                    args.setAddress(pfSwigluBuf.gpuAddress, index: 3)
                    encoder.setComputePipelineState(engine.swigluPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (total + 255) / 256, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                }

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                engine.encodeLinear(encoder, args, inAddr: tGate.gpuAddress, w: layer.downProj, outBuf: tActA, resBuf: tActA, rows: seqLen, paramAddr: linBase + offs.down)
            }

            // Final Talker RMSNorm -> tActB, blit last hidden -> cpEmbedInBuf[0], run codec_head -> logitsBuf
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            engine.encodeRMSNorm(encoder, args, inBuf: tActA, norm: engine.talkerNorm, outBuf: tActB, rows: seqLen, paramAddr: normBase + (engine.talkerNorm.isBF16 ? 0 : 64))

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: [.blit, .dispatch], visibilityOptions: .device)
            encoder.copy(sourceBuffer: tActB, sourceOffset: lastHiddenByteOff, destinationBuffer: cpEmbedInBuf, destinationOffset: 0, size: cfg.hiddenSize * 4)
            engine.encodeLinear(encoder, args, inAddr: tActB.gpuAddress + UInt64(lastHiddenByteOff), w: engine.codecHead, outBuf: logitsBuf, rows: 1, paramAddr: linBase + pfHeadOff)

            // 2. Sample Talker code_0 -> codesOutBuf[0]
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(logitsBuf.gpuAddress, index: 0)
            args.setAddress(seenAddr, index: 1)
            args.setAddress(codesOutBuf.gpuAddress, index: 2)
            args.setAddress(introspectOutBuf.gpuAddress, index: 3)
            args.setAddress(pfSampleBuf.gpuAddress, index: 4)
            encoder.setComputePipelineState(engine.samplePipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

            // 3. Single-slot 15-pass CodePredictor + sum_codec_embeds -> stagedCodecOutBuf[0]
            encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .dispatch, visibilityOptions: .device)
            let useFusedSum = (engine.codecEmbedTablePtrsBuf != nil)
            args.setAddress(codesOutBuf.gpuAddress, index: 0)
            args.setAddress(denseAddr(engine.codecEmbedding), index: 1)
            args.setAddress(cpEmbedInBuf.gpuAddress, index: 2)
            args.setAddress(pfEmbBuf.gpuAddress, index: 3)
            encoder.setComputePipelineState(engine.embedDensePipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            if !useFusedSum {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(codesOutBuf.gpuAddress, index: 0)
                args.setAddress(denseAddr(engine.codecEmbedding), index: 1)
                args.setAddress(stagedCodecOutBuf.gpuAddress, index: 2)
                args.setAddress(pfEmbBuf.gpuAddress + 64, index: 3)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }

            let cpGQARatio = cfg.cpNumQHeads / cfg.cpNumKVHeads
            let canFuseCPAttn = (cpGQARatio >= 1 && cpGQARatio <= 8)
            for passIdx in 0 ..< passCount {
                let sLen = (passIdx == 0) ? 2 : 1
                let cOffs = (passIdx == 0) ? pfCPOffs0 : pfCPOffs1
                let cpNormBase: UInt64 = normBase + ((passIdx == 0) ? 128 : 256)
                if let mtp = engine.mtpProjection {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeLinear(encoder, args, inAddr: cpEmbedInBuf.gpuAddress, w: mtp, outBuf: cpActA, rows: sLen, paramAddr: linBase + ((passIdx == 0) ? pfMTP0Off : pfMTP1Off))
                } else if passIdx == 0 {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                    encoder.copy(sourceBuffer: cpEmbedInBuf, sourceOffset: 0, destinationBuffer: cpActA, destinationOffset: 0, size: sLen * cfg.cpHiddenSize * 4)
                }
                for (lIdx, layer) in engine.cpLayers.enumerated() {
                    let offs = cOffs[lIdx]
                    if lIdx == 0 && passIdx == 0 && engine.mtpProjection == nil {
                        encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    } else {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    }
                    engine.encodeRMSNorm(encoder, args, inBuf: cpActA, norm: layer.inputNorm, outBuf: cpActB, rows: sLen, paramAddr: cpNormBase + (layer.inputNorm.isBF16 ? 0 : 64))
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeLinear(encoder, args, inAddr: cpActB.gpuAddress, w: layer.qProj, outBuf: cpQBuf, rows: sLen, paramAddr: linBase + offs.q)
                    engine.encodeLinear(encoder, args, inAddr: cpActB.gpuAddress, w: layer.kProj, outBuf: cpKBuf, rows: sLen, paramAddr: linBase + offs.k)
                    engine.encodeLinear(encoder, args, inAddr: cpActB.gpuAddress, w: layer.vProj, outBuf: cpVBuf, rows: sLen, paramAddr: linBase + offs.v)

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    if canFuseCPAttn {
                        args.setAddress(cpQBuf.gpuAddress, index: 0)
                        args.setAddress(cpKBuf.gpuAddress, index: 1)
                        args.setAddress(cpVBuf.gpuAddress, index: 2)
                        args.setAddress(layer.qNorm.addr, index: 3)
                        args.setAddress(layer.kNorm.addr, index: 4)
                        args.setAddress(cpKCaches[lIdx].gpuAddress, index: 5)
                        args.setAddress(cpVCaches[lIdx].gpuAddress, index: 6)
                        args.setAddress(cpSDPABuf.gpuAddress, index: 7)
                        args.setAddress(pfCPFusedAttnBuf.gpuAddress + UInt64(passIdx * 64), index: 8)
                        encoder.setComputePipelineState(engine.cpFusedAttnPipe)
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: cfg.cpNumKVHeads, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32 * cpGQARatio, height: 1, depth: 1))
                    } else {
                        args.setAddress(cpQBuf.gpuAddress, index: 0)
                        args.setAddress(cpKBuf.gpuAddress, index: 1)
                        args.setAddress(cpVBuf.gpuAddress, index: 2)
                        args.setAddress(layer.qNorm.addr, index: 3)
                        args.setAddress(layer.kNorm.addr, index: 4)
                        args.setAddress(codesOutBuf.gpuAddress, index: 5)
                        args.setAddress(cpKCaches[lIdx].gpuAddress, index: 6)
                        args.setAddress(cpVCaches[lIdx].gpuAddress, index: 7)
                        args.setAddress(pfCPQKBuf.gpuAddress + UInt64(passIdx * 64), index: 8)
                        encoder.setComputePipelineState(engine.qkNormRopeKVPipe)
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: cfg.cpNumQHeads + cfg.cpNumKVHeads, height: sLen, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))

                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        args.setAddress(cpQBuf.gpuAddress, index: 0)
                        args.setAddress(cpKCaches[lIdx].gpuAddress, index: 1)
                        args.setAddress(cpVCaches[lIdx].gpuAddress, index: 2)
                        args.setAddress(cpSDPABuf.gpuAddress, index: 3)
                        args.setAddress(pfCPSDPABuf.gpuAddress + UInt64(passIdx * 64), index: 4)
                        encoder.setComputePipelineState(engine.gqaSDPAPipe)
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: cfg.cpNumQHeads, height: sLen, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                    }

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeLinear(encoder, args, inAddr: cpSDPABuf.gpuAddress, w: layer.oProj, outBuf: cpActA, resBuf: cpActA, rows: sLen, paramAddr: linBase + offs.o)

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeRMSNorm(encoder, args, inBuf: cpActA, norm: layer.postNorm, outBuf: cpActB, rows: sLen, paramAddr: cpNormBase + (layer.postNorm.isBF16 ? 0 : 64))

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    if case .q4(let gw, let gs, let gb, let ggs) = layer.gateProj.encoding,
                       case .q4(let uw, let us, let ub, let ugs) = layer.upProj.encoding,
                       ggs == ugs, !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias {
                        args.setAddress(cpActB.gpuAddress, index: 0)
                        args.setAddress(gw, index: 1)
                        args.setAddress(gs, index: 2)
                        args.setAddress(gb, index: 3)
                        args.setAddress(uw, index: 4)
                        args.setAddress(us, index: 5)
                        args.setAddress(ub, index: 6)
                        args.setAddress(cpGateBuf.gpuAddress, index: 7)
                        args.setAddress(linBase + offs.gate, index: 8)
                        encoder.setComputePipelineState(engine.q4GateUpSwigluPipe)
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (cfg.cpIntermediateSize + 7) / 8, height: sLen, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                    } else {
                        engine.encodeLinear(encoder, args, inAddr: cpActB.gpuAddress, w: layer.gateProj, outBuf: cpGateBuf, rows: sLen, paramAddr: linBase + offs.gate)
                        engine.encodeLinear(encoder, args, inAddr: cpActB.gpuAddress, w: layer.upProj, outBuf: cpUpBuf, rows: sLen, paramAddr: linBase + offs.up)
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        let total = sLen * cfg.cpIntermediateSize
                        args.setAddress(cpGateBuf.gpuAddress, index: 0)
                        args.setAddress(cpUpBuf.gpuAddress, index: 1)
                        args.setAddress(cpGateBuf.gpuAddress, index: 2)
                        args.setAddress(pfSwigluBuf.gpuAddress + UInt64((passIdx == 0 ? 1 : 2) * 64), index: 3)
                        encoder.setComputePipelineState(engine.swigluPipe)
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (total + 255) / 256, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                    }

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeLinear(encoder, args, inAddr: cpGateBuf.gpuAddress, w: layer.downProj, outBuf: cpActA, resBuf: cpActA, rows: sLen, paramAddr: linBase + offs.down)
                }

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                engine.encodeRMSNorm(encoder, args, inBuf: cpActA, norm: engine.cpNorm, outBuf: cpActB, rows: sLen, paramAddr: cpNormBase + (engine.cpNorm.isBF16 ? 0 : 64))
                let lastCPByteOff = UInt64((sLen - 1) * cfg.cpHiddenSize * 4)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                engine.encodeLinear(encoder, args, inAddr: cpActB.gpuAddress + lastCPByteOff, w: engine.cpLMHeads[passIdx], outBuf: cpLogitsBuf, rows: 1, paramAddr: linBase + pfLMOffs[passIdx])

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(cpLogitsBuf.gpuAddress, index: 0)
                args.setAddress(seenAddr, index: 1)
                args.setAddress(codesOutBuf.gpuAddress, index: 2)
                args.setAddress(introspectOutBuf.gpuAddress, index: 3)
                args.setAddress(pfSampleBuf.gpuAddress + UInt64((1 + passIdx) * 64), index: 4)
                if passIdx + 1 < passCount {
                    let nextEmb = denseInfo(engine.cpCodecEmbeddings[passIdx])
                    let nextDst = (engine.mtpProjection == nil) ? cpActA.gpuAddress : cpEmbedInBuf.gpuAddress
                    args.setAddress(nextEmb.addr, index: 5)
                    args.setAddress(nextDst, index: 6)
                    args.setAddress(cpSampleEmbedParamBuf.gpuAddress + UInt64(nextEmb.isF32 ? 64 : 0), index: 7)
                    encoder.setComputePipelineState(engine.cpSampleAndEmbedPipe)
                } else {
                    encoder.setComputePipelineState(engine.samplePipe)
                }
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }

            if let offsBuf = engine.codecEmbedTablePtrsBuf {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(codesOutBuf.gpuAddress, index: 0)
                args.setAddress(engine.mapped.buffer.gpuAddress, index: 1)
                args.setAddress(offsBuf.gpuAddress, index: 2)
                args.setAddress(stagedCodecOutBuf.gpuAddress, index: 3)
                args.setAddress(pfSumBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(engine.sumCodecEmbedsPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            } else {
                for idx in 0 ..< passCount {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(codesOutBuf.gpuAddress, index: 0)
                    args.setAddress(denseAddr(engine.cpCodecEmbeddings[idx]), index: 1)
                    args.setAddress(stagedCodecOutBuf.gpuAddress, index: 2)
                    args.setAddress(pfEmbBuf.gpuAddress + UInt64((2 + (passCount - 1) + idx) * 64), index: 3)
                    encoder.setComputePipelineState(engine.embedDensePipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                }
            }
        }

        var codes = [Int32](repeating: 0, count: cfg.numCodeGroups)
        codes.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress { _ = unsafe memcpy(base, codesOutBuf.contents(), cfg.numCodeGroups * 4) }
        }
        var introspect = [Float](repeating: 0, count: 2)
        introspect.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress { _ = unsafe memcpy(base, introspectOutBuf.contents(), 8) }
        }
        guard introspect[0].isFinite, introspect[1].isFinite else {
            throw Metal4Error.gpuExecutionFailed("Batch prefill slot \(slot) produced non-finite logits.")
        }
        guard codes[0] >= 0 && Int(codes[0]) < cfg.vocabSize else {
            throw Metal4Error.gpuExecutionFailed("Batch prefill slot \(slot) produced invalid token \(codes[0]).")
        }
        for q in 1 ..< cfg.numCodeGroups {
            guard codes[q] >= 0 && Int(codes[q]) < cfg.cpVocabSize else {
                throw Metal4Error.gpuExecutionFailed("Batch prefill slot \(slot) CP codebook \(q) invalid token \(codes[q]).")
            }
        }

        // Commit slot state atomically after full validation!
        _ = unsafe memcpy(committedCodecBufs[slot].contents(), stagedCodecOutBuf.contents(), cfg.hiddenSize * 4)
        unsafe seenMasksBuf.contents().storeBytes(of: UInt8(1), toByteOffset: slot * seenMaskStride + Int(codes[0]), as: UInt8.self)
        slotOffsets[slot] = seqLen
        hasValidNextCodecEmbed[slot] = true

        return Metal4TalkerEngine.FrameResult(
            codes: codes,
            isEOS: Int(codes[0]) == cfg.codecEosTokenId,
            entropy: introspect[0],
            eosProbability: introspect[1]
        )
    }

    // MARK: - Weight-Sharing B = 1..4 Parallel Batched Decode Step

    /// Advances all active slots in `inputs` (`inputs.count == batchSize`) by 1 full 16-codebook
    /// audio frame inside ONE single Metal 4 command buffer, reading weights ONCE from DRAM!
    public func decodeBatchStep(inputs: [RowDecodeInput]) throws -> [Metal4TalkerEngine.FrameResult?] {
        try decodeBatchStep(inputs: inputs, trimInactivePrefix: false)
    }

    func decodeBatchStep(
        inputs: [RowDecodeInput],
        trimInactivePrefix: Bool,
        onRows: ((_ live: Int, _ span: Int) -> Void)? = nil
    ) throws -> [Metal4TalkerEngine.FrameResult?] {
        let cfg = engine.configuration
        let runtime = engine.runtime
        guard inputs.count == batchSize else {
            throw Metal4Error.invalidInput("decodeBatchStep requires \(batchSize) inputs (got \(inputs.count)).")
        }

        var activeMask: UInt32 = 0
        var highestActiveSlot = -1
        var maxRequiredSlots = 0
        for b in 0 ..< batchSize {
            let row = inputs[b]
            guard row.isActive else { continue }
            guard hasValidNextCodecEmbed[b] else {
                throw Metal4Error.invalidInput("Batch slot \(b) must be prefilled before decodeBatchStep.")
            }
            guard row.nextTextEmbed.count == cfg.hiddenSize, row.nextTextEmbed.allSatisfy(\.isFinite) else {
                throw Metal4Error.invalidInput("Batch slot \(b) nextTextEmbed must have \(cfg.hiddenSize) finite floats.")
            }
            try engine.validateSampling(row.talkerSampling)
            try engine.validateSampling(row.subtalkerSampling)
            guard row.stepIndex >= 0 && row.stepIndex <= Int(UInt32.max) else {
                throw Metal4Error.invalidInput("Batch slot \(b) stepIndex must be in 0...UInt32.max.")
            }
            let nextTotal = slotOffsets[b] + 1
            guard nextTotal <= cfg.maxPositionEmbeddings else {
                throw Metal4Error.invalidInput("Batch slot \(b) exceeded maxPositionEmbeddings (\(cfg.maxPositionEmbeddings)).")
            }
            activeMask |= (1 << UInt32(b))
            highestActiveSlot = b
            maxRequiredSlots = max(maxRequiredSlots, nextTotal)
        }
        guard activeMask != 0, highestActiveSlot >= 0 else {
            throw Metal4Error.invalidInput("decodeBatchStep requires at least one active slot.")
        }
        // Bound dispatches to a contiguous interval. Scratch rows, per-step CP caches and
        // masks start at zero. Talker history and committed state stay in their original slots.
        // Interior gaps keep their mask and can resume on a later step.
        let first = trimInactivePrefix ? activeMask.trailingZeroBitCount : 0
        let slots = first ... highestActiveSlot
        let activeSpan = slots.count
        activeMask >>= first
        let span = spanParams[activeSpan - 1]

        try runtime.requireIdle()

        wake()
        try ensureKVCapacity(requiredSlots: maxRequiredSlots)
        let kvElemBytes = (cfg.kvCachePrecision == .fp32) ? 4 : 2
        let kvByteOffset = UInt64(first * kvCapacity * cfg.numKVHeads * cfg.headDim * kvElemBytes)
        let seenAddr = seenMasksBuf.gpuAddress + UInt64(first * seenMaskStride)

        // Stage per-slot committed codec embeddings and next text embeddings (<= 32 KB total).
        let rowBytes = cfg.hiddenSize * 4
        for slot in slots {
            let b = slot - first
            let dstCodec = unsafe stagedCodecInBuf.contents().advanced(by: b * rowBytes)
            let dstText = unsafe nextTextInBuf.contents().advanced(by: b * rowBytes)
            if inputs[slot].isActive {
                _ = unsafe memcpy(dstCodec, committedCodecBufs[slot].contents(), rowBytes)
                inputs[slot].nextTextEmbed.withUnsafeBytes { src in
                    if let base = src.baseAddress { _ = unsafe memcpy(dstText, base, rowBytes) }
                }
            } else {
                _ = unsafe memset(dstCodec, 0, rowBytes)
                _ = unsafe memset(dstText, 0, rowBytes)
            }
        }

        // Update persistent per-step Talker & CP param buffers (zero allocations!).
        let (kvKeep, kvWindow): (UInt32, UInt32) = switch cacheMode {
        case .linear: (0, 0)
        case .rotating(let keep, let window): (UInt32(keep), UInt32(window))
        }
        let kvIsFP32: UInt32 = (cfg.kvCachePrecision == .fp32) ? 1 : 0
        var tQKFlags: UInt32 = engine.talkerLayers[0].qNorm.isBF16 ? 1 : 0
        if kvIsFP32 != 0 { tQKFlags |= 4 }
        let p0 = UInt32(slotOffsets[first])
        let p1 = UInt32(activeSpan > 1 ? slotOffsets[first + 1] : 0)
        let p2 = UInt32(activeSpan > 2 ? slotOffsets[first + 2] : 0)
        let p3 = UInt32(activeSpan > 3 ? slotOffsets[first + 3] : 0)

        let tQKP = TalkerBatchQKNormRoPEKVParams(
            batchSize: UInt32(activeSpan), seqPerRow: 1, numQHeads: UInt32(cfg.numQHeads),
            numKVHeads: UInt32(cfg.numKVHeads), headDim: UInt32(cfg.headDim),
            ropeTheta: cfg.ropeTheta, rmsNormEps: cfg.rmsNormEps, kvCapacity: UInt32(kvCapacity),
            kvKeep: kvKeep, kvWindow: kvWindow, flags: tQKFlags, activeMask: activeMask,
            pos0: p0, pos1: p1, pos2: p2, pos3: p3
        )
        storeStruct(tQKP, into: talkerQKParamBuf, byteOffset: 0)

        let tSDPAP = TalkerBatchSDPAParams(
            batchSize: UInt32(activeSpan), seqPerRow: 1, numQHeads: UInt32(cfg.numQHeads),
            numKVHeads: UInt32(cfg.numKVHeads), headDim: UInt32(cfg.headDim),
            kvCapacity: UInt32(kvCapacity), kvKeep: kvKeep, kvWindow: kvWindow,
            scale: 1.0 / sqrt(Float(cfg.headDim)), kvIsFP32: kvIsFP32, activeMask: activeMask,
            reserved: 0, pos0: p0, pos1: p1, pos2: p2, pos3: p3
        )
        storeStruct(tSDPAP, into: talkerSDPAParamBuf, byteOffset: 0)

        let tMeta = TalkerBatchSampleMeta(
            batchSize: UInt32(activeSpan), activeMask: activeMask,
            codeGroupStride: UInt32(cfg.numCodeGroups), seenMaskStride: UInt32(seenMaskStride)
        )
        storeStruct(tMeta, into: talkerSampleMetaBuf, byteOffset: 0)
        storeStruct(tMeta, into: cpSampleMetaBuf, byteOffset: 0)

        for b in 0 ..< activeSpan {
            let row = inputs[first + b]
            let sp = engine.makeSampleParams(
                vocabSize: cfg.vocabSize,
                codecVocabSize: cfg.codecVocabSize,
                eosTokenId: UInt32(cfg.codecEosTokenId),
                allowsEOS: row.isActive ? row.allowsEOS : false,
                suppressAboveCodec: true,
                sampling: row.isActive ? row.talkerSampling : .greedy(),
                outCodeOffset: 0,
                updateSeenMask: false,
                computeIntrospect: true,
                stepCounter: row.isActive ? UInt32(row.stepIndex) : 0,
                codebookIndex: 0
            )
            storeStruct(sp, into: talkerSampleSlotsBuf, byteOffset: b * 64)
        }

        let passCount = cfg.numCodeGroups - 1
        let cpKVCap = UInt32(cfg.numCodeGroups + 1)
        let cpGQARatio = cfg.cpNumQHeads / cfg.cpNumKVHeads
        let canFuseCPAttn = (cpGQARatio >= 1 && cpGQARatio <= 8)
        let cpScale: Float = 1.0 / sqrt(Float(cfg.cpHeadDim))
        var cpQKFlags: UInt32 = engine.cpLayers[0].qNorm.isBF16 ? 1 : 0
        if kvIsFP32 != 0 { cpQKFlags |= 4 }
        for passIdx in 0 ..< passCount {
            let sLen: UInt32 = (passIdx == 0) ? 2 : 1
            let pOff: UInt32 = (passIdx == 0) ? 0 : UInt32(passIdx + 1)
            if canFuseCPAttn {
                let cf = TalkerBatchCPFusedAttnParams(
                    batchSize: UInt32(activeSpan), seqPerRow: sLen, numQHeads: UInt32(cfg.cpNumQHeads),
                    numKVHeads: UInt32(cfg.cpNumKVHeads), headDim: UInt32(cfg.cpHeadDim),
                    ropeTheta: cfg.ropeTheta, rmsNormEps: cfg.rmsNormEps, scale: cpScale,
                    kvCapacity: cpKVCap, flags: cpQKFlags, activeMask: activeMask, reserved: 0,
                    pos0: pOff, pos1: pOff, pos2: pOff, pos3: pOff
                )
                storeStruct(cf, into: cpFusedAttnParamBuf, byteOffset: passIdx * 64)
            } else {
                let cq = TalkerBatchQKNormRoPEKVParams(
                    batchSize: UInt32(activeSpan), seqPerRow: sLen, numQHeads: UInt32(cfg.cpNumQHeads),
                    numKVHeads: UInt32(cfg.cpNumKVHeads), headDim: UInt32(cfg.cpHeadDim),
                    ropeTheta: cfg.ropeTheta, rmsNormEps: cfg.rmsNormEps, kvCapacity: cpKVCap,
                    kvKeep: 0, kvWindow: 0, flags: cpQKFlags, activeMask: activeMask,
                    pos0: pOff, pos1: pOff, pos2: pOff, pos3: pOff
                )
                storeStruct(cq, into: cpQKParamBuf, byteOffset: passIdx * 64)
                let cs = TalkerBatchSDPAParams(
                    batchSize: UInt32(activeSpan), seqPerRow: sLen, numQHeads: UInt32(cfg.cpNumQHeads),
                    numKVHeads: UInt32(cfg.cpNumKVHeads), headDim: UInt32(cfg.cpHeadDim),
                    kvCapacity: cpKVCap, kvKeep: 0, kvWindow: 0, scale: cpScale,
                    kvIsFP32: kvIsFP32, activeMask: activeMask, reserved: 0,
                    pos0: pOff, pos1: pOff, pos2: pOff, pos3: pOff
                )
                storeStruct(cs, into: cpSDPAParamBuf, byteOffset: passIdx * 64)
            }

            for b in 0 ..< activeSpan {
                let row = inputs[first + b]
                let cpSamp: Metal4TalkerEngine.SamplingConfig = if row.isActive {
                    Metal4TalkerEngine.SamplingConfig(
                        temperature: row.subtalkerSampling.temperature, topP: row.subtalkerSampling.topP,
                        topK: row.subtalkerSampling.topK, minP: row.subtalkerSampling.minP,
                        repetitionPenalty: 1.0, seed: row.subtalkerSampling.seed, reinsertsEOSAfterFiltering: false
                    )
                } else {
                    .greedy()
                }
                let sp = engine.makeSampleParams(
                    vocabSize: cfg.cpVocabSize, codecVocabSize: cfg.cpVocabSize, eosTokenId: 0xFFFF_FFFF,
                    allowsEOS: false, suppressAboveCodec: false, sampling: cpSamp,
                    outCodeOffset: UInt32(1 + passIdx), updateSeenMask: false, computeIntrospect: false,
                    stepCounter: row.isActive ? UInt32(row.stepIndex) : 0, codebookIndex: UInt32(1 + passIdx)
                )
                storeStruct(sp, into: cpSampleSlotsBuf, byteOffset: (passIdx * batchSize + b) * 64)
            }
        }

        let sumP = Metal4TalkerEngine.TalkerBatchSumCodecEmbedsParams(
            batchSize: UInt32(activeSpan), dim: UInt32(cfg.hiddenSize), numGroups: UInt32(cfg.numCodeGroups),
            talkerVocab: UInt32(cfg.vocabSize), cpVocab: UInt32(cfg.cpVocabSize),
            flags: engine.codecEmbedSumFlags, activeMask: activeMask
        )
        storeStruct(sumP, into: batchSumCodecParamBuf, byteOffset: 0)

        var rotatingWrappedSlots: [Int] = []
        if case .rotating(let keep, let window) = cacheMode {
            for slot in slots where inputs[slot].isActive && (slotOffsets[slot] + 1) > (keep + window) {
                rotatingWrappedSlots.append(slot)
            }
        }

        var retained: [any MTLBuffer] = [engine.mapped.buffer] + scratchBuffers + talkerKCaches + talkerVCaches
        if let offsBuf = engine.codecEmbedTablePtrsBuf {
            retained.append(offsBuf)
        }

        var didAttemptSubmit = false
        do {
            didAttemptSubmit = true
            try runtime.submitAndWait(temporaryBuffers: [], retainedBuffers: retained) { encoder, args in
                // Step 0: Assemble actA = nextTextInBuf + stagedCodecInBuf across activeSpan rows!
                args.setAddress(nextTextInBuf.gpuAddress, index: 0)
                args.setAddress(stagedCodecInBuf.gpuAddress, index: 1)
                args.setAddress(actA.gpuAddress, index: 2)
                args.setAddress(span.vecAddCountBuf.gpuAddress, index: 3)
                encoder.setComputePipelineState(engine.vecAddPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (activeSpan * cfg.hiddenSize + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // Step 1: 28 Talker layers reading every weight matrix ONCE across activeSpan rows!
                let tLinBase = span.talkerLinParamBuf.gpuAddress
                let tNormBase = span.talkerNormParamBuf.gpuAddress
                for (lIdx, layer) in engine.talkerLayers.enumerated() {
                    let offs = span.talkerLayerOffs[lIdx]
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeRMSNorm(encoder, args, inBuf: actA, norm: layer.inputNorm, outBuf: actB, rows: activeSpan, paramAddr: tNormBase + (layer.inputNorm.isBF16 ? 0 : 64))

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeBatchQKV(
                        encoder, args, inBuf: actB, layer: layer, qBuf: qBuf, kBuf: kBuf, vBuf: vBuf,
                        rows: activeSpan, fusedParamAddr: span.talkerFusedQKVParamBuf.gpuAddress + UInt64(lIdx * 64),
                        qParamAddr: tLinBase + offs.q, kParamAddr: tLinBase + offs.k, vParamAddr: tLinBase + offs.v
                    )

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(qBuf.gpuAddress, index: 0)
                    args.setAddress(kBuf.gpuAddress, index: 1)
                    args.setAddress(vBuf.gpuAddress, index: 2)
                    args.setAddress(layer.qNorm.addr, index: 3)
                    args.setAddress(layer.kNorm.addr, index: 4)
                    args.setAddress(talkerKCaches[lIdx].gpuAddress + kvByteOffset, index: 5)
                    args.setAddress(talkerVCaches[lIdx].gpuAddress + kvByteOffset, index: 6)
                    args.setAddress(talkerQKParamBuf.gpuAddress, index: 7)
                    encoder.setComputePipelineState(batchQKNormRopeKVPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: cfg.numQHeads + cfg.numKVHeads, height: 1, depth: activeSpan),
                        threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                    )

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(qBuf.gpuAddress, index: 0)
                    args.setAddress(talkerKCaches[lIdx].gpuAddress + kvByteOffset, index: 1)
                    args.setAddress(talkerVCaches[lIdx].gpuAddress + kvByteOffset, index: 2)
                    args.setAddress(sdpaBuf.gpuAddress, index: 3)
                    args.setAddress(talkerSDPAParamBuf.gpuAddress, index: 4)
                    encoder.setComputePipelineState(batchGQASDPADecodePipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: cfg.numQHeads, height: 1, depth: activeSpan),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeBatchLinear(encoder, args, inAddr: sdpaBuf.gpuAddress, w: layer.oProj, outBuf: actA, resBuf: actA, rows: activeSpan, paramAddr: tLinBase + offs.o)

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeRMSNorm(encoder, args, inBuf: actA, norm: layer.postNorm, outBuf: actB, rows: activeSpan, paramAddr: tNormBase + (layer.postNorm.isBF16 ? 0 : 64))

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeBatchMLP(
                        encoder, args, inBuf: actB, layer: layer, gateBuf: mlpGateBuf, upBuf: mlpUpBuf,
                        rows: activeSpan, gateParamAddr: tLinBase + offs.gate, upParamAddr: tLinBase + offs.up,
                        swigluCountAddr: span.talkerSwigluCntBuf.gpuAddress
                    )

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeBatchLinear(encoder, args, inAddr: mlpGateBuf.gpuAddress, w: layer.downProj, outBuf: actA, resBuf: actA, rows: activeSpan, paramAddr: tLinBase + offs.down)
                }

                // Final Talker RMSNorm -> actB, copy actB[b] -> cpEmbedInBuf[2*b], run codec_head -> logitsBuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                engine.encodeRMSNorm(encoder, args, inBuf: actA, norm: engine.talkerNorm, outBuf: actB, rows: activeSpan, paramAddr: tNormBase + (engine.talkerNorm.isBF16 ? 0 : 64))

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: [.blit, .dispatch], visibilityOptions: .device)
                for b in 0 ..< activeSpan {
                    encoder.copy(
                        sourceBuffer: actB,
                        sourceOffset: b * rowBytes,
                        destinationBuffer: cpEmbedInBuf,
                        destinationOffset: (2 * b) * rowBytes,
                        size: rowBytes
                    )
                }
                encodeBatchLinear(encoder, args, inAddr: actB.gpuAddress, w: engine.codecHead, outBuf: logitsBuf, rows: activeSpan, paramAddr: span.codecHeadParamAddr)

                // Step 2: Batched Talker sampling + AQ-04 introspection (activeSpan threadgroups)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(logitsBuf.gpuAddress, index: 0)
                args.setAddress(seenAddr, index: 1)
                args.setAddress(codesOutBuf.gpuAddress, index: 2)
                args.setAddress(introspectOutBuf.gpuAddress, index: 3)
                args.setAddress(talkerSampleSlotsBuf.gpuAddress, index: 4)
                args.setAddress(talkerSampleMetaBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(batchSamplePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: activeSpan, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // Step 3: All 15 CodePredictor passes sharing weights across activeSpan slots!
                encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .dispatch, visibilityOptions: .device)
                let cpLinBase = span.cpLinParamBuf.gpuAddress
                let cpNormBase = span.cpNormParamBuf.gpuAddress
                let cpEmbBase = span.cpEmbedParamBuf.gpuAddress
                let useFusedSum = (engine.codecEmbedTablePtrsBuf != nil)

                // Embed code_0[b] -> cpEmbedInBuf[2*b + 1]
                args.setAddress(codesOutBuf.gpuAddress, index: 0)
                args.setAddress(denseAddr(engine.codecEmbedding), index: 1)
                args.setAddress(cpEmbedInBuf.gpuAddress, index: 2)
                args.setAddress(cpEmbBase + span.cpEmbedCode0CP0Off, index: 3)
                encoder.setComputePipelineState(engine.batchEmbedDensePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: activeSpan, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
                if !useFusedSum {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(codesOutBuf.gpuAddress, index: 0)
                    args.setAddress(denseAddr(engine.codecEmbedding), index: 1)
                    args.setAddress(stagedCodecOutBuf.gpuAddress, index: 2)
                    args.setAddress(cpEmbBase + span.cpEmbedCode0NextOff, index: 3)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: activeSpan, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                }

                for passIdx in 0 ..< passCount {
                    let seqPerRow = (passIdx == 0) ? 2 : 1
                    let totalRows = seqPerRow * activeSpan
                    let layerOffs = (passIdx == 0) ? span.cpLayerPass0Offs : span.cpLayerPass1Offs
                    let normRowBase: UInt64 = (passIdx == 0) ? 0 : 128
                    let swigluCntAddr = span.cpSwigluCntBuf.gpuAddress + UInt64((passIdx == 0 ? 0 : 1) * 64)

                    if let mtp = engine.mtpProjection {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        encodeBatchLinear(
                            encoder, args, inAddr: cpEmbedInBuf.gpuAddress, w: mtp, outBuf: cpActA,
                            rows: totalRows, paramAddr: cpLinBase + ((passIdx == 0) ? span.cpMTPPass0Off : span.cpMTPPass1Off)
                        )
                    } else if passIdx == 0 {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                        encoder.copy(sourceBuffer: cpEmbedInBuf, sourceOffset: 0, destinationBuffer: cpActA, destinationOffset: 0, size: totalRows * cfg.cpHiddenSize * 4)
                    }

                    for (lIdx, layer) in engine.cpLayers.enumerated() {
                        let offs = layerOffs[lIdx]
                        if lIdx == 0 && passIdx == 0 && engine.mtpProjection == nil {
                            encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        } else {
                            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        }
                        engine.encodeRMSNorm(encoder, args, inBuf: cpActA, norm: layer.inputNorm, outBuf: cpActB, rows: totalRows, paramAddr: cpNormBase + normRowBase + (layer.inputNorm.isBF16 ? 0 : 64))

                        let cpFusedBase = (passIdx == 0) ? 0 : engine.cpLayers.count
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        encodeBatchQKV(
                            encoder, args, inBuf: cpActB, layer: layer, qBuf: cpQBuf, kBuf: cpKBuf, vBuf: cpVBuf,
                            rows: totalRows, fusedParamAddr: span.cpFusedQKVParamBuf.gpuAddress + UInt64((cpFusedBase + lIdx) * 64),
                            qParamAddr: cpLinBase + offs.q, kParamAddr: cpLinBase + offs.k, vParamAddr: cpLinBase + offs.v
                        )

                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        if canFuseCPAttn {
                            args.setAddress(cpQBuf.gpuAddress, index: 0)
                            args.setAddress(cpKBuf.gpuAddress, index: 1)
                            args.setAddress(cpVBuf.gpuAddress, index: 2)
                            args.setAddress(layer.qNorm.addr, index: 3)
                            args.setAddress(layer.kNorm.addr, index: 4)
                            args.setAddress(cpKCaches[lIdx].gpuAddress, index: 5)
                            args.setAddress(cpVCaches[lIdx].gpuAddress, index: 6)
                            args.setAddress(cpSDPABuf.gpuAddress, index: 7)
                            args.setAddress(cpFusedAttnParamBuf.gpuAddress + UInt64(passIdx * 64), index: 8)
                            encoder.setComputePipelineState(batchCPFusedAttnPipe)
                            encoder.setArgumentTable(args)
                            encoder.dispatchThreadgroups(
                                threadgroupsPerGrid: MTLSize(width: cfg.cpNumKVHeads, height: 1, depth: activeSpan),
                                threadsPerThreadgroup: MTLSize(width: 32 * cpGQARatio, height: 1, depth: 1)
                            )
                        } else {
                            args.setAddress(cpQBuf.gpuAddress, index: 0)
                            args.setAddress(cpKBuf.gpuAddress, index: 1)
                            args.setAddress(cpVBuf.gpuAddress, index: 2)
                            args.setAddress(layer.qNorm.addr, index: 3)
                            args.setAddress(layer.kNorm.addr, index: 4)
                            args.setAddress(cpKCaches[lIdx].gpuAddress, index: 5)
                            args.setAddress(cpVCaches[lIdx].gpuAddress, index: 6)
                            args.setAddress(cpQKParamBuf.gpuAddress + UInt64(passIdx * 64), index: 7)
                            encoder.setComputePipelineState(batchQKNormRopeKVPipe)
                            encoder.setArgumentTable(args)
                            encoder.dispatchThreadgroups(
                                threadgroupsPerGrid: MTLSize(width: cfg.cpNumQHeads + cfg.cpNumKVHeads, height: seqPerRow, depth: activeSpan),
                                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                            )

                            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                            args.setAddress(cpQBuf.gpuAddress, index: 0)
                            args.setAddress(cpKCaches[lIdx].gpuAddress, index: 1)
                            args.setAddress(cpVCaches[lIdx].gpuAddress, index: 2)
                            args.setAddress(cpSDPABuf.gpuAddress, index: 3)
                            args.setAddress(cpSDPAParamBuf.gpuAddress + UInt64(passIdx * 64), index: 4)
                            encoder.setComputePipelineState(batchGQASDPAPipe)
                            encoder.setArgumentTable(args)
                            encoder.dispatchThreadgroups(
                                threadgroupsPerGrid: MTLSize(width: cfg.cpNumQHeads, height: seqPerRow, depth: activeSpan),
                                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                            )
                        }

                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        encodeBatchLinear(encoder, args, inAddr: cpSDPABuf.gpuAddress, w: layer.oProj, outBuf: cpActA, resBuf: cpActA, rows: totalRows, paramAddr: cpLinBase + offs.o)

                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        engine.encodeRMSNorm(encoder, args, inBuf: cpActA, norm: layer.postNorm, outBuf: cpActB, rows: totalRows, paramAddr: cpNormBase + normRowBase + (layer.postNorm.isBF16 ? 0 : 64))

                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        encodeBatchMLP(
                            encoder, args, inBuf: cpActB, layer: layer, gateBuf: cpGateBuf, upBuf: cpUpBuf,
                            rows: totalRows, gateParamAddr: cpLinBase + offs.gate, upParamAddr: cpLinBase + offs.up,
                            swigluCountAddr: swigluCntAddr
                        )

                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        encodeBatchLinear(encoder, args, inAddr: cpGateBuf.gpuAddress, w: layer.downProj, outBuf: cpActA, resBuf: cpActA, rows: totalRows, paramAddr: cpLinBase + offs.down)
                    }

                    // Final CP RMSNorm -> cpActB, extract last row per slot (pass 0 only) -> lm_head[passIdx]
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    engine.encodeRMSNorm(encoder, args, inBuf: cpActA, norm: engine.cpNorm, outBuf: cpActB, rows: totalRows, paramAddr: cpNormBase + normRowBase + (engine.cpNorm.isBF16 ? 0 : 64))

                    let lmInputAddr: UInt64
                    if passIdx == 0 {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                        let cpRowBytes = cfg.cpHiddenSize * 4
                        for b in 0 ..< activeSpan {
                            encoder.copy(
                                sourceBuffer: cpActB,
                                sourceOffset: (2 * b + 1) * cpRowBytes,
                                destinationBuffer: cpLastActBuf,
                                destinationOffset: b * cpRowBytes,
                                size: cpRowBytes
                            )
                        }
                        encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        lmInputAddr = cpLastActBuf.gpuAddress
                    } else {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        lmInputAddr = cpActB.gpuAddress
                    }
                    encodeBatchLinear(encoder, args, inAddr: lmInputAddr, w: engine.cpLMHeads[passIdx], outBuf: cpLogitsBuf, rows: activeSpan, paramAddr: cpLinBase + span.cpLMHeadOffs[passIdx])

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(cpLogitsBuf.gpuAddress, index: 0)
                    args.setAddress(seenAddr, index: 1)
                    args.setAddress(codesOutBuf.gpuAddress, index: 2)
                    args.setAddress(introspectOutBuf.gpuAddress, index: 3)
                    args.setAddress(cpSampleSlotsBuf.gpuAddress + UInt64(passIdx * batchSize * 64), index: 4)
                    args.setAddress(cpSampleMetaBuf.gpuAddress, index: 5)
                    if passIdx + 1 < passCount {
                        let nextEmb = denseInfo(engine.cpCodecEmbeddings[passIdx])
                        let nextDst = (engine.mtpProjection == nil) ? cpActA.gpuAddress : cpEmbedInBuf.gpuAddress
                        args.setAddress(nextEmb.addr, index: 6)
                        args.setAddress(nextDst, index: 7)
                        args.setAddress(cpSampleEmbedParamBuf.gpuAddress + UInt64(nextEmb.isF32 ? 64 : 0), index: 8)
                        encoder.setComputePipelineState(batchCPSampleAndEmbedPipe)
                    } else {
                        encoder.setComputePipelineState(batchSamplePipe)
                    }
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: activeSpan, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                }

                // Step 4: Sum all 16 codec embeddings across activeSpan slots into stagedCodecOutBuf!
                if let offsBuf = engine.codecEmbedTablePtrsBuf {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(codesOutBuf.gpuAddress, index: 0)
                    args.setAddress(engine.mapped.buffer.gpuAddress, index: 1)
                    args.setAddress(offsBuf.gpuAddress, index: 2)
                    args.setAddress(stagedCodecOutBuf.gpuAddress, index: 3)
                    args.setAddress(batchSumCodecParamBuf.gpuAddress, index: 4)
                    encoder.setComputePipelineState(engine.batchSumCodecEmbedsPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: activeSpan, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                } else {
                    for idx in 0 ..< passCount {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        args.setAddress(codesOutBuf.gpuAddress, index: 0)
                        args.setAddress(denseAddr(engine.cpCodecEmbeddings[idx]), index: 1)
                        args.setAddress(stagedCodecOutBuf.gpuAddress, index: 2)
                        args.setAddress(cpEmbBase + span.cpEmbedAccumOffs[idx], index: 3)
                        encoder.setComputePipelineState(engine.batchEmbedDensePipe)
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(
                            threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: activeSpan, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                        )
                    }
                }
            }

            // Read back activeSpan * numCodeGroups codes and activeSpan * 2 introspection scalars.
            var allCodes = [Int32](repeating: 0, count: activeSpan * cfg.numCodeGroups)
            allCodes.withUnsafeMutableBytes { dst in
                if let base = dst.baseAddress { _ = unsafe memcpy(base, codesOutBuf.contents(), dst.count) }
            }
            var allIntrospect = [Float](repeating: 0, count: activeSpan * 2)
            allIntrospect.withUnsafeMutableBytes { dst in
                if let base = dst.baseAddress { _ = unsafe memcpy(base, introspectOutBuf.contents(), dst.count) }
            }

            // Fail closed across ALL active slots BEFORE mutating ANY slot state!
            var results = [Metal4TalkerEngine.FrameResult?](repeating: nil, count: batchSize)
            for slot in slots where inputs[slot].isActive {
                let b = slot - first
                let ent = allIntrospect[b * 2]
                let eosP = allIntrospect[b * 2 + 1]
                guard ent.isFinite, eosP.isFinite else {
                    throw Metal4Error.gpuExecutionFailed("Batch decode slot \(slot) produced non-finite logits.")
                }
                let rowStart = b * cfg.numCodeGroups
                let rowCodes = Array(allCodes[rowStart ..< (rowStart + cfg.numCodeGroups)])
                guard rowCodes[0] >= 0 && Int(rowCodes[0]) < cfg.vocabSize else {
                    throw Metal4Error.gpuExecutionFailed("Batch decode slot \(slot) produced invalid token \(rowCodes[0]).")
                }
                for q in 1 ..< cfg.numCodeGroups {
                    guard rowCodes[q] >= 0 && Int(rowCodes[q]) < cfg.cpVocabSize else {
                        throw Metal4Error.gpuExecutionFailed("Batch decode slot \(slot) CP codebook \(q) invalid token \(rowCodes[q]).")
                    }
                }
                results[slot] = Metal4TalkerEngine.FrameResult(
                    codes: rowCodes,
                    isEOS: Int(rowCodes[0]) == cfg.codecEosTokenId,
                    entropy: ent,
                    eosProbability: eosP
                )
            }

            // Atomically commit all active slots on CPU after full validation passes!
            for slot in slots where inputs[slot].isActive {
                if let res = results[slot] {
                    let b = slot - first
                    _ = unsafe memcpy(
                        committedCodecBufs[slot].contents(),
                        stagedCodecOutBuf.contents().advanced(by: b * rowBytes),
                        rowBytes
                    )
                    unsafe seenMasksBuf.contents().storeBytes(
                        of: UInt8(1),
                        toByteOffset: slot * seenMaskStride + Int(res.codes[0]),
                        as: UInt8.self
                    )
                    slotOffsets[slot] += 1
                }
            }
            onRows?(activeMask.nonzeroBitCount, activeSpan)
            return results
        } catch {
            if case Metal4Error.gpuStillBusy = error {
                throw error
            }
            // If any active slot may have overwritten a wrapped rotating KV slot before failing,
            // invalidate those slots safely without mutating GPU-shared buffers while the GPU is still busy.
            if didAttemptSubmit && !rotatingWrappedSlots.isEmpty {
                runtime.drainCompletedSubmissions()
                let isIdle = !runtime.hasInFlightSubmissions
                for b in rotatingWrappedSlots {
                    slotOffsets[b] = 0
                    hasValidNextCodecEmbed[b] = false
                    if isIdle {
                        _ = unsafe memset(seenMasksBuf.contents().advanced(by: b * seenMaskStride), 0, seenMaskStride)
                        _ = unsafe memset(committedCodecBufs[b].contents(), 0, committedCodecBufs[b].length)
                    }
                }
            }
            throw error
        }
    }

    // MARK: - Internal Batched Dispatch & KV Helpers

    private static func makeSpanParamSet(
        engine: Metal4TalkerEngine,
        runtime: Metal4Runtime,
        spanRows: Int
    ) throws -> SpanParamSet {
        let cfg = engine.configuration
        let passCount = cfg.numCodeGroups - 1

        var tLinList: [Metal4TalkerEngine.TalkerLinearParams] = []
        func pushTLin(_ rows: Int, _ w: Metal4TalkerEngine.LinearWeights, addRes: Bool = false) -> UInt64 {
            let idx = tLinList.count
            tLinList.append(engine.makeLinearParams(rows: rows, w: w, addResidual: addRes))
            return UInt64(idx * 64)
        }
        var tOffs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        tOffs.reserveCapacity(engine.talkerLayers.count)
        var tFusedQKVs: [Metal4TalkerEngine.TalkerFusedQKVParams] = []
        tFusedQKVs.reserveCapacity(engine.talkerLayers.count)
        for l in engine.talkerLayers {
            tOffs.append((
                q: pushTLin(spanRows, l.qProj),
                k: pushTLin(spanRows, l.kProj),
                v: pushTLin(spanRows, l.vProj),
                o: pushTLin(spanRows, l.oProj, addRes: true),
                gate: pushTLin(spanRows, l.gateProj),
                up: pushTLin(spanRows, l.upProj),
                down: pushTLin(spanRows, l.downProj, addRes: true)
            ))
            let qkvInfo = engine.fusedQKVInfo(l)
            var flags: UInt32 = l.inputNorm.isBF16 ? 1 : 0
            if qkvInfo?.isQ8 == true { flags |= 2 }
            tFusedQKVs.append(Metal4TalkerEngine.TalkerFusedQKVParams(
                rows: UInt32(spanRows),
                inFeatures: UInt32(cfg.hiddenSize),
                qOutFeatures: UInt32(l.qProj.outFeatures),
                kOutFeatures: UInt32(l.kProj.outFeatures),
                vOutFeatures: UInt32(l.vProj.outFeatures),
                groupSize: UInt32(qkvInfo?.groupSize ?? 64),
                rmsNormEps: cfg.rmsNormEps,
                flags: flags
            ))
        }
        let headOff = pushTLin(spanRows, engine.codecHead)
        let tLinBuf = try engine.makeAlignedParamsBuffer(tLinList, label: "TalkerBatch.S\(spanRows).LinP")
        let tFusedQKVBuf = try engine.makeAlignedParamsBuffer(tFusedQKVs, label: "TalkerBatch.S\(spanRows).FusedQKVP")
        let tNormBuf = try engine.makeAlignedParamsBuffer([
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(spanRows), dim: UInt32(cfg.hiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(spanRows), dim: UInt32(cfg.hiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
        ], label: "TalkerBatch.S\(spanRows).NormP")
        let tSwigluCntBuf = try runtime.makeConstantBuffer(UInt32(spanRows * cfg.intermediateSize), label: "TalkerBatch.S\(spanRows).SwiGLUCnt")
        let vAddCntBuf = try runtime.makeConstantBuffer(UInt32(spanRows * cfg.hiddenSize), label: "TalkerBatch.S\(spanRows).AddCount")

        var cpLinList: [Metal4TalkerEngine.TalkerLinearParams] = []
        func pushCPLin(_ rows: Int, _ w: Metal4TalkerEngine.LinearWeights, addRes: Bool = false) -> UInt64 {
            let idx = cpLinList.count
            cpLinList.append(engine.makeLinearParams(rows: rows, w: w, addResidual: addRes))
            return UInt64(idx * 64)
        }
        let mtpP0Off = engine.mtpProjection.map { pushCPLin(2 * spanRows, $0) } ?? 0
        let mtpP1Off = engine.mtpProjection.map { pushCPLin(spanRows, $0) } ?? 0
        var cOffs0: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        var cOffs1: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        var cpFusedQKV0: [Metal4TalkerEngine.TalkerFusedQKVParams] = []
        var cpFusedQKV1: [Metal4TalkerEngine.TalkerFusedQKVParams] = []
        for l in engine.cpLayers {
            cOffs0.append((
                q: pushCPLin(2 * spanRows, l.qProj), k: pushCPLin(2 * spanRows, l.kProj),
                v: pushCPLin(2 * spanRows, l.vProj), o: pushCPLin(2 * spanRows, l.oProj, addRes: true),
                gate: pushCPLin(2 * spanRows, l.gateProj), up: pushCPLin(2 * spanRows, l.upProj),
                down: pushCPLin(2 * spanRows, l.downProj, addRes: true)
            ))
            cOffs1.append((
                q: pushCPLin(spanRows, l.qProj), k: pushCPLin(spanRows, l.kProj),
                v: pushCPLin(spanRows, l.vProj), o: pushCPLin(spanRows, l.oProj, addRes: true),
                gate: pushCPLin(spanRows, l.gateProj), up: pushCPLin(spanRows, l.upProj),
                down: pushCPLin(spanRows, l.downProj, addRes: true)
            ))
            let qkvInfo = engine.fusedQKVInfo(l)
            var flags: UInt32 = l.inputNorm.isBF16 ? 1 : 0
            if qkvInfo?.isQ8 == true { flags |= 2 }
            let gs = UInt32(qkvInfo?.groupSize ?? 64)
            cpFusedQKV0.append(Metal4TalkerEngine.TalkerFusedQKVParams(
                rows: UInt32(2 * spanRows), inFeatures: UInt32(cfg.cpHiddenSize),
                qOutFeatures: UInt32(l.qProj.outFeatures), kOutFeatures: UInt32(l.kProj.outFeatures),
                vOutFeatures: UInt32(l.vProj.outFeatures), groupSize: gs, rmsNormEps: cfg.rmsNormEps, flags: flags
            ))
            cpFusedQKV1.append(Metal4TalkerEngine.TalkerFusedQKVParams(
                rows: UInt32(spanRows), inFeatures: UInt32(cfg.cpHiddenSize),
                qOutFeatures: UInt32(l.qProj.outFeatures), kOutFeatures: UInt32(l.kProj.outFeatures),
                vOutFeatures: UInt32(l.vProj.outFeatures), groupSize: gs, rmsNormEps: cfg.rmsNormEps, flags: flags
            ))
        }
        var lmOffs: [UInt64] = []
        for h in engine.cpLMHeads {
            lmOffs.append(pushCPLin(spanRows, h))
        }
        let cpLinBuf = try engine.makeAlignedParamsBuffer(cpLinList, label: "TalkerBatch.S\(spanRows).CP.LinP")
        let cpFusedQKVBuf = try engine.makeAlignedParamsBuffer(cpFusedQKV0 + cpFusedQKV1, label: "TalkerBatch.S\(spanRows).CP.FusedQKVP")
        let cpNormBuf = try engine.makeAlignedParamsBuffer([
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(2 * spanRows), dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(2 * spanRows), dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(spanRows), dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            Metal4TalkerEngine.TalkerNormParams(rows: UInt32(spanRows), dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
        ], label: "TalkerBatch.S\(spanRows).CP.NormP")

        let codecIsF32: UInt32 = if case .dense(_, let f32) = engine.codecEmbedding.encoding, f32 { 2 } else { 0 }
        var embList: [Metal4TalkerEngine.TalkerBatchEmbedDenseParams] = []
        func pushEmb(_ e: Metal4TalkerEngine.TalkerBatchEmbedDenseParams) -> UInt64 {
            let idx = embList.count
            embList.append(e)
            return UInt64(idx * 64)
        }
        let embCode0CP0Off = pushEmb(Metal4TalkerEngine.TalkerBatchEmbedDenseParams(
            batchSize: UInt32(spanRows), dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.vocabSize),
            codeGroupStride: UInt32(cfg.numCodeGroups), codeOffset: 0, dstRowStride: 2, dstRowBase: 1, flags: codecIsF32
        ))
        let embCode0NextOff = pushEmb(Metal4TalkerEngine.TalkerBatchEmbedDenseParams(
            batchSize: UInt32(spanRows), dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.vocabSize),
            codeGroupStride: UInt32(cfg.numCodeGroups), codeOffset: 0, dstRowStride: 1, dstRowBase: 0, flags: codecIsF32
        ))
        var passEmbOffs: [UInt64] = []
        for passIdx in 1 ..< passCount {
            let eF32: UInt32 = if case .dense(_, let f32) = engine.cpCodecEmbeddings[passIdx - 1].encoding, f32 { 2 } else { 0 }
            passEmbOffs.append(pushEmb(Metal4TalkerEngine.TalkerBatchEmbedDenseParams(
                batchSize: UInt32(spanRows), dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize),
                codeGroupStride: UInt32(cfg.numCodeGroups), codeOffset: UInt32(passIdx), dstRowStride: 1, dstRowBase: 0, flags: eF32
            )))
        }
        var accumEmbOffs: [UInt64] = []
        for idx in 0 ..< passCount {
            let eF32: UInt32 = if case .dense(_, let f32) = engine.cpCodecEmbeddings[idx].encoding, f32 { 2 } else { 0 }
            accumEmbOffs.append(pushEmb(Metal4TalkerEngine.TalkerBatchEmbedDenseParams(
                batchSize: UInt32(spanRows), dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize),
                codeGroupStride: UInt32(cfg.numCodeGroups), codeOffset: UInt32(1 + idx), dstRowStride: 1, dstRowBase: 0, flags: eF32 | 1
            )))
        }
        let cpEmbBuf = try engine.makeAlignedParamsBuffer(embList, label: "TalkerBatch.S\(spanRows).CP.EmbP")
        let cpSwigluBuf = try engine.makeAlignedParamsBuffer(
            [UInt32(2 * spanRows * cfg.cpIntermediateSize), UInt32(spanRows * cfg.cpIntermediateSize)],
            label: "TalkerBatch.S\(spanRows).CP.SwiGLUCnt"
        )

        return SpanParamSet(
            talkerLinParamBuf: tLinBuf,
            talkerFusedQKVParamBuf: tFusedQKVBuf,
            talkerLayerOffs: tOffs,
            codecHeadParamAddr: tLinBuf.gpuAddress + headOff,
            talkerNormParamBuf: tNormBuf,
            talkerSwigluCntBuf: tSwigluCntBuf,
            vecAddCountBuf: vAddCntBuf,
            cpLinParamBuf: cpLinBuf,
            cpFusedQKVParamBuf: cpFusedQKVBuf,
            cpMTPPass0Off: mtpP0Off,
            cpMTPPass1Off: mtpP1Off,
            cpLayerPass0Offs: cOffs0,
            cpLayerPass1Offs: cOffs1,
            cpLMHeadOffs: lmOffs,
            cpNormParamBuf: cpNormBuf,
            cpEmbedParamBuf: cpEmbBuf,
            cpEmbedCode0CP0Off: embCode0CP0Off,
            cpEmbedCode0NextOff: embCode0NextOff,
            cpEmbedPassOffs: passEmbOffs,
            cpEmbedAccumOffs: accumEmbOffs,
            cpSwigluCntBuf: cpSwigluBuf
        )
    }

    private func batchRowTile(for rows: Int) -> Int {
        if rows % 4 == 0 { return 4 }
        if rows % 3 == 0 { return 3 }
        if rows % 2 == 0 { return 2 }
        return 1
    }

    private func encodeBatchQKV(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        inBuf: any MTLBuffer,
        layer: Metal4TalkerEngine.DecoderLayerWeights,
        qBuf: any MTLBuffer,
        kBuf: any MTLBuffer,
        vBuf: any MTLBuffer,
        rows: Int,
        fusedParamAddr: UInt64,
        qParamAddr: UInt64,
        kParamAddr: UInt64,
        vParamAddr: UInt64
    ) {
        if let qkv = engine.fusedQKVInfo(layer) {
            let tile = batchRowTile(for: rows)
            let totalOut = layer.qProj.outFeatures + layer.kProj.outFeatures + layer.vProj.outFeatures
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(qkv.qw, index: 1)
            args.setAddress(qkv.qs, index: 2)
            args.setAddress(qkv.qb, index: 3)
            args.setAddress(qkv.kw, index: 4)
            args.setAddress(qkv.ks, index: 5)
            args.setAddress(qkv.kb, index: 6)
            args.setAddress(qkv.vw, index: 7)
            args.setAddress(qkv.vs, index: 8)
            args.setAddress(qkv.vb, index: 9)
            args.setAddress(qBuf.gpuAddress, index: 10)
            args.setAddress(kBuf.gpuAddress, index: 11)
            args.setAddress(vBuf.gpuAddress, index: 12)
            args.setAddress(fusedParamAddr, index: 13)
            encoder.setComputePipelineState(batchQKVGemvPipes[tile - 1])
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (totalOut + 15) / 16, height: (rows + tile - 1) / tile, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        } else {
            encodeBatchLinear(encoder, args, inAddr: inBuf.gpuAddress, w: layer.qProj, outBuf: qBuf, rows: rows, paramAddr: qParamAddr)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeBatchLinear(encoder, args, inAddr: inBuf.gpuAddress, w: layer.kProj, outBuf: kBuf, rows: rows, paramAddr: kParamAddr)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeBatchLinear(encoder, args, inAddr: inBuf.gpuAddress, w: layer.vProj, outBuf: vBuf, rows: rows, paramAddr: vParamAddr)
        }
    }

    private func encodeBatchLinear(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        inAddr: UInt64,
        w: Metal4TalkerEngine.LinearWeights,
        outBuf: any MTLBuffer,
        resBuf: (any MTLBuffer)? = nil,
        rows: Int,
        paramAddr: UInt64
    ) {
        let biasAddr = w.hasAddBias ? w.addBiasAddr : outBuf.gpuAddress
        let resAddr = (resBuf ?? outBuf).gpuAddress
        let tile = batchRowTile(for: rows)
        let grid16 = MTLSize(width: (w.outFeatures + 15) / 16, height: (rows + tile - 1) / tile, depth: 1)
        let grid8 = MTLSize(width: (w.outFeatures + 7) / 8, height: (rows + tile - 1) / tile, depth: 1)
        let tg = MTLSize(width: 256, height: 1, depth: 1)

        switch w.encoding {
        case .q4(let wAddr, let sAddr, let bAddr, _):
            args.setAddress(inAddr, index: 0)
            args.setAddress(wAddr, index: 1)
            args.setAddress(sAddr, index: 2)
            args.setAddress(bAddr, index: 3)
            args.setAddress(biasAddr, index: 4)
            args.setAddress(outBuf.gpuAddress, index: 5)
            args.setAddress(resAddr, index: 6)
            args.setAddress(paramAddr, index: 7)
            encoder.setComputePipelineState(engine.batchQ4GemvPipes[tile - 1])
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: grid16, threadsPerThreadgroup: tg)
        case .q8(let wAddr, let sAddr, let bAddr, _):
            args.setAddress(inAddr, index: 0)
            args.setAddress(wAddr, index: 1)
            args.setAddress(sAddr, index: 2)
            args.setAddress(bAddr, index: 3)
            args.setAddress(biasAddr, index: 4)
            args.setAddress(outBuf.gpuAddress, index: 5)
            args.setAddress(resAddr, index: 6)
            args.setAddress(paramAddr, index: 7)
            encoder.setComputePipelineState(engine.batchQ8GemvPipes[tile - 1])
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: grid16, threadsPerThreadgroup: tg)
        case .dense(let wAddr, _):
            args.setAddress(inAddr, index: 0)
            args.setAddress(wAddr, index: 1)
            args.setAddress(biasAddr, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress(resAddr, index: 4)
            args.setAddress(paramAddr, index: 5)
            encoder.setComputePipelineState(engine.batchDenseGemvPipes[tile - 1])
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: grid8, threadsPerThreadgroup: tg)
        }
    }

    private func encodeBatchMLP(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        inBuf: any MTLBuffer,
        layer: Metal4TalkerEngine.DecoderLayerWeights,
        gateBuf: any MTLBuffer,
        upBuf: any MTLBuffer,
        rows: Int,
        gateParamAddr: UInt64,
        upParamAddr: UInt64,
        swigluCountAddr: UInt64
    ) {
        if case .q4(let gw, let gs, let gb, let ggs) = layer.gateProj.encoding,
           case .q4(let uw, let us, let ub, let ugs) = layer.upProj.encoding,
           ggs == ugs, !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias {
            let tile = batchRowTile(for: rows)
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(gw, index: 1)
            args.setAddress(gs, index: 2)
            args.setAddress(gb, index: 3)
            args.setAddress(uw, index: 4)
            args.setAddress(us, index: 5)
            args.setAddress(ub, index: 6)
            args.setAddress(gateBuf.gpuAddress, index: 7)
            args.setAddress(gateParamAddr, index: 8)
            encoder.setComputePipelineState(engine.batchQ4GateUpSwigluPipes[tile - 1])
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (layer.gateProj.outFeatures + 7) / 8, height: (rows + tile - 1) / tile, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        } else {
            encodeBatchLinear(encoder, args, inAddr: inBuf.gpuAddress, w: layer.gateProj, outBuf: gateBuf, rows: rows, paramAddr: gateParamAddr)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeBatchLinear(encoder, args, inAddr: inBuf.gpuAddress, w: layer.upProj, outBuf: upBuf, rows: rows, paramAddr: upParamAddr)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            let total = rows * layer.gateProj.outFeatures
            args.setAddress(gateBuf.gpuAddress, index: 0)
            args.setAddress(upBuf.gpuAddress, index: 1)
            args.setAddress(gateBuf.gpuAddress, index: 2)
            args.setAddress(swigluCountAddr, index: 3)
            encoder.setComputePipelineState(engine.swigluPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (total + 255) / 256, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }
    }

    private func ensureKVCapacity(requiredSlots: Int) throws {
        let cfg = engine.configuration
        let runtime = engine.runtime
        let targetSlots: Int
        switch cacheMode {
        case .linear:
            guard requiredSlots <= cfg.maxPositionEmbeddings else {
                throw Metal4Error.invalidInput("Batch KV cache exceeded maxPositionEmbeddings.")
            }
            if requiredSlots <= kvCapacity && !talkerKCaches.isEmpty {
                return
            }
            let minDesired = min(cfg.maxPositionEmbeddings, max(512, requiredSlots + 128))
            var cap = max(512, kvCapacity)
            while cap < minDesired {
                cap = min(cfg.maxPositionEmbeddings, cap * 2)
            }
            targetSlots = min(cfg.maxPositionEmbeddings, cap)
        case .rotating(let keep, let window):
            let fixedCap = keep + window
            guard fixedCap <= cfg.maxPositionEmbeddings else {
                throw Metal4Error.invalidInput("Batch rotating KV cache keep+window exceeds maxPositionEmbeddings.")
            }
            if fixedCap <= kvCapacity && !talkerKCaches.isEmpty {
                return
            }
            targetSlots = fixedCap
        }

        let kvElemBytes = (cfg.kvCachePrecision == .fp32) ? 4 : 2
        let rowBytes = cfg.numKVHeads * cfg.headDim * kvElemBytes
        let newSlotBytes = try engine.checkedMul(targetSlots, rowBytes, label: "TalkerBatch.KVSlot")
        let totalBytes = try engine.checkedMul(batchSize, newSlotBytes, label: "TalkerBatch.KVTotal")
        guard totalBytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("Batch KV cache buffer (\(totalBytes) bytes) exceeds device limit.")
        }

        let oldSlotBytes = kvCapacity * rowBytes
        var newK: [any MTLBuffer] = []
        var newV: [any MTLBuffer] = []
        newK.reserveCapacity(cfg.numLayers)
        newV.reserveCapacity(cfg.numLayers)
        for l in 0 ..< cfg.numLayers {
            let kb = try runtime.makeSharedBuffer(byteCount: totalBytes, label: "TalkerBatch.KV.K.\(l)")
            let vb = try runtime.makeSharedBuffer(byteCount: totalBytes, label: "TalkerBatch.KV.V.\(l)")
            if l < talkerKCaches.count && kvCapacity > 0 {
                // Copy EACH batch slot independently because per-slot stride changed from oldSlotBytes to newSlotBytes!
                for b in 0 ..< batchSize {
                    let copyRows = min(slotOffsets[b], kvCapacity)
                    let copyBytes = copyRows * rowBytes
                    if copyBytes > 0 {
                        _ = unsafe memcpy(
                            kb.contents().advanced(by: b * newSlotBytes),
                            talkerKCaches[l].contents().advanced(by: b * oldSlotBytes),
                            copyBytes
                        )
                        _ = unsafe memcpy(
                            vb.contents().advanced(by: b * newSlotBytes),
                            talkerVCaches[l].contents().advanced(by: b * oldSlotBytes),
                            copyBytes
                        )
                    }
                }
            }
            newK.append(kb)
            newV.append(vb)
        }
        let newRes = try runtime.makeResidencySet(buffers: newK + newV, label: "Vocello.TalkerBatch.KVRes")
        runtime.attachResidencySet(newRes)
        if let oldRes = kvResidency {
            runtime.detachResidencySet(oldRes)
        }
        talkerKCaches = newK
        talkerVCaches = newV
        kvCapacity = targetSlots
        kvResidency = newRes
    }

    private func denseInfo(_ emb: Metal4TalkerEngine.EmbeddingWeights) -> (addr: UInt64, isF32: Bool) {
        switch emb.encoding {
        case .dense(let addr, let isF32): return (addr, isF32)
        case .q8: preconditionFailure("codec_embedding must be dense (validated in Talker init)")
        }
    }

    private func denseAddr(_ emb: Metal4TalkerEngine.EmbeddingWeights) -> UInt64 {
        denseInfo(emb).addr
    }

    private func storeStruct<T: BitwiseCopyable>(_ value: T, into buffer: any MTLBuffer, byteOffset: Int) {
        withUnsafeBytes(of: value) { src in
            precondition(
                byteOffset >= 0 && byteOffset + src.count <= buffer.length,
                "storeStruct out of bounds: offset=\(byteOffset), size=\(src.count), length=\(buffer.length)"
            )
            if let base = src.baseAddress {
                _ = unsafe memcpy(buffer.contents().advanced(by: byteOffset), base, src.count)
            }
        }
    }
}
