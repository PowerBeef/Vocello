---
name: vocello-workflows
description: Run Vocello's Swift adversarial review, retained XCUITest visual QA, scoped debt burndown or QC experiment synthesis in Codex. Use for these four workflows, including requests by their Antigravity script names.
---

# Vocello workflows

Select the requested section. Use the repository root and follow AGENTS.md. The Python
files in .agents/workflows require Antigravity primitives. Perform the steps here directly.
Keep raw evidence local. Shared-checkout reviewers are read-only. Respect the live session's
delegation rules and the lead plus three ceiling. Join all workers before measurements.

## Swift adversarial review

1. For working changes run `git diff --name-status HEAD -- '*.swift'` and
   `git ls-files --others --exclude-standard -- '*.swift'`. For a committed comparison use
   `git diff --name-status BASE..HEAD -- '*.swift'`. Apply the requested file scope, including
   deletions and both sides of renames. Read untracked files separately. Review large diffs
   file by file. State any uncovered files.
2. For substantive changes use the read-only `vocello-swift-review` profile or assign the
   procedure in .agents/plugins/vocello/agents/vocello-swift-review.md to a read-only reviewer.
   Supply the exact base and paths. Check architecture and test adequacy, Swift concurrency
   and Metal ownership, then persistence, privacy and shipping boundaries. Consult Axiom or
   Sosumi for disputed platform behavior. The lead owns tests and integration.
3. Merge duplicates. Report severity, file and line, impact and regression check. Resolve and
   recheck findings. Only record the review trailer after the required review actually ran.

## XCUITest visual QA

1. Use a finished scripts/ui_test.sh run. Read `scripts/dev.sh triage RUN_DIR --json` locally
   for the recorded outcome. Use the vocello-xcresult-triage procedure for ambiguous failures.
2. Run `scripts/dev.sh triage RUN_DIR --screenshots --json`. Positions are one-based in
   screenshots/index.json. Missing or invalid entries require an explicit coverage gap.
   Review every failure frame first and every named state the row asserts. Inspect remaining
   automatic frames as needed. Work in batches without silently dropping later frames.
3. Use local image inspection only for known non-sensitive test captures. Skip and count
   uncertain frames. Check clipping, overlap, contrast, localization and unexpected prompts.
   On iPhone include safe areas, keyboard, tab dock and accessibility text sizes.
   Report inspected positions, gaps and defects separately from the runner verdict. Never
   operate the app through computer use or attach private captures.

## Debt burndown

1. Confirm scope against the current focus lock and `python3 scripts/roadmap.py status`.
   Define up to three groups with explicit disjoint repo-relative files, a goal and a
   verification command each. Resolve overlaps before editing. Preserve unrelated work.
2. The lead edits groups serially on local main. Use `scripts/dev.sh check --paths FILES`
   for each group and review its diff. Keep roadmap and checkpoint edits with the lead.
   Do not create worker branches or run Antigravity worktree commands in Codex.
3. Before committing run the combined applicable gate, including any required review.
   Stage explicit paths and run `scripts/hooks/commit_lint.sh --staged`. If groups were
   committed individually use `scripts/dev.sh check --since BASE` for the combined gate.
   Report commit, changed scope, verification and remaining gaps. Never push implicitly.

## QC experiment synthesis

For private build receipts, follow “Private replay builds” in
`docs/reference/development-workflow.md`. Verify the build checksums and study
manifest separately. Treat mutable replay slots as caches. Use the recovery
guide in `docs/reference/privacy-storage.md` if historical inputs are missing.

1. Record the hypothesis, run IDs, lanes and any baseline. Follow vocello-audio-qc for
   each retained run. Inspect `scripts/dev.sh qc report --run RUN --summary` and preserve
   the separate `scripts/dev.sh qc gate --lane LANE --run RUN --json` exit status. Compare
   matched cells and languages, refusals, duration and EOS anomalies where available.
2. Check checkpoint binding, seeds, scoring identity, optimized builds, memory qualification
   and baseline compatibility. For sample changes require the RF-57 preregistration and
   independent noise floor. Report missing evidence and withhold unsupported conclusions.
3. For benchmark records follow vocello-benchmark and `scripts/dev.sh compare RUN --json`.
   Inspect supplied traces offline with Axiom or MemoryDetective for Metal, latency and
   memory changes. Separate observations from causal claims. No generation or recording.
4. Report Fast QC outcomes separately from diagnostic QC v2 and any existing RF-72
   receipts. Gemini v1 calibration is historical. RF-72 v2 is uncalibrated and
   advisory only. A model cannot supply a human ballot or clear an unassessed gate.
   Never send personal audio to a tool or include prompts, transcripts or raw reports
   in the response.
