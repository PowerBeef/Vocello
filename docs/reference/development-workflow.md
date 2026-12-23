---
status: active
owner: release-qa
reviewed: 2026-12-23
summary: Codex setup, day-to-day commands, dependency policy, testing, CI, reviewer roles and the separate Antigravity integration.
sourceOfTruth:
  - scripts/dev.sh
  - scripts/replay_build.py
  - scripts/project_storage.py
  - scripts/development_workflow.py
  - scripts/workflow_diagnostics.py
  - scripts/lib/ui_lane_data.py
  - scripts/ci/classify_changes.py
  - .github/workflows/ci.yml
  - config/toolchain.json
  - scripts/install_pinned_tools.sh
  - scripts/lib/ios_platform_preflight.py
  - scripts/supply_chain_contract.py
---
# Development workflow

Start with [AGENTS.md](../../AGENTS.md) and the [checkpoint](../development-progress.md#resume-now).
Use [Codex setup](#codex-setup-and-tool-routing) for a new session and [Daily loop](#daily-loop)
to route a change. The local checks provide early feedback. Push CI on `main` owns the required
verdict. The [commit lint](#the-commit-lint) is also callable without client hooks.

## New Mac setup

A fresh clone contains the whole project: source, the tracked Xcode project and schemes, contracts,
scripts, CI, `AGENTS.md` and the Codex and Antigravity configurations. What it cannot contain is the machine:
Xcode and its downloadable components, command-line tools, Python and Node toolchains, credentials,
signing identities, privacy grants, downloaded models and caches. This guide sets those up in order.
Use `config/toolchain.json` for exact pins. Setup examples that install tools, download components,
change global settings or authenticate are maintainer operations and require authorization.

```sh
git clone https://github.com/PowerBeef/Vocello.git
cd Vocello
```

### 1. Xcode and its components

- An Apple Silicon Mac on macOS 26 or newer with **full Xcode**; the Command Line Tools alone cannot
  build any product. CI pins `Xcode 27.2` / `Swift 6.4.2` in `config/toolchain.json` (`native.xcode`,
  `native.swift`) on GitHub's GA `xcode-27` runner image (DW-04 cutover on 2026-11-20). If a newer
  local Xcode point release is installed than the pin, push CI stays the judge and the on-demand
  report-only `xcode-preview.yml` (`workflow_dispatch`) shows differences against newer Xcode 27.x releases on the runner.
- Select it and finish its first launch:

  ```sh
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  xcodebuild -runFirstLaunch
  ```

- Xcode compiles the ahead-of-time Metal 4 shader bundle (`VocelloMetal4Shaders`). Xcode 27 ships the
  Metal toolchain as a separate one-time download:
  `xcodebuild -downloadComponent MetalToolchain`.
- The phone-free iOS compile (`scripts/dev.sh ios`) needs the iOS platform component:
  `xcodebuild -downloadPlatform iOS -architectureVariant arm64`, then
  `python3 scripts/lib/ios_platform_preflight.py check`. The repository never downloads it for you
  and never uses it to run a Simulator.

### 2. Command-line tools (Homebrew plus the pinned installer)

Homebrew supplies the general tools; the four tools whose exact version matters to the build come
from the repository's SHA-pinned installer instead:

```sh
brew install gh python node@24
./scripts/install_pinned_tools.sh
./scripts/install_pinned_tools.sh swiftlint ruff   # optional: the local lints CI gates
cat >> ~/.zprofile <<'EOF'
export PATH="$HOME/.qwenvoice-pinned-tools/bin:/opt/homebrew/opt/node@24/bin:$PATH"
EOF
exec zsh -l        # reload PATH, then check: which xcodegen rg python3 node
gh auth login
```

`./scripts/install_pinned_tools.sh` downloads xcodegen, ripgrep, xcbeautify and shellcheck from the
release artifacts pinned in `config/toolchain.json`, verifies each SHA-256 and installs them into
`~/.qwenvoice-pinned-tools/bin`; CI runs the same script, and naming other pinned tools (such as `gh`)
installs those instead. Keep that directory first on `PATH` so a Homebrew copy never shadows it:
xcodegen's version decides the bytes of the generated Xcode project. xcodegen is needed on the very
first build even if you never edit `project.yml`, because the build scripts regenerate the project
whenever their generation stamp under `build/` is missing; `rg` is required by
`scripts/repo_invariants.sh` and the contract gate. `node@24` is keg-only, hence its `PATH` entry.
SwiftLint and ruff are optional locally and pinned the same way (installed only when named):
`scripts/dev.sh lint` runs SwiftLint on changed files and reports it missing or not the pinned
version, and `python3 scripts/lint_baseline.py <shellcheck|ruff|swiftlint|pyright>` runs the gate CI's
`contracts` job runs against `config/lint-baseline/`. `gh` is the CI and release interface (`gh run watch`).

Keep the release CLI separate from the ordinary `gh` used for CI reads. Install the reviewed
release version once and check it without changing the shell profile.

```sh
scripts/install_pinned_tools.sh --prefix "$HOME/.qwenvoice-pinned-tools/release/bin" gh
scripts/dev.sh release-tools
```

For an explicitly authorized release command, put that directory first on its process PATH.
Daily commands continue to use the existing PATH. Install the optional local Pyright with
`npm --prefix config/pyright ci --ignore-scripts`. The dev router discovers it automatically.
For a direct invocation, put `config/pyright/node_modules/.bin` first on PATH. The tool manifest,
npm lock with integrity hashes and `config/toolchain.json` version must agree.

### 3. Python

The tooling needs Python 3.11 or newer as `python3`, ahead of Apple's `/usr/bin/python3` on `PATH`;
Homebrew's `python` provides it (`which python3` should print `/opt/homebrew/bin/python3`). The test
suite also needs numpy, pytest and pytest-xdist at the pinned versions; this reads them from the
manifest exactly as CI does:

```sh
python3 -m pip install --user --break-system-packages --require-hashes -r config/ci-python-requirements.txt
```

Homebrew marks its Python as externally managed; `--user` installs the pins into your user
site-packages without touching Homebrew's files (CI passes the same flag). The scripts always run
`python3 -m pytest`, so the user `bin` directory does not need to be on `PATH`. After a Homebrew Python
upgrade to a new minor version, run the command again. Audio QC models run in their own pinned
venvs under `build/cache/qc/runtimes/`, never in this interpreter; see [`qc.md`](qc.md).

### 4. Website

```sh
npm --prefix website ci
npm --prefix website exec playwright install chromium webkit  # Linux CI adds --with-deps
npm --prefix website run check
```

Node and npm pin only their major version (`config/toolchain.json` `website.node` 24, `website.npm`
11): CI's `setup-node` takes the latest 24.x with its bundled npm, and Homebrew's `node@24` follows the
same line, so `scripts/dev.sh ci` and `supply_chain_contract.py --installed website` pass on it. The
website lock fixes every installed version. `@types/react`, `@types/react-dom` and `globals` admit
patch updates on a lock refresh. ESLint, its plugins, TypeScript and Playwright remain exact.
The React, Vite and analytics packages retain their existing compatible ranges. Vercel deploys through its Git
integration; `vercel link --repo` is needed only to use the Vercel CLI.

`npm ci` does not download Playwright's browser builds, and the check's last part, the browser
tests, needs chromium, the chromium headless shell and webkit. `scripts/dev.sh doctor` reports
whether the revisions from the installed `playwright-core/browsers.json` have completion markers
in the selected cache (explicit `PLAYWRIGHT_BROWSERS_PATH`, then an existing project-local
`.local-browsers` directory, then the shared platform cache) in
one line and as `websiteBrowsers` in `--json`. When `scripts/dev.sh check` or `ci` reaches the
website check on a host without them, it stops before the step, names the missing builds and the
install command (`npm --prefix website exec playwright install chromium webkit`) and installs
nothing. A download needs maintainer approval. For an approved project-local installation use
`PLAYWRIGHT_BROWSERS_PATH=0 node website/node_modules/playwright/cli.js install chromium webkit`.
The website scripts recognize this cache automatically. It lives under ignored `node_modules`
and a clean `npm ci` removes it. Only the browser suite proves launch and page behavior.

### 5. Git

Set a global identity (`git config --global user.name …` and `user.email …`) and do not add a
repository-local override. HTTPS credentials come from `gh auth login` or the macOS keychain. There
are no Git hooks, submodules or LFS files. Codex and Antigravity supply supplementary hooks. Release tags must be
signed and GitHub-verified (`git tag -s`), so configure a signing key only if you cut releases
([`macos-release-qa.md`](macos-release-qa.md)).

### 6. First run

```sh
scripts/dev.sh status
python3 scripts/supply_chain_contract.py --installed native     # passes when local Xcode matches config/toolchain.json (a newer local Xcode shows as drift)
python3 scripts/supply_chain_contract.py --installed website    # any Node 24.x / npm 11.x passes
scripts/dev.sh check                                            # first run: regenerate, resolve packages, cold build
scripts/dev.sh build && scripts/dev.sh run
```

`check` selects work from changed paths. The first native build can require network access
for Swift packages. Later builds reuse the caches under `build/`. Allow 42 GiB free for
local builds and aim for 60 GiB before a long session. Rebuild caches on a new machine.
The private studies and archives under `build/private/qc/` need separate preservation.
See [safe cleanup and recovery](privacy-storage.md#safe-cleanup-and-recovery).

### 7. Signing, permissions, models and devices

- **Signing.** Local macOS builds sign with the first Apple Development identity in the keychain and
  fall back to ad-hoc with a warning (ad-hoc grants for microphone and speech reset on every rebuild).
  Sign in under Xcode → Settings → Accounts, or import the old Mac's certificate together with its
  private key. Release signing lives only in CI secrets.
- **Permissions.** Run `scripts/permissions_doctor.sh` and follow
  [`macos-app-guide.md` §7](macos-app-guide.md#7-macos-permissions-tcc): the UI-test runner's System Audio Recording and
  Accessibility grants are added by hand in System Settings, and reading the privacy database needs
  Full Disk Access for the terminal. macOS UI lanes also need Automation Mode without a password
  prompt: run `sudo automationmodetool enable-automationmode-without-authentication` once, and keep
  the session unlocked while a lane runs.
- **Models.** The apps download the production catalog on first use into
  `~/Library/Application Support/QwenVoice`. Test fixtures come from `scripts/macos_test.sh models
  ensure` on explicit request; copying that folder from the old Mac also works.
- **iPhone.** Device lanes need an Apple Development identity with its key, an iPhone paired with and
  trusting this Mac, and Developer Mode enabled on the phone ([`ios-device-testing.md`](ios-device-testing.md)).
  After initial pairing, use [wireless device testing](ios-device-testing.md#wireless-testing-and-benchmarking)
  by default. Check the unlocked phone with `scripts/ios_device.sh connection`. Only the
  Instruments profiling lane needs a cable for routine development. For unattended XCUITest,
  the maintainer enters any automation code on the iPhone. If requested, follow the
  [Auto-Lock procedure](ios-device-testing.md#explicit-screen-protection-after-device-work)
  before and after the session. With the Apple ID signed in under Xcode → Settings →
  Accounts, the first `scripts/ios_device.sh build` creates the team development provisioning profile.

### 8. Codex or Antigravity

Open the repository root in Codex. Run `scripts/dev.sh doctor --json` and follow
[Codex setup and tool routing](#codex-setup-and-tool-routing). The Antigravity route remains available.

Open the clone in Antigravity at the repository root; Antigravity automatically discovers `AGENTS.md`,
`website/AGENTS.md` (when touching website files), `.agents/hooks.json` and the workspace plugin
under `.agents/plugins/vocello/` (glob-triggered domain rules, seven `vocello-*` skills and two
read-only subagents). Verify hooks and discovery in a fresh session following the
[fresh-session procedure](#antigravity-setup-and-tool-routing).

`scripts/dev.sh doctor --json` inventories prerequisites without installing anything, downloading
models or touching devices: tools and their pins, the selected Python and its test packages,
Playwright's browser builds for the website check and both clients' harness files.
Detect MCP tools in the live session.

The maintainer's global Antigravity toolset (optional MCP servers, plugins, `browser` subagent,
and CLIs) is assistance, never a CI dependency; see the unified routing table and boundaries under
[Antigravity setup and tool routing](#antigravity-setup-and-tool-routing).

- **Terminal sandbox:** Antigravity's default sandbox hides host paths outside the repository.
  Allowlist read access to `~/.qwenvoice-pinned-tools`, `~/Library/Python`,
  `~/Library/Caches/ms-playwright` and `~/Library/Application Support/QwenVoice`, plus read/write
  access to `~/Library/Caches/Vocello` (`native-build.lock`), so deterministic checks run smoothly
  inside the sandbox; commands needing Xcode, CoreDevice, Keychain or network run outside the sandbox
  with prefix-matchable command shapes.
- **Symbol server (`buildServer.json`):** `buildServer.json` is gitignored because it holds machine
  paths. When explicitly setting up an installed `xcode-build-server` for `sourcekit-lsp`, target
  the warm `build/cache/xcode/macos` arena. Optional setup never replaces pinned repository tools or
  authorizes installation/repinning.

### Troubleshooting

- A build that fails on missing Xcode stat caches right after a disk cleanup means `build/cache` was
  deleted: rebuild with `scripts/dev.sh ci` or the individual lanes. The LSP stays broken until the
  `build/cache/xcode/macos` arena is rebuilt.
- `xcodegen` not found: the pinned tools directory is not on `PATH` (section 2).
- If iOS compilation stops at preflight, run `python3 scripts/lib/ios_platform_preflight.py check --json`.
  A restricted shell can prevent an inventory query. [Check the error code](ios-device-testing.md#host-toolchain-prerequisite)
  before considering any component download.

## Daily loop

Before a private inference experiment, inspect the [current checkpoint](../development-progress.md#resume-now)
and [reuse the two replay slots](#private-replay-builds). A normal source edit uses the
ordinary development commands below.

```sh
scripts/dev.sh storage --json         # on demand, scans this checkout and reports free volume space
scripts/dev.sh check --dry-run       # what the dirty tree needs
scripts/dev.sh check                 # lint, contracts, selected Python tests, native lanes touched
scripts/dev.sh check --since origin/main  # the same over an unpushed batch of commits
scripts/dev.sh test --only RequestLocalSamplingPolicyTests  # accepts --repeat N
scripts/dev.sh test --ios            # iOS logic tests on the Mac
scripts/dev.sh test --metal --only MimiCodecMetal4Tests
scripts/dev.sh qc runtimes verify    # local evaluator inventory and receipts
scripts/dev.sh release-tools         # verify the dedicated gh pin without authenticating
scripts/dev.sh py                    # Python consumers of the changed tooling (--all, --lane, or modules)
scripts/dev.sh contracts             # the contract gate alone (check_project_inputs.sh --local)
scripts/dev.sh lint                  # changed-file advisory SwiftLint, ruff/pyright, shellcheck, privacy
scripts/dev.sh build                 # warm incremental build, use scripts/dev.sh run to launch
./scripts/build.sh cli && build/vocello models list  # the development CLI
npm --prefix website run check       # the website's lint, tests, build and browser tests
scripts/hooks/commit_lint.sh --staged  # the commit safeguard, callable directly
scripts/dev.sh ios                   # generic device SDK, optional --fast for a quick compile
scripts/dev.sh ios --ui              # compile the three iOS UI test bundles without execution
scripts/dev.sh ios --diagnostics     # separate unsigned check of the device runner and internal probe
scripts/dev.sh regen                 # regenerate roadmap render, docs index, catalog, inventories, charts, attributions
scripts/dev.sh ci                    # serial replay of the local equivalents of push checks
```

Stage explicit assigned paths, check the staged diff, run the commit lint and commit on local
`main`. A push needs an explicit request that includes queued commits.

Before pushing a batch, use `scripts/dev.sh check --since origin/main --dry-run --json`
to see the combined scope. Run `scripts/dev.sh check --since origin/main` for that scope.
After an authorized fast-forward push, match the `push` run on `main` to the full commit SHA.
Watch that run with `gh run watch RUN_ID --exit-status` in the background and verify the
`CI required` job. Report skipped jobs separately. A previous green run, even on the same
build number, only covers its own commit. Reruns and manual dispatch require explicit approval.

To find the run, use the SHA you pushed even if local work has advanced.
If GitHub has not listed the run yet, repeat the lookup. A second push to
`main` cancels an unfinished push run, so wait for the verdict when
both commits need CI evidence.

```sh
gh run list --workflow ci.yml --event push --branch main --commit FULL_SHA --json databaseId,headSha,status,conclusion
gh run watch RUN_ID --exit-status
gh run view RUN_ID --json headSha,jobs --jq '{sha: .headSha, jobs: [.jobs[] | {name, conclusion}]}'
```

`scripts/ci/classify_changes.py` supplies shared routing. The local router adds a synthetic
`metal-test` for changes to `.swift`, `.metal` or `.h` under `Packages/VocelloMetal4Core/`.
The static `scripts/dev.sh ci` sequence and the required Mac push job also run it.
On Apple10+ with the `metalReceipt` or `native` Xcode and Swift pair in
`config/toolchain.json`, use `scripts/dev.sh check --record-metal-receipt`
after a package edit. This runs the selected synthetic tests first, updates the
[source-bound receipt](testing-runbook.md#metal-4-package-tests) on success and
checks the result with the other changes. Review and include the receipt with the
change so CI can account for an unavailable GPU. The ordinary `check` remains
read-only with respect to that receipt.

For local changes confined to Swift files in the Metal package test target
and its receipt, the full synthetic Metal suite covers the native code.
The local plan keeps lint, privacy and contract checks. It omits unrelated
host XCTest and CLI builds. Mixed edits retain their usual checks, including
host and CLI validation for engine sources. Push CI is unchanged.

`scripts/dev.sh check` compiles the affected XCUITest bundles through
`scripts/build_ui_test_bundles.sh`. Mixed Mac and iOS edits, shared UI helpers and
`project.yml` select `all`. Single-platform edits select that platform, including the StoreKit
fixture used by the iOS purchase bundle. This step only compiles the tests.

The check builds `vocello` with `./scripts/build.sh cli --version` for changes to `project.yml`,
owned packages and the source or resource paths in the CLI target's dependency graph.
The graph includes shared files that other targets compile by path. A change inside a
source directory can trigger a build even if an exclusion later removes that file.
Push CI compiles all four UI test bundles too (`VocelloMacUI`, `VocelloiOSUI`, `VocelloiOSPurchaseUI`, and `VocelloiOSCandidateUI`; `--gate`, after the deterministic builds in their arenas) and never
runs them. XCUITest-only sources never reach the `swift` lane, since no deterministic bundle or TSan
subset compiles them: `Tests/VocelloMacUITests` routes to `macos_ui`, which runs `macos-tests` for
the bundle compile alone, and `Tests/VocelloiOSUITests` routes to `ios_ui` alone (skipping
`build_foundation_targets.sh` and running only `build_ui_test_bundles.sh ios --gate`;
`Tests/UIAutomationSupport` stays a `swift` input because `VocelloCoreTests` compiles part of it).
On a push, CI diffs each lane against the last run on the
branch in which that lane's job passed (not against the previous push), because `cancel-in-progress`
can drop a superseded push's run and the lanes it owed must still run on the next push; a lane with
no prior green run always runs. Locally the lanes come from the dirty tree, and a clean tree routes
no lane (`--since origin/main` plans for committed work): `swift` runs the macOS
test bundles, `ios` runs the generic compile, `python` runs the Python selection, `website`
runs `npm --prefix website run check`. Push CI also runs the TSan subset with `swift`; the local
check does not.

The `swift` lane uses `core-test --only` for classes declared in changed host test files and
classes whose sources name a changed data file, such as `config/ios-memory-budget-policy.json`.
If a changed host test file was deleted or declares no `XCTestCase` class, the router runs the
full `scripts/macos_test.sh test` suite. This covers helpers and extensions even when another
file in the same change declares a selectable class. XCUITest files use their own build route.

The full host suite also covers product Swift, lane scripts and their imports, build and
toolchain configs, project and workflow files, and fixtures whose readers cannot be narrowed
to host test classes. The Qwen3 facade tests run together. A host lane that would otherwise
schedule nothing runs the full suite.

The Python baseline checks include tracked sources plus any selected untracked
Python additions before staging. Pyright keeps its `scripts/` scope. Ruff
also covers Python elsewhere. A scoped check leaves unrelated new files
out. This extension cannot update a baseline. For audio changes use the
[QC test selection guide](qc.md#choose-the-smallest-audio-check).

The Python test selection follows the import graph CI builds (`scripts/ci/classify_changes.py`) in
in reverse. A changed module reaches its transitive importers. Local selection and CI
resolve concrete QC submodules and preserve research consumers. Package initializers,
dynamic runner selection and missing sources require broader checks. A test module runs when it is
one of those files, or names the changed file or one of them by file name or repository path. Name
matching is one step deep and never iterated; only when no test imports or names an input do the
scripts that name it stand in for it, one step further. A change to `development_workflow.py` or
`ci/classify_changes.py` always runs both routing suites. An input with no test consumer, and shared
tooling (`scripts/lib/`, `scripts/tests/fixtures/`, `scripts/tests/conftest.py`, `pytest.ini`,
`config/toolchain.json`, `config/build-output-policy.json`), run the whole suite. A config or roadmap
edit selects a handful of modules, so a test that reaches its input only through another script can
be missed locally; the Linux CI job still runs the whole suite.

## The commit lint

`scripts/hooks/commit_lint.sh` is shared by the Codex and Antigravity adapters.
Run `scripts/hooks/commit_lint.sh --staged` on the exact staged set. It requires
branch `main` in the main checkout, or a `subagent-*`, `swarm-*` or `worktree-*` branch in a
registered linked worktree; pushes only from `main` in the main checkout; a whitespace-clean staged
diff (`git diff --cached --check`); and a clean `scripts/privacy_scan.py --staged` (no developer home
path, no credential-shaped token, no key file). It never builds or tests.

Two checks only advise. Each returns a warning, never a block, and a message the hook cannot read
(an editor, a computed or reused message) skips it:

- behaviour-bearing Swift committed without the Swift review's trailer (see Operating defaults);
- while `config/roadmap.json` records a freeze (`focusLock.freeze`), a commit whose subject names
  no item of the focus plan. Use the active ID in the subject, currently `R400-10`. It is the rule `roadmap.py validate` applies to
  every commit after the freeze, said before the commit exists; the plan's open and archived items
  and their legacy ids count.

For non-trivial commits, include a concise structured commit body (`Why / Verified / Known limits`)
alongside any `Reviewed-by:` trailer so `git log` carries the verification trail without bloating
`docs/development-progress.md`.

Two more guards (`policy_guard.sh` and `generated_file_guard.sh`) block Simulator destinations,
whole-cache deletion, force pushes, pushes of any ref but `main`, hand-made branches, broad staging,
`git commit -a`, stashing, `project.pbxproj` writes and hand edits of generated files. Staging is
judged on the parsed command, so every spelling is refused:

- `git add` with `-A`, `--all`, `-u` or `--update` anywhere among its options, or with a pathspec
  that names the current directory, a parent or the whole tree (`.`, `./`, `..`, `:/`, `:(top)`,
  `*`, `"$PWD"`, an exclusion such as `:!docs`);
- `git commit -a` or `--all`, alone or in a cluster such as `-am`;
- every `git stash` but `list` and `show`.

Named files, directories and globs below the current directory, and computed paths such as
`"$file"`, stay allowed. A command one of the policy parsers (git, build-output and project-file,
Simulator) cannot read is refused with the reason, never allowed unjudged: run it in a simpler
form, one command per call. `scripts/tests/test_agent_hooks.py` pins all of them.

## The contract gate

`./scripts/check_project_inputs.sh` runs every deterministic contract: build-output policy, generated
schemes, CLI identity, localization, saved-voice lifecycle, entitlements, support contact, public facts
(`scripts/public_facts_contract.py`: release identity, README and website copy), attribution, runtime
security (debug knobs, concurrency registry, TSan policy), owned-runtime inventory, backend wiring,
model catalog and host availability, iOS storage protection, supply chain, release steps, benchmark
history, README charts, the text-level delivery-instruction copy and audio QC take inputs (script
pool, calibration-take policy), the roadmap, the documentation index (`docs/INDEX.md`, fresh
against `python3 scripts/docs_index.py render`), active guides' `sourceOfTruth` references,
the exact product-invariant greps in `scripts/repo_invariants.sh`, the privacy scan, and the Python suite.
`scripts/lib/contract_gate.py` lists the validators and runs them in parallel, one per core, printing
each one's output as one block in their fixed order; every validator runs even after one fails, and
any failure fails the gate (about 3 s, where running them one after another took about 11 s).

With `--local`, a validator runs only when a changed path falls under the inputs `contract_gate.py`
declares for it (its script, the modules it imports, the files and directories it reads or tests for
existence), and one line says how many were skipped. A validator whose result also depends on every
tracked file, Git history or the date always runs. This includes the build-output policy,
runtime security, `roadmap.py validate`, the documentation check, `repo_invariants.sh` and the
privacy scan. The documentation check catches a deleted source even when its guide is unchanged.
Everything runs on a clean tree, when Git cannot list the changes or when the gate itself changed.
The changed paths are the dirty tree (renames as both sides) plus
`check --since` work, or `QVOICE_CHANGED_PATHS` (one path per line) when a caller sets it. CI, the
release and `scripts/dev.sh ci` never pass `--local`, so they run every validator. A validator that
starts reading a new path updates its entry in `contract_gate.py` in the same change.

`--python all|selected|none` picks the Python lane: `all` (the default) runs the whole suite;
`selected` runs the modules the dirty tree affects; `none` runs the contracts without the suite.
`--local` is `selected` plus the validator selection above, and is refused when `CI` or
`GITHUB_ACTIONS` is set. This is also how
`scripts/dev.sh check` gets its Python tests: it never calls pytest itself but runs
`./scripts/check_project_inputs.sh --local`, whose `selected` lane calls
`scripts/development_workflow.py py`. `QVOICE_GATES=quick` makes the `all` lane skip the suite outside
CI while nothing under `scripts/` or `config/` is dirty.

## Lint and warnings

`scripts/dev.sh lint` and `check` examine whitespace in the working tree
and index separately. Both check untracked files against `/dev/null`.
`check --since REF` adds `git diff --check REF...HEAD`. An explicit `--paths` selection
scopes the whitespace checks to those paths, including deletions.

Lint also runs the privacy scan, shellcheck for changed shell scripts and the Ruff
and Pyright baseline gates when Python files change. SwiftLint uses the same
`.swiftlint.yml` inclusion and exclusion lists as CI for changed Swift files,
including both owned packages and new files. Formatting stays with Xcode.
See `config/toolchain.json` for pins. The runner reports missing shellcheck and SwiftLint
and prints the installed SwiftLint version if it differs from the pin. Owned Xcode targets compile with `SWIFT_TREAT_WARNINGS_AS_ERRORS`, so a new
warning fails the local build before it reaches CI. Flaky tests go into `config/test-quarantine.json`
(`Tests/VocelloCoreTests/TestQuarantine.swift` for XCTest, the pytest node id for Python); push CI
sets `VOCELLO_QUARANTINE=1` and skips them, nightly runs them, and `scripts/repo_invariants.sh`
fails once an entry is 30 days old.

CI's `contracts` job lints the whole tree through `scripts/lint_baseline.py`: shellcheck
(`-x -S warning`) over every tracked shell script, ruff over every tracked Python file with only
defect rules selected in `ruff.toml`: syntax errors (`E9`), pyflakes (`F`), invalid escapes (`W6`),
pylint's errors (`PLE`), mutable defaults (`B006`) and debugger calls (`T10`); the file records why
the style families stay out (Python 3.11; 3.9 for the hooks and `scripts/select_python.py`), and
SwiftLint's `.swiftlint.yml` rules over every tracked Swift file its
`excluded` list leaves in (`Sources/`, `Tests/`, `scripts/`, and `Packages/VocelloQwen3Core/` except
the upstream-identical `Mimi/Conv.swift`; includes custom rule `no_if_debug`). All three are
SHA-pinned in `config/toolchain.json` (`artifactPins`; the runner installs the `-linux-x86_64`
entries, for SwiftLint its fully static binary, which needs no Swift toolchain because none of the
rules uses SourceKit). Pyright follows in `pyrightconfig.json`'s basic mode over the tracked
`scripts/` Python, at the npm version in `npmPins`, against a fresh interpreter with no packages so
its findings never depend on the host; its import-resolution rules are therefore not judged. Only a
finding absent from `config/lint-baseline/<tool>.json` fails; the
SwiftLint, shellcheck and Ruff baselines are empty (0 findings), so any new finding of their rules fails. A
finding is keyed by file, rule and the text of its line, not its line number, so editing a line that
carries a baselined finding makes it new: fix it then. The baselines only shrink: `python3
scripts/lint_baseline.py shellcheck|ruff|swiftlint|pyright` reproduces the gate locally and names entries
that no longer occur, `--update` removes them, and nothing adds one.

## Python tests

`scripts/dev.sh` and the contract gate (`scripts/check_project_inputs.sh`) each select an
already-installed Python and propagate it to their child commands. Both source
`scripts/lib/python.sh`, which exports `VOCELLO_PYTHON` from `scripts/select_python.py` and puts the
repository shim (`scripts/lib/python-bin`) first on `PATH`, so every `python3` of the gate, of its
validators and of the Python suite runs on the selected interpreter. The release preflight, the
lanes and a direct call therefore reach the gate with the right interpreter without going through
`scripts/dev.sh`, even when the shell's bare `python3` has no pytest.
Direct `vocello bench` runs in this checkout also resolve `scripts/select_python.py` once
for the summary, delivery and history helpers. They check delivery analysis before clearing
diagnostics. `--no-summary` and `--telemetry off` skip those Python helpers.
To choose an interpreter for a single invocation, use
`VOCELLO_PYTHON=/absolute/path/to/python3 scripts/dev.sh ...`. An unavailable override stops
the command. Selection leaves the host PATH and installed packages unchanged.
`scripts/dev.sh doctor --json` reports the executable, package versions and pin compatibility.
Keep CI's declared Python environment; a missing local package is a prerequisite failure, not a
reason to skip tests. Other standalone `python3` commands still use the caller's shell environment.

pytest with `pytest-xdist` (`-n auto`), both pinned in `config/toolchain.json`. The whole suite runs
in about 65 to 90 seconds on the development Mac (Mac mini M6). `scripts/tests/conftest.py` marks
modules by name: `research` (audio, delivery, prosody and device-analysis tooling) runs when those
paths change and nightly. No module needs the macOS host: the benchmark publisher's host probes
(`swift -e`, `devicectl`) are mocked in its tests, so every module runs on Linux. Linux jobs run on
`ubuntu-24.04` (its Python 3.12), never `ubuntu-latest`, so an image migration cannot move the
interpreter under the gate; move the label deliberately. Every run prints its slowest
tests; a test that outgrows its lane moves, it does not slow every push. `pytest.ini` already passes
`-q`; adding another `-q` drops the summary line, so judge a run by pytest's exit code.

## CI

| Job | Runner | Runs when | Warm / cold |
| --- | --- | --- | --- |
| `changes` | ubuntu | always | seconds |
| `contracts` | ubuntu | always | about 1 min: the action-pin check (`supply_chain_contract.py`) first, then the complete deterministic contract gate (`check_project_inputs.sh --python none`: product contracts, invariants, privacy scan, work authority, benchmark history), then the shellcheck, ruff, SwiftLint and Pyright gates, each failing on findings absent from `config/lint-baseline/` (`scripts/lint_baseline.py`) |
| `python` | ubuntu | Python paths, contracts, workflow files | 3 to 4 min: product and tooling tests; research tests when routed |
| `macos-tests` | xcode-27 | never on a pull request; Swift compile inputs, build configs, the lane's own scripts and the `scripts/` modules their Python imports; also macOS XCUITest sources (`macos_ui`), which run only the bundle compile | cached DerivedData, macOS bundles, standalone synthetic Metal tests on the Swift route, CLI identity (`-Onone`, same settings as the bundles, about 30 s), then `build_ui_test_bundles.sh macos --gate` compiles the macOS XCUITest bundle in the same arena (build only) |
| `macos-tsan` | xcode-27 | never on a pull request; the `swift` lane only (never `macos_ui`) | cached `macos-tsan` DerivedData; `scripts/macos_test.sh tsan`, the deterministic core bundles under ThreadSanitizer, blocking since 2026-09-14 (`config/tsan-policy.json`); 5 to 11 min on a second runner |
| `ios-compile` | xcode-27 | never on a pull request; iOS compile inputs (`ios`) or iOS XCUITest-only sources (`ios_ui`) | cached DerivedData; `ios` runs `build_foundation_targets.sh ios --incremental` at `-Onone` (`QVOICE_FOUNDATION_SWIFT_OPTIMIZATION`) then `build_ui_test_bundles.sh ios --gate` unsigned in the same arena; `ios_ui` skips foundation targets and compiles only the iOS XCUITest bundles (build only) |
| `website` | ubuntu | `website/` | about 1 min |
| `dependency-submission` | ubuntu | push only (skipped on dispatch and pull requests) | seconds: `scripts/swift_dependency_snapshot.py` submitted to the GitHub dependency graph; needed by `CI required`, which it fails only when the snapshot cannot be generated: a failed or stalled POST (bounded at two minutes) is a warning annotation (BKL-58) |
| `CI required` | ubuntu | always | the branch-protection context; skipped lanes count as passed |

`ci.yml` triggers on `push` to `main`, on `workflow_dispatch` and on `pull_request` against `main`.
Own work still goes straight to `main`; the pull-request lane (PA-23) exists for Dependabot and outside
contributors. It is `pull_request`, never `pull_request_target`: the PR's code runs with the
workflow's read-only token and no secrets, routed on its diff against the base, and only the Linux
jobs (`contracts`, `python`, `website`) can run; every macOS job and the dependency submission skip
by event, so `CI required` on a PR aggregates the Linux lanes and the push to `main` after merging
runs the Mac lanes. Pull-request runs never count as a lane's green base. The weekly watch proposes
action SHAs and version comments together with `config/toolchain.json`. Dependabot version PRs stay
off for actions, both owned Swift packages and Pyright. The website keeps its grouped npm updates.
For a reviewed manual action update, align every occurrence, run
`python3 scripts/supply_chain_contract.py --sync-actions` and include the manifest in the same commit.
CI never writes back. Concurrency is keyed on the event name
and the ref, so a newer push cancels the previous push run, a PR update cancels only that PR's run,
and a manual measurement dispatch never cancels the gate run for a commit. `scripts/dev.sh ci` replays that job
graph serially: project regeneration, the complete `check_project_inputs.sh` (the Linux `contracts`
job runs it with `--python none`), the four `lint_baseline.py` gates, `scripts/macos_test.sh test`, `scripts/macos_test.sh tsan`, the
CLI version identity, `build_foundation_targets.sh ios --incremental`, `build_ui_test_bundles.sh all
--gate`, the website supply-chain
check and `npm --prefix website run check`. It is a superset rather than a byte-identical replay: it
skips no lane by routing, and it runs the whole Python suite inside the gate in one process where CI
splits it into `-m "not research"` plus an optional `-m research` on Linux.

Only push CI's own inputs (`.github/workflows/ci.yml`, `.github/actions/**`,
`scripts/ci/classify_changes.py`) force the three native lanes; the other workflow files route to
the Python lane, whose supply-chain tests check their pins. A lane skipped inside a green run
advances that lane's base, so a rarely-run lane never drags the others back. Caches use unique per-run keys (`<platform>-xcode<version>-<dependency graph>-<ISO week>-<run_id>-<run_attempt>`)
and save on a passing job when no current-ISO-week cache was restored **or** more than 200 Swift
files recompiled (a failed build never becomes a snapshot), so the first run of each week (or of a
new dependency graph or broad recompile) refreshes the store while keeping generations bounded; the
shared package checkout has its own cache keyed on the two
`Package.resolved` digests. `scripts/ci/restore_mtimes.py` gives tracked files their commit mtimes
so Xcode's task signatures hit. Dispatch with `cold: true` to skip the restore. `nightly.yml` (04:00
UTC and on dispatch) runs a cold pass of the TSan subset (`tsan`), the synthetic Metal suite
(`metal-tests`), the complete Python suite
(`python-full`) and cold compiles of both platforms (`foundation-cold`, which compiles both the
macOS and iOS apps plus policy tests optimized `-O wholemodule` with warnings as errors); a failure keeps one open issue labelled `nightly`,
titled "Nightly lane failing", commenting on it rather than filing a second
(`scripts/ci/failure_issue.py`). Its report-only jobs file no issue and gate nothing: `coverage`,
`migration-warnings`, `shipped-config` (`scripts/macos_test.sh test --shipped-config`: owned code
`-O` whole-module and the compatibility package in Release with testability) and `dead-code`, where
`scripts/dead_code_report.sh` compiles the macOS app,
the CLI and the iOS app into one scratch root with the index store kept (`QVOICE_INDEX_STORE=1`),
runs the pinned Periphery over all three schemes and keeps owned code only, and
`scripts/ci/periphery_report.py` summarizes the findings. `release-rehearsal.yml` runs weekly, on
dispatch and on pushes that touch release inputs: without secrets it installs the release toolchain
through `.github/actions/native-toolchain`, runs the ledgered `release.sh` (ad-hoc signed, not notarized)
and the packaged-DMG verification, and validates the release evidence locally; a failure keeps one
issue labelled `release-rehearsal`. `security.yml` (CodeQL, npm audit) runs weekly, on dispatch and
inside `release.yml` on the tagged commit. `xcode-preview.yml` (manual `workflow_dispatch`, report-only)
runs the deterministic suites on GitHub's `xcode-27` preview image, so a difference between the two
toolchains shows before a push meets it; it blocks nothing and files no issue.
`swift-dependency-watch.yml` (weekly, read-only) compares the exact Swift pins with upstream releases
and open Dependabot alerts under the [native pin policy](../../config/swift-dependency-update-policy.json).
It separately checks the 100 most recent releases per action for stable `vX.Y.Z` tags and retains
a coordinated patch after `git apply --check`. Run `python3 scripts/supply_chain_contract.py --propose-actions`
to print that patch locally using public GitHub reads. Review the changes and release notes before adoption.
Jobs on the pinned toolchain install it through `.github/actions/native-toolchain`; the preview
selects its image's newest Xcode 27 instead.

## Cache and generation policy

- `./scripts/regenerate_project.sh` (`--fast` is the historical spelling of the same default) runs
  XcodeGen and the two scheme renderers; `--verify` also runs the contract gate afterwards. Run it in
  the same commit as any file added, moved or deleted under a globbed Xcode target.
- `scripts/project_generation.py` computes one signature over specifications/includes, generator
  implementations/templates and sorted source/resource membership. Regeneration, build-cache
  freshness and local check planning use it. Added/deleted/renamed inputs and missing generated
  outputs regenerate; ordinary source content edits preserve incremental reuse.
- `./scripts/build_foundation_targets.sh ios --incremental` reuses the governed
  `build/cache/xcode/ios-device` DerivedData and matches physical-device Release optimization.
- macOS builds keep one arena per optimization level: `build/cache/xcode/macos` for the `-Onone`
  development app, CLI and deterministic test bundles, `build/cache/xcode/macos-optimized` for
  `scripts/build.sh cli-optimized`, every macOS XCUITest lane (compiled at `-O`) and the
  `build_ui_test_bundles.sh` compile check, which uses the lane's exact settings and the shared package
  checkout so it warms the lane's cache (about 10 s warm). An optimized build
  therefore never recompiles the `-Onone` arena; `build/vocello` points at whichever CLI built last.
  `scripts/macos_test.sh test` prints how many `SwiftCompile` tasks its build ran, the number that
  proves a warm cache locally and in CI.
- Internal diagnostic flags are target settings, keeping changes out of third-party packages. `scripts/macos_test.sh test --coverage` is an opt-in llvm-cov export and forces a full
  rebuild of the shared cache.
- Native Xcode/SwiftPM commands are serialized host-wide: `xcb_run`, SwiftPM resolution, the UI-bundle
  compile, the macOS XCTest bundle runs and the runtime `swift build`/`swift test` hold the native lock
  (`hostNativeLock` in `config/build-output-policy.json`, `~/Library/Caches/Vocello/native-build.lock`)
  across every checkout and worktree, and a waiter prints the holder each minute. Never clear caches to
  evade contention. `config/build-output-policy.json` owns every path under `build/`.

### Private replay builds

Run `scripts/dev.sh storage` when planning a heavy experiment. Its regular-file inventory
can take a minute. See the [local reserve and APFS accounting](privacy-storage.md#repository-build-output).
Keep two reusable optimized CLI builds under `build/cache/replay/`, one per engine.
Avoid copying a build tree into every study. Keep the inputs, output vectors, summaries,
failures and final evidence manifest under the unique study ID in `build/private/qc/`.

Use these slots for diagnosis. For [fresh output comparisons](telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal)
the reference is the signed 3.2.1 CLI. A local MLX build cannot replace it.

1. Start from the last verified study. Choose a new ID of 1–100 characters starting
   with a lowercase letter or digit. Use only lowercase letters, digits, underscores
   and hyphens. One unsealed study can contain one build per engine. Use a new ID
   and record the reason after a failure.
2. Metal uses committed `HEAD` and MLX uses the pinned `v3.2.1` commit. Uncommitted
   edits are excluded. To change an experiment, prepare a reviewed unified patch
   against that exact revision. Only existing Swift and Metal sources can change.
   Keep the patch in private storage.
3. Inspect the plan for the engine you need. These examples assume a local patch
   and the retained MLX package seed described in the checkpoint. Use the
   saved patch to inspect the previous experiment. For new work, substitute
   the new ID and the reviewed patch that implements the intended change.

```sh
scripts/dev.sh replay-build metal --study example-01 \
  --patch build/private/qc/r400-10-f0-feed-dec23-01/replay-source.patch --plan
scripts/dev.sh replay-build mlx --study example-01 \
  --packages-from build/private/qc/r400-10-f0-layers-dec23-01/mlx --plan
```

4. A cold slot needs a matching lockfile and populated Xcode package store.
   Point `--packages-from` at the source root containing the project lockfile.
   The default is the main checkout. A warm slot uses its own store. If the
   seed is absent or pins differ, locate a compatible retained source snapshot.
   Never change pins or fetch missing dependencies as part of cleanup.
5. Check the revision, patch digest, source list, pins and space. `--plan` does
   not apply the patch or build. Remove it to run the native-locked
   `scripts/build.sh cli-optimized` in a temporary source snapshot. Finish the
   replay using `build/cache/replay/metal/build/vocello` or
   `build/cache/replay/mlx/build/vocello` before reusing that slot. If another
   study needs this exact binary, specify `--retain-products` at build time.
   Keep its adjacent bundles with it.
6. Each build records its plan, patch, log, provenance and product hashes under
   `build/private/qc/STUDY/metal-build/` or `mlx-build/`. From that directory
   verify `shasum -a 256 -c SHA256SUMS`. A successful build receipt covers
   only the build. Record the inputs, outputs, failures and summary separately.
   Seal the study with `evidence.sha256` before citing it. Never seal mutable
   slot paths or edit a sealed study.

The builder checks the combined 5 GiB private cache budget before and after each build.
Budget 43 GiB free for a cold start. The initial check requires at least 256 MiB
of unused budget and adds the smaller of 3 GiB and the unused budget to the 40 GiB
reserve. The native build can also enforce its own floor. The builder removes staged source and
successful resolver scratch, then trims the verified slot's compiler intermediates when
less than 512 MiB of budget remains. The admission check cannot cap peak Xcode writes.
On interruption, inspect the build log, any leftover `work/` directory and the host
lock. Preserve the failure and the last verified study. A missing final checksum
list leaves the build unverified. Follow [safe cleanup and recovery](privacy-storage.md#safe-cleanup-and-recovery)
before reclaiming space. The 5 GiB budget excludes retained study files.

## Operating defaults

`AGENTS.md` owns the working agreement: the edit-verify-commit loop, push and authorization rules and
the review routing. `native-engineering.md` (Swift/runtime) and `tooling-and-evidence.md` (contracts,
CI, debugging, benchmarks, release) are referenced by glob-triggered domain rules under
`.agents/plugins/vocello/rules/` when matching files are touched. Read them directly when planning.

The Swift review (`vocello-swift-review`) checks the policy boundaries, then test adequacy for every
behavioural change: a test that fails when the fix is reverted, fakes that reach the changed code,
assertions on what happened rather than on a state another path also publishes, cancellation and
swallowed errors on error paths, and a named parity fixture or seeded canary for numerics. Record a
completed review in the commit message with the trailer `Reviewed-by: vocello-swift-review`
(`git commit --trailer 'Reviewed-by: vocello-swift-review'`); for an agent's commit reviewed before
integration, `git cherry-pick -n <sha>`, then `git commit -C <sha> --trailer '...'`. The commit lint
warns, never blocks, when a commit of Swift under `Sources/QwenVoiceCore`, `Sources/iOS`,
`Sources/Services`, `Sources/ViewModels` or `Packages/*/Sources` lacks it.

A script's structural permission to push `main` is not conversational authorization: pushes still
need the explicit request `AGENTS.md` requires. Preserve the original failure and investigate it
before a rerun; record the reason and the new run ID.

## Parallel agents and worktrees

Use selective parallelism for disjoint editing, research, review or triage. At most four agents may be
active including the lead, inheriting the selected model for editing work (read-only research subagents
may use a lighter model). Run one full Python suite and one browser acceptance run at a time on the
16 GB development host. Subagents stay code-only; the lead owns native builds and every measured lane.

**Codex.** The lead performs edits on local main. Keep shared-checkout review read-only.
Use the [Codex workflows](#codex-setup-and-tool-routing) for scope and worker checks.
The linked-worktree instructions in the remainder of this section apply to Antigravity.

**Antigravity subagents and swarms.** Create editing subagents with `invoke_subagent(..., Workspace: "share")` (or
`swarm(..., workspace: "share")`). Antigravity creates a registered linked worktree under
`~/.gemini/antigravity/worktrees/<conversation-id>/subagent-*` on a `subagent-*` (or `swarm-*`) branch
from local HEAD, so commit the lead checkpoint first: dirty files do not carry over. Inspect Git
metadata and commit identity; a directory name is not proof of repository identity. Give each worker a
disjoint file set and clear validation limits. Subagents make scoped commits on their branch and never
push, edit the roadmap or checkpoint, or run models, devices, native UI or native builds. Hand-made
branches and worktrees stay denied. Read-only subagents (`Workspace: "inherit"`) share the main
checkout unscreened, so their prompt must state that they edit nothing.

**Guards.** `agy_hook_adapter.py` prepends the agent rules on `SessionStart` when a session starts in a
linked worktree, and runs `agent_guard` in-process on every `run_command` / `edit_file` / `write_file`
call whose `cwd` is a linked worktree. It refuses
pushes, commits in the main checkout, native builds and tests, device, model and measured-lane scripts
(sourcing a lane script or a `scripts/lib` shell library included) and writes to the roadmap files or
`docs/development-progress.md`. It is a guardrail, not a sandbox. The commit lint accepts `subagent-*`,
`swarm-*` and `worktree-*` branches there.

**Integration.** The lead reviews each commit, integrates with `git cherry-pick` or
`git merge --ff-only`, and validates the combined result on the warm main cache. Do not edit scripts
used by a running lane. Note that `manage_subagents kill` does not delete `Workspace: "share"`
worktrees or branches: after integration, remove the worktree with `git worktree remove <path>` and its
branch with `git branch -d <branch>` (preserving needed ignored evidence first; `--force` and
`git branch -D` `force_ask` first). A cherry-picked branch is never merged, so `-d` refuses it: when
`git cherry main <branch>` prints only `-` lines, every commit is on `main` and `-D` loses nothing.

**Worker tracking.** `scripts/active_workers.py` recognizes live `Antigravity` and `agy` host process
ancestry (`OWNER_NAMES` also includes Codex and the legacy Claude client), and `agy_hook_adapter.py` registers
best-effort linked-worktree worker leases on `SessionStart`/`PreToolUse` and clears them on `Stop`
when `fullyIdle` is true (skipped silently when the default terminal sandbox blocks `ps`). Because
Antigravity does not expose `SubagentStart`/`SubagentStop`/`SessionEnd` hooks and the sandbox blocks
`ps`, the lead still joins or stops
every subagent and swarm worker (`manage_subagents list`, `swarm status`), confirms no other sessions
are active in this repository, and explicitly passes `QVOICE_LEAD_ONLY=1` to measured lanes. Never use
`QVOICE_LEAD_ONLY=1` to bypass a known active worker or unknown lease. The host checks a measured lane
runs before any model loads (`require_quiet_host`, `check_cache_only_host`, `QVOICE_ALLOW_BUSY_HOST`)
are in [`tooling-and-evidence.md`](tooling-and-evidence.md), Host preflight.

## Codex setup and tool routing

Codex reads [project instructions](https://learn.chatgpt.com/docs/agent-configuration/agents-md)
from the repository root through the session's starting directory. From the root, open
[website/AGENTS.md](../../website/AGENTS.md) explicitly for site work. When starting inside
`website/`, both instruction files share the default 32 KiB limit. The repository also
keeps each file below 24,000 bytes. Put detailed procedures in the domain guides.
After editing either file, check both budgets with
`scripts/dev.sh py scripts/tests/test_agent_hooks.py::RuleTests`. Start a fresh
session to pick up the changed instructions.

Read the native rule for packages, Swift, Metal or project settings, and the tooling rule for
harnesses, contracts and evidence.

Codex discovers eight [project skills](https://developers.openai.com/codex/skills/) through
`.agents/skills/`. Seven links share the original procedures in `.agents/plugins/vocello/skills/`.
The eighth, [vocello-workflows](../../.agents/skills/vocello-workflows/SKILL.md), supplies
the four orchestration procedures below. The [project configuration](https://learn.chatgpt.com/docs/config-file/config-reference)
limits spawned threads to three in addition to the lead. It grants no delegation or write authority.
When discovery is unavailable, read the corresponding `SKILL.md` directly. Keep global settings,
accounts, session files, models and toolchain pins outside this setup.

### Start a session

1. Check `scripts/dev.sh doctor --json` for the Codex inventory and host prerequisites. It reports
   files and commands present. Only a live session can confirm hook trust and plugin connections.
   In a trusted local session check for the Vocello startup banner and inspect the available hooks.
   Use the fallback in `AGENTS.md` if the banner is absent. For a safe smoke test, run
   `scripts/dev.sh py scripts/tests/test_agent_hooks.py::CodexHooksTests`. These tests send fixtures
   to the configured handlers without executing the actions in the fixtures.
2. Local [Codex hooks](https://learn.chatgpt.com/docs/hooks) in `.codex/hooks.json` call
   `scripts/hooks/codex_hook.py` from the Git root. They share the Git, generated-file, MCP and
   commit checks below. The patch adapter checks every file and both sides of moves. PostToolUse
   checks for project and roadmap drift after `apply_patch`. Shell edits still need manual
   regeneration checks. Stop checks
   staged whitespace once. Codex PreToolUse supports denial but cannot enforce Antigravity
   `force_ask`. Approval-sensitive actions emit notices only. Check explicit authorization
   **before** calling a tool. Never rely on a notice to pause an action. Keep all existing
   maintainer approval and protected-action requirements. When hooks are unavailable run
   `scripts/hooks/commit_lint.sh --staged` before committing.
   The connector adapter recognizes both provider-qualified and flattened Desktop names.
   Treat GitHub writes and reruns, Hugging Face writes, jobs and Space invocations, and
   Vercel mutations as explicit-request operations in either client.
3. Use the live agent list and `python3 scripts/active_workers.py status`. Session and subagent
   hooks pair hashed identifiers with a native host PID and start time. When present,
   `CODEX_THREAD_ID` identifies the current session unless `QVOICE_WORKER_SESSION` is supplied.
   Session teardown cannot clear live worker leases. A sandbox may prevent process inspection.
   Confirm workers are joined and other sessions absent before declaring lead-only. Unknown
   ownership blocks measurements. Use a short initial command yield and poll the same session
   through completion. Preserve the real exit status and never edit a running lane.

### Run the four workflows in Codex

Invoke `$vocello-workflows` followed by the task and scope. The skill runs through Codex
and local commands. No Antigravity Python runner or remote model is required for these steps.

| Antigravity entry point | Codex request | Required evidence |
| --- | --- | --- |
| `swift_adversarial_review.py` | Swift review with a base or working diff and optional files | Read-only review of architecture, concurrency, Metal ownership and shipping boundaries, cited findings and test gaps, including untracked sources |
| `xcuitest_visual_qa.py` | Visual QA with a finished XCUITest run directory | Runner verdict plus separate frame coverage and defects |
| `debt_burndown_pipeline.py` | Debt burndown with approved files, goals and checks | Serial lead edits, scoped checks and integrated gate on main |
| `qc_experiment_synthesizer.py` | QC synthesis with hypothesis, lane, run IDs and optional retained trace | Coverage, baseline compatibility, RF-57 evidence and limits of inference |

### Select the smallest useful check

| Change or question | Start here | What it establishes |
| --- | --- | --- |
| Ordinary edits | `scripts/dev.sh check --dry-run --json` then `scripts/dev.sh check` | Exact commands and consuming test modules. Use `--since` for committed changes. |
| Metal kernel or codec | `scripts/dev.sh test --metal --only MimiCodecMetal4Tests` | Synthetic XCTest with the native lock and owned cache. Local check adds the full synthetic lane for Metal package source, shader or test changes. |
| Finished native lane | `scripts/dev.sh triage RUN_DIRECTORY --json` | Checks recorded codes against complete test summaries and individual verdicts. Older code-only runs retain their recorded status. Keep raw reports local. |
| Retained UI coverage | `scripts/dev.sh triage RUN_DIRECTORY --screenshots --json` | One-based positions group XCTest failures and the runner’s named failure captures together, including in older indexes. Exit 1 for missing, empty or unusable inventory. File presence alone cannot establish visual quality. |
| Website layouts | `npm --prefix website run build` then `npm --prefix website run review:layouts` | Local Chromium captures at four sizes in ignored `website/.review/layouts/`. Keep the separate Chromium and WebKit acceptance suite. |
| Historical benchmark | `scripts/dev.sh compare RUN --json` | Compatible baseline, build identity, cell counts and median changes. No publication. |
| Saved Mac audio | [Compare two retained runs](telemetry-and-benchmarking.md#recheck-saved-mac-audio) using `pcm_identity.py compare-retained` | Check complete marked WAVs and Fast QC without synthesis. Inspect sampled and engine allocation peaks separately from footprint. |
| Qwen3 reading or prediction | [Replay saved histories](testing-runbook.md#repeat-only-the-cpu-checks), then select [reading progress](testing-runbook.md#compare-reading-progress-to-stopping-decisions) or [residual feedback](testing-runbook.md#measure-feedback-from-changes-to-residual-codes) | Diagnose a particular draw without generating a new take. Preserve refusals. Attention alone cannot confirm spoken words. |
| Mac memory | [Replay history capacity](telemetry-and-benchmarking.md#replay-history-capacity) for buffer sizing. For watermark residency see the [Clone lifetime test](telemetry-and-benchmarking.md#mac-clone-watermark-memory). | Separate a capacity estimate from observed process footprint. Only the lifetime test here requires a new model run. |
| Audio investigation | `scripts/dev.sh qc report --run RUN --summary` | Effective aggregate coverage. Use the strict gate separately and preserve its exit code. |

Use the read-only profiles under `.codex/agents/` for Swift review and native triage. They share
the procedures under `.agents/plugins/vocello/agents/`. If named profiles are unavailable, pass
the procedure and exact scope to a read-only reviewer. Codex agents sharing this checkout never
edit or run lanes. Only Antigravity uses its worktree and `run_workflow` instructions below.

Use Axiom for Swift, performance and testing guidance, Sosumi for Apple references, and the
Metal 4 pipeline, resource and synchronization skills for their respective engine changes.
Inspect retained traces with MemoryDetective or Axiom and keep capture inside repository lanes.
MobileBuildMCP is limited to discovery and coverage. Use Context7 for library references and
GitHub for authorized CI inspection. The website uses Playwright. No optional connector owns a
verdict, receives private audio or grants publication authority. Gemini RF-72 calibration stays
specific to that protocol. Never substitute a Codex judgment for a missing listening receipt.

The developer router gives the maintainer's pinned bin directory priority when it is already
on PATH. This affects only that invocation. Check `doctor` for version drift, including Ruff,
Pyright and Periphery. An unavailable `agy` is optional for Codex. Verify the host inventory
outside a restricted shell before treating an inaccessible SDK or worker lease as missing.

## Antigravity setup and tool routing

Antigravity reads `AGENTS.md` at the repository root and `website/AGENTS.md` when website files are
touched. `.agents/plugins/vocello/` packages the glob-triggered domain rules (`rules/native.md`,
`rules/tooling.md`), the seven `vocello-*` skills (`skills/`) and the two read-only subagents
(`agents/vocello-swift-review.md`, `agents/vocello-xcresult-triage.md`). Reusable `run_workflow`
orchestration scripts live in `.agents/workflows/` (excluded from Ruff/Pyright because they use
top-level `await` and runtime-injected workflow primitives; see `.agents/workflows/README.md`). No
skill or workflow grants external-write authority.

`.agents/hooks.json` is the Antigravity lifecycle hook definition, dispatching to
`scripts/hooks/agy_hook_adapter.py` (working directory `.agents/`, so relative paths never depend on
the agent's `cwd`). Opening a session installs nothing and never builds or touches a phone.

| Event | Tool matcher | Handler (`agy_hook_adapter.py`) | Effect |
| --- | --- | --- | --- |
| SessionStart | — | `session-start` (`session_start.sh`) | Bounded local Git/status/cache-health/checkpoint `injectSteps` banner, plus agent rules and best-effort worker lease when starting in a linked worktree |
| PreToolUse | `run_command` | `pre-command` (`policy_guard.sh`, `commit_lint.sh`, in-process `agent_guard`, command policy) | Checkout-aware Git, staging, whitespace, privacy, cache, generated-project and physical-device hard denies; subagent worktree limits; `force_ask` (uncacheable by Always Allow) on pushes, live `release_tag.py` / `ios_candidate_tag.py` / `upload_promotion_manifest.py`, destructive Git, `sudo`, `asc`, `vercel`, `gh`/`hf` writes and `failure_issue.py`; `ask` on local/reversible resets, installs and downloads |
| PreToolUse | `edit_file\|write_file` | `pre-edit` (`generated_file_guard.sh`, in-process `agent_guard`) | Refuses hand edits of generated and frozen files, naming the generator; subagents never edit the roadmap or checkpoint |
| PreToolUse | `call_mcp_tool` | `pre-mcp` | Hard-denies Simulator MCP routes, MobileBuildMCP build/UI/clean/`persist: true` calls, Axiom `xcui`/simulator agents, MemoryDetective out-of-lane recording/test/Simulator/cleanup tools, and `cua-driver` in linked worktrees (`cua-driver` is allowed on the lead checkout for maintainer-requested host GUI tasks, never for Vocello UI checks); `force_ask` on mutating `vercel-plugin_vercel` MCP tools, `colab` remote compute/execution tools, Hugging Face Space runs (`dynamic_space`, `gr*`), and GitHub connector writes (all denied in worktrees) |
| PostInvocation | — | `post-invocation` | Main checkout only, silent unless drift exists: injects one concise notice when Swift membership under `Sources/`/`Tests/` changes without `project.pbxproj` or when `config/roadmap*.json` drifts from `docs/ROADMAP.md` |
| Stop | — | `stop` | Releases linked-worktree worker leases when `fullyIdle`; on the main checkout (only when `terminationReason == "NO_TOOL_CALL"`, `fullyIdle == true`, and `continuationActive == false` so it never loops), returns `continue` if `git diff --cached --check` finds staged whitespace or conflict markers |

`agy_hook_adapter.py` translates Antigravity's camelCase `toolCall` payloads into the repository's
tested guard scripts and converts exit-2 blocks into `{"decision": "deny", "reason": ...}`,
irreversible external/destructive commands into `{"decision": "force_ask", "reason": ...}` (ignoring
Always Allow cache), and local installs/downloads/resets into `{"decision": "ask", "reason": ...}`.
These cooperative guards cannot sandbox interpreter indirection or arbitrary external programs;
`policy_guard.sh` fails closed when a command parser cannot read a shell command.

### Model routing (Gemini 4) and reusable `run_workflow` scripts

Use the lightest model tier that preserves engineering rigor (`AGENTS.md`: editing subagents inherit
the lead's model; read-only research/visual/policy sweeps may use a lighter tier):

- **Gemini 4 Carbon (`model="pro"` / lead):** architecture changes, Metal 4 runtime and concurrency fixes,
  root-cause crash/Instruments triage, release-critical and adversarial Swift reviews.
- **Gemini 4 Neon (`model="inherit"`):** daily Swift/Python/website implementation, editing worktree
  subagents (`Workspace: "share"`), contract/test authoring, CI maintenance, and the calibrated
  offline/report-only multimodal audio QC complement (`scripts/qc.py multimodal`, `vocello-audio-qc`,
  blinded two-pass & dual-order `AB`/`BA` listening via `run_workflow` + native `read_file`).
- **Gemini 4 Hydrogen (`model="flash"` / `"flash_lite"`):** parallel multimodal XCUITest screenshot QA,
  read-only codebase discovery, privacy/release-policy sweeps, QC v2 metric fan-out, log summarization.

Reusable `.agents/workflows/` scripts (invoked via `run_workflow(ScriptPath=..., Args={...})`):

- `swift_adversarial_review.py` — collects the exact Swift diff in Python and fans out `vocello-swift-review`
  (solving its shell-free diff visibility), an Apple/Swift 6 auditor (`axiom` + `sosumi` MCP), and a
  Hydrogen privacy/release-policy sweep.
- `xcuitest_visual_qa.py` — combines `vocello-xcresult-triage` with parallel Hydrogen multimodal checks
  of `<run>/screenshots/index.json` PNGs.
- `debt_burndown_pipeline.py` — runs at most 3 disjoint `workspace="share"` editing workers on the
  inherited model and hands their worktree branches/SHAs back to the lead for cherry-pick integration.
- `qc_experiment_synthesizer.py` — synthesizes retained QC v2 metrics, `RF-57` self-test/seed compliance,
  and Metal/Instruments traces (`axiom_xcprof_*` when a `.trace` bundle is supplied).

### Repeatable innovation playbook, Metal tracing and Xcode 27 cutover

For any multi-file feature, runtime optimization or debt wave, run one deterministic four-stage loop:

1. **Plan & de-risk (Carbon / lead):** read source, contracts and relevant `axiom` / `sosumi` Apple
   references; for architectural or sample-altering changes use `/plan` + `/grill-me` and record
   `RF-57` machine-screen decision rules before generating any takes.
2. **Parallel disjoint execution (Neon workers + `run_workflow`):** commit the lead checkpoint on
   `main`, then fan out at most 3 disjoint `Workspace: "share"` workers (or `.agents/workflows/debt_burndown_pipeline.py`)
   that edit code and run non-native checks on their `subagent-*` branches without touching builds,
   devices or the roadmap.
3. **Lead integration & warm verification:** kill/join all workers, cherry-pick onto `main`, remove
   worktrees (`git worktree remove`), and run the smallest meaningful native/contract lanes on the
   warm main cache (`scripts/dev.sh check`, `macos_test.sh`, `dev.sh ios`, `build_ui_test_bundles.sh`).
4. **Adversarial review & visual QA:** run `.agents/workflows/swift_adversarial_review.py` on every
   substantive Swift diff (`Reviewed-by: vocello-swift-review`), and `.agents/workflows/xcuitest_visual_qa.py`
   on every live XCUITest run directory.

**GPU / Metal 4 profiling (`--kind metal`):** run `scripts/macos_test.sh --lead-only profile --kind metal`
(`--lead-only` must precede the subcommand on `macos_test.sh`) or `scripts/ios_device.sh profile --kind
metal --lead-only` (over wired USB on iPhone — Wi-Fi
CoreDevice disconnects Instruments immediately), with zero active workers, to capture a bounded
Metal System Trace + `os_signpost` `.trace` bundle (1 cold + 1 warm medium take, 120 s default cap,
15 GiB tracer floor after the [local build preflight](privacy-storage.md#local-storage-limits),
kept by default for history), then inspect it offline via `axiom_xcprof_analyze`
/ `axiom_xcprof_compare` or `.agents/workflows/qc_experiment_synthesizer.py`.

**Toolchain groups.** Native build, test and release lanes use `native` in
`config/toolchain.json` (Xcode 27.2 and Swift 6.4.2 on `xcode-27`). The Swift job in
`security.yml` uses the separate `codeql` group (Xcode 26.6 and Swift 6.3.3 on `macos-26`).
`xcode-preview.yml` is a manual report-only comparison. Check each workflow's selected
toolchain before interpreting a discrepancy.

Safeguards remain directly callable without hook activation:

```sh
scripts/hooks/commit_lint.sh --staged
git diff --check
python3 scripts/privacy_scan.py --changes
scripts/repo_invariants.sh
python3 scripts/build_output_policy.py validate
scripts/dev.sh py scripts/tests/test_agent_hooks.py scripts/tests/test_active_workers.py
```

CI classification, Python consumer selection and reference scanners include `.agents/`, `AGENTS.md`,
`website/AGENTS.md` and the two rule sources, and route `.codex/`, skill links and legacy
`.claude/` configuration to the hook tests; harness-only edits exercise
behavioral checks without triggering native builds.

For a fresh-session smoke check, start a new Antigravity conversation at the repository root. Confirm:
the `SessionStart` banner ("AGENTS.md: Start here"); `AGENTS.md` loaded (and no `CLAUDE.md`); the seven
`vocello-*` skills and both read-only subagents discoverable; harmless guard fixtures denied
(`git switch -c smoke`, an `edit_file` on `docs/ROADMAP.md`, `call_mcp_tool` to `mobilebuildmcp`
`list_sims`); an external write (`git push --dry-run` or
`huggingface` `dynamic_space`) triggering a `force_ask` prompt; and `scripts/dev.sh doctor --json` reporting
the Antigravity harness configured.

| Work | Authoritative route | Optional assistance |
| --- | --- | --- |
| Builds/tests/native UI | Repository scripts, owned caches and XCUITest (`scripts/ui_test.sh`) | `mobilebuildmcp` discovery and coverage reads only; `impeccable` skill for UI design/audit polish (within Vocello's design tokens and XCUITest verification); agent review of lane screenshots (`<run>/screenshots/index.json`) |
| Apple architecture/APIs | Source, Apple primary docs and retained artifacts | `axiom` MCP skills and read-only auditor agents; `sosumi`; `memorydetective` read-only Swift symbol lookups (`swift*`); Xcode's bundled documentation |
| Libraries | Pinned versions in `config/toolchain.json` and package manifests | `context7_context7` (`context7-mcp` skill) |
| Metal 4 runtime | Owned engine, AOT shaders and `docs/ARCHITECTURE.md` | Metal 4 pipeline, resource and synchronization skills. MLX material applies only to historical 3.x work. |
| Code review | The actual diff and the reference rules | Read-only `vocello-swift-review` subagent (`Reviewed-by: vocello-swift-review`) |
| Finished native run | `scripts/dev.sh triage <run-directory> --json` and `testing-runbook.md` | Read-only `vocello-xcresult-triage` subagent, `xcresulttool`, LLDB via repo scripts when indicated |
| Build/crash/trace diagnosis | Raw logs, crash reports, existing traces | `axiom` MCP `xcsym`, `xcprof` and `xclog` tools; `memorydetective` read-only offline `.trace`/memgraph/hang/allocation/hitch/MetricKit analysis (`analyze*`, `find*`, `diffMemgraphs`, `inspectTrace`, `summarizeTrace`, `logShow` — never its recording/XCTest/Simulator/cleanup tools), with script-only fallback (`perfetto-mcp` is Android-only and out of scope) |
| Website | `npm --prefix website run check` | `modern-web-guidance`, `react-best-practices`, `impeccable` and `vercel-plugin` skills/subagents (`deployment-expert`, `performance-optimizer`, `ai-architect`); local Vite dev/preview (`IsDaemon: true`) + Antigravity `browser` subagent or `chrome-devtools-plugin` skills; read-only `vercel-plugin_vercel` MCP inspection (Vercel deploys from Git; mutating Vercel MCP tools and `vercel` CLI `force_ask`) |
| Repository/CI | Exact-commit checks and repository release scripts | `gh` CLI reads; `gh run watch` in the background after an authorized push |
| App Store/deployment/publication | Explicitly requested release workflow and `scripts/verify_ios_release_artifacts.py` | Global `ios-app-store-conformance` skill (read-only conformance/binary audit guidance), `asc` plugin skills over Homebrew `/opt/homebrew/bin/asc`, and read-only `vercel-plugin_vercel` MCP (none authorize writes; writes `force_ask`) |
| Model research | Receipts, exact pins and maintenance contracts | `huggingface` MCP reads (`hf_fs`, `hub_repo_search`, `hub_repo_details`, `hf_whoami`) and `hf` CLI reads; downloads, Space runs, `colab` remote compute and writes ask (`colab` never substitutes for local Apple Silicon validation) |
| Audio quality | `scripts/qc.py` machine screens and report-only QC v2 (`docs/reference/qc.md`); nobody listens for 3.x (maintainer decision 2026-10-13) | Hugging Face discovery for candidate models; rendered evidence images; separate offline report-only `RF-72` multimodal advisory complement (`scripts/qc.py multimodal`, `vocello-audio-qc`, blinded two-pass and dual-order `AB`/`BA` listening on Gemini 4 Neon via `read_file` + `run_workflow`, strictly outside QC v2 `SCORING_SOURCES` and Fast QC, blocking personal audio by default — never a CI/release gate or human-listening substitute) |
| Antigravity configuration | Tracked `.agents/`, `AGENTS.md`, `website/AGENTS.md` and `scripts/tests/test_agent_hooks.py` | Built-in `agy-customizations` skill |

Detect capabilities in the current session rather than assuming installation means connection.
`mobilebuildmcp` reads `.mobilebuildmcp/config.yaml`, which enables only its project-discovery and
coverage workflows; if global MCP environment variables expose Simulator, build or UI tools anyway,
`.agents/hooks.json` hard-denies them as a backstop. Never persist session defaults (`persist: true`
writes the tracked file and is denied by the hook). Never use Axiom `xcui` or Axiom's
simulator/test-runner agents, never use `memorydetective`'s recording, XCUITest/XCTest, Simulator
or trace-cleanup tools (repository scripts own native builds, tests, Instruments recording and
trace retention), and never use `cua-driver` for Vocello UI checks (`cua-driver` is
allowed on the lead checkout for maintainer-requested host GUI tasks and is denied in linked
worktrees). Personal plugins such as `gdrive` and Android-only `perfetto-mcp` are outside the
Vocello native/web verification path. Keep raw native logs, original exit status, optimization flags and
evidence manifests; compact helper output cannot replace their contracts. Missing optional tools never
block the script workflow; personal plugins, skills, accounts and credentials are not CI dependencies.
Never install or change global configuration simply to satisfy a routing table.

### UI checks, waiting and privacy in Antigravity

- **Vocello UI checks are XCUITest lanes** (maintainer decision 2026-11-17, retiring computer-use
  and iPhone Mirroring routes for Vocello testing). Every Mac and iPhone UI check runs through
  `scripts/ui_test.sh`; a check no lane covers gets its own scenario. Never use `cua-driver` for
  Vocello UI verification (`cua-driver` is allowed on the lead checkout only for
  maintainer-requested host GUI tasks, 2026-11-26). The iOS `ui-preflight` refuses a lane while
  iPhone Mirroring is open. Project tools never use or control that app. The maintainer handles
  system settings, authentication, permission prompts, audio routing, VoiceOver, app deletion,
  purchase confirmations, TestFlight installs and [macOS privacy grants](macos-app-guide.md#7-macos-permissions-tcc).
  The sole settings exception is the [Auto-Lock lane](ios-device-testing.md#explicit-screen-protection-after-device-work)
  when the maintainer explicitly requests it. Any automation unlock stays on the phone.
  Review `<run>/screenshots/index.json` after every lane. Record coverage gaps for any
  older or private frames whose scope cannot be verified.
- **Waiting and background lanes.** Use `run_command`'s native async execution (`WaitMsBeforeAsync: 500`,
  or `IsDaemon: true` for Vite dev/preview servers) and reactive wakeup instead of shell `&` or `sleep`
  polling loops.
- **Maintainer-run commands.** Commands requiring interactive secrets or logins (`asc auth login`,
  `hf auth login`, release tags, model installs) go in a plain `sh` block for the maintainer to run in
  their terminal; never type secrets in chat.
- **Artifacts and privacy.** Antigravity artifacts, screenshots and summaries carry no raw diagnostics,
  private paths, prompts, transcripts, reference audio or credentials; failure text goes through
  `DiagnosticPrivacy` summaries, and screenshots showing any of these stay local and untracked.

### Host and release prerequisites

When the development host runs a newer Xcode than the exact CI/release pin (`config/toolchain.json`),
`doctor` reports the mismatch without changing the selected developer directory, and local success does
not establish pinned-compiler acceptance. CI pins Xcode 27.2 and Swift 6.4.2.
Only the [synthetic GPU receipt](testing-runbook.md#metal-4-package-tests) also allows
Xcode 27.3 with Swift 6.4.4 on the recording Mac. Compare the host
with the [release metadata](quality-promotion.md#what-the-manifest-binds) before measurement. Release
checks consume exact tools from `config/toolchain.json`. Run `scripts/dev.sh release-tools`
to verify the dedicated release CLI without changing the normal PATH.
An ambient newer `gh` is fine for ordinary read-only inspection but cannot qualify a pinned release.
Missing pinned tools require the existing authorized installation workflow before a release;
do not repin dependencies or change global settings to make the inventory green.

For macOS XCUITest, keep one stable interactive desktop session and avoid simultaneous UI work.
Check visible blocking dialogs and competing automation before starting, then leave the desktop
available until collection
finishes. Report XCTest display or screenshot errors from retained evidence. Do not automatically
close unrelated apps or modify display settings. Failed UI runs retain their original identities.
