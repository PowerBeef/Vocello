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

### December 27, 2026 · 28 Clone readings give the same finished audio as 3.2.1

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes, because the maintainer treats 3.2.1 as the quality target. The
method is to port MLX's kernels whole. The product still uses the old path, which matched 0 of 22
delivered recordings.

- **Text to finished audio.** The exact path took the text tokens, saved voice codes, speaker values and
  seed of 28 French Clone readings, with nothing replayed. All 2,505,600 samples of the finished
  recordings equal those of the signed 3.2.1 CLI.
- **Which readings.** Eight are the French requests of the comparison set, which cover 12 of its 22
  delivered recordings with the repeats. The signed CLI made the other 20 afterwards, from the same four
  texts with seeds fixed before the run. None was refused. Only four of the 28 were used to build the port.
- **Not tried.** The Japanese, Korean, number and Voice Design requests of that set.
- **What was compared.** Every 16-bit sample and the length. The exact path does not write a file yet. A
  file also carries its creation date, so whole files always differ.
- **Watermark.** `ExactAudioSeal` runs AudioSeal with MLX's FP32 kernels over the windows of 3.2.1. It
  took 0.03 to 0.05 seconds for a warm reading of 3 to 5 seconds.
- **Trimming and limiter.** The product's code has not changed since 3.2.1, so nothing was ported. The
  comparison ran that code on the exact path's samples.
- **Decoder.** It runs MLX's FP32 kernels in the steps of 3.2.1 (25 frames at a time for the voice codes,
  then 4 and 8 for the take), because the step size selects the kernel. It keeps about 223 MB of
  reordered filters in memory. Like the watermark, it needs a GPU with neural accelerators and refuses
  others.
- **Text and codes.** `ExactPrompt`, `ExactTalker`, `ExactPredictor` and `ExactSampler` had each matched
  bit for bit with recorded inputs. Top-p, which only the warm-up used, is not ported. The 3.2.1 app also
  changed curly apostrophes to straight ones before the engine saw the text.
- **Kernels.** They are MLX's own source, compiled ahead of time and dispatched through Metal 4. The
  [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the build settings
  and choices that decide the result.
- **Where it runs.** Nothing calls this path yet. Its shader bundles are built beside the
  development CLI only. The apps and the packaged CLI are unchanged.
- **Limits.** Four French texts in three saved voices, 3 to 5 seconds each, on one Mac (`applegpu_g18g`),
  with token lists and voice codes prepared outside the engine. No iPhone, older GPU, other language,
  Built-in or Voice Design result. Not compared: the rotating cache, prompts under 33 rows and the
  two-pass attention for 4,096 rows or more. Speed, memory and energy are not measured.
- **Next.** The Clone encoders, for voices that are not saved yet. The
  [parity plan](reference/claude-takeover-plan.md#where-the-plan-stands) lists every remaining part.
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
  runs, and in `-07` the 3.2.1 codes), `r400-10-port-dec27-01` to `-07` (decoder steps, then text to finished audio),
  `r400-10-f0-text-body-dec24-01` (saved arrays and the latest `metal.patch` and `mlx.patch`),
  `r400-10-f0-three-dec24-01` (predictor control), `r400-10-f0-text-wide-dec24-01/wide.patch` and
  [both archive sets](reference/privacy-storage.md#safe-cleanup-and-recovery).
- **Replay builds.** The two [warm slots](reference/development-workflow.md#private-replay-builds) use
  2.47 GiB of the 5 GiB budget. The tagged package seed is
  `build/private/qc/r400-10-f0-layers-dec23-01/mlx`. A cold build needs 23 GiB free. Check
  `scripts/dev.sh storage` first.
- **CI.** The last recorded run, at `1f3bfff6`,
  [passed](https://github.com/PowerBeef/Vocello/actions/runs/52066884459). Reruns need explicit approval.
- **Device.** No phone is needed now. Reuse compatible device baselines.
- **Open causes.** Korean omissions and Mandarin slowdown remain unexplained. See the
  [root cause classifications](reference/metal4-speech-root-causes.md) and the
  [research review](reference/metal4-speech-diagnosis.md).
