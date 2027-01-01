---
status: active
owner: backend-and-platform
summary: Native engineering rules for the Metal 4 runtime, macOS, iOS, Swift isolation and the separate synthetic and product test lanes.
reviewed: 2026-12-23
sourceOfTruth:
  - project.yml
  - Packages/VocelloMetal4Core/Package.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactSynthesizer.swift
  - Packages/VocelloQwen3Core/Package.swift
  - Sources/QwenVoiceCore/NativeRuntimeFactory.swift
  - Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/Services/MacEngineBootstrap.swift
  - Sources/iOS/IOSAppBootstrap.swift
  - Sources/iOS/TTSEngineStore.swift
  - Sources/SharedSupport/Services/GenerationPersistence.swift
  - config/concurrency-safety.json
  - config/swift-dependency-update-policy.json
  - scripts/replay_build.py
---
# Native rule — engine, macOS app, iOS app

References, read only what the change needs: `docs/reference/performance-guide.md`,
`docs/reference/macos-app-guide.md`, `docs/reference/ios-app-guide.md`,
`docs/reference/localization.md`, `docs/reference/qc.md` (audio QC), `docs/ARCHITECTURE.md`
(`docs/reference/mlx-guide.md` describes the 3.x engine. For parity the pinned MLX source is the specification).
Verification uses `scripts/dev.sh test --all` (Mac unit and Qwen3 facade tests),
`scripts/dev.sh test --metal` (synthetic Metal 4 XCTest) and `scripts/dev.sh ios`
(generic device-SDK compile). Push CI, and `dev.sh check` when UI-test sources or `project.yml`
change, compile the XCUITest bundles but never run them (routing:
`docs/reference/development-workflow.md`, Daily loop). Use the smallest relevant
physical-device or macOS XCUITest lane at a coherent checkpoint.

