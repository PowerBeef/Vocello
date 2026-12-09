#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

// ---------------------------------------------------------------------------
// 1. Zero-copy mmap page-touching 128-bit XOR checksum
// ---------------------------------------------------------------------------
kernel void vocello_page_checksum(
    device const uint4* data [[buffer(0)]],
    device uint* outBlockChecksums [[buffer(1)]],
    constant uint64_t& numVec4 [[buffer(2)]],
    uint tid [[thread_position_in_grid]],
    uint tgid [[threadgroup_position_in_grid]],
    uint lid [[thread_position_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]],
    uint tgCount [[threadgroups_per_grid]]
) {
    threadgroup uint sharedXor[256];
    uint acc = 0;
    uint64_t stride = (uint64_t)tgSize * (uint64_t)tgCount;
    for (uint64_t idx = (uint64_t)tid; idx < numVec4; idx += stride) {
        uint4 v = data[idx];
        acc ^= v.x ^ v.y ^ v.z ^ v.w;
    }
    sharedXor[lid] = acc;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint offset = tgSize >> 1; offset > 0; offset >>= 1) {
        if (lid < offset) {
            sharedXor[lid] ^= sharedXor[lid + offset];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (lid == 0) {
        outBlockChecksums[tgid] = sharedXor[0];
    }
}

// ---------------------------------------------------------------------------
// 2. Deterministic Philox4x32-10 PRNG (Vocello 4.0 GPU sampler primitive)
// ---------------------------------------------------------------------------
inline uint4 vocello_philox4x32_10_step(uint4 counter, uint2 key) {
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

kernel void vocello_philox4x32_10(
    device uint4* out [[buffer(0)]],
    constant uint64_t& seed [[buffer(1)]],
    constant uint32_t& count [[buffer(2)]],
    uint tid [[thread_position_in_grid]]
) {
    if (tid >= count) return;
    uint2 key = uint2(uint32_t(seed & 0xFFFFFFFFULL), uint32_t(seed >> 32));
    out[tid] = vocello_philox4x32_10_step(uint4(tid, 0, 0, 0), key);
}

// ---------------------------------------------------------------------------
// 3. Strict IEEE FP32 matrix multiply: MPP NAX (apple10+) + simdgroup (apple7-9)
//    relaxed_precision = false prevents TF32 mantissa truncation (F-17).
// ---------------------------------------------------------------------------
kernel void vocello_mpp_matmul_f32(
    device float* ptrA [[buffer(0)]],
    device float* ptrB [[buffer(1)]],
    device float* ptrC [[buffer(2)]],
    constant int32_t& M [[buffer(3)]],
    constant int32_t& N [[buffer(4)]],
    constant int32_t& K [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    auto A = tensor<device float, dextents<int32_t, 2>, tensor_inline>(ptrA, dextents<int32_t, 2>(K, M));
    auto B = tensor<device float, dextents<int32_t, 2>, tensor_inline>(ptrB, dextents<int32_t, 2>(N, K));
    auto C = tensor<device float, dextents<int32_t, 2>, tensor_inline>(ptrC, dextents<int32_t, 2>(N, M));

    constexpr auto desc = matmul2d_descriptor(
        64,
        32,
        static_cast<int>(dynamic_extent),
        false,
        false,
        false
    );
    matmul2d<desc, execution_simdgroups<4>> op;
    auto mA = A.slice(0, int32_t(tgid.y) * 64);
    auto mB = B.slice(int32_t(tgid.x) * 32, 0);
    auto mC = C.slice(int32_t(tgid.x) * 32, int32_t(tgid.y) * 64);
    op.run(mA, mB, mC);
}

kernel void vocello_simdgroup_matmul_f32(
    device const float* A [[buffer(0)]],
    device const float* B [[buffer(1)]],
    device float* C [[buffer(2)]],
    constant uint32_t& K [[buffer(3)]],
    constant uint32_t& N [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    simdgroup_float8x8 acc = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    for (uint32_t k = 0; k < K; k += 8) {
        simdgroup_float8x8 aMat, bMat;
        simdgroup_load(aMat, A + uint64_t(tgid.y * 8) * uint64_t(K) + k, K);
        simdgroup_load(bMat, B + uint64_t(k) * uint64_t(N) + (tgid.x * 8), N);
        simdgroup_multiply_accumulate(acc, aMat, bMat, acc);
    }
    simdgroup_store(acc, C + uint64_t(tgid.y * 8) * uint64_t(N) + (tgid.x * 8), N);
}

// ---------------------------------------------------------------------------
// 4. Regime 1 (M=1) affine quantized GEMV (group_size = 64) directly over
//    unmodified shipped MLX safetensors packed uint32 + bfloat scales/biases
// ---------------------------------------------------------------------------
kernel void vocello_q4_affine_gemv_g64(
    device const float* x [[buffer(0)]],
    device const uint32_t* wPacked [[buffer(1)]],
    device const bfloat* scales [[buffer(2)]],
    device const bfloat* biases [[buffer(3)]],
    device float* y [[buffer(4)]],
    constant uint32_t& inDim [[buffer(5)]],
    constant uint32_t& outDim [[buffer(6)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint row = tgid * 8 + sgid;
    if (row >= outDim) return;

    uint64_t packedCols = uint64_t(inDim >> 3);
    uint64_t numGroups = uint64_t(inDim >> 6);
    device const uint32_t* wRow = wPacked + uint64_t(row) * packedCols;
    device const bfloat* sRow = scales + uint64_t(row) * numGroups;
    device const bfloat* bRow = biases + uint64_t(row) * numGroups;

    float sum = 0.0f;
    for (uint wordIdx = lane; wordIdx < uint(packedCols); wordIdx += 32) {
        uint groupIdx = wordIdx >> 3;
        float scale = float(sRow[groupIdx]);
        float bias = float(bRow[groupIdx]);
        uint32_t packed = wRow[wordIdx];
        uint baseCol = wordIdx << 3;

        float4 x0 = *(device const float4*)(x + baseCol);
        float4 x1 = *(device const float4*)(x + baseCol + 4);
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
        sum += dot(x0, q0 * scale + bias) + dot(x1, q1 * scale + bias);
    }
    sum = simd_sum(sum);
    if (lane == 0) {
        y[row] = sum;
    }
}

kernel void vocello_q8_affine_gemv_g64(
    device const float* x [[buffer(0)]],
    device const uint32_t* wPacked [[buffer(1)]],
    device const bfloat* scales [[buffer(2)]],
    device const bfloat* biases [[buffer(3)]],
    device float* y [[buffer(4)]],
    constant uint32_t& inDim [[buffer(5)]],
    constant uint32_t& outDim [[buffer(6)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sgid [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    uint row = tgid * 8 + sgid;
    if (row >= outDim) return;

    uint64_t packedCols = uint64_t(inDim >> 2);
    uint64_t numGroups = uint64_t(inDim >> 6);
    device const uint32_t* wRow = wPacked + uint64_t(row) * packedCols;
    device const bfloat* sRow = scales + uint64_t(row) * numGroups;
    device const bfloat* bRow = biases + uint64_t(row) * numGroups;

    float sum = 0.0f;
    for (uint wordIdx = lane; wordIdx < uint(packedCols); wordIdx += 32) {
        uint groupIdx = wordIdx >> 4;
        float scale = float(sRow[groupIdx]);
        float bias = float(bRow[groupIdx]);
        uint32_t packed = wRow[wordIdx];
        uint baseCol = wordIdx << 2;

        float4 xv = *(device const float4*)(x + baseCol);
        float4 qv = float4(
            float((packed >>  0) & 0xFFu),
            float((packed >>  8) & 0xFFu),
            float((packed >> 16) & 0xFFu),
            float((packed >> 24) & 0xFFu)
        );
        sum += dot(xv, qv * scale + bias);
    }
    sum = simd_sum(sum);
    if (lane == 0) {
        y[row] = sum;
    }
}
