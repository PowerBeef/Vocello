---
status: active
owner: backend-and-platform
reviewed: 2026-12-17
summary: Ordered implementation steps, stop rules and regression fixtures for the optional Qwen3-TTS CustomVoice experiment on the Mac.
sourceOfTruth:
  - config/roadmap.json
  - config/quality-screens.json
  - config/qc/review-reserve-v1.json
  - config/qc/runtimes/torch.lock
  - Sources/Resources/qwenvoice_contract.json
  - Sources/VocelloCLI/CLIRuntime.swift
  - Sources/VocelloCLI/GenerateCommand.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiEncoder.swift
  - Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift
  - scripts/audio_qc_script_pool.py
  - scripts/quality_screen.py
  - scripts/build_hybrid_model.py
  - scripts/qc/review_reserve.py
  - scripts/qc/fresh_text.py
  - scripts/qc/voice_plan.py
  - scripts/qc/voice_render.py
  - scripts/qc/voice_matrix.py
  - scripts/qc/voice_measure.py
  - scripts/qc/delivery.py
  - scripts/qc/speech_cache.py
  - scripts/qwen3_reference.py
  - scripts/qwen3_supervision.py
  - scripts/qwen3_teacher.py
  - scripts/qwen3_targets.py
  - scripts/qwen3_packing.py
  - scripts/qwen3_export.py
  - scripts/qwen3_transfer.py
---
# Implement the Qwen3 fine-tuning decision

**Deliver one decision.** Would changing the Built-in weights improve
pitch instructions on unseen text enough to justify more work, after
protecting wording, speaker and delivery and testing a simpler change?
A supported **no** ends the experiment successfully. The strongest
positive result here is a recommendation for wider validation.
[Decision criteria and limits](qwen3-fine-tuning-decision.md) apply throughout.

## Continue in this conversation

**Closed at the source check on December 17.** See the
[decision](qwen3-fine-tuning-decision.md). The following steps apply if
new evidence meets the reopening condition.

