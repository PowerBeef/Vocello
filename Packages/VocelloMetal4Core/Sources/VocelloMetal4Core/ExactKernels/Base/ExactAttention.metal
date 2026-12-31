// Attention over more than eight rows, which 3.2.1 ran on the GPU's neural accelerators, for GPUs and
// systems without them: the Talker's prompt in BF16, the speech decoder and encoder in FP32. Follows
// `attention_nax` in steel_attention_nax.h of MLX (MIT) for rows that see all earlier keys.
#include "../Upstream/utils.h"
#include "../ExactMaths.h"
#include "../Upstream/steel/attn/params.h"

#pragma METAL fp contract(off)
#include "../ExactAddition.h"

/// A SIMD group works on four rows of one head and takes 32 keys at a time. Each thread scores one
/// of these keys, then makes its share of the output columns.
constant constexpr short exact_rows = 4, exact_keys = 32;

template <typename T, short dim>
[[kernel, max_total_threads_per_threadgroup(exact_keys)]] void vocello_exact_attention(
    const device T* queries [[buffer(0)]],
    const device T* keys [[buffer(1)]],
    const device T* values [[buffer(2)]],
    device T* out [[buffer(3)]],
    constant mlx::steel::AttnParams& p [[buffer(4)]],
    uint2 tile [[threadgroup_position_in_grid]],
    ushort lane [[thread_index_in_simdgroup]]) {
    constexpr short steps = dim / exact_step, owned = dim / exact_keys;
    const int first = tile.x * exact_rows, source = int(tile.y) / p.gqa_factor;
    queries += tile.y * p.Q_strides[1] + first * p.Q_strides[2];
    keys += source * p.K_strides[1];
    values += source * p.V_strides[1] + lane * owned;
    out += tile.y * p.O_strides[1] + first * p.O_strides[2] + lane * owned;

    threadgroup metal::vec<T, 4> query[exact_rows][steps * exact_fours];
    if (lane < exact_rows * steps && first + lane / steps < p.qL) {
        const short at = lane % steps;
        exact_load(queries + lane / steps * p.Q_strides[2] + at * exact_step, query[lane / steps] + at * exact_fours);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);

    // The shares of 32 keys in each row, in the order in which their products are added.
    threadgroup float4 shares[exact_rows][exact_keys / 4];
    const float scale = p.scale * 1.44269504089f;
    const int4 seen = first + p.qL_off + int4(0, 1, 2, 3);
    // No row of this SIMD group sees a key from here on.
    const int end = min(p.kL, seen.w + 1);
    float4 highest = -FLT_MAX, total = 0, sums[owned] = {};
    for (int block = 0; block < end; block += exact_keys) {
        const int key = block + lane;
        float4 score = 0;
        if (key < end) {
            for (short k = 0; k < dim; k += exact_step) {
                metal::vec<T, 4> above[exact_fours];
                exact_load(keys + key * p.K_strides[2] + k, above);
                for (short q = 0; q < exact_fours; q++) {
                    for (short i = 0; i < exact_rows; i++) {
                        score[i] = exact_add(score[i], float4(query[i][k / 4 + q]), float4(above[q]));
                    }
                }
            }
        }
        score = select(score * scale, -FLT_MAX, seen < key);

        const float4 before = highest;
        highest = max(before, simd_max(score));
        const float4 share = fast::exp2(score - highest), factor = fast::exp2(before - highest);

        // Two sums of 16 keys, each over pairs, fours and eights.
        float4 sum = share;
        for (ushort other = 1; other < 16; other *= 2) { sum = sum + simd_shuffle_xor(sum, other); }
        const float4 rest = simd_shuffle_xor(sum, 16);
        total = total * factor;
        total = total + select(rest, sum, lane < 16);
        total = total + select(sum, rest, lane < 16);

        const float4 taken = exact_factor(share);
        const short four = lane / 16 * exact_fours + lane % 8 / 2, place = lane % 2 + lane % 16 / 8 * 2;
        for (short i = 0; i < exact_rows; i++) {
            reinterpret_cast<threadgroup float*>(&shares[i][four])[place] = taken[i];
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        for (short j = 0; j < owned; j++) { sums[j] = sums[j] * factor; }
        for (short q = 0; q < exact_keys / 4; q++) {
            const int from = block + q / exact_fours * 16 + q % exact_fours * 2;
            metal::vec<T, 4> above[owned] = {};
            for (short i = 0; i < 4; i++) {
                const int at = from + i % 2 + i / 2 * 8;
                for (short j = 0; at < end && j < owned; j++) { above[j][i] = values[at * p.V_strides[2] + j]; }
            }
            for (short j = 0; j < owned; j++) {
                const float4 factors = float4(exact_factor(above[j]));
                for (short i = 0; i < exact_rows; i++) { sums[j][i] = exact_add(sums[j][i], shares[i][q], factors); }
            }
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);
    }

    const float4 inverse = 1.f / total;
    for (short i = 0; i < exact_rows && first + i < p.qL; i++) {
        for (short j = 0; j < owned; j++) { out[i * p.O_strides[2] + j] = T(sums[j][i] * inverse[i]); }
    }
}

template [[host_name("vocello_exact_attention_bfloat16")]] [[kernel]]
decltype(vocello_exact_attention<bfloat, 128>) vocello_exact_attention<bfloat, 128>;
template [[host_name("vocello_exact_attention_float32")]] [[kernel]]
decltype(vocello_exact_attention<float, 64>) vocello_exact_attention<float, 64>;
