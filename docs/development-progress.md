---
status: active
owner: backend-and-platform
reviewed: 2026-11-28
summary: Current resume checkpoint; config/roadmap.json owns open work, config/roadmap-archive.json holds finished work, and older narrative lives in git history.
sourceOfTruth:
  - config/roadmap.json
  - config/runtime-refactor-contract.json
---
# Vocello development checkpoint

Start here, then follow `config/roadmap.json`'s `primaryPlan` and the
[release-first execution plan](reference/release-first-execution-2026-09.md).
This is a narrative, not a second work ledger. Product source, contracts and scripts win.
Older checkpoints live in git history (`git log -p -- docs/development-progress.md`): commit
`0a63f634` holds November 16 through November 25 (`RF-68`–`RF-73`), `3eeed981` holds October 26
through November 15, `20533a12` holds October 23 to 25, and `a0597deb` every checkpoint before them.

## Resume now

### November 28 (`RF-15` Option 2 accessibility/localization fixes verified 0 issues on iPhone; build `33` ready for push & `v3.2.0-ios.3`)

**Workspace & Git state:** **Vocello & `vocello` CLI 3.2.0 (build `32`) are live and public** from
signed tag `v3.2.0` at `33e65c15` (`Release` `45914974565` PASS, `Promote verified release`
`45933267704` PASS). Local `main` carries four unpushed commits ahead of `origin/main` (`9b05273b`):
- `d1472364` — `RF-15: fall back to per-file systemCrashLogs snapshot on colon filenames`
- `d869b588` — `RF-15: sync Antigravity MCP guards, workflows, and plugin/skill docs`
- `14672cbb` — `RF-15: fix iOS Studio, purchase-sheet, and AX-XXXL accessibility audit failures` (`Reviewed-by: vocello-swift-review`)
- This commit — `RF-12: bump iOS candidate build number to 33 for v3.2.0-ios.3` (`project.yml` + pinned XcodeGen `2.46.0`)

**What was verified:**
- On **TestFlight `3.2.0` (build `32`, `v3.2.0-ios.2`, `e530fd43`)**, the unattended `RF-15`
  black-box suite (`ios-xcui-candidate-smoke-20261128-232743-f6ef848d`) passed **7/8 tests with 0
  crashes**; only `testAccessibilityAuditsAndLargestText` failed (7 items). The maintainer chose
  **Option 2** (fix in `Sources/iOS/` and cut build `33` / `v3.2.0-ios.3`).
- Root-caused and fixed all 7 accessibility audit items plus enrollment transcription status &
  decision-button localization under Settings → App Language override (including discovering and
  eliminating the `VocelloPrimaryCTAButton` iOS elevation-shadow contrast failure while keeping
  macOS `.desktop` pixel-identical, adding identity-preserving `IOSExportFooterLinksLayout`,
  closing the purchase-sheet load-settlement race, and fixing AX-XXXL Studio composer scroll/hit
  target).
- **Physical iPhone 17 Pro (`43e5fd81`):** `QVOICE_LEAD_ONLY=1 scripts/ui_test.sh ios control-audit
  --scenario accessibility` **PASS — 0 issues** across Studio, Settings, Purchase Sheet,
  Studio Built-in/Design/Clone at AX-XXXL, and Settings Audio across Default/AX-L/AX-XXXL/Pseudo
  (screenshots in `index.json` reviewed).
- **Antigravity harness sync (`d869b588`):** added `PreToolUse` MCP guards and tests for
  `memorydetective`, `vercel-plugin_vercel`, and `colab` (`test_agent_hooks.py`: 93 passed, 1335
  subtests) and updated `AGENTS.md`, `website/AGENTS.md`, `docs/reference/development-workflow.md`,
  `vocello-debug`, and `.agents/workflows/`.
