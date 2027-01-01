---
status: active
owner: ios
reviewed: 2026-12-23
summary: iOS physical-device testing — deterministic compile lanes, device preparation, explicit XCUITest lanes (smoke, candidate rows, purchase, control audit, perf), pause and resume, headless diagnostics and retained evidence.
sourceOfTruth:
  - Tests/VocelloiOSUITests/VocelloiOSSmokeUITests.swift
  - Tests/VocelloiOSUITests/VocelloiOSPurchaseUITests.swift
  - scripts/development_workflow.py
  - scripts/build_ui_test_bundles.sh
  - scripts/workflow_diagnostics.py
  - scripts/ios_device.sh
  - scripts/ios_device_eligibility.py
  - scripts/ios_endurance_report.py
  - scripts/build_foundation_targets.sh
  - scripts/verify_ios_release_artifacts.py
  - Sources/iOS/IOSDeviceDiagnosticsRunner.swift
  - Sources/iOSSupport/Services/IOSPullableDiagnosticsMirror.swift
  - scripts/lib/ios_coredevice_probe.py
  - scripts/ui_test.sh
  - scripts/farm_smoke.sh
  - scripts/ios_candidate_acceptance.py
  - scripts/ios_control_audit.py
  - config/ios-control-audit.json
  - scripts/check_ios_ui_perf.py
  - scripts/check_ios_model_management.py
  - scripts/voice_identity_language_reliability.py
  - config/voice-identity-language-reliability.json
---
# iOS physical-device testing

Vocello's iOS runtime and UI acceptance run on a paired physical iPhone. Simulator build, launch,
and UI automation are unsupported. Every UI check is an XCUITest lane; what XCUITest cannot drive is
the maintainer's, by hand ([below](#checks-xcuitest-does-not-cover)).

## Ordinary development

