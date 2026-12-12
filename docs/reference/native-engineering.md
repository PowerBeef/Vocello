---
status: active
owner: backend-and-platform
summary: Native engineering rule for the Metal 4 engine, macOS app and iOS app; Antigravity loads it on demand through .agents/plugins/vocello/rules/native.md when matching files are touched.
reviewed: 2026-12-10
---
# Native rule — engine, macOS app, iOS app

References, read only what the change needs: `docs/reference/performance-guide.md`,
`docs/reference/macos-app-guide.md`, `docs/reference/ios-app-guide.md`,
`docs/reference/localization.md`, `docs/reference/qc.md` (audio QC), `docs/ARCHITECTURE.md`
(`docs/reference/mlx-guide.md` is historical 3.x MLX reference only).
Verification: `scripts/dev.sh test` (macOS unit and owned-runtime tests), `scripts/dev.sh ios`
(generic device-SDK compile). Push CI, and `dev.sh check` when UI-test sources or `project.yml`
change, compile the XCUITest bundles but never run them (routing:
`docs/reference/development-workflow.md`, Daily loop). Use the smallest relevant
physical-device or macOS XCUITest lane at a coherent checkpoint.

## Engine and runtime (`Packages/VocelloMetal4Core`, `Packages/VocelloQwen3Core`, `Sources/QwenVoiceCore`)

- **Metal 4 (`VocelloMetal4Core`) is the only backend.** No MLX (`R400-07`), Core ML, or other third-party
  ML runtime. All `.metal` kernels compile ahead of time into `VocelloMetal4Shaders.bundle/default.metallib`
  with zero runtime shader source compilation in shipping builds. Exact SwiftPM pins in `project.yml`
  (`GRDB`, `Sparkle`, `swift-transformers`, `swift-huggingface`) move only with maintainer
  authorization and evidence (`config/swift-dependency-update-policy.json`).
  The root `swift-huggingface` 1.0.0 pin constrains Hub in `swift-transformers` 1.3.5, which
  accepts 0.8.1 up to 2.0.0 exclusive. Neither owned package imports HuggingFace. After qualification,
  trial removing the root declaration only with a policy that still requires the exact reviewed
  version and revision in the workspace lock. Regenerate, compare the entire resolved graph and
  run the policy's native, tokenizer and isolated download checks before adopting that change.
- **Owned-package & isolation boundaries.** `Packages/VocelloMetal4Core` has zero external dependencies;
  `Packages/VocelloQwen3Core` owns typed contracts, capabilities, clone-prompt manifests, and lineage
  (`scripts/qwen3_core_contract.py`). `Metal4SpeechEngineActor` binds a dedicated serial
  `DispatchSerialQueue` executor off `MainActor` and off Swift's cooperative thread pool so synchronous
  GPU waits and `MTLResidencySet` transitions never block cooperative tasks or cross actor domains.
- **Prewarm reentrancy gate.** `acquirePrewarmSlot()` / `releasePrewarmSlot()` stay paired; never pair a
  throwing `try? await acquirePrewarmSlot()` with an unconditional `defer { releasePrewarmSlot() }`.
- **Lossless core audio; non-dropping frontend events.** Final PCM crosses the actor-owned,
  single-consumer suspending channel; frontend preview uses a separate bounded suspending router. No
  eviction policy for audio-bearing events. Cancelling a producer suspended on the channel wakes the
  pending send rather than publishing or stranding it.
- **Cancellation ownership.** `MLXTTSEngine` conforms to `ActiveGenerationCancellable` on every
  platform. `ActiveGenerationCoordinator` owns one active generation, records the typed reason (`user`,
  `memoryPressure`, `superseded`, `shutdown`) and awaits task termination before trim, unload or release.
  Typed cancellation emits `.cancelled`, never `.failed`, and cannot publish a late result; a completed
  output keeps its History ownership without stale player takeover.