- **Repo gates:** `scripts/dev.sh check` **PASS** (lint, `swiftlint --strict`, contracts,
  `VocelloCoreTests` + `Qwen3RuntimeTests` including 12-phase localization unit tests, generic iOS
  build + 2.5.19 scan, `website/` 52/52 Playwright, and all 3 iOS UI bundles); `vocello-swift-review`
  returned **APPROVE**.

**Next (awaiting explicit maintainer go-ahead):**
1. Push `main` (4 commits) and watch push CI pass on GitHub.
2. Run `python3 scripts/ios_candidate_tag.py` to cut & push signed `v3.2.0-ios.3` (build `33`), wait
   for TestFlight processing (`processingState=VALID`), install build `33` on the paired iPhone.
3. Refresh exact-tag `RF-17` iOS promotion lanes on `v3.2.0-ios.3` and re-run `RF-15` black-box
   accessibility + attended checks on TestFlight build `33` (and close `BKL-31` once confirmed on
   processed build `33`), then restore Auto-Lock (`screen-protection --scenario enable`) and move
   to `RF-16` App Review submission.

**Shipped `3.2.0` (build `32`) milestones (2026-11-26, Xcode `27.2` / Swift `6.4.2`):**

- **Mac/CLI 3.2.0 build, qualification & publication (`90933c27`..`33e65c15`):**
  - Live streaming preview playhead fix (`072d1bd7`, `Reviewed-by: vocello-swift-review`), Mac UI
    smoke (`d223bac9`, 16/16), publication flip (`docs/releases/v3.2.0.md`,
    `public-product-facts.json`, 23 README SVGs, `README.md`, `website/` 52/52 Playwright).
  - CI & release automation hardening: pinned `CodeQL (swift)` in `security.yml` to `macos-26` /
    Xcode `26.6` with `timeout-minutes: 150` (`7edccaa9`, `726ea823`), fixed `AudioPlayerLivePreviewTests`
    TSan seek tolerance (`a9a80ffd`), isolated `HooksWiringTests` from detached-HEAD release checkouts
    (`33e65c15`), and added fail-closed `force_ask`-gated `scripts/release_tag.py` (`5467a913`) and
    `scripts/upload_promotion_manifest.py`.
  - **Exact-tag `v3.2.0` (`33e65c15`) Mac promotion (7/7 PASS, `Xcode 27.2`, `dirty=False`):**
    `macos-ui-benchmark` (`9759f6b1`, 29/29, 0 refused, max stall `212 ms`), `macos-ui-performance`
    (`ddd74c0d`, 12/12), `macos-model-download-lifecycle` (`3eb709aa`, 2.23 GB verified),
    `macos-engine-benchmark` (`611b9e40`, `GATE: PASS`), `macos-retained-memory` (`77299416`),
    `macos-language-benchmark` (`0c1e793d`, 23/23), `macos-delivery-benchmark` (`141b516b`, 5/5).
    `quality-promotion.json` validated (`963c57ff`) and signed CLI candidate passed
    `cli_package.py qualify` on `Vocello-macos26-cli.dmg`.
  - **Live public release (`v3.2.0`):** `Release` `45914974565` (CodeQL Swift 72m45s, Developer ID +
    Apple notarized DMG/CLI pkg 47m04s, iOS compile-safety 16m24s, Sparkle appcast 31s, draft 56s)
    and `Promote verified release` `45933267704` (35s) both succeeded.
- **Physical-iPhone 17 Pro 3.2.0 build `32` window (`79392a08`, `fa32b106`, `277ec13d`, closing `RF-68`):**
  - **UI benchmark PASS** (`141ece72`, 29/29, 0 refused, canonical, warm median RTF `0.554`, peak
    phys `2.31 / 2.75 / 3.56 GB`), **retained memory PASS** (`6d5ced96`, 0 warnings — closed `RF-68`),
    **UI perf PASS** (`2f1ecfc4`, 12/12), **localization PASS** (`b396df56`, 35/35 screenshots),
    **studio-layout smoke PASS** (`ca32c92b`, 5/5 screenshots), 3-minute Auto-Lock restored (`56cd3e62`).

