---
status: active
owner: backend-and-platform
reviewed: 2026-12-22
summary: Research on Qwen3-TTS reading speed, early endings and sampling, with bounds on what individual Metal versus MLX decisions can explain.
sourceOfTruth:
  - docs/reference/metal4-speech-root-causes.md
  - docs/reference/metal4-mlx-audio-comparison.md
  - docs/reference/qwen3-tts-weights-and-limits.md
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal
  - Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift
---
# Diagnosing early Korean endings and slow Mandarin speech

**Research decision, December 22, 2026.** Treat the two symptoms separately.
The Korean Talker can decide that an unfinished passage is over. In the
original Mandarin case it kept speaking and reached the end slowly.
Changing the end token policy would leave the earlier decisions unexplained.
The public evidence and the retained Mac comparisons support a shared
sensitivity to earlier audio choices. They leave open whether Metal makes
harmful choices more often.

Three findings change how to read the [root cause classifications](metal4-speech-root-causes.md).

1. **The closest external Mandarin report has a merged fix.** It changed
   how the model receives text. Vocello already used that layout on the
   slow Mandarin take. Applying it to long Korean sections previously lost speech.
2. **The most conspicuous Mandarin code switch has limited explanatory power.**
   Across seven known histories, switching only the conditional probability
   of residual 193 changes the probability of reaching those histories and
   choosing 193 by about 0.017 percentage points. This leaves the uncovered
   histories and all other codes open.
3. **A local Korean result runs against a simple Metal bias.** On K4 at
   query 320, Metal's primary distribution gives less weight to endings
   by the recorded cutoff than the released distribution, even under the
   most unfavorable assignment of unknown continuations. This calculation
   fixes the prefix and every later Metal draw. It cannot establish how
   often an engine generates an omission from scratch.

