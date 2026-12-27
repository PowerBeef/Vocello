// Vocello's own kernels around MLX's products and attention. Each joins several
// MLX steps in one dispatch. Every operation still rounds on its own, as MLX's
// separate kernels did, so contraction into a fused multiply-add stays off. The
// Talker and predictor run them in BF16, the speech decoder in FP32.
#include <metal_stdlib>
#include "../Upstream/utils.h"
#include "../Upstream/unary_ops.h"
#include "../Upstream/binary_ops.h"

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

/// Cosine and signed sine for each row: FP32 phase, then one cast to the row type.
template <typename T>
[[kernel]] void exact_rotary_table(
    device const float* inverse [[buffer(0)]],
    device T* cosine [[buffer(1)]],
    device T* sine [[buffer(2)]],
    constant ExactRotaryParams& p [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]]) {
    float frequency = as_type<float>(as_type<uint>(inverse[pos.x % p.halfDim]) & p.factorMask);
    float position = as_type<float>(as_type<uint>(float(int(p.offset + pos.y))) & p.factorMask);
    float phase = frequency * position;
    uint index = pos.y * 2 * p.halfDim + pos.x;
    cosine[index] = static_cast<T>(metal::precise::cos(phase));
    sine[index] = static_cast<T>(metal::precise::sin(phase) * (pos.x < p.halfDim ? -1.0f : 1.0f));
}

/// x * cos + swapHalves(x) * signedSin, from [rows, heads, dim] to [heads, rows, dim].
template <typename T>
[[kernel]] void exact_rotate(
    device const T* x [[buffer(0)]],
    device const T* cosine [[buffer(1)]],
    device const T* sine [[buffer(2)]],
    device T* out [[buffer(3)]],
    constant ExactHeadParams& p [[buffer(4)]],
    uint3 pos [[thread_position_in_grid]]) {
    device const T* row = x + (pos.y * p.heads + pos.z) * p.dim;
    uint swapped = pos.x < p.dim / 2 ? pos.x + p.dim / 2 : pos.x - p.dim / 2;
    uint phase = pos.y * p.dim + pos.x;
    T direct = row[pos.x] * cosine[phase];
    T turned = row[swapped] * sine[phase];
    out[(pos.z * p.rowStride + p.rowOffset + pos.y) * p.dim + pos.x] = direct + turned;
}

/// [rows, heads, dim] to [heads, rows, dim], for the value cache.
template <typename T>
[[kernel]] void exact_split_heads(
    device const T* x [[buffer(0)]],
    device T* out [[buffer(1)]],
    constant ExactHeadParams& p [[buffer(2)]],
    uint3 pos [[thread_position_in_grid]]) {
    out[(pos.z * p.rowStride + p.rowOffset + pos.y) * p.dim + pos.x] =
        x[(pos.y * p.heads + pos.z) * p.dim + pos.x];
}

/// [heads, rows, dim] to [rows, heads, dim], after attention over a few rows.
template <typename T>
[[kernel]] void exact_join_heads(
    device const T* x [[buffer(0)]],
    device T* out [[buffer(1)]],
    constant ExactHeadParams& p [[buffer(2)]],
    uint3 pos [[thread_position_in_grid]]) {
    out[(pos.y * p.heads + pos.z) * p.dim + pos.x] =
        x[(pos.z * p.rowStride + pos.y) * p.dim + pos.x];
}

