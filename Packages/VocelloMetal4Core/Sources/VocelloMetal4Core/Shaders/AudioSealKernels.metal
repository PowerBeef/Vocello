#include <metal_stdlib>
#include <metal_simdgroup_matrix>
using namespace metal;

// ---------------------------------------------------------------------------
// AudioSeal SEANet & SkipLSTM Metal 4 Kernels
//
// Weights are stored in 256B-aligned FP16 buffers (losslessly promoted to
// strict IEEE FP32 inside registers/threadgroup memory on read) so the
// resident model footprint stays at ~29.4 MB with zero per-take reload.
// All activations are channels-last [T, C] in strict IEEE FP32 (zero TF32).
// ---------------------------------------------------------------------------

struct Conv1dParams {
    uint32_t inLen;
    uint32_t outLen;
    uint32_t inChannels;
    uint32_t outChannels;
    uint32_t kernelSize;
    uint32_t stride;
    uint32_t dilation;
    uint32_t padLeft;
    uint32_t flags; // bit 0: apply ELU to input, bit 1: add residual buffer to output
};

struct ConvTranspose1dParams {
    uint32_t inLen;
    uint32_t outLen;
    uint32_t inChannels;
    uint32_t outChannels;
    uint32_t kernelSize;
    uint32_t stride;
    uint32_t padLeft;
    uint32_t flags; // bit 0: apply ELU to input
};

struct LSTMProjectParams {
    uint32_t frames;
    uint32_t hidden; // 512
};

struct LSTMStepParams {
    uint32_t frameIndex;
    uint32_t hidden; // 512
};

inline float vocello_elu(float x) {
    if (x > 0.0f) return x;
    if (abs(x) < 1e-4f) {
        return x + 0.5f * x * x + (1.0f / 6.0f) * x * x * x;
    }
    return exp(x) - 1.0f;
}

inline float vocello_sigmoid(float x) {
    if (x >= 0.0f) {
        float e = exp(-x);
        return 1.0f / (1.0f + e);
    }
    float e = exp(x);
    return e / (1.0f + e);
}

inline float vocello_tanh(float x) {
    if (x > 20.0f) return 1.0f;
    if (x < -20.0f) return -1.0f;
    return tanh(x);
}

// ---------------------------------------------------------------------------
// 1A. StreamableConv1d (1D-grid fallback for small cIn or outChannels, e.g. 1)
//     100% lane occupancy even when outChannels == 1 (decoder.model.15).
// ---------------------------------------------------------------------------
kernel void vocello_audioseal_conv1d_f32_w16(
    device const float* x [[buffer(0)]],
    device const half* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant Conv1dParams& p [[buffer(5)]],
    uint tid [[thread_position_in_grid]]
) {
    uint64_t total = uint64_t(p.outLen) * uint64_t(p.outChannels);
    if (uint64_t(tid) >= total) return;

    uint tOut = tid / p.outChannels;
    uint co = tid - tOut * p.outChannels;

    const bool preElu = (p.flags & 1u) != 0u;
    const bool addRes = (p.flags & 2u) != 0u;
    const uint cIn = p.inChannels;
    const uint K = p.kernelSize;

    float acc = bias[co];
    device const half* wOut = weight + uint64_t(co) * uint64_t(K) * uint64_t(cIn);

    if ((cIn & 3u) == 0u) {
        uint cIn4 = cIn >> 2;
        for (uint k = 0; k < K; ++k) {
            int tIn = int(tOut) * int(p.stride) + int(k) * int(p.dilation) - int(p.padLeft);
            if (tIn >= 0 && tIn < int(p.inLen)) {
                device const float4* x4 = (device const float4*)(x + uint64_t(tIn) * uint64_t(cIn));
                device const half4* w4 = (device const half4*)(wOut + uint64_t(k) * uint64_t(cIn));
                for (uint i = 0; i < cIn4; ++i) {
                    float4 xv = x4[i];
                    if (preElu) {
                        xv = float4(
                            vocello_elu(xv.x),
                            vocello_elu(xv.y),
                            vocello_elu(xv.z),
                            vocello_elu(xv.w)
                        );
                    }
                    acc += dot(xv, float4(w4[i]));
                }
            }
        }
    } else {
        for (uint k = 0; k < K; ++k) {
            int tIn = int(tOut) * int(p.stride) + int(k) * int(p.dilation) - int(p.padLeft);
            if (tIn >= 0 && tIn < int(p.inLen)) {
                device const float* xRow = x + uint64_t(tIn) * uint64_t(cIn);
                device const half* wRow = wOut + uint64_t(k) * uint64_t(cIn);
                for (uint ci = 0; ci < cIn; ++ci) {
                    float xv = xRow[ci];
                    if (preElu) xv = vocello_elu(xv);
                    acc += xv * float(wRow[ci]);
                }
            }
        }
    }

    uint64_t outIdx = uint64_t(tid);
    if (addRes) {
        acc += residual[outIdx];
    }
    y[outIdx] = acc;
}

