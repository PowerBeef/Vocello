import Foundation
import MLXAudioCore
@preconcurrency import MLX
@preconcurrency import MLXLMCommon
import MLXNN

// MARK: - RoPE helpers

/// One step's rotary phase for the talker: `cos`, the sine with the sign of
/// its first half flipped, and the index that swaps the two halves of the
/// last axis.
///
/// The reference rotation is `x * cos + rotateHalf(x) * sin` with
/// `rotateHalf(x) = [-x2, x1]`. Folding the sign into the sine gives
/// `x * cos + [x2, x1] * [-sin1, sin2]`, the same products with the same
/// rounding (`(-a) * b` and `a * (-b)` are the same IEEE value), in one
/// gather where the reference form needs a negation and a two-part
/// concatenation: two kernel launches fewer for each of the query and the key
/// in every layer (RF-46).
struct TalkerRotaryPhase {
    let cos: MLXArray
    let signedSin: MLXArray
    let halfSwap: MLXArray

    /// Rotates `q` and `k` (`[batch, heads, length, headDim]`).
    func rotate(_ q: MLXArray, _ k: MLXArray) -> (MLXArray, MLXArray) {
        let cosE = expandedDimensions(cos, axis: 1)
        let sinE = expandedDimensions(signedSin, axis: 1)
        let qEmbed = q * cosE + take(q, halfSwap, axis: -1) * sinE
        let kEmbed = k * cosE + take(k, halfSwap, axis: -1) * sinE
        return (qEmbed, kEmbed)
    }
}

// MARK: - Compute inv_freq for RoPE

private func computeInvFreq(dim: Int, base: Float) -> MLXArray {
    let arange = MLXArray(stride(from: 0, to: dim, by: 2)).asType(.float32)
    let exponent = arange / Float(dim)
    return 1.0 / MLXArray(base).pow(exponent)
}

private let compiledTalkerSwiGLU: @Sendable (MLXArray, MLXArray) -> MLXArray = {
    compile(shapeless: true) { gate, up in
        silu(gate) * up
    }
}()

// MARK: - Multimodal Rotary Embedding (3D MRoPE)

final class TalkerRotaryEmbedding: Module {
    let dim: Int
    let maxPositionEmbeddings: Int
    let base: Float
    let mropeSection: [Int]
    let _invFreq: MLXArray
    /// Cached device constants of `TalkerRotaryPhase`, prefixed with `_` so
    /// `Module` parameter reflection ignores them and checkpoint `update(parameters:verify: .all)`
    /// sees only checkpoint weights (R321-03).
    let _halfSwap: MLXArray
    let _sineSigns: MLXArray

    init(dim: Int, maxPositionEmbeddings: Int = 32768, base: Float = 10000.0, mropeSection: [Int]? = nil) {
        self.dim = dim
        self.maxPositionEmbeddings = maxPositionEmbeddings
        self.base = base
        self.mropeSection = mropeSection ?? [24, 20, 20]
        let invFreq = computeInvFreq(dim: dim, base: base)
        let half = dim / 2
        let halfSwap = MLXArray((0 ..< dim).map { Int32($0 < half ? $0 + half : $0 - half) })
        let sineSigns = MLXArray((0 ..< dim).map { Float($0 < half ? -1 : 1) })
        eval(invFreq, halfSwap, sineSigns)
        self._invFreq = invFreq
        self._halfSwap = halfSwap
        self._sineSigns = sineSigns
    }

    func applyInterleavedMrope(_ freqs: MLXArray, mropeSection sec: [Int]) -> MLXArray {
        let headDimHalf = freqs.dim(-1)
        let freqsT = freqs[0]
        let freqsH = freqs[1]
        let freqsW = freqs[2]

        let indices = MLXArray(0 ..< headDimHalf)
        let hLength = sec[1] * 3
        let wLength = sec[2] * 3

        let mod3 = indices % 3
        let isH: MLXArray = mod3 .== 1
        let isW: MLXArray = mod3 .== 2
        let ltH: MLXArray = indices .< MLXArray(hLength)
        let ltW: MLXArray = indices .< MLXArray(wLength)
        let hMask = isH .&& ltH
        let wMask = isW .&& ltW

        let hMaskR = hMask.reshaped(1, 1, headDimHalf)
        let wMaskR = wMask.reshaped(1, 1, headDimHalf)

        var combined = which(hMaskR, freqsH, freqsT)
        combined = which(wMaskR, freqsW, combined)
        return combined
    }

