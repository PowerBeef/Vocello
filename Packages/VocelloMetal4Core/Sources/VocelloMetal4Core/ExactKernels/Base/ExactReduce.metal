// Sums compiled from MLX's own reductions: the split-K partitions in BF16, and in
// FP32 those of the speech decoder, the watermark and the voice analysis. MLX picks
// a kernel from the number of rows, and each adds in its own order.
#include "../Upstream/utils.h"
#include "../Upstream/reduce_utils.h"
#include "../Upstream/reduce.h"

instantiate_kernel(
    "col_reduce_small_1_reduce_sumbfloat16",
    col_reduce_small, bfloat16_t, bfloat16_t, Sum<bfloat16_t>, int, 1)
instantiate_kernel(
    "col_reduce_small_1_reduce_sumfloat32",
    col_reduce_small, float, float, Sum<float>, int, 1)
instantiate_kernel(
    "row_reduce_small_1_reduce_sumfloat32",
    row_reduce_small, float, float, Sum<float>, int, 1)
instantiate_kernel(
    "row_reduce_looped_1_reduce_sumfloat32",
    row_reduce_looped, float, float, Sum<float>, int, 1)
instantiate_kernel(
    "row_reduce_simple_sumfloat32",
    row_reduce_simple, float, float, Sum<float>)
instantiate_kernel(
    "col_reduce_looped_1_32_32_reduce_sumfloat32",
    col_reduce_looped, float, float, Sum<float>, int, 1, 32, 32)
instantiate_kernel(
    "col_reduce_2pass_1_32_32_reduce_sumfloat32",
    col_reduce_2pass, float, float, Sum<float>, int, 1, 32, 32)
