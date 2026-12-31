// The exponential, logarithm, sine, cosine, hyperbolic tangent and power of the GPUs that gave the
// reference its samples. Metal leaves the last bits of these functions to each GPU. An A16 gives other
// bits than an M6 or an A19 Pro, and one of them changes a whole reading. These follow the M6 with sums,
// products and whole numbers, which every GPU computes in the same way. They gave its bits for every FP32
// number, except that results below 2^-126 are zero and angles have to stay below 2^21. The quick quotient of
// two numbers belongs to them. It gave its bits for every divisor from 2^-100 to 2^100, each with one dividend.
//
// A GPU whose own functions give these bits keeps them, as `ExactCheckMaths.metal` finds out. Include this
// after MLX's `utils.h` and before its other files. The last lines give the functions their usual names there.
#pragma once
#include <metal_stdlib>

/// `value` = base + start + slope * x + square * x^2 + cube * x^3, for x from 0 to 1 along one segment.
struct ExactSegment {
    int base, start, slope, square, cube;
};

#include "ExactMathsTables.h"

/// Whether to leave the GPU's own functions out. The host says so for every pipeline.
constant bool exact_portable_maths [[function_constant(1000)]];

/// The value of a curve for one of its 2^23 inputs. The segments miss a few values by one or two. A list has
/// these, by the first 11 bits of the input. It matters only near a step, so few inputs look there.
template <typename Curve>
METAL_FUNC int exact_curve(uint input) {
    constexpr int rest = 23 - Curve::bits;
    constant ExactSegment& s = Curve::segments()[input >> rest];
    const uint x = input << (32 - rest);
    const int half_x = int(x >> 1);
    const int square = s.square + metal::mulhi(s.cube, half_x);
    const int slope = s.slope + metal::mulhi(2 * square, half_x);
    const int value = s.start + int(metal::mulhi(uint(slope), x) - (slope < 0 ? x : 0u));
    int result = s.base + (value >> Curve::shift);

    const int part = value & ((1 << Curve::shift) - 1);
    if (part < Curve::margin || part >= (1 << Curve::shift) - Curve::margin) {
        const uint low = input & 4095;
        uint first = Curve::starts()[input >> 12], last = Curve::starts()[(input >> 12) + 1];
        while (first < last) {
            const uint middle = (first + last) / 2;
            const uint entry = (Curve::missed()[middle / 2] >> (middle % 2 * 16)) & 0xFFFF;
            if ((entry & 4095) == low) {
                result += int(entry << 16) >> 28;
                break;
            }
            if ((entry & 4095) < low) { first = middle + 1; } else { last = middle; }
        }
    }
    return result;
}

METAL_FUNC float exact_portable_exp2(float x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    if (!(x < 128.0f)) { return x + INFINITY; }
    if (x < -126.0f) { return 0.0f; }
    const float steps = x * 0x1p23f;
    const int fixed = metal::abs(steps) < 1.0f ? 0 : int(metal::floor(steps));
    return as_type<float>((uint((fixed >> 23) + 127) << 23) | uint(exact_curve<ExactPower>(uint(fixed) & 0x7FFFFF)));
}

METAL_FUNC float exact_portable_exp(float x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    return exact_portable_exp2(x * 0x1.715476p+0f);
}

/// The precise form also counts what the product with log2(e) lost.
METAL_FUNC float exact_portable_precise_exp(float x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float high = x * 0x1.715476p+0f, power = exact_portable_exp2(high);
    if (power == 0.0f || !(power < INFINITY)) { return power; }
    const float low = metal::fma(x, 0x1.4ae0cp-26f, metal::fma(x, 0x1.715476p+0f, -high));
    return metal::fma(power, low * 0x1.62e43p-1f, power);
}

/// The sine of `x`, or of `x` and a quarter turn. One curve has sin(pi / 2 * t) / t for t from 0 to 1.
METAL_FUNC float exact_portable_wave(float x, int quarters) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    // No phase of the engine comes near this.
    if (!(metal::abs(x) < 0x1p21f)) { return quarters ? metal::precise::cos(x) : metal::precise::sin(x); }
    const float whole = metal::fma(x, 0x1.45f306p-1f, 0x1.8p23f) - 0x1.8p23f;
    const float rest =
        metal::fma(x, 0x1.529fc2p-52f, metal::fma(x, 0x1.b9391p-26f, metal::fma(x, 0x1.45f306p-1f, -whole)));
    const int quadrant = (int(whole) + quarters) & 3;
    const bool odd = quadrant & 1;
    const float t = odd ? 1.0f - metal::abs(rest) : metal::abs(rest);
    const float y = t < 1.0f ? t * (float(0xC90FDB - exact_curve<ExactWave>(uint(t * 0x1p23f))) * 0x1p-23f) : 1.0f;
    return (quadrant >= 2) != (!odd && rest < 0.0f) ? -y : y;
}

METAL_FUNC float exact_portable_precise_sin(float x) { return metal::abs(x) <= 0x1p-12f ? x : exact_portable_wave(x, 0); }
METAL_FUNC float exact_portable_sin(float x) { return metal::abs(x) < 0x1p-12f ? x : exact_portable_wave(x, 0); }
METAL_FUNC float exact_portable_cos(float x) { return exact_portable_wave(x, 1); }

/// The quick 1 / x of the reference, which is not always the nearest value. For normal positive numbers.
METAL_FUNC float exact_portable_inverse(float x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint bits = as_type<uint>(x);
    return float(0x1000000 - exact_curve<ExactInverse>(bits & 0x7FFFFF)) * 0x1p-24f
        * as_type<float>((254 - (bits >> 23)) << 23);
}

