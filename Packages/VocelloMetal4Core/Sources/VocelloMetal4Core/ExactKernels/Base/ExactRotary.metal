// The rotary step of the code predictor and the speech decoder.
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
#include "../Upstream/utils.h"
#include "../ExactMaths.h"
#include "../ExactRotary.h"

// clang-format off
instantiate_kernel("rope_bfloat16", rope, bfloat16_t, int32_t)
instantiate_kernel("rope_float32", rope, float, int32_t)
