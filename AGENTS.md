# AGENTS.md

Codex implements, verifies and integrates on local `main`. Run the smallest meaningful checks,
fix failures and commit scoped changes. Pushes need an explicit request, including queued commits.
Preserve unrelated edits and prior commits. Stage explicit paths. Never stash or broadly stage.

## Start here

1. Read [Codex setup and tool routing](docs/reference/development-workflow.md#codex-setup-and-tool-routing)
   and the [current checkpoint](docs/development-progress.md#resume-now). The Codex
   `SessionStart` hook supplies context when active. Without it run `git status --short --branch`,
   `git rev-parse HEAD`, `git worktree list`, `scripts/dev.sh status` and
   `python3 scripts/roadmap.py status`. Check `scripts/dev.sh doctor --json` for prerequisites.
   Verify hook trust and live connectors separately.
2. In Codex open the applicable rules explicitly. Antigravity uses `.agents/plugins/vocello/rules/`.
   Read [native engineering](docs/reference/native-engineering.md)
   for Swift, Metal, Xcode and runtime changes, [tooling and evidence](docs/reference/tooling-and-evidence.md)
   for contracts, scripts, CI, agents and measurements, and [website/AGENTS.md](website/AGENTS.md)
   for the site. See the [documentation index](docs/INDEX.md).
3. Inspect code, tests and contracts. For engine work see [architecture](docs/ARCHITECTURE.md),
   [Qwen3 1.7B](docs/reference/qwen3-tts-guide.md) and [performance](docs/reference/performance-guide.md).
   Use relevant Axiom or Metal skills. `docs/reference/mlx-guide.md` and `swift-mlx*` cover 3.x only.
   Offline Python QC has its own dependencies.
4. Verify, review the diff and run `scripts/hooks/commit_lint.sh --staged`
   before committing. Substantive Swift requires a read-only `vocello-swift-review` and
   `--trailer 'Reviewed-by: vocello-swift-review'` after the review. Give hooks, security,
   persistence and release edits focused review.
5. Report the commit, checks, evidence and limits. Update the roadmap and checkpoint on status
   changes. Keep one work ledger.

## Codex in this checkout

- Follow session delegation rules. The lead edits serially. Shared reviewers stay read-only.
  `.codex/config.toml` allows three additional threads. The profiles in `.codex/agents/`
  cover Swift review and retained XCTest evidence.
- `.codex/hooks.json` routes lifecycle and tool events through `scripts/hooks/codex_hook.py`.
  The hook can deny forbidden actions. An approval notice does **not** pause the tool.
  Check authorization first. All boundaries below apply even without hooks.
- `.agents/skills/` exposes seven shared skills plus
  [`vocello-workflows`](.agents/skills/vocello-workflows/SKILL.md). If discovery fails,
  open the relevant `SKILL.md`. Python workflows in `.agents/workflows/` require Antigravity.
- Before a measured, model or device lane, check the live agent list and
  `python3 scripts/active_workers.py status`. Join all workers and confirm no other host session
  is active. Resolve unknown ownership before declaring `QVOICE_LEAD_ONLY=1`. A restricted
  process listing cannot prove the host is idle. Poll the same command through completion.
- Repository scripts own build, test and evidence results. Use Axiom and Sosumi for Apple
  references, MemoryDetective and Axiom for retained traces, MobileBuildMCP only for discovery
  and coverage. No Simulator, LLDB, UI or independent build route through these tools.
  Use Context7 for library references. Connector access grants no publication authority.

## Product and authority

Vocello runs Qwen3-TTS on device in the macOS app, iOS app and `vocello` CLI. It ships
without model weights or cloud inference. The website uses React and Vite.

- **Public stable** is `3.2.1` for Mac, CLI and the iOS App Store. The last recorded iOS rollout
  covers 174 territories including the EU-27. Keep public links and release claims on the
  stable version until the public facts change.
- **Development on `main`** is qualifying unpublished `4.0.0` build `37` under `R400-09`.
  Prior device results apply only to their commits. MLX and Metal 4 audio parity remains open.
  Follow the [inference steps](docs/reference/metal4-mlx-audio-comparison.md#inference-engineering-under-r400-09).
  MLX stays test-only. Defer QC expansion.
  Routine iOS validation compiles against the device SDK. Device and iOS UI tests require a paired
  physical iPhone. The iOS app targets iPhone (`TARGETED_DEVICE_FAMILY=1`) and admits
  eligible 8 GB+ iPads in portrait compatibility mode.

Resolve conflicts in this order. `Sources/` and `Packages/` → `project.yml` → `config/` contracts
→ `scripts/` → CI → this file and reference rules → other prose. Fix conflicting active prose.
`config/public-product-facts.json` owns public release claims and `project.yml` owns the build
version. `config/roadmap.json` and `config/roadmap-archive.json` own work (`roadmap.py set|note|close` validates/renders
`docs/ROADMAP.md`). `docs/ARCHITECTURE.md` traces ownership and lifecycles.

## Architecture

- **Build.** See [the 16 targets](docs/ARCHITECTURE.md) and `project.yml`.
  Use Release, macOS/iOS 26.0, Swift 6, strict memory safety,
  `NonisolatedNonsendingByDefault`, `InferIsolatedConformances`, `MemberImportVisibility`
  and warnings-as-errors except in `VocelloiOSPurchaseUITests`.
- **Layering:** `QwenVoiceBackendCore` ← `QwenVoiceCore` ← {`VocelloSharedPolicies`,
  `VocelloiOSPolicies`} ← hosts (`VocelloiOSPolicies` links only `VocelloiOS`, `VocelloCoreTests`,
  `VocelloiOSLogicTests`, zero link on macOS/CLI; `VocelloDesktopCore` ← `VocelloCLICore` ← CLI).
  Wire the shared engine through the host bootstraps (`MacEngineBootstrap`, `IOSAppBootstrap.swift` /
  `QVoiceiOSApp.makeBackend`, `CLIRuntime`) calling `NativeRuntimeFactory.make`. Never reintroduce a
  separate engine process.
- **Generation flow.** For a Studio single take, follow `StudioGenerationCoordinator` →
  `IOSSingleTakeGenerationExecutor` → `TTSEngineStore.generate` → `MLXTTSEngine` →
  `Metal4GenerationBridge` → `Metal4SpeechEngineActor` (dedicated serial executor) →
  `Metal4Qwen3Synthesizer`. The bridge limits ordered PCM, stages a WAV, applies AudioSeal
  (`0x56C0`) and `LIST`/`INFO` provenance, runs Fast QC and checks cancellation before atomic
  publication. App persistence uses the outbox and GRDB. The CLI uses `DesktopEngineHost`
  and `TTSEngineStore`. `bench` drives `MLXTTSEngine` directly. Use one slot everywhere.
  Stream each section. Respect explicit opt-outs. Prioritize iOS accuracy, speed and memory.
  See [tokenizer reuse and Mac Clone watermark lifetime](docs/ARCHITECTURE.md#44-synthesis-pipeline).
- **Owned packages:** `Packages/VocelloMetal4Core` is the pure Swift 6 + Metal 4 Qwen3-TTS engine
  (28-layer hybrid Q8/Q4 Talker, 5-layer 15-pass Code Predictor, 12 Hz Mimi encoder/decoder,
  ECAPA-TDNN speaker encoder, AudioSeal watermark generator, `MAP_SHARED` `MappedSafetensors`,
  `B=1..4` batched decode, zero external dependencies) paired with
  `VocelloMetal4Shaders.bundle/default.metallib` (no runtime shader compilation in products).
  The default Mimi decoder uses the rebuildable v2 FP16 matrix cache with FP32 auxiliary
  tensors. It leaves downloaded model files intact. `MLXTTSEngine` is the host's retained name.
  `Packages/VocelloQwen3Core` (`MLXAudio` compatibility package identity) is the zero-MLX Qwen3
  contract, capability, clone-prompt manifest and audio-marking facade
  (`scripts/qwen3_core_contract.py`). Exact `GRDB`, `Sparkle`, `swift-transformers` and
  `swift-huggingface` pins move only with authorization and evidence
  (`config/swift-dependency-update-policy.json`).
- **Model delivery.** `qwenvoice_contract.json` and `qwenvoice_production_model_catalog.json`
  pin sizes and SHA-256 for `PowerBeef02/*-hybrid-attn` (3.1 through 4.0).
  [Shared receipts](docs/reference/model-delivery.md) come from `qwenvoice_ios_model_catalog.json`.
  Mac-only `config/model-artifact-receipts.json` is empty. Verify before atomic activation.
- **Audio quality.** Fast QC gates takes. [Offline QC](docs/reference/qc.md) is diagnostic.
  Check `gate` separately from reports. Preserve exits `0` assessed pass, `1` fail, `2` error,
  `3` warn and `4` `NOT_ASSESSED`. Section results cannot qualify a join or whole file.
  RF-72 v1 Gemini receipts are historical. Keep advisory v2 outside Fast QC and `SCORING_SOURCES`.
  [Replay saved evidence first](docs/reference/qc.md#choose-the-smallest-audio-check).
  [Paired diagnostics](docs/reference/qc.md#diagnose-repeated-readings-and-clone-references)
  preserve transcripts and refusals. Shader replay cannot clear a failed CPU stop check.
  Inspect gaps with `scripts/dev.sh qc report --run RUN --inputs`.
  [Voice controls](docs/reference/voice-controls.md) and [CPU replay](docs/reference/testing-runbook.md#repeat-only-the-cpu-checks)
  are diagnostic. Preserve a failed replay even when a subset passes. Detector alerts alone
  cannot confirm an audible defect or clear a warning.
  Block personal audio. Keep confirmation recordings and [reserved texts](docs/reference/qc.md#reserve-new-text-before-scoring)
  out of development draws. Never train on evaluation material.
  Codex judgments cannot replace [receipts](docs/reference/tooling-and-evidence.md).
  Never count automated judgments as human listening. Regenerate every candidate take.
  [Reuse scores](docs/reference/qc.md#exact-metal-4-comparisons) only for verified exact matches.
  Scope [release checks](docs/reference/testing-runbook.md#keep-the-feedback-loop-short) separately.
- **Website** (`website/`): React 19 + Vite SSR/prerender, Playwright acceptance, Vercel Git deploy
  (`website/AGENTS.md`).

## Commands

Run from the repository root. The first block is read-only.

```sh
scripts/dev.sh doctor --json
scripts/dev.sh status
scripts/dev.sh check --dry-run --json
scripts/dev.sh release-tools             # check the dedicated release CLI, no release action
scripts/dev.sh qc runtimes verify        # installed evaluator environments only
```

```sh
scripts/dev.sh check                     # dirty tree, including untracked paths
scripts/dev.sh check --record-metal-receipt # package edit on a pinned Apple10+ host
scripts/dev.sh check --since origin/main # queued commits plus working changes
scripts/dev.sh check --paths AGENTS.md   # focus while unrelated work waits
scripts/dev.sh py scripts/tests/test_agent_hooks.py::CodexHooksTests
scripts/dev.sh test --only RequestLocalSamplingPolicyTests
scripts/dev.sh test --all                # Mac host and Qwen3 contract suites
scripts/dev.sh test --ios                # iOS logic tests on the macOS host
scripts/dev.sh test --metal              # synthetic Metal 4 package tests
scripts/dev.sh build                     # warm incremental macOS build
scripts/dev.sh run                       # build and launch
scripts/dev.sh ios                       # generic device SDK, no phone
scripts/dev.sh ios --ui                  # compile all three iOS UI test bundles, no execution
scripts/dev.sh ios --diagnostics         # separate unsigned diagnostic runner and phone probe compile
scripts/dev.sh regen                     # refresh generated files when inputs change
```

See [lane prerequisites](docs/reference/testing-runbook.md). Use retained IDs, the QC lane
and a native run directory below. [Mac audio comparisons](docs/reference/telemetry-and-benchmarking.md#recheck-saved-mac-audio)
need two runs of the same kind (11 memory or 29 engine takes).

```sh
scripts/dev.sh compare RUN --json                     # optional --baseline EARLIER_RUN
"$(python3 scripts/select_python.py)" scripts/pcm_identity.py compare-retained EARLIER_RUN RUN
scripts/dev.sh qc report --run RUN --summary
scripts/dev.sh qc multimodal plan --run RUN --limit 24
scripts/dev.sh qc gate --lane LANE --run RUN --json
scripts/dev.sh triage RUN_DIR --json
scripts/dev.sh triage RUN_DIR --screenshots --json    # one-based positions and gaps
```

Use Python 3.11+ for tooling. Keep `scripts/select_python.py` and hooks compatible with 3.9.
`scripts/dev.sh` prefers project-local Pyright. In a checkout, `vocello bench` selects one
interpreter for all helpers. QC runners use separate hash-locked environments in
`build/cache/qc/runtimes/locked/`. A lock or target change invalidates matching cache hits.
Read [the refresh procedure](docs/reference/qc.md#models-and-runtimes) before a dependency change.

When a source moves, update active guides listing it under `sourceOfTruth`.
`python3 scripts/docs_index.py --check` verifies those paths and the index.

See the [daily loop](docs/reference/development-workflow.md#daily-loop) for flags and other commands.
Run targeted tests while editing, `check` before committing, and the smallest relevant
model/UI/device/perf lane at checkpoints. Adding/moving/deleting Swift files requires
`./scripts/regenerate_project.sh --fast` in the same commit. Check `config/toolchain.json` for drift.
After an authorized push, match the full SHA to the `main` push run. Watch with
`gh run watch ID --exit-status` in the background. Verify `CI required` and report skips.
A newer push cancels a running push check. Reruns need explicit approval.
Measured lanes need `QVOICE_LEAD_ONLY=1` or `--lead-only` (before the subcommand on
`scripts/macos_test.sh`) after confirming zero active workers.

Lane notes:
- **UI lanes take over the Mac** (`scripts/ui_test.sh macos smoke|perf|benchmark`): announced window
  only, backgrounded (short command yield in Codex, `WaitMsBeforeAsync: 500` in Antigravity,
  never `&`). Poll through completion. Run UI benchmark first in a sitting.
  [Long-form smoke](docs/reference/macos-testing.md#long-form-evidence) isolates History and
  the installed model copy. Report timing for the first join. Verify both joined WAVs.
- **For CI without full GPU support**, refresh `config/metal4-synthetic-receipt.json` after Metal
  package changes on Apple10+ with the `metalReceipt` or `native` pins. Use
  `scripts/dev.sh check --record-metal-receipt` to run the full synthetic suite once
  and include the receipt in validation. See [Metal 4 tests](docs/reference/testing-runbook.md#metal-4-package-tests).
- **Refused benchmark takes stand** as product outcomes; seeds never move (2026-11-15).
- **Website checks** run `npm --prefix website run check` with Chromium and WebKit. Inspect
  `doctor` first. Browser downloads need approval. Follow the [project-local setup](website/README.md#commands).
  `npm ci` replaces `website/node_modules` and removes local browsers. Keep the acceptance suite
  even when using supplementary visual inspection.
- **Wireless iPhone first.** When the phone is unavailable, defer device probes and use the
  [Mac checks](docs/reference/ios-device-testing.md#ordinary-development). During a device
  window confirm Wi-Fi and unlocked status with `scripts/ios_device.sh connection`.
  Leave USB unplugged. Do not use iPhone Mirroring.
  Use `scripts/ios_device.sh --lead-only bench --no-publish` for a local one-take check.
  Reserve a separate unlocked window for the optional [41-take endurance run](docs/reference/ios-device-testing.md#local-endurance-measurements).
  Leave Auto-Lock enabled. The app holds a foreground activity during the sequence.
  [StoreKit tests](docs/reference/ios-device-testing.md#local-storekit-purchase-lane) stop on
  existing transactions. Leave cleanup decisions to the maintainer.
  Follow [hardware eligibility](docs/reference/ios-device-testing.md#hardware-eligibility-for-the-lower-floor-experiment)
  for designated physical comparisons. An internal iPhone 15 build cannot change public eligibility.
- **Private measurements.** On Mac and iPhone use `memory` or `profile` with `--no-publish`
  to retain local evidence outside benchmark history. History repair rejects these records.
- **Only iPhone Instruments (`xctrace`) needs wired USB after pairing** (`scripts/ios_device.sh profile --kind
  cpu|memory|metal|witness`; Wi-Fi drops Instruments). For local UI benchmark and perf probes use
  `--no-publish`. Multi-run probes also need
  `--retain-result`. Read `--help` before passing lane flags.

## Hard boundaries

- **Release focus:** `focusLock` in `config/roadmap.json` owns the active plan
  (`release-4-0-2026-12`), `maxInFlight` and freeze commit. Item gates own the release order.
  No target dates or further TestFlight beta builds.
  - **Classify findings:** release blockers (App Review risk, crash/hang, data loss, broken
    purchase/restore, iOS privacy/metadata mismatch) join the plan with a gate; everything else gets
    one parked line in `post-3-0-backlog-2026-10` without investigation.
  - **Sample-altering changes** need a pre-registered machine screen and self-test noise floor
    (`RF-57`).
  - **No-iPhone backlog items stay authorized** (closed in their fixing commit); Mac-only requests
    join the plan. Ask before other out-of-plan work; open no new plans or audits.
  - **Post-freeze commits** (`focusLock.freeze`) must name a release item in their subject.
  Rules: `docs/reference/release-first-execution-2026-09.md`.
- **Main is the only published branch:** commit on local `main`; push only `main`, fast-forward, on
  explicit request. No hand-made branches/worktrees, ref rewrites or force pushes. Release tags go
  through `python3 scripts/release_tag.py` (public `v<x.y.z>`) or
  `python3 scripts/ios_candidate_tag.py` (`v<x.y.z>-ios.<n>`) on explicit maintainer request after
  `main` is pushed and CI passes. Antigravity marks both `force_ask`. In Codex confirm explicit
  authority before invocation.
- **Subagents and worktrees:** max 4 active including lead; editing workers inherit lead's model
  (read-only research may use a lighter tier). Lead stays on main checkout. In Codex the lead
  edits serially and shared reviewers stay read-only. Antigravity editing workers
  (`Workspace: "share"` / `swarm(..., workspace: "share")`) use registered `subagent-*`/`swarm-*`
  worktrees from a committed checkpoint on disjoint files, commit only on their branch, and never
  push, edit roadmap/checkpoint, or run builds/devices/models/measured lanes (`agent_guard.py`
  screens worktrees; read-only `"inherit"` prompts state they edit nothing). Lead integrates
  (`git cherry-pick` or `git merge --ff-only`), validates warm on `main`, and removes worktrees and
  branches (`git worktree remove`, `git branch -d`). Procedure:
  `docs/reference/development-workflow.md` ("Parallel agents and worktrees").
- **Native execution:** all Xcode/SwiftPM builds/tests use repo scripts, host-wide native lock and
  owned caches. Join/stop all workers before measurements.
- **Physical iPhone only:** automated device testing targets a paired physical iPhone; generic iOS
  compile is phone-free and Simulator routes are unsupported. After Xcode updates, iPhone builds
  need the matching iOS platform component and may need UI automation re-enabled on the phone.
  [Check the inventory](docs/reference/ios-device-testing.md#host-toolchain-prerequisite)
  before diagnosing a missing component. Ask before any download.
- **Every Vocello UI check is an XCUITest lane** via `scripts/ui_test.sh` (2026-11-17): genuine
  controls, no hidden test UI/coordinates, never `cua-driver` for Vocello UI checks. Never operate
  iPhone Mirroring. Review `<run>/screenshots/index.json`. Keep Mac screenshots scoped to
  [foreground Vocello windows](docs/reference/macos-testing.md#window-captures-and-failure-evidence).
  The development iPhone scheme also suppresses automatic screenshots. Count and skip any
  older or uncertain frames that may include a desktop, Home Screen or other private content.
  System prompts, settings, passcodes and purchases stay with the maintainer. The only settings
  exception is explicitly requested [Auto-Lock restoration](docs/reference/ios-device-testing.md#explicit-screen-protection-after-device-work).
  Inspect before unattended work, enable the three-minute timer after collection and check
  the actual lock separately. The maintainer enters any automation code on the phone.
- **Runtime:** Metal 4 native only (`Packages/VocelloMetal4Core` + AOT
  `VocelloMetal4Shaders.bundle/default.metallib`, zero MLX/Core ML), in-process, actor-owned
  lifecycle on a dedicated serial GPU queue (`Metal4SpeechEngineActor`), zero-copy `MAP_SHARED`
  weight residency, typed cancellation barrier, serialized prewarm, request-local GPU Philox4x32-10
  sampling/memory, suspending bounded audio. Register unsafe concurrency in
  `config/concurrency-safety.json`.
- **Release-only:** no Debug config or generic `DEBUG`. Overrides need registered knobs,
  `VOCELLO_INTERNAL_DIAGNOSTICS` and `QWENVOICE_DEBUG=1`. Shipping iOS builds also compile out
  dormant device/perf runners, diagnostics/bench harness types (`IOSDeviceDiagnosticsRecorder`,
  `IOSPullableDiagnosticsMirror` body, `IOSStartupReliabilityPlan` + codec-replay hooks,
  `debug_force_critical_once`, `BenchRunContext`/`BenchSeedPolicy` behind
  `!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS`) and all `QVOICE_*`/`QWENVOICE_*` env reads, including
  in `VocelloQwen3Core` (Guideline 2.5.19; `verify_ios_release_artifacts.py`).
- **Generated project:** edit `project.yml` and source membership, never `project.pbxproj`; shared
  generation signature controls regeneration.
- **iOS:** one StoreKit owner and export boundary (no bundled `.storekit` fixture or mock unlock);
  `IOSAppLanguage` owns interface language apart from speech; no macOS/CLI paywall; preserve
  accessibility identifiers and localization; keep `UIFileSharingEnabled` absent, `LSSupportsGameMode=NO`,
  and iCloud Backup exclusion (`2.23`) on downloaded models/caches (`docs/reference/ios-appstore-submission.md`).
- **Evidence:** committed checkpoints, fixed seeds, compatible baselines, optimized-build receipts
  and memory qualification. Keep failed evidence; reruns need a new ID and reason
  (`docs/reference/tooling-and-evidence.md`).
- **Privacy:** no PII, private paths, prompts, transcripts, credentials or raw diagnostics in Git;
  failure summaries go through `DiagnosticPrivacy`. Raw failures stay untracked.
- **Owned output:** `config/build-output-policy.json` owns `build/`; never clear whole caches for
  contention (`scripts/clean_build_caches.sh` is selective).
- **Specific authorization:** large downloads, model installs, dependency repins, global settings,
  releases, signing/publication, App Store/Vercel deploys and external writes need explicit request.
  Local validation lanes are authorized; tool availability is not authorization.

## Antigravity compatibility and shared safeguards

- [Antigravity setup and tool routing](docs/reference/development-workflow.md#antigravity-setup-and-tool-routing)
  covers `.agents/hooks.json`, `scripts/hooks/agy_hook_adapter.py`, the shared plugin and
  `run_workflow`. Antigravity lacks Codex's worker lifecycle events. Check `manage_subagents list`,
  `swarm status` and other host sessions before declaring lead-only. Unknown leases block work.
- Use host GUI automation only on the lead checkout for maintainer-requested host tasks.
  Never use it for Vocello UI checks. Keep MobileBuildMCP discovery and coverage temporary
  (`persist: true` is forbidden). No out-of-lane capture, recording, native builds or tests.
- Treat GitHub writes and reruns, Hugging Face writes, jobs and Space invocation, Vercel mutations,
  sandboxes and the `vercel` CLI as explicit-request operations. Vercel and GitHub read-only
  inspection may support diagnostics. Remote compute also needs an explicit request. Colab is
  unsuitable for native Apple lanes and Perfetto's Android route is out of scope.
- Keep raw diagnostics, private paths, prompts, transcripts, reference audio and credentials out
  of shared artifacts, screenshots and chat. Present interactive maintainer commands in plain
  `sh` blocks. Secrets stay in the maintainer's terminal.
