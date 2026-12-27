// FP32 convolutions of the speech decoder. 3.2.1 used no accelerator for them.
#include "../Upstream/utils.h"
#include "../Upstream/steel/conv/conv.h"
#include "../Upstream/steel/conv/kernels/steel_conv.h"

// clang-format off
#define exact_convolution(rows, outputs, wm, wn) \
  instantiate_kernel("implicit_gemm_conv_2d_float32_bm" #rows "_bn" #outputs "_bk16_wm" #wm "_wn" #wn "_channel_l_filter_s", \
                     implicit_gemm_conv_2d, float, rows, outputs, 16, wm, wn, 0, 1)

exact_convolution(32, 8, 4, 1)
exact_convolution(32, 64, 2, 2)
exact_convolution(64, 8, 4, 1)
exact_convolution(64, 64, 2, 2)
// clang-format on
