// The 3.2.1 random draw. The order of a tie at the top-k edge and the rounding of
// the FP32 sums both decide which code is drawn, so the sort, sum, running sum and
// search are MLX's own. Vocello's kernels only join the steps between them.
#include "../Upstream/utils.h"
#include "../Upstream/sort.h"
#include "../Upstream/searchsorted.h"
#include "../Upstream/reduce_utils.h"
#include "../Upstream/reduce.h"
#include "../Upstream/scan.h"

// clang-format off
instantiate_kernel("carg_block_sort_float32_uint32_bn512_tn4", block_sort, float, uint32_t, true, 512, 4)
instantiate_kernel("sort_mbsort_float32_uint32_bn512_tn4", mb_block_sort, float, uint32_t, true, 512, 4)
instantiate_kernel("partition_mbsort_float32_uint32_bn512_tn4", mb_block_partition, float, uint32_t, true, 512, 4)
instantiate_kernel("merge_mbsort_float32_uint32_bn512_tn4", mb_block_merge, float, uint32_t, true, 512, 4)
instantiate_kernel("all_reduce_sumfloat32", all_reduce, float, float, Sum<float>, int64_t)
instantiate_kernel("contig_scan_exclusive_sum_float32_float32", contiguous_scan, float, float, CumSum<float>, 4, false, false)
// clang-format on

#pragma METAL fp contract(off)

struct ExactScoreParams {
    float temperature;
    float penalty;
};

struct ExactDrawParams {
    uint count;
    float divisor;
    float ceiling;
};

struct ExactMarkParams {
    uint end;
    /// The next draw may end the speech.
    uint canEnd;
};

/// Suppression, repetition penalty and temperature, plus the negated scores that
/// MLX sorts. Flag 1 marks a suppressed token and flag 2 one already spoken.
kernel void vocello_exact_scores(
    device const bfloat* logits [[buffer(0)]],
    device const uchar* flags [[buffer(1)]],
    device float* scores [[buffer(2)]],
    device float* negated [[buffer(3)]],
    constant ExactScoreParams& p [[buffer(4)]],
    uint i [[thread_position_in_grid]]) {
    float x = static_cast<float>(logits[i]);
    if (flags[i] & 1) { x = -INFINITY; }
    if (flags[i] & 2) { x = x < 0 ? x * p.penalty : x / p.penalty; }
    x = x / p.temperature;
    scores[i] = x;
    negated[i] = -x;
}

/// exp(x - max) for the `kept` best tokens and zero for the others. The first
/// sorted token holds the maximum.
kernel void vocello_exact_probabilities(
    device const float* scores [[buffer(0)]],
    device const uint* order [[buffer(1)]],
    device float* probabilities [[buffer(2)]],
    constant uint& kept [[buffer(3)]],
    uint rank [[thread_position_in_grid]]) {
    float best = scores[order[0]];
    uint token = order[rank];
    float x = rank < kept ? scores[token] : -INFINITY;
    bool infinite = best == INFINITY || best == -INFINITY;
    probabilities[token] = infinite ? float(x == best) : metal::precise::exp(x - best);
}

/// Turns 32 random bits into a point in the running sum, then finds its token. Scores that are not
/// numbers give the last token, so what follows on the GPU never reads outside a table.
kernel void vocello_exact_draw(
    device const float* running [[buffer(0)]],
    device const float* total [[buffer(1)]],
    device uint* token [[buffer(2)]],
    device float* point [[buffer(3)]],
    device const uint* bits [[buffer(4)]],
    constant ExactDrawParams& p [[buffer(5)]],
    uint i [[thread_position_in_grid]]) {
    float uniform = metal::min(static_cast<float>(bits[i]) / p.divisor, p.ceiling);
    float value = uniform * total[0];
    point[i] = value;
    token[i] = searchsorted_impl<float, true>(running, value, p.count, 1) - 1;
}

/// Updates the flags after a draw: the token was spoken, and the end token may be allowed.
kernel void vocello_exact_mark(
    device const uint* token [[buffer(0)]],
    device uchar* flags [[buffer(1)]],
    constant ExactMarkParams& p [[buffer(2)]],
    uint i [[thread_position_in_grid]]) {
    flags[token[i]] |= 2;
    if (p.canEnd) { flags[p.end] &= ~1; }
}