/// The quick a / b of the reference, for normal positive `b`.
METAL_FUNC float exact_portable_quotient(float a, float b) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    return a * exact_portable_inverse(b);
}

/// Up to 1.25 the GPU's own function is a polynomial, and from 8.32 it is 1. An A16 agreed with the M6 there.
METAL_FUNC float exact_portable_tanh(float x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    if (!(metal::abs(x) > 1.25f) || metal::abs(x) >= 0x1.0a2b24p+3f) { return metal::precise::tanh(x); }
    const float power = exact_portable_precise_exp(2.0f * metal::abs(x));
    return metal::copysign((power - 1.0f) * exact_portable_inverse(power + 1.0f), x);
}

/// For normal positive numbers. The curve has log2 of the digits in units of 2^-28. The GPU drops what does
/// not fit in FP32 instead of rounding.
METAL_FUNC float exact_portable_log2(float x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint bits = as_type<uint>(x), digits = bits & 0x7FFFFF;
    const int exponent = int(bits >> 23) - 127;
    if (digits == 0) { return float(exponent); }
    // The middle of a unit, which is never the edge of a result.
    const long fixed = (long(exponent) << 29) + long(2 * exact_curve<ExactLogarithm>(digits) + 1);
    const ulong size = ulong(metal::abs(fixed));
    const int drop = 40 - int(metal::clz(size));
    const float y = float(uint(drop > 0 ? size >> drop : size << -drop)) * as_type<float>(uint(drop + 98) << 23);
    return fixed < 0 ? -y : y;
}

/// Close to 1 the reference is a polynomial.
METAL_FUNC float exact_portable_log(float x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    if (!(x >= 0x1p-126f && x < INFINITY)) { return metal::precise::log(x); }
    if (x > 0.953125f && x < 1.0625f) {
        const float t = x - 1.0f;
        const float slope = metal::fma(t, metal::fma(t, 0x1.8e09f0p-3f, -0x1.00893cp-2f), 0x1.55589cp-2f);
        return t * metal::fma(t, metal::fma(t, slope, -0x1.ffffe8p-2f), 1.0f);
    }
    return exact_portable_log2(x) * 0x1.62e43p-1f;
}

/// For a positive `base` that is not close to 1.
METAL_FUNC float exact_portable_pow(float base, float exponent) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    return exponent == 1.0f ? base : exact_portable_exp2(exponent * exact_portable_log2(base));
}

// Each name in the place where MLX's files look for it. These keep the GPU's own function, and no kernel of the
// engine calls them: FP16 everywhere, BF16 except in `metal::exp`, and `metal::log` and `metal::tanh`.
#define EXACT_KEEP(name) \
    template <typename T> \
    METAL_FUNC T exact_##name(T x) { return name(x); }
#define EXACT_PORTABLE(name, portable) \
    METAL_FUNC float exact_##name(float x) { return exact_portable_maths ? portable(x) : name(x); }

namespace metal {
namespace fast {
EXACT_PORTABLE(exp, exact_portable_exp)
EXACT_PORTABLE(exp2, exact_portable_exp2)
EXACT_PORTABLE(sin, exact_portable_sin)
EXACT_PORTABLE(cos, exact_portable_cos)
METAL_FUNC float4 exact_exp2(float4 x) {
    return exact_portable_maths
        ? float4(exact_portable_exp2(x[0]), exact_portable_exp2(x[1]), exact_portable_exp2(x[2]), exact_portable_exp2(x[3])) : exp2(x);
}
}  // namespace fast

namespace precise {
EXACT_KEEP(exp)
EXACT_KEEP(log)
EXACT_KEEP(sin)
EXACT_KEEP(cos)
EXACT_KEEP(tanh)
EXACT_PORTABLE(exp, exact_portable_precise_exp)
EXACT_PORTABLE(log, exact_portable_log)
EXACT_PORTABLE(sin, exact_portable_precise_sin)
EXACT_PORTABLE(cos, exact_portable_cos)
EXACT_PORTABLE(tanh, exact_portable_tanh)
}  // namespace precise

EXACT_KEEP(exp)
EXACT_KEEP(exp2)
EXACT_KEEP(log)
EXACT_KEEP(sin)
EXACT_KEEP(cos)
EXACT_KEEP(tanh)
METAL_FUNC float exact_exp(float x) { return fast::exact_exp(x); }
METAL_FUNC float exact_exp2(float x) { return fast::exact_exp2(x); }
METAL_FUNC float exact_sin(float x) { return fast::exact_sin(x); }
METAL_FUNC float exact_cos(float x) { return fast::exact_cos(x); }
METAL_FUNC bfloat exact_exp(bfloat x) { return bfloat(fast::exact_exp(float(x))); }
METAL_FUNC float exact_quotient(float a, float b) {
    return exact_portable_maths ? exact_portable_quotient(a, b) : fast::divide(a, b);
}
METAL_FUNC float exact_pow(float base, float exponent) {
    return exact_portable_maths ? exact_portable_pow(base, exponent) : pow(base, exponent);
}
template <typename T>
METAL_FUNC T exact_pow(T base, T exponent) { return pow(base, exponent); }
}  // namespace metal

#undef EXACT_KEEP
#undef EXACT_PORTABLE

#define exp exact_exp
#define exp2 exact_exp2
#define log exact_log
#define sin exact_sin
#define cos exact_cos
#define tanh exact_tanh
#define pow exact_pow
