---
status: active
owner: release-qa
reviewed: 2027-01-02
summary: Live App Store listing record for Vocello for iPhone 3.2.1 (READY_FOR_DISTRIBUTION across 174 territories including EU-27, 12 locales) plus the unpublished 4.0.0 draft: the changed description passages, What's New and App Review notes. Any update to App Store Connect requires an explicit maintainer request.
sourceOfTruth:
  - config/public-product-facts.json
  - Sources/Resources/qwenvoice_contract.json
  - Sources/Resources/Localizable.xcstrings
  - Sources/Resources/qwenvoice_production_model_catalog.json
  - config/support-contact.json
  - docs/releases/v3.2.1.md
  - docs/releases/v4.0.0.md
  - docs/reference/content-rights-review.md
---
# App Store listing: Vocello for iPhone (3.2.1 live; 4.0.0 draft)

**Status: Vocello 3.2.1 (build `36`, `v3.2.1-ios.3`, version ID `f9ab64b0-9ebc-4e65-9579-cb7d3e914d68`) is live on the App Store (`READY_FOR_DISTRIBUTION`, released 2026-12-10) across `174` territories including all 27 EU member states (`CHN` excluded; EU DSA trader contact verified 2026-12-09 under `BKL-41`) and localized across 12 App Store locales, alongside `Design & Clone Export` (`6809878634`, `APPROVED`).**
The [4.0.0 draft](#draft-updates-for-upcoming-version-400) is unpublished. `project.yml`
currently specifies build `37`. `v4.0.0-ios.1` is a prospective tag. Use exact-tag results
and obtain explicit authorization before any App Store Connect write.
Keep this file and [`ios-appstore-submission.md`](ios-appstore-submission.md) in step with live App Store Connect state.

The copy follows `website/PRODUCT.md`:
- it says local, not on-device;
- it uses sentence case;
- it has no em dashes, hype or first-person plural.

Every claim below traces to a source listed above. Counts in parentheses are Apple's limits
(UTF-8 bytes for App Review notes; characters for store-listing fields).

## App information

| Field | Value | Notes |
|---|---|---|
| Name (30) | Vocello | Already set; unchanged (7). |
| Subtitle (30) | Local AI voice studio | 21. Alternatives: "Text to speech, made locally" (28), "Private AI text to speech" (25). |
| Privacy Policy URL | https://vocello.vercel.app/privacy/ | Matches the website canonical URL and in-app Settings link. |
| Terms of Use URL | https://vocello.vercel.app/terms/ | Linked from onboarding, inline cloning consent, Export Purchase, and Settings → Privacy & Permissions. |
| Age Rating | 13+ (`RF-62` closed 2026-11-27) | Raised from 4+ on 2026-11-25 (`THIRTEEN_PLUS`) and completed on 2026-11-27 with Apple's Nov 16 descriptors (`Shared Location = No`, `Dating and Relationships = No`), verified via read-only `asc age-rating view` readback. |
| Territories | 174 live (of 175) | Live on the App Store across 174 territories including all 27 EU member states (`BKL-41` closed 2026-12-09 after EU DSA Trader verification; `CN` excluded, `KR` enabled) on both app and export IAP. |

## Live Version 3.2.1 (en-US; 12 locales live)

### Promotional text (170)

```text
Proven performance. Private by design. Hear your script in a built-in voice, a voice you describe, or a permitted voice clone, generated locally on your iPhone.
```

### Description (4000)

```text
Proven performance. Private by design.

Vocello is a local voice studio for your iPhone. Write a script, choose or describe a voice, and Vocello speaks it with a 1.7-billion-parameter speech model running locally on Apple Silicon in Swift and MLX. There is no account, no cloud service, no subscription and no usage meter.

Three ways to make a voice

- Built-in Voice: nine speakers across ten languages, with English, Chinese, Japanese and Korean natives. Pick a delivery such as Neutral, Sad, Calm or Whisper, or describe in your own words how a line should sound. Exporting Built-in Voice takes is free.
- Voice Design: describe a new voice in plain words, such as "a warm, clear narrator with a gentle British accent," and Vocello shapes a voice around your voice brief locally on your iPhone. Save the ones you like and use them in any script.
- Voice Cloning: record a short clip, or import a WAV, MP3, AIFF or M4A file, of a voice you own or have permission to use. Vocello follows that reference voice. Add the clip's words, or transcribe them locally, so your Saved Voice reuses a prepared clone prompt for the strongest match.

Measured speed and long scripts

- Made for real projects, not short demos. On iPhone 17 Pro, warm generation runs at a 0.53 to 0.57 real-time factor across all three modes (below 1.0 is faster than listening speed), with bounded memory across long sessions.
- Keep typing past the single-take limit and your script becomes a long-form project that plays while the remaining segments generate. Regenerate any one segment without redoing the rest.
- Generate speech in English, Chinese, Japanese, Korean, German, French, Russian, Portuguese, Spanish and Italian. The interface is available in ten languages too, chosen separately from the speech language.

Keep, reuse and share

- Every take lands in Generation History with its settings and the seed it used. Pin a seed to reproduce a take, or leave it unpinned for a fresh reading each time.
- Saved Voices keep your designed and cloned voices ready for the next script.
- Share or save exported audio through the share sheet.

Free to use, one optional unlock

- Generation, listening, seed pinning, Generation History and Saved Voices are free in every mode, with no daily cap.
- Exporting Built-in Voice takes is free too, so complete voiceovers and narration can be saved and shared without paying.
- One optional one-time purchase, Design & Clone Export, unlocks exporting Voice Design and Voice Cloning audio outside Vocello. There is no subscription.

Private by design

- Vocello never sends your scripts, voice descriptions, recordings or generated audio anywhere. They leave your iPhone only when you export them, or in your own iPhone backups. Vocello collects no data.
- Every generated take carries an inaudible watermark and a provenance note that mark it as AI-generated. If you publish audio of a cloned real voice, disclose that it is AI-generated.

Before you start

- Vocello requires an iPhone 15 Pro or later, or an eligible Apple Silicon or A17 Pro iPad with 8 GB+ memory (in portrait compatibility mode). On an iPhone 15 Pro, a take can take longer to generate than it lasts, so live preview may pause while it catches up; the finished take plays without pauses. Each voice mode uses its own model of about 2.2 GB, downloaded once over Wi-Fi, or over cellular data if you allow it in Settings; keep at least 5 GB free while a model installs.
- Takes come from an AI model and can contain mistakes, such as a missing word or a delivery that misses the request. Vocello rejects takes that fail its audio check instead of saving them; generate again for a different take.

Privacy Policy: https://vocello.vercel.app/privacy/
Terms of Use: https://vocello.vercel.app/terms/
```

### Keywords (100)

`text to speech,tts,narrator,narration,voiceover,clone,audiobook,podcast,read aloud,multilingual` (95)

The keywords avoid words the name and subtitle already index (Vocello, local, AI, voice, studio),
and they name no third-party brand: the content-rights review allows the Qwen and Hugging Face
names only descriptively.

### URLs

| Field | Value |
|---|---|
| Support URL | https://vocello.vercel.app/support/ (already set; matches `config/support-contact.json`) |
| Marketing URL | https://vocello.vercel.app |

### What's New (live 3.2.1)

The live sections were compared with a read-only App Store Connect export on January 2, 2027.

```text
Vocello 3.2.1 is a maintenance update that makes generation faster and more reliable, with no model re-download required when updating from 3.2.0.

- Faster on iPhone 17 Pro: recovers generation speed (0.53 to 0.57 real-time factor) and lowers peak GPU memory by 335 MB to 448 MB while keeping iPhone 15 Pro and 16 Pro tuning intact.
- Faster repeated Voice Cloning: caches prepared reference prompts in memory while keeping fixed-seed output identical to 3.2.0.
- Instant offline export: unlocked Design & Clone Export users can tap Export Now right away even without a network connection.
- Clearer downloads and cleaner audio: improves Wi-Fi and cellular download status reporting with localized retry reasons across all ten interface languages, moves saved-folder bookmark resolution off the main thread, and stops players and recorders cleanly when entering the background.
- Refined accessibility and iPad compatibility: improves VoiceOver and Dynamic Type layout in Settings and Voice Design, uses an alert confirmation for Cancel Download, and enforces the 8 GB memory requirement on newer iPads.
```

## Draft updates for upcoming Version 4.0.0

Drafted on January 2, 2027, from the live text. Nothing below is in App Store Connect, and each
external action needs explicit authorization. Confirm the actual tag and build, and validate
[the promotion manifest](quality-promotion.md) before submitting to App Review. Fill every
`[placeholder]`, then localize the changed passages and What's New for the 12 store locales.

### Changed description passages (en-US)

Everything else stays as in the live description. The engine, in the second paragraph:

```text
Vocello is a local voice studio for your iPhone. Write a script, choose or describe a voice, and Vocello speaks it with a 1.7-billion-parameter speech model running locally on Apple Silicon in Swift and Metal 4. There is no account, no cloud service, no subscription and no usage meter.
```

The heading "Measured speed and long scripts" and its first point:

```text
Speed and long scripts

- Made for real projects, not short demos. On an iPhone 17 Pro, Vocello generates speech faster than it plays, with bounded memory across long sessions.
```

The first point under "Before you start":

```text
- Vocello requires an iPhone 15 Pro or later, or an eligible Apple Silicon or A17 Pro iPad with 8 GB+ memory (in portrait compatibility mode). On an iPhone 15 Pro, a take can take longer to generate than it lasts. Live preview then starts later and can pause between phrases in a long take; the finished take plays without pauses. Each voice mode uses its own model of about 2.2 GB, downloaded once over Wi-Fi, or over cellular data if you allow it in Settings; keep at least 5 GB free while a model installs.
```

### What's New (4.0.0)

```text
Vocello 4.0 speaks like 3.2.1, on a new local speech engine written in Swift 6 and Metal 4. Your installed models, saved voices, settings and History carry over from 3.2, with no new model download.

- Live preview that suits your iPhone: playback waits until the audio should last to the end of the take. On a slower iPhone a long take can still pause, and then it pauses between phrases.
- One player: the live preview turns into the finished take in place.
- Seeds from 3.2: on an iPhone 17 or later with iOS 26.2 or later, the same request and seed should give the same take as before. Earlier versions could speak differently on other iPhones and iPads, so a seed made there can give another take.
```

### App Review notes (4.0.0)

The limit is 4,000 UTF-8 bytes. Download sizes match the catalog of January 2, 2027.

```text
Purpose and audience (2.1/4.3): Vocello is a local voice studio for creators, narrators, podcasters, and writers needing offline voiceovers without cloud uploads, accounts, or subscriptions. Unlike cloud TTS readers, it combines Built-in Voices, natural-language Voice Design, consented Voice Cloning, long-form per-segment editing, and seed pinning in a local engine. No weights are bundled; no login is needed.

New in 4.0.0 (build [BUILD]) (2.3.1): the speech engine now runs in Swift and Metal 4 inside the app, with precompiled shaders. Live preview adapts to the speed of the device and turns into the finished take in one player. Models, purchase, permissions, and data handling are unchanged from 3.2.1.

Review on iPhone 15 Pro or later, or an eligible Apple silicon/A17 Pro iPad (8 GB+ RAM, portrait compatibility mode); unsupported devices show a localized screen. Attachment: demo video of 4.0.0 on an iPhone (takes in all three modes, recorder, History, Voice Models, export purchase + Restore, privacy, licenses).

1. Onboarding: page 3 discloses local AI speech, AudioSeal watermarking, Privacy Policy, and Terms of Use.
2. Models: Settings > Models & Files > Voice Models > Install > Download in the size alert. Sizes: Built-in 2,225,870,484 B, Design 2,225,869,991 B, Cloning 2,249,887,307 B (one per mode). Downloads use Wi-Fi (or opt-in cellular), need >=5 GB free, are excluded from iCloud Backup, verify SHA-256 before activation, and cancel/resume across launches. Once Ready, generation is offline.
3. Studio: type a short line, pick a voice, tap Generate. For Voice Design, tap Voice Brief and enter e.g. "a warm, deep narrator". iPhone 17 Pro runs faster than real time; on iPhone 15 Pro a take can need longer than its own length, so live preview may start later or pause. Saved playback is smooth.
4. Voice Cloning: first Record, Import, Save, or Generate shows a consent sheet confirming voice rights with a Terms link (revocable in Settings > Privacy & Permissions). Microphone and Speech Recognition run locally only.
5. IAP: Design & Clone Export (non-consumable) unlocks exporting Design/Cloning audio via the share sheet. Generation, listening, History, Saved Voices, and Built-in export are free. Restore Purchases, Privacy Policy, and Terms appear on the sheet.

Safeguards (1.2), external services (2.5.2/5.1.2(i)), rights (4.1/5.2). Single-user local tool: no accounts, backend, feed, sharing between users, or third-party AI APIs. Hugging Face serves immutable safetensor weights only (never executable code), run solely by the bundled engine. Scripts, descriptions, recordings, transcripts, and audio leave the device only if exported or backed up by iOS. Available in [174] territories (China Mainland excluded), identical behavior everywhere. Shipping builds compile out internal diagnostics (2.5.19). Requests to imitate celebrities are refused in all 10 languages; spoken scripts stay unfiltered as a private local editor. Every generated WAV carries an inaudible AudioSeal watermark and provenance note, disclosed in Settings > Privacy & Permissions. Settings > About shows 4.0.0 ([BUILD]) and links Help & Support (https://vocello.vercel.app/support/), Report an Issue (https://vocello.vercel.app/support/#report), and Open Source & Licenses. The developer account holder is sole author/owner of Vocello for Mac (github.com/PowerBeef/Vocello), vocello.vercel.app, and PowerBeef02 on Hugging Face. Licenses: Qwen3-TTS (Apache-2.0), Meta AudioSeal (MIT), MLX kernels (MIT).
```

### Check before using the draft

- **Speed.** The passage has no number on purpose. Add the median real-time factor once the exact
  candidate has passed the canonical iPhone UI benchmark. Say nothing about 3.2.1 being slower or
  heavier on iPhone, because both versions were never measured there with the same requests.
- **Seeds.** On an iPhone 17 Pro and an iPhone 18 Pro the engine matched the signed 3.2.1 command line of
  a Mac. That 3.2.1 chose the same kernels on the iPhone 17 family follows from
  [its device rules](claude-takeover-plan.md#one-reference-for-every-chip). The 3.2.1 iPhone app itself was
  never compared. A take with a pinned seed, made in 3.2.1 on an iPhone 17 Pro and repeated after the
  update, would settle it.
- **Live preview.** It has not run on a phone yet, and no iPhone 15 Pro has run 4.0. Listen to it there or
  on another slow iPhone before using these sentences.
- **Requirements.** Change the description and the review notes together if the minimum iPhone changes.
- **Review notes.** Confirm the territories of the app and the purchase, record a new demo with the signed
  candidate, and repeat each numbered step on it.

## App Review notes

**Archived 3.2.0 wording. Do not paste this block into a new submission.**
The December 9 [3.2.1 checkpoint](../development-progress.md) records updated review notes
(3,894 UTF-8 bytes) and the demo attachment. The older example below predates EU availability
and the Metal 4 migration. For 4.0, use the actual candidate, current availability, fresh
attachment and verified catalog sizes. The [4.0.0 draft](#app-review-notes-400) starts from the live notes.

<details>
<summary>Archived App Review example for 3.2.0</summary>

```text
Purpose and audience (2.1/4.3): Vocello is a local voice studio for creators, narrators, podcasters, and writers needing offline voiceovers without cloud uploads, accounts, or subscriptions. Unlike cloud TTS readers, it combines Built-in Voices, natural-language Voice Design, consented Voice Cloning, long-form per-segment editing, and seed pinning on local MLX. No weights are bundled; no login is needed.

Review on iPhone 15 Pro or later, or an eligible Apple silicon/A17 Pro iPad (8 GB+ RAM, portrait compatibility mode); unsupported devices show a localized screen. Physical-device demo video (RF-66: Built-in/Design/Cloning takes + playback, live Speech Recognition save, Voices/Recorder, History player, Voice Models, Design & Clone Export + Restore/legal links, Privacy/AudioSeal, About 3.2.0 (34) & Licenses) is in Attachment; locked IAP sheet is in IAP screenshot.

1. Onboarding: Page 3 discloses local AI speech, AudioSeal watermarking, Privacy Policy, and Terms of Use.
2. Models: Settings > Models & Files > Voice Models > Install > Download in the size alert. Sizes: Built-in 2,225,870,484 B, Design 2,225,869,991 B, Cloning 2,249,887,307 B (one suffices per mode). Downloads use Wi-Fi (or opt-in cellular), need >=5 GB free, are excluded from iCloud Backup (2.23), verify SHA-256 before activation, and cancel/resume across launches. Once Ready, generation is offline.
3. Studio: type a short line, pick a voice, tap Generate. For Voice Design, tap Voice Brief (or inline prompt) and enter e.g. "a warm, deep narrator". iPhone 17 Pro runs faster than real time; iPhone 15 Pro runs ~1.2x-1.6x audio length so live preview may pause while saved playback stays smooth.
4. Voice Cloning: first Record, Import, Save, or Generate shows a one-time inline consent sheet confirming voice rights with a Terms link (revocable anytime in Settings > Privacy & Permissions without deleting voices/history). Microphone and Speech Recognition run locally only.
5. IAP: Design & Clone Export (non-consumable) unlocks exporting Design/Cloning audio via the share sheet (one-tap Export Now after unlock). Generation, listening, History, Saved Voices, and Built-in export are free. Open Settings > Design & Clone Export or tap Share on a Design/Clone take; Restore Purchases, Privacy Policy, and Terms appear on the same sheet.

Safeguards, external services (2.5.2/5.1.2(i)), and rights (4.1/5.2). Single-user local tool with no accounts, backend, feed, or third-party AI APIs: Hugging Face serves immutable static safetensor weight data only (never executable code), SHA-256 verified and run solely by the bundled MLX runtime; zero scripts, descriptions, recordings, transcripts, or audio leave the device unless exported or backed up by iOS. Regional scope: 147 territories (China Mainland excluded; EU-27 pending DSA), identical behavior everywhere. Shipping builds compile out internal diagnostics, debug/harness symbols, and QVOICE_*/QWENVOICE_* env reads (2.5.19). Celebrity impersonation prompts are refused across all 10 languages; spoken scripts stay unfiltered as a private local editor. Every generated WAV carries a mandatory inaudible AudioSeal watermark (fixed non-identifying payload) and WAV LIST/INFO provenance inspectable with open-source AudioSeal tools (post-export transcoding may degrade it), disclosed in Settings > Privacy & Permissions with Privacy Policy and Terms (https://vocello.vercel.app/terms/). Settings > About links Help & Support (https://vocello.vercel.app/support/), Report an Issue (https://vocello.vercel.app/support/#report, zero upload), and Open Source & Licenses. Ownership (4.1/5.2): the Apple Developer account holder is sole author/owner of Vocello for Mac (github.com/PowerBeef/Vocello), vocello.vercel.app, and PowerBeef02 Hugging Face repos. Licenses: Qwen3-TTS (Apache-2.0), Meta AudioSeal (MIT), original artwork, generated previews. If revisions are needed, please list all findings together so every item can be resolved in one pass.
```

</details>

Check both the app and export purchase in App Store Connect before using any new wording.
See the [submission checklist](ios-appstore-submission.md#2-app-review-notes-and-attachment)
for the storage and download evidence.

## Export purchase: Design & Clone Export

The product was entered on November 10 and approved with the initial iOS release.
The December 9 readback confirmed **174 territories** for both app and purchase, including
the EU-27. China Mainland (`CHN`) remained excluded. `BKL-41` is closed.

The following 3.2.0 review text documents the Share label and one-tap Export Now behavior.
Recheck those steps against the actual candidate before reuse.

```text
Design & Clone Export is a one-time, non-consumable purchase. It unlocks exporting audio made with Voice Design and Voice Cloning through the share sheet. Generation, listening, History, Saved Voices and exporting Built-in Voice takes are free and need no purchase.

To reach it: open Settings → Design & Clone Export. It also appears when you tap Share on a Voice Design or Voice Cloning take (after unlocking, tap Export Now to open the share sheet). To make such a take, install the Voice Design model first (Settings → Models & Files → Voice Models → Install, then Download; about 2.2 GB), then in Studio choose Voice Design, describe a voice, type a line and tap Generate.

Restore Purchases is on the same sheet. No account or sign-in is needed.
```

The purchase is `APPROVED`, and a read-only validation on January 2, 2027 reported no issue.

## Choices for the maintainer

- **Subtitle:** "Local AI voice studio", chosen 2026-11-01.
- **Naming the model:** the description does not mention Qwen3-TTS. ASR-04's confirmation 12 (Qwen
  and Hugging Face names used only descriptively) is recorded since 2026-11-01, so a descriptive line
  such as "Vocello runs the open-source Qwen3-TTS models locally in Swift and Metal 4" (for 4.0.0) may be added on request.
- **Speaker names:** none appear here; ASR-04's confirmation 13 (2026-11-01) covers presenting them
  in the app.
- **The purchase line** describes the approved Design & Clone Export non-consumable.
  Verify the actual localized StoreKit display price and current availability before changing it.
- **The limitations paragraph:** kept short, in line with the release notes' known limitations.

## Not drafted here

- Screenshots come from the signed candidate. Verify the target devices, supported sizes,
  locales and media in App Store Connect for each submission. Follow
  [the submission runbook](ios-appstore-submission.md#3-screenshots--metadata).
- The copyright line (entered during the explicit 3.2.0 App Store Connect metadata update). Category
  (Productivity / Utilities) was set under RF-02 (2026-10-12 / 2026-11-04) and age rating is
  complete at `13+` (`RF-62` closed 2026-11-27 with `Shared Location = No` and `Dating and
  Relationships = No` verified via API readback).
- The other 11 store locales. They still carry the 3.2.1 text with MLX and need the changed passages
  and What's New above.
