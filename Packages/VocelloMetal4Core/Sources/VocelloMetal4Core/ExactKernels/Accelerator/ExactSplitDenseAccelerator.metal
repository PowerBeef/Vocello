// FP32 products with a long input, computed in parts. Apart from the other dense
// products, because MLX gives both files the same function constants.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm_nax.h"
#include "../Upstream/steel/gemm/kernels/steel_gemm_splitk_nax.h"

// clang-format off
#define exact_split_dense(block, inputs, w) \
  instantiate_kernel("steel_gemm_splitk_nax_nt_float32_float32_bm" #block "_bn" #block "_bk" #inputs "_wm" #w "_wn" #w, \
                     gemm_splitk_nax, float, block, block, inputs, w, w, 0, 1)

exact_split_dense(64, 256, 2)
exact_split_dense(128, 512, 4)

// The mel filters over a short voice sample.
instantiate_kernel("steel_gemm_splitk_nax_nn_float32_float32_bm64_bn64_bk256_wm2_wn2",
                   gemm_splitk_nax, float, 64, 64, 256, 2, 2, 0, 0)
// clang-format on
