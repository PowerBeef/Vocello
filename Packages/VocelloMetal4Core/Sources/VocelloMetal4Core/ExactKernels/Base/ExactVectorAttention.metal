// Attention for one to eight query rows. MLX ships this file precompiled with
// fast math, unlike the kernels it compiles while running.
#pragma METAL fp math_mode(fast)
#include <metal_stdlib>
#include "../Upstream/utils.h"
#include "../Upstream/sdpa_vector.h"

using namespace metal;

instantiate_kernel("sdpa_vector_bfloat16_t_128_128", sdpa_vector, bfloat16_t, 128, 128)
instantiate_kernel("sdpa_vector_float_64_64", sdpa_vector, float, 64, 64)
instantiate_kernel("sdpa_vector_2pass_1_bfloat16_t_128_128", sdpa_vector_2pass_1, bfloat16_t, 128, 128)
instantiate_kernel("sdpa_vector_2pass_2_bfloat16_t_128", sdpa_vector_2pass_2, bfloat16_t, 128)
instantiate_kernel("sdpa_vector_2pass_1_float_64_64", sdpa_vector_2pass_1, float, 64, 64)
instantiate_kernel("sdpa_vector_2pass_2_float_64", sdpa_vector_2pass_2, float, 64)
