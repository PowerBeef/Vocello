---
name: vocello-parity
description: Match shipped 3.2.1 MLX speech in the Metal 4 engine by porting whole MLX kernels. Use for any R400-10 parity work, numerical mismatch, replay study or kernel port.
---

# Parity with 3.2.1

The goal is `R400-10`: the same request and seed gives the same samples as the signed 3.2.1 CLI.
3.2.1 is the quality target, including its mistakes. Do not try to improve on its readings.
What is ported, what remains and the open decisions are in `docs/reference/claude-takeover-plan.md`.
Check that table first, then `docs/development-progress.md` for the current step.

## Method

1. **Read the kernel first.** The pinned MLX source is the specification: core 0.32.2 through
   mlx-swift 0.32.3, at the `v3.2.1` pins. Installed Python MLX is a different version and cannot
   act as the reference. Neither can current upstream MLX or a general MLX guide.
2. **Find which kernel ran.** MLX picks quantized kernels from the row count, matrix shape, bits,
   GPU generation and OS. A rule that fits one row can be wrong for 55. See the table below.
3. **Feed Metal the saved MLX input.** Test each operation on its own so that an early difference
   cannot hide a later one.
4. **Report every operation.** Give the exact-match count for each. Never stop at the first
   differing value, and never open a study for a single value.
5. **Port the family.** Copy the arithmetic, partitioning, data types and rounding order into the
   ahead-of-time Metal library with the MIT notice. Do not add MLX to a product.
6. **Then run freely.** A replay on saved inputs proves one operation. Only matching codes and final
   PCM from the engine's own run prove parity.

## Kernel choice on GPU generation 17 or later, OS 26.2 or later

Below the batch limit (33 rows up to 2,048 dimensions, 25 up to 4,096, otherwise 13; the `d` GPUs
differ) MLX uses `qmv`. From the limit up it uses split-K if there is more than one partition, else
the accelerator path (`nax`) when the inner dimension is a multiple of 64, else steel `qmm`.

| Kernel | Rounding |
| --- | --- |
| `qmv` | Exact dequantized weights, FP32 sum, one BF16 rounding |
| split-K | Weights rounded to BF16, each partition rounded to BF16, then a BF16 running sum |
| `nax` | Exact when MLX's source is compiled for 26.2 or later, not for 26.0. Phones need generation 18 |

The `nax` kernels are compiled from source inside the 3.2.1 binary, so the shipped metallib does not
list them.

**Do not write a kernel by hand to imitate one of these.** MLX's own source, compiled ahead of time,
gave the recorded bits for 188 of the 189 kernels in one full request. The other one had no saved
inputs. What decides the result is the build:

- Safe math with fast FP32 functions, Metal 4.0. The files MLX ships precompiled (norms, vector
  attention, random, convolution) also start with `#pragma METAL fp math_mode(fast)`. That pragma lets each GPU's compiler
  pick the order of a sum, so the engine has those kernels in strict math with the order of the M6 (`ExactVectorAttention.h`,
  `ExactLayerNorm.h`, `ExactRotary.h`). For a new one find that order with FP32 inputs and compare with MLX's file.
- 26.0 for the base kernels and 26.2 for the accelerator kernels, in two libraries.
- On accelerator GPUs an FP32 matrix product runs in TF32: each factor loses its low 13 bits. This
  sets the rotary phase of every prompt row. One-row steps use full FP32.

**The accelerators on ordinary GPU cores.** MLX called one operation, `matmul2d` with 16 products for each value. An FP32
factor loses its low 13 bits and a BF16 factor none. The products add up as (0 1)+(8 9), (2 3)+(10 11), (4 5)+(12 13) and
(6 7)+(14 15), each pair as an exact sum rounded once, and the four groups go onto the FP32 sum one after the other. MLX's own
files, compiled with a stand-in for Apple's header that follows this rule, gave the bits of the accelerators on this M6. So do
direct kernels with this rule, in an eighth of the time. They are the one exception to the warning above, because the
accelerator of this Mac can check them on any input. The engine has such a second kernel for every product that 3.2.1 made on
the accelerators (`ExactAddition.h`, `ExactProducts.metal`, `ExactAttention.metal`, `ExactUpsampling.metal`). Probe and
stand-in: `r400-10-emulate-dec28-01`. Checks of the kernels in the engine: `check/` in `r400-10-reference-dec29-01`.

The ported kernels are in `Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactKernels`, and
`ExactKernelRules` holds the choices of the reference for every device. `ExactPrompt`, `ExactTalker`, `ExactPredictor`, `ExactSampler` and
`ExactGenerator` run them, `ExactMimiDecoder` decodes the codes, `ExactSpeech` streams a take with both and
`ExactAudioSeal` adds the watermark.
`ExactSpeakerEncoder` and `ExactMimiEncoder` analyse a new Clone voice.
Extend these for a new family. Joined steps are safe for plain BF16 operations as long as every separate
rounding stays. In FP32 a joined step also needs `#pragma METAL fp contract(off)`, or a product and a sum
become one rounding.

