---
paths:
  - "Sources/**"
  - "Packages/**"
  - "Tests/**"
  - "project.yml"
  - "config/runtime-debug-knobs.json"
  - "config/concurrency-safety.json"
  - "config/runtime-refactor-contract.json"
  - "config/model-artifact-receipts.json"
  - "config/macos-entitlement-policy.json"
  - "config/ios-control-audit.json"
---

# Native Engineering Rule

Before editing Swift sources, packages, tests, `project.yml`, or native runtime/entitlement/control
contracts, read `docs/reference/native-engineering.md` (the authoritative native engineering rule).

For private Metal or MLX diagnostic builds follow “Private replay builds” in
`docs/reference/development-workflow.md`. Reuse the two slots and keep each study's
inputs, outputs, receipts and failures outside the cache.

Non-negotiable invariants enforced here:
- **Release-only & App Store 2.5.19:** no `#if DEBUG`; diagnostics use
  `VOCELLO_INTERNAL_DIAGNOSTICS`, `QWENVOICE_DEBUG=1`, and knobs registered in
  `config/runtime-debug-knobs.json`. Shipping iOS builds compile out dormant device/perf runners,
  diagnostics/bench harness symbols (`IOSDeviceDiagnosticsRecorder`, `IOSPullableDiagnosticsMirror`
  body, `IOSStartupReliabilityPlan` + codec-replay hooks, `debug_force_critical_once`,
  `BenchRunContext`/`BenchSeedPolicy` behind `!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS`) and all
  `QVOICE_*`/`QWENVOICE_*` env reads including in `VocelloQwen3Core`
  (`scripts/verify_ios_release_artifacts.py`). Keep `UIFileSharingEnabled` absent, `.storekit`
  fixtures unbundled, and downloaded models/caches excluded from iCloud Backup (Guideline 2.23).
- **Swift 6 & concurrency:** register any `@unchecked Sendable` or `nonisolated(unsafe)` in
  `config/concurrency-safety.json`; keep `Metal4Runtime`, `MTLBuffer`, and `MTLResidencySet`
  submissions serialized inside `Metal4SpeechEngineActor` off Swift's cooperative pool; honor
  `NonisolatedNonsendingByDefault`, `InferIsolatedConformances`, `MemberImportVisibility`, and strict
  memory safety.
- **Metal 4 engine, facade & pins:** `Packages/VocelloMetal4Core` +
  `VocelloMetal4Shaders.bundle/default.metallib` own GPU inference, and the Mac app and CLI add
  `VocelloExactShaders.bundle` and `VocelloExactAcceleratorShaders.bundle` with MLX's compiled kernels
  (no MLX library, zero runtime shader compilation in shipping builds). After a change to an `Exact*`
  file repeat the comparison with 3.2.1 (`vocello-parity`); `Packages/VocelloQwen3Core` owns contracts,
  capabilities, and clone-prompt manifests (`scripts/qwen3_core_contract.py`); exact SPM pins in
  `project.yml` move only with authorization and evidence (`config/swift-dependency-update-policy.json`).
- **Generated project:** edit `project.yml`, never `QwenVoice.xcodeproj/project.pbxproj`; run
  `./scripts/regenerate_project.sh --fast` in the same commit when adding/moving/deleting Swift files.
- **Physical iPhone & XCUITest only:** no Simulator destinations; XCTest in Xcode test targets and
  `Packages/VocelloMetal4Core` (Swift Testing only in `Packages/VocelloQwen3Core`).
- **Swift review:** run the read-only `vocello-swift-review` subagent on substantive Swift diffs and
  commit with `git commit --trailer 'Reviewed-by: vocello-swift-review'`.
