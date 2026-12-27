// Quantized products of shipped 3.2.1, compiled from MLX's own kernels.
// MLX picks one of these from the row count, shape and GPU; see ExactKernelRules.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm.h"
#include "../Upstream/quantized_utils.h"
#include "../Upstream/quantized.h"

// clang-format off
#define exact_wide(bits, rows) \
  instantiate_kernel("affine_qmv_wide_bfloat16_t_gs_64_b_" #bits "_nv_" #rows "_kl_8_batch_0", \
                     affine_qmv_wide, bfloat16_t, 64, bits, rows, 8, 0)

#define exact_quantized(bits) \
  instantiate_kernel("affine_qmv_fast_bfloat16_t_gs_64_b_" #bits "_batch_0", \
                     affine_qmv_fast, bfloat16_t, 64, bits, 0, 0, 4) \
  exact_wide(bits, 2) exact_wide(bits, 3) exact_wide(bits, 4) exact_wide(bits, 5) \
  instantiate_kernel("affine_qmm_t_splitk_bfloat16_t_gs_64_b_" #bits "_alN_true", \
                     affine_qmm_t_splitk, bfloat16_t, 64, bits, 1) \
  instantiate_kernel("affine_qmm_t_bfloat16_t_gs_64_b_" #bits "_alN_true_batch_0", \
                     affine_qmm_t, bfloat16_t, 64, bits, 1, 0)

exact_quantized(4)
exact_quantized(8)
instantiate_kernel("affine_dequantize_bfloat16_t_gs_64_b_8", affine_dequantize, bfloat16_t, 64, 8)
// clang-format on
