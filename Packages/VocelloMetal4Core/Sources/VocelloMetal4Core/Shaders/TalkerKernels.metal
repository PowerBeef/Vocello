#include <metal_stdlib>
#include <metal_simdgroup_matrix>
using namespace metal;

// ---------------------------------------------------------------------------
// Qwen3-TTS 12Hz Talker (28L Hybrid Q8-Attn / Q4-MLP) & CodePredictor (5L Q4)
// Native Metal 4 Kernels
//
// Reads all weights 100% ZERO-COPY directly from MAP_SHARED model.safetensors
// (+0 MB weight phys_footprint, zero weight transpose, zero text_embedding load).
// All activations stay strict IEEE FP32 (zero TF32); KV cache uses compact FP16 or strict FP32.
// ---------------------------------------------------------------------------

struct TalkerLinearParams {
    uint32_t rows;
    uint32_t inFeatures;
    uint32_t outFeatures;
    uint32_t groupSize; // 32 or 64 (0 for dense BF16/F32)
    uint32_t flags;     // bit 0: hasAddBias, bit 1: addBiasIsBF16, bit 2: postSilu, bit 3: addResidual, bit 4: denseIsF32
};

struct TalkerNormParams {
    uint32_t rows;
    uint32_t dim;
    float eps;
    uint32_t weightIsBF16; // 1: bfloat weight, 0: float weight
};

struct TalkerQKNormRoPEKVParams {
    uint32_t seqLen;
    uint32_t numQHeads;
    uint32_t numKVHeads;
    uint32_t headDim;
    uint32_t posOffset;
    float ropeTheta;
    float rmsNormEps;
    uint32_t kvCapacity;
    uint32_t kvKeep;      // 0: linear cache; >0: pinned prefix count for rotating cache
    uint32_t kvWindow;    // 0: linear cache; >0: rotating window size
    uint32_t flags;       // bit 0: normIsBF16, bit 1: useMRoPE, bit 2: kvIsFP32 (0: FP16 half, 1: FP32 float)
    uint32_t mropeH;      // mropeSection[1] (20)
    uint32_t mropeW;      // mropeSection[2] (20)
};

struct TalkerSDPAParams {
    uint32_t seqLen;
    uint32_t numQHeads;
    uint32_t numKVHeads;
    uint32_t headDim;
    uint32_t posOffset;
    uint32_t kvCapacity;
    uint32_t kvKeep;      // 0: linear cache; >0: pinned prefix count
    uint32_t kvWindow;    // 0: linear cache; >0: rotating window size
    float scale;
    uint32_t kvIsFP32;    // 0: FP16 half KV cache, 1: FP32 float KV cache
};

struct TalkerEmbedQ8Params {
    uint32_t count;
    uint32_t dim;
    uint32_t vocabSize;
    uint32_t groupSize;
};

struct TalkerEmbedBF16Params {
    uint32_t count;
    uint32_t dim;
    uint32_t vocabSize;
    uint32_t tokenIndexOffset; // offset into tokenIDs buffer
    uint32_t dstRowOffset;     // row offset into output buffer
    uint32_t flags;            // bit 0: accumulate (+=), bit 1: weightIsF32
};

struct TalkerFusedQKVParams {
    uint32_t rows;
    uint32_t inFeatures;
    uint32_t qOutFeatures;
    uint32_t kOutFeatures;
    uint32_t vOutFeatures;
    uint32_t groupSize;    // 32 or 64
    float rmsNormEps;
    uint32_t flags;        // bit 0: normIsBF16, bit 1: isQ8 (0: Q4, 1: Q8)
};

struct TalkerFusedGateUpParams {
    uint32_t rows;
    uint32_t inFeatures;
    uint32_t outFeatures;
    uint32_t groupSize;    // 32 or 64
    float rmsNormEps;
    uint32_t normIsBF16;
};

struct TalkerSumCodecEmbedsParams {
    uint32_t dim;
    uint32_t numGroups;
    uint32_t talkerVocab;
    uint32_t cpVocab;
    uint32_t flags;        // bit 0: talkerIsF32, bit 1: cpIsF32
};

struct TalkerSampleParams {
    uint32_t vocabSize;         // <= 4096
    uint32_t codecVocabSize;    // 2048 (for AQ-04 introspection and suppression)
    uint32_t eosTokenId;        // 2150 (Talker) or 0xFFFFFFFF (CodePredictor)
    uint32_t flags;             // bit0: allowsEOS, bit1: suppressAboveCodec, bit2: reinsertsEOS, bit3: updateSeenMask, bit4: computeIntrospect
    float temperature;          // <= 0: greedy argmax
    float topP;                 // (0, 1): nucleus filter; >= 1: disabled
    uint32_t topK;              // > 0: top-K filter; 0: disabled
    float minP;                 // > 0: min-P filter; <= 0: disabled
    float repetitionPenalty;    // != 1.0: apply via seenMask
    uint32_t outCodeOffset;     // index in outCodes to write sampled Int32 token
    uint32_t seedLo;
    uint32_t seedHi;
    uint32_t stepCounter;
    uint32_t codebookIndex;
};

inline float talker_silu(float x) {
    if (x >= 0.0f) {
        return x / (1.0f + exp(-x));
    }
    float e = exp(x);
    return x * (e / (1.0f + e));
}

inline uint32_t talker_float_to_ordered_u32(float f) {
    float nf = (f == 0.0f) ? 0.0f : f;
    uint32_t u = as_type<uint32_t>(nf);
    return (u & 0x80000000u) ? ~u : (u ^ 0x80000000u);
}

inline uint4 talker_philox4x32_10(uint4 counter, uint2 key) {
    constexpr uint32_t M0 = 0xD2511F53u;
    constexpr uint32_t M1 = 0xCD9E8D57u;
    constexpr uint32_t W0 = 0x9E3779B9u;
    constexpr uint32_t W1 = 0xBB67AE85u;
    uint4 c = counter;
    uint2 k = key;
    for (int r = 0; r < 10; ++r) {
        uint32_t hi0 = mulhi(M0, c.x);
        uint32_t lo0 = M0 * c.x;
        uint32_t hi1 = mulhi(M1, c.z);
        uint32_t lo1 = M1 * c.z;
        c = uint4(hi1 ^ c.y ^ k.x, lo1, hi0 ^ c.w ^ k.y, lo0);
        k.x += W0;
        k.y += W1;
    }
    return c;
}

inline float load_bias_val(device const void* addBias, uint col, uint flags) {
    if ((flags & 1u) == 0u) return 0.0f;
    if ((flags & 2u) != 0u) {
        return float(((device const bfloat*)addBias)[col]);
    }
    return ((device const float*)addBias)[col];
}

// ---------------------------------------------------------------------------
// 1A. Ultra-Fast M=1..4 Decode GEMV: Q4, Q8, and Dense BF16/F32
//     Grid: (ceil(outFeatures / 8), rows, 1), TG: (256, 1, 1) -> 8 simdgroups/TG
// ---------------------------------------------------------------------------
kernel void vocello_talker_q4_gemv_f32(
    device const float* x [[buffer(0)]],
    device const uint32_t* wPacked [[buffer(1)]],
    device const bfloat* scales [[buffer(2)]],
    device const bfloat* biases [[buffer(3)]],
    device const void* addBias [[buffer(4)]],
    device float* y [[buffer(5)]],
    device const float* residual [[buffer(6)]],
    constant TalkerLinearParams& p [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint outIdx = tgid.x * 8u + sgid;
    uint row = tgid.y;
    if (outIdx >= p.outFeatures || row >= p.rows) return;

    uint packedCols = p.inFeatures >> 3;
    uint numGroups = p.inFeatures / p.groupSize;

    device const float* xRow = x + uint64_t(row) * uint64_t(p.inFeatures);
    device const uint32_t* wRow = wPacked + uint64_t(outIdx) * uint64_t(packedCols);
    device const bfloat* sRow = scales + uint64_t(outIdx) * uint64_t(numGroups);
    device const bfloat* bRow = biases + uint64_t(outIdx) * uint64_t(numGroups);

    // Unroll 4 packed words (= 32 Q4 elements, always within one group for gs=32 or gs=64)
    // to hoist scale/bias reads 4x and saturate 128-bit memory transactions.
    float sum = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u; // 2 blocks/group for gs=64, 1 block/group for gs=32
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float sc = float(sRow[groupIdx]);
        float bi = float(bRow[groupIdx]);
        uint baseW = blk << 2;
        uint baseCol = baseW << 3;

        float qDot = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            uint32_t packed = wRow[baseW + u];
            float4 x0 = *(device const float4*)(xRow + baseCol + u * 8u);
            float4 x1 = *(device const float4*)(xRow + baseCol + u * 8u + 4u);
            float4 q0 = float4(
                float((packed >>  0) & 0xFu),
                float((packed >>  4) & 0xFu),
                float((packed >>  8) & 0xFu),
                float((packed >> 12) & 0xFu)
            );
            float4 q1 = float4(
                float((packed >> 16) & 0xFu),
                float((packed >> 20) & 0xFu),
                float((packed >> 24) & 0xFu),
                float((packed >> 28) & 0xFu)
            );
            qDot += dot(x0, q0) + dot(x1, q1);
            float4 xs = x0 + x1;
            xSum += (xs.x + xs.y) + (xs.z + xs.w);
        }
        sum += qDot * sc + xSum * bi;
    }
    sum = simd_sum(sum);
    if (lane == 0u) {
        sum += load_bias_val(addBias, outIdx, p.flags);
        if ((p.flags & 4u) != 0u) sum = talker_silu(sum);
        uint64_t outOff = uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx);
        if ((p.flags & 8u) != 0u) sum += residual[outOff];
        y[outOff] = sum;
    }
}

