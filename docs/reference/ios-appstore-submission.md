---
status: active
owner: release-qa
reviewed: 2026-11-29
summary: Operator checklist for shipping Vocello for iPhone to TestFlight / the App Store — account prerequisites, App Store Connect privacy and compliance rows, App Review notes, and the credential-bound archive/upload steps.
sourceOfTruth:
  - project.yml
  - config/roadmap.json
  - Sources/iOSSupport/Services/IOSDeviceEligibilityPolicy.swift
  - scripts/ios_device_eligibility.py
  - scripts/verify_ios_release_artifacts.py
  - docs/reference/eu-ai-act-article50-assessment.md
---
# iOS App Store submission runbook

The end-to-end steps to ship **Vocello for iPhone** (`com.patricedery.vocello`) to TestFlight and
the App Store. `config/roadmap.json` owns the live status of every gate below (the release-first
plan's `RF-*` items and the remaining `ASR-*` items); this document is the operator checklist.

Source-of-truth rule: if this disagrees with the code, the code wins.

This runbook is release-only. Commits, pushes, CI, archive, and internal TestFlight
packaging/upload use deterministic verification and do not require a phone, models, or
XCUITest evidence. External TestFlight distribution, App Review submission, and public App Store
release require the exact-tag iOS manifest in
[`quality-promotion.md`](quality-promotion.md).

**Current state (2026-11-29):** Mac and `vocello` CLI shipped **3.1.0** (`v3.1.0`, `RF-61`) on
2026-11-17 and **3.2.0** (`v3.2.0`, `RF-71`, `33e65c15`) on 2026-11-26. By the maintainer's
2026-11-21 decision, there are **no more 3.1 TestFlight builds** and no iPhone 3.0 or 3.1 App Store
release: **3.2.0** (`v3.2.0-ios.4`, build `34`) is the target for the iOS App Store submission.
`RF-72`, Pack B (`RF-68`, `RF-69`), Pack C (`RF-70`, `RF-54`, `RF-57`, closed retaining the shipped
`attn` hybrid baseline unchanged), `RF-71`, `RF-73` (App Store safeguards, 8 GB+ iPad portrait
compatibility admission superseding `RF-42`'s refusal, binary hygiene, 10-language impersonation
guardrails, and website Terms/Privacy/Support updates), `RF-62`, `RF-12`, `RF-42`, `BKL-31`, and
`RF-65` (Path A in `a23d28ff`, `project.yml` at `3.2.0` build `34`) have landed/closed. `release.yml`
archived, verified and uploaded the historical 3.0.0 train (ASR-10 closed on build 24; builds 26 and
27 remain in the 3.0 Public Beta under the maintainer's RF-17 waiver; build 30 `v3.0.0-ios.9` is
superseded), the superseded internal 3.1.0 train (`v3.1.0-ios.1`–`v3.1.0-ios.3`, build 31), and
prior 3.2.0 candidates (`v3.2.0-ios.2` build 32; `v3.2.0-ios.3` build 33 `VALID` in TestFlight). On
2026-11-25, authorized App Store Connect prep applied Age Rating `13+`, `147` territories (excluding
`CHN` alongside the 27 EU territories on both app and export IAP), and Privacy Policy URL readback;
on 2026-11-27, `RF-62` closed (Nov 16 descriptors `sharedLocation: false`, `datingAndRelationships:
false` completed and verified via read-only `asc age-rating view` readback) and the Paid Apps
Agreement, tax forms, and banking became **Active** in App Store Connect with Apple Small Business
Program enrollment submitted. On 2026-11-29, EU DSA Trader verification was submitted in App Store
Connect (`En cours de vérification`) and the maintainer decided to wait 1–3 business days for EU DSA
approval so `3.2.0` submits at **174 territories** (enabling EU-27 on both app and export IAP while
keeping `CHN` excluded; `BKL-41`). The checkpoint ([`../development-progress.md`](../development-progress.md),
Resume now) owns the live candidate state. The App Review submission waits for `v3.2.0-ios.4` (build
`34`) TestFlight processing and promotion validation (`RF-17`), the grouped iPhone-window checks on
processed TestFlight `3.2.0 (34)` (`RF-15`, `RF-35`, `RF-41`, `ASR-06`, `RF-66`, `ASR-05`
screenshots, and the `RF-02` IAP review screenshot), EU DSA Trader verification (`BKL-41`),
`ASR-09`, `ASR-11`, and the maintainer's go (`RF-16`). The App Review readiness audit
(`2026-11-04-app-review-readiness.md`, archived in git history) is the historical 3.0 review
baseline. Any App Store Connect metadata change (including bumping the App Store Connect version
record from 3.0.0 to 3.2.0, switching `releaseType` to `MANUAL`, enabling EU-27 once DSA clears, and
pasting the reconciled [`app-store-listing.md`](app-store-listing.md) copy), upload or submission
still needs its own explicit authorization.
Physical-device XCUITest runs separately at coherent checkpoints; CI and archive packaging are
deterministic-only ([`testing-runbook.md`](testing-runbook.md)). Local development builds derive the
signing team from the keychain's Apple Development certificate (`scripts/ios_device.sh`).

Before any local generic-device compile or archive, verify the selected Xcode installation:

```sh
python3 scripts/lib/ios_platform_preflight.py check
```

The generic physical-device destination needs matching iOS Platform Support/runtime availability
even though it does not run a Simulator. If the check is blocked, restore the component through
Xcode → Settings → Components before signing or archiving; repository release scripts never
download it automatically.

## 0. One-time account prerequisites

- [ ] Apple Developer Program membership active; latest Program License Agreement accepted.
- [x] **iOS Distribution certificate** with its private key, held as the `IOS_DIST_CERT_P12` CI
      secret (§4). This checkbox does not authorize signing or upload.
- [x] App ID `com.patricedery.vocello` has **App Groups** + **Increased Memory Limit** capabilities enabled.
      The `increased-memory-limit` capability is self-serve (no Apple review). It MUST be on the App Store
      provisioning profile or the multi-gigabyte model load is Jetsam-killed on a signed build. The
      exact remote App ID reported both capabilities on 2026-09-04; archive verification remains the
      authority for what the signed candidate actually receives.
- [x] **App Store provisioning profile** for `com.patricedery.vocello` (Distribution → App Store),
      carrying `increased-memory-limit` and the App Group; it expires 2027-07-25. Every candidate's
      exported IPA proves both entitlements and the signing identity through
      `verify_ios_release_artifacts.py` (first on build 24, ASR-10). Regenerate the profile after
      any capability change.
- [x] App record exists in App Store Connect for `com.patricedery.vocello`, with one `en-US`
      localization. Version 3.0.0 (Prepare for Submission) replaced the unreleased 1.0 draft on
      2026-10-12, in category Productivity (secondary Utilities since 2026-11-04) (RF-02), and will be
      updated to **3.2.0** on explicit maintainer request ahead of submission. The 3.0.0 train held
      builds 24–27 and 29–30, the superseded internal 3.1.0 train held `v3.1.0-ios.1`–`v3.1.0-ios.3`
      (build 31), and the 3.2.0 train holds `v3.2.0-ios.2` (build 32), `v3.2.0-ios.3` (build 33),
      and **`v3.2.0-ios.4`** (build `34`). Every new candidate needs an unused build
      number (§4, ASR-08).
- [x] App Store installation eligibility matches the runtime hardware floor. The built bundle
      requires `arm64` and Apple's `iphone-performance-gaming-tier`; the runtime guard admits
      iPhone 15 Pro or newer **and** eligible 8 GB+ Apple silicon (M-series) / A17 Pro iPads in
      portrait compatibility mode (`RF-73`, superseding the historical 2026-11-10 `RF-42` iPad
      refusal so App Review on iPad compatibility mode is never blocked by Guideline 2.1).
      Unsupported devices with less memory still show the localized unsupported-device screen.
      Deterministic source and archive/IPA verification (`verify_ios_release_artifacts.py`) reject
      future eligibility drift (ASR-01) and verify zero dormant device-runner, `QVOICE_*`, or
      `QWENVOICE_*` diagnostic strings (including in `VocelloQwen3Core`) and no
      `UIFileSharingEnabled` in the shipping binary (`RF-73`, Guideline 2.5.19).
      The bundle also sets `LSSupportsGameMode` to NO, because the gaming-tier capability otherwise
      shows the Game Mode banner at every launch; build 27 is the first candidate with it (RF-37).

## 1. Privacy + compliance (App Store Connect)

**Implemented and locally accepted (RF-13, closed 2026-10-16); live product entered (RF-02,
2026-10-12):** the iOS app remains free to generate and listen in all three modes, with free
Built-in output export. The StoreKit entitlement owner and output-provenance export boundary are
implemented, and the local StoreKit exports scenario passed (RF-13). The product has en-US,
fr-CA and fr-FR names and descriptions. Still open:
- Paid Apps agreement, tax forms, and banking became **Active** on 2026-11-27 and Apple Small
  Business Program enrollment was submitted (RF-02; details remain in the maintainer's private
  record, never in Git); EU DSA Trader verification was submitted on 2026-11-29 (`En cours de
  vérification`) and the maintainer decided to wait 1–3 business days for approval so `3.2.0`
  enables the 27 EU territories on both app and export IAP (**174 territories**, `BKL-41`);
- the product's review screenshot from processed TestFlight `3.2.0 (34)` and a final Airplane Mode
  owned-export check on build `34` (`RF-12` passed on build `33`);
- review, which happens with the first submission.
Monetization and App Store submission apply only to iOS. The macOS app remains distributed through
GitHub Releases with unrestricted exports; neither macOS nor CLI gains an entitlement requirement.

The approved identifier is `com.patricedery.vocello.design_clone_export`, reference name
**Design & Clone Export**. The approved US base price is **USD 19.99**, with Apple-managed regional
pricing and no manual regional overrides. Readback confirmed USA/USD, one manual base price and
automatic schedules for 174 other territories. Family Sharing was not enabled during creation;
the API readback omits that flag; it was confirmed off in the web portal on 2026-10-12, when the
localized names and descriptions were entered (RF-02). Review remains pending until submission.
The local-only `Tests/Fixtures/VocelloExports.storekit` fixture carries an arbitrary price, is not
an approved live offer and is never bundled in the app or activated in shipping schemes. RF-02 owns
the remaining account and product metadata work. On 2026-11-10 the purchase's availability was set to
the app's 148 territories and its review note was entered
([`app-store-listing.md`](app-store-listing.md) carries both); on 2026-11-25 China Mainland (`CHN`)
was excluded on both the app and the export IAP (`147` territories, keeping South Korea `KOR` and
`availableInNewTerritories: true`), and readback confirmed 0 IAP review screenshots uploaded
(`state: MISSING_METADATA` pending the screenshot and RF-02 Paid Apps activation). Settings → Design & Clone Export
provides the StoreKit-localized price, Restore, status, privacy/support links and dismissal.
See the [app guide](ios-app-guide.md#ios-export-purchase) for routes and compatibility.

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

The local lane does not qualify the live App Store's offline cache, the App Store sandbox or the
processed TestFlight candidate. RF-12 checks owned exports in Airplane Mode on the processed
TestFlight build, and RF-15's with-purchase export, Restore and Cancel rows wait for RF-02; a
sandbox session needs a confirmed test account and an available configured product. The stateful
control audit reaches and dismisses the purchase options but never buys. Never fake entitlements
for the release acceptance (RF-15) or the 201-take campaign.

- [x] Approve product identifier/reference name, USD 19.99 and automatic regional pricing; create
      the non-consumable and price schedule under explicit authorization, leaving Family Sharing off.
- [x] Complete localized product details (en-US, fr-CA, fr-FR) and territory availability (free
      and iPhone only; 148 territories since the EU removal of 2026-10-27, narrowed to 147 on
      2026-11-25 by excluding China Mainland `CHN` on both app and IAP while keeping `KOR`); Family
      Sharing confirmed off (2026-10-12, RF-02). No submission is authorized.
- [x] Verify purchase/cancellation/pending/failure, restore, relaunch/offline owned access and
      refund/revocation, including every output export surface and Built-in free-export controls,
      in the local StoreKit session (RF-13, `ios-xcui-purchase-20261016-175234-5cbdbead`; the
      lane has since added AUD-07's unverified purchase).
- [ ] Repeat the owned-export check on the processed TestFlight build in Airplane Mode (RF-12).
- [x] Accept the updated Apple Developer Program License Agreement, activate the Paid Apps agreement
      with tax and banking, and enroll in the **Apple Small Business Program** (`15%` vs `30%`
      commission on the USD 19.99 one-time IAP): Paid Apps agreement, banking, and tax forms are
      **Active** and Small Business Program enrollment was submitted on 2026-11-27 (RF-02; private
      receipts and tax records stay in the maintainer's private off-Git record). Wait for Small
      Business Program approval email and verify live StoreKit Sandbox fetches the product before
      submitting `3.2.0`.
- [ ] Capture the IAP review screenshot from the processed TestFlight build at the live USD 19.99
      (decision 2026-10-13), and submit the first IAP in the **same App Store Connect draft
      submission** as version 3.2.0 (2026 ASC flow: click **Add for Review** on version 3.2.0, add
      `Design & Clone Export` into that draft submission, then click **Submit to App Review**
      together). Explain the free/paid boundary and the restore path in the reviewer notes.

Apple references: [purchase types](https://developer.apple.com/help/app-store-connect/reference/in-app-purchases-and-subscriptions/in-app-purchase-types),
[IAP configuration](https://developer.apple.com/help/app-store-connect/configure-in-app-purchase-settings/overview-for-configuring-in-app-purchases),
[review rules](https://developer.apple.com/app-store/review/guidelines/#in-app-purchase).

Current account state (2026-10-12 baseline set in the web portal under RF-02; refreshed via
authorized `asc` read/write readback on 2026-11-25 and 2026-11-27):
- version 3.0.0 (`PREPARE_FOR_SUBMISSION`, 0 screenshot sets), which replaced the unreleased 1.0
  draft (will bump to `3.2.0` on explicit request ahead of submission);
- category Productivity, secondary Utilities (changed from Music on 2026-11-04, maintainer decision);
- free and iPhone only (Apple-silicon Mac and Vision Pro availability off), in **147 territories**
  on both app and export IAP (`availableInNewTerritories: true`): 27 EU territories excluded
  2026-10-27 (BKL-41) and China Mainland (`CHN`) excluded 2026-11-25, with South Korea (`KOR`) kept;
- age rating complete at **`13+`** (`RF-62` closed 2026-11-27): `ageRatingOverride` and
  `ageRatingOverrideV2` read back `THIRTEEN_PLUS` (territory age ratings `THIRTEEN_PLUS`, legacy
  enum `TWELVE_PLUS`, Brazil `SELF_RATED_TWELVE`), and Apple's two Nov 16 descriptors
  (`sharedLocation: false`, `datingAndRelationships: false`) were completed in the web portal and
  verified via read-only `asc age-rating view` readback on 2026-11-27;
- App Privacy published as Data Not Collected, with the `en-US` Privacy Policy URL updated and read
  back on 2026-11-25 as `https://vocello.vercel.app/privacy/`;
- Paid Apps agreement, tax forms, and banking are **Active** in App Store Connect and Apple Small
  Business Program enrollment was submitted on 2026-11-27 (redacted; private details off-Git); the
  export purchase remains `state: MISSING_METADATA` until its review screenshot is uploaded from the
  processed 3.2.0 TestFlight build (RF-12) and attached to the version;
- EU Digital Services Act status set on 2026-10-27 (details in the maintainer's private record);
- export compliance answered: build 30, attached to version 3.0.0 since 2026-11-10, reads back
  VALID with `usesNonExemptEncryption` false, as build 29 did on 2026-11-01, and App Store
  Connect asked no further question.

The `en-US` Support URL and the `USES_THIRD_PARTY_CONTENT` declaration remain configured. Still open:
- `RF-02`'s export IAP review screenshot from processed `3.2.0` TestFlight (`RF-12`) and Small
  Business Program approval email;
- the accessibility declaration, which is voluntary and cannot be published before a version is
  live (see the row below).

App Store Connect readiness is a manual, read-only pass: review the live app identity, platforms,
category, pricing/availability, metadata, localizations and URLs, screenshots, review contact,
content rights, age rating and version state in the App Store Connect web portal, or through the
maintainer's `asc` plugin skills (rorkai's app-store-connect-cli-skills, which drive the Homebrew `asc`
CLI from Rork; reads only, any write needs an explicit
request). The repository pins no App Store Connect CLI and keeps no automated inventory. App Privacy
publication, agreement/tax/banking readiness, DSA trader status and regional-compliance fields are
owner/web checks; record an unavailable answer as pending, never as PASS. Keep only redacted outcomes
(states and counts), never credentials or account identifiers. ASR-11 remains open until that pass
is complete.

- [x] **Privacy Policy URL** = `https://vocello.vercel.app/privacy/` (hosted by this repo's website;
      in-app onboarding, Export Purchase, and Settings → Privacy & Permissions → Privacy Policy link
      to the same URL). **Terms of Use URL** = `https://vocello.vercel.app/terms/` (linked from
      onboarding, inline voice-cloning consent, Export Purchase, and Settings → Privacy & Permissions).
- [x] **App Privacy "nutrition label"**: published as **Data Not Collected** on 2026-10-12 (the
      maintainer's ASR-02 decision of the same day). The rationale and the source facts it rests on are in the
      [content-rights review](content-rights-review.md#asr-02-app-privacy-label-is-data-not-collected).
      Mic audio, transcripts, prompts and generated audio stay local; Hugging Face serves immutable
      static model weights only (no third-party AI inference APIs, Guideline 5.1.2(i)) and its
      standard HTTP request logging is disclosed in the privacy policy. `PrivacyInfo.xcprivacy`,
      the policy and the review notes agree; revisit the decision if the app adds network code, an
      SDK, an account, analytics or a non-Apple purchase path.
- [x] **Encryption**: `ITSAppUsesNonExemptEncryption=false` is already in `Sources/iOS/Info.plist`,
      and the 2026-09-04 API read returned no separate encryption-declaration resource (only HTTPS +
      CryptoKit SHA-256 for download integrity). The processed build 30 reads back `VALID` with
      `usesNonExemptEncryption` false and asks for no further export-compliance information
      (2026-11-10; build 29 read the same on 2026-11-01). Repeat the read for any later candidate.
- [x] **Age rating**: raised from `4+` to **`13+`** on 2026-11-25 (`ageRatingOverride` and
      `ageRatingOverrideV2: THIRTEEN_PLUS`, territory ratings `THIRTEEN_PLUS`), and Apple's two Nov
      16 descriptors (`sharedLocation: false`, `datingAndRelationships: false`) were completed in
      the App Store Connect web portal and verified via read-only `asc age-rating view` readback on
      2026-11-27 (`RF-62` closed). Every future write to App Store Connect requires an explicit
      maintainer request.
- [ ] **Accessibility declaration** (Accessibility Nutrition Labels): none is entered. It does not
      block the submission. Apple's App Store Connect help (read 2026-11-10) says the labels are
      voluntary for now, and that support can be published only for a device with a live App Store
      version, so before 3.2 is live the most that can exist is a saved draft. Complete it only from
      the exact-candidate accessibility evidence; do not infer supported features from source or
      historical device runs. Apple's test is that every common task (first launch, purchase and
      settings included) can be completed with the feature. Draft for iPhone, approved by
      the maintainer on 2026-11-10. Save it in App Store Connect after RF-15's rows on the 3.2
      submission candidate confirm Dark Interface from their screenshots, and publish it once 3.2 is
      live; each is an App Store Connect write on the maintainer's go:

      | Feature | Draft answer | Basis |
      |---|---|---|
      | VoiceOver | Not claimed | Only XCTest's automated audit has run; the hand VoiceOver pass is open (RF-15), as are AUD-06 and BKL-59 |
      | Voice Control | Not claimed | Never evaluated |
      | Larger Text | Not claimed | Maintainer decision of 2026-10-24 (`BKL-31` AX-XXXL audit closed 2026-11-29; stays conservatively unclaimed until dedicated Larger Text walk) |
      | Dark Interface | Claim, once the 3.2 candidate's lane screenshots confirm it | The app is dark only: `UIUserInterfaceStyle` is Dark and the window forces the dark scheme |
      | Differentiate Without Color Alone | Not claimed | No grayscale walk has been done |
      | Sufficient Contrast | Not claimed | Same decision; the purchase sheet failed the contrast audit on build 24 |
      | Reduced Motion | Not claimed | Source honors the setting in two places; never checked on a device |
      | Captions | Not claimed | A take's script is shown, but not as time-synchronized text |
      | Audio Descriptions | Not claimed | The app has no video |
- [x] **Pricing and availability**: free, iPhone only (2026-10-12, RF-02), updated and read back
      on 2026-11-25 at **147 territories** on both the app and the export IAP (27 EU territories
      removed 2026-10-27 + China Mainland `CHN` excluded 2026-11-25; South Korea `KOR` kept;
      `availableInNewTerritories: true`). Review new-territory policy at submission.
- [ ] **Account deletion / Sign in with Apple**: N/A — there is no account and no third-party login.
- [ ] **EU DSA status**: Trader verification submitted on 2026-11-29 (`En cours de vérification`;
      details in the maintainer's private record). Wait 1–3 business days for approval, confirm
      Vocello's per-app Trader status, and enable the 27 EU territories on **both** app and export
      IAP (`147 → 174` territories, keeping `CHN` excluded) before submitting `3.2.0` (`BKL-41`).
- [ ] **Portal-only regional declarations**: verify in App Store Connect web portal that Canada's
      **Part XX of the Income Tax Act** warning is cleared (`Non` on personal services) and that
      **App Information → App Store Regulations and Permits** has no `PENDING_COLLECTION` row.
- [ ] **EU AI Act Article 50**: published audio must ship with the built-in AI marking enabled
      (AudioSeal watermark + WAV provenance chunk; the only off-switch is a registered debug knob).
      Review [`eu-ai-act-article50-assessment.md`](eu-ai-act-article50-assessment.md) for the
      posture and the paid-launch gates (C2PA, Code of Practice, legal review). It is a
      historical, point-in-time assessment (2026-08-06), not current guidance.

## 2. App Review demo notes & attachment (paste into "App Review Information")

The notes text to paste into **App Review Information → Notes** is in
[`app-store-listing.md`](app-store-listing.md#app-review-notes-4000), with the rest of the 3.2.0
listing draft. No demo account is needed (no login); the notes spell out the model download
requirement, developer ownership linkage (`PowerBeef/Vocello`, `PowerBeef02`, `vocello.vercel.app`),
static external services, and 147-territory regional scope so the app is not bounced under
Guideline 2.1, 4.1, or 5.2. Upload the physical-device `RF-66` end-to-end demo recording (covering
onboarding, model install, generation, native Microphone & Speech Recognition permission prompts,
voice-cloning consent, and the `Design & Clone Export` sheet at live USD 19.99) directly into
**App Review Information → Attachment** (keeping an unlisted backup URL in Review Notes).

Storage guidance is grounded in `IOSModelDeliverySupport.ensureSufficientDiskSpace`:
`max(2 × bytes, bytes + 256 MiB)`. The coordinator supplies the bytes still to fetch, without
shared components already installed or bytes already received;
[`model-delivery.md`](model-delivery.md#shared-component-store) owns the rule. For the 3.2 hybrid
artifacts (`artifactVersion` `2026.11.13.1`, `2.226–2.250 GB` decimal), a first model on a fresh install needs approximately
`4.45–4.50 GB` decimal (`4.15–4.19 GiB`) of available space and later models need less; the `5 GB`
advice in the listing notes provides reviewer headroom, not a different runtime policy or a guarantee
against concurrent storage use. Recheck against the candidate catalog before pasting these notes into
App Store Connect.

Before using these notes, close ASR-09. By the maintainer's 2026-10-12 decision, North America,
where App Review runs, is the verified download region, and Europe and East Asia stay unverified as
a recorded residual risk. On 2026-09-01 the North America host passed range and full SHA-256
verification of the three exact iOS artifacts. A fresh full-artifact North America proof within 24
hours of submission remains (ASR-09).

## 3. Screenshots + metadata

- [ ] iPhone screenshots: Apple's screenshot specifications (checked 2026-11-03) require at least one
      screenshot for iPhone with Dynamic Island (medium display), the 6.3-inch size, and App Store
      Connect scales it down for smaller iPhones. The iPhone 17 Pro captures 1206×2622, an accepted
      portrait size for that slot (`APP_IPHONE_61` in the API); 6.9-inch (1260×2736, 1290×2796, or
      1320×2868) and 6.5-inch sets are optional. The same page still calls the 6.5-inch size required
      when no 6.9-inch set is present, so confirm which iPhone size App Store Connect's media manager
      marks required before uploading. Capture from the
      exact signed candidate on the supported **physical device** for Studio, model installation,
      Voice Design, Voice Cloning, Voices, History, and Settings. Reject clipping, stale UI, diagnostic
      state, personal data, and misleading claims. Do not submit the tracked 780×1696 historical image
      or the 1440×1224 Mac images as iPhone screenshots.
- [ ] App name, subtitle (≤30 chars each), description, keywords (≤100), marketing URL
      (`https://vocello.vercel.app`), and copyright. The reconciled 3.2.0 en-US draft is in
      [`app-store-listing.md`](app-store-listing.md) (ready to paste when authorized to bump ASC
      version 3.0.0 to 3.2.0); enter the copyright line in that same ASC metadata update.
- [x] Source support identity is single-sourced in `config/support-contact.json`: the unauthenticated
      support page exposes the monitored address and response owner, the website privacy/footer surfaces
      link it, and Settings opens the exact route. `scripts/support_contact_contract.py` rejects drift,
      placeholders, insecure URLs, and ungoverned response-time promises.
- [x] The production support route returned HTTPS 200 with the expected monitored contact, response owner,
      and privacy link. The `en-US` localization read back the exact governed Support URL in App Store
      Connect on 2026-08-27 and again on 2026-11-25 (`https://vocello.vercel.app/support/`). Verify it
      again once the App Store Connect version record bumps to 3.2.0, and add the same URL to any new
      localization.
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

Before producing a signed candidate, run a generic-device Release Analyze with the repository's
governed caches and validate its log with
`python3 scripts/ios_release_analyzer_warnings.py check --log <log>`. Application-source warnings
are not allowlisted. The reviewed residual MLX isolation, cross-platform shim, no-App-Intents,
mlx-swift Metal header (C++17 extensions) and shared-folder project group classes are count-bounded
by `config/ios-release-analyzer-warning-policy.json`; a warning from a resolved package checkout is
attributed to that dependency, never to repository source. A new warning or count increase blocks
the candidate. Run the analyze in the isolated `build/scratch/derived-data/release-ios` root and
remove it afterwards: an incremental cache skips package compilation, so its log omits the MLX
classes.

Two paths produce the same App-Store-uploadable IPA.

### A. CI (the candidate route)

Add these repo **Secrets** (Settings → Secrets and variables → Actions):

| Secret | What |
| --- | --- |
| `IOS_DIST_CERT_P12` | base64 of the iOS Distribution `.p12` (`base64 -i dist.p12 \| pbcopy`) |
| `IOS_DIST_CERT_PASSWORD` | the `.p12` export password |
| `IOS_PROVISION_PROFILE` | base64 of the App Store `.mobileprovision` (must carry increased-memory-limit) |
| `QWENVOICE_DEVELOPMENT_TEAM` | the 10-char Apple team id |
| `ASC_API_KEY_ID` / `ASC_API_ISSUER_ID` / `ASC_API_KEY_P8` | App Store Connect API key (id, issuer, base64 of `.p8`) |

For a TestFlight candidate, push `main`, wait for its `CI required` check, then run
`python3 scripts/ios_candidate_tag.py` (`--dry-run` first if you like). It refuses a dirty tree, a
`HEAD` other than `origin/main`, a commit whose CI has not passed and a build number App Store Connect
already has, then signs the next `v<version>-ios.N` tag with the configured SSH key, verifies it and
pushes only that tag. That push runs the iPhone path of `release.yml` alone (source authority, the
signed archive, IPA verification and evidence, and the TestFlight upload; no Mac packages) once the
`release` environment is approved. Antigravity may run the script on the maintainer's request
(AGENTS.md: Main is the only published branch); any other release tag stays maintainer-run.

To rebuild an existing tag instead, run the **Release** workflow from the Actions tab, choosing the version tag itself under
"Use workflow from" and entering the same `tag`, with `archive_ios = true`, `package_macos = false`
and optionally `upload_to_testflight = true` to push straight to TestFlight (from the CLI:
`gh workflow run release.yml --ref <tag> -f tag=<tag> -f archive_ios=true -f package_macos=false`).
A dispatch from any other ref is refused by the `release-trigger` job. With `package_macos = false`
the dispatch leaves the macOS draft and its DMGs untouched; left at its default (true) it rebuilds,
re-notarizes and re-uploads the macOS candidate, replacing every asset on the draft. Runs for one
tag, including promotion, never overlap (`concurrency` group `release-<tag>`). The workflow
first executes `scripts/macos_test.sh gate` plus the generic iOS device-SDK compile as one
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

The optional upload is an internal candidate step. Before assigning that build to external testers,
submitting it for App Review, or releasing it publicly, produce and validate the iOS
`quality-promotion.json` against this exact release evidence. This preserves TestFlight as a useful
validation environment without allowing a source-stale phone verdict to authorize public promotion.
Builds 26 and 27 joined the Public Beta under the maintainer's RF-17 waiver (2026-10-26 and
2026-10-29), which covers that distribution only; App Review still requires the manifest.

`release.yml` does not query App Store Connect for an existing build, and it never invents or
increments a build number. The candidate-tag script checks it before tagging; for a dispatch rebuild
or the local route, confirm read-only in App Store Connect (the web portal or the asc-* skills) that
the exact bundle/version/build identity (`com.patricedery.vocello` with `MARKETING_VERSION` and
`CURRENT_PROJECT_VERSION` from `project.yml`) is unused. When it is not, bump
`CURRENT_PROJECT_VERSION` in `project.yml`, run `./scripts/regenerate_project.sh --fast`, review the
diff and rerun deterministic validation. Apple
rejects a reused build number at the altool upload, so a missed check fails the upload; it cannot
replace an existing build.

**Distributing a processed candidate.** Each step is an App Store Connect or GitHub write, done by
the maintainer or by Antigravity on the maintainer's request for that candidate.

1. The run pauses for the `release` environment. Approve it in the Actions tab or with
   `gh api -X POST repos/PowerBeef/Vocello/actions/runs/<run>/pending_deployments
   -F 'environment_ids[]=22764362076' -f state=approved -f comment="<reason>"`.
2. Wait until `asc builds list --app 6794692745 --platform IOS --build-number <N>
   --processing-state all` shows the build VALID, and take its build id.
3. `asc builds test-notes create --build-id <ID> --locale en-US --whats-new <TEXT>`, where TEXT is the
   "TestFlight: what to test" section of `docs/releases/v<version>.md`
   ([`macos-release-qa.md`](macos-release-qa.md) owns that section's rules; `docs/releases/v3.1.0.md`
   is frozen and superseded for iOS, so `docs/releases/v3.2.0.md` owns the 3.2.0 TestFlight notes).
   A published notes file is frozen, so that section is the base text: update the build number and
   the lines specific to the candidate when pasting, not in the file.
4. `asc testflight review submit --build-id <ID> --confirm` submits the build for beta review.
   Internal testers get every build already: the Internal group has access to all builds, so adding
   it by hand is refused.
5. Add the Public Beta group (`asc builds add-groups --build-id <ID> --group
   2375b641-4224-486c-8c0a-0fa326d7b641`) only with the exact-tag promotion or the maintainer's
   explicit waiver for that build.

A new TestFlight build's first launch shows TestFlight's What to Test sheet; tap Continue before a
candidate row ([`ios-device-testing.md`](ios-device-testing.md)).

### B. Local (Xcode-logged-in maintainer)

Do the same manual build-identity check in App Store Connect before resolving or archiving.

```sh
export QWENVOICE_DEVELOPMENT_TEAM=<your-team-id>
./scripts/regenerate_project.sh
scripts/ios_device.sh preflight
mkdir -p build/cache/xcode/source-packages build/scratch/derived-data/release-ios \
  build/scratch/transient/ios-release build/dist/ios
xcodebuild -resolvePackageDependencies -project QwenVoice.xcodeproj -scheme VocelloiOS \
  -clonedSourcePackagesDirPath build/cache/xcode/source-packages \
  -derivedDataPath build/scratch/derived-data/release-ios
xcodebuild archive -project QwenVoice.xcodeproj -scheme VocelloiOS -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/scratch/derived-data/release-ios \
  -clonedSourcePackagesDirPath build/cache/xcode/source-packages \
  -disableAutomaticPackageResolution \
  -archivePath build/dist/ios/Vocello.xcarchive -allowProvisioningUpdates \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  QVOICE_IOS_APP_ENTITLEMENTS=Sources/iOS/VocelloiOSRelease.entitlements \
  "OTHER_CFLAGS=\$(inherited) -fmacro-prefix-map=$PWD=." \
  "OTHER_CPLUSPLUSFLAGS=\$(inherited) -fmacro-prefix-map=$PWD=."
export_options=build/scratch/transient/ios-release/ExportOptions-appstore.plist
cp ExportOptions-appstore.plist "$export_options"
/usr/libexec/PlistBuddy -c "Add :teamID string $QWENVOICE_DEVELOPMENT_TEAM" "$export_options"
xcodebuild -exportArchive -archivePath build/dist/ios/Vocello.xcarchive \
  -exportOptionsPlist "$export_options" -exportPath build/dist/ios/export \
  -allowProvisioningUpdates
```

Then run the mandatory non-device artifact check:

```sh
./scripts/check_ios_catalog.sh
python3 scripts/verify_ios_release_artifacts.py \
  --archive build/dist/ios/Vocello.xcarchive \
  --export-dir build/dist/ios/export \
  --expected-team-id-env QWENVOICE_DEVELOPMENT_TEAM \
  --output build/dist/ios/ios-release-artifact-verification.json
```

This local route may produce a development-signed archive that Xcode re-signs during export. That is
valid: the verifier requires a trusted Apple signing/profile relationship on the archive, then applies
the final App Store distribution rules to the exported IPA and compares signature-normalized code.
The tracked export-options template is read-only input; inject maintainer identity only into the
governed scratch copy shown above.

When a separate physical-device release-validation session was explicitly performed, its local
metadata can additionally be checked with the older device-context verifier. That optional evidence
does not replace the mandatory archive/IPA contract above and does not gate packaging:

```sh
./scripts/verify_ios_release_archive.sh build/dist/ios/Vocello.xcarchive build/dist/ios/export release_metadata.txt
```

For frontend acceptance, run `scripts/ui_test.sh ios smoke` and `scripts/ui_test.sh ios benchmark`
separately at a coherent checkpoint; their result bundles do not gate the archive.

Upload the IPA via Transporter or `xcrun altool --upload-app -f build/dist/ios/export/Vocello.ipa -t ios \
  --apiKey <KEY_ID> --apiIssuer <ISSUER_ID>` (with `AuthKey_<KEY_ID>.p8` in `~/.appstoreconnect/private_keys/`).

## 5. Pre-flight (run before every submission)

The repo's standing iOS quality work covers the code side (audio-session lifecycle, accessibility, dismissible
onboarding, error/empty states, portrait lock, privacy link). Before submitting, additionally confirm on a real
device: launch + all 4 tabs; install a model; generate in each mode; record→enroll→clone with mic/speech permission
**denial + recovery** via Settings → Privacy & Permissions → Permissions (iOS Settings); cancel mid-generation; an incoming call mid-record
keeps the take; VoiceOver reads the primary controls; the largest Dynamic Type doesn't clip the composer.
Most of these are rows of the candidate acceptance (RF-15): run them on the processed build with
`scripts/ui_test.sh ios smoke --preinstalled-candidate` ([Already installed distribution
candidate](ios-device-testing.md#already-installed-distribution-candidate)). What XCUITest cannot drive
goes to the maintainer ([Checks XCUITest does not cover](ios-device-testing.md#checks-xcuitest-does-not-cover));
permission prompts, calls and VoiceOver stay the maintainer's.

## 6. Submit & in-review discipline

1. **2026 App Store Connect submission sequence:** Paid Apps (`RF-02`, Active 2026-11-27), Age
   Rating (`RF-62`, closed 2026-11-27 with Nov 16 descriptors verified), and Privacy Policy URL are
   set; ensure `ASR-05` real-device screenshots (genuine `3.2.0` UI captures only, zero stylized
   fake UI or celebrity voice hints under `2.3.3` / `1.2`), `RF-66` **App Review Information →
   Attachment** video, and `Design & Clone Export` review screenshot are complete. Select **Manual
   Release** (`Pending Developer Release`), attach the processed 3.2.0 build, click **Add for
   Review** on version 3.2.0, add the `Design & Clone Export` IAP into that **same draft
   submission**, and click **Submit to App Review** together — **never submit the first IAP
   standalone**, and prefer US Pacific daytime submission hours (submit one app at a time).
2. **Account & signing hygiene (`3.2(f)`):**
   - Never sign in to the Apple Developer account on shared rented cloud Macs (hardware
     fingerprinting can associate the account with previously banned tenants); keep interactive
     signing on the maintainer's own Mac and CI archive signing on isolated GitHub Actions runners
     via App Store Connect API keys.
   - Never ad-hoc sign or sideload IPAs for friends' devices outside official TestFlight.
3. **While in review:**
   - **Never pull or cancel a build mid-review** for a minor polish; pulling resets queue position.
   - **Reply in Resolution Center before uploading a new binary** whenever Apple asks a question or
     clarification; a reply keeps your place while a new build restarts the queue.
   - **Use formal App Review Appeals** (with archived evidence) rather than blind duplicate
     resubmissions if a reviewer repeatedly ignores Review Notes.
   - **Never leave a rejected submission thread abandoned**; resolve cleanly or withdraw formally.
   - **Archive dated screenshots** of every submission, rejection notice, Resolution Center reply,
     and notes from any App Review phone call in the maintainer's private (off-Git) record.
   - If stuck >14 days in `Waiting for Review` or >7 days after a reply, submit a single polite App
     Review status inquiry or request a callback via App Store Connect.
