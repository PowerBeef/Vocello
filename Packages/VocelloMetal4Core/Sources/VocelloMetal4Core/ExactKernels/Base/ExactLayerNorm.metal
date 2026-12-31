// Layer normalisation.
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
#include "../ExactLayerNorm.h"

// clang-format off
instantiate_kernel("layer_normfloat32", layer_norm_single_row, float)
