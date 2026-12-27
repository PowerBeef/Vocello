// Vocello's own kernels around MLX's products and attention. Each joins several
// MLX steps in one dispatch. Every operation still rounds to BF16 on its own, as
// MLX's separate kernels did, so contraction into a fused multiply-add stays off.
#include <metal_stdlib>
#include "../Upstream/utils.h"
#include "../Upstream/unary_ops.h"

using namespace metal;

#pragma METAL fp contract(off)

struct ExactRotaryParams {
    uint offset;
    uint halfDim;
    /// Bits kept of each factor: all, or the 11 of the accelerator's TF32 format.
    uint factorMask;
};

struct ExactHeadParams {
    uint heads;
    uint dim;
    uint rowStride;
    uint rowOffset;
};

/// 1 / base^(2i / dim), as 3.2.1 computed it on the GPU.
kernel void vocello_exact_inverse_frequencies(
    device float* out [[buffer(0)]],
    constant float& base [[buffer(1)]],
    constant uint& halfDim [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    float exponent = float(2 * i) / float(2 * halfDim);
    out[i] = 1.0f / metal::pow(base, exponent);
}

/// Cosine and signed sine for each row: FP32 phase, then one cast to BF16.
kernel void vocello_exact_rotary_table(
    device const float* inverse [[buffer(0)]],
    device bfloat* cosine [[buffer(1)]],
    device bfloat* sine [[buffer(2)]],
    constant ExactRotaryParams& p [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]]) {
    float frequency = as_type<float>(as_type<uint>(inverse[pos.x % p.halfDim]) & p.factorMask);
    float position = as_type<float>(as_type<uint>(float(int(p.offset + pos.y))) & p.factorMask);
    float phase = frequency * position;
    uint index = pos.y * 2 * p.halfDim + pos.x;
    cosine[index] = static_cast<bfloat>(metal::precise::cos(phase));
    sine[index] = static_cast<bfloat>(metal::precise::sin(phase) * (pos.x < p.halfDim ? -1.0f : 1.0f));
}

/// x * cos + swapHalves(x) * signedSin, from [rows, heads, dim] to [heads, rows, dim].
kernel void vocello_exact_rotate(
    device const bfloat* x [[buffer(0)]],
    device const bfloat* cosine [[buffer(1)]],
    device const bfloat* sine [[buffer(2)]],
    device bfloat* out [[buffer(3)]],
    constant ExactHeadParams& p [[buffer(4)]],
    uint3 pos [[thread_position_in_grid]]) {
    device const bfloat* row = x + (pos.y * p.heads + pos.z) * p.dim;
    uint swapped = pos.x < p.dim / 2 ? pos.x + p.dim / 2 : pos.x - p.dim / 2;
    uint phase = pos.y * p.dim + pos.x;
    bfloat direct = row[pos.x] * cosine[phase];
    bfloat turned = row[swapped] * sine[phase];
    out[(pos.z * p.rowStride + p.rowOffset + pos.y) * p.dim + pos.x] = direct + turned;
}

/// [rows, heads, dim] to [heads, rows, dim], for the value cache.
kernel void vocello_exact_split_heads(
    device const bfloat* x [[buffer(0)]],
    device bfloat* out [[buffer(1)]],
    constant ExactHeadParams& p [[buffer(2)]],
    uint3 pos [[thread_position_in_grid]]) {
    out[(pos.z * p.rowStride + p.rowOffset + pos.y) * p.dim + pos.x] =
        x[(pos.y * p.heads + pos.z) * p.dim + pos.x];
}

/// [heads, rows, dim] to [rows, heads, dim], after attention over a few rows.
kernel void vocello_exact_join_heads(
    device const bfloat* x [[buffer(0)]],
    device bfloat* out [[buffer(1)]],
    constant ExactHeadParams& p [[buffer(2)]],
    uint3 pos [[thread_position_in_grid]]) {
    out[(pos.y * p.heads + pos.z) * p.dim + pos.x] =
        x[(pos.z * p.rowStride + pos.y) * p.dim + pos.x];
}

kernel void vocello_exact_add(
    device const bfloat* a [[buffer(0)]],
    device const bfloat* b [[buffer(1)]],
    device bfloat* out [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    out[i] = a[i] + b[i];
}

/// silu(gate) * up.
kernel void vocello_exact_swiglu(
    device const bfloat* gate [[buffer(0)]],
    device const bfloat* up [[buffer(1)]],
    device bfloat* out [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    bfloat x = gate[i];
    bfloat activated = x * static_cast<bfloat>(Sigmoid()(x));
    out[i] = activated * up[i];
}

/// silu(x), in place.
kernel void vocello_exact_silu(device bfloat* x [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    x[i] = x[i] * static_cast<bfloat>(Sigmoid()(x[i]));
}

/// One row to add to every row in place, such as the bias of a projection.
kernel void vocello_exact_add_bias(
    device bfloat* x [[buffer(0)]],
    device const bfloat* bias [[buffer(1)]],
    constant uint& width [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    x[i] = x[i] + bias[i % width];
}

/// The embedding of a drawn code, also added to the frame's running total.
kernel void vocello_exact_take_code(
    device const uint* code [[buffer(0)]],
    device const bfloat* table [[buffer(1)]],
    device bfloat* row [[buffer(2)]],
    device bfloat* total [[buffer(3)]],
    constant uint& width [[buffer(4)]],
    uint i [[thread_position_in_grid]]) {
    bfloat value = table[code[0] * width + i];
    row[i] = value;
    total[i] = total[i] + value;
}

struct ExactTakeParams {
    uint width;
    /// Add to the rows already there instead of replacing them.
    uint adds;
};

/// Rows of a table, one for each index.
kernel void vocello_exact_take_rows(
    device const uint* rows [[buffer(0)]],
    device const bfloat* table [[buffer(1)]],
    device bfloat* out [[buffer(2)]],
    constant ExactTakeParams& p [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]]) {
    bfloat value = table[rows[pos.y] * p.width + pos.x];
    uint i = pos.y * p.width + pos.x;
    out[i] = p.adds ? out[i] + value : value;
}
