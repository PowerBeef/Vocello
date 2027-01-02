---
status: active
owner: release-qa
reviewed: 2026-12-18
summary: Optional local voice and speech experiments for the Mac, with known changes, synthetic generation and cache replay.
sourceOfTruth:
  - config/quality-screens.json
  - Tests/VocelloCoreTests/LongFormRejoinTests.swift
  - Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift
  - Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift
  - Sources/QwenVoiceCore/GenerationOutputAdapter.swift
  - scripts/lib/audio_qc.py
  - scripts/qc/features.py
  - scripts/quality_screen.py
  - scripts/qc/korean_content.py
  - scripts/qc/korean_rejoin.py
  - scripts/qc/korean_voice.py
  - scripts/qc/long_form_spans.py
  - scripts/qc.py
  - scripts/qc/speech_cache.py
  - scripts/qc/review_reserve.py
  - scripts/qc/voice_measure.py
  - scripts/qc/speaker_normalization.py
  - scripts/qc/speaker_verifier.py
  - scripts/qc/verifier_public.py
  - scripts/qc/rival_sets.py
  - scripts/qc/verifier_voices.py
  - scripts/qc/wespeaker_cache.py
  - scripts/qc/wespeaker_inference.py
  - scripts/qc/voice_render.py
  - scripts/qc/voice_compare.py
  - scripts/qc/clone_support.py
  - scripts/qc/clone_positions.py
  - scripts/qc/extra_intervals.py
  - scripts/qc/korean_omissions.py
  - scripts/qc/korean_endings.py
  - scripts/qc/korean_projects.py
  - scripts/qc/korean_recurrence.py
  - scripts/qc/korean_locations.py
  - scripts/qc/korean_challenge.py
  - scripts/qc/korean_subsets.py
  - scripts/qc/omission_controls.py
  - scripts/qc/passage_loss.py
  - scripts/qc/passage_placement.py
  - scripts/qc/phone_reference_controls.py
  - scripts/qc/word_prominence.py
  - scripts/qc/prosodic_inputs.py
  - scripts/qc/prosodic_controls.py
  - scripts/qc/prosodic_abx.py
  - scripts/qc/prosodic_frames.py
  - scripts/qc/prosodic_timing.py
  - scripts/qc/prosodic_matches.py
  - scripts/qc/prosodic_queries.py
  - scripts/qc/word_panel_plan.py
  - scripts/qc/word_panel.py
  - scripts/qc/word_panel_readings.py
  - scripts/qc/word_panel_kana.py
  - scripts/qc/japanese_panel.py
  - scripts/qc/japanese_comparison.py
  - scripts/qc/japanese_observations.py
  - scripts/qc/japanese_reading.py
  - scripts/qc/design_reading.py
  - scripts/qc/japanese_tempo.py
  - scripts/qc/bridge_japanese.py
  - scripts/check_delivery_instructions.py
  - Sources/QwenVoiceCore/SpokenTextPlanning.swift
  - scripts/qc/long_phones.py
  - scripts/qc/speech_trace.py
  - scripts/qwen3_codec.py
  - scripts/qc/fleurs.py
  - scripts/qc/delivery.py
  - scripts/qc/speech_controls.py
  - scripts/qc/wave_controls.py
  - scripts/qc/waveform_events.py
  - scripts/qc/impulses.py
  - scripts/qc/impulse_controls.py
  - scripts/qc/impulse_challenge.py
  - scripts/qc/brief_defects.py
  - scripts/qc/brief_controls.py
  - scripts/qc/pulse_review.py
  - scripts/qc/pulse_controls.py
  - scripts/qc/matched_defects.py
  - scripts/qc/matched_controls.py
  - scripts/qc/mandarin_controls.py
  - scripts/qc/mandarin_phase.py
  - scripts/qc/linguistics.py
  - scripts/qc/tone_boundaries.py
  - scripts/qc/speaker_controls.py
  - scripts/qc/speaker_gallery.py
  - scripts/qc/speaker_changes.py
  - scripts/qc/speaker_intervals.py
  - scripts/qc/acted_controls.py
  - scripts/qc/cue_controls.py
  - scripts/qc/voice_plan.py
  - scripts/qc/voice_rotation.py
  - scripts/qc/voice_pairs.py
  - scripts/qc/voice_rivals.py
  - scripts/qc/register_panel.py
  - scripts/qc/combined_design.py
  - scripts/qc/voice_matrix.py
  - scripts/qc/crossed_clone.py
  - scripts/qc/fresh_text.py
  - scripts/qc/french_reading.py
  - scripts/qc/french_layout.py
  - scripts/qc/french_checks.py
  - scripts/qc/reading_screen.py
  - scripts/qc/clone_repeats.py
  - scripts/qc/clone_language.py
  - scripts/qc/language_probe.py
  - scripts/qc/recurrence.py
  - scripts/qc/repeat_controls.py
  - scripts/qc/repeated_reading.py
  - scripts/qc/reading_paths.py
  - scripts/qc/japanese_moras.py
  - scripts/qc/japanese_nuclei.py
  - scripts/qc/japanese_check.py
  - scripts/qc/hint_controls.py
  - scripts/qc/wording_controls.py
  - scripts/qc/word_locations.py
  - scripts/qc/word_evidence.py
  - scripts/qc/sound_choices.py
  - scripts/qc/sound_likelihood.py
  - scripts/qc/regional_controls.py
  - scripts/qc/regional_panel.py
  - scripts/qc/regional_likelihood.py
  - scripts/qc/regional_reference.py
  - scripts/qc/instruments.py
---
# Voice and speech controls on the Mac

