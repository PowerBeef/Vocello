// The convolutions of the speech decoder and the upsamplings of both networks, each with the
// steps that followed it.
//
// The order of the additions decides the result. MLX's convolution took 16 inputs of every tap,
// then the next 16. Its upsampling laid out the input of each output row, which is mostly zeros,
// and multiplied it tap by tap. These kernels add in the same order, but read the factors
// where they are and skip the zeros, which change no sum. The size of a tile changes nothing.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm.h"

#pragma METAL fp contract(off)
#include "../ExactFinish.h"

using namespace mlx::steel;

struct ExactConvolutionParams {
    int rows;
    int outputs;
    int inputs;
    int taps;
    int dilation;
};

/// 32 rows of 16 outputs, which one SIMD group computes in fragments of 8 by 8.
struct ExactTile {
    using Fragment = BaseMMAFrag<float, 8, 8>;
    using Sum = MMATile<float, 4, 2>;

    /// This thread's place in a fragment: two values from this column on.
    short2 at;
    int row, count;
    /// Where it reads the input of each fragment.
    device const float* rows[4];

    METAL_FUNC ExactTile(device const float* x, int first, int rowCount, int inputs, ushort lane) thread
        : at(Fragment::get_coord(lane)), row(first + at.y), count(rowCount) {
        STEEL_PRAGMA_UNROLL
        for (short i = 0; i < 4; i++) {
            // A place past the last row reads that row. Nothing reads its sum.
            rows[i] = x + long(min(row + i * 8, count - 1)) * inputs + at.x;
        }
    }

    /// Adds the products of 16 inputs. `filter` gives this thread's values for eight of them and eight outputs.
    template <typename Filter>
    METAL_FUNC void add(thread Sum& sum, long source, Filter filter) const thread {
        STEEL_PRAGMA_UNROLL
        for (short k = 0; k < 16; k += 8) {
            MMATile<float, 4, 1> a;
            MMATile<float, 1, 2> b;
            STEEL_PRAGMA_UNROLL
            for (short i = 0; i < 4; i++) {
                device const float* from = rows[i] + source + k;
                a.frag_at(i, 0) = float2(from[0], from[1]);
            }
            STEEL_PRAGMA_UNROLL
            for (short j = 0; j < 2; j++) { b.frag_at(0, j) = filter.values(k, j * 8); }
            tile_matmad(sum, a, b, sum);
        }
    }

    /// `column` is the first output of the tile. An upsampling writes every `stride`-th row.
    METAL_FUNC void finish(
        const thread Sum& sum, ExactFinish finish, int column, int outputs, int stride = 1, int phase = 0) const thread {
        STEEL_PRAGMA_UNROLL
        for (short i = 0; i < 4; i++) {
            const int y = row + i * 8;
            if (y >= count) { break; }
            STEEL_PRAGMA_UNROLL
            for (short j = 0; j < 4; j++) {
                const int channel = column + at.x + j / 2 * 8 + j % 2;
                finish(sum.frag_at(i, j / 2)[j % 2], channel, (size_t(y) * stride + phase) * outputs + channel);
            }
        }
    }
};

/// A filter in memory, from this thread's first value on.
struct ExactFilterInMemory {
    device const float* first;
    long input;
    long output;

    METAL_FUNC float2 values(short k, short j) const thread {
        device const float* from = first + k * input + j * output;
        return float2(from[0], from[output]);
    }
};

/// The filter of 16 inputs and 16 outputs in threadgroup memory.
struct ExactFilterPiece {
    threadgroup const float* first;

    METAL_FUNC float2 values(short k, short j) const thread {
        threadgroup const float* from = first + k * 16 + j;
        return float2(from[0], from[1]);
    }
};

