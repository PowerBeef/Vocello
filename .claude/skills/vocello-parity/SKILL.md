---
name: vocello-parity
description: Match shipped 3.2.1 MLX speech in the Metal 4 engine by porting whole MLX kernels. Use for any R400-10 parity work, numerical mismatch, replay study or kernel port.
---

# Parity with 3.2.1

The goal is `R400-10`: the same request and seed gives the same samples as the signed 3.2.1 CLI.
Phases and open decisions are in `docs/reference/claude-takeover-plan.md`. Check its status line
before starting a phase, and `docs/development-progress.md` for the current step.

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
| `nax` | Not reproduced yet. Phones need generation 18 |

The `nax` kernels are compiled from source inside the 3.2.1 binary, so the shipped metallib does not
list them. The split-K rule was checked on the CPU against saved arrays, not on Metal.

## Running a study

- Use one study per question, under `build/private/qc/<id>/`. Follow "Private replay builds" in
  `docs/reference/development-workflow.md`. Run `scripts/dev.sh storage` first, because a cold build
  needs 23 GiB free. Never delete older studies to make room without the maintainer's approval.
- Work on saved arrays with the locked QC interpreter in isolated mode before building anything.
- Keep failures. Seal finished evidence with `evidence.sha256`. Keep audio, prompts and transcripts local.
- For Metal faults use the `using-metal-validation`, `using-gpucapture` and `using-gpudebug` skills.
  For kernels use `creating-metal4-shader-pipelines`.
- Changing product samples still needs the RF-57 screen in `docs/reference/qc.md`.
- For delivered audio use `scripts/dev.sh compare-release`, with the procedure in
  `docs/reference/telemetry-and-benchmarking.md`. Refusals count as outcomes.

## When to stop

- Three attempts on one family without new matches: record it and move to the next family.
- The accelerator kernel cannot be reproduced on saved prompt inputs: stop and report before
  porting more families.
- State results per device class. Mac results say nothing about the iPhone.

## Recording results

Update the current state in `docs/development-progress.md` and replace what it supersedes. Do not
append a dated section. Say what was measured, on which commit, and whether it was CPU, Metal
replay or a free run.
