---
status: active
owner: backend-and-platform
reviewed: 2026-12-17
summary: Evidence for Qwen3 preference optimization and synthetic teaching, a 30-cell feasibility experiment and conditions for rejecting a model update.
sourceOfTruth:
  - Sources/Resources/qwenvoice_contract.json
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - scripts/qc/voice_render.py
  - scripts/qc/voice_measure.py
  - scripts/qc/voice_matrix.py
  - scripts/qwen3_supervision.py
  - scripts/qwen3_targets.py
  - scripts/qwen3_teacher.py
  - scripts/qwen3_transfer.py
  - scripts/qwen3_export.py
  - config/quality-screens.json
---
# Can Vocello learn from better takes of the same request?

**Decision after the [fresh Japanese follow-up](qwen3-japanese-follow-up.md).**
Stop the current experiment. Only one of 16 new pairs gave a
second-take wording gain. Neither suspected pronunciation error
met the recurrence rule. Keep the deployed weights and avoid
expanding the draw or introducing a teacher on this evidence.

**Update after phases 1 and 2.** The [two-seed Mac pilot](qwen3-preference-pilot.md)
found three second-take wording gains in 65 comparable groups and
no Clone preferences. Control and synthetic reference coverage
prevented expansion. Keep training on hold.

**Original recommendation on December 17, 2026.** Investigate selection among
fresh Qwen takes first. Keep all three deployed models unchanged.
A preference experiment can use two different performances from the
same model with the same conditioning. This removes the need to obtain
the original Built-in performances for that experiment. It introduces
a different problem. Can we identify the better take without rewarding
a change of speaker, a lost word or an exaggerated delivery?

**The broader question remains open.** There is a plausible path to specific
measurable gains. Evidence for simultaneous gains in accuracy, delivery
and perceived quality across all 30 combinations is insufficient. The
[supervised source decision](qwen3-fine-tuning-decision.md) stands.
The original investigation used publications, model cards and local
aggregate analysis. The proposal below predates the pilot. See its
linked results above for the actual synthesis and scoring coverage.

## What the strongest evidence says

