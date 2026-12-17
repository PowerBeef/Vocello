---
status: active
owner: backend-and-platform
reviewed: 2026-12-17
summary: Long-form v4 planning, sequential and batched Metal 4 execution, per-segment QC, assembly, History acceptance, resume and replacement.
sourceOfTruth:
  - scripts/lib/ui_lane_data.py
  - Tests/VocelloMacUITests/VocelloMacSmokeUITests.swift
  - Sources/QwenVoiceCore/LongFormPlanning.swift
  - Sources/QwenVoiceCore/LongFormAssembly.swift
  - scripts/qc/long_form_spans.py
  - Sources/iOS/Studio/IOSLongFormProject.swift
  - Sources/Views/Studio/MacBatchGenerationSheet.swift
  - Sources/Services/MacLineBatchRunner.swift
  - Sources/QwenVoiceCore/MLXTTSEngine.swift
  - Sources/QwenVoiceCore/NativeInferenceBackend.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/SharedSupport/Database/LongFormHistoryAcceptance.swift
  - config/runtime-refactor-contract.json
---
# Long-form generation

The long-form **v4 manifest** predates product version 4.0. The 4.0 candidate keeps the
planner and History acceptance contract while allowing parallel generation on eligible Macs.
Public 3.2.1 uses the earlier sequential runner. Historical validation below applies to the
recorded revision, device and execution path.

## Planning and execution on main

`LongTextGenerationRouter` routes a script into a long-form project when its single-take length
passes 900 (`SingleTakeScriptBudget`, untrimmed): each Han, kana or Hangul character counts three,
every other character one, so English keeps its 900-character take and Chinese or Japanese stops
near 300 characters, inside the 2,048-token cap (U01). The iOS Studio, the Mac line batch's per-line
check and `vocello generate` use the same predicate:

