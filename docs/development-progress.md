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

### December 27, 2026 · New Clone voices give the same finished audio as 3.2.1

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes, because the maintainer treats 3.2.1 as the quality target. The
method is to port MLX's kernels whole. The product still uses the old path, which matched 0 of 22
delivered recordings.

- **New voices.** The exact path now analyses the voice sample itself. The signed 3.2.1 CLI enrolled 11
  samples of 1.2 to 59.9 seconds that the port had never seen. All 2,048 speaker values and 16 rows of
  codes are the same for each. They also match for the three voices of the recorded requests.
- **Sample to finished audio.** From those 11 voices the signed CLI made 21 French readings with seeds
  fixed in advance. All 1,784,160 samples are the same on the exact path. The CLI refused a 22nd reading
  because it never ended, and the exact path also ran to the limit of 2,048 frames.
- **With the 28 earlier readings.** Those started from saved voice codes. In total 49 of 49 finished
  recordings match, 4,289,760 samples.
- **Samples used.** They were joined or cut from readings that the signed CLI had made, so no person was
  recorded and no corpus was added. Their lengths cover each place where MLX changes kernels.
- **Encoders.** `ExactSpeakerEncoder` and `ExactMimiEncoder` run MLX's FP32 kernels. A warm analysis took
  0.01 to 0.17 seconds, depending on the length. They need a GPU with neural accelerators and refuse
  samples under 0.7 seconds, which take kernels that nothing has compared.
- **What was compared.** Every 16-bit sample and the length. The exact path does not write a file yet. A
  file also carries its creation date, so whole files always differ.
- **Product code in the comparison.** Preparing and trimming the sample, trimming the reading and the
  limiter have not changed since 3.2.1, so nothing was ported there.
- **The other parts.** `ExactPrompt`, `ExactTalker`, `ExactPredictor`, `ExactSampler`, `ExactMimiDecoder` and
  `ExactAudioSeal` are unchanged in behaviour. The decoder keeps about 223 MB of reordered filters in memory.
  Top-p, which only the warm-up used, is not ported. The 3.2.1 app also changed curly apostrophes to
  straight ones before the engine saw the text.
- **Kernels.** They are MLX's own source, compiled ahead of time and dispatched through Metal 4. The
  [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the build settings
  and choices that decide the result.
- **Where it runs.** Nothing calls this path yet. Its shader bundles are built beside the
  development CLI only. The apps and the packaged CLI are unchanged.
- **Limits.** Four French texts, readings of 1 to 5 seconds, on one Mac (`applegpu_g18g`), with token lists
  prepared outside the engine. The 11 new samples are synthetic French speech. No iPhone, older GPU, other
  language, Built-in or Voice Design result. Not compared: the rotating cache, prompts under 33 rows and
  the two-pass attention for 4,096 rows or more. Speed, memory and energy are not measured.
- **Next.** Built-in Voice, Voice Design and audio-only Clone. The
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
  runs, and in `-07` the 3.2.1 codes), `r400-10-port-dec27-01` to `-11` (decoder steps, text to finished audio, then new voices),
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