kernel void vocello_talker_q8_gemv_f32(
    device const float* x [[buffer(0)]],
    device const uint32_t* wPacked [[buffer(1)]],
    device const bfloat* scales [[buffer(2)]],
    device const bfloat* biases [[buffer(3)]],
    device const void* addBias [[buffer(4)]],
    device float* y [[buffer(5)]],
    device const float* residual [[buffer(6)]],
    constant TalkerLinearParams& p [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint outIdx = tgid.x * 8u + sgid;
    uint row = tgid.y;
    if (outIdx >= p.outFeatures || row >= p.rows) return;

    uint packedCols = p.inFeatures >> 2;
    uint numGroups = p.inFeatures / p.groupSize;

    device const float* xRow = x + uint64_t(row) * uint64_t(p.inFeatures);
    device const uint32_t* wRow = wPacked + uint64_t(outIdx) * uint64_t(packedCols);
    device const bfloat* sRow = scales + uint64_t(outIdx) * uint64_t(numGroups);
    device const bfloat* bRow = biases + uint64_t(outIdx) * uint64_t(numGroups);

    // Unroll 4 packed words (= 16 Q8 elements, always within one group for gs=32 or gs=64).
    float sum = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 2u : 1u; // 4 blocks/group for gs=64, 2 blocks/group for gs=32
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float sc = float(sRow[groupIdx]);
        float bi = float(bRow[groupIdx]);
        uint baseW = blk << 2;
        uint baseCol = baseW << 2;

        float qDot = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            uint32_t packed = wRow[baseW + u];
            float4 xv = *(device const float4*)(xRow + baseCol + u * 4u);
            float4 qv = float4(
                float((packed >>  0) & 0xFFu),
                float((packed >>  8) & 0xFFu),
                float((packed >> 16) & 0xFFu),
                float((packed >> 24) & 0xFFu)
            );
            qDot += dot(xv, qv);
            xSum += (xv.x + xv.y) + (xv.z + xv.w);
        }
        sum += qDot * sc + xSum * bi;
    }
    sum = simd_sum(sum);
    if (lane == 0u) {
        sum += load_bias_val(addBias, outIdx, p.flags);
        if ((p.flags & 4u) != 0u) sum = talker_silu(sum);
        uint64_t outOff = uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx);
        if ((p.flags & 8u) != 0u) sum += residual[outOff];
        y[outOff] = sum;
    }
}

kernel void vocello_talker_dense_gemv_f32(
    device const float* x [[buffer(0)]],
    device const void* weight [[buffer(1)]],
    device const void* addBias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant TalkerLinearParams& p [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint outIdx = tgid.x * 8u + sgid;
    uint row = tgid.y;
    if (outIdx >= p.outFeatures || row >= p.rows) return;

    device const float* xRow = x + uint64_t(row) * uint64_t(p.inFeatures);
    bool isF32 = (p.flags & 16u) != 0u;
    float sum = 0.0f;
    if (isF32) {
        device const float* wRow = ((device const float*)weight) + uint64_t(outIdx) * uint64_t(p.inFeatures);
        for (uint k = lane; k < p.inFeatures; k += 32u) {
            sum += xRow[k] * wRow[k];
        }
    } else {
        device const bfloat* wRow = ((device const bfloat*)weight) + uint64_t(outIdx) * uint64_t(p.inFeatures);
        for (uint k = lane; k < p.inFeatures; k += 32u) {
            sum += xRow[k] * float(wRow[k]);
        }
    }
    sum = simd_sum(sum);
    if (lane == 0u) {
        sum += load_bias_val(addBias, outIdx, p.flags);
        if ((p.flags & 4u) != 0u) sum = talker_silu(sum);
        uint64_t outOff = uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx);
        if ((p.flags & 8u) != 0u) sum += residual[outOff];
        y[outOff] = sum;
    }
}

