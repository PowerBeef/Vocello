---
name: vocello-macos-ui
description: Validate macOS native UI changes through repository XCUITest lanes, including smoke, localization and relevant performance acceptance.
---

# macOS UI validation

Apply this procedure to the lane and options the user asked for from `scripts/ui_test.sh help`.

Read `docs/reference/native-engineering.md`, `docs/reference/testing-runbook.md` and relevant Axiom
macOS/testing guidance via the `axiom` MCP server. Choose the smallest lane from
`scripts/ui_test.sh help`; compile-only work uses `scripts/build_ui_test_bundles.sh macos`.

Join/stop all subagents (see client-specific checks in `AGENTS.md`) and commit source before
source-bound UI/performance evidence. Use the host lock, load/memory checks and installed assets; if
tracking is unavailable explicitly declare `QVOICE_LEAD_ONLY=1` after joining all workers. Run
`scripts/ui_test.sh macos <lane> <options>` from the repository root in an announced window,
backgrounded with a short command yield in Codex or `WaitMsBeforeAsync: 500` in Antigravity.
Run the UI benchmark first when combining lanes in one sitting. For private benchmark
and perf probes use `--no-publish` and add `--retain-result` for multi-run work.
Poll the same command to completion. Never use shell `&`.

Every UI check is a repository XCUITest lane (maintainer decision 2026-11-17); never use `cua-driver`
or computer use. Use genuine controls and stable identifiers, and give a check no lane covers its own
scenario. What XCUITest cannot drive (the macOS privacy grants, a Sparkle install) is the
maintainer's, by hand. In Codex use `vocello-workflows` for visual QA and start with
`scripts/dev.sh triage <run> --screenshots --json` for frame positions and gaps.
After the lane, review `<run>/screenshots/index.json` (or in Antigravity run
`.agents/workflows/xcuitest_visual_qa.py` for automated parallel screenshot QA alongside
`vocello-xcresult-triage`): each failure frame and
each named state the row asserts, for clipping, overlap, a wrong state, untranslated text or an
unexpected dialog; report-only, each finding classified as a release blocker or a backlog line.

Use foreground window captures as described in `docs/reference/macos-testing.md`
under “Window captures and failure evidence”. The launch probe must succeed before the first frame. Treat older
attachments as possible full-desktop captures. Review only known non-sensitive Vocello
images and report gaps when the window was obscured or the scope is uncertain.

Keep the run ID, raw log, result bundle, ledgers and failed evidence. Triage the finished directory
with `scripts/dev.sh triage <run-directory> --json` or the read-only `vocello-xcresult-triage`
subagent; report limits. Reruns require a reason and new ID.
