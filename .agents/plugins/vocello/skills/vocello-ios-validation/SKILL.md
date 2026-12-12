---
name: vocello-ios-validation
description: Validate an iOS change with the smallest repository compile or physical-iPhone XCUITest lane; use for iOS acceptance and targeted device UI verification.
---

# iOS validation

Apply this procedure to the lane and options the user asked for from `scripts/ui_test.sh help`.

Read `docs/reference/native-engineering.md`, `docs/reference/ios-device-testing.md` and the
applicable Axiom build/testing guidance via the `axiom` MCP server. Commands run from the repository
root. Use `scripts/dev.sh ios` for an incremental generic device-SDK compile (`--fast` for owned-only
`-Onone`, `--ui` for the iOS XCUITest bundles) and `scripts/dev.sh test --ios` to run all
`VocelloiOSLogicTests` classes on the macOS host. Choose the smallest relevant existing lane from
`scripts/ui_test.sh help` for physical-iPhone acceptance (including `ios smoke`, `ios localization`,
`ios perf`, `ios benchmark`, and `ios model-download --scenario queue|upgrade|acceptance`); do not
substitute another driver.

Before a measured lane join/stop all subagents (see client-specific checks in `AGENTS.md`), commit the
checkpoint, check `scripts/dev.sh doctor` (which reports read-only iOS platform support and signing
status). Prefer the paired iPhone over Wi-Fi. Run `scripts/ios_device.sh connection` and check
for a live local-network link and an unlocked phone. Never print device IDs. Only Instruments
profiling needs USB after pairing. Before any phone lane quit iPhone Mirroring (`scripts/ios_device.sh mirroring stop`):
XCUITest breaks under it and `ui-preflight` refuses while it runs; the phone must then be unlocked.
When lifecycle tracking is unavailable, declare `--lead-only` (or `QVOICE_LEAD_ONLY=1`) only after
joining all workers. Explain the lane and expected device interaction, then run
`scripts/ui_test.sh --lead-only ios <lane> <options>` (pass `--retain-result` for multi-run
`--no-publish` calibrations so pruning preserves prior passing runs).

Use installed models; new large downloads need specific authorization. Preserve failed artifacts.
Read `scripts/dev.sh triage <run-directory> --json` (the read-only `vocello-xcresult-triage` subagent
can take the run directory); report the actual verdict and evidence path. Never retry silently; a
justified rerun gets a new ID and explanation. No Simulator, third-party UI-automation MCP,
`cua-driver`, computer use or iPhone Mirroring session: every UI check is an XCUITest lane
(maintainer decision 2026-11-17), a check no lane covers gets its own scenario, and what XCUITest
cannot drive (system settings, permission prompts, the passcode, TestFlight installs) is the
maintainer's, by hand. In Codex use `vocello-workflows` for visual QA and start with
`scripts/dev.sh triage <run> --screenshots --json` for frame positions and gaps.
After the lane, review `<run>/screenshots/index.json` (or in Antigravity run
`.agents/workflows/xcuitest_visual_qa.py`): each failure frame and each named state the row asserts,
checking clipping, Dynamic Island / safe-area / tab-dock overlap, keyboard occlusion, AX-XXXL
reflow, wrong state, untranslated text or unexpected dialogs; report-only, each finding classified
as a release blocker or a backlog line.
