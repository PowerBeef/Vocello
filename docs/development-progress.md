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

### December 27, 2026 · The exact path also covers older Macs and iPhones, imitated on one Mac

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes, because the maintainer treats 3.2.1 as the quality target. The
method is to port MLX's kernels whole. The product still uses the old path, which matched 0 of 22
delivered recordings.

- **On this Mac.** 78 of 78 finished recordings are the same as those of the signed 3.2.1 CLI, 10,465,440 samples:
  49 Clones with a transcript, 13 Built-in Voices, 10 Voice Designs and 6 Clones without a transcript.
- **Older chips.** The decoder, the watermark and both encoders now also run the kernels that 3.2.1 used without
  neural accelerators. MLX obeys `MLX_METAL_GPU_ARCH`, so the unmodified signed CLI made references on this Mac
  with the kernel choices of other chips. All 75 readings matched on the first run: 15 each for M1/M2, M3/M4 and
  iPhone 16, and 5 each for their Max and Ultra versions, an M5 Max and an iPhone 17.
- **Phones and 8 GB Macs.** They decoded 7 frames first instead of 4. A private build of 3.2.1 made 20 readings
  with those steps, 5 each for iPhone 15 Pro, 16 and 17 and an 8 GB M1 or M2. All matched. That build first
  repeated two signed readings.
- **Voice Design.** All ten requests now also match without accelerators, imitated as an iPhone 16, M3/M4 and M1/M2.
- **All imitated devices.** 116 of 116 finished recordings, 19,874,400 samples, and 51 of 51 analyses of new voices, from 1.2 to
  59.9 seconds, are the same. The requests and seeds are those used before.
- **3.2.1 differs between chips.** The same request and seed gave 278,400 samples as an M1, 349,440 as an M4 and
  368,640 on this M6. In Voice Design none of the ten requests gave the same reading with and without accelerators,
  in 3.2.1 or here. All differ from the first frame. An exact match therefore means 3.2.1 on the same chip.
- **Correction.** Earlier notes said that 3.2.1 did not use the accelerators of the A19. It did, from iOS 26.2. No device
  has to choose between the accelerators and an exact match. The
  [parity plan](reference/claude-takeover-plan.md#chips-with-and-without-neural-accelerators) lists the chips.
- **Refused by 3.2.1.** The CLI refused two readings on this Mac: one Clone that never ended, which also ran to the
  limit here, and one Built-in Voice with a long silent gap. Neither has a recording to compare.
- **What was compared.** Every 16-bit sample and the length. The exact path does not write a file yet. A
  file also carries its creation date, so whole files always differ. Preparing the sample, trimming the reading
  and the limiter are the product's own code, unchanged since 3.2.1.
- **Kernels.** They are MLX's own source, compiled ahead of time and dispatched through Metal 4. The
  [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the build settings
  and choices that decide the result. The decoder keeps about 223 MB of reordered filters in memory.
- **Where it runs.** Nothing calls this path yet. Its shader bundles are built beside the
  development CLI only. The apps and the packaged CLI are unchanged.
- **Limits.** An imitated chip has the arithmetic of this M6, so no older Mac and no iPhone has confirmed anything
  yet. Token lists were prepared outside the engine. Most readings are French, with a few in English and Japanese. Not
  compared: other languages, long-form segments, takes without streaming, the rotating cache, attention for 4,096 rows
  or more, and takes over 81 seconds on Max and Ultra GPUs. Speed, memory and energy are not measured.
- **Next.** Run the exact path on the iPhone 17 Pro, then compare the ten languages and long texts. The maintainer
  wants the neural accelerators used wherever a device has them, and older devices supported.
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
  runs, and in `-07` the 3.2.1 codes), `r400-10-port-dec27-01` to `-16` (decoder steps, text to finished audio, new voices, the other modes, other chips, then this Mac again),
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