For private arithmetic experiments, start with the saved vectors and
[replay build procedure](development-workflow.md#private-replay-builds).
Reuse one slot per engine. Preserve new inputs and outputs in the study before reusing
the slot. Keep MLX out of the product and use signed 3.2.1 for independent comparisons.

## Exact 3.2.1 path (`Exact*.swift`, `ExactKernels/`)

- `ExactKernels/Upstream` is MLX's source and is never edited. `scripts/vendor_mlx_kernels.py --check`
  proves it. Add an entry point to `Base` or `Accelerator` instead.
- Keep the build settings: safe math with fast FP32 functions, Metal 4.0, 26.0 for `Base` and 26.2 for
  `Accelerator`. They decide the bits.
- A joined kernel keeps every rounding of the separate MLX operations, in BF16 and in FP32, and the order
  of their additions. Never join MLX's norms, rotary step or vector attention. Pass a row count through
  `ExactKernelRules` instead of choosing a kernel in the caller.
- MLX compiled those kernels with fast math, where each GPU's compiler picks the order of a sum. The engine has them in strict
  math with the order of the M6 written out. Use no fast math for a kernel in `Base` that calculates, divide with `exact_quotient`, and compare a change
  with MLX's own file in FP32 (`testStrictKernelsGiveTheDigitsOfFastMath`).
- The samples must not depend on the device. `ExactKernelRules` holds the choices of the reference for all of them. Take no
  kernel, group size or decoding step from the GPU, the system or the memory, because the size of a group can decide the
  order of a sum.
- A product that 3.2.1 made on the neural accelerators needs two kernels with the same bits: MLX's own, and an ordinary one
  that adds by the rule in `ExactAddition.h`. Compare the two in a test.
- The last bits of `exp`, `exp2`, `log`, `sin`, `cos`, `tanh` and `pow` depend on the GPU. A kernel in `ExactKernels/Base` that
  calls one includes `ExactMaths.h` after `utils.h` and before MLX's other files. Add its name to
  `testKernelsRunThePortableMathsFunctions`.
- This Mac's compiler accepts code that the compilers for older GPUs refuse. `testCompilersOfOlderGPUsAcceptEveryKernel`
  compiles `Base` for M1 to M4 and for iPhones before the A19. Keep it passing. State in `ExactKernelLibrary.pipeline` how many threads a group needs if
  that is more than 256, because an M1 or M2 can allow fewer by itself.
- GPUs differ below 2^-126. An M6 keeps such FP32 numbers, and an A19 Pro takes them for zero. The number matters when a sum
  lies exactly between two results, which is common for an FP16 weight times an FP32 value. A kernel that can meet both holds
  its numbers raised, and rounds what stands for less than 2^-126 to whole units of 2^-149 as the M6 does. See
  `vocello_exact_recur`. This Mac cannot show the fault, so compare the kernel with the CPU, as
  `testRecurrenceKeepsNumbersThatSomeGPUsDrop` does, and repeat the takes on the iPhone.
- Keep one submission well below a second, also without the accelerators. The system stops GPU work that runs too long, and an
  older GPU is slower than the one of this Mac.
- Refuse an input that 3.2.1 handled in a way the port does not reproduce. Never approximate it.
- Replace a buffer in a residency set that stays attached, and commit the set. A set that is detached while
  GPU work runs keeps its buffers until that work ends.
- Keep state of many megabytes in Metal buffers, not in Swift arrays. macOS can keep large freed arrays for more
  than a minute, and they still count for the process. Mark state that can be made again as volatile, and check
  for `.empty` before you read it.
- Synthetic tests check the arithmetic against independent CPU values and pin digests that every GPU must give, with its
  accelerators and without them. The evidence against 3.2.1 comes from private replays, so repeat the replay after a change.
- Both apps and the CLI speak through `ExactSynthesizer` and `ExactAudioSeal`. For the Mac hosts the maintainer
  accepted the exact match in place of the RF-57 screen, and asked to switch the iPhone app once it had matched
  too. Any other change of samples still needs that screen.
- After a change to an `Exact*` file repeat the private replay, then run `compare-release` on the commit.

## Engine and runtime (`Packages/VocelloMetal4Core`, `Packages/VocelloQwen3Core`, `Sources/QwenVoiceCore`)

- **Metal 4 (`VocelloMetal4Core`) is the only backend.** No MLX (`R400-07`), Core ML, or other third-party
  ML runtime. All `.metal` kernels compile ahead of time, with zero runtime shader source compilation in
  shipping builds. Every product has `VocelloMetal4Shaders.bundle`, and `VocelloExactShaders.bundle` and
  `VocelloExactAcceleratorShaders.bundle` with MLX's ported kernels, so MLX's licence notice is in the
  attributions. Exact SwiftPM pins in `project.yml`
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
  pending send. `Metal4PreviewDelivery` allows four chunks including the send in flight.
  Only the dedicated Metal dispatch producer may wait synchronously. Keep cancellation
  independent of that queue, including during pressure response and shutdown.
- **Cancellation ownership.** `MLXTTSEngine` conforms to `ActiveGenerationCancellable` on every
  platform. `ActiveGenerationCoordinator` owns one active generation, records the typed reason (`user`,
  `memoryPressure`, `superseded`, `shutdown`) and awaits task termination before trim, unload or release.
  Typed cancellation emits `.cancelled`, never `.failed`, and cannot publish a late result; a completed
  output keeps its History ownership without stale player takeover.
- **Per-tier memory & zero-copy weights.** `MappedSafetensors` maps model weights read-only with
  `MAP_SHARED` + `makeBuffer(bytesNoCopy:)` + `MTLResidencySet` so weights stay outside dirty
  `phys_footprint`. `NativeMemoryPolicyResolver` sets clone-slot, idle-unload, and KV policy per device
  class (`VocelloQwen3MemoryConfiguration`).
- **Sampling is request-local.** Every request gets an effective seed. The exact path splits one Threefry
  key for each request, as 3.2.1 did. Never introduce process-global RNG state.
- **Production ownership.** `NativeRuntimeFactory.make` installs `Metal4MemoryAllocatorBackend`.
  The product initializer of `MLXTTSEngine` enables `Metal4SpeechEngineActor`, which owns the
  runtime, loaded synthesizer, bounded clone-prompt LRU and standalone marker. Its `engineName`,
  `metal4-exact`, is in telemetry and receipts. Those of the first Metal 4 path say `metal4-native`. Route
  synthesis through `Metal4GenerationBridge`. The compatibility facade retains lifecycle contracts and
  tests. Its reservation, duplicate-abort and epoch-bound handle rules still apply there.
  Never treat the injected non-Metal test path as a second shipping engine.
- **Pressure and idle.** `MLXTTSEngine` controls admission and quiescence. The Metal 4 soft
  trim clears the Clone prompts and the decoder states of recent voices. The engine keeps those
  states in volatile memory that the system can take back by itself. A hard trim asks the actor to hibernate,
  drain outstanding submissions, release residency and keep metadata when safe. A poisoned
  runtime retires. Full unload drops the synthesizer and load key and advances the host unload
  epoch. Ordinary Mac idle expiry unloads to release the host lease. The iOS phone tier can
  hibernate at idle. `Metal4MemoryAllocatorBackend.clearCache()` is a no-op. Its reported
  cache limit is a policy value, and its allocator cache byte count stays zero.
- **Decoder continuity.** The number of frames in a decoding step is part of the result, so on every
  device the engine takes only the steps of 3.2.1 and refuses any other. No product makes a derived decoder
  cache any more. See the [codec guide](mimi-codec-guide.md). Sample changes require preregistered RF-57
  evidence.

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
  it in the shared `TTSEngineStore` compiled by path from `Sources/iOS`. Keep the consent
  gate, PA-31 snapshot bridge, typed admission refusals and iOS foreground-exit holds.
  Preserve A9-01 and F-01's discard of a closed review surface's candidate. The Mac stays
  foreground-permitted. Keep all engine work in-process without an XPC service or wire protocol.
  Views inject the store as `@EnvironmentObject`. The root
  shell subscribes to `snapshotChanges` with `onReceive` and never reads the store in `body`
  (W1-D/W2-A).
- **Memory relief is in-process.** `MacMemoryBudgetPolicy` gates admission on footprint and Metal
  working set and can require a full unload. `NativeMemoryPolicyResolver` sets idle policies.
  `MacWarmupAdmissionPolicy` defers proactive warms. Keep pressure handling on every tier,
  including high-memory Macs. Warm from Studio intent and re-arm idle unload after cancellation.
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
- **Line batches run sequentially.** `NativeInferenceBackend.resolvedParallelBatchSize`
  returns one on all tiers. `MacLineBatchRunner` sends each selected line through
  `IOSSingleTakeGenerationExecutor`. Wider test backends exercise the retained
  parallel API. Keep production streaming independent of line position. Each line keeps its
  own output path, generation ID, Fast QC, History and telemetry. The runner checks
  cancellation and the active attempt before accepting each result. Saved lines
  survive a sibling failure. Retry preserves their positions and selects unfinished
  work. Cover cancellation and partial recovery when changing acceptance.
- **Batch ownership.** `MacAppModel` owns the line runner and the long-form
  `IOSLongFormCoordinator` with `MacStudioLongFormPlatformHooks`.
  `MacBatchGenerationSheet` displays their state.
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
  playback, persistence and export. `IOSLongFormProjectRunner` requests a streaming take
  for each pending segment in order on iOS and all Macs.
  Its platform side effects (waveform seed, diagnostics mirror,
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
  and `Packages/VocelloQwen3Core`) enforce warnings as errors across all of their targets, with one
  exception for the CodeQL scan below. Fix the warning; don't silence it with a pragma.
- **Strict memory safety is on** (`SWIFT_STRICT_MEMORY_SAFETY`):
  - Mark every unsafe construct with `unsafe`.
  - A `@preconcurrency import` needs `@unsafe` as well.
  - `Sources/QwenVoiceCore/ToolchainNeutralUnsafeAccess.swift` (`withBufferPointer`,
    `withMutableBufferPointer`, `withValueBytes(of:)`, `withValuePointer(to:)`,
    `withMutableValuePointer(to:)`) covers five standard library methods that Swift 6.4 annotates
    `@safe` and Swift 6.3 does not. Builds, tests and releases use Swift 6.4 since `DW-04`
    (2026-11-20), but the CodeQL scan still compiles the macOS app and its packages with Xcode 26.6
    and Swift 6.3.3, and `release.yml` needs that scan. Use the forwards in app code.
  - `Packages/VocelloMetal4Core` calls the standard methods directly. Under Swift 6.3 its
    `Package.swift` keeps the `StrictMemorySafety` diagnostics as warnings, and all others stay errors.
  - Put a name that the older SDK lacks behind `#if compiler(>=6.4)`, with an `#else` for the scan. A
    local build does not compile the `#else`. Only a run of `security.yml` does.
  - Swift 6.3 gives up on some expressions that 6.4 solves at once ("unable to type-check this expression in
    reasonable time"). `swiftc -typecheck` with `-Xfrontend -solver-disable-prune-disjunctions` shows them here.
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
  (2026-11-20) moved CI to `Xcode 27.2` / `Swift 6.4.2`, and CI pins `Xcode 27.3` / `Swift 6.4.4`
  since 2027-01-01, each time to match the development Mac. So the earlier Xcode 26.6 quirks
  (`withUnsafeContinuation` over `Never`, throwing `Task { … }` region-isolation rejections, and the
  five `@safe` annotation disagreements in Build hygiene above) no longer block CI. They still apply to the CodeQL scan. When local Xcode differs from `config/toolchain.json`, verify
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
