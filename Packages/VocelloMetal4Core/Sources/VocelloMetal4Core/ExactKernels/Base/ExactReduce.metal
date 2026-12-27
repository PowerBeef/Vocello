// Sums compiled from MLX's own reductions: the split-K partitions in BF16, and the
// mean square of the speech decoder's normalisation in FP32.
#include "../Upstream/utils.h"
#include "../Upstream/reduce_utils.h"
#include "../Upstream/reduce.h"

instantiate_kernel(
    "col_reduce_small_1_reduce_sumbfloat16",
    col_reduce_small, bfloat16_t, bfloat16_t, Sum<bfloat16_t>, int, 1)
instantiate_kernel(
    "row_reduce_looped_1_reduce_sumfloat32",
    row_reduce_looped, float, float, Sum<float>, int, 1)
