---
status: active
owner: backend-and-platform
reviewed: 2026-12-26
summary: Current resume checkpoint; config/roadmap.json owns open work, config/roadmap-archive.json holds finished work, and older narrative lives in git history.
sourceOfTruth:
  - config/roadmap.json
  - config/runtime-refactor-contract.json
---
# Vocello development checkpoint

Start here and consult the [release rules](reference/release-first-execution-2026-09.md).
Only `config/roadmap.json` assigns work. Dated entries below record historical results.
Older checkpoints live in git history (`git log -p -- docs/development-progress.md`): commit
`0a63f634` holds November 16 through November 25 (`RF-68`–`RF-73`), `3eeed981` holds October 26
through November 15, `20533a12` holds October 23 to 25, and `a0597deb` every checkpoint before them.

## Resume now

**[R400-10](ROADMAP.md) is the sole objective.** Reproduce the shipped 3.2.1 MLX
output sample for sample on native Metal 4 while retaining its speed, memory
and energy advantages, especially on iPhone. The reference includes readings
where 3.2.1 makes mistakes. A different reading with the same transcript still
falls short of exact reproduction.

**December 26 · Private replay evidence checked at `732963da`.**
The first French cross-language Clone on frame 0 is the control.
The following results come from separate replays. The shipping engine
and QC harness are unchanged.

