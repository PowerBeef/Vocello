import Darwin
import Foundation
import Metal

/// Native Metal 4 implementation of the Qwen3-TTS 12Hz Mimi speech encoder.
///
/// Reads ALL encoder FP32 tensors 100% zero-copy directly from `MAP_SHARED`
/// `speech_tokenizer/model.safetensors` (`+0 MB` `phys_footprint` overhead, zero weight
/// transpose, zero codebook copy) and runs SEANet causal encoder -> 8-layer Encoder
/// Transformer -> edge-padded ConvDownsample1d -> Split-RVQ nearest-neighbor quantizer
/// in ONE single Metal 4 command buffer per encode call with zero persistent KV cache
/// retention across calls (A-08).
public final class Metal4MimiEncoder {
    public struct Configuration: Sendable, Equatable {
        public let numFilters: Int
        public let hiddenSize: Int
        public let intermediateSize: Int
        public let numAttentionHeads: Int
        public let headDim: Int
        public let numTransformerLayers: Int
        public let seanetRatios: [Int]
        public let downsampleStride: Int
        public let totalDownsample: Int
        public let codebookSize: Int
        public let codebookDim: Int
        public let validNumQuantizers: Int
        public let normEps: Float
        public let ropeTheta: Float
        /// Stage A parity default is `false` (adjacent-pair RoPE matching shipped MLX).
        /// Set `true` for Stage B (A-02) HuggingFace split-half `rotate_half` convention.
        public let splitHalfRotary: Bool
        /// Stage A parity default is `nil` (full causal attention matching shipped MLX batch encode).
        /// Pass `250` to enable sliding-window causal masking.
        public let slidingWindow: Int?
        public let maxPositionEmbeddings: Int
    }

    public struct EncodedCodes: Sendable, Equatable {
        /// Row-major `[frameCount, numQuantizers]` codec tokens in `0 ..< codebookSize`.
        public let codes: [Int32]
        public let frameCount: Int
        public let numQuantizers: Int
    }

    // Mirror structs matching MimiKernels.metal exactly.
    private struct MimiConv1dParams: BitwiseCopyable {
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

    private struct MimiLinearParams: BitwiseCopyable {
        var rows: UInt32
        var inFeatures: UInt32
        var outFeatures: UInt32
        var flags: UInt32
    }

    private struct MimiNormParams: BitwiseCopyable {
        var rows: UInt32
        var dim: UInt32
        var eps: Float
    }

    private struct MimiRoPEParams: BitwiseCopyable {
        var seqLen: UInt32
        var numHeads: UInt32
        var headDim: UInt32
        var posOffset: UInt32
        var ropeTheta: Float
        var traditional: UInt32
        var maxSeqLen: UInt32
    }

    private struct MimiSDPAParams: BitwiseCopyable {
        var seqLen: UInt32
        var numHeads: UInt32
        var headDim: UInt32
        var posOffset: UInt32
        var window: UInt32
        var scale: Float
        var kvRingCap: UInt32
    }

    private struct MimiRVQEncodeParams: BitwiseCopyable {
        var frames: UInt32
        var codebookDim: UInt32
        var codebookSize: UInt32
        var quantizerIndex: UInt32
        var totalQuantizers: UInt32
    }

    private struct ConvWeights {
        let weightAddr: UInt64
        let biasAddr: UInt64
        let inChannels: Int
        let outChannels: Int
        let kernelSize: Int
        let stride: Int
        var hasBias: Bool { biasAddr != 0 }
    }

    private struct LinearWeights {
        let weightAddr: UInt64
        let inFeatures: Int
        let outFeatures: Int
    }

    private struct SeanetStageWeights {
        let res1: ConvWeights
        let res2: ConvWeights
        let downsample: ConvWeights
    }

    private struct TransformerLayerWeights {
        let norm1WeightAddr: UInt64
        let norm1BiasAddr: UInt64
        let qProj: LinearWeights
        let kProj: LinearWeights
        let vProj: LinearWeights
        let oProj: LinearWeights
        let attnScaleAddr: UInt64
        let norm2WeightAddr: UInt64
        let norm2BiasAddr: UInt64
        let fc1: LinearWeights
        let fc2: LinearWeights
        let mlpScaleAddr: UInt64
    }

    private struct CodebookWeights {
        let embSumAddr: UInt64
        let usageAddr: UInt64
    }

    public let configuration: Configuration
    public private(set) var isHibernated: Bool = false

    private let runtime: Metal4Runtime
    private let mapped: MappedSafetensors
    private let residencySet: any MTLResidencySet
    internal let wakePrefetchByteRanges: [Range<Int>]

    private let initConv: ConvWeights
    private let seanetStages: [SeanetStageWeights]
    private let finalConv: ConvWeights
    private let tfLayers: [TransformerLayerWeights]
    private let downsampleConv: ConvWeights
    private let semanticInputProj: LinearWeights
    private let semanticCodebook: CodebookWeights
    private let acousticInputProj: LinearWeights?
    private let acousticCodebooks: [CodebookWeights]

    private let linearPipe: any MTLComputePipelineState
    private let linearNaxPipe: (any MTLComputePipelineState)?
    private let conv1dTiledPipe: any MTLComputePipelineState
    private let conv1dNaxPipe: (any MTLComputePipelineState)?
    private let conv1d1DPipe: any MTLComputePipelineState
    private let layerNormPipe: any MTLComputePipelineState
    private let scaleAddResPipe: any MTLComputePipelineState
    private let ropeKVWritePipe: any MTLComputePipelineState
    private let sdpaPipe: any MTLComputePipelineState
    private let rvqEncodeStepPipe: any MTLComputePipelineState

    public convenience init(
        weightsURL: URL,
        runtime: Metal4Runtime,
        validNumQuantizers: Int = 16,
        splitHalfRotary: Bool = false,
        slidingWindow: Int? = nil,
        normEps: Float = 1e-5,
        ropeTheta: Float = 10_000.0,
        headDim: Int = 64
    ) throws {
        let mapped = try MappedSafetensors(
            file: SafetensorsFile(url: weightsURL), device: runtime.device, tensorPrefix: "encoder."
        )
        try self.init(
            mapped: mapped,
            runtime: runtime,
            validNumQuantizers: validNumQuantizers,
            splitHalfRotary: splitHalfRotary,
            slidingWindow: slidingWindow,
            normEps: normEps,
            ropeTheta: ropeTheta,
            headDim: headDim
        )
    }

