// FP32 products of the speech decoder that 3.2.1 ran on the neural accelerators.
#include "../Upstream/utils.h"
#include "../Upstream/steel/gemm/gemm_nax.h"
#include "../Upstream/steel/gemm/kernels/steel_gemm_fused_nax.h"

// clang-format off
#define exact_dense(rows, inputs, wm) \
  instantiate_kernel("steel_gemm_fused_nax_nt_float32_float32_bm" #rows "_bn128_bk" #inputs "_wm" #wm "_wn4", \
                     gemm, float, rows, 128, inputs, wm, 4, 0, 1)

exact_dense(128, 512, 4)
// Max and Ultra GPUs.
exact_dense(64, 256, 2)
exact_dense(64, 64, 2)
// clang-format on
