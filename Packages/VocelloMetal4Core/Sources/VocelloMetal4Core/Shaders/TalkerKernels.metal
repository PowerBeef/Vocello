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

struct TalkerBatchQKNormRoPEKVParams {
    uint32_t batchSize;         // 1..4
    uint32_t seqPerRow;         // 1 or 2
    uint32_t numQHeads;
    uint32_t numKVHeads;
    uint32_t headDim;
    float ropeTheta;
    float rmsNormEps;
    uint32_t kvCapacity;        // slots per batch row
    uint32_t kvKeep;            // 0: linear; >0: pinned prefix
    uint32_t kvWindow;          // 0: linear; >0: rotating window
    uint32_t flags;             // bit 0: normIsBF16, bit 2: kvIsFP32
    uint32_t activeMask;        // bit b = 1 if slot b is active
    uint32_t posOffsets[4];     // per-slot absolute position offset
}; // 64 bytes exact

struct TalkerBatchSDPAParams {
    uint32_t batchSize;         // 1..4
    uint32_t seqPerRow;         // 1 or 2
    uint32_t numQHeads;
    uint32_t numKVHeads;
    uint32_t headDim;
    uint32_t kvCapacity;        // slots per batch row
    uint32_t kvKeep;
    uint32_t kvWindow;
    float scale;
    uint32_t kvIsFP32;
    uint32_t activeMask;
    uint32_t reserved;
    uint32_t posOffsets[4];
}; // 64 bytes exact

struct TalkerBatchEmbedDenseParams {
    uint32_t batchSize;         // 1..4
    uint32_t dim;
    uint32_t vocabSize;
    uint32_t codeGroupStride;   // numCodeGroups (16)
    uint32_t codeOffset;        // index within slot's codes (0 for Talker, passIdx for CP)
    uint32_t dstRowStride;      // 2 for CP pass 0, 1 for CP passes 1..14
    uint32_t dstRowBase;        // 1 for CP pass 0, 0 for CP passes 1..14
    uint32_t flags;             // bit 0: accumulate (+=), bit 1: weightIsF32
};

struct TalkerBatchSumCodecEmbedsParams {
    uint32_t batchSize;         // 1..4
    uint32_t dim;
    uint32_t numGroups;
    uint32_t talkerVocab;
    uint32_t cpVocab;
    uint32_t flags;             // bit 0: talkerIsF32, bit 1: cpIsF32
    uint32_t activeMask;
};

struct TalkerBatchSampleMeta {
    uint32_t batchSize;         // 1..4
    uint32_t activeMask;        // bit b = 1 if slot b is active
    uint32_t codeGroupStride;   // numCodeGroups
    uint32_t seenMaskStride;    // >= vocabSize (aligned)
};

struct TalkerCPFusedAttnParams {
    uint32_t seqLen;            // 1 or 2
    uint32_t numQHeads;
    uint32_t numKVHeads;
    uint32_t headDim;
    uint32_t posOffset;
    float ropeTheta;
    float rmsNormEps;
    float scale;
    uint32_t kvCapacity;
    uint32_t flags;             // bit 0: normIsBF16, bit 2: kvIsFP32
};

struct TalkerBatchCPFusedAttnParams {
    uint32_t batchSize;         // 1..4
    uint32_t seqPerRow;         // 1 or 2
    uint32_t numQHeads;
    uint32_t numKVHeads;
    uint32_t headDim;
    float ropeTheta;
    float rmsNormEps;
    float scale;
    uint32_t kvCapacity;
    uint32_t flags;             // bit 0: normIsBF16, bit 2: kvIsFP32
    uint32_t activeMask;        // bit b = 1 if slot b is active
    uint32_t reserved;
    uint32_t posOffsets[4];
}; // 64 bytes exact

struct TalkerCPSampleEmbedParams {
    uint32_t dim;               // hiddenSize
    uint32_t vocabSize;         // cpVocabSize
    uint32_t isF32;             // 1: F32 embed table, 0: BF16 embed table
    uint32_t reserved;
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
//     Uses 128-bit `packed_uint4` weight loads (safe on 8-byte safetensors offsets),
//     SWAR `uchar4` unpack, and threadgroup `xTile` + precomputed `xBlkSum`
//     (exact Build 37 K-order & pairwise reduction -> 0-ULP bit-identical).
// ---------------------------------------------------------------------------
inline void unpack_q4_word(uint32_t packed, thread float4& q0, thread float4& q1) {
    uchar4 b = as_type<uchar4>(packed);
    uchar4 lo = b & uchar4(0x0Fu);
    uchar4 hi = b >> 4u;
    q0 = float4(float(lo.x), float(hi.x), float(lo.y), float(hi.y));
    q1 = float4(float(lo.z), float(hi.z), float(lo.w), float(hi.w));
}

inline float4 unpack_q8_word(uint32_t packed) {
    return float4(as_type<uchar4>(packed));
}

// 1A. Ultra-Fast M=1..4 Decode GEMV: Q4, Q8, and Dense BF16/F32
//     Q4/Q8 GEMV compute 2 output rows per simdgroup (16 rows/TG) sharing x & xSum in registers
//     with 0 TG SRAM, 0 barriers, and 2x 128-bit packed_uint4 DRAM load ILP (0-ULP bit-exact).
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
    uint out0 = tgid.x * 16u + sgid * 2u;
    uint out1 = out0 + 1u;
    uint row = tgid.y;
    if (out0 >= p.outFeatures || row >= p.rows) return;
    bool has1 = (out1 < p.outFeatures);
    uint safe1 = has1 ? out1 : out0;

    uint inF = p.inFeatures;
    uint packedCols = inF >> 3;
    uint numGroups = inF / p.groupSize;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;

    device const float* xRow = x + uint64_t(row) * uint64_t(inF);
    device const packed_uint4* wRow0 = (device const packed_uint4*)(wPacked + uint64_t(out0) * uint64_t(packedCols));
    device const packed_uint4* wRow1 = (device const packed_uint4*)(wPacked + uint64_t(safe1) * uint64_t(packedCols));
    device const bfloat* sRow0 = scales + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* bRow0 = biases + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* sRow1 = scales + uint64_t(safe1) * uint64_t(numGroups);
    device const bfloat* bRow1 = biases + uint64_t(safe1) * uint64_t(numGroups);

    float sum0 = 0.0f;
    float sum1 = 0.0f;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float sc0 = float(sRow0[groupIdx]), bi0 = float(bRow0[groupIdx]);
        float sc1 = float(sRow1[groupIdx]), bi1 = float(bRow1[groupIdx]);
        uint4 wa = uint4(wRow0[blk]);
        uint4 wb = uint4(wRow1[blk]);
        uint32_t wA[4] = { wa.x, wa.y, wa.z, wa.w };
        uint32_t wB[4] = { wb.x, wb.y, wb.z, wb.w };
        uint baseCol = blk << 5;