| Evidence | Implication for Vocello |
| --- | --- |
| [Qwen3-TTS technical report, §3.2](https://arxiv.org/pdf/2601.15621#page=5) describes multilingual human preference pairs for direct preference optimization (DPO), followed by rule-based group sequence policy optimization (GSPO). | The model family has already undergone alignment. A smaller second round needs to address a specific residual error. The [public fine-tuning example](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/finetuning/README.md) covers single-speaker adaptation of Base. It does not reproduce that pipeline. |
| [Expressive cloning on Qwen3-TTS 12Hz 1.7B Base, Table 1](https://arxiv.org/pdf/2611.19787#page=3) tested DPO, GSPO and on-policy self-distillation using stronger references. | Direct evidence for Clone, with important losses below. No corresponding validation of CustomVoice or VoiceDesign. |
| [Preference alignment for a 1.15B speech LM](https://arxiv.org/abs/2409.12403) found improvements in several objective scores and studied length normalization. [AlignDPO](https://arxiv.org/abs/2609.12855) reported fewer English hallucinations with an alignment term, with harm from excessive sharpening. | Compare against a simple fit to accepted examples. Investigate alignment only for localized omissions confirmed independently. Neither recipe transfers automatically to Qwen's 16 streams. |
| [Japanese kana reward study](https://arxiv.org/abs/2610.07575) reported about 26% relative reduction in target reading error versus an orthographic reward, with severe elongation without regularization. | Check actual readings and duration. The number is an external result, with a different training setup. Do not project it onto Vocello. |
| [Qwen3 cloning study](https://arxiv.org/abs/2610.23678) found tradeoffs between timing and timbre and sensitivity to wrong reference transcripts. | Evaluate the two Clone routes separately. Never teach an audio-only request to imitate an erroneous transcript-backed one. |
| [Synthetic accent transfer](https://arxiv.org/abs/2208.13183) and [cross-language conversion and distillation](https://arxiv.org/abs/2309.08255) demonstrate narrow transfer with purpose-built systems. | Acoustic targets can be useful. A generated accent can also introduce pronunciation errors and teacher identity. An accent change cannot count as an improvement unless requested. |
| [MINT-Bench](https://arxiv.org/abs/2604.17958) highlights compound control failures. [Linguistic probes](https://arxiv.org/abs/2608.09930) and [reference-free quality evaluation](https://arxiv.org/abs/2609.13150) show blind spots in automated judges, especially among clean clips. | Test joint satisfaction, separate each failure and keep ties. Neither a MOS predictor nor a multimodal judge can establish preference among clean takes. |

### The closest published experiment would fail our safeguards

The [Base study](https://arxiv.org/pdf/2611.19787#page=3) compared the following
systems. Higher similarity is better. Lower English word error rate (WER)
is better. These are published scores on other tests, not local results.

| Stage | Emotion score | English WER | English similarity | Chinese similarity |
| --- | ---: | ---: | ---: | ---: |
| Untuned Base | 18.5 | 1.23 | 0.72 | 0.77 |
| DPO, 20k pairs and 500 speakers | 66.8 | 1.65 | 0.55 | 0.70 |
| Then GSPO | 69.6 | 1.51 | 0.62 | 0.69 |
| Then self-distillation | 81.2 | 1.55 | 0.59 | 0.67 |

The final English WER rose 0.32 points while similarity fell 0.13.
Expressiveness improved dramatically. A single weighted score could
hide the losses. The authors used an external speech teacher, a judge
and voice conversion. Their smaller speaker pool and larger speaker
pool also differed in data construction. Copying one hyperparameter
or shrinking this to a few hundred pairs has no demonstrated guarantee.
The newer papers here include preprints. Treat their individual results
as hypotheses to test locally.

## What the retained Mac evidence can tell us

At `9d5ec762`, private analysis `preference-dec17-01` checked seven
December 16 studies with complete analysis files for every planned
stage. It matched planned IDs, checked each stored request receipt
against its SHA-256 in the render manifest and compared outcome, seed
and generated PCM digest fields with retained records. It read no
waveforms and ran no scorers. It did not rehash or recertify the audio.

Within each study, group delivered requests by mode, speaker, language
hint, exact target, description, delivery, Clone route, reference audio
and transcript digests and model integrity digest. Count groups with
more than one seed. This screens for opportunities to compare takes.
It cannot prove full equivalence of model inputs.

| Study suffix under `dec16-` | Attempts | Groups with multiple seeds |
| --- | ---: | ---: |
| accents-01 | 72 | 0 |
| combined-01 | 160 | 0 |
| references-01 | 156 | 2 |
| register-01 | 380 | 0 |
| rotation-02 | 115 | 0 |
| short-01 | 140 | 0 |
| voices-02 | 620 | 0 |
| Total | 1,643 | 2 |

Both groups were Korean Voice Design reference generation, six takes
each. Both showed variation in recognizer agreement. There were 1,580
deliveries overall. Six other plans without a complete set of same-folder
stage analyses were excluded from this count, including those reusing
external references. No cross-study matching. The [earlier seven-study
total](https://github.com/PowerBeef/Vocello/blob/0bd7112f/docs/development-progress.md#december-16-2026--optional-mac-voice-controls-and-qwen3-preparation)
used a different selection. All of this is evaluation material. Never
reuse even an attractive pair as a training example.

### All three modes and ten languages

From `dec16-voices-02`, each entry counts requests with both normalized
recognizer transcripts exact over **all planned requests**. Different
texts, references and workloads prevent comparisons of mode quality.
The last column specifies the first diagnostic to try on new material.
It is a proposal, not a diagnosis of every mismatch.

| Language | Built-in | Design | Clone | Independent check before trusting a preference |
| --- | ---: | ---: | ---: | --- |
| Chinese | 8/37 | 10/17 | 8/8 | Align syllables, tone sandhi and neutral tone. Separate register shift from lexical tone and preserve dialect. |
| English | 16/37 | 15/17 | 5/8 | Mark stress and reduced vowels. Match contractions, numbers and regional pronunciations. |
| French | 24/37 | 9/17 | 6/8 | Allow valid liaison and schwa. Test Korean reference interference separately. |
| German | 27/37 | 10/17 | 7/8 | Score compound boundaries, final devoicing and deletions independently. |
| Italian | 9/37 | 7/17 | 6/8 | Inspect refusals and missing references first, then doubled consonants and stress. |
| Japanese | 4/37 | 2/17 | 0/8 | Check kana alternatives, mora count, accent fall, repeated endings and silence after the last word. |
| Korean | 22/37 | 5/17 | 5/8 | Normalize spacing and sound changes. Test sentence omissions, section boundaries and whole projects. |
| Portuguese | 36/37 | 10/17 | 7/8 | Separate Brazilian and European vowel reduction and nasalization. Add harder texts to probe a possible ceiling. |
| Russian | 20/37 | 7/17 | 7/8 | Check marked stress, vowel reduction and alternative readings of е and ё. |
| Spanish | 4/37 | 8/17 | 3/8 | Check normalization and repeated script effects before pronunciation. Preserve regional sibilant and pronoun variants. |

There were 307 dual matches, 611 deliveries, 502 distinct waveforms,
three refusals and six missing references. Of the 591 distinct delivered
request groups, 20 had repeats. Every repeat used the same seed and
reproduced its PCM. The three retained `voice-matrix` stages ending
`9c8f`, `a051` and `6399` have zero recorded runner failures. Reports
returned 0 and strict gates returned 4 (`NOT_ASSESSED`) on recheck.
A disagreement is a reason to inspect a reading. A match can still
conceal a mispronunciation or a different speaker.

Two [local findings](https://github.com/PowerBeef/Vocello/blob/0bd7112f/docs/development-progress.md#december-16-2026--optional-mac-voice-controls-and-qwen3-preparation)
matter especially. Transcript conditioning improved speaker similarity
in 31 of 34 Clone comparisons while losing five exact wording outcomes
and gaining one. The verifier accepted 21 of 279 queries with the right
speaker removed. Agreement with a second verifier reduced that count
on those rivals but the advantage did not hold at equal development
risk across rival sets. Optimizing either proxy alone would be unsafe.

## Which teacher, and what should it teach?

**First choice for all modes is the corresponding frozen Qwen parent.**
Generate alternatives using identical conditioning and different fixed
seeds. Score the actual delivered result. This changes the training
question from reproducing somebody else's voice to increasing the
frequency of an already attainable behavior. It cannot supply a correct
reading that never occurs. If every seed has the same defect, inspect
text preparation, alignment, sampling, quantization and reference
quality before spending on a bigger teacher.

| Candidate | Appropriate role | Reason to limit it |
| --- | --- | --- |
| [VoxCPM2](https://huggingface.co/openbmb/VoxCPM2), about 2B, Apache-2.0 card | First independent acoustic comparison. Covers the ten languages. Compare which timing, pitch and pause changes follow a Design instruction. Probe Clone with permitted synthetic references. | Different diffusion representation and 48 kHz audio. Its speaker scores and word scores move in opposite directions in many languages. |
| [MOSS-TTS v1.5](https://huggingface.co/OpenMOSS-Team/MOSS-TTS-v1.5), about 8.5B, Apache-2.0 card | Larger second opinion on an unresolved pronunciation. It lists the ten languages, explicit language tags, Pinyin and IPA input. Test unassisted and assisted readings separately. | Assisted readings include extra information. Test whether a simpler text intervention solves the problem first. Approximately 15.8 GiB for BF16 parameters alone, before decoder, activations and runtime. |
| [dots.tts-soar](https://huggingface.co/dots-studio/dots.tts-soar), about 2B, Apache-2.0 card | Alternative Clone comparator if the first teacher confuses source identity. | Its self-correction relies on flow matching. Its overall similarity score cannot establish per-language wording. |
| [Ming-omni-tts](https://huggingface.co/inclusionAI/Ming-omni-tts-16.8B-A3B), 16.8B class, Apache-2.0 card | Optional Chinese description challenge after a measured Design gap. | The cited Chinese instruction benchmark cannot establish coverage of the other nine. Active expert count understates total weight storage. |
| [Fish S2 Pro](https://huggingface.co/fishaudio/s2-pro), [Higgs TTS 3](https://huggingface.co/bosonai/higgs-tts-3-4b), [SpeechJudge-GRM](https://huggingface.co/RMSnow/SpeechJudge-GRM) | Exclude from the proposed product-oriented pipeline. | The cards indicate non-commercial or research restrictions. Avoid depending on these weights or labels. |

License labels describe the checked model cards. Before any acquisition
or training, pin revisions and verify the actual weights, code, tokenizer,
voice, texts, output reuse and downstream distribution terms separately.
Do not assume a model license establishes performance rights. Exclude
unverified lineage, user recordings, product exports and evaluation data.
No external services or personal references are needed for the pilot.

### Why we should avoid a universal teacher

From the authors' [MiniMax multilingual comparison](https://github.com/OpenBMB/VoxCPM/tree/300e4260b509066151d623dc9c0aa922cf82232b#minimax-multilingual-test),
subtract Qwen3-TTS from VoxCPM2. A positive error difference is worse.
Similarity is in the authors' units. Neither axis measures naturalness.

| Language | Word error difference in points | Similarity difference |
| --- | ---: | ---: |
| Chinese | +0.208 | +2.6 |
| English | +1.355 | +7.9 |
| French | +1.676 | +10.7 |
| German | −0.556 | +2.8 |
| Italian | +0.615 | −3.7 |
| Japanese | +0.805 | +4.0 |
| Korean | +0.207 | +3.4 |
| Portuguese | +0.412 | +2.0 |
| Russian | +0.422 | +1.9 |
| Spanish | +0.312 | +1.7 |

Only German improved on both measures. Italian worsened on both.
These comparisons lack paired uncertainty for our requests and do
not use Vocello's shipped engine. Use them to choose challenges,
never as votes for which generated clip should win.

### Four ways to use synthetic supervision

1. **Self-generated preferences.** Same model, same request, separate
   samples. Prefer the one that passes a verifiable requirement while
   preserving the others. Keep the original discrete codes. This is
   the lowest-complexity learning candidate.
2. **External teacher as a guide.** Derive a permitted reading alternative
   or an expected *direction* of change relative to the teacher's own
   neutral delivery. Test that change on Qwen takes. Do not transfer
   absolute pitch between speakers, copy another system's timbre or
   punish valid accent variation. An external model agreeing with the
   scorer is insufficient if they share an ASR backbone.
3. **Strong to weak context.** For Base only, compare an accurate
   transcript plus clean synthetic reference with audio-only input for
   the same synthetic speaker. If both preserve target words and
   identity, investigate whether a stronger context can supervise the
   weaker one on common target prefixes. Keep reference text separate
   from target text. Compare routes at evaluation, never label the
   stronger input as a better sample of the weaker request. This needs
   a separate distillation objective and speaker-disjoint confirmation.
4. **External audio as a training target.** Defer. Different codebooks
   make token matching invalid. If later justified, preserve source and
   generated provenance, document permission, resample once to mono
   24 kHz, encode with the pinned Qwen tokenizer, decode once and
   re-evaluate. Compare original versus round trip for duration, identity,
   wording, spectral artifacts and delivery. Reject a materially changed
   target. Never strip marking or teach an external voice as Built-in.

## How to decide which take is better

| Mode | Comparison unit | Qualifying improvement | Vetoes and negative controls |
| --- | --- | --- | --- |
| Built-in / CustomVoice | Identical voice ID, text, language and effective instruction. Rotate all nine voices. | A verified wording fix or a requested delivery change relative to a fixed neutral baseline with accurate words. | Reject voice swaps, neutral drift and dialect changes. Check Eric and Dylan language mapping. Never rank high against low as though the instructions matched. |
| Voice Design / VoiceDesign | Identical full description and text. Use separate reversed, reordered and paraphrased controls. | More requested traits achieved jointly on a second text, without losing wording or variation across distinct briefs. | A brief specifies attributes, not a unique person. Do not maximize resemblance to the teacher. Check default-voice collapse, instruction leakage and saved-voice reuse separately. |
| Clone / Base | Identical reference, reference processing, route, target and language. Compare same-language and cross-language separately. | Correct words and stronger separation from impostors, including the ending when long enough. | Check against another recording of that speaker, remove the known speaker, change only the reference and check for copied reference words. Missing or wrong transcripts, timing drift and reference leakage block a win. |

### Label policy before any learning

1. Use new, explicitly permitted research-only inputs. Split first by
   text family, translation, generation ancestry, Design brief family
   and Clone speaker. Related synthetic references and derivatives stay
   together. Built-in identities recur by design. Hold out scripts and
   instructions. Protect the 144 reserved texts. The existing Chinese
   pool needs a new eligible source. The 11-line estimate for the
   previous study does not cover this design.
2. Require identical effective conditioning within each group. Record
   the actual model, variant, prompt digest, language token, seed,
   terminal state, code hash and PCM hash. Count every planned slot.
   Deduplicate identical codes and audio. A refusal is an outcome,
   never a fabricated negative sequence. A missing reference stays
   missing. Failed execution invalidates the comparison.
3. Compare words with both recognizers and language-specific allowable
   forms. Review phones or a localized alignment independently for
   suspected omissions, substitutions and insertions. Use one fixed
   reading policy per language. A disagreement or an unsupported reading
   is unresolved. Avoid rewarding a slower, longer utterance simply
   because the recognizer finds it easier.
4. Measure F0 direction, local pitch contour, pace, pause placement,
   vowel density and speaker margin using [existing controls](voice-controls.md#decide-what-the-measurements-support).
   Establish tolerances on disjoint known changes. Distinguish a true
   direction change from an octave or missing-word artifact. A requested
   low voice must also retain lexical tone. Mark short-window identity,
   unvoiced pitch and unsupported accent cues unavailable.
5. Lock four outcomes. **Prefer** only on independently supported
   improvement beyond the control tolerance with all required safeguards
   intact. **Tie** when adequate observations show no material difference.
   **Abstain** on conflicting objectives, missing support or unresolved
   serious harm. **Reject both** for clear shared defects. Keep rejection
   as a separate exclusion reason. Preserve all four counts.
6. Hold back a measurement family for auditing. For example, screen
   with one recognizer and phone evidence, then audit with a separately
   trained recognizer. If both helped choose the winner, neither is an
   independent audit. Likewise keep a verifier outside selection.
   Check known insertions, equal copies, gain-only changes, swapped
   order, wrong references, pitch octaves and duration-only shortcuts.
   Report errors by language and by specific failure mechanism.
7. Keep the generator, labeler and final evaluator separate. A model
   judging its own samples can prefer artifacts it recognizes. Blind
   model identity and randomize A/B order for any advisory comparison.
   Never use automated scores to claim listener preference, a natural
   accent or an appealing voice. With human review skipped those remain
   open. No change to Fast QC, scoring sources or release gates.

## Proposed experiment, in decision order

**Question one is whether the model can already do better on demand.**
The second question is whether a learned update improves a *single*
production draw. A slower best-of-four generation policy is a diagnostic
comparator only. Do not add extra takes, scoring models or latency to
the app.

### A. Qualify the measurements without generating speech

Replay eligible saved measurement controls only. Exercise the label
rules with artificial numeric cases first. Include one missing modality,
contradictory validators, a tie, false speaker acceptance, a shorter
omission, voiced/unvoiced boundaries, one changed constraint and a
permutation of all options. Check that reversing a preference changes
its sign, repeating a waveform earns no preference and dropping a
planned row invalidates the denominator.

For each label type report false wins, missed known changes, abstentions,
confidence intervals and the number of independent source families.
For scale, even zero false wins in 20 independent controls leaves a
one-sided exact 95% upper bound of about 13.9%. It takes 59 such clean
controls to get below 5% for one rate, using `1 − 0.05^(1/n)`.
Correlated variants are not independent. This is a sizing example,
not a validated risk tolerance or a simultaneous guarantee for 30 cells.
If labels cannot distinguish genuine improvements from shortcuts,
do not build a trainer for that label.

### B. Measure the opportunity on the Mac

Register a separate development screen under [RF-57](qc.md#paired-screens-for-a-change-that-alters-samples).
Freeze the sampling schedule, limits, disjoint selection and audit
signals, control thresholds and invalidation rules before drawing.
Use a committed optimized build, normal marking and Fast QC, separate
private data and the [lead-only procedure](voice-controls.md#before-running-a-command).
Do not use the previous supervised trial's seeds or confirmation set.

The proposed first screen has a fixed ceiling. Expansion needs a separate decision.

- Two independent target families per mode per language, 60 families
  in total. Use different texts across modes. Each family has two
  conditions, making 120 groups. Within each group freeze everything
  except seed. Never treat two conditions of one family as independent.
- Built-in has one plain and one instructed condition per family.
  Rotate nine speakers by numeric ID across 20 families so each appears
  twice or three times. Balance high and low across families. This
  cannot certify all 90 voice-language combinations.
- Design has two opposing requests that differ in one attribute.
  Start with register in one family and speed in the other. Keep the
  rest of each brief fixed. Check the distribution of voice changes.
  Reserve compound and paraphrased instructions for independent work.
- Clone uses the same reference once audio-only and once with an
  accurate transcript. For each language use one same-language and
  one cross-language family. Preassign the cross-language mapping,
  including Korean to French. Use permitted, newly created synthetic
  speakers with separate enrollment and reference recordings. Synthetic
  sources do not qualify personal cloning. Count reference generation,
  enrollment failures and all dependent missing slots. No cherry-picking.
- Two preassigned seeds across all 120 groups give 240 attempts.
  Repeat seed one on a prespecified group in each of 30 cells for
  30 additional attempts. Require identical PCM or refusal. Fix two
  additional seeds for every group before starting. Run them across
  the whole panel only if repeats, controls, reference availability
  and forecast pass. Maximum 510 target attempts including repeats.
  Separately budget up to 40 source takes for 20 synthetic reference
  and enrollment pairs. Verify those pairs convey the same identity
  on different texts before relying on them. A repeated Design brief
  alone cannot ensure that. Stop the affected arm if support is absent.
- The [earlier short rotation](voice-controls.md#run-a-short-rotation)
  took 727 seconds for 115 requests. Linear estimates are 33 minutes
  for 310 and 58 minutes for 550. These are planning figures. Propose
  a 90-minute total measured Mac cap with startup, enrollment, scoring,
  failures and review of timing after the first 30 requests. Stop on
  overrun and report incomplete coverage. No phone, paid judge, new
  model, routine CI workload or automatic continuation into training.

### C. Separate a lucky take from a learnable preference

For each group, report the first fixed draw, the fraction of all draws
passing, whether *any* draw passed, and the candidate picked without
the audit signals. Compare that selection to the first draw using only
the withheld measurements. Keep counts for first-draw losses as well
as recoveries. The best take identified after seeing audit results is
an upper bound on selection, never a deployable policy estimate.

Count at most one useful contrast per group. Four draws make six pairs
but those pairs share performances. For an illustrative independent
binary outcome with success probability p, the probability of both
a success and a failure in k draws is `1 − p^k − (1−p)^k`.

| Assumed success probability | Two draws | Four draws |
| ---: | ---: | ---: |
| 5% or 95% | 9.5% | 18.5% |
| 20% or 80% | 32% | 58.9% |
| 50% | 50% | 87.5% |

This is sensitivity analysis. Correlation, duplicate PCM, vetoes and
weak judges can make the usable yield much smaller. At 20% audited
yield, 120 groups give about 24 usable contrasts before clustering.
Even 1,000 useful pairs would then require about 5,000 groups or
20,000 takes at four draws per group. At the earlier rate that is about
35 hours of speech work. **Do not schedule this.** Estimate cost from
observations before deciding if even a narrow study is worthwhile.

| Observed result | Decision |
| --- | --- |
| No acceptable alternative across seeds | Stop self-preference for that failure. Investigate preparation or test an external reading guide on the affected slice only. |
| Alternatives exist but the selector loses on independent checks | Fix or retire that label. Training would amplify the wrong behavior. |
| A simpler instruction or reference preparation change solves it | Prefer the simpler change after its own paired validation. |
| Credible wins on at least two independent families in a mode, without confirmed harm, with viable label controls | Estimate required data and compute for that specific mode. This earns a larger feasibility study only. |
| Missing coverage, conflicting evidence or unaffordable projected cost | Hold the affected mode. Do not pool evidence to clear it. |

Keep this panel evaluation-only. A positive signal requires **fresh**
training-only families, an independent tuning set and untouched
confirmation. No automatic rollout from a two-family cell.

### D. Only if the signal survives, compare learning methods

For each eligible parent independently, freeze the training budget,
data permissions and checkpoint rule. Fit no shared adapter. First
compare frozen weights, one simpler intervention, supervised learning
on preferred examples only and offline DPO on the same selected groups.
Match training examples and report actual tokens, compute and time.
Do not pretend the cost of a pair equals that of a single sequence.
Start with a reversible Talker query/value adapter. Keep the codec,
voice rows, speaker encoder and predictor weights frozen. Test general
retention throughout. The [existing adapter checks](qwen3-fine-tuning-implementation.md#9-fit-one-adapter-with-a-verified-resume-point)
are numerical references only. Do not inherit that trial's corpus,
thresholds, schedule or statistical power assumptions.

**Why offline DPO first.** [DPO](https://arxiv.org/abs/2305.18290)
uses a fixed preference dataset and a frozen reference. It permits
offline reference-score caching. [ASR-based GRPO](https://arxiv.org/abs/2509.18798)
and [GSPO](https://arxiv.org/abs/2507.18071) require repeated current-policy
sampling, reliable rewards and a faithful behavior policy. Delay both
until offline methods show that the scorer can be trusted. Avoid online
self-training loops that recycle previous mistakes.

**Engineering required before fitting**

1. Capture the 16 original codes per generated frame in a private,
   test-only fixture at `Metal4Qwen3Synthesizer`. The observer receives
   generated frames after the EOS branch. Retain the stop decision
   separately. Bind the exact prefix, model and generation to the
   delivered, marked PCM. Test that instrumentation leaves output
   unchanged. Never modify shipping exports, strip watermarking or
   equate re-encoded WAV codes with original sampled codes.
2. Use the pinned BF16 parent as a frozen reference. Shipped Q8/Q4
   rollouts are off-policy for BF16. Verify conditioning and replay,
   especially padding, prompt length, Clone reference codes, language
   token and delivery normalization. Check whether BF16 and hybrid
   exhibit the same error. If it appears only after packing, investigate
   conversion before attributing it to the parent.
3. Extend a separate research scorer from `qwen3_targets.targets`
   and `qwen3_teacher.Teacher.outputs`. The existing `losses` returns
   reduced cross-entropies. Recover **per-example** log probabilities
   by gathering target log-softmax values before reduction. Exclude
   prefix, reference and padding, include exactly one primary EOS,
   and include all 15 residual decisions for each valid frame only.
   Frozen predictor parameters still pass gradients through the Talker
   hidden state. Test this explicitly. A primary-only approximation
   is a separate ablation.
4. For fixed conditioning x and complete response y, compute
   `r(y) = log P_adapter(y|x) − log P_frozen(y|x)`. Minimize
   `softplus(−β × (r(preferred) − r(other)))` per group for positive β.
   Freeze β on development data only. Use the same likelihood convention
   for both models. Document whether scores are raw model likelihoods
   or probabilities under sampling masks. Raw logits cannot reconstruct
   top-k, top-p, repetition penalties or suppressed EOS without that
   history. Cache only frozen scores keyed by every input and scoring
   definition. Never cache live adapter likelihoods across updates.
5. Test zero adapter loss of log(2), swapping outcomes, unequal lengths,
   zero-valued codes, padding, missing EOS, stale reference hashes,
   future-code masking, finite gradients, resume and identical-sequence
   exclusion. Compare sequence sums with a preregistered per-frame
   sensitivity analysis. A mean changes the objective. Monitor absolute
   preferred likelihood, speech duration, stop probability and drift
   on unrelated speech. A widening gap caused only by depressing the
   losing example is insufficient.
6. Merge once against the matched parent. Check the [actual hybrid
   export](qwen3-fine-tuning-implementation.md#10-prove-that-the-update-survives-packing),
   all untouched tensors and the unchanged control. If the effect
   disappears or materializes only in the reference backend, stop.
   Keep model installation, catalog changes and releases outside research.

### E. What would justify deployment research?

Freeze one primary improvement per mode and explicit maximum harms
on all other required measures. Estimate sample sizes from paired
discordances, repeated scripts, voices, speakers and language effects.
Use independent families or projects as units. Account for all
comparisons, preserve refusals and compute worst-case bounds for
unresolved observations. A no-loss claim requires simultaneous upper
bounds on harm at or below zero. Any tolerated margin changes the claim.

Require a fresh **single-take** win after packing against the original
and best simpler alternative for each proposed mode, with every language
independently protected. Check joint instructions, intended accent,
prompt reuse, speaker drift and reference leakage. Include independent
Japanese endings, Korean long sections, joins and complete files, and
cross-language Clone. An unavailable whole-file score cannot be repaired
by averaging sections. If one mode wins, restrict any further work to
that mode. A claim of improvement in all 30 cells needs positive
evidence in every cell. Missing perceptual evidence remains explicit.

Only after a surviving Mac result measure cold and warm runtime, peak
memory, thermal behavior and sustained quality on a paired wireless
iPhone. The current decision requires no device. Keep the original
weights and the existing release decision in force.
