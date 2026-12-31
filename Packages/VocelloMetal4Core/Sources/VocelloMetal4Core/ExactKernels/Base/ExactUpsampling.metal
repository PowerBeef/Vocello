// The upsamplings of the speech decoder and the watermark, each with the steps that followed it, for GPUs
// and systems without neural accelerators. MLX laid out the input of each output row, which is mostly
// zeros, and multiplied it tap by tap. These kernels add in the same order, but read the factors where
// they are and skip the zeros, which change no sum. ExactAddition.h has the rule for the additions.
#include "../Upstream/utils.h"
#include "../ExactMaths.h"

#pragma METAL fp contract(off)
#include "../ExactAddition.h"
#include "../ExactFinish.h"

/// Gives the finished sums of a thread to `finish`.
METAL_FUNC void exact_finish(
    const thread ExactPiece& sum, ExactFinish finish, constant ExactUpsamplingParams& p, int row, int column, int phase) {
    for (short i = 0; i < exact_side && row + i < p.rows; i++) {
        const size_t first = (size_t(row + i) * p.stride + phase) * p.outputs;
        for (int j = 0; j < exact_side; j++) { finish(sum[i][j], column + j, first + column + j); }
    }
}

/// The factors of one output and one phase: the place of an output row among those of one input row. A
/// filter longer than the stride goes on with the row before.
struct ExactPhase {
    device const float* x;
    device const float* filter;
    int inputs, stride, phase, jump;

    METAL_FUNC int place(int k) const thread { return (phase + (k < inputs ? 0 : stride - 1)) * inputs + k; }

    template <typename Fours>
    METAL_FUNC void row(int k, Fours fours) const thread { exact_load(x + (k < inputs ? k : k - 2 * inputs), fours); }

    template <typename Fours>
    METAL_FUNC void column(int k, Fours fours) const thread {
        if (exact_ordered) {
            exact_load(filter + place(k), fours);
        } else {
            exact_load(filter + phase + k * jump, jump, exact_step, fours);
        }
    }
};

