---
status: active
owner: backend-and-platform
reviewed: 2026-12-17
summary: Two-seed Mac preference experiment, independent wording controls, 30-cell coverage, limitations and private replay.
sourceOfTruth:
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

**Next decision.** Improve the measurement first. Prioritize independent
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