**Next — Phase 5 (`v3.2.0-ios.2` build `32` → `RF-16` iOS 3.2.0 App Store Submission):**

1. **Completed 2026-11-27 (`RF-62` CLOSED; `RF-02` account prerequisites Active; `v3.2.0-ios.2` build `32` `VALID` in TestFlight):**
   - Paid Apps Agreement, tax forms, and banking are **Active** in App Store Connect and Apple Small
     Business Program enrollment is submitted (redacted; private receipts off-Git). `RF-62` is closed:
     Apple's Nov 16 descriptors (`Shared Location = No`, `Dating and Relationships = No`) were saved
     keeping Age Rating `13+` (`THIRTEEN_PLUS`), verified via read-only `asc age-rating view`
     readback. Only the `Design & Clone Export` IAP review screenshot from processed `3.2.0`
     TestFlight (`RF-12`) remains on `RF-02`.
   - `v3.2.0-ios.1` (`c1200714`, `Release` `45992302801`) passed archive, IPA export, and Guideline
     2.5.19 binary hygiene verification but tripped `release_evidence` clean-tree validation due to
     XcodeGen `2.48.0` vs pinned `2.46.0` `.xcscheme` drift; `e530fd43` regenerated the 6 shared
     schemes with pinned `2.46.0` and added a fail-closed version guard to `scripts/regenerate_project.sh`.
   - Signed tag **`v3.2.0-ios.2`** at `e530fd43` (`Release` `46064527012`, deployment `8120062919`)
     passed all gates (`CodeQL`, `iOS compile-safety`, `iOS archive + App Store export`, release
     evidence, IPA provenance attestation, and `Upload to TestFlight`). Read-only `asc builds list`
     confirms build **`32`** (`3.2.0`) is **`VALID`** and **`APP_STORE_ELIGIBLE`**
     (`usesNonExemptEncryption: false`, `minOsVersion: 26.0`, expires `2027-02-25`).
   - **Completed 2026-11-28 (`RF-17` CLOSED — 6/6 exact-tag `v3.2.0-ios.2` iOS promotion PASS):**
     all 6 required classes passed on clean `v3.2.0-ios.2` (`e530fd43`, Xcode `27.2`, `dirty=False`):
     `ios-model-download-lifecycle` (`9b9f559c`, receipt `d10a5b81`), `ios-ui-benchmark` (`dff4b30e`,
     29/29, 0 refused), `ios-ui-performance` (`01602575`, 12/12 cool-down), `ios-retained-memory`
     (`d8b1154e`, 9/9), `ios-engine-benchmark` (`ee5112d6`, cold RTF `0.56`), and
     `ios-language-benchmark` (`68b41bb9`, 23/23 across 10 languages via Qwen3-ASR + Whisper).
     Recorded `uiperf.cadence:` in `config/quality-promotion-contract.json` (`allowedWarningFamilies`);
     validated `build/artifacts/quality-promotion/v3.2.0-ios.2/quality-promotion.json` (`c09292a2dd65`).
2. **Finish `RF-12`:** install processed TestFlight build **`32`** (`3.2.0`) over the existing app
   (confirming History and Saved Voices survive the upgrade) and verify that an owned export unlock
   saves and shares Design and Clone audio in **Airplane Mode**.
3. **Grouped iPhone acceptance & submission (`RF-15`, `ASR-05`, `RF-66`, `RF-65`, `RF-63`, `ASR-09`, `RF-16`):**
   run `RF-15` TestFlight black-box acceptance (`--preinstalled-candidate`) + 6.3-inch screenshots +
   `RF-66` demo video + `RF-02` IAP review screenshot → AWS Device Farm iPhone 15 Pro (`RF-65`) →
   ASC metadata/IAP/review notes updates → `ASR-09` 24h proof → `RF-16` App Review submission.
