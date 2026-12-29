---
status: active
owner: release-qa
reviewed: 2026-12-12
summary: Standing policy: Vocello is the public name; QwenVoice/QVoice remain compatibility identities wherever change would break imports, signatures, persisted data, or evidence — with the compatibility map and migration bar.
sourceOfTruth:
  - project.yml
  - Packages/VocelloQwen3Core/Package.swift
  - Packages/VocelloMetal4Core/Package.swift
---
# Product identity compatibility

> **Currency review (2026-08-27):** the new support, attribution, and Settings surfaces use Vocello
> publicly while retaining the existing module, bundle, storage, and evidence compatibility IDs.
> No identity migration was introduced.

**Status:** Accepted
**Owners:** Release/QA with affected platform owners
**Review trigger:** Branding, bundle/module identity, storage root, App Group, environment key, or schema changes

## Decision

**Vocello** is the public product name. **QwenVoice** and **QVoice** remain compatibility identities
where changing them would break source imports, signatures, persisted data, scripts, or historical
evidence. They are not stale branding to replace opportunistically.

Persistent identifiers may change only through a separately reviewed migration that proves
backward reads, atomic transfer, rollback, and preservation of installed models, voices, outputs,
history, diagnostics, and release identity.

## Compatibility map

| Surface | Current contract | Policy |
| --- | --- | --- |
| Public app/site/release name | Vocello | Use for user-facing copy and new public artifacts |
| Repository | `PowerBeef/Vocello` (renamed from QwenVoice; GitHub redirects the old name) | Stable project and automation identity |
| Swift application/core modules | `QwenVoice*` | Preserve until a facade-backed source migration proves compatibility |
| Qwen3 facade | `Packages/VocelloQwen3Core` | `MLXAudio` remains the manifest name and Xcode package key. The only library product is `VocelloQwen3Core`. |
| Native runtime | `Packages/VocelloMetal4Core` and `VocelloMetal4Shaders.bundle`, on the Mac also `VocelloExactShaders.bundle` and `VocelloExactAcceleratorShaders.bundle` | Use the first-party Metal 4 engine. `MLXTTSEngine` is the existing Swift host name. |
| macOS/iOS bundle IDs | `config/apple-platform-capability-matrix.json` | Never rename without signed update and data/keychain migration review |
| Shared iOS App Group | `group.com.patricedery.vocello.shared` | Persistent container identity; never rotate without container migration |
| macOS support directory | `QwenVoice` / debug-isolated equivalent | Preserve installed models, voices, outputs, and history |
| iOS managed support directory | `Q-Voice` fallback or App Group `Vocello` root | Preserve for fallback and migration compatibility |
| Environment variables | `QWENVOICE_*` and `QVOICE_*` | Existing names remain stable; every production use is registered and gated/classified |
| Telemetry and benchmark schemas | Versioned QwenVoice/Vocello records | Additive evolution with backward decoding; historical records are immutable |
| XPC service and wire names | Retired 2026-09-15 with the in-process Mac engine (CONV-03) | Historical records keep their names; no wire protocol remains |

## New naming

Use Vocello names for new public APIs. Keep the Qwen3 facade and the Metal 4 implementation
distinct. `R400-07` retired the MLX runtime and the old `MLXAudio*` products. Preserve the
remaining package key and existing identifiers where tools or stored data rely on them.
Use Vocello naming for new persistent identifiers when this requires no installed-state migration.

## Migration requirements

Any proposal to remove a compatibility identity must include:

1. an inventory of readers, writers, signatures, scripts, CI, and tracked evidence;
2. a versioned forward migration with backward-read support;
3. atomicity, interruption, corruption, and rollback tests;
4. platform-specific release/update behavior;
5. privacy review for copied or renamed user data;
6. documentation and support messaging;
7. evidence that no historical benchmark or release identity was rewritten.
