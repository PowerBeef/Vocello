---
status: active
owner: backend-and-platform
reviewed: 2026-12-12
summary: macOS runtime boundaries, the 3.2.1 removal of both hardened-runtime exceptions and the 4.0 policy after MLX retirement.
sourceOfTruth:
  - Sources/QwenVoice.entitlements
  - config/macos-entitlement-policy.json
  - scripts/entitlement_contract.py
---
# Runtime hardening and trust boundary

**Status:** Accepted
**Owners:** Backend runtime, macOS, release/QA
**Review trigger:** Entitlement, dynamic-library, model-loading, or runtime-override changes

## Decision

Vocello's macOS engine remains outside the App Sandbox because the local model workflow and
user-selected folder integration remain incompatible with the App Sandbox profile. The app uses
the hardened runtime (since 2026-09-15 it hosts the engine itself; the former XPC service is gone)
and keeps only `com.apple.security.app-sandbox=false` and `com.apple.security.device.audio-input=true`.
On 2026-12-08 (`BKL-92`), empirical Developer ID hardened-runtime testing proved that both legacy
exceptions (`com.apple.security.cs.disable-library-validation` and
`com.apple.security.cs.allow-unsigned-executable-memory`) and the inert sandbox-only
`com.apple.security.files.user-selected.read-write` entitlement are unnecessary for `mlx-swift 0.32.3`,
`mlx-swift-lm 3.32.3`, and same-team re-signed `Sparkle 2.10.0`, so all three were removed.
That test covers 3.2.1. On December 10, `R400-07` retired both MLX packages. The 4.0
candidate uses [the in-process Metal 4 engine](../ARCHITECTURE.md#4-engine-core-qwenvoicecore)
and its compiled shader bundle under the same entitlement limits.

Vocello does not load user-selected executables, plug-ins, frameworks, or arbitrary dynamic
libraries. Library validation remains enabled, unsigned executable memory remains disallowed, and
all execution stays constrained to the signed application, pinned Swift packages, same-team
embedded frameworks, and catalog-verified model data.

## Assets and trust boundaries

| Asset | Trusted producer | Required controls |
| --- | --- | --- |
| App executable | Verified release workflow | Hardened runtime, matching Team ID, nested signature verification, notarization, staple validation |
| Swift/runtime dependencies | Repository manifests | Exact pins, lock agreement, action SHA pins, SBOM and dependency automation |
| Model files | Product catalog | Immutable revision, safe relative path, exact size and SHA-256, verified staging, atomic install |
| User audio, prompts, voices, history | Local user workflow | App-owned directories, no tracked content, privacy-safe bounded diagnostics, explicit export |
| Engine requests | In-process store | One active generation owner (`IOSGenerationOwnershipAuthority`), typed cancellation barrier |
| Diagnostic overrides | Maintainer-run scripts | Internal-build capability plus `QWENVOICE_DEBUG`, classified registry, isolated storage, privacy-safe override provenance |

Network content is data, never executable code. Redirects remain HTTPS and host-allowlisted. A
downloaded artifact cannot become installed until its catalog identity, path, size, and digest pass.

## Compensating controls

1. `scripts/verify_release_bundle.sh` fails signed releases when the app's Team ID differs from
   its signed metadata or the expected release identity, or when the bundle embeds an XPC service.
2. The Mac release workflow verifies the candidate and produces a draft. The separate
   [promotion workflow](../reference/quality-promotion.md) validates the evidence for
   that tag before publication.
3. Production-affecting environment overrides are inventoried in
   `config/runtime-debug-knobs.json` and require both the repository-owned
   `VOCELLO_INTERNAL_DIAGNOSTICS` build capability and explicit `QWENVOICE_DEBUG`. Distribution
   routes omit the capability, and internal generation telemetry binds active overrides by key and
   digest without retaining their raw values.
4. Path overrides must be absolute, normalized, writable, and debug-gated. They are for isolated
   tests and acceptance fixtures, not for selecting a production runtime or library.
5. `config/concurrency-safety.json` inventories every owned `@unchecked Sendable` declaration and
   binds it to an owner, synchronization invariant, and deterministic evidence.
6. The store owns one generation at a time. Cancellation must reach a terminal barrier before
   unload, and cancellation is a typed terminal state rather than a string-shaped failure.
7. Diagnostics use allowlists and bounded retention; default persistence excludes prompts,
   transcripts, absolute paths, usernames, device identity, URLs, and secrets.
8. `config/macos-entitlement-policy.json` is the exact per-role allowlist. The app receives only
   the two documented app capabilities (`app-sandbox=false` and `device.audio-input=true`, with
   zero hardened-runtime CS exceptions); nested frameworks and the code inside them (Sparkle's
   `Autoupdate` and `Updater.app`; its XPC services are removed because the app is not sandboxed),
   like any other Mach-O in the bundle besides the app's executable, receive none.
   `scripts/entitlement_contract.py` checks source routing and
   rejects owned arbitrary-code loading APIs on every deterministic change, while packaged release
   verification compares the actual signed entitlements against the same allowlist.
9. The policy records both retired MLX packages as `null` in `mlxExceptionReview.reviewedPins`.
   The validator compares that record to the resolved dependencies. Reintroducing either
   package or either exception requires an explicit review and policy change.

## Explicitly unsupported

- Disabling SIP, ad-hoc substitution of shipped binaries, or signature modification.
- Loading arbitrary plug-ins, frameworks, model-side scripts, or executable model artifacts.
- Enabling distributed behavior through process environment, even when `QWENVOICE_DEBUG` is set.
- Trusting a model solely because it came from a configured host or immutable revision.
- Treating an unsandboxed app as permission to broaden file, network, or process access.

## Residual risk and reconsideration

Running outside the App Sandbox still keeps dependency, model-data, and file-handling boundaries
critical, even after removing `com.apple.security.cs.disable-library-validation` and
`com.apple.security.cs.allow-unsigned-executable-memory`. The release and runtime contracts enforce
those boundaries fail-closed. Re-evaluate App Sandbox viability whenever engine packaging
or Apple platform capabilities change. Repeat signed verification for the actual release
candidate. The December 8 check on 3.2.1 does not qualify a Metal 4 build.
