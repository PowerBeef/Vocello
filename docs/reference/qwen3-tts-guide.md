---
status: active
owner: backend-and-platform
reviewed: 2026-12-23
summary: Qwen3-TTS 1.7B architecture, conditioning, numerical checks, timing, memory and engineering decisions for the Metal 4 engine. Includes historical 3.x research.
sourceOfTruth:
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Config.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerBatchSession.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4AudioSealGenerator.swift
  - Sources/QwenVoiceCore/Metal4TokenizerSupport.swift
  - Tests/VocelloCoreTests/Metal4HostIntegrationTests.swift
  - Sources/QwenVoiceCore/NativeInferenceBackend.swift
  - Sources/QwenVoiceCore/LongFormPlanning.swift
  - config/quality-screens.json
  - Packages/VocelloQwen3Core/Sources/VocelloQwen3Core/Contracts.swift
  - Sources/QwenVoiceBackendCore/QwenVoiceBackendCore.swift
  - Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift
  - Sources/QwenVoiceCore/GenerationSemantics.swift
  - Sources/QwenVoiceCore/SemanticTypes.swift
  - Sources/QwenVoiceCore/NativeCloneSupport.swift
  - Sources/Resources/qwenvoice_contract.json
  - scripts/qwen3_reference.py
  - scripts/qwen3_capacity.py
  - scripts/lib/quality_parity.py
  - scripts/quality_screen.py
  - scripts/qc/speech_dynamics.py
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDecoder.swift
  - scripts/qwen3_dense.py
  - scripts/qwen3_packing.py
  - scripts/qwen3_export.py
  - scripts/qwen3_precision.py
  - scripts/qwen3_precision_native.py
  - scripts/qwen3_precision_probe.py
  - scripts/qwen3_sensitivity.py
  - scripts/qwen3_targets.py
  - scripts/qwen3_teacher.py
  - scripts/qwen3_transfer.py
  - scripts/qwen3_supervision.py
  - scripts/qwen3_factors.py
  - scripts/qwen3_codec.py
  - scripts/qwen3_context.py
  - scripts/qwen3_history.py
  - scripts/qwen3_full_history.py
  - scripts/qwen3_reading.py
  - Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift
  - config/backend-risk-spine.json
  - Sources/Resources/qwenvoice_production_model_catalog.json
  - docs/audits/2026-10-17-qwen3-tts-model-research.md
  - docs/audits/2026-10-16-engine-runtime-audit.md
  - docs/audits/2026-11-11-qwen3-tts-quality-report-review.md
---

# Qwen3-TTS Reference Guide

