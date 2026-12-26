// Prompt attention of 3.2.1 on GPUs or systems without the accelerator path.
#include "../Upstream/utils.h"
#include "../Upstream/steel/attn/kernels/steel_attention.h"

instantiate_kernel(
    "steel_attention_bfloat16_bq32_bk16_bd128_wm4_wn1_maskbfloat16",
    attention, bfloat16_t, 32, 16, 128, 4, 1, bfloat16_t, float)