Use these experiments to answer one measurement question at a time.
The installed app and [offline QC gates](qc.md) do not depend on them.
For everyday work, start with the [short checks](qc.md#choose-the-smallest-audio-check).

## Choose one comparison

| Question | Start with |
| --- | --- |
| Is a known fault still present? | [Short rotation](#run-a-short-rotation) for all ten languages, or [compare completed studies](#compare-two-completed-mac-voice-studies) without generating more audio |
| Is a warning missing its input? | [Inspect coverage](qc.md#explain-missing-measurements), then [Korean projects](#check-recognizer-windows-on-a-korean-project) for long tracks |
| Does the detector follow a known change? | [Pitch](#check-the-pitch-instruments), [timing and delivery](#check-local-timing-and-labeled-speech) or [signal artifacts](#distinguish-signal-warnings-from-known-waveform-changes) |
| Were words lost or repeated? | [Wording](#check-known-changes-in-the-intended-words), [repetition](#separate-repeated-words-from-repeated-audio), [passage order](#compare-complete-passage-orders) or [extra speech](#locate-a-possible-addition) |
| Did a Korean passage disappear? | Compare [individual](#compare-each-korean-sentence-on-the-phone-tracks) and [consecutive](#allow-several-korean-sentences-to-be-missing) omissions. Check [known losses](#check-passage-omissions-against-known-changes) and [assembled audio](#check-omissions-on-assembled-audio). |
| Is a passage supported somewhere else? | [Search the whole recording](#look-for-a-passage-anywhere-in-the-recording). Check [intact readings](#check-how-often-an-intact-passage-fails-the-phone-rule) first. |
| Does stress or pitch accent follow the text? | [Marked readings](#check-pitch-accent-and-stress-with-marked-natural-speech), [other speakers](#match-a-marked-word-across-speakers) and [estimated word times](#find-a-marked-word-using-another-speakers-timing) |
| Could a recognizer be masking the contrast? | Compare [marked text on the CLI](#compare-marked-words-across-the-three-generation-modes) and [recordings of the same sentences](#check-the-recognizers-on-the-same-natural-sentences). |
| What else supports a pronunciation finding? | [Japanese and Russian](#characterize-japanese-and-russian-controls), [Japanese pitch](#look-for-pitch-falls-inside-japanese-words), [word prominence](#check-prominence-inside-words), [tone and expression](#compare-narrow-pronunciation-and-delivery-cues), [individual sounds](#check-one-sound-at-a-time) or [regional readings](#check-sensitivity-to-different-pronunciation-conventions) |
| Did a voice drift or get confused with a rival? | [Public speaker controls](#check-speaker-identification-and-rejection), [normalization](#test-same-language-speaker-normalization), [a second verifier](#compare-a-second-local-verifier) and [synthetic references](#check-the-specific-reference-and-competing-voices) |
| Do prompts and references have the intended effect? | [Three voice modes](#compare-the-three-shipping-voice-paths-in-development), [combined instructions](#test-pitch-and-speed-in-the-same-design-brief) and [cross-language Clone](#compare-clone-routes-on-fresh-target-passages) |
| Could the recognizers be choosing the wrong language on Clone? | [Repeat the source](#change-the-recording-of-the-same-korean-script) and [vary only the recognition language](#isolate-language-identification-in-the-recognizers) |

## Decide what the measurements support

Use the same language, text, speaker or reference, seed and decoding
settings before changing one variable. Keep every attempted request,
including refusals. Count distinct recordings, scripts and sources.
Several different requests can produce identical PCM. A failed reference
can remove a whole group of dependent Clone requests.

| Property | Useful check | What remains unresolved |
| --- | --- | --- |
| Words and pronunciation | Two recognizers, competing phone paths, local alternatives and reordering controls | Spelling variants, acceptable pronunciations, unfamiliar names and recognizer errors |
| Pitch and lexical tone | Agreeing pitch tracks, independent periodicity, subharmonic flags and local contour direction | A higher speaking register does not imply the right lexical tone. Mark missing or uncertain nuclei. |
| Pacing and articulation | Within-script duration, pauses, local vowel density and sound positions | A shorter clip can omit material. Check the words as well as faster delivery. |
| Accent and stress | Speaker-matched marked contrasts, alternative dictionary paths and regional sound cues | Individual features cannot certify a natural accent. Distinguish the speaker’s own variety from a requested change. |
| Built-in voice | Compare all nine choices, an unrelated script, a neutral control and one instructed change | A forced choice can select a voice even if every match is poor. |
| Voice Design | Change one attribute, reverse it, then vary the order and test a second script. Check [saving and reuse](macos-testing.md#explicit-xcuitest-lanes) separately. | A description does not specify one person. Compare each requested effect with variation from wording and reordering. |
| Clone | Use the same source and seed for both routes. Check source-specific similarity, drift and interference with the words. | Agreement on identity cannot compensate for missing speech. The synthetic panel does not measure cloning of personal voices. |

For proposed weight changes, see [Qwen3 preparation](qwen3-tts-guide.md#reconstruct-the-unchanged-parent-before-testing-any-update).
A gain in one language, voice or mode cannot offset harm in another.
Preserve undecided cases. Do not turn an automated review into a human
rating, average all measures into one score or adjust a threshold on
the same recordings used to report a result.

## Before running a command

- Use a clean local checkpoint. Follow the [quiet Mac procedure](../../CLAUDE.md#lanes-that-need-a-window).
  The examples assume the worker and host checks have already passed.
- For **replay**, substitute the original session name for `NEW`, `CHECK`
  or another placeholder. Run only the report or replay command. For a
  **new collection**, use a fresh name and keep that name through every
  stage. Never rerun the creation command on an existing session. Replay
  verifies earlier results and cannot evaluate a changed candidate.
- Keep separate studies in separate sessions. Record a reason for any
  new collection and preserve the first attempt, including refusals.
  Never send private material outside the Mac or use the evaluation
  recordings as training data. Keep [reserved passages](qc.md#reserve-new-text-before-scoring)
  out of development draws. Check [local evaluators](qc.md#models-and-runtimes)
  before starting work. Installing a runtime or model needs authorization.
- These are development measurements. A matching direction can occur for
  the wrong reason. Check the number of attempted, delivered, usable and
  unavailable comparisons. Treat recognizer agreement, voice similarity
  and acoustic proxies separately. They cannot establish naturalness,
  native accent or human preference. Keep human evidence unassessed.
- See the [current checkpoint](../development-progress.md#resume-now) for
  results and limits. For a proposed sample change, use the
  [paired procedure](qc.md#paired-screens-for-a-change-that-alters-samples).

## Stored audio and public controls

### Check recognizer windows on a Korean project

For a retained `korean-projects` run, use the following commands from a clean
checkpoint after checking worker ownership. The first requires both phone
models and their locked environments. Omit `--fill-missing` for cache replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session NEW
```

The diagnostic checks delivered Korean Built-in projects with an EOS stop,
retained transcription and reading, unchanged source ranges and verified
assembly. It copies the original PCM into overlapping windows. The two
recognizers also see each join in isolation and any complete take up to
120 seconds. An oversized section with context stops the study. Each
20 ms frame belongs to one section, with a single CTC decode across the
planned silences. Differences between raw phone strings and changes to
frame timing are separate. Check float16 round-trip disagreements because
the archives hold lower precision than the original model decisions.
The whole controls compare the recognizers' original float32 phone
strings against the section emissions owned by start time. This avoids
reading a full matrix above the separate two-million-cell archive limit.
The comparison rebinds those observed archive bytes on replay.

Keep original errors and the whole-file gate. Overlap, whole controls and
the joint transcript and terminal checks can locate problems. They cannot
qualify pronunciation, a join or a delivered file. A zero command exit
only means the diagnostic ran.

Check content even if the recording stays loud. Reuse the completed phone session
for the three commands below. The first looks for aligned dual-ASR mismatches in
every sentence of the assembled project. The second transcribes the exact
section samples once. The last replays both measurements. Count alerts appearing
only in isolation too. This study has no record of attempted but refused projects.
For each alerted sentence the paired result also intersects the same expected
positions across both recognizers and both contexts. A forced deletion or
substitution must survive every tied optimal alignment in all four readings.
The minimum deletion count can be higher because the exact position can be
ambiguous. Both contexts use the same audio and models. These counts cannot
identify what a listener heard.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences scan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences report
```

#### Compare each Korean sentence on the phone tracks

Use the completed section report above. The first command fills local
pronunciation and phone entries for the isolated sections. Keep this
new ID separate. Omit `--score-omissions` to replay without model calls.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences report --omission-session NEW --score-omissions
```

Start with one dictionary reading per sentence. Check whether joining
them preserves the original whole-project reading. On both phone tracks,
realign each complete section with and without the sentence. Repeat
with a sentence from another project as a replacement and then an
insertion before the target. Exclude readings in the current project.
Choose the closest phone count, breaking ties by stable hash. No word
recognizer decision enters the distance calculation.

Compare the contextual window with the exact isolated section. Report
how often both models in both contexts prefer the omission, including
the subset saving at least one edit per ten intended phones. Group the
answers by the earlier sentence alerts only after scoring. Where the
same passage has a different unflagged recording, compare the change
in distance for that position across recordings. These comparisons share
scripts, audio and two recognizers. A lower edit distance alone cannot
prove a sentence was absent. Keep the original whole-file errors.

#### Allow several Korean sentences to be missing

Replay the verified sentence and single-omission studies above. Add a
new subset comparison. Omit `--record-subsets` for later verification.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences report --omission-session PRIOR --subset-session NEW --record-subsets
```

Realign each complete section, allowing any subset of its sentences to
be missing. For every position, compare the best cost requiring that
sentence with the best cost omitting it. Other positions remain free
under both alternatives. Deleting a whole sentence costs 0%, 10%, 25%,
50%, 75% or 90% of its phone count. Ordinary edits still cost one
each. Keep all six settings, strict preferences and ties. No setting
has a calibrated operating point.

Separately insert one sentence from another project before the intended
sentence in the scoring script. The audio stays unchanged. Test whether
the procedure drops this added sentence. Report the earlier alerts,
the other sentences and any individual omission signals in affected
sections. Zero units missed by both word recognizers does not guarantee
that either got every word right. These controls cannot qualify a
project, change an alert or authorize trimming the recording.

#### Check new Korean projects across seeds

Use `diagnostics.korean-passages` for a separate Mac study. Check
the host and the workers first. Use the optimized CLI built on the
same clean commit for `plan` and `render`. The local CC0 sentence
cache, the installed language models and a completed FLEURS phone
comparison are required. Choose a fresh short session name so that
the derived names fit. Each command runs in the foreground.

```sh
vocello_korean_projects() {
  QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls ko-projects --session NEW "$@"
}
vocello_korean_projects --step plan
vocello_korean_projects --step render
vocello_korean_projects --step score
vocello_korean_projects --step report
vocello_korean_projects --step locate --phone-reference FLEURS
vocello_korean_projects --step compare --phone-reference FLEURS
```

Use only `report` for the original requests and scoring receipts.
Use `compare` for a full replay after `locate`. A completed render
includes a binding check. If interrupted between the completed arm
and that check, `--step bind` verifies every rendered file, segment
and terminal record before saving a missing binding. It cannot
repair an incomplete arm, replace an existing binding or generate audio.
Preserve refusals and any missing terminal evidence.

The plan alternates 40 shorter and 40 longer fresh sentences across
four projects of 20. The same scripts use two fixed seeds each.
New draws also exclude the sentences in earlier Korean project plans,
including projects refused on both seeds. Keep those local plans for
replay. The new plan pins their names and digests. Earlier receipts
reconstruct their original exclusions. A refusal leaves the project's
20 positions unpaired even when the other seed succeeds. Check every delivered
file with `qc report` and `qc gate` on the returned `korean-projects`
run. A missing whole-file phoneme result stays missing. If the only
runner failure is the second phone recognizer rejecting files above
120 seconds, the diagnostic checks every WAV length, error record,
shorter track and the saved run digests. The whole-file execution
remains an error (gate exit 2). Any other runner failure stops the
diagnostic. Use the existing Korean window, isolated section, omission,
subset and placement checks for localization. Compare the half-length
and language-specific phone limits separately. The four tracks share
two phone models and two views of each section.

Follow each sentence by its original position in the project. Count
word alerts on either view and on both, paired alerts across seeds
and agreement with the phone tracks. To check sensitivity, insert an
outside sentence into the expected text at the start, middle and end
of each section with two or more sentences. Use only the two ends
for a single sentence. Choose the comparison by the same dictionary
length rule as the omission test. The added text is absent from the
request. Leave the audio and all recognizer outputs unchanged. These
controls share material and cannot estimate the real omission rate
or certify speech quality.

The exploratory section summary groups adjacent alerts within each
section, including those that reach its final sentence. It shows the
original written Fast QC result and the whole-file detector warnings.
An overlap requires the word alert in both contexts, an absence signal
from all four phone tracks at the Korean limits and an omission vote
at the existing 50% subset cost. Report repeated overlap only for
sections with the same script and boundaries on both seeds. Delivery
and sentence numbers start at one. This summary was added after the
first study. It identifies cases to investigate and carries no gate.

Read `exploratoryLocations.selection` for the [selective replacement
rule](#check-selective-korean-replacement) on new text. Request indices
start at zero and include refusals. Only a two-section delivery can
qualify. Count every sentence in a selected first section as covered
and all remaining delivered sentences as missed for coverage accounting.
Compare `joined` and `overlap` separately in each group. The
`alertedSections` count includes alerts in either view. Compare selection
across seeds only for matching script and section boundaries. Unpaired
deliveries and refusals cannot establish repeatability. This report
neither regenerates sections nor verifies omissions.

For a review of **every delivered section**, read
`exploratoryLocations.omissionReview` in the same report. The new view
keeps single sentences, including the last one, and separates adjacent
signals at each section boundary or change of evidence. Request indices
start at zero in the original plan. Sections and sentence numbers start
at one. Sentence numbers span the whole project.

- `overlap` requires the same word, reference-relative phone and subset
  agreement described above. The fixed phone comparison is shown separately.
- `wordAlert` keeps any remaining joined or isolated word alert, even
  with missing or conflicting phone evidence.
- `phonesOnly` records unanimous reference-relative absence and a subset
  omission vote without a word alert. Inspect these disagreements separately.

Check `incompletePhonePositions`, `refusedRequests`, the original written
Fast QC verdicts and both whole-file gates before interpreting an empty
list. The report selects no replacement audio. Use `compare` alone on
`dec16-ko-fresh-01`, `dec18-ko-validate-01` and `dec18-ko-validate-02`
with `--phone-reference dec16-fleurs-01` to replay the saved checks.

### Compare Korean section endings

On a clean commit with exclusive host ownership, replay a completed
project study with both whole-file and isolated recognition caches.
Use the three session names above. Omit `--phone-reference` for
`endings`. The separate `compare` step uses that option for a saved
phoneme study. Neither step needs an iPhone.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls ko-projects --session dec18-ko-validate-02 --step endings
```

The [comparison](../../scripts/qc/korean_endings.py) verifies the
section slices, recognition models and cache identity. It tries the
complete text and successively shorter endings down to one sentence.
Each joined comparison keeps all preceding and following sections
intact and finds its own best alignment. Both word recognizers must
uniquely prefer the same ending in the complete recording and the
isolated section. `review` means a shorter script won in all four
comparisons. `full` means the complete script won. Keep ties,
disagreements and single-sentence sections separate.

Read `minimumMargin` as the smallest edit distance advantage over
the next best ending and `minimumEditReduction` relative to the
full text. Neither measures confidence. Check the separate omission
review for internal gaps, phone evidence and refusals. Shared
recognition errors can affect both checks. No audio is selected,
replaced or cleared by this comparison.

On the December 18 draws, the second-section alerts are at request
5 in the first draw and 4 in the second, counting from zero. Their
matched alternates (4 and 5 respectively) were refused. Preserve both
outcomes. The first-section probe below cannot trace these endings.

The retained trace `dec18-last-01` has its own zero-based indices.
Keep those distinct from the original request indices.

| Trace index | Draw | Request | What it covers |
| ---: | --- | ---: | --- |
| 0 | `dec18-ko-validate-01` | 5 | One flagged final sentence |
| 1 | `dec18-ko-validate-02` | 4 | Two flagged final sentences |
| 2 and 3 | `dec18-ko-validate-02` | 2 and 3 | Both seeds of a separate script, for context only |

For the retained December 18 study, the full stop replay failed at
index 0. Preserve that failure. After the clean host and ownership
checks, use the scoped replay for the other three. The top-level
mismatch count covers all four traces.

```sh
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py \
  --session dec18-last-ref-01 --trace dec18-last-01 --replay --dense-talker --reading \
  --history-index 1 --history-index 2 --history-index 3
```

Only for a new [native capture](qc.md#korean-listening-packet-and-decoder-traces),
use a fresh trace name and replace the two bridge arguments at preparation
with `--second-draw dec18-ko-validate-02`. Set `--control dec18-ko-validate-01`.
Require exact marked PCM for all four before [reading replay](testing-runbook.md#compare-reading-progress-to-stopping-decisions).

For the exploratory text sensitivity check, verify the four retained
`dec18-last-ref-01` histories against `dec18-last-01` and native FP32
logits first. Require maximum absolute logit error ≤ 0.005 and maximum
raw total variation distance ≤ 0.001. Hold observed speech codes fixed.
Reverse only the target token IDs of one sentence at a time (7, 8, 9).
Verify unchanged input rows outside that sentence and drift below 0.0001
before its first row. Compare the dense CPU distributions over legal
speech IDs and EOS before penalties and filtering. Sum absolute probability
differences and divide by two per frame. Average over the last 25, 50 and
100 speech frames, excluding the final stop decision. This measures
sensitivity to an artificial perturbation. Never score it as recognition,
successful sampling replay or a candidate output.

### Trace the repeated Korean section ending

The four-section probe accepts two verified plans. For the December 18
draw use `--control dec18-ko-validate-02`. Trace zero-based requests
4 and 7 as comparisons, then 2 and 3 as the only complete seed pair.
Check all four marked waveforms against the retained sources. Compare
the two seeds on visits to sentences 5–11, text padding and stop
opportunities. Keep all four refusals outside the trace.

For the retained December 18 study, use the command below on a clean
checkpoint after the ownership checks. This recalculates the model
history on CPU. The stored speech and original gate results stay intact.

```sh
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py \
  --replay --session dec18-ends-01 --trace dec18-first-01 --dense-talker --reading
```

For the December 16 draw, use `--control dec16-ko-fresh-01`.
Use the first sections of deliveries 3 and 5 as controls and
6 and 7 as the alert pair. All have 11 sentences.
The refused first request remains in the evidence. The two controls
differ in text from the affected pair. An unflagged section has no
positive label for correctness.

For the saved analysis use the [reading replay](testing-runbook.md#compare-reading-progress-to-stopping-decisions).
After the host and worker checks, run just this command. It reads the
saved model history without generating audio.

```sh
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py \
  --replay --session dec16-ends-01 --trace dec16-first-01 --dense-talker --reading
```

At `a033f211` all four marked sections matched the original PCM and the
same decoder schedule reproduced every float. The independent sampler
matched 2,991 successive decisions, including the four stops. The
independent dense FP32 calculation met its numerical limits. With
the [five fixed heads](qwen3-tts-guide.md#where-the-model-attends-as-speech-progresses),
count the winning positions on sentences 8 through 11. A frame is 80 ms
of model time. A visit does not establish that a word was audible.

| Delivery | Target tokens | Audio frames | Visits to 8–11 | First sustained 90% | Final filtered stop probability |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3 | 256 | 854 | 354 | 774 | 1.63% |
| 5 | 292 | 1,084 | 450 | 963 | 100% rounded |
| 6 | 309 | 479 | 0 | absent | 0.48% |
| 7 | 309 | 570 | 2 | absent | 93.71% |

One and nine heads give 340–451 visits in the comparison sections
and at most one in the affected sections. In the affected pair, text
padding began on step 310 in both cases. The model had received all
target rows. The five-head readout never reached halfway on delivery 6.
On delivery 7 it reached halfway and barely visited sentence 8. These
observations support investigating loss of reading progress before the
stop. They cannot justify suppressing stop tokens, increasing the length
cap, automatically splitting projects or overriding Fast QC.

To collect another trace with a documented reason, use
`qc multimodal speech-trace --step prepare --control dec16-ko-fresh-01 --first-sections --session NEW`
under the [private trace procedure](qc.md#korean-listening-packet-and-decoder-traces).
Use the optimized fixture and index from that procedure. Keep a failed
comparison. For matched files reuse the source section scores and
collect the [Talker history](testing-runbook.md#independent-qwen3-calculation)
with a new reference ID and `--trace NEW --talker-history`.

### Prioritize Korean sections for inspection

After verifying the section WAVs and alignments, the
`long-phones --sentences report` output includes `reviewOrder`.
Divide each section’s requested normalized character count by its
assembled duration, excluding the planned pause. Start with the largest
value. Break ties by delivery and section number. The recognizer flags
are displayed after sorting and do not contribute to the order.
For each prefix the report shows total duration and the number of
sentence alerts reached so far. The ratio measures script length relative
to audio duration. Missing speech could inflate it. It cannot tell how
fast someone actually spoke.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones \
  --run korean-projects-20261216-212504-af5b \
  --session dec16-ko-fresh-01-windows --sentences report
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones \
  --run korean-projects-20261215-205609-9d33 \
  --session dec16-ko-span-03 --sentences report
```

As an exploratory example, the first four sections on this list
contained 15 of the 17 alerts in the newer study (189 of 876 seconds)
and 10 of 17 in the older one (205 of 2,892 seconds). The ordering
was chosen after examining the data. It also leaves seven older
alerts outside the first four. Keep every section for complete checks.
This report orders existing evidence only. It does not skip any QC
work, measure actual omissions or establish a new rejection threshold.

### Check selective Korean replacement

The [registered comparison](../../config/quality-screens.json) named
`korean-selective` tests a single alternate reading on Mac. It uses the
first sentence report above and zero-based **request** indices in
`dec16-ko-fresh-01`. Refusal 0 has no recording. Map each delivered row
through its take ID before using a section or a score.

1. Intersect the joined and isolated sentence alerts from
   `korean_content.sentence_review`. Require two consecutive matches
   in the first section and no alerts in either reading of the second.
   Preserve the originals and leave 1, 3 and 5 alone. This selection
   was developed on known misses. It cannot verify missing words.
2. Repeat the full 300-unit controls on a clean optimized build.
   Check the PCM against each other and the saved baseline. Bind
   the source with `long_form_spans.bind`. Pass only the resulting
   first span to `quality_screen.run_long_form_arm` at 100 units.
   Keep the same voice, language, variation and project seed. Verify the
   input digest before accepting a take. The four new segments derive
   new seeds. Check the alternate repeat, EOS, segment QC and assembly.
   Never substitute a fragment of a refused project.
3. Use the existing [Mac rejoin test](qc.md#does-a-missing-sentence-follow-the-recording)
   on local marked copies. Each fixture pair holds the original two
   sources on side 0. Side 1 contains the alternate assembled first span
   and the other seed's original second source for the same script.
   Compare only 0/0 with 1/0. The other two combinations check context.
   Keep source and native join receipts separately. A diagnostic join
   has no new Studio project manifest.
4. Require identical baseline PCM and check every output frame,
   gain, silence, fade and 320-frame marking alignment with
   `long_form_spans.verify_join` and `shipping_grid=True`. Match the
   suffix from the later of the two leading fade ends to the common
   end with `korean_rejoin._common_audio`. The leading trim can differ.
5. Use the full `korean-projects` and `korean-sections` roles with the
   native join and exact content intervals between its inserted pauses.
   Keep both gates. Compare each recognizer's edits and the intersection
   of unmatched units using the original two spans. Check the full
   recording's four-second speaker windows and compare speech-supported
   windows on each side of the join. See the [results and stop
   conditions](../development-progress.md#resume-now).

### Resolve conflicting click and pause reports

Use the [selective comparison](#check-selective-korean-replacement) or
other verified synthetic material. Start with the exact segment and
the marked WAV. Preserve both the native Fast QC outcomes and the
offline gate. The [December replay](../development-progress.md#resume-now)
shows why these measurements can disagree.

1. **Locate the step.** Fast QC v10 counts each sample constrained by
   the slew limiter in `clickEvents`. The warning uses that fraction
   of the segment. `clickEventCount` groups constrained samples up to
   240 samples apart at 24 kHz. `lowEnergyClickEventCount` counts
   groups starting with a quiet input envelope. None is a listening
   verdict. For a verified decoder replay, use the raw floats and
   `lib.audio_qc.fast_qc(..., slew_positions=True)`. Check counts against
   the native report and limited PCM against the saved pre-mark stage.
   The marked WAV alone cannot recover the input steps.
2. **Test sensitivity where it matters.** Compare the event locations
   with decoder boundaries, verified join ranges and the offline
   loud unvoiced mask. `signal.clicks` uses local curvature, skips loud
   unvoiced frames and groups spikes 5 ms apart. Test the existing
   [in-memory interventions](#distinguish-signal-warnings-from-known-waveform-changes)
   at those locations as well as voiced and quiet controls. Check the
   gain-only control first. A miss on a known spike limits what a zero
   count can establish.
3. **Time the same break.** Use an unambiguous script alignment,
   overlapping timed recognition and both phone tracks. Account for
   trims and inserted silence. Compare the longest continuous run below
   the sample floor with the acoustic pause at that location. Fast QC
   reads pre-mark PCM at 0.001. Offline `signal.dropout_seconds` uses
   0.0005 on the supplied audio. Marking and gain can split a quiet run.
   `pause.longest_gap_seconds` measures quiet frames relative to speech.
   A different break can win either whole-file maximum.
4. **Inspect joins separately.** Check both edges against the actual
   inserted pause range. A waveform event overlapping planned silence
   calls for inspection before inferring a cut. Use the
   [assembly advisory](long-form-generation.md#planning-and-execution-on-main)
   and keep any uncertainty about voice continuity or missing speech.

For a quick model-free regression check use
`scripts/dev.sh py scripts/tests/test_qc_wave_controls.py scripts/tests/test_qc_long_form_spans.py`.

### Check a Chinese sibilance warning

The [Chinese diagnostics](../../config/quality-screens.json) are private
Mac experiments. The production limiter, AudioSeal, Fast QC and promotion
policy still apply. The recordings of the December 18 case were [retired](privacy-storage.md#safe-cleanup-and-recovery).
Its steps are in the saved notes, `zh-slew-dec18-01/RESUME.md`. Keep the
original CLI outcome even if a test-only waveform passes.

1. For `chinese-slew`, bind the pinned Built-in cell to the full
   language plan and its marked CLI receipt. Check the model digest,
   speaker, text digest, language, seed, Expressive variation and streaming.
   Repeat the default controls and measure the independent seed spread
   before comparing precision. Retain the active override keys. Do not
   retry a refusal or tune on reserved scripts.
2. The [native trace test](../../Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift)
   accepts Chinese single takes. Use a fresh private fixture, the installed
   model link and a schema 1 `speech-plan.json` under
   `build/private/qc/multimodal/SESSION`. Each take supplies `text`,
   `speaker`, `language` (`chinese`), unsigned `seed`, `streaming` and
   `longForm` (false). Use the isolated optimized
   [speech trace command](qc.md#korean-listening-packet-and-decoder-traces).
   The Korean and Japanese preparation and indexing commands own other
   populations. Do not pass a Chinese fixture through them.
3. Require identical control codes and marked PCM on repeats and exact
   agreement with the corresponding CLI recordings. Check the raw floats
   with the fixed-code reference test in decoder-only mode. Verify the
   resulting limited samples against the native PCM16 before locating
   events. Compare with chunk boundaries, both phone timelines and the
   offline loud unvoiced mask. Test known spikes at these same positions,
   on voiced speech and in silence. A masked zero cannot clear a warning.
4. For `chinese-sibilance`, set the optional top-level `sibilanceTrial`
   to true in a **new** four-take plan with the same two seeds, then the
   same two in order. Omission leaves the trace unchanged. The trial
   uses the bit-verified original decoder floats, processes the full
   buffer and runs the normal limiter and marker. Keep `decoder-N.wav`
   and `marked-N.wav` as controls. Check `soft-N.wav`,
   `soft-marked-N.wav` and `soft-qc-N.json` separately. Require identical
   candidate repeats, including PCM and the QC report. Compare the
   entire marked recordings under both ASRs, both acoustic phone
   recognizers, G2P, both pitch trackers and speaker verification.
   Preserve strict gate exits and warning evidence for each arm.
5. For `chinese-sibilance-panel`, read
   `zh-panel-dec18-01/RESUME.md` in the saved notes first. The independent
   panel is complete. The trial left a click warning on new speech.
   Keep it out of production. The private plan uses the same trial flag
   and orders each passage by the registered voices, then seeds, before
   repeating the entire block of 12. From `d0018c06` the trial also saves
   `original-N.f32` (little-endian decoder floats) and
   `control-qc-N.json`. Require exact repeat agreement on each side and
   reproduce the limited PCM16 from those floats. Record the untreated
   seed spread before comparing the matched arms. Separate unchanged
   speech from filtered speech for each voice and consonant group.
   Keep both sample counts and clusters. Removing some limited positions
   can split a cluster. Check each recognizer and each recording for
   changed text and phone alignments, including the stop in an affricate.
   Test injected spikes before processing and on the marked files.
   Check that each intervention reached the waveform and record absolute
   misses even when detection rates are equal.

The three-tap filter uses neighboring samples and overlapping 10 ms
windows. It has no production streaming implementation. The fixture
cannot establish buffering cost, audible benefit or lexical tone
accuracy. The broad phone inventory omits tones. Before any product
change require independent material, spike controls, agreement between
streaming and complete files, preserved marking and a registered
sample-changing screen for the affected scope.

### Revisit the retained Mandarin warnings

Verify exclusive ownership and a clean checkout, then replay the
[comparison](../../scripts/qc/mandarin_controls.py) on the unfiltered
recordings. Keep the original Fast QC outcomes. The two warning names
can arise from one event count when a click fraction triggers the
instability channel.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls mandarin-warnings --session dec18-zh-matched-01
```

The check verifies the pinned CLI audio and report, both pilot controls
and the twelve panel controls. It replays the limiter on the decoder
floats and requires identical PCM16. Inspect alerts on the decoder,
a separate rounding-only comparison, the actual limited audio and the
marked file at original gain. Count each cluster once per stage if an
alert falls within 5 ms of **any** constrained sample. The same alert
can occur in multiple stages and detectors.

For each warning midpoint, look for a separate loud unvoiced window on
the same take within one second. Require a 20 ms control window clear
of corrections by 5 ms. Match decoder level within 3 dB and the fraction
of power above 4 kHz within ten percentage points. Match whether both
phone tracks place a sibilant or affricate within 40 ms. Report this
joint support separately. Unconfirmed unvoiced regions are acoustic
comparisons only. Keep unmatched locations in the warning denominator.

To separate level from peak shape, use 480 decoder samples centered on
each midpoint and its matched control. Compute first differences inside
each window. Express peak absolute step in dB as the sum of waveform RMS
in dB, step RMS relative to waveform RMS and peak step relative to step
RMS. Subtract control values before averaging. For a level-only estimate,
subtract the pair's waveform RMS difference in dB from the warning peak
in dB and compare with `20 log10(0.42)`. Keep original gain for all QC.
Separately compare constrained indices with raw step exceedances across
the full take. Check that any correction without a raw exceedance
immediately follows another correction.

Test one strong impulse, a 0.625 ms noise burst and a 2 ms dropout on
separate decoder copies at each center and matched neighbor. Repeat the
detection after limiting. Keep identical burst samples within pairs.
Require an impulse alert within 5 ms or an interval intersection over
union of at least 50% with the changed span for bursts and gaps.
Separate unchanged inputs and preexisting alerts from misses. No edited
audio is saved, marked or sent through speech recognition. These tests
cannot establish audibility, pronunciation or release eligibility.

### Replay the Mandarin phase experiment

After the same host and checkout checks, verify the existing
[phase experiment](../../scripts/qc/mandarin_phase.py) without
generating audio or rerunning speech recognition.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls mandarin-warnings --session dec18-zh-phase-01 --phase
```

The comparison applies one fixed all-pass filter to the same 14
decoder recordings in memory. It checks the original limiter, 20 ms
consonant windows, loudness, new alerts and individual impulse responses.
Count a probe that overlaps a new background alert as unassessed.
The command can succeed while the experiment rejects the filter.
Read `rejected` separately from the exit status. Both original
warnings remain in force. Use `--record` only with a fresh session
and a reason for a new measurement.

### Check impulse detection on sharp consonants

Use the [registered diagnostic](../../config/quality-screens.json)
on the verified Chinese panel. After checking host and worker ownership,
replay the existing private receipt from a clean checkout.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls impulses --trace dec18-zh-panel-01 --session dec18-impulses-01 --attribute
```

Omit `--attribute` for just the original comparison. Only use `--record`
with a fresh session and a reason for a new measurement. This command
verifies the optimized capture and the exact 12 registered performances,
reproduces native PCM16 and operates in memory. It never synthesizes speech,
plays or writes audio, accepts arbitrary inputs or changes scoring.

The [predictor](../../scripts/qc/impulses.py) uses 12 samples on either
side of each sample at 24 kHz. It estimates the local spectrum from
eight surrounding frames outside the 4 ms frame under test. It looks
for an isolated prediction error large relative to both local RMS and
the largest neighboring error. Its own response extends 12 samples
in either direction, so the comparison excludes those samples. The first
and last 2.5 ms are unassessed. This is a diagnostic for isolated impulses.
Do not extrapolate to dropouts, seams, sustained distortion or other rates.

Compare the first four development performances separately from the
other eight. For each, replace one sample at a time at the peak correction
or step, a different loud unvoiced location, voiced speech and appended
silence. Test amplitudes 0.95 and 0.25 with opposite polarity. Compare
the same decoder injection before and after replaying the limiter.
Separately inject into the marked file scaled to half peak. Preserve
untouched files at original levels as well. The stages share performances.
Never add their denominators to claim more independent examples.

Require a changed waveform and no prior alert within 5 ms. Compare the
strongest click feature and every isolated curvature event with every
prediction event. `added` counts spikes only the predictor located.
`legacyOnly` counts losses if it were substituted. Keep all misses,
overlaps, unchanged inputs and background alerts. Inspect `limitedAlertReview`
only after exact replay. Each entry swaps the limited positions within
5 ms of a pre-mark alert into round-only PCM and back again. If the
alert follows the exchange in both directions, those changes explain
the detector response. An event in loud unvoiced speech may still need
review. Neither an alert nor its absence establishes audibility.

### Validate on independent consonants and short defects

Use the [transient challenge](../../scripts/qc/impulse_challenge.py)
and its [frozen inputs](../../config/quality-screens.json). On a clean
checkout, confirm worker ownership and replay the retained study.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls transients --session dec18-transients-01
```

Use `--record` only for a new session with a reason. No generation,
playback, model inference or edited WAVs are needed. Keep the original
voice matrix, decoder reference receipts, phone caches and both Mandarin
plans. The comparison checks their hashes and the detector implementation.
It requires exact marked PCM for the phone alignments and reproduces the
saved pre-mark PCM16 from each FP16 decoder history.

Keep the groups separate. The marked group rotates through Built-in
voices for two texts in each of ten languages. The decoder group has
two Japanese and two Korean passages. The repeat group uses 16 other
performances of the same two Mandarin texts. Check the duration of both
phone tracks. For each class select the largest adjacent step within
an overlap of at least 5 ms between both acoustic recognizers. Keep
sibilants and affricates together and report oral stops separately.
An absent agreement stays missing. The broad classes locate challenging
regions and cannot validate pronunciation.

One in-memory replacement per test uses the native amplitude scale.
The single samples have opposite polarity at 0.95 or 0.25. The two-sample
pulse has opposite signs at 0.25. The fixed noise bursts last 0.5, 2
or 5 ms at 0.25 and the digital gaps last 2 or 5 ms. Require an actual
change and no original response within 5 ms of the changed interval.
Compare the strongest click feature, all curvature alerts and all
predictor alerts on the entire recording. Read `missingSites`, `overlap`,
`unchanged`, `legacyOnly` and `missedByAll` alongside the hits.
Background alerts are observations on unedited audio with unknown defect
status. Keep the different edits on one site out of independent sample
counts. This study never changes the release gate.

### Check brief noise bursts and micro-dropouts

After checking worker ownership on a clean checkout, replay the
[combined comparison](../../scripts/qc/brief_controls.py) from its
original receipt. Use `--record` only for a reasoned new measurement
in a fresh session. Keep the preceding transient receipt and all
source recordings and caches. The command uses no playback or models.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls brief-defects --session dec18-brief-01
```

The [two interval checks](../../scripts/qc/brief_defects.py) accept
normalized mono speech at 24 kHz. The burst check compares energy in
three overlapping bands with 4 ms on **each** side at several window
lengths. It needs excess in two bands and energy outside the strongest
four filter outputs. The dropout check looks for 10–144 consecutive
samples at or below 0.0005 of full scale, with active sound immediately
before and after. Quiet closures, fades and padding need special care.
Insufficient context at an edge can hide a defect.

Keep the earlier 304 tests separate from the 30 new scripts, two
Built-in and one Design per language. The new scripts also have separate
voiced and loud unvoiced controls selected away from the phone sites.
Additional edits use Gaussian bursts at 0.10 RMS for 18, 60 and 96 samples,
a 24-sample silent gap and gaps with a low noise floor for 36 and 96
samples. The prior edits retain the original waveforms and locations.

Report each group separately. `previous` combines the three existing
checks and `combined` adds both interval checks. Either can match within
5 ms. `target` requires the corresponding check. For bursts and gaps
`localized` requires at least 50% intersection over union of the detected
and changed intervals. For pulses it keeps the 5 ms predictor rule.
Keep overlaps, unavailable sites, unchanged edits and observations on
unedited speech visible. A missing site is the difference between
`takes` and the count for that planned site. Earlier recordings have
only phone sites. Do not count nearby edge clicks as accurate gap
localization or interpret background alerts as confirmed defects.
The checks are diagnostic and never change synthesis or admission.

### Check pulse priorities and quiet closures

With a clean checkpoint and exclusive host ownership, replay the private
[comparison](../../scripts/qc/pulse_controls.py) from its retained inputs.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls pulse-closures --session dec18-pulses-01
```

The [review helpers](../../scripts/qc/pulse_review.py) keep every burst
interval. A pulse is recurrent only if both its waveform and first
differences resemble the signal one common period before and after it
at comparable levels. Of the rest, broadband priority requires spectral
flatness of at least 0.15 and at least 2% of energy at or above 9 kHz.
Limited spectral evidence can occur on real injected bursts shorter than
1 ms. Inspect those intervals too. Recurrence alone cannot prove a natural
origin. Exact digital gaps need at least ten zero samples. Quiet runs
with residual sound need 18 samples and greater local contrast. Both
require evidence on each side and stop at 144 samples at 24 kHz.

The frozen comparison uses 40 distinct retained Built-in and Voice Design
texts across ten languages. Require both cached tracks for consonants.
Use the quietest shared 5 ms stop window and strongest shared sibilant step,
plus separate voiced and loud unvoiced controls where available. Each
location gets six burst and five gap edits in memory. Exclude unchanged
edits and alerts within 5 ms on either original same-family check.
Require at least 50% interval intersection over union. For bursts,
`revised` counts only high priority localizations. For gaps it counts
the revised check alone. Read `lost` alongside `gained`. Sites repeat
across edits. Untouched recordings have no natural defect labels.
This study never changes scoring, promotion or generated samples.

### Match short defects to intact consonants

With a clean checkpoint and exclusive host ownership, replay the private
[matched comparison](../../scripts/qc/matched_controls.py).

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls matched-brief --session dec18-matched-01
```

The [supplementary checks](../../scripts/qc/matched_defects.py) run only
on normalized native 24 kHz mono. For short noise, compare prediction error
with the louder of two 3 ms flanks. Check whether the error extends beyond a
single click and whether the pulse repeats. For quiet gaps, look for an
exact digital core or a longer low-level interval with noise-like changes
and sufficient contrast on both sides. Keep both earlier checks available.

Use both cached phone tracks to locate the strongest shared sibilant step
and the quietest shared 5 ms stop window. Never substitute another site.
Each position gets five Gaussian noise bursts lasting 0.375 to 0.875 ms
and seven gap edits lasting 1 to 5 ms. Edits are quantized to PCM16 in
memory. Compare each with the identical position on intact audio. Keep
unchanged edits, gaps without reduced energy and original alerts within
5 ms out of the paired denominator. A hit requires at least 50% interval
intersection over union with the actual changed span.

Read `previous` as the union of the two earlier checks. `combined` adds
the supplement and counts any localized edit only once. `promoted` counts
original localizations outside the earlier priority list also found by the
supplement. `quietPairs` requires at least one adjacent 2 ms window below
0.0012 RMS. Background counts cover entire unedited files, including files
without an agreed consonant. Report them separately from injected defects.
Keep these checks offline. Neither the origin nor the audibility of an
alert on unedited speech is established by this test.

### Check the pitch instruments

After checking the host and workers, run the first command once. The
second command only replays a completed local session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls instruments --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls instruments --session NEW
```

The 63 signals include five known pitch shapes, three development and
three check registers, challenging spectra and negative controls. Count
missed voicing, octave errors and abstentions separately. A pitch estimate
supported by both models and waveform periodicity can still be wrong.
The contour names describe movement inside a known interval. Lexical
tone, perceived delivery and a regional accent require separate evidence.
The local packing measure counts vowel-bearing events on a sliding time
grid. A count depends on the recognizer and its phone inventory.

For a separate check of the subharmonic flag, add `--challenge` to
both instrument commands and use a new session. This set has 59 new
signals at seven other pitches. It includes resonances, vibrato, sweeps,
amplitude modulation, weak odd harmonics, missing components, added
high-frequency noise and three noise controls. The report counts
supported and retained frames, octave errors before and after withholding
suspect estimates, withheld accurate estimates and retained false voicing.
Report the lost coverage with every improvement in error rate.

### Check local timing and labeled speech

Use a quiet Mac with the same host checks. Both commands are optional research
checks. Leave out `--fill-missing` to replay the saved session without a model run.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speech --session NEW --signals DONE --runs MAC1 MAC2 --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls linguistics --session OTHER --fill-missing
```

The first needs a completed pitch-instrument session, two verified 22-take
language benchmarks with their negative controls and local FFmpeg. It compares
gain, a 9/8 resampling ratio and opposing half-tempo changes. The last intervention
moves the midpoint by about one sixth of the take while keeping similar total
duration. Require unambiguous anchors on both phone tracks. Count missing anchors,
voiced support and pitch errors. The extra subharmonic check can withhold suspect
frames. It was designed after inspecting the generated signals and cannot serve
as an independent confirmation on those same signals.

The second uses the existing pinned corpora locally, without modifying them.
[AISHELL-3](https://arxiv.org/abs/2010.11567) supplies recorded Mandarin readings
including contextual tone changes. Split speakers and deduplicate text before
estimating four pitch templates separately at each boundary. Exclude neutral
tones from this comparison. Vocalic nuclei have estimated times. Keep missing
observations in each confusion matrix. Count-matched fricative sequences test
a narrower pronunciation contrast. Compare retention within the 11 matched
speaker pairs as an exploratory regional signal only.

The fixed 150 ms contour can leave a tone without enough examples to
form a template. Keep those abstentions. For an independent script check,
add `--boundaries` to the linguistics command with a new session. Replay
with the same flag and no `--fill-missing`. This preserves the development
recordings and selects eight different utterances per test speaker. All
scripts from the first study are excluded from that test. Estimate vowel
locations using both phone models. Measure three parts of one connected
voiced interval, with two agreeing pitch trackers and local waveform
support. Inspect the confusion matrix, missing labels, largest class and
coverage before interpreting any accuracy. Speaker overlap between studies
means the second test cannot validate a general-purpose tone classifier.
[Emozionalmente](https://zenodo.org/records/12616095) supplies 51 matched Italian
triples. The labels here are the intended delivery. Each speaker contributes once.
Sign tests are unadjusted and scripts recur. Neither control certifies an accent,
an emotion, a voice match, listener preference or a safe release.

### Characterize Japanese and Russian controls

For an approved, local copy of [Google FLEURS](https://huggingface.co/datasets/google/fleurs/tree/70bb2e84b976b7e960aa89f1c648e09c59f894dd)
([Conneau et al.](https://arxiv.org/abs/2205.12446), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)),
retain the original train and test TSVs and audio archives under
`build/private/qc/SOURCE/fleurs/data/{ja_jp,ru_ru}`. Keep the upstream
subdirectory layout. The local audio archives were
[removed on December 26, 2026](privacy-storage.md#safe-cleanup-and-recovery), so
this needs an approved download first. These commands do not download anything.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls fleurs --source SOURCE --session NEW --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls fleurs --source SOURCE --session NEW --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls fleurs --source SOURCE --session NEW --step report
```

This is a separate one-time characterization. Keep it out of everyday
checks and out of training. Preparation checks both file hashes per split
and keeps 160 distinct sentences per language and split, excluding overlap
with the prospective text frame. The local subset preserves original WAV
bytes and text. The score step runs both ASRs, the reading converter,
both phone models and both pitch models. The report separates fully
measured rows from rows where only some features can contribute.

The source documentation separates training speakers from test speakers.
Sentence IDs cannot supply speaker counts. Treat metadata imbalance and
repeated speakers as limitations. The exploratory reference uses only the
training split. Test alerts on nominally clean speech do not establish
error sensitivity or justify promotion. The dedicated lane cannot be
fed to the regular speaker calibration. Keep thresholds and labels intact.

To test wrong-language detection, take the eight existing speaker-disjoint
check halves and both FLEURS test sets. The following commands use retained
scores only. They check each recording once against its own label and nine
times against swapped targets. Separate missing and conflicting labels.
The latter comparisons share recordings. They simulate a fully wrong
language, without testing a mid-sentence language switch or an accent.
The FLEURS portion also identifies each alert's strongest contributing feature.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls hints --fleurs DONE --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls hints --fleurs DONE --session NEW
```

### Distinguish signal warnings from known waveform changes

Reuse a completed Japanese and Russian FLEURS study with its original
source folder. The first command records the comparison. The second
replays the same interventions in memory without writing audio files.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls waves --source PRIVATE --fleurs DONE --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls waves --source PRIVATE --fleurs DONE --session NEW
```

Compare near-full-scale samples and flat peaks before and after linear
gain changes and after limiting followed by attenuation. A flat peak
means at least three identical consecutive samples within 2% of the
maximum absolute value. Existing distortion can be present in every
version. To measure localization, insert one interruption at a time in
a high-energy region. For an 80 ms dropout or 600 ms added gap, require
at least 50% intersection over union with the known event. For a spike
require the strongest click within 5 ms. Padding both ends must preserve
the longest interior dropout. These are feature checks with known edits.
The results cannot establish audibility or the final detector decision.

For a separate diagnostic add `--events-on PRIMARY` to both commands
and use a new session. PRIMARY is a verified, complete development
voice matrix. Check the earlier FLEURS material separately from the
other eight check sets and from generated speech. No altered audio
is written. Keep every possible interruption with strong immediate
edges and every isolated curvature spike. The time tolerance is the
same, but any matching event now counts. Also try 30 ms fades around
the gaps and a quieter impulse. A fade should reduce abrupt-cut
responses even though a gap remains. Compare native peaks with
16-bit linear gain and with hard clipping at 85%, 65% and 40% of
peak, each returned to half scale. A response on original audio
is a review candidate. Its true defect status is unknown.

### Compare narrow pronunciation and delivery cues

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls linguistics --session NEW --contrasts --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls linguistics --session NEW --contrasts
```

The extended Mandarin check fixes the previous speaker split. It keeps
one copy of each script and reports the first examples, the boundary
study and the remaining scripts separately. Compare median pitch
templates against a shared covariance estimate with shrinkage. A larger
score gap can reduce coverage. Neither score is a calibrated probability.
For sibilants use the two phone tracks only to locate a consonant. Check
spectral evidence against the annotated class with equal speaker weight
in each fitted median. Correct label recovery cannot authenticate an accent.

For Italian, take one complete set of seven acted deliveries per eligible
speaker. Compare both directions of each contrast by its signed difference
in duration, register and pitch spread. Exclude the held speaker and text
from the reference direction. Compare with and without level and test
the effect of shifting one measured level by six decibels either way.
The 21 contrasts per speaker are related. They cannot certify a single
voice, an intended mood in another language or human preference.

### Check known changes in the intended words

Keep both transcripts of each public recording fixed. Change only the
expected script. The first command calls the local text-to-phoneme
runner for unseen script variants. The second reconstructs the study
without model execution. Both require the unchanged human control runs
and a completed Japanese and Russian session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls wording --fleurs DONE --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls wording --fleurs DONE --session NEW
```

Count the original and punctuation-normalized controls, a different
script, single changes and omissions inside or at the end of a reading.
For this detector Korean uses words, while the separate long-form
diagnostic uses characters. Report new alarms on originally quiet
readings and the subset where both recognizers matched the original
exactly. An alignment can locate a mismatch without an alarm. Neither
a script edit nor a missed alarm proves a pronunciation error in audio.

Check where those changes land in the script. This reads existing
results, reproduces the wording study, then checks the primary voice
panel. Omit `--record` for exact replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls locations --source PRIVATE --voices MAIN --fleurs DONE --wording WORDS --session NEW --record
```

The broad view marks a position neither recognizer can match on any
optimal alignment. The stricter view requires the same single substitution
or deletion across both recognizers and every best path. Both include
an extra sequence only if every best path fixes its complete boundaries
and both recognizers agree on its content. The phrase view requires
adjacent edits or at least two inserted units together. The sound view
also requires nonzero sound-level transcript errors from both families
somewhere in the clip. This last condition does not locate the sounds.
Count new signals on previously quiet controls, including whether each
falls at the known change. The matched view instead keeps the same
denominator across all five methods, including controls that were already
flagged. It separates exact and inexact original readings and counts both
directions of change. Korean uses the existing word-based alarm units
here, unlike the character-level coverage check in the voice panel.
Original readings may differ from the corpus
text, and the recognizers may share mistakes. Treat these rates as a
review workload estimate. No new alarm or automatic rejection applies.

#### Ask whether each agreed change fits the sound

Use a completed location study. The first command runs only the local
text-to-phones dictionary on new text. The second uses saved inputs.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls locations --source PRIVATE --voices MAIN --fleurs DONE --wording WORDS --session LOCATIONS --phone-session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls locations --source PRIVATE --voices MAIN --fleurs DONE --wording WORDS --session LOCATIONS --phone-session NEW
```

At each position with exactly the same unambiguous edit from both word
recognizers, change just that position. Compare the full normalized
script with that alternative. The known intervention positions are
used only for counting. This tests a substitution, an omission and
extra speech on the same public controls, plus the unchanged primary
panel. It cannot establish which control readings were correct.

Require both phone models to prefer the alternative using either
decoded edit distance or the sum of all CTC paths. The stricter view
requires both methods, which share model outputs. Identical pronunciation,
missing data and unsupported paths cannot confirm an edit. Report gaps,
the common comparison set and review volume on the original recordings.
No method here changes QC levels or turns agreement into a true label.

### Reproduce full path scores

The optional sound, word, passage order and regional studies sum valid
CTC paths through the original token IDs. Revision 2 shares the incoming
sum at each character boundary. When the previous raw token is the same,
it adds the eligible alternatives separately. Distinct raw IDs may spell
the same sound. Folded symbols still break a run. This reduces the work
on large vocabularies without pruning a path or raising the two-million
cell budget. An unsupported, impossible or oversized comparison still
abstains. No product gate uses these scores.

Give a new study its own ID. Replaying a revision 1 result keeps the
original graph, addition order and exclusions. Compare versions on their
common inputs and report the coverage gain separately. The hashes bind
saved score bytes at the time of analysis. They cannot retroactively
establish which runner wrote those bytes.

### Check passage omissions against known changes

Use the single-sound session below as the parent and a new destination.
Omit `--record` to replay. This test uses saved measurements only.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session SOUNDS --omissions-session NEW --record
```

Group public readings by language in sets of five. Choose by hash and
unique normalized wording, before reading the results. The first four
form the script and the fifth supplies an unrelated passage. Assemble the
saved token sequences in seven orders. Include the original order, one
absent passage in the middle or at the end, two absent passages together,
a replacement, an extra passage and an exchange of two positions.

Test the joint word alert and both phone models on the same groups.
For the phones, compare the one-at-a-time omission test with all six
costs for simultaneous losses. Check lost passages found, flags on
retained passages, exact sets and the unavailable counts. A replacement
also removes an intended passage. Reordering preserves every passage
but changes its context. An alert there can indicate an order problem.
Even the original readings may contain recognition or delivery errors.
This tests alignment of independently recognized passages. It cannot
measure the effect of continuous audio on a recognizer or establish a
threshold for real long-form speech.

#### Check omissions on assembled audio

For a controlled test of the recognizers as well as the alignments, use
four different recordings from the same Built-in voice and language.
This optional local collection runs two word and two phone measurements
on as many as 360 files. Omit `--fill-missing` for subsequent checks.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls passages --source PRIVATE --voices MAIN --pitch PITCH --session NEW --fill-missing
```

Use the main neutral, low pitch and both second-script takes. Rotate
their positions in a fixed speaker order within each language. If a
take is missing, keep that group unavailable. Preserve every sample.
Join with 200 ms of silence in four ways, keeping everything, omitting
the second passage, omitting both middle passages and omitting the last
passage. Recheck the waveform bytes and the same source measurements.
Compare signals when scoring each passage separately and when scoring
the assembled WAV. The interventions are known. Source wording can
already differ from its script. These joins do not test the app's own
long-form generation, transitions or watermarking.

#### Look for a passage anywhere in the recording

Append `--placement-session NEW --record-placement` to a replay of
`controls sounds --omissions-session DONE`, `controls passages` or
`multimodal long-phones --sentences report --omission-session DONE --subset-session SUBSETS`.
Use the same other arguments as the completed comparison, with all
recording and scoring flags removed. Drop `--record-placement` for replay.

For each expected passage find every best substring in the observed
sequence. Count support only below half the passage length in edits.
Test order on disjoint intervals after widening for all ties. Flag
unclaimed internal spans at least half as long as the intervening
unsupported text, or half the shorter neighbor without that text.
Report word and phone agreement separately, as well as their intersection.
In Korean long takes use only phone tracks from isolated and joined sections.
The earlier word alerts group the result after the search.

These development choices help distinguish omissions, replacements,
reordering and additional material. Keep disagreements and missing
tracks visible. One occurrence may support two similar passages. There
is no test here for leading or trailing extras, or for naturalness.

#### Check how often an intact passage fails the phone rule

The half-length cutoff failed on intact Korean speech. Do not infer
an omission from that check. Test a separate development estimate with
`--phone-reference FLEURS` alongside `--placement-session NEW` and
`--record-placement` on each of the three routes. Use the completed
supplemental study, identical to the `--fleurs` value on `controls sounds`.
Keep the first result. Omit `--record-placement` for replay.

Use only the original eight-language development recordings and the
two FLEURS development sets. Exclude repeated and held-out normalized
scripts. In each language, take four recordings and replace each one
in turn by a fifth. For each phone model, find the smallest normalized
substring edit limit that gives the best balanced accuracy, preferring
fewer incorrect matches. With no improvement over chance, leave that
model unavailable. Use the same limits on all later comparisons. Count
the controls under both settings and keep the word results unchanged.
This tests the phone representation. It cannot change any QC gate.

### Check one sound at a time

Use the same held-out public readings and two existing phone tracks.
No new transcription, voices or model inference.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session NEW
```

For each contrast and recording, choose at most one eligible position
in each direction by digest before considering model outputs. Keep
rhotic distinctions. Skip known optional positions. Compare the unit
edit distances of the two candidate sequences to each phone track.
Allow all positions to realign for the alternative. Report ties,
opposition, partial agreement and missing evidence. For balanced
fractions give equal weight to both directions within each language
and contrast with ten or more opportunities in each direction. Keep
abstentions in that denominator. Some contrasts are not meaningful in
every language and a dictionary reading may not match the recording.
These diagnostic preferences cannot establish an accent, label a real
mispronunciation or qualify automatic rejection.

For a deeper comparison reuse those exact choices and change only the
scoring method. Keep the original session and set a new posterior session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session SOUNDS --posterior-session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session SOUNDS --posterior-session NEW
```

This sums all CTC paths that spell each broad pronunciation. A raw token
can cover several characters. Its run appears exactly once between the
shared prefix and suffix. Count an unsupported or impossible path as
missing. The matched table first requires both methods on both decoders
and then applies the same ten-per-direction rule. Report the unfiltered
table too. A gain accompanied by more votes for the altered sound needs
investigation. The study binds the observed posterior bytes separately
because the old runner record lacks their digest.

### Separate repeated words from repeated audio

Use the complete primary voice matrix and the same human controls as the
wording study. The first command asks only the two local recognizers to
read new synthetic assemblies. The second replays existing evidence.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls loops --source PRIVATE --voices FULL --fleurs DONE --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls loops --source PRIVATE --voices FULL --fleurs DONE --session NEW
```

Two prespecified Built-in voices per language supply the first reading,
a quieter copy, an instructed reading of the same script and another
script. Preserve refusals, identical retakes and length exclusions.
The acoustic check compares spectral motion in non-overlapping patches
around 1.2 seconds long. Its strict boundary is the 1% upper tail among
assessable development recordings. Check it on held recordings. For
assemblies, require a patch on each side of the join. The wording check
requires the same excess phrase from both recognizers. Compare scoring
against the single and doubled text. Either witness can miss a real
repetition or flag a legitimate one. Neither is a product gate.

The whole-passage check uses two phone recognizers. Include the
completed single-sound study and both voice panels. Omit
`--fill-missing` to reconstruct the results with no model calls.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls doubles --source PRIVATE --fleurs DONE --sounds SOUNDS --voices MAIN --pitch PITCH --session NEW --fill-missing
```

For each decoded phone sequence compare one and two readings of the
intended text. Consider all possible split points. Flag a track only
when two copies save at least a quarter of the original phone count in
unit edits, and both halves of every optimal split are at most half a
script away. Keep both tracks separate. The control arms cover the
earlier joins and two different voices per language on new text. Also
compare against the full intended sequence of both passages. No join
time enters the detector. Short, missing and oversized inputs abstain.
This test targets a complete repeated reading. A partial repeat or
unrelated extra speech can escape it. Neither threshold is calibrated.

#### Compare complete passage orders

Use the completed doubles session for an optional check of the saved
probabilities. This command revalidates the earlier result and starts
no evaluator. Keep the two session names distinct. To replay, omit
`--record` and keep every session name.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls doubles --source PRIVATE --fleurs DONE --sounds SOUNDS --voices MAIN --pitch PITCH --session DOUBLES --posterior-session ORDER --record
```

Compare one complete reading with two. On the synthetic challenges
also offer each model a different passage by itself and in either order
with the original. Keep all five choices fixed across the unchanged
recording, quieter copy, fresh reading and different ending. Exclude
no changed ending merely because the binary comparison calls it a
repeat. Never supply the splice time or the recognized words.

For the primary Clone pairs the competing script is the synthetic
reference in its own language. These are broad phone comparisons.
Length, accent, errors in the script or dictionary, and extra material
outside this set can change the result. Unsupported paths abstain.
Only both models preferring the same complete sequence yields a joint
choice. There is no validated loop or leakage threshold.

#### Locate a possible addition

Start from the same completed `doubles` study. The two optional extensions
use their own IDs. Keep the earlier study and recordings unchanged.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls doubles --source PRIVATE --fleurs DONE --sounds SOUNDS --voices MAIN --pitch PITCH --session DOUBLES --interval-session NEW --fill-missing
```

This scores only new synthetic assemblies with the two offline phone
models. Repeat without `--fill-missing` for a cache-only reconstruction.
For each track, compute the best phone edit distance if a single
contiguous stretch of heard phones can be ignored. The signal is the
smaller improvement across both models divided by target length.
Count values strictly above the top 1% boundary on eligible development
readings. Check the same boundary on separate public recordings.

Use every optimal start and end on both tracks. Only their common
interior can produce a time range. Report level above −50 dBFS in
complete 20 ms bins there. Check timing against a different appended
passage and the middle half of a fresh reading inserted at mid-file,
using both the original and a different script for the inserted speech.
A localization hit requires at least half overlap by intersection over
union. A complete repeated passage may have no unique side to flag.
Compare the same assemblies against the full two-part script.
An improvement can reflect transcription or dictionary errors. Keep
the source audio intact. There is no new gate or automatic edit.

### Check prominence inside words

Use the first command once per new study. It completes only missing
pitch tracks for public comparison clips. Repeat without `--fill-missing`
to read the evidence without running any evaluator.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prominence --source PRIVATE --fleurs DONE --voices MAIN --session NEW --fill-missing
```

For English, German, Spanish, Italian, Portuguese and Russian, compare
two separated vowels in a word with exactly one
[primary stress mark](https://github.com/espeak-ng/espeak-ng/blob/master/docs/phonemes.md).
Group eligible words by their pronunciation without the mark. Exclude
forms eligible on development recordings. Hide vowel identity when locating
both sounds. Both phone readers must yield a unique position on every
best alignment and agree to within 60 ms.

Compare pitch, level, spacing between nearby phone emissions and the
relative frequencies of each decoded vowel at marked positions in
development. Spacing is a proxy for local timing. Report both the
available checks and the subset supporting all four. Give each mark
position equal weight, half credit to a tie and no estimate for a
missing direction. Repeat level measurements 120 ms later as a control.
[Cue use varies across languages](https://pubmed.ncbi.nlm.nih.gov/24686836/).
The dictionary supplies hypotheses. Neither it nor the listeners in
that paper supply labels for the recordings here. Do not treat the
agreement as lexical accuracy or an accent rating.

### Check pitch accent and stress with marked natural speech

Use the two natural recording tables from Sun et al.,
[Prosodic ABX](https://arxiv.org/abs/2604.02102). The
[release](https://huggingface.co/datasets/HaitongSUN/prosodic-abx/tree/d607806619aba678030dac10ea086fb19347205a)
lists [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
The authors provide speaker-reviewed lexical labels and word times.
This local comparison tests acoustic cues. It does not reproduce their
representation benchmark. Never use these evaluation files for training.

Use approved files only. Keep `japanese_pitch_accent.parquet` and
`english_stress.parquet` in `build/private/qc/PRIVATE/prosodic/`.
Preparation and scoring use the private CPython 3.14 Apple Silicon
[PyArrow 26.0.1](https://pypi.org/project/pyarrow/26.0.1/) wheel and a
matching `uv pip install --no-index --no-deps --target reader` from that
wheel in the same folder. Check the sizes, revision and hashes in
`scripts/qc/prosodic_inputs.py` before use. This optional reader is
separate from the locked evaluators and is unnecessary for replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session NEW --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session NEW --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session NEW --step report
```

Keep the full sentences, filter the 48 kHz audio and decimate to
16 kHz mono PCM16 with no delay or level normalization. The score step
recreates and compares every input before running only the two pitch
models. Retain frames supported by the independent periodicity check
and remove likely subharmonic errors. Measure pitch and waveform level
separately in the central portion of equal time slices. Treat slicing
as an approximation to the actual mora or syllable boundaries.

For Japanese, compare the same speaker and carrier using the earlier
of two possible falls, or the marked fall against no fall. If it is
word-final the comparison may enter the following context. For English,
compare each speaker’s readings of the same word under the two stress
labels. Use the median per label and require all readings. Count
missing contrasts, ties and unsupported measurements. Move both windows
by 40 and 120 ms each way on the same eligible pairs.

For individual recordings, compare a first-position label with all
other labels. Choose the cutoff with the best balanced accuracy using
only the first halves of the speakers and forms in fixed hash order.
Test on the other halves, without sharing speakers or forms. Keep
mixed cases out of this check. The cuts are diagnostic. The prior
dictionary check and the generated speech still require their own
evidence, particularly for unmarked word boundaries.

#### Match a marked word across speakers

Follow the [Prosodic ABX study](https://arxiv.org/abs/2604.02102) with
an independent comparison using the existing
[XLSR phone recognizer](https://huggingface.co/facebook/wav2vec2-xlsr-53-espeak-cv-ft/tree/2c733782da5604684829819a5eb744c193fe9398)
and its locked Torch environment. No training, new weights or extra
recordings are needed. Omit `--measure-abx` to replay from cached distances.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session DONE --step report --abx-session NEW --measure-abx
```

One speaker supplies both alternatives. A different speaker supplies
the unknown reading. Require both labels from both people. Clip each
marked word before extracting the log-mel spectrum, encoder input,
layers 6, 12, 18 and 24 and square roots of the final phone probabilities.
The model receives audio only. Use cosine distance and dynamic time
warping with unit horizontal, vertical and diagonal steps. Minimize
the sum, prefer the shortest path on ties and divide by its length.
Save distances without activations.

Count closer matches, giving half credit to a tie. Average by probe
label, anchor pair, ordered speaker pair, context and form. Retain
individual method results. Also select a method on the development
half and report it on the separate speakers and forms. In English
repeat without any probe sharing a carrier sentence with either
alternative. Check how far sentence identity alone gets. Japanese
keeps a matched carrier per contrast. Counts, model, frame cost and
weighting are specific to this implementation. The check assumes known
word boundaries and two labeled examples. It cannot verify an isolated
voice or score an arbitrary sentence.

#### Find a marked word using another speaker’s timing

Append `--word-session NEW --measure-words` to the previous ABX replay,
without `--measure-abx`. Omit `--measure-words` for subsequent replays.
Use only the verified public sentences. A single run uses the same
locked XLSR model, without labels or text as inputs. It recomputes
the earlier anchor distances and checks them before making a comparison.

Temporarily hide one reading’s marks. Align each other speaker’s
reading of the same carrier using the log-mel spectral shape. Transfer
the two word boundaries along a minimum-cost path. Take a median within
each speaker, then across speakers. Compare the error with simply
scaling times by the length of the recording. Keep the longer of the
two boundary errors, plus the individual start and end statistics.

Compare the estimated interval with the original marked one. Use the
previous development layer choice. Require two or more other speakers
offering both labels and exclude the same English sentence. Each
speaker gets one vote over all their eligible example pairs. Report
ties, inadequate support and out-of-range windows separately. The
alternate count requiring two thirds of the speakers is descriptive.
This checks a known word in a known context. It assumes the passage
is present. It cannot independently verify language, wording or
pronunciation.

#### Compare marked words across the three generation modes

This optional exercise tests the installed models with public evaluation
sentences from [Prosodic ABX](https://huggingface.co/datasets/HaitongSUN/prosodic-abx)
by Sun and colleagues, under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
Keep the original source, license and revision with the private results.
Use only the marked text for generation. No recorded speaker supplies a
voice reference. The four synthetic sources come from a verified
[main voice study](#compare-the-three-shipping-voice-paths-in-development).
All stages require the pinned tables and isolated reader, including replay.

After the word timing comparison above, use a clean optimized CLI build
and a fresh session. Keep the same checkout throughout collection.

```sh
QVOICE_LEAD_ONLY=1 scripts/build.sh cli-optimized
vocello_marked_word_study() {
  QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls word-panel --source PRIVATE \
    --controls PROSODIC --abx ABX --timing TIMING --voices MAIN --session NEW "$@"
}
vocello_marked_word_study --step plan
vocello_marked_word_study --step collect --stage voices
vocello_marked_word_study --step collect --stage reuse
vocello_marked_word_study --step measure
vocello_marked_word_study --step report
```

Replay only the final command using the original arguments. For an
interruption after all render receipts exist but before the stage
analysis, use `--step score --stage STAGE`. Keep failed attempts and
refusals. Never change a seed or substitute a new reference to fill a gap.

Choose eight forms per language with at least eight recorded speakers
supporting each sentence label. Keep two different labels for each
form. Exclude earlier script pool and reserved text overlaps. Fix the
same seed within a contrast across Built-in, Design and both same-language
Clone routes. Alternate two Design briefs and the corresponding synthetic
references. Use one Built-in voice per language. Count distinct waveforms.

Score words separately. Measure the local contrast on each available
interval with the same timing and speaker votes as the natural controls.
On the selected natural controls check the two readings within each
speaker, separating missing recordings and labels that differ from
the requested contrast. The evaluator never sees that speaker in its
own labeled comparisons.
For generated pairs require both recognizers to reproduce both complete
scripts. Keep one-sided and inconclusive responses in the counts. A
consensus label is one reference for the requested form. No result
certifies a pronunciation or applies to unmarked everyday speech.

#### Check the recognizers on the same natural sentences

If exact transcription makes a contrast unavailable, inspect the
same words on the original public recordings. Reuse the shell function
and completed session above. Only the first command runs the local
recognizers on any missing controls. For replay use only the second.

```sh
vocello_marked_word_study --step report --text-session CHECK --recognize-controls
vocello_marked_word_study --step report --text-session CHECK
```

This optional follow-up compares the ordered pair of normalized
transcripts from the two standard recognizers. Require both to match
their respective outputs on the same recording by at least two other
speakers. Count matches for the requested sentence, its paired alternative,
both or neither. The control's own speaker cannot contribute to either
count. Report the original exactness and large discrepancies alongside
this comparison. A recurring spelling can still be wrong. The study
does not excuse discrepancies or change eligibility.

On a completed text replay, check how often the Japanese dictionary
maps the two written prompts to identical kana. Use the same reader
on both recognizers' transcripts, with the [locked ONNX runtime](qc.md#sound-level-transcript-scoring).

```sh
vocello_marked_word_study --step report --text-session CHECK --compare-kana
```

The report separates exact script and dictionary matches. Both
recognizers must supply usable Japanese output for a kana comparison.
Keep large discrepancies visible even when spellings converge. Count
pairs within the same speaker or generation path. Check the two
acoustic preferences separately. Dictionary conversion cannot resolve
pitch accent, prove that a word was spoken or validate a homophone.

For each generated take, also report complete 20 ms frame levels
at −60, −50 and −40 dBFS. Compare the longest quiet interval with
the earlier [single addition](#locate-a-possible-addition),
[repeated script and repeated text](#separate-repeated-words-from-repeated-audio)
checks. Activity is not a speech label. These checks cannot justify
cutting audio or overriding Fast QC.

#### Check Japanese reading length on other sentences

For a completed short-reference panel and marked word panel, run
the separate `diagnostics.japanese-reading` study on the Mac. It
requires the verified local controls, both recognition environments,
the Japanese reader, and a clean optimized CLI for collection. Use
the recording source and license from [the FLEURS comparison](#characterize-japanese-and-russian-controls).
Only the text goes into generation. The public audio stays in the
recorded comparison. Both Clone paths use verified synthetic voices.

```sh
vocello_japanese_reading() {
  QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls ja-reading \
    --source PRIVATE --short SHORT --controls PROSODIC \
    --marked MARKED --session NEW "$@"
}
vocello_japanese_reading --step plan
vocello_japanese_reading --step collect
vocello_japanese_reading --step report
```

Choose 12 fresh sentences, four with 11–19 normalized characters
and eight with 20–28. The order comes from hashes of the group and
recording IDs. Exclude earlier groups, the script pool, reserved text
and previous manifests. The two recordings per script have distinct
files. The source does not identify speakers. Compare written agreement
with kana after dictionary conversion on Japanese transcripts. Track
missing or mixed readings. Every script has one Built-in, one Design
and two Clone requests with the same seed. Count the script once in
the cross-route summary.

A reading must exceed the longer of its two controls by **both** one
second and 50% to trigger the elapsed-time comparison. Check active
time independently at −50 dBFS and at −60 and −40 for sensitivity.
These measures count complete 20 ms bins. Activity includes sustained
noise, so high activity alone cannot establish that words were repeated.

Keep the 16 earlier Built-in word probes separate, with their original
six-second limit. Repeat the original requests and compare waveforms.
Then repeat all 28 Built-in cases identically and measure independent seed variation
before the optional diagnostic. If the report permits it, test the
registered trailing-text switch once on all 28 requests. The trace
must account for every row removed from the initial prompt. The
production model and its defaults remain unchanged.

```sh
vocello_japanese_reading --step trial
vocello_japanese_reading --step compare
```

Replay only `report` or, after the trial, `compare` with the original
session names. Check each recorded run separately with `qc report`
and `qc gate`. Neither route can approve a production change.

Add `--relative-time` to `report` or `compare` to check the effect
of recording level using saved audio and two phone tracks. This
optional replay compares each fresh take to the mean of its two
recordings for elapsed time, the span between the earliest and
latest phone boundaries, and activity within 25 dB of that file’s
median level in phone-supported frames. A missing track excludes the
whole comparison for that script and route. For each long Built-in
take, examine the original Fast QC and written-file decisions, the
time spent above each level with zero, one or two supporting tracks,
and evidence of repetition or an unexplained interval. An interval
that lowers phone edit distance need not contain spoken words. None
of these exploratory measurements can authorize trimming the file.

### Test the language label in Japanese Voice Design

This is a diagnostic for the exact 12 Design inputs above. It tests
whether adding the language name at the beginning of the two English
briefs helps the model read Japanese. Keep the Japanese text, explicit
language selection, voice description and seeds otherwise identical.
First reproduce the earlier input receipts and files. Repeat the baseline,
then run alternate seeds before adding the cue on both sets. Check
wording and dictionary readings separately. Measure each model's median
speaker distance between cues against its distance between seeds.

After checking the host, workers and evaluator environments, replay
the saved evidence with this command. For a new registered collection
use a clean optimized CLI, a fresh session and `--step collect`.
Do not include this optional study in ordinary release testing.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls ja-design \
  --source voice-engineering-dec16-01 --parent dec16-ja-fresh-01 \
  --session dec16-design-cue-02 --step report
```

The `pairedReadings` section recomputes each recognizer’s mean
bounded character error on the same scripts within a seed set.
Refused or unassessed takes stay visible in the original results
and cannot change one side’s denominator. The `neverExact` list
contains scripts assessed in all four conditions with no exact
two-recognizer match. Positions start at one within the Design
requests. Compare exact text and dictionary readings on both public
recordings before attributing a recurring mismatch to synthesis.
This extra view leaves the saved decision intact.

Read the four original QC gates separately. Neither dictionary agreement
nor similarity to another synthetic reading can establish pronunciation,
pitch accent or subjective fidelity to the brief.

### Look for pitch falls inside Japanese words

The [UniDic accent field](https://github.com/polm/unidic-py)
offers possible accent positions. Use only common nouns with a single
entry, away from adjacent nouns and affixes. Group contracted sounds,
count special timing units and skip boundaries without two separate
vowel anchors. Use the locked dictionary locally and require the cached
katakana reading to match. The 160 development and 160 check readings
stay separate. The generated sample counts a script and PCM once.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs DONE --voices MAIN --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs DONE --voices MAIN --session NEW
```

Both phoneme decoders must match the adjacent vowel positions on every
best alignment, with centers within 60 ms between tracks. Require three
supported pitch samples in each five-frame window. Compare the fall at
dictionary positions against other internal boundaries. Check the same
vowel pair and position, fresh readings and time shifts of 120 ms.
Missing comparisons stay unassessed. An area under the curve of 0.5 is
chance ordering. Count the readings and boundaries separately.

These are dictionary hypotheses. A [study of Japanese accent](https://doi.org/10.1250/ast.e26.42)
also finds cues in the following phrase. Regional variation, word
combinations, focus and devoicing can change the result. This test
cannot establish pitch-accent accuracy or naturalness.

#### Repeat the Japanese check on additional readings

Use the same pinned public archives and an existing FLEURS session.
Skip the original 160 distinct texts per split. Take the next 336 and
144 in the original hash order before examining their speech. Verify
separation by text, token and waveform. There are no speaker IDs.
Keep the same alignment, dictionary, voicing, pitch and timing rules.
No voice generation or transcription is required.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs CONTROLS --session NEW --additional --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs CONTROLS --session NEW --additional
```

Inspect the two splits separately, including the number of usable marked
falls and the early and late controls. The sensitivity calculation
resamples eligible passages with replacement, keeping their positions
together. Some speakers may recur. It cannot estimate uncertainty across
speakers or establish that the accent was appropriate. Keep the first
comparison even if a later check looks better.

### Check speaker identification and rejection

Use one completed human controls run with known speaker groups. If some
embeddings are missing, substitute `--fill-missing` for `--record` on
the first command. This runs only the speaker evaluator on the selected
public controls. It preserves the original run and records the new
measurements separately. Both commands below read existing local results.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --session NEW
```

Keep families in their original halves. Exclude IDs with more than one
language, duplicate normalized scripts and families without two recordings.
Choose an enrollment and an unseen script in a fixed order. Compare each
query to its enrollment and eight other speakers from the same language
and half. Remove the enrollment to test what happens when the right
speaker is absent. Withhold a result when any required embedding is missing.
Repeat for the four-second window nearest the center of each clip.

Report rank separately from absolute rejection. For each duration, use at
least 100 calibration probes to set a strict boundary with at most 5% false
accepts among the eight-rival trials. Report errors on the other speakers.
Rivals recur across trials. The development target does not guarantee a
population error rate. These speaker IDs, recordings and boundaries have
no authority over product takes, cross-language similarity or perception.
FLEURS lacks the speaker identities needed for this check.

Test whether a high error count depends on the choice of recording or
the number of alternatives. Use the same controls run and speaker
session. This replays the complete original comparison. It uses no new
models. Omit `--record` on replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --gallery-from SPEAKERS --session NEW --record
```

For each query, take all available same-language rivals in its split.
Compute the exact chance of a wrong acceptance for one, two, four or
eight uniformly selected rivals without replacement. Average over
queries. Repeat with the enrollment and query roles exchanged. Use
the original calibration thresholds throughout. For the duration
comparison keep only queries and enrollments with a complete four-second
window and at least eight eligible alternatives. Compare full recordings
on those queries before and after restricting the rivals. Compare the
center windows using those same rivals. The results describe this
sample. Duration, language, corpus and recording conditions can covary.
Do not use these observations to fit another threshold.

With a verified speaker session, test temporary speaker changes on
anonymous controls. Use the same controls run. These private edits
serve only to measure how the score responds. Do not play or distribute them.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --changes-from SPEAKERS --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --changes-from SPEAKERS --session NEW
```

Require four seconds for enrollment and ten for the independent query.
Use eight eligible check families per language in a stable order. The next
family supplies a different speaker of the same language. A language with
too few families has no result. Compare an unchanged ten-second center
with one-, two- and four-second interventions. Rotate the halves of each
insert, smooth the three cuts and level-match when possible. The control
uses the same speaker. The alternative uses the other speaker. Quiet
interventions and incomplete comparisons count as unavailable.

Report whole, centered and worst four-second results separately. Test
both rejection at the original calibration boundary and whether the
other speaker is closer. Pick the worst window by its score against the
target alone. The centered probe knows the location. The worst probe
searches seven windows without adjusting its threshold. Neither error
rate estimates quality on generated speech. Participants recur and words
may differ. This experiment cannot identify anyone or qualify Clone.

To test one-second changes, repeat both commands with `--short-windows`
and a fresh session. This uses the next eight eligible families per language,
with the same four-second enrollments for every comparison. Each edit
produces a ten-second file and thirteen one-second crops. Keep only pairs
with every view in both arms. Compare the known center, a half-second
timing error on either side and two searches at seven equally spaced
centers. A third search uses six intervening centers. Count a unique
minimum as localized at the true center or either nearest center for the
offset search. Keep location ties separate. The descriptive AUC counts
all same-edit versus different-edit target score orderings with half
credit for ties. Compare it with the paired drops and forced choice
against the known rival. No cutoff transfers to the shorter windows.

#### Test same-language speaker normalization

Use the same original and reversed assignments when testing the effect
of changing how scores are compared. The optional comparison needs only
the verified whole-recording embeddings from the original speaker study
above. Omit `--record` after the first check.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run CONTROLS --normalize-from ORIGINAL --session NEW --record
```

Choose 12 calibration speakers in the same language by stable hash.
Exclude the target and all eight alternatives. Keep each comparison
speaker's first recording fixed. Compare the raw cosine, the cosine
minus the average of the two background means and
[symmetric normalization](https://www.isca-archive.org/interspeech_2017/matejka17_interspeech.html).
The last averages the two standardized scores against the same group.
If there are too few speakers or either background has negligible
variation, leave the trial out of all three comparisons.

For each measure, set a common boundary across languages using the
strongest of eight incorrect scores per calibration query. Require a
strict excess over the cutoff allowing at most 0%, 1% or 5% of those
scores above it. Keep the original boundaries for the reversed trial.
Inspect both new and resolved wrong accepts and missed target voices.
These are repeated, previously examined public data. No boundary
applies to a generated or personal voice.

#### Compare a second local verifier

This optional comparison replays the approved public controls, the
synthetic panels below and the repeated Korean references. It has no
arbitrary file input. It does not access personal voices, listeners,
the model hub or any online judge. Never train on these recordings.

Use an authorized local copy of WeSpeaker's
[VoxCeleb ResNet34-LM](https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM/tree/f0c48c298fd835726c27956a5d617bad7115627e)
(the model card lists CC BY 4.0). The file belongs at
`build/private/qc/PRIVATE/wespeaker/voxceleb_resnet34_LM.onnx`.
The runner verifies its exact size and SHA-256. It needs the existing
locked Torch and ONNX environments. No download or install occurs.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls verifier --source PRIVATE --run CONTROLS \
  --speakers ORIGINAL --main MAIN --short SHORT --crossed CROSSED --repeated REPEATED \
  --pitch PITCH --combined COMBINED --session NEW --measure
```

Omit `--measure` to reproduce the comparison with saved vectors. A new
collection uses a new session. Run only with the Mac free. Check the
private parent plans and exact inputs before any measurement. The
[WeSpeaker front end](https://github.com/wenet-e2e/wespeaker/blob/master/wespeaker/cli/speaker.py)
uses unnormalized PCM, 16 kHz mono, 80 Kaldi filterbanks, 25 ms Hamming
frames at 10 ms, no dither and per-recording mean subtraction. The
[ONNX export](https://github.com/wenet-e2e/wespeaker/blob/master/wespeaker/bin/export_onnx.py)
returns 256 values. Features pass through an anonymous temporary file.
Keep vectors in the ignored study directory with the input, model,
implementation and runtime digests.

Use identical enrollment and query assignments for both models. Test
each and an equal mean of the cosine scores. Derive each boundary only
from the original development speakers. A fourth comparison requires
both models to select the same unique winner above their respective
boundaries. Count ties separately and retain the original cutoffs for
reversed assignments. The public check already exposed false accepts.
It cannot qualify a new scoring rule.

For synthetic requests, retain every planned rival and compare rankings
and changes within each model. Compare two Clone routes only on the same
reference. Track the words separately even when both scores improve.

To check the effect of rival selection, rerun the verified comparison
with `--all-rivals-session SETS --record`, omitting `--measure`. Drop
`--record` for replay. The calculation counts every same-language set
of one, two, four and eight other speakers with equal probability. A
unique rival must beat every other selected rival. Under agreement it
must do so on both scores. When the actual speaker is present the
rival must also beat them. Ties abstain. Average by query to avoid
overweighting languages with many possible subsets.

To test whether a higher cutoff alone has the same effect as agreement,
align the three individual score rules to the agreement rule’s expected
false acceptance rate on development sets of eight. Freeze these
boundaries for both evaluation directions. The same recordings and
speakers recur. This is a sensitivity check with no independent
confirmation, new human labels or runtime effect.
For complete Design groups, compare phrasing order with pitch and pace
changes. A requested profile describes a voice without identifying a person.
No result certifies naturalness, a particular speaker or accent.

## Synthetic controls on the optimized CLI

### Compare the three shipping voice paths in development

This one-time local study requires a clean checkpoint, a quiet Mac with no
workers, all three catalog models, the pinned private synthetic brief set and
the locked evaluators. It excludes personal voices, confirmation samples
and the prospective draw. Use only the existing calibration script pool. A
fresh checkout alone cannot recreate the private brief set.

```sh
QVOICE_LEAD_ONLY=1 scripts/build.sh cli-optimized
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step collect --stage references
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step collect --stage reuse
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step report --stage voices
```

Keep the plan, all attempts and any incomplete stage. Use `--step score` only
when rendering finished and no scoring files exist yet. Report rechecks earlier
stages and their measurement inputs without synthesizing. Keep every refusal,
missing reference and evaluator gap. Use a fresh session and a recorded reason
for another collection. Keep output private and clear of training.

For each delivered control, replay the target text normalization and
check the exact input digests. Include the unmodified reference bytes,
the trimmed reference script when supplied, Design punctuation removal
and the current English diction rule. Check the model ID, selection,
conditioning route and seed. Report any change of resolved language on
Auto separately. These checks cover the fixed free-form controls only.

1. Render 60 Design references with two profiles and three scripts in each
   language. Use only synthetic outputs from this session. Enrollment uses its
   own CLI library. The app's Save Take workflow needs separate UI validation.
2. Attempt 80 reuse cases. Test both same-language and cross-language Clone,
   with matched audio-only and transcript-backed conditions where possible.
   The first eligible candidate in the fixed order with dual normalized ASR
   agreement supplies the conditioning script. Record that selection bias.
   This is machine evidence only. Withhold the transcript route if none qualify.
3. Request 370 Built-in and 110 additional Design takes. Rotate speaker,
   script length and instruction. Compare neutral, explicit instruction and
   Auto. Use another script for identity ranking, require all rivals, and check
   20 fixed-seed repeats separately. Directional analyses require dual-exact
   words on both sides. Report register in semitones, elapsed pace change in
   percent, level and periodicity as proxies. Never equate a positive proxy with
   good delivery. No automatic judgment of accent authenticity or naturalness.

An optional short-reference study uses a **new** session. Add
`--short-references` to every voices command in that study. Run plan,
collect references, collect reuse, then report reuse. Stop there. The
study reserves six other short calibration scripts per profile in
Korean, Russian, Japanese, Portuguese, French and English. It keeps 48 original
target requests and adds 20 French or English targets with other-language
references. Show all 140 attempts separately. Never replace the original
missing references, change the seed or select a transcript by hand.

Read `paired` as the second condition minus the first. For Clone, compare
transcript-backed with audio-only on the same reference. For Built-in,
compare the instruction or Auto with neutral. Exact matches gained and
lost are separate from changes in speaker similarity, rank margin and
phoneme distance. Reference pitch distance is available only when both
scripts matched exactly. Missing references, unavailable scores and
refusals keep their own counts.

To follow up a one-sided pitch result, use `--pitch-panel` with the
same private briefs and a new session. This costs 380 local requests.
Use the optimized CLI at a clean checkpoint as above. Keep this separate
from the short-reference session and routine tests.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --pitch-panel --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --pitch-panel --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --pitch-panel --step report --stage voices
```

For all ten languages, request low and high pitch for each of the nine
Built-in voices and for Design. Keep the wording and seed identical
within a pair. Add plain Built-in readings and separate enrollment text.
Use two unused calibration scripts per language. Check executed target
digests and instruction differences. The plain English path can still
receive the engine's normal diction reinforcement.

Compare high minus low, high minus plain and plain minus low. Count strict
ordering only for complete triples. Report all supported estimates,
then results with dual exact words, then the subset that also outranks
the eight speaker rivals. Show changes smaller than one semitone
separately. A semitone here is a descriptive scale, not an acceptance
threshold. One seed and passage cannot certify style, quality or accent.

The report separates the two top language labels from the calibrated
wrong-language detector. It also compares each full four-second window
with the same complete bank as the whole clip. A rank change can reflect
short speech or background noise. Check the weakest interval in context.
For Clone, look for reference-only phrases supported by both recognizers
on both files. Exclude phrases in the target. The minimum is six normalized
characters in Chinese, Japanese and Korean, three words elsewhere.
Shorter fragments, paraphrases and translation can escape this check.
An overlap is a review lead, never proof that sound was copied.

#### Run a short rotation

Use this optional Mac diagnosis for a change that could affect a known
problem. It does not replace RF-57, a release check or independent
validation. It intentionally includes findings from earlier runs.
Keep the usual lead-only, build, privacy and fixed-seed rules above.

Set one rotation from 1 through 9 before generating. Use the same number
for paired runs and a new session for each. Use the next number on a
later investigation. No routine check invokes this work.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step collect --stage references
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step collect --stage reuse
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step report --stage voices
```

The rotation selects up to 118 original requests. It covers all ten
languages, the three modes, two Clone paths, and Korean sources for French
and Italian. It preserves the Japanese extension, earlier refusals and
four pitch contrasts. Each language rotates through nine Built-in voices
and five Design contrasts. Overlaps run only once. The fixed reference
must meet both recognizers' exact reading, duration and stop criteria.
Keep both missing Clone requests if it fails. Never replace a recording.

Compare the plan identity, three run records, refusals and missing inputs.
The `rotation` block keeps major word discrepancies, absent outputs and
high-minus-low semitones on supported exact pairs. Examine the matched
Clone and instruction tables separately. Direction alone cannot prove
quality. The short selection omits full speaker galleries, most scripts
and all long projects. [Replay Korean sentences](qc.md#locate-a-missing-sentence)
separately. Never infer population rates from this selection.

#### Compare two completed Mac voice studies

Use the same study and rotation number on two separate draws. For the
first comparison of a rotation, supply the three original studies.
Omit `--record` to verify a saved comparison. Both forms replay the
plan, recordings and cached results without running the models.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voice-compare --source PRIVATE --baseline EARLIER --candidate LATER --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voice-compare --source PRIVATE --baseline MAIN --short SHORT --pitch PITCH --candidate ROTATION --session OTHER --record
```

The second form assigns Korean reference draws and their Clone requests
to the short study, the fixed pitch pairs to the pitch study and the
rest to the main study before reading outcomes. These assignments
prevent choosing a favorable result when two studies share a request.

Inspect the 30 cells and both Clone routes. Zero attempts means no
coverage. Count both outcomes even if a file is missing. Compare audio
only on matching requests with the same effective conditioning, including
the selected reference, reference PCM and transcript. A regenerated WAV
can carry different file metadata. Report those differences separately.
Keep model changes and end conditions visible. Reusing a generation ID
invalidates a comparison.

Exact wording, large discrepancies and language agreement have separate
transition counts. Missing observations cannot count as improvements.
Positive differences mean a higher value on the later draw. They are
descriptive for duration, register and range in semitones, speaker
similarity, phone error and each track's peak vowel event rate.
No outcome here licenses a product change or replaces a paired screen.

### Test pitch and speed in the same Design brief

Use the same private phrases, optimized CLI and clean checkpoint.
This separate comparison has 160 requests. Use a new session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --combined-design --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --combined-design --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --combined-design --step report --stage voices
```

For each language, use two fresh calibration scripts after excluding
reserved passages and the earlier panels. Each script gets one fixed
seed, two pitch levels, two speeds and both phrase orders. Hold speed
and order fixed for the pitch comparison. Hold pitch and order fixed
for speed. Also check whether both phone decoders find more vowel events
per second. Count refusals and keep the subset with two exact readings
on both recognizers separate. The requested direction must hold on
all four comparisons within an order. For the stricter test, the
smaller effect across orders must exceed both absolute changes from
reordering alone, on every comparison. Use semitones and log duration
ratios, converting the median speed effect to percent for display.
Neither result establishes that a rendition sounds good.

### Check sensitivity to different pronunciation conventions

Use only the installed, locked eSpeak NG runtime with its
[synchronous audio callback](https://github.com/espeak-ng/espeak-ng/blob/1.52.0/src/include/espeak-ng/speak_lib.h).
No playback or product voices are created. Keep the artificial
waveforms private and out of training. The first call makes controls,
the second runs the two phone decoders and the third checks stored
waveforms, results and calculations. A completed primary panel is required.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --step report
```

The diagnostic contrasts US and British English, Latin American and
European Spanish, and Brazilian and European Portuguese. For each
language use the two accent passages from the primary panel and 18
other calibration texts. Keep the same words at two rates for each
configuration. Compare both phone sequences against both reading
paths, preserving different R sounds. Identical paths abstain.

For a passage to support the narrower comparison, both decoders must
move toward the other path at both rates, by more than the largest
shift caused by speed alone on that decoder. Check neutral against
instructed Built-in speech and compare the two Design briefs. Separate
agreement on the words from direction of movement. The dictionaries
and artificial readings share a source and can embed the same errors.
Regional models are broad proxies. They cannot establish an authentic
accent or cover the other seven languages.

Compare the same dictionaries against the stored CTC outputs with a
separate session. The original report must still reproduce. This runs
locally without new inference.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session PREVIOUS --step report --posterior-session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session PREVIOUS --step report --posterior-session NEW
```

Sum the probabilities of every frame sequence that spells each entire
broad pronunciation. Collapse raw token repeats before projecting to
broad characters. Distinct token IDs may represent the same character.
Preserve the two frame clocks and normalize each log ratio by its frame
count. Positive scores favor the second path. Equal paths, uncovered
symbols, impossible readings and over-budget comparisons abstain.
The comparison table includes only texts usable at both rates, with both
dictionaries, decoders and methods. The receipt binds the posterior bytes
read now. The original runner JSON does not attest to their digest.

#### Test both regional requests on more informative words

When the dictionaries coincide on a passage, even a faithful accent
change can be invisible. A separate optional study looks for clearer
contrasts. It excludes the previous regional controls, prior primary,
short, pitch, crossed and combined study texts, digits and reserved
scripts. In English, Portuguese and Spanish, rank the remaining calibration
texts by phone edit distance divided by the longer pronunciation. Choose
four per language **before** either phone model or the CLI runs.

Start from a clean optimized CLI. Planning generates the local dictionary
controls and fixes the scripts, instructions and seeds. Scoring requests
both regions explicitly from two Built-in speakers and Voice Design.
These 72 requests have no neutral arm. Omit the last two commands for
the cheaper decoded-only analysis.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step report
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step report --posterior-session OTHER --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step report --posterior-session OTHER
```

Keep every selected text even if its artificial control fails. The
speed contrast tests specificity on each passage. Count exact text
and paired directions separately. A direction on deliberately selected
material cannot certify an accent on arbitrary speech.

### Check the French Clone wording loss on new text

Use a completed short-reference study, a clean optimized CLI and
`diagnostics.french-clone` in `config/quality-screens.json`. Draw eight
unseen French sentences from the pinned local text source. Exclude the
published pool, the entire reserve frame and overlaps with earlier
manifests. Freeze that history before generation. Each text has two
profiles, French and Korean synthetic sources, and two Clone routes.
Use the same seed within each comparison. The source contrast also
changes the reference script and recording. The 16 pairs for a source
share eight texts and two reference recordings.

```sh
vocello_french_reading() {
  QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls reading --source PRIVATE \
    --short SHORT --session NEW "$@"
}
vocello_french_reading --step plan
vocello_french_reading --step base
vocello_french_reading --step repeat
vocello_french_reading --step noise
vocello_french_reading --step report
```

Replay only the report on an existing study. The identical repeat
must recover all 64 waveform digests, prepared inputs and outcomes.
Recheck both recognizers on the second seed set. For an optional
second opinion on a complete study, add `--verify CHECK --record`
to the report once, then omit `--record` on replay. This requires
the local speaker verifier and recognition environments. It tests
both speaker scores, the effect of an explicit French hint on both
recognizers, and aligned word and phone changes over all optimal
alignments. The hint has no access to the expected transcript. Two
Korean reference clips serve as negative controls. Count them as
two recordings even when evaluated against all eight targets.

The extra layout was temporary. To recheck the retained experiment
and both verification models without regeneration, use the archived
study names below. The last argument binds a separate verification
to these two arms. It cannot be interchanged with a base and noise check.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls reading \
  --source voice-engineering-dec16-01 --short dec16-short-01 \
  --session dec16-fr-01 --step compare --verify dec16-fr-check-01
```

At `19206e71`, traces first reproduced the original 64 outputs.
On the second pass, all 32 audio-only controls stayed identical.
The other 32 changed to the registered prefill length of reference
frames plus ten. With Korean references, exact agreement rose
from 1/16 to 9/16 and large discrepancies fell from 11 to zero.
The median paired change in speaker similarity was −0.079 against
a loss limit of 0.020. Both speaker models scored 11 of 16 pairs
lower. Keep the rejection. The Mac and iOS production path is
unchanged. See the [checkpoint](../development-progress.md#resume-now)
for results and the separate QC decisions.

### Test the pause at a French Clone reference boundary

The separate `french-boundary` study uses the original `french-clone`
panel and its repeat and noise checks. Require a reproduction of all
64 controls at the new build before adding 12,000 samples of silence
to the input of the reference codec encoder. The speaker reference,
full transcript, target and seed remain fixed. Check that the 32
audio-only takes are identical. For each transcript-backed request
require a change in the reference and prompt digests, six or seven
additional codec frames and the same increase in prompt rows. Keep
the number of target tokens fixed.

Use this replay after the host and worker checks. It includes the second
speaker verification and French-hinted recognition. Inspect the original
voice-matrix gates separately.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls reading \
  --source voice-engineering-dec16-01 --short dec16-short-01 \
  --session dec16-fr-01 --step compare --padding dec16-padding-01 \
  --verify dec16-padding-check-01
```

On a new optimized build, use the same input sessions and a fresh
`--padding` name. Start with `--step padding` and omit `--verify`.
For a successful collection, use `--step compare` with that padding
name, a fresh verification name and `--record` once. Omit `--record`
on all subsequent reads. A missing witness blocks interpretation.
The two source languages have separate wording and similarity checks.
Do not replace a requested transcript-backed voice with audio-only Clone.

### Replay the delayed French Clone text

The earlier overlay allowed the beginning of the French target to
overlap the recorded reference. The second Mac probe opened the target
on the last reference frame or after the last transcript token,
whichever came later. It used text padding for the intervening rows
and passed the remaining tokens to the decoder. Neither probe changed
the reference codes. The two layouts can have the same number of prompt
rows, so check the override value digest and the prompt digest as well.

The `french-deferred` rule uses the same 64 controls, wording criteria
and two speaker models as the padding study. Replay the saved comparison
after the host checks. The command does not regenerate any audio.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls reading \
  --source voice-engineering-dec16-01 --short dec16-short-01 \
  --session dec16-fr-01 --step compare --deferred dec16-deferred-01 \
  --verify dec16-deferred-check-01
```

The two native layout overrides were removed. The saved sessions
remain readable. Use `--deferred` only for the delayed trial. Omit it
and `--padding` to replay the original overlay with its verification.

### Compare Clone routes on fresh target passages

This optional Mac follow-up tests a wording concern after the short-reference
study. It uses only that study’s verified synthetic Korean and English voices.
For each source, both profiles must already have a usable reference matching
both recognizers. Reuse each identical recording with and without its text.
Hold the target, seed and requested profile fixed when changing sources.
The source language, source script and source recording change together.
That comparison alone cannot isolate the effect of language.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --session NEW --step collect
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --session NEW --step report
```

Use the same clean optimized CLI and host checks as the primary panel.
Planning selects three other calibration passages in each of French,
Italian, Korean and English. Exclude every script in the original panel,
the short-reference panel and the pitch panel, plus reserved text.
Collection generates and scores 96 requests. Use `--step score` only
to finish a verified render with no analysis receipt. If the QC run
already completed, this rechecks it without generating or scoring anew.
Verify reference, literal transcript, seed, normalized target, route
and language on each delivery. For the simple texts here, check the exact
target digest after native whitespace, quotation mark and NFC normalization.
Report missing pairs, both content directions and voice similarity changes
together. A source-language label from one recognizer is a diagnostic
lead. It cannot prove a switch, leak, accent or voice identity.

#### Change the recording of the same Korean script

To test a concentration of errors on one recording, freeze the crossed
study as the parent. Each Korean profile keeps its own original source
text and instructions. Six new seeds per profile give twelve synthetic
Design requests. Each has the original three French and three Italian
targets, with both Clone routes and the same target seeds. This is an
optional follow-up on development examples. Never substitute a different
recording when one is refused or fails eligibility.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step collect --stage references
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step collect --stage reuse
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step report --stage reuse
```

Require a one to thirty second recording, normal end of speech and exact
text from both recognizers for both routes. If none qualify, stop at the
reference report. Otherwise count missing pairs in the 144 requests.
Check distinct PCM and compare within each profile. Across profiles the
source script may differ. Multiple readings share the same targets and
recordings, so the request count is not an independent sample size.

#### Isolate language identification in the recognizers

Use the completed Korean replication above. This optional comparison
keeps all audio fixed. Its first command runs both installed recognizers
in separate local processes. The engines get only audio and the target
language. Check the effect against the saved unconstrained decodes.
The second command replays the private evidence without loading models.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step report --stage reuse --language-session CHECK --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step report --stage reuse --language-session CHECK
```

As a negative control, decode each eligible Korean source under each
incorrect hint. Check every reading against all three targets in the
hinted language. Separately rank the intended broad phone path among
its language peers and among all eight scripts using both saved phone
models. Path lengths and dictionary accuracy influence the ranking.
Keep missing and split preferences. A closed choice can pick the right
script even when words are badly spoken. Hinted readings stay isolated
from the scoring cache and supply no language, accuracy or identity gate.

For a separate position-by-position comparison use the same report
command with `--position-session POSITIONS` in place of `--language-session CHECK`.
Include `--record` once, then omit it for replay. This reads only the
existing word and phone results. Compare the audio-only and transcript
routes on the same source recording, seed and prompt. Keep the original
English and Korean sources distinct from the later Korean recordings.

At each intended word or broad phone, consider all alignments of minimum
edit distance. Count support only if both recognizers agree on the target
on every path. Count contrary evidence only if neither can match it.
Keep unknowns, optional French phones and missing coverage separate.
Report gains and losses independently. A recurring change must appear
on at least half the later available recordings and on both voice
profiles. Compare those positions with the first two recordings from
each source language. Neither repeated prompts nor an alternate
pronunciation establish a verified reading error.

### Check the specific reference and competing voices

Compare the primary panel with the short-reference supplement. The
first command records a new private analysis. Remove `--record` to
verify every measurement without new generation or model execution.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls rivals --source PRIVATE --voices MAIN --short SHORT --session NEW --record
```

For each output, repeat the two-profile choice with all nine Built-in
voices added as rivals in the reference language. Require the entire
gallery. Compare the whole clip and four-second windows. Separately
test whether other readings of the same brief group together across
different scripts. A brief does not guarantee a distinct speaker.

For requests shared by the two studies, keep the route, words, seed
and target model fixed. Compare each output with both recordings from
its Design profile. Compute the average of the two own-minus-alternate
similarity margins. Report the assignment and whether each output
individually favored its own recording. These comparisons share prompts
and recordings. Do not infer a reference length effect, a listening
preference or a real identity from the ranks.
