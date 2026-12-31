// Whether this GPU's own functions give the bits of the reference. ExactMaths.h says why they may not. The
// engine asks once, and leaves these functions out if a single result differs.
#include <metal_stdlib>
#include "../ExactMaths.h"

#undef exp
#undef exp2
#undef log
#undef sin
#undef cos
#undef tanh
#undef pow

/// A number from `low` to `high`, spread evenly.
METAL_FUNC float exact_between(float low, float high, uint i) {
    uint bits = i * 0x9E3779B1u;
    bits = (bits ^ bits >> 15) * 0x85EBCA77u;
    return low + (high - low) * (float(bits >> 8) * 0x1p-24f);
}

/// Adds up the results that differ, for 256 inputs of each function in every thread.
[[kernel, max_total_threads_per_threadgroup(32)]] void vocello_exact_check_maths(
    device metal::atomic_uint* counts [[buffer(0)]], uint thread_index [[thread_position_in_grid]]) {
    uint2 count = 0;
    for (uint n = 0; n < 256; n++) {
        const uint i = thread_index * 256 + n;
        // A phase of the rotary tables is at most the number of a row. Half of these stay close to zero.
        const float power = exact_between(-24.0f, 24.0f, i), angle = power * (i & 1 ? 0x1p11f : 4.0f);
        const float curve = power * 0.375f, size = metal::fast::exp2(power);
        // The base also changes, so that the compiler cannot work out its logarithm.
        const float base = 2.0f + metal::abs(power) * 0x1p16f, exponent = power * 0x1p-5f;
        const float given[] = {
            metal::fast::exp2(power), metal::fast::exp(power), metal::precise::exp(power), metal::precise::sin(angle),
            metal::precise::cos(angle), metal::fast::sin(angle), metal::fast::cos(angle), metal::precise::tanh(curve),
            metal::precise::log(size), metal::fast::pow(base, exponent), metal::fast::divide(exponent, size)};
        const float portable[] = {
            exact_portable_exp2(power), exact_portable_exp(power), exact_portable_precise_exp(power), exact_portable_precise_sin(angle),
            exact_portable_cos(angle), exact_portable_sin(angle), exact_portable_cos(angle), exact_portable_tanh(curve),
            exact_portable_log(size), exact_portable_pow(base, exponent), exact_portable_quotient(exponent, size)};
        for (short f = 0; f < 11; f++) { count += uint2(as_type<uint>(given[f]) != as_type<uint>(portable[f]), 1); }
    }
    metal::atomic_fetch_add_explicit(&counts[0], count.x, metal::memory_order_relaxed);
    metal::atomic_fetch_add_explicit(&counts[1], count.y, metal::memory_order_relaxed);
}
