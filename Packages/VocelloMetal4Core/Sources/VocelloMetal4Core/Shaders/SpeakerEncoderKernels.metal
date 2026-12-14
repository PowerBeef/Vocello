#include <metal_stdlib>
#include <metal_simdgroup_matrix>
using namespace metal;

// ---------------------------------------------------------------------------
// Qwen3-TTS ECAPA-TDNN Speaker Encoder Metal 4 Kernels
//
// Weights are read zero-copy in native BF16 directly from MAP_SHARED
// model.safetensors (losslessly promoted to strict IEEE FP32 in registers /
// threadgroup memory). All activations stay channels-last [T, C] in strict
// IEEE FP32 with zero transpose passes and zero TF32 drift.
// ---------------------------------------------------------------------------

struct EcapaConv1dParams {
    uint32_t inLen;
    uint32_t outLen;
    uint32_t inChannels;
    uint32_t outChannels;
    uint32_t kernelSize;
    uint32_t dilation;
    uint32_t clampedPad;
    uint32_t inChannelStride;
    uint32_t inChannelOffset;
    uint32_t outChannelStride;
    uint32_t outChannelOffset;
    uint32_t flags; // bit 0: ReLU, bit 1: Tanh (after ReLU if both set), bit 2: ASP view
};

struct EcapaSliceParams {
    uint32_t frames;
    uint32_t width;
    uint32_t srcAStride;
    uint32_t srcAOffset;
    uint32_t srcBStride;
    uint32_t srcBOffset;
    uint32_t dstStride;
    uint32_t dstOffset;
};

struct EcapaLinearParams {
    uint32_t inFeatures;
    uint32_t outFeatures;
    uint32_t activation; // 0: none, 1: ReLU, 2: Sigmoid
};

struct EcapaSEResidualParams {
    uint32_t frames;
    uint32_t channels;
    uint32_t concatStride;
    uint32_t concatOffset;
};

struct EcapaASPParams {
    uint32_t frames;
    uint32_t channels;
    float eps;
};

inline float vocello_ecapa_sigmoid(float x) {
    if (x >= 0.0f) {
        float e = exp(-x);
        return 1.0f / (1.0f + e);
    }
    float e = exp(x);
    return e / (1.0f + e);
}

inline float vocello_ecapa_tanh(float x) {
    if (x > 20.0f) return 1.0f;
    if (x < -20.0f) return -1.0f;
    return tanh(x);
}

