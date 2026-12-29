// FP32 products of the speech decoder, the watermark and the voice analysis that
// 3.2.1 made without the neural accelerators: those of one row, and the sum of the
// parts of a split product.
#include "../Upstream/utils.h"
#include "../Upstream/gemv.h"
#include "../Upstream/steel/gemm/gemm.h"
#include "../Upstream/steel/gemm/kernels/steel_gemm_splitk.h"

// clang-format off
instantiate_kernel("gemv_float32_bm4_bn1_sm1_sn32_tm4_tn4_nc0_axpby0", gemv, float, 4, 1, 1, 32, 4, 4, 0, 0)
instantiate_kernel("gemv_float32_bm4_bn1_sm1_sn32_tm4_tn4_nc0_axpby1", gemv, float, 4, 1, 1, 32, 4, 4, 0, 1)
instantiate_kernel("steel_gemm_splitk_accum_float32_float32", gemm_splitk_accum, float, float)
instantiate_kernel("steel_gemm_splitk_accum_float32_float32_axbpy", gemm_splitk_accum_axpby, float, float)
// clang-format on