    func callAsFunction(_ x: MLXArray, positionIds: MLXArray) -> TalkerRotaryPhase {
        let combined: MLXArray
        if positionIds.ndim == 2 {
            // 1-D sequential positions have identical T/H/W coordinates, so 3-D
            // broadcast + interleaved M-RoPE selection collapses identically to
            // a single 2-D outer product (bit-identical, verified by Qwen3TalkerRotaryPhaseTests).
            let invFreqExpanded = broadcast(
                _invFreq.reshaped(1, _invFreq.dim(0), 1).asType(.float32),
                to: [positionIds.dim(0), _invFreq.dim(0), 1]
            )
            let pos = expandedDimensions(positionIds.asType(.float32), axis: 1)
            combined = swappedAxes(matmul(invFreqExpanded, pos), 1, 2)
        } else {
            let invFreqExpanded = broadcast(
                _invFreq.reshaped(1, 1, _invFreq.dim(0), 1).asType(.float32),
                to: [3, positionIds.dim(1), _invFreq.dim(0), 1]
            )
            let pos = expandedDimensions(positionIds.asType(.float32), axis: 2)
            let freqsRaw = matmul(invFreqExpanded, pos)
            let freqs = swappedAxes(freqsRaw, 2, 3)
            combined = applyInterleavedMrope(freqs, mropeSection: mropeSection)
        }

        let emb = concatenated([combined, combined], axis: -1)
        let cosVal = MLX.cos(emb).asType(x.dtype)
        // The sign is applied in float32, before the cast: negation is exact
        // and rounding is symmetric, so this is the cast sine with its first
        // half negated.
        let signedSin = (MLX.sin(emb) * _sineSigns).asType(x.dtype)
        return TalkerRotaryPhase(
            cos: cosVal,
            signedSin: signedSin,
            halfSwap: _halfSwap
        )
    }
}

// MARK: - Standard Rotary Embedding (for Code Predictor)

final class Qwen3TTSRotaryEmbedding: Module {
    let dim: Int
    let _invFreq: MLXArray

    init(dim: Int, maxPositionEmbeddings: Int = 32768, base: Float = 10000.0) {
        self.dim = dim
        self._invFreq = computeInvFreq(dim: dim, base: base)
    }

    func callAsFunction(_ x: MLXArray, positionIds: MLXArray) -> (MLXArray, MLXArray) {
        let inv = expandedDimensions(_invFreq, axes: [0, 2])
        let pos = expandedDimensions(positionIds.asType(.float32), axis: 1)
        let freqs = swappedAxes(matmul(inv, pos), 1, 2)
        let emb = concatenated([freqs, freqs], axis: -1)
        return (MLX.cos(emb).asType(x.dtype), MLX.sin(emb).asType(x.dtype))
    }
}

// MARK: - Talker Attention

final class TalkerAttention: Module {
    let numHeads: Int
    let numKvHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm
    /// The query, key and value projections as one product for a one-row
    /// step (RF-46); nil until `fuseProjections()` runs on a quantized
    /// checkpoint.
    private(set) var fusedQKV: FusedQuantizedProjection?

    /// Call once the parameters are loaded and evaluated.
    @discardableResult
    func fuseProjections() -> FusedProjectionSummary {
        let result = FusedQuantizedProjection.fuseWithSummary([qProj, kProj, vProj])
        fusedQKV = result.projection
        return result.summary
    }

    init(config: Qwen3TTSTalkerConfig, layerIdx: Int) {
        self.numHeads = config.numAttentionHeads
        self.numKvHeads = config.numKeyValueHeads
        self.headDim = config.headDim
        self.scale = 1.0 / Foundation.sqrt(Float(headDim))

        _qProj.wrappedValue = Linear(config.hiddenSize, numHeads * headDim, bias: config.attentionBias)
        _kProj.wrappedValue = Linear(config.hiddenSize, numKvHeads * headDim, bias: config.attentionBias)
        _vProj.wrappedValue = Linear(config.hiddenSize, numKvHeads * headDim, bias: config.attentionBias)
        _oProj.wrappedValue = Linear(numHeads * headDim, config.hiddenSize, bias: config.attentionBias)
        _qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        _kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
    }

