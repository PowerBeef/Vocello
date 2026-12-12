# Qwen3 clone artifact format

This is the 4.0 **facade serialization contract** in
[`VocelloQwen3ClonePrompt`](Sources/VocelloQwen3Core/LoadedModel.swift).
The product Metal bridge reuses an [in-memory prompt](../../docs/ARCHITECTURE.md#48-voice-cloning-cache)
by conditioning digest. A saved voice, a normalized reference file and a serialized facade
prompt have different lifetimes. A saved voice does not imply a prompt directory exists.

## File set

| File | Contents |
| --- | --- |
| `manifest.json` | Schema 3, speaker feature version, optional `refText` and `metadata`, mode flags and payload presence flags |
| `integrity.json` | Schema 1, byte count and SHA-256 for the manifest and each declared payload |
| `speaker_embedding.bin` | When declared, a nonempty vector of finite Float32 values, four little-endian bytes per value, no header |
| `ref_codes.json` | When declared, a JSON array of Int32 arrays |

The mode flags must be complementary. X-vector-only mode requires the embedding. In-context
learning (ICL) requires nonblank reference text and a nonempty rectangular code array with
positive width. Any supplied embedding must be nonempty and finite. The presence flags determine
the exact file set even when a payload is optional for that mode.

**Treat the entire directory as private.** The manifest can contain the actual reference
transcript. Optional metadata such as a transcript hash does not redact `refText`. Keep these
files out of Git, reports, screenshots and shared diagnostics.

## Manifest identity

[`CloneReferenceConditioning.swift`](Sources/VocelloQwen3Core/CloneReferenceConditioning.swift)
provides the three components of `speakerFeatureVersion`. Their joined value is
`qwen-speaker-mel-v1+icl-ref-edges-trimmed-v4+metal4-v1`. A different feature version,
including one ending in an MLX version, fails the reader's equality check.

When the caller supplies expected metadata, each non-nil expectation must match. The fields
cover model ID, revision, artifact version and integrity-manifest digest, language, source audio
fingerprint, transcript hash and presence, x-vector-only mode and runtime profile signature.
An unspecified field imposes no comparison. Supply all relevant expectations before reuse.

## Integrity and publication

`writeAtomically(to:)` validates the mode and writes a unique sibling staging directory.
It hashes the manifest and payload bytes, writes the integrity record and then moves or replaces
the destination. `load` checks the integrity schema, verifies the manifest before decoding it,
checks schema, mode and feature version, and compares both the integrity keys and directory
entries to the declared file set. Payloads are length- and hash-checked before decoding.
The loader validates the reconstructed prompt again.

## Compatibility and rebuild

Reject an incompatible or damaged artifact and rebuild from the authorized local reference
when available. Never rename old 3.x safetensors payloads into this format or edit their
version token. The earlier specification is in `v3.2.1:Packages/VocelloQwen3Core/CLONE_ARTIFACT_FORMAT.md`.

[`Qwen3CloneArtifactIntegrityTests`](Tests/Qwen3RuntimeTests/Qwen3CloneArtifactIntegrityTests.swift)
covers round trips, tampering, schema and mode checks, the feature identifier, non-finite
embeddings and reference edge conditioning. From the repository root, `scripts/dev.sh test --all`
includes the `Qwen3RuntimeTests` bundle. See the [maintenance guide](../../docs/reference/qwen3-core-maintenance.md)
for changes to the compatibility contract.
