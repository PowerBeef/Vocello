// What the speech decoder of 3.2.1 did with the result of a convolution: it added the bias and
// the running signal, then computed the snake activation. MLX had a kernel for each step. Here the
// kernel of the convolution does them too, and each still rounds on its own. The file that includes
// this has to switch contraction off first.
#pragma once

/// Adds the signal in memory to the value.
constant bool exact_adds [[function_constant(0)]];
/// Writes the new signal.
constant bool exact_keeps [[function_constant(1)]];
/// Writes the activation of the new signal, which the next layer reads.
constant bool exact_activates [[function_constant(2)]];
constant bool exact_has_signal = exact_adds || exact_keeps;

/// The filter of an upsampling is in MLX's order, `[output, tap, input]`. The model file has
/// `[input, output, tap]`.
constant bool exact_ordered [[function_constant(3)]];
/// MLX summed the two taps of a phase in different parts, so one pass can take both.
constant bool exact_together [[function_constant(4)]];
/// The longest filter that SIMD groups can share.
constant constexpr short exact_most_taps = 16;

struct ExactFinish {
    device const float* bias;
    device float* signal;
    device const float* rate;
    device const float* share;
    device float* out;

    METAL_FUNC void operator()(float value, int channel, size_t index) const thread {
        value = value + bias[channel];
        if (exact_adds) { value = signal[index] + value; }
        if (exact_keeps) { signal[index] = value; }
        if (exact_activates) {
            float phase = value * rate[channel];
            float wave = metal::precise::sin(phase);
            float once = share[channel] * wave;
            float twice = once * wave;
            out[index] = value + twice;
        }
    }
};

struct ExactUpsamplingParams {
    int rows;
    int outputs;
    int inputs;
    int taps;
    int stride;
    /// MLX's product summed this many inputs apart from the others, in so many parts.
    int part;
    int parts;

    /// The part of an input of a tap.
    METAL_FUNC int place(int tap, int input) const constant {
        return metal::min((tap * inputs + input) / part, parts - 1);
    }
};

/// Adds a finished part of MLX's sum to the parts before it.
template <typename Tile>
METAL_FUNC void exact_close(thread Tile& total, thread Tile& sum) {
    STEEL_PRAGMA_UNROLL
    for (short i = 0; i < Tile::kNumFrags; i++) { total.val_frags[i] += sum.val_frags[i]; }
    sum.clear();
}