template <typename T>
[[kernel]] void exact_add(
    device const T* a [[buffer(0)]],
    device const T* b [[buffer(1)]],
    device T* out [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    out[i] = a[i] + b[i];
}

/// silu(gate) * up.
template <typename T>
[[kernel]] void exact_swiglu(
    device const T* gate [[buffer(0)]],
    device const T* up [[buffer(1)]],
    device T* out [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    T x = gate[i];
    T activated = x * static_cast<T>(Sigmoid()(x));
    out[i] = activated * up[i];
}

/// silu(x), in place.
kernel void vocello_exact_silu(device bfloat* x [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    x[i] = x[i] * static_cast<bfloat>(Sigmoid()(x[i]));
}

/// One row to add to every row in place, such as the bias of a projection.
template <typename T>
[[kernel]] void exact_add_bias(
    device T* x [[buffer(0)]],
    device const T* bias [[buffer(1)]],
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

// clang-format off
#define exact_layer(name) \
  instantiate_kernel("vocello_exact_" #name, exact_##name, bfloat16_t) \
  instantiate_kernel("vocello_exact_" #name "_float", exact_##name, float)

exact_layer(rotary_table)
exact_layer(rotate)
exact_layer(split_heads)
exact_layer(join_heads)
exact_layer(add)
exact_layer(swiglu)
exact_layer(add_bias)
// clang-format on

// MARK: - Speech decoder
//
// FP32 kernels over [rows, channels]. MLX transposed between two layouts, which
// changes no value. They share this file because MLX's math headers define
// functions that a library can hold only once.

struct ExactCodebook {
    device const float* sum;
    device const float* usage;
};

struct ExactCodebookParams {
    uint width;
    uint books;
    uint frames;
};

/// Sum of the entries that one frame's codes name, from the first codebook up. An
/// entry is the sum of the vectors assigned to it over their number.
kernel void vocello_exact_codebooks(
    device const uint* codes [[buffer(0)]],
    constant ExactCodebook* books [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant ExactCodebookParams& p [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]]) {
    float total = 0;
    for (uint book = 0; book < p.books; ++book) {
        uint code = codes[book * p.frames + pos.y];
        float usage = Maximum()(books[book].usage[code], 1e-5f);
        float entry = Divide()(books[book].sum[code * p.width + pos.x], usage);
        total = total + entry;
    }
    out[pos.y * p.width + pos.x] = total;
}

kernel void vocello_exact_square(
    device const float* x [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    out[i] = x[i] * x[i];
}

struct ExactScaleParams {
    uint width;
    /// One over the width.
    float share;
    float epsilon;
};

/// weight * (x * rsqrt(mean square + epsilon)), from each row's sum of squares.
kernel void vocello_exact_rms_scale(
    device const float* x [[buffer(0)]],
    device const float* sums [[buffer(1)]],
    device const float* weight [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant ExactScaleParams& p [[buffer(4)]],
    uint2 pos [[thread_position_in_grid]]) {
    float mean = sums[pos.y] * p.share;
    float padded = mean + p.epsilon;
    uint i = pos.y * p.width + pos.x;
    float scaled = x[i] * Rsqrt()(padded);
    out[i] = weight[pos.x] * scaled;
}

/// x + scale * y, in place, with one scale for each channel.
kernel void vocello_exact_add_scaled(
    device float* x [[buffer(0)]],
    device const float* y [[buffer(1)]],
    device const float* scale [[buffer(2)]],
    constant uint& width [[buffer(3)]],
    uint i [[thread_position_in_grid]]) {
    float scaled = scale[i % width] * y[i];
    x[i] = x[i] + scaled;
}

struct ExactWindowParams {
    uint channels;
    uint taps;
};

/// One filter for each channel over the rows from `pos.y` on, and its bias.
kernel void vocello_exact_depthwise(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant ExactWindowParams& p [[buffer(4)]],
    uint2 pos [[thread_position_in_grid]]) {
    float total = 0;
    for (uint tap = 0; tap < p.taps; ++tap) {
        float product = x[(pos.y + tap) * p.channels + pos.x] * weight[pos.x * p.taps + tap];
        total = product + total;
    }
    out[pos.y * p.channels + pos.x] = total + bias[pos.x];
}

/// x * (1 + erf(x / sqrt(2))) / 2, in place. MLX wrote the root with seven digits.
kernel void vocello_exact_gelu(device float* x [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    float value = x[i];
    float inner = Divide()(value, 1.414214f);
    float raised = 1.0f + Erf()(inner);
    float product = value * raised;
    x[i] = Divide()(product, 2.0f);
}

/// The two values that the snake activation needs for each channel.
kernel void vocello_exact_snake_table(
    device const float* alpha [[buffer(0)]],
    device const float* beta [[buffer(1)]],
    device float* rate [[buffer(2)]],
    device float* share [[buffer(3)]],
    uint i [[thread_position_in_grid]]) {
    rate[i] = Exp()(alpha[i]);
    float padded = Exp()(beta[i]) + 1e-9f;
    share[i] = Divide()(1.0f, padded);
}

/// x + share * sin(x * rate)^2.
kernel void vocello_exact_snake(
    device const float* x [[buffer(0)]],
    device const float* rate [[buffer(1)]],
    device const float* share [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant uint& width [[buffer(4)]],
    uint i [[thread_position_in_grid]]) {
    uint channel = i % width;
    float phase = x[i] * rate[channel];
    float wave = Sin()(phase);
    float once = share[channel] * wave;
    float twice = once * wave;
    out[i] = x[i] + twice;
}

kernel void vocello_exact_clip(
    device const float* x [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    out[i] = Minimum()(Maximum()(x[i], -1.0f), 1.0f);
}

kernel void vocello_exact_copy(
    device const float* x [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    out[i] = x[i];
}

struct ExactUnfoldParams {
    uint channels;
    uint stride;
    uint inputRows;
    uint firstRow;
};

/// The input of each output row of a transposed convolution, side by side in the
/// order of the filter. MLX fills the gaps between upsampled rows with zeros.
kernel void vocello_exact_unfold(
    device const float* x [[buffer(0)]],
    device float* out [[buffer(1)]],
    constant ExactUnfoldParams& p [[buffer(2)]],
    uint3 pos [[thread_position_in_grid]],
    uint3 size [[threads_per_grid]]) {
    int row = int(p.firstRow + pos.z) - int(pos.y);
    bool present = row >= 0 && uint(row) % p.stride == 0 && uint(row) / p.stride < p.inputRows;
    out[(pos.z * size.y + pos.y) * p.channels + pos.x] =
        present ? x[uint(row) / p.stride * p.channels + pos.x] : 0.0f;
}

struct ExactOrderParams {
    uint outputStride;
    uint inputStride;
};

/// A filter from the file's order to [output, tap, input].
kernel void vocello_exact_order_filter(
    device const float* x [[buffer(0)]],
    device float* out [[buffer(1)]],
    constant ExactOrderParams& p [[buffer(2)]],
    uint3 pos [[thread_position_in_grid]],
    uint3 size [[threads_per_grid]]) {
    out[(pos.z * size.y + pos.y) * size.x + pos.x] = x[pos.z * p.outputStride + pos.x * p.inputStride + pos.y];
}

// MARK: - Watermark

struct ExactPaddingParams {
    /// Zeros before the values, then the number of values. More zeros follow.
    uint first;
    uint count;
    uint activates;
};

/// The input of a convolution with its zero padding: x, or its ELU.
kernel void vocello_exact_pad(
    device const float* x [[buffer(0)]],
    device float* out [[buffer(1)]],
    constant ExactPaddingParams& p [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    if (i < p.first || i - p.first >= p.count) {
        out[i] = 0;
        return;
    }
    float value = x[i - p.first];
    out[i] = p.activates && !(value > 0) ? Expm1()(value) : value;
}

/// One step of a recurrent layer. Each input holds the input, forget, value and
/// output gates one after the other.
kernel void vocello_exact_recur(
    device const float* projected [[buffer(0)]],
    device const float* recurrent [[buffer(1)]],
    device float* cell [[buffer(2)]],
    device float* out [[buffer(3)]],
    uint i [[thread_position_in_grid]],
    uint width [[threads_per_grid]]) {
    float take = Sigmoid()(projected[i] + recurrent[i]);
    float keep = Sigmoid()(projected[width + i] + recurrent[width + i]);
    float value = Tanh()(projected[2 * width + i] + recurrent[2 * width + i]);
    float show = Sigmoid()(projected[3 * width + i] + recurrent[3 * width + i]);
    float kept = keep * cell[i];
    float added = take * value;
    float next = kept + added;
    cell[i] = next;
    out[i] = show * Tanh()(next);
}
