---
status: active
owner: backend-and-platform
reviewed: 2026-12-15
summary: Qwen3-TTS reference encoding and decoding, Metal 4 streaming, derived weights, measured decoder context effects and historical 3.x codec research.
sourceOfTruth:
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiEncoder.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDecoder.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDerivedWeightsCache.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactMimiEncoder.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactMimiDecoder.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactSynthesizer.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4SpeakerEncoder.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4SpeakerMelFrontend.swift
  - Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/MimiCodecMetal4Tests.swift
  - Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/SpeakerEncoderMetal4Tests.swift
  - config/encoder-golden-codes.json
  - scripts/qwen3_reference.py
  - scripts/qwen3_codec.py
  - scripts/qwen3_context.py
  - Tests/VocelloCoreTests/Metal4Qwen3ReferenceTests.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/RuntimeRefactorContracts.swift
  - Sources/QwenVoiceCore/NativeMemoryPolicyResolver.swift
  - docs/audits/2026-10-17-qwen3-tts-model-research.md
  - docs/audits/2026-10-16-engine-runtime-audit.md
  - docs/audits/2026-11-11-qwen3-tts-quality-report-review.md
---
# Qwen3-TTS 12 Hz Speech Tokenizer Guide

## Metal 4 codec on main

The product family is named **Qwen3-TTS 12 Hz**. The codec emits **12.5 frames per second**.
Each frame has 16 codes and expands to 1,920 samples at 24 kHz. The codec source file remains
`speech_tokenizer/model.safetensors`. The 4.0 candidate runs the codec in
[`VocelloMetal4Core`](../../Packages/VocelloMetal4Core/README.md) using ahead-of-time
compiled shaders. Follow the [model guide](qwen3-tts-guide.md) for sampling and EOS.

