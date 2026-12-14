#include <metal_stdlib>
#include <metal_simdgroup_matrix>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
using namespace metal;
using namespace mpp::tensor_ops;

// ---------------------------------------------------------------------------
// Qwen3-TTS 12Hz Mimi Speech Tokenizer (Decoder & Encoder) Metal 4 Kernels
//
// All weights are read ZERO-COPY directly from MAP_SHARED FP32
// speech_tokenizer/model.safetensors (+0 MB phys_footprint, <10 ms load) in
// their native PyTorch layouts ([cOut, cIn, K] for Conv1d, [cIn, cOut, K] for
// ConvTranspose1d, [outF, inF] for Linear), handling arbitrary 4-byte offsets
// without misaligned float4 loads.
//
// All activations stay channels-last [T, C] in strict IEEE FP32 (zero TF32).
// ---------------------------------------------------------------------------

struct MimiConv1dParams {
    uint32_t inLen;
    uint32_t outLen;
    uint32_t inChannels;
    uint32_t outChannels;
    uint32_t kernelSize;
    uint32_t stride;
    uint32_t dilation;
    uint32_t padLeft;
    uint32_t padMode; // 0: constant zero, 1: edge clamp
    uint32_t flags;   // bit 0: hasBias, bit 1: preElu, bit 2: addResidual, bit 3: clampMinus1To1, bit 4: hasPostSnake
    uint32_t histLen; // leading causal frames served directly from hist buffer (0: disabled)
};

struct MimiConvTranspose1dParams {
    uint32_t inLen;
    uint32_t outLen;
    uint32_t inChannels;
    uint32_t outChannels;
    uint32_t kernelSize;
    uint32_t stride;
    uint32_t dropLeft; // 0 in batch/first-chunk, stride in overlap-and-discard streaming
    uint32_t flags;    // bit 0: hasBias
    uint32_t histLen;  // leading overlap frames served directly from hist buffer (0: disabled)
};

struct MimiDWConv1dParams {
    uint32_t inLen;
    uint32_t outLen;
    uint32_t channels;
    uint32_t kernelSize;
    uint32_t padLeft;
    uint32_t histLen;  // leading causal frames served directly from hist buffer (0: disabled)
};

struct MimiLinearParams {
    uint32_t rows;
    uint32_t inFeatures;
    uint32_t outFeatures;
    uint32_t flags; // bit 0: hasBias, bit 1: postGelu, bit 2: addResidual
};

struct MimiNormParams {
    uint32_t rows;
    uint32_t dim;
    float eps;
};

struct MimiRoPEParams {
    uint32_t seqLen;
    uint32_t numHeads;
    uint32_t headDim;
    uint32_t posOffset;
    float ropeTheta;
    uint32_t traditional; // 0: split-half rotate_half (decoder), 1: interleaved pairs (Stage A encoder)
    uint32_t maxSeqLen;   // KV cache capacity along time dimension
};

struct MimiSDPAParams {
    uint32_t seqLen;
    uint32_t numHeads;
    uint32_t headDim;
    uint32_t posOffset;
    uint32_t window;    // 0: full causal, >0: sliding window (k > q - window)
    float scale;
    uint32_t kvRingCap; // 0: linear KV cache [pos], >0: bounded ring KV cache [pos % kvRingCap]
};

struct MimiRVQCodebookRef {
    uint64_t embSumAddr;
    uint64_t usageAddr;
};

struct MimiRVQDecodeParams {
    uint32_t frames;
    uint32_t numQuantizers; // total quantizers in codes [frames, numQuantizers]
    uint32_t codebookDim;   // 256
    uint32_t codebookSize;  // 2048
    float eps;              // 1e-5
};

struct MimiRVQEncodeParams {
    uint32_t frames;
    uint32_t codebookDim;   // 256
    uint32_t codebookSize;  // 2048
    uint32_t quantizerIndex;
    uint32_t totalQuantizers;
};

inline float mimi_elu(float x) {
    if (x > 0.0f) return x;
    if (abs(x) < 1e-4f) {
        return x + 0.5f * x * x + (1.0f / 6.0f) * x * x * x;
    }
    return exp(x) - 1.0f;
}

inline float mimi_silu(float x) {
    if (x >= 0.0f) {
        return x / (1.0f + exp(-x));
    }
    float e = exp(x);
    return x * (e / (1.0f + e));
}

inline float mimi_erff(float x) {
    // Abramowitz & Stegun 7.1.26 minimax approximation (max error < 1.5e-7, ~1 ULP FP32).
    if (isnan(x)) return NAN;
    float sign = (x < 0.0f) ? -1.0f : 1.0f;
    float ax = abs(x);
    if (ax > 6.0f) return sign;
    float t = 1.0f / (1.0f + 0.3275911f * ax);
    float poly = ((((1.061405429f * t - 1.453152027f) * t) + 1.421413741f) * t - 0.284496736f) * t + 0.254829592f;
    return sign * (1.0f - poly * t * exp(-ax * ax));
}

inline float mimi_gelu(float x) {
    return 0.5f * x * (1.0f + mimi_erff(x * 0.7071067811865475244f));
}