// Fused Q4 Gate + Up + SwiGLU GEMV for M=1..4 decode (eliminates intermediate buffer + barrier + SwiGLU launch!)
kernel void vocello_talker_q4_gate_up_swiglu_gemv_f32(
    device const float* x [[buffer(0)]],
    device const uint32_t* gateW [[buffer(1)]],
    device const bfloat* gateS [[buffer(2)]],
    device const bfloat* gateB [[buffer(3)]],
    device const uint32_t* upW [[buffer(4)]],
    device const bfloat* upS [[buffer(5)]],
    device const bfloat* upB [[buffer(6)]],
    device float* y [[buffer(7)]],
    constant TalkerLinearParams& p [[buffer(8)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint outIdx = tgid.x * 8u + sgid;
    uint row = tgid.y;
    if (outIdx >= p.outFeatures || row >= p.rows) return;

    uint packedCols = p.inFeatures >> 3;
    uint numGroups = p.inFeatures / p.groupSize;

    device const float* xRow = x + uint64_t(row) * uint64_t(p.inFeatures);
    uint64_t wOff = uint64_t(outIdx) * uint64_t(packedCols);
    uint64_t gOff = uint64_t(outIdx) * uint64_t(numGroups);

    device const uint32_t* gwRow = gateW + wOff;
    device const bfloat* gsRow = gateS + gOff;
    device const bfloat* gbRow = gateB + gOff;
    device const uint32_t* uwRow = upW + wOff;
    device const bfloat* usRow = upS + gOff;
    device const bfloat* ubRow = upB + gOff;

    float gSum = 0.0f;
    float uSum = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float gsc = float(gsRow[groupIdx]);
        float gbi = float(gbRow[groupIdx]);
        float usc = float(usRow[groupIdx]);
        float ubi = float(ubRow[groupIdx]);
        uint baseW = blk << 2;
        uint baseCol = baseW << 3;

        float gDot = 0.0f;
        float uDot = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            float4 x0 = *(device const float4*)(xRow + baseCol + u * 8u);
            float4 x1 = *(device const float4*)(xRow + baseCol + u * 8u + 4u);
            float4 xs = x0 + x1;
            xSum += (xs.x + xs.y) + (xs.z + xs.w);

            uint32_t gp = gwRow[baseW + u];
            float4 gq0 = float4(float((gp >> 0) & 0xFu), float((gp >> 4) & 0xFu), float((gp >> 8) & 0xFu), float((gp >> 12) & 0xFu));
            float4 gq1 = float4(float((gp >> 16) & 0xFu), float((gp >> 20) & 0xFu), float((gp >> 24) & 0xFu), float((gp >> 28) & 0xFu));
            gDot += dot(x0, gq0) + dot(x1, gq1);

            uint32_t up = uwRow[baseW + u];
            float4 uq0 = float4(float((up >> 0) & 0xFu), float((up >> 4) & 0xFu), float((up >> 8) & 0xFu), float((up >> 12) & 0xFu));
            float4 uq1 = float4(float((up >> 16) & 0xFu), float((up >> 20) & 0xFu), float((up >> 24) & 0xFu), float((up >> 28) & 0xFu));
            uDot += dot(x0, uq0) + dot(x1, uq1);
        }
        gSum += gDot * gsc + xSum * gbi;
        uSum += uDot * usc + xSum * ubi;
    }
    gSum = simd_sum(gSum);
    uSum = simd_sum(uSum);
    if (lane == 0u) {
        y[uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = talker_silu(gSum) * uSum;
    }
}

// Fused RMSNorm + Q4/Q8 Q/K/V GEMV for M=1..4 decode (hiddenSize <= 2048).
// Computes RMSNorm once into threadgroup SRAM, then projects Q, K, and V in one single dispatch!
kernel void vocello_talker_rmsnorm_qkv_gemv_f32(
    device const float* x [[buffer(0)]],
    device const void* normW [[buffer(1)]],
    device const uint32_t* qW [[buffer(2)]],
    device const bfloat* qS [[buffer(3)]],
    device const bfloat* qB [[buffer(4)]],
    device const uint32_t* kW [[buffer(5)]],
    device const bfloat* kS [[buffer(6)]],
    device const bfloat* kB [[buffer(7)]],
    device const uint32_t* vW [[buffer(8)]],
    device const bfloat* vS [[buffer(9)]],
    device const bfloat* vB [[buffer(10)]],
    device float* qOut [[buffer(11)]],
    device float* kOut [[buffer(12)]],
    device float* vOut [[buffer(13)]],
    constant TalkerFusedQKVParams& p [[buffer(14)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint row = tgid.y;
    if (row >= p.rows) return;
    const uint inF = p.inFeatures;
    const uint totalOut = p.qOutFeatures + p.kOutFeatures + p.vOutFeatures;
    const uint gOutIdx = tgid.x * 8u + sgid;

    threadgroup float xNorm[2048];
    threadgroup float partial[8];

    device const float* xRow = x + uint64_t(row) * uint64_t(inF);
    float sumSq = 0.0f;
    for (uint i = tid; i < inF; i += 256u) {
        float xv = xRow[i];
        xNorm[i] = xv;
        sumSq += xv * xv;
    }
    sumSq = simd_sum(sumSq);
    if (lane == 0u) partial[sgid] = sumSq;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float tot = (partial[0] + partial[1]) + (partial[2] + partial[3])
              + (partial[4] + partial[5]) + (partial[6] + partial[7]);
    float invRms = rsqrt(tot / float(inF) + p.rmsNormEps);
    if ((p.flags & 1u) != 0u) {
        device const bfloat* nw = (device const bfloat*)normW;
        for (uint i = tid; i < inF; i += 256u) xNorm[i] = xNorm[i] * invRms * float(nw[i]);
    } else {
        device const float* nw = (device const float*)normW;
        for (uint i = tid; i < inF; i += 256u) xNorm[i] = xNorm[i] * invRms * nw[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gOutIdx >= totalOut) return;

    device const uint32_t* wPtr;
    device const bfloat* sPtr;
    device const bfloat* bPtr;
    device float* dstPtr;
    uint localIdx;
    uint dstStride;
    if (gOutIdx < p.qOutFeatures) {
        localIdx = gOutIdx;
        wPtr = qW; sPtr = qS; bPtr = qB; dstPtr = qOut; dstStride = p.qOutFeatures;
    } else if (gOutIdx < p.qOutFeatures + p.kOutFeatures) {
        localIdx = gOutIdx - p.qOutFeatures;
        wPtr = kW; sPtr = kS; bPtr = kB; dstPtr = kOut; dstStride = p.kOutFeatures;
    } else {
        localIdx = gOutIdx - p.qOutFeatures - p.kOutFeatures;
        wPtr = vW; sPtr = vS; bPtr = vB; dstPtr = vOut; dstStride = p.vOutFeatures;
    }

    uint numGroups = inF / p.groupSize;
    device const bfloat* sRow = sPtr + uint64_t(localIdx) * uint64_t(numGroups);
    device const bfloat* bRow = bPtr + uint64_t(localIdx) * uint64_t(numGroups);
    float sum = 0.0f;

    if ((p.flags & 2u) != 0u) {
        // Q8
        uint packedCols = inF >> 2;
        device const uint32_t* wRow = wPtr + uint64_t(localIdx) * uint64_t(packedCols);
        uint blocks = packedCols >> 2;
        uint blockShift = (p.groupSize == 64u) ? 2u : 1u;
        for (uint blk = lane; blk < blocks; blk += 32u) {
            uint groupIdx = blk >> blockShift;
            float sc = float(sRow[groupIdx]);
            float bi = float(bRow[groupIdx]);
            uint baseW = blk << 2;
            uint baseCol = baseW << 2;
            float qDot = 0.0f;
            float xSum = 0.0f;
            #pragma unroll
            for (uint u = 0; u < 4u; ++u) {
                uint32_t packed = wRow[baseW + u];
                uint col = baseCol + u * 4u;
                float4 xv = float4(xNorm[col], xNorm[col + 1u], xNorm[col + 2u], xNorm[col + 3u]);
                float4 qv = float4(float((packed >> 0) & 0xFFu), float((packed >> 8) & 0xFFu), float((packed >> 16) & 0xFFu), float((packed >> 24) & 0xFFu));
                qDot += dot(xv, qv);
                xSum += (xv.x + xv.y) + (xv.z + xv.w);
            }
            sum += qDot * sc + xSum * bi;
        }
    } else {
        // Q4
        uint packedCols = inF >> 3;
        device const uint32_t* wRow = wPtr + uint64_t(localIdx) * uint64_t(packedCols);
        uint blocks = packedCols >> 2;
        uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
        for (uint blk = lane; blk < blocks; blk += 32u) {
            uint groupIdx = blk >> blockShift;
            float sc = float(sRow[groupIdx]);
            float bi = float(bRow[groupIdx]);
            uint baseW = blk << 2;
            uint baseCol = baseW << 3;
            float qDot = 0.0f;
            float xSum = 0.0f;
            #pragma unroll
            for (uint u = 0; u < 4u; ++u) {
                uint32_t packed = wRow[baseW + u];
                uint col = baseCol + u * 8u;
                float4 x0 = float4(xNorm[col], xNorm[col + 1u], xNorm[col + 2u], xNorm[col + 3u]);
                float4 x1 = float4(xNorm[col + 4u], xNorm[col + 5u], xNorm[col + 6u], xNorm[col + 7u]);
                float4 q0 = float4(float((packed >> 0) & 0xFu), float((packed >> 4) & 0xFu), float((packed >> 8) & 0xFu), float((packed >> 12) & 0xFu));
                float4 q1 = float4(float((packed >> 16) & 0xFu), float((packed >> 20) & 0xFu), float((packed >> 24) & 0xFu), float((packed >> 28) & 0xFu));
                qDot += dot(x0, q0) + dot(x1, q1);
                float4 xs = x0 + x1;
                xSum += (xs.x + xs.y) + (xs.z + xs.w);
            }
            sum += qDot * sc + xSum * bi;
        }
    }
    sum = simd_sum(sum);
    if (lane == 0u) {
        dstPtr[uint64_t(row) * uint64_t(dstStride) + uint64_t(localIdx)] = sum;
    }
}

// Fused RMSNorm + Q4 Gate + Up + SwiGLU GEMV for M=1..4 decode (hiddenSize <= 2048).
kernel void vocello_talker_rmsnorm_q4_gate_up_swiglu_gemv_f32(
    device const float* x [[buffer(0)]],
    device const void* normW [[buffer(1)]],
    device const uint32_t* gateW [[buffer(2)]],
    device const bfloat* gateS [[buffer(3)]],
    device const bfloat* gateB [[buffer(4)]],
    device const uint32_t* upW [[buffer(5)]],
    device const bfloat* upS [[buffer(6)]],
    device const bfloat* upB [[buffer(7)]],
    device float* y [[buffer(8)]],
    constant TalkerFusedGateUpParams& p [[buffer(9)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint row = tgid.y;
    if (row >= p.rows) return;
    const uint inF = p.inFeatures;
    const uint outIdx = tgid.x * 8u + sgid;

    threadgroup float xNorm[2048];
    threadgroup float partial[8];

    device const float* xRow = x + uint64_t(row) * uint64_t(inF);
    float sumSq = 0.0f;
    for (uint i = tid; i < inF; i += 256u) {
        float xv = xRow[i];
        xNorm[i] = xv;
        sumSq += xv * xv;
    }
    sumSq = simd_sum(sumSq);
    if (lane == 0u) partial[sgid] = sumSq;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float tot = (partial[0] + partial[1]) + (partial[2] + partial[3])
              + (partial[4] + partial[5]) + (partial[6] + partial[7]);
    float invRms = rsqrt(tot / float(inF) + p.rmsNormEps);
    if (p.normIsBF16 != 0u) {
        device const bfloat* nw = (device const bfloat*)normW;
        for (uint i = tid; i < inF; i += 256u) xNorm[i] = xNorm[i] * invRms * float(nw[i]);
    } else {
        device const float* nw = (device const float*)normW;
        for (uint i = tid; i < inF; i += 256u) xNorm[i] = xNorm[i] * invRms * nw[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (outIdx >= p.outFeatures) return;

    uint packedCols = inF >> 3;
    uint numGroups = inF / p.groupSize;
    uint64_t wOff = uint64_t(outIdx) * uint64_t(packedCols);
    uint64_t gOff = uint64_t(outIdx) * uint64_t(numGroups);

    device const uint32_t* gwRow = gateW + wOff;
    device const bfloat* gsRow = gateS + gOff;
    device const bfloat* gbRow = gateB + gOff;
    device const uint32_t* uwRow = upW + wOff;
    device const bfloat* usRow = upS + gOff;
    device const bfloat* ubRow = upB + gOff;

    float gSum = 0.0f;
    float uSum = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float gsc = float(gsRow[groupIdx]);
        float gbi = float(gbRow[groupIdx]);
        float usc = float(usRow[groupIdx]);
        float ubi = float(ubRow[groupIdx]);
        uint baseW = blk << 2;
        uint baseCol = baseW << 3;

        float gDot = 0.0f;
        float uDot = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            uint col = baseCol + u * 8u;
            float4 x0 = float4(xNorm[col], xNorm[col + 1u], xNorm[col + 2u], xNorm[col + 3u]);
            float4 x1 = float4(xNorm[col + 4u], xNorm[col + 5u], xNorm[col + 6u], xNorm[col + 7u]);
            float4 xs = x0 + x1;
            xSum += (xs.x + xs.y) + (xs.z + xs.w);

            uint32_t gp = gwRow[baseW + u];
            float4 gq0 = float4(float((gp >> 0) & 0xFu), float((gp >> 4) & 0xFu), float((gp >> 8) & 0xFu), float((gp >> 12) & 0xFu));
            float4 gq1 = float4(float((gp >> 16) & 0xFu), float((gp >> 20) & 0xFu), float((gp >> 24) & 0xFu), float((gp >> 28) & 0xFu));
            gDot += dot(x0, gq0) + dot(x1, gq1);

            uint32_t up = uwRow[baseW + u];
            float4 uq0 = float4(float((up >> 0) & 0xFu), float((up >> 4) & 0xFu), float((up >> 8) & 0xFu), float((up >> 12) & 0xFu));
            float4 uq1 = float4(float((up >> 16) & 0xFu), float((up >> 20) & 0xFu), float((up >> 24) & 0xFu), float((up >> 28) & 0xFu));
            uDot += dot(x0, uq0) + dot(x1, uq1);
        }
        gSum += gDot * gsc + xSum * gbi;
        uSum += uDot * usc + xSum * ubi;
    }
    gSum = simd_sum(gSum);
    uSum = simd_sum(uSum);
    if (lane == 0u) {
        y[uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = talker_silu(gSum) * uSum;
    }
}

// Fused RMSNorm + Q4 single-row/multi-row GEMV for M=1..4 decode (inFeatures <= 2048, no additive bias).
// Used to fuse final CodePredictor RMSNorm + lm_head into one dispatch (eliminates 15 barriers/frame).
kernel void vocello_talker_rmsnorm_q4_gemv_f32(
    device const float* x [[buffer(0)]],
    device const void* normW [[buffer(1)]],
    device const uint32_t* wPacked [[buffer(2)]],
    device const bfloat* scales [[buffer(3)]],
    device const bfloat* biases [[buffer(4)]],
    device float* y [[buffer(5)]],
    constant TalkerFusedGateUpParams& p [[buffer(6)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint row = tgid.y;
    if (row >= p.rows) return;
    const uint inF = p.inFeatures;
    const uint outIdx = tgid.x * 8u + sgid;

    threadgroup float xNorm[2048];
    threadgroup float partial[8];

    device const float* xRow = x + uint64_t(row) * uint64_t(inF);
    float sumSq = 0.0f;
    for (uint i = tid; i < inF; i += 256u) {
        float xv = xRow[i];
        xNorm[i] = xv;
        sumSq += xv * xv;
    }
    sumSq = simd_sum(sumSq);
    if (lane == 0u) partial[sgid] = sumSq;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float tot = (partial[0] + partial[1]) + (partial[2] + partial[3])
              + (partial[4] + partial[5]) + (partial[6] + partial[7]);
    float invRms = rsqrt(tot / float(inF) + p.rmsNormEps);
    if (p.normIsBF16 != 0u) {
        device const bfloat* nw = (device const bfloat*)normW;
        for (uint i = tid; i < inF; i += 256u) xNorm[i] = xNorm[i] * invRms * float(nw[i]);
    } else {
        device const float* nw = (device const float*)normW;
        for (uint i = tid; i < inF; i += 256u) xNorm[i] = xNorm[i] * invRms * nw[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (outIdx >= p.outFeatures) return;

    uint packedCols = inF >> 3;
    uint numGroups = inF / p.groupSize;
    device const uint32_t* wRow = wPacked + uint64_t(outIdx) * uint64_t(packedCols);
    device const bfloat* sRow = scales + uint64_t(outIdx) * uint64_t(numGroups);
    device const bfloat* bRow = biases + uint64_t(outIdx) * uint64_t(numGroups);

    float sum = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float sc = float(sRow[groupIdx]);
        float bi = float(bRow[groupIdx]);
        uint baseW = blk << 2;
        uint baseCol = baseW << 3;
        float qDot = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            uint32_t packed = wRow[baseW + u];
            uint col = baseCol + u * 8u;
            float4 x0 = float4(xNorm[col], xNorm[col + 1u], xNorm[col + 2u], xNorm[col + 3u]);
            float4 x1 = float4(xNorm[col + 4u], xNorm[col + 5u], xNorm[col + 6u], xNorm[col + 7u]);
            float4 q0 = float4(float((packed >> 0) & 0xFu), float((packed >> 4) & 0xFu), float((packed >> 8) & 0xFu), float((packed >> 12) & 0xFu));
            float4 q1 = float4(float((packed >> 16) & 0xFu), float((packed >> 20) & 0xFu), float((packed >> 24) & 0xFu), float((packed >> 28) & 0xFu));
            qDot += dot(x0, q0) + dot(x1, q1);
            float4 xs = x0 + x1;
            xSum += (xs.x + xs.y) + (xs.z + xs.w);
        }
        sum += qDot * sc + xSum * bi;
    }
    sum = simd_sum(sum);
    if (lane == 0u) {
        y[uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = sum;
    }
}

// Single-dispatch sum of all 16 codec embeddings (talker.codec_embedding[c0] + sum cp.codec_embedding[i][c_{i+1}]).
kernel void vocello_talker_sum_codec_embeds_f32(
    device const int32_t* codes [[buffer(0)]],
    device const uint8_t* weightsBase [[buffer(1)]],
    device const uint64_t* byteOffsets [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant TalkerSumCodecEmbedsParams& p [[buffer(4)]],
    uint tid [[thread_position_in_grid]]
) {
    if (tid >= p.dim) return;
    float acc = 0.0f;
    for (uint g = 0; g < p.numGroups; ++g) {
        int32_t tok = codes[g];
        uint vocab = (g == 0u) ? p.talkerVocab : p.cpVocab;
        if (tok < 0 || uint(tok) >= vocab) {
            out[tid] = NAN;
            return;
        }
        bool isF32 = (g == 0u) ? ((p.flags & 1u) != 0u) : ((p.flags & 2u) != 0u);
        device const uint8_t* tbl = weightsBase + byteOffsets[g];
        uint64_t idx = uint64_t(tok) * uint64_t(p.dim) + uint64_t(tid);
        if (isF32) {
            acc += ((device const float*)tbl)[idx];
        } else {
            acc += float(((device const bfloat*)tbl)[idx]);
        }
    }
    out[tid] = acc;
}

// ---------------------------------------------------------------------------
// 1B. Tiled Strict-FP32 simdgroup_float8x8 Prefill GEMMs (Q4, Q8, Dense BF16/F32)
//     Grid: (ceil(outFeatures / 32), ceil(rows / 32), 1), TG: (128, 1, 1)
// ---------------------------------------------------------------------------
kernel void vocello_talker_q4_gemm_tiled_f32(
    device const float* x [[buffer(0)]],
    device const uint32_t* wPacked [[buffer(1)]],
    device const bfloat* scales [[buffer(2)]],
    device const bfloat* biases [[buffer(3)]],
    device const void* addBias [[buffer(4)]],
    device float* y [[buffer(5)]],
    device const float* residual [[buffer(6)]],
    constant TalkerLinearParams& p [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint colBase = tgid.x * 32u;
    const uint rowBase = tgid.y * 32u;
    const uint K = p.inFeatures;
    const uint packedCols = K >> 3;
    const uint numGroups = K / p.groupSize;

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
    const uint64_t wRowBase = cValid ? (uint64_t(cLoad) * uint64_t(packedCols)) : 0ULL;
    const uint64_t gRowBase = cValid ? (uint64_t(cLoad) * uint64_t(numGroups)) : 0ULL;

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
            uint groupIdx = k / p.groupSize;
            float sc = float(scales[gRowBase + uint64_t(groupIdx)]);
            float bi = float(biases[gRowBase + uint64_t(groupIdx)]);
            uint32_t packed = wPacked[wRowBase + uint64_t(k >> 3)];
            uint sh = (k & 7u) * 4u;
            wTile[(loadCol4 + 0u) * 32u + loadRow] = float((packed >> (sh +  0u)) & 0xFu) * sc + bi;
            wTile[(loadCol4 + 1u) * 32u + loadRow] = float((packed >> (sh +  4u)) & 0xFu) * sc + bi;
            wTile[(loadCol4 + 2u) * 32u + loadRow] = float((packed >> (sh +  8u)) & 0xFu) * sc + bi;
            wTile[(loadCol4 + 3u) * 32u + loadRow] = float((packed >> (sh + 12u)) & 0xFu) * sc + bi;
        } else {
            for (uint u = 0; u < 4u; ++u) {
                wTile[(loadCol4 + u) * 32u + loadRow] = 0.0f;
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
            float val = outTile[idx] + load_bias_val(addBias, c, p.flags);
            if ((p.flags & 4u) != 0u) val = talker_silu(val);
            uint64_t outIdx = uint64_t(r) * uint64_t(p.outFeatures) + uint64_t(c);
            if ((p.flags & 8u) != 0u) val += residual[outIdx];
            y[outIdx] = val;
        }
    }
}

kernel void vocello_talker_q8_gemm_tiled_f32(
    device const float* x [[buffer(0)]],
    device const uint32_t* wPacked [[buffer(1)]],
    device const bfloat* scales [[buffer(2)]],
    device const bfloat* biases [[buffer(3)]],
    device const void* addBias [[buffer(4)]],
    device float* y [[buffer(5)]],
    device const float* residual [[buffer(6)]],
    constant TalkerLinearParams& p [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint colBase = tgid.x * 32u;
    const uint rowBase = tgid.y * 32u;
    const uint K = p.inFeatures;
    const uint packedCols = K >> 2;
    const uint numGroups = K / p.groupSize;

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
    const uint64_t wRowBase = cValid ? (uint64_t(cLoad) * uint64_t(packedCols)) : 0ULL;
    const uint64_t gRowBase = cValid ? (uint64_t(cLoad) * uint64_t(numGroups)) : 0ULL;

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
            uint groupIdx = k / p.groupSize;
            float sc = float(scales[gRowBase + uint64_t(groupIdx)]);
            float bi = float(biases[gRowBase + uint64_t(groupIdx)]);
            uint32_t packed = wPacked[wRowBase + uint64_t(k >> 2)];
            wTile[(loadCol4 + 0u) * 32u + loadRow] = float((packed >>  0u) & 0xFFu) * sc + bi;
            wTile[(loadCol4 + 1u) * 32u + loadRow] = float((packed >>  8u) & 0xFFu) * sc + bi;
            wTile[(loadCol4 + 2u) * 32u + loadRow] = float((packed >> 16u) & 0xFFu) * sc + bi;
            wTile[(loadCol4 + 3u) * 32u + loadRow] = float((packed >> 24u) & 0xFFu) * sc + bi;
        } else {
            for (uint u = 0; u < 4u; ++u) {
                wTile[(loadCol4 + u) * 32u + loadRow] = 0.0f;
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
            float val = outTile[idx] + load_bias_val(addBias, c, p.flags);
            if ((p.flags & 4u) != 0u) val = talker_silu(val);
            uint64_t outIdx = uint64_t(r) * uint64_t(p.outFeatures) + uint64_t(c);
            if ((p.flags & 8u) != 0u) val += residual[outIdx];
            y[outIdx] = val;
        }
    }
}

kernel void vocello_talker_dense_gemm_tiled_f32(
    device const float* x [[buffer(0)]],
    device const void* weight [[buffer(1)]],
    device const void* addBias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant TalkerLinearParams& p [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint colBase = tgid.x * 32u;
    const uint rowBase = tgid.y * 32u;
    const uint K = p.inFeatures;
    const bool isF32 = (p.flags & 16u) != 0u;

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
        for (uint u = 0; u < 4u; ++u) {
            xTile[xIdx + u] = (rValid && (k + u) < K) ? x[xRowBase + uint64_t(k + u)] : 0.0f;
        }
        if (isF32) {
            device const float* wf = (device const float*)weight;
            for (uint u = 0; u < 4u; ++u) {
                wTile[(loadCol4 + u) * 32u + loadRow] = (cValid && (k + u) < K) ? wf[wRowBase + uint64_t(k + u)] : 0.0f;
            }
        } else {
            device const bfloat* wb = (device const bfloat*)weight;
            for (uint u = 0; u < 4u; ++u) {
                wTile[(loadCol4 + u) * 32u + loadRow] = (cValid && (k + u) < K) ? float(wb[wRowBase + uint64_t(k + u)]) : 0.0f;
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
            float val = outTile[idx] + load_bias_val(addBias, c, p.flags);
            if ((p.flags & 4u) != 0u) val = talker_silu(val);
            uint64_t outIdx = uint64_t(r) * uint64_t(p.outFeatures) + uint64_t(c);
            if ((p.flags & 8u) != 0u) val += residual[outIdx];
            y[outIdx] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 2. RMSNorm, SwiGLU, Add, and Zero-Residency Q8/BF16 Embedding Lookups
// ---------------------------------------------------------------------------
kernel void vocello_talker_rmsnorm_f32(
    device const float* x [[buffer(0)]],
    device const void* weight [[buffer(1)]],
    device float* y [[buffer(2)]],
    constant TalkerNormParams& p [[buffer(3)]],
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
    if (lane == 0u) partial[sgid] = sumSq;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = (partial[0] + partial[1]) + (partial[2] + partial[3])
                + (partial[4] + partial[5]) + (partial[6] + partial[7]);
    float s = rsqrt(total / float(p.dim) + p.eps);
    if (p.weightIsBF16 != 0u) {
        device const bfloat* wb = (device const bfloat*)weight;
        for (uint i = tid; i < p.dim; i += 256u) {
            yRow[i] = xRow[i] * s * float(wb[i]);
        }
    } else {
        device const float* wf = (device const float*)weight;
        for (uint i = tid; i < p.dim; i += 256u) {
            yRow[i] = xRow[i] * s * wf[i];
        }
    }
}

kernel void vocello_talker_swiglu_f32(
    device const float* gate [[buffer(0)]],
    device const float* up [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant uint32_t& count [[buffer(3)]],
    uint tid [[thread_position_in_grid]]
) {
    if (tid >= count) return;
    out[tid] = talker_silu(gate[tid]) * up[tid];
}

kernel void vocello_talker_vec_add_f32(
    device const float* a [[buffer(0)]],
    device const float* b [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant uint32_t& count [[buffer(3)]],
    uint tid [[thread_position_in_grid]]
) {
    if (tid >= count) return;
    out[tid] = a[tid] + b[tid];
}

kernel void vocello_talker_embed_q8_f32(
    device const int32_t* tokenIDs [[buffer(0)]],
    device const uint32_t* wPacked [[buffer(1)]],
    device const bfloat* scales [[buffer(2)]],
    device const bfloat* biases [[buffer(3)]],
    device float* out [[buffer(4)]],
    constant TalkerEmbedQ8Params& p [[buffer(5)]],
    uint2 gid [[thread_position_in_grid]] // (d in 0..<dim, row in 0..<count)
) {
    uint d = gid.x;
    uint row = gid.y;
    if (d >= p.dim || row >= p.count) return;
    int32_t tok = tokenIDs[row];
    if (tok < 0 || uint(tok) >= p.vocabSize) {
        out[uint64_t(row) * uint64_t(p.dim) + uint64_t(d)] = NAN;
        return;
    }
    uint packedCols = p.dim >> 2;
    uint numGroups = p.dim / p.groupSize;
    uint wordIdx = d >> 2;
    uint byteShift = (d & 3u) * 8u;
    uint groupIdx = d / p.groupSize;
    uint32_t packed = wPacked[uint64_t(tok) * uint64_t(packedCols) + uint64_t(wordIdx)];
    float q = float((packed >> byteShift) & 0xFFu);
    float sc = float(scales[uint64_t(tok) * uint64_t(numGroups) + uint64_t(groupIdx)]);
    float bi = float(biases[uint64_t(tok) * uint64_t(numGroups) + uint64_t(groupIdx)]);
    out[uint64_t(row) * uint64_t(p.dim) + uint64_t(d)] = q * sc + bi;
}

kernel void vocello_talker_embed_dense_f32(
    device const int32_t* tokenIDs [[buffer(0)]],
    device const void* table [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant TalkerEmbedBF16Params& p [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]] // (d in 0..<dim, row in 0..<count)
) {
    uint d = gid.x;
    uint row = gid.y;
    if (d >= p.dim || row >= p.count) return;
    int32_t tok = tokenIDs[p.tokenIndexOffset + row];
    uint64_t dstIdx = uint64_t(p.dstRowOffset + row) * uint64_t(p.dim) + uint64_t(d);
    if (tok < 0 || uint(tok) >= p.vocabSize) {
        out[dstIdx] = NAN;
        return;
    }
    float val;
    if ((p.flags & 2u) != 0u) {
        val = ((device const float*)table)[uint64_t(tok) * uint64_t(p.dim) + uint64_t(d)];
    } else {
        val = float(((device const bfloat*)table)[uint64_t(tok) * uint64_t(p.dim) + uint64_t(d)]);
    }
    if ((p.flags & 1u) != 0u) {
        out[dstIdx] += val;
    } else {
        out[dstIdx] = val;
    }
}

// ---------------------------------------------------------------------------
// 3. Fused Per-Head Q/K RMSNorm + 1D/3D-MRoPE + BF16 KV Cache Write
//    Grid: (numQHeads + numKVHeads, seqLen, 1), TG: (32, 1, 1) (1 simdgroup/head)
//    Supports headDim <= 128 (even).
// ---------------------------------------------------------------------------
kernel void vocello_talker_qk_norm_rope_kv_f32(
    device float* q [[buffer(0)]],           // [seqLen, numQHeads * headDim] (modified in place)
    device const float* kIn [[buffer(1)]],   // [seqLen, numKVHeads * headDim]
    device const float* vIn [[buffer(2)]],   // [seqLen, numKVHeads * headDim]
    device const void* qNormW [[buffer(3)]], // [headDim]
    device const void* kNormW [[buffer(4)]], // [headDim]
    device const int32_t* posIds3D [[buffer(5)]], // [3, seqLen] when useMRoPE != 0
    device void* kCacheRaw [[buffer(6)]],    // [kvCapacity, numKVHeads * headDim] (half or float)
    device void* vCacheRaw [[buffer(7)]],    // [kvCapacity, numKVHeads * headDim] (half or float)
    constant TalkerQKNormRoPEKVParams& p [[buffer(8)]],
    uint2 tgid [[threadgroup_position_in_grid]], // (headSlot in 0..<(numQ+numKV), t in 0..<seqLen)
    uint lane [[thread_index_in_simdgroup]]
) {
    uint headSlot = tgid.x;
    uint t = tgid.y;
    if (t >= p.seqLen || headSlot >= (p.numQHeads + p.numKVHeads)) return;

    const uint D = p.headDim;
    const uint halfD = D >> 1;
    const bool isQ = (headSlot < p.numQHeads);
    const uint h = isQ ? headSlot : (headSlot - p.numQHeads);
    const bool normIsBF16 = (p.flags & 1u) != 0u;
    const bool useMRoPE = (p.flags & 2u) != 0u;
    const bool kvIsFP32 = (p.flags & 4u) != 0u;

    threadgroup float hBuf[128];

    uint64_t inBase = isQ
        ? (uint64_t(t) * uint64_t(p.numQHeads * D) + uint64_t(h * D))
        : (uint64_t(t) * uint64_t(p.numKVHeads * D) + uint64_t(h * D));

    // Step 1: Load head into threadgroup memory & compute strict FP32 RMSNorm.
    float sumSq = 0.0f;
    for (uint d = lane; d < D; d += 32u) {
        float v = isQ ? q[inBase + d] : kIn[inBase + d];
        hBuf[d] = v;
        sumSq += v * v;
    }
    sumSq = simd_sum(sumSq);
    float invRms = rsqrt(sumSq / float(D) + p.rmsNormEps);

    device const void* nw = isQ ? qNormW : kNormW;
    for (uint d = lane; d < D; d += 32u) {
        float w = normIsBF16 ? float(((device const bfloat*)nw)[d]) : ((device const float*)nw)[d];
        hBuf[d] = hBuf[d] * invRms * w;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Step 2: Apply split-half RoPE (1D sequential OR 3D interleaved MRoPE) & write outputs.
    uint absPos = p.posOffset + t;
    uint cacheSlot = absPos;
    if (p.kvKeep > 0u && p.kvWindow > 0u && absPos >= p.kvKeep) {
        cacheSlot = p.kvKeep + ((absPos - p.kvKeep) % p.kvWindow);
    }

    if (!isQ && cacheSlot >= p.kvCapacity) return;

    uint64_t kvBase = uint64_t(cacheSlot) * uint64_t(p.numKVHeads * D) + uint64_t(h * D);

    for (uint pair = lane; pair < halfD; pair += 32u) {
        int32_t ropePos = int32_t(absPos);
        if (useMRoPE) {
            uint mod3 = pair % 3u;
            uint axis = 0u;
            if (mod3 == 1u && pair < p.mropeH * 3u) {
                axis = 1u;
            } else if (mod3 == 2u && pair < p.mropeW * 3u) {
                axis = 2u;
            }
            ropePos = posIds3D[uint64_t(axis) * uint64_t(p.seqLen) + uint64_t(t)];
        }
        float exponent = float(2u * pair) / float(D);
        float invFreq = 1.0f / pow(p.ropeTheta, exponent);
        float angle = float(ropePos) * invFreq;
        float c = cos(angle);
        float s = sin(angle);

        float x0 = hBuf[pair];
        float x1 = hBuf[pair + halfD];
        float y0 = x0 * c - x1 * s;
        float y1 = x1 * c + x0 * s;

        if (isQ) {
            q[inBase + pair] = y0;
            q[inBase + pair + halfD] = y1;
        } else if (kvIsFP32) {
            device float* kCache = (device float*)kCacheRaw;
            device float* vCache = (device float*)vCacheRaw;
            kCache[kvBase + pair] = y0;
            kCache[kvBase + pair + halfD] = y1;
            vCache[kvBase + pair] = vIn[inBase + pair];
            vCache[kvBase + pair + halfD] = vIn[inBase + pair + halfD];
        } else {
            device half* kCache = (device half*)kCacheRaw;
            device half* vCache = (device half*)vCacheRaw;
            kCache[kvBase + pair] = half(y0);
            kCache[kvBase + pair + halfD] = half(y1);
            vCache[kvBase + pair] = half(vIn[inBase + pair]);
            vCache[kvBase + pair + halfD] = half(vIn[inBase + pair + halfD]);
        }
    }
}

// ---------------------------------------------------------------------------
// 4. GQA Online-Softmax FlashAttention SDPA (FP32 Q, FP16 or FP32 KV Cache)
//    Supports linear causal AND rotating pinned-prefix (keep + window) KV cache!
//    Grid: (numQHeads, seqLen, 1), TG: (32, 1, 1) -> 1 simdgroup per (head, qIdx)
// ---------------------------------------------------------------------------
inline void sdpa_attend_slot(
    uint slot,
    uint kvStride,
    uint kvh,
    uint D,
    uint lane,
    float scale,
    bool kvIsFP32,
    device const void* kCacheRaw,
    device const void* vCacheRaw,
    float q0, float q1, float q2, float q3,
    thread float& runningMax,
    thread float& runningSum,
    thread float& acc0, thread float& acc1, thread float& acc2, thread float& acc3
) {
    uint64_t kvBase = uint64_t(slot) * uint64_t(kvStride) + uint64_t(kvh * D);
    float k0, k1, k2, k3, v0, v1, v2, v3;
    if (kvIsFP32) {
        device const float* kCache = (device const float*)kCacheRaw;
        device const float* vCache = (device const float*)vCacheRaw;
        k0 = (lane       < D) ? kCache[kvBase + lane      ] : 0.0f;
        k1 = (lane + 32u < D) ? kCache[kvBase + lane + 32u] : 0.0f;
        k2 = (lane + 64u < D) ? kCache[kvBase + lane + 64u] : 0.0f;
        k3 = (lane + 96u < D) ? kCache[kvBase + lane + 96u] : 0.0f;
        v0 = (lane       < D) ? vCache[kvBase + lane      ] : 0.0f;
        v1 = (lane + 32u < D) ? vCache[kvBase + lane + 32u] : 0.0f;
        v2 = (lane + 64u < D) ? vCache[kvBase + lane + 64u] : 0.0f;
        v3 = (lane + 96u < D) ? vCache[kvBase + lane + 96u] : 0.0f;
    } else {
        device const half* kCache = (device const half*)kCacheRaw;
        device const half* vCache = (device const half*)vCacheRaw;
        k0 = (lane       < D) ? float(kCache[kvBase + lane      ]) : 0.0f;
        k1 = (lane + 32u < D) ? float(kCache[kvBase + lane + 32u]) : 0.0f;
        k2 = (lane + 64u < D) ? float(kCache[kvBase + lane + 64u]) : 0.0f;
        k3 = (lane + 96u < D) ? float(kCache[kvBase + lane + 96u]) : 0.0f;
        v0 = (lane       < D) ? float(vCache[kvBase + lane      ]) : 0.0f;
        v1 = (lane + 32u < D) ? float(vCache[kvBase + lane + 32u]) : 0.0f;
        v2 = (lane + 64u < D) ? float(vCache[kvBase + lane + 64u]) : 0.0f;
        v3 = (lane + 96u < D) ? float(vCache[kvBase + lane + 96u]) : 0.0f;
    }

    float dotVal = simd_sum(q0 * k0 + q1 * k1 + q2 * k2 + q3 * k3) * scale;
    float newMax = (isnan(dotVal) || dotVal > runningMax) ? dotVal : runningMax;
    float rescale = exp(runningMax - newMax);
    float w = exp(dotVal - newMax);

    acc0 = acc0 * rescale + w * v0;
    acc1 = acc1 * rescale + w * v1;
    acc2 = acc2 * rescale + w * v2;
    acc3 = acc3 * rescale + w * v3;
    runningSum = runningSum * rescale + w;
    runningMax = newMax;
}

kernel void vocello_talker_gqa_sdpa_f32(
    device const float* q [[buffer(0)]],       // [seqLen, numQHeads * headDim]
    device const void* kCacheRaw [[buffer(1)]], // [kvCapacity, numKVHeads * headDim]
    device const void* vCacheRaw [[buffer(2)]], // [kvCapacity, numKVHeads * headDim]
    device float* out [[buffer(3)]],           // [seqLen, numQHeads * headDim]
    constant TalkerSDPAParams& p [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint qh = tgid.x;
    uint qIdx = tgid.y;
    if (qh >= p.numQHeads || qIdx >= p.seqLen) return;

    const uint D = p.headDim;
    const uint gqaRatio = p.numQHeads / p.numKVHeads;
    const uint kvh = qh / gqaRatio;
    const uint qStride = p.numQHeads * D;
    const uint kvStride = p.numKVHeads * D;
    const bool kvIsFP32 = (p.kvIsFP32 != 0u);

    uint64_t qBase = uint64_t(qIdx) * uint64_t(qStride) + uint64_t(qh * D);
    float q0 = (lane       < D) ? q[qBase + lane      ] : 0.0f;
    float q1 = (lane + 32u < D) ? q[qBase + lane + 32u] : 0.0f;
    float q2 = (lane + 64u < D) ? q[qBase + lane + 64u] : 0.0f;
    float q3 = (lane + 96u < D) ? q[qBase + lane + 96u] : 0.0f;

    uint qPos = p.posOffset + qIdx;
    uint kEnd = qPos + 1u;

    float runningMax = -INFINITY;
    float runningSum = 0.0f;
    float acc0 = 0.0f;
    float acc1 = 0.0f;
    float acc2 = 0.0f;
    float acc3 = 0.0f;

    const bool rotating = (p.kvKeep > 0u && p.kvWindow > 0u && kEnd > p.kvKeep + p.kvWindow);

    // Phase A: Pinned prefix [0 ..< keep] (or all [0 ..< kEnd] when not yet rotated)
    uint phaseAEnd = rotating ? p.kvKeep : kEnd;
    for (uint kPos = 0u; kPos < phaseAEnd; ++kPos) {
        uint slot = kPos;
        if (p.kvKeep > 0u && p.kvWindow > 0u && kPos >= p.kvKeep) {
            slot = p.kvKeep + ((kPos - p.kvKeep) % p.kvWindow);
        }
        if (slot < p.kvCapacity) {
            sdpa_attend_slot(slot, kvStride, kvh, D, lane, p.scale, kvIsFP32, kCacheRaw, vCacheRaw, q0, q1, q2, q3, runningMax, runningSum, acc0, acc1, acc2, acc3);
        }
    }

    // Phase B: Sliding rotating tail [(kEnd - kvWindow) ..< kEnd] when rotated
    if (rotating) {
        uint tailStart = kEnd - p.kvWindow;
        for (uint kPos = tailStart; kPos < kEnd; ++kPos) {
            uint slot = p.kvKeep + ((kPos - p.kvKeep) % p.kvWindow);
            if (slot < p.kvCapacity) {
                sdpa_attend_slot(slot, kvStride, kvh, D, lane, p.scale, kvIsFP32, kCacheRaw, vCacheRaw, q0, q1, q2, q3, runningMax, runningSum, acc0, acc1, acc2, acc3);
            }
        }
    }

    float invSum = 1.0f / runningSum;
    uint64_t outBase = uint64_t(qIdx) * uint64_t(qStride) + uint64_t(qh * D);
    if (lane       < D) out[outBase + lane      ] = acc0 * invSum;
    if (lane + 32u < D) out[outBase + lane + 32u] = acc1 * invSum;
    if (lane + 64u < D) out[outBase + lane + 64u] = acc2 * invSum;
    if (lane + 96u < D) out[outBase + lane + 96u] = acc3 * invSum;
}

// ---------------------------------------------------------------------------
// 5. GPU-Resident Sampler + AQ-04 Introspection + Philox4x32-10 Categorical
//    Single threadgroup (256 threads = 8 simdgroups) over vocabSize <= 4096.
//    Fails closed on any non-finite logit (writes token = -1, entropy = NAN).
// ---------------------------------------------------------------------------
kernel void vocello_talker_sample_and_introspect_f32(
    device const float* logits [[buffer(0)]],      // [vocabSize]
    device uint8_t* seenMask [[buffer(1)]],        // [vocabSize] (optional repetition mask)
    device int32_t* outCodes [[buffer(2)]],        // writes outCodes[p.outCodeOffset]
    device float* outIntrospect [[buffer(3)]],     // [2]: entropy, eosProbability (when computeIntrospect != 0)
    constant TalkerSampleParams& p [[buffer(4)]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    const uint V = p.vocabSize;
    if (V == 0u || V > 4096u) {
        if (tid == 0u) outCodes[p.outCodeOffset] = -1;
        return;
    }
    const bool allowsEOS = (p.flags & 1u) != 0u;
    const bool suppressAboveCodec = (p.flags & 2u) != 0u;
    const bool reinsertsEOS = (p.flags & 4u) != 0u;
    const bool updateSeenMask = (p.flags & 8u) != 0u;
    const bool computeIntrospect = (p.flags & 16u) != 0u;

    threadgroup float tgLogits[4096];
    threadgroup float sgFloat[8];
    threadgroup uint sgUint[8];
    threadgroup uint anyNonFiniteShared;
    threadgroup float sharedScalars[2];

    if (tid == 0u) anyNonFiniteShared = 0u;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Step 1: Load raw logits into threadgroup memory & check finiteness.
    bool localNonFinite = false;
    for (uint i = tid; i < V; i += 256u) {
        float lv = logits[i];
        if (!isfinite(lv)) localNonFinite = true;
        tgLogits[i] = lv;
    }
    uint sgNF = simd_sum(localNonFinite ? 1u : 0u);
    if (lane == 0u) sgUint[sgid] = sgNF;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        uint tot = 0u;
        for (uint i = 0; i < 8u; ++i) tot += sgUint[i];
        anyNonFiniteShared = tot;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (anyNonFiniteShared != 0u) {
        if (tid == 0u) {
            outCodes[p.outCodeOffset] = -1;
            if (computeIntrospect) {
                outIntrospect[0] = NAN;
                outIntrospect[1] = NAN;
            }
        }
        return;
    }

    // Step 2: AQ-04 Introspection on raw logits over [0 ..< codecVocabSize] U {eosTokenId}
    if (computeIntrospect) {
        float lMax = -INFINITY;
        for (uint i = tid; i < p.codecVocabSize; i += 256u) {
            lMax = max(lMax, tgLogits[i]);
        }
        if (tid == 0u && p.eosTokenId >= p.codecVocabSize && p.eosTokenId < V) {
            lMax = max(lMax, tgLogits[p.eosTokenId]);
        }
        lMax = simd_max(lMax);
        if (lane == 0u) sgFloat[sgid] = lMax;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0u) {
            float m = sgFloat[0];
            for (uint i = 1; i < 8u; ++i) m = max(m, sgFloat[i]);
            sharedScalars[0] = m;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float maxL = sharedScalars[0];

        float lSumExp = 0.0f;
        for (uint i = tid; i < p.codecVocabSize; i += 256u) {
            lSumExp += exp(tgLogits[i] - maxL);
        }
        if (tid == 0u && p.eosTokenId >= p.codecVocabSize && p.eosTokenId < V) {
            lSumExp += exp(tgLogits[p.eosTokenId] - maxL);
        }
        lSumExp = simd_sum(lSumExp);
        if (lane == 0u) sgFloat[sgid] = lSumExp;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0u) {
            float z = 0.0f;
            for (uint i = 0; i < 8u; ++i) z += sgFloat[i];
            sharedScalars[1] = maxL + log(z);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float logZ = sharedScalars[1];

        float lEnt = 0.0f;
        for (uint i = tid; i < p.codecVocabSize; i += 256u) {
            float lp = tgLogits[i] - logZ;
            float pr = exp(lp);
            if (pr > 0.0f) lEnt -= pr * lp;
        }
        if (tid == 0u && p.eosTokenId >= p.codecVocabSize && p.eosTokenId < V) {
            float lp = tgLogits[p.eosTokenId] - logZ;
            float pr = exp(lp);
            if (pr > 0.0f) lEnt -= pr * lp;
        }
        lEnt = simd_sum(lEnt);
        if (lane == 0u) sgFloat[sgid] = lEnt;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0u) {
            float ent = 0.0f;
            for (uint i = 0; i < 8u; ++i) ent += sgFloat[i];
            outIntrospect[0] = ent;
            outIntrospect[1] = (p.eosTokenId < V) ? exp(tgLogits[p.eosTokenId] - logZ) : 0.0f;
        }
        // Barrier prevents Step 3 (other simdgroups mutating tgLogits[eosTokenId]) from racing tid == 0u read above.
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // Step 3: Suppress reserved tokens and apply repetition penalty.
    for (uint i = tid; i < V; i += 256u) {
        bool suppress = false;
        if (suppressAboveCodec && i >= p.codecVocabSize) {
            if (!allowsEOS || i != p.eosTokenId) {
                suppress = true;
            }
        }
        if (suppress) {
            tgLogits[i] = -INFINITY;
        } else if (p.repetitionPenalty != 1.0f && seenMask[i] != 0u) {
            float v = tgLogits[i];
            tgLogits[i] = (v < 0.0f) ? (v * p.repetitionPenalty) : (v / p.repetitionPenalty);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Step 4: Greedy argmax (temperature <= 0), lowest index wins on exact tie.
    if (p.temperature <= 0.0f) {
        float bestVal = -INFINITY;
        uint bestIdx = 0u;
        for (uint i = tid; i < V; i += 256u) {
            float v = tgLogits[i];
            if (v > bestVal || (v == bestVal && i < bestIdx)) {
                bestVal = v;
                bestIdx = i;
            }
        }
        // Reduce within threadgroup cleanly on thread 0 via 8 simdgroups -> 256 -> 1
        threadgroup float tVals[256];
        threadgroup uint tIdxs[256];
        tVals[tid] = bestVal;
        tIdxs[tid] = bestIdx;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint stride = 128u; stride > 0u; stride >>= 1) {
            if (tid < stride) {
                float rv = tVals[tid + stride];
                uint ri = tIdxs[tid + stride];
                if (rv > tVals[tid] || (rv == tVals[tid] && ri < tIdxs[tid])) {
                    tVals[tid] = rv;
                    tIdxs[tid] = ri;
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (tid == 0u) {
            int32_t chosen = isfinite(tVals[0]) ? int32_t(tIdxs[0]) : -1;
            outCodes[p.outCodeOffset] = chosen;
            if (updateSeenMask && chosen >= 0 && uint(chosen) < V) {
                seenMask[uint(chosen)] = 1u;
            }
        }
        return;
    }

    // Step 5: Stochastic sampling (temperature scaling -> topK -> topP -> minP -> EOS reinsert -> Philox categorical)
    if (p.temperature != 1.0f) {
        float invTemp = 1.0f / p.temperature;
        for (uint i = tid; i < V; i += 256u) {
            float v = tgLogits[i];
            if (isfinite(v)) tgLogits[i] = v * invTemp;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Compute exact global max logit for minP & numerical stability, and capture post-temperature EOS logit safely.
    float localMax = -INFINITY;
    for (uint i = tid; i < V; i += 256u) localMax = max(localMax, tgLogits[i]);
    localMax = simd_max(localMax);
    if (lane == 0u) sgFloat[sgid] = localMax;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float savedEosLogit = -INFINITY;
    if (tid == 0u) {
        float m = sgFloat[0];
        for (uint i = 1; i < 8u; ++i) m = max(m, sgFloat[i]);
        sharedScalars[0] = m;
        if (reinsertsEOS && allowsEOS && p.eosTokenId < V) {
            savedEosLogit = tgLogits[p.eosTokenId];
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float topLogit = sharedScalars[0];
    if (!isfinite(topLogit)) {
        if (tid == 0u) outCodes[p.outCodeOffset] = -1;
        return;
    }

    // 5a. Top-K filtering via exact 0-ULP binary search in order-preserving IEEE-754 uint32 bit space.
    if (p.topK > 0u && p.topK < V) {
        float localMin = INFINITY;
        for (uint i = tid; i < V; i += 256u) {
            float v = tgLogits[i];
            if (isfinite(v)) localMin = min(localMin, v);
        }
        localMin = simd_min(localMin);
        if (lane == 0u) sgFloat[sgid] = localMin;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0u) {
            float mn = sgFloat[0];
            for (uint i = 1; i < 8u; ++i) mn = min(mn, sgFloat[i]);
            sharedScalars[1] = mn;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint32_t lo = talker_float_to_ordered_u32(sharedScalars[1]);
        uint32_t hi = talker_float_to_ordered_u32(topLogit);

        for (int iter = 0; iter < 32; ++iter) {
            if (lo < hi) {
                uint32_t diff = hi - lo;
                uint32_t mid = lo + ((diff >> 1) + (diff & 1u));
                uint cnt = 0u;
                for (uint i = tid; i < V; i += 256u) {
                    float v = tgLogits[i];
                    if (isfinite(v) && talker_float_to_ordered_u32(v) >= mid) cnt += 1u;
                }
                cnt = simd_sum(cnt);
                if (lane == 0u) sgUint[sgid] = cnt;
                threadgroup_barrier(mem_flags::mem_threadgroup);
                if (tid == 0u) {
                    uint tot = 0u;
                    for (uint i = 0; i < 8u; ++i) tot += sgUint[i];
                    anyNonFiniteShared = tot;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                if (anyNonFiniteShared >= p.topK) {
                    lo = mid;
                } else {
                    hi = mid - 1u;
                }
            }
        }
        for (uint i = tid; i < V; i += 256u) {
            float v = tgLogits[i];
            if (isfinite(v) && talker_float_to_ordered_u32(v) < lo) tgLogits[i] = -INFINITY;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // 5b. Top-P (nucleus) filtering via exact binary search on softmax probability cutoff.
    if (p.topP > 0.0f && p.topP < 1.0f) {
        float lSum = 0.0f;
        for (uint i = tid; i < V; i += 256u) {
            float v = tgLogits[i];
            if (isfinite(v)) lSum += exp(v - topLogit);
        }
        lSum = simd_sum(lSum);
        if (lane == 0u) sgFloat[sgid] = lSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0u) {
            float z = 0.0f;
            for (uint i = 0; i < 8u; ++i) z += sgFloat[i];
            sharedScalars[1] = z;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float invZ = 1.0f / max(sharedScalars[1], 1e-30f);

        float lo = 0.0f;
        float hi = 1.0f;
        for (int iter = 0; iter < 24; ++iter) {
            float mid = 0.5f * (lo + hi);
            float mass = 0.0f;
            for (uint i = tid; i < V; i += 256u) {
                float v = tgLogits[i];
                if (isfinite(v)) {
                    float pr = exp(v - topLogit) * invZ;
                    if (pr >= mid) mass += pr;
                }
            }
            mass = simd_sum(mass);
            if (lane == 0u) sgFloat[sgid] = mass;
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (tid == 0u) {
                float tot = 0.0f;
                for (uint i = 0; i < 8u; ++i) tot += sgFloat[i];
                sharedScalars[1] = tot;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (sharedScalars[1] >= p.topP) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        // Keep tokens with prob >= lo (always preserves top-1 token since max prob >= lo).
        for (uint i = tid; i < V; i += 256u) {
            float v = tgLogits[i];
            if (isfinite(v)) {
                float pr = exp(v - topLogit) * invZ;
                if (pr < lo && v < topLogit) {
                    tgLogits[i] = -INFINITY;
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // 5c. Min-P filtering.
    if (p.minP > 0.0f) {
        float thresh = topLogit + log(p.minP);
        for (uint i = tid; i < V; i += 256u) {
            if (tgLogits[i] < thresh) tgLogits[i] = -INFINITY;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // 5d. Optional EOS re-insertion.
    if (tid == 0u && reinsertsEOS && allowsEOS && p.eosTokenId < V && isfinite(savedEosLogit)) {
        tgLogits[p.eosTokenId] = savedEosLogit;
        topLogit = max(topLogit, savedEosLogit);
        sharedScalars[0] = topLogit;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    topLogit = sharedScalars[0];

    // 5e. Final normalized softmax + Philox4x32-10 inverse-CDF categorical draw.
    float fSum = 0.0f;
    for (uint i = tid; i < V; i += 256u) {
        float v = tgLogits[i];
        float w = isfinite(v) ? exp(v - topLogit) : 0.0f;
        tgLogits[i] = w;
        fSum += w;
    }
    fSum = simd_sum(fSum);
    if (lane == 0u) sgFloat[sgid] = fSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0u) {
        float totalW = 0.0f;
        for (uint i = 0; i < 8u; ++i) totalW += sgFloat[i];
        if (!(totalW > 0.0f) || !isfinite(totalW)) {
            outCodes[p.outCodeOffset] = -1;
            return;
        }
        uint4 rnd = talker_philox4x32_10(
            uint4(p.stepCounter, p.codebookIndex, 0u, 0u),
            uint2(p.seedLo, p.seedHi)
        );
        // Strictly open-interval uniform in (0, 1) with exact 23-bit mantissa spacing.
        float u = (float(rnd.x >> 9) + 0.5f) * (1.0f / 8388608.0f);
        float target = u * totalW;
        float acc = 0.0f;
        int32_t chosen = -1;
        int32_t lastPositive = -1;
        for (uint i = 0; i < V; ++i) {
            float w = tgLogits[i];
            if (w > 0.0f) {
                lastPositive = int32_t(i);
                acc += w;
                if (acc >= target) {
                    chosen = int32_t(i);
                    break;
                }
            }
        }
        if (chosen < 0) chosen = lastPositive;
        outCodes[p.outCodeOffset] = chosen;
        if (updateSeenMask && chosen >= 0 && uint(chosen) < V) {
            seenMask[uint(chosen)] = 1u;
        }
    }
}