    public init(
        mapped: MappedSafetensors,
        runtime: Metal4Runtime,
        validNumQuantizers: Int = 16,
        splitHalfRotary: Bool = false,
        slidingWindow: Int? = nil,
        normEps: Float = 1e-5,
        ropeTheta: Float = 10_000.0,
        headDim: Int = 64
    ) throws {
        guard validNumQuantizers >= 1 else {
            throw Metal4Error.invalidInput("Mimi encoder validNumQuantizers must be >= 1 (got \(validNumQuantizers)).")
        }
        guard normEps > 0 && normEps.isFinite else {
            throw Metal4Error.invalidInput("Mimi encoder normEps must be finite and > 0.")
        }
        guard ropeTheta > 0 && ropeTheta.isFinite else {
            throw Metal4Error.invalidInput("Mimi encoder ropeTheta must be finite and > 0.")
        }
        guard headDim >= 2 && headDim <= 64 && (headDim & 1) == 0 else {
            throw Metal4Error.invalidInput("Mimi encoder headDim must be even in 2...64 (got \(headDim)).")
        }
        if let slidingWindow, slidingWindow > Int(UInt32.max) {
            throw Metal4Error.invalidInput("Mimi encoder slidingWindow \(slidingWindow) exceeds UInt32.max.")
        }
        guard runtime.maxArgumentBuffers >= 8 else {
            throw Metal4Error.invalidInput("Metal4Runtime requires maxArgumentBuffers >= 8 for Mimi encoder.")
        }

        self.runtime = runtime
        self.mapped = mapped

        self.linearPipe = try runtime.pipeline(named: "vocello_mimi_linear_tiled_f32")
        self.linearNaxPipe = runtime.capabilities.supportsApple10 ? try runtime.pipeline(named: "vocello_mimi_linear_nax_f32") : nil
        self.conv1dTiledPipe = try runtime.pipeline(named: "vocello_mimi_conv1d_tiled_f32")
        self.conv1dNaxPipe = runtime.capabilities.supportsApple10 ? try runtime.pipeline(named: "vocello_mimi_conv1d_nax_f32") : nil
        self.conv1d1DPipe = try runtime.pipeline(named: "vocello_mimi_conv1d_1d_f32")
        self.layerNormPipe = try runtime.pipeline(named: "vocello_mimi_layernorm_f32")
        self.scaleAddResPipe = try runtime.pipeline(named: "vocello_mimi_scale_add_residual_f32")
        self.ropeKVWritePipe = try runtime.pipeline(named: "vocello_mimi_rope_and_kv_write_f32")
        self.sdpaPipe = try runtime.pipeline(named: "vocello_mimi_sdpa_f32")
        self.rvqEncodeStepPipe = try runtime.pipeline(named: "vocello_mimi_rvq_encode_step_f32")

        let baseAddr = mapped.buffer.gpuAddress

        func requireF32(_ name: String) throws -> (addr: UInt64, shape: [Int]) {
            let v = try mapped.tensor(name)
            guard v.dtype == .f32 else {
                throw Metal4Error.invalidInput("Mimi encoder tensor \(name) must be F32 (got \(v.dtype.rawValue)).")
            }
            guard (v.byteOffset & 3) == 0 else {
                throw Metal4Error.invalidInput("Mimi encoder tensor \(name) offset \(v.byteOffset) is not 4-byte aligned.")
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

        func loadLinear(_ prefix: String, inF: Int, outF: Int) throws -> LinearWeights {
            let (wAddr, wShape) = try requireF32("\(prefix).weight")
            guard wShape == [outF, inF] || wShape == [outF, inF, 1] else {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected [\(outF), \(inF)], got \(wShape)")
            }
            return LinearWeights(weightAddr: wAddr, inFeatures: inF, outFeatures: outF)
        }

        func loadConv(_ prefix: String, inC: Int, outC: Int, k: Int, stride: Int = 1, hasBias: Bool = true) throws -> ConvWeights {
            let (wAddr, wShape) = try requireF32("\(prefix).weight")
            guard wShape == [outC, inC, k] else {
                throw Metal4Error.shapeMismatch("\(prefix).weight: expected [\(outC), \(inC), \(k)], got \(wShape)")
            }
            let bAddr: UInt64 = hasBias ? try load1D("\(prefix).bias", expected: outC) : 0
            return ConvWeights(weightAddr: wAddr, biasAddr: bAddr, inChannels: inC, outChannels: outC, kernelSize: k, stride: stride)
        }

        func loadCodebook(_ prefix: String, expectedSize: Int, expectedDim: Int) throws -> CodebookWeights {
            let embName: String
            if mapped.tensors["\(prefix).embed_sum"] != nil {
                embName = "\(prefix).embed_sum"
            } else {
                embName = "\(prefix).embedding_sum"
            }
            let (eAddr, eShape) = try requireF32(embName)
            guard eShape == [expectedSize, expectedDim] else {
                throw Metal4Error.shapeMismatch("\(embName): expected [\(expectedSize), \(expectedDim)], got \(eShape)")
            }
            let uAddr = try load1D("\(prefix).cluster_usage", expected: expectedSize)
            return CodebookWeights(embSumAddr: eAddr, usageAddr: uAddr)
        }

        // 1. SEANet encoder stack
        let (_, initShape) = try requireF32("encoder.encoder.layers.0.conv.weight")
        guard initShape.count == 3, initShape[0] > 0, initShape[1] == 1, initShape[2] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid encoder.encoder.layers.0.conv.weight shape \(initShape)")
        }
        let numFilters = initShape[0]
        self.initConv = try loadConv("encoder.encoder.layers.0.conv", inC: 1, outC: numFilters, k: initShape[2])

        var stages: [SeanetStageWeights] = []
        var ratios: [Int] = []
        var curDim = numFilters
        var stageIdx = 0
        while mapped.tensors["encoder.encoder.layers.\(1 + 3 * stageIdx).block.1.conv.weight"] != nil {
            let resLayerIdx = 1 + 3 * stageIdx
            let downLayerIdx = 3 + 3 * stageIdx

            let (_, r1Shape) = try requireF32("encoder.encoder.layers.\(resLayerIdx).block.1.conv.weight")
            guard r1Shape.count == 3, r1Shape[0] > 0, r1Shape[1] == curDim, r1Shape[2] > 0 else {
                throw Metal4Error.shapeMismatch("Invalid encoder res layer \(resLayerIdx) block.1 shape \(r1Shape)")
            }
            let resHidden = r1Shape[0]
            let resK = r1Shape[2]
            let res1 = try loadConv("encoder.encoder.layers.\(resLayerIdx).block.1.conv", inC: curDim, outC: resHidden, k: resK)
            let res2 = try loadConv("encoder.encoder.layers.\(resLayerIdx).block.3.conv", inC: resHidden, outC: curDim, k: 1)

            let (_, downShape) = try requireF32("encoder.encoder.layers.\(downLayerIdx).conv.weight")
            let nextDim = curDim * 2
            guard downShape.count == 3, downShape[0] == nextDim, downShape[1] == curDim,
                  downShape[2] >= 2, (downShape[2] & 1) == 0 else {
                throw Metal4Error.shapeMismatch("Invalid encoder downsample layer \(downLayerIdx) shape \(downShape)")
            }
            let ratio = downShape[2] / 2
            ratios.append(ratio)
            let down = try loadConv("encoder.encoder.layers.\(downLayerIdx).conv", inC: curDim, outC: nextDim, k: downShape[2], stride: ratio)

            stages.append(SeanetStageWeights(res1: res1, res2: res2, downsample: down))
            curDim = nextDim
            stageIdx += 1
        }
        guard !stages.isEmpty else {
            throw Metal4Error.missingTensor("encoder.encoder.layers.1.block.1.conv.weight")
        }
        self.seanetStages = stages

        let finalLayerIdx = 2 + 3 * stages.count
        let (_, finalShape) = try requireF32("encoder.encoder.layers.\(finalLayerIdx).conv.weight")
        guard finalShape.count == 3, finalShape[0] > 0, finalShape[1] == curDim, finalShape[2] > 0 else {
            throw Metal4Error.shapeMismatch("Invalid encoder final conv shape \(finalShape)")
        }
        let hiddenSize = finalShape[0]
        self.finalConv = try loadConv("encoder.encoder.layers.\(finalLayerIdx).conv", inC: curDim, outC: hiddenSize, k: finalShape[2])

        // 2. Encoder Transformer (8 layers, LayerNorm, GELU MLP, LayerScale)
        guard hiddenSize % headDim == 0 else {
            throw Metal4Error.shapeMismatch("Mimi encoder hiddenSize \(hiddenSize) not divisible by headDim \(headDim)")
        }
        let numHeads = hiddenSize / headDim

        let (_, fc1Shape) = try requireF32("encoder.encoder_transformer.layers.0.mlp.fc1.weight")
        guard fc1Shape.count == 2, fc1Shape[0] > 0, fc1Shape[1] == hiddenSize else {
            throw Metal4Error.shapeMismatch("Invalid encoder transformer layer 0 mlp.fc1 shape \(fc1Shape)")
        }
        let intermediateSize = fc1Shape[0]

        var numTfLayers = 0
        while mapped.tensors["encoder.encoder_transformer.layers.\(numTfLayers).input_layernorm.weight"] != nil {
            numTfLayers += 1
        }
        guard numTfLayers > 0 else {
            throw Metal4Error.missingTensor("encoder.encoder_transformer.layers.0.input_layernorm.weight")
        }

        var layers: [TransformerLayerWeights] = []
        layers.reserveCapacity(numTfLayers)
        for i in 0 ..< numTfLayers {
            let p = "encoder.encoder_transformer.layers.\(i)"
            let oPrefix = mapped.tensors["\(p).self_attn.o_proj.weight"] != nil ? "\(p).self_attn.o_proj" : "\(p).self_attn.out_proj"
            layers.append(TransformerLayerWeights(
                norm1WeightAddr: try load1D("\(p).input_layernorm.weight", expected: hiddenSize),
                norm1BiasAddr: try load1D("\(p).input_layernorm.bias", expected: hiddenSize),
                qProj: try loadLinear("\(p).self_attn.q_proj", inF: hiddenSize, outF: hiddenSize),
                kProj: try loadLinear("\(p).self_attn.k_proj", inF: hiddenSize, outF: hiddenSize),
                vProj: try loadLinear("\(p).self_attn.v_proj", inF: hiddenSize, outF: hiddenSize),
                oProj: try loadLinear(oPrefix, inF: hiddenSize, outF: hiddenSize),
                attnScaleAddr: try load1D("\(p).self_attn_layer_scale.scale", expected: hiddenSize),
                norm2WeightAddr: try load1D("\(p).post_attention_layernorm.weight", expected: hiddenSize),
                norm2BiasAddr: try load1D("\(p).post_attention_layernorm.bias", expected: hiddenSize),
                fc1: try loadLinear("\(p).mlp.fc1", inF: hiddenSize, outF: intermediateSize),
                fc2: try loadLinear("\(p).mlp.fc2", inF: intermediateSize, outF: hiddenSize),
                mlpScaleAddr: try load1D("\(p).mlp_layer_scale.scale", expected: hiddenSize)
            ))
        }
        self.tfLayers = layers

        // 3. Edge-padded ConvDownsample1d (25 Hz -> 12.5 Hz)
        let (_, dsShape) = try requireF32("encoder.downsample.conv.weight")
        guard dsShape.count == 3, dsShape[0] == hiddenSize, dsShape[1] == hiddenSize,
              dsShape[2] >= 2, (dsShape[2] & 1) == 0 else {
            throw Metal4Error.shapeMismatch("Invalid encoder.downsample.conv.weight shape \(dsShape)")
        }
        let downsampleStride = dsShape[2] / 2
        self.downsampleConv = try loadConv(
            "encoder.downsample.conv",
            inC: hiddenSize,
            outC: hiddenSize,
            k: dsShape[2],
            stride: downsampleStride,
            hasBias: false
        )

        // 4. Split-RVQ (1 semantic + (validNumQuantizers - 1) acoustic)
        let semPrefix = "encoder.quantizer.semantic_residual_vector_quantizer"
        let acPrefix = "encoder.quantizer.acoustic_residual_vector_quantizer"
        let semEmbKey = mapped.tensors["\(semPrefix).layers.0.codebook.embed_sum"] != nil
            ? "\(semPrefix).layers.0.codebook.embed_sum"
            : "\(semPrefix).layers.0.codebook.embedding_sum"
        let (_, semEmbShape) = try requireF32(semEmbKey)
        guard semEmbShape.count == 2, semEmbShape[0] > 0, semEmbShape[1] > 0, semEmbShape[1] <= 256 else {
            throw Metal4Error.shapeMismatch("Invalid encoder semantic codebook shape \(semEmbShape) (codebookDim must be in 1...256)")
        }
        let codebookSize = semEmbShape[0]
        let codebookDim = semEmbShape[1]

        self.semanticInputProj = try loadLinear("\(semPrefix).input_proj", inF: hiddenSize, outF: codebookDim)
        self.semanticCodebook = try loadCodebook("\(semPrefix).layers.0.codebook", expectedSize: codebookSize, expectedDim: codebookDim)

        var acBooks: [CodebookWeights] = []
        if validNumQuantizers > 1 {
            self.acousticInputProj = try loadLinear("\(acPrefix).input_proj", inF: hiddenSize, outF: codebookDim)
            acBooks.reserveCapacity(validNumQuantizers - 1)
            for aIdx in 0 ..< (validNumQuantizers - 1) {
                acBooks.append(try loadCodebook(
                    "\(acPrefix).layers.\(aIdx).codebook",
                    expectedSize: codebookSize,
                    expectedDim: codebookDim
                ))
            }
        } else {
            self.acousticInputProj = nil
        }
        self.acousticCodebooks = acBooks

        var totalDownsample = downsampleStride
        for r in ratios {
            let (prod, ovf) = totalDownsample.multipliedReportingOverflow(by: r)
            guard !ovf, prod > 0 else {
                throw Metal4Error.shapeMismatch("Mimi encoder downsample ratio product overflowed.")
            }
            totalDownsample = prod
        }

        self.configuration = Configuration(
            numFilters: numFilters,
            hiddenSize: hiddenSize,
            intermediateSize: intermediateSize,
            numAttentionHeads: numHeads,
            headDim: headDim,
            numTransformerLayers: numTfLayers,
            seanetRatios: ratios,
            downsampleStride: downsampleStride,
            totalDownsample: totalDownsample,
            codebookSize: codebookSize,
            codebookDim: codebookDim,
            validNumQuantizers: validNumQuantizers,
            normEps: normEps,
            ropeTheta: ropeTheta,
            splitHalfRotary: splitHalfRotary,
            slidingWindow: slidingWindow.flatMap { $0 >= 1 ? $0 : nil },
            maxPositionEmbeddings: 8_000
        )

        self.wakePrefetchByteRanges = mapped.coalescedPageAlignedRanges(
            mapped.tensors.values.compactMap { view in
                guard view.name.hasPrefix("encoder.") else { return nil }
                return view.byteOffset ..< (view.byteOffset + view.byteLength)
            }
        )
        self.residencySet = try runtime.makeResidencySet(buffers: [mapped.buffer], label: "Vocello.MimiEnc.Residency")
        runtime.observeCreatedBuffer()
        runtime.attachResidencySet(self.residencySet)
        mapped.retainResidency()
    }

    deinit {
        runtime.drainCompletedSubmissions()
        if !isHibernated {
            runtime.detachResidencySet(residencySet)
            mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        } else {
            mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        }
    }

    /// Detaches weight residency and advises `MADV_DONTNEED` when no sibling engine shares
    /// residency on the underlying mapping.
    public func hibernate() {
        runtime.drainCompletedSubmissions()
        if isHibernated {
            mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
            return
        }
        runtime.detachResidencySet(residencySet)
        mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        isHibernated = true
    }

    /// Re-attaches weight residency ahead of Mimi encoding (also invoked automatically on demand),
    /// prefetching only `encoder.*` pages.
    public func wake() {
        guard isHibernated else { return }
        runtime.attachResidencySet(residencySet)
        mapped.retainResidency(willNeedByteRanges: wakePrefetchByteRanges)
        isHibernated = false
    }

    // MARK: - Public Encode API

    /// Encodes 24 kHz mono PCM into 12.5 Hz Split-RVQ codec tokens (`[frameCount, validNumQuantizers]`).
    /// Allocates and immediately releases all transient activation and KV buffers per call (A-08).
    public func encode(monoPCM: [Float], beforeSubmit: () throws -> Void = {}) throws -> EncodedCodes {
        // The joined activation is only an advantage for longer references.
        // Preserve the existing whole-reference route for smaller inputs and
        // device families still awaiting physical verification.
        let tiled = runtime.capabilities.supportsApple10 && monoPCM.count > 2 * FrontEnd.core
        return try encode(monoPCM: monoPCM, tiled: tiled, beforeSubmit: beforeSubmit)
    }

    /// Internal differential check. Samples are read back only by the installed codec tests.
    struct BoundaryProbe {
        let buffer: any MTLBuffer
        let capture: (
            _ encoder: any MTL4ComputeCommandEncoder, _ source: any MTLBuffer,
            _ layer: Int, _ step: Int, _ channels: Int, _ tile: FrontEnd.Tile
        ) throws -> Void
    }

    func encode(
        monoPCM: [Float], tiled: Bool, useNAX: Bool = true, probe: BoundaryProbe? = nil,
        beforeSubmit: () throws -> Void = {}
    ) throws -> EncodedCodes {
        guard !monoPCM.isEmpty else {
            throw Metal4Error.invalidInput("Mimi encoder requires non-empty mono PCM input.")
        }
        guard monoPCM.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("Mimi encoder input contains NaN or infinite samples.")
        }
        wake()

        let cfg = configuration

        let layout = try activationPlan(samples: monoPCM.count)
        let front = try frontEnd(samples: monoPCM.count, layout: layout, tiled: tiled)
        let stageLens = layout.stages
        let len25Hz = layout.transformerRows
        let len12Hz = layout.codecRows
        let bytesA = try checkedFloatBytes(front.elementsA, label: "MimiEnc.ActA")
        let bytesB = try checkedFloatBytes(front.elementsB, label: "MimiEnc.ActB")
        let tfHiddenElems = try checkedMul(len25Hz, cfg.hiddenSize, label: "MimiEnc.TfHidden")
        let tfHiddenBytes = try checkedFloatBytes(tfHiddenElems, label: "MimiEnc.TfHidden")
        let tfFFElems = try checkedMul(len25Hz, cfg.intermediateSize, label: "MimiEnc.TfFF")
        let tfFFBytes = try checkedFloatBytes(tfFFElems, label: "MimiEnc.TfFF")
        let rvqElems = try checkedMul(len12Hz, cfg.codebookDim, label: "MimiEnc.RVQ")
        let rvqBytes = try checkedFloatBytes(rvqElems, label: "MimiEnc.RVQ")
        let codeCount = try checkedMul(len12Hz, cfg.validNumQuantizers, label: "MimiEnc.Codes")
        let codesBytes = try checkedMul(codeCount, 4, label: "MimiEnc.CodesBytes")
        guard codesBytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("Mimi encoder codes buffer exceeds device limit.")
        }