When the iPhone is unavailable, leave device discovery and runtime checks for
the next [wireless window](#wireless-testing-and-benchmarking). Run
`scripts/dev.sh check` for the change and choose any additional check
by the question it answers. Each `ios` command below is a separate mode.

| What to verify on the Mac | Command | Evidence |
| --- | --- | --- |
| iOS logic, including export and purchase policies | `scripts/dev.sh test --ios` | Executes the iOS logic classes in the Mac test host |
| App and policy bundle | `scripts/dev.sh ios` | Incremental unsigned build against the generic iOS device SDK |
| Quick compile during editing | `scripts/dev.sh ios --fast` | Uses `-Onone` for owned Swift code |
| UI test sources | `scripts/dev.sh ios --ui` | Compiles the app UI, purchase and candidate test bundles without installing or running them |
| Internal diagnostics | `scripts/dev.sh ios --diagnostics` | Unsigned compile of the diagnostics runner and device probe |

The Mac host runs the shared policy assertions in `VocelloCoreTests`.
The generic device build also compiles a standalone `VocelloiOSLogicTests`
bundle. Report the host test result and SDK compile separately. Neither
establishes physical runtime, transaction or UI behavior. Missing models,
a phone or UI results need not block a scoped commit or authorized push.

These shared sources and assertions cover catalog and delivery-ledger validation, memory policy,
cancellation semantics, app-support path gating, and privacy-safe diagnostics. Xcode
27.2 reports tool-hosted testing as unavailable for physical-device destinations, so the repository
does not expose a device execution command for this target. Physical runtime assurance remains in
the existing headless diagnostics and genuine XCUITest lanes; no Simulator substitute is used.

Targeted physical-device validation is authorized at coherent checkpoints. Select the smallest relevant
existing lane; full matrices remain task/release-specific. Timing verbs (`ios_device.sh gate`, `bench`,
`lang-bench`, `memory`, and `ui_test.sh ios benchmark|perf`) require a committed checkpoint and quiet
host after joining workers. `require_quiet_host` rejects excessive load, memory pressure, another
native-lock holder or validated active-worker leases. Unknown ownership blocks measurement; if
tracking is unavailable declare `QVOICE_LEAD_ONLY=1` only after joining workers.
`QVOICE_ALLOW_BUSY_HOST=1` preserves explicitly exploratory classification. No new large download,
release or external write is implied. The shared project skills `vocello-ios-validation` and
`vocello-device-diagnostics` call the scripts; `vocello-xcresult-triage` reads finished artifacts.

Before reserving a device for diagnostic code changes, run `scripts/dev.sh ios --diagnostics`.
It compiles the diagnostic runner and internal iPhone 15 branch against the generic
device SDK with signing disabled. It checks the binary for both markers, keeps
the ordinary hardware requirements and discards the scratch products. Logs and
the build receipt stay in the foundation artifacts under `ios-diagnostics/`.
This command cannot install or launch anything. Keep `scripts/dev.sh ios` as
the ordinary app and logic compile with the release exclusion scan.

### Host toolchain prerequisite

Use `scripts/dev.sh doctor --json` for the read-only Mac inventory.
It reports `ios.platformSupport.available` and `ios.signing.ready`
separately. A restricted shell may hide the runtime registry or signing
identities. If the inventory is inconclusive, repeat it with authorized
host access before diagnosing a missing component or certificate.
This command does not contact the phone.

The generic device destination uses the iOS SDK without launching a Simulator. The selected
Xcode must expose both iOS Platform Support and a compatible runtime component. Finding
`iphoneos` in the SDK list alone cannot establish readiness. Repository build routes run
this read-only check before package resolution or compilation.

```sh
python3 scripts/lib/ios_platform_preflight.py check
```

Add `--json` to inspect `code` when the status is `blocked-toolchain-component`.

- `runtimeRegistryUnavailable` means the inventory query failed. A restricted shell can
  produce this result even with a working SDK. Repeat the same read-only preflight with
  authorized host access. If it still fails, restore the Xcode runtime service and recheck.
- For `missingPlatformComponent` or `missingIOSSDK`, confirm the selected Xcode and
  inspect Xcode → Settings → Components. Ask before installing or enabling a component.
  The attended command `xcodebuild -downloadPlatform iOS -architectureVariant arm64`
  can download several gigabytes. Repository scripts never run it on your Mac. On GitHub the
  [toolchain action](development-workflow.md#host-and-release-prerequisites) runs it when the image lacks the platform.

A platform repair grants no permission to run Simulator builds, tests or UI automation. See
[Apple's additional Xcode components guide](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components).

A lane can also end with "Timed out while enabling automation mode" before any test starts. XCTest
waits one minute for the phone, and iOS may be asking its owner on the screen. It can follow an
Xcode update (October 16), but not only that. Check that Settings → Developer → Enable UI Automation
is on, keep the phone unlocked and in view, accept a prompt if one appears and start the lane again.
From October 25 to December 11 this stopped 14 runs on 13 occasions, and a later run always got
through.

## Device preparation

### Wireless testing and benchmarking

Use the paired iPhone over Wi-Fi by default. Pair and trust the Mac in Xcode once, using a
cable if needed. Keep Developer Mode and UI automation enabled. Disconnect the cable, join the
same local network and keep the phone awake and unlocked. No address,
name or device identifier belongs in a project file.

```sh
scripts/ios_device.sh connection
```

Look for **Wi-Fi (local network), unlocked**. This live check asks CoreDevice for the lock
state, which can open a dormant network tunnel. A remembered pairing alone is insufficient.
If the phone is unavailable, check that both devices can communicate on the same network and
inspect the pairing in Xcode. For multiple reachable phones set `QVOICE_IOS_DEVICE_ID` locally
to the intended CoreDevice identifier. Neither driver selects a phone by name. A wired phone
also works when attached. The scripts report the transport chosen by CoreDevice.

After confirming the committed source, quiet host and zero workers, use the smallest relevant
lane. Run each independently and leave the device in the foreground during the measurement.

```sh
scripts/ui_test.sh --lead-only ios smoke --scenario studio-layout
scripts/ios_device.sh --lead-only bench --no-publish
scripts/ui_test.sh --lead-only ios benchmark --no-publish --retain-result
```

Wireless also supports the language, memory and UI performance lanes. Engine `bench --no-publish`
still builds optimized, verifies the sentinel and freezes and summarizes local evidence. It skips
the tracked history update. Benchmarks copy only the app crash folder for the before and
after crash checks. An absent folder is empty. A failed connection invalidates the check.
The ordinary `bench` command records history on success. A lost
connection is a failed or incomplete attempt. Keep its evidence and explain a new run ID before
trying again. Use USB for [Instruments profiles](#instruments-profiles), where this project has
observed network disconnects. Routine testing and benchmarking do not use Instruments.

### Hardware eligibility for the lower-floor experiment

Distribution still requires `arm64` and `iphone-performance-gaming-tier`.
[Apple's capability list](https://developer.apple.com/documentation/bundleresources/information-property-list/uirequireddevicecapabilities)
offers no exact A16 and memory filter. App updates can only keep or relax these
requirements. Replacing the gaming tier with `metal` or the A12 performance
key would also admit families that cannot execute Metal 4. A successful
experiment on a single A16 phone cannot justify that change. On December 31, 2026 a rented iPhone 14 Pro gave the samples of 3.2.1 in 41 takes
([details](claude-takeover-plan.md#maths-functions-of-older-gpus)). That says nothing about these requirements.

The [iOS 26](https://support.apple.com/guide/iphone/iphe3fa5df43/26/ios/26)
and [iPadOS 26](https://support.apple.com/guide/ipad/ipad213a25b2/26/ipados/26)
minimum versions would expose the following additional families to review.
Include Wi-Fi and cellular variants and check the latest [store inventory](https://developer.apple.com/support/required-device-capabilities/)
again at any distribution decision. The app remains iPhone-targeted.

| Additional family | Examples and variants | Decision |
|---|---|---|
| A12 through A13 | iPhone 11 family, SE 2, iPad 8/9, Air 3, mini 5, 11-inch Pro 1/2 and 12.9-inch Pro 3/4 | No [Metal 4 family](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=2) |
| A14 | iPhone 12 family, iPad 10 and Air 4 | Apple7, no capacity or sustained-speed proof |
| A15 | iPhone 13 family, SE 3, iPhone 14 and 14 Plus, mini 6 | Apple8, qualify each memory and cooling configuration separately |
| A16 | iPhone 14 Pro and Pro Max, iPhone 15 and 15 Plus, iPad (A16) | Apple8, only the [regular iPhone 15](https://support.apple.com/en-us/111831) is the initial internal candidate |

The development route requires a designated physical unit, development
entitlements including the increased memory limit, and an optimized build.
Only that build takes a temporary app plist under owned scratch. The separate
compilation condition requires both diagnostics flags and checks the model
and internal plist marker at runtime. The archive and export verifier rejects
the marker even if a later step restores the public capabilities. Keep the
existing 15 Pro baseline, 17 Pro reference and any A16 results separate.

Designate one test phone privately via `QVOICE_IOS_DEVICE_ID` in the
maintainer's terminal. The probes refuse automatic selection, a different
product type, a locked or absent device, a dirty tree and simulated limits.
Use only the matching command on an approved, unlocked unit. The optional
`prepare-floor-probe iphone15` installs a development app for ordinary model
setup and explicit voice consent. It does not install models or grant consent.

```sh
scripts/ios_device.sh --lead-only prepare-floor-probe iphone15
scripts/ios_device.sh --lead-only bench --no-publish --floor-probe iphone15
scripts/ios_device.sh --lead-only bench --no-publish --floor-probe iphone15pro
scripts/ios_device.sh --lead-only bench --no-publish --floor-probe iphone17pro
```

Local probes join the app's product type, reported physical memory, OS and
executable digest to the designated device and build receipt. The validated
manifest remains under the local engine run with `localHardwareProbe`, no
canonical profile ID and no history repair route. Ordinary installs reject a
cached probe build. Run an ordinary device build before returning to normal
testing. Do not treat a one-take check as qualification. The comparison needs
unchanged fixtures across Custom, Design, both Clone paths, cold and warm
starts, long sessions, interruption recovery, playback, pressure and energy.
Repeat this on more than one physical unit before revisiting eligibility.

For a successful single-take engine benchmark the app writes the matching
engine and app rows and their sample sidecars beside the WAV before it writes
the completion sentinel. The first wireless pull can then validate just that
run. Older builds without the run's engine log still require a larger transfer.
Keep failed and multi-take evidence intact.

Each local hardware probe requests seed `19790615`. For Clone, supply the
enrolled synthetic fixture with `--voice-id` and set both
`QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256` and
`QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256` privately
from its verified enrollment receipt. The app checks the saved reference before
inference. Stop on any mismatch. Never use personal audio.

Exercise Clone twice with the same synthetic voice, text and seed. The default
uses the saved transcript. Append `--audio-only` to exercise Studio's explicit
audio-only request. Both probes verify the enrolled files without editing
them. The host checks the actual audio digest, conditioning mode, transcript
source, character count and digest for every take. The option requires a
local Clone probe and cannot be inherited from the shell.

Keep the same two private digest variables set for a local nine-take
`memory --no-publish --voice-id "$VOICE_ID"` check. The app rejects a
replaced fixture before Clone generation and the validator checks all three
saved-voice requests. A partial pair or a request to publish with these
variables set fails before build. This check uses the shipping memory policy.

For a separate instrumented take, append `--observe feedback` to the matching
local probe above. It collects encode and GPU intervals for every recorded submission.
Leave it off for ordinary performance measurements.

Only a complete local single take with this observation and fixed
harness keys can produce `localMetal4Observation`. Compare like-for-like runs
on the same device. For comparison against a separate uninstrumented take,
verify its request, final PCM and delivery independently. The diagnostic
run alone cannot establish a speedup, energy saving or quality pass.

For a retained feedback take, run
`python3 scripts/ios_endurance_report.py RUN_ID --submissions`.
This rechecks the observation and its inputs offline. It sorts submissions
by GPU start, then measures the gap between consecutive decode submissions
after accounting for any earlier overlapping work. The time before commit
is a subset of that gap. The report separates pairs immediately following
Mimi from uninterrupted sequences of decode calls. Neither a queue gap
nor CPU wait time measures recoverable time on the whole GPU.

`uncoveredByBoundary` splits this interval at the previous decode's wait
completion, the next encode start and commit. Work already covered by an
earlier GPU command is excluded from every piece. The engine often encodes a frame before the wait for
the last one ends. The first piece then stops where encoding starts, and the second is empty.
`mimiOutstandingAtDecodeCommit`
means the first decode of the pair was committed before the preceding
Mimi GPU work ended. `mimiAlreadyFinished` separates the synchronous case.
Check `pairsWithoutHostBoundaries` for older rows that can only support a
total gap. The per-piece totals add to the group total. Medians generally
do not add. The host interval before encoding includes all activity between
the markers. These clocks cannot identify its owner.

### Local endurance measurements

Run the short, unforced comparison first. Keep `--observe` off for endurance. Reserve a separate unlocked phone window
for each sustained workload. One process runs a cold request and 40 immediately
following warm requests on the same model. The run uses the existing benchmark
seed `19790615`. Provide an approved, nonpersonal 600–900 character fixture in
`FIXTURE` that remains in that range after normalization. Reuse its exact
text across builds, and set `PROBE` to the designated
product above. Clone requires the prepared, consented synthetic voice ID.

```sh
scripts/ios_device.sh --lead-only bench --no-publish --floor-probe "$PROBE" --endurance "custom:speed:$FIXTURE"
scripts/ios_device.sh --lead-only bench --no-publish --floor-probe "$PROBE" --endurance "design:speed:$FIXTURE"
scripts/ios_device.sh --lead-only bench --no-publish --floor-probe "$PROBE" --endurance "clone:speed:$FIXTURE" --voice-id "$VOICE_ID"
```

Start at nominal temperature with Low Power Mode off. Low Power Mode, a
critical reading or missing peak thermal evidence stops further takes. This
includes a critical sample that clears before the file check. The default
timeout is 5,400 seconds.
Leave Auto-Lock enabled. The app holds its existing long-form activity
through the repeat sequence and releases it on success, error or cancellation.
The system setting stays unchanged.

Use the device's `wallSeconds` for endurance RTF. The clock starts just
before the generation call and includes publication, timeline completion
and telemetry sync. Divide by that take's audio duration. The ordinary
[engine RTF](performance-guide.md) removes model load and mode preparation
and ends at the final WAV write. Keep the two series separate.
`sequenceSeconds` spans the full loop, including the output checks between
takes. `warmSeconds` only counts the 40 warm requests. Check `audioSecondsPerTake`,
`codesPerTake` and `normalizedTargetTextCharacters` for the work completed.
Keep failed or refused attempts, partial telemetry and the original seed. Never
insert a substitute. A missing take or changed request, generated group count,
end-of-sequence outcome or published PCM invalidates the repeat comparison.
The app stops early on an unexpected reload, changed or out-of-range normalized
input, missing end of sequence or changed PCM. It keeps completed takes in the
partial result for diagnosis, even when the last file cannot be verified.
Host validation checks all rows independently after an uninterrupted run.

Every generation must report the same app process and increasing system uptime.
Inspect `endurance.json` beside the validated local record, original per-take
telemetry and `memory-observations.json`. Warm p95 is the 38th of 40 sorted
wall-time/audio-time ratios. Inspect the first and last ten, start, sampled
worst and end thermal readings for each take,
pressure events, QC warnings and worst case separately. The local evidence
validator checks completeness and repeatability. Even a valid run can be slow.
For example, a rise in the last ten takes can accompany a change in thermal
state while the p95 stays under the target. Report both. The app records
per-take file and PCM digests. The local run retains only the last WAV.
Compare the same fixture's digests across builds as well. Check model and
manifest identity before making an exact comparison.

To inspect a retained local run offline, replace `RUN_ID` with its full
`ios-engine-…` identifier. No phone, model execution or history write is needed.

```sh
python3 scripts/ios_endurance_report.py RUN_ID
```

The report checks the final WAV digest and reconstructs the 41 takes from
the device records and memory samples. It compares them with the saved
summaries using the current validators. Missing or inconsistent evidence
returns exit 2. Preserve the original files and check the recording
revision if the validation rules have changed.

The four blocks count warm takes from 1 through 40. RTF includes telemetry
sync. Compare mean wall, prefill and decode times, the interval between
engine memory samples bracketing marking, time to first chunk, average
peak process footprint and Metal allocation, and minimum headroom.
Footprint and Metal allocation overlap. Do not add them. The thermal groups
use each warm take's worst sampled state. Warning and pressure totals
include the cold take. A slowdown that coincides with higher thermal
readings alone cannot establish its cause.

Compare the same work across blocks using `meanDecodeMSPerGroup`. This
divides elapsed decode time by emitted code groups. The first group comes
from prefill and the final decode checks for EOS. The time includes waits
and can overlap audio decoding. It is not a GPU kernel timer. CPU time,
context switches and page faults cover the whole process during generation.
Those per-group values are null for a block missing a counter. They overlap
wall time. Only the wall and decode clocks enter the residual in
`lastVsFirstMeanSeconds`.

Use `decodeSensitivity` for planning. Compare the nearest-rank warm p95
after 10, 20 and all 40 requests to see what a shorter check would miss.
To find the maximum common decode multiplier at the 0.8 target, keep each
take's other wall time unchanged. Sort the 40 allowable multipliers and use
the third smallest, so at least 38 requests meet the target. Null means
that even zero decode time would miss it. This calculation cannot predict
a slower device, changing thermals, playback or a production gate.

For the proposed lower tier, target warm p95 at or below 0.8 in repeated
20–30 minute sessions and require positive playback margins. Check actual
duration and code group counts before counting a session toward that target.
A shorter session or a prematurely ended long input leaves that question open.
This is a headless diagnostic. It cannot measure speaker output, establish
energy per valid second or exercise UI scheduling. Use real playback, pressure
and recovery checks plus separately authorized energy collection on the same
hardware. Keep the public floor unchanged until the full matrix and distribution
requirements are satisfied.

### Battery use over Wi-Fi

iOS refuses an app its own energy account, but the phone's battery gauge can compare two builds. With
the phone unplugged and on the local network, `idevicediagnostics -n ioregentry AppleSmartBattery`
from libimobiledevice reads it in under a second and changes nothing. In `PowerTelemetryData`,
`AccumulatedSystemLoad` adds up the power of the whole phone in mW once a second, and
`SystemLoadAccumulatorCount` counts those seconds. New totals appear every 20 seconds with the phone's
own `UpdateTime`. The change of the first divided by the change of the second is the mean power.

- It covers the whole phone. Keep the screen, its brightness and the network the same for both builds.
- Use runs of several minutes without a pause, at least two for each build in opposite order, and divide by
  the seconds of finished audio. Single takes are too short.
- The entry also holds serial numbers. Save only the fields named here.

On December 30 two runs of the same build agreed within 1 percent. See the
[result](claude-takeover-plan.md#cost-of-the-exact-path-on-an-iphone).

### Development-device preflight

```sh
scripts/ios_device.sh preflight
scripts/ios_device.sh device-state
```

`preflight` and `device-state` verify the paired CoreDevice identity and reachability; preflight
also checks the selected Xcode's iOS Platform Support, signing, and the existing app-build and dSYM
readiness. Signing readiness means a currently valid **Apple Development certificate and its
private key** for the selected team—not merely a team environment value, an expired certificate,
or an Apple Distribution identity. The privacy-safe
`scripts/lib/ios_signing_identity.py` helper distinguishes expiration, a missing private key,
team mismatch, and a missing certificate before package resolution or compilation. Repair an
expired/missing identity in Xcode → Settings → Accounts → Manage Certificates; do not revoke or
regenerate unrelated distribution identities. `device-state` treats reachability as its only
blocker and also reports the current lock state. The XCUITest runner independently rejects a phone
that CoreDevice reports as locked before invoking `xcodebuild`. Install or repair iOS models through the
visible Settings → Voice models section; neither device scripts nor normal UI tests install them.
The sole exception is the separately selected `scripts/ui_test.sh ios model-download` lifecycle
diagnostic, which uses an isolated app-support root and is never part of smoke or benchmark.

The remaining plain verbs are the pieces the lanes below compose: `doctor` is the environment and
device preflight, `build` the signed device build (`-Onone`; `--optimized` is the shipped topology),
`install` installs that build, `launch [spec]` starts it (with the diagnostics runner when a spec is
given), `console [spec]` is an attached launch streaming the diagnostics stdout live, `logs [spec]`
tees the same stream to `build/artifacts/diagnostics/ios/logs/<run>.log`, `debug [spec]` is an
attached launch with LLDB attach guidance (the `get-task-allow` build), `pull [dest]` copies the
app-container diagnostics mirror back, and `device-state --json|--json-v2 [watch [--interval N]
[--count N]]` emits machine-readable reachability and lock state, optionally polling. A diagnostics spec is
`<mode>:<variant>:<text>` with mode `custom|design|clone` and variant `speed` (the internal contract
variant identifier for the one shipped hybrid model per mode since `RF-59`).

### Explicit screen protection after device work

The maintainer enters any XCUITest authorization code directly on the phone. Never ask for it
in chat. Keep the phone unlocked for the tests. This procedure never disables Auto-Lock.

When the maintainer authorizes Auto-Lock restoration, use the existing physical-device XCUITest
runner to inspect the real Settings route before unattended work, then enable the timer after
all device work and collection have ended. Check for active workers and other sessions before
each command. Declare lead-only operation only after confirming the host is clear.

```sh
scripts/ui_test.sh --lead-only ios screen-protection --scenario inspect --retain-result
# Complete all authorized phone work and collect its evidence before the next command.
scripts/ui_test.sh --lead-only ios screen-protection --scenario enable --retain-result
```

The default is read-only `inspect`. Only explicit `enable` chooses **3 minutes** and verifies the
persisted value on the parent Settings row. English and French Settings are supported, including
**Luminosité et affichage → Verrouillage automatique**. An unknown, restricted or unavailable
control fails the check. No other setting or Vocello data is changed.
The test returns to Home. Its retained `screen-protection.json` and screenshots distinguish
route inspection from a verified timer change. It never runs implicitly during another lane.
Auto-Lock readback is not proof the screen is already locked or that Always-On Display is off.
After three minutes without interaction, check the actual lock with `scripts/ios_device.sh device-state --json-v2`.
The field `signals.coredevice.lock.deviceLocked` comes only from CoreDevice's current `passcodeRequired`
value (`unlockedSinceBoot` describes historical unlocking), and a missing or malformed value stays
unknown. Retain raw readbacks privately. Do not start another device lane after final protection.
If this route fails, stop unattended device work and report that protection still requires
operator action.

## Explicit XCUITest lanes

Shared `VocelloiOSUITestCase` journeys select English using process-local launch arguments so
exact model-status assertions do not depend on the phone's language. They read the saved App
Language choice from the Settings root row's value, open the genuine picker only to change it,
temporarily select System Default, and restore the original choice during session cleanup. They never write global `AppleLanguages` preferences.
The Settings `localization` walk explicitly overrides the process language for French-Default
(including translated title and localized Settings-row assertions; the earlier take-variation control
was retired in RF-58), in addition to Default, AX-L,
AX-XXXL and pseudo-AX-XXXL. Keep each layout's full-visibility assertions and retained captures;
neither a default-language pass nor a compile substitutes for bilingual device acceptance.

The development lanes build once per source tree: `build-for-testing` writes its log to
`<run>/xcodebuild-build.log` (copied to `xcodebuild.log` on failure, so signing and provisioning
failures still classify as infrastructure), then `test-without-building` runs the `.xctestrun`.
A marker in the iOS DerivedData binds the build inputs' fingerprint (`tree_fingerprint.py
--build-inputs`), the Xcode version, the phone, the team and the digests of the app, the test
bundle and the `.xctestrun`; while all of them match, the lane prints `build-for-testing skipped`
and tests the existing products. A product another build overwrote (a routed check that compiled
the UI bundles, `ios_device.sh build`) changes a digest and is rebuilt, never tested. Both halves
run inside the `xcuitest` step.

Smoke diagnostics are collected before the aggregate failure exit, including when XCTest fails.
A passing memory-pressure diagnostic subset cannot override a failed UI or long-form test.
If an older runner omitted collection, preserve its failed ledger and put any recovered telemetry
in a separate supplemental bundle with original run identity and digests; never rewrite the run
as PASS.

Serialize macOS and iOS `xcodebuild` commands: the host-wide native lock is held throughout XCTest,
not just build/package resolution, across every checkout and agent worktree. A concurrent native
command waits for it (and names the holder each minute). Run read-only analysis or Python fixtures alongside a device lane instead;
do not bypass the lock or clear a cache to resolve legitimate contention.

After adding, moving or deleting files under a globbed Xcode target, regenerate the project with
`./scripts/regenerate_project.sh` in the same commit (see
[development-workflow.md](development-workflow.md)).

```sh
scripts/ui_test.sh ios smoke
scripts/ui_test.sh ios localization
scripts/ui_test.sh ios benchmark
# Filtered benchmark example:
scripts/ui_test.sh ios benchmark --modes custom --lengths short --warm 1 --label "focused"

# Source-bound exhaustive control and pairwise-generation audit:
scripts/ui_test.sh ios control-audit --scenario inventory --retain-result
scripts/ui_test.sh ios control-audit --scenario stateful --retain-result
scripts/ui_test.sh ios control-audit --scenario external --retain-result
scripts/ui_test.sh ios control-audit --scenario accessibility --retain-result
scripts/ui_test.sh ios control-audit --scenario generation --take-limit 5 --retain-result
scripts/ui_test.sh ios control-audit --scenario all --retain-result
scripts/ui_test.sh ios control-audit --scenario all --resume RUN_ID --retain-result

# UI-performance frame-health lane (ios-ui-2026-08):
scripts/ui_test.sh ios perf [--label RUN_ID]

# Explicit isolated background-transfer diagnostics, not a normal UI lane:
scripts/ui_test.sh ios model-download --scenario diagnose
scripts/ui_test.sh ios model-download --scenario queue
scripts/ui_test.sh ios model-download --scenario upgrade
scripts/ui_test.sh ios model-download --scenario acceptance
scripts/ui_test.sh ios model-download --scenario soak --iterations 3
scripts/ui_test.sh ios model-download --scenario recover
scripts/ui_test.sh ios model-download --scenario acceptance --engine-profile legacy|chunked|chunked-multisession|chunked-bounded

# Opt-in diagnostic and acceptance lanes that never run in smoke, benchmark, CI, or release:
scripts/ui_test.sh ios delivery-cohort --text SCRIPT [--takes 20] [--label RUN_ID]
scripts/ui_test.sh ios purchase [--scenario lifecycle|exports] --retain-result
```

`--engine-profile` selects the download engine the lifecycle proof exercises; `delivery-cohort`
runs N identical Neutral Custom takes through the production UI as a delivery-consistency
diagnostic and never publishes benchmark history; `purchase` is the
[local StoreKit purchase lane](#local-storekit-purchase-lane).

`--retain-result` on any lane writes an untracked `retention-pin.json`
into the run artifact so routine UI-result pruning keeps it; remove the pin only after the
evidence set is retired.

The iPhone matrix keeps the shared short/medium/long ordering; its long script is the historical
150-character text from the era of the 150-character limit, kept fixed for benchmark-history
comparability (the shipping single-take limit is 900, memory-qualified 2026-07-24). macOS retains
the extended >220-character long corpus; the iPhone lane never bypasses the user-facing limit.

### Live preview timing

For a local check of live preview timing, use the internal UI benchmark on an
unlocked physical device. Keep its audio route fixed. Review the run's
`telemetry-summary.txt`, `screenshots/index.json` and interruption evidence.

```sh
scripts/ui_test.sh --lead-only ios benchmark --modes custom,design --lengths medium,long --warm 1 --no-publish --retain-result
```

On iOS the UI test build uses `VOCELLO_INTERNAL_DIAGNOSTICS`. Its app rows
record post-trim queued frames, sample rate and relative enqueue times. The
first positive player-clock observation estimates the node's origin.
Treat that estimate, scheduling, route latency and first audible sound as
separate measurements. No device names or output samples are captured by this probe.

The two-chunk replay doubles the later enqueue intervals and adds a 750 ms
stall. A negative margin predicts a possible underrun. A positive margin
still requires route-specific playback checks. Each summary identifies the
run-local position, mode, length and warm state. It reports a reason when
clock observations are missing, an interruption occurs, queue durations
disagree or the engine and app chunk counts differ. For example, the last
chunk can reach the app after generation completes. The replay does not
change when playback starts.

### XCUITest coverage

| Lane | Scope |
| --- | --- |
| Smoke | Four journeys. Standard: exact app launch, Studio mode and tab navigation, visible model and clone-reference readiness, one visible user cancellation, one run-scoped critical-memory cancellation with cancel-before-unload diagnostics, post-pressure engine reuse, no cancelled History rows, and one real completed Custom History row. Long-form: a >2,000-character script routes to a project, streams every segment with live narration, surfaces the joined output in the inline player, and History shows search-flattened rows plus the grouped project with its expandable per-segment map. Record then play (AUD-02): a clip recorded from Clone's reference plays to its end in the save sheet's review, and the sheet closes without saving. Dock layout (RF-24): each Studio mode, prepared with its benchmark setup, keeps an idle Generate just above the tab dock; nothing is generated |
| Benchmark | Ordered, configurable Studio matrix with pulled telemetry, readable audio, audio QC, thermal and timing evidence; the default is exactly 29 takes |
| Control audit | Source-bound inventory, stateful, external-system, accessibility, and 201-row all-pairs generation scenarios. Schema-v3 plans speak the exact tracked corpus without ownership markers. Bounded read-only before/after History censuses must prove exactly one new persisted row, followed by exact full-player transcript verification before pin/delete. Versioned observations bind row ID, generation UUID, script digest, exact seed, and preserved cleanup baseline. Existing identical user text is never normalized away. Host validation preserves byte-exact v1/v2 historical plans, including original numeric stress failures. One verified History carrier per mode freezes the normally obtained seed; test-runner-only resume metadata identifies that exact row and requires visible seed agreement before pinning. Resume rejects changed source, build, device, plan, uncorrelated ownership, or zero observations. Final-plan cleanup removes only verified carriers and the plan-owned Clone fixture. Clone has no fabricated delivery dimension. Missing, blocked, infrastructure, harness, and product outcomes remain distinct; global destruction is cancelled, never counted as exercised. |
| Model delivery | Fixed test-owned root normalized through visible state-appropriate controls. `diagnose` covers Custom cancel/restart/process adoption/Ready/remove; `queue` proves independent active/queued cancellation; `acceptance` adds Design/Clone shared-component reuse and all-model removal; `soak` repeats the lifecycle; `recover` inspects and visibly clears retained failure state without starting a transfer. Every transfer records exact logical bytes, milestone row/bar screenshots, phase activity, action exclusivity, five-minute advancement bounds, correlated delivery events, and exact canonical-state preservation |
| Perf | Twelve frame-health scenarios (`Tests/VocelloiOSUITests/VocelloiOSPerfUITests.swift`), each a fresh app launch with the in-app `CADisplayLink` probe pinned to the app's 60 Hz cap and one marked wall-clock window; `scripts/check_ios_ui_perf.py` joins windows to the pulled 500 ms probe rows |

Smoke explicitly selects those four journeys; the class's other tests run only in their own lane or
named scenario. The Settings layout walk is selected only by
the separate `localization` lane; running smoke does not repeat it. Model-dependent journeys require
the current catalog's Ready state: an installed model showing Update Available is not readiness proof.

The control-audit accessibility lane checks targets and `.textClipped` at Default, AX-L,
AX-XXXL, and pseudo-AX-XXXL, then runs the complete system audit without a forced size. The system
clipping audit can pass an ellipsized label whose accessibility name is complete. Inspect the
retained screenshots as well; automatic PASS alone does not establish untruncated visual reflow.

The stateful lane registers observed original toggle/setting values (the earlier take-variation
control was retired in RF-58) before mutation and awaits
its session cleanup through XCTest teardown, including after assertion aborts. Failed or skipped
restoration remains failure; never replace an unknown original value with a default. The inventory
and simple saved-voice enrollment journeys still need equivalent preservation of Studio selections,
draft and consent before use against personal state; do not infer that protection from the stateful
lane. See the current checkpoint for this explicit acceptance limitation.

Settings reveal uses the shared test-only `VocelloUISettingsReveal` helper. It preserves full
visibility and whole-dock clearance while issuing slow native touch swipes on wholly visible
static-text descendants of one genuine containing scroll view, never full-window or coordinate
gestures. Anchors are bounded to half the safe viewport, independent of the remaining reveal delta,
so expanded descriptions can remain usable when there are no short labels. Missing/ambiguous
containers, an unsafe container center or no wholly visible bounded text anchor fail closed.
Pointer-based `scroll(byDeltaX:deltaY:)` is not supported on the touch-only iPhone. Native swipe
distance is not controlled by the requested reveal delta or velocity. Each gesture is followed by
a fresh geometry sample; direction reversal reduces the search step limit, unchanged frames stop
the search, and oversized full-visibility requirements remain failures. The separate navigation-only
band is not layout acceptance. Retained pre-gesture and failure attachments include sampled frames
and desired movement. Host geometry tests do not prove actual UIKit scrolling; new physical
AX-XXXL/pseudo acceptance is required after changes.

Every lane uses the paired physical-device destination. Tests use stable accessibility identifiers,
condition-based waits, XCTest activities, screenshots, and failure attachments. Coordinate tables,
OCR taps, alternate UI drivers, and fixed sleeps are not supported — the perf scenario file is the
one recorded exemption (`scripts/repo_invariants.sh`): its paced sleeps ARE the measured
workload, and its sweep gestures anchor on the application root so deep per-event accessibility
re-queries stay out of the measured windows.

Lane qualification is deliberately stricter than the XCTest counter. The `ui_test.sh` terminal
status is authoritative because it also owns post-test diagnostics, crash deltas, artifact
composition, policy validators, and cleanup. If those required phases are stopped after all XCTest
cases pass, the `.xcresult` remains useful partial evidence but the lane remains failed and must be
rerun with a new ID. Never relabel the retained bundle or cite its test count as a complete PASS.

### Focused smoke scenarios

`--scenario` runs one journey alone. `record-then-play`, `studio-layout` and `long-form` are also
part of full smoke; the others run only when named. `startup-retry` is described in the
[app guide](ios-app-guide.md#startup--sourcesiosiosappbootstrapswift).

**A retained long-form transcript, without regenerating.** For the deterministic harbor smoke
fixture, first resolve the exact test-owned History ID from the retained run, then run:

```sh
scripts/ui_test.sh ios smoke --scenario history-transcript --history-row-id generation-N --retain-result
```

This opens that row through genuine History controls, attaches its complete transcript before
closing the player, clears the test search, returns to Studio and terminates the test session.
It neither generates audio nor deletes/pins History. The private attachment remains untracked;
`history-transcript-summary.json` contains only identities, digests and length. The collector rejects
missing, duplicate, malformed or cross-run attachments. Its result is **observed**, not full smoke,
audio-quality, restoration or candidate acceptance. The separate required-step workflow preserves
source identity, XCUITest status and crash collection without requiring a fabricated pressure event.
It is unavailable in preinstalled-candidate mode.

**Foreground exit (PA-15):**

```sh
scripts/ui_test.sh ios smoke --scenario foreground-exit
```

It starts a Built-in take, presses Home once the live preview streams, waits in the background and
returns. The notice (`textInput_backgroundNotice`) must show, no player or error may remain, a new
take must complete and appear once in History, and the interrupted take must never appear. The
pulled run-scoped diagnostics must hold exactly one `generation_cancel_barrier_returned` record with
reason `shutdown`, no `*_cancel_failed` event, exactly one cancelled app generation and no failed
one, and a successful generation after the barrier (`check_ios_smoke_acceptance.py --scenario
foreground-exit`).

**Record then play (AUD-02).** A first run waits for the human-answered microphone and speech
prompts:

```sh
scripts/ui_test.sh ios smoke --scenario record-then-play
```

**Studio layout (RF-24).** It takes a few minutes and generates nothing. With the
default text size pinned, each mode is prepared with its benchmark setup and an idle Generate must
sit within 48 pt above the tab dock; Clone's canvas must carry no reference transcript, and its
Reference panel must review it and follow an edit:

```sh
scripts/ui_test.sh ios smoke --scenario studio-layout
```

**Long-form project (RF-18).** It takes about 15 minutes. Every take samples as Expressive (the
Take variation setting is retired, RF-58), so no persisted setting decides the outcome. It has no
memory-pressure gate, because only the full smoke forces that event:

```sh
scripts/ui_test.sh ios smoke --scenario long-form
```

**Background warm-up (BG-01):**

```sh
scripts/ui_test.sh ios smoke --scenario background-warmup
```

The store must suppress proactive work after losing its foreground permit. The scenario
checks that backgrounding during model work does not terminate the app. Each pass runs in a
fresh process, presses Home while model work is visibly in flight, waits 15 s and returns:

- after choosing the benchmark clone voice, as soon as the composer's readiness row shows "Preparing
  reference" (the proactive prime);
- after Generate on a cold Built-in model, while Stop shows and no live preview has started (the
  take's load and warm).

The process must still be running after every dwell and the crash delta must stay empty. Each test
records what each pass observed and fails when no pass left with the work in flight. The Clone
test reads one readiness label per poll. If no expected state appears, it reports the observed
categories and fails before pressing Home. A fast Ready or live preview can still trigger the
next planned pass, up to three. On return, the Clone selector and status must be hittable before
capture. The Clone pass uses the smoke run ID for the device recorder. To diagnose a missed
interruption, collect just that run with `scripts/ios_device.sh pull DEST --subtree RUN_ID`.
Compare `clone_reference_prime` and any `proactive_warm_blocked` entries in
`memory-contexts.jsonl` with the `clone_preparation_state` phases. These phase records omit
the reference key and error text. Only the visible state counts for the interruption check.
Interrupted takes are discarded, so no smoke generation diagnostics are gated.

The long-form acceptance fixture removes its final separator space before entry so exact joined
History comparisons use canonical input. Do not normalize the observed player value or ignore
missing words/punctuation. On mismatch, the shared verifier retains the actual value before dismissal;
keep the original failure and compare it with planner behavior before regenerating any output.

### Local StoreKit purchase lane

If a prior run stopped on `preexistingLocalTransactions`, keep that
failure and leave the existing transactions intact. The maintainer
decides whether to clear the local test state. Once clean, start a
fresh run with a new ID. Other wireless checks can proceed independently.

```sh
scripts/ui_test.sh ios purchase --retain-result
scripts/ui_test.sh ios purchase --scenario exports --retain-result
```

`VocelloiOSPurchaseUITests` drives the real purchase sheet over an `SKTestSession` on
`Tests/Fixtures/VocelloExports.storekit`, a local fixture with an arbitrary $0.99 price that only
the UI-test target bundles; shipping targets and schemes never activate it. No live Apple Account,
charge, account edit, app-data deletion or production entitlement override is used. The native Xcode
transaction environment and the fixture price must be proven before Buy or Restore. Preexisting
local transactions block the run; test-owned transactions are deleted after success or failure and
the app is terminated. A cleanup failure blocks acceptance, and a runner crash that prevents
teardown needs the local session resolved before another attempt. Always pass `--retain-result`
(the script does not refuse a run without it).

- **`lifecycle`** (default, 13 phases): initial lock, restore without ownership, simulated
  cancellation, purchase, relaunch, restore, revocation, an unverified purchase that stays locked
  with its notice until Restore grants it once StoreKit verifies it (AUD-07), pending approval and
  approval delivery. The cancellation arm reads back cleared error injection and resets session
  options before the positive purchase: on the canonical phone, clearing the error alone left the
  next transaction failing. Never replace that isolation with retries or a production bypass.
- **`exports`** (29 phases): needs an accessible History clip in each mode and the installed Design
  model. It takes StoreKit offline as the app sees it (Apple's fault injection fails product
  loading, purchase and App Store sync while the phone stays connected) and checks that the unlock
  survives a relaunch and a failed Restore. History-menu, full-player and Studio inline sharing are
  checked while owned and revoked, with free Built-in controls and internal playback; it reuses one
  visible-provenance row per mode and edits, pins or deletes none. It generates one short Design
  take, which stays in History, for the inline card. System sharing is cancelled, never sent or
  saved.

The fixture observes the in-app interface language, selects English through Settings for its
English assertions and restores the observed choice, also after a failure; process launch language
alone does not override a saved in-app choice. The French system share sheet is closed by its stable
`header.closeButton`. The test restores the History filter it snapshotted (not an assumed All), the
Studio mode, Design brief and Design script, returns to the original tab after dismissing any modal
and stops the app; background interruption never triggers foreground takeover during cleanup.

`scripts/ios_purchase_acceptance.py --require-restoration` (the lane always passes it) writes
`local-purchase-summary.json`. It accepts only the current result schema 5 with every ordered phase,
the exact run and fixture identity and the transaction, tab, History-filter, Studio and app-stop
restoration observations; older schemas stay readable but cannot qualify, and cross-scenario
qualification is rejected. Zero-test bootstrap failures stay failed infrastructure runs, never
retries or purchase passes. The `.xcresult`, screenshots, source receipt and crash delta stay
untracked.

Neither scenario qualifies the live App Store's offline cache, the App Store sandbox or the
processed TestFlight candidate; the [submission runbook](ios-appstore-submission.md#1-privacy--compliance-app-store-connect)
owns those checks (RF-12).

### Already installed distribution candidate

After separately authorized signing/upload and installation, use:

```sh
scripts/ui_test.sh ios smoke --preinstalled-candidate <verified-release-directory> [--scenario ROW] --retain-result
```

These are **black-box journeys** on the installed candidate, not the instrumented smoke suite.
`--scenario` picks an RF-15 row (`scripts/ios_candidate_acceptance.py` maps each to its tests):

| Row | Journey |
| --- | --- |
| `navigation` (default) | every tab, and the version in About |
| `modes` | a take in each mode in English and in French, chosen with Studio's language picker |
| `clone-voice` | the benchmark clone voice saved from a Voice Design take of its brief, then handed to Clone; with the voice already saved, only the handoff |
| `voice-lifecycle` | a Design take saved as a voice, then deleted from Voices (F-01) |
| `one-word` | a one-token script in each mode (DA-04) |
| `record-then-play` | a clip recorded from Clone's reference plays to its end (AUD-02) |
| `long-form` | a long-form project, then one segment regenerated |
| `accessibility` | XCTest's audit on Studio, Settings and the purchase sheet; clipping at AX-XXXL |
| `all` | every row above, in one run |
| `first-launch` | onboarding when it shows, then every shipping model that is not installed, started from its Install or Retry control, bottom row first (`pro_clone`, `pro_design`, `pro_custom`) in Voice Models; run it first on a fresh install, never inside `all`. On a set-up phone it reinstalls only the missing models, which is how RF-35's Wi-Fi reinstall runs. Its kept `first-launch-outcome` attachment says whether it walked onboarding and which models it downloaded, and only a run that walked onboarding is first-launch evidence |

The journeys share `VocelloiOSUITestCase` and `VocelloiOSSharedJourneys.swift` with the development
lanes. In a candidate session the app gets no environment, and launch arguments only for standard
UIKit preferences (Dynamic Type); English comes from the visible App Language picker. Nothing reads
telemetry or the app's container, so a row proves only what its visible UI shows.

Preconditions: onboarding done, the three models Ready, and the benchmark clone voice in Saved
Voices (only `clone-voice` creates it; XCTest runs a class's tests in name order, so inside `all` it
runs before the rows that use the voice). The rows turn Clone consent on. On a fresh install the
order is `first-launch`, `clone-voice`, then `all`. Keep the phone awake while models download.
The app keeps the screen awake only during generation. The maintainer controls any temporary
change to Auto-Lock. On first launch, TestFlight shows its What to Test sheet. Open the app
once and tap Continue before the first row. No test dismisses the sheet. On October 27, 2026,
build 26 timed out waiting for `rootTab_studio` with the sheet still open.

Permission prompts stay with the maintainer: no row answers one. A fresh install asks for Speech
Recognition at the first Save as Voice (`clone-voice` and `voice-lifecycle`) and for the microphone at
the first recording (`record-then-play`), so those rows need the maintainer at the phone the first
time; `first-launch`, `navigation`, `long-form` and `accessibility` raise no prompt and run
unattended, and `modes` and `one-word` do too once the clone voice exists. The clone voice saved
on a candidate phone shares only its name with the development phone's benchmark voice; never compare
their clone takes.

What a run leaves on the phone. Restored while the app is still running at the end: App Language,
each mode's Studio language, and the `RF15 Candidate Voice` throwaway (also removed
at the start of the next voice-lifecycle run). Left changed: Clone consent, each mode's script, the
Design brief, Clone's reference (the benchmark voice), the new takes and long-form project in History,
and the completed project in Studio.

The helper validates command-bound iOS release evidence and requires a clean tree at the release
commit, or at a later commit that changed no product input (`Sources/`, `Packages/`, `project.yml`,
`QwenVoice.xcodeproj/`): the installed binary is fixed, so a runner built from such a commit still
matches its UI (`runnerRelation` in the identity records which). CoreDevice must identify exactly one matching bundle/version/build
with `builtByDeveloper == false` (the field `devicectl device info apps` reports), before and after
testing; unknown origin fails closed. A development build of the same version and build still
reports `true`, and TestFlight may then show Open without replacing it. On a phone paired for
development CoreDevice also reports the team's own TestFlight build as a developer app (observed
2026-10-24 with build 24 under TestFlight's orange dot); `--candidate-origin-attestation "STATEMENT"`
then records the maintainer's word as the origin proof (`originProof: maintainer-attestation`, with
the observed value), and bundle, version and build are still checked before and after. This
binds the unique version/build to approved IPA evidence but does **not** claim to measure the
installed TestFlight binary's digest.

The standalone `VocelloiOSCandidateUI` scheme has no production-app dependency. Only its test runner
is built and installed. Xcode's documented `UseDestinationArtifacts` mode prevents installation
during `test-without-building`. Runner configuration rejects target-app build products and removes
all xctestrun-level app arguments and overrides. Before installing it, the lane verifies the runner's
signature: Xcode's incremental build can re-sign the test bundle without re-sealing the runner
around it ("a sealed resource is missing or invalid", 2026-10-25), and devicectl then refuses it.
A runner that fails verification is re-sealed with the certificate that signed its test bundle and
the test target's entitlements, as Xcode's own CodeSign step does; `candidate-runner-signature.log`
records it, and a runner that still fails verification fails the run. It never pulls the distribution app's private data
container. Each journey retains screenshots and its candidate identity. A missing, failed or
duplicate journey, or a missing identity attachment, fails the run. Collection of post-run identity,
attachments and system-crash deltas is attempted even after failure/interruption; new system reports
require review.

Keep this evidence separate from instrumented engine receipts and the 201-take campaign. The offline
relaunch, answering permission prompts and the hand VoiceOver pass are not journeys here and are
still performed on the processed candidate. Never uninstall the app or bypass onboarding from a
row. The maintainer handles fresh installation. Only `first-launch` walks the onboarding it shows.
If explicitly requested, restore [Auto-Lock](#explicit-screen-protection-after-device-work)
after collecting all device evidence.

### Checks XCUITest does not cover

Every UI check runs as an XCUITest lane. Add a scenario for any missing app journey.
The table distinguishes checks that need the maintainer from automated steps in the same workflow.

| Check | Route |
| --- | --- |
| AUD-01, a file opened during onboarding | Maintainer: a fresh install and the system share sheet |
| AUD-02 hand checks (music through launch, Silent switch, interruptions, Control Center mid-recording) | The maintainer handles audio routing and interruptions. |
| Startup Retry after a forced startup error | XCUITest (`ios smoke --scenario startup-retry`) |
| Explicit Auto-Lock restoration after testing | XCUITest ([screen protection](#explicit-screen-protection-after-device-work)). The maintainer handles other system settings. |
| Hand VoiceOver row | Maintainer: VoiceOver is a system setting |
| Offline relaunch | Maintainer: airplane mode is a system setting |
| RF-35 cellular download (switch off waits, switch on completes) | Maintainer: Wi-Fi off is a system setting |
| RF-35 navigation row and Wi-Fi reinstall, the ~30-take machine screen | XCUITest (`first-launch`, `navigation`, `modes`) |
| Purchase rows | XCUITest; the purchase confirmation sheet is the maintainer's |
| ASR-06 file protection and backup proof | Follow [device proof on the signed candidate](privacy-storage.md). The maintainer makes the backups, locks and restarts the phone. The lead reads the backup manifest and drives the app through XCUITest. |
| TestFlight installs | Maintainer, in the TestFlight app |
| Removing a model before a reinstall row, in-app settings, reproductions | XCUITest: an existing lane's scenario or a new one |

Vocello never uses or operates iPhone Mirroring. The iOS `ui-preflight` passively checks for
interference and refuses a lane if Mirroring is open, even if CoreDevice reports an unlocked phone.

The development `VocelloiOSUI` scheme keeps explicit test attachments and discards automatic
screen captures. A failure after Home or app termination could otherwise include unrelated
content. Failure screenshots require the app to be in the foreground before and after capture.
Treat older and other schemes' automatic frames as private and skip any whose scope is uncertain.

After every XCUITest lane, review `<run>/screenshots/` (readable names, `index.json` with the
test, time and failure flag). Inspect each safe failure frame and each safe named state the
row asserts. Report clipping, overlap, a wrong state, untranslated text or an unexpected dialog.
For visual QA follow `vocello-ios-validation` and report uncovered frames separately.

### Control audit

The control-audit plan is generated before Xcode contacts the phone:

```sh
python3 scripts/ios_control_audit.py validate
python3 scripts/ios_control_audit.py generate-plan \
  --source-identity SOURCE_ID \
  --output /tmp/vocello-ios-control-plan.json
```

The raw plan, JSONL observations, `.xcresult`, screenshots, logs, device state, crash delta, and
cleanup proof stay untracked below the run artifact directory. The composer validates run and
source identity and assigns only the terminal vocabulary in
`config/ios-control-audit.json`. A required row without an observation becomes
`SKIPPED_AFTER_FAILURE`; permission or destructive work that cannot be restored becomes
`BLOCKED_PRESERVATION_POLICY`. Neither is a passing result. The campaign contract is `config/ios-control-audit.json`; the
[current checkpoint](../development-progress.md) routes to the primary roadmap.
Do not repeat completed phases merely for a green aggregate or reuse a token after source changes.
`--retain-result` pins the bundle before Xcode starts, including legacy-shaped metadata.

The RF-07 runner defaults generation/all to **five takes per invocation**; `--take-limit 1..201`
sets an explicit bounded shard and `--resume` selects its source-bound start. The immutable plan
still contains all 201 rows. The summary separates `shard.result` from the campaign `result`, lists
`unscheduledTakeIDs`/`remainingTakeCount`, and preserves prior failures. A passing shard is never a
passing campaign; missing observations *inside* the scheduled range remain failures.

Observation schema v2 flushes each request-prepared, player-visible, terminal, and final-restoration
event immediately as a retained XCTest attachment, with a run-local contiguous sequence. Collection
rejects missing/corrupt bytes, mixed runs, duplicate/gapped sequences, and does not replace existing
output on failure. Nonterminal stages retain early identity but cannot manufacture a terminal PASS.
Legacy plan fields in each row describe the expectation; `observedSelections` separately records
selected UI IDs. `playerEvidence` requires Play/Pause transitions and a changed scrub position while
paused, so missing controls or natural playback advance cannot qualify as successful scrubbing.
Playback probes preserve a typed failure and the generation identity before further navigation;
their predicate timeout must not bypass restoration via XCTest's stop-on-failure exception.
XCTest teardown always ends the audit's app session, but session termination alone cannot supply
a missing restoration observation or qualify an interrupted shard. Failed playback outputs stay
retained; no unobserved History-row identity grants permission to delete them.
History text entry waits for the real field and keyboard before one replacement, then verifies its
value. No automatic test/generation retry is added. These source repairs require a physical pilot.
Runner PASS is written only after required-step finalization; failure exits also finalize the ledger.

New generation/all runs declare `controlEvidenceVersion: 2`. Their dedicated
`ui-ios-control-audit-generation` required-step workflow makes device correlation mandatory.
Correlation schema v2 overrides UI-only row PASS on missing or divergent evidence; missing
evidence is a harness failure, not a synthetic product defect. Warm coverage is evaluated across
the source-bound campaign chain: incomplete shards may leave it PENDING, but complete campaigns
must prove genuine warm receipts in every mode. Row order never establishes warm state.
Whole-output quality warnings remain explicit `passedWithWarnings` shard outcomes and cannot
authorize promotion or a clean complete campaign.

Each completed take requires real request/player/controls PNGs (CRC and raster checked) and the
published PCM WAV matching the engine's existing `samplingWAVDigest`. The diagnostics-only mirror
copies audio before run-owned History cleanup, never moves the accepted output, and bounds each
run to 201 files / 256 MiB, with a 64 MiB per-file ceiling. These private copies stay in the app's
purgeable Caches diagnostics root and the ignored, pinned host run bundle; capture failure fails
host qualification rather than synthesis. Retain failed/warning evidence for investigation.
Resume validates correlation/observation digests and all retained artifact bytes before selecting
the next row. Original schema-v1 reports remain historical evidence; do not upgrade or rewrite them.

Generation resume state is schema-versioned and fail-closed. A failed take that already emitted a
terminal `PRODUCT_FAIL`, `HARNESS_FAIL`, or `INFRASTRUCTURE_FAIL` observation remains represented,
and the next run starts at the immediately following unattempted row. In legacy observation streams, if the process failed without
a terminal observation for its in-flight row, that row is recorded as `SKIPPED_AFTER_FAILURE` and
is not retried automatically. Version-2 state carries every such skip across multi-failure resume
chains; version-1 retained state remains readable. A gap that is neither observed nor explicitly
carried as a skip rejects the resume instead of silently losing matrix coverage.
New observation-v2 runs additionally require collected restoration and a terminal observation for
each staged take. An interrupted stage cannot be skipped by guessing: retain it for forensic
reconciliation. A clean, fully represented shard boundary never skips the next take merely because
later host finalization failed. Zero-observation and cross-source resumes remain forbidden.

A pre-observation failure has no row-level resume boundary. Schema-v3 ownership requires one new
persisted History row relative to the complete pre-generation census and an exact full-player
transcript match. Search text only narrows the list; identical preexisting user rows grant no
ownership. The optional observation block records before/after/final row IDs, transcript agreement,
and whether the row remains a seed carrier, alongside the genuine completed generation UUID.
Missing, duplicate, or inconsistent identities stop before mutation or seed adoption.
After a source correction, preserve the failed bundle and begin again at row 1 with a new frozen
identity. Generate that plan only after the final tracked commit, because documentation and contract
changes also change the full-tree identity.

A visible generation failure has only a production Retry action. The audit therefore records the
failed request and ends that XCUITest shard without pressing Retry; a separately invoked,
source-bound resume continues at the next row. The shard keeps its first successful run-owned
History row for each reached mode instead of deleting it. The host validates the exact prior
run/source/plan chain and telemetry correlation, including the ownership digest, before passing
carrier metadata to the test runner. The resumed launch locates that exact row ID, proves its full
transcript and recorded UInt64 seed, and invokes that row's visible Pin seed action before
continuing. The final shard removes every carrier, any plan-bound imported Clone fixture, and every
audit-owned seed pin. `pinOwnedByAudit` preserves seed pins that predated the campaign; resume
checks every carried row against its original run's correlation, not only the latest shard's report.
A failed or interrupted shard retains those bounded artifacts as forensic and
resume state; it never falls back to a new session seed or recreates the Clone identity silently.

Warm/cold lifecycle state is always taken from the engine request receipt. The first row per mode
is an enforced cold sentinel; ordinary rows declare their state as observed, and composition
requires at least one genuinely warm receipt per mode. Row order is not residency evidence because
visible UI setup can outlast the iPhone idle-unload policy. A fixed-seed request that publishes
audio but reaches the model token ceiling before EOS is a post-generation incomplete take: it must
be discarded, absent from History, and surfaced as `generation.incomplete`, never described as a
startup failure or silently retried.

An automation-session bootstrap timeout becomes a run-level `INFRASTRUCTURE_FAIL` only when the
retained `.xcresult` and log prove zero launched test cases and there are no app observations,
assertions, generation requests, crashes, or QC results. Every unexecuted control remains
`SKIPPED_AFTER_FAILURE`; a manual rerun receives a new run ID and cannot overwrite the first run.
After a test has launched, a separate classifier may report `infrastructure_external_interruption`
only when the retained log proves a SpringBoard notification banner and
`NotificationShortLookView`, the `.xcresult` proves exactly one identified wait timeout, and no
product, harness, crash, generation, or QC failure coexists. It never turns the run into PASS and
never authorizes an automatic retry. See the
historical infrastructure findings (`2026-08-29-ios-control-audit-remediation.md`, archived in git
history); their dated runs do not qualify new source or guarantee Xcode bootstrap reliability.

### UI-performance lane (`ios perf`)

`VocelloiOSPerfUITests` runs 12 snapshot-free scripted scenarios at parity with macOS (7 confirmatory
scenarios plus `ios-harness-control`, `ios-history-filter`, `ios-history-filter-paged`,
`ios-player-scrub` and `ios-generation-active`). The probe writes `frames-<launchEpochMS>-<scenario>.jsonl` to the devicectl-pullable
`<app container>/Library/Caches/Vocello/diagnostics/ui-perf/` tree; markers travel through the on-device test
runner's stdout into `xcodebuild.log`, so marker and probe share the device clock. The
`perf-validation` step pulls diagnostics and runs `scripts/check_ios_ui_perf.py`, which
fail-closes on a missing/duplicate scenario, probe coverage below 90% of a marked window,
non-monotonic blocks, and non-canonical hardware (run-scoped device manifest + live `devicectl`
inventory must resolve to the canonical iPhone profile). The 55–65 Hz median-block-cadence band
fail-closes on `ios-idle-baseline` only — the quiet sentinel where cadence isolates whether the
pinned 60 Hz link was honored (Low Power Mode, thermal caps, idle throttling); both Low Power
Mode off and nominal thermals are run preconditions. On interactive scenarios an out-of-band
cadence is recorded as a `uiperf.cadence:*` warning (`passedWithWarnings`), never a failure:
block cadence there conflates system re-pacing with the main-thread stalls the lane exists to
measure (the macOS history-scroll baseline of 456 ms/s hitch — ~33 Hz effective — is the
canonical example). Artifacts: `ui-perf-report.json` and `ui-perf-gate.txt` under the run
directory, probe JSONL under `diagnostics/ui-perf/`. **Copy
`ui-perf-report.json` out of the run directory after any counted baseline that did not use
`--retain-result`.** For a multi-run campaign, prefer `--retain-result`: it preserves the complete
run bundle until the evidence set closes, while compact PASS history remains the durable tracked
record. `spread-v1` ceilings live in `config/ui-perf-thresholds-ios.json` (calibrated 2026-11-21
from three counted `iphone-17-pro` runs, closing `AV-14`); breaches on the seven enforced
confirmatory scenarios fail the run (exit 1, no evidence published), while non-enforced/exploratory
scenarios stay warn-only or unceilinged. On the canonical iPhone profile a PASS emits registry
evidence and publishes a platform-`ios` `ui-perf` record — the macOS UI-7 twin
(iOS UI refresh audit, `2026-08-29-ios-ui-refresh.md`, archived in git history).

## Pause and resume

1. Set the phone deadline before starting; reserve at least 20 minutes for collection/restoration.
   The release-first campaign starts with five takes, then may use up to 20 per invocation only
   after correlation and preservation succeed, splitting at mode boundaries and deadlines.
2. Stop between terminal, fully collected shards. If interruption is necessary, stop only the
   exact owned process and preserve the failed/partial run; never convert it to PASS.
3. Verify diagnostics, crash delta, observations, artifact digests, cleanup/restoration, and
   test-owned app termination. Run `scripts/clean_build_caches.sh --prune-ui-results --dry-run`
   and confirm required runs are `explicitly-pinned`. Retire pins only after explicit closure.
4. **Frozen source:** record run IDs, source/build/device/plan identities, outcomes, remaining
   rows and the validated next command in the existing untracked run checkpoints. Do not edit
   the roadmap, this guide, `CLAUDE.md`, or any tracked file between shards.
5. **Deliberate source checkpoint:** incorporate collected results into `config/roadmap.json`
   and the current narrative. A changed full-tree identity requires new acceptance identity;
   previous results remain history, never merged current-source PASS.
6. Before resume, use the runner's schema/identity/artifact validation. Never guess a cursor,
   retry a failed cell, replace a seed, or infer restoration from a green XCTest counter.
7. If authorized, finish with the screen-protection procedure and independent lock readback.
   No further device UI follows final protection.

For a time-limited phone window, set the stop deadline before launching a lane and reserve time
for its diagnostics and teardown. Do not launch work that cannot fit the remaining window.
Finish device collection and confirm test-owned app termination before releasing the phone;
documentation, deterministic checks, and publication can continue on the host afterward. If work
must be interrupted, stop only the exact owned process, preserve its failure/partial evidence,
and record the last terminal observation plus unattempted work. A passing XCTest counter alone
cannot authorize a passing lane or a resume token.

## Headless device diagnostics

The pullable diagnostics mirror indexes complete JSONL records by generation
ID. It resumes at a newline, checks the previous tail when the file grows and
starts over on replacement or truncation. Each export preserves the number
of matching records, including duplicates and failures. Repeating the export
adds no extra copies. Language rows bind the exact child launch, parent run
and cell, including the cohort seed suffix. If a later row makes ownership
ambiguous, the mirror moves any previous sample copy out of the qualifying
path. The original stays intact. Qualification reads the source independently so duplicates
and conflicting run identities still fail validation. Indexed byte ranges stay
in memory and have a fixed limit. Files exceeding the index limit are rescanned.

### Device gate (`scripts/ios_device.sh gate`)

```sh
scripts/ios_device.sh gate                            # project inputs → device preflight → headless generation → crashes → verdict
QVOICE_GATE_SKIP_GENERATION=1 scripts/ios_device.sh gate   # same gate without the generation step or history publication
```

The gate is the explicit physical-device deterministic/runtime diagnostic, not part of `scripts/dev.sh
check` or push CI. Its required steps are `project-inputs` (`check_project_inputs.sh`),
`device-preflight` (the `preflight` verb above), `generation` (a fresh `build` and `install` of the
exact local binary, then one headless take through the diagnostics runner using contract variant
`speed`; it needs the mode's shipped hybrid model installed on the phone) and `crash-delta` (`crashes`), followed by history publication of the
generation take; every step lands in a required-step ledger with the verdict under
`build/artifacts/ios/gates/<run>/`. Allow 24 GiB of host free space including the local reserve.
The gate requires a quiet host (`require_quiet_host ios-gate`) and follows the checkpoint policy above.

`bench`, `lang-bench`, `speech-assets`, `profile`, `memory`, and the deliberate crash diagnostic launch
`IOSDeviceDiagnosticsRunner` through purpose-specific `QVOICE_IOS_*` environment contracts. A
diagnostics launch forwards registered values after removing the script's macOS-only keys.
The host allowlist still accepts `MLX_MAX_OPS_PER_BUFFER`, `MLX_MAX_MB_PER_BUFFER` and
`MLX_ENABLE_TF32` for compatibility. They do not tune the 4.0 Metal engine. Build paths,
worker sessions and lane timeout variables are outside that allowlist. `bench`
builds the app with `build --optimized` (`-O`, the shipped topology); every build writes a receipt
naming the app executable and its digest, and publication binds `toolchain.optimization` to that
receipt instead of a literal. While a headless take runs, the host copies only the run's completion
sentinel from the device every ten seconds and pulls the full diagnostics tree once it appears; the
`memory` and `clone-conditioning` waits poll their result and failure markers the same way, and the
`gate` generation step does too (audit #45, #56). A lane that runs takes back to back (`lang-bench`,
voice reliability) first probes each take at its predicted end, four fifths of its shortest take so
far, then every 3 s (`QVOICE_IOS_POLL_INTERVAL_SECONDS`), so fewer copies overlap the generation and a
finished take is seen within seconds (audit #87; both values are provisional until a measured lane
tunes them). Given the exact PID from the launch response, each wait also checks that the process
is alive, so a jetsam or crash, which writes no marker, ends the wait at once (status 27) with a
one-time pull of the partial tree, and the lane fails naming the process exit instead of timing out
after 900 s. The `memory` and `clone-conditioning` lanes also snapshot CoreDevice's systemCrashLogs
before launch and, on such an exit, name what ended the process from the sanitized delta (jetsam,
watchdog, crash, or no report; audit #45); raw reports stay local.
Generation lanes write `device-diagnostics-done.json`; `speech-assets` writes its distinct
`speech-assets-done.json` completion barrier. The runner never drives or inspects the app UI. Clone
diagnostics require the exact prepared voice ID, and `--memory-profile` can apply a
smaller-device memory budget while retaining the connected phone's real GPU and thermals. These
operations exercise the headless engine.

Engine and language benchmarks keep their diagnostic pulls in the individual
run's `device-diagnostics/` directory. Crash pulls have individual directories
under `build/artifacts/diagnostics/ios/crashes/`. These lanes leave the default
manual pull directory intact for later inspection and memory field reports.

The named budget probes require an optimized internal diagnostics build,
enabled automatically by the benchmark, and `--no-publish`. They cannot run
alongside a physical floor probe or an explicit process-limit override.

```sh
scripts/ios_device.sh --lead-only bench --no-publish
scripts/ios_device.sh --lead-only bench --no-publish --memory-profile iphone15pro
scripts/ios_device.sh --lead-only bench --no-publish --memory-profile iphone14pro
```

The named limits are 5,000 and 3,600 MiB respectively. Compare the unforced
control first. The validator checks every engine receipt and the original and
effective headroom in each app and engine sample. A lower real limit always
wins. `readingsLimitedByClamp` counts actual reductions, so a configured limit
that never bound the run cannot be mistaken for a pressure event.

Local `bench` and `memory` results include `memory-observations.json`. It
selects complete, timestamped readings at the sampled footprint, resident,
Metal allocation and Metal ratio peaks, at minimum headroom and at named
boundaries. Each reading uses the latest observed boundary for context.
App and engine share one process. The readings overlap and must not be
added. `kernelPhysFootprintPeakMB` is a process lifetime high-water mark
as of that reading. It can include activity before this take or an unsampled
spike. The report cannot assign the time of that spike. The GPU's recommended
working set and maximum size of one buffer remain separate constraints.

`speech-assets` is an explicit, non-generation bootstrap for the language-output prerequisite. It
resolves `de_DE`, `es_419`, `ja_JP`, and `zh_CN` through
`DictationTranscriber.supportedLocale(equivalentTo:)`, creates one module per resolved locale,
checks each status, performs one combined AssetInventory download/install request, and then requires
every module to report installed. Its local sentinel also records a fresh
`SFSpeechRecognizer.supportsOnDeviceRecognition` read and Vocello's deterministic legacy locale
selection. Modern installation and legacy readiness are separate verdicts; the command publishes no
benchmark history and performs no generation.

`lang-bench` declares an immutable one-based run plan before generation and passes an explicit
UInt64 seed to every take (using the shipping reference sampling; the earlier user-facing variation
control was retired in RF-58). Its schema-v2 sentinel is published last and
binds the resolved language, prompt-assembly digest, exact output-WAV digest/metadata, generation
telemetry identity, and structured three-pass on-device Speech evidence. The collector retains only
those plan-selected rows and files. Corpus v2 requires at least 15 normalized words for alphabetic
scripts and 24 normalized characters for Chinese/Japanese, freezes the Custom speaker and shared
Design instruction in the plan, and sends the known language explicitly for Design. Custom pinned/Auto
pairs share the exact fixture and prove language-hint equivalence rather than independent audio
quality; three transcription passes prove recognizer reproducibility rather than statistical
independence. `--diagnostic-cohort` runs the fixed 15-take English-Design and
French pinned/Auto regression cohort without retries or history publication. Language acceptance is
fully autonomous; listening is optional annotation only. Its primary accuracy metric is WER for
word-delimited languages and CER for Chinese, Japanese and Korean, both at the versioned 0.15
threshold; the Python validator and publisher recompute the edit evidence from the corpus rather
than trusting the app's aggregate score. After collection the Mac scores every take with QC v2's
Qwen3-ASR and Whisper large-v3 (lane `ios-language-bench`); both must meet each take's outcome beside
the in-app gate (`spoken_content`), and of the QC v2 gate only a fail fails the lane.

## Model readiness

Before generation, XCUITest visibly requires Built-in Voice (Custom), Voice Design, and Voice
Cloning models to report ready (one hybrid model per mode since `RF-59`), Generate to be enabled,
and the required clone voice to exist. iOS has no command-line model
ensure/install path: repair missing models in the visible Settings → Voice models section, then restart the
UI lane. Device scripts retain headless engine diagnostics, but normal acceptance never substitutes
a headless inventory for the visible Settings state.

When a device wipe removes the benchmark clone voice,
`scripts/ios_device.sh enroll-clone-fixture --wav A_warm_elderly_woman.wav --transcript A_warm_elderly_woman.txt`
re-enrolls it through the headless diagnostics runner. (The visible Files-import flow returned
2026-08-15 and has its own opt-in `scripts/ui_test.sh ios enroll-clone-fixture` UI lane; the
headless command remains the no-UI, hash-pinned wipe-recovery route.)
The command stages the exact WAV plus the mandatory `.txt` transcript sidecar (any local paths; the
macOS app's saved-voice store under `~/Library/Application Support/QwenVoice/voices/`, or
`QwenVoice-Debug/` when `QWENVOICE_DEBUG=1`, is one source) into the app's Documents,
launches with `QVOICE_IOS_DEVICE_ENROLL_VOICE_NAME`, and validates the enrollment sentinel
(staged digests, voice ID, quality warnings). The runner deletes the staged inputs after a clean
enrollment. The command is opt-in and never runs in smoke, benchmark, CI, or release.

**Clone consent precondition (PA-17, RF-73).** The app refuses clone generation and saved-voice
enrollment below the views until the phone's voice-cloning consent is on (`Settings → Privacy &
Permissions`). Interactive UI actions surface the one-time inline `IOSVoiceCloningConsentSheet` on
first use (`RF-73`), whereas headless lanes cannot record consent: `enroll-clone-fixture`, clone
diagnostics/bench cells, `memory` and `clone-conditioning` fail with `clone-consent-not-recorded`,
and `scripts/ios_device.sh` prints the fix. Turn the toggle on once on the phone, or run a UI lane
that calls `ensureCloneConsentEnabled()` (for example `scripts/ui_test.sh ios enroll-clone-fixture`).

## Voice identity and language reliability diagnostic

Clone identity, enrollment-transcription, and French Voice Design reliability use a separate
source-bound diagnostic that extends the same headless runner. It is read-only with respect to the
saved-voice catalog: the untracked private map resolves the two stable aliases to exact existing
saved-voice IDs, while the tracked plan and retained reports contain aliases only.

When a previous VLR summary already binds both aliases to their reference-audio digests, recover
the map without enumerating or copying unrelated saved voices. The export matches those exact
digests inside the diagnostics-only app, copies only the two matching WAV/transcript pairs into an
untracked host directory, validates the copied bytes, writes `private-map.json`, and removes the
temporary device-side export after collection:

```sh
scripts/ios_device.sh voice-reliability-export \
  --plan /private/tmp/vlr-device-plan.json \
  --evidence build/artifacts/ios/voice-reliability/<prior-run>/voice-reliability-summary.json \
  --output /private/tmp/vlr-private-export
```

This route never exports by voice name or copies the whole App Group. A missing or ambiguous digest
fails closed and leaves the bounded diagnostic export available for forensic recovery.

```sh
python3 scripts/voice_identity_language_reliability.py device-plan \
  --run-id <new-run-id> \
  --profile closure \
  --output /private/tmp/vlr-device-plan.json
python3 scripts/voice_identity_language_reliability.py validate-device-plan \
  --plan /private/tmp/vlr-device-plan.json \
  --private-map /private/tmp/vlr-private-map.json
scripts/ios_device.sh voice-reliability \
  --plan /private/tmp/vlr-device-plan.json \
  --private-map /private/tmp/vlr-private-map.json
# Resume the exact same plan after interruption without repeating any launched row:
scripts/ios_device.sh voice-reliability \
  --plan /private/tmp/vlr-device-plan.json \
  --private-map /private/tmp/vlr-private-map.json \
  --resume
```

The private map is schema 1, binds the plan digest, and contains exactly
`user-reference-a` and `user-reference-b` mapped to their existing saved IDs. Never place voice
names, IDs, transcripts, or paths in a tracked file or task log. The command first runs the genuine
on-device enrollment transcriber against each stored reference without writing its result back; it
retains only typed authorization, locale-attempt, availability, on-device-support, confidence, and
digest evidence. The production `closure` profile executes exactly 14 no-retry current-fp32 rows:
eight Clone target-language ownership cells and six French Design Auto/explicit ×
short/medium/long current-Neutral controls. The 26-row `focused` profile retains the no-delivery and
Calm experimental arms for diagnosis; it is not the production closure gate. Every terminal
sentinel must expose a schema-2 actor-owned receipt, exact tokenizer,
target-text and instruction identities, mandatory QC, and locale-locked output verification. A
failed schema-3 row additionally retains the actor receipt, complete QC, run-scoped rejected-audio
and codec-trace identities, and incremental/full decoder replay. The host report assigns one root
failure and records missing evidence separately.

These device plans are not the 734-row Mac/CLI tokenizer/reference matrix and cannot prove an
fp16/fp32 cause. Run the production `closure` profile only after Mac/CLI localization, twice with
distinct run IDs for VLR-07.
It installs no models, edits no transcript or reference metadata, creates no History row, and never
retries or substitutes a failed seed. Missing Speech assets, missing model readiness, absent private
references, source drift, or an unverifiable output are explicit failures rather than skipped proof.

For causal localization before closure, generate the bounded eight-seed profile with
`--profile characterization`. It contains 122 current-fp32 rows: 38 Clone cells across both private
aliases, English/French scripts, Auto core seeds, explicit parity, and Expressive sentinels; plus 84
French Design cells across short/medium/long, Neutral/no-delivery/Calm, Auto core seeds, explicit
parity, and Expressive sentinels. It remains below the 128-take runner bound. The append-only launch
ledger prevents `--resume` from retrying either a terminal failure or a prior launch that exited
without a sentinel. A new run ID is required to repeat evidence.

**Mac/CLI localization matrix.** The same diagnostic runs first through the CLI. Its tracked
contract (`config/voice-identity-language-reliability.json`) freezes eight seeds, the current and
archived tokenizer identities, language-matched scripts, transcript arms, variation sentinels and
Design delivery-isolation arms. The operator supplies the two real references and clean
French/English controls only through an untracked input specification. The bundle builder copies
audio and transcript bytes below `private/`, exposes only aliases, digests and counts in the public
manifest, and refuses a reused output directory:

```sh
python3 scripts/voice_identity_language_reliability.py prepare-bundle \
  --input-spec /private/tmp/vlr-input.json \
  --output build/artifacts/diagnostics/vlr/<run-id>
python3 scripts/voice_identity_language_reliability.py plan \
  --bundle-root build/artifacts/diagnostics/vlr/<run-id> \
  --output build/artifacts/diagnostics/vlr/<run-id>/plan.json
python3 scripts/voice_identity_language_reliability.py execute \
  --bundle-root build/artifacts/diagnostics/vlr/<run-id> \
  --plan build/artifacts/diagnostics/vlr/<run-id>/plan.json \
  --run-dir build/artifacts/diagnostics/vlr/<run-id>/takes
python3 scripts/voice_identity_language_reliability.py analyze \
  --bundle-root build/artifacts/diagnostics/vlr/<run-id> \
  --plan build/artifacts/diagnostics/vlr/<run-id>/plan.json \
  --run-dir build/artifacts/diagnostics/vlr/<run-id>/takes \
  --output build/artifacts/diagnostics/vlr/<run-id>/analysis.json
```

The plan holds 734 immutable rows. A row whose tokenizer runtime is unavailable is recorded as an
explicit prerequisite block (`<tokenizer>-runtime-unavailable`), never run on a substitute runtime,
and no row retries. The analyzer records mandatory audio QC and, through QC v2 (lane
`voice-reliability`), each Clone take's register shift on frames where FCPE and SwiftF0 agree, plus
ReDimNet2+ similarity with `--speaker-similarity`. It cannot establish semantic emotion or French
correctness from acoustics alone; French correctness rests on locale-locked ASR, and the pitch and
speaker metrics are advisory.

**Receipts and coverage.** The schema-2 generation receipt is assembled from the exact native actor
request: stored UI language, target-text detection, reference-transcript language, final
model-facing language, think/no-think mode, transcript-backed versus audio-only conditioning, target
and reference digests, full instruction identity, tokenizer and model identity, seed, variation,
retry and warm state. Clone Auto resolves the output language from the target text; the reference
language is saved conditioning metadata only, and an operator-entered reference transcript is never
replaced by delayed recognition. Locale-locked consensus is necessary but not sufficient: live
output verification binds every Speech pass to the immutable WAV duration and requires bounded
coverage of both audio edges. Identical transcripts that cover only one utterance are reported as
`speech_recognition_incomplete_temporal_coverage`, stay harness-inconclusive and produce no WER/CER
score; QC v2's full-file ASR families on the Mac may diagnose the omitted region but cannot promote the take.

## Deterministic evidence retained

The benchmark result is joined with exact device/app identity, current-run engine and app telemetry,
History/database correlation, readable WAV validation, audio QC, crash deltas, thermal state,
matrix ordering, and take counts. The app mints the generation UUID across Custom, Design, and Clone
and writes its frontend row durably before only the matching run rows/verbose sidecars are mirrored.
The fixed 150-character case remains explicitly `long`; no prompt-length inference is used.
Smoke asserts visible active-cancellation recovery, absence of a cancelled History row, subsequent
completion and History persistence, plus the runner's device/crash checks. It does not claim the
benchmark's per-take telemetry matrix or synthesize an operating-system pressure event. Headless `bench`, `lang-bench`, `profile`,
`crashes`, logs, and console operations remain supported physical-device diagnostics.

A published `ui-generation` or `engine-generation` record is schema v3 (every take carries the
quality-registry identity); `ui-perf` records are schema v2. Since 2026-09-12 every new
record declares `run.rtfDefinition: "wall/audio"` (`rtf` is synthesis wall time divided by audio
duration, lower is faster; the older inverted figure is `decodeSpeedupX`) and binds
`toolchain.optimization` to the build receipt rather than a literal; `scripts/benchmark_history.py
validate` rejects a newer record without the definition, and pre-cutover records never share a
comparison key with a new one.

### Instruments profiles

Profile commands launch or attach to the exact target PID, record CPU Profiler and `os_signpost`
rows in one trace, require a successful tracer exit, and verify the trace using exported
table-of-contents data plus non-empty performance-row and correlated-signpost exports. Traces remain local; a successful profile
publishes only its digest, capture settings, CPU/data-row summary, and sanitized artifact reference as
an `instrument-profile` record. CoreDevice and Instruments use different runtime identifiers for the
same phone; the profile lane resolves the Instruments UDID from CoreDevice JSON and fails before
installing or launching the app unless `xcrun xctrace list devices` reports that phone in its online
`Devices` section. Tracer startup is bounded by xctrace's own `Starting recording` output rather than
the unreliable physical-device Darwin-notification callback. Any target suspended by a later failure
is terminated automatically.

For allocation/VM, Metal GPU, or signpost-witness evidence (wired USB required — Wi-Fi CoreDevice
drops `xctrace` immediately on iOS 27.2.1), use the Instruments profile kinds:

```sh
scripts/ios_device.sh profile --kind memory custom:speed:
scripts/ios_device.sh profile --kind metal custom:speed:
scripts/ios_device.sh profile --kind witness custom:speed:
scripts/ios_device.sh --lead-only profile --no-publish --kind witness custom:speed:
```

For a local-only profile add `--no-publish`. It still requires wired USB, the
same disk preflights, exact target, trace, telemetry and record validation.
All profile kinds retain the trace and compact summary in this mode. Failure
retention is unchanged. The validated `benchmark-local-record.json` stays
beside the evidence and cannot be promoted using the history repair command.

`--kind memory` keeps CPU Profiler and correlated `os_signpost` data while adding Allocations and
VM Tracker in the same exact-PID trace through Apple's Allocations template, whose VM Tracker takes
no automatic snapshots; publication checks that setting in the captured trace, as on the Mac (audit
#51). `--kind metal` records `Metal System Trace` + `os_signpost` (keeping raw traces by default
like `memory`, inspectable via `axiom_xcprof_analyze`); `--kind witness` captures a signpost-only
timing witness. Every iPhone profile stops recording once its take's sentinel appears rather than at
the time limit (audit #52). The lane forces verbose run-scoped samples. New publishable device runs
require telemetry schema v8 and evidence manifest v2: exact start/periodic/boundary/stop sidecars,
summary agreement, zero capture failures, and no gap between samples above the policy's
unobserved-gap bound (twice the sampler cadence, calibrated on iPhone 17 Pro to `500 ms` with
`retainedMemoryV2.calibration.ios` `growthLimitMB = 16.0` in `config/memory-qualification-policy.json`
on 2026-11-21; malloc-stack instrumentation under `--kind memory` can exceed the uninstrumented 500 ms
gap during cold load, in which case the raw trace is still retained locally while publication rejects
the uncalibrated gap). Critical
pressure, an app memory warning/exit, `hardTrim`, or `fullUnload` fails publication; guarded pressure
or `softTrim` is explicit warning evidence. The exception is the routine post-generation cache clear the
iPhone tier runs after every take (source `post-generation`, reason `post_generation_cache_clear`):
since 2026-09-25 it is counted as `policyCacheClearCount` with no pressure level and no warning.
The record retains footprint/resident start, end, delta, and peak; compressed/GPU peaks; minimum
headroom and peak process-budget utilization; sampler coverage; and pressure/trim/warning/exit
counters. iPhone admission is also strict, on the measured process budget
(`config/ios-memory-budget-policy.json`, audit #68): a peak budget utilization (footprint over
footprint plus what remains before the process limit, from the same `task_vm_info` call as
`limit_bytes_remaining` when the sample carries it, and the exact kernel peak when it rose inside the
take) ≥0.92 or minimum headroom <384 MiB fails; utilization ≥0.80 or headroom <768 MiB warns. The
footprint bands (4,500 and 5,200 MiB at a 6,144 MiB budget, scaled to the budget the process
measures since RF-47) and the Metal working-set ratio stay the app's own admission bands only: every iPhone reports an 8 GiB Metal working set against its 6 GiB limit, and
the 5 GB floor device's limit sits below 5,200 MiB. A take also publishes
`processLimitRemainingDriftMB`, the largest same-sample gap between `limit_bytes_remaining` and
`os_proc_available_memory`, which the first device run checks. The local memory lane requires
24 GiB free before device launch. After validation and
history publication the memory profile keeps its raw trace by default (retention policy
`keptByDefault`), because xctrace cannot export its allocation and VM tables and the trace is its only
memory evidence; its digest/settings/extracted summary and retention status remain in compact
evidence. A published CPU profile discards its raw trace unless `--keep-trace` opts into retention.
Raw traces and sample rows remain untracked.

Host-side working-space floors for device builds, diagnostics, UI lanes, and the control audit are
owned by `config/build-output-policy.json` (see [`privacy-storage.md`](privacy-storage.md#repository-build-output)
for the manifest table and cleanup commands). These checks run before adding another cache/result
tree and do not contact, pair, or alter the phone; the exact-PID profile lane retains its separate
tracer-stage 5/15 GiB CPU/memory checks alongside the device-build floor.

### Retained-memory qualification

Retained-memory qualification is separate from Instruments:

```sh
scripts/ios_device.sh --lead-only memory --voice-id <exact-prepared-saved-voice-id> --label retained-check
scripts/ios_device.sh --lead-only memory --no-publish --voice-id <exact-prepared-saved-voice-id> --label retained-probe
```

This lane works over Wi-Fi. The local `--no-publish` form runs the same checks
and retains the validated result outside history.

One persistent app/engine process executes three medium takes (contract variant `speed`, one hybrid
model per mode since `RF-59`) for Custom, then Design, then Clone (nine total). The terminal
sentinel is written only after all output/QC/telemetry proofs pass. Policy `retained-memory-v1`
compares first-to-last retained-take footprint growth within each mode and allows at most 5% of
physical RAM; cross-mode residency is diagnostic because different models are intentionally loaded.
`retained-memory-v2` (growth in end-of-take active allocator bytes) is calibrated for iOS in
`config/memory-qualification-policy.json` at `growthLimitMB = 16.0` across Custom, Design, and Clone
(2026-11-21, `ios-memory-qualification-20261121-182637-c2b75046`) and gates alongside
`retained-memory-v1`. A PASS creates `memory-qualification`, while any generation, memory,
retention, output, or crash failure leaves tracked history unchanged.

### Clone-conditioning semantic acceptance

```sh
scripts/ios_device.sh clone-conditioning --label focused-clone-proof
```

This compile-gated physical-device lane runs exactly two Clone generations (contract variant
`speed`) in one app/engine process. It verifies the canonical saved Voice Design reference and transcript digests, then uses an
exact purpose-owned copy without a `.txt` sidecar or prepared voice ID for the x-vector-only take.
Both takes must pass typed conditioning flags, distinct prompt identities, strict output/ASR,
telemetry-v8 memory coverage, app/engine correlation, crash delta, and interruption checks. The
runner removes the audio-only scratch copy before PASS. It writes only local untracked validation
evidence and never creates or repairs benchmark history; XCUITest remains the visible UI proof.

MetricKit supplies a complementary delayed field view, not per-take benchmark attribution. After a
normal explicit pull, summarize only the already-local privacy-reduced aggregate with:

```sh
scripts/ios_device.sh memory-field-report build/artifacts/diagnostics/ios
```

The command never resolves, wakes, pulls from, or otherwise contacts an iPhone. MetricKit delivery
may take a day or longer; no payload reports `notYetDelivered` with success status and cannot qualify
or retroactively fail a benchmark run.

The validator atomically writes an untracked `benchmark-evidence.json` with the exact ordered
generation IDs/cells and verdicts. A PASS publishes one privacy-safe record under
`benchmarks/runs/ui-generation/` and regenerates `benchmarks/HISTORY.md`. Raw pulled JSONL, WAVs,
screenshots, traces, and `.xcresult` stay untracked; publication never stages, commits, or pushes.

Physical-iPhone acceptance of telemetry v8/evidence v2 was first completed in July 2026 (the
exact-PID [memory profile](../../benchmarks/runs/instrument-profile/ios-memory-profile-20260714-112759-9a573224.json)
remains the latest published `memory` profile record; Wave 5 wired-USB profiling on 2026-11-22
published the hybrid
[Metal](../../benchmarks/runs/instrument-profile/ios-metal-profile-20261122-004303-62fc2244.json),
[CPU](../../benchmarks/runs/instrument-profile/ios-cpu-profile-20261122-010506-af2fc0e1.json), and
[witness](../../benchmarks/runs/instrument-profile/ios-witness-profile-20261122-010852-a0085eed.json)
records alongside retained local `--kind memory` traces). RF-17 reruns the 29-take UI matrix and the
retained-memory qualification at a candidate's tag, so no candidate record is pinned here:
[`benchmarks/HISTORY.md`](../../benchmarks/HISTORY.md) lists the newest of each under its
`ui-generation / ios` and `memory-qualification / ios` headings.
Each record proves only its exact source, toolchain, model, and hardware identities; repository
contract tests and Simulator results never substitute for fresh physical-device evidence after a
relevant change.

## Cloud device farm (iPhone 15 Pro class)

No iPhone 15 Pro, the hardware floor, is paired with this Mac. By the maintainer's 2026-11-22
decision (**`RF-65` Option A**), measuring the shipped 3.2 hybrid build on a real iPhone 15 Pro uses
**AWS Device Farm** on-demand XCUITest, keeping BrowserStack App Automate (`scripts/farm_smoke.sh`)
as fallback. Historical 3.0 exploratory runs used BrowserStack App Automate's real iPhone 15 Pro
(iOS 27) and 15 Pro Max (iOS 26) to run the self-contained farm tests in
`Tests/VocelloiOSUITests/VocelloiOSFarmSmokeUITests.swift`, which no lane selects:

```sh
scripts/farm_smoke.sh package                       # Release internal-diagnostics app and runner
scripts/farm_smoke.sh upload [--journey smoke|soak] [--device "iPhone 15 Pro-27"]
scripts/farm_smoke.sh results                       # status, per-test results, marker lines
```

- **Exploratory only.** The farm re-signs the app without `increased-memory-limit` or the App Group,
  so the app keeps its stores in the diagnostics support root (`QVOICE_APP_SUPPORT_DIR=farm-smoke`),
  Voice Cloning is off and nothing qualifies as floor-device, benchmark-history or promotion
  evidence. Distribution builds still require the App Group (RF-38, `c878917a`).
- **Maintainer-run.** `upload` and `results` read the maintainer's BrowserStack account from a
  hidden prompt or the environment of their own terminal and send it only to BrowserStack's API
  hosts; `upload` asks before it spends minutes. Raw logs stay untracked under
  `build/artifacts/ios/farm-smoke/`.
- **`smoke`** (RF-38) installs the Built-in Voice model, makes a cold and a warm take and finds both
  in History, then measures the first take's memory peak. **`soak`** (RF-40) makes a cold take and
  then 40 warm takes inside one XCTest measurement that times the app's own `Native Prepare
  Generation` and `Native Generation Stream` signposts per take; RTF is their sum over the take's
  audio length from History.
- **Known trap (BKL-54).** If a selected test fails and the runner restarts, the farm drops the
  test filter and runs the whole UI bundle, at the cost of many minutes.

Results of 2026-11-01 and 2026-11-02, build 29's product plus the App Group fix (raw logs
untracked; summaries on RF-38, RF-40 and BKL-53):

| Run | Phone | Result |
|---|---|---|
| Smoke, farm build `d56f3431` | 15 Pro, iOS 27.0 | PASS; model 72 s; takes 15.8 s audio in 40.2 s cold, 13.8 s in 23.2 s warm (harness wall); first-take peak 2.64 GB |
| Smoke, farm build `d56f3431` | 15 Pro Max, iOS 26.6.1 | PASS; model 79 s; 14.9 s in 30.9 s cold, 13.4 s in 17.9 s warm; peak 2.62 GB |
| Soak, farm build `153a8045` | 15 Pro, iOS 27.0 | PASS; engine RTF 1.63 on the first warm take, median 2.80 over takes 6-20 and 3.19 over 21-40; thermal state serious from the second take; peak 2.52 GB on every take |
| Shipped-policy blocks and a repeated soak, farm build `595b4673` | 15 Pro, iOS 27.0 | PASS; engine RTF 1.49 on a first take after rest, then a steady 2.2 (2.18-2.30) over 40 takes at nominal or fair heat; peak 2.5 GB |

The paired iPhone 17 Pro measures RTF 0.47-0.48 in RF-17's engine records. On the iPhone 15 Pro
the engine of that time was slower than real time, so the live preview paused once to rebuffer. The
maintainer accepted that tradeoff on 2026-11-02 (BKL-53 declined) and asked on 2026-12-31 for a preview that
[adapts to every device](../ARCHITECTURE.md#9-cross-platform-sharing). It has not run on an iPhone yet.

## Generated-output ownership

Physical-device development and UI lanes reuse only `build/cache/xcode/ios-device/`; Xcode package
checkouts are shared under `build/cache/xcode/source-packages/`. Pulled diagnostics, UI results,
profiles, gates, and current UUID-matched symbols live under `build/artifacts/`, never inside the
incremental cache. Archive/export products live only under `build/dist/ios/`. Local release
DerivedData is isolated under `build/scratch/derived-data/release-ios/`; the release workflow's
`archive-ios` job uses its own `build/scratch/derived-data/ci/ios-archive/` leaf, while push CI's
`ios-compile` lane reuses `build/cache/xcode/ios-device/`. See the authoritative owner/lifetime table in
[`privacy-storage.md`](privacy-storage.md).

## Release boundary

The archive and upload workflow checks signing, entitlements, the catalog and the exported
artifact. Its success does not establish physical-device quality. Before App Review and
public release, validate the [promotion manifest](quality-promotion.md) for the candidate
tag with the required physical-iPhone evidence. Follow the [iOS submission runbook](ios-appstore-submission.md)
for authorization and build checks. The 4.0 plan has no further TestFlight beta builds.

See also [`testing-runbook.md`](testing-runbook.md) and
[`telemetry-and-benchmarking.md`](telemetry-and-benchmarking.md).
