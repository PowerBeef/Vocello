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

### December 28, 2026 · The exact path matches 3.2.1 on one Mac and needs less time, memory and energy

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes, because the maintainer treats 3.2.1 as the quality target. The
method is to port MLX's kernels whole. The product still uses the old path, which matched 0 of 22
delivered recordings.

- **On this Mac.** 174 of 174 finished recordings are the same as those of the signed 3.2.1 CLI, 47,097,120 samples:
  82 Clones with a transcript, 43 Built-in Voices, 39 Voice Designs and 10 Clones without a transcript.
- **After the speed and memory work of December 28.** All 485 recordings, the 174 above and the 311 below, were made again with
  the final code and match, 196,470,240 samples. Each frame is now one GPU submission, two are on the GPU at a time, and
  `ExactSpeech` decodes beside them. The decoder's steps run in fewer kernels, and one kernel makes each random draw. The
  watermark reads its weights from the file, the caches grow one buffer at a time, and the states of recent voices are in
  memory that the system can take back.
- **Without streaming.** 142 of all recordings were made with `--no-stream` or `vocello batch`, 53 on this Mac and 89 as other chips.
  3.2.1 then decodes the voice codes and the take as one list, 25 frames at a time. `ExactMimiDecoder.decodeWhole` does
  the same. Only the CLI works this way. For 30 requests 3.2.1 itself never gave the same samples with and without streaming.
- **Ten languages.** One reading in each language as a Built-in Voice, a Voice Design and a Clone with a transcript: 30 of
  30 the same. Another 30, one mode for each imitated chip, also matched.
- **Long texts.** 3.2.1 splits a long script into segments. Six scripts of 76 to 121 seconds, in English, Chinese, French,
  Japanese, German and Spanish, gave 13 segments, all the same. So were the 52 segments on four imitated devices. The
  current join code gave the same samples as 3.2.1 for all 30 joined recordings, from the segments of 3.2.1.
- **A rule of long texts.** 3.2.1 streams the text of a Built-in Voice or Voice Design segment, and a Voice Design segment
  without a delivery gets the Neutral preset's instruction. A single take gets neither. Four segments differed until the
  prepared input followed this. The engine did not change.
- **Other chips, imitated.** MLX obeys `MLX_METAL_GPU_ARCH`, so the unmodified signed CLI made references on this Mac
  with the kernel choices of other chips. 311 of 311 recordings matched, 149,373,120 samples: M1 to M4 with their Max and
  Ultra versions, an M5 Max, iPhone 15 Pro, 16 and 17, and 8 GB Macs. For the longer decoding steps of phones and 8 GB Macs
  the reference is a private build of 3.2.1, which first repeated two signed readings.
- **Takes over 81 seconds on Max and Ultra GPUs.** From 1,024 frames on, these GPUs take another attention kernel. The
  decoder refused such takes and now runs that kernel. 13 takes of 1,046 to 1,443 frames matched on five chips.
- **New voices.** 51 of 51 analyses, from samples of 1.2 to 59.9 seconds, are the same on all imitated devices.
- **3.2.1 differs between chips.** The same request and seed gave 278,400 samples as an M1, 349,440 as an M4 and
  368,640 on this M6. In Voice Design none of the ten requests gave the same reading with and without accelerators,
  in 3.2.1 or here. All differ from the first frame. An exact match therefore means 3.2.1 on the same chip.