- **Per-tier memory & zero-copy weights.** `MappedSafetensors` maps model weights read-only with
  `MAP_SHARED` + `makeBuffer(bytesNoCopy:)` + `MTLResidencySet` so weights stay outside dirty
  `phys_footprint`. `NativeMemoryPolicyResolver` sets clone-slot, idle-unload, and KV policy per device
  class (`VocelloQwen3MemoryConfiguration`).
- **Sampling is request-local.** Every request gets an effective seed and deterministic GPU
  Philox4x32-10 sampling state (`Metal4TalkerEngine` / `Metal4TalkerBatchSession`); never introduce
  process-global RNG state.
- **Actor-owned surfaces.** Prepared-model loading, metadata, priming and clone-artifact persistence are
  actor-owned public surfaces; the legacy compatibility SPI is retired. Reserved / generating / aborting
  ownership is explicit: open fails once abort owns the reservation and duplicate aborts join one
  finalization. Clone prompt tensors stay actor-owned behind epoch-bound handles.
- **Relief and unload are the host's, not the actor's.** `MLXTTSEngine` closes its own admission gate,
  waits for the running model operation, then calls `NativeEngineRuntime.trimMemory` or `unloadModel`.
  A hard trim clears the host's clone conditioning (its cached handles included), the prewarm marks, the
  MLX buffer cache and the Qwen3 runtime caches, and keeps the weights. A full unload drops
  `MLXModelLoadCoordinator`'s reference to the loaded model, and the `VocelloQwen3Engine` actor and its
  clone handles go with it; every load makes a new actor. A Mac clears the runtime caches for memory
  relief only (a hard trim, or the full unload a trim asked for) and keeps them across an idle or
  explicit unload; the iPhone clears them at every unload, failed load and hard trim. After a hard trim
  the actor still holds its one clone record until the next handle replaces it or the model unloads.
  The actor's own `observeMemoryPressure`, `relieveMemory`, `unload` and
  `acknowledgeProductFinalizationAndRelieveMemory` are internal to the package and run in its tests
  only: do not describe them as the product's mechanism, and route the product through them only as a
  planned change with its own evidence.
- **Decoder drift.** `Qwen3TTSSpeechTokenizer` uses input-side overlap-and-discard; do not change the
  output side.
- **Convergence authority.** `config/runtime-refactor-contract.json` `phaseStatus` is the only per-phase
  status; do not restate it in prose.
- **Diagnostics fail closed.** Every production-affecting environment key is registered in
  `config/runtime-debug-knobs.json` and needs the internal-diagnostics build plus `QWENVOICE_DEBUG`.
  Under Guideline 2.5.19 (`RF-73`), dormant iOS device/perf runners and diagnostics/bench harness
  symbols (`IOSInterruptionRecorder`, `IOSDeviceDiagnosticsRunner`, `IOSDeviceDiagnosticsRecorder`,
  `IOSPullableDiagnosticsMirror` body, `IOSStartupReliabilityRunner`, `IOSStartupReliabilityPlan`,
  codec-replay hooks, `StartupReliabilityDiagnosticEvidence` persistence, `debug_force_critical_once`,
  `BenchRunContext`/`BenchSeedPolicy`) compile out of shipping iOS unless `QVOICE_DEVICE_DIAGNOSTICS`
  is defined, and shipping iOS builds compile out all `QVOICE_*` and `QWENVOICE_*` environment-variable
  reads/literals across `RuntimeDebugGate`, `TelemetryGate`, `Sources/iOS*`, `Sources/QwenVoiceCore`,
  and `Packages/VocelloQwen3Core` (`PROHIBITED_RELEASE_STRING_PATTERNS` in
  `scripts/verify_ios_release_artifacts.py` enforces all of them).
  Every `@unchecked Sendable` and `nonisolated(unsafe)` is justified in
  `config/concurrency-safety.json`; `scripts/runtime_security_contract.py` checks both.
- **Catalog activation fails closed.** The generated schema-v2 catalog is complete for the three
  artifacts both platforms ship (RF-59: one hybrid model per mode, each the `speed` variant); hosts
  use exact delivery plans; shared components are reused only after exact
  store verification and installed as hard links, never symlinks. No live repository enumeration,
  inferred digests or partial catalogs. Model eligibility changes update `scripts/check_ios_catalog.sh`.
