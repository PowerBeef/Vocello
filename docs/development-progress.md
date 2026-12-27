---
status: active
owner: backend-and-platform
reviewed: 2026-12-26
summary: Current resume checkpoint. config/roadmap.json owns open work, config/roadmap-archive.json holds finished work, and older checkpoints live in Git history.
sourceOfTruth:
  - config/roadmap.json
  - config/runtime-refactor-contract.json
---
# Vocello development checkpoint

Only `config/roadmap.json` assigns work. This page holds the current state. Replace what a new
result supersedes instead of adding a dated entry. Earlier entries are in Git:
[December 22 and before](https://github.com/PowerBeef/Vocello/blob/0bd7112f/docs/development-progress.md),
then `0a63f634` (November 16 to 25), `3eeed981` (October 26 to November 15), `20533a12`
(October 23 to 25) and `a0597deb` for everything older.

## Resume now

### December 26, 2026 · The ported Talker, predictor and draws match 3.2.1

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes. Parity is not reached: 0 of 22 delivered recordings match, and
the product still uses the old path.

- **Talker.** `ExactTalker` ran the 54 Talker passes of one recorded Clone request: prompts of 221
  and 236 rows, then 52 one-row steps with its own growing cache. The final state and all 3,072
  scores of the last row matched bit for bit in every pass. For the 221-row prompt all 28 layers
  matched on every row. The Xcode-built shader bundles gave the same result. Each pass received the
  recorded 3.2.1 embeddings, so this is not a free run. A repeat after the shared code moved to
  `ExactLayers.swift` matched again.
- **Predictor.** `ExactPredictor` ran all 54 recorded frames, 15 passes each in one submission. Every
  score, draw point and code, and every recorded embedding sum, matched bit for bit. Each frame
  received the recorded Talker state, first code embedding and random bits.
- **Draws.** `ExactSampler` matched the probabilities, point and code of all 53 ordinary Talker draws
  in the request. The two warm-up draws used top-p, which is not ported. The Threefry key chain gave
  all 863 recorded values. The predictor's draw keeps constants that MLX had shortened to seven digits.
- **Kernels.** MLX's own source, compiled ahead of time and dispatched through Metal 4, matched the
  recording for 188 of the 189 kernels in that request. The other one had no saved inputs. The
  [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the build settings
  that decide this.
- **Imprecision to keep.** On accelerator GPUs 3.2.1 computed the prompt's rotary phase with 11
  significant bits. The port reproduces it.
- **Where it runs.** Nothing calls these three yet. Its shader bundles are built beside the
  development CLI only. The apps and the packaged CLI are unchanged.
- **Limits.** One request on one Mac (`applegpu_g18g`). No iPhone, older GPU, Built-in or Voice Design
  result. The rotating cache, prompts under 33 rows and the two-pass attention for 4,096 rows or more
  have not been compared. Speed, memory and energy are not measured.
- **Next.** Port the prompt's text and code embeddings. With those, one request can generate its own codes. Clone encoders, FP32 Mimi and AudioSeal follow.
  See the [plan](reference/claude-takeover-plan.md).

### Working state

- **Product.** The shipping engine and QC harness are unchanged. Keep 3.2.1 public and 4.0 on hold.
  Keep the seeds fixed and follow RF-57 before changing product samples.
- **Output check.** Use the [independent comparison](reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal).
  At `6ecfcca2` both engines refused the same Korean seed twice. Metal stopped one section earlier.
- **Saved evidence.** All 8,122 entries in 45 parity studies verified on December 26. Keep
  `r400-10-recorder-dec26-02`, `-03` and `-04` (every recorded 3.2.1 operation),
  `r400-10-aot-dec26-04` (kernel replays), `r400-10-port-dec26-01` to `-04` (Talker, predictor, then a repeat of each),
  `r400-10-f0-text-body-dec24-01` (saved arrays and the latest `metal.patch` and `mlx.patch`),
  `r400-10-f0-three-dec24-01` (predictor control), `r400-10-f0-text-wide-dec24-01/wide.patch` and
  [both archive sets](reference/privacy-storage.md#safe-cleanup-and-recovery).
- **Replay builds.** The two [warm slots](reference/development-workflow.md#private-replay-builds) use
  2.47 GiB of the 5 GiB budget. The tagged package seed is
  `build/private/qc/r400-10-f0-layers-dec23-01/mlx`. A cold build needs 23 GiB free, and 31 GiB was
  free on December 26 after the judging data was removed. Check `scripts/dev.sh storage` first.
- **CI.** The last recorded run, at `49407bf9`,
  [passed](https://github.com/PowerBeef/Vocello/actions/runs/52023015863). Reruns need explicit approval.
- **Device.** No phone is needed now. Reuse compatible device baselines.
- **Open causes.** Korean omissions and Mandarin slowdown remain unexplained. See the
  [root cause classifications](reference/metal4-speech-root-causes.md) and the
  [research review](reference/metal4-speech-diagnosis.md).
