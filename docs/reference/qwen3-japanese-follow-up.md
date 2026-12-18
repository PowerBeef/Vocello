---
status: active
owner: backend-and-platform
reviewed: 2026-12-17
summary: Fresh Japanese pronunciation and speaker checks, limits on preference optimization and local replay.
sourceOfTruth:
  - config/quality-screens.json
  - scripts/japanese_fresh.py
  - scripts/qc/japanese_fresh.py
  - scripts/qc/preference_japanese.py
  - scripts/qc/preference_enrollment.py
  - scripts/qc/preference.py
---
# Fresh Japanese follow-up

**Keep the deployed models unchanged.** The study ran locally on the optimized Mac CLI at
`acfd5d94` using the unchanged Speed weights, explicit Japanese,
production marking and Fast QC. The [diagnostic registration](../../config/quality-screens.json)
is `japanese-fresh` version 1. The texts and synthetic outputs remain
private and evaluation-only. The study preserved every earlier score,
exclusion and threshold.

## 1. Choose and freeze the readings

The [earlier diagnosis](qwen3-preference-pilot.md#japanese-enrollment-diagnosis)
identified a possible omission and substitution. The input receipt
fixes four new sentences, four competing readings,
four separate enrollment and probe texts, the speaker assignments and
the local Japanese reader identity. The two new contexts for each
suspected error retain the short target expression. The original
sentence is excluded. The frozen competing paths change the same
phones as before, dropping two for the suspected omission or replacing
six with five for the substitution. The competing versions are used
for scoring only. No alternate is synthesized. The other four texts
share no script with those tests. The new texts passed the reserve,
legacy and exposure checks, including 271 manifests and 15 plans.
Dictionary readings are machine hypotheses. They cannot resolve
lexical ambiguity or pitch accent by themselves.

## 2. Test the suspected changes

For each of four sentences, use the original two implicated voices
and the two spelling-only controls, with two fixed seeds per voice.
A recurrence requires both ASRs to match the preselected competing
kana and phone reading plus lower weighted edit cost and greater
CTC support for that reading from each phone model. The same rule in
the other direction supports the expected reading. CTC compares
the probability of each competing sequence over the recording.
Include warnings
in this diagnostic, preserve refusals and report exact written matches
separately. These full-utterance comparisons can abstain on an
unrelated word change. Treat the four instruments as correlated.

| Contrast and context | Both transcripts exact | Acoustic views agree on script / rival / mixed | Expected reading supported | Recurrence | Unresolved |
| --- | ---: | ---: | ---: | ---: | ---: |
| Omission, first | 8/8 | 8 / 0 / 0 | 8 | 0 | 0 |
| Omission, second | 1/8 | 7 / 0 / 1 | 1 | 0 | 7 |
| Substitution, first | 4/8 | 0 / 1 / 7 | 0 | 0 | 8 |
| Substitution, second | 8/8 | 0 / 0 / 8 | 0 | 0 | 8 |
| Total | 21/32 | 15 / 1 / 16 | 9 | 0 | 23 |

All 32 reached EOS. Five received cadence warnings. The originally
implicated omission voice was supported twice in the first context
and unresolved twice in the second. The implicated substitution
voice was unresolved on all four attempts. None of the 64 ASR
outputs matched the full preselected rival reading.

**Post hoc localization.** In the second omission context, seven
takes had disagreements elsewhere. On every optimal text and dictionary
phone alignment of both transcripts, the target was intact. This
compares inferred readings, not directly observed articulations.
The surrounding text introduced its own reading problem. Keep the
seven takes unresolved. In the two substitution contexts, the
phone measurements often disagreed with one another even when both
ASRs matched. In the second context both CTC models favored the
script across all eight takes, while at least one weighted phone
alignment favored the rival each time. In the first context the
only joint acoustic preference for the rival came from a different
voice than the original substitution case. Neither transcript matched
the rival on that take. A single acoustic score would misrepresent
this uncertainty.

## 3. Verify identity on separate recordings

Use all nine Built-in voices, two separate enrollment texts and two
different probe texts. The first two recordings must each pass Fast QC,
resolve Japanese, finish at EOS, run 1–30 seconds, have complete
instruments and match both ASRs exactly as written. Compare the first
against all nine second recordings and reverse the roles. Test two
separate probes against the second gallery. Use the existing exclusive
thresholds on both speaker models in every trial. Require a correct
joint pick with the target present and no common accepted rival when
it is removed. All four trials must pass. Report separately how many
candidates also have two clean probe readings.

| Test | Correct joint pick | Same rival accepted with target absent | Clean readings |
| --- | ---: | ---: | ---: |
| First vs second | 9/9 | 1/9 | 7/9 |
| Second vs first | 9/9 | 2/9 | 6/9 |
| Probe A vs second | 8/9 | 0/9 | 8/9 |
| Probe B vs second | 9/9 | 2/9 | 8/9 |

Seven identities passed all identity checks. Four also passed the
enrollment wording and audio requirements. Those four retained clean
readings on both probes. Among the 36 primary takes there were 31
exact transcripts by both recognizers, 33 Fast QC passes, three
warnings and no refusals. The 35/36 correct joint picks and five
joint false accepts in 36 target-absent trials share recordings and
identities. They are descriptive counts only.

**Coverage.** Four new Japanese Built-in pairs supplement the 26
earlier candidates, bringing diagnostic coverage to all ten languages
but only 30 of 90 voice and language combinations. Preserve both
studies separately. Within Japanese, the same four texts were used
for each voice. No Voice Design or Clone output was generated here.
This does not qualify a Clone reference, a speaker verifier, personal
audio or a release.

## 4. Decide on preference optimization

**Stop here with the existing weights.** No confirmed repeat of
either original change appeared with an acceptable contrasting seed
on another text. There is no measured case for a larger draw or
preference training for either issue.

The separate post hoc audit at `949d3461` reuses the previous wording selector
with the fresh second-text speaker gallery. It does not change the
registered counts. Of 16 pairs, 12 had two eligible takes. Across the full panel, six
tied, the rule abstained on seven and one had no usable take. Only two wording
preferences survived. One kept the first take. The other switched
to the second, giving one gain on the withheld recognizer and no
losses. Neither pair showed an agreed correction of the original
phonetic error. A transcript improvement alone is insufficient.

| Mode | Decision and remaining evidence gap |
| --- | --- |
| Built-in | Keep the current model. The isolated wording gain does not repeat on a second independent family. Investigate the surrounding Japanese reading and disagreement between acoustic measures before relying on either for labels. |
| Voice Design | Hold. The earlier Portuguese pronunciation conflict and requested slow delivery warnings remain. This Japanese panel supplies no Design preference evidence. |
| Clone | Hold. Reference candidates now span ten languages, but the two-verifier absent-target errors persist. No new Clone accuracy, perceived identity or reference fidelity comparison was made. |

Keep these diagnostics out of release checks. Reopen a narrow study
only with credible gains on independent families, viable label
controls, fresh permitted learning material and independent evidence
against degradation. Keep the earlier supervised source decision and
the prohibition on training with this panel.

## Evidence and replay

Session `dec17-ja-fresh-01` took 334.87 seconds (5 min 35 s)
including input checks, generation and scoring, excluding the optimized
build, replay and subsequent analysis. The registration capped the
collection at 720 seconds. All 74 requests generated audio, including
four challenge and two gallery repeats. All six repeats reproduced
PCM with different generation IDs. Both `voice-matrix` runs
`20261218-005928-3da7` and `20261218-010208-9cf7` completed with
zero runner failures, current scoring identity and strict exit 4
(`NOT_ASSESSED`). Cache replay matched the complete record.

Use the [host checks](voice-controls.md#before-running-a-command)
and the original ignored inputs, vectors and model installations.

```sh
PY="$(python3 scripts/select_python.py)"
QVOICE_LEAD_ONLY=1 "$PY" scripts/japanese_fresh.py replay --session dec17-ja-fresh-01
```

The command verifies both phases from the saved recordings and caches.
Use `audit` in place of `replay` for the additional target-span and
preference checks. This first verifies the registered result.
The private input receipt is pinned. Reusing the texts under a different
ID would not establish independent evidence.
