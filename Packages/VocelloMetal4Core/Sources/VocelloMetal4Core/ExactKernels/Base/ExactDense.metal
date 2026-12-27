// FP32 products of the speech decoder, the watermark and the voice analysis that
// 3.2.1 ran without the accelerator: one-row products, the sum of the parts of a
// split product, and every product of a GPU or system without accelerators.
#include "../Upstream/utils.h"
#include "../Upstream/gemv.h"
#include "../Upstream/steel/gemm/gemm.h"
#include "../Upstream/steel/gemm/kernels/steel_gemm_fused.h"
#include "../Upstream/steel/gemm/kernels/steel_gemm_splitk.h"

// clang-format off
instantiate_kernel("gemv_float32_bm4_bn1_sm1_sn32_tm4_tn4_nc0_axpby0", gemv, float, 4, 1, 1, 32, 4, 4, 0, 0)
instantiate_kernel("gemv_float32_bm4_bn1_sm1_sn32_tm4_tn4_nc0_axpby1", gemv, float, 4, 1, 1, 32, 4, 4, 0, 1)
instantiate_kernel("steel_gemm_splitk_accum_float32_float32", gemm_splitk_accum, float, float)
instantiate_kernel("steel_gemm_splitk_accum_float32_float32_axbpy", gemm_splitk_accum_axpby, float, float)

// Weights are transposed, except the mel filters. `d` GPUs have blocks of their own.
#define instantiate_whole(order, tb, bm, bn, bk, wm) \
  instantiate_kernel( \
      "steel_gemm_fused_" order "_float32_float32_bm" #bm "_bn" #bn "_bk" #bk "_wm" #wm "_wn2", \
      gemm, float, bm, bn, bk, wm, 2, false, tb, float)

instantiate_whole("nt", true, 64, 32, 32, 2)
instantiate_whole("nt", true, 64, 64, 16, 2)
instantiate_whole("nt", true, 32, 64, 16, 1)
instantiate_whole("nn", false, 64, 64, 16, 2)
instantiate_whole("nn", false, 64, 32, 32, 2)

#define instantiate_split(order, tb, bm, bn, even, mn, whole, k) \
  instantiate_kernel( \
      "steel_gemm_splitk_" order "_float32_float32_bm" #bm "_bn" #bn "_bk16_wm2_wn2_MN_" even "aligned_K_" whole "aligned", \
      gemm_splitk, float, float, bm, bn, 16, 2, 2, false, tb, mn, k)

#define instantiate_split_blocks(even, mn) \
  instantiate_split("nt", true, 16, 16, even, mn, "t", true) \
  instantiate_split("nt", true, 16, 32, even, mn, "t", true) \
  instantiate_split("nt", true, 32, 16, even, mn, "t", true) \
  instantiate_split("nt", true, 32, 32, even, mn, "t", true) \
  instantiate_split("nn", false, 16, 32, even, mn, "n", false) \
  instantiate_split("nn", false, 32, 32, even, mn, "n", false)

instantiate_split_blocks("t", true)
instantiate_split_blocks("n", false)
// clang-format on
