// Whether the neural accelerators of this GPU and system add as ExactAddition.h says. The rule was
// measured on an M6, and Apple promises no order or rounding. The engine asks once, before it uses them,
// and takes its kernels in ordinary arithmetic if a single sum differs.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm_nax.h"

#pragma METAL fp contract(off)
#include "../ExactAddition.h"
#include "../ExactTall.h"

using namespace mlx::steel;

/// Each sum has the products of this many inputs, in six steps of the accelerators.
constant constexpr int exact_checked = 96;

/// A factor with any sign and digits, from 2^-4 to 2^4, or now and then zero. BF16 has the first 16 bits.
METAL_FUNC float exact_sample(uint seed, int line, int input, bool half_width) {
    uint bits = (seed << 16 | uint(line) << 8 | uint(input)) * 0x9E3779B1u;
    bits = (bits ^ bits >> 15) * 0x85EBCA77u;
    bits = (bits ^ bits >> 13) * 0xC2B2AE3Du;
    bits ^= bits >> 16;
    const uint value = (bits >> 26 & 31) == 0 ? 0 : (bits & 0x807FFFFFu) | (123 + (bits >> 23 & 7)) << 23;
    return as_type<float>(half_width ? value & 0xFFFF0000u : value);
}

/// Row and column of a value of a tile that this thread holds.
template <typename Tile>
METAL_FUNC short2 exact_position(short i, short j) {
    const short2 at = Tile::NAXFrag_t::get_coord(j);
    return short2(at.y + i / Tile::kTileCols * 16, at.x + i % Tile::kTileCols * 16);
}

/// Fills a tile with samples whose first input is `k`. A tile that is not transposed has the inputs as its rows.
template <typename T, bool transposed, short down, short across>
METAL_FUNC void exact_fill(thread NAXTile<T, down, across>& tile, uint seed, int k) {
    using Tile = NAXTile<T, down, across>;
    for (short i = 0; i < Tile::kNumFrags; i++) {
        for (short j = 0; j < Tile::kElemsPerFrag; j++) {
            const short2 at = exact_position<Tile>(i, j);
            tile.val_frags[i][j] =
                T(exact_sample(seed, transposed ? at.x : at.y, k + (transposed ? at.y : at.x), sizeof(T) == 2));
        }
    }
}

/// What this thread holds of the sums, with their rows and outputs.
struct ExactSums {
    float values[4][8];
    short2 positions[4][8];
    short count;

    template <typename Tile>
    METAL_FUNC void take(const thread Tile& tile) thread {
        count = Tile::kNumFrags;
        for (short i = 0; i < Tile::kNumFrags; i++) {
            for (short j = 0; j < 8; j++) {
                values[i][j] = tile.val_frags[i][j];
                positions[i][j] = exact_position<Tile>(i, j);
            }
        }
    }
};

/// The shape of every product that 3.2.1 made, with the second factor in either order.
template <typename A, typename B, bool transposed>
METAL_FUNC void exact_multiply(thread ExactSums& sums, uint seed) {
    NAXTile<float, 2, 2> sum;
    sum.clear();
    STEEL_PRAGMA_NO_UNROLL
    for (int k = 0; k < exact_checked; k += 32) {
        NAXTile<A, 2, 2> a;
        NAXTile<B, 2, 2> b;
        volatile int compiler_barrier;
        exact_fill<A, true>(a, seed, k);
        exact_fill<B, transposed>(b, seed + 1, k);
        tile_matmad_nax(sum, a, metal::bool_constant<false>{}, b, metal::bool_constant<transposed>{});
        (void)compiler_barrier;
    }
    sums.take(sum);
}

/// The shape of the joined upsampling.
METAL_FUNC void exact_multiply_tall(thread ExactSums& sums, uint seed) {
    NAXTile<float, 2, 1> sum;
    sum.clear();
    STEEL_PRAGMA_NO_UNROLL
    for (int k = 0; k < exact_checked; k += 16) {
        NAXTile<float, 2, 1> a;
        NAXTile<float, 1, 1> b;
        volatile int compiler_barrier;
        exact_fill<float, true>(a, seed, k);
        exact_fill<float, true>(b, seed + 1, k);
        exact_multiply_tall(sum, a, b);
        (void)compiler_barrier;
    }
    sums.take(sum);
}

/// Adds up the sums that differ and the sums that it compared. Five SIMD groups compare 4,608.
[[kernel, max_total_threads_per_threadgroup(32)]] void vocello_exact_check_accelerated(
    device metal::atomic_uint* counts [[buffer(0)]], uint tile [[threadgroup_position_in_grid]]) {
    const uint seed = tile * 2;
    const short kind = tile % 5;
    ExactSums sums;
    switch (kind) {
        case 0: exact_multiply<float, float, true>(sums, seed); break;
        case 1: exact_multiply<float, float, false>(sums, seed); break;
        case 2: exact_multiply<bfloat, bfloat, true>(sums, seed); break;
        case 3: exact_multiply<float, bfloat, false>(sums, seed); break;
        default: exact_multiply_tall(sums, seed); break;
    }
    uint2 count = 0;
    for (short i = 0; i < sums.count; i++) {
        for (short j = 0; j < 8; j++) {
            const short2 at = sums.positions[i][j];
            float expected = 0;
            for (int k = 0; k < exact_checked; k += exact_step) {
                float4 left[4], right[4], a[exact_fours], b[exact_fours];
                for (short n = 0; n < exact_step; n++) {
                    left[n / 4][n % 4] = exact_sample(seed, at.x, k + n, kind == 2);
                    right[n / 4][n % 4] = exact_sample(seed + 1, at.y, k + n, kind == 2 || kind == 3);
                }
                // The factors that are BF16 have nothing in the bits that this drops.
                exact_arrange<float>(left[0], left[1], left[2], left[3], a);
                exact_arrange<float>(right[0], right[1], right[2], right[3], b);
                for (short q = 0; q < exact_fours; q++) { expected = exact_add(expected, a[q], b[q]); }
            }
            count += uint2(as_type<uint>(sums.values[i][j]) != as_type<uint>(expected), 1);
        }
    }
    metal::atomic_fetch_add_explicit(&counts[0], count.x, metal::memory_order_relaxed);
    metal::atomic_fetch_add_explicit(&counts[1], count.y, metal::memory_order_relaxed);
}
