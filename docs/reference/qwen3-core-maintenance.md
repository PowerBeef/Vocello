---
status: active
owner: backend-and-platform
reviewed: 2026-12-12
summary: Maintaining the owned Qwen3 core package — zero-MLX contract posture alongside VocelloMetal4Core, the authority order of its contracts, and the review checklist guarded by `scripts/qwen3_core_contract.py`.
sourceOfTruth:
  - Packages/VocelloQwen3Core/Package.swift
  - Packages/VocelloMetal4Core/Package.swift
  - Packages/VocelloQwen3Core/LINEAGE.json
  - Packages/VocelloQwen3Core/RUNTIME_CAPABILITIES.json
  - Packages/VocelloQwen3Core/SEMANTIC_DELTAS.json
  - scripts/qwen3_core_contract.py
---
# Maintaining Vocello Qwen3 Core

The source under `Packages/VocelloQwen3Core/` is Vocello's owned Qwen3 contract, capability,
clone-manifest, and lineage package, originally derived from `mlx-audio-swift` `v0.1.2`. In Vocello
4.0 (`R400-07`), all MLX dependencies and `MLXAudio*` execution modules were retired and replaced by
[`Packages/VocelloMetal4Core/`](../../Packages/VocelloMetal4Core/README.md), Vocello's pure Swift 6 +
Metal 4 inference engine. Product sources continue to consume the stable `VocelloQwen3Core` facade
for typed model-bundle, capability, sampling, memory, session, clone-prompt manifest, and
audio-marking contracts (`scripts/qwen3_core_contract.py`), while `VocelloMetal4Core` executes all
GPU inference. See the [owned Qwen3 runtime ADR](../decisions/owned-qwen3-runtime-monorepo.md).

See the [model guide](qwen3-tts-guide.md), [performance guide](performance-guide.md),
[upstream review points](../../Packages/VocelloQwen3Core/UPSTREAM.md) and
[Swift dependency policy](../../config/swift-dependency-update-policy.json). The
[MLX guide](mlx-guide.md) describes 3.x only.

## Authority

Use these sources in order:

1. Runtime source and deterministic tests.
2. `LINEAGE.json`, `COMPATIBILITY.json` and `OWNERSHIP.json` for provenance and boundaries.
3. `RUNTIME_CAPABILITIES.json` for current behaviour and evidence.
4. `UPSTREAM_BASELINE.json` and `SEMANTIC_DELTAS.json` for the upstream comparison.
5. `PERFORMANCE.md`, `CLONE_ARTIFACT_FORMAT.md` and the Qwen and codec guides for design narrative.
6. Dated audits only for research context.

`QwenVoiceCore` owns admission, tokenizer loading, host policy and publication.
`VocelloQwen3Core` defines the typed facade and compatibility contracts. `VocelloMetal4Core`
owns the mapped weights, kernels, neural stages and synthesis sessions.
`QwenVoiceBackendCore` is the narrow app-owned policy and provenance vocabulary.

## Local change policy

Change the package that owns the behavior. Both owned packages use Swift tools 6.2,
warnings as errors and strict memory safety. `Packages/VocelloQwen3Core/Package.swift`
retains the `MLXAudio` package name, one library and the `Qwen3RuntimeTests` XCTest target.
Its only package dependency is the local Metal 4 core, which has no remote dependencies.

For a facade change, update capability coverage, named tests, documentation, semantic deltas
and evidence classification together. Keep the baseline immutable. Avoid nested Git repos,
wholesale imports and package-local `.build` output. Use the repository runners for native
work so the host lock and shared scratch paths apply.

## Production contracts

- For model availability, follow `MLXTTSEngine.ensureMetal4ModelLoaded` into
  `Metal4SpeechEngineActor`. The actor validates load identity across reuse, wake and reload.
  For tokenizer and model delivery rules see [model delivery](model-delivery.md).
