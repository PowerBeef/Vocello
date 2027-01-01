---
status: active
owner: release-qa
reviewed: 2026-12-23
summary: Choose local, CI and release checks, read retained results and distinguish synthetic kernel tests, evaluator verification and product evidence.
sourceOfTruth:
  - scripts/check_project_inputs.sh
  - scripts/lib/storage_preflight.py
  - scripts/macos_test.sh
  - config/metal4-synthetic-tests.json
  - scripts/lib/metal_test_evidence.py
  - scripts/qwen3_reference.py
  - scripts/qwen3_dense.py
  - scripts/qwen3_codec.py
  - scripts/qwen3_context.py
  - scripts/qwen3_history.py
  - scripts/qwen3_full_history.py
  - scripts/qwen3_reading.py
  - scripts/qc/waveform_origin.py
  - scripts/qc/slew_feasibility.py
  - Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift
  - Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift
  - scripts/ios_device.sh
  - scripts/ui_test.sh
  - config/orchestration-contract.json
  - config/ui-lane-tests.json
---
# Testing runbook

Start with the [current checkpoint](../development-progress.md) and primary roadmap, not a dated
run command. Source, project settings, contracts, and repository scripts outrank this guide.
This page routes work; it does not duplicate platform procedures or establish another gate.

When a lane is replaced or retired, preserve tested user protections and evidence, not legacy
implementation details or unsupported scores. A passing inherited suite does not prove correctness;
a newer suite is not exempt from independent validation. Replace or consolidate demonstrated
weaknesses within their existing owner, then retire the obsolete execution path.

## Choose the route

