// FP32 convolutions of the speech decoder, the watermark and the voice analysis.
// 3.2.1 used no accelerator for them.
#include "../Upstream/utils.h"
#include "../Upstream/steel/conv/conv.h"
#include "../Upstream/steel/conv/kernels/steel_conv.h"

// clang-format off
#define exact_convolution(rows, outputs, wm, wn) \
  instantiate_kernel("implicit_gemm_conv_2d_float32_bm" #rows "_bn" #outputs "_bk16_wm" #wm "_wn" #wn "_channel_l_filter_s", \
                     implicit_gemm_conv_2d, float, rows, outputs, 16, wm, wn, 0, 1)

// The samples are a single input channel.
instantiate_kernel("implicit_gemm_conv_2d_float32_bm32_bn32_bk16_wm2_wn2_channel_1_filter_l",
                   implicit_gemm_conv_2d, float, 32, 32, 16, 2, 2, 1, 0)
instantiate_kernel("implicit_gemm_conv_2d_float32_bm32_bn64_bk16_wm2_wn2_channel_1_filter_l",
                   implicit_gemm_conv_2d, float, 32, 64, 16, 2, 2, 1, 0)

exact_convolution(32, 8, 4, 1)
exact_convolution(32, 32, 2, 2)
exact_convolution(32, 64, 2, 2)
exact_convolution(64, 8, 4, 1)
exact_convolution(64, 64, 2, 2)
// clang-format on