// ---------------------------------------------------------------------------
// 1B. Tiled Strict-FP32 simdgroup_float8x8 StreamableConv1d (32x32 output tile)
//     Requires (cIn & 3) == 0 && cIn >= 16 && outChannels >= 16.
//     32x activation/weight reuse and 32x fewer ELU evaluations.
// ---------------------------------------------------------------------------
kernel void vocello_audioseal_conv1d_tiled_f32_w16(
    device const float* x [[buffer(0)]],
    device const half* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    device const float* residual [[buffer(4)]],
    constant Conv1dParams& p [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 32u;
    const uint tBase = tgid.y * 32u;
    const bool preElu = (p.flags & 1u) != 0u;
    const bool addRes = (p.flags & 2u) != 0u;
    const uint cIn = p.inChannels;
    const uint K = p.kernelSize;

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

    for (uint k = 0; k < K; ++k) {
        int tIn = int(tOutLoad) * int(p.stride) + int(k) * int(p.dilation) - int(p.padLeft);
        bool xValid = (tOutLoad < p.outLen) && (tIn >= 0) && (tIn < int(p.inLen));
        uint64_t xRowBase = xValid ? (uint64_t(tIn) * uint64_t(cIn)) : 0ULL;
        bool wValid = (coLoad < p.outChannels);
        uint64_t wRowBase = wValid ? ((uint64_t(coLoad) * uint64_t(K) + uint64_t(k)) * uint64_t(cIn)) : 0ULL;

        for (uint ciBase = 0; ciBase < cIn; ciBase += 16u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + loadCol4;
            if (xValid && ci < cIn) {
                float4 xv = *(device const float4*)(x + xRowBase + uint64_t(ci));
                if (preElu) {
                    xv = float4(
                        vocello_elu(xv.x),
                        vocello_elu(xv.y),
                        vocello_elu(xv.z),
                        vocello_elu(xv.w)
                    );
                }
                uint xIdx = loadRow * 16u + loadCol4;
                xTile[xIdx + 0u] = xv.x;
                xTile[xIdx + 1u] = xv.y;
                xTile[xIdx + 2u] = xv.z;
                xTile[xIdx + 3u] = xv.w;
            } else {
                uint xIdx = loadRow * 16u + loadCol4;
                xTile[xIdx + 0u] = 0.0f;
                xTile[xIdx + 1u] = 0.0f;
                xTile[xIdx + 2u] = 0.0f;
                xTile[xIdx + 3u] = 0.0f;
            }

            if (wValid && ci < cIn) {
                half4 wv = *(device const half4*)(weight + wRowBase + uint64_t(ci));
                wTile[(loadCol4 + 0u) * 32u + loadRow] = float(wv.x);
                wTile[(loadCol4 + 1u) * 32u + loadRow] = float(wv.y);
                wTile[(loadCol4 + 2u) * 32u + loadRow] = float(wv.z);
                wTile[(loadCol4 + 3u) * 32u + loadRow] = float(wv.w);
            } else {
                wTile[(loadCol4 + 0u) * 32u + loadRow] = 0.0f;
                wTile[(loadCol4 + 1u) * 32u + loadRow] = 0.0f;
                wTile[(loadCol4 + 2u) * 32u + loadRow] = 0.0f;
                wTile[(loadCol4 + 3u) * 32u + loadRow] = 0.0f;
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
            float val = outTile[idx] + bias[co];
            uint64_t outIdx = uint64_t(tOut) * uint64_t(p.outChannels) + uint64_t(co);
            if (addRes) {
                val += residual[outIdx];
            }
            y[outIdx] = val;
        }
    }
}

// ---------------------------------------------------------------------------
// 2. Phase-Grouped Tiled Strict-FP32 simdgroup_float8x8 StreamableConvTranspose1d
//    Grid: (ceil(outC/32), ceil(qCount/32), stride) where yPos = q * stride + phase.
//    Every thread in the tile shares identical k values and contiguous tIn.
// ---------------------------------------------------------------------------
kernel void vocello_audioseal_conv_transpose1d_tiled_f32_w16(
    device const float* x [[buffer(0)]],
    device const half* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant ConvTranspose1dParams& p [[buffer(4)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint coBase = tgid.x * 32u;
    const uint qBase = tgid.y * 32u;
    const uint phase = tgid.z;
    const bool preElu = (p.flags & 1u) != 0u;
    const uint cIn = p.inChannels;
    const uint K = p.kernelSize;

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
    const uint qLoad = qBase + loadRow;
    const uint coLoad = coBase + loadRow;
    const bool wValid = (coLoad < p.outChannels);

    for (uint k = phase; k < K; k += p.stride) {
        int tIn = int(qLoad) - int(k / p.stride);
        bool xValid = (tIn >= 0) && (tIn < int(p.inLen));
        uint64_t xRowBase = xValid ? (uint64_t(tIn) * uint64_t(cIn)) : 0ULL;
        uint64_t wRowBase = wValid ? ((uint64_t(coLoad) * uint64_t(K) + uint64_t(k)) * uint64_t(cIn)) : 0ULL;

        for (uint ciBase = 0; ciBase < cIn; ciBase += 16u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);

            uint ci = ciBase + loadCol4;
            if (xValid && ci < cIn) {
                float4 xv = *(device const float4*)(x + xRowBase + uint64_t(ci));
                if (preElu) {
                    xv = float4(
                        vocello_elu(xv.x),
                        vocello_elu(xv.y),
                        vocello_elu(xv.z),
                        vocello_elu(xv.w)
                    );
                }
                uint xIdx = loadRow * 16u + loadCol4;
                xTile[xIdx + 0u] = xv.x;
                xTile[xIdx + 1u] = xv.y;
                xTile[xIdx + 2u] = xv.z;
                xTile[xIdx + 3u] = xv.w;
            } else {
                uint xIdx = loadRow * 16u + loadCol4;
                xTile[xIdx + 0u] = 0.0f;
                xTile[xIdx + 1u] = 0.0f;
                xTile[xIdx + 2u] = 0.0f;
                xTile[xIdx + 3u] = 0.0f;
            }

            if (wValid && ci < cIn) {
                half4 wv = *(device const half4*)(weight + wRowBase + uint64_t(ci));
                wTile[(loadCol4 + 0u) * 32u + loadRow] = float(wv.x);
                wTile[(loadCol4 + 1u) * 32u + loadRow] = float(wv.y);
                wTile[(loadCol4 + 2u) * 32u + loadRow] = float(wv.z);
                wTile[(loadCol4 + 3u) * 32u + loadRow] = float(wv.w);
            } else {
                wTile[(loadCol4 + 0u) * 32u + loadRow] = 0.0f;
                wTile[(loadCol4 + 1u) * 32u + loadRow] = 0.0f;
                wTile[(loadCol4 + 2u) * 32u + loadRow] = 0.0f;
                wTile[(loadCol4 + 3u) * 32u + loadRow] = 0.0f;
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
        int tOut = int(q * p.stride + phase) - int(p.padLeft);
        uint co = coBase + col;
        if (tOut >= 0 && tOut < int(p.outLen) && co < p.outChannels) {
            y[uint64_t(tOut) * uint64_t(p.outChannels) + uint64_t(co)] = outTile[idx] + bias[co];
        }
    }
}

// ---------------------------------------------------------------------------
// 3. SkipLSTM Step 1: Tiled simdgroup_float8x8 batched input projection
//    projected[F, 4H] = x[F, H] * wIH[4H, H]^T + fusedBias[4H]
// ---------------------------------------------------------------------------
kernel void vocello_audioseal_lstm_project_ih_f32_w16(
    device const float* x [[buffer(0)]],
    device const half* wIH [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* projected [[buffer(3)]],
    constant LSTMProjectParams& p [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    const uint gateBase = tgid.x * 32u;
    const uint fBase = tgid.y * 32u;
    const uint H = p.hidden;
    const uint fourH = H * 4u;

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
    const uint fLoad = fBase + loadRow;
    const uint gLoad = gateBase + loadRow;
    const bool xValid = (fLoad < p.frames);
    const bool wValid = (gLoad < fourH);

    for (uint ciBase = 0; ciBase < H; ciBase += 16u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint ci = ciBase + loadCol4;
        if (xValid && ci < H) {
            float4 xv = *(device const float4*)(x + uint64_t(fLoad) * uint64_t(H) + uint64_t(ci));
            uint xIdx = loadRow * 16u + loadCol4;
            xTile[xIdx + 0u] = xv.x;
            xTile[xIdx + 1u] = xv.y;
            xTile[xIdx + 2u] = xv.z;
            xTile[xIdx + 3u] = xv.w;
        } else {
            uint xIdx = loadRow * 16u + loadCol4;
            xTile[xIdx + 0u] = 0.0f;
            xTile[xIdx + 1u] = 0.0f;
            xTile[xIdx + 2u] = 0.0f;
            xTile[xIdx + 3u] = 0.0f;
        }

        if (wValid && ci < H) {
            half4 wv = *(device const half4*)(wIH + uint64_t(gLoad) * uint64_t(H) + uint64_t(ci));
            wTile[(loadCol4 + 0u) * 32u + loadRow] = float(wv.x);
            wTile[(loadCol4 + 1u) * 32u + loadRow] = float(wv.y);
            wTile[(loadCol4 + 2u) * 32u + loadRow] = float(wv.z);
            wTile[(loadCol4 + 3u) * 32u + loadRow] = float(wv.w);
        } else {
            wTile[(loadCol4 + 0u) * 32u + loadRow] = 0.0f;
            wTile[(loadCol4 + 1u) * 32u + loadRow] = 0.0f;
            wTile[(loadCol4 + 2u) * 32u + loadRow] = 0.0f;
            wTile[(loadCol4 + 3u) * 32u + loadRow] = 0.0f;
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
        uint frame = fBase + row;
        uint gate = gateBase + col;
        if (frame < p.frames && gate < fourH) {
            projected[uint64_t(frame) * uint64_t(fourH) + uint64_t(gate)] = outTile[idx] + bias[gate];
        }
    }
}

// ---------------------------------------------------------------------------
// 4. SkipLSTM Step 2: Fused single-dispatch recurrent step per frame t
//    8 simdgroups (256 threads) per threadgroup -> 64 threadgroups for H=512,
//    staging hCurr (2 KB) once in threadgroup SRAM (8x fewer global reads) and
//    optionally fusing the SkipLSTM residual addition on the final layer.
// ---------------------------------------------------------------------------
inline void vocello_audioseal_lstm_step_impl(
    device const float* projected,
    device const half* wHHInterleaved,
    device const float* hCurr,
    device float* cState,
    device float* hNext,
    device float* outputSeq,
    device const float* skipSeq,
    constant LSTMStepParams& p,
    threadgroup float4* hShared,
    uint tgid,
    uint tid,
    uint sgid,
    uint lane,
    bool addSkip
) {
    const uint H = p.hidden;
    const uint h4 = H >> 2;
    device const float4* h4Ptr = (device const float4*)hCurr;
    if (tid < h4) {
        hShared[tid] = h4Ptr[tid];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint j = tgid * 8u + sgid;
    if (j >= H) return;

    uint64_t baseOffset = uint64_t(j) * 4ULL * uint64_t(H);
    device const half4* wi4 = (device const half4*)(wHHInterleaved + baseOffset + 0ULL * uint64_t(H));
    device const half4* wf4 = (device const half4*)(wHHInterleaved + baseOffset + 1ULL * uint64_t(H));
    device const half4* wg4 = (device const half4*)(wHHInterleaved + baseOffset + 2ULL * uint64_t(H));
    device const half4* wo4 = (device const half4*)(wHHInterleaved + baseOffset + 3ULL * uint64_t(H));

    float accI = 0.0f;
    float accF = 0.0f;
    float accG = 0.0f;
    float accO = 0.0f;

    for (uint idx = lane; idx < h4; idx += 32u) {
        float4 hv = hShared[idx];
        accI += dot(hv, float4(wi4[idx]));
        accF += dot(hv, float4(wf4[idx]));
        accG += dot(hv, float4(wg4[idx]));
        accO += dot(hv, float4(wo4[idx]));
    }

    accI = simd_sum(accI);
    accF = simd_sum(accF);
    accG = simd_sum(accG);
    accO = simd_sum(accO);

    if (lane == 0u) {
        uint64_t projBase = uint64_t(p.frameIndex) * (4ULL * uint64_t(H));
        float iGate = vocello_sigmoid(projected[projBase + j] + accI);
        float fGate = vocello_sigmoid(projected[projBase + H + j] + accF);
        float gGate = vocello_tanh(projected[projBase + 2u * H + j] + accG);
        float oGate = vocello_sigmoid(projected[projBase + 3u * H + j] + accO);

        float cVal = fGate * cState[j] + iGate * gGate;
        float hVal = oGate * vocello_tanh(cVal);

        cState[j] = cVal;
        hNext[j] = hVal;
        uint64_t outIdx = uint64_t(p.frameIndex) * uint64_t(H) + uint64_t(j);
        outputSeq[outIdx] = addSkip ? (hVal + skipSeq[outIdx]) : hVal;
    }
}

kernel void vocello_audioseal_lstm_step_f32_w16(
    device const float* projected [[buffer(0)]],
    device const half* wHHInterleaved [[buffer(1)]],
    device const float* hCurr [[buffer(2)]],
    device float* cState [[buffer(3)]],
    device float* hNext [[buffer(4)]],
    device float* outputSeq [[buffer(5)]],
    constant LSTMStepParams& p [[buffer(6)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    threadgroup float4 hShared[128];
    vocello_audioseal_lstm_step_impl(
        projected, wHHInterleaved, hCurr, cState, hNext, outputSeq, outputSeq, p,
        hShared, tgid, tid, sgid, lane, false
    );
}

kernel void vocello_audioseal_lstm_step_skip_f32_w16(
    device const float* projected [[buffer(0)]],
    device const half* wHHInterleaved [[buffer(1)]],
    device const float* hCurr [[buffer(2)]],
    device float* cState [[buffer(3)]],
    device float* hNext [[buffer(4)]],
    device float* outputSeq [[buffer(5)]],
    constant LSTMStepParams& p [[buffer(6)]],
    device const float* skipSeq [[buffer(7)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    threadgroup float4 hShared[128];
    vocello_audioseal_lstm_step_impl(
        projected, wHHInterleaved, hCurr, cState, hNext, outputSeq, skipSeq, p,
        hShared, tgid, tid, sgid, lane, true
    );
}

// ---------------------------------------------------------------------------
// 5. Elementwise helper: broadcast channel bias add
// ---------------------------------------------------------------------------
kernel void vocello_audioseal_add_channel_bias_inplace_f32(
    device float* dst [[buffer(0)]],
    device const float* channelBias [[buffer(1)]],
    constant uint2& dims [[buffer(2)]], // (frames, channels)
    uint tid [[thread_position_in_grid]]
) {
    uint total = dims.x * dims.y;
    if (tid >= total) return;
    uint c = tid % dims.y;
    dst[tid] += channelBias[c];
}