| Calculation | Verified against MLX 3.2.1 |
| --- | --- |
| [Connected predictor](reference/metal4-mlx-audio-comparison.md#one-complete-predictor-frame-matches-mlx) | 30,720 scores and 15 choices matched using the saved MLX Talker state, primary 444 and recorded draws. |
| [Role and special tokens](reference/metal4-mlx-audio-comparison.md#second-q4-text-projection) | All 12,288 final projection values matched from saved Metal SiLU activations. |
| [Reference and target text](reference/metal4-mlx-audio-comparison.md#first-difference-in-the-55-text-rows) | All 112,640 Q8 lookup values matched across 38 reference and 17 target rows. |
| [Final projection before codec padding](reference/metal4-mlx-audio-comparison.md#first-fc2-difference-after-bf16-rounding) | After BF16 rounding, reference row 0 matched at channels 0 and 1. Channel 2 remained three BF16 steps above MLX. The comparison stopped there with 112,637 outputs untested. |

**Next on Mac.** Compare the saved SiLU outputs feeding the second
projection (FC2) for reference row 0. Start at input channel 0 because
each output uses all 2,048 inputs. Stop at the first bit difference and
check whether rounding that Metal value to BF16 removes it. Use the tagged
MLX recomputation as the control. No build or generation is needed.
Metal projects the two groups separately. MLX combines them. Keep the 39
differing Clone reference codes separate. The full Talker state still differs.

The opt-in draw stream stays diagnostic. The bounded comparison at
`6ecfcca2` matched none of 22 delivered pairs. Both engines refused the
same Korean seed twice, with Metal stopping one section earlier.
Keep the QC harness unchanged. Preserve
the [independent comparison](reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal)
as the output check. Keep the same seeds and follow RF-57 before changing
samples. No efficiency, quality or device conclusion follows from this run.

**December 26 · Local recovery.** All 8,122 entries verified across 45 parity
studies, including the failed launches. Check the five entries in
`r400-10-f0-text-rounded-dec26-01/evidence.sha256` and resume from the
saved arrays in `r400-10-f0-text-body-dec24-01`. Preserve the predictor control
`r400-10-f0-three-dec24-01` and
[both local archive sets](reference/privacy-storage.md#safe-cleanup-and-recovery).
No extraction is needed. The two warm [replay builds](reference/development-workflow.md#private-replay-builds)
used 2.47 GiB of the 5 GiB cache budget. Verify product hashes before
reuse. The latest patches are `metal.patch` and `mlx.patch` in
`r400-10-f0-text-body-dec24-01`. The three-row shader patch remains in
`r400-10-f0-text-wide-dec24-01/wide.patch`.
The tagged package seed is
`build/private/qc/r400-10-f0-layers-dec23-01/mlx`. The local reserve is now
20 GiB. Check `scripts/dev.sh storage` and the replay plan before each
build. Allow 23 GiB free with the current slot.

**Earlier CI run at `7a621f60`.** [CI required failed](https://github.com/PowerBeef/Vocello/actions/runs/51501919825)
after ThreadSanitizer and the iOS compile each waited 15 minutes for a
runner. Neither executed a step. Mac tests passed with 76 hardware skips
covered by a verified 91-test local receipt. The local iOS compile passed.
Reruns need explicit approval.

Reuse compatible device baselines. Keep 3.2.1 public and 4.0 on hold.
The old roadmap is available in Git at `8737ec4b`.

The same seed still gives the default engines [different random draws](reference/metal4-mlx-audio-comparison.md#why-the-audio-codes-diverged).
Replaying a shared history can explain a difference, but only independent
generation from the same request can demonstrate end-to-end parity. Where
3.2.1 itself varies under matched conditions, report that uncertainty.

The [root cause classifications](reference/metal4-speech-root-causes.md)
and [research review](reference/metal4-speech-diagnosis.md) preserve the evidence
on Korean omissions and Mandarin slowdown. Their causes remain open.

### December 22, 2026 · Validation at the preceding checkpoint

The local Mac run passed all 91 synthetic Metal tests directly and 2,129
host tests. Eight fixture-only host tests were skipped. The generic iOS
builds passed. These results covered the validation tooling and builds.

## Historical findings from the retired roadmap

All instructions, priorities and handoffs below describe earlier decisions.
The maintainer cancelled all outstanding steps. The device tags on
[R400-10](ROADMAP.md) describe eventual coverage. No phone is needed now.

### December 22, 2026 · Korean and Mandarin sequence probabilities

**[R400-09](ROADMAP.md)** At `a5b97efe` we compared the [Korean endings
and Mandarin openings](reference/metal4-mlx-audio-comparison.md#probabilities-of-the-korean-endings-and-mandarin-openings).
Metal gave the last two groups of the shortened Korean readings
0.908 and 0.831 times the probability assigned by tagged MLX.
Two slow Mandarin openings also had lower probability on Metal.
MLX excluded a code in the third at a tied cutoff. Exclusions also
occurred on intact speech. The selected sequences cannot establish
failure rates or audio parity. Keep `ending-risk-dec22-01` with the
earlier controls and failed attempts. No new audio or product change.

**Decision** Keep 3.2.1 public and 4.0 on hold. Close the numerical
investigation. Reopen only for new evidence identifying a specific
incorrect operation, the first affected query and a predicted speech
improvement under the [recovery limits](reference/metal4-mlx-audio-comparison.md#recovery-sequence).
No precision sweep, code ban, QC expansion or new phone baseline.
Korean omissions and Mandarin slowdown remain unresolved.

### December 22, 2026 · Mandarin reading 7 Talker comparison

**[R400-09](ROADMAP.md)** At `49df5be4` we [traced the first residual
back through the Talker](reference/metal4-mlx-audio-comparison.md#mandarin-reading-7-inside-the-talker).
The prompt and feedback swaps preserved both frames. No individual
attention or feed-forward substitution changed 193. On the accumulated
3.2.1 state, rounding before and after the final normalization gain
selected 229. On Metal's own state the same arithmetic kept 193.
Keep `m7-talker-dec22-01` including the one dense approximation miss.
Native replay reproduced that score row exactly. No speech trial.

The other two slow histories still chose 193 under both original
score sets. The reading 7 investigation closed without a patch.

### December 22, 2026 · Mandarin reading 7 predictor arithmetic

**[R400-09](ROADMAP.md)** At `54cb72b8` we [held the first 17 codes
and the draw fixed](reference/metal4-mlx-audio-comparison.md#why-reading-7-chose-193-or-229).
Giving Metal the tagged Talker output switched 193 to 229. Rounding
Metal's own Talker output kept 193 and rounding its final scores gave 138.
On this Mac the first predictor pass uses two positions even with one
request. Reconstructing that path matched all 16,384 tagged output
scores. Keep `m7-arithmetic-dec22-01`, including the two failed
arithmetic assumptions. No new speech or production change.

### December 22, 2026 · Mandarin pace after changing code 193

**[R400-09](ROADMAP.md)** At `5d43ce34` we [changed only the first
residual of the second frame](reference/metal4-mlx-audio-comparison.md#mandarin-pace-after-changing-code-193)
and recomputed every subsequent choice with the original random draws.
All ten replacements on three slow readings advanced both halfway and
90%. Inserting 193 delayed three faster readings and advanced one.
All 33 sequences stopped naturally. The seven original and seven
self-forced controls matched. Keep `b1-193-dec22-01` with its parent
evidence. Code timing on one text cannot establish speech accuracy.

### December 22, 2026 · Why the audio codes diverged

**[R400-09](ROADMAP.md)** At `f9310ad9` the [matched code comparison](reference/metal4-mlx-audio-comparison.md#why-the-audio-codes-diverged)
found that 2,308 of 2,659 primary differences followed the draw
under both engines' scores and filters. With Metal draws, changing
scores alone switched 211 primary choices and no stop. The first
split on Korean passage 2 followed the draw at frame 1, book 1.
Keep `code-choice-dec22-01` and the original failed readings.

All three slow Mandarin takes shared code 193 at frame 1, book 1.
None of nine other Metal takes did. This pattern motivated the
intervention above.

### December 22, 2026 · Mandarin pacing and Korean passage 2

**[R400-09](ROADMAP.md)** At `49dcacfb` the [native comparison](reference/metal4-mlx-audio-comparison.md#text-attention-on-matched-histories)
found 59 of 60 Mandarin text milestones at the same frame on
identical Metal histories. Both engines reached Korean sentence 9
earlier on the shortened passage 2 than on its alternate. Both
would stop at query 619 with Metal's filter and draw. The last
estimated position lies in partly missing word 78, before the 24
missing whole words. Shipped 3.2.1 finished that section. Preserve
`text-follow-dec22-01`, including both failed attempts and the
four CPU approximation misses. Native Metal scores recovered all
6,333 primary codes and 18 stops.

### December 22, 2026 · Korean predictor comparison closed

**[R400-09](ROADMAP.md)** At `919fd388` the [group 215 replay](reference/metal4-mlx-audio-comparison.md#korean-predictor-at-group-215)
matched all 15 saved score rows per engine. With the preceding
MLX codes fixed and each engine's own Talker output, one change
in the top 50 transferred the book 10 choice. Book 12 required
both the scores and the eligible set to change. The final Q4
projection alone cannot explain both. Keep `heads215-dec22-01`.

### December 22, 2026 · Both feedback leads closed

**[R400-09](ROADMAP.md)** At `1ce07b21` the
[fixed-history comparison](reference/metal4-mlx-audio-comparison.md#feedback-before-the-mandarin-lag-and-korean-split)
found that exchanging residuals at Mandarin frames 1–4 moved the
five-head attention estimate in both directions. Changing the four
primary codes alone left it unchanged. Korean group 215 transferred
the next choice under common arithmetic. Changing book 6 and
recomputing the remaining books preserved Metal's choice at 216.
The two individual swaps that worked both ways were outside the
original Metal support. Keep `feedback-dec22-01`, including the
FP32-cache predictor mismatch and two setup errors.

The subsequent group 215 comparison above covers books 10 and 12.

### December 22, 2026 · Repetition penalty checked on saved histories

**[R400-09](ROADMAP.md)** At `b753e418` the
[repetition comparison](reference/metal4-mlx-audio-comparison.md#does-the-talker-favor-repeated-codes)
placed the first Mandarin attention delay before any reused primary.
At Korean query 216 the same penalty mask covered two different
choices after nine residuals changed. Removing the penalty on the
saved scores preserved the split and the later stop. Keep
`reuse-dec22-01`. No generation or new QC. Close this lead.

### December 22, 2026 · MLX precision diagnostic complete

**[R400-09](ROADMAP.md)** At `9e21f33c` the isolated
[3.2.1 precision comparison](reference/metal4-mlx-audio-comparison.md#activation-precision-in-the-released-mlx-engine)
reproduced all 192 saved stock score rows and all 24 signed Built-in
recordings. Widening activations and feedback brought the opening
distributions close to Metal. The free readings scored 17/24 exact
against 19/24 stock and 13/24 historical Metal. Only one recognizer's
edit total rose. The original Mandarin request took 7.60 s when
widened. The Korean long passage was outside this short panel.

Keep `precision-dec22-01`. All 48 requests finished once and the
scores replayed. Stop this experiment. No precision switch, larger
trial, new QC rules or release. Keep 3.2.1 public and 4.0 on hold.

**The iPhone baseline is complete.** Reuse the five validated iPhone
17 Pro records for `v3.2.1-ios.3` (build 36, `21f0e483`, `-O`).
The [engine run](../benchmarks/runs/engine-generation/ios-engine-20261209-065118-813d2a28.json)
measured one Built-in request. The [memory run](../benchmarks/runs/memory-qualification/ios-memory-qualification-20261209-064756-c3414917.json)
records time to first chunk and physical footprint. The
[UI benchmark](../benchmarks/runs/ui-generation/ios-xcui-benchmark-20261209-060848-6c976fed.json)
records submit-to-first-chunk latency separately. Keep the
[language](../benchmarks/runs/language/ios-lang-bench-20261209-071730-b59d5704.json)
and [UI performance](../benchmarks/runs/ui-perf/ios-xcui-perf-20261209-063333-5afd0857.json)
warnings. Earlier Metal engine runs at `27e04f3f` and `07b1e85d`
have different comparison keys. Do not claim a direct performance
delta. Reserve device time for candidate qualification.

### December 22, 2026 · Metal receipt for the sequential checkpoint

The full local GPU run `mac-metal-20261222-000629-na88Y9D8` passed
91 synthetic tests with no skips. The [schema 2 receipt](reference/testing-runbook.md#metal-4-package-tests)
records Xcode 27.3 and Swift 6.4.4 for Apple10+ coverage. The native CI
and release pins remain 27.2 and 6.4.2. The new receipt supersedes the
earlier requirement to install 27.2 locally for this package.

### December 21, 2026 · Sequential streaming and iOS priority

**[R400-09](ROADMAP.md)** Production now runs one request at a time
on all tiers. The first and subsequent long-form sections request
streaming. iOS already used this route. Keep multi-slot support for
tests. Preserve explicit non-streaming requests.

`scripts/dev.sh check` passed, including Mac tests
(`mac-test-20261221-224408-42NDXtfr`, 2,137 tests, eight skips),
the CLI version check, the iOS app and logic-test builds and the
executable scan.

**[Streaming comparison](reference/metal4-mlx-audio-comparison.md#sequential-streaming-against-321)**
at `2c4b93ed` is complete. Keep `sequential-stream-dec21-01`.
The two later Korean sections streamed. All five recordings and
both joins reproduced the earlier Metal PCM exactly. The first section
of Korean passage 4 still lost 60 whole words and Mandarin still took
32.32 s versus 6.56 s on 3.2.1. Close the scheduling question for
these requests. The Mac run made no device or release determination.

The [24 pairs](reference/metal4-mlx-audio-comparison.md#multi-seed-results-before-sequential-dispatch)
at `66563127` predate this change. All 48 outcomes were verified from
saved data. Keep `engine-seeds-dec21-01`, including the original JSON
comparison error. No repeat. The Mandarin slowdown recurred twice on
Metal. Korean project refusals made comparable deliveries scarce.

## Earlier checkpoints

### December 21, 2026 · Multi-seed comparison registered

**[R400-09](ROADMAP.md)** Run the [fixed 24 pairs](reference/metal4-mlx-audio-comparison.md#bounded-multi-seed-comparison)
on the Mac at this plan commit. Keep `engine-seeds-dec21-01` local.
Check the attempt ledger before resuming. Never rerun an attempted
request. Compare the existing engines only. Keep 4.0 on hold, 3.2.1
public and QC frozen. No phone needed.

### December 21, 2026 · Mandarin predictor rounding isolated

**[R400-09](ROADMAP.md) stays open.** [Two Q4 rounding steps](reference/metal4-mlx-audio-comparison.md#what-changed-the-mandarin-predictor-choice)
together reproduced all 10,240 MLX scores on five distinct saved
inputs. Both Mandarin choices changed. The intact Korean control also
changed, while the Korean omission on its original Metal prefix already
differed upstream. Keep `q4-opening-dec21-01`. Close this calculation.
No production change or evidence of speech recovery.

Keep 3.2.1 public and 4.0.0 (37) on hold. No phone needed. Follow the
[recovery sequence](reference/metal4-mlx-audio-comparison.md#recovery-sequence).
Require a specific affected operation and predicted speech benefit
before RF-57. Keep QC frozen. Before pushing, refresh the [Metal
receipt](reference/testing-runbook.md#metal-4-package-tests) on Apple10+
with Xcode 27.2 and Swift 6.4.2. The local 27.3 results remain diagnostic.

### December 21, 2026 · Talker and predictor bindings repaired locally

**[R400-09](ROADMAP.md) stays open.** [`4af46d84`](reference/metal4-mlx-audio-comparison.md#projection-repair)
separates projection inputs and outputs in single and batched execution.
All 91 synthetic Metal tests passed. With the installed 1.7B model,
all 1,216 codes matched the saved Metal digest and four slots matched
individual execution across 28 frames. The Mac host suites passed
2,128 tests with eight fixture skips (`mac-test-20261221-205005-BBdFYxe5`).
CLI and generic iOS builds passed.

**Before pushing**, refresh the [synthetic receipt](reference/testing-runbook.md#metal-4-package-tests)
on Apple10+ with Xcode 27.2 and Swift 6.4.2. This Mac has 27.3 and
6.4.4. The previous receipt no longer covers the package. Keep the
Mimi binding review separate. No phone needed.

**Speech remains unresolved.** Keep 3.2.1 public and 4.0.0 (37) on hold.
The synthetic inputs cannot establish recovery on Korean omissions
or Mandarin slowdown. Follow the [recovery sequence](reference/metal4-mlx-audio-comparison.md#recovery-sequence).
Require a specific operation, affected query and predicted improvement
before considering RF-57. No new QC, precision sweep or speech rerun.

### December 21, 2026 · Projection comparison complete

**Next under [R400-09](ROADMAP.md)** repair the [binding contract](reference/metal4-mlx-audio-comparison.md#recovery-sequence)
in single and batch Talker and predictor projections. Keep arithmetic
fixed, remove overlapping optional arguments and cover the production
binding helpers. Preserve RF-57 for any sample risk. The package receipt
requires the pinned toolchain. This Mac has Xcode 27.3 instead of 27.2.

Stage B closed at `7e2df88d`. [One native test](reference/metal4-mlx-audio-comparison.md#native-projection-result)
found identical values in all 66 synthetic configurations. No speech
cause established. Keep `residual-bindings-dec21-01`. No repeat, new
QC work, live capture or precision experiment. The revised project
skills distinguish unqualified coverage from missing inputs. Never
rerun a recording to cure a missing calibration.

Keep 3.2.1 public and 4.0.0 (37) on hold. No phone needed.

### December 21, 2026 · External reviews complete, native comparison next

**Start at [B in the recovery sequence](reference/metal4-mlx-audio-comparison.md#recovery-sequence).**
Spend up to 40 minutes on one Mac comparison of Talker and predictor
residual projections against disjoint buffers. Begin with the existing
prompt-tail test. Keep precision fixed. Repair the overlap separately
from any speech claim. If the control passes and outputs match, stop
the attribution attempt. If they differ, trace the first changed
operation before proposing a sample change. Follow RF-57 for any
sample risk. Xcode 27.3 can inform diagnosis but the receipt requires
the pinned toolchain.

The [final review](reference/metal4-mlx-audio-comparison.md#external-review-decisions)
at `c1dfb710` confirmed the host conditioning and sampling policy.
Six policy tests passed in `mac-core-20261221-194750-0SpX47YM` after
the first attempt stopped before the build at the host lock. No new
audio, GPU comparison or product change. Do not repeat the batch
reading, switch conditioning, modify the sampler or start a decoder
study. Keep 3.2.1 public and 4.0.0 (37) on hold under [R400-09](ROADMAP.md).
No iPhone needed.

### December 21, 2026 · Verify Metal residual bindings on Mac

**Next under [R400-09](ROADMAP.md)** run one [native comparison](reference/metal4-mlx-audio-comparison.md#residual-bindings-and-q4-rounding)
against a separate, immutable residual and distinct output and bias
buffers. Allow 40 minutes for B. The overlap violates the shader
contract from prefill onward. Both sides of the prompt-tail comparison
share it. No evidence yet ties it to Korean omissions or slow Mandarin.
Keep the binding repair separate from any arithmetic experiment.

At `2b0f98c8` a CPU replay in `q4-bias-dec21-01` matched all 8,192
saved MLX scores on four Korean predictor vectors by rounding each
addition in the Q4 bias sum to BF16. Neither native MLX input changed
its sampled choice. Keep precision and sampling unchanged. No native
comparison or new speech yet. Keep QC frozen, 3.2.1 public and 4.0.0
(37) on hold. No phone needed.

### December 21, 2026 · Rare sampling choices compared

**Close [Priority 1](reference/metal4-mlx-audio-comparison.md#rare-primary-choices)
and leave sampling unchanged.** On `c3a52832` the saved score review
reproduced 6,270 Metal speech choices and 12 stops. After excluding
the two known examples, no other choice at or below 0.1% occurred in
the 142 remaining Mandarin opening and Korean ending positions.
The other new Korean omission ended on a rank-two primary. Metal
and MLX assigned similar probability to rare choices on the same
histories. Keep private `primary-risk-dec21-01`, including the first
tie check and the corrected comparison. No new generation or patch.

Keep 3.2.1 public and 4.0.0 (37) on hold. The two regressions remain
open. Do not start a sampler trial. Reopen [R400-09 stage B](reference/metal4-mlx-audio-comparison.md#recovery-sequence)
only for new evidence of a specific incorrect operation, its first
affected query and a predicted speech improvement. No phone needed.

### December 21, 2026 · Mac production feedback review closed

**Stop at [recovery stage A](reference/metal4-mlx-audio-comparison.md#stage-a-decision).**
Keep 3.2.1 public and 4.0.0 (37) on hold under [R400-09](ROADMAP.md).
One review at `a08d1cdd` used source and saved evidence only. No new
generation, confirmation experiment or patch. The three original Metal
recordings matched their saved single-request replays exactly in marked
PCM. In particular, Korean passage 4 stopped at query 322 with or
without a second section running. The source showed no incorrect audio
group, text row or position. The recordings do not capture every GPU input.

Keep `engine-cause-dec18-02`, the two Korean projects mapped by
`desktop-follow-dec20-01` and the traces bound by `mlx-reference-dec21-01`.
The Korean omission and Mandarin slowdown still block qualification.
**Reopen only if new evidence identifies a different faulty operation,
its first affected query and a predicted speech improvement.** Do not
repeat the handoff review, expand QC or start device work.

### December 21, 2026 · Qwen weights and inference limits

**Keep 3.2.1 public and 4.0.0 (37) on hold.** The [working hypothesis](reference/metal4-mlx-audio-comparison.md#how-a-small-difference-can-change-a-reading)
is that small score differences and different draws can change a group
of audio codes, which changes later timing and stopping decisions.
The final Korean group demonstrates the effect of residual feedback.
What made the failing history more likely, if anything, remains open.

The [official checkpoint study](reference/qwen3-tts-weights-and-limits.md)
compared all three verified BF16 models with the installed hybrids.
The 16 feedback tables per model were unchanged. On 652 recorded groups
the same CPU calculation returned identical parent and hybrid sums.
Keep private `qwen-weights-dec21-02` at `103fa704` and
`prefix-transfer-dec21-01` at `87a04d54`. No sample, QC or model changed.

**Resume only for a specific implementation discrepancy** that predicts
a better free-running reading on the [three existing cases](reference/metal4-mlx-audio-comparison.md#inference-engineering-under-r400-09).
Keep the RF-57 prerequisites. No repeat of the opening, handoff,
final group or cutoff comparisons, no new panel and no phone work.
Published model limitations cannot clear a regression. The [roadmap](ROADMAP.md)
retired the historical MLX timing task and consolidated decoder context
and retained speech evidence under ER-09 and QC-06. Those plans stay parked.

### December 21, 2026 · Mandarin and Korean history comparisons closed

**R400-09 remains on hold.** Keep 3.2.1 public and 4.0.0 (37)
unpublished. In the [matched continuations](reference/metal4-mlx-audio-comparison.md#exchanging-earlier-audio-groups),
both engines missed the first Mandarin progress check with the slow
opening and met it with the released opening. In Korean only Metal
continuing the original failing history at frame 215 stopped before
sentence five. The other paths reached the observation limit. Their
endings and spoken words remain unverified.

**Decision.** Replaying the 3.2.1 sampling rule on Metal scores and
draws kept all 5,153 Korean decisions, including the premature stop.
Keep the sampler, predictor and stop policy. No product or QC change
qualified. Reuse `prefix-transfer-dec21-01` at `87a04d54`. Do not
repeat the opening, final group, handoff or cutoff comparisons.

**Resume condition.** The regressions remain open. Require a new,
specific implementation discrepancy that predicts a change in speech
before [testing a correction](reference/metal4-mlx-audio-comparison.md#recovery-sequence).
Keep QC frozen. Require RF-57 registration, repeatability and an
independent noise floor before a sample change. Only a surviving
candidate needs the wider comparison. No device work is due here.

### December 21, 2026 · Korean final group investigation closed

**R400-09 stays on hold.** Keep 3.2.1 public and 4.0.0 (37)
unpublished. On the [first 321 Metal groups](reference/metal4-mlx-audio-comparison.md#mlx-predictor-on-the-last-korean-group)
with Metal draws, the tagged MLX Talker independently selected the
same primary. The MLX predictor matched all 15 residuals and the
Talker stopped at query 322. With the same forced primary and MLX
residual draws, all 15 changed and both terminal draws continued.
Both engines also continued on the three alternative primaries,
despite residual differences.

**Decision.** Keep the predictor, sampling thresholds and EOS policy
unchanged. The replay explains the stop given that history. It leaves
open why Metal reached it while the released reading continued. Reuse
private run `ko-mlx-final-dec21-01` at `ef2ef5fd` and preserve the failed
rounded-cache check.

**Resume condition.** The Korean omissions and Mandarin slowdown remain
open. No correction qualified for [step 3](reference/metal4-mlx-audio-comparison.md#recovery-sequence).
Resume there only with a specific implementation discrepancy linked to
a speech outcome. Keep QC frozen and require RF-57 and a passing noise
floor before any sample change.

### December 21, 2026 · Korean final group isolated

**R400-09 stays on hold.** Keep 3.2.1 public and 4.0.0 (37)
unpublished. In the [final group replay](reference/metal4-mlx-audio-comparison.md#korean-final-group-feedback)
the original 15 residuals kept raw stop probability above 83% with
all four primary codes. Each alternative residual set brought it below
0.007%. The first residual mattered, but copying it alone into any
alternative did not recreate the stop. The earlier history mattered too.

**Decision.** Close this comparison. No incorrect operation or safe
correction was demonstrated. Preserve the failed rounded-cache
predictor comparison and reuse private run `ko-feedback-dec21-01` at
`8f265be1`. Keep the current engine and QC. Step 3 needs a specific
implementation discrepancy linked to the speech outcome, RF-57 and
a passing noise floor. The Korean loss and Mandarin slowdown remain open.

### December 21, 2026 · Korean sentence boundary compared

**R400-09 remains on hold.** Keep 3.2.1 public and 4.0.0 (37)
unpublished. On [four Korean histories](reference/metal4-mlx-audio-comparison.md#korean-progress-on-four-histories)
only Metal with its original draws stopped before attention entered
sentence five. Native raw EOS probability rose from 0.0200% to
92.12% after the last group. Both engines stopped given that prefix.
Replaying the released codes showed attention reaching all eleven
sentences. The two crossed histories have no audio or known ending.

**Decision.** Close this comparison. Reuse private run
`ko-progress-dec21-01` at `ea75a3a7`. The jump precedes sampling
filters and the last draw. Its cause earlier in the history remains
open. Keep the engine and QC unchanged. Prior recoveries had pause
warnings or failures. Step 3 still requires a
specific causal mechanism, RF-57 and a passing noise floor before
changing samples. The Mandarin slowdown remains open.

### December 21, 2026 · Korean Talker replay complete

**R400-09 stays on hold.** Keep 3.2.1 public and 4.0.0 (37)
unpublished. The [frame 1 Talker replay](reference/metal4-mlx-audio-comparison.md#korean-talker-at-frame-1)
on passage 4, second seed, preserved book 6 in all 56 individual
operation substitutions. Accumulated MLX states changed it at 29/56
boundaries when replacing both the prompt and frame 1 rows. All
earlier choices matched. The FP32 cache and repeated BF16 rounding
controls did not reproduce the split.

**Decision.** Close the opening-frame comparison. No specific operation
was shown to cause word loss. Keep the current implementation. Do not
extend the layer comparisons or expand QC. Reuse private run
`ko-talker-dec21-01` at `2f269ab8`. The Korean early stop and Mandarin
slowdown remain open. Step 3 requires a causal mechanism and RF-57
before any sample change.

### December 21, 2026 · Korean Code Predictor arithmetic isolated

**R400-09 remains on hold.** Keep 3.2.1 public and 4.0.0 (37)
unpublished. The [matched-input comparison](reference/metal4-mlx-audio-comparison.md#korean-code-predictor-arithmetic)
on passage 4, second seed, used retained codes and no new speech.
At frame 1, book 6 on Metal draws, both predictors chose 1699 on
the rounded Metal state and 1685 on the MLX state with their own
filters. On MLX draws the first split was at book 3. Earlier predictor
states and final BF16 rounding both affected the choice there.
The predictor cache precision switch changed none of six choices.

**Decision.** Keep the existing precision, top-k, seeds and stop rule.
Rounding Metal's final scores alone left both original choices intact.
Use private run `ko-predictor-dec21-01` at `f712cc31`. Preserve the
two full-predictor proxy misses. No evidence connects either early
choice to the lost words.

### December 21, 2026 · Korean random draw comparison complete

**R400-09 remains on hold.** Keep 3.2.1 public and 4.0.0 (37)
unpublished. The [four-way comparison](reference/metal4-mlx-audio-comparison.md#korean-random-draw-crossover)
on passage 4, second seed, reproduced both controls. Only Metal with
its original draws stopped at query 322. Metal with MLX draws continued,
as did MLX with either sequence. The three continuing runs ended at
the diagnostic cap. No new audio or completion claim.

**Decision.** Close this comparison. Keep the original seeds, Philox,
precision, filters and stop rule. Neither the stream alone nor the
engine alone explains this stop. Do not repeat the panel or expand QC.
The Korean word loss and Mandarin slowdown remain open. Step 3 still
needs a specific causal mechanism and RF-57 before any sample change.
Reuse private run `ko-streams-dec21-01` at `00413851` for the four
histories, including the two setup failures.

### December 21, 2026 · Korean stop comparison complete

**R400-09 remains on hold.** On passage 4, second seed, both engines
[stopped after the exact 322 Metal groups](reference/metal4-mlx-audio-comparison.md#same-korean-stop-on-both-engines).
Metal assigned 94.53% to stopping and MLX 95.35%. Both continued on
the corresponding released history. Swapping filters and draws at
query 322 preserved every decision. Reuse private run
`korean-eos-dec21-01` on `9257ac3d`. Keep 3.2.1 public and 4.0.0 (37)
unpublished. No change to inference, sampling or QC.

**Decision.** Close the final stopping-rule hypothesis for this take.
The earlier word loss and Mandarin slowdown remain open. Both step 2
attempts are spent. No step 3 without a demonstrated mechanism and RF-57.

### December 21, 2026 · Opening-frame comparison complete

**R400-09 remains on hold after [step 2](reference/metal4-mlx-audio-comparison.md#paired-prefix-results).**
Both attempts are spent. No candidate advances to step 3 or broad QC.
Keep 3.2.1 public and 4.0.0 (37) unpublished. The unchanged production
engine still has the Mandarin slowdown and Korean early stop.

**Decision.** Local run `paired-prefix-dec21-01` at `2d612f39` recovered
96/96 choices per engine. On both affected readings the frame 0 book 14
split and the frame 1 primary split followed the random draw. The first
score-sensitive residual on the Metal history occurred at frame 1, book 2
for Mandarin and book 6 for Korean. The intact ending was sensitive from
frame 0. Retain the registered sampler, caches and precision. Keep the
crossed Korean CPU miss, frame 537, existing refusals and warnings open.

### December 21, 2026 · Shipped MLX reference recovered

The production sources at `7a3606ac` still match
`28ee034a`. The [push checks](https://github.com/PowerBeef/Vocello/actions/runs/50745686661)
passed on `7a3606ac` including CI required. Routing skipped the iOS SDK,
website, macOS deterministic and ThreadSanitizer jobs.

**Step 1 passed.** Reuse the [three signed controls and traces](reference/metal4-mlx-audio-comparison.md#recovered-reference-on-december-21)
in private run `mlx-reference-dec21-01`. Check its inventory before use.
All nine host replays matched the signed samples. The sampler observer
preserved every compiled group, stop and chunk boundary. Keep the
original errors and the separate refused seed. No further reference
generation is needed for these histories.

### December 21, 2026 · Korean word loss and French Clone endings

**R400-09 remains open.** Keep stable 3.2.1 and unpublished 4.0.0 (37).
`ad66dff8` was the previous pushed checkpoint. All three Mac investigations
used retained synthetic audio. [Results and controls](reference/metal4-mlx-audio-comparison.md#korean-word-loss-and-french-clone-endings)
are bound to `e0fafacb` with offline helpers at `a9cb48a5`. No change
to production code, model weights, sampling, limits or Fast QC.

- **Six missed Korean alerts.** Both phone tracks required at least
  half the phones deleted in three of the six. The other three
  remain ambiguous. Keep both cases lost after adjusting the level.
  The shorter windows reproduced all five Ryan alerts. Preserve
  the isolated Whisper repetition and the fragmented Vivian timing.
- **Korean against signed 3.2.1.** In the two new early endings,
  joint deletions began inside words 78/102 and 34/97, before the
  first sentence alerts. Both recognizers also place the shared
  failure earlier on Metal. Keep the unaffected ending,
  four refusals and three whole-project gate errors.
- **French audio-only Clone.** Both speaker verifiers ranked the
  intended voice first on all 96 longer endings. On seven of 24
  requests both similarity scores declined on the whole reading
  and both longer endings. Preserve both short rank changes and
  both strict gate exits of 4. No listening or parity verdict.

Private study `desktop-localize-dec21-01` retains the 1,459-file
inventory and replay instructions. Preserve the [open observations](reference/metal4-mlx-audio-comparison.md#verification-and-next-desktop-work)
for the candidate review. Keep 300 units and the existing stop policy.

### December 21, 2026 · Korean reading activity and fresh desktop controls

**R400-09 stays open.** Stable is 3.2.1. Keep 4.0.0 (37) unpublished.
`ad66dff8` is the last pushed checkpoint. The [desktop validation](reference/metal4-mlx-audio-comparison.md#december-21-desktop-validation)
used the same optimized Metal CLI at `99380f81` for the paired
French and German tests. The Korean traces used `ad66dff8`.
No product code, model, sampling, limit or Fast QC change. No phone needed.

**All three Mac follow-ups are complete.** Private study
`desktop-reading-dec20-01` has a verified inventory of 2,238 files.
See its `FINAL.md` before replay. The [offline helpers](reference/qc.md#diagnose-repeated-readings-and-clone-references)
at `ab69b6d4` reproduced 56,100 Korean measurements and 160 German
phone-track observations. All six new strict gates returned 4.
Keep the three earlier whole-project gate errors.

- Korean activity caught 20/26 joint alerts, up from 14/26 with
  visits alone. It found 15/17 new middle and 13/13 new ending
  alerts. Reducing volume changed 15 flags. Adjusting the floor
  lost a natural alert. Neither is a stopping or selection rule.
- Both verifiers ranked the intended French Clone first on all
  48 full recordings. WeSpeaker preferred another reference on
  two short Metal endings from one profile. Full-text matches
  moved from 24 to 23 of 24.
- The earlier German changes did not recur on both phone tracks.
  Two apparent Metal-only final /k/ losses reversed direction on
  new contexts. Keep the spelling controls and the two rate or
  cadence warnings. No general pronunciation change is supported.

The [word and speaker checks](reference/metal4-mlx-audio-comparison.md#korean-word-loss-and-french-clone-endings)
above followed these observations on unchanged audio.

### December 20, 2026 · Desktop audio comparison and diagnostic replay

**Keep R400-09 open and 4.0.0 (37) unpublished.** All six diagnostic steps
are recorded in the [desktop follow-up](reference/metal4-mlx-audio-comparison.md#december-20-desktop-follow-up).
Stable is 3.2.1. The eight commits pushed through `4881b50b`
cover diagnostic tests, offline QC tools and comparison results.
[Push CI](https://github.com/PowerBeef/Vocello/actions/runs/50710771503)
covers that checkpoint. The paired recordings used the optimized
`99380f81` CLI. Sources, packages and project inputs are unchanged
from `28ee034a`.
Keep the original warnings, refusals, reference inputs, 300-unit Korean
setting, model files, hardware floor and training hold. No iPhone was used.

- `d99b2bde` adds the [fixed-prefix shader check](reference/testing-runbook.md#independent-qwen3-calculation).
  It reproduced all 2,508 Korean draws. The independent CPU result still
  differs at frame 537. Keep the corresponding stop interpretation withheld.
- `2e237215` adds [offline diagnostics](reference/qc.md#diagnose-repeated-readings-and-clone-references).
  Private study `desktop-qualification-dec20-01` includes the interrupted
  attempts and `checked-commit-01` replay. The committed tools reproduced
  the observations for 184 recordings, five waveform bounds, one public
  reference and 34 English and French phrase comparisons. All twelve
  paired-study QC runs returned gate 4. No listener or release qualification.
- Selected fresh seeds gave 17 → 11 exact Built-in readings of 24 and
  9 → 11 Design readings of 20. Mandarin gave 18 → 14 of 30. No new
  severe case appeared on those panels. Keep the earlier severe cases.
  The German control 23 reference appears to contain more speech than
  its supplied transcript. Both proposed continuations rescued the
  selected readings on both engines. Never substitute them for the source.

**Three follow-ups complete on Mac.** See [pronunciation, reading and
speaker checks](reference/metal4-mlx-audio-comparison.md#pronunciation-reading-and-speaker-checks).
Private study `desktop-localize-dec20-01` used tooling `0f9c9d6c`.
The new Japanese original-spelling readings tied at 1/4. German improved
on the original two words but lost two exact compound readings. Both
new Korean traces reproduced saved PCM. All five alerted first sections
ended short of 90% text progress and all three peers passed 99%.
The four-second hold check missed all five with five heads. The initial
FP16 versus dense FP32 check failed. The same-precision comparison passed.
Both speaker models scored Metal lower on six of eight French audio-only
endings and two of six transcript-backed endings on identical final words.
All four new gates returned 4. No product change or parity clearance.

**Three comparisons completed.** Private study `desktop-follow-dec20-01`
starts at `254bc478`. See [voice and pronunciation controls](reference/metal4-mlx-audio-comparison.md#december-20-voice-and-pronunciation-controls)
for the paired results. The five new gates returned 4. No sample changes.

- French audio-only Clone had lower scores on both verifiers on 7/16
  additional matched endings and 8/16 fixed-duration endings. One
  profile influenced both averages. Keep the earlier controls.
- Of eight selected Korean Metal deliveries, 3.2.1 delivered four
  and refused four. Two delivered pairs had new Metal ending alerts,
  one had alerts on both engines and one had neither. Keep the
  original 24 requests, all refusals and the isolated section results.
- The second German voice tied at 2/4 for the compound. Both original
  misses preserved /d/ on both phone tracks. One has evidence for a
  later change in the word. Keep the cadence warning on a new control.

**Korean stop investigation.** The [retained comparisons](reference/metal4-mlx-audio-comparison.md#korean-early-stops-on-retained-histories)
at `00292e35` are in `desktop-korean-stop-dec20-01`. All eight final
draws survived the FP32 cache check on fixed prefixes. On the shortest
Metal take, recomputing the last 15 residuals for three alternate
primary codes removed the immediate stop on all three. Two completed
controls kept all six stops. That CPU check generated no further words.
Two control groups differed, including book 8 on the other Metal-only
case. Keep all three whole-project gate errors for overlong phone
inputs. No sample or release decision.

**Native continuation completed.** See the [Korean results](reference/metal4-mlx-audio-comparison.md#native-korean-continuations)
and [test procedure](reference/testing-runbook.md#test-a-korean-continuation-at-one-of-the-last-two-groups).
Private study `desktop-korean-native-dec20-01` binds the predictor
controls at `37c9806d` and test-only continuations at `af15d897`.
Production precision reproduced all 83,190 residuals, including the
last two groups on all eight readings. Of 36 branches, 17 added over
four seconds. Both recognizers cleared the sentence alerts on 15,
including 9 of 12 branches on the two Metal-only cases. Fast QC
warned on 13 of the 15 and failed two. The pauses predated limiting. Passage 4
also showed pitch and voice continuity concerns. No product change.

The [missing middle sentence](reference/metal4-mlx-audio-comparison.md#a-missed-middle-sentence)
had 44 of 56 assigned frames in a quiet gap. It motivated the
[activity comparison](reference/metal4-mlx-audio-comparison.md#korean-sentence-activity)
recorded above.

### December 18, 2026 · Reading delays and waveform attribution

**Hold publication under R400-09.** [Results and next checks](reference/metal4-mlx-audio-comparison.md#reading-progress-and-pre-limiter-waveforms)
are in private study `desktop-progress-dec18-01`. Use the
[reading detector](reference/testing-runbook.md#compare-reading-progress-to-stopping-decisions)
and [waveform check](reference/testing-runbook.md#trace-a-warning-before-limiting)
at `cfcb2dea`. Test fixtures at `7766ca1b` and `32bb1fe6` reproduced
the six Korean Design and three Mandarin outputs. Production sources
remain unchanged from `28ee034a`. No iPhone or new release required.

Of 43 histories, the slow Mandarin draw and both alternatives missed the
first deadline at frame 40. Only the two known slow Japanese draws had
holds among 18. The two flagged Korean endings lacked sustained final
sentence visits. Keep the frame 537 stop interpretation withheld.
The detector is offline and cannot establish omissions or trigger a stop.

Across 23 recordings, no independent raw event was detected near the
44 click-warning groups. A single limiter correction reproduced a Mandarin
detector response. A borderline Korean response appeared after marking.
Changing decoder chunk size preserved all six Korean waveforms exactly.
The Mandarin dropout was present before limiting. Keep all warnings,
protection and marking. No listening or release qualification.

Next validate pacing on independent passages, find more matched Korean
consonants and revisit aligned French Clone endings. Require RF-57 and
the self-test noise floor before changing any product samples.

### December 18, 2026 · Controlled desktop follow-up

**Hold publication under R400-09.** [Results and remaining decisions](reference/metal4-mlx-audio-comparison.md#controlled-follow-up-on-five-open-cases)
come from private study `desktop-isolate-dec18-01` and the native
fixture `dec18-zh-branch-01`. Production sources remain identical to
`28ee034a`. At `dcdfdfa5` the test-only loop reproduced the full
Mandarin control. Changing only the Talker draw at frame 11 brought
32.32 s down to 17.44 or 22.16 s. Both removed two character errors
and both still warned. No precision or sampling change justified.

The severe German Built-in reading did not recur on four new seeds
with the same speaker. Japanese audio-only Clone was severe on two
of four seeds with each version versus none with the same reference
and its transcript. High-pitch Korean Design ran longer on Metal for
all three paired seeds. Keep the new Korean click warning, original
Mandarin warnings and the desktop gates below. No iPhone needed.

The new French cross-language comparison again showed lower mean
similarity on activity-aligned endings. Only one pair had verified
matching last words. The two verifiers disagreed on that pair.
All nine offline gates returned 4 (`NOT_ASSESSED`). The next study above separates
waveform warnings from reading pace.
Use the [test-only intervention procedure](reference/testing-runbook.md#isolate-one-mandarin-talker-choice)
for fixed-prefix work. No request to push or release.

### December 18, 2026 · Six desktop audio checks

**Keep R400-09 open and hold publication.** See the
[six follow-up checks](reference/metal4-mlx-audio-comparison.md#six-follow-up-checks)
and private study `desktop-resolve-dec18-01`. The native replay at
`982cc6b1` reproduced 728/728 Mandarin Talker decisions with the
production cache. Frame 11 changed with tiny shifts in cumulative
probability. The later intervention above tested its effect. The
offline progress checks at `75b96715` distinguish slow reading from
missing sentence visits. Production code is unchanged from `28ee034a`.

On 30 other calibration texts in all ten languages, both recognizers
were exact under v4 on 38/49 released and 32/49 candidate takes.
Both control gates returned 4 (`NOT_ASSESSED`). Keep the missing Korean
transcript-backed Clone slot on both arms. Investigate the new German
Built-in severe result separately from the earlier merge. Compare
Japanese audio-only Clone with the transcript-backed route and keep
the Korean Design pacing cases. French cross-language Clone endings
scored lower on both verifiers even after adjusting the window for
quiet. Word-matched endings remain unavailable. Original Mandarin
warnings and all desktop gates below still stand. No iPhone needed.

### December 18, 2026 · Initial desktop regression comparison

**Keep R400-09 on hold for publication.** [MLX and Metal 4 comparison](reference/metal4-mlx-audio-comparison.md)
at `28ee034a` added four paired seeds on each of seven previously
examined requests. Both recognizers were exact together on 23/28
released takes and 17/28 candidate takes. No general parity claim.

The Mandarin 32.32 s reading versus 6.56 s on MLX slowed throughout
the text. CPU FP32 reproduced all 127 original slew positions.
Preserve the limiter, seeds, refusals and both warnings.
The private study `engine-cause-dec18-02` contains the analysis manifest
and links to the native capture `dec18-zh-progress-02`. No new iPhone
work or sample changes. Follow the desktop gates below.

### December 18, 2026 · Mac and CLI first, iOS deferred

**Hold publication.** Qualify the Mac app and CLI together. Revisit iOS
next week at the maintainer's request. Keep 3.2.1 public until each
platform ships. No tag, push, signing or upload authorized here.

**Desktop blockers in order.**

1. Resolve the Mandarin `clicks` and `instability-warn` on the fixed
   language workload. Neither can be accepted. Preserve the seed, raw
   warnings and limiter. Use the four peaks below before any RF-57 trial.
2. Investigate the largest cross-language Clone identity drop against
   both references and check the Japanese outliers. Keep same-language
   controls, both recognizers and refusals. No perceptual parity claim.
3. Repeat full smoke on the final candidate in an unobstructed window.
   Verify the Mac toolchain against CI before collecting the
   [seven Mac records](reference/quality-promotion.md#capture-after-the-candidate-is-frozen).
   The managed lifecycle download needs approval. Require an authorized
   push and green CI for that source before requesting the desktop tag.
   Verify draft artifacts, signed CLI generation and exact-tag promotion
   evidence before any public release. Keep iPhone work separate.

**At `c6e4b060`** Xcode 27.3 and Swift 6.4.4 differ from CI's 27.2
and 6.4.2. No exception granted. Build number, curated notes, release
tools and promotion contract passed. `release-readiness-20261218-180510`
passed with 4,064 Python tests (one skip), 2,099 core tests (eight
skips), 32 runtime tests and a clean crash check. The optimized
development CLI passed package staging, manifest and relocation smoke.
No signed 4.0 draft, tag, source authority or promotion manifest exists.

**Direct comparison.** Private study `desktop-dec18-01` regenerated all
16 first draws from `mac-bridge-dec14-01` on the optimized CLI and
verified the retained 3.2.1 controls. The same Korean request was
refused on both. The other 15 matched the earlier Metal PCM exactly.
The file hashes changed, so both recognizers and the speaker model
scored all 15 anew. The [challenge results](reference/qc.md#december-14-mac-comparison)
repeated. Across eight French Clone pairs, mean reference cosine
similarity changed by +0.0016 and worst-window similarity by −0.0057.
The largest individual whole-take loss was 0.146 on a cross-language
case. Both versions had 3/4 severe cross-language and 0/4 severe
same-language readings. This initial study lacked paired ending windows.
The two original Japanese draws were severe only on Metal. These selected
cases cannot estimate incidence. Keep the wider replication separate.

**SwiftUI.** All runs below used the Mac. IDs are the suffix of
`macos-xcui-<lane>-20261218-`. At `c6e4b060`, benchmark
`230825-c33c2cbf` passed two short Clone takes, one playback capture,
zero warnings and a maximum 193 ms delayed heartbeat. Perf
`231208-2e141e06` passed 12/12. Sidebar navigation reached a 108 ms
frame gap. Paged History filtering measured 84.9 ms/s of hitches
under automation, an exploratory result. Neither run published history.
Smoke `232359-a4b42f7c` passed 15/17. Both long-form joins verified,
with 152.2 s of audio in 19.3 s to the first join. The interruption
monitor blocked captures in Clone and Design. At `1af203ab`, Clone
`234125-7a8c1c12` still failed and Design `234214-db250d84` passed.
At `f0cb0392` both focused checks passed, Clone `234359-a35b2379` and
Design reuse `234444-f17542b7`. Only test synchronization and text
entry changed. Keep the failed suite. Visual review is incomplete.
Benchmark frames 1–2 and smoke thumbnails 1–28 were inspected. Treat
8–11 as obscured and the remaining 82 plus focused captures as
unverified. Do not share the originals.

### December 18, 2026 · Late Korean text sensitivity and Mandarin peak levels

**Mac only.** [CI passed on `b4f2763e`](https://github.com/PowerBeef/Vocello/actions/runs/50393688939)
for repository checks and Linux tests. Mac, iOS and website jobs skipped.
Keep build 37 unpublished and defer device checks until the phone is available.
The local study `progress-peaks-dec18-01` retained the scripts, hashes and
outputs. No new generation or product changes. All eight summaries and gates
matched byte for byte before and after. The three Korean gates still error
on the long phonesB inputs. All five Mandarin gates remain unassessed.

**Korean.** On the four histories below, changing the order of the last
sentence's tokens had little effect on late predictions in both flagged
takes. The preceding text still had a strong effect. Each column shows
mean [total variation distance](reference/voice-controls.md#compare-korean-section-endings)
over the last 50 speech frames when changing just that sentence.

| Section | Sentence 7 | Sentence 8 | Sentence 9 |
| --- | ---: | ---: | ---: |
| First draw, request 5 | 0.129 | 0.329 | 0.019 |
| Second draw, request 4 | 0.533 | 0.006 | 0.002 |
| Separate script, request 2 | 0.020 | 0.035 | 0.545 |
| Separate script, request 3 | 0.021 | 0.031 | 0.386 |

The same sentence led over 25 frames in each case. At 100 frames the
first alert shifted slightly toward sentence 7. Both comparison takes
use a different script. The test cannot establish missing words or a
cause. Preserve the draw mismatch and refusals. Next, locate where
progress first slows in the saved histories and compare sentence
transitions across the complete seed pair before considering any change
to sampling or stopping.

**Mandarin.** Of 127 and 348 constrained samples, respectively, 126 and
348 already exceeded the raw step limit. Only one correction followed
from a previous correction alone. Across 14 of 36 centers with
[matched neighbors](reference/voice-controls.md#revisit-the-retained-mandarin-warnings),
all 14 had higher RMS. Mean peak step rose 2.81 dB, comprising 2.30 dB
of level, 0.16 dB of relative step RMS and 0.35 dB of step crest.
At the neighbor's level, two of seven peaks in each recording would
still exceed 0.42. The selection favors high peaks and leaves 22 centers
unmatched. Keep both warnings and the limiter. Next, compare the four
remaining peaks with independent intact consonants at similar levels
before proposing a fix. Audibility remains unknown.

### December 18, 2026 · Korean progress before stopping and a rejected phase filter

**Continue on the Mac.** Keep 4.0.0 build 37 unpublished. The iPhone
is unavailable. Leave device probes for the next agreed window.
Preserve the failed replay and both Mandarin warnings. The diagnostic
work changed no product code, weights, sampling or Fast QC thresholds.

**Integration.** [CI passed on `e9aaea05`](https://github.com/PowerBeef/Vocello/actions/runs/50392488135)
for the three follow-up commits. GitHub ran repository checks and Linux
tests. Both Mac jobs, iOS compilation and website checks were skipped.
The [previous push of 22 commits](https://github.com/PowerBeef/Vocello/actions/runs/50384787755)
passed `CI required` on `47041ccc`, including Mac deterministic tests,
synthetic Metal 4 and ThreadSanitizer. Those results cover that commit.

**Next device window.**
At `dca8e7e2` the Mac verified the device SDK and signing prerequisites,
compiled all three iOS UI test bundles and passed 267 host-side logic
tests. Both CoreDevice checks found the paired iPhone unavailable
(exit 14). When available, verify [Wi-Fi and unlock status](reference/ios-device-testing.md#wireless-testing-and-benchmarking)
before the one-take private engine check.
The [local purchase fixture](reference/ios-device-testing.md#local-storekit-purchase-lane)
still needs maintainer confirmation of a clean test state after the
previous transaction failure. No phone install, purchase or restore.

**Korean.** The [second-section trace](reference/voice-controls.md#compare-korean-section-endings)
at `48c4cebc` reproduced all four original marked waveforms and the
decoder floats. The model received all the text tokens in both
alerted sections before it stopped. The five-head attention readout on
fixed histories shows where the model focused. It cannot prove which
words were spoken. The 90% crossing requires three consecutive frames.

| Section | Frames | Visits to sentence 8 | Visits to sentence 9 | First sustained 90% crossing | Filtered stop probability |
| --- | ---: | ---: | ---: | ---: | ---: |
| First draw, request 5 | 593 | 76 | 2 | None | Withheld |
| Second draw, request 4 | 463 | 0 | 0 | None | 99.63% |
| Separate script, request 2 | 714 | 54 | 84 | 654 | >99.99% |
| Same separate script, request 3 | 734 | 66 | 89 | 670 | >99.99% |

The full strict stop replay failed. One of 2,508 draws disagreed
with the independent CPU calculation. At frame 537 of the first
recording, two adjacent speech choices were separated by a cumulative
probability boundary only 3.58 × 10⁻⁸ from the draw. FP32 summation
order changed the choice. Neither choice was the stop. Keep the
failure. A separate attention-only calculation found two visits to
the last sentence at frames 523–524, before that difference. The
one- and nine-head checks found one and zero visits. The other three
histories passed strict replay for all 1,914 choices. Neither sensitivity
check found any visits to the last two sentences in the second alert.

Both affected projects lost their alternate to refusal. The separate
pair cannot establish causality. Keep 300 units, the silence refusals
and original gates.

**Mandarin.** Reject the [phase-only experiment](reference/voice-controls.md#revisit-the-retained-mandarin-warnings).
The in-memory comparison and exact replay rejected 7/14 recordings.
Limited samples rose from 127 to 149 on the original warning and 348
to 349 on the panel warning. Five recordings gained a total of ten
unmatched detector alerts. Maximum local high-band change was 0.201 dB
and maximum loudness change was below 0.003 LU. Two previously detected
injections overlapped new background responses and could no longer be
assessed. These are detector results only. No candidate audio was
exported or scored as fresh speech. Preserve both Mandarin warnings.
The five Mandarin and three whole-project Korean QC reports and gates
matched their prior results exactly. See private replay notes in
`build/private/qc/ko-zh-device-dec18-01/RESUME.md`.

### December 18, 2026 · Limiter comparison, Korean endings and local qualification

**Keep 4.0.0 build 37 unpublished.** The original Mandarin warning
still blocks promotion. Keep the limiter, 300-unit Korean setting,
refusals and all QC rules. No product, model or audio changes.

**Limiter.** At `a1ad9eb5`, 30 separate decoder recordings reproduced
the saved limited PCM and matched the expected marked digests. One
stopped Korean section lacked an original and was excluded. None of
18 Japanese recordings required limiting. Eleven of 12 Korean recordings
did. The offline Fast QC comparison covered 900.32 seconds.

| Offline result | Recordings | Limited samples | Clusters | Clusters with a new prediction alert |
| --- | ---: | ---: | ---: | ---: |
| Pass | 16 | 7 | 5 | 0 |
| Other warning, no click flag | 13 | 137 | 40 | 2 |
| Click flag | 1 | 177 | 10 | 0 |

Both new responses were on different Korean recordings. Transferring
the local corrections into rounded audio reproduced both alerts and
removing them erased both. Neither had a corresponding short burst or
persisted after marking. The sample includes earlier detector development
material. Do not infer a population rate or audibility.

**Mandarin.** The [matched comparison](reference/voice-controls.md#revisit-the-retained-mandarin-warnings)
replayed exactly. At original gain, the warning recordings had 117 and
314 disjoint pairs of adjacent samples exceeding the 0.42 step limit.
Any output satisfying that limit must change at least one endpoint per
pair. Compare with 109 and 84 samples at the current warning boundary.
Even after hypothetical uniform attenuation of 1 dB the second recording
has 190 disjoint pairs. This bounds required sample changes. It cannot
predict Fast QC counts after preprocessing. Keep the filter on hold.

**Korean.** The [ending comparison](reference/voice-controls.md#compare-korean-section-endings)
at `1515c717` replayed exactly across three draws. Both recognizers,
on complete and isolated audio, favored shorter scripts in 7/28
delivered sections. The December 16 draw had four such endings and
the two December 18 draws had one and two. All seven matched the
extent of prior trailing alerts. One internal span was outside this
test. Ten refused projects remain in the 24 attempts.

The two second sections missed by selection favored dropping one and
two sentences respectively. Edit counts fell by 32 and 50–52 across
the four comparisons. Verified assembly trimmed only 233 and 1,693
trailing frames (9.7 and 70.5 ms at 24 kHz), without a fade.
The alternate seed with identical text and speaker was refused in
both cases. The trace above covers both delivered alerts.
Neither has a delivered same-script control.
This retrospective agreement uses shared recognition data. It cannot
verify omissions or support automatic replacement. Keep the 11 internal
silence failures. All six retained summaries and gates were unchanged.
Two speech traces remain unassessed. Three whole-project gates and
the 150-unit trial still have evaluation errors.

**Local qualification at `1515c717`.** The Mac and generic iOS builds
passed. Focused Mac tests passed 69 with one private fixture skipped.
All 267 iOS logic tests and 110 purchase and release tooling tests
passed. The promotion contract and candidate notes passed. The
previous full Mac check at `39719393` has the same product sources.
Classification still requires seven Mac and six iOS evidence lanes.
The latest qualifying historical iOS records for engine, memory, UI
generation and UI performance passed structure and take coverage at
`07b1e85d`. No matching 4.0 iOS language record was found. Model
download receipts and exact-source qualification remain open.

**Next.** Arrange wireless device checks separately. The prior purchase
run ending in `6dae2a8d` stopped on preexisting local transactions.
Keep the failure and wait for maintainer cleanup before testing the
[local purchase lifecycle](reference/ios-device-testing.md). No device
was used here. Independent quality evidence, hardware coverage, exact
candidate CI and authorized release checks remain open. Local receipts
and replay steps are in `build/private/qc/qualification-dec18-02/RESUME.md`.

### December 18, 2026 · A limiter change explains one Mandarin detector response

**Keep both warnings and the filter hold.** The [matched review](reference/voice-controls.md#revisit-the-retained-mandarin-warnings)
at `8ddb2ca3` replayed exactly. The original CLI PCM and Fast QC matched
the pilot. The native `clicks` flag and the published `instability-warn`
name reflect the same limited-sample fraction above 0.05%. Neither
warning counts confirmed audible clicks.

| Warning take | Limited samples | Clusters | Matched windows | Clusters with nearby alerts, decoder / rounded / limited / marked |
| --- | ---: | ---: | ---: | ---: |
| Original | 127/218,880 | 15 | 7 | 0 / 0 / 1 / 1 |
| Independent panel | 348/168,960 | 21 | 7 | 0 / 0 / 0 / 0 |

All 475 constrained samples were in loud unvoiced frames. Both phone
tracks placed sibilants within 40 ms of 27/36 midpoints. Eight of the
14 matched pairs had this support. The other six were acoustic matches.
Leave 22 centers unmatched. No alerts fell within 5 ms of any midpoint
or its control. All matched warning windows had higher decoder RMS than
their controls, with a median difference of 2.32 dB. The comparison
cannot isolate consonant identity from level.

**Inspect every constrained position.** A predictor and short-burst hit
overlapped on the original warning 30.79 ms from the cluster midpoint.
Both appeared after limiting and persisted after marking. The independent
warning had no such hit. One other panel take without a click warning
also showed both responses together after limiting.

In a post hoc exchange on each affected take, transferring just the
largest of three nearby limiter corrections into rounded PCM reproduced
both alerts. Restoring that sample in the limited copy removed both.
Separate intact neighbors matched at the two detector positions had
neither response. The original detector position lacked joint sibilant
support. This explains detector behavior without establishing audibility.

| In-memory injection | All 36 centers, decoder → limited | 14 matched centers | 14 intact controls |
| --- | ---: | ---: | ---: |
| Strong impulse | 36 → 30 | 14 → 13 | 14 → 13 |
| 0.625 ms noise | 27 → 19 | 11 → 9 | 8 → 8 |
| 2 ms gap | 36 → 36 | 14 → 14 | 14 → 14 |

The same sites recur across edits. Misses preclude clearing the warnings
from an otherwise quiet scan. All five retained QC summaries and gates
matched byte for byte. Gates remain `NOT_ASSESSED`. No new synthesis,
listening, tone or pronunciation assessment. Local follow-up receipts
and replay steps are in `build/private/qc/zh-matched-dec18-01/RESUME.md`.

The separate decoder comparison above follows up on these alerts.

### December 18, 2026 · Matched consonant validation complete

**Keep the new checks alongside both earlier checks, offline only.**
At `7abd244a` the [matched comparison](reference/voice-controls.md#match-short-defects-to-intact-consonants)
and exact replay each took about five seconds. The retained 42 recordings
cover 242.4 seconds of speech on texts separate from earlier waveform
studies. Voice Design supplied 30 recordings across ten languages.
Built-in supplied 12 across English, Portuguese and Spanish.

Both phone tracks agreed on 20 sibilant or affricate sites and 17 quiet
stop sites on 27 recordings across all ten languages. Of 84 planned
consonant sites, 47 were unavailable. All 42 recordings contributed to
the intact comparison. Four gap edits failed to lower energy. The other
440 edits reuse 37 sites, including just five Built-in sites. No edits
were unchanged or excluded for nearby alerts.

| Localized with at least 50% intersection over union | Earlier checks | With supplement |
| --- | ---: | ---: |
| Submillisecond bursts, Built-in | 22/25 | 23/25 |
| Submillisecond bursts, Voice Design | 90/160 | 135/160 |
| Dropouts, Built-in | 20/33 | 30/33 |
| Dropouts, Voice Design | 177/222 | 207/222 |

The combined checks localized 158/185 bursts and 237/255 dropouts.
Sibilants accounted for 44 of 46 additional burst localizations.
All 40 additional gap localizations were at stops. For the subset with
a very quiet flank, detections rose from 0/39 to 27/39 across seven sites.
Exact zeros accounted for 18/19 and residual sound for 9/20. Count repeated
edits at a site as dependent measurements.

On intact speech the supplement raised one burst alert, overlapping an
existing high-priority alert, and no gap alerts. Neither check added an
alert near an intact test site. The supplement alone would lose 21 earlier
burst and two earlier gap localizations. Keep all earlier intervals.
All seven saved QC summaries and gate outputs matched byte for byte.
The gates remain `NOT_ASSESSED`. No new synthesis, Clone evaluation,
listening or linguistic accuracy assessment took place.

The review above compares the retained Chinese warning locations with
nearby intact consonants. Keep the original warnings, filter hold,
Korean 300-unit setting and promotion requirements unchanged. An alert
on original audio cannot establish audibility or a natural defect.

### December 18, 2026 · Keep all burst alerts and add quiet-gap evidence offline

**Keep the original checks.** At `24f9fd7e` the [pulse and closure comparison](reference/voice-controls.md#check-pulse-priorities-and-quiet-closures)
ran in about four seconds and replayed exactly. The 40 separate retained
texts cover two Built-in and two Voice Design takes per language. Both phone
tracks supported 14 sibilant or affricate sites and 20 quiet stop sites.
Leave the other 46 consonant sites missing. With 40 voiced and 40 loud
unvoiced sites, 1,254 paired edits reuse 114 locations. None overlapped an
existing same-family alert or left the samples unchanged.

| Injected event | Earlier localization | Broadband priority or revised gap localization |
| --- | ---: | ---: |
| Noise, Built-in | 294/354 | 288/354 |
| Noise, Voice Design | 273/330 | 271/330 |
| Dropout, Built-in | 224/295 | 261/295 |
| Dropout, Voice Design | 216/275 | 257/275 |

On unedited speech, 11 of 154 burst alerts remained high priority across
six of 40 recordings. Of the other alerts, 60 recurred at a common period
and 83 had limited spectral evidence. Of 122 in voiced frames, eight
remained high priority. These counts do not establish natural defect rates.
All eight demoted injected bursts had limited spectral evidence. Five
lasted 0.5 ms and three lasted 0.75 ms. Five occurred at sibilants.
**Never discard lower priority events.**

The revised gap check localized 518/570 against 440/570 with no losses.
Both checks were quiet on all 40 unedited recordings. Quiet stops improved
from 36/100 to 49/100. In a follow-up, 40 of the 51 remaining stop misses
had a flank below 0.0012 RMS at the edit boundary. Keep weak evidence
inconclusive. The matched study above uses separate controls for the
additional checks. Avoid lowering the floor on this set.

All three source reports and gate outputs matched byte for byte. The gates
remain `NOT_ASSESSED`. No Clone, natural defect labels, listening or new
generation in this comparison. Preserve the Chinese warnings and filter
hold, Korean 300-unit setting and existing release constraints.

### December 18, 2026 · Burst and dropout checks remain diagnostic

**Keep automatic decisions unchanged.** The [combined offline check](reference/voice-controls.md#check-brief-noise-bursts-and-micro-dropouts)
finds more injected defects. It also flags too much unedited speech for
automatic use. The follow-up above tests vocal pulses and quiet closures.

At `ee934857`, private session `dec18-brief-01` took 31 seconds and
replayed exactly. Its independent set used 20 Built-in and 10 Voice Design
recordings, 30 distinct texts across ten languages. The two phone tracks
agreed on nine sibilant or affricate and 13 stop locations. Keep 38 missing
class locations visible. Each recording also supplied separate voiced and
loud unvoiced controls. Two of the 82 locations already had nearby burst
alerts. Exclude all 28 edits there from credit. The remaining 1,120 tests
reuse 80 locations.

| Defect on independent speech | Previous checks nearby | Combined nearby | Target check localized |
| --- | ---: | ---: | ---: |
| Noise bursts | 179/480 | 424/480 | 400/480 |
| Short dropouts | 105/400 | 356/400 | 347/400 |
| One- and two-sample pulses | 236/240 | 236/240 | 236/240 |

Nearby means within 5 ms. Localization requires at least 50% interval
intersection over union for bursts and gaps, or a predictor hit within
5 ms for pulses. On sibilants only 28/54 bursts localized. On stops
49/65 dropouts localized. The burst check also flagged 117 regions on
18 untouched recordings. In a follow-up, 95 alert centers fell in
periodic voiced frames. The dropout check flagged one original region.
These alerts have no natural defect or audibility labels.

Separately, the original 304 edits on 40 recordings reproduced all prior
decisions. Nearby burst detection improved from 37/114 to 111/114 and
gap detection from 2/76 to 51/76. Pulses stayed at 112/114. The two
new checks localized 106 bursts and 50 gaps and raised 148 and five
background alerts respectively. No new speech or modified audio was
saved. All 70 sources were preserved. Both retained voice matrix reports
and gates matched exactly (exit 4, `NOT_ASSESSED`). This measures
signal detection only. It cannot certify pronunciation or naturalness.

### December 18, 2026 · Independent consonants and brief waveform defects

**Keep the frozen predictor as an extra decoder check for isolated
impulses.** Retain both existing checks. The predictor missed most longer
bursts and all injected gaps. The comparison above covers those defects
separately. Keep the Chinese filter on hold, preserve the Fast QC
warnings and leave Korean at 300 units. No generation or device work.

The [independent challenge](reference/voice-controls.md#validate-on-independent-consonants-and-short-defects)
at `448b3dd3` took 11 seconds on the Mac. Private session
`dec18-transients-01` replayed exactly. The 24 distinct texts used
different material from the Mandarin pilot and panel. All ten languages
had an eligible site, but only 19 of the 24 recordings did. Two acoustic
recognizers agreed on 8 sibilant or affricate locations and 18 oral stops.
The other 22 class locations stayed missing. All eight sibilant locations
fell inside the offline loud unvoiced mask. Separate repeats used 16
additional Mandarin performances of two of the same texts, with 12
eligible sites on nine recordings.

| Injected defect | Marked, 21 sites | Decoder, 5 sites | Mandarin repeats, 12 sites |
| --- | ---: | ---: | ---: |
| Strong single sample | 21 | 5 | 12 |
| Weaker single sample | 21 | 5 | 11 |
| Two opposite samples | 21 | 5 | 11 |
| Noise, 0.5 ms | 13 | 2 | 6 |
| Noise, 2 ms | 1 | 0 | 2 |
| Noise, 5 ms | 0 | 0 | 0 |
| Gap, 2 ms or 5 ms | 0 each | 0 each | 0 each |

Each entry counts predictor hits within 5 ms. Across the 26 primary
sites the two earlier checks together found 63 of 78 single and paired
pulses. Prediction found all 78. For 0.5 ms noise the predictor found
15/26 and the earlier checks found 6/26. Together they found 18/26.
Across both gap lengths all three missed 52/52. These are repeated edits
at the same sites. The two repeat pulse misses were in the sibilant group.
There were no predictor alerts on the 40 untouched recordings. The
existing click feature flagged four. Their natural defect status is unknown.

All 304 changes stayed within their intended intervals and all originals
were preserved. No synthetic damage went through the speech recognizers.
No conclusion about human perception, word accuracy or production safety
follows. The retained voice matrix gate remains `NOT_ASSESSED` (exit 4).

### December 18, 2026 · Better impulse localization on retained Mandarin

**Use prediction as an extra decoder diagnostic.** Keep both existing
checks, Fast QC and the Chinese warnings intact. The independent
comparison above supports holding downstream use and the experimental filter.
Leave Korean at 300 units. No new generation, device or release work.

The [offline comparison](reference/voice-controls.md#check-impulse-detection-on-sharp-consonants)
at `c9a1ea07` reused the untouched `d0018c06` panel. The first passage
(four performances) informed development. Settings were frozen before
running the new predictor on the other two passages (eight performances).
Prior detector results were already known. The private receipt is
`dec18-impulses-01`. Each stage has two amplitudes at four locations
per performance. All injections changed the signal with no preexisting
alerts at their sites. Results below cover only the held-out passages.

| Observed stage | Either existing check | Predictor | Added | Existing only | New background alerts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Decoder floats | 53/64 | 63/64 | 10 | 0 | 0 |
| After limiting | 47/64 | 63/64 | 16 | 0 | 1 |
| Separate marked-file injection | 53/64 | 63/64 | 10 | 0 | 1 |

At the largest correction or step after limiting, localization improved
from 0/16 to 15/16. The remaining miss was a weaker injection in loud
unvoiced speech. All 16 additional unvoiced, 16 voiced and 16 silence
interventions were located. On the development passage the predictor
located 31/32, 30/32 and 31/32 respectively with zero background alerts.

**One untouched event explains both downstream alerts.** In a palatal
passage the predictor responded after limiting and within one sample
after marking, including at the original gain. No corresponding event
occurred on the decoder floats or after rounding alone. Transferring
three nearby limiter changes into the rounded signal reproduced the
alert and restoring those positions removed it. The event lies in loud
unvoiced speech. This follow-up explains a detector response and does
not establish a genuine audible defect. The existing warning and the
new alert were on separate performances. No natural defect labels,
perceptual clearance or new release evidence. Both prior gates remain
`NOT_ASSESSED`.

### December 18, 2026 · Chinese filter failed to clear an independent warning

**Stop the [registered panel](reference/voice-controls.md#check-a-chinese-sibilance-warning)
and hold the filter.** Keep the production audio path, FP16 decoder, marking,
Fast QC and promotion thresholds unchanged. The original Chinese warning
still blocks acceptance. The impulse comparison above follows up on the
retained controls. Keep the Korean 300-unit setting and both long-form issues open.
No iPhone or release work.

At `d0018c06`, optimized Mac run `mac-core-20261218-052339-s5U8deHo`
captured three new Mandarin passages, each with two Built-in voices and
seeds 19790616 and 19790617. The 12 performances (81.36 s) each supplied
both arms. Every exact repeat matched on codes, decoder floats, pre-mark
and marked PCM and native QC. Independent replay matched all 1,952,640
pre-mark samples per arm. The six untreated seed pairs established the
comparison range before filtered scoring.

| Passage focus | Voices | Changed recordings | Limited samples | Clusters |
| --- | --- | ---: | ---: | ---: |
| Alveolar | Vivian, Serena | 3/4 | 356 → 258 | 29 → 24 |
| Retroflex | Serena, Uncle Fu | 0/4 | 2 → 2 | 2 → 2 |
| Palatal | Uncle Fu, Vivian | 2/4 | 57 → 33 | 13 → 14 |
| All | Three voices | 5/12 | 415 → 293 | 44 → 40 |

**The warning survived.** Both arms had ten native passes, the same click
warning and a separate cadence warning. On the affected 7.04 s Vivian
recording, 348 → 251 samples hit the limiter (21 → 17 clusters). Just
85 samples would warn. On a palatal take two clusters split, raising
the count from 12 to 14 with no new limited positions. On all five
changed takes the total squared difference from the original decoder
floats increased, including one take that needed no limiting.

**No extra recognition errors observed.** The two ASRs returned identical
normalized text across arms for every pair, retaining 2 and 11 edits
respectively over 288 reference units. Both broad phone sequences were
unchanged, including the alignments at 308 expected sibilant and
affricate component positions per recognizer. Only 123 of these positions
were in changed recordings. The retroflex passage retained all three
offline phone warnings. Neither that passage nor Uncle Fu exercised
the filter. The broad reference does not reliably distinguish retroflex
from alveolar sibilants. These comparisons cannot establish correct
pronunciation, lexical tone, naturalness or audible improvement.

Median pitch shifted by at most 0.136 Hz. Across 3,692 shared pitch
frames the largest difference was 10.48 cents. Loudness changed by
less than 0.072 LU and speaker cosine distance stayed below 0.000206.
The largest loss above 4 kHz at an original cluster was 0.941 dB.
Seven marked recordings were bit-identical across arms.

**Detector limits.** All 415 original interventions were in the offline
loud unvoiced mask. At the largest correction or step per recording,
neither detector located any of the 24 spikes inserted before processing
in either arm, even though all survived limiting. On the normalized
marked files the impulse check caught 7/12 strong spikes and no weaker
ones at these sites. The click detector caught none. Both caught all
silence controls. No paired detection was lost across the 144 challenges
including voiced and silence controls. A clean offline signal report
cannot clear these warnings.

All eight evaluators completed in `quality-screen-20261218-102749-a90a`
and `quality-screen-20261218-102842-0949`. Both gates returned 4
(`NOT_ASSESSED`). Of 84 decisions per arm, 48 lacked qualified boundaries.
Two pause excerpts fell below the minimum length. Both recognizers labeled
all recordings Chinese. One language confidence warning cleared on the
filtered arm. See `build/private/qc/zh-panel-dec18-01/RESUME.md` for
private replay and receipts.

### December 18, 2026 · Chinese click warning reproduced and a private remedy tested

**Hold the product change.** A mild reduction of high frequencies in
loud consonants passed the two-seed diagnostic. Keep the default FP16
cache, output, limiter, QC and promotion rules unchanged. The original
Chinese warning still blocks acceptance of that language record.
The independent panel above supersedes this two-seed pilot for the
decision on streaming work.

**Reproduction.** At `d1308756` the optimized Mac CLI reproduced
`custom-zh-pinned` from `39719393`. Both controls and both FP32 candidates
repeated exactly within their own arms. The native trace
(`mac-core-20261218-050436-fRyKTQnp`) matched all four marked control
recordings. Fixed-code replay (`mac-core-20261218-050658-5y3eo95l`)
reproduced the decoder floats within each precision across repeats.
The default decoder also reproduced the pre-mark PCM16 exactly.
Changing chunk schedules preserved the default floats. Full precision
left all limited-sample counts unchanged. Reject it as a remedy.

**Attribution.** On the warning seed the nearest of 127 constrained
samples was 17.04 ms from a decoder boundary. All were in loud unvoiced
frames excluded by the offline click detector. None of 15 clusters
started at low energy. In 20 ms windows around their centers, median
power above 4 kHz was 90.8% of total power. Both acoustic recognizers
placed a sibilant within 40 ms of ten centers. None of 455 nonzero
joint time shifts matched that count. This supports a speech-related
source. It cannot establish that the limiter is inaudible.

**Intervention.** At `9f8fc01a`, `mac-core-20261218-051420-xcQRfexs`
applied a test-only upper-band reduction of at most 1 dB to the same
verified decoder samples. Both marked candidates repeated exactly.
An independent implementation matched all 372,480 pre-mark samples
across both distinct outputs. Native Fast QC passed both candidates.

| Measurement | Original seed | Independent seed |
| --- | ---: | ---: |
| Duration, unchanged | 9.12 s | 6.40 s |
| Limited samples, default → trial | 127 → 108 | 6 → 3 |
| Clusters, unchanged | 15 | 1 |
| Loudness change | −0.0095 LU | −0.0045 LU |
| Largest loss above 4 kHz at a cluster | 0.802 dB | 0.678 dB |
| Speaker cosine distance to own control | 0.000020 | 0.000011 |
| Shared pitch frames | 328 | 309 |
| Largest pitch difference on those frames | 1.53 cents or less | 1.25 cents or less |

On the first seed 110 limited samples would warn. All 15 clusters
remained. The peak limiter correction fell from 0.381 to 0.347 of full
scale. Total RMS difference from the unfiltered decoder increased
slightly on both seeds, from −52.69 to −52.50 dBFS and −67.59 to
−66.39 dBFS. The filter changes consonants and has no proven audible
benefit. In the marked warning take, the offline click detector missed
all 15 strong injected spikes at the cluster centers. The separate
impulse check caught 12. Both missed all 15 weaker injections there.
The trial preserved detection on the same controls. This is a blind
spot even with the original audio.

**Accuracy and limits.** Both ASRs had zero edits over 27 normalized
units per take for all three arms. The two broad phone error rates
were unchanged within each seed (27.08% and 36.46%, then 26.04% and
33.33%). Median pitch was unchanged by the filter. One script, two
seeds and broad phone matching cannot establish pronunciation, tone,
naturalness, generalization or MLX parity.

All eight local evaluators completed for `quality-screen-20261218-100753-d54c`
(control), `quality-screen-20261218-100859-ec61` (FP32) and
`quality-screen-20261218-101604-22b9` (filtered). Each strict gate
returned 4 with eight of 14 decisions lacking qualified boundaries.
Signal and phone checks passed. Both recognizers identified Chinese
and script mismatch was zero. Keep the language warnings on all six
outputs. The minimum mismatch feature exceeded the Chinese reference
maximum of 0.000004 in each case. Local receipts, limitations and
replay are under `build/private/qc/zh-slew-dec18-01/RESUME.md`.

### December 18, 2026 · Mac qualification and a Chinese warning

**The investigation above used the original seed, model and Fast QC limits.** Use the
[click investigation](reference/voice-controls.md#resolve-conflicting-click-and-pause-reports)
to check whether an exact decoder replay matches the delivered recording,
then locate the limited samples against speech and decoder boundaries.
If the replay does not match, stop attribution there. Leave Korean
reading progress and internal pauses open at 300 units. A short control
cannot clear those risks. No new model, threshold, release or device run.

**Local checks on `39719393`.** The promotion contract, 4.0.0 notes and
version facts agreed on the unpublished candidate (build 37). Commit
lint allows only main in this checkout. The non-UI Mac check
`release-readiness-20261218-045138` passed project inputs, app build,
deterministic tests and crash delta. Python passed 4,015 tests with
one skip. The core suite reported 2,097 tests with eight skips and the
runtime suite ran 32, with no failures. The optimized CLI passed its
version and memory policy checks. This Mac used Xcode 27.3 and Swift
6.4.4. CI pins 27.2 and 6.4.2. No toolchain exception was granted.

**Scope.** Classifying the committed changes since `v3.2.1` selected
[seven Mac lanes](reference/quality-promotion.md#capture-after-the-candidate-is-frozen).
Six historical 4.0 records passed record, lane and required take
coverage checks. All six belong to other commits. None had a recorded
compatible trend baseline. Counts refer to the historical runs only.

| Check | Run suffix | Evidence and remaining gap |
| --- | --- | --- |
| UI generation | `b34627be` | 29 takes. Schedule first in the attended UI window. |
| UI performance | `c1e2a145` | 12 scenarios. Repeat on the exact candidate. |
| Engine | `79535b18` | Six focused takes. The source has changed. |
| Delivery | `fc2b6a5e` | Five takes. The required paired metric was present. |
| Retained memory | `f2a59e3d` | 11 takes. Later private run `11e93d6d` also passed on earlier source. |
| Languages | `edc5cbef` | 23 takes. Two Chinese warning names disallowed. |
| Model download | — | No 4.0 managed lifecycle receipt. Obtain approval before downloading. |

The earlier language QC run `language-bench-20261210-194513-6818`
returned strict exit 4 on replay because its scoring identity is stale.
The Spanish cadence and written output warnings need explicit acceptance
if present in a promotion record. The Chinese `clicks` and
`instability-warn` cannot be accepted under the current contract.
There is no 4.0 tag, release evidence or promotion manifest to validate.
The last pushed CI result covers `6299ed25` only. Defer exact-source
measurement to the authorized candidate. Keep the separate Mac smoke,
attended review and signed CLI checks on the [release checklist](reference/macos-release-qa.md).

**Three local diagnostics.** Compared the two warning cells and a short
Korean control against the two saved language runs. Verified the full
fixture plans apart from child IDs, fixed seeds, model integrity digests,
WAV receipts and Fast QC v10. Each fresh take delivered once. All three
repeated the December 10 Fast QC decisions and limited-sample counts.
The PCM differed, so no old recognition scores transfer. The stable and
development records have incompatible benchmark keys. These observations
do not establish a performance trend or isolate an engine change.

| Pinned Built-in | 3.2.1 limited samples | Current limited samples | Current clusters | Fast QC |
| --- | ---: | ---: | ---: | --- |
| Spanish | 0 | 0 | 0 | Cadence warning |
| Chinese | 0 | 127 | 15 | Instability warning |
| Korean | 0 | 8 | 1 | Pass |

On Chinese, 127 of 218,880 samples (0.0580%) exceeded the 0.05%
warning fraction. No cluster started at low energy. Offline waveform
checks found no clicks, impulses or cuts on the nine marked WAVs.
The largest step in the new Chinese WAV fell inside the offline
detector's loud unvoiced mask. The marked waveform cannot identify
the original constrained samples. Audibility remains unknown.
Private replay instructions are in
`build/private/qc/mac-qualification-39719393-01/RESUME.md`.

### December 18, 2026 · Reject the 150-unit Korean trial

**Keep the 300-unit default, Fast QC and model weights unchanged.**
The shorter limit cost a delivery and increased both recognizers'
edit counts on the other seed. It did not demonstrate recovery of the
seven missing-speech alerts. Keep automatic replacement off. For
`R400-09`, compare the unchanged Mac candidate with the remaining
qualification requirements. Keep Korean short readings and long
pauses open as risks. There was no wireless test or release.

**Checkpoint.** Pushed four commits through `6299ed25`.
[CI required passed](https://github.com/PowerBeef/Vocello/actions/runs/50264672773).
The contract, dependency graph and Linux test jobs passed. Routing
skipped the Mac, iOS and website jobs. GitHub again reported dependency
alert 12, tracked under `BKL-104`. This CI result covers the pushed
checkpoint only.

**Design.** Registered [`korean-paced`](../config/quality-screens.json)
at `4b02ed80` before generation. Used the sole complete pair in
`dec18-ko-validate-02`, requests 2 and 3, with the same optimized
Mac CLI, Sohee, Expressive variation, 20 sentences and project seeds.
Both 300-unit controls twice reproduced the saved PCM exactly. The
150-unit limit changed the split from 11 + 9 sentences to four groups
of five, changing segment seeds and joins. The delivered candidate
repeated exactly. All delivered assemblies verified sample by sample.

**Request 3 was refused.** Section 2 had seven pauses at least
1.2 seconds long against four expected, triggering the excess-pause
rule. Section 4 had a 3.117 s internal gap and a slow-rate warning.
The two nonfailed sections cannot establish a complete reading.
Retained the refusal without a retry. No score was assigned to it.

**Request 2 delivered with warnings in all four sections.** The two
recognizers found no sentence alerts on either version. Their edit
counts include substitutions, deletions and insertions over 510
normalized text units. The registered rule allowed no increase on
this control, even within the much larger between-seed differences
of 172 and 162 edits.

| Request 2 | 300 units | 150 units |
| --- | ---: | ---: |
| Duration | 130.14 s | 135.48 s |
| Recognizer A / B edits | 19 / 26 | 23 / 29 |
| Longest interior quiet interval | 2.38 s | 2.20 s |
| Intervals of at least 1.5 s | 8 | 7 |
| Share of time in those intervals | 10.68% | 9.34% |
| Fifth percentile of four-second speaker similarity | 0.743 | 0.773 |
| Median pitch on agreeing frames | 221.5 Hz | 223.5 Hz |

Quiet intervals use 20 ms bins below −50 dBFS on complete audio.
None of the long intervals crossed a planned join. Fast QC uses
separate section measurements. The candidate's whole-recording speaker
distance to request 2 was 0.04444, just inside the 0.04452 distance
between the controls. Those controls differ in spoken content. The
voice checks on one delivery cannot establish perceived voice quality.

**Stop here for this policy.** All five requested evaluators completed
on `quality-screen-20261218-092923-12ea`. The scoring identity matched.
The strict gate returned 2 with incomplete coverage and a missing
phoneme input. This focused screen used two word recognizers, two
pitch trackers and a speaker model. Keep the signal warning. No
expanded testing or adoption follows. Local replay instructions and
receipts are in `build/private/qc/ko-paced-dec18-01/RESUME.md`.

### December 18, 2026 · Short Korean reading, silence refusals and omission review

**Keep the engine, 300-unit setting and Fast QC thresholds unchanged.**
The short reading lost progress before a high-probability stop.
The silence failures arose within generated sections before joining.
Use the [per-section report](reference/voice-controls.md#check-new-korean-projects-across-seeds)
for review. Keep automatic replacement off. The subsequent controlled
experiment above tested both wording and delivery. Any change to samples
requires a registered screen and self-test first. `R400-09` remains
open. No device or release qualification follows from this study.

**First sections at `cbe23bf1`.** The [retained trace](reference/voice-controls.md#trace-the-repeated-korean-section-ending)
reproduced all four marked recordings exactly. The decoder reproduced
all four float sequences. The independent computation met its numerical
limits and reproduced 3,345 sampled decisions including four stops.
Both seeds for the same script received 278 target tokens. Padding
began on step 279 for both. Counts below use the five fixed attention
heads on the recorded histories. They measure model attention, not
audibility.

| Draw 2 request | Audio frames | Visits to sentences 5–11 | First sustained 90% crossing | Final stop probability |
| --- | ---: | ---: | ---: | ---: |
| 4, comparison | 1,017 | 660 | 924 | >99.99% |
| 7, comparison | 1,090 | 745 | 966 | >99.99% |
| 2, longer seed | 912 | 589 | 825 | >99.99% |
| 3, shorter seed | 322 | 0 | None | 94.53% |

The short reading never reached a sustained halfway crossing. With
one or nine heads it recorded zero or three visits to sentences 5–11,
versus 582 or 591 for the longer reading. This agrees with the word
and phone alerts below. Input truncation and assembly loss do not
explain the difference. The trace does not establish why progress
stopped or that forcing more frames would recover the words.

**Silence refusals.** The 32 original section records covered 16
same-text pairs. Pair by normalized text digest, streaming mode, speaker
and model within each draw. This comparison needs no assumed project
position for refusals without a plan. All 11 failed sections had a
single dropout flag and met the 2,000 ms long-content failure threshold.
Five streamed and six did not. Eight had one qualifying gap and three
had two. The longest gaps started between 18% and 88% of the way
through the sections. These were internal pauses, separate from the
planned join. No rejected recording was regenerated.

One section text failed twice, nine failed on one seed and six on
neither. In the nine split pairs, the median paired increase in the
longest gap was 743 ms. Removing each recording's longest gap from
both recorded interior silence and total duration still left a larger
silence fraction on the failed side in seven pairs. The median paired
difference was 9.56 percentage points. The records suggest broader
pacing variation. They cannot locate missing speech inside rejected
audio or distinguish intentional pauses from synthesis errors.

**Review coverage.** The new view identified all ten known alerts
across three sections in the two fresh draws, including both missed
endings. On the December 16 study, 15 of 17 alerts had overlapping
evidence and two remained word alerts. The original replacement rule
and whole-file errors stand. These are replays of known cases.
Sensitivity to real omissions and the false alarm rate remain unknown.
See the private replay notes in
`build/private/qc/ko-checkpoint-dec18-01/diagnosis/`.

### December 18, 2026 · Korean long-form selection across seeds

**Keep 300 units and leave automatic replacement off.** The
[selection rule](reference/voice-controls.md#check-new-korean-projects-across-seeds)
covered seven of ten sentence alerts but only one of three affected
sections. It missed both second-section endings. The fresh draws tested
selection only. No model, generation setting or Fast QC threshold changed.

The subsequent study above investigated the short first section in
the only complete pair and the silence refusals. Keep voice and pause
comparisons on matched wording. Choose a Mac candidate before expanding
to wireless checks. Nine of ten milestones are complete. `R400-09`
remains in flight. Keep 3.2.1 public and 4.0.0 build 37 unpublished.

**What ran.** Two draws each used 80 new Korean sentences in four
Built-in Sohee projects with two fixed seeds per script. The first draw
had no complete pair, so the second used new text and the same seed
schedule. At `6ed868c8` new draws also exclude prior planned sentences
when both recordings were refused. The optimized CLI digest matched
across draws. No refusals were retried. This Mac ran Xcode 27.3.
CI pins 27.2.

| Session and render commit | Delivered | Whole files over 120 s | Selected first sections | Joined alerts covered |
| --- | ---: | ---: | ---: | ---: |
| `dec18-ko-validate-01` · `8dcafb56` | 3/8 | 3 | 0 | 0/1 |
| `dec18-ko-validate-02` · `6ed868c8` | 4/8 | 2 | 1 | 7/9 |

**Refusals.** Nine of 16 requests failed Fast QC. Of 32 recorded
section outcomes, 11 failed with internal silence of 2.102–2.795 s,
17 warned and four passed. Two scripts had no deliveries and five had
one. No plan template was available to bind the four requests for the
two fully refused scripts. Only 20 of 160 source sentences could be
compared across seeds. Keep the 140 unpaired positions out of the
repeatability counts.

**The complete pair.** In draw 2, requests 2 and 3 (zero-based) had
the same section boundaries and a 300 ms planned pause. Both reached
end of sequence. The shorter first section passed written Fast QC.
On that seed both recognizers flagged sentences 5–11 in the full
recording and in the isolated section. No sentence alerted on the
other seed. The table uses the assembled section ranges without the
planned pause and counts normalized text units missed by both recognizers
in isolation.

| Request | First section | Unmatched in first | Second section | Unmatched in second |
| --- | ---: | ---: | ---: | ---: |
| 2 | 72.81 s | 10/274 | 57.03 s | 3/236 |
| 3 | 25.60 s | 172/274 | 58.58 s | 2/236 |

The full-file word detector warned on request 3. The lower of the
two recognizers' insertion and deletion rates was 39.9% there and
5.1% on request 2. The detector passed the two
recordings with second-section alerts, draw 1 request 5 (sentence 20)
and draw 2 request 4 (sentences 19–20). The cutoff detector warned on
both. The nearest speech-supported speaker windows were 0.10–0.89 s
from the pause across the pair. Word coverage differed substantially,
so voice continuity and perceived pacing remain unresolved.

**Evidence limits.** All ten alerts had agreement in both word views,
both phone placement checks and the 50% subset comparison. Across
the ten sentences, 243/258 units were unmatched across all four word
alignments. These views share recognizers. In 42 controls with absent
text added only to the expected script, both word views flagged all
42 and the phone comparison supported 40. This tests sensitivity only.
The [review order](reference/voice-controls.md#prioritize-korean-sections-for-inspection)
put the three affected sections first among 14 by requested units per
second. Keep this as a review aid. Neither omission truth nor human
acceptability was assessed.

**Replay.** Both `locate` results matched `compare` at `6ed868c8` using
`dec16-fleurs-01`. The original `dec16-ko-fresh-01` replay selected
requests 2, 4, 6 and 7 and preserved refusal 0. For
`korean-projects-20261218-080740-ccc4` and
`korean-projects-20261218-082658-b58c`, the scoring identities were
current. Both whole-file gates returned 2 with incomplete coverage.
Only the second phone recognizer failed, on the five files above 120 s.
Keep the uncalibrated pause decisions and all warnings. The private
replay notes are in `build/private/qc/ko-checkpoint-dec18-01/RESUME.md`.

### December 17, 2026 · Implementation checkpoint through `84775be3`

**Nine of ten milestones are complete.** `R400-09`
remains in flight. The long-form continuity advisory now checks both
edges of a pause. The supervised and preference studies ended with
unchanged weights. The 30 diagnostic reference pairs span all ten
languages. They do not qualify Clone fidelity or establish MLX parity.

The December 18 study above followed up on Korean long-form selection.
Physical device, memory pressure, sustained energy, independent audio QC,
purchase and restore checks remain open. Keep 3.2.1 public and 4.0.0
build 37 unpublished.

### December 17, 2026 · Fresh Japanese results and preference decision

**Stop the current preference experiment. Keep all three deployed
models unchanged.** [Fresh Japanese tests](reference/qwen3-japanese-follow-up.md)
at `acfd5d94` completed in 335 seconds. Neither predicted change met
the recurrence rule. Nine of 32 primary challenges supported the
expected reading and 23 remained unresolved. Four new Built-in pairs
bring diagnostic coverage to 30/90 voice and language combinations
across all ten languages. The verifiers still agreed on the same
rival in 5/36 target-absent trials. No Clone quality claim follows.

`dec17-ja-fresh-01` replayed exactly. Six repeats matched PCM.
Both gates returned 4. The post hoc audit at `949d3461` found one
second-take wording gain in 16 pairs. No larger draw, training,
product change or release is justified.

### December 17, 2026 · Japanese enrollment diagnosis

**Keep the 26 candidates and hold training.** The [Japanese check](reference/qwen3-preference-pilot.md#japanese-enrollment-diagnosis)
at `047c02b0` reproduced `dec17-pref-japanese-01` from the register
panel, with strict gate 4. All nine voices had an edit at the same
position. A spelling change explained both transcripts for two voices.
For two others, both ASRs and both phone models favored a different
reading. One likely lost a syllable and one changed a word. Five
remain disputed. No scores or product behavior changed.

The fresh study above used separate texts and retained the original
exclusions.

### December 17, 2026 · Wording, pronunciation, pace and enrollment

**Keep training on hold.** Both [follow-up studies](reference/qwen3-preference-pilot.md#follow-up-on-the-four-limitations)
replayed exactly. At `c53fd207`, `dec17-pref-follow-01` found local
support in 100/108 Italian and 77/87 Portuguese recordings but four
preferences for shortened scripts. The Portuguese phoneme comparisons
were mixed. Only three of seven slow-rate warnings showed clear
evidence of requested pacing. Preserve all warnings and exclusions.
No two Voice Design readings qualified as a reference pair.

At `b00263bb`, `dec17-pref-gallery-01` retained 26 Built-in candidate
pairs across nine languages after two more texts per identity.
The Japanese second script was checked above. The private candidate
list is for diagnostics only.
It does not prove Clone quality. No new draws, device work or release.

### December 17, 2026 · Two-seed preference pilot

**Hold training and keep all three weights unchanged.** The
[phase 1 and 2 results](reference/qwen3-preference-pilot.md) cover
the controls at `62d896c7` and the Mac pilot at `1480cfbb`.
`dec17-pref-controls-01` found zero reversals but no positive Italian
control and just one in Portuguese. In `dec17-pref-01`, 65/120 groups
had two usable takes. A second recognizer supported three wording
recoveries. One had worse phonetic error. Only 7/20 synthetic reference
pairs qualified. All 23 available repeats matched. Both replays matched.
The four-seed expansion stopped and release gates remain unassessed.

Keep this panel evaluation-only. See the follow-up above before any
new draws.

### December 17, 2026 · Preference optimization and synthetic teachers

**Keep current weights.** The [research report](reference/qwen3-preference-research.md)
assesses all 30 mode and language combinations. At `9d5ec762`,
`preference-dec17-01` found two groups with different seeds for the
same request within seven retained studies covering 1,643 attempts.
Both were Korean Design references. The 620-request study had none.
The three original stage gates remain unassessed. No evaluation data
may enter training.

### December 17, 2026 · Decide whether to fine-tune Qwen3

**Closed with current data. Keep the deployed weights.** The
[source review](reference/qwen3-fine-tuning-decision.md#obstacles-to-resolve-in-order)
at `929dcfb3` verified eligible training supply for **0 of 90** Built-in
voice and language combinations. The private inventory and decision
`dec17-supply-01` distinguish unknown availability from verified counts.
The [implementation procedure](reference/qwen3-fine-tuning-implementation.md#12-record-the-decision-and-stop)
ended at step 1 and recorded the decision in step 12. Steps 2–11
did not run. No training, draws, spending or model comparisons occurred.
The effect on quality remains unknown.

Reopen only with documented identity matching and permission for the
training and derivative use across all nine voices and ten languages.
Verify the inventory again before step 2. The Chinese evaluation pool
still needs 11 independent scripts. Preserve all 144 reserved texts.
Keep Voice Design and Clone decisions separate.

The [fresh Korean selection check](reference/voice-controls.md#check-new-korean-projects-across-seeds)
remains independent. No training, spend, iPhone use or release follows
from the roadmap. Keep 4.0.0 build 37 unpublished.

### December 17, 2026 · Korean clicks, pauses and the long-form advisory

**Keep the original takes, FP16 decoder cache and 300-unit default.**
The [warning analysis](reference/voice-controls.md#resolve-conflicting-click-and-pause-reports)
found a measurement bug at joins and a separate limitation in detecting
spikes during loud consonants. Audibility remains unassessed. No synthesis
policy, scoring threshold, watermark, device eligibility or release changed.

**Join fix.** A separate waveform check marked two of the 12 new
internal pauses on the alternates. Both coincided with planned 300 ms
silence. No abrupt cut was flagged in any of the 16 source parts.
Checking the boundaries revealed that the advisory missed the step
into silence. In a controlled test it reported 1,250 PCM16
units and missed a 15,000-unit step into silence. The same failure occurred
with alignment padding alone. At `be718fab` (`BKL-105`), assembly algorithm
v4 checks both edges and preserves the 4,096-unit advisory threshold.
The independent WAV check covers both directions and direct joins.
At the same commit, `dec17-join-both-01` rebuilt all 16 original and
crossed combinations of four pairs. Every one of the 47,415,388 PCM
samples matched. Only the WAV creation times differed. Frame maps,
gains, fades and Fast QC outcomes matched (14 warnings, two passes).
The maximum rose on 15 joins. The largest was 412, so no continuity
advisory changed. The combinations share recordings.

**Request 2, second short part.** Fast QC constrained 177 of 351,360
samples (0.0504%, just over the 0.05% warning). All ten clusters were
in loud unvoiced frames. None began at low energy. The nearest limited
sample was 42 ms from a decoder boundary and over 370 ms from a join.
At all ten centers, over 97% of the power in a 20 ms window on the
marked part was above 4 kHz. Both phone recognizers placed a sibilant
within 40 ms of nine centers. Shifting all centers together around
the clip in 20 ms steps matched that count or better on one of 731
nonzero shifts. This exploratory check supports a speech-related cause.
The limiter changed individual samples by up to 0.27 of full scale.

Each intervention replaced one sample on a separate copy normalized
to a peak of 0.5. Hits had to fall within 5 ms of the opposite-sign
spike. Neither check fired on the gain-only controls. The trials
share clips and measure sensitivity at the selected locations.
Zero detected spikes cannot clear the original click warning.

| Location, 10 trials each | Offline clicks at 0.95 / 0.25 | Impulses at 0.95 / 0.25 |
| --- | ---: | ---: |
| Cluster centers on 2 | 0 / 0 | 2 / 0 |
| Voiced frames on 2 | 5 / 8 | 10 / 10 |
| Quiet interval on 6 | 10 / 10 | 10 / 10 |

**Requests 6 and 7, first short part.** Both alternates have a long
quiet interval after sentence two, inside the generated part. Both
recognizers matched the two normalized units on each side. Neither
phone track placed a phone in the interior after excluding 100 ms
at both edges. These observations cannot verify pronunciation.

| Reading | Fast QC longest run before marking | Acoustic break in rejoined section | Longest run below 0.0005 within that break |
| --- | ---: | ---: | ---: |
| 6 | 1.847 s | 1.915 s | 0.933 s |
| 7 | 0.845 s | 3.145 s | 0.040 s |

Fast QC uses 0.001. On 6 the offline maximum went from 1.660 s
before marking to 1.574 s after marking, 1.118 s after 1.25× gain
and 0.933 s after a further 1.143× gain. The acoustic break changed
by only 10 ms. On 7, low-level energy repeatedly crossed the offline
floor. Its section maximum of 0.321 s occurred elsewhere. The original
readings give weaker timing anchors, with little overlap on 6 and
wording differences near the cut on 7. Keep the pacing concern open.

**Reproduction.** At `cf543c2e`, the four native traces in
`dec16-edges-01` matched the original marked PCM exactly. Replaying the
same codes with alternate chunking gave identical decoder floats.
`dec17-ko-warn-01` reproduced the limited PCM. With FP32 decoder weights
the mirror reported 178 limited samples on 2, the same ten clusters and
the same flag families on all four. Reapplying both gains reproduced
all 1,691,208 compared interior samples. The local replay instructions
are in `build/private/qc/ko-warning-dec16-01/RESUME.md`. Keep both
project gate errors and both unassessed section gates below.

The December 18 study above tested selection on fresh texts at
300 units and retained all refusals and second-section alerts.

### December 16, 2026 · Last push to main

Pushed the 12 commits from
`77043be5` through `fcc531e9`.
[CI required passed](https://github.com/PowerBeef/Vocello/actions/runs/49949957018)
on `fcc531e9`. Repository contracts and Linux product and tooling tests
passed. Routing skipped the separate research step and the Mac, iOS and
website jobs. The push included no net change to the production engine.
GitHub also reported a dependency alert, tracked separately in `BKL-104`.
Keep `R400-09` in qualification.

### December 16, 2026 · Selective Korean repair on the Mac

**Keep the original recordings and the 300-unit default.** The
[selective trial](reference/voice-controls.md#check-selective-korean-replacement)
at `5e15e17b` tested only first sections that had consecutive alerts
in both recognition contexts. Both target seeds met the registered
wording rule before the follow-ups. All four original and replacement
readings repeated with identical PCM within each condition. An initial
driver error sent the full text for request 6. The input digest check
rejected it. Retain that attempt separately from the corrected trial.

| Requests | Joined alerts, original → alternate | Recognizer A error | Recognizer B error |
| --- | ---: | ---: | ---: |
| 6 and 7, same script | 10 → 0 | 28.74% → 4.60% | 28.54% → 5.08% |
| 2 and 4, two more scripts | 5 → 0 | 17.66% → 4.83% | 16.80% → 4.25% |
| All four, 80 sentences | 15 → 0 | 23.22% → 4.71% | 22.69% → 4.66% |

Errors pool substitutions, deletions and insertions over 2,080
normalized units. The 15 alerts also cleared on isolated first
sections. These are known development cases. Refusal 0 stands. Leave
1, 3 and 5 unchanged, including two second-section alerts on 5.
The rule selected first sections covering only 9 of 17 joined alerts
on a separate 21-recording replay. Those counts measure selection
coverage against the existing recognizers.

**What changed.** Each replacement read 11 sentences in four parts.
Both optimized Mac rejoin tests passed. All four original joins
reproduced. Each alternate retained the original second section's
samples after the leading trim and fade. Trim moved by up to 201 frames
(8.4 ms). Isolated suffix edit counts changed by up to two despite
identical interior speech. Native Fast QC returned three warnings
and one pass in both conditions. The isolated replacement for 6 had
a new 0.93 s near-silence warning inside the first part. The longer
1.42 s gap in the unchanged ending dominated the whole-file check.

**Voice and pacing.** Speaker distance across the join fell on 6, 7
and 2. On 4 it rose from 0.330 to 0.338. The fifth percentile of
four-second similarity to the whole take fell on 7 and 4. Median
pitch on supported frames of the first section shifted by up to
1.7 semitones on 2. Because the readings cover different amounts
of speech, neither timing nor pitch differences prove degradation.
Fast QC also flagged clicks in the second short part on 2. Both
repeats had ten events, none low energy. The offline spike detector
found zero clusters on the same PCM. Leave audibility unresolved.

**Evidence.** Retain `dec16-repair-target-01` and
`dec16-repair-follow-01`. Both project gates returned 2. All four
alternate files exceeded the second phone recognizer's 120 s cap.
Both section gates returned 4 with warnings. No human listening,
engine parity, cross-language gain or release qualification follows.

The December 17 replay above follows up on these warnings.
Public 3.2.1 and unpublished 4.0.0 build 37 are unchanged.

### December 16, 2026 · Shorter Korean sections helped two endings but failed the wider test

**Keep the 300-unit default.** The Mac trial at `ccec55b9` used the
[registered Korean comparison](../config/quality-screens.json) on the
eight requests from `dec16-ko-fresh-01`. The 100-unit setting split
20 sentences into seven sections instead of two. Project seeds stayed
fixed. New boundaries changed segment seeds, joins and batch grouping.
Both settings reproduced their own target audio byte for byte on repeat.

| Paired deliveries | Sentence alerts | Recognizer A error | Recognizer B error |
| --- | ---: | ---: | ---: |
| Target 6 and 7, default → short | 10 → 0 of 40 | 28.74% → 5.46% | 28.54% → 4.79% |
| All five pairs, including the target | 12 → 0 of 100 | 15.91% → 5.82% | 15.41% → 4.89% |

Rates pool edits over 1,044 and 2,596 normalized text units respectively.
The target gains exceeded the default differences between seeds. The
two versions each delivered six of seven attempted requests. Short
sections recovered refusal 0 but lost delivery 2 to a 2.209 s interior
silence in its fourth section. The stop rule left request 4 untried at
100. On delivery 1 both recognizers got worse despite zero alerts.
Never discard a refusal or count it as a text match.

**Check the tradeoff.** Target durations rose from 106 and 117 seconds
to 128 and 144. Interior pauses increased from 42 to 77 in total. On
delivery 7 the fifth percentile of four-second speaker similarity to
its own whole recording fell from 0.754 to 0.615. Assembly checks passed.
The three focused gates returned 2 for incomplete scoring. Both target
files exceeded the second phone recognizer's 120 s limit. Keep the
`dec16-compact-01` whole-file error (exit 2). The separate
`dec16-compact-01-bounds` check covered all 12 joins with both phone
recognizers. Its result is diagnostic only. Naturalness, speaker
continuity and pronunciation remain unqualified.

**Cause.** On the same two requests the verified 3.2.1 MLX CLI refused
one and flagged sentences 9–11 on the other. Sampling differs between
engines. [Replaying the BF16 parent](reference/qwen3-tts-guide.md#what-shorter-korean-sections-changed)
on fixed Metal histories did not recover late attention. Neither test
establishes engine parity or a need for training.

This result led to the selective trial above. The full-project
100-unit experiment remains closed.

### December 16, 2026 · Korean reading progress, Japanese Design and French Clone

The eight pending commits were pushed through `77043be5`.
[CI required passed](https://github.com/PowerBeef/Vocello/actions/runs/49916729145),
including both Mac jobs. Website and iOS jobs were skipped by routing.
This supersedes the previous push's infrastructure failure. Public
3.2.1 and unpublished 4.0.0 build 37 are unchanged.

**Korean endings.** [Replaying four first sections](reference/voice-controls.md#trace-the-repeated-korean-section-ending)
at `a033f211` reproduced each waveform, every decoder float under the
original chunk schedule and all 2,991 leading-code draws including the
four stops. Both affected takes had received all 309 target tokens
before stopping. The five-head readout spent zero and two frames on
sentences 8–11, compared with 354 and 450 in the two other 11-sentence
sections. The filtered stop probabilities were 0.48% and 93.71% on the
affected pair, 1.63% and nearly 100% on the comparisons. Stop probability
alone would not separate them. This supports investigating lost reading
progress before the join, without certifying what listeners heard.

Use [the section order](reference/voice-controls.md#prioritize-korean-sections-for-inspection)
for a short initial review. The first four sections covered 15/17 alerts
on the newer set but only 10/17 on the older. The original whole-file
errors still stand. Keep every section, seed and refusal.

**Japanese Voice Design.** [The language-label comparison](reference/voice-controls.md#test-the-language-label-in-japanese-voice-design)
kept the same 12 scripts and two profiles. The first attempt stopped
after the alternate baseline refused one take. `ef123b90` retains the
refusal and limits speaker comparisons to the same texts. The new
collection at `0de4ef77` reproduced all 36 control outcomes, including
the refusal. Both word recognizers matched 4/12 original and 9/12
labelled readings at the first seed set. At the second, they matched
7/11 original deliveries and 9/12 labelled. Of the 11 paired deliveries,
exact matches rose from seven to eight. Mean bounded character error increased on one
recognizer for those pairs (2.02% to 3.01%). Neither set lost an exact
match among paired recordings.

On the 11 texts delivered in all conditions, adding the label at the
first seed set increased the median speaker distance over seed drift
by 0.0254 and 0.0881 on the two models, both above 0.020. Keep the
incomplete status. Do not automatically change voice briefs or claim
better pronunciation, accent or identity. Retain `dec16-design-cue-01`
and use `dec16-design-cue-02` for replay.

Two scripts, one per profile, missed an exact match in all four
conditions. For one, both public recordings and both Clone routes
matched exactly. Built-in and Design missed. For the other, both
public recordings matched the dictionary reading but neither matched
the written text exactly with both recognizers. All four synthetic
routes missed exact text. Distinguish a possible normalization issue
from a generation error before tuning either one.

**French Clone.** [Padding the reference](reference/voice-controls.md#test-the-pause-at-a-french-clone-reference-boundary)
at `0de4ef77` reproduced all 64 baseline outcomes. All 32 audio-only
controls were unchanged. All transcript-backed references gained six
or seven frames. With Korean references both recognizers agreed exactly
on 1/16 before and after. Large discrepancies fell from 11 to nine,
including one new case. Even the French-hinted recognizers agreed
exactly on just one. Median speaker scores changed by −0.0011 and
−0.0124. With French references exact matches rose from 12 to 13.
Keep the unpadded default. Replay `dec16-padding-01` with
`dec16-padding-check-01`.

The [delayed French target](reference/voice-controls.md#replay-the-delayed-french-clone-text)
at `3ed5b3f8` reproduced all 64 controls. The 32 audio-only takes
were identical. Of 32 transcript-backed requests, 29 were refused,
25 with the no-speech reason and four for other quality rejections.
Only 2/16 with Korean references and 1/16 with French references
delivered. The two recognizers lacked joint coverage on both
Korean-reference takes. Both needed edits on the French-reference
take. These three cannot establish a wording or speaker benefit.
The diagnostic was removed. Keep `dec16-deferred-01` and
`dec16-deferred-check-01` for replay.

**Language coverage.** The saved `dec16-voices-02` report replayed
all 30 combinations of ten languages and three modes. Among 620
requests, 611 generated audio, three were refused and six lacked a
reference. Both recognizers matched the normalized text on 307 of
the 611 deliveries. This describes the retained baseline. A new
candidate requires new takes. The ordinary voice-matrix gates for
the study runs returned 4 (`NOT_ASSESSED`) with complete execution
and zero runner errors. The Korean whole-file gate remains an error.
No listener verdict, MLX parity, training approval or release
qualification follows from these studies.

**Other open comparisons.** For Japanese, isolate the first
recurring Design miss against the two public controls and check the
second for alternate written forms. For French, inspect how the
model attends to reference and target text in the original prompt
before making another change. Keep both speaker checks. Avoid any
automatic fallback to audio-only Clone.

Require a successful focused comparison before regenerating all 30
language and mode combinations. Reserve the wireless iPhone window for
a candidate that passes the Mac comparisons. Keep the original models,
production generation, Fast QC, public links and device floor unchanged.

### December 16, 2026 · French, Japanese and Korean checks on fresh material

At this earlier checkpoint, `R400-09` was in qualification. Keep
4.0.0 build 37 unpublished. The [35-commit push](https://github.com/PowerBeef/Vocello/actions/runs/49886109007)
ended at `11920ea4`. **CI required failed.** Neither hosted Mac job
obtained a runner in 15 minutes. Both were cancelled before their first
step. The Linux checks passed. Local Mac checks cannot clear the GitHub
requirement. No rerun, tag or release.

The app, production engine, model weights and QC thresholds are unchanged.
The ordinary gates for three French and five Japanese runs returned 4
(`NOT_ASSESSED`) with complete execution and no runner failures. An exact
match requires both recognizers to reproduce the normalized text. A large
discrepancy means that each required at least half as many edits as the
number of words in French or characters in Japanese. Neither metric
establishes what a listener would hear.

- **French recognition fell with Korean reference transcripts.**
  With two synthetic Korean references on eight
  fresh French texts, [adding the transcript](reference/voice-controls.md#check-the-french-clone-wording-loss-on-new-text)
  reduced exact matches from 13/16 to 1/16. On the second seed set
  the count fell from 12 to two. With French references, the changes
  were 13 to 12 and 12 to 12. Both speaker scores improved on all 16
  Korean-reference pairs in the first comparison. Supplying a French
  hint to the recognizers reduced the 11 large discrepancies to four
  but left only one exact match.
- **The French change missed the speaker requirement.** At `19206e71`,
  a temporary Mac experiment changed how the model receives text and speech.
  All 64 input checks matched the planned comparison. With Korean
  references, the transcript route improved to 9/16 with zero large
  discrepancies. The primary median speaker similarity fell by 0.0792,
  beyond the 0.020 limit. WeSpeaker fell by 0.0298. Both fell on 11/16
  pairs. The diagnostic was removed at `2743d1c3`. Native files match
  the pushed source and the archived comparison reproduced after removal.
- **Japanese Voice Design had the fewest exact matches.**
  [Twelve new texts](reference/voice-controls.md#check-japanese-reading-length-on-other-sentences)
  had 24 public recordings and 48 synthetic takes. Exact matches were
  19/24 recorded, 9/12 Built-in, 4/12 Design, 10/12 audio-only Clone
  and 11/12 Clone with text. On the eight texts where both recordings
  matched, the synthetic counts were six, three, eight and eight. No fresh
  take exceeded both duration limits. The two public recordings per text
  included time outside the detected phone span. The median across
  text pairs was 2.59 seconds. Check span and level before inferring pace
  from file duration.
- **The Japanese timing change cost accuracy.** All 16 earlier Built-in probes and
  all 28 repeat waveforms reproduced. Two short scripts ran past six
  seconds, and two different ones did so after changing the seed. Moving
  text out of the initial prompt removed the two original overruns but
  lowered exact matches from nine to four on fresh scripts and caused
  four new large discrepancies on earlier probes. Keep full conditioning.
  On the 28.8-second outlier, 10.68 seconds were below −50 dBFS and
  another 10.80 seconds had neither phone track active. Fast QC warned
  but the written-file check passed. No outlier showed an extra complete
  reading, a shared repeated phrase or a spectral repeat above the saved
  boundary (0.82653 in `dec16-loops-01`). A missed repetition is still
  possible. Keep the complete files.
- **One of eight Korean attempts was refused.** The earlier run `9d33` reproduced 17
  sentence alerts on 424 positions in 21 deliveries. On [four new
  projects](reference/voice-controls.md#check-new-korean-projects-across-seeds)
  at `cb96bb0f`, two seeds per script produced seven deliveries and
  one refusal. Both sections of the refused attempt failed for dropouts.
  Every delivered project had two verified sections. Three sections
  passed written Fast QC and 11 had warnings. All 16 section records
  matched their requests and retained outcomes.
- **Preserve the full-file error.** Both word recognizers completed
  `korean-projects-20261216-212504-af5b`. The second phone recognizer
  returned `audio-too-long` on the three files above 120 seconds. The
  other four had complete phone tracks. The gate returned 2. Of 49
  required checks, 39 were complete and calibrated, three had partial
  phone inputs and seven pause checks lacked calibration. At `79d4cbd2`
  a local replay verified those three duration rejections against the
  WAVs and saved scores before inspecting shorter sections. No whole-file
  score was replaced. On the four shorter files, comparing section
  recognition against whole-file recognition required 245 edits over
  3,556 phone symbols on one model and 482 over 3,388 on the other.
  These differences measure sensitivity to context. Neither the
  seven joins nor the complete recordings gained a quality decision.
- **Korean sentence alerts recurred.** Across seven deliveries, the two
  word recognizers flagged 17/140 sentences in five projects. Sixteen
  also triggered in isolation. Fifteen were in the first section. The
  whole-file wording detector warned on only one of those five projects.
  The phone detector warned on all five. Four alerts fell in a section
  with a passing written Fast QC result.
- **The clearest case repeated on both seeds.** Sixty of 80 original
  positions had both readings. Four flagged twice, nine once and 47
  neither time. The last four sentences of the first section of the
  fourth project (8–11) triggered in both contexts on both seeds. All
  four phone tracks supported absence at the Korean limits and omission
  at the 50% subset cost. The sections ended with EOS. Inspect the
  section ending before attributing the problem to the join.
- **Keep this evidence exploratory.** Across all 140 positions, that
  combination of word and phone results occurred 15 times. The Korean
  placement limits indicated absence for 16/17 alerts and 1/123 other
  sentences. The generic limits suggested absence for 117/123 of those
  other sentences. In a separate control, an extra sentence was added to
  the expected text alone. Both word contexts flagged 42/42 insertions
  and all phone tracks agreed on 41/42. These controls share sections
  and models. They do not measure the rate of actual omissions.

**Follow-up.** The [newer comparison](#resume-now) examines the
repeated Korean ending, the Japanese Design wording gap and both
French speaker measures. These studies added no automatic retries,
trimming, fallback to audio-only Clone or changes to the hardware floor.
Register the
[comparison and self-test](reference/qc.md#paired-screens-for-a-change-that-alters-samples)
before changing samples. These optional Mac studies do not require an
iPhone. Reserve wireless testing for a source-bound candidate.

**Resume from saved audio.** The new local sessions are `dec16-fr-01`
and `dec16-fr-check-01`, `dec16-ja-fresh-01` and `dec16-ko-fresh-01`.
Keep their source sessions listed below. The Korean study also uses
the sibling folders ending in `-windows`, `-omissions`, `-subsets`,
`-fixed` and `-relative`. After checking workers and the host, use
the [French replay](reference/voice-controls.md#check-the-french-clone-wording-loss-on-new-text)
or just the affected comparison below. No build or generation is needed.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls ja-reading \
  --source voice-engineering-dec16-01 --controls dec16-prosodic-01 \
  --short dec16-short-01 --marked dec16-word-panel-01 \
  --session dec16-ja-fresh-01 --step compare --relative-time
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls ko-projects \
  --session dec16-ko-fresh-01 --step compare --phone-reference dec16-fleurs-01
```

Local replay took about 28 seconds each for French and Japanese and
43 seconds for the Korean comparison in this session. These are approximate
command times on this Mac, including verification. Reuse the saved evidence
to investigate the same audio. Generate fresh takes for any candidate.
Keep research separate from routine checks.

### December 16, 2026 · Optional Mac voice controls and Qwen3 preparation

`R400-09` stays in qualification. Public 3.2.1 is unchanged. Keep 4.0.0
build 37 unpublished. No new model, release decision, production inference
change or QC threshold follows from these studies. The results cannot
establish MLX parity, pronunciation in every language or listener preference.

- **Start with the evidence.** See [the short checks](reference/qc.md#choose-the-smallest-audio-check)
  and [the separate research guide](reference/voice-controls.md). Inspect
  missing inputs with `qc report --run RUN --inputs`. Of 114 absent pause
  excerpts, 109 had a gap below the excerpt length and five had no gap.
  Nineteen Mandarin warnings had both language labels correct. Preserve
  the warnings and unavailable measurements.
- **Korean long takes.** Both word recognizers flagged the same 17 of 424
  sentences on joined and isolated audio, in six of 21 projects. The
  bounded phone checks document section and seam behavior. Keep both earlier
  whole-file errors. The retained `9d33` gate still exits 2. Recheck only the relevant retained evidence.
- **Three modes.** The main Mac study attempted 620 requests across all
  30 language and mode combinations. It delivered 611 files with 502
  distinct PCM digests. Three refusals and six missing references remain.
  Both recognizers matched the intended wording on 307 deliveries and
  both had large discrepancies on 13. These are diagnostic counts.
  The Japanese extended reading remains open. Seven studies in total
  delivered 1,563 of 1,624 requests with 1,454 distinct waveforms.
  Adding a transcript increased speaker similarity in 31 of 34 Clone pairs,
  with five exact wording losses and one gain.
- **Measurement limits.** Fresh Japanese and Russian public controls
  supplement the original eight languages without updating calibration.
  On a separate eight-language speaker check, 275 of 279 recordings
  ranked the enrolled speaker first. Removing that speaker produced
  21 false accepts among 279 queries with eight alternatives.
  Requiring both speaker models to agree reduced this to 11 on those
  rivals. With equal development risk across all rival sets, agreement
  performed worse. Keep the second opinion diagnostic.
  Keep the accent, naturalness and subtle delivery questions open.
- **Korean references for French and Italian.** The [recording replication](reference/voice-controls.md#change-the-recording-of-the-same-korean-script)
  retained eight of twelve new recordings under the original reference
  rule. It delivered 96 distinct signals. Keep the 48 missing items. A
  transcript raised speaker similarity on 47 of 48 pairs. Agreement with
  both word recognizers changed from 22/24 to 1/24 in French and from
  16/24 to 11/24 in Italian. The targets reuse three scripts per
  language. Explicit language hints for recognition reduced large French
  discrepancies from ten to four. They restored no exact matches. The two
  phone models picked the target passage from eight choices on all 96
  deliveries. This does not certify the words a listener would hear.
- **Voice direction.** In a balanced high and low comparison, 12 of 53
  Built-in pairs with two exact readings moved down by at least one
  semitone instead. On Design, ordering the two requirements differently
  could change both the voice and delivery. Only four of 16 complete
  groups showed both effects consistently above the order effect.
  Keep pace, localized density, lexical tone, regional speech cues and
  voice identity separate.
- **Short diagnostic.** On `618716a4`, [rotation 1](reference/voice-controls.md#run-a-short-rotation)
  took 12 min 7 s for 115 requests on this Mac. The separate report
  replay took six seconds. It reproduced all 16 targeted large
  discrepancies and three refusals. The 108 comparable deliveries
  matched the corresponding original PCM. Four used different
  references. Keep `dec16-rotation-02` and its parents. The first
  planning attempt stopped before generation on an older CLI receipt.
  The mixture is intentionally biased toward prior problems. Keep
  the iPhone and release checks separate.
- **Save and reuse.** On `d102330a` the [isolated Mac app check](reference/macos-testing.md#explicit-xcuitest-lanes)
  generated a Design take, accepted the short-reference warning, saved
  it, relaunched and generated a different Clone take. The saved WAV
  matched byte for byte. The automatic reference transcript and both
  output transcripts matched their normalized scripts. This is one
  workflow check. Keep the earlier sheet-selection failure.
- **Marked words.** The [annotated study](reference/voice-controls.md#check-pitch-accent-and-stress-with-marked-natural-speech)
  added 909 Japanese and 598 English evaluation recordings. A method
  chosen on separate speakers and forms matched the marked alternative
  on 79.1% in Japanese and 83.9% in English, averaged over 12 and seven
  forms. English reached 89.0% on six forms when the query sentence
  differed from both examples. These are separate closed choices.
  With the query times hidden, both estimated boundaries fell within
  40 ms on 805/909 Japanese and 522/598 English clips. On the separate
  probe subset, the other speakers' votes matched 205/227 and 128/158
  labels, respectively. This uses a bank of known readings. The
  denominators include 10 ties and 12 unsupported English examples.
- **Generated words.** All 128 requests on `bcf33884` produced
  distinct audio. The automatic comparison preferred both intended
  readings in 28/32 English pairs. No Japanese pair met the transcript
  requirement for both sides. Treat every Japanese pair as unassessed.
  Two Built-in takes exceeded six seconds. At −50 dBFS one had
  8.96 s of activity in 13.76 s, the other 5.06 s under that level
  in 7.36 s. Neither supported a full double reading on both phone
  models. No automatic trimming.
- **Recognizers on the same text.** Ten speakers per language read the
  32 sentences. Both recognizers matched 152/160 English recordings
  and 101/160 Japanese recordings. On the same scripts with four synthetic
  paths, the counts were 62/64 and 14/64. Each recognizer returned the same text
  for both sides of 17/80 recorded Japanese contrasts. In those same
  17 contrasts, the acoustic comparison favored both marked readings.
  All six large Japanese discrepancies occurred on generated audio.
  None repeated on two public speakers for either side of its contrast.
  With the [dictionary comparison](reference/voice-controls.md#check-the-recognizers-on-the-same-natural-sentences)
  both Japanese transcripts matched the script in kana on 146/160
  recorded and 23/64 generated readings. This accounts for 45 of 59
  recorded discrepancies and nine of 50 generated ones. Seven of eight
  contrasts had identical kana for the two scripts. Keep the original
  results. Dictionary agreement cannot establish pitch accent.
- **Known omissions.** On 89 assembled sets, the joint alignment
  localized 87 two-passage deletions at the half-cost setting. The
  existing single-passage check localized one. That gain did not
  extend to substitution. Searching the entire sequence with two
  recognizers located 204 of 224 constructed replacements on separate
  public recordings.
  [Language-specific phone limits](reference/voice-controls.md#look-for-a-passage-anywhere-in-the-recording)
  improved exact identification of intact Korean groups from 0/23
  to 19/23 but hurt English, from 23/23 to 12/23. The same pattern
  appeared on assembled files (Korean 0/9 to 9/9, English 9/9 to 1/9).
  Keep both rule sets diagnostic.
  On the long Korean projects, all four tracks indicated absence on
  15/17 word alerts, disagreed on one and found support on one. On
  the other 407, none had unanimous absence and 26 had mixed evidence.
  This narrows the review list. It cannot prove an omission.
- **Qwen3.** The [reconstruction](reference/qwen3-tts-guide.md#reconstruct-the-unchanged-parent-before-testing-any-update)
  matched all three hybrid weight files byte for byte. The fixed
  Japanese and Korean histories reproduced the native FP32 control's
  11,236 draws. At other positions in those same 27 histories, storing
  the predictor's five value matrices at Q8 instead of Q4 brought top
  code disagreements with the BF16 parent from 840 to 738 of 1,620
  at a packed weight cost of 2.5 MiB per parent. This is a numerical
  comparison with no generation, speed or resident memory claim.
  Four 25-step synthetic exercises reproduced their original outputs.
  Two stopped at the requested point. Keeping separate FP16 factors
  preserved the intended activation changes more closely but recovered
  only one extra code on one exercise. No candidate was trained on
  speech, packed for distribution or installed in a product.

**Next on the Mac.** Replay only the affected control from this
[guide](reference/voice-controls.md#before-running-a-command). The
retained source name is `voice-engineering-dec16-01`. For example,
after checking the workers and the host, use the following to verify
the short study without a build or generation.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 \
  --source voice-engineering-dec16-01 --session dec16-rotation-02 --step report --stage voices
```

Keep the supporting sessions and their input recordings together.
The names below omit the common `dec16-` prefix.

| Follow-up | Retained sessions |
| --- | --- |
| Main, short and combined directions | `voices-02`, `short-01`, `register-01`, `combined-01`, `accents-01` |
| Source language, recordings and target alignment | `crossed-01`, `references-01`, `hinted-01`, `positions-01` |
| Public controls and placement | `fleurs-01`, `sounds-01`, `public-losses-01`, `passage-loss-01`, `relative-public-01`, `relative-joined-01` |
| Long Korean `9d33` | `ko-span-03`, `omissions-01`, `subsets-01`, `relative-korean-01` |
| Speaker and word measurements | `verifier-01`, `all-rivals-01`, `prosodic-01`, `abx-01`, `word-time-01`, `word-panel-01`, `word-text-01` |
| Reconstruction and numeric exercises | `export-01`, `native-a-01`, `native-d-01`, `sensitivity-01`, `options-01`, `teacher-02` through `05`, `factors-02` through `05` |

The [fresh comparisons](#resume-now) above extend this checkpoint.
No qualifying matched training corpus was
identified. See the [trial criteria](reference/qwen3-tts-guide.md#when-a-training-trial-is-worth-running).
Avoid further downloads, training or release actions without authorization.

### December 15, 2026 · Mac Clone peak reduced

At `4e10cee9`, the Mac releases idle AudioSeal weights before Clone
inference. Consecutive marks can still share the generator. The
[Mac comparison](reference/qwen3-tts-guide.md#mac-clone-memory-between-takes)
found median peak footprint of 320.2 MiB across five runs, down from
363.8 MiB across five controls. Kernel high water fell from 364.4 to
321.8 MiB. Warm first audio changed by 0.4 ms. Marking added 13.2 ms
and a warm take took 17.2 ms longer overall. Minor faults increased.
No iOS memory policy, weights, sampling or QC thresholds changed.

- All 55 final takes matched both `573f55b1` and `f1c0dff9`, with three
  distinct marked outputs. Six shorter comparisons matched 26 more
  takes on their respective routes. The 60 tokenizer requests and
  [marker lifetime test](reference/telemetry-and-benchmarking.md#mac-clone-watermark-memory)
  passed. Keep the process and heap evidence under
  `build/private/qc/clone-footprint-dec15-01`. No need to repeat the
  allocator trial or the experiment that evicted the marker after each file.
- **Integration.** [Push `f296d0c3`](https://github.com/PowerBeef/Vocello/actions/runs/49712219950)
  exposed two Linux tests that depended on directory order. The follow-up
  uses explicit fixtures and [runs the full host suite](reference/development-workflow.md#daily-loop)
  when a changed test file declares no class, including mixed edits.
  [CI required passed](https://github.com/PowerBeef/Vocello/actions/runs/49713914496)
  on `b8dc6823`. The macOS, iOS and website jobs were skipped.
  Later local commits need their own CI after an authorized push.
  Public 3.2.1 remains current. The 4.0.0 build 37 candidate is unpublished.
- **Next.** Keep `R400-09` in qualification. Arrange a [wireless window](reference/ios-device-testing.md#wireless-testing-and-benchmarking)
  to check process footprint on the paired iPhone. The Mac memory change is
  platform-specific. Keep the [designated hardware checks](reference/ios-device-testing.md#hardware-eligibility-for-the-lower-floor-experiment),
  pressure recovery and sustained energy separate. Independent audio evidence,
  purchase and restore after StoreKitTest cleanup, and [candidate verification](reference/quality-promotion.md)
  remain open. No tag, TestFlight build or release.

### December 15, 2026 · All seven Qwen3 checks complete on the Mac

The [CI run](https://github.com/PowerBeef/Vocello/actions/runs/49671142583)
on `8143e3b2` passed all required jobs. The website check was skipped.
The 19 approved storage removals left the active environments, native
builds and all five Qwen3 captures intact. Do not repeat the cleanup.

- **Japanese.** At `c5151026` the [reading replay](reference/testing-runbook.md#compare-reading-progress-to-stopping-decisions)
  took 35 s for positions 5 and 6, 116 s for all 27. It matched
  the earlier 351 sentence measurements across one, five and nine
  heads. [Extra voiced time](reference/qwen3-tts-guide.md#why-a-different-stop-rule-is-risky)
  occurs on both sides of the late crossing. No stop, split or sample
  change. Private summaries are under `build/private/qc/qwen3-priorities-dec15-01`.
- **Korean.** At `4f07ff86` the [paired probes](reference/qwen3-tts-guide.md#compare-the-sentence-visited-to-the-sentence-influencing-the-next-code)
  found short visits and weak responses with long visits. Keep these
  findings diagnostic. No language-wide repair, retry or reset.
- **Cache precision.** At `7867dc8e` the [feedback replay](reference/qwen3-tts-guide.md#how-long-residual-changes-affect-later-codes)
  matched the dense controls and found effects at 13 or more steps.
  Preserve FP16 KV and full history. No higher-precision quality claim.
- **French Clone.** At `38436ccc`, the [two-study report](reference/qc.md#compare-mode-and-recording-against-one-independent-speaker-sample)
  verified 14 shared attempts and 13 delivered PCM pairs. Neither
  intervention improved edits while preserving both speaker measures
  on the four selected French takes. Keep the enrollment policy.
- **Predictor.** The [submission gaps](reference/qwen3-tts-guide.md#predictor-work-and-gaps-between-submissions)
  agree across four instrumented 11-take runs. Keep the 15 passes in
  one submission.
- **First use.** [Direct vocabulary decoding](reference/qwen3-tts-guide.md#first-use-and-the-first-chunk)
  at `217dd150` reduced median cold tokenizer setup from 575 to 395 ms.
  Control fixtures `5470gTZg`, `wIeVtE04`, `huEx7ixw` and candidate
  `x0BPCKUg`, `qUBmJ9rl`, `2blQvl7B` matched the v1 recipe. All 33
  ordinary CLI outputs and 11 more at `5e28f09c` matched the control.
  There are three distinct outputs. The last run `46134913` still
  peaked at 363.7 MiB versus 342.5 MiB in `f1c0dff9`. See the
  [heap measurements](reference/qwen3-tts-guide.md#mac-clone-memory-between-takes)
  and change to the lifetime of the watermark generator.
- **History.** The [capacity replay](reference/telemetry-and-benchmarking.md#replay-history-capacity)
  verified all 336 deliveries at `043a622f` and reproduced the totals
  at `13a0f724`. A 384-row start for some single requests risks an
  extra copy in Japanese. A 256-row start for four slots would grow
  in 10 of 30 batches. Keep the [current sizes](reference/qwen3-tts-guide.md#how-much-history-fits-before-a-copy).
- **Next.** Keep `R400-09` in qualification. Check process footprint
  on the current phone during a separate wireless window before any
  claim about device memory. The designated lower-memory devices,
  independent audio evidence and delivery gates remain open. No
  change to public 3.2.1 or the unpublished 4.0.0 build 37.
  The Mac has Xcode 27.3 and Swift 6.4.4. CI still pins 27.2 and 6.4.2.
  Do not issue a synthetic receipt for a different toolchain.

### December 15, 2026 · Ordered Qwen3 work for R400-09

The maintainer authorized pushing the 16 commits through `d10b15f9`
and this roadmap checkpoint. The CI result is recorded above.
Work continued on `main`. Public 3.2.1 and internal build
37 stay distinct. No release, TestFlight or tag. Keep device checks
in a separate wireless window.

| Order | Question to resolve | Evidence for a decision |
| --- | --- | --- |
| 1 | Where do the Japanese readings slow down or miss text? | Check the two original draws, eight additional draws, four length controls and separate sentences. Compare progress, voicing, text and stop evidence. |
| 2 | Why do Korean sentences disappear or change in long takes? | Compare affected, intact and refused sections. Retain unassessed joins and the failed reset noise test. |
| 3 | Which cache precision matters? | Hold the first codes and uniforms fixed, vary each cache independently and measure propagation before considering any change to sampling. |
| 4 | Can French cross-language Clone retain both words and identity? | Separate reference choice, transcript and language. Preserve same-language controls and the weakest speaker windows. |
| 5 | Can the predictor execute with less work? | Check pass count, resource use and scheduling on the optimized product. Require exact samples, timing controls and unchanged refusals for a transparent optimization. |
| 6 | Where is the first-chunk delay? | Separate tokenizer validation and reuse, cold and warm prompt prefill, and first audio. Preserve the tokenizer recipe and cache identity. |
| 7 | Can the engine allocate less without evicting history? | Check actual use against capacity, peak memory and simultaneous workloads. Keep any hardware eligibility decision separate. |

Use retained evidence first. Follow the [registered comparison rules](reference/qc.md#paired-screens-for-a-change-that-alters-samples)
before any change that could affect generated speech. Preserve negative
results. This sequence does not widen the release test suite.

### December 15, 2026 · Qwen3 1.7B and product comparison

- **Research checkpoint.** The [Qwen3 guide](reference/qwen3-tts-guide.md)
  links the upstream configurations and code, the CPU checks, costs
  and [engineering decisions](reference/qwen3-tts-guide.md#engineering-decisions-from-this-evidence).
  The [codec guide](reference/mimi-codec-guide.md#measured-decoder-differences-on-identical-inputs)
  separates generation, reconstruction and publication. The two local
  reports are `Vocello-Qwen3-engine.html` and `Vocello-engine-comparison.html`
  under `build/private/qc/engine-quality-dec15-01/`. They contain aggregate
  results only. Open locally. No playback, hosted audio or new device
  session. Stable stays 3.2.1. The push authorization above supersedes the earlier local hold.
  No release, TestFlight or tag.
- **Product evidence.** The signed 3.2.1 CLI (`1d0cd995`) and optimized
  Metal 4 CLI at `913e7f40` used the same hybrid models. Product sources
  were unchanged for that comparison. Fixed seeds do not synchronize
  MLX categorical and Metal Philox sampling. On both products all
  22 ordinary Mac requests met the language and accuracy criteria.
  The deliberate wrong-hint control is separate. Zero errors from both
  ASRs went from 17 to 16 of 22. On 15 word-scored takes, Qwen edits
  rose from 3 to 7 and Whisper from 2 to 4 over 359 words. On seven
  character-scored takes Qwen stayed at zero and Whisper fell from
  5 to 4 over 216 characters. Use the language benchmark's normalization.
  The retained iPhone comparison reproduced the edit counts. Count these
  as the same cases. Both Mac offline gates returned 4. Pitch range
  narrowed in 15 of 22. Equivalence remains open.
- **Separate the difficult cases.** Count a result as severe when both
  ASRs reach at least 50% error. For Japanese the two original draws
  went from zero severe to two. None of eight more draws of that
  script were severe on either product. On 23 other scripts across 46
  pairs, severe results fell from one to zero. The 24-script comparison
  uses the original two draws per script only. All four 10,000-draw
  script bootstrap intervals for error differences included zero.
  The two slow recordings have a [distinct attention pattern](reference/qwen3-tts-guide.md#where-the-model-attends-as-speech-progresses).
  French Clone had three severe outcomes in four cross-language cases
  on **each** product and zero in four same-language cases.
- **Korean long projects.** MLX delivered 10 of 16, Metal 11. Eight
  deliveries overlap, two succeeded only on MLX, three only on Metal
  and three failed on both. On 162 common sentences, alerts fell from
  12 to five. Three projects were affected per engine. One paired project
  worsened by 4.94 percentage points on both ASRs. Keep the full-file
  error in `korean-projects-20261215-205609-9d33`. Both recognizers
  completed all 21 deliveries but 15 lacked phoneme inputs. The
  section checks below cannot qualify the joins.
- **Model checks.** On the M6 at `913e7f40`, the installed package
  suite `XQuqAI9R` passed all 119 tests. At `f13d06ed`, `1edc047a`
  and `2e541d6f`, runs `dec15-01` through `dec15-04` checked synthetic
  prompts and 27 saved histories. The CPU and Metal FP32 Talker agreed
  on all 11,236 choices including stops. Native FP16 reproduced all
  168,135 recorded residuals. Switching both KV caches to FP32 changed
  residuals in 2,090 of 11,209 groups with the first code fixed.
  At `15dade6e`, [CPU replay](reference/testing-runbook.md#repeat-only-the-cpu-checks)
  verified all four runs and a fresh five-case capture (`dec15-05`).
  No new speech sampling is needed for a historical check.
- **Decoder and timing.** All 27 FP32 controls matched across delivery
  partitions. Reproducing Qwen's window and periodic restarts changed
  the normalized transcript from at least one recognizer on 18 histories.
  Both severe Japanese outcomes and all five Korean sentence alerts
  persisted. Gate 4 on 67 intermediate clips. The Mac timing control
  `6c6f707e` passed. Keep the rejected counter run `c6f595fe` diagnostic
  only. All 11 PCM pairs matched. Warm GPU samples put about 7.6 ms in
  the Talker and 7 ms in the predictor per group.
- **Full CPU replay at `ed868207`.** The [selective calculation](reference/testing-runbook.md#recompute-the-entire-talker-on-selected-histories)
  for histories 5 and 6 of `dec15-04` took 35 seconds. All 27 of
  `dec15-02` took 114 seconds. Both times include the retained-result
  check. Every input digest matched. The reported FP16 and FP32 metrics
  reproduced the earlier independent calculation on both runs. No new
  capture, external service or model download. Run the small numerical
  check on demand. Leave this full calculation out of release automation.
- **Local checks.** The integrated check through `1cec3d92` took 150 s.
  It passed 1,579 Python tests plus 2,669 subtests and 2,118 Mac tests
  (`LcoSida7`). Seven Mac fixtures require separate opt-in runs. The
  generic iOS app, executable scan and logic-test build passed. The
  Japanese reader skipped in the ordinary Python environment passed in
  the verified offline ONNX runtime. The subsequent full-history work
  passed 30 focused Python tests plus two subtests. The CI result below
  applies only to the earlier six-commit push.
- **Next.** Use the short replay for diagnosis. Prioritize Japanese
  progress through the second sentence and the different Korean failure
  patterns. Keep sampling, context, references, voices, hardware and
  marking unchanged. Require RF-57 before changing samples. Preserve
  the rejected screens, held-out texts, blank ballots and remaining
  `R400-09` qualifications below. No additional iPhone check is needed
  for this research.

### December 15, 2026 · Speech diagnostics and the six-commit push

- **Push and toolchain.** Xcode 27.3, Metal and the matching
  iOS platform are ready on this Mac. CI still pins 27.2. The local
  check through `a6c3d443` passed in 247 s including the unsigned
  device build. Only the six approved commits through that revision
  reached `origin/main`. [CI 49594651636](https://github.com/PowerBeef/Vocello/actions/runs/49594651636)
  passed all required jobs. The site job was skipped. Keep later
  work local. This follow-up used no iPhone, playback or hosted
  audio evaluation. Samples and product defaults stayed unchanged.
  Open the private aggregate at
  `build/private/qc/speech-priorities-dec15-01/Vocello-speech-quality.html`.
- **[Text sensitivity](reference/qc.md#measure-sensitivity-to-a-sentence-using-fixed-audio-codes).**
  At `4721bd9f` the optimized Mac tests `GeQ5t6Mr` and `c7HyCDXp`
  matched the original statistics and repeat predictions to EOS.
  Replay `text-influence --step report --peaks` on
  `ko-influence-dec15-01` and `ja-influence-dec15-01`. The 27 histories
  cover 11,209 fixed codec frames. Eight Korean histories matched
  saved sections. One reconstructed a stopped attempt. Keep the
  original refusals. The two native tests took about 15 and 2 minutes.
  Reuse the saved measurements for reports. No speech was sampled.
- **Korean.** In Control 5 the last three sentences barely responded
  to the reversed interior text tokens. Peak four-second variation was
  0.009 / 0.016 / 0.006 against 0.474 / 0.469 / 0.432 for the
  same text from a refused project. In Noise 4 the final sentence
  reached 0.172 against 0.453–0.500. In Control 2 sentence 6 peaked
  near its comparison over two seconds but the eight-second mean
  fell from 0.360 to 0.174. Two alerts still ranked first in the
  estimated speech interval. Do not use this probe to accept text
  or infer a cause. Keep the [sentence scan](reference/qc.md#locate-a-missing-sentence)
  and voice comparison below. All five noise guards failed. No reset.
- **[Japanese](reference/qc.md#account-for-elapsed-time-in-japanese-readings).**
  At `aeb20938` compare the actual speaker, including the length
  controls with different script labels. Of 72 transcriptions 70
  had usable readings. In the two slow draws the extra 12.76 s on
  average included 4.62 s below −55 dBFS and 7.29 s louder with
  neither track identifying a phoneme. In `5e503226`, the two
  [pitch trackers](reference/qc.md#check-unassigned-japanese-audio-for-voicing)
  agreed on 5.64 extra seconds of that louder sound. Eight fresh
  draws showed a median difference of 0.06 s. The two separate
  sentence recordings at each original seed reduced both phoneme
  edit counts before joining. Separating one 3.2.1 draw made it
  worse. No automatic split or time correction. Recheck
  `japanese-pitch-20261215-172526-c92f` in the same session.
  The gate returned 4. Japanese has no qualified control set.
- **[Clone](reference/qc.md#same-speaker-reference-comparison).**
  At `6b33bab5` append `--choices` to the saved `clone-speaker`
  report. The input rule changed two of three speakers, bringing
  severe outcomes from 6/8 to 2/8. Similarity to the common reference
  fell for 2/7 shared targets and 2/6 controls. Of 48 original
  references, seven raised input concerns. Just one of the seven
  accounted for three of the six severe outcomes in 384 attempts.
  The other three outcomes passed input checks. Keep the original choice.
  The other 45 references lack matched alternatives. Both the source
  and output gates returned 4.
- **[Section checks](reference/qc.md#recover-missing-section-inputs-for-offline-qc).**
  Use `korean-reset-dec14-01`, `joined-korean-dec14-01` and
  `korean-sections-20261215-174317-1d85`. At `b885434b`, 25.7 minutes
  of retained audio took 6 min 4 s to score with both ASR and phoneme
  tracks cached. The speaker model used 307 s. All 22 sections had
  complete phoneme and rate inputs. Both original project runs
  still return 2. The new section gate returns 4 with no execution
  errors. The slices lack their own stop decision, and the pause
  check has no qualified boundary.
- **Fast path at `433cfb62`.** Replay `--step report` in about 3 s.
  Use `--step triage` on the same run for the 3.3 s sentence comparison.
  Only the three sections with alerts triggered phoneme warnings.
  Control 2 and Noise 4 showed poor matches at 34.34–38.92 s and
  67.86–82.66 s within their sections. Control 5 had a 34.6% phoneme
  deletion rate. All 22 passed rate and overall transcription checks.
  This small sample cannot qualify a threshold. The five-role run
  `korean-sections-20261215-174543-e6e8` took 31 s on cache hits.
  A separate cache-only replay without pitch and speaker results
  preserved all 66 decisions on these three checks. The full
  verifier rejected the reduced evidence as intended.
- **[Excerpt cuts](reference/qc.md#audit-the-paired-excerpt-boundaries).**
  Add `--audit-cuts` to the voice comparison below. Seven of eight
  16 s excerpts had speech or high energy near a cut. None of
  the four pairs cleared in both recordings. Keeping every sample
  and extending into quiet gaps gave equal lengths for projects
  4 and 7 only (16.80 and 17.34 s). No new media was submitted.
  Keep the earlier preferences exploratory.
- **Next.** Keep the generation settings, voice choices and hardware
  floor unchanged. Keep all 144 reserved texts sealed and the nine
  ballots blank. The [physical device checks](reference/ios-device-testing.md#hardware-eligibility-for-the-lower-floor-experiment)
  and other `R400-09` qualifications remain open. No further push,
  tag, TestFlight or release. Stable stays at 3.2.1.

### December 15, 2026 · Korean long-form speech

- **Start with the [sentence scan](reference/qc.md#locate-a-missing-sentence).**
  At `5fc0b3e7` use `korean-reset-dec14-01` and `joined-korean-dec14-01`.
  In 2.9 s the scan found five alerts across 222 sentences in 22 sections
  of 11 delivered projects. Keep all five refusals in the 16 attempts.
  All five noise limits were exceeded. **Do not run the reset arm.**
  Scoring isolated sections with two recognizers took 7 min 13 s once.
  Replay `--sentences report` in about 3 s. The same five sentences
  triggered in both settings. The other 217 stayed below the threshold.
  The private aggregate is under
  `build/private/qc/korean-fidelity-dec15-01/Vocello-Korean-recovery.html`.
- **Locations.** Count from one within each arm. Control 2, section 1
  had 20/29 unmatched syllables in sentence 6 of 11 despite a clear
  ending. Control 5, section 1 had 64/73 in sentences 8 to 10 with
  more than 12 seconds without recognized speech sounds. Fast QC passed
  the project. Noise 4, section 2 had 32/36 in its last sentence while
  speech continued. Counts include substitutions and recognition errors.
  They cannot establish how many words the voice omitted.
- **Before processing.** `speech-trace-20261215-000308-5826` and
  `speech-trace-20261215-143800-1bbc` show all five alerts in decoder
  output before watermarking. Both gates returned 4. On the saved Noise 4
  section the recognizers returned 30 and 31 final syllables. Neither
  matched 33 of the intended 36. Each needed 71 edits across 89 Hangul
  letters, versus 2 to 10 on three other readings. One came from a
  refused project and stayed out of the recovery test. All four received
  the same 253 text tokens by step 254 (about 20.3 s). The affected
  section reached its stop token at 83.68 s. A different decoder chunk
  schedule reproduced the same samples. The cause remains unresolved.
- **[Paired check](reference/qc.md#does-a-missing-sentence-follow-the-recording).**
  `fed4057e`, `mac-core-20261215-090746-YrUpvHSc`, `ko-rejoin-dec15-02`.
  Use `--step report` only. In 1.38 s after compilation the assembler
  reproduced eight originals within the allowed timestamp difference
  and built eight combinations. Both recognizers and the speaker model
  scored the combinations once in about nine minutes. The five alerts
  followed their section after changing its neighbor. No other alert
  appeared in the 157 remaining sentences. Replacing only the affected
  section with a saved alternate brought the counts to 0/29, 0/73 and
  1/36. Both groups had three Fast QC passes and five warnings. Noise 4
  kept the identical 45,044-sample dropout at 51.35 s in section 1.
- **[Voice comparison](reference/qc.md#check-the-voice-across-a-replacement).**
  Add `--voice-content joined-korean-dec14-01` to that replay. In 3.7 s
  all 16 files matched a separate calculation. Of 2,223 speaker windows,
  70 touched a pause and 26 more lacked sufficient speech. The remaining
  2,127 showed closer nearby windows for projects 2 and 4, but greater
  distances between the section averages. In Control 5 the nearest usable
  window ended 9.36 s before the pause. Excluding quiet windows reduced
  its original spread from 0.844 to 0.373. The replacement measured 0.272.
  Check the whole voice and transition before keeping a retake.
- **Separate [Neon check](reference/qc.md#optional-neon-listening-checks).**
  The authorized subscription comparison used only 16 s excerpts from
  marked synthetic Built-in recordings. Credit overages were disabled.
  Ten responses verified locally, including two identical ties. All
  three alternates won in both orders. In project 7 neither recording
  triggered a sentence alert. Both orders favored the second set, but
  only the first excerpt ended during a recognized speech sound. Keep
  the crop limitation. The ten requests took 4.6 minutes. Use the
  private `model-review` receipts for replay. This supplies no human
  vote, release decision or estimate of future retake success.
- **Action.** Both apps and the CLI caution about skipped words.
  [Regenerate the affected segment](reference/long-form-generation.md#planning-and-execution-on-main)
  and verify it. Resume reuses completed recordings. Preserve the
  sampling, segmentation, voice choices, thresholds and 144 reserved
  texts. Leave all nine human ballots blank by request.
- **Limits.** Full-project runs `f05e` and `cfb4` still return 2 for missing
  phoneme and rate inputs. The joined checks use complete ASR and shorter
  phone tracks. Standard review planning rejects those two errored runs.
  On `bd5a` and `c0f6` the broader content check kept the 3/336 review count.
  Just 24 multi-sentence Korean rows exercised it. Both gates return 4.
- **Toolchain and checks.** This Mac updated to Xcode 27.3. CI pins 27.2.
  First launch and the matching Metal toolchain are complete. Retain
  `ko-rejoin-dec15-01` at `a7b38cbe` (`mac-core-20261215-085835-35qCr0zS`).
  Scoring stopped before evaluation because XCTest wrote the Xcode
  version into WAV provenance. `fed4057e` gets the product version from
  the test bundle. All 16 WAVs kept identical PCM and Fast QC outcomes.
  At `7fd92427` the Mac checks passed 2,084 core tests and 32 contracts
  with five opt-in skips in `Ugz1XOGl`. All 267 iOS policy tests passed
  on the Mac in `sbf6hnzI`. The voice change passed 1,131 Python tests
  and 2,136 subtests. The locked ONNX runtime passed all three Japanese
  reading checks including the one skipped by the host.
- **Follow-up.** The iOS 27.3 installation, generic compile and CI
  results are recorded in the checkpoint above.

### December 15, 2026 · Model listening pilot

- **Skip the human pass.** The nine independent ballots stay blank by
  maintainer request. Do not fill them from a model, open their script
  stages or wait on a listener. Keep human assessment unmeasured.
  [Advisory procedure](reference/qc.md#optional-neon-listening-checks).
  The local aggregate and replay are under
  `build/private/qc/neon-dec15-01/`. Open `Vocello-Neon-review.html` for
  the results. This pass used no iPhone, playback or fresh synthesis.
- **Scope.** At `ccd6255b`, the 48 Korean and Japanese Built-in waveforms
  in `bd5a` matched `f19f`. Use one copy. Both 144-take gates still
  returned 4. Exclude the earlier errored `50d1` run (exit 2).
  The CLI reported Gemini 4 Neon High. Credit overages were disabled.
  The authorized sample covered eight whole takes, ten Korean ending
  excerpts and 18 control comparisons.
  The two listening passes and comparisons yielded 54 checked responses
  from one model. Keep the failed timeout and its completed retry separate.
  No personal, reference, Clone or human control audio went to the judge.
  The 54 calls took 30.3 minutes in total, excluding setup, the tone
  check and the timeout. Keep this optional and outside routine CI.
- **Controls.** Identical pairs tied twice and the 3 dB change tied in
  all four presentations. Originals won all four noisy comparisons.
  A midpoint mute landed on only 0 and 40 ms of active audio in the
  two synthetic controls. Both orders tied. In a separate comparison
  muting 600 ms of active sound, the original won in both orders on
  both sources. The two retained v2 Q1 packets already covered 550 and
  560 ms. Leave those controls and the original qualification unchanged.
  In a separate test Neon identified the highest tone group but
  miscounted pulses in two of three groups. Measure timing locally.
- **Korean.** Two endings had at least 12 seconds without recognized
  phonemes. Neon flagged both as severe on the blind pass. It also
  flagged one of the two endings where the words diverged while sound
  continued. It flagged none of the six other endings as severe. Three
  excerpts came from refused projects. Preserve those refusals and the
  failed noise guards on the reset experiment.
- **Japanese.** Neon flagged all three longer readings as severe. Both
  local recognizers had high error rates on the slow example. Another
  reading had low kana error rates and a long pause. Two model transcripts
  contained annotations and were withheld from edit rates. Compare
  readings, timing and fixed seeds before attributing a pronunciation error.
- **Handoff.** The delivery pass rated 16 of 18 clips unusable, including
  ten without severe blind flags. The Korean investigation above followed
  the ending with continuing speech and 33 of 36 final units unmatched by
  both local recognizers. The closest match in Neon's blind transcript
  took 33 edits. Keep both presentation orders for paired comparisons.
  Never infer population failure rates or substitute
  Neon for human ratings. Keep the 144 reserved texts sealed.
  Preserve the voice choices, hardware floor and thresholds. The
  authorized push reached `ccd6255b` and [CI 49476708184](https://github.com/PowerBeef/Vocello/actions/runs/49476708184)
  passed there. Subsequent local commits need separate CI evidence.
  `R400-09` is open. Keep 4.0.0 build 37 unpublished. Stable is 3.2.1.

### December 15, 2026 · Retained Mac results

- At `64cc0078` the standard local memory command saved its optimized
  build receipt. `mac-memory-qualification-20261215-054911-4308e133`
  passed memory qualification and the marking check. It matched both
  11-take controls below. No history was published. The
  [saved audio comparison](reference/telemetry-and-benchmarking.md#recheck-saved-mac-audio)
  rechecked each run pair in under one second on this Mac. All 14
  deliberate changes to a disposable copy of the evidence were rejected.
  Missing receipts, different inputs and incompatible runs return 2.
  A verified change in delivered audio or Fast QC returns 1.
- Use `memoryObservations` to compare the two ways of recording Metal
  allocation. On each 29-take run, sampling fell short on five takes
  including three long Clone takes by 56 MiB. On all three 11-take
  runs the two cold gaps were 11.17 and 11.70 MiB. In `4308e133`,
  sampling also exceeded the engine reading on one take. Either series
  can miss short allocations. Process footprint has separate accounting.
  Keep existing thresholds, measured values and decisions.
- Full Python checks for receipt capture passed 3,537 tests and 5,248
  subtests with the host Japanese reader skip described below. Mac
  deterministic suites passed again in `wAM82loh`. The model pilot
  above supersedes the planned human listening step.

### December 15, 2026 · Mac work through `504544a3`

- **Human study deferred.** The nine verified
  [first-pass ballots](reference/qc.md#private-listening-player)
  remain unused, including the 14 shuffled Korean excerpts.
  Keep the 144 reserved texts sealed.
  Neither the voice choices nor the thresholds changed. No iPhone is
  needed for listening. The aggregate Mac report is private at
  `build/private/qc/voice-analysis-dec14-01/Vocello-Mac-followup.html`.
  Keep it away from blinded listeners.
- **Shipping change.** At `8e56b900` the terminal silence check stops
  reading a chunk at its last audible sample when scanning backwards.
  The threshold and three-second rule are unchanged. Across 27 saved
  traces, the two algorithms agreed at all 1,052 decoder boundaries.
  The new rule needed 1,912,365 sample inspections versus 21,521,280
  in a replay. This measures the scan alone. Tests cover 12,005 splits
  and a direct read count.
- **Optimized verification at `504544a3`.** The 29 streamed Mac takes
  in `macos-engine-20261215-052557-2872ceec` matched `043a622f` control
  `c1d04a78`. The 11 retained-memory takes in
  `mac-memory-qualification-20261215-052729-44febb16` matched `476bdeba`.
  All 40 matched the request, marked PCM, frame count, code count,
  delivery count, finish reason and Fast QC. They cover nine distinct
  outputs with repeats. All 11 Metal peaks stayed flat through marking.
  The cold CustomVoice sampled footprint rose by 29.2 MB within the
  48 MB allowance. In `mac-core-20261215-003001-iC7uLToH` all four
  failure journal entries matched the engine. The Fast QC refusal reproduced
  the prior 481,920 marked samples. All 40 delivered WAVs and the refusal
  matched in full after normalizing the creation timestamp.
- **Local checks.** `scripts/dev.sh check --since 3fc33156` took 157 s.
  In `QNofC3PR`, the core suite ran 2,086 tests with four opt-in skips
  and the contract suite ran 32. All 89 synthetic Metal tests passed
  (`WVej9mF9`). Mac-hosted iOS logic passed 267 tests in `5HuMCRrz`.
  The CLI and unsigned iOS build and executable scan passed. Selected
  Python tests passed 1,501 with one skip and 2,669 passing subtests.
  The locked ONNX environment passed all three Japanese reading tests
  including the one skipped in the host environment.
- **Earlier GPUs.** On the M6, [portable kernel checks](reference/performance-guide.md#earlier-gpu-paths-on-the-mac)
  matched the normal path at all 196 code groups and 376,320 raw
  samples across four synthetic inputs (`mac-metal-20261215-002400-A3wkdTkw`).
  In `mac-metal-20261215-002331-xIeLsxMA`, compact Clone preparation
  preserved speaker bits, codes and streamed samples for both reference
  lengths and both enrollment modes. For the 49.28 s input the observed
  Metal peak above entry fell from 681.56 to 304.25 MiB with a transcript
  and from 213.28 to 102.73 MiB without one. This does not measure
  device footprint. Keep the earlier-GPU alternative test-only.
- **Rejected projection change.** At `aa1625f1`, ten isolated shapes
  (`0zGMN5SA`) and 104 full sequences (`4A4wibSz`) agreed with the
  control. Median paired elapsed changes were −0.079% at 32 prefix rows
  and +0.032% at 480. The longer history did not improve. Keep the
  shipping kernels and the existing dispatch rules.
- **Saved 17 Pro evidence only.** The offline report at `1ae208f9` and
  `fd0039b2` rechecked `a29a6bae`. Warm p95 real-time factor climbed
  from 0.588 after ten runs to 0.729 after forty in `b110b0e0`.
  Decode time per group rose from 40.91 to 54.65 ms. The 0.8 planning
  limit leaves 10.26% uniform decode-time growth with other costs fixed.
  In `83669ee5` and `06928a1a` all 122 adjacent pairs per profile
  had complete timing. After removing overlap, the eight handoffs with
  Mimi still active at decode commit totaled 24.69 and 24.56 ms.
  Under 10 ms per profile fell between wait completion and the next
  encode. Keep playback scheduling unchanged. No new device evidence.
- **Qualification stays open.** Use the
  [physical device sequence](reference/ios-device-testing.md#hardware-eligibility-for-the-lower-floor-experiment)
  on the supported 15 Pro and separately on the designated A16 phone.
  Keep the hardware floor until physical quality, sustained speed,
  pressure recovery, energy and distribution are verified. The 17 Pro
  cannot answer those questions. Exact-source checks, the purchase probe
  after maintainer cleanup, independent QC and authorized delivery work
  remain open. Stable stays `3.2.1`, local `4.0.0` build `37` unpublished.
  CI run `49407554045` at `a6da687e` was incomplete. The later
  push and successful check are recorded above.

### December 14, 2026 · `R400-09` remains in flight

- **Independent listening remains open.** Use the
  [private player](reference/qc.md#private-listening-player) at `bf3bae97`.
  Each of nine first-pass slots verified offline at `d0bfa47a`. No votes
  were cast. Playback starts only on request at 5% player volume. Budget
  about nine minutes of audio across all three first passes, plus scoring
  and repeats. Start with Korean endings,
  then Japanese and French, then the Clone mode comparison. Three
  independent blind ballots per packet are still blank. Keep the keys,
  scripts and scores hidden. Only after the first three votes per item
  can each script pass begin. Keep the 144 reserve texts untouched.
  Leave saved voices, sampling, Fast QC and thresholds unchanged.
  No release or push. The last push at `a6da687e` has incomplete CI
  (`49407554045`). Do not rerun it without authorization. No phone
  is needed until a Mac candidate clears a separate quality screen.
- **Korean and Japanese traces.** `mac-core-20261214-232438-Nv8l0eEG`
  added four Korean replays (`endings-trace-dec14-01`). All four matched
  their marked originals and both decoder schedules. The two Korean
  endings flagged for listening differ. The first had a quiet stretch
  with only three lead codes in 50 frames. The other had 33/36 final
  units unmatched on separate section scoring but recognized phones
  within a second of the end. The earlier 32/36 used the joined context.
  Do not use a silence-only fix. In `speech-dynamics`, median extra time
  on the two Japanese outliers was 12.76 s, of which 4.62 s was extra
  time below −55 dBFS. The eight fresh draws had medians of +0.32 s and
  −0.01 s respectively. No inference change.
- **Same-speaker recordings.** At `113e9772`, `clone-speaker-dec14-01`
  repeated the original 21 outcomes and delivered all 14 alternatives.
  Severe screen outcomes fell from 6/8 to 2/8 on targets and stayed 0/6
  on controls. Both recognizers still identified the source language on
  one French target across two seeds and both recordings. Similarity
  against a third recording fell for 2/7 matched targets and 4/6 controls.
  Keep the original choice. Reuse `clone-source-20261215-044028-cea2`
  and `clone-speaker-20261215-044647-b512` with the saved references
  below. Both gates returned 4. The latter had 75/189 required decisions
  incomplete and no runner errors.
- **Review workload.** At `d0bfa47a`, `review-cost` selected 3/821 held-out
  recordings from 302 speakers and 3/336 generated takes in the two Mac
  screens. These are review counts. There were no Japanese controls or
  new eligible check speakers in the installed corpora. Korean pause
  alerts had a 6.14% upper bound on 115 checks. Leave calibration open.
  The local aggregate is in
  `build/private/qc/voice-analysis-dec14-01/Vocello-Mac-followup.html`.
- **Matched Clone comparison completed.** The optimized CLI at `b2f9760c`
  rechecked the 192-pair pilot and reproduced all 21 selected outcomes
  including the refusal. In `isolation-dec14-01`, 51 attempts included
  seven repeats. Of 44 distinct attempts 43 delivered. The full
  `clone-isolation-20261215-033710-93be` run completed all eight roles
  without runner errors. Gate exit 4 with 126/301 required decisions
  incomplete. Preserve `metal4-parity-clone-dec13a` and
  `corpus-reference-20261214-225016-d4fc`. Reuse the
  [verified session](reference/qc.md#isolating-reference-choice-and-enrollment-mode)
  with `verify` and `report` only. The private
  `build/private/qc/voice-analysis-dec14-01/Vocello-remediation-results.html`
  supersedes the paused experiment draft.
- **Voice tradeoff.** Six of eight original targets met the severe
  screen definition including one refusal and one capped recognition.
  Both recognizers reported high errors on four of six attempts with
  two usable readings. Changing only the enrollment mode cleared the
  six screen findings but reduced speaker similarity in 7/7 comparable
  pairs. A different recording also cleared the findings but changed
  the intended speaker. At `e5be5e1d` the intended recording still ranked
  first among 48 for 43/43 deliveries. All 13 re-scored originals agreed
  on the speaker model and both recognizers. The
  [Clone packet](reference/qc.md#checking-clone-voice-similarity)
  `clone-review-dec14-01` contains 21 clips (115.2 s per pass).
  Only after all fidelity ballots may the ten reference comparisons
  begin. Preserve the unpaired delivery and the refusal.
- **Fast replay.** At `7da5c76d`, [plan --content-check](reference/qc.md#local-review-loop)
  preserved both 24-item Mac selections with `controls-20261213-233211-d612`
  and seed 0. The runs ending in `bd5a` and `c0f6` selected both fully usable
  high-error examples and one capped example. Replays of `f19f` and iOS
  `c048` also preserved the plans. All four strict gates returned 4.
  The selected repository checks passed 1,093 tests with one skip and
  2,119 passing subtests. No new generation is needed to replay the data.
- **Korean long takes.** [Replay instructions](reference/qc.md#korean-reset-experiment).
  `korean-reset-dec14-01` reproduced all eight projects on repeat.
  Five of 16 distinct attempts were refused. All five noise guards were
  exceeded. **Stop before the reset candidate.** In `joined-korean-dec14-01`
  both phone models covered all 22 delivered sections within their limits.
  Two last sentences need review. One had a 12-second tail without
  recognized phones. The other had continuing phones despite 32/36 units
  unmatched by both ASRs. The six saved originals and four second sections
  replayed against `korean-segments-20261214-223525-7911` and
  `korean-secondary-20261215-001155-bf44`. Both gates returned 4.
  Preserve the failed whole-project runs ending in `5954` and `eab9`.
  The latter's five ZIPA results and sidecars were quarantined after
  a native abort. The cause remains open. `8c8c2580` prevents aborted
  jobs from publishing cache entries.
- **Decoder and pace.** In `trace-dec14-01` all 23 decoder replays
  matched exactly, including the alternate chunk schedule. All 22
  available marked originals matched. One stopped segment lacks a
  saved counterpart. `speech-trace-20261215-000308-5826` returned 4.
  The Korean loss was visible before marking and assembly. All ten
  Japanese whole readings shared initial logits. The two unusually
  slow draws remain separate from the eight fresh ones.
- **Clone and listening.** `clone-dec14-01` bound 384 transcript-backed
  requests including one generation limit. Both ASR families reported
  high error on 3/16 cross-language French deliveries and 0/48 same-language
  French ones. Reference 23 has unresolved late audio. The 23 selected
  outputs replayed in `clone-contrasts-20261215-003056-55aa` with 61/161
  incomplete decisions and gate exit 4. The review shortcut missed 5, 2
  and 10 high-error files in the respective stress arms. Keep full scoring.
  The 24-item Japanese/French packet `paired-dec14-01` and 14-item Korean
  packet `korean-review-dec14-01` remain available. The new Clone study
  reuses some French content. Keep overlapping panels separate.
- **Audit follow-up.** At `619935de` the Mac host suites, CLI checks and
  unsigned iOS build and executable scan passed. The 88 synthetic Metal
  tests include direct attention checks at lengths 1–8 and more top-50
  temperatures. Streaming already hands off marking to publication.
  The serial GPU waiter is protected through signal consumption. Keep
  the hardware and temperature dispatch gates. Verify the older families
  on actual hardware before enabling the specialized paths.
- **M6 checks at `47c38d2f`.** The [attention comparisons](reference/performance-guide.md)
  each matched finite logits and hidden states bit for bit at 182 positions.
  Against the general path, the median of 84 paired wall-time changes
  for the 28-layer forward pass was −1.48% with ordinary selection
  (`mac-metal-20261214-171637-hgkheUdF`) and −1.78% with the test-only
  binding (`mac-metal-20261214-171610-J7yR36aM`). The isolated top-50
  sampler matched the control and used a median 10.66 versus 68.73 µs
  per row on synthetic inputs (`mac-metal-20261214-171659-79hAybRs`).
  These comparisons measure existing kernels. They do not establish
  a generation speedup or qualify earlier GPUs. All seven AudioSeal
  checks passed (`mac-metal-20261214-171723-yr7PekUO`). The installed
  predictor and Mimi replay matched the 76-frame code digest and passed
  the streamed decoder checks (`mac-metal-20261214-171736-OaqjKxtr`).
- **Cached QC at `9abf35a3`.** On the two selected Japanese draws, all
  four recognizers reported higher error on 4.0 for both sentences even
  across alternative optimal cuts. On eight fresh draws the first sentence
  was higher once, lower three times and inconclusive four times. The
  second was higher once and inconclusive seven times. Keep the original
  draws separate. In the two original Mac screens the source punctuation
  check found 47 missing pause excerpts on scripts with possible sentence
  or phrase boundaries. Of the others, 85 had no interior punctuation
  or symbols and 17 were ambiguous. No exemptions. The two Mac and one
  iOS language gate still returned 4. Use the existing private listening
  session before considering any calibration or sample changes.
- **Next audio checks.** [Select the smallest check](reference/qc.md#choose-the-smallest-audio-check)
  for the change. The new coverage summary explains all 149 missing inputs
  without another model run. There were 143 short gaps and six without an
  interior gap. Both source gates remain `NOT_ASSESSED`. Of 821 human
  check recordings, 341 also lacked a gap long enough for an excerpt.
  Keep the current rules. See [control replay](reference/qc.md#triage-retained-coverage)
  for feature priorities before considering a new calibration.
- **[Paired listening](reference/qc.md#paired-local-listening).** At `2c4bb245`,
  the private `paired-dec14-01` session staged 24 originals with three
  empty blind ballots. Playback takes 195.28 s per pass. Reuse this session.
  Do not open the fidelity phase before the three independent first passes.
  The recognizers never agreed on a reference-only three-word sequence
  in any of 16 French outputs. Both ASRs shared unexpected character
  trigrams in 19 of 20 Japanese outputs across versions. This measure
  poorly distinguishes the original two anomalies. Independent listening
  and causality remain open.
- **Audio QC.** The [local review loop](reference/qc.md#local-review-loop)
  caps development review at 24 by default. The single and Clone trials
  each included two blinded controls. One playback pass per listener
  totals 259 s and 107 s respectively, excluding votes and replays.
  Both ASR alignments were available
  on all 48 items. Strict coverage still has 922 unresolved decisions among
  2,352 required on 336 Mac takes. The v2 advisory rules cannot qualify a
  judge from old labels. Of 922 incomplete decisions, 773 lacked a qualified
  boundary despite complete inputs and 35 also lacked inputs. The remaining
  114 were qualified pause dimensions. On 109 the gap was under 400 ms.
  Five had no interior gap. Leave thresholds and gate exits intact.
  The review plan at `89cdf9ea` links 808 unqualified decisions to the
  current v2 calibration. All seven
  dimensions on 24 Japanese outputs lack human controls (168). The check
  false-alarm rate exceeds 2% on cells covering 592 decisions. For another
  48 Korean pause decisions the rate is 1.74% but the upper bound is
  6.14%, above the 6% limit. These are control statistics. They do not
  estimate the fraction of defective generated takes.
- **[Mac comparison](reference/qc.md#december-14-mac-comparison).** The verified
  3.2.1 CLI and optimized 4.0 executable at `043a622f` matched all 24 output
  or refusal outcomes. Each generated repeat matched its original PCM.
  The local session holds 15 shared first draws. Use the lead-only check
  and `scripts/dev.sh qc multimodal score-bridge --session mac-bridge-dec14-01 --cache-only`.
  Both recognizers flagged the same Japanese Built-in request at two seeds
  on 4.0 and neither on stable. Check
  digit grouping before attributing number errors to speech. Independent
  listening and a representative holdout remain open. No phone is needed.
- **[Japanese investigation](reference/qc.md#japanese-follow-up) (`BKL-101`).**
  At `1a94f5e0` the separate `mac-japanese-dec14-01` session completed 36
  attempts with four identical PCM repeats. Neither version crossed the
  two-recognizer boundary on any of eight fresh whole-request draws.
  Preserve both original exceptions for blind review, followed by cross-language
  French Clone. Reuse the two sessions with `--cache-only --japanese-details`.
  Keep the current sampler, text handling and thresholds. A causal explanation
  and independent listening remain open.
- **[Acoustic comparison](reference/qc.md#acoustic-phoneme-comparison).**
  At `86ea1532` both phone recognizers returned results on every one of 26
  pairs. The two original Japanese draws showed substantially more
  substitutions on 4.0. None of the eight fresh whole draws showed a
  rise in both phone error rates. Retain the recordings and replay the
  separate phoneme receipts without `--fill-missing`. At `a5d9af50`
  all four recognizers place a large error in sentence one on both
  original draws. A cache-only replay at `89cdf9ea` reproduced all ten
  pairs across the four recognizers. Recheck after confirming host ownership
  with `scripts/dev.sh qc multimodal phonemes --session mac-bridge-dec14-01 --sentences-from mac-japanese-dec14-01`.
  The [local script check](reference/qc.md#separate-script-fidelity-from-blind-acceptability)
  follows three blind ballots in a separately authorized study. Only
  synthetic fixtures exercised the second pass.
- **French Clone.** On Mac runs ending in `c0f6` and `373a`, all 16 cross-language
  requests routed to French. Both recognizers reached 50% edits on three
  and only one reached it on four. Both labelled 11 French. Among 48
  same-language controls both always labelled French and neither reached
  the threshold. These are ASR diagnostics. The second run lacks other
  evaluators and cannot satisfy a strict gate.
- **[New text](reference/qc.md#reserve-new-text-before-scoring).** All 1,200
  legacy pool texts have been used. The local reserve preview checked 194
  manifests and retained 585 eligible candidates across ten languages.
  At `5b11eb7d`, `qc-text-dec14-01` froze 48 challenge and 96 surveillance
  texts. Preview, freeze and replay matched (`45810ebadff8`). Recheck with
  `scripts/dev.sh qc multimodal reserve-text --verify qc-text-dec14-01`.
  Add `--plan-modes` for the proposed assignment (`788e2a257878`).
  Each mode has 16 challenges and 32 surveillance texts. All ten
  source files span both cohorts. No speech or labels were created.
- **CI.** [Run 49397663175](https://github.com/PowerBeef/Vocello/actions/runs/49397663175)
  passed the required check on `20308a47`, the tip of the five-commit push.
  Both macOS jobs passed. Change routing skipped the website and iOS builds.
  Local Mac verification and the unsigned iOS production and diagnostics
  builds passed at that commit. Later commits need their own CI result.
  Local verification at `89cdf9ea`
  recorded seven ThreadSanitizer skips. Three require local model fixtures.
  The other four passed in the ordinary Mac suite. The `BKL-102` check
  compares the explicit sanitizer guards with `config/tsan-policy.json`.
- **Metal 4, all 40 decisions recorded.** Mac `043a622f` matched
  672 outcomes and 165 performance controls. Wireless iPhone 17 Pro
  checks at `a29a6bae` covered all four cold cases, diagnostics, retained
  memory, [speaker playback](reference/ios-device-testing.md#live-preview-timing)
  and one [sustained sequence](reference/ios-device-testing.md#local-endurance-measurements).
  All 63 requests completed. The 41 long takes repeated the same
  marked audio. Warm p95 RTF was 0.729. The final ten took 33.3%
  longer than the first ten warm takes. iOS reported a serious thermal
  state during 22 takes, including all of the final 20. Replay locally with
  `python3 scripts/ios_endurance_report.py ios-engine-20261214-154712-b110b0e0`.
  The marking interval increased by 0.20 s and prefill by 0.24 s versus
  10.53 s more decode time. No further 17 Pro run is queued.
  Keep the playback schedule and the public hardware floor. The
  supported minimum (iPhone 15 Pro) and the internal A16 experiment
  (designated regular iPhone 15) still need
  separate physical evidence, including sustained runs, playback,
  pressure recovery, energy, quality and distribution checks.
- **Release state.** Mac, CLI and iPhone stable remain `3.2.1`. `main` carries
  unpublished `4.0.0` build `37`. Read `config/roadmap.json` for the gate. The December 11
  results below apply to their recorded source and devices. Exact-source promotion remains open.
  The local iOS purchase probe stopped on `preexistingLocalTransactions`. The maintainer owns
  any cleanup of device transactions before a new attempt.
- **Development.** Codex leads on local `main`. Start with [AGENTS.md](../AGENTS.md),
  [Codex setup](reference/development-workflow.md#codex-setup-and-tool-routing),
  `scripts/dev.sh doctor --json` and `scripts/dev.sh check --dry-run --json`.
  `74e35d27` and `b728c80c` added the project hooks, skills, review profiles, focused
  Metal tests and retained evidence commands. `7c47b750` isolated the release CLI, locked
  Pyright and the three QC environments, and added read-only coordinated action proposals.
  The [documentation index](INDEX.md) and [workflow guide](reference/development-workflow.md)
  cover the current procedures. The [README preview](../README.md#whats-next-for-vocello)
  derives the figures from four separate optimized runs. Their comparison keys differ, so
  the results do not support a controlled 3.2.1 to 4.0 speedup claim.
- **Metal 4 efficiency work.** The December 13 audit of `a37fc04c` found that the benchmark
  could resolve its RAM tier before applying the requested override. Local CLI builds now
  exercise the actual prewarm branch in fresh processes. Each armed row must attest to its
  own forced tier. At `0316885f`, all 29 takes in `2c67ba9d` used the requested iPhone
  policy on Mac and matched the marked PCM of the correctly configured `56cdaaa7` control.
  That forced result is exploratory. The original marking comparison in `c3e88252`
  still fails on three of eleven takes. At `a7db5a8c`, the bridge observes live buffer
  creation and first decoded audio independently of preview. All eleven Mac takes in
  `2312afa9` passed the stricter coverage checks, Fast QC and the unchanged peak limits,
  with identical marked PCM to the original. All 74 installed and synthetic package
  tests passed. This corrects measurement coverage. Keep the current iOS minimum.
- **GPU timing.** At `752eef07`, three balanced Mac sessions ran the same 11 requests
  in separate optimized processes with timings off, GPU feedback only and sampled GPU
  counters. All 99 matched `2312afa9` in request identity, marked PCM, EOS, generated
  code count and delivery count. The instrumented runs covered 6,336 of 6,336 submissions
  and 219 of 219 selected frames. Per session, median paired engine time increased by
  0.05–0.13% for feedback and 0.15–0.44% for counters. In the counter runs, median
  request medians were 15.81 ms for a decode submission, 7.96 ms for Talker and 7.63 ms
  for Code Predictor. The 15.99 ms host wait overlaps that GPU work. Keep these local
  measurements separate from performance confirmation and phone qualification.
- **Exact output controls.** At `833c8f95` the same seeds reproduced 144 of 144 Built-in
  Voice and Voice Design requests and 192 of 192 Clone requests on the M6. The prompt,
  reference when present, codec groups, sampler diagnostics, decoder, published samples
  and Fast QC matched. These are repeatability checks on the baseline. Under the second
  seed set all 144 single-take waveforms changed. The original floor stayed inconclusive
  because two clips could supply only one speaker window. Both seeds had high transcription
  error on the same Japanese Built-in Voice request. Keep that input. A separately registered
  [replication](reference/qc.md#exact-metal-4-comparisons) adds measured endpoints on all
  144 takes and requires both original control digests. Clone noise take 92 reached the
  generation limit before EOS. Its raw outcome is preserved. The exact reader verifies
  the refusal against the terminal record and the unchanged request without a rerun.
- **Machine comparisons.** The Clone noise check at `161eee65` retained the original
  `833c8f95` attempts. All 192 repeat pairs matched. Of 192 second-seed attempts, 191
  produced audio and one was refused. The registered noise check passed, with two
  gross failures in the first arm and four in the second. The upper confidence bound
  for the paired transcription error change was 0.02765 against the 0.0284 limit.
  Keep all four affected requests in `BKL-101`. At `161eee65`, the separate 144-take
  replication reproduced both original controls, including their model scores. The checks
  passed for the 142 original four-second pairs and all 144 endpoint and combined pairs.
  The same Japanese request (take 54) had high transcription error under both seed sets.
  These results establish repeatability and noise bounds for comparing a new build.
- **Faster comparisons.** The optimized Metal tests exercise the production v2 Mimi cache,
  76 generated groups, isolated first-frame prediction, 7/14 and 25-group streaming
  and restoration after a 25+1 prime. For a transparent change regenerate each take,
  then [reuse verified scores](reference/qc.md#exact-metal-4-comparisons) only if the
  control scores reproduce and every stage and WAV agrees apart from creation time.
  The full QC v2 gate remains `NOT_ASSESSED` for both retained panels (412 of 1,008
  and 510 of 1,344 required pairs incomplete). Keep score reuse separate from
  threshold qualification, listening and [promotion](reference/quality-promotion.md).
- **Diagnostic overhead.** The iPhone mirror now indexes complete JSON lines by generation,
  checks ownership including individual language cells and reopens rotated files.
  Repeated exports preserve duplicate and failed rows. Keep the original failed trace
  out of timing comparisons. Local Mac and iPhone memory and Instruments lanes accept
  `--no-publish` and retain the validated record privately. Local profiles keep raw
  traces. On `1c7e8ef9` the Mac witness `00dea726` verified the trace, summary,
  local record and manifest with all 497 benchmark files unchanged. The iPhone
  Instruments route still needs USB.
- **Hardware experiments.** The [wireless probe](reference/ios-device-testing.md#hardware-eligibility-for-the-lower-floor-experiment)
  isolates the designated phone and records actual Metal buffer and pipeline limits.
  Public eligibility is unchanged. The unsigned diagnostics build exercises this code
  on the device SDK. The shipping build runs its separate executable scan.
  [Memory readings](reference/performance-guide.md) keep the charged footprint,
  resident pages, Metal allocations and remaining process budget separate. The
  3,600 MiB clamp is a local admission-policy experiment only. Keep decisions about
  other chips open until physical testing covers all modes.
- **Wireless controls at `1c7e8ef9`.** Five local cold iPhone 17 Pro runs used the same
  executable and fixed seed. Built-in Voice (`709f2ba4`), the instrumented repeat
  (`31ddfca6`), Voice Design (`5c49628a`), transcript-backed Clone (`32b4853f`) and
  speaker-only Clone (`a3130f4c`) reached EOS and passed Fast QC without warnings.
  The repeat matched the request, 133 generated groups by count, all 255,360 marked
  samples and Fast QC. The Clone buffer covered 1,533,689,856 bytes on a device with a
  6 GiB single-buffer limit. Peak sampled Metal allocations were 2,325, 2,325, 2,611
  and 2,496 MiB for the four ordinary takes. Corresponding peak sampled footprints
  were 234, 244, 360 and 234 MiB. These controls establish a baseline for the phone.
  They do not establish a speed gain or qualify other devices.
- **Production controls at `40e12d04`.** All 80 installed and synthetic Metal
  tests passed (`E4wSM6Jk`). The first-frame predictor reproduced the generated
  codes and its isolated upper median over 16 calls was 7.99 ms. Restoring after
  a 25+1 prime reproduced all 50 subsequent groups of decoder samples bit for bit.
  The normal Mac memory (`965c81c4`, 11 takes) and engine (`c1672db3`, 29 takes)
  probes matched the earlier controls on all seven comparisons per take. Nine
  900-character cases including streaming, whole-output and a 49.28-second
  reference matched their original outputs with no marking-peak failures.
  These are local optimized comparisons. The long cases use iPhone policy on Mac.
- **Decoder and encoder memory.** The derived v2 decoder now reads the validated
  source header, identity slices and small auxiliary values without a full source
  Metal buffer. Only a cache rebuild needs the temporary CPU mapping. The hosted
  transcript-backed Clone path maps the encoder range on demand. A successful
  reference encode retires the mapping after GPU completion. The speaker-only
  path skips this view. Keep published model files, cache format, precision and
  fallback checks intact. Test history growth with weak buffer and residency-set
  witnesses before changing the history allocation strategy.
- **Wireless transfer.** For a successful single-take iPhone engine check the mirror
  exports the two telemetry layers inside the current run before its completion
  sentinel. Replaying the five `1c7e8ef9` fixtures with those files alone preserved
  the selected telemetry digest, samples, memory, hardware and audio evidence.
  The run used 0.60–0.70 MiB instead of 29.9–30.4 MiB with history. Verify the
  actual transfer on the next wireless check.
- **History witness.** At `5ab6e776`, the installed test `7n7RYZQD` failed twice
  on the same reset assumption. Reset kept four residency sets. Two own the
  model weights and two own reusable scratch. The retired history handles did
  all clear after the outer pool drained. In the
  synthetic `Iqc8LCQ2` probe only the queue case retained buffers past the
  first drain. The handles cleared after reuse of all three command slots.
  At `d1ea7e05`, all 84 installed and synthetic tests passed (`C0NmYODF`),
  including hibernation and wake. After growth and three more submissions,
  200 MiB of detached history buffers were still live with a request-wide
  pool. Draining per step released them with identical generated codes and
  samples. The Mac memory (`4b5c4510`) and engine (`616ff0cc`) runs matched
  all 11 and 29 controls. In the latter, peak Metal allocation fell from
  2,702 to 2,051 MiB. Peak kernel footprint stayed near 480 MiB.
  The 49.28-second Clone reference matched its earlier stage digests in all
  three schedules. Peak Metal allocation fell by 436 MiB for transcript-backed
  Clone and 651 MiB for speaker-only Clone. Long Voice Design peaks were unchanged.
- **History and scratch.** Single requests now reserve smaller linear histories
  when the prompt and estimated output fit. Growth preserves all keys and values.
  See the [allocation rules](reference/mimi-codec-guide.md). Per-step pools
  release transient owners. Memory pressure can trim idle scratch. The new
  warm Clone test in `cnegzApH` caught the loss of the request plan when
  restoring a snapshot into fresh storage. Separating storage disposal from
  reset preserved the plan. All 74 synthetic tests passed in `vhSodBHi`.
- **History and wireless follow-up at `1b16079d`.** All 86 installed and
  synthetic tests passed in `IIa9SYoN`, including the 512-frame restore case.
  All weak handles for replaced histories cleared under both pool schedules.
  The same six decoder output digests and 76 generated groups matched `40e12d04`.
  The four iPhone 17 Pro runs (`9e230b8d`, `32b03e4e`, `8a24bad5`, `58fd9486`)
  matched the corresponding ordinary `1c7e8ef9` requests, 1,120,320 marked samples,
  code counts, EOS and Fast QC without warnings. They used one executable at
  nominal thermal state with no recorded pressure. The per-run diagnostics
  files totaled 0.60–0.69 MiB each, down from 29.9–30.4 MiB with history.
  See the [separate memory readings](reference/performance-guide.md#wireless-memory-example).
- **Marking after smaller histories.** Mac memory run `8db83648` matched all
  eleven controls but failed the marking check. The cold Built-in Voice and
  Voice Design Metal peaks rose by 13.47 and 14.34 MiB during marking.
  Exclude timing from this run because another project was active. Keep the
  failed evidence. Verify the CPU-only AudioSeal source conversion against the
  unchanged limit, both AudioSeal tests and fresh optimized outputs.
- **Marking repair at `3b920548`.** The loader now releases the CPU view of
  the source before encoding the watermark. All 86 installed and synthetic
  checks passed (`IObm45AZ`). The memory (`0b805e38`, 11 takes), engine
  (`f8a7edf4`, 29) and additional short-input (`6aced151`, five) runs
  reproduced their controls and passed the unchanged marking limits.
  Relative to `40e12d04`, peak Metal allocation in the 29-take run fell from
  2,702 to 1,995 MiB. The peak kernel footprint stayed near 479 MiB.
  The long Voice Design and transcript-backed Clone outputs matched with
  instrumentation both on and off. No speed or eligibility decision follows.
- **Clone preparation.** Size the two Mimi buffers by actual destinations.
  Check tiling and compact speaker pooling separately against the ordinary
  routes before changing their defaults. Under pressure the single-take
  host accounts for voice and prefix arrays when admitting decoder snapshots.
  See the [codec guide](reference/mimi-codec-guide.md) for the exact limits.
- **Clone workspaces at `38aa3abb`.** All 88 installed and synthetic tests
  passed (`IkT97wdc`). Splitting the two buffer sizes saved 144.375 MiB on
  the 49.28-second input. The memory test (`14ea6724`) matched all eleven
  controls. In `3997ce52`, all 29 outputs matched and eight of nine Clone
  requests reused both the embedding prefix and decoder snapshot. The three long-reference schedules matched with and without
  stage instrumentation. Streaming with 616 reference frames retained about
  55 MiB across the reference, prefix and snapshot on the healthy Mac. The
  snapshot alone used about 45 MiB. Guarded iOS admission considers all three.
  The smaller speaker workspace removed five allocations with identical
  embedding bits. Across 60 tested seams, tiling matched ten layer outputs
  and the final codes. At 49.28 seconds the isolated accelerated encoder
  used 87 instead of 465 MiB of temporary Metal allocation, with about 2%
  more wall time. These Mac results support testing the guarded routes in
  complete requests. Keep older GPU families on the whole-reference paths.
- **Long-reference routing and timing.** On `aa556106`, the installed and
  synthetic tests passed 88 of 88 (`0vVNXNIx`), including 68 seams across
  both convolution routes and explicit checks at each threshold. The first
  Mac memory attempt (`a93be224`) passed Fast QC on all eleven requests but
  failed evidence validation. During a model-load boundary the uptime and
  elapsed clocks disagreed about sample order by 24,083 ns. Keep this run
  excluded. The sampler now derives both timestamps from one reading.
  Private CPU, Metal and memory profiles now use the gate seed for
  controlled comparisons.
- **Clock repeat and long references at `c76f1415`.** The corrected sampling
  passed memory qualification (`030ca365`, `97ed5367`, `ea25e370`). All
  eleven requests per run matched the `40e12d04` control. The three feedback
  runs matched as well. All 29 stage digests matched in `d535be19`. The CLI
  primes Clone before that matrix. No reference extraction occurred during
  its nine Clone takes. Eight reused the decoder snapshot and prefix.
  With a separate 49.28-second reference, all three schedules matched
  `38aa3abb` with and without diagnostics. Compared with asymmetric buffers,
  peak Metal allocations fell by 203 MiB streaming and 267 MiB whole. Peak
  kernel footprint changed by under 7 MiB. The speaker-only synthesis peak
  still exceeded its extraction peak.
- **Decode experiments.** Time Profiler failed to finish writing `83c68493`.
  The repeat `4e5b00bc` verified the exact process and four fixed-seed takes
  against the control. Tokenizer loading accounted for 551 of 829 sampled
  CPU milliseconds across one cold and three warm takes. At `a44f76bc`,
  all 96 tests passed in `clzF7iZk`, but XCTest output split several
  timing records and one digest. Exclude that log from comparisons.
  At `26a60575`, each record is written in one operation. The repeat
  `Qk3Ol5pq` passed 96 of 96 installed and synthetic tests. All 76 code
  groups and six decoder schedules matched `40e12d04` (`E4wSM6Jk`),
  including the restored tail. These results cover the package only.
  The earlier wireless results apply to `1b16079d`. Keep the existing iOS
  requirements and the independent QC limits.
- **Local validation.** From `2c2d2863`, edits confined to the Metal package
  Swift tests and their receipt use the full synthetic suite, lint, privacy
  and contract checks. Engine source changes still run the host checks and
  builds. Push CI is unchanged. See the [daily loop](reference/development-workflow.md#daily-loop).
- **Pushed checkpoint and decode decision.** All 15 local check steps passed.
  GitHub [CI](https://github.com/PowerBeef/Vocello/actions/runs/49216768352)
  and the [rehearsal](https://github.com/PowerBeef/Vocello/actions/runs/49216768231)
  passed on `3e790918`. Its engine matches `26a60575`. All 66 ordinary and
  feedback requests matched the controls at `c76f1415`. Across three ordinary
  runs, median paired wall time changed by −0.43% to +0.12%. Encoding the
  frame took 1.9–3.1% longer at the median. The first CPU trace (`eeb1c562`)
  timed out during finalization. The repeat (`24222daa`) verified the same
  four requests. Remove the extra frame owner and projection caches, retaining
  the growth and reset tests. Keep earlier source-specific results separate.
  The repeat package run `tJ9pMti7` passed 96/96. In both runs the isolated
  top-50 draw and embedding took about 10 µs versus 69 µs. This comparison
  covers a single operation with hot weights.
- **Item 21, single-row predictor.** Keep the Apple10 top-50 specialization
  in `2b5867c5` for device and panel verification. In `8b6X6EB0`, 98 tests
  passed. All 76 code groups and six PCM schedules matched the original
  replay. Per-frame predictor time fell from 7.99 to 6.95 ms at the upper
  median. All 66 ordinary and feedback requests matched. Against `c76f1415`
  the three ordinary runs took 5.26%, 5.59% and 1.08% less generation time
  at the paired median after subtracting model load and mode preparation.
  The CLI timer including startup fell 5.23%, 5.58% and 0.23% at the paired
  median. The three instrumented runs used 7.03%, 4.36% and 4.72%
  less GPU time per frame. First audio was mixed. The 29-request matrix
  matched all stage fingerprints. The three long Clone requests matched both
  ordinary and instrumented controls (721, 721 and 761 frames). Ordinary
  wall time dropped by 3.8–5.3% with unchanged observed Metal peaks.
- **Item 22, predictor normalization.** All 99 tests at `1f47d7f4` passed
  in `n62LCbJk`. The 66 requests, 29 warm stage comparisons and all long
  Clone controls matched. Against `2b5867c5`, median paired ordinary wall
  time moved by +2.20%, +0.15% and −3.69%. Long requests were 0.2–2.5%
  faster. These separate process runs do not resolve the projection gain.
  The alternating full-frame test in `bab8ffad` held the input, weights,
  sampling and 12-frame sequence fixed. `UqlryMej` and `pZyqfRdE` matched
  every frame. The paired projections were slower in 44 of 48 timed pairs
  (+0.34% and +0.36% median). Remove that production route. Keep the exact
  sampler and the isolated comparison in the installed tests.
- **Items 23–25, keep the existing paths.** In `Qk3Ol5pq`, `tJ9pMti7` and
  `8b6X6EB0`, the 32-thread short attention alternative moved the median
  by less than 1% in both decode and prompt tests. Two-query attention was
  slower in all three repetitions on 31 of 36 shapes. The packed projection
  choices with one, two or four outputs showed no consistent advantage over
  the current kernels. These alternatives remain in the installed test lane.
- **Items 26–27, audio decoder.** `56dffacc` passed 99 installed-model and
  synthetic tests in `ORoWqMyj`. The final 32-sample tile uses 17,280 vs
  29,568 bytes of threadgroup storage on Apple10 with the derived cache.
  The fallback shader matched with the optional entry removed. Repeats
  `kT8hviyY` and `tqyWMPvB` completed 396 matched sets across 11 schedules
  with every sample identical. Relative to the 64-sample control, the
  compact tile alone cut median full-step time by 0.20%. With it as the
  control, 32-row routing won all 36 fresh eight-frame comparisons (−3.28%)
  and 33 of 36 after seven frames (−2.02%). Results for 16 frames varied.
  Retain only the eight-frame rule for verification. No Apple7–9 claim.
- **Item 27 verification.** The eight-frame rule retained identical PCM across
  14 schedules in the installed replay at `f8ea9e2f` (`rybNGr6p`), including
  fresh, live and restored histories. The rule won 55 of 60 eight-frame
  pairs across five histories. Median gains ranged from 1.5% to 3.5%.
  The 16-frame route stayed on its original accelerator choice.
  The optional shader fallback passed again. Keep current iOS eligibility.
- **Item 28, streaming history.** `880286af` passed 101 tests in
  `qo8gDIgg`. Across 14 schedules the decoder saved the same floats and
  produced identical PCM with CPU and GPU history handoff. A full history
  contained 540,928 valid bytes. Leave it on the GPU between chunks and
  read back on snapshot export. Of 168 paired step times, 98 were faster
  with the GPU handoff (−0.24% median). The measurable benefit is avoiding
  copies. The 66 ordinary and instrumented requests matched, with no change
  in median Metal allocation compared with `2b5867c5`. All 29 warm stage
  comparisons and three long Clone cases matched. The latter retained the
  same Metal peaks, including through watermark publication.
- **Item 29, time to first code.** On `7aafabd3`, all 66 ordinary and
  instrumented requests matched the marked control audio. All 33 startup
  traces in `7079f565`, `5ffc1409` and `e9212997` agreed with the existing
  first-code mark to within 1 ms. In this fixed Mac order, median tokenizer
  setup took 726 ms on first use and 248 and 252 ms when switching models.
  The corresponding weight setup spans took 11, 5 and 7 ms. Median warm
  first-code times were 71 ms for Custom, 70 ms for Design and 202 ms for
  Clone. The first Clone take spent 241 ms priming the decoder. Startup
  faults belong to the whole task. The median load recorded no page-ins in
  this file-cache state. The parser covers resume intervals, but these
  traces did not include a hibernation cycle.
- **Item 30, tokenizer and prompt work.** At `cb6e337c`, 102 installed
  tests passed. Combining the independent role and codec prefix operations
  saved one submission per cold request. Sorting vocabulary keys still cost
  time. At `1408f21f` six new caches matched every field of the old schema,
  all 151,643 token IDs and all 151,291 ordered merges. Key order can vary.
  Every new file has its own SHA-256. Both versions matched all 66 requests,
  29 warm stage comparisons and three long Clone controls. Against `7aafabd3`
  the first Custom tokenizer setup went from 726 to 579 ms in the instrumented
  median. Across three plain runs the first decoded audio arrived 141 ms
  earlier at the paired median. Forced Design reloads took 18 ms longer end
  to end and Clone reloads took 3 ms less. Warm first-audio changes were
  below 1 ms. The initial switch fixture `S9AWNfWo` passed its twenty
  requests, including wake and explicit unload. Its development build
  (`-Onone`) verifies behavior only. Keep that run out of performance claims.
- **Item 30, live transitions.** On `5b0a64ec`, the optimized Mac
  test `owJcCKte` retained its `-O` receipt and all 20 requests in
  `17c00b51` matched the control codes and unmarked PCM for their mode.
  Across four pairs per mode, the first code arrived a median 252 ms
  earlier for Custom and 254 ms earlier for Design with an uninterrupted
  switch than after an explicit unload. Median live tokenizer checks took
  3.2–3.3 ms, compared with 253–254 ms to reopen. A single wake after
  hibernation took 21.5 ms. This actor fixture uses four groups and
  excludes host validation, publication and playback. The cold CLI matrix
  still unloads as designed. No new hardware eligibility follows.
- **Item 31, batch-only pipelines.** `e4c4ee99` passed all 103 tests
  in `mruqv9HS`. Each of 33 instrumented Mac requests started with ten
  fewer validated states. First Custom model construction compiled 61 in
  a median 2.95 ms. Design reused 61 and Clone added nine. The first batch
  session created ten states in 0.50–0.54 ms across three runs (including
  `FEdHMrmG` and `xYSxZFVA`). Two further sessions per run reused all
  ten. Missing the tenth state failed batch creation and preserved the
  single path. The 66 fixed Mac requests matched. Paired median elapsed
  changes were within 0.33% and first audio varied by direction. Count
  fewer unused states on single requests without claiming a startup gain.
- **Item 32, no additional page advice.** `71b627bb` compared 24
  counterbalanced fresh mappings on the Mac in `e8agZX60`, `kX2w2XtH` and
  `DaCfVITd`. A 4,734,976-byte hint for the first projections saved time
  on 12 of 24 pairs. The median paired cost to first generated code grew
  by 0.17 ms. Task faults rose by 289 at the median with no fall in page-ins.
  All first codes matched. All 27 hinted trials including warmups used the
  projections. The existing wake already covers these ranges. Keep new
  mappings demand-paged. This shared file-cache test cannot establish
  cold-boot cost, energy or behavior on a lower-tier device.
- **Item 33, prompt tails.** At `a450048a`, `9qGIhO6d`, `4ZqACzsx` and
  `cNT8R22M` compared 1,386 paired GPU timings. All tested output bytes
  matched. A branch in every tile increased median time by 13.62% across
  18 observed length and matrix combinations. A separate final dispatch
  cut the median by 12.90% across 14 eligible combinations. Thirteen
  improved in each run. The candidate uses the latter path for wide
  quantized projections through 128 rows on Apple10 or newer. Preserve
  the original tile on a capability failure or outside those bounds.
- **Item 33, integrated check.** At `8f71ff46`, all 107 installed
  tests passed (`jhfdk6TY`). All 66 fixed requests and all 29 stage
  comparisons (`1abd9a54`) matched. Against `e4c4ee99`, the nine
  ordinary warm Built-in requests reached decoded audio a paired median
  6.31 ms earlier. Per-run median CLI elapsed changes were −0.15%,
  +0.44% and +0.29%. No general throughput claim. Against `1408f21f`,
  all 16 eligible prefill timings in the 29-request set were faster
  (median −9 ms). The other 13 had a zero median delta. The installed
  tests also found gains on 200 and 263 rows. Test the extension through
  eight full groups with a partial ninth. Keep full tiles beyond that.
- **Item 33, extended prefixes.** `9227b9b6` covers the observed
  200- and 263-row Clone prompts. At `2185922a` all 66 fixed requests
  matched and the 29-request run `277f977d` preserved every stage and
  output. Versus the 128-row cutoff at `8f71ff46`, all six newly
  eligible prefill times decreased (paired median −10 ms). Versus
  `1408f21f`, all 22 eligible cases improved by a paired median of
  8.93%. The seven others had a zero median change. One ordinary run
  included 58.70 MiB peak compression. Keep all three, with median
  elapsed deltas of +0.11%, −0.48% and −0.34% vs the 128-row cutoff.
- **Item 34, preview measurement.** `2185922a` adds internal iOS
  diagnostics only. It compares post-trim frames with the queue at
  scheduling and the engine delivery count. It records a coarse route
  and estimates node origin from the first observed player clock. The
  summary rejects discontinuities, bad clocks and missing final chunks.
  Both shipping and unsigned diagnostics SDK builds passed. Keep existing
  autoplay and buffering. The earlier stress replay lost margin in 14
  of 20 cases. A physical, fixed-route UI run is still needed.
- **Items 35 and 36, mapped ownership.** On `4521559f`, all 111 installed
  and synthetic tests passed in `sK09sEGN`. Each of the three backbones fit
  three aligned views at a simulated 512 MiB per-buffer cap. All 16 fused
  offsets on each remained inside the owning view. A 256 MiB cap is still too
  small for one tensor. The mapped and staged `gpuAddress(for:)` overloads
  taking a tensor descriptor now throw on incompatible offsets. The name
  overloads and the production mapping policy are unchanged. Across 30 pairs
  in that run, `jsFh1f5A` and `wzjeG6KN`, dropping the text table saved
  315.31 MiB of idle Metal allocation. The median changes in physical footprint,
  faults and page-ins were zero. Reopening was slower in every pair by a
  median 2.75 ms for 64 token lookups. Keep the table.
- **Item 37, attention experiments.** The transactional 512-row page test
  checked rollback, address stability and full history through 4,096 keys.
  The paired comparisons at `08f6a08f` and `ed062a37` separated page layout
  from indexing. Fixed-shape FP16 indexing on continuous storage improved
  16 of 17 lengths in all three runs. At `cea65954`, `cSvicint`,
  `0b2Dngdz` and `0auiYKns` matched all 546 positions in two independent
  28-layer Talker histories. The 504 timed pairs reduced GPU time by 1.68%
  and elapsed time by 1.62% at the order-balanced median. This only measures
  the Talker forward pass. Keep the current cache allocation, full history
  and reduction order. No lower-tier memory qualification follows from
  these tests.
- **Item 37, specialized linear attention.** All 113 tests passed on
  `97cbc99a` in `U08CAi6b`. The production and fallback shaders also ran
  in `dcUIDpXw` and `ddn4srGn`. All 546 logits and hidden-state comparisons
  matched. In 504 timed pairs the median change was −1.57% on the GPU and
  −1.53% elapsed, balancing the two launch orders. At 1,504 positions the
  changes were −4.10% and −4.01%. The dispatch test selected the specialized
  entry only for single-row linear FP16 on Apple10 or newer with the measured
  layout. All 66 ordinary and instrumented requests matched. Against
  `2185922a`, the three ordinary sets changed by +0.45%, +0.01% and −0.06%
  in paired median CLI elapsed time. All 29 warm checks in `1515be4d`
  matched. The three long Clone cases matched both controls at unchanged
  observed Metal peaks. Ordinary request times moved by −2.69%, −1.77%
  and +1.47% versus the earlier long controls on `1408f21f`. Keep the
  bounded specialization. Avoid a general throughput claim.
- **Item 38, streamed audio retention.** All 113 installed-model and
  synthetic tests passed on `8271d758` in `gSu1O8k0`. All 66 short
  checks, 29 warm fingerprints and six long comparisons matched. A full
  stream consumer can now omit the second array of raw PCM. This avoids
  5.21 and 5.57 MiB of retained sample data on the two long streams.
  The whole-take path keeps the array. Against `97cbc99a`, kernel
  peaks moved by −11.49, −3.87 and +1.44 MiB on those streams and the
  whole take. Observed Metal peaks were unchanged. Short CLI median
  elapsed changes ranged from −0.26% to −0.08%. The allocation change
  is deterministic. Peak footprint and speed depend on the run.
- **Item 39, batch placement trial.** All 114 tests passed on `740cc0ce`
  in `rJaKm78i`. The installed comparison also ran in `t3FkALIY` and
  `SzhM9ZCL`. A deliberately favorable four-row schedule with known
  caps dispatched 44 row steps instead of 55 for 36 active steps. After
  dropping the two warm-up rounds per run, nine order-balanced pairs
  put median preview, lead completion and total times at −0.22%, −2.22%
  and −3.80%. Audio, codes and delivery matched. Projecting actual lengths
  from the two retained screens grouped by voice, the heuristic would
  increase row work in 23 of 155 complete groups, up to 31.26%. Exclude
  the incomplete quartet containing the recorded refusal from this
  arithmetic only. Remove reordering. Bounding the active interval instead
  would reduce work for 107 groups and leave 48 unchanged.
- **Item 39, bound batch work to active slots.** On `c4a4c285`, all
  114 tests passed in `3Qs8oUtT`. Across that run, `zSShRYYZ` and
  `9zz5tdiG`, all 120 same-input pairs matched codes, entropy, EOS,
  decoder PCM, delivery and completion order. Each timing comparison
  drops the first two rounds of eight and pairs opposite launch orders.
  Median total time fell by 1.95–10.26% on the four affected schedules
  with 36 of 36 paired wins. With no prefix to skip it changed by +0.06%.
  First audio and lead completion stayed within 0.43% at the paired
  medians. The fixture uses installed weights and forced short caps.
  The original shell check exited after the tests because the runner
  changed in use. Both host suites passed the stable rerun. The first
  real speech fixture preparation lacked NumPy in the default interpreter
  (`8637113c`). Use the selected project interpreter for the new run.
- **Item 39, natural stops.** At `c4a4c285`, optimized fixture
  `AG2sc8sD` and run `7b96e3a4` compared 120 built-in voice requests
  individually and in 30 groups of four. Every request stopped at EOS.
  All 16,015 generated groups, sampling digests and 30,748,800 unmarked
  samples matched. The projected active interval saves 2,206 of 18,934
  dispatched row steps across 25 groups, with five unchanged. This is a
  direct engine fixture. The host text pipeline, watermark and RF-57
  comparisons have separate controls.
- **Item 39, production batch.** The public path on `2475ac2e`
  runs the interval between the first and last active slots, preserving
  gaps and the original Talker history. The trial switches are gone.
  All 113 installed and synthetic tests passed in `iGBmxdzu`. The 87
  synthetic tests in `YF8WqDdr` include every nonempty mask, both cache
  precisions, growth, rotating rollback and the exact lead stream for
  two, three, four and six requests. The optimized `2LxwkVnH` run
  (`90be1a14`) matched `AG2sc8sD` on all 120 natural stops, codes,
  sampling diagnostics, raw samples and callback order. After the first
  group, 23 of 24 affected groups finished faster. Across all 29 warm
  groups the paired median total time fell 2.13% and the sum fell from
  145.31 s to 142.11 s. First audio and lead completion moved by +0.52 ms
  and +7.85 ms at the paired median. The five groups without leading
  idle rows also had slightly higher preview and lead times. Treat this
  as throughput evidence from two sequential runs on one Mac.
- **Item 40, sustained use.** The diagnostic build at `13a0f724` compiled
  separately and the shipping SDK build passed its executable scan. Opt in
  to one cold and 40 warm requests on one paired phone. Check repeated
  marked PCM, finish reason, request, code count, Fast QC, memory and peak
  thermal readings. A missing or critical peak stops the sequence. Keep a
  partial record even if the last WAV fails verification. The command
  omits private inputs on timeout. Keep this workload separate from
  routine checks. It provides no playback, energy or eligibility verdict.
- **Fixed-seed comparison at `13a0f724`.** The optimized Mac executable
  (`141abb33498d` prefix) matched the single-take controls at `161eee65`
  and Clone at `833c8f95` on both seeds. For seed 40 both registered
  screens returned `MATCH` (144 and 192). Across seeds 40 and 41, 671
  outputs matched all 57,714 code groups, intermediate evidence, 109,202,400
  marked samples and QC. Clone request 92 at seed 41 repeated the verified
  generation-limit refusal. There was no replacement. The combined 336
  primary comparisons took about 13 minutes after building. The second
  seed added about 14 minutes. Score reuse for the primary seed verified
  existing results without fresh scoring or a new evaluator receipt.
  The original transcription errors and independent `NOT_ASSESSED` remain.
- **Warning recount.** The long-form runner with segmentation disabled
  had hidden warnings from single-take summaries. The underlying
  versioned QC records were intact. Rechecking all six comparisons
  preserved the 1,741 input files, every measured value outside warning
  totals, and both candidate decisions. For each build the single panel
  had 28 and 26 warned takes and Clone had two per seed. Preserve old
  reports before [recomputing from retained evidence](reference/qc.md#exact-metal-4-comparisons).
- **Combined result on M6.** The same CLI matched all seven checks
  for 156 cases from the `a37fc04c` audit, including the 29 actually
  forced iPhone-policy requests. The original flag-only run is excluded.
  In order, final runs were `bc680e32`, `27c96f92`, `0006a75c`, `0b1f769b`,
  `b353987d` and `563375d2`. All 54 warm streaming and 54 warm whole-file
  pairs finished sooner. Paired median end-to-end times fell 6.42% and
  6.62% respectively. For warm streaming the first decoded frame arrived
  16.4 ms earlier at the paired median. Audible latency was not measured.
  Across the streaming runs peak Metal allocation fell from 2,702 to
  1,995 MiB, peak sampled footprint from 520 to 444 MiB and the kernel
  peak from 522 to 476 MiB. These measurements overlap. All nine long
  cases matched `40e12d04`, including the 49.28-second reference in
  `04e6adf2`, `168d7fc5` and `ff0cdd87`. Keep estimates specific to this
  Mac and workload. The two builds were measured in separate sessions.
- **Cold start limit.** After explicit unload, Voice Design reached
  first decoded audio 80.5 ms later at the median of two streaming
  pairs. Its model load grew by 91.4 ms. In two more ordinary 11-take
  trials (`e713196b`, `0cbe3e28`) it loaded in 282–284 ms, down from
  348 ms in `27c96f92`. Three alternate feedback runs (`2bd7e42f`,
  `fe2b7949`, `2999daf0`) spent 254–279 ms opening the tokenizer at
  that boundary. All 55 extra requests matched. Avoid a general claim
  about cold latency, task CPU or energy. Live switches have different
  lifetimes from forced unloading.
- **Item 30 follow-up, tokenizer validation.** The cold-load check above
  prompted two isolated experiments. `399a5dfa` checked one ASCII space
  using UTF-8 slices. `0031527c` scanned once. The controls split at the
  Unicode scalar U+0020. All 151,291 installed rules and 2,197 synthetic
  strings agreed. Each variant won all 36 alternating pairs. Median
  savings per full table were 7.7–8.3 ms with slices and 8.4–8.7 ms in
  the single pass (`b3a2a858`, `9474c612`, `b7727e0b`). Use the single
  pass for legacy strings. Leave two-element arrays, the tokenizer
  implementation, valid rules, ordering and both cache identities alone.
  The fast test includes malformed and Unicode fields. The opt-in fixture
  verifies the installed table after its model transitions.
- **Mac verification after tokenizer validation.** At `043a622f`,
  three optimized fixture runs (`2e370616`, `b7e51483`, `32ceb411`)
  checked 60 transitions and the installed merge table. Against the
  three runs at `0031527c`, median tokenizer time went from 581.9 to
  570.2 ms on first use and 252.0 to 245.9 ms after unload. Live reuse
  stayed near 3.1 ms. These are sequential runs. The isolated comparison
  above better separates validation cost.
- **Final paired controls on M6.** Executable `d70087742b9d` reproduced
  the same 671 outputs, 58 warning outcomes and one generation-limit
  refusal across both seeds. All 109,202,400 marked samples matched.
  Both primary decisions were `MATCH` with verified score reuse.
  The six benchmark runs `c1d04a78`, `476bdeba`, `84e868dc`, `7282eda6`,
  `126a1d9c` and `801d8416` matched `a37fc04c` across the same 156 cases.
  All nine long cases matched `40e12d04`. For the 49.28-second reference
  in `b2e25fff`, `34411747` and `adb2f473`, peak kernel footprint fell
  from 720, 720 and 435 MiB to 621, 568 and 341 MiB respectively.
  All 54 warm streaming and 54 warm whole-file requests finished sooner.
  Paired median elapsed time including setup fell 6.87% and 7.23%.
  Streaming first decode was 17.8 ms earlier on warm requests. Cold
  Design split one faster and one slower, with a 6.8 ms median delay.
  Peak streaming Metal allocation fell from 2,702 to 1,995 MiB, sampled
  footprint from 520 to 468 MiB and kernel peak from 522 to 500 MiB.
  These are overlapping measures. No acoustic, energy, release or new
  physical device qualification follows from this Mac comparison.
- **Wireless iPhone 17 Pro at `a29a6bae`.** The four ordinary cold
  cases were Built-in Voice `df706f11`, Voice Design `8f3ed481`,
  transcript Clone `76685163` and speaker-only Clone `36af9ae1`. Both
  Clone cases used the same synthetic enrollment. All four agreed with
  `1c7e8ef9` and `1b16079d` on the request, group count, 1,120,320
  marked samples in total, Fast QC and EOS. Peak sampled process charges
  were 205, 211, 243 and 206 MiB. Metal peaks were 1,784, 1,790, 1,962
  and 1,808 MiB. These measures overlap. The first Built-in Voice preview
  arrived at 2,475 ms versus 2,321 ms on the original build. The other
  three arrived earlier. One cold take per case cannot establish a trend.
- **On-device diagnostics.** All ten parity fields in `bd9d27e0`
  matched `31ddfca6`. Feedback `83669ee5` and counters `06928a1a`
  covered 148 of 148 submissions each and all ten selected counter
  frames. Median decode GPU time was 28.56 ms with feedback. The
  28.81 ms CPU wait overlaps GPU work. The counter medians were
  15.28 ms for Talker, 0.095 ms for sampling and 13.27 ms for the
  predictor. The three instrumented takes reproduced the ordinary
  Built-in Voice output. Use ordinary runs for performance comparisons.
- **Offline timing replay.** Both instrumented takes above cover 122
  adjacent pairs of decode submissions. In feedback and counter order,
  median uncovered queue time was 0.357 and 0.342 ms. For nine pairs
  immediately following Mimi it was 3.084 and 3.038 ms, versus 0.336
  and 0.334 ms for 112 pairs following another decode. One pair followed
  prefill. Investigate the handoff at chunk boundaries before changing
  submission depth. CPU wait includes GPU work. These two observations
  do not support a general saving of 1.5–2.5 ms per frame.
- **Retained memory.** All nine requests in `92a3e70b` passed.
  Both retention gates measured zero maximum positive growth relative
  to the first end reading in each mode. The highest sampled charge was
  314.19 MiB on warm Clone. It ended at 184.11 MiB. The peak Metal
  allocation across the run was 2,001.36 MiB. There were no pressure
  events. `BKL-97` records the remaining transfer overhead.
- **Live speaker playback.** In focused XCUITest `6d1d16a9`, the six
  Built-in Voice and Voice Design streams together queued all 44
  published chunks with zero reported underruns or continuity failures.
  All four named screenshots were reviewed. In the
  [stress replay](reference/ios-device-testing.md#live-preview-timing),
  two chunks would start playback 570–589 ms earlier. Five margins were
  negative and the sixth was just +1.4 ms. Applying the same stress
  from each actual three-chunk schedule left 1,323–1,336 ms. Keep the
  start policy. The simulations do not measure audible onset. Use a
  new measurement version 5 baseline for future published iOS UI
  generation comparisons. This focused result stayed local.
- **Sustained Built-in Voice.** Local run `b110b0e0` completed one
  cold and 40 consecutive warm requests in 1,598.64 seconds with
  Auto-Lock enabled. Each 900-character request produced 766 groups
  and identical marked PCM (1,470,720 samples, 61.28 s). All reached
  EOS and passed Fast QC. The device recorded each output digest and
  the Mac verified the final retained WAV. All 63 wireless requests passed
  the marking peak checks. There were no memory pressure events.
  No result was published.
- **Sustained timing.** The request clock includes generation and
  telemetry sync. Warm median, p95 and maximum RTF were 0.656, 0.729
  and 0.742. The first and last ten warm takes averaged 33.03 s and
  44.02 s. Decode accounted for 10.53 s of the 10.99 s increase.
  Peak thermal states were nominal for seven takes, fair for twelve
  and serious for 22. There was no critical reading. Peak sampled
  process charge was 394.27 MiB. Minimum reported headroom was
  5,749.73 MiB. This single headless sequence establishes neither
  energy cost nor sustained speaker performance on older devices.
- **Cross-device limit.** Mac control `32f36a30` at `043a622f` and the
  last phone WAV matched on length, generated group count, chunk
  count, EOS and both Fast QC verdicts. The model identifiers and
  manifest digests differed. Sixteen of 1,470,720 signed PCM16 samples
  differed by one step each. Keep this observation outside same-device
  parity and independent accuracy qualification.
- **December 12–13 remediation.** The review of `8bb7345b` covered 56 findings in nine
  groups. Local work addressed 55 and held one. `543f4261` fixes both original release
  blockers. Each batch line owns its output path, and CLI replay checks the actual WAV.
  `5f3e0779` protects partial results, ordered source indices and long-form recovery.
  Further changes cover cancellation, derived caches, StoreKit and model transfer races,
  QC and benchmark evidence, Metal, website interaction, development checks and test
  isolation. StoreKit and transfers have controlled regression tests. If storage fails during
  both transfer permit revocation and the terminal state update, a live row can remain.
  Preserve the diagnostic in that case.
- **One held change.** The RF-57 tokenizer screen rejected the 96 additional merge rules
  (N08). The pilot at `52ba991a` was inconclusive. The registered replication (`13d1d776`)
  found that `e41e265d` matched 401 reference inputs but increased gross failures from 26 to
  85 and refusals from 1 to 3 across 896 affected attempts. All 224 control pairs matched.
  `27298d3a` restored the six files byte for byte. Keep the previous tokenizer. This decision
  leaves the earlier Mimi cache adoption intact.
- **Wireless iPhone.** Use [wireless testing](reference/ios-device-testing.md#wireless-testing-and-benchmarking)
  after pairing. Check `scripts/ios_device.sh connection` before a lane. Only Instruments needs
  USB. Never operate iPhone Mirroring. On `3ed96b4c` the paired phone passed the optimized
  local engine probe (`780105a8`), the fixed-seed cold and warm UI benchmark (`d8539f2a`),
  two startup and delivery checks (`1e30dfc4`), foreground cancellation and recovery
  (`e2e96e6d`, advisory clipping parked in BKL-100) and startup Retry (`7917cfcd`).
  The two startup conditions differ, so they cannot establish a speed change.
  The [Auto-Lock procedure](reference/ios-device-testing.md#explicit-screen-protection-after-device-work)
  ended the authorized device session. The independent CoreDevice check confirmed the lock.
- **Clone foreground exit.** `350e719d`, `c4ff3cbc`, `6e00e7fc` and `f9e75b94` exposed missed
  Clone preparation. `2847f4e8` removed competing model-only work. The trace at `c8ea594e`
  still showed two reference requests 10 ms apart. `8126d3d1` waits for cancellation to
  finish and rechecks the selected voice. Wireless `9ce5c39f` passed both first-pass
  interruptions. One Clone request entered preparation before deactivation and returned to
  idle. Neither interruption caused a new crash. Both return screens were reviewed.
- **UI evidence.** Mac `25a16d05` included the desktop. Skip the 56 automatic iPhone frames
  from `350e719d` because their scope is uncertain. These captures stay private. `5f80a8f1`
  scopes Mac evidence to foreground windows. `dd3c56f7` disables automatic development iOS
  screenshots and checks the app is in front for failure capture. Triage recognizes named
  failures even in earlier indexes. Check `screenshots/index.json` after each run.
- **Mac UI.** Focused benchmark `c4bfbbfa` on `3ed96b4c` covered cold and warm generation.
  The full warm playback capture had no dropouts or underruns. On `b771e77f`, `f82a8260`
  verified navigation while busy and two lines saved once each. Recovery `c7a16f67` kept
  the unreadable journal intact through Retry and confirmed Discard. Exclude the RTF from
  `c1e70ab1`. Its summary used the revised duration. Its unfiltered History frame was
  excluded from review. On `623c31ec`, isolated run `9b4de700` passed with three segments,
  three memory matches and three reviewed window images. The first join took 21.8 seconds
  for 161.8 seconds of audio. The revised WAV ran 163.0 seconds. The new digest and frame
  checks at `98859f94` reproduced the report from both retained files without a rerun.
- **Website playback.** A landscape WebKit run reported zero on pause after 0.056 seconds.
  The same clock correction occurred with a plain muted audio element. `2bd8bb44` tests
  pause and resume from one second into the clip and checks for seeks and reloads.
  Both browsers caught all three injected failures. The full site check passed 25 Node
  tests and 66 browser cases. Six desktop-only cases skipped mobile profiles.
- **Verification.** The seven checks for `98859f94` passed. The Python suite passed 3,320 tests
  and 4,968 subtests with one skip. The Mac suites passed 2,055 core and 32 runtime tests.
  The default run skips the opt-in model test. It passed separately on an earlier revision.
  Pyright reported 67 known findings and no new ones.
  Earlier native checks included 63 synthetic Metal tests and 73 tests with installed weights,
  two AudioSeal parity checks, optimized host tests, Thread Sanitizer and Main Thread Checker.
  The offline and browser rechecks cleared all 15 and 8 reproductions respectively.
  Revalidating 483 benchmark records left tracked history unchanged. The 98 comparable
  pairs preserved the trends of all 2,675 measurements.
- **QC continuity.** The offline pass on `ios-language-bench-20261212-094851-ae4b` covered 23
  generated recordings across ten languages. The strict gate returned `4` (`NOT_ASSESSED`).
  Recalibration on `controls-20261213-233211-d612` verified the original 1,600 recordings
  in order and all five evaluators completed without errors. All 56 human reference
  tables and held-out results match v1. The generated pool paths expired. The 39 retained
  blind synthetic copies match their hashes. The language adapter now preserves the stopping
  reason. Rebuilding the manifest restored 23 verified EOS values and left all other
  fields intact. The four pauses under 400 ms still lack an excerpt measurement.
  After committing the calibration at `cd30bc33`, `qc-takes-20261213-234127-9eef`
  reproduced the previous evaluation across all seven historical batches. All 39
  inputs matched. The 34 warning and 22 report-only combinations are unchanged.
  The scoring run preceded its evaluation, so its own gate remains unassessed.
  After `833c8f95`, the verified language replay `ios-language-bench-20261213-234354-c048`
  restored all 23 EOS values. Its strict gate still returned 4 with 78 of 154 required
  decisions incomplete. On the 144-take Mac pilot, full offline evaluation
  `quality-screen-20261214-003534-f19f` cleared the restricted run's 114 missing phone and
  speaking-rate inputs. All eight roles completed. The gate returned 4 with 412 of 1,008
  required decisions incomplete, including 408 unqualified thresholds and five missing
  pause excerpts with one overlap. No failure-level flag was observed.
  The 192-take Clone run `quality-screen-20261214-012226-c0f6` finished all eight
  roles without evaluator errors. The gate returned 4 with 510 of 1,344 required
  decisions incomplete. There were 400 unqualified thresholds and 144 unavailable
  pause excerpts with 34 overlaps. The full replication run
  `quality-screen-20261214-021456-bd5a` reproduced the 144-take pilot totals, including
  39 warnings, 65 report-only flags, zero evaluator errors and the same incomplete gate.
  Keep the earlier thresholds and evidence. These checks establish neither
  listening quality nor watermark recovery. See [QC procedure](reference/qc.md#models-and-runtimes).
- **Next.** Keep release qualification on a committed source. Use [testing routes](reference/testing-runbook.md)
  and [promotion requirements](reference/quality-promotion.md). Check the actual Git status
  before considering any queued work. Push, tag, signing, distribution and App Store actions
  each require explicit authorization.

### December 11 (`R400-09` Metal 4 RTF optimization Phases 0 through 5 complete, RF-57 `ADOPT`, Mac memory qualification PASS)

- **Metal 4 RTF optimization suite on `main` (through `27df688e`):**
  - **Phases 0-2 (`7159273d`, `Reviewed-by: vocello-swift-review`):** Mimi 96->1 output conv, precomputed SnakeBeta LUT + fused `postSnake`, unified `4/8, 5/10, 7/14` chunking, `warmResidency()`, 256-thread AudioSeal SkipLSTM, 128-bit `packed_uint4`/`packed_float4` Talker GEMVs, XOR-swizzled `xNorm4`, Code Predictor Pass 0 `r2` fusions, and 2-out/sg zero-TG-SRAM GEMVs.
  - **Phase 3 (`7d0977ca`, `Reviewed-by: vocello-swift-review`):** fused `vocello_talker_cp_fused_qk_rope_kv_sdpa_f32` (-75 dispatches/barriers/frame), `vocello_talker_cp_sample_and_embed_f32` (-14 dispatches/barriers/frame), and zero-blit split-history Mimi streaming (`histLen` + direct `hist` binding + concurrent `saveTailOnly`).
  - **Phase 4 (`72a5bad2`, `Reviewed-by: vocello-swift-review`):** Apple10+ strict-FP32 NAX Mimi kernels (`mpp::tensor_ops::matmul2d`, `relaxed_precision = false`), bounded 3-slot `MTL4CommandAllocator` ring (`maxInFlightSubmissions = 2`) with sequence-aware `CommitFeedbackTracker`, and async Mimi/Talker streaming overlap.
  - **Phase 5A & 5B + Self-Contained Cache v2 (`2b4fb179`, `de9dede3`, `27df688e`, `Reviewed-by: vocello-swift-review`):** purgable, iCloud-Backup-excluded (`2.23`) read-only `MAP_SHARED` self-contained v2 derived weight cache (`233.7 MB`, `0 B` added dirty RAM) packing pre-transposed FP16 Mimi decoder matrices alongside verbatim FP32 auxiliary tensors (RVQ codebooks/usage, biases, norms, layer-scales, `dwConv`, `outputConv`) with Apple7-9 SIMD and Apple10+ NAX `float x half -> float` kernels (`*_w16`), allowing `Metal4MimiDecoder` to release the `682.3 MB` `speech_tokenizer/model.safetensors` `MTLBuffer` immediately after init. Pre-registered `RF-57` single quality screen (`mimi-derived-fp16-cache-single`, `144` takes/arm across 6 strata, seedSet 20 vs 21) returned **`ADOPT`** (144/144 identical durations, 0 gross failures, self-test noise-floor shares `0.404` / `0.212`, paired deltas `-0.000248` WER and `+0.000063` speaker spread), promoting the derived FP16 Mimi cache to default on macOS and iOS (`QWENVOICE_MIMI_DECODER_WEIGHTS=fp32` via the internal runtime diagnostics gate on macOS). `PowerBeef02/*-hybrid-attn` weights remain untouched (`0 B` model re-download).

The source IDs below come from the run records. RTF is wall time divided by audio
duration. Memory results use maximum kernel footprint across takes. Warm results use
medians. A later documentation or benchmark commit does not inherit release qualification.

- **Mac development evidence** (`QVOICE_LEAD_ONLY=1`)
  - The full macOS gate `mac-gate-20261211-071031` on `27df688e` passed preflight, project
    checks, build, tests, crashes, benchmark and history. The
    [engine record](../benchmarks/runs/engine-generation/mac-gate-bench-20261211-121238-79535b18.json)
    has five warm medium takes with median RTF `0.2297` and first chunk `146.8 ms`.
  - The [three-mode retained-memory run](../benchmarks/runs/memory-qualification/mac-memory-qualification-20261211-100306-f2a59e3d.json)
    was on `de9dede3`. All 11 takes passed. In Built-in Voice, Design and Clone order, warm
    RTF was `0.226 / 0.225 / 0.248` and peak footprint was `316 / 329 / 346 MiB`.
  - The checkpoint also recorded passing `VocelloMetal4Core` tests (including 11 Mimi tests),
    `scripts/dev.sh ios --fast`, the executable scan, `scripts/macos_test.sh tsan` and
    `scripts/runtime_security_contract.py --check`.
  - Mac XCUITest used `549fca6f` for benchmark and `bb98d93b` for perf and localization.
    - [Mac UI benchmark](../benchmarks/runs/ui-generation/macos-xcui-benchmark-20261212-010336-b34627be.json)
      passed 29/29 with no refusals. The stall gate recorded median 56 ms and maximum
      248 ms against a 600 ms limit. Review covered 3 screenshots. In short, medium and
      long order, warm RTF was `0.309 / 0.242 / 0.231` for Built-in Voice,
      `0.372 / 0.242 / 0.234` for Design and `0.366 / 0.285 / 0.243` for Clone.
      Peak footprint by mode was `368 / 397 / 522 MiB`.
    - `macos perf` (`macos-xcui-perf-20261212-013146-c1e2a145`): **12/12 PASS** (`idle-baseline = 0.0 ms/s`, `settings-scroll = 0.003 ms/s`, `composer-typing = 9.53 ms/s`, `generation-active maxGap = 197.36 ms`, `97%-100%` coverage, `0` warnings).
    - `macos localization` (`macos-xcui-localization-20261212-014447-aa3dc5fb`): **PASS** (`107` screenshots captured across pseudolocalized + all 10 locales, spot-checked clean).
- **Physical iPhone 17 Pro development evidence** (`QVOICE_LEAD_ONLY=1`)
  - On `07b1e85d` the [headless engine bench](../benchmarks/runs/engine-generation/ios-engine-20261211-212631-cc7eb5a2.json)
    passed with cold RTF `0.592`, peak footprint `229 MiB` and minimum headroom `5,915 MiB`.
  - The [three-mode retained-memory run](../benchmarks/runs/memory-qualification/ios-memory-qualification-20261211-213016-cfe68b41.json)
    on `07b1e85d` passed all 9 takes. In Built-in Voice, Design and Clone order, warm RTF was
    `0.469 / 0.463 / 0.528` and peak footprint was `341 / 341 / 385 MiB`.
  - The speech asset check (`ios-speech-assets-20261211-213234-00d131b8`) passed.
    On the 10-language run (`ios-lang-bench-20261211-213452-f8c60ffc`),
    `spoken_content` passed 23/23 with no crash. The 15 December recheck
    found zero WER or CER on **17/23 for both** recognizers, 20/23 for
    Qwen ASR and 18/23 for Whisper. These counts include the deliberate
    wrong-hint control. On ordinary requests both were zero on 16/22.
    The legacy on-device assets for German, Spanish, Japanese and Chinese
    were installed. Spanish and Japanese passed `output_gate`. Russian,
    Portuguese, Italian and Korean lacked optional on-device speech assets
    but scored zero on both offline recognizers.
  - On `07b1e85d` the [iPhone UI benchmark](../benchmarks/runs/ui-generation/ios-xcui-benchmark-20261211-214709-3bb2a78a.json)
    passed 29/29 with no refusals and four screenshots reviewed. Medium and long warm RTF
    was `0.488 / 0.479` for Built-in Voice, `0.484 / 0.478` for Design and `0.560 / 0.524`
    for Clone. Peak footprint by mode was `280 / 288 / 376 MiB`.
  - iPhone UI perf on `07b1e85d` (`ios-xcui-perf-20261211-220340-e5ba1eb8`): **12/12 PASS** (`ios-idle-baseline = 0.038 ms/s`, `100%` coverage, screenshot clean).
  - iPhone UI localization on `a285c887` (`ios-xcui-localization-20261212-025523-d0730370`): **PASS** (`524.6s`, `35` screenshots across all locales + `Pseudo AX-XXXL` Dynamic Type, spot-checked clean).
  - iPhone UI smoke on `a285c887` (`ios-xcui-smoke-20261212-030459-af929a7e`): **4/4 PASS** (`testPhysicalDeviceSmokeJourney` incl. forced critical-memory cancel + full unload + post-pressure recovery, `testRecordThenPlayReviewsTheClip`, `testStudioModesKeepTheirDockLayout`, `testZLongFormProjectJourney` `2:17` 3-segment project, `28` screenshots spot-checked clean).
  - On-device crash/MetricKit check (`scripts/ios_device.sh crashes`): **PASS** (`0` crash payloads).
  - The iOS purchase run `ios-xcui-purchase-20261212-025423-6dae2a8d` at `a285c887`
    stopped on `preexistingLocalTransactions`. Keep the failed result. The maintainer
    decides whether to clear the local StoreKit test state.
- **Follow-up recorded December 11 (`R400-09`)**
  1. After maintainer cleanup and a fresh preflight, the optional local fixture command is
     `scripts/ui_test.sh --lead-only ios purchase --retain-result`.
  2. If refreshing the Mac baseline, follow the [three-run procedure](reference/macos-testing.md)
     from one committed source on a quiet host. Keep seeds fixed.
  3. Push `main` and cut `v4.0.0` / `v4.0.0-ios.1` only on explicit maintainer request.

### December 10 (`v3.2.1` live across macOS, CLI, and iOS App Store; `v4.0` Metal 4 merged to local `main` and bumped to `4.0.0` build `37`)

- **iOS `3.2.1` (build `36`, `f9ab64b0-9ebc-4e65-9579-cb7d3e914d68`) APPROVED & RELEASED (`READY_FOR_DISTRIBUTION`):**
  - Apple approved iOS `3.2.1` (`PENDING_DEVELOPER_RELEASE`); released manually on App Store Connect via `asc versions release --version-id f9ab64b0-9ebc-4e65-9579-cb7d3e914d68 --confirm` (`READY_FOR_DISTRIBUTION` across `174` territories, including all 27 EU member states).
  - Flipped `config/public-product-facts.json` (`ios.version` -> `3.2.1`), regenerated `docs/readme/download-iphone.svg`, updated `README.md` and `website/` (`index.html`, `PRODUCT.md`, `whatsnew.js`, `IphoneBeta.jsx`, `Limitations.jsx`) so every public surface reflects `3.2.1` across Mac, CLI, and iPhone, archived `release-3-2-1-2026-12` (`R321-09` closed), and pushed `35ddd301` to `origin/main` (triggering Vercel website deploy).
- **Vocello 4.0 (`VocelloMetal4Core`, zero MLX) merged into `main` (`c81eb123`) & bumped to `4.0.0` build `37` (`R400-09`, unpublished candidate):**
  - Merged the 21-commit `v4.0` branch (`5c19a395..d60d7a7d`) into `main` and deleted the merged local `v4.0` branch, removed the temporary `v4.0` branch commit-lint exception, removed the retired `Packages/VocelloQwen3Core/Sources/**/README.md` unrouted glob in `config/quality-promotion-contract.json`, bumped `MARKETING_VERSION` to `4.0.0` and `CURRENT_PROJECT_VERSION` to `37`, set unpublished `candidateRelease` (`4.0.0`) in `config/public-product-facts.json` (keeping public `3.2.1` links truthful until promotion), regenerated `QwenVoice.xcodeproj`, `third_party_attributions.json`, and `docs/INDEX.md`, curated `docs/releases/v4.0.0.md`, and refreshed `AGENTS.md`, package introductions (`Packages/VocelloMetal4Core/README.md`, `Packages/VocelloQwen3Core/README.md`), `docs/ARCHITECTURE.md`, active reference guides, and `README.md` (`What's next for Vocello` preview).
- **Next (`R400-09`):** non-UI `4.0.0` build `37` verification is complete across Mac and physical iPhone 17 Pro (`VocelloMetal4CoreTests` 49/49, `tsan-20261210-135652`, `mac-shipped-20261210-135845`, `release-readiness-20261210-140143`, 3-run Metal 4 `mac-gate-bench.json` baseline + `mac-gate-bench-20261210-194152-0c788041` PASS, `mac-memory-qualification-20261210-190717-c753f735` 11/11 PASS, `macos-engine-20261210-193155-fc2b6a5e` delivery prosody 5/5 PASS, `mac-lang-bench-20261210-194228-edc5cbef` 23/23 PASS, `ios-engine-20261210-194559-153da307` PASS, `ios-memory-qualification-20261210-195402-5a06508a` 9/9 PASS, and `ios-lang-bench-20261210-195554-47550f0d` 23/23 2-family QC v2 ASR `spoken_content=PASS` with 0 crashes; on-device iOS `SFSpeechRecognizer` `output_gate` needs `scripts/ios_device.sh speech-assets` re-bootstrap for ES/JA/RU/PT/IT/KO before exact-tag iOS promotion). Remaining before cutting `v4.0.0` / `v4.0.0-ios.1` tags: Mac and iPhone XCUITest UI windows (`benchmark`, `perf`, `purchase`, `localization`) plus `speech-assets` refresh on the phone.

### December 9 (`v3.2.1` macOS + CLI live, iOS `3.2.1` build `36` in App Review, EU-27 live across `174` territories)

- **macOS + `vocello` CLI `v3.2.1` (`1d0cd995`, build `35`) LIVE & PUBLIC (`2026-12-09T18:57:33Z`):**
  - Signed/notarized/attested candidate built by `Release` (`48202916743`, tightened 2-key `BKL-92` Hardened Runtime entitlements), qualified on exact tag `v3.2.1` (`Xcode 27.2`) across all **7/7** required promotion lanes (`quality-promotion.json` digest `ea202a9b...`, **PASS**):
    1. `macos-ui-benchmark`: `macos-xcui-benchmark-20261209-165600-375ee3af` (29/29, 0 refused, stall gate max `224 ms`, 3/3 screenshots clean)
    2. `macos-ui-performance`: `macos-xcui-perf-20261209-170849-1e1b0106` (12/12, `idle-baseline` `0.0 ms/s`)
    3. `macos-model-download-lifecycle`: clean-tree receipt (`12145fff...`, `pro_custom_speed` 2.23 GB verified)
    4. `macos-engine-benchmark`: `mac-gate-bench-20261209-173306-9167352b` (full gate + baseline bench PASS)
    5. `macos-retained-memory`: `mac-memory-qualification-20261209-172820-55a9f8a6` (11/11 PASS)
    6. `macos-delivery-benchmark`: `macos-engine-20261209-173457-5f34c519` (5/5, `calm.normal` `+2.81`, `happy.strong` `+1.53`, `whisper.normal` `+0.65`)
    7. `macos-language-benchmark`: `mac-lang-bench-20261209-173635-d0cc4e24` (23/23 across 10 languages, 2-family QC v2 ASR PASS; 2 allowlisted advisory `cadence:excess` notices)
  - Promoted publicly via `Promote verified release` (`48379620861` **PASS**, 13/13 verified assets at `https://github.com/PowerBeef/Vocello/releases/tag/v3.2.1`; Sparkle `/releases/latest/download/appcast.xml` verified serving `3.2.1` build `35`).
- **iOS `3.2.1` (`v3.2.1-ios.3`, `21f0e483`, build `36`) QUALIFIED & SUBMITTED (`WAITING_FOR_REVIEW`):**
  - `Release` (`48237550027`, build `36` `3f33caec-8892-49bc-94d7-d4e885175e79`, `VALID`, `APP_STORE_ELIGIBLE`) passed `verify_ios_release_artifacts.py` (`2.5.19`) and TestFlight upload.
  - All **6/6** exact-tag iPhone 17 Pro promotion lanes passed (`quality-promotion.json` digest `011d39a1...`, **PASS**): `ios-xcui-benchmark-20261209-060848-6c976fed` (29/29, 0 refused), `ios-xcui-model-download-20261209-062741-c1663ebf` (receipt `c76502c1...`, 51/51 screenshots clean), `ios-xcui-perf-20261209-063333-5afd0857` (12/12), `ios-memory-qualification-20261209-064756-c3414917` (9/9), `ios-engine-20261209-065118-813d2a28`, and `ios-lang-bench-20261209-071730-b59d5704` (23/23 across 10 languages, 2-family QC v2 ASR PASS).
  - Staged on App Store Connect (`f9ab64b0-9ebc-4e65-9579-cb7d3e914d68`, `MANUAL` release) across all 12 App Info, 12 Version, and 12 IAP (`6809878634` v2 `d8599274-ee32-47e5-8182-b250fd4733b8`) locales with updated `3,894 B` Review Notes and `RF-66` demo video (`80e63562-c42c-48f8-ba54-9edbbc53a7d6`); `asc validate` reported `0` errors / `0` blocking; combined submission `d61904bc-01c4-4702-9a25-c1c02a7f1562` submitted (`2026-12-09T16:47:25Z`, `WAITING_FOR_REVIEW`).
- **EU DSA Verified & EU-27 Live (`BKL-41` CLOSED):**
  - Apple verified EU Digital Services Act trader contact info (`2026-12-09T16:13:21Z`). All 27 EU territories were enabled via `asc` on both Vocello iOS (`6794692745`) and `Design & Clone Export` (`6809878634`); live readback confirmed **`174/175` territories active** (`27/27` EU `AVAILABLE`, only `CHN` excluded).
- **Public Surfaces Flipped & Post-`3.2.1` Backlog Parked:**
  - Recorded all 11 exact-tag `3.2.1` benchmark records (`6` Mac + `5` iOS) in `benchmarks/runs/` and rebuilt `benchmarks/HISTORY.md` (`464` validated records).
  - Flipped `config/public-product-facts.json` (`stableMacRelease` -> `3.2.1`, `candidateRelease` removed, `ios.version` stays `3.2.0` until App Review clears), regenerated all 23 `docs/readme/` SVGs (`anchor 375ee3af`, `memory 55a9f8a6`), updated `README.md` and `website/` (`release.js`, `whatsnew.js`, `Engineering.jsx`, `IphoneBeta.jsx`, `Limitations.jsx`, `FinalCTA.jsx`, `support/index.html`, `PRODUCT.md`, page metadata) for `3.2.1` and EU-27 availability.
  - Closed `BKL-41`, updated `R321-09` (stays `in-flight` until Apple approves iOS `3.2.1` and maintainer releases it manually), and parked `BKL-97`, `BKL-98`, and `BKL-99`.
  - **Next:** push `main` when requested (deploys updated Vercel website), then once Apple approves iOS `3.2.1` (build `36`), release manually, flip `config/public-product-facts.json` `ios.version` to `3.2.1`, and close `R321-09`.

### December 8 (`3.2.1` full engineering, deterministic, website, and Mac/iPhone hardware verification complete; ready for `R321-09` release cut)

- **Git state on local `main` (`11` unpushed commits ahead of `origin/main` `6dc08764`, plus this checkpoint commit; working tree clean, nothing pushed or published):**
  1. `fe3110e9` (`R321-01`): opened `release-3-2-1-2026-12` (`focusLock.plan`), parked `release-first-3-0-2026-09`, and closed `BKL-19`, `BKL-23`, `BKL-33`, `BKL-38`, `BKL-50`.
  2. `58354a62` (`R321-01`): hardened `release_build_number.py` across `-ios` candidate series (`v3.2.0-ios.4` build `34` requires `3.2.1` build `>= 35`), fixed `check_release_notes.py`, hardened `release.yml` P12 handling, extended `supply_chain_contract.py` to `.github/actions/**/*.yml`, routed `config/tsan-policy.json` into Swift CI, and decoupled `Release.ios_version` in `readme_art.py` / `public_facts_contract.py`.
  3. `f4d6941f` (`R321-02`, `R321-03`, `R321-04`, `Reviewed-by: vocello-swift-review`): gated `IOSMLXMetalSubmissionBudget` strictly to pre-NAX `applegpu_g<18>p` phone GPUs (`MTLDevice.architecture.name`); cached eagerly evaluated `TalkerRotaryEmbedding` phase tables with a direct 2-D path; skipped equal-time `AudioPlayerViewModel` ticks; hardened `NativeCloneSupport` cache reuse and artifact preservation (`H-1`); fenced `MLXTTSEngine` memory-pressure trims (`H-2`); made `VoiceClipTranscriber` cancellation race-free (`H-4`); guarded `ReferenceClipRecorder` start reentrancy + UUID filenames (`M-5`); fixed `MacLineBatchRunner` cancel ordering (`M-6`) and `AudioPlayerViewModel` interruption resume (`L-2`).
  4. `55124a73` (`R321-05`, `Reviewed-by: vocello-swift-review`): failed closed on stdout `EAGAIN`/zero-byte/I/O errors (`H-3`), routed read-only `vocello voices list|banks|show` directly to `MLXTTSEngine.readPreparedVoices` (`M-7`), made `history export` without `--replace` atomic via POSIX `link(2)` (`M-8`), guarded `models install` repairs against live hosts + warm MCP unload (`M-9`), and tightened `CLIParser` + MCP schemas (`L-3`).
  5. `3de602fb` (`R321-06`, `R321-07`, `Reviewed-by: vocello-swift-review`): stopped all registered players and `ReferenceClipRecorder` before `IOSAudioSessionOwner.enterBackground()` (`H-5`), gated proactive clone priming behind `cloneConsentAcknowledged` (`M-1`), kept unlocked `IOSExportPurchaseSheet` `Export Now` unblocked offline (`L-1`), sanitized UI error catch sites across 10 languages (`M-2`), fixed `IOSVoiceDesignBriefSheet` scrolling (`M-3`), `IOSSettingsToggleRow` (`BKL-36`), Cancel Download `.alert` (`BKL-68`), `BKL-59`, `NWPathMonitor` Waiting-for-Wi-Fi + transfer accounting (`BKL-39`), failed recording status (`DA-07` `A7-02`), and `iPad16+` 7 GB runtime RAM floor (`BKL-94`).
  6. `86341fee` (`R321-08`): polished website accessibility/contracts, synced post-3.2.0 docs, and closed `PA-18`, `BKL-35`, `BKL-36`, `BKL-39`, `BKL-59`, `BKL-68`, `BKL-94`, `R321-01`–`R321-08`.
  7. `68e0161c` (`R321-07`): bumped `IOSSettingsToggleRow` switch hit-target frame to `minWidth: 45, minHeight: 45` (outer layout `minHeight: 45`) after physical-iPhone `ios localization` caught a `1 px` 3x subpixel rounding miss (`43.67 pt < 44.0 pt`) at `French-Default`.
  8. `371d3e54` (`R321-09`): mid-run pause checkpoint.
  9. `b164b67a` (`R321-07`, `Reviewed-by: vocello-swift-review`): kept `IOSSettingsToggleRow`'s stacked heading readable at accessibility text sizes (plain non-button text preserving `BKL-36`), combined non-interactive `IOSSettingsValueRow` (`iosSettings_storageRow`) for VoiceOver, and hardened `VocelloUISettingsReveal` (`touchSafeRect`, `centerSafeIndex`, `tallSwipeIndex`, stationary escalation).
  10. `553eef32` (`R321-07`): updated `VocelloUITouchScrollAnchor.tallSwipeIndex` to admit viewport-spanning doubled `Pseudo-AX-XXXL` paragraphs when their swipe start clears the dock and top chrome.
  11. `a40a3932` (`R321-06`): aligned `PreparedVoiceRepositoryTests` with the `M-2` sanitized path-free fallback in `VocelloPresentationText.savedVoiceErrorMessage`.
- **Full `origin/main..HEAD` deterministic, lint, contract, Python, website, and build verification PASS (`a40a3932`):**
  - `swiftlint lint --strict` across all touched Swift files: **PASS** (0 warnings).
  - `./scripts/check_project_inputs.sh --local`: **39/39** contract validators **PASS** (`privacy scan: PASS` across 1,957 paths).
  - Full Python pytest suite (`scripts/tests/`): **PASS** (3,169 passed sandboxed + 249/249 passed outside sandbox for process-group/keychain/lock tests, 0 failures).
  - Website (`npm --prefix website run check` with Chromium + WebKit Playwright): `lint` **PASS**, `24/24` unit & rendered-accessibility tests **PASS**, client + SSR build + prerender **PASS**, Playwright `52 passed, 6 skipped, 0 failed` (57.8s).
  - Full macOS & iOS logic tests: `scripts/macos_test.sh test` (`mac-test-20261208-023811`) **PASS** (`VocelloCoreTests` 1,957/1,957 + `Qwen3RuntimeTests` PASS) and `scripts/dev.sh test --ios` **PASS** (17.2s).
  - Native builds & binary hygiene: `./scripts/build.sh cli --version` **PASS** (`vocello 3.2.0`), `./scripts/build_ui_test_bundles.sh all` **PASS** (`VocelloMacUI`, `VocelloiOSUI`, `VocelloiOSPurchaseUI`, `VocelloiOSCandidateUI`), and `./scripts/build_foundation_targets.sh ios --incremental` **PASS** (`iOS executable scan: PASS` for Guideline `2.5.19`).
- **Headless Mac hardware benchmarks PASS (`86341fee`, `-O` CLI, deferred untracked under `build/artifacts/macos/r321-bench/`, zero `benchmarks/` history mutations):**
  - `mac-gate-bench-20261208-041000-a3210001`: **PASS** vs. committed pooled `v3.2.0` baseline (`warm RTF 0.2878` vs. `0.2890`, `-0.43%`; `47.1 tok/s`, `+0.51%`; `mlxPeak 2227.2 MB`; `6/6` `audioQC: pass` + exact Fast-QC/token/frame parity).
  - `mac-memory-qualification-20261208-041200-a3210002`: **PASS** (`retained-memory-v1` max growth `2.88 MB`, `retained-memory-v2` `<= 0.0001 MB`, CP-2 marking peak-equality **PASS**, `11/11` exact Fast-QC/token/frame parity across Custom, Design, and Clone).
- **Physical iPhone 17 Pro (`iPhone18,1`) verification PASS (zero crashes across all lanes):**
  - **3-mode `ios-memory-qualification` (`ios-memory-qualification-20261208-044814-ef51fcf6`, `86341fee`, frozen untracked under `build/artifacts/ios/memory/`):** **PASS** (`9/9` takes in `45s` vs. `65s` on live `v3.2.0-ios.4`, `nominal` thermal 9/9, `retained-memory-v1` `3.42 MB`, `retained-memory-v2` `<= 0.0002 MB`, CP-2 marking **PASS**, `9/9` `audioQC: pass`). Confirmed `R321-02` NAX gate recovery vs. `v3.2.0-ios.4`: Custom RTF `-4.26%` / MLX peak `-335.4 MB` (`2,082.4 MB`), Design RTF `-4.45%` / MLX peak `-448.5 MB` (`2,517.1 MB`), Clone wall `-7.47%` / MLX peak `-381.6 MB` (`2,867.9 MB`), warm `H-1` clone `prewarm` `2-3 ms`.
  - **`ios smoke` (`0` crashes across all journeys and targeted reruns):** `ios-xcui-smoke-20261208-045410-ec3b324a` (`86341fee`, `3/4`: `testPhysicalDeviceSmokeJourney`, `testStudioModesKeepTheirDockLayout`, `testZLongFormProjectJourney`), `ios-xcui-smoke-20261208-051900-509e8880` (`86341fee`, `record-then-play` rerun, `35.5s`), `ios-xcui-smoke-20261208-052055-b5c11047` (`86341fee`, `foreground-exit`, `48.0s`), `ios-xcui-smoke-20261208-185648-f12ae581` (`9ebc3d0e`, `startup-retry`, `5.5s`), and `ios-xcui-smoke-20261208-185750-55b00e90` (`9ebc3d0e`, `background-warmup` `2/2`: `24.9s` + `26.2s`).
  - **`ios localization` (`ios-xcui-localization-20261208-071657-404060ad`, `553eef32`):** **PASS** (`518.7s`, 0 crashes, `35/35` screenshots reviewed across all 10 app languages + `Default`, `French-Default`, `AX-L`, `AX-XXXL`, and `Pseudo-AX-XXXL`).
  - **`ios perf --no-publish` (`ios-xcui-perf-20261208-183853-0e36db2d`, `9ebc3d0e`):** **PASS** (`12/12` scenarios, `7/7` confirmatory ceilings PASS, 0 crashes).
  - **`ios benchmark --no-publish` (`ios-xcui-benchmark-20261208-190217-c6bd03ff`, `9ebc3d0e`):** **PASS** (`29/29` takes, `29/29` QC `pass`, `refused=0`, `29/29` `nominal` thermal, warm medium/long RTF `0.53-0.55` Custom/Design and `0.55-0.57` Clone, `3,161-4,206 MB` min Jetsam headroom, 0 crashes).
  - **`ios purchase --scenario exports` (`ios-xcui-purchase-20261208-191822-09b83dda`, `9ebc3d0e`):** **PASS** (`29/29` StoreKit phases, `complete: true`, `cleanup: true`, restoration verified, `28/28` screenshots clean, 0 crashes).
  - **`ios screen-protection --scenario enable` (`ios-xcui-screen-protection-20261208-192231-1144dbdd`, `9ebc3d0e`):** **PASS** (`16.6s`, 3-minute Auto-Lock restored).
- **Additional macOS UI & concurrency verification PASS (`9ebc3d0e`):**
  - `tsan-20261208-041647` (**PASS**, 0 data races), `mac-shipped-20261208-042104` (**PASS**, `-O` whole-module + TF32), `release-readiness-20261208-042726` (**PASS**, 39/39 contracts + full Python + `mac-test-20261208-042911`).
  - `macos-xcui-smoke-20261208-075104-5a2df881` (**PASS**, 16/16 journeys, `115/115` screenshots clean), `macos-xcui-perf-20261208-093459-0efa1e62` (**PASS**, 12/12 scenarios), `macos-xcui-localization-20261208-094834-9c0a6942` (**PASS**, `107/107` screenshots clean).
- **`R321-09` cut & Wave 1 + `BKL-92` pre-release audit hardening (`3.2.1` build `35`):**
  - `30b72af1` (`R321-09`): installed pinned `xcodegen 2.46.0`, bumped `project.yml`, `config/third-party-attribution-policy.json`, `config/cli-contract/v1/examples/*`, and `config/public-product-facts.json` (`candidateRelease` `3.2.1`), regenerated `QwenVoice.xcodeproj/project.pbxproj`, `Sources/Resources/third_party_attributions.json`, and `docs/INDEX.md`, curated `docs/releases/v3.2.1.md`, and cleared push CI (`48150060887` PASS).
  - Pre-release external audit Wave 1 + `BKL-92` (`Reviewed-by: vocello-swift-review`): added truly read-only `PreparedVoiceRepository.listReadOnly()` + shared lock (`M-02`), symlink-safe `StagedFileCopy.copy` (`M-03`), 12-byte RIFF/WAVE validation in `WAVProvenanceChunk.readInfoFields` (`L-01`), single-fire `!state.forcing` in `CLIProcessSupervisor` (`L-02`), localized iOS download retry reasons (`M-01`), shared `ModelTransferAccounting` + desktop error sanitization + two-phase `ModelDeletionSequence.prepareForOverwrite` / `HuggingFaceDownloader.beforeInstall` overwrite safety (`H-01`, `M-04`), off-main `IOSSavedOutputsDestination` bookmark resolution with pre-copy `folderChoice` guard (`M-05`, `L-04`), `.github/workflows/release.yml` `compile-ios` dedup + `archive-ios` build-number guard (`L-03a/b`), and closed `BKL-92` after empirical Developer ID hardened-runtime testing proved `Vocello.app` loads re-signed `Sparkle.framework` (`OK: EdDSA signature is correct for appcast`) and the shared MLX 0.32.3 runtime executes all three modes with AudioSeal marking without `allow-unsigned-executable-memory`, `disable-library-validation`, or inert `files.user-selected.read-write`.
  - Fresh verification PASS on Wave 1 + `BKL-92`: `swiftlint --strict` (0 violations), `dev.sh test --ios` PASS, `tsan-20261208-184723` PASS (0 data races), `release-readiness-20261208-184858` PASS (39/39 contracts, full Python pytest, `Vocello.app`, `mac-test-20261208-185038`, 0 crashes), `build_ui_test_bundles.sh all --gate` PASS, `build_foundation_targets.sh ios --incremental` + `audit_ios_release_bundle.py` PASS (0 blocking, 0 warnings), and `vocello 3.2.1`. Next: push `main`, wait for `CI required`, replace unpublished `v3.2.1` (`--replace-unpublished`), and cut `v3.2.1-ios.2` (build `35`).

### December 6 (Vocello iOS `3.2.0` live on the App Store across `147` territories)

- **App Store launch (`2026-12-06`):** First-try App Review approval (`958be849-7f34-4dfc-8bfc-500a69ff5cf6` `COMPLETE`; **`Design & Clone Export`** `6809878634` `APPROVED`). Released **`3.2.0`** (build **`34`**, `v3.2.0-ios.4`) manually (`READY_FOR_SALE` / `READY_FOR_DISTRIBUTION`) across **`147` territories** (`CHN` excluded; EU-27 pending EU DSA Trader verification under `BKL-41`). Live storefront: `https://apps.apple.com/app/vocello/id6794692745`.
- **TestFlight sunset:** Public Beta invite link (`Cvp6yCv7`) disabled (`publicLinkEnabled: false`); both active external builds (`27` and `26`) updated with the App Store link and **December 9, 2026** cutoff notice (scheduled to expire Dec 9 at 12:00 PM `America/Toronto`).
- **Public surfaces updated:** `config/public-product-facts.json`, `README.md` (with regenerated `docs/readme/download-iphone.svg`), and `website/` (with refreshed `3.2.0` `ios-studio.png`/`.avif`) now point to the live App Store release. Maintainer posture: hold post-submission refactors and wait on EU DSA approval (`BKL-41`).

### December 5 (Vocello iOS `3.2.0` + `Design & Clone Export` submitted to App Store Review — `RF-16` closed)

**Submitted to App Store Review (`2026-12-05T07:15:55.946Z`):**
- **Combined review submission:** `958be849-7f34-4dfc-8bfc-500a69ff5cf6` (`state: WAITING_FOR_REVIEW`, `2` items submitted together).
- **App version:** iOS **`3.2.0`** (`9b81e984-745c-4fa9-898b-3acd1fee09ea`, `state: WAITING_FOR_REVIEW`, **`releaseType: MANUAL`** / *Pending Developer Release*), build **`34`** (`367ea750-b4dd-415a-9946-bbb66da26f5f`, signed tag `v3.2.0-ios.4` at `a906011f`).
- **In-App Purchase:** **`Design & Clone Export`** (`6809878634`, `inAppPurchaseVersions` `57b996b4-a59a-4eef-b5dc-773e1eebec7f`, `state: WAITING_FOR_REVIEW`, `NON_CONSUMABLE`, `USD 19.99` base / `15%` Small Business proceeds).
- **Territories & EU DSA follow-up (`BKL-41`):** Submitted at **`147` territories** on both App and IAP (`CHN` excluded; EU-27 disabled while Apple reviews EU DSA Trader status). Once EU DSA clears, enable the 27 EU territories on **both** App and IAP together (no new binary or re-review required), and release `3.2.0` manually when approved.
- **In-review discipline:** Never pull or replace build `34` mid-review; answer any App Review questions in Resolution Center first so queue position is preserved. With **`RF-16`** closed, all non-parked items in `release-first-3-0-2026-09` are complete (`focusLock` remains in place until the maintainer chooses to unpark post-submission work).

### December 4 (`3.2.0` staged in App Store Connect — `asc validate` 0 blocking, ready for final `RF-16` submit)

**App Store Connect live state (verified via readback & `asc validate` on `2026-12-04`):**
- **Version & build:** `3.2.0` (`9b81e984-745c-4fa9-898b-3acd1fee09ea`), `PREPARE_FOR_SUBMISSION`, **`releaseType: MANUAL`** (*Pending Developer Release*), **build `34`** (`367ea750-b4dd-415a-9946-bbb66da26f5f`, `v3.2.0-ios.4`, `VALID`, `APP_STORE_ELIGIBLE`) attached.
- **Listing, screenshots & review attachment:** Finalized `en-US` Promotional Text (`160/170`) & Description (`3,782/4,000`), `RF-63` Review Notes (`3,986/4,000` UTF-8 B, `147` territories — `CHN` excluded, EU-27 pending DSA), **5 curated lossless `1206×2622` (`09:41`) screenshots** (`APP_IPHONE_61`, `COMPLETE`), and sample-locked **`2m 28s` (`5.2 MB`) `RF-66` demo video** (`Vocello-3.2.0-iOS-App-Review-Demo.mp4`, `COMPLETE`, attachment `dc7ea971-9f1d-4a59-9aad-e8dc10fa9af9`).
- **IAP `Design & Clone Export` (`6809878634`):** Updated review note + locked `1206×2622` review screenshot (`COMPLETE`) → **`READY_TO_SUBMIT`**, `147` territories matching App (`CHN` + EU-27 disabled), Small Business Program `15%` active (`$16.99` proceeds on `$19.99 USD`).
- **Validation & hosting proof:** `asc validate --ipa Vocello.ipa` returned **`0 errors, 0 blocking`**. Fresh 24 h **`ASR-09`** North America range (`HTTP 206`) & full-digest SHA-256 proof (`HTTP 200`, `2026-12-04T18:09:21Z`, valid through `2026-12-05T18:09:21Z`) saved under `build/artifacts/app-store/`.
- **Remaining action (`RF-16`):** Maintainer confirms the `3.2.0` page in App Store Connect, clicks **Add for Review** attaching `Design & Clone Export` inside the **same** `3.2.0` draft submission (never standalone), and submits. After EU DSA Trader verification completes, enable the 27 EU territories on both App and IAP together (no new binary or re-review needed).

### November 29 (`v3.2.0-ios.4` build `34` `VALID` in TestFlight + `RF-17` PASS + App Store conformance remediation)

**Workspace & Git state:** **Vocello & `vocello` CLI 3.2.0 (build `32`) are live and public** from
signed tag `v3.2.0` at `33e65c15` (`Release` `45914974565` PASS, `Promote verified release`
`45933267704` PASS). **`v3.2.0-ios.4`** (`a906011f`, `3.2.0` build **`34`**, shipping **`RF-65`
Path A** from `a23d28ff` on stock `mlx-swift 0.32.3`) passed GitHub `Release` (`46297018217`), is
**`VALID`** and **`APP_STORE_ELIGIBLE`** in App Store Connect (`367ea750-b4dd-415a-9946-bbb66da26f5f`,
`usesNonExemptEncryption=false`, `minOsVersion=26.0`, ready in TestFlight), and passed all **6/6**
exact-tag `RF-17` promotion lanes (`quality-promotion.json` `bb7027155ed1…` **PASS**; `Vocello.ipa`
SHA-256 `fc3cb9a9…`, `audit_ios_release_bundle.py`: **0 blocking, 0 warnings**). On `main`, zero-rebuild
conformance remediation landed and passed CI (`065f7730` CI `46314298081` PASS; `dbc1d1c3` CI
`46321499057` PASS): live `/privacy/` (GDPR + Quebec Law 25) and `/terms/` (Article 50(4), tightened
iOS IAP clause) verified HTTP 200 on Vercel, `.github/FUNDING.yml` (`ko_fi`) removed (`3.1.1`),
`RF-63` Review Notes updated (`3,844/4,000` B, zero `[URL]`, `~1.2x-1.6x`, `174` territories target),
and EU DSA Trader verification submitted (`En cours de vérification`; maintainer decided to wait 1–3
business days for EU DSA approval so `3.2.0` submits at **174 territories**, `BKL-41`).

**What is verified on `v3.2.0-ios.4` (`a906011f`, build `34`, `3.2.0`):**
- **CI, signed archive & TestFlight processing (`Release` `46297018217`):** push CI `46294418924`
  PASS and `Release` `46297018217` PASS (`CodeQL (swift)`, `Authorize signed release source`,
  `iOS compile-safety`, `iOS archive + App Store export`, Guideline `2.5.19` IPA check,
  `release-evidence.json`, TestFlight upload). Verified candidate artifact saved under
  `build/artifacts/ios/release-candidate-v3.2.0-ios.4/` (`Vocello.ipa` SHA-256 `fc3cb9a9…`).
- **Exact-tag `v3.2.0-ios.4` (`a906011f`, Xcode `27.2`, `dirty=False`) `RF-17` iOS promotion (6/6 PASS):**
  1. `ios-ui-benchmark` (`ios-xcui-benchmark-20261129-184848-8f01b762`, 29/29, 0 refused, `0` warnings, `0.590` warm med RTF)
  2. `ios-model-download-lifecycle` (`ios-xcui-model-download-20261129-190713-6d8de2ef`, receipt `build/artifacts/quality-promotion/v3.2.0-ios.4/ios-model-download.json`, digest `0b81de2d…`)
  3. `ios-ui-performance` (`ios-xcui-perf-20261129-191548-063b4b9b`, 12/12, allowlisted `uiperf.cadence:`)
  4. `ios-retained-memory` (`ios-memory-qualification-20261129-192907-01346013`, `0` warnings, max growth `0.0002 MB / 16 MB`)
  5. `ios-engine-benchmark` (`ios-engine-20261129-193329-80406745`, cold RTF `0.554`, `1.96x`, `0` warnings)
  6. `ios-language-benchmark` (`ios-lang-bench-20261129-194847-3dfd9bf7`, 23/23 across 10 languages via 2-family QC v2 ASR, allowlisted `cadence:excess` / `written-output-warn`)
  - Validated `build/artifacts/quality-promotion/v3.2.0-ios.4/quality-promotion.json` **PASS** (digest `bb7027155ed1a1b45fd1751515a681f1a3e2bf91bcad3bf400925401e5b80b89`).
- **Processed TestFlight `3.2.0 (34)` installed on paired iPhone 17 Pro & initial `RF-15` black-box smoke (`ios-xcui-candidate-smoke-20261130-010433-2bebab70`, preserved):**
  - Maintainer installed processed TestFlight `3.2.0 (34)` over the dev build (verified new bundle container).
  - Black-box `--preinstalled-candidate --scenario all` passed **7/8** (`navigation`, `clone-voice`, `voice-lifecycle`, `long-form`, `one-word`, `record-then-play`, `modes` EN/FR) and all Studio/Settings/AX-XXXL audits (`0` issues), hitting **1** pixel-audit flag in `testAccessibilityAuditsAndLargestText` (`purchase-sheet: Contrast failed [-] audit=1 type=48` on the unlocked thank-you card, `8.12:1` real WCAG contrast; Xcode 27.2 then hung on `sudo -- /usr/bin/true` sysdiagnose after failure and was cancelled cleanly).
  - Root cause: `asc sandbox list` confirmed **`0` Sandbox Tester accounts** in App Store Connect — TestFlight is using the primary Apple ID (which permanently owns `Design & Clone Export` from `RF-12` and cannot clear non-consumable purchase history). Creating **1 United States Sandbox Tester** and signing into **Settings → Developer → Sandbox Apple Account** restores the locked `USD 19.99` sheet for both the clean 8/8 `RF-15` smoke rerun and automated `1206x2622` `ASR-05`/`RF-02` screenshot curation.
  - Note: confirm **3-minute Auto-Lock** is restored on the paired iPhone before leaving it idle overnight (iPhone Mirroring was active at session pause).

**`RF-65` physical 8 GB non-NAX measurement & Path A landing (closed 2026-11-29):**
- AWS Device Farm had no `iPhone 15 Pro` on iOS 26+ (17.3.1/18.1 only), so we ran smoke + 40-take
  thermal soak on the closest 8 GB non-NAX `iOS 26.0` floor devices (`iPhone 16` A18 5-core and
  `iPhone 16 Pro` A18 Pro 6-core; clone-off without `increased-memory-limit`), plus bonus runs on
  `iPhone 14 Pro` (`iOS 27.0`, 6 GB — verified *"Unsupported Device"* gate, 0 crashes) and `iPad
  Air 11` M2 (`iOS 26.1`, 8 GB — verified portrait compatibility mode + model download).
- **Baseline `v3.2.0-ios.3` (`149ee951`) 40/40 warm soak:** zero thermal cliff and zero memory
  creep (`iPhone 16`: `1.529` med `engRTF`, `127.3 ms/f`, `87.9%` CPU, `nominal` 40/40, peak
  `2,494 MiB`; `iPhone 16 Pro`: `1.471` `nom` → `1.482` `fair`, `123.5 ms/f`, `90.0%` CPU, peak
  `2,492 MiB`, `974.2 MB` unentitled headroom).
- **Path A landed (`a23d28ff`, `IOSLiveGenerationPerformancePolicy` in `VocelloiOSPolicies`, stock
  `mlx-swift 0.32.3`, no fork):** raises MLX's iOS Metal command-buffer batching to `160 ops / 400
  MB` before `MTLDevice` init (`overwrite: 0`) and steps down continuous live-generation UI
  animations on 8 GB floor / warm / Low Power devices. 40/40 soak PASS on both phones, outperforming
  a tested 4-file `mlx-swift` C++ fork:
  - `iPhone 16`: med `engRTF` **`1.227`** (`-19.8%`, `102.1 ms/f`), CPU `-38.1%`, `nominal` 40/40,
    peak `2,741 MiB` (0 creep).
  - `iPhone 16 Pro`: med `engRTF` **`1.189`** (`-19.8%`, `99.0 ms/f`), CPU `-40.2%`, **`nominal`
    40/40** (baseline hit `fair` on take 12), peak `2,747 MiB` (0 creep).
- Maintainer accepted the 8 GB non-NAX proxy to close **`RF-65`** and authorized shipping Path A in
  `3.2.0` via **`v3.2.0-ios.4`** (build `34`).

**What was verified on `v3.2.0-ios.3` (`149ee951`, build `33`, `3.2.0`):**
- **CI, signed archive & TestFlight processing (`Release` `46224850186`):** push CI `46222803702`
  PASS, release rehearsal `46222803759` PASS, and `Release` `46224850186` PASS (`CodeQL (swift)`,
  `Authorize signed release source`, `iOS compile-safety`, `iOS archive + App Store export`,
  Guideline `2.5.19` IPA check, `release-evidence.json`, TestFlight upload Delivery UUID
  `5fc58aec-330d-45d8-abae-46651f9698ab`). Read-only ASC readback confirms build **`33`** (`3.2.0`)
  is **`VALID`** and **`APP_STORE_ELIGIBLE`** (`usesNonExemptEncryption=false`, `minOsVersion=26.0`,
  `expired=false`). Verified candidate artifact downloaded locally under
  `build/artifacts/ios/release-candidate-v3.2.0-ios.3/` (`Vocello.ipa` SHA-256 `bed0dd44…`).
- **`RF-15` black-box suite & `RF-12` hand verification on processed TestFlight `3.2.0 (33)`:**
  - `ios-xcui-candidate-smoke-20261129-071704-e57fcbb3` (`--preinstalled-candidate --scenario all`):
    **8/8 PASS, 0 new crashes** (`system-crash-delta.json` `passed`), `28/28` screenshots
    `failure: false` (including `005-candidate-version.png` `3.2.0 (33)`,
    `006-candidate-purchase-sheet.png`, AX-XXXL Studio/Settings with 0 accessibility audit issues
    closing **`BKL-31`**, and `021-ios-smoke-record-review.png` confirming English enrollment
    transcription copy).
  - Maintainer installed TestFlight `3.2.0 (33)` preserving History/Saved Voices and verified by
    hand: Cancel, free sandbox purchase, Restore, and force-quit + Airplane Mode offline owned
    Design & Clone save/share (**`RF-12`** and **`RF-42`** closed).
- **Exact-tag `v3.2.0-ios.3` (`149ee951`, Xcode `27.2`, `dirty=False`) `RF-17` iOS promotion (6/6 PASS):**
  1. `ios-ui-benchmark` (`ios-xcui-benchmark-20261129-074620-147631f6`, 29/29, 0 refused, `0` warnings)
  2. `ios-ui-performance` (`ios-xcui-perf-20261129-083649-3105d131`, 12/12, allowlisted `uiperf.cadence:` warnings)
  3. `ios-model-download-lifecycle` (`ios-xcui-model-download-20261129-083102-bf4d2c1d`, receipt
     `build/artifacts/quality-promotion/v3.2.0-ios.3/ios-model-download.json`, digest `0c0bdaa3…`, `sourceDirty: false`)
  4. `ios-retained-memory` (`ios-memory-qualification-20261129-085001-bf0b4681`, `0` warnings)
  5. `ios-engine-benchmark` (`ios-engine-20261129-085806-40b0f2e1`, cold RTF `0.568`, `1.91x`, `0` warnings)
  6. `ios-language-benchmark` (`ios-lang-bench-20261129-091839-7fb48181`, 23/23 across 10 languages
     via independent 2-family QC v2 ASR `qwen3-asr` + `whisper`, allowlisted `cadence:excess` /
     `written-output-warn`)
  - Validated `build/artifacts/quality-promotion/v3.2.0-ios.3/quality-promotion.json` **PASS**
    (digest `226c4613314580c0177c3c10a81dc6068f1736d460dd5d9d146c46098be8ca67`).
- **Paired iPhone restored:** 3-minute Auto-Lock restored and verified
  (`ios-xcui-screen-protection-20261129-093802-ccccb541`). Note: the paired iPhone currently has the
  dev-signed `149ee951` build installed from the `RF-17` lanes — reinstall TestFlight `3.2.0 (33)`
  from TestFlight before any remaining hand spot-checks or App Store screenshots.

**Next — resume here on the next session to finish Phase 5 (`RF-16` App Store submission):**
1. **Create & sign in 1 US Sandbox Tester (~1 min) → run clean 8/8 `RF-15` smoke & auto-curate screenshots on TestFlight `3.2.0 (34)`:**
   - In **App Store Connect → Users and Access → Sandbox → `+`**, create 1 **United States** Sandbox Tester (`USD 19.99`), sign into **iPhone Settings → Developer → Sandbox Apple Account**, and unlock the iPhone (Auto-Lock `Never` during run).
   - Re-run `scripts/ui_test.sh --lead-only ios smoke --preinstalled-candidate build/artifacts/ios/release-candidate-v3.2.0-ios.4 --scenario all --candidate-origin-attestation "..." --retain-result` for a clean **8/8 PASS** + `0` crashes + automated **`1206x2622` `ASR-05` App Store screenshots** and **`RF-02` live `USD 19.99` IAP review screenshot**!
2. **Finish short hands-on phone checks + `ASR-06` storage/backup proof + `RF-66` demo video on TestFlight `3.2.0 (34)`:**
   - Hand spot-checks (~5 min): VoiceOver (Studio/Settings/Purchase sheet), `AUD-01` Files app "Open in Vocello" while player/recorder is open, `AUD-02` Music/Silent-switch/Control Center/Siri interruptions, `RF-51`/`RF-52` `<10s` live Speech enrollment, `RF-35` Wi-Fi OFF cellular download completion, and Sandbox/Airplane Mode offline export check.
   - `ASR-06` 5-step storage/backup proof (`docs/reference/privacy-storage.md`): local Finder backup (`Manifest.db` read-only proof) + 5-min locked Voice Design re-download + delete & incremental backup + reboot/passcode relaunch.
   - `RF-66` 60–90s physical-iPhone Screen Recording (on fresh TestFlight reinstall so native Mic & Speech prompts + live `USD 19.99` Sandbox sheet are captured) → restore 3-minute Auto-Lock (`screen-protection --scenario enable`).
3. **Check EU DSA Trader approval (`BKL-41`, 1–3 business days) & Apple Small Business Program email (`RF-02`):**
   - Verify portal-only ASC compliance rows: Canada Part XX cleared, **App Information → App Store Regulations and Permits** has no `PENDING_COLLECTION`, and **App Privacy** reads **Published**.
4. **Final ASC `3.2.0` pass & submission (`ASR-11`, `RF-63`, `ASR-09`, `BKL-41`, `RF-16`):**
   - Run `ASR-09` 24-hour North America full-digest proof, reconcile `RF-44..RF-59` roadmap blockers, push queued local `main` commits (`3eabfc5b..HEAD`) on explicit go, bump ASC version `3.0.0 → 3.2.0`, set `releaseType = MANUAL`, attach build `34` (`367ea750…`), upload `ASR-05` screenshots + `RF-02` IAP screenshot + `RF-66` Attachment video, paste `RF-63` Review Notes (`3,844/4,000` B) + refreshed IAP review note, enable the 27 EU territories on **both** app and IAP (`174` territories, `CHN` excluded), run `asc validate --deep`, and submit version `3.2.0` + `Design & Clone Export` together under Manual Release (`RF-16`).

**Shipped `3.2.0` (build `32`) milestones (2026-11-26, Xcode `27.2` / Swift `6.4.2`):**

- **Mac/CLI 3.2.0 build, qualification & publication (`90933c27`..`33e65c15`):**
  - Live streaming preview playhead fix (`072d1bd7`, `Reviewed-by: vocello-swift-review`), Mac UI
    smoke (`d223bac9`, 16/16), publication flip (`docs/releases/v3.2.0.md`,
    `public-product-facts.json`, 23 README SVGs, `README.md`, `website/` 52/52 Playwright).
  - CI & release automation hardening: pinned `CodeQL (swift)` in `security.yml` to `macos-26` /
    Xcode `26.6` with `timeout-minutes: 150` (`7edccaa9`, `726ea823`), fixed `AudioPlayerLivePreviewTests`
    TSan seek tolerance (`a9a80ffd`), isolated `HooksWiringTests` from detached-HEAD release checkouts
    (`33e65c15`), and added fail-closed `force_ask`-gated `scripts/release_tag.py` (`5467a913`) and
    `scripts/upload_promotion_manifest.py`.
  - **Exact-tag `v3.2.0` (`33e65c15`) Mac promotion (7/7 PASS, `Xcode 27.2`, `dirty=False`):**
    `macos-ui-benchmark` (`9759f6b1`, 29/29, 0 refused, max stall `212 ms`), `macos-ui-performance`
    (`ddd74c0d`, 12/12), `macos-model-download-lifecycle` (`3eb709aa`, 2.23 GB verified),
    `macos-engine-benchmark` (`611b9e40`, `GATE: PASS`), `macos-retained-memory` (`77299416`),
    `macos-language-benchmark` (`0c1e793d`, 23/23), `macos-delivery-benchmark` (`141b516b`, 5/5).
    `quality-promotion.json` validated (`963c57ff`) and signed CLI candidate passed
    `cli_package.py qualify` on `Vocello-macos26-cli.dmg`.
  - **Live public release (`v3.2.0`):** `Release` `45914974565` (CodeQL Swift 72m45s, Developer ID +
    Apple notarized DMG/CLI pkg 47m04s, iOS compile-safety 16m24s, Sparkle appcast 31s, draft 56s)
    and `Promote verified release` `45933267704` (35s) both succeeded.
- **Physical-iPhone 17 Pro 3.2.0 build `32` window (`79392a08`, `fa32b106`, `277ec13d`, closing `RF-68`):**
  - **UI benchmark PASS** (`141ece72`, 29/29, 0 refused, canonical, warm median RTF `0.554`, peak
    phys `2.31 / 2.75 / 3.56 GB`), **retained memory PASS** (`6d5ced96`, 0 warnings — closed `RF-68`),
    **UI perf PASS** (`2f1ecfc4`, 12/12), **localization PASS** (`b396df56`, 35/35 screenshots),
    **studio-layout smoke PASS** (`ca32c92b`, 5/5 screenshots), 3-minute Auto-Lock restored (`56cd3e62`).

- **Earlier Phase 5 milestones (2026-11-27–28, superseded by `v3.2.0-ios.3` build `33`):**
  - Paid Apps Agreement, tax forms, and banking are **Active** in App Store Connect and Apple Small
    Business Program enrollment is submitted (redacted; private receipts off-Git). `RF-62` closed
    (`THIRTEEN_PLUS`, `sharedLocation=false`, `datingAndRelationships=false` verified via read-only
    `asc age-rating view` readback).
  - `v3.2.0-ios.1` (`c1200714`) caught XcodeGen `2.48.0` vs pinned `2.46.0` `.xcscheme` drift
    (guarded in `e530fd43`); `v3.2.0-ios.2` (`e530fd43`, build `32`) passed 6/6 exact-tag `RF-17`
    promotion (`c09292a2dd65`) and surfaced the 7 `RF-15` accessibility items (`f6ef848d`), which
    were fixed in `14672cbb` and verified 0 issues on `v3.2.0-ios.3` (`e57fcbb3`).
  - Antigravity harness sync (`d869b588`) added `PreToolUse` MCP guards/tests (`memorydetective`,
    `vercel-plugin_vercel`, `colab`; 93 tests / 1335 subtests) and aligned `AGENTS.md`,
    `website/AGENTS.md`, `docs/reference/development-workflow.md`, `vocello-debug`, and workflows.
