# CLAUDE.md

Vocello runs Qwen3-TTS on device in the macOS app, iOS app and `vocello` CLI. It ships without model
weights or cloud inference. The website uses React and Vite.

Work on local `main`. Run focused checks, fix failures and commit scoped changes. Push only on
explicit request, including queued commits. Preserve unrelated edits and prior commits. Stage
explicit paths. Never stash or broadly stage.

## Start here

1. Read the [current checkpoint](docs/development-progress.md#resume-now). The session banner prints
   it with Git state. Without the banner run `git status --short --branch`, `git worktree list`,
   `scripts/dev.sh status` and `python3 scripts/roadmap.py status`.
2. Read the guide for the area you change: [native engineering](docs/reference/native-engineering.md)
   for Swift, Metal, Xcode and runtime, [tooling and evidence](docs/reference/tooling-and-evidence.md)
   for contracts, scripts, CI and measurements, [website/AGENTS.md](website/AGENTS.md) for the site.
   The [documentation index](docs/INDEX.md) lists the rest.
3. For parity work read the [parity plan](docs/reference/claude-takeover-plan.md), the
   [exact kernels](Packages/VocelloMetal4Core/README.md#exact-321-kernels) and the `vocello-parity` skill.
   The pinned MLX source is the specification (mlx-swift 0.32.3 at `v3.2.1`). Python MLX and newer MLX
   differ from it. For other engine work read the [architecture](docs/ARCHITECTURE.md),
   [Qwen3 1.7B](docs/reference/qwen3-tts-guide.md) and [performance](docs/reference/performance-guide.md).
4. Verify, review the diff and run `scripts/hooks/commit_lint.sh --staged` before committing.
   Substantive Swift needs a read-only `vocello-swift-review`, recorded with
   `--trailer 'Reviewed-by: vocello-swift-review'`. Hook, security, persistence and release edits
   need a focused review.
5. Report the commit, checks, evidence and limits. Update the roadmap and checkpoint when status
   changes, replacing what the new result supersedes.

## Claude Code in this checkout

- `CLAUDE.md` is the only root instruction file. Skills, reviewers and rules live in `.claude/`. Load
  `vocello-parity` before any parity, replay or kernel work. The other `vocello-*` skills cover audio
  QC, debugging, benchmarks, macOS UI, iOS validation, device diagnostics and releases.
- `.claude/settings.json` sends every hook to `scripts/hooks/claude_hook.py`. A refusal states the
  rule it applies. Follow it instead of looking for another route.
- Desktop side sessions work under the same rules as subagents, in linked worktrees on `worktree-*` or
  `claude/*` branches. The hooks enforce this.
- Run long lanes with `run_in_background` and wait for the notification.
- Use Axiom, Sosumi and Apple documentation for reference, and the `vocello-xcresult-triage` agent for
  a finished native run.

## Product and authority

- **Public stable** is `4.0.0` (build 37) for the Mac and the CLI since January 2, 2027, and `3.2.1` for the iOS
  App Store. Keep public links and claims on these until the public facts change, and never give the iPhone app
  the engine, speed or memory of 4.0. The maintainer wants to return to iOS next
  ([state](docs/development-progress.md#release-of-the-mac-app-and-the-cli)). Every release step needs their
  approval. No target dates or further TestFlight beta builds.
- **Development on `main`** has one [objective](docs/ROADMAP.md), `R400-10`: reproduce shipped 3.2.1
  MLX speech sample for sample for the same request and seed, imperfections included, while
  preserving Metal 4 speed and efficiency, especially on iPhone. 3.2.1 is the quality target. Do not
  try to improve on its readings. 3.2.1 differed between chips, so 3.2.1 with neural accelerators is the
  [one reference for every device](docs/reference/claude-takeover-plan.md#one-reference-for-every-chip). A
  GPU without them runs ordinary kernels. Some GPUs, such as an A16, also need
  [portable maths functions](docs/reference/claude-takeover-plan.md#maths-functions-of-older-gpus). [Comparing fresh takes](docs/reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal)
  with signed 3.2.1 is the test. The CLI matches on one Mac, and so did a private build of the iPhone app on an
  iPhone 17 Pro, both with their accelerators on and off. A rented iPhone 14 Pro (A16, not supported) matches in 41 takes of all three modes, a rented iPhone 18 Pro in 25. Both apps run the same engine. No other Mac has
  been compared. Results apply only to their commits and devices.
- **Method.** Port whole MLX kernels, compiled ahead of time, into the exact path (`Exact*` in
  `VocelloMetal4Core`). Compare every operation with recorded 3.2.1 values, then let the path generate
  freely. Do not chase single values, tune the current path or build new QC detectors or corpora.
  4.0 ships the exact path, so make it faster, lighter and more stable without changing a sample.
  Both apps and the CLI run it. No product runs the first Metal 4 path, which stays in the package. MLX's
  kernels ship compiled. The MLX library stays test-only.
- **Sources of truth, in order:** `Sources/` and `Packages/` → `project.yml` → `config/` contracts →
  `scripts/` → CI → this file and the reference rules → other prose. Fix conflicting active prose.
- `config/public-product-facts.json` owns public claims, `project.yml` the build version, and
  `config/roadmap.json` the work (`roadmap.py set|note|close` validates and renders `docs/ROADMAP.md`).

## Architecture

- **Build.** 18 targets in `project.yml`. Release only, macOS/iOS 26.0, Swift 6, strict memory safety,
  `NonisolatedNonsendingByDefault`, `InferIsolatedConformances`, `MemberImportVisibility` and
  warnings as errors except in `VocelloiOSPurchaseUITests`.
- **Layering.** `QwenVoiceBackendCore` ← `QwenVoiceCore` ← {`VocelloSharedPolicies`,
  `VocelloiOSPolicies`} ← hosts. `VocelloDesktopCore` ← `VocelloCLICore` ← CLI. `VocelloiOSPolicies`
  never links on macOS or the CLI. Hosts call `NativeRuntimeFactory.make`. Never reintroduce a
  separate engine process.
- **Generation.** `StudioGenerationCoordinator` → `IOSSingleTakeGenerationExecutor` →
  `TTSEngineStore.generate` → `MLXTTSEngine` (a retained name) → `Metal4GenerationBridge` →
  `Metal4SpeechEngineActor` → `ExactSynthesizer`. The bridge limits PCM, stages a WAV, applies AudioSeal
  (`0x56C0`) and `LIST`/`INFO` provenance, runs Fast QC and checks cancellation before atomic publication.
  One slot everywhere. Stream each section. Respect explicit opt-outs.
- **Owned packages.** `Packages/VocelloMetal4Core` is the Swift and Metal 4 engine with an
  ahead-of-time `VocelloMetal4Shaders.bundle/default.metallib` and no external dependencies. The exact
  path adds two bundles to every product. Never edit `ExactKernels/Upstream`.
  `Packages/VocelloQwen3Core` holds zero-MLX contracts, capabilities and clone-prompt manifests.
- **Models.** `qwenvoice_contract.json` and `qwenvoice_production_model_catalog.json` pin sizes and
  SHA-256. Verify before atomic activation. See [model delivery](docs/reference/model-delivery.md).
- **Audio quality.** Fast QC gates takes. [Offline QC](docs/reference/qc.md) is diagnostic. Preserve
  exits `0` pass, `1` fail, `2` error, `3` warn and `4` `NOT_ASSESSED`. Never count automated or model
  judgments as human listening. Keep confirmation recordings and
  [reserved texts](docs/reference/qc.md#reserve-new-text-before-scoring) out of development. Never
  train on evaluation material or send personal audio to a tool.
- **Website.** React 19 and Vite SSR in `website/`, Playwright acceptance, Vercel Git deploy.

## Commands

Run from the repository root. `scripts/dev.sh help` lists everything, and the
[daily loop](docs/reference/development-workflow.md#daily-loop) explains the flags.

```sh
scripts/dev.sh doctor --json             # tools and pins, read-only
scripts/dev.sh check --dry-run --json    # what the change needs
scripts/dev.sh check                     # dirty tree, including untracked paths
scripts/dev.sh check --paths CLAUDE.md   # focus while unrelated work waits
scripts/dev.sh check --since origin/main # queued commits plus working changes
scripts/dev.sh py scripts/tests/test_agent_hooks.py::RuleTests
scripts/dev.sh test --only RequestLocalSamplingPolicyTests
scripts/dev.sh test --all | --ios | --metal   # host suites, iOS logic on the Mac, Metal package
scripts/dev.sh check --record-metal-receipt   # Metal package edit on a pinned Apple10+ host
scripts/dev.sh build | run               # warm macOS build, build and launch
scripts/dev.sh ios                       # device SDK compile, no phone (--ui, --diagnostics)
scripts/dev.sh regen                     # refresh generated files
scripts/dev.sh storage --json            # before heavy experiments or cleanup
scripts/dev.sh compare RUN --json        # benchmark against a compatible baseline
scripts/dev.sh qc report --run RUN --summary
scripts/dev.sh qc gate --lane LANE --run RUN --json
scripts/dev.sh triage RUN_DIR --json     # finished native run (--screenshots for frames)
```

- Run targeted tests while editing, `check` before committing, and the smallest relevant model, UI,
  device or performance lane at checkpoints. See the [testing runbook](docs/reference/testing-runbook.md).
- Adding, moving or deleting Swift files needs `./scripts/regenerate_project.sh --fast` in the same commit.
- Tooling uses Python 3.11+. Hooks and `scripts/select_python.py` stay compatible with 3.9.
- When a source moves, update guides listing it under `sourceOfTruth` and run
  `python3 scripts/docs_index.py --check`.
- After an authorized push, match the full SHA to the `main` run, watch it with
  `gh run watch ID --exit-status` in the background, verify `CI required` and report skips. A newer
  push cancels a running one. Reruns need explicit approval.

## Lanes that need a window

- **Measured, model and device lanes.** Stop all workers, confirm that no other agent session is
  active with `python3 scripts/active_workers.py status`, then set `QVOICE_LEAD_ONLY=1` or pass
  `--lead-only` (before the subcommand on `scripts/macos_test.sh`). Resolve unknown ownership first.
- **UI lanes take over the Mac.** Run `scripts/ui_test.sh macos smoke|perf|benchmark` in the
  background, only in an announced window. See [macOS testing](docs/reference/macos-testing.md).
- **iPhone lanes use Wi-Fi.** Check `scripts/ios_device.sh connection` with the phone unlocked and USB
  unplugged. Only `scripts/ios_device.sh profile` needs a cable. When the phone is unavailable, use the
  [Mac checks](docs/reference/ios-device-testing.md#ordinary-development).
- **Private measurements** use `--no-publish`. Multi-run probes also need `--retain-result`.
- **Refused benchmark takes stand** as product outcomes. Seeds never move.

## Hard boundaries

- **One roadmap objective.** Follow `R400-10` within the requested scope. Name it in every commit
  subject. Retired plans assign no work. Report blockers
  directly. See the [release rules](docs/reference/release-first-execution-2026-09.md).
- **Sample-altering changes** need a pre-registered machine screen and self-test noise floor (`RF-57`).
  For the exact path on the Mac the maintainer accepts an exact match with 3.2.1 instead.
- **Main is the only published branch.** Commit on local `main`. Push only `main`, fast-forward, on
  explicit request. No hand-made branches, ref rewrites or force pushes. Release tags go through
  `scripts/release_tag.py` or `scripts/ios_candidate_tag.py` on explicit maintainer request, after
  `main` is pushed and CI passes.
- **Subagents and worktrees.** At most four agents including the lead. The lead stays in the main
  checkout and owns builds, devices, models, measured lanes, pushes, the roadmap and the checkpoint.
  Editing workers use a registered worktree on disjoint files and commit only on its branch. The lead
  integrates with `git cherry-pick` or `git merge --ff-only`, validates on `main`, then removes the
  worktree. See [parallel agents](docs/reference/development-workflow.md#parallel-agents-and-worktrees).
- **Native execution.** All Xcode and SwiftPM builds and tests use repository scripts, the host-wide
  native lock and the owned caches. Xcode, MobileBuildMCP and debugger tools never build, test or run.
- **Physical iPhone only.** Automated device tests use a paired physical iPhone. The Simulator is
  unsupported. The app targets iPhone and admits eligible 8 GB+ iPads in portrait compatibility mode.
- **Every Vocello UI check is an XCUITest lane** through `scripts/ui_test.sh`: real controls, no hidden
  test UI or coordinates, no computer-use tools and no iPhone Mirroring. System prompts, settings,
  passcodes and purchases stay with the maintainer, except a requested
  [Auto-Lock restoration](docs/reference/ios-device-testing.md#explicit-screen-protection-after-device-work).
  Skip and count screenshots that may show private content.
- **Runtime.** Metal 4 only, in process, no MLX or Core ML, no runtime shader compilation. Keep the
  serial GPU queue, mapped weights, typed cancellation, serialized prewarm, request-local sampling and
  bounded audio. Register unsafe concurrency in `config/concurrency-safety.json`.
- **Release only.** No Debug configuration or `DEBUG`. Overrides need registered knobs,
  `VOCELLO_INTERNAL_DIAGNOSTICS` and `QWENVOICE_DEBUG=1`. Shipping iOS builds compile out diagnostics
  and every `QVOICE_*`/`QWENVOICE_*` read (`scripts/verify_ios_release_artifacts.py`).
- **Generated project.** Edit `project.yml` and source membership, never `project.pbxproj`.
- **iOS.** One StoreKit owner and export boundary, no bundled `.storekit` file or mock unlock, no
  macOS or CLI paywall. `IOSAppLanguage` owns interface language. Preserve accessibility identifiers
  and localization. Keep `UIFileSharingEnabled` absent, `LSSupportsGameMode=NO` and models excluded
  from iCloud Backup. See [App Store submission](docs/reference/ios-appstore-submission.md).
- **Evidence.** Committed checkpoints, fixed seeds, compatible baselines and optimized-build receipts.
  Keep failed evidence. A rerun needs a new ID and a reason. State results per device.
- **Privacy.** No PII, private paths, prompts, transcripts, reference audio, credentials or raw
  diagnostics in Git, shared artifacts, screenshots or chat. Failure summaries use
  `DiagnosticPrivacy`. Secrets stay in the maintainer's terminal.
- **Storage.** `config/build-output-policy.json` reserves 20 GiB. Reuse the two
  [replay slots](docs/reference/development-workflow.md#private-replay-builds) and keep evidence outside
  caches. [Verify archives](docs/reference/privacy-storage.md#safe-cleanup-and-recovery) before
  retiring originals. Never clear caches for contention or use `scripts/build.sh clean` for space.
- **Specific authorization.** Large downloads, model installs, dependency repins, global settings,
  releases, signing, App Store and Vercel deploys, remote compute and every external write (GitHub,
  Hugging Face, Vercel) need an explicit request. Local validation is authorized. Having a tool is not
  authorization, and an approval prompt does not replace the request.
