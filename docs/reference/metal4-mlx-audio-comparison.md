---
status: active
owner: backend-and-platform
reviewed: 2026-12-18
summary: Where Mac speech diverges between the released MLX engine and the Metal 4 candidate, with controlled replay and the remaining tests for attribution.
sourceOfTruth:
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/GenerationOutputAdapter.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal
  - Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift
  - scripts/qwen3_history.py
  - scripts/qwen3_reading.py
  - scripts/qwen3_dense.py
  - scripts/qc/speech_trace.py
---
# What changed in Mac speech between MLX and Metal 4

**Keep the desktop release on hold.** The strongest candidate-specific
failure is slow reading. A new Mandarin take needed 32.32 seconds for
text the released CLI read in 6.56 seconds. The extra time accumulated
throughout the passage. Two Japanese stress cases show a similar pattern.
The original Mandarin waveform warning has a separate explanation.
An independent CPU decoder reproduced all 127 affected sample positions.

There are three different questions. The released executable establishes
which outcomes got worse on these inputs. Replaying fixed scores shows
how the new engine can pick different codes. Tracing the codes shows
where the extra time or waveform change occurs. **We have yet to isolate
an implementation change that systematically increases the failure rate.**
Changing a random draw can expose a difficult reading in either direction.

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
from its probability interval. The exact native Mandarin logits are
unavailable beyond step zero in this capture. Do not infer a free-running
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
  evidence for identity. Missing late-window pairs leave drift unresolved.
  Preserve [reference trimming, fading and conditioning](qwen3-tts-guide.md#81-the-clone-prompt).
  [Independent Qwen conditioning research](https://arxiv.org/abs/2610.23678)
  supports separating identity, rhythm and transcript accuracy.

## Next discriminating tests

1. **Trace the Mandarin decision at step 11 first.** The native
   fixed-history test currently accepts Japanese and Korean requests
   for Talker replay. Add a bounded Mandarin fixture with verified
   plan, speaker, language, token digest and original PCM. Capture
   native FP16 and FP32 scores for the four histories. Compare support,
   cumulative interval around the draw, observed code and stop
   probability. If the original cannot be reproduced, stop the
   attribution there. If the selected boundary explains it, move to
   independent timing checks. Avoid extrapolating a fixed-prefix
   mismatch into a 32-second outcome.
2. **Separate engine arithmetic from random sampling.** Using the
   same prefill and previous groups, compare a verified historical
   score path and native scores under each sampling policy. Include
   the predictor. Record the first disagreement, probability mass moved
   and all ties. The [existing MLX Audio comparison](qwen3-tts-guide.md#replay-actual-histories-before-changing-precision)
   estimates precision sensitivity. It cannot substitute for a 3.2.1
   Swift trace. Both native cache precisions agreed on all 27 stops.
   [Metal math settings](https://developer.apple.com/documentation/metal/mtlmathmode/fast)
   can affect rounding, but the product shader target specifies safe
   math and disables fast math. No evidence here warrants a global
   precision change.
3. **Test reading progress and consonant quality separately.** Start
   with saved histories and small balanced sets of independent Mandarin
   and Japanese texts, plus Korean endings. Count refusals, total
   duration, distributed quiet time, word alignment and missing final
   speech. For the waveform gate, match the four residual peaks to
   intact consonants of comparable level. Check audibility separately.
   [Long-form attention research](https://arxiv.org/abs/2609.16989)
   motivates observing alignment. Its 0.6B long-prompt results do not
   validate rollback, resampling or clipping for this 1.7B workload.
4. **Protect other modes before any change.** Check the repeated
   German and Italian spans against audio-aligned phones and the
   released controls. Compare the largest Clone loss using both
   speaker verifiers, both references, impostors and paired late
   windows. Include Design delivery controls. Require the registered
   RF-57 screen and self-test noise floor before changing samples.
   Keep the existing warnings, seed policy, marking and release gate.

## Evidence boundaries

Private study IDs are `desktop-ab-dec18-01`, `engine-cause-dec18-02`,
`dec18-zh-slew-01`, `dec18-zh-progress-02`, `dec15-02` and `dec15-04`.
The new native receipt is `mac-core-20261218-202912-xJnqoXgY`. The
first setup and a nested-lock preflight stopped before generation in
their respective lanes. Their logs remain separate. The saved analysis
manifest identifies the scripts, inputs and aggregate outputs. No
alternate seed replaced a failed take. No speech went to a remote
service. No product settings or samples were changed for publication.