        let pcmBuf = try runtime.makeSharedBuffer(copying: monoPCM, label: "MimiEnc.PCM")
        let bufA = try runtime.makeSharedBuffer(byteCount: bytesA, label: "MimiEnc.ActA")
        let bufB = try runtime.makeSharedBuffer(byteCount: bytesB, label: "MimiEnc.ActB")
        let tfNormBuf = try runtime.makeSharedBuffer(byteCount: tfHiddenBytes, label: "MimiEnc.TfNorm")
        let tfQBuf = try runtime.makeSharedBuffer(byteCount: tfHiddenBytes, label: "MimiEnc.TfQ")
        let tfKBuf = try runtime.makeSharedBuffer(byteCount: tfHiddenBytes, label: "MimiEnc.TfK")
        let tfVBuf = try runtime.makeSharedBuffer(byteCount: tfHiddenBytes, label: "MimiEnc.TfV")
        let tfKCacheBuf = try runtime.makeSharedBuffer(byteCount: tfHiddenBytes, label: "MimiEnc.TfKCache")
        let tfVCacheBuf = try runtime.makeSharedBuffer(byteCount: tfHiddenBytes, label: "MimiEnc.TfVCache")
        let tfSDPABuf = try runtime.makeSharedBuffer(byteCount: tfHiddenBytes, label: "MimiEnc.TfSDPA")
        let tfFFBuf = try runtime.makeSharedBuffer(byteCount: tfFFBytes, label: "MimiEnc.TfFF")
        let rvqBuf = try runtime.makeSharedBuffer(byteCount: rvqBytes, label: "MimiEnc.RVQ")
        let codesBuf = try runtime.makeSharedBuffer(byteCount: codesBytes, label: "MimiEnc.Codes")