- **RTF is the standard real-time factor.** `derivedMetrics.realTimeFactor` = request wall seconds
  (prepare entry to the final WAV write, minus model load and prewarm, on the monotonic stage recorder)
  ÷ audio seconds, lower is faster; `audioSecondsPerWallSecond` is the decode-loop speedup and is never
  called RTF. Wall time for any throughput figure comes from `ContinuousClock`, never `Date()`.
- **Telemetry semantics are typed.** Since telemetry schema v8 (records stay v8; the streaming v9
  projection is a digest-bound sidecar), frontend latency stops at playback scheduling; one process
  has one memory series (the app layer is required for frontend timings; the app and engine samplers
  of the hosting process merge by absolute uptime, never a sum, and a per-process maximum is not a
  system peak); a macOS UI benchmark is authoritative only when the app and engine layers are
  complete (the merged record names its required layers). Publication rules:
  `docs/reference/tooling-and-evidence.md`, Memory-qualified publication.

## macOS app (`Sources/QwenVoiceApp.swift`, `Sources/Views`, `ViewModels`, `Services`)

- **The engine runs in-process on the shared store.** `MacEngineBootstrap` builds `MLXTTSEngine` through
  `NativeRuntimeFactory` (bundled contract → macOS-expanded registry, floor-tier prewarm policy) and wraps
  it in the iOS `TTSEngineStore` (compiled by path from `Sources/iOS`, behavior frozen except the
  shared consent admission, the PA-31 snapshot bridge and its typed admission refusals, A9-01, and
  F-01's discard of a closed review surface's candidate). No XPC service or wire protocol; a separate
  engine process must not be reintroduced. Views inject the store as `@EnvironmentObject`; the root
  shell subscribes to `snapshotChanges` with `onReceive` and never reads the store in `body`
  (W1-D/W2-A).
- **Memory relief is in-process.** The engine's own kernel-pressure responder trims caches and never
  unloads the weights; the store's `MacMemoryBudgetPolicy` gates admission on footprint and Metal working
  set and fully unloads at its critical band, which also clears the Qwen3 runtime caches; idle unload
  keeps those caches and follows
  `NativeMemoryPolicyResolver`; `MacWarmupAdmissionPolicy` defers proactive warms. Every tier, the
  high-memory Mac included, idle-unloads and answers pressure; warms follow Studio intent, never
  browsing, and a cancelled warm or prime re-arms idle unload (AUD-10). No hard
  `Memory.memoryLimit` on macOS.
- **Liquid Glass is gated.** Every glass surface renders through `GatedGlass` (`Views/Theme/MacGlass.swift`;
  `macGatedGlass` / `macSubtleGlassSurface` wrap the shared `VocelloGlassSurface` body): the
  `generationPerformanceGate` value, Reduce Transparency and the solid fallback live in one place.
- **Accessibility.** Reduce Motion and Reduce Transparency route through `appAnimation` /
  `AppLaunchConfiguration.performAnimated`; no color-only signal; `accessibilityIdentifier`s such as
  `voicesRow_*`, `textInput_*`, `studioChip_*` survive refactors; test-only code lives in the UI test
  target.
- **iOS is the UI reference.** The approved reset (`docs/reference/macos-ios-ui-reset-2026-09.md`)
  converted every Mac screen to the shared composition on September 19 and 20. Four sidebar
  destinations adapt the phone's tabs; Studio modes use the shared capsule selector.
  `VocelloStudioLayout` owns composer/setup/dock ordering on both platforms. Preserve the flexible
  borderless script and shared tinted pills; platform wrappers own editors, safe areas, keyboard
  commands and file actions. Do not reimpose superseded Mac pixel prescriptions. All three Studio
  modes use the inline player; the sidebar carries playback on other destinations, with a
  detail-footer fallback when the sidebar is hidden. Never operate unrelated audio from a stale
  result card. Keep iOS behavior and identifiers stable, and update actual Mac test navigation when
  controls move.
