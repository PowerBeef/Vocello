---
status: active
owner: backend-and-platform
reviewed: 2026-12-17
summary: Two-seed Mac preference experiment, localized wording and phoneme checks, slow delivery and synthetic speaker verification.
sourceOfTruth:
  - scripts/preference_japanese.py
  - scripts/qc/preference_japanese.py
  - scripts/preference_followup.py
  - scripts/preference_gallery.py
  - scripts/qc/preference_probes.py
  - scripts/qc/preference_enrollment.py
  - config/quality-screens.json
  - scripts/preference_pilot.py
  - scripts/qc/preference.py
  - scripts/qc/preference_controls.py
  - scripts/qc/preference_evidence.py
  - scripts/qc/preference_plan.py
  - scripts/qc/voice_render.py
  - scripts/qc/voice_matrix.py
  - scripts/qc/voice_measure.py
---
# December 17 Mac pilot results

**Decision — keep all three models unchanged.** The two-seed pilot
found three recoveries on a withheld recognizer, one in Korean Built-in
and two in Portuguese Design. They do not establish better pronunciation
or delivery. No mode earned a training run. Only 65 of 120 groups
provided two usable takes. Seven of 20 synthetic reference pairs
qualified, leaving four languages without any Clone audio.

The [follow-up](#follow-up-on-the-four-limitations) found useful local
wording evidence and 26 candidate Built-in reference pairs. It also
found four preferences for an omitted word, conflicting Portuguese
phone results and no supported Japanese enrollment. The [Japanese
diagnosis](#japanese-enrollment-diagnosis) found a shared spelling
difference and two likely changes in the spoken reading. Hold
training and retain all existing product checks.

[Research rationale](qwen3-preference-research.md#proposed-experiment-in-decision-order)
and [registered diagnostic](../../config/quality-screens.json) apply.
The original source decision stands. All recordings and text families
in this study remain evaluation-only.

## Phase 1. What the controls support

At `62d896c7` the challenge `dec17-pref-controls-01` held the public
audio and recognizer outputs fixed while changing the expected reading.
Recognizer A nominated a unique exact match. Recognizer B had to
independently match it and miss the alternative. We compared 1,141
recordings in ten languages against each of six changes and a normalized
control. The rule chose the original on 257 recordings for each change,
abstained on 884 and never chose an altered script. The normalized
control produced 257 ties and 884 abstentions.

| Language | Original selected / tested for each alteration | Recorded family IDs |
| --- | ---: | ---: |
| Chinese | 45/93 | 36 |
| English | 73/119 | 44 |
| French | 4/99 | 33 |
| German | 3/118 | 52 |
| Italian | 0/108 | 27 |
| Japanese | 33/160 | 1 |
| Korean | 32/115 | 66 |
| Portuguese | 1/87 | 20 |
| Russian | 58/160 | 1 |
| Spanish | 8/82 | 28 |

The six changes used different text, substitution, extra speech, omission,
middle and ending edits. Their identical counts reflect the exact-match
requirement. They are repeated challenges to the same recordings.
The descriptive Wilson interval for zero reversals per 1,141 trials
is 0–0.34%. Restricting to the 257 decisions gives 0–1.47%.
Neither is a population guarantee. Family IDs can recur and FLEURS
does not identify independent speakers here. Neither changed scripts
nor recognizer agreement proves the sound is correct. Italian lacked a
positive control and could not earn a preference label. Portuguese
coverage was especially sparse.

The original control replays also exposed limitations of reward signals.

- `dec16-wording-01` flagged 138 substitutions and 537 ending changes
  among 1,127 originally quiet controls. Normalization alone triggered
  nine alarms. A quiet result cannot certify the words.
- `dec16-instruments-01` identified all 15 ordinary check contours.
  On difficult signals, 216 of 1,296 retained voiced frames still had
  octave errors. These frames are correlated. Keep lexical tones and
  accent separate from register.
- `dec16-speakers-03` accepted a rival on 21 of 279 whole-clip
  target-absent checks. The frozen similarity boundary of 0.4787978
  is an advisory exclusion alongside rank, never proof of identity.
- `dec16-wave-01` found 140/160 Japanese and 88/160 Russian inserted
  dropouts. Padding preserved the interior dropout on all 320 clips.
  Level changes alone altered peak measurements. These tests do not
  establish audibility.

## Phase 2. What the second seed bought

At `1480cfbb`, `dec17-pref-01` took 1,263.9 seconds (21 minutes
4 seconds) including planning, generation and scoring, excluding the
optimized build, separate controls and replay. This was a diagnostic
run with the production Speed weights, standard marking and Fast QC.
No product, sampling or scoring threshold changed.

The private plan used 90 fresh sentences from the pinned CC0 sources
and ten newly authored Chinese lines. We excluded the original pool,
legacy scripts, the protected reserve frame, 268 exposure manifests
and earlier planned development texts. Requests used 60 distinct
target texts and 40 synthetic source texts. Related conditions and
seeds on one target do not multiply the independent text count.

| Target mode | Delivered / planned, excluding repeats | Two eligible takes / groups | First exact → either exact, paired groups | Wording preferences | Second take wins |
| --- | ---: | ---: | ---: | ---: | ---: |
| Built-in | 80/80 | 31/40 | 13 → 16 | 2 | 1 |
| Voice Design | 79/80 | 22/40 | 19 → 22 | 2 | 2 |
| Clone | 27/80 | 12/40 | 10 → 10 | 0 | 0 |
| Total | 186/240 | 65/120 | 42 → 48 | 4 | 3 |

Both eligible takes had to reach EOS, resolve the expected language
and pass Fast QC. Of 186 distinct target waveforms, 151 passed and
35 warned. The 65 paired groups covered 39 target families. Across
all 120 groups, 45 first draws and 59 groups with either seed met
both exact transcripts and eligibility. Eight of those 14 potential
recoveries had only one eligible take. They cannot show that an
independent selector chose between two usable outputs.

**Audit the selector separately.** A nominated 24 unique eligible
exact matches. Fifteen were second draws. Nine of those lacked a
usable first draw. Among the six comparable switches, B gained three
exact matches, lost zero and was unchanged three times. Across all 120
groups the fallback to the first take produced 70 stable, three gains,
zero losses and 47 unavailable comparisons. B was withheld from
nomination. Its agreement is part of the final preference rule, so it
cannot also validate those final labels independently. Two recognizers
can share errors. Even assuming independent gains, three wins and zero
losses give a one-sided sign-test probability of 0.125.

The stricter rule also required complete signals, distinct PCM, an
eligible control language, a duration ratio at most 1.25 and the
applicable identity and reference-overlap guards. It recorded four
wording preferences, 38 ties, 70 abstentions and eight groups with
neither take usable. This last category can include warnings. It does
not imply two audible failures. A preference is a candidate for
investigation only.

| Preferred take | Independent observations and limits |
| --- | --- |
| French Built-in, neutral, seed 1 | Better phone score and speaker margin. Already the first take. |
| Korean Built-in, higher register, seed 2 | Both ASRs and the phone score improved. The neutral counterpart lacked exact wording, so instruction success remains unresolved. |
| Portuguese Design, higher register, seed 2 | Better phone score but the opposing reading lacked exact wording. Pitch adherence remains unresolved. |
| Portuguese Design, faster, seed 2 | Both transcripts recovered. Phone error rose from 0.3333 to 0.3725. The take lasted 4.0 seconds versus 3.2 for the first and 4.64 for its slower counterpart. Preserve the conflict. |

Without the Fast QC filter, simply switching every paired delivery from
seed 1 to seed 2 recovered nine dual matches and lost eight. Seeds
are controls, never a global tuning recommendation.

### Language coverage

Each cell shows the number of eligible primary takes out of eight.
The parentheses count how many of the four groups had an exact first
take → an exact match on either take. A cell with zero eligible takes
cannot test preference. These small counts describe coverage only.

| Language | Built-in | Design | Clone |
| --- | --- | --- | --- |
| Chinese | 5 (2 → 2) | 6 (3 → 3) | 0 (unavailable) |
| English | 8 (2 → 2) | 8 (4 → 4) | 8 (4 → 4) |
| French | 8 (2 → 2) | 6 (3 → 4) | 4 (0 → 0) |
| German | 6 (2 → 3) | 5 (2 → 3) | 0 (unavailable) |
| Italian | 6 (2 → 2) | 5 (2 → 3) | 0 (unavailable) |
| Japanese | 7 (0 → 0) | 8 (3 → 4) | 0 (unavailable) |
| Korean | 8 (2 → 3) | 1 (0 → 0) | 2 (0 → 0) |
| Portuguese | 7 (1 → 2) | 6 (0 → 3) | 4 (2 → 2) |
| Russian | 8 (0 → 1) | 6 (2 → 3) | 4 (2 → 2) |
| Spanish | 7 (2 → 2) | 4 (1 → 3) | 4 (2 → 2) |

## Delivery, reference coverage and failures

- On matched wording, Built-in register moved as requested in four
  of 40 planned comparisons, reversed in three and moved less than a
  semitone in three. Thirty were unavailable. Design register moved
  as requested in 16/20 and speed in 13/20. The rest were unavailable.
  Speed used a 10% duration-ratio contrast. This diagnostic includes
  warnings and does not resolve naturalness or prompt fidelity.
- Slow-speech flags appeared on 7/20 deliberately slow Design readings
  and 0/20 faster readings. Excluding every warning can suppress a
  requested trait. Keep product safeguards unchanged. Compare warning
  types against requested behavior before using any as a reward.
- Forty Design sources delivered. Seven pairs met the reference text
  and identity conditions, six met only the text condition, four only
  the identity condition and three neither. A second reading of the
  same description is an unreliable identity anchor. Both Clone routes
  were withheld when a reference failed. Fifty-two primary requests
  and seven repeats remained missing. The six languages with Clone
  deliveries were English, French, Korean, Portuguese, Russian and
  Spanish. Do not extrapolate to Chinese, German, Italian or Japanese.
- A German Design and a Korean transcript-backed Clone request were
  refused. No retries. All 23 available repeats reproduced PCM. Seven
  more repeated the missing-reference condition. The four-seed extension
  was ineligible on controls, references and repeat coverage.
- The three `voice-matrix` runs `20261217-234324-ae32`,
  `20261217-235738-93db` and `20261218-000033-0650` covered 40, 179
  and 30 files respectively. Execution completed, scoring identities
  were current and runner failures were zero. All strict gates returned
  4 (`NOT_ASSESSED`). Cache-only pilot replay reproduced the output
  byte for byte and the wording control replay matched its receipt.

**Decision after the pilot.** Improve the measurement first. Prioritize independent
reading alternatives for Italian and Portuguese, phoneme-level evidence
on the four contrasts, requested versus unintended slow delivery and
a stable, separately verified synthetic enrollment source. Preserve
these results before any new study. No larger teacher, training,
automatic selection or iPhone validation is justified by this panel.

## Reproduce privately

Use the [host procedure](voice-controls.md#before-running-a-command).
The CLI requires the repository Python and the ignored private inputs.
Use `scripts/preference_pilot.py --help` through that interpreter.
Replay never generates audio. The original participant-free controls
and measured session are immutable.

```sh
PY="$(python3 scripts/select_python.py)"
QVOICE_LEAD_ONLY=1 "$PY" scripts/preference_pilot.py verify-controls --session dec17-pref-controls-01 --source dec16-fleurs-01
QVOICE_LEAD_ONLY=1 "$PY" scripts/preference_pilot.py replay --session dec17-pref-01
```

For another study, `controls` writes a new challenge receipt.
Register its digest, input identity, rule and reason on a clean
checkpoint before `collect`. Use the approved private source folder
with matching briefs and Chinese input, a new session ID and the
registered controls ID. Already exposed texts cannot be reused as
fresh draws. A new source requires a revised registration. Build via
`scripts/build.sh cli-optimized`. Keep all raw outputs private.

## Follow-up on the four limitations

At `c53fd207`, `dec17-pref-follow-01` used the original audio, seeds and scores. `scripts/preference_followup.py`
checks the parent receipts, complete manifests, current evaluator identities,
render records, waveform hashes and synthetic source links. It never plays or
generates speech. Only the local secondary speaker verifier needs new inference.
The checks are exploratory. They have no effect on product decisions or the
original pilot's eligibility.

### Local evidence in long readings

Italian and Portuguese had 3,698 and 2,897 expected words respectively.
Each recognizer ran on all 195 recordings. In Italian A matched 11 whole
passages and B matched five. They never matched the same entire passage.
In Portuguese A matched five and B matched three, including one shared match.
Removing spaces and accents alone still left B at five and four.
Keep all lexical distinctions in the decision.

Split from the first word into disjoint five-word blocks. Leave the short
remainder in the alignment. In each block independently substitute, drop
or add one word in the middle of the expected text. The novel word comes
from the original predetermined distractor, never from recognizer output.
Align each version against the full unchanged transcript. Take the least
and greatest edit counts across every minimum-cost alignment. Abstain on
a possible but uncertain exact match. A nominates one exact span and B
must confirm it and reject the alternative. Challenge that rule with two
identical and two wrong alternatives as well.

| Language | Blocks supporting original / tested | Recordings with support | Family IDs with support | Wrong preference on removal | Untested tail words |
| --- | ---: | ---: | ---: | ---: | ---: |
| Italian | 356/698 | 100/108 | 27 | 3 | 208 |
| Portuguese | 243/546 | 77/87 | 20 | 1 | 167 |

The same 599 blocks supported the original against each of the three
alterations. For additions and substitutions the other 645 blocks
abstained. For removals, 641 abstained and four selected the shortened
reading. With neither correct, the shortened alternative won three
times in Italian and once in Portuguese. Identical alternatives yielded
599 ties and 645 abstentions. These tests share blocks and must not be
pooled. Even a joint exact match can favor an omission against the
recorded script. This test cannot tell a reader omission from a shared
recognizer error.

These are repeated interventions on the same recordings. The blocks
are correlated and the source passages may be imperfect. A localized
match cannot clear a missing ending, an untested remainder or a failed
whole-passage control. Preserve the Italian exclusion from the pilot.

### Phone evidence for the four wording preferences

Recompute each preference with both phone recognizers and the cached
pronunciation, including optional French phones and the existing near-match
rule. Reproduce the original primary error rate before comparing the second.
For each expected phone position count a shared error when both recognizers
align it to a deletion or a substitution beyond the near-match threshold.
Insertions contribute to the rates separately. The two recognizers can
disagree on what sound replaced an expected phone. All positions refer
to a computed pronunciation and one alignment per recognizer.

| Preferred take | Primary error rate, other → preferred | Secondary error rate, other → preferred | Shared errors resolved / new / persistent |
| --- | ---: | ---: | ---: |
| French Built-in neutral | .5000 → .2500 | .2500 → .0714 | 3 / 0 / 0 |
| Korean Built-in higher | .4545 → .4318 | .4773 → .4091 | 3 / 2 / 14 |
| Portuguese Design higher | .4688 → .3906 | .3438 → .3594 | 4 / 4 / 12 |
| Portuguese Design faster | .3333 → .3725 | .3529 → .3529 | 8 / 8 / 6 |

The French result is the strongest agreement, but it was already
seed one. In Korean both rates fell while 14 shared error positions
persisted. For the higher Portuguese reading the secondary rate rose.
For the faster Portuguese reading the primary recognizer found four
fewer deletions and six more substitutions. The second found four
fewer deletions and four more substitutions. The wording improvement
hides a change in error type. Do not infer that a particular sound
was mispronounced from these alignments alone.

### When longer speech reflects the instruction

Pair the slow and fast Design outputs by text and seed. Keep warnings.
Require both transcripts on both takes, the original 10% duration
contrast, at least 10% more speech-frame time on the slow side and
lower vowel-event density from both phone recognizers. Speech time sums the
existing bridged speech mask on a 10 ms grid. This limits the influence
of extra silence. Elapsed event density itself depends on duration.
These are descriptive checks, with no new Fast QC thresholds.

| Result | Pairs | Slow-side rate warning | Fast-side rate warning |
| --- | ---: | ---: | ---: |
| Supported slower delivery | 8 | 3 | 0 |
| Duration contrast without enough active speech contrast | 5 | 1 | 0 |
| Unavailable | 7 | 3 | 0 |

The three supported warnings were two Chinese seeds on one text and
one Spanish take. One of those three also had a separate flag. The
Italian duration-only warning had 7.68 versus 4.32 seconds total,
but 2.08 versus 2.26 seconds of speech frames. The other warnings
lack a complete exact comparison. Keep the original flags and scores
on all seven. Intent is a useful diagnostic annotation. Automatic
suppression would hide other problems.

### Separating reference identity from description

Use all 20 Design pairs and the two neutral recordings of each of the
nine Built-in identities per language from `dec16-register-01`. The
second reading has separate text. Keep every rival. Check the first
reading against the second gallery and reverse the roles. Use the
existing ReDimNet and WeSpeaker exclusive cutoffs (0.4787978 and
0.4971523) and seven-decimal cosine scores. Require both models to pick
the correct unique winner. In a separate test remove the intended
speaker on every trial and count a false match if both accept the
same rival. A stable pair passes both directions
without an agreed rival. For eligibility also require both readings to
last 1–30 seconds, reach EOS in the requested language, pass Fast QC,
have complete instruments and match both transcripts.

| Source | Pairs | Both pick target, forward | Both accept a rival with target absent, forward | Stable both ways | Clean both readings | Both stable and clean |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Voice Design | 20 | 2 | 0 | 2 | 4 | 0 |
| Built-in | 90 | 82 | 7 | 73 | 33 | 29 |

The reverse trials gave the same aggregate correct and absent counts.
When the target was present the verifiers agreed on one wrong Built-in
identity forward. On the earlier public control with the target removed,
the two verifiers accepted the same wrong speaker in 11/279 trials.

The study measured 287 synthetic files locally. Of 40 neutral Built-in
probes on further text, both picked the intended speaker on 39, but
agreed on a rival in three target-absent trials. Of 80 planned Clone
probes, 52 lacked their reference and one was refused. Both verifiers
matched only 5 of 27 delivered probes against the separate enrollment.
A second generated reading of a voice description is unsuitable as a
trusted source for this experiment. No previously withheld reference
was reinstated.

**Challenge the 29 candidates.** At `b00263bb` the separate
`dec17-pref-gallery-01` check reconstructed the ordered index for
all 2,569 archived vectors from `dec16-verifier-01`, checked its
digest and reused those vectors. No new inference was needed. Compare
both neutral texts from `dec16-voices-02` against the second register
gallery of nine. Both texts differ from the enrollment pair. This is
a retrospective challenge on previously observed audio. Keep the
original 40 neutral queries wherever available.

Across all 90 identities by language, one of 180 probes was refused.
Both models picked the intended target on 169/179 deliveries and
agreed on a rival on 16/179 target-absent tests. Within the 29
candidates, 56 of 57 delivered probes matched with no joint rival
acceptances. Retain only a complete pair of probes, correct picks
and no agreed rival in any available challenge, including the earlier
neutral queries. One candidate lost a probe, one missed a correct
pick and one failed the earlier absent-target challenge.

**26 candidate pairs remain, covering nine voices and nine languages in total.**
Counts are English 5, French 5, German 4, Italian 4, Chinese 3,
Korean 2, Portuguese 1, Russian 1, Spanish 1 and Japanese 0.
The private `gallery.json` identifies the supported pairs. These
counts describe the selected subset. They cannot estimate accuracy
on new text or qualify a Clone generation. The probes share texts
across speakers and the earlier neutral queries covered only 20
of 90 pair identities.

Japanese had five stable identities but no pair with two clean
readings. All 18 passed Fast QC. Both recognizers matched all nine
first readings and required edits on all nine second readings.

The two banks have different sizes and different text designs. A
comparison of their raw rates cannot isolate the model effect. These
are synthetic identities. Public controls have already exposed false
accepts. Neither verifier can certify perceived identity or personal
cloning. Keep all audio for evaluation only.

### Japanese enrollment diagnosis

Use `dec17-pref-japanese-01` at `047c02b0`. The original optimized
`voice-matrix-20261216-130422-89ad` execution was complete with a
current scoring identity. Its strict gate returned 4 (`NOT_ASSESSED`).
All nine voices read one shared first script and one shared second
script. These 18 takes cover only two independent texts. Both ASR
families reported Japanese. A whole-file language label cannot
establish every word's language.

**Spelling.** Use the first reading as an unchanged control. On the
second, hold out one voice at a time. Look for a single kanji to
hiragana substitution supported by both transcripts of at least two
other voices, without conflicting forced substitutions. Require the
same index and replacement across all nine folds. An alignment with
multiple possible positions cannot nominate a change. Keep every
other character and punctuation mark intact. Check the isolated
change with the pinned UniDic pronunciation reader and eSpeak.

The 19th normalized character of the second script changed in all
18 alignments. Sixteen transcripts forced the same hiragana letter.
The other two allowed multiple positions. At least seven of eight
other voices supported the same replacement in every fold. The
isolated replacement had zero kana and phone edits. As a diagnostic
comparison only, it reduced total written edits from 58 to 40 and
accounted for all differences in five of the 18 transcripts. Both
transcripts matched the expected pronunciation for **two of nine**
voices. All 18 first-script transcripts already matched as written.

**Acoustic evidence.** Compare the script and each distinct ASR
pronunciation hypothesis against all nine recordings of the same
text, including voices that did not produce that hypothesis. Use
ZIPA and wav2vec2-espeak. Compare PanPhon-weighted alignment costs
and CTC log probabilities from each model's saved frame scores.
Sum the probability of every complete tokenization of the broad
phone string. Abstain on truncation, an unsupported phone string
or a non-finite total. Count a preference only when both measures
on both models favor the same side. The two measures from each
model are correlated.

The second reading yielded 11 different noncanonical phone sequences.
All comparisons had complete coverage. ZIPA needed one tokenization
per path and the second phone model needed 4–16. The following counts
use voices as the unit.

| Second reading | Voices | Interpretation |
| --- | ---: | --- |
| Both ASRs match the dictionary reading | 2 | Consistent with spelling alone |
| Both ASRs give the same different pronunciation | 2 | Both acoustic comparisons favor that alternative on both models |
| ASRs give different phone sequences | 5 | No single agreed alternative, including one case where one ASR matches the script |

The two agreed alternatives deserve separate checks. Positions below
are one-based normalized units and one-based dictionary phones.

- **Possible omission.** After isolating spelling, both ASRs omitted
  hiragana character 25. The proposed reading drops phones 61–62
  of 72, including one vowel. The CTC log probability advantage
  over the original was +14.1 and +15.5 natural log units. One
  other voice with a more extensive ending discrepancy also favored
  the shortened path on both measures. Both models favored the
  original by CTC on the remaining seven voices.
- **Possible substitution.** Both ASRs changed kanji character 16.
  The dictionary phones differ over positions 37–42, with five
  phones replacing six. The alternative gained +3.0 and +4.5
  natural log units. None of the other eight recordings favored
  this path on both measures from both models.

The two spelling-only cases had stable speaker pairs. Comparing
their identities with the existing `dec17-pref-gallery-01` probes
showed two correct matches for one and one missed match for the
other. This retrospective observation cannot promote either pair.

**Limits.** The bracket between the common phone prefix and suffix
describes the difference between two hypotheses. It may contain
several edits and gives no timing or unique location of a defect.
The probability comparison uses the complete utterance. Broad phones
can collapse length, stress and tone. Neither a kana match nor a
phone score proves pitch accent, naturalness, semantic equivalence
or audibility. The ASRs proposed the alternatives on these same
recordings. The saved posterior files were hashed on inspection.
The original runner did not attest those hashes.

**Decision.** Zero exact pairs does not establish nine faulty readings.
The spelling difference alone cannot explain seven of the nine cases.
Keep the original 26 candidates and the Japanese gap.
For a follow-up, preselect fresh Japanese text with unambiguous
readings and disjoint probe text. Freeze acceptable readings before
generation. Test the two suspected errors on distinct sentences with
the same voices and matched controls. Require a separate clean
enrollment and two probe matches with no agreed rival. No training,
text replacement or production retry follows from this study.

### Replay the follow-up

Use the same host checks as above. With the original local inputs and
the verified WeSpeaker installation, run the following from the repository root.

```sh
PY="$(python3 scripts/select_python.py)"
QVOICE_LEAD_ONLY=1 "$PY" scripts/preference_followup.py replay --session dec17-pref-follow-01
QVOICE_LEAD_ONLY=1 "$PY" scripts/preference_gallery.py replay --session dec17-pref-gallery-01
QVOICE_LEAD_ONLY=1 "$PY" scripts/preference_japanese.py replay --session dec17-pref-japanese-01
```

Replay checks each complete record. The Japanese comparison uses
the pinned local reader and saved phone probabilities. The
`measure` or `record` action requires a new session ID and a documented reason.
It uses only the pinned studies. It cannot enroll an arbitrary directory
of recordings or replace the original observations.
