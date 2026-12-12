# Vocello Qwen3 runtime contracts (`VocelloQwen3Core`)

This directory is Vocello's first-party Qwen3 runtime contract, capability, clone-manifest, and lineage package, originally derived from [`mlx-audio-swift`](https://github.com/Blaizzy/mlx-audio-swift) `v0.1.2`.

In **Vocello 4.0** (`R400-07`), all MLX dependencies (`mlx-swift`, `mlx-swift-lm`) and the legacy `MLXAudioCore`, `MLXAudioCodecs`, `MLXAudioMark`, and `MLXAudioTTS` targets were retired and replaced by [`VocelloMetal4Core`](../VocelloMetal4Core/README.md), Vocello's pure Swift 6 and Metal 4 inference engine. `VocelloQwen3Core` keeps the stable `MLXAudio` SwiftPM package identity for workspace compatibility and has **zero external remote dependencies**, depending only on `../VocelloMetal4Core`.

## Checked-in products and targets

- **`VocelloQwen3Core`** - the stable first-party facade imported by `QwenVoiceCore`. It owns typed model-bundle, capability, sampling, memory, request, engine-lease, classified generation-session, clone-reference conditioning/manifest, audio-marking, terminal, cancellation, finalization, and diagnostic contracts.
- **`Qwen3RuntimeTests`** - deterministic XCTest coverage for the runtime contracts, session state machine, clone-prompt manifest integrity, and audio-marking contracts owned by this package.

There are no checked-in STT, speech-to-speech, VAD/diarization, UI, MLX, or non-Qwen TTS targets.

## Loading and inference

The public `VocelloQwen3Engine` actor preserves session and lease types for
compatibility. Its `load` method always throws `VocelloQwen3EngineError.modelLoadingUnavailable`
without changing actor state. Only package tests inject a backend.
`VocelloQwen3Runtime.prepareModelBundle` handles prepared-directory metadata.
Vocello's app and CLI hosts use [`NativeRuntimeFactory.make`](../../Sources/QwenVoiceCore/NativeRuntimeFactory.swift)
to create the in-process Metal 4 engine that owns loading, inference and teardown.

## Supported model contract

The owned model family is **Qwen3-TTS 12 Hz**. Vocello ships the 1.7B Base (Voice Cloning), CustomVoice (Built-in Voice), and VoiceDesign families as one mixed-precision hybrid checkpoint per mode: 4-bit weights with `text_embedding` and the talker's `self_attn` projections at 8 bits (`PowerBeef02/*-hybrid-attn`, unchanged across Vocello 3.1, 3.2.x, and 4.0).

Authoritative repository IDs, pinned Hugging Face revisions, artifact versions, required files, tokenizer profiles, exact byte sizes, and SHA-256 digests live in:

- [`Sources/Resources/qwenvoice_contract.json`](../../Sources/Resources/qwenvoice_contract.json)
- `Sources/Resources/qwenvoice_production_model_catalog.json` (generated from `qwenvoice_contract.json` and `config/model-artifact-receipts.json`)

The native Metal 4 neural execution for Talker, Code Predictor, 12 Hz Mimi speech codec, ECAPA-TDNN speaker encoder, and AudioSeal `0x56C0` watermarking lives in [`Packages/VocelloMetal4Core/`](../VocelloMetal4Core/README.md). Do not add a model to this README as a declaration of support; update the contract, catalog receipts, loader validation, tests, and benchmark evidence together.

## Integration and ownership

Vocello consumes `VocelloQwen3Core` and `VocelloMetal4Core` as owned local packages from the generated Xcode project (`project.yml`):

- `QwenVoiceBackendCore` holds narrow, dependency-light provenance and policy vocabulary.
- `VocelloQwen3Core` defines the typed Qwen3 model-bundle, sampling, memory, clone-artifact (`CLONE_ARTIFACT_FORMAT.md`), audio-marking (`AudioMarking.swift`), and classified-session contracts, enforced fail-closed by `scripts/qwen3_core_contract.py` and `FACADE_API_BASELINE.json`.
- `VocelloMetal4Core` executes all GPU inference, zero-copy `MAP_SHARED` weight residency, deterministic GPU Philox4x32-10 sampling, `B = 1..4` Talker batching, Mimi streaming decode, ECAPA-TDNN speaker encoding, and AudioSeal watermarking against ahead-of-time compiled shaders (`VocelloMetal4Shaders.bundle/default.metallib`).
- `QwenVoiceCore` coordinates host admission, `Metal4SpeechEngineActor`, `Metal4GenerationBridge`, `Metal4TokenizerLoader`, clone reference preparation, `PCM16StreamLimiter`, `IncrementalPCM16WAVFileWriter`, `AudioPublicationMarker`, Fast QC, and telemetry across macOS, iOS, and the `vocello` CLI.

Sampling and memory policy remain immutable, request-local values (`temperature = 0.9`, `topK = 50`, `topP = 1.0` across talker and subtalker stages since `RF-58`, with request-local `VocelloQwen3ReferenceParity` overrides gated strictly behind registered internal-diagnostics knobs). Under App Store Guideline 2.5.19 (`RF-73`), shipping iOS builds compile out all `QVOICE_*` and `QWENVOICE_*` environment-variable reads across `RuntimeDebugGate.swift` and host targets (`scripts/verify_ios_release_artifacts.py`).

```swift
.package(path: "Packages/VocelloQwen3Core")
```

Both `VocelloQwen3Core` and `Qwen3RuntimeTests` target `macOS 26+` and `iOS 26+` under Swift 6.2 tools with warnings-as-errors, strict memory safety, `MemberImportVisibility`, `NonisolatedNonsendingByDefault`, and `InferIsolatedConformances`.

## Verification

From the repository root, run the deterministic native test lane or contract validator:

```sh
python3 scripts/qwen3_core_contract.py validate
scripts/dev.sh test --all
scripts/dev.sh test --metal
```

`scripts/dev.sh test --all` runs the full deterministic Mac lane including `Qwen3RuntimeTests`.
`scripts/dev.sh test` can select a subset from the working tree. The separate `--metal` lane
covers synthetic engine tests. `scripts/dev.sh check` runs the applicable local checks and
push CI on `main` is the integration gate.

## Provenance and license

The contract index, immutable import lineage, package compatibility, ownership boundary, and current capabilities are recorded in [`RUNTIME_MANIFEST.json`](RUNTIME_MANIFEST.json), [`LINEAGE.json`](LINEAGE.json), [`COMPATIBILITY.json`](COMPATIBILITY.json), [`OWNERSHIP.json`](OWNERSHIP.json), and [`RUNTIME_CAPABILITIES.json`](RUNTIME_CAPABILITIES.json). `UPSTREAM_BASELINE.json` is the immutable origin import inventory; `CURRENT_INVENTORY.json` is the derived retained-file inventory; and `SEMANTIC_DELTAS.json` records semantic deltas, including the `R400-07` retirement of MLX modules in favor of `VocelloMetal4Core`. Attribution and notices remain preserved in [`ORIGINS.md`](ORIGINS.md), [`NOTICES.md`](NOTICES.md), and [`LICENSE`](LICENSE).