- Preserve request-local sampling, memory policy and typed cancellation across single and
  multi-row takes. A row may publish only after its own output, marking and Fast QC succeed.
  Trace [the host publication path](../ARCHITECTURE.md#44-synthesis-pipeline) separately
  from the facade's classified-session tests.
- The Metal actor's digest-keyed prompt LRU and the facade's
  [versioned clone serialization](../../Packages/VocelloQwen3Core/CLONE_ARTIFACT_FORMAT.md)
  are distinct. Keep feature identity, reference preprocessing and the active backend's
  numerical version aligned. Never put reference data or prompts in committed examples.
- [The codec](mimi-codec-guide.md) uses unchanged source weights and a purgeable derived
  decoder cache. Protect precision, partition timing, reference history and stream boundaries
  with the related tests. See the [performance map](../../Packages/VocelloQwen3Core/PERFORMANCE.md).

## Selective upstream intake

Intake is selective engineering on local `main`, not a rebase. An external upstream checkout may be
used read-only for comparison; it is never a development branch or an alternate source authority.
The tracked upstreams are mlx-audio-swift (the origin), mlx-audio (Python) and the official
QwenLM reference ([`UPSTREAM.md`](../../Packages/VocelloQwen3Core/UPSTREAM.md)).

1. Compare the upstream commit with the recorded import baseline (`UPSTREAM_BASELINE.json`) and the
   current semantic ledger (`SEMANTIC_DELTAS.json`).
2. Record the reviewed head in `LINEAGE.json` (`lastReviewedUpstream`) and in `UPSTREAM.md`'s
   ledger, with each change's disposition. Never rebuild the immutable import inventory to record a
   newer review point; rebuild the baseline only for an explicitly approved new import lineage.
3. Port only behaviour that preserves Vocello's model, artifact, streaming, cancellation, memory,
   output and telemetry contracts, as isolated commits. Update `RUNTIME_CAPABILITIES.json` and the
   affected `SEMANTIC_DELTAS.json` entries.
4. Review the appropriate feature, reference-preprocessing or backend token in
   `CloneReferenceConditioning.swift` for a conditioning change. Incompatible stored prompts
   must fail closed. Swift repins require explicit authorization and the evidence in
   `config/swift-dependency-update-policy.json`.
5. Run `scripts/dev.sh regen`, which rebuilds the current inventory and the facade API baseline
   (`python3 scripts/qwen3_core_contract.py rebuild-current-inventory` and
   `rebuild-facade-api-baseline`) with the other generated artifacts.
6. Regenerate the Xcode project when products or dependencies change
   (`./scripts/regenerate_project.sh`; `--verify` also runs the contract gate).
7. Run `scripts/dev.sh check` (its contract lane runs `python3 scripts/qwen3_core_contract.py
   validate`), or `scripts/dev.sh ci` to reproduce push CI serially. Commit on `main`; CI on `main`
   is the gate.

Benchmark evidence stays `diagnostic` or `unverified` after a runtime-impacting change until a
matching clean record exists. A measured claim needs a validated generation record (schema v3;
`rtf` = wall ÷ audio, lower is faster, declared through `run.rtfDefinition`; `decodeSpeedupX` is the
old inverted figure; `toolchain.optimization` comes from the hash-bound build receipt, never a
literal). Language or prosody evidence names its recognizer family (Apple Speech in the iPhone app;
QC v2's Qwen3-ASR and Whisper large-v3 on the Mac, `qc.py language-bench`; two families for
consensus). Model-dependent benchmarks are not required for documentation-only or ordinary
deterministic changes.

Never replace the directory wholesale, infer parity from matching filenames, or treat a newer
upstream implementation as equivalent without deterministic and benchmark evidence.

## Review checklist

- [ ] The change belongs in the lower-level runtime.
- [ ] `RUNTIME_CAPABILITIES.json` covers every owned runtime file.
- [ ] Tests and documentation references exist.
- [ ] Measured claims cite a current record or carry an explicit non-current evidence class.
- [ ] Immutable lineage and the separate upstream review point are current.
- [ ] Package products and dependency pins still match `COMPATIBILITY.json`.
- [ ] Incompatible clone conditioning changes advance the relevant feature or backend token.
- [ ] `scripts/dev.sh check` passes without writing `.build` inside the owned package, and CI on
      `main` is green after the push.
