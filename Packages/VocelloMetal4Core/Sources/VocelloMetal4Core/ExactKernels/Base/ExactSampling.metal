// The 3.2.1 random draw. MLX needed ten kernels for it: the scores, a sort, the probabilities, their sum
// and running sum, and a search. The order of a tie at the top-k edge and the rounding of the FP32 sums
// both decide which code is drawn. One kernel does it here. It keeps the first of equal scores, as MLX's
// stable sort did, and adds in the order of MLX's sum and running sum.
#include "../Upstream/utils.h"
#include "../ExactMaths.h"
#include "../Upstream/sort.h"

#pragma METAL fp contract(off)

struct ExactSampleParams {
    uint count;
    uint kept;
    float temperature;
    float penalty;
    float divisor;
    float ceiling;
};

struct ExactMarkParams {
    uint end;
    /// The next draw may end the speech.
    uint canEnd;
};

/// Unsigned numbers in the order of MLX's sort: the best score first, equal zeros, and what is not a number last.
METAL_FUNC uint exact_rank(float score) {
    if (metal::isnan(score)) { return ~0u; }
    uint bits = as_type<uint>(-score);
    // As integers, because the GPU can take a very small number for zero.
    if (bits == 0x80000000) { bits = 0; }
    return bits >> 31 ? ~bits : bits | 0x80000000;
}

METAL_FUNC float exact_score(uint rank) {
    return -as_type<float>(rank >> 31 ? rank & 0x7FFFFFFF : ~rank);
}

/// One draw. A group of `count / 4` threads takes four tokens each, as MLX's sums did. Flag 1 marks a
/// suppressed token and flag 2 one already spoken. Scores that are not numbers give the last token, so
/// what follows on the GPU never reads outside a table.
[[kernel, max_total_threads_per_threadgroup(1024)]] void vocello_exact_sample(
    device const bfloat* logits [[buffer(0)]],
    device const uchar* flags [[buffer(1)]],
    device const uint* bits [[buffer(2)]],
    device uint* token [[buffer(3)]],
    device float* point [[buffer(4)]],
    constant ExactSampleParams& p [[buffer(5)]],
    uint i [[thread_position_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]]) {
    threadgroup uint4 counts[2][32][2];
    threadgroup uint firsts[32];
    threadgroup float2 sums[32];
    threadgroup float running[4096];

    // Suppression, repetition penalty and temperature.
    float x[4];
    uint rank[4];
    for (uint c = 0; c < 4; c++) {
        float score = static_cast<float>(logits[i * 4 + c]);
        uchar flag = flags[i * 4 + c];
        if (flag & 1) { score = -INFINITY; }
        if (flag & 2) { score = score < 0 ? score * p.penalty : score / p.penalty; }
        x[c] = score / p.temperature;
        rank[c] = exact_rank(x[c]);
    }
    uint first = simd_min(min(min(rank[0], rank[1]), min(rank[2], rank[3])));
    if (lane == 0) { firsts[group] = first; }

    // The rank of the last kept score, four bits at a time from the top. It stops early when a step ends
    // between two scores. Each SIMD group counts its ranks for the 16 next digits, at most 128 of each.
    uint edge = 0, needed = p.kept, shift = 32, ties = 0, round = 0, digit = 0;
    do {
        shift -= 4;
        uint4 bins = 0;
        for (uint c = 0; c < 4; c++) {
            if (round == 0 || rank[c] >> (shift + 4) == edge) {
                uint d = (rank[c] >> shift) & 15;
                bins[d >> 2] += 1u << ((d & 3) * 8);
            }
        }
        bins = simd_sum(bins);
        if (lane == 0) {
            counts[round & 1][group][0] = bins & 0x00FF00FF;
            counts[round & 1][group][1] = (bins >> 8) & 0x00FF00FF;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint4 even = simd_sum(lane < groups ? counts[round & 1][lane][0] : uint4(0));
        uint4 odd = simd_sum(lane < groups ? counts[round & 1][lane][1] : uint4(0));
        for (digit = 0; digit < 16; digit++) {
            ties = ((digit & 1 ? odd : even)[digit >> 2] >> ((digit & 2) * 8)) & 0xFFFF;
            if (ties >= needed) { break; }
            needed -= ties;
        }
        edge = edge << 4 | digit;
        round++;
    } while (ties > needed && shift > 0);

    // Equal scores at the edge: the first ones stay.
    uint before = 0;
    if (ties > needed) {
        uint mine = (counts[(round - 1) & 1][lane][digit & 1][digit >> 2] >> ((digit & 2) * 8)) & 0xFFFF;
        before = simd_sum(lane < group ? mine : 0);
        uint own = 0;
        for (uint c = 0; c < 4; c++) { own += rank[c] == edge; }
        before += simd_prefix_exclusive_sum(own);
    }
    const float best = exact_score(simd_min(lane < groups ? firsts[lane] : ~0u));
    const bool infinite = best == INFINITY || best == -INFINITY;

    // exp(x - best) for the kept scores and zero for the others, then the additions of both sums.
    float values[4];
    for (uint c = 0; c < 4; c++) {
        uint high = rank[c] >> shift;
        bool kept = high < edge;
        if (high == edge) {
            kept = before < needed;
            before += ties > needed;
        }
        float score = kept ? x[c] : -INFINITY;
        values[c] = infinite ? float(score == best) : metal::precise::exp(score - best);
        if (c > 0) { values[c] = values[c] + values[c - 1]; }
    }
    const float all = simd_sum(values[3]);
    const float earlier = simd_prefix_exclusive_sum(values[3]);
    const float upTo = simd_broadcast(earlier + values[3], 31);
    if (lane == 0) { sums[group] = float2(all, upTo); }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float2 sum = lane < groups ? sums[lane] : float2(0);
    const float total = simd_sum(sum.x);
    const float past = simd_shuffle(simd_prefix_exclusive_sum(sum.y), ushort(group));
    for (uint c = 0; c < 4; c++) {
        uint place = i * 4 + c + 1;
        if (place < p.count) { running[place] = (values[c] + past) + earlier; }
    }
    if (i == 0) { running[0] = 0; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i > 0) { return; }

    // The random bits as a point in the running sum, then MLX's search for its token.
    const float value = metal::min(static_cast<float>(bits[0]) / p.divisor, p.ceiling) * total;
    LessThan<float> less;
    uint low = 0, high = p.count;
    while (low < high) {
        uint middle = low + (high - low) / 2;
        if (less(value, running[middle])) { high = middle; } else { low = middle + 1; }
    }
    point[0] = value;
    token[0] = low - 1;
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
