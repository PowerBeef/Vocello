---
name: vocello-device-diagnostics
description: Inspect or debug the paired physical iPhone through the repository headless device driver and retained diagnostics.
---

# Physical-device diagnostics

Apply this procedure to the verb and options the user asked for from `scripts/ios_device.sh help`.

Read `docs/reference/ios-device-testing.md` and `docs/reference/native-engineering.md`. Use
`scripts/ios_device.sh help` to select its current verb; begin with `doctor`, `preflight`, or
the privacy-safe `scripts/ios_device.sh connection` when the environment is uncertain. Prefer
the paired Wi-Fi link for tests and benchmarks. For local measurements use `bench --no-publish`,
`memory --no-publish --voice-id SAVED_VOICE_ID` or `profile --no-publish`. Prefer retained logs and crashes first.
Run only the relevant `scripts/ios_device.sh <verb> <options>` (for profiling, use
`profile --kind cpu|memory|metal|witness` over wired USB — Wi-Fi CoreDevice drops `xctrace` — where
`metal` captures an Instruments Metal System Trace and `witness` captures an untimed signpost
witness, and analyze retained `.trace` bundles with `axiom_xcprof_analyze`); this driver is
headless, not a native UI driver.

Use a quiet committed checkpoint for measured `bench`, `lang-bench`, `memory`, and `profile` lanes
(all build `-O wholemodule` in the shared `ios-device` arena), after joining all subagents
(see “Lanes that need a window” in `CLAUDE.md`) and confirming no other host sessions are active, passing
`--lead-only` (or `QVOICE_LEAD_ONLY=1`) when worker tracking is unavailable. No new models or
downloads, distribution-candidate install/launch or external publication without specific
authorization. Candidate acceptance uses the documented preinstalled-candidate route.

Print only privacy-safe summaries; retain raw artifacts untracked. Classify the result and crash
delta accurately. Never retry silently or replace failed evidence. `mobilebuildmcp` runs only its
discovery and coverage tools (never Simulator, device, build or UI tools); repository scripts own
the final evidence.