/// For a filter in MLX's order, or a short one in that of the file. `x` is the first row, and the row before it
/// is there too. Each phase has its own tiles.
[[kernel, max_total_threads_per_threadgroup(ExactTile<float, 32>::threads)]] void vocello_exact_upsample(
    device const float* x [[buffer(0)]],
    device const float* filter [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* signal [[buffer(3), function_constant(exact_has_signal)]],
    device const float* rate [[buffer(4), function_constant(exact_activates)]],
    device const float* share [[buffer(5), function_constant(exact_activates)]],
    device float* out [[buffer(6), function_constant(exact_activates)]],
    constant ExactUpsamplingParams& p [[buffer(7)]],
    uint3 tile [[threadgroup_position_in_grid]],
    ushort thread_index [[thread_index_in_threadgroup]]) {
    threadgroup ExactTile<float, 32>::Rows tileRows;
    threadgroup ExactTile<float, 32>::Columns tileColumns;
    const ExactPlace<float, 32> place(tile.xy, thread_index);
    const int phase = tile.z;
    const ExactPhase factors{
        x + long(place.readRow) * p.inputs, filter + long(place.readColumn) * p.taps * (exact_ordered ? p.inputs : 1),
        p.inputs, p.stride, phase, p.outputs * p.taps};
    ExactPiece sum = {};
    place.multiply(factors, tileRows, tileColumns, p.rows, p.taps / p.stride * p.inputs, ExactParts{p.part, p.parts}, sum);
    exact_finish(sum, ExactFinish{bias, signal, rate, share, out}, p, place.row, place.column, phase);
}

/// For a long filter in the order of the file, `[input, output, tap]`, with two rows for each output. It is
/// large, so the threads of all phases share what they read of it. A tile has 32 rows by 8 outputs.
[[kernel, max_total_threads_per_threadgroup(128)]] void vocello_exact_upsample_shared(
    device const float* x [[buffer(0)]],
    device const float* filter [[buffer(1)]],
    device const float* bias [[buffer(2)]],
    device float* signal [[buffer(3), function_constant(exact_has_signal)]],
    device const float* rate [[buffer(4), function_constant(exact_activates)]],
    device const float* share [[buffer(5), function_constant(exact_activates)]],
    device float* out [[buffer(6), function_constant(exact_activates)]],
    constant ExactUpsamplingParams& p [[buffer(7)]],
    uint2 tile [[threadgroup_position_in_grid]],
    ushort thread_index [[thread_index_in_threadgroup]]) {
    constexpr short tall = 32, wide = 8, across = wide / exact_side, each = tall / exact_side * across;
    // 16 inputs, and the next ones while these are in use. The rows start with the one before the tile.
    threadgroup float4 rows[2][tall + 1][exact_fours], taps[2][16][wide][exact_fours];
    const short phase = thread_index / each, threads = each * p.stride;
    const short down = thread_index % each / across * exact_side, right = thread_index % across * exact_side;
    const int first = tile.y * tall, column = tile.x * wide, jump = p.outputs * p.taps;
    const ExactParts parts{p.part, p.parts};
    const short passes = exact_together ? 1 : 2, together = exact_together ? 2 : 1, used = together * p.stride;
    // For each of the two taps: the part of MLX's sum that is open, and those before it.
    ExactPiece sums[2] = {}, totals[2] = {};
    int ends[2] = {parts.end(phase * p.inputs), parts.end((phase + p.stride) * p.inputs)};
    for (short pass = 0; pass < passes; pass++) {
        device const float* row = x + long(first + thread_index - 1) * p.inputs;
        device const float* piece = filter + long(column) * p.taps;
        for (int k = 0; k <= p.inputs; k += exact_step, row += exact_step, piece += exact_step * jump) {
            const short next = k / exact_step % 2, now = 1 - next;
            if (k < p.inputs) {
                if (thread_index <= tall && first + thread_index - 1 < p.rows) { exact_load(row, rows[next][thread_index]); }
                // One thread reads two taps, which are neighbours in memory, for four inputs.
                for (short unit = thread_index; unit < (used + 1) / 2 * wide * exact_fours; unit += threads) {
                    const short tap = unit / (wide * exact_fours) * 2, j = unit / exact_fours % wide, q = unit % exact_fours;
                    const short from = min(pass * p.stride + tap, p.taps - 2) - pass * p.stride;
                    device const float* f = piece + (2 * q * jump + j * p.taps + pass * p.stride + from);
                    const float2 a = *reinterpret_cast<device const packed_float2*>(f);
                    const float2 b = *reinterpret_cast<device const packed_float2*>(f + jump);
                    const float2 c = *reinterpret_cast<device const packed_float2*>(f + 8 * jump);
                    const float2 d = *reinterpret_cast<device const packed_float2*>(f + 9 * jump);
                    for (short i = 0; i < 2; i++) {
                        const short to = from + i;
                        if (to >= tap && to < used) { taps[next][to][j][q] = exact_factor(float4(a[i], b[i], c[i], d[i])); }
                    }
                }
            }
            for (short i = 0; k > 0 && first + down < p.rows && i < together; i++) {
                const short back = pass + i;
                const int at = (phase + back * p.stride) * p.inputs + k - exact_step;
                if (at >= ends[i]) {
                    exact_close(totals[i], sums[i]);
                    ends[i] = parts.end(at);
                }
                for (short q = 0; q < exact_fours; q++) {
                    exact_add(
                        sums[i], [&](short r) { return rows[now][down + r + 1 - back][q]; },
                        [&](short c) { return taps[now][phase + i * p.stride][right + c][q]; });
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }
    exact_close(totals[0], sums[0]);
    if (exact_together) {
        exact_close(totals[0], totals[1]);
        exact_close(totals[0], sums[1]);
    }
    exact_finish(totals[0], ExactFinish{bias, signal, rate, share, out}, p, first + down, column + right, phase);
}
