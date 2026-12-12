---
status: active
owner: release-qa
reviewed: 2026-12-12
summary: Source-bound promotion for the public Mac and CLI release and iOS App Review, with separate candidate production and exact-tag evidence.
sourceOfTruth:
  - config/quality-promotion-contract.json
  - scripts/quality_promotion.py
  - .github/workflows/promote-release.yml
---
# Source-bound quality promotion

`release.yml` creates candidate artifacts and deterministic `release-evidence.json`.
For macOS it can create a verified draft. Only `promote-release.yml` makes the GitHub
Release public, after validating `quality-promotion.json` for the exact tag. An authorized
iOS candidate upload can precede promotion evidence. App Review and public App Store
release require the validated iOS manifest.

The [active focus](release-first-execution-2026-09.md#current-focus) is `R400-09`. The
4.0.0 build 37 candidate is unpublished. Local qualification, old 3.x manifests and the
historical waivers for Mac 3.0.0 or iPhone beta builds 26 and 27 do not qualify it.
There are no further TestFlight beta builds. Every push, tag, dispatch, upload and
publication needs explicit authority. Read [the submission checklist](ios-appstore-submission.md)
for the consequences of an iOS tag.

Before either platform can promote, release-source authority also requires the exact candidate
commit to be contained in `origin/main`, an annotated GitHub-verified tag, and a successful latest
`CI required` check run of a push to main on that exact SHA (the pull-request aggregate of the same
name never counts) plus the release workflow's own Security job. Quality evidence cannot repair
an untrusted or unverified release source.

## What the manifest binds

`scripts/quality_promotion.py` binds one privacy-safe artifact to:

- the tag commit, clean release source identity, exact `release-evidence.json` bytes, version, and build;
- the contract's own path routing (`promotionRouting`) and the exact paths changed since the previous release commit;
- the capability/change matrix for the shipped generation models (recorded under `speed-generation`;
  `quality-generation` has `platformApplicability: false` on both platforms since `RF-59`), Studio
  modes, multilingual output, delivery evaluation, and model lifecycle, including dimensions the
  current evidence does not support;
- the required platform lanes, record or receipt digests, and explicitly accepted warnings;
- benchmark hardware profile, OS, toolchain, executable hashes, and Mach-O UUIDs already validated
  by `scripts/benchmark_history.py`.

Benchmark records must be clean, fingerprint-stable, no more than seven days old, and produced by
the exact tag commit and by the toolchain that built the release. `create` and `validate` read the
Xcode version from the `release-metadata.txt` the release evidence binds by digest: the file must sit
beside `release-evidence.json`, match the recorded digest and name `xcode_version`
(`scripts/release.sh` writes it). A record whose `toolchain.xcodeVersion` differs is refused, with
both values named; an `xcode_build` or `swift_version` row in the metadata is compared with the
record's `xcodeBuild` or `swiftVersion` as well. Release evidence that binds no metadata file (the
iPhone's) states no toolchain, so `--release-toolchain <json>` supplies it: an object with
`xcodeVersion` and optionally `xcodeBuild` and `swiftVersion`. Every record must then match it, and
where the metadata states the same field the two must agree. Capture the promotion records with the
Xcode the release was built with (`config/toolchain.json`), not a newer local one.

**When that Xcode cannot run where the records are measured,** the maintainer may accept the
difference by name, never silently: `create --accept-toolchain-difference "REASON"` takes one line of
at most 400 characters and writes `toolchainDifference` into the manifest, with what built the
release, what each differing record was built with, and the reason. `validate` takes no such option:
it accepts exactly the differences the manifest names, for exactly that release, and refuses a
manifest whose list is missing, longer, shorter or about another release. `create` refuses the
option when no record differs, so an acceptance cannot linger once the toolchains agree. The
`v3.1.0` Mac and CLI release is the historical case it was added for (maintainer decision of
2026-11-15): that release was built with Xcode 26.6, which Apple supported on macOS 26.x, while
the benchmark Mac ran macOS 27 with Xcode 27.2. Since `DW-04` (2026-11-20), `config/toolchain.json`
pins `Xcode 27.2` / `Swift 6.4.2`, so local and CI toolchains match on new promotions and the
override is only needed if a future toolchain split arises. An accepted difference does not make
the evidence equivalent: the records prove the same source under another compiler and SDK, and the
promotion record says so.

Generation records are schema v3 and `ui-perf` records schema v2; every record published since 2026-09-12 declares
`run.rtfDefinition: "wall/audio"` (`rtf` is synthesis wall time divided by audio duration, lower is
faster; `scripts/benchmark_history.py validate` rejects a newer record without the field), and the
v1/v2 records already in `benchmarks/runs/` are read-only history that never share a comparison key
with a fresh record, so a promotion record is always captured anew on the tag checkout rather than
compared with or reused from a pre-cutover run. The manifest never contains a UDID, serial number,
personal device name, username, hostname, or absolute path. “Device identity” means the checked-in
canonical hardware profile only.

Which lanes a candidate must prove is decided by the contract itself, not by a separate router:
`promotionRouting.classes` in `config/quality-promotion-contract.json` pairs include/exclude path
globs with the evidence ids and capabilities they add (`model-catalog-and-delivery`,
`memory-runtime`, `platform-ui`, `audio-quality-and-evaluation`, `engine-runtime` and
`benchmark-and-promotion-authority`), `platformMinimumEvidence` names the lane every platform always
needs (the `ui-benchmark` matrix), and `validate-contract` fails a v3 contract whose routing names an
undefined evidence id or capability. `python3 scripts/quality_promotion.py classify --base <tag>
[--platform macos|ios]` runs the same classification over the paths changed since the previous
release commit (committed `<base>..HEAD` only: the base must be a distinct ancestor and uncommitted
edits are invisible, so commit first), and `create` embeds that result in the manifest, so the lanes it demands can be
audited from the contract and the diff alone. For macOS, `create` and `validate` accept only the
previous public release as the base: the tag `stableMacRelease` names in the candidate's own
`config/public-product-facts.json`. The facts flip to the new release before its tag, so they
usually name the candidate itself; the base is then the last release the file named before that,
read from the file's own history. A nearer base would shrink the evidence a candidate must prove.
For iOS the script checks ancestry but does not derive the previous tag from public facts.
Use the commit of the previous public iOS build (`v3.2.1-ios.3` for the 4.0 candidate)
and verify it against the [release record](ios-appstore-submission.md).
Every tracked product file routes to a class or is listed in `promotionRouting.unrouted` with the
reason it needs no promotion lane; `validate-contract` fails on a file that is neither.

Every platform requires its canonical 29-take `ui-generation` matrix (recorded under the
contract's `speed` variant identifier since `RF-59` retired the separate Quality package on both
platforms and replaced the two-tier lineup with one hybrid model per mode). Capability-sensitive
changes add the smallest platform-specific set declared by the contract: `quality-generation` has
`platformApplicability` `false` on both macOS and iOS (the production model contract exposes no
Quality package on either platform); multilingual changes require every
declared language cell with its required variant. On macOS, delivery evidence needs at least
one selected delivery cell in the required variant. Every completed repetition of every matching
delivery cell must carry its own finite numeric `deliveryPairedProsodyEffect`, including zero.
The standard sweep schedules one take per selected cell. A neutral take cannot supply a missing
measurement. Refusals remain recorded product outcomes and cannot supply coverage. The iPhone
delivery lane is declared inapplicable below. Model-catalog changes require the managed
lifecycle receipt. Memory paths add
`memory-qualification`, and UI paths add `ui-perf`. `python3 scripts/quality_promotion.py
classify --base <previous-tag>` shows the conditional evidence before capture; a path that matches
no routing class adds nothing beyond the platform minimum.

The manifest records `capabilityCoverage` and `unsupportedDimensions`. Unsupported combinations
such as retired Quality-tier cohorts and independently held-out delivery calibration are
never silently implied by a successful `ui-generation` record. The research and device-evidence roadmap
items remain the authority for removing those labels.

Contract schema v3 digest-binds platform applicability to
`Sources/Resources/qwenvoice_contract.json`, validating every model's platform and iOS download
eligibility. Because `RF-59` retired the separate Quality package on both macOS and iOS,
`quality-generation` has `platformApplicability: false` on both platforms and is reported explicitly
as `unsupported` in coverage, not passed or silently omitted.
A capability the catalog does not decide can be declared not applicable on one platform through
its `notApplicable` entry, which carries the recorded decision: that platform lists no evidence and
the manifest reports the capability `unsupported` there (`declared-not-applicable`, with the
decision text). iPhone delivery evaluation is declared so (maintainer, 2026-10-30, RF-17): no
iPhone lane produces delivery cells. All other mode, language, lifecycle, memory and UI
requirements still apply when selected by impact. Eligibility drift,
partial-mode support, absent applicability or unsupported waivers fail closed and require review.
Manifest schema v2 is unchanged. Historical contract-v2 manifests retain their original nonempty
lane requirements and exact contract digest; they are not reinterpreted as current-source evidence.

## Capture after the candidate is frozen

1. Commit the intended candidate on local `main`. For an authorized release, follow
   [the repository push and tag rules](../../AGENTS.md). After the authorized push and
   green required CI, use the appropriate repository tag script only on explicit request.
   Retain the exact candidate's `release-evidence.json` from `release.yml`.
2. Verify the clean checkout matches the release tag's commit and use the lanes selected
   by `classify`. Keep exact-tag evidence separate from the source commit. Publish or attach
   records only within the authorized scope. Check worker ownership and host availability
   and run measured lanes as the sole lead. A diagnostic rerun cannot replace a failed
   take or change a seed.
   For the Mac, use these entry points with `QVOICE_LEAD_ONLY=1` after the worker
   checks. Schedule both UI runs with the maintainer and run the UI benchmark first.
   Capture any required download receipt before creating tracked benchmark outputs.
   Large downloads and model installs need explicit authorization.

   | Evidence | Lane |
   |---|---|
   | `macos-ui-benchmark` | `scripts/ui_test.sh macos benchmark` |
   | `macos-ui-performance` | `scripts/ui_test.sh macos perf` |
   | `macos-engine-benchmark` | `QWENVOICE_GATE_BENCH=1 scripts/macos_test.sh gate` (its record is a focused `engine-generation` record) |
   | `macos-language-benchmark` | `scripts/macos_test.sh lang-bench` (the full matrix: all ten languages) |
   | `macos-delivery-benchmark` | `QWENVOICE_DEBUG=1 ./build/vocello bench --modes custom --variants speed --lengths medium --warm 1 --delivery happy.strong,calm.normal,whisper.normal --seed 19790615 --label promo-delivery`, after the gate lane built the CLI |
   | `macos-retained-memory` | `scripts/macos_test.sh memory` |
   | `macos-model-download-lifecycle` | the managed capture in step 4. Confirm the isolated acceptance directory has no installed model. Preserve prior evidence before resetting any disposable state. |

   Run the delivery bench with the repository's Python first on the `PATH`
   (`PATH="$(dirname "$(python3 scripts/select_python.py)"):$PATH"`): the bench starts its
   prosody analysis with `python3`, and a `python3` without NumPy fails the run after its takes.
   Before the CLI-hosted lanes, check that the shell exports no runtime knob
   (`env | grep -E '^(QWENVOICE|QVOICE)_'` should show at most `QVOICE_LEAD_ONLY`, declared only
   after confirming zero active workers): they
   inherit the shell's environment, and publication does not read a take's active overrides
   (BKL-22).
3. For Mac, download the draft release evidence and its bound metadata into the same folder.
   For iOS, use the matching release workflow artifact and supply its release toolchain.

   ```sh
   gh release download vX.Y.Z --pattern release-evidence.json --pattern release-metadata.txt \
     --dir build/artifacts/quality-promotion/release
   ```

4. For a changed delivery surface, capture the command-bound receipt before a benchmark publisher
   creates uncommitted registry files; managed capture deliberately requires a clean tag checkout:

   ```sh
   python3 scripts/quality_promotion.py capture \
     --platform macos --tag vX.Y.Z \
     --evidence-id macos-model-download-lifecycle \
     --output build/artifacts/quality-promotion/macos-model-download.json -- \
     ./scripts/build.sh cli models install pro_custom_speed \
       --data-dir build/scratch/transient/model-download-acceptance --verbose

   python3 scripts/quality_promotion.py capture \
     --platform ios --tag vX.Y.Z-ios.N \
     --evidence-id ios-model-download-lifecycle \
     --output build/artifacts/quality-promotion/ios-model-download.json -- \
     scripts/ui_test.sh ios model-download
   ```

The capture subprocess hashes but does not retain its output in the receipt, verifies the command
against the contract, and rejects a dirty or source-changing checkout.

## Assemble and validate

Use one `--record id=path` or `--receipt id=path` for every required lane. The command rejects
missing and extra lanes. The following shape is illustrative; use the classifier output for the
actual candidate:

```sh
python3 scripts/quality_promotion.py create \
  --platform macos --tag vX.Y.Z --base vW.Y.Z \
  --release-evidence build/artifacts/quality-promotion/release/release-evidence.json \
  --record macos-ui-benchmark=build/artifacts/quality-promotion/macos-ui-generation.json \
  --record macos-engine-benchmark=build/artifacts/quality-promotion/macos-engine-generation.json \
  --record macos-retained-memory=build/artifacts/quality-promotion/macos-memory-qualification.json \
  --record macos-ui-performance=build/artifacts/quality-promotion/macos-ui-perf.json \
  --accept-warning memory.pressure.soft_trim \
  --output build/artifacts/quality-promotion/quality-promotion.json

python3 scripts/quality_promotion.py validate \
  --platform macos --tag vX.Y.Z \
  --release-evidence build/artifacts/quality-promotion/release/release-evidence.json \
  --manifest build/artifacts/quality-promotion/quality-promotion.json
```

Warning acceptance is explicit and restricted by the checked-in allowlist. Omit
`--accept-warning` when every required record passed without warnings. The contract lists a
warning by its exact name (`allowedWarnings`) or, for a warning whose name carries measured
values, by the prefix of its family with the reason it is advisory (`allowedWarningFamilies`:
`cadence:excess` covers the audio check's `cadence:excess2(2/0)`, more pauses than the script's
punctuation predicts in a take that passed; `uiperf.cadence:` covers interactive iOS UI performance
scenarios where ProMotion re-pacing reports main-thread cadence below `55-65 Hz` while
`ios-idle-baseline` remains enforced fail-closed at `55-65 Hz`, maintainer decision 2026-11-28). A
family is accepted by its prefix (`--accept-warning cadence:excess`, `--accept-warning
uiperf.cadence:`), and a refusal names the flags to add. A record with any other warning is refused
whatever is accepted: a new family is a recorded maintainer decision in the contract, never an
operator's choice at assembly. When a maintainer records a strictly additive `allowedWarningFamilies`
entry after a tag was cut without changing any other contract field or existing family, managed-command
receipts captured on that exact tag remain valid. Add
`--accept-toolchain-difference "REASON"` to `create` only when the records were built with another
Xcode than the release's and the maintainer accepts that (above). For iOS, whose release
evidence binds no metadata file, add `--release-toolchain <json>` to both commands.

For macOS, upload the validated manifest to the existing draft, then manually dispatch **Promote
verified release** with the tag:

```sh
gh release upload vX.Y.Z build/artifacts/quality-promotion/quality-promotion.json \
  --clobber --repo OWNER/REPOSITORY
```

The workflow downloads all draft assets, revalidates the deterministic release bundle, validates
the promotion manifest against the checked-out tag, and only then changes the draft to public. A
candidate rebuild resets all draft assets, so its quality manifest must be regenerated and
re-uploaded.

For iOS retain the validated manifest with the matching submission evidence. Validate it
again before App Review submission and public release. The candidate upload used to process
the build is a separate step. See [the iOS runbook](ios-appstore-submission.md).
