import Darwin
import Foundation
import Metal

/// Native Metal 4 implementation of the Qwen3-TTS 12Hz Mimi speech decoder.
///
/// Reads ALL 271 decoder FP32 tensors (`~445 MB`) 100% zero-copy directly from `MAP_SHARED`
/// `speech_tokenizer/model.safetensors` (`+0 MB` `phys_footprint` overhead, `< 10 ms` load,
/// zero weight transpose, zero codebook copy) and runs RVQ -> PreConv -> 8-layer PreTransformer
/// -> 2x Upsample(ConvTranspose + ConvNeXt) -> 4-stage SnakeBeta/BigVGAN SEANet in ONE single
/// Metal 4 command buffer per step using strict IEEE FP32 `simdgroup_float8x8` tiles.
///
/// Supports both batch/chunked decode (`decode(...)`) and exact chunk-size-invariant stateful
/// streaming decode (`streamingStep(...)`, `snapshotStreamingState()`, `restoreStreamingState(_:)`).
public final class Metal4MimiDecoder {
    public struct Configuration: Sendable, Equatable {
        public let numQuantizers: Int
        public let codebookSize: Int
        public let codebookDim: Int
        public let quantizerOutDim: Int
        public let latentDim: Int
        public let hiddenSize: Int
        public let intermediateSize: Int
        public let numAttentionHeads: Int
        public let headDim: Int
        public let numTransformerLayers: Int
        public let rmsNormEps: Float
        public let ropeTheta: Float
        public let upsamplingRatios: [Int]
        public let decoderDim: Int
        public let upsampleRates: [Int]
        public let totalUpsample: Int
        public let slidingWindow: Int?
        public let maxPositionEmbeddings: Int
    }

    /// Value-type snapshot of streaming conv histories and transformer KV cache (A-26).
    public struct StreamingSnapshot: Sendable {
        public let transformerOffset: Int
        let kCacheData: [[Float]]
        let vCacheData: [[Float]]
        fileprivate let preConvHist: [Float]
        fileprivate let upsampleDWHists: [[Float]]
        fileprivate let initConvHist: [Float]
        fileprivate let blockUpsampleContexts: [[Float]]
        fileprivate let blockResConv1Hists: [[[Float]]]
        fileprivate let outConvHist: [Float]

        var convolutionHistoryForTesting: [[Float]] {
            var rows = [preConvHist] + upsampleDWHists + [initConvHist]
            for (index, block) in blockResConv1Hists.enumerated() {
                rows.append(blockUpsampleContexts[index])
                rows.append(contentsOf: block)
            }
            rows.append(outConvHist)
            return rows
        }

        func measure(_ sizes: inout CloneStorage) {
            for layer in kCacheData { sizes.add(layer) }
            for layer in vCacheData { sizes.add(layer) }
            sizes.add(preConvHist)
            for hist in upsampleDWHists { sizes.add(hist) }
            sizes.add(initConvHist)
            for hist in blockUpsampleContexts { sizes.add(hist) }
            for block in blockResConv1Hists {
                for unit in block { sizes.add(unit) }
            }
            sizes.add(outConvHist)
        }

        /// Float payload bytes, excluding spare capacity and array headers.
        public var estimatedByteCount: Int {
            var floatCount = preConvHist.count + initConvHist.count + outConvHist.count
            for layer in kCacheData { floatCount += layer.count }
            for layer in vCacheData { floatCount += layer.count }
            for hist in upsampleDWHists { floatCount += hist.count }
            for ctx in blockUpsampleContexts { floatCount += ctx.count }
            for block in blockResConv1Hists {
                for unit in block { floatCount += unit.count }
            }
            return floatCount * MemoryLayout<Float>.stride
        }
    }

    // Mirror structs matching MimiKernels.metal exactly.
    private struct MimiConv1dParams {
        var inLen: UInt32
        var outLen: UInt32
        var inChannels: UInt32
        var outChannels: UInt32
        var kernelSize: UInt32
        var stride: UInt32
        var dilation: UInt32
        var padLeft: UInt32
        var padMode: UInt32
        var flags: UInt32
        var histLen: UInt32
    }

    private struct MimiConvTranspose1dParams {
        var inLen: UInt32
        var outLen: UInt32
        var inChannels: UInt32
        var outChannels: UInt32
        var kernelSize: UInt32
        var stride: UInt32
        var dropLeft: UInt32
        var flags: UInt32
        var histLen: UInt32
    }

    private struct MimiDWConv1dParams {
        var inLen: UInt32
        var outLen: UInt32
        var channels: UInt32
        var kernelSize: UInt32
        var padLeft: UInt32
        var histLen: UInt32
    }

    private struct MimiLinearParams {
        var rows: UInt32
        var inFeatures: UInt32
        var outFeatures: UInt32
        var flags: UInt32
    }

    private struct MimiNormParams {
        var rows: UInt32
        var dim: UInt32
        var eps: Float
    }

    private struct MimiRoPEParams {
        var seqLen: UInt32
        var numHeads: UInt32
        var headDim: UInt32
        var posOffset: UInt32
        var ropeTheta: Float
        var traditional: UInt32
        var maxSeqLen: UInt32
    }

    private struct MimiSDPAParams {
        var seqLen: UInt32
        var numHeads: UInt32
        var headDim: UInt32
        var posOffset: UInt32
        var window: UInt32
        var scale: Float
        var kvRingCap: UInt32
    }

    private struct MimiRVQCodebookRef {
        var embSumAddr: UInt64
        var usageAddr: UInt64
    }

    private struct MimiRVQDecodeParams {
        var frames: UInt32
        var numQuantizers: UInt32
        var codebookDim: UInt32
        var codebookSize: UInt32
        var eps: Float
    }

    public enum WeightPrecision: Sendable, Equatable {
        /// Strict zero-copy FP32 weights directly from `speech_tokenizer/model.safetensors`.
        case fp32
        /// Purgable, iCloud-Backup-excluded derived on-disk `MAP_SHARED` FP16 cache for decoder
        /// matrix weights (pre-transposed `[K, outC, inC]`), keeping biases, norms, layer-scales,
        /// RVQ codebooks, `SnakeBeta`, depthwise conv, and `outputConv` strictly FP32.
        case derivedFP16Cache(directoryURL: URL)
    }

    private struct LinearWeights {
        let tensorName: String
        let biasTensorName: String?
        let weightAddr: UInt64
        let biasAddr: UInt64 // 0 when hasBias == false
        let inFeatures: Int
        let outFeatures: Int
        var hasBias: Bool { biasAddr != 0 }

        func rebinding(weightTo weightAddress: UInt64, biasTo biasAddress: UInt64) -> LinearWeights {
            LinearWeights(
                tensorName: tensorName,
                biasTensorName: biasTensorName,
                weightAddr: weightAddress,
                biasAddr: biasAddress,
                inFeatures: inFeatures,
                outFeatures: outFeatures
            )
        }
    }

    private struct ConvWeights {
        let tensorName: String
        let biasTensorName: String?
        let weightAddr: UInt64
        let biasAddr: UInt64
        let inChannels: Int
        let outChannels: Int
        let kernelSize: Int
        let stride: Int
        let dilation: Int
        var hasBias: Bool { biasAddr != 0 }

        func rebinding(weightTo weightAddress: UInt64, biasTo biasAddress: UInt64) -> ConvWeights {
            ConvWeights(
                tensorName: tensorName,
                biasTensorName: biasTensorName,
                weightAddr: weightAddress,
                biasAddr: biasAddress,
                inChannels: inChannels,
                outChannels: outChannels,
                kernelSize: kernelSize,
                stride: stride,
                dilation: dilation
            )
        }
    }

    private struct SnakeWeights {
        let tableByteOffset: Int
        let channels: Int
    }

    private struct TransformerLayerWeights {
        let inputNormAddr: UInt64
        let qProj: LinearWeights
        let kProj: LinearWeights
        let vProj: LinearWeights
        let oProj: LinearWeights
        let attnScaleAddr: UInt64
        let postNormAddr: UInt64
        let gateProj: LinearWeights
        let upProj: LinearWeights
        let downProj: LinearWeights
        let mlpScaleAddr: UInt64
    }

    private struct UpsampleStageWeights {
        let convT: ConvWeights
        let dwConv: ConvWeights
        let normWeightAddr: UInt64
        let normBiasAddr: UInt64
        let pwConv1: LinearWeights
        let pwConv2: LinearWeights
        let gammaAddr: UInt64
    }

    private struct ResUnitWeights {
        let act1: SnakeWeights
        let conv1: ConvWeights
        let act2: SnakeWeights
        let conv2: ConvWeights
    }

    private struct DecoderBlockWeights {
        let preSnake: SnakeWeights
        let upsample: ConvWeights
        let resUnits: [ResUnitWeights] // dilations 1, 3, 9
    }

    fileprivate final class StreamingState {
        var transformerOffset: Int = 0
        var kvCapacity: Int = 0
        var kCaches: [any MTLBuffer] = []
        var vCaches: [any MTLBuffer] = []
        var kvResidency: (any MTLResidencySet)?

        var preConvHist: [Float] = []
        var upsampleDWHists: [[Float]]
        var initConvHist: [Float] = []
        var blockUpsampleContexts: [[Float]]
        var blockResConv1Hists: [[[Float]]]
        var outConvHist: [Float] = []
        var committedHistory: CommittedHistory?

        init(upsampleCount: Int, blockCount: Int) {
            self.upsampleDWHists = Array(repeating: [], count: upsampleCount)
            self.blockUpsampleContexts = Array(repeating: [], count: blockCount)
            self.blockResConv1Hists = Array(repeating: Array(repeating: [], count: 3), count: blockCount)
        }
    }

    private final class StreamingScratchPool {
        let actBytes: Int
        let codesBytes: Int
        let rvqBytes: Int
        let deBytes: Int
        let fBytes: Int
        let histInBytes: Int
        let histOutBytes: Int
        let convParamBytes: Int
        let convTParamBytes: Int
        let dwParamBytes: Int
        let linParamBytes: Int
        let normParamBytes: Int
        let dimsParamBytes: Int
        let countParamBytes: Int

        let codesBuf: any MTLBuffer
        let rvqFirstBuf: any MTLBuffer
        let rvqRestBuf: any MTLBuffer
        let bufA: any MTLBuffer
        let bufB: any MTLBuffer
        let bufC: any MTLBuffer
        let bufD: any MTLBuffer
        let bufE: any MTLBuffer
        let bufF: any MTLBuffer
        let histInBuf: any MTLBuffer
        let histOutBuf: any MTLBuffer
        let rvqParamsBuf: any MTLBuffer
        let ropeParamsBuf: any MTLBuffer
        let sdpaParamsBuf: any MTLBuffer
        let convParamBuf: any MTLBuffer
        let convTParamBuf: any MTLBuffer
        let dwParamBuf: any MTLBuffer
        let linParamBuf: any MTLBuffer
        let normParamBuf: any MTLBuffer
        let dimsParamBuf: any MTLBuffer
        let countParamBuf: any MTLBuffer
        let allBuffers: [any MTLBuffer]
        let residencySet: any MTLResidencySet

