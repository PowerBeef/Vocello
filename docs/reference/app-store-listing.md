---
status: active
owner: release-qa
reviewed: 2026-12-10
summary: Live App Store listing record for Vocello for iPhone 3.2.1 (READY_FOR_DISTRIBUTION across 174 territories including EU-27, 12 locales) plus the unpublished 4.0.0 Metal 4 draft notes ahead of v4.0.0-ios.1 submission. Any update to App Store Connect requires an explicit maintainer request.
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
Vocello 4.0.0 (`v4.0.0-ios.1`, build `37+`) is unpublished and still in qualification (`R400-09`); its draft updates live below under [Draft updates for upcoming Version 4.0.0](#draft-updates-for-upcoming-version-400-unpublished) and must NOT be uploaded to App Store Connect until exact-tag UI qualification completes and the maintainer explicitly requests submission.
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

- Made for real projects, not short demos. On iPhone 17 Pro, warm generation runs at a 0.59 median real-time factor across all three modes (below 1.0 is faster than listening speed), with bounded memory across long sessions.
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

```text
Vocello 3.2.1 improves reliability, Voice Cloning prompt reuse, accessibility hit targets across all ten interface languages, and offline export behavior. Your installed 3.2 models stay ready with no new download.
```

## Draft updates for upcoming Version 4.0.0 (unpublished, pending `v4.0.0-ios.1` qualification)

Before submitting `v4.0.0-ios.1` to App Store Connect (requires explicit maintainer request after exact-tag UI benchmark and qualification pass):

- **Description updates (Guideline 2.3.1(a)):**
  - Replace `"running locally on Apple Silicon in Swift and MLX"` with `"running locally on Apple Silicon in Swift and Metal 4"`.
  - Replace the measured iPhone 17 Pro median real-time factor (`0.59` from 3.2) with the exact-tag `v4.0.0-ios.1` `ios-xcui-benchmark` median RTF once recorded, and note the dramatically lower active memory footprint (`~227-443 MB` in pre-tag `R400-09` qualification) with zero model re-download for existing `3.2.x` users.
- **What's New draft (4.0.0, en-US, to localize across all 12 App Store locales before submission):**

```text
Vocello 4.0 moves to a brand-new native Swift and Metal 4 speech engine built specifically for Apple Silicon. Cold model loads and post-take AudioSeal marking are faster, active app memory drops substantially across Built-in Voice, Voice Design and Voice Cloning, and your installed 3.2 models stay ready with no re-download. Note: Vocello 4.0 uses a new deterministic Metal 4 sampler, so seeds pinned in 3.2 or earlier will not reproduce the same takes in 4.0; seeds pinned in 4.0 reproduce reliably in 4.0.
```

- **App Review notes updates (4.0.0):**
  - Replace MLX references with `"the bundled native Swift 6 and Metal 4 runtime (`VocelloMetal4Core` with ahead-of-time compiled `default.metallib`, zero `.metal` sources, zero `_dlopen`)"`.
  - Update territory scope to `174 territories (all 27 EU member states live; China Mainland excluded)` and attach the fresh `4.0.0` `RF-66` demo video and exact `4.0.0` build number.

## App Review notes (live 3.2.1 / 3.2.0 baseline, <= 4000 UTF-8 bytes)

For App Review Information → Notes (limit: **4,000 UTF-8 bytes**). No demo account is needed. The
download requirement is spelled out so the app is not judged non-functional under Guideline 2.1.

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

Before pasting, confirm EU-27 is enabled on both app and export IAP (174 territories) once EU DSA
verification finishes, optionally append an unlisted backup URL beside Attachment if desired
(keeping the total `<= 4,000` UTF-8 bytes), recheck the three byte counts against the candidate's
catalog, and close ASR-09's fresh North America download proof (see
[`ios-appstore-submission.md`](ios-appstore-submission.md) §2 for the storage and region reasoning).

## Export purchase: Design & Clone Export

Entered in App Store Connect on 2026-11-10 at the maintainer's request and read back:

- **Availability:** currently **147 territories** on both app and export purchase (`CN` and EU-27
  excluded, `KR` enabled). Before submitting `3.2.0`, once EU DSA Trader verification completes
  (`BKL-41`), enable the 27 EU territories on **both** the app and this export purchase (`174`
  territories, using Apple's automatic EUR/regional pricing schedules).
- **Review note (4000):** updated for 3.2.0 Share label and one-tap Export Now.

```text
Design & Clone Export is a one-time, non-consumable purchase. It unlocks exporting audio made with Voice Design and Voice Cloning through the share sheet. Generation, listening, History, Saved Voices and exporting Built-in Voice takes are free and need no purchase.

To reach it: open Settings → Design & Clone Export. It also appears when you tap Share on a Voice Design or Voice Cloning take (after unlocking, tap Export Now to open the share sheet). To make such a take, install the Voice Design model first (Settings → Models & Files → Voice Models → Install, then Download; about 2.2 GB), then in Studio choose Voice Design, describe a voice, type a line and tap Generate.

Restore Purchases is on the same sheet. No account or sign-in is needed.
```

The purchase still reads `MISSING_METADATA`: its review screenshot comes from the signed candidate
on the phone (RF-12), and one account step is RF-02's.

## Choices for the maintainer

- **Subtitle:** "Local AI voice studio", chosen 2026-11-01.
- **Naming the model:** the description does not mention Qwen3-TTS. ASR-04's confirmation 12 (Qwen
  and Hugging Face names used only descriptively) is recorded since 2026-11-01, so a descriptive line
  such as "Vocello runs the open-source Qwen3-TTS models locally in Swift and Metal 4" (for 4.0.0) may be added on request.
- **Speaker names:** none appear here; ASR-04's confirmation 13 (2026-11-01) covers presenting them
  in the app.
- **The purchase line:** it describes Design & Clone Export as offered; `RF-02`'s Paid Apps
  agreement became Active on 2026-11-27, and the product ships once attached to the 3.2.0 version
  submission with its review screenshot (`RF-12`).
- **The limitations paragraph:** kept short, in line with the release notes' known limitations.

## Not drafted here

- Screenshots: ASR-05 takes them from the signed candidate on the iPhone 17 Pro, as one 6.3-inch set
  (1206×2622), the iPhone size Apple's specifications require. Apple's page also still calls the
  6.5-inch size required when no 6.9-inch set is present, so the media manager settles it at upload.
  [`ios-appstore-submission.md`](ios-appstore-submission.md) §3 owns the rule.
- The copyright line (entered during the explicit 3.2.0 App Store Connect metadata update). Category
  (Productivity / Utilities) was set under RF-02 (2026-10-12 / 2026-11-04) and age rating is
  complete at `13+` (`RF-62` closed 2026-11-27 with `Shared Location = No` and `Dating and
  Relationships = No` verified via API readback).
- Other localizations. The listing is en-US only so far; the export purchase already has en-US,
  fr-CA and fr-FR names and descriptions.
