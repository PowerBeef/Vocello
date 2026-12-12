---
status: active
owner: backend-and-platform
reviewed: 2026-12-12
summary: Swift 6 and Metal 4 performance on main, from host isolation, command submission and mapped weights to measurement, profiling, memory qualification and promotion.
sourceOfTruth:
  - project.yml
  - Sources/QwenVoiceCore/NativeMemoryPolicyResolver.swift
  - Sources/QwenVoiceCore/Metal4MemoryAllocatorBackend.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Runtime.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - config/memory-qualification-policy.json
  - config/toolchain.json
  - scripts/macos_test.sh
  - scripts/ios_device.sh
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
target. An explicit shader directory is a standalone test facility. A missing product
library is a packaging failure. Do not add a runtime source compiler to a product.

### Submission and resource lifetime

The runtime uses three command slots and allows two in-flight submissions. Before reusing
a slot it checks the relevant event value. `submitAsync` returns a ticket. Its owner must
wait for completion or drain the outstanding work. Keep buffers, argument tables, mappings
and residency alive until the last referencing command completes. Deferred removal of a
residency set is event-bound. Encoding a command or returning from submission cannot prove
the GPU has finished reading a buffer.

A drain reports whether all events and callbacks completed, even if one failed. Use
`requireIdle()` for a successful idle queue. A ticket belongs to one runtime. Waiting on it reports
the earliest failed submission through that ticket. Diagnostics keep the exact recent ticket errors
and retain the first failure through subsequent waits and drains.

A poisoned runtime is retired. Preserve the failure, check the lifecycle and fault epochs
and verify the next operation cannot reuse stale resources. Test teardown and wake alongside
the arithmetic in a kernel change. A smaller wall time caused by missing synchronization
is a correctness failure.

### Sampling invariants

The production Talker sampler uses Philox4x32-10 with counter
`(step, codebook, 0, 0)` and key `(seedLow, seedHigh)`. Greedy selection breaks
ties by lowest token ID. With positive temperature, top-k retains all logits at
the kth value, matching [the Transformers top-k filter](https://github.com/huggingface/transformers/blob/main/src/transformers/generation/logits_process.py#L549).
Further probability filters may still remove candidates. A top-k of one therefore
matches greedy selection for a unique maximum. The synthetic suite dispatches the
production kernel against independent CPU vectors and explicit ties.

### Compute and batching

The [Talker](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift)
and [batch session](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerBatchSession.swift)
share mixed-precision weights. Inspect prefill and autoregressive decode separately.
The predictor runs 15 steps per audio frame. Measure actual bandwidth, occupancy or CPU
submission gaps before changing fusion, precision, threadgroup shape or the number of waits.

For a kernel edit check dtype, dimensions, offsets, tails, alignment, bounds and resource
lifetime. Include partial tiles and nonuniform row completion. Compare a single row to that
same row in a batch with fixed seed and prompt. Run the smallest applicable test first.

```sh
scripts/dev.sh test --metal --only TalkerMetal4Tests
scripts/dev.sh test --metal --only TalkerBatchAndHibernationTests
scripts/dev.sh test --metal --only MimiCodecMetal4Tests
scripts/dev.sh test --metal --only AudioSealMetal4Tests
```

## Memory and device behavior

[`MappedSafetensors`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/MappedSafetensors.swift)
wraps read-only `MAP_SHARED` mappings without copying weights into new dirty buffers. Mapped
size, GPU residency, allocated Metal bytes and process `phys_footprint` measure different
things. Do not sum the app and engine in a single process.

| Signal | Interpretation |
| --- | --- |
| Kernel footprint and headroom | Process cost and remaining device margin. Check capture success, pressure events and observation gaps. |
| `MTLDevice.currentAllocatedSize` | Metal allocation at observation time. Clean mapped buffers may still appear here. |
| `NativeMLXMemorySnapshot` | Compatibility schema populated by [the Metal allocator backend](../../Sources/QwenVoiceCore/Metal4MemoryAllocatorBackend.swift). The peak is observed since reset, the cache field is zero and recorded limits do not impose an allocator cap. |
| End-of-take growth | Compare like modes after warmup using the retained-memory policy. Inspect cache hits, pending submissions, row count and recent pressure events. |

The [Mimi v2 cache](mimi-codec-guide.md#source-precision-and-derived-weights) holds packed
FP16 matrices and FP32 auxiliary data. A clone encoder can retain the original source mapping.
Measure a first build and reuse separately. For pressure tests distinguish soft trim, hibernation,
wake and [full unload](../ARCHITECTURE.md#45-memory-policy). Verify desktop lease release on
idle and foreground behavior on iOS. Check device thermal state, app headroom, interruption
and capture coverage before attributing a slowdown to a kernel.

## Measurement and promotion

1. For an existing result, run `scripts/dev.sh compare RUN --baseline EARLIER_RUN --json`.
   Use `scripts/dev.sh triage RUN_DIR --json` for retained diagnostics. A missing or incompatible
   baseline supplies no delta. Verify source, optimization, take count and memory status.
2. Before a change that can affect samples, preregister the machine screen and its self-test
   noise floor (RF-57). Keep fixed seeds. Run deterministic tests and `scripts/dev.sh check`.
3. Measure only on a committed checkpoint with installed assets. Confirm zero other workers
   in the live agent list and `python3 scripts/active_workers.py status`, no competing host
   sessions and a quiet machine. Follow the [lead-only rules](../../AGENTS.md) and read the
   lane's help. Use [Mac](macos-testing.md) or [physical iPhone](ios-device-testing.md)
   profiling for CPU, memory or Metal. iPhone Instruments requires a wired connection.
4. Keep raw traces and private audio local. Check status, aligned peaks, coverage, memory
   qualification, accepted and refused takes, and build receipts. Verify the separate
   [QC gates](qc.md). Do not promote a synthetic test, offline score or one clean timing
   into a quality verdict. Preserve failed evidence. Give any justified rerun a new ID.
5. Follow [quality promotion](quality-promotion.md) for the exact release source. A local
   result does not authorize publishing history, tagging, signing or deployment.