        var tempBuffers: [any MTLBuffer] = [
            pcmBuf, bufA, bufB,
            tfNormBuf, tfQBuf, tfKBuf, tfVBuf, tfKCacheBuf, tfVCacheBuf, tfSDPABuf, tfFFBuf,
            rvqBuf, codesBuf,
        ]
        let assembled: (any MTLBuffer)?
        if front.assemblyElements > 0 {
            let bytes = try checkedFloatBytes(front.assemblyElements, label: "MimiEnc.Join")
            let join = try runtime.makeSharedBuffer(byteCount: bytes, label: "MimiEnc.Join")
            tempBuffers.append(join)
            assembled = join
        } else {
            assembled = nil
        }
        if let probe { tempBuffers.append(probe.buffer) }

        // Pre-record all dispatch parameter structs (64B aligned slots).
        var convParams: [MimiConv1dParams] = []
        var linParams: [MimiLinearParams] = []
        var rvqParams: [MimiRVQEncodeParams] = []

        func pushConv(
            inLen: Int,
            outLen: Int,
            w: ConvWeights,
            padLeft: Int,
            padMode: UInt32 = 0,
            preElu: Bool = false,
            addRes: Bool = false
        ) -> Int {
            let idx = convParams.count
            var flags: UInt32 = w.hasBias ? 1 : 0
            if preElu { flags |= 2 }
            if addRes { flags |= 4 }
            convParams.append(MimiConv1dParams(
                inLen: UInt32(inLen),
                outLen: UInt32(outLen),
                inChannels: UInt32(w.inChannels),
                outChannels: UInt32(w.outChannels),
                kernelSize: UInt32(w.kernelSize),
                stride: UInt32(w.stride),
                dilation: 1,
                padLeft: UInt32(padLeft),
                padMode: padMode,
                flags: flags,
                histLen: 0
            ))
            return idx
        }

