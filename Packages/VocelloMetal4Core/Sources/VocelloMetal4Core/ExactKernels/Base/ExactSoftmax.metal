// The softmax of the speaker encoder's pooling. MLX has a second kernel for rows of
// more than 4,096 values.
#include "../Upstream/utils.h"
#include "../ExactMaths.h"
#include "../Upstream/softmax.h"

instantiate_kernel("block_softmax_float32", softmax_single_row, float, float)
instantiate_kernel("looped_softmax_float32", softmax_looped, float, float)
