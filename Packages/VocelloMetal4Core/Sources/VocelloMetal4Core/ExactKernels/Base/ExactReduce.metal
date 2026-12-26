// BF16 sum of the split-K partitions, compiled from MLX's own reduction.
#include "../Upstream/utils.h"
#include "../Upstream/reduce_utils.h"
#include "../Upstream/reduce.h"

instantiate_kernel(
    "col_reduce_small_1_reduce_sumbfloat16",
    col_reduce_small, bfloat16_t, bfloat16_t, Sum<bfloat16_t>, int, 1)
