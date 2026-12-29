// The upsamplings of the speech decoder and the watermark on the neural accelerators, with the steps
// that followed them. The order of the additions is explained in Base/ExactUpsampling.metal.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm_nax.h"

#pragma METAL fp contract(off)
#include "../ExactFinish.h"
#include "../ExactTall.h"

using namespace mlx::steel;

/// The longest filter that SIMD groups can share.
constant constexpr short exact_most_taps = 16;

/// Adds a finished part of MLX's sum to the parts before it.
template <typename Tile>
METAL_FUNC void exact_close(thread Tile& total, thread Tile& sum) {
    STEEL_PRAGMA_UNROLL
    for (short i = 0; i < Tile::kNumFrags; i++) { total.val_frags[i] += sum.val_frags[i]; }
    sum.clear();
}

/// Gives each value of a tile that starts at `row` and `column` to `finish`.
template <typename Tile>
METAL_FUNC void exact_finish(
    const thread Tile& sum, ExactFinish finish, constant ExactUpsamplingParams& p, int row, int column, int phase) {
    STEEL_PRAGMA_UNROLL
    for (short i = 0; i < Tile::kNumFrags; i++) {
        STEEL_PRAGMA_UNROLL
        for (short j = 0; j < Tile::kElemsPerFrag; j++) {
            const short2 at = Tile::NAXFrag_t::get_coord(j);
            const int y = row + i / Tile::kTileCols * 16 + at.y;
            const int channel = column + i % Tile::kTileCols * 16 + at.x;
            if (y < p.rows) {
                finish(sum.val_frags[i][j], channel, (size_t(y) * p.stride + phase) * p.outputs + channel);
            }
        }
    }
}

/// Tiles of 32 rows by 32 outputs, one for each phase.
[[kernel, max_total_threads_per_threadgroup(32)]] void vocello_exact_upsample_accelerated(
    device const float* x [[buffer(0)]],
    device const float* filter [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* signal [[buffer(3), function_constant(exact_has_signal)]],
    device const float* rate [[buffer(4), function_constant(exact_activates)]],
    device const float* share [[buffer(5), function_constant(exact_activates)]],
    device float* out [[buffer(6), function_constant(exact_activates)]],
    constant ExactUpsamplingParams& p [[buffer(7)]],
    uint3 tile [[threadgroup_position_in_grid]]) {
    using Tile = NAXTile<float, 2, 2>;
    const int row = tile.y * 32, column = tile.x * 32, phase = tile.z;
    const short rows = min(32, p.rows - row);
    const long input = exact_ordered ? 1 : long(p.outputs) * p.taps;
    const long output = exact_ordered ? long(p.taps) * p.inputs : p.taps;
    Tile sum, total;
    sum.clear();
    total.clear();
    int place = p.place(phase, 0);
    for (int back = 0; back < p.taps / p.stride; back++) {
        const int tap = phase + back * p.stride;
        device const float* a = x + (long(row) - back) * p.inputs;
        device const float* b = filter + column * output + tap * (exact_ordered ? p.inputs : 1);
        STEEL_PRAGMA_NO_UNROLL
        for (int k = 0; k < p.inputs; k += 32) {
            const int now = p.place(tap, k);
            if (now != place) {
                exact_close(total, sum);
                place = now;
            }
            Tile A, B;
            volatile int compiler_barrier;
            if (rows == 32) {
                A.load(a + k, p.inputs);
            } else {
                A.load_safe(a + k, p.inputs, short2(32, rows));
            }
            if (exact_ordered) {
                B.load(b + k, output);
            } else {
                STEEL_PRAGMA_UNROLL
                for (short i = 0; i < Tile::kNumFrags; i++) {
                    Tile::NAXFrag_t::load(B.val_frags[i], b + k * input, output, input, i / 2 * 16, i % 2 * 16);
                }
            }
            tile_matmad_nax(sum, A, metal::bool_constant<false>{}, B, metal::bool_constant<true>{});
            (void)compiler_barrier;
        }
    }
    exact_close(total, sum);
    exact_finish(total, ExactFinish{bias, signal, rate, share, out}, p, row, column, phase);
}

/// For a long filter in the order of the model file, with two rows for each output. The taps lie side by side in
/// memory, so SIMD groups, one for each phase, share a copy of them for 16 inputs and 16 outputs, and
/// fetch the next one while they use it.
[[kernel, max_total_threads_per_threadgroup(256)]] void vocello_exact_upsample_shared_accelerated(
    device const float* x [[buffer(0)]],
    device const float* filter [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* signal [[buffer(3), function_constant(exact_has_signal)]],
    device const float* rate [[buffer(4), function_constant(exact_activates)]],
    device const float* share [[buffer(5), function_constant(exact_activates)]],
    device float* out [[buffer(6), function_constant(exact_activates)]],
    constant ExactUpsamplingParams& p [[buffer(7)]],
    uint2 tile [[threadgroup_position_in_grid]],
    ushort phase [[simdgroup_index_in_threadgroup]],
    ushort thread_index [[thread_index_in_threadgroup]],
    uint2 size [[threads_per_threadgroup]]) {
    using Sum = NAXTile<float, 2, 1>;
    // [tap][output, input], and the next piece while this one is in use.
    threadgroup float pieces[2][exact_most_taps][256];
    const int row = tile.y * 32, column = tile.x * 16;
    const short rows = min(32, p.rows - row);
    const short passes = exact_together ? 1 : 2, taken = exact_together ? 2 : 1, held = taken * p.stride;
    Sum sums[2], totals[2];
    int places[2];
    STEEL_PRAGMA_UNROLL
    for (short i = 0; i < 2; i++) {
        sums[i].clear();
        totals[i].clear();
        places[i] = p.place(phase + i * p.stride, 0);
    }
    for (short pass = 0; pass < passes; pass++) {
        STEEL_PRAGMA_NO_UNROLL
        for (int k = 0; k <= p.inputs; k += 16) {
            const short next = k / 16 % 2;
            if (k < p.inputs) {
                for (short pair = thread_index; pair < 256; pair += size.x) {
                    device const float* from =
                        filter + (long(k + pair % 16) * p.outputs + column + pair / 16) * p.taps + pass * p.stride;
                    for (short tap = 0; tap < held; tap++) { pieces[next][tap][pair] = from[tap]; }
                }
            }
            for (short i = 0; k > 0 && i < taken; i++) {
                const short back = pass + i;
                const int now = p.place(phase + back * p.stride, k - 16);
                if (now != places[i]) {
                    exact_close(totals[i], sums[i]);
                    places[i] = now;
                }
                device const float* a = x + (long(row) - back) * p.inputs + k - 16;
                NAXTile<float, 2, 1> A;
                NAXTile<float, 1, 1> B;
                volatile int compiler_barrier;
                if (rows == 32) {
                    A.load(a, p.inputs);
                } else {
                    A.load_safe(a, p.inputs, short2(16, rows));
                }
                Sum::NAXFrag_t::load(B.val_frags[0], &pieces[1 - next][phase + i * p.stride][0], 16, Int<1>{});
                exact_multiply_tall(sums[i], A, B);
                (void)compiler_barrier;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }
    exact_close(totals[0], sums[0]);
    if (exact_together) {
        exact_close(totals[0], totals[1]);
        exact_close(totals[0], sums[1]);
    }
    exact_finish(totals[0], ExactFinish{bias, signal, rate, share, out}, p, row, column, phase);
}
