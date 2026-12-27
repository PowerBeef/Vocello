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

### December 26, 2026 · Four Clone requests generate the same codes as 3.2.1

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes, because the maintainer treats 3.2.1 as the quality target. The
method is to port MLX's kernels whole. Parity is not reached: 0 of 22 delivered recordings match, and
the product still uses the old path.

- **Free generation.** `ExactGenerator` took the text tokens, saved voice codes, speaker values and
  seed of four signed French Clone requests, then generated every code itself. All 189 frames (3,024
  codes) and the end of each reading matched 3.2.1. The 3.2.1 codes came from recordings of the
  replay build, whose audio was identical to the signed app's. One request ran twice with the same result.
- **Prompt.** `ExactPrompt` built the warm-up prompt (221 rows) and the real prompt (236 rows) of one
  request with no differing value. It projects the special tokens, the role and the text separately,
  because MLX picks a kernel from the row count. The 3.2.1 app also changed curly apostrophes to
  straight ones before the engine saw the text.
- **Parts.** With recorded inputs, `ExactTalker` (54 passes), `ExactPredictor` (54 frames) and
  `ExactSampler` (53 Talker draws) had each matched bit for bit. Top-p, which only the warm-up used,
  is not ported.
- **Audio stage.** It still differs. The current decoder, given the same codes, gave audio whose
  correlation with the signed recordings ranged from -0.07 to 0.96. The cause is not known yet.
- **Kernels.** MLX's own source, compiled ahead of time and dispatched through Metal 4, matched the
  recording for 188 of the 189 kernels in that request. The other one had no saved inputs. The
  [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the build settings
  that decide this.
- **Imprecision to keep.** On accelerator GPUs 3.2.1 computed the prompt's rotary phase with 11
  significant bits. The port reproduces it.
- **Where it runs.** Nothing calls this path yet. Its shader bundles are built beside the
  development CLI only. The apps and the packaged CLI are unchanged.
- **Limits.** Four French Clone requests on one Mac (`applegpu_g18g`), with token lists and voice
  codes prepared outside the engine. No iPhone, older GPU, other language, Built-in or Voice Design
  result. The rotating cache, prompts under 33 rows and the two-pass attention for 4,096 rows or more
  have not been compared. Speed, memory and energy are not measured.
- **Next.** Port the FP32 Mimi decoder, so that these codes give the same audio. AudioSeal, the
  limiter and the Clone encoders follow. The [parity plan](reference/claude-takeover-plan.md#where-the-plan-stands)
  lists every remaining part.
- **Decisions the maintainer still holds.** Whether an exact match can replace an RF-57 screen, and
  when the product switches to the exact path.

### Working state

- **Product.** The shipping engine and QC harness are unchanged. Keep 3.2.1 public and 4.0 on hold.
  Keep the seeds fixed and follow RF-57 before changing product samples.
- **Output check.** Use the [independent comparison](reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal).
  At `6ecfcca2` both engines refused the same Korean seed twice. Metal stopped one section earlier.
- **Saved evidence.** All 8,122 entries in 45 parity studies verified on December 26. Keep
  `r400-10-recorder-dec26-02`, `-03` and `-04` (every recorded 3.2.1 operation),
  `r400-10-aot-dec26-04` (kernel replays), `r400-10-port-dec26-01` to `-09` (each ported part, free
  runs, and in `-07` the 3.2.1 codes),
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
