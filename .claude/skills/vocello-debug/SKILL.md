---
name: vocello-debug
description: Isolate Metal 4 inference and speech regressions or triage a Vocello native, runtime or tooling failure using retained evidence.
---

# Evidence-first debugging

## Inference regressions

For a difference from 3.2.1 use vocello-parity, which ports whole kernels. The steps below are for a
regression in the current Metal path. Read R400-10 in `docs/development-progress.md`. Use
`docs/reference/metal4-mlx-audio-comparison.md` for historical evidence.
Compare independent final outputs against shipped 3.2.1. Do not restart completed experiments or add QC detectors.
Use vocello-audio-qc to interpret audio.

For a private build, read “Private replay builds” in `docs/reference/development-workflow.md`.
Check `scripts/dev.sh storage`, then plan with `scripts/dev.sh replay-build metal --study example-01 --plan`
or use the pinned MLX slot and matching package seed. Preserve the reviewed patch and
verify the build checksums. Record inputs, outputs and failures before reusing a slot.
Never copy a full build into the study or replace the signed 3.2.1 reference with a rebuild.

1. Identify the earliest wrong output. Missing generated groups point upstream
   of Mimi. For a waveform change hold codes, decoder history and chunks fixed,
   then compare raw PCM, limiting, marking and assembly separately.
2. Reproduce each engine's own control. Equal seeds can yield different draws.
   Hold the prompt, previous groups, current primary and earlier books fixed as
   applicable. Compare scores, then filters and the same draw. Keep an intact
   control. A changed code alone proves no harm.
3. Inspect argument addresses, byte ranges and flags. Check overlapping device
   arguments within a dispatch separately from barriers between dispatches.
   Compare against independent disjoint storage. Transformer residual projections
   and feedback from the 15 residual audio codes are distinct operations. A separate
   embedding sum with host text addition cannot prove the live GPU handoff.
4. Change one operation. Name the first affected query and predicted benefit
   before a speech trial. Stop at the agreed scope limit, a failed control or
   no reproducible effect. Correct invalid bindings independently of speech claims.
   Follow RF-57 before sample changes. A forced replay or numerical match alone
   cannot establish free-running speech recovery.

## Native failure triage

Read `docs/reference/testing-runbook.md` and the relevant `docs/reference/native-engineering.md` or
`docs/reference/tooling-and-evidence.md` sections. Begin with
`scripts/dev.sh triage <run-directory> --json` when artifacts exist. Inspect the deciding ledger/test,
first raw-log failure, crash delta and attachments. Classify the run with the runbook's verdict
classes (`PASS`, product failure, infrastructure failure, external interruption, restoration gap or
incomplete evidence) before taking action.

Load applicable Axiom guidance via the `axiom` MCP server, `docs/ARCHITECTURE.md` and Metal 4 guidance for runtime
issues, and Sosumi or Context7 for authoritative API research. Hand a finished native run to the
read-only `vocello-xcresult-triage` subagent when a second reading helps. Detect optional
`mobilebuildmcp` discovery/coverage tools in the live session (its debugging/LLDB MCP tools are
denied and disabled); use LLDB strictly through `scripts/macos_test.sh debug` or
`scripts/ios_device.sh debug`. Keep native serialization; a UI reproduction is an XCUITest lane or a new
scenario, never a `cua-driver` or computer-use session.

Use `axiom` MCP's `axiom_axsym_*` (older `axiom_xcsym_*`) for retained crash symbolication,
`axiom_xcprof_analyze` and `axiom_xcprof_compare` for
existing trace inspection, and `memorydetective` MCP's read-only offline analyzers (`analyzeMemgraph`,
`findCycles`, `analyzeTimeProfile`, `analyzeHangs`, `analyzeAnimationHitches`, `inspectTrace`,
`summarizeTrace`, `swift*`) when appropriate (never `memorydetective`'s recording, XCUITest/XCTest,
Simulator or cleanup tools). Never use Simulator tools or agents. Repository raw logs,
exit statuses, optimization settings and artifact contracts remain authoritative; retain script-only
fallbacks. Reproduce with the smallest deterministic test or justified new lane ID. Preserve the
original failure. No blanket cache clearing, automatic retry or unsupported PASS claim.