        func pushLin(rows: Int, w: LinearWeights, postGelu: Bool = false) -> Int {
            let idx = linParams.count
            let flags: UInt32 = postGelu ? 2 : 0
            linParams.append(MimiLinearParams(
                rows: UInt32(rows),
                inFeatures: UInt32(w.inFeatures),
                outFeatures: UInt32(w.outFeatures),
                flags: flags
            ))
            return idx
        }

        struct StageParamIds {
            let res1, res2, down: Int
        }
        func stageParams(_ idx: Int, _ lens: (inLen: Int, outLen: Int)) -> StageParamIds {
            let st = seanetStages[idx]
            return StageParamIds(
                res1: pushConv(inLen: lens.inLen, outLen: lens.inLen, w: st.res1, padLeft: st.res1.kernelSize - 1, preElu: true),
                res2: pushConv(inLen: lens.inLen, outLen: lens.inLen, w: st.res2, padLeft: 0, preElu: true, addRes: true),
                down: pushConv(inLen: lens.inLen, outLen: lens.outLen, w: st.downsample, padLeft: st.downsample.kernelSize - st.downsample.stride, preElu: true)
            )
        }
        let prefixIds = front.tiles.map { tile in
            let initial = pushConv(inLen: tile.samples, outLen: tile.samples, w: initConv, padLeft: initConv.kernelSize - 1)
            return (initial, (0 ..< front.prefixCount).map { stageParams($0, tile.stages[$0]) })
        }
        let tailId = assembled == nil ? nil : stageParams(front.prefixCount, stageLens[front.prefixCount])
        let pFinalConv = pushConv(inLen: len25Hz, outLen: len25Hz, w: finalConv, padLeft: finalConv.kernelSize - 1, preElu: true)
        let pDownsample = pushConv(
            inLen: len25Hz,
            outLen: len12Hz,
            w: downsampleConv,
            padLeft: downsampleConv.kernelSize - downsampleConv.stride,
            padMode: 1, // edge padding matching ConvDownsample1d
            preElu: false
        )

        let pTfQKV = pushLin(rows: len25Hz, w: tfLayers[0].qProj)
        let pTfFC1 = pushLin(rows: len25Hz, w: tfLayers[0].fc1, postGelu: true)
        let pTfFC2 = pushLin(rows: len25Hz, w: tfLayers[0].fc2)
        let pRvqProj = pushLin(rows: len12Hz, w: semanticInputProj)

        for q in 0 ..< cfg.validNumQuantizers {
            rvqParams.append(MimiRVQEncodeParams(
                frames: UInt32(len12Hz),
                codebookDim: UInt32(cfg.codebookDim),
                codebookSize: UInt32(cfg.codebookSize),
                quantizerIndex: UInt32(q),
                totalQuantizers: UInt32(cfg.validNumQuantizers)
            ))
        }

