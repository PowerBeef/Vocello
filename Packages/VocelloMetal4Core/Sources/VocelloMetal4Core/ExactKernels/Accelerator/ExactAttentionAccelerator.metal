// Prompt attention that 3.2.1 ran on the GPU's neural accelerators.
#include "../Upstream/utils.h"
#include "../Upstream/steel/attn/kernels/steel_attention_nax.h"

instantiate_kernel(
    "steel_attention_bfloat16_bq64_bk32_bd128_wm4_wn1_maskbfloat16",
    attention_nax, bfloat16_t, 64, 32, 128, 4, 1, bfloat16_t)
