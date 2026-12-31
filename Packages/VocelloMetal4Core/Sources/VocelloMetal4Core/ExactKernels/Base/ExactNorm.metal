// RMS normalisation. MLX ships this file with fast math. The order of its lines gives the digits of an M6. A compiler may
// still join a square and the sum, which changes nothing because the square of a BF16 value is exact in FP32. The width
// has to be a power of two, because another quotient would depend on the GPU.
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(on)
#include "../Upstream/rms_norm.metal"
