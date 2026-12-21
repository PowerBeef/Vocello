---
status: active
owner: backend-and-platform
reviewed: 2026-12-21
summary: How to decide whether Qwen3-TTS fine-tuning merits investment, from training data eligibility through a bounded Built-in trial and independent tests for Design and Clone.
sourceOfTruth:
  - config/roadmap.json
  - config/quality-screens.json
  - Sources/Resources/qwenvoice_contract.json
  - scripts/quality_screen.py
  - scripts/qc/voice_plan.py
  - scripts/qc/register_panel.py
  - scripts/qc/voice_measure.py
  - scripts/qc/fresh_text.py
  - scripts/qc/review_reserve.py
  - scripts/qwen3_export.py
  - scripts/qwen3_targets.py
  - scripts/qwen3_supervision.py
---
# Should Vocello fine-tune Qwen3-TTS?

**Goal.** Decide whether one small update to Qwen3-TTS 1.7B CustomVoice
earns a wider investment. It must improve how often the requested pitch
direction and the words are both correct on unseen scripts, preserve
the intended speaker and delivery, and beat a cheaper prompt change
after conversion to Vocello's actual Metal 4 format.

**Decision on December 17 — keep the existing weights.** The source
review closed this supervised trial with zero verified cells out of 90.
See [the decision record](../development-progress.md#resume-now).
Reopen at [step 1](qwen3-fine-tuning-implementation.md#1-decide-whether-the-training-data-exists)
only if documented, permitted speech for the nine identities becomes
available. No training hypothesis was tested.

This is the research procedure for [R400-09](../development-progress.md#resume-now).
It adds no release requirement. The budgets and decision thresholds below
are proposals to freeze before collection. No training, downloads, external
processing, spending or change to a shipping model is authorized here.

Use the [12 implementation steps](qwen3-fine-tuning-implementation.md#continue-in-this-conversation)
for execution and progress reports. The five questions below explain
the decisions they support. Record any early stop in step 12.

| Decision | Steps | Evidence needed to proceed | Where to stop |
| --- | --- | --- | --- |
| [Can we get the data?](#1-establish-data-eligibility-before-building-a-trainer) | 1–3 | A documented source, a balanced inventory and a clean split | No eligible source within one review |
| [Is learning necessary?](#2-test-the-cheapest-explanation-on-the-mac) | 4–6 | A measurable, reproducible error that survives a simpler fix | The rewrite works or the effect is too uncertain |
| [Can we train and export?](#3-run-one-reversible-trial-only-after-approval) | 7–10 | One reproducible adapter at an acceptable cost | Unstable training, excess cost or a lost update |
| [Should we invest further?](#4-decide-on-the-model-users-would-actually-run) | 11–12 | The packed candidate wins on unseen Mac speech with all safeguards intact | Harm, negligible gain or inconclusive evidence at the cap |
| [How far does it extend?](#5-require-each-mode-to-earn-its-own-decision) | Further study | Independent evidence for each parent, language and use | Limit conclusions to the tests that succeeded |

## What the existing evidence supports

- **Reuse the numerical controls.** [All three unchanged exports](qwen3-tts-guide.md#reconstruct-the-unchanged-parent-before-testing-any-update)
  matched production bytes. Four synthetic 25-step exercises replayed.
  Only two stopped as intended. The diagnostic accepts no speech dataset.
  No tuned model has demonstrated a benefit after conversion.
- **Test one problem first.** In `dec16-register-01`, 87 of 90 Built-in
  high/low pairs supported a pitch estimate. Only 53 also matched the
  text with both recognizers on both takes. Of those, 36 moved at least
  one semitone up, 12 moved at least one down and five moved less than
  one in either direction. Spanish contributed zero of the 53. The nine
  voices shared one target script per language. One semitone describes
  that study only. Opposite instructions let us test a specific acoustic
  change while holding the script and intended speaker fixed.
- **Keep the limits visible.** The [original Mac study](../development-progress.md#december-16-2026--optional-mac-voice-controls-and-qwen3-preparation)
  covered 30 language and mode combinations with 611 deliveries from
  620 requests, three refusals and six missing references. Both the
  pitch study (`89ad`) and the main voice stage (`a051`) returned
  `NOT_ASSESSED` (strict gate exit 4) despite zero runner failures.
  Neither is an acceptance baseline for a new model.

### Obstacles to resolve in order

1. **Training speech.** The [pinned CustomVoice repository](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/tree/0c0e3051f131929182e2c023b9537f8b1c68adfe)
   contains 13 files including its tokenizer. It supplies no training
   corpus. The [official example](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/finetuning/README.md)
   adapts Base to one speaker. It cannot be used unchanged to preserve
   the nine existing identities. The [preset collection](https://huggingface.co/datasets/malaiwah/qwen3-tts-preset-voices)
   supplies embedding rows. The [voice catalog](https://huggingface.co/datasets/sdialog/voices-qwen3-tts/tree/main)
   lists metadata. Even the original arm in the [comparison clips](https://huggingface.co/datasets/malaiwah/qwen3-tts-customvoice-ab-clips)
   uses generated speech. Neither the reviewed sources nor the local
   research records established a permitted corpus of matched performances.
   Acquisition cost and actual availability remain unknown.
2. **Evaluation text.** At `8d42be49`, the local inventory contained
   268 exposure records. After the original pool and the protected
   prefix, the current procedure returned zero Chinese candidates
   before additional exclusions. Each other language had at least 20
   candidates in the shorter half of its configured length window
   after language-local filtering. No evaluation draw was saved.
   [Step 2](qwen3-fine-tuning-implementation.md#2-qualify-independent-evaluation-inputs)
   covers the separate Chinese source and cross-language checks.
3. **Speaker controls.** All 90 Built-in enrollment takes in
   `dec16-register-01` completed with distinct PCM. Only 56 had dual
   exact transcripts. They are synthetic comparison material. Eligibility
   for speaker matching and eligibility for wording checks differ.
   None is a training example.

## 1. Establish data eligibility before building a trainer

Spend **at most one hour** on a source inventory and feasibility decision.
Start with the model provider or an existing authorized supplier's
documentation. Record any lead requiring separate permission or contact.
Do not acquire recordings during this pass.

- Produce a private nine-voice by ten-language table. For every source
  record identity provenance, permitted training and derivative use,
  distribution scope, text and recording rights, processing location,
  retention, revision, hashes and costs. Quarantine unknowns. A voice
  match score cannot establish permission or identity.
- Price a specific example mix. **900 training clips** means five targeted
  and five general readings per cell, about two hours at eight seconds
  each. Balance high and low requests across cells. Include neutral and
  other instructed delivery. Budget separate development and confirmation
  examples. The count is a sizing assumption, with no claim of sufficiency.
- Separate text families, translations, sessions, near-duplicate audio and
  any teacher lineage before fitting. Built-in identities recur by design.
  Exclude personal audio, product exports, evaluation controls, previous QC
  draws, confirmation recordings and all 144 reserved texts. Never remove
  a watermark or substitute another speaker for a missing voice.

**Exit.** If the only leads involve unavailable identities, unclear terms
or unapproved spend, record **no-go with current data**. Reopen on a
documented source that fills the gaps. A promising source warrants a
cost and permission review only. Verify the complete manifest and splits
before training. A larger teacher could suggest timing or style targets.
Its output cannot establish a Built-in speaker's identity or permission.
Learning preferences from fresh, permitted pairs would require a
separate proposal and an independent way to judge each pair.

## 2. Test the cheapest explanation on the Mac

**Hypothesis.** With identical text, speaker and seed, an instruction
to raise the speaking register sometimes lowers it. A useful update
must improve the direction while preserving the words and voice.

1. Verify resolved language, token IDs, effective instruction digests,
   sampling, stop reasons and normal host processing. Compare the two
   fundamental frequency (F0) trackers with waveform periodicity before
   applying the existing support filter, which already uses that witness.
   Use known shifts, gain-only controls, octave errors and unvoiced
   intervals to set measurement tolerances on independent controls
   before the first development draw.
   Inspect paired words and phonemes so a missing phrase cannot impersonate
   a pitch change. Rule out a prompt assembly or decoding defect first.
2. Before changing samples, implement and register the trial under
   [RF-57](qc.md#paired-screens-for-a-change-that-alters-samples).
   The [existing pitch panel](voice-controls.md#compare-the-three-shipping-voice-paths-in-development)
   is diagnostic and uses exposed scripts. A fresh paired rule, private
   model manifests and a speech trainer still need implementation.
   Commit the protocol, population definitions, eligibility, measurements,
   limits and stop rules before their corresponding draws. Freeze the
   private inputs separately. Bind the optimized build,
   model hashes, evaluators and settings. Require exact baseline repeats
   by PCM or refusal and a distinct seed set for natural variation.
   Stop if repeats disagree or seed variation obscures the intended gain.
3. Freeze 20 fresh development scripts, two per language, with all nine
   voices represented. Render high, plain and low for each. Compare one
   preselected instruction rewrite with the original. Keep the customer's
   intent fixed. Log every attempt and the actual conditioning. Confirm
   the problem on multiple unrelated scripts and more than one voice,
   using the frozen pitch checks. Stop if the problem does not recur.
   If the rewrite resolves it without other losses, qualify it separately.

### Freeze the investment test before fitting

Use the fraction of **all planned high/low pairs** where both takes
finish correctly, both recognizers match the intended normalized words
on both takes, and the [pitch measurements](qwen3-fine-tuning-implementation.md#4-build-the-measurements-before-the-generator)
support an increase beyond the frozen tolerances. Show high versus
plain and plain versus low separately.
Also report direction on pairs with matched words in both arms. A gain
from transcription alone cannot establish better pitch control.

Keep lost and recovered cases side by side. Refusals count against their
arm. Report unsupported pitch, disputed readings, missing inputs and
operational failures separately. Bound the effect with unresolved cases
assigned against the candidate. Do not infer a perceptual defect from an
automatic mismatch. Never replace a seed, retry for a better take or drop
a difficult language.

For this **research decision**, propose a net gain of **at least 10
percentage points** (nine additional successes per 90 pairs) over each
comparator. This targets a large enough effect to justify a wider study.
Require the gain to beat seed variation, a one-sided 95% lower confidence
bound above zero and improvement on matched wording. Freeze the noise
limit and [joint decision rule](qwen3-fine-tuning-implementation.md#7-freeze-the-decision-before-fitting)
before fitting.

**Check whether 90 pairs can decide.** Nine wins and zero losses would
give a one-sided exact sign-test probability of 0.002. Nineteen wins and
ten losses give 0.068 despite the same net gain. These examples assume
independent pairs and a single comparison. Simulate the actual design
with development disagreement rates, missing data and shared voices.
Aim for at least 80% power to detect a large 20-point gain under the
full decision rule. If that is infeasible within the cap, stop before
training. This small study can miss worthwhile, smaller effects.

## 3. Run one reversible trial only after approval

Agree on the dataset, hardware, time, storage, compute and cancellation
limits first. Default to **zero added spend**. Use the Mac for preparation
and native validation. Any Colab use needs explicit approval for the input
data, runtime and maximum units, even with existing credits. No external
judge or larger teacher is needed for the first test.

- Start with **CustomVoice 1.7B only**. Train one rank-eight LoRA adapter
  on the Talker's 56 query and value projections (1,605,632 trainable
  parameters). Freeze all other weights, including the residual predictor,
  codec and embeddings. Use the matched BF16 parent and its own tokenizer.
- Start with supervised next-code and stop prediction. Check the first
  target, one end token, masked prefix and padding, all 15 residual labels
  and causal inputs. Verify zero-adapter identity, trainable gradients and
  exact resume on a short deterministic control. Fix the objective, seed,
  schedule and checkpoint selection before fitting. Use general readings
  throughout to check retention.
- Measure five warm and 20 timed updates including accumulation. Record
  valid tokens, lengths, peak memory, pressure, swap and total elapsed
  time. Stop on a failed check, unstable loss, new serious defect or
  projected overrun. At eight clips per update, keeping partial batches,
  900 clips give 113 updates per epoch. Stop at **two epochs or 250
  updates**, whichever comes first (226 here). For example, with 20
  minutes reserved for setup, validation and export, the two-hour cap
  allows about 26.5 seconds per accumulated update. No parameter sweep.
- Freeze the final scheduled checkpoint as the only candidate. Preserve
  the parent, adapter, optimizer state, split digests and export recipe privately.
  Test the merge and deployment format before spending on confirmation.

## 4. Decide on the model users would actually run

Keep the [six comparison conditions](qwen3-tts-guide.md#reconstruct-the-unchanged-parent-before-testing-any-update)
separate. The same seed does not force two implementations down the
same generation path.

| Comparison | Decision it supports |
| --- | --- |
| A installed hybrid vs C unchanged export | Require identical files, conditioning and repeated native behavior. Stop if the control changes. |
| B original BF16 vs E adapted BF16 | Check the learned effect before and after merging on the same reference backend. Inspect code choices, stops and validation loss. |
| C vs D higher precision | Only if the original controls implicate packing. Check the unchanged higher-precision option on the same backend under a separate approved screen. |
| C vs F adapted hybrid | Check untouched tensors, changed codes, scales and held-out activations to see what survived conversion. |
| F vs A and the best feasible unchanged option | Compare fresh, free-running speech on the optimized Mac engine. A win confined to E cannot justify shipping F. |

Use private, digest-bound packages and isolated data directories. Leave
the catalog unchanged. If the update vanishes after packing, record the
loss at that boundary and stop. Do not add an adapter loader to rescue it.
If D is necessary, budget it separately before training and include it
as a comparator if feasible. The counts below assume no D run.

### Bound the work

| Stage | Proposed maximum for the first decision |
| --- | --- |
| Development | 20 scripts × 3 readings × 5 arms = 300 attempts for A, repeat, alternate seed, C and the instruction rewrite |
| Training | One run, review at update 25, projected maximum two hours including evaluation and export |
| Confirmation | 90 new scripts × 3 readings × 4 arms = 1,080 attempts for A, repeat, alternate seed and F. Add 270 if the rewrite remains eligible after development. |
| Mac speech work | Four hours total across development and confirmation. Include scoring, startup and any extra control work in the estimate. Stop on overrun. |

For scale, [one short rotation](voice-controls.md#run-a-short-rotation)
took 12 minutes 7 seconds for 115 requests including scoring. At that
pace 1,650 attempts would take about 174 minutes. This is a planning
estimate. Measure the first batch before committing the rest. Engineering,
data acquisition, later long projects and device qualification are separate.
Keep this study out of [routine checks](testing-runbook.md#keep-the-feedback-loop-short).

Use one independently sourced, previously unseen script per voice and
language combination. Keep the confirmation set sealed through model
selection. Run the registered baseline checks before rendering F.
Regenerate every candidate take. Fix a separate, verified enrollment
recording per voice and language for both arms. Never use the test
utterance itself to establish identity. Count text families or projects
as independent units, grouping related recordings, sections and seeds.
Account for repeated voices and language strata in paired intervals.
One script per cell can reveal harm and cannot clear a cell for release.

**Stop early** on a new refusal, confirmed serious omission, wrong
language, reference leakage, identity swap, broken marking or invalid
audio. Preserve the original result and every unattempted slot. Inspect
both recognizers' edit rates, pronunciation, speaker similarity against
other voices and an absent target, neutral behavior, local pace, pauses,
drift, stop behavior and Fast QC. Freeze harm limits from independent
controls before the run. Measure cold and warm latency and peak memory
separately. Keep strict QC errors and unassessed dimensions visible.

**Decision.** Recommend expansion only if F clears the frozen
gain against each relevant comparator and every required guardrail.
Reject the recipe on harm or inadequate gain. If the interval, coverage,
cost or controls leave the answer unresolved at the cap, end the trial
with **no further investment** and name the single missing fact that
could change it. A promising result earns a broader study only.

## 5. Require each mode to earn its own decision

Only a successful first trial justifies budgeting this expansion. Confirm
the Built-in result on independent material. For Voice Design, require
permitted speech with verified descriptions and hold out combinations
of traits. For Base, require permitted same-speaker reference and target
pairs with disjoint scripts and accurate reference transcripts. Hold out
entire speakers. Repeat the decision separately for each parent.

| Mode | Improvement to demonstrate | Protections and hard cases |
| --- | --- | --- |
| Built-in / CustomVoice | More correctly followed instructions on unseen scripts across all nine voices | Neutral voice, identity and regional character, pace and register separately, Korean long takes |
| Voice Design / VoiceDesign | More briefs meeting every requested trait, including combinations | Reverse one attribute, reorder and paraphrase, test new text and held-out briefs, check diversity, Japanese endings, save and reuse as Clone |
| Clone / Base | More takes preserving the intended speaker through the ending on held-out speakers | Separate audio-only and transcript-backed routes, same and cross-language references, French from Korean, reference leakage, words and intended delivery |

Report Chinese, English, French, German, Italian, Japanese, Korean,
Portuguese, Russian and Spanish separately in each mode. To recommend a
three-model program, require a lower confidence bound above each mode's
predeclared meaningful gain and preservation for **all 30 cells**.
For a strict no-loss claim require simultaneous upper confidence bounds
on candidate-minus-baseline harm at or below zero for every required
comparison. Any tolerated loss changes the claim. Small, missing or
conflicting samples stay unresolved. No pooled score can clear a loss.
Estimate the necessary independent sample count and cost from the pilot
before requesting expansion. If only one mode benefits, restrict further
work to that mode and keep the original models for the others.

Use [language-specific controls](voice-controls.md#decide-what-the-measurements-support)
for lexical tone, stress, pitch accent, pronunciation, regional variants
and syllable density. Measure Korean sections, joins and complete files
separately. A recognizer length error on the whole file stays an error.
Automated results cannot establish human preference, naturalness or
accent authenticity. Keep these unassessed without suitable evidence.

Request a **wireless iPhone window** only for a surviving Mac candidate.
Verify memory pressure, latency, sustained behavior and quality on the
actual build. Keep release qualification and publication separate.

## Close the decision

Write one short conclusion in the [checkpoint](../development-progress.md#resume-now)
and update `R400-09`. Record the decision and scope, best unchanged option,
source and run IDs, attempted and unresolved counts, paired gains and
losses with intervals, worst affected subgroup, compute used and what
would reopen the decision. Keep recordings, text and individual rights
records private. Preserve the original weights throughout.

The [Korean selection study](../development-progress.md#december-18-2026--korean-long-form-selection-across-seeds)
finished on December 18. It missed both affected second sections.
Keep the 300-unit default and all evaluation material outside training.
Follow the [current checkpoint](../development-progress.md#resume-now) for engine work.
