---
status: active
owner: backend-and-platform
reviewed: 2026-12-26
summary: Retained Mac comparisons between Metal 4 and the released MLX engine, including sampling differences, speech regressions and completed experiments.
sourceOfTruth:
  - Sources/VocelloCLI/CLIBatchExecution.swift
  - Sources/QwenVoiceCore/MLXTTSEngine.swift
  - Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/GenerationOutputAdapter.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Runtime.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerBatchSession.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal
  - Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/TalkerMetal4Tests.swift
  - Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/Qwen3SynthesizerMetal4Tests.swift
  - Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/TalkerBatchAndHibernationTests.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiEncoder.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDecoder.swift
  - Tests/VocelloCoreTests/RequestLocalSamplingPolicyTests.swift
  - Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift
  - Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift
  - scripts/qwen3_history.py
  - scripts/pcm_identity.py
  - scripts/qc/bridge_render.py
  - scripts/qwen3_full_history.py
  - scripts/qwen3_precision.py
  - scripts/qwen3_reading.py
  - scripts/qwen3_dense.py
  - scripts/qc/speech_trace.py
  - scripts/qc/waveform_origin.py
  - scripts/qc/reading_evidence.py
  - scripts/qc/reading_activity.py
  - scripts/qc/korean_word_spans.py
  - scripts/qc/clone_endings.py
  - scripts/qc/phone_contrast.py
  - scripts/qc/phrase_evidence.py
  - scripts/qc/clone_reference_coverage.py
  - scripts/qc/slew_feasibility.py
---
# What changed in Mac speech between MLX and Metal 4

> **Superseded as a method on December 26, 2026.** Parity work no longer searches for individual causes.
> It ports MLX's kernels whole, as the [parity plan](claude-takeover-plan.md) describes. This page keeps
> its evidence and assigns no work.

For current work start with the [resume checkpoint](../development-progress.md#resume-now).
Use [reusable builds](development-workflow.md#private-replay-builds) for new diagnostic
patches. Keep the older study directories intact. The [recovery guide](privacy-storage.md#safe-cleanup-and-recovery)
identifies the archived build products and how to verify them.

## First decision on the bounded Mac comparison

On December 23, `43e079dd` failed [the independent CLI comparison](telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal)
against the signed 3.2.1 package (`1d0cd995`). The run verified the receipt,
installer and executable signatures, payload, model catalog, installed files
and optimized Metal build with its shader bundle. The candidate used Xcode
27.3 on macOS 27.3. This run assessed output only.

Eight cases with two seed sets and a repeat of the first set gave 24 attempts
per engine. All eight repeats on each engine reproduced their original PCM or
refusal signature. Both engines delivered 22 times and refused twice. The
refusals were the same Korean request and its repeat, both at the second
section for QC. Their saved section audio and recovery records differed.
The other Korean seed delivered the complete join on both engines.

**No delivered pair matched.** The first difference occurred at sample zero
in 17 pairs and at samples 1–3 in the other five (24 kHz mono, signed 16-bit).
Lengths differed in 21 pairs. Each engine reproduced all 22 of its own
delivered recordings from `mac-bridge-dec14-01`. Counts include repeats.
These comparisons measure exact reproduction. They cannot rate perceptual
quality or determine which reading is more accurate.

### The first French Clone decision

The first request and its repeat both diverged at sample zero. The existing
non-streaming batch trace reproduced Metal exactly. On MLX it reproduced the
length but differed from the signed CLI starting at sample 5. We kept that
control and checked the original streaming route with isolated diagnostic
copies. The tagged MLX observer reproduced all 96,480 signed samples. The
Metal readback after the first GPU submission reproduced all 97,920 candidate
samples. MLX also matched all 52 groups of the batch trace. Metal matched
its first batch group. Both prompts had 236 rows. Equal length alone cannot
establish equal embeddings.

**Frame 0, primary code.** The Talker made a different choice before any
residual prediction, generated feedback or waveform decoding. Both engines
ranked code 760 first. Their top 50 shared 49 IDs and their filtered
distributions differed by 0.02815 in total variation. We verified the first
16 MLX keys against the observer, reconstructed the first Philox draw and
reproduced both native selections. Each row holds scores and filtering
fixed while changing the draw. This is a replay of the first choice only.

| First Talker scores | Top-k filter | MLX draw 0.31106716 | Metal draw 0.01012129 |
| --- | --- | ---: | ---: |
| MLX | MLX | 444 | 439 |
| MLX | Metal | 444 | 439 |
| Metal | MLX | 444 | 439 |
| Metal | Metal | 444 | 439 |

The closest draw was still 0.00649 from a cumulative probability boundary.
For this choice the draw alone explains the split. The differences in scores
did not change either choice. This finding does not explain the causes of
the score differences, later choices or the Korean and Mandarin failures.

This predicted that matching the 3.2.1 draws would recover the first
primary code. The two MLX delivery paths show why the streaming control
matters when testing that prediction.

Private evidence IDs are `r400-10-43e079dd-01` for the independent comparison
and `r400-10-43e079dd-first-01` for the decision, including the failed batch
control, exact streaming checks and `choice.json`. Verify the latter's
`evidence.sha256` from the private QC root.

## Native 3.2.1 draws on the first French Clone request

On December 23 the Mac diagnostic at `6ecfcca2` recovered the first primary
code and first residual. **The next split is the second residual of frame
zero.** The independent recordings still failed exact parity.

The opt-in [Mac diagnostic](telemetry-and-benchmarking.md#runtime-knobs)
computes a request-local Threefry stream in Swift from the Talker seed and
supplies one uniform per codebook to the existing GPU samplers. It also
uses a strict cumulative probability comparison at exact boundaries.
Production continues to use Philox. No model, QC threshold, delivery policy
or shipping sampler default changed. The preregistered check used the
existing repeat and distinct-seed controls. The GPU tests covered key order,
probability boundaries and 32 choices over two synthetic frames.

### Independent output check

We reverified and reran the signed 3.2.1 CLI and the optimized Metal CLI
on the same Mac, weights and 24 attempts as above. The diagnostic used
the existing requests and comparison functions with explicit Mac settings
on the candidate only. The ordinary comparison clears these overrides.
The default control had no draw marker and reproduced all 97,920 prior
Metal samples. All 25 experimental section records carried the marker.
For a refusal this identifies only the selected mode.

- All eight repeat controls passed on each engine. The signed release
  reproduced all 22 previous recordings and both refusal signatures.
- **0 of 22 delivered pairs matched.** All lengths differed. The first
  difference was sample zero in 18 pairs and sample 1–3 in the other four.
  Counts include repeats and the complete joined Korean reading.
- On the other Korean seed and its repeat, both engines refused for QC.
  Metal refused in section one and 3.2.1 in section two. Default Metal
  previously reached section two. Do not promote this option.

### First mismatched choice

The retained tagged MLX streaming observation still matched all 96,480
signed samples. The new Metal batch trace matched all 107,520 samples
of both independent streaming outputs on Metal. Its complete trace digest
matched the engine record. The traces contained 52 and 59 groups respectively.
Recomputing the first 16 MLX keys from the seed matched the saved observer.
The uniforms below are reconstructed from those keys.

| Frame 0 choice | Uniform | Tagged MLX trace | Diagnostic Metal trace |
| --- | ---: | ---: | ---: |
| Talker primary | 0.31106716 | 444 | 444 |
| Predictor residual 1 | 0.39402330 | 536 | 536 |
| Predictor residual 2 | 0.69837630 | 1398 | 1380 |

On the retained MLX row, 1380 and 1398 are adjacent in the filtered
cumulative distribution. Their boundary is about 0.695238. The draw
lies 0.003139 inside 1398. Applying the inclusive cutoff to the MLX row
kept the same 50 IDs as the exact cutoff. A CPU Float32 replay with
reciprocal temperature scaling also chose 1398. This rules out a cutoff
tie or exact-boundary comparison alone **on this row**.

The split precedes feedback from a completed group and waveform decoding.
The [live score capture](#frame-0-residual-2-on-the-gpu) below checks the
draw and the scores on the Metal side.

Private evidence `r400-10-draws-dec23-01` includes the plan, floor,
`comparison-02`, `trace-01/decision.json` and `summary.json`. Verify
`evidence.sha256` from the private QC root. The first attempt stopped
on a missing telemetry marker. Its two recordings reproduced after the
writer correction and are excluded from the counts.

## Frame 0 residual 2 on the GPU

**December 23 · The same draw selected different codes because the
predictor scores differed.** This is the first French cross-language Clone
request with the diagnostic 3.2.1 draw stream. The primary was 444 and the
first residual was 536 in both engines. These matching IDs do not establish
equal hidden states or predictor caches.

An isolated optimized export of `82ba023d` saved the 2,048 raw scores,
temperature-scaled scores, weights, draw, target and cumulative sums inside
the ranked GPU sampler, before the next pass reused its buffers. The host
read the values after the usual frame wait. Both streaming runs reproduced
all 107,520 samples of the experimental Metal recording and its complete
first group. Both 24,704-byte GPU captures were identical. The tagged MLX
streaming observation matched all 96,480 samples of the signed release.

The same key sequence produced **0.698376298** in MLX. Its Float32 bits
(`0x3f32c8ca`) matched the Swift draw, bound parameter and GPU value.
Each engine visits retained codes in ascending ID order. The intervals
below include the lower endpoint and exclude the upper endpoint.

| Score source | Interval for 1380 | Interval for 1398 | Code chosen |
| --- | --- | --- | ---: |
| Tagged MLX, reconstructed from filtered scores | 0.691987–0.695238 | 0.695238–0.780250 | 1398 |
| Metal, measured through 1380 | 0.698183–0.701362 | Starts at 0.701362 | 1380 |

Metal's draw landed 0.000193 above the lower boundary. An independent
double-precision reconstruction from Metal's raw scores recovered both
boundaries of 1380 within 0.0000002. The GPU's accumulation error cannot
account for this switch. Neither choice was an exact boundary hit.

### What moved the boundary

Replaying the captured rows with the same key in local MLX 0.32.3 and
checking independently on CPU gave these choices. Each rule recomputes
the retained IDs from its input row. The MLX replay also recovered the
tagged observer's filtered scores exactly on the reference row.

| Raw scores | Exact 50 after division | Inclusive cutoff after reciprocal scaling |
| --- | ---: | ---: |
| MLX | 1398 | 1398 |
| Metal | 1380 | 1380 |

Both rules kept 50 codes on each row. The rows shared 48 IDs. Both
ranked 492 first and 1398 second. The score gap between 1398 and 1380
was close (2.9375 on MLX, 2.9387 on Metal), yet the cumulative probability
through 1380 shifted by 0.006125 across the full distribution.

Forcing a fixed set of IDs in a double-precision replay separated which
codes survived from their relative weights. MLX scores selected 1398
with either set. Metal scores selected 1287 with the MLX set and 1380
with their own. Changing membership alone cannot recover 1398.

Rounding only the final Metal scores to BF16 matched 292 of 2,048 raw
MLX scores. It chose 1287 with all four possible tie resolutions for
the last slot and with the inclusive 53-code set. This leaves earlier
rounding and quantized projection arithmetic open.

The [matched projection comparison](#frame-0-residual-2-normalization-and-projection)
below separates the two final predictor operations from the incoming state.
This one decision does not establish an audible defect or explain the
Korean and Mandarin failures.

Private evidence `r400-10-f0-b2-dec23-01` contains the source delta,
build receipt, two streaming captures, fixed-row replay and `summary.json`.
Verify `evidence.sha256` from the private QC root. The first verification
stopped because host JSON fields serialized in different orders. Decoded
objects and canonical digests matched on recheck of the saved files.
The GPU byte comparison passed on both checks. No speech was regenerated
to resolve this discrepancy.

## Frame 0 residual 2 normalization and projection

**December 23 · Output precision changes the choice on identical inputs.
The incoming state also matters.** With the reference normalized vector,
Metal's Q4 head chose 1380 and the shipped MLX arithmetic chose 1398.
Starting instead from Metal's actual state before final normalization,
converting to BF16 and running both 3.2.1 operations chose 1287. A change
confined to the final normalization and projection would miss the target.

We used the same French Clone request, primary 444, first residual 536 and
draw 0.698376298. Isolated optimized observers at `2b90090c` and the tagged
3.2.1 source each generated one recording. The tagged observer again
matched the 96,480 signed samples and the entire earlier trace. Metal
matched all 107,520 experimental samples, the first code group and all
2,048 saved scores. Extra GPU calculations wrote to separate storage.
Only the original row fed synthesis.

### Identical inputs to the output head

We captured the vector before and after final RMS normalization on
predictor pass 1, the second residual pass. Each row below gives the
same 1,024 normalized values to each applicable projection. We checked
the actual input values after conversion. The FP32 MLX control promoted
the original BF16 scales and biases exactly. The BF16 column uses the
3.2.1 Swift MLX dependency and original Q4 tensors. It only applies to
vectors already representable in BF16.

| Normalized vector supplied to both engines | Metal FP32 | MLX FP32 control | MLX BF16 |
| --- | ---: | ---: | ---: |
| Original MLX | 1380 | 1380 | 1398 |
| Original Metal | 1380 | 1380 | — |
| Metal, rounded once to BF16 after normalization | 1380 | 1380 | 1287 |
| Metal state rounded to BF16, then MLX normalization | 1380 | 1380 | 1287 |

The table shows four of eight distinct inputs. Both FP32 projections
selected 1380 on all eight. The largest absolute score difference was
0.00000382. The fixed MLX replay reproduced every reference normalization
value, all 2,048 scores and the actual selection. Each Metal column uses
the native GPU scores and a replay of its selection rule. The tagged
MLX run sampled directly. Both cutoff policies agreed on the choices.

### Which operations matter

- **Incoming state.** Before normalization, rounding Metal to BF16 matched
  54 of 1,024 reference values. The root mean square difference was 0.03004.
  Applying MLX normalization to both BF16 states left 67 matching values
  and a root mean square difference of 0.08828. The exact-match counts
  describe this one vector. They do not measure speech quality.
- **RMS normalization.** Rounding before and after multiplication by
  the learned gain in the Metal calculation reproduced all 1,024 tagged
  normalization values on each common BF16 input. On Metal's state that
  normalized vector still chose 1380 with the native Metal projection.
  Changing normalization alone did not recover 1398.
- **Q4 projection.** On the reference normalized vector, rounding only
  the final Metal scores to BF16 selected 1398 but matched just 1,016
  of 2,048 reference scores. On Metal's own normalized vector the same
  rounding selected 1287. The [four-value bias sum](#residual-bindings-and-q4-rounding)
  and final BF16 rounding with higher-precision accumulation matched
  2,047 reference scores. The remaining value was outside the top 50.
  A CPU reconstruction with grouped FP32 accumulation reproduced all
  10,240 native MLX BF16 scores across five distinct inputs. This shows
  a sufficient calculation for these rows. It does not establish a
  unique hardware reduction order.

The [Talker state exchange](#frame-0-talker-state-exchange) below tests
whether the state entering the predictor explains the remaining difference.

Private evidence `r400-10-f0-head-dec23-01` includes the observer
receipts, fixed inputs, native rows, arithmetic and `summary.json`.
Verify `evidence.sha256` from the private QC root. The initial fixed
invocation stopped before computation because the CLI target lacked the
engine diagnostics flag. The gated engine replay used the same input
digest. This work changed no shipping code or QC harness.

## Frame 0 Talker state exchange

**December 23 · The incoming Talker state alone cannot explain residual 2.**
On the first French cross-language Clone request the two predictors
selected different codes even when they received identical inputs and
used the same final normalization, projection, filter and draw. The
incoming state still matters. Swapping it changed Metal's choice under
the common readout.

| Talker state entering pass 0 | MLX predictor | Metal predictor | RMS difference before final normalization |
| --- | ---: | ---: | ---: |
| Original MLX BF16 | 1398 | 1380 | 0.02310 |
| Metal rounded once to BF16 | 1398 | 1287 | 0.02522 |
| Original Metal FP32 control | — | 1287 | — |

Both columns use the **tagged MLX BF16 readout**. Metal consumed the
common inputs expanded exactly to FP32. At the output we rounded Metal's
1,024 values to BF16 before comparing states and applying the tagged
normalization and Q4 head. The last row keeps Metal's original Talker
precision. The dash marks an untested combination. Metal's own live
FP32 readout still selected **1380** on that control.

### Controls and interpretation

- Optimized private observers at `dc1184dd` (same engine as `2b90090c`)
  and the 3.2.1 tag used the original streaming request. Both tagged runs
  matched all 96,480 signed PCM samples and the earlier trace. Metal
  matched all 107,520 samples from the draw experiment and its saved
  frame-zero GPU rows. No replay fed back into either recording.
- Pass 0 consumed the Talker state and the embedding of 444. Each replay
  rebuilt all five layers' key and value caches from scratch. We supplied
  residual 536 to pass 1 and checked both 2,048-value embeddings exactly.
  Each engine reproduced its own pre-normalization state, normalized
  vector and all 2,048 original scores. The common readout reproduced
  the prior 1398 and 1287 controls exactly.
- The two BF16 Talker inputs matched at 176 of 2,048 positions. With
  the same MLX input the two predictors matched at 83 of 1,024 positions
  before final normalization and 433 of 2,048 scores afterward. With the
  rounded Metal input the counts were 66 and 377. MLX choosing 1398
  twice does not imply that the underlying distributions matched.
- The tagged sampler used the original key for draw 0.698376298.
  All five rows ranked 492 first. An independent CPU calculation tried
  every way to resolve cutoff ties for exactly 50 codes and reproduced
  each selection. Holding the original MLX set of 50 IDs fixed instead
  changed Metal's 1380 to 1287 on the MLX input. The Metal predictor
  missed 1398 on all three inputs under that constraint.

The difference persists inside the predictor path before the shared
readout, including conversion at its input. This experiment cannot
identify a faulty operation, measure audible quality or explain other
languages. The opt-in MLX draw stream remains diagnostic.

The [cache exchange](#frame-0-predictor-cache-exchange) below holds the
tagged Talker input fixed and separates pass 0 history from pass 1.

Private evidence `r400-10-f0-input-dec23-01` contains the source deltas,
build logs, controls, five replays, arithmetic and `summary.json`.
Verify `evidence.sha256` from the private QC root. The first Metal build
stopped at Swift's safety check on the diagnostic byte copy. The only
change for the successful build was the explicit safety annotation.

## Frame 0 predictor cache exchange

**December 23 · Neither the cached history nor the engine processing
code 536 alone determines this choice.** Only the MLX predictor using
its own history recovered 1398. Both swaps selected 1287. Giving
Metal the exact MLX cache still left a difference during pass 1.

| History from pass 0 | Pass 1 in MLX | Pass 1 in Metal | Matching final scores out of 2,048 |
| --- | ---: | ---: | ---: |
| Original MLX, unchanged in both engines | 1398 | 1287 | 442 |
| Metal rounded to BF16 for both engines | 1287 | 1380 | 442 |

Every cell uses the same tagged 3.2.1 BF16 normalization, Q4 output
projection, top-50 sampler and draw 0.698376298. Metal's state was rounded
to BF16 at that boundary. The original, unrounded Metal cache also gave
1380 on Metal with this readout. Separately, a CPU replay of the native
Metal FP32 scores gave 1380 on all three histories. The table describes
a forced decision on the tagged Talker input. None of the swapped
states entered the recordings.

### What crossed between engines

Pass 0 processed the same Talker vector and embedding of 444. We exchanged
only positions 0 and 1 of the post-rotation keys and corresponding values
across five layers, eight heads and 128 channels. MLX stores heads before
positions. Metal stores positions before heads. We verified the actual
values after loading the two positions and checked that pass 1 preserved
them. Each engine computed position 2 itself from the same embedding of
536.

- All 20,480 MLX BF16 values survived conversion to Metal FP16 exactly.
  With this common history the two states entering the shared readout
  differed by 0.02197 RMS. With the common Metal history the difference
  was 0.02157 RMS.
- Converting the Metal cache to BF16 changed 17,915 values. Repeating
  pass 1 in Metal with that rounded history changed the scores but kept
  1380. Even with identical stored values the two engines disagreed.
- The original 3.2.1 PCM matched on both tagged runs (96,480 samples).
  The Metal recording matched the draw experiment (107,520 samples).
  Reloading each engine's own cache reproduced its earlier states and
  all 2,048 scores. Metal also reproduced the continuous run after
  splitting the GPU submission between passes.

### Why the two swaps both chose 1287

The cumulative probability through 1287 reached 0.699840 on MLX with
Metal history and 0.699928 on Metal with MLX history. Both exceeded
the draw. Metal using its own rounded history reached 0.698323, just
0.000053 below the draw. Every way of resolving the cutoff ties for
exactly 50 IDs reproduced the table on CPU. The two swapped distributions
differed despite choosing the same code. This result neither identifies
a defective kernel nor establishes a cause for the Korean or Mandarin
regressions.

The [projection comparison](#predictor-input-projection-of-code-536)
below uses the exact MLX cache and the same embedding of 536.

The private optimized observers used `cad89eb1` and the 3.2.1 tag.
Evidence `r400-10-f0-kv-dec23-01` contains the source deltas, original
controls, cache contents, replays, arithmetic and `summary.json`.
Verify `evidence.sha256` from the private QC root.

## Predictor input projection of code 536

**December 23 · Replacing the entire projection still gave 1287.**
For the first French Clone request, pass 1 of frame 0 started with
the same 20,480 cached values and the same embedding of 536. Even
after supplying Metal with all 1,024 values from the 3.2.1 projection,
only 450 of 2,048 final scores matched under the shared MLX readout.
The reference selected 1398. The remaining state difference arises
between the projection and final normalization, including conversion
to BF16 at the readout boundary.

### Separating two sources of rounding

The single-row `small_to_mtp_projection` maps 2,048 inputs to 1,024
outputs. Its Q4 product includes a scale and offset per group of 64
weights. A separate learned bias is then added to each output.
The [earlier Mandarin calculation](#why-reading-7-chose-193-or-229)
used two input rows and a different matrix kernel.

1. **Inside the Q4 product**, Metal and the tagged MLX FP32 control
   differed by at most 0.000000030. Their products matched at all
   1,024 positions after rounding to BF16, but only 227 of those
   values matched the original MLX BF16 product. Reconstructing the
   [four-input sums for the group offsets](#residual-bindings-and-q4-rounding)
   with left-to-right BF16 rounding after each addition, then using
   high-precision accumulation and rounding the product through FP32
   to BF16, matched all 1,024. Rounding once per four inputs matched
   221 and pairwise rounding matched 252. This reconstruction suffices
   for this vector. It does not establish a unique GPU reduction order.
2. **At the linear bias**, the same reconstruction matched 756 outputs
   when rounded only after the bias and 1,024 when rounded both before
   and after. The tagged compiled projection, direct linear call and
   separately evaluated Q4 product plus bias agreed exactly. On Metal's
   own product, adding the extra rounding step changed 249 outputs.

### Effect on the remaining predictor layers

The experiment changed only the vector entering the first attention
layer. Each row used the tagged final normalization, Q4 head, top-50
filter and original draw 0.698376298. State RMS compares the 1,024
BF16 inputs to that readout against the tagged reference.

| Input to the five Metal layers | Exact projection values | State RMS difference | Exact scores | Code |
| --- | ---: | ---: | ---: | ---: |
| Native Metal FP32 | 0 | 0.02197 | 442 | 1287 |
| Round after bias | 214 | 0.02217 | 397 | 1380 |
| Round product only | 23 | 0.02218 | 446 | 1287 |
| Round product and biased output | 250 | 0.02233 | 449 | 1287 |
| Tagged BF16 product, add bias in FP32 | 157 | 0.02191 | 450 | 1380 |
| Exact tagged projection | 1,024 | 0.02256 | 450 | 1287 |

All resolutions of the cutoff ties for exactly 50 IDs reproduced
these choices on CPU. Fixing the original MLX set of 50 IDs gave
1287 in every Metal row. Separately, a CPU replay of Metal's own FP32
scores changed from 1380 to 1287 with the exact projected vector.
Neither readout recovered 1398. No substituted vector fed synthesis.

**Controls.** Private optimized observers at `e482de67` and the 3.2.1 tag
matched the original Metal draw experiment (107,520 samples) and signed
MLX recording (96,480 samples). Splitting the GPU submission at the
projection reproduced the earlier cache exchange byte for byte.
We disabled only the learned linear bias to measure the Metal product.
Adding the bias back reproduced every native projection value.

The [five-layer replay](#five-predictor-layers-on-identical-inputs)
below holds the cache and projection fixed.

Private evidence `r400-10-f0-536-dec23-01` includes the arithmetic,
source deltas, controls and `summary.json`. The first Metal run stopped
when an output name collided with an input. The guard preserved the
input. Only the directory and input filename changed for the repeat.
All completed projections and comparable rows matched. Verify
`evidence.sha256` from the private QC root.

## Five predictor layers on identical inputs

**December 23 · The first attention layer already differs before
attention scores are calculated.** With identical inputs, the first
directly observed differences were in the query, key and value projections
(Q, K and V). A CPU reconstruction of the 3.2.1 rounding steps matched
all 4,096 of those projection values.

For the first French cross-language Clone request, we replayed frame 0,
residual codebook 2 once per engine. Both started from primary 444,
residual 536, the same 20,480 tagged cache values and the exact 1,024
values of the tagged projection of 536. Each engine then ran its five
layers continuously. No intermediate state was corrected between layers.

### Where the difference grows

Layers are numbered 1 to 5 here (source indices 0 to 4). Each entry
is the RMS of Metal FP32 minus the tagged MLX BF16 values expanded to
FP32. The percentages divide that difference by the RMS of the
corresponding MLX vector. Branch columns measure the output projection
before the skip addition. State columns include the skip addition.

| Layer | Attention branch | State after attention | Feed-forward branch | State after feed-forward |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 0.000619 (0.79%) | 0.000609 (0.73%) | 0.000911 (1.18%) | 0.001047 (0.73%) |
| 2 | 0.001192 (1.28%) | 0.001635 (1.04%) | 0.002127 (1.26%) | 0.002249 (0.77%) |
| 3 | 0.001012 (0.79%) | 0.002418 (1.14%) | 0.002867 (2.65%) | 0.003213 (1.39%) |
| 4 | 0.001925 (2.18%) | 0.003298 (1.35%) | 0.004398 (2.46%) | 0.005062 (1.58%) |
| 5 | 0.004809 (2.44%) | 0.006879 (1.85%) | 0.020776 (1.83%) | 0.022238 (1.87%) |

The largest absolute branch difference was in the last feed-forward
block. Relative to the branch magnitude the largest was in layer 3.
Later layers receive different states, so neither peak isolates a
fault in that layer. Rounding the last Metal state to BF16 gave
0.02256 RMS difference at the shared readout, as in the projection
experiment. Only 80 of 1,024 state values and 450 of 2,048 scores
matched. With the same tagged normalization, head, top-50 filter and
draw 0.698376298, MLX chose 1398 and Metal's replay gave 1287.

### What the arithmetic explains

- **First normalization.** Rounding the scaled input to BF16 before
  multiplying by the learned gain and again afterward reproduced all
  1,024 MLX values. Rounding only after the gain matched 738. The
  FP32 calculation matched all 1,024 values of a separate Metal
  normalization. The live Metal kernel fuses normalization with
  projection, so its internal normalized vector remains unobserved.
- **First Q, K and V.** Against the same recorded MLX normalized input
  and verified weights, high-precision Q4 accumulation rounded through
  FP32 to BF16 matched 792 of 4,096 MLX values. Also rounding each
  left-to-right addition in the four-input sums for the Q4 offsets
  matched all 4,096. The FP32 reconstruction on the separate Metal
  normalization agreed with the direct Metal projections within
  0.00000044. The difference therefore has a concrete arithmetic
  explanation even with the history and projection of 536 held fixed.
- **Ten branch projections.** Using the recorded MLX attention and
  SwiGLU outputs as inputs, the same intermediate rounding improved
  agreement from 1,856 to 10,237 of 10,240 values across the five
  attention output and five feed-forward down projections. One value
  each remained different in layer 4 feed-forward and both layer 5
  branches. With their own recorded inputs, the Metal projections
  agreed with the wide calculation within 0.00000191. These checks
  isolate the output projections only. They do not reproduce the
  intervening attention or SwiGLU calculations end to end.

**Controls and limits.** The private optimized observers at `d0667335`
and the 3.2.1 tag each recorded 55 vectors. Metal captured Q, K, V,
attention before output projection, SwiGLU and both residual states
directly. It recomputed both normalizations and the two branch projections
separately because of fusion. Adding each branch back to its input
reproduced all ten recorded states exactly in each engine with the
engine's own precision. Both original score rows and replay endpoints
matched the prior controls. Unmodified requests reproduced the signed
MLX recording (96,480 samples) and the Metal draw experiment (107,520
samples) respectively. No forced state fed synthesis. This single
decision cannot establish speech quality, efficiency or a cause for
Korean omissions or Mandarin slowdown.

The [first attention replay](#first-attention-replay-and-input-exchange)
below uses the saved Q, K, V and cache through the first residual addition.

Private evidence `r400-10-f0-layers-dec23-01` contains the plan,
source changes, control receipts, captured vectors, `math.json` and
`summary.json`. Verify `evidence.sha256` from the private QC root.

## First attention replay and input exchange

**December 23 · The value vector had the largest individual effect
in both directions.** Giving Metal all three MLX vectors reduced the
attention RMS difference by 76.12%. After the output projection and
residual addition the reduction was only 27.81%. Replacing the inputs
alone cannot reproduce the first MLX residual state on this example.

### Controls and scope

We used the [saved first layer](#five-predictor-layers-on-identical-inputs)
from the first French Clone request at frame 0, residual codebook 2.
The reference and Metal received the same projection of 536 on the
skip path and the same keys and values for positions 0 and 1. We
exchanged the raw projections before head normalization and rotation.
Each engine computed position 2 itself. The check covered all 16 query
heads, eight key/value heads and 128 dimensions per head.

The private optimized CLI used the tagged 3.2.1 MLX operations in
eager mode and dispatched the previous compiled Metal shaders separately.
Before any exchange, **each** reproduced all 2,048 attention values,
1,024 output projection values and 1,024 residual values bit for bit
against its earlier full predictor capture. We verified every input,
both cache prefixes, the new stored value vector and the residual
sum in every case. No new speech or downstream codes were generated.

### What changed when the inputs moved

Each entry is the RMS difference from the **unchanged donor engine**.
The first two numerical columns compare attention before output projection.
The last two compare the state after the residual addition. The skip
input is identical throughout. The percentages in the text measure
reductions relative to the original gap. Effects do not add linearly.

| Input replaced | Attention, MLX → Metal | Attention, Metal → MLX | State, MLX → Metal | State, Metal → MLX |
| --- | ---: | ---: | ---: | ---: |
| None | 0.0008858 | 0.0008858 | 0.0006086 | 0.0006086 |
| Query only | 0.0008530 | 0.0008495 | 0.0005830 | 0.0005984 |
| Key only | 0.0008713 | 0.0008743 | 0.0005979 | 0.0005947 |
| Value only | 0.0003484 | 0.0003829 | 0.0004739 | 0.0004805 |
| All three | 0.0002115 | 0.0002735 | 0.0004393 | 0.0005097 |

Exchanging V alone reduced the attention difference by 60.67% into
Metal and 56.77% into MLX. Changing Q or K alone reduced it by at
most 4.10%. This identifies sensitivity to V on one row. It does
not establish a defective value projection.

**Transfer precision matters.** The MLX vectors expand exactly to
FP32. In the reverse direction, all 4,096 Metal inputs changed on
conversion to BF16. Rounding those inputs in Metal alone moved its
attention output by 0.0001806 RMS. With both engines using those same
rounded Metal inputs the attention gap was 0.0001951 and the residual
gap was 0.0004897. For both shared input sets all 1,024 newly stored V
values matched. The newly normalized and rotated K still differed.
Metal stores that key in FP16 and MLX in BF16.

### Reconstructing the remaining difference

The CPU reconstruction used the verified normalization weights,
split-half rotation at position 2, three cache entries and two
query heads per key/value head. With MLX inputs, BF16 rounding before
and after the normalization gain and after rotation reproduced every
normalized and rotated Q and K value. Rounding Metal's attention
output to BF16 matched 1,629 of 2,048 MLX values on those inputs.
Using the MLX rotated query and stored key in the CPU calculation
matched 2,047. The last value differed by 0.00000191. A second
calculation using FP32 partial sums also missed that value. On the
shared rounded Metal inputs the same reconstruction matched 2,048.
These approximations do not identify the GPU reduction order.

The CPU check initially read short JSON decimals directly into FP64.
That hid the one difference on the original MLX row. The corrected
calculation restores the original FP32 values before widening. Use
`cpu-02.json`. The native controls and exchange measurements already
used FP32 round trips and are unchanged.

With the original MLX attention output held fixed, the earlier Q4
offset rounding calculation again matched all 1,024 MLX output
projection values. Rounding only at the end matched 171. Matching
the attention calculation alone therefore leaves a separate projection
precision issue. This replay stops at the first residual and cannot
show whether the selected code, Korean reading or Mandarin pace changes.

The [isolated BF16 replay](#first-attention-residual-in-metal)
below follows the calculation through the first residual addition.

Private evidence `r400-10-f0-attn-dec23-01` includes the plan at
`6d0f98dd`, diagnostic source, binary and library receipts, controls,
exchanges, both CPU checks and `summary.json`. Verify `evidence.sha256`
from the private QC root.

## First attention residual in Metal

**December 23 · Metal reproduced all 1,024 values of the first MLX
attention residual bit for bit.** All 15,360 values across 11
checkpoints matched on the first run. This covers one predictor
row in a private optimized Mac build at `7f27f146`. Production
continues to use its original kernels.

The starting inputs were the exact tagged projection of 536, the
first layer's tagged cache for positions 0 and 1, and the verified
hybrid weights. This is position 2 of the first French cross-language
Clone at frame 0, residual codebook 2. Each Metal dispatch consumed
the previous GPU result. The host compared each result with the saved
3.2.1 values and would stop on the first differing bit. Reference
outputs never entered a shader.

| Checkpoint | Earlier Metal rounded to BF16 | Isolated Metal | Values checked |
| --- | ---: | ---: | ---: |
| Input RMS normalization | — | 1,024 | 1,024 |
| Query projection | 335 | 2,048 | 2,048 |
| Key projection | 264 | 1,024 | 1,024 |
| Value projection | 149 | 1,024 | 1,024 |
| Query head normalization | — | 2,048 | 2,048 |
| Key head normalization | — | 1,024 | 1,024 |
| Rotated query | — | 2,048 | 2,048 |
| Rotated key | — | 1,024 | 1,024 |
| Attention before output projection | 429 | 2,048 | 2,048 |
| Output projection | 119 | 1,024 | 1,024 |
| State after skip addition | 120 | 1,024 | 1,024 |

The earlier column counts equal values after rounding each saved
Metal vector independently. Dashes omit intermediates without a
direct capture at the equivalent precision boundary. The new column
compares the actual FP32 bit patterns encoding BF16 results. The
[previous CPU approximation](#reconstructing-the-remaining-difference)
still missed one attention value with these same rotated vectors.

### Arithmetic that reproduced this row

1. **RMS normalization.** Sum squares in FP32 with four components
   per thread and a second reduction over SIMD groups. Use the
   precise reciprocal square root with epsilon 1e-6. Round the
   scaled input to BF16 before multiplying by the learned gain and
   round the output again. Repeat for each 128-component Q and K head.
2. **Q4 products.** Each lane handles 16 components per 512-wide
   block. For each set of four inputs, round each left-to-right
   addition to BF16 for the group offset. Accumulate the offset
   sums and four-bit dot products in FP32. Apply each group's scale
   and offset, reduce across lanes and round the product to BF16.
   Use this sequence for Q, K, V and the attention output projection.
3. **Rotation and attention.** Rotate split halves at position 2 and
   round Q and K to BF16. Keep the current K and V at BF16 precision.
   Scale Q before the dot product. Reduce the three position scores
   with a common maximum, use FP32 weights and reduce the weighted
   values across positions. Divide by the total and round to BF16.
4. **Skip addition.** Add the BF16 output projection to the original
   projected input and round the sum to BF16.

This sequence suffices for this row. The run changed several arithmetic
steps together and cannot identify a unique reduction order. The
diagnostic used separate dispatches, FP32 storage and host checks between
steps. It did not measure throughput, memory or energy. The calculation
ends before the first feed-forward block. No logits, codes or speech
were generated. Exact speech and recovery of the Korean and Mandarin
readings remain unverified.

The [first feed-forward replay](#first-feed-forward-residual-in-metal)
below carries the computed state through the rest of the layer.

Private evidence `r400-10-f0-bf16-dec23-01` includes the source delta,
optimized executable, compiled shaders, model digest, data offsets,
11 outputs, `arithmetic.txt` and `summary.json`. Verify `evidence.sha256`
from the private QC root. The cleanup retained the replay products
and removed reproducible compiler intermediates. All 1,093 entries
across the ten manifests verified afterward.

## First feed-forward residual in Metal

**December 23 · The isolated Metal calculation matched the complete
first predictor layer on this row.** All 6,144 values at the four
feed-forward checkpoints matched the tagged 3.2.1 capture bit for bit.
Including the 11 attention checkpoints, the first native run matched
21,504 values across 15 checkpoints.

The private optimized build at `0f8640d5` started with the same tagged
projection of 536 and cached positions 0 and 1. It recomputed attention,
checked its outputs against both the tagged capture and the previous
Metal replay, then fed its own GPU residual into the feed-forward block.
The host stopped progression on any mismatch. Reference vectors
were used only for comparison.

| Feed-forward checkpoint | Earlier Metal rounded to BF16 | Isolated Metal | Values checked |
| --- | ---: | ---: | ---: |
| Post-attention RMS normalization | — | 1,024 | 1,024 |
| SwiGLU product | 222 | 3,072 | 3,072 |
| Down projection | 86 | 1,024 | 1,024 |
| State after skip addition | 94 | 1,024 | 1,024 |

The earlier fused computation did not expose its internal normalization
directly. The tagged trace did not record the gate and up projections
separately. Both Metal projections matched all 3,072 values each in
an independent CPU reconstruction using the verified Q4 weights.
Those comparisons are excluded from the 21,504 tagged values.

### Rounding inside SwiGLU

We reused the attention replay's RMS and Q4 arithmetic. For gate
value `g`, up value `u` and BF16 rounding `B`, the Metal kernel used
the following sequence with FP32 storage.

```text
e = B(exp(abs(g)))
y = B(1 / B(1 + e))
s = y if g < 0 else B(1 - y)
product = B(B(g * s) * u)
```

With the same GPU gate and up values, the CPU check matched 1,593
of 3,072 products when rounding only the final product. Rounding
the SiLU result as well matched 1,903. Also rounding the sigmoid
output matched 2,091. Rounding inside the sigmoid as shown above
matched all 3,072. Metal then applied the Q4 down projection and
rounded the sum with the attention residual to BF16.

This is one row from the first French cross-language Clone at frame 0,
residual codebook 2. The replay used separate dispatches and checks.
It tested no later layer, sampling, speech, performance or device
behavior. Production and the QC harness remain unchanged.

Private evidence `r400-10-f0-feed-dec23-01` contains the source delta,
compiled shaders, executable, CPU checks, native outputs and summary.
The initial CPU preflight stopped on a stale revision guard before
reading weights. The corrected preflight pinned the clean checkout.
Verify `evidence.sha256` from the private QC root. All 1,130 files in
the eleven manifests verified after removing temporary build products.

## Fifth-layer attention in the Metal replay

**December 23 · The first observed difference was in layer 5, before
the attention output projection.** One private Metal replay at
`54428c9d` carried the computed state through the predictor on the same
French cross-language Clone row, frame 0, residual codebook 2. It started
from the 3.2.1 projection of code 536 at position 2. Each layer received
its own two cached key and value positions from 3.2.1. The compiled
shader library matched the layer 1 study by SHA-256. The host passed
the Metal residual buffer directly to the next layer.

| Boundary | Direct comparisons | Bitwise matches |
| --- | ---: | ---: |
| Layer 1 control | 15 | 21,504 / 21,504 |
| Layers 2–4, through each feed-forward residual | 33 | 46,080 / 46,080 |
| Layer 5 input RMSNorm and Q, K, V projections | 4 | 5,120 / 5,120 |
| Layer 5 attention result | 1 | 2,045 / 2,048 |

All three differences were one BF16 step. The largest absolute difference
was 0.0009765625. The replay stopped as planned with exit 2. We verified
the counts from the saved bit patterns and checked both residual additions
in each completed layer. The trace has no separate MLX gate and up vectors
or normalized and rotated Q/K vectors beyond layer 1. Agreement applies to
the observed boundaries under fixed history.

An offline calculation used the saved Metal rotated queries and keys,
values and fixed prefix. We evaluated attention over three positions in
FP64 and rounded through FP32 to BF16. All three results lay close to
the midpoint between adjacent BF16 values. Indices are zero-based.

| Offset | Query head | KV head | Coordinate | Distance to midpoint | Nearest result |
| ---: | ---: | ---: | ---: | ---: | --- |
| 120 | 0 | 0 | 120 | 1.44 × 10⁻⁶ | Metal |
| 260 | 2 | 1 | 4 | 1.36 × 10⁻⁷ | Metal |
| 1,705 | 13 | 6 | 41 | 1.73 × 10⁻⁷ | MLX |

Higher precision alone did not reproduce MLX. The [fixed-input comparison](#scaling-the-four-products-in-each-lane)
below separates input differences from attention arithmetic. The rest of
layer 5 and the readout did not run in this replay.

Private study `r400-10-f0-stack-dec23-01` retains the patch, build receipt,
inputs, outputs and arithmetic checks. Verify `evidence.sha256` from the
private QC root. The reusable Metal build slot can change independently.

## Scaling the four products in each lane

**December 23 · Moving the scale after each group of four products
reproduced all 2,048 MLX attention values in layer 5.** This is a
diagnostic CPU and GPU calculation on one French cross-language Clone
position, frame 0, book 2, with the original three key and value positions.

At `3985c2f9` we reused two verified shader libraries. The tagged 3.2.1
build supplied MLX 0.32.2 RMSNorm, rotary embedding and vector attention.
The previous private Metal build supplied `trace_attention`. Layer 1
reproduced the original control. In layer 5 all 3,072 normalized and
3,072 rotated Q/K values matched bit for bit. On those inputs each
library reproduced its earlier attention output, including the same
three differences between them.

| Layer 5 calculation | Matches to tagged MLX after BF16 rounding |
| --- | ---: |
| MLX FP32 attention with its normal scale | 2,048 / 2,048 |
| Multiply Q by the scale in FP32 first, then give MLX scale 1 | 2,045 / 2,048 |
| Original private Metal replay | 2,045 / 2,048 |
| Sum four products per lane first, then scale, then reduce across lanes | 2,048 / 2,048 |

Pre-scaling Q reproduced the Metal values at every index. We also held
Q/K fixed and replaced V with pairs of nearly cancelling terms to make
small changes in the relative attention weights easier to observe.
The two original kernels differed at 233 of the 384 coordinates on
heads 0, 2 and 13. The grouped calculation matched all 384. The grouped
FP32 MLX control also matched the original FP32 output bit for bit on
both sets of values.

**How the grouped calculation worked.** For each key and each of 32
SIMD lanes, accumulate four consecutive unscaled Q × K products from
left to right in FP32. BF16 operands make these individual products
exact in FP32. Multiply each partial sum by `1 / sqrt(128)` before
`simd_sum`. Here the CPU formed the four-product sums. We passed each
sum as one key component with a unit query and three zero terms. The
unchanged Metal shader applied the scale, reduced the scores and mixed
the original values. Separate even and odd passes preserved one partial
sum per query head despite shared keys. Layer 1 stayed exact.

The indirect estimate of scores from log probability ratios failed its
predeclared 0.25 FP32 ULP check. We retained the failure and used no
inferred scores. Comparing the probability vectors directly against the
MLX FP32 kernel gave 9 of 9 exact matches with grouped scaling, 6 with Q
pre-scaled and 7 with K pre-scaled. This establishes an equivalent
calculation on this input. The compiled instruction order remains unknown.

The [native replay](#five-layer-bf16-replay-in-metal) tests this
calculation directly in the private shader with the original Q/K.

Private study `r400-10-f0-qk5-dec23-01` contains the kernel calls,
controls, failed estimate, direct comparison and checks. Verify
`evidence.sha256` from the private QC root. It needs no new build tree.

## Five-layer BF16 replay in Metal

**December 23 · All 82,944 values at 59 directly observed checkpoints
matched the tagged 3.2.1 predictor bit for bit.** The final 1,024 values
also matched the saved input to the output head. This is the same first
French cross-language Clone, frame 0, residual codebook 2.

At `8514a5bd` the private Metal shader accumulated each lane's four
unscaled Q × K products with FP32 fused multiply-add, multiplied the
result by `1 / sqrt(128)` once and then called `simd_sum`. This was
the only arithmetic change from `r400-10-f0-stack-dec23-01`. The Swift
driver and input file were identical. The shader consumed the original
queries and shared keys directly. All partial sums ran on the GPU.

| Observed boundary | Checkpoints | Exact values |
| --- | ---: | ---: |
| Layer 1 | 15 | 21,504 / 21,504 |
| Layers 2–4 | 33 | 46,080 / 46,080 |
| Layer 5 through the final skip addition | 11 | 15,360 / 15,360 |

Of the 77 outputs available in both runs, 76 were identical. The only
changed values were offsets 120, 260 and 1,705 at layer 5 attention.
All three now matched MLX. The final eight dispatches ran for the first
time in this replay. A separate check against the isolated MLX kernels
confirmed all 6,144 normalized and rotated layer 5 query and key values.
The totals above count each directly observed checkpoint once.

**Scope.** Metal carried the computed state across all five layers.
The projection of 536 and the two prior cache positions per layer
came from the tagged reference. The 85 dispatches include intermediate
steps without corresponding tagged observations. This verifies one
predictor input under fixed history. The production engine, sampling and
QC harness remain unchanged. No speech or efficiency measurement ran.

The [output head replay](#metal-selects-1398-on-the-saved-state)
below starts from the saved final vector.

Private study `r400-10-f0-lanescale-dec23-01` retains `lane.patch`,
the build receipt, the input, 85 GPU outputs and the checks. Verify
`evidence.sha256` from the private QC root. Verify the product hashes
before reusing the mutable Metal slot.

## Metal selects 1398 on the saved state

**December 23 · Metal selected the same second residual code as MLX
3.2.1 for the first French cross-language Clone at frame 0.** This is
the first code that differed with the [shared draw stream](#first-mismatched-choice).
The primary was 444 and the first residual was 536.

At `7f3efe10` we verified and reused the private Metal library built
at `8514a5bd`. The input was Metal's saved layer 5 result. The GPU
passed its own normalized buffer to the Q4 head and the head's output
to the existing fused top-50 sampler and embedding lookup. The tagged
reference served as a bitwise check after each dispatch.

| Check | Result |
| --- | ---: |
| Final RMS normalization against tagged MLX | 1,024 / 1,024 exact |
| Raw Q4 scores against tagged MLX | 2,048 / 2,048 exact |
| Selected code's embedding against the model table | 2,048 / 2,048 exact |

Both calls used the same GPU sampler, temperature 0.9 and recorded
Float32 draw `0x3f32c8ca` (0.698376298). An independent CPU calculation
reconstructed the intervals below using the GPU filter's reciprocal
temperature multiplication and summing probabilities in code order.

| Scores supplied to the sampler | GPU code | Reconstructed interval |
| --- | ---: | --- |
| Original Metal control | 1380 | [0.69818278, 0.70136233) |
| Private Metal BF16 replay | 1398 | [0.69523778, 0.78025024) |

Each row retained 50 codes. They shared 48. The replay reproduced the
reference choice without changing the sampler. The [earlier output
head comparison](#frame-0-residual-2-normalization-and-projection) shows
why changing only the final normalization and projection was insufficient.

**Remaining inputs.** The five-layer replay still used the tagged
projection of 536 and the first pass's two cached positions per layer.
The draw was supplied. The production engine uses Philox by default.
This single decision makes no claim about independent speech, performance
or the Korean and Mandarin readings. Production and QC are unchanged.

The [direct projection of 536](#metal-projects-code-536-from-the-model)
below checks the starting vector separately.

Private study `r400-10-f0-readout-dec23-01` retains the kernel calls,
model bindings, raw scores, sampler parameters, both selected embeddings
and independent checks. Verify `evidence.sha256` from the private QC root.

## Metal projects code 536 from the model

**December 23 · Metal computed the exact input used by the five-layer
replay.** At `9a5d89e8` we reused the verified library built at
`8514a5bd` for the first French cross-language Clone, frame 0, position
2. The GPU inputs came from the verified hybrid model and token ID 536.
The three retained MLX captures agreed at each comparison.

| GPU operation | Bitwise matches to tagged 3.2.1 |
| --- | ---: |
| Read row 536 of predictor codec embedding table 0 | 2,048 / 2,048 |
| Q4 product before the learned bias | 1,024 / 1,024 |
| Expand the BF16 learned bias | 1,024 / 1,024 |
| Add the bias and round the sum to BF16 | 1,024 / 1,024 |

The embedding buffer went directly into `trace_q4`. This kernel uses
left-to-right BF16 rounding for the four-input sums used by the Q4
group offsets. It rounds the product to BF16 before `trace_skip` adds
the separate learned bias and rounds again. The bias changed 1,002
components. A check using the [saved CPU reconstruction](#separating-two-sources-of-rounding)
found 268 differences if the product rounding was postponed until
after the bias. One earlier grouped CPU calculation missed a product
value that still rounded to the correct final sum. Checking both
boundaries catches that case.

The output bytes matched the [five-layer replay](#five-layer-bf16-replay-in-metal)
input that led to [code 1398](#metal-selects-1398-on-the-saved-state).
These runs connect through identical saved buffers. This run ended at the
projection. It supplied 536, did not generate the first-pass key/value
cache and made no new sampling, audio or performance measurement.

The [two-position replay](#metal-reproduces-the-first-pass-caches)
below checks the cached history separately.

Private study `r400-10-f0-metal536-dec23-01` retains the input bindings,
four GPU results, checks and receipt. Verify `evidence.sha256` from the
private QC root. The production engine and QC harness are unchanged.

## Metal reproduces the first-pass caches

**December 23 · All 20,480 key and value entries matched 3.2.1 bit
for bit.** The private Metal replay at `5b8faf37` started with the
saved Talker state and primary code 444 for frame 0 of the first French
cross-language Clone. Metal looked up 444 in the model. Both input rows
matched both tagged MLX runs. The GPU computed its own cache throughout.

The two-row Q4 calculation differs from the single-row projection of
536. For this shape the [tagged MLX implementation](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/backend/metal/kernels/quantized.h#L985-L1080)
shares dequantized weights between positions. The private shader used
eight-value FP32 dot products, an eight-lane reduction and BF16 rounding
before adding the learned input bias. It applied rotary positions 0 and
1 and causal attention. Each of the first four layers passed its own
result to the next. Position 0 attended only to its own values.

| Predictor layer | Exact rotated keys | Exact values | Earlier Metal differences after BF16 rounding |
| --- | ---: | ---: | ---: |
| 1 | 2,048 | 2,048 | 2,129 |
| 2 | 2,048 | 2,048 | 2,637 |
| 3 | 2,048 | 2,048 | 2,946 |
| 4 | 2,048 | 2,048 | 2,649 |
| 5 | 2,048 | 2,048 | 2,466 |
| Total | 10,240 | 10,240 | 12,827 |

Each layer covers two positions, eight cache heads and 128 channels
for each of K and V. The last column compares the [earlier rounded
Metal cache](#what-crossed-between-engines) with MLX. Rounding itself
changed 17,915 entries in that earlier cache. The 12,827 count measures
how many still differed from MLX. Matching the intermediate arithmetic
recovered this history. The replay changed several operations together,
so the result does not isolate one responsible operation.

An independent read of the saved buffers matched the cache supplied
to the [five-layer replay](#five-layer-bf16-replay-in-metal) and
survived an FP16 round trip exactly. This checks representability for
these entries only. The private shader held BF16 results in float buffers.
The run stopped at layer 5 keys and values, before the attention output
and first residual selection. The earlier selection of 1398 still comes
from a separate replay. Production, QC and the independent audio results
are unchanged. No performance measurement ran.

The [linked replay](#metal-selects-536-then-1398-in-one-replay) below
computes both passes together.

Private study `r400-10-f0-prefix-dec23-01` retains `prefix.patch`,
the build receipt, model bindings, 77 GPU buffers and per-position
comparisons. Verify `evidence.sha256` from the private QC root and
verify the mutable build products before reuse.

## Metal selects 536 then 1398 in one replay

**December 23 · The private Metal predictor reproduced the first
two residual choices and all 4,096 raw scores for those decisions.**
At `0dea26f0` the inputs were the tagged Talker state, primary 444
and two recorded Float32 draws for frame 0 of the first French
cross-language Clone. This includes the [first choice that diverged
with shared draws](#first-mismatched-choice).

| Residual | Draw | Earlier Metal | Linked Metal | MLX 3.2.1 | Exact raw scores |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 0.394023299 | 536 | 536 | 536 | 2,048 / 2,048 |
| 2 | 0.698376298 | 1380 | 1398 | 1398 | 2,048 / 2,048 |

The replay recomputed both initial positions from the model and the
saved Talker vector. It ran all five layers, normalized both rows and
sampled only the last row of the first output projection. The existing
GPU top-50 sampler selected 536 and wrote its embedding. Pass 1 used
that same GPU buffer for its single-row projection. Each layer consumed
its own two pass 0 cache buffers. The second sampler selected 1398.

An independent check of the 183 dispatch records verified those buffer
identities, both sampler inputs and the score row offsets. All 20,480
cached values matched before and after pass 1. The two selected
embeddings matched their model rows. The reference scores, caches and
residual IDs served only as checks.

**The first cutoff still differs.** Reconstructing the Metal filter
from the GPU scores retained 51 IDs for book 1. Codes 1045 and 1856
tied at 13.875. The tagged MLX filter retained 50, excluding 1856.
The reconstructed upper boundary for 536 was 0.402141 on Metal and
0.402242 on MLX. The recorded draw fell inside both intervals.
Both filters retained the same 50 IDs for book 2. The tie explains
no selection difference here. Leave the sampler unchanged on this evidence.

The first attempt stopped after pass 1 normalization because the
original trace lacked `headPair`. We verified both vectors against two
later tagged captures and prior isolated results. The corrected attempt
repeated all 181 earlier GPU buffers bit for bit before the second head
and sampler ran. The private studies `r400-10-f0-linked-dec23-01` and
`r400-10-f0-linked-dec23-02` retain both attempts. Verify both manifests
from the private QC root. The second study reuses the verified shader
library from `r400-10-f0-prefix-dec23-01`.

**Scope.** This proves two connected decisions on a fixed
input. Production still uses its own arithmetic and default draws. No
independent speech, audio QC or performance measurement ran. The
[longer replay](#first-raw-score-difference-at-residual-5) below continues
the same frame.

## First raw score difference at residual 5

**December 23 · The private Metal predictor matched all 8,192 raw
scores and all four choices through residual 4.** The comparison stopped
before sampling residual 5. At `b50e37e2` we held the first French
cross-language Clone's frame 0 Talker state and primary code 444 fixed.
Metal computed the remaining inputs. We reconstructed the Float32 draws
from the tagged MLX keys and verified them against the recorded filtered
rows. The GPU consumed only four draws.

| Residual | Predictor pass | Cache positions used | Exact raw scores | Metal choice |
| --- | ---: | ---: | ---: | ---: |
| 1 | 0 | 0–1 | 2,048 / 2,048 | 536 |
| 2 | 1 | 0–2 | 2,048 / 2,048 | 1398 |
| 3 | 2 | 0–3 | 2,048 / 2,048 | 1974 |
| 4 | 3 | 0–4 | 2,048 / 2,048 | 1105 |
| 5 | 4 | 0–5 | 699 / 2,048 | Stopped before sampling |

At residual 5, 1,349 raw scores differed. The maximum absolute
difference was 0.25 and the root mean square difference was 0.07436.
The fifth filter and draw occur downstream of this difference. We
cannot conclude that a different code would have been selected or
that speech would have changed. Residuals 6–15 did not run in Metal.

The private shader extended rotary positions and attention to the
growing cache. All 183 saved GPU outputs from the earlier two passes
repeated exactly. An independent check of 495 dispatch records and
their saved outputs verified the four selected embedding handoffs,
all 40 key and value appends across five layers and the stop before
the fifth sampler. These checks establish continuity within Metal.
Matching earlier score rows leaves open the possibility that an
earlier internal state already differed from MLX.

The [pass 4 comparison](#residual-5-first-differs-in-layer-1-attention)
below checks the inputs, cache and first layer.

Private study `r400-10-f0-frame-dec23-01` retains `frame.patch`, the
build receipt, GPU buffers, dispatch records, verification and summary.
Verify `evidence.sha256` from the private QC root and check the mutable
build products before reuse. Production and the QC harness are unchanged.
No speech or performance measurement ran.

## Residual 5 first differs in layer 1 attention

**December 23 · One of 2,048 values differed after attention, before
the output projection.** We compared the saved Metal replay above
with the compiled per-pass predictor from `v3.2.1`. Both used the
same frame 0 Talker state and codes through 1105. The first differing
operation observed on pass 4 was the weighted attention output at
position 5. We stopped there.

| Boundary checked in order | Bitwise matches |
| --- | ---: |
| Embedding of 1105 | 2,048 / 2,048 |
| Q4 product, learned bias and rounded projection | 3,072 / 3,072 |
| Prior keys and values, positions 0–4 in all five layers | 51,200 / 51,200 |
| Layer 1 input norm, Q/K/V projections, Q/K norms and rotary outputs | 11,264 / 11,264 |
| Layer 1 attention output | 2,047 / 2,048 |

The six keys and values used by this layer also matched in their final
cache layout. The differing element was index 2,005 in the flattened
output, query head 15, key/value head 7, channel 85 (all zero-based).

| Value at that element | Result |
| --- | ---: |
| Tagged MLX | −0.0537109375 |
| Midpoint between adjacent BF16 values | −0.0538330078125 |
| Private Metal | −0.053955078125 |
| Independent high-precision calculation with the Float32 attention scale | −0.0538330428687802 |

The independent calculation used the same six rotated keys, rotated
query and value channel, with 60-digit decimal arithmetic for the dot
products, softmax and weighted sum. It landed about `3.51e-8` on the
Metal side of the midpoint. Using the mathematical scale instead of the
Float32 scale also rounded to Metal's value. Matching MLX requires
reproducing its intermediate rounding. The observation does not tell us
which internal operation crossed the boundary or whether this single
element accounts for the 1,349 differing scores.

**Reference checks.** At `53ed75fe` we built a private observer against
the 3.2.1 tag and pinned packages. Its MLX shader library matched the
retained library by SHA-256. Exposing intermediate tensors can affect
graph fusion, so we required all 10,240 raw scores for residuals 1–5
to match the earlier tagged captures. They did. The earlier pass 1
layer controls and initial cache matched too. No new sampling, speech,
QC or performance run took place. Production is unchanged.

The [single-value substitution](#one-attention-value-explains-the-residual-5-score-differences)
below tests whether this element accounts for the score differences.

Private study `r400-10-f0-r5-dec23-01` preserves the first launch,
which rejected the diagnostic argument before inference. The CLI
target lacked the compile flag used by the core framework.
`r400-10-f0-r5-dec23-02` uses the core framework's existing compile
and runtime checks and retains `observe.patch`, the capture, comparison
and build receipt. Verify both manifests from the private QC root.

## One attention value explains the residual 5 score differences

**December 23 · Changing only layer 1 attention element 2,005 eliminated
all 1,349 raw score differences on this pass.** The other 699 scores
were unchanged. All 2,048 then matched the tagged MLX row bit for bit.

At `a074a465` both private Metal runs started with the saved embedding
of 1105 and cache positions 0–4 for each layer. They recomputed the
projection and attention at position 5 with the same weights, shader
library and dispatch sequence. Both copied the fresh attention result
into a separate buffer for the output projection. The control reproduced
all 100 saved Metal outputs before the second run began.

In the second run the only change to that copy was the zero-based index
2,005, from −0.053955078125 to the tagged −0.0537109375. Both original
attention buffers were identical. Metal computed every later result.
All 86 downstream buffers matched MLX, including intermediate activations,
updated caches and the final score row.

| Boundary | Control differences from MLX | After substitution |
| --- | ---: | ---: |
| Layer 1 output projection | 130 / 1,024 | 0 |
| Layer 1 final state | 716 / 1,024 | 0 |
| Layer 2 final state | 894 / 1,024 | 0 |
| Layer 3 final state | 928 / 1,024 | 0 |
| Layer 4 final state | 935 / 1,024 | 0 |
| Layer 5 final state | 951 / 1,024 | 0 |
| Final normalization | 933 / 1,024 | 0 |
| Residual 5 raw scores | 1,349 / 2,048 | 0 |

**Scope.** This establishes sufficiency for frame 0 of the first French
cross-language Clone with a fixed history. Both runs stopped before
filtering or sampling. The choice, speech quality and performance remain
unmeasured. Production and the QC harness are unchanged.

The [direct Metal replay](#direct-metal-scores-for-residual-5) below
tests the attention arithmetic without replacing the value.

Private study `r400-10-f0-r5-swap-dec23-01` retains both runs, the
forwarded buffers, model bindings, dispatch records and verification.
Verify `evidence.sha256` from the private QC root.

## Direct Metal scores for residual 5

**December 23 · Metal reproduced all 2,048 tagged MLX scores bit for
bit without substitution.** At `b68abbf7` the private replay started
from Metal's saved embedding of code 1105 and its five prior cache
positions per layer. This is predictor pass 4 of frame 0 for the first
French cross-language Clone. The control reproduced all 100 earlier
Metal buffers and the same 1,349 score differences.

**Where rounding changed the result.** At layer 1, query head 15,
key/value head 7, channel 85 (flat index 2,005), the weighted sum was
−0.10632890462875366 and the sum of the six exponential weights was
1.9751617908477783. Only the final normalization changed. Both kernels
kept the same four-product sums, scale, SIMD reductions and BF16 cast.

| Calculation | FP32 result | After BF16 rounding |
| --- | ---: | ---: |
| Original Metal `sum / denominator` | −0.0538330115377903 | −0.053955078125 |
| Metal `sum * fast::divide(1.0f, denominator)` | −0.0538330078125 | −0.0537109375 |
| Tagged MLX vector attention | −0.0538330078125 | −0.0537109375 |

The original quotient was one FP32 step below the exact BF16 midpoint.
Multiplying by the FP32 reciprocal reached the midpoint, where rounding
to nearest even selected the MLX value. Standalone `fast::divide(sum,
denominator)` also matched. These are equivalent calculations on the
tested inputs. They do not establish the compiler's instruction sequence.

**Independent arithmetic check.** Before scoring, we compared the
standalone kernels with both FP32 and BF16 vector attention in the
retained 3.2.1 MLX library. For each of the five layers and cache lengths
3 through 6 we measured weights separately using unit vectors in the
first few value channels. We used the original values for every attention
output comparison. Each standalone calculation matched all 1,440 weights,
40,960 FP32 values and 40,960 BF16 values. The six-position comparisons
accounted for 480 weights and 10,240 values at each precision.

The first diagnostic evaluated several division expressions in one
kernel. Its fast division result disagreed with the standalone BF16
kernel at the affected element. Its reciprocal expression still differed
from MLX at 808 of 10,240 FP32 outputs with six positions. We retained
that failed check and tested each expression in a separate entry point.
Use the standalone results when reproducing this study.

**Direct score replay.** We chose the explicit fast reciprocal before
checking the logits and applied it uniformly to all heads in all five
layers. Each output projection read the actual Metal attention buffer.
No measured weights, substituted elements or MLX activations entered
the scoring pass. All 100 buffers matched the tagged reference, covering
205,824 values including cache copies. Exactly the 1,349 previously
different scores changed. The other 699 stayed identical.

Private study `r400-10-f0-r5-round-dec23-01` retains the initial probes,
an import failure, the retry and the multi-output discrepancy. Study
`r400-10-f0-r5-direct-dec23-01` retains the standalone `direct.patch`,
build receipt, `direct.py`, both dispatch records and verification.
Verify both manifests from the private QC root. Use Python safe-path
mode (`-P`) for the stored diagnostics to avoid local module shadowing.

**Limit.** The replay stopped before filtering or sampling residual 5.
It establishes this numerical cause on fixed history. Independent
generation, final speech, speed and memory remain unverified. Production
and QC are unchanged.

## Eleven linked choices and the residual 12 stop

**December 24 · Metal matched 22,528 raw scores and all 11 choices
through residual 11.** The next row differed at 43 of 2,048 indices.
The replay stopped before drawing residual 12. Residuals 13–15 did
not run.

At `7a621f60` we reused the verified private Metal library from the
[direct residual 5 study](#direct-metal-scores-for-residual-5). We fixed
the first French cross-language Clone's frame 0 Talker state and primary
444. Metal computed the two initial cache positions and used the standalone
fast reciprocal for every subsequent single-query attention calculation.
It grew its own caches and passed each selected embedding to the next
projection. Each draw used the Float32 uniform reconstructed from the
corresponding recorded MLX key, only after all 2,048 scores matched.

| Residuals | Exact raw scores | Metal choices in order |
| --- | ---: | --- |
| 1–4 | 8,192 / 8,192 | 536, 1398, 1974, 1105 |
| 5 | 2,048 / 2,048 | 474 |
| 6–11 | 12,288 / 12,288 | 77, 392, 1822, 266, 1042, 1603 |
| 12 | 2,005 / 2,048 | Unsampled |

**The 43 differences were below the cutoff.** On pass 11 with 13 cache
positions, the first differing score was at zero-based index 146.
The maximum absolute difference was 0.125 and the RMS difference was
0.01130. The highest score affected in either row was 18.75. Both rows
had the same 48 scores above 19.5 and the same five tied at 19.5.
All 53 matched bit for bit.

The recorded MLX filter kept two of those five ties. Applying the Metal
temperature and cutoff rule to the saved scores would keep all five.
This difference in filter policy is separate from the 43 raw differences.
We did not execute the twelfth Metal sampler or infer its choice. There
is no evidence here that the changed scores altered the reading.

**Controls and limits.** Before drawing 474, all 395 saved Metal outputs
through the fourth choice and all 100 outputs of the corrected fifth
pass matched. An independent check of 1,202 dispatch records verified
110 cache appends, all 11 embedding handoffs and the stop. The tagged
observer exposed 402 additional non-score comparisons through residual 5,
including repeated cache positions. The check for complete internal
agreement failed on two buffers at residual 4. One layer 2 SwiGLU value
and two values in its down projection differed. The residual addition
rounded to the same BF16 state. All observed caches and raw score rows
through residual 5 matched. Later intermediate MLX states remain unverified.

Private study `r400-10-f0-linked-dec24-01` retains the plan, runner,
outputs, failed internal comparison, verification and summary. Check
`evidence.sha256` from the private QC root before reuse. No production
code, sampling policy or QC checks changed. This replay cannot establish
independent speech parity or performance.

## Residual 12 normalization, projection and cutoff ties

**December 24 · Both cutoff rules selected 783.** With identical inputs,
Metal and tagged 3.2.1 MLX matched bit for bit on final RMS normalization
and the Q4 output projection. One earlier layer 5 feed-forward value
accounted for all 43 score differences. A private Metal calculation
recovered all 2,048 scores without substitution.

### Where the 43 differences came from

At `92216265` we kept the same frame 0 Talker state, primary 444 and
eleven choices ending in 1603. We extended the private tagged MLX
observer through predictor pass 11. Its 24,576 raw scores matched all
three retained captures. Its earlier shared tensors matched the previous
observer. Separate MLX calls to the final norm and output head reproduced
the compiled results before we exchanged inputs.

On **both** engines we applied RMS normalization to each engine's final
state, then separately applied head 11 to each normalized vector. For
each input the engines agreed on all 1,024 normalization values and
2,048 scores. The comparison below follows the engines' own inputs.

| Residual 12 boundary | Different values |
| --- | ---: |
| Input embedding, projection, caches and layers 1–4 | 0 |
| Layer 5 through the gate and up projections | 0 |
| SwiGLU product | 1 / 3,072 |
| Down projection | 27 / 1,024 |
| After residual addition | 14 / 1,024 |
| Final RMS normalization | 14 / 1,024 |
| Output scores | 43 / 2,048 |

Changing only SwiGLU element 1,401 (zero-based) from 0.09375 to the
tagged 0.0947265625 eliminated every subsequent difference. The control
reproduced the original Metal results. The same gate value also appeared
at residual 4, layer 2, element 529. There the residual addition absorbed
the difference before it could reach the output.

### What the cutoff changed

We checked the GPU sampler against the saved residual 11 choice and
embedding. Then we used the recorded residual 12 draw of 0.523920536
with the same Metal sampler and temperature in four separate calls.
For the 50-candidate control we lowered only the three ties excluded
by the recorded MLX mask to the highest score below the cutoff. This
kept the original scores of all 50 retained candidates. The inclusive
calls used the untouched rows. The intervals below are CPU estimates.
The code selections and corresponding embeddings came from the GPU.

| Candidate set | Metal row | Tagged MLX row | Estimated interval for 783 |
| --- | ---: | ---: | ---: |
| All 53 at or above the cutoff | 783 | 783 | 0.470772–0.545833 |
| Recorded MLX 50 | 783 | 783 | 0.472422–0.547746 |

The three extra ties carried about 0.35% of the inclusive probability
mass. The recorded MLX choice was also 783. The distribution changed,
so the result cannot establish equivalence for other draws. The tie
test was separate from the earlier linked run, which ended before draw 12.

### Direct Metal reproduction

At both differing coordinates the gate was −6.84375. The mathematical
exponential of its magnitude is about 938.000047832. The BF16 midpoint
between 936 and 940 is 938. Only the exponential inside the private
SwiGLU calculation changed.

| Metal calculation | FP32 exponential | BF16 | Residual 12 product |
| --- | ---: | ---: | ---: |
| Precise exponential | 938.0000610352 | 940 | 0.09375 |
| `fast::exp` | 937.9996948242 | 936 | 0.0947265625 |

The precise exponential was closer to the mathematical value. The fast
exponential reproduced MLX's products for all 168,960 elements in the
55 saved single-query gate and up pairs across passes 1–11. The original
calculation missed two. We passed the computed layer 5 product directly
through the Metal down projection, residual addition, normalization and
output head. Every result matched MLX. The final row was identical to
the tagged input used for the cutoff comparison. This establishes an
equivalent calculation on the observed inputs. MLX's exact compiled
instruction sequence remains unknown.

Private study `r400-10-f0-r12-dec24-01` holds the tagged observer,
cross-checks and cutoff controls. Study `r400-10-f0-r12-exp-dec24-01`
holds the direct Metal calculation, controls and dispatch verification.
Verify both manifests from the private QC root. No production code,
QC checks or sampler policies changed. Residuals 13–15, independent
speech and performance remain untested by these studies.

## Thirteen linked choices and the residual 14 stop

**December 24 · Metal matched all 26,624 raw scores and all 13 choices
through residual 13.** The first different score row was residual 14.
The replay stopped before that draw. Residual 15 did not run.

At `db5b99f6` we reused the private Metal library from the
[SwiGLU study](#residual-12-normalization-projection-and-cutoff-ties).
We held the first French cross-language Clone frame's incoming MLX Talker
state and primary 444 fixed. Metal computed the two initial cache positions
as before. Each subsequent single-query pass used the standalone fast
reciprocal in attention and `fast::exp` in SwiGLU across all five layers.
Metal extended its own caches and fed each selected embedding to the next
pass. No intermediate MLX values were substituted. Each draw used the
uniform reconstructed from its recorded key only after all 2,048 raw
scores matched the three retained MLX captures bit for bit.

| Residuals | Matching raw scores | Metal choices in order |
| --- | ---: | --- |
| 1–5 | 10,240 / 10,240 | 536, 1398, 1974, 1105, 474 |
| 6–11 | 12,288 / 12,288 | 77, 392, 1822, 266, 1042, 1603 |
| 12 | 2,048 / 2,048 | 783 |
| 13 | 2,048 / 2,048 | 1529 |
| 14 | 1,171 / 2,048 | Unsampled |

**What changed.** Through residual 12, just seven saved predictor buffers
differed from the [earlier replay](#eleven-linked-choices-and-the-residual-12-stop).
They were the two previously identified SwiGLU products, their down
projections, and the residual 12 final state, normalization and scores.
All seven now matched the tagged observer. This also resolved the earlier
residual 4 difference that had rounded away before scoring.

**Where we stopped.** Pass 13 consumed the embedding for code 1529 and
used 15 cache positions. Of 2,048 scores, 877 differed. At zero-based
index 3, the first difference, Metal gave 14.0 and MLX gave 14.0625.
The maximum absolute difference was 0.25 and the RMS difference was
0.06350. Eleven of the 50 scores retained by MLX differed. Both rows
had a cutoff of 21.125. Applying the inclusive rule to the saved rows
retained exactly the recorded 50 on MLX and those same 50 plus code
843 on Metal. That code scored 21.0 on MLX and 21.125 on Metal.
The raw differences precede filtering. Whether the selected code would
change remains unknown.

**Evidence and limits.** A separate readback verified 1,404 dispatches,
130 cache extensions and 13 embedding handoffs. The tagged intermediate
observations available then ended at pass 11. The [next study](#residual-14-first-differs-in-key-rotation)
checked the caches directly. This single frame cannot establish independent speech parity,
waveform quality or performance. Production and QC are unchanged.

Private study `r400-10-f0-combined-dec24-01` records a variable reuse
error in the tensor layout check before any GPU work. The corrected
`r400-10-f0-combined-dec24-02` holds the connected run, verification
and summary. Verify each `evidence.sha256` from the private QC root.

## Residual 14 first differs in key rotation

**December 24 · All 10,240 new pass 12 cache values matched.** At
`496193c5` the first observed difference on pass 13 was one rotated key
in predictor layer 4. Changing which product rounds first reproduces
the difference. The [direct Metal comparison](#metal-reproduces-all-residual-14-scores)
below tests the effect on all 877 raw score differences.

### Cache and input checks

We extended the private 3.2.1 MLX observer by two passes on the same
French cross-language Clone frame. The 28,672 raw scores matched three
retained MLX captures. All 1,103 shared observations, including the
pass 0–11 tensors, matched the previous observer. We reused the saved
Metal run and made no sampling calls.

Pass 12 consumed 783. Each of the five layers preserved its 13 previous
positions and appended one rotated key and one value of 1,024 elements
each. The full 14-position caches matched bit for bit. All 99 checks
on this pass agreed, including the output scores for residual 13.

Pass 13 consumed 1529 from embedding table 12. The lookup, Q4 product,
bias and projected input agreed. So did all observed boundaries through
layer 3. In layer 4 the projections, normalized queries and keys, and
rotated queries agreed. Only index 595 of the 1,024 rotated key values
differed. Both engines copied their result unchanged into position 14.

### Why the rotated key differs

At zero-based key head 4, pair 19, the normalized inputs at indices
531 and 595 were `x = 1.0703125` and `y = −1.109375`. The second output
is `x × sin + y × cos`. A fused multiply-add (FMA) rounds after adding
the other product. That other product has already rounded to FP32.

| Calculation for index 595 | FP32 | BF16 |
| --- | ---: | ---: |
| Private Metal reconstruction, `fma(x, sin, round32(y × cos))` | −0.8339843153953552 | −0.83203125 |
| MLX reconstruction, `fma(y, cos, round32(x × sin))` | −0.833984375 | −0.8359375 |

The MLX result lies exactly halfway between the BF16 values. Rounding
to nearest even chooses −0.8359375. The other result is one FP32 step
closer to zero. The same sine and cosine suffice to explain the split.

**Independent checks.** We ran only the rotation on the common key
through the retained private Metal and MLX BF16 kernels. Each reproduced
its own 1,024 values. The MLX FP32 kernel supplied a wider control and,
on unit inputs, the coefficients. With those coefficients, fusing the
cosine product in both halves reproduced all 1,024 MLX FP32 values.
Fusing the first product in both halves missed 113. The private kernel
also matched a separate cancellation control. Across all 12,288 saved
query and key values up to this point in pass 13, each reconstruction
matched its respective BF16 outputs. The orders differed only at this
one key. This establishes equivalent arithmetic on these inputs. The
exact compiled instruction sequence remains unverified.

Private study `r400-10-f0-r14-dec24-01` holds the observer, capture,
rotation controls and verification. Verify `evidence.sha256` from the
private QC root. This study stopped at the rotation. It did not change
production or QC, generate audio or measure performance.

## Metal reproduces all residual 14 scores

**December 24 · All 877 score differences disappeared.** The 1,171
scores that already matched stayed identical. The corrected Metal
pass matched all 100 observed buffers and all 2,048 raw scores from
tagged MLX 3.2.1. This result covers one pass of the first French
cross-language Clone frame with the preceding history held fixed.

At `7a311edb` we built both calculations in one private Metal library.
We used code 1529 from embedding table 12 and the ten verified Metal
cache buffers through pass 12. The original calculation reproduced
all 100 saved Metal buffers and the same 877 mismatches before the
second run started. Both runs used identical weights, buffer connections
and dispatch parameters. We kept the first rotary output unchanged and
changed only the second output for queries and keys at position 14.

| Calculation | Second output before BF16 conversion | Layer 4 key at index 595 |
| --- | --- | ---: |
| Original | `fma(x, sin, y * cos)` | −0.83203125 |
| Changed | `fma(y, cos, x * sin)` | −0.8359375 |

The GPU computed the new key directly. We supplied no MLX intermediate
values. For each run we also reconstructed both orders on its normalized
queries and keys across all five layers. Only layer 4 key index 595
changed directly under this arithmetic comparison. Layer 5 received a
different input from layer 4.

| Values differing from MLX | Original | Changed |
| --- | ---: | ---: |
| Layer 4 rotated key | 1 | 0 |
| Layer 4 attention output | 19 | 0 |
| Layer 4 final state | 728 | 0 |
| Layer 5 final state | 934 | 0 |
| Final normalization | 945 | 0 |
| Raw scores | 877 | 0 |

The same inclusive cutoff applied to the saved score rows kept 51
candidates before the change and the exact 50 recorded by MLX afterward.
Code 843 moved from 21.125 to 21.0, below the cutoff of 21.125.
All 11 differing scores among the recorded 50 matched after the change.

**Limits.** Both runs stopped before draw 14. The [connected replay](#one-complete-predictor-frame-matches-mlx)
below checks the earlier positions and final two choices. This isolated
result does not establish speech parity or efficiency. Production and QC
are unchanged.

Private study `r400-10-f0-r14-rope-dec24-01` retains `rotate.patch`,
the build receipt, both runs and verification of all 200 dispatches.
Verify `evidence.sha256` from the private QC root before reuse.

## One complete predictor frame matches MLX

**December 24 · All 30,720 raw scores and 15 residual choices matched
3.2.1 bit for bit.** At `d47a3add` we ran frame 0 of the same French
cross-language Clone request in one connected private Metal replay.
There was no discrepancy through residual 15.

We started from the saved 3.2.1 Talker state and primary code 444.
Metal looked up 444 and computed both initial cache positions. For each
single-query pass it used the fast reciprocal in attention and the fast
exponential in SwiGLU. The two-position prefill and the rotation at
position 2 were unchanged. At positions 3–15, `trace_later_rotate_cosine`
fused the cosine product in the second rotary output for queries and keys.

The replay checked each raw score row against the retained reference before
the GPU sampler used the uniform reconstructed from the corresponding
MLX key. Each selected embedding became the next pass's input. Saved
caches, residual codes and intermediate outputs served only as checks.

| Residuals | Exact raw scores | Metal choices in order |
| --- | ---: | --- |
| 1–5 | 10,240 / 10,240 | 536, 1398, 1974, 1105, 474 |
| 6–10 | 10,240 / 10,240 | 77, 392, 1822, 266, 1042 |
| 11–13 | 6,144 / 6,144 | 1603, 783, 1529 |
| 14 | 2,048 / 2,048 | 980 |
| 15 | 2,048 / 2,048 | 1485 |

**Readback.** We verified the connections across 1,506 GPU dispatches,
including 140 cache extensions and 14 embedding handoffs. All ten key
and value buffers reached 16 positions. The last draw wrote the final
code without another embedding lookup. The 1,304 saved Metal buffers
through draw 13 and all 100 outputs from the corrected standalone pass
13 matched. We also checked 1,298 tagged MLX tensors through pass 13.
For pass 14 the reference covers scores and the selected code, with
no tagged intermediate tensors. All 15 score rows matched three
retained MLX captures.

**Limits.** On nine rows the inclusive Metal cutoff would retain 51–56
candidates compared with MLX's 50. The recorded draws still chose the
same codes. Other draws may differ. This replay supplied the incoming
Talker state, primary and draws. It did not test independent generation,
later frames, delivered audio or efficiency. Production and QC are
unchanged. The [earlier Talker comparison](#frame-0-talker-state-exchange)
found only 176 of 2,048 state values equal after rounding Metal to BF16.

Private study `r400-10-f0-three-dec24-01` retains the plan, connected
runner, outputs and verification. Check `evidence.sha256` from the
private QC root before reuse. The shader library comes from
`r400-10-f0-r14-rope-dec24-01`.

## First Talker difference in the prompt

**December 24 · Frame 0 of the same French cross-language Clone.**
The first value of the first assistant row already differs at the Q8
text lookup, before the text projection or any Talker transformer layer.
Rounding the lookup once to BF16 on the GPU reproduced all 12,288
captured lookup values. The next difference is in the first projection
and its activation. The final Talker states still differ.

**Controls.** Private builds of Metal at `7abd2a73` and MLX at
`v3.2.1` ran the same request through prompt processing and stopped
before sampling. Each regenerated its own 2,048-value incoming state
bit for bit against the [saved controls](#frame-0-talker-state-exchange).
The prompt had 236 rows, 17 target tokens and 170 reference frames.
The three role, three special, 55 combined text and four language
prefix IDs matched. In each engine all 483,328 assembled values reached
the Talker unchanged. The first three rows were exactly the projected
role values. The MLX projection readbacks also matched the original
outputs. These checks exclude the two-token MLX warm-up.

**Lookup.** The [Metal lookup](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L1728)
unpacks a byte and evaluates `q * scale + bias` in FP32. The
[tagged row reader](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TextEmbeddingRows.swift#L187-L196)
returns BF16. Reconstructing the six rows directly from packed weights
and their 64-value groups matched every native Metal result. The first
value was `-0.01238250732421875` in Metal and `-0.01239013671875` in MLX.
The only GPU arithmetic change in the second Metal run was a BF16 cast
after the affine sum, before the first Q4 projection.

| Values different from MLX | Three role rows | Three special rows |
| --- | ---: | ---: |
| Native FP32 lookup | 4,616 / 6,144 | 4,497 / 6,144 |
| CPU control rounding both the Q8 product and sum | 4,285 | 4,579 |
| Metal rounding only the Q8 sum | 0 | 0 |
| First projection after SiLU, with the corrected input | 3,536 | 3,476 |
| Second projection, with the corrected input | 3,663 | 2,921 |

The last two comparisons round the captured Metal outputs to BF16
for comparison only. Metal still runs both projections in FP32.

**Next calculation.** Metal [fuses the first Q4 projection, linear bias
and SiLU](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L1370).
At row 0, channel 0 its rounded activation was `0.00189971923828125`
and MLX's was `0.00189208984375`. On the identical six input rows,
a CPU reconstruction unpacked the Q4 weights, accumulated in FP64 and
rounded through FP32 to BF16. Rounding only after adding the linear
bias missed 4,263 of the 12,288 tagged **pre-activation** values.
Rounding the dot product to BF16 and then rounding the biased result
to BF16 matched all 12,288. The [GPU replay](#first-text-projection-and-silu)
below checks those boundaries directly. The longer text uses a
different tiled path.

**Separate Clone inputs.** Both Metal runs used identical speaker
vectors, reference codes and codec sums. Tagged MLX reproduced the
retained speaker vector and codes. Across engines, 39 of 2,720 codes
differed in eight reference frames, first at zero-based frame 14,
book 12. One difference was in the primary book. Rounding both speaker
vectors to BF16 left 306 of 2,048 values different. These inputs
enter later in prompt order and cannot explain the role lookup.
Their effect on the final state remains unisolated.

**Limit.** After rounding Metal's final state to BF16, 175 values
matched MLX with the lookup change versus 176 originally. This is
evidence for one operation only. No output, quality, speed or device
claim follows. Product code and the QC harness are unchanged.

**Recovery.** Under `r400-10-f0-prompt-dec24-`, attempts `01` and `02`
retain failed CLI build checks. Attempt `03` holds the native Metal
control and an MLX startup failure after observing warm-up. Use `04`
for the actual tagged generation and `05` for the one-change GPU run.
Verify the five `evidence.sha256` manifests from the private QC root.
Attempt `05` also holds `prior.json`, `model-links.json`, `summary.json`,
`verify.py` and `projection.py`. Verify product hashes before reusing
either slot. The native control can be rebuilt from `03/metal.patch`.

## First text projection and SiLU

**December 24 · Metal matched all 36,864 MLX values at three points.**
Two independent groups of three rows used the [verified Q8 lookup
outputs](#first-talker-difference-in-the-prompt) from the first French
cross-language Clone. The private Metal replay at `1c39df8f` read the
packed Q4 weights, group scales, group offsets and linear bias from the
installed model. Only the six Metal input rows and model weights drove
the calculation. The comparison used the tagged 3.2.1 tensors.

| Bit-exact values against MLX | Role | Special |
| --- | ---: | ---: |
| BF16 dot product before linear bias | 6,144 / 6,144 | 6,144 / 6,144 |
| BF16 result after linear bias | 6,144 / 6,144 | 6,144 / 6,144 |
| SiLU output | 6,144 / 6,144 | 6,144 / 6,144 |

**What changed the result.** The original three-row kernel reproduced
both prior Metal activations bit for bit. Rounding its biased projection
only at the end left 4,263 differences against MLX. Rounding the dot
product to BF16, adding the BF16 linear bias, then rounding again
eliminated all 4,263. With these exact inputs to SiLU, rounding the
ordinary FP32 activation only at the end still missed 4,903 values.
Using the [staged sigmoid](#rounding-inside-swiglu) with `fast::exp`
and rounding the final multiply matched all 12,288 activations.

**Why we also checked the dot product.** A private 3.2.1 observer
recomputed the pinned `QuantizedLinear` operation up to `quantizedMM`.
Adding the original linear bias reproduced every tagged FC1 value.
All 23 shared observations, including the input rows and final
Talker state, matched the earlier MLX run. Against that direct
reference, Metal's original reduction rounded to BF16 differed at
two role values and one special value. The FP64 reconstruction
also missed three. All three differences disappeared after bias.

The [MLX wide calculation](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/backend/metal/kernels/quantized.h#L985-L1080)
dequantizes weights before multiplication. Eight lanes accumulate
eight-value chunks and combine partials at offsets 4, 2 and 1.
Reproducing this order on CPU and then in Metal matched every
tagged BF16 dot product. The final shader calculated the dot,
bias and activation together, with separate readbacks to check each
boundary. The new order made no difference to the biased or activated
outputs on these rows. Its performance cost remains unknown.

**Scope and recovery.** This private replay stops at SiLU. The
[second projection](#second-q4-text-projection) uses its saved outputs.
The longer text, Clone inputs, complete Talker, final audio and
efficiency remain open. No production or QC changes.

Under `r400-10-f0-text-`, `fc1-dec24-01` retains the initial shader
and the failed post-run count check. It expected 16 dispatches
for seven calculations per group. The corrected `fc1-dec24-02`
verified all 14 buffers byte for byte against the first run and
checked that the inputs stayed unchanged. `dot-dec24-01` retains
the MLX observations. `wide-dec24-01` holds the final shader,
six GPU readbacks, summary and prior manifest hashes. Verify each
`evidence.sha256` before reuse.

## Second Q4 text projection

**December 24 · All 12,288 outputs matched tagged MLX 3.2.1 bit for bit.**
The private replay used the saved [Metal SiLU activations](#first-text-projection-and-silu)
for the same French cross-language Clone. The three assistant role rows
matched first. The three special-token rows matched next. Neither group
triggered the stop rule.

| FC2 output | Exact values | Maximum absolute difference |
| --- | ---: | ---: |
| Assistant role | 6,144 / 6,144 | 0 |
| TTS start, end and padding | 6,144 / 6,144 | 0 |

**Calculation.** At `58ba1c27` we verified that the engine sources and
build settings were unchanged since `1c39df8f` and reused the verified
eight-lane Metal shader. Two dispatches used the packed
`talker.text_projection.linear_fc2` weights, scales, group offsets
and linear bias. Each rounded the dot product and the biased sum to
BF16. FC2 has no activation. The inputs and weights remained unchanged
and the output buffers were disjoint. Both outputs matched the
original projected rows and the separately evaluated FC2 controls
in both tagged captures. The role output also matched the first
three rows actually passed to the tagged Talker.

**Scope.** This verifies FC2 outputs from saved Metal inputs. The
first and second projections ran in separate replays. The longer
text follows a different path. [Metal](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift#L791)
projects the reference and target separately. [Tagged MLX](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSPromptAssembly.swift#L152-L154)
projects all 55 text IDs together. The [longer text comparison](#first-difference-in-the-55-text-rows)
uses those rows before codec padding. Full Talker state, audio and
performance remain unverified. Production and QC are unchanged.

**Recovery.** Verify `r400-10-f0-text-fc2-dec24-01/evidence.sha256`
from the private QC root. It covers the two output buffers, bindings,
dispatches, runner, plan and comparison. The input and shader receipts
are in `r400-10-f0-text-wide-dec24-01`.

## First difference in the 55 text rows

**December 24 · The first projected value differs in FP32 and matches
after BF16 rounding.** For the same French cross-language Clone,
Metal at `9cc4e5ec` and tagged MLX 3.2.1 agreed on the 38 reference
and 17 target token IDs, in order. All 112,640 text lookup values
matched with the [private Q8 correction](#first-talker-difference-in-the-prompt).

Metal projected the two groups separately with its existing tiled
Q4 kernels. MLX projected the 55 rows together. The private Metal
build kept the Q8 rounding change and the original FP32 projection
arithmetic. The [three-row kernel](#first-text-projection-and-silu)
does not handle these group sizes.

We compared the stored FC2 outputs in prompt order, before adding
codec padding. The first difference was reference row 0, channel 0,
at row 9 of the complete prompt (zero-based).

| Value at the stop | Result |
| --- | ---: |
| Metal FP32 | 0.048409439623355865 |
| Tagged MLX BF16 | 0.04833984375 |
| Metal rounded once to BF16 | 0.04833984375 |

The first comparison stopped there. The [rounded comparison](#first-fc2-difference-after-bf16-rounding)
below resumes at the same value.

**Controls.** Each build reproduced its own previous 2,048-value
Talker state and 236-row input. Within each engine, adding its own
codec padding back to the projected body reconstructed every value
in those 55 prompt rows. The MLX readback excluded the appended
end token and matched its separately recomputed FC2 output. The
captures stopped before sampling. No shipping or QC code changed.

## First FC2 difference after BF16 rounding

**December 26 · Rounding the final Metal output alone fails at reference
row 0, channel 2.** This is prompt row 9, before codec padding. All indices
are zero-based. We verified the saved 38 reference and 17 target rows,
excluded the appended MLX end token and rounded each tested Metal FP32
value to the nearest BF16 value with ties to even. Channels 0 and 1
matched tagged MLX 3.2.1 bit for bit. We stopped at channel 2.

| Reference row 0, channel 2 | Value | Bits stored as FP32 |
| --- | ---: | --- |
| Metal FC2 | 0.006270682439208031 | `0x3bcd7a4c` |
| Metal after rounding | 0.006256103515625 | `0x3bcd0000` |
| Tagged MLX FC2 | 0.00616455078125 | `0x3bca0000` |

The gap is exactly three BF16 steps at this magnitude. A second check
selected the closer of the two neighboring BF16 values for each of the
three channels. It confirmed the same result. Adding each engine's own
codec padding reproduced all three values in its saved Talker input.
The other 112,637 outputs, including the entire target, remain untested
with this rounding rule.

This rules out a fix limited to rounding the FC2 readback on this row.
It leaves the input to FC2, the projection arithmetic and the effect
of grouping open. The effect on speech is unknown. Each output channel
uses the full input row, so the next comparison starts at **channel 0**
of the saved SiLU outputs for reference row 0. Compare Metal's captured
FC2 input with the tagged MLX recomputation that reproduced the original
FC2 output. Check whether BF16 rounding removes the first difference.

**Recovery.** At `732963da` we verified all 8,117 entries in 44 prior
manifests and the 16 model links in `r400-10-f0-text-body-dec24-01`.
That study holds the projections and the intermediate arrays
`metal-01/bodyRows38Mid.json` and `mlx-01/bodyMid.json`. Verify its
`evidence.sha256` and the five entries in
`r400-10-f0-text-rounded-dec26-01/evidence.sha256` before reuse.
No build, generation or QC changes were needed.

## Historical overview

The maintainer retired the R400-09 recovery plan on December 22.
The [roadmap](../ROADMAP.md) now targets exact reproduction of shipped
3.2.1 speech while retaining Metal 4 speed and efficiency. The studies
and procedures below record prior work. They do not assign new work.

Start with the [root cause classifications](metal4-speech-root-causes.md)
to see which explanations the Korean and Mandarin evidence rules out,
which conclusions depend on a specific replay and what remains open.

The [production feedback review](#stage-a-decision) closed at stage A.
The [rare primary choices](#rare-primary-choices) also failed to
distinguish the regressions. A separate [residual binding defect](#residual-bindings-and-q4-rounding)
produced [no numerical change on the tested Mac inputs](#native-projection-result).
The [projection repair](#projection-repair) preserves the tested code
sequences. [Two rounding steps](#what-changed-the-mandarin-predictor-choice)
explain an early Mandarin code change on fixed inputs. No speech
benefit has been demonstrated. [Widening MLX activations and feedback](#activation-precision-in-the-released-mlx-engine)
brought early probabilities much closer to Metal. The selected Built-in
requests lost two net exact matches and the extreme Mandarin slowdown
did not recur. The [repetition penalty check](#does-the-talker-favor-repeated-codes)
found no consistent excess on the two affected histories.
The [feedback substitutions](#feedback-before-the-mandarin-lag-and-korean-split)
explain how earlier residuals can move attention and the next choice.
The [Korean predictor replay](#korean-predictor-at-group-215)
separates two effects of rounding on the codes available to sample
and their probabilities. On the [same recorded Metal histories](#text-attention-on-matched-histories),
both engines tracked the slow Mandarin readings and would stop early
on Korean passages 2 and 4 with Metal's draw. The [code comparison](#why-the-audio-codes-diverged)
separates the effect of random draws from changes in probability.
[Changing the first residual in frame 1](#mandarin-pace-after-changing-code-193)
advanced text progress in all three slow Mandarin readings. The reverse
change delayed three faster readings and advanced one. On [reading 7](#why-reading-7-chose-193-or-229)
the released Talker output alone moved Metal from 193 to 229.
[Tracing that output](#mandarin-reading-7-inside-the-talker) found
an interaction between the accumulated state and final normalization.
Changing the normalization alone kept 193 on Metal. The timing effect
on one text does not explain the engine regression.
The [complete code sequences](#probabilities-of-the-korean-endings-and-mandarin-openings)
showed no consistent shift toward either failure. That comparison is closed.
The [final external review](#external-review-decisions)
explains which proposed checks the existing evidence already covers.

**Keep the desktop release on hold.** When we [exchanged earlier audio groups](#exchanging-earlier-audio-groups),
both engines fell behind on the slow Mandarin opening. At the Korean
handoff only Metal continuing its own history stopped by query 322.
Applying the released sampling rule to the recorded Metal scores and draws
preserved all 5,153 Korean choices, including the stop. No correction qualified.

The [Korean early stops](#korean-early-stops-on-retained-histories)
and slow readings remain open. One Mandarin take needed 32.32 seconds for
text the released CLI read in 6.56 seconds. The extra time accumulated
throughout the passage. Two Japanese stress cases show a similar pattern.
The original Mandarin waveform warning has a separate explanation.
An independent CPU decoder reproduced all 127 affected sample positions.
The [word alignment comparison](#korean-word-loss-and-french-clone-endings)
locates the Korean losses inside two words. The French rank changes
disappeared on longer endings, with mixed changes in voice similarity.
Keep the [German consonant controls](#german-compound-and-final-consonant).

The [paired prefix comparison](#paired-prefix-results) recovered the
first two frames on both engines. The first split on the two affected
readings followed the random draw. Later score differences also changed
choices, including on an intact ending. No correction qualified for step 3.
On [the same 322 Korean groups](#same-korean-stop-on-both-engines),
both engines stopped. Both continued on the first 322 released groups.
When [both engines chose their own codes with exchanged random draws](#korean-random-draw-crossover),
only Metal with its original draws stopped by query 322. The cause of
the missing speech remains open. The [Code Predictor comparison](#korean-code-predictor-arithmetic)
separates the effect of the Talker input at book 6 from score rounding
at book 3. [Replaying the Talker](#korean-talker-at-frame-1) changed
book 6 with accumulated MLX states. Every individual operation tested
in isolation preserved the original choice. On [four retained Korean
histories](#korean-progress-on-four-histories), only the failing path
ended before sustained attention reached sentence five. Its stop
probability rose sharply before the sampling filters were applied.
In the [final group replay](#korean-final-group-feedback), the 15
residual codes carried most of that increase. Given the first 321
Metal groups and the same draws, the [tagged MLX predictor](#mlx-predictor-on-the-last-korean-group)
reproduced the entire last group and MLX stopped too.

There are three different questions. The released executable establishes
which outcomes got worse on these inputs. Replaying fixed scores shows
how the new engine can pick different codes. Tracing the codes shows
where the extra time or waveform change occurs. **We have yet to isolate
an implementation change that systematically increases the failure rate.**

The [December 20 comparison](#december-20-desktop-follow-up) separates
the new accuracy losses, a reference transcript issue shared by both
engines and a discrepancy in the independent sampler check.
Changing a random draw can expose a difficult reading in either direction.

A [controlled intervention](#mandarin-frame-11-intervention) isolated
one choice that affected both duration and transcription on that
Mandarin recording. Both alternative readings still warned.

The [six follow-up checks](#six-follow-up-checks) explain the Mandarin
replay discrepancy at frame 11. On 49 further paired requests,
both recognizers were exact under the benchmark metric on 38 released
and 32 candidate takes. The cross-language Clone ending scores fell
on both speaker models. Keep accuracy and identity checks separate.

## How a small difference can change a reading

**Working hypothesis, December 21.** Different draws or small changes
in scores can select a different primary or residual code. Each
80 ms group becomes part of the next Talker input. Subsequent decisions
can then diverge in pace, attention to the script and probability of
stopping. The [official loop and weight comparison](qwen3-tts-weights-and-limits.md)
support this mechanism. They do not establish a systematic Metal bias.

| Evidence | What it tells us |
| --- | --- |
| [Mandarin opening exchange](#exchanging-earlier-audio-groups) | The first 11 groups carried a slow start into both engines. Their later choices changed how long it lasted. |
| [Korean draw exchange](#korean-random-draw-crossover) and [handoff](#exchanging-earlier-audio-groups) | At the 215-group handoff the primary and first five residuals agreed on the failing prefix. Book 6 split. Only Metal continuing its own history stopped by query 322. No individual split has been shown to cause the omission. |
| [Final Korean group](#korean-final-group-feedback) | Keeping the primary fixed and substituting three other sets of residuals lowered raw EOS probability from 92.079% to below 0.007%. On the actual final group [MLX also stopped](#mlx-predictor-on-the-last-korean-group). The final state explains why the stop was likely, without explaining how the model got there. |
| [652 saved groups](qwen3-tts-weights-and-limits.md#how-much-the-residuals-contribute) | Parent and hybrid feedback lookups matched exactly under the same CPU sum. The residual sum was substantial on the intact control as well. Leave the tables and the relative weighting of the books alone. |

**Decision.** Only pursue a specific operation that changes the distribution
on a matched history and predicts worse speech on the affected request.
Earlier choices interacting with the evolving state remain plausible.
The evidence does not justify replacing Philox, forcing a continuation,
matching MLX's cutoff, increasing weight precision or changing text layout.
The [published limits](qwen3-tts-weights-and-limits.md#how-much-the-published-results-cover)
also give no basis to waive a paired loss.

## Rare primary choices

**December 21 · Priority 1 closed.** Keep the sampler unchanged. Two
unusually unlikely speech codes affected individual readings. The
pattern did not repeat at the other Korean endings. On matched audio
histories Metal did not consistently assign more probability than MLX
to these choices. No correction advances.

We fixed the comparison before counting, after seeing the two examples.
A rare choice here means a Talker speech code with filtered probability
at most 0.1%. For each emitted group, sum the probability of all such
codes and divide by the probability of speech. The sum across the
recorded positions gives the expected count given those opportunities.
This accounts for different lengths and excludes the terminal query.
The 15 residual choices per group are outside this question.

| Original Metal recordings | Groups | Rare choices | Expected count | In the 12-group windows |
| --- | ---: | ---: | ---: | ---: |
| Mandarin slow draw | 404 | 1 | 1.33 | 1/12 |
| Three other Mandarin draws | 320 | 0 | 0.71 | 0/36 |
| Five Korean first sections with ending alerts | 2,696 | 8 | 10.03 | 1/60 |
| Three Korean first sections without ending alerts | 2,850 | 17 | 10.43 | 0/36 |

The windows cover the first 0.96 seconds of Mandarin and the last
0.96 seconds of each Korean first section. Removing Mandarin frame 11
and Korean passage 4 frame 321 leaves **zero rare choices in the other
142 window positions**. The [other new Korean omission](#first-missing-words-against-shipped-321)
lost 24 whole words after a final primary ranked second at 24.19%.
Each Korean control had five or six rare choices earlier in the reading.

The sensitivity checks were mixed. With the two examples removed, the
five alerted Korean sections had one choice at or below 0.01% and three
ranked below the top 20. The three controls had zero and one respectively.
None occurred in those ending windows. The slow Mandarin reading had
one more choice outside the top 20, also outside the window. There
is no second slow Mandarin example here to confirm the association.

**Same history, different engines.** We compared the probability
assigned to the original Metal code and then applied the same random
value to both distributions. These are conditional calculations on
the [saved prefixes](#exchanging-earlier-audio-groups).

| Position | Metal probability and rank | MLX probability and rank | MLX with the Metal draw |
| --- | ---: | ---: | --- |
| Mandarin 11 | 0.000662%, 33 | 0.000720%, 31 | Chose rank 7 instead |
| Korean 321 | 0.01047%, 25 | 0.01089%, 25 | Chose the same code |

The mean probability of any rare code given speech was 0.3453% on
Metal and 0.3458% on MLX over 23 distinct Mandarin positions. Across
429 Korean positions it was 0.3834% and 0.3866%. These cover queries
0–11 or 0–215 on two histories per language, plus the [matched Korean
query at 321](#mlx-predictor-on-the-last-korean-group). We counted shared
prefixes once and excluded two Korean queries where a tie involving
EOS made the MLX speech probability uncertain. Restricting the comparison
to 18 Mandarin and 321 Korean rows with known cutoff membership kept
the same direction. Both alternative definitions (0.01% and rank
outside the top 20) gave slightly higher mean mass on Metal for both
languages. The direction depends on the definition.

Separately, the saved original Metal and MLX paths each covered 72
Mandarin groups, 322 on Korean passage 4 and 258 on passage 1. Their
rare counts were 1 versus 0, 1 versus 1 and 1 versus 0 respectively. These are partial
readings with different histories. The [eight selected Korean projects](#korean-first-sections-on-shipped-321)
include only Metal deliveries. Four shipped refusals still stand.
Positions within one reading are dependent. These data cannot establish
relative failure rates, perceptual parity or the safety of suppressing codes.

Private `primary-risk-dec21-01` at `c3a52832` binds 123 input files
(inventory SHA-256 prefix `e7e4e530a6bb6315`). The recorded Metal draws
reproduced all 6,270 primary choices and 12 stops. An independent sort
and probability calculation verified the counts. The first MLX check
stopped on an EOS tie. The second recorded all such ties for exclusion
and verified reconstruction against 36 saved processed score rows.
No new audio, QC gate, model run or product change.

## Inference engineering under R400-09

R400-09 investigated Korean omissions and slow Mandarin readings.
The [weight study](qwen3-tts-weights-and-limits.md) ruled out changed
feedback tables. A different score or code can explain a mismatch
without establishing that the engine systematically loses more words.

### Stage A decision

**December 21, 2026 · Stop before B.** One source review at `a08d1cdd`
found no query where the production code used the wrong group, text
row, slot or cache position. The original Korean omission and Mandarin
slowdown remain unresolved. No new experiment or correction ran.

**Which paths ran.** The Mandarin CLI outcome records a single request.
Each Korean project saved two sections. Its engine records show two
requests sharing one batch load, with the first section streaming.
The [bridge](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift)
passed both to [synthesizeBatch](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift#L934).
Neither a rotating cache nor stop suppression triggered serial fallback.
There was no third section to reuse a slot.

**Reconstruction from source.** Query zero predicts the first group
from the prompt. For query `t > 0`,
the input at zero-based cache position `promptRows + t - 1` combines
group `t - 1` with [trailing text row](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift#L176)
`t - 1` or padding. A text end marker does not stop speech. A sampled
codec end token ends the request without emitting another group.

| Retained case | Prompt rows / target tokens | Text at continuation | Last query → input group / cache position |
| --- | --- | --- | --- |
| Mandarin, single | 29 / 18 | Full text in prompt, pad from 1 | 404 → 403 / 432 |
| Korean 4, second seed, slot 0 | 10 / 278 | Text end at 278, pad from 279 | 322 → 321 / 331 |
| Korean 1, second seed, slot 0 | 10 / 256 | Text end at 256, pad from 257 | 854 → 853 / 863 |

**Single take.** [generateFrame](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L1814)
reads the committed buffer and writes the other. Prefill writes buffer 1.
Query 11 therefore reads group 10 from buffer 1 and adds pad at position
39. The first 256 cache positions already cover the slow opening.

**Two sections.** [decodeBatchStep](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerBatchSession.swift#L982)
stages audio and text from the same slot in row `slot - firstActiveSlot`
and copies the result back to that slot. In passage 4, both slots were
active at query 322 and the initial 512 cache positions still sufficed.
The peer produced 734 groups. In the intact control the cache grew while
both slots were active. When the peer stopped at query 820, the active
width fell to one. Slot 0 remained row 0 through query 854.

**Order of operations.** The [single](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L1327)
and [batch](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L3629)
kernels sum the primary embedding and 15 residuals in order in FP32.
Both paths [wait for GPU completion](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Runtime.swift#L1004)
and validate the result before committing the next buffer and advancing
the position. A device barrier separates the text and audio addition
from the first Talker layer. This follows [Qwen's recurrence](qwen3-tts-weights-and-limits.md#walk-one-generation-step).

**Check against saved audio.** The three original Metal recordings
matched the marked PCM of their saved [single-request replays](../../Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift#L585)
byte for byte. The traces contain 1,580 complete groups of 16 codes.
The Korean failure thus reproduced without a peer. This weakens a
batch-only explanation. The comparison covers each first section
separately and the single Mandarin take. It cannot establish equality
with MLX or reveal every live GPU input.

The original evidence is `engine-cause-dec18-02` (`28ee034a`),
`dec18-ko-validate-02` (`6ed868c8`) and `dec16-ko-fresh-01`
(`cb96bb0f`). The only product source difference since the control was
in downstream join analysis. The Korean mappings are in
`desktop-follow-dec20-01`. The `mlx-reference-dec21-01` receipt binds
the native traces in `dec18-zh-progress-02`, `dec20-ko-step-19-1-01`
and `dec20-ko-step-3-1-01`.

### Residual bindings and Q4 rounding

**December 21, 2026 · Independent check of two external findings at
`2b0f98c8`.** Stage A checked ordering between dispatches. It missed
overlap within a dispatch. [Apple's Metal Shading Language specification](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=134)
forbids passing overlapping device buffers as separate kernel arguments.
At that revision the Talker passed the same activation as output and
residual at slots 5 and 6 for Q4/Q8 and 3 and 4 for dense. With flag 8
the [shader](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L348)
read and wrote the same element through both arguments. A barrier
between dispatches cannot change that contract.

The first exposed operation was the first layer's attention output
projection during prefill, before query 0 chose a code. The batch
path shared the pattern. Two projections per layer across 28 Talker
layers and 15 passes of five predictor layers give 206 logical
projections per full single-stream step. This count measures exposure.
The earlier Metal checkpoint `ff3f2aec` already had the overlap.

**Original test limitation.** The prompt-tail test bound
`[y, y, y]` for bias, output and residual in both variants. Both
could agree even with an invalid binding. The [revised test](../../Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/TalkerMetal4Tests.swift#L1306)
compares the production path against a projection without residual
addition and adds the immutable, nonzero skip values on CPU. Keep
[Mimi encoder](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiEncoder.swift#L837)
and [decoder](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDecoder.swift#L2544)
overlaps separate. Decoding cannot recover absent code groups.

**Single-row Q4 projection.** In [3.2.1's pinned MLX kernel](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/backend/metal/kernels/quantized.h#L62-L69)
the affine bias term uses a sum of four BF16 activations. The
[Metal Q4 kernel](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L325)
uses FP32. We unpacked the same two Q4 heads and held the four
[Korean frame 1 vectors](#korean-code-predictor-arithmetic) fixed
(books 6 and 3, two Talker inputs each). The CPU calculation varied
only that sum, using double precision for the remaining accumulation
and converting the final scores through FP32 to BF16.

| Rounding within each four-value sum | Exact matches to 8,192 saved MLX scores |
| --- | ---: |
| None | 6,083 |
| Once after all four | 5,874 |
| Pairwise, then combine | 5,940 |
| After each addition, left to right | 8,192 |

The maximum absolute error fell from 0.125 to zero. All four highest
scoring codes stayed the same. Under the saved draws the last method
changed one choice versus final rounding alone using the 3.2.1 filter
(1685 to 1699 on the rounded Metal input at book 6). Neither original
MLX input changed choice. The Metal filter changed none. This explains
the score mismatch for these rows only. It does not reproduce the
whole predictor, the last Korean group or Mandarin pacing.

Private `q4-bias-dec21-01` (inventory SHA-256 prefix `e3a719e43af18841`)
uses verified `ko-predictor-dec21-01` captures and the installed hybrid
weights. The first attempt stopped at the host lock. The second completed
the CPU calculation and a separate check verified the counts against
the prior control. No native dispatch test or new speech ran.

### What changed the Mandarin predictor choice

**December 21 · Keep production arithmetic unchanged.** The
[opening comparison](#paired-prefix-results) found that replacing the
last projection changed the sampled Mandarin code. Rounding its output
alone did not explain the switch. We can now reproduce it by combining
two operations from the single-row MLX Q4 path. The [two-row first
pass](#why-reading-7-chose-193-or-229) uses different arithmetic on this Mac.

We used the exact normalized input to the tagged MLX predictor head
on each recorded prefix. We held the hybrid Q4 weights, temperature,
Metal draw and inclusive top-50 rule fixed. The CPU calculation used
double precision for the dot products and accumulation, then converted
the output to FP32. We varied only two steps. In the first, round
after each left-to-right addition of four activations in the affine
bias term to BF16. In the second, round each final score to BF16.
The Metal column uses the original engine's own input. Only the last
four columns share an identical input.

| Passage and prefix source | Frame / book | Recorded Metal | Neither | Inside only | Final only | Both, matching MLX scores |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Mandarin, Metal | 1 / 2 | 315 | 315 | 315 | 315 | 346 |
| Mandarin, released | 1 / 3 | 1319 | 1319 | 1319 | 1319 | 1236 |
| Korean passage 4, Metal | 1 / 6 | 1699 | 1685 | 1685 | 1685 | 1685 |
| Korean passage 4, released | 1 / 5 | 1536 | 1475 | 1475 | 1475 | 1505 |
| Korean passage 1, intact control | 0 / 11 | 248 | 903 | 903 | 903 | 1247 |

Both steps together reproduced **10,240 of 10,240 saved MLX scores**
across five distinct inputs. Final rounding alone reproduced 6,710.
The two intact-control histories had identical input, head and draw
at that position and count once. The highest scoring code never
changed. Holding the eligible IDs fixed to the final-only set still
gave all four switches. Swapping only the sets changed none. The
probabilities within the set moved the draw across a boundary.

**Scope.** These are conditional choices. The Mandarin split occurs
after a [draw-driven difference](#paired-prefix-results) in the previous
group. On the failing Korean prefix the switch to 1685 already occurred
before varying head arithmetic, consistent with the [Talker input
result](#korean-code-predictor-arithmetic). The intact ending is also
sensitive. This explains one way the engines diverge without showing
that either choice causes slower reading or missing words. No precision
change or speech trial follows.

Private `q4-opening-dec21-01` at `17535c6e` (inventory SHA-256 prefix
`20df53fac124282d`) binds the original paired-prefix inputs and the
six calculations. A second check sorted the native scores and verified
both engines' original sampling intervals at the fixed draw. No GPU
dispatch, new synthesis or QC decision.

### External review decisions

**December 21, 2026 · Source and retained results at `c1dfb710`.**
The [feedback mechanism](#how-a-small-difference-can-change-a-reading)
is credible. The evidence cannot yet attribute a higher failure rate
to a particular arithmetic choice. Keep these distinctions in the plan.

- **Reference and severity.** The [nine exact replays](#recovered-reference-on-december-21)
  cover three requests under three capture conditions. On the [22 regular
  requests](#what-the-executable-comparison-found) both engines passed the
  language thresholds. Both recognizers were exact on 17 released and
  16 Metal takes. Both strict gates returned 4, unassessed. The separate
  [49 pairs](#6-fresh-ten-language-comparison) lost seven exact matches
  and gained one. Keep the refusals and exclusions from each comparison.
- **Conditioning is already explicit.** Both versions [mark CLI sections](../../Sources/VocelloCLI/CLIBatchExecution.swift#L48).
  [Single](../../Sources/QwenVoiceCore/MLXTTSEngine.swift#L1873) and
  [batch](../../Sources/QwenVoiceCore/MLXTTSEngine.swift#L3751) resolve the
  [policy per request](../../Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift#L58).
  The [bridge](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift#L1006)
  passes the mode explicitly. Built-in and Design use trailing text for
  sections and full text for ordinary takes. [Speaker-only Clone](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift#L418)
  has its own trailing path. The [trace guard](../../Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift#L585)
  checked the resolved mode before the three exact PCM replays. No
  blanket logging or conditioning switch.
- **Sampling matches the intended policy.** Both paths use the request's
  Talker settings. EOS stays filtered. The [shared shader](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L2382)
  suppresses invalid tokens, applies 1.05 to previously emitted primary
  IDs, then scales and filters. The [single](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L1996)
  and [batch](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerBatchSession.swift#L1546)
  masks record book 0. The predictor uses 1.0. Keep the known draw
  and cutoff differences. [Fixing the history](#same-korean-stop-on-both-engines)
  made both engines stop on Metal's groups. [Exchanging only draws](#korean-random-draw-crossover)
  allowed different histories. Continuing at 322 does not prove completion.
- **Batching cannot be necessary for this failure.** The original two-slot
  Korean output matched the [single-request replay](#stage-a-decision).
  The existing [width 1–4 tests](../../Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/TalkerBatchAndHibernationTests.swift#L103)
  cover the binding repair. No four-request speech rerun.
- **Separate two meanings of residual.** The shader defect concerns
  transformer skip connections. The 15 residual audio codes feed the
  next Talker step. In `paired-prefix-dec21-01` the [opening comparison](#paired-prefix-results)
  used a separate GPU embedding sum and host text addition. This checks
  the arithmetic outside the live handoff. The [weight study](qwen3-tts-weights-and-limits.md)
  checked lookup values on 652 groups. Neither captured both live GPU
  buffers. A frame 0 book 14 split precedes feedback from that group.
  Its earliest effect through that feedback is at query 1.
- **Mimi has a separate decision.** The [Mandarin duration](#why-the-mandarin-take-ran-long)
  follows directly from 82 versus 404 groups. Decoder precision cannot
  fix that count or the Korean stop. For a reproducible waveform or
  timbre problem, use [fixed codes](testing-runbook.md#independent-qwen3-calculation),
  identical priming, chunk boundaries and processing. Compare raw floats
  before limiting. Metal FP16 versus Metal FP32 tests the cache and
  its kernels together. A difference from MLX alone cannot identify the
  cache as the cause. Compare postprocessing separately. No three-way voice
  equivalence claim follows from the existing replays.

All six [request policy tests](../../Tests/VocelloCoreTests/RequestLocalSamplingPolicyTests.swift)
passed without skips in `mac-core-20261221-194750-0SpX47YM`. The first
attempt `mac-core-20261221-194737-TH7mwXsF` could not create the host
lock and stopped before building. The policy tests do not exercise
GPU dispatch. No new synthesis or change to a QC decision.

### Native projection result

**December 21, 2026 · Stage B closed.** The single permitted comparison
found zero differing bits across 1,474,313 output values with residuals
enabled and the same number with them disabled. Maximum absolute
difference was zero. The independent CPU residual addition also matched
every output. Input, matrix, disjoint residual and bias checks passed.

| Synthetic projection | Inputs × outputs | Configurations | Values per flag setting |
| --- | --- | ---: | ---: |
| Q8 | 2048 × 2048 and 1024 × 1029 | 28 | 670,786 |
| Q4 | 6144 × 2048 and 1024 × 1029 | 28 | 670,786 |
| BF16 dense | 1024 × 1029 | 10 | 132,741 |

For each shape the temporary test dispatched the single-row shader,
batch variants 1–4 and tiled rows 5, 10, 29, 33 and 41. Quantized
variants included 16 additional final-tile cases. The control used
distinct buffers, a nonzero signed residual and a separate bias slot.
It checked results against the disjoint projection without residual
plus the same residual on CPU. Only the observation repeated the
original overlapping bindings.

At `7e2df88d`, `mac-metal-20261221-202626-1rT2NxIp` passed one
focused test with zero skips in 22 seconds including the build.
Private `residual-bindings-dec21-01` (inventory SHA-256 prefix
`151053dfb791f9d0`) retains the reviewed probe, instrumented file
digest, route counts and run digests. The original test file was
restored byte for byte. The probe called the shaders directly on
Xcode 27.3. It did not exercise the Swift binding helpers, installed
models, speech generation or other hardware. It cannot establish that
overlap is legal or harmless everywhere.

### Projection repair

**December 21, 2026 · `4af46d84`.** In the [single](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L2494)
and [batch](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerBatchSession.swift#L708)
Talker and Code Predictor, attention reads the skip from A and
writes B after the QKV projections finish using B. The down projection
reads the skip from B and returns the result to A for the next layer.
This reuses existing storage and barriers without a copy, allocation
or extra dispatch per projection. The [shared binding helper](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L3212)
uses separate resident buffers for disabled bias and residual inputs.
The [fallback SwiGLU shader](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L1691)
reads and writes each gate element through one argument. Precision,
operation order and sampling policy stay fixed.

| Mac check on Xcode 27.3 and Swift 6.4.4 | Result |
| --- | --- |
| `mac-metal-20261221-205142-607PVoZB` | All 91 synthetic tests passed on GPU. The [slot test](../../Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/TalkerMetal4Tests.swift#L1238) checks the addresses even when the optional arguments are inactive. The adjacent tests check SwiGLU against CPU arithmetic and Q4/Q8 prompt tails against independent residual addition. |
| `mac-metal-20261221-205430-XmL9u8km` | [Installed CustomVoice replay](../../Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/Qwen3SynthesizerMetal4Tests.swift#L466) matched the pre-existing Metal digest from `40e12d04` for 76 × 16 codes (`87e56b74b43455de…`). |
| `mac-metal-20261221-205517-fDJqDQ5g` | [Four slots against individual execution](../../Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/TalkerBatchAndHibernationTests.swift#L1420) agreed on codes, stop decisions, entropy and stop probability bits across 28 frames. First frame also matched after hibernation. |

The installed tests use synthetic inputs. They establish specific Metal
controls only. They cannot establish equivalence to MLX or recovery on
the two failing passages.

### Bounded multi-seed comparison

**December 21 · Priority 1 complete.** See the [results](#multi-seed-results-before-sequential-dispatch). One authorized exception to the stop
on generation. Test whether severe outcomes recur more often on Metal
across new seeds for the [three discovery passages](#1-recover-the-released-execution-path).
This comparison is exploratory. It cannot establish equivalence,
qualify a release or identify a faulty operation.

- Compare the verified signed 3.2.1 CLI with the clean optimized Metal
  CLI at the plan commit. Use identical installed hybrid weights,
  Built-in speakers, prompts, language settings, variation and streaming.
  Keep the complete Korean projects and their two sections. Score the
  first section separately. Count the project outcome even if a section
  is unavailable. Keep the usual Fast QC policy.
- For indices 0 through 7 in order, run Mandarin (`zh`), Korean
  passage 4 (`ko19`), then Korean passage 1 (`ko3`). For each,
  take the first four bytes of SHA-256 of UTF-8
  `vocello-R400-09-multi-v1/{key}/{index}` as an unsigned big-endian
  request seed. Match the seed between engines. Run MLX first for even
  indices, Metal first for odd. Check both Korean section seeds.
  Equal seeds do not synchronize the random draws.
- At most 24 pairs and 48 CLI requests. No replacement or retry.
  Budget about 25–40 minutes for generation and scoring. Stop starting
  pairs after 35 minutes of generation. Stop on execution or binding
  error, retain partial outcomes and withhold a decision on missing
  evidence. No playback, external scoring, parameter change or new QC
  detector.
- Primary adverse outcome per request is any refusal, a delivered
  Mandarin reading at least twice the original 6.56 seconds, or a
  delivered Korean first section with at least ten consecutive whole
  words forced deleted by both existing ASR alignments. Count each
  request once. These exploratory thresholds distinguish the large
  failures from isolated edits. Report each component and refusal
  location separately. A refusal has no inferred transcript.
- Use both recognizers' edit counts, shared missing units, timing,
  quiet spans, Fast QC warnings and speaker similarity to the same
  passage's original shipped recording as secondary evidence. Keep
  unavailable measures explicit. Voice similarity cannot establish
  naturalness or perceptual parity.
- Report each passage separately. For the one pooled primary question,
  use an exact one-sided paired sign test on discordant outcomes
  (Metal worse, 0.05). Report the numerator, denominator and the
  direction for each passage. Interpret only for this balanced set
  under the exchangeable-outcome assumption. A positive signal warrants
  inspecting the dominant failure type. Otherwise stop as inconclusive
  or mixed. Neither outcome authorizes arithmetic changes, more draws
  or release. Keep RF-57 separate.

### Multi-seed results before sequential dispatch

**December 21 · Mixed evidence, no repeat.** The Mac finished all
48 requests in 943 seconds at `66563127`. The primary outcome counted
a refusal, a major slowdown or a severe omission once per request.
The shipped CLI had 12 adverse outcomes and Metal had eight. Seven
pairs had neither, three had both, nine had only MLX and five only
Metal. The predeclared one-sided comparison for excess Metal risk gave
5 of 14 discordant pairs (p = 0.9102). This small selected set cannot
establish parity or superiority. Fewer refusals can coexist with worse
wording.

| Passage, eight seeds each | MLX refusals | Metal refusals | Additional adverse readings, MLX / Metal | Both delivered |
| --- | ---: | ---: | ---: | ---: |
| Mandarin | 0 | 0 | 0 / 2 | 8 |
| Korean passage 4 | 6 | 2 | 0 / 0 | 1 |
| Korean passage 1 | 5 | 4 | 1 / 0 | 1 |

**Mandarin.** Median duration was 8.44 s for MLX and 8.72 s for Metal.
On indices 5 and 7, Metal took 25.84 and 13.68 s versus 12.80 and
6.88 s for MLX. Quiet time below −55 dBFS in 10 ms windows accounted
for 9.99 and 5.26 s on Metal versus 3.68 and 1.32 s on MLX. Quiet time
explains only part of the delay. Both recognizers were exact together
on 7/8 MLX and 4/8 Metal readings. Over 216 target characters the
Qwen/Whisper edit totals were 0/1 and 2/26 respectively. The longest
Metal reading had 0/12 edits, a substantial recognizer disagreement.
Median whole-take ReDimNet2+ cosine to the original released reading
was 0.778 versus 0.763, falling to 0.483 for that Metal outlier.
These scores cannot certify identity, delivery or naturalness.
Mandarin already ran as a single request.

**Korean.** The first sections matched on streaming. Shipping defaults
differed on later sections. MLX streamed them sequentially while the
earlier Metal host requested non-streaming output for the second slot.
Preserve the registered project outcomes but avoid attributing the
difference to engine arithmetic. MLX reported five refusals on the first
section and six on the second. Metal reported three on each.
A Metal project can have two failures. Every failed section had at
least two seconds of continuous silence by Fast QC. Only two Korean
pairs delivered on both sides. Among delivered first sections, one
37.60 s MLX reading of passage 1 reached ten consecutive whole words
forced deleted by both alignments. No delivered Metal reading met
that threshold. Neither engine was exact on both recognizers for any
delivered Korean first section. No transcript was imputed to refusals.

Private `engine-seeds-dec21-01` retains 536 files (inventory SHA-256
prefix `63ea9ba3559581f3`). The score writer's equality check failed
because JSON reloaded section status tuples as lists. Converting only
those pairs to lists reproduced the stored metrics from cache. An
independent count verified 24 seeds, 48 outcomes, 31 paired recognizer
results and the exact probability. No request or evaluator was rerun.

### Sequential streaming against 3.2.1

**December 21 · Scheduling question closed for these requests.**
At `2c4b93ed` the optimized Mac CLI generated the three original
Built-in discovery requests once each, in 56 seconds total. No retries.
The controls were the verified 3.2.1 CLI recordings and retained Metal
recordings from before sequential dispatch. The earlier Metal controls
span multiple revisions, so this checks reproduction on these cases
only. All five candidate recordings and both Korean joins were
sample-identical to earlier Metal. A second check compared every
24 kHz PCM16 sample directly. Neither the omission nor the slowdown
improved. No new seed or multi-seed rerun.

**Streaming changed where expected.** The later Korean sections had
no chunk timeline on earlier Metal. The new logs showed 93 and 103
chunks respectively, with streaming enabled. All four sections matched
the released speaker, language, normalized target, seed, sampling policy
and streaming flag. Mandarin also streamed. Switching the output
schedule leaves long-form text conditioning separate. The
[host bridge](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift#L1007)
sets these independently.

One deliberate difference remains. For Built-in Voice at the Mac
interval of 0.32 s, 3.2.1 emits four codec frames per chunk.
[Current Metal](../../Sources/QwenVoiceCore/RuntimeRefactorContracts.swift#L154)
starts with four and then uses eight to reduce decoder calls
(`7159273d`). The [synthesizer](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift#L814)
checks the stop decision and appends the selected codes before
collecting a decoder chunk. These results give no reason to change that
schedule to recover words.

**What 3.2.1 still does differently.** Compare normalized edit counts
within a row. Qwen3-ASR comes first and Whisper large-v3 second.
Cosine compares each Metal recording to the corresponding released
recording with ReDimNet2+. The values describe these recordings only.

| Built-in case | 3.2.1 seconds | Metal seconds | 3.2.1 edits | Metal edits | Cosine |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mandarin | 6.56 | 32.32 | 0 / 0 | 2 / 9 | 0.596 |
| Korean passage 4, section 1 | 71.76 | 25.76 | 15 / 17 | 183 / 180 | 0.900 |
| Korean passage 4, section 2 | 52.72 | 58.72 | 12 / 10 | 11 / 8 | 0.963 |
| Korean passage 1, section 1 | 68.40 | 68.32 | 5 / 6 | 18 / 14 | 0.907 |
| Korean passage 1, section 2 | 79.60 | 65.60 | 7 / 10 | 9 / 4 | 0.926 |

- The first section of passage 4 still stopped after 322 groups.
  Both alignments forced deletion of 60 complete words on Metal
  despite a Fast QC pass. No other Korean section met that criterion
  for even one complete word on either engine. Passage 1 still has
  more first-section errors on Metal despite similar duration.
- Fast QC still warned on both later Metal sections (cadence in
  passage 4 and a 1,968 ms gap in passage 1). The Mandarin warning
  remains open. Quiet time in 10 ms windows below −55 dBFS was 14.81 s
  on Metal and 1.17 s on 3.2.1, explaining only part of the slowdown.
- All six Korean assemblies reconciled against the saved sections.
  Passage 1's earlier Metal assembly reported a boundary jump of zero
  under algorithm 3. Algorithm 4 checks both pause edges and measured
  256 on the same samples, below the 4,096 advisory limit.
  Section scores cannot qualify the join or a whole project.

The private run `sequential-stream-dec21-01` retained 51 files
(inventory SHA-256 prefix `f41a2b5fd36f255d`). Cache replay reproduced
all 15 sets of measurements. The first independent byte check expected
a timeline on a non-streaming terminal. The corrected reader accepts
an absent timeline only for non-streaming output. No audio was redrawn.
This diagnostic cannot establish naturalness, RF-57 qualification,
general equivalence, device speed or memory savings. Keep the
sequential path and stop investigating scheduling for these failures.

### Activation precision in the released MLX engine

**December 22, 2026 · R400-09.** At `9e21f33c` we tested the precision
hypothesis in an isolated export of `v3.2.1` (`1d0cd995`). Both optimized
builds used Xcode 27.3 and the original dependency revisions. The stock
build reproduced the signed CLI's PCM and Fast QC on all 24 Built-in
requests before the experimental build generated speech. Keep the
export, private patch and results in `precision-dec22-01`. The product
contains no MLX code from this experiment.

**Fixed histories.** Use the first two groups of the Mandarin slowdown,
the Korean passage 4 omission and the intact Korean passage 1 control.
At each step supply either the saved Metal or the saved MLX history.
Use the same forced codes, masks and inclusive top-50 filter on both
score vectors. Compare probability distributions by total variation
(half the sum of absolute probability differences). Each row below
covers 12 Talker and 180 predictor comparisons. Shared prefixes repeat
some inputs. These are arithmetic checks, not independent speech trials.

| MLX activation and feedback precision | Mean Talker distance | Mean predictor distance | Predictor choices differing from Metal with Metal draws | With MLX draws |
| --- | ---: | ---: | ---: | ---: |
| Stock BF16 | 0.004343 | 0.023144 | 19 | 26 |
| FP32 activations, BF16 feedback | 0.000472 | 0.000962 | 1 | 2 |
| FP32 activations and feedback | 0.000359 | 0.000942 | 1 | 2 |

The original 192 score rows matched exactly. All three variants agreed
with Metal on every primary choice under each shared draw sequence.
The remaining predictor difference under Metal draws occurred on the
intact Korean control. Widening the Talker and predictor accounted for
most of the improvement in agreement. Widening the 16-code embedding
sum and text addition as well changed neither mismatch count.

The probe checked Talker cache and output types, predictor pass buffers,
compiled frame choices and the accumulated embedding. The widened sum
matched the recorded Metal sum. These checks leave prompt preparation,
hybrid weights and decoder as shipped. They do not establish that every
intermediate operation uses FP32.

**Free generation.** Use only the 24 Built-in requests from
`engine-cause-dec18-02`, one previously selected text per language and
four original seeds per text. Change activations and feedback together
in MLX, preserving its own sampler and random stream. Compare both
recognizers against the expected text using the same v4 metric as the
[original comparison](#what-the-executable-comparison-found).
The historical Metal column is context from `28ee034a`. No new Metal
recordings were made, and a shared seed across engines gives different
random draws.

| Both recognizers exact | Stock MLX | Widened MLX | Earlier Metal |
| --- | ---: | ---: | ---: |
| German | 3/4 | 3/4 | 2/4 |
| Mandarin | 4/4 | 2/4 | 3/4 |
| Spanish | 4/4 | 4/4 | 3/4 |
| Japanese | 0/4 | 0/4 | 0/4 |
| Korean | 4/4 | 4/4 | 3/4 |
| Italian | 4/4 | 4/4 | 2/4 |
| **Total** | **19/24** | **17/24** | **13/24** |

Widening lost three exact pairs and gained one. Qwen3-ASR went from
zero to two word edits, both German. Whisper's two German word edits
disappeared and its character edits rose from seven to nine. Its two
new Mandarin mismatches each involved one character. Japanese accounted
for the same seven Whisper edits in each build. Every newly lost pair
still had an exact result from one recognizer.

Two losses occurred on requests that also lost exactness on Metal.
The original Mandarin slowdown took 6.56 s on stock MLX, 7.60 s when
widened and 32.32 s on Metal. Whisper's new mismatch occurred at
character 10. Both recognizers had flagged characters 19–20 on Metal.
For German the affected span was again words 4–5, but the normalized
Qwen3-ASR reading differed from Metal and Whisper was exact. The Korean
requests here are short. They cannot test the passage 4 omission.

Both MLX builds delivered all 24 recordings, each ending at EOS with
zero clipped samples. Cadence warnings fell from four to one. None of
the widened recordings reproduced the stock PCM. Duration ratios
ranged from 0.657 to 1.500 (median 0.987). Whole-recording ReDimNet2+
cosine against the signed recording ranged down to 0.689 (median 0.862).
The lowest similarity was a German recording with two exact transcripts
whose duration fell from 13.76 to 9.04 s. This comparison cannot
certify voice identity or naturalness. No listening was performed.

**Stop here.** The predeclared criterion for further study required
at least three net lost pairs across two or more texts, increased
edit totals on both recognizers and two or more previous losses.
Net loss was two and only one recognizer's total rose. The selected
texts and repeated seeds cannot estimate general failure rates.
The substantial improvement in numerical agreement does not establish
that wider precision alone explains Metal's speech failures. Do not
switch Metal to BF16 or start a larger sweep on this result.

Generation and scoring took 5 min 23 s, excluding setup, builds and
fixed-history checks. Cache replay reproduced the scores. A separate
count verified the 24 signed PCM matches and all paired outcomes.
The private inventory covers 297 files (SHA-256 prefix
`902e73381e49ec36`). No product changes or QC expansion.

### Does the Talker favor repeated codes?

**December 22 · Keep the 1.05 penalty unchanged.** At `b753e418` we
checked whether applying the penalty to different scores made Metal
more likely to reuse earlier speech codes on the two failing paths.
The [Metal sampler](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L2382)
and [3.2.1 sampler](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSSampling.swift#L229)
both apply the penalty once per distinct earlier primary ID. The 15
residual IDs affect the next scores through feedback but never enter
the penalty mask. A reused ID need not represent a repeated word.

For each [shared prefix](#exchanging-earlier-audio-groups), sum the
probability of all earlier primary IDs conditional on emitting speech.
Average over queries 1 through the handoff, inclusive. Both score
rows use the same mask, temperature and inclusive top-50 rule.
The last column removes only the penalty on those fixed score rows.
It cannot predict how a free reading would evolve.

| History | Queries | Metal reuse | MLX reuse | Metal minus MLX without penalty, percentage points |
| --- | ---: | ---: | ---: | ---: |
| Mandarin slow opening | 11 | 9.851% | 10.079% | −0.406 |
| Mandarin released opening | 11 | 5.219% | 5.203% | +0.127 |
| Korean failing opening | 215 | 21.439% | 21.402% | +0.032 |
| Korean alternate opening | 215 | 28.253% | 28.187% | +0.077 |

Using each engine's own filter and excluding unresolved MLX cutoff
ties left 8, 9, 158 and 162 queries respectively. On the failing
histories the differences were −0.110 and +0.007 percentage points.
Neither comparison shows a consistent excess specific to failure.

**Mandarin slowed before the first reuse.** In the first 72 groups
Metal immediately repeated the previous ID 15 times, versus twice on
released MLX and 0, 2 and 5 times in the other Metal readings.
Only 25 of the slow take's 137 quiet 10 ms windows in this interval
fell in those 15 groups (same −55 dBFS measure). The first reused
primary was at frame 13 and the first immediate repeat at 24.

The existing five-head attention estimate first stayed at or beyond
zero-based text position 2 for three frames starting at frame 10,
versus 5, 5 and 6 on the other Metal draws and 5 on released MLX.
For position 3 those starts were 24 versus 10, 10, 11 and 9.
One and nine heads also placed both crossings later on the slow take.
These positions estimate text attention, not pronounced syllables.

Two faster Metal takes had the identical 16 codes at frame 0 and
identical query 1 logits. Their draws selected primary 1376 while
the slow take selected 387. On the slow history both engines selected
387 with the Metal draw. The first decision sensitive to removing the
penalty was at query 5, after the attention for that query was computed.
Both engines changed the same way there. At [query 11](#mandarin-frame-11-intervention)
both score rows gave the same choice without the penalty and different
choices with it, neither a reused ID. That split followed the initial lag.

**Korean diverged with an identical penalty mask.** After the first
215 Metal groups, both continuations immediately repeated a primary
18 times in the next 107 groups. Metal reused any earlier ID 43 times,
MLX 50. Nine residuals differed at group 215, beginning at book 6.
At query 216 both had the same earlier primary IDs and the same draw.
Metal picked 1735 and MLX picked 401. Both IDs were already in the
mask. The two choices persisted without the penalty. The probabilities
for 1735 and 401 were 62.03% and 33.54% on Metal versus 50.59% and
44.32% on MLX. The preceding residuals already differed, so these
numbers cannot isolate a kernel error.

On the actual failing history the same Metal draw still chose the
original primary at 321 without the penalty. At 322 the penalty moved
Metal's stop probability from 94.475% to 94.530%. On MLX scores under
the same filter it moved from 95.299% to 95.351%. Both still stopped.
This rules out the penalty as the deciding operation on those rows.
It does not rule out indirect effects of earlier decisions.

Private `reuse-dec22-01` holds 15 files (inventory SHA-256 prefix
`b4cb550c0fdd91a5`). The first timing reader looked in the session
directory for Korean sections. The corrected reader used the existing
source map. Independent calculations checked reuse probabilities,
same-draw switches, attention crossings and marked PCM windows.
No new inference, listening, QC rules or product changes. Close this
lead. Require independent evidence of an incorrect operation before
testing a change to generated samples.

### Feedback before the Mandarin lag and Korean split

**December 22 · Both leads checked at `1ce07b21`.** We used the
installed hybrid weights and the existing independent Talker calculation
on saved histories. No new audio or QC code. All frame, book and text
indices start at zero. Group *n* first affects Talker query *n + 1*.

**Mandarin frames 1–4.** Two faster Metal readings had exactly the
same group 0 and query 1 scores as the slow one. We exchanged groups
1–4 in both directions, keeping each recipient's remaining groups
fixed. At query 5 the model has seen through group 4. Queries 6 and 7
also depend on the recipient's original groups 5 and 6. These are
controlled substitutions, not continuations generated by the model.

Each entry gives the existing five-head estimate of text position
at queries 5, 6 and 7. The primary is book 0. Residuals are books
1–15 together. Each column swaps the indicated part at all four frames.

| Recipient and donor | Unchanged | Primary only | Residuals only | Complete groups |
| --- | --- | --- | --- | --- |
| Slow ← faster draw 2 | 1 1 1 | 1 1 1 | 2 2 2 | 2 2 2 |
| Faster draw 2 ← slow | 2 2 2 | 2 2 2 | 1 1 2 | 1 1 2 |
| Slow ← faster draw 3 | 1 1 1 | 1 1 1 | 1 2 2 | 1 2 2 |
| Faster draw 3 ← slow | 1 2 2 | 1 2 2 | 1 1 2 | 1 1 1 |

Across all 16 ways to combine four whole groups for each pair and
direction, no single frame transferred the timing pattern consistently.
The primary swaps could change the next token without moving this
attention estimate. The effect depended on the heads used. One head
alone stayed at 1 throughout. With nine, primary swaps also moved
the estimate on one pair. The attention measure cannot certify pace
or pronunciation. Some mixes were unreachable. For example, draw 3's
primary at frame 4 ranked 196th on the original slow prefix.

The four untouched controls reproduced the saved positions for one,
five and nine heads and the recorded query 5 choices. An independent
check verified the 108 cases (102 distinct inputs). Three separate
serial calculations agreed with the grouped calculation within
0.000024 on logits. The two initial attempts stopped on a missing
local import and a text pad projected separately. Projecting it with
the other two special rows as in the reference restored exact inputs.
The largest pad discrepancy was 0.000000179 in the local calculation.

**Korean group 215.** Start with the same 215 Metal groups, request,
text row, primary history and draw. At group 215 the two recorded
continuations had the same primary and differed at residual books
6–12, 14 and 15. In the same Talker calculation, exchanging that
group alone reproduced the query 216 choice from each engine.
The [original split](#does-the-talker-favor-repeated-codes) therefore
requires no change in Talker implementation at 216 to explain it.

| Input to query 216, FP16-rounded KV replay | Probability of 1735 | Probability of 401 | Choice |
| --- | ---: | ---: | ---: |
| Original Metal group | 62.03% | 33.54% | 1735 |
| MLX group from the same Metal prefix and draws | 49.89% | 44.21% | 401 |
| Replace book 6 alone, freeze the other Metal codes | 55.98% | 39.21% | 401 |
| Replace book 6 and recompute books 7–15 on the original draws | 65.14% | 31.10% | 1735 |

The rounded-cache predictor reproduced the original group exactly.
With book 6 changed from 693 to 669, the recomputed path agreed
with MLX through book 9 and diverged at book 10. On the recorded MLX
prefix at each book, the independent predictor differed from MLX at
6, 10, 12, 14 and 15. Applying Metal's inclusive cutoff to the MLX
scores accounts for the choice differences at 6, 14 and 15 on those
rows. At 10 and 12 the MLX cutoff already retained exactly 50.
Those two differences involve scores. This does not identify an
incorrect operation.

We checked all 512 combinations of the nine differing codes. Only
books 12 and 14 individually transferred the query 216 choice in
both directions. The MLX codes ranked 433rd and 266th respectively
on the original native Metal predictor rows. Neither was selectable
there. The two cache calculations agreed on 511 of 512 next choices.
The FP32-cache predictor missed seven original residuals starting at
book 9, so we withheld its recomputed branch. The fixed substitutions
remain separate from that failed control.

**Decision.** Close both leads. The residuals influence the early
Mandarin attention estimate and are sufficient to transfer the Korean
query 216 decision. Neither result establishes why a natural reading
will slow down or stop at 322. Do not force codes, change feedback
weights or retune sampling on these findings. Keep the 23 private
files in `feedback-dec22-01` (inventory SHA-256 prefix
`268910c136623dc9`). The initial model calculations took about 17 s
for Mandarin and 20 s for Korean, excluding setup and verification.

### Korean predictor at group 215

**December 22, 2026.** We replayed only the Code Predictor at
`919fd388` and the tagged 3.2.1 source (`1d0cd995`) in isolated
Release builds on the Mac with Xcode 27.3. Each engine reproduced
all 15 original rows of 2,048 scores exactly on its own path.
Both paths had the same Korean groups 0–214, primary code at 215
and Metal draws. We forced the earlier residuals from each saved
path in turn. The comparisons below use the MLX path through
the book immediately before the one being tested.

We applied the same inclusive top-50 filter and draw to each raw
row. On this path native Metal confirmed all 15 [earlier independent
predictions](#feedback-before-the-mandarin-lag-and-korean-split).
Only books 10 and 12 differed from MLX after aligning the filter.
Rounding the Metal Talker output to BF16 before passing it to Metal
preserved both choices. Giving both predictors the identical MLX
Talker output still left both choices different.

| Book | Metal on its own Talker output | Metal on MLX output | MLX on MLX output |
| --- | ---: | ---: | ---: |
| 10 | 304 | 256 | 337 |
| 12 | 1139 | 1139 | 994 |

**Which part of the distribution changed the draw?** With each
engine's own Talker output, the two sets shared 49 of 50 codes
at each book. Both selected codes were in the intersection. We
held the draw fixed and renormalized each engine's scores over
each set. These are conditional choices on saved scores.

| Book | Metal scores, Metal set | Metal scores, MLX set | MLX scores, Metal set | MLX scores, MLX set |
| --- | ---: | ---: | ---: | ---: |
| 10 | 304 | 337 | 304 | 337 |
| 12 | 1139 | 1015 | 1015 | 994 |

At 10 the one change in membership moved enough probability across
the draw to select 337. At 12 changing either the scores or the set
alone selected 1015. Both differences mattered.

**Where did rounding matter?** We used the captured MLX normalized
input to each Q4 output projection. Reconstructing [both BF16
roundings](#what-changed-the-mandarin-predictor-choice) matched all
16,384 native MLX scores across two books, two earlier-code paths
and two compatible Talker inputs. The independent FP32 predictor
with FP16 key/value storage matched all 12 corresponding Metal
choices across the three Metal inputs. Its scores were approximate.

- **Book 10.** On the MLX path and MLX Talker input, the unrounded
  projection selected 304. Either rounding step alone or both
  together selected 337 even with the same 50 codes held fixed.
  This isolates a way to cross the draw on that normalized input.
  Metal selected 256 when given the same Talker input, so matching
  the head alone has no demonstrated benefit on the native path.
- **Book 12.** The unrounded projection and the full MLX calculation
  both selected 994 with their own sets. Holding the MLX set fixed
  exposed a difference of 1015 versus 994. Using the captured MLX
  states through the last feed-forward residual and recomputing
  normalization and projection independently already selected 994.
  Using the states through the preceding attention instead selected
  1139. These substitutions include all earlier layers. They cannot
  isolate a fault in that feed-forward operation.

**Decision.** Close the two score leads. Neither result predicts
recovery of the missing words at query 322. Keep the predictor,
sampler and QC unchanged. No new speech was generated. Keep the
35 private files in `heads215-dec22-01` (inventory SHA-256 prefix
`a5c5c3f1403e363e`).

### Text attention on matched histories

**December 22 · No correction qualified.** At `49dcacfb` we fed the
same 16-code groups to native Metal and the Talker from the 3.2.1
tag. This isolates how each engine responds to a reading already
in progress. It cannot tell us how often either engine generates
that history on its own.

**1. Mandarin speed.** The eight [later Metal readings](#multi-seed-results-before-sequential-dispatch)
reproduced their marked PCM exactly. We compared those histories with
the [original four](#why-the-mandarin-take-ran-long) of the same text.
The duration columns compare the original independent recordings.
The frame columns compare Metal / tagged MLX **both following the
Metal codes**. Each entry starts three consecutive frames at or
beyond the indicated text position. Frames start at zero and last 80 ms.

| Reading | Metal / MLX duration (s) | Extra time above the quiet threshold (s) | 25% | 50% | 90% |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original slow reading | 32.32 / 6.56 | 12.12 | 69 / 67 | 147 / 147 | 319 / 319 |
| Later index 5 | 25.84 / 12.80 | 6.73 | 73 / 73 | 145 / 145 | 257 / 257 |
| Later index 7 | 13.68 / 6.88 | 2.86 | 41 / 41 | 83 / 83 | 147 / 147 |

The other nine Metal histories reached those milestones at frames
17–38, 33–73 and 60–124. Across all twelve, 59 of 60 crossings
at 10, 25, 50, 75 and 90% matched exactly. The only difference was
the original quarter crossing. Mean attention to text differed by
less than 0.24 percentage points within each of five token ranges
when both estimates fell in the same range (0–1, 2–4, 5–8, 9–13, 14–17).

The delay extends beyond quiet windows (10 ms below −55 dBFS RMS).
It also varies within the opening. Whisper placed the third matched
character at 2.04 / 0.54 s on index 5 and 0.54 / 0.40 s on index 7.
Index 1 reached it at 1.74 / 0.54 s without the same overall slowdown.
Its first 40 frames put less attention on text than index 7 did
(59.74% versus 65.01%). A low-attention cutoff that flagged
index 7 would also flag index 1. Trimming silence
would leave substantial excess time. The two recognizers counted
0 and 12 edits on index 5. These timings cannot settle pronunciation.

**2. Korean passage 2.** Both engines reached sentence 9 at frame
561 and neither reached 10 on the failing history. The alternate
Metal history reached 9 at 752 and 10 at 849 under both engines.
The failing reading got to sentence 9 earlier than the alternate.
At the text end marker and first pad (queries 292 and 293), both
estimates moved from token 103 to 104. The stop at query 619 came
327 queries after the marker.

| First section | Last emitted frame → stop query | Last estimated token, both engines | Word range in tokens | Whole words jointly deleted, Metal / shipped MLX | Stop probability, Metal / tagged MLX |
| --- | ---: | ---: | --- | ---: | ---: |
| Passage 2, first seed | 618 → 619 | 229 | Word 78, 224–229 | 24 / 0 | 45.04% / 46.79% |
| Passage 4, second seed | 321 → 322 | 97 | Word 34, 96–97 | 60 / 0 | 94.53% / 95.35% |
| Passage 1, second seed | 853 → 854 | 255 | Word 98, 251–255 | 0 / 0 | 1.63% / 1.72% |

Word numbers start at one and token positions at zero. For the
first two rows, the last estimate falls inside the [first partly
missing word](#first-missing-words-against-shipped-321). Word 78 is
inside sentence 9. Word 34 ends sentence 4. Passage 1 preserves its
ending despite earlier errors. The last column uses the same Metal
filter, including cutoff ties, on both score sets. Both would stop
on all three recorded final draws. The released readings followed
their own histories and finished these sections. Preserve the four
original refusals elsewhere.

Across both seeds of those three passages, 53 of 54 sustained
sentence entries matched exactly. The other was frame 7 versus 6
for sentence 1 on passage 4. Neither engine visited the other 12
sentence ranges for three frames. One and nine heads agreed with
five on the last sustained sentence. Exact positions were more
sensitive. On passage 2 the alternate history crossed halfway at
535 versus 547 even though both reached sentence 11.

**3. Decision and limits.** No recurring error in how Metal follows
the supplied text emerged. The slowdown and omissions remain release
blockers. Keep sampling, precision, text delivery, stopping and QC
unchanged. Neither attention nor a stop score proves word completion.
No speech trial or additional panel follows from this result.

We reconstructed causal attention from native rotated queries and
keys using the existing [five-head method](qwen3-tts-guide.md#where-the-model-attends-as-speech-progresses).
This measures selected heads. It cannot establish equality of fused
attention outputs. Korean text keys also carry audio. The readout
excludes the five newest rows after softmax and omits the stop row.

The dense approximation missed four choices, at Mandarin frame 11
on the original, 259 on index 5 and Korean frames 663 and 682 on
the alternate passage 2. Native observation left all 6,351 Metal
score rows bitwise unchanged. The independent sampler then recovered
all 6,333 primary codes and 18 stops. All 5,231 archived Metal score
rows available for ten histories and 655 tagged MLX control rows
matched exactly. Private `text-follow-dec22-01` retains 148 files
(inventory SHA-256 prefix `4420ba98bae8f122`), including the initial
control mismatch and compile failure. No new candidate or listener
assessment was produced.

### Why the audio codes diverged

**December 22 · Most primary choices that differed followed the
random draw.** At `f9310ad9` we used the [18 matched histories](#text-attention-on-matched-histories).
Each comparison kept every earlier Metal code fixed, including earlier
books within the frame. We crossed two sets of native scores, two
filtering rules and both engines' draws for the original seed.
MLX splits a per-request random key for each draw. Metal indexes
Philox by frame and book. The same seed therefore produces different
draws. The first split is on a common prefix. Comparisons after a split or an
alternative stop describe what each engine would do if given those
same earlier codes. They cannot predict a fresh reading.

| Conditional choices | Rows | Switch draw alone | Switch scores alone | Switch filter alone | Switch all three |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mandarin primary | 1,836 | 726 | 54 | 0 | 728 |
| Korean primary | 4,497 | 1,927 | 157 | 0 | 1,931 |
| Final stop queries | 18 | 1 | 0 | 0 | 1 |
| First two frames, residuals on eight readings | 240 | 116 | 33 | 0 | 119 |

Each switch starts with Metal. Columns overlap. Of 2,659 primary
differences, 2,308 (86.8%) followed the draw under **all four**
score and filter combinations. One followed the scores under both
draws and filters. The remaining 350 depended on the combination.
The sole terminal difference was the intact passage 1 ending.

**How similar probabilities give different codes.** Both samplers
assign each code an interval in ascending ID order. An earlier
code gaining probability can move a later code's interval past the
draw. With Metal's draw fixed, switching scores moved 211 of 6,333
primary choices. In 204 the highest scoring code stayed the same.
In 70 MLX even gave the originally chosen code more probability.
Restricting both distributions to their shared IDs and normalizing
again preserved both choices in all 211 switches.

Across these primary rows the mean total variation distance was
1.26%. Integrating the intervals over one common uniform gives
3.40% expected disagreement. With two independent uniforms the
expectation is 42.32% across engines and 42.30% for two draws from
the same engine, averaging the two engines equally. These are
calculated expectations on fixed rows. They establish neither
independence of the actual streams nor equal speech failure rates.

On 1,512 primary rows the tagged scores tied across rank 50.
Keeping exactly 50 or all cutoff ties changed no primary decision
with either draw. The predictor was more sensitive. On tagged
residual scores the filter changed 17 choices with Metal draws
and 14 with MLX draws, covering 26 distinct rows. All came
**after** the first split for that reading.

**Mandarin opening.** We used the [original comparisons](#paired-prefix-results)
and captured two frames on the two later slow readings, later index
1 and both seeds of Korean passage 2. Frame and book numbers start
at zero. Book 0 is the primary. Books 1–15 are residuals.

| Slow reading | First split, frame / book | Metal → tagged MLX | Probability of code 193 at frame 1, book 1 on Metal / tagged scores | Choice there with Metal draw, Metal / tagged scores |
| --- | --- | --- | ---: | ---: |
| Original | 0 / 14 | 1213 → 812 | 36.912% / 36.852% | 193 / 193 |
| Later index 5 | 0 / 14 | 812 → 1213 | 3.248% / 2.942% | 193 / 193 |
| Later index 7 | 0 / 15 | 901 → 803 | 0.525% / 0.503% | 193 / 229 |

The first two splits followed the draw in opposite directions.
On index 7 the MLX draw was 0.110266. The interval for 803 ended
at 0.077376 on Metal and 0.110686 on MLX. Holding Metal's 50 IDs
fixed, replacing just the score for 803 or just the score for 901
kept 901. Replacing both selected 803. On this identical prefix the
[saved wider MLX calculation](#activation-precision-in-the-released-mlx-engine)
selected 901. Rounding only the final Metal scores to BF16 also
kept 901. The first split depends on the combination of scores and draw.

**One new lead.** Of the 32 positions in the first two groups, only
frame 1, book 1 contained the same code in all three slow readings
and none of the other nine Metal readings. It was 193. The original
tagged control used 725. We noticed this after seeing the results.
All twelve Metal histories use one text and voice.

Index 7 and four faster readings shared the preceding 17 codes and
identical primary scores through frame 1. The four faster draws
picked 1861 or 1870 under both score sets. The index 7 Metal draw,
0.096291, fell inside the interval for 193 on Metal (0.094017–0.099268)
and beyond it on MLX (0.087606–0.092639). Transferring only code
13's probability (7.647% versus 7.044%) while keeping the other
probabilities proportional switched 193 and 229 in both directions.
Changing 193's own probability alone did neither. This explains the
conditional switch. The engines had already split in frame 0.
The [later intervention](#mandarin-pace-after-changing-code-193) tested
the timing effect of selecting 193. It did not change code 13's score.

**Korean omissions.** On passage 2, first seed, the engines agreed
on all 16 opening codes and the next primary. Frame 1, book 1 chose
1965 or 193 according to the draw under either score set and filter.
Passage 4 first split at frame 0, book 14, also by draw. With Metal
draws and filtering, both shortened readings first changed under a
score swap at frame 1, book 6. The same position also switched in
the passage 1 control that finished intact. It cannot identify the
omissions by itself.

At query 618 on passage 2, stopping already had 69.37% probability
on Metal and 71.84% on tagged MLX. Both chose speech code 842 with
the Metal draw and stop with the MLX draw. At 619 both would stop
with either draw. The shipped MLX section finished on its own history.
Exchanging scores alone with Metal's draw and filter preserved every
speech versus stop decision across all 18 histories.

**Decision.** Close this comparison. Leave Philox, top-k, precision,
the stop rule and QC unchanged. The [subsequent intervention](#mandarin-pace-after-changing-code-193)
recomputed the remaining books to isolate the effect of choosing 193.

Private `code-choice-dec22-01` retains 138 files (inventory SHA-256
prefix `755e2f27f2a9d87f`). The locked MLX 0.32.3 sampler recovered
655 tagged control decisions and 12 processed score rows exactly.
The optimized observers matched all ten new primary rows per engine
and the shared opening scores. Native Metal recovered all 160 new
code choices. A separate sparse calculation verified the switches
and interval probabilities. The first MLX input conversion failed
before any measurement. Native work including builds took under nine
minutes. No new audio, production change, listener verdict or release.

### Mandarin pace after changing code 193

**December 22 · The early choice can change reading speed.** At
`5d43ce34` we changed one of the first 18 audio codes in the native
Metal loop. All ten substitutions across the three slow readings
advanced the quarter, halfway and 90% text crossings. The time
**between** 25% and 90% also fell in all ten. On the original reading
that interval fell from 250 frames to 96–122, a saving of 10.24–12.32
seconds before the ending. We observed model attention and code time.
We did not decode speech or assess words, sound or identity.

**What changed.** We kept the first 17 codes and the request's random
draws fixed. Only the sampler input for frame 1, book 1 changed. The
selected code went through the normal embedding lookup. Metal sampled
books 2–15 again and generated every later group through its normal
stop. All choices were eligible on the original row. There were
seven seeds, one text and one Built-in voice. The original three slow
readings were already known when we designed this experiment.

| Slow reading | Alternatives | Halfway with 193 → alternatives (frames) | 90% with 193 → alternatives (frames) | Total code time with 193 → alternatives (s) |
| --- | --- | ---: | ---: | ---: |
| Original | 468, 1630, 1829 | 147 → 65–93 | 319 → 128–164 | 32.32 → 11.44–15.76 |
| Later index 5 | 468, 1630, 1829 | 145 → 54–86 | 257 → 94–164 | 25.84 → 8.80–16.40 |
| Later index 7 | 1861, 1870, 229, 468 | 83 → 41–53 | 147 → 73–92 | 13.68 → 6.88–9.12 |

**Does the delay transfer?** Only later index 7 had faster peers
with all 17 preceding codes identical. The table shows **halfway /
90% / stop** in frames on that shared prefix. Bold marks each original
choice. A frame is 80 ms. The other columns change only the first
residual of the second group and keep that row's later draws.

| Reading | 193 | 1861 | 1870 | 229 | 468 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Later 7 | **83 / 147 / 171** | 43 / 77 / 96 | 41 / 77 / 94 | 43 / 73 / 86 | 53 / 92 / 114 |
| Original 2 | 96 / 170 / 213 | 38 / 68 / 82 | **40 / 71 / 87** | 34 / 59 / 70 | 46 / 78 / 91 |
| Original 3 | 74 / 121 / 150 | **57 / 101 / 130** | 42 / 74 / 92 | 48 / 92 / 110 | 59 / 99 / 120 |
| Later 3 | 41 / 70 / 83 | **45 / 83 / 103** | 42 / 68 / 80 | 37 / 66 / 77 | 47 / 87 / 102 |
| Later 4 | 46 / 81 / 99 | 44 / 82 / 97 | **40 / 68 / 82** | 35 / 61 / 73 | 45 / 77 / 90 |

Putting 193 into faster readings delayed both milestones and the
stop in three of four. Later 3 reversed all three effects. Its stop
moved **20 frames earlier**. Even without 193, other choices moved
the stop by up to 38 frames on this shared prefix. The prediction that
193 would delay every seed against both 1861 and 1870 failed. Only
three of five seeds met it on all three measures.

**How the change propagated.** Across the 26 substitutions, 10–14
of the next 14 residuals changed. The primary distribution changed
at Talker query 2 in every case. The sampled primary changed there
in 17 cases and first changed at queries 3–8 in the other nine.
This measures the whole effect of choosing a code and following its
consequences. It does not isolate the contribution of its embedding
from those of the later residuals.

**What this explains about MLX.** On later 7, the [same Metal draw
with tagged MLX scores](#why-the-audio-codes-diverged) selected 229.
That one substitution advanced halfway by 40 frames and 90% by 74.
The entire interval for 193 on Metal fell inside the interval for
229 on MLX. Conversely, the entire MLX interval for 193 selected
138 on Metal. Both engines assigned 193 about half a percent on
that prefix (0.525% and 0.503%). The engines had already diverged
in frame 0. On the two other slow histories the same Metal draw
still selected 193 on tagged scores. A large effect on a particular
draw does not establish a systematic increase in slowdown risk.

**Checks and decision.** All 33 sequences stopped naturally within
the 512-frame limit, with 4,269 emitted groups. The seven natural
controls matched the saved codes, scores and attention inputs.
Forcing the original ID also reproduced every control exactly.
An independent calculation recovered all later book choices in the
changed group and every primary and stop. Direct FP64 attention
confirmed all 99 one-, five- and nine-head trajectories and their
crossings. Five heads covered every frame. One head lacked 25
positions. All three readouts agreed on the direction of the halfway
and 90% changes for the ten replacements of 193 and four insertions.

Keep 193 eligible. No sampler, stop, precision or QC change qualifies.
The remaining engineering question is whether a specific operation
systematically shifts probability toward slower continuations. A
change that only moves the interval past one draw is insufficient.
The private optimized
Mac run took 285 seconds including the build. `b1-193-dec22-01`
retains 144 files (inventory SHA-256 prefix `922fc70f89b721e2`).

### Why reading 7 chose 193 or 229

**December 22 · Changing the Talker output alone switched the choice.** At
`54cb72b8` we fixed the first 16 Metal codes, the next primary
(1376) and Metal's draw (0.096291) at frame 1, book 1. Tagged 3.2.1
had already [diverged at frame 0, book 15](#why-the-audio-codes-diverged).
The MLX rows below answer what it would do on this prefix with this
draw. They do not describe its independent reading.

| Predictor | Talker output supplied | Raw score for 13 | Cumulative probability through 193 | Choice |
| --- | --- | ---: | ---: | ---: |
| Metal | Metal | 18.096876 | 0.099268 | 193 |
| Metal | Metal rounded to BF16 | 18.095667 | 0.099520 | 193 |
| Metal | Tagged MLX | 18.071156 | 0.096086 | 229 |
| Tagged MLX | Metal rounded to BF16 | 18.125000 | 0.102542 | 138 |
| Tagged MLX | Tagged MLX | 18.000000 | 0.092639 | 229 |

The sampler accumulates probability in code order. **Code 13 comes
before 193**, so its probability moves the interval containing the
draw. Between the two original score vectors, 13 was the only single
score exchange that switched 193 and 229 in both directions. Transferring
both scores for 193 and 229 together had no effect. This held with each
original set of 50 eligible IDs and the 49 shared IDs. With the other
Metal scores fixed, increasing 13's score crossed from 229 to 193 at
about 18.057245 and from 193 to 138 at 18.126017. Those thresholds
depend on the other scores. Changing just the Talker output moved
several scores together. No single transfer from that run to the
original Metal row reproduced its switch to 229.

**Two positions in one request.** The [first predictor pass](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift#L2874)
uses the Talker output and the primary embedding. On the M6 the
[tagged dispatch](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/backend/metal/quantized.cpp#L1754-L1766)
uses [two-row Q4 arithmetic](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/backend/metal/kernels/quantized.h#L985-L1080).
It unpacks weights and accumulates in FP32, then stores BF16. A
single-row replay matched only 6,684 of 16,384 tagged output scores.
The two-row replay and independent calculation matched all 16,384
across four histories and two inputs each.

1. **Input projection.** MLX rounds the matrix product to BF16,
   [adds the linear bias](https://github.com/ml-explore/mlx-swift/blob/19601207e9a0de51e03ee6ec0c3c5f3784275075/Source/MLXNN/Quantized.swift#L369-L384)
   and rounds again. With the tagged Talker output, rounding only after
   adding the bias matched the rounded Metal projection exactly and
   kept 229. Rounding twice changed 401 of 2,048 values. Feeding that
   measured projection through the remaining Metal layers gave 193.
   The two-round calculation matched all 16,384 input projection values.
2. **Five predictor layers.** Extending the tagged prefix one operation
   at a time and finishing on Metal changed the choice back to 229
   after the third feed-forward block and to 193 after the fourth.
   Rounding just the corresponding Metal output at each crossing
   did not reproduce it. These effects depend on the preceding states.
3. **Final normalization and scores.** The [tagged RMSNorm](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/backend/metal/kernels/rms_norm.metal#L60-L78)
   rounds before and after multiplying by the learned gain. This
   reproduced all 16,384 normalized values. On the tagged normalized
   vector, the unrounded output projection gave 193. Rounding its
   scores to BF16 moved 13 from 18.051157 to 18.000000 and gave 229.
   Rounding the **original Metal scores** put 13 on the other side
   of the 18.0625 midpoint at 18.125000 and gave **138**.

**Decision.** Keep the predictor unchanged. The other two slow
readings selected 193 under both original score sets. Four faster
draws sharing reading 7's prefix kept 1861 or 1870 throughout the
five input comparisons. No systematic preference or faulty operation
emerged. The [timing intervention](#mandarin-pace-after-changing-code-193)
remains separate. This diagnostic generated no speech.

The optimized Mac exports reproduced the original score rows from
both engines. Checks covered all 42 Metal traces, unchanged controls,
self-substitution and 129 independent cumulative probability checks.
The two builds and native captures took about five minutes. Keep
`m7-arithmetic-dec22-01` (76 files, inventory SHA-256 prefix
`26cd1d5f96b2abdf`), including the failed single-row and single-round
normalization calculations.

### Mandarin reading 7 inside the Talker

**December 22 · Close this lead.** At `49df5be4` we held the first
17 Metal codes and [the draw of 0.096291](#why-reading-7-chose-193-or-229)
fixed. On the last state from 3.2.1, two rounding steps together
changed 193 to 229. On Metal's own state the same steps kept 193.
Changing just the final normalization would therefore leave this
decision unchanged on the failing path.

**Inputs and layers.** Each engine reproduced its saved Talker output
and scores at the end of the 29-position prompt and after one more step.
Exchanging the prompt, the first group's audio feedback or both kept
all 32 Metal codes. The same held when separating the embedding sum,
padding and rounding. We independently reconstructed both sums and
the pad addition. These checks used saved inputs. They do not inspect
the live product handoff buffer.

We tested the state after attention and after feed-forward in each
of 28 layers. At each boundary we substituted the prompt rows, the
new row or both, then let Metal finish. Its earlier cache entries
stayed intact. The new row already contains prompt information.

| State substituted at one boundary | Prompt only | New row only | Both |
| --- | ---: | ---: | ---: |
| One MLX operation on the matching Metal input rounded to BF16 | 0 | 0 | 0 |
| Accumulated MLX state | 7 | 2 | 5 |

Counts are changes away from 193 among 56 substitutions per column,
all on one history. Rounding each Metal output, with or without first
rounding that operation's inputs, also produced zero switches. With
all 30 rows replaced, four cumulative changes selected 138. Only the
state after attention in layer 26 (zero-based) gave 229. Substituting
the state after that layer's feed-forward operation gave 193 again.

**Final RMS normalization.** [Metal](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal#L1650-L1690)
keeps the normalized values and multiplication by the learned gain
in FP32. [Tagged MLX](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/backend/metal/kernels/rms_norm.metal#L60-L78)
rounds to BF16 before and after that multiplication. We varied these
two steps on the two saved final residuals. The native Metal predictor
scored every result. Each cell gives cumulative probability through
193 and the code selected.

| Last Talker state | Neither | After gain | Before gain | Both |
| --- | --- | --- | --- | --- |
| Metal | 0.099268 → 193 | 0.099520 → 193 | 0.099293 → 193 | 0.099763 → 193 |
| Tagged MLX | 0.097511 → 193 | 0.097934 → 193 | 0.096482 → 193 | **0.096086 → 229** |

Both steps reproduced all 2,048 values of the tagged output. On
that state, code 193's own probability barely moved (0.518% to
0.517%). Code 13's probability fell from 7.535% to 7.415%, shifting
the interval past the draw. Its score alone transferred the choice
both ways, including with either original set of 50 eligible codes
or the 49 shared IDs. Only with the reduced set did code 138's score
also switch the reverse direction.

**Checks and limits.** The 16 input checks and 688 layer replays
preserved all preceding codes. The four faster draws on this prefix
kept 1861 or 1870. An independent dense calculation recovered 703 of
704 native choices. The miss followed a cumulative substitution
after layer 5's feed-forward operation, with both sets of rows
replaced. The draw was 0.00000524 above the start of 193's interval.
A second native pass reproduced every score and selected 193.
Keep the miss and the original failed reading. The result explains
one conditional choice. It establishes no systematic preference,
speech recovery or audio parity.

The optimized Mac builds and calculations took under eight minutes
combined. No speech was generated. Keep `m7-talker-dec22-01`
(106 files, inventory SHA-256 prefix `2cbb0ad6e89eda94`). Leave
the engine, sampler and QC unchanged.

### Probabilities of the Korean endings and Mandarin openings

**December 22 · R400-09 at `a5b97efe`.** We found no consistent tendency
for Metal to give the problematic sequences more probability than
3.2.1. The omissions and slowdown remain unresolved. Leave arithmetic,
sampling and stopping unchanged. Keep 3.2.1 public and 4.0 on hold.

We replayed the same earlier codes in both engines. For each recorded
choice we calculated its probability after filtering, then multiplied
those probabilities along the sequence using sums of logarithms.
The **ratio** divides Metal's probability by tagged MLX's. A value
above one means Metal gave that exact sequence more weight. A code
outside an engine's eligible set has zero probability. We leave the
ratio undefined when MLX excludes a code. The next stop decision is
separate from the sequence.

**1. Korean.** Start at group 617 on passage 2. After that group both
engines already gave stopping about a 70% chance. We compared all 15
residual codes given the primary, then did the same for each of the
[three previously tested alternatives](#one-decision-at-a-time).
The alternatives are ordered by their original Metal primary probability.
The last column gives the number of sentence alerts remaining on each
alternative recording, in the same order.

| Passage and group | Original ratio | Three alternative ratios | Alerts left |
| --- | ---: | --- | --- |
| 2, group 617 | 1.104 | 1.342 / 0.888 / 0.822 | 0 / 0 / 0 |
| 2, group 618 | 0.786 | 1.613 / 0.950 / 1.474 | 0 / 0 / 0 |
| 4, group 321 | 0.837 | 0.973 / 0.635 / 0.844 | 0 / 7 / 1 |
| 4, group 320 | 1.080 | 0.921 / 1.354 / 1.662 | 0 / 0 / 7 |
| 1, group 853, intact ending | MLX excluded one code | 1.421 / 1.334 / 1.206 | 0 / 0 / 0 |

On passage 2 the three alternative primaries at 617 carried 92.44% of
Metal's probability and 92.56% of MLX's. All three cleared the sentence
alerts with the saved later draws. All three had Fast QC warnings.
Their probabilities cannot be counted as the chance of a good reading.
Including both primaries and all residuals in the original last **two**
groups gave ratios of 0.908 on passage 2 and 0.831 on passage 4.
One alternate passage 4 ending that retained all seven alerts had
a ratio of 3.668. This preference did not recur on either original loss.
Two exclusions at the MLX cutoff occurred on controls, at book 12 of the
intact ending and book 15 of the other passage 2 seed at group 617.

**2. Mandarin.** The opening covers all 32 codes of frames 0 and 1,
including both primaries. We compared the 12 [original Metal histories](#text-attention-on-matched-histories)
and the 26 [changed openings](#mandarin-pace-after-changing-code-193)
once each. All use the same text and voice.

| Slow reading | Duration | Ratio under original rules | Ratio with both engines keeping cutoff ties |
| --- | ---: | ---: | ---: |
| Original | 32.32 s | 0.937 | 1.144 |
| Later 5 | 25.84 s | 0.812 | 0.902 |
| Later 7 | 13.68 s | MLX excluded one code | 1.460 |

The nine other natural openings ranged from 0.717 to 1.778 under
the original rules. On reading 7, frame 1 book 7 ranked 50th on Metal
and tied for ranks 48–53 on MLX. MLX dropped that ID when keeping
exactly 50. Across all 38 openings, four had a code excluded by MLX.
Extending the comparison through frame 4 raised that count to 14.
Of the ten faster replacements for 193, three had finite ratios on
both the slow and faster paths. All three faster paths had the higher
ratio. Keeping cutoff ties on both engines gave the same direction
in all eight comparable pairs. This comparison uses code timing only.

The 38 openings share **seven** distinct histories just before the
draw for 193. Counting each history once covered 79.82% of Metal's
probability and 76.02% of MLX's at that point. The combined probability
of one of those histories followed by 193 was 1.640% and 1.585%,
respectively. Conditional on being in that set it was 2.055% and
2.086%. The 38 complete openings together carried less than
2 × 10⁻¹⁵ probability on either engine. These Metal-selected examples
cannot estimate the frequency of slow speech or prove parity.

**3. Decision and checks.** No specific incorrect operation predicted
recovery. The comparison closed without a candidate, a precision sweep,
a change to code 193 or more QC.
The optimized Mac observers reproduced 10,943 archived Korean primary
rows per engine, including repeated prefixes. The original tagged
sampler matched 25 Korean rows with both draws. All four score and
filter combinations matched the 120 archived Mandarin residual rows
checked. Independent calculations recovered all 3,479 unchanged choices
in the selected groups and verified the other 41 fixed interventions.
No speech was rendered or assessed. Keep `ending-risk-dec22-01` (236
files, inventory SHA-256 prefix `af11b67a88d64bd5`), including the initial
branch order check and the diagnostic build failure. The local builds
used Xcode 27.3. The CI and release pin was 27.2 then.

### Recovery sequence

The earlier investigation ended after [source review](#stage-a-decision)
and [projection checks](#native-projection-result). The binding repair
preserved the tested codes. Restoring [sequential streaming](#sequential-streaming-against-321)
preserved the earlier Metal samples on all three original cases. Neither
established exact reproduction of the released MLX output. No candidate
advanced to qualification. The unexecuted stages were cancelled.

## Earlier investigation and reproduction procedures

The following methods document how the historical results were obtained.
The original three examples were selected for diagnosis and cannot
establish parity across modes, languages or devices.

### 1. Recover the released execution path

Start with the short Mandarin request. Use only these three retained
Built-in requests in development. Preserve the exact text, voice,
instruction, seed, tokenizer, model, streaming and request mode.
The times identify recordings. They are not duration targets.

| Order and purpose | Released → Metal | Check |
| --- | --- | --- |
| [Mandarin slowdown](#mandarin-frame-11-intervention) | 6.56 → 32.32 s | Full text. Inspect the first diverging group and frame 11. Keep the independent waveform warning separate. |
| [Korean passage 4, second seed](#korean-first-sections-on-shipped-321) | 71.76 → 25.76 s | First section, trailing text. Word 34 is partly lost and 60 whole words are absent from both alignments. |
| [Korean passage 1, second seed](#first-missing-words-against-shipped-321) | 68.40 → 68.32 s | Same layout. Both endings are intact. Keep the earlier transcription errors visible. |

1. Verify the private manifests for `desktop-isolate-dec18-01`,
   `desktop-korean-native-dec20-01` and `desktop-localize-dec21-01`
   and their parent receipts. Use a new private run directory.
   Keep the signed CLI PCM and the original optimized Metal PCM as
   separate controls. Passage 4's other seed was refused on 3.2.1.
2. Keep an untouched export of `v3.2.1` (`1d0cd995`) for the baseline.
   Use the [tagged CLI build](https://github.com/PowerBeef/Vocello/blob/v3.2.1/scripts/build.sh)
   with `cli-optimized` in both the baseline and a separate diagnostic
   copy. Adapt the [tagged replay test](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Tests/Qwen3RuntimeTests/Qwen3TalkerReplayDiagnosticTests.swift)
   in that copy only. The CLI preserves host request preparation, streaming,
   marking and long-form assembly. The current runtime lane loads only the
   compatibility facade.
   Use the host lock, Release settings, isolated scratch space and the
   matching MLX Metal resource bundle. Keep the checkout on main.
   Leave product targets, dependency pins and CI untouched.
   Check available space and [host ownership](testing-runbook.md#storage-and-concurrency)
   first. All 15 package pins matched cached checkout revisions on
   December 21, including mlx-swift 0.32.3. Verify again before building.
   No repin, download or cache cleanup is implied.
3. **Fix two diagnostic assumptions before running.** In the tag,
   `prepareCustomVoiceInputs` defaults to trailing text while the
   capture's sampling policy defaults to full text. Pass the
   [host's resolved conditioning](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift#L52-L74)
   to both. Check prefix and trailing token identities. The old
   600-frame ceiling covers 48 seconds. Bound the diagnostic by the
   existing 2,048-decision limit, collect the terminal query separately
   and never interpret the fixture limit as end of speech (EOS).
   Separate capture from the old test's input trace length check.
   A Metal reading can be much shorter than its MLX counterpart.
4. Reproduce each signed result with the tagged compiled path before
   trusting its trace. The package test only counts audio samples.
   Retain the samples privately. Require the same PCM digest after
   identical host processing at the same section boundary, including
   marking. Keep joins separate. Start with
   codec capture alone. Enabling [the sampler observer](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTS.swift#L2845-L2892)
   changes the compiled predictor path. Require identical groups,
   termination, chunk boundaries and PCM with observation enabled.
   On observer drift use the unobserved codes for forced replay and
   withhold the observer scores. If the compiled control itself differs,
   stop attribution to 3.2.1. Report the first failed identity check.

#### Recovered reference on December 21

**All nine replays matched the signed 3.2.1 PCM.** On the Mac, each
request ran once on the unchanged tag, once with compiled codec capture
and once with the sampler observer. Each pass matched all 3,521,280
selected samples at 24 kHz. Both Korean projects also matched their
second sections and joins separately. The other seed's refusal stands.
The nine CLI invocations took about 4½ minutes in total, excluding builds.

| Built-in request | MLX → Metal frames | MLX terminal query (one-based) | First different book in frame 0 | First different primary frame |
| --- | ---: | ---: | ---: | ---: |
| Mandarin slowdown | 82 → 404 | 83 | 14 | 1 |
| Korean passage 4, early stop | 897 → 322 | 898 | 14 | 1 |
| Korean passage 1, intact ending | 855 → 854 | 856 | 11 | 1 |

Frames and books start at zero. Book 0 is the Talker. Each MLX trace
ended on EOS below 2,048 decisions. The terminal query contributed no
audio. The observer switched all 1,837 decisions from the compiled frame
function to per-pass sampling. It preserved all 1,834 groups of 16 codes,
three stops and 460 chunk ends. Keep the compiled sequences as controls.
The observer's scores describe the observed path. Matching choices alone
cannot prove bit-identical compiled scores.

The chat token digests, prompt lengths and text layouts matched the
retained Metal traces. Mandarin used 29 prompt rows and a pad row.
Korean used 10 prompt rows with 278 and 256 trailing rows respectively.
The [paired prefix comparison](#paired-prefix-results) checked the
prompt and feedback embeddings. MLX emitted four frames per
chunk, while Metal started with four and continued with eight, with a
short final chunk where needed. Align by codec frame.

**The histories already diverged at frame 0.** Mandarin and Korean
passage 4 each differed in only book 14 there. The intact control already
differed in two books. By Mandarin frame 11 all 16 codes differed on
these independent histories. The earlier [frame 11 intervention](#mandarin-frame-11-intervention)
remains evidence about that Metal history. It cannot locate the first
cross-engine cause. Equal seeds still give different random streams.

Private run `mlx-reference-dec21-01` verified 3,934 entries across eight
input inventories before and after replay. The new inventory covers
117 files (SHA-256 prefix `09d9e9428a7f9648`). It binds both builds, the two-file
diagnostic change, the three sets of outputs and the resumption notes.
Use `codec01` for emitted histories and `observe01` for keys and choices.
Scores cover frames 0, 1, 11, the final emission and the terminal query.
The build receipts identify the enclosing checkout `7a3606ac`. Source
verification independently bound the tag, 17 app pins and 15 package
pins. The builds used Xcode 27.3 with historical compiler warnings
and the same MLX shader bundle. The project pinned 27.2 then. This establishes
a reference for three requests only. Metal parity and release qualification
remain open.

### 2. Find the first consequential difference

Feed each engine the **same recorded prefix**. Begin with the failing
Metal history and check the released history at the suspect step.
Use the [existing Metal reference test](testing-runbook.md#independent-qwen3-calculation).
Capture compact per-step differences. Save full tensors only around
the first disagreement. Compare steps from zero since a later match
can hide an earlier change.

1. Verify prompt embeddings, positions, masks, cache offsets, text
   and padding. Compare Talker hidden states and raw scores, then
   repetition, EOS eligibility, temperature, top-k support and ties.
2. Recover each recorded choice on its own scores and random draws.
   Then use one uniform value per step and codebook across engines.
   First compare both samplers on one score row. Then apply one
   sampler to each engine's scores in the same token order. Preserve
   both original streams as controls. Do not search for a better draw.
   [MLX splits keys](https://github.com/ml-explore/mlx-swift/blob/19601207e9a0de51e03ee6ec0c3c5f3784275075/Source/MLX/State.swift#L51-L57)
   and uses [inverse cumulative sampling for this shape](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/random.cpp#L391-L431).
   [Metal](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal)
   indexes Philox by step and book. Equal seeds do not align these
   draws. Record the distance to the sampling boundary. Preserve the
   [frame 537 disagreement](#3-native-sampling-and-precision).
3. Force the same primary token and earlier books before comparing
   each of 15 residual predictions. Check the sum of all 16 embeddings
   plus the next text or pad input against [Qwen's feedback sequence](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1664-L1693).
   If a score shifts a choice, narrow that step to the first operator
   with a reproducible discrepancy. Compare incremental and fresh
   cache results there. If codes agree, replay identical codes through
   each decoder before investigating limiting or marking.

#### Paired prefix results

**Stop the opening-frame investigation.** On December 21 the Mac
comparison and its one follow-up exhausted the two attempts for this
hypothesis. Neither established that an early calculation error caused
the Mandarin slowdown or Korean omissions. Retain Philox, precision,
filtering and stop rules. No candidate goes to step 3 or wider validation.

We forced the recorded earlier codes from each engine in turn. For
frames 0 and 1, each engine produced one Talker score row and 15
predictor rows per frame. Its own scores and draws recovered **96/96
choices per engine** across the three requests. Replaying the opposite
history fixes the earlier codes even after a different choice. It
cannot predict a free-running reading. EOS was ineligible at both steps.

| Request | First split (frame, book) | Metal draw on Metal / MLX scores | MLX draw on Metal / MLX scores | First score-sensitive choice on the Metal history¹ |
| --- | --- | --- | --- | --- |
| Mandarin | 0, 14 | 1213 / 1213 | 812 / 812 | Frame 1, book 2, 315 → 346 |
| Korean passage 4 | 0, 14 | 812 / 812 | 1213 / 1213 | Frame 1, book 6, 1699 → 1685 |
| Korean passage 1, intact ending | 0, 11 | 248 / 1247 | 1247 / 1247 | Frame 0, book 11, 248 → 1247 |

¹ Hold the Metal draw, ascending token order and inclusive top-k rule
fixed. Codes are local identifiers within a book. Swapping the filter
also left every choice in the two draw columns unchanged. The smallest
distance to a cumulative probability boundary at the first split was
0.01172, 0.00866 and 0.00120 respectively across the crossed conditions.
At frame 1 **all three primary choices followed the draw** on both
histories, including after substituting the entire first group.

**What the controls ruled out at these positions**

- Metal reproduced the saved prompt and trailing digests and first
  logits exactly. MLX reproduced all 96 earlier observed score rows.
  The two new MLX passes matched all three signed PCM controls including
  the separate Korean second sections and joins. Position and causal
  mask checks used the prompt length then a one-row cache advance.
  The predictor started with two rows and advanced one position per book.
- Against the independent dense calculation, Metal's maximum absolute
  differences were below `7e-7` for the prompt and `2e-7` for feedback.
  The sum of the 16 codec embeddings matched exactly on Metal.
  Rounding after each addition reproduced the MLX BF16 sum and the
  next text or pad addition exactly. No misplaced row was found.
- Both paths suppressed EOS and reserved tokens, applied the Talker
  repetition penalty once and scaled by temperature 0.9. The [tagged
  MLX sampler](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSSampling.swift#L282-L305)
  retains 50 entries. Metal also retains ties at rank 50. In the
  offline crossover, neither original draw changed under a filter swap
  on any of 192 Metal score rows. On MLX scores, 113 rows had extra
  ties and 25 of 384 conditional choices changed. These counts include
  shared prefixes and are not independent speech trials.

**Where the scores mattered.** We substituted progressively longer
recorded MLX prefixes inside the independent calculation and recomputed
the remaining operations. The first affected location identifies a
sensitive boundary. A prefix includes all earlier differences.

- **Mandarin.** At frame 1, book 2, the choice stayed 315 through
  the final predictor normalization. Substituting the MLX output
  projection changed it to 346. On the released history, book 3
  similarly changed 1319 → 1236. Rounding the independent projection
  to BF16 alone reproduced neither change. The [combined rounding
  calculation](#what-changed-the-mandarin-predictor-choice) reproduced both.
- **Korean passage 4.** At frame 1, book 6, swapping prompt or
  feedback values separately or together kept 1699. The first changed
  choice appeared after Talker block 11 (zero-based), reversed after
  block 12 and switched again later. The final MLX hidden state alone
  yielded 1685. Substituting the predictor input projection restored
  1699, then the attention residual in predictor layer 3 yielded
  1685. The released history first differed at book 5. These reversals
  do not isolate a faulty layer.
- **Intact ending.** At frame 0, book 11, substituting the first
  predictor attention residual changed 248 → 903. The next MLP
  restored 248. Further changes ended at 1247. This sensitivity also
  occurred without a missing ending.

**Keep the exceptions.** Fresh Metal prefill and incremental frame 1
agreed on both primary draws on all six histories. Fresh MLX prefill
changed one crossed primary choice on the Mandarin Metal history with
the Metal draw. On the same forced prefixes, fresh MLX predictor
evaluation at the affected positions also differed from cached MLX.
On the Metal histories the fresh choices were 315 and 1699 with the
Metal draw. A fresh prefix changes the operation shapes as well as
cache use. This alone cannot diagnose cache corruption.

The independent FP16-rounded calculation recovered every original
Metal choice. On the forced released Korean passage 4 history it
missed frame 1, book 10 with the Metal draw (1191 versus 1185, CPU
boundary distance `0.0000119`). Retain that miss separately from
[frame 537](#3-native-sampling-and-precision) and the [Mandarin
frame 11 intervention](#mandarin-frame-11-intervention). The opening
frames alone cannot establish perceptual parity or clear a warning.
The [separate stop replay](#same-korean-stop-on-both-engines) covers query 322.

Private run `paired-prefix-dec21-01` on `2d612f39` binds 133 files
(inventory SHA-256 prefix `fff34b01a395be68`). The optimized reference
test ran as `mac-core-20261221-021754-WsgG9Jr0` in an isolated export.
The diagnostic stored real predictor scores separately from the forced
sampling inputs. The natural Metal replay matched the forced score rows
on the original path. MLX captures `lp01` and `fp02` used the tagged
CLI. A launcher name collision stopped `fp01` before model invocation.
The six CLI calls took about 187 seconds combined, excluding builds.
Local Xcode 27.3 differs from the 27.2 pin. No release receipt changed.

#### Exchanging earlier audio groups

**Decision on December 21.** Close the two comparisons and the Korean
cutoff check. Keep the production sampler, predictor and stop policy.
Neither case identified an incorrect operation that explains the lost
speech or slow delivery. No product samples changed. No candidate
advanced to a correction or wider validation.

Both engines first reproduced their own original choices. For each row
below we then supplied the same earlier groups to both engines, rebuilt
each cache incrementally and used the original Metal random values for
every subsequent frame and codebook. From the handoff each engine chose
and fed back its own codes. We reused the natural Metal control when it
already supplied that path. Frame numbers start at zero.

**Mandarin.** We estimated text progress with the existing five-head
attention measure. Both engines missed the [frame 40 check](#reading-delays)
with the slow opening. With the released opening they reached the first
quarter at the same time. The later choices affected how long the delay
lasted. The two openings bundle earlier differences in scores and draws.
This comparison cannot assign the delay to one of those differences.

| First 11 groups, frames 0–10 | First quarter with Metal | First quarter with MLX |
| --- | ---: | ---: |
| Metal, original draws | Frame 69 (5.52 s) | Frame 46 (3.68 s) |
| Released MLX, original draws | Frame 19 (1.52 s) | Frame 19 (1.52 s) |

The original MLX control with its own later draws crossed at frame 18.
We kept 72 groups to confirm a three-frame visit beginning as late as
frame 69. On the slow opening the first new primary differed at frame 11.
Both filters picked the same code on each fixed score row. Changing
that choice alone had already left [two slow readings](#mandarin-frame-11-intervention).
The separate waveform warning remains open.

**Korean passage 4, second seed.** At the failing path’s estimated
entry into sentence four we used frames
0–214 from Metal and from [MLX running on the same Metal draws](#korean-random-draw-crossover).
Only Metal continuing its own earlier groups stopped at query 322.
With the same failing prefix, MLX reached sentence five before that
query. With the other prefix, Metal also reached sentence five.

| First 215 groups | Engine continuing | Sentence five entry | Filtered stop probability at 322 | Decision |
| --- | --- | ---: | ---: | --- |
| Metal | Metal | None | 94.53% | Stop |
| Metal | MLX | 309 | 0.00061% | Continue |
| MLX | Metal | 298 | 0% | Continue |
| MLX | MLX | 280 | 0% | Continue |

The original MLX control with its own draws entered sentence five at
291. The repetition masks matched the supplied primary codes. Cache
offsets and expected text rows agreed with the layout, including the
text end marker at 278 and first pad at 279. The intact passage 1 control
matched its original codes through 258 groups and the next decision,
including its transition at 256–257. These checks cover the replay
inputs. They do not independently observe every fused production input.

**Would changing the top-50 rule fix Korean?** On the failing prefix
the first split was frame 215, residual book 6. The two engines agreed
on the primary and five preceding residuals. MLX had 47 scores above
the cutoff and ten tied there. Keeping three ties chose code 669.
Keeping all ten on that same score row chose 693. Metal already chose
693 on its own scores, with a unique 50th entry.

We therefore tested the proposed rule on the entire original Metal
path. Exposing the residual scores preserved all groups, primary scores
and the terminal decision. **MLX 0.32.3 filtering and inverse cumulative
sampling on the saved Metal scores and draws reproduced all 323 primary
and 4,830 residual choices.** The only tie across rank 50 was at frame
11, book 6. Either way of retaining exactly 50 selected the same code.
Changing the cutoff alone cannot recover the missing words on this path.

**Scope and evidence.** The existing five-head measure estimates text
progress from a common dense FP32 replay. One and nine heads agreed on
which paths missed the Mandarin check and the Korean sentence visit.
For the three Korean paths that chose to continue at query 322, we
recorded that decision and went no further. No new audio was rendered.
These comparisons cannot establish pronunciation, complete
readings, identity, failure rates or parity. Preserve the original
[omissions](#first-missing-words-against-shipped-321) and earlier QC outcomes.

Private run `prefix-transfer-dec21-01` at `87a04d54` binds 210 files
(inventory SHA-256 prefix `ff75b98a1448dd93`). Six optimized native
tests passed. The three original controls reproduced 10,432 codes per
engine. The tagged MLX observer matched the compiled choices and embedding
sums on all 988 freely computed groups. Its per-pass scores remain observer
measurements. The first input check stopped on different tokenizer JSON
serialization. Parsed contents, canonical digests and token IDs matched.
The first cutoff analysis stopped on a local name collision. The corrected
calculation reused the same capture. Xcode 27.3 differs from the 27.2 pin.

## What the executable comparison found

The controls were the verified 3.2.1 Mac CLI payload from the signed
installer (`1d0cd995`) and the optimized development CLI at `28ee034a`
(4.0.0 build 37). Both used the same verified hybrid weights, requests,
speaker or design instructions, language hints and numeric seeds.
The CLI exercises the shared engine. These measurements do not qualify
SwiftUI, iPhone execution or signed 4.0 artifacts.

| Comparison | Released MLX | Metal 4 |
| --- | ---: | ---: |
| Original regular requests passing language and accuracy criteria | 22/22 | 22/22 |
| Both transcripts exact on those requests | 17/22 | 16/22 |
| New draws delivered | 28/28 | 28/28 |
| Both transcripts exact on new draws | 23/28 | 17/28 |
| New word edits per 352 words, Qwen3-ASR / Whisper | 0 / 2 | 5 / 6 |
| New character edits per 392 characters, Qwen3-ASR / Whisper | 0 / 7 | 3 / 11 |
| New takes with a Fast QC warning | 4 | 2 |

The first comparison covered all ten languages and excluded the separate
wrong-hint control. Both strict offline gates returned **4, NOT_ASSESSED**.
Each lacked 78 of 154 required decisions. Passing the language thresholds
does not certify perceived quality. On the new draws Fast QC warned less
often while recognition got worse. Those measures cover different risks.

The second comparison selected seven previously examined requests. It
fixed four additional seeds per request before either arm ran. Each seed
was the unsigned big-endian first four bytes of SHA-256 of
`desktop-contrast-v1/{cellID}/{i}`, for indices 0 through 3. Both CLIs
ran once per input. There were no replacements. Each file received two
recognition and two pitch analyses. Seven pairs lost exact agreement,
one gained it. The sample represents **seven texts**, with repeated
draws and shared voices. Keep it separate from the original set and
from reserved confirmation data. These are diagnostic scores only.

| Repeated request | Both exact, MLX → Metal | What recurred |
| --- | ---: | --- |
| German Built-in | 3/4 → 2/4 | The same two adjacent words again became one in both transcripts on one Metal draw. Character edits differed between recognizers. The earlier Auto case already had errors on both products. |
| Mandarin Built-in | 4/4 → 3/4 | Both recognizers changed the same two characters in the slow take. The original waveform warning did not recur on these four draws. |
| Spanish Built-in | 4/4 → 3/4 | One shared single-character change at a different word from the original Qwen-only disagreement. |
| Japanese Built-in | 0/4 → 0/4 | Whisper diverged on all eight. Qwen was exact on four MLX and three Metal takes. The severe stress case used another script. |
| English Design | 4/4 → 4/4 | No Fast QC warning on either arm. The earlier offline rate flag needs its own measurement. |
| Korean Built-in | 4/4 → 3/4 | One Whisper disagreement on Metal. The short request does not test project endings. |
| Italian Built-in | 4/4 → 2/4 | Both recognizers dropped the same single-character word twice on Metal. Qwen had already dropped it on the original MLX take. |

Pitch span narrowed on 15/22 original pairs, with a median paired change
of −1.81 semitones. On the follow-up it narrowed on 10/28, with a median
change of +0.78. The selections differ. Neither supports a general
prosody adjustment. A shared transcription difference increases the
priority of an acoustic check. Even agreement can reflect a shared
[recognition error](https://arxiv.org/abs/2610.31470). No listener
judgment or general accent, pronunciation or naturalness claim follows.

## Which implementation changes can affect a reading

The [Qwen report](https://arxiv.org/abs/2601.15621) and
[model implementation](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py)
explain why small differences can propagate. Each 80 ms group begins
with a Talker choice. Fifteen additional predictions describe acoustic
detail. Embeddings from **all 16** codes feed back into the next step.
The waveform decoder receives completed groups and cannot determine how
many the Talker produces.

| Stage | 3.2.1 at `v3.2.1` | 4.0 at `28ee034a` | Implication |
| --- | --- | --- | --- |
| Execution | Swift MLX arrays, lazy graph evaluation, compiled predictor frame | Dedicated serial actor, mapped weights, ahead-of-time Metal kernels and explicit caches | Same 28-layer Talker and five-layer predictor with 15 ordered passes. Numerical precision and reduction order can differ. |
| Prompt | Full text for ordinary Built-in and Design, trailing text for long sections, separate Base conditioning | Same policy in the bridge and prompt assembler | Rebuilt token digests agree on the 27 retained Japanese/Korean histories and all four new Mandarin traces. Other text and Clone remain separate. |
| Sampling | One request-local MLX state split for the Talker and then each of 15 predictor draws. Exact top 50 by partition. | Separate Philox streams indexed by frame and book. All ties at the 50th score survive. | Matching seeds leave the draws unsynchronized. No tie at the Talker cutoff in 11,236 retained Metal positions. |
| Decoding | Continuous Mimi state, full attention by default | Full attention, derived FP16 matrices with FP32 auxiliaries, 1,920 samples per group | Test the same codes before attributing a waveform difference to the decoder. |
| Publication | Limiting, marking and Fast QC | Same slew threshold and warning logic | Inspect raw audio, limited audio and marked output separately. Count constrained samples separately from groups and audible defects. |

Compare the tagged `Qwen3TTS.swift` generation loop, `Qwen3TTSSampling.swift`,
`Qwen3TTSCodePredictorCompiled.swift` and `Qwen3TTSSpeechTokenizer.swift`
under `Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS` with
the [bridge](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift),
[Talker](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift),
[sampling kernels](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal)
and [output adapter](../../Sources/QwenVoiceCore/GenerationOutputAdapter.swift).
The [official wrapper](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py)
distinguishes text conditioning from audio streaming. Both product
paths use temperature 0.9, top-k 50, top-p 1, min-p 0 and a Talker-only
repetition penalty of 1.05. Compare the [published generation settings](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/blob/fde9314ef0a9146d0ef5f991f1de868e3d78fabe/generation_config.json)
separately from Vocello's two-group minimum and 2,048-group limit.

## Where identical scores first diverge

The 3.2.1 lock pins mlx-swift 0.32.3. Follow its
[state split](https://github.com/ml-explore/mlx-swift/blob/19601207e9a0de51e03ee6ec0c3c5f3784275075/Source/MLX/State.swift#L51-L57)
into its [exact MLX submodule](https://github.com/ml-explore/mlx/blob/1f8e74e3f12f31365464a6867c6579f0e9b29d85/mlx/random.cpp#L391-L431).
The `[1, V]` shape selects [inverse cumulative sampling](https://github.com/ml-explore/mlx/pull/4177).
The Gumbel fallback in that file does not run for these draws. The
offline MLX 0.32.3 runtime and a separate cumulative calculation each
matched 32/32 tokens in the tagged `testSeededSamplerGoldenTokens`.
A Gumbel comparison matched only 1/32.

1. On identical first logits from 27 retained Metal histories, both
   samplers chose the recorded first Talker code every time. These
   distributions were nearly deterministic. A first-code check alone
   has little power here.
2. On the four new Mandarin histories and two slow Japanese histories,
   recompute the first group's predictor logits on CPU with FP16-rounded
   keys and values. The Metal draw calculation reproduced all 96 codes.
   Feeding those same scores to the MLX sampler first differed on
   residual book 14 in three Mandarin cases and books 11 and 15 in
   Japanese. The fourth Mandarin group stayed identical. Book 0 is the
   Talker. This is a controlled substitution on Metal histories. We
   have no trace of those internal scores from the released executable.
3. Replace only that first differing residual and hold every other
   input code fixed. Relative to the unmodified CPU calculation,
   later Talker draws changed 1, 1, 0 and 0 times on the Mandarin
   histories and 6 and 7 times in Japanese. No stop changed. Some
   ordinary draws diverged as early as the slow one. This demonstrates
   feedback sensitivity without establishing which path sounds better.

The independent CPU calculation with rounded caches missed one recorded
Talker choice at zero-based step 11 on the slow Mandarin take and one
at 229 on the second slow Japanese take. Keep both discrepancies visible.
For Mandarin, both CPU cache precisions missed step 11. The recorded
code was still in support and the rounded-cache draw lay about 0.0000055
from its probability interval. The first capture lacked native
Mandarin logits beyond step zero. See the [native follow-up](#1-mandarin-frame-11). Do not infer a free-running
CPU outcome or a precision fix from these held histories.

## Why the Mandarin take ran long

All four optimized native traces reproduced their marked CLI PCM exactly.
The decoder replay matched the raw floats on all four. Recorded and
teacher-forced end-of-speech probabilities differed by less than 0.000001.
The slow take produced 404 groups, exactly 32.32 seconds at 12.5 groups
per second. The file contains the time the model generated.

| Measure | MLX, paired take | Metal, slow take | Metal, three other draws |
| --- | ---: | ---: | ---: |
| Duration | 6.56 s | 32.32 s | 6.96–10.40 s |
| Whisper end of unit 13 of 25 | 3.52 s | 16.38 s | 3.56–5.16 s |
| Whisper end of last unit | 6.40 s | 32.14 s | 6.80–10.12 s |
| Total 10 ms windows below −55 dBFS RMS | 1.17 s | 14.81 s | 0.89–2.17 s |
| Longest contiguous run below that threshold | 0.52 s | 1.50 s | 0.27–0.66 s |
| Five-head estimate of reaching 90% of text | unavailable | 25.52 s | 5.68–8.08 s |

Whisper aligned 25 units on each take. These are recognizer timings,
not manual word boundaries. Across the four draws the median duration
was 6.32 s on MLX and 9.32 s on Metal. On the slow pair 13.64 of the
25.76 extra seconds fall below the chosen threshold. The remaining
12.12 seconds are above it. Neither trimming the end nor deleting
silence can account for the whole difference.

The native probability of stopping never exceeded 0.056% before the
final decision, when it reached 99.994%. The independent CPU estimate
of when attention reached the last tenth of the text was late with
one, five or nine heads. The five-head method was selected on Japanese
controls. Its use here is exploratory. The [attention method](qwen3-tts-guide.md#where-the-model-attends-as-speech-progresses)
cannot tell whether a syllable was pronounced correctly. Its agreement
with the audio timing supports slow progress before the end. An early
cutoff would put the end of the requested speech at risk.

## Why the original Mandarin take warned

The original case was a **different draw**. Both transcripts were exact.
MLX had zero constrained samples and Metal had 127 in 15 groups across
218,880 samples. None of the groups began at low energy. The adapter
counts slew corrections. Calling this 127 audible clicks would overstate
the evidence.

Hold the same 114 groups of 16 codes fixed, before limiting or marking.
Run the same 0.42 slew test on each reconstructed waveform.

| Decoder path | Constrained samples | Groups | Positions shared with production |
| --- | ---: | ---: | ---: |
| Production Metal with derived FP16 matrices | 127 | 15 | 127 |
| Metal with FP32 matrices | 127 | 15 | 127 |
| Independent CPU FP32, full history | 127 | 15 | 127 |
| Independent CPU FP32, 72-group context | 124 | 16 | 121 |

Peak sample disagreement between CPU and Metal FP32 was 0.00000316.
The separate 80-group control reproduced all six constrained positions
in one group on all four paths. The four new Mandarin Metal draws
had 10, 4, 2 and 10 constrained samples, compared with 14, 1, 22
and 20 on MLX. The slowest take therefore does not require sharp peaks.

The codes and the common decoder computation suffice to reproduce the
original warning. GPU-only rounding, AudioSeal and file writing are
unnecessary to produce it. The earlier [level-matched comparison](voice-controls.md#revisit-the-retained-mandarin-warnings)
found that local level explained 2.30 dB of the mean 2.81 dB excess
on 14 matched centers. Four still exceeded the limit after matching,
and 22 centers had no match. Natural consonants remain plausible.
The [upstream decoder](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py)
also has chunking options. The 72-group calculation changes the
attention window alone. It cannot reproduce every upstream chunking
choice. Reports of [chunk loss](https://github.com/QwenLM/Qwen3-TTS/issues/223)
or [40 ms periodic structure](https://github.com/QwenLM/Qwen3-TTS/issues/386)
do not explain these matched positions or the verified frame counts.

## Which other findings survive comparison

- **Japanese** — Both recognizers reached at least 50% error on two
  Metal stress draws of one text, versus neither MLX draw. Mean
  duration rose from 14.92 to 27.68 seconds. Neither engine had a
  severe outcome in eight further pairs on that text. Among 46 pairs
  on 23 other texts there was one severe MLX outcome and none on
  Metal. [Earlier replay](qwen3-tts-guide.md#why-a-different-stop-rule-is-risky)
  found delayed progress and weak support for an earlier stop. Keep
  these failure cases without generalizing to all Japanese speech.
- **Korean** — A shared long project worsened by 4.94 percentage
  points on both recognizers and another request was refused by both
  versions. The apparent 8.98-second gap includes low-level audio.
  Across 16 paired projects MLX delivered 10 and Metal 11. On 162
  common sentences alerts decreased from 12 to five, with three
  affected projects on each arm. [Late text sensitivity](voice-controls.md#compare-korean-section-endings)
  is the open risk. Forcing earlier stops could lose more words.
- **Clone** — On four paired French same-language cases mean reference
  cosine rose from 0.715 to 0.737. On four cross-language cases it
  fell from 0.717 to 0.700, with a worst single loss of 0.146. Each
  version had three severe cross-language readings and none in the
  same-language set. Ranking first among three references is weak
  evidence for identity. The first comparison lacked paired ending windows.
  See the [two-verifier follow-up](#5-french-clone-identity).
  Preserve [reference trimming, fading and conditioning](qwen3-tts-guide.md#81-the-clone-prompt).
  [Independent Qwen conditioning research](https://arxiv.org/abs/2610.23678)
  supports separating identity, rhythm and transcript accuracy.

## Six follow-up checks

The desktop follow-up used the same production sources as `28ee034a`.
Only tests, offline analysis and documentation changed. The first discrepancy now has
a numerical explanation. The [later intervention](#mandarin-frame-11-intervention) tests its
effect on the rest of the reading.

### 1. Mandarin frame 11

The [native test](../../Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift)
at `982cc6b1` admits one controlled Mandarin session with a single
text and speaker, four distinct seeds, streaming enabled and long-form
disabled. The private fixture adapter verified the planned draws,
model inputs, trace hashes and original PCM. This exercised the native
test directly. The ordinary reference command still uses its registered
history sets.

Replaying native FP16 cache scores with an independent CPU sampler
recovered **728/728 Talker choices** including all four stops.
No Talker tie straddled the top-50 cutoff. Changing the native
Talker cache to FP32 while forcing the same past changed just one
choice, at zero-based frame 11 of the slow take.

| Score source at frame 11 | Signed distance of the same draw to the recorded interval |
| --- | ---: |
| Native FP16 cache | +0.00000254 inside |
| Native FP32 cache | −0.00002142 outside |
| Dense CPU with rounded cache | −0.00000545 outside |
| Dense CPU FP32 | −0.00001886 outside |

The native choice ranked 33rd with probability 0.00000662. The two
native distributions had identical support and total variation 0.000469.
A small shift in earlier cumulative mass moved that narrow interval
past the draw. The independent CPU arithmetic did not reproduce the
native scores exactly, even with rounded cache values. This explains
the failed replay. None of these comparisons lets subsequent speech
evolve from the alternative code. They cannot establish that this
decision caused a stall or that a precision change would prevent it.

### 2. Arithmetic and sampling

The separate native predictor control reproduced **10,860/10,860
residual choices**. With each previous speech group held fixed, using
FP32 for the Talker cache alone changed 68/724 groups, for the
predictor cache alone 127/724 and for both 138/724. Within a group,
one different residual can change later books. This is a different
test from changing Talker draws or fixing each book individually.

On the same four recorded prefixes, switching to the tagged MLX
sampling procedure on **the same native scores** changed 284/728 Talker
choices. The first differences occurred at frames 1, 2, 2 and 4.
All four stopping positions survived. A matching numeric seed controls
reproducibility within each engine and does not synchronize the draws.

A second comparison ran the installed MLX Audio implementation on
the same hybrid weights. This is a proxy for arithmetic. The signed
3.2.1 executable supplies actual audio but exposes no matching per-step
scores. The tagged sampler's golden cases validate the draw procedure
only. With each sampling policy held constant, the results were as
follows.

| Compared with native FP16 cache scores | Different Talker choices with Metal draws | With MLX draws | Mean total variation under Metal policy | Positions tied across cutoff |
| --- | ---: | ---: | ---: | ---: |
| MLX Audio BF16 | 19/728 | 19/728 | 0.01175 | 189 |
| MLX Audio FP32 | 1/728 | 1/728 | 0.000265 | 0 |

The predictor comparison held the earlier books fixed for the first
25 groups per take. Under Metal draws, the BF16 and FP32 proxies
differed from the recorded
residual codes at 343 and 44 of 1,500 positions respectively. Switching
sampling policies on each proxy's own scores changed 1,300 and 1,308
choices. BF16 had 1,129 ties across the cutoff and FP32 had none.
Counting changed codes cannot measure perceptual quality. Keep the
[safe math settings](https://developer.apple.com/documentation/metal/mtlmathmode/fast),
cache precision, seed policy and stopping rule unchanged.

### 3. Reading progress and consonants

The [offline progress report](../../scripts/qwen3_reading.py) at
`75b96715` requires three consecutive frames inside a sentence to
count entry. Crossing a threshold alone can skip text. The following
five-head observations come from 18 verified histories. One- and
nine-head results are retained as sensitivity checks.

- **Mandarin.** The slow reading reached 25% at 5.52 s versus
  1.76–2.00 s for the other three. It reached 75% at 19.60 s versus
  4.56–6.88 s. The lag was already measurable early in the reading.
- **Japanese.** One slow draw reached 25% at frame 32, before most
  controls, then reached 90% at frame 247. The second reached those
  marks at frames 57 and 215. Eight other draws on the same text
  reached 90% at frames 120–152. A fixed early timeout would miss
  the first pattern. Frame 11 was also the least likely choice on
  one ordinary Japanese draw.
- **Korean.** Neither flagged history reached 90%. One lacked
  sustained entry to sentence nine, the other to sentences eight
  and nine. Two controls on a different text entered all nine.
  The first flagged history still has a draw discrepancy at frame
  537, so its stop interpretation remains withheld. Attention cannot
  establish whether words were spoken.

For the four previously level-matched peaks still above 0.42, we
searched 12 independent unwarned recordings for intact loud unvoiced
windows on different texts. Matching required local RMS within 3 dB,
high-band fraction within 0.10 and the same sibilant classification. Three had matches,
two across speakers. At matched level their maximum adjacent-sample
steps were 0.518 vs 0.409, 0.438 vs 0.357 and 0.644 vs 0.354. The
fourth lacked a match. No local impulse, burst or gap detector fired
at those four centers across the replay stages. The excess persists
and audibility remains unresolved. Keep both original Fast QC warnings
and the limiter. These checks do not cover the earlier 22 unmatched
centers.

### 4. Repeated word discrepancies

Two phone recognizers and reference pronunciations covered 30
recordings across German, Italian and Spanish, five paired seeds per
language including the original. Both German cases where the word
recognizers merged two words retained all eight aligned phone slots.
Both phone alignments favored the full span over deleting it on all
ten German recordings. Some sounds differed. A whole-span deletion
looks unlikely.

In both flagged Italian Metal takes, the expected single phone aligned
on both paths. The two paths disagreed on whether omitting it improved
overall alignment cost. They also split on controls with exact word
recognition. One recognizer dropped the same word on the original MLX
take. Treat pronunciation as unresolved. Preserve the text and the
reported errors.

### 5. French Clone identity

We checked both target profiles against a three-reference gallery using
ReDimNet and WeSpeaker, on each full take and separate first and last
1.5 s windows. Each target ranked first against both alternatives.
Absolute similarity still fell on the cross-language endings.

| Mean reference cosine, 3.2.1 → candidate | ReDimNet whole | WeSpeaker whole | ReDimNet end | WeSpeaker end |
| --- | ---: | ---: | ---: | ---: |
| Same language, four pairs | 0.715 → 0.737 | 0.764 → 0.776 | 0.603 → 0.581 | 0.727 → 0.699 |
| Cross-language, four pairs | 0.717 → 0.700 | 0.722 → 0.661 | 0.573 → 0.496 | 0.597 → 0.472 |

Both verifiers declined on **all four cross-language endings**. On the
largest whole-take loss, ReDimNet fell from 0.748 to 0.602 and
WeSpeaker from 0.693 to 0.534. Their ending scores fell from 0.638 to
0.489 and 0.544 to 0.369. Short windows can contain different speech
sounds, pauses or amounts of voiced audio. These scores justify
a follow-up with aligned voiced spans. They cannot prove a perceptible
speaker change or rule out a recurrence of earlier Clone problems.

The conclusion depends partly on the window boundary. Moving the
last 1.5 s to end at the last three consecutive 10 ms windows at or
above −40 dBFS gave cross-language means of 0.580 → 0.546 for
ReDimNet and 0.606 → 0.532 for WeSpeaker. Three and four pairs
respectively declined. Each target still ranked first. No pair met
the stricter word-alignment rule requiring a shared reference ending
of at least 1.5 s, agreement from both recognizers on both versions
and a consistent word-time transcript. Keep that comparison missing.
The severe readings on both versions complicate identity attribution.

### 6. Fresh ten-language comparison

The optimized CLI at `75b96715` and the verified signed 3.2.1 payload
each had 50 planned slots for 30 distinct calibration texts. None of
the texts overlapped the preceding 28-draw comparison. Each language
had a rotating Built-in voice, two opposing Design pitch instructions
and two same-language Clone paths using one synthetic target profile.
The same Korean transcript-backed reference was ineligible for both
versions. All 49 other requests per version produced audio, ended
normally and reported the requested model language. Texts, routes,
seed and reference digests were paired. No rerolls or substitutions.

**Both word and character accuracy moved in the wrong direction on
this panel.** The table counts exact matches by both Qwen3-ASR and
Whisper. The [v4 language metric](../../scripts/lib/language_metrics.py)
allows word-boundary differences and uses character errors for Chinese,
Japanese and Korean. The [voice diagnostic](../../scripts/qc/voice_measure.py)
uses its own [unit comparison](../../scripts/qc/text_coverage.py). Both
methods lost seven previously exact pairs and gained one. A severe
result requires at least 50% errors from each recognizer.

| Paired requests | Count | Both exact, v4, 3.2.1 → Metal | Both exact, voice diagnostic | Severe |
| --- | ---: | ---: | ---: | ---: |
| Built-in | 10 | 8 → 5 | 6 → 3 | 0 → 1 |
| Design | 20 | 13 → 10 | 13 → 10 | 0 → 0 |
| Clone, audio only | 10 | 9 → 9 | 8 → 8 | 1 → 1 |
| Clone, transcript-backed | 9 | 8 → 8 | 7 → 7 | 0 → 0 |
| Total | 49 | 38 → 32 | 34 → 28 | 1 → 2 |

| Language | Pairs | Both exact, v4, 3.2.1 → Metal | Main observation |
| --- | ---: | ---: | --- |
| Chinese | 5 | 2 → 2 | All five candidate readings were shorter. Neither original warning recurred here. |
| English | 5 | 5 → 4 | One recognizer changed a Built-in word. |
| French | 5 | 5 → 4 | One recognizer changed a Built-in word. |
| German | 5 | 4 → 2 | New severe Built-in case. Both Design draws lost exact agreement on one recognizer. |
| Italian | 5 | 3 → 3 | No change in exact count. |
| Japanese | 5 | 2 → 0 | Built-in and lower-pitch Design lost exact agreement. Both engines struggled with audio-only Clone. |
| Korean | 4 | 4 → 4 | Three new candidate Fast QC warnings. Transcript-backed Clone missing. |
| Portuguese | 5 | 4 → 5 | Lower-pitch Design became exact on both recognizers. |
| Russian | 5 | 4 → 4 | No change in exact count. |
| Spanish | 5 | 5 → 4 | Both recognizers omitted the same unit on higher-pitch Design. |

- **Error magnitude.** Across 370 expected words, v4 edits increased
  from 8 to 15 on Qwen and 5 to 14 on Whisper. Across 366 expected
  characters the counts rose from 30 to 41 and 43 to 56. Much of the
  increase came from two requests. The new German Built-in case went
  from 1/10 errors on each recognizer to 5/10 and 10/10. They split on
  language and the phone error rates moved in opposite directions.
  This is a separate text from the earlier German merge. Japanese
  audio-only Clone went from 24 and 31 edits to 32 and 38 on 23
  characters. Insertions can push edit rates above 100%. Both phone
  recognizers also had high errors on both versions. The paired
  transcript-backed readings had only one or two character edits each.
- **Delivery.** The high-pitch instruction produced higher measured
  pitch in all jointly exact Design pairs with supported pitch tracks,
  five languages on MLX and four on Metal. Only English, French and
  Korean qualified on both. In these three the pitch separation
  narrowed. This does not establish prompt quality in other languages.
  Korean Design grew from 7.84 to 14.08 s and 7.04 to 11.28 s despite
  exact recognition. Time below −55 dBFS grew from 0.70 to 6.37 s
  on the first and fell from 2.40 to 1.73 s on the second. A global
  silence trim would fail to address both patterns.
- **Identity.** On 19 same-language Clone pairs mean ReDimNet
  similarity rose from 0.696 to 0.712. Seven individual pairs fell,
  including audio-only Chinese by 0.085 and Korean by 0.074.
  The severe Japanese case gained 0.156 in similarity while producing
  more character edits. Passing a speaker check cannot clear the text.
- **Decision.** Fast QC warnings fell from 11 to six. The two offline
  reports completed without runner errors. Both strict `voice-matrix`
  gates returned **4, NOT_ASSESSED** because these controls do not
  qualify release coverage. They cannot establish naturalness, accent
  accuracy or emotion adherence. The draws share texts, profiles and
  seeds. They do not estimate a population failure rate.

## Controlled follow-up on five open cases

These are targeted development checks. Keep the original failures.
The additional CLI pairs used the verified signed 3.2.1 payload and
optimized builds with unchanged production sources. The request set
and new seeds were fixed before scoring. German, Japanese and Korean CLI
pairs used `0d9a033c`. The Mandarin test harness was added in `dcdfdfa5`.
Exact and severe below use the same two recognizers and v4 language
metric as the preceding panel. Each row is a small selected sample.

### German Built-in

The severe result did **not** recur on any of four new paired seeds
with the same speaker and text. All four Metal takes were exact on
both recognizers. Two of the four MLX takes were exact. Both
recognizers identified German on all eight. Including the original
draw gives four exact and one severe outcome on Metal versus two
exact and zero severe outcomes on MLX.

Changing only the speaker to a second Built-in voice on the first two
new seeds produced two severe MLX readings. Metal produced one exact
reading and one with split language identification. The first speaker
was exact on both engines at those same two seeds. This rules out a
reproducible failure of the text on every Metal draw. It does not
explain the original severe result or justify replacing the voice.
Keep this text separate from the earlier word-boundary case.

### Japanese Clone

The audio and transcript routes shared the same synthetic reference,
target, language hint and numeric seed. Three new paired seeds plus
the original yielded the following results.

| Route | Severe MLX | Severe Metal | Median reference cosine, MLX → Metal |
| --- | ---: | ---: | ---: |
| Audio only | 2/4 | 2/4 | 0.788 → 0.765 |
| Transcript-backed | 0/4 | 0/4 | 0.808 → 0.804 |

The same two seeds produced severe outcomes on both engines. On the
new severe pair, both phone error rates exceeded 60% on both versions.
Providing the transcript held both recognition error rates below 9%
on every draw. Only one of those eight transcript-backed readings was
exact on both recognizers. The two recognizers agreed on 15 six-unit
phrases unique to the reference. None appeared in both transcripts of
a target output. This weakens the case for literal reference copying
and leaves shorter or poorly recognized carryover unresolved.

The useful intervention here is the existing transcript-backed route
when the correct reference text is available. Keep explicit audio-only
selection and its original results. Do not fabricate missing transcripts
or switch routes silently. Other voices and passages still need checks.

### Mandarin frame 11 intervention

**One Talker choice changed the later timing and recognized words in
this recording.** Both alternatives ended sooner and removed the two
shared character errors. Both still had abnormal pauses.

We selected every distinct alternate speech code predicted at step 11
by the earlier CPU and native FP32 comparisons. A new
[test-only replay](../../Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift)
first reproduced all 404 original groups, the original chunk boundaries
and stop through the experimental loop. The regular synthesis matched
the saved CLI marked PCM. The original request seed remained unchanged.
A separate draw key forced the chosen Talker code at that step alone.
Every earlier group was identical. The predictor and all later Talker
draws kept the original random streams. After the change all 15 residual
books and subsequent speech could evolve freely.

| Outcome | Original | Code from rounded-cache CPU | Code from native FP32 and dense FP32 |
| --- | ---: | ---: | ---: |
| Speech groups before EOS | 404 | 218 | 277 |
| Duration | 32.32 s | 17.44 s | 22.16 s |
| Total time below −55 dBFS in 10 ms windows | 14.81 s | 6.99 s | 9.14 s |
| Whisper middle unit end | 16.38 s | 9.30 s | 11.02 s |
| Whisper final unit end | 32.14 s | 17.28 s | 21.96 s |
| Character edits per 27 expected, Qwen / Whisper | 2 / 2 | 0 / 0 | 0 / 0 |
| Whole recording cosine to the original, ReDimNet | 1.000 | 0.857 | 0.889 |
| Fast QC | Passed | Slow rate and excess pauses | Slow rate and 1,267 ms dropout |

The marked original passed Fast QC despite the slowdown and two errors.
Fast QC and the offline −55 dBFS measure use different silence criteria.
The diagnostic controls support a causal effect **on this one fixed
history**. They do not identify an engine-wide reason for the failure.
Both alternatives are still far longer than the released 6.56 s
reading. Changing an entire cache to FP32 could also alter earlier
residual codes. This test changes only the choice at frame 11. Do not
promote either intervention, replace the seed or relax Fast QC.

### Korean Design pacing

Two new seeds per instruction plus the original give three pairs per
pitch instruction on one text. Five of six Metal and all six MLX
readings were exact. One Metal reading had one edit on one recognizer.
The original 14.08 s low-pitch result did not repeat on the two new
Metal seeds. The high-pitch instruction was longer on Metal in all
three comparisons.

| Median over three seeds, 3.2.1 → Metal | Total duration | Below −55 dBFS | Remaining time |
| --- | ---: | ---: | ---: |
| Lower pitch | 7.84 → 8.32 s | 2.48 → 4.16 s | 4.28 → 4.16 s |
| Higher pitch | 7.04 → 9.84 s | 1.56 → 2.35 s | 4.80 → 7.49 s |

Each column uses its own median. Above-threshold time can include
noise and breaths. These short controls do not qualify long-form
endings. The two new seed pairs included one released dropout warning
and two candidate cadence warnings. One of those candidate takes
also had a click warning with 400 constrained samples in eight groups.
No clipping or low-energy click groups were reported. The [pre-limiter replay](#where-the-waveform-warnings-arise)
below isolates the warning from the cadence measurements.

### French Clone endings on independent targets

The new CLI comparison covered all eight French reuse rows of the
synthetic calibration panel at `dcdfdfa5`. Each of two profiles
contributed a target passage with one fixed new seed. Each passage
used French and English references, with and without their transcripts.
The same reference recording was used for each route pair. The
reference language contrast also changes the recording and script.

Both recognizers were exact on six of eight recordings per engine.
The two cross-language transcript-backed requests were the exceptions
on both versions. No pair met the dual severe definition. No Fast QC
warnings occurred. Each take scored closer to the intended reference
than either reference from the other profile on both speaker models.
The eight pairs share two profiles and two texts.

| Mean cross-language similarity, four pairs | 3.2.1 | Metal 4 | Lower on Metal |
| --- | ---: | ---: | ---: |
| ReDimNet, whole | 0.638 | 0.641 | 2/4 |
| WeSpeaker, whole | 0.649 | 0.667 | 2/4 |
| ReDimNet, last 1.5 s ending at activity | 0.625 | 0.597 | 3/4 |
| WeSpeaker, last 1.5 s ending at activity | 0.655 | 0.639 | 3/4 |

The ending window used the same three consecutive 10 ms windows at
or above −40 dBFS as the earlier sensitivity check. Only three pairs
qualified for a comparison on identical final words. The sole
cross-language pair with that support covered the same four words for
at least 1.5 s on each side. ReDimNet went from 0.589 to 0.623 and
WeSpeaker from 0.628 to 0.571. Their disagreement leaves perceptual
drift unresolved. Do not extrapolate the improved Japanese reading
with a transcript into a general Clone policy.

The four CLI studies generated 48 files plus a native control and two
experimental continuations. All nine offline runs completed with
current scoring identities, zero runner failures and gate exit **4,
NOT_ASSESSED**. The control lane's detected-defect result cannot clear
release coverage. No human listening occurred. Keep RF-57 and the
self-test noise floor as prerequisites for production sample changes.

## Reading progress and pre-limiter waveforms

**Keep the release hold and all original warnings.** These are offline
development observations on selected synthetic recordings. No change to
sampling, stopping, limiting, marking or Fast QC. The experiments do not
measure audibility. See the [reading procedure](testing-runbook.md#compare-reading-progress-to-stopping-decisions)
and [waveform procedure](testing-runbook.md#trace-a-warning-before-limiting).

### Reading delays

At `cfcb2dea` the detector distinguishes a missed deadline against
matched peers, four seconds of little new progress and missing
sentence visits at the end. It never uses the candidate's final length
to trigger a prefix alert. The rules were written before the expanded
replay, after seeing the original timing cases. This is retrospective
development evidence. It cannot estimate sensitivity on unseen speech.

| Retained histories | Five-head result |
| --- | --- |
| Four Mandarin Built-in seeds | The slow seed missed the first 25% deadline at frame 40 (3.20 s). The three other seeds reached 25% at frames 22–25. They are the reference, too few to score each other independently. |
| Two frame 11 alternatives | Both still missed all four deadlines. The 218-frame continuation had no four-second hold. A hold alone misses slow but steady reading. |
| 18 Japanese Built-in | Only the two known slow draws triggered holds. One first triggered before 90% at frame 218, the other after reaching 90% at frame 277. The eight same-request controls had none. One control lacked terminal support, so the matched deadline comparison for the slow pair abstained. |
| Four Korean long-form ending probes | Both flagged readings missed 90%. Sentence nine lacked sustained entry on one and eight and nine on the other. Both controls on a different text entered all nine. Only one flagged case had a hold. |
| Nine earlier Korean Built-in | Seven had holds. These include long and difficult readings. The count cannot distinguish a natural pause or revisit from a defect. |
| Six Korean Design | No holds. Five terminal results were withheld for missing support. Each instruction had only two other seeds, below the matched comparison minimum. |

The 1-, 5- and 9-head checks agreed on which Japanese readings had
holds and which sentences the four ending probes lacked. They differed
on timing. Both Korean ending probes and all Mandarin variants remain
in the results. Keep the prior Korean frame 537 draw discrepancy
separate and withhold that stop interpretation. Attention cannot prove
that a word was skipped, repeated or spoken correctly.

Of the 43 histories, 35 had full native FP32 logit comparisons across
14,472 positions including terminal queries. The maximum absolute logit
difference was below 0.00051 and maximum unfiltered total variation
below 0.000058. The two altered continuations and six Design histories
are exploratory. They lack full per-step native scores. Design used
the exact saved prefix and feedback pad, checking the text embedding
rows before selecting attention columns. An independent run of the
regular `--reading` route on five Japanese histories reproduced all
three sets of detector and milestone results.

### Where the waveform warnings arise

The six Korean Design captures and three Mandarin frame 11 histories
matched their prior marked PCM sample for sample. The latter WAV
container hashes changed. All 23 recordings, including the 14 earlier
Mandarin controls, reproduced their limited PCM from decoder floats.
Only three recordings had Fast QC click warnings. A raw step is the
absolute difference of two neighboring decoder samples above 0.42.
A correction compares the current sample with the prior **output**.

| Warning | Raw steps | Corrected samples | Corrections inherited from a previous change | Groups | Groups near sibilants on both recognizers |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mandarin original | 135 | 127 | 1 | 15 | 10 |
| Mandarin independent passage | 382 | 348 | 0 | 21 | 17 |
| Korean higher-pitch Design | 477 | 400 | 0 | 8 | 7 |

All 44 centers were in loud unvoiced regions. Across each complete
group span plus 5 ms on either side, no independent impulse, brief
noise or gap detector fired on the raw or rounded-only signal.
The two downstream responses warrant separate investigation.

- **Mandarin original.** A raw step of 0.611 was limited to about
  0.420. The isolated prediction error and short noise detectors then
  fired together. In a copy of the rounded-only signal, substituting
  just that one corrected sample reproduced both responses. Restoring
  the uncorrected sample in the limited copy cleared both. This is a
  localized effect of limiting. The raw step still exceeds the safety
  bound. Do not remove the protection.
- **Korean Design.** One prediction alert appeared only after marking.
  Its residual relative to the local noise floor rose from 0.19 on
  the raw waveform to 8.81 after limiting and 9.05 after marking,
  just over the detector threshold of 9. Swapping one marked sample
  into the limited signal did not reproduce it. Swapping the surrounding
  10 ms on each side did. This group crossed a chunk boundary. Replaying
  all six histories in 25-frame blocks kept every raw float and limited
  sample identical. The evidence weakens a streaming seam explanation.
  Preserve provenance and treat this response as borderline.

For Korean, three of eight centers had untreated same-take matches
within 3 dB of local level, 0.10 of high-band energy fraction and
the same dual sibilant classification. Two still exceeded 0.42 at
matched level. No eligible match was found in the other unwarned
seeds of the same passage. For Mandarin, a separate one-to-one search
over all 36 centers found 29 untreated matches on other texts,
including 19 of the 22 previously missing local matches. Seven of
29 remained above 0.42 after matching. No control center triggered
the independent detectors. These are 20 ms windows. A match at the
center cannot characterize the whole group. Keep the earlier four-peak
experiment separate because the matching pools differ.

### Pauses and next checks

Both Mandarin continuations already had ten interior runs of at least
350 ms before limiting. In the second, the longest raw run and the
limited run occupied exactly the same 30,431 samples (1,267 ms when
truncated). The rounded-only and limited pause ranges agreed on all
three histories. This rules out the slew limiter as the source of the
long dropout. The Korean click case also had both cadence pauses before
limiting. All three higher-pitch Metal draws ran longer than MLX.
Time above −55 dBFS increased by 4.91 and 2.69 s on two and decreased
by 0.93 s on the click case. Both recognizers were exact on all six
higher-pitch outputs. Silence alone cannot explain the longer delivery.

The [long-form attention study](https://arxiv.org/abs/2609.16989)
uses a different workload and cannot validate a stop rule here.
The [later desktop work](#december-21-desktop-validation) covered
Korean activity, matched controls and French endings. Keep the
limiter and marking unchanged. A future limiter proposal would
require RF-57, a noise floor, protection against injected defects
and an audibility assessment.

## December 20 desktop follow-up

**Keep 3.2.1 public and build 37 on hold.** We compared the signed
3.2.1 CLI with the optimized Metal build from `99380f81`. Production
sources, packages and project inputs match `28ee034a`. The new sampler
check is test-only at `d99b2bde`. No output policy changed.

We deliberately revisited difficult inputs. Fresh seeds on those texts
measure recurrence within a request. They cannot estimate a population
error rate. Exact means zero v4 edits on both usable recognizers.
Losses and gains use paired outcomes. A severe case requires at least
50% error on **each** recognizer. Missing evidence stays unassessed.

| Selected requests | Exact 3.2.1 | Exact Metal | Losses | Gains |
| --- | ---: | ---: | ---: | ---: |
| Mandarin panel, six conditions × five seeds | 18/30 | 14/30 | 6 | 2 |
| Additional short Korean Design controls | 3/6 | 6/6 | 0 | 3 |
| Built-in, six conditions × four fresh seeds | 17/24 | 11/24 | 7 | 1 |
| Design, five conditions × four fresh seeds | 9/20 | 11/20 | 3 | 5 |
| Built-in and Design combined, fresh seeds only | 26/44 | 22/44 | 10 | 6 |

### 1. Mandarin timing and waveform evidence

All 30 pairs reached EOS. Across 720 characters Qwen ASR edits fell
from four to two and Whisper edits rose from 13 to 20. The six exact
losses were Whisper-only. Four readings had the same broad phone
mapping. On two, both phone decoders also preferred the alternative
on matched exact controls. Neither outcome settles pronunciation.
Keep the separate two-recognizer discrepancy on `zh-09` where the
baseline was also inexact.

The original slow case remains. On the expanded panel only `zh-16`
missed the 90% deadline. Both versions were exact. Duration rose from
6.96 to 8.80 s and Whisper placed the 90% boundary at 6.40 and 8.08 s.
Only ten pairs supported exact word timing. Only three of the 30
candidate recordings ran long enough to observe the 90% deadline.
All crossed 90%, with no
four-second hold. This cannot establish a rule for stopping generation.

Across 44 waveforms, five warnings covered 77 groups. Independent
detectors responded near zero groups on raw or rounded audio, five
Mandarin groups after limiting and one additional Korean group after
marking. Neither stage establishes audibility. There were 59 matched
untreated Mandarin controls for 69 groups. Only two of eight Korean
groups had matches, both on the other delivery instruction. None of
the matched controls triggered a response. In ten injected examples
per defect, detection before and after limiting was 10 → 9 for impulses,
8 → 7 for bursts and 10 → 10 for gaps. Do not dismiss a warning simply
because an independent detector is silent.

The [step bound](testing-runbook.md#trace-a-warning-before-limiting)
exceeded the 0.05% warning fraction on all five. Three Mandarin panel
examples required at least 314, 93 and 195 changed samples under the
relaxed step constraint. The limiter changed 348, 99 and 214. Replacing
the correction algorithm alone cannot get these counts below that
fraction while retaining the constraint. Keep protection and marking.

### 2. Where accuracy changed

All 24 no-change renders reproduced PCM and Fast QC flags, including
the prior severe German candidate. The 44 additional pairs all reached
EOS without another dual severe result. Warnings fell from eight to six
despite fewer exact pairs. Across 556 words, Qwen and Whisper edits
rose from 17 to 28 and five to 16 respectively. Both rose from ten
to 14 over 260 Japanese characters. One Portuguese candidate had split
language identification.

The [all-path comparison](qc.md#diagnose-repeated-readings-and-clone-references)
found no shared unmatched position recurring on two new Metal seeds
and absent on all four corresponding MLX seeds. That test cannot
exclude single-recognizer losses, insertions or scattered errors.
Japanese Built-in position 9 rose from one to four seeds. Over the
eight recognizer transcripts per engine, exact normalized kana fell
from eight to four. German positions 3 and 4 rose from one to two
seeds. Phone evidence for deletion was mixed. Both phone paths retained
the disputed Italian word on the earlier example and a new one. The
Spanish Design opening loss did not recur. Positions are zero-based.

### 3. Native sampling and precision

The [shader replay](testing-runbook.md#independent-qwen3-calculation)
used the recorded prefix, seen tokens and native FP16-cache scores.
The production sampler reproduced **2,508 of 2,508** choices, including
four terminal draws. All eight FP32 and FP16 score files matched their
earlier digests. The independent CPU control differed once, at Korean
frame 537, choosing the adjacent nonterminal code about 3.58 × 10⁻⁸
from a boundary. Across 14,472 saved choices that was its only mismatch.
Serial FP32 accumulation recovered this draw while other reduction
orders did not. The precise arithmetic cause remains unresolved.
**Withhold the strict stop calculation** on that history.

Over 4,998 fixed-prefix choices in 18 histories, rounding the rotary
tables to BF16 changed 30 choices, rounding the cache changed 45 and
both together changed 55. No stop or reading detector outcome changed.
None reproduced the original Mandarin frame 11 choice through that
perturbation alone. Fixed histories do not estimate a full rollout.
Keep FP16 cache, full history, predictor feedback and sampling unchanged.

### 4. Clone input, identity and pace

**German public control 23.** The stored WAV and six supplied words
match the local MLS manifest. Both recognizers recovered those six
words in the first 2.35 s and eight more in the next 4.85 s. Each
reconstructed its own 14-word reading on the combined region. They
disagreed on the continuation. On the full 11.75 s source Whisper
returned only the opening. This is evidence of a possible partial
transcript. Neither proposed continuation is verified ground truth.

| Same three targets and two seeds | Delivered 3.2.1 → Metal | Exact out of six, 3.2.1 → Metal |
| --- | ---: | ---: |
| Supplied reference | 4 → 5 | 3 → 2 |
| Same transcript, remove 4.55 s quiet tail | 5 → 3 | 1 → 1 |
| Different recording and transcript, same speaker | 6 → 6 | 5 → 6 |
| Original audio, append first recognizer's continuation | 6 → 6 | 6 → 6 |
| Original audio, append second recognizer's continuation | 6 → 6 | 6 → 6 |

All six repeat controls and 15 earlier Metal outcomes matched.
The original Metal arm included one unassessable reading and a severe
30.12 s overrun. Trimming reduced the reference from 143 to 85 frames
and caused three severe MLX readings. Both transcript-only probes
kept the same 143 frames and reference embedding and code digest.
All 24 outputs passed Fast QC and lasted 3.04–5.44 s. Against a third
recording of that speaker, median Metal ReDimNet and WeSpeaker cosines
rose from 0.507 and 0.592 to 0.598 and 0.639 or 0.604 and 0.649.
The delivered subsets differ. The input mismatch can explain failures
on both engines. Preserve the original baseline and avoid automatic
trimming or transcript completion.

**French endings.** Retain the original three strict final phrases
among 16 pairs. An additional sensitivity check verified the literal
characters of split timing fragments and required both phone tracks.
Eight pairs supported final phrases, including the original three.
Two more only supported earlier phrases. In the two cross-language
endings, both audio-only, ReDimNet rose 0.589 → 0.623 and 0.509 → 0.512.
WeSpeaker fell 0.628 → 0.571 and 0.562 → 0.522. No cross-language
transcript-backed ending qualified. The earlier absolute losses remain
unresolved.

**English pacing.** We reran all nine archived Mac Clone seeds and
three lengths on both CLIs with the original synthetic reference and
a second synthetic reference. With the first reference each CLI
reproduced all nine archived durations and longest pauses for its engine.
This checks those two fields only. All 36 renders passed Fast QC.
The 12 short and medium requests were exact on both engines. On all
12 long recordings both recognizers disputed the same target word
at index 27. The broad phone sequence matched the target on 22 of
24 transcripts. No excess repeated three-word sequence was observed.

| Metal minus 3.2.1 on three long seeds, seconds | Total change | Change below −55 dBFS | Remaining change |
| --- | --- | --- | --- |
| Archived voice | +0.54, +2.62, +1.80 | −0.59, +0.27, +0.60 | +1.13, +2.35, +1.20 |
| Second voice | −1.26, +1.32, +0.06 | −0.40, −0.47, +0.02 | −0.86, +1.79, +0.04 |

The largest slowdown was already 2.08 s at the shared words near 75%.
The remainder includes quiet phones, breaths and noise. All 18 pairs
had a comparable final phrase, with mixed speaker-score directions.
These are single takes. There is no evidence for a global speed change.

### 5. Korean project completion and joins

The earlier eight projects delivered seven. The two subsequent sets
delivered seven of 16. Across all 24 attempts we bound 48 section
results, including 13 Fast QC silence failures across ten refused
projects. We verified assembly of all 14 delivered WAVs. Seven of
28 sections had a final-sentence alert. Among eight matched section
pairs, three had an alert on just one seed. Each was a first section.
The alerted take had 9.77, 17.06 or 23.20 s less audio above the
−55 dBFS threshold. Another matched pair had two alerts.

The two flagged end histories reached 75% at frames 503/593 and
456/463. Only 7.20 and 0.56 s remained, including 3.70 and 0.13 s
below threshold. Neither sustained 90%. Two controls on **another
passage** had 14.40 and 14.96 s remaining and sustained 90%.
Attention cannot establish missing words.

We compared 84 disjoint four-second crops, three per section, excluding
planned silence. We compared the end-to-start cosine at each join with
the median of four adjacent within-section cosines. Both verifiers were
lower across the join on six of seven projects with an alert and four
of seven without. The median paired difference for ReDimNet and
WeSpeaker was −0.086 and −0.106 with alerts, −0.016 and −0.026 without.
Different words and delivery remain confounders. Keep the 300-unit setting, the original
seeds and all refusals. These retained Metal results cannot establish
parity with 3.2.1 or justify retrying, shortening or speeding up a take.

### 6. Model identity and decision

The production catalog, iOS source catalog and empty Mac-only receipts
file are byte-identical at `v3.1.0`, `v3.2.0`, `v3.2.1` and the tested
checkpoint. All 42 installed entries across the three models matched
the catalog by size and digest, totaling 6,701,627,782 bytes. Keep the
[training decision](qwen3-japanese-follow-up.md#4-decide-on-preference-optimization)
closed. No evaluation material is eligible for training.

The [follow-up](#pronunciation-reading-and-speaker-checks) checks
the recurrent readings, Korean progress and French Clone endings.

### December 20 evidence

Private study `desktop-qualification-dec20-01` holds the plans, audio,
receipts and both interrupted attempts. Native run
`mac-core-20261220-165231-Osvreq4o` used `dec20-stop-01`.
The six CLI comparisons below use run IDs prefixed by
`voice-matrix-20261220-`. The reports completed. All twelve strict
gates returned **4, NOT_ASSESSED**. No human listening occurred.

| Private comparison | 3.2.1 suffix | Metal suffix |
| --- | --- | --- |
| Mandarin | `043045-03b2` | `043318-df95` |
| Korean Design | `044022-f86e` | `044112-eaec` |
| Built-in and Design | `213842-3ed9` | `214244-e735` |
| Public Clone reference | `220611-e6a2` | `220744-b679` |
| Transcript-only probes | `221237-6d09` | `221331-faff` |
| English Clone lengths | `222056-a303` | `222307-a412` |

## Pronunciation, reading and speaker checks

Private Mac study `desktop-localize-dec20-01` used clean tooling
`0f9c9d6c`, the verified shipped 3.2.1 CLI and optimized Metal CLI
`99380f81`. Product sources and project inputs were unchanged. These
are selected development controls. New sentences were written for
these questions. They are outside the reserved confirmation material.
Each comparison keeps both engines on identical requests and seeds.
No replacement draws, hearing judgments or training.

### Built-in pronunciation

The original Japanese position 9 looked worse on four additional
Metal seeds. At the sound level, the requested segment with three
neighboring phones on either side appeared once in 8/8 baseline
recognizer readings and 6/8 Metal readings. On two Metal takes just
one recognizer inferred an extra nasal. Neither take had agreement
from both phone decoders for that change. A separate ending error
and the original control with a possible consonant swap remain open.
A transcript converted to phones is still a recognition hypothesis.

We placed each site in two new sentences and used two new seeds.
Japanese had an additional kana spelling and a different onset.
German had a competing compound. All 40 outputs reached EOS
without Fast QC warnings. The columns count takes with both
recognizers exact on the entire request using v4.

| Condition | 3.2.1 | Metal 4 |
| --- | ---: | ---: |
| Japanese original spelling | 1/4 | 1/4 |
| Japanese kana | 2/4 | 1/4 |
| Japanese different onset | 4/4 | 4/4 |
| German original two words | 2/4 | 4/4 |
| German compound | 2/4 | 0/4 |

For the Japanese original spelling, both engines had 5/8
recognizer readings matching the complete broad phone sequence.
The requested kana and original spellings had equivalent expected
phones in both contexts. Neither a universal respelling rule nor a
clear new Metal failure follows from these counts.

The two German words failed together on one prior fresh MLX seed
and two Metal seeds. Both acoustic tracks favored a voiced consonant
over the requested voiceless one on precisely those three of eight.
The signed cost differences were only about 0.017 per track. The two
tracks never agreed on deleting the two words. On new material, one
original-word take per engine favored the voiced alternative, including
a Metal take with both transcripts exact. Both phone tracks favored
the requested consonant in 13/16 new German takes. They favored the
alternative twice and split or tied once. This exploratory test changes
just that consonant. Comparing whole words gave a different picture.
The compound was favored on all eight compound requests and even
on two MLX originals. Both Metal compound readings in the second
context had a shared unmatched word. Keep the recognition loss open.
Do not turn either comparison into a pronunciation gate.

### Korean first-section endings

All four passages with two delivered first sections had 11 sentences
each. The comparison retains the full 24-project denominator and the ten
refusals in the earlier study. We checked the original recordings and
project boundaries, matched text tokens, prompt and trailing embeddings,
and held the speaker and streaming mode fixed. Six traces existed. Both
missing captures reproduced the original marked PCM exactly.
No new project was selected.

| Matched passage | Ending alerts by seed | Sustained text progress by seed | Sentences without sustained entry by seed |
| --- | --- | --- | --- |
| 1 | yes / no | 70.2% / 100% | 3 / 0 |
| 2 | yes / no | 78.7% / 100% | 2 / 0 |
| 3 | yes / yes | 45.1% / 63.3% | 5 / 4 |
| 4 | no / yes | 99.6% / 35.0% | 0 / 7 |

Progress is the highest token position sustained for three consecutive
frames with the five-head estimator. **All five alerted sections ended
below 90% and all three other sections exceeded 99%.** This separation
held for one and nine heads. Of 22 alerted sentence positions, 21
lacked sustained entry with five or nine heads. On the exception the
sixth sentence was entered only eight frames (0.64 s) from the end.
The one-head estimate missed that entry as well. No other sentence
lacked entry. The five-head four-second hold detector fired on none
of the eight. At 25% the affected seed was later on one discordant
pair and earlier on two. A slow-start rule would be unreliable here.
There are too few independent complete seeds per passage for the
matched-delay test.

We rechecked the same four-second crops and both speaker models.
In the three discordant pairs, the alerted take had a lower
cross-join similarity on both models in only one pair. Comparing
each ending to the median similarity against 12 other first-section
openings from different passages gave lower scores on both models
in two pairs and higher scores on both in one. These windows can
contain different words. Keep voice evidence separate from incomplete
reading. No speaker threshold follows from these observations.

The first CPU check compared dense FP32 to the production FP16-cache
initial scores. It exceeded 0.005 on the first trace (0.00799).
That failed check is retained. We compared **all steps** to the
corresponding native FP32 calculation, keeping 0.005. Maximum absolute
difference was 0.000348 or less. Native FP16 initial scores matched
the original FP16 scores byte for byte. The CPU sampling check on
those FP16 scores reproduced all 5,554 decisions. A separate shader
replay verified all 2,378 decisions on the two newly traced histories
and two previously captured controls. These totals overlap. The earlier
frame 537 disagreement concerns a different section and remains open.

The evidence favors investigating why the model selects a stop before
it has followed the ending. It does not prove which words were heard,
why a stop was drawn or whether 3.2.1 would have fared better.
Do not suppress EOS, retry, speed up or change the 300-unit setting
on this evidence.

### French Clone identity

Two new French passages crossed two synthetic English references,
two new seeds and both routes. All 32 takes reached EOS, passed Fast
QC and were identified as French by both recognizers. Both were exact
on all eight audio-only requests on each engine. With transcripts, both
were exact on seven of eight per engine. The two exceptions involved
different requests and different recognizers, each with two edits.
Whole-recording word accuracy alone misses the speaker result.

The [shared phrase check](qc.md#diagnose-repeated-readings-and-clone-references)
found strictly timed final words in all eight audio-only pairs and
six transcript-backed pairs. The other two shared an earlier phrase
only. For each final pair we also checked the shortest qualifying
opening of at least two words and 1.5 seconds in each take. It had
to start all four transcripts, have phone support, be unique in
the request and each transcript and end before or at the final
phrase's start. All 14 had disjoint openings. The two routes do
not necessarily cover identical words or equal durations.

Mean cosine similarity to the intended reference is shown as
3.2.1 → Metal 4. Lower indicates less speaker similarity for that
model. Absolute values across models are on different scales.

| Route and window | Pairs | ReDimNet | WeSpeaker | Both lower |
| --- | ---: | ---: | ---: | ---: |
| Audio only, whole | 8 | 0.621 → 0.609 | 0.586 → 0.568 | 4 |
| Audio only, last active 1.5 s | 8 | 0.529 → 0.468 | 0.562 → 0.521 | 7 |
| Audio only, same final words | 8 | 0.543 → 0.494 | 0.550 → 0.507 | 6 |
| With transcript, whole | 8 | 0.795 → 0.790 | 0.843 → 0.828 | 4 |
| With transcript, last active 1.5 s | 8 | 0.672 → 0.673 | 0.727 → 0.683 | 4 |
| With transcript, same final words | 6 | 0.695 → 0.718 | 0.747 → 0.730 | 2 |

On the same audio-only **opening words**, mean similarity rose from
0.463 to 0.478 and 0.426 to 0.447 respectively. For each pair we
subtracted its opening score from its ending score, then compared
that change across engines. Both models showed a smaller gain or
larger loss on Metal in six of eight audio-only and three of six
transcript-backed pairs. Both engines still had higher mean ending
scores than opening scores. The risk is a relative loss versus
3.2.1 on endings. It does not establish a voice switch. Both
verifiers ranked the requested voice above the other English
reference for every whole take, activity-ending crop and matched
phrase. Two voices and two texts do not establish perceptual parity.

### Decision and receipts

Keep the generation paths, Clone defaults, warnings, refusals and
thresholds intact. The [next three comparisons](#december-20-voice-and-pronunciation-controls)
extend the French voices, match Korean first sections with 3.2.1
and localize the German compound misses. Preregister RF-57
and measure the self-test noise floor before a sample change.

The private study retains the initial preflight with the wrong
manifest name, the failed precision comparison, the linked
reference calculation and all outcomes. Native runs were
`mac-core-20261220-175703-PggqTzA1` and
`mac-core-20261220-180132-YpIS3qDH`. Both passed. The pronunciation
helper replayed 80 comparisons on the 40 new recordings. We
recomputed the French window selection and both similarity tables
from the saved evidence. Reports completed with current evaluators.
All four strict gates returned **4, NOT_ASSESSED**. No listening
or release decision follows from these checks.

| Run suffix after `voice-matrix-20261220-` | 3.2.1 | Metal 4 |
| --- | --- | --- |
| Japanese and German | `225335-20d4` | `225501-351d` |
| French Clone | `230619-15b1` | `230740-cf3c` |

## December 20 voice and pronunciation controls

Private study `desktop-follow-dec20-01` starts at `254bc478` with the
same optimized Metal CLI and verified shipped 3.2.1 CLI. The work
below is diagnostic. No sample, acceptance rule or release claim changed.

### French audio-only Clone across six voices

We kept the two passages and two seeds, added four synthetic English
references and rechecked the original two references. Both arms used
the same reference audio for each pair. Both recognizers were exact
on all 48 French recordings. All reached EOS and passed Fast QC.

The [paired phrase check](qc.md#diagnose-repeated-readings-and-clone-references)
found disjoint openings and endings in all 24 pairs. The full phrases
match words across engines. A second comparison takes 1.5 seconds
from the first word's start or up to the last word's end. Those cuts
match time but can split an interior word. Cache replay reproduced
all 96 cuts at 36,000 samples each. Each column of scores is the
mean cosine to the reference, 3.2.1 → Metal. Counts require both
models to score Metal lower in the same pair.

| References and window | ReDimNet | WeSpeaker | Both lower |
| --- | ---: | ---: | ---: |
| Earlier two, final words | 0.543 → 0.494 | 0.550 → 0.507 | 6/8 |
| Earlier two, final 1.5 s | 0.502 → 0.465 | 0.529 → 0.489 | 5/8 |
| Additional four, whole | 0.621 → 0.623 | 0.566 → 0.563 | 7/16 |
| Additional four, opening words | 0.445 → 0.453 | 0.425 → 0.434 | 4/16 |
| Additional four, final words | 0.520 → 0.512 | 0.519 → 0.514 | 7/16 |
| Additional four, final 1.5 s | 0.499 → 0.492 | 0.506 → 0.504 | 8/16 |

Subtracting each opening from its ending before comparing engines
gave lower gains on both models for 6/8 earlier and 6/16 additional
pairs on full words. Fixed windows gave 7/8 and 5/16. One new voice
had four lower fixed endings but only two lower full phrases. In
a follow-up sensitivity check, omitting just that voice reversed
both new-group mean differences on both ending measures. Keep all
voices in the evidence. Repeated seeds on the same two passages
cannot establish a population effect.

Both models ranked the intended voice first for every whole take
and full ending, both among the four new references and in the
expanded six-voice comparison. Short windows were less reliable.
ReDimNet preferred another reference on an earlier Metal fixed
ending and on one activity-based tail per engine. WeSpeaker also
missed a new MLX opening on both cuts. Keep the earlier loss open.
There is no basis to change Clone conditioning or trim references.

### Korean first sections on shipped 3.2.1

We ran all eight controls from the earlier [paired progress
analysis](#korean-first-section-endings) through the signed 3.2.1
CLI as full projects, once each. All eight Metal projects had
already delivered, by selection, from the earlier 14/24. Keep both
denominators. We verified the first section of each two-part plan,
target digest, seed, sampling policy, speaker, language, model and
tokenizer identities, conditioning and streaming. Later sections
can differ in streaming mode and are outside this comparison.

Four 3.2.1 projects were refused in the first section. All four
failed Fast QC with longest silences of 2.100–2.560 seconds.
There is no published first-section audio to compare on these
requests. Their Metal peers include two alerted and two unalerted
endings. Neither count measures a change in refusal rate.

For the four delivered pairs the table follows the earlier passage
and seed order. Each first section has 11 sentences. Counts show
3.2.1 → Metal. Two recognizers must both miss at least eight of
the same normalized units and at least half the sentence for review.
The last column counts units necessarily deleted by both recognizers
across minimum-cost alignments of the whole section.

| Passage and seed position | Duration in seconds | Sentences for review | Joint deletions |
| --- | ---: | ---: | ---: |
| 1, second | 68.40 → 68.32 | 0 → 0 | 0 → 0 |
| 2, first | 76.16 → 49.52 | 0 → 2 | 0 → 61 |
| 3, second | 70.72 → 45.60 | 3 → 4 | 72 → 97 |
| 4, second | 71.76 → 25.76 | 0 → 7 | 0 → 173 |

The two new discrepancies coincide with Metal ending at 78.7% and
35.0% sustained text progress. In the latter case Fast QC passed
the short Metal take. The shared case shows a similar warning
can also occur on 3.2.1. All eight scored sections reached
EOS. The Metal sentence alerts reproduced on isolated sections and
also appear in the joins. This localizes the risk before assembly.
The retained Metal replay assigned EOS 45.0% and 94.5% of the
filtered probability on those two final draws. The unaffected
comparison ended at 1.6% and the shared warning at 93.7%. Looking
only for unlikely stops would miss the most severe new case. These are
conditional on Metal's generated history. They cannot explain when
the two engines diverged. The earlier frame 537 mismatch concerns
a different section. Keep stop behavior and the 300-unit limit.

### German consonants and the disputed compound

We added Ryan on the same eight requests as Aiden, then used Aiden
on two different German word pairs with two seeds each. The latter
pairs change only /t/ versus /d/ in the normalized expected phones.
The original two-word phrase and compound differ at more than that
one site. Keep those comparisons separate. All 32 new takes reached
EOS. Fast QC flagged cadence once on Metal with a 470 ms pause.
Retain it even though both recognizers were exact on that take.

| Voice and request | Both exact on 3.2.1 | Both exact on Metal | Both phone tracks favor requested consonant, 3.2.1 → Metal |
| --- | ---: | ---: | ---: |
| Aiden, original two words | 2/4 | 4/4 | 3 → 3 |
| Aiden, compound | 2/4 | 0/4 | 3 → 4 |
| Ryan, original two words | 3/4 | 4/4 | 4 → 4 |
| Ryan, compound | 2/4 | 2/4 | 4 → 4 |
| Aiden, new /t/ words | 0/4 | 4/4 | 1 → 3 |
| Aiden, new /d/ words | 3/4 | 1/4 | 4 → 3 |

Exactness covers the entire reading. On Ryan, both recognizers
missed the compound together on one MLX take and no Metal takes.
On the new /d/ words only one of eight individual Metal recognizer
readings gave the /t/ counterpart. Both acoustic tracks still
favored /d/ on that take. On the new /t/ words five of eight MLX
readings gave the /d/ counterpart, with two of the four recordings
favoring /d/ on both acoustic tracks. Retain both directions.

For the two Aiden Metal compound misses in the second context,
both acoustic decoders returned /d/ at the tested position on
both takes. We compared the actual recognizer alternatives in
a separate exploratory check. The surrounding words and broad
phones outside the compound matched.

- On the first seed both recognizers proposed the same change to
  the preceding vowel. The acoustic decoders split on that change.
- On the second seed the recognizers proposed different changes
  beginning three phone positions after /d/. Both acoustic tracks
  favored each alternative over the target. The precise reading
  remains unresolved.

We substituted each of those three hypotheses into all 16 compound
controls, keeping every other word and the optional phone flags
of each hypothesis. Only the second seed above favored either
later change on both tracks. The two tracks never agreed in favor
of the vowel change. These hypotheses were selected from
the same data. Carry that single later site into fresh controls
and retain the two recognition misses. A general voicing correction
would address the wrong part of the word.

### Decision after the three comparisons

The [Korean follow-up](#korean-early-stops-on-retained-histories)
compares the two new differences with their other Metal seeds and
the shared miss. Keep all refusals. Keep the German
compound and the weaker French voices as separate controls.
Use new text before drawing conclusions about generalization.
Keep RF-57 and self-test prerequisites for any sample change.

| Run suffix after `voice-matrix-20261220-` | 3.2.1 | Metal 4 |
| --- | --- | --- |
| Synthetic English controls | Same reference files | `232210-108d` |
| Additional French voices | `232458-a7ae` | `232639-87a9` |
| German controls | `233957-d02a` | `234117-11d4` |

All five reports completed without runner failures. Each gate
returned 4 (`NOT_ASSESSED`). The Korean cache comparison scores
isolated sections only. A French repeat preflight initially stopped
on memory pressure. The retained cache replay verified the scores
and cuts without regenerating takes. No listener, device, whole
project quality or release verdict follows from these checks.

## Korean early stops on retained histories

**The [native continuation tests](#native-korean-continuations)
recovered words and exposed new pauses.** This section first describes
the earlier fixed-history investigation on passage 4, second seed.
The 25.76 s Metal reading stopped at sentence four
of eleven. On the recorded prefix, three likely alternatives to its
last primary audio code kept the immediate stop when paired with the
old residual codes. Recomputing those 15 codes removed the immediate
stop in all three cases. That test predicted only the next decision.

The private study `desktop-korean-stop-dec20-01` starts at `00292e35`.
It reuses the [eight selected first sections](#korean-first-sections-on-shipped-321),
their four shipped audio comparisons and four shipped refusals.
The earlier Metal project denominator stays 14/24 delivered. Rechecking
the three original whole-project gates returned exit 2 on all three.
The second phone model rejected 3, 3 and 2 recordings over its 120 s
limit. The source checks verified those exact duration errors and
the shorter tracks. Isolated ASR results and model replays cannot
repair missing whole-project coverage.

### Same Korean stop on both engines

**MLX also stopped after the exact 322 Metal groups** on passage 4,
second seed, first section. In the original readings Metal stopped in
sentence four at 25.76 s. The released CLI ran for 897 groups (71.76 s).
The replay asks what each engine would do given the same prior audio
codes. It cannot show how often either engine reaches that point unaided.

For each history, start each Talker with fresh caches and the same
Built-in request, voice and trailing text. Feed all 16 codes of each
group from 0 through 321 in order (5,152 codes). Do not feed the stop
token. Query 322 is the next decision. Each engine reproduced all 323
original primary choices on its own history. Neither proposed an earlier
stop on either history. The tagged MLX build also reproduced all 323
primary random keys on each path.

| First 322 groups from | Scoring engine | Raw stop probability | Raw rank | After sampling filters | Native decision |
| --- | --- | ---: | ---: | ---: | --- |
| Metal | Metal | 92.12% | 1 | 94.53% | Stop |
| Metal | MLX 3.2.1 | 93.15% | 1 | 95.35% | Stop |
| Released MLX | Metal | 0.000061% | 140 | 0% | Continue |
| Released MLX | MLX 3.2.1 | 0.000067% | 140 | 0% | Continue |

Raw probabilities cover legal audio tokens and EOS. The filtered column
uses each engine's repetition penalty (1.05), temperature (0.9) and
top 50 policy. In a separate offline check, applying both filters and
both fixed draws (0.715750 and 0.520628) to each score row preserved
all four decisions. On Metal's history the draws cleared the lower
stop boundary by at least 0.4659. On the released history Metal's
filter kept 52 entries on MLX scores because of a tie. EOS remained
excluded and every combination picked primary code 813. These are
cross-checks of the same four rows.

**Close the hypothesis of a Metal-specific final stop decision on this
take.** Earlier choices led to different histories. The replay does
not identify which choices caused the word loss. Keep EOS, the random
streams and production inference unchanged.

Private run `korean-eos-dec21-01` on `9257ac3d` binds 56 files
(inventory SHA-256 prefix `c8276289f42fa9f2`). Optimized native test
`mac-core-20261221-024914-lHeoHjks` reproduced all 323 saved Metal
score rows on its own history. The MLX replay used an isolated build
from `v3.2.1` with diagnostic input and capture hooks. Its first launch
exited 78 before scoring because the raw model lacked the prepared
tokenizer. The same executable succeeded with verified host-prepared
inputs. Retain the setup error separately from product refusals.
Local Xcode 27.3 differs from the 27.2 pin. No new audio was generated.

### Korean random draw crossover

**Only Metal with its original draws stopped by query 322.** On Korean
passage 4, second seed, swapping the full sequence of random values
changed Metal's result. Giving MLX the Metal sequence did not transfer
the stop. This one request implicates the combination of scores and
draws. It cannot establish a defect in either random generator.

| Engine choosing the codes | Random draws | Filtered stop probability at query 322 | Next choice |
| --- | --- | ---: | --- |
| Metal | Metal | 94.53% | Stop |
| Metal | MLX | 0.0021% | Continue |
| MLX 3.2.1 | Metal | 0% | Continue |
| MLX 3.2.1 | MLX | 0% | Continue |

Each engine started from the same Built-in request with fresh caches
and fed back its own codes. We aligned the random values by frame and
codebook, keeping each engine's scores, filters and precision. Each run
used 322 groups × 16 draws plus the next primary draw. None stopped
earlier. Only that last primary decision counts at the cap. The three
continuations leave later omissions and completion untested.
We generated no audio and assessed no new wording or voice quality.

**Controls.** Before exchanging streams, both replays recovered all
5,152 original codes and the next primary choice. Metal passed its own
reconstructed Philox draws through the same shader input as the MLX
draws. Its replay matched all 323 saved primary score rows. The tagged
MLX build checked every original key and uniform and compared its
inverse cumulative calculation with native categorical sampling on
all 5,153 rows of each run. The MLX control matched the compiled
release history using the observed per-pass predictor.

**Where the choices split.** With the same draws the engines matched
through frame 0. On Metal draws the first difference came at frame 1,
book 6 (1699 versus 1685). On MLX draws it came at frame 1, book 3
(1300 versus 1393). Indices start at zero. Each pair lists the code
selected by Metal first.
Both results matched the [earlier forced calculation](#paired-prefix-results).
Neither identifies the choice responsible for the lost words. Trying
both final draws on each of the four final score rows preserved every
stop or continue decision. Earlier feedback changed the outcome.

**Decision.** Close the random-stream comparison. Keep Philox, the
existing stop rule and the release hold. No seed change or inference
correction qualifies from this result.

Private run `ko-streams-dec21-01` on `00413851` binds 100 files
(inventory SHA-256 prefix `b3395c68b2bb6d07`). The successful Metal
control and swap ran as `mac-core-20261221-031140-vXHfvmyh` and
`mac-core-20261221-031258-1o1ntpEw`. Together with the two isolated
`v3.2.1` CLI invocations, execution took about 35 s excluding builds
and setup. The first CLI build failed Swift isolation checks. The first
Metal adapter used a flag rejected by the predictor before group 0.
The corrected adapter kept the original flags and passed both streams
through the seed fields. Preserve both setup failures. Local Xcode 27.3
differs from the 27.2 pin.

### Korean Code Predictor arithmetic

**The first difference on the failing path followed the Talker input.**
On the other random stream, the predictors made different choices even
with identical inputs. Neither observation establishes which choice
caused missing words. Keep the cache, score precision and filters
unchanged.

The [draw crossover](#korean-random-draw-crossover) identified the
first disagreement on each stream in the second audio group (frame 1).
For each row below, the engines received identical earlier codes, the
same Talker hidden vector and the same draw. We replayed the scores
with each engine's own filter. The two vectors were the Metal state
rounded to MLX's BF16 input precision and the original MLX state. The
unrounded Metal control chose 1699 and 1300 respectively.

| Draw stream | Book | Talker state | Metal choice | MLX choice |
| --- | ---: | --- | ---: | ---: |
| Metal | 6 | Metal, rounded | 1699 | 1699 |
| Metal | 6 | MLX | 1685 | 1685 |
| MLX | 3 | Metal, rounded | 1300 | 1385 |
| MLX | 3 | MLX | 1300 | 1393 |

**Book 6, Metal draws.** Changing the Talker vector alone moved Metal
from 1699 to 1685. Rounding its own vector alone left it at 1699.
The agreement in the table concerns selected codes. The two score
distributions still differ. The filter matters in one crossed case.
On the rounded Metal input, MLX scores had 48 entries above the cutoff
and 12 tied there. The [Metal filter](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal)
kept all 60 and chose 1685. The [3.2.1 filter](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSCodePredictorCompiled.swift#L69-L85)
kept 50. All 66 ways to keep two of the 12 ties chose 1699.
On the original MLX state, 36 of 330 hypothetical tie selections
would change the choice. The recorded selection gave 1685. The two
original score rows kept their respective choices under both filters.

**Book 3, MLX draws.** Here the final projection matters. We took the
exact normalized vector from the tagged predictor, unpacked the same
4-bit weights, projected in double precision and converted to FP32.
Rounding those scores to BF16 changed the choice on both inputs.

| Talker state into MLX | Dense projection | After BF16 rounding | Actual MLX projection |
| --- | ---: | ---: | ---: |
| Metal, rounded | 1300 | 1385 | 1385 |
| MLX | 1383 | 1393 | 1393 |

The exact top 50 IDs stayed the same in each row. The change in
probability within those IDs moved the draw across a boundary.
Rounding reproduced the choice but matched only 1,426 and 1,345 of
2,048 individual MLX scores respectively. A separate MLX quantized
matrix product on the saved normalized vectors matched all 8,192
Swift scores across the four rows of the first table.
The [four-value sum check](#residual-bindings-and-q4-rounding)
later reproduced every score independently on these same vectors.

Earlier calculations also contributed. With the MLX Talker state,
substituting successive MLX states into an independent calculation
first moved 1300 to 1383 after the third feed-forward block. The
final projection moved it to 1393. This cumulative substitution
cannot isolate a faulty layer. Rounding only Metal's own final scores
kept both original choices. The [earlier book 5 probe](#paired-prefix-results)
used Metal draws on the released history. Book 3 uses MLX draws.

**Checks and limits.** The two original controls recovered all nine
predictor score rows through the target books on each engine. The
tagged Swift replay also matched all 12 recorded intermediate states
per pass. Switching only Metal's predictor cache from FP16 to FP32
changed zero of six choices. The independent dense calculation
recovered all 12 Metal choices across the two cache precisions.
Two offline attempts to reproduce the complete MLX predictor missed
intermediate values and chose 1385 in place of 1393. Retain those
misses. The tables use the native score captures and offline sampling
with the recorded draws. No new speech or evaluation panel was needed.

Private run `ko-predictor-dec21-01` on `f712cc31` binds 66 files
(inventory SHA-256 prefix `6bd24756530abac5`). The optimized Metal
test ran as `mac-core-20261221-032850-AFDRJaop`. The isolated
`v3.2.1` CLI used the same compiled per-pass observer as before.
Local Xcode 27.3 differs from the 27.2 pin. No release evidence changed.

### Korean Talker at frame 1

**Close the opening-frame investigation.** The first difference on
the failing Metal path depended on values accumulated across the
Talker. No single tested attention or feed-forward operation explains
it. We have no evidence that changing this choice would restore the
missing words. Keep production arithmetic, caches and sampling unchanged.

We used the same Korean passage 4, second seed, prior codes and Metal
draws as the [predictor comparison](#korean-code-predictor-arithmetic).
The original frame 1 Talker states differed by 1.85% in relative L2
distance, using Metal as the reference. We tested the outputs of
attention and the feed-forward network after residual addition in each
of 28 layers. Each test replaced one of those 56 outputs, then ran the
remaining Metal layers and the native Code Predictor. Both primary
codes, all 15 earlier residuals in frame 0 and the first five in frame 1
stayed intact. This makes book 6 the first possible change.

| Values supplied at one boundary | Prompt rows only | Frame 1 row only | Both |
| --- | ---: | ---: | ---: |
| One MLX operation on the corresponding Metal input rounded to BF16 | 0/56 | 0/56 | 0/56 |
| MLX state including the preceding calculations | 2/56 | 24/56 | 29/56 |

Counts show changes from 1699 to 1685 on the same draw. They are
overlapping interventions on one request. The frame 1 row already
contains information from the prompt. The two columns cannot separate
the causes of that information or estimate a failure rate.

The accumulated result changed direction several times. Replacing both
sets of rows just after attention in layer 10 (zero-based) first moved
the choice to 1685. Replacing them after that layer's feed-forward
operation restored 1699. All 28 layer-end choices matched the
[earlier independent calculation](#paired-prefix-results). At the
last layer the MLX state already selected 1685 through Metal's own
final normalization and predictor. Substituting MLX's final
normalization was unnecessary.

**Precision controls.** Substituting the MLX prompt, feedback from
the first group, or both preserved all 32 codes. So did switching
only the Talker cache to FP32. Rounding each individual Metal output
to BF16, or rounding both its input and output, gave zero book 6
changes in 56 tests each. An independent dense calculation with
FP16 key and value storage also gave zero changes at all 56 points,
with or without BF16 rounding after every residual addition. On
matched inputs the largest relative L2 difference between a native
Metal operation and its dense calculation was below 0.001% across
the prompt and frame 1 checks. This comparison does not cover other
requests or longer cache histories.

**Evidence.** Metal reproduced the original hidden states and scores
with capture on and off. The isolated tagged Swift MLX build reproduced
all 28 recorded layer outputs on both steps and their final states
and scores. The native tests took about 34 seconds together, plus
3 seconds for the tagged CLI, excluding builds, setup and analysis.
No audio was generated. Private run `ko-talker-dec21-01` on
`2f269ab8` binds 91 files (inventory SHA-256 prefix `6725eb718bc164a2`).
Metal runs were `mac-core-20261221-035156-kpyFSKxo`,
`mac-core-20261221-035508-bRTRbzOQ` and `mac-core-20261221-035721-HdLPxA6f`.
Local Xcode 27.3 differs from the 27.2 pin. No release evidence changed.

### Korean progress on four histories

**Attention reached the last token of sentence four before the
early stop.** On passage 4, second seed, the original Metal run entered
sentence four six frames earlier than Metal with MLX draws. It then
spent 107 frames (8.56 s) from entry to stop. The other three paths
took 84–91 frames (6.72–7.28 s) from entry to sentence five. Only the
original Metal path lacked a sustained visit to sentence five by the
common cutoff. The other paths still had text left to read.

We replayed the [four draw histories](#korean-random-draw-crossover)
through the same dense FP32 Talker. This estimates attention on fixed
audio codes. The existing five-head measure requires three successive
frames inside a sentence and reports the first. Each path visited
sentences one through four in order. Frames and target tokens start
at zero. Frames 0–321 carry audio. Query 322 is a decision only.

| Engine | Draws | Sentence 4 entry | Token at text end marker (frame 278) | Sentence 5 entry | Native decision at 322 |
| --- | --- | ---: | ---: | ---: | --- |
| Metal | Metal | 215 | 83 | None | Stop |
| Metal | MLX | 221 | 84 | 312 | Continue |
| MLX 3.2.1 | Metal | 196 | 97 | 280 | Continue |
| MLX 3.2.1 | MLX | 206 | 94 | 291 | Continue |

**Compare at the same point in the text.** Sentence four covers tokens
70–97. We took the next query after three consecutive positions at or
beyond token 97. The three positions were 97, 97, 97 except for Metal
on MLX draws, where the third was 98. This descriptive comparison
uses the same scoring and sampling calculation on all four histories.
The MLX captures lack native scores at the two earlier queries.

| Engine | Draws | Aligned query | Filtered stop probability in common replay |
| --- | --- | ---: | ---: |
| Metal | Metal | 322 | 94.50% |
| Metal | MLX | 311 | 0.00174% |
| MLX 3.2.1 | Metal | 278 | 0.00064% |
| MLX 3.2.1 | MLX | 289 | 0% |

On the failing path, **native** Metal scores put EOS at rank 27 with
0.0200% raw probability at query 321. After feedback from group 321,
EOS ranked first with 92.12% at query 322. Filtering moved those
probabilities to 0.00869% and 94.53%. All earlier filtered values
on the failing path were below 0.078%. Native Metal with MLX draws
gave 0.00174% at query 311. The [same-history experiment](#same-korean-stop-on-both-engines)
also had both engines stop on the failing prefix. The final draw and
filter cannot explain the rise in raw scores. The earlier choices
that made this history prone to stopping remain unresolved.

**Limits and controls.** One, five and nine heads agreed on which paths
reached sentence five. Rounding the key and value caches to FP16 in the
replay preserved every position under all three settings. The exact
boundary is less robust. One head alone reached a sustained high of
96 on the failing path. Five heads found no four-second hold on any
path. One and nine heads flagged the failing path at frame 273, and
nine also flagged Metal with MLX draws at 211. Keep holds diagnostic.

The [original recordings](#korean-first-sections-on-shipped-321)
show why attention alone cannot certify speech. Even with attention
at token 97, both transcript alignments showed two of the three
normalized units missing from word 34, the last word of sentence
four. They also showed 60 whole words missing later in the Metal
section. The released section had no joint deletions.
Replaying all 897 released groups reproduced the first 322 positions
and visited all eleven sentences. Neither crossed path has a recording
or a known ending. No word, voice or quality verdict follows for them.

**Decision.** Keep the engine unchanged. The existing [native
continuations](#native-korean-continuations) that recovered speech
had pause warnings or failures. Neither delaying EOS nor using
an attention threshold qualifies for step 3. Private run
`ko-progress-dec21-01` at `ea75a3a7` binds 17 files (inventory SHA-256
prefix `298c03dd3a72c9e1`). The original dense Metal replay reproduced
all saved attention masses, winners and logits exactly. No new
generation, playback, device run or quality gate was needed.

### Korean final group feedback

**The stop followed the combination of residual codes.** On Korean
passage 4, second seed, hold groups 0–320 fixed. At query 321 Metal
selected the 25th-ranked primary audio code with 0.01047% filtered
probability. Both native Talker cache settings selected it. All four
native combinations of Talker and predictor cache precision recovered
the same 15 residual codes for that last group. This agreement is
specific to group 321.

Metal [adds the 16 embeddings](qwen3-tts-guide.md) in book order,
then adds the projected text row. Padding began at query 279, so
queries 321 and 322 both used the same text pad. The replay kept
the prefix, position, pad and draw at 322 fixed. For sampling it
included the substituted primary in the repetition history.

Use the original group and the [three native alternatives](#one-decision-at-a-time)
from the identical prefix, ordered by primary probability. Each
alternative changed all 15 residuals. The table gives **raw** stop
probabilities at query 322 from a common FP32 Talker.

| Primary code | Original residuals | Alternative 1 residuals | Alternative 2 residuals | Alternative 3 residuals |
| --- | ---: | ---: | ---: | ---: |
| Original | 92.079% | 0.00316% | 0.00492% | 0.00680% |
| Alternative 1 | 83.860% | 0.00192% | 0.00261% | 0.00390% |
| Alternative 2 | 83.030% | 0.00197% | 0.00241% | 0.00355% |
| Alternative 3 | 85.269% | 0.00178% | 0.00301% | 0.00419% |

Only the first column stopped after filtering. Only the diagonal
represents groups recorded on this prefix. On those four controls
the replay recovered every next choice and came within 0.001 absolute
probability of each native raw score. On the three actual continuations
the remaining sentence alerts were 0, 7 and 1. Fast QC respectively
warned, passed and failed. An immediate continuation can still lose
the rest of the passage.

**No single code explained both directions.** Replacing just residual
book 1 in the original group dropped raw EOS to 0.039–0.292% and
prevented the stop with all three donors. Book 2 did so with donors
1 and 2, book 4 with donor 3. No other single replacement prevented
it. In reverse, none of the 48 individual substitutions into an
alternative induced a stop. Restoring the original books in order,
starting at primary book 0, first restored the stop through books
9, 7 and 8 respectively. Those positions depend on the order.

**History mattered too.** Move the original failing group to the
[aligned sentence boundary](#korean-progress-on-four-histories)
in each other history. Keep the recipient's earlier codes and text
row, including its end marker at query 278. The raw stop probability
rose to 10.86% on Metal with MLX draws, 15.68% on MLX with Metal
draws and 78.93% on the released history. Conversely, the three
groups from those transitions each gave less than 0.029% on the
failing prefix. The released recording's true final group produced
99.07% at its own ending and only 3.95% on the failing prefix.
These are input substitutions in the common replay. They do not
measure native MLX choices or speech quality.

**Check which groups the predictor could actually produce.** Two
of the three transplanted first residuals were outside the filtered
support on the original primary. In a separate FP32 calculation,
vary just one selection, then recompute every later book of the
group using its recorded random value. Keep the draw at 322 fixed.

| Selection varied at 321 | Choices that led to a stop at 322 | Combined probability of those choices |
| --- | ---: | ---: |
| Primary, using native Metal scores | 7 of 49 speech codes | 0.3091% |
| First residual given the original primary, using FP32 scores | 9 of 50 | 43.51% |

The first row leaves 0.00869% for stopping at query 321 itself.
The original first residual ranked first at 31.55%. Both rows include
the original choice. These are conditional probabilities with every
other draw fixed on one selected history. They cannot estimate a
failure rate or justify excluding low-probability codes.

**Numerical checks.** Rounding cached keys and values to FP16 preserved
all 192 distinct fixed-group stop decisions. Two continuing speech
choices changed. For the recomputed groups the incremental and
full-prefix predictor calculations agreed on every unforced choice
in all 99 FP32 cases. **Withhold the rounded-cache aggregate.** Four
cases disagreed on a code and 19 exceeded the 0.005 absolute score
tolerance. Across the two checks 22 distinct cases were affected.
None was one of the four recorded controls. Keep the failed run.

**Decision.** This explains the immediate stop on the recorded input.
It does not establish an incorrect Metal operation or a higher failure
rate than 3.2.1. Keep sampling, feedback, precision and EOS unchanged.
No step 3 candidate. Private run `ko-feedback-dec21-01` at `8f265be1`
binds 36 files (inventory SHA-256 prefix `9b1d1e15c17666b4`). The
initial input check expected a flag where the trace stores 323 replay
rows. The corrected check verified all of them before model execution.
No speech was generated and no earlier quality verdict changed.

### MLX predictor on the last Korean group

**MLX reproduced all 15 residuals and stopped.** The [earlier
replay](#same-korean-stop-on-both-engines) supplied 322 complete
groups. This time the tagged 3.2.1 CLI received only groups 0–320 of
the failing Korean passage 4, second seed. Its own Talker computed
the hidden state. We supplied the failing primary code at frame 321
and the 15 recorded Metal draws. The predictor computed each residual
from the preceding choices. We fed the compiled sum back into the
Talker and left query 322 free.

| On the failing prefix with Metal draws | Metal 4 | MLX 3.2.1 replay |
| --- | ---: | ---: |
| Rank of the primary at 321 | 25 | 25 |
| Filtered probability of that primary | 0.01047% | 0.01089% |
| Residuals matching the original Metal group | 15/15 | 15/15 |
| Raw stop probability at 322 | 92.12% | 93.15% |
| Filtered stop probability at 322 | 94.53% | 95.35% |
| Decision | Stop | Stop |

We also recorded the primary MLX would have drawn **before forcing
it**. The same Metal draw selected that exact primary on MLX scores.
The draw was only 0.0000151 from the nearer cumulative probability
boundary on MLX. All 15 residual draws cleared their respective
boundaries by at least 0.00526. MLX's raw and filtered scores at
322 matched the earlier replay with all 322 groups supplied.

**Changing only the residual draws changed the outcome.** With the
same Metal history, forced primary and MLX hidden state, the original
MLX random keys produced 15 different residuals. Raw stop probability
fell to 0.0561% and filtered probability to 0.0739%. Both final draws
continued on that group and both stopped on the matched group. The
MLX primary draw would also have selected a different primary if left
free. This is a controlled comparison on Metal's history. The released
recording followed its own history and lasted 897 groups.

**Limits of the match.** On the [three saved alternative primaries](#korean-final-group-feedback),
both engines continued at 322 with the same Metal draws. The first
different residual was book 2, 2 and 1 respectively in descending
primary probability order. Later books already had different input
codes. Each engine computed its own Talker state. The failing group
and stop can arise on both implementations. Why the paths diverged
earlier and whether one engine is more prone to omissions remain open.

**Checks.** Six isolated optimized CLI invocations took about 25 s
combined, excluding the build. The released control recovered its
recorded group, next choice and scores. The compiled frame used the
tag's categorical sampler for native keys. For Metal draws a local
adapter supplied the recorded Float32 value at the inverse CDF after
the original filtering. The separate per-pass path agreed on all
90 residuals and all six embedding sums. An independent calculation
verified the draws on 102 score rows, including the unforced primary
and next query in each run. No alternative was decoded to speech.

Private run `ko-mlx-final-dec21-01` at `ef2ef5fd` binds 41 files
(inventory SHA-256 prefix `99643694def70c43`). The source check
bound the four adapter changes against `v3.2.1` (`1d0cd995`),
17 app pins, 15 package pins and the earlier MLX shader bundle.
The build used Xcode 27.3 with historical warnings. The pin was 27.2 then.
Keep the failed rounded-cache sensitivity comparison separate.

**Investigation closed.** Both engines can produce this ending given
the same history and draws. Keep the predictor, sampling thresholds
and EOS policy unchanged.

### Where the readings ended

Sentence and seed positions are one-based. The attention estimate
requires three consecutive visits within a sentence. The last column
is the filtered probability of EOS on the native Metal prefix at the
final query. A frame is 80 ms. The final query emits no audio.

| Passage, seed | Sentence alerts on 3.2.1 → Metal | Last sustained sentence on Metal | Frames from text end marker to stop | EOS |
| --- | --- | ---: | ---: | ---: |
| 1, first | Refused → 3 | 8 | 450 | 99.45% |
| 1, second | 0 → 0 | 11 | 598 | 1.63% |
| 2, first | 0 → 2 | 9 | 327 | 45.04% |
| 2, second | Refused → 0 | 11 | 792 | >99.99% |
| 3, first | Refused → 6 | 6 | 170 | 0.48% |
| 3, second | 3 → 4 | 7 | 261 | 93.70% |
| 4, first | Refused → 0 | 11 | 634 | >99.99% |
| 4, second | 0 → 7 | 4 | 44 | 94.53% |

The trailing layout delivers the first target token at query zero
and the text end marker at query `targetTokens`. Every stop came
after that marker. Receiving the text does not guarantee reading it.
The five-head estimate reached the last token of sentence four on
the shortest take, but stopped eight token positions short of the
end of sentence nine on passage 2. The one- and nine-head estimates
agreed on the sentence in both cases. On passage 3, first seed, the
brief entry into sentence six remains sensitive to the head count.

The independent sampler reproduced all 5,554 recorded decisions
using native FP16-cache scores. With native FP32-cache scores on
the same prefixes, ten earlier primary choices differed across five
histories. No stop moved on those fixed prefixes. On the shortest
history even the earlier primary decisions agreed. These checks
leave the earlier frame 537 discrepancy on a separate section open.

### Text sensitivity near the stop

The dense FP32 replay first matched the earlier dense logits,
attention winners and masses exactly. For each alerted take we
reversed the interior tokens of its last sentence without an alert,
then separately those of the following sentence. The other seeds
without alerts used the same boundaries as their affected peers.
Keep all audio codes fixed. Measure mean total variation of the raw
next-code distribution in the 12 audio frames preceding the stop,
or preceding sustained entry to the following sentence on controls.
Exclude the stop query. Earlier logits were identical up to the
first changed input.

- Passage 4, second seed gave 0.524 for the current sentence and
  0.004 for the following one. Its other seed gave 0.373 and 0.005.
- Passage 2, first seed gave 0.641 and 0.006. Its other seed gave
  0.711 and 0.030.
- The current sentence had greater influence on all eight histories
  at 6, 12 and 24 frames. This also happened on complete readings.
  A small response to the following sentence is a poor alarm by itself.

Reversing the following sentence preserved all eight final stop
draws. In a separate experiment, presenting all text up front
preserved seven of eight stops. The two Metal-only cases still
stopped with probabilities of 96.95% and 34.35% respectively.
Every full-text replay would have diverged by step 22 if allowed
to select its own codes. The result concerns the recorded history
only. Both products already use trailing text for these sections.

### Which audio feedback changed the next decision

A preliminary control exchanged one recorded group with groups one
and twelve frames earlier. Exchanging just the residuals could move
the stop probability even on complete readings. Those combinations
may be inconsistent. The next test recomputed the residuals.

1. At the last emitted frame, take the three most probable **other**
   speech codes under the original Metal distribution. Exclude EOS.
   Keep the actual earlier codes. Report the mass covered by the
   three choices without renormalizing.
2. For each code, keep the recorded residuals once, then recompute
   all 15 with the original frame index, predictor seed and codebook
   draws. Check sequential decoding against a parallel calculation
   given the same preceding codes. Withhold both comparisons unless
   the recorded choice first reproduces every original residual.
3. Evaluate the next query in dense FP32. Respect its original position,
   text padding, repetition history including the substituted primary
   code, sampling policy and uniform draw. Count only an immediate
   change from stop to continuation. Never feed the predicted next
   code back. These are hypothetical changes to an input, without
   audio generation or seed substitution.

| Passage, seed | Mass of alternatives | Continuations with old residuals | With recomputed residuals |
| --- | ---: | ---: | ---: |
| 1, first | 73.18% | 0/3 | 3/3 |
| 1, second | 43.58% | Withheld | Withheld |
| 2, first | 3.97% | Withheld | Withheld |
| 2, second | 30.49% | 0/3 | 0/3 |
| 3, first | 0.45% | 1/3 | 2/3 |
| 3, second | 55.79% | 0/3 | 2/3 |
| 4, first | 58.43% | 0/3 | 0/3 |
| 4, second | 97.49% | 0/3 | 3/3 |

On passage 4, second seed the final primary code ranked 25th
with 0.0105% probability. The previous stop probability was only
0.009%. With the three alternative primary codes and the original
residuals, the next stop probability stayed between 86.9% and
88.8%. Recomputing their residuals brought it below 0.003% in
every case. The opposite seed completed the passage and retained
all three stops. There is no evidence here of an invalid draw.
A similar dependency on passage 1 has no shipped audio comparison.

Passage 2 is different. EOS already had 69.37% probability before
the last group was emitted. The recorded uniform selected speech.
On the last group, the first residual mismatch was book 8. On
passage 1, second seed it was book 9. Supplying the original earlier
codes at each depth isolated one mismatch per group. Repeating
the test one frame earlier on both Metal-only cases and their
opposite seeds reproduced the control only on passage 4, first
seed. Keep these failed controls. Do not use the earlier experiment
to infer continuation on either affected take.

The CPU calculation shared a prefix across independent query rows.
Each query saw only earlier base rows and itself. Across 51 numerical
checks, including unchanged rows and selected serial recalculations,
the largest absolute logit difference was below 0.000093 and the
largest raw total variation below 0.000013. These are FP32 checks.
The native half-precision predictor remains the control to match.

### Native Korean continuations

**Changing one group can restore missing speech. Fast QC warned
or failed on every recovery.** Keep the current
sampling policy. The [private test](testing-runbook.md#test-a-korean-continuation-at-one-of-the-last-two-groups)
checked eight first sections. These are selected histories and
choices with unequal probabilities. They cannot estimate how often
a retry would work.

#### Reproducing the predictor

At `37c9806d` the primary draws and all eight stops matched the
recordings. With production KV caches the native predictor reproduced
all 83,190 residuals in 5,546 groups, including all 240 in the last
two groups. Each comparison held the original prefix, primary code,
group index and predictor draws fixed.

| Talker KV | Predictor KV | Groups with a difference | Differing residual positions |
| --- | --- | ---: | ---: |
| FP16 | FP16 | 0 | 0 |
| FP16 | FP32 | 909 | 5,167 |
| FP32 | FP16 | 554 | 3,303 |
| FP32 | FP32 | 951 | 5,533 |

The independent FP32 computation matched native FP32 on all 16 end
groups. Five differed from production. Only the first differing book
within each group has the same earlier residuals.

- Changing only predictor KV first changed books 13 and 8 in the last
  two groups of passage 2, first seed. It also changed book 9 in the
  final group of the complete passage 1, second seed.
- Changing only Talker KV changed book 12 in the penultimate group of
  passage 4, second seed. Either change alone affected book 14 in the
  penultimate group of passage 2, second seed.

These results explain the earlier failed controls. They measure
sensitivity to precision and give no quality ranking. Keep the CPU
predictions withheld on those controls.

#### One decision at a time

At `af15d897` the test regenerated every control, replayed it with
unchanged keys and independently verified the predictor at each
intervention. Control codes, raw EOS probabilities, chunk ends and
marked PCM matched. The four repeated controls also agreed on Fast
QC and both recognizers' outputs despite different WAV file hashes.

We froze the three most probable other speech codes per intervention.
Each branch changed one primary draw. The model recomputed all 15
residuals and continued with the original later keys. EOS stayed
available. On the six eligible last groups the CPU study correctly
predicted 18/18 immediate stop or continue decisions, even though
two of those alternatives differed in their residual codes. Across
all 36 alternatives, nine differed from the FP32 residual calculation.

All 36 branches reached EOS within the original budget. Seventeen
lasted over four seconds longer, three added 0.08 to 0.88 seconds,
13 kept their original duration and three ended 0.08 seconds earlier.
All 17 longer extensions came from the five readings with
sentence alerts. Fast QC warned on 14 extensions and failed three.
No complete reading changed by more than 0.64 seconds.

Each triple follows decreasing probability of the alternative speech
codes, excluding the original and EOS. **Mass** is their combined
probability before any rescaling. The first column identifies the
passage and seed by position. **Prior** changes the penultimate group.
An alert requires the same missing units under both recognizers on
all optimal alignments, at least eight units and at least half the
sentence.

| Passage, seed | Group | Mass | Original s | Added seconds | Sentence alerts left |
| --- | --- | ---: | ---: | --- | --- |
| 1, first | Last | 73.18% | 56.48 | 29.36 / 25.60 / 26.32 | 0 / 0 / 0 |
| 1, second | Last | 43.58% | 68.32 | 0.64 / 0.08 / 0 | 0 / 0 / 0 |
| 2, first | Last | 3.97% | 49.52 | 16.56 / 13.12 / 14.32 | 0 / 0 / 0 |
| 2, first | Prior | 92.44% | 49.52 | 14.24 / 14.08 / 15.68 | 0 / 0 / 0 |
| 2, second | Last | 30.49% | 86.72 | 0 / 0 / 0 | 0 / 0 / 0 |
| 2, second | Prior | 47.69% | 86.72 | −0.08 / −0.08 / −0.08 | 0 / 0 / 0 |
| 3, first | Last | 0.45% | 38.32 | 0 / 52.32 / 45.60 | 6 / 0 / 0 |
| 3, second | Last | 55.79% | 45.60 | 32.24 / 0 / 20.56 | 0 / 4 / 1 |
| 4, first | Last | 58.43% | 72.96 | 0 / 0 / 0 | 0 / 0 / 0 |
| 4, first | Prior | 56.07% | 72.96 | 0 / 0 / 0 | 0 / 0 / 0 |
| 4, second | Last | 97.49% | 25.76 | 44.88 / 0.88 / 54.48 | 0 / 7 / 1 |
| 4, second | Prior | 55.59% | 25.76 | 46.56 / 45.36 / 0 | 0 / 0 / 7 |

On passage 4, second seed, two changes to the penultimate group
led to the same final primary code at the original position. Each
changed 14 of its 15 residuals. One reading stopped at 25.76 seconds.
The other reached 72.32 seconds. The primary code alone cannot
identify the failure.

#### Recovered speech and errors

Qwen3-ASR 1.7B and Whisper large v3 assessed every marked recording.
Of the 17 longer extensions, **15 cleared all sentence alerts**.
Fast QC warned on 13 of these and failed two. None of the 15 added
a new jointly unmatched character before the first alerted sentence.
Neither recognizer found additional repeated sequences of six
characters on any branch. The original four shipped refusals stand.

| First section | Seconds | Character edits, Qwen / Whisper | Jointly unmatched | Sentence alerts |
| --- | ---: | ---: | ---: | ---: |
| Passage 4, second seed, shipped | 71.76 | 15 / 17 | 10 | 0 |
| Original Metal | 25.76 | 183 / 180 | 176 | 7 |
| Three branches clearing all seven alerts | 70.64–72.32 | 10–19 / 13–15 | 5–7 | 0 |
| Passage 2, first seed, shipped | 76.16 | 11 / 13 | 8 | 0 |
| Original Metal | 49.52 | 79 / 74 | 71 | 2 |
| All six branches | 62.64–66.08 | 16–20 / 12–19 | 9–14 | 0 |

The denominators are 274 and 283 normalized characters, respectively.
One passage 4 continuation reached 71.12 seconds with 10 / 14 edits
and three excess pauses. All six passage 2 continuations finished
at least ten seconds earlier than 3.2.1 and had more Qwen edits.

Feeding the recognizers only audio **after the original endpoint**
reproduced all 17 sentence-alert outcomes. In the three passage 4
recoveries, both recognizers matched 154–161 of the 174 alerted
characters on every optimal alignment. On passage 2 they matched
50–53 of 53. A follow-up included the eight preceding characters
that both recognizers had deleted in the original. Five continuations
matched seven of those eight on both tracks and one matched four.
A sentence alert clearing can still leave a partial omission.

The passage 4 branch that stayed at 25.76 seconds after changing
the preceding group illustrates a scoring trap. The recognizers
returned only 98 and 97 units. All 174 units in the alerted span
remained jointly unmatched, yet zero positions were forced deletions
on both tracks. Tied alignments can change the edit label without
recovering speech.

#### Pauses and voice continuity

Every decoder stream first changed at the start of the selected
group. Limited PCM first differed zero to 38 samples later.
In marked PCM the first difference preceded the group by 64–103 ms.
The eight distinct controls and 36 branches were free of clipping
and nonfinite samples. Offline replay reproduced the click-event
counts. In all 17 longer extensions the longest interior low-level
intervals before and after limiting overlapped by at least 99.7%
of their union. Six were already in the original prefix.
The three failures had gaps of
about 4.50, 2.52 and 2.02 seconds in decoder audio itself.

We used four-second activity-based windows and two speaker verifiers.
Every extension over four seconds had a final window entirely inside
the added audio. Keep the shipped passage 3 end comparison unavailable
at 9.75% activity, below the existing 10% requirement.

- All three passage 4 recoveries scored lower than 3.2.1 on
  start-to-end similarity with both ReDimNet and WeSpeaker. Their
  endings scored higher on both against twelve same-voice openings
  from other passages. Holding the Metal opening fixed split the two
  verifiers on all three. This suggests a continuity concern.
  It does not establish a speaker change.
- Both verifiers scored start-to-end similarity lower on one of six
  passage 2 branches. Both phoneme models counted fewer vowel events
  in the four seconds after the old endpoint than before it on five
  of six branches. The windows contain different words.
- Two pitch trackers with an independent periodicity check supported
  64 of 88 distinct windows. Median pitch fell 4.10–4.97 semitones
  from opening to ending on the three passage 4 recoveries, compared
  with 0.31 on 3.2.1. The original short Metal reading already fell
  3.71 semitones. These exploratory measures cannot certify delivery,
  pronunciation, speaker identity or a newly assembled join.

#### A missed middle sentence

Both recognizers flagged sentence 7 in the 80.24-second passage 4
branch, including on the isolated extension. The independent
five-head reading estimate nevertheless reached 100% and visited
every sentence for at least three frames. Of 56 frames assigned to
sentence 7, 44 fell wholly inside the longest quiet gap. Across the 251
unflagged sentences the highest share with five heads was 28.6%.
The other partial recovery, passage 3, second seed, missed sentence
11 and had no sustained visit there.

For all 17 longer branches the independent FP32 calculation agreed
with the retained FP32 logits on the common prefix within 0.00015.
There were 16 different primary draws **after** the intervention
across 11 histories when replayed in FP32. Use the native captures
for outcomes. The attention estimate only describes fixed histories.

After observing the missed sentence, we counted 80 ms groups assigned
to each sentence. We called a group active if at least one unmarked
PCM16 sample reached the Fast QC silence floor. We also tried requiring
at least one 10 ms RMS window to reach −50, −55 or −60 dBFS. The
extremes below span all four measurements, one, five or nine attention
heads and offsets of up to two frames in either direction.

| Material | Flagged sentences | Maximum active groups per flagged sentence | Unflagged | Minimum active groups per unflagged sentence |
| --- | ---: | ---: | ---: | ---: |
| Eight first sections and 17 extensions | 24 | 13 | 251 | 28 |
| Four previously studied second sections on three other texts | 3 | 0 | 33 | 35 |

The observations reuse texts, voices and many identical prefixes.
The labels come from automatic recognition. Short sentences and
quiet speech could behave differently. No threshold follows.

#### Follow-up on Korean speech activity

The [frozen comparison](#korean-sentence-activity) tests new voices,
short turns, lower levels, inserted pauses and silenced spans.

Private study `desktop-korean-native-dec20-01` binds both native
predictor runs, all twelve optimized speech captures and their
offline checks. No new whole-project gate or human listening verdict
was collected. The original three gate errors remain open. The
released CLI does not expose matched internal draws. This experiment
cannot identify the first divergence from MLX.

## December 21 desktop validation

Private study `desktop-reading-dec20-01` started at `ad66dff8`.
It used local development material only. The previous Korean project
gate errors and all refusals still stand. There was no listening
assessment, device trial or change to samples in the product.

### Korean sentence activity

**Keep the detector offline.** Combining attention with measured audio
energy helped locate suspected omissions. It missed six joint alerts and
changed its decisions when the volume changed. Do not use it to
extend a reading, replace a take or clear a warning.

We froze the [comparison](qc.md#diagnose-repeated-readings-and-clone-references)
before generation. Four disjoint sections of 13 sentences each
contained 262–274 normalized units, including three short turns per
section. We used Sohee, Ryan and Vivian with the same two seeds,
plus one repeat per voice. These were isolated native streaming
sections. The released CLI exposes no equivalent internal trace.
The test does not compare complete Korean projects across releases.

- The optimized Metal test reproduced the decoder PCM on all 27
  histories. All three repeats also reproduced the marked PCM.
  The production sampler reproduced 25,086 draws including repeats.
  On the 24 distinct histories, switching the cache from FP16 to FP32 in
  fixed-prefix replay changed 37 of 22,524 draw choices. Both
  precisions chose stop at all 24 final positions and nowhere earlier
  on those prefixes. This cannot predict a free-running alternative.
- The CPU readout used the original codes and matched the native
  FP32 replay within the frozen limits on all 24 histories. Maximum
  logit error was below 0.000427 and maximum raw total variation
  was below 0.000058. An exponential overflow warning occurred in
  the CPU activation. All saved logits and attention weights were
  finite. Two FP32 draw choices differed. Use the readout only for
  position, and preserve the [earlier draw discrepancy](#korean-early-stops-on-retained-histories).
- The offline helper reproduced 18,660 earlier counts across 311
  positions. A separate frame loop checked 37,440 new observations
  across three head selections, four energy floors and five timing
  offsets. Repeated settings and shared passages are dependent.

We required three consecutive votes inside a sentence for a visit.
On the five-head readout, four consecutive missing votes excluded
one recording from the comparison. The remaining 299 of 312 positions
included 26 joint recognition alerts across seven readings. Both
recognizers must miss the same eight or more units on every optimal
alignment. They must account for at least half the sentence. A sentence
shorter than eight units cannot trigger this alert.

For the two rate checks, flag a missing visit or a rate strictly
below half the median of the other visited sentences of at least
eight units. Require three peers and a positive median. Each rate
counts assigned 80 ms groups per normalized unit. The active rate
counts a group only if at least one 10 ms cell reaches −55 dBFS RMS
before marking.

| Check on original recordings | Joint alerts found, of 26 | Flags on 204 other positions of ≥8 units | Flags on 69 short turns |
| --- | ---: | ---: | ---: |
| Visit only | 14 | 0 | 9 |
| Visit and elapsed rate | 19 | 2 | 11 |
| Visit and active rate | 20 | 0 | 13 |

The active rate flagged at least one joint alert in all seven affected
recordings. Five of the six misses came from one Ryan reading.
Both alignments required deletion of at least half the units on 17
of the 26 alerts. The active check found all 17. On the 13 additional
short flags, omitting the whole sentence reduced edit distance for
both recognizers in all 13 cases. Nine required at least half deleted.
These secondary alignment checks reuse the same transcripts. They
cannot confirm omissions or label the other cases false positives.

No primary activity flag fell on the 84 supported sentences where
both recognizers necessarily matched every target unit. Insertions
remain possible. Of the 18 such short turns, including unsupported
positions, nine had **13 or fewer** active groups. The
[earlier separation](#a-missed-middle-sentence) fails on short speech.
An exploratory check used complete, unambiguous timed words on 87
original sentences. All 24 in the lower quartiles by voice and length
had support and no activity flag. We ranked sentences by the 90th
percentile of 10 ms word energy. This does not establish whisper
coverage. The nine-head sensitivity checks flagged up to one
fully matched sentence.

### Korean pause and omission controls

On six preselected sources we edited only offline copies, using
the same positions in marked audio for recognition and unmarked
audio for activity. The two silence replacements leave the original
attention history intact. Compare each edit to its own original.

| Change | New joint alerts | New alerts found by visit or elapsed rate | New alerts found by active rate |
| --- | ---: | ---: | ---: |
| Silence the middle third | 17 | 0 | 15 |
| Silence the final quarter | 13 | 0 | 13 |

The active rate found all ten entirely unmatched sentences and 18
of 20 partial cases. Both misses had 17 of 34 units unmatched. Their
ratios remained 0.60 and 0.61. We also inserted a two-second pause
at the quietest group boundary in the central 40% of each recording,
holding the following vote fixed. The insertion changed no active
flags across 78 positions. It added one elapsed-rate flag on a
consistently recognized sentence.

Lowering gain by 30 dB added no joint recognition alerts. It added
15 activity flags, four on the 23 sentences with all target units
matched before and after. Keep this failure even if a different
level reference works on the same recordings.

A **post hoc** check moved the floor by the difference between
each recording's integrated loudness and the existing −23 LUFS
target. No PCM changed. This eliminated all 15 gain-related flips
but lost a natural alert. The ratio for a 34-unit sentence with
23 jointly unmatched units moved from 0.477 to 0.505. It also lost
one six-unit turn with all six unmatched. Results on the new
silenced-span alerts stayed at 15/17 and 13/13. Do not choose
between these floors using this panel.

### French audio-only Clone on fresh passages

We used the signed 3.2.1 package and the same optimized Metal CLI
at `99380f81`. The product sources, packages and project definition
were unchanged. Each engine used the same six synthetic English
Design references, two fresh French passages and two seeds. Both
delivered all 24 readings with normal stops and no Fast QC warnings.
Both recognizers matched every word on 24/24 shipped readings and
23/24 Metal readings. Qwen3-ASR reported two edits on the other
Metal reading. Whisper reported none. The two phone decoders split
on the suggested replacement on both engines.

Both speaker models ranked the intended reference first among six on
all 48 complete recordings. The average scores moved in opposite
directions. Both scores declined on eight pairs on the first passage
and three on the second. On the [two original profiles](#french-audio-only-clone-across-six-voices)
both whole-recording scores were lower on five of eight pairs.

| Scope | ReDimNet, 3.2.1 → Metal | WeSpeaker, 3.2.1 → Metal | Both lower |
| --- | ---: | ---: | ---: |
| Whole recording | 0.645 → 0.641 | 0.602 → 0.607 | 11/24 |
| Second passage, strict opening | 0.502 → 0.511 | 0.494 → 0.510 | 3/12 |
| Second passage, strict ending | 0.506 → 0.510 | 0.509 → 0.515 | 2/12 |
| Second passage, final 1.5 seconds | 0.473 → 0.485 | 0.495 → 0.511 | 2/12 |
| First passage, regrouped ending | 0.443 → 0.436 | 0.495 → 0.490 | 5/12 |
| First passage, final 1.5 seconds | 0.411 → 0.417 | 0.461 → 0.440 | 5/12 |

The [strict comparison](qc.md#diagnose-repeated-readings-and-clone-references)
required disjoint openings and endings with matched words in all
four transcripts and support from both phone tracks. Only the second
passage qualified. Both models scored Metal lower at the end on
0/4 strict pairs from the original two profiles, compared with 6/8
on the earlier texts. On these four new pairs ReDimNet rose from
0.518 to 0.535 while WeSpeaker fell from 0.524 to 0.485.

All 12 pairs on the first passage needed literal regrouping of
Whisper timing fragments. They still had matching final words.
We measured those endings separately, without inferring an opening
or cutting inside a fragment to set a word boundary. Excluding the
disputed transcription left the same five declines in 11 pairs.
The 1.5-second sensitivity windows may cut a word at the inner edge.

On one of the four additional profiles, WeSpeaker ranked another
reference above the intended one on both Metal crops and one full
final phrase. That phrase was already 1.5 seconds long, so the three
comparisons cover only two recordings. Both recognizers matched both
full readings. The same rival ranked first on both crops. ReDimNet
retained the intended reference by only 0.0006 on one ending.
Keep this voice, both seeds and both passages as controls.
The comparison is sensitive to passage and window.
No speaker loss or equivalence is established.

### German compound and final consonant

The first panel used four new contexts, Aiden and Ryan and the
[previous two seeds](#german-consonants-and-the-disputed-compound).
The 16 original requests and four spelling controls were delivered
by both engines. Aiden had one cadence warning on 3.2.1. Keep it.

| Both recognizers agree with the request | 3.2.1 | Metal 4 |
| --- | ---: | ---: |
| Entire reading, Aiden | 5/8 | 3/8 |
| Entire reading, Ryan | 3/8 | 6/8 |
| Compound at its requested position, both voices | 9/16 | 11/16 |

The two phone decoders favored the intended form over each of the
two earlier late changes on 16/16 and 14/16 shipped readings, then
15/16 and 14/16 Metal readings. Other results were inconclusive.
Neither earlier alternative nor the vowel change won on both
tracks on any normal reading. In all four deliberately altered
controls per engine the phone costs favored the supplied change.
Neither engine had any of those four controls transcribed exactly
by both recognizers. Keep the distinction between recognition and
pronunciation.

**A separate final /k/ warning needs local evidence.** A new Aiden
recognition disagreement suggested two alternatives. One removed
only the required final /k/ in the broad phone sequence. We compared
it on the same tracks across all 16 pairs. Both decoders required a
deletion at that position on two Metal readings and none on 3.2.1.
One was inside the sentence on Aiden, the other at the end on Ryan.
Both recognizers got Ryan's entire reading right. These two findings
were exploratory. A different Ryan alternative was favored on both
engines in its source pair.

Rechecking the eight older compound pairs exposed a measurement
trap. On one Metal take, removing the final /k/ lowered whole-reading
cost on both tracks, yet every optimal alignment to the original
had a direct /k/ match there. Other phones had realigned. Use
[site operations](qc.md#diagnose-repeated-readings-and-clone-references)
before attributing a whole-reading preference to one sound.

**Fresh /k/ comparison.** We froze two further contexts, before a
vowel and at the end, and paired the ordinary spelling with the
alternative on both voices and seeds. The two-word control removed
only the final /k/ in the G2P sequence in both contexts. Spelling,
stress and timing may also affect a generated reading. A control
does not guarantee which phone was spoken.

| Result across eight requests per spelling | 3.2.1 | Metal 4 |
| --- | ---: | ---: |
| Both tracks require deletion on ordinary spelling | 2 | 0 |
| Both tracks require deletion on altered spelling | 8 | 6 |
| Exact whole readings on ordinary spelling | 1 | 5 |
| Exact whole readings on altered spelling | 6 | 2 |

Both ordinary deletion signals were phrase-final on Aiden. All
32 recordings finished normally. One altered Ryan control on Metal
had a slow-rate warning. The direction reversed on fresh contexts
and the tracks disagreed on two altered Metal readings. Preserve
the original warnings. The evidence does not justify changing
German pronunciation or the shared stop policy.

### Desktop validation receipts

The committed helpers at `ab69b6d4` reproduced all 18,660 earlier
and 37,440 new Korean counts, plus the site observations from both
phone tracks on 80 German recordings. The private manifest binds
the four native captures, 1,204 cached scores and all six reports.
Another host build overlapped one capture. Use these observations
for audio analysis only. No speed or memory comparison was made.

| Run suffix after `voice-matrix-20261221-` | 3.2.1 | Metal 4 |
| --- | --- | --- |
| French Clone | `045840-084c` | `050105-0f86` |
| German compound and earlier controls | `050647-88d4` | `050814-8370` |
| German final consonant controls | `051605-8f2a` | `051710-f42b` |

All six reports completed without runner failures. All six strict
gates returned **4, NOT_ASSESSED**. Keep the three original Korean
project gate errors. Isolated checks cannot qualify whole projects.

## Korean word loss and French Clone endings

**Keep 4.0 on hold.** In the two Korean cases with a new early
ending, both recognizers agree on loss starting inside a word
before the first sentence alert. Extending a recording from the
first alerted sentence could leave that word unfinished. In French,
longer excerpts recovered the intended speaker rank. Similarity to
the reference still declined on some requests.

The December 21 follow-up used retained synthetic recordings only.
Private study `desktop-localize-dec21-01` binds the comparison plan
at `e0fafacb`, the earlier inventories and the [offline diagnostics](qc.md#locate-word-loss-and-compare-longer-endings)
at `a9cb48a5`. No synthesis, device test or human listening took place.
The three comparisons below measure different things.

### Six Korean alerts missed by activity

These are the [new Korean sections](#korean-sentence-activity),
without paired 3.2.1 recordings. We fixed eight positions before
phonetic scoring, then used all six unedited readings of each
sentence, including the other seed of the same voice. The 48 positions
come from only 18 recordings. We kept five weaker comparisons separate.
The 13 exact controls require both recognizers to match every target
unit on every optimal path. The 22 partial controls require at least
75% matched. Both control groups require complete attention support
and no recognition or activity alert.

| Sentence group | Positions | Both phone tracks fit better after removing the sentence | Both also require at least half the phones deleted | Both prefer target to a different sentence in the assigned frames |
| --- | ---: | ---: | ---: | ---: |
| Missed by activity | 6 | 6 | 3 | 0 |
| Lost after adjusting the energy floor | 2 | 2 | 1 | 1 |
| Exact controls | 13 | 1 | 0 | 13 |
| Partial controls | 22 | 2 | 0 | 22 |

The first two tests realigned each full section on both independent
phone tracks. The last used only phone midpoints in the exact 80 ms
groups assigned by the five attention heads. We compared unit edit
cost to a different sentence of the closest available phone length
from outside the passage. Ties do not count. Shifting the audio
160 ms either way changed the final column to 1/6 misses and 34/35
controls. These selected examples cannot calibrate a decision rule.

Across the six misses, 118 of 141 normalized units were unsupported
by both transcripts. That includes every unit in 36 of 52 words.
No individual unit required deletion on both transcripts across
all optimal alignments. Two required substitution. Both phone
decoders required deletion of at least half the expected sounds in
eight words. Five of those words were also entirely unsupported by
both transcripts. No word in the 319 control words met the phone
deletion condition. Individual Korean G2P readings remain uncertain.

- **Ryan, five misses on one recording.** Whisper repeated one unit
  112 times in succession. The other recognizer's longest run was
  three. Both phone decoders had at most two identical consecutive
  sounds. No active 80 ms or one-second block repeated exactly on
  the unmarked audio grid. These checks do not exclude a variable
  acoustic loop. All five alerts recurred when both recognizers
  processed shorter windows. Three met the full-section phone
  deletion condition. Preserve the uncertainty on the other two.
- **Vivian, one miss.** The two phone decoders required at least
  34 and 19 deletions respectively out of 44 phones. The alert did
  not recur on the contiguous excerpt. It spanned 57.76 seconds,
  including 592 groups between the first and last votes that were
  outside this sentence's assignment. Other speech can supply
  apparent matches. This result cannot clear the original alert.
- **Two losses after the loudness adjustment.** Both recognizers
  deleted all six units of the short turn, below the eight-unit
  alert minimum. On the longer sentence, both required deletion of
  at least 19 of 34 units. The phone minima were 59 and 56 of 80.
  Both phone tracks still favored the target over the other sentence
  in its assigned groups. Recognizable fragments can survive a loss.

The contiguous checks spanned the first to last assigned group with
two extra groups per side where available. We preserved gaps. Of 48
positions, 45 had a supported visit. None of the 35 control excerpts
triggered an alert. For a separate archive check, 34 of 36 saved
phone probability arrays reproduced the decoded sounds. Two XLS-R
arrays exceeded the two-million-cell limit. We checked only their
headers and hashes and kept the original timed outputs separate.

### First missing words against shipped 3.2.1

We verified the [eight original requests](#korean-first-sections-on-shipped-321)
and retained all four 3.2.1 refusals. The comparison covers only the
first section of each delivered pair. All eight first sections ended
with EOS. The table numbers whitespace-delimited words from one
across each section. A joint deletion must be unavoidable on both
full recognizer alignments. A partly affected word is excluded from
the count of fully deleted words.

| Passage | Words | First word with a joint deletion, 3.2.1 → Metal | Fully deleted words, 3.2.1 → Metal | Deleted units, 3.2.1 → Metal |
| --- | ---: | --- | ---: | ---: |
| 1, second seed | 98 | None → none | 0 → 0 | 0 → 0 |
| 2, first seed | 102 | None → 78 | 0 → 24 | 0 → 61 |
| 3, second seed | 97 | 72 → 60 | 22 → 30 | 72 → 97 |
| 4, second seed | 97 | None → 34 | 0 → 60 | 0 → 173 |

**Passage 2.** The earliest word with no matched units on Metal
was word 13. All three units were substitutions. The same word
had no jointly unsupported units on 3.2.1. The sustained
loss began at unit 223, the last unit of sentence 9, word 6.
The remaining 24 words all required deletion. The original alerts
started in sentence 10. On 3.2.1 the partly affected word matched
completely and no unit required deletion.

**Passage 4.** The early substitution at word 18 occurred on both
engines. The new loss began at unit 99, inside sentence 4, word 9.
Only three of the final 176 units escaped joint deletion. The last
of these leaves an uninterrupted loss of just 53 units. The first
entirely deleted word starts sentence 5. The same word and its
predecessor were fully matched on 3.2.1. Fast QC passed this Metal
recording. A terminal-only check would understate the loss.

As a separate sensitivity check, we compared each complete transcript
and each complete phone track to **every** whole-word prefix, including
the empty prefix. Each range below gives the earliest and latest
minimum across the two tracks, including ties. Intermediate positions
need not be minima. All 16 phone archives reproduced the original
phone sequences.

| Passage | Recognizer prefix lengths, 3.2.1 → Metal | Phone prefix lengths, 3.2.1 → Metal |
| --- | --- | --- |
| 1 | 98 → 98 | 96–97 → 96–97 |
| 2 | 102 → 77–78 | 102 → 72–77 |
| 3 | 71–72 → 60 | 70–71 → 56–58 |
| 4 | 97 → 33–34 | 94–96 → 27–32 |

Both phone tracks support substantially earlier endings on passages
2 and 4. They can prefer a shorter prefix even on passage 1, where
there was no joint deletion. Use passage 1 as an ending control only.
Its two recognition edit counts rose from 5 and 6 to 18 and 14.
Keep passage 3 as a shared failure that began earlier on Metal.
These observations cannot identify the exact acoustic cut, the
first divergent model operation, or the cause of the stop. Preserve
the discrepancies on earlier words and the separate delivery, pacing
and join evidence.

### Longer French Clone endings

We reproduced the [two short rank changes](#french-audio-only-clone-on-fresh-passages)
before selecting longer excerpts. Each comparison required the same
unique final words in all four transcripts, complete timing fragments,
the previous end time and phone support from each decoder. Both sides
had to reach the minimum duration. We retained all 24 pairs at both
lengths. The passages use different timing methods, so their effects
cannot be separated here.

**Both verifiers placed the intended reference first among six on all
96 longer excerpts.** The table gives mean cosine similarity to that
reference for 12 pairs per row. The last column counts pairs where
both scores declined on Metal.

| Passage and minimum | Matched words | ReDimNet, 3.2.1 → Metal | WeSpeaker, 3.2.1 → Metal | Both lower |
| --- | ---: | ---: | ---: | ---: |
| First, regrouped, 3 s | 12–13 | 0.569 → 0.557 | 0.561 → 0.555 | 6/12 |
| First, regrouped, 4.5 s | 14–17 | 0.611 → 0.599 | 0.597 → 0.591 | 7/12 |
| Second, strict, 3 s | 12 | 0.568 → 0.571 | 0.556 → 0.574 | 4/12 |
| Second, strict, 4.5 s | 14–19 | 0.610 → 0.616 | 0.575 → 0.601 | 3/12 |

On the two affected Metal recordings, the same rival remained
closest. WeSpeaker's intended-minus-rival margins moved from
−0.0245 and −0.0040 at 1.5 seconds to +0.2108 and +0.1836 at the
3-second minimum, then +0.2407 and +0.1954 at 4.5 seconds. The
longer clips contain earlier speech and can conceal a brief change
at the end. Keep both short warnings.

On eight pairs both scores declined at both longer lengths. Seven
also declined on the complete recordings, six on the first passage.
The windows overlap and some differences were below 0.001. These
counts provide no perceptual threshold or independent listening
verdict. The earlier transcription disagreement remains open.

### Verification and next desktop work

The committed helpers reproduced 2,546 Korean word records, 3,184
prefix costs and all 96 French windows. An independent calculation
verified all 1,152 comparisons with the six references. The private
inventory covers 1,459 files, including 1,232 cache artifacts.
The two French reports completed with current scoring identities
and no detected defect. Both strict gates returned **4, NOT_ASSESSED**.
The three Korean whole-project gates still returned **2, error**
for the second phone runner. Section evidence cannot replace them.

**Preserve for candidate review.** Keep both Korean losses at words
78 and 34, earlier words, the shared failure, both short French rank
changes, the seven longer declines and German and Japanese controls.
The proposed continuation survey, additional phonetic detector
validation and French seed study were retired.

Keep automatic replacement off, the 300-unit limit, production
stopping and Fast QC unchanged. A sample change still requires
RF-57 and a measured repeatability floor. No release is qualified.

## Evidence boundaries

Private study IDs are `desktop-ab-dec18-01`, `engine-cause-dec18-02`,
`dec18-zh-slew-01`, `dec18-zh-progress-02`, `dec15-02` and `dec15-04`.
The initial native receipt is `mac-core-20261218-202912-xJnqoXgY`. The
first setup and a nested-lock preflight stopped before generation in
their respective lanes. Their logs remain separate. The saved analysis
manifest identifies the scripts, inputs and aggregate outputs. No
alternate seed replaced a failed take. No speech went to a remote
service. No product settings or samples were changed for publication.

The follow-up lives in private study `desktop-resolve-dec18-01`.
Its manifest binds the analysis scripts, source receipts and local
results. The Mandarin replay is `dec18-zh-boundary-01` with native
test `mac-core-20261218-205044-hWhjF3eB`. The two offline run IDs are
`voice-matrix-20261219-020926-17af` for 3.2.1 and
`voice-matrix-20261219-021241-e846` for the candidate. All audio
was synthetic. No listening judgments were collected.

The controlled follow-up is `desktop-isolate-dec18-01`. The Mandarin
fixture `dec18-zh-branch-01` used `mac-core-20261218-213826-fUoYmnuR`.
The offline reports share the prefix `voice-matrix-20261219-`.

| Study | Released suffix | Candidate suffix |
| --- | --- | --- |
| German | `023005-0472` | `023042-52d4` |
| Japanese | `023145-d910` | `023225-8694` |
| Korean | `023432-adf9` | `023510-9cd3` |
| French | `024413-6a48` | `024453-0b31` |
| Mandarin intervention | No MLX intervention | `024143-324d` |

The private study is `desktop-progress-dec18-01`. Korean fixture
`dec18-ko-design-01` used `mac-core-20261218-220525-mqrOtNmh`
at `7766ca1b`. Mandarin fixture `dec18-zh-raw-01` used
`mac-core-20261218-220942-Kq8Nuu6o` at `32bb1fe6`. The manifest
binds the stage comparisons, head sensitivity and local sample swaps.
These are control studies without a release gate or listening verdict.
