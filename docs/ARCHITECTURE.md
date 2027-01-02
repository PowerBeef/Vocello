---
status: active
owner: backend-and-platform
reviewed: 2026-12-23
summary: System architecture — pure Swift 6 + Metal 4 engine core, the in-process request lifecycle on macOS and iOS, model management, telemetry layers, and the engine invariants each surface must preserve.
sourceOfTruth:
  - project.yml
  - config/build-output-policy.json
  - scripts/replay_build.py
  - scripts/project_storage.py
  - config/runtime-refactor-contract.json
  - Sources/Resources/qwenvoice_contract.json
  - Packages/VocelloMetal4Core/Package.swift
  - Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift
  - Sources/QwenVoiceCore/LongFormAssembly.swift
  - Sources/QwenVoiceCore/Metal4TokenizerSupport.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/AudioPublicationMarking.swift
  - Sources/QwenVoiceCore/WAVProvenanceChunk.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4AudioSealGenerator.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactSynthesizer.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactAudioSeal.swift
  - Sources/QwenVoiceCore/NativeCloneSupport.swift
  - Packages/VocelloQwen3Core/Sources/VocelloQwen3Core/Engine.swift
---
# Vocello (QwenVoice) — Architecture Reference

> **Living document.** This is the code-verified architecture reference for how Vocello fits
> together: modules, runtime architecture, the request/generation
> lifecycle, persistence, model management, and telemetry. When this doc disagrees
> with the code, **the code wins** — fix this doc.
>
> This describes `main`. Device results, performance measurements and outstanding release gates
> live in the [development checkpoint](development-progress.md) and [roadmap](ROADMAP.md).
> For startup, commands and the Claude Code harness see the
> [development workflow](reference/development-workflow.md#claude-code-setup-and-tool-routing).

## TL;DR

**Vocello** (repo *Vocello*, formerly *QwenVoice*; macOS app module `QwenVoice`, iOS app module
`QVoiceiOS`) is a local-first, private text-to-speech app for Apple Silicon. It
synthesizes speech **on-device** with **Qwen3-TTS** models accelerated directly on
**Metal 4** (`Packages/VocelloMetal4Core` + ahead-of-time compiled
`VocelloMetal4Shaders.bundle/default.metallib`) — pure Swift 6 packages, no MLX/C++ runtime, no
Python runtime, no bundled weights, no cloud generation. Models download on demand from Hugging Face
after install (`PowerBeef02/*-hybrid-attn`, shared unchanged across `3.1`, `3.2.x`, and `4.0`).
Both apps and the CLI run the [exact 3.2.1 path](#exact-321-path), whose kernels come in two more
bundles.

One engine core (`QwenVoiceCore` / `MLXTTSEngine` driving `Metal4GenerationBridge` and
`Metal4SpeechEngineActor`) is hosted three ways:

| Host | Process model | Wired by | Used by |
| --- | --- | --- | --- |
| **macOS app** | Engine runs **in-process** (`MLXTTSEngine` → `Metal4SpeechEngineActor` via `NativeRuntimeFactory`) | `MacEngineBootstrap` + the shared `Sources/iOS/TTSEngineStore.swift` | `Vocello.app` |
| **iOS app** | Engine runs **in-process** (`MLXTTSEngine` → `Metal4SpeechEngineActor` via `NativeRuntimeFactory`) | `Sources/iOS/TTSEngineStore.swift` | `VocelloiOS` |
| **CLI** | Engine runs **in-process** | `VocelloCLI` (`CLIRuntime`) | `vocello` binary |

Platforms: macOS 26+, iOS 26+, Apple Silicon (`arm64`), Swift 6; CI pins Xcode 27.3 / Swift 6.4.4
on GitHub's GA `xcode-27` runner (the versions of the local development Mac, since 2027-01-01). Minimum
hardware support is an Apple Silicon Mac with 8 GB, an iPhone 15 Pro or newer, or an eligible
8 GB+ M-series / A17 Pro iPad in portrait compatibility mode (`IOSDeviceEligibilityPolicy`); canonical benchmark
hardware is separately defined as Mac mini M6 16 GB (since 2026-09-22; the retired Mac mini M2
8 GB records stay history) and iPhone 17 Pro.
Release identities live in [`project.yml`](../project.yml) (`MARKETING_VERSION`,
`CURRENT_PROJECT_VERSION`); public facts live in `config/public-product-facts.json`: the current
public release is **Vocello 3.2.1** across macOS (build `35`, Mac app plus signed `vocello` CLI
package) and the iOS App Store (build `36`, `v3.2.1-ios.3`, live across `174` territories including
all 27 EU member states). On `main`, **Vocello 4.0.0** (build `37`, unpublished, planned for the Mac and the CLI first) replaces MLX with `VocelloMetal4Core`.

> For repo conventions,
> build commands, engine invariants, and release process, read [`CLAUDE.md`](../CLAUDE.md).
> This document provides the deeper architecture narrative.

---

## 1. Module & target dependency graph

The Xcode project is generated from [`project.yml`](../project.yml) (XcodeGen
2.46.0). There are 18 targets split into **frameworks/bundles** and **apps/CLI/tests**; since
2026-09-15 no target is macOS-only except the app, the CLI, the CLI's `VocelloCLICore` framework
(2026-10-19), the CLI's share of the app, `VocelloDesktopCore` (2026-10-21), and their test bundles.
Since 2026-11-21 (`deca64ee`), `VocelloiOSPolicies` isolates pure iOS-only policies into a static
framework linked only by `VocelloiOS`, `VocelloCoreTests` and `VocelloiOSLogicTests`; since
2026-12-10 (`R400-06`/`R400-07`), `VocelloMetal4Shaders` compiles all Metal 4 `.metal` kernels ahead
of time into `VocelloMetal4Shaders.bundle/default.metallib` for macOS, iOS, CLI, and tests. Since
2026-12-28 (`R400-10`) the macOS app, the CLI and `VocelloCoreTests` also carry
`VocelloExactShaders` and `VocelloExactAcceleratorShaders`, and since 2026-12-30 the iOS app does too.

```mermaid
graph TD
    classDef app fill:#eef,stroke:#66f,stroke-width:2px;
    classDef fw fill:#efe,stroke:#3a3;
    classDef macfw fill:#fee,stroke:#c33;
    classDef spm fill:#ffd,stroke:#aa0,stroke-dasharray:3 3;

    QwenVoice["QwenVoice<br/>(macOS app · Vocello.app)"]:::app
    VocelloiOS["VocelloiOS<br/>(iOS app)"]:::app
    VocelloCLI["VocelloCLI<br/>(vocello CLI)"]:::app

    QwenVoiceCore["QwenVoiceCore<br/>(engine core · iOS+macOS)"]:::fw
    QwenVoiceBackendCore["QwenVoiceBackendCore<br/>(provenance + policy vocabulary · iOS+macOS)"]:::fw
    VocelloMetal4Shaders["VocelloMetal4Shaders<br/>(AOT default.metallib bundle · iOS+macOS)"]:::fw
    VocelloExactShaders["VocelloExactShaders +<br/>VocelloExactAcceleratorShaders<br/>(3.2.1's kernels, AOT · iOS+macOS)"]:::fw
    VocelloSharedPolicies["VocelloSharedPolicies<br/>(runtime/Studio policies · iOS+macOS)"]:::fw
    VocelloiOSPolicies["VocelloiOSPolicies<br/>(pure iOS policies · iOS+macOS host tests)"]:::fw
    VocelloCLICore["VocelloCLICore<br/>(CLI runtime + parsing · macOS)"]:::macfw
    VocelloDesktopCore["VocelloDesktopCore<br/>(the app's store, History, settings · macOS)"]:::macfw
    VocelloCoreTests["VocelloCoreTests<br/>(macOS unit tests)"]:::app

    GRDB["GRDB.swift"]:::spm
    Metal4Core["VocelloMetal4Core<br/>(pure Swift 6 + Metal 4 engine) — owned"]:::spm
    Qwen3Contracts["VocelloQwen3Core<br/>(Qwen3 contracts + clone manifests) — owned"]:::spm
    SwiftTransformers["SwiftTransformers (Tokenizers)"]:::spm
    SwiftHuggingFace["SwiftHuggingFace"]:::spm

    QwenVoice --> QwenVoiceCore
    QwenVoice --> VocelloSharedPolicies
    QwenVoice --> VocelloMetal4Shaders
    QwenVoice --> VocelloExactShaders
    QwenVoice --> GRDB

    VocelloiOS --> QwenVoiceCore
    VocelloiOS --> VocelloSharedPolicies
    VocelloiOS --> VocelloiOSPolicies
    VocelloiOS --> VocelloMetal4Shaders
    VocelloiOS --> VocelloExactShaders
    VocelloiOS --> GRDB

    VocelloCLI --> VocelloCLICore
    VocelloCLI --> QwenVoiceCore
    VocelloCLI --> VocelloMetal4Shaders
    VocelloCLI --> VocelloExactShaders
    VocelloCLICore --> VocelloDesktopCore
    VocelloCLICore --> QwenVoiceCore
    VocelloDesktopCore --> QwenVoiceCore
    VocelloDesktopCore --> VocelloSharedPolicies
    VocelloDesktopCore --> GRDB

    VocelloCoreTests --> QwenVoiceCore
    VocelloCoreTests --> VocelloSharedPolicies
    VocelloCoreTests --> VocelloiOSPolicies
    VocelloCoreTests --> VocelloMetal4Shaders
    VocelloCoreTests --> VocelloExactShaders
    VocelloCoreTests -.->|"@testable import"| VocelloCLICore

    VocelloiOSPolicies --> QwenVoiceCore
    VocelloSharedPolicies --> QwenVoiceCore
    QwenVoiceCore --> QwenVoiceBackendCore

    QwenVoiceCore --> Metal4Core
    QwenVoiceCore --> Qwen3Contracts
    QwenVoiceCore --> SwiftTransformers
    Qwen3Contracts --> Metal4Core
    SwiftTransformers --> SwiftHuggingFace
```

(Only architectural edges are shown above, and of the test bundles only `VocelloCoreTests`, which
imports `VocelloCLICore` `@testable` instead of compiling the CLI's files by path; see `project.yml`
for the exact link graph.)

### Targets

| Target | Type | Platform | Module name | Bundle ID | Responsibility |
| --- | --- | --- | --- | --- | --- |
| `QwenVoice` | application | macOS | `QwenVoice` | `com.qwenvoice.app` | macOS SwiftUI app (`Vocello.app`); hosts the engine in-process on the shared store (compiles the iOS store by path). |
| `VocelloiOS` | application | iOS | `QVoiceiOS` | `com.patricedery.vocello` | iOS SwiftUI app; engine runs in-process. App Group `group.com.patricedery.vocello.shared`. |
| `VocelloCLI` | tool | macOS | `VocelloCLI` | `com.qwenvoice.cli` | Headless `vocello` binary; engine in-process. Its entry point, the bench commands and the small catalog commands (`speakers`, `deliveries`, `languages`) over `VocelloCLICore`. |
| `VocelloCLICore` | framework.static | macOS | `VocelloCLICore` | `com.qwenvoice.cli.core` | The CLI's runtime, argument parsing and routing, consent, process supervision, batch execution and the command handlers for `generate`, `modes`, `run`, `models`, `voices`, `history`, `batch` and `doctor`: linked into `vocello` and imported `@testable` by `VocelloCoreTests` instead of compiled there by path (workflow audit P2-3). |
| `VocelloDesktopCore` | framework.static | macOS | `VocelloDesktopCore` | `com.qwenvoice.desktop.core` | The Mac app logic the CLI shares (RF-26, RF-27): app files compiled by path (the engine store and Mac memory budget, History records and migrations, model-variant resolution) plus `Sources/DesktopShared` (also compiled by the app; it holds the engine-host lease the app and the CLI both write, and the one admission rule both apply). `DesktopEngineHost` hosts the engine as `MacEngineBootstrap` does and runs long-form projects through the apps' `IOSLongFormProjectRunner` (compiled by path) headless; read-only History, app settings (CFPreferences), model selection and inventory. |
| `QwenVoiceCore` | framework.static | iOS + macOS | `QwenVoiceCore` | `com.qwenvoice.core` | **Engine core**: `TTSEngine` protocol, `MLXTTSEngine` host coordinator, `Metal4GenerationBridge`, `Metal4SpeechEngineActor`, `Metal4TokenizerLoader`, generation semantics, memory policy, telemetry. |
| `QwenVoiceBackendCore` | framework.static | iOS + macOS | `QwenVoiceBackendCore` | `com.qwenvoice.backend-core` | Backend provenance, generation defaults and policy vocabulary, finish reason, and the minimal synthesis abstraction. Metal 4 loading, synthesis, and codecs live in `QwenVoiceCore` and `VocelloMetal4Core`. |
| `VocelloMetal4Shaders` | bundle | iOS + macOS | `VocelloMetal4Shaders` | `com.qwenvoice.metal4.shaders` | Ahead-of-time compiled Metal 4 shader library (`VocelloMetal4Shaders.bundle/default.metallib`) built from `Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/*.metal`; ships zero raw `.metal` source files in release bundles (Guideline 2.5.19). |
| `VocelloExactShaders` | bundle | iOS + macOS | `VocelloExactShaders` | `com.qwenvoice.exact-shaders` | MLX's own kernels for the [exact 3.2.1 path](#exact-321-path), and ordinary kernels that give the bits of the neural accelerators, compiled ahead of time from `ExactKernels/Base` for 26.0. In both apps, the CLI and `VocelloCoreTests`. |
| `VocelloExactAcceleratorShaders` | bundle | iOS + macOS | `VocelloExactAcceleratorShaders` | `com.qwenvoice.exact-accelerator-shaders` | The neural accelerator kernels of that path, from `ExactKernels/Accelerator`, built for 26.2. In the same products. The engine opens it only on a GPU and system where 3.2.1 used the accelerators, and uses it only if they add as those of the M6 do. |
| `VocelloSharedPolicies` | framework.static | iOS + macOS | `VocelloSharedPolicies` | `com.qwenvoice.shared-policies` | Pure platform-neutral runtime-release, generation-ownership, Studio attempt-authority, foreground-exit, retry-policy, handoff and notification types compiled once instead of 4-5x by path across `QwenVoice`, `VocelloiOS`, `VocelloDesktopCore`, `VocelloCoreTests` and `VocelloiOSLogicTests` (P2-3 / DW-03). |
| `VocelloiOSPolicies` | framework.static | iOS + macOS | `VocelloiOSPolicies` | `com.qwenvoice.ios-policies` | Thirteen pure iOS-only policy files (startup recovery/reliability, download admission/cancellation/progress mapping, storage protection, device eligibility, export access/purchase state, audio session, Studio draft persistence, leftover-audio analysis, attribution manifest) linked only by `VocelloiOS`, `VocelloCoreTests` and `VocelloiOSLogicTests` with zero link on `QwenVoice` or `VocelloCLI` (Wave 4 / DW-03). |
| `VocelloCoreTests` | bundle.unit-test | macOS | `VocelloCoreTests` | `com.qwenvoice.core.tests` | Core semantics, typed telemetry compatibility, atomic/readable output contracts, the host-runnable iOS policy assertions from `Tests/VocelloiOSLogicTests`, which this target also compiles, and the shared orchestrators compiled by path (engine store over a fake engine, Studio coordinator, History database service, export gate, iPhone model inventory, long-form coordinator and runner). |
| `VocelloiOSLogicTests` | bundle.unit-test | iOS | `VocelloiOSLogicTests` | `com.patricedery.vocello.logic-tests` | Duplicate standalone, app-host-free platform policy compile for catalog/ledger, memory, cancellation, storage gating, and privacy-safe diagnostics. Ordinary CI compiles this bundle for the physical-device SDK. Xcode 27 (`27.2`) does not support executing a tool-hosted app-free bundle on a physical-device destination, so this target is compile-only; its shared assertions execute in `VocelloCoreTests`. |
| `VocelloMacUITests` | bundle.ui-testing | macOS | `VocelloMacUITests` | `com.qwenvoice.app.uitests` | Explicit native-app smoke and benchmark XCUITest lanes. |
| `VocelloiOSUITests` | bundle.ui-testing | iOS | `VocelloiOSUITests` | `com.patricedery.vocello.uitests` | Explicit paired-physical-iPhone smoke, localization, perf and benchmark lanes plus the isolated opt-in model-delivery lifecycle proof (`queue`, `upgrade`, `acceptance`); never Simulator. |
| `VocelloiOSPurchaseUITests` | bundle.ui-testing | iOS | `VocelloiOSPurchaseUITests` | `com.patricedery.vocello.purchaseuitests` | Opt-in local StoreKit purchase XCUITest runner over `SKTestSession` (`VocelloExports.storekit`); the sole owned target with `SWIFT_TREAT_WARNINGS_AS_ERRORS: NO` due to `StoreKitTest` SDK header deprecations. |
| `VocelloiOSCandidateUITests` | bundle.ui-testing | iOS | `VocelloiOSCandidateUITests` | `com.patricedery.vocello.candidateuitests` | Standalone black-box runner; no target-app dependency, no diagnostics, and no replacement of the preinstalled distribution app. |

### Testing lanes (see [`docs/reference/testing-runbook.md`](reference/testing-runbook.md))

| Layer | macOS | iOS | Development publishing policy |
| --- | --- | --- | --- |
| **Deterministic verification** | Core + `VocelloMetal4CoreTests` + `Qwen3RuntimeTests` + the host-runnable iOS policy assertions + app build | Project-input checks + app and standalone logic-test bundle physical-device SDK compile | Required by push CI on `main` (the gate, `CI required`); locally only `scripts/hooks/commit_lint.sh` blocks a commit and `scripts/dev.sh check` is advisory |
| **Platform runtime gate** | `macos_test.sh gate` | `ios_device.sh gate` | Deterministic/device diagnostics; independent of XCUITest |
| **UI regression** | `ui_test.sh macos smoke\|benchmark` XCUITest | `ui_test.sh ios smoke\|benchmark` XCUITest on a paired physical iPhone | Explicit frontend QA only; never required for publishing or packaging |
| **Model-delivery lifecycle** | Isolated CLI install | `ui_test.sh ios model-download` on a paired physical iPhone | Opt-in diagnostic only; never part of smoke, benchmark, CI, or release |
| **Headless engine** | `vocello bench`, `lang-bench` | `bench`, `lang-bench` device diagnostics | Explicit performance/release QA |
| **UI evidence** | Named XCTest attachments from the native app | Named XCTest attachments from the physical iPhone | Independent explicit-acceptance artifacts |

Release packaging is deterministic and does not consume UI results. Frontend evidence remains
platform-specific and comes from the UI lanes run at coherent checkpoints, never from packaging.

The loop around this table is short. `scripts/dev.sh check` runs lint, contracts, the selected
tests and the native lanes the dirty tree touches, and is advisory. `check --dry-run --json`
provides the same routing without execution; `doctor` inventories prerequisites and `triage`
reads retained evidence. Claude Code runs the guards through
`.claude/settings.json` and `scripts/hooks/claude_hook.py`.
Commit scoped work on local `main` and push only on explicit request. Push CI on `main` is the gate —
`scripts/ci/classify_changes.py` routes each push into the `contracts`, `python`, `macos-tests`,
`macos-tsan`, `ios-compile`, `website` and `dependency-submission` jobs and `CI required` is the
single aggregate — and `scripts/dev.sh ci` reproduces that list serially. The timing lanes
(`scripts/macos_test.sh lang-bench|memory|profile|telemetry-overhead` and the optional `gate` bench,
`scripts/ios_device.sh bench|lang-bench|memory|gate` and the XCUITest benchmark and perf lanes)
refuse to start on a busy host through `require_quiet_host` (load within twice the cores, no kernel
memory pressure, no other holder of the host-wide native lock, no active delegated worker;
`QVOICE_ALLOW_BUSY_HOST=1` records the numbers and continues). For model, device or measured work, verify the live agent list,
`python3 scripts/active_workers.py status` and host availability first, including for QC takes.
The lead owns these runs. A public promotion is routed separately: `promotionRouting` in
`config/quality-promotion-contract.json` maps the paths changed since the previous release to the
capability lanes it must prove, and `python3 scripts/quality_promotion.py classify --base <tag>`
lists them.

Project regeneration and cache freshness share `scripts/project_generation.py`'s signature over
project specifications, generator inputs, and source/resource membership. Source additions,
deletions, and renames invalidate it; ordinary content edits retain incremental builds. Worker
measurement isolation uses live ownership records through `scripts/active_workers.py`, not Git
worktree lock state. Join or stop delegated work before measured lanes; when lifecycle tracking
is unavailable, use lead-only execution. See [`reference/development-workflow.md`](reference/development-workflow.md)
for the operational sequence and hook trust limitations.

**Eight shared schemes**: the six XcodeGen schemes, `QwenVoice` (macOS app + deterministic unit/integration tests), `VocelloiOS`
(iOS app), `VocelloMacUI` (explicit macOS XCUITest), `VocelloiOSUI` (explicit physical-device
iOS XCUITest), `VocelloiOSPurchaseUI` (local StoreKit purchase XCUITest), and `VocelloiOSCandidateUI` (standalone preinstalled-candidate runner), plus the separately rendered `VocelloCLI` and `VocelloiOSLogic` (standalone iOS
policy XCTest) schemes. XcodeGen cannot directly render those tool and app-host-free test
schemes (verified unchanged through 2.46.0), so checked-in templates bind to their generated target IDs. The UI schemes are isolated from ordinary test actions; ordinary CI executes the shared
policy assertions through `VocelloCoreTests`, compiles `VocelloiOSLogic` for the generic device SDK,
and never executes that standalone bundle; it compiles all four UI test bundles (`VocelloMacUI`, `VocelloiOSUI`, `VocelloiOSPurchaseUI`, `VocelloiOSCandidateUI`, build-for-testing) and never executes them either. A single shippable config,
**`Release`**, is the only config — there is no `Debug` config or generic `DEBUG` symbol.

### Key layering rule

`QwenVoiceBackendCore` ← `QwenVoiceCore` ← `{VocelloSharedPolicies ← {VocelloiOS, QwenVoice, VocelloDesktopCore ← VocelloCLICore ← CLI}, VocelloiOSPolicies ← VocelloiOS}`.
BackendCore is a narrow, dependency-light contract/provenance layer; `QwenVoiceCore` and the owned
Qwen3 runtime implement model loading, synthesis, streaming, and codecs; `VocelloSharedPolicies`
compiles pure multiplatform runtime, Studio, ownership and retry policies once for both apps,
desktop core and unit tests, while sibling `VocelloiOSPolicies` (depending directly on
`QwenVoiceCore`, not `VocelloSharedPolicies`) keeps pure iOS-only policies linked strictly
into `VocelloiOS`, `VocelloCoreTests` and `VocelloiOSLogicTests`. Every host reaches the engine in-process through
`QwenVoiceCore` alone; the platform differences live in the bootstraps
(`MacEngineBootstrap`, `QVoiceiOSApp.makeBackend`, `CLIRuntime`), never in a second engine module.

---

## 2. Technology stack & SPM dependencies

SPM dependencies are **pinned to exact versions** for backend determinism. `project.yml`
declares the two owned zero-remote-dependency local packages (`Packages/VocelloMetal4Core` and
`Packages/VocelloQwen3Core` under the compatibility key `MLXAudio`) alongside GRDB, Sparkle,
SwiftHuggingFace, and SwiftTransformers (`config/swift-dependency-update-policy.json` owns the pin
update rules; `mlx-swift` and `mlx-swift-lm` were retired in `R400-07`).

Resolved versions (`QwenVoice.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`):

| Package | Version | Role |
| --- | --- | --- |
| **VocelloMetal4Core** | owned local package (`Packages/VocelloMetal4Core`) | Pure Swift 6 + Metal 4 Qwen3-TTS engine: 28-layer hybrid Q8/Q4 Talker, 5-layer 15-pass Code Predictor, 12 Hz Mimi speech codec, ECAPA-TDNN speaker encoder, AudioSeal `0x56C0` watermark generator, `MAP_SHARED` `MappedSafetensors` residency, deterministic GPU Philox4x32-10 sampling, and `B = 1..4` Talker batching. On macOS the [exact path](#exact-321-path) replaces these with 3.2.1's kernels, BF16 cache and Threefry draws. Zero external dependencies. |
| **VocelloQwen3Core** | owned local package (`Packages/VocelloQwen3Core`, derived from `mlx-audio-swift` `v0.1.2`) | Zero-MLX first-party Qwen3 facade for model-bundle, capability, sampling, memory, engine-lease, classified session, clone-prompt manifest, audio-marking, terminal, cancellation, and diagnostic contracts (`scripts/qwen3_core_contract.py`). |
| **GRDB.swift** | `7.10.0` | SQLite for local `history.sqlite`. |
| **Sparkle** | `2.10.0` | The macOS app's updater (RF-23); only the macOS app links it, thinned to arm64 without its XPC services. |
| **SwiftTransformers** | `1.3.5` | Hugging Face BPE `Tokenizers` implementation linked by `QwenVoiceCore` (`Metal4TokenizerSupport.swift`) to tokenize ChatML Qwen3-TTS prompts offline from the verified local model directory. |
| **SwiftHuggingFace** | `1.0.0` | Hugging Face hub client dependency of `swift-transformers`; `project.yml` pins `1.0.0` explicitly. Owned product sources download weights through `HuggingFaceDownloader` (`URLSession`) and import no `HuggingFace` module. |
| swift-jinja | `2.4.2` | Chat/template formatting (transitive via swift-transformers). |
| yyjson | `0.12.0` | JSON parsing (transitive via swift-transformers). |
| swift-nio | `2.100.0` | Networking primitives (transitive via SwiftHuggingFace/EventSource); minimum security baseline includes the `ByteBuffer` bounds fix. |
| swift-crypto | `4.4.0` | Hashing (transitive). |
| swift-collections | `1.4.1` | Deque/OrderedSet (transitive). |
| swift-atomics | `1.3.0` | Atomics (transitive). |
| swift-system | `1.6.4` | System types (transitive). |
| swift-asn1 | `1.7.0` | ASN.1 parsing (transitive). |
| EventSource | `1.4.1` | Server-sent events (transitive). |

Shipped models (`Sources/Resources/qwenvoice_contract.json`): Qwen3-TTS 1.7B as one mixed-precision
model per mode (the `attn` hybrid, RF-59; a 3.0 install's Speed and Quality folders update to it) —
`pro_custom`, `pro_design`, `pro_clone` (see [§11 Model management](#11-model-management--contract)).

---

## 3. Runtime architecture: three engine hosts

All three hosts share one engine implementation — `MLXTTSEngine` (an
`@MainActor … ObservableObject` conforming to the `TTSEngine` protocol) — built
by `NativeRuntimeFactory.make(...)` and run **in-process**. Since 2026-09-15 (plan
`macos-ios-convergence-2026-09`) the macOS app no longer differs from the iOS app
here: the hosts differ only in **how the UI reaches the store**.

```mermaid
flowchart LR
    subgraph macOS["macOS app (Vocello.app, in-process)"]
        MacUI["SwiftUI views / coordinators"]
        MacStore["TTSEngineStore<br/>(Sources/iOS, compiled by path)"]
        Core1["MLXTTSEngine (QwenVoiceCore)"]
    end
    subgraph iOS["iOS app (in-process)"]
        IOSUI["SwiftUI views / coordinators"]
        IOSStore["TTSEngineStore<br/>(Sources/iOS)"]
        Core2["MLXTTSEngine (QwenVoiceCore)"]
    end
    subgraph CLI["vocello CLI (in-process)"]
        CLIRuntime["CLIRuntime"]
        CLIStore["TTSEngineStore via DesktopEngineHost<br/>(generate, batch, run)"]
        Core3["MLXTTSEngine (QwenVoiceCore)"]
    end

    MacUI --> MacStore --> Core1
    IOSUI --> IOSStore --> Core2
    CLIRuntime --> CLIStore --> Core3
    CLIRuntime -.->|"bench"| Core3
```

- **macOS** — `MacEngineBootstrap` builds the runtime from the bundled contract
  (macOS-expanded registry, floor-tier prewarm policy) and wraps `MLXTTSEngine`
  in the shared `TTSEngineStore` with `MacMemoryBudgetPolicy`. The retired XPC
  service (`QwenVoiceEngineService`, 2026-07 to 2026-09-15) bought crash isolation
  and process retirement; in-process hosting trades them for one architecture:
  the engine's kernel-pressure responder, the store's footprint bands and the
  resolver's idle unload now do the memory work.
- **iOS** — the engine runs **in-process** (`MLXTTSEngine` built by
  `NativeRuntimeFactory`). The old ExtensionKit extension was removed because
  non-UI extensions are Jetsam-capped independently of the
  `increased-memory-limit` entitlement. iOS holds the engine behind
  `Sources/iOS/TTSEngineStore.swift`, the same file the macOS target compiles.
- **CLI** — `vocello` builds the same runtime in-process and, for `generate`, `batch` and `run`,
  hosts it as the Mac app does: `DesktopEngineHost` (`VocelloDesktopCore`) wraps `MLXTTSEngine` in
  the shared `TTSEngineStore` with `MacMemoryBudgetPolicy`, so a take gets the app's admission and
  memory guard. `bench` drives `MLXTTSEngine` directly for its measurements. It reuses models the app
  already installed.

---

## 4. Engine core (`QwenVoiceCore`)

### 4.1 The `TTSEngine` abstraction

Defined in `Sources/QwenVoiceCore/TTSEngine.swift`. `TTSEngine` is an
`@MainActor … ObservableObject` protocol; the streaming surface is split into a
companion `TTSEngineEventStreaming` protocol (`func events(for generationID: UUID) -> AsyncStream<GenerationEvent>`).

`MLXTTSEngine` (`MLXTTSEngine.swift`, compatibility class name retained across apps, CLI, and tests)
is the single concrete implementation. In Vocello 4.0 (`R400-05`–`R400-07`), it routes all model
loading, prewarm, clone conditioning, sequential synthesis on all devices,
AudioSeal watermarking, hibernation, and unload through `Metal4GenerationBridge` and
`Metal4SpeechEngineActor` over `VocelloMetal4Core`. It publishes `loadState`,
`clonePreparationState`, `latestEvent`, and snapshot state. Around it sit several
actors and coordinators that own the isolated work:

| Type | File | Role |
| --- | --- | --- |
| `Metal4SpeechEngineActor` | `Metal4SpeechEngineActor.swift` | Single-owner Swift 6 actor bound to a dedicated serial `DispatchSerialQueue` (`com.vocello.metal4.speech-engine`) off `MainActor` and off the cooperative pool; owns `Metal4Runtime`, the synthesizer (`ExactSynthesizer`), `MTLResidencySet` hibernation/wake, bounded LRU clone-prompt cache, and the watermark generator (`ExactAudioSeal`). Its `engineName`, `metal4-exact`, marks every receipt. Receipts of the first Metal 4 path say `metal4-native`. |
| `Metal4GenerationBridge` | `Metal4GenerationBridge.swift` | Prepares requests and clone inputs, drives single and batch synthesis, stages PCM, marks and checks the WAV, publishes atomically and records telemetry. |
| `Metal4TokenizerLoader` | `Metal4TokenizerSupport.swift` | Opens a local tokenizer or derives and verifies the v1 BPE cache. Reuses a loaded adapter only on a matching verified cache hit. |
| `NativePreparedCloneConditioningCache` | `NativeCloneSupport.swift` | Supplies reference fingerprint, transcript resolution and normalization helpers. The Metal actor owns the live prompt cache. |
| `VocelloQwen3Engine` | `Packages/VocelloQwen3Core/Sources/VocelloQwen3Core/Engine.swift` | Compatibility actor for `Qwen3RuntimeTests`. Public `load` throws `modelLoadingUnavailable` without mutating a session. Hosts use `NativeRuntimeFactory.make`. |
| `NativeMemoryPolicyResolver` | `NativeMemoryPolicyResolver.swift` | Per-device-tier memory, clone-slot, idle-unload, and KV policy (see [§4.5](#45-memory-policy)). |
| `ActiveGenerationCoordinator` | `ActiveGenerationCoordinator.swift` | One active task, typed cancellation reason, and awaited terminal barrier. |
| `GenerationScopedEventRouter` | `GenerationEventDeliveryProbe.swift` | Per-generation bounded suspending frontend-event routing plus accepted/terminated/unobserved accounting; audio-bearing preview events are never evicted. |

### 4.2 Generation domain model

`GenerationSemantics.swift` + `SemanticTypes.swift`:

- `GenerationMode { custom, design, clone }`
- `GenerationRequest` — `mode`, `modelID`, `text`, `outputPath`, `shouldStream`,
  `streamingInterval`, `languageHint`, `payload`, `generationID`, `seed`,
  plus batch (`batchIndex`/`batchTotal`), `streamingTitle`,
  `suppressStreamingPreview` (request-local silent generation), `captureCodecTrace`
  (diagnostics only), `deliveryInstructionCellID` and `longFormSegment` (one segment of a
  long-form project, which keeps the streaming trailing-text layout). The retired take variation
  (RF-58) is no longer a field; an older encoded request that carries one still decodes.
  - `GenerationRequest.Payload`:
    - `.custom(speakerID:deliveryStyle:)`
    - `.design(voiceDescription:deliveryStyle:)`
    - `.clone(reference: CloneReference)`
  - `CloneReference { audioPath, conditioningMode, preparedVoiceID }`, where the non-optional
    `CloneConditioningMode` is either `.transcriptBacked(String)` or `.xVectorOnly`. The legacy
    `transcript` wire field remains decode-compatible and is derived from that typed mode.
- `GenerationEvent { .progress(GenerationProgress), .chunk(GenerationChunk),
  .completed(GenerationResult), .cancelled(GenerationCancellationSummary), .failed(String) }`.
  Cancellation is a typed terminal lifecycle outcome, not a failure string.
- `GenerationResult { audioPath, durationSeconds, finishReason, telemetrySummary }`
- `EngineLoadState { idle, starting, loaded(modelID), running(modelID: String?, label: String?, fraction: Double?), failed(message: String) }`
- `ClonePreparationState { phase, identityKey, message }`, a struct whose
  `ClonePreparationPhase` is `idle`, `preparing`, `primed` or `failed`

`EmotionPreset.swift` defines the delivery/tone presets (`neutral`, `happy`,
`sad`, `angry`, `fearful`, `surprised`, `calm`, `whisper`).

### 4.3 Factory & paths

`NativeRuntimeFactory.make(...)` (`NativeRuntimeFactory.swift`) wires the whole
core from a contract manifest URL + a `NativeRuntimePaths` root:

```
NativeRuntimeFactory.make
  ├── ContractBackedModelRegistry(manifestURL)        // speakers/models/variants
  ├── LocalModelAssetStore(registry, root, seed)       // installed-model inventory
  ├── NativeAudioPreparationService(preparedAudioDir)  // 24 kHz PCM normalization
  ├── LocalDocumentIO(importedReferenceDir)            // user imports
  └── MLXTTSEngine (product initializer selects Metal 4)
        ├── Metal4GenerationBridge (request, PCM, publication)
        └── Metal4SpeechEngineActor (dedicated serial executor)
              ├── Metal4TokenizerLoader
              ├── Metal4Runtime + ExactSynthesizer
              └── ExactAudioSeal, opened with the model
```

`NativeRuntimePaths.rooted(at:)` defines `models/`, `cache/prepared_audio`,
`cache/imported_references`, `cache/native_mlx` and `cache/stream_sessions`.
`native_mlx` survives as a cache directory name. The factory installs
`Metal4MemoryAllocatorBackend`. The public initializer selects `useMetal4Backend: true`.
`NativeEngineRuntime` and `MLXModelLoadCoordinator` still exist for compatibility and injection.
Trace a product load through `ensureMetal4ModelLoaded` and `Metal4SpeechEngineActor.ensureLoaded`.

### 4.4 Synthesis pipeline

[`MLXTTSEngine`](../Sources/QwenVoiceCore/MLXTTSEngine.swift) owns admission and typed
cancellation. [`Metal4GenerationBridge`](../Sources/QwenVoiceCore/Metal4GenerationBridge.swift)
prepares each item and coordinates the following work with
[`Metal4SpeechEngineActor`](../Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift).
Single takes and batched rows share `finalizeAndPublishStagedWAV`.

**Tokenizer reuse.** [The loader](../Sources/QwenVoiceCore/Metal4TokenizerSupport.swift)
opens a supplied `tokenizer.json` directly without lending that adapter to another load.
Otherwise it keys the derived table by recipe version, configuration, vocabulary and
ordered merges. On a miss or repair it decodes vocabulary IDs directly. Reusing the
previous adapter requires both the same source key and a matching SHA-256 digest of
the cached JSON. A failed cache hit gets one rebuild. Source files stay untouched.
See [first use and the first chunk](reference/qwen3-tts-guide.md#first-use-and-the-first-chunk).

```mermaid
flowchart TD
    Req["Admit request and check support"] --> Load["Resolve installed descriptor and load profile"]
    Load --> Actor["Actor reuses, wakes or loads the synthesizer"]
    Actor --> Prep["Prepare prompt, seed, sampling and memory policy"]
    Prep --> Mode{"Clone?"}
    Mode -->|yes| Ref["Resolve conditioning digest and clone prompt"]
    Mode -->|no| Synth["Talker and Code Predictor"]
    Ref --> Synth
    Synth --> Mimi["Mimi decode to 24 kHz mono PCM"]
    Mimi --> W["Limit and append PCM16 to staged WAV"]
    W -.-> Prev["Optional preview after append"]
    W --> Finish["Require EOS, nonempty audio and readable WAV"]
    Finish --> Mark["Check cancellation, apply AudioSeal and LIST/INFO"]
    Mark --> QC{"Fast QC"}
    QC -->|fail| Fail["Reject take"]
    QC -->|pass or warn| Publish["Check cancellation and publish atomically"]
    Publish --> Done["Completed result"]
```

`IncrementalPCM16WAVFileWriter`, defined in `GenerationOutputAdapter.swift`, finishes staging
before the bridge reopens the WAV. `StreamingExecutionContext.judgePublication` preserves
unmarked silence measurements. The actor marks PCM with weights from the generating model, in
`ExactAudioSeal`. It rejects nonfinite input. An isolated nonfinite delta leaves its sample unchanged.
`AudioPublicationMarker.markStagedWAV` verifies finite, equal-length audio and a changed
PCM16 sample in each core window, including any partial tail, before writing the fixed `0x56C0` mark and `LIST`/`INFO` provenance.
These embedding checks cannot establish detection or payload recovery. A marking error or
failing Fast QC blocks publication. The diagnostic marking override requires the internal capability and master
gate. Long-form assembly keeps each segment's watermark and appends provenance to the stitched file.

**Watermark memory between takes.** Hibernating the generator removes its GPU residency.
`ExactAudioSeal` reads its weights from the mapped model file and keeps nothing else between
two marks. The engine opens that file when it loads or wakes the model and lets it sleep. So the
first take counts it like every later one, and its mark stays below the GPU peak of the speech.

**Reading the mark (measured 2026-11-11, RF-44).** The mark is embedded at 24 kHz with no
resampling, on a 320-sample frame counted from the take's first sample
(`VocelloQwen3AudioMarking.frameSampleCount`). The reference detector must read the samples at
24 kHz as they are; resampled to 16 kHz it reads nothing. It reads the mark fully only on that
frame grid: a file cropped at its start by a count that is not a multiple of 320 reads weaker, at
some offsets below the detector's 0.5 threshold, and with a wrong payload, until it is realigned
(a verifier tries the 320 offsets). Published files stay on the grid: a take is marked from its
first sample. Since v3, long-form assembly places every segment a whole number of frames from
where it was marked. Assembly v4 keeps that placement and measures adjacent PCM16 steps on both
sides of inserted silence for the [continuity advisory](reference/long-form-generation.md#planning-and-execution-on-main).

**Sampling and validation.** The bridge translates the resolved Qwen sampling configuration
to separate Talker and Code Predictor parameters, with a request-local effective seed.
One Threefry key, split from that seed, serves both stages in the order of 3.2.1. Each request has
independent state.
The text layout depends on `fullTextConditioning`, independently of the preview toggle.
The package has no MLX dependency.
See [Qwen3 generation](reference/qwen3-tts-guide.md) for the current source map.
`GenerationSemantics` and `Qwen3TTSRuntimeProfile` check Built-in Voice delivery instructions
and Voice Design conditioning for prohibited imitation intent. `.disallowedVoiceImitation`
is a typed request refusal.

#### Exact 3.2.1 path

Both apps and the CLI speak through a path that reproduces 3.2.1's arithmetic for
[R400-10](ROADMAP.md): the same request, model and seed give the samples of 3.2.1 on a Mac with neural accelerators, the
[one reference for every chip](reference/claude-takeover-plan.md#one-reference-for-every-chip). A GPU without them runs
ordinary kernels. One Mac and one iPhone have given the same bits both ways, and an iPhone 14 Pro without accelerators gave them too, in all three modes. So did an iPhone 18 Pro. Where the GPU's own `exp`, `sin` and similar functions give
other bits, as on an A16, the kernels compute them with
[portable maths functions](reference/claude-takeover-plan.md#maths-functions-of-older-gpus). The kernels leave no order
of additions to the compiler.
`ExactSynthesizer` has the interface of `Metal4Qwen3Synthesizer`, the first Metal 4 path, which stays in the
package and runs in no product. `ExactGenerator` builds the prompt of any mode with `ExactPrompt`, then runs
`ExactTalker`, `ExactPredictor` and `ExactSampler` until the end token. It keeps BF16 activations and
cache, draws with Threefry and makes the kernel choices of the reference (`ExactKernelRules`). It shares the mapped
weights, runtime and submission rules of the first path.

`ExactSpeakerEncoder` and `ExactMimiEncoder` analyse a new voice sample in FP32.
`ExactMimiDecoder` decodes the codes in FP32, in the steps that 3.2.1 used, and `ExactAudioSeal` adds the
watermark. `ExactSpeech` streams a take: it runs the decoding steps beside the frames that follow them.
Text planning, silence trimming, the limiter and Fast QC are the product's own code, which has not
changed its rules since 3.2.1.

The engine refuses what 3.2.1 never did or did in a way that is not ported: greedy decoding, top-p, min-p,
a redrawn end token, a limited context and other decoder steps. The products send none of these. It takes the
voice samples that 3.2.1 took, 1,280 samples to 2 minutes, and the bridge reports any other as a problem of
the clip. Results carry no entropy or end probability, because this path does not compute them.
The [package guide](../Packages/VocelloMetal4Core/README.md#exact-321-kernels)
explains the kernels and the [parity plan](reference/claude-takeover-plan.md) lists what remains.

**Compatibility boundary.** The typed lease, reservation, classified channel and finalization
tests in `VocelloQwen3Core` and `GenerationOutputAdapter` document the earlier contract.
The [2026 convergence decision](decisions/runtime-streaming-quality-convergence.md) and
`config/runtime-refactor-contract.json` record that migration. A passing session-contract test
alone cannot establish correctness of the 4.0 Metal bridge.

### 4.5 Memory policy

[`NativeMemoryPolicyResolver`](../Sources/QwenVoiceCore/NativeMemoryPolicyResolver.swift)
selects the device class. Tier names are labels. The Mac thresholds below are physical RAM,
and production synthesis uses one slot regardless of RAM.

| Tier | Selection | Actor clone slots | Nominal idle delay |
| --- | --- | ---: | ---: |
| `floor8GBMac` | Mac up to 10 GiB | 1 | 120 s |
| `mid16GBMac` | Mac above 10 through 24 GiB | 8 | 600 s |
| `highMemoryMac` | Mac above 24 GiB | 16 | 1,800 s |
| `iPhonePro` | iOS | 1 | 120 s |

For the floor tier and iOS, `adaptiveIdleUnloadDelay` caps the window at 30 s after soft
pressure and 10 s after hard or full pressure. Admission, activity and the idle token are
checked again at expiry. On macOS an idle unload advances `unloadEpoch` so the desktop lease can
be released. On iOS normal idle hibernates. Failed loads retaining weights take the full unload
path while preserving the visible failure.

`Metal4MemoryAllocatorBackend` reads `MTLDevice.currentAllocatedSize`. Its peak is the largest
observed allocation since reset. The compatibility cache counter is zero, policy limits are
recorded and `clearCache()` does no reclamation. Use the actor to release resources.

- **Soft trim** clears transient synthesizer caches and the clone LRU.
- **Hard trim** attempts hibernation. The actor drains submissions, clears prompts and marking
  state and detaches residency. Safe mappings and parsed state can be reused on wake.
- **Full unload** drops the synthesizer and load key. A poisoned runtime is retired and kept
  alive as necessary until outstanding GPU work can release its resources safely.

See the [performance guide](reference/performance-guide.md) for measuring the distinct
process footprint, resident mappings and Metal allocation series.

### 4.6 Streaming

`MLXTTSEngine.events` is an `AsyncStream<GenerationEvent>` view over a per-generation custom
suspending router. Capacity is platform-specific (`MLXTTSEngine.swift`):

- **macOS**: 256 events.
- **iOS**: 96 events for the memory-tight in-process engine.

The frontend router (`GenerationEventDeliveryProbe.swift`) suspends a send when full and counts
accepted, terminated and unobserved deliveries. The Metal callback first appends the limited PCM
to the staged WAV. `Metal4PreviewDelivery` forwards single-take and batch-lead chunks in
order. Its four permits cover queued chunks and the send in progress. Only the dedicated Metal
dispatch queue can wait for a permit. Both typed and task cancellation wake the producer and
cancel the pending router send. The drain finishes before the terminal event. Kernel warning
trims coalesce so the pressure monitor can process a critical cancellation while a trim waits.

`NativeStreamingPreviewDataPolicy`, the stream flag and `suppressStreamingPreview` control
preview audio. Batch streaming is for the first row. Later rows still write their own audio.
`QWENVOICE_STREAMING_PREVIEW_DATA=off` requires the internal diagnostics capability and
`QWENVOICE_DEBUG`. Output is 24 kHz mono Int16 PCM WAV.

For a streamed single take with host-side marking, the bridge consumes every
decoder callback and requests `retainAudio: false`. Before finalization it checks
the raw sample count, including the last partial chunk, against
`SynthesisResult.decodedSampleCount`. The count precedes limiting and leading
trim. Fast QC checks the staged frame count separately. With parity diagnostics
enabled the observer keeps the raw samples until it calculates the decoder
digest. Offline synthesis, inline watermarking and batch results still return
the waveform. The package defaults to retaining it.

The [publication marker](../Sources/QwenVoiceCore/AudioPublicationMarking.swift)
keeps one original array and one open descriptor across the AudioSeal actor
call. It rejects changed, linked or replaced staging files and checks for a
real PCM16 change in every marking window before writing. It appends provenance
and synchronizes the same file. The bridge still requires Fast QC and a final
cancellation check before atomic publication.

### 4.7 Prewarm

The host admits a proactive load or prewarm only when the model-operation slot is available.
It checks support and stop generation around suspension. `ensureMetal4ModelLoaded` resolves
the installed descriptor, clone-encoder profile and decoder precision. The actor can reuse a
healthy synthesizer for the same model ID, standardized directory, sliding window, rotary mode
and weight precision when its encoder capabilities cover the request. A hibernated match wakes.

On a miss, the actor loads the local tokenizer, rechecks its lifecycle epoch and cancellation,
constructs `ExactSynthesizer` and calls `warmResidency()` before installing the load key. Loading the model, priming clone conditioning and producing the first PCM chunk
are different boundaries in the startup measurements.

When the model omits `tokenizer.json`, the loader uses a versioned cache derived from the
config, vocabulary and merges. A content digest covers the generated JSON. A damaged entry
is rebuilt from verified inputs and replaced atomically. A parse or initialization failure
on a hit gets one rebuild. Direct model files stay read-only.

The production recipe still excludes rows beginning with a number sign. In the verified
Qwen sidecars that excludes 96 valid pairs along with the optional file header. The
[registered tokenizer screen](reference/qc.md) found additional Fast QC refusals with
the complete table. Preserve the existing recipe and cache identity until a separate
sample-changing proposal clears RF-57. The reference candidate stays available at
`e41e265d`. Neither approach requires changing downloaded model files.

### 4.8 Voice cloning cache

`Metal4GenerationBridge.resolveClonePreparation` fingerprints the reference, resolves the
effective transcript (including the permitted saved-voice sidecar) and derives a digest from
the model, audio fingerprint, transcript, conditioning mode and parity options. A hit in the
actor's LRU returns the prompt and cached audio digests before normalization. A miss normalizes
to 24 kHz mono, reads canonical samples and calls `extractClonePrompt`.

Transcript-backed conditioning uses reference codes from the Mimi encoder. Edge trimming and
fading apply to this path. Audio-only conditioning needs the speaker embedding and bypasses
the transcript and reference-code steps. The actor holds the computed prompt in memory. The
facade's serialized [clone manifest](../Packages/VocelloQwen3Core/CLONE_ARTIFACT_FORMAT.md)
is a separate contract. Soft trim, hibernation, model replacement and full unload invalidate
the actor's entries. Readiness checks match a specific prompt and model epoch without
promoting the entry. A failed preparation retains its own error, and a later resident model
still unloads on idle. Saved voices and normalized audio have their own storage lifecycle.

### 4.9 Cancellation

`MLXTTSEngine` admits one model-mutating operation at a time and conforms to
`ActiveGenerationCancellable` on every platform. `ActiveGenerationCoordinator` records one typed
reason (`user`, `memoryPressure`, `superseded`, or `shutdown`), cancels the registered task, and
awaits its terminal barrier before ownership is released or trim/unload begins. The engine emits
`.cancelled(GenerationCancellationSummary)` separately from `.failed`; coordinators must not persist
a late result after cancellation. Every terminal path restores `loadState` and completes exactly
once.

Follow [`ActiveGenerationCoordinator`](../Sources/QwenVoiceCore/ActiveGenerationCoordinator.swift)
for the barrier and [`Metal4GenerationBridge`](../Sources/QwenVoiceCore/Metal4GenerationBridge.swift)
for publication. The single-take path drains its chunk task on success and failure, checks the
cancellation ingress after synthesis, rejects a non-EOS finish and checks cancellation again
before marking and immediately before `writer.publish()`. A batch finalizes rows separately.
An already published row and a still-staged row have different outcomes if a later row fails.

**GPU failures.** A failed or timed-out submission can poison the runtime. The actor prevents
reuse, drains work, retires that runtime and prunes it when safe. Keep the original error and
the runtime fault epoch available for diagnosis. The next load can construct a fresh runtime
instead of waking a poisoned one. Consult [`Metal4Runtime`](../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Runtime.swift)
for submission, completion and timeout handling.

**Leaving the foreground on iOS.** Inactivity immediately revokes proactive load, prewarm,
clone priming and prompt prebuild admission. Each operation carries its own revocation state
through normalization and both encoder submissions. An existing take can continue through
transient inactivity. A background exit claims the current Studio attempt on the same
main-actor turn. The typed shutdown barrier and the cancelled task's cleanup complete
before a new attempt can use the player. Overlapping runtime releases hold admission
independently of generation activity. Returning cancels a deferred background release.
An in-flight hold lasts until its owner finishes. A store started in the background starts
with proactive work disabled (BG-01).

### 4.10 Audio prep & QC

`AudioPreparation.swift` normalizes reference audio to the canonical 24 kHz /
1-channel / 16-bit little-endian PCM format and emits quality warnings.
`PCM16StreamLimiter` applies lookahead and slew limiting and replaces non-finite samples with
silence; Fast QC then flags defects in the written take (for example `nonfinite`, `clipping`,
`clicks`, `dropout:…`, `near_silent`, `dc_offset`), and the split verdicts and flags become an
`AudioQCReport` on the telemetry record.

`GenerationQualityReport`, `QualityGateRegistry`, and `QualityReviewPolicy` now provide a typed,
deterministic foundation for Fast, Standard, and Canonical gate composition. The Fast-depth
registry ships on every take (2026-07-26) and the composed canonical depth runs on the delivery
bench (2026-08-01, warn-first delivery-gate rule v1); persisted Fast QC plus the specialized ASR,
prosody and delivery validators remain the blocking authorities — see `unifiedQuality` in
`config/runtime-refactor-contract.json`. The Python prosody analyzer is independently shipping algorithm v3, which uses two
bounded passes rather than a duration-sized PCM/frame matrix. Its phonation/spectral outputs are
acoustic proxies, not calibrated emotion or clinical measures.

Cadence validity is separate from delivery adherence. Fast QC carries a bounded, typed
`AudioCadenceQCReport` (the punctuation-derived expected pause count, observed, excess and
suspicious pauses, the bounded pause-duration vector, median and p90 pause, and the cadence-silence
ratio; no script or audio). A `severe` classification is the existing gross-defect rule, a
context-sensitive egregious interior gap or repeated suspicious-scale gaps, and fails mandatory QC;
an ordinary excess is `unusual`, not a hidden rejection. An accepted unusual take stays playable and
saved under a visible "Unusual pacing" notice; on iOS the player also offers "Generate again", which
reuses the visible request. Vocello never silently retries, changes the seed or chooses among hidden
takes.
A take can match its delivery and still have pathological spacing, or the reverse. Offline audio
QC of generated takes (models, labels, detectors and lane gates) is QC v2, a report-only diagnostic
since its flags did not predict the takes the maintainer hears as unusable:
[`docs/reference/qc.md`](reference/qc.md). As a separate, strictly offline and report-only advisory
complement (`RF-72`), `scripts/qc.py multimodal` (`vocello-audio-qc`, calibrated in
`benchmarks/qc/multimodal-eval-v1.json`) performs blinded two-pass and dual-order `AB`/`BA`
listening audits on Gemini 4 Neon strictly outside QC v2 `SCORING_SOURCES` and Fast QC, blocking
personal audio by default.

### 4.11 Spoken-text and long-form planning status

Long-form v4 is the shipping macOS path (stages A–E since 2026-07-23; contract keys `longForm`,
`longFormV4`). `SpokenTextPlanning.swift` + `LongFormPlanning.swift` plan the project (typed
transformation risk, UTF-8 ranges, protected spans, CJK-aware boundary precedence, per-segment
stable IDs and deterministic sub-seeds, a delivery-validated 300-unit runtime token ceiling);
the shared `IOSLongFormProjectRunner` (`Sources/iOS/Studio/IOSLongFormProject.swift`, compiled
by both apps; macOS through `MacStudioLongFormPlatformHooks`; the player and the shared timeline,
History and output location through `IOSLongFormAudioPlayback` and `IOSLongFormProjectServices`, so
`VocelloCoreTests` runs it over a fake engine) reads `preferredParallelBatchSize`.
[`NativeInferenceBackend`](../Sources/QwenVoiceCore/NativeInferenceBackend.swift)
sets width one on every tier. Both apps stream each unsaved segment in order.
Saved segments must pass reuse checks. Each new segment retains a
generation ID, seed, cancellation checks, Fast QC result and persistence outcome.
`BoundedLongFormAssembler` joins the persisted PCM16
segments in fixed blocks into one atomic WAV with a privacy-safe frame map; `LongFormManifestV4`
records plan + execution + assembly + replacement evidence fail-closed, with schema-v3 documents
readable only as a limited legacy summary. Resume reuses saved takes, single-segment regeneration
appends revision-≥2 replacement lineage, and migration v5 History project columns group the joined
output as one accepted row. The macOS `MacLineBatchRunner` processes one line at a
time and keeps line-level results. CLI `batch` iterates requests independently.
See [long-form generation](reference/long-form-generation.md).

---

## 5. Request lifecycle — macOS

Since 2026-09-15 (plan `macos-ios-convergence-2026-09`, CONV-02/CONV-03) the macOS
app hosts `MLXTTSEngine` in its own process on the shared `TTSEngineStore`
(`Sources/iOS/TTSEngineStore.swift`, compiled into the macOS target by path).

```mermaid
sequenceDiagram
    autonumber
    participant V as SwiftUI View
    participant C as StudioGenerationCoordinator<br/>(per mode, via MacStudioGenerationActions)
    participant S as TTSEngineStore<br/>(shared, ObservableObject)
    participant E as MLXTTSEngine<br/>(QwenVoiceCore, same process)
    participant P as AudioPlayerViewModel

    V->>C: generate(draft)
    C->>C: MacStudioGenerationRequestFactory builds the request
    C->>S: generate(request)
    S->>S: admission (ownership authority, memory band)
    S->>E: generate(request)
    E-->>S: AsyncStream<GenerationEvent> (generation-scoped forwarding task)
    S-->>P: NotificationCenter .generationChunkReceived (live preview)
    E-->>S: GenerationResult
    S-->>C: GenerationResult
    C->>C: GenerationPersistence.persist + autoplay
```

There is no wire protocol, no reverse event channel and no service retirement.
Chunks reach the player through the store's `generationChunkReceived` notification
on both platforms. The last one has `isFinal` set and no audio: the stream has ended, and marking,
Fast QC and publication of the file follow. The root shell subscribes to the store's `snapshotChanges`
bridge with `onReceive` instead of observing the whole object (W1-D/W2-A).

Saved-voice mutation is serialized by `PreparedVoiceRepository`. Interactive enrollment first
copies audio, transcript, warnings, and replacement intent into an opaque, private candidate; the
candidate is absent from `listPreparedVoices` until an explicit commit moves audio across the
publication boundary. Discard is idempotent; a closed surface's discard that cannot take the store at
once is finished by the store's next operation, while an explicit Discard that fails stays under
review. An interactive candidate records its review owner (a process session, identifier and start
time), and the next interactive review removes the review candidates of an owner that has ended,
never a running copy's, so a name is normally free at once (F-01). Commit/replacement and delete use journaled
transaction directories so startup reconciliation can roll an interrupted pre-publication commit
back, complete a post-publication commit, or finish a user-confirmed delete without reviving it.
The legacy `enrollPreparedVoice` entry remains only as a prepare-plus-commit compatibility route
for noninteractive CLI and diagnostics; it never holds a candidate for review or sweeps another
process's review.

Saved-voice clone prompts serialize to a private staging directory without holding the store
lock. `PreparedVoiceRepository.publishClonePromptArtifact` then takes the same cross-process lock
as replacement/delete, reconciles transactions, and rechecks the source audio digest and any
store-owned transcript before atomic publication. A deleted or changed reference cannot publish
its old prompt. Lock contention skips this rebuildable cache; model-write failures retain their
error and clean staging. Explicit request transcripts remain overrides; prebuilds resolve the
store transcript, and conditioning-cache hits retain the current request's transcript ownership.

The three macOS Studio modes generate through the shared pipeline: a per-mode
`StudioGenerationCoordinator` owned by `MacAppModel` holds the attempt-scoped terminal state,
`IOSSingleTakeGenerationExecutor` runs the take, and `MacStudioSingleTakeGenerationHooks` owns the
frontend timeline, the live-preview estimate, the playback handoff with autoplay, History
persistence and the two-layer telemetry merge. A screen validates its draft and hands the immutable
plan to `MacStudioGenerationActions`, whose `MacStudioSingleTakeRunner` starts the take, installs its
task on the coordinator and cancels through the engine's barrier; no screen constructs or holds a
generation task.

The batch sheet (`MacBatchGenerationSheet`) displays the runners owned by `MacAppModel`.
Both use the mode's `StudioGenerationCoordinator` attempt so the canvas locks and shows
the live card. `MacLineBatchRunner` routes each selected line
through the single-take executor. Each line preserves its own preview, cancellation and
publication decisions. Retries retain saved lines. Long-form uses the shared
`IOSLongFormCoordinator` and `IOSLongFormProjectRunner` with `MacStudioLongFormPlatformHooks`.
See [batch execution](reference/native-engineering.md) and [long-form planning](#411-spoken-text-and-long-form-planning-status).

Voice Cloning primes the clone
reference proactively (`ensureCloneReferencePrimed`)
and again on demand before the take. A primed reference does not hold the model: the idle unload
releases it, and the screen primes the same reference again only once it changes or the screen is
entered again. Request assembly for every mode is centralized in the pure
`MacStudioGenerationRequestFactory`, which preserves the exact UI language, reference
transcript/voice identity, prompt, seed, and generation identity before the engine call.
Clone Auto is then resolved by shared `GenerationSemantics` from the target text; reference-language
metadata never selects output language.

---

## 6. Request lifecycle — iOS

iOS links `QwenVoiceCore`, `VocelloSharedPolicies`, and `VocelloiOSPolicies`; the engine is in-process behind
`Sources/iOS/TTSEngineStore.swift`, the store the macOS app shares since 2026-09-15.

```mermaid
sequenceDiagram
    autonumber
    participant V as SwiftUI View (Studio)
    participant C as StudioGenerationCoordinator
    participant S as TTSEngineStore<br/>(Sources/iOS)
    participant E as MLXTTSEngine<br/>(in-process, QwenVoiceCore)
    participant P as GenerationPersistence

    V->>C: start → attempt token
    C->>S: generate(request)
    S->>E: generate(request) (same process)
    E-->>S: GenerationEvent (96-event suspending router)
    E-->>S: adapter-owned preview after lossless WAV drain
    S-->>V: live preview (in-process, no XPC)
    E-->>S: GenerationResult
    S-->>C: GenerationResult + attempt token
    C->>P: persist + token-matched inline player
```

iOS casts the engine to capability protocols at runtime
(`TTSEngineRuntimeControlling`, `NativeMemoryReporting`, `ActiveGenerationCancellable`) rather than depending on a
concrete type. Key iOS behaviors:

- **iOS runs one take at a time.** No line-batch sheet is exposed. The shared long-form
  runner uses width one, preserving the device-tested sequential path.
- **Typed cancellation barrier**: user and memory-pressure cancellation flow through
  `cancelActiveGeneration(reason:)`; the active task reaches `.cancelled` before ownership release,
  trim, or unload, and no cancelled result is persisted.
- **Attempt-scoped Studio terminal authority**: `StudioGenerationCoordinator.start` returns a
  token required by single-take and long-form live, completion, failure, deferred cleanup, and
  cancellation-barrier callbacks. An older callback cannot clear or replace a newer attempt;
  overlapping starts and duplicate cancellation requests are rejected, and a barrier error is
  surfaced rather than discarded.
- **Singular short-form execution authority**: Built-in, Design, and Clone views assemble their
  typed request and retain mode-specific preparation/UI state, while
  `IOSSingleTakeGenerationExecutor` owns their common submit, engine invocation, cancellation
  cleanup, frontend telemetry terminal, playback handoff, History persistence, and saved-output
  export sequence. The executor is dependency-injected so success/failure/cancellation ordering is
  characterized without a model, UI host, network, or Simulator.
- **Thermal gate** (2026-07-02): `TTSEngineStore.startThermalObservation` records
  thermal transitions and blocks PROACTIVE warm work (prewarm/clone priming) at
  serious/critical; a take is never thermally blocked
  (`QVOICE_IOS_THERMAL_GATE=off` is a debug-gated diagnostic override).
- **Long-form heat pause** (RF-48, 2026-11-11): between the segments of a long-form run, never
  inside a take, `LongFormHeatPause` holds the next segment while the thermal state is serious or
  critical, for at most three minutes, and the progress line says why. The first take of a run,
  single takes and segment regeneration are never held; Stop works throughout. The apps pause; the
  CLI, which has no progress line, does not.
- **Interruption recorder & device-diagnostics compile guard** (2026-07-02; `RF-73` Guideline
  2.5.19): `IOSInterruptionRecorder` (`CXCallObserver` + `UIApplication` lifecycle),
  `IOSDeviceDiagnosticsRunner`, `IOSDeviceDiagnosticsRecorder`, `IOSPullableDiagnosticsMirror` body,
  `IOSStartupReliabilityRunner`, `IOSStartupReliabilityPlan` (+ codec-replay hooks and
  `StartupReliabilityDiagnosticEvidence` persistence), `debug_force_critical_once`, and
  `BenchRunContext`/`BenchSeedPolicy` are compiled out of shipping iOS builds unless
  `QVOICE_DEVICE_DIAGNOSTICS` is defined (enforced by `PROHIBITED_RELEASE_STRING_PATTERNS` in
  `scripts/verify_ios_release_artifacts.py`); during headless device diagnostics, interruption events
  land in `device-diagnostics-done.json` as `interruptions` so doomed runs self-report
  calls/backgrounding.
- **Memory posture** uses the `.iPhonePro` policy. Normal idle can hibernate a healthy
  synthesizer. Memory pressure and explicit unload use the [host relief paths](#45-memory-policy).
- **Clone load profile**: `.fullCapabilities` vs `.iOSProductionDefault`
  (`.withoutCloneEncoders`) depending on the entitled memory limit.
- **Hardware gate**: `IOSDeviceSupport.isSupportedHardware` / `IOSDeviceEligibilityPolicy` (iPhone
  15 Pro+ plus 13 eligible 8 GB+ M-series and A17 Pro iPads admitted in portrait compatibility mode
  under `TARGETED_DEVICE_FAMILY: "1"`).
- **Ordering authorities** (2026-09-12): `IOSGenerationOwnershipAuthority`
  (`Sources/iOSSupport/Services/`) owns generation admission, ownership and terminal ordering for
  `TTSEngineStore`; `IOSModelDownloadCancellationSequence` records durable cancel intent before the
  download task is cancelled (`IOSModelDownloadCoordinator`). Both are pure types covered by
  `Tests/VocelloiOSLogicTests`.

---

## 7. CLI (`VocelloCLI`)

`Sources/VocelloCLI/CLIRuntime.swift` (`@MainActor public struct CLIRuntime`, compiled into the
`VocelloCLICore` framework with the command model and parser, consent, process supervision,
batch execution, and the `generate`, `modes`, `run`, `models`, `voices`, `history`, `batch`, and
`doctor` command handlers; the `vocello` executable keeps `VocelloMain`, the bench commands, and the
small catalog commands `speakers`/`deliveries`/`languages` and links it) bootstraps
the in-process engine the same way the apps do — `NativeRuntimeFactory.make`
over a data directory — and reuses models already installed by the app. `generate`, `batch` and
`run` pass `hostedLikeTheApp`, so takes go through `DesktopEngineHost` and the shared
`TTSEngineStore` (support, consent, busy and memory admission, the critical-pressure guard, post-take
trims), as in `MacEngineBootstrap`; `bench` keeps the raw engine. A script past one take runs as a
long-form project through the apps' own `IOSLongFormProjectRunner`, driven headless by
`DesktopEngineHost.runLongForm` (segment and joined-output QC, one script language, manifest v4; no
History rows until RF-30). It is
both a user-facing generator and the deterministic driver for
benchmarks/quality gates (no Python, no bundled weights).

`bootstrap` resolves the contract via `locateManifestURL()` (`resolveTrustAnchor`, SEC-09), which
searches in order: the bundled resource, the file next to the executable, then, only outside a
sealed payload (no `package-manifest.json` beside the executable), the repository's
`Sources/Resources/qwenvoice_contract.json` under the working directory or one of its parents
(dev + benchmarks). The command tree is declared once in `VocelloCommandTree`
(`Sources/VocelloCLI/Core/CommandModel/`), from which the parser, help, shell completions,
`vocello capabilities` and `config/cli-contract/v1/commands.json` derive. stdout is
machine-readable (a path, or JSON with `--json`); progress goes to stderr. Full reference:
[`reference/cli.md`](reference/cli.md).

---

## 8. App surfaces

### macOS app (`Sources/`, module `QwenVoice`)

- Entry: `QwenVoiceApp.swift` → `ContentView.swift`. Layout is a
  `NavigationSplitView` with a `SidebarItem` enum (`Sources/Models/SidebarItem.swift`):
  `customVoice`, `voiceDesign`, `voiceCloning`, `history`, `voices`, `settings`. Shell state
  (selection, toolbar state, pending Settings highlight) lives in `MacAppModel`, which
  `QwenVoiceApp` owns beside the engine store and the player so a running take and the Studio
  state outlive a closed window (a line batch or long-form project stops with its sheet); the sidebar,
  inline player card, status strip, window toolbar and startup diagnostics live under
  `Sources/Views/{Sidebar,Shell}` and read the shared `VocelloTheme` tokens through `MacTheme`
  (`Sources/Views/Theme`). Dark-only, like iOS. Settings (`Sources/Views/Settings`) hosts the
  model packages, the interface-language picker (`IOSAppLanguage` through `MacInterfaceLanguage`)
  and the desktop preference rows on one screen for the sidebar item and the Cmd+, scene. Studio
  (`Sources/Views/Studio`) renders the iOS canvas per mode; every mode generates through the
  shared `StudioGenerationCoordinator` and `IOSSingleTakeGenerationExecutor` with
  `MacStudioSingleTakeGenerationHooks`.
- State: coordinators, the player (`AudioPlayerViewModel` and its `PlaybackProgress`
  slice) and the other view models are `@MainActor @Observable`, injected with
  `.environment(_:)`; only the shared `TTSEngineStore` (and the iPhone's
  `IOSAppDependenciesContainer`) stay `ObservableObject`s injected as environment
  objects, with the store's `snapshotChanges` and `performanceActivityUpdates` bridges
  for the root shell and the gate model.
- `Sources/Services/` — app-level services: `MacEngineBootstrap` (in-process
  engine + `MacMemoryBudgetPolicy`),
  `MacLineBatchRunner` (sequential generation, per-line recovery),
  `MacStudioLongFormPlatformHooks` (desktop adapter of the shared long-form
  runner), `GenerationTelemetryMerger` (app + engine rows),
  `MacGenerationWarmupCoordinator`, `AudioService`.
- `Sources/ViewModels/` — `ModelManagerViewModel` (model install/variant).
- `Sources/QwenVoiceCore/` — `HuggingFaceDownloader` (`URLSession` + CryptoKit SHA-256).
- `Sources/Models/` — `TTSModel`, `TTSContract` (contract loader), `MacBatchSheetConfiguration`;
  `Generation`/`Voice` are the shared `Sources/iOSSupport/Models/` types compiled by path, and
  the generation drafts (`CustomVoiceDraft` / `VoiceDesignDraft` / `VoiceCloningDraft`) are the
  shared iOS ones (`Sources/iOSSupport/Models/GenerationDrafts.swift`, compiled
  by path) with desktop conveniences in `MacGenerationDraftSupport.swift`.

### iOS app (`Sources/iOS/`, module `QVoiceiOS`)

- Entry: `QVoiceiOSApp.swift` → `QVoiceiOSRootView.swift`. Four-tab IA
  (`IOSAppTab`): **Studio / Voices / History / Settings**.
- Dependencies container: `IOSAppDependenciesContainer` (in `IOSAppBootstrap.swift`)
  (`@ObservableObject`) holding `registry`, `engine` (`TTSEngineStore`),
  `modelManager`, `modelInstaller`. Built via `QVoiceiOSApp.makeBackend(...)`.
- Model downloads: `IOSModelDownloadCoordinator` (shared download engine wrapper).
- Studio: `IOSStudioCanvas.swift` with a mode segmented control
  (custom/design/clone), input area, generate button, and live-preview rail.
  Sheets under `Sources/iOS/Sheets/` (e.g. `IOSVoicePreviewPlayer`).
- Reference import: `IOSVoicesView` presents a native `fileImporter` for WAV, MP3, AIFF, and M4A;
  a supported document opened from Files is received by the app root's `onOpenURL`
  (`QVoiceiOSApp`), waits in `IOSExternalImportQueue` while startup runs or onboarding shows, and
  `RootView` then routes it through the same production flow (AUD-01). `TTSEngineStore.importReferenceAudio` / `LocalDocumentIO` materializes the security-scoped
  audio and adjacent `.txt` transcript sidecar into app-owned storage. `IOSRecordVoiceSheet` then
  collects the visible name/transcript, prepares a private review candidate, and commits it only
  after the user accepts any quality warning; Cancel, Discard, and outside dismissal discard it.
  The Voices row menu deletes one confirmed saved voice through the engine transaction and clears
  matching preview and Studio draft state without cascading to other voice-bank members.
  `Info.plist` declares four explicit audio UTIs (`com.microsoft.waveform-audio`, `public.mp3`,
  `public.aiff-audio`, `public.mpeg-4-audio`) and in-place document opening
  (`LSSupportsOpeningDocumentsInPlace`); `UIFileSharingEnabled` was dropped under `RF-73`.
- iOS UI conventions: `IOSScrollView` (not raw `ScrollView`) for vertical
  surfaces, `TabDock`, voice previews from `Resources/voice-previews/`.

---

## 9. Cross-platform sharing

- **`Sources/SharedSupport/`** is compiled into **both** apps — the dual-platform
  UI-layer share point: `AudioPlayerViewModel` (playback surface; its
  AVAudioEngine/player-node live-preview mechanics were extracted into
  `Services/LiveStreamingPlaybackEngine` in the 2026-08 UI review's wave 2 —
  FIFO buffer bookkeeping and graph control live there, session policy stays in
  the view model, and its pure decisions (start and resume, completion,
  final-file handoff, the autoplay hold and take succession) are value types in
  `Services/AudioPlaybackResumePolicy.swift`, tested in `VocelloCoreTests`),
  `ReferenceClipRecorder` + `ClipReviewPlayer` (reference capture), `WaveformService` (block-read
  waveform bars) and `GenerationOutputFileName` (neutral take file names, a POSIX-locale timestamp
  and the app's name, and the neutral names of exported copies; SEC-1),
  `ReferenceTranscriptionReviewState` (operation-generation review and explicit audio-only policy),
  `VoiceClipTranscriber` (on-device transcription plus privacy-safe enrollment metadata), `GenerationPersistence`
  (async GRDB writes), `LanguageSelectionPresentation`, `VoiceDesignBriefCatalog`,
  `AppGenerationTimeline` + `MainThreadStallWatchdog` (telemetry), and
  `Sources/SharedSupport/Database/GenerationMigrations.swift`.
- **The live preview adapts to the speed of the device.** Both apps share one rule. The player measures how
  fast a take's audio arrives (`LivePreviewPace`) and compares what the text's forecast says is still to
  come with the audio it holds (`LivePreviewSupply`).
  - It starts when that audio lasts to the end of the take, with a margin. A device faster than real time
    therefore starts from its second or third chunk, and a slow one waits until playback and generation end
    together. No start waits for more than 12 seconds of audio.
  - The pace of the last take of the same mode stands in for the first chunks. It stays in memory only. A take that waits
    behind another one is timed when its chunks arrive.
  - A long take on a slow device still has to pause. While the audio cannot last, the player node gets it only up
    to the latest pause of the speech (`LivePreviewPauseFinder`, 120 ms below -42 dBFS), so playback stops
    there and not inside a word. At most 4 seconds stay back, and none once the stream has ended, a chunk is
    so late that the speech would break off, or the listener presses Play.
  - Only the timing of the preview changes. Every streamed frame plays once and in order, and the file is untouched.
- **The preview turns into the finished take in one card.** Both apps ask `StudioGenerationCoordinator.liveItem(shownBy:)`
  whether the live card stays. It does until the completed card takes its place, also when the player already holds the
  file and only the saving is left.
  - When the result arrives, its waveform and real length take over at once, while the preview still plays. The bar keeps
    its place and glides to the true one (`PlaybackProgressGlide`) instead of jumping or standing still.
  - A take heard to its end rests there, and Play starts it over.
- **The sound output starts in the background on the Mac.** `AVAudioEngine.start()` takes 0.1 to 0.25 seconds, and the
  window stood still for it in the middle of the preview's entrance.
  - With Auto-play on, a take's graph is made and its engine started when the take is submitted
    (`LiveStreamingPlaybackEngine.prepareGraph`). The take's first chunk takes it over. Otherwise the engine starts with Play, and a
    take that waits for the one before it starts its engine at its turn.
  - Nearly every call to an engine that is starting waits for it, so `AVLivePreviewAudioGraph` answers for it meanwhile.
  - The engine stops when the finished file takes over, and on the Mac also when a paused take is finished. Left running,
    it held the sound output and kept the Mac from sleeping.
  - The iPhone still starts it on the main actor, after the audio session is active.
- **`Sources/iOSSupport/`** is the iOS counterpart to macOS `Services/`: runtime helpers + model wrappers
  coordinating through the **App Group** container
  (`group.com.patricedery.vocello.shared`) and a `UserDefaults` suite, plus the pure ordering
  types the `@MainActor` iOS classes drive (`CriticalMemoryReliefExecutor`, the eight multiplatform
  policy files compiled once in `VocelloSharedPolicies`: `IOSGenerationOwnershipAuthority`,
  `RuntimeReleaseCoordinator`, `IOSBackgroundGenerationPolicy`, `SavedVoicesBusyRetryPolicy`,
  `StudioGenerationAttemptAuthority`, `AppNotifications`, `PendingVoiceCloningHandoff`, and
  `IOSSingleTakeGenerationExecutor`, and the thirteen pure iOS-only policy files compiled once in
  `VocelloiOSPolicies`, including `IOSModelDownloadCancellationSequence` and
  `IOSDeviceEligibilityPolicy`), which is what lets
  `Tests/VocelloiOSLogicTests` characterize them without an app host.
- macOS links `VocelloSharedPolicies` (so `IOSGenerationOwnershipAuthority`,
  `RuntimeReleaseCoordinator`, `AppNotifications`, `IOSSingleTakeGenerationExecutor`, and the other
  shared policies are no longer
  compiled by path into `QwenVoice`) and uses `Sources/Services/` plus the remaining shared
  `Sources/iOS/` and `Sources/iOSSupport/` files it compiles by path (`TTSEngineStore`, the
  diagnostics recorder, the History `DatabaseService` with `Generation`/`Voice`, the saved-voices
  view model, `StudioGenerationCoordinator`, the long-form project and
  the generation drafts — listed in `project.yml`); iOS links both `VocelloSharedPolicies` and
  `VocelloiOSPolicies` and uses `Sources/iOS/` + `iOSSupport/`. Plan
  `macos-ios-convergence-2026-09` completed on 2026-09-15.
- Both frontends persist the reviewed transcript source and separately confirmed reference
  language as `PreparedVoiceEnrollmentMetadata`. The legacy prepared-candidate command remains
  decode-compatible; metadata-bearing enrollment uses the `enrollmentMetadata` overload. That
  reference language describes conditioning only and cannot override explicit or target-text Auto
  output-language resolution.

---

## 10. Persistence & storage

**GRDB** (`history.sqlite`) via `Sources/iOSSupport/Services/DatabaseService.swift` (compiled into
both apps since 2026-09-15) and `Sources/SharedSupport/Database/GenerationMigrations.swift`. `generations`
table (current schema, after migrations `v1_create_generations` →
`v2_add_sortOrder` → `v3_drop_sortOrder` → `v4_index_generations_createdAt` →
`v5_add_long_form_project` → `v6_add_seed` → `v7_index_generations_audioPath` →
`v8_add_completion_receipt`):

| Column | Type | Notes |
| --- | --- | --- |
| `id` | integer | autoincrement PK |
| `text` | text | not null |
| `mode` | text | not null — `custom` / `design` / `clone` |
| `modelTier` | text | not null — `pro` |
| `voice` | text | speaker id (nullable) |
| `emotion` | text | delivery style (nullable) |
| `speed` | double | reserved/unused (nullable) |
| `audioPath` | text | not null — absolute filesystem path of the generated WAV (`AudioService.makeOutputPath`: `<outputs>/<mode>/<yyyyMMdd_HH-mm-ss-SSS>_Vocello.wav`, a long-form segment adding `_<UUID>`; earlier builds put the script's opening in place of `Vocello`); the outbox and enqueue state key records by it |
| `duration` | double | seconds (nullable) |
| `createdAt` | datetime | not null, default `CURRENT_TIMESTAMP` |
| `longFormProjectID` | text | owning long-form plan digest; NULL for ordinary takes (v5) |
| `longFormRole` | text | `segment` / `joined` within a project; NULL otherwise (v5) |
| `seed` | integer | the engine's effective sampling seed, UInt64 stored as its Int64 bit pattern; NULL for pre-v6 rows (v6, DP-15). Powers "Pin seed for new takes" in History: a pinned seed rides every subsequent request of that mode's draft, reproducing the take with identical settings |
| `completionReceipt` | text | nullable versioned JSON binding actual prepared request/sampling/model/reference identity to validated published-WAV digest, duration and completion; NULL for legacy rows and joined long-form outputs without a single synthesis request (v8) |

Indexes `idx_generations_createdAt` on `createdAt` and
`idx_generations_longFormProjectID` on `longFormProjectID`, and (v7) `idx_generations_audioPath` on `audioPath`. `DatabaseService`
uses a GRDB `DatabaseQueue` with async, off-main writes (`saveGenerationAsync`).

The versioned migrations remain immutable after shipping. Populated upgrade tests exercise
the old-schema path separately from fresh creation. One characterized v3 boundary remains:
rebuilding the table copies surviving row IDs but does not preserve a larger deleted
AUTOINCREMENT high-water mark (retained ID 41 / deleted ID 900 becomes sequence 41, next ID 42).
This is tracked separately from workflow migration; do not assume historical IDs remain globally
unused across that upgrade. See finding CW-05 of the historical
October 10, 2026 Codex workflow audit (in Git history).

**Locations** (release vs debug):

- macOS: `~/Library/Application Support/QwenVoice/` (debug: `QwenVoice-Debug/`).
- iOS: App Group `group.com.patricedery.vocello.shared/Vocello/`.

Layout under the root: `models/` (downloaded HF weights, staged in
`.qwenvoice-downloads/`), `outputs/{CustomVoice,VoiceDesign,Clones}/`,
`voices/`, private `voice-candidates/`, journaled `voice-transactions/`, `history.sqlite`, and
`cache/` (`prepared_audio`,
`imported_references`, `normalized_clone_refs`, `stream_sessions`). Full detail:
[`reference/privacy-storage.md`](reference/privacy-storage.md).

History storage fails closed. After atomic WAV publication, `GenerationPersistence` first writes a
schema-v1 sidecar under `history-outbox/`, then schedules an idempotent `audioPath`-bound SQLite
commit; only a successful database transaction removes the sidecar. Startup and every History open
reconcile retained entries. Both History screens read bounded pages (`GenerationHistoryPageQuery`,
500 entries, a long-form project counted once); sort, mode filter and search run in SQL over the whole
table, and a read takes the SQLite writer only while a long-form journal is pending (AUD-05).
The optional completion receipt travels inside the existing outbox and long-form segment journals;
legacy journals decode with it absent. Request receipt v3 records actual effective talker/subtalker
sampling, model runtime identity and separate content hashes for source and normalized reference.
It retains no raw prompt, reference path or transcript. The final WAV digest is captured from the
validated staging file before publication, so a later destination replacement cannot change this
take's receipt. Receipts support forensic correlation; hashes do not reconstruct unavailable inputs,
and unavailable application build identity remains unavailable.
Database open, migration, read, write, and delete failures are reduced
to typed privacy-safe classifications; an unavailable store never masquerades as empty History or
turns a destructive operation into a successful no-op. Both platforms expose a recovery banner:
macOS offers Retry, Reveal, and Export, while iOS offers Retry and system share/export. Clear-all
first persists a transaction containing database and pending-outbox paths, deletes SQLite rows,
then records that its rows are gone, removes outbox entries and hands requested WAVs to a durable
removal list before the transaction retires; an interrupted cleanup resumes before any pending
append can replay, and a resume past the row deletion never deletes rows again. A WAV that cannot
be removed, after a clear or a single-row delete, stays on that list: the user is told, the recovery
banner counts it, and every reconcile retries it, never while a row or a queued take still
references the path. An unreadable list is set aside unparsed and a fresh list starts (AUD-05); the
banner reports it under its own notice until Retry from that notice discards the set-aside lists,
which hold paths only, without deleting the audio they named (PA-30).

`DatabaseService.openQueue` also repairs moved-container absolute audio paths after schema
migration. It rewrites only when the old root is gone and the corresponding audio exists under
the current root; it preserves an unavailable custom macOS output volume. Outbox replay follows
the same shared `GenerationAudioPathRebase` rule. The October A2-01 restore defect therefore must
not be inferred from the absolute-path column alone.

```mermaid
flowchart LR
    W[Atomic final WAV] --> E[Durable outbox enqueue]
    E --> C[Idempotent GRDB commit]
    C -->|accepted| R[Retire outbox intent]
    E -->|write fails| U[Visible in-session recovery]
    C -->|database fails| P[Retain durable pending intent]
    P --> S[Startup / History-open reconcile]
    S --> C
    D[Clear / delete request] --> J[Persist bounded deletion journal]
    J --> Q[Delete selected rows]
    Q --> A[Durable pending audio removal]
    A -->|unreferenced and removable| F[Remove WAV / retire journal]
    A -->|removal fails| S
```

Long-form acceptance uses its separate journal so a joined take and segment supersession settle
together. The graph describes publication authority, not every callback: playback can precede
History acceptance, and an enqueue failure has no durable crash-recovery claim.

**`UserDefaults` keys**: `vocello.voiceCloningConsent.v1` (clone-consent acknowledgment owned by
Settings and also gated inline via the one-time `IOSVoiceCloningConsentSheet` /
`VoiceCloningConsentPolicy.gateInlineAction` added under `RF-73`; below the views
`AnyTTSEngineBackend` reads it through `VoiceCloningConsentPolicy`
on every clone generation and saved-voice enrollment and refuses both without it, while the CLI
records consent per invocation with `--confirm-consent`), `vocello.ios.interfaceLanguage` (the interface language, in `AppDefaults.store` on
macOS through `MacInterfaceLanguage`), `vocello.ios.studioDrafts.v1` (the iPhone Studio drafts,
saved whenever the scene leaves the foreground and restored at launch so a background termination
keeps the script; `IOSStudioDraftPersistence`, PA-21), per-mode variant choices (`QwenVoice.MacModelVariantPreference.<mode>`) and the
`QwenVoice.PreferSpeedEverywhere` lower-memory preference (`MacModelVariantResolution` still reads
both: explicit choice, then Speed when the preference is on, then the hardware recommendation; since
RF-59 each mode has one variant, so every order resolves to the same model and the app shows no
control for either key), and UI state
(`QwenVoice.LastSelectedSidebarItem`, `QwenVoice.LastVoiceCloningSavedVoiceID`). Debug mode is not
persisted — `DebugMode.isEnabled` reads `RuntimeDebugGate.isEnabled()` (internal-build capability
plus `QWENVOICE_DEBUG`); `scripts/runtime_security_contract.py` rejects any persisted debug toggle.

### Repository-local generated output

`config/build-output-policy.json` is the machine-readable owner and lifetime contract for native
repository output under `build/`. Local development has five persistent Xcode caches —
`build/cache/xcode/macos/` (`-Onone`), `build/cache/xcode/macos-optimized/` (optimized CLI and
XCUITest lanes), `build/cache/xcode/macos-enhanced-security/` (the arm64e Enhanced Security trial
CLI, `scripts/build.sh cli-enhanced-security`, never benchmarked), `build/cache/xcode/macos-tsan/`
(the TSan subset, blocking in push CI) and `build/cache/xcode/ios-device/` — plus one shared package checkout at
`build/cache/xcode/source-packages/`; every Xcode/SwiftPM command is serialized by the host-wide
native lock (`hostNativeLock`, outside the checkout so agent worktrees share it). The owned Qwen3 Core runtime uses its separate
policy-owned SwiftPM scratch cache and must not leave `.build` state in the source tree.

Private [replay builds](reference/development-workflow.md#private-replay-builds) use
two additional reusable slots under `build/cache/replay/`. Metal starts at committed
`HEAD` and MLX at the pinned 3.2.1 tag. They share a 5 GiB budget. Each new build
replaces the working products for its engine. Private patches, build receipts, study
inputs, outputs and recovery archives live separately under `build/private/qc/`.
Those files are ignored by Git and may be the only surviving copies.

Release, MobileBuildMCP (`build/scratch/derived-data/xcodebuildmcp/`), package-resolution, CI, and compile-safety DerivedData are isolated below
`build/scratch/`; no unregistered persistent cache is permitted. Validator-owned telemetry,
profiles, UI results, crash data, and UUID-matched current dSYMs live below `build/artifacts/`.
Signing, archives, exports, and packages live below `build/dist/` and are never removed by routine
or aggressive cache cleanup. The compatibility paths `build/Vocello.app`, `build/vocello` and
`build/vocello-enhanced-security` are symlinks to the canonical macOS cache products, not copied
binaries.

Every supported build records an atomic `last-build.json` provenance stamp with its producer,
scheme, configuration, destination, architecture, optimization, signing class, DerivedData, and
package store. Local macOS app, CLI, and relevant framework products are arm64-only, apart from
the arm64e Enhanced Security trial CLI. Preserved
dSYMs are accepted only when their Mach-O UUIDs match the current app or iOS product.
Use `scripts/dev.sh storage` for APFS accounting and `python3 scripts/build_output_policy.py status`
for ownership. The [storage guide](reference/privacy-storage.md#repository-build-output)
contains the generated retention table and [cleanup procedure](reference/privacy-storage.md#safe-cleanup-and-recovery).
The website has an independent Vite lifecycle: `website/dist/` is website-owned deployment output,
not a native DerivedData, evidence, symbol, or distribution path in the build-output manifest.

The same manifest owns lifecycle rules below artifact roots and minimum free-space floors for heavy
lanes. UI retention keeps the latest passing result per platform, lane and focused scenario (a
focused smoke pass never supersedes the full lane's), preserves matching benchmark
publication-repair evidence, compacts resolved failures and unrepairable unpublished runs, and
includes the opt-in model-download lane; a preinstalled-candidate smoke is never pruned. Failed Instruments traces remain explicit diagnostics:
the status inventory reports them separately and only `--compact-profile-failure RUN_ID` (or a
newer profile of the same platform/kind) may remove their raw trace. Persistent caches can be
reclaimed independently with `--cache macos|macos-optimized|macos-tsan|ios|packages|runtime|all`;
ordinary successful builds never
run a global cleanup as a side effect. Leftover confirmation cache roots of the retired v1 delivery
analysis go only through `--prune-confirmation-caches`, while the host analysis lock is free (the
retired v1 audio QC data goes through `--qc-v1`).

---

## 11. Model management & contract

The contract — `Sources/Resources/qwenvoice_contract.json` — is the canonical
schema. It defines `defaultSpeaker`, `speakers` (+ `speakerMetadata`), and a
`models[]` array. Each model entry carries: `id`, `name`, `tier`, `mode`,
`folder`, `huggingFaceRepo`, `huggingFaceRevision`, `artifactVersion`, `iosDownloadEligible`,
`estimatedDownloadBytes`, `outputSubfolder`, `requiredRelativePaths[]`, `qwen3Capabilities`,
`retiredFolders[]` (the 3.0 Speed and Quality folders the model replaced) and `variants[]`. Since
RF-59 each model has one variant, the hybrid, with id and kind `speed` on both platforms.

The generated cross-platform artifact contract is
`Sources/Resources/qwenvoice_production_model_catalog.json`, governed by
`config/model-catalog-schema-v2.json` and exact evidence in the bundled iPhone catalog
`Sources/Resources/qwenvoice_ios_model_catalog.json`, which holds the receipts of the three hybrid
artifacts both platforms ship; `config/model-artifact-receipts.json` holds Mac-only receipts and is
empty. It is **complete**: all three artifacts, one per mode, have exact pinned revisions, file
sizes, and SHA-256 digests for every required file.
No missing identity may be inferred or fabricated. Schema v2 identifies the identical
`speech_tokenizer` component shared by all three artifacts using separate content and compatibility
identities plus ordered source artifacts. macOS, CLI, and iOS all resolve an `ArtifactDeliveryPlan`:
an already verified component store omits those exact bytes from the network, while a new install
publishes immutable content-addressed blobs and presents ordinary regular files in the model folder
as hard links. Legacy schema-v1 catalog documents remain read-compatible. Deterministic
`python3 scripts/model_catalog_contract.py validate --require-complete` proves catalog integrity,
while resolving a schema-v2 delivery plan now authenticates every catalog file in an existing
installation and automatically migrates or repairs its shared-component presentation. A failed
local authentication contributes no reusable bytes and leaves the downloader to repair from the
network. Live validation passed on 2026-07-23 for the artifacts of that time, six on macOS and
the three iOS Speed ones (`sharedComponentStorage` in `config/runtime-refactor-contract.json`);
static validation and local reconciliation do not by themselves re-prove it after a catalog change.

The shipped model ids:

| Model ID | Variant-scoped ID | Mode | Repository (mixed precision) |
| --- | --- | --- | --- |
| `pro_custom` | `pro_custom_speed` | Built-in Voice | `PowerBeef02/Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn` |
| `pro_design` | `pro_design_speed` | Voice Design | `PowerBeef02/Qwen3-TTS-12Hz-1.7B-VoiceDesign-hybrid-attn` |
| `pro_clone` | `pro_clone_speed` | Voice Cloning | `PowerBeef02/Qwen3-TTS-12Hz-1.7B-Base-hybrid-attn` |

The exact pinned revisions and file digests live in
`Sources/Resources/qwenvoice_ios_model_catalog.json`, from which the production catalog is generated
(`scripts/model_catalog_contract.py`); [`model-delivery.md`](reference/model-delivery.md) owns the
bytes, digests and artifact history, and [`hybrid-model.md`](reference/hybrid-model.md) the recipe.

`ContractBackedModelRegistry` loads the contract and is expanded per-platform
(`expandedForPlatform(_:deviceClass:includeBaseAliases:)`). Built-in speakers:
`aiden`, `ryan`, `vivian`, `serena`, `uncle_fu`, `dylan`, `eric`, `ono_anna`,
`sohee`.

**iOS** also bundles `qwenvoice_ios_model_catalog.json` (an iOS-eligible subset,
served at bundle://vocello/ios/catalog/v1/models.json, set from `project.yml`'s
`QVOICE_IOS_DEFAULT_MODEL_CATALOG_URL` into the iOS `Info.plist` key `QVoiceModelCatalogURL`) and `voice-previews/` (24 kHz mono Int16
WAVs named by speaker id, played by `IOSVoicePreviewPlayer`).

**Download** (`Sources/QwenVoiceCore/HuggingFaceDownloader.swift`): consume the catalog's exact
pinned file descriptors, stage, verify exact size plus **CryptoKit SHA-256**, atomically swap the directory, and
persist `.qwenvoice-model-integrity.json`. A verified-artifact receipt avoids a second full-file
hash in the same process; a relaunch rehashes staged data once before reuse. macOS and CLI own
terminal foreground-session teardown. iPhone owns one bundle-aware background session for the app
lifetime, an atomic schema-v2 ledger, exact task adoption, durable delegate staging, and UIKit
completion deferral until postprocessing is durable. Explicit Cancel discards staging; Retry keeps
verified files. Only an explicit Cancel records a cancellation: a failed file stops its siblings and
the run reports that failure, shown with Retry (E-02). Typed transient retries cover connection loss and HTTP 408/429/5xx, while permanent
failures remain terminal. Shared URLSession callbacks use a serial delegate queue; durable file
staging is sequenced before terminal continuation, and cumulative progress is bounded per task while
the exact final byte count is always delivered.
TLS certificate and trust, filesystem and configuration errors fail without retry; a failed TLS
handshake (`-1200`), a bad or empty response and a disconnected background session retry within
the same bound (NET-3). Compact local diagnostics are capped at 200
records and 5 MB and contain no raw URLs or absolute paths. Downloads come from Hugging Face over
HTTPS; **no cloud inference**. iOS catalog validation: `scripts/check_ios_catalog.sh`. Headless
install: `vocello models install <id>` (CLI) or the app Settings UI. Full lifecycle and storage
contract: [`reference/model-delivery.md`](reference/model-delivery.md).

**macOS test fixtures:** UI smoke and bench lanes with `QWENVOICE_DEBUG=1` read
`QwenVoice-Debug/models`; the test driver symlinks that path to the canonical
`QwenVoice/models` store. See [`reference/testing-runbook.md`](reference/testing-runbook.md)
"Model readiness"
and [`scripts/lib/test_models.sh`](../scripts/lib/test_models.sh).

The app-lifetime coordinator's background orchestration remains a coverage boundary.
`restoreInFlightDownloadsIfNeeded` migrates/reconciles the ledger and applies each request's pure
`restoreAction` (tested in `ModelDownloadLifecycleTests`): it discards durable cancelled requests,
recognizes installed files, requeues interrupted live requests, and keeps failed ones failed, with
their staging, for an explicit Retry (NET-1). Its concrete
background URLSession, `IOSModelDeliveryBackgroundEventRelay`, and AppPaths wiring are not
compiled into app-host-free deterministic tests. Pure cancellation, ledger, downloader, and
integrity tests cover their own owners; they do not jointly prove coordinator restoration,
task adoption, progress fencing, or durable UIKit completion. The explicit physical-iPhone
`ui_test.sh ios model-download` lane exercises the app path and remains opt-in.

---

## 12. Telemetry

Telemetry is **off in production** and on only when `TelemetryGate.isEnabled` —
resolved from `QWENVOICE_DEBUG` (1/true/on/yes) or
`QWENVOICE_NATIVE_TELEMETRY_MODE` in the engine's own process (the engine is in-process on every
host; `vocello bench` sets its mode through `TelemetryGate.applyHandshakeMode`), never persisted.
An explicit `QWENVOICE_NATIVE_TELEMETRY_MODE=off` or a latched off mode wins over `QWENVOICE_DEBUG`,
which also unlocks the registered runtime overrides. All diagnostic writers respect
`TelemetryGate.resolvedEnabled`, and the engine builds its recorder and writes rows only through
`NativeTelemetryWorkPlan` — when the gate is off, no JSONL is appended.

Environment-variable ownership is explicit. `config/runtime-debug-knobs.json` registers every
supported key and classifies production-affecting overrides, bounded observability, and
test-target-only device diagnostics. Production-affecting values are read only through
`RuntimeDebugGate` and require both the `VOCELLO_INTERNAL_DIAGNOSTICS` compile capability and
`QWENVOICE_DEBUG`; distribution routes omit the capability. Under Guideline 2.5.19 (`RF-73`),
shipping iOS builds additionally compile out dormant device/perf runners and residual
diagnostics/bench harness symbols (`#if !os(iOS) || QVOICE_DEVICE_DIAGNOSTICS`) and all `QVOICE_*`
and `QWENVOICE_*` environment-variable reads/literals across `RuntimeDebugGate`, `TelemetryGate`,
`Sources/iOS*`, `Sources/QwenVoiceCore`, and `Packages/VocelloQwen3Core` (enforced by
`PROHIBITED_RELEASE_STRING_PATTERNS` in `scripts/verify_ios_release_artifacts.py`). The owned package cannot see the
host compile condition. For reference-primed CLI codec replay, the host passes
`RuntimeDebugGate.internalDiagnosticsAvailable` to `VocelloQwen3CloneReference.conditionedSamples`.
The package gate checks it before reading the reference-edge override. During live synthesis
`Metal4GenerationBridge.ReferenceParityOptions` resolves the same setting through the host
gate and passes the trim policy to the Metal actor. The compatibility load behavior defaults to
false and has no product caller. Bounded observability remains
separately classified, and telemetry records active override key names plus a digest of their
values without retaining those values. Likewise,
`config/concurrency-safety.json` is the authoritative inventory and justification for owned
`@unchecked Sendable` and other unsafe concurrency declarations; unregistered exceptions fail
`scripts/runtime_security_contract.py`. Registry schema v2 also requires a current review date and
substantive removal condition for every exception and caps unreviewed growth of `@unchecked
Sendable` and `nonisolated(unsafe)` declarations at its `budget`. The CPU-focused
ThreadSanitizer subset is owned by `config/tsan-policy.json`; it covers the deterministic core
while Metal 4 runtime execution stays in its single-owner deterministic suite (the injectable XPC
transport bundle left with the XPC service on 2026-09-15). Since 2026-09-14 it blocks push CI (`macos-tsan` inside `CI required`) after three
consecutive clean nightly runs and a recorded maintainer decision; the nightly keeps a cold run.

Records are written by the `GenerationTelemetryJSONLSink` actor as JSONL under
`…/QwenVoice[-Debug]/diagnostics/`:

- `app/generations.jsonl`
- `engine/generations.jsonl`
- `generations-merged.jsonl` (merged by `Sources/Services/GenerationTelemetryMerger.swift`)
- `*/native-events.jsonl` (chunk gaps, warm-admission — gated)
- `<documents>/generation-failures.jsonl` (`GenerationFailureDiagnosticLogger` — gated,
  privacy-reduced schema v3 with schema-v2 decoding, capped at 200 entries and 256 KiB)

`GenerationTelemetryRecord` schema v8 remains the shipping and publishable versioned Codable
record keyed by `generationID`
with `layer { engine, engineService, app, merged }`. New validation consumes typed
`FrontendGenerationMetrics`, `EngineTransportMetrics`, `BackendGenerationMetrics`, and
`GenerationOutputMetrics`, plus typed model/runtime identity. The generation sampler starts before
model preparation, adds lifecycle boundary samples to its device-tiered cadence (250 ms on 8/16 GB Macs and iPhone, the floor tiers 500 ms before 2026-09-25; 100 ms on high-memory Macs), and reports capture time,
lateness, effective interval, drift, resource deltas, and safe run context. Frontend timing calls
playback what it can prove—**scheduled**, not acoustically audible—and reports sampled delayed-heartbeat
counts with coverage plus typed playback queue, continuity, and underrun health. The legacy timing/counter/note dictionaries remain serialization compatibility
output and v1–v7 rows still decode. Engine rows also stamp free-form provenance notes:
script identity (`promptChars`/`promptDigest` — the script text only, never the delivery
instruction), the resolved language hint, sampling seed evidence, the bench `delivery`
cell stamp, and — for any instructed take — the delivery-instruction receipt
(`instructChars`/`instructDigest`) that the delivery bench verifies fail-closed against
the bench manifest's instruction echo
([`docs/reference/telemetry-and-benchmarking.md`](reference/telemetry-and-benchmarking.md#46-delivery--prosody-cells) §4.6). Transport metrics describe older out-of-process
records. For the current bridge, check `notes.inferenceBackend`, the `metal4_*_ms` timing
fields, codec frame and chunk counts, atomic output and Fast QC (v10). The signal analysis
distinguishes pre-limiter instability from persisted-WAV output.
Schema v8 adds absolute-uptime sample alignment, independent
memory/thread/headroom/Metal capture success and coverage, total-RAM/implied-process-limit context,
start/end/delta/peak memory fields, aligned extrema snapshots, and explicit app/engine lifecycle
boundaries. Publishable benchmark-evidence v2 binds exact verbose sidecars under memory contract v2
and rejects an unobserved sampler gap above the bound in `config/memory-qualification-policy.json`,
capture failures, critical
pressure, memory warnings/exits, `hardTrim`, and `fullUnload`; each take publishes its sampled
peaks’ deltas against the observed allocator peak and any sampled kernel-ledger high-water mark. One
process has one memory series: the in-process macOS app and engine samplers merge by uptime and are
never summed.
Older telemetry remains decodable but cannot enter memory-qualified trends.
No telemetry persists raw script, transcript, path, or voice description. The generation-failure
log stores only an allowlisted error code/classification, lifecycle stage, known model identifier,
mode, text length, streaming flag, and timestamp; reflected errors, localized messages, stack
symbols, URLs, and arbitrary metadata are never written.
Aggregate with `scripts/summarize_generation_telemetry.py`; UI-driven tests join matching typed
records by `generationID` before accepting a take.
Logs are budget-capped (`QWENVOICE_DIAGNOSTICS_MAX_MB`, default ~8 MB, pruned
oldest-first); raw `*.jsonl` is gitignored; committed summaries must be ≤256 KB.

`GenerationStreamingTelemetryV9` and its sidecars describe the earlier convergence contract.
`Metal4GenerationBridge` currently passes `nil` for `streamingTelemetryV9` and
`engineIntrospection` on engine rows. Inspect actual field coverage. The
[telemetry guide](reference/telemetry-and-benchmarking.md#66-decode-breakdown-timingsms)
distinguishes Metal timings and chunk arrivals from legacy placeholders. The v8 envelope
and benchmark-evidence v2 remain the inputs for the validator, merger, summarizer and
publisher.

Published benchmark records follow one rule set. Generation records publish as benchmark
history schema v3 (every take carries the quality-registry identity) and `ui-perf` records as v2;
v1 and pre-cutover records stay valid, read-only history; since 2026-09-12 `rtf` is the
standard real-time factor (synthesis wall ÷ audio, lower is faster), every new record declares
`run.rtfDefinition`, the old inverted figure is published as `decodeSpeedupX`, and legacy records
are never rewritten or compared under the new key. `toolchain.optimization` comes from the
`last-build.json` receipt bound to the executable digest (`scripts/lib/build_provenance.py`), never
from a literal.

Retained-memory qualification is separate from Instruments profiling. The versioned
`retained-memory-v1` policy runs fixed Custom→Design→Clone Speed/medium sequences and limits
within-mode first-to-last retained-take physical-footprint growth to 5% of physical RAM; the same run
reports `retained-memory-v2`, within-mode growth of the end-of-take active allocator bytes, which gates only
on a platform whose per-mode bounds a consented run has calibrated (the policy records which).
Successful lanes
publish `memory-qualification`; `profile --kind memory` records an exact-PID CPU sampler (Time
Profiler on the Mac since 2026-09-26, CPU Profiler on the iPhone), Allocations, VM Tracker, and
signposts, and `profile --kind metal` records `Metal System Trace` + `os_signpost` (keeping raw
traces by default like `memory`, whereas `cpu` and `witness` discard them unless `--keep-trace` is
passed). iOS and macOS MetricKit daily aggregates are bounded, local-only field
diagnostics and are never attributed to a benchmark take.

---

## 13. Security, entitlements & platform restrictions

**macOS** (`Sources/QwenVoice.entitlements`):
- App sandbox **disabled** (`com.apple.security.app-sandbox = false`), `device.audio-input = true` (microphone).
- Both legacy hardened-runtime CS exceptions (`allow-unsigned-executable-memory`, `disable-library-validation`) and inert sandbox-only `files.user-selected.read-write` were removed in 3.2.1 (`BKL-92`) after Developer ID hardened-runtime verification across MLX 0.32.3 and Sparkle 2.10.0.
- The [entitlement policy](../config/macos-entitlement-policy.json) records both MLX dependencies as absent in 4.0. See the [runtime decision](decisions/runtime-hardening-and-trust-boundary.md).
- Release uses hardened runtime with library validation enabled + Developer ID signing/notarization; local dev auto-signs with an Apple Development identity so TCC grants survive rebuilds.

**iOS** (`Sources/iOS/VocelloiOS.entitlements`):
- App Group shared container.
- `com.apple.developer.kernel.increased-memory-limit` — raises the Jetsam ceiling for model load.

**Info.plist usage descriptions**: `NSMicrophoneUsageDescription` (reference
clip recording), `NSSpeechRecognitionUsageDescription` (on-device transcript
auto-fill; `requiresOnDeviceRecognition` only, nothing leaves the device; macOS
requires Siri enabled). `ITSAppUsesNonExemptEncryption = false`.

All generation, recording, transcription, and model storage happen locally.
`Sources/PrivacyInfo.xcprivacy` declares no tracking and no collected data types.

Repository supply-chain and publication controls are also security boundaries. External GitHub
Actions are pinned by full SHA through `config/toolchain.json`; CodeQL and npm advisory analysis
run weekly and on the exact tagged commit inside the release workflow, while push CI runs the
deterministic website/native checks. `Security required` is the stable security aggregate. Direct
administrator development on `main` remains an explicit workflow residual, so release authority
begins only when `scripts/release_source_authority.py` proves a GitHub-verified annotated tag,
containment in `origin/main`, a successful latest `CI required` run of a push to main on the tagged
commit, and the release workflow's own Security job on that same commit; every later job builds the
authorized commit, not the tag ref. Promotion runs from the tag under the reviewer-gated `release`
environment and publishes only a draft whose assets are exactly the evidence's, whose DMGs carry
`release.yml` attestations for that tag and commit, and whose evidence names the checked-out source.
Release candidates produce SPDX and
CycloneDX SBOMs, checksums, provenance/attestation, the Sparkle `appcast.xml` (the stapled DMG's
EdDSA signature and the feed's own embedded signature, both verified against the app's
`SUPublicEDKey` before the feed is written; the code nested in Sparkle.framework is re-signed
inside-out and its XPC services removed, see `docs/reference/macos-release-qa.md`), and a validated
`config/release-evidence-contract.json` evidence set before a draft Release is created. The emitted
schema-v2 `release-evidence.json` binds the clean tracked-and-untracked source identity, required
input digests, and a hashed `release-verification.json` bundle. Every required-step manifest must
come from the managed release subprocess in the same invocation, use the contract-bound command
identity for that step, match the source identity, and complete inside the six-hour freshness
window; a substituted command, prewritten PASS file, or partial manifest is never accepted. The
iOS candidate first binds the deterministic macOS gate and generic iOS device-SDK compile as its
managed `platform-readiness` step. It then binds a privacy-safe schema-v2 archive/IPA verification summary that
proves bundle version/build, bundle identifier, arm64 UUID and signature-normalized code continuity,
root privacy-manifest identity, App Group and increased-memory entitlements, locally trusted and
profile-authorized signing, and team/App ID prefix consistency. Only the exported IPA must carry an App Store profile,
Apple Distribution signature, and no `get-task-allow`; valid two-phase development-signed archives
remain accepted.
The macOS candidate runs in three jobs: `package` builds third-party code with a read-only token and
the Apple signing secrets, `sparkle-feed` holds the Sparkle key on a fresh runner that builds nothing,
and `draft-release`, the only job with `contents: write`, holds no secret; each later job checks the
DMG against the digest `package` recorded.
Draft assets are downloaded and digest-verified before publication, which remains the final transaction. See
[`SECURITY.md`](../SECURITY.md), `.github/workflows/security.yml`, and
[`reference/macos-release-qa.md`](reference/macos-release-qa.md).

---

## 14. Apple frameworks used

Most-frequent imports across `Sources/**/*.swift`:

| Framework | Usage |
| --- | --- |
| Foundation | Base types, JSON, files, processes. |
| SwiftUI | macOS + iOS UI. |
| AppKit / UIKit | Platform-specific UI. |
| AVFoundation | Audio playback, recording, PCM/WAV. |
| Combine | `ObservableObject` publishers and the store's `snapshotChanges` stream. |
| Observation | `@Observable` state. |
| Speech | On-device recognition for clone transcripts. |
| NaturalLanguage | Language detection. |
| CryptoKit | SHA-256 download integrity. |
| Metal | Native Metal 4 GPU compute (`VocelloMetal4Core` + `VocelloMetal4Shaders`). |
| CoreMedia / Accelerate | Media timing/types, DSP. |
| UniformTypeIdentifiers | File-type handling. |
| OSLog / os | Logging + signposts. |

---

## 15. Key design decisions

- **No Python or C++ ML backend** — everything runs natively in Swift 6 + Metal 4 (`VocelloMetal4Core`).
- **No bundled weights** — models download on demand from Hugging Face.
- **Single shippable config** — `Release` only; debug is runtime-gated (`DebugMode`), not compiled.
- **Engine in-process on every host** (macOS since 2026-09-15; the XPC service's crash isolation and retirement were traded for one architecture; iOS ExtensionKit removed over Jetsam caps).
- **Local-first / privacy-first** — scripts, history, recordings, and generated audio stay on-device unless exported.

---

## 16. Glossary

| Term | Meaning |
| --- | --- |
| `TTSEngine` | `@MainActor ObservableObject` protocol — the engine abstraction (`Sources/QwenVoiceCore/TTSEngine.swift`). |
| `MLXTTSEngine` | The single concrete `TTSEngine` host coordinator (compatibility name kept), backed by `Metal4GenerationBridge` and `Metal4SpeechEngineActor`. |
| `Metal4SpeechEngineActor` | Serial-GPU-queue Swift 6 actor owning `Metal4Runtime`, the synthesizer, `MTLResidencySet` hibernation/wake, clone-prompt LRU, and the watermark generator. |
| `ExactSynthesizer` | The engine of both apps and the CLI, which gives the samples of shipped 3.2.1 ([exact path](#exact-321-path)). |
| `VocelloMetal4Core` | Zero-dependency Swift 6 + Metal 4 Qwen3-TTS package (`Packages/VocelloMetal4Core`) implementing Talker, Code Predictor, Mimi 12 Hz codec, ECAPA-TDNN speaker encoder, and AudioSeal watermarking. |
| `TTSEngineStore` | Observable engine facade over the in-process engine (`Sources/iOS`, compiled into both apps). |
| `NativeRuntimeFactory` | Builds the whole core (registry, asset store, audio prep, engine) from a contract + paths root. |
| `NativeEngineRuntime` | Compatibility and injected load, prewarm and conditioning path. |
| `VocelloQwen3Engine` | Compatibility contract actor for classified sessions and operation leases. Model loading belongs to the Metal actor. |
| `GenerationOutputAdapter` | Compatibility choreography. Its source file also contains the incremental WAV writer used by Metal 4. |
| `NativeMemoryPolicyResolver` | Device tier, clone capacity, idle delay, streaming cadence and allocator snapshots. |
| `ActiveGenerationCoordinator` | Owns one in-process generation and waits for a typed cancellation terminal barrier before releasing it. |
| `GenerationScopedEventRouter` | Owns the bounded suspending frontend-event router and measures accepted, terminated, or unobserved sends. |
| `RuntimeDebugGate` | Requires a repository-owned internal build capability plus `QWENVOICE_DEBUG` for behavior-changing overrides; records privacy-safe override provenance in generation telemetry. |
| `ContractBackedModelRegistry` | Loads `qwenvoice_contract.json` and expands it per platform. |
| `GenerationRequest` / `Payload` | The generation ask + its mode-specific payload (custom/design/clone). |
| `CloneReference` | Reference audio + typed conditioning mode (`transcriptBacked` or genuine audio-only `xVectorOnly`) + optional prepared voice identity. |
| `UnsafeSpeechGenerationModel` | `Sendable` pairing of the runtime actor with immutable post-load facts; no model handle, no SPI. |

---

## 17. Related documents

- [`development-progress.md`](development-progress.md) — active checkpoint: deterministic development status, the completed XCUITest stack, and the agent resume route.
- [`CLAUDE.md`](../CLAUDE.md) — repo operating instructions and links to native/tooling safeguards.
- [`reference/development-workflow.md`](reference/development-workflow.md) — the current local loop, commit lint, CI routing, agents and tool routing.
- [`audits/2026-10-16-engine-runtime-audit.md`](audits/2026-10-16-engine-runtime-audit.md) — historical 3.x runtime audit.
- [`README.md`](../README.md) — product overview + install.
- [`PRODUCT.md`](../PRODUCT.md) — product/brand guidance.
- Per-subsystem deep-dives in `docs/reference/`:
  [`mlx-guide.md`](reference/mlx-guide.md) (3.x history),
  [`qwen3-tts-guide.md`](reference/qwen3-tts-guide.md),
  [`mimi-codec-guide.md`](reference/mimi-codec-guide.md),
  [`performance-guide.md`](reference/performance-guide.md) (Swift and Metal),
  [`ios-engine-optimization.md`](reference/ios-engine-optimization.md) (historical record),
  [`telemetry-and-benchmarking.md`](reference/telemetry-and-benchmarking.md),
  [`cli.md`](reference/cli.md),
  [`macos-release-qa.md`](reference/macos-release-qa.md),
  [`ios-device-testing.md`](reference/ios-device-testing.md),
  [`testing-runbook.md`](reference/testing-runbook.md),
  [`ios-app-guide.md`](reference/ios-app-guide.md),
  [`privacy-storage.md`](reference/privacy-storage.md),
  [`macos-app-guide.md`](reference/macos-app-guide.md) (including permissions),
  [`qwen3-core-maintenance.md`](reference/qwen3-core-maintenance.md).

## 18. Website and developer tooling boundaries

The website is a separate React/Vite surface with SSR/prerender output; it imports public product
facts and sample metadata rather than the native engine. [`website/package.json`](../website/package.json)
sequences source/copy contracts, Node tests and rendered-contract checks, a production build, and
Playwright browser smoke. Native compilation cannot validate web rendering or audio controls;
website inputs outside `website/` must still select the web CI lane.

[`scripts/dev.sh`](../scripts/dev.sh) routes local checks. [Claude Code setup](reference/development-workflow.md#claude-code-setup-and-tool-routing)
covers the hooks, skills and reviewers under `.claude/`, which call the same repository scripts. Optional tools can inspect retained logs and traces. Repository scripts
own build provenance, native serialization, measurement checks and release evidence.

Choose verification with [`reference/development-workflow.md`](reference/development-workflow.md)
and [`reference/testing-runbook.md`](reference/testing-runbook.md): helper-level
deterministic tests, compile-only bundles, explicit native UI/device execution, and measured model
lanes answer different questions (the historical October 2026 workflow audits and coverage map in Git
history record the same split). A successful build or passing schema test never implies background
delivery, audible playback, or benchmark qualification.
