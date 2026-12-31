// Vocello's own kernels around MLX's products and attention. Each joins several
// MLX steps in one dispatch. Every operation still rounds on its own, as MLX's
// separate kernels did, so contraction into a fused multiply-add stays off. The
// Talker and predictor run them in BF16, the speech decoder in FP32.
#include <metal_stdlib>
#include "../Upstream/utils.h"
#include "../ExactMaths.h"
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

kernel void vocello_exact_clip(
    device const float* x [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    out[i] = Minimum()(Maximum()(x[i], -1.0f), 1.0f);
}

kernel void vocello_exact_copy(
    device const float* x [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    out[i] = x[i];
}

struct ExactOrderParams {
    uint outputStride;
    uint inputStride;
};

/// A filter from the file's order to [output, tap, input], in FP32.
template <typename T>
[[kernel]] void exact_order_filter(
    device const T* x [[buffer(0)]],
    device float* out [[buffer(1)]],
    constant ExactOrderParams& p [[buffer(2)]],
    uint3 pos [[thread_position_in_grid]],
    uint3 size [[threads_per_grid]]) {
    out[(pos.z * size.y + pos.y) * size.x + pos.x] = float(x[pos.z * p.outputStride + pos.x * p.inputStride + pos.y]);
}

// clang-format off
instantiate_kernel("vocello_exact_order_filter", exact_order_filter, float)
instantiate_kernel("vocello_exact_order_filter_half", exact_order_filter, half)
// clang-format on

// MARK: - Watermark

enum ExactElu : uint {
    exactEluNone = 0,
    /// PyTorch's way, in the watermark.
    exactEluExpm1 = 1,
    /// MLXNN's way, in the speech encoder. It loses digits near zero.
    exactEluExp = 2,
};

struct ExactPaddingParams {
    /// Zeros before the values, then the number of values. More zeros follow.
    uint first;
    uint count;
    ExactElu elu;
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
    if (p.elu != exactEluNone && !(value > 0)) {
        if (p.elu == exactEluExpm1) {
            value = Expm1()(value);
        } else {
            float raised = Exp()(value);
            value = raised - 1.0f;
        }
    }
    out[i] = value;
}

// GPUs treat numbers below 2^-126 in two ways. An M6, which gave the reference, keeps them. An A19 Pro takes each
// for zero. Almost everywhere the next sum loses them, so both give the same bits. But the gates of a recurrent
// layer often close that far, and the product of an FP16 weight is often halfway between two FP32 numbers. There the
// smallest term decides how the sum rounds. So these layers hold their numbers "raised", which is times 2^64. No GPU
// drops one of those. A raised number that stands for less than 2^-126 is a whole number of units, because
// 2^-149 is the last place that the M6 has.

/// 2^-126 and one unit, 2^-149, both raised.
constant constexpr float exact_least = 0x1p-62f, exact_unit = 0x1p-85f;

/// `next` is weight * x + sum, rounded once. If it stands for less than 2^-126, this rounds the exact value to whole
/// units instead. An FP16 weight has steps of 2^-24, and x and the sum have whole units. With x below 2^-38 each fits
/// a 64-bit integer. The product can wrap around, but then the sum takes most of it away again.
METAL_FUNC float exact_settle(float weight, float x, float sum, float next) {
    if (!(abs(next) < exact_least)) { return next; }
    const ulong product = ulong(long(weight * 0x1p24f)) * ulong(long(x * 0x1p85f));
    const long exact = long(product + (ulong(long(sum * 0x1p85f)) << 24));
    long units = (exact + 0x800000) >> 24;
    // Halfway between two numbers the even one is right.
    if ((exact & 0xFFFFFF) == 0x800000) { units &= ~1l; }
    return copysign(float(units) * exact_unit, next);
}

/// The raised product of two raised numbers.
METAL_FUNC float exact_raised_product(float a, float b) {
    a *= 0x1p-32f;
    b *= 0x1p-32f;
    const float product = a * b;
    if (abs(product) >= exact_least) { return product; }
    // Beside this number the last place is one unit, and the product rounds only once.
    const float beside = copysign(exact_least, product);
    return copysign(fma(a, b, beside) - beside, product);
}

/// MLX's sigmoid, raised.
METAL_FUNC float exact_raised_gate(float x) {
    const float gate = Sigmoid()(x);
    if (gate >= 0x1p-126f) { return gate * 0x1p64f; }
    const float size = (1.0f + metal::exp(metal::abs(x))) * 0x1p-64f;
    if (isinf(size)) { return 0; }
    // The quotient in units can round twice. Its remainder is exact and shows that.
    float units = rint(0x1p85f / size);
    const float rest = fma(-units, size, 0x1p85f);
    if (rest > 0.5f * size) { units += 1.0f; }
    if (rest < -0.5f * size) { units -= 1.0f; }
    return units * exact_unit;
}

/// MLX's tanh of a raised number, raised. It returns a very small one as it is.
METAL_FUNC float exact_raised_tanh(float x) {
    return abs(x) < exact_least ? x : Tanh()(x * 0x1p-64f) * 0x1p64f;
}

/// The bits of the number that x stands for.
METAL_FUNC uint exact_lowered(float x) {
    if (abs(x) < exact_least) { return (as_type<uint>(x) & 0x80000000u) | uint(abs(x) * 0x1p85f); }
    return as_type<uint>(x * 0x1p-64f);
}

/// One row of a recurrent layer with 512 units: MLX's product of the row before with the weights of all
/// gates, then the gates. A SIMD group computes one unit. Each lane adds four columns of every 128, then the
/// lanes are added, as in MLX's kernel. The weights stay in the FP16 of their file. In FP32 they would not
/// fit the cache of the GPU, and take four times as long. The cells and the rows that go from step to step are raised.
[[kernel, max_total_threads_per_threadgroup(32)]] void vocello_exact_recur(
    device const half* weight [[buffer(0)]],
    device const float* before [[buffer(1)]],
    device const float* projected [[buffer(2)]],
    device float* cell [[buffer(3)]],
    device uint* out [[buffer(4)]],
    device float* after [[buffer(5)]],
    uint unit [[threadgroup_position_in_grid]],
    ushort lane [[thread_index_in_simdgroup]]) {
    constexpr int width = 512;
    // The input, forget, value and output gates lie one after the other.
    const int4 rows = int4(0, 1, 2, 3) * width + int(unit);
    float4 sums = 0;
    for (int first = lane * 4; first < width; first += 128) {
        _Pragma("clang loop unroll(full)")
        for (int i = first; i < first + 4; i++) {
            const float4 factors = float4(
                weight[rows.x * width + i], weight[rows.y * width + i], weight[rows.z * width + i],
                weight[rows.w * width + i]);
            const float x = before[i];
            float4 next = fma(factors, x, sums);
            // Only the product of such a small x can have a part of a unit.
            if (abs(x) < 0x1p-38f && x != 0 && any(abs(next) < exact_least)) {
                for (short gate = 0; gate < 4; gate++) { next[gate] = exact_settle(factors[gate], x, sums[gate], next[gate]); }
            }
            sums = next;
        }
    }
    _Pragma("clang loop unroll(full)")
    for (ushort n = 16; n >= 1; n >>= 1) { sums += simd_shuffle_down(sums, n); }
    if (lane > 0) { return; }

    const float4 inputs = float4(projected[rows.x], projected[rows.y], projected[rows.z], projected[rows.w]);
    const float4 raised = inputs * 0x1p64f + sums, lowered = raised * 0x1p-64f;
    const float take = exact_raised_gate(lowered.x);
    const float keep = exact_raised_gate(lowered.y);
    const float value = exact_raised_tanh(raised.z);
    const float show = exact_raised_gate(lowered.w);
    const float kept = exact_raised_product(keep, cell[unit]);
    const float added = exact_raised_product(take, value);
    const float next = kept + added;
    cell[unit] = next;
    const float shown = exact_raised_product(show, exact_raised_tanh(next));
    after[unit] = shown;
    out[unit] = exact_lowered(shown);
}

// MARK: - Speaker encoder

struct ExactFrameParams {
    uint samples;
    uint length;
    uint hop;
    uint padding;
};

/// Overlapping windows of the samples, whose ends are mirrored.
kernel void vocello_exact_frames(
    device const float* x [[buffer(0)]],
    device const float* window [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant ExactFrameParams& p [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]]) {
    int last = int(p.samples) - 1;
    int source = abs(int(pos.y * p.hop + pos.x) - int(p.padding));
    source = source > last ? 2 * last - source : source;
    out[pos.y * p.length + pos.x] = x[source] * window[pos.x];
}

/// sqrt(|x|^2 + 1e-9). 3.2.1 took the root before it squared the magnitude again.
kernel void vocello_exact_magnitude(
    device const complex64_t* x [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    float magnitude = Abs()(x[i]).real;
    float squared = magnitude * magnitude;
    float padded = squared + 1e-9f;
    out[i] = Sqrt()(padded);
}

kernel void vocello_exact_log_mel(device float* x [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    x[i] = Log()(Maximum()(x[i], 1e-5f));
}

struct ExactMirrorParams {
    uint rows;
    uint padding;
    uint width;
    /// Channels of a row in the two sources.
    uint stride;
    uint adds;
};

/// Rows with mirrored rows before and after them: x, or x + y.
kernel void vocello_exact_mirror(
    device const float* x [[buffer(0)]],
    device const float* y [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant ExactMirrorParams& p [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]]) {
    int last = int(p.rows) - 1;
    int row = abs(int(pos.y) - int(p.padding));
    row = row > last ? 2 * last - row : row;
    uint source = uint(row) * p.stride + pos.x;
    out[pos.y * p.width + pos.x] = p.adds ? x[source] + y[source] : x[source];
}

enum ExactActivation : uint {
    exactRelu = 0,
    exactReluTanh = 1,
    exactSigmoid = 2,
};

struct ExactActivationParams {
    uint width;
    uint stride;
    ExactActivation kind;
};

/// The activation of x + bias, into rows that may be wider.
kernel void vocello_exact_activate(
    device const float* x [[buffer(0)]],
    device const float* bias [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant ExactActivationParams& p [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]]) {
    float value = x[pos.y * p.width + pos.x] + bias[pos.x];
    if (p.kind == exactSigmoid) {
        value = Sigmoid()(value);
    } else {
        value = Maximum()(value, 0.0f);
        if (p.kind == exactReluTanh) value = Tanh()(value);
    }
    out[pos.y * p.stride + pos.x] = value;
}

/// Some channels of a row, copied into rows that may be wider.
kernel void vocello_exact_copy_channels(
    device const float* x [[buffer(0)]],
    device float* out [[buffer(1)]],
    constant uint2& strides [[buffer(2)]],
    uint2 pos [[thread_position_in_grid]]) {
    out[pos.y * strides.y + pos.x] = x[pos.y * strides.x + pos.x];
}

kernel void vocello_exact_scale(
    device float* x [[buffer(0)]], constant float& factor [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    x[i] = x[i] * factor;
}

/// x * gate + y, with one gate for each channel. The result also goes into its
/// channels of a wider array.
kernel void vocello_exact_excite(
    device const float* x [[buffer(0)]],
    device const float* gate [[buffer(1)]],
    device float* y [[buffer(2)]],
    device float* wide [[buffer(3)]],
    constant uint& stride [[buffer(4)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    uint i = pos.y * size.x + pos.x;
    float gated = x[i] * gate[pos.x];
    float sum = gated + y[i];
    y[i] = sum;
    wide[pos.y * stride + pos.x] = sum;
}

/// (x - mean)^2 with the rows of a channel side by side.
kernel void vocello_exact_squared_distance(
    device const float* x [[buffer(0)]],
    device const float* mean [[buffer(1)]],
    device float* out [[buffer(2)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    float centred = x[pos.y * size.x + pos.x] - mean[pos.x];
    out[pos.x * size.y + pos.y] = centred * centred;
}

struct ExactDeviationParams {
    /// One over the number of rows, or zero when the rows already carry weights.
    float share;
    float epsilon;
};

/// The root of a variance, kept away from zero in one of two ways.
kernel void vocello_exact_deviation(
    device const float* sums [[buffer(0)]],
    device float* out [[buffer(1)]],
    constant ExactDeviationParams& p [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    float variance = sums[i];
    if (p.share > 0) {
        variance = variance * p.share;
        variance = variance + p.epsilon;
    } else {
        variance = Maximum()(variance, p.epsilon);
    }
    out[i] = Sqrt()(variance);
}

/// Each row, then the mean and the deviation of every channel.
kernel void vocello_exact_statistics(
    device const float* x [[buffer(0)]],
    device const float* mean [[buffer(1)]],
    device const float* deviation [[buffer(2)]],
    device float* out [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    uint row = pos.y * 3 * size.x + pos.x;
    out[row] = x[pos.y * size.x + pos.x];
    out[row + size.x] = mean[pos.x];
    out[row + 2 * size.x] = deviation[pos.x];
}

/// x + bias with the rows of a channel side by side.
kernel void vocello_exact_bias_to_channels(
    device const float* x [[buffer(0)]],
    device const float* bias [[buffer(1)]],
    device float* out [[buffer(2)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    out[pos.x * size.y + pos.y] = x[pos.y * size.x + pos.x] + bias[pos.x];
}

/// weight * x, or weight * (x - mean) * (x - mean), by channel as the weight is.
kernel void vocello_exact_weigh(
    device const float* x [[buffer(0)]],
    device const float* weight [[buffer(1)]],
    device const float* mean [[buffer(2)]],
    device float* out [[buffer(3)]],
    constant uint& centres [[buffer(4)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    float value = x[pos.y * size.x + pos.x];
    uint i = pos.x * size.y + pos.y;
    if (centres) {
        value = value - mean[pos.x];
        float once = weight[i] * value;
        out[i] = once * value;
    } else {
        out[i] = weight[i] * value;
    }
}

// MARK: - Speech encoder

struct ExactEdgeParams {
    uint rows;
    uint before;
};

/// Rows with the first and the last one repeated before and after them.
kernel void vocello_exact_repeat_edges(
    device const float* x [[buffer(0)]],
    device float* out [[buffer(1)]],
    constant ExactEdgeParams& p [[buffer(2)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    int row = clamp(int(pos.y) - int(p.before), 0, int(p.rows) - 1);
    out[pos.y * size.x + pos.x] = x[uint(row) * size.x + pos.x];
}

/// The entries of a codebook and their squares.
kernel void vocello_exact_entries(
    device const float* sum [[buffer(0)]],
    device const float* usage [[buffer(1)]],
    device float* out [[buffer(2)]],
    device float* squares [[buffer(3)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    uint i = pos.y * size.x + pos.x;
    float entry = Divide()(sum[i], Maximum()(usage[pos.y], 1e-5f));
    out[i] = entry;
    squares[i] = entry * entry;
}

/// length / 2 - product, which orders the entries by their distance to a row.
kernel void vocello_exact_distances(
    device const float* lengths [[buffer(0)]],
    device float* products [[buffer(1)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    uint i = pos.y * size.x + pos.x;
    float half_length = Divide()(lengths[pos.x], 2.0f);
    products[i] = half_length - products[i];
}

/// What the entry of each row leaves for the next codebook.
kernel void vocello_exact_remainder(
    device float* x [[buffer(0)]],
    device const float* entries [[buffer(1)]],
    device const uint* codes [[buffer(2)]],
    uint2 pos [[thread_position_in_grid]],
    uint2 size [[threads_per_grid]]) {
    uint i = pos.y * size.x + pos.x;
    x[i] = x[i] - entries[codes[pos.y] * size.x + pos.x];
}
