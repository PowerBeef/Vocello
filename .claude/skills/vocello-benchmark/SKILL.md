---
name: vocello-benchmark
description: Run or assess a targeted Vocello performance, memory or audio-quality checkpoint using canonical benchmark definitions and compatible evidence.
---

# Benchmark checkpoint

Apply this procedure to the lane or benchmark ID the user asked for.

Before heavy local runs inspect `scripts/dev.sh storage` and the lane's
free-space requirement in `docs/reference/privacy-storage.md`. Reuse saved evidence
first. Keep private replay builds separate from benchmark and release inputs.

For retained records start with `scripts/dev.sh compare RUN [--baseline EARLIER_RUN] --json`.
Report commit, optimization, classification, memory status, take counts, metric definition and trend.
A missing or incompatible baseline gives no delta. For local UI probes use `--no-publish` on
benchmark and perf, plus `--retain-result` for multi-run work. For kernel correctness use
`scripts/dev.sh test --metal`. Those tests cannot establish performance.

For R400-10 report delivery and final PCM identity separately from performance. All lanes measure the
exact 3.2.1 path (`runtimeProfileSignature` `metal4-exact`). Records before December 28, 2026, or before
December 30 on the iPhone, belong to the first Metal 4 path (`metal4-native`) and are not comparable. A chip
without neural accelerators runs other kernels. `QWENVOICE_NEURAL_ACCELERATORS=off` measures them on this
Mac, in runs that are never published.
Keep absolute wall time and audio duration beside RTF. Unequal readings make
timing exploratory. Separate engine first chunk from audible playback, sampled
memory from lifetime bounds and CPU time from energy. Reuse compatible device
baselines. Use mac-gate-bench.json for the governed Mac gate. The legacy
full-matrix-speed.json lacks comparable provenance.

Read `docs/reference/telemetry-and-benchmarking.md`, `docs/reference/testing-runbook.md`,
`docs/reference/qc.md` and `docs/reference/tooling-and-evidence.md` as relevant. For normal iPhone measurement, prefer Wi-Fi after pairing. Confirm the live link with
`scripts/ios_device.sh connection`. Use `scripts/ios_device.sh --lead-only bench --no-publish`
for a local engine probe. Reserve USB for Instruments traces. Inspect the benchmark
registry and script help before choosing the smallest applicable `scripts/macos_test.sh` or
`scripts/ios_device.sh` lane. Source-bound measurements run on committed checkpoints with complete
source identity, fixed seeds, optimized-build receipts, compatible baselines and required memory
qualification.

Join or stop every subagent first (see “Lanes that need a window” in `CLAUDE.md`) and confirm no other host
sessions are active in this repository, keeping host-wide native serialization. Performance, memory
and model inference/generation lanes retain load/memory preflight. Cache-only rescoring of existing
audio/results uses `check_cache_only_host`: record load/pressure without blocking, retain
ownership/native-lock checks, and make no latency or memory-qualification claim. When automated
worker tracking is unavailable, explicitly declare `QVOICE_LEAD_ONLY=1` only after joining all
workers.

Installed assets only; large downloads and publication need specific authorization. Do not edit
source during a run. Fast QC gates differ from report-only QC v2 (`scripts/qc.py`) and the separate
offline report-only `RF-72` multimodal advisory complement (`vocello-audio-qc` / `scripts/qc.py
multimodal`, strictly outside QC v2 `SCORING_SOURCES` and Fast QC); automated scores do not imply
human listening or supported product-quality claims. Preserve failures; a justified
rerun gets a new ID and explanation. Report actual verdict, source/build identity, baseline
compatibility and limits. Never publish benchmark history implicitly.
