// How 3.2.1 added up its larger products. It made them on the GPU's neural accelerators, which take
// their factors with fewer bits and add in an order of their own. Both decide the samples. This is the
// same in ordinary arithmetic, for GPUs and systems without those accelerators. The rule was measured on an
// M6, whose accelerators give every bit of it. The file that includes this has to switch contraction
// off first.
#pragma once

/// A factor as the accelerators take it: FP32 without its low 13 bits, BF16 whole.
METAL_FUNC float4 exact_factor(float4 x) { return as_type<float4>(as_type<uint4>(x) & 0xFFFFE000u); }
METAL_FUNC bfloat4 exact_factor(bfloat4 x) { return x; }

/// The accelerators take 16 inputs at a time and add them in fours: two neighbours, and the two that
/// lie eight further.
constant constexpr short exact_step = 16, exact_fours = 4;

/// Puts 16 neighbouring values in the order of those fours, in any kind of memory.
template <typename T, typename Fours>
METAL_FUNC void exact_arrange(
    metal::vec<T, 4> a, metal::vec<T, 4> b, metal::vec<T, 4> c, metal::vec<T, 4> d, Fours fours) {
    fours[0] = exact_factor(metal::vec<T, 4>(a.xy, c.xy));
    fours[1] = exact_factor(metal::vec<T, 4>(a.zw, c.zw));
    fours[2] = exact_factor(metal::vec<T, 4>(b.xy, d.xy));
    fours[3] = exact_factor(metal::vec<T, 4>(b.zw, d.zw));
}

template <typename T, typename Fours>
METAL_FUNC void exact_load(const device T* x, Fours fours) {
    const device metal::packed_vec<T, 4>* from = reinterpret_cast<const device metal::packed_vec<T, 4>*>(x);
    exact_arrange<T>(from[0], from[1], from[2], from[3], fours);
}

/// The same for values that lie `stride` apart. Those from `count` on are zero, as in MLX.
template <typename T, typename Fours>
METAL_FUNC void exact_load(const device T* x, int stride, int count, Fours fours) {
    metal::vec<T, 4> from[4];
    for (short i = 0; i < exact_step; i++) { from[i / 4][i % 4] = i < count ? x[i * stride] : T(0); }
    exact_arrange<T>(from[0], from[1], from[2], from[3], fours);
}

/// Adds the products of one four to a sum. A product of such factors is exact, so there are three
/// roundings: of each pair, of their sum and of the total.
METAL_FUNC float exact_add(float sum, float4 a, float4 b) {
    const float2 pairs = metal::fma(a.yw, b.yw, a.xz * b.xz);
    return sum + (pairs.x + pairs.y);
}

/// Four rows by four outputs, which one thread makes.
constant constexpr short exact_side = 4;
typedef float ExactPiece[exact_side][exact_side];

/// Adds the products of one four. `row(i)` and `column(j)` give the factors.
template <typename Row, typename Column>
METAL_FUNC void exact_add(thread ExactPiece& sum, Row row, Column column) {
    float4 a[exact_side], b[exact_side];
    for (short i = 0; i < exact_side; i++) { a[i] = float4(row(i)); }
    for (short j = 0; j < exact_side; j++) { b[j] = float4(column(j)); }
    for (short i = 0; i < exact_side; i++) {
        for (short j = 0; j < exact_side; j++) { sum[i][j] = exact_add(sum[i][j], a[i], b[j]); }
    }
}

/// MLX cut long sums into parts, then added these to zero in their order.
struct ExactParts {
    int size, count;

    /// Where the part of an input ends.
    METAL_FUNC int end(int input) const thread {
        const int part = metal::min(input / size, count - 1);
        return part + 1 < count ? (part + 1) * size : INT_MAX;
    }
};

/// Adds a finished part to those before it.
METAL_FUNC void exact_close(thread ExactPiece& total, thread ExactPiece& part) {
    for (short i = 0; i < exact_side; i++) {
        for (short j = 0; j < exact_side; j++) {
            total[i][j] = total[i][j] + part[i][j];
            part[i][j] = 0;
        }
    }
}

/// A tile of `tall` rows by 32 outputs. Its threads read the factors of 32 inputs for each other, and
/// those of the next ones while they use these. One thread reads 16 inputs of a row or an output.
template <typename T, short tall>
struct ExactTile {
    static constexpr constant short wide = 32, across = wide / exact_side, threads = tall / exact_side * across;
    static constexpr constant short steps = threads / tall;

    /// What the threads share. These are two arrays, because the compiler for M1 and M2 refuses a
    /// structure with BF16 vectors in threadgroup memory.
    typedef metal::vec<T, 4> Rows[2][tall][steps * exact_fours];
    typedef metal::vec<T, 4> Columns[2][wide][steps * exact_fours];
};

/// What a thread of such a tile does.
template <typename T, short tall>
struct ExactPlace {
    using Tile = ExactTile<T, tall>;
    /// The first row and output of its piece.
    int row, column;
    /// The row and the output that it reads.
    int readRow, readColumn;
    short thread_index;

    METAL_FUNC ExactPlace(uint2 tile, ushort thread_index) thread
        : row(tile.y * tall + thread_index / Tile::across * exact_side),
          column(tile.x * Tile::wide + thread_index % Tile::across * exact_side),
          readRow(tile.y * tall + thread_index / Tile::steps), readColumn(tile.x * Tile::wide + thread_index / Tile::steps),
          thread_index(thread_index) {}

    /// The sums of this thread's piece. `factors` reads 16 inputs from `k` on, and `factors.place(k)`
    /// is where MLX had them in its sum.
    template <typename Factors>
    METAL_FUNC void multiply(
        Factors factors, threadgroup typename Tile::Rows& tileRows, threadgroup typename Tile::Columns& tileColumns, int rows,
        int inputs, ExactParts parts, thread ExactPiece& total) const thread {
        constexpr short taken = Tile::steps * exact_step;
        const short down = thread_index / Tile::across * exact_side, right = thread_index % Tile::across * exact_side;
        const short reads = thread_index / Tile::steps, step = thread_index % Tile::steps;
        ExactPiece sum = {};
        int end = parts.end(factors.place(0));
        for (int k = 0; k < inputs + taken; k += taken) {
            const short next = k / taken % 2, now = 1 - next;
            const int from = k + step * exact_step;
            if (from < inputs) {
                // Nothing reads the factors of a row past the last one.
                if (readRow < rows) { factors.row(from, tileRows[next][reads] + step * exact_fours); }
                if (reads < Tile::wide) { factors.column(from, tileColumns[next][reads] + step * exact_fours); }
            }
            if (k > 0 && row < rows) {
                const int at = factors.place(k - taken);
                if (at >= end) {
                    exact_close(total, sum);
                    end = parts.end(at);
                }
                const short fours = metal::min((inputs - k + taken + exact_step - 1) / exact_step, int(Tile::steps)) * exact_fours;
                for (short q = 0; q < fours; q++) {
                    exact_add(
                        sum, [&](short i) { return tileRows[now][down + i][q]; },
                        [&](short j) { return tileColumns[now][right + j][q]; });
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        exact_close(total, sum);
    }
};
