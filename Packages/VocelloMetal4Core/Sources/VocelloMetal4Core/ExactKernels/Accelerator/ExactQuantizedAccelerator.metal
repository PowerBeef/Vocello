// Quantized products that 3.2.1 ran on the GPU's neural accelerators. They round
// as 3.2.1 did only when compiled for macOS or iOS 26.2 and later, which is also
// where MLX started using them, so they live in their own library.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm_nax.h"
#include "../Upstream/quantized_utils.h"
#include "../Upstream/quantized_nax.h"

// clang-format off
#define exact_accelerated(bits, rows) \
  instantiate_kernel("affine_qmm_t_nax_bfloat16_t_gs_64_b_" #bits "_bm" #rows "_bn64_bk64_wm2_wn2_alN_true_batch_0", \
                     affine_qmm_t_nax, bfloat16_t, 64, bits, 1, 0, rows, 64, 64, 2, 2)

exact_accelerated(4, 32)
exact_accelerated(4, 64)
exact_accelerated(8, 32)
exact_accelerated(8, 64)
// clang-format on