- **Studio generation runs on the shared pipeline.** `StudioGenerationCoordinator` (owned by `MacAppModel`)
  holds the attempt-scoped terminal state, `IOSSingleTakeGenerationExecutor` runs the take through
  `MacStudioSingleTakeGenerationHooks` (timeline, playback handoff, History, telemetry merge) and
  `MacStudioGenerationActions` starts each take from the view's immutable plan and cancels through the
  engine barrier (both on `MacStudioSingleTakeRunner`); no view starts or holds a generation task.
  Line batch loops the same executor through `MacLineBatchRunner`; long-form runs the iOS
  `IOSLongFormCoordinator` with `MacStudioLongFormPlatformHooks`; both are owned by `MacAppModel` and
  the batch sheet (`MacBatchGenerationSheet`) only projects their state.
- **Requests are built by `MacStudioGenerationRequestFactory`** so language, identity, seed and
  prompt are testable before the engine call (every take samples as Expressive, RF-58). Reference
  language is conditioning metadata only: Clone Auto follows the target script, an explicit Studio
  language wins.
- **Saved-voice review is shared and typed** (`ReferenceTranscriptionReviewState`); Save stays blocked
  while recognition is unresolved; user edits win; persisted metadata comes only from
  `VoiceClipTranscriber.preparedVoiceEnrollmentMetadata(...)`.
- **Entitlements.** App sandbox stays off (`com.apple.security.app-sandbox = false`) with zero
  hardened-runtime CS exceptions (`BKL-92`); the app is the only entitled Mach-O;
  `config/macos-entitlement-policy.json` changes need a security review.

## iOS app (`Sources/iOS`, `Sources/iOSSupport`, `Tests/VocelloiOSLogicTests`)

- **On-device only.** The engine runs in-process on Metal; XCUITest drives the paired iPhone; the
  generic device-SDK compile is the only phone-free lane and `scripts/lib/ios_platform_preflight.py check`
  verifies the toolchain without a Simulator. The duplicate policy-test bundle is compile-only.
- **Typed cancellation barrier and attempt-scoped Studio terminal state.** Every start returns one
  attempt token; stale callbacks, overlapping starts and duplicate cancellations are rejected; a
  cancelled take never lands in History.
- **One short-form executor** (`IOSSingleTakeGenerationExecutor`) owns timeline, engine, cleanup,
  playback, persistence and export; long-form projects run sequential streaming takes through
  `IOSLongFormProjectRunner`, whose platform side effects (waveform seed, diagnostics mirror,
  export, haptics, presentation copy) go through `IOSLongFormPlatformHooks`
  (`IOSStudioLongFormPlatformHooks` on iOS; macOS compiles the file by path with its own adapter);
  the player and the shared timeline, History and output location go through
  `IOSLongFormAudioPlayback` and `IOSLongFormProjectServices` (`IOSLongFormProductionServices` in both
  apps). No line batch on iOS.
- **Resources are `sources:` entries with `buildPhase: resources`** in `project.yml` (XcodeGen 2.45+
  otherwise drops iOS resources); never a `resources:` key.
- **UI conventions.** `IOSScrollView` for vertical scroll surfaces; mode color pairs with icon, label or
  position; all glass routes through `IOSGatedGlassModifier` (system glass button styles through
  `IOSGlassGate`); Reduce Motion / Reduce Transparency honored; identifiers stable and governed with
  `config/ios-control-audit.json`; no hidden test UI.
- **Hardware and memory.** `IOSDeviceSupport.isSupportedHardware` / `IOSDeviceEligibilityPolicy`
  (iPhone 15 Pro and later, plus 13 eligible 8 GB+ M-series and A17 Pro iPads admitted in portrait
  compatibility mode under `TARGETED_DEVICE_FAMILY: "1"`) aligns with
  `scripts/ios_device_eligibility.py`; the `increased-memory-limit` entitlement stays; clone load profile
  follows the entitled limit. Publishable device evidence is memory-qualified
  (`docs/reference/tooling-and-evidence.md`, Memory-qualified publication).