/// A convolution with its filter in the order of the model file, `[output, input, tap]`. `x` starts at
/// the rows before the first one. Fast for one tap and for few rows.
[[kernel, max_total_threads_per_threadgroup(32)]] void vocello_exact_convolve(
    device const float* x [[buffer(0)]],
    device const float* filter [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* signal [[buffer(3), function_constant(exact_has_signal)]],
    device const float* rate [[buffer(4), function_constant(exact_activates)]],
    device const float* share [[buffer(5), function_constant(exact_activates)]],
    device float* out [[buffer(6), function_constant(exact_activates)]],
    constant ExactConvolutionParams& p [[buffer(7)]],
    uint2 tile [[threadgroup_position_in_grid]],
    ushort lane [[thread_index_in_simdgroup]]) {
    const ExactTile part(x, tile.y * 32, p.rows, p.inputs, lane);
    const int column = tile.x * 16;
    const long input = p.taps, output = long(p.inputs) * p.taps;
    device const float* first = filter + (column + part.at.x) * output + part.at.y * input;
    ExactTile::Sum sum;
    for (int k = 0; k < p.inputs; k += 16) {
        for (int tap = 0; tap < p.taps; tap++) {
            part.add(sum, long(tap) * p.dilation * p.inputs + k, ExactFilterInMemory{first + k * input + tap, input, output});
        }
    }
    part.finish(sum, ExactFinish{bias, signal, rate, share, out}, column, p.outputs);
}

/// The same for a long filter and many rows. SIMD groups with 32 rows each share a copy of the filter for 16
/// inputs and 16 outputs, whose taps lie side by side in memory, and fetch the next one while they use it.
[[kernel, max_total_threads_per_threadgroup(128)]] void vocello_exact_convolve_shared(
    device const float* x [[buffer(0)]],
    device const float* filter [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* signal [[buffer(3), function_constant(exact_has_signal)]],
    device const float* rate [[buffer(4), function_constant(exact_activates)]],
    device const float* share [[buffer(5), function_constant(exact_activates)]],
    device float* out [[buffer(6), function_constant(exact_activates)]],
    constant ExactConvolutionParams& p [[buffer(7)]],
    uint2 tile [[threadgroup_position_in_grid]],
    ushort group [[simdgroup_index_in_threadgroup]],
    ushort groups [[simdgroups_per_threadgroup]],
    ushort lane [[thread_index_in_simdgroup]],
    ushort thread_index [[thread_index_in_threadgroup]],
    uint2 size [[threads_per_threadgroup]]) {
    // [tap][input, output], and the next piece while this one is in use.
    threadgroup float pieces[2][7][256];
    const int row = (tile.y * groups + group) * 32, column = tile.x * 16;
    const ExactTile part(x, row, p.rows, p.inputs, lane);
    ExactTile::Sum sum;
    for (int k = 0; k <= p.inputs; k += 16) {
        const short next = k / 16 % 2;
        if (k < p.inputs) {
            for (short pair = thread_index; pair < 256; pair += size.x) {
                device const float* from = filter + (long(column + pair % 16) * p.inputs + k + pair / 16) * p.taps;
                for (short tap = 0; tap < p.taps; tap++) { pieces[next][tap][pair] = from[tap]; }
            }
        }
        if (k > 0 && row < p.rows) {
            for (short tap = 0; tap < p.taps; tap++) {
                part.add(
                    sum, long(tap) * p.dilation * p.inputs + k - 16,
                    ExactFilterPiece{pieces[1 - next][tap] + part.at.y * 16 + part.at.x});
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    part.finish(sum, ExactFinish{bias, signal, rate, share, out}, column, p.outputs);
}

/// An upsampling, with a tile for each phase: the place of an output row among those of one input row. `x` is
/// the first row, and the rows before it that the filter reaches are there too.
[[kernel, max_total_threads_per_threadgroup(32)]] void vocello_exact_upsample(
    device const float* x [[buffer(0)]],
    device const float* filter [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* signal [[buffer(3), function_constant(exact_has_signal)]],
    device const float* rate [[buffer(4), function_constant(exact_activates)]],
    device const float* share [[buffer(5), function_constant(exact_activates)]],
    device float* out [[buffer(6), function_constant(exact_activates)]],
    constant ExactUpsamplingParams& p [[buffer(7)]],
    uint3 tile [[threadgroup_position_in_grid]],
    ushort lane [[thread_index_in_simdgroup]]) {
    const ExactTile part(x, tile.y * 32, p.rows, p.inputs, lane);
    const int column = tile.x * 16, phase = tile.z;
    const long input = exact_ordered ? 1 : long(p.outputs) * p.taps;
    const long output = exact_ordered ? long(p.taps) * p.inputs : p.taps;
    device const float* first = filter + (column + part.at.x) * output + part.at.y * input;
    ExactTile::Sum sum, total;
    int place = p.place(phase, 0);
    for (int back = 0; back < p.taps / p.stride; back++) {
        const int tap = phase + back * p.stride;
        for (int k = 0; k < p.inputs; k += 16) {
            const int now = p.place(tap, k);
            if (now != place) {
                exact_close(total, sum);
                place = now;
            }
            part.add(
                sum, k - long(back) * p.inputs,
                ExactFilterInMemory{first + k * input + tap * (exact_ordered ? p.inputs : 1), input, output});
        }
    }
    exact_close(total, sum);
    part.finish(total, ExactFinish{bias, signal, rate, share, out}, column, p.outputs, p.stride, phase);
}

/// The same for a long filter in the order of the model file, with two rows for each output. The taps lie side
/// by side in memory, so SIMD groups, one for each phase, share a copy of them for 16 inputs and 16
/// outputs, and fetch the next one while they use it.
[[kernel, max_total_threads_per_threadgroup(256)]] void vocello_exact_upsample_shared(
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
    ushort lane [[thread_index_in_simdgroup]],
    ushort thread_index [[thread_index_in_threadgroup]],
    uint2 size [[threads_per_threadgroup]]) {
    // [tap][input, output], and the next piece while this one is in use.
    threadgroup float pieces[2][exact_most_taps][256];
    const ExactTile part(x, tile.y * 32, p.rows, p.inputs, lane);
    const int column = tile.x * 16;
    const short passes = exact_together ? 1 : 2, taken = exact_together ? 2 : 1, held = taken * p.stride;
    // For each of the two taps: the part of MLX's sum that is open, and those before it.
    ExactTile::Sum sums[2], totals[2];
    int places[2] = {p.place(phase, 0), p.place(phase + p.stride, 0)};
    for (short pass = 0; pass < passes; pass++) {
        for (int k = 0; k <= p.inputs; k += 16) {
            const short next = k / 16 % 2;
            if (k < p.inputs) {
                for (short pair = thread_index; pair < 256; pair += size.x) {
                    device const float* from = filter
                        + (long(k + pair / 16) * p.outputs + column + pair % 16) * p.taps + pass * p.stride;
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
                part.add(
                    sums[i], k - 16 - long(back) * p.inputs,
                    ExactFilterPiece{pieces[1 - next][phase + i * p.stride] + part.at.y * 16 + part.at.x});
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }
    exact_close(totals[0], sums[0]);
    if (exact_together) {
        exact_close(totals[0], totals[1]);
        exact_close(totals[0], sums[1]);
    }
    part.finish(totals[0], ExactFinish{bias, signal, rate, share, out}, column, p.outputs, p.stride, phase);
}
