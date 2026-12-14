---
name: vocello-audio-qc
description: Inspect Vocello QC v2 diagnostic coverage, strict gate results and RF-57 paired screens. Use for audio regression investigation and report-only RF-72 evidence.
---

# Audio QC

Read `docs/reference/qc.md`. For a retained run start with
`scripts/dev.sh qc report --run RUN --summary` and `scripts/dev.sh qc gate --lane LANE --run RUN --json`.
Report execution, coverage, scoring identity and detected defects separately. Preserve exit 4
(NOT_ASSESSED), 3 (warn), 2 (error), 1 (fail) and 0 (assessed pass). Fast QC gates takes.
Keep raw per-take reports, audio, prompts and transcripts local and out of chat.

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
Run `score-bridge --session NAME --cache-only --japanese-details` under the QC
router to verify cached ASR, readings and frame activity. Use `phonemes --session NAME`
for the acoustic cache and `--sentences-from FOLLOWUP` to locate errors using the
verified sentence split. Only `phonemes --fill-missing` starts extra phone models.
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