- **Localization grows through typed catalog entries.** Dynamic copy belongs in `VocelloPresentationText`
  and `Localizable.xcstrings` with plural rules; formatted copy goes through `VocelloLocalization.format`
  or `IOSAppLanguage.format` so plural rules follow the interface language;
  `scripts/localization_contract.py` rejects new direct literals. Never mutate `AppleLanguages`.
- **Monetization & App Store hygiene.** Export eligibility uses output provenance, one StoreKit owner
  (`IOSStoreKitClient`), one export boundary (`IOSExportGate`); generation, listening and internal
  History stay free in every mode. Never bundle `.storekit` fixtures or mock unlocks in shipping
  targets, keep `UIFileSharingEnabled` absent and `LSSupportsGameMode` off, and keep downloaded model
  weights and caches excluded from iCloud Backup (Guideline 2.23).
- **Device campaigns are source-bound.** Pause only between completed scenarios; never merge a prior
  failure with a later pass or resume across a source, build, device or plan identity change.

## Build hygiene

- **Warnings are errors** for every owned target except `VocelloiOSPurchaseUITests`
  (`SWIFT_TREAT_WARNINGS_AS_ERRORS` in `project.yml`; `VocelloiOSUITests` and
  `VocelloiOSCandidateUITests` enforce warnings as errors since Wave 1, while
  `VocelloiOSPurchaseUITests` keeps warnings visible because Apple's `StoreKitTest` Clang module
  header deprecates `SKPaymentTransactionState`). Both owned packages (`Packages/VocelloMetal4Core`
  and `Packages/VocelloQwen3Core`) enforce warnings as errors across all of their targets. Fix the
  warning; don't silence it with a pragma.
- **Strict memory safety is on** (`SWIFT_STRICT_MEMORY_SAFETY`):
  - Mark every unsafe construct with `unsafe`.
  - A `@preconcurrency import` needs `@unsafe` as well.
  - `Sources/QwenVoiceCore/ToolchainNeutralUnsafeAccess.swift` (`withBufferPointer`,
    `withMutableBufferPointer`, `withValueBytes(of:)`, `withValuePointer(to:)`,
    `withMutableValuePointer(to:)`) is a historical compatibility helper added when CI pinned Swift
    6.3 (Xcode 26.6) while local Macs ran Swift 6.4 (Xcode 27), whose `@safe` annotations on those
    five standard-library methods disagreed. Since `DW-04` (2026-11-20), CI pins `Xcode 27.2` /
    `Swift 6.4.2` (`config/toolchain.json`), matching the local toolchain, though existing callers
    still use the forwards safely.
- **MemberImportVisibility is on:** import every module whose members a file uses; a transitive import
  no longer makes them visible.
- **Flaky tests are quarantined, not deleted or retried:** list the test in
  `config/test-quarantine.json` and call `try TestQuarantine.skipIfListed(self)` (policy:
  `docs/reference/development-workflow.md`, Lint and warnings).
- **SwiftLint is a CI gate against a baseline** that only shrinks; `scripts/dev.sh lint` runs the same
  `.swiftlint.yml` rules on changed files, and formatting stays Xcode's (detail:
  `docs/reference/development-workflow.md`, Lint and warnings).

## Common mistakes

- Editing `project.pbxproj`; adding a generic `#if DEBUG` fork; touching the Simulator.
- Blocking the main thread during model load; observing the whole engine store in the root shell's body.
- Using the saved-reference language as Clone output language; assembling requests in a view.
- Treating `.cancelled` as failure or releasing ownership before the terminal barrier.
- Writing new `nonisolated async` work that must not run on the caller's actor without `@concurrent`.
  NonisolatedNonsendingByDefault is on: such a function, closure or function type now runs on its
  caller's actor, so heavy work called from the main actor stalls the UI (the macOS stall gate
  catches it late). Write `@concurrent` closures with an explicit `async`
  (`{ @concurrent () async -> T in`).