See [Mandarin](#how-much-can-code-193-explain-in-mandarin) and
[Korean](#what-if-only-one-korean-primary-distribution-changed) for the
calculations and [what would change the diagnosis](#what-would-change-the-diagnosis)
before proposing an experiment.

## Scope and standard of evidence

This review compares the shipped 3.2.1 Mac CLI with the unpublished Metal 4
candidate through `c9789491`. It uses the [case definitions](metal4-speech-root-causes.md#cases-we-need-to-explain)
and the archived comparisons at their recorded revisions. K2 and K4 are
first sections with 24 and 60 whole words missing by joint alignment.
K1 has an intact ending. M, M5 and M7 are three slow readings of one Mandarin
text with one Built-in voice. Each audio group lasts 80 ms.

The search covered the upstream models, code and defaults, implementation
changes and issue follow-ups, English, Chinese and Korean issue searches,
arXiv full-text research on TTS alignment, prosody and quantization, and
work on comparing stochastic inference engines. Sources below distinguish
code, author experiments, third-party preprints, user reports and our own
calculations. No outside source tested the two Vocello engines. No new
speech, training, playback, model run or QC rule was part of this review.

**What the local comparison can support.** The [49-request panel](metal4-mlx-audio-comparison.md#6-fresh-ten-language-comparison)
had 38 dual-recognizer exact results on MLX and 32 on Metal. In a different
[24-pair comparison](metal4-mlx-audio-comparison.md#multi-seed-results-before-sequential-dispatch),
the composite of refusal, severe omission or major slowdown occurred on
12 MLX and eight Metal requests. Only two of the 16 Korean project pairs
delivered on both sides. Mandarin delivered on all eight pairs, with
two additional slow Metal readings and similar median durations.
These studies used different selection rules and endpoints. Pooling
their counts, treating a refusal as an intact reading or discarding all
refused pairs would answer the wrong question. The losses on individual
recordings are enough to keep the hold. Neither study measures general
failure rates across all users.

There is also direct evidence of a shared vulnerability. In the
[four delivered Korean pairs](metal4-mlx-audio-comparison.md#first-missing-words-against-shipped-321),
passage 3 lost 22 whole words on MLX and 30 on Metal by the same alignment
rule. This confirms that substantial omissions can occur on the released
engine. It does not explain away the two additional Metal losses on K2
and K4, where the shipped readings had zero whole-word deletions.

## What the upstream implementation establishes

[Qwen's technical report, sections 2 and 4](https://arxiv.org/html/2601.15621v1)
distinguishes the semantic first codebook from 15 acoustic residual books.
Its 12 Hz model runs at 12.5 groups per second. The [actual Talker code](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py)
explains why an acoustic choice can affect **content**. The predictor
starts from the last Talker state and primary embedding. It generates the
remaining codes in order. The Talker receives their embedding sum including
the primary, plus the next text row or pad. This happens before the next
primary or EOS decision. The waveform never enters that recurrence.

The [CustomVoice generation config](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/blob/fde9314ef0a9146d0ef5f991f1de868e3d78fabe/generation_config.json)
samples both stages with temperature 0.9, top-k 50 and top-p 1. The
primary repetition penalty is 1.05. Raising Vocello's 2,048-group cap to
the upstream default of 8,192 would leave these natural EOS decisions
unchanged. The [upstream wrapper](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py)
uses full text by default for CustomVoice and Design. Audio streaming
and how text reaches the model are independent choices.

**An important benchmark limit.** Qwen's long-text study used Aiden in
Chinese and English, with texts spanning 200–2,000 words. Table 10 gives
2.356 and 2.812 WER for the 12 Hz 1.7B model. The lower numbers highlighted
in the prose concern the 25 Hz system. The paper does not establish
Korean long-form reliability, the frequency of extreme slow readings or
equivalence after hybrid quantization. See the [weight comparison](qwen3-tts-weights-and-limits.md#what-conversion-changed)
for what survived conversion exactly.

### Follow reported bugs through to their fixes

| External evidence | Mechanism and applicability |
| --- | --- |
| [MLX Audio #1002](https://github.com/Neywa-Labs/mlx-audio/issues/1002), [merged #1036](https://github.com/Neywa-Labs/mlx-audio/pull/1036) and [diff](https://github.com/Neywa-Labs/mlx-audio/pull/1036/files) | The other implementation fed one text token per acoustic frame. Full-text prefill with audio still streaming reduced two Chinese readings from 18.32 and 17.12 s to 9.04 and 8.96 s. The author used reconstructed text, an 8-bit checkpoint and different sampling settings, and could not reproduce fixed-seed nondeterminism. The downstream [SpeechRail observations](https://github.com/hrygo/SpeechRail/issues/308) concern the same incident. Count it once. |
| [Qwen #55](https://github.com/QwenLM/Qwen3-TTS/issues/55) and [MLX Audio #882](https://github.com/Neywa-Labs/mlx-audio/issues/882) | The reports describe damaged final words or syllables. The latter used Base with reference text. Neither establishes a 24–60-word loss on CustomVoice or identifies the terminal code history. |
| [vLLM-Omni #4576](https://github.com/vllm-project/vllm-omni/issues/4576) and [#6158](https://github.com/vllm-project/vllm-omni/issues/6158) | Long garbled output on very short counting inputs and repeated codes without EOS differ from a slow traversal of the requested words. M reached the final unit near 32.14 s and emitted EOS at 32.32 s. |
| [Frozen sampling report](https://github.com/huggingface/speech-to-speech/issues/646) and [MLX fix #3828](https://github.com/ml-explore/mlx/pull/3828) | An earlier MLX version captured the wrong thread's random state during compilation. Vocello's tagged comparison used MLX 0.32.3, verified request-local keys and reproduced the signed PCM. This is a poor match for the observed differences. |
| [Qwen #239](https://github.com/QwenLM/Qwen3-TTS/issues/239) and [Beyond the Benchmark](https://arxiv.org/html/2610.23678v1) | Long Base Clone acceleration and reference-dependent timing in English are adjacent evidence. These Built-in failures have no reference recording or transcript. |

For M the [actual Metal assembly](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift#L692)
already overlays text and text EOS with codec pad, then text pad with
codec BOS. The [verified prompt](metal4-mlx-audio-comparison.md#stage-a-decision)
had 29 rows for 18 target tokens and pad from query 1. The upstream fix
weakens the argument that #1002 independently reproduces our **same**
fault. For K2 and K4, switching to that policy would run against the
[earlier Korean screen](qwen3-tts-prompting-guide.md#31-long-takes-drift-the-mechanism-and-the-measurements),
where a blanket switch lost 32–44 seconds of speech. The [fixed-history
layout exchange](metal4-mlx-audio-comparison.md#text-sensitivity-near-the-stop)
also preserved both stops. Neither observation rules out all conditioning
interactions on free readings.

## What the speech research changes

### Alignment, ending and speaking rate are different questions

[Attention-Constrained Inference](https://arxiv.org/abs/2404.19723) found
that selected attention heads track text in decoder-only TTS.
[Monotonic alignment training](https://arxiv.org/abs/2406.17957) addresses
repetitions and omissions in a different model. They motivate looking for
skipped or repeated spans. Neither establishes that every early EOS follows
a backward jump or that forcing attention forward preserves speech.

[Taming Long-form Text-to-Speech, Table 3](https://arxiv.org/html/2609.16989v1)
tested 144 call-center prompts across ten seeds per system, including
1.7B CustomVoice. Below 500 words, baseline mean and worst-of-ten WER
were 2.6 and 5.0. Always constraining attention gave 2.7 and 5.3.
At 1,500 words or more the baseline reached 29.9 and 47.8. Local rollback
and regeneration helped especially there. K2 and K4 contain about 100
words each. An intervention that works for a multi-minute skipped span
can disturb short, otherwise healthy readings. Rollback also assumes
unpublished audio can still be replaced.

[AFTER, sections IV-A and IV-B and Appendix D](https://arxiv.org/html/2612.21839v1)
offers a more relevant distinction. The authors model attention patterns
per head and adjust them softly during decoding. They tested **Base**
1.7B with English and Chinese prompts. They selected heads for each input
mode and used gentler suppression for interleaved text. In their long-form
subset, English word error and Chinese character error changed as follows.

| Text input | Unmodified | Hard window | Soft control |
| --- | --- | --- | --- |
| Full text | 6.61 / 10.57 | 7.57 / 10.18 | 6.10 / 10.08 |
| Interleaved | 8.48 / 16.88 | 6.76 / 13.82 | 6.31 / 14.17 |

The hard window made English worse on full text and beat soft control
on streaming Chinese CER. The authors selected the lower-error of two
recognizers per recording. These are paper-specific outcomes on a
different checkpoint. They supply no Korean calibration, tail-risk
estimate or Metal performance result.

**Implication for our recordings.** Vocello's [five-head estimate](qwen3-tts-guide.md#where-the-model-attends-as-speech-progresses)
uses peaks selected on Japanese controls. Four heads share a layer.
The results with one and nine heads support the broad timing pattern.
Agreement cannot certify word completion or exclude a change in how much
attention remains on upcoming text. In [K4's four paths](metal4-mlx-audio-comparison.md#korean-progress-on-four-histories),
all reached the fourth sentence in order. The failing path reached its
last token and stopped. K2 stopped inside sentence nine. These are poor
matches for a jump over a paragraph followed by resumed reading.

### A rate signal can survive many different code choices

[Controlling Speaking Rate in Autoregressive TTS](https://arxiv.org/html/2609.33810v1)
distinguishes estimating speed from a hidden state and changing speed by
editing that state. In 0.6B Base, rate was measurable across many layers,
while interventions worked most strongly around the middle. Transferring
a block number or learned direction to 1.7B CustomVoice is unsupported.
The practical implication is narrower. A late layer that changes an ID
may be reporting a pace established earlier.

[SCIC](https://arxiv.org/html/2609.39088v1) found that early residual
books transferred much of the energy signal, while pitch depended on a
deeper combination. The authors studied codec contributions and adapted
models. They did not identify a universal speed or stop token. For K4
[replacing book 1](metal4-mlx-audio-comparison.md#korean-final-group-feedback)
alone could remove the immediate stop, but the reverse swap never induced
one by itself. For Mandarin, substituting 193 changed 10–14 of the next
14 residuals. Those outcomes measure the consequences of a changed
history. They cannot assign a fixed meaning to 193 or prove that a pitch
or energy defect caused an omission.

## How to interpret disagreement between engines

### Same seed, same draw and same distribution answer different questions

The [released MLX sampler](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/random.cpp#L362-L395)
uses a cumulative distribution for this shape. [Metal](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L2612)
indexes Philox by frame and book and accumulates weights in code order.
Equal numeric seeds generate different draws. Even when we supply the
same draw, moving probability between **earlier** IDs can move the interval
containing the draw. The probability of the chosen ID may barely change.

For example, on [M7's identical prefix](metal4-mlx-audio-comparison.md#mandarin-pace-after-changing-code-193)
the entire Metal interval for 193 selected 229 on MLX. The entire MLX
interval for 193 selected 138 on Metal. This can happen even though the
two engines allocate almost the same probability to 193. Code order
affects which choices disagree at a shared draw.

The [coupling identity in Levin, Peres and Wilmer, Proposition 4.7](https://www.stat.berkeley.edu/~aldous/260-FMIE/Levin-Peres-Wilmer.pdf#page=66)
gives the smallest possible chance of disagreement when pairing draws
while preserving both distributions. It is their total variation distance
(TV), half the sum of the absolute probability differences. For the
[6,333 retained primary comparisons](metal4-mlx-audio-comparison.md#why-the-audio-codes-diverged)
the following are conditional averages over saved rows.

| How the choices are paired | Expected disagreement | Interpretation |
| --- | ---: | --- |
| Maximum possible agreement, calculated separately on each row | 1.26% | Distribution differences make at least this much disagreement unavoidable on average. |
| Same uniform draw and ascending code order | 3.40% | About 2.14 percentage points above the minimum come from the pairing rule. |
| Independent uniform draws, one per engine | 42.32% | The same calculation drawing twice from one engine averages 42.30%. |

The last comparison is an expectation. It does not prove the actual
random streams are independent. Likewise, forcing identical draws can
isolate a calculation difference without establishing how much that
difference matters to speech. [Coupled token generation](https://arxiv.org/html/2502.01754v1)
and [paired continuations](https://arxiv.org/html/2612.10605v1) explain
why shared randomness helps most when the paired outcomes correlate.
Their applications are language tasks. They give no reason to replace
the production sampler. [Sequence-level TV research](https://arxiv.org/html/2607.19510v1)
also distinguishes per-step discrepancies from a distance between complete
generation distributions. Adding the per-step percentages would be invalid.

### The missing link is the outcome after each possible choice

Let a history include the request, all earlier groups, and any codes
already selected in this group. At that history a useful diagnosis needs
three quantities.

1. How often does the engine reach this history?
2. Which choices receive more or less probability here?
3. Given each choice, how often does the rest of the reading fail?

The [performance difference lemma](https://lucasjanson.fas.harvard.edu/courses/15a.pdf#page=56)
gives a way to separate these effects. In a finite reading, hold the
continuation policy fixed for each comparison. Weight each change in
choice probability by the subsequent chance of failure, then by the
chance of visiting the history under the other policy. Summing over
all steps and histories would account for the difference in failure
probabilities. This assumes a common representation of history, the
same failure definition and a terminal outcome for every path. EOS
ends the path. Treat a refusal explicitly when defining the outcome.

Our saved cases let us examine **parts** of this expression. They were
selected after observing the outcomes. One saved continuation for a code
does not give its average over future draws. The next two calculations
use only the available information. They are retrospective diagnostics,
with no new acceptance thresholds.

## How much can code 193 explain in Mandarin?

**The preceding primary matters.** M and M7 have exactly the same
first 16 codes. Their next primary differs. Within each engine the Talker
has the same earlier history, but the predictor now receives a different
primary embedding. M5 has a different first group. Each cell below gives
Metal / tagged MLX probabilities on the same **Metal** prefix.

| Reading | Probability of first 16 codes | Next primary | Probability of that primary given the first group | Probability of 193 given all 17 |
| --- | ---: | ---: | ---: | ---: |
| M | 55.672% / 51.944% | 387 | 6.112% / 6.448% | 36.912% / 36.852% |
| M7 | 55.672% / 51.944% | 1376 | 90.493% / 90.256% | 0.525% / 0.503% |
| M5 | 13.068% / 14.351% | 2042 | 0.304% / 0.302% | 3.248% / 2.942% |

On the shared first group, 193 is about 70 times as probable after
387 as after 1376 on Metal. The corresponding factor is about 73 on
MLX. Both engines give 387 much less probability than 1376. The
same first group also occurred in four faster readings with the M7
prefix. The first group alone cannot distinguish them. The factors
concern **code selection**, with no
estimate of the chance of slow speech after either primary.

**Where the first group gained probability.** On the path shared by M
and M7, Metal gave the recorded choice at book 11 less probability than
MLX (79.02% versus 80.73%). At books 14 and 15 it gave the choices more
(78.40% versus 74.64% and 92.22% versus 88.88%). Each comparison fixes
the preceding books. Together with the other books this makes the same
opening group 3.73 percentage points more probable. The [first actual
split on M](metal4-mlx-audio-comparison.md#paired-prefix-results) still
followed the random draw. A shift in probability and a draw-driven
difference can occur at the same position.

### Separate how often the prefix occurs from the next choice

The [38 saved openings](metal4-mlx-audio-comparison.md#probabilities-of-the-korean-endings-and-mandarin-openings)
reduce to seven distinct 17-code histories. Count each once. For each
engine let `w` be the probability of those exact 17 choices on a given
history and `p` the probability of choosing 193 next. Sum `w × p`
over the seven histories. Anything after that decision is unrestricted.

| Where the prefix weights come from | Use Metal's probability of 193 | Use MLX's probability of 193 | Difference in percentage points |
| --- | ---: | ---: | ---: |
| Metal, covering 79.820% of prefixes by probability | 1.64045% | 1.62329% | +0.01716 |
| MLX, covering 76.023% | 1.60212% | 1.58549% | +0.01664 |

For each fixed prefix, Metal gave 193 slightly more probability on six
and both gave it zero on the seventh. The overall diagonal difference
is +0.05497 percentage points. Changing just the prefix weights accounts
for +0.03781 to +0.03833 points, depending on which engine supplies the
conditional probabilities. Changing just the conditional probabilities
accounts for the remaining roughly +0.017 points. Matching the top-k
rule in either direction preserves this result.

This also explains an apparent reversal in the earlier report. Dividing
the diagonal cells by their different coverage totals gives 2.055% on
Metal and 2.086% on MLX among covered histories. The mix of prefixes
changed. Neither that reversal nor the six positive differences shows
a general bias. The seven histories came from one text and voice.
About 20–24% of prefix probability remains outside them.

### Does switching the entire residual distribution predict a slower take?

Use the saved [one-code substitutions](metal4-mlx-audio-comparison.md#mandarin-pace-after-changing-code-193)
at frame 1, book 1. Keep each reading's later Metal draws. Ask whether
the generated group count reaches at least that reading's original length.
Allow each unobserved choice either outcome, using the bounds below.

| Reading | Original length | Probability covered by choices with known outcomes, Metal / MLX | Metal minus MLX, percentage points |
| --- | ---: | ---: | ---: |
| M | 404 groups | 65.88% / 64.98% | −1.151 to +0.373 |
| M5 | 323 groups | 15.94% / 15.51% | −1.466 to +1.648 |
| M7 | 171 groups | 59.68% / 59.97% | −0.981 to +1.313 |

All three intervals include zero. Asking instead whether the estimated
90% text crossing was at least as late gave the same bounds because
all observed replacements advanced both measures. The substitutions
show influence. The retained options do not establish the direction of
the full distribution's effect. No changed Mandarin branch was assessed
for sound or wording.

## What if only one Korean primary distribution changed?

### Start with three K4 paths that picked the same final primary

This is the most informative comparison for a joint review. Read **across**
each row to compare engines holding history fixed. Read **down** a column
to see what happens when the history changes.

All three paths share groups 0–319. At 320 the original Metal take chose
233. Two [saved interventions](metal4-mlx-audio-comparison.md#one-decision-at-a-time)
changed that choice and let the residuals and subsequent groups evolve
with the original later draws. All three then selected primary 110 at
321. We looked up the probability of EOS **after filtering** at query
322 on those exact histories using each engine's own rules.

| Primary at 320 → 321 | Metal EOS | MLX EOS | Decision on both score sets | Observed Metal duration | Sentence alerts |
| --- | ---: | ---: | --- | ---: | ---: |
| 233 → 110, original | 94.53% | 95.35% | Stop | 25.76 s | 7 |
| 135 → 110 | 57.76% | 65.78% | Stop | 25.76 s | 7 |
| 535 → 110 | 24.48% | 24.09% | Continue | 72.32 s | 0 |

The decision in each row held under both saved draws and both top-k
rules. Only Metal generated these continuations. The MLX column is a
conditional calculation. The 72.32 s branch still warned in Fast QC.

On the two changed paths, **10 of 15 residuals at group 321 differed
from each other**. Their group 320 residuals and accumulated states also
differed. The 70-point swing in Metal's stop probability between the
original and the long branch is much larger than the within-row gap
between engines. This isolates a failure of the primary-only explanation.
It cannot assign the effect to one residual, one layer or a particular
phonetic cue. The [separate final residual exchange](metal4-mlx-audio-comparison.md#korean-final-group-feedback)
held the earlier history fixed and demonstrated sensitivity to those
residuals, including interactions with the recipient history.

### Bound the contribution from each primary decision

Compare Metal and tagged MLX **only for the choice named in each row**.
Both get the identical recorded history. Whichever code is selected,
Metal supplies the rest of the reading with the saved later draws,
including all 15 regenerated residuals. The original choice and three
[native alternatives](metal4-mlx-audio-comparison.md#one-decision-at-a-time)
have recorded outcomes. Choosing EOS immediately also has a known end.

Use two timing questions. Does generation stop by the original final
query? Does it stop within four seconds after that query or earlier?
The second question uses the existing distinction between short extensions
and those longer than four seconds. Neither asks whether words were
correct. K1 intentionally uses its own complete ending as a control.

| Case and query | Known probability, Metal / MLX | By original end, percentage points | By original end plus 4 s, percentage points |
| --- | ---: | ---: | ---: |
| K2 · 617 | 93.53% / 93.70% | −0.088 to +0.150 | −0.088 to +0.150 |
| K2 · 618 | 97.53% / 97.72% | −0.346 to −0.156 | −0.346 to −0.156 |
| K4 · 320 | 98.21% / 98.11% | −1.809 to −1.667 | −1.809 to −1.667 |
| K4 · 321 | 97.51% / 97.52% | −0.055 to +0.059 | +0.114 to +0.228 |
| K1 · 853, intact | 82.05% / 82.57% | +0.468 to +1.394 | −0.721 to +0.205 |

**How to read the sign.** Positive means more probability of ending by
that cutoff under Metal's choice distribution. These are bounds over
missing choices for one fixed continuation per code. They are neither
confidence intervals nor percentages of omitted words.

- **K2.** At query 618 Metal gave immediate EOS 2.470 percentage points
  less weight and code 842 about 2.124 points more. With these later
  draws 842 led to the stop one step later. Even the upper bound is
  negative. At 617 the direction remains unknown.
- **K4.** At 320 the two known branches ending on time used 233 and
  135. Metal moved about −1.960 and +0.271 points respectively. The
  effect stays negative after including immediate EOS and all unknown
  choices. At 321 one alternative added 0.88 s and retained all seven
  alerts. Counting that branch changes the conclusion. A continuation
  that lasts a little longer can still omit the same sentences.
- **K1.** Metal puts more weight on finishing by the original end even
  on the intact control. That sign alone cannot diagnose missing speech.

Do not add the rows. A change at 320 can replace the entire history
underlying the 321 calculation. These results weaken a claim that Metal's
last primary distributions consistently favor premature stopping. They
leave earlier state formation, residual choices and the frequency of
reaching vulnerable histories open.

### How to check the bounds

For each code `c` in the union of eligible IDs let `d(c)` be Metal's
post-filter probability minus MLX's, using zero for excluded IDs.
Each code has the same continuation in both columns. Let `K` be the
sum of `d(c)` over known codes where the stated timing event occurs.
For unknown outcomes, the smallest possible difference adds just
the negative differences and the largest adds just the positive ones.

```text
lower = K + sum(min(0, d(c)) for unknown c)
upper = K + sum(max(0, d(c)) for unknown c)
```

Multiply by 100 for percentage points. The endpoints above round
outward to 0.001 points. The bound can be narrow even with missing
codes if both distributions give those codes similar probabilities.
Both endpoints must lie within plus or minus TV. Repeating the arithmetic
with both engines keeping cutoff ties and both keeping exactly 50
preserved every sign conclusion, including the intervals spanning zero.

**Provenance.** The read-only calculation used the retained
`ending-risk-dec22-01` inventory (SHA-256 prefix `af11b67a88d64bd5`).
Use the Korean primary and Mandarin primary and residual processed score
tables from attempt 01. Map each score row by case, query and book using
its metadata. Normalize the finite scores by subtracting the maximum,
exponentiating and dividing by their sum in double precision. Compare
fields 00 and 11 for each engine's own scores and filter, then 00 and
10 or 01 and 11 for a common filter. All results assume ideal uniform
sampling at the selected decision.

Checks verified file digests, original prefix equality, selected
probabilities against the saved likelihoods, and the two equivalent
calculations of the interval endpoints using signed differences and TV.
Use the complete native **code histories** for lengths.
The Korean replay inputs were truncated to the original end, and branch
file order differs from probability rank. Both assumptions failed during
initial inspection. The final calculation matched each branch by the
actual changed code, checked the entire saved prefix and verified its
length against the original branch result. Mandarin used the complete
saved swap histories and their original stop flags. Recomputing the
tables requires the private archive. No additional harness was added.

## What would change the diagnosis

### What remains plausible in Metal

[The Silent Hyperparameter](https://arxiv.org/html/2605.19537v1) shows
that inference backends can change benchmark outcomes even when weights
and hardware are held fixed. Its text models and CUDA findings give no
effect size for speech on Apple hardware. [PyTorch's numerical accuracy
notes](https://docs.pytorch.org/docs/main/notes/numerical_accuracy.html)
explain how reduction order alone can alter a result. Compare a kernel
against its specified operation before treating different rounding as a
defect. The [widened MLX experiment](metal4-mlx-audio-comparison.md#activation-precision-in-the-released-mlx-engine)
made early scores much closer to Metal without reproducing M's slowdown.
Its short Korean inputs could not settle K2 or K4.

[Apple's intrapass synchronization guidance](https://developer.apple.com/documentation/metal/synchronizing-stages-within-a-pass)
matters if a dispatch reads a buffer written by a prior dispatch or blit.
The single-request path has a [device barrier after audio plus text](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L1840)
and [waits for the hidden-state copy and sampling dispatch](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L1891)
before starting the predictor. A barrier cannot establish which address,
offset or values the consumer read. The [repaired projection bindings](metal4-mlx-audio-comparison.md#projection-repair)
concern transformer skip connections. The 15 residual codes in this
report are a different input. The previous defect supplies no evidence
that the codec handoff is corrupt.

### Decision for each open question

| Hypothesis | Current judgment | Evidence that would change it |
| --- | --- | --- |
| H2 · Shared sensitivity to earlier speech | Best supported mechanism for these individual recordings. The extra risk attributable to Metal remains unknown. | A reproducible implementation discrepancy that increases probability on harmful alternatives across comparable histories would strengthen H1. Refusals and intact controls must stay visible. |
| H1 · Systematic implementation effect | Plausible. Different scores can affect a fixed draw. Neither timing calculation shows a consistent shift toward both failures. | Identify the affected operation and first query. Show that the effect moves probability toward choices with worse speech under the same history, with a predicted recovery and a protected control. A repeatable implementation defect and an empirical tendency toward worse readings are distinct claims. |
| H3 · Incorrect live input | Less supported. Stored values and arithmetic outside the live handoff agree in the reported checks. A live input remains unobserved. | A disagreement between the value produced and the value actually consumed, for the same IDs, text or pad, cache position and specified arithmetic. A change first observed before a group's feedback cannot have been caused by that feedback. |

### Where to look if new evidence appears

**Korean first.** Ask whether the model treats acoustic cues near a word
ending as a complete utterance. [K2](metal4-mlx-audio-comparison.md#why-the-audio-codes-diverged)
already puts about 70% on stopping at query 618 on both
engines. In K4 raw EOS rises from 0.0200% to 92.12% after group 321.
The [same final group transferred to other histories](metal4-mlx-audio-comparison.md#korean-final-group-feedback)
produced very different stop probabilities. [Reversing the following sentence](metal4-mlx-audio-comparison.md#text-sensitivity-near-the-stop)
had little effect even on complete readings. These facts favor looking
for a change in the earlier state that makes terminal-sounding feedback
likely. A useful new lead must explain what changes **before** that rise
and why it spares K1. If the evidence concerns only the last EOS draw,
the same-history comparison already answers it.

**Mandarin second.** Ask why a slow pace persists across the middle of
the text. M spent 250 frames moving from the first quarter to 90%.
[Changing the first residual of group 1](metal4-mlx-audio-comparison.md#mandarin-pace-after-changing-code-193)
shortened that span to 96–122 frames, but changing later draws can
reverse the effect. A useful lead should predict delayed progress across
more than one opening and distinguish the faster readings with the same
first group. A proposed explanation based solely on ID 193, a sentence-end
threshold or excess trailing silence fails those tests.

**One next action for a joint review.** Start with the [three K4 paths](#start-with-three-k4-paths-that-picked-the-same-final-primary).
Any claim that the primary itself triggers the stop must explain why the
third row continues. A claim about faulty arithmetic must also explain
why both engines agree within each row. Use the following test for a
proposed cause before authorizing more work.

> On case ___ at query ___, operation ___ should produce ___ but produces
> ___. That should affect ___ in the spoken result, while control ___
> should remain unchanged. Evidence ___ would disprove the explanation.

No current source fills those blanks for a Metal defect. Keep the
[recovery decision](metal4-mlx-audio-comparison.md#recovery-sequence)
in force. Preserve sequential streaming, current sampling and the public
3.2.1 release. Full-text changes, attention masks, rate steering, retries,
training and precision sweeps lack evidence for a safe production change.
The research does not trigger a new QC program, a device baseline or a
4.0 release.
