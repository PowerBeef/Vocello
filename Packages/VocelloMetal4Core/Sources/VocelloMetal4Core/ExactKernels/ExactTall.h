// A product on the GPU's neural accelerators in a shape that no product of 3.2.1 took. The file that
// includes this has to include gemm_nax.h of MLX first.
#pragma once

/// sum + a * transpose(b), for 32 rows, 16 outputs and 16 inputs. The pinned MLX has this shape too, but
/// describes it to Metal with rows and outputs swapped.
METAL_FUNC void exact_multiply_tall(
    thread mlx::steel::NAXTile<float, 2, 1>& sum, const thread mlx::steel::NAXTile<float, 2, 1>& a,
    const thread mlx::steel::NAXTile<float, 1, 1>& b) {
    constexpr auto shape = mpp::tensor_ops::matmul2d_descriptor(
        32, 16, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<shape, metal::execution_simdgroup> product;
    auto left = product.template get_left_input_cooperative_tensor<float, float, float>();
    auto right = product.template get_right_input_cooperative_tensor<float, float, float>();
    auto result = product.template get_destination_cooperative_tensor<
        metal::remove_addrspace_t<decltype(left)>, metal::remove_addrspace_t<decltype(right)>, float>();
    constexpr short held = mlx::steel::NAXTile<float, 2, 1>::kElemsPerFrag;
    STEEL_PRAGMA_UNROLL
    for (short i = 0; i < held; i++) {
        left[i] = a.val_frags[0][i];
        left[held + i] = a.val_frags[1][i];
        right[i] = b.val_frags[0][i];
        result[i] = sum.val_frags[0][i];
        result[held + i] = sum.val_frags[1][i];
    }
    product.run(left, right, result);
    STEEL_PRAGMA_UNROLL
    for (short i = 0; i < held; i++) {
        sum.val_frags[0][i] = result[i];
        sum.val_frags[1][i] = result[held + i];
    }
}