| Task | Authoritative procedure | Boundary |
| --- | --- | --- |
| Routine edit | [Development workflow](development-workflow.md) | `scripts/dev.sh check`, scoped commit on `main`; push on explicit request; targeted acceptance at checkpoints |
| macOS UI acceptance | [macOS testing](macos-testing.md) | Existing `scripts/ui_test.sh macos` lanes at coherent checkpoints |
| iOS work without a phone | [Choose a Mac check](ios-device-testing.md#ordinary-development) | Run shared logic on the Mac or compile the app, UI bundles or diagnostics with the [matching SDK](ios-device-testing.md#host-toolchain-prerequisite). Record physical checks as pending. |
| iPhone control / generation / candidate checks | [iOS testing](ios-device-testing.md) | Physical-device XCUITest; candidate proof remains distinct from diagnostics |
| Restore Auto-Lock on explicit request | [Screen protection](ios-device-testing.md#explicit-screen-protection-after-device-work) | Inspect before unattended testing. After collection, restore the three-minute timer and verify the phone locks. |
| Checks XCUITest cannot cover (other system settings, permission prompts, installs, audio routing) | [Checks XCUITest does not cover](ios-device-testing.md#checks-xcuitest-does-not-cover) | Add XCUITest scenarios for missing app checks. The maintainer handles other manual steps. |
| Device deadline / pause / resume / lock | [Pause and resume](ios-device-testing.md#pause-and-resume) | Frozen progress stays untracked; validate restoration and exact identities |
| Model download lifecycle | [Model delivery](model-delivery.md) | Explicit isolated root; preserve canonical data and failed evidence |
| Benchmark operation / publication | [Benchmarking procedure](telemetry-and-benchmarking.md) | Exact-source qualified PASS only; no automatic Git changes; the UI `benchmark` and `perf` lanes publish on a PASS and say so when they start, `--no-publish` keeps a probe run local |
| Telemetry fields / schema / knobs | [Telemetry reference](telemetry-and-benchmarking.md) | Interpretation, not another operator runbook |
| Delivery bench | [Benchmarking procedure §4.6](telemetry-and-benchmarking.md#46-delivery--prosody-cells) | Paired instructed/neutral takes with fail-closed instruction receipts; acoustic effects, not listener-proven delivery |
| Audio QC | [QC v2](qc.md) | Models run one at a time after TTS exits; report execution, coverage and qualification separately. Missing, stale or unqualified required evidence is NOT_ASSESSED; frozen thresholds and held-out qualification are required for acceptance |
| Release / submission programme | [Release-first plan](release-first-execution-2026-09.md) | Implementation, candidate verification, publication approval are separate |
| Gate or contract changes | [Development workflow](development-workflow.md), `docs/reference/tooling-and-evidence.md` | Add a check only for a product invariant; prove rejection as well as success; never assert another file's wording |

### Keep the feedback loop short

| When | Smallest useful work |
| --- | --- |
| Editing | Preview with `scripts/dev.sh check --dry-run --json`, then run the affected test class with `scripts/dev.sh test --only CLASS` or `scripts/dev.sh test --metal --only CLASS`. |
| Committing | Run `scripts/dev.sh check` once for the scoped change. Batch related edits before the optimized rebuild. |
| Changing inference | Check a fixed-seed witness first. If it passes, run the applicable [registered comparison](qc.md#exact-metal-4-comparisons) on the committed build. Keep timing and diagnostic collection separate. |
| Investigating a lower iPhone floor | Start with an unforced wireless control. Reserve [sustained testing](ios-device-testing.md#local-endurance-measurements) for a designated device and an agreed test window. Use a separate playback run to assess audible delivery. |
| Considering promotion | On a clean committed tree run `python3 scripts/quality_promotion.py classify --base PREVIOUS_TAG --platform PLATFORM`. Choose the last public tag for that platform and use `macos` or `ios`. Run the required [promotion evidence](quality-promotion.md) on the exact candidate. |

Human-control calibration is an evaluator qualification task. Revisit it when the
detector, evaluator identity, controls or thresholds change. An ordinary release
does not call for repeating the entire optimization study. Exact audio comparison
can reuse verified scores only under the conditions in the QC guide. It cannot
satisfy another build's release gate.

## Metal 4 package tests

Run `scripts/dev.sh test --metal` for synthetic kernel, sampling, codec and audio tests. Use
`--only Class` or `--only Class/testMethod` for focus. The host test bundle and Qwen3 compatibility
suite in `scripts/macos_test.sh test` are separate. The package lane uses Release with testability,
its own SwiftPM cache, a host lock and the XCTest deadline. Use the `testRealInstalled` prefix
for installed-weight tests and `testPhase0Microbench` for the separate
[microbenchmarks](performance-guide.md), including those that read installed weights.
The default excludes both prefixes.
Run `scripts/macos_test.sh --lead-only metal-test --installed` only on a committed checkpoint after worker
and host checks. It includes synthetic tests too. No models are downloaded.

Inspect the unique `mac-metal-*` run in `build/artifacts/macos/tests/` with `scripts/dev.sh triage`.
The lane keeps stdout, diagnostic stderr, a parsed XCTest summary and terminal codes. Empty,
all-skipped and incomplete selections fail. Check the skip count for hardware or fixture gaps
before claiming specific coverage. These tests cannot qualify performance or memory.

For AudioSeal, `scripts/dev.sh test --metal --only AudioSealMetal4Tests` exercises
the synthetic fixtures. After the same host checks, use
`scripts/macos_test.sh --lead-only metal-test --installed --only AudioSealMetal4Tests`
for installed weights. The run's `metal-execution.json` binds the selection, input and
test binary digests, parsed summary and separate `audioSealParity` outcomes. A selected
parity test must be present and pass locally. A skipped case covered by the CI fallback
is labelled separately. A filtered-out case is `not-selected`. The host suite never
imports a previous run's parity status. Keep the Metal run directory name when
copying evidence. Offline triage verifies that the verdict, receipt and summary
belong to that run. Older receipts lack this extra binding.

For the exact 3.2.1 path use `scripts/dev.sh test --metal --only ExactKernelTests`. It needs no weights.
Its digests come from an `applegpu_g18g` and must hold on every GPU, with its neural accelerators,
without them, and with the maths functions of `ExactMaths.h`. No other GPU has run them yet. A pass shows that the arithmetic did not change. It does not
compare with 3.2.1.

The full local synthetic lane requires every test to pass. The independent
`config/metal4-synthetic-tests.json` roster currently lists 30 CPU and 133
hardware-dependent cases. Review it whenever tests move, change names or gain a
hardware requirement. Full results and replacement receipts must match the entire
roster. No CPU skip qualifies for hardware fallback. Focused methods must appear
in the result and pass. A filtered success covers only its selection.
On Apple10+ use
`scripts/dev.sh check --record-metal-receipt` for a package
change. It runs `scripts/macos_test.sh metal-test --record-receipt` once before lint,
contracts and the other selected lanes. This option requires a path that selects the
synthetic suite. With `--paths`, it adds the receipt to the scope. Preview the plan with
`--dry-run --json`. The standalone command remains available to refresh only the receipt.
Review and stage `config/metal4-synthetic-receipt.json`
with the change. The receipt binds package sources, shaders, tests, manifest, toolchain,
test names and counts. Schema 2 records the actual local Xcode and Swift pair in
`gpuToolchain` and the native CI pins separately in `ciToolchain`. The verifier
checks the recording compiler before and after testing. It accepts only the exact
`metalReceipt` pair or the `native` pair from `config/toolchain.json`. Both are 27.3
and 6.4.4 since January 1, 2027. CI and release builds still require the native pair.
Focused and installed-model runs cannot update the receipt.

The required Mac push job and the nightly Metal job run `metal-test --ci`. They compile and
run the synthetic package on the runner. A complete execution needs no fallback. When both
hardware checks (shader compilation and Philox dispatch) skip, or only the neural
accelerator cases skip, CI requires the matching reviewed Mac receipt and reports the skipped count.
The run keeps the actual runner counts and execution route in `metal-execution.json`.
An absent receipt on that route, a failed case, a missing hardware check or a changed
test set blocks it. The receipt is a source-bound local result reviewed with the code.
It cannot establish that the hosted runner executed the skipped tests. CI cannot write it.

### Independent Qwen3 calculation

Use this Mac-only diagnostic after changes to prompt layout, dequantization,
attention, KV storage or the fused generation loop. No downloads, playback or
history writes. The [Qwen3 reference](qwen3-tts-guide.md) explains the model
shapes and why a numeric pass cannot establish listening quality.

Start on a clean commit. Check the installed production models, live agents,
other sessions and `python3 scripts/active_workers.py status`. Confirm the Mac
is idle and use a new short lowercase session ID for each attempt. The selected
Python needs NumPy. Keep the test opt-in and separate from performance work.

```sh
scripts/dev.sh py scripts/tests/test_qwen3_reference.py
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py --session reference-01
```

The runner checks the catalog and pinned Qwen configuration hashes, performs one
optimized host XCTest and recomputes the same synthetic cases in NumPy. It
rechecks the revision, inputs, test selection and completed receipt. A passing
XCTest alone establishes only that the captures were written. Open
`build/private/qc/qwen3-reference/<session>/result.json` for the comparison.
Exit 0 means all numeric checks passed, 1 indicates a disagreement and 2
indicates a setup, capture or evidence error. Preserve the failed run. Diagnose
a disagreement before changing the fixture or tolerances.

- Two precisions × five cases cover an automatic dialect, Korean trailing text,
  Japanese Voice Design, an automatic speaker vector and English transcript-backed
  conditioning. Language refers to the selected control ID. **All input tokens,
  speaker values and reference codes are synthetic.**
- Check all prefix, trailing, pad and sampled feedback inputs within `1e-4`.
  Compare full hidden rows and all 3,072 logits against the dense calculation.
  Maximum absolute error must be at most `0.005` with FP32 KV and `0.1` with FP16 KV.
  Maximum total variation of the legal raw softmax must stay within `0.001`
  and `0.025`, respectively. EOS enters the domain at step two. These engineering
  tolerances catch numerical drift on the fixtures. They have no calibrated
  connection to recognition scores or audibility.
- Forced histories isolate errors from different sampled paths. Check step 0
  and step 1 on every case, also 4, 5, 16, 64 and 128 for trailing Built-in and
  ICL. In a **separate** greedy run require both complete groups of 16 codes to
  agree, including GPU feedback. Inspect the first differing book before
  interpreting any subsequent difference.
- Optionally append `--trace SESSION` once per [saved speech trace](qc.md#korean-listening-packet-and-decoder-traces),
  either the original 23 histories or the four endings. The runner repeats the
  same decoder chunk boundaries with FP32 and derived FP16 matrices. It requires
  exact reproduction of the retained limited PCM and records a 40 ms cepstral
  diagnostic before limiting, after PCM conversion and after marking. Use
  8,192-point windows for the full background band. At 4,096 points the upper
  part of the band folds across the midpoint. No signal ratio sets a verdict.

For a Talker investigation, add `--talker-history` with the same `--trace`
inputs. This selects a fixed-history comparison in place of the decoder
replay. The ordinary five-case calculation still runs. The Mac test binds
the retained token IDs and prompt digests and requires a match to the
FP16 first logits and all per-position statistics. It captures both KV
precisions under identical histories through EOS. No new speech is drawn.

Read `talkerHistory` separately. Each row compares FP16 first, FP32 second.
Here `rawTV` includes EOS even at steps zero and one for comparison with
AQ-04. Only the filtered probabilities used for `sampleTV` suppress it there.
The Python check reconstructs repetition, temperature, top-k with ties and
a common Philox uniform. It uses a double-precision cumulative distribution.
Check `offRecordedDraw` and `outsideSupport` for FP16 before interpreting
any alternative. A changed draw is conditional on the recorded prefix.
It cannot predict the next free-running group or a change in accuracy.
The history statistics have no acoustic pass threshold. The process exit
covers evidence integrity and the fixed synthetic comparisons only.

Use `--sampler-history` to investigate a disagreement between an FP64
draw and the recorded code. This option includes the Talker comparison.
On the FP16 KV path it also runs the shipping Metal sampler on every
teacher-forced logit row, including the final EOS query. The test feeds
back the **recorded** semantic tokens for the repetition penalty. A
different sampled token cannot change the next prefix. This fixture
covers the fixed expressive policy only. It does not generate audio.

```sh
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py --session sampler-01 --trace dec18-last-01 --sampler-history
```

Inspect `talkerHistory[].sampler` alongside `paths[0]`. An invalid or
incomplete native capture is an evidence error. A valid shader draw
that differs from the recording fails this diagnostic. `independentOnly`
lists zero-based positions where the shader matches the recording and
the FP64 check differs. Keep the FP64 discrepancy and its stop caveat.
A match does not establish which arithmetic operation caused a difference
or establish listening quality.

Use `--predictor-history` in place of `--talker-history` to investigate
the predictor or verify a continuation control. It includes the Talker check
and retains both sets of Float32 hidden rows in memory. For each historical
group, cross the two Talker KV paths with both predictor KV precisions.
Hold code zero, seed and group index fixed. Call the isolated predictor
for each combination. The control must reproduce **every** recorded
residual in order. No new audio is rendered.

Read `predictor` separately. In `vsRecorded` the first precision selects
the Talker hidden input, the second selects the predictor KV. Check
`changedGroups` and `firstDifferentBook`, in book order 1–15. Only the
first differing book in a group has an identical preceding code history.
Later differing codes can be consequences. Each group starts over with
the actual Talker history and recorded first book. The alternate draws
cannot establish an improvement. No release run depends on this probe.

For a decoder investigation, use `--decoder-context` with the same
`--trace` inputs. This and `--talker-history` are mutually exclusive.
Inspect `context`. The test holds **all 16 codes and FP32 weights** fixed,
with uninterrupted full causal attention as its control. The 25-group
partition, the 72-group sliding mask and restarts at multiples of 300
groups are different choices.

- Repeat both continuous paths after other work. A difference in any
  raw Float bit fails the capture. Compare the original delivery partition
  against 25-group blocks (`partition`). Compare full and windowed before
  dropping any history (`prefix`, first 72 groups). Inspect these noise
  controls before interpreting a difference.
- Measure `window` only after group 72. For restarts begin each new block
  with 25 earlier groups and discard their PCM. The first 300 groups are
  shared by construction. Compare only the newly decoded suffix, under
  both full and windowed attention (`restartFull` and `restartWindow`).
  `combined` compares the window plus restarts to continuous full history.
  `edges` covers up to the first 25 groups after each restart. Shorter
  examples supply no evidence about a boundary they never reach.
- `relativeRMS` divides RMS difference by RMS of the corresponding
  continuous control. It is undefined on a silent control. Read the
  8,192-point lag measurement on a common full-history mask separately.
  This measure includes the shared first block for restarted recordings.
  These are **signal differences** with no listening, text or acceptance
  threshold. This tests context semantics using the local decoder. A
  reference Python batch kernel can have its own rounding and padding.

Only review aggregate results. Keep vectors, trace inputs and WAVs private.
The diagnostic uses already-quantized weights. It cannot certify the original
unquantized model, stochastic sampling, an assembled project or a physical phone.

### Isolate one Mandarin Talker choice

Use this only for a previously verified single streaming Mandarin
Built-in trace. In a new private speech fixture, supply the original
take and seed, schema version 2 and a single `drawTrial` object.
Use `qwen3_reading.draw_trial` with the complete recorded 16-book array,
seed, zero-based frame, the filtered native probability row in code
order and one to three distinct alternate speech codes observed in
fixed-prefix comparisons. Freeze that selection before synthesis.
The helper rejects missing support and stops after 500,000 candidate
keys per alternative. It searches for an interior draw without
generating speech. The resulting keys affect only that frame in
the test-only loop. Never put them into product requests.

Run the optimized `Metal4HostIntegrationTests/testMetal4SpeechTraceWithLocalFixture`
via the usual isolated speech fixture lane. Keep the control, all
continuations and all warnings. Require the completed native receipt,
plan hash and original marked PCM digest. The harness verifies the
control code digest, a full unchanged-key replay including EOS and
chunk boundaries, every prefix code and the selected Talker code.
A capped continuation records `stopped = false`. Check marked audio,
Fast QC and independent recognition separately. The private fixture
adapter and [observed results](metal4-mlx-audio-comparison.md#mandarin-frame-11-intervention)
are distinct from the regular reference CLI and release gates.

### Test a Korean continuation at one of the last two groups

Use only for a verified streaming Korean Built-in long-form section.
Save the original refusal and all project and section outcomes. Start
with the [predictor history](#independent-qwen3-calculation) check on
the full original history. Require all 15 residuals for every group
with the production KV settings. Keep every other precision result
separate. Check the original primary draws and EOS before selecting
any alternatives. Withhold the study if the controls disagree.

1. Let `N` be the number of emitted groups, excluding EOS. Use one
   new private schema 4 speech fixture per intervention. Supply one
   original take and one `drawTrial` with `terminalDistance` equal to
   1 or 2 and `step = N - terminalDistance`. The control must finish
   within the 2,048 decisions including EOS. Do not set other trials.
2. Freeze one to three other speech choices with positive mass at
   that step. For the [December study](metal4-mlx-audio-comparison.md#native-korean-continuations)
   take the three most probable alternatives after the production
   filters, breaking ties by lower code. Exclude the original and EOS.
   Report the original probability mass without rescaling. Build the
   per-step keys and full-history digest with `qwen3_reading.draw_trial`
   as above. Add the distance to that object. Keep fixture data private.
3. Run the same optimized speech test as for Mandarin. Check the
   receipt, completion hash, control codes, PCM, chunk ends and EOS
   against the retained take. The test also compares a second unchanged
   loop and independently recomputes all 15 residuals at the selected
   position for the control and each branch. The alternative key applies
   to the primary code at that step only. Every later decision uses
   its original key and the new audio history. EOS remains available.
4. Check `rawEOS` through the selected step against the control.
   This is the unfiltered probability, including the stop query only
   when `stopped` is true. Treat a cap as an incomplete reading.
   Inspect decoder, limited and marked audio separately. Check the
   sentence spans with both recognizers, repeats, voice continuity
   and Fast QC. Preserve every failed or unavailable result. An extra
   group does not demonstrate recovery of the ending or a clean join.

### Trace a warning before limiting

Use the same private speech test. A schema 2 or 4 intervention retains the
control in `original-0.f32` and each branch in `branch-N.f32`. For Korean
Design use schema 3, exactly three seeds with the same two distinct
briefs per seed, one identical Korean text, streaming single takes and
an empty speaker. Pass the instruction as `designBrief`. Omit both
experimental overrides. Each take saves `original-N.f32`, the prompt
and pad tensors, trace, control QC and decoder, rechunked and marked
WAVs. Keep all of these private. Schema 3 has no production route.

Check the optimized receipt, completion digest, frame counts and
original marked PCM digest before analysis. Compare all 16 codes and
chunk ends when available. Keep container hashes separate from the
PCM digest. Verify the prompt and pad hashes against the trace for
Design. A missing or mismatched stage invalidates attribution.

Pass raw little-endian float32, limited and marked mono PCM16 decoded
with divisor 32768, and internal chunk offsets in samples to
[`waveform_origin.localize`](../../scripts/qc/waveform_origin.py).
Use 24 kHz and only a verified below-ceiling capture. The helper
checks the float32 recurrence and exact limited samples. The caller
must bind the marked file. Compare half-open warning spans with
independent impulse, burst and gap events at each stage. Look at the
raw steps hidden by earlier corrections and corrections inherited
from earlier steps. For each stage, `pauses` lists interior runs at
the short cadence threshold and the longest interior run. Compare
actual ranges as well as durations. Fast QC uses its own pause budget
and judges the written PCM before marking. No result clears a warning.

For the same verified raw capture, pass a finite, one-dimensional,
below-ceiling float32 array to
[`slew_feasibility.bounds`](../../scripts/qc/slew_feasibility.py).
It counts the fewest samples that must change to respect the maximum
step, relaxed by two float32 units of precision at 1.0. It also bounds
the largest required change separately. The two minima need not be
attainable together. If `aboveWarningFraction` is true, even an ideal
correction would move more samples than the warning fraction allows
under that constraint. This says nothing about audibility or the
actual Fast QC verdict. Preserve the original warning and marked PCM.

### Repeat only the CPU checks

After the same lead-only checks, use `--replay` with the original run
ID and the original `--trace` arguments in order. Omit both trace options
for a fixture-only run. The retained plan selects the mode. Leave off
`--decoder-context`, `--talker-history`, `--sampler-history` and `--predictor-history`.

```sh
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py --replay --session dec15-04 --trace trace-dec14-01 --trace endings-trace-dec14-01
```

Replay needs the original capture log, test receipts, trace sources,
installed models, tokenizer files and NumPy version. It rebuilds the
input plan, rechecks the optimized test against the capture commit and
recomputes all CPU results. It neither invokes Xcode nor writes a new
result. Exit 2 includes any disagreement with the saved report. A
successful recalculation retains the original numerical outcome (exit
0 or 1). Inspect `controlDrawMismatches` separately on histories.
`shaderDrawMismatches` is null for captures without the sampler check. A
match verifies the old calculation, **not** today's GPU output. To
test new native code, capture under a new ID on a clean checkpoint.

See [model evidence](qwen3-tts-guide.md#how-closely-metal-follows-the-checkpoint)
and [the two decoder boundaries](mimi-codec-guide.md#measured-decoder-differences-on-identical-inputs)
for interpretation.

### Recompute the entire Talker on selected histories

For a retained Talker or predictor capture, add `--dense-talker` to
`--replay`. This first verifies **the whole retained result** as above.
It then computes the 28-layer Talker again on the CPU from the verified
hybrid, without incremental KV storage or a native build. The additional
work can cover every history or just the requested zero-based positions
in the original combined order. For example, check only the two slow
Japanese draws from these particular sessions.

```sh
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py --replay --session dec15-04 --trace trace-dec14-01 --trace endings-trace-dec14-01 --dense-talker --history-index 5 --history-index 6
```

The [calculation](../../scripts/qwen3_full_history.py) only accepts the
registered Japanese and Korean Built-in histories. It reconstructs their
token IDs from the verified vocabulary and byte merges. The pre-split
covers only the letters, punctuation and spaces used by these traces.
It must reproduce the original token count and SHA-256. A different
input, reordered trace, missing digest, duplicate index or unsupported
character fails closed. No text or codes appear in the report.
Do not use this as an application tokenizer.

- Inspect `replayed`, `capturePassed` and `controlDrawMismatches` for
  the original run. `denseTalker` is a new calculation at `replayCommit`.
  Each row compares both retained Metal paths separately against one
  CPU FP32 vector sequence. All paths receive the same earlier codes.
  The last query evaluates the recorded stop. `samePublishedIDs` counts
  histories where reinstating all published merge rows also gives the
  same target IDs for this limited alphabet.
- Read `denseTalker.fp32` for the numerical comparison. Exit 1 includes
  any maximum logit difference over 0.005 or maximum raw probability
  variation over 0.001. These are the same numerical limits used for
  the small full-precision fixtures. As in the history test, raw TV
  includes EOS from the start. Filtered TV applies its eligibility.
  Summary means weight every step equally. `differentRawBest` and
  `differentDraws` count changed choices and sampled tokens separately.
  A small numerical difference can move a draw across a boundary.
- Use `denseTalker.fp16` to study sensitivity to the product cache.
  Neither precision comparison accepts or rejects a voice. The published
  checkpoints, shipped weights and current seed policy remain distinct
  questions. Keep this opt-in check out of routine build and release tests.

### Compare reading progress to stopping decisions

Add `--reading` to a [dense replay](#recompute-the-entire-talker-on-selected-histories)
after the same lead-only checks. The example above selects two Japanese
histories. Omit the index options to select every history in the
specified sessions. The calculation shares the dense
pass and adds no native run, generation or scoring. Treat its output
as private. Routine checks do not run this replay.

For each selected `denseTalker.rows` entry, compare the hidden and logit
hashes to a retained CPU calculation on the same host and software.
`reading.heads.5` gives the [frozen attention readout](qwen3-tts-guide.md#where-the-model-attends-as-speech-progresses).
Use 1 and 9 for sensitivity. Sentence widths must end on a byte merge
boundary of the verified input. `first`, `endExclusive`, `half` and
`late` use zero-based frame positions. Multiply by 0.08 for seconds of
codec time. `missing` counts frames without majority support. Missing
crossings are null. The final query predicts stop and produces no audio.

`reading.heads["5"].progress` gives the first of three consecutive
frames reaching 10, 25, 50, 75 or 90 percent of the target token span.
Multiply frame indices by 0.08 for seconds. A jump may cross several
thresholds at once. Check `sentenceEntries` separately. Each entry
needs three consecutive frames inside that sentence. Missing evidence
breaks a run. A null entry cannot establish an omission.
`framesAfter90` includes the crossing frame and excludes terminal EOS.
These attention measurements do not align words or qualify audio.

`reading.heads["5"].detector.holdConfirmedAt` gives the first
zero-based frame **confirming** a four-second hold on either side
of 90%. At each frame take the smallest position of the last three
consecutive votes, then the greatest value reached so far. Look for
50 successive estimates with at most one token of new progress.
Require supported endpoints, at least 90% coverage and no three-frame
gap in the window. A hold can reflect revisiting earlier text. The
terminal check lists unvisited zero-based sentences separately from
failure to reach 90%. It abstains on sparse evidence or a missing
last frame. Trailing-text histories allow up to 12 initial frames
for acquisition. A null hold alone cannot establish normal pacing.

`reading.matchedDelays` compares each five-head trace to the other
selected seeds with identical native token, prompt and feedback
digests. Fix the selection before replay. A minimum of three complete
peers must reach 90% and enter every sentence. Duplicate seeds are
invalid. At 25, 50, 75 and 90% wait until the latest peer onset plus
the larger of 13 frames or a quarter of that onset (rounded down),
then allow two frames for confirmation. A missing crossing at this
deadline means late. An unsupported or unreached deadline contributes
no comparison. The candidate's future frames cannot change that
decision. Include peers on the same replay command. Poor readings
among peers can hide real delays. Use this only to prioritize review.

`reading.closestBoundary` and `reading.leastLikelyChoice` locate the
speech draws nearest a cumulative probability boundary and with the
least selected probability mass. Indices are zero-based. These are
conditional measurements on the recorded history. An unusually small
interval warrants comparison across precisions, never automatic rejection.

`reading.stop` uses the **native FP16-cache history**. Its independent
draws must reproduce every recorded first code and the terminal EOS.
The separate `--sampler-history` check can confirm the shader result
even when the CPU control disagrees. Keep the affected stop calculation
unavailable in that case. See the
[fixed-history comparison](metal4-mlx-audio-comparison.md#december-20-desktop-follow-up).
`prior` excludes the terminal draw. `fromLate` starts at the first
sustained 90% crossing. `atLeastSecondEarlier` excludes the final 12
pre-stop choices, which are at most 0.96 s before the end. Each slice
counts opportunities with positive EOS mass after all filters.
`minOddsFactor` is the smallest boundary across these fixed prefixes.
Increasing only the filtered EOS odds past this factor would move that
one draw to EOS. There is no re-ranking or rollout. The other draws
and subsequent audio could change in a real generator. This check
cannot qualify an intervention or prove whether a word was spoken.

If the replay reports `unreproduced stop history`, keep the failure.
The check covers **every** speech choice as well as the stop.
Inspect `talkerHistory[i].paths[0]` in the retained result for
`offRecordedDraw`, `outsideSupport` and `finalDrawEOS`. A speech
token mismatch can invalidate the replay even when the stop matches.
Do not change the seed, replace the token or report stop statistics
for that recording.

To inspect unaffected histories, repeat `--history-index` for each
verified zero-based index and identify the excluded recordings.
`denseTalker.rows` covers only the selection. The top-level
`controlDrawMismatches` counts the whole capture. Keep both counts
with the original failure, as in the [Korean ending comparison](voice-controls.md#compare-korean-section-endings).

Optionally add `--influence ja-influence-dec15-01 --influence ko-influence-dec15-01`
to the full reading replay. For a subset include only the sessions
needed to cover it. This revalidates [saved sentence reversals](qc.md#measure-sensitivity-to-a-sentence-using-fixed-audio-codes)
under the same lock. It joins on each trace digest and checks frame
count, language and token ranges. Session-local ordinals can repeat.
An unused session, missing or ambiguous match stops the comparison.

Read `heads.5.influence.visits` in sentence order. On the steps assigned
to each sentence, `meanTV` measures the effect of reversing that sentence,
`strongest` counts strict wins over all other sentence reversals and
`meanLead` averages the difference from the strongest alternative per
step. Skip missing visits and leave comparisons null for a single
sentence. `splitTV` uses **all** steps before and from a nonzero late
crossing, including gaps. `saved` records whether marked audio matched.
A reconstructed refusal stays refused. Neither a visit nor a strong
response establishes that a sentence was spoken.

### Measure feedback from changes to residual codes

Use `--feedback first` with a [dense replay](#recompute-the-entire-talker-on-selected-histories)
of a **predictor** capture. Start with a selected history after the
same lead-only checks. This is an optional, more expensive CPU diagnostic.

```sh
QVOICE_LEAD_ONLY=1 "$(python3 scripts/select_python.py)" scripts/qwen3_reference.py --replay --session dec15-04 --trace trace-dec14-01 --trace endings-trace-dec14-01 --dense-talker --history-index 5 --feedback first
```

- Each pair names the Talker and predictor KV precision in that order.
  The recorded FP16/FP16 groups supply the common dense FP32 control.
  The other arms substitute only the 15 residuals of the first differing
  group. `all` substitutes every differing group. `both` computes both
  and shares exact duplicate inputs. The original first codes, text
  schedule, sampler policy and random numbers stay fixed.
- The [probe](../../scripts/qwen3_feedback.py) checks every file against
  the replayed receipt and requires byte-identical logits through the
  prediction of the first changed group. `lag.next` is the first query
  after each substitution. Other buckets measure steps since the
  most recent substitution. Sum TV and divide by the corresponding
  step count. Each terminal query counts once. Empty buckets provide
  no estimate. Compare `baselineOffRecorded` separately because the
  dense control can itself differ from the original Metal draw.
- The residuals were computed using the **original** earlier groups.
  The `all` diagnostic feeds those saved groups back without updating
  them in response to the new history. Neither analysis is a rollout,
  audio-quality judgment or acceptance test. The numerical tolerance
  remains on the dense control only.

## Agent QA shortcuts

The eight skills in `.claude/skills/` cover parity, iOS, macOS UI, device diagnostics,
benchmarking, debugging, audio QC and release readiness. See
[Claude Code setup](development-workflow.md#claude-code-setup-and-tool-routing).

| Question | Read-only starting point |
| --- | --- |
| What will run? | `scripts/dev.sh check --dry-run --json` or add `--since origin/main` to include committed changes |
| Did a native test run finish? | `scripts/dev.sh triage RUN_DIR --json` |
| Which UI frames need review? | `scripts/dev.sh triage RUN_DIR --screenshots --json` lists one-based positions and inventory gaps |
| Did performance change? | `scripts/dev.sh compare RUN --baseline BASELINE --json` checks compatibility before reporting deltas |
| Are the installed QC runtimes usable? | `scripts/dev.sh qc runtimes verify` checks receipts, packages and libsndfile without installing anything |
| What did offline QC cover? | `scripts/dev.sh qc report --run RUN --summary` then `scripts/dev.sh qc gate --lane LANE --run RUN --json` |

Substitute real retained IDs and directories. Keep the strict QC exit status, including
`4` for `NOT_ASSESSED`. Runtime verification and test-tone comparisons alone cannot qualify
model output. A lock change affects the runner identity. See [QC environments](qc.md#models-and-runtimes).

### Read a finished run

The lead reads the artifacts directly, or hands the run directory to the read-only `vocello-xcresult-triage`
subagent, and stops when the deciding evidence is clear:

1. Read `run.json`, the required-step ledger and aggregate result. A missing required step is not PASS.
   Steps the lane runs record `startedAt` beside `completedAt`, so a step's duration comes from the
   ledger itself (steps recorded after the fact with `required_step_record`, such as a skipped
   `ui-build` or `result-retention`, carry none).
   The lane's own verdict (`verdict.txt`, or its `test verdict:` / `<platform> <lane> PASS` line)
   decides, never a wrapper's or pipe's exit code; when a lane runs in the background, capture its
   exit status directly.
2. Inspect the failed test and xcresult summary, then nearby log context. Use the existing bootstrap
   and external-interruption classifiers when applicable; zero launched cases can be infrastructure.
3. Check the crash delta and attachment manifest for relevant control observations.
4. Review `screenshots/index.json`. Triage lists both XCTest failures and named failure captures.
   Inspect safe failure frames first, then the asserted states. Check for clipping, overlap, a wrong
   state or an unexpected dialog. Count skipped private or uncertain frames as coverage gaps.
   Classify each finding as a release blocker or a backlog line.
5. Report run id, verdict, deciding step and artifact paths. The verdict classes are PASS, product
   failure, infrastructure failure, external interruption, restoration gap and incomplete evidence;
   this list is the one the triage agent and the debug skill use. Never turn a failed run into a pass or silently rerun it.

The SwiftPM runtime lane keeps XCTest stdout in `runtime.log` and diagnostic stderr in
`runtime.stderr.log`, without merging concurrent writes. macOS test verdicts record native statuses
and separate `core_summary` / `runtime_summary` collection statuses. A complete nonempty
All/Selected tests trailer is required for these summaries; native success with incomplete evidence
fails the lane. Inspect both streams before diagnosing a runtime failure. Historical failed or
inconsistent summaries remain unchanged.

`scripts/dev.sh triage RUN_DIRECTORY --json` checks completion and consistency flags, exact
integer counts, unique suite and test pairs, per-test verdicts and any recorded trailer or lane
expectations. A summary collection code requires the corresponding file. Conflicting or repeated
codes, empty results and count drift prevent a pass. Interrupted runs and explicit test failures
remain visible. Older host verdicts containing only the original native codes stay readable.
The Metal lane always requires both codes and a complete summary.

UI runs retain `ui-finalization.json` and its log separately from native test status. After an
attempted test, failure or interruption still triggers available crash-delta, strict summary and
attachment collection, followed by owned-process cleanup. Each collector has a bounded budget;
timeout, missing evidence or cleanup failure prevents PASS. The first native failure/signal remains
the exit status. Signals during finalization are replayed after remaining collectors, owned-process
cleanup and receipt writing; an earlier native failure retains precedence over a later collection signal.
Read the collection receipt as well as the required-step ledger; neither a clean
receipt nor passed test cases alone establishes successful run completion.

A full macOS `smoke`, `perf` or `benchmark` run also owes every test
[`config/ui-lane-tests.json`](../../config/ui-lane-tests.json) lists for its lane. A listed test that
is missing from the results or was skipped ends the run without a PASS (`xctest_summary.py
--expect-lane` exits 4), and `test-results.json` names it under `expected`. A `--scenario` run is one
journey by design and checks nothing. The file changes in the same commit as any renamed, added or
deleted journey ([macOS testing](macos-testing.md)).

A benchmark or perf run started with `--no-publish` holds `publication-skipped.json` in its run
directory instead of a tracked record; its verdict and artifacts are those of a published run.

## Model readiness

Generation UI tests require visible Settings readiness, Generate enabled, and the exact required
Clone reference. macOS fixture repair uses `scripts/macos_test.sh models ensure` or `install`
only after visible readiness fails. iOS model repair uses visible Settings controls; no headless
inventory substitutes for UI readiness. The isolated model-download lane is explicitly selected,
never an implicit smoke/benchmark bootstrap. Restart the affected lane after repair.

## Evidence and verdicts

- XCTest owns visible assertions, activities, screenshots and attachments. The runner additionally
  owns source/app/device identity, crash deltas, required collection, validators and restoration.
- `config/orchestration-contract.json` defines required steps. Missing, interrupted, duplicate,
  failed or unknown required evidence prevents PASS, even when every XCTest case passed.
- Preserve the first failed result. No automatic retries, seed substitution or merging a later
  pass into the failed bundle. The platform guide defines typed infrastructure classification.
- Resume uses the existing source/build/device/plan-bound validator, never a guessed row count.
  A zero-observation shard provides no cursor; changed source cannot reuse old acceptance.
- Generated audio, transcripts, database copies, raw telemetry, screenshots, traces and result
  bundles remain untracked. Compact published benchmark records must be privacy-safe and qualified.
- On the Mac UI benchmark, playback is part of the verdict: a silent played-audio capture, a
  planned capture missing from a run that armed capture, a playback continuity failure or an
  underrun above `--max-playback-underruns` (default 0) fails the take. The iPhone checker reports
  continuity failures and underruns without changing the verdict. Outside the measured lanes a take
  must be seen playing before its playback counts as ended, and smoke `test02` asserts it
  ([macOS testing](macos-testing.md)).
- Partial-utterance ASR consensus is a verifier gap, not product failure or PASS. Warnings do not
  become clean promotion evidence merely because an operational lane completed.

## Storage and concurrency

Check `scripts/dev.sh storage` before heavy work. The [local limits](privacy-storage.md#local-storage-limits)
include a 20 GiB reserve plus working room. If a lane refuses, follow
[safe cleanup and recovery](privacy-storage.md#safe-cleanup-and-recovery).
Use [private replay slots](development-workflow.md#private-replay-builds) for diagnostic builds.
Keep evidence under a fresh study ID and pin multi-run evidence before launch.

Native Xcode/SwiftPM commands are serialized by the host-wide native lock across every checkout and
agent worktree. Generation and heavy analyzers run in the lead session, and no evaluator runs beside
a resident generator: neural evaluators start only after the TTS process exits, and the canonical
Mac mini M6 runs QC v2's models one at a time under `build/cache/qc/run.lock` (the 8 GB Mac is a
product floor, not an evaluator host). Timing and memory lanes refuse to start on a busy host
([host preflight](tooling-and-evidence.md)).

## CI and release

Ordinary CI and `scripts/dev.sh check` are deterministic. Models, a phone and UI tests never block
commits, pushes or candidate packaging. Push CI, and `scripts/dev.sh check` when UI-test sources or
`project.yml` change, compile the XCUITest bundles and never run them
([Daily loop](development-workflow.md#daily-loop)). Public promotion separately requires all
applicable exact-source acceptance lanes. Consult the platform release guide for command-bound
evidence, signing and artifact verification; a development build is not a processed distribution
candidate.

## Historical procedures

Former recipes, including operator-local ML setup, are in git history (the runbook before
2026-09-06). Dated pins and commands there are not current authority. For current analyzer
configuration use QC v2 ([qc.md](qc.md)) and its checked-in `config/qc/` contracts.