## Comparing with 3.2.1

- **Truth.** Take operations and codes from a recorder run whose PCM equals the signed take. A
  metadata-only run hashes every operation in 4 to 5 minutes. Each drawn code is one integer, so its
  value can be recovered from its hash. Recorder and scripts: `r400-10-recorder-dec26-04`, and
  `record.py` and `codes.py` in `r400-10-port-dec26-07`.
- **Without accelerators.** `QWENVOICE_DEBUG=1 QWENVOICE_NEURAL_ACCELERATORS=off` makes the CLI run the kernels of a chip
  without them. The samples must stay those of signed 3.2.1 on this Mac. Compare both ways after every change to an `Exact*`
  file. What 3.2.1 chose on other chips (`MLX_METAL_GPU_ARCH`) is no reference any more.
- **As an older GPU.** `QWENVOICE_DEBUG=1 QWENVOICE_GPU_MATHS=off` also replaces the GPU's own `exp`, `sin` and similar
  functions by those of `ExactMaths.h`, which an A16 and probably an M1 or M2 need. Compare this way after every change to
  a kernel that calls one or divides. Parts of the comparison: `cli/parts.sh` in `r400-10-maths-dec30-01`.
- **Compilers of older GPUs.** `xcrun metal-tt` compiles a library for a GPU by its name. The package test uses it for M1 to M4
  and for iPhones before the A19.
- **Inputs.** Give the engine what 3.2.1 gave it. The app first replaced curly apostrophes and quotes
  and normalized the text (`SpokenTextPlanning.swift` at `v3.2.1`). Check token hashes before blaming
  a kernel.
- **Modes.** 3.2.1 laid out each mode differently, and its decoding steps depended on the mode and the device. Its row counts
  include tokens that it then dropped, so build the same lists. `r400-10-port-dec27-12/fresh.py` makes the
  tokens and instructions of every mode, and its test compares finished audio.
- **Codes before sound.** Audio similarity cannot show whether codes match. Identical codes gave
  correlations from -0.07 to 0.96 while the audio stage was not ported. The signed app also trims silence.
- **Values before codes.** The codes of a voice sample agreed while the speech encoder ran a wrong kernel. The recorder
  hashes the result of every operation, so compare the FP32 values of a stage that ends in whole numbers. Scripts:
  `r400-10-encoder-dec28-01`. A product that 3.2.1 made as one keeps the kernel of the whole, even when the file splits it.
- **Audio.** Compare the finished samples with the signed recordings, not the files, which carry a date.
  The test in `r400-10-port-dec27-07` goes from tokens and seed to finished samples for 28 signed
  readings in 40 seconds, and its `fresh.py` makes more with the signed CLI. When one differs,
  `r400-10-port-dec27-05` compares each decoding step with the recordings.
- **After the decoder.** 3.2.1 trimmed silence, limited the level, rounded to 16 bits, then added the
  watermark to the values it read back. The product's trimming and limiter are unchanged since 3.2.1.
- **After a change** to an `Exact*` file, repeat the replay under a new study ID.

## Running a study

- Use one study per question, under `build/private/qc/<id>/`. Follow "Private replay builds" in
  `docs/reference/development-workflow.md`. Run `scripts/dev.sh storage` first, because a cold build
  needs 23 GiB free. Never delete older studies to make room without the maintainer's approval.
- Work on saved arrays with the locked QC interpreter in isolated mode before building anything.
- Keep failures. Seal finished evidence with `evidence.sha256`. Keep audio, prompts and transcripts local.
- For Metal faults use the `using-metal-validation`, `using-gpucapture` and `using-gpudebug` skills.
  For kernels use `creating-metal4-shader-pipelines`.
- Both apps and the CLI run the exact path. For the Mac app and the CLI the maintainer accepted an exact match
  with 3.2.1 in place of the RF-57 screen of `docs/reference/qc.md`. Any other change of product samples
  still needs that screen.
- For delivered audio use `scripts/pcm_identity.py compare-release --session NEW_ID`, with the procedure in
  `docs/reference/telemetry-and-benchmarking.md`. Refusals count as outcomes. It needs a commit and takes the CLI, so
  it covers the whole product path of the Mac. For the iPhone compare takes of its app with the CLI of the same commit.

## When to stop

- Three attempts on one family without new matches: record it and move to the next family.
- The accelerator kernel cannot be reproduced on saved prompt inputs: stop and report before
  porting more families.
- State results per device class. An imitated chip is not that chip, and Mac results say nothing about a
  real iPhone. The maintainer wants the accelerators used wherever a device has them, older devices
  supported, and one reference for all of them: 3.2.1 with neural accelerators, as on this M6. See
  "One reference for every chip" in the plan.

## Recording results

Update the current state in `docs/development-progress.md` and replace what it supersedes. Do not
append a dated section. Say what was measured, on which commit, and whether it was CPU, Metal
replay or a free run.