**Two codecs.** The Mac app and the CLI encode voice samples and decode codes with MLX's own FP32 kernels
([`ExactMimiEncoder`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactMimiEncoder.swift),
[`ExactMimiDecoder`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactMimiDecoder.swift)).
They give the samples of 3.2.1 on the same kind of chip. The iPhone app still uses the first Metal 4 codec,
with FP16 matrices, which sounds different from 3.2.1 for the same codes. See the
[parity plan](claude-takeover-plan.md#where-the-plan-stands).

### Reference audio

The bridge checks the actor's conditioning cache before normalizing a miss to 24 kHz mono.
`extractVoiceClonePrompt` of the loaded engine
([Mac](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactSynthesizer.swift),
[iPhone](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift))
requires nonempty finite input. The Mac takes 1,280 samples (0.053 seconds) to 2 minutes, as 3.2.1 did, and
reports anything else as a problem of the sample. Audio-only conditioning uses the speaker encoder.
Transcript-backed ICL requires reference text and the Mimi encoder. The shipping options
trim and fade reference edges on the ICL path, add zero trailing samples, use adjacent-pair
encoder rotary and prime the decoder with reference codes. Priming discards reference PCM.
Its state may be reused by digest. The iPhone keeps one primed state of up to 48 MiB. The Mac keeps
the states of up to four voices in memory that the system can take back under pressure. A voice whose
state is gone is decoded again. This cache is separate from the
[clone prompt cache](../ARCHITECTURE.md#48-voice-cloning-cache).

### Which reference computations matter

Transcript-backed cloning uses both the [published codec](https://huggingface.co/Qwen/Qwen3-TTS-Tokenizer-12Hz/blob/7dd38ad4e9bad454aae9cd937d0cd577604fe229/config.json) and the speaker encoder in the [Base checkpoint](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base/blob/fd4b254389122332181a7c3db7f27e918eec64e3/config.json).
Speaker-only cloning bypasses the codec encoder.
The speaker encoder consumes a 24 kHz signal, 1,024-sample FFT and window, 256-sample hop and
128 mel bins from 0–12 kHz. Reflection padding adds 384 samples at each end.
An ECAPA-style network uses temporal convolutions and three squeeze-excitation
Res2Net blocks, aggregates features and pools weighted means and standard
deviations before producing 2,048 values. Widths are 512/512/512/512/1,536
and dilations 1/2/3/4/1. Never run this path on the 16 kHz resampling used for
an offline speech recognizer.
[Mel extraction](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1940-L1954) ·
[Speaker encoder](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L317-L401) · [Configuration](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/configuration_qwen3_tts.py#L24-L87)

The ICL codec encoder reduces the time axis by `8 × 6 × 5 × 4 × 2`.
Its eight-layer transformer has width 512, eight 64-wide heads and a
2,048-wide feed-forward layer. The stored quantizer has 32 levels. The
[public wrapper keeps the first 16](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py#L933-L988). With ICL the
[Python wrapper](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L612-L633) concatenates reference and
output codes and removes the reference audio after decoding. Vocello
primes decoder state and discards those samples. Compare the first target
samples on a cache hit as well as a miss. Speaker-only input has no such
codec history. In installed files, the encoder has 56,234,304 parameters
and the decoder 114,323,137, all FP32 before cache derivation.

The [decoder](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py#L789-L884) uses two residual-quantizer groups.
Each group sums 256-wide vectors and projects to 512. Add their projected
outputs, apply the causal front convolution and the eight-layer transformer,
then the upsamplers. The decoder transformer uses 16 heads of width 64,
512 residual channels, 1,024 FFN channels, rotary base 10,000 and RMS
epsilon 1e−5. Upsampling by `2 × 2 × 8 × 5 × 4 × 3` produces exactly
1,920 samples per group. Retain convolution tails, transpose overlap,
dilation and nonlinear activation state at chunk boundaries.

| Question | Source and consequence |
| --- | --- |
| Does the first code have 4,096 entries? | The config has `semantic_codebook_size=4096`, but the [constructor](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py#L824-L837) uses `codebook_size=2048` for **both** groups. The embedding shapes agree. Never admit 2,048–4,095 as speech IDs. |
| Should encoder rotary use split halves? | [Transformers 4.57.3 Mimi](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/models/mimi/modeling_mimi.py#L463-L509) uses split halves. Vocello keeps adjacent pairs for ICL. The earlier split-half Clone screen was inconclusive and gross failures rose from two to five. Keep the two conventions and cached prompts distinct. |
| Does the encoder require a 250-frame mask? | The configuration alone is insufficient. The pinned Mimi eager and SDPA paths use causal attention here. Check the attention implementation as well as the config before adding a window. |
| Is the decoder equivalent after 72 or 300 frames? | The [upstream transformer](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py#L487-L563) selects sliding attention with a 72-frame setting. [Chunked decoding](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py#L886-L902) restarts in 300-frame blocks with up to 25 preceding frames. Vocello keeps continuous full causal history. The 72-frame proposal was declined at `f070f41a`. Changing either choice needs its own registered test. |

### What the Clone fixtures verify

The [mel front end](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4SpeakerMelFrontend.swift)
follows the [published magnitude calculation](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L435-L464).
Use a periodic Hann window, one-sided STFT with no further centering,
`sqrt(real² + imag² + 1e-9)`, Slaney-normalized mel filters, then
a natural log with a 1e−5 floor. Applying the filters to squared
magnitudes or taking the log earlier changes the input to the speaker
network. An input of 384 samples fails the padding check. At 385 the
front end can produce one frame. This is a numerical boundary and says
nothing about the reference length needed to keep a voice recognizable.

In the installed suite at `913e7f40`, the [speaker tests](../../Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/SpeakerEncoderMetal4Tests.swift)
checked nine reference mel values within 0.001, sign invariance and a
repeatable 2,048-value embedding. Six selected coordinates were within
0.0001 of an MLX CPU reference. The compact and ordinary pooling paths
were compared at ten lengths from 5 to 5,625 frames. These checks do
not compare all voices with a native speaker or all 2,048 coordinates
against upstream inference.

The [committed encoder vectors](../../config/encoder-golden-codes.json)
use PyTorch 2.14.1 and Transformers 5.2.0 with the same codec SHA-256
as all three catalog entries. This differs from the reference package's
Transformers 4.57.3. Compare rotation conventions within the fixture.
Across three six-second synthetic signals, changing only the rotation
leaves **80 of 225** first codes and **1,119 of 3,600** total codes
unchanged. For each convention appending 12,000 zeros leaves the original
75 groups identical in all three examples and adds seven groups. Those
extra groups can still affect the conditioning.

The installed [Metal test](../../Packages/VocelloMetal4Core/Tests/VocelloMetal4CoreTests/MimiCodecMetal4Tests.swift)
uses one of those signals without padding. It requires at least 99%
agreement with the corresponding vector for **each** rotary convention,
both in book zero and overall. It also requires the two Metal conventions
to agree on less than 70% overall. This test passed. It proves the switch
is effective. A change would need new prompt identities and fresh tests
on actual cloned speech.

### Decode schedule

[`StreamChunkPolicy.currentShippingDefault`](../../Sources/QwenVoiceCore/RuntimeRefactorContracts.swift)
computes `max(1, Int(effectiveInterval * 12.5))` codec frames for the first chunk. Truncation matters.
[`NativeMemoryPolicyResolver`](../../Sources/QwenVoiceCore/NativeMemoryPolicyResolver.swift)
resolves the interval before the bridge constructs a request. The number of frames in a step changes the
samples, so the Mac keeps the steps of 3.2.1: later chunks are twice as long as the first, except for a
Built-in Voice, where they are equally long. The iPhone doubles them in every mode.

| Request | Interval | First / later frames | Built-in Voice on the Mac |
| --- | ---: | ---: | ---: |
| Mac with more than 10 GB, from the app, `run` or `generate` | 0.32 s (`appStreamingInterval`) | 4 / 8 | 4 / 4 |
| The same Mac, no interval named (only `vocello bench`) | 0.4 s | 5 / 10 | 5 / 5 |
| 8 GB Mac or iPhone | at least 0.6 s | 7 / 14 | 7 / 7 |

[`ExactMimiDecoder.FirstStep`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactMimiDecoder.swift)
lists the first steps that 3.2.1 used, and the exact path refuses any other. The host refuses a request with
`batchTotal`, as 3.2.1 did, so its interval of 0.8 s is never used.

The first streaming chunk is decoded synchronously. Later steps can overlap decoder work
with generation. Drain pending work and flush the final partial chunk in order.
Non-streaming output still uses incremental decoder state in blocks of up to 25 frames. On the Mac
the voice codes and the take then form one list, as in 3.2.1 (`decodeWhole`). State resets between
independent takes and cancellation is checked between blocks.

### Source precision and derived weights

`ExactMimiDecoder` reads the FP32 filters from the mapped model file and keeps no derived weights, except
for 14.6 MB that it rearranges in memory. The rest of this section describes the first Metal 4 decoder, which only the iPhone
app and the package tests use.

[`Metal4MimiDecoder`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDecoder.swift)
defaults to FP32 in isolation. The 4.0 host selects a derived FP16 cache and no decoder
sliding-window override. The cache is self-contained as of format v2. It packs dense
matrices in FP16 and retains auxiliary tensors such as codebooks, biases and norms in FP32.
The derived decoder opens a file descriptor and reads the header, source fingerprint
slices and SnakeBeta arrays. A cache miss also uses a temporary read-only CPU mapping
for conversion. Neither operation creates a Metal buffer for the original file.
An FP32 decoder still owns a full GPU mapping. With derived decoding, the host
opens a separate view from the page containing the first encoder tensor through
the page containing the last. Only transcript-backed extraction and diagnostic
codec replay request that mapping. A cached prompt and speaker-only extraction
skip it. Normal completion releases the encoder after the last submission.
The descriptor stays with the loaded model so a changed source can be rejected.

With the derived weights on Apple10 and newer, the final 96-channel
convolution can stage 32 samples at a time. Six causal frames and seven
weight rows then take the tile to 17,280 bytes of threadgroup memory.
The 64-sample path uses 29,568 bytes and remains the fallback. Both use
the same per-lane channel order and FP32 reduction. Chunk sizes, causal
history and the number of samples handed to playback are unchanged.
In an eight-frame streaming step with the standard derived decoder on
Apple10 or newer, the second upsampler reaches 32 rows. Use the tiled
projection and initial convolution at this width. The first transpose
convolution also uses a 32-row tile when there is no incoming overlap.
With overlap it keeps the 33-phase accelerator route. A 16-frame step
also encounters 32 rows earlier in the decoder and retains its existing
route. The installed test compares the old, compact-only and default
paths with identical codes and checks the following chunk as well.

Single-request linear history starts at 128 or 256 slots for shorter prompts
and references when the initial estimate fits. Larger requests keep the
512-slot default or reserve the next sufficient power of two for known frames.
Streaming reserves seven frames per target token plus 32, with a minimum of
96 and a maximum of 512, capped by the request limit. The decoder counts
the minimum output before EOS as known demand, even if priming alone fills
a bucket. That minimum also respects the request limit. Once codes are known
the decoder uses their exact count plus any priming frames. A miss grows and
copies all live rows. The estimate never sets a generation or context limit.
The parity diagnostic records each allocation and the final used and allocated
rows in `metal4HistoryRows`. Ring windows are unchanged.

The same diagnostic reports scratch sizes with stage names ending in
`Bytes`. The Talker prefill pool starts at 64 rows and grows to fit. Mimi
reserves room for its next incoming histories on the first chunk. Normal
requests reuse the buffers. The host's soft memory trim releases both pools
when idle. An unfinished decoder step or an active history prevents reuse
of its storage by another owner.

[`Metal4MimiDerivedWeightsCache`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDerivedWeightsCache.swift)
writes a unique temporary file and renames it into the backup-excluded `Vocello/DerivedWeights`
cache. It maps the result read-only. Source identity, layout, bounds, metadata and tensor
boundary slices are checked on open. The byte layout must match the one the writer
would produce, including all padding and tensor offsets. The boundary hash cannot
detect every change inside a large tensor. It is distinct from the full model-download
SHA-256 receipts. A stale or invalid cache can be rebuilt locally. Do not edit or replace the
downloaded tokenizer to diagnose a cache miss.

Mimi encoding sizes its two temporary activation buffers independently. The
planner follows the destination after each residual, stride and final projection,
including the edge-padded downsample. The installed-weight encoder test checks
both maxima at every input length from one sample through 60 seconds.

On Apple10 and later, the production encoder splits references longer than
184,320 samples (7.68 seconds) into 92,160-sample blocks with 7,680
real samples of preceding context for the first three strides. At the
200 Hz join, it discards 64 rows of overlap. The fourth stride, final convolution,
transformer and quantizer still see the complete sequence. Shorter inputs
and other architectures keep the whole-reference route. The installed test
compares ten layer outputs on both sides of each join and all 16 final
codes per frame. It repeats without readback barriers, with both SIMD and
accelerated convolution on supported Macs. At one minute, the calculated combined
activation capacity is 60 MiB including the join, versus 527.34 MiB for the
individually sized full buffers. Process footprint must be measured separately.

The speaker encoder can also present the feature, mean and deviation as
one logical input without materializing the repeated statistics. On Apple10
and later, 256 or more mel frames use this view if channels are aligned and
the intermediate state fits. The attention passes reuse two completed buffers
behind dispatch barriers. Smaller windows and other families retain the
original path. Test the embedding bits and the five eliminated allocations
on either side of the routing boundary when changing this implementation.

Clone priming keeps the usual newest-snapshot exception in healthy conditions.
For guarded or critical iPhone requests and the floor Mac class, the single-take
host counts retained voice arrays and embedding prefixes against the decoder
snapshot allowance (48 MiB on iOS, 96 MiB on Mac). It can skip an oversized
copy before reading back the KV rows. The active voice remains valid even if it
uses the allowance by itself. Reuse still requires the original identity checks.
The internal comparison records widths in bytes for unique numeric-array
capacities, excluding object overhead, strings, GPU state and allocator rounding.
In the history notes, `cacheBytes` records voice and prefix bytes, `snapshotBytes`
records the hit count and snapshot bytes, and `prefixHit` records a prefix hit
and the snapshot count. They are estimates of retained arrays only.

Streaming alternates two Metal buffers for causal convolution history.
Each layer reads a fixed offset and the actual number of valid frames.
The decoder retains the previous source across pool growth and replaces
the committed history only after GPU completion and finite PCM. Exporting
a snapshot reads just the valid history. Restoring it requires one upload
before the GPU handoff resumes. A discarded write that wrapped the KV
ring still drops the stream. The installed test compares every history
and PCM sample with the CPU handoff for the same input schedules.

### Checks

```sh
scripts/dev.sh test --metal --only MimiCodecMetal4Tests
scripts/dev.sh test --metal --only Qwen3SynthesizerMetal4Tests
```

The synthetic tests cover chunk scheduling, asynchronous parity, cancellation, EOS, cache
lifecycle, corruption and FP16 kernel references. Keep installed-model, audio and performance
evidence separate. See the [testing runbook](testing-runbook.md#metal-4-package-tests).

### Measured decoder differences on identical inputs

The 72-group mask includes the current position. In stacked layers the
oldest possible input can move back 71 more groups per layer. Eight layers
permit a path across **568 earlier groups** before accounting for the
input convolution or audio upsamplers. This is an upper bound on dependency,
not a measured effective span. Keeping each layer's KV state preserves
intermediate results. Starting over with 25 preceding codes cannot guarantee
that state. The two upstream boundaries are at 5.76 s and 24 s of **decoder
history**, which includes any primed reference.

The implementation already has a ring when the diagnostic sliding window
is enabled. For a fresh 72-group ring the capacity is at least 88 slots
and must also fit `72 + chunk − 1`, bounded by the position limit. At
25 incoming groups the resulting 96 slots cost 6 MiB of KV at FP32.
Larger chunks, priming and a previously grown ring can require more.
The shipping full-history decoder uses linear growth. Reducing it to a
ring by discarding old states changes the attention problem.

On 15 December, `dec15-01` at `f13d06ed` and `dec15-03` at `2e541d6f`
covered the same 27 histories from 18 Japanese recordings and nine Korean
sections. The [installed replay](testing-runbook.md#independent-qwen3-calculation)
reproduced every FP32 control byte across runs. The original delivery
partition and 25-group blocks also matched exactly on each history.
All first 72 groups agreed with the sliding path. The table excludes
that prefix for window tests and the common first 300 groups for restarts.

| FP32 control → variation | Histories | Median RMS of change | Median relative RMS | Median 40 ms spectral change |
| --- | ---: | ---: | ---: | ---: |
| Delivery → 25-group calls | 27 | 0 | 0 | 0 |
| Full → 72 window | 27 | 0.003229 | 9.58% | 6.07% |
| Full → full with restarts | 11 | 0.009321 | 17.41% | 8.83% |
| Window → window with restarts | 11 | 0.004715 | 8.81% | 3.89% |
| Full → window with restarts | 11 | 0.009963 | 19.85% | 10.87% |

There were 24 restart boundaries. Relative RMS divides by the control RMS
on the same samples. For spectral change take the Euclidean norm of the
difference in STFT magnitudes divided by that of the control. Use 24 kHz,
40 ms Hann, 10 ms hop and 1,024 FFT points. Compute each value on that
recording, then take the median. With 20 and 80 ms windows the combined
suffix result was 10.54% and 11.13%. For the two slow Japanese draws the
40 ms result reached 56.20% and 60.02% on the last 2.72 and 4.64 seconds.
These short tails are sensitive to small changes in a few loud frames.

Comparing **entire recordings** instead, median spectral change was 4.21%
for both context changes together and 0.027% for the local FP16 decoder
matrices alone. Median absolute level change was 0.073 and 0.00095 dB
respectively. A sign-inversion control had large waveform error and zero
magnitude error. Both measures carry information. Neither measures
perceived quality.

An independent CPU implementation in PyTorch 2.14.1 evaluated the published
equations and window plus restart schedule using the same installed FP32
weights. It used 269 decoder tensors, leaving the two quantizer input
projections unused. The post-transformer tail used 48-group tiles with
16 left groups, covering the calculated ten-group causal dependency.
Repeat, untiled, alternate tile and future-perturbation controls ran on a
77-group pilot. At matching context settings the worst recording RMS
difference vs Metal was **1.91 × 10⁻⁷** over 27 histories (21,521,280
samples in total). The largest single sample delta was 0.0000347.
After the first restart, the worst suffix RMS difference was 2.18 × 10⁻⁷.
Three long examples also matched closely with each choice enabled
individually and with neither. This is a second implementation of the
equations, not an execution of the packaged Python model.

### Isolate the 40 ms feature

[Qwen issue 386](https://github.com/QwenLM/Qwen3-TTS/issues/386)
suggested a structure at half a codec interval. Test for a peak at 960
samples in the average real cepstrum within a 36–44 ms neighborhood.
Use 8,192-sample Hann windows, hop 1,024 and common active intervals
chosen on limited, unmarked PCM. The local peak was at exactly 960 in
25 of 26 eligible histories at **each** of four stages, starting in raw
FP32, continuing through FP16 matrices, PCM conversion and marking.
One history had no eligible windows. Dividing the 960 value by the
median absolute cepstrum from 15–120 ms gave a median paired change of
−0.011 for FP16 matrices. Marking increased the ratio in 25 of 26 cases,
with a median paired change of +1.827. A separate full-history mask
comparison found the same peak count under the 72-group window. The
measurement detects structure before marking and a later change to its
strength. It cannot establish a perceptible echo, single cause or benefit
from filtering. Preserve audio marking.

### What the context changes did to recognized speech

On the same histories, the private `decoder-context-20261215-223912-38cc`
check covered 67 distinct inputs (42 min 33 s). Both ASR and both phoneme
recognizers returned results for every input. This is a local reproduction
of the published context policy. Use the same codes, FP32 decoder,
unity gain and linear PCM16 before file limiting or marking. There are
27 continuous and 27 windowed outputs. For the 11 that exceeded 300
groups also score the window with restarts. Include restart alone on
the original two Japanese failures. No new sampling or listening.

Moving from continuous to the combined context settings changed normalized
Qwen transcripts in 16 histories and Whisper in nine. At least one changed in
18 of 27. With the window alone the counts were 17, nine and 18. Report
both recognizers and both phoneme tracks separately. The following values
are mean character and phoneme edit rates per recording, in percent, before
and after the combined change. Insertions can push a rate above 100%.

| Development sample | n | Qwen ASR | Whisper | ZIPA | wav2vec |
| --- | ---: | ---: | ---: | ---: | ---: |
| Japanese, original set 40 | 1 | 75.86 → 74.14 | 67.24 → 84.48 | 60.14 → 70.29 | 60.87 → 73.19 |
| Japanese, original set 41 | 1 | 93.10 → 93.10 | 117.24 → 113.79 | 76.81 → 81.88 | 85.51 → 88.41 |
| Japanese, other same-text draws | 8 | 24.14 → 24.78 | 36.85 → 36.85 | 21.38 → 21.74 | 30.89 → 31.52 |
| Japanese, length controls | 4 | 16.23 → 17.11 | 20.61 → 20.61 | 27.38 → 27.19 | 37.05 → 39.24 |
| Japanese, isolated sentences | 4 | 22.48 → 22.48 | 24.10 → 24.10 | 26.92 → 26.92 | 34.90 → 34.58 |
| Korean, sections of delivered projects | 6 | 13.45 → 13.70 | 13.44 → 13.05 | 48.29 → 48.41 | 49.09 → 49.42 |
| Korean, from refused projects | 2 | 4.81 → 5.80 | 3.44 → 3.44 | 44.09 → 45.00 | 46.59 → 47.98 |
| Korean, stopped and reconstructed | 1 | 4.45 → 4.86 | 4.86 → 4.86 | 42.69 → 43.20 | 41.31 → 41.65 |

The two original Japanese draws stayed at or above 50% on both ASRs
under all four settings. Every other history remained below this joint
threshold. The six delivered Korean sections had the same five
[sentence alerts](qc.md#locate-a-missing-sentence) among 56 sentences
in all three settings. Both recognizers left 18, 34 and 16 units unmatched
in Control 5, 20 in Control 2 and 33 in Noise 4 on the flagged sentences
under each policy. No threshold was fitted. The gate returned 4
(`NOT_ASSESSED`). These intermediate results support keeping current
defaults. They leave join, marking, naturalness and voice identity open.

## Historical codec research

<details>
<summary>3.x research and implementation notes · reviewed November 2026</summary>

> **Historical scope.** Throughout this appendix, “current”, “shipping” and all source line
> numbers refer to the 3.x implementation. Read those files at Git tag `v3.2.1`. The measurements
> and diagnostic switches below describe that revision and its predecessors.

**Conventions.** Vocello paths are relative to `Packages/VocelloQwen3Core/Sources/`: `ST` is
`MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSSpeechTokenizer.swift`, `Q` is
`MLXAudioTTS/Models/Qwen3TTS/Qwen3TTS.swift`, `VC` is
`MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSVoiceClonePrompt.swift` and `LD` is
`MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSLoading.swift`. The runtime file was split by concern in
`76fa18e7` (2026-11-11), and the `Q`, `VC` and `LD` line numbers below were read after that split.
Upstream line numbers (`TV2`, `TC2`, `WM`, `HFM`) are
QwenLM/Qwen3-TTS at `022e286b98` and transformers 4.57.3, keyed as in the
[ER-13 research report](../audits/2026-10-17-qwen3-tts-model-research.md). Finding IDs (A-02, G-03…)
are from the [engine audit](../audits/2026-10-16-engine-runtime-audit.md). The measurements and
upstream corrections dated 2026-11-11 are from the
[counter-verification review](../audits/2026-11-11-qwen3-tts-quality-report-review.md).

**What this file owns:** the tokenizer's structure, its Swift implementation, decode and streaming
semantics, the clone-reference encoder, and how they differ from the reference. **Owned elsewhere:**
the model family, the talker and code predictor, generation semantics, the failure catalogue and the
parity ledger in [`qwen3-tts-guide.md`](qwen3-tts-guide.md) (the sourced ledger is
[research §8](../audits/2026-10-17-qwen3-tts-model-research.md#8-parity-ledger)); MLX semantics,
quantization and dependency pins in [`mlx-guide.md`](mlx-guide.md); codec bytes, digests and
artifact history in [`model-delivery.md`](model-delivery.md#artifact-provenance); reference
preparation and transcript rules for clones in the
[prompting guide §2.3](qwen3-tts-prompting-guide.md).

---

## 1. Summary

| Property | Value |
| --- | --- |
| Sample rate | 24 kHz in and out |
| Frame rate | 12.5 Hz: 80 ms, 1,920 samples per frame |
| Codes per frame | 16: one semantic codebook, then 15 acoustic ones |
| Codebook size | 2,048 entries (11 bits) |
| Bitrate | about 2.2 kbps (16 × 11 bits × 12.5 Hz), about 175× below 16-bit 24 kHz PCM |
| Encoder | transformers' `MimiModel` without its decoder (research §3) |
| Decoder | Qwen's own: RVQ decode, causal pre-conv, an 8-layer transformer, two ConvNeXt upsamplers, a SEANet-style decoder with SnakeBeta, and a final `clamp(-1, 1)` (TV2 L824-896) |

The lineage is Kyutai's Mimi, introduced in the Moshi paper (arXiv:2410.00037). Only the encoder is
Mimi's own code; the decoder and its numbers are Qwen's, so canonical Mimi figures do not carry over.

In Vocello the talker and code predictor produce the 16 codes per frame and the decoder turns them
into PCM. The encoder runs only to turn a clone reference into codes for in-context learning (ICL).

**Where Vocello differs from the reference** (statuses in the parity ledger):

| ID | What | Status |
| --- | --- | --- |
| A-02 | The encoder's rotary embedding uses the wrong convention (§2.2) | stays, because 4.0 reproduces 3.2.1; the Swift clone screen was inconclusive with the direction pointing at harm (RF-52) |
| A-03 | The decoder never applies its 72-frame window; its KV cache grows for the whole take (§5) | stays, because 4.0 reproduces 3.2.1; `RF-54` (`decoder-window-72`) was declined on 2026-11-24 (`f070f41a`) |
| D5 / A-04 | Streamed clones decoded from a cold decoder; the reference decodes reference plus generated codes (§5) | matches since 2026-11-12: streamed clones prime with the reference (`clone-decoder-history-primed-confirm`: speaker similarity +0.056, error rate unchanged); since A-26 a streamed take restores the primed state its reference's first streamed take kept |
| — | Encoder attention is full causal, as upstream's is (§2.3) | matches; do not add the 250-frame window |
| — | The codec runs in fp32; Qwen's README setup loads bf16 (§7) | deliberate |

---

## 2. Encoder: clone references

### 2.1 Path

`Qwen3TTSSpeechTokenizerEncoder` (`ST:846-939`):

```text
Audio [B, 1, T] at 24 kHz
    ↓ SeanetEncoder          config ratios [8, 6, 5, 4], applied reversed (strides 4, 5, 6, 8) → 25 Hz
    ↓ ProjectedTransformer   8 layers, hidden 512, RoPE θ 1e4, layer scale 0.01
    ↓ ConvDownsample1d       stride 2 → 12.5 Hz
    ↓ SplitResidualVectorQuantizer   32 configured quantizers
Codes [B, 16, T_frame]       the first 16 are kept (encoder_valid_num_quantizers)
```

The SEANet encoder iterates its ratios reversed (`MLXAudioCodecs/Mimi/Seanet.swift:223`), and the
downsample stride is `25 Hz / 12.5 Hz` (`ST:860-862`). The checkpoint configures 32 quantizers;
Qwen keeps 16 (TV2 L983-984), and Vocello's validation insists on 32 configured and 16 kept
(`Qwen3TTSConfig.swift:496-529`). The first codebook is distilled from WavLM (technical report §2.2,
via research §3).

The encoder loads by default only for Base (clone) checkpoints (`includeEncoder`,
`LD:259`). The speaker encoder (mel → x-vector) is a separate module, `Qwen3TTSSpeakerEncoder`; see
§9.4.

### 2.2 The rotary-embedding bug (A-02)

The checkpoint stores HF-format q/k weights, permuted for transformers' split-half `rotate_half`
(HFM L542-560, L668): the Hugging Face conversion script permutes the rows of the q and k
projections for split-half rotary (verified upstream on 2026-11-11). Vocello's encoder transformer
applies `RoPE(traditional: true)`, the adjacent-pair convention
(`MLXAudioCodecs/Mimi/Transformer.swift:130`), and `sanitize(weights:)` only concatenates the
separate q, k and v projections into one `in_proj` (`ST:1372-1385`, `ST:1503-1507`). mlx-audio's
port uses `rope_traditional=False`. Its commit `6549fc2` added the encoder with that setting from
the start; it did not fix a measured defect, and nothing in it measures the setting's effect
(corrected 2026-11-11: this guide used to call the commit a fix). mlx-audio-swift `main` still has
the adjacent-pair convention, as Vocello does (research §1, finding 4). The PowerBeef02 codec file
is byte-identical to Qwen's (§7), so the weights are in HF layout.

Consequence: every transcript-backed clone encodes reference codes that differ from the official
tokenizer's, and persisted clone artifacts hold those codes. How much this changes output was
research open question 7. It was measured for the first time on 2026-11-11
([review §4.1](../audits/2026-11-11-qwen3-tts-quality-report-review.md#41-the-encoders-rotary-convention-a-02)):

- **The stored codes differ from the reference's.** The fixture voice's stored prompt, made by the
  Swift encoder, matches the reference encoder on 31% of codes. It matches a PyTorch emulation of
  the adjacent-pair rotary on 96.8% of codes, and on 100% of the first codebook.
- **Both code sets decode equally close to the input.** Decoded with the Qwen decoder, the
  reference codes reach a speaker similarity of 0.983 to the input and the adjacent-pair codes
  0.981.
- **Clone output does not change detectably.** A pre-screen in the Python port (English, clean
  references, 96 paired clones) found +0.004 speaker similarity for the reference convention, with
  a 95% interval of -0.003 to +0.011, and an identical word error rate.

A-02 stays open. The pre-screen does not cover other languages, cross-language references, noisy
or phone recordings, targets longer than 10 s or the Swift runtime; nobody listened; and ER-04's
code-parity experiment still has to run in Swift. The fix is for parity with the reference, so
that later comparisons start from the same codes. Expect no audible change from it.

**G-03.** Nothing versions the encoder implementation. The clone identity's speaker-feature version
is `qwen-speaker-mel-v1+icl-ref-edges-trimmed-v4+mlx-swift-0.32.3` (`VC:285-293`): the mel frontend,
the ICL reference preprocessing and the MLX build (F-06, since CONV-21). After a RoPE fix alone, every
saved voice would keep adopting its persisted wrong codes. The fix therefore adds an encoder version
to that identifier, pinned by a golden-codes test, so transcript-backed artifacts rebuild once
(ER-04; [`CLONE_ARTIFACT_FORMAT.md`](../../Packages/VocelloQwen3Core/CLONE_ARTIFACT_FORMAT.md)).

**The golden-codes pin (RF-50, 2026-11-11).** `scripts/encoder_golden_codes.py` holds the Swift
encoder against the reference one on a synthetic fixture (three six-second clips of vowel-like and
consonant-like sound, generated from fixed integers, so no recorded speech is needed).
`config/encoder-golden-codes.json` carries the codes Hugging Face's `MimiModel` produces from those
clips with the tokenizer's weights, under both rotary conventions. On the fixture the two conventions
agree on 31% of codes, so it separates them.

```sh
python3 scripts/encoder_golden_codes.py fixture --out <dir> --golden config/encoder-golden-codes.json
python3 scripts/encoder_golden_codes.py swift --fixture <dir> --out <new dir>   # needs scripts/build.sh cli-optimized
python3 scripts/encoder_golden_codes.py compare --swift <new dir> --expect adjacent
```

- **Measured at `a5bf4add`:** the Swift codes follow the adjacent-pair convention on 98.8% of the
  first codebook and 95.6% of all codes, and the reference convention on 31.9%. Two runs give the
  same codes byte for byte.
- **The rule** (in the golden file): at least 95% of the first codebook and 85% of all codes under
  the expected convention, and at most 70% under the other. Two frameworks split near-ties in the
  fine codebooks differently, so 100% is not the bar.
- **After the A-02 fix** the same command passes with `--expect reference` and fails with
  `--expect adjacent`. `--env NAME=VALUE` passes a diagnostic knob to the encoder's process, so the
  fix can be shown behind its knob before it becomes the default.
- **The fix behind its knob (2026-11-11, CODEC-002).** This describes the engine of 3.x. The exact engine
  refuses the knob. `QWENVOICE_ENCODER_ROTARY=split-half`, in a
  diagnostics build with `QWENVOICE_DEBUG=1`, builds the encoder's transformer with
  `RoPE(traditional: false)` (`TransformerConfig.ropeTraditional`). The host appends
  `+mimi-encoder-rope-split-half` to the clone prompt's speaker-feature version, so a stored prompt
  encoded one way is rebuilt, never adopted, the other way; a resident tokenizer is shared only
  within one convention. The clone screen's rule `encoder-rotary-split-half` was INCONCLUSIVE
  (2026-11-11): with the key, the better ASR family's error rate rose by 0.021 (interval +0.005 to
  +0.041, past its 0.04 margin) and gross failures went from 2 to 5, mostly French takes from
  English references and one 0.32-second take; speaker similarity moved by -0.007. The default
  stays the adjacent-pair convention, against the review's expectation of no change. A-02 stays
  open; a larger screen would be needed to separate this from seed noise.
- **Limits:** the fixture is synthetic, it runs on the Mac with an installed model, and it pins the
  codes, not what a clone sounds like. `reference` (which needs torch and transformers) reruns only
  when the fixture or the tokenizer changes.

### 2.3 Attention window: leave it full causal

The encoder config declares `sliding_window: 250`. Under transformers 4.57.3 that window is honoured
only by FlashAttention-2; eager and sdpa run full causal attention (HFM L1101-1108), and the official
loader has not selected FlashAttention-2 since QwenLM PR #15 (2026-01-24) (research §1, finding 6).
Vocello's one-pass encode trims the cache to empty before each call (`ST:928`), so the transformer's
`context` trim (`Transformer.swift:158-164`) never bites and every position attends causally to the
whole reference. That matches upstream. Adding the 250-frame window, as an earlier PA-16 step
proposed, would move Vocello away from the reference.

### 2.4 Other encoder facts

- **Eager encode (F-07, fixed).** `createVoiceClonePrompt` now evaluates the reference codes inside
  the caller's MLX scope (`Q:1135`), so the lazy encode no longer escapes into `MLX.save` or the
  first take.
- **Memory (A-08 fixed in RF-68; A-28 open).** Since Pack B (`RF-68`, 2026-11-23), the encoder
  allocates a fresh per-encode KV cache so no KV state is retained between clone-reference calls
  (fixing `A-08` / MEM-1). The SEANet encoder still runs on the whole reference (`A-28`): about
  126 MB per activation for a 20 s reference and 740 MB for a 120 s Mac reference.
- **Reference padding and edges.** The reference is encoded with no padding, as upstream does (since
  2026-11-11, A-12; Vocello appended 0.5 s of silence before then). Since 2026-11-12 a
  transcript-backed reference's silent edges are trimmed and it is faded first (G-07), and the
  x-vector reads the same samples; an audio-only reference is taken as given (`VC:35-148`). The input rule and its status belong to the [prompting guide §2.3](qwen3-tts-prompting-guide.md).

---

## 3. Decoder

### 3.1 Path

`Qwen3TTSSpeechTokenizerDecoder` (`ST:942-1114`):

```text
Codes [B, 16, T_frame]
    ↓ SplitResidualVectorQuantizer.decode   codebooks 2,048 × 256, projected to 512 → [B, 512, T]
    ↓ CausalConv1d pre_conv (kernel 3)       → [B, 1024, T]
    ↓ DecoderTransformer (8 layers)          input 1024 → hidden 512 → output 1024
    ↓ UpsampleLayer × 2                      transposed conv ×2 + ConvNeXt, each
    ↓ DecoderInitialConv (kernel 7)          → 1,536 channels
    ↓ DecoderBlock × 4                       rates 8, 5, 4, 3; channels halve each block → 96
    ↓ DecoderOutputSnake + DecoderOutputConv (kernel 7)
    ↓ clip(-1, 1)                            → 24 kHz PCM [B, 1, T × 1920]
```

Total upsampling is 2 × 2 × 8 × 5 × 4 × 3 = 1,920 samples per frame. The output is clipped, not
passed through tanh (`ST:999`, `ST:1082`), as upstream (TV2 L884).

### 3.2 Building blocks

**RVQ decode.** The decoder's own `SplitResidualVectorQuantizer` (`ST:92-120`) splits the 16 codes
into `rvq_first` (1 semantic) and `rvq_rest` (15 acoustic). Each group looks up 256-wide entries
(`codebook_dim / 2`), sums them and projects to 512 through its `output_proj`; the two groups are
then summed. Codebook entries are rebuilt from training statistics:
`embedding = embedding_sum / max(cluster_usage, 1e-5)`
(`EuclideanCodebook`, `MLXAudioCodecs/Mimi/Quantization.swift:7-55`).

**CausalConv1d** (`ST:133-238`). Left padding only. `streamBuffer` keeps the last
`paddingAmount = (kernel − 1) × dilation + 1 − stride` input samples, so `step(_:)` prepends them to
new input and produces the same outputs as one batch call (stride 1). Depthwise convolutions are
built from kernel-size slices (A-29 lists this as a small performance lever).

**SnakeBeta** (`ST:244-261`; the output stage `DecoderOutputSnake`, `ST:730-746`, is the same):

```text
y = x + 1 / (exp(β) + 1e-9) · sin²(exp(α) · x)
```

α and β are per-channel parameters stored in log scale; the zeros they are initialized with are
placeholders the checkpoint overwrites.

**ConvNeXtBlock** (`ST:265-306`). A depthwise causal convolution (kernel 7, `groups = dim`),
LayerNorm (ε 1e-6), a 4× pointwise MLP with GELU, and a learned per-channel scale on the residual.
It follows the transposed convolution in each `UpsampleLayer`.

**DecoderTransformer** (`ST:457-533`). RMSNorm, attention with split-half RoPE
(`decoderRotateHalf`, `ST:355`), layer scale, and a `KVCacheSimple` per layer for incremental decode.
With more than one new frame it builds a full causal mask over `offset + n` positions and keeps the
last `n` rows (`ST:503-510`). The config's 72-frame `sliding_window` is decoded but applied only
behind the diagnostic key (A-03, §5): `slidingWindowMask` (`ST:525`) then lets query `q` see key `k`
when `k <= q` and `k > q - 72`, upstream's rule, at every offset and chunk size.

**DecoderBlock** (`ST:618-690`). SnakeBeta, then `DecoderBlockUpsample` (a transposed conv with
kernel `2 × rate` and stride `rate`, trimmed on the right only), then three residual units at
dilations 1, 3 and 9, each SnakeBeta → causal conv (kernel 7) → SnakeBeta → conv (kernel 1).

**DecoderBlockUpsample** (`ST:541-616`). Vocello's May 2026 patch replaced the output-side
overlap-and-add accumulator with input-side overlap-and-discard (`inputContext`). Output-side
accumulation re-parenthesized floating-point sums at every chunk boundary; with short streaming
chunks that drift amplified through SnakeBeta to more than 1 dB of peak deviation, an audible
boundary artifact (bench-rejected May 2026). Now each `step(_:)` keeps one trailing input sample,
decodes `[inputContext, newInput]` in one call and drops the first `upsampleRate` output samples,
which recompute the previous emission.

**Right-only trimming.** Both transposed convolutions trim `kernel − stride` samples on the right
only: none for the ×2 upsamplers (`CausalTransposeConv1d`, `ST:786-802`), `rate` for the decoder
blocks. That is the convention QwenLM settled on in `5f8581d` (§5.4).

---

## 4. Numeric profile

`Qwen3TTSTokenizerDecoderConfig` defaults (`Qwen3TTSConfig.swift:274-352`); the checkpoint's
`speech_tokenizer/config.json` supplies the values at load.

| Key | Default | Notes |
| --- | --- | --- |
| `latent_dim` | 1,024 | pre-conv output and transformer input/output width |
| `codebook_dim` | 512 | RVQ output width; entries are 256 wide (`codebook_dim / 2`) |
| `codebook_size` | 2,048 | entries per quantizer |
| `decoder_dim` | 1,536 | first SEANet-style block width |
| `hidden_size` | 512 | transformer width |
| `intermediate_size` | 1,024 | transformer MLP |
| `num_hidden_layers` | 8 | |
| `num_attention_heads` / `num_key_value_heads` | 16 / 16 | head dim 64 |
| `num_quantizers` | 16 | validated (`Qwen3TTSConfig.swift:509`) |
| `num_semantic_quantizers` | 1 | |
| `semantic_codebook_size` | 4,096 | a config value only: no official code reads it, the decoder uses `codebook_size` 2,048 (TV2 L834), and the talker's codebook 0 has 2,048 codes. Vocello only checks it (`Qwen3TTSConfig.swift:515`) |
| `sliding_window` | 72 | upstream applies it in every layer; Vocello does not (A-03) |
| `max_position_embeddings` | 8,000 | |
| `upsample_rates` | [8, 5, 4, 3] | `DecoderBlock`s; product 480 |
| `upsampling_ratios` | [2, 2] | `UpsampleLayer`s |
| `layer_scale_initial_scale` | 0.01 | |
| `rms_norm_eps` | 1e-5 | |
| `rope_theta` | 10,000 | |

`Qwen3TTSTokenizerEncoderConfig` defaults (`Qwen3TTSConfig.swift:358-460`):

| Key | Default | Notes |
| --- | --- | --- |
| `frame_rate` | 12.5 | validated |
| `sampling_rate` | 24,000 | |
| `codebook_dim` / `codebook_size` | 256 / 2,048 | |
| `num_quantizers` | 32 | 16 kept (`encoder_valid_num_quantizers`) |
| `hidden_size` | 512 | |
| `num_filters` | 64 | SEANet base filters |
| `num_hidden_layers` | 8 | |
| `num_attention_heads` / `num_key_value_heads` | 8 / 8 | head dim 64 |
| `intermediate_size` | 2,048 | |
| `sliding_window` | 250 | inert, as upstream (§2.3) |
| `upsampling_ratios` | [8, 6, 5, 4] | applied reversed |
| `rope_theta` | 10,000 | |

The wrapper config's `decode_upsample_rate` and `encode_downsample_rate` are both 1,920, and
`qwen3TTS12HzValidationFailure(includeEncoder:)` rejects any other stride, sample rate or quantizer
count (`Qwen3TTSConfig.swift:496-529`).

---

## 5. Decode semantics: the reference and Vocello

### 5.1 The reference

- **Window.** Every one of the 8 decoder layers uses a 72-frame sliding window (TC2 `layer_types`;
  TV2 L419, L535-551).
- **Batch decode** pads with −1 and counts valid length with `> -1`; `chunked_decode` decodes
  300-frame chunks with 25 frames of left context (TV2 L886-897, L1011-1017).
- **ICL output** decodes `ref_code + generated` and drops the reference's share of the samples
  (WM L612-633).
- **Precision.** The codec file is fp32; the README and evaluation load with `dtype=bf16`, which the
  loader also forwards to the tokenizer (research §3, a research reading).

### 5.2 What Vocello runs

Production decodes only through `streamingStep(_:)`, never through the batch call:

| Path | How it decodes | Source |
| --- | --- | --- |
| Streamed takes | `streamingStep` per playback chunk, on the runtime's chunk schedule | `Q:3009-3016`, `Q:3205-3213` |
| Quality-first takes | `streamingDecode` over 25-frame ranges (`qualityFirstDecoderChunkFrames`), then the sample window `[reference, reference + generated) × 1920` | `Q:1848-1901` |
| Codec replay (diagnostics) | `streamingStep` over the recorded ranges | `Q:2040-2082` |

The quality-first window counts frames explicitly; it never infers length from non-zero codes, since
code 0 is a legal codec token (`Q:1850-1867`).

**Clone history (D5, A-04).** Quality-first clones decode the reference codes and the generated codes
together and cut the reference's samples, as upstream does. Streamed clones start from a cold
decoder with no reference history until 2026-11-12. Streamed clones now decode the reference codes
through `streamingStep` in 25-frame pieces before the take and discard their samples, so a streamed
clone hears the history a quality-first one does: the clone screen adopted it on two seed sets
(speaker similarity +0.060 and +0.056, error rate unchanged; RF-52). Priming
decodes the whole reference (about 950 ms median on the M6 for the clone screen's references), so
since A-26 the first streamed take of a reference keeps a compact copy of the primed state
(`Qwen3TTSPrimedDecoderStateCache`: one reference and 48 MiB on the iPhone, four and 96 MiB on the
Mac, cleared with the other runtime caches), and later streamed takes restore it, bit for bit the
state decoding the reference again leaves (`Qwen3QualityFirstDecodeWindowTests`). The clone prewarm
does not prime: a proactive prime stops only when its token is revoked, so priming there could keep
the GPU busy after the app deactivates (BG-01). A quality-first clone still decodes the reference
with its own codes on every take: restoring a primed state there would change the decode partition
unless the reference spans a multiple of 25 frames, which matches only within the partition
tolerance and would need its own screen.

**No window (A-03).** By default the decoder attends causally over the whole take. Its fp32 KV grows
by about 64 KiB per frame: about 48 MiB at 60 s and 128 MiB at the 2,048-frame cap. Since
2026-11-11 `QWENVOICE_DECODER_WINDOW=on` (an internal-diagnostics build with `QWENVOICE_DEBUG=1`)
applies the 72-frame window in every layer of the first Metal 4 path, and the Mac's exact path refuses it;
the cache stays unbounded, and bounding it to the
window is a separate change that keeps the output identical. The window changes only what a frame
past the 72nd hears, so a take shorter than 5.76 s decodes the same either way, and the talker's
codes never change. The pre-registered `clone-long` screen rule `decoder-window-72` (`RF-54`, with
late speaker windows from 6 s as its own guard) was declined on 2026-11-24 (`f070f41a`), retaining
full-causal decode as the 3.2 default. If revisited later, the decoder window must still land before
decoder performance levers (audit ordering traps).

### 5.3 Partition invariance, within tolerance

Within Vocello, decoding the same codes in one call or in any partition gives the same waveform
within floating-point tolerance. `Qwen3DecoderPartitionTests` checks fixed partitions of 1, 2, 3, 4,
12, 25, 100 and 300 frames and 12 random ones against a single 300-frame decode, at a maximum absolute
difference of 1e-5 and an RMS difference of 1e-6, on a small test configuration
(`Packages/VocelloQwen3Core/Tests/Qwen3RuntimeTests/Qwen3DecoderPartitionTests.swift:8-59`).

The windowed decoder keeps the same property (`testTheAttentionWindowKeepsPartitionInvarianceAndActsOnlyPastTheWindow`:
any partition equals a one-shot decode, frames inside the first window equal the unwindowed
transformer's and every later frame differs). Neither makes Vocello equal to the reference:
upstream's 300/25 chunking restarts positions per chunk and gives different audio, and the PA-16
fixture is what will measure the difference.

### 5.4 Upstream fixes and community reports

- **QwenLM `5f8581d`** (right-only transposed-conv trim) and **`6cafe55`** (−1 padding and the
  `> -1` length rule): Vocello matches both (`ST:786-802`; research §6).
- **The official Hugging Face demo Space** bundles pre-February tokenizer code with the old trim
  (555 samples short) and the old `> 0` length rule. Do not use it as a parity reference (research
  §1, finding 10).
- **QwenLM#219** (community, withdrawn): it reported a distorted first token on a non-streamed
  Built-in Voice take. Its author withdrew the cause in the thread: the WAV was clean and the fault
  was an MP3 encoder's delay. It is not evidence of a cold-decoder defect and does not bear on
  Vocello's cold streamed-clone decode (A-04), which has no upstream report of audible harm behind
  it (corrected 2026-11-11).
- **QwenLM#223** (community): `chunked_decode` loses samples between chunks. It belongs in PA-16's
  parity fixture against the official 300/25 decode (research §10).
- **mlx-audio `c4d29e6`** (2026-10-07) added the transposed-conv bias twice at streaming chunk
  boundaries. Vocello is immune: its input-side overlap-and-discard (`ST:541-616`) decodes each
  emission in one call (research §6).

### 5.5 Chunk sizes (A-15, fixed)

A streaming chunk size travels from the contract to the talker loop as seconds
(`frames / 12.5`) and back. `Qwen3StreamChunkSchedule.codecFrames(forStreamingInterval:)` now rounds
(`Q:168-180`, commit `54842e39`, 2026-10-18); the earlier truncation lost a frame for 37 of the
chunk sizes 1–512. The product's own tier mapper still truncates by design
(`StreamChunkPolicy.currentShippingDefault`): 0.6 s is 7 frames there. The generic
`streamingDecode(_:chunkTokens:)` helper defaults to 100 frames, which is 8 s of audio; production
never uses that default.

### 5.6 Dead code (A-22)

`Qwen3TTSSpeechTokenizer.decode(_:)` (`ST:1153-1161`) has no caller. It still counts length with the
old `> 0` rule (`ST:1159`), the DECODE-002 pattern. `chunkedDecode(_:chunkSize:leftContextSize:)`
(`ST:1099-1113`, 300/25) is reachable only from it; it trims `contextSize × 1920` samples from each
chunk, the pattern QwenLM#223 reports. Neither is a memory-bounded production path. ER-12 removes
both.

---

## 6. Streaming invariants

Vocello's output must be glitch-free when codes arrive a few frames at a time.

### 6.1 Causal only

No output sample depends on later input: `CausalConv1d` pads on the left, `DecoderBlockUpsample`
keeps input-side context, the transformer uses a causal mask and its KV cache, and `ConvNeXtBlock`
uses a causal depthwise convolution.

### 6.2 Reset between utterances

`resetStreamingState()` (`ST:1002-1022`) clears the transformer cache, `preConv`'s buffer, both
`UpsampleLayer`s, `DecoderInitialConv`, every `DecoderBlock` and `DecoderOutputConv`. Skipping it
leaks the previous utterance into the next one's opening. `streamingDecode` resets before and after
its loop; codec replay resets on entry and exit.

### 6.3 Overlap-and-discard, never overlap-and-add

Two buffers make partitions agree (§5.3): `CausalConv1d.streamBuffer` and
`DecoderBlockUpsample.inputContext`. **Do not reintroduce output-side accumulation** in either; it
was bench-rejected for float drift on short chunks.

---

## 7. The shipped codec artifact

All three PowerBeef02 hybrid artifacts share `speech_tokenizer/model.safetensors`: fp32, 682,293,092 bytes,
SHA-256 `836b7b357f5ea43e889936a3709af68dfe3751881acefe4ecf0dbd30ba571258`
(receipts live in `Sources/Resources/qwenvoice_ios_model_catalog.json`;
`config/model-artifact-receipts.json` holds Mac-only receipts and is empty since RF-59). It is byte-identical to Qwen's own
`Qwen/Qwen3-TTS-Tokenizer-12Hz` file (research §7, verified against the receipts). The decoder and
encoder weights are not quantized.

**The f16 round trip.** Artifact version 2026.08.01.1 halved the codec to f16. 2026.09.14.1 restored
fp32 because the f16 codec opened streamed clone takes with a burst in their first 50 ms. Byte
counts, digests and the full history are in
[`model-delivery.md`](model-delivery.md#artifact-provenance). Running the codec in fp32 is a
deliberate divergence from the README's bf16 setup; whether Qwen's evaluation ran the codec in bf16
is open (research question 6).

**Clone-artifact identity.** Persisted clone prompts hold encoder output, so anything that changes
the encode must change the speaker-feature version (§2.2): the reference preprocessing
(`icl-ref-edges-trimmed-v4` since 2026-11-12, `VC:59`), the MLX build (`mlx-swift-0.32.3`, `VC:293`), and, once A-02 is
fixed, the encoder itself (G-03). Audio preparation has no version either (G-13), so its fixes never
reach cached references; G-13 lands first in ER-04.

---

## 8. Performance and memory

Measured figures are from the engine audit (iPhone 17 Pro on iOS 27 with Speed 4-bit; Mac M6
16 GB).

- **Share of the loop.** Decode is 15–16% of the iPhone token loop and about 4% on the M6. On the
  iPhone its per-frame cost grows 8–21% over a take (D-10/D-11), which the unbounded KV and mask
  explain in part (A-03, A-27).
- **Mask (A-27, fixed in RF-68).** Historically, each multi-frame chunk built an `(offset + n)²`
  additive mask (16.8 MB at the cap) and kept `n` rows. Since Pack B (`RF-68`, 2026-11-23),
  `Qwen3TTSSpeechTokenizer` constructs the rectangular `[n, offset + n]` causal mask directly
  (bit-identical PCM, cutting transient mask memory on long takes).
- **First take after launch (D-02).** The Custom path never warms the codec decoder on the iPhone
  or the 8 GB Mac, so the iPhone's first take after every launch pays 0.21–0.23 s more. The audit's refuter confirmed Custom and
  refuted Design, whose `warmPreparedInputs` precompiles the decoder. The decoder warm-up shapes
  (1–4 frames) also miss production chunk sizes such as 7 and 14 (A-30).
- **`eval()` placement.** `streamingDecode` evaluates each chunk before returning it (`ST:1176`), and
  the live paths evaluate before readback, so the graph never accumulates across chunks. If you move
  an `eval`, measure wall time and peak footprint together; on iOS a faster graph that raises peak
  memory can trigger Jetsam.
- **Weights.** The codec is fp32 and unquantized across all three shipped `attn` hybrid mode models
  (as it was in both retired 3.0 tiers). Whole-model memory and the device-tier policy are in
  [`mlx-guide.md`](mlx-guide.md).

**MLX notes (CONV-21).** The package pins mlx-swift 0.32.3 since CONV-21. mlx-audio-swift v0.1.5
(`dbe5eaa`) replaced MLX's scalar-gather form, which passes empty index metadata to Metal when API
validation is on, in RVQ decode; Vocello still uses it (`ST:48`). Porting the range slice is ER-08 or
ER-12 work; whether the issue reproduces under 0.32.3 is open (research question 8). The pins and the
upgrade procedure are in [`mlx-guide.md`](mlx-guide.md); the upstream review point is in
[`UPSTREAM.md`](../../Packages/VocelloQwen3Core/UPSTREAM.md).

---

## 9. Troubleshooting

### 9.1 Clicks or wobble at chunk boundaries

1. Output-side overlap-and-add in a transposed conv: `DecoderBlockUpsample` must use `inputContext`.
2. A missing `resetStreamingState()` between utterances.
3. A `CausalConv1d.streamBuffer` that survived a reset.

Check the reset path, then confirm the overlap-and-discard pattern in the diff.

### 9.2 Muffled or telephonic output

Fewer than 16 codebooks reached the decoder: check `encoder_valid_num_quantizers = 16`, the decoder's
`num_quantizers = 16`, and that the code predictor emits all 15 residual codebooks.

### 9.3 Codes and audio disagree in length

Every frame decodes to exactly 1,920 samples. Check `decode_upsample_rate` and
`encode_downsample_rate` with `qwen3TTS12HzValidationFailure(includeEncoder:)`, and that any length
is counted in frames, never by testing codes against 0.

### 9.4 Speaker encoder or tokenizer encoder

A Base checkpoint carries two encoders: the speaker encoder (mel → x-vector,
`Qwen3TTSSpeakerEncoder`) and the speech-tokenizer encoder (audio → codes). `includeEncoder` controls
only the second. Do not mix `encoder_model` keys with speaker-encoder keys in `sanitize(weights:)`.

### 9.5 Missing keys or shape mismatches after a checkpoint change

`Qwen3TTSSpeechTokenizer.sanitize(weights:)` (`ST:1185` onward) strips prefixes, maps PyTorch
convolution layouts to MLX, concatenates the encoder's q/k/v into `in_proj`, rebuilds codebooks from
`cluster_usage` and `embedding_sum`, and maps nested encoder names onto the Swift module tree. Add a
branch there for a new naming convention.

---

## 10. Appendix

### 10.1 Glossary

| Term | Meaning |
| --- | --- |
| RVQ | Residual vector quantization: each codebook quantizes what the previous ones left over; decode sums the entries |
| Split RVQ | One semantic codebook (`rvq_first`) and the acoustic rest (`rvq_rest`), quantized and decoded as two groups |
| SnakeBeta | The learned periodic activation in §3.2 |
| ConvNeXt block | Depthwise causal conv, LayerNorm and a pointwise MLP with a scaled residual |
| ICL | In-context learning: a clone conditioned on the reference's codes and transcript |
| Overlap-and-discard | Streaming by recomputing a little left context and dropping the recomputed head |
| Partition invariance | The same waveform, within tolerance, however the codes are chunked |

### 10.2 Related documents

- [`qwen3-tts-guide.md`](qwen3-tts-guide.md): model family, talker, code predictor, generation
  modes and the parity ledger.
- [`qwen3-tts-prompting-guide.md`](qwen3-tts-prompting-guide.md): wire format, and the clone
  reference and transcript rules.
- [`mlx-guide.md`](mlx-guide.md): MLX runtime, lazy evaluation, quantization, memory and pins.
- [`model-delivery.md`](model-delivery.md): codec bytes, digests and artifact history.
- [`CLONE_ARTIFACT_FORMAT.md`](../../Packages/VocelloQwen3Core/CLONE_ARTIFACT_FORMAT.md): the
  persisted clone-prompt identity.

### 10.3 External references

- Kyutai's Mimi: the Moshi paper, arXiv:2410.00037.
- Qwen3-TTS Technical Report, arXiv:2601.15621.
- QwenLM/Qwen3-TTS, `qwen_tts/core/tokenizer_12hz/`, at `022e286b98`:
  <https://github.com/QwenLM/Qwen3-TTS>.
- mlx-audio-swift: <https://github.com/Blaizzy/mlx-audio-swift>.
- Vocello's sourced research and parity ledger:
  [`2026-10-17-qwen3-tts-model-research.md`](../audits/2026-10-17-qwen3-tts-model-research.md).

</details>
