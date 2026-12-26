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

### December 26, 2026 · Compare whole kernels, not single values

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes. Parity is not reached: 0 of 22 delivered recordings match.

- **Plan.** The [takeover and parity plan](reference/claude-takeover-plan.md) sets the method. Phase 0,
  the [Claude Code harness](reference/development-workflow.md#claude-code-setup-and-tool-routing), is
  done and is the only client. Phases 1 to 4 need the maintainer's decisions listed there.
- **Cause found.** MLX picks a quantized kernel from the row count, matrix shape, GPU generation and
  OS, and each kernel rounds differently. On this Mac 55 prompt rows use split-K: BF16 weights, four
  partitions and a BF16 running sum. The Metal replay used one final rounding.
- **Evidence.** A CPU model of split-K on the saved 55-row inputs matched 112,640 of 112,640 FC1
  values and 112,639 of 112,640 FC2 values. One final rounding matched 56.6% and 67.6%. The three-row
  groups matched fully with `qmv`. This is not a Metal result. The one FC2 miss is unexplained. See
  `r400-10-splitk-dec26-01` in the private studies.
- **Earlier replays.** One [connected predictor frame](reference/metal4-mlx-audio-comparison.md#one-complete-predictor-frame-matches-mlx)
  matched 30,720 scores and 15 choices from the saved MLX state. The
  [short prompt rows](reference/metal4-mlx-audio-comparison.md#second-q4-text-projection) and
  [55-row lookups](reference/metal4-mlx-audio-comparison.md#first-difference-in-the-55-text-rows) also matched.
- **Not compared yet.** Most of the prompt, the 28 Talker layers, the codec head, later frames, both
  Clone encoders (39 of 2,720 Clone codes differ), Mimi and AudioSeal.
- **Known design differences.** 3.2.1 uses BF16 activations and cache, Threefry draws and FP32 Mimi.
  Metal uses FP32 activations, an FP16 cache, Philox draws and FP16 Mimi matrices.
- **Next.** Ask the maintainer to approve Phase 1, then build one recorder on tagged 3.2.1 that saves
  every operation's inputs, output, data type and kernel for one request. This replaces the planned
  comparison of FC2 inputs one channel at a time.

### Working state

- **Product.** The shipping engine and QC harness are unchanged. Keep 3.2.1 public and 4.0 on hold.
  Keep the seeds fixed and follow RF-57 before changing product samples.
- **Output check.** Use the [independent comparison](reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal).
  At `6ecfcca2` both engines refused the same Korean seed twice. Metal stopped one section earlier.
- **Saved evidence.** All 8,122 entries in 45 parity studies verified on December 26. Keep
  `r400-10-f0-text-body-dec24-01` (saved arrays and the latest `metal.patch` and `mlx.patch`),
  `r400-10-f0-three-dec24-01` (predictor control), `r400-10-f0-text-wide-dec24-01/wide.patch` and
  [both archive sets](reference/privacy-storage.md#safe-cleanup-and-recovery).
- **Replay builds.** The two [warm slots](reference/development-workflow.md#private-replay-builds) use
  2.47 GiB of the 5 GiB budget. The tagged package seed is
  `build/private/qc/r400-10-f0-layers-dec23-01/mlx`. A cold build needs 23 GiB free, and 26 GiB was
  free on December 26 before a cleanup raised it to 44 GiB. Check `scripts/dev.sh storage` first.
- **CI.** The last recorded run, at `7a621f60`,
  [failed](https://github.com/PowerBeef/Vocello/actions/runs/51501919825) because two jobs waited
  15 minutes for a runner and never started. Local equivalents passed. Reruns need explicit approval.
- **Device.** No phone is needed now. Reuse compatible device baselines.
- **Open causes.** Korean omissions and Mandarin slowdown remain unexplained. See the
  [root cause classifications](reference/metal4-speech-root-causes.md) and the
  [research review](reference/metal4-speech-diagnosis.md).
