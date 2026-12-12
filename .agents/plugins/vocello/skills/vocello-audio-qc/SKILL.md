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

## Optional RF-72 workflow in Antigravity

Codex can inspect existing aggregate receipts. Gemini calibration applies only to its original
judge and protocol. Leave unavailable listening evidence unassessed.

Use this procedure to run the offline, report-only multimodal audio QC layer (`RF-72`) on a QC v2
run, a paired `scripts/quality_screen.py` comparison, or the Q1/Q2 calibration benchmarks.

Read `docs/reference/qc.md` and `config/qc/multimodal-rubric-v1.json` first. This layer is strictly
**report-only advisory**: it never replaces Fast QC, never clears a machine failure, never alters
QC v2 `SCORING_SOURCES`/`scoring_identity`, and never overrides `RF-57` decision rules. Personal
user recordings are blocked by default; only allowlisted non-personal corpus/synthetic roots (or
explicitly opted-in non-clone synthetic confirm batches) may be staged.

1. Prepare a blinded packet (`scripts/dev.sh qc multimodal prepare|prepare-screen|prepare-q1|prepare-q2 ...`):
   staging normalizes to 16 kHz mono PCM16, assigns opaque randomized hex filenames, builds focused
   local zoom crops and 440 Hz marker-stitched streams (`[Ref | Take]` and dual-order `[A | B]` /
   `[B | A]`), and writes `build/private/qc/multimodal/<session>/review-packet.json`.
2. Emit the resumable Antigravity workflow (`scripts/dev.sh qc multimodal workflow --session <session>`)
   and execute it with `run_workflow(ScriptPath=...)` using read-only `research` workers inheriting
   Gemini 4 Neon. Workers read only their assigned opaque `.wav` path via `read_file`. Join the
   workflow completely before starting any native build or measured lane.
3. Reconcile verdicts (`scripts/dev.sh qc multimodal aggregate --session <session> --verdicts ...`)
   or compute privacy-safe aggregate qualification receipts (`scripts/dev.sh qc multimodal qualify`).
   Never commit raw audio, transcripts, prompts, or private paths; only aggregate evaluation JSON
   enters Git (`benchmarks/qc/multimodal-eval-v*.json`).