Read the [current checkpoint](../development-progress.md#resume-now).
Use the most recent verified step and its next action. Changing reasoning
effort does not invalidate evidence. Read the current numbered step and
the checks it links to. Follow the numbers in order until a stop condition.
Do not restart the model research, redownload weights, run all QC lanes
or request the iPhone.

| Step | Work | Required result |
| --- | --- | --- |
| [1](#1-decide-whether-the-training-data-exists) | Review sources only | Verified supply for 90 combinations or stop |
| [2](#2-qualify-independent-evaluation-inputs) | Separate inputs | Eligible pools for 110 scripts and a frozen speaker gallery |
| [3](#3-build-the-experiment-plan-and-its-tests) | Implement the validator | A deterministic plan that rejects invalid inputs |
| [4](#4-build-the-measurements-before-the-generator) | Verify scoring | Independent controls and explicit abstentions |
| [5](#5-make-private-mac-comparisons-possible) | Isolate the test packages | Verified CLI and per-take model identity |
| [6](#6-run-only-the-development-comparison) | Compare unchanged options | Reproducible weakness after a simpler fix or stop |
| [7](#7-freeze-the-decision-before-fitting) | Check statistical feasibility | Frozen decision test and approval or stop |
| [8](#8-prepare-permitted-speech-and-check-labels) | Prepare targets | Correct conditioning, labels and masking |
| [9](#9-fit-one-adapter-with-a-verified-resume-point) | Fit once | One scheduled checkpoint or stop |
| [10](#10-prove-that-the-update-survives-packing) | Verify export | One immutable package or stop |
| [11](#11-run-confirmation-once) | Test new scripts | Complete comparison or preserved stopping evidence |
| [12](#12-record-the-decision-and-stop) | Close | Explicit decision and reopening condition |

**Comparison key.** A is the installed model. P uses A with the proposed
instructions. C is the unchanged export. F is the fine-tuned export.
B and E are the original and adapted BF16 parents used to check the
conversion. D is a separate higher-precision investigation only if
evidence points to packing. See the [comparison table](qwen3-fine-tuning-decision.md#4-decide-on-the-model-users-would-actually-run).

**Existing evidence.** Keep `voice-engineering-dec16-01` (parents and
private briefs), `dec16-export-01` (unchanged export), `dec16-teacher-02`
through `05` and `dec16-factors-02` through `05` (synthetic checks),
`dec16-register-01` (pitch) and `dec16-voices-02` (three modes).
Preserve the originals and failures. Recheck digests when consumed.
Old runs support investigation and control selection. Never import their
scores into a fresh comparison. Leave the Korean selection study independent.

**After each step**, record the last verified output, what remains,
the remaining budget and exactly one next step. A failed prerequisite
leads to step 12. The [operating rules](#operating-rules-for-every-step)
apply at every step. No training command exists yet.

## 1. Decide whether the training data exists

**Do this first, with no implementation work.** Use the existing
[model sources and inventory](qwen3-fine-tuning-decision.md#obstacles-to-resolve-in-order).
Allow one hour maximum. Stop earlier if the answer is clear.

1. In the first 10 minutes, list existing documented sources of speech
   for the exact CustomVoice identities. Read the supplier's documentation
   and any already-approved private source records. The pinned checkpoint
   contains weights and configuration. The public QC corpora, enrollment
   takes, evaluation texts, user voices and product exports are excluded.
2. Allow 20 minutes to identify who supplied each speaker match, which
   rights cover the text, performance, training and intended derived
   distribution, whether local processing is permitted, and any cost,
   expiry, withdrawal or deletion terms. Unknowns cannot qualify. Record
   a pointer to the evidence privately. Never infer consent from vocal
   similarity, a model license or a demonstration. No outreach or downloads.
3. Allow 20 minutes to cross the nine speaker IDs in the [pinned config](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/blob/0c0e3051f131929182e2c023b9537f8b1c68adfe/config.json)
   with the ten languages in `qc.store.LANGUAGES`. Per cell record
   targeted, general and separate validation counts, duration, independent
   text families and unresolved rights. Unknown counts stay unknown.
   Price the proposed five targeted and five general training clips per
   cell plus separate validation. For planning, allow one additional
   targeted and one general clip per cell for validation (900 training
   plus 180 validation clips). These counts size the pilot. Keep all 90
   cells, even empty ones. Record verified supply and shortfalls separately.
4. In the final 10 minutes issue one decision. **No qualifying source**
   means go straight to [step 12](#12-record-the-decision-and-stop).
   Name the missing supply or permission that would reopen it. **Credible
   supply requiring acquisition** means stop for that specific approval.
   **Verified local supply** means proceed to input validation. A claim
   of possible availability cannot start training.

For the private inventory, use one row per source, numeric speaker ID
and language. Record the evidence ID, rights status, counts by role,
valid seconds, distinct families and sessions, incremental cost and
blocking reason. Keep a separate table of the 90 required cells.
Deduplicate performances before totaling across sources. An unknown
count is different from a verified zero. For example, documentation
covering eight voices in every language still leaves ten missing cells.
If no eligible source exists, record zero **verified** cells and the
reason once. No empty dataset, downloader or code change is needed.

A failed source check ends this supervised CustomVoice route. Keep
the shipped weights. Do not substitute Voice Design, Base, synthetic
teacher voices, a different task or another round of QC tooling.

## 2. Qualify independent evaluation inputs

1. Create separate private records for training speech, held-out
   validation speech, development scripts, sealed confirmation scripts
   and speaker enrollment. Use opaque IDs. Record source, permission,
   text family and translation group, recording session, normalized text
   hash, file and decoded PCM hashes, speaker, language and role. Keep
   transformations linked to their originals. Check permissions again
   before fitting and retaining derivatives.
2. Split **before** resampling, clipping, augmentation or tokenization.
   Group all readings of related text, translations, restored copies and
   teacher derivatives. Exclude cross-split matches by provenance,
   normalized text, containment, near-duplicate spans, audio fingerprints
   and overlapping source intervals. Investigate unresolved neighbors
   privately. Preserve the nine target identities across splits. Hold
   out sessions, content and performances.
   For the proposed mix use speaker and language indices from step 3.
   For even index sums budget three high and two low training examples,
   plus a low validation example. Reverse this for odd sums. This gives
   225 high and 225 low training clips, 45 of each in validation and
   450 general training and 90 general validation clips. Preserve both
   neutral and instructed general material. Do not relabel a performance
   to fill a quota.
3. For evaluation text, use the exclusion rules in `qc.review_reserve`
   and `qc.fresh_text`. Exclude the whole AQ-02 pool, protected prefix,
   legacy material, every historical exposure and trial inputs from other
   roles. Include refusals and unrendered planned text in the trial's
   exclusion record. Check across languages and against training.
   Verify later exposures before unsealing. Exempt only exact authorized
   receipts for earlier arms of this same block. An unrelated use or
   a missing historical manifest invalidates the draw. Never silently
   replace the line.
4. Plan **11 independent scripts per language**, two for development and
   nine for confirmation. Use the configured length windows in
   `audio_qc_script_pool.LENGTH_WINDOWS`. Do a count-only check first.
   The existing Chinese source has no remaining rows after protection.
   Obtain separately authored or otherwise permitted evaluation-only
   Chinese text. Require at least 11 disjoint eligible lines, 12–40
   normalized Chinese characters each under the current window, simple
   punctuation and unambiguous readings. Reject mixed languages, proper
   names, numbers, spoken instruction cues and duplicates. Run the same
   exclusions on new sources. Freeze the source digest and deterministic
   selection order before scoring. If any language falls short, stop.
   Never draw from the 144 reserved texts or shrink the language list.
5. Validate the existing `second` enrollment recordings from
   `dec16-register-01` against their original receipts, expected ID,
   language, EOS, PCM, usable voiced duration and speaker vectors. Use
   one fixed gallery of nine speakers per language across all arms.
   Check retrieval on disjoint controls with each target present and
   removed. Dual transcript agreement alone neither proves nor disproves
   identity. Exclude questionable anchors from deciding identity. An
   incomplete gallery blocks the trial pending a qualified replacement
   set frozen before comparison. Keep enrollment outside training.

**Output.** A private eligibility inventory, counts for 90 voice-language
cells, enough disjoint families for 110 scripts and 90 verified enrollment
records. Check counts only. Draw and seal scripts once the protocol is
committed in step 6. No evaluation script, recording or individually
identifying record enters Git.

## 3. Build the experiment plan and its tests

**Everything named `qwen3_trial*` below is proposed code.** No trial
command exists today. Implement only the reached step. Add a narrow
offline entry point in `scripts/qwen3_trial.py`. Keep the private inputs
and study state in `build/private/qc/qwen3-trial/<id>/`. Keep the
source-controlled study definitions under a dedicated `trials` key
in `config/quality-screens.json` with a strict loader in the new module.
The existing `quality_screen.load_screen` reads `screens`. Keep the
trial outside its generic dispatch. Register both the development and
confirmation comparisons before their respective sample changes.
Keep existing rules and `scripts/qwen3_supervision.py` unchanged.

### Proposed stage interface

Validate the study ID with `qc.multimodal.validate_session_name`.
Add one operation at a time. Require an explicit operation, study ID
and applicable phase or arm. Resolve inputs from private records. Keep
speech, text and credentials out of public output.

| Future operation | Reads | Private output |
| --- | --- | --- |
| `validate`, then `plan` | Source, permission and exposure inventory, registered protocol | `splits.json`, `plan.json`, sealed confirmation digest |
| `calibrate` | Disjoint measurement controls | `controls.json` with thresholds, support and failures |
| `render`, then `score` | Frozen plan, phase, arm, build and package proofs | Per-arm attempts, outcome receipts, take manifest, QC run ID and measurements |
| `compare` | Complete development arms and controls | `development.json` with stop reason or retained comparators |
| `power` | Development evidence and planned decision rule | `feasibility.json` with scenario counts and rule digest |
| `encode`, then `audit` | Approved training and validation rows only | Codes, lengths, input hashes and `audit.json` |
| `fit`, then `export` | Passed audit, limits, parent and unchanged export | Update checkpoints, `fit.json`, private package and `export.json` |
| `decide` | Required receipts through the last reached step | `decision.json`, including early stops |
| `replay` | A completed stage and its dependencies | Recomputed aggregate comparison only, no inference or overwrite |

Record phase (`development` or `confirmation`), arm, block, delivery,
attempt ID, seed, intended input digest and expected package for each
slot. Keep observed metadata separate. A refusal cannot supply missing
PCM and an unattempted slot cannot become a refusal. Give each receipt
a schema version, operation, study ID, input hashes, source identity,
completion status and output hashes. Recompute hashes from files.
Reject missing, unexpected or stale dependencies before loading weights.
A step 1 stop can be recorded manually without building any of this.

### Build order

1. Add pure validation and plan construction in
   `scripts/qc/qwen3_trial_plan.py`. Start with artificial IDs and arrays.
   Validate schema, finite numbers, language, speaker ID, split, eligibility
   and complete counts. Reject duplicate keys, empty digests, path escapes,
   symlinks, missing rows and reused study IDs. Recompute digests from
   original inputs. Use the existing canonical JSON and atomic file helpers.
   Test parser rejection before importing Torch or native dependencies.
2. Build one block per script. Use the ten languages in `qc.store` order
   and the nine canonical names sorted by their numeric speaker IDs.
   For zero-based language index `i`, select development speakers
   `(2*i) mod 9` and `(2*i+1) mod 9`. Assign the nine distinct
   confirmation scripts in frozen order, one per speaker. Never infer
   speaker indices from display order or change the speaker after a failure.
3. Each block contains high, plain and low delivery with one identical
   spoken target. Set an explicit language. Use the original two private
   instructions and one frozen pair of equivalent rewrites. Change only
   the instruction in the rewrite arm. Plain keeps the same effective
   conditioning in all unchanged-weight arms, including normal English
   reinforcement. Verify actual digests after host normalization.
4. Call `quality_screen.take_seed` with the proposed version 1 names
   `qwen3-register-development` and `qwen3-register-confirmation`.
   Use `<language>-<speaker>` in lowercase as the block ID.
   Exclude arm and delivery from the block ID.
   Seed set 1 is shared by all arms except the alternate-seed control
   (set 2). Reject accidental collisions across distinct blocks or sets.
   Use exact integers internally and decimal strings across receipt
   boundaries. Never round-trip seeds through floating point. Every
   attempt has its own ID, even for identical PCM.
5. Bind each stage to the plan and predecessor digests, clean commit,
   executable and shader hashes, parent and package hashes, settings,
   runner identities, actual command options and elapsed budget. Register
   the stage and write its final receipt only after validation. Keep raw
   inputs private. A stage may consume only a verified predecessor.
6. Exercise an entire fictitious study from inventory to decision with
   fake manifests and numeric arrays as the steps become available.
   Include a complete success, a data stop and an invalid comparison.
   Python fixtures must work without private data, Xcode, model weights,
   an accelerator or a network connection.

| Fixture for `scripts/tests/test_qwen3_trial_plan.py` | Required outcome |
| --- | --- |
| Valid plan | 20 development and 90 confirmation blocks, all nine voices in development, 60 and 270 attempts per arm |
| `chinese-aiden`, development seed sets 1 and 2 | `8757603727106934075` and `8213814878144360791` |
| `chinese-aiden`, confirmation seed sets 1 and 2 | `4698864401729568102` and `8444864616216384611`. All 220 block and seed-set combinations are distinct. |
| Two variant spellings of a target, translated sibling, excerpt of an earlier file, repeated PCM with new WAV metadata | Exclude across splits |
| Missing Chinese text, one speaker repeated instead of another, held-out item exposed after freeze | Refuse before generation |
| Different seeds for high and low, wrong direction, changed spoken target, plain instruction modified in the rewrite | Reject the plan or invalidate the executed comparison |
| Reordered JSON keys, reordered inputs, duplicate ID, NaN | Canonical object keys reproduce. Frozen list order is significant. Reject invalid fields. |

## 4. Build the measurements before the generator

Use synthetic fixtures in `scripts/tests/test_qwen3_trial_score.py`
first. Implement a pure scorer in `scripts/qc/qwen3_trial_score.py`.
It reads a frozen plan and verified receipts. It cannot synthesize,
select a checkpoint, impute a transcript or change QC thresholds.

1. Keep all planned rows. Distinguish a product refusal, an execution
   error, an unavailable measurement and a completed observation.
   Require actual EOS and both normalized ASR results on each requested
   high and low reading. Use each recognizer's own substitutions,
   insertions and deletions. Preserve acceptable reading variants and
   phoneme evidence separately. Never choose the better recognizer.
2. Follow `voice_measure._pitch`, `delivery.supported_pitch` and
   `delivery.subharmonics`. Keep frame times, voiced coverage, octave
   flags and both trackers. The existing supported track already uses
   the waveform witness. Report the two-tracker direction before that
   filter and the waveform periodicity direction separately. Never
   count their intersection as a third independent vote. Compare
   median F0 in semitones on valid frames. Abstain below 50 supported
   frames or 15% coverage, on truncation or on invalid timing.
3. Start with the [existing pitch controls](voice-controls.md#check-the-pitch-instruments).
   Before development, test unchanged audio, gain-only, known positive
   and negative shifts, silence, noise, weak fundamentals and octave
   jumps on disjoint controls. For each direction estimator freeze a
   tolerance equal to the larger of the 95th percentiles of absolute
   gain-only drift and known-shift error. Use nearest ranks. Validate
   on separate controls. Missing calibration, a direction reversal on
   a clean shift, systematic false voicing or tolerance as large as the
   test shift blocks use. Retain unsupported cases and false accept rates.
   [Pitch analysis limitations](https://praat.org/manual/how_to_choose_a_pitch_analysis_method.html)
   explain why octave and unvoiced cases matter.
4. Compute success on **every planned block**. Both high and low must
   deliver, end normally and match both transcripts. High minus low must
   exceed the frozen tolerances in the supported, tracker-only and
   waveform readings. Keep plain as a guard against a collapsed neutral
   voice. Report high-minus-plain, plain-minus-low and all three in
   order separately. Report direction on the subset with matched words
   in both arms to expose a transcription-only improvement.
5. Follow the [speaker rejection controls](voice-controls.md#check-speaker-identification-and-rejection).
   Record speaker similarity to the fixed anchor, rank and margin versus
   eight rivals, targeted rejection with the target absent, short-window
   drift where supported, both phone tracks, voiced pace, local vowel
   density, pause count and placement, duration, language, end behavior,
   Fast QC and marking. Compare like words and positions. Missing windows
   on short audio cannot establish speaker stability. Keep word stress,
   accent and lexical tone distinct from register.

Use disjoint controls to set the development tolerances, minimum support
and [hard stops](#guardrails-and-feasibility) before seeing A or P.
Preserve raw precision for all comparisons. Round only for display.
Missing calibration for a required decision stops the study. Step 7
checks the feasibility of the final test before spending on training.

| Block outcome, applied in order | Treatment |
| --- | --- |
| Stale scorer, operational failure, invalid model receipt or changed inputs | Invalid comparison. Preserve the failure. |
| Refusal, confirmed abnormal end or normalized word mismatch | No success on that arm. Keep the reason. A mismatch alone cannot prove a perceived error. |
| Missing required measurement, disputed tracking direction or unusable reference | Unresolved. Compute both extreme assignments in the decision step. |
| A supported difference below or equal to tolerance | No success, even when pitch rose slightly |
| Both texts match, both deliver and all supported differences exceed their thresholds | Success, subject to separate guardrails |

Test equality at the tolerance, one frame below each support minimum,
unstable octaves, absent rivals, identical outputs for opposite instructions,
new refusals and a missing score in an otherwise perfect language. Never
let an empty comparison yield zero errors or a pass. Investigate gains
caused by a displaced pause, missing phrase, extreme register or speaker
change even when the primary measure passes.

## 5. Make private Mac comparisons possible

1. Implement an opt-in research path in `scripts/qc/qwen3_trial_render.py`
   with tests in `scripts/tests/test_qwen3_trial_render.py`. Use the
   [registered paired procedure](qc.md#paired-screens-for-a-change-that-alters-samples).
   Register a separate trial rule and validator. The stock pitch panel
   fixes earlier scripts, `voice_render.render` copies production models
   and `quality_screen.require_clean_screen` rejects a custom manifest.
   Keep all three behaviors intact. Do not pass the trial through a
   parity screen or weaken a production validation branch.
2. Use `scripts/build.sh cli-optimized` and the receipt checks in
   `voice_render.build`. Create one isolated data directory per arm.
   Follow the local file-list revision and development contract format
   in `scripts/build_hybrid_model.py`. Use private copies with independent
   writable files. Reuse the file checks and `development_contract`
   format only. The general builder can hard-link assets and symlink
   model directories. Reject both in this lane. Check free space for
   separate packages, code caches, receipts and checkpoints before
   copying. No downloads, production catalog edits or automatic fallback.
3. For C, use the unchanged `pro_custom.safetensors` from the verified
   export. Check every required file, size and SHA-256 against the
   original sources. Generate the local integrity record and development
   contract for the Speed variant. Separate the development contract
   digest from the installed integrity file digest. Validate the latter
   against the SHA-256 of the **raw manifest bytes**, as in
   `Metal4GenerationBridge.makeModelRuntimeIdentity`.
4. Pass private `--data-dir` and, for C or F, `--manifest` to the CLI.
   Use CustomVoice, Speed, explicit language, fixed seed, short-form
   generation, no playback and no inherited diagnostic overrides.
   The source ID is `pro_custom`. Check the actual CLI identity
   `pro_custom_speed`, `custom_voice`, model artifact version, integrity
   manifest digest, speech tokenizer digest, language resolution, input
   digests, seed, generation ID and terminal outcome. Read the fields
   from `GenerateCommand`. The older `voice_render._receipt` omits some.
   A 64-character string alone cannot prove the candidate was loaded.
   Recompute the expected instruction digest as in `voice_render._verify_input`.
   Include English reinforcement, even on plain takes when applicable.
   The CLI can fall back to a hash of the supplied instruction. Test
   a case where raw and effective hashes differ. Require the effective
   hash and the expected model-facing language. Check actual token IDs
   separately in the native fixture. A digest cannot certify token order.
5. Verify each produced WAV, provenance, watermark path, duration and
   PCM digest. Use independent take manifests for the trial and keep
   QC runner identities tied to the exact files. Compare only identical
   conditioning except for the registered change. Refusals may lack a
   WAV. Record their typed terminal evidence and the attempted slot.
   A process crash or missing receipt is an operational failure.
6. Reuse the scoring and replay checks in `qc.voice_matrix` and
   `qc.speech_cache`. Require verified ASR, pitch, speaker and phone
   roles. Detect stale runner identity, a cached error posing as a hit,
   missing terminal evidence and a changed reference. Keep pilot
   statistics outside Fast QC and the existing `SCORING_SOURCES`.
   A cache may supply a verified measurement of identical inputs.
   It can never supply a candidate generation.

**Tests.** A private C with identical files passes. Wrong model root,
stale completion receipt, reused generation ID, bad tokenizer, changed
file behind a matching filename, contract digest used as integrity
digest, fallback to A for F and mutated installed assets must all stop.
Verify that the ordinary parity, noise and diagnostic screens still
reject unsupported overrides.

## 6. Run only the development comparison

Commit the population, split algorithm, seed rule, primary measure,
control thresholds, development stops and instruction digests before
drawing. Verify the eligible counts again. Run the validated plan once,
write the private split manifest and seal the 90 confirmation scripts.
Expose only their count and digest to development. Use the 20 development
scripts. Follow the [host and evidence
procedure](#operating-rules-for-every-step). At a single clean checkpoint
run these five arms in order. Each has 20 blocks × 3 requests. Score
each completed arm before proceeding.

| Order | Arm | What may differ | Condition to continue |
| --- | --- | --- | --- |
| 1 | A | Installed hybrid | Complete attempt accounting and credible timing estimate |
| 2 | Repeat | New generation IDs only, same settings and seed set 1 | Every PCM digest or refusal reproduces |
| 3 | Noise | Seed set 2 only | Worst-case seed gap below ten percentage points, at most one net block out of 20 |
| 4 | C | Unchanged private export and corresponding proof of identity | Required payload bytes, PCM and refusals match A. Development metadata may differ. |
| 5 | P | One fixed, equivalent instruction rewrite on A | Plain inputs and PCM or refusal still match A |

Use `qc report` and the strict `qc gate` separately. Bind every gate
exit to its run. For an error use the input report to distinguish a
missing result from a cached error. Never interpret a successful report
command as a gate pass.

**Decision before building a trainer.** Verify that the reverse direction
recurs beyond tolerance with exact words on at least two unrelated
development texts and at least two different voices. Check token
placement, spelling, dialect, pauses and octave errors first. If a
preparation defect explains it, stop for that repair. If the problem
does not recur, close as insufficient evidence. If P corrects all
reproduced reversals without introducing another or losing a safeguard,
recommend testing P independently and close the training proposal.

If the problem remains, retain both A and P for confirmation. If P
itself hits a registered hard stop during development, record its
rejection and freeze A as the only feasible comparator **before** fitting.
An operational failure or incomplete P comparison cannot justify dropping P.
Never remove a comparator based on confirmation outcomes. If precision
is implicated, stop for a separately scoped unchanged higher-precision
test (D). Numerical code disagreements alone cannot establish the cause.

## 7. Freeze the decision before fitting

Implement `scripts/qc/qwen3_trial_decision.py` and exercise the cases
below in `scripts/tests/test_qwen3_trial_decision.py`. Register the
version, evaluator and threshold hashes, control evidence, comparators,
statistical method, costs, budgets and stops before a real update.
These are proposed pilot settings. They do not change release criteria.

### Paired calculation

1. Form a 10-language × 9-voice table for each comparator. One entry is
   one independent script family with **all** its directions and draws.
   For each cell compute candidate success minus comparator success,
   giving a win (+1), tie (0) or loss (−1). Show both transition counts.
   Use the full 90 as denominator. Never use frames, directions or seeds
   as independent examples.
2. For the conservative result assign unknown F outcomes zero and
   unknown comparator outcomes one. Reverse those assignments for the
   optimistic result. Do not impute known failures. Report both bounds.
   Invalidation or an early stop cannot produce a win.
3. Require at least nine net wins of 90 and a gain strictly above the
   absolute difference between the two A seed-set success rates. For
   each seed set, let L count successes and U count successes plus
   unresolved blocks. The largest possible seed gap is
   `max(U1 − L2, U2 − L1) / plannedBlocks`. Use integer counts for
   the comparison to avoid floating point equality errors. If the
   gap reaches the ten-point target, mark the floor inadequate. Require
   a positive direction gain among pairs with matching words on both
   arms. An empty subset is unresolved.
4. Estimate a one-sided 95% lower bound on the conservative mean by
   resampling the nine voice columns and ten language rows separately,
   each with replacement at its original size. Use the same row and
   column indices for both arms and every comparator. Retain multiplicity
   at intersections. Use 9,999 draws and the 500th smallest mean.
   Require it to exceed zero. Keep the paired differences and resampling
   weights for replay. This [crossed bootstrap](https://arxiv.org/abs/0712.1111)
   is an approximation on a small grid. Check its operating behavior
   before relying on it. A [paired sign test](https://pubmed.ncbi.nlm.nih.gov/33263202/)
   alone does not bound the size of the improvement.
5. Require **every** frozen comparison to pass. This is one
   [intersection-union decision](https://link.springer.com/article/10.1186/s12874-024-02335-x).
   Report the individual intervals as marginal. Separate simultaneous
   bounds are required for the wider preservation claim. Never select
   the favorable comparator or language after seeing results.

### Guardrails and feasibility

- Freeze hard stops for new refusals, confirmed serious omissions,
  wrong language, identity swaps, leakage, broken provenance or invalid
  audio. Treat a lone classifier warning as a lead. Disagreement on a
  potential serious event blocks expansion pending resolution.
- For each language and each voice, compare both recognizers' normalized
  edit rates separately, speaker target margin, pacing and neutral
  controls. Orient changes so positive means harm. Freeze units,
  eligibility, minimum support and a maximum meaningful loss for each
  with evidence from independent controls. Require no observed worsening
  beyond the smaller of that limit and measured seed variation.
  Missing support or an unjustified limit is unresolved. Never
  translate an uncalibrated warning into a product failure.
- Before fitting, simulate at least 10,000 artificial campaigns per
  scenario using the planned paired rule. Include no gain against
  either comparator and a gain against just one, in both directions.
  Also test a true 20-point gain against both, repeated speakers, shared
  language effects, observed seed drift, missingness, losses and early stops.
  Preserve the joint outcomes of all arms per block. Test concentration
  in one voice or language and a benefit caused only by easier transcripts.
  Record the assumptions, seeds and uncertainty. Require at least 80%
  joint power under the prespecified plausible gain scenarios and
  at most 5% false advancement in each null scenario. Use the lower
  endpoint of a 95% Wilson interval for power and the upper endpoint
  for false advancement. If the assumptions cannot be supported or
  uncertainty crosses a limit, stop at the cap.
- Freeze the recipe and **one** checkpoint selection rule. Get explicit
  approval for the exact training data, compute location, storage and
  time ceiling. Keep added spend at zero. Approval for previously
  downloaded models or a credit balance grants no remote job or upload.

**Planning check, independent of speech.** In 10,000 simulated 90-pair
panels per row, the minimum gain and lower-bound tests alone gave the
following results. The example uses one comparator, independent synthetic
cells, no missing values, no seed noise and no other guardrails.

| Probability of a win | Probability of a loss | True net gain | Fraction advancing |
| ---: | ---: | ---: | ---: |
| 25% | 5% | 20 points | 85.45% |
| 30% | 10% | 20 points | 66.51% |
| 15% | 15% | 0 points | 0.55% |

To reproduce, use the project interpreter used for planning (NumPy 2.4.6)
and `default_rng(17122026)`. Draw 9,999 uniform multinomial speaker
count vectors of size nine, then 9,999 language count vectors of size ten.
For each draw flatten the language-by-speaker outer product in row order.
Reuse this weight matrix. In table order draw a new 10,000 × 90 array of
uniform values. Set a win below the win probability, a loss at or above
one minus the loss probability and a tie otherwise. Count panels with
total at least nine and fewer than 500 nonpositive resampled totals.
Use synthetic cases to verify implementation. Never use these simulated
percentages as the power estimate for real speech.

**Decision fixtures.** Eight net wins out of 90 miss the minimum.
Nine satisfy only the point requirement. A zero lower bound fails.
An observed ten-point gain that ties seed variation cannot advance.
Treat a missing F score as zero for the conservative calculation and
one for the optimistic calculation. If F beats A but loses to an
eligible P, it cannot advance. A serious new omission vetoes even
a perfect primary score. Reordering arms must leave the verdict intact.

## 8. Prepare permitted speech and check labels

Proceed only with the verified corpus and approval from step 7.
Implement the data reader in `scripts/qwen3_trial_data.py`. Test it
with artificial clips in `scripts/tests/test_qwen3_trial_data.py`.

1. Preserve originals. Decode once to finite mono 24 kHz PCM with a
   recorded channel and resampling policy. Reject empty, clipped,
   silent, corrupt, inconsistent or unsupported recordings. Check text
   alignment, intended speaker, requested direction, language, duplicate
   content and quality after conversion. Never silently trim, shorten,
   repair or drop a planned example. Recheck every quota after exclusions.
2. Bind the exact shared 12 Hz tokenizer and its configuration. Verify
   [encoder behavior](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py)
   against the [tokenizer config](https://huggingface.co/Qwen/Qwen3-TTS-Tokenizer-12Hz/blob/7dd38ad4e9bad454aae9cd937d0cd577604fe229/config.json).
   Keep exactly 16 valid code streams per frame. The encoder inventory
   includes 32 quantizers and the decoder mentions a 4,096-entry semantic
   table. Neither changes the allowed training data shape `[T,16]` or
   the integer range 0–2,047. Reject floats before casting, negative
   codes, transposed arrays and control tokens inside frames.
3. For local encoding, use a test-only Mac fixture modeled on
   `Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift`. Keep the
   existing symbolic test untouched. Match `Metal4Qwen3Synthesizer`'s
   encoder construction and use `Metal4MimiEncoder`. Bind sample count,
   PCM hash, effective text tokens, options, code hash and shape.
   Follow `qwen3_reference.run` for preparing under lock, releasing it
   before the repository native lane, then reacquiring and verifying
   the committed source and inputs. Never call the native lane while
   holding its lock. Use [native engineering](native-engineering.md)
   and the required read-only Swift review for any such changes.
4. Verify repeated codes and a short decode round trip on permitted
   controls before processing the rest. Compare with the matched
   reference encoder on fixed inputs where available. Investigate
   disagreements in padding, resampling, frame alignment and quantizer
   order. A round trip is lossy. Require correct lengths, finite output,
   speech preservation and repeatability, never PCM equality to the source.
5. Build the production **single-take full-text** inputs using the actual
   [host prompt path](qwen3-tts-prompting-guide.md#prompt-path-on-main).
   Check NFC, escaped controls, target slicing, optional instructions,
   English diction rules, explicit language and the correct speaker row.
   Test both Chinese dialect mappings and explicit non-Chinese hints.
   Keep Auto and trailing-text long-form checks as separate controls.
   `qwen3_dense.prompt` contains symbolic cases. It cannot tokenize a corpus.
6. Reuse `qwen3_targets.targets` with the actual prefix length P, including
   its final conditioning row, and T complete frames. For zero-based
   frame t use state `P−1+t` for the primary target and its preceding
   Talker context for the residual prediction. The input at `P+t`
   contains the completed group. Predict one codec EOS (2150) at
   `P−1+T`. Mask other positions with −100. Never put text EOS (151673)
   into the speech labels. Validate the full padded length against the
   model context and the approved memory limit before allocation.
   The current helper limits the prefix to 1–8,192 rows and each clip
   to 1–4,096 groups. Reject a boolean prefix, an oversized clip or
   a prefix and clip whose sum exceeds the runtime limit even if the
   individual lengths pass. Test the last accepted and first rejected
   sizes without allocating a full model.

The [sample trainer](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/finetuning/sft_12hz.py)
builds an embedding from a reference, changes the speaker map and writes
row 3000. Its [dataset](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/finetuning/dataset.py)
and label slicing depend on that recipe. Preserve all original speakers
and embeddings. Use explicit aligned cross-entropy. Passing prealigned
labels through another [causal shift](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/loss/loss_utils.py)
can move the first or final target. Verify the [residual inputs](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py)
against the local causal tests.

| Synthetic fixture | Exact expectation |
| --- | --- |
| 1,919 / 1,920 / 1,921 valid PCM samples | 1 / 1 / 2 groups. Use valid length before batch padding. Zero samples fail. |
| P = 3, two groups with primary codes 7 and 8 | Primary labels `[-100, -100, 7, 8, 2150]`. Residual context rows 2 and 3, 30 residual labels, none for EOS. |
| P = 2, one group with primary 0 padded to five positions | `[-100, 0, 2150, -100, -100]`. Zero is a valid code. |
| Alter only residual code 15 of a group | The same group's predictions stay fixed. Only subsequent states may change. |
| Change a later target or padding in a mixed-length batch | Earlier logits and valid losses match the isolated example within the frozen numeric tolerance. |
| Eric and Dylan with Chinese, then explicit Korean | Sichuan 2062 and Beijing 2074 respectively, then Korean 2064 for both. No speaker substitution. |

## 9. Fit one adapter with a verified resume point

1. Add `scripts/qwen3_trial_fit.py` and `scripts/tests/test_qwen3_trial_fit.py`.
   Use the verified local Torch runtime as in `qwen3_supervision.main`.
   Start from the exact unmodified BF16 parent, one model at a time.
   The existing `qwen3_teacher.Teacher` streams frozen matrices for CPU
   FP32 exercises. Treat acceleration as a separate backend requiring
   forward, loss, gradient and resume parity. Never silently move to
   another backend or precision after a memory error.
2. Use `qwen3_targets.adapters` to assert 28 Talker layers × query
   and value only. Require 56 pairs of factors, 112 trainable tensors
   and 1,605,632 parameters. Match names before wrapping. Exclude
   predictor projections, embeddings, heads, codec and speaker weights.
   Use [low-rank adaptation](https://arxiv.org/abs/2106.09685) with
   rank 8, alpha 16, scale 2, no dropout, seeded A and zero B factors.
   The factor names are separate from the experiment arm names.
3. Require identical zero-adapter logits on the deterministic fixture.
   Run `qwen3_transfer.gradient_check` on both losses with the original
   two perturbations and 3% limit. Expect zero A-factor gradients at
   initialization, active B factors and no frozen weight updates.
   Verify the restored logits. No score on these checks proves learning.
4. Freeze one recipe. Proposed defaults are seed 122026, AdamW with
   zero weight decay, learning rate 0.00001, cosine decay to one tenth
   over the planned updates and global norm clipping at 1. Use primary
   code and stop loss for fitting. Track each residual loss separately.
   The synthetic exercise's combined loss is a different objective.
5. Shuffle deterministically within recorded length and retention
   groups. Use one clip per microbatch and accumulate eight. Sum
   [cross-entropy over valid labels](https://docs.pytorch.org/docs/2.14/generated/torch.nn.CrossEntropyLoss.html)
   and normalize once by their total, including EOS. Clip once at the
   [effective batch boundary](https://docs.pytorch.org/docs/2.14/notes/amp_examples.html).
   Step optimizer and scheduler once, then clear gradients. Test unequal
   lengths, all-masked rejection, a partial batch and equivalent unsplit
   gradients. With 900 clips keep four in the last batch of each epoch.
6. Checkpoint only after a complete update. Save ordered parameter names,
   factor tensors, optimizer, schedule, RNG states, data permutation,
   cursor, epoch, step, precision, runtime, parent, recipe, split and time
   consumed. Verify the mapping before [optimizer restoration](https://docs.pytorch.org/docs/2.14/generated/torch.optim.Optimizer.load_state_dict.html).
   On the [same pinned backend](https://docs.pytorch.org/docs/2.14/notes/randomness.html),
   require the next batch, step, learning rate, losses and factors to
   reproduce an uninterrupted synthetic control. Reject partial writes,
   changed data, swapped factors, reset budgets and a changed runtime.
7. Include the first five warm and 20 timed updates in the run total.
   Forecast the remaining time with validation, checkpointing and export.
   Stop on nonfinite values, missing gradients, rising memory pressure,
   persistent loss instability, leakage, retention failure or overrun.
   Record validation at update zero as the reference. Freeze tolerances
   for the change in held-out loss and memory use in step 7. An increase
   in training loss on one longer batch cannot establish a regression.
   Compare the same held-out rows using the same valid-token denominator.
   Check held-out target and general losses at 25, then every 50 updates
   and at the end. Use the final scheduled checkpoint only. No search
   among earlier weights after a failure. Cap at two epochs, 250 updates
   and two hours, whichever comes first. A time stop before the scheduled
   finish is inconclusive. At 900 clips the schedule ends at update 226.
   Record the first 25 updates inside that total. Do not restart the
   optimizer when moving from timing to the remaining 201 updates.

## 10. Prove that the update survives packing

1. Add an isolated exporter in `scripts/qwen3_trial_export.py` with
   `scripts/tests/test_qwen3_trial_export.py`. Reuse the verified
   layout, tensor access and packing functions. Leave the unchanged
   exporter and its receipts intact. Prove a zero update still produces
   C exactly before writing a changed checkpoint.
2. For each selected matrix merge `W + (alpha/rank) × B @ A` once in
   FP32 against the original parent. Compare with the live adapter on
   held-out activations, greedy feedback, stop decisions and logits.
   Use the existing synthetic merge limit of maximum total variation
   below 0.001 for its original fixture. Validate separate production
   tolerances on controls before comparing speech.
3. Round the changed matrices once to BF16 with `qwen3_packing.compact`.
   Pack using the verified group size 64, mixed Q8/Q4 recipe and
   `away` arithmetic. BF16 ties-to-even and affine rounding are distinct.
   The 56 changed projections are Q8. Preserve every unselected tensor,
   tokenizer, all nine speaker rows, language mappings and generation
   parameters. Check the full tensor inventory and reopen the files.
4. Measure changed codes, scales and offsets, per-matrix and activation
   error, cosine and relative norms using `qwen3_transfer`. A zero norm
   makes the corresponding ratio undefined. Scales can move other values
   inside a group. Test a sub-quantization update, a changed extremum,
   a zero group, nonfinite input, overflow, transposed factors, repeated
   merge and a one-byte change to an unrelated tensor.
5. Compare B to E before and after merging, then C to F after repacking.
   Reject an erased update, changed unrelated tensor, corrupted package
   or loss of the intended effect on the frozen technical controls.
   A surviving numeric change still needs the fresh comparison below.
   Freeze the single F package digest. Do not install it in any app.

## 11. Run confirmation once

1. Check the sealed split against new exposures and the locked recipe
   and package hashes. Record the finalist digest before inspecting
   confirmation scores. Keep every confirmation arm on one clean
   optimized build. Development and confirmation are different studies.
2. Generate A, repeat and alternate seed on 90 blocks × 3 requests per
   arm. Recheck exact repeatability and the independent noise floor.
   If retained, run P next, then F. Require one distinct generation for
   every slot, including unchanged plain controls. Never choose another
   seed, take, speaker, language or checkpoint. Do not use the old
   development recordings as the baseline.
3. Count **1,080** planned attempts without P or **1,350** with P.
   Together with development this is at most 1,650. Cap total Mac
   speech generation and scoring at four hours. Forecast after the
   first batch and at each arm boundary. Account for extra controls,
   startup and failed attempts. Preserve pending slots on early stop.
4. Stop immediately on new hard failures. Inspect guardrails for each
   voice and language, including plain conditions, before reading the
   aggregate gain. Apply the locked decision once. Publish no measurements.
   Require separate private, source-bound latency and memory checks
   before recommending wider device validation. Neither packed bytes
   nor a historical process footprint measures training memory.

## 12. Record the decision and stop

Apply the following in order. Keep research outcomes separate from
RF-57, QC gate exit codes and release qualification.

| First applicable condition | Decision and action |
| --- | --- |
| Source unavailable or disallowed | Close this supervised route. Reopen only with a qualifying source. |
| Specific permission missing for an otherwise viable next step | Record the exact pending action and pause that step. |
| Broken receipt, invalid comparison or interrupted collection | Preserve evidence. Resume only as described below. Never score a partial win. |
| New hard failure or verified regression | Reject the affected candidate. Record the earliest affected stage. |
| No reproducible target or P resolves it | Keep current weights. Qualify any prompt change separately. |
| Even the optimistic comparison misses the required gain | Reject the recipe for insufficient benefit. |
| Missing evidence, inadequate power, exhausted budget, conflicting indicators or unresolved guardrail | Inconclusive. End investment at the cap and record what would change the decision. |
| All requirements pass for F against each frozen comparator | Recommend independent Built-in replication. Keep the originals active. |

Use a private receipt with step, outcome, reason, source commit, protocol
digest, input and output receipt hashes, remaining budget, counts by
arm, paired gains and losses, uncertainty, worst subgroup, unresolved
checks and one next action. Record only aggregate results and opaque
IDs in [the checkpoint](../development-progress.md#resume-now) and
update `R400-09` through `scripts/roadmap.py`. Do not open another ledger.

Only a positive outcome reaches [the separate mode and ten-language
requirements](qwen3-fine-tuning-decision.md#5-require-each-mode-to-earn-its-own-decision).
No iPhone is needed to reach this decision.

## Operating rules for every step

- Work on local `main`. Check status and existing changes before editing.
  Commit small, tested changes with `R400-09` in the subject. Follow
  [the project instructions](../../AGENTS.md) for review, regeneration,
  script routing and authorization. No unrequested push, release or cloud job.
- Keep technical development and measurement separate. On a clean
  checkpoint check the live agent list, `python3 scripts/active_workers.py status`,
  other host sessions, disk space and evaluator readiness. Only the
  confirmed sole lead may set `QVOICE_LEAD_ONLY=1`. One operation at a
  time. Follow the [Mac procedure](voice-controls.md#before-running-a-command).
  Poll the same command to completion. Never edit during a measured run.
- Follow `qc.speech_cache.locked` with the proper operation and QC lock.
  Reserve cache-only policy for pure replay. Never run generation,
  training, encoding or evaluator inference under that policy. Preserve
  distinct run IDs and reasons for retries. Store inputs, logs and
  weights privately. Never send audio to external judges.
- If interrupted, check for a live process, then verify the last complete
  receipt and all its dependencies. Follow the recovery table below.
- Preserve gate exits 0 assessed pass, 1 fail, 2 error, 3 warning and
  4 unassessed. Investigate every nonzero result. Unavailable evidence
  needed by the trial blocks advancement. Separate diagnostic coverage
  gaps stay unassessed. Automated observations cannot establish what
  listeners prefer.

| Interruption or mismatch | Recovery |
| --- | --- |
| Host command still alive | Poll the original command. Never start a competing job. |
| Plan frozen, no collection yet | Verify source, plan, inputs, holdout and remaining budget. Continue from the first absent stage. |
| All renders complete, no scores | Verify every attempt, PCM, receipt and scoring identity, then score once under the original plan. |
| Partial render, half-written file or missing dependencies | Preserve as incomplete. Use a new ID and reason for a justified rerun with the original seeds. Never splice arms. |
| Interrupted training | Restore only a verified, complete update on the same source and backend. Charge elapsed time and retain the failed attempt. |
| Model, runner, build or rule changed | Invalidate affected comparisons. Keep unrelated evidence. Re-register a new comparison if still justified. |
| Confirmation evidence seen | Never tune or select another checkpoint on these scripts. Any new selection consumes a separately authorized independent test set. |

### Existing commands

These are existing **fixture tests**. Run only the group relevant to the
change, alongside the new tests from that step. Use `scripts/dev.sh check`
before a commit and `scripts/hooks/commit_lint.sh --staged` after staging
explicit paths. Use `scripts/dev.sh regen` only when applicable.

```sh
scripts/dev.sh py scripts/tests/test_qc_review_reserve.py scripts/tests/test_qc_register_panel.py scripts/tests/test_qc_voice_matrix.py scripts/tests/test_qc_voice_receipts.py
scripts/dev.sh py scripts/tests/test_quality_screen.py scripts/tests/test_qc_delivery.py scripts/tests/test_qc_pitch.py scripts/tests/test_qc_speaker_controls.py
scripts/dev.sh py scripts/tests/test_qwen3_targets.py scripts/tests/test_qwen3_packing.py scripts/tests/test_qwen3_factors.py scripts/tests/test_build_hybrid_model.py
```

For an existing voice-matrix run replace RUN with its identifier. For
a new lane use the exact lane recorded in its receipt. These commands
inspect saved evidence without rendering or fitting.

```sh
scripts/dev.sh qc report --run RUN --summary
scripts/dev.sh qc gate --lane voice-matrix --run RUN --json
scripts/dev.sh qc report --run RUN --inputs
```
