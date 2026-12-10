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
        fileprivate let kCacheData: [[Float]]
        fileprivate let vCacheData: [[Float]]
        fileprivate let preConvHist: [Float]
        fileprivate let upsampleDWHists: [[Float]]
        fileprivate let initConvHist: [Float]
        fileprivate let blockUpsampleContexts: [[Float]]
        fileprivate let blockResConv1Hists: [[[Float]]]
        fileprivate let outConvHist: [Float]

        /// Estimated dirty CPU heap footprint of this snapshot in bytes.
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
    }

    private struct MimiDWConv1dParams {
        var inLen: UInt32
        var outLen: UInt32
        var channels: UInt32
        var kernelSize: UInt32
        var padLeft: UInt32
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

    private struct LinearWeights {
        let weightAddr: UInt64
        let biasAddr: UInt64 // 0 when hasBias == false
        let inFeatures: Int
        let outFeatures: Int
        var hasBias: Bool { biasAddr != 0 }
    }

    private struct ConvWeights {
        let weightAddr: UInt64
        let biasAddr: UInt64
        let inChannels: Int
        let outChannels: Int
        let kernelSize: Int
        let stride: Int
        let dilation: Int
        var hasBias: Bool { biasAddr != 0 }
    }

    private struct SnakeWeights {
        let alphaAddr: UInt64
        let betaAddr: UInt64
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

    private final class StreamingState {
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

        init(upsampleCount: Int, blockCount: Int) {
            self.upsampleDWHists = Array(repeating: [], count: upsampleCount)
            self.blockUpsampleContexts = Array(repeating: [], count: blockCount)
            self.blockResConv1Hists = Array(repeating: Array(repeating: [], count: 3), count: blockCount)
        }
    }

    public let configuration: Configuration
    public private(set) var isHibernated: Bool = false

    private let runtime: Metal4Runtime
    private let mapped: MappedSafetensors
    private let rvqRefsBuf: any MTLBuffer
    private let persistentBuffers: [any MTLBuffer]
    private let residencySet: any MTLResidencySet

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
    private let conv1dTiledPipe: any MTLComputePipelineState
    private let conv1d1DPipe: any MTLComputePipelineState
    private let convT1dPipe: any MTLComputePipelineState
    private let dwConvPipe: any MTLComputePipelineState
    private let snakePipe: any MTLComputePipelineState
    private let rmsNormPipe: any MTLComputePipelineState
    private let layerNormPipe: any MTLComputePipelineState
    private let scaleAddResPipe: any MTLComputePipelineState
    private let swigluPipe: any MTLComputePipelineState
    private let ropeKVWritePipe: any MTLComputePipelineState
    private let sdpaPipe: any MTLComputePipelineState

    private var streamState: StreamingState?

    public convenience init(
        weightsURL: URL,
        runtime: Metal4Runtime,
        slidingWindow: Int? = nil,
        rmsNormEps: Float = 1e-5,
        ropeTheta: Float = 10_000.0
    ) throws {
        let mapped = try MappedSafetensors(url: weightsURL, device: runtime.device)
        try self.init(
            mapped: mapped,
            runtime: runtime,
            slidingWindow: slidingWindow,
            rmsNormEps: rmsNormEps,
            ropeTheta: ropeTheta
        )
    }

    public init(
        mapped: MappedSafetensors,
        runtime: Metal4Runtime,
        slidingWindow: Int? = nil,
        rmsNormEps: Float = 1e-5,
        ropeTheta: Float = 10_000.0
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
        self.runtime = runtime
        self.mapped = mapped

        self.rvqDecodePipe = try runtime.pipeline(named: "vocello_mimi_rvq_decode_f32")
        self.linearPipe = try runtime.pipeline(named: "vocello_mimi_linear_tiled_f32")
        self.conv1dTiledPipe = try runtime.pipeline(named: "vocello_mimi_conv1d_tiled_f32")
        self.conv1d1DPipe = try runtime.pipeline(named: "vocello_mimi_conv1d_1d_f32")
        self.convT1dPipe = try runtime.pipeline(named: "vocello_mimi_conv_transpose1d_tiled_f32")
        self.dwConvPipe = try runtime.pipeline(named: "vocello_mimi_dwconv1d_f32")
        self.snakePipe = try runtime.pipeline(named: "vocello_mimi_snake_beta_f32")
        self.rmsNormPipe = try runtime.pipeline(named: "vocello_mimi_rmsnorm_f32")
        self.layerNormPipe = try runtime.pipeline(named: "vocello_mimi_layernorm_f32")
        self.scaleAddResPipe = try runtime.pipeline(named: "vocello_mimi_scale_add_residual_f32")
        self.swigluPipe = try runtime.pipeline(named: "vocello_mimi_swiglu_mul_f32")
        self.ropeKVWritePipe = try runtime.pipeline(named: "vocello_mimi_rope_and_kv_write_f32")
        self.sdpaPipe = try runtime.pipeline(named: "vocello_mimi_sdpa_f32")

        let baseAddr = mapped.buffer.gpuAddress

        func requireF32(_ name: String) throws -> (addr: UInt64, shape: [Int]) {
            let v = try mapped.tensor(name)
            guard v.dtype == .f32 else {
                throw Metal4Error.invalidInput("Mimi decoder tensor \(name) must be F32 (got \(v.dtype.rawValue)).")
            }
            guard (v.byteOffset & 3) == 0 else {
                throw Metal4Error.invalidInput("Mimi decoder tensor \(name) offset \(v.byteOffset) is not 4-byte aligned.")
            }
            return (baseAddr + UInt64(v.byteOffset), v.shape)
        }

        func load1D(_ name: String, expected: Int) throws -> UInt64 {
            let (addr, shape) = try requireF32(name)
            guard shape == [expected] else {
                throw Metal4Error.shapeMismatch("\(name): expected [\(expected)], got \(shape)")
            }
            return addr
        }

        func loadLinear(_ prefix: String, inF: Int, outF: Int, hasBias: Bool) throws -> LinearWeights {
            let (wAddr, wShape) = try requireF32("\(prefix).weight")
            // Accept both 2D [outF, inF] and 1x1 conv 3D [outF, inF, 1].
            guard wShape == [outF, inF] || wShape == [outF, inF, 1] else {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected [\(outF), \(inF)], got \(wShape)")
            }
            let bAddr: UInt64 = hasBias ? try load1D("\(prefix).bias", expected: outF) : 0
            return LinearWeights(weightAddr: wAddr, biasAddr: bAddr, inFeatures: inF, outFeatures: outF)
        }

        func loadConv(_ prefix: String, inC: Int, outC: Int, k: Int, stride: Int = 1, dilation: Int = 1, hasBias: Bool = true) throws -> ConvWeights {
            let (wAddr, wShape) = try requireF32("\(prefix).weight")
            guard wShape == [outC, inC, k] else {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected [\(outC), \(inC), \(k)], got \(wShape)")
            }
            let bAddr: UInt64 = hasBias ? try load1D("\(prefix).bias", expected: outC) : 0
            return ConvWeights(weightAddr: wAddr, biasAddr: bAddr, inChannels: inC, outChannels: outC, kernelSize: k, stride: stride, dilation: dilation)
        }

        func loadConvT(_ prefix: String, inC: Int, outC: Int, k: Int, stride: Int, hasBias: Bool = true) throws -> ConvWeights {
            let (wAddr, wShape) = try requireF32("\(prefix).weight")
            guard wShape == [inC, outC, k] else {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected [\(inC), \(outC), \(k)], got \(wShape)")
            }
            let bAddr: UInt64 = hasBias ? try load1D("\(prefix).bias", expected: outC) : 0
            return ConvWeights(weightAddr: wAddr, biasAddr: bAddr, inChannels: inC, outChannels: outC, kernelSize: k, stride: stride, dilation: 1)
        }

        func loadSnake(_ prefix: String, channels: Int) throws -> SnakeWeights {
            SnakeWeights(
                alphaAddr: try load1D("\(prefix).alpha", expected: channels),
                betaAddr: try load1D("\(prefix).beta", expected: channels),
                channels: channels
            )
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
        var rvqRefs: [MimiRVQCodebookRef] = []
        rvqRefs.reserveCapacity(numQuantizers)
        let (fEmb, _) = try requireF32("decoder.quantizer.rvq_first.vq.layers.0._codebook.embedding_sum")
        let fUse = try load1D("decoder.quantizer.rvq_first.vq.layers.0._codebook.cluster_usage", expected: codebookSize)
        rvqRefs.append(MimiRVQCodebookRef(embSumAddr: fEmb, usageAddr: fUse))
        for q in 0 ..< restQuantizerCount {
            let (eAddr, eShape) = try requireF32("decoder.quantizer.rvq_rest.vq.layers.\(q)._codebook.embedding_sum")
            guard eShape == [codebookSize, codebookDim] else {
                throw Metal4Error.shapeMismatch("rvq_rest layer \(q) embedding_sum shape \(eShape)")
            }
            let uAddr = try load1D("decoder.quantizer.rvq_rest.vq.layers.\(q)._codebook.cluster_usage", expected: codebookSize)
            rvqRefs.append(MimiRVQCodebookRef(embSumAddr: eAddr, usageAddr: uAddr))
        }
        self.rvqRefsBuf = try runtime.makeSharedBuffer(copying: rvqRefs, label: "Vocello.MimiDec.RVQRefs")
        self.rvqFirstOutProj = try loadLinear("decoder.quantizer.rvq_first.output_proj", inF: codebookDim, outF: quantizerOutDim, hasBias: false)
        self.rvqRestOutProj = try loadLinear("decoder.quantizer.rvq_rest.output_proj", inF: codebookDim, outF: quantizerOutDim, hasBias: false)

        self.preConv = try loadConv("decoder.pre_conv.conv", inC: quantizerOutDim, outC: latentDim, k: preConvK)
        self.tfInputProj = try loadLinear("decoder.pre_transformer.input_proj", inF: latentDim, outF: hiddenSize, hasBias: true)

        var layers: [TransformerLayerWeights] = []
        layers.reserveCapacity(numTfLayers)
        for i in 0 ..< numTfLayers {
            let p = "decoder.pre_transformer.layers.\(i)"
            layers.append(TransformerLayerWeights(
                inputNormAddr: try load1D("\(p).input_layernorm.weight", expected: hiddenSize),
                qProj: try loadLinear("\(p).self_attn.q_proj", inF: hiddenSize, outF: qkvOutDim, hasBias: false),
                kProj: try loadLinear("\(p).self_attn.k_proj", inF: hiddenSize, outF: qkvOutDim, hasBias: false),
                vProj: try loadLinear("\(p).self_attn.v_proj", inF: hiddenSize, outF: qkvOutDim, hasBias: false),
                oProj: try loadLinear("\(p).self_attn.o_proj", inF: qkvOutDim, outF: hiddenSize, hasBias: false),
                attnScaleAddr: try load1D("\(p).self_attn_layer_scale.scale", expected: hiddenSize),
                postNormAddr: try load1D("\(p).post_attention_layernorm.weight", expected: hiddenSize),
                gateProj: try loadLinear("\(p).mlp.gate_proj", inF: hiddenSize, outF: intermediateSize, hasBias: false),
                upProj: try loadLinear("\(p).mlp.up_proj", inF: hiddenSize, outF: intermediateSize, hasBias: false),
                downProj: try loadLinear("\(p).mlp.down_proj", inF: intermediateSize, outF: hiddenSize, hasBias: false),
                mlpScaleAddr: try load1D("\(p).mlp_layer_scale.scale", expected: hiddenSize)
            ))
        }
        self.tfLayers = layers
        self.tfNormAddr = try load1D("decoder.pre_transformer.norm.weight", expected: hiddenSize)
        self.tfOutputProj = try loadLinear("decoder.pre_transformer.output_proj", inF: hiddenSize, outF: latentDim, hasBias: true)

        // Upsample stages (ConvTranspose + ConvNeXt)
        var upRatios: [Int] = []
        var upStages: [UpsampleStageWeights] = []
        var upIdx = 0
        while mapped.tensors["decoder.upsample.\(upIdx).0.conv.weight"] != nil {
            let (_, ctShape) = try requireF32("decoder.upsample.\(upIdx).0.conv.weight")
            guard ctShape.count == 3, ctShape[0] == latentDim, ctShape[1] == latentDim, ctShape[2] > 0 else {
                throw Metal4Error.shapeMismatch("Invalid upsample.\(upIdx).0.conv.weight shape \(ctShape)")
            }
            let factor = ctShape[2]
            upRatios.append(factor)
            let (dwAddr, dwShape) = try requireF32("decoder.upsample.\(upIdx).1.dwconv.conv.weight")
            guard dwShape.count == 3, dwShape[0] == latentDim, dwShape[1] == 1, dwShape[2] > 0 else {
                throw Metal4Error.shapeMismatch("Invalid upsample.\(upIdx).1.dwconv shape \(dwShape)")
            }
            let dwBias = try load1D("decoder.upsample.\(upIdx).1.dwconv.conv.bias", expected: latentDim)
            let (_, pw1Shape) = try requireF32("decoder.upsample.\(upIdx).1.pwconv1.weight")
            guard pw1Shape.count == 2, pw1Shape[0] > 0, pw1Shape[1] == latentDim else {
                throw Metal4Error.shapeMismatch("Invalid upsample.\(upIdx).1.pwconv1 shape \(pw1Shape)")
            }
            let pwHidden = pw1Shape[0]
            upStages.append(UpsampleStageWeights(
                convT: try loadConvT("decoder.upsample.\(upIdx).0.conv", inC: latentDim, outC: latentDim, k: factor, stride: factor),
                dwConv: ConvWeights(weightAddr: dwAddr, biasAddr: dwBias, inChannels: latentDim, outChannels: latentDim, kernelSize: dwShape[2], stride: 1, dilation: 1),
                normWeightAddr: try load1D("decoder.upsample.\(upIdx).1.norm.weight", expected: latentDim),
                normBiasAddr: try load1D("decoder.upsample.\(upIdx).1.norm.bias", expected: latentDim),
                pwConv1: try loadLinear("decoder.upsample.\(upIdx).1.pwconv1", inF: latentDim, outF: pwHidden, hasBias: true),
                pwConv2: try loadLinear("decoder.upsample.\(upIdx).1.pwconv2", inF: pwHidden, outF: latentDim, hasBias: true),
                gammaAddr: try load1D("decoder.upsample.\(upIdx).1.gamma", expected: latentDim)
            ))
            upIdx += 1
        }
        self.upsampleStages = upStages

        // BigVGAN / SEANet decoder stack
        let (_, initShape) = try requireF32("decoder.decoder.0.conv.weight")
        guard initShape.count == 3, initShape[0] > 0, initShape[1] == latentDim, initShape[2] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid decoder.decoder.0.conv.weight shape \(initShape)")
        }
        let decoderDim = initShape[0] // 1536
        self.initConv = try loadConv("decoder.decoder.0.conv", inC: latentDim, outC: decoderDim, k: initShape[2])

        var decRates: [Int] = []
        var decBlocks: [DecoderBlockWeights] = []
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
            decBlocks.append(DecoderBlockWeights(preSnake: preSnake, upsample: upConv, resUnits: units))
            curDim = nextDim
            bIdx += 1
        }
        self.decoderBlocks = decBlocks
        self.outputSnake = try loadSnake("decoder.decoder.\(bIdx)", channels: curDim)
        let (_, outConvShape) = try requireF32("decoder.decoder.\(bIdx + 1).conv.weight")
        guard outConvShape.count == 3, outConvShape[0] == 1, outConvShape[1] == curDim, outConvShape[2] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid decoder output conv shape \(outConvShape)")
        }
        self.outputConv = try loadConv("decoder.decoder.\(bIdx + 1).conv", inC: curDim, outC: 1, k: outConvShape[2])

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

        self.persistentBuffers = [mapped.buffer, rvqRefsBuf]
        self.residencySet = try runtime.makeResidencySet(buffers: persistentBuffers, label: "Vocello.MimiDec.Residency")
        runtime.attachResidencySet(self.residencySet)
        mapped.retainResidency()
    }

    deinit {
        runtime.drainCompletedSubmissions()
        if let kvRes = streamState?.kvResidency {
            runtime.detachResidencySet(kvRes)
        }
        if !isHibernated {
            runtime.detachResidencySet(residencySet)
            mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        } else {
            mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        }
    }

    /// Releases streaming state, detaches GPU weight residency, and advises `MADV_DONTNEED`
    /// when no sibling engine shares residency on the underlying mapping.
    public func hibernate() {
        runtime.drainCompletedSubmissions()
        resetStreamingState()
        if isHibernated {
            mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
            return
        }
        runtime.detachResidencySet(residencySet)
        mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        isHibernated = true
    }

    /// Re-attaches weight residency ahead of Mimi decoding (also invoked automatically on demand).
    public func wake() {
        guard isHibernated else { return }
        runtime.attachResidencySet(residencySet)
        mapped.retainResidency(adviseIfFirst: true)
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
        try validateCodes(codes, frameCount: frameCount)
        if frameCount == 0 { return [] }
        wake()
        let isNewState = (streamState == nil)
        let state = streamState ?? StreamingState(upsampleCount: upsampleStages.count, blockCount: decoderBlocks.count)
        var didSubmitRingWrite = false
        do {
            let output = try runForward(
                codes: codes,
                frameCount: frameCount,
                state: state,
                didSubmitRingWrite: &didSubmitRingWrite
            )
            if isNewState {
                streamState = state
            }
            return output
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

    /// Clears all streaming KV cache and convolutional histories, releasing GPU KV buffers immediately.
    public func resetStreamingState() {
        if let kvRes = streamState?.kvResidency {
            runtime.detachResidencySet(kvRes)
        }
        streamState = nil
    }

    /// Captures a compact, immutable copy of the current streaming state (A-26).
    /// When `slidingWindow` is active (PA-16), only the last `min(transformerOffset, slidingWindow)`
    /// logical KV frames are retained, keeping snapshot size O(window).
    public func snapshotStreamingState() -> StreamingSnapshot? {
        guard let state = streamState else { return nil }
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
        return StreamingSnapshot(
            transformerOffset: used,
            kCacheData: kSnap,
            vCacheData: vSnap,
            preConvHist: state.preConvHist,
            upsampleDWHists: state.upsampleDWHists,
            initConvHist: state.initConvHist,
            blockUpsampleContexts: state.blockUpsampleContexts,
            blockResConv1Hists: state.blockResConv1Hists,
            outConvHist: state.outConvHist
        )
    }

    /// Restores a previously captured streaming state snapshot (A-26).
    public func restoreStreamingState(_ snapshot: StreamingSnapshot) throws {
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

        let state = StreamingState(upsampleCount: upsampleStages.count, blockCount: decoderBlocks.count)
        state.preConvHist = snapshot.preConvHist
        state.upsampleDWHists = snapshot.upsampleDWHists
        state.initConvHist = snapshot.initConvHist
        state.blockUpsampleContexts = snapshot.blockUpsampleContexts
        state.blockResConv1Hists = snapshot.blockResConv1Hists
        state.outConvHist = snapshot.outConvHist
        if snapshot.transformerOffset > 0 {
            do {
                let minSlots = configuration.slidingWindow.map {
                    min(configuration.maxPositionEmbeddings, max($0 + 16, keepFrames))
                } ?? snapshot.transformerOffset
                try ensureKVCapacity(state: state, requiredSlots: minSlots)
            } catch {
                if let kvRes = state.kvResidency {
                    runtime.detachResidencySet(kvRes)
                }
                throw error
            }
            state.transformerOffset = snapshot.transformerOffset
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
        resetStreamingState()
        self.streamState = state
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
            newCap = max(256, state.kvCapacity)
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
        maxActElems = max(maxActElems, try checkedMul(T + preConv.kernelSize, cfg.quantizerOutDim, label: "MimiDec.PreConv"))
        let maxDwPad = upsampleStages.map { $0.dwConv.kernelSize - 1 }.max() ?? 6
        maxActElems = max(maxActElems, try checkedMul(upFinalLen + maxDwPad, cfg.latentDim, label: "MimiDec.UpDW"))
        maxActElems = max(maxActElems, try checkedMul(upFinalLen, maxPwHidden, label: "MimiDec.ConvNeXt"))
        maxActElems = max(maxActElems, try checkedMul(upFinalLen + max(0, initConv.kernelSize - 1), max(cfg.latentDim, cfg.decoderDim), label: "MimiDec.InitConv"))
        var curLen = upFinalLen
        var curDim = cfg.decoderDim
        for (bIdx, rate) in cfg.upsampleRates.enumerated() {
            let nextLen = try checkedMul(curLen, rate, label: "MimiDec.BlockLen.\(bIdx)")
            let nextDim = curDim / 2
            let maxResPad = decoderBlocks[bIdx].resUnits.map { ($0.conv1.kernelSize - 1) * $0.conv1.dilation }.max() ?? 54
            maxActElems = max(maxActElems, try checkedMul(curLen + 1, curDim, label: "MimiDec.BlockUp.\(bIdx)"))
            maxActElems = max(maxActElems, try checkedMul(nextLen + maxResPad, nextDim, label: "MimiDec.BlockRes.\(bIdx)"))
            curLen = nextLen
            curDim = nextDim
        }
        let finalSamples = curLen
        maxActElems = max(maxActElems, try checkedMul(finalSamples + max(0, outputConv.kernelSize - 1), curDim, label: "MimiDec.OutConv"))

        let actBytes = try checkedFloatBytes(maxActElems, label: "MimiDec.Act")
        let codesBuf = try runtime.makeSharedBuffer(copying: codes, label: "MimiDec.Codes")
        let rvqFirstBuf = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(try checkedMul(T, cfg.codebookDim, label: "MimiDec.RVQ0"), label: "MimiDec.RVQ0"), label: "MimiDec.RVQ0")
        let rvqRestBuf = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(try checkedMul(T, cfg.codebookDim, label: "MimiDec.RVQR"), label: "MimiDec.RVQR"), label: "MimiDec.RVQR")
        let bufA = try runtime.makeSharedBuffer(byteCount: actBytes, label: "MimiDec.ActA")
        let bufB = try runtime.makeSharedBuffer(byteCount: actBytes, label: "MimiDec.ActB")
        let bufC = try runtime.makeSharedBuffer(byteCount: actBytes, label: "MimiDec.ActC")
        let dElems = max(try checkedMul(T, kvDim, label: "MimiDec.KV"), try checkedMul(T, cfg.intermediateSize, label: "MimiDec.MLP"))
        let bufD = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(dElems, label: "MimiDec.ActD"), label: "MimiDec.ActD")
        let bufE = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(dElems, label: "MimiDec.ActE"), label: "MimiDec.ActE")
        let bufF = try runtime.makeSharedBuffer(byteCount: try checkedFloatBytes(try checkedMul(T, kvDim, label: "MimiDec.ActF"), label: "MimiDec.ActF"), label: "MimiDec.ActF")

        tempBuffers.append(contentsOf: [codesBuf, rvqFirstBuf, rvqRestBuf, bufA, bufB, bufC, bufD, bufE, bufF])

        // If streaming, pack all incoming causal histories into ONE tiny input buffer and allocate
        // ONE tiny output buffer to capture trailing frames inside the same single command buffer!
        struct HistorySlot {
            let inOffsetBytes: Int
            let outOffsetBytes: Int
            let inFrames: Int
            let saveFrames: Int
            let channels: Int
        }
        var histInData = Data()
        var histOutByteTotal = 0
        func allocHistSlot(existing: [Float], maxFrames: Int, channels: Int) -> HistorySlot {
            let inFrames = existing.count / max(1, channels)
            let inOff = histInData.count
            if !existing.isEmpty {
                existing.withUnsafeBytes { bytes in unsafe histInData.append(contentsOf: bytes) }
            }
            let outOff = histOutByteTotal
            histOutByteTotal += maxFrames * channels * 4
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

        let histInBuf: any MTLBuffer = try runtime.makeSharedBuffer(byteCount: max(16, histInData.count), label: "MimiDec.HistIn")
        if !histInData.isEmpty {
            unsafe histInData.withUnsafeBytes { src in
                if let base = src.baseAddress { _ = unsafe memcpy(histInBuf.contents(), base, src.count) }
            }
        }
        let histOutBuf: any MTLBuffer = try runtime.makeSharedBuffer(byteCount: max(16, histOutByteTotal), label: "MimiDec.HistOut")
        tempBuffers.append(contentsOf: [histInBuf, histOutBuf])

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
        func pushConv(_ inLen: Int, _ outLen: Int, _ w: ConvWeights, padLeft: Int, addRes: Bool = false, clampUnit: Bool = false) -> Int {
            let idx = convParams.count
            var flags: UInt32 = w.hasBias ? 1 : 0
            if addRes { flags |= 4 }
            if clampUnit { flags |= 8 }
            convParams.append(MimiConv1dParams(
                inLen: UInt32(inLen), outLen: UInt32(outLen),
                inChannels: UInt32(w.inChannels), outChannels: UInt32(w.outChannels),
                kernelSize: UInt32(w.kernelSize), stride: UInt32(w.stride),
                dilation: UInt32(w.dilation), padLeft: UInt32(padLeft),
                padMode: 0, flags: flags
            ))
            return idx
        }
        func pushConvT(_ inLen: Int, _ outLen: Int, _ w: ConvWeights, dropLeft: Int) -> Int {
            let idx = convTParams.count
            convTParams.append(MimiConvTranspose1dParams(
                inLen: UInt32(inLen), outLen: UInt32(outLen),
                inChannels: UInt32(w.inChannels), outChannels: UInt32(w.outChannels),
                kernelSize: UInt32(w.kernelSize), stride: UInt32(w.stride),
                dropLeft: UInt32(dropLeft), flags: w.hasBias ? 1 : 0
            ))
            return idx
        }
        func pushDW(_ inLen: Int, _ outLen: Int, _ w: ConvWeights, padLeft: Int) -> Int {
            let idx = dwParams.count
            dwParams.append(MimiDWConv1dParams(inLen: UInt32(inLen), outLen: UInt32(outLen), channels: UInt32(w.inChannels), kernelSize: UInt32(w.kernelSize), padLeft: UInt32(padLeft)))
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

        // Pre-record every dispatch parameter index for the entire pipeline!
        let rvqParamsBuf = try runtime.makeConstantBuffer(
            MimiRVQDecodeParams(frames: UInt32(T), numQuantizers: UInt32(cfg.numQuantizers), codebookDim: UInt32(cfg.codebookDim), codebookSize: UInt32(cfg.codebookSize), eps: 1e-5),
            label: "MimiDec.RVQParams"
        )
        let ropeParamsBuf = try runtime.makeConstantBuffer(
            MimiRoPEParams(seqLen: UInt32(T), numHeads: UInt32(cfg.numAttentionHeads), headDim: UInt32(cfg.headDim), posOffset: UInt32(posOffset), ropeTheta: cfg.ropeTheta, traditional: 0, maxSeqLen: UInt32(state?.kvCapacity ?? T)),
            label: "MimiDec.RoPEParams"
        )
        let sdpaParamsBuf = try runtime.makeConstantBuffer(
            MimiSDPAParams(seqLen: UInt32(T), numHeads: UInt32(cfg.numAttentionHeads), headDim: UInt32(cfg.headDim), posOffset: UInt32(posOffset), window: UInt32(cfg.slidingWindow ?? 0), scale: 1.0 / sqrt(Float(cfg.headDim)), kvRingCap: UInt32(kvRingCap)),
            label: "MimiDec.SDPAParams"
        )
        tempBuffers.append(contentsOf: [rvqParamsBuf, ropeParamsBuf, sdpaParamsBuf])

        // Stage 1: RVQ output_proj
        let pRvqFirst = pushLin(T, rvqFirstOutProj)
        let pRvqRest = pushLin(T, rvqRestOutProj, addRes: true)

        // Stage 2: pre_conv
        let preConvPad = preConv.kernelSize - 1
        let preConvInLen = (preConvSlot?.inFrames ?? 0) + T
        let preConvPadLeft = preConvPad - (preConvSlot?.inFrames ?? 0)
        let pPreConv = pushConv(preConvInLen, T, preConv, padLeft: preConvPadLeft)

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
                dw: pushDW(dwHistFrames + nextLen, nextLen, st.dwConv, padLeft: dwPad - dwHistFrames),
                ln: pushNorm(nextLen, cfg.latentDim, 1e-6),
                pw1: pushLin(nextLen, st.pwConv1, postGelu: true),
                pw2: pushLin(nextLen, st.pwConv2),
                gammaDims: pushDims(nextLen, cfg.latentDim),
                dwInLen: dwHistFrames + nextLen
            ))
            uLen = nextLen
        }

        // Stage 5: Decoder InitialConv + 4 DecoderBlocks + OutputSnake + OutputConv
        let initHistFrames = initConvSlot?.inFrames ?? 0
        let initPad = initConv.kernelSize - 1
        let pInitConv = pushConv(initHistFrames + uLen, uLen, initConv, padLeft: initPad - initHistFrames)

        struct ResParamIds {
            let act1Dims, conv1, act2Dims, conv2, conv1InLen: Int
        }
        struct BlockParamIds {
            let inLen, outLen, preSnakeDims, upConvT, upInLen: Int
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
            let preSnakeDims = pushDims(dLen, blk.preSnake.channels)
            let upConvT = pushConvT(upInLen, nextLen, blk.upsample, dropLeft: dropLeft)
            var uIds: [ResParamIds] = []
            for (uIdx, unit) in blk.resUnits.enumerated() {
                let c1Pad = (unit.conv1.kernelSize - 1) * unit.conv1.dilation
                let c1Hist = state != nil ? blockResSlots[bIdx][uIdx].inFrames : 0
                uIds.append(ResParamIds(
                    act1Dims: pushDims(nextLen, unit.act1.channels),
                    conv1: pushConv(c1Hist + nextLen, nextLen, unit.conv1, padLeft: c1Pad - c1Hist),
                    act2Dims: pushDims(nextLen, unit.act2.channels),
                    conv2: pushConv(nextLen, nextLen, unit.conv2, padLeft: 0, addRes: true),
                    conv1InLen: c1Hist + nextLen
                ))
            }
            blkIds.append(BlockParamIds(inLen: dLen, outLen: nextLen, preSnakeDims: preSnakeDims, upConvT: upConvT, upInLen: upInLen, units: uIds))
            dLen = nextLen
        }

        let pOutSnakeDims = pushDims(dLen, outputSnake.channels)
        let outHistFrames = outConvSlot?.inFrames ?? 0
        let outPad = outputConv.kernelSize - 1
        let pOutConv = pushConv(outHistFrames + dLen, dLen, outputConv, padLeft: outPad - outHistFrames, clampUnit: true)

        let convParamBuf = try makeAlignedParamsBuffer(convParams, label: "MimiDec.ConvP")
        let convTParamBuf = try makeAlignedParamsBuffer(convTParams, label: "MimiDec.ConvTP")
        let dwParamBuf = try makeAlignedParamsBuffer(dwParams, label: "MimiDec.DWP")
        let linParamBuf = try makeAlignedParamsBuffer(linParams, label: "MimiDec.LinP")
        let normParamBuf = try makeAlignedParamsBuffer(normParams, label: "MimiDec.NormP")
        let dimsParamBuf = try makeAlignedParamsBuffer(dimsParams, label: "MimiDec.DimsP")
        let countParamBuf = try makeAlignedParamsBuffer(countParams, label: "MimiDec.CountP")
        tempBuffers.append(contentsOf: [convParamBuf, convTParamBuf, dwParamBuf, linParamBuf, normParamBuf, dimsParamBuf, countParamBuf])
        let slotStride = 64

        // Track actual saved frame count for each history slot when streaming.
        var savedHistFrames: [(slot: HistorySlot, actualSaved: Int)] = []

        // Helper closures for single-command-buffer encoding.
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
            encoder.setComputePipelineState(linearPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (w.outFeatures + 31) / 32, height: (rows + 31) / 32, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        }

        func encConv(
            _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer, w: ConvWeights, outBuf: any MTLBuffer,
            resBuf: any MTLBuffer? = nil, outLen: Int, pIdx: Int
        ) {
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(w.weightAddr, index: 1)
            args.setAddress(w.hasBias ? w.biasAddr : outBuf.gpuAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress((resBuf ?? outBuf).gpuAddress, index: 4)
            args.setAddress(convParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 5)
            if w.inChannels >= 16 && w.outChannels >= 16 {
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
            inBuf: any MTLBuffer, w: ConvWeights, outBuf: any MTLBuffer,
            outLen: Int, dropLeft: Int, pIdx: Int
        ) {
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(w.weightAddr, index: 1)
            args.setAddress(w.hasBias ? w.biasAddr : outBuf.gpuAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress(convTParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 4)
            let qCount = (outLen + dropLeft + w.stride - 1) / w.stride
            encoder.setComputePipelineState(convT1dPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (w.outChannels + 31) / 32, height: (qCount + 31) / 32, depth: w.stride),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        }

        func encSnake(
            _ encoder: any MTL4ComputeCommandEncoder, _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer, snake: SnakeWeights, outBuf: any MTLBuffer,
            frames: Int, dimsIdx: Int
        ) {
            let total = frames * snake.channels
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(snake.alphaAddr, index: 1)
            args.setAddress(snake.betaAddr, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress(dimsParamBuf.gpuAddress + UInt64(dimsIdx * slotStride), index: 4)
            encoder.setComputePipelineState(snakePipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (total + 255) / 256, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        func composeHistoryAndSaveTail(
            _ encoder: any MTL4ComputeCommandEncoder,
            srcBuf: any MTLBuffer,
            composedDst: any MTLBuffer,
            newFrames: Int,
            slot: HistorySlot
        ) {
            let rowBytes = slot.channels * 4
            let histBytes = slot.inFrames * rowBytes
            let newBytes = newFrames * rowBytes
            if histBytes > 0 {
                encoder.copy(sourceBuffer: histInBuf, sourceOffset: slot.inOffsetBytes, destinationBuffer: composedDst, destinationOffset: 0, size: histBytes)
            }
            encoder.copy(sourceBuffer: srcBuf, sourceOffset: 0, destinationBuffer: composedDst, destinationOffset: histBytes, size: newBytes)
            let totalFrames = slot.inFrames + newFrames
            let saveCount = min(slot.saveFrames, totalFrames)
            if saveCount > 0 {
                let tailStartByte = (totalFrames - saveCount) * rowBytes
                encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .blit, visibilityOptions: .device)
                encoder.copy(sourceBuffer: composedDst, sourceOffset: tailStartByte, destinationBuffer: histOutBuf, destinationOffset: slot.outOffsetBytes, size: saveCount * rowBytes)
            }
            savedHistFrames.append((slot, saveCount))
        }

        var finalWavBuf: any MTLBuffer = bufB
        if state != nil && kvRingCap > 0 && totalKVFrames > kvRingCap {
            didSubmitRingWrite = true
        }

        try runtime.submitAndWait(temporaryBuffers: tempBuffers, retainedBuffers: retainedExtra) { encoder, args in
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
            var preConvSrc = bufA
            if let slot = preConvSlot {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                composeHistoryAndSaveTail(encoder, srcBuf: bufA, composedDst: bufC, newFrames: T, slot: slot)
                encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                preConvSrc = bufC
            } else {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            }
            encConv(encoder, args, inBuf: preConvSrc, w: preConv, outBuf: bufB, outLen: T, pIdx: pPreConv)

            // --- Stage 3: PreTransformer (1024 -> 512 -> 8 layers -> 1024) -> bufA [T, 1024] ---
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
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

            // --- Stage 4: Upsample stages (ConvTranspose2x + ConvNeXt), stays in bufA ---
            for (idx, st) in upsampleStages.enumerated() {
                let ids = upIds[idx]
                // ConvTranspose1d (k=2, stride=2): bufA -> bufB
                // Iteration idx > 0 reads bufA populated by the previous iteration's blit copy from bufB.
                encoder.barrier(afterEncoderStages: idx == 0 ? .dispatch : .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encConvT(encoder, args, inBuf: bufA, w: st.convT, outBuf: bufB, outLen: ids.lenOut, dropLeft: 0, pIdx: ids.convT)

                // ConvNeXt dwconv (k=7 causal): bufB (or composed bufC) -> bufA
                var dwSrc = bufB
                if state != nil {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                    composeHistoryAndSaveTail(encoder, srcBuf: bufB, composedDst: bufC, newFrames: ids.lenOut, slot: upDWSlots[idx])
                    encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    dwSrc = bufC
                } else {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                }
                args.setAddress(dwSrc.gpuAddress, index: 0)
                args.setAddress(st.dwConv.weightAddr, index: 1)
                args.setAddress(st.dwConv.biasAddr, index: 2)
                args.setAddress(bufA.gpuAddress, index: 3)
                args.setAddress(dwParamBuf.gpuAddress + UInt64(ids.dw * slotStride), index: 4)
                encoder.setComputePipelineState(dwConvPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (cfg.latentDim + 15) / 16, height: (ids.lenOut + 15) / 16, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
                )

                // LayerNorm: bufA -> bufC (bufB holds ConvNeXt residual!)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(bufA.gpuAddress, index: 0)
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

                // pwconv1 + GELU: bufC -> bufA [lenOut, 4096]
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: bufC, w: st.pwConv1, outBuf: bufA, rows: ids.lenOut, pIdx: ids.pw1)

                // pwconv2: bufA -> bufC [lenOut, 1024]
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: bufA, w: st.pwConv2, outBuf: bufC, rows: ids.lenOut, pIdx: ids.pw2)

                // gamma * bufC + bufB -> bufB, then copy/swap into bufA (actually bufB IS residual; swap by copying or tracking active!)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                let cTotal = ids.lenOut * cfg.latentDim
                args.setAddress(bufC.gpuAddress, index: 0)
                args.setAddress(st.gammaAddr, index: 1)
                args.setAddress(bufB.gpuAddress, index: 2)
                args.setAddress(dimsParamBuf.gpuAddress + UInt64(ids.gammaDims * slotStride), index: 3)
                encoder.setComputePipelineState(scaleAddResPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (cTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
                // Copy updated residual bufB -> bufA so loop invariant holds cleanly.
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                encoder.copy(sourceBuffer: bufB, sourceOffset: 0, destinationBuffer: bufA, destinationOffset: 0, size: cTotal * 4)
            }

            // --- Stage 5: Decoder InitialConv -> 4 DecoderBlocks -> OutputSnake -> OutputConv ---
            var initSrc = bufA
            if let slot = initConvSlot {
                encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .blit, visibilityOptions: .device)
                composeHistoryAndSaveTail(encoder, srcBuf: bufA, composedDst: bufC, newFrames: upFinalLen, slot: slot)
                encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                initSrc = bufC
            } else {
                encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .dispatch, visibilityOptions: .device)
            }
            encConv(encoder, args, inBuf: initSrc, w: initConv, outBuf: bufB, outLen: upFinalLen, pIdx: pInitConv)
            // Current live tensor sits in bufB!

            for (bIdx, blk) in decoderBlocks.enumerated() {
                let ids = blkIds[bIdx]
                // 1. Pre-SnakeBeta: bufB -> bufA
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encSnake(encoder, args, inBuf: bufB, snake: blk.preSnake, outBuf: bufA, frames: ids.inLen, dimsIdx: ids.preSnakeDims)

                // 2. Upsample ConvTranspose1d (with overlap-and-discard 1-frame context when streaming): -> bufB
                var upSrc = bufA
                var dropLeft = 0
                if state != nil {
                    let slot = blockUpSlots[bIdx]
                    dropLeft = slot.inFrames * blk.upsample.stride
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                    composeHistoryAndSaveTail(encoder, srcBuf: bufA, composedDst: bufC, newFrames: ids.inLen, slot: slot)
                    encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    upSrc = bufC
                } else {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                }
                encConvT(encoder, args, inBuf: upSrc, w: blk.upsample, outBuf: bufB, outLen: ids.outLen, dropLeft: dropLeft, pIdx: ids.upConvT)

                // 3. Three ResidualUnits (dilations 1, 3, 9): residual stays in bufB!
                for (uIdx, unit) in blk.resUnits.enumerated() {
                    let uIds = ids.units[uIdx]
                    // act1 (SnakeBeta): bufB -> bufA
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encSnake(encoder, args, inBuf: bufB, snake: unit.act1, outBuf: bufA, frames: ids.outLen, dimsIdx: uIds.act1Dims)

                    // conv1 (k=7 dilated causal): bufA (or composed bufC) -> bufA/bufC
                    var c1Src = bufA
                    var c1Out = bufC
                    if state != nil {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                        composeHistoryAndSaveTail(encoder, srcBuf: bufA, composedDst: bufC, newFrames: ids.outLen, slot: blockResSlots[bIdx][uIdx])
                        encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                        c1Src = bufC
                        c1Out = bufA
                    } else {
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    }
                    encConv(encoder, args, inBuf: c1Src, w: unit.conv1, outBuf: c1Out, outLen: ids.outLen, pIdx: uIds.conv1)

                    // act2 (SnakeBeta in-place on c1Out -> bufA if needed)
                    let act2Out = (c1Out.gpuAddress == bufA.gpuAddress) ? bufC : bufA
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encSnake(encoder, args, inBuf: c1Out, snake: unit.act2, outBuf: act2Out, frames: ids.outLen, dimsIdx: uIds.act2Dims)

                    // conv2 (k=1 + residual bufB) -> bufB!
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encConv(encoder, args, inBuf: act2Out, w: unit.conv2, outBuf: bufB, resBuf: bufB, outLen: ids.outLen, pIdx: uIds.conv2)
                }
            }

            // Final OutputSnake: bufB -> bufA
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encSnake(encoder, args, inBuf: bufB, snake: outputSnake, outBuf: bufA, frames: finalSamples, dimsIdx: pOutSnakeDims)

            // Final OutputConv (96 -> 1, k=7 causal + clamp[-1, 1]): -> bufB
            var outSrc = bufA
            if let slot = outConvSlot {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                composeHistoryAndSaveTail(encoder, srcBuf: bufA, composedDst: bufC, newFrames: finalSamples, slot: slot)
                encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                outSrc = bufC
            } else {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            }
            encConv(encoder, args, inBuf: outSrc, w: outputConv, outBuf: bufB, outLen: finalSamples, pIdx: pOutConv)
            finalWavBuf = bufB
        }

        var result = [Float](repeating: 0, count: finalSamples)
        let ptr = unsafe finalWavBuf.contents().bindMemory(to: Float.self, capacity: finalSamples)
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
        if let state {
            state.transformerOffset = totalKVFrames
            let histBase = unsafe histOutBuf.contents()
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
        return result
    }

    private func makeAlignedParamsBuffer<T: BitwiseCopyable>(_ items: [T], label: String) throws -> any MTLBuffer {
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
