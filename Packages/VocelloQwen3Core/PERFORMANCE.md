# Qwen3 contracts and Metal 4 performance

The SwiftPM name `MLXAudio` is retained for compatibility. For the 4.0 candidate,
`VocelloQwen3Core` owns contracts and tests. [`VocelloMetal4Core`](../VocelloMetal4Core/README.md)
executes inference. The [host architecture](../../docs/ARCHITECTURE.md#44-synthesis-pipeline)
shows the path from admission to atomic output. To study a 3.x result, read the corresponding
version of this document with `git show v3.2.1:Packages/VocelloQwen3Core/PERFORMANCE.md`.

## Where to start

| Symptom | First boundary to inspect | Distinction to preserve |
| --- | --- | --- |
| Slow load or wake | `MLXTTSEngine.ensureMetal4ModelLoaded` and `Metal4SpeechEngineActor.ensureLoaded` | Cold load, derived decoder-cache creation, resident reuse and wake are separate cases. |
| Slow clone startup | `Metal4GenerationBridge.resolveClonePreparation` and `Metal4Qwen3Synthesizer.extractVoiceClonePrompt` | Cache hits bypass normalization. Transcript-backed prompts also encode reference codes. The [manifest](CLONE_ARTIFACT_FORMAT.md) describes a separate serialization contract. |
| Late first audio | `Metal4Qwen3PromptAssembler`, Talker prefill, first decoder window, bridge chunk drain | First generated codes, first written PCM, preview delivery and audible playback are different timestamps. |
| Throughput | `Metal4TalkerEngine` and `Metal4TalkerBatchSession` | Match text, seeds, row count, mode, hardware and thermal state. Single-take latency and aggregate throughput answer different questions. |
| Large memory peaks | `MappedSafetensors`, `Metal4MimiDerivedWeightsCache` and `Metal4MemoryAllocatorBackend` | Compare process footprint, clean mappings and observed GPU allocations separately. |
| Long completion tail | `Metal4GenerationBridge.finalizeAndPublishStagedWAV` | Finishing the staged WAV, marking, Fast QC and atomic publication are part of a completed product take. |

## Contracts to protect

- Preserve per-request sampling, memory settings and cancellation. The typed lease and classified
  channel in this package have deterministic tests. Validate the host bridge separately.
- Keep WAV appends ordered ahead of matching previews. A non-EOS finish, failed marking, failed
  Fast QC or cancellation before publication must not produce a successful take.
- Keep codec history, per-row random state and prompt identities isolated. Check batch identity
  and clone conditioning in the appropriate package or host lane after a change.
- Review the capability and provenance files listed in [the package README](README.md).
  The imported baseline describes lineage. Use the current implementation to interpret traces.

## Verification

Run from the repository root. These checks do not establish a performance improvement.

```sh
python3 scripts/qwen3_core_contract.py validate
scripts/dev.sh test --all
scripts/dev.sh test --metal
```

Use the [performance guide](../../docs/reference/performance-guide.md) for measurements and
the [benchmark contract](../../docs/reference/telemetry-and-benchmarking.md) for evidence.
Keep a claim diagnostic until it has compatible, optimized, source-bound measurements.
A change that can alter samples also needs the RF-57 preregistered screen and noise floor.