    func callAsFunction(
        _ x: MLXArray,
        positionEmbeddings: TalkerRotaryPhase,
        mask: MLXArray? = nil,
        cache: (any KVCache)? = nil
    ) -> MLXArray {
        let (batch, seqLen, _) = (x.dim(0), x.dim(1), x.dim(2))

        let projected: [MLXArray]
        if let fusedQKV, fusedQKV.projects(x) {
            projected = fusedQKV(x)
        } else {
            projected = [qProj(x), kProj(x), vProj(x)]
        }
        var q = projected[0].reshaped(batch, seqLen, numHeads, headDim)
        var k = projected[1].reshaped(batch, seqLen, numKvHeads, headDim)
        var v = projected[2].reshaped(batch, seqLen, numKvHeads, headDim)

        q = qNorm(q)
        k = kNorm(k)

        q = q.transposed(0, 2, 1, 3)
        k = k.transposed(0, 2, 1, 3)
        v = v.transposed(0, 2, 1, 3)

        (q, k) = positionEmbeddings.rotate(q, k)

        // attentionWithCacheUpdate is behavior-identical for plain caches
        // (cache.update + the same fused SDPA) and additionally dispatches
        // QuantizedKVCache to quantizedScaledDotProductAttention — required
        // for the opt-in talker KV quantization (QVOICE_TALKER_KV_QUANT).
        let output = MLXLMCommon.attentionWithCacheUpdate(
            queries: q, keys: k, values: v, cache: cache, scale: scale,
            mask: mask.map { .array($0) } ?? .none
        )

        return oProj(output.transposed(0, 2, 1, 3).reshaped(batch, seqLen, -1))
    }
}

// MARK: - Talker MLP (SwiGLU)

final class TalkerMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(config: Qwen3TTSTalkerConfig) {
        _gateProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        _upProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        _downProj.wrappedValue = Linear(config.intermediateSize, config.hiddenSize, bias: false)
    }

    /// The gate and up projections as one product for a one-row step
    /// (RF-46); nil until `fuseProjections()` runs on a quantized checkpoint.
    private(set) var fusedGateUp: FusedQuantizedProjection?

    /// Call once the parameters are loaded and evaluated.
    @discardableResult
    func fuseProjections() -> FusedProjectionSummary {
        let result = FusedQuantizedProjection.fuseWithSummary([gateProj, upProj])
        fusedGateUp = result.projection
        return result.summary
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        if let fusedGateUp, fusedGateUp.projects(x) {
            let projected = fusedGateUp(x)
            return downProj(compiledTalkerSwiGLU(projected[0], projected[1]))
        }
        return downProj(compiledTalkerSwiGLU(gateProj(x), upProj(x)))
    }
}

// MARK: - ResizeMLP (text projection)

final class ResizeMLP: Module {
    @ModuleInfo(key: "linear_fc1") var fc1: Linear
    @ModuleInfo(key: "linear_fc2") var fc2: Linear

    init(inputSize: Int, intermediateSize: Int, outputSize: Int, bias: Bool = false) {
        _fc1.wrappedValue = Linear(inputSize, intermediateSize, bias: bias)
        _fc2.wrappedValue = Linear(intermediateSize, outputSize, bias: bias)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        fc2(silu(fc1(x)))
    }
}

// MARK: - Talker Decoder Layer

final class TalkerDecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: TalkerAttention
    @ModuleInfo var mlp: TalkerMLP
    @ModuleInfo(key: "input_layernorm") var inputLayernorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayernorm: RMSNorm

    init(config: Qwen3TTSTalkerConfig, layerIdx: Int) {
        _selfAttn.wrappedValue = TalkerAttention(config: config, layerIdx: layerIdx)
        _mlp.wrappedValue = TalkerMLP(config: config)
        _inputLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        _postAttentionLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
    }

    func callAsFunction(
        _ x: MLXArray,
        positionEmbeddings: TalkerRotaryPhase,
        mask: MLXArray? = nil,
        cache: (any KVCache)? = nil
    ) -> MLXArray {
        var out = x + selfAttn(inputLayernorm(x), positionEmbeddings: positionEmbeddings, mask: mask, cache: cache)
        out = out + mlp(postAttentionLayernorm(out))
        return out
    }
}

// MARK: - Talker Model (inner)

final class Qwen3TTSTalkerModel: Module {
    let config: Qwen3TTSTalkerConfig

