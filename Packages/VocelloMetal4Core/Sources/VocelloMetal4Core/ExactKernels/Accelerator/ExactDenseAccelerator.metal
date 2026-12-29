// FP32 products of the speech decoder and the voice analysis that 3.2.1 ran on the neural accelerators.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm_nax.h"
#include "../Upstream/steel/gemm/kernels/steel_gemm_fused_nax.h"

// clang-format off
#define exact_dense(order, transposed) \
  instantiate_kernel("steel_gemm_fused_nax_" #order "_float32_float32_bm128_bn128_bk512_wm4_wn4", \
                     gemm, float, 128, 128, 512, 4, 4, 0, transposed)

exact_dense(nt, 1)
// The mel filters, whose weight is not transposed.
exact_dense(nn, 0)
// clang-format on