        let normParamsBuf = try runtime.makeConstantBuffer(
            MimiNormParams(rows: UInt32(len25Hz), dim: UInt32(cfg.hiddenSize), eps: cfg.normEps),
            label: "MimiEnc.NormP"
        )
        let dimsParamsBuf = try runtime.makeConstantBuffer(
            SIMD2<UInt32>(UInt32(len25Hz), UInt32(cfg.hiddenSize)),
            label: "MimiEnc.DimsP"
        )
        let ropeParamsBuf = try runtime.makeConstantBuffer(
            MimiRoPEParams(
                seqLen: UInt32(len25Hz),
                numHeads: UInt32(cfg.numAttentionHeads),
                headDim: UInt32(cfg.headDim),
                posOffset: 0,
                ropeTheta: cfg.ropeTheta,
                traditional: cfg.splitHalfRotary ? 0 : 1,
                maxSeqLen: UInt32(len25Hz)
            ),
            label: "MimiEnc.RoPEP"
        )
        let sdpaParamsBuf = try runtime.makeConstantBuffer(
            MimiSDPAParams(
                seqLen: UInt32(len25Hz),
                numHeads: UInt32(cfg.numAttentionHeads),
                headDim: UInt32(cfg.headDim),
                posOffset: 0,
                window: UInt32(cfg.slidingWindow ?? 0),
                scale: 1.0 / sqrt(Float(cfg.headDim)),
                kvRingCap: 0
            ),
            label: "MimiEnc.SDPAP"
        )
        let convParamBuf = try makeAlignedParamsBuffer(convParams, label: "MimiEnc.ConvP")
        let linParamBuf = try makeAlignedParamsBuffer(linParams, label: "MimiEnc.LinP")
        let rvqParamBuf = try makeAlignedParamsBuffer(rvqParams, label: "MimiEnc.RVQP")
        tempBuffers.append(contentsOf: [normParamsBuf, dimsParamsBuf, ropeParamsBuf, sdpaParamsBuf, convParamBuf, linParamBuf, rvqParamBuf])
        let slotStride = 64