    @ModuleInfo(key: "codec_embedding") var codecEmbedding: Embedding
    /// The text embedding as a parameter; nil when `textEmbeddingRows` reads
    /// it from the checkpoint file instead (RF-47), so the table is neither a
    /// checkpoint key of this module nor resident.
    @ModuleInfo(key: "text_embedding") var textEmbedding: Embedding?
    let textEmbeddingRows: Qwen3TextEmbeddingRows?
    let layers: [TalkerDecoderLayer]
    @ModuleInfo var norm: RMSNorm
    let rotaryEmb: TalkerRotaryEmbedding
    /// Telemetry hook: identifies which KV-cache implementation was
    /// last created by this model instance (`quantized`, `simple`, or
    /// `rotating`). Updated by `makeCache()` and `makeRotatingCache()`.
    var latestCreatedCacheType: String = "unknown"

    init(config: Qwen3TTSTalkerConfig, textEmbeddingRows: Qwen3TextEmbeddingRows? = nil) {
        self.config = config
        self.textEmbeddingRows = textEmbeddingRows
        _codecEmbedding.wrappedValue = Embedding(embeddingCount: config.vocabSize, dimensions: config.hiddenSize)
        _textEmbedding.wrappedValue = textEmbeddingRows == nil
            ? Embedding(embeddingCount: config.textVocabSize, dimensions: config.textHiddenSize)
            : nil
        self.layers = (0 ..< config.numHiddenLayers).map { TalkerDecoderLayer(config: config, layerIdx: $0) }
        _norm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        self.rotaryEmb = TalkerRotaryEmbedding(
            dim: config.headDim,
            maxPositionEmbeddings: config.maxPositionEmbeddings,
            base: config.ropeTheta,
            mropeSection: config.mropeSection
        )
    }

    func callAsFunction(
        _ inputsEmbeds: MLXArray,
        positionIds: MLXArray? = nil,
        mask: MLXArray? = nil,
        cache: [any KVCache]? = nil
    ) -> MLXArray {
        let (batch, seqLen, _) = (inputsEmbeds.dim(0), inputsEmbeds.dim(1), inputsEmbeds.dim(2))

        let offset: Int = cache?.first?.offset ?? 0

        // DA-04 E4-04: a multi-token step on a non-empty cache runs as single-token
        // steps. That is the shape every cache attends exactly (a plain or
        // quantized cache, and a rotating cache that keeps its pinned prefix
        // while its window slides), so the chunk matches step-by-step decoding.
        // No production path sends one: the prefill runs on an empty cache and
        // every later step is a single position.
        if offset > 0, seqLen > 1, mask == nil {
            let steps = (0 ..< seqLen).map { index in
                self(
                    inputsEmbeds[0..., index ..< (index + 1), 0...],
                    positionIds: positionIds.map { $0[.ellipsis, index ..< (index + 1)] },
                    cache: cache
                )
            }
            return concatenated(steps, axis: 1)
        }

        let posIds: MLXArray
        if let positionIds {
            posIds = positionIds
        } else {
            let pos = MLXArray(Int32(offset) ..< Int32(offset + seqLen)).reshaped(1, seqLen)
            posIds = broadcast(pos, to: [batch, seqLen])
        }

        let posEmbeddings = rotaryEmb(inputsEmbeds, positionIds: posIds)

        var causalMask = mask
        if causalMask == nil, seqLen > 1 {
            // Only the prefill on an empty cache gets here (see above), where
            // queries and keys are the same positions, so the square mask is exact.
            causalMask = MultiHeadAttention.createAdditiveCausalMask(seqLen).asType(inputsEmbeds.dtype)
        }

        var x = inputsEmbeds
        for (i, layer) in layers.enumerated() {
            x = layer(x, positionEmbeddings: posEmbeddings, mask: causalMask, cache: cache?[i])
        }
        return norm(x)
    }

    /// `kvQuantBits` is the model's gated load-time diagnostic
    /// (`Qwen3LoadTimeDiagnosticOverrides.talkerKVQuantBits`); nil in production.
    func makeCache(kvQuantBits: Int? = nil) -> [any KVCache] {
        if let bits = kvQuantBits {
            latestCreatedCacheType = "quantized"
            return layers.map { _ in QuantizedKVCache(groupSize: 64, bits: bits) }
        }
        latestCreatedCacheType = "simple"
        return layers.map { _ in KVCacheSimple() }
    }