For the current accuracy investigation, read the [direct weight comparison,
official inference stack and limits by language](qwen3-tts-weights-and-limits.md).
The [feedback hypothesis](metal4-mlx-audio-comparison.md#how-a-small-difference-can-change-a-reading)
explains how two implementations can diverge even with identical model files.
The historical parity ledger below records 3.x decisions. The [current
roadmap](../ROADMAP.md) owns any remaining work.

For model work, start with the [1.7B architecture](#what-the-17b-checkpoints-compute),
then check [prompt layout](#checkpoint-specific-alignment-decisions),
[fixed-history measurements](#how-closely-metal-follows-the-checkpoint),
[time and memory](#where-a-frame-costs-time-and-memory) and
[engineering decisions](#engineering-decisions-from-this-evidence).
The [codec guide](mimi-codec-guide.md#measured-decoder-differences-on-identical-inputs)
separates waveform reconstruction from the choice of codes.

## Model and runtime on main

The 4.0 candidate executes Qwen3-TTS on Metal 4. Public 3.2.1 uses the earlier MLX
implementation. Both read the same three [hybrid artifacts](hybrid-model.md).
On `main` the Mac app and the CLI run the [exact path](../ARCHITECTURE.md#exact-321-path), which
gives the samples of 3.2.1 on a Mac with neural accelerators. The iPhone app still runs the first Metal 4 path.
Measurements below that name a commit before December 28, 2026 describe that first path, also on the Mac.
The [product contract](../../Sources/Resources/qwenvoice_contract.json) defines the speaker
inventory, default speaker (`aiden`), variant IDs and required files. Follow
[model delivery](model-delivery.md) to check a local install or trace a receipt.

| Product mode | Qwen checkpoint | Conditioning in 4.0 |
| --- | --- | --- |
| Built-in Voice (`pro_custom`) | CustomVoice 1.7B | Speaker ID, language and optional instruction, subject to model capability |
| Voice Design (`pro_design`) | VoiceDesign 1.7B | Voice description with resolved delivery style |
| Voice Cloning (`pro_clone`) | Base 1.7B | Transcript-backed in-context learning (ICL) or speaker embedding only |

The [host](../ARCHITECTURE.md#44-synthesis-pipeline) resolves a supported request,
prepares spoken text and selects the [prompt layout](qwen3-tts-prompting-guide.md).
[`ExactSynthesizer`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactSynthesizer.swift)
on the Mac and [`Metal4Qwen3Synthesizer`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift)
on the iPhone run the 28-layer Talker and the five-layer Code Predictor. For each audio frame the
Talker supplies one code and the predictor fills the other 15. [Mimi](mimi-codec-guide.md)
converts codes to 24 kHz mono PCM. The bridge owns the staged file, marking and Fast QC.
The host retains the name `MLXTTSEngine`. No MLX package is loaded on this path.

## Sampling and reproducibility

[`Qwen3GenerationConfiguration`](../../Sources/QwenVoiceBackendCore/QwenVoiceBackendCore.swift)
and [the sampling resolver](../../Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift)
supply the host defaults. Both stages sample at temperature `0.9`, top-k `50`, top-p `1.0`
and min-p `0`. The bridge applies repetition penalty `1.05` to the Talker and `1.0` to the
predictor. The product budget is `2,048` new tokens with a two-frame minimum before EOS.
A certain budget overrun can be rejected during preparation. Reaching the cap during synthesis
also prevents publication. A refused benchmark take remains a recorded outcome.

Each request uses its supplied seed or a freshly resolved effective UInt64. On the Mac the
exact path draws everything from one Threefry key of that seed, as 3.2.1 did. A seed of 3.2.1 therefore
gives the samples that 3.2.1 gave on a Mac with neural accelerators. On other chips 3.2.1 itself could give others.
The iPhone engine uses Philox4x32-10 on the GPU and a second seed for the predictor, which the
[bridge](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift) derives by wrapping addition of
`0x9E37_79B9_7F4A_7C15`. There a seed of 3.2.1 gives another reading. Keep benchmark seeds fixed and compare like-for-like runtime identities.
Record the request kind, sampling receipt, model revision, prompt mode and build alongside
any reproducibility claim. Keep private inputs local.

## Language handling on main

Speech language and interface language are independent. Trace `GenerationSemantics.qwenLanguageHint`
with the spoken text, explicit hint and effective reference transcript, then check
`Metal4Qwen3PromptAssembler.resolvedLanguageIdentifier`. For automatic or Chinese selection,
a configured dialect speaker can resolve to a dialect token. Plain automatic selection has
no explicit language ID. The current product inventory lives in the contract and
`Qwen3TTSRuntimeProfile`. See the [prompting guide](qwen3-tts-prompting-guide.md)
for the ICL target boundary and user-text handling.

## Batch execution and checks

[`NativeInferenceBackend`](../../Sources/QwenVoiceCore/NativeInferenceBackend.swift) selects
a width of one on every device, so the apps send the lines of a batch and the segments of a long
text one after the other, each with its own seed and the streaming steps of a single take.
`Metal4GenerationBridge.runBatch` still takes several requests for tests. Preserve request order and
the publication barrier of each request there. `ExactSynthesizer` speaks them in turn, and the first
path can run up to four rows at once.

```sh
scripts/dev.sh test --metal --only Qwen3SynthesizerMetal4Tests
scripts/dev.sh test --metal --only TalkerBatchAndHibernationTests
scripts/dev.sh test --only RequestLocalSamplingPolicyTests
```

These exercise synthetic and deterministic behavior. For changes that could alter samples,
follow the [RF-57 evidence rules](tooling-and-evidence.md) before changing behavior.

## What the 1.7B checkpoints compute

### Evidence and scope

This section applies to the 12 Hz family on local `main`. The public
[technical report](https://arxiv.org/html/2601.15621v1) describes the model family
and training. The published configurations and the implementation at
[QwenLM/Qwen3-TTS `022e286b`](https://github.com/QwenLM/Qwen3-TTS/tree/022e286b98fbec7e1e916cb940cdf532cd9f488e)
resolve shapes, control tokens and generation behavior. The installed tensor headers,
product code and repeated measurements establish what Vocello actually runs.
Keep these levels of evidence separate.

| Upstream configuration | Product artifact | Conditioning that makes it distinct |
| --- | --- | --- |
| [CustomVoice](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/blob/0c0e3051f131929182e2c023b9537f8b1c68adfe/config.json) | `pro_custom` | Nine learned speaker IDs, two dialect mappings, optional instruction |
| [VoiceDesign](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign/blob/5ecdb67327fd37bb2e042aab12ff7391903235d3/config.json) | `pro_design` | Description and target, no learned speaker row in the prompt |
| [Base](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base/blob/fd4b254389122332181a7c3db7f27e918eec64e3/config.json) | `pro_clone` | Speaker encoder and optional paired transcript and reference codes |
| [Tokenizer 12 Hz](https://huggingface.co/Qwen/Qwen3-TTS-Tokenizer-12Hz/blob/7dd38ad4e9bad454aae9cd937d0cd577604fe229/config.json) | Shared codec | 24 kHz mono, 1,920 samples per code group |

The [reference runner](../../scripts/qwen3_reference.py) first verifies every
catalog file. It compares sorted compact JSON SHA-256 values with the linked
configurations after removing only `quantization` and `quantization_config`
from the three top-level model configs. It also checks the unchanged codec and
[generation configuration](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/blob/0c0e3051f131929182e2c023b9537f8b1c68adfe/generation_config.json) in **every** folder.
The fields agree for all three hybrids. This establishes configuration identity.
The production catalog separately covers the converted weights. Comparing the
hybrids with one another does not test fidelity to unconverted BF16 weights.
The [December 21 tensor comparison](qwen3-tts-weights-and-limits.md#what-conversion-changed)
measured the change from each verified parent across all 251 quantized
matrices and checked every other tensor for exact equality after layout conversion.

### Reconstruct the unchanged parent before testing any update

These optional research commands use the three official revisions above
in `build/private/qc/PRIVATE/parents/{pro_custom,pro_design,pro_clone}`.
They never fetch files, install models or alter the production catalog. The
local parent weights were [removed on December 26, 2026](privacy-storage.md#safe-cleanup-and-recovery).
Get approval for any new download. Use a clean Mac checkpoint, check worker and
host ownership and run one command at a time. Allow room for three new local
safetensors files in the ignored research area.

```sh
PYTHON="$(python3 scripts/select_python.py)"
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_export.py --source PRIVATE --session PROBE probe
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_export.py --source PRIVATE --session PACK --arithmetic away export
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_export.py --source PRIVATE --session PACK --arithmetic away replay
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_precision.py --source PRIVATE --transport PACK --session CHECK
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_supervision.py --source PRIVATE --session LABELS
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_supervision.py --source PRIVATE --session DRY --transport PACK
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_supervision.py --source PRIVATE --session FACTORS --transport PACK --factors-from DRY
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_supervision.py --source PRIVATE --session SMALL --transport PACK --recipe small
```

Probe a fixed sample under each arithmetic variant of the
[MLX affine conversion](https://github.com/ml-explore/mlx/blob/main/mlx/ops.cpp).
The December 16 reconstruction used `away` for all three files.
It uses division and rounds halfway cases away from zero when computing
the zero point and codes. The command's default, `division`, uses
nearest-even rounding. Supply the original method on replay. For a
different source, check the probe before selecting a method for the
entire export. Recreate each mixed layout,
transpose the 38 Base speaker convolutions, and verify tensor contents,
reconstructed file hashes, tokenizer files and generation settings. The
export and replay commands return 1 for any differing weight file and 2
for a failed check. A mismatch remains a different conversion baseline.
Never silently substitute deployed bytes. The files exclude the rest of
the app package and cannot be activated by the study.

The precision study uses one CPU FP32 implementation. It compares the
BF16 source, installed mixture and emulated uniform Q8 on all five
conditioning paths. Compare the reconstruction against the installed
weights separately. Fixed histories exercise both the leading distribution
and all 15 residual distributions with identical earlier codes. Track
probability differences and changes in first choice. This cannot measure
speech preference, memory on an iPhone or the quality of free generation.

The supervision check uses the verified local PyTorch interpreter, with
no new runtime requirement for Vocello. Run without `--transport` for a
label and forward-pass audit. The [upstream training example](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/finetuning/sft_12hz.py)
and [causal loss](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/loss/loss_utils.py)
make it important to audit shifts explicitly. Mask prompts, reference frames
and right padding. The final prefix state predicts the first new primary code.
The last generated group predicts one EOS. Each residual head sees only
earlier codes from the group, together with its preceding Talker state.

Only a byte-identical transport enables the synthetic optimizer check. It
uses one artificial two-group example and 25 steps on the Built-in parent,
updates only rank-eight query and value adapters in the 28 Talker layers,
replays a step after restoring the optimizer and compares merging, BF16
rounding and repacking. The stop is deliberately artificial. The process
discards every update. No speech corpus, trained model, quality conclusion
or release authorization follows from this check.

The CPU exercise keeps six conditions separate. A reads the installed hybrid,
B the BF16 parent and C the unchanged reconstruction. Require exact A/C
logits and greedy behavior. D emulates uniform Q8 on the same CPU. E
records the adapter, FP32 merge and BF16 rounding. F uses the same hybrid
recipe as C after rounding the changed matrices. These are arithmetic checks.
A native D or F generation experiment requires its own approval and screen.

Before the optimizer runs, check the gradients of the primary and residual
losses separately. Each must reach all 56 initially zero B matrices. For
each loss, compare a directional derivative with centered differences at
two step sizes. Require both relative errors within 3% and unchanged
logits after restoring B. This checks one direction per loss on CPU.

All recipes use the same synthetic example. The original stress exercise
starts at 0.0002 with alpha 8. The smaller step starts at 0.00001 with
alpha 16. Use `--recipe slow` for the smaller step with alpha 8 or
`--recipe scaled` for the larger step with alpha 16, with a new session
per run. All use rank eight and scale the update by alpha divided by rank.
Inspect code matches, stop decisions and greedy feedback even if both
objectives fall. Exit 0 for a dry run means both losses fell and numerical
checks passed. It says nothing about speech quality. Per matrix, compare
the FP32 change against BF16 rounding and against the difference between
dequantized exports. Track changed Q8 codes, scales, offsets and neighboring
weights. Also apply the changes to the same normalized activations from
the unused synthetic trailing-text case. Zero denominators stay undefined.

To separate repacking loss from limited learning, repeat a named exercise
with its original recipe, a fresh session and `--factors-from DRY`. Require
the same parent export, Torch lock, forward checks and exact numerical
exercise before testing the alternative. In memory only, apply the
unmerged rank-eight factors to the installed hybrid. Compare FP32 factors
with factors rounded to FP16 and widened before multiplication. Count the
storage for one parent and measure the output of the two matrix products
on the same saved activations. This does not time FP16 arithmetic or
implement a product loading path.

Compare forced code hits and greedy feedback on the exercise. Also
check seven next-group decisions and 90 residual decisions on an unused
six-group trailing-text history. Restrict primary choices to speech and
allow the end token only after the first two groups in this test.
Report shifts in probability and stop behavior without assuming the
unchanged synthetic history has a correct target. No trained weights
survive this optional check.

### Locate precision effects on recorded code histories

Start from the verified unchanged Built-in reconstruction and the
[27 generated histories](testing-runbook.md#repeat-only-the-cpu-checks).
Use a clean checkpoint, the project interpreter and the same worker
and host checks. No new Metal build or generation is required.

```sh
PYTHON="$(python3 scripts/select_python.py)"
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_sensitivity.py --source PRIVATE --transport PACK \
  --capture dec15-04 --trace trace-dec14-01 --trace endings-trace-dec14-01 --session NEW
```

The retained receipts, native results, exact tokenizer inputs and recorded
codes must replay first. Compare the BF16 and installed Talker with all
earlier codes held fixed. Keep sampling-policy differences separate from
raw first choices. The extra native FP32 comparison checks the installed
CPU control. A control draw discrepancy returns 1. An invalid input returns 2.

For each history, use the first group, the groups one and two thirds of
the way through and the last real group. Exclude the stop row. Compare
all 15 residual distributions with the parent on the same earlier codes.
Switch only the preceding Talker state or only the predictor to see how
they contribute. With the deployed state fixed, then try Q8 for the input
projection, output heads, attention, feed-forward layers, both layer sets
and the entire predictor. Use the same rounding as the matched conversion.
Use a temporary uniform Q8 reconstruction to compare higher Talker
precision separately and in combination with predictor precision. The script
checks for 4 GiB of temporary space. Plan for that space above the
[local reserve](privacy-storage.md#local-storage-limits). Compare stop probabilities and terminal decisions
at the recorded positions. This is a fixed-history check, so changes at
later positions do not estimate how free-running speech would end.
Bytes describe the extra weight payload for one model. Resident memory,
latency and audio quality require their own tests. The decoder never runs
in the comparison. All histories are Korean or Japanese Built-in cases.

### Compare smaller changes at fixed weight sizes

Repeat the sensitivity command above with a new `--session` and add
`--options-from FIRST` where FIRST is the original sensitivity session.
Use the same parents, export, capture and traces. Verify every original
row before choosing any assignments. This CPU study changes no installed
tensors and writes only diagnostics in the new folder.

For the 51 predictor matrices, try all attention layer subsets, all
projection families across layers, each complete block, individual
attention and feed-forward matrices and the original component tests.
All assignments keep the deployed Talker state. Count only the extra
packed matrix bytes per parent. At each size limit, minimize mean total
variation from the BF16 parent across the same four earlier positions
per history. Break ties by size then identifier. Test the selected
assignments at four disjoint positions in each history, the odd eighths
of the recorded code groups rounded down. Keep all four original and
four new positions distinct. Inspect both languages and the changes
in first choices as separate outcomes.

For the leading code, separate the two text projections and the output
matrix from the full Talker variant. Use the same seed and recorded
history at every position. All checks reuse scripts and speakers.
Different positions do not give an independent test of speech, speed
or memory. They can suggest a smaller comparison before any change to
the app, weights or registered sample generation.

### Test higher precision on the same Mac backend

After a byte-identical PACK export, use a separate optimized native
control with **no traces** at the same clean commit. This research
fixture needs several GiB of additional private space. Check host and
worker ownership before the sequence. Run on a supported Mac only.

```sh
PYTHON="$(python3 scripts/select_python.py)"
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_reference.py --session native-control-01
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_precision_native.py --source PRIVATE --export PACK --baseline native-control-01 --session q8-01
QVOICE_LEAD_ONLY=1 "$PYTHON" scripts/qwen3_precision_native.py --source PRIVATE --export PACK --baseline native-control-01 --session q8-01 --replay
```

Build an isolated Q8 fixture from the fixed BF16 sources with the same
group size and rounding. Keep the non-linear tensors and tokenizer.
The repository's Qwen reference test reads only symbolic inputs. Its
ten comparisons use the same five conditioning cases and two KV
precisions. Report the first two feedback groups separately from the
fixed primary steps. A changed greedy code fails the corresponding CPU
comparison even when the maximum logit difference is small. Replay
rechecks the saved optimized test receipts and CPU calculations without
Xcode. No speech, activation, sampler change or product qualification
follows. Native latency, iPhone memory and quality remain separate.

### When a training trial is worth running

Use the [fine-tuning decision roadmap](qwen3-fine-tuning-decision.md)
for the order of work, cost limits, comparison arms and stopping rules.
The December 17 source review closed this supervised proposal.
Keep the existing weights unless a new source qualifies for a trial.

The [preference and synthetic teacher investigation](qwen3-preference-research.md)
considers a separate way to compare newly generated performances across
all three parents. The [two-seed pilot](qwen3-preference-pilot.md)
found limited wording gains. It did not establish improvements in
pronunciation, identity or delivery. The [follow-up checks](qwen3-preference-pilot.md#follow-up-on-the-four-limitations)
retained 26 potential Built-in reference pairs and no Voice Design
pairs. The [Japanese enrollment check](qwen3-preference-pilot.md#japanese-enrollment-diagnosis)
separated two spelling-only matches from two likely changes in
pronunciation and five disputed cases. The [fresh Japanese study](qwen3-japanese-follow-up.md)
added four candidates, bringing coverage to 30/90 combinations across
all ten languages. These are diagnostic recordings only. The
preference experiment ended without sufficient support for training.

The synthetic optimizer check verifies numerical plumbing. It supplies
no training speech. Keep the three parents separate. The proposed first
trial uses CustomVoice only if each training example matches its intended
Built-in identity. Keep a private record of the source revision, hashes,
speaker permissions, permitted use, storage and deletion terms, planned
processing location and all parent transformations. Neither a model
license nor a similar-sounding recording establishes a speaker match.

1. Reproduce a narrow error on fresh development text with two independent
   measurement families. Check the prompt, labels, inputs, decoding and
   [measurement controls](voice-controls.md) first. If a small logic
   change can explain the result, test it before proposing training.
2. For Built-in, plan separate targeted and retention examples for all
   nine voices across ten languages. Preserve neutral and instructed
   delivery. Never substitute another voice to fill an empty cell.
   Exclude the public QC recordings, earlier test takes, reserved text
   and audio whose required permissions are missing.
3. Keep text families and recordings disjoint across training, tuning
   and confirmation. For a later Design trial, hold out descriptions
   and combinations of traits. For Base, hold out speakers and compare
   both Clone routes on the same sources. An identity improvement and
   a wording loss must stay visible together.
4. Agree on the data, compute and cost limit before a run. The initial
   proposal is rank eight on CustomVoice query and value matrices,
   checking the first 25 updates and stopping at two epochs or 250
   updates, whichever comes first. This is an experiment proposal.
   A numerical success gives no authorization to train on recordings.
5. Compare the original, reconstruction and resulting export separately.
   Register the [paired screen](qc.md#paired-screens-for-a-change-that-alters-samples)
   and repeatability measurement before changing samples. Require the
   intended benefit on fresh free-running speech and acceptable results
   in each preserved cell. Missing evidence stays open. Keep device
   memory, speed, marking, stability and release checks separate.

### Training and what it predicts about failure

Qwen describes multilingual pretraining on over five million hours, higher-quality
continued training, then longer sequences (8,192 to 32,768 tokens). Later stages
use preference pairs, rule-based rewards and speaker adaptation. The codec
combines a WavLM-guided semantic code with 15 residual codes trained to
reconstruct acoustic detail. Neither stream is a transcript or a literal pitch
track. Distortion in the residuals can change intelligibility, and changing
the first code can change timing and timbre. [Report sections 2.2 and 3](https://arxiv.org/html/2601.15621v1)

The 12 Hz checkpoint runs a causal codec at **12.5 groups/s**. At 24,000 samples/s
this gives **80 ms per group**. Its 16 indices at 11 bits each imply about
2.2 kbit/s before framing or entropy coding. The 25 Hz model in the same paper
has a different tokenizer, diffusion stage and vocoder. Its lookahead and
long-form scores do not describe these checkpoints. Table 10 tests a specific
voice on long Chinese and English text. It leaves Korean long takes and Japanese
endings open. [Report Tables 2 and 10](https://arxiv.org/html/2601.15621v1)

### One frame from text to audio

```text
target + optional instruction or transcript
   │  text IDs → embedding → two linear layers with SiLU
   │  codec controls + optional speaker → aligned row addition
   ▼
28 Talker layers → normalized hidden state → 3,072 logits → legal IDs → code 0 or EOS
   │                                                               │
   └─ hidden state, embedding of code 0 ─────────────────────────────┘
           │
           ▼
      5 Code Predictor layers, repeated for each of 15 residual books
           │                                     │
           │  16 book-specific embeddings        │  16 integer IDs
           ▼                                     ▼
      sum + next text row or pad           split RVQ → causal decoder
           │                                     │
      next Talker step                     1,920 samples at 24 kHz
```

An end-of-sequence (EOS) step terminates before another audio group. Predictor
history starts over **inside each group**. Talker and decoder histories
continue across groups. A chunk boundary for audio delivery is independent
of the model's text boundary. Clearing a history to save memory can change
all later outputs.

| Property | Talker | Code Predictor |
| --- | --- | --- |
| Residual width, FFN width, blocks | 2,048 · 6,144 · 28 | 1,024 · 3,072 · 5 |
| Q heads, KV heads, per-head width | 16 · 8 · 128 | 16 · 8 · 128 |
| Position encoding | Three axes, sections 24/20/20, interleaved | One axis per group |
| Rotary base, RMS epsilon | 1,000,000 · 1e−6 | 1,000,000 · 1e−6 |
| Head | 3,072 outputs | 15 distinct heads, each 2,048 outputs |
| Input state | 151,936-row text table and 3,072-row codec table | Biased 2,048 → 1,024 projection plus separate residual embedding tables |

The predictor's attention is **2,048 wide even though its residual stream is
1,024 wide**. Deriving its head dimension from hidden size divided by query
heads halves the expected width. Both stacks apply per-head Q/K normalization,
rotary position, causal grouped-query attention with adjacent pairs sharing KV,
residual addition and a gated SiLU feed-forward network. For an unpadded
one-dimensional prompt the Talker's three positions coincide, so ordinary
split-half rotation is an independent check. This simplification does not test
arbitrary three-axis inputs or padded batches.
[Attention and rotary implementation](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L526-L787) ·
[Predictor projection and heads](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1276-L1346) ·
[Generation loop](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1655-L1706)

At each predictor step retain all earlier residual codes for that group.
The first predictor call has two input rows. Subsequent calls add one row.
For feedback the model adds the 16 **Talker-width** embeddings with the
next projected text row, falling back to TTS pad after the tail. The audio
decoder uses separate codebooks. Changing one embedding table or sharing
one residual head across indices breaks this contract.
[Reference implementation](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1660-L1720) ·
[Metal implementation](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift)

### What the published scores can tell us

The [model card](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base)
positions Base for cloning with a short reference and lists each speaker's
native language for CustomVoice. That describes supported inputs. It does
not predict the error rate of a particular voice, language or sentence.
For the three checkpoints, keep these distinct questions in a review.

| Question | External evidence | Consequence for local validation |
| --- | --- | --- |
| Does resynthesizing known codes preserve audio? | Qwen reports STOI 0.96 and speaker similarity 0.95 in its codec reconstruction study. | Reconstruction never asks the Talker to choose a word. Use it to isolate codec changes. |
| Does CustomVoice read a target correctly? | The 12 Hz 1.7B column reports 0.899 for English, 4.924 for Japanese and 1.741 for Korean on its target-speaker task. The long-text evaluation used Aiden on Chinese and English only. | Preserve per-language and per-speaker breakdowns. Include sentence and tail coverage in long Korean. Never apply a published WER to the project's own CER thresholds. |
| Does a designed voice follow its instruction? | The paper evaluates description match and response accuracy separately on English and Chinese. | Keep instruction adherence, spoken text, identity and within-take consistency separate. A different speaker across independently designed takes is possible. |
| Does a clone keep its speaker across languages? | The Base cross-language comparisons include English, Mandarin, Japanese and Korean. | Report each language pair separately. French needs separate evidence. |

Sources for the measurements are [Qwen Tables 4, 7, 8, 9 and 10](https://arxiv.org/html/2601.15621v1).
The scores above use the authors' metrics and units. Read the actual
12 Hz, 1.7B column. For example, the Japanese 3.88 highlighted in the
surrounding text comes from the 25 Hz, 0.6B column. Table 10 gives 2.356
and 2.812 on long Chinese and English for 12 Hz, 1.7B. The published
results cannot set a margin for a Vocello acceptance test.

A [separate study of 1.7B Base](https://arxiv.org/html/2610.23678v1)
compares ICL and speaker vectors in BF16 across four English domains.
Correct reference words helped timbre matching. Inaccurate short
transcripts hurt ICL, and timing and identity did not always favor the
same conditioning. For a local comparison hold the authorized reference,
text and language fixed. Verify reference preparation, transcript match,
reference code count, prompt cache identity and priming before changing
sampling. A transcription check cannot establish that the voice is right.

## Checkpoint-specific alignment decisions

### Text, speaker and time alignment

An instruction is a separate user turn. The assistant header contributes
three IDs. Remove the five closing and new-turn IDs from the target and
the two closing IDs from a reference. Do the slicing on token IDs. Vocello
normalizes to NFC and neutralizes recognized control tokens first.
[Upstream templates](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L269-L286) ·
[Prompt assembly](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L2085-L2240) ·
[Vocello templates](qwen3-tts-prompting-guide.md#prompt-path-on-main)

| Stage | Required layout or deliberate choice |
| --- | --- |
| Codec control | Auto uses `2155, 2156, 2157`. Explicit uses `2154, 2156, language, 2157`. Pair each with TTS pad. |
| Dialect | Eric and Dylan map Auto or Chinese to Sichuan 2062 and Beijing 2074. Explicit Japanese 2058 or Korean 2064 remains explicit. |
| Speaker | Append one speaker ID embedding for Built-in or one projected speaker vector for Base. Voice Design uses its description. |
| Track boundary | Add TTS BOS 151672 to codec pad 2148. Keep TTS EOS 151673 distinct from codec EOS 2150. |
| Full text | Project all target rows and TTS EOS over codec pad. Pair codec BOS 2149 with TTS pad 151671. |
| Trailing text | Pair the first target row with codec BOS. On subsequent audio steps add the remaining text rows, TTS EOS, then TTS pad. |
| Full ICL | Place reference text before target and TTS EOS. Follow with codec BOS and the 16-way sums of reference frames, each with TTS pad. |

The [host language resolver](../../Sources/QwenVoiceCore/GenerationSemantics.swift)
runs **before** this table applies. An explicit supported hint wins.
Under Auto, detection uses the target text, including for Clone. With
no detection, Built-in Voice falls back to English with the applicable
diction policy. Design and Clone fall back to Auto. The assembler only
sees the resolved value. A CustomVoice test supplying Auto directly can
therefore exercise a different path from the same request through the
app. The [registered fallback comparison](../../config/quality-screens.json)
had only seven of the required 24 undetected examples and did not justify
changing the fallback.

The public Python wrapper defaults to full text for
[Voice Design and CustomVoice](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L637-L749)
and interleaving for [Base](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L470-L490).
The core also supports [full ICL](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1968-L2027).
Vocello chooses full ICL. It trims leading target whitespace and adds one
space unless the first letter is Han or kana. Speaker-only cloning and
long-form Built-in and Design use trailing text.
The [application policy](qwen3-tts-prompting-guide.md) chooses the actual layout.
Do not infer it from the playback streaming flag. With trailing text a consumed
row is no longer presented directly. Its later influence depends on the
cached history. A sentence alert warrants a fixed-history sensitivity check,
not a conclusion that the words were lost at tokenization.

[Qwen's processor](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/processing_qwen3_tts.py#L36-L72)
uses the [Qwen2 tokenizer](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/models/qwen2/tokenization_qwen2.py#L167-L188).
The current generated tokenizer permits one to three digits in the initial
split and omits 96 of 151,387 merge rows beginning with a number sign.
The split alone does not prove a changed final ID. The registered correction
`e41e265d` matched 401 offline vectors per input format, yet gross failures
rose from 26 to 85 and affected refusals from one to three. Keep the existing
recipe and [the decision record](qc.md). Require new preregistration and
a noise floor for any new sample-changing candidate. Never substitute a
token match for a speech comparison.

### Generation policy

[Qwen's generation code](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L2029-L2066) suppresses
the last 1,024 Talker outputs with one exception for EOS. Only 0–2,047
are legal speech codes. The two-frame minimum delays EOS eligibility.
The residual heads predict only 0–2,047. A mistaken sample over the whole
3,072-way head would feed control IDs into the codec. Compare all raw logits
for kernel fidelity, then compare probability mass only on the legal domain
for a given step. Account for temperature, top-k and repetition separately
when analyzing a real draw.

The [public wrapper](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L287-L351) merges call arguments,
model generation settings and fallback defaults. The checked file sets an
8,192-token limit, the wrapper fallback is 2,048 and the core signature
uses 4,096. Vocello keeps a product bound of 2,048 groups, at most 163.84
seconds of code time before any reference, end or publication policy.
A model's training context and a safe output budget are different limits.
Lengthening the cap cannot recover a missing sentence at a normal stop.

Keep temperature, top-k, top-p and repetition defaults above. The GPU uses
two request-local random streams. A small change around a rank cutoff or
cumulative sampling boundary can pick a different code. Its entire residual
stack and the next Talker input may then differ. Compare logits on fixed
histories before attributing a changed waveform to numerical error.

## How closely Metal follows the checkpoint

For the shipped CLI comparison, see [what changed between MLX and Metal 4](metal4-mlx-audio-comparison.md).
It separates slow reading from waveform warnings and tests the first
residual code where the two samplers diverge on the same scores.

### Independent checks on the 15 December Mac checkpoint

The [installed reference procedure](testing-runbook.md#independent-qwen3-calculation)
uses a dense NumPy forward pass on the CPU. It unpacks the verified hybrid
tensors, calculates the two conditioning tracks from known IDs and evaluates
causal attention over the complete prefix. Metal uses the shipping Swift
assembler and incremental caches. Each of five prompt layouts produced
two complete greedy groups at each of two cache precisions. All **320 / 320**
code positions agreed. These are 160 positions checked twice. Across 20
selected rows per precision through step 128, the largest discrepancies were

| KV storage | Max absolute hidden error | Max absolute logit error | Max raw legal total variation |
| --- | ---: | ---: | ---: |
| FP32 | 0.000096 | 0.000063 | 0.0000096 |
| FP16 | 0.0871 | 0.0366 | 0.00249 |

These are rounded upper bounds for `dec15-01` at `f13d06ed`. Values stayed
within the limits set before that test. The tokens, ICL codes and speaker
vector were synthetic. The installed Metal suite separately exercised
the codec, speaker encoder, marking, batching and historical reference
fixtures on `913e7f40`. All 119 package tests ran and passed on this Mac,
including 16 installed-model tests. Check exact build identity for any
new performance or promotion decision.

At `15dade6e` the [CPU replay](testing-runbook.md#repeat-only-the-cpu-checks)
verified all four saved results in 28–31 seconds each on this Mac.
A fresh capture without histories (`dec15-05`) took 42 seconds including
the optimized test. Recalculation took 26 seconds. All ten sets of
fixture values agreed across all five captures after JSON parsing.
The byte digests of the JSON captures differed. Use the exact digest
within a run and the parsed arrays to compare numerical values across runs.

### Replay actual histories before changing precision

At `1edc047a`, `dec15-02` held the recorded codes fixed on 18 Japanese
and nine Korean histories from Built-in Voice. These development examples
include reused text, long sections and a reconstructed stopped attempt.
They are not independent speech trials. Every prefix included all earlier
16-code groups. Each calculation evaluated 11,209 groups plus 27 end
positions, including every step of the two slow Japanese draws.

Rebuilding the prompt from the verified vocabulary and merges reproduced
all 27 chat-token digests. The full Qwen2 split and merge rules gave the
same IDs on these inputs. This rules out that tokenizer difference for
these histories only. Metal FP16 KV reproduced all first logits and the
per-step statistics. An independent CPU implementation of Philox and the
filtered categorical draw then reproduced **11,236 / 11,236** recorded
Talker choices. No recorded choice fell outside support, and neither
Metal path had a tie across the top-50 boundary.

For each alternate distribution, use the **same Metal uniforms and
policy**, including signed repetition penalty, EOS eligibility and
inclusive top-k. Total variation (TV) is half the sum of absolute changes
in probability, averaged over steps. Here the raw domain comprises the
2,048 speech codes plus EOS before filtering. A TV of 0.001 means that
0.1% of probability mass moved. The number of changed inverse-CDF draws
can be different.

| Computation vs recorded Metal FP16 KV | Mean raw TV | Mean filtered TV | Top token changed | Draw changed |
| --- | ---: | ---: | ---: | ---: |
| Metal FP32 KV | 0.000239 | 0.000251 | 2 | 27 |
| CPU, dense FP32 | 0.000239 | 0.000251 | 2 | 27 |
| MLX Audio, incremental FP32 | 0.000367 | 0.000384 | 2 | 33 |
| MLX Audio, incremental BF16 | 0.012981 | 0.013683 | 210 | 427 |
| MLX Audio, full sequence FP32 | 0.001856 | 0.001944 | 22 | 102 |
| MLX Audio, full sequence BF16 | 0.011604 | 0.012207 | 182 | 401 |

[Repeat the CPU calculation](testing-runbook.md#recompute-the-entire-talker-on-selected-histories)
on the original saved histories, optionally selecting only a few for the
dense comparison. At `ed868207` the full `dec15-02` calculation took
114 seconds on the M6. Selecting the two slow Japanese draws from
`dec15-04` took 35 seconds. The new implementation reproduced every
reported metric for the corresponding histories, including token
digests, draw counts and probability differences. Both times include
checking the complete saved result.

The CPU full-precision result agreed with Metal FP32 on **every** raw
winner and simulated draw. The largest absolute difference across the
3,072 logits was 0.000502. Mean raw TV was 0.00000346. The two Metal
paths differed on at least one draw in 16 of 27 histories. Across every
row in this table the first drawn token and all 27 stop decisions stayed
the same. The two slow Japanese draws changed at four of 694 positions
when varying Metal KV precision. The first differences were at zero-based
steps 67 and 61. They do not establish causality for the extended voice
or timing.

The last four rows use the separately installed
[MLX Audio 0.5.7 Talker](https://github.com/Blaizzy/mlx-audio/blob/v0.5.7/mlx_audio/tts/models/qwen3_tts/talker.py)
with MLX 0.32.3 and the **same hybrid**. Setting floating-point parameters
to FP32 retains the packed Q4 and Q8 words. Sequence shape also changes
kernel selection. The incremental BF16 calculation had 2,751 ties across
the top-50 boundary and one recorded draw outside support. The public
3.2.1 Swift sampler took exactly 50 with `argPartition` and used MLX
categorical sampling. These rows are an independent arithmetic experiment.
Compare the actual released executable for product behavior. None of the
fixed-history comparisons predicts a free-running transcript after the
first altered choice.

### A changed residual can propagate even when code 0 agrees

At `2e541d6f`, `dec15-04` reproduced the Talker measurements from
`dec15-02`. For each frame supply the same preceding groups, first
code, request counters and policy, then let the predictor complete that
group. Only KV storage changes. The Talker **returns FP32 hidden states
in both cases**. Different caches give those states different values.

| Talker KV | Predictor KV | Groups changed vs the recording | All changed positions |
| --- | --- | ---: | ---: |
| FP16 | FP16 | 0 / 11,209 | 0 / 168,135 |
| FP32 | FP16 | 1,210 (10.79%) | 7,606 |
| FP16 | FP32 | 1,986 (17.72%) | 11,245 |
| FP32 | FP32 | 2,090 (18.65%) | 12,182 |

The first row is the isolated predictor against the fused production loop.
All three alternatives differ on every history at least once. With the
predictor fixed to FP32, changing only the Talker KV affected 539 groups.
With the Talker fixed to FP32, changing only predictor KV affected 1,921.
The effects interact. The two slow Japanese histories had 59 / 334 and
70 / 358 altered groups with both caches in FP32. Counts alone give no
direction of quality change.

In a separate calculation on the CPU, supply the **recorded** residuals at
each depth as well. Dense FP32 changes 2,290 decisions in 2,089 groups.
This smaller count of individual changes excludes propagation. Compare
the first differing book, including a no-change category. CPU and native
FP32 agree in 11,202 of 11,209 groups, including 2,085 of 2,092 groups
where either diverged. Book 1 was the first change in 48 groups and
book 15 in 223 on native FP32. Neither the first book nor an average
over 15 logits can stand in for the whole predictor.

A CPU approximation rounding rotated keys and values to FP16 still
differed from the recording at 1,014 decisions. A prefix check using
different batch shapes exceeded the 0.001 FP32 tolerance at half
precision. Keep the failed check. The same-shape future-perturbation
and separate FP32 prefix controls passed. Rounding within a different
matrix implementation cannot certify native half precision. Use the
exact first row for this purpose. The predictor experiment measures
sensitivity on fixed histories. It says nothing about the naturalness
of a second, freely generated take.

### How long residual changes affect later codes

A [feedback replay](testing-runbook.md#measure-feedback-from-changes-to-residual-codes)
at `7867dc8e` used `--feedback both` on all 27 histories of `dec15-04`.
The run took 537 s. All control hashes matched `dec15-02`, including
each dense logit sequence. Hold the first code of every frame fixed.
Change only residuals, then probe what the **same dense FP32 Talker**
would have drawn at every subsequent position. Require bit-identical
logits up to and including the prediction at the first edited group.

| Source of replacement groups, Talker / predictor KV | Draws changed after one group per history | Of those, at least 13 steps later | Draws changed after all substitutions | Changed at the very next step after a substitution |
| --- | ---: | ---: | ---: | ---: |
| FP32 / FP16 | 129 | 106 | 770 | 259 / 1,210 |
| FP16 / FP32 | 125 | 105 | 888 | 358 / 1,986 |
| FP32 / FP32 | 133 | 110 | 947 | 378 / 2,090 |

After substituting one group from FP32 / FP32, filtered TV averaged
0.1714 at the next step and 0.00231 from step 13 onward. That latter
interval contains 10,800 queries. Small differences can matter over many
draws. All three cumulative comparisons changed draws on all 27 histories.
FP32 / FP32 also changed one earlier choice to EOS on a separate Japanese
sentence (position 21 in the combined list). All 27 final choices still
gave EOS. Neither original slow reading changed an EOS decision.

These are alternate inputs taken from fixed prefixes. A real generator
would receive different feedback after a changed draw. The evidence
establishes sensitivity, with no direction of benefit to accuracy or
identity. Keep FP16 KV for both stages of the current path. Changing either
cache there would require the registered sample-changing comparison. The exact
3.2.1 path uses a BF16 cache, as 3.2.1 did.

### Where the model attends as speech progresses

[Wang et al.](https://arxiv.org/html/2609.16989v1) describe attention
alignment failures in long call-center speech, including 1.7B
CustomVoice. Their automatic repair changes the decoding process.
Our exploratory readout uses only the unchanged histories above.
The paper's thresholds and reported gains do not transfer to these
shorter Japanese texts or to Korean with trailing text.

Reproduce the saved CPU logits and hidden vectors bit for bit. At the
last prompt query and every feedback query before stop, inspect attention
to the target span. Rank all 448 query heads on four different-text
Japanese length controls only. Reward forward correlation, percentile
span, coverage of ten bins and average peak probability. Equal-weight
rank sums select zero-based (layer, head) pairs (3,0), (3,1), (3,13),
(3,12) and (1,5). Four are in just one layer and pairs share keys.
These are correlated views. For each step use the median of the winning
text positions of heads with at least 1% attention on the target. Require
a majority. Leave a gap otherwise. Treat the first of three consecutive
steps at or above 90% as the late crossing. Controls included synthetic
progress, reversal, a pause and missing data.

| Japanese, same 39 input tokens | Code time | Time to 50% | Time to 90% | Time left after crossing | Mean target mass |
| --- | ---: | ---: | ---: | ---: | ---: |
| Slow draw at seed set 40 | 26.72 s | 6.48 s | 19.76 s | 6.96 s | 47% |
| Slow draw at seed set 41 | 28.64 s | 8.00 s | 17.20 s | 11.44 s | 49% |
| Eight more draws, range | 11.52–15.28 s | 4.40–7.20 s | 9.12–12.16 s | 1.92–3.84 s | 69–75% |

Reproduce this analysis with [the reading option](testing-runbook.md#compare-reading-progress-to-stopping-decisions).
Its optional stop comparison uses the recorded FP16-cache scores and
the original request-local draws.

The model spent longer both **getting to the last tenth** and **finishing
afterwards**. The two slow draws occupied the second sentence's token
range for 19.28 and 16.80 s against 5.60–7.60 s in the other eight.
One held near the end, the other moved back several times. With just
one head the absolute late crossing moved substantially. With one, five
or nine heads both slow tails still exceeded every other same-text
draw in seconds. Dividing by duration removed that separation for the
five-head measure. A separate short second sentence also had a long
relative tail. A universal timeout would cut real speech.

For Korean the initial target row pairs text and codec BOS. Subsequent
positions pair text with audio. Exclude the current position and four
previous ones. Classify the winning positions using the same sentence
boundaries as [the token reversal check](qc.md#measure-sensitivity-to-a-sentence-using-fixed-audio-codes).
Numbers here count frames of attention, **not** audible words.

| Retained section | Five-head readout | Interpretation |
| --- | --- | --- |
| Control 5, final sentence | 3 frames in total, at most 2 consecutively. The matching section from Control 1 reached 57 and 56. | Only Control 5 failed to sustain 90% progress in the nine Korean histories. Control 1's project was refused. Do not count it as delivered. |
| Control 2, sentence 6 | 36 frames, at most 17 together. Control 6 reached 93 and 92. | Reduced and fragmented attention on the alerted sentence. |
| Noise 4, final sentence | 193 frames, at most 113 together. Three comparisons reached 133–157 in total. | Attention reached the sentence but did not guarantee accurate delivery. A test looking only for missing attention would miss this case. |

The five-head differences in final-sentence visits for Control 5 and
sentence 6 for Control 2 also held with one or nine heads. Counts for
Noise 4 depend on head selection. Reversal can have little effect even
when the model visits the corresponding positions. Use both checks
alongside speech and phoneme evidence. These observations are from known
development cases. They cannot qualify an acceptance gate, retry, new
attention mask, seed change or sentence split.

### What shorter Korean sections changed

The [matched Korean comparison](../development-progress.md#resume-now)
used Built-in Voice, Sohee, explicit Korean, Expressive and fixed
project seeds. It used the existing Mac diagnostic in
`LongFormPlanningConfiguration`. Keep the product limit at 300
until a complete paired screen supports a change. The 100-unit
trial uses the same trailing text policy. Shorter inputs change both
the model context and the derived segment seeds. They also increase
the number of joins and change the batch schedule.

[Qwen's CustomVoice wrapper](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L669-L675)
defaults to full text. Its [model code](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L2030-L2061)
also supports trailing text. Vocello already uses the former
for single Built-in and Design takes and the latter for long-form
projects. Text arrival and audio streaming are separate decisions.

At `ccec55b9`, the independent CPU calculation used the verified
`pro_custom` BF16 parent and the installed hybrid, both in FP32
arithmetic. It held the four [recorded histories](voice-controls.md#trace-the-repeated-korean-section-ending)
fixed. Both calculations used the same token IDs, speaker and language
IDs, all 16 code groups, positions and five heads. All four
tokenizations matched the published merges.

| Delivery | Frames on sentences 8–11, hybrid | Frames, parent | Final filtered stop probability, hybrid | Final probability, parent |
| --- | ---: | ---: | ---: | ---: |
| 3 | 354 | 353 | 1.63% | 3.96% |
| 5 | 450 | 448 | nearly 100% | nearly 100% |
| 6 | 0 | 0 | 0.48% | 0.20% |
| 7 | 2 | 0 | 93.70% | 88.12% |

The hybrid stop probabilities use the actual recorded Metal logits.
The parent gives a different last draw on delivery 6 using the same
uniform sample. Quantization can affect a stopping decision.
Restoring parent weights on these prefixes did not restore late
attention. A separately generated BF16 history could diverge early.
This calculation cannot establish how the upstream runtime would sound.

To reproduce the comparison, verify the retained `dec16-ends-01`
capture against `dec16-first-01` first. Use the input reconstruction
from `qwen3_full_history.analyze` with `qwen3_precision.Parent` in
place of the installed `Weights` and the hashes from
`qwen3_export.verify`. Use `Reading.describe` on the parent and
`qwen3_history.distribution` at the recorded stop. Only the original
logits are required to reproduce the original sampled history.

### Compare the sentence visited to the sentence influencing the next code

At `4f07ff86`, [replaying both probes together](testing-runbook.md#compare-reading-progress-to-stopping-decisions)
took 118 s for all 27 traces on the M6. The underlying CPU results,
including all 351 sentence counts, matched the previous replay.
The [sentence scan](qc.md#locate-a-missing-sentence) identified the
same five alerts in the whole projects and the isolated audio. It
found none in the other 217 sentences. Only six selected **delivered**
sections have both probes. Compare within those 56 sentences separately.

| Section and sentence | Frames visiting it | Mean TV during visits | Frames with strongest response to that sentence |
| --- | ---: | ---: | ---: |
| Control 5, sentence 8 | 97 | 0.006 | 11 |
| Control 5, sentence 9 | 53 | 0.014 | 10 |
| Control 5, sentence 10 | 3 | 0.010 | 1 |
| Control 2, sentence 6 | 36 | 0.314 | 17 |
| Control 6, same text and sentence | 93 | 0.363 | 71 |
| Noise 4, sentence 8 | 193 | 0.093 | 100 |
| Control 4 and Control 8, same final sentence | 157 / 133 | 0.316 / 0.376 | 124 / 108 |

Control 5 lost text sensitivity before the final near-absence of
attention. Control 2 still responded when it visited sentence 6, but
did so briefly. Noise 4 kept visiting the ending without the usual
sensitivity. These observations support separate checks for time
spent and response to the intended text.

For **exploratory sorting only**, sum that sentence's TV over its
visited frames (visits times unrounded mean, zero for no visits).
All five alerts ranked lowest among the 56 with one, five and nine
heads. For five heads the last alert and first other sentence were
close at 17.86 and 18.24. This is a post hoc ranking on selected,
correlated cases and can penalize short sentences. Do not fit a gate
or choose retries with it. The other three Korean histories belong to
refused projects and stay outside that ranking. One was reconstructed.
Preserve all five project refusals and the unassessed joins. Keep the
rejected reset experiment closed.

### Why a different stop rule is risky

On `dec15-02` the [fixed-prefix replay](testing-runbook.md#compare-reading-progress-to-stopping-decisions)
reproduced all 11,209 first codes and 27 stops, and the CPU hidden-state
and logit hashes. Compare the two slow Japanese readings to the eight
**other Metal readings of the same text**. This differs from the
[paired product comparison](qc.md#account-for-elapsed-time-in-japanese-readings).
Use the five-head late crossing, with no alignment to recognized words.

| Mean time per draw | Slow, before | Other, before | Slow, from crossing | Other, from crossing |
| --- | ---: | ---: | ---: | ---: |
| All codec frames | 18.48 s | 10.74 s | 9.20 s | 2.66 s |
| Both pitch tracks agree, neither phone track assigned a phone | 6.45 s | 2.93 s | 3.36 s | 0.57 s |

Rebind the 18 candidate WAVs to the retained pitch and timing reports.
Keep four 20 ms bins per 80 ms frame. Count pitch agreement at or above
−55 dBFS on the unassigned bins. Both differences persist at −60,
−50 and −45 dBFS. This evidence includes ambiguous voicing. It cannot
tell which syllable, if any, was spoken. Before the crossing, reversing
the first sentence gave mean total variation 0.114 vs 0.292. From the
crossing, reversing the second gave 0.147 vs 0.340. Each number averages
frames within a draw first.

Holding the filtered support and random number fixed, the smallest
stop odds multipliers that could end the slow readings at least one
second early were just above 30.14 and 198.13 (rounded boundaries).
One ordinary same-text draw needed only 4.43. One Korean history
needed 10.37 with 39.60 s still to go. A gain that changes a slow
reading could truncate other material. Keep the stop policy, original
seeds and sentence structure. The two outliers alone cannot establish
a safe treatment or a language-wide effect.

## Where a frame costs time and memory

### Weight storage and traffic

The [hybrid recipe](hybrid-model.md) selects the 112 Talker attention
projections from the 8-bit conversion. The text table was already 8-bit.
A converted matrix stores unsigned values in 32-bit words, low lane first.
Each group of 64 columns gets a BF16 scale and offset. Reconstruct
`weight = code × scale + offset`. Use 1.0625 bytes per Q8 value and
0.5625 per Q4 value including these sidecars. Ordinary linear biases are
additional tensors. Confusing the affine offset with a layer bias changes
every row.

| Installed file | Header tensors | Logical scalar values | Tensor payload bytes |
| --- | ---: | ---: | ---: |
| CustomVoice or VoiceDesign | 906 | 1,916,676,352 | 1,509,560,832 |
| Base including speaker | 982 | 1,928,677,440 | 1,533,563,008 |
| Speech tokenizer per artifact | 496 | 170,557,441 | 682,229,764 |

Counts come from installed safetensors shapes. Expand packed values and
exclude packing metadata for logical counts. Include scales and offsets
in payload bytes. Headers, auxiliary files, marking weights and derived
caches are outside this table. The family size label is unsuitable for
allocating buffers. An embedding table's full size also overstates the
amount read for a lookup. The Q8 text table occupies about 315 MiB, while
the 15 BF16 predictor embedding tables occupy 120 MiB together.

For **one uncached projection traversal per active row**, counting stored
weights and sidecars gives roughly 0.97 GB for the Talker and 0.70 GB
for the predictor per group. The predictor's five-layer body alone is
about 44.26 MB and is reused at 15 depths. These are logical byte counts.
Measured DRAM traffic depends on cache reuse, access patterns and which
rows are batched. Never divide the counts by elapsed time and present
the result as a hardware bandwidth counter.

### Distinguish cache capacity from process footprint

- A Talker KV row at FP16 is `28 × 2 × 8 × 128 × 2 = 114,688` bytes.
  The generated portion alone at 2,048 rows is 224 MiB. Add prompt
  positions before rounding for allocated capacity. The predictor
  reuses a short within-group history.
- A decoder KV row at FP32 is `8 × 2 × 16 × 64 × 4 = 65,536` bytes.
  At 2,048 rows this is another 128 MiB. Include primed reference
  history. Neither calculation counts workspaces, weights or audio.
  Check [the growth policy](mimi-codec-guide.md#source-precision-and-derived-weights)
  before using a linear estimate for a real allocation.
- A process footprint is the OS charge to the process. Metal allocation
  tracks resources, including file-backed buffers that can share pages
  with mappings. Process resident pages provide yet another view.
  Never add these three measures. Count simultaneous rows, scratch,
  decoder state, transient model changes, pressure and thermal headroom
  on the target device before changing a memory tier.

### How much history fits before a copy

This section describes the first Metal 4 path, which the iPhone app runs. The exact path starts with
the rows of the prompt and grows by whole steps, one buffer at a time, so its old and new caches are
never there together.

The [capacity replay](telemetry-and-benchmarking.md#replay-history-capacity)
checks the single-request allocator events against the 1.7B engine. The
Talker keeps the prompt plus one row per generated group. The EOS query
does not add an audio group. Mimi keeps every primed reference frame
and output frame. For a 2,048-group limit the streaming estimate reserves
`min(512, max(96, 32 + 7 × min(targetTokens, 69)))` frames. Include the
two-frame minimum when the reference itself fills a bucket. Offline
Mimi can start from the final count.

On `043a622f` the seed-40 single-ends and Clone screens delivered all
336 requests without resizing either history. The same plans on
`13a0f724` reproduced the counts. Count each request once.

| Mode | Requests | Talker rows used / allocated | Decoder rows used / allocated |
| --- | ---: | ---: | ---: |
| Built-in Voice | 120 | 22,262 / 54,784 | 16,278 / 46,848 |
| Voice Design | 24 | 3,878 / 10,240 | 2,361 / 6,144 |
| Clone | 192 | 56,356 / 92,160 | 41,615 / 88,576 |

These sums across requests describe utilization. They do not measure
simultaneous demand. Consider an extra starting size of 384 for estimates
of 257 through 384 now rounded to 512. Assume the first miss restores
512 before normal growth resumes. This would save 14 MiB on 145 Talker
allocations and 8 MiB on 171 decoder allocations, averaging 10.1 MiB
of initial KV storage per request. No request here would need another
copy. Untouched pages may cost little in physical memory.

Two other workloads change the decision. These are projections from
verified lengths, with no allocator events for the proposed sizes.

- **Long speech.** Of 18 Japanese traces at `beb57110`, 14 would start
  with the smaller Talker allocation. Positions 5 and 6 reached 384
  and 408 rows. The second would need a copy with up to 98 MiB of
  Talker payload live, compared with 56 MiB today. All nine long
  Korean sections across this capture and `c61257a6` exceed 512
  Talker rows. The longest needs 1,056. Four streaming decoder
  histories grow and five offline decodes know the final length.
  Keep the missing original section and the explicitly refused
  parent separate. Isolated traces cannot qualify either project.
- **Four concurrent slots.** At `a29a6bae`, 120 Built-in Voice controls
  matched their batch results. Each allocation covers all four slots.
  A 256-row start cuts Talker storage from 224 to 112 MiB but forces
  copies in 10 of 30 quartets, reaching 336 MiB during replacement.
  At 384 rows all fit in 168 MiB with no margin on the longest. One
  miss would require 392 MiB during replacement. The same requests
  on `c4a4c285` and `2475ac2e` give the same counts.

Keep the current sizes and full history. A smaller reservation alone
cannot justify another synchronous copy or a lower hardware floor.
Revisit only with evidence of lower peak process footprint and adequate
headroom during growth on the target device.

### Mac evidence on 15 December 2026

On the 16 GB M6, macOS 27.2.1 and Xcode 27.3, clean `913e7f40`,
`mac-memory-qualification-20261215-210214-6c6f707e` passed private
validation. Each warm group below repeats one medium request with the
same seed. Use the median of request wall time divided by audio duration
for real-time factor (RTF). The CLI's `bench-results.json` records submit
to first observed audio chunk. Playback was off. These are single-session
observations, with no speedup claim or iPhone extrapolation.

| Mode | Warm n | RTF | First chunk, ms | Decode loop, ms/group | First chunk on first request for mode, ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Built-in | 3 | 0.229 | 139 | 16.55 | 1,057 |
| Design | 3 | 0.228 | 146 | 16.71 | 476 |
| Clone | 2 | 0.250 | 279 | 16.60 | 909 |

First requests ran in the listed order in one process. Only the first
was a fresh process. Across the 11 takes, independent sampled peaks were
1,903.5 MiB Metal allocation, 342.6 MiB physical footprint and 225.5 MiB
resident. In two takes the allocation sampler fell below the engine's
own peak. Use both readings. More detail is in the
[memory guide](telemetry-and-benchmarking.md).

**Diagnostic timing only.** The same executable and inputs with timestamp
counters in `mac-memory-qualification-20261215-210248-c6f595fe` reached
all 11 deliveries. The validator rejected qualification with the override
armed. Keep that failure. An independent file check verified request digests,
PCM, frame and chunk counts, Fast QC and WAV bytes excluding the creation
timestamp for all 11 pairs. This comparison does not make the counter run
eligible for benchmark history.

| Warm medians, ms | First code | Prefill | GPU decode submission | Talker | Predictor | Main sampling |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Built-in | 66.7 | 56.2 | 15.00 | 7.63 | 7.14 | 0.08 |
| Design | 71.2 | 62.8 | 15.09 | 7.61 | 6.76 | 0.12 |
| Clone | 207.8 | 196.6 | 15.09 | 7.67 | 6.97 | 0.11 |

Per-take medians of timestamped frames precede medians across takes.
There were five or six sampled decode frames per take. Use all timed
decode submissions for the submission column. These clocks overlap.
Prefill contributes to first code. CPU waits include GPU execution.
The first code and first chunk above come from separate runs. The
first tokenizer opens took 621, 271 and 266 ms respectively. Fresh
open, model switch, warm prefill, steady generation, file completion and
time to audible playback are separate questions.

Base had a supplementary `tokenizer.json` on this host. Its parsed contents
matched the one generated from the catalog files. The model receipt alone
does not identify that extra file. The reference procedure records its
digest separately. Live reuse across compatible model transitions already
exists. The [earlier transition study](../development-progress.md)
at `043a622f` measured medians of 570.2 ms for first use, 245.9 ms after
unload and about 3.1 ms for live reuse. Reproduce the actual transition
before attributing a stall to tokenizer parsing or proposing more caching.

Qwen's [Table 2](https://arxiv.org/html/2601.15621v1) uses four groups per
packet. At concurrency one it gives 101 ms for 1.7B and 97 ms for 0.6B.
It counts 97 ms waiting for LM tokens and 4 ms decoding the first
1.7B packet using an internal vLLM stack with CUDA acceleration. Those
timing boundaries differ from Vocello's
[5/10, 7/14 and 10/20 delivery schedules](mimi-codec-guide.md#decode-schedule).
Use a local control for first audio.

### First use and the first chunk

On a v1 tokenizer cache miss or repair, decode the vocabulary directly
as `[String: Int]`. This avoids the intermediate Foundation dictionary and
number conversion. Reject invalid IDs before writing a file. Keep the
source digest, byte checksum, merge order, treatment of lines starting
with `#`, added-token options and direct-file path. A previously verified
cache hit skips vocabulary decoding.

On the same 16 GB M6 and Xcode 27.3, three independent
[optimized transition fixtures](telemetry-and-benchmarking.md#mac-tokenizer-transitions)
per build used the installed CustomVoice and VoiceDesign models. Each
started with an empty private cache. Compare medians in milliseconds.

| Stage | Observations per build | `45f17d55` | `217dd150` |
| --- | ---: | ---: | ---: |
| First tokenizer setup | 3 | 575.1 | 395.4 |
| Tokenizer after unload or wake | 27 | 245.5 | 244.7 |
| Verified adjacent reuse | 24 | 3.12 | 3.12 |
| First code from a fresh load | 3 | 1,052.2 | 879.4 |
| First code from a warm model | 3 | 30.5 | 30.5 |
| First code after hibernation | 3 | 53.7 | 52.2 |

The tokenizer span improved by 31% across these sequential runs. All
six derived tables had the same canonical digest. The new fixture also
compared all 151,643 vocabulary keys by UTF-8 and ID and all 151,291
ordered merge rows to the original inputs after timing. The 20 requests
in each run reproduced the first four code groups and audio bits for
their mode. Keep the slowest candidate in the results. It took 1,753 ms
to first code with 29,603 page-ins. The other five runs recorded 291–409
page-ins. A faster cache build cannot guarantee a faster cold request.

In separate private CLI memory runs, the first Built-in Voice load took
595 ms on control `f1c0dff9` and 424, 409 and 405 ms on `a7af4767`,
`de393dd1` and `33a55852`. First chunks arrived at 1,304 ms versus 1,123,
655 and 625 ms. The drop after the first candidate includes time outside
model loading. Warm median prefill stayed close to 56, 62 and 196 ms
for Built-in Voice, Design and Clone. All 33 requests matched the 11
control takes by [retained comparison](telemetry-and-benchmarking.md#recheck-saved-mac-audio).
This covers three distinct marked outputs. Every run passed the
retention and marking checks. None measures playback latency.

Peak sampled process footprint occurred during Clone. It rose from
342.5 MiB to 363.8–366.9 MiB. Peak resident size rose from 225.2 MiB
to 226.4–229.5 MiB. End-of-take Metal allocation on Clone stayed at
1,814.5 MiB. Two same-executable controls with an existing verified
cache peaked at 361.0 and 361.1 MiB around a fresh-cache run at
365.8 MiB. All 33 outputs matched. The higher process charge was also
present when the new decoding path never ran.
Explicit autorelease pools at `4d4c1a0e` reproduced all 33 recordings
but reached 368.4–368.6 MiB, so we removed them. Monitor physical
footprint separately on a phone before drawing conclusions about
device eligibility.

The final build at `5e28f09c` produced the same CLI executable digest
as `217dd150`. Run `46134913` matched all 11 control requests again
(1,740,480 audio frames, three distinct outputs), including Fast QC and
marking checks. Its sampled footprint peaked at 363.7 MiB, the kernel
high-water mark at 364.4 MiB and sampled resident size at 226.3 MiB.

The difference was already visible when Clone finished loading.
At the end of Voice Design the process footprint was 219.4 MiB in
`f1c0dff9` and 213.9 MiB in `46134913`. Metal allocation dropped
below 2 MiB in both before the cold Clone request. Within 0.05 ms of
`model_loaded`, both reported 1,698.3 MiB allocated to Metal and
32.3 MiB charged to graphics. Process footprint was 91.1 versus
145.9 MiB and resident size was 134.4 versus 169.2 MiB. Check the
transition before attributing the later peak to audio generation.
These snapshots cannot identify the owner of the extra pages.

### Mac Clone memory between takes

These are measurements of the first Metal 4 path. Through the finished CLI the exact path peaks at
[174 to 188 MiB](claude-takeover-plan.md#cost-of-the-exact-path-on-the-mac) in a warm take, a Clone
included, and its watermark keeps nothing packed between two files.

On the same M6, a fresh Clone process and a process that ran Voice Design
before Clone had very similar live heap sizes. While the latter was
synthesizing, more empty heap regions still counted against it.
These separate samples use `heap` and `vmmap` at `56416451` during
the second Clone take. The tools interrupt the process, so their timings
are excluded.

| Sequence | Live heap | Dirty empty large regions | Dirty empty small regions |
| --- | ---: | ---: | ---: |
| Clone alone | 46.3 MiB | 47.5 MiB | 3.4 MiB |
| Design then Clone | 47.6 MiB | 58.2 MiB | 12.1 MiB |
| Built-in Voice, Design, Clone with a verified cache | 46.3 MiB | 60.6 MiB | 5.0 MiB |

The allocator kept some free pages charged. This also happened in the
final build, where empty large and small regions totaled 47.4 MiB for
Clone alone and 65.4 MiB after Design. The samples cannot attribute
those pages to a particular parser or establish a leak. At `81f3c134`
we asked the default malloc zone to [release 24 MiB](https://github.com/apple-oss-distributions/libmalloc/blob/main/include/malloc/malloc.h).
Peak footprint reached 366.7–370.1 MiB across three runs. All 33 takes
matched. We removed the call.

The largest peak came on a warm Clone take. The standalone AudioSeal
generator detaches from GPU residency after publication, but the packed
weights and scratch still occupy Metal allocations. The first mark added
40.09 MiB. Discarding the generator after each mark at `db4b2cfb` reduced
the median peak to 328.2 MiB across three runs. It would also rebuild the
generator for consecutive files in one batch.

At `4e10cee9`, a Mac with Clone encoders loaded keeps the hibernated
generator until prompt extraction or synthesis needs a workspace. The
actor releases it only once the GPU event and driver feedback agree that
nothing is in flight. A prompt cache hit skips extraction. Consecutive
marks reuse the generator. The optimized fixture, since retired,
`kSr1iZEX` verified eight bit-identical marks and the expected allocation
events across a model switch, an uncached prompt, a single take and a batch.
The iOS policy is unchanged.

The three fresh tokenizer fixtures `lThyakns`, `k0zSQ2GE` and `l3zBBQh0`
matched the v1 tables and all 60 short within-mode checks. Median first
setup took 399.7 ms, compared with 395.4 ms after direct decoding and
575.1 ms before it. Median reopen and reuse took 244.9 and 3.15 ms.

We compared five private, optimized memory runs per executable. The earlier
runs `a7af4767`, `de393dd1`, `33a55852`, `46134913` and `573f55b1` span
`217dd150` through `56416451` with the same CLI digest.
The final runs were `7d1c62d9`, `3d1ec79e`, `c1d4dfd1`, `ec616b35` and
`11e93d6d`. The table reports the median of the five run values. Each
warm timing uses the median of the two warm Clone takes in one run.

| Measure | Previous | `4e10cee9` |
| --- | ---: | ---: |
| Peak sampled process footprint | 363.8 MiB | 320.2 MiB |
| Kernel footprint high-water mark | 364.4 MiB | 321.8 MiB |
| Peak sampled resident size | 226.5 MiB | 214.8 MiB |
| Process footprint at the end of the last take | 274.9 MiB | 271.4 MiB |
| Warm peak graphics charge | 239.0 MiB | 198.9 MiB |
| Warm peak Metal allocation at engine events | 1,903.5 MiB | 1,863.4 MiB |
| Metal allocation after marking | 1,814.5 MiB | 1,814.5 MiB |
| Cold Clone model load | 236.4 ms | 240.3 ms |
| Warm first chunk | 277.3 ms | 277.7 ms |
| Warm marking interval | 31.0 ms | 44.2 ms |
| Warm take wall time | 1,736.4 ms | 1,753.7 ms |

All five final sampled peaks (319.7–323.1 MiB) were below the earlier
342.5 MiB observation. The 40.09 MiB shift in warm graphics charge
explains most of the 43.7 MiB median reduction. Repacking added
about 13 ms to the first mark after each synthesis. Median minor page
faults across the two warm takes rose from 1,563 to 9,347. Neither
build had a warm major fault. Cold mode preparation varied by hundreds
of milliseconds, so the runs do not establish a cold startup gain.

All 55 final takes matched both `573f55b1` and `f1c0dff9` on marked PCM,
frame, code and chunk counts, Fast QC and WAV provenance checks.
That covers three distinct outputs. All memory and marking gates passed.
Marking never raised the recorded kernel high-water mark on Clone.
On cold Built-in Voice and Design, the sampler fell up to 11.7 MiB
below the engine's observed Metal allocation peak in both builds.
On cold Clone, it sometimes caught a higher value. Keep the sampler,
engine events and kernel measures separate. The installed AudioSeal
test `Y8raIOui` passed its MLX CPU reference check and compared
whole-file and windowed marking.

In six shorter checks, direct generation, two successive Clone takes
and four model switch sequences matched all 26 earlier takes
on the corresponding route. After Design, the sampled peak fell from
362.4 to 321.6 MiB with a fresh tokenizer cache, and from 359.9 to
319.5 MiB with a verified existing cache. These are single comparisons.
The first direct Clone take peaked at 266.6 versus 258.6 MiB. There was
no previous marker to release on this path. The second take in a separate
Clone-only run peaked at 345.1 versus 296.9 MiB. These observations do
not establish device eligibility, language-wide accuracy or release readiness.

### Predictor work and gaps between submissions

The [interval report](telemetry-and-benchmarking.md#gpu-submission-timing)
counts gaps in each request's recorded GPU work. On the counter run above,
all 1,053 submissions had GPU feedback and 73 had frame counters.
The 11 prefill and 911 decode submissions covered 911 audio groups and
11 terminal queries. There were no redraws. The single-row path encodes
all 15 predictor passes before the CPU can inspect the stop. That means
13,830 passes, including 165 on terminal queries. The 15 passes use two
rows first and one thereafter. The five layers' K and V buffers reserve
17 positions each, 340 KiB together at FP16 for this model.
They are reused across groups.

| Warm mode | Gap after decode | Before encoding | During encoding | After commit preparation starts | Gap after another phase |
| --- | ---: | ---: | ---: | ---: | ---: |
| Built-in | 0.280 ms | 0.107 ms | 0.083 ms | 0.089 ms | 0.087 ms |
| Design | 0.275 ms | 0.109 ms | 0.080 ms | 0.088 ms | 0.069 ms |
| Clone | 0.280 ms | 0.107 ms | 0.080 ms | 0.093 ms | 0.075 ms |

These are medians of per-take means, with each component computed
separately. The next submission is always decode. Across the earlier
feedback-only runs `2bd7e42f`, `fe2b7949` and `2999daf0` at `13a0f724`,
the same nine mode medians for gaps after decode ranged from 0.270 to
0.289 ms. All 33 outputs matched the ordinary 11-take control above
by request, code and chunk counts, marked WAV apart from its date, and
Fast QC. Use the earlier runs as a cross-check only. Do not pool revisions
or count these diagnostics as memory qualification.

At about 15 ms of GPU work, eliminating **all** uncovered host encoding
would save about half a percent on the measured consecutive steps.
Splitting the submission to observe EOS would add a dependency on every
step to avoid 11 terminal predictor evaluations in this sample. Keep the
single submission, ordering and cancellation boundary. This does not
bound potential GPU kernel gains or timings on a phone.

### Would predicting multiple residuals together help?

The [2026 RVQ position-aware experiment](https://arxiv.org/html/2609.37007v1)
uses a **0.6B** model, 3,072 learned offset values, sparse verification
and W8A16 on the Apple Neural Engine. It reports over 2× predictor speed
on two tested devices. This is a different model, runtime and acceptance
rule. Distribution-preserving sampling need not reproduce a particular
seed. A [Metal single-kernel experiment](https://github.com/deeflect/monokernel-qwen3-tts)
also uses a different numerical and decoding regime. Neither supplies a
drop-in timing estimate for stochastic hybrid 1.7B.

Before investing in that direction, apply each future head directly to
the current normalized state on the same 11,209 groups. No trained
correction. No generated output. Rank the actual recorded future code
under that head. Break ties by lower ID. The calculation reproduced
the prior 2,290 CPU disagreements on the ordinary heads.

| Books ahead | Predictions | Top 1 | Top 2 | Top 4 | Top 8 | Shared probability mass |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 156,926 | 14.60% | 22.07% | 31.45% | 42.78% | 50.39% |
| 2 | 145,717 | 11.10% | 17.11% | 24.71% | 34.44% | 38.17% |
| 3 | 134,508 | 9.07% | 14.01% | 20.60% | 29.00% | 31.42% |

Shared mass sums the minimum of the two filtered probabilities per ID
and averages across positions. It is an upper bound on agreement under
optimal coupling. Using the actual uniforms for the next book gave
23.15% agreement with the recorded IDs. This is another reason to keep
the exact-draw and distributional questions separate.

For a conservative implementation design, retain the two-row bootstrap.
Each next verification round computes one mandatory code. Credit extra
verified codes only while the recorded path remains in the proposed
tree. Stop at the first missing ID and respect the final book. With
one guess a round this needs 13.46 rounds per group instead of 15
but processes 1.63× as many positions. With eight guesses it takes
11.21 rounds at 5.54× the positions. Even with zero added cost per
round these choices imply only about 1.05× and 1.12× for a 16.6 ms
loop with a 7 ms predictor. These are optimistic illustrations, **not
measurements**. Additional projections, cache traffic and synchronization
can outweigh the benefit. Do not add speculative sampling to the product
on these results.

## Engineering decisions from this evidence

1. **Trace an error to its first affected stage.** Capture the resolved
   target, instruction and language privately. Compare the prompt layout,
   first logits, fixed-prefix Talker and first differing predictor book.
   Keep the [two decoder policies](mimi-codec-guide.md#measured-decoder-differences-on-identical-inputs)
   independent. Restore the original delivery partition, limiting, marking,
   trimming and join before comparing delivered files. Changing the
   decoder cannot change how many groups the Talker sampled.
2. **Preserve the full Talker history.** A rotating cache that pins the
   prefill can still evict trailing text introduced later with audio.
   The speech decoder's shorter upstream window does not apply to
   the Talker. Keep current KV precision, sampler, text layout, derived
   decoder and prompt versions until a [registered quality comparison](qc.md#paired-screens-for-a-change-that-alters-samples)
   establishes a reason to change one. In particular, do not act on an
   uncalibrated attention statistic.
3. **Prioritize work that can preserve samples.** Measure host submission
   delays, matrix traffic and idle intervals separately for Talker and
   predictor before considering changes to staging or scheduling. Preserve
   operation order, row isolation, cancellation, all code groups, EOS,
   the marked output and refusals. At first use, separate tokenizer
   construction, verified adjacent reuse, model switch after unload and
   wake from hibernation. Reuse already exists. Inspect the [current
   comparison procedure](performance-guide.md#metal-4-execution) before
   changing it. Keep the source and cache digest checks.
4. **Scope qualification to the change.** The small reference checks
   run on demand. Reuse retained traces when diagnosing a prior result.
   A new product candidate still needs its own outputs and an eligible
   control. Measure steady throughput, first chunk, peak process charge,
   pressure recovery and sustained behavior on the intended devices.
   These Mac results establish no lower iOS hardware floor.

The released MLX source at `1d0cd995` already used continuous decoder
state on the synthesis path with windowing off by default. See
`Qwen3StreamingMemoryTuning.swift`, `Qwen3TTS.swift` and
`Qwen3TTSSpeechTokenizer.swift` in its `MLXAudioTTS/Models/Qwen3TTS`
directory. The standalone chunked method existed there too. The
difference from the published 300/25 recipe predates the Metal port.
For the product comparison use [the paired outcomes](../development-progress.md#resume-now)
and keep stable 3.2.1 distinct from the unpublished build.

## Historical model research

<details>
<summary>3.x research and implementation notes · reviewed November 2026</summary>

> **Historical scope.** Throughout this appendix, “current”, “shipping” and all source line
> numbers refer to the 3.x implementation. Read those files at Git tag `v3.2.1`. The measurements
> and diagnostic switches below describe that revision and its predecessors.

The model reference for the Qwen3-TTS checkpoints that power Vocello. It owns the model family, the
shipped checkpoints and their conversion recipe, the architecture, generation semantics, languages
and speakers, the failure catalogue and the parity ledger. Other facts have one owner each:

| Fact | Owner |
| --- | --- |
| Wire format, instructions, presets, briefs, transcript and ICL input rules | [`qwen3-tts-prompting-guide.md`](qwen3-tts-prompting-guide.md) |
| The 12 Hz speech tokenizer (encoder, RVQ, decoder internals) | [`mimi-codec-guide.md`](mimi-codec-guide.md) |
| MLX semantics, error scopes, quantization mechanics, dependency pins | [`mlx-guide.md`](mlx-guide.md) |
| Artifact bytes, digests, revisions and `artifactVersion` history | [`model-delivery.md`](model-delivery.md) |
| Engine structure, memory tiers, streaming, prewarm and the clone host pipeline | [`ARCHITECTURE.md` §4](../ARCHITECTURE.md#4-engine-core-qwenvoicecore) |

Every model fact below comes from Vocello's code, from the sourced research report
[`2026-10-17-qwen3-tts-model-research.md`](../audits/2026-10-17-qwen3-tts-model-research.md) (upstream
citations such as `MQ L615` or `QwenLM#239` use its source keys), or from the
[engine runtime audit](../audits/2026-10-16-engine-runtime-audit.md) (finding IDs such as A-02 or
G-01). The corrections to upstream readings and the measurements dated 2026-11-11 come from the
[counter-verification review](../audits/2026-11-11-qwen3-tts-quality-report-review.md) of that day. Code citations are
`path:line` at the commit that last reviewed this file.

**Update this file** when `qwenvoice_contract.json` changes a model, variant, speaker or default;
when the engine's sampling, decoding or conditioning changes (`UnsafeSpeechGenerationModel.swift`,
`Generation.swift`, `Contracts.swift`, `Qwen3TTS.swift`); when a parity item's status changes; or
when upstream publishes a new checkpoint.

---

## 1. What Qwen3-TTS is

Qwen3-TTS is an open-weight text-to-speech family from Alibaba Cloud's Qwen team, released on
2026-01-21 under Apache-2.0. An autoregressive **talker** language model predicts one codec frame at a
time, a small **code predictor** fills in the rest of each frame, and the **12 Hz speech tokenizer**
decodes the frames to 24 kHz mono audio. The family serves three uses, each a separately weighted
checkpoint:

- **CustomVoice**: 9 preset speakers, steered by a natural-language instruction. Vocello labels this
  mode **Built-in Voice** (mode id `custom`).
- **VoiceDesign**: a voice described in text, sampled anew on each call (`design`).
- **Base**: a voice cloned from reference audio (`clone`).

The open-weight family has not changed since January 2026: the weights were never revised, the last
inference-code change is `qwen-tts` 0.1.1 (2026-02-06), and the last repository commit (2026-03-17)
touches fine-tuning only. The 25 Hz models, the 25 Hz tokenizer and 25Hz-VoiceEditing appear in the
technical report and were never published (QwenLM#294, closed as not planned; QD#46). The hosted
`qwen3-tts-flash` and `qwen-audio-3.x` API models share the name but not the weights, and their
guidance (10–20 s references, a 60 s maximum, 500-character briefs) describes the hosted service,
not the open checkpoints.

---

## 2. The family and the shipped checkpoints

### 2.1 Upstream family

| Checkpoint | Parameters | Role | Instruction | Vocello |
| --- | --- | --- | --- | --- |
| `Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice` | 1,916,676,352 | 9 preset speakers | yes | ships |
| `Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign` | 1,916,676,352 | voice from a description; no speakers | the description is the instruction | ships |
| `Qwen/Qwen3-TTS-12Hz-1.7B-Base` | 1,928,677,440 | ICL or x-vector clone; fine-tuning base; carries the speaker encoder | no (QwenLM#25) | ships |
| `Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice` | 905.8 M | 9 preset speakers | no: the wrapper drops it (WM L799-800), although the model card claims it | not shipped |
| `Qwen/Qwen3-TTS-12Hz-0.6B-Base` | 914,643,008 | clone | no | not shipped |
| `Qwen/Qwen3-TTS-Tokenizer-12Hz` | 170.6 M, fp32 | codec encode and decode | — | ships as each artifact's `speech_tokenizer/` |
| 25 Hz Base and CustomVoice, 25Hz-1.7B-VoiceEditing, Tokenizer-25Hz | — | paper only | — | never released |

There is no 0.6B VoiceDesign. mlx-community publishes bf16, 4-, 5-, 6- and 8-bit conversions of all
five models, unchanged since 2026-01-25; Vocello's artifacts descend from its 4-bit and 8-bit
conversions of the three 1.7B models (§2.2, §2.3).

### 2.2 What Vocello ships

Three model ids, each with one model since RF-59 (2026-11-13): a mixed-precision hybrid of the 1.7B
checkpoint, published as `PowerBeef02/Qwen3-TTS-12Hz-1.7B-{CustomVoice,VoiceDesign,Base}-hybrid-attn`
at the revisions `qwenvoice_contract.json` pins (`artifactVersion` `2026.11.13.1`). The 3.0 line-up,
a 4-bit Speed and an 8-bit Quality artifact per mode, is retired.

| Mode (id) | Model id | Upstream checkpoint | Hybrid (revision) | Platforms |
| --- | --- | --- | --- | --- |
| Built-in Voice (`custom`) | `pro_custom` | 1.7B-CustomVoice | `…-CustomVoice-hybrid-attn` (`c36e22ed`) | iOS and macOS |
| Voice Design (`design`) | `pro_design` | 1.7B-VoiceDesign | `…-VoiceDesign-hybrid-attn` (`6bcae41e`) | iOS and macOS |
| Voice Cloning (`clone`) | `pro_clone` | 1.7B-Base | `…-Base-hybrid-attn` (`5af70b5c`) | iOS and macOS |

- **Lineage.** Each hybrid was built by `scripts/build_hybrid_model.py` from two of Vocello's own
  3.0 artifacts, with no requantization: every tensor of the 4-bit artifact, except the talker's
  attention projections (`q_proj`, `k_proj`, `v_proj`, `o_proj` in its 28 layers), taken from the
  8-bit one ([hybrid-model.md](hybrid-model.md)). Each 3.0 artifact is in turn mlx-community's
  conversion of the Qwen checkpoint at a pinned revision, with one tensor changed (the text embedding
  quantized to 8 bits) and Meta's AudioSeal generator added (§2.3).

  | Hybrid | 4-bit parent (revision) | 8-bit parent (revision) | mlx-community bases (4-bit, 8-bit revisions) |
  | --- | --- | --- | --- |
  | `…-CustomVoice-hybrid-attn` | `PowerBeef02/…-CustomVoice-4bit` (`29c4b746`) | `…-CustomVoice-8bit` (`50c40b22`) | `f35faf19`, `41d3337e` |
  | `…-VoiceDesign-hybrid-attn` | `…-VoiceDesign-4bit` (`62f2646e`) | `…-VoiceDesign-8bit` (`bb56faf7`) | `5c390979`, `f90d6177` |
  | `…-Base-hybrid-attn` | `…-Base-4bit` (`47ab65f7`) | `…-Base-8bit` (`f63ea141`) | `37e955a1`, `e7dd0585` |

  The attribution policy (`config/third-party-attribution-policy.json`) and the bundled manifest
  built from it name both mlx-community bases and both parents of each hybrid at their full
  revisions ([hybrid-model.md §7](hybrid-model.md#7-licence-and-attribution)).

- **Variant selection** (`ModelDescriptor.preferredVariant`): each mode has one variant, whose id
  and kind stay `speed`, so every platform and memory class resolves to the hybrid. The 3.0 rule is
  still in the code and has nothing left to choose between: the iPhone took Speed, and a Mac took
  Quality unless it was in the `floor8GBMac` memory class.
- **Capabilities** (contract `qwen3Capabilities`): `supportsInstructionControl` is true for Custom
  and Design; `supportsVoiceClone`, `supportsXVectorOnlyClone` and `requiresSpeakerEncoder` are true
  only for Clone. An audio-only clone fails before model preparation on a model that does not
  declare x-vector support (`NativeEngineRuntime.swift:1960-1972`).
- Revisions, files, byte counts and digests: [`model-delivery.md`](model-delivery.md#artifact-provenance).

### 2.3 Conversion recipe

This is the recipe of the 3.0 artifacts, the hybrid's two parents, followed by the rule that
combines them.

- **Quantization (the 3.0 artifacts):** affine, group size 64, 4-bit (Speed) or 8-bit (Quality), over
  251 modules in the 4-bit CustomVoice index: every talker and code-predictor projection, the 15
  code-predictor heads, `codec_head`, `small_to_mtp_projection` and `text_projection`.
- **The hybrid's per-layer rule:** the 4-bit artifact's tensors throughout, except the talker's
  `model.layers.{0..27}.self_attn.{q,k,v,o}_proj` (112 modules), which are the 8-bit artifact's.
  `config.json` names each of them under `quantization` (`{group_size: 64, bits: 8, mode: affine}`).
  The talker's MLP projections and the whole code predictor stay at 4 bits.
- **Text embedding:** `talker.model.text_embedding` is 8-bit in both 3.0 tiers, and so in the hybrid.
  This is Vocello's one change to the weights (`scripts/convert_text_embedding_8bit.py`, 2026-07-26): 292 MB less on disk, 278 MB
  less MLX peak on an 8 GB Mac, and a change to fixed-seed output.
- **Kept unquantized:** the talker's codec embeddings, the 15 code-predictor codec embeddings, every
  norm and bias (bf16); the Base speaker encoder (float); the speech tokenizer (fp32, byte-identical to
  Qwen's release).
- **Compute dtype** is bf16, so the talker KV cache is bf16.
- **`generation_config.json`** is upstream's, unchanged.
- **Marking:** every artifact also carries Meta's AudioSeal generator
  (`marking/audioseal_wm16_generator_fp16.safetensors`).
- **Precision caveat:** Qwen trained and evaluated in bf16 and recommends fp32 where bf16 is
  unavailable. A collaborator says the code predictor is "extremely sensitive to precision"
  (QwenLM#43); the context is half-precision assertion failures on CUDA, not a quality comparison
  of quantized weights (corrected 2026-11-11). No quantized checkpoint was ever evaluated upstream.
  Vocello quantizes all 51 code-predictor linear and head modules in both 3.0 tiers, which the
  local model files confirm (2026-11-11); the hybrid takes them from the 4-bit one.
- **Precision pre-screen (2026-11-11,
  [review §4.2](../audits/2026-11-11-qwen3-tts-quality-report-review.md#42-4-bit-against-8-bit) and
  [§4.3](../audits/2026-11-11-qwen3-tts-quality-report-review.md#43-where-the-loss-sits-mixed-precision)).**
  Quantization costs clone fidelity, measurably and by a small amount:
  - The 8-bit Base model's clones match the reference speaker better than the 4-bit model's by
    0.025 in ReDimNet2+ similarity (95% interval +0.016 to +0.034, 48 pairs).
  - An 8-bit code predictor under the 4-bit talker gives +0.010 (+0.002 to +0.019) for 56 MB
    (189.0 MB to 245.1 MB).
  - The 8-bit talker alone gives +0.007 for 712 MB.
  - Speed was not measured. The runs used the Python port, in English, and nobody listened, so
    this is a pre-screen, not a qualification.

### 2.4 Licenses

The five Qwen3-TTS checkpoints, the 12 Hz tokenizer and the QwenLM/Qwen3-TTS repository are
Apache-2.0; the technical report (arXiv:2601.15621) is CC BY 4.0; the AudioSeal generator each
artifact bundles is MIT.

---

## 3. Architecture

Numbers are for the 1.7B checkpoints unless noted; upstream line citations are in the research report
[§3](../audits/2026-10-17-qwen3-tts-model-research.md#3-architecture-as-implemented-upstream-17b-unless-noted).

```text
Script ─► Qwen2 BPE ─► text embedding + text_projection ─┐
Speaker row or x-vector (+ ICL reference codes) ─► codec ─┴─► Talker (28 layers)
                                                                │  one codebook-0 token per frame
                                                                ▼
                                   Code predictor (5 layers × 15 passes) ─► codebooks 1–15
                                                                │  16 codes per 80 ms frame
                                                                ▼
                                   12 Hz tokenizer decoder ─► 24 kHz mono PCM in [-1, 1]
```

### 3.1 Talker

| Parameter | 1.7B | 0.6B |
| --- | --- | --- |
| Hidden size | 2,048 | 1,024 |
| SwiGLU intermediate size | 6,144 | 3,072 |
| Layers | 28 | — |
| Attention heads / KV heads / head dim | 16 / 8 / 128 (q dim 2,048) | q dim 2,048, larger than the hidden size |
| Norm | RMSNorm, ε 1e-6 | — |
| RoPE θ; max positions | 1e6; 32,768 | — |
| Codec vocabulary; text vocabulary | 3,072; 151,936 | — |
| Code groups per frame | 16 | — |

A dash means the research report lists no difference from 1.7B.

- **Q/K norm.** Per-head RMSNorm on q and k before RoPE.
- **RoPE is split-half** (`rotate_half` over `cat(freqs, freqs)`), upstream (MQ L546-559, L615-619)
  and in Vocello (`Qwen3TTSTalker.swift:8-21`). The config's `rope_scaling.interleaved` only chooses
  which M-RoPE stream feeds each frequency, and all three position streams are equal, so this is plain
  1-D RoPE.
- **Text path.** `text_projection` is a SiLU MLP with bias; `codec_head` is untied.
- **Step input.** Each step's input is the sum of the previous frame's 16 codebook embeddings
  (codebook 0 from the talker's `codec_embedding`, 1–15 from the code predictor's) plus the text track
  (`Qwen3TTS.swift:2776-2798`).
- `position_id_per_seconds: 13` is in the config and read by no code.

### 3.2 Codec vocabulary and control ids

Ids 0–2047 are codebook-0 codes and the only ids the talker may sample; the rest are control,
language and speaker ids. The defaults below match the checkpoint config and the loader
(`Qwen3TTSConfig.swift:247-253`).

| Id | Token | Id | Token |
| --- | --- | --- | --- |
| 2148 | `codec_pad` | 2154 | `think` |
| 2149 | `codec_bos` | 2155 | `nothink` |
| 2150 | `codec_eos` | 2156 | `think_bos` |
| | | 2157 | `think_eos` |

**Languages:** english 2050, german 2053, spanish 2054, chinese 2055, japanese 2058, french 2061,
korean 2064, russian 2069, italian 2070, portuguese 2071; CustomVoice adds `sichuan_dialect` 2062 and
`beijing_dialect` 2074. **Speakers** are in §4. The engine looks both up in the checkpoint's
`codec_language_id` and `spk_id` tables, not in a hard-coded list (`Qwen3TTS.swift:318-343`).

### 3.3 Text tokenizer

`Qwen2Tokenizer` byte-level BPE from `vocab.json` and `merges.txt`, with no `tokenizer.json` and no chat
template. Special ids: `<|im_start|>` 151644, `<|im_end|>` 151645, `assistant` 77091, `<tts_pad>`
151671, `<tts_text_bos>` 151672, `<tts_text_eod>` 151673. The ChatML strings, the prefill order and the
`think`/`nothink` branch are wire format:
[prompting guide §1](qwen3-tts-prompting-guide.md#1-the-wire-format).

### 3.4 Code predictor (multi-token prediction)

Hidden 1,024, 5 layers, 16 heads / 8 KV heads, θ 1e6, vocabulary 2,048, with 15 codec embeddings at
talker width, 15 heads and `small_to_mtp_projection` (2,048 → 1,024; identity on 0.6B). Each frame
runs 15 sequential passes, one per residual codebook (`Qwen3TTS.swift:2703-2771`), with its own
sampling settings, no EOS and no repetition penalty (MQ L1671-1680, L1276-1299). The weights sit
under `talker.code_predictor.model.codec_embedding.{0…14}` and `talker.code_predictor.lm_head.{0…14}`
(`Qwen3TTSCodePredictor.swift:212`, `:273`).

### 3.5 Speaker encoder (Base only)

An ECAPA-TDNN without BatchNorm (MQ L95-393) whose output is 2,048 wide on 1.7B (1,024 on 0.6B). It
reads mono 24 kHz audio through a magnitude-mel frontend: 1,024-point FFT, hop 256, periodic Hann
window, reflect padding 384, 128 Slaney mel bins up to 12 kHz, `sqrt(re² + im² + 1e-9)` and
`log(max(·, 1e-5))`. Vocello's frontend, `qwen-speaker-mel-v1`, implements that contract
(`Qwen3TTSSpeakerMelFrontend.swift:11-22`); the clone artifact format is in
[`CLONE_ARTIFACT_FORMAT.md`](../../Packages/VocelloQwen3Core/CLONE_ARTIFACT_FORMAT.md). CustomVoice
speakers are not encoder outputs: each is a row of the talker's codec embedding, addressed by its
`spk_id`.

### 3.6 The 12 Hz speech tokenizer

The profile below is declared per model in `qwenvoice_contract.json` and checked at load
(`Qwen3TTSConfig.swift:496-529`). Internals are in the
[codec guide](mimi-codec-guide.md#1-summary).

| Parameter | Value |
| --- | --- |
| Sample rate; frame rate | 24,000 Hz; 12.5 Hz (80 ms per frame, `decode_upsample_rate` 1,920) |
| Quantizers | 16 decode; 16 valid of the encoder's 32 configured |
| Codebook size | 2,048 per quantizer |
| `semantic_codebook_size` | 4,096 in the config only: no official code reads it, and Vocello only checks the value |
| Bitrate | ~2.2 kbps (16 × 11 bits × 12.5 Hz), ~175× smaller than 16-bit 24 kHz PCM |

Three model-level facts matter for parity (§12):

- **Encoder.** Transformers' `MimiModel` without its decoder. Its q/k weights are stored for
  `rotate_half`, but Vocello's port applies `RoPE(traditional: true)`
  (`Packages/VocelloQwen3Core/Sources/MLXAudioCodecs/Mimi/Transformer.swift:130`; A-02, open, with
  no detectable effect on clone output in the 2026-11-11 pre-screen, §12). Its
  attention is full causal (`Transformer.swift:168`), which matches upstream: the configured 250-frame
  window applies only under FlashAttention-2, which the official loader does not select.
- **Decoder.** Qwen's own code. Upstream gives each of its 8 transformer layers a 72-frame sliding
  window; Vocello's decoder attends causally over the whole take (`Qwen3TTSSpeechTokenizer.swift:490-498`;
  A-03, open).
- **Output** ends in `clamp(-1, 1)`, not tanh (`Qwen3TTSSpeechTokenizer.swift:999`).

---

## 4. Built-in speakers

The roster, native languages and descriptions come from `qwenvoice_contract.json`; the codec ids and
dialect map come from the CustomVoice checkpoint config (`spk_id`, `spk_is_dialect`), which is what the
engine reads at runtime.

| Id | Display name | Native language | Codec id | Description (contract) |
| --- | --- | --- | --- | --- |
| `aiden` | Aiden | English | 2861 | Sunny American male voice with a clear midrange |
| `ryan` | Ryan | English | 3061 | Dynamic male voice with strong rhythmic drive |
| `vivian` | Vivian | Chinese | 3065 | Bright, slightly edgy young female voice |
| `serena` | Serena | Chinese | 3066 | Warm, gentle young female voice |
| `uncle_fu` | Uncle Fu | Chinese | 3010 | Seasoned male voice with a low, mellow timbre |
| `dylan` | Dylan | Chinese (Beijing dialect) | 2878 | Youthful male voice with a clear, natural timbre |
| `eric` | Eric | Chinese (Sichuan dialect) | 2875 | Lively Chengdu male voice with a slightly husky brightness |
| `ono_anna` | Ono Anna | Japanese | 2873 | Playful female voice with a light, nimble timbre |
| `sohee` | Sohee | Korean | 2864 | Warm female voice with rich emotion |

- **Default speaker:** `aiden` is Vocello's default (`defaultSpeaker`); upstream has none.
- **Cross-lingual use:** each speaker sounds best in its native language but can speak all ten
  (RM L187).
- **Dialect swap.** `spk_is_dialect` maps `eric` to `sichuan_dialect` and `dylan` to
  `beijing_dialect`. With language Chinese or Auto, those two speakers take the dialect language id
  instead (`Qwen3TTS.swift:324-329`), as upstream does (MQ L2118-2122). Production Custom never sends
  Auto (§7.2, D6), so in practice the swap fires when the language resolves to Chinese.

---

## 5. Generation modes

What each mode accepts and what the host sends (`GenerationSemantics.qwen3PromptAssembly`,
`GenerationSemantics.swift:617-696`). How to write the script, instruction and brief is the
[prompting guide](qwen3-tts-prompting-guide.md)'s subject.

| Mode | Voice identity from | Instruction | Reference transcript | Language when undetected |
| --- | --- | --- | --- | --- |
| Custom | the speaker's codec row | the delivery preset or free text, if the model supports it | — | `english` (D6) |
| Design | the instruction | the brief and the delivery, as one instruction | — | `auto` |
| Clone | the reference: x-vector, plus reference codes for ICL | none; the request type has no field for it | inline or saved-voice transcript | `auto` |

Custom and Design instructions are refused across all 10 supported languages if they ask for
celebrity imitation or voice impersonation (`validateQwenPromptContract`,
`GenerationSemantics.swift:916-932`), throwing the typed
`MLXTTSEngineError.disallowedVoiceImitation` refusal (`RF-73`, `b896fce1`, localized across all
10 languages and mapped to `invalid_input` in the CLI).

### 5.1 Built-in Voice (CustomVoice)

A preset speaker plus an optional delivery instruction. Instruction control exists on the 1.7B
CustomVoice checkpoint; upstream drops it on 0.6B, and the runtime keeps the same guard
(`supportsCustomInstructionControl`). For English output the host appends a diction sentence to the
instruction unless the instruction already asks for clarity; the rule, its exceptions and its
measurements are in the [prompting guide §8.2](qwen3-tts-prompting-guide.md#82-the-one-defect-the-audit-found).

### 5.2 Voice Design

The brief (at most 500 characters, `VoiceDesignBriefCatalog.descriptionLimit`) and the delivery form
one instruction, and the model samples a new voice that fits it on every call (QwenLM#4): Design has
no fixed speaker id. Design exists only at 1.7B. The English diction sentence applies here too
(`GenerationSemantics.swift:666`). For a voice that stays the same across takes, design it once and
clone the result (§5.4).

### 5.3 Voice Cloning (Base)

Two conditioning modes, chosen by whether a transcript resolves:

- **ICL (transcript-backed):** the speaker embedding plus the reference's codec codes and its
  transcript. Upstream requires `ref_text` for ICL (WM L436-438), and it should cover the **whole**
  reference: a transcript of only part of it is reported to make ICL loop without EOS. The report
  is MA#921, from one user with one clip and one text: on official PyTorch, three degenerate takes
  of three with a transcript covering about 6 s of a 10 s clip, and five normal takes of five with
  the full transcript.
- **x-vector only (audio-only):** the speaker embedding alone. Upstream ignores any transcript here
  and calls the quality lower (RM L243). An empty or whitespace transcript selects this mode; it never
  falls back to Voice Design.

A one-off reference uses only an inline transcript; a saved voice also reads its `.txt` sidecar
(`NativeCloneSupport.swift:783-801`). The Base model does not support instructions (QwenLM#25), and
Vocello's clone request has no field to carry one. Model-side conditioning details and Vocello's
open clone gaps are in §8.

### 5.4 Design, then clone

Qwen's recommended route to a reusable designed voice (RM L288-290; QwenLM#4): sample a design until
one fits, then use that take as a clone reference with its exact script as the transcript, and
generate every later line from the clone prompt.

---

## 6. Delivery presets

`Sources/QwenVoiceCore/EmotionPreset.swift` defines eight presets — Neutral, Happy, Sad, Angry,
Fearful, Surprised, Calm and Whisper — each shipping one instruction; Neutral is itself an instructed
preset. The user-facing intensity control was retired on 2026-08-02. The prompting guide owns the
preset copy, its measured recognizability and instruction language; it also adjudicates, in
[§9](qwen3-tts-prompting-guide.md#9-adjudicating-the-claims-already-in-this-repository), the
prompt-writing lessons this guide used to list. Two upstream facts frame them: emotive instructions
can add laughter, and Qwen's own suggested remedy is a negative constraint such as "very happy but
without laughing" (QwenLM#16); non-verbal sounds come out only implicitly (QwenLM#9).

---

## 7. Language handling

### 7.1 Supported languages

`Qwen3SupportedLanguage` (`SemanticTypes.swift:32-43`) lists Chinese, English, Japanese, Korean,
German, French, Russian, Portuguese, Spanish and Italian, plus `auto`. Each named language becomes its
codec language id (§3.2) and selects the `think` branch; `auto` sends no language id and selects
`nothink`. Qwen advises setting the language when it is known (RM L50, L167); its own evaluation
ran Seed-TTS and InstructTTSEval with language `auto` and the other benchmarks with an explicit
language (RM L465).

### 7.2 How a take's language is chosen

`GenerationSemantics.qwenLanguageHint` (`GenerationSemantics.swift:864-889`):

1. An explicit language on the request wins in every mode.
2. Otherwise the language is detected from the target script
   (`detectedQwenLanguage`, `GenerationSemantics.swift:1172-1196`). A script decides only when it
   carries most of the text: a mostly East Asian text resolves to Chinese, Japanese or Korean by the
   proportion of kana, Hangul and Han; a mostly Cyrillic text to Russian; anything else goes to
   `NLLanguageRecognizer` (`PromptLanguageDetector`), which separates the Latin-script languages and
   returns nothing when unsure.
3. Undetected: Custom falls back to `english` (D6), Design and Clone to `auto`.

For Clone, the reference transcript's language is conditioning metadata and never redirects the
target. D6's A/B knob, `QWENVOICE_CUSTOM_AUTO_LANGUAGE=on`, sends Auto for undetected Custom takes;
like every knob it needs the internal-diagnostics build and `QWENVOICE_DEBUG`
(`config/runtime-debug-knobs.json`).

Delivery-instruction language, including the one Mandarin preset cell, belongs to the
[prompting guide §4.4](qwen3-tts-prompting-guide.md#44-instruction-language-separate-inputs-unresolved-comparative-quality).
The language unit tests, the hint bench and the output round trip are in
[`telemetry-and-benchmarking.md` §5](telemetry-and-benchmarking.md#5-language-bench).

### 7.3 Dialects and accents

- Dylan and Eric take their dialect ids under Chinese (§4). Upstream reports dialect instructions as
  ignored (QwenLM#248).
- Accent requests in Voice Design are suggestions, not guarantees: Design in Spanish or French can
  sound English (QD#230), and Vivian and Serena carry a Chinese accent in other languages (QwenLM#359).
- Latin-script detection can be ambiguous on short texts; set the language explicitly when it
  matters.

---

## 8. Clone conditioning

What the model receives for a clone, and where Vocello departs from upstream. The host pipeline
(normalization, caches, persistence, review) is
[`ARCHITECTURE.md` §4.8](../ARCHITECTURE.md#48-voice-cloning-cache); transcript and ICL input rules
for users and the enrollment flow belong to the [prompting guide §2.3](qwen3-tts-prompting-guide.md#23-clone-input-the-transcript-and-the-reference).

### 8.1 The clone prompt

- **Both modes** extract the speaker embedding with the speaker encoder (§3.5) from the unpadded
  reference (an ICL prompt's trimmed and faded first, below; an audio-only prompt's as given), a finite `float32 [1, D]` vector cast to the talker's dtype only at the prefix slot.
- **ICL** also encodes the reference with the tokenizer's encoder, unpadded, as upstream does (since
  2026-11-11), after trimming its silent edges and fading it (G-07, since 2026-11-12; version
  `icl-ref-edges-trimmed-v4`). Vocello used to append 0.5 s of silence first (A-12,
  its own step); the clone screen's rule `reference-padding-none` adopted none: speaker similarity
  +0.019 (interval +0.001 to +0.039), trailing silence -22 ms (-35 to -8), the better family's error
  rate +0.012 (+0.002 to +0.026, the size of the screen's own noise floor), gross failures 2 and 4.
- **ICL target text** gets exactly one leading space unless its first letter is Han or kana
  (`Qwen3ICLTargetText.boundaryMarked`); upstream joins the reference and target tokens with no separator.
  Vocello added the space for French first-word drops (A-11, deliberate); since 2026-11-12 a Han or kana
  target joins as upstream's does, adopted by the `clone-cjk` screen's rule
  `icl-target-space-unspaced-scripts` (RF-52: no guard moved beyond the screen's floor, and 2 takes lost
  against 6).
- **ICL layout.** Vocello always lays the reference and target text over the reference's codec frames
  in the non-streaming overlay (mlx-audio lineage, G-14). Upstream's `generate_voice_clone` defaults
  to the streaming layout (WM L478), and a long reference in that layout speeds speech up
  (QwenLM#239). Pull request 362 proposes non-streaming as the default; as of 2026-11-11 it is
  open, from an outside contributor and unreviewed.
- **Decoder history.** Upstream's ICL decodes the reference codes plus the generated ones and drops
  the reference's share of the samples (WM L612-633). Vocello's streamed clones start from a cold
  decoder until 2026-11-12 (A-04). They now prime the decoder with the reference's codes, adopted by
  the clone screen on two seed sets (speaker similarity +0.060 and +0.056, error rate unchanged).
  Since A-26 the first streamed
  take of a reference keeps the primed state and later streamed takes restore it, bit for bit the
  same; a quality-first clone still decodes the reference on every take. No upstream report shows
  audible harm from a cold decoder: the one that was cited, QwenLM#219, was withdrawn by its author
  (§11.1).

### 8.2 Reference length and warnings

Qwen advertises a "3-second rapid clone" (RM L77). Vocello's duration thresholds come from the hosted
service's guidance, not from a documented limit of the open model. One check,
`CloneReferenceQuality` (`Sources/QwenVoiceCore/CloneReferenceQuality.swift`), serves enrollment, the
saved-voice list, a one-off reference in the Mac Studio and the engine, and reads the clip as the user
gave it (RF-51, fixed 2026-11-11; the audit's G-08 to G-11):

| Finding | Token | Effect |
|---|---|---|
| Under 10 s | `reference_duration_short` | Advice |
| 30 to 60 s | `reference_duration_long` | Advice |
| Over 60 s | `reference_duration_excessive` | Blocks |
| Under 0.053 s (1,280 samples) | (error of the voice analysis on the Mac) | The take is refused, as in 3.2.1 |
| Cannot be read | `reference_quality_unreadable` | Blocks |
| Silent (level under -66 dBFS) | `reference_near_silence` | Blocks |
| Source sampled below 16 kHz | `reference_source_rate_low` | Advice |
| Clipped | `reference_possible_clipping` | Advice |

- **Blocks** means three things. The review surfaces offer no "Keep voice". The saved-voice store
  refuses to commit such a candidate, so a one-shot enrollment cannot keep it either. And the engine
  refuses a one-off reference (`CloneReferenceQuality.Rejection`) before it loads a model, so the Mac
  Studio, line batches, long-form and the CLI's `--reference` share one policy and a refused clip
  costs no load. The apps show the reason (too long, or silent) from the catalog; the CLI reports
  `audio.input_too_long` or `audio.reference_silent`. A voice already saved keeps working.
- **Every surface measures the clip as the user gave it**, so they cannot disagree about it. The
  engine keeps its result per file state (path, size and modification time), so a take after the
  first, a long-form segment or a batch line reads no audio for the check again.
- **The source rate is read from the original file's header.** Preparation resamples to 24 kHz mono,
  so the earlier check of the prepared file never fired and 8 kHz telephone audio enrolled silently.
- **Clipping is counted as flat tops**: the signal held at the clip's own peak for 125 microseconds
  (three samples at 24 kHz), at least 0.5 times a second. On 476 licensed speech clips, at their own
  rates and resampled to 48 kHz, no clean clip is flagged (the highest has 0.43 a second), 89% of the
  same clips overdriven by 3 dB are, and 99% by 6 dB. A loud clean clip is not flagged, and a clip
  overdriven and then turned down still is. A lossy re-encode smooths the flat tops, so clipping baked
  into an AAC or MP3 file is not detected.
- **Enrollment runs the whole check; the saved-voice list reads only the header** (duration and
  source rate), so listing stays one cheap read per voice.
- **The iPhone recorder's Stop keeps a clip under 10 s on the recorder**, as the Mac's does.
- **Not checked:** whether the clip holds speech at all (a recording of room noise passes), and the
  bandwidth of a narrow-band clip that was upsampled before it reached Vocello. Silence and clipping
  are judged on the clip's first 30 seconds.

### 8.3 Identity and caching

A persisted clone prompt is valid only for the identity it was built under (the full key list is in
[ARCHITECTURE §4.8](../ARCHITECTURE.md#48-voice-cloning-cache)). Its speaker-feature version composes
the mel frontend version, the ICL reference-encode version and the MLX build
(`qwen-speaker-mel-v1+icl-ref-edges-trimmed-v4+mlx-swift-0.32.3`; `Qwen3TTSVoiceClonePrompt.swift:285-293`; F-06), so
an artifact built on an earlier MLX is rejected at load and rebuilt once from its reference.

- **The host's audio preparation is versioned** (G-13, fixed 2026-11-11, RF-51):
  `NativeAudioPreparationService.cloneReferencePreparationVersion` is folded into the reference's
  fingerprint, which keys the prepared file's name, the decoded-audio and prompt caches and the
  persisted prompt. Version 1 is the content digest earlier builds used, so nothing was invalidated;
  a change to preparation raises it, and each prompt is then rebuilt once.
- **Preparation was not reproducible until 2026-11-11** (found by running the clone screen against
  itself; RF-52). A reference that is not already 24 kHz mono 16-bit WAV was decoded and resampled
  by `AVAssetReader`, and that reader gives different samples from run to run: a 16 kHz WAV came out
  two ways, one sample apart in length, in three of five clips over twelve runs; an AAC file decoded
  three ways; a FLAC file came out 1,332 frames longer than it is. So one file enrolled twice can
  make two slightly different voices. Version 2 (`Resampling.singleCall`) decodes with
  `AVAudioFile` and resamples the whole clip with one `AVAudioConverter` call: the same samples
  every time, at the clip's exact length. The clone screen's recorded rule adopted it
  (`config/quality-screens.json`, `reference-preparation-v2`): two runs of it gave 190 identical
  takes of 190 where the old path gave 167 of 191, with no measurable cost in speaker similarity
  (-0.009, interval -0.025 to +0.006) or content errors (+0.003), and 22 ms more trailing silence
  on average (interval +6 to +40 ms, inside the rule's margin). Version 3 below keeps this
  resampling. `QWENVOICE_REFERENCE_PREPARATION=asset-reader` restores the old path in a
  diagnostics build.
- **Two channels are averaged** (version 3, the default since 2026-11-11), as upstream Qwen3-TTS
  (`librosa.load(mono=True)`, then `np.mean`) and the Python port (`ffmpeg -ac 1`) do. Versions 1
  and 2 mixed them as the sum over the square root of two, so a voice recorded on both channels came
  out 3 dB hotter than its source and clipped where it peaked above -3 dBFS. The `clone-stereo`
  screen (the clone screen's references saved as two-channel WAVs) adopted it under its rule
  `reference-mixdown-average`: speaker similarity +0.005 (interval -0.010 to +0.021), error rate
  +0.005 (-0.009 to +0.020), trailing silence +6 ms, gross failures 5 and 4. Not worse, and not
  shown better. A mono reference prepares to the same samples under versions 2 and 3, but its
  fingerprint changes, so every saved voice's prompt rebuilds once.
- **The codec encoder's implementation is still unversioned**, so the A-02 fix must add a version or
  saved voices keep their old reference codes (G-03, RF-52).

The in-memory clone prompt cache rarely helps today: every Clone take re-adopts the prompt from disk
before that cache is consulted (B-16, ER-06).

The device check for both conditioning modes, `scripts/ios_device.sh clone-conditioning`, is
described in [`telemetry-and-benchmarking.md`](telemetry-and-benchmarking.md) (§4.7b).

---

## 9. Generation parameters

### 9.1 Defaults

| Knob | Upstream `generation_config.json` | Vocello |
| --- | --- | --- |
| `do_sample` / `temperature` / `top_k` / `top_p` | true / 0.9 / 50 / 1.0 | same, for every take |
| `repetition_penalty` (talker codebook 0 only) | 1.05 | 1.05 |
| `subtalker_*` sampling | true / 0.9 / 50 / 1.0 | same, for every take |
| `max_new_tokens` | 8,192 | 2,048 |

Upstream's precedence is an explicit argument, then `generation_config.json`, then the wrapper's own
fallback (2,048; `model.generate` alone uses 4,096). Qwen's README examples and evaluation use 2,048
(RM L465), which is Vocello's fixed cap: 2,048 frames are 163.8 s of audio. Vocello's defaults are
`Qwen3GenerationConfiguration.officialQualityDefault`
(`Sources/QwenVoiceBackendCore/QwenVoiceBackendCore.swift:12-42`) and the contract's
`generationDefaults`.

### 9.2 One sampling for every take

Every take samples as the reference does (`Qwen3TalkerSamplingOverride.samplingConfiguration`,
`UnsafeSpeechGenerationModel.swift:101-146`):

| Stage | Temperature / top-p / top-k | Repetition penalty |
| --- | --- | --- |
| Talker | 0.9 / 1.0 / 50 | 1.05 |
| Subtalker (code predictor) | 0.9 / 1.0 / 50 | none |

Until 2026-11-12 a **take variation** setting could lower the talker: Balanced 0.8 / 0.95 and
Consistent 0.7 / 0.9 (and, until 2026-10-20, the subtalker with it). RF-58 retired it, with
Expressive, the reference, as the only sampling: the lower settings refused far more long-form
projects (18 of 32 under Consistent against 4 of 32 under Expressive; 8 of 32 even after a
Consistent segment sampled as Balanced, rule `long-form-consistent-talker`), RF-18's runaway
endings ran only under Consistent, and no measurement showed a benefit of either. Old settings,
plans and `--variation` arguments still decode, and the CLI warns that it samples as Expressive.
The internal-diagnostics knobs (`QWENVOICE_TALKER_*`, `QWENVOICE_SUBTALKER_*`) can still override
either stage for a screen. The Mac's exact path refuses top-p, min-p and greedy sampling, which it
does not port.

### 9.3 Decoding

The talker's sampler (`Qwen3TTSSampling.swift:173-372`, called at `Qwen3TTS.swift:2617-2653`) runs in this order:

1. **Float32 logits.** Logits are cast to float32 before sampling, as the reference does (D3,
   production since 2026-10-13).
2. **Suppression.** Ids 2048–3071 are set to −∞ except EOS (`Qwen3TTS.swift:2262-2263`), and EOS stays
   suppressed until two frames exist (`productionMinimumGeneratedCodeTokensBeforeEOS`,
   `Qwen3TTS.swift:213`), matching upstream's `min_new_tokens=2`.
3. **Repetition penalty.** 1.05 over the talker's previously generated codebook-0 ids.
4. **Temperature**, then **top-k**, then **top-p** (temperature first, ported from mlx-audio
   `a730a68`). Min-p is 0 in production.
5. **EOS.** EOS is filtered like any other token (D2, production since 2026-10-20). The older
   mlx-audio behavior re-inserted the EOS logit after the filters (`QWENVOICE_TALKER_FILTER_EOS=off`). The
   Mac's exact path refuses it.
6. A categorical draw from the request's own random state. The take ends at the first EOS or at the
   2,048-frame cap; a capped take ends as `maxTokens`, and its quality report records the cap.

The code predictor runs the same sampler with the subtalker stage, float32 logits, no suppression,
no EOS and no penalty; in production that stage is plain temperature and top-k, and since RF-46 it
runs inside the frame's one compiled function on keys the loop resolves from the request's random
state, drawing the same codes (`CompiledPassSampling`). The eager form serves the other stages and observed takes (`Qwen3TTS.swift:2731-2769`). Both production constants live in one value,
`.production = (fullTextConditioning: true, filtersEOS: true, float32Sampling: true)`, defined
twice and kept equal: `Qwen3ReferenceParity` in `Generation.swift` and `VocelloQwen3ReferenceParity`
in `Contracts.swift`. A long-form segment's request turns D1 off.

### 9.4 Text layout

How the target text reaches the talker is generation semantics. The token-level layouts are in the
[prompting guide §1](qwen3-tts-prompting-guide.md#1-the-wire-format).

- **Single takes** (Studio's Built-in Voice and Voice Design, streamed or not) lay the whole text up
  front, as upstream defaults `generate_custom_voice` and `generate_voice_design`
  (`non_streaming_mode=True`, WM L642, L738), and stream only the audio. **D1 was adopted for them
  on 2026-10-20** (RF-21, §11.2, §12).
- **Long-form segments and x-vector clones** use the streaming text layout: after the prefix, the
  text trails one token per codec frame, then `tts_pad` once it runs out (`Qwen3TTS.swift:2776-2783`).
  Text enters at 12.5 tokens/s against about 4–5 spoken, so an ~860-character segment's text is
  used up after about 16 s and the talker sees only `tts_pad` for the remaining ~40 s (A-01). RF-18's
  screen kept this layout for long-form segments.
- **ICL clones** use the non-streaming overlay (§8.1).

### 9.5 Seeds and reproducibility

Every request carries an effective seed (requested or random) and runs on its own MLX random state;
the sampling algorithm version is 2 (`Generation.swift:79-91`). Seeded takes are deterministic on one
build: a rerun of a fixed seed reproduced its PCM byte for byte in the RF-18 screens. 4.0 on the Mac
reproduces the takes that 3.2.1 made on a Mac with neural accelerators. The iPhone's 4.0 engine does not. A seed does not
reproduce takes across these changes of 3.x either (this list is the one the other guides link to):

- D3 float32 sampling (`c62390d6`, 2026-10-13, RF-14);
- the CONV-21 refresh to mlx-swift 0.32.3 (`57196483`, 2026-10-16), whose inverse-CDF categorical
  draws differently for Vocello's `[1, V]` logits (ml-explore/mlx#4177; F-02, accepted with a
  release-note line);
- RF-18's subtalker and EOS changes (`7a125aaf`, 2026-10-20), which change Balanced and Consistent
  takes most;
- RF-21's whole-script text layout for single streamed takes (`9cd075bd`, 2026-10-20, §9.4), which
  changes every streamed Built-in Voice and Voice Design take; long-form segments keep the
  trailing-text layout;
- RF-53's Consistent long-form talker (2026-11-12, rule `long-form-consistent-talker`), which
  sampled a long-form segment under Consistent at 0.8 / 0.95 and changed only those segments;
- RF-58's single sampling (2026-11-12), which retires Balanced and Consistent: a seed that ran
  under either now gives the Expressive take, and Expressive takes do not change.

The refresh also moved mlx-swift-lm to 3.32.3, swift-transformers to 1.3.5 and swift-huggingface to
1.0.0. The pins are in [`mlx-guide.md` §9.1](mlx-guide.md#91-current-pins) and the refresh's notes in
[§9.5](mlx-guide.md#95-what-the-0323-move-changed).
Since CONV-21, prewarm also draws once through the production sampler, with and without top-p, on a
private seed-0 state that no take reads, and discards the draws (`Qwen3TTS.swift:674-710`). The
sampler's kernels therefore compile during prewarm instead of in the first take, and no output
changes.

### 9.6 Streaming

`GenerationSemantics.appStreamingInterval` is 0.32 s, 4 codec frames, the same size as the
technical report's 4-token packet. Chunk policy, live preview and the preview knob are
[ARCHITECTURE §4.6](../ARCHITECTURE.md#46-streaming); every knob is registered in
`config/runtime-debug-knobs.json`.

### 9.7 Long-form

The long-form planner fills each segment up to a 300-unit budget (`LongFormPlanning.swift:131`; about
867 characters, about 60 s; C-02), and each segment is one streamed take, so long segments meet A-01's
text exhaustion. The RF-18 screens kept that budget: a 200-unit budget (C2) failed 15 of 56 projects
under Consistent against 9 for the control, so C-02 was not adopted. Consistent is retired (RF-58);
the long-form refusals left under Expressive, mostly in Chinese, Japanese and Korean, were RF-55's
subject (§11.2; the shipped `attn` hybrid model is in [`hybrid-model.md`](hybrid-model.md)). Shipping behavior is in
[`long-form-generation.md`](long-form-generation.md).

---

## 10. Performance

### 10.1 Compute per frame

| Component | Work per 80 ms frame |
| --- | --- |
| Talker | 28 layers, one pass |
| Code predictor | 5 layers × 15 passes = 75 layer passes |
| **Transformer total** | **103 layer passes per frame, about 1,288 per second of audio**, before the decoder |
| Decoder | RVQ decode, 8 transformer layers, two ×2 upsamplers and the SEANet decoder over each chunk (fp32 weights) |

### 10.2 Latency

Qwen's numbers (technical report Table 2; internal vLLM with torch.compile and CUDA Graphs; a packet
is 4 tokens, 320 ms of audio):

| Model | First packet | RTF |
| --- | --- | --- |
| 12Hz-0.6B | 97 ms | 0.288 |
| 12Hz-1.7B | 101 ms | 0.313 |
| 25Hz-1.7B (never released) | 150 ms | 0.253 |

Measured on Vocello before the CONV-21 refresh (engine audit, section D): the iPhone 17 Pro's Speed
token loop ran at 24.7 tokens/s (RTF 0.55–0.59), and the M6 Mac at 50–52 tokens/s (RTF 0.27). The
refresh left RTF, memory and audio QC unchanged on the M6 and raised its warm first chunk from 146 to
155 ms ([mlx-guide §9.5](mlx-guide.md#95-what-the-0323-move-changed)). Memory policy per device is
[ARCHITECTURE §4.5](../ARCHITECTURE.md#45-memory-policy).

---

## 11. Failure catalogue

### 11.1 Upstream failure modes and their status in Vocello

From the research report [§5](../audits/2026-10-17-qwen3-tts-model-research.md#5-known-failure-modes),
updated for RF-18. The upstream readings in the clone, loop and number rows were corrected on
2026-11-11 against the [counter-verification review, §5](../audits/2026-11-11-qwen3-tts-quality-report-review.md#5-citations-that-do-not-hold).

| Symptom | Upstream reports | In Vocello |
| --- | --- | --- |
| Missing EOS, run-on, noise | QwenLM#118 (~0.5% of Base runs never emit EOS), #305 (5 minutes of noise on a cross-lingual year; a single report, run on vLLM-Omni), #258, #318; reproduced on official CUDA (VO#6158) | The 2,048-frame cap ends them as `maxTokens`. RF-18's runaway endings (the cap, or 10 s or more of terminal silence) ran only under Consistent: 3 in the control, 0 after the subtalker fix. VO#8569's budget and fresh-seed retry are ER-11 candidates |
| Truncated last words | #55 (Japanese and Korean), #181 (last two words), QD#161; MA#882 (fixed by removing EOS re-insertion) | D2 adopted 2026-10-20; it changed no Expressive take (§11.2) |
| Pace drift and long silences in long takes | #239 (rate climbs: text fed at 12.5 tokens/s against ~4–5 spoken), PR #362 (open and unreviewed, from an outside contributor: +16.7% with a 12.9 s reference in streaming, 0.0% non-streaming), #290 | A-01's streaming text layout (§9.4) is the leading mechanism; long-form segments keep it (RF-18) and single takes have the full text since RF-21; Consistent known limitation (§11.2) |
| ICL loops without EOS | MA#921, reported by one user on one clip and one text: on official PyTorch, 3 degenerate takes of 3 with a transcript covering about 6 s of a 10 s clip, and 5 normal takes of 5 with the full transcript | Fixed 2026-11-11 (G-01, RF-51): recognized text that does not reach both ends of the clip's audible span needs the user's edit, review or audio-only choice before it saves or conditions a take |
| Clone identity, accent leaks and echoes | #80 (about 20% wrong speaker, from one user in an all-English setup on vLLM-Omni; the cross-language remark in that issue is separate and unquantified). #134 (the source accent is kept across languages; user reports, no maintainer confirmation). #341 (clones whose output begins with the last words of the reference transcript, on the official PyTorch code at full precision; the author verified the trim arithmetic and supposed the model runs past the reference boundary; no maintainer answered; one commenter fixed one voice of six by cutting the reference's last phrase). #119, #200 (onset noise or stray syllable). #219 is withdrawn: it concerned a non-streamed Built-in Voice take, and its author found the WAV clean and the fault in an MP3 encoder's delay | Recorded references can end abruptly; since 2026-11-12 a transcript-backed reference's silent edges are trimmed and it is faded in and out before conditioning reads it (G-07, adopted by the clone screen's rule `reference-edges-trimmed`: no guard harmed, trailing silence 15 ms shorter, RF-52). #341 never mentions abrupt endings, so the link between them and echoes is Vocello's own unmeasured inference. Streamed clones decode after the reference's codes since A-04 was adopted (2026-11-12). Cross-language references are not flagged (G-16–21) |
| Numbers across languages | #68, #151, #305, #256, #328, QD#330. All five QwenLM issues were closed by the inactivity bot with no maintainer reply; #256 and #328 are misreadings, not wrong-language readings; #305 is a single report run on vLLM-Omni; none concerns abbreviations | The planner does not pre-normalize numbers |
| Accents and dialects | #134, #359, QD#230, #248 | Design accents and dialect control are suggestive only (§7.3) |
| Precision | #333 (NaN under FlashAttention-2), #355 (fp16 logit overflow) | D3: float32 sampling since 2026-10-13 |
| Fine-tuning | #179, #278, #337, #371 and others | Out of scope: Vocello ships no fine-tuning |

### 11.2 Vocello's known limitations

- **Consistent long-form takes stalled; the variation is retired (RF-58).** About one-minute
  segments under Consistent could pause for seconds or never reach end of speech, and Fast QC
  refused the segment. Every take samples as Expressive since 2026-11-12. The record that led there,
  RF-18's follow-up screen (pre-registered, Mac CLI on mlx-swift 0.32.3, 56 long-form projects per
  arm; engine audit [A2](../audits/2026-10-16-engine-runtime-audit.md#a2-rf-18-long-form-pacing-due-oct-22)):

  | Arm | Variation | Change | Failed projects of 56 | Runaway endings |
  | --- | --- | --- | --- | --- |
  | C0 | Consistent | none (control) | 9 | 3 |
  | C1 | Consistent | reference subtalker | 2 | 0 |
  | C2 | Consistent | planner budget 200 | 15 | 5 |
  | C4 | Consistent | EOS filtered (D2) | 7 | 2 |
  | E0 | Expressive | none (control) | 0 | 0 |
  | E2 | Expressive | planner budget 200 | 0 | 0 |
  | E4 | Expressive | EOS filtered (D2) | 0 | 0 |
  | C1 + C4 | Consistent | both shipped changes | 2 | 0 |

  C1 and D2 shipped together; C2 did not. E0 and E4 were byte-identical on all 56 projects, so the
  effect is C1's. The first RF-18 screen had already rejected D1: pooled, D1-on failed 3 of 23 long
  segments and D1-off 2 of 27, all under Consistent. The November long-form screen (projects of
  twenty sentences, Fast QC v10) still refused 18 of 32 Consistent projects, mostly for silent gaps
  past 2 s and slow delivery; sampling the talker as Balanced does (0.8 / 0.95) refused 8, with the
  error rate flat, and shipped for long-form segments on 2026-11-12 (rule
  `long-form-consistent-talker`, RF-53) until RF-58 retired the variation the same day. Under
  Expressive, Speed still refuses long-form projects most in Chinese, Japanese and Korean: of the 72
  projects of seed sets 13 to 15 (six strata), Speed generated 56, the `attn` hybrid 65 and Quality 68
  (RF-55, [hybrid-model.md](hybrid-model.md)).
- **Korean long-form projects stop most often (RF-60).** Of the 12 Korean projects of seed sets 13
  to 15 (Mac, Expressive), Speed generated 3, the `attn` hybrid 6 and Quality 9. A segment that fails
  Fast QC stops its project, and resuming it generates a new take of that segment. No recipe
  screened so far closes the gap: an 8-bit code predictor showed nothing (RF-55), full-text
  conditioning (`D1`) on shipped `hybrid-attn` (`long-form-korean-d1-attn`, RF-70 Exp 1, 2026-11-23)
  was decisively `REJECT`ed (2/3 seed sets spiked `+0.152` and `+0.324` in paired error rate from
  32–44 s of skipped text), and the hybrid refuses 6 against Speed's 9. So the maintainer chose on
  2026-11-13 to document the limitation and warn up front: both apps show a caution under a
  long-form script that Auto sends as Korean (`GenerationSemantics.resolvesToKorean`, before
  Generate and in the Mac batch sheet; also surfaced directly in the Mac and iOS UIs since `bb006502`),
  and `vocello` adds a `long_form_korean` warning. Explicit Korean requests receive the
  same caution. Even a completed section can diverge from the script while the voice
  continues. Check the whole segment, including its ending. See [segment replacement](long-form-generation.md#planning-and-execution-on-main)
  and the [paired Mac check](qc.md#does-a-missing-sentence-follow-the-recording).
  Korean single takes refuse far less often (Speed
  4 of 52 exploratory takes, Quality none). The iPhone's Korean long-form rate is not measured.
- **Single takes see their whole text (D1, adopted 2026-10-20, RF-21).** With the streaming text
  layout, a short take that opened with a sigh or a long pause could feed its whole script before
  speech started; the talker then saw only `tts_pad` and whispered or mumbled (a French take ran to
  35 s and Fast QC rejected it). RF-20's pre-registered screen (Mac CLI, Expressive, 251 takes per
  arm) favored full text: 5 gross failures against 10, sentence medians within 16%. Its first
  rule also required the Mac language bench to pass, and D1 garbled one Japanese bench take, so
  RF-20 declined it. The maintainer then had both ASR families score every saved screen take under a
  second pre-registered rule: wrong-content takes fell from 31 to 16 of 248 (19 against 34 failures
  with the rejections), with no language worse by two, and the maintainer adopted D1 for single
  takes. Two costs remain: Voice Design ends with a longer trailing pause (3 rejections for 1.2–1.5 s
  of terminal silence in 50 takes, none with streaming text), and the same seed no longer reproduces
  a take made before RF-21.
- **Clone references.** The gaps in §8.2 and §8.3. "Use audio only" on a saved voice with a
  transcript no longer conditions on that transcript (G-02, fixed 2026-11-11, RF-51).
- **No human listening for 3.x.** Machine screens catch gross failures only; subtle defects ship as a
  documented limitation ([v3.0.0](../releases/v3.0.0.md) and [v3.1.0](../releases/v3.1.0.md) release notes).

### 11.3 Model limits Qwen states

- Base has no instruction support, because 12 Hz control is unstable (QwenLM#25).
- Voice Design gives a new voice on every sample (QwenLM#4).
- Emotive instructions can add laughter (QwenLM#16); non-verbal sounds come out only implicitly
  (QwenLM#9).
- Use fp32 where bf16 is unavailable (QwenLM#43).
- The unreleased 25 Hz model is the steadier one for long-form (technical report §4.2.6).

---

## 12. Parity ledger

This ledger compares Vocello with Qwen's reference, not with 3.2.1. The Mac's exact path keeps every choice
of 3.2.1 and refuses the switches that would change one (`QWENVOICE_TALKER_FILTER_EOS`,
`QWENVOICE_SAMPLER_FLOAT32`, `QWENVOICE_ENCODER_ROTARY`, `QWENVOICE_DECODER_WINDOW`, `QWENVOICE_ICL_TARGET_SPACE`,
`QWENVOICE_REFERENCE_EDGES`, `QWENVOICE_REFERENCE_PADDING` and `QWENVOICE_CLONE_DECODER_HISTORY`).

Every verified place Vocello's runtime departs from Qwen's reference implementation (`qwen_tts` at
`022e286b98`, transformers 4.57.3), as of 2026-10-20, with the A-02 and precision measurements of
2026-11-11. The research report
[§8](../audits/2026-10-17-qwen3-tts-model-research.md#8-parity-ledger) carries the upstream citations.

| ID | Divergence | Upstream | Vocello | Status | Owner |
| --- | --- | --- | --- | --- | --- |
| D1 / A-01 | Text layout of streamed Custom and Design takes | whole text up front; audio streamed | the same for single takes; long-form segments trail one text token per frame, then `tts_pad` | **adopted for single takes** 2026-10-20 (RF-21, §11.2); long-form kept streaming by RF-18; `QWENVOICE_FULL_TEXT_CONDITIONING=off` restores trailing text, `=on` extends full text to long-form | ER-03 |
| D2 | EOS after top-k/top-p | filtered like any token | filtered | **adopted** 2026-10-20 | — |
| D3 | Sampling precision | float32 logits | float32 logits | **adopted** 2026-10-13 | — |
| — | Subtalker sampling | 0.9 / top-k 50 / top-p 1.0 for every request | same, for every take | **adopted** 2026-10-20 (RF-18's C1 arm) | — |
| D5 / A-04 | Decoder history for streamed clones | decodes reference plus generated codes, then trims | primed with the reference since 2026-11-12 | matches; adopted by `clone-decoder-history-primed-confirm`; the primed state is reused since A-26 | RF-52 |
| D6 | Custom with no detected language | `nothink`, no language id | English plus the English diction sentence | open, by design; `QWENVOICE_CUSTOM_AUTO_LANGUAGE=on` is the A/B arm | ER-05 |
| A-02 | Mimi encoder RoPE | `rotate_half` on permuted q/k weights | `traditional: true` | stays adjacent-pair, because 4.0 reproduces 3.2.1; Swift clone screen `encoder-rotary-split-half` (RF-52, 2026-11-11) was INCONCLUSIVE pointing at harm (ASR error +0.021, gross failures 2→5; [`mimi-codec-guide.md` §2.2](mimi-codec-guide.md#22-the-rotary-embedding-bug-a-02)) | ER-04 |
| A-03 | Decoder attention | 72-frame window in all 8 layers; batch decode in 300-frame chunks with 25 of context | full causal; KV grows for the whole take | stays, because 4.0 reproduces 3.2.1; `RF-54` declined 2026-11-24 in `f070f41a` | PA-16 |
| — | Encoder attention | full causal (the window applies only under FlashAttention-2) | full causal | matches; do not add the 250-frame window | PA-16 wording |
| A-11 | ICL target text | no separator after the reference text | none before a Han or kana target since 2026-11-12; one leading space otherwise (French first-word drops) | matches for Han and kana; adopted by the `clone-cjk` screen's rule `icl-target-space-unspaced-scripts` | RF-52 |
| A-12 | ICL reference padding | none | none since 2026-11-11 (`icl-ref-unpadded-v3`; 0.5 s of silence before) | matches; adopted by the clone screen's rule `reference-padding-none` | RF-52 |
| G-07 | Clone reference edges | taken as given | a transcript-backed reference trimmed at its silent edges (100 ms kept around its sound) and faded over 10 ms since 2026-11-12 (`icl-ref-edges-trimmed-v4`); audio-only taken as given | **adopted** by the clone screen's rule `reference-edges-trimmed` | RF-52 |
| G-14 | ICL layout | streaming by default (PR #362, open and unreviewed, proposes non-streaming) | non-streaming overlay | deliberate | ER-03 |
| — | Repetition penalty scope | talker codebook 0 only | same | matches | — |
| — | Minimum frames before EOS; special-id suppression | 2; 2048–3071 except EOS | same | matches | — |
| — | Dialect speakers under Chinese or Auto | dialect language id | same | matches | — |
| — | Talker RoPE; decoder output | `rotate_half`; `clamp(-1, 1)` | same | matches | — |
| — | Token cap | 8,192 in the config; 2,048 in evaluation | 2,048 | deliberate (= evaluation) | — |
| — | Codec precision | bf16 in the README setup; the file is fp32 | fp32 in 3.2.1 and on the Mac, FP16 matrices in the iPhone's 4.0 engine | deliberate (an f16 codec opened streamed clone takes with a burst; withdrawn 2026-09-14) | — |
| — | Weights | bf16 | `attn` hybrid (RF-55/RF-59): 4-bit affine, group 64 base with 8-bit `text_embedding` and 8-bit talker `self_attn.{q,k,v,o}_proj` (113 per-layer 8-bit entries; §2.2–§2.3) | deliberate; never evaluated upstream; in the 2026-11-11 pre-screen 8-bit clones match the reference speaker better than 4-bit ones by 0.025 (§2.3) | — |

**A-02, measured on 2026-11-11** ([review §4.1](../audits/2026-11-11-qwen3-tts-quality-report-review.md#41-the-encoders-rotary-convention-a-02)).
The finding stays open, and its effect is no longer unmeasured:

- **The divergence is real.** The Hugging Face conversion script permutes the rows of the q and k
  projections for split-half rotary (verified upstream on 2026-11-11), Qwen runs that code, and
  Vocello's encoder applies the adjacent-pair form.
- **The stored codes differ.** The Swift encoder's stored codes match the reference encoder's on
  31% of codes. They match an emulation of the adjacent-pair rotary on 96.8%, and on 100% of the
  first codebook.
- **Both code sets decode equally close to the input:** speaker similarity 0.983 for the
  reference codes against 0.981.
- **Clone output does not change detectably.** A pre-screen in the Python port (English, clean
  references, 96 paired clones) found +0.004 speaker similarity for the fix (95% interval -0.003
  to +0.011) and an identical word error rate.
- **Upstream ports.** mlx-audio's commit `6549fc2` added the encoder with the correct setting from
  the start; it did not fix a measured defect. mlx-audio-swift `main` still has the wrong
  convention.

The Python pre-screen did not cover other languages, cross-language or noisy references, long targets
or the Swift runtime. The subsequent Swift clone screen (`encoder-rotary-split-half`, RF-52,
2026-11-11, [`mimi-codec-guide.md` §2.2](mimi-codec-guide.md#22-the-rotary-embedding-bug-a-02))
finished INCONCLUSIVE with the direction pointing at harm (better-ASR error rate `+0.021 [+0.005,
+0.041]`, gross failures `2 → 5`, speaker similarity `−0.007`), so the encoder keeps the
adjacent-pair convention.

The audit's A-06 and A-07 are D2 and D6. One constraint follows from D1 (A-05): a talker KV window
would evict the unspoken script under the streaming text layout, so a window is allowed only with a
full-text layout.

Everything else the audit compared matched: the chat template, the talker, the code predictor, the
sampler order, the streaming decoder's conv state, the codec math, the speaker encoder and the
quantized load. Ports and fixes in mlx-audio, mlx-audio-swift and vLLM-Omni since Vocello's fork are
in the research report [§6](../audits/2026-10-17-qwen3-tts-model-research.md#6-ports-and-changes-since-the-fork).

---

## 13. Source-of-truth files

| File | What it owns |
| --- | --- |
| `Sources/Resources/qwenvoice_contract.json` | Models, variants, repositories and revisions, capabilities, tokenizer profile, generation defaults, speaker roster |
| `Sources/QwenVoiceBackendCore/QwenVoiceBackendCore.swift` | `Qwen3GenerationConfiguration` defaults and the upstream provenance |
| `Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift` | Request sampling: the reference's stages, the diagnostics knobs and reference-parity arms |
| `Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Generation.swift`, `…/VocelloQwen3Core/Contracts.swift` | `Qwen3ReferenceParity.production` and the sampling policy types |
| `Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTS.swift` | Prefill, the generate loop, the sampler, clone prompts, prewarm |
| `Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSTalker.swift`, `Qwen3TTSCodePredictor.swift`, `Qwen3TTSConfig.swift` | Talker, code predictor and config defaults |
| `Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSSpeechTokenizer.swift`, `…/MLXAudioCodecs/Mimi/Transformer.swift` | The 12 Hz tokenizer's decoder and encoder |
| `Sources/QwenVoiceCore/GenerationSemantics.swift` | Prompt assembly, language selection, the diction sentence, prompt validation |
| `Sources/QwenVoiceCore/NativeCloneSupport.swift` | Clone references: transcript resolution, warnings, prompt caching |
| `Sources/QwenVoiceCore/EmotionPreset.swift` | The eight delivery presets |
| `config/runtime-debug-knobs.json` | Every diagnostics knob named here |

---

## 14. External references

- Qwen3-TTS repository: https://github.com/QwenLM/Qwen3-TTS (reviewed at `022e286b98`, 2026-03-17)
- *Qwen3-TTS Technical Report*, arXiv:2601.15621
- Vocello's research and its sources: [`2026-10-17-qwen3-tts-model-research.md`](../audits/2026-10-17-qwen3-tts-model-research.md)
- Vocello's pinned MLX conversions: https://huggingface.co/PowerBeef02
- Mimi codec (Kyutai): https://kyutai.org/codec-explainer; paper: Moshi, arXiv:2410.00037
- **Not authoritative:** the official Hugging Face demo Space (it bundles pre-February tokenizer code
  with the old transposed-conv trim and length rule), the Mintlify "documentation site" (no publisher,
  not linked by Qwen), and the community MODEL.md write-up, whose RoPE, tanh, 4,096-codebook and
  25 Hz claims are wrong

</details>
