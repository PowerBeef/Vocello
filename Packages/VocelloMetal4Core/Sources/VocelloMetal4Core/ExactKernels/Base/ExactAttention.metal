// Attention of 3.2.1 over more than eight rows, on GPUs or systems without the
// accelerator path: prompts, then the speech decoder and encoder.
#include "../Upstream/utils.h"
#include "../Upstream/steel/attn/kernels/steel_attention.h"

instantiate_kernel(
    "steel_attention_bfloat16_bq32_bk16_bd128_wm4_wn1_maskbfloat16",
    attention, bfloat16_t, 32, 16, 128, 4, 1, bfloat16_t, float)

instantiate_kernel(
    "steel_attention_float32_bq32_bk32_bd64_wm4_wn1_maskfloat32",
    attention, float, 32, 32, 64, 4, 1, float, float)
