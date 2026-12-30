---
status: active
owner: backend-and-platform
reviewed: 2026-12-15
summary: Swift 6 and Metal 4 performance on main, from host isolation, command submission and mapped weights to measurement, profiling, memory qualification and promotion.
sourceOfTruth:
  - project.yml
  - Sources/QwenVoiceCore/NativeMemoryPolicyResolver.swift
  - Sources/QwenVoiceCore/IOSMemorySnapshot.swift
  - Sources/QwenVoiceCore/Metal4MemoryAllocatorBackend.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4AudioSealGenerator.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Runtime.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/MappedSafetensors.swift
  - config/memory-qualification-policy.json
  - config/toolchain.json
  - scripts/macos_test.sh
  - scripts/ios_device.sh
  - scripts/benchmark_memory.py
---
# Swift and Metal performance guide

The 4.0 candidate on `main` uses an in-process Swift 6 and Metal 4 engine. Start with the
[architecture](../ARCHITECTURE.md#44-synthesis-pipeline) for ownership and the
[benchmark reference](telemetry-and-benchmarking.md) for record definitions. For a 3.x
regression, use [the historical MLX guide](mlx-guide.md) and the performance guide at the
same Git tag as the release. The 3.x allocator, sampler and compiled graphs have different
semantics.

## Find the boundary first

| Question | Compare | Inspect first |
| --- | --- | --- |
| Why was the first take slow? | New process, first derived cache build, cold load, hibernated wake and warm reuse | Model availability, tokenizer, `ensureLoaded`, `warmResidency` and clone preparation |
| When did output become audible? | First codes, first decoded frames, first preview sent, first rendered audio | Prefill, [chunk policy](mimi-codec-guide.md#decode-schedule), bridge drain, player and audio route |
| Why is a long take slower? | Matched output length, generated frames, per-frame work and thermal state | Talker and predictor, KV capacity, Mimi scheduling and any host-side waits |
| Why did batching change latency? | Time to the lead preview, wall time of the whole group and aggregate audio duration | Batch width, per-row EOS, decoder replay and publication order |
| What happened after EOS? | Final PCM, marking, Fast QC, atomic rename and History acceptance | `finalizeAndPublishStagedWAV` and host persistence |
| Which allocation grew? | Process footprint, mapped clean pages, Metal allocation snapshots and retained growth | Residency, live requests, prompt/decoder caches, WAV scratch and GPU submissions |

A short time to first preview cannot establish sustained throughput. For generation records,
`rtf = wall seconds / audio seconds`. Lower is faster. A speedup expressed as a multiple of
real time uses the reciprocal. Compare the same metric, lane, build configuration, input
identity and hardware. Keep refused takes and failed attempts in the record.

## Build and execution

[`project.yml`](../../project.yml) defines a single `Release` configuration. The owned
optimization and testability settings can change under the scripts. A build called Release
can still contain `-Onone` code. Use [the toolchain contract](../../config/toolchain.json)
and the actual hash-bound optimization receipt for measurements.

| Command from the repository root | Scope |
| --- | --- |
| `scripts/dev.sh build` | Incremental development app. Useful for iteration. |
| `scripts/build.sh cli` | Development CLI. |
| `scripts/build.sh cli-optimized` | Optimized CLI. Check the receipt before comparing. |
| `scripts/dev.sh test --all` | Deterministic host and Qwen3 contract tests. |
| `scripts/dev.sh test --metal` | Synthetic Metal tests with the package's shared scratch directory. |
| `scripts/dev.sh ios` | Generic iOS device SDK compilation. It supplies no device performance evidence. |

Use repository commands for every native build and test. They manage the host-wide lock and
owned caches. Never clear all build caches to investigate a timing change. For signing,
distribution and release boundaries see the [development workflow](development-workflow.md).

## Swift isolation and ownership

- `TTSEngineStore` and `MLXTTSEngine` coordinate observable state on the main actor. Keep
  synchronous file, CPU and GPU work off this path. A task created from a main-actor method
  can inherit that isolation. In this project `NonisolatedNonsendingByDefault` also matters
  when reviewing an async call. Verify where the body executes before adding a task.
- [`Metal4SpeechEngineActor`](../../Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift)
  uses a dedicated `DispatchSerialQueue` executor. Keep the mutable runtime, synthesizer,
  caches, command submission and synchronous waits inside this ownership boundary.
  A suspension permits reentry. Preserve the load epoch checks around tokenizer loading,
  the host operation slot and the stop and cancellation checks.
- [`Metal4GenerationBridge`](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift)
  uses concurrent preparation and publication helpers. The synchronous chunk callback
  protects stream state with a mutex. Append limited PCM before forwarding the corresponding
  preview. The asynchronous chunk handoff is separate from the bounded frontend router.
  Inspect both if pending audio grows under a slow consumer.
- Keep the first typed cancellation reason and await the terminal barrier before admission
  reopens or relief runs. Check for cancellation immediately before publishing the WAV.
  A cancelled take must never become a late History entry.

For a concurrency change, inspect the lifetime of every captured reference across `await`.
Prefer immutable values or explicit isolation. Register any necessary unsafe exception in
[the concurrency inventory](../../config/concurrency-safety.json) with its justification,
review date and removal condition.

## Swift allocations and dispatch

Measure the optimized hot path. In a CPU trace, inspect `swift_retain`, `swift_release`,
`swift_beginAccess` and large copies below repeated token, codec and PCM callbacks. Check
which values survive each suspension. A value type can still share heap storage, and an
array held by a closure can cause a copy on the next mutation. Compare allocation counts
and retained bytes separately.

- Reuse scratch and preallocate capacity where the shape is bounded. Keep per-row sampling,
  generated history, PCM offsets and codec state independent. Do not pool a buffer while a
  submission or an asynchronous consumer can still read it.
- Profile existential dispatch in the inner loop before specializing it. The type-erased
  store boundary at startup has a different call frequency from a per-frame kernel encoder.
- Check actor hops and event fan-out before attributing a late preview to slow kernels.
  Compare signposts against the same request ID. Avoid logging scripts, prompts or paths.
- Review reference cycles involving drain tasks, continuations and observers. Test task
  cancellation, early EOS, consumer disappearance and teardown while work is outstanding.

## Metal 4 execution

[`Metal4Runtime`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Runtime.swift)
owns the device, `MTL4CommandQueue`, shared event, residency sets and compute pipeline cache.
Products load `VocelloMetal4Shaders.bundle/default.metallib` compiled by the Xcode bundle
target. They also load MLX's ported kernels from `VocelloExactShaders.bundle`,
and from `VocelloExactAcceleratorShaders.bundle` only on a GPU with neural accelerators that pass the
[start check](../../Packages/VocelloMetal4Core/README.md#exact-321-kernels).
An explicit shader directory is a standalone test facility. A missing product
library is a packaging failure. Do not add a runtime source compiler to a product.

On a model switch, the actor can lend the next load one live tokenizer.
Reuse requires both the source digest and a verified v1 cache digest. A
direct model tokenizer, a miss or repair, hibernation, unload and runtime
retirement end that opportunity. Never change merge rules to save setup
time. The role projection and the independent codec prefix lookup share a
submission without changing the projection row count.

The runtime indexes the first library owning each function. Ten compute
states used only in batched decoding are requested when the first batch
session is built. The single path still needs the small-row and embedding
pipelines. Include first session creation when measuring batch startup.
The package suite compiles every available supported pipeline. Its missing
shader test also checks that a failed batch leaves single requests usable.

### Submission and resource lifetime

By default the runtime uses three command slots and allows two in-flight submissions. The exact
path adds one of each for a decoding step beside the frames. Before reusing
a slot it checks the relevant event value. `submitAsync` returns a ticket. Its owner must
wait for completion or drain the outstanding work. Keep buffers, argument tables, mappings
and residency alive until the last referencing command completes. Deferred removal of a
residency set is event-bound. Encoding a command or returning from submission cannot prove
the GPU has finished reading a buffer.

A drain reports whether all events and callbacks completed, even if one failed. Use
`requireIdle()` for a successful idle queue. A ticket belongs to one runtime. Waiting on it reports
the earliest failed submission through that ticket. Diagnostics keep the exact recent ticket errors
and retain the first failure through subsequent waits and drains.
The serial owner can have only one blocking submission wait at a time.
Its slot stays reserved until it consumes the signal or resolves a timeout,
including a signal already claimed by a callback. An already completed
ticket can return immediately without taking the slot.

A poisoned runtime is retired. Preserve the failure, check the lifecycle and fault epochs
and verify the next operation cannot reuse stale resources. Test teardown and wake alongside
the arithmetic in a kernel change. A smaller wall time caused by missing synchronization
is a correctness failure.

### Sampling invariants

The exact path follows 3.2.1: MLX's own sort and running sum, and one Threefry key split
per draw. It refuses greedy, top-p and min-p requests, which no product sends. See its cost
[on the Mac](claude-takeover-plan.md#cost-of-the-exact-path-on-the-mac) and
[on an iPhone](claude-takeover-plan.md#cost-of-the-exact-path-on-an-iphone). The
rest of this section describes the first Metal 4 path, which no product runs.

Its Talker sampler uses Philox4x32-10 with counter
`(step, codebook, 0, 0)` and key `(seedLow, seedHigh)`. Greedy selection breaks
ties by lowest token ID. With positive temperature, top-k retains all logits at
the kth value, matching [the Transformers top-k filter](https://github.com/huggingface/transformers/blob/main/src/transformers/generation/logits_process.py#L549).
Further probability filters may still remove candidates. A top-k of one therefore
matches greedy selection for a unique maximum. The synthetic suite dispatches the
production kernel against independent CPU vectors and explicit ties.

For the single-row Code Predictor on Apple10 and newer, the 2,048-token,
top-50 path counts four bits of each ordered float key at a time. It keeps
every tie, sums weights in the original lane order and visits positive
weights in ascending token order. It handles temperatures 0.9 and 1 with
top-p 1 and min-p 0. The last pass only draws a code. Earlier passes also
write the following embedding. Other policies, batches and the Talker
retain the general sampler. Keep the installed predictor replay and both
registered output panels when checking a change to this path.

### Compute and batching

The [Talker](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift)
and [batch session](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerBatchSession.swift)
share mixed-precision weights. Inspect prefill and autoregressive decode separately.
The predictor runs 15 steps per audio frame. Measure actual bandwidth, occupancy or CPU
submission gaps before changing fusion, precision, threadgroup shape or the number of waits.

On Apple10 and newer, single-row Talker decode can use the linear FP16
specialization for 16 query heads and eight key and value heads of width 128.
It advances the base address every 512 positions while reading the same
contiguous history. The eight-way split, accumulation order and all earlier
positions are preserved. Rotating caches, FP32, batches, other shapes and
unavailable pipelines retain the general path.

No product runs several rows at once. `NativeInferenceBackend` sets the width to one, and the exact
path speaks one take after the other. The package keeps the first path's batch code and its tests.
There, only the interval from the first through the last active
slot runs. Gaps inside it keep their masks. A lone final row runs at width one.
Each step binds the existing Talker history and seen mask at that interval's
start. Temporary predictor rows start at zero. Slots never move, so resuming
a dormant row uses its original position, seed and history. No length prediction
or reordering is necessary.

For a kernel edit check dtype, dimensions, offsets, tails, alignment, bounds and resource
lifetime. Include partial tiles and nonuniform row completion. Compare a single row to that
same row in a batch with fixed seed and prompt. Run the smallest applicable test first.

```sh
scripts/dev.sh test --metal --only TalkerMetal4Tests
scripts/dev.sh test --metal --only TalkerBatchAndHibernationTests
scripts/dev.sh test --metal --only MimiCodecMetal4Tests
scripts/dev.sh test --metal --only AudioSealMetal4Tests
```

After the [measurement preflight](#measurement-and-promotion), use the focused
installed test to compare the actual specialized entry with a library lacking
that entry. The test checks encoder selection with a separate altered shader,
then compares logits and hidden states at each position. For timing, omit the
first two rounds of each prefix and pair opposite launch orders. This measures
only the 28-layer forward pass. Keep ordinary generation timings separate.

```sh
scripts/macos_test.sh --lead-only metal-test --installed --only TalkerMetal4Tests/testPhase0MicrobenchInstalledLinearHistory
```

On earlier GPU families the ordinary test checks the fallback and returns
without timing a tiled path. To compare that path on a Mac with installed
CustomVoice weights, run the forced test below. It binds the tiled shader
under the general entry name in a temporary test library. Use that library
only for the tested single-row, linear FP16 layout. The test checks the
binding with a marker and requires eight 32-lane groups. Shipping selectors
stay intact. The second command independently compares the two predictor
samplers using synthetic rows.

```sh
scripts/macos_test.sh --lead-only metal-test --installed --only TalkerMetal4Tests/testPhase0MicrobenchForcedLinearHistory
scripts/macos_test.sh --lead-only metal-test --installed --only TalkerMetal4Tests/testPhase0MicrobenchPredictorTop50Paired
```

Keep `FORCED_HISTORY_PAIR` separate from `HISTORY_PAIR` in each run's
`metal.log`. Require 26 rounds with both arms at each of seven prefixes
and exact finite outputs. For each metric sum rounds 2 and 3 per arm,
then 4 and 5, continuing through 24 and 25. Report the median of the
84 percentage changes relative to the general arm. For the sampler,
use the ten retained `GPU_TRIAL` times per arm in microseconds per row.
Before broadening either selector, check real generation, refusal and
EOS behavior, marked audio, memory and warmed timings on the target family.

### Decode projection comparison

The following test-only variant reads the same input a second time
instead of staging the raw row and then overwriting it in shared memory.
It retains both threadgroup barriers and the original reduction order.
Run the isolated output check before the complete frame comparison.

```sh
scripts/macos_test.sh --lead-only metal-test --installed --only TalkerMetal4Tests/testPhase0MicrobenchNormalizationReuse
scripts/macos_test.sh --lead-only metal-test --installed --only TalkerMetal4Tests/testPhase0MicrobenchDirectProjectionFrames
```

Require finite, bit-identical isolated outputs, including odd output
widths. Each `DIRECT_PAIR` record covers 12 complete decode steps after a
32- or 480-row prefill. The control and trial use independent histories,
one fixed seed and the same installed CustomVoice weights. Check all 13
frames including prefill for identical codes, EOS, entropy and probability.
Require all 104 records, complete GPU feedback, constant capacity within
each timed interval and nominal thermals. Drop rounds 0 and 1 per length.
Combine consecutive opposite orders per arm before computing relative
changes, yielding 12 paired GPU and elapsed comparisons per length.
Report both lengths separately. Reject a mixed result. Require independent
confirmation with new run IDs, the existing machine screen and matched
marked output before considering a change in the shipping library.

### Earlier GPU paths on the Mac

On an Apple10 or newer Mac with the three production checkpoints installed,
compare the ordinary and portable routes on the same hardware. Complete the
[measurement preflight](#measurement-and-promotion) first.

```sh
scripts/macos_test.sh --lead-only metal-test --installed --only Qwen3SynthesizerMetal4Tests/testRealInstalledPortableSynthesis
```

Only the standalone SwiftPM test runner defines `VOCELLO_METAL4_PACKAGE_TESTS`.
Its second source library declines optional Apple10 kernels. Both runtimes
retain the actual GPU family, memory and pipeline limits. No environment
setting or app switch selects the fixture. The normal build still uses
the hardware selector. No benchmark clock or lineage changes.

Synthetic tokens and a generated signal exercise CustomVoice, VoiceDesign,
speaker-only and transcript-backed Clone. Each route must reproduce the
same conditioning, generated codes and raw streamed floats after hibernation.
The ordinary 76-frame control must also match its existing code digest.
Inspect `PORTABLE` for differences **between** paths in conditioning,
common leading groups and raw samples. The independent decoder comparison
uses the ordinary codes from empty history in both paths and the existing
absolute error bound of 0.0001. A test pass alone does not establish
bitwise agreement across paths. `WORKSPACE` reports entry and observed
peak Metal allocation during each call. Keep this separate from app memory,
marked audio, real-language quality, energy and device eligibility.

To isolate Clone memory without enabling accelerated kernels, follow with
the installed comparison below. The test constructs an alternate prompt
using compact speaker pooling and, for transcript-backed input, the tiled
Mimi front end. The ordinary portable path remains the control.

```sh
scripts/macos_test.sh --lead-only metal-test --installed --only Qwen3SynthesizerMetal4Tests/testRealInstalledPortableCloneWorkspace
```

Both preparations use the same synthetic signals of 8 and 49.28 seconds.
Check all four `PORTABLE_CLONE` records. Require five fewer temporary
buffers for speaker-only input and four fewer with transcripts. Compare
peak minus entry within each `WORKSPACE` record. Require identical prompt
contents, speaker embedding bits, generated codes and streamed samples.
Keep the portable production path until separate physical verification.

## Memory and device behavior

[`MappedSafetensors`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/MappedSafetensors.swift)
wraps read-only `MAP_SHARED` mappings without copying weights into new dirty buffers. Mapped
size, GPU residency, allocated Metal bytes and process `phys_footprint` measure different
things. Do not sum the app and engine in a single process.

Use tensor names or descriptors obtained from the destination buffer.
The `gpuAddress(for:)` overloads on mapped and aligned staged tensors both
throw for incompatible descriptors. A file-relative offset can differ from
the offset in a page-aligned view. Validate fused offsets in that view too.

For streamed single takes the host counts decoded samples and writes them
directly to staging. [Exact comparisons](qc.md#exact-metal-4-comparisons) may
retain the raw waveform for its digest. Measure the ordinary path with parity
off. The eliminated array holds four bytes per decoded sample. Its logical
size cannot predict the sampled change in physical footprint.

| Signal | Interpretation |
| --- | --- |
| Kernel `phys_footprint` | Memory charged to the process. Clean read-only file pages can be evicted and fetched again. They can affect response time even when the charge is low. See [Apple's overview of memory pages](https://developer.apple.com/videos/play/wwdc2018/416/). |
| Resident size (RSS) | The kernel's resident-size reading for the task. File-backed and compressed pages are accounted for differently from the footprint. Either reading can be higher. |
| [App headroom](https://developer.apple.com/documentation/os/os_proc_available_memory) | Estimated bytes left under the current process limit. Recheck on device with pressure and gap counts. It gives no guarantee that an individual resource will fit. |
| [Metal allocated size](https://developer.apple.com/documentation/metal/mtldevice/currentallocatedsize) | GPU resource allocations, including buffers backed by mapped files. This value can greatly exceed the process footprint. |
| [Recommended working set](https://developer.apple.com/documentation/metal/mtldevice/recommendedmaxworkingsetsize) and [maximum buffer length](https://developer.apple.com/documentation/metal/mtldevice/maxbufferlength) | The first guides aggregate performance. The second bounds one resource. Also verify actual allocation, residency, required pipelines and completion. |
| `NativeMLXMemorySnapshot` | Compatibility schema populated by [the Metal allocator backend](../../Sources/QwenVoiceCore/Metal4MemoryAllocatorBackend.swift). The peak is observed since reset, the cache field is zero and recorded limits do not impose an allocator cap. |
| End-of-take growth | Compare like modes after warmup using the retained-memory policy. Inspect cache hits, pending submissions, row count and recent pressure events. |

The [Mimi v2 cache](mimi-codec-guide.md#source-precision-and-derived-weights) holds packed
FP16 matrices and FP32 auxiliary data. A clone encoder can retain the original source mapping.
Measure a first build and reuse separately. For pressure tests distinguish soft trim, hibernation,
wake and [full unload](../ARCHITECTURE.md#45-memory-policy). Verify desktop lease release on
idle and foreground behavior on iOS. Check device thermal state, app headroom, interruption
and capture coverage before attributing a slowdown to a kernel.

### Wireless memory example

The following are independent observed peaks in MiB from one cold request per
mode on an iPhone 17 Pro. Both builds used the same hardware, requests,
fixtures and fixed seed. Each pair shows `1c7e8ef9` → `1b16079d`.

| Mode | Metal allocation | Sampled footprint | Kernel footprint high water | Resident size |
| --- | ---: | ---: | ---: | ---: |
| Built-in Voice | 2,325 → 1,784 | 234 → 205 | 234 → 206 | 198 → 219 |
| Voice Design | 2,325 → 1,790 | 244 → 210 | 244 → 216 | 242 → 241 |
| Clone with transcript | 2,611 → 2,061 | 360 → 243 | 360 → 246 | 235 → 257 |
| Clone with speaker only | 2,496 → 1,807 | 234 → 206 | 234 → 206 | 222 → 221 |

For example, the new Built-in Voice sample at the first chunk showed 205 MiB
of footprint, 150 MiB resident, 1,784 MiB allocated through Metal and 5,939 MiB
of estimated headroom **at the same observation**. The 219 MiB resident peak
occurred separately. All four published PCM sequences matched their controls.
One phone and one take per mode cannot establish a speed gain or a lower
device minimum. See the [run identifiers](../development-progress.md#resume-now).

For watermarking, the generator now borrows one CPU view while packing the
AudioSeal source. It closes that mapping before creating the single packed
Metal weight buffer. Compare marking against the **same request's** observed
pre-marking high water, even after an optimization lowers that high water.

The exact watermark reads its weights from the mapped file and builds its
workspace for each file. Between two marks it keeps nothing but the mapping, so the
actor has no idle marker to release.

### Reading one memory sample

For a local memory run, inspect `memory-observations.json` next to the evidence.
Each selected point preserves the readings in one sample, its source, elapsed
time and most recent boundary. The counters are read in sequence within the
capture interval. `lastBoundary` supplies context for a periodic sample.

The [historical iPhone 17 Pro run](../../benchmarks/runs/memory-qualification/ios-memory-qualification-20261211-213016-cfe68b41.json)
on `07b1e85d` illustrates the difference. Replaying the verified sidecars gave
the following values in MiB, rounded to the nearest MiB. The first two rows
belong to the **same cold Built-in Voice take**.

| Selected sample | Footprint | RSS | Metal allocated | Headroom |
| --- | ---: | ---: | ---: | ---: |
| Cold, highest sampled Metal allocation | 72 | 142 | 2,325 | 6,072 |
| Cold, highest sampled footprint | 243 | 150 | 1,822 | 5,901 |
| First warm take, highest sampled footprint | 341 | 256 | 1,856 | 5,803 |

Use the footprint and remaining budget to assess process pressure. Keep the
Metal and residency measurements alongside them. The views overlap on a
unified-memory system. Adding them double-counts some resources, and the
maxima may occur at different times. A sampled maximum can also miss a short
peak. Check allocation events and the kernel high-water mark separately.
The [iOS budget probe](ios-device-testing.md) can exercise admission logic.
Only a physical target can establish actual allocation, page traffic, thermal
behavior and sustained performance on that hardware.

## Measurement and promotion

1. For an existing result, run `scripts/dev.sh compare RUN --baseline EARLIER_RUN --json`.
   Use `scripts/dev.sh triage RUN_DIR --json` for retained diagnostics. A missing or incompatible
   baseline supplies no delta. Verify source, optimization, take count and memory status.
   To compare marked speech from two saved Mac runs without generating again, use
   [compare-retained](telemetry-and-benchmarking.md#recheck-saved-mac-audio).
2. Before a change that can affect samples, preregister the machine screen and its self-test
   noise floor (RF-57). Keep fixed seeds. Run deterministic tests and `scripts/dev.sh check`.
3. Measure only on a committed checkpoint with installed assets. Confirm zero other workers
   in the live agent list and `python3 scripts/active_workers.py status`, no competing host
   sessions and a quiet machine. Follow the [lead-only rules](../../CLAUDE.md) and read the
   lane's help. Use [Mac](macos-testing.md) or [physical iPhone](ios-device-testing.md)
   profiling for CPU, memory or Metal. iPhone Instruments requires a wired connection.
4. Keep raw traces and private audio local. Check status, aligned peaks, coverage, memory
   qualification, accepted and refused takes, and build receipts. Verify the separate
   [QC gates](qc.md). Do not promote a synthetic test, offline score or one clean timing
   into a quality verdict. Preserve failed evidence. Give any justified rerun a new ID.
5. Follow [quality promotion](quality-promotion.md) for the exact release source. A local
   result does not authorize publishing history, tagging, signing or deployment.
