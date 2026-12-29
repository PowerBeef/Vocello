// The products that 3.2.1 made on the GPU's neural accelerators, for GPUs and systems without them: the
// FP32 products of the speech decoder, the watermark and the voice analysis, and the quantized ones of
// the Talker's prompt. ExactAddition.h has the rule for the additions.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm.h"
#include "../Upstream/quantized_utils.h"
#include "../Upstream/quantized.h"

#pragma METAL fp contract(off)
#include "../ExactAddition.h"

struct ExactProductParams {
    int rows;
    int outputs;
    int inputs;
    /// MLX summed this many inputs apart from the others, in so many parts.
    int part;
    int parts;
};

constant bool exact_biased [[function_constant(0)]];
/// The weight is `[output, input]`. That of the mel filters is `[input, output]`, with an odd number of inputs.
constant bool exact_by_output [[function_constant(1)]];

/// The factors of one row and one output of an FP32 product.
struct ExactDense {
    const device float* x;
    const device float* weight;
    int inputs, outputs;

    METAL_FUNC int place(int k) const thread { return k; }

    template <typename Fours>
    METAL_FUNC void row(int k, Fours fours) const thread {
        if (exact_by_output) { exact_load(x + k, fours); } else { exact_load(x + k, 1, inputs - k, fours); }
    }
    template <typename Fours>
    METAL_FUNC void column(int k, Fours fours) const thread {
        if (exact_by_output) {
            exact_load(weight + k, fours);
        } else {
            exact_load(weight + k * outputs, outputs, inputs - k, fours);
        }
    }
};

[[kernel, max_total_threads_per_threadgroup(ExactTile<float, 32>::threads)]] void vocello_exact_product(
    const device float* x [[buffer(0)]],
    const device float* weight [[buffer(1)]],
    const device float* bias [[buffer(2), function_constant(exact_biased)]],
    device float* out [[buffer(3)]],
    constant ExactProductParams& p [[buffer(4)]],
    uint2 tile [[threadgroup_position_in_grid]],
    ushort thread_index [[thread_index_in_threadgroup]]) {
    threadgroup ExactTile<float, 32>::Rows tileRows;
    threadgroup ExactTile<float, 32>::Columns tileColumns;
    const ExactPlace<float, 32> place(tile, thread_index);
    const ExactDense factors{
        x + long(place.readRow) * p.inputs, weight + long(place.readColumn) * (exact_by_output ? p.inputs : 1), p.inputs,
        p.outputs};
    ExactPiece sum = {};
    place.multiply(factors, tileRows, tileColumns, p.rows, p.inputs, ExactParts{p.part, p.parts}, sum);
    for (short i = 0; i < exact_side && place.row + i < p.rows; i++) {
        device float* to = out + long(place.row + i) * p.outputs;
        for (int j = 0; j < exact_side; j++) {
            to[place.column + j] = exact_biased ? sum[i][j] + bias[place.column + j] : sum[i][j];
        }
    }
}

/// The factors of one row and one output of a quantized product. MLX turned the weights into BF16 values.
template <int bits>
struct ExactQuantized {
    const device bfloat* x;
    const device uint8_t* weight;
    const device bfloat* scales;
    const device bfloat* biases;

    METAL_FUNC int place(int k) const thread { return k; }

    template <typename Fours>
    METAL_FUNC void row(int k, Fours fours) const thread { exact_load(x + k, fours); }

    template <typename Fours>
    METAL_FUNC void column(int k, Fours fours) const thread {
        bfloat w[exact_step];
        dequantize<bfloat, exact_step, bits>(weight + k / 8 * bits, scales[k / 64], biases[k / 64], w);
        exact_arrange<bfloat>(
            {w[0], w[1], w[2], w[3]}, {w[4], w[5], w[6], w[7]}, {w[8], w[9], w[10], w[11]}, {w[12], w[13], w[14], w[15]},
            fours);
    }
};

/// Takes the arguments of MLX's kernels.
template <int bits>
[[kernel, max_total_threads_per_threadgroup(ExactTile<bfloat, 64>::threads)]] void vocello_exact_quantized_product(
    const device uint8_t* weight [[buffer(0)]],
    const device bfloat* scales [[buffer(1)]],
    const device bfloat* biases [[buffer(2)]],
    const device bfloat* x [[buffer(3)]],
    device bfloat* out [[buffer(4)]],
    constant int& inputs [[buffer(5)]],
    constant int& outputs [[buffer(6)]],
    constant int& rows [[buffer(7)]],
    uint2 tile [[threadgroup_position_in_grid]],
    ushort thread_index [[thread_index_in_threadgroup]]) {
    threadgroup ExactTile<bfloat, 64>::Rows tileRows;
    threadgroup ExactTile<bfloat, 64>::Columns tileColumns;
    const ExactPlace<bfloat, 64> place(tile, thread_index);
    const long group = long(place.readColumn) * (inputs / 64);
    const ExactQuantized<bits> factors{
        x + long(place.readRow) * inputs, weight + group * (8 * bits), scales + group, biases + group};
    ExactPiece sum = {};
    place.multiply(factors, tileRows, tileColumns, rows, inputs, ExactParts{inputs, 1}, sum);
    for (short i = 0; i < exact_side && place.row + i < rows; i++) {
        device bfloat* to = out + long(place.row + i) * outputs + place.column;
        for (short j = 0; j < exact_side; j++) { to[j] = bfloat(sum[i][j]); }
    }
}

template [[host_name("vocello_exact_quantized_product_4")]] [[kernel]]
decltype(vocello_exact_quantized_product<4>) vocello_exact_quantized_product<4>;
template [[host_name("vocello_exact_quantized_product_8")]] [[kernel]]
decltype(vocello_exact_quantized_product<8>) vocello_exact_quantized_product<8>;
