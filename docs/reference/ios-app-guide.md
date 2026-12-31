---
status: active
owner: ios
reviewed: 2026-12-13
summary: Consolidated iPhone app map — every screen, element, and option from the user view, and how XCUITest drives each via stable identifiers on the paired physical device.
sourceOfTruth:
  - Sources/iOS
  - Sources/iOSSupport/Services/IOSDeviceEligibilityPolicy.swift
  - Sources/iOSSupport/Models/GenerationDrafts.swift
  - Sources/SharedSupport/Services/ReferenceTranscriptionReviewState.swift
  - Sources/SharedSupport/Services/VoiceClipTranscriber.swift
  - Sources/QwenVoiceCore/GenerationSemantics.swift
  - Tests/VocelloiOSUITests/VocelloiOSUITestCase.swift
---
# Vocello for iPhone — app guide + test-driving reference

A consolidated map of the Vocello iOS app: what every screen/element/option does (user
view) and how XCUITest drives it (stable identifier → action → expected). Use this to understand the
app before touching `Sources/iOS/`. Run iOS UI validation through the repository's XCUITest lanes on a
paired physical iPhone. `scripts/dev.sh ios` verifies compilation against the device SDK.
Simulator routes are unsupported.

> **Where this fits:** this is the canonical "what the app is + how to drive it" reference.
> The testing strategy lives in [`testing-runbook.md`](testing-runbook.md);
> device lanes (`scripts/ios_device.sh`) in [`ios-device-testing.md`](ios-device-testing.md);
> generation-engine internals in [`../ARCHITECTURE.md`](../ARCHITECTURE.md);
> tone/delivery prompt-writing in [`qwen3-tts-prompting-guide.md`](qwen3-tts-prompting-guide.md).
> String Catalog ownership, typed presentation text, and pseudo-localization acceptance are in
> [`localization.md`](localization.md).
> The compact UI state map and lane assumptions are [§7](#7-compact-ui-state-map); the export
> purchase is [last](#ios-export-purchase). Every UI check is an XCUITest lane; what XCUITest cannot
> drive is the maintainer's, by hand.

---

## 1. Overview

Four tabs across the bottom (`rootTab_*`), with **Studio** as the default surface:

| Tab | `rootTab_*` | Purpose |
|-----|-------------|---------|
| Studio | `rootTab_studio` | Compose + generate (three modes — see below) |
| Voices | `rootTab_voices` | Browse built-in speakers + saved (cloned/designed) voices |
| History | `rootTab_history` | Past generations: replay, export, delete, search |
| Settings | `rootTab_settings` | Voice models, clone consent, playback and accessibility prefs |

Three generation modes (Studio segmented control `generateSection_*`):

- **Built-in Voice** (`generateSection_custom`) — pick a built-in speaker + optional delivery.
- **Voice Design** (`generateSection_design`) — describe a voice in natural language.
- **Voice Cloning** (`generateSection_clone`) — use a saved voice, record a new reference, or
  import audio from Files and enroll it permanently.

The UI is what this guide drives. Headless, non-UI device diagnostics are documented in
[`ios-device-testing.md`](ios-device-testing.md); that path is separate from XCUITest.

The App Store bundle requires `arm64` and Apple's `iphone-performance-gaming-tier`, which limits
installation to iPhone 15 Pro and later, and to the eligible 8 GB+ Apple silicon (M-series) iPad Pro
/ iPad Air models and iPad mini (A17 Pro) that Apple lists for the same capability. Under `RF-73`
(2026-11-25, `4703237c`, superseding the earlier 2026-11-10 `RF-42` iPad refusal), the runtime guard
admits iPhone 15 Pro and later **and** those eligible 8 GB+ iPads in portrait iPhone compatibility
mode (`TARGETED_DEVICE_FAMILY` remains `"1"`); unsupported devices with less memory see the localized
unsupported-device screen. `IOSDeviceEligibilityPolicy` owns the source-level predicate and the
minimum model's name; archive/IPA verification rejects any capability drift. The gaming-tier
capability also makes iOS treat the app as a game and show the Game Mode banner at launch, so the
Info.plist sets `LSSupportsGameMode` to NO, and the same checks reject a missing or true value (RF-37).

---

## 2. The app, screen by screen

### Startup — `Sources/iOS/IOSAppBootstrap.swift`

The launch mark shows while the storage-protection pass runs off the main actor and the
dependencies are built. If startup fails, `startup_errorState` shows the reason with
`startup_retryButton`, which runs startup again without a relaunch; `IOSStartupRunner` owns the
pass, so Retry never starts one beside a running pass or after success (AUD-01). On a device build the
registered knob `QVOICE_IOS_FORCE_STARTUP_FAILURE_ONCE` fails the first pass, which
`scripts/ui_test.sh ios smoke --scenario startup-retry` uses to prove Retry. A failed engine
initialization after startup is retried the next time the app becomes active.

An audio file opened into Vocello (Files, Share, Open in) is received at the app root, above the
startup and failure screens, and waits in `IOSExternalImportQueue` until the root view is up and
first-run onboarding has finished dismissing. RootView imports one file at a time: it copies the file
first, so a file that fails closes nothing the user has open; then it closes its own player sheet,
recorder, picker or earlier import review and presents the import cover only once nothing is
presented over the root (a child screen's sheet or an alert keeps it waiting), so the cover is never
dropped. A later open waits for the current one, a newer waiting open replaces an older one, and each
file opens once (AUD-01).

### Onboarding (first run) — `Sources/iOS/Overlays/IOSOnboardingFlow.swift`

Three pages (Welcome → Install → Ready). Controls: `onboarding_skip` (top-right on pages
1–2) and `onboarding_cta` (primary button; label changes per page: "Get started" →
"Continue" → "Open Studio"). Page 3 also displays the concise local-AI and AudioSeal watermarking
notice (`IOSInterfaceText.onboardingAINotice`) with horizontal-fitting Terms of Use
(`onboarding_terms`, `/terms/`) and Privacy Policy (`onboarding_privacy`, `/privacy/`) links
(`RF-73`). Tests interact with these visible controls. There is no hidden onboarding bypass.

### Studio — `Sources/iOS/IOSStudioCanvas.swift`, `IOSGenerationModeViews.swift`

The mode segmented control is `generateSectionPicker` (`.contain`) with
`generateSection_custom|design|clone`. Tests establish Studio state from the visible root tab,
mode segments, composer, and primary action; there is no hidden screen-presence marker.

| Element | Identifier | Notes |
|---|---|---|
| Mode segment | `generateSection_custom\|design\|clone` | Tap to switch mode (keeps its id — not shadowed) |
| Script composer | `textInput_textEditor`, count `textInput_lengthCount` | Multi-line; `textInput_longFormIndicator` shows localized Long-form above the shared 900-character single-take threshold (a Han, kana or Hangul character counts three, `SingleTakeScriptBudget`) and is absent for shorter scripts; `textInput_koreanLongFormCaution` warns under a long-form script that Auto sends as Korean, hidden while a take runs (RF-60). Editor retains the shared 30,000-character ceiling. |
| Setup prompt | `textInput_setupAction`, `textInput_setupNotice` | `IOSStudioSetupPrompt` (`RF-73`): compact one-tap shortcut above the chips when a mode needs setup (for example opening the Voice Brief editor in Design or prompting inline cloning consent in Clone) |
| **Generate CTA** | `textInput_generateButton` | Shown when the mode's model is installed; enabled once the script is ready (Design also needs a brief; Clone needs a reference and triggers one-time inline consent if not yet recorded) |
| **Install CTA** | `textInput_installModelButton` | Shown instead of Generate when the model is **missing** (see §3) |
| Cancel | `textInput_cancelButton` | Inside the generating progress bar |
| Error retry | `textInput_generationError` | Multi-line wrapped retry/dismiss bar on a failed generation (`RF-73` fixes clipping and dismiss behavior) |
| Foreground-exit notice | `textInput_backgroundNotice` | Shown on return after leaving the app stopped a take or long-form project; tap to dismiss |
| Player controls | `studio_livePreview_playPause`, `studio_livePreview_cancel`; `studio_inlinePlayer_playPause`, `studio_inlinePlayer_download`, `studio_inlinePlayer_dismiss` | Live streaming preview and completed-take controls. The enclosing card is `studio_livePreview_card` while streaming and `studio_inlinePlayer_generation_<uuid>` once complete. |
| Cadence review | `studio_inlinePlayer_cadenceNotice`, `studio_inlinePlayer_cadenceRetry` | An accepted take with unusual pause spacing remains playable and saved, but exposes a non-color-only warning and an explicit “Generate again” action using the currently visible settings. Severe gaps remain rejected before this surface. |

**Selector pills (chips)** — `studioChip_*` identifiers are directly queryable in Studio. Per mode:

| Mode | Identified pills |
|---|---|
| Custom | `studioChip_voice` → voice picker · `studioChip_delivery` · `studioChip_language` · `studioChip_seedPin` (only while a seed is pinned) |
| Design | `studioChip_voiceBrief` → brief editor · `studioChip_delivery` · `studioChip_language` · `studioChip_seedPin` (conditional) |
| Clone | `studioChip_reference` → saved voice, `referenceClip_recordNewClip`, or `referenceClip_importAudioFile` (a failed Saved Voices load shows `referenceClip_savedVoicesErrorState` with `referenceClip_savedVoicesRetryButton`, PA-30) · `studioChip_bankDelivery` (only while a bank member is selected) · `studioChip_language` · `studioChip_seedPin` (conditional) |

`studioChip_seedPin` (DP-15) shows the pinned sampling seed; tapping offers the unpin
confirmation, returning to a fresh seed per take. `studioChip_bankDelivery` (DP-16) shows the
selected emotion-bank persona's current delivery and opens the bank member sheet below.

Clone reads the persistent `voiceCloning_consentAcknowledgment` preference (`Settings → Privacy &
Permissions`). When consent is not yet recorded, the first cloning action (Record, Import, Save as
voice, or Studio Clone setup) presents the one-time scrollable inline `IOSVoiceCloningConsentSheet`
(`voiceCloning_inlineConsentContinue`, `voiceCloning_inlineConsentCancel`,
`voiceCloning_inlineConsentTerms`, gated through `VoiceCloningConsentPolicy.gateInlineAction`,
`RF-73`); confirming records the same persistent preference, which can be turned off again in
`Settings → Privacy & Permissions` at any time without deleting saved voices or history. The optional
transcript selects transcript-backed conditioning; no transcript selects the separate audio-only
x-vector path. The reference transcript's language describes the conditioning clip only. Auto output
language always resolves from the script being synthesized; an explicit Studio language always wins.

Studio lifecycle state is attempt-scoped. `StudioGenerationCoordinator.start` returns an opaque
token that every single-take and long-form live or terminal callback must present. Delayed success,
failure, deferred cleanup, or cancellation callbacks from an older take therefore cannot clear or
replace a newer take. Cancel keeps the matching attempt nonterminal until the engine-owned
cancellation barrier returns; a barrier failure is shown to the user, and a repeated Cancel cannot
start a second barrier for the same attempt.

Leaving the foreground (PA-15) cannot keep generating, because iOS refuses GPU work from a suspended
app. On `.background` the app requests finite background time and cancels the running Studio attempt
through the same barrier with the typed `shutdown` reason (a single take, or a segment regeneration,
is discarded and never reaches History; a long-form project keeps its completed segments for Resume
project). A non-user reason reaches the engine barrier before the Swift task is cancelled, so the
engine records `shutdown` rather than `user`. Once the barrier returns, and only while the app is
still in the background, the runtime release is requested explicitly; the grant ends when the last
release of that exit completes, on return or on expiry. Returning to `.active` drops a still-deferred
background release and shows the notice above. The screen stays awake while a generation or
long-form run is active. The decisions live in `IOSBackgroundGenerationPolicy`.

History's SQLite database lives in the App Group container, where holding a lock while suspended
terminates the app (0xDEAD10CC). The queue observes GRDB's suspension notifications (IOS-11):
`IOSHistoryDatabaseSuspensionState` suspends it when the app leaves the foreground without a
background-time grant, or when that grant ends while the app is still backgrounded, so work the
grant covers finishes first. A write that meets the suspension rolls back and is classified as a
transient `.locked` failure, never as damage; a short-form take stays in `history-outbox/`, and
returning to `.active` resumes the database and reconciles History so it commits. A long-form
acceptance that meets it is not rolled back (PA-30): its journal is marked resumable on the writer,
before any other History write can see it, the acceptance retries until History resumes, and if the
run is stopped first, the reconcile after resume (or after a relaunch) completes it and keeps its
audio. One the suspension stopped before anything was prepared retries the same way, or is
discarded with its candidate when the run is cancelled.

Short-form Built-in, Design, and Clone takes share one execution boundary in
`IOSSingleTakeGenerationExecutor`. Views construct the exact mode request and perform any
mode-specific preparation (including Clone priming), then the executor singularly owns frontend
timeline submission/terminal recording, engine invocation, materialized-output cancellation
cleanup, playback handoff, History outbox persistence, and optional Files export. Successful
inline-card publication remains attempt-scoped in the view after the shared boundary returns.

Scripts above the single-take limit route to a long-form project in all three modes
([long-form-generation.md](long-form-generation.md)): the helper line narrates per-segment
progress, and says so when the run waits between segments for a hot iPhone to cool (RF-48); the
dock's Cancel stops the whole run, a stopped project with reusable takes exposes
`longform_resumeChip`, and a completed in-session project exposes `iosLongForm_segmentsChip`, a
setup-row chip whose confirmation-dialog items (`iosLongForm_regenerateSegment_<index>`) regenerate
one segment with a fresh recorded seed and reassemble the joined output. The completed project
surfaces the joined output as the inline player item.

### Bottom sheets — `Sources/iOS/Sheets/IOSBottomSheets.swift`

Sheets are separate overlays, so **inside-sheet elements keep their own identifiers**
(not shadowed). Every sheet has a confirm header and/or `bottomSheet_close` (×).

**Voice picker** — rows `voicePickerRow_<id>`, per-row preview `voicePickerPreview_<id>`,
confirm `voicePicker_confirm`. Selecting a row is **provisional** (sheet stays open) —
tap Confirm to commit + dismiss. Preview plays audio without selecting/closing.

**Language picker** — rows `languagePicker_<rawValue>` (e.g. `languagePicker_auto`,
`languagePicker_english`), confirm `languagePicker_confirm`.

**Delivery picker** — confirm `deliveryPicker_confirm`; a 2-column preset grid in two labeled
sections per the DP-14 measured split — "Distinct deliveries" (Neutral/Sad/Calm/Whisper) then
"Directional hints" (Happy/Angry/Fearful/Surprised) — with cells `deliveryPickerPreset_<presetID>`
and the hints advisory as the section footer (`deliveryPickerSheet_hintAdvisory`); and a custom
tone editor: `deliveryPickerSheet_customTone` (toggle in), `deliveryPickerSheet_customTone_editor`
(text, `/500` counter `deliveryPickerSheet_customTone_charCount`),
`deliveryPickerSheet_customTone_examples`, `deliveryPickerSheet_customTone_back`.

**Bank delivery picker** (Clone only, DP-16) — `IOSBankDeliveryPickerSheet`: one row per bank
member (`bankDeliveryRow_<voiceID>`; Neutral is the persona's base voice, each emotion row that
delivery's verified reference). Selecting applies the concrete member voice through the ordinary
`applySavedVoice` path and dismisses.

**Voice brief editor** (Design only) — `voiceBrief_editor` (multi-line) + `voiceBrief_confirm`.
Design needs a brief, typed or taken from a starter, before Generate.

### Voices tab — `Sources/iOS/IOSVoicesView.swift`

Container `screen_voices`. Filter chips `voicesFilter_all|builtIn|saved`. Built-in rows
`voicesRow_<speakerId>` (e.g. `voicesRow_aiden`); saved-voice rows `voicesRow_saved_<id>` (an
emotion-bank member's caption reads "Voice bank · <Delivery>"; standalone voices read "Cloned
reference" — every member stays listed because each reference clip is individually previewable).
When Saved Voices cannot be read and none is listed, `voices_errorState` names the failure (or the
busy-store message while it retries on its own) above the Save card, with `voices_retryButton`
(PA-21, IOS-07), so a failed load never looks like an empty library.
The Save a New Voice card has one visible action: `voices_saveNewVoice` starts the recorder
(iPhone also imports reference files — the "Import audio file" row, `voices_importAudioFile`,
presents a native `fileImporter` for WAV/MP3/AIFF/M4A and continues through the same
name → review sheet, restored 2026-08-15; a saved Voice Design voice can also serve as the
clone reference through the Studio handoff). Studio Clone exposes the same permanent-enrollment
pipeline directly through `referenceClip_importAudioFile`; it dismisses the custom reference panel
before presenting Files and never creates a session-only reference. The enrollment sheet exposes
`saveVoice_nameField`, `saveVoice_transcriptEditor`, `saveVoice_transcriptionStatus`,
`saveVoice_referenceLanguagePicker`, `saveVoice_useAudioOnlyButton`, and `saveVoice_saveButton`; the
first Record, Import, or Save action surfaces the one-time inline `IOSVoiceCloningConsentSheet`
(`RF-73`), while `saveVoice_consentRequired` (passive one-line Save Voice reminder) and
`iosRecord_consentRequired` appear whenever consent is off, pointing to `Settings → Privacy &
Permissions` (PA-17, RF-73). A matching `.txt` sidecar is preferred;
otherwise `VoiceClipTranscriber` starts automatically on device (status in
`saveVoice_transcriptionStatus`), keeps Save disabled until the
result is reviewable, and cannot replace a manual edit with a delayed result. If recognition cannot
produce text, the user must enter text or explicitly choose Use audio only. A transcript whose
language remains inconclusive also requires an explicit Reference language selection. The app
persists typed, privacy-safe enrollment evidence (source, outcome, attempted locale order,
availability/on-device support, scores, confidence, and an evidence digest) beside the saved voice;
it stores no diagnostic transcript copy or raw Speech error. The reviewed transcript and reference
language survive relaunch, while delayed recognition can never overwrite a sidecar or manual edit.
Save prepares an opaque
candidate that does not enter the catalog until any quality warning is explicitly kept. Cancel, Discard, and
outside dismissal discard the candidate, however the flow closes (a host dismissal or a Studio mode
switch included) and even while a save is still staging it; a candidate an app session that ended
mid-review left behind goes at the next review save (F-01). A successful commit creates
`voicesRow_saved_<id>`, hands the reference to Studio Clone, selects it in `studioChip_reference`
and starts ordinary Clone priming. The selection and its consent state drive one task that
loads the model and prepares the reference. When a selection changes during preparation,
only the latest pending selection waits for the old task to unwind. It checks the current
selection and eligibility again before starting. Selecting the same voice again can restart
that work after an idle unload. The Generate action keeps its on-demand fallback.
Each saved row exposes `voicesRowMenu_<id>` with
`voicesDelete_<id>`; confirmation `voicesDeleteConfirm_<id>` names the exact voice and explains
that deleting one voice-bank member leaves the others. Delete waits while a take or a long-form
project runs, since a long-form Clone project reads the voice again for every segment, and a retained
project that reads the deleted voice can no longer resume or regenerate a segment (F-01).
Delete stops a matching preview, removes
the engine assets and prepared prompt caches, and clears a matching Studio draft/handoff; failures
remain visible and retryable. Search is `voicesSearchField`.

Explicit F-01/ICI-4 device acceptance is `scripts/ui_test.sh ios saved-voice-lifecycle`. It requires
`ICI Direct Clone Import.wav` without a matching `.txt` staged in the app Documents directory and
drives the genuine direct Clone import, automatic transcription, permanent enrollment, Clone
generation, preview, confirmation, deletion, and draft-cleanup surfaces. It never runs in ordinary
CI or release work.

### History tab — `Sources/iOS/History/HistoryScreen.swift`

Search `historySearchField`; the trash control `historyClearMenu` (drawn at 34 pt, a 44-pt target)
opens one confirmation, `historyClearConfirm` / `historyClearCancel`, that clears History and deletes
its audio; if some audio files could not be deleted, a notice says how many
(`historyClearIncompleteDismiss`, also shown when a single row's audio could not be deleted); that
audio stays on a durable removal list that every reconcile retries and the recovery banner counts,
and when even that list cannot be written the notice says the file remains instead of promising a
retry (AUD-05); retry `historyRetryButton`. Deleting a long-form project's row deletes its segments
and their audio with it, and the row's confirmation names the segment count; a project a long-form
save changed since the delete read it deletes nothing, and the Not Deleted notice
(`historyDeleteRefusedDismiss`) says History was busy. There is no "Keep Audio Files"
option on iPhone (PA-21, IOS-10): outputs live in the private App Group `outputs/`, which neither
the app nor Files can reach once their rows are gone, while backup would keep carrying them. Copies
already exported or saved to a Saved outputs folder are outside the app and are not touched. macOS
keeps the option because Finder reaches its output folder. Audio that earlier iPhone clears kept is
offered once for a confirmed removal in Settings → Models & Files (PA-30). Mode-filter chips
`historyModeFilter` container + `historyModeFilter_all|custom|design|clone`. Rows:
`historyRow_<id>`, tap area `historyRowTap_<id>` (opens player), menu `historyRowMenu_<id>`
(Play / Save audio / Pin seed / Delete — the pin item `historyRowPinSeed_<id>` appears only for
takes with a recorded seed and lands in that take's Studio mode with `studioChip_seedPin`
visible), delete-confirm `historyRowDeleteConfirm_<id>`. Grouped by Today /
Yesterday / Previous 7/30 Days / Earlier. A long-form project is one joined row plus a per-segment
disclosure (`history_longFormSegmentsToggle_<digest8>`); search flattens the grouping, and orphan
segments (no joined output yet) stay visible as ordinary rows. The list loads bounded pages of 500
entries (a long-form project counts once and brings all its segments); `historyShowMoreButton`
loads the next page (AUD-05). While the whole archive fits in what is loaded, search and filters run in memory as
before; otherwise `GenerationHistoryPageQuery` answers them in SQL with the list's own predicate,
so a match is never hidden beyond the loaded page. Reads take no SQLite write transaction unless a
long-form journal is pending.

Database failures are typed and fail closed. The error state does not masquerade as empty History;
destructive actions remain disabled until `historyRetryButton` completes a successful read.
Published single takes are written to the local `history-outbox/`, when storage permits, before their
idempotent SQLite commit. Startup and History entry reconcile pending rows. If attention remains,
`historyRecovery_banner` exposes `historyRecovery_retry` and `historyRecovery_export`, and a
confirmed `historyRecovery_discard` sets aside records that cannot be verified (A2-02) or long-form
recovery data Retry cannot resolve (F-16), keeping them on the device. A Discard that a device
failure (full storage, a missing permission) stopped says so in an alert
(`historyRecovery_discardFailedDismiss`) and the notice stays for Retry; clear-all
uses a resumable database-first marker so a database failure cannot delete audio behind live rows.
The banner states one notice chosen by `GenerationHistoryRecoverySnapshot.notice`: a clear that did
not finish has its own copy (Retry resumes it) and no count is ever zero. A clear that is refused or
fails shows an alert (`historyClearFailedDismiss`) whose localized message, shared with macOS, says
nothing more was deleted and to retry from the banner if the clear did not finish. A removal list
that could not be read is reported by its own notice until Retry from it discards the list; the
audio it named is not deleted (PA-30).
If the outbox write itself fails, the app-wide `historyUnqueued_banner` offers
`historyUnqueued_retry` and `historyUnqueued_export` while successful audio stays playable.
That retry identity is app-session memory, not crash-safe recovery; export before quitting if
retry fails. Manual storage retry never regenerates audio. Clear-all refuses unqueued records.

Long-form generation and segment regeneration await the shared journaled acceptance boundary.
Unique candidate audio, segment/joined QC, and manifest serialization precede accepted History
mutation. A failed replacement retains the previous accepted project; interrupted commits are
reconciled before History is read or written. Progress counts unique completed segments, including
reused ones, once. Completed segments are individually saved and remain exportable/deletable in History after
abandonment or relaunch; project continuation is still in-session only. They are not reported as
a saved project until whole-project acceptance succeeds. Manifest v4 stays compatible;
generation continuation is not restored across app launches.

A corrupt long-form journal does not hide unrelated standalone History. Project rows stay withheld
and mutations fail closed; Export Recovery Files can retain the private bounded journals for repair.
The warning explains that exports may include script text and local paths; exporting does not repair
or delete the originals.

### Settings tab — `Sources/iOS/Settings/SettingsScreen.swift`

The compact Settings heading (`iosSettings_title`, localized as Réglages) introduces the hub
(`screen_settings`) and its three flat groups: Audio, App Language and Models & Files;
Design & Clone Export; Privacy & Permissions, Accessibility, and About. The shared tab dock is
unchanged. Six `iosSettings_<category>Row` links push into the existing Settings navigation stack;
categories are `audio`, `appLanguage`, `modelsFiles`, `privacyPermissions`, `accessibility`, and `about`.
Each has `screen_settings_<category>` and a 44-point `iosSettings_<category>BackButton`.
The hub uses the shared Settings group and destination-row presentation with macOS. The tab dock
keeps its identifiers and layout, but its Dynamic Type growth is capped at the first accessibility
size (ISU-5) so Settings rows stay reachable at AX-XXXL; its icon is hidden from VoiceOver.
Its secondary lines show the playback summary, interface language, model readiness and app version;
full explanations remain in the detail pages and accessibility hints. Values wrap below titles
instead of competing for a narrow trailing column.
No nested navigation stack is introduced. App Language adds a UI-only persisted preference,
defaulting to System Default, then native-name choices from complete bundled translations (ten:
English, French, Spanish, German, Italian, Brazilian Portuguese, Simplified Chinese, Japanese,
Korean and Russian; RF-36 completed the last strings in builds 25 and 26). It does not select the
language of generated speech. The observable app-lifetime owner updates typed display copy without
replacing runtime dependencies; system dialogs may retain the OS language. The [localization evidence](localization.md#evidence)
records the ten-language and pseudo-AX-XXXL walk on the physical iPhone at `a285c887`.
It does not establish signed-candidate acceptance or spoken VoiceOver coverage.

Audio retains `iosSettings_autoPlayToggle` (default on); the Take variation menu
(`iosSettings_variationRow`) is retired with the setting (RF-58). Models & Files owns `iosSettings_voiceModelsRow` and
`iosSettings_savedOutputsRow`, including the existing History/folder picker and bookmark behavior.
It also offers, once, the audio earlier History clears left in the private `outputs/` (PA-30;
`IOSLeftoverAudioCleanup`): `iosSettings_leftoverAudioRow` shows the file count and total size of
WAV files in the take folders, written before the current app session, whose name no History row,
queued or committing take, or pending removal names. Its confirmation offers
`iosSettings_leftoverAudioRemove` (only regular files, through the History guarded removal, decided
again against History at that moment), `iosSettings_leftoverAudioKeep` (ends the offer for good) and
`iosSettings_leftoverAudioCancel`; a failure is reported (`iosSettings_leftoverAudioFailureDismiss`).
Nothing is offered while a clear or long-form acceptance is pending, or while History, its outbox
or its removal list cannot be read fully. The Mac outputs folder is never touched.
Accessibility owns `iosSettings_reduceMotionToggle` and `iosSettings_reduceTransparencyToggle`.
Privacy & Permissions retains `voiceCloning_consentAcknowledgment` with its revocation caption
(turning it off leaves saved voices and history intact), jurisdiction-neutral AI disclosure,
AudioSeal watermark transparency note (`RF-73`), `iosSettings_privacyPolicyRow` (`/privacy/`),
`iosSettings_termsRow` (`/terms/`), and `iosSettings_openIOSSettingsRow`. About owns
`iosSettings_supportRow` (`/support/`), `iosSettings_reportIssueRow` (`/support/#report`, `RF-73`),
`iosSettings_openSourceRow`, `iosSettings_sourceCodeRow`, and the dynamic, non-interactive
`iosSettings_versionLabel`. Support and Source Code retain their URLs.
Rows use decorative symbols, wrapping labels and subordinate trailing values at ordinary sizes;
values reflow below their labels at accessibility sizes. No forced
Dynamic Type limit or fixed-width value column is used. Models & Files and Accessibility have
short contextual introductions. About starts with a compact Vocello identity, local-voice tagline
and the installed bundle's version/build, rather than a duplicate version row. The unchanged
cloning disclosure sits outside its consent card, before the policy and permissions group.
Decorative symbols fit 20-point artwork inside 28-point slots; Back chevrons stay within their
44-point controls with a muted surface. Text retains semantic scaling. At accessibility sizes, switch tracks reflow
below their labels rather than reserving a narrow trailing column.

The restrained gold `iosSettings_exportPurchaseRow` opens the same purchase sheet as all export
entry points. Its summary reflects locked/checking/unlocked state and never displays a price.
The sheet separates the benefit, free functionality, one-time/no-subscription reassurance,
full-width live StoreKit-price action (`exportPurchase_buy`), Restore (`exportPurchase_restore`),
one-tap `Export Now` (`exportPurchase_exportNow`, re-verifying StoreKit entitlement after unlocking
from a take), horizontal-fitting policy/terms/support links (`exportPurchase_privacy`,
`exportPurchase_terms`, `exportPurchase_support`), and thank-you text (`RF-73` also eliminated the
initial loading flash and raised contrast and footer-link Dynamic Type spacing). All purchase states
and disabling rules remain unchanged.
If product information cannot load while verified export access is already unlocked, the notice
explicitly confirms that exports remain available. Product availability does not revoke access.
New Settings/purchase presentation copy is typed and has catalog entries in all ten interface languages.
Model names, actions and statuses are localized display values; model IDs, installation behavior
and purchase policy remain unchanged.
The existing Settings localization walk includes a French-Default pass alongside the four
English layout configurations. Shared lifecycle tests explicitly select English in the app's
process-local launch arguments; localization walks may override it, and the phone's persisted
language is untouched. Compilation alone does not qualify that physical-device journey. The
accessibility row on TestFlight build 24 found partial Dynamic Type support on Studio and the
purchase sheet, purchase-sheet contrast, and clipped text in Design and Clone at AX-XXXL (`BKL-31`);
`RF-73` (`da5ce80d`, `71dd7d53`) resolved the purchase-sheet contrast and footer-link Dynamic Type
slice, while the remaining Studio Dynamic Type items stay tracked under `BKL-31`.

`iosSettings_openSourceRow` pushes `screen_openSourceLicenses`. The offline browser is generated from
the exact application SwiftPM resolution (with `Sparkle` scoped to macOS only under `RF-73` so iOS
omits desktop-only dependencies), owned-runtime license/NOTICE/origin records, the three hybrid
production model revisions (`RF-59`), and Meta AudioSeal (`MIT`) auxiliary model weights
(`auxiliaryModelWeights` in `config/third-party-attribution-policy.json`, verified across all three
catalogs, `b896fce1`). Rows expose `iosAttributionRow_<componentID>` and
`iosModelAttributionRow_<modelID>-<variantID>`; the 44-point
`iosSettings_openSourceBackButton` returns to About. Each detail exposes complete license text,
applicable NOTICE/origin text, pinned identity, and the upstream source without requiring network access.
The resource is fail-closed in deterministic and archive/IPA verification.

`iosSettings_voiceModelsRow` pushes the dedicated `screen_voiceModels` destination. That screen
keeps the system navigation bar hidden and provides the compact 44-point
`iosSettings_voiceModelsBackButton` returning to Models & Files, the `iosSettings_storageRow` summary, and the three
`iosModelRow_<modelID>` lifecycle rows (full state contract below). Both surfaces derive their
bottom content clearance from the greater of the shared fade metric and RootView's measured dock
height, plus the existing spacing. The same environment value serves Settings detail and attribution
scroll content. These surfaces reflow values/actions vertically
at accessibility Dynamic Type sizes. At ordinary text sizes each model keeps its icon, name,
metadata, textual status, and sole valid action in one compact summary row; two-action states and
accessibility sizes reflow below the summary without reducing the 44-point control targets.

### Player + overlays

Full-screen player (`Sources/iOS/Sheets/IOSPlayerSheet.swift`):
`iosPlayer_playPause`, `iosPlayer_download` (labeled "Share"),
`iosPlayer_scrubber`, `iosPlayer_transcript`, and — only when a caller
supplies a distinct save handler — `iosPlayer_save`. Recording overlay (`Sources/iOS/Overlays/IOSRecordingOverlay.swift`):
`iosRecord_close`, `iosRecord_start` / `iosRecord_stop`, `iosRecord_retake`, `iosRecord_use`, and the
conditional `iosRecord_consentRequired` notice.
Lifecycle toasts (`IOSEngineLifecycleToast.swift`) cover engine paused/recovering/restarted
(auto-dismiss after 4 s) and engine error (persists until dismissed or state changes), labeled
`engineLifecycleToast_<id>` with ids `interrupted`, `recovering`, `invalidated`, `failed`.

**Audio session (PA-21, AUD-02).** `IOSAudioSessionOwner` is the only code that calls
`setCategory` or `setActive`; `IOSAudioSessionLedger` (`Sources/iOSSupport/Services/IOSAudioSessionPolicy.swift`)
decides the steps. Launch sets `.playback` without activating, and returning to the foreground
changes nothing, so opening Vocello leaves Music or Podcasts playing. Players and the recorder claim
the session when they start: the shared Studio player holds its claim until the app leaves the
foreground, the player sheet, inline card and clip review hold `.playback`, voice-picker samples
hold a mixable claim, and the recorder holds `.record` (which outranks playback while held). The
session deactivates with `.notifyOthersOnDeactivation` only when the last claim is released, and
the default category is restored afterwards. `IOSPlaybackExclusivity` keeps one player audible:
a starting player or recording pauses the others, and a paused live preview does not resume on
its next chunk. It also holds the one observer of the session's interruptions and route changes
(AUD-02): a call, Siri, an alarm or a lost output (headphones unplugged, Bluetooth gone) pauses the
player sheet, the inline card, voice samples and clip review, none of which resumes on its own; the
shared Studio player keeps its own observers, which resume a file after a call. A Pause, an interruption, unplugged headphones or another player (even while the
preview is still buffering or the take has no chunk yet) holds the take: no chunk, underrun
recovery or final-file handoff plays it again, only Play; an underrun alone resumes on its own, and [when the preview starts or pauses](../ARCHITECTURE.md#9-cross-platform-sharing) follows the speed of the device. Leaving the foreground drops every claim and hands the session back; until the app
is active again a claim changes nothing, so a late live chunk or an interruption ending in the
background cannot reactivate the session. `AVAudioPlayer` players claim without blocking
(`activateAsync`); only the player sheet's load and the recorder's start use the blocking
`activate`, off the main actor, and the recorder starts capturing once the session is configured.
A recording that stops itself at its time cap releases its claim like an explicit stop.

---

## 3. Model download management & state (generation precondition)

**A generation is impossible without the mode's model installed.** Three mode models map
to the contract: `pro_custom` (Custom), `pro_design` (Design), `pro_clone` (Clone). Both apps ship
one mixed-precision model per mode (the `attn` hybrid: 4-bit with the talker's attention at 8 bits, RF-59); the iOS-eligible set comes from
`qwenvoice_ios_model_catalog.json`.

### Per-model states (Settings → Voice Models, `iosModelRow_<modelID>`)

| State | Visible control | What it means |
|---|---|---|
| Not installed | `iosModelDownload_<id>` ("Install") | Default; nothing staged. Install asks first: "Download [mode]?" with the size and allowed networks (`iosModelDownloadConfirmButton`, RF-41) |
| Queued / waiting / downloading / retrying | `iosModelCancel_<id>` (visible "Cancel"; VoiceOver "Cancel download") plus phase/progress detail | Durable request awaiting its turn or connectivity, actively transferring, or applying a typed retry |
| Verifying / installing / cancelling / deleting | Text-and-symbol status plus phase detail | Hash/receipt validation, atomic install, cancellation barrier, or removal is in progress; no invalid competing action is shown |
| Failed | `iosModelRetry_<id>` ("Retry") | Retry preserves verified files |
| Incomplete | `iosModelRepair_<id>` ("Repair") plus `iosModelDelete_<id>` ("Remove") | Repair revalidates the incomplete package; Remove discards it through the named confirmation |
| Installed | `iosModelStatus_<id>` ("Ready") plus `iosModelDelete_<id>` ("Remove") | Ready to generate; removal is visible without opening an overflow menu |
| Update available | `iosModelUpdate_<id>` ("Update") plus `iosModelDelete_<id>` ("Remove") | Installed and still usable, but the pinned catalog identity moved on; Update re-downloads the changed files through the authenticated delivery path |
| Update required (RF-59) | `iosModelUpdate_<id>` ("Update") | An earlier Vocello installed this mode's model, which this build replaces; nothing usable is installed, so the mode cannot generate. Update asks first ("Update [mode]?") |

**Model update after an app update (RF-59).** When an earlier build's models are on the phone, the
first launch asks once for all of them (`iosModelUpdatePromptConfirm` / `iosModelUpdatePromptLater`):
the reason, the total size and the allowed networks (RF-41). Update records the consent for exactly
those artifacts and queues every model; later launches resume without asking, never under Low Data
Mode, and never a model the user cancelled or postponed with Later (it stays "Update required" until
Update, and no launch asks again) or one whose download failed (the failure's class is kept in the
update ledger; it waits for Retry). The consent is cleared once nothing is left to update, so a later
set of models asks again. On a phone without the space to keep the earlier models meanwhile, the
alert says they are removed first (their shared blobs pinned, so the tokenizer is still reused); a
download that already failed for want of space while earlier models remain is asked about again on
the next launch, this time with their removal first, even after consent (Later stops it). The
ledger, reclaim and removal work holds a background-time grant (`IOSBackgroundTime`). A banner above every tab counts the
models ready (`iosModelUpdateBanner`), then notes the space the earlier models freed
(`iosModelUpdateBanner_done`, dismissed with a tap). Studio's install button reads "Update [mode]".

A storage error while recording a completed install or removal leaves the installed files or
their deletion intact. Voice Models shows a separate notice until the user acknowledges it
with `iosModelDeliveryWarningDismiss`. A failed transfer keeps its verified work for Retry.

Cancel opens a confirmation dialog: `iosModelCancelDownloadConfirmButton` (cancel, deletes staged
data). There is no paused state or Resume control. Waiting for connectivity comes from URLSession.
Downloads use Wi-Fi unless the Voice Models switch Download over cellular
(`iosSettings_cellularDownloadsToggle`, off by default, RF-35) allows cellular data. Each request
carries the setting (`allowsCellularAccess`), so turning it on or off applies to downloads started
afterwards (PA-21, IOS-08). With the switch off, the waiting state reads "Waiting for Wi-Fi", and its
detail, the Voice Models caption and the onboarding install page say that a download on cellular
waits for Wi-Fi. With it on, the state reads "Waiting for a connection", the caption says models
download over Wi-Fi or cellular, and the waiting detail says a download started before the switch
waits for Wi-Fi. The control audit turns the switch on and back off (`voice-models-cellular`). An active task separately reports no progress after 20 seconds. `iosModelProgress_<id>` exposes
exact `durable logical catalog bytes / catalog bytes` while transfer is incomplete. The visible
detail derives its percentage and byte counts from that same presentation value, alongside
smoothed speed, ETA, retry reason, and verified-file reuse. Transfer completion replaces the
determinate bar, which keeps a visible trailing rail segment so a rounded 99% capsule cannot look
finished, with `Download complete — finishing setup`; verification and installation use
indeterminate `Checking downloaded files` and `Making the model available offline` activity.
Only terminal `Ready` is complete. MD-3's physical-device closure proved this UI truth remains
correlated with authenticated publication across cancellation, adoption, shared-component reuse,
three-model installation/removal, and relaunch; the lane remains the regression authority.

One bundle-aware background URLSession lives for the app lifetime. On launch, the atomic v2 ledger
and current catalog adopt exactly matching tasks, cancel stale/unknown/duplicate tasks, and create
only missing tasks. Progress remains monotonic through backgrounding, process relaunch, and retry.
Delegate files move into durable App Group staging before the callback returns, and UIKit's
background completion waits for durable install/failure postprocessing. Full contract:
[`model-delivery.md`](model-delivery.md).

The explicit `scripts/ui_test.sh ios model-download` procedure follows this redesigned state model
instead of assuming an empty screen: it snapshots canonical readiness, normalizes only its fixed
test-owned root through visible Cancel/Retry/Remove controls, verifies the `Not Installed` →
`Downloading` → `Ready` action contract, confirms one real cancellation and restart, adopts the
restarted Custom transfer across termination/relaunch, installs Design and Clone, removes all three
through their named confirmations, and finally proves the canonical snapshot is unchanged. A
five-minute no-advance watchdog distinguishes an advancing slow transfer from a stuck adopted
request, captures the stalled row, and drives isolated visible cleanup before restoring the
canonical snapshot.

### The Studio gates generation on the installed model

The composer's primary CTA reflects model readiness:

- **Model missing → `textInput_installModelButton`** (Install CTA; `textInput_generateButton` absent).
- **Model installed → `textInput_generateButton`** (Generate CTA).

Tapping **Install [mode]** opens Settings → Models & Files → Voice Models with that mode's download
confirmation (RF-41, Guideline 4.2.3(ii)): "Download [mode]?", the model's size, and the networks
the Download over cellular switch allows. Download (`iosModelDownloadConfirmButton`) requests the
model through the existing app-lifetime installer; Cancel (`iosModelDownloadDismissButton`) starts
nothing. A model already transferring, or offering Repair or Retry, just shows its row. The selected descriptor is captured at the tap and handed to Voice Models once; Studio
text, selections and references stay unchanged. Ordinary Settings navigation and Back do not start
or replay downloads or confirmations. Progress,
queueing, cancellation, storage checks and errors remain owned by the normal model-delivery path;
installation does not automatically start generation. The isolated model-download acceptance lane
exercises this shortcut for Built-in, Design and Clone; no normal smoke lane downloads models.

So "is this mode ready to generate?" is **test-readable from the Studio surface**: if
`textInput_installModelButton` is present, the model isn't installed.

### Generation-test preconditions

**Always confirm the mode's model is installed before composing/generating.** XCUITest requires
Generate rather than Install. Destructive install/cancel/delete actions are outside normal lanes.

### Model lifecycle sequence

- **Install:** Settings → Voice Models → `iosModelDownload_<id>`.tap() → `iosModelDownloadConfirmButton`.tap()
  (`confirmModelDownload()`) → (wait for complete → `iosModelStatus_<id>` = "Ready"). Update asks the
  same way; Repair and Retry continue a download already confirmed, without asking.
- **Cancel:** `iosModelDownload_<id>`.tap() → `iosModelDownloadConfirmButton`.tap() → `iosModelCancel_<id>`.tap() →
  `VocelloUIWait.exists(element("iosModelCancelDownloadConfirmButton"))` → tap it → Install reappears.
- **Retry/cancel:** Retry a failed request with `iosModelRetry_<id>` to reuse verified files. Cancel
  an active request with `iosModelCancel_<id>`, then confirm `iosModelCancelDownloadConfirmButton`;
  staging is removed only after URLSession cancellation callbacks and tasks are terminal.
- **Delete:** `iosModelDelete_<id>`.tap() → `deleteModelSheet_confirm`.tap() → Install reappears.
  The compatibility container identifier `iosModelMenu_<id>` remains around the visible Remove
  action for older automation; new tests drive `iosModelDelete_<id>` directly.

---

## 4. What each option means

### Modes

- **Built-in Voice** — a built-in Qwen3 speaker reads your script, with an optional delivery
  style. Fastest, most consistent path.
- **Voice Design** — describe a voice in plain language (character, age, accent, gender,
  pitch); the model invents a new voice from that brief each call. Name gender + concrete
  pitch register to avoid underspecified results. The result can be saved and reused in Clone.
- **Voice Cloning** — supply a reference clip by recording in-app on this iPhone, selecting a
  saved voice, or importing a WAV, MP3, AIFF, or M4A file directly from the Clone reference panel.
  A neighboring `.txt` file prefills an imported clip's transcript; otherwise the same on-device
  recognizer used for recorded enrollment runs automatically. The editable review must resolve to
  text or an explicit Use audio only choice before Save becomes available. Enrollment permanently
  saves the app-owned reference and hands it directly to Clone. The transcript is optional after
  that explicit review: its presence selects transcript-backed
  conditioning, while an empty transcript uses the genuine audio-only x-vector path. Voice-cloning
  consent (`voiceCloning_consentAcknowledgment` in Settings → Privacy & Permissions, or confirmed
  once via the inline `IOSVoiceCloningConsentSheet` on first cloning action) must be enabled before
  Generate. Saved voices from the Voices tab are reusable references. Clone
  cannot take a separate delivery instruction on current checkpoints — the delivery must live in
  the reference clip. Curated emotion reference banks make that practical: a bank persona's
  members enroll as ordinary saved voices ("Voice bank · <Delivery>" captions in Voices), and
  selecting the persona in Clone offers a Delivery chip that swaps between its verified
  per-emotion references ([emotion-reference-banks.md](emotion-reference-banks.md)).

### Speakers (Built-in Voice) — `qwenvoice_contract.json`

9 built-in: **Aiden, Ryan** (English) · **Vivian, Serena, Uncle Fu, Dylan, Eric** (Chinese) ·
**Ono Anna** (Japanese) · **Sohee** (Korean). Default: Aiden. Speakers carry baked-in
delivery biases (e.g. Ryan is naturally expressive; start from Aiden/Serena for a neutral read).

### Delivery — `Sources/QwenVoiceCore/EmotionPreset.swift`

8 presets: **Neutral** (a real instructed preset since 2026-08-01), plus
**Happy, Sad, Angry, Fearful, Surprised, Calm, Whisper** — one instruction each. The picker is
sectioned by the measured DP-12/DP-14 split: **Neutral, Sad, Calm, Whisper** are distinct
deliveries a listener identifies above chance (`EmotionPreset.distinctDeliveryIDs`); **Happy,
Angry, Fearful, Surprised** are directional hints that move energy and pace reliably while the
named emotion may not land on every take, and selecting one shows the shared advisory copy.
`Excited` and `Dramatic` were retired 2026-08-03 (DP-10): both scored below the chance floor for
cross-preset separability, so neither was a control a listener could act on.
The user-facing **intensity** control was retired 2026-08-02: DP-3 measured the `strong` copy at
nearly double the recognisability of `normal` (mean per-preset recall 0.278 against 0.157, chance
0.053) and showed the two tiers are not separable from each other, so a fresh preset selection ships
one tier per preset: Happy and Angry ship their normal copy (DP-22 measured the happy/angry
distinction only at the normal tier; `EmotionPreset.normalTierShippedIDs`) and every other preset
ships its strong copy. `EmotionIntensity` survives internally so the delivery matrix harness can still address
both texts and drafts saved earlier resolve to exactly what they stored. Or write a **custom tone** (free text, 500-char cap) — see
[`qwen3-tts-prompting-guide.md`](qwen3-tts-prompting-guide.md) for the prompt-writing rules (combine emotion + pace +
pitch + timbre; describe the sound, not a persona; English is the current preset baseline, while
freeform directions need not match the spoken language; note that negative constraints like "without
laughing" are unmeasured and lack ablation support). Comparative instruction-language quality remains unqualified; see the
dated language research (`2026-09-21-instruction-language-research.md`, archived in git history).

### Languages — `GenerationSemantics` / language picker

**Auto** (detected from the script's Unicode ranges / `NLLanguageRecognizer`) or pinned to
one of 10: English, Chinese, Japanese, Korean, German, French, Russian, Portuguese, Spanish,
Italian. The instruction/brief language and saved-reference language are independent of the
spoken-text language. Clone Auto uses target text, not the language of its reference transcript.
Schema-2 generation receipts retain stored selection, detected target, reference transcript,
final model language, think/no-think token mode, and conditioning mode separately.

### Cross-cutting

- **One model per mode** — since RF-59 both apps ship the same hybrid model per mode; the earlier
  Speed (4-bit) and the Mac's Quality (8-bit) packages are retired, and a 3.0 install updates to it.
- **Reproducible takes** — every take samples as the model's reference does (the Take variation
  setting is retired, RF-58). Each generation records its effective seed in History (schema v6);
  "Pin seed" on a History row reproduces that take on demand and the Studio Seed chip shows/unpins
  the state (DP-15). Batch
  generation is intentionally absent from iOS.
- **Script length** — Studio shows `textInput_longFormIndicator` above 900 characters (a Han,
  kana or Hangul character counts three, so about 300 in Chinese or Japanese), where
  generation automatically becomes long-form. The editor retains its 30,000-character ceiling;
  the separate custom-tone field retains its `/500` cap.

---

## 5. Driving through XCUITest

`VocelloiOSUITests` uses stable accessibility identifiers, condition-based waits, and shared test
support. Coordinates, OCR taps, and label-only fallback tables are not accepted test selectors.

Canonical flows:

- Onboarding → Studio: advance or skip until the Studio tabs and composer are visible.
- Custom: select Custom, confirm model readiness, configure voice/delivery/language, compose,
  Generate, then verify the completed player and matching deterministic evidence.
- Design: select Design, enter a voice brief, compose, Generate, and verify telemetry.
- Clone: enable consent through Settings, select Clone, choose a saved reference, compose,
  Generate, and verify telemetry.
- History: open the History tab, find the generated take, and replay it.
- Settings: review model and preference state; visibly enable persistent Clone consent for
  acceptance, and restore temporary reversible changes such as Auto-play.

Gotchas:

1. Picker selection is provisional until its visible Confirm action is activated.
2. Dismiss the keyboard before Generate when it obscures the button.
3. Wait for cold model loading rather than repeating a click.
4. Attach named screenshots at important semantic states and failures.
5. Cancelling and removing models belong only to `scripts/ui_test.sh ios model-download`, which
   cleans up through visible Settings controls. Two other routes install models and remove
   nothing: `smoke --scenario update-models` and the candidate `first-launch` row
   ([§7](#what-the-lanes-assume)).
6. Settings clearance uses the genuine `rootTabDock` container, not a single tab button (the dock
   has two rows at accessibility sizes). Production bottom padding follows the measured dock
   height rather than a fixed Dynamic Type estimate. Layout assertions require the entire element within the
   unobscured viewport. Explicit oversized-navigation activation instead requires a visible central
   44-point band and XCUI hittability; this is never accepted as full-row layout evidence.

---

## 6. Remaining test-coverage gaps (driveability backlog)

Most interactive controls now carry an `accessibilityIdentifier`. If a future scenario needs a
control without one, add a stable identifier before automating it; label-only and coordinate
fallbacks are not supported.

- **Mode meta labels** ("Built-in voice" / "Designed voice"), section headings, empty-state cards,
  and sheet titles are currently descriptive rather than test-driving targets.
- **Lifecycle toasts** — transient, but labeled with `engineLifecycleToast_<id>`.

A separate, optional follow-up is consolidating **all** ids (most are inline string
literals today) into `Sources/iOS/IOSAccessibilityIdentifiers.swift` so they're grep-able
constants — a refactor, not a behavior change.

---

## 7. Compact UI state map

XCUITest is the only automated UI evidence and runs on a paired physical iPhone; the iOS Simulator
is unsupported. Vocello opens on the Studio tab in Custom mode; explicit handoffs may change the
in-session Studio mode, and the Studio selector changes the composer in place.

| Surface | Purpose | Stable identifier family |
| --- | --- | --- |
| Studio | Custom, Design, and Clone generation | `rootTab_studio`, `generateSection_*`, `studio_*`, `studioChip_*`, `textInput_*` |
| Voices | Saved voices and built-in speakers | `rootTab_voices`, `screen_voices`, `voicesRow_*` |
| History | Generated takes, playback, export, deletion | `rootTab_history`, `historyModeFilter*`, `historyRow_*` |
| Player sheet | Full-screen playback with karaoke transcript and scrubber (opens from a History row) | `iosPlayer_*` (`_close`, `_playPause`, `_scrubber`, `_download` — labeled "Share"; `_save` renders only when a caller supplies a distinct save handler, and `_transcript`) |
| Settings | Models, preferences, clone consent, storage, permissions, About | `rootTab_settings`, `iosSettings_*`, `iosModel*`, `voiceCloning_consentAcknowledgment` |

### What the lanes assume

- Full smoke and the benchmark never install or delete models: they visibly assert that Built-in
  Voice (Custom), Voice Design, and Voice Cloning models are Ready before generating (one hybrid
  model per mode since `RF-59`). Three routes change model state (§3):
  `scripts/ui_test.sh ios model-download`, the isolated lifecycle proof and the only one that
  cancels and removes; `smoke --scenario update-models`, which on explicit request accepts the
  RF-59 model update prompt that follows an update from an earlier Vocello (or else taps each
  installed model's Update) and waits for the updated models to read Ready; and the candidate
  `first-launch` row
  (`smoke --preinstalled-candidate ... --scenario first-launch`), which installs the missing
  shipping models on a fresh install.
- They use a prepared non-PII benchmark clone voice and enable the persistent
  `voiceCloning_consentAcknowledgment` through its visible Settings row when needed; the choice
  intentionally stays on for later testing. The benchmark may enable Auto-play for a run and
  restores its prior value. System permission enrollment is attended setup.
- Smoke requires the completed player and the matching History row; the benchmark validator adds
  readable audio and exact telemetry evidence per take. Smoke prepares Design in its dock-layout
  journey without generating, so its takes are Custom. It records only in its record-then-play
  journey (AUD-02), which saves nothing and leaves the permission prompts to the maintainer; Files
  import and enrollment are separate explicit scenarios.
- Destructive History actions are outside the smoke and benchmark lanes.
- VoiceOver, Dynamic Type, Reduce Motion and Reduce Transparency remain product requirements, but
  the minimal lanes do not claim them as coverage.

### Test routing

| Goal | Command |
| --- | --- |
| Device/environment readiness | `scripts/ios_device.sh preflight` |
| Physical-device UI regression | `scripts/ui_test.sh ios smoke` |
| Full UI generation matrix | `scripts/ui_test.sh ios benchmark` |
| UI frame-health scenarios | `scripts/ui_test.sh ios perf` |
| Physical-device deterministic/runtime diagnostic | `scripts/ios_device.sh gate` |

Never validate with an iOS Simulator, Simulator Browser, a third-party UI-automation driver, or a
committed coordinate table. A check no lane covers gets its own XCUITest scenario; what XCUITest
cannot drive is the maintainer's, by hand (`CLAUDE.md`).

---

## iOS export purchase

Generation, listening, internal History and voice enrollment remain free. One iOS non-consumable
unlocks outward Design/Clone audio export. Built-in exports remain free; macOS and CLI are unchanged.
Apple approved **Design & Clone Export** with the 3.2.0 launch on December 6, 2026.
The [December release record](../development-progress.md) shows the app and purchase enabled
in 174 territories, including the EU-27, with 12 metadata locales for 3.2.1. The app displays
the price returned by StoreKit. Verify changing account fields in the
[submission runbook](ios-appstore-submission.md#availability-and-purchase).

The local StoreKit fixture passed its historical exports check in October. The 4.0 development
probe at `a285c887` stopped on `preexistingLocalTransactions`. Keep that result separate from
App Store purchase availability. Any transaction cleanup belongs to the maintainer.

This is the official iOS app's export purchase, not a restriction on the MIT-licensed source.
Self-built forks may change the checks; they do not acquire an official Apple entitlement by doing
so. No licensing server or obfuscation is planned to prevent source modification. Keep public product
configuration separate from private developer credentials as described in the
[security boundary](../../SECURITY.md#open-source-purchase-boundary). Unmodified self-builds are not
promised live purchase support under a different signing identity; use the isolated test fixture only
through the governed test route, never a shipping unlock or production credential copied from the maintainer.

- Studio Save/Download, expanded-player Share, History/segment export and optional Files folder
  copying use the **finished output's mode**, never the current Studio selection. Unknown generated
  modes require unlock. Internal storage and playback never consult the entitlement.
- Settings → **Design & Clone Export** (`iosSettings_exportPurchaseRow`) opens purchase options.
  `exportPurchase_buy` displays the StoreKit-localized one-time price; `exportPurchase_reload` handles
  product unavailability; `exportPurchase_restore` explicitly syncs. Pending, cancellation and
  verification failures have visible status; dismissing the Apple Account prompt during Restore is a
  cancelled restore, not an App Store failure (A4-02). `exportPurchase_close` dismisses without export;
  after unlocking from a take, one-tap `exportPurchase_exportNow` re-verifies StoreKit entitlement and
  opens the share sheet (`RF-73`), and the sheet never silently shares without user action.
- Restore and export merge verified StoreKit updates by transaction ID while an entitlement
  scan runs. A refund overrides an older grant for that purchase. A different valid purchase
  in the same scan still unlocks export. An unverified transaction cannot unlock export.
- Automatic folder copying never starts a purchase or changes the folder. Without verified access,
  paid-mode clips remain in History for manual export afterward. The folder explanation states this
  behavior. A paid-mode clip that finishes during startup checking waits for that entitlement scan
  (a local StoreKit read) and is copied if it verifies the unlock; until then the Saved outputs row
  reports that the take stayed in History (A4-01). The copy stages its bytes beside the destination
  and replaces a same-named file only once complete (A3-01).
- New Design-generated Saved Voices retain `generatedSourceMode` in existing enrollment metadata
  through candidate commit and reference playback. Imported/recorded originals remain recoverable
  for free. Legacy Saved Voices lack origin metadata and stay exportable without retrospective
  inference, rewriting or deletion. When a voice's metadata exists but cannot be read (damaged, or
  written by a newer build), the voice's audio decides: Design and Clone publications embed their
  mode as Vocello provenance and stay locked, while a recording carries none and stays free.
  Existing History entries already record their generation mode.
- Actual failed-storage recovery audio/journals remain freely exportable. Only the existing enqueue/
  outbox recovery surfaces provide this exception; ordinary History/player/folder exports do not.
  This preserves the rule against making data recovery a payment demand.
- Refund/revocation removes paid export access, **never clips, voices, drafts, History or playback**.
  Access uses verified StoreKit entitlements and its offline cache, not a local paid flag. No app
  server, cloud inference, login, diagnostics bypass or receipt logging was introduced.

### Outward export inventory (audited 2026-09-14, source-side)

Every path that lets audio leave the iOS app, its provenance source, and the boundary it crosses.
`scripts/repo_invariants.sh` keeps the inventory honest: an activity or share surface may exist only
in `IOSExportGate` across `Sources/iOS`, `Sources/iOSSupport` and the shared views (a shared view
sharing audio must carry an `#if os(iOS)` branch through the gate), and nothing but the two import
pickers' default folder and the headless enrollment staging path touches the Documents directory
(`UIFileSharingEnabled` was removed from `Sources/iOS/Info.plist` and is banned by
`verify_ios_release_artifacts.py` under `RF-73`); generated output lives in the App Group container.

| Surface | Source | Provenance | Boundary |
| --- | --- | --- | --- |
| Studio inline player Save / Download | `IOSStudioInlinePlayerCard` | finished output's mode | `IOSExportGate.perform` / `.share` |
| Expanded player Save / Share (Studio, History, Saved Voices, previews) | `IOSPlayerSheet` | item's recorded mode; saved voice `generatedSourceMode`, or with unreadable metadata the audio's own Vocello provenance, else `.originalReference`; bundled previews `.builtIn` | `IOSExportGate` |
| History row export | `HistoryScreen` | row's recorded mode | `IOSExportGate.share` |
| History failed-storage recovery files | `HistoryScreen` | `.recoveryRecord` (free by policy) | `IOSExportGate.share` |
| Unqueued-generation banner export | `GenerationHistoryEnqueueWarning` (iOS branch) | `.recoveryRecord` (free by policy) | `IOSExportGate.share`; the `ShareLink` is macOS-only |
| Saved-outputs folder copy after generation (single take and long-form joined output) | `IOSSavedOutputsDestination.exportIfConfigured` | generation mode of the saved row | `IOSExportCommerce.permits` before any copy; never starts a purchase |
| Inbound `onOpenURL` audio (received in `QVoiceiOSApp`), Files import pickers | `RootView`, `IOSVoicesView` | not an export (import only) | none needed |
| Headless enrollment staging (`ios_device.sh enroll-clone-fixture`) | `IOSDeviceDiagnosticsRunner` (`#if QVOICE_DEVICE_DIAGNOSTICS`, stripped from shipping Release builds under `RF-73`) | reads a staged reference from Documents, deletes it after enrollment | not an export |

No App Intent, Shortcut, URL scheme, drag, pasteboard, Quick Look or document-browser route exists on
iOS. Long-form projects export only through their joined History row and the folder copy above.

The stateful control audit reaches and dismisses the purchase sheet but never buys or restores.
The local StoreKit lane (`scripts/ui_test.sh ios purchase --retain-result`) drives the real sheet against a
UI-test-only fixture; the [device-testing guide](ios-device-testing.md#local-storekit-purchase-lane)
describes it, and the [submission procedure](ios-appstore-submission.md#1-privacy--compliance-app-store-connect)
owns the processed-build purchase checks and the account work.
