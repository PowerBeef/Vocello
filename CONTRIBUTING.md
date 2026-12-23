# Contributing to Vocello

This is the human contribution path. For agent-assisted changes, read
[AGENTS.md](AGENTS.md) and the [Codex workflow](docs/reference/development-workflow.md#codex-setup-and-tool-routing).
The Codex lead owns local `main`. Shared reviewers read the checkout without editing it.
[Antigravity instructions](docs/reference/development-workflow.md#antigravity-setup-and-tool-routing)
apply only in that client.

## Before starting

- Use an Apple Silicon Mac with full Xcode (CI pins the version in `config/toolchain.json`) and set
  it up with [New Mac setup](docs/reference/development-workflow.md#new-mac-setup): Xcode
  components, the pinned command-line tools, Python 3.11+ and Node 24. The no-phone
  `-destination generic/platform=iOS` compile needs the selected Xcode's iOS platform component; it
  never authorizes Simulator testing.
- Read the [current checkpoint](docs/development-progress.md#resume-now) and the
  [active roadmap](docs/ROADMAP.md). Changes after the freeze name a release item
  in the commit subject. The sole objective is `R400-10`.
- Check existing [issues](https://github.com/PowerBeef/Vocello/issues) and pull requests before starting overlapping work.
- Keep changes focused. Do not mix unrelated refactors into a bug fix or feature.

Models, a physical iPhone, and UI automation are not required for ordinary source changes. They are needed only for the explicit model or frontend acceptance lane being exercised.

## Build and verify

Use the repository scripts from the project root. Source on `main` targets the unreleased 4.0
Metal 4 engine. Keep public download and App Store copy aligned with the [stable product
facts](config/public-product-facts.json). The [documentation index](docs/INDEX.md) separates the
active engineering guides from dated records by summary.

```sh
scripts/dev.sh doctor --json             # discover installed tools without installing anything
scripts/dev.sh storage                   # inspect private and shared space before heavy work
scripts/dev.sh build                     # generate the project as needed and build the Mac app
scripts/dev.sh check --dry-run --json    # review the planned commands and test selection
scripts/dev.sh check                     # verify the current working changes
scripts/dev.sh check --since origin/main # include queued commits and working changes
scripts/dev.sh test --metal              # synthetic Metal 4 tests, no installed weights needed
./scripts/regenerate_project.sh --fast   # after project.yml edits or adding, moving or removing Swift files
scripts/dev.sh ci                        # run local equivalents of push checks
```

`scripts/dev.sh check` selects Python, native and website lanes, including Playwright for the
website. It does not run native UI acceptance, model generation or release operations.
Run `scripts/hooks/commit_lint.sh --staged` after staging your assigned paths. Verify
[push CI](https://github.com/PowerBeef/Vocello/actions/workflows/ci.yml) for the exact commit on
`main`. Use the [development workflow](docs/reference/development-workflow.md)
for the single-lane commands and cache policy. State exactly what ran and any deferred acceptance in the pull request.
`CI required` runs on every push to `main` and on pull requests against `main`. A pull request runs
only the Linux jobs (contracts, Python, website) with a read-only token and no secrets; the macOS
lanes run when a maintainer pushes the change to `main`. Jobs skipped by path routing (for example
docs-only changes) count as passing, and a red push is fixed forward or reverted.

The Xcode project is generated from [`project.yml`](project.yml). Never edit `QwenVoice.xcodeproj/project.pbxproj` directly. Native output belongs under the paths declared by [`config/build-output-policy.json`](config/build-output-policy.json); do not add another DerivedData root or a `.build` directory inside vendored source.

Local builds need 42 GiB free and most measured lanes need 44 GiB. Aim for 60 GiB.
Follow [safe cleanup and recovery](docs/reference/privacy-storage.md#safe-cleanup-and-recovery)
if space is tight. For private inference experiments, [reuse one build per engine](docs/reference/development-workflow.md#private-replay-builds)
and keep study evidence outside those workspaces. A tagged MLX rebuild is for diagnosis.
Use the signed 3.2.1 CLI for [independent comparisons](docs/reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal).

For engine changes, start with the [Qwen3 guide](docs/reference/qwen3-tts-guide.md) and
[short test sequence](docs/reference/testing-runbook.md#keep-the-feedback-loop-short).
Use [retained comparisons](docs/reference/telemetry-and-benchmarking.md#recheck-saved-mac-audio)
to investigate prior runs. Generate new candidate takes to verify an optimization.
Matching samples across two Metal builds cannot establish parity with the 3.x MLX engine.

## Project layout

```text
Sources/                 the apps and the engine
  QwenVoiceApp.swift       macOS app (Views/, ViewModels/, Services/)
  iOS/                     iPhone app
  QwenVoiceCore/             engine host: runtime factory, generation, Metal 4 bridge, model delivery
  VocelloCLI/                the vocello command line
Packages/VocelloMetal4Core/  the owned pure Swift 6 + Metal 4 Qwen3-TTS engine, with its own XCTests
Packages/VocelloQwen3Core/   the owned Qwen3 runtime contracts, clone manifests, and lineage
Tests/                   unit and iPhone logic tests, Mac and iPhone UI tests
scripts/                 build, test, benchmark and release lanes, and the README art generator
config/                  machine-readable contracts: models, privacy, release, roadmap
benchmarks/              published benchmark records and the optimization ledger
website/                 vocello.vercel.app (React and Vite)
docs/                    architecture, references, audits, release notes, README images
```

## Platform and UI rules

- macOS and iOS application UI acceptance uses XCUITest only.
- Without a phone, [choose the Mac check](docs/reference/ios-device-testing.md#ordinary-development)
  for the change. Use `scripts/dev.sh test --ios` for logic tests, `scripts/dev.sh ios` for the
  device SDK build or `scripts/dev.sh ios --ui` to compile the UI test bundles.
  Runtime and UI acceptance require a paired physical iPhone. When it is available, confirm
  [Wi-Fi and unlock status](docs/reference/ios-device-testing.md#wireless-testing-and-benchmarking)
  with `scripts/ios_device.sh connection`.
  Keep Auto-Lock enabled. Simulator and iPhone Mirroring are unsupported.
- UI suites run only when frontend acceptance is explicitly needed:

```sh
# Only after checking worker ownership, host availability and platform prerequisites
scripts/ui_test.sh --lead-only macos smoke
scripts/ui_test.sh --lead-only ios smoke
```

- Preserve stable accessibility identifiers on real visible controls.
- Do not add hidden test routes, seeded production UI, invisible markers, fixed-coordinate actions, or fixed sleeps.

See [`docs/reference/testing-runbook.md`](docs/reference/testing-runbook.md) for platform lanes and prerequisites.

## Design system

Dark-first, warm neutrals on a charcoal canvas, and one accent per mode. Liquid Glass stays on chrome
and falls back to solid surfaces under Reduce Transparency and while audio generates. The tokens live
in the app's theme and in [`website/src/tokens.css`](website/src/tokens.css).

| Token | Color | Use |
| --- | --- | --- |
| Gold | `#EDCC8A` | Built-in Voice, the brand accent |
| Lavender | `#BFAADB` | Voice Design |
| Terracotta | `#DBA887` | Voice Cloning |
| Charcoal | `#16181E` | The canvas |
| Text | `#F5F6F8` | Primary text |

The README's images are generated, never drawn by hand: `python3 scripts/generate_readme_charts.py`
writes every SVG under `docs/readme/` from these tokens (`scripts/lib/readme_art.py`), the app's launch
lockup, the benchmark records and `config/public-product-facts.json`, and `--check` fails when one is
stale. The screenshots under `docs/screenshots/` come from the marketing capture lane
(`scripts/ui_test.sh macos marketing`).

## Source and documentation expectations

- Code and machine-readable contracts take precedence over prose.
- Update relevant documentation in the same change when behavior, public facts, commands, platform support, models, or test contracts change.
- Keep dated run details in preserved evidence/checkpoints, not general instructions. During a frozen acceptance campaign, record progress untracked; a deliberate source/documentation checkpoint creates a new acceptance identity.
- Preserve exact release and model pins. Keep the [website lock](website/package-lock.json), [Pyright lock](config/pyright/package-lock.json) and [QC runtime locks](docs/reference/qc.md#models-and-runtimes) in sync with their inputs. Swift package dependency changes require maintainer authorization and the review and evidence process in [`config/swift-dependency-update-policy.json`](config/swift-dependency-update-policy.json) and the [native engineering rules](docs/reference/native-engineering.md).
- Keep external Actions pinned to the full SHA in [`config/toolchain.json`](config/toolchain.json).
  The weekly watcher proposes updates to workflows and manifest together. Review the patch before adoption.
- Do not commit prompts, transcripts, usernames, device identifiers, absolute paths, secrets, raw telemetry, WAV evidence, screenshots from test results, traces, or `.xcresult` bundles.
- Successful benchmark runners publish only their compact privacy-safe record. They never commit or push it automatically.

## Pull request checklist

- [ ] The change has one clear purpose.
- [ ] The Xcode project was regenerated after a `project.yml` or file-membership change.
- [ ] `scripts/dev.sh check` ran, and the pull request says what it skipped.
- [ ] Public facts and active documentation match the implementation.
- [ ] No generated build output or private evidence is tracked.
- [ ] The pull request explains test coverage and any intentionally deferred device, model, or UI acceptance.

For architecture and ownership, use [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) and the [native engineering rules](docs/reference/native-engineering.md). Security-sensitive reports should use GitHub's [private security advisory form](https://github.com/PowerBeef/Vocello/security/advisories/new).
