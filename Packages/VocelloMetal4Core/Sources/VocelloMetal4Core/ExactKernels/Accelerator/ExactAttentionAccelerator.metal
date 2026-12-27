// Attention over many rows that 3.2.1 ran on the GPU's neural accelerators: the
// Talker's prompt in BF16 and the speech decoder in FP32.
#include "../Upstream/utils.h"
#include "../Upstream/steel/attn/kernels/steel_attention_nax.h"

instantiate_kernel(
    "steel_attention_bfloat16_bq64_bk32_bd128_wm4_wn1_maskbfloat16",
    attention_nax, bfloat16_t, 64, 32, 128, 4, 1, bfloat16_t)
instantiate_kernel(
    "steel_attention_float32_bq64_bk32_bd64_wm4_wn1_maskfloat32",
    attention_nax, float, 64, 32, 64, 4, 1, float)