// ---------------------------------------------------------------------------
// 1. Tiled Strict-FP32 simdgroup_float8x8 Conv1d with fused reflectPad1D,
//    strided channel slice I/O (zero Res2Net split/concat), and BF16 weights.
// ---------------------------------------------------------------------------
kernel void vocello_ecapa_conv1d_tiled_f32_bf16(
    device const float* x [[buffer(0)]],
    device const bfloat* weight [[buffer(1)]],
    device const bfloat* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant EcapaConv1dParams& p [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 32u;
    const uint tBase = tgid.y * 32u;
    const uint cIn = p.inChannels;
    const uint K = p.kernelSize;
    const bool applyRelu = (p.flags & 1u) != 0u;
    const bool applyTanh = (p.flags & 2u) != 0u;
    // ASP alone presents logical [T, 3C] rows over physical [T+2, C].
    // Channel C starts the shared mean. Channel 2C starts the shared std.
    // The host requires C % 4 == 0 so a float4 never straddles a segment.
    const uint statisticsStart = (p.flags & 4u) ? p.inChannelStride : cIn;
    const uint64_t statisticsBase = uint64_t(p.inLen - 1u) * uint64_t(p.inChannelStride);

    threadgroup float xTile[32 * 16];
    threadgroup float wTile[16 * 32];
    threadgroup float outTile[32 * 32];

    simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const uint sgRow = (sgid >> 1) * 16u;
    const uint sgCol = (sgid & 1u) * 16u;

    const uint loadRow = tid >> 2;          // 0..31
    const uint loadCol4 = (tid & 3u) << 2;  // 0, 4, 8, 12
    const uint tOutLoad = tBase + loadRow;
    const uint coLoad = coBase + loadRow;
    const bool wValid = (coLoad < p.outChannels);

    for (uint k = 0; k < K; ++k) {
        // Exact reflectPad1D indexing matching Qwen3TTSSpeakerEncoder.reflectPad1D.
        int tIn = int(tOutLoad) + int(k) * int(p.dilation) - int(p.clampedPad);
        if (tIn < 0) {
            tIn = -tIn;
        } else if (tIn >= int(p.inLen)) {
            tIn = 2 * (int(p.inLen) - 1) - tIn;
        }
        bool xValid = (tOutLoad < p.outLen) && (tIn >= 0) && (tIn < int(p.inLen));
        uint64_t xRowBase = xValid
            ? (uint64_t(tIn) * uint64_t(p.inChannelStride) + uint64_t(p.inChannelOffset))
            : 0ULL;
        uint64_t wRowBase = wValid
            ? ((uint64_t(coLoad) * uint64_t(K) + uint64_t(k)) * uint64_t(cIn))
            : 0ULL;

        for (uint ciBase = 0; ciBase < cIn; ciBase += 16u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + loadCol4;
            uint xIdx = loadRow * 16u + loadCol4;
            uint64_t base = ci >= statisticsStart ? statisticsBase : xRowBase;
            if (xValid && ci + 3u < cIn && ((base & 3ULL) == 0ULL)) {
                float4 xv = *(device const float4*)(x + base + uint64_t(ci));
                xTile[xIdx + 0u] = xv.x;
                xTile[xIdx + 1u] = xv.y;
                xTile[xIdx + 2u] = xv.z;
                xTile[xIdx + 3u] = xv.w;
            } else {
                for (uint u = 0; u < 4u; ++u) {
                    xTile[xIdx + u] = (xValid && (ci + u) < cIn)
                        ? x[base + uint64_t(ci + u)]
                        : 0.0f;
                }
            }

            if (wValid && ci + 3u < cIn && ((wRowBase & 3ULL) == 0ULL)) {
                bfloat4 wv = *(device const bfloat4*)(weight + wRowBase + uint64_t(ci));
                wTile[(loadCol4 + 0u) * 32u + loadRow] = float(wv.x);
                wTile[(loadCol4 + 1u) * 32u + loadRow] = float(wv.y);
                wTile[(loadCol4 + 2u) * 32u + loadRow] = float(wv.z);
                wTile[(loadCol4 + 3u) * 32u + loadRow] = float(wv.w);
            } else {
                for (uint u = 0; u < 4u; ++u) {
                    wTile[(loadCol4 + u) * 32u + loadRow] = (wValid && (ci + u) < cIn)
                        ? float(weight[wRowBase + uint64_t(ci + u)])
                        : 0.0f;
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
            float val = outTile[idx] + float(bias[co]);
            if (applyRelu) {
                // NaN-preserving ReLU (IEEE fmax(NaN, 0) would silently erase NaN under mathMode=.safe).
                val = (val < 0.0f) ? 0.0f : val;
            }
            if (applyTanh) {
                val = vocello_ecapa_tanh(val);
            }
            uint64_t outIdx = uint64_t(tOut) * uint64_t(p.outChannelStride)
                + uint64_t(p.outChannelOffset)
                + uint64_t(co);
            y[outIdx] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 2. Res2Net channel-slice copy and add helpers
// ---------------------------------------------------------------------------
kernel void vocello_ecapa_copy_slice_f32(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant EcapaSliceParams& p [[buffer(2)]],
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(p.frames) * uint64_t(p.width);
    if (uint64_t(tid) >= total) return;
    uint t = tid / p.width;
    uint c = tid - t * p.width;
    dst[uint64_t(t) * uint64_t(p.dstStride) + uint64_t(p.dstOffset + c)] =
        src[uint64_t(t) * uint64_t(p.srcAStride) + uint64_t(p.srcAOffset + c)];
}

kernel void vocello_ecapa_add_slices_f32(
    device const float* srcA [[buffer(0)]],
    device const float* srcB [[buffer(1)]],
    device float* dst [[buffer(2)]],
    constant EcapaSliceParams& p [[buffer(3)]],
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(p.frames) * uint64_t(p.width);
    if (uint64_t(tid) >= total) return;
    uint t = tid / p.width;
    uint c = tid - t * p.width;
    float a = srcA[uint64_t(t) * uint64_t(p.srcAStride) + uint64_t(p.srcAOffset + c)];
    float b = srcB[uint64_t(t) * uint64_t(p.srcBStride) + uint64_t(p.srcBOffset + c)];
    dst[uint64_t(t) * uint64_t(p.dstStride) + uint64_t(p.dstOffset + c)] = a + b;
}

// ---------------------------------------------------------------------------
// 3. Squeeze-and-Excitation temporal mean, BF16 GEMV (also used for final FC),
//    and fused scale + residual + MFA concat write.
// ---------------------------------------------------------------------------
kernel void vocello_ecapa_temporal_mean_f32(
    device const float* x [[buffer(0)]],
    device float* meanOut [[buffer(1)]],
    constant EcapaASPParams& p [[buffer(2)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint c = tgid;
    if (c >= p.channels) return;

    float sum = 0.0f;
    for (uint t = tid; t < p.frames; t += 256u) {
        sum += x[uint64_t(t) * uint64_t(p.channels) + uint64_t(c)];
    }
    sum = simd_sum(sum);
    threadgroup float partial[8];
    if (lane == 0u) partial[sgid] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float total = 0.0f;
        for (uint i = 0; i < 8u; ++i) total += partial[i];
        meanOut[c] = total / float(p.frames);
    }
}

kernel void vocello_ecapa_linear_gemv_f32_bf16(
    device const float* x [[buffer(0)]],
    device const bfloat* weight [[buffer(1)]],
    device const bfloat* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant EcapaLinearParams& p [[buffer(4)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint co = tgid * 4u + sgid;
    if (co >= p.outFeatures) return;

    uint inF = p.inFeatures;
    uint64_t wRowBase = uint64_t(co) * uint64_t(inF);
    float acc = 0.0f;
    if ((inF & 3u) == 0u) {
        uint inF4 = inF >> 2;
        device const float4* x4 = (device const float4*)x;
        device const bfloat4* w4 = (device const bfloat4*)(weight + wRowBase);
        for (uint i = lane; i < inF4; i += 32u) {
            acc += dot(x4[i], float4(w4[i]));
        }
    } else {
        device const bfloat* wRow = weight + wRowBase;
        for (uint i = lane; i < inF; i += 32u) {
            acc += x[i] * float(wRow[i]);
        }
    }
    acc = simd_sum(acc);
    if (lane == 0u) {
        float val = acc + float(bias[co]);
        if (p.activation == 1u) {
            val = (val < 0.0f) ? 0.0f : val;
        } else if (p.activation == 2u) {
            val = vocello_ecapa_sigmoid(val);
        }
        y[co] = val;
    }
}

kernel void vocello_ecapa_se_scale_residual_concat_f32(
    device const float* x [[buffer(0)]],
    device const float* seGate [[buffer(1)]],
    device const float* residual [[buffer(2)]],
    device float* nextOut [[buffer(3)]],
    device float* concatOut [[buffer(4)]],
    constant EcapaSEResidualParams& p [[buffer(5)]],
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(p.frames) * uint64_t(p.channels);
    if (uint64_t(tid) >= total) return;
    uint t = tid / p.channels;
    uint c = tid - t * p.channels;
    float val = x[tid] * seGate[c] + residual[tid];
    nextOut[tid] = val;
    concatOut[uint64_t(t) * uint64_t(p.concatStride) + uint64_t(p.concatOffset + c)] = val;
}

// ---------------------------------------------------------------------------
// 4. Attentive Statistics Pooling (exact two-pass mean/std + stable softmax)
// ---------------------------------------------------------------------------
kernel void vocello_ecapa_asp_mean_std_f32(
    device const float* x [[buffer(0)]],
    device float* meanOut [[buffer(1)]],
    device float* stdOut [[buffer(2)]],
    constant EcapaASPParams& p [[buffer(3)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint c = tgid;
    if (c >= p.channels) return;
    threadgroup float partial[8];
    threadgroup float sharedMean[1];

    float sum = 0.0f;
    for (uint t = tid; t < p.frames; t += 256u) {
        sum += x[uint64_t(t) * uint64_t(p.channels) + uint64_t(c)];
    }
    sum = simd_sum(sum);
    if (lane == 0u) partial[sgid] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float total = 0.0f;
        for (uint i = 0; i < 8u; ++i) total += partial[i];
        sharedMean[0] = total / float(p.frames);
        meanOut[c] = sharedMean[0];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float m = sharedMean[0];
    float varSum = 0.0f;
    for (uint t = tid; t < p.frames; t += 256u) {
        float d = x[uint64_t(t) * uint64_t(p.channels) + uint64_t(c)] - m;
        varSum += d * d;
    }
    varSum = simd_sum(varSum);
    if (lane == 0u) partial[sgid] = varSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float totalVar = 0.0f;
        for (uint i = 0; i < 8u; ++i) totalVar += partial[i];
        stdOut[c] = sqrt(totalVar / float(p.frames) + p.eps);
    }
}

kernel void vocello_ecapa_asp_build_input_f32(
    device const float* x [[buffer(0)]],
    device const float* meanVec [[buffer(1)]],
    device const float* stdVec [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant EcapaASPParams& p [[buffer(4)]],
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(p.frames) * uint64_t(p.channels);
    if (uint64_t(tid) >= total) return;
    uint t = tid / p.channels;
    uint c = tid - t * p.channels;
    uint64_t dstBase = uint64_t(t) * (3ULL * uint64_t(p.channels));
    out[dstBase + uint64_t(c)] = x[tid];
    out[dstBase + uint64_t(p.channels) + uint64_t(c)] = meanVec[c];
    out[dstBase + 2ULL * uint64_t(p.channels) + uint64_t(c)] = stdVec[c];
}

kernel void vocello_ecapa_asp_pool_f32(
    device const float* x [[buffer(0)]],
    device const float* attnLogits [[buffer(1)]],
    device float* pooledOut [[buffer(2)]], // [2 * channels]
    constant EcapaASPParams& p [[buffer(3)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint c = tgid;
    if (c >= p.channels) return;
    threadgroup float partial[8];
    threadgroup float partial2[8];
    threadgroup float sharedMax[1];
    threadgroup float sharedSumExp[1];
    threadgroup float sharedMeanOut[1];

    // Pass 1: max logit across frames for numerically stable softmax (NaN-preserving).
    float localMax = -INFINITY;
    bool localSawNaN = false;
    for (uint t = tid; t < p.frames; t += 256u) {
        float v = attnLogits[uint64_t(t) * uint64_t(p.channels) + uint64_t(c)];
        if (isnan(v)) {
            localSawNaN = true;
        } else if (v > localMax) {
            localMax = v;
        }
    }
    localMax = simd_max(localMax);
    if (simd_any(localSawNaN)) {
        localMax = NAN;
    }
    if (lane == 0u) partial[sgid] = localMax;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float m = partial[0];
        for (uint i = 1; i < 8u; ++i) {
            float pi = partial[i];
            if (isnan(m) || isnan(pi)) {
                m = NAN;
            } else if (pi > m) {
                m = pi;
            }
        }
        sharedMax[0] = m;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Pass 2: sum(exp(logit - max)) and weighted sum of x.
    float mVal = sharedMax[0];
    float localExp = 0.0f;
    float localWeighted = 0.0f;
    for (uint t = tid; t < p.frames; t += 256u) {
        uint64_t idx = uint64_t(t) * uint64_t(p.channels) + uint64_t(c);
        float w = exp(attnLogits[idx] - mVal);
        localExp += w;
        localWeighted += w * x[idx];
    }
    localExp = simd_sum(localExp);
    localWeighted = simd_sum(localWeighted);
    if (lane == 0u) {
        partial[sgid] = localExp;
        partial2[sgid] = localWeighted;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float sumE = 0.0f;
        float sumW = 0.0f;
        for (uint i = 0; i < 8u; ++i) {
            sumE += partial[i];
            sumW += partial2[i];
        }
        sharedSumExp[0] = sumE;
        sharedMeanOut[0] = sumW / sumE;
        pooledOut[c] = sharedMeanOut[0];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Pass 3: weighted variance around weighted mean -> sqrt(max(var, eps)).
    float invSumE = 1.0f / sharedSumExp[0];
    float meanOut = sharedMeanOut[0];
    float localVar = 0.0f;
    for (uint t = tid; t < p.frames; t += 256u) {
        uint64_t idx = uint64_t(t) * uint64_t(p.channels) + uint64_t(c);
        float alpha = exp(attnLogits[idx] - mVal) * invSumE;
        float d = x[idx] - meanOut;
        localVar += alpha * d * d;
    }
    localVar = simd_sum(localVar);
    if (lane == 0u) partial[sgid] = localVar;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        float totalVar = 0.0f;
        for (uint i = 0; i < 8u; ++i) totalVar += partial[i];
        float clampedVar = (totalVar < p.eps) ? p.eps : totalVar;
        pooledOut[p.channels + c] = sqrt(clampedVar);
    }
}