    /// Sliding-window KV cache for constrained tiers (iOS / low-end Mac): keeps the
    /// first `keep` positions (the conditioning prefix — control + full text) pinned
    /// forever and rotates only generated audio-codec tokens beyond a window of
    /// `window` positions. Caps peak KV at `keep + window` instead of growing with
    /// audio length. The window is supplied by the immutable request memory policy.
    /// NEVER quantized (RotatingKVCache.toQuantized is unimplemented upstream).
    func makeRotatingCache(keep: Int, window: Int) -> [any KVCache] {
        latestCreatedCacheType = "rotating"
        return layers.map { _ in RotatingKVCache(maxSize: keep + window, keep: keep, step: 256) }
    }
}

// MARK: - Talker for Conditional Generation (full model)

final class Qwen3TTSTalkerForConditionalGeneration: Module {
    let config: Qwen3TTSTalkerConfig
    @ModuleInfo var model: Qwen3TTSTalkerModel
    @ModuleInfo(key: "text_projection") var textProjection: ResizeMLP
    @ModuleInfo(key: "codec_head") var codecHead: Linear
    @ModuleInfo(key: "code_predictor") var codePredictor: Qwen3TTSCodePredictor

    /// `textEmbeddingRows` reads the text embedding from the checkpoint file;
    /// without it the table is a parameter of the model.
    init(config: Qwen3TTSTalkerConfig, textEmbeddingRows: Qwen3TextEmbeddingRows? = nil) {
        self.config = config
        _model.wrappedValue = Qwen3TTSTalkerModel(config: config, textEmbeddingRows: textEmbeddingRows)
        _textProjection.wrappedValue = ResizeMLP(
            inputSize: config.textHiddenSize,
            intermediateSize: config.textHiddenSize,
            outputSize: config.hiddenSize,
            bias: true
        )
        _codecHead.wrappedValue = Linear(config.hiddenSize, config.vocabSize, bias: false)

        let cpConfig = config.codePredictorConfig ?? {
            let json = "{}".data(using: .utf8)!
            return try! JSONDecoder().decode(Qwen3TTSTalkerCodePredictorConfig.self, from: json)
        }()
        _codePredictor.wrappedValue = Qwen3TTSCodePredictor(config: cpConfig, talkerHiddenSize: config.hiddenSize)
    }

    func getInputEmbeddings() -> Embedding { model.codecEmbedding }

    /// The text embeddings of `ids`, shaped `ids.shape + [textHiddenSize]`:
    /// read from the checkpoint file when the model was loaded that way,
    /// from the embedding parameter otherwise. The two give the same bits.
    func embedText(_ ids: MLXArray) throws -> MLXArray {
        if let rows = model.textEmbeddingRows {
            return try rows.embed(ids)
        }
        guard let embedding = model.textEmbedding else {
            throw AudioGenerationError.modelNotInitialized("Text embedding not loaded")
        }
        return embedding(ids)
    }

    func callAsFunction(
        _ inputsEmbeds: MLXArray,
        positionIds: MLXArray? = nil,
        mask: MLXArray? = nil,
        cache: [any KVCache]? = nil
    ) -> (MLXArray, MLXArray) {
        let hiddenStates = model(inputsEmbeds, positionIds: positionIds, mask: mask, cache: cache)
        let logits = codecHead(hiddenStates)
        return (logits, hiddenStates)
    }

    func makeCache(kvQuantBits: Int? = nil) -> [any KVCache] {
        model.makeCache(kvQuantBits: kvQuantBits)
    }

    /// Fuses the projections that share an input, in the talker and in the
    /// code predictor (RF-46). Call once the parameters are loaded and
    /// evaluated; a float checkpoint is left as it is.
    @discardableResult
    func fuseProjections() -> FusedProjectionSummary {
        var summary = FusedProjectionSummary.zero
        for layer in model.layers {
            summary.formUnion(layer.selfAttn.fuseProjections())
            summary.formUnion(layer.mlp.fuseProjections())
        }
        summary.formUnion(codePredictor.fuseProjections())
        return summary
    }

    func makeRotatingCache(keep: Int, window: Int) -> [any KVCache] {
        model.makeRotatingCache(keep: keep, window: window)
    }

    static func sanitize(weights: [String: MLXArray]) -> [String: MLXArray] {
        var sanitized = [String: MLXArray]()
        for (k, v) in weights {
            guard k.hasPrefix("talker.") else { continue }
            let newKey = String(k.dropFirst("talker.".count))
            sanitized[newKey] = v
        }
        return sanitized
    }
}