- **Correction.** Earlier notes said that 3.2.1 did not use the accelerators of the A19. It did, from iOS 26.2. No device
  has to choose between the accelerators and an exact match. The
  [parity plan](reference/claude-takeover-plan.md#chips-with-and-without-neural-accelerators) lists the chips.
- **Refused by 3.2.1.** The CLI refused two readings on this Mac: one Clone that never ended, which also ran to the
  limit here, and one Built-in Voice with a long silent gap. As a Max or Ultra chip it refused four long scripts. It
  also refuses a single take over 900 characters. None of these has a recording to compare.
- **What was compared.** Every 16-bit sample and the length. The exact path does not write a file yet. A
  file also carries its creation date, so whole files always differ. Preparing the sample, trimming the reading
  and the limiter are the product's own code, unchanged since 3.2.1.
- **Kernels.** They are MLX's own source, compiled ahead of time and dispatched through Metal 4. The
  [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the build settings
  and choices that decide the result. The decoder reads its filters from the mapped model file and copies four of them, 14.6 MB.
- **Speed on this Mac.** For the same reading the exact path needs 23 percent less time than signed 3.2.1. It does not
  run Fast QC or write a file yet. With all the time that 3.2.1 spends after its last chunk added, 17 percent remain.
  Per second of audio it needs 4 to 6 percent less than the current engine, or 2 to 4 more with the same addition.
  See the [table](reference/claude-takeover-plan.md#cost-of-the-exact-path-on-the-mac).
- **Energy on this Mac.** Per second of audio the GPU takes 1.4 joules, against 1.9 in 3.2.1 and 2.4 in the current engine. The
  CPU takes 0.04, against 0.8 and 0.1. These are the counters of macOS, without the memory chips.
- **Memory on this Mac.** The peak footprint in a warm take is 135 to 144 MB, against 2,327 to 2,857 for 3.2.1 and 295 to
  303 for the current engine. A reading of 93 seconds peaks at 303 MB, of which its caches take 187, and three seconds
  later 87 MB remain. Each part releases its temporary buffers, and a test covers every part.
- **Many takes in a row.** 27 in one process for each mode, every ninth stopped early: all 24 complete takes match, the
  buffers stay the same, and the times do not drift.
- **Start of a Clone.** The first sound comes after 118 ms with a voice that was used before, against 161 in 3.2.1. With a
  voice that is new to the process it comes after 172 ms.
- **macOS 27.3.1.** Most recordings of 3.2.1 were made before this update. 3.2.1 repeats its readings on it, and all 485
  matched on it.
- **Where it runs.** Nothing calls this path yet. Its shader bundles are built beside the
  development CLI only. The apps and the packaged CLI are unchanged.
- **Limits.** An imitated chip has the arithmetic of this M6, so no older Mac and no iPhone has confirmed anything
  yet. Token lists and the split into segments were prepared outside the engine. Each language has few readings.
  Speed, memory and energy are measured on this Mac only.
- **Goal for 4.0.** On December 28 the maintainer chose the exact path for 4.0, as fast, light and stable as it can be without
  changing a sample. The neural accelerators are used wherever a device has them, and older devices stay supported.
- **Next.** Run the exact path on the iPhone 17 Pro, and connect it to the Mac app and the CLI once the maintainer asks.
- **Decisions the maintainer still holds.** Whether an exact match can replace an RF-57 screen, and
  when the exact path is connected to the product.

### Working state

- **Product.** The shipping engine and QC harness are unchanged. Keep 3.2.1 public and 4.0 on hold.
  Keep the seeds fixed and follow RF-57 before changing product samples.
- **Output check.** Use the [independent comparison](reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal).
  At `6ecfcca2` both engines refused the same Korean seed twice. Metal stopped one section earlier.
- **Saved evidence.** All 8,122 entries in 45 parity studies verified on December 26. Keep
  `r400-10-recorder-dec26-02`, `-03` and `-04` (every recorded 3.2.1 operation),
  `r400-10-aot-dec26-04` (kernel replays), `r400-10-port-dec26-01` to `-09` (each ported part, free
  runs, and in `-07` the 3.2.1 codes), `r400-10-port-dec27-01` to `-21` (decoder steps, text to finished audio, new voices, the other modes, other chips, languages, long texts, takes over 81 seconds, the languages again on macOS 27.3.1, then kept voices), `r400-10-port-dec28-01` (takes without streaming), `-02` (every recording above in one list, compared after each change), `r400-10-speed-dec27-01` and `-02` (speed and memory, then the start of a Clone),
  `r400-10-speed-dec28-01` (scheduling), `-02` (final speed, memory, energy and many takes in a row), `r400-10-long-dec28-01` (memory of a long reading), `r400-10-upsample-dec28-01` (drafts of the decoder's joined steps), `r400-10-seal-dec28-01`, `r400-10-draw-dec28-01` and
  `r400-10-cache-dec28-01` (the watermark, the one-kernel draw and the cache growth), `r400-10-chips-dec28-01` (joined kernels compiled for older GPUs),
  `r400-10-f0-text-body-dec24-01` (saved arrays and the latest `metal.patch` and `mlx.patch`),
  `r400-10-f0-three-dec24-01` (predictor control), `r400-10-f0-text-wide-dec24-01/wide.patch` and
  [both archive sets](reference/privacy-storage.md#safe-cleanup-and-recovery).
- **Replay builds.** The two [warm slots](reference/development-workflow.md#private-replay-builds) use
  2.47 GiB of the 5 GiB budget. The tagged package seed is
  `build/private/qc/r400-10-f0-layers-dec23-01/mlx`. A cold build needs 23 GiB free. Check
  `scripts/dev.sh storage` first.
- **CI.** The last recorded run, at `105d8842`,
  [passed](https://github.com/PowerBeef/Vocello/actions/runs/52233724587) on its second attempt with the website checks
  skipped. Reruns need explicit approval.
- **Device.** No phone is needed now. Reuse compatible device baselines.
- **Open causes.** Korean omissions and Mandarin slowdown remain unexplained. See the
  [root cause classifications](reference/metal4-speech-root-causes.md) and the
  [research review](reference/metal4-speech-diagnosis.md).