        float qDot0 = 0.0f;
        float qDot1 = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            float4 x0 = *(device const float4*)(xRow + baseCol + u * 8u);
            float4 x1 = *(device const float4*)(xRow + baseCol + u * 8u + 4u);
            float4 xs = x0 + x1;
            xSum += (xs.x + xs.y) + (xs.z + xs.w);
            float4 q0, q1;
            unpack_q4_word(wA[u], q0, q1);
            qDot0 += dot(x0, q0) + dot(x1, q1);
            unpack_q4_word(wB[u], q0, q1);
            qDot1 += dot(x0, q0) + dot(x1, q1);
        }
        sum0 += qDot0 * sc0 + xSum * bi0;
        sum1 += qDot1 * sc1 + xSum * bi1;
    }
    sum0 = simd_sum(sum0);
    sum1 = simd_sum(sum1);
    if (lane == 0u) {
        sum0 += load_bias_val(addBias, out0, p.flags);
        if ((p.flags & 4u) != 0u) sum0 = talker_silu(sum0);
        uint64_t off0 = uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(out0);
        if ((p.flags & 8u) != 0u) sum0 += residual[off0];
        y[off0] = sum0;
        if (has1) {
            sum1 += load_bias_val(addBias, out1, p.flags);
            if ((p.flags & 4u) != 0u) sum1 = talker_silu(sum1);
            uint64_t off1 = off0 + 1u;
            if ((p.flags & 8u) != 0u) sum1 += residual[off1];
            y[off1] = sum1;
        }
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
    uint out0 = tgid.x * 16u + sgid * 2u;
    uint out1 = out0 + 1u;
    uint row = tgid.y;
    if (out0 >= p.outFeatures || row >= p.rows) return;
    bool has1 = (out1 < p.outFeatures);
    uint safe1 = has1 ? out1 : out0;

    uint inF = p.inFeatures;
    uint packedCols = inF >> 2;
    uint numGroups = inF / p.groupSize;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 2u : 1u;

    device const float* xRow = x + uint64_t(row) * uint64_t(inF);
    device const packed_uint4* wRow0 = (device const packed_uint4*)(wPacked + uint64_t(out0) * uint64_t(packedCols));
    device const packed_uint4* wRow1 = (device const packed_uint4*)(wPacked + uint64_t(safe1) * uint64_t(packedCols));
    device const bfloat* sRow0 = scales + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* bRow0 = biases + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* sRow1 = scales + uint64_t(safe1) * uint64_t(numGroups);
    device const bfloat* bRow1 = biases + uint64_t(safe1) * uint64_t(numGroups);

    float sum0 = 0.0f;
    float sum1 = 0.0f;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float sc0 = float(sRow0[groupIdx]), bi0 = float(bRow0[groupIdx]);
        float sc1 = float(sRow1[groupIdx]), bi1 = float(bRow1[groupIdx]);
        uint4 wa = uint4(wRow0[blk]);
        uint4 wb = uint4(wRow1[blk]);
        uint32_t wA[4] = { wa.x, wa.y, wa.z, wa.w };
        uint32_t wB[4] = { wb.x, wb.y, wb.z, wb.w };
        uint baseCol = blk << 4;

        float qDot0 = 0.0f;
        float qDot1 = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            float4 xv = *(device const float4*)(xRow + baseCol + u * 4u);
            xSum += (xv.x + xv.y) + (xv.z + xv.w);
            qDot0 += dot(xv, unpack_q8_word(wA[u]));
            qDot1 += dot(xv, unpack_q8_word(wB[u]));
        }
        sum0 += qDot0 * sc0 + xSum * bi0;
        sum1 += qDot1 * sc1 + xSum * bi1;
    }
    sum0 = simd_sum(sum0);
    sum1 = simd_sum(sum1);
    if (lane == 0u) {
        sum0 += load_bias_val(addBias, out0, p.flags);
        if ((p.flags & 4u) != 0u) sum0 = talker_silu(sum0);
        uint64_t off0 = uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(out0);
        if ((p.flags & 8u) != 0u) sum0 += residual[off0];
        y[off0] = sum0;
        if (has1) {
            sum1 += load_bias_val(addBias, out1, p.flags);
            if ((p.flags & 4u) != 0u) sum1 = talker_silu(sum1);
            uint64_t off1 = off0 + 1u;
            if ((p.flags & 8u) != 0u) sum1 += residual[off1];
            y[off1] = sum1;
        }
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

// Fused Q4 Gate + Up + SwiGLU GEMV for M=1..4 decode (0 TG SRAM, 0 barriers, 128-bit packed_uint4).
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

    uint inF = p.inFeatures;
    uint packedCols = inF >> 3;
    uint numGroups = inF / p.groupSize;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;

    device const float* xRow = x + uint64_t(row) * uint64_t(inF);
    uint64_t wOff = uint64_t(outIdx) * uint64_t(packedCols);
    uint64_t gOff = uint64_t(outIdx) * uint64_t(numGroups);

    device const packed_uint4* gwRow4 = (device const packed_uint4*)(gateW + wOff);
    device const bfloat* gsRow = gateS + gOff;
    device const bfloat* gbRow = gateB + gOff;
    device const packed_uint4* uwRow4 = (device const packed_uint4*)(upW + wOff);
    device const bfloat* usRow = upS + gOff;
    device const bfloat* ubRow = upB + gOff;

    float gSum = 0.0f;
    float uSum = 0.0f;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float gsc = float(gsRow[groupIdx]);
        float gbi = float(gbRow[groupIdx]);
        float usc = float(usRow[groupIdx]);
        float ubi = float(ubRow[groupIdx]);
        uint4 gw4 = uint4(gwRow4[blk]);
        uint4 uw4 = uint4(uwRow4[blk]);
        uint32_t gWords[4] = { gw4.x, gw4.y, gw4.z, gw4.w };
        uint32_t uWords[4] = { uw4.x, uw4.y, uw4.z, uw4.w };
        uint baseCol = blk << 5;

        float gDot = 0.0f;
        float uDot = 0.0f;
        float xSum = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            float4 x0 = *(device const float4*)(xRow + baseCol + u * 8u);
            float4 x1 = *(device const float4*)(xRow + baseCol + u * 8u + 4u);
            float4 xs = x0 + x1;
            xSum += (xs.x + xs.y) + (xs.z + xs.w);
            float4 q0, q1;
            unpack_q4_word(gWords[u], q0, q1);
            gDot += dot(x0, q0) + dot(x1, q1);
            unpack_q4_word(uWords[u], q0, q1);
            uDot += dot(x0, q0) + dot(x1, q1);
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

// Bank-conflict-free float4 swizzle indices for threadgroup xNorm4 (bijections inside each block):
// Q4: 8 float4/block -> XOR (blk & 7) distributes 8 consecutive blocks across all 8 float4 bank-groups.
// Q8: 4 float4/block -> XOR ((blk >> 1) & 3) distributes 8 consecutive blocks across all 8 float4 bank-groups.
inline uint swiz_q4(uint idx4) { return idx4 ^ ((idx4 >> 3) & 7u); }
inline uint swiz_q8(uint idx4) { return idx4 ^ ((idx4 >> 3) & 3u); }

// Fused RMSNorm + Q4/Q8 Q/K/V GEMV for M=1..4 decode (hiddenSize <= 2048).
// Low-register 1 output/sg (8 rows/TG) to preserve high GPU occupancy alongside 8.5 KB TG SRAM.
template<uint ColumnsPerSIMD>
kernel void talker_rmsnorm_qkv_gemv(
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
    const uint inF4 = inF >> 2;
    const uint totalOut = p.qOutFeatures + p.kOutFeatures + p.vOutFeatures;
    const bool isQ8 = (p.flags & 2u) != 0u;
    const bool normIsBF16 = (p.flags & 1u) != 0u;

    threadgroup float4 xNorm4[512];
    threadgroup float* xNorm = (threadgroup float*)xNorm4;
    threadgroup float xBlkSum[128];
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
    for (uint base4 = 0u; base4 < inF4; base4 += 256u) {
        uint idx4 = base4 + tid;
        float4 v = float4(0.0f);
        if (idx4 < inF4) {
            uint col = idx4 << 2;
            float4 raw = xNorm4[idx4];
            float4 wv;
            if (normIsBF16) {
                device const bfloat* nw = (device const bfloat*)normW;
                wv = float4(float(nw[col]), float(nw[col + 1u]), float(nw[col + 2u]), float(nw[col + 3u]));
            } else {
                device const float* nw = (device const float*)normW;
                wv = float4(*(device const packed_float4*)(nw + col));
            }
            v = raw * invRms * wv;
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);
        if (idx4 < inF4) {
            xNorm4[isQ8 ? swiz_q8(idx4) : swiz_q4(idx4)] = v;
        }
        if (isQ8) {
            float su = (v.x + v.y) + (v.z + v.w);
            float s1 = simd_shuffle_down(su, 1u);
            float s2 = simd_shuffle_down(su, 2u);
            float s3 = simd_shuffle_down(su, 3u);
            if ((lane & 3u) == 0u && idx4 < inF4) {
                xBlkSum[idx4 >> 2] = (((0.0f + su) + s1) + s2) + s3;
            }
        } else {
            float4 x1 = simd_shuffle_xor(v, 1u);
            float4 xs = v + x1;
            float su = (xs.x + xs.y) + (xs.z + xs.w);
            float s1 = simd_shuffle_down(su, 2u);
            float s2 = simd_shuffle_down(su, 4u);
            float s3 = simd_shuffle_down(su, 6u);
            if ((lane & 7u) == 0u && idx4 < inF4) {
                xBlkSum[idx4 >> 3] = (((0.0f + su) + s1) + s2) + s3;
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Reuse the same normalized row. Each column retains its own complete
    // dot product and SIMD reduction, including the last partial group.
    #pragma unroll
    for (uint i = 0; i < ColumnsPerSIMD; ++i) {
        const uint gOutIdx = (tgid.x * ColumnsPerSIMD + i) * 8u + sgid;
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

        if (isQ8) {
            uint packedCols = inF >> 2;
            device const packed_uint4* wRow4 = (device const packed_uint4*)(wPtr + uint64_t(localIdx) * uint64_t(packedCols));
            uint blocks = packedCols >> 2;
            uint blockShift = (p.groupSize == 64u) ? 2u : 1u;
            for (uint blk = lane; blk < blocks; blk += 32u) {
                uint groupIdx = blk >> blockShift;
                float sc = float(sRow[groupIdx]);
                float bi = float(bRow[groupIdx]);
                uint4 w4 = uint4(wRow4[blk]);
                uint base4 = blk << 2;
                uint sw = (blk >> 1) & 3u;
                float qDot = 0.0f;
                qDot += dot(xNorm4[base4 | (0u ^ sw)], unpack_q8_word(w4.x));
                qDot += dot(xNorm4[base4 | (1u ^ sw)], unpack_q8_word(w4.y));
                qDot += dot(xNorm4[base4 | (2u ^ sw)], unpack_q8_word(w4.z));
                qDot += dot(xNorm4[base4 | (3u ^ sw)], unpack_q8_word(w4.w));
                sum += qDot * sc + xBlkSum[blk] * bi;
            }
        } else {
            uint packedCols = inF >> 3;
            device const packed_uint4* wRow4 = (device const packed_uint4*)(wPtr + uint64_t(localIdx) * uint64_t(packedCols));
            uint blocks = packedCols >> 2;
            uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
            for (uint blk = lane; blk < blocks; blk += 32u) {
                uint groupIdx = blk >> blockShift;
                float sc = float(sRow[groupIdx]);
                float bi = float(bRow[groupIdx]);
                uint4 w4 = uint4(wRow4[blk]);
                uint base4 = blk << 3;
                uint sw = blk & 7u;
                float qDot = 0.0f;
                float4 q0, q1;
                unpack_q4_word(w4.x, q0, q1);
                qDot += dot(xNorm4[base4 | (0u ^ sw)], q0) + dot(xNorm4[base4 | (1u ^ sw)], q1);
                unpack_q4_word(w4.y, q0, q1);
                qDot += dot(xNorm4[base4 | (2u ^ sw)], q0) + dot(xNorm4[base4 | (3u ^ sw)], q1);
                unpack_q4_word(w4.z, q0, q1);
                qDot += dot(xNorm4[base4 | (4u ^ sw)], q0) + dot(xNorm4[base4 | (5u ^ sw)], q1);
                unpack_q4_word(w4.w, q0, q1);
                qDot += dot(xNorm4[base4 | (6u ^ sw)], q0) + dot(xNorm4[base4 | (7u ^ sw)], q1);
                sum += qDot * sc + xBlkSum[blk] * bi;
            }
        }
        sum = simd_sum(sum);
        if (lane == 0u) {
            dstPtr[uint64_t(row) * uint64_t(dstStride) + uint64_t(localIdx)] = sum;
        }
    }
}

template [[host_name("vocello_talker_rmsnorm_qkv_gemv_f32")]]
kernel void talker_rmsnorm_qkv_gemv<1>(
    device const float*, device const void*, device const uint32_t*, device const bfloat*,
    device const bfloat*, device const uint32_t*, device const bfloat*, device const bfloat*,
    device const uint32_t*, device const bfloat*, device const bfloat*, device float*,
    device float*, device float*, constant TalkerFusedQKVParams&, uint2, uint, uint, uint
);

template [[host_name("vocello_talker_rmsnorm_qkv_gemv_f32_two")]]
kernel void talker_rmsnorm_qkv_gemv<2>(
    device const float*, device const void*, device const uint32_t*, device const bfloat*,
    device const bfloat*, device const uint32_t*, device const bfloat*, device const bfloat*,
    device const uint32_t*, device const bfloat*, device const bfloat*, device float*,
    device float*, device float*, constant TalkerFusedQKVParams&, uint2, uint, uint, uint
);

// Weight-sharing R=2 Fused RMSNorm + Q/K/V GEMV for CodePredictor Pass 0 (sLen == 2, inFeatures <= 1024).
kernel void vocello_talker_rmsnorm_qkv_gemv_r2_f32(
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
    uint rowBase = tgid.y * 2u;
    if (rowBase >= p.rows) return;
    const uint inF = p.inFeatures;
    const uint inF4 = inF >> 2;
    const uint totalOut = p.qOutFeatures + p.kOutFeatures + p.vOutFeatures;
    const uint gOutIdx = tgid.x * 8u + sgid;
    const bool isQ8 = (p.flags & 2u) != 0u;
    const bool normIsBF16 = (p.flags & 1u) != 0u;
    const bool hasRow1 = (rowBase + 1u) < p.rows;

    threadgroup float4 xNorm4[2][256];
    threadgroup float* xNorm0 = (threadgroup float*)xNorm4[0];
    threadgroup float* xNorm1 = (threadgroup float*)xNorm4[1];
    threadgroup float xBlkSum[2][64];
    threadgroup float partial[16];

    device const float* xR0 = x + uint64_t(rowBase) * uint64_t(inF);
    device const float* xR1 = hasRow1 ? (x + uint64_t(rowBase + 1u) * uint64_t(inF)) : xR0;
    float sumSq0 = 0.0f;
    float sumSq1 = 0.0f;
    for (uint i = tid; i < inF; i += 256u) {
        float v0 = xR0[i];
        xNorm0[i] = v0;
        sumSq0 += v0 * v0;
        float v1 = xR1[i];
        xNorm1[i] = v1;
        sumSq1 += v1 * v1;
    }
    sumSq0 = simd_sum(sumSq0);
    sumSq1 = simd_sum(sumSq1);
    if (lane == 0u) {
        partial[sgid] = sumSq0;
        partial[8u + sgid] = sumSq1;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float tot0 = (partial[0] + partial[1]) + (partial[2] + partial[3])
               + (partial[4] + partial[5]) + (partial[6] + partial[7]);
    float tot1 = (partial[8] + partial[9]) + (partial[10] + partial[11])
               + (partial[12] + partial[13]) + (partial[14] + partial[15]);
    float invRms0 = rsqrt(tot0 / float(inF) + p.rmsNormEps);
    float invRms1 = rsqrt(tot1 / float(inF) + p.rmsNormEps);

    float4 v0 = float4(0.0f);
    float4 v1 = float4(0.0f);
    if (tid < inF4) {
        uint col = tid << 2;
        float4 wv;
        if (normIsBF16) {
            device const bfloat* nw = (device const bfloat*)normW;
            wv = float4(float(nw[col]), float(nw[col + 1u]), float(nw[col + 2u]), float(nw[col + 3u]));
        } else {
            device const float* nw = (device const float*)normW;
            wv = float4(*(device const packed_float4*)(nw + col));
        }
        v0 = xNorm4[0][tid] * invRms0 * wv;
        v1 = xNorm4[1][tid] * invRms1 * wv;
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    if (tid < inF4) {
        uint swIdx = isQ8 ? swiz_q8(tid) : swiz_q4(tid);
        xNorm4[0][swIdx] = v0;
        xNorm4[1][swIdx] = v1;
    }
    if (isQ8) {
        float su0 = (v0.x + v0.y) + (v0.z + v0.w);
        float s0_1 = simd_shuffle_down(su0, 1u), s0_2 = simd_shuffle_down(su0, 2u), s0_3 = simd_shuffle_down(su0, 3u);
        float su1 = (v1.x + v1.y) + (v1.z + v1.w);
        float s1_1 = simd_shuffle_down(su1, 1u), s1_2 = simd_shuffle_down(su1, 2u), s1_3 = simd_shuffle_down(su1, 3u);
        if ((lane & 3u) == 0u && tid < inF4) {
            xBlkSum[0][tid >> 2] = (((0.0f + su0) + s0_1) + s0_2) + s0_3;
            xBlkSum[1][tid >> 2] = (((0.0f + su1) + s1_1) + s1_2) + s1_3;
        }
    } else {
        float4 xs0 = v0 + simd_shuffle_xor(v0, 1u);
        float su0 = (xs0.x + xs0.y) + (xs0.z + xs0.w);
        float s0_1 = simd_shuffle_down(su0, 2u), s0_2 = simd_shuffle_down(su0, 4u), s0_3 = simd_shuffle_down(su0, 6u);
        float4 xs1 = v1 + simd_shuffle_xor(v1, 1u);
        float su1 = (xs1.x + xs1.y) + (xs1.z + xs1.w);
        float s1_1 = simd_shuffle_down(su1, 2u), s1_2 = simd_shuffle_down(su1, 4u), s1_3 = simd_shuffle_down(su1, 6u);
        if ((lane & 7u) == 0u && tid < inF4) {
            xBlkSum[0][tid >> 3] = (((0.0f + su0) + s0_1) + s0_2) + s0_3;
            xBlkSum[1][tid >> 3] = (((0.0f + su1) + s1_1) + s1_2) + s1_3;
        }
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
    float sum0 = 0.0f;
    float sum1 = 0.0f;

    if (isQ8) {
        uint packedCols = inF >> 2;
        device const packed_uint4* wRow4 = (device const packed_uint4*)(wPtr + uint64_t(localIdx) * uint64_t(packedCols));
        uint blocks = packedCols >> 2;
        uint blockShift = (p.groupSize == 64u) ? 2u : 1u;
        for (uint blk = lane; blk < blocks; blk += 32u) {
            uint groupIdx = blk >> blockShift;
            float sc = float(sRow[groupIdx]);
            float bi = float(bRow[groupIdx]);
            uint4 w4 = uint4(wRow4[blk]);
            uint base4 = blk << 2;
            uint sw = (blk >> 1) & 3u;
            float qDot0 = 0.0f, qDot1 = 0.0f;
            float4 qv;
            uint i0 = base4 | (0u ^ sw); qv = unpack_q8_word(w4.x); qDot0 += dot(xNorm4[0][i0], qv); qDot1 += dot(xNorm4[1][i0], qv);
            uint i1 = base4 | (1u ^ sw); qv = unpack_q8_word(w4.y); qDot0 += dot(xNorm4[0][i1], qv); qDot1 += dot(xNorm4[1][i1], qv);
            uint i2 = base4 | (2u ^ sw); qv = unpack_q8_word(w4.z); qDot0 += dot(xNorm4[0][i2], qv); qDot1 += dot(xNorm4[1][i2], qv);
            uint i3 = base4 | (3u ^ sw); qv = unpack_q8_word(w4.w); qDot0 += dot(xNorm4[0][i3], qv); qDot1 += dot(xNorm4[1][i3], qv);
            sum0 += qDot0 * sc + xBlkSum[0][blk] * bi;
            sum1 += qDot1 * sc + xBlkSum[1][blk] * bi;
        }
    } else {
        uint packedCols = inF >> 3;
        device const packed_uint4* wRow4 = (device const packed_uint4*)(wPtr + uint64_t(localIdx) * uint64_t(packedCols));
        uint blocks = packedCols >> 2;
        uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
        for (uint blk = lane; blk < blocks; blk += 32u) {
            uint groupIdx = blk >> blockShift;
            float sc = float(sRow[groupIdx]);
            float bi = float(bRow[groupIdx]);
            uint4 w4 = uint4(wRow4[blk]);
            uint base4 = blk << 3;
            uint sw = blk & 7u;
            float qDot0 = 0.0f, qDot1 = 0.0f;
            float4 q0, q1;
            uint j0, j1;
            unpack_q4_word(w4.x, q0, q1); j0 = base4 | (0u ^ sw); j1 = base4 | (1u ^ sw);
            qDot0 += dot(xNorm4[0][j0], q0) + dot(xNorm4[0][j1], q1);
            qDot1 += dot(xNorm4[1][j0], q0) + dot(xNorm4[1][j1], q1);
            unpack_q4_word(w4.y, q0, q1); j0 = base4 | (2u ^ sw); j1 = base4 | (3u ^ sw);
            qDot0 += dot(xNorm4[0][j0], q0) + dot(xNorm4[0][j1], q1);
            qDot1 += dot(xNorm4[1][j0], q0) + dot(xNorm4[1][j1], q1);
            unpack_q4_word(w4.z, q0, q1); j0 = base4 | (4u ^ sw); j1 = base4 | (5u ^ sw);
            qDot0 += dot(xNorm4[0][j0], q0) + dot(xNorm4[0][j1], q1);
            qDot1 += dot(xNorm4[1][j0], q0) + dot(xNorm4[1][j1], q1);
            unpack_q4_word(w4.w, q0, q1); j0 = base4 | (6u ^ sw); j1 = base4 | (7u ^ sw);
            qDot0 += dot(xNorm4[0][j0], q0) + dot(xNorm4[0][j1], q1);
            qDot1 += dot(xNorm4[1][j0], q0) + dot(xNorm4[1][j1], q1);
            sum0 += qDot0 * sc + xBlkSum[0][blk] * bi;
            sum1 += qDot1 * sc + xBlkSum[1][blk] * bi;
        }
    }
    sum0 = simd_sum(sum0);
    sum1 = simd_sum(sum1);
    if (lane == 0u) {
        dstPtr[uint64_t(rowBase) * uint64_t(dstStride) + uint64_t(localIdx)] = sum0;
        if (hasRow1) {
            dstPtr[uint64_t(rowBase + 1u) * uint64_t(dstStride) + uint64_t(localIdx)] = sum1;
        }
    }
}

// Fused RMSNorm + Q4 Gate + Up + SwiGLU GEMV for M=1..4 decode (hiddenSize <= 2048).
template<uint ColumnsPerSIMD>
kernel void talker_rmsnorm_q4_gate_up_swiglu_gemv(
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
    const uint inF4 = inF >> 2;

    threadgroup float4 xNorm4[512];
    threadgroup float* xNorm = (threadgroup float*)xNorm4;
    threadgroup float xBlkSum[64];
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
    for (uint base4 = 0u; base4 < inF4; base4 += 256u) {
        uint idx4 = base4 + tid;
        float4 v = float4(0.0f);
        if (idx4 < inF4) {
            uint col = idx4 << 2;
            float4 raw = xNorm4[idx4];
            float4 wv;
            if (p.normIsBF16 != 0u) {
                device const bfloat* nw = (device const bfloat*)normW;
                wv = float4(float(nw[col]), float(nw[col + 1u]), float(nw[col + 2u]), float(nw[col + 3u]));
            } else {
                device const float* nw = (device const float*)normW;
                wv = float4(*(device const packed_float4*)(nw + col));
            }
            v = raw * invRms * wv;
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);
        if (idx4 < inF4) {
            xNorm4[swiz_q4(idx4)] = v;
        }
        float4 x1 = simd_shuffle_xor(v, 1u);
        float4 xs = v + x1;
        float su = (xs.x + xs.y) + (xs.z + xs.w);
        float s1 = simd_shuffle_down(su, 2u), s2 = simd_shuffle_down(su, 4u), s3 = simd_shuffle_down(su, 6u);
        if ((lane & 7u) == 0u && idx4 < inF4) {
            xBlkSum[idx4 >> 3] = (((0.0f + su) + s1) + s2) + s3;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Reuse the same normalized row. Each column retains its own complete
    // dot product and SIMD reduction, including the last partial group.
    #pragma unroll
    for (uint i = 0; i < ColumnsPerSIMD; ++i) {
        const uint outIdx = (tgid.x * ColumnsPerSIMD + i) * 8u + sgid;
        if (outIdx >= p.outFeatures) return;

        uint packedCols = inF >> 3;
        uint numGroups = inF / p.groupSize;
        uint64_t wOff = uint64_t(outIdx) * uint64_t(packedCols);
        uint64_t gOff = uint64_t(outIdx) * uint64_t(numGroups);

        device const packed_uint4* gwRow4 = (device const packed_uint4*)(gateW + wOff);
        device const bfloat* gsRow = gateS + gOff;
        device const bfloat* gbRow = gateB + gOff;
        device const packed_uint4* uwRow4 = (device const packed_uint4*)(upW + wOff);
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
            uint4 gw4 = uint4(gwRow4[blk]);
            uint4 uw4 = uint4(uwRow4[blk]);
            uint base4 = blk << 3;
            uint sw = blk & 7u;

            float gDot = 0.0f;
            float uDot = 0.0f;
            float4 x0, x1r, q0, q1;

            x0 = xNorm4[base4 | (0u ^ sw)]; x1r = xNorm4[base4 | (1u ^ sw)];
            unpack_q4_word(gw4.x, q0, q1); gDot += dot(x0, q0) + dot(x1r, q1);
            unpack_q4_word(uw4.x, q0, q1); uDot += dot(x0, q0) + dot(x1r, q1);

            x0 = xNorm4[base4 | (2u ^ sw)]; x1r = xNorm4[base4 | (3u ^ sw)];
            unpack_q4_word(gw4.y, q0, q1); gDot += dot(x0, q0) + dot(x1r, q1);
            unpack_q4_word(uw4.y, q0, q1); uDot += dot(x0, q0) + dot(x1r, q1);

            x0 = xNorm4[base4 | (4u ^ sw)]; x1r = xNorm4[base4 | (5u ^ sw)];
            unpack_q4_word(gw4.z, q0, q1); gDot += dot(x0, q0) + dot(x1r, q1);
            unpack_q4_word(uw4.z, q0, q1); uDot += dot(x0, q0) + dot(x1r, q1);

            x0 = xNorm4[base4 | (6u ^ sw)]; x1r = xNorm4[base4 | (7u ^ sw)];
            unpack_q4_word(gw4.w, q0, q1); gDot += dot(x0, q0) + dot(x1r, q1);
            unpack_q4_word(uw4.w, q0, q1); uDot += dot(x0, q0) + dot(x1r, q1);

            float xsBlk = xBlkSum[blk];
            gSum += gDot * gsc + xsBlk * gbi;
            uSum += uDot * usc + xsBlk * ubi;
        }
        gSum = simd_sum(gSum);
        uSum = simd_sum(uSum);
        if (lane == 0u) {
            y[uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = talker_silu(gSum) * uSum;
        }
    }
}

template [[host_name("vocello_talker_rmsnorm_q4_gate_up_swiglu_gemv_f32")]]
kernel void talker_rmsnorm_q4_gate_up_swiglu_gemv<1>(
    device const float*, device const void*, device const uint32_t*, device const bfloat*,
    device const bfloat*, device const uint32_t*, device const bfloat*, device const bfloat*,
    device float*, constant TalkerFusedGateUpParams&, uint2, uint, uint, uint
);

template [[host_name("vocello_talker_rmsnorm_q4_gate_up_swiglu_gemv_f32_two")]]
kernel void talker_rmsnorm_q4_gate_up_swiglu_gemv<2>(
    device const float*, device const void*, device const uint32_t*, device const bfloat*,
    device const bfloat*, device const uint32_t*, device const bfloat*, device const bfloat*,
    device float*, constant TalkerFusedGateUpParams&, uint2, uint, uint, uint
);

// Weight-sharing R=2 Fused RMSNorm + Q4 Gate + Up + SwiGLU GEMV for CodePredictor Pass 0 (sLen == 2, inFeatures <= 1024).
kernel void vocello_talker_rmsnorm_q4_gate_up_swiglu_gemv_r2_f32(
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
    uint rowBase = tgid.y * 2u;
    if (rowBase >= p.rows) return;
    const uint inF = p.inFeatures;
    const uint inF4 = inF >> 2;
    const uint outIdx = tgid.x * 8u + sgid;
    const bool hasRow1 = (rowBase + 1u) < p.rows;

    threadgroup float4 xNorm4[2][256];
    threadgroup float* xNorm0 = (threadgroup float*)xNorm4[0];
    threadgroup float* xNorm1 = (threadgroup float*)xNorm4[1];
    threadgroup float xBlkSum[2][32];
    threadgroup float partial[16];

    device const float* xR0 = x + uint64_t(rowBase) * uint64_t(inF);
    device const float* xR1 = hasRow1 ? (x + uint64_t(rowBase + 1u) * uint64_t(inF)) : xR0;
    float sumSq0 = 0.0f;
    float sumSq1 = 0.0f;
    for (uint i = tid; i < inF; i += 256u) {
        float v0 = xR0[i];
        xNorm0[i] = v0;
        sumSq0 += v0 * v0;
        float v1 = xR1[i];
        xNorm1[i] = v1;
        sumSq1 += v1 * v1;
    }
    sumSq0 = simd_sum(sumSq0);
    sumSq1 = simd_sum(sumSq1);
    if (lane == 0u) {
        partial[sgid] = sumSq0;
        partial[8u + sgid] = sumSq1;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float tot0 = (partial[0] + partial[1]) + (partial[2] + partial[3])
               + (partial[4] + partial[5]) + (partial[6] + partial[7]);
    float tot1 = (partial[8] + partial[9]) + (partial[10] + partial[11])
               + (partial[12] + partial[13]) + (partial[14] + partial[15]);
    float invRms0 = rsqrt(tot0 / float(inF) + p.rmsNormEps);
    float invRms1 = rsqrt(tot1 / float(inF) + p.rmsNormEps);

    float4 v0 = float4(0.0f);
    float4 v1 = float4(0.0f);
    if (tid < inF4) {
        uint col = tid << 2;
        float4 wv;
        if (p.normIsBF16 != 0u) {
            device const bfloat* nw = (device const bfloat*)normW;
            wv = float4(float(nw[col]), float(nw[col + 1u]), float(nw[col + 2u]), float(nw[col + 3u]));
        } else {
            device const float* nw = (device const float*)normW;
            wv = float4(*(device const packed_float4*)(nw + col));
        }
        v0 = xNorm4[0][tid] * invRms0 * wv;
        v1 = xNorm4[1][tid] * invRms1 * wv;
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    if (tid < inF4) {
        uint swIdx = swiz_q4(tid);
        xNorm4[0][swIdx] = v0;
        xNorm4[1][swIdx] = v1;
    }
    float4 xs0 = v0 + simd_shuffle_xor(v0, 1u);
    float su0 = (xs0.x + xs0.y) + (xs0.z + xs0.w);
    float s0_1 = simd_shuffle_down(su0, 2u), s0_2 = simd_shuffle_down(su0, 4u), s0_3 = simd_shuffle_down(su0, 6u);
    float4 xs1 = v1 + simd_shuffle_xor(v1, 1u);
    float su1 = (xs1.x + xs1.y) + (xs1.z + xs1.w);
    float s1_1 = simd_shuffle_down(su1, 2u), s1_2 = simd_shuffle_down(su1, 4u), s1_3 = simd_shuffle_down(su1, 6u);
    if ((lane & 7u) == 0u && tid < inF4) {
        xBlkSum[0][tid >> 3] = (((0.0f + su0) + s0_1) + s0_2) + s0_3;
        xBlkSum[1][tid >> 3] = (((0.0f + su1) + s1_1) + s1_2) + s1_3;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (outIdx >= p.outFeatures) return;

    uint packedCols = inF >> 3;
    uint numGroups = inF / p.groupSize;
    uint64_t wOff = uint64_t(outIdx) * uint64_t(packedCols);
    uint64_t gOff = uint64_t(outIdx) * uint64_t(numGroups);

    device const packed_uint4* gwRow4 = (device const packed_uint4*)(gateW + wOff);
    device const bfloat* gsRow = gateS + gOff;
    device const bfloat* gbRow = gateB + gOff;
    device const packed_uint4* uwRow4 = (device const packed_uint4*)(upW + wOff);
    device const bfloat* usRow = upS + gOff;
    device const bfloat* ubRow = upB + gOff;

    float gSum0 = 0.0f, uSum0 = 0.0f;
    float gSum1 = 0.0f, uSum1 = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float gsc = float(gsRow[groupIdx]);
        float gbi = float(gbRow[groupIdx]);
        float usc = float(usRow[groupIdx]);
        float ubi = float(ubRow[groupIdx]);
        uint4 gw4 = uint4(gwRow4[blk]);
        uint4 uw4 = uint4(uwRow4[blk]);
        uint base4 = blk << 3;
        uint sw = blk & 7u;

        float gDot0 = 0.0f, uDot0 = 0.0f;
        float gDot1 = 0.0f, uDot1 = 0.0f;
        float4 gq0, gq1, uq0, uq1, x0, x1r;
        uint j0, j1;

        unpack_q4_word(gw4.x, gq0, gq1); unpack_q4_word(uw4.x, uq0, uq1);
        j0 = base4 | (0u ^ sw); j1 = base4 | (1u ^ sw);
        x0 = xNorm4[0][j0]; x1r = xNorm4[0][j1];
        gDot0 += dot(x0, gq0) + dot(x1r, gq1); uDot0 += dot(x0, uq0) + dot(x1r, uq1);
        x0 = xNorm4[1][j0]; x1r = xNorm4[1][j1];
        gDot1 += dot(x0, gq0) + dot(x1r, gq1); uDot1 += dot(x0, uq0) + dot(x1r, uq1);

        unpack_q4_word(gw4.y, gq0, gq1); unpack_q4_word(uw4.y, uq0, uq1);
        j0 = base4 | (2u ^ sw); j1 = base4 | (3u ^ sw);
        x0 = xNorm4[0][j0]; x1r = xNorm4[0][j1];
        gDot0 += dot(x0, gq0) + dot(x1r, gq1); uDot0 += dot(x0, uq0) + dot(x1r, uq1);
        x0 = xNorm4[1][j0]; x1r = xNorm4[1][j1];
        gDot1 += dot(x0, gq0) + dot(x1r, gq1); uDot1 += dot(x0, uq0) + dot(x1r, uq1);

        unpack_q4_word(gw4.z, gq0, gq1); unpack_q4_word(uw4.z, uq0, uq1);
        j0 = base4 | (4u ^ sw); j1 = base4 | (5u ^ sw);
        x0 = xNorm4[0][j0]; x1r = xNorm4[0][j1];
        gDot0 += dot(x0, gq0) + dot(x1r, gq1); uDot0 += dot(x0, uq0) + dot(x1r, uq1);
        x0 = xNorm4[1][j0]; x1r = xNorm4[1][j1];
        gDot1 += dot(x0, gq0) + dot(x1r, gq1); uDot1 += dot(x0, uq0) + dot(x1r, uq1);

        unpack_q4_word(gw4.w, gq0, gq1); unpack_q4_word(uw4.w, uq0, uq1);
        j0 = base4 | (6u ^ sw); j1 = base4 | (7u ^ sw);
        x0 = xNorm4[0][j0]; x1r = xNorm4[0][j1];
        gDot0 += dot(x0, gq0) + dot(x1r, gq1); uDot0 += dot(x0, uq0) + dot(x1r, uq1);
        x0 = xNorm4[1][j0]; x1r = xNorm4[1][j1];
        gDot1 += dot(x0, gq0) + dot(x1r, gq1); uDot1 += dot(x0, uq0) + dot(x1r, uq1);

        float xsBlk0 = xBlkSum[0][blk];
        float xsBlk1 = xBlkSum[1][blk];
        gSum0 += gDot0 * gsc + xsBlk0 * gbi;
        uSum0 += uDot0 * usc + xsBlk0 * ubi;
        gSum1 += gDot1 * gsc + xsBlk1 * gbi;
        uSum1 += uDot1 * usc + xsBlk1 * ubi;
    }
    gSum0 = simd_sum(gSum0); uSum0 = simd_sum(uSum0);
    gSum1 = simd_sum(gSum1); uSum1 = simd_sum(uSum1);
    if (lane == 0u) {
        y[uint64_t(rowBase) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = talker_silu(gSum0) * uSum0;
        if (hasRow1) {
            y[uint64_t(rowBase + 1u) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = talker_silu(gSum1) * uSum1;
        }
    }
}

// Fused RMSNorm + Q4 single-row/multi-row GEMV for M=1..4 decode (inFeatures <= 2048, no additive bias).
template<uint ColumnsPerSIMD>
kernel void talker_rmsnorm_q4_gemv(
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
    const uint inF4 = inF >> 2;

    threadgroup float4 xNorm4[512];
    threadgroup float* xNorm = (threadgroup float*)xNorm4;
    threadgroup float xBlkSum[64];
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
    for (uint base4 = 0u; base4 < inF4; base4 += 256u) {
        uint idx4 = base4 + tid;
        float4 v = float4(0.0f);
        if (idx4 < inF4) {
            uint col = idx4 << 2;
            float4 raw = xNorm4[idx4];
            float4 wv;
            if (p.normIsBF16 != 0u) {
                device const bfloat* nw = (device const bfloat*)normW;
                wv = float4(float(nw[col]), float(nw[col + 1u]), float(nw[col + 2u]), float(nw[col + 3u]));
            } else {
                device const float* nw = (device const float*)normW;
                wv = float4(*(device const packed_float4*)(nw + col));
            }
            v = raw * invRms * wv;
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);
        if (idx4 < inF4) {
            xNorm4[swiz_q4(idx4)] = v;
        }
        float4 x1 = simd_shuffle_xor(v, 1u);
        float4 xs = v + x1;
        float su = (xs.x + xs.y) + (xs.z + xs.w);
        float s1 = simd_shuffle_down(su, 2u), s2 = simd_shuffle_down(su, 4u), s3 = simd_shuffle_down(su, 6u);
        if ((lane & 7u) == 0u && idx4 < inF4) {
            xBlkSum[idx4 >> 3] = (((0.0f + su) + s1) + s2) + s3;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Reuse the same normalized row. Each column retains its own complete
    // dot product and SIMD reduction, including the last partial group.
    #pragma unroll
    for (uint i = 0; i < ColumnsPerSIMD; ++i) {
        const uint outIdx = (tgid.x * ColumnsPerSIMD + i) * 8u + sgid;
        if (outIdx >= p.outFeatures) return;

        uint packedCols = inF >> 3;
        uint numGroups = inF / p.groupSize;
        device const packed_uint4* wRow4 = (device const packed_uint4*)(wPacked + uint64_t(outIdx) * uint64_t(packedCols));
        device const bfloat* sRow = scales + uint64_t(outIdx) * uint64_t(numGroups);
        device const bfloat* bRow = biases + uint64_t(outIdx) * uint64_t(numGroups);

        float sum = 0.0f;
        uint blocks = packedCols >> 2;
        uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
        for (uint blk = lane; blk < blocks; blk += 32u) {
            uint groupIdx = blk >> blockShift;
            float sc = float(sRow[groupIdx]);
            float bi = float(bRow[groupIdx]);
            uint4 w4 = uint4(wRow4[blk]);
            uint base4 = blk << 3;
            uint sw = blk & 7u;
            float qDot = 0.0f;
            float4 q0, q1;
            unpack_q4_word(w4.x, q0, q1);
            qDot += dot(xNorm4[base4 | (0u ^ sw)], q0) + dot(xNorm4[base4 | (1u ^ sw)], q1);
            unpack_q4_word(w4.y, q0, q1);
            qDot += dot(xNorm4[base4 | (2u ^ sw)], q0) + dot(xNorm4[base4 | (3u ^ sw)], q1);
            unpack_q4_word(w4.z, q0, q1);
            qDot += dot(xNorm4[base4 | (4u ^ sw)], q0) + dot(xNorm4[base4 | (5u ^ sw)], q1);
            unpack_q4_word(w4.w, q0, q1);
            qDot += dot(xNorm4[base4 | (6u ^ sw)], q0) + dot(xNorm4[base4 | (7u ^ sw)], q1);
            sum += qDot * sc + xBlkSum[blk] * bi;
        }
        sum = simd_sum(sum);
        if (lane == 0u) {
            y[uint64_t(row) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = sum;
        }
    }
}

template [[host_name("vocello_talker_rmsnorm_q4_gemv_f32")]]
kernel void talker_rmsnorm_q4_gemv<1>(
    device const float*, device const void*, device const uint32_t*, device const bfloat*,
    device const bfloat*, device float*, constant TalkerFusedGateUpParams&, uint2, uint, uint,
    uint
);

template [[host_name("vocello_talker_rmsnorm_q4_gemv_f32_two")]]
kernel void talker_rmsnorm_q4_gemv<2>(
    device const float*, device const void*, device const uint32_t*, device const bfloat*,
    device const bfloat*, device float*, constant TalkerFusedGateUpParams&, uint2, uint, uint,
    uint
);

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
//     Uses K_TILE=32 with padded 33-stride threadgroup tiles (zero 32-way bank
//     conflicts), float4 x loads, and single-word Q4 dequantization (8 weights
//     per thread per K tile -> 2x fewer global Q4 reads & 2x fewer barriers).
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
    constexpr uint TILE_STRIDE = 33u;

    threadgroup float xTile[32 * TILE_STRIDE];
    threadgroup float wTile[32 * TILE_STRIDE];
    threadgroup float outTile[32 * 32];

    simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;
    const uint loadRow = tid >> 2;
    const uint loadCol8 = (tid & 3u) << 3;
    const uint rLoad = rowBase + loadRow;
    const uint cLoad = colBase + loadRow;
    const bool rValid = (rLoad < p.rows);
    const bool cValid = (cLoad < p.outFeatures);
    const bool kAligned4 = ((K & 3u) == 0u);
    const uint64_t xRowBase = rValid ? (uint64_t(rLoad) * uint64_t(K)) : 0ULL;
    const uint64_t wRowBase = cValid ? (uint64_t(cLoad) * uint64_t(packedCols)) : 0ULL;
    const uint64_t gRowBase = cValid ? (uint64_t(cLoad) * uint64_t(numGroups)) : 0ULL;

    for (uint kBase = 0; kBase < K; kBase += 32u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint k = kBase + loadCol8;
        uint xIdx = loadRow * TILE_STRIDE + loadCol8;
        if (rValid && (k + 7u < K) && kAligned4) {
            device const float4* xp4 = (device const float4*)(x + xRowBase + uint64_t(k));
            float4 v0 = xp4[0];
            float4 v1 = xp4[1];
            xTile[xIdx + 0u] = v0.x;
            xTile[xIdx + 1u] = v0.y;
            xTile[xIdx + 2u] = v0.z;
            xTile[xIdx + 3u] = v0.w;
            xTile[xIdx + 4u] = v1.x;
            xTile[xIdx + 5u] = v1.y;
            xTile[xIdx + 6u] = v1.z;
            xTile[xIdx + 7u] = v1.w;
        } else {
            for (uint u = 0; u < 8u; ++u) {
                xTile[xIdx + u] = (rValid && (k + u) < K) ? x[xRowBase + uint64_t(k + u)] : 0.0f;
            }
        }

        if (cValid && (k + 7u < K)) {
            uint groupIdx = k / p.groupSize;
            float sc = float(scales[gRowBase + uint64_t(groupIdx)]);
            float bi = float(biases[gRowBase + uint64_t(groupIdx)]);
            uint32_t packed = wPacked[wRowBase + uint64_t(k >> 3)];
            uint wBase = loadCol8 * TILE_STRIDE + loadRow;
            wTile[wBase + 0u * TILE_STRIDE] = float((packed >>  0u) & 0xFu) * sc + bi;
            wTile[wBase + 1u * TILE_STRIDE] = float((packed >>  4u) & 0xFu) * sc + bi;
            wTile[wBase + 2u * TILE_STRIDE] = float((packed >>  8u) & 0xFu) * sc + bi;
            wTile[wBase + 3u * TILE_STRIDE] = float((packed >> 12u) & 0xFu) * sc + bi;
            wTile[wBase + 4u * TILE_STRIDE] = float((packed >> 16u) & 0xFu) * sc + bi;
            wTile[wBase + 5u * TILE_STRIDE] = float((packed >> 20u) & 0xFu) * sc + bi;
            wTile[wBase + 6u * TILE_STRIDE] = float((packed >> 24u) & 0xFu) * sc + bi;
            wTile[wBase + 7u * TILE_STRIDE] = float((packed >> 28u) & 0xFu) * sc + bi;
        } else {
            for (uint u = 0; u < 8u; ++u) {
                uint ku = k + u;
                float val = 0.0f;
                if (cValid && ku < K) {
                    uint groupIdx = ku / p.groupSize;
                    float sc = float(scales[gRowBase + uint64_t(groupIdx)]);
                    float bi = float(biases[gRowBase + uint64_t(groupIdx)]);
                    uint32_t packed = wPacked[wRowBase + uint64_t(ku >> 3)];
                    val = float((packed >> ((ku & 7u) * 4u)) & 0xFu) * sc + bi;
                }
                wTile[(loadCol8 + u) * TILE_STRIDE + loadRow] = val;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        #pragma unroll
        for (uint ki = 0; ki < 32u; ki += 8u) {
            simdgroup_float8x8 a0, a1, b0, b1;
            simdgroup_load(a0, xTile + sgRow * TILE_STRIDE + ki, TILE_STRIDE);
            simdgroup_load(a1, xTile + (sgRow + 8u) * TILE_STRIDE + ki, TILE_STRIDE);
            simdgroup_load(b0, wTile + ki * TILE_STRIDE + sgCol, TILE_STRIDE);
            simdgroup_load(b1, wTile + ki * TILE_STRIDE + (sgCol + 8u), TILE_STRIDE);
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
    constexpr uint TILE_STRIDE = 33u;

    threadgroup float xTile[32 * TILE_STRIDE];
    threadgroup float wTile[32 * TILE_STRIDE];
    threadgroup float outTile[32 * 32];

    simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;
    const uint loadRow = tid >> 2;
    const uint loadCol8 = (tid & 3u) << 3;
    const uint rLoad = rowBase + loadRow;
    const uint cLoad = colBase + loadRow;
    const bool rValid = (rLoad < p.rows);
    const bool cValid = (cLoad < p.outFeatures);
    const bool kAligned4 = ((K & 3u) == 0u);
    const uint64_t xRowBase = rValid ? (uint64_t(rLoad) * uint64_t(K)) : 0ULL;
    const uint64_t wRowBase = cValid ? (uint64_t(cLoad) * uint64_t(packedCols)) : 0ULL;
    const uint64_t gRowBase = cValid ? (uint64_t(cLoad) * uint64_t(numGroups)) : 0ULL;

    for (uint kBase = 0; kBase < K; kBase += 32u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint k = kBase + loadCol8;
        uint xIdx = loadRow * TILE_STRIDE + loadCol8;
        if (rValid && (k + 7u < K) && kAligned4) {
            device const float4* xp4 = (device const float4*)(x + xRowBase + uint64_t(k));
            float4 v0 = xp4[0];
            float4 v1 = xp4[1];
            xTile[xIdx + 0u] = v0.x;
            xTile[xIdx + 1u] = v0.y;
            xTile[xIdx + 2u] = v0.z;
            xTile[xIdx + 3u] = v0.w;
            xTile[xIdx + 4u] = v1.x;
            xTile[xIdx + 5u] = v1.y;
            xTile[xIdx + 6u] = v1.z;
            xTile[xIdx + 7u] = v1.w;
        } else {
            for (uint u = 0; u < 8u; ++u) {
                xTile[xIdx + u] = (rValid && (k + u) < K) ? x[xRowBase + uint64_t(k + u)] : 0.0f;
            }
        }

        if (cValid && (k + 7u < K)) {
            uint groupIdx = k / p.groupSize;
            float sc = float(scales[gRowBase + uint64_t(groupIdx)]);
            float bi = float(biases[gRowBase + uint64_t(groupIdx)]);
            uint32_t p0 = wPacked[wRowBase + uint64_t(k >> 2)];
            uint32_t p1 = wPacked[wRowBase + uint64_t((k >> 2) + 1u)];
            uint wBase = loadCol8 * TILE_STRIDE + loadRow;
            wTile[wBase + 0u * TILE_STRIDE] = float((p0 >>  0u) & 0xFFu) * sc + bi;
            wTile[wBase + 1u * TILE_STRIDE] = float((p0 >>  8u) & 0xFFu) * sc + bi;
            wTile[wBase + 2u * TILE_STRIDE] = float((p0 >> 16u) & 0xFFu) * sc + bi;
            wTile[wBase + 3u * TILE_STRIDE] = float((p0 >> 24u) & 0xFFu) * sc + bi;
            wTile[wBase + 4u * TILE_STRIDE] = float((p1 >>  0u) & 0xFFu) * sc + bi;
            wTile[wBase + 5u * TILE_STRIDE] = float((p1 >>  8u) & 0xFFu) * sc + bi;
            wTile[wBase + 6u * TILE_STRIDE] = float((p1 >> 16u) & 0xFFu) * sc + bi;
            wTile[wBase + 7u * TILE_STRIDE] = float((p1 >> 24u) & 0xFFu) * sc + bi;
        } else {
            for (uint u = 0; u < 8u; ++u) {
                uint ku = k + u;
                float val = 0.0f;
                if (cValid && ku < K) {
                    uint groupIdx = ku / p.groupSize;
                    float sc = float(scales[gRowBase + uint64_t(groupIdx)]);
                    float bi = float(biases[gRowBase + uint64_t(groupIdx)]);
                    uint32_t packed = wPacked[wRowBase + uint64_t(ku >> 2)];
                    val = float((packed >> ((ku & 3u) * 8u)) & 0xFFu) * sc + bi;
                }
                wTile[(loadCol8 + u) * TILE_STRIDE + loadRow] = val;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        #pragma unroll
        for (uint ki = 0; ki < 32u; ki += 8u) {
            simdgroup_float8x8 a0, a1, b0, b1;
            simdgroup_load(a0, xTile + sgRow * TILE_STRIDE + ki, TILE_STRIDE);
            simdgroup_load(a1, xTile + (sgRow + 8u) * TILE_STRIDE + ki, TILE_STRIDE);
            simdgroup_load(b0, wTile + ki * TILE_STRIDE + sgCol, TILE_STRIDE);
            simdgroup_load(b1, wTile + ki * TILE_STRIDE + (sgCol + 8u), TILE_STRIDE);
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
    constexpr uint TILE_STRIDE = 33u;

    threadgroup float xTile[32 * TILE_STRIDE];
    threadgroup float wTile[32 * TILE_STRIDE];
    threadgroup float outTile[32 * 32];

    simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;
    const uint loadRow = tid >> 2;
    const uint loadCol8 = (tid & 3u) << 3;
    const uint rLoad = rowBase + loadRow;
    const uint cLoad = colBase + loadRow;
    const bool rValid = (rLoad < p.rows);
    const bool cValid = (cLoad < p.outFeatures);
    const bool kAligned4 = ((K & 3u) == 0u);
    const uint64_t xRowBase = rValid ? (uint64_t(rLoad) * uint64_t(K)) : 0ULL;
    const uint64_t wRowBase = cValid ? (uint64_t(cLoad) * uint64_t(K)) : 0ULL;

    for (uint kBase = 0; kBase < K; kBase += 32u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint k = kBase + loadCol8;
        uint xIdx = loadRow * TILE_STRIDE + loadCol8;
        if (rValid && (k + 7u < K) && kAligned4) {
            device const float4* xp4 = (device const float4*)(x + xRowBase + uint64_t(k));
            float4 v0 = xp4[0];
            float4 v1 = xp4[1];
            xTile[xIdx + 0u] = v0.x;
            xTile[xIdx + 1u] = v0.y;
            xTile[xIdx + 2u] = v0.z;
            xTile[xIdx + 3u] = v0.w;
            xTile[xIdx + 4u] = v1.x;
            xTile[xIdx + 5u] = v1.y;
            xTile[xIdx + 6u] = v1.z;
            xTile[xIdx + 7u] = v1.w;
        } else {
            for (uint u = 0; u < 8u; ++u) {
                xTile[xIdx + u] = (rValid && (k + u) < K) ? x[xRowBase + uint64_t(k + u)] : 0.0f;
            }
        }
        if (isF32) {
            device const float* wf = (device const float*)weight;
            for (uint u = 0; u < 8u; ++u) {
                wTile[(loadCol8 + u) * TILE_STRIDE + loadRow] = (cValid && (k + u) < K) ? wf[wRowBase + uint64_t(k + u)] : 0.0f;
            }
        } else {
            device const bfloat* wb = (device const bfloat*)weight;
            for (uint u = 0; u < 8u; ++u) {
                wTile[(loadCol8 + u) * TILE_STRIDE + loadRow] = (cValid && (k + u) < K) ? float(wb[wRowBase + uint64_t(k + u)]) : 0.0f;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        #pragma unroll
        for (uint ki = 0; ki < 32u; ki += 8u) {
            simdgroup_float8x8 a0, a1, b0, b1;
            simdgroup_load(a0, xTile + sgRow * TILE_STRIDE + ki, TILE_STRIDE);
            simdgroup_load(a1, xTile + (sgRow + 8u) * TILE_STRIDE + ki, TILE_STRIDE);
            simdgroup_load(b0, wTile + ki * TILE_STRIDE + sgCol, TILE_STRIDE);
            simdgroup_load(b1, wTile + ki * TILE_STRIDE + (sgCol + 8u), TILE_STRIDE);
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
    float rescale = (runningMax == -INFINITY && !isnan(newMax)) ? 0.0f : exp(runningMax - newMax);
    float w = (dotVal == -INFINITY && newMax == -INFINITY) ? 0.0f : exp(dotVal - newMax);

    acc0 = acc0 * rescale + w * v0;
    acc1 = acc1 * rescale + w * v1;
    acc2 = acc2 * rescale + w * v2;
    acc3 = acc3 * rescale + w * v3;
    runningSum = runningSum * rescale + w;
    runningMax = newMax;
}

inline void sdpa_attend_slot_d128(
    uint slot,
    uint kvStride,
    uint kvh,
    uint lane,
    float scale,
    bool kvIsFP32,
    device const void* kCacheRaw,
    device const void* vCacheRaw,
    float4 q4,
    thread float& runningMax,
    thread float& runningSum,
    thread float4& acc4
) {
    uint64_t kvBase = uint64_t(slot) * uint64_t(kvStride) + uint64_t(kvh * 128u) + uint64_t(lane * 4u);
    float4 k4, v4;
    if (kvIsFP32) {
        k4 = *(device const float4*)(((device const float*)kCacheRaw) + kvBase);
        v4 = *(device const float4*)(((device const float*)vCacheRaw) + kvBase);
    } else {
        k4 = float4(*(device const half4*)(((device const half*)kCacheRaw) + kvBase));
        v4 = float4(*(device const half4*)(((device const half*)vCacheRaw) + kvBase));
    }

    float dotVal = simd_sum(dot(q4, k4)) * scale;
    float newMax = (isnan(dotVal) || dotVal > runningMax) ? dotVal : runningMax;
    float rescale = (runningMax == -INFINITY && !isnan(newMax)) ? 0.0f : exp(runningMax - newMax);
    float w = (dotVal == -INFINITY && newMax == -INFINITY) ? 0.0f : exp(dotVal - newMax);

    acc4 = acc4 * rescale + w * v4;
    runningSum = runningSum * rescale + w;
    runningMax = newMax;
}

inline uint sdpa_logical_slot(uint idx, uint kEnd, uint kvKeep, uint kvWindow, bool rotating) {
    uint kPos = (rotating && idx >= kvKeep) ? ((kEnd - kvWindow) + (idx - kvKeep)) : idx;
    if (kvKeep > 0u && kvWindow > 0u && kPos >= kvKeep) {
        return kvKeep + ((kPos - kvKeep) % kvWindow);
    }
    return kPos;
}

// Shared 8-simdgroup cooperative FlashDecoding Split-K body used identically by
// BOTH `vocello_talker_gqa_sdpa_decode_f32` (B=1) and
// `vocello_talker_batch_gqa_sdpa_decode_f32` (B=1..4) for 0-ULP bit-identity.
inline void sdpa_coop8_body(
    device const float* q,
    uint64_t qBase,
    device const void* kSlice,
    device const void* vSlice,
    device float* out,
    uint64_t outBase,
    uint kvh,
    uint kvStride,
    uint D,
    uint qPos,
    uint kvCapacity,
    uint kvKeep,
    uint kvWindow,
    float scale,
    bool kvIsFP32,
    uint sgid,
    uint lane,
    threadgroup float* tgMax,
    threadgroup float* tgSum,
    threadgroup float* tgAcc
) {
    const uint kEnd = qPos + 1u;
    const bool rotating = (kvKeep > 0u && kvWindow > 0u && kEnd > kvKeep + kvWindow);
    const uint totalKeys = rotating ? (kvKeep + kvWindow) : kEnd;
    const bool useSplits = (totalKeys >= 64u);

    if (!useSplits && sgid != 0u) return;

    const uint startIdx = useSplits ? (sgid * ((totalKeys + 7u) >> 3)) : 0u;
    const uint endIdx = useSplits ? min(startIdx + ((totalKeys + 7u) >> 3), totalKeys) : totalKeys;

    float runningMax = -INFINITY;
    float runningSum = 0.0f;

    if (D == 128u) {
        float4 q4 = *(device const float4*)(q + qBase + uint64_t(lane * 4u));
        float4 acc4 = float4(0.0f);
        for (uint idx = startIdx; idx < endIdx; ++idx) {
            uint slot = sdpa_logical_slot(idx, kEnd, kvKeep, kvWindow, rotating);
            if (slot < kvCapacity) {
                sdpa_attend_slot_d128(slot, kvStride, kvh, lane, scale, kvIsFP32, kSlice, vSlice, q4, runningMax, runningSum, acc4);
            }
        }
        if (!useSplits) {
            *(device float4*)(out + outBase + uint64_t(lane * 4u)) = acc4 * (1.0f / runningSum);
            return;
        }
        if (lane == 0u) {
            tgMax[sgid] = runningMax;
            tgSum[sgid] = runningSum;
        }
        uint base = sgid * 128u + lane * 4u;
        tgAcc[base + 0u] = acc4.x;
        tgAcc[base + 1u] = acc4.y;
        tgAcc[base + 2u] = acc4.z;
        tgAcc[base + 3u] = acc4.w;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (sgid == 0u) {
            float globalMax = -INFINITY;
            for (uint s = 0u; s < 8u; ++s) {
                float m = tgMax[s];
                if (isnan(m) || m > globalMax) globalMax = m;
            }
            float totalSum = 0.0f;
            float4 out4 = float4(0.0f);
            for (uint s = 0u; s < 8u; ++s) {
                float m = tgMax[s];
                float ls = tgSum[s];
                float w = (m == -INFINITY && globalMax == -INFINITY) ? 0.0f : exp(m - globalMax);
                totalSum += ls * w;
                uint sb = s * 128u + lane * 4u;
                out4 += w * float4(tgAcc[sb + 0u], tgAcc[sb + 1u], tgAcc[sb + 2u], tgAcc[sb + 3u]);
            }
            *(device float4*)(out + outBase + uint64_t(lane * 4u)) = out4 * (1.0f / totalSum);
        }
    } else {
        float q0 = (lane       < D) ? q[qBase + lane      ] : 0.0f;
        float q1 = (lane + 32u < D) ? q[qBase + lane + 32u] : 0.0f;
        float q2 = (lane + 64u < D) ? q[qBase + lane + 64u] : 0.0f;
        float q3 = (lane + 96u < D) ? q[qBase + lane + 96u] : 0.0f;
        float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;
        for (uint idx = startIdx; idx < endIdx; ++idx) {
            uint slot = sdpa_logical_slot(idx, kEnd, kvKeep, kvWindow, rotating);
            if (slot < kvCapacity) {
                sdpa_attend_slot(slot, kvStride, kvh, D, lane, scale, kvIsFP32, kSlice, vSlice, q0, q1, q2, q3, runningMax, runningSum, acc0, acc1, acc2, acc3);
            }
        }
        if (!useSplits) {
            float invSum = 1.0f / runningSum;
            if (lane       < D) out[outBase + lane      ] = acc0 * invSum;
            if (lane + 32u < D) out[outBase + lane + 32u] = acc1 * invSum;
            if (lane + 64u < D) out[outBase + lane + 64u] = acc2 * invSum;
            if (lane + 96u < D) out[outBase + lane + 96u] = acc3 * invSum;
            return;
        }
        if (lane == 0u) {
            tgMax[sgid] = runningMax;
            tgSum[sgid] = runningSum;
        }
        uint base = sgid * 128u;
        tgAcc[base + lane      ] = acc0;
        tgAcc[base + lane + 32u] = acc1;
        tgAcc[base + lane + 64u] = acc2;
        tgAcc[base + lane + 96u] = acc3;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (sgid == 0u) {
            float globalMax = -INFINITY;
            for (uint s = 0u; s < 8u; ++s) {
                float m = tgMax[s];
                if (isnan(m) || m > globalMax) globalMax = m;
            }
            float totalSum = 0.0f;
            float o0 = 0.0f, o1 = 0.0f, o2 = 0.0f, o3 = 0.0f;
            for (uint s = 0u; s < 8u; ++s) {
                float m = tgMax[s];
                float ls = tgSum[s];
                float w = (m == -INFINITY && globalMax == -INFINITY) ? 0.0f : exp(m - globalMax);
                totalSum += ls * w;
                uint sb = s * 128u;
                o0 += w * tgAcc[sb + lane      ];
                o1 += w * tgAcc[sb + lane + 32u];
                o2 += w * tgAcc[sb + lane + 64u];
                o3 += w * tgAcc[sb + lane + 96u];
            }
            float invSum = 1.0f / totalSum;
            if (lane       < D) out[outBase + lane      ] = o0 * invSum;
            if (lane + 32u < D) out[outBase + lane + 32u] = o1 * invSum;
            if (lane + 64u < D) out[outBase + lane + 64u] = o2 * invSum;
            if (lane + 96u < D) out[outBase + lane + 96u] = o3 * invSum;
        }
    }
}

kernel void vocello_talker_gqa_sdpa_decode_f32(
    device const float* q [[buffer(0)]],
    device const void* kCacheRaw [[buffer(1)]],
    device const void* vCacheRaw [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant TalkerSDPAParams& p [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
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
    const uint64_t qBase = uint64_t(qIdx) * uint64_t(qStride) + uint64_t(qh * D);

    threadgroup float tgMax[8];
    threadgroup float tgSum[8];
    threadgroup float tgAcc[8 * 128];

    sdpa_coop8_body(
        q, qBase, kCacheRaw, vCacheRaw, out, qBase,
        kvh, kvStride, D, p.posOffset + qIdx,
        p.kvCapacity, p.kvKeep, p.kvWindow, p.scale, (p.kvIsFP32 != 0u),
        sgid, lane, tgMax, tgSum, tgAcc
    );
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
    uint qPos = p.posOffset + qIdx;
    uint kEnd = qPos + 1u;

    float runningMax = -INFINITY;
    float runningSum = 0.0f;
    const bool rotating = (p.kvKeep > 0u && p.kvWindow > 0u && kEnd > p.kvKeep + p.kvWindow);
    const uint totalKeys = rotating ? (p.kvKeep + p.kvWindow) : kEnd;

    if (D == 128u) {
        float4 q4 = *(device const float4*)(q + qBase + uint64_t(lane * 4u));
        float4 acc4 = float4(0.0f);
        for (uint idx = 0u; idx < totalKeys; ++idx) {
            uint slot = sdpa_logical_slot(idx, kEnd, p.kvKeep, p.kvWindow, rotating);
            if (slot < p.kvCapacity) {
                sdpa_attend_slot_d128(slot, kvStride, kvh, lane, p.scale, kvIsFP32, kCacheRaw, vCacheRaw, q4, runningMax, runningSum, acc4);
            }
        }
        *(device float4*)(out + qBase + uint64_t(lane * 4u)) = acc4 * (1.0f / runningSum);
        return;
    }

    float q0 = (lane       < D) ? q[qBase + lane      ] : 0.0f;
    float q1 = (lane + 32u < D) ? q[qBase + lane + 32u] : 0.0f;
    float q2 = (lane + 64u < D) ? q[qBase + lane + 64u] : 0.0f;
    float q3 = (lane + 96u < D) ? q[qBase + lane + 96u] : 0.0f;
    float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;

    for (uint idx = 0u; idx < totalKeys; ++idx) {
        uint slot = sdpa_logical_slot(idx, kEnd, p.kvKeep, p.kvWindow, rotating);
        if (slot < p.kvCapacity) {
            sdpa_attend_slot(slot, kvStride, kvh, D, lane, p.scale, kvIsFP32, kCacheRaw, vCacheRaw, q0, q1, q2, q3, runningMax, runningSum, acc0, acc1, acc2, acc3);
        }
    }

    float invSum = 1.0f / runningSum;
    if (lane       < D) out[qBase + lane      ] = acc0 * invSum;
    if (lane + 32u < D) out[qBase + lane + 32u] = acc1 * invSum;
    if (lane + 64u < D) out[qBase + lane + 64u] = acc2 * invSum;
    if (lane + 96u < D) out[qBase + lane + 96u] = acc3 * invSum;
}

// ---------------------------------------------------------------------------
// 5. GPU-Resident Sampler + AQ-04 Introspection + Philox4x32-10 Categorical
//    Shared body used identically by both B=1 and B=1..4 batched kernels for
//    bit-exact single-source-of-truth parity.
// ---------------------------------------------------------------------------
inline void talker_sample_and_introspect_body(
    device const float* logits,
    device uint8_t* seenMask,
    device int32_t* outCodes,
    device float* outIntrospect,
    TalkerSampleParams p,
    threadgroup float* tgLogits,
    threadgroup float* sgFloat,
    threadgroup uint* sgUint,
    threadgroup uint& anyNonFiniteShared,
    threadgroup float* sharedScalars,
    threadgroup float* tVals,
    threadgroup uint* tIdxs,
    uint tid,
    uint sgid,
    uint lane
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

    // Step 3: Suppress reserved tokens (and EOS when disallowed) and apply repetition penalty.
    for (uint i = tid; i < V; i += 256u) {
        bool suppress = (!allowsEOS && i == p.eosTokenId);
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
        } else {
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
}

kernel void vocello_talker_sample_and_introspect_f32(
    device const float* logits [[buffer(0)]],
    device uint8_t* seenMask [[buffer(1)]],
    device int32_t* outCodes [[buffer(2)]],
    device float* outIntrospect [[buffer(3)]],
    constant TalkerSampleParams& p [[buffer(4)]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    threadgroup float tgLogits[4096];
    threadgroup float sgFloat[8];
    threadgroup uint sgUint[8];
    threadgroup uint anyNonFiniteShared;
    threadgroup float sharedScalars[2];
    threadgroup float tVals[256];
    threadgroup uint tIdxs[256];
    talker_sample_and_introspect_body(
        logits, seenMask, outCodes, outIntrospect, p,
        tgLogits, sgFloat, sgUint, anyNonFiniteShared, sharedScalars, tVals, tIdxs,
        tid, sgid, lane
    );
}

// ---------------------------------------------------------------------------
// 6. Mac B = 1..4 Weight-Sharing Batched Decode Kernels (R400-05)
//    Compile-time unrolled template<uint R> (R = 1, 2, 3, 4) keeps ALL row
//    accumulators in pure scalar FP32 registers (0 stack spills, 0 TG SRAM,
//    100% occupancy) while reading every Q4/Q8/Dense weight word ONCE from
//    DRAM across R rows in the EXACT same K-order as B=1 -> 0-ULP bit-exact!
// ---------------------------------------------------------------------------

template <uint R>
inline void talker_batch_q4_gemv_impl(
    device const float* x,
    device const uint32_t* wPacked,
    device const bfloat* scales,
    device const bfloat* biases,
    device const void* addBias,
    device float* y,
    device const float* residual,
    constant TalkerLinearParams& p,
    uint2 tgid,
    uint sgid,
    uint lane
) {
    uint out0 = tgid.x * 16u + sgid * 2u;
    uint out1 = out0 + 1u;
    uint rowBase = tgid.y * R;
    if (out0 >= p.outFeatures || rowBase >= p.rows) return;
    bool has1 = (out1 < p.outFeatures);
    uint safe1 = has1 ? out1 : out0;

    uint inF = p.inFeatures;
    uint packedCols = inF >> 3;
    uint numGroups = inF / p.groupSize;
    device const packed_uint4* wRow0 = (device const packed_uint4*)(wPacked + uint64_t(out0) * uint64_t(packedCols));
    device const packed_uint4* wRow1 = (device const packed_uint4*)(wPacked + uint64_t(safe1) * uint64_t(packedCols));
    device const bfloat* sRow0 = scales + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* bRow0 = biases + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* sRow1 = scales + uint64_t(safe1) * uint64_t(numGroups);
    device const bfloat* bRow1 = biases + uint64_t(safe1) * uint64_t(numGroups);

    device const float* xR0 = x + uint64_t(rowBase + 0u) * uint64_t(inF);
    device const float* xR1 = (R >= 2u && rowBase + 1u < p.rows) ? (x + uint64_t(rowBase + 1u) * uint64_t(inF)) : xR0;
    device const float* xR2 = (R >= 3u && rowBase + 2u < p.rows) ? (x + uint64_t(rowBase + 2u) * uint64_t(inF)) : xR0;
    device const float* xR3 = (R >= 4u && rowBase + 3u < p.rows) ? (x + uint64_t(rowBase + 3u) * uint64_t(inF)) : xR0;

    float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f, a3 = 0.0f;
    float b0 = 0.0f, b1 = 0.0f, b2 = 0.0f, b3 = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float sc0 = float(sRow0[groupIdx]), bi0 = float(bRow0[groupIdx]);
        float sc1 = float(sRow1[groupIdx]), bi1 = float(bRow1[groupIdx]);
        uint4 wa = uint4(wRow0[blk]);
        uint4 wb = uint4(wRow1[blk]);
        uint32_t wA[4] = { wa.x, wa.y, wa.z, wa.w };
        uint32_t wB[4] = { wb.x, wb.y, wb.z, wb.w };
        uint baseCol = blk << 5;

        float qa0 = 0.0f, qb0 = 0.0f, xSum0 = 0.0f;
        float qa1 = 0.0f, qb1 = 0.0f, xSum1 = 0.0f;
        float qa2 = 0.0f, qb2 = 0.0f, xSum2 = 0.0f;
        float qa3 = 0.0f, qb3 = 0.0f, xSum3 = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            float4 aq0, aq1, bq0, bq1;
            unpack_q4_word(wA[u], aq0, aq1);
            unpack_q4_word(wB[u], bq0, bq1);
            uint colOff = baseCol + u * 8u;
            {
                float4 x0 = *(device const float4*)(xR0 + colOff);
                float4 x1 = *(device const float4*)(xR0 + colOff + 4u);
                float4 xs = x0 + x1; xSum0 += (xs.x + xs.y) + (xs.z + xs.w);
                qa0 += dot(x0, aq0) + dot(x1, aq1);
                qb0 += dot(x0, bq0) + dot(x1, bq1);
            }
            if (R >= 2u) {
                float4 x0 = *(device const float4*)(xR1 + colOff);
                float4 x1 = *(device const float4*)(xR1 + colOff + 4u);
                float4 xs = x0 + x1; xSum1 += (xs.x + xs.y) + (xs.z + xs.w);
                qa1 += dot(x0, aq0) + dot(x1, aq1);
                qb1 += dot(x0, bq0) + dot(x1, bq1);
            }
            if (R >= 3u) {
                float4 x0 = *(device const float4*)(xR2 + colOff);
                float4 x1 = *(device const float4*)(xR2 + colOff + 4u);
                float4 xs = x0 + x1; xSum2 += (xs.x + xs.y) + (xs.z + xs.w);
                qa2 += dot(x0, aq0) + dot(x1, aq1);
                qb2 += dot(x0, bq0) + dot(x1, bq1);
            }
            if (R >= 4u) {
                float4 x0 = *(device const float4*)(xR3 + colOff);
                float4 x1 = *(device const float4*)(xR3 + colOff + 4u);
                float4 xs = x0 + x1; xSum3 += (xs.x + xs.y) + (xs.z + xs.w);
                qa3 += dot(x0, aq0) + dot(x1, aq1);
                qb3 += dot(x0, bq0) + dot(x1, bq1);
            }
        }
        a0 += qa0 * sc0 + xSum0 * bi0; b0 += qb0 * sc1 + xSum0 * bi1;
        if (R >= 2u) { a1 += qa1 * sc0 + xSum1 * bi0; b1 += qb1 * sc1 + xSum1 * bi1; }
        if (R >= 3u) { a2 += qa2 * sc0 + xSum2 * bi0; b2 += qb2 * sc1 + xSum2 * bi1; }
        if (R >= 4u) { a3 += qa3 * sc0 + xSum3 * bi0; b3 += qb3 * sc1 + xSum3 * bi1; }
    }
    float ab0 = (lane == 0u) ? load_bias_val(addBias, out0, p.flags) : 0.0f;
    float ab1 = (lane == 0u && has1) ? load_bias_val(addBias, out1, p.flags) : 0.0f;
    auto emitRow = [&](uint rOff, float val0, float val1) {
        float t0 = simd_sum(val0);
        float t1 = simd_sum(val1);
        if (lane == 0u && (rowBase + rOff) < p.rows) {
            t0 += ab0;
            if ((p.flags & 4u) != 0u) t0 = talker_silu(t0);
            uint64_t off0 = uint64_t(rowBase + rOff) * uint64_t(p.outFeatures) + uint64_t(out0);
            if ((p.flags & 8u) != 0u) t0 += residual[off0];
            y[off0] = t0;
            if (has1) {
                t1 += ab1;
                if ((p.flags & 4u) != 0u) t1 = talker_silu(t1);
                uint64_t off1 = off0 + 1u;
                if ((p.flags & 8u) != 0u) t1 += residual[off1];
                y[off1] = t1;
            }
        }
    };
    emitRow(0u, a0, b0);
    if (R >= 2u) emitRow(1u, a1, b1);
    if (R >= 3u) emitRow(2u, a2, b2);
    if (R >= 4u) emitRow(3u, a3, b3);
}

#define DEFINE_BATCH_Q4_KERNEL(R) \
kernel void vocello_talker_batch_q4_gemv_r##R##_f32( \
    device const float* x [[buffer(0)]], \
    device const uint32_t* wPacked [[buffer(1)]], \
    device const bfloat* scales [[buffer(2)]], \
    device const bfloat* biases [[buffer(3)]], \
    device const void* addBias [[buffer(4)]], \
    device float* y [[buffer(5)]], \
    device const float* residual [[buffer(6)]], \
    constant TalkerLinearParams& p [[buffer(7)]], \
    uint2 tgid [[threadgroup_position_in_grid]], \
    uint sgid [[simdgroup_index_in_threadgroup]], \
    uint lane [[thread_index_in_simdgroup]] \
) { talker_batch_q4_gemv_impl<R>(x, wPacked, scales, biases, addBias, y, residual, p, tgid, sgid, lane); }

DEFINE_BATCH_Q4_KERNEL(1)
DEFINE_BATCH_Q4_KERNEL(2)
DEFINE_BATCH_Q4_KERNEL(3)
DEFINE_BATCH_Q4_KERNEL(4)
#undef DEFINE_BATCH_Q4_KERNEL

template <uint R>
inline void talker_batch_q8_gemv_impl(
    device const float* x,
    device const uint32_t* wPacked,
    device const bfloat* scales,
    device const bfloat* biases,
    device const void* addBias,
    device float* y,
    device const float* residual,
    constant TalkerLinearParams& p,
    uint2 tgid,
    uint sgid,
    uint lane
) {
    uint out0 = tgid.x * 16u + sgid * 2u;
    uint out1 = out0 + 1u;
    uint rowBase = tgid.y * R;
    if (out0 >= p.outFeatures || rowBase >= p.rows) return;
    bool has1 = (out1 < p.outFeatures);
    uint safe1 = has1 ? out1 : out0;

    uint inF = p.inFeatures;
    uint packedCols = inF >> 2;
    uint numGroups = inF / p.groupSize;
    device const packed_uint4* wRow0 = (device const packed_uint4*)(wPacked + uint64_t(out0) * uint64_t(packedCols));
    device const packed_uint4* wRow1 = (device const packed_uint4*)(wPacked + uint64_t(safe1) * uint64_t(packedCols));
    device const bfloat* sRow0 = scales + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* bRow0 = biases + uint64_t(out0) * uint64_t(numGroups);
    device const bfloat* sRow1 = scales + uint64_t(safe1) * uint64_t(numGroups);
    device const bfloat* bRow1 = biases + uint64_t(safe1) * uint64_t(numGroups);

    device const float* xR0 = x + uint64_t(rowBase + 0u) * uint64_t(inF);
    device const float* xR1 = (R >= 2u && rowBase + 1u < p.rows) ? (x + uint64_t(rowBase + 1u) * uint64_t(inF)) : xR0;
    device const float* xR2 = (R >= 3u && rowBase + 2u < p.rows) ? (x + uint64_t(rowBase + 2u) * uint64_t(inF)) : xR0;
    device const float* xR3 = (R >= 4u && rowBase + 3u < p.rows) ? (x + uint64_t(rowBase + 3u) * uint64_t(inF)) : xR0;

    float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f, a3 = 0.0f;
    float b0 = 0.0f, b1 = 0.0f, b2 = 0.0f, b3 = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 2u : 1u;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float sc0 = float(sRow0[groupIdx]), bi0 = float(bRow0[groupIdx]);
        float sc1 = float(sRow1[groupIdx]), bi1 = float(bRow1[groupIdx]);
        uint4 wa = uint4(wRow0[blk]);
        uint4 wb = uint4(wRow1[blk]);
        uint32_t wA[4] = { wa.x, wa.y, wa.z, wa.w };
        uint32_t wB[4] = { wb.x, wb.y, wb.z, wb.w };
        uint baseCol = blk << 4;

        float qa0 = 0.0f, qb0 = 0.0f, xSum0 = 0.0f;
        float qa1 = 0.0f, qb1 = 0.0f, xSum1 = 0.0f;
        float qa2 = 0.0f, qb2 = 0.0f, xSum2 = 0.0f;
        float qa3 = 0.0f, qb3 = 0.0f, xSum3 = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            float4 qva = unpack_q8_word(wA[u]);
            float4 qvb = unpack_q8_word(wB[u]);
            uint colOff = baseCol + u * 4u;
            {
                float4 xv = *(device const float4*)(xR0 + colOff);
                xSum0 += (xv.x + xv.y) + (xv.z + xv.w);
                qa0 += dot(xv, qva); qb0 += dot(xv, qvb);
            }
            if (R >= 2u) {
                float4 xv = *(device const float4*)(xR1 + colOff);
                xSum1 += (xv.x + xv.y) + (xv.z + xv.w);
                qa1 += dot(xv, qva); qb1 += dot(xv, qvb);
            }
            if (R >= 3u) {
                float4 xv = *(device const float4*)(xR2 + colOff);
                xSum2 += (xv.x + xv.y) + (xv.z + xv.w);
                qa2 += dot(xv, qva); qb2 += dot(xv, qvb);
            }
            if (R >= 4u) {
                float4 xv = *(device const float4*)(xR3 + colOff);
                xSum3 += (xv.x + xv.y) + (xv.z + xv.w);
                qa3 += dot(xv, qva); qb3 += dot(xv, qvb);
            }
        }
        a0 += qa0 * sc0 + xSum0 * bi0; b0 += qb0 * sc1 + xSum0 * bi1;
        if (R >= 2u) { a1 += qa1 * sc0 + xSum1 * bi0; b1 += qb1 * sc1 + xSum1 * bi1; }
        if (R >= 3u) { a2 += qa2 * sc0 + xSum2 * bi0; b2 += qb2 * sc1 + xSum2 * bi1; }
        if (R >= 4u) { a3 += qa3 * sc0 + xSum3 * bi0; b3 += qb3 * sc1 + xSum3 * bi1; }
    }
    float ab0 = (lane == 0u) ? load_bias_val(addBias, out0, p.flags) : 0.0f;
    float ab1 = (lane == 0u && has1) ? load_bias_val(addBias, out1, p.flags) : 0.0f;
    auto emitRow = [&](uint rOff, float val0, float val1) {
        float t0 = simd_sum(val0);
        float t1 = simd_sum(val1);
        if (lane == 0u && (rowBase + rOff) < p.rows) {
            t0 += ab0;
            if ((p.flags & 4u) != 0u) t0 = talker_silu(t0);
            uint64_t off0 = uint64_t(rowBase + rOff) * uint64_t(p.outFeatures) + uint64_t(out0);
            if ((p.flags & 8u) != 0u) t0 += residual[off0];
            y[off0] = t0;
            if (has1) {
                t1 += ab1;
                if ((p.flags & 4u) != 0u) t1 = talker_silu(t1);
                uint64_t off1 = off0 + 1u;
                if ((p.flags & 8u) != 0u) t1 += residual[off1];
                y[off1] = t1;
            }
        }
    };
    emitRow(0u, a0, b0);
    if (R >= 2u) emitRow(1u, a1, b1);
    if (R >= 3u) emitRow(2u, a2, b2);
    if (R >= 4u) emitRow(3u, a3, b3);
}

#define DEFINE_BATCH_Q8_KERNEL(R) \
kernel void vocello_talker_batch_q8_gemv_r##R##_f32( \
    device const float* x [[buffer(0)]], \
    device const uint32_t* wPacked [[buffer(1)]], \
    device const bfloat* scales [[buffer(2)]], \
    device const bfloat* biases [[buffer(3)]], \
    device const void* addBias [[buffer(4)]], \
    device float* y [[buffer(5)]], \
    device const float* residual [[buffer(6)]], \
    constant TalkerLinearParams& p [[buffer(7)]], \
    uint2 tgid [[threadgroup_position_in_grid]], \
    uint sgid [[simdgroup_index_in_threadgroup]], \
    uint lane [[thread_index_in_simdgroup]] \
) { talker_batch_q8_gemv_impl<R>(x, wPacked, scales, biases, addBias, y, residual, p, tgid, sgid, lane); }

DEFINE_BATCH_Q8_KERNEL(1)
DEFINE_BATCH_Q8_KERNEL(2)
DEFINE_BATCH_Q8_KERNEL(3)
DEFINE_BATCH_Q8_KERNEL(4)
#undef DEFINE_BATCH_Q8_KERNEL

// Fused Weight-Sharing Q/K/V GEMV (Q4 or Q8) across R rows & 2 outputs/sg (16 rows/TG, 0 TG SRAM, 0 barriers).
template <uint R>
inline void talker_batch_qkv_gemv_impl(
    device const float* x,
    device const uint32_t* qW,
    device const bfloat* qS,
    device const bfloat* qB,
    device const uint32_t* kW,
    device const bfloat* kS,
    device const bfloat* kB,
    device const uint32_t* vW,
    device const bfloat* vS,
    device const bfloat* vB,
    device float* qOut,
    device float* kOut,
    device float* vOut,
    constant TalkerFusedQKVParams& p,
    uint2 tgid,
    uint sgid,
    uint lane
) {
    uint rowBase = tgid.y * R;
    uint gOut0 = tgid.x * 16u + sgid * 2u;
    uint gOut1 = gOut0 + 1u;
    uint totalOut = p.qOutFeatures + p.kOutFeatures + p.vOutFeatures;
    if (gOut0 >= totalOut || rowBase >= p.rows) return;
    bool has1 = (gOut1 < totalOut);
    uint safe1 = has1 ? gOut1 : gOut0;

    uint inF = p.inFeatures;
    uint numGroups = inF / p.groupSize;
    bool isQ8 = (p.flags & 2u) != 0u;
    uint packedCols = isQ8 ? (inF >> 2) : (inF >> 3);

    device const packed_uint4* wRow4[2];
    device const bfloat* sRow[2];
    device const bfloat* bRow[2];
    device float* dstPtr[2];
    uint localIdx[2];
    uint dstStride[2];
    uint gIds[2] = { gOut0, safe1 };
    #pragma unroll
    for (uint o = 0u; o < 2u; ++o) {
        uint g = gIds[o];
        device const uint32_t* wP; device const bfloat* sP; device const bfloat* bP;
        if (g < p.qOutFeatures) {
            localIdx[o] = g; wP = qW; sP = qS; bP = qB; dstPtr[o] = qOut; dstStride[o] = p.qOutFeatures;
        } else if (g < p.qOutFeatures + p.kOutFeatures) {
            localIdx[o] = g - p.qOutFeatures; wP = kW; sP = kS; bP = kB; dstPtr[o] = kOut; dstStride[o] = p.kOutFeatures;
        } else {
            localIdx[o] = g - p.qOutFeatures - p.kOutFeatures; wP = vW; sP = vS; bP = vB; dstPtr[o] = vOut; dstStride[o] = p.vOutFeatures;
        }
        wRow4[o] = (device const packed_uint4*)(wP + uint64_t(localIdx[o]) * uint64_t(packedCols));
        sRow[o] = sP + uint64_t(localIdx[o]) * uint64_t(numGroups);
        bRow[o] = bP + uint64_t(localIdx[o]) * uint64_t(numGroups);
    }

    device const float* xR0 = x + uint64_t(rowBase + 0u) * uint64_t(inF);
    device const float* xR1 = (R >= 2u && rowBase + 1u < p.rows) ? (x + uint64_t(rowBase + 1u) * uint64_t(inF)) : xR0;
    device const float* xR2 = (R >= 3u && rowBase + 2u < p.rows) ? (x + uint64_t(rowBase + 2u) * uint64_t(inF)) : xR0;
    device const float* xR3 = (R >= 4u && rowBase + 3u < p.rows) ? (x + uint64_t(rowBase + 3u) * uint64_t(inF)) : xR0;

    float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f, a3 = 0.0f;
    float b0 = 0.0f, b1 = 0.0f, b2 = 0.0f, b3 = 0.0f;
    uint blocks = packedCols >> 2;
    if (isQ8) {
        uint blockShift = (p.groupSize == 64u) ? 2u : 1u;
        for (uint blk = lane; blk < blocks; blk += 32u) {
            uint groupIdx = blk >> blockShift;
            float sc0 = float(sRow[0][groupIdx]), bi0 = float(bRow[0][groupIdx]);
            float sc1 = float(sRow[1][groupIdx]), bi1 = float(bRow[1][groupIdx]);
            uint4 wa = uint4(wRow4[0][blk]);
            uint4 wb = uint4(wRow4[1][blk]);
            uint32_t wA[4] = { wa.x, wa.y, wa.z, wa.w };
            uint32_t wB[4] = { wb.x, wb.y, wb.z, wb.w };
            uint baseCol = blk << 4;

            float qa0 = 0.0f, qb0 = 0.0f, xSum0 = 0.0f;
            float qa1 = 0.0f, qb1 = 0.0f, xSum1 = 0.0f;
            float qa2 = 0.0f, qb2 = 0.0f, xSum2 = 0.0f;
            float qa3 = 0.0f, qb3 = 0.0f, xSum3 = 0.0f;
            #pragma unroll
            for (uint u = 0; u < 4u; ++u) {
                float4 qva = unpack_q8_word(wA[u]);
                float4 qvb = unpack_q8_word(wB[u]);
                uint colOff = baseCol + u * 4u;
                {
                    float4 xv = *(device const float4*)(xR0 + colOff);
                    xSum0 += (xv.x + xv.y) + (xv.z + xv.w);
                    qa0 += dot(xv, qva); qb0 += dot(xv, qvb);
                }
                if (R >= 2u) {
                    float4 xv = *(device const float4*)(xR1 + colOff);
                    xSum1 += (xv.x + xv.y) + (xv.z + xv.w);
                    qa1 += dot(xv, qva); qb1 += dot(xv, qvb);
                }
                if (R >= 3u) {
                    float4 xv = *(device const float4*)(xR2 + colOff);
                    xSum2 += (xv.x + xv.y) + (xv.z + xv.w);
                    qa2 += dot(xv, qva); qb2 += dot(xv, qvb);
                }
                if (R >= 4u) {
                    float4 xv = *(device const float4*)(xR3 + colOff);
                    xSum3 += (xv.x + xv.y) + (xv.z + xv.w);
                    qa3 += dot(xv, qva); qb3 += dot(xv, qvb);
                }
            }
            a0 += qa0 * sc0 + xSum0 * bi0; b0 += qb0 * sc1 + xSum0 * bi1;
            if (R >= 2u) { a1 += qa1 * sc0 + xSum1 * bi0; b1 += qb1 * sc1 + xSum1 * bi1; }
            if (R >= 3u) { a2 += qa2 * sc0 + xSum2 * bi0; b2 += qb2 * sc1 + xSum2 * bi1; }
            if (R >= 4u) { a3 += qa3 * sc0 + xSum3 * bi0; b3 += qb3 * sc1 + xSum3 * bi1; }
        }
    } else {
        uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
        for (uint blk = lane; blk < blocks; blk += 32u) {
            uint groupIdx = blk >> blockShift;
            float sc0 = float(sRow[0][groupIdx]), bi0 = float(bRow[0][groupIdx]);
            float sc1 = float(sRow[1][groupIdx]), bi1 = float(bRow[1][groupIdx]);
            uint4 wa = uint4(wRow4[0][blk]);
            uint4 wb = uint4(wRow4[1][blk]);
            uint32_t wA[4] = { wa.x, wa.y, wa.z, wa.w };
            uint32_t wB[4] = { wb.x, wb.y, wb.z, wb.w };
            uint baseCol = blk << 5;

            float qa0 = 0.0f, qb0 = 0.0f, xSum0 = 0.0f;
            float qa1 = 0.0f, qb1 = 0.0f, xSum1 = 0.0f;
            float qa2 = 0.0f, qb2 = 0.0f, xSum2 = 0.0f;
            float qa3 = 0.0f, qb3 = 0.0f, xSum3 = 0.0f;
            #pragma unroll
            for (uint u = 0; u < 4u; ++u) {
                float4 aq0, aq1, bq0, bq1;
                unpack_q4_word(wA[u], aq0, aq1);
                unpack_q4_word(wB[u], bq0, bq1);
                uint colOff = baseCol + u * 8u;
                {
                    float4 x0 = *(device const float4*)(xR0 + colOff);
                    float4 x1 = *(device const float4*)(xR0 + colOff + 4u);
                    float4 xs = x0 + x1; xSum0 += (xs.x + xs.y) + (xs.z + xs.w);
                    qa0 += dot(x0, aq0) + dot(x1, aq1); qb0 += dot(x0, bq0) + dot(x1, bq1);
                }
                if (R >= 2u) {
                    float4 x0 = *(device const float4*)(xR1 + colOff);
                    float4 x1 = *(device const float4*)(xR1 + colOff + 4u);
                    float4 xs = x0 + x1; xSum1 += (xs.x + xs.y) + (xs.z + xs.w);
                    qa1 += dot(x0, aq0) + dot(x1, aq1); qb1 += dot(x0, bq0) + dot(x1, bq1);
                }
                if (R >= 3u) {
                    float4 x0 = *(device const float4*)(xR2 + colOff);
                    float4 x1 = *(device const float4*)(xR2 + colOff + 4u);
                    float4 xs = x0 + x1; xSum2 += (xs.x + xs.y) + (xs.z + xs.w);
                    qa2 += dot(x0, aq0) + dot(x1, aq1); qb2 += dot(x0, bq0) + dot(x1, bq1);
                }
                if (R >= 4u) {
                    float4 x0 = *(device const float4*)(xR3 + colOff);
                    float4 x1 = *(device const float4*)(xR3 + colOff + 4u);
                    float4 xs = x0 + x1; xSum3 += (xs.x + xs.y) + (xs.z + xs.w);
                    qa3 += dot(x0, aq0) + dot(x1, aq1); qb3 += dot(x0, bq0) + dot(x1, bq1);
                }
            }
            a0 += qa0 * sc0 + xSum0 * bi0; b0 += qb0 * sc1 + xSum0 * bi1;
            if (R >= 2u) { a1 += qa1 * sc0 + xSum1 * bi0; b1 += qb1 * sc1 + xSum1 * bi1; }
            if (R >= 3u) { a2 += qa2 * sc0 + xSum2 * bi0; b2 += qb2 * sc1 + xSum2 * bi1; }
            if (R >= 4u) { a3 += qa3 * sc0 + xSum3 * bi0; b3 += qb3 * sc1 + xSum3 * bi1; }
        }
    }

    auto emitRow = [&](uint rOff, float val0, float val1) {
        float t0 = simd_sum(val0);
        float t1 = simd_sum(val1);
        if (lane == 0u && (rowBase + rOff) < p.rows) {
            dstPtr[0][uint64_t(rowBase + rOff) * uint64_t(dstStride[0]) + uint64_t(localIdx[0])] = t0;
            if (has1) {
                dstPtr[1][uint64_t(rowBase + rOff) * uint64_t(dstStride[1]) + uint64_t(localIdx[1])] = t1;
            }
        }
    };
    emitRow(0u, a0, b0);
    if (R >= 2u) emitRow(1u, a1, b1);
    if (R >= 3u) emitRow(2u, a2, b2);
    if (R >= 4u) emitRow(3u, a3, b3);
}

#define DEFINE_BATCH_QKV_KERNEL(R) \
kernel void vocello_talker_batch_qkv_gemv_r##R##_f32( \
    device const float* x [[buffer(0)]], \
    device const uint32_t* qW [[buffer(1)]], \
    device const bfloat* qS [[buffer(2)]], \
    device const bfloat* qB [[buffer(3)]], \
    device const uint32_t* kW [[buffer(4)]], \
    device const bfloat* kS [[buffer(5)]], \
    device const bfloat* kB [[buffer(6)]], \
    device const uint32_t* vW [[buffer(7)]], \
    device const bfloat* vS [[buffer(8)]], \
    device const bfloat* vB [[buffer(9)]], \
    device float* qOut [[buffer(10)]], \
    device float* kOut [[buffer(11)]], \
    device float* vOut [[buffer(12)]], \
    constant TalkerFusedQKVParams& p [[buffer(13)]], \
    uint2 tgid [[threadgroup_position_in_grid]], \
    uint sgid [[simdgroup_index_in_threadgroup]], \
    uint lane [[thread_index_in_simdgroup]] \
) { talker_batch_qkv_gemv_impl<R>(x, qW, qS, qB, kW, kS, kB, vW, vS, vB, qOut, kOut, vOut, p, tgid, sgid, lane); }

DEFINE_BATCH_QKV_KERNEL(1)
DEFINE_BATCH_QKV_KERNEL(2)
DEFINE_BATCH_QKV_KERNEL(3)
DEFINE_BATCH_QKV_KERNEL(4)
#undef DEFINE_BATCH_QKV_KERNEL

template <uint R>
inline void talker_batch_dense_gemv_impl(
    device const float* x,
    device const void* weight,
    device const void* addBias,
    device float* y,
    device const float* residual,
    constant TalkerLinearParams& p,
    uint2 tgid,
    uint sgid,
    uint lane
) {
    uint outIdx = tgid.x * 8u + sgid;
    uint rowBase = tgid.y * R;
    if (outIdx >= p.outFeatures || rowBase >= p.rows) return;

    uint inF = p.inFeatures;
    device const float* xR0 = x + uint64_t(rowBase + 0u) * uint64_t(inF);
    device const float* xR1 = (R >= 2u && rowBase + 1u < p.rows) ? (x + uint64_t(rowBase + 1u) * uint64_t(inF)) : xR0;
    device const float* xR2 = (R >= 3u && rowBase + 2u < p.rows) ? (x + uint64_t(rowBase + 2u) * uint64_t(inF)) : xR0;
    device const float* xR3 = (R >= 4u && rowBase + 3u < p.rows) ? (x + uint64_t(rowBase + 3u) * uint64_t(inF)) : xR0;

    bool isF32 = (p.flags & 16u) != 0u;
    float sum0 = 0.0f, sum1 = 0.0f, sum2 = 0.0f, sum3 = 0.0f;
    if (isF32) {
        device const float* wRow = ((device const float*)weight) + uint64_t(outIdx) * uint64_t(inF);
        for (uint k = lane; k < inF; k += 32u) {
            float wv = wRow[k];
            sum0 += xR0[k] * wv;
            if (R >= 2u) sum1 += xR1[k] * wv;
            if (R >= 3u) sum2 += xR2[k] * wv;
            if (R >= 4u) sum3 += xR3[k] * wv;
        }
    } else {
        device const bfloat* wRow = ((device const bfloat*)weight) + uint64_t(outIdx) * uint64_t(inF);
        for (uint k = lane; k < inF; k += 32u) {
            float wv = float(wRow[k]);
            sum0 += xR0[k] * wv;
            if (R >= 2u) sum1 += xR1[k] * wv;
            if (R >= 3u) sum2 += xR2[k] * wv;
            if (R >= 4u) sum3 += xR3[k] * wv;
        }
    }
    float ab = (lane == 0u) ? load_bias_val(addBias, outIdx, p.flags) : 0.0f;
    auto emitRow = [&](uint rOff, float val) {
        float tot = simd_sum(val);
        if (lane == 0u && (rowBase + rOff) < p.rows) {
            tot += ab;
            if ((p.flags & 4u) != 0u) tot = talker_silu(tot);
            uint64_t outOff = uint64_t(rowBase + rOff) * uint64_t(p.outFeatures) + uint64_t(outIdx);
            if ((p.flags & 8u) != 0u) tot += residual[outOff];
            y[outOff] = tot;
        }
    };
    emitRow(0u, sum0);
    if (R >= 2u) emitRow(1u, sum1);
    if (R >= 3u) emitRow(2u, sum2);
    if (R >= 4u) emitRow(3u, sum3);
}

#define DEFINE_BATCH_DENSE_KERNEL(R) \
kernel void vocello_talker_batch_dense_gemv_r##R##_f32( \
    device const float* x [[buffer(0)]], \
    device const void* weight [[buffer(1)]], \
    device const void* addBias [[buffer(2)]], \
    device float* y [[buffer(3)]], \
    device const float* residual [[buffer(4)]], \
    constant TalkerLinearParams& p [[buffer(5)]], \
    uint2 tgid [[threadgroup_position_in_grid]], \
    uint sgid [[simdgroup_index_in_threadgroup]], \
    uint lane [[thread_index_in_simdgroup]] \
) { talker_batch_dense_gemv_impl<R>(x, weight, addBias, y, residual, p, tgid, sgid, lane); }

DEFINE_BATCH_DENSE_KERNEL(1)
DEFINE_BATCH_DENSE_KERNEL(2)
DEFINE_BATCH_DENSE_KERNEL(3)
DEFINE_BATCH_DENSE_KERNEL(4)
#undef DEFINE_BATCH_DENSE_KERNEL

// Weight-sharing Q4 Gate + Up + SwiGLU GEMV across R rows (0 TG SRAM, 0 barriers, 128-bit packed_uint4).
template <uint R>
inline void talker_batch_q4_gate_up_swiglu_gemv_impl(
    device const float* x,
    device const uint32_t* gateW,
    device const bfloat* gateS,
    device const bfloat* gateB,
    device const uint32_t* upW,
    device const bfloat* upS,
    device const bfloat* upB,
    device float* y,
    constant TalkerLinearParams& p,
    uint2 tgid,
    uint sgid,
    uint lane
) {
    uint outIdx = tgid.x * 8u + sgid;
    uint rowBase = tgid.y * R;
    if (outIdx >= p.outFeatures || rowBase >= p.rows) return;

    uint inF = p.inFeatures;
    uint packedCols = inF >> 3;
    uint numGroups = inF / p.groupSize;
    uint64_t wOff = uint64_t(outIdx) * uint64_t(packedCols);
    uint64_t gOff = uint64_t(outIdx) * uint64_t(numGroups);

    device const packed_uint4* gwRow4 = (device const packed_uint4*)(gateW + wOff);
    device const bfloat* gsRow = gateS + gOff;
    device const bfloat* gbRow = gateB + gOff;
    device const packed_uint4* uwRow4 = (device const packed_uint4*)(upW + wOff);
    device const bfloat* usRow = upS + gOff;
    device const bfloat* ubRow = upB + gOff;

    device const float* xR0 = x + uint64_t(rowBase + 0u) * uint64_t(inF);
    device const float* xR1 = (R >= 2u && rowBase + 1u < p.rows) ? (x + uint64_t(rowBase + 1u) * uint64_t(inF)) : xR0;
    device const float* xR2 = (R >= 3u && rowBase + 2u < p.rows) ? (x + uint64_t(rowBase + 2u) * uint64_t(inF)) : xR0;
    device const float* xR3 = (R >= 4u && rowBase + 3u < p.rows) ? (x + uint64_t(rowBase + 3u) * uint64_t(inF)) : xR0;

    float gSum0 = 0.0f, gSum1 = 0.0f, gSum2 = 0.0f, gSum3 = 0.0f;
    float uSum0 = 0.0f, uSum1 = 0.0f, uSum2 = 0.0f, uSum3 = 0.0f;
    uint blocks = packedCols >> 2;
    uint blockShift = (p.groupSize == 64u) ? 1u : 0u;
    for (uint blk = lane; blk < blocks; blk += 32u) {
        uint groupIdx = blk >> blockShift;
        float gsc = float(gsRow[groupIdx]);
        float gbi = float(gbRow[groupIdx]);
        float usc = float(usRow[groupIdx]);
        float ubi = float(ubRow[groupIdx]);
        uint4 gw4 = uint4(gwRow4[blk]);
        uint4 uw4 = uint4(uwRow4[blk]);
        uint32_t gWords[4] = { gw4.x, gw4.y, gw4.z, gw4.w };
        uint32_t uWords[4] = { uw4.x, uw4.y, uw4.z, uw4.w };
        uint baseCol = blk << 5;

        float gDot0 = 0.0f, uDot0 = 0.0f, xSum0 = 0.0f;
        float gDot1 = 0.0f, uDot1 = 0.0f, xSum1 = 0.0f;
        float gDot2 = 0.0f, uDot2 = 0.0f, xSum2 = 0.0f;
        float gDot3 = 0.0f, uDot3 = 0.0f, xSum3 = 0.0f;
        #pragma unroll
        for (uint u = 0; u < 4u; ++u) {
            float4 gq0, gq1, uq0, uq1;
            unpack_q4_word(gWords[u], gq0, gq1);
            unpack_q4_word(uWords[u], uq0, uq1);
            uint colOff = baseCol + u * 8u;
            {
                float4 x0 = *(device const float4*)(xR0 + colOff);
                float4 x1 = *(device const float4*)(xR0 + colOff + 4u);
                float4 xs = x0 + x1;
                xSum0 += (xs.x + xs.y) + (xs.z + xs.w);
                gDot0 += dot(x0, gq0) + dot(x1, gq1);
                uDot0 += dot(x0, uq0) + dot(x1, uq1);
            }
            if (R >= 2u) {
                float4 x0 = *(device const float4*)(xR1 + colOff);
                float4 x1 = *(device const float4*)(xR1 + colOff + 4u);
                float4 xs = x0 + x1;
                xSum1 += (xs.x + xs.y) + (xs.z + xs.w);
                gDot1 += dot(x0, gq0) + dot(x1, gq1);
                uDot1 += dot(x0, uq0) + dot(x1, uq1);
            }
            if (R >= 3u) {
                float4 x0 = *(device const float4*)(xR2 + colOff);
                float4 x1 = *(device const float4*)(xR2 + colOff + 4u);
                float4 xs = x0 + x1;
                xSum2 += (xs.x + xs.y) + (xs.z + xs.w);
                gDot2 += dot(x0, gq0) + dot(x1, gq1);
                uDot2 += dot(x0, uq0) + dot(x1, uq1);
            }
            if (R >= 4u) {
                float4 x0 = *(device const float4*)(xR3 + colOff);
                float4 x1 = *(device const float4*)(xR3 + colOff + 4u);
                float4 xs = x0 + x1;
                xSum3 += (xs.x + xs.y) + (xs.z + xs.w);
                gDot3 += dot(x0, gq0) + dot(x1, gq1);
                uDot3 += dot(x0, uq0) + dot(x1, uq1);
            }
        }
        gSum0 += gDot0 * gsc + xSum0 * gbi;
        uSum0 += uDot0 * usc + xSum0 * ubi;
        if (R >= 2u) { gSum1 += gDot1 * gsc + xSum1 * gbi; uSum1 += uDot1 * usc + xSum1 * ubi; }
        if (R >= 3u) { gSum2 += gDot2 * gsc + xSum2 * gbi; uSum2 += uDot2 * usc + xSum2 * ubi; }
        if (R >= 4u) { gSum3 += gDot3 * gsc + xSum3 * gbi; uSum3 += uDot3 * usc + xSum3 * ubi; }
    }
    auto emitRow = [&](uint rOff, float gv, float uv) {
        float gt = simd_sum(gv);
        float ut = simd_sum(uv);
        if (lane == 0u && (rowBase + rOff) < p.rows) {
            y[uint64_t(rowBase + rOff) * uint64_t(p.outFeatures) + uint64_t(outIdx)] = talker_silu(gt) * ut;
        }
    };
    emitRow(0u, gSum0, uSum0);
    if (R >= 2u) emitRow(1u, gSum1, uSum1);
    if (R >= 3u) emitRow(2u, gSum2, uSum2);
    if (R >= 4u) emitRow(3u, gSum3, uSum3);
}

#define DEFINE_BATCH_GATE_UP_KERNEL(R) \
kernel void vocello_talker_batch_q4_gate_up_swiglu_gemv_r##R##_f32( \
    device const float* x [[buffer(0)]], \
    device const uint32_t* gateW [[buffer(1)]], \
    device const bfloat* gateS [[buffer(2)]], \
    device const bfloat* gateB [[buffer(3)]], \
    device const uint32_t* upW [[buffer(4)]], \
    device const bfloat* upS [[buffer(5)]], \
    device const bfloat* upB [[buffer(6)]], \
    device float* y [[buffer(7)]], \
    constant TalkerLinearParams& p [[buffer(8)]], \
    uint2 tgid [[threadgroup_position_in_grid]], \
    uint sgid [[simdgroup_index_in_threadgroup]], \
    uint lane [[thread_index_in_simdgroup]] \
) { talker_batch_q4_gate_up_swiglu_gemv_impl<R>(x, gateW, gateS, gateB, upW, upS, upB, y, p, tgid, sgid, lane); }

DEFINE_BATCH_GATE_UP_KERNEL(1)
DEFINE_BATCH_GATE_UP_KERNEL(2)
DEFINE_BATCH_GATE_UP_KERNEL(3)
DEFINE_BATCH_GATE_UP_KERNEL(4)
#undef DEFINE_BATCH_GATE_UP_KERNEL

// Batched Per-Head Q/K RMSNorm + 1D RoPE + Per-Slot KV Cache Write.
// Grid: (numQHeads + numKVHeads, seqPerRow, batchSize), TG: (32, 1, 1)
kernel void vocello_talker_batch_qk_norm_rope_kv_f32(
    device float* q [[buffer(0)]],
    device const float* kIn [[buffer(1)]],
    device const float* vIn [[buffer(2)]],
    device const void* qNormW [[buffer(3)]],
    device const void* kNormW [[buffer(4)]],
    device void* kCacheRaw [[buffer(5)]],     // [batchSize, kvCapacity, numKVHeads * headDim]
    device void* vCacheRaw [[buffer(6)]],     // [batchSize, kvCapacity, numKVHeads * headDim]
    constant TalkerBatchQKNormRoPEKVParams& p [[buffer(7)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint headSlot = tgid.x;
    uint t = tgid.y;
    uint b = tgid.z;
    if (b >= p.batchSize || t >= p.seqPerRow || headSlot >= (p.numQHeads + p.numKVHeads)) return;
    if ((p.activeMask & (1u << b)) == 0u) return;

    const uint D = p.headDim;
    const uint halfD = D >> 1;
    const bool isQ = (headSlot < p.numQHeads);
    const uint h = isQ ? headSlot : (headSlot - p.numQHeads);
    const bool normIsBF16 = (p.flags & 1u) != 0u;
    const bool kvIsFP32 = (p.flags & 4u) != 0u;

    threadgroup float hBuf[128];

    uint flatRow = b * p.seqPerRow + t;
    uint64_t inBase = isQ
        ? (uint64_t(flatRow) * uint64_t(p.numQHeads * D) + uint64_t(h * D))
        : (uint64_t(flatRow) * uint64_t(p.numKVHeads * D) + uint64_t(h * D));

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

    uint absPos = p.posOffsets[b] + t;
    uint cacheSlot = absPos;
    if (p.kvKeep > 0u && p.kvWindow > 0u && absPos >= p.kvKeep) {
        cacheSlot = p.kvKeep + ((absPos - p.kvKeep) % p.kvWindow);
    }
    if (!isQ && cacheSlot >= p.kvCapacity) return;

    uint64_t kvBatchBase = uint64_t(b) * uint64_t(p.kvCapacity) * uint64_t(p.numKVHeads * D);
    uint64_t kvBase = kvBatchBase + uint64_t(cacheSlot) * uint64_t(p.numKVHeads * D) + uint64_t(h * D);

    for (uint pair = lane; pair < halfD; pair += 32u) {
        float exponent = float(2u * pair) / float(D);
        float invFreq = 1.0f / pow(p.ropeTheta, exponent);
        float angle = float(absPos) * invFreq;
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

// Batched 8-simdgroup cooperative FlashDecoding Split-K SDPA.
// Uses the exact same `sdpa_coop8_body` helper as B=1 decode for 0-ULP bit-identity.
// Grid: (numQHeads, seqPerRow, batchSize), TG: (256, 1, 1)
kernel void vocello_talker_batch_gqa_sdpa_decode_f32(
    device const float* q [[buffer(0)]],
    device const void* kCacheRaw [[buffer(1)]],
    device const void* vCacheRaw [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant TalkerBatchSDPAParams& p [[buffer(4)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint qh = tgid.x;
    uint t = tgid.y;
    uint b = tgid.z;
    if (b >= p.batchSize || t >= p.seqPerRow || qh >= p.numQHeads) return;

    const uint D = p.headDim;
    const uint flatRow = b * p.seqPerRow + t;
    const uint64_t qBase = uint64_t(flatRow) * uint64_t(p.numQHeads * D) + uint64_t(qh * D);
    if ((p.activeMask & (1u << b)) == 0u) {
        if (sgid == 0u) {
            if (lane       < D) out[qBase + lane      ] = 0.0f;
            if (lane + 32u < D) out[qBase + lane + 32u] = 0.0f;
            if (lane + 64u < D) out[qBase + lane + 64u] = 0.0f;
            if (lane + 96u < D) out[qBase + lane + 96u] = 0.0f;
        }
        return;
    }

    const uint gqaRatio = p.numQHeads / p.numKVHeads;
    const uint kvh = qh / gqaRatio;
    const uint kvStride = p.numKVHeads * D;
    const bool kvIsFP32 = (p.kvIsFP32 != 0u);
    const uint64_t kvElemBytes = kvIsFP32 ? 4ULL : 2ULL;
    const uint64_t kvBatchByteOffset = uint64_t(b) * uint64_t(p.kvCapacity) * uint64_t(kvStride) * kvElemBytes;
    device const void* kSlice = ((device const uint8_t*)kCacheRaw) + kvBatchByteOffset;
    device const void* vSlice = ((device const uint8_t*)vCacheRaw) + kvBatchByteOffset;

    threadgroup float tgMax[8];
    threadgroup float tgSum[8];
    threadgroup float tgAcc[8 * 128];

    sdpa_coop8_body(
        q, qBase, kSlice, vSlice, out, qBase,
        kvh, kvStride, D, p.posOffsets[b] + t,
        p.kvCapacity, p.kvKeep, p.kvWindow, p.scale, kvIsFP32,
        sgid, lane, tgMax, tgSum, tgAcc
    );
}

// Batched GQA FlashAttention SDPA with independent per-slot posOffsets & KV slices.
// Uses the exact same `sdpa_attend_slot` helper as B=1 for 0-ULP bit-exactness & zero spills.
// Grid: (numQHeads, seqPerRow, batchSize), TG: (32, 1, 1)
kernel void vocello_talker_batch_gqa_sdpa_f32(
    device const float* q [[buffer(0)]],
    device const void* kCacheRaw [[buffer(1)]],
    device const void* vCacheRaw [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant TalkerBatchSDPAParams& p [[buffer(4)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint qh = tgid.x;
    uint t = tgid.y;
    uint b = tgid.z;
    if (b >= p.batchSize || t >= p.seqPerRow || qh >= p.numQHeads) return;

    const uint D = p.headDim;
    const uint flatRow = b * p.seqPerRow + t;
    const uint64_t qBase = uint64_t(flatRow) * uint64_t(p.numQHeads * D) + uint64_t(qh * D);
    if ((p.activeMask & (1u << b)) == 0u) {
        if (lane       < D) out[qBase + lane      ] = 0.0f;
        if (lane + 32u < D) out[qBase + lane + 32u] = 0.0f;
        if (lane + 64u < D) out[qBase + lane + 64u] = 0.0f;
        if (lane + 96u < D) out[qBase + lane + 96u] = 0.0f;
        return;
    }

    const uint gqaRatio = p.numQHeads / p.numKVHeads;
    const uint kvh = qh / gqaRatio;
    const uint kvStride = p.numKVHeads * D;
    const bool kvIsFP32 = (p.kvIsFP32 != 0u);
    const uint64_t kvElemBytes = kvIsFP32 ? 4ULL : 2ULL;
    const uint64_t kvBatchByteOffset = uint64_t(b) * uint64_t(p.kvCapacity) * uint64_t(kvStride) * kvElemBytes;
    device const void* kSlice = ((device const uint8_t*)kCacheRaw) + kvBatchByteOffset;
    device const void* vSlice = ((device const uint8_t*)vCacheRaw) + kvBatchByteOffset;

    uint qPos = p.posOffsets[b] + t;
    uint kEnd = qPos + 1u;
    float runningMax = -INFINITY;
    float runningSum = 0.0f;
    const bool rotating = (p.kvKeep > 0u && p.kvWindow > 0u && kEnd > p.kvKeep + p.kvWindow);
    const uint totalKeys = rotating ? (p.kvKeep + p.kvWindow) : kEnd;

    if (D == 128u) {
        float4 q4 = *(device const float4*)(q + qBase + uint64_t(lane * 4u));
        float4 acc4 = float4(0.0f);
        for (uint idx = 0u; idx < totalKeys; ++idx) {
            uint slot = sdpa_logical_slot(idx, kEnd, p.kvKeep, p.kvWindow, rotating);
            if (slot < p.kvCapacity) {
                sdpa_attend_slot_d128(slot, kvStride, kvh, lane, p.scale, kvIsFP32, kSlice, vSlice, q4, runningMax, runningSum, acc4);
            }
        }
        *(device float4*)(out + qBase + uint64_t(lane * 4u)) = acc4 * (1.0f / runningSum);
        return;
    }

    float q0 = (lane       < D) ? q[qBase + lane      ] : 0.0f;
    float q1 = (lane + 32u < D) ? q[qBase + lane + 32u] : 0.0f;
    float q2 = (lane + 64u < D) ? q[qBase + lane + 64u] : 0.0f;
    float q3 = (lane + 96u < D) ? q[qBase + lane + 96u] : 0.0f;
    float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;

    for (uint idx = 0u; idx < totalKeys; ++idx) {
        uint slot = sdpa_logical_slot(idx, kEnd, p.kvKeep, p.kvWindow, rotating);
        if (slot < p.kvCapacity) {
            sdpa_attend_slot(slot, kvStride, kvh, D, lane, p.scale, kvIsFP32, kSlice, vSlice, q0, q1, q2, q3, runningMax, runningSum, acc0, acc1, acc2, acc3);
        }
    }

    float invSum = 1.0f / runningSum;
    if (lane       < D) out[qBase + lane      ] = acc0 * invSum;
    if (lane + 32u < D) out[qBase + lane + 32u] = acc1 * invSum;
    if (lane + 64u < D) out[qBase + lane + 64u] = acc2 * invSum;
    if (lane + 96u < D) out[qBase + lane + 96u] = acc3 * invSum;
}

// Batched dense BF16/F32 codec embedding lookup across B slots.
// Grid: (ceil(dim / 256), batchSize, 1), TG: (256, 1, 1)
kernel void vocello_talker_batch_embed_dense_f32(
    device const int32_t* codes [[buffer(0)]],
    device const void* table [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant TalkerBatchEmbedDenseParams& p [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint d = gid.x;
    uint b = gid.y;
    if (d >= p.dim || b >= p.batchSize) return;
    int32_t tok = codes[uint64_t(b) * uint64_t(p.codeGroupStride) + uint64_t(p.codeOffset)];
    uint dstRow = b * p.dstRowStride + p.dstRowBase;
    uint64_t dstIdx = uint64_t(dstRow) * uint64_t(p.dim) + uint64_t(d);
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

// Batched single-dispatch sum of all 16 codec embeddings across B slots!
// Grid: (ceil(dim / 256), batchSize, 1), TG: (256, 1, 1)
kernel void vocello_talker_batch_sum_codec_embeds_f32(
    device const int32_t* codes [[buffer(0)]],
    device const uint8_t* weightsBase [[buffer(1)]],
    device const uint64_t* byteOffsets [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant TalkerBatchSumCodecEmbedsParams& p [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint d = gid.x;
    uint b = gid.y;
    if (d >= p.dim || b >= p.batchSize) return;
    if (p.activeMask != 0xFFFFFFFFu && (b >= 32u || (p.activeMask & (1u << b)) == 0u)) return;

    device const int32_t* rowCodes = codes + uint64_t(b) * uint64_t(p.numGroups);
    uint64_t dstIdx = uint64_t(b) * uint64_t(p.dim) + uint64_t(d);
    float acc = 0.0f;
    for (uint g = 0; g < p.numGroups; ++g) {
        int32_t tok = rowCodes[g];
        uint vocab = (g == 0u) ? p.talkerVocab : p.cpVocab;
        if (tok < 0 || uint(tok) >= vocab) {
            out[dstIdx] = NAN;
            return;
        }
        bool isF32 = (g == 0u) ? ((p.flags & 1u) != 0u) : ((p.flags & 2u) != 0u);
        device const uint8_t* tbl = weightsBase + byteOffsets[g];
        uint64_t idx = uint64_t(tok) * uint64_t(p.dim) + uint64_t(d);
        if (isF32) {
            acc += ((device const float*)tbl)[idx];
        } else {
            acc += float(((device const bfloat*)tbl)[idx]);
        }
    }
    out[dstIdx] = acc;
}

// Batched GPU Sampler + AQ-04 Introspection + Philox4x32-10 across B slots (1 TG per slot).
// Grid: (batchSize, 1, 1), TG: (256, 1, 1)
kernel void vocello_talker_batch_sample_and_introspect_f32(
    device const float* logits [[buffer(0)]],
    device uint8_t* seenMasks [[buffer(1)]],
    device int32_t* outCodes [[buffer(2)]],
    device float* outIntrospect [[buffer(3)]],
    device const uint8_t* paramsSlots [[buffer(4)]],
    constant TalkerBatchSampleMeta& meta [[buffer(5)]],
    uint b [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (b >= meta.batchSize) return;
    TalkerSampleParams p = *(device const TalkerSampleParams*)(paramsSlots + uint64_t(b) * 64u);
    device int32_t* rowCodes = outCodes + uint64_t(b) * uint64_t(meta.codeGroupStride);
    device float* rowIntrospect = outIntrospect + uint64_t(b) * 2u;
    if ((meta.activeMask & (1u << b)) == 0u) {
        if (tid == 0u) {
            rowCodes[p.outCodeOffset] = 0;
            if ((p.flags & 16u) != 0u) {
                rowIntrospect[0] = 0.0f;
                rowIntrospect[1] = 0.0f;
            }
        }
        return;
    }

    threadgroup float tgLogits[4096];
    threadgroup float sgFloat[8];
    threadgroup uint sgUint[8];
    threadgroup uint anyNonFiniteShared;
    threadgroup float sharedScalars[2];
    threadgroup float tVals[256];
    threadgroup uint tIdxs[256];

    talker_sample_and_introspect_body(
        logits + uint64_t(b) * uint64_t(p.vocabSize),
        seenMasks + uint64_t(b) * uint64_t(meta.seenMaskStride),
        rowCodes,
        rowIntrospect,
        p,
        tgLogits, sgFloat, sgUint, anyNonFiniteShared, sharedScalars, tVals, tIdxs,
        tid, sgid, lane
    );
}

// ---------------------------------------------------------------------------
// 7. Phase 3A Occupancy-Safe CodePredictor Head Fusions (0-ULP Bit-Identical)
//    - Fused QK-Norm + 1D Split-Half RoPE + KV Append + Online-Softmax GQA SDPA
//      (eliminates 75 dispatches + 75 .device barriers/frame in B=1 & B=1..4)
//    - Fused CP Sample + Next-Pass Codec Embedding Copy
//      (eliminates 14 dispatches + 14 .device barriers/frame, and 14 blits on 0.6B)
// ---------------------------------------------------------------------------
inline void cp_fused_qk_rope_kv_sdpa_body(
    device const float* qIn,
    device const float* kIn,
    device const float* vIn,
    device const void* qNormW,
    device const void* kNormW,
    device void* kSlice,
    device void* vSlice,
    device float* sdpaOut,
    uint batchRowBase,
    uint seqPerRow,
    uint posOffset,
    uint numQHeads,
    uint numKVHeads,
    uint D,
    uint kvCapacity,
    float ropeTheta,
    float rmsNormEps,
    float scale,
    bool normIsBF16,
    bool kvIsFP32,
    uint kvh,
    uint sgid,
    uint lane,
    threadgroup float* kNew,
    threadgroup float* vNew,
    threadgroup float* qScratch
) {
    const uint halfD = D >> 1;
    const uint gqaRatio = numQHeads / numKVHeads;
    const uint kvStride = numKVHeads * D;
    const uint qStride = numQHeads * D;

    // Phase 1A: K-Norm into TG SRAM (sgid 0).
    if (sgid == 0u) {
        for (uint t = 0u; t < seqPerRow; ++t) {
            uint flatRow = batchRowBase + t;
            uint64_t inBase = uint64_t(flatRow) * uint64_t(kvStride) + uint64_t(kvh * D);
            threadgroup float* kn = kNew + t * 128u;
            float sumSq = 0.0f;
            for (uint d = lane; d < D; d += 32u) {
                float v = kIn[inBase + d];
                kn[d] = v;
                sumSq += v * v;
            }
            sumSq = simd_sum(sumSq);
            float invRms = rsqrt(sumSq / float(D) + rmsNormEps);
            for (uint d = lane; d < D; d += 32u) {
                float w = normIsBF16 ? float(((device const bfloat*)kNormW)[d]) : ((device const float*)kNormW)[d];
                kn[d] = kn[d] * invRms * w;
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Phase 1B: 1D Split-Half RoPE on K, KV Cache Append, and exact post-KV-precision TG staging.
    if (sgid == 0u) {
        for (uint t = 0u; t < seqPerRow; ++t) {
            uint absPos = posOffset + t;
            if (absPos >= kvCapacity) continue;
            uint flatRow = batchRowBase + t;
            uint64_t inBase = uint64_t(flatRow) * uint64_t(kvStride) + uint64_t(kvh * D);
            uint64_t kvBase = uint64_t(absPos) * uint64_t(kvStride) + uint64_t(kvh * D);
            threadgroup float* kn = kNew + t * 128u;
            threadgroup float* vn = vNew + t * 128u;
            for (uint pair = lane; pair < halfD; pair += 32u) {
                float exponent = float(2u * pair) / float(D);
                float invFreq = 1.0f / pow(ropeTheta, exponent);
                float angle = float(absPos) * invFreq;
                float c = cos(angle);
                float s = sin(angle);
                float x0 = kn[pair];
                float x1 = kn[pair + halfD];
                float y0 = x0 * c - x1 * s;
                float y1 = x1 * c + x0 * s;
                float vv0 = vIn[inBase + pair];
                float vv1 = vIn[inBase + pair + halfD];
                if (kvIsFP32) {
                    device float* kCache = (device float*)kSlice;
                    device float* vCache = (device float*)vSlice;
                    kCache[kvBase + pair] = y0;
                    kCache[kvBase + pair + halfD] = y1;
                    vCache[kvBase + pair] = vv0;
                    vCache[kvBase + pair + halfD] = vv1;
                    kn[pair] = y0;
                    kn[pair + halfD] = y1;
                    vn[pair] = vv0;
                    vn[pair + halfD] = vv1;
                } else {
                    half hy0 = half(y0);
                    half hy1 = half(y1);
                    half hv0 = half(vv0);
                    half hv1 = half(vv1);
                    device half* kCache = (device half*)kSlice;
                    device half* vCache = (device half*)vSlice;
                    kCache[kvBase + pair] = hy0;
                    kCache[kvBase + pair + halfD] = hy1;
                    vCache[kvBase + pair] = hv0;
                    vCache[kvBase + pair + halfD] = hv1;
                    kn[pair] = float(hy0);
                    kn[pair + halfD] = float(hy1);
                    vn[pair] = float(hv0);
                    vn[pair + halfD] = float(hv1);
                }
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Phase 2: All gqaRatio Q heads in parallel (Q-Norm -> 1D RoPE in TG SRAM -> Online-Softmax SDPA).
    const uint qh = kvh * gqaRatio + sgid;
    threadgroup float* qs = qScratch + sgid * 128u;
    const uint cachedEnd = min(posOffset, kvCapacity);

    for (uint t = 0u; t < seqPerRow; ++t) {
        uint flatRow = batchRowBase + t;
        uint64_t qBase = uint64_t(flatRow) * uint64_t(qStride) + uint64_t(qh * D);

        float sumSq = 0.0f;
        for (uint d = lane; d < D; d += 32u) {
            float v = qIn[qBase + d];
            qs[d] = v;
            sumSq += v * v;
        }
        sumSq = simd_sum(sumSq);
        float invRms = rsqrt(sumSq / float(D) + rmsNormEps);
        for (uint d = lane; d < D; d += 32u) {
            float w = normIsBF16 ? float(((device const bfloat*)qNormW)[d]) : ((device const float*)qNormW)[d];
            qs[d] = qs[d] * invRms * w;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint absPos = posOffset + t;
        for (uint pair = lane; pair < halfD; pair += 32u) {
            float exponent = float(2u * pair) / float(D);
            float invFreq = 1.0f / pow(ropeTheta, exponent);
            float angle = float(absPos) * invFreq;
            float c = cos(angle);
            float s = sin(angle);
            float x0 = qs[pair];
            float x1 = qs[pair + halfD];
            qs[pair] = x0 * c - x1 * s;
            qs[pair + halfD] = x1 * c + x0 * s;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float runningMax = -INFINITY;
        float runningSum = 0.0f;
        if (D == 128u) {
            uint d4 = lane * 4u;
            float4 q4 = float4(qs[d4], qs[d4 + 1u], qs[d4 + 2u], qs[d4 + 3u]);
            float4 acc4 = float4(0.0f);
            for (uint slot = 0u; slot < cachedEnd; ++slot) {
                sdpa_attend_slot_d128(slot, kvStride, kvh, lane, scale, kvIsFP32, kSlice, vSlice, q4, runningMax, runningSum, acc4);
            }
            for (uint lt = 0u; lt <= t; ++lt) {
                if (posOffset + lt < kvCapacity) {
                    threadgroup const float* kn = kNew + lt * 128u;
                    threadgroup const float* vn = vNew + lt * 128u;
                    float4 k4 = float4(kn[d4], kn[d4 + 1u], kn[d4 + 2u], kn[d4 + 3u]);
                    float4 v4 = float4(vn[d4], vn[d4 + 1u], vn[d4 + 2u], vn[d4 + 3u]);
                    float dotVal = simd_sum(dot(q4, k4)) * scale;
                    float newMax = (isnan(dotVal) || dotVal > runningMax) ? dotVal : runningMax;
                    float rescale = (runningMax == -INFINITY && !isnan(newMax)) ? 0.0f : exp(runningMax - newMax);
                    float w = (dotVal == -INFINITY && newMax == -INFINITY) ? 0.0f : exp(dotVal - newMax);
                    acc4 = acc4 * rescale + w * v4;
                    runningSum = runningSum * rescale + w;
                    runningMax = newMax;
                }
            }
            *(device float4*)(sdpaOut + qBase + uint64_t(d4)) = acc4 * (1.0f / runningSum);
        } else {
            float q0 = (lane       < D) ? qs[lane      ] : 0.0f;
            float q1 = (lane + 32u < D) ? qs[lane + 32u] : 0.0f;
            float q2 = (lane + 64u < D) ? qs[lane + 64u] : 0.0f;
            float q3 = (lane + 96u < D) ? qs[lane + 96u] : 0.0f;
            float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;
            for (uint slot = 0u; slot < cachedEnd; ++slot) {
                sdpa_attend_slot(slot, kvStride, kvh, D, lane, scale, kvIsFP32, kSlice, vSlice, q0, q1, q2, q3, runningMax, runningSum, acc0, acc1, acc2, acc3);
            }
            for (uint lt = 0u; lt <= t; ++lt) {
                if (posOffset + lt < kvCapacity) {
                    threadgroup const float* kn = kNew + lt * 128u;
                    threadgroup const float* vn = vNew + lt * 128u;
                    float k0 = (lane       < D) ? kn[lane      ] : 0.0f;
                    float k1 = (lane + 32u < D) ? kn[lane + 32u] : 0.0f;
                    float k2 = (lane + 64u < D) ? kn[lane + 64u] : 0.0f;
                    float k3 = (lane + 96u < D) ? kn[lane + 96u] : 0.0f;
                    float v0 = (lane       < D) ? vn[lane      ] : 0.0f;
                    float v1 = (lane + 32u < D) ? vn[lane + 32u] : 0.0f;
                    float v2 = (lane + 64u < D) ? vn[lane + 64u] : 0.0f;
                    float v3 = (lane + 96u < D) ? vn[lane + 96u] : 0.0f;
                    float dotVal = simd_sum(q0 * k0 + q1 * k1 + q2 * k2 + q3 * k3) * scale;
                    float newMax = (isnan(dotVal) || dotVal > runningMax) ? dotVal : runningMax;
                    float rescale = (runningMax == -INFINITY && !isnan(newMax)) ? 0.0f : exp(runningMax - newMax);
                    float w = (dotVal == -INFINITY && newMax == -INFINITY) ? 0.0f : exp(dotVal - newMax);
                    acc0 = acc0 * rescale + w * v0;
                    acc1 = acc1 * rescale + w * v1;
                    acc2 = acc2 * rescale + w * v2;
                    acc3 = acc3 * rescale + w * v3;
                    runningSum = runningSum * rescale + w;
                    runningMax = newMax;
                }
            }
            float invSum = 1.0f / runningSum;
            if (lane       < D) sdpaOut[qBase + lane      ] = acc0 * invSum;
            if (lane + 32u < D) sdpaOut[qBase + lane + 32u] = acc1 * invSum;
            if (lane + 64u < D) sdpaOut[qBase + lane + 64u] = acc2 * invSum;
            if (lane + 96u < D) sdpaOut[qBase + lane + 96u] = acc3 * invSum;
        }
        if (t + 1u < seqPerRow) {
            simdgroup_barrier(mem_flags::mem_threadgroup);
        }
    }
}

// Grid: (numKVHeads, 1, 1), TG: (32 * gqaRatio, 1, 1), gqaRatio <= 8, seqLen <= 2
kernel void vocello_talker_cp_fused_qk_rope_kv_sdpa_f32(
    device const float* qIn [[buffer(0)]],
    device const float* kIn [[buffer(1)]],
    device const float* vIn [[buffer(2)]],
    device const void* qNormW [[buffer(3)]],
    device const void* kNormW [[buffer(4)]],
    device void* kCacheRaw [[buffer(5)]],
    device void* vCacheRaw [[buffer(6)]],
    device float* sdpaOut [[buffer(7)]],
    constant TalkerCPFusedAttnParams& p [[buffer(8)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (tgid >= p.numKVHeads) return;
    threadgroup float kNew[2 * 128];
    threadgroup float vNew[2 * 128];
    threadgroup float qScratch[8 * 128];

    cp_fused_qk_rope_kv_sdpa_body(
        qIn, kIn, vIn, qNormW, kNormW, kCacheRaw, vCacheRaw, sdpaOut,
        0u, p.seqLen, p.posOffset,
        p.numQHeads, p.numKVHeads, p.headDim, p.kvCapacity,
        p.ropeTheta, p.rmsNormEps, p.scale,
        (p.flags & 1u) != 0u, (p.flags & 4u) != 0u,
        tgid, sgid, lane,
        kNew, vNew, qScratch
    );
}

// Grid: (numKVHeads, 1, batchSize), TG: (32 * gqaRatio, 1, 1), gqaRatio <= 8, seqPerRow <= 2
kernel void vocello_talker_batch_cp_fused_qk_rope_kv_sdpa_f32(
    device const float* qIn [[buffer(0)]],
    device const float* kIn [[buffer(1)]],
    device const float* vIn [[buffer(2)]],
    device const void* qNormW [[buffer(3)]],
    device const void* kNormW [[buffer(4)]],
    device void* kCacheRaw [[buffer(5)]],
    device void* vCacheRaw [[buffer(6)]],
    device float* sdpaOut [[buffer(7)]],
    constant TalkerBatchCPFusedAttnParams& p [[buffer(8)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint kvh = tgid.x;
    uint b = tgid.z;
    if (b >= p.batchSize || kvh >= p.numKVHeads) return;

    const uint D = p.headDim;
    const uint gqaRatio = p.numQHeads / p.numKVHeads;
    const uint batchRowBase = b * p.seqPerRow;

    if ((p.activeMask & (1u << b)) == 0u) {
        const uint qh = kvh * gqaRatio + sgid;
        const uint qStride = p.numQHeads * D;
        for (uint t = 0u; t < p.seqPerRow; ++t) {
            uint64_t qBase = uint64_t(batchRowBase + t) * uint64_t(qStride) + uint64_t(qh * D);
            if (lane       < D) sdpaOut[qBase + lane      ] = 0.0f;
            if (lane + 32u < D) sdpaOut[qBase + lane + 32u] = 0.0f;
            if (lane + 64u < D) sdpaOut[qBase + lane + 64u] = 0.0f;
            if (lane + 96u < D) sdpaOut[qBase + lane + 96u] = 0.0f;
        }
        return;
    }

    const bool kvIsFP32 = (p.flags & 4u) != 0u;
    const uint kvStride = p.numKVHeads * D;
    const uint64_t kvElemBytes = kvIsFP32 ? 4ULL : 2ULL;
    const uint64_t kvBatchByteOffset = uint64_t(b) * uint64_t(p.kvCapacity) * uint64_t(kvStride) * kvElemBytes;
    device void* kSlice = ((device uint8_t*)kCacheRaw) + kvBatchByteOffset;
    device void* vSlice = ((device uint8_t*)vCacheRaw) + kvBatchByteOffset;

    threadgroup float kNew[2 * 128];
    threadgroup float vNew[2 * 128];
    threadgroup float qScratch[8 * 128];

    cp_fused_qk_rope_kv_sdpa_body(
        qIn, kIn, vIn, qNormW, kNormW, kSlice, vSlice, sdpaOut,
        batchRowBase, p.seqPerRow, p.posOffsets[b],
        p.numQHeads, p.numKVHeads, D, p.kvCapacity,
        p.ropeTheta, p.rmsNormEps, p.scale,
        (p.flags & 1u) != 0u, kvIsFP32,
        kvh, sgid, lane,
        kNew, vNew, qScratch
    );
}

inline void cp_embed_row_coop(
    int32_t tok,
    device const void* embedTable,
    device float* embedOut,
    uint64_t dstBase,
    uint dim,
    uint vocabSize,
    bool isF32,
    uint tid
) {
    if (tok < 0 || uint(tok) >= vocabSize) {
        for (uint d = tid; d < dim; d += 256u) {
            embedOut[dstBase + d] = NAN;
        }
        return;
    }
    if (isF32) {
        device const float* src = ((device const float*)embedTable) + uint64_t(tok) * uint64_t(dim);
        for (uint d = tid; d < dim; d += 256u) {
            embedOut[dstBase + d] = src[d];
        }
    } else {
        device const bfloat* src = ((device const bfloat*)embedTable) + uint64_t(tok) * uint64_t(dim);
        for (uint d = tid; d < dim; d += 256u) {
            embedOut[dstBase + d] = float(src[d]);
        }
    }
}

// Fused CP Sample + Next-Pass Codec Embedding Lookup (B=1).
// Grid: (1, 1, 1), TG: (256, 1, 1)
kernel void vocello_talker_cp_sample_and_embed_f32(
    device const float* logits [[buffer(0)]],
    device uint8_t* seenMask [[buffer(1)]],
    device int32_t* outCodes [[buffer(2)]],
    device float* outIntrospect [[buffer(3)]],
    constant TalkerSampleParams& p [[buffer(4)]],
    device const void* embedTable [[buffer(5)]],
    device float* embedOut [[buffer(6)]],
    constant TalkerCPSampleEmbedParams& ep [[buffer(7)]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    threadgroup float tgLogits[4096];
    threadgroup float sgFloat[8];
    threadgroup uint sgUint[8];
    threadgroup uint anyNonFiniteShared;
    threadgroup float sharedScalars[2];
    threadgroup float tVals[256];
    threadgroup uint tIdxs[256];

    talker_sample_and_introspect_body(
        logits, seenMask, outCodes, outIntrospect, p,
        tgLogits, sgFloat, sgUint, anyNonFiniteShared, sharedScalars, tVals, tIdxs,
        tid, sgid, lane
    );
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    int32_t tok = outCodes[p.outCodeOffset];
    cp_embed_row_coop(tok, embedTable, embedOut, 0ULL, ep.dim, ep.vocabSize, ep.isF32 != 0u, tid);
}

// Exact Code Predictor top-50 specialization. Require one 256-thread group, 8 SIMD groups,
// V=2048, no suppression, repetition, EOS, introspection or secondary filters.
// Words below use the same keys as the general sampler, including signed zero.
inline uint talker_cp_top50(
    device const float* logits,
    device int32_t* outCodes,
    TalkerSampleParams p,
    threadgroup float* weights,
    threadgroup atomic_uint* bins,
    threadgroup uint* counts,
    threadgroup float* reductions,
    threadgroup uint* positiveMasks,
    uint tid, uint sgid, uint lane
) {
    if (p.vocabSize != 2048u || p.codecVocabSize != 2048u || p.flags != 0u ||
        p.eosTokenId != 0xffffffffu || p.topK != 50u || !(p.temperature > 0.0f) ||
        p.topP != 1.0f || p.minP != 0.0f || p.repetitionPenalty != 1.0f) {
        if (tid == 0u) outCodes[p.outCodeOffset] = -1;
        return 0u;
    }

    // Histogram stripes and mask words are indexed by SIMD membership.
    // The max and weight reductions must use tid just like the general path.
    const uint slot = sgid * 32u + lane;
    float localMax = -INFINITY;
    uint population = 0u;
    uint keys[8];
    float invTemp = 1.0f / p.temperature;
    for (uint j = 0u; j < 8u; ++j) {
        uint i = tid + j * 256u;
        float raw = logits[i];
        float v = (p.temperature == 1.0f) ? raw : raw * invTemp;
        // One malformed raw value invalidates the whole row. Ignore -Inf
        // produced by temperature overflow exactly as the general filter does.
        population += isfinite(raw) ? uint(isfinite(v)) : 65536u;
        localMax = max(localMax, v);
        weights[i] = v;
        keys[j] = isfinite(v) ? talker_float_to_ordered_u32(v) : 0u;
    }
    population = simd_sum(population);
    localMax = simd_max(localMax);
    if (lane == 0u) {
        counts[sgid] = population;
        reductions[sgid] = localMax;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint finite = counts[0];
    float top = reductions[0];
    for (uint g = 1u; g < 8u; ++g) {
        finite += counts[g];
        top = max(top, reductions[g]);
    }
    if (finite > 2048u || finite == 0u || !isfinite(top)) {
        if (tid == 0u) outCodes[p.outCodeOffset] = -1;
        return 0u;
    }

    // Most significant nibble first. Stripe each bucket across 16 counters.
    // Each SIMD group totals two adjacent buckets using 16-bit halves. With
    // 2048 elements neither a half carry nor a 32-bit sum overflow is possible.
    uint rank = min(50u, finite);
    uint threshold = 0u;
    uint mask = 0u;
    for (int shift = 28; shift >= 0; shift -= 4) {
        atomic_store_explicit(bins + slot, 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint j = 0u; j < 8u; ++j) {
            uint key = keys[j];
            if (key != 0u && (key & mask) == threshold) {
                uint digit = (key >> shift) & 15u;
                atomic_fetch_add_explicit(bins + digit * 16u + (slot & 15u), 1u, memory_order_relaxed);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint count = atomic_load_explicit(bins + slot, memory_order_relaxed);
        uint pair = simd_sum(count << (lane & 16u));
        if (lane == 0u) counts[sgid] = pair;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane == 0u) {
            for (int digit = 15; digit >= 0; --digit) {
                uint size = (counts[digit >> 1] >> ((digit & 1) * 16)) & 65535u;
                if (rank <= size) {
                    threshold |= uint(digit) << shift;
                    break;
                }
                rank -= size;
            }
        }
        threshold = simd_broadcast_first(threshold);
        mask |= 15u << shift;
        // Finish reads of this pass before another group clears its stripe.
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // Do not compact the sum. Preserve the exact 256-way traversal, the
    // existing SIMD sum tree and ascending group and token order.
    float fSum = 0.0f;
    for (uint j = 0u; j < 8u; ++j) {
        uint i = tid + j * 256u;
        float w = keys[j] >= threshold ? exp(weights[i] - top) : 0.0f;
        weights[i] = w;
        fSum += w;
    }
    fSum = simd_sum(fSum);
    if (lane == 0u) reductions[sgid] = fSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // Read completed weights in token order even when lane != tid % 32.
    for (uint j = 0u; j < 8u; ++j) {
        uint i = slot + j * 256u;
        uint bits = simd_or(weights[i] > 0.0f ? (1u << lane) : 0u);
        if (lane == 0u) positiveMasks[i / 32u] = bits;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float total = 0.0f;
        for (uint i = 0; i < 8u; ++i) total += reductions[i];
        int32_t chosen = -1;
        if (total > 0.0f && isfinite(total)) {
            uint4 rnd = talker_philox4x32_10(
                uint4(p.stepCounter, p.codebookIndex, 0u, 0u), uint2(p.seedLo, p.seedHi)
            );
            float u = (float(rnd.x >> 9) + 0.5f) * (1.0f / 8388608.0f);
            float target = u * total;
            float acc = 0.0f;
            int32_t last = -1;
            for (uint word = 0u; word < 64u && chosen < 0; ++word) {
                uint bits = positiveMasks[word];
                while (bits) {
                    uint i = 32u * word + ctz(bits);
                    last = int32_t(i);
                    acc += weights[i];
                    if (acc >= target) {
                        chosen = last;
                        break;
                    }
                    bits &= bits - 1u;
                }
            }
            if (chosen < 0) chosen = last;
        }
        outCodes[p.outCodeOffset] = chosen;
    }
    return threshold;
}

kernel void vocello_talker_cp_top50_and_embed_f32(
    device const float* logits [[buffer(0)]],
    device int32_t* outCodes [[buffer(2)]],
    constant TalkerSampleParams& p [[buffer(4)]],
    device const void* embedTable [[buffer(5)]],
    device float* embedOut [[buffer(6)]],
    constant TalkerCPSampleEmbedParams& ep [[buffer(7)]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    threadgroup float weights[2048];
    threadgroup atomic_uint bins[256];
    threadgroup uint counts[8];
    threadgroup float reductions[8];
    threadgroup uint positiveMasks[64];
    talker_cp_top50(logits, outCodes, p, weights, bins, counts, reductions, positiveMasks, tid, sgid, lane);
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    cp_embed_row_coop(outCodes[p.outCodeOffset], embedTable, embedOut, 0ULL, ep.dim, ep.vocabSize, ep.isF32 != 0u, tid);
}

kernel void vocello_talker_cp_top50_f32(
    device const float* logits [[buffer(0)]],
    device int32_t* outCodes [[buffer(2)]],
    constant TalkerSampleParams& p [[buffer(4)]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    threadgroup float weights[2048];
    threadgroup atomic_uint bins[256];
    threadgroup uint counts[8];
    threadgroup float reductions[8];
    threadgroup uint positiveMasks[64];
    talker_cp_top50(logits, outCodes, p, weights, bins, counts, reductions, positiveMasks, tid, sgid, lane);
}

// Fused Batched CP Sample + Next-Pass Codec Embedding Lookup (B=1..4).
// Grid: (activeSpan, 1, 1), TG: (256, 1, 1)
kernel void vocello_talker_batch_cp_sample_and_embed_f32(
    device const float* logits [[buffer(0)]],
    device uint8_t* seenMasks [[buffer(1)]],
    device int32_t* outCodes [[buffer(2)]],
    device float* outIntrospect [[buffer(3)]],
    device const uint8_t* paramsSlots [[buffer(4)]],
    constant TalkerBatchSampleMeta& meta [[buffer(5)]],
    device const void* embedTable [[buffer(6)]],
    device float* embedOut [[buffer(7)]],
    constant TalkerCPSampleEmbedParams& ep [[buffer(8)]],
    uint b [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (b >= meta.batchSize) return;
    TalkerSampleParams p = *(device const TalkerSampleParams*)(paramsSlots + uint64_t(b) * 64u);
    device int32_t* rowCodes = outCodes + uint64_t(b) * uint64_t(meta.codeGroupStride);
    device float* rowIntrospect = outIntrospect + uint64_t(b) * 2u;
    uint64_t dstBase = uint64_t(b) * uint64_t(ep.dim);

    if ((meta.activeMask & (1u << b)) == 0u) {
        if (tid == 0u) {
            rowCodes[p.outCodeOffset] = 0;
            if ((p.flags & 16u) != 0u) {
                rowIntrospect[0] = 0.0f;
                rowIntrospect[1] = 0.0f;
            }
        }
        cp_embed_row_coop(0, embedTable, embedOut, dstBase, ep.dim, ep.vocabSize, ep.isF32 != 0u, tid);
        return;
    }

    threadgroup float tgLogits[4096];
    threadgroup float sgFloat[8];
    threadgroup uint sgUint[8];
    threadgroup uint anyNonFiniteShared;
    threadgroup float sharedScalars[2];
    threadgroup float tVals[256];
    threadgroup uint tIdxs[256];

    talker_sample_and_introspect_body(
        logits + uint64_t(b) * uint64_t(p.vocabSize),
        seenMasks + uint64_t(b) * uint64_t(meta.seenMaskStride),
        rowCodes,
        rowIntrospect,
        p,
        tgLogits, sgFloat, sgUint, anyNonFiniteShared, sharedScalars, tVals, tIdxs,
        tid, sgid, lane
    );
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    int32_t tok = rowCodes[p.outCodeOffset];
    cp_embed_row_coop(tok, embedTable, embedOut, dstBase, ep.dim, ep.vocabSize, ep.isF32 != 0u, tid);
}
