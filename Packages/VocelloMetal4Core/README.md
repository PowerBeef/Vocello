# Vocello Metal 4 Core (`VocelloMetal4Core`)

`VocelloMetal4Core` is Vocello's first-party, zero-dependency Swift 6 and Metal 4 inference engine for **Qwen3-TTS 12 Hz** on Apple Silicon (`macOS 26+` and `iOS 26+`, introduced for Vocello 4.0). It replaces the third-party MLX and C++ inference stack across Mac, the `vocello` command line, and iPhone/iPad while loading the exact same `PowerBeef02/*-hybrid-attn` safetensors checkpoints installed by Vocello 3.1 and 3.2.x.

## Subsystems

All five neural runtime stages execute directly on Metal 4 with IEEE-safe floating-point math and zero external Swift packages:

1. **28-layer hybrid Q8/Q4 Talker (`Metal4TalkerEngine`, `Metal4TalkerBatchSession`, `Metal4Qwen3PromptAssembler`).** Executes mixed-precision 8-bit attention projections (`self_attn`, `text_embedding`) and 4-bit MLP projections with fused RoPE, pre-allocated KV cache arenas, optional sliding-window KV bounds, deterministic per-row GPU Philox4x32-10 top-k/top-p sampling, and `B = 1..4` batched autoregressive decode for multi-segment and line-batch synthesis on 16 GB+ Macs.
2. **5-layer, 15-pass Code Predictor (`Metal4TalkerEngine`, `Metal4TalkerBatchSession`).** Completes the remaining 15 residual acoustic codebooks per 12 Hz frame inside the Talker's unified Metal 4 command submission.
3. **12 Hz streaming Mimi speech codec (`Metal4MimiEncoder`, `Metal4MimiDecoder`).** Encodes reference clone audio into discrete 16-codebook tokens and streams decoded 24 kHz mono PCM chunks with input-side overlap-and-discard framing.
4. **ECAPA-TDNN speaker encoder (`Metal4SpeakerMelFrontend`, `Metal4SpeakerEncoder`).** Computes the official Qwen magnitude-mel frontend and speaker-identity embedding (`x_vector`) for both transcript-backed ICL and audio-only (`xVectorOnly`) Voice Cloning.
5. **AudioSeal watermark generator (`Metal4AudioSealGenerator`).** Embeds the 24 kHz, 320-sample-aligned fixed `0x56C0` AI provenance watermark at take publication using a bounded 10-slot GPU scratch-buffer pool with zero per-window heap churn.

`Metal4Qwen3Synthesizer` composes these stages behind a typed streaming synthesis session consumed by `QwenVoiceCore`'s `Metal4SpeechEngineActor` and `Metal4GenerationBridge`.

## Memory, residency, and shaders

- **Zero-copy `MAP_SHARED` weight arena (`MappedSafetensors`).** Safetensors files are mapped read-only with POSIX `mmap(..., PROT_READ, MAP_SHARED, ...)` (`madvise(MADV_RANDOM)`) and wrapped via `MTLDevice.makeBuffer(bytesNoCopy:)` into explicit `MTLResidencySet` allocations. Keeping the ~2.16 GB model weights in clean file-backed pages prevents XNU from charging them to dirty `phys_footprint`, keeping active process memory around `220-445 MB` across Mac and physical iPhone 17 Pro with `0.0 MB` steady-state drift.
- **Fast hibernation and wake (`Metal4Runtime`, `Metal4Qwen3Synthesizer`).** Idle and pressure trims detach residency sets and release transient KV/scratch arenas while preserving clean `mmap` mappings, waking back to full GPU residency in ~20-25 ms without re-parsing safetensors headers.
- **Ahead-of-time Metal 4 shaders (`VocelloMetal4Shaders.bundle/default.metallib`).** All `.metal` kernels under `Sources/VocelloMetal4Core/Shaders/` compile ahead of time into the `VocelloMetal4Shaders` bundle target in `project.yml`. Shipping macOS, CLI, and iOS binaries load `default.metallib` directly with zero runtime shader source compilation and zero bundled `.metal` sources on iOS (App Store Guideline 2.5.19). Direct `swift test` runs compile the shader directory on demand for standalone package development only.

## Build hygiene and concurrency

`Package.swift` enforces Swift 6.2 tools with strict memory safety (`strictMemorySafety()`), warnings-as-errors (`treatAllWarnings(as: .error)`), `MemberImportVisibility`, `NonisolatedNonsendingByDefault`, and `InferIsolatedConformances` on both `VocelloMetal4Core` and `VocelloMetal4CoreTests`. In the product, `Metal4SpeechEngineActor` (`Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift`) binds a dedicated `DispatchSerialQueue` executor so synchronous GPU waits never run on `MainActor` or Swift's cooperative thread pool.

## Verification

Run the standalone Metal 4 kernel and subsystem XCTest suite or the workspace deterministic test lane from the repository root:

```sh
swift test --package-path Packages/VocelloMetal4Core --scratch-path build/cache/swiftpm/vocello-metal4-core
scripts/dev.sh test
```