        func encConv(
            _ encoder: any MTL4ComputeCommandEncoder,
            _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer,
            w: ConvWeights,
            outBuf: any MTLBuffer,
            resBuf: (any MTLBuffer)? = nil,
            outLen: Int,
            pIdx: Int,
            inputByteOffset: Int = 0
        ) {
            let input = inBuf.gpuAddress + UInt64(inputByteOffset)
            args.setAddress(input, index: 0)
            args.setAddress(w.weightAddr, index: 1)
            args.setAddress(w.hasBias ? w.biasAddr : outBuf.gpuAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress((resBuf ?? outBuf).gpuAddress, index: 4)
            args.setAddress(convParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 5)
            args.setAddress(outBuf.gpuAddress, index: 6)
            args.setAddress(input, index: 7)
            if useNAX, let naxPipe = conv1dNaxPipe, outLen >= 32 && w.inChannels >= 64 && w.outChannels >= 64 {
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

        func encLin(
            _ encoder: any MTL4ComputeCommandEncoder,
            _ args: any MTL4ArgumentTable,
            inBuf: any MTLBuffer,
            w: LinearWeights,
            outBuf: any MTLBuffer,
            rows: Int,
            pIdx: Int
        ) {
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(w.weightAddr, index: 1)
            args.setAddress(outBuf.gpuAddress, index: 2) // unused when hasBias == false
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress(outBuf.gpuAddress, index: 4)
            args.setAddress(linParamBuf.gpuAddress + UInt64(pIdx * slotStride), index: 5)
            if let naxPipe = linearNaxPipe, rows >= 32 && w.inFeatures >= 64 && w.outFeatures >= 64 {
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

        func encRVQStep(
            _ encoder: any MTL4ComputeCommandEncoder,
            _ args: any MTL4ArgumentTable,
            book: CodebookWeights,
            qIdx: Int
        ) {
            args.setAddress(rvqBuf.gpuAddress, index: 0)
            args.setAddress(book.embSumAddr, index: 1)
            args.setAddress(book.usageAddr, index: 2)
            args.setAddress(codesBuf.gpuAddress, index: 3)
            args.setAddress(rvqParamBuf.gpuAddress + UInt64(qIdx * slotStride), index: 4)
            encoder.setComputePipelineState(rvqEncodeStepPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: len12Hz, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        var latent12HzBuf: any MTLBuffer = bufA

        try beforeSubmit()
        try runtime.submitAndWait(temporaryBuffers: tempBuffers, retainedBuffers: [mapped.buffer]) { encoder, args in
            // --- Stage 1: SEANet causal encoder ---
            var curBuf: any MTLBuffer = bufA
            var altBuf: any MTLBuffer = bufB

            func stage(_ idx: Int, _ ids: StageParamIds, tile: FrontEnd.Tile?, step: Int) throws {
                let st = seanetStages[idx]
                let lens = tile?.stages[idx] ?? stageLens[idx]
                func capture(_ buffer: any MTLBuffer, _ op: Int, _ conv: ConvWeights) throws {
                    if let probe, let tile, idx < 3 {
                        try probe.capture(encoder, buffer, idx * 3 + op, step * conv.stride, conv.outChannels, tile)
                    }
                }

                // Resnet block.1 (preElu, k=3): cur -> alt
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encConv(encoder, args, inBuf: curBuf, w: st.res1, outBuf: altBuf, outLen: lens.inLen, pIdx: ids.res1)
                try capture(altBuf, 1, st.res1)

                // Resnet block.3 (preElu, k=1 + residual cur -> cur in place, race-free!)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encConv(encoder, args, inBuf: altBuf, w: st.res2, outBuf: curBuf, resBuf: curBuf, outLen: lens.inLen, pIdx: ids.res2)
                try capture(curBuf, 2, st.res2)

                // Downsample (preElu, k=2*ratio, stride=ratio): cur -> alt
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encConv(encoder, args, inBuf: curBuf, w: st.downsample, outBuf: altBuf, outLen: lens.outLen, pIdx: ids.down)
                try capture(altBuf, 3, st.downsample)

                swap(&curBuf, &altBuf)
            }

            for (tile, ids) in zip(front.tiles, prefixIds) {
                if assembled != nil { try Task.checkCancellation() }
                curBuf = bufA
                altBuf = bufB
                encConv(
                    encoder, args, inBuf: pcmBuf, w: initConv, outBuf: curBuf,
                    outLen: tile.samples, pIdx: ids.0, inputByteOffset: tile.firstSample * 4
                )
                try probe?.capture(encoder, curBuf, 0, 1, initConv.outChannels, tile)
                var step = 1
                for (idx, params) in ids.1.enumerated() {
                    try stage(idx, params, tile: tile, step: step)
                    step *= seanetStages[idx].downsample.stride
                }
                if let assembled {
                    let skip = tile.context / step
                    let valid = tile.stages[front.prefixCount - 1].outLen - skip
                    let rowBytes = seanetStages[front.prefixCount - 1].downsample.outChannels * 4
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                    encoder.copy(
                        sourceBuffer: curBuf, sourceOffset: skip * rowBytes, destinationBuffer: assembled,
                        destinationOffset: (tile.firstSample + tile.context) / step * rowBytes, size: valid * rowBytes
                    )
                    // The next tile reuses both scratch buffers. The full suffix also
                    // reads and overwrites the joined output in place.
                    encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                }
            }
            if let assembled, let tailId {
                curBuf = assembled
                altBuf = bufA
                try stage(front.prefixCount, tailId, tile: nil, step: FrontEnd.step)
                altBuf = bufB
            }

            // Final SEANet conv (preElu, k=3): cur -> alt
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encConv(encoder, args, inBuf: curBuf, w: finalConv, outBuf: altBuf, outLen: len25Hz, pIdx: pFinalConv)
            swap(&curBuf, &altBuf)

            // --- Stage 2: 8-layer Encoder Transformer (curBuf [len25Hz, hiddenSize]) ---
            let tfTotal = len25Hz * cfg.hiddenSize
            let halfHead = cfg.headDim / 2
            for layer in tfLayers {
                // LayerNorm 1: cur -> tfNormBuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(curBuf.gpuAddress, index: 0)
                args.setAddress(layer.norm1WeightAddr, index: 1)
                args.setAddress(layer.norm1BiasAddr, index: 2)
                args.setAddress(tfNormBuf.gpuAddress, index: 3)
                args.setAddress(normParamsBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(layerNormPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: len25Hz, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // Q, K, V projections (independent): tfNormBuf -> tfQBuf, tfKBuf, tfVBuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: tfNormBuf, w: layer.qProj, outBuf: tfQBuf, rows: len25Hz, pIdx: pTfQKV)
                encLin(encoder, args, inBuf: tfNormBuf, w: layer.kProj, outBuf: tfKBuf, rows: len25Hz, pIdx: pTfQKV)
                encLin(encoder, args, inBuf: tfNormBuf, w: layer.vProj, outBuf: tfVBuf, rows: len25Hz, pIdx: pTfQKV)

                // RoPE + KV write: tfQBuf in-place, tfKBuf -> tfKCacheBuf, tfVBuf -> tfVCacheBuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tfQBuf.gpuAddress, index: 0)
                args.setAddress(tfKBuf.gpuAddress, index: 1)
                args.setAddress(tfVBuf.gpuAddress, index: 2)
                args.setAddress(tfKCacheBuf.gpuAddress, index: 3)
                args.setAddress(tfVCacheBuf.gpuAddress, index: 4)
                args.setAddress(ropeParamsBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(ropeKVWritePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (halfHead + 15) / 16, height: cfg.numAttentionHeads, depth: len25Hz),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 1, depth: 1)
                )

                // Causal / sliding-window SDPA: -> tfSDPABuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tfQBuf.gpuAddress, index: 0)
                args.setAddress(tfKCacheBuf.gpuAddress, index: 1)
                args.setAddress(tfVCacheBuf.gpuAddress, index: 2)
                args.setAddress(tfSDPABuf.gpuAddress, index: 3)
                args.setAddress(sdpaParamsBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(sdpaPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: cfg.numAttentionHeads, height: len25Hz, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )

                // o_proj: tfSDPABuf -> tfNormBuf, then LayerScale + residual into curBuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: tfSDPABuf, w: layer.oProj, outBuf: tfNormBuf, rows: len25Hz, pIdx: pTfQKV)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tfNormBuf.gpuAddress, index: 0)
                args.setAddress(layer.attnScaleAddr, index: 1)
                args.setAddress(curBuf.gpuAddress, index: 2)
                args.setAddress(dimsParamsBuf.gpuAddress, index: 3)
                encoder.setComputePipelineState(scaleAddResPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (tfTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // LayerNorm 2: cur -> tfNormBuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(curBuf.gpuAddress, index: 0)
                args.setAddress(layer.norm2WeightAddr, index: 1)
                args.setAddress(layer.norm2BiasAddr, index: 2)
                args.setAddress(tfNormBuf.gpuAddress, index: 3)
                args.setAddress(normParamsBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(layerNormPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: len25Hz, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                // MLP: fc1 + GELU -> tfFFBuf, fc2 -> tfNormBuf, LayerScale + residual -> curBuf
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: tfNormBuf, w: layer.fc1, outBuf: tfFFBuf, rows: len25Hz, pIdx: pTfFC1)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: tfFFBuf, w: layer.fc2, outBuf: tfNormBuf, rows: len25Hz, pIdx: pTfFC2)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tfNormBuf.gpuAddress, index: 0)
                args.setAddress(layer.mlpScaleAddr, index: 1)
                args.setAddress(curBuf.gpuAddress, index: 2)
                args.setAddress(dimsParamsBuf.gpuAddress, index: 3)
                encoder.setComputePipelineState(scaleAddResPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (tfTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }

            // --- Stage 3: Edge-padded ConvDownsample1d (25 Hz -> 12.5 Hz) ---
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encConv(encoder, args, inBuf: curBuf, w: downsampleConv, outBuf: altBuf, outLen: len12Hz, pIdx: pDownsample)
            latent12HzBuf = altBuf

            // --- Stage 4: Split-RVQ Quantizer ---
            // Semantic quantizer (q = 0)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encLin(encoder, args, inBuf: latent12HzBuf, w: semanticInputProj, outBuf: rvqBuf, rows: len12Hz, pIdx: pRvqProj)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encRVQStep(encoder, args, book: semanticCodebook, qIdx: 0)

            // Acoustic quantizers (q = 1 ..< validNumQuantizers)
            if let acProj = acousticInputProj, !acousticCodebooks.isEmpty {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encLin(encoder, args, inBuf: latent12HzBuf, w: acProj, outBuf: rvqBuf, rows: len12Hz, pIdx: pRvqProj)
                for (aIdx, book) in acousticCodebooks.enumerated() {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encRVQStep(encoder, args, book: book, qIdx: 1 + aIdx)
                }
            }
        }

        // Fail-closed finite check on post-downsample latent (guards against NaN silently collapsing to code 0).
        let latentCount = len12Hz * cfg.hiddenSize
        let latentPtr = unsafe latent12HzBuf.contents().bindMemory(to: Float.self, capacity: latentCount)
        for i in 0 ..< latentCount {
            let v = unsafe latentPtr[i]
            if !v.isFinite {
                throw Metal4Error.gpuExecutionFailed("Mimi encoder produced non-finite latent activations.")
            }
        }

        var codes = [Int32](repeating: 0, count: codeCount)
        let codePtr = unsafe codesBuf.contents().bindMemory(to: Int32.self, capacity: codeCount)
        codes.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, codePtr, codesBytes)
            }
        }
        let cbLimit = Int32(cfg.codebookSize)
        for c in codes {
            guard c >= 0 && c < cbLimit else {
                throw Metal4Error.gpuExecutionFailed("Mimi encoder produced out-of-range codec token \(c).")
            }
        }
        return EncodedCodes(codes: codes, frameCount: len12Hz, numQuantizers: cfg.validNumQuantizers)
    }

    // MARK: - Helpers

    struct ActivationPlan {
        let stages: [(inLen: Int, outLen: Int)]
        let transformerRows: Int
        let codecRows: Int
        let elementsA: Int
        let elementsB: Int
    }

    /// Cut immediately after the third stride. One row at 200 Hz depends on samples
    /// [120j - 200, 120j + 119]. Both the core and left context preserve 64-row
    /// workgroup alignment. Even a one-sample tail retains the original kernel family.
    struct FrontEnd {
        static let core = 92_160
        static let overlap = 7_680
        static let step = 120

        struct Tile {
            let firstSample: Int
            let samples: Int
            let context: Int
            let stages: [(inLen: Int, outLen: Int)]
        }

        let tiles: [Tile]
        let prefixCount: Int
        let elementsA: Int
        let elementsB: Int
        let assemblyElements: Int
    }

    func frontEnd(samples: Int, layout: ActivationPlan, tiled: Bool) throws -> FrontEnd {
        guard tiled, samples > FrontEnd.core,
              configuration.numFilters == 64, configuration.seanetRatios == [4, 5, 6, 8],
              configuration.hiddenSize == 512, initConv.kernelSize == 7,
              seanetStages.allSatisfy({ $0.res1.kernelSize == 3 && $0.res2.kernelSize == 1 &&
                  $0.downsample.kernelSize == 2 * $0.downsample.stride }) else {
            return FrontEnd(
                tiles: [.init(firstSample: 0, samples: samples, context: 0, stages: layout.stages)],
                prefixCount: seanetStages.count, elementsA: layout.elementsA, elementsB: layout.elementsB,
                assemblyElements: 0
            )
        }
        let cut = 3
        let suffix = seanetStages[cut]
        let rows = layout.stages[cut].inLen
        let assembly = try checkedMul(rows, suffix.res2.outChannels, label: "MimiEnc.Assembly")
        var a = max(
            try checkedMul(rows, suffix.res1.outChannels, label: "MimiEnc.TailResidual"),
            try checkedMul(layout.transformerRows, suffix.downsample.outChannels, label: "MimiEnc.TailDown"),
            try checkedMul(layout.codecRows, downsampleConv.outChannels, label: "MimiEnc.TailCodes")
        )
        var b = try checkedMul(layout.transformerRows, finalConv.outChannels, label: "MimiEnc.TailFinal")
        var tiles: [FrontEnd.Tile] = []
        var copied = 0
        for first in stride(from: 0, to: samples, by: FrontEnd.core) {
            let context = first == 0 ? 0 : FrontEnd.overlap
            let local = min(FrontEnd.core, samples - first) + context
            let subplan = try activationPlan(samples: local)
            let valid = subplan.stages[cut].inLen - context / FrontEnd.step
            guard copied == first / FrontEnd.step, valid > 0, valid <= rows - copied else {
                throw Metal4Error.invalidInput("Invalid encoder tile range.")
            }
            copied += valid
            a = max(a, subplan.elementsA)
            b = max(b, subplan.elementsB)
            tiles.append(.init(firstSample: first - context, samples: local, context: context, stages: subplan.stages))
        }
        guard copied == rows else {
            throw Metal4Error.invalidInput("Incomplete encoder tile coverage.")
        }
        return FrontEnd(tiles: tiles, prefixCount: cut, elementsA: a, elementsB: b, assemblyElements: assembly)
    }

    /// Track the destination of each write in encode. The residual output overwrites
    /// its input, then downsampling swaps the two roles. Never infer B by halving A.
    func activationPlan(samples: Int) throws -> ActivationPlan {
        guard samples > 0, samples <= Int(Int32.max) else {
            throw Metal4Error.invalidInput("Mimi encoder sample count out of bounds.")
        }
        var stages: [(inLen: Int, outLen: Int)] = []
        stages.reserveCapacity(seanetStages.count)
        var a = 0, b = 0
        func write(toA: Bool, rows: Int, channels: Int) throws {
            let elements = try checkedMul(rows, channels, label: "MimiEnc.Activation")
            if toA { a = max(a, elements) } else { b = max(b, elements) }
        }
        var currentIsA = true
        var rows = samples
        try write(toA: true, rows: rows, channels: initConv.outChannels)
        for stage in seanetStages {
            let next = Self.downsampledRows(rows, stride: stage.downsample.stride)
            try write(toA: !currentIsA, rows: rows, channels: stage.res1.outChannels)
            try write(toA: currentIsA, rows: rows, channels: stage.res2.outChannels)
            try write(toA: !currentIsA, rows: next, channels: stage.downsample.outChannels)
            stages.append((rows, next))
            currentIsA.toggle()
            rows = next
        }
        guard rows > 0, rows <= configuration.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Mimi encoder 25Hz frame count out of bounds.")
        }
        // The final convolution writes to the alternate buffer. Transformer residuals
        // update it in place. Edge-padded downsampling writes the other buffer.
        try write(toA: !currentIsA, rows: rows, channels: finalConv.outChannels)
        currentIsA.toggle()
        let codecRows = Self.downsampledRows(rows, stride: downsampleConv.stride)
        try write(toA: !currentIsA, rows: codecRows, channels: downsampleConv.outChannels)
        return ActivationPlan(
            stages: stages, transformerRows: rows, codecRows: codecRows, elementsA: a, elementsB: b
        )
    }

    /// Streamable convolution pads by effective kernel size minus stride, then adds the
    /// final incomplete stride. The positive output length is exactly ceil(rows / stride).
    private static func downsampledRows(_ rows: Int, stride: Int) -> Int {
        (rows - 1) / stride + 1
    }

    private func checkedMul(_ a: Int, _ b: Int, label: String) throws -> Int {
        let (prod, ovf) = a.multipliedReportingOverflow(by: b)
        guard !ovf, prod >= 0 else {
            throw Metal4Error.invalidInput("\(label) size overflowed (\(a) * \(b)).")
        }
        return prod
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
