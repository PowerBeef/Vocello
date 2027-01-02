---
status: active
owner: release-qa
reviewed: 2026-12-12
summary: iOS App Store candidate checklist for 4.0, including the recorded 3.2.1 rollout, purchase and privacy boundaries, signing, exact-tag evidence and submission.
sourceOfTruth:
  - project.yml
  - config/roadmap.json
  - config/public-product-facts.json
  - config/ios-release-analyzer-warning-policy.json
  - config/quality-promotion-contract.json
  - scripts/ios_candidate_tag.py
  - .github/workflows/release.yml
  - Sources/iOSSupport/Services/IOSDeviceEligibilityPolicy.swift
  - scripts/ios_device_eligibility.py
  - scripts/verify_ios_release_artifacts.py
  - docs/reference/eu-ai-act-article50-assessment.md
---
# iOS App Store submission runbook

This is the operator checklist for Vocello for iPhone. Start with
[Resume now](../development-progress.md#resume-now), the [release focus](release-first-execution-2026-09.md#current-focus)
and [promotion requirements](quality-promotion.md). Account state below is the last recorded
readback. Recheck changing fields before a release. Keep credentials, private account details
and raw receipts out of Git, chat and public evidence.

| Item | Recorded status |
| --- | --- |
| Stable app | `3.2.1` build `36`, `v3.2.1-ios.3`, released December 10, 2026 (`READY_FOR_DISTRIBUTION`) |
| Export purchase | Design & Clone Export approved with the initial 3.2.0 release |
| Local candidate | `4.0.0` build `37`, unpublished for iPhone. The Mac app and the CLI are out since January 2, 2027. Physical-iPhone qualification remains required for iOS. |

**No additional TestFlight beta builds.** The public beta ended December 6. An authorized
App Store candidate upload is distinct from distributing a beta. A candidate tag can trigger
an upload once the release environment is approved. Obtain explicit authority for those
actions before using the route. A roadmap entry, previous release or successful local test
grants no signing, account-write, tagging, upload, submission or release authority.

For local checks use the repository runners. The first command checks for the selected
Xcode's iOS platform. A missing platform requires a separate approved component install.

```sh
python3 scripts/lib/ios_platform_preflight.py check
scripts/dev.sh ios
scripts/dev.sh test --ios
```

Compilation uses a generic device destination. The logic tests run on the Mac. Neither
replaces a paired physical iPhone for candidate acceptance.

## 0. One-time account prerequisites

For each candidate, recheck membership, agreements, signing certificate and profile
validity. The app ID is `com.patricedery.vocello`. Check App Groups and Increased Memory
Limit in the entitlements and distribution profile. `scripts/verify_ios_release_artifacts.py`
checks the actual signed archive and exported IPA. Recheck the build number immediately
before archiving. The previous release's metadata is insufficient.

Check the target and runtime hardware floor. The bundle requires `arm64` and
`iphone-performance-gaming-tier`. The app targets iPhone and also admits eligible 8 GB+
Apple silicon or A17 Pro iPads in portrait compatibility mode (`RF-73`). Unsupported
devices show a localized message. Check the device policy and the signed artifacts together.

Verify the release excludes dormant device runners and `QVOICE_*` and `QWENVOICE_*`
diagnostic switches, including those in `VocelloQwen3Core`. Confirm `UIFileSharingEnabled`
is absent and `LSSupportsGameMode` is `NO`. The latter suppresses the Game Mode banner
associated with the gaming-tier capability (`RF-37`).

## 1. Privacy + compliance (App Store Connect)

### Availability and purchase

The [December 9 checkpoint](../development-progress.md) records verified EU trader contact
details and availability for **174 of 175 territories** on both the app and the export
purchase. All 27 EU territories are included. China Mainland (`CHN`) is excluded. `BKL-41`
is closed. Do not reapply the original launch exclusions when preparing the next version.

Generation, playback, History and Built-in Voice export are free. The iOS non-consumable
`com.patricedery.vocello.design_clone_export` unlocks Design and Clone export. The recorded
US base price is USD 19.99. Use StoreKit's current localized price. Verify availability,
Restore, cancellation, offline access, relaunch and every outward route described in
[the iOS app guide](ios-app-guide.md#ios-export-purchase). There is no Mac or CLI purchase.

Phone-independent checks: `scripts/macos_test.sh core-test --only IOSExportPurchaseTests` executes
production state/policy with deterministic StoreKit-boundary fixtures, including StoreKit-fixture
parity, and `--only IOSSavedOutputsDestinationTests` proves the automatic folder copy never moves a
locked Design/Clone clip; `scripts/repo_invariants.sh` (run by `scripts/dev.sh contracts` and by CI)
holds the one-StoreKit-owner grep, the one-export-boundary grep over every source root the iOS app
compiles, the rule keeping generated outputs out of Documents (`UIFileSharingEnabled` was removed
from `Sources/iOS/Info.plist` and is banned by `verify_ios_release_artifacts.py` under `RF-73`) and
the fixture-ownership greps. The audited surface list
is the [outward export inventory](ios-app-guide.md#outward-export-inventory-audited-2026-09-14-source-side).
These **do not execute an Apple transaction**; generic iOS compilation checks the real adapter and
UI.

On the phone, `scripts/ui_test.sh ios purchase --retain-result` (and `--scenario exports`) drives the
local StoreKit lifecycle and every export surface through the real sheet against a UI-test-only
fixture; the [device-testing guide](ios-device-testing.md#local-storekit-purchase-lane) owns the
lane. RF-13 closed on the exports scenario's 26-phase pass
(`ios-xcui-purchase-20261016-175234-5cbdbead`). The other export routes have no paid device path to
drive: failed-storage recovery exports are always free, long-form segments have no export of their
own (a project leaves as its History row or through the automatic folder copy, whose purchase
gating `IOSSavedOutputsDestinationTests` cover), and saved-voice provenance is covered by
`IOSExportPurchaseTests`.

The local fixture lane cannot qualify a real transaction, a processed candidate or the
App Store's offline cache. The December 11 purchase probe stopped on
`preexistingLocalTransactions`. Preserve that result. Any transaction cleanup is the
maintainer's decision. System prompts, live purchases, restores and account actions remain
manual. See [the device checklist](ios-device-testing.md#checks-xcuitest-does-not-cover).

### Account readback for the candidate

Use the available `asc-*` skills or an authorized read-only App Store Connect view for
the exact version and build. Keep private records outside the repo. Record unavailable
answers as pending. The following are the project's recorded decisions and checks.

- **Privacy.** The recorded declaration is Data Not Collected. Reconcile the candidate's
  network behavior, included SDKs, manifest, [privacy and storage inventory](privacy-storage.md),
  [rights packet](content-rights-review.md) and store answers. Model downloads use Hugging
  Face for static files. Text-to-speech inference runs locally. Review the disclosure again
  if data handling changes.
- **Policy links.** Verify [Privacy](https://vocello.vercel.app/privacy/),
  [Terms](https://vocello.vercel.app/terms/) and [Support](https://vocello.vercel.app/support/)
  against the app and all store localizations.
- **Encryption and age rating.** The project declares `ITSAppUsesNonExemptEncryption=false`.
  Recheck the processed build. The recorded rating is `13+`, with Shared Location and Dating
  and Relationships both set to No. Confirm current answers and regional declarations.
- **Accessibility.** Use exact-candidate evidence for any claims. Check all common tasks,
  including onboarding, generation, purchase, restore and export. Record unsupported or
  untested features separately. A source inspection alone cannot certify a declaration.
- **Account and pricing.** Recheck agreements, tax and banking status, regional notices,
  availability on both products, localized prices and purchase approval. The maintainer
  handles any portal-only questions or changes.
- **Marking.** Verify AudioSeal and WAV provenance in published output. The dated
  [Article 50 assessment](eu-ai-act-article50-assessment.md) is historical. For a change
  in scope or distribution, obtain a current maintainer decision.

## 2. App Review notes and attachment

Start from the [4.0 draft](app-store-listing.md#draft-updates-for-upcoming-version-400).
The [archived review text](app-store-listing.md#app-review-notes) is an example from 3.2.0.
Check the current app version, build, demo attachment, device requirements, download sizes,
territory coverage and Metal 4 runtime. Reviewer steps should explain first launch, the model
download, local generation, microphone and speech permissions, clone consent and the export
purchase. No app login is required. Use a private, reviewed candidate demo without personal
content. Verify the final notes fit the 4,000-byte UTF-8 budget.

Storage guidance is grounded in `IOSModelDeliverySupport.ensureSufficientDiskSpace`:
`max(2 × bytes, bytes + 256 MiB)`. The coordinator supplies the bytes still to fetch, without
shared components already installed or bytes already received;
[`model-delivery.md`](model-delivery.md#shared-component-store) owns the rule. For the 3.2 hybrid
artifacts (`artifactVersion` `2026.11.13.1`, `2.226–2.250 GB` decimal), a first model on a fresh install needs approximately
`4.45–4.50 GB` decimal (`4.15–4.19 GiB`) of available space and later models need less; the `5 GB`
advice in the listing notes provides reviewer headroom, not a different runtime policy or a guarantee
against concurrent storage use. Recheck against the candidate catalog before pasting these notes into
App Store Connect.

`ASR-09` recorded a North American download proof for 3.x. It did not establish worldwide
performance. Check the active candidate's own model-download proof, catalog IDs, receipts
and freshness rules. The old submission's proof cannot establish a fresh 4.0 result.
Full model downloads require explicit approval.

## 3. Screenshots + metadata

- Use a supported physical iPhone with the exact signed candidate. Follow the
  [preinstalled candidate lane](ios-device-testing.md#already-installed-distribution-candidate)
  and review the retained screenshot index. Capture Studio, model installation, Voice Design,
  Voice Cloning, Voices, History and Settings as applicable. Reject clipping, personal data,
  misleading examples and diagnostic controls. Check current media slots before upload.
- The 3.2.1 checkpoint records 12 App Information, Version and purchase locales. Verify the
  candidate's full locale set, name, subtitle, description, keywords, What's New, URLs and
  copyright. Check release claims against the final build and its evidence. Separate the
  [published baseline](app-store-listing.md) from the unpublished draft.

### Existing evidence to verify for each candidate

The checks below record earlier submissions. Repeat applicable checks for the new build.

- [x] Source support identity is single-sourced in `config/support-contact.json`: the unauthenticated
      support page exposes the monitored address and response owner, the website privacy/footer surfaces
      link it, and Settings opens the exact route. `scripts/support_contact_contract.py` rejects drift,
      placeholders, insecure URLs, and ungoverned response-time promises.
- [x] The production support route returned HTTPS 200 with the expected monitored contact, response owner,
      and privacy link. The `en-US` localization read back the exact governed Support URL in App Store
      Connect on 2026-08-27 and again on 2026-11-25 (`https://vocello.vercel.app/support/`). Verify it
      again for each new version and locale.
- [x] The accessible in-app Open Source & Licenses browser reads the deterministic offline manifest generated
      from the exact SwiftPM graph (with `Sparkle` scoped to macOS only so iOS does not claim a desktop-only
      dependency), owned-runtime NOTICE/origins, all three catalog-pinned hybrid model cards, and Meta
      AudioSeal (`MIT`) auxiliary model weights (`auxiliaryModelWeights` in
      `config/third-party-attribution-policy.json`, verified against all three catalogs under `RF-73`).
      Archive/IPA verification rejects a missing, malformed, duplicated, or byte-different manifest.
- [x] App Store Connect declares `USES_THIRD_PARTY_CONTENT` and read it back on 2026-08-27.
- [x] The maintainer's ASR-04 rights decisions for Qwen outputs and built-in speaker presentation,
      marketing audio and scripts, and artwork are attested (`ASR04-2026-11-01`, 2026-11-01); the
      voice-clone marketing sample was removed and the bundled attribution ships. See
      [`content-rights-review.md`](content-rights-review.md); the App Store checkbox is not legal clearance.

## 4. Build the signed IPA

### Analyzer policy

Validate the isolated generic-device Release Analyze log with
`python3 scripts/ios_release_analyzer_warnings.py check --log LOG`.
[The reviewed policy](../../config/ios-release-analyzer-warning-policy.json) currently allows
two bounded toolchain classes, empty cross-platform shims and the absence of an App Intents
dependency. It allows no application-source warning. A new class or count increase blocks the
candidate. Keep the log in governed release output. An incremental build can miss dependency
compilation entirely.

### Authorized candidate route

Use [`release.yml`](../../.github/workflows/release.yml) for signing, archive and export.
The release environment owns the distribution certificate, profile, team and API credentials.
Keep these out of local instructions and logs. Check `scripts/dev.sh release-tools` for
the release CLI pin. This check is local and performs no release action.

1. Confirm the exact release commit, a clean local `main` matching `origin/main`, the
   required successful push CI, the intended version and an unused increasing build number.
   Follow the [tag rules](../../CLAUDE.md). A push requires its own explicit request.
2. On an explicit candidate request use `scripts/ios_candidate_tag.py`. Its `--dry-run`
   performs the preflight, including remote checks, without creating a tag. The real invocation
   signs, verifies and pushes the next `v<version>-ios.<n>` tag. That triggers the iOS path,
   including upload to App Store Connect via the workflow's TestFlight upload step after
   release-environment approval. It does not publish a Mac release.
3. For an explicitly authorized rebuild, dispatch against the exact existing tag with the same
   `tag` input, `archive_ios=true` and `package_macos=false`. The default Mac packaging input
   is true and can replace draft assets. The optional `upload_to_testflight` input defaults
   to false for a manual dispatch. Never select it without upload authority. Recheck the
   build identity first. A previous upload cannot be overwritten.

The workflow first executes `scripts/macos_test.sh gate` plus the generic iOS device-SDK compile as one
contract-bound `platform-readiness` subprocess. Only then does it archive `VocelloiOS`, assert the
bundled catalog, export via `ExportOptions-appstore.plist`, and run the release-blocking
`verify_ios_release_artifacts.py` contract. That verifier checks the
archive and IPA bundle/version/build identities, arm64 Mach-O UUID plus signature-normalized code
continuity, the root privacy manifest, App Group and memory entitlements, configured-team and App ID
prefix consistency, and signing-certificate membership in each provisioning profile. The archive
may be validly development- or distribution-signed; only the exported IPA must use App Store
provisioning, Apple Distribution signing, and no `get-task-allow`. CI deliberately signs the archive
with the imported Distribution certificate/profile UUID. Both signing chains must also pass a local
Apple code-signing trust and validity evaluation. The standalone verifier still accepts Xcode's
normal two-phase local archive/export route. The schema-v2 compact summary omits the team and App ID
prefix. It and the IPA are both hashed into the release evidence before SPDX/CycloneDX
inventories, checksums, provenance attestation, candidate upload, or the optional TestFlight upload
can proceed.

Check the exact version and build again before reusing any evidence. The workflow never
increments the source build number. A new candidate number belongs in `project.yml` and
requires project regeneration, review, deterministic validation and new source-bound evidence.
Keep the signed release directory and `release-evidence.json` together. Validate the iOS
`quality-promotion.json` for that exact source before App Review or public release.
The 2026 public beta waivers belong only to the builds that received them.

## 5. Pre-flight (run before every submission)

After confirming worker and host availability, use the
[preinstalled candidate procedure](ios-device-testing.md#already-installed-distribution-candidate)
on the paired physical iPhone. Supply the verified release directory. Use a new run ID for
a justified retry and preserve the first result.

```sh
scripts/ui_test.sh --lead-only ios smoke --preinstalled-candidate VERIFIED_RELEASE_DIRECTORY --retain-result
```

Review the screenshot index and the actual coverage of the selected rows. Check launch,
navigation, model installation, all three modes, clone enrollment, cancellation, History,
export and recovery. Record the remaining manual checks separately, including permission
prompts, denial and recovery, interruptions, purchases and restore, VoiceOver and large text.
A missing row is a coverage gap. See [manual boundaries](ios-device-testing.md#checks-xcuitest-does-not-cover).
Use [quality promotion](quality-promotion.md) for the independent exact-tag lanes.

## 6. Submit & in-review discipline

1. Confirm the intended App Store version, processed build and matching release evidence.
   Validate the iOS promotion manifest immediately before submission. Check every localization,
   attachment, privacy declaration, rights decision, purchase status and review contact.
   The existing non-consumable was approved with 3.2.0. Check for any new purchase metadata
   version that needs review. Do not recreate the approved product.
2. Confirm the release mode with the maintainer. The 3.2.1 submission used manual release.
   Version creation, metadata writes, attaching a build, submission and release are separate
   actions. Execute only those explicitly requested. Read back the resulting state after
   each authorized change.
3. Keep submission, review and any appeals in the maintainer's private records. Respond
   through the approved channel only with explicit authorization. An approval awaiting
   developer release does not make a version public.
4. After release, verify the distribution state, version, territories and purchase availability.
   Update the [public facts](../../config/public-product-facts.json), listing record and
   checkpoint together, then verify the README and website contracts. Publication of those
   changes still requires a separate push request.

For historical first-submission steps and the former beta workflow, see
`v3.2.1:docs/reference/ios-appstore-submission.md`. The current roadmap and workflow own
the active gates.
