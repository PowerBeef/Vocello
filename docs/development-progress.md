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

### December 27, 2026 · Every mode gives the same finished audio as 3.2.1 on one Mac

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes, because the maintainer treats 3.2.1 as the quality target. The
method is to port MLX's kernels whole. The product still uses the old path, which matched 0 of 22
delivered recordings.

- **All modes.** 78 of 78 finished recordings are the same as those of the signed 3.2.1 CLI, 10,465,440 samples.
  That is 49 Clones with a transcript, 13 Built-in Voices, 10 Voice Designs and 6 Clones without a transcript.
- **The three new layouts.** All 29 readings matched on the first run. Six come from the comparison set. The
  signed CLI made the other 23 with seeds fixed in advance, from the texts of that set and the synthetic
  voice samples used before. They cover presets, free delivery text, a dialect speaker, a script without a detected
  language, 11 to 144 rows of script and 0.8 to 29.5 seconds of speech.
- **Refused by 3.2.1.** The CLI refused two readings: one Clone that never ended, which also ran to the limit here,
  and one Built-in Voice with a long silent gap. Neither has a recording to compare.
- **What 3.2.1 did.** Built-in Voice and Voice Design read the whole script before they speak. A Clone without a
  transcript gets one token for each frame, and its sample is not trimmed. On this Mac a Built-in Voice
  is decoded 4 frames at a time and the other modes 4 and then 8. iPhones and 8 GB Macs started with 7.
- **New Clone voices.** `ExactSpeakerEncoder` and `ExactMimiEncoder` analysed 11 samples of 1.2 to 59.9 seconds as 3.2.1 did.
  They refuse samples under 0.7 seconds, which take kernels that nothing has compared.
- **What was compared.** Every 16-bit sample and the length. The exact path does not write a file yet. A
  file also carries its creation date, so whole files always differ.
- **Product code in the comparison.** Preparing the sample, trimming the reading and the limiter have not
  changed since 3.2.1, so nothing was ported there.
- **Kernels.** They are MLX's own source, compiled ahead of time and dispatched through Metal 4. The
  [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the build settings
  and choices that decide the result. The decoder keeps about 223 MB of reordered filters in memory.
- **Where it runs.** Nothing calls this path yet. Its shader bundles are built beside the
  development CLI only. The apps and the packaged CLI are unchanged.
- **Limits.** One Mac with an M6 (`applegpu_g18g`), with token lists prepared outside the engine. Most readings are
  French, with a few in English and Japanese. The decoder, the watermark and both encoders refuse GPUs without neural
  accelerators, and 3.2.1 did not use those of an A19. Not compared: other languages, long-form segments, the
  longer decoding steps of iPhones and 8 GB Macs, takes without streaming, the rotating cache, and attention
  for 4,096 rows or more. Speed, memory and energy are not measured.
- **Next.** The kernels that 3.2.1 used on older chips and on iPhones up to the A19. The maintainer wants the neural
  accelerators used wherever a device has them, and older devices supported. The
  [parity plan](reference/claude-takeover-plan.md#chips-with-and-without-neural-accelerators) lists the chips and every
  remaining part.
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
  runs, and in `-07` the 3.2.1 codes), `r400-10-port-dec27-01` to `-14` (decoder steps, text to finished audio, new voices, then the other modes),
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
