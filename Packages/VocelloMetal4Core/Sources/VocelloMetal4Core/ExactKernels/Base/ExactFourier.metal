// The real Fourier transform of the speaker encoder's 1,024 sample windows.
#include "../Upstream/utils.h"
#include "../ExactMaths.h"
#include "../Upstream/fft.h"

instantiate_kernel("fft_mem_1024_float_float2", fft, 1024, float, float2)