        init(
            runtime: Metal4Runtime,
            actBytes: Int,
            codesBytes: Int,
            rvqBytes: Int,
            deBytes: Int,
            fBytes: Int,
            histInBytes: Int,
            histOutBytes: Int,
            convParamBytes: Int,
            convTParamBytes: Int,
            dwParamBytes: Int,
            linParamBytes: Int,
            normParamBytes: Int,
            dimsParamBytes: Int,
            countParamBytes: Int
        ) throws {
            self.actBytes = actBytes
            self.codesBytes = codesBytes
            self.rvqBytes = rvqBytes
            self.deBytes = deBytes
            self.fBytes = fBytes
            self.histInBytes = histInBytes
            self.histOutBytes = histOutBytes
            self.convParamBytes = convParamBytes
            self.convTParamBytes = convTParamBytes
            self.dwParamBytes = dwParamBytes
            self.linParamBytes = linParamBytes
            self.normParamBytes = normParamBytes
            self.dimsParamBytes = dimsParamBytes
            self.countParamBytes = countParamBytes

            self.codesBuf = try runtime.makeSharedBuffer(byteCount: max(16, codesBytes), label: "MimiDec.Pool.Codes")
            self.rvqFirstBuf = try runtime.makeSharedBuffer(byteCount: max(16, rvqBytes), label: "MimiDec.Pool.RVQ0")
            self.rvqRestBuf = try runtime.makeSharedBuffer(byteCount: max(16, rvqBytes), label: "MimiDec.Pool.RVQR")
            self.bufA = try runtime.makeSharedBuffer(byteCount: max(16, actBytes), label: "MimiDec.Pool.ActA")
            self.bufB = try runtime.makeSharedBuffer(byteCount: max(16, actBytes), label: "MimiDec.Pool.ActB")
            self.bufC = try runtime.makeSharedBuffer(byteCount: max(16, actBytes), label: "MimiDec.Pool.ActC")
            self.bufD = try runtime.makeSharedBuffer(byteCount: max(16, deBytes), label: "MimiDec.Pool.ActD")
            self.bufE = try runtime.makeSharedBuffer(byteCount: max(16, deBytes), label: "MimiDec.Pool.ActE")
            self.bufF = try runtime.makeSharedBuffer(byteCount: max(16, fBytes), label: "MimiDec.Pool.ActF")
            self.histInBuf = try runtime.makeSharedBuffer(byteCount: max(16, histInBytes), label: "MimiDec.Pool.HistIn")
            self.histOutBuf = try runtime.makeSharedBuffer(byteCount: max(16, histOutBytes), label: "MimiDec.Pool.HistOut")
            self.rvqParamsBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "MimiDec.Pool.RVQParams")
            self.ropeParamsBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "MimiDec.Pool.RoPEParams")
            self.sdpaParamsBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "MimiDec.Pool.SDPAParams")
            self.convParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, convParamBytes), label: "MimiDec.Pool.ConvP")
            self.convTParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, convTParamBytes), label: "MimiDec.Pool.ConvTP")
            self.dwParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, dwParamBytes), label: "MimiDec.Pool.DWP")
            self.linParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, linParamBytes), label: "MimiDec.Pool.LinP")
            self.normParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, normParamBytes), label: "MimiDec.Pool.NormP")
            self.dimsParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, dimsParamBytes), label: "MimiDec.Pool.DimsP")
            self.countParamBuf = try runtime.makeSharedBuffer(byteCount: max(64, countParamBytes), label: "MimiDec.Pool.CountP")
            self.allBuffers = [
                codesBuf, rvqFirstBuf, rvqRestBuf,
                bufA, bufB, bufC, bufD, bufE, bufF,
                histInBuf, histOutBuf,
                rvqParamsBuf, ropeParamsBuf, sdpaParamsBuf,
                convParamBuf, convTParamBuf, dwParamBuf, linParamBuf,
                normParamBuf, dimsParamBuf, countParamBuf,
            ]
            self.residencySet = try runtime.makeResidencySet(buffers: allBuffers, label: "Vocello.MimiDec.StreamingScratch")
        }

        func canFit(
            actBytes: Int,
            codesBytes: Int,
            rvqBytes: Int,
            deBytes: Int,
            fBytes: Int,
            histInBytes: Int,
            histOutBytes: Int,
            convParamBytes: Int,
            convTParamBytes: Int,
            dwParamBytes: Int,
            linParamBytes: Int,
            normParamBytes: Int,
            dimsParamBytes: Int,
            countParamBytes: Int
        ) -> Bool {
            self.actBytes >= actBytes &&
                self.codesBytes >= codesBytes &&
                self.rvqBytes >= rvqBytes &&
                self.deBytes >= deBytes &&
                self.fBytes >= fBytes &&
                self.histInBytes >= histInBytes &&
                self.histOutBytes >= histOutBytes &&
                self.convParamBytes >= convParamBytes &&
                self.convTParamBytes >= convTParamBytes &&
                self.dwParamBytes >= dwParamBytes &&
                self.linParamBytes >= linParamBytes &&
                self.normParamBytes >= normParamBytes &&
                self.dimsParamBytes >= dimsParamBytes &&
                self.countParamBytes >= countParamBytes
        }
    }

    fileprivate struct HistorySlot {
        let inOffsetBytes: Int
        let outOffsetBytes: Int
        let inFrames: Int
        let saveFrames: Int
        let channels: Int
    }

    /// One immutable source for the next chunk. A pending write always targets
    /// another buffer, even when an allocation grows or the pool is bypassed.
    fileprivate struct CommittedHistory {
        let buffer: any MTLBuffer
        let saved: [(slot: HistorySlot, actualSaved: Int)]

        var payloadBytes: Int {
            saved.reduce(0) { $0 + $1.actualSaved * $1.slot.channels * MemoryLayout<Float>.stride }
        }
    }

    fileprivate struct SubmittedForward {
        let ticket: Metal4Runtime.SubmissionTicket
        let finalWavBuf: any MTLBuffer
        let finalSamples: Int
        let histOutBuf: any MTLBuffer
        let savedHistFrames: [(slot: HistorySlot, actualSaved: Int)]
        let totalKVFrames: Int
        let state: StreamingState?
    }

    // Identity belongs to exactly one decoder and one streaming lifetime.
    // Handles keep this token alive without retaining the decoder.
    fileprivate final class StreamGeneration {}

    /// In-flight asynchronous Mimi streaming decode submitted on `Metal4Runtime`'s bounded
    /// 3-slot command ring so the next Talker frame can encode and overlap on the GPU.
    /// Callers MUST finalize via `finishStreamingStep(_:)` or release via
    /// `discardPendingStreamingStep(_:)` before submitting another Mimi forward pass.
    public final class PendingStreamingStep {
        fileprivate let generation: StreamGeneration
        fileprivate let submitted: SubmittedForward?
        fileprivate let state: StreamingState?
        fileprivate let isNewState: Bool
        fileprivate let didSubmitRingWrite: Bool
        fileprivate var isConsumed: Bool = false

        fileprivate init(
            generation: StreamGeneration,
            submitted: SubmittedForward?,
            state: StreamingState?,
            isNewState: Bool,
            didSubmitRingWrite: Bool
        ) {
            self.generation = generation
            self.submitted = submitted
            self.state = state
            self.isNewState = isNewState
            self.didSubmitRingWrite = didSubmitRingWrite
        }
    }

    #if os(iOS)
    private static let maxPooledStreamingFrames = 14
    #else
    private static let maxPooledStreamingFrames = 25
    #endif

    public let configuration: Configuration
    public let weightPrecision: WeightPrecision
    public private(set) var isHibernated: Bool = false

    private let runtime: Metal4Runtime
    /// Retained only in `.fp32` mode; nil when `.derivedFP16Cache` is active so the 682 MB
    /// `speech_tokenizer/model.safetensors` `MTLBuffer` can unmap immediately after init.
    private let mapped: MappedSafetensors?
    private let derivedFP16Cache: Metal4MimiDerivedWeightsCache?
    private var needsDeferredDerivedDontNeed: Bool = false
    internal var derivedFP16CacheFileURL: URL? { derivedFP16Cache?.cacheFileURL }
    internal var derivedFP16CacheHit: Bool { derivedFP16Cache?.wasCacheHit ?? false }
    internal var retainsSourceMapping: Bool { mapped != nil }
    private let rvqRefsBuf: any MTLBuffer
    private let snakeTableBuf: any MTLBuffer
    private let persistentBuffers: [any MTLBuffer]
    internal var residencyRetainedBuffers: [any MTLBuffer] { persistentBuffers }
    internal var residencyRetainedByteLength: Int { persistentBuffers.reduce(0) { $0 + $1.length } }
    private let residencySet: any MTLResidencySet
    /// Pre-coalesced page-aligned byte spans for `decoder.*` tensors only so `wake()` never
    /// prefetches unused Mimi `encoder.*` pages via `MADV_WILLNEED`.
    internal let wakePrefetchByteRanges: [Range<Int>]
    private var streamingScratchPool: StreamingScratchPool?
    var streamingScratchBytes: Int { streamingScratchPool?.allBuffers.reduce(0) { $0 + $1.length } ?? 0 }
    var scratchIdentityForTesting: ObjectIdentifier? { streamingScratchPool.map(ObjectIdentifier.init) }

    private let rvqFirstOutProj: LinearWeights
    private let rvqRestOutProj: LinearWeights
    private let preConv: ConvWeights
    private let tfInputProj: LinearWeights
    private let tfLayers: [TransformerLayerWeights]
    private let tfNormAddr: UInt64
    private let tfOutputProj: LinearWeights
    private let upsampleStages: [UpsampleStageWeights]
    private let initConv: ConvWeights
    private let decoderBlocks: [DecoderBlockWeights]
    private let outputSnake: SnakeWeights
    private let outputConv: ConvWeights

    private let rvqDecodePipe: any MTLComputePipelineState
    private let linearPipe: any MTLComputePipelineState
    private let linearNaxPipe: (any MTLComputePipelineState)?
    private let conv1dTiledPipe: any MTLComputePipelineState
    private let conv1dNaxPipe: (any MTLComputePipelineState)?
    private let conv1d1DPipe: any MTLComputePipelineState
    private let conv1dOutput96Pipe: any MTLComputePipelineState
    let outputTileSamples: Int
    private let tuneEightFrameSteps: Bool
    private let convT1dPipe: any MTLComputePipelineState
    private let convT1dNaxPipe: (any MTLComputePipelineState)?
    private let dwConvPipe: any MTLComputePipelineState
    private let snakePipe: any MTLComputePipelineState
    private let rmsNormPipe: any MTLComputePipelineState
    private let layerNormPipe: any MTLComputePipelineState
    private let scaleAddResPipe: any MTLComputePipelineState
    private let swigluPipe: any MTLComputePipelineState
    private let ropeKVWritePipe: any MTLComputePipelineState
    private let sdpaPipe: any MTLComputePipelineState

    private var streamState: StreamingState?
    private let keepsHistoryOnGPU: Bool
    var committedHistoryForTesting: ObjectIdentifier? {
        streamState?.committedHistory.map { ObjectIdentifier($0.buffer) }
    }
    var historyPlan: Metal4HistoryPlan?
    func observeHistory(_ stage: String) {
        historyPlan?.observe?(stage, streamState?.transformerOffset ?? 0, allocatedStreamingKVCapacity)
    }
    var allocatedStreamingKVCapacity: Int { streamState?.kvCapacity ?? 0 }
    var kvResidencyForTesting: (any MTLResidencySet)? { streamState?.kvResidency }
    var kvBuffersForTesting: [any MTLBuffer] {
        guard let streamState else { return [] }
        return streamState.kCaches + streamState.vCaches
    }
    private var lastSubmittedEvent: UInt64 = 0
    private var streamGeneration = StreamGeneration()
    private var activePendingStep: PendingStreamingStep?

    public convenience init(
        weightsURL: URL,
        runtime: Metal4Runtime,
        slidingWindow: Int? = nil,
        rmsNormEps: Float = 1e-5,
        ropeTheta: Float = 10_000.0,
        weightPrecision: WeightPrecision = .fp32
    ) throws {
        let source: any SafetensorsSource
        switch weightPrecision {
        case .fp32:
            source = try MappedSafetensors(url: weightsURL, device: runtime.device)
        case .derivedFP16Cache:
            source = try SafetensorsFile(url: weightsURL)
        }
        try self.init(
            source: source,
            runtime: runtime,
            slidingWindow: slidingWindow,
            rmsNormEps: rmsNormEps,
            ropeTheta: ropeTheta,
            weightPrecision: weightPrecision
        )
    }

    public convenience init(
        mapped: MappedSafetensors,
        runtime: Metal4Runtime,
        slidingWindow: Int? = nil,
        rmsNormEps: Float = 1e-5,
        ropeTheta: Float = 10_000.0,
        weightPrecision: WeightPrecision = .fp32
    ) throws {
        try self.init(
            source: mapped, runtime: runtime, slidingWindow: slidingWindow,
            rmsNormEps: rmsNormEps, ropeTheta: ropeTheta, weightPrecision: weightPrecision
        )
    }

    // The internal initializer also lets the package tests compare these
    // choices with exactly the same weights, codes and stream boundaries.
    enum Routing {
        case original, compactOutput, automatic
    }

    init(
        source mapped: any SafetensorsSource,
        runtime: Metal4Runtime,
        slidingWindow: Int? = nil,
        rmsNormEps: Float = 1e-5,
        ropeTheta: Float = 10_000.0,
        weightPrecision: WeightPrecision = .fp32,
        routing: Routing = .automatic,
        keepsHistoryOnGPU: Bool = true
    ) throws {
        guard rmsNormEps > 0 && rmsNormEps.isFinite else {
            throw Metal4Error.invalidInput("Mimi decoder rmsNormEps must be finite and > 0.")
        }
        guard ropeTheta > 0 && ropeTheta.isFinite else {
            throw Metal4Error.invalidInput("Mimi decoder ropeTheta must be finite and > 0.")
        }
        if let slidingWindow, slidingWindow > Int(UInt32.max) {
            throw Metal4Error.invalidInput("Mimi decoder slidingWindow \(slidingWindow) exceeds UInt32.max.")
        }
        guard runtime.maxArgumentBuffers >= 8 else {
            throw Metal4Error.invalidInput("Metal4Runtime requires maxArgumentBuffers >= 8 for Mimi decoder.")
        }
        self.runtime = runtime
        self.weightPrecision = weightPrecision
        self.keepsHistoryOnGPU = keepsHistoryOnGPU

        let useFP16Weights: Bool
        if case .derivedFP16Cache = weightPrecision {
            useFP16Weights = true
        } else {
            useFP16Weights = false
        }

        self.rvqDecodePipe = try runtime.pipeline(named: "vocello_mimi_rvq_decode_f32")
        self.linearPipe = try runtime.pipeline(
            named: useFP16Weights ? "vocello_mimi_linear_tiled_f32_w16" : "vocello_mimi_linear_tiled_f32"
        )
        self.linearNaxPipe = runtime.capabilities.supportsApple10
            ? try runtime.pipeline(named: useFP16Weights ? "vocello_mimi_linear_nax_f32_w16" : "vocello_mimi_linear_nax_f32")
            : nil
        self.conv1dTiledPipe = try runtime.pipeline(
            named: useFP16Weights ? "vocello_mimi_conv1d_tiled_f32_w16" : "vocello_mimi_conv1d_tiled_f32"
        )
        self.conv1dNaxPipe = runtime.capabilities.supportsApple10
            ? try runtime.pipeline(named: useFP16Weights ? "vocello_mimi_conv1d_nax_f32_w16" : "vocello_mimi_conv1d_nax_f32")
            : nil
        self.conv1d1DPipe = try runtime.pipeline(named: "vocello_mimi_conv1d_1d_f32")
        let canCompact = useFP16Weights && runtime.capabilities.supportsApple10 && routing != .original
        if canCompact, let pipe = try Metal4Runtime.optionalPipelines({
            try runtime.pipeline(named: "vocello_mimi_output_conv_96to1_f32_32")
        }) {
            self.conv1dOutput96Pipe = pipe
            self.outputTileSamples = 32
            self.tuneEightFrameSteps = routing == .automatic
        } else {
            self.conv1dOutput96Pipe = try runtime.pipeline(named: "vocello_mimi_output_conv_96to1_f32")
            self.outputTileSamples = 64
            self.tuneEightFrameSteps = false
        }
        self.convT1dPipe = try runtime.pipeline(
            named: useFP16Weights ? "vocello_mimi_conv_transpose1d_tiled_f32_w16" : "vocello_mimi_conv_transpose1d_tiled_f32"
        )
        self.convT1dNaxPipe = runtime.capabilities.supportsApple10
            ? try runtime.pipeline(named: useFP16Weights ? "vocello_mimi_conv_transpose1d_nax_f32_w16" : "vocello_mimi_conv_transpose1d_nax_f32")
            : nil
        self.dwConvPipe = try runtime.pipeline(named: "vocello_mimi_dwconv1d_f32")
        self.snakePipe = try runtime.pipeline(named: "vocello_mimi_snake_beta_f32")
        self.rmsNormPipe = try runtime.pipeline(named: "vocello_mimi_rmsnorm_f32")
        self.layerNormPipe = try runtime.pipeline(named: "vocello_mimi_layernorm_f32")
        self.scaleAddResPipe = try runtime.pipeline(named: "vocello_mimi_scale_add_residual_f32")
        self.swigluPipe = try runtime.pipeline(named: "vocello_mimi_swiglu_mul_f32")
        self.ropeKVWritePipe = try runtime.pipeline(named: "vocello_mimi_rope_and_kv_write_f32")
        self.sdpaPipe = try runtime.pipeline(named: "vocello_mimi_sdpa_f32")

        // In the derived path descriptors have names, shapes and offsets only.
        // Every GPU address is resolved against the verified cache before first use.
        let baseAddr = useFP16Weights ? nil : (mapped as? MappedSafetensors)?.buffer.gpuAddress
        guard useFP16Weights || baseAddr != nil else {
            throw Metal4Error.invalidInput("FP32 decoding requires GPU-mapped weights.")
        }
        var derivedSpecs: [Metal4MimiDerivedWeightsCache.TensorSpec] = []
        var registeredRawF32Names = Set<String>()

        struct RawF32Ref {
            let name: String
            let addr: UInt64
        }

        func requireF32View(_ name: String) throws -> (view: SafetensorsTensorView, addr: UInt64) {
            let v = try mapped.tensor(name)
            guard v.dtype == .f32 else {
                throw Metal4Error.invalidInput("Mimi decoder tensor \(name) must be F32 (got \(v.dtype.rawValue)).")
            }
            guard (v.byteOffset & 3) == 0 else {
                throw Metal4Error.invalidInput("Mimi decoder tensor \(name) offset \(v.byteOffset) is not 4-byte aligned.")
            }
            return (v, baseAddr.map { $0 + UInt64(v.byteOffset) } ?? 0)
        }

        func registerRawF32(_ name: String, view: SafetensorsTensorView, addr: UInt64) -> RawF32Ref {
            if useFP16Weights && registeredRawF32Names.insert(name).inserted {
                let elemCount = view.byteLength / MemoryLayout<Float>.stride
                derivedSpecs.append(.init(name: name, kind: .rawF32, dim0: elemCount, dim1: 1, dim2: 1, sourceView: view))
            }
            return RawF32Ref(name: name, addr: addr)
        }

        func requireF32(_ name: String) throws -> (addr: UInt64, shape: [Int]) {
            let (v, addr) = try requireF32View(name)
            return (addr, v.shape)
        }

        func load1D(_ name: String, expected: Int) throws -> RawF32Ref {
            let (v, addr) = try requireF32View(name)
            guard v.shape == [expected] else {
                throw Metal4Error.shapeMismatch("\(name): expected [\(expected)], got \(v.shape)")
            }
            return registerRawF32(name, view: v, addr: addr)
        }

        func loadLinear(_ prefix: String, inF: Int, outF: Int, hasBias: Bool) throws -> LinearWeights {
            let wName = "\(prefix).weight"
            let (view, wAddr) = try requireF32View(wName)
            // Accept both 2D [outF, inF] and 1x1 conv 3D [outF, inF, 1].
            guard view.shape == [outF, inF] || view.shape == [outF, inF, 1] else {
                throw Metal4Error.shapeMismatch("\(wName): expected [\(outF), \(inF)], got \(view.shape)")
            }
            if useFP16Weights {
                derivedSpecs.append(.init(name: wName, kind: .linear, dim0: outF, dim1: inF, dim2: 1, sourceView: view))
            }
            let biasRef: RawF32Ref? = hasBias ? try load1D("\(prefix).bias", expected: outF) : nil
            return LinearWeights(
                tensorName: wName,
                biasTensorName: biasRef?.name,
                weightAddr: wAddr,
                biasAddr: biasRef?.addr ?? 0,
                inFeatures: inF,
                outFeatures: outF
            )
        }

        func loadConv(_ prefix: String, inC: Int, outC: Int, k: Int, stride: Int = 1, dilation: Int = 1, hasBias: Bool = true) throws -> ConvWeights {
            let wName = "\(prefix).weight"
            let (view, wAddr) = try requireF32View(wName)
            guard view.shape == [outC, inC, k] else {
                throw Metal4Error.shapeMismatch("\(wName): expected [\(outC), \(inC), \(k)], got \(view.shape)")
            }
            // Only tiled/NAX convs (`inC >= 16 && outC >= 16`) use FP16 weights;
            // `outputConv` (`outC == 1`) and narrow 1D fallback convs stay strictly FP32
            // (stored verbatim in the self-contained derived cache when enabled).
            if useFP16Weights {
                if inC >= 16 && outC >= 16 {
                    derivedSpecs.append(.init(name: wName, kind: .conv1d, dim0: outC, dim1: inC, dim2: k, sourceView: view))
                } else {
                    _ = registerRawF32(wName, view: view, addr: wAddr)
                }
            }
            let biasRef: RawF32Ref? = hasBias ? try load1D("\(prefix).bias", expected: outC) : nil
            return ConvWeights(
                tensorName: wName,
                biasTensorName: biasRef?.name,
                weightAddr: wAddr,
                biasAddr: biasRef?.addr ?? 0,
                inChannels: inC,
                outChannels: outC,
                kernelSize: k,
                stride: stride,
                dilation: dilation
            )
        }

        func loadConvT(_ prefix: String, inC: Int, outC: Int, k: Int, stride: Int, hasBias: Bool = true) throws -> ConvWeights {
            let wName = "\(prefix).weight"
            let (view, wAddr) = try requireF32View(wName)
            guard view.shape == [inC, outC, k] else {
                throw Metal4Error.shapeMismatch("\(wName): expected [\(inC), \(outC), \(k)], got \(view.shape)")
            }
            if useFP16Weights {
                derivedSpecs.append(.init(name: wName, kind: .convTranspose1d, dim0: outC, dim1: inC, dim2: k, sourceView: view))
            }
            let biasRef: RawF32Ref? = hasBias ? try load1D("\(prefix).bias", expected: outC) : nil
            return ConvWeights(
                tensorName: wName,
                biasTensorName: biasRef?.name,
                weightAddr: wAddr,
                biasAddr: biasRef?.addr ?? 0,
                inChannels: inC,
                outChannels: outC,
                kernelSize: k,
                stride: stride,
                dilation: 1
            )
        }

        var snakeTableEntries: [SIMD2<Float>] = []

        func loadSnake(_ prefix: String, channels: Int) throws -> SnakeWeights {
            let alphaView = try mapped.tensor("\(prefix).alpha")
            let betaView = try mapped.tensor("\(prefix).beta")
            guard alphaView.dtype == .f32, betaView.dtype == .f32 else {
                throw Metal4Error.invalidInput("Mimi SnakeBeta \(prefix) alpha/beta must be F32.")
            }
            guard (alphaView.byteOffset & 3) == 0, (betaView.byteOffset & 3) == 0 else {
                throw Metal4Error.invalidInput("Mimi SnakeBeta \(prefix) alpha/beta must be 4-byte aligned.")
            }
            guard alphaView.shape == [channels], betaView.shape == [channels] else {
                throw Metal4Error.shapeMismatch("\(prefix): expected [\(channels)], got alpha=\(alphaView.shape) beta=\(betaView.shape)")
            }
            let offsetBytes = snakeTableEntries.count * MemoryLayout<SIMD2<Float>>.stride
            let alpha = try mapped.readBytes(at: alphaView.byteOffset, count: alphaView.byteLength)
            let beta = try mapped.readBytes(at: betaView.byteOffset, count: betaView.byteLength)
            snakeTableEntries.reserveCapacity(snakeTableEntries.count + channels)
            unsafe alpha.withUnsafeBytes { aBytes in
                unsafe beta.withUnsafeBytes { bBytes in
                    for c in 0 ..< channels {
                        let offset = c * MemoryLayout<Float>.stride
                        let aValue = unsafe aBytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        let bValue = unsafe bBytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        let a = Float(exp(Double(aValue)))
                        let invB = Float(1.0 / (exp(Double(bValue)) + 1e-9))
                        snakeTableEntries.append(SIMD2<Float>(a, invB))
                    }
                }
            }
            return SnakeWeights(tableByteOffset: offsetBytes, channels: channels)
        }

        // Discover exact dimensions from shipping weights.
        let (_, firstEmbShape) = try requireF32("decoder.quantizer.rvq_first.vq.layers.0._codebook.embedding_sum")
        guard firstEmbShape.count == 2, firstEmbShape[0] > 0, firstEmbShape[1] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid RVQ codebook shape \(firstEmbShape)")
        }
        let codebookSize = firstEmbShape[0] // 2048
        let codebookDim = firstEmbShape[1]  // 256

        var restQuantizerCount = 0
        while mapped.tensors["decoder.quantizer.rvq_rest.vq.layers.\(restQuantizerCount)._codebook.embedding_sum"] != nil {
            restQuantizerCount += 1
        }
        let numQuantizers = 1 + restQuantizerCount // 16

        let (_, firstProjShape) = try requireF32("decoder.quantizer.rvq_first.output_proj.weight")
        guard firstProjShape.count == 3, firstProjShape[0] > 0, firstProjShape[1] == codebookDim, firstProjShape[2] == 1 else {
            throw Metal4Error.shapeMismatch("Invalid rvq_first.output_proj shape \(firstProjShape)")
        }
        let quantizerOutDim = firstProjShape[0] // 512

        let (_, preConvShape) = try requireF32("decoder.pre_conv.conv.weight")
        guard preConvShape.count == 3, preConvShape[0] > 0, preConvShape[1] == quantizerOutDim, preConvShape[2] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid decoder.pre_conv.conv.weight shape \(preConvShape)")
        }
        let latentDim = preConvShape[0] // 1024
        let preConvK = preConvShape[2]  // 3

        let (_, tfInShape) = try requireF32("decoder.pre_transformer.input_proj.weight")
        guard tfInShape.count == 2, tfInShape[0] > 0, tfInShape[1] == latentDim else {
            throw Metal4Error.shapeMismatch("Invalid pre_transformer.input_proj shape \(tfInShape)")
        }
        let hiddenSize = tfInShape[0] // 512

        let (_, qProjShape) = try requireF32("decoder.pre_transformer.layers.0.self_attn.q_proj.weight")
        let (_, gateShape) = try requireF32("decoder.pre_transformer.layers.0.mlp.gate_proj.weight")
        guard qProjShape.count == 2, qProjShape[0] > 0, qProjShape[1] == hiddenSize,
              gateShape.count == 2, gateShape[0] > 0, gateShape[1] == hiddenSize else {
            throw Metal4Error.shapeMismatch("Invalid pre_transformer layer 0 shapes")
        }
        let qkvOutDim = qProjShape[0]        // 1024
        let headDim = qkvOutDim >= 64 ? 64 : qkvOutDim
        guard headDim >= 2, headDim <= 64, (headDim & 1) == 0, qkvOutDim % headDim == 0 else {
            throw Metal4Error.shapeMismatch("qkvOutDim \(qkvOutDim) incompatible with headDim \(headDim)")
        }
        let numHeads = qkvOutDim / headDim   // 16
        let intermediateSize = gateShape[0]  // 1024

        var numTfLayers = 0
        while mapped.tensors["decoder.pre_transformer.layers.\(numTfLayers).input_layernorm.weight"] != nil {
            numTfLayers += 1
        }
        guard numTfLayers > 0 else {
            throw Metal4Error.missingTensor("decoder.pre_transformer.layers.0.input_layernorm.weight")
        }

        // RVQ codebook pointer table [numQuantizers] (tiny constant buffer: 16 * 16 = 256 bytes!).
        var rvqRefsRaw: [(emb: RawF32Ref, usage: RawF32Ref)] = []
        rvqRefsRaw.reserveCapacity(numQuantizers)
        let fEmbName = "decoder.quantizer.rvq_first.vq.layers.0._codebook.embedding_sum"
        let (fEmbView, fEmb) = try requireF32View(fEmbName)
        let fEmbRef = registerRawF32(fEmbName, view: fEmbView, addr: fEmb)
        let fUseRef = try load1D("decoder.quantizer.rvq_first.vq.layers.0._codebook.cluster_usage", expected: codebookSize)
        rvqRefsRaw.append((emb: fEmbRef, usage: fUseRef))
        for q in 0 ..< restQuantizerCount {
            let eName = "decoder.quantizer.rvq_rest.vq.layers.\(q)._codebook.embedding_sum"
            let (eView, eAddr) = try requireF32View(eName)
            guard eView.shape == [codebookSize, codebookDim] else {
                throw Metal4Error.shapeMismatch("rvq_rest layer \(q) embedding_sum shape \(eView.shape)")
            }
            let eRef = registerRawF32(eName, view: eView, addr: eAddr)
            let uRef = try load1D("decoder.quantizer.rvq_rest.vq.layers.\(q)._codebook.cluster_usage", expected: codebookSize)
            rvqRefsRaw.append((emb: eRef, usage: uRef))
        }
        let rvqFirstOutProjRaw = try loadLinear("decoder.quantizer.rvq_first.output_proj", inF: codebookDim, outF: quantizerOutDim, hasBias: false)
        let rvqRestOutProjRaw = try loadLinear("decoder.quantizer.rvq_rest.output_proj", inF: codebookDim, outF: quantizerOutDim, hasBias: false)

        let preConvRaw = try loadConv("decoder.pre_conv.conv", inC: quantizerOutDim, outC: latentDim, k: preConvK)
        let tfInputProjRaw = try loadLinear("decoder.pre_transformer.input_proj", inF: latentDim, outF: hiddenSize, hasBias: true)

        struct RawTransformerLayerWeights {
            let inputNorm: RawF32Ref
            let qProj: LinearWeights
            let kProj: LinearWeights
            let vProj: LinearWeights
            let oProj: LinearWeights
            let attnScale: RawF32Ref
            let postNorm: RawF32Ref
            let gateProj: LinearWeights
            let upProj: LinearWeights
            let downProj: LinearWeights
            let mlpScale: RawF32Ref
        }
        var layersRaw: [RawTransformerLayerWeights] = []
        layersRaw.reserveCapacity(numTfLayers)
        for i in 0 ..< numTfLayers {
            let p = "decoder.pre_transformer.layers.\(i)"
            layersRaw.append(RawTransformerLayerWeights(
                inputNorm: try load1D("\(p).input_layernorm.weight", expected: hiddenSize),
                qProj: try loadLinear("\(p).self_attn.q_proj", inF: hiddenSize, outF: qkvOutDim, hasBias: false),
                kProj: try loadLinear("\(p).self_attn.k_proj", inF: hiddenSize, outF: qkvOutDim, hasBias: false),
                vProj: try loadLinear("\(p).self_attn.v_proj", inF: hiddenSize, outF: qkvOutDim, hasBias: false),
                oProj: try loadLinear("\(p).self_attn.o_proj", inF: qkvOutDim, outF: hiddenSize, hasBias: false),
                attnScale: try load1D("\(p).self_attn_layer_scale.scale", expected: hiddenSize),
                postNorm: try load1D("\(p).post_attention_layernorm.weight", expected: hiddenSize),
                gateProj: try loadLinear("\(p).mlp.gate_proj", inF: hiddenSize, outF: intermediateSize, hasBias: false),
                upProj: try loadLinear("\(p).mlp.up_proj", inF: hiddenSize, outF: intermediateSize, hasBias: false),
                downProj: try loadLinear("\(p).mlp.down_proj", inF: intermediateSize, outF: hiddenSize, hasBias: false),
                mlpScale: try load1D("\(p).mlp_layer_scale.scale", expected: hiddenSize)
            ))
        }
        let tfNormRef = try load1D("decoder.pre_transformer.norm.weight", expected: hiddenSize)
        let tfOutputProjRaw = try loadLinear("decoder.pre_transformer.output_proj", inF: hiddenSize, outF: latentDim, hasBias: true)

        // Upsample stages (ConvTranspose + ConvNeXt)
        struct RawUpsampleStageWeights {
            let convT: ConvWeights
            let dwConv: ConvWeights
            let normWeight: RawF32Ref
            let normBias: RawF32Ref
            let pwConv1: LinearWeights
            let pwConv2: LinearWeights
            let gamma: RawF32Ref
        }
        var upRatios: [Int] = []
        var upStagesRaw: [RawUpsampleStageWeights] = []
        var upIdx = 0
        while mapped.tensors["decoder.upsample.\(upIdx).0.conv.weight"] != nil {
            let (_, ctShape) = try requireF32("decoder.upsample.\(upIdx).0.conv.weight")
            guard ctShape.count == 3, ctShape[0] == latentDim, ctShape[1] == latentDim, ctShape[2] > 0 else {
                throw Metal4Error.shapeMismatch("Invalid upsample.\(upIdx).0.conv.weight shape \(ctShape)")
            }
            let factor = ctShape[2]
            upRatios.append(factor)
            let dwName = "decoder.upsample.\(upIdx).1.dwconv.conv.weight"
            let (dwView, dwAddr) = try requireF32View(dwName)
            guard dwView.shape.count == 3, dwView.shape[0] == latentDim, dwView.shape[1] == 1, dwView.shape[2] > 0 else {
                throw Metal4Error.shapeMismatch("Invalid upsample.\(upIdx).1.dwconv shape \(dwView.shape)")
            }
            _ = registerRawF32(dwName, view: dwView, addr: dwAddr)
            let dwBiasRef = try load1D("decoder.upsample.\(upIdx).1.dwconv.conv.bias", expected: latentDim)
            let (_, pw1Shape) = try requireF32("decoder.upsample.\(upIdx).1.pwconv1.weight")
            guard pw1Shape.count == 2, pw1Shape[0] > 0, pw1Shape[1] == latentDim else {
                throw Metal4Error.shapeMismatch("Invalid upsample.\(upIdx).1.pwconv1 shape \(pw1Shape)")
            }
            let pwHidden = pw1Shape[0]
            upStagesRaw.append(RawUpsampleStageWeights(
                convT: try loadConvT("decoder.upsample.\(upIdx).0.conv", inC: latentDim, outC: latentDim, k: factor, stride: factor),
                dwConv: ConvWeights(
                    tensorName: dwName,
                    biasTensorName: dwBiasRef.name,
                    weightAddr: dwAddr,
                    biasAddr: dwBiasRef.addr,
                    inChannels: latentDim,
                    outChannels: latentDim,
                    kernelSize: dwView.shape[2],
                    stride: 1,
                    dilation: 1
                ),
                normWeight: try load1D("decoder.upsample.\(upIdx).1.norm.weight", expected: latentDim),
                normBias: try load1D("decoder.upsample.\(upIdx).1.norm.bias", expected: latentDim),
                pwConv1: try loadLinear("decoder.upsample.\(upIdx).1.pwconv1", inF: latentDim, outF: pwHidden, hasBias: true),
                pwConv2: try loadLinear("decoder.upsample.\(upIdx).1.pwconv2", inF: pwHidden, outF: latentDim, hasBias: true),
                gamma: try load1D("decoder.upsample.\(upIdx).1.gamma", expected: latentDim)
            ))
            upIdx += 1
        }

        // BigVGAN / SEANet decoder stack
        let (_, initShape) = try requireF32("decoder.decoder.0.conv.weight")
        guard initShape.count == 3, initShape[0] > 0, initShape[1] == latentDim, initShape[2] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid decoder.decoder.0.conv.weight shape \(initShape)")
        }
        let decoderDim = initShape[0] // 1536
        let initConvRaw = try loadConv("decoder.decoder.0.conv", inC: latentDim, outC: decoderDim, k: initShape[2])

        var decRates: [Int] = []
        var decBlocksRaw: [DecoderBlockWeights] = []
        var curDim = decoderDim
        var bIdx = 1
        while mapped.tensors["decoder.decoder.\(bIdx).block.1.conv.weight"] != nil {
            guard curDim >= 2, (curDim & 1) == 0 else {
                throw Metal4Error.shapeMismatch("Invalid decoder block \(bIdx) input channel count \(curDim)")
            }
            let nextDim = curDim / 2
            let (_, upShape) = try requireF32("decoder.decoder.\(bIdx).block.1.conv.weight")
            guard upShape.count == 3, upShape[0] == curDim, upShape[1] == nextDim, upShape[2] >= 2, (upShape[2] & 1) == 0 else {
                throw Metal4Error.shapeMismatch("Invalid decoder.decoder.\(bIdx).block.1 shape \(upShape)")
            }
            let rate = upShape[2] / 2
            decRates.append(rate)
            let preSnake = try loadSnake("decoder.decoder.\(bIdx).block.0", channels: curDim)
            let upConv = try loadConvT("decoder.decoder.\(bIdx).block.1.conv", inC: curDim, outC: nextDim, k: upShape[2], stride: rate)
            let dilations = [1, 3, 9]
            var units: [ResUnitWeights] = []
            for (uIdx, dil) in dilations.enumerated() {
                let uPrefix = "decoder.decoder.\(bIdx).block.\(2 + uIdx)"
                units.append(ResUnitWeights(
                    act1: try loadSnake("\(uPrefix).act1", channels: nextDim),
                    conv1: try loadConv("\(uPrefix).conv1.conv", inC: nextDim, outC: nextDim, k: 7, dilation: dil),
                    act2: try loadSnake("\(uPrefix).act2", channels: nextDim),
                    conv2: try loadConv("\(uPrefix).conv2.conv", inC: nextDim, outC: nextDim, k: 1, dilation: 1)
                ))
            }
            decBlocksRaw.append(DecoderBlockWeights(preSnake: preSnake, upsample: upConv, resUnits: units))
            curDim = nextDim
            bIdx += 1
        }
        self.outputSnake = try loadSnake("decoder.decoder.\(bIdx)", channels: curDim)
        let (_, outConvShape) = try requireF32("decoder.decoder.\(bIdx + 1).conv.weight")
        guard outConvShape.count == 3, outConvShape[0] == 1, outConvShape[1] == curDim, outConvShape[2] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid decoder output conv shape \(outConvShape)")
        }
        let outputConvRaw = try loadConv("decoder.decoder.\(bIdx + 1).conv", inC: curDim, outC: 1, k: outConvShape[2])

        // Build or open self-contained derived on-disk MAP_SHARED weight cache when requested,
        // rebinding EVERY decoder GPU address (FP16 matrices + verbatim FP32 aux tensors) into
        // `derivedCache.buffer`. The source file does not need a separate GPU mapping.
        let derivedCache: Metal4MimiDerivedWeightsCache?
        if case .derivedFP16Cache(let cacheDir) = weightPrecision {
            derivedCache = try Metal4MimiDerivedWeightsCache.openOrBuild(
                mapped: mapped,
                specs: derivedSpecs,
                directoryURL: cacheDir,
                device: runtime.device
            )
        } else {
            derivedCache = nil
        }
        self.derivedFP16Cache = derivedCache

        func rebindRawF32(_ ref: RawF32Ref) throws -> UInt64 {
            guard let cache = derivedCache else { return ref.addr }
            guard let off = cache.offsetsByName[ref.name] else {
                throw Metal4Error.resourceCreationFailed("Mimi derived cache missing FP32 tensor \(ref.name).")
            }
            return cache.buffer.gpuAddress + UInt64(off)
        }
        func rebindBias(name: String?, addr: UInt64) throws -> UInt64 {
            guard let cache = derivedCache, let name else { return addr }
            guard let off = cache.offsetsByName[name] else {
                throw Metal4Error.resourceCreationFailed("Mimi derived cache missing bias tensor \(name).")
            }
            return cache.buffer.gpuAddress + UInt64(off)
        }
        func rebindLinear(_ w: LinearWeights) throws -> LinearWeights {
            guard let cache = derivedCache else { return w }
            guard let off = cache.offsetsByName[w.tensorName] else {
                throw Metal4Error.resourceCreationFailed("Mimi derived cache missing linear tensor \(w.tensorName).")
            }
            return w.rebinding(
                weightTo: cache.buffer.gpuAddress + UInt64(off),
                biasTo: try rebindBias(name: w.biasTensorName, addr: w.biasAddr)
            )
        }
        func rebindConv(_ w: ConvWeights) throws -> ConvWeights {
            guard let cache = derivedCache else { return w }
            guard let off = cache.offsetsByName[w.tensorName] else {
                throw Metal4Error.resourceCreationFailed("Mimi derived cache missing conv tensor \(w.tensorName).")
            }
            return w.rebinding(
                weightTo: cache.buffer.gpuAddress + UInt64(off),
                biasTo: try rebindBias(name: w.biasTensorName, addr: w.biasAddr)
            )
        }

        let rvqRefs: [MimiRVQCodebookRef] = try rvqRefsRaw.map { ref in
            MimiRVQCodebookRef(
                embSumAddr: try rebindRawF32(ref.emb),
                usageAddr: try rebindRawF32(ref.usage)
            )
        }
        self.rvqRefsBuf = try runtime.makeSharedBuffer(copying: rvqRefs, label: "Vocello.MimiDec.RVQRefs")

        self.rvqFirstOutProj = try rebindLinear(rvqFirstOutProjRaw)
        self.rvqRestOutProj = try rebindLinear(rvqRestOutProjRaw)
        self.preConv = try rebindConv(preConvRaw)
        self.tfInputProj = try rebindLinear(tfInputProjRaw)
        self.tfLayers = try layersRaw.map { l in
            TransformerLayerWeights(
                inputNormAddr: try rebindRawF32(l.inputNorm),
                qProj: try rebindLinear(l.qProj),
                kProj: try rebindLinear(l.kProj),
                vProj: try rebindLinear(l.vProj),
                oProj: try rebindLinear(l.oProj),
                attnScaleAddr: try rebindRawF32(l.attnScale),
                postNormAddr: try rebindRawF32(l.postNorm),
                gateProj: try rebindLinear(l.gateProj),
                upProj: try rebindLinear(l.upProj),
                downProj: try rebindLinear(l.downProj),
                mlpScaleAddr: try rebindRawF32(l.mlpScale)
            )
        }
        self.tfNormAddr = try rebindRawF32(tfNormRef)
        self.tfOutputProj = try rebindLinear(tfOutputProjRaw)
        self.upsampleStages = try upStagesRaw.map { st in
            UpsampleStageWeights(
                convT: try rebindConv(st.convT),
                dwConv: try rebindConv(st.dwConv),
                normWeightAddr: try rebindRawF32(st.normWeight),
                normBiasAddr: try rebindRawF32(st.normBias),
                pwConv1: try rebindLinear(st.pwConv1),
                pwConv2: try rebindLinear(st.pwConv2),
                gammaAddr: try rebindRawF32(st.gamma)
            )
        }
        self.initConv = try rebindConv(initConvRaw)
        self.decoderBlocks = try decBlocksRaw.map { blk in
            DecoderBlockWeights(
                preSnake: blk.preSnake,
                upsample: try rebindConv(blk.upsample),
                resUnits: try blk.resUnits.map { u in
                    ResUnitWeights(
                        act1: u.act1,
                        conv1: try rebindConv(u.conv1),
                        act2: u.act2,
                        conv2: try rebindConv(u.conv2)
                    )
                }
            )
        }
        self.outputConv = try rebindConv(outputConvRaw)

        var totalUpsample = 1
        for r in upRatios + decRates {
            let (prod, ovf) = totalUpsample.multipliedReportingOverflow(by: r)
            guard !ovf, prod > 0 else {
                throw Metal4Error.shapeMismatch("Mimi decoder upsample factor product overflowed.")
            }
            totalUpsample = prod
        }
        self.configuration = Configuration(
            numQuantizers: numQuantizers,
            codebookSize: codebookSize,
            codebookDim: codebookDim,
            quantizerOutDim: quantizerOutDim,
            latentDim: latentDim,
            hiddenSize: hiddenSize,
            intermediateSize: intermediateSize,
            numAttentionHeads: numHeads,
            headDim: headDim,
            numTransformerLayers: numTfLayers,
            rmsNormEps: rmsNormEps,
            ropeTheta: ropeTheta,
            upsamplingRatios: upRatios,
            decoderDim: decoderDim,
            upsampleRates: decRates,
            totalUpsample: totalUpsample,
            slidingWindow: slidingWindow.flatMap { $0 >= 1 ? $0 : nil },
            maxPositionEmbeddings: 8_000
        )

        let snakeTableBytes = max(16, snakeTableEntries.count * MemoryLayout<SIMD2<Float>>.stride)
        let snakeTableBuf = try runtime.makeSharedBuffer(byteCount: snakeTableBytes, label: "Vocello.MimiDec.SnakeTable")
        if !snakeTableEntries.isEmpty {
            let dst = unsafe snakeTableBuf.contents().bindMemory(to: SIMD2<Float>.self, capacity: snakeTableEntries.count)
            for i in 0 ..< snakeTableEntries.count {
                unsafe dst[i] = snakeTableEntries[i]
            }
        }
        self.snakeTableBuf = snakeTableBuf

        if let derivedCache {
            // No source owner or source address survives derived initialization.
            self.mapped = nil
            self.wakePrefetchByteRanges = []
            self.persistentBuffers = [derivedCache.buffer, rvqRefsBuf, snakeTableBuf]
        } else {
            guard let mapped = mapped as? MappedSafetensors else {
                throw Metal4Error.invalidInput("FP32 decoding requires GPU-mapped weights.")
            }
            self.mapped = mapped
            self.wakePrefetchByteRanges = mapped.coalescedPageAlignedRanges(
                mapped.tensors.values.compactMap { view in
                    guard view.name.hasPrefix("decoder.") else { return nil }
                    return view.byteOffset ..< (view.byteOffset + view.byteLength)
                }
            )
            self.persistentBuffers = [mapped.buffer, rvqRefsBuf, snakeTableBuf]
        }
        self.residencySet = try runtime.makeResidencySet(buffers: persistentBuffers, label: "Vocello.MimiDec.Residency")
        runtime.attachResidencySet(self.residencySet)
        self.mapped?.retainResidency()
    }

    deinit {
        if let pending = activePendingStep {
            pending.isConsumed = true
            activePendingStep = nil
            if !runtime.drainAllInFlightSubmissions(timeoutMS: 2_500) {
                runtime.markPoisoned()
            }
            if pending.isNewState, let kvRes = pending.state?.kvResidency {
                runtime.detachResidencySet(kvRes)
                pending.state?.kvResidency = nil
            }
        }
        runtime.drainCompletedSubmissions()
        releaseScratchPool()
        if let kvRes = streamState?.kvResidency {
            runtime.detachResidencySet(kvRes)
        }
        let idle = !runtime.hasInFlightSubmissions
        if !isHibernated {
            runtime.detachResidencySet(residencySet)
            mapped?.releaseResidency(canAdviseDontNeed: idle)
            derivedFP16Cache?.adviseDontNeed(canAdvise: idle)
        } else {
            mapped?.flushDeferredDontNeedIfIdle(canAdviseDontNeed: idle)
            if needsDeferredDerivedDontNeed && idle {
                derivedFP16Cache?.adviseDontNeed(canAdvise: true)
                needsDeferredDerivedDontNeed = false
            }
        }
    }

    private func releaseScratchPool() {
        if let pool = streamingScratchPool {
            runtime.detachResidencySet(pool.residencySet)
            streamingScratchPool = nil
        }
    }

    func trimIdleStreamingScratch() {
        guard activePendingStep == nil, streamState == nil, (try? runtime.requireIdle()) != nil else { return }
        releaseScratchPool()
    }

    /// Releases streaming state, detaches GPU weight residency, and advises `MADV_DONTNEED`
    /// when no sibling engine shares residency on the underlying mapping.
    public func hibernate() {
        runtime.drainCompletedSubmissions()
        resetStreamingState()
        releaseScratchPool()
        let idle = !runtime.hasInFlightSubmissions
        if isHibernated {
            mapped?.flushDeferredDontNeedIfIdle(canAdviseDontNeed: idle)
            if needsDeferredDerivedDontNeed && idle {
                derivedFP16Cache?.adviseDontNeed(canAdvise: true)
                needsDeferredDerivedDontNeed = false
            }
            return
        }
        runtime.detachResidencySet(residencySet)
        mapped?.releaseResidency(canAdviseDontNeed: idle)
        if let derivedFP16Cache {
            if idle {
                derivedFP16Cache.adviseDontNeed(canAdvise: true)
                needsDeferredDerivedDontNeed = false
            } else {
                needsDeferredDerivedDontNeed = true
            }
        }
        isHibernated = true
    }

    /// Re-attaches weight residency ahead of Mimi decoding (also invoked automatically on demand),
    /// prefetching only active `decoder.*` pages while leaving unused `encoder.*` and superseded
    /// FP32 matrix pages un-prefetched.
    public func wake() {
        guard isHibernated else { return }
        runtime.attachResidencySet(residencySet)
        mapped?.retainResidency(willNeedByteRanges: wakePrefetchByteRanges)
        derivedFP16Cache?.adviseWillNeed()
        needsDeferredDerivedDontNeed = false
        isHibernated = false
    }

    // MARK: - Public Decode APIs

    /// Batch/chunked decode matching `Qwen3TTSSpeechTokenizerDecoder.chunkedDecode` (`chunkSize = 300, leftContextSize = 25`).
    /// `codes` is row-major `[frameCount, numQuantizers]` (`Int32`, range `0 ..< codebookSize`).
    public func decode(
        codes: [Int32],
        frameCount: Int,
        chunkSize: Int = 300,
        leftContextSize: Int = 25
    ) throws -> [Float] {
        guard chunkSize > 0, leftContextSize >= 0 else {
            throw Metal4Error.invalidInput("Mimi decode chunkSize must be > 0 and leftContextSize >= 0.")
        }
        try validateCodes(codes, frameCount: frameCount)
        if frameCount == 0 { return [] }
        wake()

        let nQ = configuration.numQuantizers
        let up = configuration.totalUpsample
        let (totalSamples, totalOvf) = frameCount.multipliedReportingOverflow(by: up)
        guard !totalOvf else {
            throw Metal4Error.invalidInput("Mimi decode output length overflowed for frameCount=\(frameCount).")
        }
        var wavs: [Float] = []
        wavs.reserveCapacity(totalSamples)

        var startIdx = 0
        while startIdx < frameCount {
            let endIdx = min(startIdx + chunkSize, frameCount)
            let contextSize = startIdx > leftContextSize ? leftContextSize : startIdx
            let sliceStart = (startIdx - contextSize) * nQ
            let sliceEnd = endIdx * nQ
            let chunkFrames = endIdx - (startIdx - contextSize)
            let chunkCodes = Array(codes[sliceStart ..< sliceEnd])
            var ignoredRingWrite = false
            let chunkWav = try runForward(codes: chunkCodes, frameCount: chunkFrames, state: nil, didSubmitRingWrite: &ignoredRingWrite)
            let (dropSamples, dropOvf) = contextSize.multipliedReportingOverflow(by: up)
            guard !dropOvf else {
                throw Metal4Error.invalidInput("Mimi decode context sample count overflowed.")
            }
            if dropSamples < chunkWav.count {
                wavs.append(contentsOf: chunkWav[dropSamples...])
            }
            startIdx = endIdx
        }
        return wavs
    }

    /// Whole-sequence unchunked decode (exact parity reference for short takes).
    public func decodeWhole(codes: [Int32], frameCount: Int) throws -> [Float] {
        try validateCodes(codes, frameCount: frameCount)
        if frameCount == 0 { return [] }
        wake()
        var ignoredRingWrite = false
        return try runForward(codes: codes, frameCount: frameCount, state: nil, didSubmitRingWrite: &ignoredRingWrite)
    }

    /// Incrementally decodes `frameCount` new codec frames using persistent KV cache and exact
    /// overlap-and-discard conv histories (bit-identical to full-sequence decode across chunk sizes).
    public func streamingStep(codes: [Int32], frameCount: Int) throws -> [Float] {
        let pending = try beginStreamingStep(codes: codes, frameCount: frameCount)
        return try finishStreamingStep(pending)
    }

    /// Submits a streaming Mimi decode chunk asynchronously onto `Metal4Runtime`'s bounded command
    /// ring without blocking the caller, returning a `PendingStreamingStep` that MUST be completed
    /// via `finishStreamingStep(_:)` or torn down via `discardPendingStreamingStep(_:)`.
    public func beginStreamingStep(codes: [Int32], frameCount: Int) throws -> PendingStreamingStep {
        // Release retired histories independently of the caller's pool. The
        // pending step and runtime keep the submission alive across this boundary.
        try autoreleasepool { try beginStepInPool(codes: codes, frameCount: frameCount) }
    }

    private func beginStepInPool(codes: [Int32], frameCount: Int) throws -> PendingStreamingStep {
        try validateCodes(codes, frameCount: frameCount)
        if frameCount == 0 {
            return PendingStreamingStep(
                generation: streamGeneration, submitted: nil, state: nil, isNewState: false, didSubmitRingWrite: false
            )
        }
        guard activePendingStep == nil else {
            throw Metal4Error.invalidInput("Mimi decoder already has an unfinalized PendingStreamingStep.")
        }
        wake()
        let isNewState = (streamState == nil)
        let state = streamState ?? StreamingState(upsampleCount: upsampleStages.count, blockCount: decoderBlocks.count)
        var didSubmitRingWrite = false
        do {
            let submitted = try submitForward(
                codes: codes,
                frameCount: frameCount,
                state: state,
                didSubmitRingWrite: &didSubmitRingWrite
            )
            let pending = PendingStreamingStep(
                generation: streamGeneration, submitted: submitted,
                state: state,
                isNewState: isNewState,
                didSubmitRingWrite: didSubmitRingWrite
            )
            activePendingStep = pending
            return pending
        } catch {
            if isNewState {
                if let kvRes = state.kvResidency {
                    runtime.detachResidencySet(kvRes)
                    state.kvResidency = nil
                }
            } else if didSubmitRingWrite {
                // Ring-buffer KV slots were overwritten on GPU before the failure;
                // drop streaming state rather than leaving stale transformerOffset over overwritten slots.
                resetStreamingState()
            }
            throw error
        }
    }

    /// Waits for an asynchronously submitted `PendingStreamingStep`, validates finite output, and
    /// commits updated streaming conv histories and KV offset.
    public func finishStreamingStep(_ pending: PendingStreamingStep) throws -> [Float] {
        try autoreleasepool { try finishStepInPool(pending) }
    }

    private func finishStepInPool(_ pending: PendingStreamingStep) throws -> [Float] {
        guard pending.generation === streamGeneration else {
            throw Metal4Error.invalidInput("Mimi PendingStreamingStep belongs to a different decoder or a reset stream.")
        }
        guard !pending.isConsumed else {
            throw Metal4Error.invalidInput("Mimi PendingStreamingStep was already finalized or discarded.")
        }
        guard let submitted = pending.submitted, let state = pending.state else {
            pending.isConsumed = true
            return []
        }
        guard activePendingStep === pending else {
            throw Metal4Error.invalidInput("Mimi PendingStreamingStep is no longer active.")
        }
        pending.isConsumed = true
        activePendingStep = nil
        do {
            let output = try completeForward(submitted)
            if pending.isNewState {
                streamState = state
            }
            return output
        } catch {
            if pending.isNewState {
                if let kvRes = state.kvResidency {
                    runtime.detachResidencySet(kvRes)
                    state.kvResidency = nil
                }
            } else if pending.didSubmitRingWrite {
                resetStreamingState()
            }
            throw error
        }
    }

    /// Fail-closed unwind for an in-flight `PendingStreamingStep` when the caller cancels or hits
    /// an error before `finishStreamingStep(_:)`. Waits boundedly for GPU completion before
    /// detaching any newly created KV residency or resetting ring-overwritten streaming state.
    public func discardPendingStreamingStep(_ pending: PendingStreamingStep) {
        guard pending.generation === streamGeneration, !pending.isConsumed else { return }
        guard let submitted = pending.submitted, let state = pending.state else {
            pending.isConsumed = true
            return
        }
        guard activePendingStep === pending else { return }
        pending.isConsumed = true
        activePendingStep = nil
        try? runtime.waitForSubmission(submitted.ticket, timeoutMS: 2_500)
        if pending.isNewState {
            if let kvRes = state.kvResidency {
                runtime.detachResidencySet(kvRes)
                state.kvResidency = nil
            }
        } else if pending.didSubmitRingWrite {
            resetStreamingState()
        }
    }

    /// Ends a stream, clearing the request's allocation hint and its histories.
    public func resetStreamingState() {
        historyPlan = nil
        discardStreamingStorage()
    }

    private func discardStreamingStorage() {
        streamGeneration = StreamGeneration()
        if let pending = activePendingStep {
            pending.isConsumed = true
            activePendingStep = nil
            if !runtime.drainAllInFlightSubmissions(timeoutMS: 2_500) {
                runtime.markPoisoned()
            }
            if pending.isNewState, let kvRes = pending.state?.kvResidency {
                runtime.detachResidencySet(kvRes)
                pending.state?.kvResidency = nil
            }
        }
        if let kvRes = streamState?.kvResidency {
            runtime.detachResidencySet(kvRes)
        }
        streamState = nil
    }

    /// Captures a compact, immutable copy of the current streaming state (A-26).
    /// When `slidingWindow` is active (PA-16), only the last `min(transformerOffset, slidingWindow)`
    /// logical KV frames are retained, keeping snapshot size O(window).
    /// Fails closed (`nil`) if an asynchronous `PendingStreamingStep` or prior Mimi GPU submission is still in flight.
    public func snapshotStreamingState() -> StreamingSnapshot? {
        guard activePendingStep == nil,
              (try? runtime.requireEventCompleted(lastSubmittedEvent)) != nil,
              let state = streamState else {
            return nil
        }
        let used = state.transformerOffset
        let kvDim = configuration.numAttentionHeads * configuration.headDim
        let keepFrames = configuration.slidingWindow.map { min(used, $0) } ?? used
        let startPos = used - keepFrames
        let elemCount = keepFrames * kvDim
        var kSnap: [[Float]] = []
        var vSnap: [[Float]] = []
        if elemCount > 0 {
            let ringCap = configuration.slidingWindow != nil ? state.kvCapacity : 0
            let rowBytes = kvDim * 4
            for i in 0 ..< state.kCaches.count {
                var kb = [Float](repeating: 0, count: elemCount)
                var vb = [Float](repeating: 0, count: elemCount)
                let kBase = unsafe state.kCaches[i].contents()
                let vBase = unsafe state.vCaches[i].contents()
                kb.withUnsafeMutableBytes { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    if ringCap == 0 {
                        _ = unsafe memcpy(dstBase, kBase, elemCount * 4)
                    } else {
                        for rel in 0 ..< keepFrames {
                            let slot = (startPos + rel) % ringCap
                            _ = unsafe memcpy(dstBase.advanced(by: rel * rowBytes), kBase.advanced(by: slot * rowBytes), rowBytes)
                        }
                    }
                }
                vb.withUnsafeMutableBytes { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    if ringCap == 0 {
                        _ = unsafe memcpy(dstBase, vBase, elemCount * 4)
                    } else {
                        for rel in 0 ..< keepFrames {
                            let slot = (startPos + rel) % ringCap
                            _ = unsafe memcpy(dstBase.advanced(by: rel * rowBytes), vBase.advanced(by: slot * rowBytes), rowBytes)
                        }
                    }
                }
                kSnap.append(kb)
                vSnap.append(vb)
            }
        }
        let histories: StreamingState
        if let history = state.committedHistory {
            histories = StreamingState(upsampleCount: upsampleStages.count, blockCount: decoderBlocks.count)
            exportHistory(history, into: histories)
        } else {
            histories = state
        }
        return StreamingSnapshot(
            transformerOffset: used,
            kCacheData: kSnap,
            vCacheData: vSnap,
            preConvHist: histories.preConvHist,
            upsampleDWHists: histories.upsampleDWHists,
            initConvHist: histories.initConvHist,
            blockUpsampleContexts: histories.blockUpsampleContexts,
            blockResConv1Hists: histories.blockResConv1Hists,
            outConvHist: histories.outConvHist
        )
    }

    /// Check the snapshot budget without reading GPU histories or allocating
    /// K/V arrays. Count valid frames only, not the entire buffer capacity.
    var snapshotPayloadBytes: Int? {
        guard activePendingStep == nil,
              (try? runtime.requireEventCompleted(lastSubmittedEvent)) != nil,
              let state = streamState else { return nil }
        let frames = min(configuration.slidingWindow ?? state.transformerOffset, state.transformerOffset)
        let kvDim = configuration.numAttentionHeads * configuration.headDim
        let kvBytes = frames * kvDim * MemoryLayout<Float>.stride * 2 * state.kCaches.count
        if let history = state.committedHistory { return kvBytes + history.payloadBytes }
        let histories = StreamingSnapshot(
            transformerOffset: state.transformerOffset, kCacheData: [], vCacheData: [],
            preConvHist: state.preConvHist, upsampleDWHists: state.upsampleDWHists,
            initConvHist: state.initConvHist, blockUpsampleContexts: state.blockUpsampleContexts,
            blockResConv1Hists: state.blockResConv1Hists, outConvHist: state.outConvHist
        )
        return kvBytes + histories.estimatedByteCount
    }

    /// Restores a previously captured streaming state snapshot (A-26).
    public func restoreStreamingState(_ snapshot: StreamingSnapshot) throws {
        guard activePendingStep == nil else {
            throw Metal4Error.invalidInput("Mimi decoder has an unfinalized PendingStreamingStep.")
        }
        try runtime.requireEventCompleted(lastSubmittedEvent)
        guard snapshot.transformerOffset >= 0,
              snapshot.transformerOffset <= configuration.maxPositionEmbeddings,
              snapshot.upsampleDWHists.count == upsampleStages.count,
              snapshot.blockUpsampleContexts.count == decoderBlocks.count,
              snapshot.blockResConv1Hists.count == decoderBlocks.count else {
            throw Metal4Error.invalidInput("Mimi streaming snapshot layout does not match decoder configuration.")
        }
        func checkHist(_ arr: [Float], maxFrames: Int, channels: Int) -> Bool {
            channels > 0 && arr.count % channels == 0 && (arr.count / channels) <= maxFrames
        }
        guard checkHist(snapshot.preConvHist, maxFrames: preConv.kernelSize - 1, channels: configuration.quantizerOutDim),
              checkHist(snapshot.initConvHist, maxFrames: initConv.kernelSize - 1, channels: configuration.latentDim),
              checkHist(snapshot.outConvHist, maxFrames: outputConv.kernelSize - 1, channels: outputConv.inChannels) else {
            throw Metal4Error.invalidInput("Mimi streaming snapshot conv history dimensions are invalid.")
        }
        for i in 0 ..< upsampleStages.count {
            guard checkHist(snapshot.upsampleDWHists[i], maxFrames: upsampleStages[i].dwConv.kernelSize - 1, channels: configuration.latentDim) else {
                throw Metal4Error.invalidInput("Mimi streaming snapshot upsample history \(i) is invalid.")
            }
        }
        for (bIdx, blk) in decoderBlocks.enumerated() {
            guard checkHist(snapshot.blockUpsampleContexts[bIdx], maxFrames: 1, channels: blk.upsample.inChannels),
                  snapshot.blockResConv1Hists[bIdx].count == blk.resUnits.count else {
                throw Metal4Error.invalidInput("Mimi streaming snapshot block \(bIdx) layout is invalid.")
            }
            for (uIdx, unit) in blk.resUnits.enumerated() {
                let pad = (unit.conv1.kernelSize - 1) * unit.conv1.dilation
                guard checkHist(snapshot.blockResConv1Hists[bIdx][uIdx], maxFrames: pad, channels: unit.conv1.inChannels) else {
                    throw Metal4Error.invalidInput("Mimi streaming snapshot block \(bIdx) residual \(uIdx) history is invalid.")
                }
            }
        }
        let kvDim = configuration.numAttentionHeads * configuration.headDim
        let keepFrames = configuration.slidingWindow.map { min(snapshot.transformerOffset, $0) } ?? snapshot.transformerOffset
        if keepFrames > 0 {
            let expectedKV = keepFrames * kvDim
            guard snapshot.kCacheData.count == configuration.numTransformerLayers,
                  snapshot.vCacheData.count == configuration.numTransformerLayers,
                  snapshot.kCacheData.allSatisfy({ $0.count == expectedKV }),
                  snapshot.vCacheData.allSatisfy({ $0.count == expectedKV }) else {
                throw Metal4Error.invalidInput("Mimi streaming snapshot KV cache payload does not match decoder configuration.")
            }
        }

        let requiredExistingSlots: Int
        let freshAllocSlots: Int
        if snapshot.transformerOffset > 0 {
            if let window = configuration.slidingWindow {
                let ringSlots = min(configuration.maxPositionEmbeddings, max(window + 16, keepFrames))
                requiredExistingSlots = ringSlots
                freshAllocSlots = ringSlots
            } else {
                // Reuse linear storage that fits. On a fresh allocation prefer the
                // request's plan, falling back to the standalone decoder's headroom.
                requiredExistingSlots = snapshot.transformerOffset
                let slots = historyPlan?.slots ?? max(512, snapshot.transformerOffset + 128)
                freshAllocSlots = min(configuration.maxPositionEmbeddings, max(snapshot.transformerOffset, slots))
            }
        } else {
            requiredExistingSlots = 0
            freshAllocSlots = 0
        }

        // Reuse existing streaming KV buffers in-place when capacity already fits, avoiding
        // 16 MTLBuffer + 1 MTLResidencySet allocations per repeated cached-prompt restore.
        let reusedExisting: Bool
        let state: StreamingState
        if snapshot.transformerOffset > 0,
           let existing = self.streamState,
           !existing.kCaches.isEmpty,
           existing.kvCapacity >= requiredExistingSlots {
            try runtime.requireIdle()
            state = existing
            reusedExisting = true
        } else {
            state = StreamingState(upsampleCount: upsampleStages.count, blockCount: decoderBlocks.count)
            reusedExisting = false
        }

        if snapshot.transformerOffset > 0 && !reusedExisting {
            do {
                try ensureKVCapacity(state: state, requiredSlots: freshAllocSlots)
            } catch {
                if let kvRes = state.kvResidency {
                    runtime.detachResidencySet(kvRes)
                }
                throw error
            }
        }
        state.committedHistory = nil
        state.preConvHist = snapshot.preConvHist
        state.upsampleDWHists = snapshot.upsampleDWHists
        state.initConvHist = snapshot.initConvHist
        state.blockUpsampleContexts = snapshot.blockUpsampleContexts
        state.blockResConv1Hists = snapshot.blockResConv1Hists
        state.outConvHist = snapshot.outConvHist
        state.transformerOffset = snapshot.transformerOffset
        if snapshot.transformerOffset > 0 {
            let startPos = snapshot.transformerOffset - keepFrames
            let ringCap = configuration.slidingWindow != nil ? state.kvCapacity : 0
            let rowBytes = kvDim * 4
            for i in 0 ..< state.kCaches.count {
                let kDst = unsafe state.kCaches[i].contents()
                let vDst = unsafe state.vCaches[i].contents()
                snapshot.kCacheData[i].withUnsafeBytes { src in
                    guard let srcBase = src.baseAddress else { return }
                    if ringCap == 0 {
                        _ = unsafe memcpy(kDst, srcBase, src.count)
                    } else {
                        for rel in 0 ..< keepFrames {
                            let slot = (startPos + rel) % ringCap
                            _ = unsafe memcpy(kDst.advanced(by: slot * rowBytes), srcBase.advanced(by: rel * rowBytes), rowBytes)
                        }
                    }
                }
                snapshot.vCacheData[i].withUnsafeBytes { src in
                    guard let srcBase = src.baseAddress else { return }
                    if ringCap == 0 {
                        _ = unsafe memcpy(vDst, srcBase, src.count)
                    } else {
                        for rel in 0 ..< keepFrames {
                            let slot = (startPos + rel) % ringCap
                            _ = unsafe memcpy(vDst.advanced(by: slot * rowBytes), srcBase.advanced(by: rel * rowBytes), rowBytes)
                        }
                    }
                }
            }
        }
        if reusedExisting {
            // Restoring a snapshot invalidates handles even when storage was reused.
            streamGeneration = StreamGeneration()
        } else {
            // This is the same request. Its plan and observation must survive
            // replacing storage, just as they do on the in-place restore path.
            discardStreamingStorage()
            self.streamState = state
        }
    }

    // MARK: - Core Single-Command-Buffer Forward Pass

    private func validateCodes(_ codes: [Int32], frameCount: Int) throws {
        guard frameCount >= 0 else {
            throw Metal4Error.invalidInput("Mimi frameCount must be non-negative (got \(frameCount)).")
        }
        let nQ = configuration.numQuantizers
        let (expected, overflow) = frameCount.multipliedReportingOverflow(by: nQ)
        guard !overflow, codes.count == expected else {
            throw Metal4Error.invalidInput("Mimi codes count \(codes.count) does not match frameCount=\(frameCount), nQ=\(nQ).")
        }
        let cbSize = Int32(configuration.codebookSize)
        for c in codes {
            guard c >= 0 && c < cbSize else {
                throw Metal4Error.invalidInput("Mimi codec token \(c) out of bounds [0, \(cbSize)).")
            }
        }
    }

    private func ensureKVCapacity(state: StreamingState, requiredSlots: Int) throws {
        guard requiredSlots <= configuration.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Mimi streaming KV cache slots \(requiredSlots) exceed maxPositionEmbeddings (\(configuration.maxPositionEmbeddings)).")
        }
        if requiredSlots <= state.kvCapacity && !state.kCaches.isEmpty {
            return
        }
        let isRing = configuration.slidingWindow != nil
        var newCap: Int
        if isRing {
            let baseRing = max(requiredSlots, (configuration.slidingWindow ?? 0) + 16)
            newCap = min(configuration.maxPositionEmbeddings, max(baseRing, state.kvCapacity))
        } else {
            newCap = min(configuration.maxPositionEmbeddings, max(historyPlan?.slots ?? 512, state.kvCapacity))
            while newCap < requiredSlots {
                newCap = min(configuration.maxPositionEmbeddings, newCap * 2)
            }
        }
        let kvDim = configuration.numAttentionHeads * configuration.headDim
        let rowBytes = kvDim * 4
        let byteLen = try checkedFloatBytes(newCap * kvDim, label: "MimiDec.KVCache")

        var newK: [any MTLBuffer] = []
        var newV: [any MTLBuffer] = []
        newK.reserveCapacity(configuration.numTransformerLayers)
        newV.reserveCapacity(configuration.numTransformerLayers)
        let oldCap = state.kvCapacity
        let keepFrames = configuration.slidingWindow.map { min(state.transformerOffset, $0) } ?? state.transformerOffset
        let startPos = state.transformerOffset - keepFrames
        for l in 0 ..< configuration.numTransformerLayers {
            let kb = try runtime.makeSharedBuffer(byteCount: byteLen, label: "MimiDec.KV.K.\(l)")
            let vb = try runtime.makeSharedBuffer(byteCount: byteLen, label: "MimiDec.KV.V.\(l)")
            if keepFrames > 0 && oldCap > 0 && l < state.kCaches.count {
                let kSrc = unsafe state.kCaches[l].contents()
                let vSrc = unsafe state.vCaches[l].contents()
                let kDst = unsafe kb.contents()
                let vDst = unsafe vb.contents()
                if !isRing {
                    _ = unsafe memcpy(kDst, kSrc, keepFrames * rowBytes)
                    _ = unsafe memcpy(vDst, vSrc, keepFrames * rowBytes)
                } else {
                    for rel in 0 ..< keepFrames {
                        let pos = startPos + rel
                        let oldSlot = pos % oldCap
                        let newSlot = pos % newCap
                        _ = unsafe memcpy(kDst.advanced(by: newSlot * rowBytes), kSrc.advanced(by: oldSlot * rowBytes), rowBytes)
                        _ = unsafe memcpy(vDst.advanced(by: newSlot * rowBytes), vSrc.advanced(by: oldSlot * rowBytes), rowBytes)
                    }
                }
            }
            newK.append(kb)
            newV.append(vb)
        }
        // Strong exception safety: create and attach newRes BEFORE detaching oldRes and mutating state.
        let newRes = try runtime.makeResidencySet(buffers: newK + newV, label: "Vocello.MimiDec.KVResidency")
        runtime.attachResidencySet(newRes)
        if let oldRes = state.kvResidency {
            runtime.detachResidencySet(oldRes)
        }
        state.kCaches = newK
        state.vCaches = newV
        state.kvCapacity = newCap
        state.kvResidency = newRes
        historyPlan?.observe?("decoder", requiredSlots, newCap)
    }

    private func checkedFloatBytes(_ elements: Int, label: String) throws -> Int {
        guard elements >= 0, elements <= Int(Int32.max) else {
            throw Metal4Error.invalidInput("\(label) element count \(elements) out of bounds.")
        }
        let (bytes, ovf) = elements.multipliedReportingOverflow(by: 4)
        guard !ovf, bytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("\(label) allocation exceeds device buffer limit.")
        }
        return bytes
    }

    private func runForward(
        codes: [Int32],
        frameCount T: Int,
        state: StreamingState?,
        didSubmitRingWrite: inout Bool
    ) throws -> [Float] {
        let submitted = try submitForward(
            codes: codes,
            frameCount: T,
            state: state,
            didSubmitRingWrite: &didSubmitRingWrite
        )
        return try completeForward(submitted)
    }

    private func submitForward(
        codes: [Int32],
        frameCount T: Int,
        state: StreamingState?,
        didSubmitRingWrite: inout Bool
    ) throws -> SubmittedForward {
        guard activePendingStep == nil else {
            throw Metal4Error.invalidInput("Mimi decoder has an unfinalized PendingStreamingStep.")
        }
        try runtime.requireEventCompleted(lastSubmittedEvent)
        let cfg = configuration
        let posOffset = state?.transformerOffset ?? 0
        let totalKVFrames = posOffset + T
        guard totalKVFrames <= cfg.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Mimi sequence length \(totalKVFrames) exceeds maxPositionEmbeddings.")
        }

        // Prepare KV cache buffers (persistent if streaming, temporary if batch).
        // When slidingWindow is active (PA-16), streaming uses an O(window + T) bounded ring buffer.
        let kCaches: [any MTLBuffer]
        let vCaches: [any MTLBuffer]
        var tempBuffers: [any MTLBuffer] = []
        var retainedExtra: [any MTLBuffer] = persistentBuffers
        let kvDim = cfg.numAttentionHeads * cfg.headDim
        let kvRingCap: Int

        if let state {
            let requiredSlots: Int
            if let window = cfg.slidingWindow {
                requiredSlots = min(cfg.maxPositionEmbeddings, max(window + T - 1, T))
            } else {
                requiredSlots = totalKVFrames
            }
            try ensureKVCapacity(state: state, requiredSlots: requiredSlots)
            kCaches = state.kCaches
            vCaches = state.vCaches
            retainedExtra.append(contentsOf: kCaches)
            retainedExtra.append(contentsOf: vCaches)
            kvRingCap = cfg.slidingWindow != nil ? state.kvCapacity : 0
        } else {
            let kvBytes = try checkedFloatBytes(T * kvDim, label: "MimiDec.TempKV")
            var ks: [any MTLBuffer] = []
            var vs: [any MTLBuffer] = []
            for l in 0 ..< cfg.numTransformerLayers {
                ks.append(try runtime.makeSharedBuffer(byteCount: kvBytes, label: "MimiDec.TmpK.\(l)"))
                vs.append(try runtime.makeSharedBuffer(byteCount: kvBytes, label: "MimiDec.TmpV.\(l)"))
            }
            kCaches = ks
            vCaches = vs
            tempBuffers.append(contentsOf: ks)
            tempBuffers.append(contentsOf: vs)
            kvRingCap = 0
        }

        // Size the largest reusable activation buffers across all decoder stages.
        func checkedMul(_ a: Int, _ b: Int, label: String) throws -> Int {
            let (prod, ovf) = a.multipliedReportingOverflow(by: b)
            guard !ovf, prod >= 0 else {
                throw Metal4Error.invalidInput("\(label) size overflowed (\(a) * \(b)).")
            }
            return prod
        }

        let upFactor = cfg.upsamplingRatios.reduce(1, *)
        let upFinalLen = try checkedMul(T, upFactor, label: "MimiDec.UpFinalLen")
        let maxPwHidden = upsampleStages.map(\.pwConv1.outFeatures).max() ?? cfg.latentDim
        var maxActElems = max(
            try checkedMul(T, cfg.quantizerOutDim, label: "MimiDec.RVQOut"),
            max(
                try checkedMul(T, cfg.latentDim, label: "MimiDec.Latent"),
                max(
                    try checkedMul(T, cfg.intermediateSize, label: "MimiDec.MLP"),
                    max(
                        try checkedMul(T, kvDim, label: "MimiDec.SDPAOut"),
                        try checkedMul(T, cfg.hiddenSize, label: "MimiDec.TfHidden")
                    )
                )
            )
        )
        maxActElems = max(maxActElems, try checkedMul(upFinalLen, maxPwHidden, label: "MimiDec.ConvNeXt"))
        maxActElems = max(maxActElems, try checkedMul(upFinalLen, max(cfg.latentDim, cfg.decoderDim), label: "MimiDec.InitConv"))
        var curLen = upFinalLen
        var curDim = cfg.decoderDim
        for (bIdx, rate) in cfg.upsampleRates.enumerated() {
            let nextLen = try checkedMul(curLen, rate, label: "MimiDec.BlockLen.\(bIdx)")
            let nextDim = curDim / 2
            maxActElems = max(maxActElems, try checkedMul(curLen, curDim, label: "MimiDec.BlockUp.\(bIdx)"))
            maxActElems = max(maxActElems, try checkedMul(nextLen, nextDim, label: "MimiDec.BlockRes.\(bIdx)"))
            curLen = nextLen
            curDim = nextDim
        }
        let finalSamples = curLen
        maxActElems = max(maxActElems, try checkedMul(finalSamples, curDim, label: "MimiDec.OutConv"))

        let actBytes = try checkedFloatBytes(maxActElems, label: "MimiDec.Act")
        let codesBytes = max(16, codes.count * MemoryLayout<Int32>.stride)
        let rvqBytes = try checkedFloatBytes(try checkedMul(T, cfg.codebookDim, label: "MimiDec.RVQ0"), label: "MimiDec.RVQ0")
        let dElems = max(try checkedMul(T, kvDim, label: "MimiDec.KV"), try checkedMul(T, cfg.intermediateSize, label: "MimiDec.MLP"))
        let deBytes = try checkedFloatBytes(dElems, label: "MimiDec.ActD")
        let fBytes = try checkedFloatBytes(try checkedMul(T, kvDim, label: "MimiDec.ActF"), label: "MimiDec.ActF")

        // A snapshot restored from CPU is packed once. After a committed GPU
        // step use the last fixed output offsets and actual valid row counts.
        let committed = state?.committedHistory
        var incomingIndex = 0
        var invalidHistory = false
        var histInData = Data()
        var histOutByteTotal = 0
        func allocHistSlot(existing: [Float], maxFrames: Int, channels: Int) -> HistorySlot {
            let outOff = histOutByteTotal
            histOutByteTotal += maxFrames * channels * 4
            if let committed {
                defer { incomingIndex += 1 }
                if committed.saved.indices.contains(incomingIndex) {
                    let entry = committed.saved[incomingIndex]
                    if entry.slot.outOffsetBytes == outOff, entry.slot.channels == channels,
                       entry.slot.saveFrames == maxFrames, entry.actualSaved >= 0,
                       entry.actualSaved <= maxFrames, histOutByteTotal <= committed.buffer.length {
                        return HistorySlot(
                            inOffsetBytes: outOff, outOffsetBytes: outOff, inFrames: entry.actualSaved,
                            saveFrames: maxFrames, channels: channels
                        )
                    }
                }
                invalidHistory = true
            }
            let inFrames = existing.count / max(1, channels)
            let inOff = histInData.count
            if !existing.isEmpty {
                existing.withUnsafeBytes { bytes in unsafe histInData.append(contentsOf: bytes) }
            }
            return HistorySlot(inOffsetBytes: inOff, outOffsetBytes: outOff, inFrames: inFrames, saveFrames: maxFrames, channels: channels)
        }

        let preConvSlot: HistorySlot?
        var upDWSlots: [HistorySlot] = []
        let initConvSlot: HistorySlot?
        var blockUpSlots: [HistorySlot] = []
        var blockResSlots: [[HistorySlot]] = []
        let outConvSlot: HistorySlot?

        if let state {
            preConvSlot = allocHistSlot(existing: state.preConvHist, maxFrames: preConv.kernelSize - 1, channels: cfg.quantizerOutDim)
            for i in 0 ..< upsampleStages.count {
                upDWSlots.append(allocHistSlot(existing: state.upsampleDWHists[i], maxFrames: upsampleStages[i].dwConv.kernelSize - 1, channels: cfg.latentDim))
            }
            initConvSlot = allocHistSlot(existing: state.initConvHist, maxFrames: initConv.kernelSize - 1, channels: cfg.latentDim)
            for (bIdx, blk) in decoderBlocks.enumerated() {
                blockUpSlots.append(allocHistSlot(existing: state.blockUpsampleContexts[bIdx], maxFrames: 1, channels: blk.upsample.inChannels))
                var rSlots: [HistorySlot] = []
                for (uIdx, unit) in blk.resUnits.enumerated() {
                    let pad = (unit.conv1.kernelSize - 1) * unit.conv1.dilation
                    rSlots.append(allocHistSlot(existing: state.blockResConv1Hists[bIdx][uIdx], maxFrames: pad, channels: unit.conv1.inChannels))
                }
                blockResSlots.append(rSlots)
            }
            outConvSlot = allocHistSlot(existing: state.outConvHist, maxFrames: outputConv.kernelSize - 1, channels: outputConv.inChannels)
        } else {
            preConvSlot = nil
            initConvSlot = nil
            outConvSlot = nil
        }

        // Parameter arrays (64B aligned slots).
        var convParams: [MimiConv1dParams] = []
        var convTParams: [MimiConvTranspose1dParams] = []
        var dwParams: [MimiDWConv1dParams] = []
        var linParams: [MimiLinearParams] = []
        var normParams: [MimiNormParams] = []
        var dimsParams: [SIMD2<UInt32>] = []
        var countParams: [UInt32] = []

        func pushLin(_ rows: Int, _ w: LinearWeights, postGelu: Bool = false, addRes: Bool = false) -> Int {
            let idx = linParams.count
            var flags: UInt32 = w.hasBias ? 1 : 0
            if postGelu { flags |= 2 }
            if addRes { flags |= 4 }
            linParams.append(MimiLinearParams(rows: UInt32(rows), inFeatures: UInt32(w.inFeatures), outFeatures: UInt32(w.outFeatures), flags: flags))
            return idx
        }
        func pushConv(_ inLen: Int, _ outLen: Int, _ w: ConvWeights, padLeft: Int, histLen: Int = 0, addRes: Bool = false, clampUnit: Bool = false, postSnake: Bool = false) -> Int {
            let idx = convParams.count
            var flags: UInt32 = w.hasBias ? 1 : 0
            if addRes { flags |= 4 }
            if clampUnit { flags |= 8 }
            if postSnake { flags |= 16 }
            convParams.append(MimiConv1dParams(
                inLen: UInt32(inLen), outLen: UInt32(outLen),
                inChannels: UInt32(w.inChannels), outChannels: UInt32(w.outChannels),
                kernelSize: UInt32(w.kernelSize), stride: UInt32(w.stride),
                dilation: UInt32(w.dilation), padLeft: UInt32(padLeft),
                padMode: 0, flags: flags, histLen: UInt32(histLen)
            ))
            return idx
        }
        func pushConvT(_ inLen: Int, _ outLen: Int, _ w: ConvWeights, dropLeft: Int, histLen: Int = 0) -> Int {
            let idx = convTParams.count
            convTParams.append(MimiConvTranspose1dParams(
                inLen: UInt32(inLen), outLen: UInt32(outLen),
                inChannels: UInt32(w.inChannels), outChannels: UInt32(w.outChannels),
                kernelSize: UInt32(w.kernelSize), stride: UInt32(w.stride),
                dropLeft: UInt32(dropLeft), flags: w.hasBias ? 1 : 0, histLen: UInt32(histLen)
            ))
            return idx
        }
        func pushDW(_ inLen: Int, _ outLen: Int, _ w: ConvWeights, padLeft: Int, histLen: Int = 0) -> Int {
            let idx = dwParams.count
            dwParams.append(MimiDWConv1dParams(
                inLen: UInt32(inLen), outLen: UInt32(outLen),
                channels: UInt32(w.inChannels), kernelSize: UInt32(w.kernelSize),
                padLeft: UInt32(padLeft), histLen: UInt32(histLen)
            ))
            return idx
        }
        func pushNorm(_ rows: Int, _ dim: Int, _ eps: Float) -> Int {
            let idx = normParams.count
            normParams.append(MimiNormParams(rows: UInt32(rows), dim: UInt32(dim), eps: eps))
            return idx
        }
        func pushDims(_ rows: Int, _ cols: Int) -> Int {
            let idx = dimsParams.count
            dimsParams.append(SIMD2<UInt32>(UInt32(rows), UInt32(cols)))
            return idx
        }
        func pushCount(_ n: Int) -> Int {
            let idx = countParams.count
            countParams.append(UInt32(n))
            return idx
        }

        let rvqParamsVal = MimiRVQDecodeParams(frames: UInt32(T), numQuantizers: UInt32(cfg.numQuantizers), codebookDim: UInt32(cfg.codebookDim), codebookSize: UInt32(cfg.codebookSize), eps: 1e-5)
        let ropeParamsVal = MimiRoPEParams(seqLen: UInt32(T), numHeads: UInt32(cfg.numAttentionHeads), headDim: UInt32(cfg.headDim), posOffset: UInt32(posOffset), ropeTheta: cfg.ropeTheta, traditional: 0, maxSeqLen: UInt32(state?.kvCapacity ?? T))
        let sdpaParamsVal = MimiSDPAParams(seqLen: UInt32(T), numHeads: UInt32(cfg.numAttentionHeads), headDim: UInt32(cfg.headDim), posOffset: UInt32(posOffset), window: UInt32(cfg.slidingWindow ?? 0), scale: 1.0 / sqrt(Float(cfg.headDim)), kvRingCap: UInt32(kvRingCap))

        // Stage 1: RVQ output_proj
        let pRvqFirst = pushLin(T, rvqFirstOutProj)
        let pRvqRest = pushLin(T, rvqRestOutProj, addRes: true)

        // Stage 2: pre_conv
        let preConvPad = preConv.kernelSize - 1
        let preConvHist = preConvSlot?.inFrames ?? 0
        let pPreConv = pushConv(preConvHist + T, T, preConv, padLeft: preConvPad - preConvHist, histLen: preConvHist)

        // Stage 3: PreTransformer
        let pTfIn = pushLin(T, tfInputProj)
        let pTfRms = pushNorm(T, cfg.hiddenSize, cfg.rmsNormEps)
        let pTfScaleDims = pushDims(T, cfg.hiddenSize)
        let pTfSwigluCount = pushCount(T * cfg.intermediateSize)
        struct TfLayerParamIds {
            let q, k, v, o, gate, up, down: Int
        }
        var tfIds: [TfLayerParamIds] = []
        for l in tfLayers {
            tfIds.append(TfLayerParamIds(
                q: pushLin(T, l.qProj), k: pushLin(T, l.kProj), v: pushLin(T, l.vProj), o: pushLin(T, l.oProj),
                gate: pushLin(T, l.gateProj), up: pushLin(T, l.upProj), down: pushLin(T, l.downProj)
            ))
        }
        let pTfOut = pushLin(T, tfOutputProj)

        // Stage 4: Upsample stages
        struct UpStageParamIds {
            let lenIn, lenOut, convT, dw, ln, pw1, pw2, gammaDims: Int
            let dwInLen: Int
        }
        var upIds: [UpStageParamIds] = []
        var uLen = T
        for (idx, st) in upsampleStages.enumerated() {
            let nextLen = uLen * st.convT.stride
            let dwHistFrames = state != nil ? upDWSlots[idx].inFrames : 0
            let dwPad = st.dwConv.kernelSize - 1
            upIds.append(UpStageParamIds(
                lenIn: uLen, lenOut: nextLen,
                convT: pushConvT(uLen, nextLen, st.convT, dropLeft: 0),
                dw: pushDW(dwHistFrames + nextLen, nextLen, st.dwConv, padLeft: dwPad - dwHistFrames, histLen: dwHistFrames),
                ln: pushNorm(nextLen, cfg.latentDim, 1e-6),
                pw1: pushLin(nextLen, st.pwConv1, postGelu: true),
                pw2: pushLin(nextLen, st.pwConv2),
                gammaDims: pushDims(nextLen, cfg.latentDim),
                dwInLen: dwHistFrames + nextLen
            ))
            uLen = nextLen
        }

        // Stage 5: Decoder InitialConv (fused preSnake) + 4 DecoderBlocks (fused act2 + trailing preSnake/outputSnake) + OutputConv
        let initHistFrames = initConvSlot?.inFrames ?? 0
        let initPad = initConv.kernelSize - 1
        let pInitConv = pushConv(initHistFrames + uLen, uLen, initConv, padLeft: initPad - initHistFrames, histLen: initHistFrames, postSnake: true)

        struct ResParamIds {
            let act1Dims, conv1, conv2, conv1InLen: Int
        }
        struct BlockParamIds {
            let inLen, outLen, upConvT, upInLen: Int
            let units: [ResParamIds]
        }
        var blkIds: [BlockParamIds] = []
        var dLen = uLen
        for (bIdx, blk) in decoderBlocks.enumerated() {
            let rate = blk.upsample.stride
            let nextLen = dLen * rate
            let ctxFrames = state != nil ? blockUpSlots[bIdx].inFrames : 0
            let upInLen = ctxFrames + dLen
            let dropLeft = ctxFrames * rate
            let upConvT = pushConvT(upInLen, nextLen, blk.upsample, dropLeft: dropLeft, histLen: ctxFrames)
            var uIds: [ResParamIds] = []
            for (uIdx, unit) in blk.resUnits.enumerated() {
                let c1Pad = (unit.conv1.kernelSize - 1) * unit.conv1.dilation
                let c1Hist = state != nil ? blockResSlots[bIdx][uIdx].inFrames : 0
                let isLastUnit = (uIdx == blk.resUnits.count - 1)
                uIds.append(ResParamIds(
                    act1Dims: pushDims(nextLen, unit.act1.channels),
                    conv1: pushConv(c1Hist + nextLen, nextLen, unit.conv1, padLeft: c1Pad - c1Hist, histLen: c1Hist, postSnake: true),
                    conv2: pushConv(nextLen, nextLen, unit.conv2, padLeft: 0, addRes: true, postSnake: isLastUnit),
                    conv1InLen: c1Hist + nextLen
                ))
            }
            blkIds.append(BlockParamIds(inLen: dLen, outLen: nextLen, upConvT: upConvT, upInLen: upInLen, units: uIds))
            dLen = nextLen
        }

        let outHistFrames = outConvSlot?.inFrames ?? 0
        let outPad = outputConv.kernelSize - 1
        let pOutConv = pushConv(outHistFrames + dLen, dLen, outputConv, padLeft: outPad - outHistFrames, histLen: outHistFrames, clampUnit: true)

        let slotStride = 64
        let convParamBytes = max(slotStride, convParams.count * slotStride)
        let convTParamBytes = max(slotStride, convTParams.count * slotStride)
        let dwParamBytes = max(slotStride, dwParams.count * slotStride)
        let linParamBytes = max(slotStride, linParams.count * slotStride)
        let normParamBytes = max(slotStride, normParams.count * slotStride)
        let dimsParamBytes = max(slotStride, dimsParams.count * slotStride)
        let countParamBytes = max(slotStride, countParams.count * slotStride)
        guard !invalidHistory, incomingIndex == (committed?.saved.count ?? 0) else {
            throw Metal4Error.invalidInput("Mimi causal history layout changed during streaming.")
        }
        let histOutBytes = max(16, histOutByteTotal)
        // The first step starts with no history. Its output already describes the
        // largest subsequent input. Avoid replacing all activations on step two.
        let histInBytes = max(16, histInData.count)

        let codesBuf: any MTLBuffer
        let rvqFirstBuf: any MTLBuffer
        let rvqRestBuf: any MTLBuffer
        let bufA: any MTLBuffer
        let bufB: any MTLBuffer
        let bufC: any MTLBuffer
        let bufD: any MTLBuffer
        let bufE: any MTLBuffer
        let bufF: any MTLBuffer
        let histInBuf: any MTLBuffer
        let histOutBuf: any MTLBuffer
        let rvqParamsBuf: any MTLBuffer
        let ropeParamsBuf: any MTLBuffer
        let sdpaParamsBuf: any MTLBuffer
        let convParamBuf: any MTLBuffer
        let convTParamBuf: any MTLBuffer
        let dwParamBuf: any MTLBuffer
        let linParamBuf: any MTLBuffer
        let normParamBuf: any MTLBuffer
        let dimsParamBuf: any MTLBuffer
        let countParamBuf: any MTLBuffer

        if state != nil && T <= Self.maxPooledStreamingFrames {
            let pool = try acquireStreamingScratchPool(
                frames: T,
                actBytes: actBytes,
                codesBytes: codesBytes,
                rvqBytes: rvqBytes,
                deBytes: deBytes,
                fBytes: fBytes,
                histInBytes: max(histInBytes, histOutBytes),
                histOutBytes: histOutBytes,
                convParamBytes: convParamBytes,
                convTParamBytes: convTParamBytes,
                dwParamBytes: dwParamBytes,
                linParamBytes: linParamBytes,
                normParamBytes: normParamBytes,
                dimsParamBytes: dimsParamBytes,
                countParamBytes: countParamBytes
            )
            codesBuf = pool.codesBuf
            rvqFirstBuf = pool.rvqFirstBuf
            rvqRestBuf = pool.rvqRestBuf
            bufA = pool.bufA
            bufB = pool.bufB
            bufC = pool.bufC
            bufD = pool.bufD
            bufE = pool.bufE
            bufF = pool.bufF
            if let previous = committed?.buffer {
                histInBuf = previous
                if previous === pool.histOutBuf {
                    histOutBuf = pool.histInBuf
                } else {
                    histOutBuf = pool.histOutBuf
                    // Pool growth detaches the previous residency. A large
                    // unpooled predecessor also needs temporary residency.
                    if previous !== pool.histInBuf { tempBuffers.append(previous) }
                }
            } else {
                histInBuf = pool.histInBuf
                histOutBuf = pool.histOutBuf
            }
            rvqParamsBuf = pool.rvqParamsBuf
            ropeParamsBuf = pool.ropeParamsBuf
            sdpaParamsBuf = pool.sdpaParamsBuf
            convParamBuf = pool.convParamBuf
            convTParamBuf = pool.convTParamBuf
            dwParamBuf = pool.dwParamBuf
            linParamBuf = pool.linParamBuf
            normParamBuf = pool.normParamBuf
            dimsParamBuf = pool.dimsParamBuf
            countParamBuf = pool.countParamBuf

            codes.withUnsafeBytes { src in
                if let base = src.baseAddress { _ = unsafe memcpy(codesBuf.contents(), base, src.count) }
            }
            if !histInData.isEmpty {
                unsafe histInData.withUnsafeBytes { src in
                    if let base = src.baseAddress { _ = unsafe memcpy(histInBuf.contents(), base, src.count) }
                }
            }
            writeConstant(rvqParamsVal, into: rvqParamsBuf)
            writeConstant(ropeParamsVal, into: ropeParamsBuf)
            writeConstant(sdpaParamsVal, into: sdpaParamsBuf)
            writeAlignedParams(convParams, into: convParamBuf)
            writeAlignedParams(convTParams, into: convTParamBuf)
            writeAlignedParams(dwParams, into: dwParamBuf)
            writeAlignedParams(linParams, into: linParamBuf)
            writeAlignedParams(normParams, into: normParamBuf)
            writeAlignedParams(dimsParams, into: dimsParamBuf)
            writeAlignedParams(countParams, into: countParamBuf)
            retainedExtra.append(contentsOf: pool.allBuffers)
        } else {
            codesBuf = try runtime.makeSharedBuffer(copying: codes, label: "MimiDec.Codes")
            rvqFirstBuf = try runtime.makeSharedBuffer(byteCount: rvqBytes, label: "MimiDec.RVQ0")
            rvqRestBuf = try runtime.makeSharedBuffer(byteCount: rvqBytes, label: "MimiDec.RVQR")
            bufA = try runtime.makeSharedBuffer(byteCount: actBytes, label: "MimiDec.ActA")
            bufB = try runtime.makeSharedBuffer(byteCount: actBytes, label: "MimiDec.ActB")
            bufC = try runtime.makeSharedBuffer(byteCount: actBytes, label: "MimiDec.ActC")
            bufD = try runtime.makeSharedBuffer(byteCount: deBytes, label: "MimiDec.ActD")
            bufE = try runtime.makeSharedBuffer(byteCount: deBytes, label: "MimiDec.ActE")
            bufF = try runtime.makeSharedBuffer(byteCount: fBytes, label: "MimiDec.ActF")
            histInBuf = try committed?.buffer ?? runtime.makeSharedBuffer(byteCount: histInBytes, label: "MimiDec.HistIn")
            if !histInData.isEmpty {
                unsafe histInData.withUnsafeBytes { src in
                    if let base = src.baseAddress { _ = unsafe memcpy(histInBuf.contents(), base, src.count) }
                }
            }
            histOutBuf = try runtime.makeSharedBuffer(byteCount: histOutBytes, label: "MimiDec.HistOut")
            rvqParamsBuf = try runtime.makeConstantBuffer(rvqParamsVal, label: "MimiDec.RVQParams")
            ropeParamsBuf = try runtime.makeConstantBuffer(ropeParamsVal, label: "MimiDec.RoPEParams")
            sdpaParamsBuf = try runtime.makeConstantBuffer(sdpaParamsVal, label: "MimiDec.SDPAParams")
            convParamBuf = try makeAlignedParamsBuffer(convParams, label: "MimiDec.ConvP")
            convTParamBuf = try makeAlignedParamsBuffer(convTParams, label: "MimiDec.ConvTP")
            dwParamBuf = try makeAlignedParamsBuffer(dwParams, label: "MimiDec.DWP")
            linParamBuf = try makeAlignedParamsBuffer(linParams, label: "MimiDec.LinP")
            normParamBuf = try makeAlignedParamsBuffer(normParams, label: "MimiDec.NormP")
            dimsParamBuf = try makeAlignedParamsBuffer(dimsParams, label: "MimiDec.DimsP")
            countParamBuf = try makeAlignedParamsBuffer(countParams, label: "MimiDec.CountP")
            tempBuffers.append(contentsOf: [
                codesBuf, rvqFirstBuf, rvqRestBuf,
                bufA, bufB, bufC, bufD, bufE, bufF,
                histInBuf, histOutBuf,
                rvqParamsBuf, ropeParamsBuf, sdpaParamsBuf,
                convParamBuf, convTParamBuf, dwParamBuf, linParamBuf,
                normParamBuf, dimsParamBuf, countParamBuf,
            ])
        }

        // Track actual saved frame count for each history slot when streaming.
        var savedHistFrames: [(slot: HistorySlot, actualSaved: Int)] = []

        // Helper closures for single-command-buffer encoding.
        // Eight streaming frames expand to 32 rows in the second upsampler.
        // Only the measured projections at that width benefit. A 16-frame
        // chunk also hits 32 rows earlier, but did not win in complete steps.
        let useTiledTail = tuneEightFrameSteps && T == 8 && state != nil && cfg.slidingWindow == nil
            && cfg.latentDim == 1_024 && cfg.decoderDim == 1_536 && cfg.totalUpsample == 1_920
            && cfg.upsamplingRatios == [2, 2]
        func encLin(
            _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer, w: LinearWeights, outBuf: any MTLBuffer,
            resBuf: any MTLBuffer? = nil, rows: Int, pIdx: Int
        ) {
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(w.weightAddr, index: 1)
            args.setAddress(w.hasBias ? w.biasAddr : outBuf.gpuAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress((resBuf ?? outBuf).gpuAddress, index: 4)
            args.setAddress(linParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 5)
            let tiled = useTiledTail && rows == 32 && w.inFeatures == 1_024 && w.outFeatures == 4_096
            if let naxPipe = linearNaxPipe, !tiled, rows >= 32 && w.inFeatures >= 64 && w.outFeatures >= 64 {
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outFeatures + 63) / 64, height: (rows + 63) / 64, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            } else {
                encoder.setComputePipelineState(linearPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outFeatures + 31) / 32, height: (rows + 31) / 32, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }
        }

        func histAddr(for slot: HistorySlot?, fallback: any MTLBuffer) -> UInt64 {
            if let slot, slot.inFrames > 0 {
                return histInBuf.gpuAddress + UInt64(slot.inOffsetBytes)
            }
            return fallback.gpuAddress
        }

        func encConv(
            _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer, histSlot: HistorySlot? = nil, w: ConvWeights, outBuf: any MTLBuffer,
            resBuf: any MTLBuffer? = nil, postSnake: SnakeWeights? = nil, outLen: Int, pIdx: Int
        ) {
            let hAddr = histAddr(for: histSlot, fallback: inBuf)
            if w.inChannels == 96 && w.outChannels == 1 && w.kernelSize == 7 &&
                w.stride == 1 && w.dilation == 1 && resBuf == nil && postSnake == nil {
                args.setAddress(inBuf.gpuAddress, index: 0)
                args.setAddress(w.weightAddr, index: 1)
                args.setAddress(w.hasBias ? w.biasAddr : outBuf.gpuAddress, index: 2)
                args.setAddress(outBuf.gpuAddress, index: 3)
                args.setAddress(convParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 4)
                args.setAddress(hAddr, index: 5)
                encoder.setComputePipelineState(conv1dOutput96Pipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outLen - 1) / outputTileSamples + 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
                return
            }
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(w.weightAddr, index: 1)
            args.setAddress(w.hasBias ? w.biasAddr : outBuf.gpuAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress((resBuf ?? outBuf).gpuAddress, index: 4)
            args.setAddress(convParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 5)
            let snakeAddr = postSnake.map { snakeTableBuf.gpuAddress + UInt64($0.tableByteOffset) } ?? outBuf.gpuAddress
            args.setAddress(snakeAddr, index: 6)
            args.setAddress(hAddr, index: 7)
            let tiled = useTiledTail && outLen == 32 && w.inChannels == 1_024 && w.outChannels == 1_536
                && w.kernelSize == 7 && w.dilation == 1 && w.stride == 1 && postSnake != nil
            if let naxPipe = conv1dNaxPipe, !tiled, outLen >= 32 && w.inChannels >= 64 && w.outChannels >= 64 {
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outChannels + 63) / 64, height: (outLen + 63) / 64, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            } else if w.inChannels >= 16 && w.outChannels >= 16 {
                encoder.setComputePipelineState(conv1dTiledPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outChannels + 31) / 32, height: (outLen + 31) / 32, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            } else {
                let total = outLen * w.outChannels
                encoder.setComputePipelineState(conv1d1DPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (total + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }
        }

        func encConvT(
            _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer, histSlot: HistorySlot? = nil, w: ConvWeights, outBuf: any MTLBuffer,
            outLen: Int, dropLeft: Int, pIdx: Int
        ) {
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(w.weightAddr, index: 1)
            args.setAddress(w.hasBias ? w.biasAddr : outBuf.gpuAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress(convTParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 4)
            args.setAddress(histAddr(for: histSlot, fallback: inBuf), index: 5)
            let qCount = (outLen + dropLeft + w.stride - 1) / w.stride
            // An incoming overlap extends the phase grid to 33. Keep NAX there.
            let tiled = useTiledTail && qCount == 32 && dropLeft == 0 && w.inChannels == 1_536
                && w.outChannels == 768 && w.kernelSize == 16 && w.stride == 8
            if let naxPipe = convT1dNaxPipe, !tiled, qCount >= 32 && w.inChannels >= 64 && w.outChannels >= 64 {
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outChannels + 63) / 64, height: (qCount + 63) / 64, depth: w.stride),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            } else {
                encoder.setComputePipelineState(convT1dPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (w.outChannels + 31) / 32, height: (qCount + 31) / 32, depth: w.stride),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }
        }

        func encSnake(
            _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer, snake: SnakeWeights, outBuf: any MTLBuffer,
            frames: Int, dimsIdx: Int
        ) {
            let total = frames * snake.channels
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(snakeTableBuf.gpuAddress + UInt64(snake.tableByteOffset), index: 1)
            args.setAddress(outBuf.gpuAddress, index: 2)
            args.setAddress(dimsParamBuf.gpuAddress + UInt64(dimsIdx * slotStride), index: 3)
            encoder.setComputePipelineState(snakePipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (total + 255) / 256, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        // Copies ONLY the trailing `saveCount` causal history frames into `histOutBuf`, running
        // concurrently with the consumer conv kernel (zero full-tensor copy, zero extra barriers!).
        func saveTailOnly(
            _ encoder: any MTL4ComputeCommandEncoder,
            srcBuf: any MTLBuffer,
            newFrames: Int,
            slot: HistorySlot
        ) {
            let rowBytes = slot.channels * 4
            let totalFrames = slot.inFrames + newFrames
            let saveCount = min(slot.saveFrames, totalFrames)
            if saveCount > 0 {
                let fromNew = min(saveCount, newFrames)
                let fromHist = saveCount - fromNew
                if fromHist > 0 {
                    encoder.copy(
                        sourceBuffer: histInBuf,
                        sourceOffset: slot.inOffsetBytes + (slot.inFrames - fromHist) * rowBytes,
                        destinationBuffer: histOutBuf,
                        destinationOffset: slot.outOffsetBytes,
                        size: fromHist * rowBytes
                    )
                }
                if fromNew > 0 {
                    encoder.copy(
                        sourceBuffer: srcBuf,
                        sourceOffset: (newFrames - fromNew) * rowBytes,
                        destinationBuffer: histOutBuf,
                        destinationOffset: slot.outOffsetBytes + fromHist * rowBytes,
                        size: fromNew * rowBytes
                    )
                }
            }
            savedHistFrames.append((slot, saveCount))
        }

        var finalWavBuf: any MTLBuffer = bufB
        if state != nil && kvRingCap > 0 && totalKVFrames > kvRingCap {
            didSubmitRingWrite = true
        }

        let ticket = try runtime.submitAsync(temporaryBuffers: tempBuffers, retainedBuffers: retainedExtra, phase: .mimi) { encoder, args in
            // --- Stage 1: Split-RVQ decode -> bufA [T, 512] ---
            args.setAddress(codesBuf.gpuAddress, index: 0)
            args.setAddress(rvqRefsBuf.gpuAddress, index: 1)
            args.setAddress(rvqFirstBuf.gpuAddress, index: 2)
            args.setAddress(rvqRestBuf.gpuAddress, index: 3)
            args.setAddress(rvqParamsBuf.gpuAddress, index: 4)
            encoder.setComputePipelineState(rvqDecodePipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (cfg.codebookDim + 15) / 16, height: (T + 15) / 16, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encLin(encoder, args, inBuf: rvqFirstBuf, w: rvqFirstOutProj, outBuf: bufA, rows: T, pIdx: pRvqFirst)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encLin(encoder, args, inBuf: rvqRestBuf, w: rvqRestOutProj, outBuf: bufA, resBuf: bufA, rows: T, pIdx: pRvqRest)

            // --- Stage 2: pre_conv (512 -> 1024, k=3 causal) -> bufB [T, 1024] ---
            // `pendingBlit` tracks any concurrent tail-save blit reading the prior stage's input buffer
            // so the next barrier always drains `.blit` before any dispatch overwrites that buffer.
            var pendingBlit = false
            func syncBarrier(_ before: MTLStages = .dispatch) {
                let after: MTLStages = pendingBlit ? [.dispatch, .blit] : .dispatch
                encoder.barrier(afterEncoderStages: after, beforeEncoderStages: before, visibilityOptions: .device)
                pendingBlit = false
            }

            syncBarrier(preConvSlot != nil ? [.dispatch, .blit] : .dispatch)
            if let slot = preConvSlot {
                saveTailOnly(encoder, srcBuf: bufA, newFrames: T, slot: slot)
                pendingBlit = true
            }
            encConv(encoder, args, inBuf: bufA, histSlot: preConvSlot, w: preConv, outBuf: bufB, outLen: T, pIdx: pPreConv)

            // --- Stage 3: PreTransformer (1024 -> 512 -> 8 layers -> 1024) -> bufA [T, 1024] ---
            syncBarrier()
            encLin(encoder, args, inBuf: bufB, w: tfInputProj, outBuf: bufA, rows: T, pIdx: pTfIn)

            for (lIdx, layer) in tfLayers.enumerated() {
                let ids = tfIds[lIdx]
                // input_layernorm: bufA -> bufB
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(bufA.gpuAddress, index: 0)
                args.setAddress(layer.inputNormAddr, index: 1)
                args.setAddress(bufB.gpuAddress, index: 2)
                args.setAddress(normParamBuf.gpuAddress + UInt64(pTfRms * slotStride), index: 3)
                encoder.setComputePipelineState(rmsNormPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: T, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // q/k/v projections (independent): bufB -> bufD(Q), bufE(K), bufF(V)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: bufB, w: layer.qProj, outBuf: bufD, rows: T, pIdx: ids.q)
                encLin(encoder, args, inBuf: bufB, w: layer.kProj, outBuf: bufE, rows: T, pIdx: ids.k)
                encLin(encoder, args, inBuf: bufB, w: layer.vProj, outBuf: bufF, rows: T, pIdx: ids.v)

                // RoPE + KV write: bufD(in-place Q), bufE -> kCaches[lIdx], bufF -> vCaches[lIdx]
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(bufD.gpuAddress, index: 0)
                args.setAddress(bufE.gpuAddress, index: 1)
                args.setAddress(bufF.gpuAddress, index: 2)
                args.setAddress(kCaches[lIdx].gpuAddress, index: 3)
                args.setAddress(vCaches[lIdx].gpuAddress, index: 4)
                args.setAddress(ropeParamsBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(ropeKVWritePipe)
                encoder.setArgumentTable(args)
                let halfHead = cfg.headDim / 2
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (halfHead + 15) / 16, height: cfg.numAttentionHeads, depth: T),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 1, depth: 1)
                )

                // Online-softmax causal/window SDPA: bufD + KV -> bufC
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(bufD.gpuAddress, index: 0)
                args.setAddress(kCaches[lIdx].gpuAddress, index: 1)
                args.setAddress(vCaches[lIdx].gpuAddress, index: 2)
                args.setAddress(bufC.gpuAddress, index: 3)
                args.setAddress(sdpaParamsBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(sdpaPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: cfg.numAttentionHeads, height: T, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )

                // o_proj: bufC -> bufB, then LayerScale + residual into bufA
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: bufC, w: layer.oProj, outBuf: bufB, rows: T, pIdx: ids.o)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                let tfTotal = T * cfg.hiddenSize
                args.setAddress(bufB.gpuAddress, index: 0)
                args.setAddress(layer.attnScaleAddr, index: 1)
                args.setAddress(bufA.gpuAddress, index: 2)
                args.setAddress(dimsParamBuf.gpuAddress + UInt64(pTfScaleDims * slotStride), index: 3)
                encoder.setComputePipelineState(scaleAddResPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (tfTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // post_attention_layernorm: bufA -> bufB
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(bufA.gpuAddress, index: 0)
                args.setAddress(layer.postNormAddr, index: 1)
                args.setAddress(bufB.gpuAddress, index: 2)
                args.setAddress(normParamBuf.gpuAddress + UInt64(pTfRms * slotStride), index: 3)
                encoder.setComputePipelineState(rmsNormPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: T, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // SwiGLU MLP: gate -> bufD, up -> bufE, silu(gate)*up -> bufC, down -> bufB
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: bufB, w: layer.gateProj, outBuf: bufD, rows: T, pIdx: ids.gate)
                encLin(encoder, args, inBuf: bufB, w: layer.upProj, outBuf: bufE, rows: T, pIdx: ids.up)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                let mlpElems = T * cfg.intermediateSize
                args.setAddress(bufD.gpuAddress, index: 0)
                args.setAddress(bufE.gpuAddress, index: 1)
                args.setAddress(bufC.gpuAddress, index: 2)
                args.setAddress(countParamBuf.gpuAddress + UInt64(pTfSwigluCount * slotStride), index: 3)
                encoder.setComputePipelineState(swigluPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (mlpElems + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: bufC, w: layer.downProj, outBuf: bufB, rows: T, pIdx: ids.down)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(bufB.gpuAddress, index: 0)
                args.setAddress(layer.mlpScaleAddr, index: 1)
                args.setAddress(bufA.gpuAddress, index: 2)
                args.setAddress(dimsParamBuf.gpuAddress + UInt64(pTfScaleDims * slotStride), index: 3)
                encoder.setComputePipelineState(scaleAddResPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (tfTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }

            // Final transformer norm + output_proj: bufA -> bufB -> bufA [T, 1024]
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(bufA.gpuAddress, index: 0)
            args.setAddress(tfNormAddr, index: 1)
            args.setAddress(bufB.gpuAddress, index: 2)
            args.setAddress(normParamBuf.gpuAddress + UInt64(pTfRms * slotStride), index: 3)
            encoder.setComputePipelineState(rmsNormPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: T, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encLin(encoder, args, inBuf: bufB, w: tfOutputProj, outBuf: bufA, rows: T, pIdx: pTfOut)

            // --- Stage 4: Upsample stages (ConvTranspose2x + ConvNeXt), ping-ponging curBuf/altBuf with zero blits ---
            var curBuf: any MTLBuffer = bufA
            var altBuf: any MTLBuffer = bufB
            for (idx, st) in upsampleStages.enumerated() {
                let ids = upIds[idx]
                // ConvTranspose1d (k=2, stride=2): curBuf -> altBuf (altBuf holds ConvNeXt residual!)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encConvT(encoder, args, inBuf: curBuf, w: st.convT, outBuf: altBuf, outLen: ids.lenOut, dropLeft: 0, pIdx: ids.convT)

                // ConvNeXt dwconv (k=7 causal): altBuf (+ direct histInBuf) -> curBuf
                let dwSlot: HistorySlot? = (state != nil) ? upDWSlots[idx] : nil
                syncBarrier(dwSlot != nil ? [.dispatch, .blit] : .dispatch)
                if let slot = dwSlot {
                    saveTailOnly(encoder, srcBuf: altBuf, newFrames: ids.lenOut, slot: slot)
                    pendingBlit = true
                }
                args.setAddress(altBuf.gpuAddress, index: 0)
                args.setAddress(st.dwConv.weightAddr, index: 1)
                args.setAddress(st.dwConv.biasAddr, index: 2)
                args.setAddress(curBuf.gpuAddress, index: 3)
                args.setAddress(dwParamBuf.gpuAddress + UInt64(ids.dw * slotStride), index: 4)
                args.setAddress(histAddr(for: dwSlot, fallback: altBuf), index: 5)
                encoder.setComputePipelineState(dwConvPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (cfg.latentDim + 15) / 16, height: (ids.lenOut + 15) / 16, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
                )

                // LayerNorm: curBuf -> bufC (altBuf still holds ConvNeXt residual!)
                syncBarrier()
                args.setAddress(curBuf.gpuAddress, index: 0)
                args.setAddress(st.normWeightAddr, index: 1)
                args.setAddress(st.normBiasAddr, index: 2)
                args.setAddress(bufC.gpuAddress, index: 3)
                args.setAddress(normParamBuf.gpuAddress + UInt64(ids.ln * slotStride), index: 4)
                encoder.setComputePipelineState(layerNormPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: ids.lenOut, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // pwconv1 + GELU: bufC -> curBuf [lenOut, 4096]
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: bufC, w: st.pwConv1, outBuf: curBuf, rows: ids.lenOut, pIdx: ids.pw1)

                // pwconv2: curBuf -> bufC [lenOut, 1024]
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: curBuf, w: st.pwConv2, outBuf: bufC, rows: ids.lenOut, pIdx: ids.pw2)

                // gamma * bufC + altBuf -> altBuf, then swap (curBuf, altBuf) with zero buffer copy.
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                let cTotal = ids.lenOut * cfg.latentDim
                args.setAddress(bufC.gpuAddress, index: 0)
                args.setAddress(st.gammaAddr, index: 1)
                args.setAddress(altBuf.gpuAddress, index: 2)
                args.setAddress(dimsParamBuf.gpuAddress + UInt64(ids.gammaDims * slotStride), index: 3)
                encoder.setComputePipelineState(scaleAddResPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (cTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
                swap(&curBuf, &altBuf)
            }

            // --- Stage 5: Decoder InitialConv -> 4 DecoderBlocks -> OutputSnake -> OutputConv ---
            syncBarrier(initConvSlot != nil ? [.dispatch, .blit] : .dispatch)
            if let slot = initConvSlot {
                saveTailOnly(encoder, srcBuf: curBuf, newFrames: upFinalLen, slot: slot)
                pendingBlit = true
            }
            let firstSnake = decoderBlocks.first?.preSnake ?? outputSnake
            encConv(encoder, args, inBuf: curBuf, histSlot: initConvSlot, w: initConv, outBuf: altBuf, postSnake: firstSnake, outLen: upFinalLen, pIdx: pInitConv)
            // liveBuf holds the SnakeBeta-activated input for block 0 (or outputConv if no blocks).
            var liveBuf: any MTLBuffer = altBuf
            var scratchBuf: any MTLBuffer = curBuf

            for (bIdx, blk) in decoderBlocks.enumerated() {
                let ids = blkIds[bIdx]
                // 1. Upsample ConvTranspose1d (preSnake already fused into prior conv epilogue!)
                let upSlot: HistorySlot? = (state != nil) ? blockUpSlots[bIdx] : nil
                let dropLeft = (upSlot?.inFrames ?? 0) * blk.upsample.stride
                syncBarrier(upSlot != nil ? [.dispatch, .blit] : .dispatch)
                if let slot = upSlot {
                    saveTailOnly(encoder, srcBuf: liveBuf, newFrames: ids.inLen, slot: slot)
                    pendingBlit = true
                }
                encConvT(encoder, args, inBuf: liveBuf, histSlot: upSlot, w: blk.upsample, outBuf: scratchBuf, outLen: ids.outLen, dropLeft: dropLeft, pIdx: ids.upConvT)
                swap(&liveBuf, &scratchBuf)

                // 2. Three ResidualUnits (dilations 1, 3, 9): unactivated residual stays in liveBuf.
                for (uIdx, unit) in blk.resUnits.enumerated() {
                    let uIds = ids.units[uIdx]
                    // act1 (precomputed SnakeBeta): liveBuf -> scratchBuf
                    syncBarrier()
                    encSnake(encoder, args, inBuf: liveBuf, snake: unit.act1, outBuf: scratchBuf, frames: ids.outLen, dimsIdx: uIds.act1Dims)

                    // conv1 (k=7 dilated causal) + fused act2 SnakeBeta epilogue: scratchBuf -> bufC
                    let c1Slot: HistorySlot? = (state != nil) ? blockResSlots[bIdx][uIdx] : nil
                    syncBarrier(c1Slot != nil ? [.dispatch, .blit] : .dispatch)
                    if let slot = c1Slot {
                        saveTailOnly(encoder, srcBuf: scratchBuf, newFrames: ids.outLen, slot: slot)
                        pendingBlit = true
                    }
                    encConv(encoder, args, inBuf: scratchBuf, histSlot: c1Slot, w: unit.conv1, outBuf: bufC, postSnake: unit.act2, outLen: ids.outLen, pIdx: uIds.conv1)

                    // conv2 (k=1 + residual liveBuf -> liveBuf); on last ResUnit fuse next block's preSnake (or outputSnake).
                    let trailingSnake: SnakeWeights? = (uIdx == blk.resUnits.count - 1)
                        ? ((bIdx + 1 < decoderBlocks.count) ? decoderBlocks[bIdx + 1].preSnake : outputSnake)
                        : nil
                    syncBarrier()
                    encConv(encoder, args, inBuf: bufC, w: unit.conv2, outBuf: liveBuf, resBuf: liveBuf, postSnake: trailingSnake, outLen: ids.outLen, pIdx: uIds.conv2)
                }
            }

            // Final OutputConv (96 -> 1, k=7 causal + clamp[-1, 1]; outputSnake already fused into last conv2!)
            syncBarrier(outConvSlot != nil ? [.dispatch, .blit] : .dispatch)
            if let slot = outConvSlot {
                saveTailOnly(encoder, srcBuf: liveBuf, newFrames: finalSamples, slot: slot)
                pendingBlit = true
            }
            encConv(encoder, args, inBuf: liveBuf, histSlot: outConvSlot, w: outputConv, outBuf: scratchBuf, outLen: finalSamples, pIdx: pOutConv)
            finalWavBuf = scratchBuf
        }
        lastSubmittedEvent = ticket.eventValue
        return SubmittedForward(
            ticket: ticket,
            finalWavBuf: finalWavBuf,
            finalSamples: finalSamples,
            histOutBuf: histOutBuf,
            savedHistFrames: savedHistFrames,
            totalKVFrames: totalKVFrames,
            state: state
        )
    }

    private func completeForward(_ submitted: SubmittedForward) throws -> [Float] {
        try runtime.waitForSubmission(submitted.ticket)
        try runtime.requireNotPoisoned()

        let finalSamples = submitted.finalSamples
        var result = [Float](repeating: 0, count: finalSamples)
        let ptr = unsafe submitted.finalWavBuf.contents().bindMemory(to: Float.self, capacity: finalSamples)
        result.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, ptr, finalSamples * 4)
            }
        }
        // Fail closed BEFORE mutating streaming state so a non-finite fault never corrupts histories.
        guard result.allSatisfy(\.isFinite) else {
            throw Metal4Error.gpuExecutionFailed("Mimi decoder produced non-finite waveform samples.")
        }

        // Persist updated streaming histories & KV offset ONLY after GPU execution & finite check succeed.
        if let state = submitted.state {
            state.transformerOffset = submitted.totalKVFrames
            let history = CommittedHistory(buffer: submitted.histOutBuf, saved: submitted.savedHistFrames)
            if keepsHistoryOnGPU {
                if state.committedHistory == nil {
                    // The snapshot upload has finished. Drop the old CPU
                    // references while keeping the shape expected by the planner.
                    state.preConvHist = []
                    for i in state.upsampleDWHists.indices { state.upsampleDWHists[i] = [] }
                    state.initConvHist = []
                    for i in state.blockUpsampleContexts.indices {
                        state.blockUpsampleContexts[i] = []
                        for unit in state.blockResConv1Hists[i].indices { state.blockResConv1Hists[i][unit] = [] }
                    }
                    state.outConvHist = []
                }
                state.committedHistory = history
            } else {
                state.committedHistory = nil
                exportHistory(history, into: state)
            }
        }
        return result
    }

    private func exportHistory(_ history: CommittedHistory, into state: StreamingState) {
        let histBase = unsafe history.buffer.contents()
        let savedHistFrames = history.saved
        func readSaved(_ idx: Int) -> [Float] {
            let entry = savedHistFrames[idx]
            let count = entry.actualSaved * entry.slot.channels
            guard count > 0 else { return [] }
            var arr = [Float](repeating: 0, count: count)
            arr.withUnsafeMutableBytes { dst in
                if let base = dst.baseAddress {
                    _ = unsafe memcpy(base, histBase.advanced(by: entry.slot.outOffsetBytes), count * 4)
                }
            }
            return arr
        }
        var cursor = 0
        state.preConvHist = readSaved(cursor); cursor += 1
        for i in 0 ..< upsampleStages.count {
            state.upsampleDWHists[i] = readSaved(cursor); cursor += 1
        }
        state.initConvHist = readSaved(cursor); cursor += 1
        for bIdx in 0 ..< decoderBlocks.count {
            state.blockUpsampleContexts[bIdx] = readSaved(cursor); cursor += 1
            for uIdx in 0 ..< decoderBlocks[bIdx].resUnits.count {
                state.blockResConv1Hists[bIdx][uIdx] = readSaved(cursor); cursor += 1
            }
        }
        state.outConvHist = readSaved(cursor)
    }

    private func acquireStreamingScratchPool(
        frames: Int,
        actBytes: Int,
        codesBytes: Int,
        rvqBytes: Int,
        deBytes: Int,
        fBytes: Int,
        histInBytes: Int,
        histOutBytes: Int,
        convParamBytes: Int,
        convTParamBytes: Int,
        dwParamBytes: Int,
        linParamBytes: Int,
        normParamBytes: Int,
        dimsParamBytes: Int,
        countParamBytes: Int
    ) throws -> StreamingScratchPool {
        if let existing = streamingScratchPool,
           existing.canFit(
            actBytes: actBytes,
            codesBytes: codesBytes,
            rvqBytes: rvqBytes,
            deBytes: deBytes,
            fBytes: fBytes,
            histInBytes: histInBytes,
            histOutBytes: histOutBytes,
            convParamBytes: convParamBytes,
            convTParamBytes: convTParamBytes,
            dwParamBytes: dwParamBytes,
            linParamBytes: linParamBytes,
            normParamBytes: normParamBytes,
            dimsParamBytes: dimsParamBytes,
            countParamBytes: countParamBytes
           ) {
            return existing
        }
        let prev = streamingScratchPool
        let newPool = try StreamingScratchPool(
            runtime: runtime,
            actBytes: max(actBytes, prev?.actBytes ?? 0),
            codesBytes: max(codesBytes, prev?.codesBytes ?? 0),
            rvqBytes: max(rvqBytes, prev?.rvqBytes ?? 0),
            deBytes: max(deBytes, prev?.deBytes ?? 0),
            fBytes: max(fBytes, prev?.fBytes ?? 0),
            histInBytes: max(histInBytes, prev?.histInBytes ?? 0),
            histOutBytes: max(histOutBytes, prev?.histOutBytes ?? 0),
            convParamBytes: max(convParamBytes, prev?.convParamBytes ?? 0),
            convTParamBytes: max(convTParamBytes, prev?.convTParamBytes ?? 0),
            dwParamBytes: max(dwParamBytes, prev?.dwParamBytes ?? 0),
            linParamBytes: max(linParamBytes, prev?.linParamBytes ?? 0),
            normParamBytes: max(normParamBytes, prev?.normParamBytes ?? 0),
            dimsParamBytes: max(dimsParamBytes, prev?.dimsParamBytes ?? 0),
            countParamBytes: max(countParamBytes, prev?.countParamBytes ?? 0)
        )
        runtime.attachResidencySet(newPool.residencySet)
        if let prev {
            runtime.detachResidencySet(prev.residencySet)
        }
        streamingScratchPool = newPool
        historyPlan?.observe?("decoderNewBytes", frames, streamingScratchBytes)
        return newPool
    }

    private func writeConstant<T: BitwiseCopyable>(_ value: T, into buf: any MTLBuffer) {
        precondition(MemoryLayout<T>.stride <= buf.length)
        withUnsafeBytes(of: value) { src in
            if let srcBase = src.baseAddress {
                _ = unsafe memcpy(buf.contents(), srcBase, src.count)
            }
        }
    }

    private func writeAlignedParams<T: BitwiseCopyable>(_ items: [T], into buf: any MTLBuffer) {
        let slotSize = 64
        precondition(MemoryLayout<T>.stride <= slotSize)
        precondition(items.count * slotSize <= buf.length)
        let base = unsafe buf.contents()
        for (i, item) in items.enumerated() {
            withUnsafeBytes(of: item) { src in
                if let srcBase = src.baseAddress {
                    _ = unsafe memcpy(base.advanced(by: i * slotSize), srcBase, src.count)
                }
            }
        }
    }

    private func makeAlignedParamsBuffer<T: BitwiseCopyable>(_ items: [T], label: String) throws -> any MTLBuffer {
        let slotSize = 64
        precondition(MemoryLayout<T>.stride <= slotSize)
        let buf = try runtime.makeSharedBuffer(byteCount: max(slotSize, items.count * slotSize), label: label)
        writeAlignedParams(items, into: buf)
        return buf
    }
}
