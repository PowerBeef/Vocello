import Darwin
import Foundation
import Metal

/// The scalar categorical draws used by the shipped 3.2.1 request-local MLX state.
/// Advance one value-type stream per request. Never restart it at chunk boundaries.
public struct MLX321DrawStream: Sendable {
    public struct Frame: Sendable {
        fileprivate let seed: UInt64
        fileprivate let step: Int
        let uniforms: SIMD16<Float>
    }

    private let seed: UInt64
    private var state: SIMD2<UInt32>
    private var step = 0

    public init(seed: UInt64) {
        self.seed = seed
        state = SIMD2(UInt32(seed >> 32), UInt32(truncatingIfNeeded: seed))
    }

    // Threefry2x32-20. MLX lays out the two output words in separate halves
    // of the result. A split of shape [2, 2] therefore uses counters (0,2)
    // and (1,3), then keeps the first row and draws with the second.
    private static func threefry(_ key: SIMD2<UInt32>, _ a: UInt32, _ b: UInt32) -> SIMD2<UInt32> {
        var x = key.x &+ a
        var y = key.y &+ b
        let parity: UInt32 = key.x ^ key.y ^ 0x1BD1_1BDA
        func mix(_ rotation: Int) {
            x &+= y
            y = ((y << rotation) | (y >> (32 - rotation))) ^ x
        }
        func inject(_ first: UInt32, _ second: UInt32, _ round: UInt32) {
            x &+= first
            y &+= second &+ round
        }
        for round: UInt32 in 1...5 {
            if round.isMultiple(of: 2) {
                mix(17)
                mix(29)
                mix(16)
                mix(24)
            } else {
                mix(13)
                mix(15)
                mix(26)
                mix(6)
            }
            switch round % 3 {
            case 1: inject(key.y, parity, round)
            case 2: inject(parity, key.x, round)
            default: inject(key.x, key.y, round)
            }
        }
        return SIMD2(x, y)
    }

    mutating func nextKey() -> SIMD2<UInt32> {
        let a = Self.threefry(state, 0, 2)
        let b = Self.threefry(state, 1, 3)
        state = SIMD2(a.x, b.x)
        return SIMD2(a.y, b.y)
    }

    /// Split once for the Talker, then once per predictor pass. The one-element
    /// MLX uniform uses counter (0,0) and caps Float32 rounding below one.
    public mutating func nextFrame() -> Frame {
        var draws = SIMD16<Float>()
        for book in 0..<16 {
            let bits = Self.threefry(nextKey(), 0, 0).x
            draws[book] = min(Float(bits) / Float(UInt32.max), Float(1).nextDown)
        }
        defer { step += 1 }
        return Frame(seed: seed, step: step, uniforms: draws)
    }
}

/// Native Metal 4 implementation of the Qwen3-TTS 12Hz Talker (28L hybrid Q8-attn / Q4-MLP)
/// and CodePredictor (5L Q4, 15 residual codebooks).
///
/// Reads ALL tensors 100% zero-copy directly from `MAP_SHARED` `model.safetensors`
/// (`+0 MB` weight `phys_footprint`, zero weight transpose, zero-residency Q8 `text_embedding`
/// row lookup per RF-47). Executes each full 16-codebook frame (Talker 28L + Talker sampling
/// + AQ-04 introspection + all 15 CodePredictor passes + next-step codec embedding sum) inside
/// ONE single Metal 4 command buffer with zero per-frame buffer allocation churn.
public final class Metal4TalkerEngine {
    public enum KVCachePrecision: Sendable, Equatable {
        /// Compact 2 bytes/element FP16 (`half`, 11-bit mantissa, 16x finer than BF16).
        case fp16
        /// Full 4 bytes/element strict IEEE FP32 (24-bit mantissa).
        case fp32
    }

    public struct Configuration: Sendable, Equatable {
        public let hiddenSize: Int
        public let intermediateSize: Int
        public let numLayers: Int
        public let numQHeads: Int
        public let numKVHeads: Int
        public let headDim: Int
        public let vocabSize: Int
        public let codecVocabSize: Int
        public let codecEosTokenId: Int
        public let textVocabSize: Int
        public let textHiddenSize: Int
        public let rmsNormEps: Float
        public let ropeTheta: Float
        public let mropeSection: [Int]
        public let maxPositionEmbeddings: Int

        public let cpHiddenSize: Int
        public let cpIntermediateSize: Int
        public let cpNumLayers: Int
        public let cpNumQHeads: Int
        public let cpNumKVHeads: Int
        public let cpHeadDim: Int
        public let cpVocabSize: Int
        public let numCodeGroups: Int
        public let hasMTPProjection: Bool
        public let kvCachePrecision: KVCachePrecision
    }

    public struct SamplingConfig: Sendable, Equatable {
        public let temperature: Float
        public let topP: Float
        /// Retain logits at or above the kth value, including all ties. Zero disables this filter.
        public let topK: Int
        public let minP: Float
        public let repetitionPenalty: Float
        public let seed: UInt64
        public let reinsertsEOSAfterFiltering: Bool

        public init(
            temperature: Float = 0.9,
            topP: Float = 1.0,
            topK: Int = 50,
            minP: Float = 0.0,
            repetitionPenalty: Float = 1.0,
            seed: UInt64 = 0,
            reinsertsEOSAfterFiltering: Bool = false
        ) {
            self.temperature = temperature
            self.topP = topP
            self.topK = topK
            self.minP = minP
            self.repetitionPenalty = repetitionPenalty
            self.seed = seed
            self.reinsertsEOSAfterFiltering = reinsertsEOSAfterFiltering
        }

        public static func greedy(repetitionPenalty: Float = 1.0) -> SamplingConfig {
            SamplingConfig(
                temperature: 0.0,
                topP: 1.0,
                topK: 0,
                minP: 0.0,
                repetitionPenalty: repetitionPenalty,
                seed: 0,
                reinsertsEOSAfterFiltering: false
            )
        }
    }

    public enum KVCacheMode: Sendable, Equatable {
        case linear
        /// Pinned conditioning prefix (`keep`) + rotating audio window (`window`),
        /// matching `RotatingKVCache(maxSize: keep + window, keep: keep)`.
        case rotating(keep: Int, window: Int)
    }

    public struct FrameResult: Sendable, Equatable {
        /// Generated `[numCodeGroups]` tokens (`codes[0]` from Talker, `codes[1...]` from CodePredictor).
        public let codes: [Int32]
        public let isEOS: Bool
        public let entropy: Float
        public let eosProbability: Float
        /// `true` when `suppressFirstEOS` caught an initial EOS draw and redrew the step without EOS.
        public let didSuppressEOS: Bool

        public init(
            codes: [Int32],
            isEOS: Bool,
            entropy: Float,
            eosProbability: Float,
            didSuppressEOS: Bool = false
        ) {
            self.codes = codes
            self.isEOS = isEOS
            self.entropy = entropy
            self.eosProbability = eosProbability
            self.didSuppressEOS = didSuppressEOS
        }
    }

    // Mirror structs matching TalkerKernels.metal exactly.
    struct TalkerLinearParams: BitwiseCopyable {
        var rows: UInt32
        var inFeatures: UInt32
        var outFeatures: UInt32
        var groupSize: UInt32
        var flags: UInt32
    }

    struct TalkerNormParams: BitwiseCopyable {
        var rows: UInt32
        var dim: UInt32
        var eps: Float
        var weightIsBF16: UInt32
    }

    struct TalkerQKNormRoPEKVParams: BitwiseCopyable {
        var seqLen: UInt32
        var numQHeads: UInt32
        var numKVHeads: UInt32
        var headDim: UInt32
        var posOffset: UInt32
        var ropeTheta: Float
        var rmsNormEps: Float
        var kvCapacity: UInt32
        var kvKeep: UInt32
        var kvWindow: UInt32
        var flags: UInt32
        var mropeH: UInt32
        var mropeW: UInt32
    }

    struct TalkerSDPAParams: BitwiseCopyable {
        var seqLen: UInt32
        var numQHeads: UInt32
        var numKVHeads: UInt32
        var headDim: UInt32
        var posOffset: UInt32
        var kvCapacity: UInt32
        var kvKeep: UInt32
        var kvWindow: UInt32
        var scale: Float
        var kvIsFP32: UInt32
    }

    private struct TalkerEmbedQ8Params: BitwiseCopyable {
        var count: UInt32
        var dim: UInt32
        var vocabSize: UInt32
        var groupSize: UInt32
    }

    struct TalkerEmbedBF16Params: BitwiseCopyable {
        var count: UInt32
        var dim: UInt32
        var vocabSize: UInt32
        var tokenIndexOffset: UInt32
        var dstRowOffset: UInt32
        var flags: UInt32
    }

    struct TalkerFusedQKVParams: BitwiseCopyable {
        var rows: UInt32
        var inFeatures: UInt32
        var qOutFeatures: UInt32
        var kOutFeatures: UInt32
        var vOutFeatures: UInt32
        var groupSize: UInt32
        var rmsNormEps: Float
        var flags: UInt32
    }

    struct TalkerFusedGateUpParams: BitwiseCopyable {
        var rows: UInt32
        var inFeatures: UInt32
        var outFeatures: UInt32
        var groupSize: UInt32
        var rmsNormEps: Float
        var normIsBF16: UInt32
    }

    struct TalkerSumCodecEmbedsParams: BitwiseCopyable {
        var dim: UInt32
        var numGroups: UInt32
        var talkerVocab: UInt32
        var cpVocab: UInt32
        var flags: UInt32
    }

    struct TalkerSampleParams: BitwiseCopyable {
        var vocabSize: UInt32
        var codecVocabSize: UInt32
        var eosTokenId: UInt32
        var flags: UInt32
        var temperature: Float
        var topP: Float
        var topK: UInt32
        var minP: Float
        var repetitionPenalty: Float
        var outCodeOffset: UInt32
        var seedLo: UInt32
        var seedHi: UInt32
        var stepCounter: UInt32
        var codebookIndex: UInt32
    }

    struct TalkerCPFusedAttnParams: BitwiseCopyable {
        var seqLen: UInt32
        var numQHeads: UInt32
        var numKVHeads: UInt32
        var headDim: UInt32
        var posOffset: UInt32
        var ropeTheta: Float
        var rmsNormEps: Float
        var scale: Float
        var kvCapacity: UInt32
        var flags: UInt32
    }

    struct TalkerCPSampleEmbedParams: BitwiseCopyable {
        var dim: UInt32
        var vocabSize: UInt32
        var isF32: UInt32
        var reserved: UInt32
    }

    enum LinearEncoding {
        case q4(weightAddr: UInt64, scalesAddr: UInt64, biasesAddr: UInt64, groupSize: Int)
        case q8(weightAddr: UInt64, scalesAddr: UInt64, biasesAddr: UInt64, groupSize: Int)
        case dense(weightAddr: UInt64, isF32: Bool)
    }

    struct LinearWeights {
        let encoding: LinearEncoding
        let addBiasAddr: UInt64 // 0 if none
        let addBiasIsBF16: Bool
        let inFeatures: Int
        let outFeatures: Int
        var hasAddBias: Bool { addBiasAddr != 0 }
    }

    struct NormWeights {
        let addr: UInt64
        let isBF16: Bool
        let dim: Int
    }

    enum EmbeddingEncoding {
        case q8(weightAddr: UInt64, scalesAddr: UInt64, biasesAddr: UInt64, groupSize: Int)
        case dense(weightAddr: UInt64, isF32: Bool)
    }

    struct EmbeddingWeights {
        let encoding: EmbeddingEncoding
        let vocabSize: Int
        let dim: Int
    }

    struct DecoderLayerWeights {
        let inputNorm: NormWeights
        let qProj: LinearWeights
        let kProj: LinearWeights
        let vProj: LinearWeights
        let oProj: LinearWeights
        let qNorm: NormWeights
        let kNorm: NormWeights
        let postNorm: NormWeights
        let gateProj: LinearWeights
        let upProj: LinearWeights
        let downProj: LinearWeights
    }

    private final class DecodeState {
        var cacheMode: KVCacheMode
        var talkerOffset: Int = 0
        var kvCapacity: Int = 0
        var talkerKCaches: [any MTLBuffer] = []
        var talkerVCaches: [any MTLBuffer] = []
        var kvResidency: (any MTLResidencySet)?

        // Persistent decode-step & CodePredictor scratch (allocated once per session, zero churn per frame!)
        let cpKCaches: [any MTLBuffer]
        let cpVCaches: [any MTLBuffer]
        let seenMaskBuf: any MTLBuffer
        let nextCodecEmbedBufs: [any MTLBuffer]
        var activeNextCodecSlot: Int = 0
        var hasValidNextCodecEmbed: Bool = false
        let nextTextEmbedInBuf: any MTLBuffer
        let codesOutBuf: any MTLBuffer
        let introspectOutBuf: any MTLBuffer
        let actA: any MTLBuffer
        let actB: any MTLBuffer
        let qBuf: any MTLBuffer
        let kBuf: any MTLBuffer
        let vBuf: any MTLBuffer
        let sdpaBuf: any MTLBuffer
        let mlpGateBuf: any MTLBuffer
        let mlpUpBuf: any MTLBuffer
        let logitsBuf: any MTLBuffer
        let cpEmbedInBuf: any MTLBuffer
        let cpActA: any MTLBuffer
        let cpActB: any MTLBuffer
        let cpQBuf: any MTLBuffer
        let cpKBuf: any MTLBuffer
        let cpVBuf: any MTLBuffer
        let cpSDPABuf: any MTLBuffer
        let cpGateBuf: any MTLBuffer
        let cpUpBuf: any MTLBuffer
        let cpLogitsBuf: any MTLBuffer
        // Persistent M=1 Talker & CodePredictor parameter buffers (zero per-frame alloc/residency churn!)
        let m1TalkerParams: TalkerParamSet
        let cpParams: CPParamSet
        let talkerSampleParamBuf: any MTLBuffer
        let addCountBuf: any MTLBuffer
        let scratchResidency: any MTLResidencySet
        let scratchBuffers: [any MTLBuffer]

