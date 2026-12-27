---
name: vocello-audio-qc
description: Diagnose Vocello speech, timing, pronunciation, voice identity and waveform regressions. Interpret QC coverage, RF-57 comparisons and RF-72 advisory results.
---

# Audio QC

Start with R400-10 in `docs/development-progress.md`. Use the smallest saved
replay in `docs/reference/qc.md`. For Metal versus shipped 3.2.1 MLX follow
`docs/reference/telemetry-and-benchmarking.md` and vocello-debug. Require matching
outcomes and exact final PCM for delivered pairs, including joins. That needs no judges or corpora,
and their local data was deleted on December 26, 2026. Report the gap instead of downloading it again. A historical
replay, score or matching transcript cannot prove independent output parity.

Preserve sealed studies, failed runs and local archives. If cleanup removed a
cached evaluation, report the gap on a cache-only run. Never infer a pass from
missing arrays. Follow “Safe cleanup and recovery” in `docs/reference/privacy-storage.md`.

For a retained QC run start with
`scripts/dev.sh qc report --run RUN --summary` and `scripts/dev.sh qc gate --lane LANE --run RUN --json`.
Report execution, coverage, scoring identity and detected defects separately. Preserve exit 4
(NOT_ASSESSED), 3 (warn), 2 (error), 1 (fail) and 0 (assessed pass). Fast QC gates takes.
Keep raw per-take reports, audio, prompts and transcripts local and out of chat.

## When to stop

A successful report means the evidence was readable. A gate pass covers only its
required dimensions. For incomplete coverage inspect `scripts/dev.sh qc report --run RUN --inputs`.
Distinguish execution errors, stale identity, missing inputs and missing qualification.
Recover only the missing evidence where possible. Preserve warnings even on exit 4.
Check calibrationStatus. Unbound or stale calibration cannot qualify retained decisions.
For `no-qualified-decision-boundary`, stop. Repeating the same run cannot calibrate a
detector. Never force acceptance with `--legacy-exit`, a new seed or a reduced population.

The table gives the maximum number of dimensions with a warning or failure boundary
for a single language under `config/qc/thresholds-v2.json` and
`benchmarks/qc/eval-v2.json`. Check scoring and model identities first.
These counts describe possible coverage. They say nothing about detection accuracy.

| Lane | Best coverage | Languages with all boundaries |
| --- | --- | --- |
| language-bench | 6/7 | none |
| ios-language-bench | 6/7 | none |
| qc-takes | 6/7 | none |
| clone-lane | 3/5 | none |
| voice-reliability | 3/3 | english, spanish |

Japanese and Russian lack these calibrated boundaries. Clone identity drift and pitch
are report-only. No calibrated failure boundary exists in this evaluation. Fast QC
and RF-57 remain separate. Never wait for an impossible diagnostic pass.

## Pick one question

Use `docs/reference/voice-controls.md` for the matching saved comparison.

| Symptom | Compare | Limit |
| --- | --- | --- |
| Missing words or slowdown | Check both ASR readings, local timing and emitted group count. Separate Korean sections from the joined file. | Faster speech can omit words. Continuing past the old stop cannot establish completion. |
| Pronunciation, tone, stress or accent | Compare aligned phone alternatives and marked natural controls. Check agreeing pitch tracks, voiced support and local contours. | Recognizer agreement or register shifts cannot certify accent or lexical tone. |
| Identity or delivery | Hold script and seed fixed. Check Built-in rivals, one reversible Design attribute, or Clone similarity and drift separately from wording. | A forced closest match can be a wrong voice. Separate both Clone routes. |
| Click, dropout or harsh consonant | Compare before and after limiting and marking with matched intact consonants. | Injection sensitivity and a detector alert alone cannot establish an audible defect. |

Stop when the question is answered or the evidence cannot decide it. Preserve refusals
and failed controls. Do not expand the study to obtain a green result.

For sample changes inspect `"$(python3 scripts/select_python.py)" scripts/quality_screen.py --help`
and the registered RF-57 plan. Require fixed seeds, a per-take repeat and an independent noise
floor on the same baseline. Verify the optimized build receipt, committed checkpoint, agent list
and worker leases before using `QVOICE_LEAD_ONLY=1` for generation and scoring. Never change thresholds or relabel a failed screen.

## Local review

Use the local review loop in `docs/reference/qc.md`.
Start with `scripts/dev.sh qc multimodal plan --run RUN`. This checks retained evidence
and shows the budget without staging audio. The default limit is 24. Supply a separate
`--controls-run CONTROLS` for two blinded controls. Keep selection reasons, ballots,
full-band observations and cached alignments private. Check conditional draw counts,
missing inputs, split ASR results and abstentions. Preserve gate exits. Never send audio
or start external reviewers by default.

Use `prepare` for a fresh local packet and `ballots` only for a listening study. `panel`
requires three completed ballots. Use `bridge` for the frozen Mac workload preflight.
Neither command qualifies audio, hardware or a judge. Do not rerun a model or device
lane just to validate this tooling.

For a retained Mac comparison start with the clean-checkpoint and ownership checks.
Run `scripts/dev.sh qc multimodal score-bridge --session NAME --cache-only --japanese-details`
to verify cached ASR, readings and frame activity. Use `scripts/dev.sh qc multimodal phonemes --session NAME`
for the acoustic cache and `--sentences-from FOLLOWUP` to locate errors using the
verified sentence split. Leave `--fill-missing` off for cache-only work.
Keep discovery draws, fresh draws and controls separate. Do not use the optional
`reserve-text` pool for development. Verify frozen sessions before any study.

The local `ballots` and `panel` commands accept `--fidelity` only after three complete
blind ballots. That phase compares the script with native PCM. Keep blind acceptability
separate and leave human evidence unassessed when no listeners participated.

## Historical RF-72 evidence

Gemini v1 calibration applies only to the original judge and protocol. Keep historical
reports intact. New advisory sessions use `config/qc/multimodal-rubric-v2.json`.
Reject incomplete or mismatched answers. Never substitute another model for Gemini
or call a configured label proof of execution. All axes remain uncalibrated in v2.
Block personal recordings and Clone confirmation audio. Keep synthetic confirmation
batches opt-in. The protocol remains outside Fast QC, QC v2 scoring and RF-57.