- Conforming a `@MainActor` type to an Objective-C delegate a framework calls off the main actor
  (`AVAudioRecorderDelegate`, `CXCallObserverDelegate` and the like) without writing
  `nonisolated` on the conformance. With InferIsolatedConformances on, the conformance is inferred
  main-actor-isolated, so main-actor witnesses compile and then trap when the framework calls them.
  Mark the conformance and its witnesses `nonisolated` and hop to the main actor inside.
- Using raw `ScrollView` on iOS; making color the only indicator; reintroducing a separate engine process.
- Adding, moving or deleting a file under a globbed `Sources/`, `Tests/` or resource path without
  `./scripts/regenerate_project.sh --fast` and the regenerated `project.pbxproj` in the same commit
  (the generation signature: `docs/reference/development-workflow.md`, Cache and generation policy).
- Relying on a class-level `@MainActor` to isolate XCTest `setUp`/`tearDown`; even after `DW-04`
  moved CI to Xcode 27.2, hop explicitly with `await MainActor.run` for cross-toolchain safety. A
  failed CI run names its failing tests or compile errors
  in the job summary (`scripts/ci/summarize_test_failures.py`); the full logs are in the run's
  `macos-deterministic-test-artifacts` artifact.
- Assuming a newer local Xcode matches CI when `config/toolchain.json` pins an older one: `DW-04`
  (2026-11-20) cut CI over to `Xcode 27.2` / `Swift 6.4.2`, matching the local development Mac, so
  the earlier Xcode 26.6 quirks (`withUnsafeContinuation` over `Never`, throwing `Task { … }`
  region-isolation rejections, and the five `@safe` annotation disagreements in Build hygiene above)
  no longer block CI; whenever local Xcode moves ahead of `config/toolchain.json` again, verify
  against the pinned CI compiler before assuming a local build will pass.
- AppKit/SwiftUI traps: an `NSScrollView` representable without `sizeThatFits` (it must answer an
  infinite proposal); two same-named files in one target (they collide on `.stringsdata`, which is why
  the macOS `AppPaths.swift`/`AppDefaults` cannot join `VocelloCoreTests`, which compiles the iOS copy);
  capturing a non-Sendable closure across a `Task { @MainActor }` hop (precompute it first); forgetting
  that a parent's `accessibilityIdentifier` reaches every descendant outside an
  `.accessibilityElement(children: .contain)` container.
- In UI tests: probing an optional element with `VocelloUIWait.exists` or `condition` (they record
  `XCTFail` on timeout; use `VocelloUIWait.settles`, which answers without failing and polls eagerly,
  never a bare `XCTNSPredicateExpectation`, which polls once a second); matching visible labels
  instead of identifiers (find Saved Voices rows by `identifier BEGINSWITH "voicesRow_"`); killing a
  UI lane mid-build;
  replacing existing text in an iOS `UITextView` with `VocelloUITextEntry.replace` and trusting it
  (the tap can leave the caret at the start, where its backspaces delete nothing: select the text
  first and assert the resulting value, as the purchase lane's brief restore does; BKL-16);
  querying a tab while a bottom panel or keyboard covers the dock (the hittability query can end the
  runner before cleanup; close the panel first).
- Testing pure order or state logic owned by an app-only `@MainActor` iOS type in place: extract it
  into a value type under `Sources/iOSSupport/Services`, adding it to `VocelloSharedPolicies`
  (for pure platform-neutral policies shared across both apps, desktop core and tests),
  `VocelloiOSPolicies` (for pure iOS-only policies linked strictly by `VocelloiOS`,
  `VocelloCoreTests` and `VocelloiOSLogicTests` with zero link on macOS/CLI), or dual-listing the
  file under both `VocelloCoreTests` and `VocelloiOSLogicTests` in `project.yml`, and add it to the
  matching `promotionRouting` class in `config/quality-promotion-contract.json`. The orchestrators
  themselves are the exception: the engine
  store, the Studio coordinator, the History `DatabaseService`, the export gate's decision logic, the
  iPhone model inventory and the long-form coordinator and runner are compiled by path into
  `VocelloCoreTests` only and driven there over fakes; extend those suites instead of extracting their
  state again.