// ---------------------------------------------------------------------------
// 1. Split-RVQ Decode (zero-copy directly from MAP_SHARED embedding_sum & cluster_usage)
//    Produces firstOut [T, 256] and restOut [T, 256] in one pass!
// ---------------------------------------------------------------------------
kernel void vocello_mimi_rvq_decode_f32(
    device const int32_t* codes [[buffer(0)]],       // [frames, numQuantizers]
    device const MimiRVQCodebookRef* refs [[buffer(1)]], // [numQuantizers]
    device float* firstOut [[buffer(2)]],            // [frames, codebookDim]
    device float* restOut [[buffer(3)]],             // [frames, codebookDim]
    constant MimiRVQDecodeParams& p [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint d = gid.x;
    uint t = gid.y;
    if (d >= p.codebookDim || t >= p.frames) return;

    uint64_t codeBase = uint64_t(t) * uint64_t(p.numQuantizers);

    // Semantic quantizer (index 0)
    int32_t c0 = codes[codeBase];
    if (c0 < 0 || uint(c0) >= p.codebookSize) c0 = 0;
    device const float* emb0 = (device const float*)refs[0].embSumAddr;
    device const float* use0 = (device const float*)refs[0].usageAddr;
    float u0 = use0[uint(c0)];
    u0 = (u0 < p.eps) ? p.eps : u0;
    firstOut[uint64_t(t) * uint64_t(p.codebookDim) + uint64_t(d)] =
        emb0[uint64_t(c0) * uint64_t(p.codebookDim) + uint64_t(d)] / u0;

    // Acoustic quantizers (indices 1 ..< numQuantizers)
    float sumRest = 0.0f;
    for (uint q = 1; q < p.numQuantizers; ++q) {
        int32_t cq = codes[codeBase + uint64_t(q)];
        if (cq < 0 || uint(cq) >= p.codebookSize) cq = 0;
        device const float* embQ = (device const float*)refs[q].embSumAddr;
        device const float* useQ = (device const float*)refs[q].usageAddr;
        float uq = useQ[uint(cq)];
        uq = (uq < p.eps) ? p.eps : uq;
        sumRest += embQ[uint64_t(cq) * uint64_t(p.codebookDim) + uint64_t(d)] / uq;
    }
    restOut[uint64_t(t) * uint64_t(p.codebookDim) + uint64_t(d)] = sumRest;
}

// ---------------------------------------------------------------------------
// 2. Tiled Strict-FP32 simdgroup_float8x8 Linear GEMM: Y = X * W^T (+ bias, GELU, residual)
//    W is [outFeatures, inFeatures] FP32 (arbitrary 4B alignment safe!).
// ---------------------------------------------------------------------------
kernel void vocello_mimi_linear_tiled_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiLinearParams& p [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint colBase = tgid.x * 32u;
    const uint rowBase = tgid.y * 32u;
    const uint K = p.inFeatures;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool postGelu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;

    threadgroup float xTile[32 * 16];
    threadgroup float wTile[16 * 32];
    threadgroup float outTile[32 * 32];

    simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;
    const uint loadRow = tid >> 2;
    const uint loadCol4 = (tid & 3u) << 2;
    const uint rLoad = rowBase + loadRow;
    const uint cLoad = colBase + loadRow;
    const bool rValid = (rLoad < p.rows);
    const bool cValid = (cLoad < p.outFeatures);
    const uint64_t xRowBase = rValid ? (uint64_t(rLoad) * uint64_t(K)) : 0ULL;
    const uint64_t wRowBase = cValid ? (uint64_t(cLoad) * uint64_t(K)) : 0ULL;

    for (uint kBase = 0; kBase < K; kBase += 16u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint k = kBase + loadCol4;
        uint xIdx = loadRow * 16u + loadCol4;
        if (rValid && k + 3u < K) {
            device const float* xp = x + xRowBase + uint64_t(k);
            xTile[xIdx + 0u] = xp[0];
            xTile[xIdx + 1u] = xp[1];
            xTile[xIdx + 2u] = xp[2];
            xTile[xIdx + 3u] = xp[3];
        } else {
            for (uint u = 0; u < 4u; ++u) {
                xTile[xIdx + u] = (rValid && (k + u) < K) ? x[xRowBase + uint64_t(k + u)] : 0.0f;
            }
        }

        if (cValid && k + 3u < K) {
            device const float* wp = weight + wRowBase + uint64_t(k);
            wTile[(loadCol4 + 0u) * 32u + loadRow] = wp[0];
            wTile[(loadCol4 + 1u) * 32u + loadRow] = wp[1];
            wTile[(loadCol4 + 2u) * 32u + loadRow] = wp[2];
            wTile[(loadCol4 + 3u) * 32u + loadRow] = wp[3];
        } else {
            for (uint u = 0; u < 4u; ++u) {
                wTile[(loadCol4 + u) * 32u + loadRow] = (cValid && (k + u) < K) ? weight[wRowBase + uint64_t(k + u)] : 0.0f;
            }
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);

        #pragma unroll
        for (uint ki = 0; ki < 16u; ki += 8u) {
            simdgroup_float8x8 a0, a1, b0, b1;
            simdgroup_load(a0, xTile + sgRow * 16u + ki, 16);
            simdgroup_load(a1, xTile + (sgRow + 8u) * 16u + ki, 16);
            simdgroup_load(b0, wTile + ki * 32u + sgCol, 32);
            simdgroup_load(b1, wTile + ki * 32u + (sgCol + 8u), 32);
            simdgroup_multiply_accumulate(acc00, a0, b0, acc00);
            simdgroup_multiply_accumulate(acc01, a0, b1, acc01);
            simdgroup_multiply_accumulate(acc10, a1, b0, acc10);
            simdgroup_multiply_accumulate(acc11, a1, b1, acc11);
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    simdgroup_store(acc00, outTile + sgRow * 32u + sgCol, 32);
    simdgroup_store(acc01, outTile + sgRow * 32u + (sgCol + 8u), 32);
    simdgroup_store(acc10, outTile + (sgRow + 8u) * 32u + sgCol, 32);
    simdgroup_store(acc11, outTile + (sgRow + 8u) * 32u + (sgCol + 8u), 32);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint idx = tid; idx < 1024u; idx += 128u) {
        uint row = idx >> 5;
        uint col = idx & 31u;
        uint r = rowBase + row;
        uint c = colBase + col;
        if (r < p.rows && c < p.outFeatures) {
            float val = outTile[idx];
            if (hasBias) val += bias[c];
            if (postGelu) val = mimi_gelu(val);
            uint64_t outIdx = uint64_t(r) * uint64_t(p.outFeatures) + uint64_t(c);
            if (addRes) val += residual[outIdx];
            y[outIdx] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 2B. Apple10+ NAX Strict-FP32 Linear GEMM: Y = X * W^T (+ bias, GELU, residual)
//     Uses mpp::tensor_ops::matmul2d (64x64, transpose_right=true, relaxed_precision=false).
//     Grid: (ceil(outFeatures / 64), ceil(rows / 64), 1), TG: (128, 1, 1)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_linear_nax_f32(
    device float* x [[buffer(0)]],
    device float* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiLinearParams& p [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    const uint colBase = tgid.x * 64u;
    const uint rowBase = tgid.y * 64u;
    const int32_t M = int32_t(p.rows);
    const int32_t N = int32_t(p.outFeatures);
    const int32_t K = int32_t(p.inFeatures);
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool postGelu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;

    auto A = tensor<device float, dextents<int32_t, 2>, tensor_inline>(x, dextents<int32_t, 2>(K, M));
    auto B = tensor<device float, dextents<int32_t, 2>, tensor_inline>(weight, dextents<int32_t, 2>(K, N));

    constexpr auto desc = matmul2d_descriptor(
        64, 64, static_cast<int>(dynamic_extent),
        false, true, false,
        matmul2d_descriptor::mode::multiply
    );
    matmul2d<desc, execution_simdgroups<4>> op;
    auto mA = A.slice(0, int32_t(rowBase));
    auto mB = B.slice(0, int32_t(colBase));
    auto cT = op.get_destination_cooperative_tensor<decltype(mA), decltype(mB), float>();
    op.run(mA, mB, cT);

    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) {
            auto idx = cT.get_multidimensional_index(i);
            uint c = colBase + uint(idx[0]);
            uint r = rowBase + uint(idx[1]);
            if (r < p.rows && c < p.outFeatures) {
                float val = cT[i];
                if (hasBias) val += bias[c];
                if (postGelu) val = mimi_gelu(val);
                uint64_t outIdx = uint64_t(r) * uint64_t(p.outFeatures) + uint64_t(c);
                if (addRes) val += residual[outIdx];
                y[outIdx] = val;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 2D-W16. Derived-FP16 Tiled Linear (`simdgroup_float8x8`, Apple7-9 fallback)
//         `weight` is 16B-aligned [outF, inF] `half`; activations/acc stay FP32.
// ---------------------------------------------------------------------------
kernel void vocello_mimi_linear_tiled_f32_w16(
    device const float* x [[buffer(0)]],
    device const half* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiLinearParams& p [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint colBase = tgid.x * 32u;
    const uint rowBase = tgid.y * 32u;
    const uint inF = p.inFeatures;
    const uint outF = p.outFeatures;
    const uint rows = p.rows;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool postGelu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;

    threadgroup float aTile[32 * 32];
    threadgroup float bTile[32 * 32];
    threadgroup float cTile[32 * 32];

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;

    simdgroup_float8x8 acc00(0.0f), acc01(0.0f), acc10(0.0f), acc11(0.0f);
    const uint loadRow = tid >> 2;
    const uint loadCol = (tid & 3u) << 3;

    for (uint kBase = 0; kBase < inF; kBase += 32u) {
        uint gr = rowBase + loadRow;
        uint gc = colBase + loadRow;
        bool validA = (gr < rows);
        bool validB = (gc < outF);
        uint64_t aRowBase = uint64_t(gr) * uint64_t(inF);
        uint64_t bRowBase = uint64_t(gc) * uint64_t(inF);
        for (uint u = 0; u < 8u; ++u) {
            uint k = kBase + loadCol + u;
            bool validK = (k < inF);
            aTile[loadRow * 32u + loadCol + u] = (validA && validK) ? x[aRowBase + uint64_t(k)] : 0.0f;
            bTile[(loadCol + u) * 32u + loadRow] = (validB && validK) ? float(weight[bRowBase + uint64_t(k)]) : 0.0f;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (uint ks = 0; ks < 32u; ks += 8u) {
            simdgroup_float8x8 a0, a1, b0, b1;
            simdgroup_load(a0, aTile + (sgRow + 0u) * 32u + ks, 32);
            simdgroup_load(a1, aTile + (sgRow + 8u) * 32u + ks, 32);
            simdgroup_load(b0, bTile + ks * 32u + (sgCol + 0u), 32);
            simdgroup_load(b1, bTile + ks * 32u + (sgCol + 8u), 32);
            simdgroup_multiply_accumulate(acc00, a0, b0, acc00);
            simdgroup_multiply_accumulate(acc01, a0, b1, acc01);
            simdgroup_multiply_accumulate(acc10, a1, b0, acc10);
            simdgroup_multiply_accumulate(acc11, a1, b1, acc11);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    simdgroup_store(acc00, cTile + (sgRow + 0u) * 32u + (sgCol + 0u), 32);
    simdgroup_store(acc01, cTile + (sgRow + 0u) * 32u + (sgCol + 8u), 32);
    simdgroup_store(acc10, cTile + (sgRow + 8u) * 32u + (sgCol + 0u), 32);
    simdgroup_store(acc11, cTile + (sgRow + 8u) * 32u + (sgCol + 8u), 32);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint u = 0; u < 8u; ++u) {
        uint lr = loadRow;
        uint lc = loadCol + u;
        uint gr = rowBase + lr;
        uint gc = colBase + lc;
        if (gr < rows && gc < outF) {
            float val = cTile[lr * 32u + lc];
            if (hasBias) val += bias[gc];
            if (postGelu) val = mimi_gelu(val);
            uint64_t outIdx = uint64_t(gr) * uint64_t(outF) + uint64_t(gc);
            if (addRes) val += residual[outIdx];
            y[outIdx] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 2E-W16. Apple10+ NAX Derived-FP16 Linear (`float x half -> float`, 0 TG SRAM)
//         Grid: (ceil(outF / 64), ceil(rows / 64), 1), TG: (128, 1, 1)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_linear_nax_f32_w16(
    device float* x [[buffer(0)]],
    device half* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiLinearParams& p [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    const uint colBase = tgid.x * 64u;
    const uint rowBase = tgid.y * 64u;
    const uint inF = p.inFeatures;
    const uint outF = p.outFeatures;
    const uint rows = p.rows;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool postGelu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;

    auto A = tensor<device float, dextents<int32_t, 2>, tensor_inline>(x, dextents<int32_t, 2>(int32_t(inF), int32_t(rows)));
    auto B = tensor<device half, dextents<int32_t, 2>, tensor_inline>(weight, dextents<int32_t, 2>(int32_t(inF), int32_t(outF)));
    auto tA = A.slice(0, int32_t(rowBase));
    auto tB = B.slice(0, int32_t(colBase));

    constexpr auto desc = matmul2d_descriptor(
        64, 64, dynamic_length_v<int>,
        false, true, false,
        matmul2d_descriptor::mode::multiply
    );
    matmul2d<desc, execution_simdgroups<4>> op;
    auto cT = op.get_destination_cooperative_tensor<decltype(tA), decltype(tB), float>();
    op.run(tA, tB, cT);

    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) {
            auto idx = cT.get_multidimensional_index(i);
            uint gc = colBase + uint(idx[0]);
            uint gr = rowBase + uint(idx[1]);
            if (gr < rows && gc < outF) {
                float val = cT[i];
                if (hasBias) val += bias[gc];
                if (postGelu) val = mimi_gelu(val);
                uint64_t outIdx = uint64_t(gr) * uint64_t(outF) + uint64_t(gc);
                if (addRes) val += residual[outIdx];
                y[outIdx] = val;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 3A. Tiled Strict-FP32 simdgroup_float8x8 Conv1d reading ZERO-COPY PyTorch [cOut, cIn, K]
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv1d_tiled_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]], // PyTorch layout [cOut, cIn, K]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiConv1dParams& p [[buffer(5)]],
    device const float2* postSnake [[buffer(6)]], // Optional precomputed (exp(alpha), 1/(exp(beta)+1e-9))
    device const float* hist [[buffer(7)]],       // Optional leading p.histLen causal history frames
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 32u;
    const uint tBase = tgid.y * 32u;
    const uint cIn = p.inChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool preElu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;
    const bool clampUnit = (p.flags & 8u) != 0u;
    const bool hasPostSnake = (p.flags & 16u) != 0u;

    threadgroup float xTile[32 * 16];
    threadgroup float wTile[16 * 32];
    threadgroup float outTile[32 * 32];

    simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;
    const uint loadRow = tid >> 2;
    const uint loadCol4 = (tid & 3u) << 2;
    const uint tOutLoad = tBase + loadRow;
    const uint coLoad = coBase + loadRow;
    const bool wValid = (coLoad < p.outChannels);

    for (uint k = 0; k < K; ++k) {
        int64_t tIn = int64_t(tOutLoad) * int64_t(p.stride) + int64_t(k) * int64_t(p.dilation) - int64_t(p.padLeft);
        bool xValid = (tOutLoad < p.outLen);
        if (p.padMode == 1u) {
            // Edge padding (ConvDownsample1d)
            if (tIn < 0) tIn = 0;
            else if (tIn >= int64_t(p.inLen)) tIn = int64_t(p.inLen) - 1;
        } else {
            xValid = xValid && (tIn >= 0) && (tIn < int64_t(p.inLen));
        }
        device const float* xRow = nullptr;
        if (xValid) {
            uint tU = uint(tIn);
            xRow = (tU < p.histLen)
                ? (hist + uint64_t(tU) * uint64_t(cIn))
                : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
        }
        uint64_t wOutBase = wValid ? (uint64_t(coLoad) * uint64_t(cIn) * uint64_t(K)) : 0ULL;

        for (uint ciBase = 0; ciBase < cIn; ciBase += 16u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + loadCol4;
            uint xIdx = loadRow * 16u + loadCol4;
            for (uint u = 0; u < 4u; ++u) {
                float xv = (xValid && (ci + u) < cIn) ? xRow[ci + u] : 0.0f;
                if (preElu && xValid && (ci + u) < cIn) {
                    xv = mimi_elu(xv);
                }
                xTile[xIdx + u] = xv;
            }

            // PyTorch weight [co, ci, k]: stride K along ci
            for (uint u = 0; u < 4u; ++u) {
                uint cIdx = ci + u;
                wTile[(loadCol4 + u) * 32u + loadRow] = (wValid && cIdx < cIn)
                    ? weight[wOutBase + uint64_t(cIdx) * uint64_t(K) + uint64_t(k)]
                    : 0.0f;
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);

            #pragma unroll
            for (uint ki = 0; ki < 16u; ki += 8u) {
                simdgroup_float8x8 a0, a1, b0, b1;
                simdgroup_load(a0, xTile + sgRow * 16u + ki, 16);
                simdgroup_load(a1, xTile + (sgRow + 8u) * 16u + ki, 16);
                simdgroup_load(b0, wTile + ki * 32u + sgCol, 32);
                simdgroup_load(b1, wTile + ki * 32u + (sgCol + 8u), 32);
                simdgroup_multiply_accumulate(acc00, a0, b0, acc00);
                simdgroup_multiply_accumulate(acc01, a0, b1, acc01);
                simdgroup_multiply_accumulate(acc10, a1, b0, acc10);
                simdgroup_multiply_accumulate(acc11, a1, b1, acc11);
            }
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    simdgroup_store(acc00, outTile + sgRow * 32u + sgCol, 32);
    simdgroup_store(acc01, outTile + sgRow * 32u + (sgCol + 8u), 32);
    simdgroup_store(acc10, outTile + (sgRow + 8u) * 32u + sgCol, 32);
    simdgroup_store(acc11, outTile + (sgRow + 8u) * 32u + (sgCol + 8u), 32);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint idx = tid; idx < 1024u; idx += 128u) {
        uint row = idx >> 5;
        uint col = idx & 31u;
        uint tOut = tBase + row;
        uint co = coBase + col;
        if (tOut < p.outLen && co < p.outChannels) {
            float val = outTile[idx];
            if (hasBias) val += bias[co];
            uint64_t outIdx = uint64_t(tOut) * uint64_t(p.outChannels) + uint64_t(co);
            if (addRes) val += residual[outIdx];
            if (hasPostSnake) {
                float2 sp = postSnake[co];
                float s = sin(val * sp.x);
                val = fma(sp.y, s * s, val);
            }
            if (clampUnit) {
                val = (val < -1.0f) ? -1.0f : ((val > 1.0f) ? 1.0f : val);
            }
            y[outIdx] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 3A-NAX. Apple10+ NAX Strict-FP32 Conv1d (64x64x32 tile, zero output SRAM)
//         Grid: (ceil(outChannels / 64), ceil(outLen / 64), 1), TG: (128, 1, 1)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv1d_nax_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]], // PyTorch layout [cOut, cIn, K]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiConv1dParams& p [[buffer(5)]],
    device const float2* postSnake [[buffer(6)]],
    device const float* hist [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 64u;
    const uint tBase = tgid.y * 64u;
    const uint cIn = p.inChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool preElu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;
    const bool clampUnit = (p.flags & 8u) != 0u;
    const bool hasPostSnake = (p.flags & 16u) != 0u;

    threadgroup float xTile[64 * 32]; // [M=64, K=32] -> 8 KB
    threadgroup float wTile[64 * 32]; // [N=64, K=32] -> 8 KB (transpose_right=true)

    auto tA = tensor<threadgroup float, extents<int32_t, 32, 64>, tensor_inline>(xTile, extents<int32_t, 32, 64>());
    auto tB = tensor<threadgroup float, extents<int32_t, 32, 64>, tensor_inline>(wTile, extents<int32_t, 32, 64>());

    constexpr auto desc = matmul2d_descriptor(
        64, 64, 32,
        false, true, false,
        matmul2d_descriptor::mode::multiply_accumulate
    );
    matmul2d<desc, execution_simdgroups<4>> op;
    auto cT = op.get_destination_cooperative_tensor<decltype(tA), decltype(tB), float>();
    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) cT[i] = 0.0f;
    }

    // 128 threads: 16 rows x 8 col-groups (4 floats each) x 4 row-stripes = 64 x 32!
    const uint rowSub = tid >> 3;         // 0..15
    const uint col4 = (tid & 7u) << 2;    // 0, 4, 8, ..., 28

    for (uint k = 0; k < K; ++k) {
        device const float* xRows[4];
        #pragma unroll
        for (uint s = 0; s < 4u; ++s) {
            uint tOutLoad = tBase + s * 16u + rowSub;
            int64_t tIn = int64_t(tOutLoad) * int64_t(p.stride) + int64_t(k) * int64_t(p.dilation) - int64_t(p.padLeft);
            bool xValid = (tOutLoad < p.outLen);
            if (p.padMode == 1u) {
                if (tIn < 0) tIn = 0;
                else if (tIn >= int64_t(p.inLen)) tIn = int64_t(p.inLen) - 1;
            } else {
                xValid = xValid && (tIn >= 0) && (tIn < int64_t(p.inLen));
            }
            if (xValid) {
                uint tU = uint(tIn);
                xRows[s] = (tU < p.histLen)
                    ? (hist + uint64_t(tU) * uint64_t(cIn))
                    : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
            } else {
                xRows[s] = nullptr;
            }
        }

        for (uint ciBase = 0; ciBase < cIn; ciBase += 32u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + col4;
            bool full4 = (ci + 3u) < cIn;
            #pragma unroll
            for (uint s = 0; s < 4u; ++s) {
                uint rLoc = s * 16u + rowSub;
                uint xIdx = rLoc * 32u + col4;
                device const float* xr = xRows[s];
                if (xr != nullptr && full4) {
                    float4 xv = float4(*(device const packed_float4*)(xr + ci));
                    if (preElu) {
                        xv = float4(mimi_elu(xv.x), mimi_elu(xv.y), mimi_elu(xv.z), mimi_elu(xv.w));
                    }
                    xTile[xIdx + 0u] = xv.x;
                    xTile[xIdx + 1u] = xv.y;
                    xTile[xIdx + 2u] = xv.z;
                    xTile[xIdx + 3u] = xv.w;
                } else {
                    for (uint u = 0; u < 4u; ++u) {
                        float xv = (xr != nullptr && (ci + u) < cIn) ? xr[ci + u] : 0.0f;
                        if (preElu && xr != nullptr && (ci + u) < cIn) xv = mimi_elu(xv);
                        xTile[xIdx + u] = xv;
                    }
                }

                uint coLoad = coBase + rLoc;
                uint wIdx = rLoc * 32u + col4;
                if (coLoad < p.outChannels) {
                    uint64_t wOutBase = uint64_t(coLoad) * uint64_t(cIn) * uint64_t(K);
                    if (K == 1u && full4) {
                        float4 wv = float4(*(device const packed_float4*)(weight + wOutBase + uint64_t(ci)));
                        wTile[wIdx + 0u] = wv.x;
                        wTile[wIdx + 1u] = wv.y;
                        wTile[wIdx + 2u] = wv.z;
                        wTile[wIdx + 3u] = wv.w;
                    } else {
                        for (uint u = 0; u < 4u; ++u) {
                            uint cIdx = ci + u;
                            wTile[wIdx + u] = (cIdx < cIn)
                                ? weight[wOutBase + uint64_t(cIdx) * uint64_t(K) + uint64_t(k)]
                                : 0.0f;
                        }
                    }
                } else {
                    wTile[wIdx + 0u] = 0.0f;
                    wTile[wIdx + 1u] = 0.0f;
                    wTile[wIdx + 2u] = 0.0f;
                    wTile[wIdx + 3u] = 0.0f;
                }
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);
            op.run(tA, tB, cT);
        }
    }

    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) {
            auto idx = cT.get_multidimensional_index(i);
            uint co = coBase + uint(idx[0]);
            uint tOut = tBase + uint(idx[1]);
            if (tOut < p.outLen && co < p.outChannels) {
                float val = cT[i];
                if (hasBias) val += bias[co];
                uint64_t outIdx = uint64_t(tOut) * uint64_t(p.outChannels) + uint64_t(co);
                if (addRes) val += residual[outIdx];
                if (hasPostSnake) {
                    float2 sp = postSnake[co];
                    float s = sin(val * sp.x);
                    val = fma(sp.y, s * s, val);
                }
                if (clampUnit) {
                    val = (val < -1.0f) ? -1.0f : ((val > 1.0f) ? 1.0f : val);
                }
                y[outIdx] = val;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 3A-W16. Derived-FP16 Tiled Conv1d (`simdgroup_float8x8`, Apple7-9 fallback)
//         `weight` is pre-transposed contiguous [K, cOut, cIn] `half`.
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv1d_tiled_f32_w16(
    device const float* x [[buffer(0)]],
    device const half* weight [[buffer(1)]], // Pre-transposed [K, cOut, cIn]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiConv1dParams& p [[buffer(5)]],
    device const float2* postSnake [[buffer(6)]],
    device const float* hist [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 32u;
    const uint tBase = tgid.y * 32u;
    const uint cIn = p.inChannels;
    const uint cOut = p.outChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool preElu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;
    const bool clampUnit = (p.flags & 8u) != 0u;
    const bool hasPostSnake = (p.flags & 16u) != 0u;

    threadgroup float aTile[32 * 32];
    threadgroup float bTile[32 * 32];
    threadgroup float cTile[32 * 32];

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;

    simdgroup_float8x8 acc00(0.0f), acc01(0.0f), acc10(0.0f), acc11(0.0f);
    const uint loadRow = tid >> 2;
    const uint loadCol = (tid & 3u) << 3;
    const uint64_t kPlaneStride = uint64_t(cOut) * uint64_t(cIn);

    for (uint k = 0; k < K; ++k) {
        uint tOutLoad = tBase + loadRow;
        int64_t tIn = int64_t(tOutLoad) * int64_t(p.stride) + int64_t(k) * int64_t(p.dilation) - int64_t(p.padLeft);
        bool xValid = (tOutLoad < p.outLen);
        if (p.padMode == 1u) {
            if (tIn < 0) tIn = 0;
            else if (tIn >= int64_t(p.inLen)) tIn = int64_t(p.inLen) - 1;
        } else {
            xValid = xValid && (tIn >= 0) && (tIn < int64_t(p.inLen));
        }
        device const float* xRow = nullptr;
        if (xValid) {
            uint tU = uint(tIn);
            xRow = (tU < p.histLen)
                ? (hist + uint64_t(tU) * uint64_t(cIn))
                : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
        }
        uint coLoad = coBase + loadRow;
        bool wValid = (coLoad < cOut);
        device const half* wRow = wValid ? (weight + uint64_t(k) * kPlaneStride + uint64_t(coLoad) * uint64_t(cIn)) : nullptr;

        for (uint ciBase = 0; ciBase < cIn; ciBase += 32u) {
            for (uint u = 0; u < 8u; ++u) {
                uint ci = ciBase + loadCol + u;
                bool cValid = (ci < cIn);
                float xv = (xRow != nullptr && cValid) ? xRow[ci] : 0.0f;
                if (preElu && xRow != nullptr && cValid) xv = mimi_elu(xv);
                aTile[loadRow * 32u + loadCol + u] = xv;
                bTile[(loadCol + u) * 32u + loadRow] = (wRow != nullptr && cValid) ? float(wRow[ci]) : 0.0f;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);

            for (uint ks = 0; ks < 32u; ks += 8u) {
                simdgroup_float8x8 a0, a1, b0, b1;
                simdgroup_load(a0, aTile + (sgRow + 0u) * 32u + ks, 32);
                simdgroup_load(a1, aTile + (sgRow + 8u) * 32u + ks, 32);
                simdgroup_load(b0, bTile + ks * 32u + (sgCol + 0u), 32);
                simdgroup_load(b1, bTile + ks * 32u + (sgCol + 8u), 32);
                simdgroup_multiply_accumulate(acc00, a0, b0, acc00);
                simdgroup_multiply_accumulate(acc01, a0, b1, acc01);
                simdgroup_multiply_accumulate(acc10, a1, b0, acc10);
                simdgroup_multiply_accumulate(acc11, a1, b1, acc11);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }

    simdgroup_store(acc00, cTile + (sgRow + 0u) * 32u + (sgCol + 0u), 32);
    simdgroup_store(acc01, cTile + (sgRow + 0u) * 32u + (sgCol + 8u), 32);
    simdgroup_store(acc10, cTile + (sgRow + 8u) * 32u + (sgCol + 0u), 32);
    simdgroup_store(acc11, cTile + (sgRow + 8u) * 32u + (sgCol + 8u), 32);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint u = 0; u < 8u; ++u) {
        uint lr = loadRow;
        uint lc = loadCol + u;
        uint tOut = tBase + lr;
        uint co = coBase + lc;
        if (tOut < p.outLen && co < cOut) {
            float val = cTile[lr * 32u + lc];
            if (hasBias) val += bias[co];
            uint64_t outIdx = uint64_t(tOut) * uint64_t(cOut) + uint64_t(co);
            if (addRes) val += residual[outIdx];
            if (hasPostSnake) {
                float2 sp = postSnake[co];
                float s = sin(val * sp.x);
                val = fma(sp.y, s * s, val);
            }
            if (clampUnit) {
                val = (val < -1.0f) ? -1.0f : ((val > 1.0f) ? 1.0f : val);
            }
            y[outIdx] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 3A-NAX-W16. Apple10+ NAX Derived-FP16 Conv1d (`float x half -> float`)
//             `weight` is pre-transposed contiguous [K, cOut, cIn] `half`,
//             fed directly from device memory (ZERO `wTile` SRAM, ZERO K-stride!).
//             Grid: (ceil(outChannels / 64), ceil(outLen / 64), 1), TG: (128, 1, 1)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv1d_nax_f32_w16(
    device float* x [[buffer(0)]],
    device half* weight [[buffer(1)]], // Pre-transposed [K, cOut, cIn]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiConv1dParams& p [[buffer(5)]],
    device const float2* postSnake [[buffer(6)]],
    device const float* hist [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 64u;
    const uint tBase = tgid.y * 64u;
    const uint cIn = p.inChannels;
    const uint cOut = p.outChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool preElu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;
    const bool clampUnit = (p.flags & 8u) != 0u;
    const bool hasPostSnake = (p.flags & 16u) != 0u;

    // Fast path for K==1 pointwise convolutions (all 12 ResUnit conv2 layers):
    // direct device `float x half -> float` with ZERO threadgroup SRAM and ZERO barriers!
    if (K == 1u && !preElu && p.stride == 1u && p.padLeft == 0u && p.histLen == 0u && p.inLen >= p.outLen) {
        auto A = tensor<device float, dextents<int32_t, 2>, tensor_inline>(x, dextents<int32_t, 2>(int32_t(cIn), int32_t(p.outLen)));
        auto B = tensor<device half, dextents<int32_t, 2>, tensor_inline>(weight, dextents<int32_t, 2>(int32_t(cIn), int32_t(cOut)));
        auto tA = A.slice(0, int32_t(tBase));
        auto tB = B.slice(0, int32_t(coBase));

        constexpr auto desc1 = matmul2d_descriptor(
            64, 64, dynamic_length_v<int>,
            false, true, false,
            matmul2d_descriptor::mode::multiply
        );
        matmul2d<desc1, execution_simdgroups<4>> op1;
        auto cT1 = op1.get_destination_cooperative_tensor<decltype(tA), decltype(tB), float>();
        op1.run(tA, tB, cT1);

        #pragma unroll
        for (uint16_t i = 0; i < cT1.get_capacity(); ++i) {
            if (cT1.is_valid_element(i)) {
                auto idx = cT1.get_multidimensional_index(i);
                uint co = coBase + uint(idx[0]);
                uint tOut = tBase + uint(idx[1]);
                if (tOut < p.outLen && co < cOut) {
                    float val = cT1[i];
                    if (hasBias) val += bias[co];
                    uint64_t outIdx = uint64_t(tOut) * uint64_t(cOut) + uint64_t(co);
                    if (addRes) val += residual[outIdx];
                    if (hasPostSnake) {
                        float2 sp = postSnake[co];
                        float s = sin(val * sp.x);
                        val = fma(sp.y, s * s, val);
                    }
                    if (clampUnit) {
                        val = (val < -1.0f) ? -1.0f : ((val > 1.0f) ? 1.0f : val);
                    }
                    y[outIdx] = val;
                }
            }
        }
        return;
    }

    threadgroup float xTile[64 * 32]; // [M=64, K=32] -> 8 KB only (zero wTile!)
    auto tA = tensor<threadgroup float, extents<int32_t, 32, 64>, tensor_inline>(xTile, extents<int32_t, 32, 64>());

    constexpr auto desc = matmul2d_descriptor(
        64, 64, 32,
        false, true, false,
        matmul2d_descriptor::mode::multiply_accumulate
    );
    matmul2d<desc, execution_simdgroups<4>> op;
    auto dummyB = tensor<device half, dextents<int32_t, 2>, tensor_inline>(weight, dextents<int32_t, 2>(int32_t(cIn), int32_t(cOut))).slice(0, int32_t(coBase));
    auto cT = op.get_destination_cooperative_tensor<decltype(tA), decltype(dummyB), float>();
    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) cT[i] = 0.0f;
    }

    const uint rowSub = tid >> 3;
    const uint col4 = (tid & 7u) << 2;
    const uint64_t kPlaneStride = uint64_t(cOut) * uint64_t(cIn);

    for (uint k = 0; k < K; ++k) {
        device const float* xRows[4];
        #pragma unroll
        for (uint s = 0; s < 4u; ++s) {
            uint tOutLoad = tBase + s * 16u + rowSub;
            int64_t tIn = int64_t(tOutLoad) * int64_t(p.stride) + int64_t(k) * int64_t(p.dilation) - int64_t(p.padLeft);
            bool xValid = (tOutLoad < p.outLen);
            if (p.padMode == 1u) {
                if (tIn < 0) tIn = 0;
                else if (tIn >= int64_t(p.inLen)) tIn = int64_t(p.inLen) - 1;
            } else {
                xValid = xValid && (tIn >= 0) && (tIn < int64_t(p.inLen));
            }
            if (xValid) {
                uint tU = uint(tIn);
                xRows[s] = (tU < p.histLen)
                    ? (hist + uint64_t(tU) * uint64_t(cIn))
                    : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
            } else {
                xRows[s] = nullptr;
            }
        }

        auto Bk = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
            weight + uint64_t(k) * kPlaneStride,
            dextents<int32_t, 2>(int32_t(cIn), int32_t(cOut))
        );

        for (uint ciBase = 0; ciBase < cIn; ciBase += 32u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + col4;
            bool full4 = (ci + 3u) < cIn;
            #pragma unroll
            for (uint s = 0; s < 4u; ++s) {
                uint rLoc = s * 16u + rowSub;
                uint xIdx = rLoc * 32u + col4;
                device const float* xr = xRows[s];
                if (xr != nullptr && full4) {
                    float4 xv = float4(*(device const packed_float4*)(xr + ci));
                    if (preElu) {
                        xv = float4(mimi_elu(xv.x), mimi_elu(xv.y), mimi_elu(xv.z), mimi_elu(xv.w));
                    }
                    xTile[xIdx + 0u] = xv.x;
                    xTile[xIdx + 1u] = xv.y;
                    xTile[xIdx + 2u] = xv.z;
                    xTile[xIdx + 3u] = xv.w;
                } else {
                    for (uint u = 0; u < 4u; ++u) {
                        float xv = (xr != nullptr && (ci + u) < cIn) ? xr[ci + u] : 0.0f;
                        if (preElu && xr != nullptr && (ci + u) < cIn) xv = mimi_elu(xv);
                        xTile[xIdx + u] = xv;
                    }
                }
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);
            auto tB = Bk.slice(int32_t(ciBase), int32_t(coBase));
            op.run(tA, tB, cT);
        }
    }

    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) {
            auto idx = cT.get_multidimensional_index(i);
            uint co = coBase + uint(idx[0]);
            uint tOut = tBase + uint(idx[1]);
            if (tOut < p.outLen && co < cOut) {
                float val = cT[i];
                if (hasBias) val += bias[co];
                uint64_t outIdx = uint64_t(tOut) * uint64_t(cOut) + uint64_t(co);
                if (addRes) val += residual[outIdx];
                if (hasPostSnake) {
                    float2 sp = postSnake[co];
                    float s = sin(val * sp.x);
                    val = fma(sp.y, s * s, val);
                }
                if (clampUnit) {
                    val = (val < -1.0f) ? -1.0f : ((val > 1.0f) ? 1.0f : val);
                }
                y[outIdx] = val;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 3B. 1D-grid Conv1d fallback for cIn < 16 or outChannels < 16 (e.g. 1->64, small synthetic)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv1d_1d_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]], // PyTorch layout [cOut, cIn, K]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant MimiConv1dParams& p [[buffer(5)]],
    device const float2* postSnake [[buffer(6)]],
    device const float* hist [[buffer(7)]],
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(p.outLen) * uint64_t(p.outChannels);
    if (uint64_t(tid) >= total) return;

    uint tOut = tid / p.outChannels;
    uint co = tid - tOut * p.outChannels;
    const uint cIn = p.inChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool preElu = (p.flags & 2u) != 0u;
    const bool addRes = (p.flags & 4u) != 0u;
    const bool clampUnit = (p.flags & 8u) != 0u;
    const bool hasPostSnake = (p.flags & 16u) != 0u;

    float acc = hasBias ? bias[co] : 0.0f;
    uint64_t wOutBase = uint64_t(co) * uint64_t(cIn) * uint64_t(K);

    for (uint k = 0; k < K; ++k) {
        int64_t tIn = int64_t(tOut) * int64_t(p.stride) + int64_t(k) * int64_t(p.dilation) - int64_t(p.padLeft);
        bool valid = true;
        if (p.padMode == 1u) {
            if (tIn < 0) tIn = 0;
            else if (tIn >= int64_t(p.inLen)) tIn = int64_t(p.inLen) - 1;
        } else {
            valid = (tIn >= 0 && tIn < int64_t(p.inLen));
        }
        if (valid) {
            uint tU = uint(tIn);
            device const float* xRow = (tU < p.histLen)
                ? (hist + uint64_t(tU) * uint64_t(cIn))
                : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
            for (uint ci = 0; ci < cIn; ++ci) {
                float xv = xRow[ci];
                if (preElu) xv = mimi_elu(xv);
                acc += xv * weight[wOutBase + uint64_t(ci) * uint64_t(K) + uint64_t(k)];
            }
        }
    }

    if (addRes) acc += residual[tid];
    if (hasPostSnake) {
        float2 sp = postSnake[co];
        float s = sin(acc * sp.x);
        acc = fma(sp.y, s * s, acc);
    }
    if (clampUnit) {
        acc = (acc < -1.0f) ? -1.0f : ((acc > 1.0f) ? 1.0f : acc);
    }
    y[tid] = acc;
}

// ---------------------------------------------------------------------------
// 3C. Channel-Parallel Tiled 24 kHz Output Conv1d (96 -> 1, kernel = 7, stride = 1, dilation = 1)
//     Stage the input tile, six causal frames and seven transposed weight rows.
//     The 64/32 sample tiles need 29,568/17,280 bytes, respectively.
// ---------------------------------------------------------------------------
template<uint TILE_T>
kernel void mimi_output_conv_96to1(
    device const float* x [[buffer(0)]],          // [inLen - histLen, 96] channels-last FP32
    device const float* weight [[buffer(1)]],     // PyTorch layout [1, 96, 7]
    device const float* bias [[buffer(2)]],       // [1]
    device float* y [[buffer(3)]],                // [outLen] 24 kHz mono PCM
    constant MimiConv1dParams& p [[buffer(4)]],
    device const float* hist [[buffer(5)]],       // Optional [histLen, 96] leading causal frames
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    constexpr uint HALO_T = TILE_T + 6u;
    constexpr uint CIN = 96u;
    constexpr uint K = 7u;

    threadgroup float xStage[HALO_T][CIN];
    threadgroup float wStage[K][CIN];

    // Cooperatively transpose PyTorch [1, 96, 7] -> wStage[k][ci]
    for (uint idx = tid; idx < K * CIN; idx += 256u) {
        uint ci = idx / K;
        uint k = idx - ci * K;
        wStage[k][ci] = weight[idx];
    }

    const int64_t tStart = int64_t(tgid * TILE_T) - int64_t(p.padLeft);
    for (uint idx = tid; idx < HALO_T * CIN; idx += 256u) {
        uint tLoc = idx / CIN;
        uint ci = idx - tLoc * CIN;
        int64_t gT = tStart + int64_t(tLoc);
        if (gT >= 0 && gT < int64_t(p.inLen)) {
            uint tU = uint(gT);
            xStage[tLoc][ci] = (tU < p.histLen)
                ? hist[uint64_t(tU) * uint64_t(CIN) + uint64_t(ci)]
                : x[uint64_t(tU - p.histLen) * uint64_t(CIN) + uint64_t(ci)];
        } else {
            xStage[tLoc][ci] = 0.0f;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const uint tBase = tgid * TILE_T;
    const bool hasBias = (p.flags & 1u) != 0u;
    const bool clampUnit = (p.flags & 8u) != 0u;
    const float b0 = hasBias ? bias[0] : 0.0f;
    const uint c0 = lane * 3u;

    // Eight SIMD groups retain the 32 lanes x 3 channels reduction for each sample.
    for (uint s = sgid; s < TILE_T; s += 8u) {
        uint gOut = tBase + s;
        if (gOut < p.outLen) {
            float acc = 0.0f;
            #pragma unroll
            for (uint k = 0; k < K; ++k) {
                float3 xv = float3(xStage[s + k][c0], xStage[s + k][c0 + 1u], xStage[s + k][c0 + 2u]);
                float3 wv = float3(wStage[k][c0], wStage[k][c0 + 1u], wStage[k][c0 + 2u]);
                acc += dot(xv, wv);
            }
            float sum = simd_sum(acc);
            if (lane == 0u) {
                float val = sum + b0;
                if (clampUnit) {
                    val = (val < -1.0f) ? -1.0f : ((val > 1.0f) ? 1.0f : val);
                }
                y[gOut] = val;
            }
        }
    }
}

template [[host_name("vocello_mimi_output_conv_96to1_f32")]]
kernel void mimi_output_conv_96to1<64>(
    device const float*, device const float*, device const float*, device float*,
    constant MimiConv1dParams&, device const float*, uint, uint, uint, uint
);

template [[host_name("vocello_mimi_output_conv_96to1_f32_32")]]
kernel void mimi_output_conv_96to1<32>(
    device const float*, device const float*, device const float*, device float*,
    constant MimiConv1dParams&, device const float*, uint, uint, uint, uint
);

// ---------------------------------------------------------------------------
// 4. Phase-Grouped Tiled Strict-FP32 ConvTranspose1d reading ZERO-COPY PyTorch [cIn, cOut, K]
//    Supports overlap-and-discard streaming via dropLeft (0 or stride).
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv_transpose1d_tiled_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]], // PyTorch layout [cIn, cOut, K]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant MimiConvTranspose1dParams& p [[buffer(4)]],
    device const float* hist [[buffer(5)]],   // Optional leading p.histLen overlap frames
    uint3 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 32u;
    const uint qBase = tgid.y * 32u;
    const uint phase = tgid.z;
    const uint cIn = p.inChannels;
    const uint cOut = p.outChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;

    threadgroup float xTile[32 * 16];
    threadgroup float wTile[16 * 32];
    threadgroup float outTile[32 * 32];

    simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;
    const uint loadRow = tid >> 2;
    const uint loadCol4 = (tid & 3u) << 2;
    const uint qLoad = qBase + loadRow;
    const uint coLoad = coBase + loadRow;
    const bool wValid = (coLoad < cOut);

    for (uint k = phase; k < K; k += p.stride) {
        int64_t tIn = int64_t(qLoad) - int64_t(k / p.stride);
        bool xValid = (tIn >= 0) && (tIn < int64_t(p.inLen));
        device const float* xRow = nullptr;
        if (xValid) {
            uint tU = uint(tIn);
            xRow = (tU < p.histLen)
                ? (hist + uint64_t(tU) * uint64_t(cIn))
                : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
        }

        for (uint ciBase = 0; ciBase < cIn; ciBase += 16u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + loadCol4;
            uint xIdx = loadRow * 16u + loadCol4;
            for (uint u = 0; u < 4u; ++u) {
                xTile[xIdx + u] = (xValid && (ci + u) < cIn) ? xRow[ci + u] : 0.0f;
            }

            // PyTorch ConvTranspose1d weight [cIn, cOut, K]
            for (uint u = 0; u < 4u; ++u) {
                uint cIdx = ci + u;
                wTile[(loadCol4 + u) * 32u + loadRow] = (wValid && cIdx < cIn)
                    ? weight[(uint64_t(cIdx) * uint64_t(cOut) + uint64_t(coLoad)) * uint64_t(K) + uint64_t(k)]
                    : 0.0f;
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);

            #pragma unroll
            for (uint ki = 0; ki < 16u; ki += 8u) {
                simdgroup_float8x8 a0, a1, b0, b1;
                simdgroup_load(a0, xTile + sgRow * 16u + ki, 16);
                simdgroup_load(a1, xTile + (sgRow + 8u) * 16u + ki, 16);
                simdgroup_load(b0, wTile + ki * 32u + sgCol, 32);
                simdgroup_load(b1, wTile + ki * 32u + (sgCol + 8u), 32);
                simdgroup_multiply_accumulate(acc00, a0, b0, acc00);
                simdgroup_multiply_accumulate(acc01, a0, b1, acc01);
                simdgroup_multiply_accumulate(acc10, a1, b0, acc10);
                simdgroup_multiply_accumulate(acc11, a1, b1, acc11);
            }
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    simdgroup_store(acc00, outTile + sgRow * 32u + sgCol, 32);
    simdgroup_store(acc01, outTile + sgRow * 32u + (sgCol + 8u), 32);
    simdgroup_store(acc10, outTile + (sgRow + 8u) * 32u + sgCol, 32);
    simdgroup_store(acc11, outTile + (sgRow + 8u) * 32u + (sgCol + 8u), 32);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint idx = tid; idx < 1024u; idx += 128u) {
        uint row = idx >> 5;
        uint col = idx & 31u;
        uint q = qBase + row;
        int64_t tOut = int64_t(q) * int64_t(p.stride) + int64_t(phase) - int64_t(p.dropLeft);
        uint co = coBase + col;
        if (tOut >= 0 && tOut < int64_t(p.outLen) && co < cOut) {
            float val = outTile[idx];
            if (hasBias) val += bias[co];
            y[uint64_t(tOut) * uint64_t(cOut) + uint64_t(co)] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 4B. Apple10+ NAX Phase-Grouped Strict-FP32 ConvTranspose1d (64x64x32 tile)
//     Grid: (ceil(cOut / 64), ceil(qCount / 64), stride), TG: (128, 1, 1)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv_transpose1d_nax_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]], // PyTorch layout [cIn, cOut, K]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant MimiConvTranspose1dParams& p [[buffer(4)]],
    device const float* hist [[buffer(5)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 64u;
    const uint qBase = tgid.y * 64u;
    const uint phase = tgid.z;
    const uint cIn = p.inChannels;
    const uint cOut = p.outChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;

    threadgroup float xTile[64 * 32]; // [M=64, K=32] -> 8 KB
    threadgroup float wTile[64 * 32]; // [N=64, K=32] -> 8 KB (transpose_right=true)

    auto tA = tensor<threadgroup float, extents<int32_t, 32, 64>, tensor_inline>(xTile, extents<int32_t, 32, 64>());
    auto tB = tensor<threadgroup float, extents<int32_t, 32, 64>, tensor_inline>(wTile, extents<int32_t, 32, 64>());

    constexpr auto desc = matmul2d_descriptor(
        64, 64, 32,
        false, true, false,
        matmul2d_descriptor::mode::multiply_accumulate
    );
    matmul2d<desc, execution_simdgroups<4>> op;
    auto cT = op.get_destination_cooperative_tensor<decltype(tA), decltype(tB), float>();
    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) cT[i] = 0.0f;
    }

    const uint rowSub = tid >> 3;      // 0..15 (for xTile [64, 32])
    const uint col4 = (tid & 7u) << 2; // 0, 4, ..., 28
    const uint wCiSub = tid >> 4;      // 0..7  (for coalesced wTile [cIn, cOut, K])
    const uint wCo4 = (tid & 15u) << 2; // 0, 4, ..., 60 (16 adjacent threads -> 64 adjacent co!)

    for (uint k = phase; k < K; k += p.stride) {
        device const float* xRows[4];
        #pragma unroll
        for (uint s = 0; s < 4u; ++s) {
            uint qLoad = qBase + s * 16u + rowSub;
            int64_t tIn = int64_t(qLoad) - int64_t(k / p.stride);
            if (tIn >= 0 && tIn < int64_t(p.inLen)) {
                uint tU = uint(tIn);
                xRows[s] = (tU < p.histLen)
                    ? (hist + uint64_t(tU) * uint64_t(cIn))
                    : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
            } else {
                xRows[s] = nullptr;
            }
        }

        for (uint ciBase = 0; ciBase < cIn; ciBase += 32u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + col4;
            bool full4 = (ci + 3u) < cIn;
            #pragma unroll
            for (uint s = 0; s < 4u; ++s) {
                uint rLoc = s * 16u + rowSub;
                uint xIdx = rLoc * 32u + col4;
                device const float* xr = xRows[s];
                if (xr != nullptr && full4) {
                    float4 xv = float4(*(device const packed_float4*)(xr + ci));
                    xTile[xIdx + 0u] = xv.x;
                    xTile[xIdx + 1u] = xv.y;
                    xTile[xIdx + 2u] = xv.z;
                    xTile[xIdx + 3u] = xv.w;
                } else {
                    for (uint u = 0; u < 4u; ++u) {
                        xTile[xIdx + u] = (xr != nullptr && (ci + u) < cIn) ? xr[ci + u] : 0.0f;
                    }
                }

                // Coalesced along cOut for PyTorch [cIn, cOut, K] layout!
                uint ciLoc = s * 8u + wCiSub;
                uint cIdx = ciBase + ciLoc;
                if (cIdx < cIn) {
                    uint64_t wCiBase = uint64_t(cIdx) * uint64_t(cOut);
                    for (uint u = 0; u < 4u; ++u) {
                        uint coLoc = wCo4 + u;
                        uint coLoad = coBase + coLoc;
                        wTile[coLoc * 32u + ciLoc] = (coLoad < cOut)
                            ? weight[(wCiBase + uint64_t(coLoad)) * uint64_t(K) + uint64_t(k)]
                            : 0.0f;
                    }
                } else {
                    for (uint u = 0; u < 4u; ++u) {
                        wTile[(wCo4 + u) * 32u + ciLoc] = 0.0f;
                    }
                }
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);
            op.run(tA, tB, cT);
        }
    }

    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) {
            auto idx = cT.get_multidimensional_index(i);
            uint co = coBase + uint(idx[0]);
            uint q = qBase + uint(idx[1]);
            int64_t tOut = int64_t(q) * int64_t(p.stride) + int64_t(phase) - int64_t(p.dropLeft);
            if (tOut >= 0 && tOut < int64_t(p.outLen) && co < cOut) {
                float val = cT[i];
                if (hasBias) val += bias[co];
                y[uint64_t(tOut) * uint64_t(cOut) + uint64_t(co)] = val;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 4C-W16. Derived-FP16 Tiled ConvTranspose1d (`simdgroup_float8x8`, Apple7-9)
//         `weight` is pre-transposed contiguous [K, cOut, cIn] `half`.
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv_transpose1d_tiled_f32_w16(
    device const float* x [[buffer(0)]],
    device const half* weight [[buffer(1)]], // Pre-transposed [K, cOut, cIn]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant MimiConvTranspose1dParams& p [[buffer(4)]],
    device const float* hist [[buffer(5)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 32u;
    const uint qBase = tgid.y * 32u;
    const uint phase = tgid.z;
    const uint cIn = p.inChannels;
    const uint cOut = p.outChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;

    threadgroup float aTile[32 * 32];
    threadgroup float bTile[32 * 32];
    threadgroup float cTile[32 * 32];

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;

    simdgroup_float8x8 acc00(0.0f), acc01(0.0f), acc10(0.0f), acc11(0.0f);
    const uint loadRow = tid >> 2;
    const uint loadCol = (tid & 3u) << 3;
    const uint64_t kPlaneStride = uint64_t(cOut) * uint64_t(cIn);

    for (uint k = phase; k < K; k += p.stride) {
        uint qLoad = qBase + loadRow;
        int64_t tIn = int64_t(qLoad) - int64_t(k / p.stride);
        device const float* xRow = nullptr;
        if (tIn >= 0 && tIn < int64_t(p.inLen)) {
            uint tU = uint(tIn);
            xRow = (tU < p.histLen)
                ? (hist + uint64_t(tU) * uint64_t(cIn))
                : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
        }
        uint coLoad = coBase + loadRow;
        device const half* wRow = (coLoad < cOut)
            ? (weight + uint64_t(k) * kPlaneStride + uint64_t(coLoad) * uint64_t(cIn))
            : nullptr;

        for (uint ciBase = 0; ciBase < cIn; ciBase += 32u) {
            for (uint u = 0; u < 8u; ++u) {
                uint ci = ciBase + loadCol + u;
                bool cValid = (ci < cIn);
                aTile[loadRow * 32u + loadCol + u] = (xRow != nullptr && cValid) ? xRow[ci] : 0.0f;
                bTile[(loadCol + u) * 32u + loadRow] = (wRow != nullptr && cValid) ? float(wRow[ci]) : 0.0f;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);

            for (uint ks = 0; ks < 32u; ks += 8u) {
                simdgroup_float8x8 a0, a1, b0, b1;
                simdgroup_load(a0, aTile + (sgRow + 0u) * 32u + ks, 32);
                simdgroup_load(a1, aTile + (sgRow + 8u) * 32u + ks, 32);
                simdgroup_load(b0, bTile + ks * 32u + (sgCol + 0u), 32);
                simdgroup_load(b1, bTile + ks * 32u + (sgCol + 8u), 32);
                simdgroup_multiply_accumulate(acc00, a0, b0, acc00);
                simdgroup_multiply_accumulate(acc01, a0, b1, acc01);
                simdgroup_multiply_accumulate(acc10, a1, b0, acc10);
                simdgroup_multiply_accumulate(acc11, a1, b1, acc11);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }

    simdgroup_store(acc00, cTile + (sgRow + 0u) * 32u + (sgCol + 0u), 32);
    simdgroup_store(acc01, cTile + (sgRow + 0u) * 32u + (sgCol + 8u), 32);
    simdgroup_store(acc10, cTile + (sgRow + 8u) * 32u + (sgCol + 0u), 32);
    simdgroup_store(acc11, cTile + (sgRow + 8u) * 32u + (sgCol + 8u), 32);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint u = 0; u < 8u; ++u) {
        uint lr = loadRow;
        uint lc = loadCol + u;
        uint q = qBase + lr;
        uint co = coBase + lc;
        int64_t tOut = int64_t(q) * int64_t(p.stride) + int64_t(phase) - int64_t(p.dropLeft);
        if (tOut >= 0 && tOut < int64_t(p.outLen) && co < cOut) {
            float val = cTile[lr * 32u + lc];
            if (hasBias) val += bias[co];
            y[uint64_t(tOut) * uint64_t(cOut) + uint64_t(co)] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 4D-NAX-W16. Apple10+ NAX Derived-FP16 ConvTranspose1d (`float x half -> float`)
//             `weight` is pre-transposed contiguous [K, cOut, cIn] `half`,
//             fed directly from device memory (ZERO `wTile` SRAM, ZERO scatter!).
//             Grid: (ceil(cOut / 64), ceil(qCount / 64), stride), TG: (128, 1, 1)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_conv_transpose1d_nax_f32_w16(
    device const float* x [[buffer(0)]],
    device half* weight [[buffer(1)]], // Pre-transposed [K, cOut, cIn]
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant MimiConvTranspose1dParams& p [[buffer(4)]],
    device const float* hist [[buffer(5)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 64u;
    const uint qBase = tgid.y * 64u;
    const uint phase = tgid.z;
    const uint cIn = p.inChannels;
    const uint cOut = p.outChannels;
    const uint K = p.kernelSize;
    const bool hasBias = (p.flags & 1u) != 0u;

    threadgroup float xTile[64 * 32]; // [M=64, K=32] -> 8 KB only (zero wTile!)
    auto tA = tensor<threadgroup float, extents<int32_t, 32, 64>, tensor_inline>(xTile, extents<int32_t, 32, 64>());

    constexpr auto desc = matmul2d_descriptor(
        64, 64, 32,
        false, true, false,
        matmul2d_descriptor::mode::multiply_accumulate
    );
    matmul2d<desc, execution_simdgroups<4>> op;
    auto dummyB = tensor<device half, dextents<int32_t, 2>, tensor_inline>(weight, dextents<int32_t, 2>(int32_t(cIn), int32_t(cOut))).slice(0, int32_t(coBase));
    auto cT = op.get_destination_cooperative_tensor<decltype(tA), decltype(dummyB), float>();
    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) cT[i] = 0.0f;
    }

    const uint rowSub = tid >> 3;
    const uint col4 = (tid & 7u) << 2;
    const uint64_t kPlaneStride = uint64_t(cOut) * uint64_t(cIn);

    for (uint k = phase; k < K; k += p.stride) {
        device const float* xRows[4];
        #pragma unroll
        for (uint s = 0; s < 4u; ++s) {
            uint qLoad = qBase + s * 16u + rowSub;
            int64_t tIn = int64_t(qLoad) - int64_t(k / p.stride);
            if (tIn >= 0 && tIn < int64_t(p.inLen)) {
                uint tU = uint(tIn);
                xRows[s] = (tU < p.histLen)
                    ? (hist + uint64_t(tU) * uint64_t(cIn))
                    : (x + uint64_t(tU - p.histLen) * uint64_t(cIn));
            } else {
                xRows[s] = nullptr;
            }
        }

        auto Bk = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
            weight + uint64_t(k) * kPlaneStride,
            dextents<int32_t, 2>(int32_t(cIn), int32_t(cOut))
        );

        for (uint ciBase = 0; ciBase < cIn; ciBase += 32u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + col4;
            bool full4 = (ci + 3u) < cIn;
            #pragma unroll
            for (uint s = 0; s < 4u; ++s) {
                uint rLoc = s * 16u + rowSub;
                uint xIdx = rLoc * 32u + col4;
                device const float* xr = xRows[s];
                if (xr != nullptr && full4) {
                    float4 xv = float4(*(device const packed_float4*)(xr + ci));
                    xTile[xIdx + 0u] = xv.x;
                    xTile[xIdx + 1u] = xv.y;
                    xTile[xIdx + 2u] = xv.z;
                    xTile[xIdx + 3u] = xv.w;
                } else {
                    for (uint u = 0; u < 4u; ++u) {
                        xTile[xIdx + u] = (xr != nullptr && (ci + u) < cIn) ? xr[ci + u] : 0.0f;
                    }
                }
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);
            auto tB = Bk.slice(int32_t(ciBase), int32_t(coBase));
            op.run(tA, tB, cT);
        }
    }

    #pragma unroll
    for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
        if (cT.is_valid_element(i)) {
            auto idx = cT.get_multidimensional_index(i);
            uint co = coBase + uint(idx[0]);
            uint q = qBase + uint(idx[1]);
            int64_t tOut = int64_t(q) * int64_t(p.stride) + int64_t(phase) - int64_t(p.dropLeft);
            if (tOut >= 0 && tOut < int64_t(p.outLen) && co < cOut) {
                float val = cT[i];
                if (hasBias) val += bias[co];
                y[uint64_t(tOut) * uint64_t(cOut) + uint64_t(co)] = val;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 5. Depthwise Causal Conv1d (ConvNeXt dwconv, weight [C, 1, K] FP32)
// ---------------------------------------------------------------------------
kernel void vocello_mimi_dwconv1d_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant MimiDWConv1dParams& p [[buffer(4)]],
    device const float* hist [[buffer(5)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint c = gid.x;
    uint tOut = gid.y;
    if (c >= p.channels || tOut >= p.outLen) return;

    device const float* wRow = weight + uint64_t(c) * uint64_t(p.kernelSize);
    float acc = bias[c];
    for (uint k = 0; k < p.kernelSize; ++k) {
        int64_t tIn = int64_t(tOut) + int64_t(k) - int64_t(p.padLeft);
        if (tIn >= 0 && tIn < int64_t(p.inLen)) {
            uint tU = uint(tIn);
            float xv = (tU < p.histLen)
                ? hist[uint64_t(tU) * uint64_t(p.channels) + uint64_t(c)]
                : x[uint64_t(tU - p.histLen) * uint64_t(p.channels) + uint64_t(c)];
            acc += xv * wRow[k];
        }
    }
    y[uint64_t(tOut) * uint64_t(p.channels) + uint64_t(c)] = acc;
}

// ---------------------------------------------------------------------------
// 6. SnakeBeta, RMSNorm, LayerNorm, LayerScale+Residual, SwiGLU, Add
// ---------------------------------------------------------------------------
kernel void vocello_mimi_snake_beta_f32(
    device const float* x [[buffer(0)]],
    device const float2* snakeParams [[buffer(1)]], // Precomputed (exp(alpha), 1/(exp(beta)+1e-9))
    device float* y [[buffer(2)]],
    constant uint2& dims [[buffer(3)]], // (frames, channels)
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(dims.x) * uint64_t(dims.y);
    if (uint64_t(tid) >= total) return;
    uint c = tid % dims.y;
    float xv = x[tid];
    float2 sp = snakeParams[c];
    float s = sin(xv * sp.x);
    y[tid] = fma(sp.y, s * s, xv);
}

kernel void vocello_mimi_rmsnorm_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]],
    device float* y [[buffer(2)]],
    constant MimiNormParams& p [[buffer(3)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint row = tgid;
    if (row >= p.rows) return;
    device const float* xRow = x + uint64_t(row) * uint64_t(p.dim);
    device float* yRow = y + uint64_t(row) * uint64_t(p.dim);

    float sumSq = 0.0f;
    for (uint i = tid; i < p.dim; i += 256u) {
        float v = xRow[i];
        sumSq += v * v;
    }
    sumSq = simd_sum(sumSq);
    threadgroup float partial[8];
    threadgroup float invRms[1];
    if (lane == 0u) partial[sgid] = sumSq;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float total = 0.0f;
        for (uint i = 0; i < 8u; ++i) total += partial[i];
        invRms[0] = rsqrt(total / float(p.dim) + p.eps);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float s = invRms[0];
    for (uint i = tid; i < p.dim; i += 256u) {
        yRow[i] = xRow[i] * s * weight[i];
    }
}

kernel void vocello_mimi_layernorm_f32(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant MimiNormParams& p [[buffer(4)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint row = tgid;
    if (row >= p.rows) return;
    device const float* xRow = x + uint64_t(row) * uint64_t(p.dim);
    device float* yRow = y + uint64_t(row) * uint64_t(p.dim);

    threadgroup float partial[8];
    threadgroup float sharedMean[1];
    threadgroup float sharedInvStd[1];

    float sum = 0.0f;
    for (uint i = tid; i < p.dim; i += 256u) sum += xRow[i];
    sum = simd_sum(sum);
    if (lane == 0u) partial[sgid] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float total = 0.0f;
        for (uint i = 0; i < 8u; ++i) total += partial[i];
        sharedMean[0] = total / float(p.dim);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float m = sharedMean[0];
    float varSum = 0.0f;
    for (uint i = tid; i < p.dim; i += 256u) {
        float d = xRow[i] - m;
        varSum += d * d;
    }
    varSum = simd_sum(varSum);
    if (lane == 0u) partial[sgid] = varSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float totalVar = 0.0f;
        for (uint i = 0; i < 8u; ++i) totalVar += partial[i];
        sharedInvStd[0] = rsqrt(totalVar / float(p.dim) + p.eps);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float invS = sharedInvStd[0];
    for (uint i = tid; i < p.dim; i += 256u) {
        yRow[i] = (xRow[i] - m) * invS * weight[i] + bias[i];
    }
}

kernel void vocello_mimi_scale_add_residual_f32(
    device const float* x [[buffer(0)]],
    device const float* scale [[buffer(1)]],
    device float* residualInOut [[buffer(2)]],
    constant uint2& dims [[buffer(3)]], // (rows, channels)
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(dims.x) * uint64_t(dims.y);
    if (uint64_t(tid) >= total) return;
    uint c = tid % dims.y;
    residualInOut[tid] += x[tid] * scale[c];
}

kernel void vocello_mimi_swiglu_mul_f32(
    device const float* gate [[buffer(0)]],
    device const float* up [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant uint32_t& count [[buffer(3)]],
    uint tid [[thread_position_in_grid]]
) {
    if (tid >= count) return;
    out[tid] = mimi_silu(gate[tid]) * up[tid];
}

// ---------------------------------------------------------------------------
// 7. RoPE + KV Cache Append + Strict-FP32 Online-Softmax Causal/Window SDPA
// ---------------------------------------------------------------------------
kernel void vocello_mimi_rope_and_kv_write_f32(
    device float* q [[buffer(0)]],       // [seqLen, numHeads * headDim] (modified in place)
    device const float* kIn [[buffer(1)]], // [seqLen, numHeads * headDim]
    device const float* vIn [[buffer(2)]], // [seqLen, numHeads * headDim]
    device float* kCache [[buffer(3)]],  // [maxSeqLen, numHeads * headDim]
    device float* vCache [[buffer(4)]],  // [maxSeqLen, numHeads * headDim]
    constant MimiRoPEParams& p [[buffer(5)]],
    uint3 gid [[thread_position_in_grid]] // (pairIdx in 0..<headDim/2, head, t)
) {
    uint halfDim = p.headDim >> 1;
    uint pair = gid.x;
    uint h = gid.y;
    uint t = gid.z;
    if (pair >= halfDim || h >= p.numHeads || t >= p.seqLen) return;

    uint pos = p.posOffset + t;
    // When maxSeqLen is a bounded KV ring (slidingWindow active), wrap via modulo;
    // when linear, p.maxSeqLen >= posOffset + seqLen so pos < p.maxSeqLen always holds.
    if (p.maxSeqLen == 0u) return;
    uint cacheSlot = pos % p.maxSeqLen;
    float exponent = float(2u * pair) / float(p.headDim);
    float invFreq = 1.0f / pow(p.ropeTheta, exponent);
    float angle = float(pos) * invFreq;
    float c = cos(angle);
    float s = sin(angle);

    uint totalDim = p.numHeads * p.headDim;
    uint64_t baseIn = uint64_t(t) * uint64_t(totalDim) + uint64_t(h) * uint64_t(p.headDim);
    uint64_t baseCache = uint64_t(cacheSlot) * uint64_t(totalDim) + uint64_t(h) * uint64_t(p.headDim);

    uint idx0 = (p.traditional != 0u) ? (2u * pair) : pair;
    uint idx1 = (p.traditional != 0u) ? (2u * pair + 1u) : (pair + halfDim);

    float q0 = q[baseIn + idx0];
    float q1 = q[baseIn + idx1];
    q[baseIn + idx0] = q0 * c - q1 * s;
    q[baseIn + idx1] = q1 * c + q0 * s;

    float k0 = kIn[baseIn + idx0];
    float k1 = kIn[baseIn + idx1];
    kCache[baseCache + idx0] = k0 * c - k1 * s;
    kCache[baseCache + idx1] = k1 * c + k0 * s;

    vCache[baseCache + idx0] = vIn[baseIn + idx0];
    vCache[baseCache + idx1] = vIn[baseIn + idx1];
}

// 1 SIMD-group (32 lanes) per (head, queryPos). Supports headDim == 64 (2 elements/lane)
// in registers with exact two-pass online FlashAttention softmax over [kStart ..< kEnd].
kernel void vocello_mimi_sdpa_f32(
    device const float* q [[buffer(0)]],      // [seqLen, numHeads * headDim]
    device const float* kCache [[buffer(1)]], // [>= posOffset + seqLen, numHeads * headDim]
    device const float* vCache [[buffer(2)]], // [>= posOffset + seqLen, numHeads * headDim]
    device float* out [[buffer(3)]],          // [seqLen, numHeads * headDim]
    constant MimiSDPAParams& p [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]], // (head, queryIdx)
    uint lane [[thread_index_in_simdgroup]]
) {
    uint h = tgid.x;
    uint qIdx = tgid.y;
    if (h >= p.numHeads || qIdx >= p.seqLen) return;

    uint totalDim = p.numHeads * p.headDim;
    uint qPos = p.posOffset + qIdx;
    uint kEnd = qPos + 1u;
    uint kStart = (p.window > 0u && kEnd > p.window) ? (kEnd - p.window) : 0u;

    uint64_t qBase = uint64_t(qIdx) * uint64_t(totalDim) + uint64_t(h) * uint64_t(p.headDim);
    // Load Q[qIdx, h, 0..<64] into 2 registers per lane (headDim == 64 -> lanes 0..31 cover 0..31 and 32..63).
    float q0 = (lane < p.headDim) ? q[qBase + lane] : 0.0f;
    float q1 = (lane + 32u < p.headDim) ? q[qBase + lane + 32u] : 0.0f;

    float runningMax = -INFINITY;
    float runningSum = 0.0f;
    float acc0 = 0.0f;
    float acc1 = 0.0f;

    for (uint kPos = kStart; kPos < kEnd; ++kPos) {
        uint cacheSlot = (p.kvRingCap > 0u) ? (kPos % p.kvRingCap) : kPos;
        uint64_t kvBase = uint64_t(cacheSlot) * uint64_t(totalDim) + uint64_t(h) * uint64_t(p.headDim);
        float k0 = (lane < p.headDim) ? kCache[kvBase + lane] : 0.0f;
        float k1 = (lane + 32u < p.headDim) ? kCache[kvBase + lane + 32u] : 0.0f;

        float dotVal = simd_sum(q0 * k0 + q1 * k1) * p.scale;
        float newMax = (isnan(dotVal) || dotVal > runningMax) ? dotVal : runningMax;
        float rescale = (runningMax == -INFINITY && !isnan(newMax)) ? 0.0f : exp(runningMax - newMax);
        float weight = (dotVal == -INFINITY && newMax == -INFINITY) ? 0.0f : exp(dotVal - newMax);

        float v0 = (lane < p.headDim) ? vCache[kvBase + lane] : 0.0f;
        float v1 = (lane + 32u < p.headDim) ? vCache[kvBase + lane + 32u] : 0.0f;

        acc0 = acc0 * rescale + weight * v0;
        acc1 = acc1 * rescale + weight * v1;
        runningSum = runningSum * rescale + weight;
        runningMax = newMax;
    }

    float invSum = 1.0f / runningSum;
    uint64_t outBase = uint64_t(qIdx) * uint64_t(totalDim) + uint64_t(h) * uint64_t(p.headDim);
    if (lane < p.headDim) out[outBase + lane] = acc0 * invSum;
    if (lane + 32u < p.headDim) out[outBase + lane + 32u] = acc1 * invSum;
}

// ---------------------------------------------------------------------------
// 8. RVQ Encode (for Mimi Encoder: exact Euclidean nearest-neighbor codebook search)
//    1 threadgroup (256 threads = 8 simdgroups) per frame t.
// ---------------------------------------------------------------------------
kernel void vocello_mimi_rvq_encode_step_f32(
    device float* residual [[buffer(0)]],      // [frames, 256] (subtracted in place!)
    device const float* embSum [[buffer(1)]],  // [codebookSize, 256]
    device const float* usage [[buffer(2)]],   // [codebookSize]
    device int32_t* codesOut [[buffer(3)]],    // [frames, totalQuantizers]
    constant MimiRVQEncodeParams& p [[buffer(4)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint t = tgid;
    if (t >= p.frames) return;
    const uint D = p.codebookDim; // 256

    threadgroup float xShared[256];
    for (uint d = tid; d < D; d += 256u) {
        xShared[d] = residual[uint64_t(t) * uint64_t(D) + uint64_t(d)];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Each of 8 simdgroups scans codebook entries strided by 8.
    // Fail closed on any non-finite residual or codebook entry by propagating NAN -> code -1.
    float bestDist = INFINITY;
    uint bestIdx = 0u;
    bool sgNonFinite = false;

    for (uint c = sgid; c < p.codebookSize; c += 8u) {
        float u = usage[c];
        if (!isfinite(u)) {
            sgNonFinite = true;
            break;
        }
        u = (u < 1e-5f) ? 1e-5f : u;
        device const float* eRow = embSum + uint64_t(c) * uint64_t(D);

        float dotVal = 0.0f;
        float normSq = 0.0f;
        for (uint d = lane; d < D; d += 32u) {
            float e = eRow[d] / u;
            dotVal += xShared[d] * e;
            normSq += e * e;
        }
        dotVal = simd_sum(dotVal);
        normSq = simd_sum(normSq);
        float dist = 0.5f * normSq - dotVal;
        if (lane == 0u) {
            if (!isfinite(dist)) {
                sgNonFinite = true;
            } else if (dist < bestDist) {
                bestDist = dist;
                bestIdx = c;
            }
        }
    }

    threadgroup float sgBestDist[8];
    threadgroup uint sgBestIdx[8];
    threadgroup uint winnerIdx[1];
    if (lane == 0u) {
        sgBestDist[sgid] = sgNonFinite ? NAN : bestDist;
        sgBestIdx[sgid] = bestIdx;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0u) {
        float minD = sgBestDist[0];
        uint minI = sgBestIdx[0];
        bool anyNonFinite = !isfinite(minD);
        for (uint i = 1; i < 8u; ++i) {
            if (isnan(sgBestDist[i]) || isinf(sgBestDist[i])) {
                if (isnan(sgBestDist[i])) anyNonFinite = true;
            } else if (!anyNonFinite && (sgBestDist[i] < minD || (sgBestDist[i] == minD && sgBestIdx[i] < minI))) {
                minD = sgBestDist[i];
                minI = sgBestIdx[i];
            }
        }
        if (anyNonFinite || !isfinite(minD)) {
            winnerIdx[0] = 0xFFFFFFFFu;
            codesOut[uint64_t(t) * uint64_t(p.totalQuantizers) + uint64_t(p.quantizerIndex)] = -1;
        } else {
            winnerIdx[0] = minI;
            codesOut[uint64_t(t) * uint64_t(p.totalQuantizers) + uint64_t(p.quantizerIndex)] = int32_t(minI);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint w = winnerIdx[0];
    if (w == 0xFFFFFFFFu) return;
    float uw = usage[w];
    uw = (uw < 1e-5f) ? 1e-5f : uw;
    device const float* winRow = embSum + uint64_t(w) * uint64_t(D);
    for (uint d = tid; d < D; d += 256u) {
        residual[uint64_t(t) * uint64_t(D) + uint64_t(d)] = xShared[d] - winRow[d] / uw;
    }
}