1. **Planning.** `SpokenTextPlanner` + `LongFormPlanner` produce a schema-v4 plan: normalization
   with typed transformation risks, protected spans (decimals, versions, URLs, abbreviations),
   CJK-aware boundary precedence, a delivery-validated 300-unit runtime token ceiling per segment,
   unspeakable-paragraph folding (`RF-69`, `C-04`, `3ee599b4`, folding punctuation-only paragraphs
   so they never emit empty takes), and per-segment stable IDs with deterministic sub-seeds derived
   from the base seed. Under `RF-60`/`RF-69` (`bb006502`, `b1a560e2`), Korean long-form projects
   surface an upfront caution in both apps' UIs and emit `long_form_korean` in the CLI for both
   Auto-detected and explicit `--language korean` requests.
   Long Korean readings can also continue speaking while losing words.
   Check each segment against the script, including its middle and end.
   Fast QC measures the signal and cannot verify the words. In Studio,
   if one saved segment diverges, use **Regenerate** on that row on Mac
   or tap **Regenerate segment** and select the segment on iPhone.
   Stay in the session and check the retake and its transitions.
   Resume reuses completed segments. See the
   [sentence check](qc.md#locate-a-missing-sentence) and
   [paired Mac diagnostic](qc.md#does-a-missing-sentence-follow-the-recording).
2. **Execution.** [`IOSLongFormProjectRunner`](../../Sources/iOS/Studio/IOSLongFormProject.swift)
   is shared by both apps. iOS and floor-tier Macs execute one streaming take per segment.
   On a mid- or high-memory Mac, `preferredParallelBatchSize` allows a group of two to four
   consecutive unsaved segments. The runner stops collecting at a saved segment or the width
   limit. A lone segment follows the single-take path. The first segment can stream live
   narration when preview is enabled. Each segment has its own seed, generation ID, output
   and telemetry. [The bridge](../ARCHITECTURE.md#44-synthesis-pipeline) preserves unmarked
   silence metrics, applies the watermark and judges the staged file before publication.
   The runner checks cancellation and segment QC before saving. Every failed slot keeps
   its own reason. An outbox-only save stops publication but keeps the segment. A local
   preview refusal does not discard other valid takes. Fatal runtime errors stop the group.
   Resume verifies each saved WAV against its publication SHA-256 before reusing it. The
   join checks all original digests before and after reading the sources. Changed files and
   older takes with no original digest cannot supply the joined output. The file stays on
   disk and the user can resume to regenerate the missing take.
3. **Bounded assembly.** `BoundedLongFormAssembler` joins the persisted PCM16 segment WAVs in fixed
   blocks (bounded gain, edge trim/fade over verified non-speech, declared pauses, atomic publish)
   and the joined output passes its own duration-aware Fast QC with the plan's pause budget.
   Since assembly v3 (RF-44, 2026-11-11) every segment lands on the watermark's 320-sample frame:
   it keeps up to one frame (13 ms) more of its own leading non-speech, so its samples sit a whole
   number of frames from where they were marked. Before v3 the reference detector read a joined
   file at 0.67 to 0.93 with a wrong payload; after it, at 0.99 with the payload exact. A segment
   with less leading non-speech than that keeps its trim and the pause in front of it grows by
   under one frame of silence. Pauses are otherwise unchanged.

   **Continuity advisory.** Assembly algorithm v4 measures the largest adjacent PCM16
   step across each direct join and both edges of inserted silence, including grid padding.
   It uses the samples after gain and fades. A step above 4,096 units records a warning.
   A single segment has no join. The warning does not block publication or establish
   audibility. The audio, frame map and manifest schema are unchanged. Assembly v3
   measured only the exit from silence. Keep that version on old evidence.
   `long_form_spans.verify_join` accepts v3 and v4 and recomputes the v4 maximum and
   advisory from the joined WAV.
4. **Manifest v4.** `LongFormManifestV4` records plan + execution + assembly + replacement
   evidence and validates fail-closed. Schema-v3 documents remain readable only as a limited
   legacy summary; missing plan identity is never fabricated.
5. **History.** Migration v5 adds project columns keyed by the project's identity: the plan
   digest qualified by one project start (`<digest>.<start>`; resume and regeneration keep it, a
   new Generate mints another), since a pinned seed plans the same digest for any voice or model;
   projects accepted earlier carry the bare digest. Completed initial
   segments are individually saved before continuing, so failed assembly does not orphan them.
   Only successful segment QC, joined QC and journaled acceptance publish the current joined row.
   History groups projects with an expandable per-segment map
   (`history_longFormSegmentsToggle_<digest8>`). New joined audio uses a UUID-qualified
   `long_form_joined_<digest8>_<uuid>.wav`; the project's manifest is
   `long_form_manifest_<digest8>_<start>.json` and is atomically replaced. Superseded audio retains
   History ownership and remains deletable; cleanup never deletes accepted/referenced audio.
6. **Resume and replacement.** In-session resume reuses saved takes (long-form retry never
   degrades to line-separated), and single-segment regeneration appends fail-closed
   accepted-replacement history (revision ≥ 2, strictly increasing, with recorded seeds).
   Sampling is seed-deterministic, so resume retakes a segment whose take failed (QC, generation
   limit) on a fresh seed derived from the failed one, recorded on its History row and in the
   manifest's execution evidence; a stopped segment keeps its seed. A project that stopped with
   every segment saved (joined QC or History refused it) can regenerate a segment, since a resume
   would rebuild the same join. The accepted project lists exactly its takes: a segment row it no
   longer holds (a replaced take) is superseded like an older joined row. A pinned Studio seed is
   the plan's base seed, as the CLI's `--seed`; Auto resolves one language over the whole script,
   so a short segment such as a heading is never detected on its own. Once History acceptance
   starts, a Stop is refused, as for a single take. This is session-scoped generation
   continuation, not restart-after-relaunch support.

The separate [`MacLineBatchRunner`](../../Sources/Services/MacLineBatchRunner.swift)
uses the same width preference for consecutive lines and keeps independent line outcomes.
It uses the single-take executor for a lone line. The CLI `batch` command loops through
requests and has its own per-item accounting. Mac sheet lines share one seed (the pinned one, if any) and one
language resolved over all lines under Auto; a repeated line derives its own seed from the batch
seed, a retry keeps each remaining line's seed, and a failed line's retry derives a fresh one.
The sustained performance gate (`TTSEngineStore.hasSustainedPerformanceActivity`) holds across the
whole run — segments, QC, and assembly — so the UI performance posture matches a single take.

Evidence stays privacy-safe: manifests and assembly evidence carry digests, versions, ranges,
counts, frame maps, and typed risks — never original text, spoken text, transcripts, paths, or
audio bytes. The separate app-local transaction journal is private recovery data and can contain
History text and paths. Its bounded Export Recovery Files action is user-directed, not telemetry
or publication, and does not delete or automatically repair a corrupt journal. Reconcile resolves
every journal it can and keeps the rest for Retry. When Retry cannot resolve one because of its own
data (damaged, written by a newer build, or no longer matching the manifest, files and rows it
names), History's confirmed Discard sets it aside: it is renamed with the `unreadable` extension and
kept on the device, and nothing it names is touched. History writes then resume, and the project
rows a pending journal withheld show again. A device failure (full storage, a missing permission, a
History database fault) sets nothing aside; Discard reports it and the notice stays for Retry. A
journal from a newer build is set aside like a damaged one, so that build cannot resume it later;
revisit with the first journal version change (F-16).

## QC calibration

The acceptance arc calibrated the joined-output gates: the app-side audio gate consumes the plan's
expected pause count (a zero budget rejects healthy narration), and dropout thresholds are
duration-aware. Current thresholds and rejected-audio retention are owned by the engine's
audio-QC implementation (`makeAudioQCReport`; a threshold changes only on labelled evidence,
[`qc.md`](qc.md)), not historical numbers in this guide. Diagnostic rejected audio stays untracked and is not an accepted History clip.

## Measured performance

First instrumented project (2026-07-23, then-canonical Mac mini M2 8 GB, smoke lane): a 2,280-character
script planned three ~50–60 s segments, streamed them sequentially, and joined 161.5 s of audio in
92.0 s wall — project rtf 0.57 (wall ÷ audio, the standard since 2026-09-12; the figure originally
recorded as 1.76 was the inverted audio ÷ wall ratio now reported as `decodeSpeedupX`), inside the
then-canonical gated single-take band of that legacy figure.

The current Mac smoke lane saves the first successful v4 manifest as
`long-form-profile/timed-manifest.json` before regenerating the first segment. The report in
`long-form-project-summary.txt` divides the elapsed time from Generate All until the initial
success appears by the duration of that first joined WAV. It checks revision 2 separately.
An older report that used the revised duration cannot establish the original project's RTF.
These are local measurements. Publishing project records requires a benchmark schema review.

Scaled memory evidence (2026-07-25, same hardware, smoke run
`macos-xcui-smoke-20260725-062451-8f15c1fd` with `--long-form-segments 10`): a ~9,900-character
script planned twelve segments, streamed and joined 627.5 s of audio in 348.7 s wall (project rtf
0.56, wall ÷ audio; 1.80 was the inverted audio ÷ wall figure now reported as `decodeSpeedupX`).
Engine end-of-segment physical footprint oscillated within a flat 2,300–2,510 MB band with
per-segment peaks steady near 3,040 MB and a first→last delta of −1.13% — steady-state memory does
not scale with total audio duration at this size. The scaled journey is available to any
focused run via `scripts/ui_test.sh macos smoke --scenario long-form --long-form-segments N`.
The scale input ranges from 2 to 12. Read the actual count from the planner. The
[Mac testing guide](macos-testing.md#long-form-evidence) explains how the lane matches
each original segment to its engine memory measurements.

## iOS path (since 2026-07-24)

iOS runs the same design in-process — `IOSGenerationTextLimitPolicy` routes scripts above the
900-character single-take limit into `IOSLongFormCoordinator`/`IOSLongFormProjectRunner`
(`Sources/iOS/Studio/IOSLongFormProject.swift`): the shared planner, per-segment sub-seeds, one
ordinary streaming take per segment with live narration (auto-play-gated), per-segment and
joined-output QC through the shared `AudioQualityGate` adapter (`Sources/SharedSupport/Services/AudioQualityGate.swift`), bounded assembly, manifest v4, the
same per-project filenames, and one joined History row (iOS `Generation`/`DatabaseService` gained
the v5 columns and joined-row replacement). History groups projects behind a per-segment
disclosure (`history_longFormSegmentsToggle_<digest8>`), flattens during search, and keeps orphan
segments visible. In-session resume reuses saved takes (`longform_resumeChip`); the
sustained-performance refcount holds the fixed-refresh glass gate across the whole run. The
editor ceiling is 30,000 characters with the planner's 100-segment cap authoritative.
Differences from macOS: single-segment regeneration is in-session (device-accepted 2026-08-01,
smoke run `ios-xcui-smoke-20260801-142416-79615150`: the `iosLongForm_segmentsChip` setup-row
chip opens a confirmation dialog, regenerates one segment through the shared replacement
lineage, and reassembles the joined output), and line-separated batch remains intentionally absent — long-form **is** the
device-validated sequential-streaming design the iOS batch-removal invariant demanded.

Between segments, never inside a take, the run waits while the system reports a serious or
critical thermal state (`LongFormHeatPause`, RF-48, 2026-11-11): the helper line says why
("Paused to cool down. Segment 2 of 3 starts on its own."), VoiceOver is told once, Stop works
throughout, and after three minutes the next segment starts anyway. The first take of a run,
including the first after Resume, is never held. The Mac app pauses the same way; the CLI does
not. Not yet exercised on a hot iPhone.

Device acceptance passed 2026-07-24 on the paired iPhone 17 Pro (smoke run
`ios-xcui-smoke-20260724-183626-f9961535`): a >2,000-character script planned three segments,
streamed them sequentially (55.0 s + 45.4 s + 26.6 s), joined 127.2 s of audio through the
per-segment and joined QC gates, and grouped as a History project with a working per-segment
disclosure. Full iOS smoke runs the long-form journey; `--scenario long-form` runs it alone.

The 4.0 development smoke run `ios-xcui-smoke-20261212-030459-af929a7e` on `a285c887`
also passed `testZLongFormProjectJourney` on the physical iPhone. The
[checkpoint](../development-progress.md) records three segments and 2 minutes 17 seconds of
joined audio. This does not exercise the thermal hold or establish signed-candidate coverage.

Single-take speech already uses the shared entry point for spoken-text normalization.

## Remaining work

- **Segment-count scaling evidence at audiobook scale** — the 12-segment run above proves flat
  steady-state memory through ~10 minutes of joined audio; a ~100-segment (multi-hour) proof
  remains open, and the scaled smoke journey currently caps at 12 segments per run.
- **Candidate acceptance.** Use [current promotion requirements](quality-promotion.md) and
  the [signed iPhone checklist](ios-device-testing.md#already-installed-distribution-candidate).
  Verify interruption, recovery export and deletion of retained outputs on the source under
  review. Keep earlier results such as the RF-15 long-form row on build 24
  (`ios-xcui-candidate-smoke-20261024-200402-db93f093`) and the Mac recovery Discard journey
  (`macos-xcui-smoke-20261024-205357-0952e758`) with their own versions.