        init(
            runtime: Metal4Runtime,
            cfg: Configuration,
            cacheMode: KVCacheMode,
            m1TalkerParams: TalkerParamSet,
            cpParams: CPParamSet
        ) throws {
            self.cacheMode = cacheMode
            self.m1TalkerParams = m1TalkerParams
            self.cpParams = cpParams
            let kvElemBytes = (cfg.kvCachePrecision == .fp32) ? 4 : 2
            let cpKVBytes = max(16, (cfg.numCodeGroups + 1) * cfg.cpNumKVHeads * cfg.cpHeadDim * kvElemBytes)
            var cpKs: [any MTLBuffer] = []
            var cpVs: [any MTLBuffer] = []
            for l in 0 ..< cfg.cpNumLayers {
                cpKs.append(try runtime.makeSharedBuffer(byteCount: cpKVBytes, label: "Talker.CP.K.\(l)"))
                cpVs.append(try runtime.makeSharedBuffer(byteCount: cpKVBytes, label: "Talker.CP.V.\(l)"))
            }
            self.cpKCaches = cpKs
            self.cpVCaches = cpVs

            let seenMask = try runtime.makeSharedBuffer(byteCount: max(16, cfg.vocabSize), label: "Talker.SeenMask")
            _ = unsafe memset(seenMask.contents(), 0, seenMask.length)
            self.seenMaskBuf = seenMask

            let tHiddenBytes = max(16, cfg.hiddenSize * 4)
            let tQBytes = max(16, cfg.numQHeads * cfg.headDim * 4)
            let tKVBytes = max(16, cfg.numKVHeads * cfg.headDim * 4)
            let tInterBytes = max(16, cfg.intermediateSize * 4)
            let tLogitsBytes = max(16, cfg.vocabSize * 4)

            let cpInBytes = max(16, 2 * cfg.hiddenSize * 4)
            let cpHiddenBytes = max(16, 2 * cfg.cpHiddenSize * 4)
            let cpQBytes = max(16, 2 * cfg.cpNumQHeads * cfg.cpHeadDim * 4)
            let cpKVActBytes = max(16, 2 * cfg.cpNumKVHeads * cfg.cpHeadDim * 4)
            let cpInterBytes = max(16, 2 * cfg.cpIntermediateSize * 4)
            let cpLogitsBytes = max(16, 2 * cfg.cpVocabSize * 4)

            let nextCodec0 = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "Talker.NextCodecEmbed.0")
            let nextCodec1 = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "Talker.NextCodecEmbed.1")
            self.nextCodecEmbedBufs = [nextCodec0, nextCodec1]
            self.nextTextEmbedInBuf = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "Talker.NextTextIn")
            self.codesOutBuf = try runtime.makeSharedBuffer(byteCount: max(16, cfg.numCodeGroups * 4), label: "Talker.CodesOut")
            self.introspectOutBuf = try runtime.makeSharedBuffer(byteCount: 16, label: "Talker.Introspect")
            self.actA = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "Talker.ActA")
            self.actB = try runtime.makeSharedBuffer(byteCount: tHiddenBytes, label: "Talker.ActB")
            self.qBuf = try runtime.makeSharedBuffer(byteCount: tQBytes, label: "Talker.Q")
            self.kBuf = try runtime.makeSharedBuffer(byteCount: tKVBytes, label: "Talker.K")
            self.vBuf = try runtime.makeSharedBuffer(byteCount: tKVBytes, label: "Talker.V")
            self.sdpaBuf = try runtime.makeSharedBuffer(byteCount: tQBytes, label: "Talker.SDPA")
            self.mlpGateBuf = try runtime.makeSharedBuffer(byteCount: tInterBytes, label: "Talker.MLPGate")
            self.mlpUpBuf = try runtime.makeSharedBuffer(byteCount: tInterBytes, label: "Talker.MLPUp")
            self.logitsBuf = try runtime.makeSharedBuffer(byteCount: tLogitsBytes, label: "Talker.Logits")

            self.cpEmbedInBuf = try runtime.makeSharedBuffer(byteCount: cpInBytes, label: "Talker.CP.EmbedIn")
            self.cpActA = try runtime.makeSharedBuffer(byteCount: cpHiddenBytes, label: "Talker.CP.ActA")
            self.cpActB = try runtime.makeSharedBuffer(byteCount: cpHiddenBytes, label: "Talker.CP.ActB")
            self.cpQBuf = try runtime.makeSharedBuffer(byteCount: cpQBytes, label: "Talker.CP.Q")
            self.cpKBuf = try runtime.makeSharedBuffer(byteCount: cpKVActBytes, label: "Talker.CP.K")
            self.cpVBuf = try runtime.makeSharedBuffer(byteCount: cpKVActBytes, label: "Talker.CP.V")
            self.cpSDPABuf = try runtime.makeSharedBuffer(byteCount: cpQBytes, label: "Talker.CP.SDPA")
            self.cpGateBuf = try runtime.makeSharedBuffer(byteCount: cpInterBytes, label: "Talker.CP.Gate")
            self.cpUpBuf = try runtime.makeSharedBuffer(byteCount: cpInterBytes, label: "Talker.CP.Up")
            self.cpLogitsBuf = try runtime.makeSharedBuffer(byteCount: cpLogitsBytes, label: "Talker.CP.Logits")
            self.talkerSampleParamBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "Talker.SampleP")
            self.addCountBuf = try runtime.makeConstantBuffer(UInt32(cfg.hiddenSize), label: "Talker.AddCount")

            let allScratch: [any MTLBuffer] = cpKs + cpVs + m1TalkerParams.buffers + cpParams.buffers + nextCodecEmbedBufs + [
                seenMaskBuf, nextTextEmbedInBuf, codesOutBuf, introspectOutBuf,
                actA, actB, qBuf, kBuf, vBuf, sdpaBuf, mlpGateBuf, mlpUpBuf, logitsBuf,
                cpEmbedInBuf, cpActA, cpActB, cpQBuf, cpKBuf, cpVBuf, cpSDPABuf, cpGateBuf, cpUpBuf, cpLogitsBuf,
                talkerSampleParamBuf, addCountBuf,
            ]
            self.scratchBuffers = allScratch
            self.scratchResidency = try runtime.makeResidencySet(buffers: allScratch, label: "Vocello.Talker.ScratchRes")
            runtime.attachResidencySet(self.scratchResidency)
        }
    }

    struct TalkerBatchEmbedDenseParams: BitwiseCopyable {
        var batchSize: UInt32
        var dim: UInt32
        var vocabSize: UInt32
        var codeGroupStride: UInt32
        var codeOffset: UInt32
        var dstRowStride: UInt32
        var dstRowBase: UInt32
        var flags: UInt32
    }

    struct TalkerBatchSumCodecEmbedsParams: BitwiseCopyable {
        var batchSize: UInt32
        var dim: UInt32
        var numGroups: UInt32
        var talkerVocab: UInt32
        var cpVocab: UInt32
        var flags: UInt32
        var activeMask: UInt32
    }

    private struct WeakBatchSession {
        weak var session: Metal4TalkerBatchSession?
    }

    public let configuration: Configuration
    public private(set) var isHibernated: Bool = false

    let runtime: Metal4Runtime
    let mapped: MappedSafetensors
    public var weightFileBytes: Int { mapped.fileByteLength }
    public var weightBufferBytes: Int { mapped.buffer.length }
    private let residencySet: any MTLResidencySet
    // Masked linear arguments still need distinct, resident bindings.
    private let unusedBias: any MTLBuffer
    private let unusedResidual: any MTLBuffer
    /// Pre-coalesced page-aligned byte spans for active Talker + Code Predictor weights
    /// (explicitly excluding the 315 MB `talker.model.text_embedding.*` table and
    /// `speaker_encoder.*` so `wake()` never prefetches cold pages via `MADV_WILLNEED`).
    internal let wakePrefetchByteRanges: [Range<Int>]
    private var liveBatchSessions: [WeakBatchSession] = []
    let codecEmbedTablePtrsBuf: (any MTLBuffer)?
    let codecEmbedSumFlags: UInt32

    private let textEmbedding: EmbeddingWeights
    private let textProjFC1: LinearWeights
    private let textProjFC2: LinearWeights
    let codecEmbedding: EmbeddingWeights
    let talkerLayers: [DecoderLayerWeights]
    let talkerNorm: NormWeights
    let codecHead: LinearWeights

    let mtpProjection: LinearWeights?
    let cpCodecEmbeddings: [EmbeddingWeights]
    let cpLayers: [DecoderLayerWeights]
    let cpNorm: NormWeights
    let cpLMHeads: [LinearWeights]

    let q4GemvPipe: any MTLComputePipelineState
    let q8GemvPipe: any MTLComputePipelineState
    let denseGemvPipe: any MTLComputePipelineState
    let q4GateUpSwigluPipe: any MTLComputePipelineState
    let rmsnormQKVGemvPipe: any MTLComputePipelineState
    let rmsnormQKVGemvR2Pipe: any MTLComputePipelineState
    let rmsnormQ4GateUpSwigluPipe: any MTLComputePipelineState
    let rmsnormQ4GateUpSwigluR2Pipe: any MTLComputePipelineState
    let rmsnormQ4GemvPipe: any MTLComputePipelineState
    let sumCodecEmbedsPipe: any MTLComputePipelineState
    let q4GemmTiledPipe: any MTLComputePipelineState
    let q8GemmTiledPipe: any MTLComputePipelineState
    let denseGemmTiledPipe: any MTLComputePipelineState
    struct PromptTails {
        let last8: any MTLComputePipelineState
        let last16: any MTLComputePipelineState

        static func load(
            _ kind: String, pipeline: (String) throws -> any MTLComputePipelineState
        ) throws -> Self? {
            try Metal4Runtime.optionalPipelines {
                try Self(
                    last8: pipeline("vocello_talker_\(kind)_gemm_tiled_f32_last8"),
                    last16: pipeline("vocello_talker_\(kind)_gemm_tiled_f32_last16")
                )
            }
        }

        func finalGroup(rows: Int, width: Int, columns: Int) -> (any MTLComputePipelineState)? {
            // Up to eight full groups before the tail. This includes the
            // measured Clone prefixes without extrapolating to long contexts.
            guard rows > 4, rows / 32 <= 8, width >= 1_024, columns >= 1_024 else { return nil }
            switch rows % 32 {
            case 1 ... 8: return last8
            case 9 ... 16: return last16
            default: return nil
            }
        }
    }

    private let q4PromptTails: PromptTails?
    private let q8PromptTails: PromptTails?
    let rmsNormPipe: any MTLComputePipelineState
    private let swigluPipe: any MTLComputePipelineState
    let vecAddPipe: any MTLComputePipelineState
    let embedQ8Pipe: any MTLComputePipelineState
    let embedDensePipe: any MTLComputePipelineState
    let qkNormRopeKVPipe: any MTLComputePipelineState
    let gqaSDPAPipe: any MTLComputePipelineState
    let gqaSDPADecodePipe: any MTLComputePipelineState
    private let linearDecodePipe: (any MTLComputePipelineState)?

    func decodeAttentionPipeline(for mode: KVCacheMode) -> any MTLComputePipelineState {
        if mode == .linear, let linearDecodePipe { return linearDecodePipe }
        return gqaSDPADecodePipe
    }
    let samplePipe: any MTLComputePipelineState
    let cpFusedAttnPipe: any MTLComputePipelineState
    let cpSampleAndEmbedPipe: any MTLComputePipelineState
    struct PredictorPipelines {
        let sample: any MTLComputePipelineState
        let sampleAndEmbed: any MTLComputePipelineState

        // The two optional pipelines are one route. A compiler or device
        // capability rejection must leave the general sampler usable.
        static func load(_ pipeline: (String) throws -> any MTLComputePipelineState) throws -> Self? {
            try Metal4Runtime.optionalPipelines {
                try Self(
                    sample: pipeline("vocello_talker_cp_top50_f32"),
                    sampleAndEmbed: pipeline("vocello_talker_cp_top50_and_embed_f32")
                )
            }
        }
    }

    private let cpTop50: PredictorPipelines?

    // Weight-sharing B=1..4 batched decode pipelines (specialized for R = 1, 2, 3, 4; zero spills)
    let batchQ4GemvPipes: [any MTLComputePipelineState]
    let batchQ8GemvPipes: [any MTLComputePipelineState]
    let batchDenseGemvPipes: [any MTLComputePipelineState]
    let batchQ4GateUpSwigluPipes: [any MTLComputePipelineState]
    let batchEmbedDensePipe: any MTLComputePipelineState
    let batchSumCodecEmbedsPipe: any MTLComputePipelineState

    #if os(iOS)
    private static let maxPooledPrefillSeqLen = 256
    #else
    private static let maxPooledPrefillSeqLen = 512
    #endif

    private final class PrefillScratchPool {
        let capacitySeqLen: Int
        let actA: any MTLBuffer
        let actB: any MTLBuffer
        let qBuf: any MTLBuffer
        let kBuf: any MTLBuffer
        let vBuf: any MTLBuffer
        let sdpaBuf: any MTLBuffer
        let gateBuf: any MTLBuffer
        let upBuf: any MTLBuffer
        let residencySet: any MTLResidencySet
        let buffers: [any MTLBuffer]

        init(
            capacitySeqLen: Int,
            hBytes: Int,
            qBytes: Int,
            kvBytes: Int,
            mBytes: Int,
            runtime: Metal4Runtime
        ) throws {
            self.capacitySeqLen = capacitySeqLen
            self.actA = try runtime.makeSharedBuffer(byteCount: max(16, hBytes), label: "Talker.PfA")
            self.actB = try runtime.makeSharedBuffer(byteCount: max(16, hBytes), label: "Talker.PfB")
            self.qBuf = try runtime.makeSharedBuffer(byteCount: max(16, qBytes), label: "Talker.PfQ")
            self.kBuf = try runtime.makeSharedBuffer(byteCount: max(16, kvBytes), label: "Talker.PfK")
            self.vBuf = try runtime.makeSharedBuffer(byteCount: max(16, kvBytes), label: "Talker.PfV")
            self.sdpaBuf = try runtime.makeSharedBuffer(byteCount: max(16, qBytes), label: "Talker.PfSDPA")
            self.gateBuf = try runtime.makeSharedBuffer(byteCount: max(16, mBytes), label: "Talker.PfGate")
            self.upBuf = try runtime.makeSharedBuffer(byteCount: max(16, mBytes), label: "Talker.PfUp")
            let bufs: [any MTLBuffer] = [actA, actB, qBuf, kBuf, vBuf, sdpaBuf, gateBuf, upBuf]
            self.buffers = bufs
            self.residencySet = try runtime.makeResidencySet(buffers: bufs, label: "Vocello.Talker.PrefillScratchRes")
            runtime.attachResidencySet(self.residencySet)
        }
    }

    private var decodeState: DecodeState?
    var historyPlan: Metal4HistoryPlan?
    private var prefillScratchPool: PrefillScratchPool?
    var pooledPrefillRows: Int { prefillScratchPool?.capacitySeqLen ?? 0 }
    var prefillScratchBytes: Int { prefillScratchPool?.buffers.reduce(0) { $0 + $1.length } ?? 0 }
    private var lastSubmittedEvent: UInt64 = 0

    public convenience init(
        weightsURL: URL,
        runtime: Metal4Runtime,
        rmsNormEps: Float = 1e-6,
        ropeTheta: Float = 1_000_000.0,
        mropeSection: [Int] = [24, 20, 20],
        codecEosTokenId: Int = 2_150,
        codecVocabSize: Int = 2_048,
        maxPositionEmbeddings: Int = 32_768,
        kvCachePrecision: KVCachePrecision = .fp16
    ) throws {
        let mapped = try MappedSafetensors(url: weightsURL, device: runtime.device)
        try self.init(
            mapped: mapped,
            runtime: runtime,
            rmsNormEps: rmsNormEps,
            ropeTheta: ropeTheta,
            mropeSection: mropeSection,
            codecEosTokenId: codecEosTokenId,
            codecVocabSize: codecVocabSize,
            maxPositionEmbeddings: maxPositionEmbeddings,
            kvCachePrecision: kvCachePrecision
        )
    }

    public init(
        mapped: MappedSafetensors,
        runtime: Metal4Runtime,
        rmsNormEps: Float = 1e-6,
        ropeTheta: Float = 1_000_000.0,
        mropeSection: [Int] = [24, 20, 20],
        codecEosTokenId: Int = 2_150,
        codecVocabSize: Int = 2_048,
        maxPositionEmbeddings: Int = 32_768,
        kvCachePrecision: KVCachePrecision = .fp16
    ) throws {
        guard rmsNormEps > 0 && rmsNormEps.isFinite else {
            throw Metal4Error.invalidInput("Talker rmsNormEps must be finite and > 0.")
        }
        guard ropeTheta > 0 && ropeTheta.isFinite else {
            throw Metal4Error.invalidInput("Talker ropeTheta must be finite and > 0.")
        }
        guard mropeSection.count == 3, mropeSection.allSatisfy({ $0 >= 0 && $0 <= 64 }) else {
            throw Metal4Error.invalidInput("Talker mropeSection must have 3 entries in 0...64.")
        }
        guard maxPositionEmbeddings > 0, maxPositionEmbeddings <= Int(Int32.max) else {
            throw Metal4Error.invalidInput("Talker maxPositionEmbeddings out of bounds.")
        }
        guard runtime.maxArgumentBuffers >= 15 else {
            throw Metal4Error.invalidInput("Metal4Runtime requires maxArgumentBuffers >= 15 for Talker.")
        }

        self.runtime = runtime
        self.mapped = mapped

        self.q4GemvPipe = try runtime.pipeline(named: "vocello_talker_q4_gemv_f32")
        self.q8GemvPipe = try runtime.pipeline(named: "vocello_talker_q8_gemv_f32")
        self.denseGemvPipe = try runtime.pipeline(named: "vocello_talker_dense_gemv_f32")
        self.q4GateUpSwigluPipe = try runtime.pipeline(named: "vocello_talker_q4_gate_up_swiglu_gemv_f32")
        self.rmsnormQKVGemvPipe = try runtime.pipeline(named: "vocello_talker_rmsnorm_qkv_gemv_f32")
        self.rmsnormQKVGemvR2Pipe = try runtime.pipeline(named: "vocello_talker_rmsnorm_qkv_gemv_r2_f32")
        self.rmsnormQ4GateUpSwigluPipe = try runtime.pipeline(named: "vocello_talker_rmsnorm_q4_gate_up_swiglu_gemv_f32")
        self.rmsnormQ4GateUpSwigluR2Pipe = try runtime.pipeline(named: "vocello_talker_rmsnorm_q4_gate_up_swiglu_gemv_r2_f32")
        self.rmsnormQ4GemvPipe = try runtime.pipeline(named: "vocello_talker_rmsnorm_q4_gemv_f32")
        self.sumCodecEmbedsPipe = try runtime.pipeline(named: "vocello_talker_sum_codec_embeds_f32")
        self.q4GemmTiledPipe = try runtime.pipeline(named: "vocello_talker_q4_gemm_tiled_f32")
        self.q8GemmTiledPipe = try runtime.pipeline(named: "vocello_talker_q8_gemm_tiled_f32")
        self.denseGemmTiledPipe = try runtime.pipeline(named: "vocello_talker_dense_gemm_tiled_f32")
        if runtime.usesApple10Kernels {
            self.q4PromptTails = try PromptTails.load("q4", pipeline: runtime.pipeline(named:))
            self.q8PromptTails = try PromptTails.load("q8", pipeline: runtime.pipeline(named:))
        } else {
            self.q4PromptTails = nil
            self.q8PromptTails = nil
        }
        self.rmsNormPipe = try runtime.pipeline(named: "vocello_talker_rmsnorm_f32")
        self.swigluPipe = try runtime.pipeline(named: "vocello_talker_swiglu_inplace_f32")
        self.vecAddPipe = try runtime.pipeline(named: "vocello_talker_vec_add_f32")
        self.embedQ8Pipe = try runtime.pipeline(named: "vocello_talker_embed_q8_f32")
        self.embedDensePipe = try runtime.pipeline(named: "vocello_talker_embed_dense_f32")
        self.qkNormRopeKVPipe = try runtime.pipeline(named: "vocello_talker_qk_norm_rope_kv_f32")
        self.gqaSDPAPipe = try runtime.pipeline(named: "vocello_talker_gqa_sdpa_f32")
        self.gqaSDPADecodePipe = try runtime.pipeline(named: "vocello_talker_gqa_sdpa_decode_f32")
        self.samplePipe = try runtime.pipeline(named: "vocello_talker_sample_and_introspect_f32")
        self.cpFusedAttnPipe = try runtime.pipeline(named: "vocello_talker_cp_fused_qk_rope_kv_sdpa_f32")
        self.cpSampleAndEmbedPipe = try runtime.pipeline(named: "vocello_talker_cp_sample_and_embed_f32")

        self.batchQ4GemvPipes = try (1 ... 4).map { try runtime.pipeline(named: "vocello_talker_batch_q4_gemv_r\($0)_f32") }
        self.batchQ8GemvPipes = try (1 ... 4).map { try runtime.pipeline(named: "vocello_talker_batch_q8_gemv_r\($0)_f32") }
        self.batchDenseGemvPipes = try (1 ... 4).map { try runtime.pipeline(named: "vocello_talker_batch_dense_gemv_r\($0)_f32") }
        self.batchQ4GateUpSwigluPipes = try (1 ... 4).map { try runtime.pipeline(named: "vocello_talker_batch_q4_gate_up_swiglu_gemv_r\($0)_f32") }
        self.batchEmbedDensePipe = try runtime.pipeline(named: "vocello_talker_batch_embed_dense_f32")
        self.batchSumCodecEmbedsPipe = try runtime.pipeline(named: "vocello_talker_batch_sum_codec_embeds_f32")

        let baseAddr = mapped.buffer.gpuAddress

        func requireAligned(_ name: String) throws -> (view: SafetensorsTensorView, addr: UInt64) {
            let v = try mapped.tensor(name)
            let align = (v.dtype == .u32 || v.dtype == .f32) ? 4 : 2
            guard v.byteOffset % align == 0 else {
                throw Metal4Error.invalidInput("Talker tensor \(name) offset \(v.byteOffset) is not \(align)-byte aligned.")
            }
            return (v, baseAddr + UInt64(v.byteOffset))
        }

        func loadNorm(_ name: String, expectedDim: Int? = nil) throws -> NormWeights {
            let (v, addr) = try requireAligned(name)
            guard v.shape.count == 1, v.shape[0] > 0 else {
                throw Metal4Error.shapeMismatch("\(name): expected 1D norm weight, got \(v.shape)")
            }
            if let expectedDim, v.shape[0] != expectedDim {
                throw Metal4Error.shapeMismatch("\(name): expected [\(expectedDim)], got \(v.shape)")
            }
            guard v.dtype == .bf16 || v.dtype == .f32 else {
                throw Metal4Error.invalidInput("\(name): expected BF16 or F32, got \(v.dtype.rawValue)")
            }
            return NormWeights(addr: addr, isBF16: v.dtype == .bf16, dim: v.shape[0])
        }

        func loadEmbedding(_ prefix: String) throws -> EmbeddingWeights {
            let (wV, wAddr) = try requireAligned("\(prefix).weight")
            guard wV.shape.count == 2, wV.shape[0] > 0, wV.shape[1] > 0 else {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected 2D embedding, got \(wV.shape)")
            }
            if mapped.tensors["\(prefix).scales"] != nil {
                let (sV, sAddr) = try requireAligned("\(prefix).scales")
                let (bV, bAddr) = try requireAligned("\(prefix).biases")
                guard wV.dtype == .u32, sV.dtype == .bf16, bV.dtype == .bf16,
                      sV.shape == bV.shape, sV.shape.count == 2, sV.shape[0] == wV.shape[0], sV.shape[1] > 0 else {
                    throw Metal4Error.shapeMismatch("\(prefix): invalid quantized embedding scales/biases")
                }
                let dim = wV.shape[1] * 4 // Q8: 4 bytes per uint32
                guard dim % sV.shape[1] == 0 else {
                    throw Metal4Error.shapeMismatch("\(prefix): Q8 embedding dim \(dim) not divisible by groups \(sV.shape[1])")
                }
                let gs = dim / sV.shape[1]
                guard gs == 32 || gs == 64 else {
                    throw Metal4Error.invalidInput("\(prefix): unsupported Q8 embedding groupSize \(gs)")
                }
                return EmbeddingWeights(
                    encoding: .q8(weightAddr: wAddr, scalesAddr: sAddr, biasesAddr: bAddr, groupSize: gs),
                    vocabSize: wV.shape[0],
                    dim: dim
                )
            } else {
                guard wV.dtype == .bf16 || wV.dtype == .f32 else {
                    throw Metal4Error.invalidInput("\(prefix).weight: expected BF16 or F32, got \(wV.dtype.rawValue)")
                }
                return EmbeddingWeights(
                    encoding: .dense(weightAddr: wAddr, isF32: wV.dtype == .f32),
                    vocabSize: wV.shape[0],
                    dim: wV.shape[1]
                )
            }
        }

        func loadLinear(_ prefix: String, expectedIn: Int, expectedOut: Int? = nil) throws -> LinearWeights {
            let (wV, wAddr) = try requireAligned("\(prefix).weight")
            guard wV.shape.count == 2, wV.shape[0] > 0, wV.shape[1] > 0 else {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected 2D linear weight, got \(wV.shape)")
            }
            let outF = wV.shape[0]
            if let expectedOut, outF != expectedOut {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected outFeatures=\(expectedOut), got \(outF)")
            }

            let encoding: LinearEncoding
            let inF: Int
            if mapped.tensors["\(prefix).scales"] != nil {
                let (sV, sAddr) = try requireAligned("\(prefix).scales")
                let (bV, bAddr) = try requireAligned("\(prefix).biases")
                guard wV.dtype == .u32, sV.dtype == .bf16, bV.dtype == .bf16,
                      sV.shape == bV.shape, sV.shape.count == 2, sV.shape[0] == outF, sV.shape[1] > 0 else {
                    throw Metal4Error.shapeMismatch("\(prefix): invalid quantized scales/biases shapes \(sV.shape) / \(bV.shape)")
                }
                let groups = sV.shape[1]
                let packedCols = wV.shape[1]
                if packedCols * 8 == expectedIn {
                    let gs = expectedIn / groups
                    guard expectedIn % groups == 0, gs == 32 || gs == 64 else {
                        throw Metal4Error.shapeMismatch("\(prefix): invalid Q4 groupSize for in=\(expectedIn), groups=\(groups)")
                    }
                    inF = expectedIn
                    encoding = .q4(weightAddr: wAddr, scalesAddr: sAddr, biasesAddr: bAddr, groupSize: gs)
                } else if packedCols * 4 == expectedIn {
                    let gs = expectedIn / groups
                    guard expectedIn % groups == 0, gs == 32 || gs == 64 else {
                        throw Metal4Error.shapeMismatch("\(prefix): invalid Q8 groupSize for in=\(expectedIn), groups=\(groups)")
                    }
                    inF = expectedIn
                    encoding = .q8(weightAddr: wAddr, scalesAddr: sAddr, biasesAddr: bAddr, groupSize: gs)
                } else {
                    throw Metal4Error.shapeMismatch("\(prefix).weight: packedCols \(packedCols) does not match Q4 or Q8 for inFeatures=\(expectedIn)")
                }
            } else {
                guard wV.dtype == .bf16 || wV.dtype == .f32 else {
                    throw Metal4Error.invalidInput("\(prefix).weight: expected BF16 or F32, got \(wV.dtype.rawValue)")
                }
                inF = wV.shape[1]
                guard inF == expectedIn else {
                    throw Metal4Error.shapeMismatch("\(prefix).weight: expected inFeatures=\(expectedIn), got \(inF)")
                }
                encoding = .dense(weightAddr: wAddr, isF32: wV.dtype == .f32)
            }

            var addBiasAddr: UInt64 = 0
            var addBiasIsBF16 = false
            if mapped.tensors["\(prefix).bias"] != nil {
                let (abV, abAddr) = try requireAligned("\(prefix).bias")
                guard abV.shape == [outF], abV.dtype == .bf16 || abV.dtype == .f32 else {
                    throw Metal4Error.shapeMismatch("\(prefix).bias: expected [\(outF)] BF16/F32, got \(abV.shape) \(abV.dtype.rawValue)")
                }
                addBiasAddr = abAddr
                addBiasIsBF16 = (abV.dtype == .bf16)
            }
            return LinearWeights(
                encoding: encoding,
                addBiasAddr: addBiasAddr,
                addBiasIsBF16: addBiasIsBF16,
                inFeatures: inF,
                outFeatures: outF
            )
        }

        // 1. Discover Talker dimensions & weights
        self.textEmbedding = try loadEmbedding("talker.model.text_embedding")
        self.codecEmbedding = try loadEmbedding("talker.model.codec_embedding")
        guard case .dense = codecEmbedding.encoding else {
            throw Metal4Error.invalidInput("talker.model.codec_embedding must be dense BF16 or F32.")
        }
        let hiddenSize = codecEmbedding.dim
        let vocabSize = codecEmbedding.vocabSize
        let textHiddenSize = textEmbedding.dim
        let textVocabSize = textEmbedding.vocabSize
        guard vocabSize >= 1 && vocabSize <= 4_096 else {
            throw Metal4Error.shapeMismatch("Talker vocabSize \(vocabSize) must be in 1...4096.")
        }
        guard codecVocabSize >= 1 && codecVocabSize <= vocabSize else {
            throw Metal4Error.invalidInput("Talker codecVocabSize \(codecVocabSize) must be in 1...\(vocabSize).")
        }
        guard codecEosTokenId >= 0 && codecEosTokenId < vocabSize else {
            throw Metal4Error.invalidInput("Talker codecEosTokenId \(codecEosTokenId) out of bounds [0, \(vocabSize)).")
        }

        self.textProjFC1 = try loadLinear("talker.text_projection.linear_fc1", expectedIn: textHiddenSize, expectedOut: textHiddenSize)
        self.textProjFC2 = try loadLinear("talker.text_projection.linear_fc2", expectedIn: textHiddenSize, expectedOut: hiddenSize)

        let qNorm0 = try loadNorm("talker.model.layers.0.self_attn.q_norm.weight")
        let headDim = qNorm0.dim
        guard headDim >= 2 && headDim <= 128 && (headDim & 1) == 0 else {
            throw Metal4Error.shapeMismatch("Talker headDim \(headDim) must be even in 2...128.")
        }
        guard mropeSection.allSatisfy({ $0 <= headDim / 2 }), mropeSection.reduce(0, +) <= headDim / 2 else {
            throw Metal4Error.invalidInput("Talker mropeSection \(mropeSection) exceeds headDim/2 (\(headDim / 2)).")
        }
        let qProj0 = try loadLinear("talker.model.layers.0.self_attn.q_proj", expectedIn: hiddenSize)
        let kProj0 = try loadLinear("talker.model.layers.0.self_attn.k_proj", expectedIn: hiddenSize)
        let gate0 = try loadLinear("talker.model.layers.0.mlp.gate_proj", expectedIn: hiddenSize)
        guard qProj0.outFeatures % headDim == 0, kProj0.outFeatures % headDim == 0 else {
            throw Metal4Error.shapeMismatch("Talker Q/K projection dims not divisible by headDim \(headDim).")
        }
        let numQHeads = qProj0.outFeatures / headDim
        let numKVHeads = kProj0.outFeatures / headDim
        guard numQHeads > 0, numKVHeads > 0, numQHeads % numKVHeads == 0 else {
            throw Metal4Error.shapeMismatch("Invalid Talker GQA heads numQ=\(numQHeads), numKV=\(numKVHeads).")
        }
        let intermediateSize = gate0.outFeatures

        var numLayers = 0
        while mapped.tensors["talker.model.layers.\(numLayers).input_layernorm.weight"] != nil {
            numLayers += 1
        }
        guard numLayers > 0 else {
            throw Metal4Error.missingTensor("talker.model.layers.0.input_layernorm.weight")
        }

        var tLayers: [DecoderLayerWeights] = []
        tLayers.reserveCapacity(numLayers)
        for i in 0 ..< numLayers {
            let p = "talker.model.layers.\(i)"
            tLayers.append(DecoderLayerWeights(
                inputNorm: try loadNorm("\(p).input_layernorm.weight", expectedDim: hiddenSize),
                qProj: try loadLinear("\(p).self_attn.q_proj", expectedIn: hiddenSize, expectedOut: numQHeads * headDim),
                kProj: try loadLinear("\(p).self_attn.k_proj", expectedIn: hiddenSize, expectedOut: numKVHeads * headDim),
                vProj: try loadLinear("\(p).self_attn.v_proj", expectedIn: hiddenSize, expectedOut: numKVHeads * headDim),
                oProj: try loadLinear("\(p).self_attn.o_proj", expectedIn: numQHeads * headDim, expectedOut: hiddenSize),
                qNorm: try loadNorm("\(p).self_attn.q_norm.weight", expectedDim: headDim),
                kNorm: try loadNorm("\(p).self_attn.k_norm.weight", expectedDim: headDim),
                postNorm: try loadNorm("\(p).post_attention_layernorm.weight", expectedDim: hiddenSize),
                gateProj: try loadLinear("\(p).mlp.gate_proj", expectedIn: hiddenSize, expectedOut: intermediateSize),
                upProj: try loadLinear("\(p).mlp.up_proj", expectedIn: hiddenSize, expectedOut: intermediateSize),
                downProj: try loadLinear("\(p).mlp.down_proj", expectedIn: intermediateSize, expectedOut: hiddenSize)
            ))
        }
        self.talkerLayers = tLayers
        guard tLayers.allSatisfy({ $0.qNorm.isBF16 == qNorm0.isBF16 && $0.kNorm.isBF16 == qNorm0.isBF16 }) else {
            throw Metal4Error.invalidInput("Talker q_norm and k_norm weights must share uniform dtype across layers.")
        }
        self.talkerNorm = try loadNorm("talker.model.norm.weight", expectedDim: hiddenSize)
        self.codecHead = try loadLinear("talker.codec_head", expectedIn: hiddenSize, expectedOut: vocabSize)

        // 2. Discover CodePredictor dimensions & weights
        let cpNormW = try loadNorm("talker.code_predictor.model.norm.weight")
        let cpHiddenSize = cpNormW.dim
        self.cpNorm = cpNormW

        if mapped.tensors["talker.code_predictor.small_to_mtp_projection.weight"] != nil {
            self.mtpProjection = try loadLinear(
                "talker.code_predictor.small_to_mtp_projection",
                expectedIn: hiddenSize,
                expectedOut: cpHiddenSize
            )
        } else {
            guard cpHiddenSize == hiddenSize else {
                throw Metal4Error.missingTensor("talker.code_predictor.small_to_mtp_projection.weight")
            }
            self.mtpProjection = nil
        }

        let cpQNorm0 = try loadNorm("talker.code_predictor.model.layers.0.self_attn.q_norm.weight")
        let cpHeadDim = cpQNorm0.dim
        guard cpHeadDim >= 2 && cpHeadDim <= 128 && (cpHeadDim & 1) == 0 else {
            throw Metal4Error.shapeMismatch("CodePredictor headDim \(cpHeadDim) must be even in 2...128.")
        }
        let cpQ0 = try loadLinear("talker.code_predictor.model.layers.0.self_attn.q_proj", expectedIn: cpHiddenSize)
        let cpK0 = try loadLinear("talker.code_predictor.model.layers.0.self_attn.k_proj", expectedIn: cpHiddenSize)
        let cpGate0 = try loadLinear("talker.code_predictor.model.layers.0.mlp.gate_proj", expectedIn: cpHiddenSize)
        guard cpQ0.outFeatures % cpHeadDim == 0, cpK0.outFeatures % cpHeadDim == 0 else {
            throw Metal4Error.shapeMismatch("CodePredictor Q/K dims not divisible by cpHeadDim \(cpHeadDim).")
        }
        let cpNumQHeads = cpQ0.outFeatures / cpHeadDim
        let cpNumKVHeads = cpK0.outFeatures / cpHeadDim
        guard cpNumQHeads > 0, cpNumKVHeads > 0, cpNumQHeads % cpNumKVHeads == 0 else {
            throw Metal4Error.shapeMismatch("Invalid CodePredictor GQA heads.")
        }
        let cpIntermediateSize = cpGate0.outFeatures

        var cpNumLayers = 0
        while mapped.tensors["talker.code_predictor.model.layers.\(cpNumLayers).input_layernorm.weight"] != nil {
            cpNumLayers += 1
        }
        guard cpNumLayers > 0 else {
            throw Metal4Error.missingTensor("talker.code_predictor.model.layers.0.input_layernorm.weight")
        }

        var cLayers: [DecoderLayerWeights] = []
        cLayers.reserveCapacity(cpNumLayers)
        for i in 0 ..< cpNumLayers {
            let p = "talker.code_predictor.model.layers.\(i)"
            cLayers.append(DecoderLayerWeights(
                inputNorm: try loadNorm("\(p).input_layernorm.weight", expectedDim: cpHiddenSize),
                qProj: try loadLinear("\(p).self_attn.q_proj", expectedIn: cpHiddenSize, expectedOut: cpNumQHeads * cpHeadDim),
                kProj: try loadLinear("\(p).self_attn.k_proj", expectedIn: cpHiddenSize, expectedOut: cpNumKVHeads * cpHeadDim),
                vProj: try loadLinear("\(p).self_attn.v_proj", expectedIn: cpHiddenSize, expectedOut: cpNumKVHeads * cpHeadDim),
                oProj: try loadLinear("\(p).self_attn.o_proj", expectedIn: cpNumQHeads * cpHeadDim, expectedOut: cpHiddenSize),
                qNorm: try loadNorm("\(p).self_attn.q_norm.weight", expectedDim: cpHeadDim),
                kNorm: try loadNorm("\(p).self_attn.k_norm.weight", expectedDim: cpHeadDim),
                postNorm: try loadNorm("\(p).post_attention_layernorm.weight", expectedDim: cpHiddenSize),
                gateProj: try loadLinear("\(p).mlp.gate_proj", expectedIn: cpHiddenSize, expectedOut: cpIntermediateSize),
                upProj: try loadLinear("\(p).mlp.up_proj", expectedIn: cpHiddenSize, expectedOut: cpIntermediateSize),
                downProj: try loadLinear("\(p).mlp.down_proj", expectedIn: cpIntermediateSize, expectedOut: cpHiddenSize)
            ))
        }
        self.cpLayers = cLayers
        guard cLayers.allSatisfy({ $0.qNorm.isBF16 == cpQNorm0.isBF16 && $0.kNorm.isBF16 == cpQNorm0.isBF16 }) else {
            throw Metal4Error.invalidInput("CodePredictor q_norm and k_norm weights must share uniform dtype across layers.")
        }

        var cpEmbeds: [EmbeddingWeights] = []
        var cpHeads: [LinearWeights] = []
        var headIdx = 0
        while mapped.tensors["talker.code_predictor.lm_head.\(headIdx).weight"] != nil {
            let emb = try loadEmbedding("talker.code_predictor.model.codec_embedding.\(headIdx)")
            guard case .dense = emb.encoding else {
                throw Metal4Error.invalidInput("talker.code_predictor.model.codec_embedding.\(headIdx) must be dense BF16 or F32.")
            }
            guard emb.dim == hiddenSize else {
                throw Metal4Error.shapeMismatch("CP codec_embedding.\(headIdx) dim \(emb.dim) != talker hiddenSize \(hiddenSize)")
            }
            let lm = try loadLinear("talker.code_predictor.lm_head.\(headIdx)", expectedIn: cpHiddenSize, expectedOut: emb.vocabSize)
            cpEmbeds.append(emb)
            cpHeads.append(lm)
            headIdx += 1
        }
        guard !cpHeads.isEmpty else {
            throw Metal4Error.missingTensor("talker.code_predictor.lm_head.0.weight")
        }
        let cpVocabSize = cpHeads[0].outFeatures
        guard cpVocabSize >= 1 && cpVocabSize <= 4_096,
              cpHeads.allSatisfy({ $0.outFeatures == cpVocabSize }) else {
            throw Metal4Error.shapeMismatch("CodePredictor lm_head vocab sizes must be uniform in 1...4096.")
        }
        self.cpCodecEmbeddings = cpEmbeds
        self.cpLMHeads = cpHeads
        if runtime.usesApple10Kernels, kvCachePrecision == .fp16,
           numQHeads == 16, numKVHeads == 8, headDim == 128 {
            self.linearDecodePipe = try Metal4Runtime.optionalPipelines {
                let name = "vocello_talker_gqa_sdpa_linear_fp16"
                let pipe = try runtime.pipeline(named: name)
                guard pipe.threadExecutionWidth == 32, pipe.maxTotalThreadsPerThreadgroup >= 256 else {
                    throw Metal4Error.pipelineCreationFailed(name: name, detail: "Requires eight 32-lane groups.")
                }
                return pipe
            }
        } else {
            self.linearDecodePipe = nil
        }
        if cpVocabSize == 2_048, runtime.usesApple10Kernels {
            self.cpTop50 = try PredictorPipelines.load(runtime.pipeline(named:))
        } else {
            self.cpTop50 = nil
        }

        self.configuration = Configuration(
            hiddenSize: hiddenSize,
            intermediateSize: intermediateSize,
            numLayers: numLayers,
            numQHeads: numQHeads,
            numKVHeads: numKVHeads,
            headDim: headDim,
            vocabSize: vocabSize,
            codecVocabSize: codecVocabSize,
            codecEosTokenId: codecEosTokenId,
            textVocabSize: textVocabSize,
            textHiddenSize: textHiddenSize,
            rmsNormEps: rmsNormEps,
            ropeTheta: ropeTheta,
            mropeSection: mropeSection,
            maxPositionEmbeddings: maxPositionEmbeddings,
            cpHiddenSize: cpHiddenSize,
            cpIntermediateSize: cpIntermediateSize,
            cpNumLayers: cpNumLayers,
            cpNumQHeads: cpNumQHeads,
            cpNumKVHeads: cpNumKVHeads,
            cpHeadDim: cpHeadDim,
            cpVocabSize: cpVocabSize,
            numCodeGroups: 1 + cpHeads.count,
            hasMTPProjection: mtpProjection != nil,
            kvCachePrecision: kvCachePrecision
        )

        var tableOffsets: [UInt64] = []
        var sumFlags: UInt32 = 0
        var allDenseUniform = false
        if case .dense(let tAddr, let tF32) = codecEmbedding.encoding {
            tableOffsets.append(tAddr - baseAddr)
            if tF32 { sumFlags |= 1 }
            var cpFirstF32: Bool?
            var ok = true
            for emb in cpEmbeds {
                if case .dense(let addr, let isF32) = emb.encoding {
                    if let first = cpFirstF32, first != isF32 {
                        ok = false
                        break
                    }
                    cpFirstF32 = isF32
                    tableOffsets.append(addr - baseAddr)
                } else {
                    ok = false
                    break
                }
            }
            if ok {
                if cpFirstF32 == true { sumFlags |= 2 }
                allDenseUniform = true
            }
        }
        if allDenseUniform {
            self.codecEmbedTablePtrsBuf = try runtime.makeSharedBuffer(copying: tableOffsets, label: "Talker.CodecEmbedOffs")
            self.codecEmbedSumFlags = sumFlags
        } else {
            self.codecEmbedTablePtrsBuf = nil
            self.codecEmbedSumFlags = 0
        }

        self.wakePrefetchByteRanges = mapped.coalescedPageAlignedRanges(
            mapped.tensors.values.compactMap { view in
                guard view.name.hasPrefix("talker."),
                      !view.name.hasPrefix("talker.model.text_embedding.") else {
                    return nil
                }
                return view.byteOffset ..< (view.byteOffset + view.byteLength)
            }
        )
        self.unusedBias = try runtime.makeConstantBuffer(Float.zero, label: "Talker.UnusedBias")
        self.unusedResidual = try runtime.makeConstantBuffer(Float.zero, label: "Talker.UnusedResidual")
        var residentBuffers: [any MTLBuffer] = [mapped.buffer, unusedBias, unusedResidual]
        if let ptrsBuf = self.codecEmbedTablePtrsBuf {
            residentBuffers.append(ptrsBuf)
        }
        self.residencySet = try runtime.makeResidencySet(buffers: residentBuffers, label: "Vocello.Talker.WeightsRes")
        runtime.attachResidencySet(self.residencySet)
        mapped.retainResidency()
    }

    deinit {
        runtime.drainCompletedSubmissions()
        if let pool = prefillScratchPool {
            runtime.detachResidencySet(pool.residencySet)
            prefillScratchPool = nil
        }
        if let state = decodeState {
            if let kvRes = state.kvResidency {
                runtime.detachResidencySet(kvRes)
            }
            runtime.detachResidencySet(state.scratchResidency)
        }
        if !isHibernated {
            runtime.detachResidencySet(residencySet)
            mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        } else {
            mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        }
    }

    private func releasePrefillScratch() {
        if let pool = prefillScratchPool {
            runtime.detachResidencySet(pool.residencySet)
            prefillScratchPool = nil
        }
    }

    func trimIdlePrefillScratch() {
        guard decodeState == nil, (try? runtime.requireIdle()) != nil else { return }
        releasePrefillScratch()
    }

    private func acquirePrefillScratch(seqLen: Int) throws -> PrefillScratchPool {
        if let existing = prefillScratchPool, existing.capacitySeqLen >= seqLen {
            historyPlan?.observe?("prefillReuseBytes", seqLen, prefillScratchBytes)
            return existing
        }
        let maxCap = min(Self.maxPooledPrefillSeqLen, configuration.maxPositionEmbeddings)
        guard seqLen > 0, seqLen <= maxCap else {
            throw Metal4Error.invalidInput("Prefill is outside the scratch pool range.")
        }
        var targetCap = min(64, maxCap)
        while targetCap < seqLen {
            let (doubled, ovf) = targetCap.multipliedReportingOverflow(by: 2)
            targetCap = ovf ? maxCap : min(maxCap, doubled)
        }
        targetCap = max(seqLen, targetCap)
        let cfg = configuration
        let hBytes = try checkedFloatBytes(try checkedMul(targetCap, cfg.hiddenSize, label: "Talker.PfH"), label: "Talker.PfH")
        let qDim = try checkedMul(cfg.numQHeads, cfg.headDim, label: "Talker.PfQDim")
        let qBytes = try checkedFloatBytes(try checkedMul(targetCap, qDim, label: "Talker.PfQ"), label: "Talker.PfQ")
        let kvDim = try checkedMul(cfg.numKVHeads, cfg.headDim, label: "Talker.PfKVDim")
        let kvBytes = try checkedFloatBytes(try checkedMul(targetCap, kvDim, label: "Talker.PfKV"), label: "Talker.PfKV")
        let mBytes = try checkedFloatBytes(try checkedMul(targetCap, cfg.intermediateSize, label: "Talker.PfM"), label: "Talker.PfM")
        let newPool = try PrefillScratchPool(
            capacitySeqLen: targetCap,
            hBytes: hBytes,
            qBytes: qBytes,
            kvBytes: kvBytes,
            mBytes: mBytes,
            runtime: runtime
        )
        releasePrefillScratch()
        prefillScratchPool = newPool
        historyPlan?.observe?("prefillNewBytes", seqLen, prefillScratchBytes)
        return newPool
    }

    /// Releases all persistent KV caches, decode scratch buffers, and repetition state immediately.
    public func resetState() {
        historyPlan = nil
        if let state = decodeState {
            if let kvRes = state.kvResidency {
                runtime.detachResidencySet(kvRes)
                state.kvResidency = nil
            }
            runtime.detachResidencySet(state.scratchResidency)
        }
        decodeState = nil
    }

    /// Releases decode KV/scratch caches (including any live batch sessions), detaches GPU weight
    /// residency, and advises Darwin VM (`MADV_DONTNEED`) when no sibling engine shares residency
    /// on the underlying mapping.
    public func hibernate() {
        runtime.drainCompletedSubmissions()
        resetState()
        releasePrefillScratch()
        liveBatchSessions = liveBatchSessions.filter { $0.session != nil }
        for box in liveBatchSessions {
            box.session?.hibernate()
        }
        if isHibernated {
            mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
            return
        }
        runtime.detachResidencySet(residencySet)
        mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        isHibernated = true
    }

    /// Re-attaches weight residency ahead of synthesis (also invoked automatically on demand),
    /// prefetching only active Talker/Code-Predictor pages while keeping `text_embedding` demand-paged.
    public func wake() {
        guard isHibernated else { return }
        runtime.attachResidencySet(residencySet)
        mapped.retainResidency(willNeedByteRanges: wakePrefetchByteRanges)
        isHibernated = false
    }

    /// Creates a weight-sharing `B = 1..4` batched decode session backed by this engine's zero-copy weights.
    /// Each slot maintains independent KV history, repetition state, and Philox4x32-10 seed while
    /// producing bit-identical tokens to `B = 1` decode.
    public func makeBatchSession(
        batchSize: Int,
        cacheMode: KVCacheMode = .linear
    ) throws -> Metal4TalkerBatchSession {
        guard batchSize >= 1 && batchSize <= 4 else {
            throw Metal4Error.invalidInput("Metal4TalkerBatchSession requires batchSize in 1...4 (got \(batchSize)).")
        }
        try validateCacheMode(cacheMode)
        wake()
        let session = try Metal4TalkerBatchSession(engine: self, batchSize: batchSize, cacheMode: cacheMode)
        liveBatchSessions = liveBatchSessions.filter { $0.session != nil }
        liveBatchSessions.append(WeakBatchSession(session: session))
        return session
    }

    var allocatedKVCapacity: Int { decodeState?.kvCapacity ?? 0 }
    var kvResidencyForTesting: (any MTLResidencySet)? { decodeState?.kvResidency }
    var kvBuffersForTesting: [any MTLBuffer] {
        guard let decodeState else { return [] }
        return decodeState.talkerKCaches + decodeState.talkerVCaches
    }

    public var currentPositionOffset: Int {
        decodeState?.talkerOffset ?? 0
    }

    // MARK: - Zero-Residency Text & Codec Embeddings (RF-47)

    /// Looks up raw text embeddings directly from `MAP_SHARED` `talker.model.text_embedding`
    /// without loading the full table into resident RAM.
    public func embedTextRaw(tokenIDs: [Int32]) throws -> [Float] {
        guard !tokenIDs.isEmpty else { return [] }
        for tok in tokenIDs {
            guard tok >= 0 && Int(tok) < textEmbedding.vocabSize else {
                throw Metal4Error.invalidInput("Text token ID \(tok) out of bounds [0, \(textEmbedding.vocabSize)).")
            }
        }
        wake()
        let count = tokenIDs.count
        let outElems = try checkedMul(count, textEmbedding.dim, label: "Talker.TextEmbedRaw")
        let tokBuf = try runtime.makeSharedBuffer(copying: tokenIDs, label: "Talker.TextIDs")
        let outBuf = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(outElems, label: "Talker.TextRawOut"), label: "Talker.TextRawOut")
        let paramBuf = try makeEmbedParamBuffer(emb: textEmbedding, count: count)
        try runtime.submitAndWait(temporaryBuffers: [tokBuf, outBuf, paramBuf], retainedBuffers: [mapped.buffer]) { encoder, args in
            encodeEmbedLookup(encoder, args, emb: textEmbedding, tokenBuf: tokBuf, outBuf: outBuf, paramAddr: paramBuf.gpuAddress, count: count)
        }
        return try readFiniteFloats(from: outBuf, count: outElems, label: "text_embedding")
    }

    /// Looks up text embeddings via zero-residency `text_embedding` and projects them through
    /// `text_projection` (`ResizeMLP`: `fc1 -> SiLU -> fc2`) in one single Metal 4 command buffer.
    public func embedTextProjected(tokenIDs: [Int32]) throws -> [Float] {
        try projectPrefix(tokenIDs: tokenIDs, codecIDs: []).text
    }

    /// Two independent lookups share a submission. The role projection keeps
    /// its exact row count, affine parameters, arithmetic and two barriers.
    func projectPrefix(tokenIDs: [Int32], codecIDs: [Int32]) throws -> (text: [Float], codec: [Float]) {
        guard !tokenIDs.isEmpty else { return ([], try embedCodec(tokenIDs: codecIDs)) }
        runtime.markStartup(.projectBegin)
        defer { runtime.markStartup(.projectEnd) }
        for tok in tokenIDs {
            guard tok >= 0 && Int(tok) < textEmbedding.vocabSize else {
                throw Metal4Error.invalidInput("Text token ID \(tok) out of bounds [0, \(textEmbedding.vocabSize)).")
            }
        }
        wake()
        let count = tokenIDs.count
        let rawElems = try checkedMul(count, textEmbedding.dim, label: "Talker.TextProjRaw")
        let outElems = try checkedMul(count, configuration.hiddenSize, label: "Talker.TextProjOut")
        let tokBuf = try runtime.makeSharedBuffer(copying: tokenIDs, label: "Talker.TextIDs")
        let rawBuf = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(rawElems, label: "Talker.TextRaw"), label: "Talker.TextRaw")
        let midBuf = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(rawElems, label: "Talker.TextMid"), label: "Talker.TextMid")
        let outBuf = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(outElems, label: "Talker.TextOut"), label: "Talker.TextOut")
        let embPBuf = try makeEmbedParamBuffer(emb: textEmbedding, count: count)
        let linPBuf = try makeAlignedParamsBuffer([
            makeLinearParams(rows: count, w: textProjFC1, postSilu: true),
            makeLinearParams(rows: count, w: textProjFC2),
        ], label: "Talker.TextProjLinP")

        let codec = codecIDs.isEmpty ? nil : try codecLookup(codecIDs)
        var buffers = [tokBuf, rawBuf, midBuf, outBuf, embPBuf, linPBuf]
        if let codec { buffers += codec.buffers }
        try runtime.submitAndWait(
            temporaryBuffers: buffers,
            retainedBuffers: [mapped.buffer]
        ) { encoder, args in
            if let codec { encodeCodecLookup(codec, encoder, args) }
            encodeEmbedLookup(encoder, args, emb: textEmbedding, tokenBuf: tokBuf, outBuf: rawBuf, paramAddr: embPBuf.gpuAddress, count: count)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeLinear(encoder, args, inBuf: rawBuf, w: textProjFC1, outBuf: midBuf, rows: count, paramAddr: linPBuf.gpuAddress)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeLinear(encoder, args, inBuf: midBuf, w: textProjFC2, outBuf: outBuf, rows: count, paramAddr: linPBuf.gpuAddress + 64)
        }
        let text = try readFiniteFloats(from: outBuf, count: outElems, label: "text_projection")
        return (text, try codec.map(readCodecLookup) ?? [])
    }

    /// Looks up Talker codec embeddings (`talker.model.codec_embedding`).
    public func embedCodec(tokenIDs: [Int32]) throws -> [Float] {
        runtime.markStartup(.codecBegin)
        defer { runtime.markStartup(.codecEnd) }
        guard !tokenIDs.isEmpty else { return [] }
        let codec = try codecLookup(tokenIDs)
        try runtime.submitAndWait(temporaryBuffers: codec.buffers, retainedBuffers: [mapped.buffer]) { encoder, args in
            encodeCodecLookup(codec, encoder, args)
        }
        return try readCodecLookup(codec)
    }

    private struct CodecLookup {
        let input: any MTLBuffer
        let output: any MTLBuffer
        let params: any MTLBuffer
        let count: Int
        let elements: Int
        var buffers: [any MTLBuffer] { [input, output, params] }
    }

    private func codecLookup(_ tokenIDs: [Int32]) throws -> CodecLookup {
        for tok in tokenIDs {
            guard tok >= 0 && Int(tok) < codecEmbedding.vocabSize else {
                throw Metal4Error.invalidInput("Codec token ID \(tok) out of bounds [0, \(codecEmbedding.vocabSize)).")
            }
        }
        wake()
        let count = tokenIDs.count
        let outElems = try checkedMul(count, codecEmbedding.dim, label: "Talker.CodecEmbed")
        let tokBuf = try runtime.makeSharedBuffer(copying: tokenIDs, label: "Talker.CodecIDs")
        let outBuf = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(outElems, label: "Talker.CodecOut"), label: "Talker.CodecOut")
        let paramBuf = try makeEmbedParamBuffer(emb: codecEmbedding, count: count)
        return CodecLookup(input: tokBuf, output: outBuf, params: paramBuf, count: count, elements: outElems)
    }

    private func encodeCodecLookup(
        _ lookup: CodecLookup, _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable
    ) {
        encodeEmbedLookup(encoder, args, emb: codecEmbedding, tokenBuf: lookup.input, outBuf: lookup.output,
                          paramAddr: lookup.params.gpuAddress, count: lookup.count)
    }

    private func readCodecLookup(_ lookup: CodecLookup) throws -> [Float] {
        try readFiniteFloats(from: lookup.output, count: lookup.elements, label: "codec_embedding")
    }

    /// Sums all `numCodeGroups` codec embeddings (`talker.model.codec_embedding` for codebook 0 plus
    /// `talker.code_predictor.model.codec_embedding[q - 1]` for codebooks `1..<numCodeGroups`) across
    /// `frameCount` frames (`codes` row-major `[frameCount, numCodeGroups]`) in one command buffer.
    /// Used for ICL voice-clone reference code prompt assembly.
    public func sumCodecEmbeddings(codes: [Int32], frameCount: Int) throws -> [Float] {
        runtime.markStartup(.codecBegin)
        defer { runtime.markStartup(.codecEnd) }
        guard frameCount >= 0 else {
            throw Metal4Error.invalidInput("sumCodecEmbeddings frameCount must be >= 0 (got \(frameCount)).")
        }
        let groups = configuration.numCodeGroups
        let expectedCount = try checkedMul(frameCount, groups, label: "Talker.SumCodec.Codes")
        guard codes.count == expectedCount else {
            throw Metal4Error.invalidInput(
                "sumCodecEmbeddings expected \(expectedCount) codes for \(frameCount) frames x \(groups) groups (got \(codes.count))."
            )
        }
        guard frameCount > 0 else { return [] }
        guard frameCount <= Int(UInt32.max) else {
            throw Metal4Error.invalidInput("sumCodecEmbeddings frameCount exceeds UInt32.max.")
        }
        for f in 0 ..< frameCount {
            let base = f * groups
            let c0 = codes[base]
            guard c0 >= 0 && Int(c0) < configuration.vocabSize else {
                throw Metal4Error.invalidInput("Codebook 0 token \(c0) at frame \(f) out of bounds [0, \(configuration.vocabSize)).")
            }
            for q in 1 ..< groups {
                let cq = codes[base + q]
                guard cq >= 0 && Int(cq) < configuration.cpVocabSize else {
                    throw Metal4Error.invalidInput("Codebook \(q) token \(cq) at frame \(f) out of bounds [0, \(configuration.cpVocabSize)).")
                }
            }
        }
        wake()

        let dim = configuration.hiddenSize
        let outElems = try checkedMul(frameCount, dim, label: "Talker.SumCodec.Out")
        let codesBuf = try runtime.makeSharedBuffer(copying: codes, label: "Talker.SumCodec.Codes")
        let outBuf = try runtime.makeSharedBuffer(
            byteCount: try checkedFloatBytes(outElems, label: "Talker.SumCodec.Out"),
            label: "Talker.SumCodec.Out"
        )

        var retained: [any MTLBuffer] = [mapped.buffer]
        if let offsBuf = codecEmbedTablePtrsBuf {
            retained.append(offsBuf)
            let paramBuf = try runtime.makeConstantBuffer(
                TalkerBatchSumCodecEmbedsParams(
                    batchSize: UInt32(frameCount),
                    dim: UInt32(dim),
                    numGroups: UInt32(groups),
                    talkerVocab: UInt32(configuration.vocabSize),
                    cpVocab: UInt32(configuration.cpVocabSize),
                    flags: codecEmbedSumFlags,
                    activeMask: 0xFFFF_FFFF
                ),
                label: "Talker.SumCodec.Params"
            )
            try runtime.submitAndWait(
                temporaryBuffers: [codesBuf, outBuf, paramBuf],
                retainedBuffers: retained
            ) { encoder, args in
                args.setAddress(codesBuf.gpuAddress, index: 0)
                args.setAddress(mapped.buffer.gpuAddress, index: 1)
                args.setAddress(offsBuf.gpuAddress, index: 2)
                args.setAddress(outBuf.gpuAddress, index: 3)
                args.setAddress(paramBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(batchSumCodecEmbedsPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (dim + 255) / 256, height: frameCount, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }
        } else {
            func denseTableAddr(_ emb: EmbeddingWeights) throws -> (UInt64, Bool) {
                switch emb.encoding {
                case .dense(let addr, let isF32): return (addr, isF32)
                case .q8: throw Metal4Error.invalidInput("Codec embedding must be dense.")
                }
            }
            let (c0Addr, c0F32) = try denseTableAddr(codecEmbedding)
            var paramsList: [TalkerBatchEmbedDenseParams] = [
                TalkerBatchEmbedDenseParams(
                    batchSize: UInt32(frameCount), dim: UInt32(dim), vocabSize: UInt32(configuration.vocabSize),
                    codeGroupStride: UInt32(groups), codeOffset: 0, dstRowStride: 1, dstRowBase: 0,
                    flags: c0F32 ? 2 : 0
                ),
            ]
            var cpAddrs: [UInt64] = []
            cpAddrs.reserveCapacity(cpCodecEmbeddings.count)
            for (idx, emb) in cpCodecEmbeddings.enumerated() {
                let (addr, isF32) = try denseTableAddr(emb)
                cpAddrs.append(addr)
                paramsList.append(TalkerBatchEmbedDenseParams(
                    batchSize: UInt32(frameCount), dim: UInt32(dim), vocabSize: UInt32(configuration.cpVocabSize),
                    codeGroupStride: UInt32(groups), codeOffset: UInt32(1 + idx), dstRowStride: 1, dstRowBase: 0,
                    flags: (isF32 ? 2 : 0) | 1
                ))
            }
            let paramBuf = try makeAlignedParamsBuffer(paramsList, label: "Talker.SumCodec.UnfusedP")
            try runtime.submitAndWait(
                temporaryBuffers: [codesBuf, outBuf, paramBuf],
                retainedBuffers: retained
            ) { encoder, args in
                args.setAddress(codesBuf.gpuAddress, index: 0)
                args.setAddress(c0Addr, index: 1)
                args.setAddress(outBuf.gpuAddress, index: 2)
                args.setAddress(paramBuf.gpuAddress, index: 3)
                encoder.setComputePipelineState(batchEmbedDensePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (dim + 255) / 256, height: frameCount, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
                for (idx, addr) in cpAddrs.enumerated() {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(codesBuf.gpuAddress, index: 0)
                    args.setAddress(addr, index: 1)
                    args.setAddress(outBuf.gpuAddress, index: 2)
                    args.setAddress(paramBuf.gpuAddress + UInt64((1 + idx) * 64), index: 3)
                    encoder.setComputePipelineState(batchEmbedDensePipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (dim + 255) / 256, height: frameCount, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                }
            }
        }
        return try readFiniteFloats(from: outBuf, count: outElems, label: "sumCodecEmbeddings")
    }

    // MARK: - Isolated Talker Forward & CodePredictor APIs (Exact Parity & Flexible Control)

    /// Runs Talker (28 layers + final RMSNorm + `codec_head` on last position), advancing persistent KV cache.
    public func talkerForward(
        inputEmbeddings: [Float],
        seqLen: Int,
        positionIDs3D: [Int32]? = nil,
        cacheMode: KVCacheMode = .linear
    ) throws -> (lastLogits: [Float], lastHidden: [Float]) {
        try validateInputs(inputEmbeddings: inputEmbeddings, seqLen: seqLen, positionIDs3D: positionIDs3D)
        try validateCacheMode(cacheMode)
        wake()
        let isNewState = (decodeState == nil)
        let state = try decodeState ?? makeDecodeState(cacheMode: cacheMode)
        var didSubmitRotatingWraparound = false
        do {
            let result = try runTalkerOnly(
                state: state,
                inputEmbeddings: inputEmbeddings,
                seqLen: seqLen,
                positionIDs3D: positionIDs3D,
                didSubmitRotatingWraparound: &didSubmitRotatingWraparound
            )
            state.hasValidNextCodecEmbed = false
            if isNewState {
                decodeState = state
            }
            return result
        } catch {
            if isNewState {
                if let kvRes = state.kvResidency {
                    runtime.detachResidencySet(kvRes)
                    state.kvResidency = nil
                }
                runtime.detachResidencySet(state.scratchResidency)
            } else if didSubmitRotatingWraparound {
                resetState()
            }
            throw error
        }
    }

    /// Runs all `numCodeGroups - 1` (15) CodePredictor passes in ONE single Metal 4 command buffer,
    /// returning `[code_1 ... code_15]`.
    public func runCodePredictor(
        talkerHidden: [Float],
        code0: Int32,
        sampling: SamplingConfig = .greedy(),
        stepIndex: Int = 0
    ) throws -> [Int32] {
        let cfg = configuration
        guard talkerHidden.count == cfg.hiddenSize, talkerHidden.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("CodePredictor talkerHidden must have \(cfg.hiddenSize) finite floats.")
        }
        guard code0 >= 0 && Int(code0) < cfg.vocabSize else {
            throw Metal4Error.invalidInput("CodePredictor code0 \(code0) out of bounds [0, \(cfg.vocabSize)).")
        }
        guard stepIndex >= 0 && stepIndex <= Int(UInt32.max) else {
            throw Metal4Error.invalidInput("CodePredictor stepIndex must be in 0...UInt32.max.")
        }
        try validateSampling(sampling)
        wake()

        let isTempState = (decodeState == nil)
        let state = try decodeState ?? makeDecodeState(cacheMode: .linear)
        defer {
            if isTempState {
                if let kvRes = state.kvResidency {
                    runtime.detachResidencySet(kvRes)
                    state.kvResidency = nil
                }
                runtime.detachResidencySet(state.scratchResidency)
            }
        }

        try runtime.requireIdle()
        // Copy talkerHidden into state.cpEmbedInBuf[0] and code0 into state.codesOutBuf[0].
        talkerHidden.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(state.cpEmbedInBuf.contents(), base, cfg.hiddenSize * 4)
            }
        }
        var c0 = code0
        withUnsafeBytes(of: &c0) { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(state.codesOutBuf.contents(), base, 4)
            }
        }

        updateCodePredictorSampleParams(into: state.cpParams.sampleBuf, sampling: sampling, stepIndex: stepIndex)
        let retained = [mapped.buffer] + state.scratchBuffers
        try runtime.submitAndWait(temporaryBuffers: [], retainedBuffers: retained) { encoder, args in
            encodeCodePredictorLoop(
                encoder, args,
                state: state,
                cpParams: state.cpParams,
                sampling: sampling,
                nextCodecTargetBuf: nil
            )
        }

        var codes = [Int32](repeating: 0, count: cfg.numCodeGroups)
        codes.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, state.codesOutBuf.contents(), cfg.numCodeGroups * 4)
            }
        }
        let residualCodes = Array(codes.dropFirst())
        for c in residualCodes {
            guard c >= 0 && Int(c) < cfg.cpVocabSize else {
                throw Metal4Error.gpuExecutionFailed("CodePredictor produced invalid or non-finite code \(c).")
            }
        }
        return residualCodes
    }

    // MARK: - Unified Single-Command-Buffer Full Frame Generation (Prefill or Decode Step)

    /// Generates one complete 16-codebook audio frame in ONE single Metal 4 command buffer:
    /// Talker (28L) -> `codec_head` -> GPU Talker sample + AQ-04 introspection -> all 15 CodePredictor
    /// passes -> GPU next-step codec embedding sum!
    ///
    /// - Pass `inputEmbeddings != nil` (`seqLen >= 1`) for Step 0 (prefill) or explicit caller embeddings.
    /// - Pass `inputEmbeddings == nil` and `nextTextEmbed != nil` (`seqLen == 1`) on Step `t >= 1` to
    ///   consume the GPU-resident summed codec embeddings from Step `t - 1` with zero CPU readback!
    public func generateFrame(
        inputEmbeddings: [Float]? = nil,
        seqLen: Int = 1,
        nextTextEmbed: [Float]? = nil,
        positionIDs3D: [Int32]? = nil,
        cacheMode: KVCacheMode = .linear,
        talkerSampling: SamplingConfig = .greedy(),
        subtalkerSampling: SamplingConfig = .greedy(),
        stepIndex: Int = 0,
        allowsEOS: Bool = true,
        suppressFirstEOS: Bool = false,
        mlx321Frame: MLX321DrawStream.Frame? = nil
    ) throws -> FrameResult {
        // Drain temporary Objective-C owners between frames. The runtime retains
        // submitted buffers until both the event and command feedback complete.
        try autoreleasepool {
            try generateFrameInPool(
                inputEmbeddings: inputEmbeddings, seqLen: seqLen, nextTextEmbed: nextTextEmbed,
                positionIDs3D: positionIDs3D, cacheMode: cacheMode, talkerSampling: talkerSampling,
                subtalkerSampling: subtalkerSampling, stepIndex: stepIndex, allowsEOS: allowsEOS,
                suppressFirstEOS: suppressFirstEOS, mlx321Frame: mlx321Frame
            )
        }
    }

    private func generateFrameInPool(
        inputEmbeddings: [Float]?, seqLen: Int, nextTextEmbed: [Float]?, positionIDs3D: [Int32]?,
        cacheMode: KVCacheMode, talkerSampling: SamplingConfig, subtalkerSampling: SamplingConfig,
        stepIndex: Int, allowsEOS: Bool, suppressFirstEOS: Bool,
        mlx321Frame: MLX321DrawStream.Frame?
    ) throws -> FrameResult {
        let cfg = configuration
        try validateSampling(talkerSampling)
        try validateSampling(subtalkerSampling)
        try validateCacheMode(cacheMode)
        if let mlx321Frame {
            guard mlx321Frame.seed == talkerSampling.seed, mlx321Frame.step == stepIndex,
                  cfg.numCodeGroups == 16, !suppressFirstEOS,
                  talkerSampling.temperature > 0, subtalkerSampling.temperature > 0 else {
                throw Metal4Error.invalidInput("3.2.1 draws require the matching stochastic frame without EOS redraw.")
            }
        }
        guard stepIndex >= 0 && stepIndex <= Int(UInt32.max) else {
            throw Metal4Error.invalidInput("stepIndex must be in 0...UInt32.max.")
        }

        let isPrefillMode = (inputEmbeddings != nil)
        if let embeds = inputEmbeddings {
            try validateInputs(inputEmbeddings: embeds, seqLen: seqLen, positionIDs3D: positionIDs3D)
        } else {
            guard let active = decodeState, active.hasValidNextCodecEmbed else {
                throw Metal4Error.invalidInput("Cannot run continuation decode frame without prior committed generateFrame state.")
            }
            guard seqLen == 1, positionIDs3D == nil else {
                throw Metal4Error.invalidInput("Continuation decode frame requires seqLen == 1 and positionIDs3D == nil.")
            }
            guard let textEmb = nextTextEmbed, textEmb.count == cfg.hiddenSize, textEmb.allSatisfy(\.isFinite) else {
                throw Metal4Error.invalidInput("Continuation decode frame requires nextTextEmbed of \(cfg.hiddenSize) finite floats.")
            }
        }

        let isNewState = (decodeState == nil)
        wake()
        let state = try decodeState ?? makeDecodeState(cacheMode: cacheMode)
        var didSubmitRotatingWraparound = false

        do {
            let posOffset = state.talkerOffset
            let totalFrames = posOffset + seqLen
            guard totalFrames <= cfg.maxPositionEmbeddings else {
                throw Metal4Error.invalidInput("Talker sequence length \(totalFrames) exceeds maxPositionEmbeddings (\(cfg.maxPositionEmbeddings)).")
            }
            if case .rotating(let keep, let window) = state.cacheMode, seqLen > 1 && totalFrames > keep + window {
                throw Metal4Error.invalidInput(
                    "Rotating KV cache cannot process multi-token batch (seqLen=\(seqLen)) past keep+window (\(keep + window)); step seqLen == 1 after wraparound."
                )
            }
            try runtime.requireEventCompleted(lastSubmittedEvent)
            try ensureTalkerKVCapacity(state: state, requiredTotalFrames: totalFrames)

            var tempBuffers: [any MTLBuffer] = []
            var retained: [any MTLBuffer] = [mapped.buffer] + state.scratchBuffers + state.talkerKCaches + state.talkerVCaches
            if let ptrsBuf = codecEmbedTablePtrsBuf {
                retained.append(ptrsBuf)
            }

            // Choose activation buffers: persistent M=1 scratch for decode, bounded pooled scratch
            // for seqLen <= maxPooledPrefillSeqLen, and transient buffers for oversized prefills.
            let tActA: any MTLBuffer
            let tActB: any MTLBuffer
            let tQ: any MTLBuffer
            let tK: any MTLBuffer
            let tV: any MTLBuffer
            let tSDPA: any MTLBuffer
            let tGate: any MTLBuffer
            let tUp: any MTLBuffer
            let pos3DBuf: any MTLBuffer

            if seqLen == 1 {
                tActA = state.actA
                tActB = state.actB
                tQ = state.qBuf
                tK = state.kBuf
                tV = state.vBuf
                tSDPA = state.sdpaBuf
                tGate = state.mlpGateBuf
                tUp = state.mlpUpBuf
            } else if seqLen <= Self.maxPooledPrefillSeqLen {
                let pfPool = try acquirePrefillScratch(seqLen: seqLen)
                tActA = pfPool.actA
                tActB = pfPool.actB
                tQ = pfPool.qBuf
                tK = pfPool.kBuf
                tV = pfPool.vBuf
                tSDPA = pfPool.sdpaBuf
                tGate = pfPool.gateBuf
                tUp = pfPool.upBuf
                retained.append(contentsOf: pfPool.buffers)
            } else {
                let hBytes = try checkedFloatBytes(try checkedMul(seqLen, cfg.hiddenSize, label: "Talker.PrefillH"), label: "Talker.PrefillH")
                let qDim = try checkedMul(cfg.numQHeads, cfg.headDim, label: "Talker.PrefillQDim")
                let qBytes = try checkedFloatBytes(try checkedMul(seqLen, qDim, label: "Talker.PrefillQ"), label: "Talker.PrefillQ")
                let kvDim = try checkedMul(cfg.numKVHeads, cfg.headDim, label: "Talker.PrefillKVDim")
                let kvBytes = try checkedFloatBytes(try checkedMul(seqLen, kvDim, label: "Talker.PrefillKV"), label: "Talker.PrefillKV")
                let mBytes = try checkedFloatBytes(try checkedMul(seqLen, cfg.intermediateSize, label: "Talker.PrefillM"), label: "Talker.PrefillM")
                tActA = try runtime.makeSharedBuffer(byteCount: hBytes, label: "Talker.TmpA")
                tActB = try runtime.makeSharedBuffer(byteCount: hBytes, label: "Talker.TmpB")
                tQ = try runtime.makeSharedBuffer(byteCount: qBytes, label: "Talker.TmpQ")
                tK = try runtime.makeSharedBuffer(byteCount: kvBytes, label: "Talker.TmpK")
                tV = try runtime.makeSharedBuffer(byteCount: kvBytes, label: "Talker.TmpV")
                tSDPA = try runtime.makeSharedBuffer(byteCount: qBytes, label: "Talker.TmpSDPA")
                tGate = try runtime.makeSharedBuffer(byteCount: mBytes, label: "Talker.TmpGate")
                tUp = try runtime.makeSharedBuffer(byteCount: mBytes, label: "Talker.TmpUp")
                tempBuffers.append(contentsOf: [tActA, tActB, tQ, tK, tV, tSDPA, tGate, tUp])
            }

            if let p3d = positionIDs3D {
                pos3DBuf = try runtime.makeSharedBuffer(copying: p3d, label: "Talker.Pos3D")
                tempBuffers.append(pos3DBuf)
            } else {
                pos3DBuf = state.codesOutBuf // unused when useMRoPE == 0
            }

            if let embeds = inputEmbeddings {
                embeds.withUnsafeBytes { src in
                    if let base = src.baseAddress {
                        _ = unsafe memcpy(tActA.contents(), base, src.count)
                    }
                }
            } else if let textEmb = nextTextEmbed {
                textEmb.withUnsafeBytes { src in
                    if let base = src.baseAddress {
                        _ = unsafe memcpy(state.nextTextEmbedInBuf.contents(), base, src.count)
                    }
                }
            }

            // Reuse persistent M=1 Talker & CP param buffers on decode (zero per-frame alloc/residency churn!).
            let tParams: TalkerParamSet
            if seqLen == 1 {
                updateTalkerStepParams(
                    tParams: state.m1TalkerParams,
                    seqLen: 1,
                    posOffset: posOffset,
                    state: state,
                    useMRoPE: positionIDs3D != nil
                )
                tParams = state.m1TalkerParams
            } else {
                tParams = try buildTalkerParamBuffers(
                    seqLen: seqLen,
                    posOffset: posOffset,
                    state: state,
                    useMRoPE: positionIDs3D != nil
                )
                tempBuffers.append(contentsOf: tParams.buffers)
            }

            // Always defer seenMask mutation to CPU after full step validation for strong exception safety.
            var tSampleP = makeSampleParams(
                vocabSize: cfg.vocabSize,
                codecVocabSize: cfg.codecVocabSize,
                eosTokenId: UInt32(cfg.codecEosTokenId),
                allowsEOS: allowsEOS,
                suppressAboveCodec: true,
                sampling: talkerSampling,
                outCodeOffset: 0,
                updateSeenMask: false,
                computeIntrospect: true,
                stepCounter: UInt32(stepIndex),
                codebookIndex: 0, uniform: mlx321Frame?.uniforms[0]
            )
            withUnsafeBytes(of: &tSampleP) { src in
                if let base = src.baseAddress {
                    _ = unsafe memcpy(state.talkerSampleParamBuf.contents(), base, src.count)
                }
            }
            updateCodePredictorSampleParams(
                into: state.cpParams.sampleBuf, sampling: subtalkerSampling,
                stepIndex: stepIndex, mlx321Frame: mlx321Frame
            )

            let lastHiddenByteOffset = (seqLen - 1) * cfg.hiddenSize * 4
            let readCodecBuf = state.nextCodecEmbedBufs[state.activeNextCodecSlot]
            let writeSlot = 1 - state.activeNextCodecSlot
            let writeCodecBuf = state.nextCodecEmbedBufs[writeSlot]

            if case .rotating(let keep, let window) = state.cacheMode, totalFrames > keep + window {
                didSubmitRotatingWraparound = true
            }

            let selected = runtime.sampleFrame(stepIndex)
            let timestamps = selected ? runtime.prepareFrameTimestamps() : nil
            let frameTicket = try runtime.submitAsync(
                temporaryBuffers: tempBuffers, retainedBuffers: retained, phase: isPrefillMode ? .prefill : .decode
            ) { encoder, args in
                timestamps?.stamp(encoder, 0)
                // Step 0: If continuation decode, assemble tActA = nextTextEmbedInBuf + readCodecBuf on GPU!
                if !isPrefillMode {
                    args.setAddress(state.nextTextEmbedInBuf.gpuAddress, index: 0)
                    args.setAddress(readCodecBuf.gpuAddress, index: 1)
                    args.setAddress(tActA.gpuAddress, index: 2)
                    args.setAddress(state.addCountBuf.gpuAddress, index: 3)
                    encoder.setComputePipelineState(vecAddPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                }

                // Step 1: 28 Talker layers + final RMSNorm -> tActB [seqLen, hiddenSize]
                encodeTalkerLayers(
                    encoder, args,
                    state: state,
                    actA: tActA, actB: tActB,
                    qBuf: tQ, kBuf: tK, vBuf: tV, sdpaBuf: tSDPA,
                    gateBuf: tGate, upBuf: tUp,
                    pos3DBuf: pos3DBuf,
                    seqLen: seqLen,
                    tParams: tParams
                )

                // Copy last normalized hidden state tActB[seqLen-1] -> state.cpEmbedInBuf[0]
                // AND run codec_head on last normalized hidden state -> state.logitsBuf!
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: [.blit, .dispatch], visibilityOptions: .device)
                encoder.copy(
                    sourceBuffer: tActB,
                    sourceOffset: lastHiddenByteOffset,
                    destinationBuffer: state.cpEmbedInBuf,
                    destinationOffset: 0,
                    size: cfg.hiddenSize * 4
                )
                encodeLinear(
                    encoder, args,
                    inAddr: tActB.gpuAddress + UInt64(lastHiddenByteOffset),
                    w: codecHead,
                    outBuf: state.logitsBuf,
                    rows: 1,
                    paramAddr: tParams.codecHeadParamAddr
                )

                // Step 2: GPU Talker Sampling + AQ-04 Introspection -> state.codesOutBuf[0]
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                timestamps?.stamp(encoder, 1)
                args.setAddress(state.logitsBuf.gpuAddress, index: 0)
                args.setAddress(state.seenMaskBuf.gpuAddress, index: 1)
                args.setAddress(state.codesOutBuf.gpuAddress, index: 2)
                args.setAddress(state.introspectOutBuf.gpuAddress, index: 3)
                args.setAddress(state.talkerSampleParamBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(samplePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // Step 3: All 15 CodePredictor passes + GPU next-step codec embedding sum into writeCodecBuf!
                // Ensure both blit (cpEmbedInBuf[0]) and sample dispatch (codesOutBuf[0]) completed.
                encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .dispatch, visibilityOptions: .device)
                timestamps?.stamp(encoder, 2)
                encodeCodePredictorLoop(
                    encoder, args,
                    state: state,
                    cpParams: state.cpParams,
                    sampling: subtalkerSampling,
                    nextCodecTargetBuf: writeCodecBuf
                )
                timestamps?.stamp(encoder, 3)
            }
            lastSubmittedEvent = frameTicket.eventValue
            try runtime.waitForSubmission(frameTicket)
            if selected { runtime.finishFrameTimestamps(frameTicket, counters: timestamps) }

            // Read back 16 Int32 codes + 2 Float introspection scalars (72 bytes total!).
            var codes = [Int32](repeating: 0, count: cfg.numCodeGroups)
            codes.withUnsafeMutableBytes { dst in
                if let base = dst.baseAddress {
                    _ = unsafe memcpy(base, state.codesOutBuf.contents(), cfg.numCodeGroups * 4)
                }
            }
            var introspect = [Float](repeating: 0, count: 2)
            introspect.withUnsafeMutableBytes { dst in
                if let base = dst.baseAddress {
                    _ = unsafe memcpy(base, state.introspectOutBuf.contents(), 8)
                }
            }

            // Fail closed BEFORE committing state.talkerOffset, seenMaskBuf, or activeNextCodecSlot!
            guard introspect[0].isFinite, introspect[1].isFinite else {
                throw Metal4Error.gpuExecutionFailed("Talker produced non-finite logits during frame generation.")
            }

            // GEN-NOEOS diagnostic watch-and-hold: if the step was allowed to sample EOS and
            // first drew EOS while armed, restore the Talker hidden state into `state.cpEmbedInBuf[0]`
            // (which the first CodePredictor pass loop overwrote on passes 1..<passCount), redraw
            // code_0 from the already-computed `state.logitsBuf` with EOS unavailable, and re-run
            // only the CodePredictor.
            var didSuppressEOS = false
            if suppressFirstEOS && allowsEOS && Int(codes[0]) == cfg.codecEosTokenId {
                _ = unsafe memcpy(
                    state.cpEmbedInBuf.contents(),
                    tActB.contents().advanced(by: lastHiddenByteOffset),
                    cfg.hiddenSize * 4
                )
                var redrawSampleP = makeSampleParams(
                    vocabSize: cfg.vocabSize,
                    codecVocabSize: cfg.codecVocabSize,
                    eosTokenId: UInt32(cfg.codecEosTokenId),
                    allowsEOS: false,
                    suppressAboveCodec: true,
                    sampling: talkerSampling,
                    outCodeOffset: 0,
                    updateSeenMask: false,
                    computeIntrospect: false,
                    stepCounter: UInt32(stepIndex),
                    codebookIndex: 0x1000
                )
                withUnsafeBytes(of: &redrawSampleP) { src in
                    if let base = src.baseAddress {
                        _ = unsafe memcpy(state.talkerSampleParamBuf.contents(), base, src.count)
                    }
                }
                let redrawTicket = try runtime.submitAsync(temporaryBuffers: [], retainedBuffers: retained, phase: .redraw) { encoder, args in
                    args.setAddress(state.logitsBuf.gpuAddress, index: 0)
                    args.setAddress(state.seenMaskBuf.gpuAddress, index: 1)
                    args.setAddress(state.codesOutBuf.gpuAddress, index: 2)
                    args.setAddress(state.introspectOutBuf.gpuAddress, index: 3)
                    args.setAddress(state.talkerSampleParamBuf.gpuAddress, index: 4)
                    encoder.setComputePipelineState(samplePipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeCodePredictorLoop(
                        encoder, args,
                        state: state,
                        cpParams: state.cpParams,
                        sampling: subtalkerSampling,
                        nextCodecTargetBuf: writeCodecBuf
                    )
                }
                lastSubmittedEvent = redrawTicket.eventValue
                try runtime.waitForSubmission(redrawTicket)
                codes.withUnsafeMutableBytes { dst in
                    if let base = dst.baseAddress {
                        _ = unsafe memcpy(base, state.codesOutBuf.contents(), cfg.numCodeGroups * 4)
                    }
                }
                didSuppressEOS = true
            }

            guard codes[0] >= 0 && Int(codes[0]) < cfg.vocabSize else {
                throw Metal4Error.gpuExecutionFailed("Talker produced invalid token \(codes[0]).")
            }
            for q in 1 ..< cfg.numCodeGroups {
                guard codes[q] >= 0 && Int(codes[q]) < cfg.cpVocabSize else {
                    throw Metal4Error.gpuExecutionFailed("CodePredictor codebook \(q) produced invalid token \(codes[q]).")
                }
            }

            // Commit all session state atomically on CPU after full validation succeeds.
            unsafe state.seenMaskBuf.contents().storeBytes(of: UInt8(1), toByteOffset: Int(codes[0]), as: UInt8.self)
            state.activeNextCodecSlot = writeSlot
            state.hasValidNextCodecEmbed = true
            state.talkerOffset = totalFrames
            if isNewState {
                decodeState = state
            }
            return FrameResult(
                codes: codes,
                isEOS: Int(codes[0]) == cfg.codecEosTokenId,
                entropy: introspect[0],
                eosProbability: introspect[1],
                didSuppressEOS: didSuppressEOS
            )
        } catch {
            if isNewState {
                if let kvRes = state.kvResidency {
                    runtime.detachResidencySet(kvRes)
                    state.kvResidency = nil
                }
                runtime.detachResidencySet(state.scratchResidency)
            } else if didSubmitRotatingWraparound {
                resetState()
            }
            throw error
        }
    }

    // MARK: - Internal Forward Helpers

    private func runTalkerOnly(
        state: DecodeState,
        inputEmbeddings: [Float],
        seqLen: Int,
        positionIDs3D: [Int32]?,
        didSubmitRotatingWraparound: inout Bool
    ) throws -> (lastLogits: [Float], lastHidden: [Float]) {
        let cfg = configuration
        let posOffset = state.talkerOffset
        let totalFrames = posOffset + seqLen
        guard totalFrames <= cfg.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Talker sequence length \(totalFrames) exceeds maxPositionEmbeddings.")
        }
        if case .rotating(let keep, let window) = state.cacheMode, seqLen > 1 && totalFrames > keep + window {
            throw Metal4Error.invalidInput(
                "Rotating KV cache cannot process multi-token batch (seqLen=\(seqLen)) past keep+window (\(keep + window)); step seqLen == 1 after wraparound."
            )
        }
        try runtime.requireIdle()
        try ensureTalkerKVCapacity(state: state, requiredTotalFrames: totalFrames)

        var tempBuffers: [any MTLBuffer] = []
        let retained: [any MTLBuffer] = [mapped.buffer] + state.scratchBuffers + state.talkerKCaches + state.talkerVCaches

        let tActA: any MTLBuffer
        let tActB: any MTLBuffer
        let tQ: any MTLBuffer
        let tK: any MTLBuffer
        let tV: any MTLBuffer
        let tSDPA: any MTLBuffer
        let tGate: any MTLBuffer
        let tUp: any MTLBuffer

        if seqLen == 1 {
            tActA = state.actA; tActB = state.actB; tQ = state.qBuf; tK = state.kBuf
            tV = state.vBuf; tSDPA = state.sdpaBuf; tGate = state.mlpGateBuf; tUp = state.mlpUpBuf
        } else {
            let hBytes = try checkedFloatBytes(try checkedMul(seqLen, cfg.hiddenSize, label: "Talker.H"), label: "Talker.H")
            let qBytes = try checkedFloatBytes(try checkedMul(seqLen, cfg.numQHeads * cfg.headDim, label: "Talker.Q"), label: "Talker.Q")
            let kvBytes = try checkedFloatBytes(try checkedMul(seqLen, cfg.numKVHeads * cfg.headDim, label: "Talker.KV"), label: "Talker.KV")
            let mBytes = try checkedFloatBytes(try checkedMul(seqLen, cfg.intermediateSize, label: "Talker.M"), label: "Talker.M")
            tActA = try runtime.makeSharedBuffer(byteCount: hBytes, label: "Talker.TmpA")
            tActB = try runtime.makeSharedBuffer(byteCount: hBytes, label: "Talker.TmpB")
            tQ = try runtime.makeSharedBuffer(byteCount: qBytes, label: "Talker.TmpQ")
            tK = try runtime.makeSharedBuffer(byteCount: kvBytes, label: "Talker.TmpK")
            tV = try runtime.makeSharedBuffer(byteCount: kvBytes, label: "Talker.TmpV")
            tSDPA = try runtime.makeSharedBuffer(byteCount: qBytes, label: "Talker.TmpSDPA")
            tGate = try runtime.makeSharedBuffer(byteCount: mBytes, label: "Talker.TmpGate")
            tUp = try runtime.makeSharedBuffer(byteCount: mBytes, label: "Talker.TmpUp")
            tempBuffers.append(contentsOf: [tActA, tActB, tQ, tK, tV, tSDPA, tGate, tUp])
        }

        let pos3DBuf: any MTLBuffer
        if let p3d = positionIDs3D {
            pos3DBuf = try runtime.makeSharedBuffer(copying: p3d, label: "Talker.Pos3D")
            tempBuffers.append(pos3DBuf)
        } else {
            pos3DBuf = state.codesOutBuf
        }

        inputEmbeddings.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(tActA.contents(), base, src.count)
            }
        }

        let tParams: TalkerParamSet
        if seqLen == 1 {
            updateTalkerStepParams(
                tParams: state.m1TalkerParams,
                seqLen: 1,
                posOffset: posOffset,
                state: state,
                useMRoPE: positionIDs3D != nil
            )
            tParams = state.m1TalkerParams
        } else {
            tParams = try buildTalkerParamBuffers(
                seqLen: seqLen,
                posOffset: posOffset,
                state: state,
                useMRoPE: positionIDs3D != nil
            )
            tempBuffers.append(contentsOf: tParams.buffers)
        }
        let lastHiddenByteOffset = (seqLen - 1) * cfg.hiddenSize * 4
        if case .rotating(let keep, let window) = state.cacheMode, totalFrames > keep + window {
            didSubmitRotatingWraparound = true
        }

        try runtime.submitAndWait(temporaryBuffers: tempBuffers, retainedBuffers: retained) { encoder, args in
            encodeTalkerLayers(
                encoder, args,
                state: state,
                actA: tActA, actB: tActB,
                qBuf: tQ, kBuf: tK, vBuf: tV, sdpaBuf: tSDPA,
                gateBuf: tGate, upBuf: tUp,
                pos3DBuf: pos3DBuf,
                seqLen: seqLen,
                tParams: tParams
            )
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeLinear(
                encoder, args,
                inAddr: tActB.gpuAddress + UInt64(lastHiddenByteOffset),
                w: codecHead,
                outBuf: state.logitsBuf,
                rows: 1,
                paramAddr: tParams.codecHeadParamAddr
            )
        }

        let lastLogits = try readFiniteFloats(from: state.logitsBuf, count: cfg.vocabSize, label: "talker_logits")
        var lastHidden = [Float](repeating: 0, count: cfg.hiddenSize)
        lastHidden.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, unsafe tActB.contents().advanced(by: lastHiddenByteOffset), cfg.hiddenSize * 4)
            }
        }
        guard lastHidden.allSatisfy(\.isFinite) else {
            throw Metal4Error.gpuExecutionFailed("Talker produced non-finite hidden state.")
        }
        state.talkerOffset = totalFrames
        return (lastLogits, lastHidden)
    }

    private struct TalkerParamSet {
        let buffers: [any MTLBuffer]
        let normParamBuf: any MTLBuffer        // slot 0: BF16, slot 1 (64B): F32
        let qkRopeParamBuf: any MTLBuffer
        let sdpaParamBuf: any MTLBuffer
        let swigluCountBuf: any MTLBuffer
        let linParamBuf: any MTLBuffer
        let fusedQKVParamBuf: any MTLBuffer    // 1 slot per Talker layer (64B stride)
        let fusedGateUpParamBuf: any MTLBuffer // 1 slot per Talker layer (64B stride)
        let layerLinOffsets: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)]
        let codecHeadParamAddr: UInt64
    }

    private func makeDecodeState(cacheMode: KVCacheMode) throws -> DecodeState {
        let m1Params = try buildTalkerParamBuffers(seqLen: 1, posOffset: 0, kvCapacity: 256, cacheMode: cacheMode, useMRoPE: false)
        let cpParams = try buildCodePredictorParamBuffers(sampling: .greedy(), stepIndex: 0)
        return try DecodeState(runtime: runtime, cfg: configuration, cacheMode: cacheMode, m1TalkerParams: m1Params, cpParams: cpParams)
    }

    private func buildTalkerParamBuffers(
        seqLen: Int,
        posOffset: Int,
        state: DecodeState,
        useMRoPE: Bool
    ) throws -> TalkerParamSet {
        try buildTalkerParamBuffers(seqLen: seqLen, posOffset: posOffset, kvCapacity: state.kvCapacity, cacheMode: state.cacheMode, useMRoPE: useMRoPE)
    }

    private func updateTalkerStepParams(
        tParams: TalkerParamSet,
        seqLen: Int,
        posOffset: Int,
        state: DecodeState,
        useMRoPE: Bool
    ) {
        let cfg = configuration
        let (kvKeep, kvWindow): (UInt32, UInt32) = switch state.cacheMode {
        case .linear: (0, 0)
        case .rotating(let keep, let window): (UInt32(keep), UInt32(window))
        }
        let kvIsFP32: UInt32 = (cfg.kvCachePrecision == .fp32) ? 1 : 0
        var qkFlags: UInt32 = talkerLayers[0].qNorm.isBF16 ? 1 : 0
        if useMRoPE { qkFlags |= 2 }
        if kvIsFP32 != 0 { qkFlags |= 4 }
        var qkP = TalkerQKNormRoPEKVParams(
            seqLen: UInt32(seqLen),
            numQHeads: UInt32(cfg.numQHeads),
            numKVHeads: UInt32(cfg.numKVHeads),
            headDim: UInt32(cfg.headDim),
            posOffset: UInt32(posOffset),
            ropeTheta: cfg.ropeTheta,
            rmsNormEps: cfg.rmsNormEps,
            kvCapacity: UInt32(state.kvCapacity),
            kvKeep: kvKeep,
            kvWindow: kvWindow,
            flags: qkFlags,
            mropeH: UInt32(cfg.mropeSection[1]),
            mropeW: UInt32(cfg.mropeSection[2])
        )
        withUnsafeBytes(of: &qkP) { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(tParams.qkRopeParamBuf.contents(), base, src.count)
            }
        }
        var sdpaP = TalkerSDPAParams(
            seqLen: UInt32(seqLen),
            numQHeads: UInt32(cfg.numQHeads),
            numKVHeads: UInt32(cfg.numKVHeads),
            headDim: UInt32(cfg.headDim),
            posOffset: UInt32(posOffset),
            kvCapacity: UInt32(state.kvCapacity),
            kvKeep: kvKeep,
            kvWindow: kvWindow,
            scale: 1.0 / sqrt(Float(cfg.headDim)),
            kvIsFP32: kvIsFP32
        )
        withUnsafeBytes(of: &sdpaP) { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(tParams.sdpaParamBuf.contents(), base, src.count)
            }
        }
    }

    private func updateCodePredictorSampleParams(
        into sampleBuf: any MTLBuffer, sampling: SamplingConfig, stepIndex: Int,
        mlx321Frame: MLX321DrawStream.Frame? = nil
    ) {
        let cfg = configuration
        let passCount = cfg.numCodeGroups - 1
        let base = unsafe sampleBuf.contents()
        let cpSampling = SamplingConfig(
            temperature: sampling.temperature,
            topP: sampling.topP,
            topK: sampling.topK,
            minP: sampling.minP,
            repetitionPenalty: 1.0,
            seed: sampling.seed,
            reinsertsEOSAfterFiltering: false
        )
        for passIdx in 0 ..< passCount {
            var sp = makeSampleParams(
                vocabSize: cfg.cpVocabSize,
                codecVocabSize: cfg.cpVocabSize,
                eosTokenId: 0xFFFF_FFFF,
                allowsEOS: false,
                suppressAboveCodec: false,
                sampling: cpSampling,
                outCodeOffset: UInt32(1 + passIdx),
                updateSeenMask: false,
                computeIntrospect: false,
                stepCounter: UInt32(stepIndex),
                codebookIndex: UInt32(1 + passIdx), uniform: mlx321Frame?.uniforms[1 + passIdx]
            )
            withUnsafeBytes(of: &sp) { src in
                if let srcBase = src.baseAddress {
                    _ = unsafe memcpy(base.advanced(by: passIdx * 64), srcBase, src.count)
                }
            }
        }
    }

    private func buildTalkerParamBuffers(
        seqLen: Int,
        posOffset: Int,
        kvCapacity: Int,
        cacheMode: KVCacheMode,
        useMRoPE: Bool
    ) throws -> TalkerParamSet {
        let cfg = configuration
        let (kvKeep, kvWindow): (UInt32, UInt32) = switch cacheMode {
        case .linear: (0, 0)
        case .rotating(let keep, let window): (UInt32(keep), UInt32(window))
        }
        let kvIsFP32: UInt32 = (cfg.kvCachePrecision == .fp32) ? 1 : 0
        var qkFlags: UInt32 = talkerLayers[0].qNorm.isBF16 ? 1 : 0
        if useMRoPE { qkFlags |= 2 }
        if kvIsFP32 != 0 { qkFlags |= 4 }

        var linList: [TalkerLinearParams] = []
        func pushLin(_ rows: Int, _ w: LinearWeights, addRes: Bool = false) -> UInt64 {
            let idx = linList.count
            linList.append(makeLinearParams(rows: rows, w: w, addResidual: addRes))
            return UInt64(idx * 64)
        }

        var layerOffs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        var fusedQKVList: [TalkerFusedQKVParams] = []
        var fusedGateUpList: [TalkerFusedGateUpParams] = []
        layerOffs.reserveCapacity(talkerLayers.count)
        fusedQKVList.reserveCapacity(talkerLayers.count)
        fusedGateUpList.reserveCapacity(talkerLayers.count)
        for l in talkerLayers {
            layerOffs.append((
                q: pushLin(seqLen, l.qProj),
                k: pushLin(seqLen, l.kProj),
                v: pushLin(seqLen, l.vProj),
                o: pushLin(seqLen, l.oProj, addRes: true),
                gate: pushLin(seqLen, l.gateProj),
                up: pushLin(seqLen, l.upProj),
                down: pushLin(seqLen, l.downProj, addRes: true)
            ))
            let qkvInfo = fusedQKVInfo(l)
            fusedQKVList.append(TalkerFusedQKVParams(
                rows: UInt32(seqLen),
                inFeatures: UInt32(cfg.hiddenSize),
                qOutFeatures: UInt32(l.qProj.outFeatures),
                kOutFeatures: UInt32(l.kProj.outFeatures),
                vOutFeatures: UInt32(l.vProj.outFeatures),
                groupSize: UInt32(qkvInfo?.groupSize ?? 64),
                rmsNormEps: cfg.rmsNormEps,
                flags: (l.inputNorm.isBF16 ? 1 : 0) | ((qkvInfo?.isQ8 ?? false) ? 2 : 0)
            ))
            let guGS = fusedGateUpGroupSize(l) ?? 64
            fusedGateUpList.append(TalkerFusedGateUpParams(
                rows: UInt32(seqLen),
                inFeatures: UInt32(cfg.hiddenSize),
                outFeatures: UInt32(l.gateProj.outFeatures),
                groupSize: UInt32(guGS),
                rmsNormEps: cfg.rmsNormEps,
                normIsBF16: l.postNorm.isBF16 ? 1 : 0
            ))
        }
        let codecHeadOff = pushLin(1, codecHead)

        let linBuf = try makeAlignedParamsBuffer(linList, label: "Talker.LinP")
        let fusedQKVBuf = try makeAlignedParamsBuffer(fusedQKVList, label: "Talker.FusedQKVP")
        let fusedGateUpBuf = try makeAlignedParamsBuffer(fusedGateUpList, label: "Talker.FusedGUP")
        let normBuf = try makeAlignedParamsBuffer([
            TalkerNormParams(rows: UInt32(seqLen), dim: UInt32(cfg.hiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            TalkerNormParams(rows: UInt32(seqLen), dim: UInt32(cfg.hiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
        ], label: "Talker.NormP")
        let qkBuf = try runtime.makeConstantBuffer(
            TalkerQKNormRoPEKVParams(
                seqLen: UInt32(seqLen),
                numQHeads: UInt32(cfg.numQHeads),
                numKVHeads: UInt32(cfg.numKVHeads),
                headDim: UInt32(cfg.headDim),
                posOffset: UInt32(posOffset),
                ropeTheta: cfg.ropeTheta,
                rmsNormEps: cfg.rmsNormEps,
                kvCapacity: UInt32(kvCapacity),
                kvKeep: kvKeep,
                kvWindow: kvWindow,
                flags: qkFlags,
                mropeH: UInt32(cfg.mropeSection[1]),
                mropeW: UInt32(cfg.mropeSection[2])
            ),
            label: "Talker.QKRopeP"
        )
        let sdpaBuf = try runtime.makeConstantBuffer(
            TalkerSDPAParams(
                seqLen: UInt32(seqLen),
                numQHeads: UInt32(cfg.numQHeads),
                numKVHeads: UInt32(cfg.numKVHeads),
                headDim: UInt32(cfg.headDim),
                posOffset: UInt32(posOffset),
                kvCapacity: UInt32(kvCapacity),
                kvKeep: kvKeep,
                kvWindow: kvWindow,
                scale: 1.0 / sqrt(Float(cfg.headDim)),
                kvIsFP32: kvIsFP32
            ),
            label: "Talker.SDPAP"
        )
        let swigluCntBuf = try runtime.makeConstantBuffer(UInt32(seqLen * cfg.intermediateSize), label: "Talker.SwiGLUCnt")
        return TalkerParamSet(
            buffers: [linBuf, normBuf, qkBuf, sdpaBuf, swigluCntBuf, fusedQKVBuf, fusedGateUpBuf],
            normParamBuf: normBuf,
            qkRopeParamBuf: qkBuf,
            sdpaParamBuf: sdpaBuf,
            swigluCountBuf: swigluCntBuf,
            linParamBuf: linBuf,
            fusedQKVParamBuf: fusedQKVBuf,
            fusedGateUpParamBuf: fusedGateUpBuf,
            layerLinOffsets: layerOffs,
            codecHeadParamAddr: linBuf.gpuAddress + codecHeadOff
        )
    }

    private func encodeTalkerLayers(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        state: DecodeState,
        actA: any MTLBuffer,
        actB: any MTLBuffer,
        qBuf: any MTLBuffer,
        kBuf: any MTLBuffer,
        vBuf: any MTLBuffer,
        sdpaBuf: any MTLBuffer,
        gateBuf: any MTLBuffer,
        upBuf: any MTLBuffer,
        pos3DBuf: any MTLBuffer,
        seqLen: Int,
        tParams: TalkerParamSet
    ) {
        let cfg = configuration
        let linBase = tParams.linParamBuf.gpuAddress
        let normBase = tParams.normParamBuf.gpuAddress
        let decodePipe = decodeAttentionPipeline(for: state.cacheMode)

        for (lIdx, layer) in talkerLayers.enumerated() {
            let offs = tParams.layerLinOffsets[lIdx]
            if lIdx > 0 {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            }
            // 1 & 2. Input RMSNorm + Q/K/V projections (fused single-dispatch on M <= 4 decode when hiddenSize <= 2048!)
            if seqLen <= 4, cfg.hiddenSize <= 2_048, let qkv = fusedQKVInfo(layer) {
                args.setAddress(actA.gpuAddress, index: 0)
                args.setAddress(layer.inputNorm.addr, index: 1)
                args.setAddress(qkv.qw, index: 2)
                args.setAddress(qkv.qs, index: 3)
                args.setAddress(qkv.qb, index: 4)
                args.setAddress(qkv.kw, index: 5)
                args.setAddress(qkv.ks, index: 6)
                args.setAddress(qkv.kb, index: 7)
                args.setAddress(qkv.vw, index: 8)
                args.setAddress(qkv.vs, index: 9)
                args.setAddress(qkv.vb, index: 10)
                args.setAddress(qBuf.gpuAddress, index: 11)
                args.setAddress(kBuf.gpuAddress, index: 12)
                args.setAddress(vBuf.gpuAddress, index: 13)
                args.setAddress(tParams.fusedQKVParamBuf.gpuAddress + UInt64(lIdx * 64), index: 14)
                encoder.setComputePipelineState(rmsnormQKVGemvPipe)
                encoder.setArgumentTable(args)
                let totalOut = layer.qProj.outFeatures + layer.kProj.outFeatures + layer.vProj.outFeatures
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (totalOut + 7) / 8, height: seqLen, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                encodeRMSNorm(encoder, args, inBuf: actA, norm: layer.inputNorm, outBuf: actB, rows: seqLen, paramAddr: normBase + (layer.inputNorm.isBF16 ? 0 : 64))
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                // Q, K, and V projections read actB and write disjoint output buffers concurrently.
                encodeLinear(encoder, args, inAddr: actB.gpuAddress, w: layer.qProj, outBuf: qBuf, rows: seqLen, paramAddr: linBase + offs.q)
                encodeLinear(encoder, args, inAddr: actB.gpuAddress, w: layer.kProj, outBuf: kBuf, rows: seqLen, paramAddr: linBase + offs.k)
                encodeLinear(encoder, args, inAddr: actB.gpuAddress, w: layer.vProj, outBuf: vBuf, rows: seqLen, paramAddr: linBase + offs.v)
            }

            // 3. Fused Q/K RMSNorm + 1D/3D-MRoPE + FP16/FP32 KV Write
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(qBuf.gpuAddress, index: 0)
            args.setAddress(kBuf.gpuAddress, index: 1)
            args.setAddress(vBuf.gpuAddress, index: 2)
            args.setAddress(layer.qNorm.addr, index: 3)
            args.setAddress(layer.kNorm.addr, index: 4)
            args.setAddress(pos3DBuf.gpuAddress, index: 5)
            args.setAddress(state.talkerKCaches[lIdx].gpuAddress, index: 6)
            args.setAddress(state.talkerVCaches[lIdx].gpuAddress, index: 7)
            args.setAddress(tParams.qkRopeParamBuf.gpuAddress, index: 8)
            encoder.setComputePipelineState(qkNormRopeKVPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: cfg.numQHeads + cfg.numKVHeads, height: seqLen, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )

            // 4. GQA FlashAttention SDPA: qBuf + KV -> sdpaBuf
            // Decode (seqLen == 1) uses 8-simdgroup cooperative FlashDecoding Split-K;
            // prefill (seqLen > 1) already has abundant row parallelism (1 simdgroup/row-head).
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(qBuf.gpuAddress, index: 0)
            args.setAddress(state.talkerKCaches[lIdx].gpuAddress, index: 1)
            args.setAddress(state.talkerVCaches[lIdx].gpuAddress, index: 2)
            args.setAddress(sdpaBuf.gpuAddress, index: 3)
            args.setAddress(tParams.sdpaParamBuf.gpuAddress, index: 4)
            if seqLen == 1 {
                encoder.setComputePipelineState(decodePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: cfg.numQHeads, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                encoder.setComputePipelineState(gqaSDPAPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: cfg.numQHeads, height: seqLen, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )
            }

            // 5. A holds the layer input. Q/K/V have finished reading B, so write
            // the attention residual there. The MLP can reuse A as scratch
            // before the down projection adds B and returns the result in A.
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeLinear(encoder, args, inAddr: sdpaBuf.gpuAddress, w: layer.oProj, outBuf: actB, resBuf: actA, rows: seqLen, paramAddr: linBase + offs.o)

            // 6 & 7. Post-attention RMSNorm + SwiGLU MLP (fused single-dispatch on M <= 4 Q4 decode!)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            if seqLen <= 4, cfg.hiddenSize <= 2_048,
               case .q4(let gw, let gs, let gb, let ggs) = layer.gateProj.encoding,
               case .q4(let uw, let us, let ub, let ugs) = layer.upProj.encoding,
               ggs == ugs, !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias {
                args.setAddress(actB.gpuAddress, index: 0)
                args.setAddress(layer.postNorm.addr, index: 1)
                args.setAddress(gw, index: 2)
                args.setAddress(gs, index: 3)
                args.setAddress(gb, index: 4)
                args.setAddress(uw, index: 5)
                args.setAddress(us, index: 6)
                args.setAddress(ub, index: 7)
                args.setAddress(gateBuf.gpuAddress, index: 8)
                args.setAddress(tParams.fusedGateUpParamBuf.gpuAddress + UInt64(lIdx * 64), index: 9)
                encoder.setComputePipelineState(rmsnormQ4GateUpSwigluPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (cfg.intermediateSize + 7) / 8, height: seqLen, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                encodeRMSNorm(encoder, args, inBuf: actB, norm: layer.postNorm, outBuf: actA, rows: seqLen, paramAddr: normBase + (layer.postNorm.isBF16 ? 0 : 64))
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                if seqLen <= 4,
                   case .q4(let gw, let gs, let gb, let ggs) = layer.gateProj.encoding,
                   case .q4(let uw, let us, let ub, let ugs) = layer.upProj.encoding,
                   ggs == ugs, !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias {
                    args.setAddress(actA.gpuAddress, index: 0)
                    args.setAddress(gw, index: 1)
                    args.setAddress(gs, index: 2)
                    args.setAddress(gb, index: 3)
                    args.setAddress(uw, index: 4)
                    args.setAddress(us, index: 5)
                    args.setAddress(ub, index: 6)
                    args.setAddress(gateBuf.gpuAddress, index: 7)
                    args.setAddress(linBase + offs.gate, index: 8)
                    encoder.setComputePipelineState(batchQ4GateUpSwigluPipes[seqLen - 1])
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (cfg.intermediateSize + 7) / 8, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                } else {
                    // gate and up projections read actA and write disjoint buffers concurrently.
                    encodeLinear(encoder, args, inAddr: actA.gpuAddress, w: layer.gateProj, outBuf: gateBuf, rows: seqLen, paramAddr: linBase + offs.gate)
                    encodeLinear(encoder, args, inAddr: actA.gpuAddress, w: layer.upProj, outBuf: upBuf, rows: seqLen, paramAddr: linBase + offs.up)
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeSwiGLU(
                        encoder, args, gate: gateBuf, up: upBuf, count: seqLen * cfg.intermediateSize,
                        countAddr: tParams.swigluCountBuf.gpuAddress
                    )
                }
            }

            // 8. down_proj + residual from B into A
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeLinear(encoder, args, inAddr: gateBuf.gpuAddress, w: layer.downProj, outBuf: actA, resBuf: actB, rows: seqLen, paramAddr: linBase + offs.down)
        }

        // Final Talker RMSNorm: actA -> actB
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
        encodeRMSNorm(encoder, args, inBuf: actA, norm: talkerNorm, outBuf: actB, rows: seqLen, paramAddr: normBase + (talkerNorm.isBF16 ? 0 : 64))
    }

    // MARK: - CodePredictor All-15-Passes Single-Command-Buffer Encoder

    private struct CPParamSet {
        let buffers: [any MTLBuffer]
        let linBuf: any MTLBuffer
        let normBuf: any MTLBuffer           // 0: sLen2 BF16, 64: sLen2 F32, 128: sLen1 BF16, 192: sLen1 F32
        let qkBuf: any MTLBuffer
        let sdpaBuf: any MTLBuffer
        let fusedAttnBuf: any MTLBuffer
        let embedBuf: any MTLBuffer
        let sampleBuf: any MTLBuffer
        let sampleEmbedBuf: any MTLBuffer    // 0: BF16, 64: F32
        let swigluCntBuf: any MTLBuffer
        let fusedQKVBuf: any MTLBuffer       // [0..<L]: sLen=2, [L..<2L]: sLen=1 (64B stride)
        let fusedGateUpBuf: any MTLBuffer    // [0..<L]: sLen=2, [L..<2L]: sLen=1 (64B stride)
        let fusedLMHeadBuf: any MTLBuffer    // [0..<passCount]: cpNorm + cpLMHeads[i] (rows=1, 64B stride)
        let sumCodecEmbedsBuf: any MTLBuffer // single 64B slot
        // Slot offsets (in bytes, 64B stride)
        let mtpPass0Off: UInt64
        let mtpPass1Off: UInt64
        let layerPass0Offs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)]
        let layerPass1Offs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)]
        let lmHeadOffs: [UInt64]
        let embedCode0ForCP0Off: UInt64
        let embedCode0ForNextOff: UInt64
        let embedCPPassOffs: [UInt64]   // index c-1 for pass c = 1..14
        let embedCPAccumOffs: [UInt64]  // index i for i = 0..14 accumulating into nextCodecEmbedBuf
    }

    private func buildCodePredictorParamBuffers(sampling: SamplingConfig, stepIndex: Int) throws -> CPParamSet {
        let cfg = configuration
        let passCount = cfg.numCodeGroups - 1 // 15
        let cpKVCap = UInt32(cfg.numCodeGroups + 1)

        var linList: [TalkerLinearParams] = []
        func pushLin(_ rows: Int, _ w: LinearWeights, addRes: Bool = false) -> UInt64 {
            let idx = linList.count
            linList.append(makeLinearParams(rows: rows, w: w, addResidual: addRes))
            return UInt64(idx * 64)
        }

        let mtpPass0Off: UInt64 = mtpProjection.map { pushLin(2, $0) } ?? 0
        let mtpPass1Off: UInt64 = mtpProjection.map { pushLin(1, $0) } ?? 0

        var p0LayerOffs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        var p1LayerOffs: [(q: UInt64, k: UInt64, v: UInt64, o: UInt64, gate: UInt64, up: UInt64, down: UInt64)] = []
        var fusedQKV0: [TalkerFusedQKVParams] = []
        var fusedQKV1: [TalkerFusedQKVParams] = []
        var fusedGU0: [TalkerFusedGateUpParams] = []
        var fusedGU1: [TalkerFusedGateUpParams] = []
        for l in cpLayers {
            p0LayerOffs.append((
                q: pushLin(2, l.qProj), k: pushLin(2, l.kProj), v: pushLin(2, l.vProj), o: pushLin(2, l.oProj, addRes: true),
                gate: pushLin(2, l.gateProj), up: pushLin(2, l.upProj), down: pushLin(2, l.downProj, addRes: true)
            ))
            p1LayerOffs.append((
                q: pushLin(1, l.qProj), k: pushLin(1, l.kProj), v: pushLin(1, l.vProj), o: pushLin(1, l.oProj, addRes: true),
                gate: pushLin(1, l.gateProj), up: pushLin(1, l.upProj), down: pushLin(1, l.downProj, addRes: true)
            ))
            let qkvInfo = fusedQKVInfo(l)
            let qkvFlags: UInt32 = (l.inputNorm.isBF16 ? 1 : 0) | ((qkvInfo?.isQ8 ?? false) ? 2 : 0)
            let qkvGS = UInt32(qkvInfo?.groupSize ?? 64)
            fusedQKV0.append(TalkerFusedQKVParams(
                rows: 2, inFeatures: UInt32(cfg.cpHiddenSize),
                qOutFeatures: UInt32(l.qProj.outFeatures), kOutFeatures: UInt32(l.kProj.outFeatures), vOutFeatures: UInt32(l.vProj.outFeatures),
                groupSize: qkvGS, rmsNormEps: cfg.rmsNormEps, flags: qkvFlags
            ))
            fusedQKV1.append(TalkerFusedQKVParams(
                rows: 1, inFeatures: UInt32(cfg.cpHiddenSize),
                qOutFeatures: UInt32(l.qProj.outFeatures), kOutFeatures: UInt32(l.kProj.outFeatures), vOutFeatures: UInt32(l.vProj.outFeatures),
                groupSize: qkvGS, rmsNormEps: cfg.rmsNormEps, flags: qkvFlags
            ))
            let guGS = UInt32(fusedGateUpGroupSize(l) ?? 64)
            let postBF16: UInt32 = l.postNorm.isBF16 ? 1 : 0
            fusedGU0.append(TalkerFusedGateUpParams(
                rows: 2, inFeatures: UInt32(cfg.cpHiddenSize), outFeatures: UInt32(l.gateProj.outFeatures),
                groupSize: guGS, rmsNormEps: cfg.rmsNormEps, normIsBF16: postBF16
            ))
            fusedGU1.append(TalkerFusedGateUpParams(
                rows: 1, inFeatures: UInt32(cfg.cpHiddenSize), outFeatures: UInt32(l.gateProj.outFeatures),
                groupSize: guGS, rmsNormEps: cfg.rmsNormEps, normIsBF16: postBF16
            ))
        }
        var lmHeadOffs: [UInt64] = []
        var fusedLMHeads: [TalkerFusedGateUpParams] = []
        for h in cpLMHeads {
            lmHeadOffs.append(pushLin(1, h))
            let lmGS: UInt32 = if case .q4(_, _, _, let g) = h.encoding { UInt32(g) } else { 64 }
            fusedLMHeads.append(TalkerFusedGateUpParams(
                rows: 1, inFeatures: UInt32(cfg.cpHiddenSize), outFeatures: UInt32(h.outFeatures),
                groupSize: lmGS, rmsNormEps: cfg.rmsNormEps, normIsBF16: cpNorm.isBF16 ? 1 : 0
            ))
        }

        let normList = [
            TalkerNormParams(rows: 2, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            TalkerNormParams(rows: 2, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
            TalkerNormParams(rows: 1, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 1),
            TalkerNormParams(rows: 1, dim: UInt32(cfg.cpHiddenSize), eps: cfg.rmsNormEps, weightIsBF16: 0),
        ]

        var qkList: [TalkerQKNormRoPEKVParams] = []
        var sdpaList: [TalkerSDPAParams] = []
        var fusedAttnList: [TalkerCPFusedAttnParams] = []
        var sampleList: [TalkerSampleParams] = []
        let kvIsFP32: UInt32 = (cfg.kvCachePrecision == .fp32) ? 1 : 0
        var cpQKFlags: UInt32 = cpLayers[0].qNorm.isBF16 ? 1 : 0
        if kvIsFP32 != 0 { cpQKFlags |= 4 }
        for passIdx in 0 ..< passCount {
            let sLen: UInt32 = (passIdx == 0) ? 2 : 1
            let pOff: UInt32 = (passIdx == 0) ? 0 : UInt32(passIdx + 1)
            let cpScale: Float = 1.0 / sqrt(Float(cfg.cpHeadDim))
            qkList.append(TalkerQKNormRoPEKVParams(
                seqLen: sLen,
                numQHeads: UInt32(cfg.cpNumQHeads),
                numKVHeads: UInt32(cfg.cpNumKVHeads),
                headDim: UInt32(cfg.cpHeadDim),
                posOffset: pOff,
                ropeTheta: cfg.ropeTheta,
                rmsNormEps: cfg.rmsNormEps,
                kvCapacity: cpKVCap,
                kvKeep: 0,
                kvWindow: 0,
                flags: cpQKFlags,
                mropeH: 0,
                mropeW: 0
            ))
            sdpaList.append(TalkerSDPAParams(
                seqLen: sLen,
                numQHeads: UInt32(cfg.cpNumQHeads),
                numKVHeads: UInt32(cfg.cpNumKVHeads),
                headDim: UInt32(cfg.cpHeadDim),
                posOffset: pOff,
                kvCapacity: cpKVCap,
                kvKeep: 0,
                kvWindow: 0,
                scale: cpScale,
                kvIsFP32: kvIsFP32
            ))
            fusedAttnList.append(TalkerCPFusedAttnParams(
                seqLen: sLen,
                numQHeads: UInt32(cfg.cpNumQHeads),
                numKVHeads: UInt32(cfg.cpNumKVHeads),
                headDim: UInt32(cfg.cpHeadDim),
                posOffset: pOff,
                ropeTheta: cfg.ropeTheta,
                rmsNormEps: cfg.rmsNormEps,
                scale: cpScale,
                kvCapacity: cpKVCap,
                flags: cpQKFlags
            ))
            // CodePredictor NEVER applies repetition penalty or EOS suppression!
            sampleList.append(makeSampleParams(
                vocabSize: cfg.cpVocabSize,
                codecVocabSize: cfg.cpVocabSize,
                eosTokenId: 0xFFFF_FFFF,
                allowsEOS: false,
                suppressAboveCodec: false,
                sampling: SamplingConfig(
                    temperature: sampling.temperature,
                    topP: sampling.topP,
                    topK: sampling.topK,
                    minP: sampling.minP,
                    repetitionPenalty: 1.0,
                    seed: sampling.seed,
                    reinsertsEOSAfterFiltering: false
                ),
                outCodeOffset: UInt32(1 + passIdx),
                updateSeenMask: false,
                computeIntrospect: false,
                stepCounter: UInt32(stepIndex),
                codebookIndex: UInt32(1 + passIdx)
            ))
        }

        // Dense BF16/F32 embedding lookup param slots
        let codecIsF32: UInt32 = if case .dense(_, let f32) = codecEmbedding.encoding, f32 { 2 } else { 0 }
        var embList: [TalkerEmbedBF16Params] = []
        func pushEmb(_ e: TalkerEmbedBF16Params) -> UInt64 {
            let idx = embList.count
            embList.append(e)
            return UInt64(idx * 64)
        }
        // code_0 -> cpEmbedInBuf[row 1]
        let embCode0CP0 = pushEmb(TalkerEmbedBF16Params(count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.vocabSize), tokenIndexOffset: 0, dstRowOffset: 1, flags: codecIsF32))
        // code_0 -> nextCodecTargetBuf[row 0] (fallback path only)
        let embCode0Next = pushEmb(TalkerEmbedBF16Params(count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.vocabSize), tokenIndexOffset: 0, dstRowOffset: 0, flags: codecIsF32))
        var cpPassOffs: [UInt64] = []
        for passIdx in 1 ..< passCount {
            let eIsF32: UInt32 = if case .dense(_, let f32) = cpCodecEmbeddings[passIdx - 1].encoding, f32 { 2 } else { 0 }
            cpPassOffs.append(pushEmb(TalkerEmbedBF16Params(count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize), tokenIndexOffset: UInt32(passIdx), dstRowOffset: 0, flags: eIsF32)))
        }
        var cpAccumOffs: [UInt64] = []
        for idx in 0 ..< passCount {
            let eIsF32: UInt32 = if case .dense(_, let f32) = cpCodecEmbeddings[idx].encoding, f32 { 2 } else { 0 }
            cpAccumOffs.append(pushEmb(TalkerEmbedBF16Params(count: 1, dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize), tokenIndexOffset: UInt32(1 + idx), dstRowOffset: 0, flags: eIsF32 | 1)))
        }

        let linBuf = try makeAlignedParamsBuffer(linList, label: "Talker.CP.LinP")
        let normBuf = try makeAlignedParamsBuffer(normList, label: "Talker.CP.NormP")
        let qkBuf = try makeAlignedParamsBuffer(qkList, label: "Talker.CP.QKP")
        let sdpaBuf = try makeAlignedParamsBuffer(sdpaList, label: "Talker.CP.SDPAP")
        let fusedAttnBuf = try makeAlignedParamsBuffer(fusedAttnList, label: "Talker.CP.FusedAttnP")
        let embBuf = try makeAlignedParamsBuffer(embList, label: "Talker.CP.EmbP")
        let sampleBuf = try makeAlignedParamsBuffer(sampleList, label: "Talker.CP.SampleP")
        let sampleEmbedBuf = try makeAlignedParamsBuffer([
            TalkerCPSampleEmbedParams(dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize), isF32: 0, reserved: 0),
            TalkerCPSampleEmbedParams(dim: UInt32(cfg.hiddenSize), vocabSize: UInt32(cfg.cpVocabSize), isF32: 1, reserved: 0),
        ], label: "Talker.CP.SampleEmbP")
        let swigluCntBuf = try makeAlignedParamsBuffer([UInt32(2 * cfg.cpIntermediateSize), UInt32(cfg.cpIntermediateSize)], label: "Talker.CP.SwiGLUCnt")
        let fusedQKVBuf = try makeAlignedParamsBuffer(fusedQKV0 + fusedQKV1, label: "Talker.CP.FusedQKVP")
        let fusedGateUpBuf = try makeAlignedParamsBuffer(fusedGU0 + fusedGU1, label: "Talker.CP.FusedGUP")
        let fusedLMHeadBuf = try makeAlignedParamsBuffer(fusedLMHeads, label: "Talker.CP.FusedLMP")
        let sumCodecBuf = try runtime.makeConstantBuffer(
            TalkerSumCodecEmbedsParams(
                dim: UInt32(cfg.hiddenSize),
                numGroups: UInt32(cfg.numCodeGroups),
                talkerVocab: UInt32(cfg.vocabSize),
                cpVocab: UInt32(cfg.cpVocabSize),
                flags: codecEmbedSumFlags
            ),
            label: "Talker.CP.SumCodecP"
        )

        return CPParamSet(
            buffers: [linBuf, normBuf, qkBuf, sdpaBuf, fusedAttnBuf, embBuf, sampleBuf, sampleEmbedBuf, swigluCntBuf, fusedQKVBuf, fusedGateUpBuf, fusedLMHeadBuf, sumCodecBuf],
            linBuf: linBuf,
            normBuf: normBuf,
            qkBuf: qkBuf,
            sdpaBuf: sdpaBuf,
            fusedAttnBuf: fusedAttnBuf,
            embedBuf: embBuf,
            sampleBuf: sampleBuf,
            sampleEmbedBuf: sampleEmbedBuf,
            swigluCntBuf: swigluCntBuf,
            fusedQKVBuf: fusedQKVBuf,
            fusedGateUpBuf: fusedGateUpBuf,
            fusedLMHeadBuf: fusedLMHeadBuf,
            sumCodecEmbedsBuf: sumCodecBuf,
            mtpPass0Off: mtpPass0Off,
            mtpPass1Off: mtpPass1Off,
            layerPass0Offs: p0LayerOffs,
            layerPass1Offs: p1LayerOffs,
            lmHeadOffs: lmHeadOffs,
            embedCode0ForCP0Off: embCode0CP0,
            embedCode0ForNextOff: embCode0Next,
            embedCPPassOffs: cpPassOffs,
            embedCPAccumOffs: cpAccumOffs
        )
    }

    // updateCodePredictorSampleParams always disables repetition, EOS, seen-mask
    // updates and introspection. Leave other policies on the general sampler.
    func rankedPredictor(for sampling: SamplingConfig) -> PredictorPipelines? {
        guard sampling.topK == 50, sampling.topP == 1, sampling.minP == 0,
              sampling.temperature == 0.9 || sampling.temperature == 1 else { return nil }
        return cpTop50
    }

    private func encodeCodePredictorLoop(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        state: DecodeState,
        cpParams: CPParamSet,
        sampling: SamplingConfig,
        nextCodecTargetBuf: (any MTLBuffer)?
    ) {
        let ranked = rankedPredictor(for: sampling)
        let cfg = configuration
        let passCount = cfg.numCodeGroups - 1
        let linBase = cpParams.linBuf.gpuAddress
        let embBase = cpParams.embedBuf.gpuAddress
        let normBase = cpParams.normBuf.gpuAddress
        let useFusedSum = (codecEmbedTablePtrsBuf != nil)

        func denseInfo(_ emb: EmbeddingWeights) -> (addr: UInt64, isF32: Bool) {
            switch emb.encoding {
            case .dense(let addr, let isF32): return (addr, isF32)
            case .q8: preconditionFailure("codec_embedding must be dense (validated in init)")
            }
        }
        func denseAddr(_ emb: EmbeddingWeights) -> UInt64 {
            denseInfo(emb).addr
        }
        let cpGQARatio = cfg.cpNumQHeads / cfg.cpNumKVHeads
        let canFuseCPAttn = (cpGQARatio >= 1 && cpGQARatio <= 8)

        // Seed cpEmbedInBuf[row 1] = talker.codec_embedding[code_0].
        // When fused sum is active, nextCodecTargetBuf is computed in one single dispatch at the end!
        args.setAddress(state.codesOutBuf.gpuAddress, index: 0)
        args.setAddress(denseAddr(codecEmbedding), index: 1)
        args.setAddress(state.cpEmbedInBuf.gpuAddress, index: 2)
        args.setAddress(embBase + cpParams.embedCode0ForCP0Off, index: 3)
        encoder.setComputePipelineState(embedDensePipe)
        encoder.setArgumentTable(args)
        encoder.dispatchThreadgroups(
            threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
        if let targetBuf = nextCodecTargetBuf, !useFusedSum {
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(state.codesOutBuf.gpuAddress, index: 0)
            args.setAddress(denseAddr(codecEmbedding), index: 1)
            args.setAddress(targetBuf.gpuAddress, index: 2)
            args.setAddress(embBase + cpParams.embedCode0ForNextOff, index: 3)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        for passIdx in 0 ..< passCount {
            let sLen = (passIdx == 0) ? 2 : 1
            let layerOffs = (passIdx == 0) ? cpParams.layerPass0Offs : cpParams.layerPass1Offs
            let normRowBase: UInt64 = (passIdx == 0) ? 0 : 128
            let fusedLayerBase = (passIdx == 0) ? 0 : cpLayers.count
            let qkAddr = cpParams.qkBuf.gpuAddress + UInt64(passIdx * 64)
            let sdpaAddr = cpParams.sdpaBuf.gpuAddress + UInt64(passIdx * 64)
            let fusedAttnAddr = cpParams.fusedAttnBuf.gpuAddress + UInt64(passIdx * 64)
            let swigluCntAddr = cpParams.swigluCntBuf.gpuAddress + UInt64((passIdx == 0 ? 0 : 1) * 64)

            // Optional small_to_mtp_projection (2048 -> 1024 on 1.7B).
            // On passIdx > 0, previous pass's `cpSampleAndEmbedPipe` already wrote directly into
            // `cpEmbedInBuf` (with MTP) or `cpActA` (without MTP, avoiding an extra blit + barrier).
            if let mtp = mtpProjection {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeLinear(
                    encoder, args,
                    inAddr: state.cpEmbedInBuf.gpuAddress,
                    w: mtp,
                    outBuf: state.cpActA,
                    rows: sLen,
                    paramAddr: linBase + ((passIdx == 0) ? cpParams.mtpPass0Off : cpParams.mtpPass1Off)
                )
            } else if passIdx == 0 {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                encoder.copy(
                    sourceBuffer: state.cpEmbedInBuf,
                    sourceOffset: 0,
                    destinationBuffer: state.cpActA,
                    destinationOffset: 0,
                    size: sLen * cfg.cpHiddenSize * 4
                )
            }

            // 5 CodePredictor transformer layers
            for (lIdx, layer) in cpLayers.enumerated() {
                let offs = layerOffs[lIdx]
                if lIdx == 0 && passIdx == 0 && mtpProjection == nil {
                    encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                } else {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                }

                // 1 & 2. Fused Input RMSNorm + Q/K/V GEMV (weight-sharing R=2 on Pass 0 when cpHiddenSize <= 1024)
                if cfg.cpHiddenSize <= 2_048, let qkv = fusedQKVInfo(layer) {
                    args.setAddress(state.cpActA.gpuAddress, index: 0)
                    args.setAddress(layer.inputNorm.addr, index: 1)
                    args.setAddress(qkv.qw, index: 2)
                    args.setAddress(qkv.qs, index: 3)
                    args.setAddress(qkv.qb, index: 4)
                    args.setAddress(qkv.kw, index: 5)
                    args.setAddress(qkv.ks, index: 6)
                    args.setAddress(qkv.kb, index: 7)
                    args.setAddress(qkv.vw, index: 8)
                    args.setAddress(qkv.vs, index: 9)
                    args.setAddress(qkv.vb, index: 10)
                    args.setAddress(state.cpQBuf.gpuAddress, index: 11)
                    args.setAddress(state.cpKBuf.gpuAddress, index: 12)
                    args.setAddress(state.cpVBuf.gpuAddress, index: 13)
                    args.setAddress(cpParams.fusedQKVBuf.gpuAddress + UInt64((fusedLayerBase + lIdx) * 64), index: 14)
                    let useR2 = (sLen == 2 && cfg.cpHiddenSize <= 1_024)
                    encoder.setComputePipelineState(useR2 ? rmsnormQKVGemvR2Pipe : rmsnormQKVGemvPipe)
                    encoder.setArgumentTable(args)
                    let totalOut = layer.qProj.outFeatures + layer.kProj.outFeatures + layer.vProj.outFeatures
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (totalOut + 7) / 8, height: useR2 ? 1 : sLen, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                } else {
                    encodeRMSNorm(encoder, args, inBuf: state.cpActA, norm: layer.inputNorm, outBuf: state.cpActB, rows: sLen, paramAddr: normBase + normRowBase + (layer.inputNorm.isBF16 ? 0 : 64))
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeLinear(encoder, args, inAddr: state.cpActB.gpuAddress, w: layer.qProj, outBuf: state.cpQBuf, rows: sLen, paramAddr: linBase + offs.q)
                    encodeLinear(encoder, args, inAddr: state.cpActB.gpuAddress, w: layer.kProj, outBuf: state.cpKBuf, rows: sLen, paramAddr: linBase + offs.k)
                    encodeLinear(encoder, args, inAddr: state.cpActB.gpuAddress, w: layer.vProj, outBuf: state.cpVBuf, rows: sLen, paramAddr: linBase + offs.v)
                }

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                if canFuseCPAttn {
                    args.setAddress(state.cpQBuf.gpuAddress, index: 0)
                    args.setAddress(state.cpKBuf.gpuAddress, index: 1)
                    args.setAddress(state.cpVBuf.gpuAddress, index: 2)
                    args.setAddress(layer.qNorm.addr, index: 3)
                    args.setAddress(layer.kNorm.addr, index: 4)
                    args.setAddress(state.cpKCaches[lIdx].gpuAddress, index: 5)
                    args.setAddress(state.cpVCaches[lIdx].gpuAddress, index: 6)
                    args.setAddress(state.cpSDPABuf.gpuAddress, index: 7)
                    args.setAddress(fusedAttnAddr, index: 8)
                    encoder.setComputePipelineState(cpFusedAttnPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: cfg.cpNumKVHeads, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 32 * cpGQARatio, height: 1, depth: 1)
                    )
                } else {
                    args.setAddress(state.cpQBuf.gpuAddress, index: 0)
                    args.setAddress(state.cpKBuf.gpuAddress, index: 1)
                    args.setAddress(state.cpVBuf.gpuAddress, index: 2)
                    args.setAddress(layer.qNorm.addr, index: 3)
                    args.setAddress(layer.kNorm.addr, index: 4)
                    args.setAddress(state.codesOutBuf.gpuAddress, index: 5) // unused (useMRoPE == 0)
                    args.setAddress(state.cpKCaches[lIdx].gpuAddress, index: 6)
                    args.setAddress(state.cpVCaches[lIdx].gpuAddress, index: 7)
                    args.setAddress(qkAddr, index: 8)
                    encoder.setComputePipelineState(qkNormRopeKVPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: cfg.cpNumQHeads + cfg.cpNumKVHeads, height: sLen, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                    )

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(state.cpQBuf.gpuAddress, index: 0)
                    args.setAddress(state.cpKCaches[lIdx].gpuAddress, index: 1)
                    args.setAddress(state.cpVCaches[lIdx].gpuAddress, index: 2)
                    args.setAddress(state.cpSDPABuf.gpuAddress, index: 3)
                    args.setAddress(sdpaAddr, index: 4)
                    encoder.setComputePipelineState(gqaSDPAPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: cfg.cpNumQHeads, height: sLen, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                    )
                }

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeLinear(encoder, args, inAddr: state.cpSDPABuf.gpuAddress, w: layer.oProj, outBuf: state.cpActB, resBuf: state.cpActA, rows: sLen, paramAddr: linBase + offs.o)

                // 6 & 7. Fused Post-Attention RMSNorm + Q4 Gate + Up + SwiGLU GEMV (weight-sharing R=2 on Pass 0)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                if cfg.cpHiddenSize <= 2_048,
                   case .q4(let gw, let gs, let gb, let ggs) = layer.gateProj.encoding,
                   case .q4(let uw, let us, let ub, let ugs) = layer.upProj.encoding,
                   ggs == ugs, !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias {
                    args.setAddress(state.cpActB.gpuAddress, index: 0)
                    args.setAddress(layer.postNorm.addr, index: 1)
                    args.setAddress(gw, index: 2)
                    args.setAddress(gs, index: 3)
                    args.setAddress(gb, index: 4)
                    args.setAddress(uw, index: 5)
                    args.setAddress(us, index: 6)
                    args.setAddress(ub, index: 7)
                    args.setAddress(state.cpGateBuf.gpuAddress, index: 8)
                    args.setAddress(cpParams.fusedGateUpBuf.gpuAddress + UInt64((fusedLayerBase + lIdx) * 64), index: 9)
                    let useR2 = (sLen == 2 && cfg.cpHiddenSize <= 1_024)
                    encoder.setComputePipelineState(useR2 ? rmsnormQ4GateUpSwigluR2Pipe : rmsnormQ4GateUpSwigluPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (cfg.cpIntermediateSize + 7) / 8, height: useR2 ? 1 : sLen, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                } else {
                    encodeRMSNorm(encoder, args, inBuf: state.cpActB, norm: layer.postNorm, outBuf: state.cpActA, rows: sLen, paramAddr: normBase + normRowBase + (layer.postNorm.isBF16 ? 0 : 64))
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    if case .q4(let gw, let gs, let gb, let ggs) = layer.gateProj.encoding,
                       case .q4(let uw, let us, let ub, let ugs) = layer.upProj.encoding,
                       ggs == ugs, !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias {
                        args.setAddress(state.cpActA.gpuAddress, index: 0)
                        args.setAddress(gw, index: 1)
                        args.setAddress(gs, index: 2)
                        args.setAddress(gb, index: 3)
                        args.setAddress(uw, index: 4)
                        args.setAddress(us, index: 5)
                        args.setAddress(ub, index: 6)
                        args.setAddress(state.cpGateBuf.gpuAddress, index: 7)
                        args.setAddress(linBase + offs.gate, index: 8)
                        encoder.setComputePipelineState(batchQ4GateUpSwigluPipes[sLen - 1])
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(
                            threadgroupsPerGrid: MTLSize(width: (cfg.cpIntermediateSize + 7) / 8, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                        )
                    } else {
                        encodeLinear(encoder, args, inAddr: state.cpActA.gpuAddress, w: layer.gateProj, outBuf: state.cpGateBuf, rows: sLen, paramAddr: linBase + offs.gate)
                        encodeLinear(encoder, args, inAddr: state.cpActA.gpuAddress, w: layer.upProj, outBuf: state.cpUpBuf, rows: sLen, paramAddr: linBase + offs.up)
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        encodeSwiGLU(
                            encoder, args, gate: state.cpGateBuf, up: state.cpUpBuf, count: sLen * cfg.cpIntermediateSize,
                            countAddr: swigluCntAddr
                        )
                    }
                }

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeLinear(encoder, args, inAddr: state.cpGateBuf.gpuAddress, w: layer.downProj, outBuf: state.cpActA, resBuf: state.cpActB, rows: sLen, paramAddr: linBase + offs.down)
            }

            // Final CP RMSNorm + lm_head[passIdx] on last token -> cpLogitsBuf (fused single dispatch for Q4!)
            let lastRowByteOff = UInt64((sLen - 1) * cfg.cpHiddenSize * 4)
            let lmHead = cpLMHeads[passIdx]
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            if cfg.cpHiddenSize <= 2_048, !lmHead.hasAddBias,
               case .q4(let wAddr, let sAddr, let bAddr, _) = lmHead.encoding {
                args.setAddress(state.cpActA.gpuAddress + lastRowByteOff, index: 0)
                args.setAddress(cpNorm.addr, index: 1)
                args.setAddress(wAddr, index: 2)
                args.setAddress(sAddr, index: 3)
                args.setAddress(bAddr, index: 4)
                args.setAddress(state.cpLogitsBuf.gpuAddress, index: 5)
                args.setAddress(cpParams.fusedLMHeadBuf.gpuAddress + UInt64(passIdx * 64), index: 6)
                encoder.setComputePipelineState(rmsnormQ4GemvPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (lmHead.outFeatures + 7) / 8, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                encodeRMSNorm(encoder, args, inBuf: state.cpActA, norm: cpNorm, outBuf: state.cpActB, rows: sLen, paramAddr: normBase + normRowBase + (cpNorm.isBF16 ? 0 : 64))
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeLinear(
                    encoder, args,
                    inAddr: state.cpActB.gpuAddress + lastRowByteOff,
                    w: lmHead,
                    outBuf: state.cpLogitsBuf,
                    rows: 1,
                    paramAddr: linBase + cpParams.lmHeadOffs[passIdx]
                )
            }

            // GPU Sample codebook (1 + passIdx) -> state.codesOutBuf[1 + passIdx],
            // fused with next-pass codec embedding copy on passes 0 ..< (passCount - 1).
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(state.cpLogitsBuf.gpuAddress, index: 0)
            args.setAddress(state.seenMaskBuf.gpuAddress, index: 1)
            args.setAddress(state.codesOutBuf.gpuAddress, index: 2)
            args.setAddress(state.introspectOutBuf.gpuAddress, index: 3)
            args.setAddress(cpParams.sampleBuf.gpuAddress + UInt64(passIdx * 64), index: 4)
            if passIdx + 1 < passCount {
                let nextEmb = denseInfo(cpCodecEmbeddings[passIdx])
                let nextDst = (mtpProjection == nil) ? state.cpActA.gpuAddress : state.cpEmbedInBuf.gpuAddress
                args.setAddress(nextEmb.addr, index: 5)
                args.setAddress(nextDst, index: 6)
                args.setAddress(cpParams.sampleEmbedBuf.gpuAddress + UInt64(nextEmb.isF32 ? 64 : 0), index: 7)
                encoder.setComputePipelineState(ranked?.sampleAndEmbed ?? cpSampleAndEmbedPipe)
            } else {
                encoder.setComputePipelineState(ranked?.sample ?? samplePipe)
            }
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        // Sum all 16 codec embeddings into targetBuf in ONE single dispatch!
        if let targetBuf = nextCodecTargetBuf {
            if let offsBuf = codecEmbedTablePtrsBuf {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(state.codesOutBuf.gpuAddress, index: 0)
                args.setAddress(mapped.buffer.gpuAddress, index: 1)
                args.setAddress(offsBuf.gpuAddress, index: 2)
                args.setAddress(targetBuf.gpuAddress, index: 3)
                args.setAddress(cpParams.sumCodecEmbedsBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(sumCodecEmbedsPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                for idx in 0 ..< passCount {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(state.codesOutBuf.gpuAddress, index: 0)
                    args.setAddress(denseAddr(cpCodecEmbeddings[idx]), index: 1)
                    args.setAddress(targetBuf.gpuAddress, index: 2)
                    args.setAddress(embBase + cpParams.embedCPAccumOffs[idx], index: 3)
                    encoder.setComputePipelineState(embedDensePipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (cfg.hiddenSize + 255) / 256, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                }
            }
        }
    }

    struct FusedQKVInfo {
        let isQ8: Bool
        let groupSize: Int
        let qw: UInt64, qs: UInt64, qb: UInt64
        let kw: UInt64, ks: UInt64, kb: UInt64
        let vw: UInt64, vs: UInt64, vb: UInt64
    }

    func fusedQKVInfo(_ layer: DecoderLayerWeights) -> FusedQKVInfo? {
        guard !layer.qProj.hasAddBias, !layer.kProj.hasAddBias, !layer.vProj.hasAddBias else { return nil }
        switch (layer.qProj.encoding, layer.kProj.encoding, layer.vProj.encoding) {
        case (.q8(let qw, let qs, let qb, let qg), .q8(let kw, let ks, let kb, let kg), .q8(let vw, let vs, let vb, let vg))
            where qg == kg && kg == vg:
            return FusedQKVInfo(isQ8: true, groupSize: qg, qw: qw, qs: qs, qb: qb, kw: kw, ks: ks, kb: kb, vw: vw, vs: vs, vb: vb)
        case (.q4(let qw, let qs, let qb, let qg), .q4(let kw, let ks, let kb, let kg), .q4(let vw, let vs, let vb, let vg))
            where qg == kg && kg == vg:
            return FusedQKVInfo(isQ8: false, groupSize: qg, qw: qw, qs: qs, qb: qb, kw: kw, ks: ks, kb: kb, vw: vw, vs: vs, vb: vb)
        default:
            return nil
        }
    }

    private func fusedGateUpGroupSize(_ layer: DecoderLayerWeights) -> Int? {
        guard !layer.gateProj.hasAddBias, !layer.upProj.hasAddBias else { return nil }
        if case .q4(_, _, _, let ggs) = layer.gateProj.encoding,
           case .q4(_, _, _, let ugs) = layer.upProj.encoding,
           ggs == ugs {
            return ggs
        }
        return nil
    }

    // MARK: - Low-Level Dispatch Encoders

    static func encodeQuantizedTiles(
        _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
        _ full: any MTLComputePipelineState, _ tails: PromptTails?, width: Int, columns: Int, rows: Int
    ) {
        let last = tails?.finalGroup(rows: rows, width: width, columns: columns)
        let groups = last == nil ? (rows + 31) / 32 : rows / 32
        let columnGroups = (columns + 31) / 32
        let threads = MTLSize(width: 128, height: 1, depth: 1)
        if groups > 0 {
            encoder.setComputePipelineState(full)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: columnGroups, height: groups, depth: 1), threadsPerThreadgroup: threads
            )
        }
        if let last {
            // Both dispatches read the same inputs and write disjoint rows.
            encoder.setComputePipelineState(last)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: columnGroups, height: 1, depth: 1), threadsPerThreadgroup: threads
            )
        }
    }

    // Shared by single, prefill and batch dispatch. Emit the exact argument
    // slots so tests can check the bindings independently of numerical parity.
    @inline(__always)
    func bindLinear(
        inAddr: UInt64, w: LinearWeights, outBuf: any MTLBuffer, resBuf: (any MTLBuffer)?,
        paramAddr: UInt64, setAddress: (UInt64, Int) -> Void
    ) {
        let output = outBuf.gpuAddress
        let residual = (resBuf ?? unusedResidual).gpuAddress
        let bias = w.hasAddBias ? w.addBiasAddr : unusedBias.gpuAddress
        precondition(output != residual && output != bias && residual != bias)
        setAddress(inAddr, 0)
        let slot: Int
        switch w.encoding {
        case .q4(let weight, let scales, let biases, _), .q8(let weight, let scales, let biases, _):
            setAddress(weight, 1)
            setAddress(scales, 2)
            setAddress(biases, 3)
            slot = 4
        case .dense(let weight, _):
            setAddress(weight, 1)
            slot = 2
        }
        setAddress(bias, slot)
        setAddress(output, slot + 1)
        setAddress(residual, slot + 2)
        setAddress(paramAddr, slot + 3)
    }

    func encodeSwiGLU(
        _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
        gate: any MTLBuffer, up: any MTLBuffer, count: Int, countAddr: UInt64
    ) {
        args.setAddress(gate.gpuAddress, index: 0)
        args.setAddress(up.gpuAddress, index: 1)
        args.setAddress(countAddr, index: 2)
        encoder.setComputePipelineState(swigluPipe)
        encoder.setArgumentTable(args)
        encoder.dispatchThreadgroups(
            threadgroupsPerGrid: MTLSize(width: (count + 255) / 256, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    func encodeLinear(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        inBuf: any MTLBuffer,
        w: LinearWeights,
        outBuf: any MTLBuffer,
        resBuf: (any MTLBuffer)? = nil,
        rows: Int,
        paramAddr: UInt64
    ) {
        encodeLinear(encoder, args, inAddr: inBuf.gpuAddress, w: w, outBuf: outBuf, resBuf: resBuf, rows: rows, paramAddr: paramAddr)
    }

    func encodeLinear(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        inAddr: UInt64,
        w: LinearWeights,
        outBuf: any MTLBuffer,
        resBuf: (any MTLBuffer)? = nil,
        rows: Int,
        paramAddr: UInt64
    ) {
        bindLinear(inAddr: inAddr, w: w, outBuf: outBuf, resBuf: resBuf, paramAddr: paramAddr) {
            args.setAddress($0, index: $1)
        }
        let useGEMV = (rows <= 4)

        switch w.encoding {
        case .q4:
            if useGEMV {
                let pipe = (rows >= 2) ? batchQ4GemvPipes[rows - 1] : q4GemvPipe
                encoder.setComputePipelineState(pipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outFeatures + 15) / 16, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                Self.encodeQuantizedTiles(
                    encoder, args, q4GemmTiledPipe, q4PromptTails,
                    width: w.inFeatures, columns: w.outFeatures, rows: rows
                )
            }

        case .q8:
            if useGEMV {
                let pipe = (rows >= 2) ? batchQ8GemvPipes[rows - 1] : q8GemvPipe
                encoder.setComputePipelineState(pipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outFeatures + 15) / 16, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                Self.encodeQuantizedTiles(
                    encoder, args, q8GemmTiledPipe, q8PromptTails,
                    width: w.inFeatures, columns: w.outFeatures, rows: rows
                )
            }

        case .dense:
            if useGEMV {
                let pipe = (rows >= 2) ? batchDenseGemvPipes[rows - 1] : denseGemvPipe
                encoder.setComputePipelineState(pipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outFeatures + 7) / 8, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            } else {
                encoder.setComputePipelineState(denseGemmTiledPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outFeatures + 31) / 32, height: (rows + 31) / 32, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }
        }
    }

    func encodeRMSNorm(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        inBuf: any MTLBuffer,
        norm: NormWeights,
        outBuf: any MTLBuffer,
        rows: Int,
        paramAddr: UInt64
    ) {
        args.setAddress(inBuf.gpuAddress, index: 0)
        args.setAddress(norm.addr, index: 1)
        args.setAddress(outBuf.gpuAddress, index: 2)
        args.setAddress(paramAddr, index: 3)
        encoder.setComputePipelineState(rmsNormPipe)
        encoder.setArgumentTable(args)
        encoder.dispatchThreadgroups(
            threadgroupsPerGrid: MTLSize(width: rows, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func encodeEmbedLookup(
        _ encoder: any MTL4ComputeCommandEncoder,
        _ args: any MTL4ArgumentTable,
        emb: EmbeddingWeights,
        tokenBuf: any MTLBuffer,
        outBuf: any MTLBuffer,
        paramAddr: UInt64,
        count: Int
    ) {
        switch emb.encoding {
        case .q8(let wAddr, let sAddr, let bAddr, _):
            args.setAddress(tokenBuf.gpuAddress, index: 0)
            args.setAddress(wAddr, index: 1)
            args.setAddress(sAddr, index: 2)
            args.setAddress(bAddr, index: 3)
            args.setAddress(outBuf.gpuAddress, index: 4)
            args.setAddress(paramAddr, index: 5)
            encoder.setComputePipelineState(embedQ8Pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (emb.dim + 15) / 16, height: (count + 15) / 16, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )
        case .dense(let wAddr, _):
            args.setAddress(tokenBuf.gpuAddress, index: 0)
            args.setAddress(wAddr, index: 1)
            args.setAddress(outBuf.gpuAddress, index: 2)
            args.setAddress(paramAddr, index: 3)
            encoder.setComputePipelineState(embedDensePipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (emb.dim + 15) / 16, height: (count + 15) / 16, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )
        }
    }

    // MARK: - KV Cache Capacity Management (Strong Exception Safety)

    private func ensureTalkerKVCapacity(state: DecodeState, requiredTotalFrames: Int) throws {
        let cfg = configuration
        let targetSlots: Int
        switch state.cacheMode {
        case .linear:
            guard requiredTotalFrames <= cfg.maxPositionEmbeddings else {
                throw Metal4Error.invalidInput("Talker KV cache exceeded maxPositionEmbeddings.")
            }
            if requiredTotalFrames <= state.kvCapacity && !state.talkerKCaches.isEmpty {
                return
            }
            let initial = min(512, historyPlan?.slots ?? 512)
            let reserve = initial < 512 && requiredTotalFrames <= 512 ? 0 : 128
            let minDesired = min(cfg.maxPositionEmbeddings, max(initial, requiredTotalFrames + reserve))
            var cap = max(initial, state.kvCapacity)
            while cap < minDesired {
                cap = min(cfg.maxPositionEmbeddings, cap * 2)
            }
            targetSlots = min(cfg.maxPositionEmbeddings, cap)
        case .rotating(let keep, let window):
            let fixedCap = keep + window
            guard fixedCap <= cfg.maxPositionEmbeddings else {
                throw Metal4Error.invalidInput("Talker rotating cache keep+window (\(fixedCap)) exceeds maxPositionEmbeddings.")
            }
            if fixedCap <= state.kvCapacity && !state.talkerKCaches.isEmpty {
                return
            }
            targetSlots = fixedCap
        }

        let kvDim = cfg.numKVHeads * cfg.headDim
        let kvElemBytes = (cfg.kvCachePrecision == .fp32) ? 4 : 2
        let rowBytes = kvDim * kvElemBytes
        let byteLen = try checkedMul(targetSlots, rowBytes, label: "Talker.KVCacheBytes")
        guard byteLen <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("Talker KV cache buffer exceeds device limit.")
        }

        var newK: [any MTLBuffer] = []
        var newV: [any MTLBuffer] = []
        newK.reserveCapacity(cfg.numLayers)
        newV.reserveCapacity(cfg.numLayers)
        let copyRows = min(state.talkerOffset, state.kvCapacity)
        let copyBytes = copyRows * rowBytes
        for l in 0 ..< cfg.numLayers {
            let kb = try runtime.makeSharedBuffer(byteCount: byteLen, label: "Talker.KV.K.\(l)")
            let vb = try runtime.makeSharedBuffer(byteCount: byteLen, label: "Talker.KV.V.\(l)")
            if copyBytes > 0 && l < state.talkerKCaches.count {
                _ = unsafe memcpy(kb.contents(), state.talkerKCaches[l].contents(), copyBytes)
                _ = unsafe memcpy(vb.contents(), state.talkerVCaches[l].contents(), copyBytes)
            }
            newK.append(kb)
            newV.append(vb)
        }
        // Create & attach newRes BEFORE detaching oldRes so a throw preserves prior residency!
        let newRes = try runtime.makeResidencySet(buffers: newK + newV, label: "Vocello.Talker.KVRes")
        runtime.attachResidencySet(newRes)
        if let oldRes = state.kvResidency {
            runtime.detachResidencySet(oldRes)
        }
        state.talkerKCaches = newK
        state.talkerVCaches = newV
        state.kvCapacity = targetSlots
        state.kvResidency = newRes
        historyPlan?.observe?("talker", requiredTotalFrames, targetSlots)
    }

    // MARK: - Param Builders & Validation

    func makeLinearParams(rows: Int, w: LinearWeights, postSilu: Bool = false, addResidual: Bool = false) -> TalkerLinearParams {
        var flags: UInt32 = 0
        if w.hasAddBias { flags |= 1 }
        if w.addBiasIsBF16 { flags |= 2 }
        if postSilu { flags |= 4 }
        if addResidual { flags |= 8 }
        let gs: UInt32
        switch w.encoding {
        case .q4(_, _, _, let g): gs = UInt32(g)
        case .q8(_, _, _, let g): gs = UInt32(g)
        case .dense(_, let isF32):
            gs = 0
            if isF32 { flags |= 16 }
        }
        return TalkerLinearParams(
            rows: UInt32(rows),
            inFeatures: UInt32(w.inFeatures),
            outFeatures: UInt32(w.outFeatures),
            groupSize: gs,
            flags: flags
        )
    }

    private func makeEmbedParamBuffer(emb: EmbeddingWeights, count: Int) throws -> any MTLBuffer {
        switch emb.encoding {
        case .q8(_, _, _, let gs):
            return try runtime.makeConstantBuffer(
                TalkerEmbedQ8Params(count: UInt32(count), dim: UInt32(emb.dim), vocabSize: UInt32(emb.vocabSize), groupSize: UInt32(gs)),
                label: "Talker.EmbQ8P"
            )
        case .dense(_, let isF32):
            return try runtime.makeConstantBuffer(
                TalkerEmbedBF16Params(count: UInt32(count), dim: UInt32(emb.dim), vocabSize: UInt32(emb.vocabSize), tokenIndexOffset: 0, dstRowOffset: 0, flags: isF32 ? 2 : 0),
                label: "Talker.EmbDenseP"
            )
        }
    }

    func makeSampleParams(
        vocabSize: Int,
        codecVocabSize: Int,
        eosTokenId: UInt32,
        allowsEOS: Bool,
        suppressAboveCodec: Bool,
        sampling: SamplingConfig,
        outCodeOffset: UInt32,
        updateSeenMask: Bool,
        computeIntrospect: Bool,
        stepCounter: UInt32,
        codebookIndex: UInt32,
        uniform: Float? = nil
    ) -> TalkerSampleParams {
        var flags: UInt32 = 0
        if allowsEOS { flags |= 1 }
        if suppressAboveCodec { flags |= 2 }
        if sampling.reinsertsEOSAfterFiltering { flags |= 4 }
        if updateSeenMask { flags |= 8 }
        if computeIntrospect { flags |= 16 }
        // Reuse the inactive Philox low word to keep the 56-byte shader ABI.
        if uniform != nil { flags |= 32 }
        return TalkerSampleParams(
            vocabSize: UInt32(vocabSize),
            codecVocabSize: UInt32(codecVocabSize),
            eosTokenId: eosTokenId,
            flags: flags,
            temperature: sampling.temperature,
            topP: sampling.topP,
            topK: UInt32(max(0, sampling.topK)),
            minP: sampling.minP,
            repetitionPenalty: sampling.repetitionPenalty,
            outCodeOffset: outCodeOffset,
            seedLo: uniform?.bitPattern ?? UInt32(truncatingIfNeeded: sampling.seed),
            seedHi: UInt32(truncatingIfNeeded: sampling.seed >> 32),
            stepCounter: stepCounter,
            codebookIndex: codebookIndex
        )
    }

    func validateInputs(inputEmbeddings: [Float], seqLen: Int, positionIDs3D: [Int32]?) throws {
        guard seqLen > 0 else {
            throw Metal4Error.invalidInput("Talker seqLen must be > 0.")
        }
        let expected = try checkedMul(seqLen, configuration.hiddenSize, label: "Talker.InputEmbeds")
        guard inputEmbeddings.count == expected else {
            throw Metal4Error.invalidInput("Talker inputEmbeddings count \(inputEmbeddings.count) != \(expected).")
        }
        guard inputEmbeddings.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("Talker inputEmbeddings contain NaN or Inf.")
        }
        if let p3d = positionIDs3D {
            let expP = try checkedMul(3, seqLen, label: "Talker.Pos3D")
            guard p3d.count == expP else {
                throw Metal4Error.invalidInput("Talker positionIDs3D count \(p3d.count) != \(expP).")
            }
        }
    }

    func validateSampling(_ s: SamplingConfig) throws {
        guard s.temperature.isFinite,
              s.topP.isFinite, s.topP >= 0.0, s.topP <= 1.0,
              s.minP.isFinite, s.minP >= 0.0, s.minP <= 1.0,
              s.repetitionPenalty.isFinite, s.repetitionPenalty > 0,
              s.topK >= 0, s.topK <= Int(UInt32.max) else {
            throw Metal4Error.invalidInput("Invalid Talker SamplingConfig parameters.")
        }
    }

    func validateCacheMode(_ mode: KVCacheMode) throws {
        if case .rotating(let keep, let window) = mode {
            guard keep > 0, window > 0 else {
                throw Metal4Error.invalidInput("Rotating KV cache requires keep > 0 and window > 0.")
            }
            let (sum, ovf) = keep.addingReportingOverflow(window)
            guard !ovf, sum <= configuration.maxPositionEmbeddings else {
                throw Metal4Error.invalidInput("Rotating KV cache keep + window exceeds maxPositionEmbeddings.")
            }
        }
    }

    private func readFiniteFloats(from buffer: any MTLBuffer, count: Int, label: String) throws -> [Float] {
        var out = [Float](repeating: 0, count: count)
        out.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, buffer.contents(), count * 4)
            }
        }
        guard out.allSatisfy(\.isFinite) else {
            throw Metal4Error.gpuExecutionFailed("Talker \(label) produced non-finite values.")
        }
        return out
    }

    func checkedMul(_ a: Int, _ b: Int, label: String) throws -> Int {
        let (prod, ovf) = a.multipliedReportingOverflow(by: b)
        guard !ovf, prod >= 0 else {
            throw Metal4Error.invalidInput("\(label) size overflowed (\(a) * \(b)).")
        }
        return prod
    }

    func checkedFloatBytes(_ elements: Int, label: String) throws -> Int {
        guard elements >= 0, elements <= Int(Int32.max) else {
            throw Metal4Error.invalidInput("\(label) element count \(elements) out of bounds.")
        }
        let (bytes, ovf) = elements.multipliedReportingOverflow(by: 4)
        guard !ovf, bytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("\(label) allocation exceeds device buffer limit.")
        }
        return bytes
    }

    func makeAlignedParamsBuffer<T: BitwiseCopyable>(_ items: [T], label: String) throws -> any MTLBuffer {
        let slotSize = 64
        precondition(MemoryLayout<T>.stride <= slotSize)
        let buf = try runtime.makeSharedBuffer(byteCount: max(slotSize, items.count * slotSize), label: label)
        let base = unsafe buf.contents()
        for (i, item) in items.enumerated() {
            withUnsafeBytes(of: item) { src in
                if let srcBase = src.baseAddress {
                    _ = unsafe memcpy(base.advanced(by: i * slotSize), srcBase, src.count)
                }
            }
        }
        return buf
    }
}
