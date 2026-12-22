---
status: active
owner: backend-and-platform
reviewed: 2026-12-22
summary: Direct comparison of three official BF16 checkpoints with Vocello's hybrids, the reference generation path, published limits and what can explain an accuracy regression.
sourceOfTruth:
  - scripts/qwen3_export.py
  - scripts/qwen3_packing.py
  - scripts/qwen3_reference.py
  - scripts/qwen3_dense.py
  - Sources/Resources/qwenvoice_production_model_catalog.json
  - Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4TalkerEngine.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4MimiDecoder.swift
  - config/roadmap.json
---
# What Qwen3-TTS can explain about the missing speech

**Start with the codes fed back to the Talker.** In the retained Korean failure,
changing the last 15 residual codes changed whether the model stopped. The
weights used to look up those codes survived conversion exactly. Different
choices can still change what the next step hears. Neither the published
benchmarks nor the weight comparison identifies a faulty Metal operation.
Keep the [paired losses against 3.2.1](metal4-mlx-audio-comparison.md)
open. The [roadmap](../ROADMAP.md) owns the decision to resume testing.

## What is actually in the files

On December 21 we verified the SHA-256 of each full model file against
the corresponding official revision, checked the configuration and shared
assets and verified the installed hybrids against the production catalog.
These counts include every stored scalar in the top-level safetensors file.
The separately packaged speech tokenizer is excluded. The marketing name
“1.7B” is a poor memory budget.

| Official file and revision | Vocello use | BF16 tensors | Stored values | File SHA-256 prefix |
| --- | --- | ---: | ---: | --- |
| [CustomVoice 0c0e3051](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/blob/0c0e3051f131929182e2c023b9537f8b1c68adfe/model.safetensors) | Built-in, nine speaker IDs | 404 | 1,916,676,352 | `38b1d5971bdb` |
| [VoiceDesign 5ecdb673](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign/blob/5ecdb67327fd37bb2e042aab12ff7391903235d3/model.safetensors) | Description and target | 404 | 1,916,676,352 | `391e8db219f2` |
| [Base fd4b2543](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base/blob/fd4b254389122332181a7c3db7f27e918eec64e3/model.safetensors) | Clone, with a speaker encoder | 480 | 1,928,677,440 | `38fc7fc51c5e` |

**Same shapes conceal different weights.** Of 404 same-name, same-shape
tensors, Base and CustomVoice shared 17 byte-identical tensors. Each pair
involving VoiceDesign shared two. Every match was a normalization weight.
The 76 additional Base tensors hold 12,001,088 speaker-encoder values.
Keep the three models separate, including their text tables, audio embeddings,
predictors and output heads. A fix trained or validated on one mode has no
automatic claim on the others. Byte differences alone reveal neither the
training recipe nor the size of a perceptual effect.

### What conversion changed

We unpacked **all 251 quantized matrices per model** using their group-of-64
affine scales and biases. The table gives the relative Frobenius error as a
percentage. Within a row, sum squared differences over all elements, divide
by the sum of squared parent values, then take the square root and multiply
by 100. Compute on FP32 expansions with FP64 sums. The EOS row is a subset
of the primary head. It is included to separate stopping from acoustic lookup.

| Weights | Matrices | Format | Built-in | Design | Clone |
| --- | ---: | --- | ---: | ---: | ---: |
| Text embedding | 1 | Q8 | 0.709 | 0.709 | 0.709 |
| Talker attention projections | 112 | Q8 | 0.718 | 0.719 | 0.718 |
| Text projections | 2 | Q4 | 9.832 | 9.830 | 9.833 |
| Talker feed-forward | 84 | Q4 | 9.324 | 9.324 | 9.325 |
| Primary output head | 1 | Q4 | 9.258 | 9.264 | 9.281 |
| ↳ EOS row 2150 | — | Q4 | 10.295 | 10.476 | 10.345 |
| Predictor input projection | 1 | Q4 | 9.241 | 9.245 | 9.245 |
| Predictor attention projections | 20 | Q4 | 9.305 | 9.304 | 9.305 |
| Predictor feed-forward | 15 | Q4 | 9.344 | 9.344 | 9.344 |
| Residual output heads | 15 | Q4 | 8.930 | 8.931 | 8.928 |

These percentages measure **weight reconstruction**. They give no error
rate for speech, no sign for the change in an EOS score and no ranking of
which layer to upgrade. Both engines used the same converted files. A
conversion error could affect both or interact with arithmetic, but cannot
by itself distinguish the two. See the [precision experiments](qwen3-tts-guide.md#how-closely-metal-follows-the-checkpoint)
before considering a larger model.

Every remaining tensor matched its parent after accounting for the Base
convolution axis permutation. In particular, **all 16 audio embedding
tables in each model are BF16**. A predicted ID selects a row from its
own table. These rows are separate from both the quantized output heads
that selected the IDs and the codebooks that decode the waveform.

### How much the residuals contribute

For each saved Built-in Metal group we looked up all 16 rows twice,
once in each file, expanded to FP32 and used the same CPU sum. All 652
sums matched exactly. We also divided the Euclidean norm of the sum of
the 15 residual rows by the norm of the primary row, before adding text.

| Original history, limited to retained groups | Groups | Median ratio | Last retained ratio |
| --- | ---: | ---: | ---: |
| Slow Mandarin opening | 72 | 3.30 | 3.22 |
| Korean passage 4, second seed, stopped early | 322 | 3.75 | 3.43 |
| Korean passage 1, second seed, intact control | 258 | 3.67 | 3.22 |

The residual sum is substantial on the intact control too. A large norm
alone cannot flag an omission. The [controlled substitution](metal4-mlx-audio-comparison.md#korean-final-group-feedback)
is stronger evidence of influence. Identical lookup on fixed IDs leaves
the chosen IDs, intermediate rounding, addition order and subsequent
attention as separate questions. We did not compare two live GPU sums
here. Only the failing row reaches its actual stop in this table.

**Reproducibility.** Private `qwen-weights-dec21-02` at `103fa704`
retains the calculation, log and inventory. Result SHA-256 begins
`0c85aa6a87637a92`. Attempt 01 stopped at host preflight before reading
weights. The successful run used the project host lock,
[parent verification](../../scripts/qwen3_export.py), [catalog checks](../../scripts/qwen3_reference.py),
[packing recipe](../../scripts/qwen3_packing.py) and [CPU expansion](../../scripts/qwen3_dense.py).
For each pair, hash individual tensor payloads after checking name and
shape. Compare unpacked values by matrix family and every uncompressed
tensor exactly. Verify the Metal receipts and bound files for `zhbase`,
`kobase` and `intact` in [prefix-transfer-dec21-01](metal4-mlx-audio-comparison.md#exchanging-earlier-audio-groups)
before reading groups. No inference, audio generation or training was needed.

## Which implementation answers which question

- **What did Qwen specify?** The [official repository at 022e286b](https://github.com/QwenLM/Qwen3-TTS/tree/022e286b98fbec7e1e916cb940cdf532cd9f488e)
  recommends a clean Python 3.12 environment. Its local examples use
  PyTorch on CUDA with BF16 and recommend FlashAttention 2 on compatible
  hardware to lower memory use. The [package metadata](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/pyproject.toml)
  declares `qwen-tts` 0.1.1, Transformers 4.57.3 and Accelerate 1.12.0.
  [PyPI](https://pypi.org/project/qwen-tts/0.1.1/) distributes that version.
  Record the code revision, device, dtype, attention backend and actual
  configuration for any comparison. The version string alone is insufficient.
- **What can a server do?** Qwen links to vLLM-Omni. Its README's
  offline-only description predates the [v0.18.0 online examples](https://github.com/vllm-project/vllm-omni/blob/v0.18.0/examples/online_serving/qwen3_tts/README.md).
  The [current serving API](https://docs.vllm.ai/projects/vllm-omni/en/latest/serving/speech_api/)
  distinguishes text layout from HTTP streaming. A temperature override can
  also affect the predictor. Its optional text lead requires a checkpoint
  trained with that lead. Do not infer such training for these three files.
- **Did Vocello regress?** Compare the released 3.2.1 executable with
  Metal on the same hybrid assets and requests. Use the tagged MLX
  implementation for intermediate states. The official Python code defines
  semantics. Its BF16 parents, kernels and random draws differ from the
  products. It cannot certify their relative quality. We inspected source
  and weights here and did not run the upstream CUDA stack.

### Walk one generation step

1. **Choose the conditioning.** [Qwen's wrapper](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L470-L835)
   defaults to full text for CustomVoice and VoiceDesign and interleaved
   text for Base. [Vocello](qwen3-tts-prompting-guide.md) keeps full text
   for ordinary Built-in and Design, trailing text for their long sections
   and speaker-only Clone, and full in-context learning (ICL) with a
   reference transcript. Explicit language, Auto resolution and the Dylan
   and Eric dialect overrides can change the prompt. Preserve the actual
   resolved IDs. A trailing text marker says that the model received the
   text. It says nothing about how much it spoke.
2. **Choose one primary code.** The [28-layer Talker](qwen3-tts-guide.md#one-frame-from-text-to-audio)
   has 3,072 outputs. [Qwen masks](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L2029-L2066)
   everything above 2,047 except EOS 2150, itself suppressed for two steps.
   With [embedding-only prefill](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/generation/utils.py#L772-L783),
   the generated ID history starts empty. The [1.05 penalty](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/generation/logits_process.py#L365-L406)
   applies once per seen primary ID. Prompt embeddings and residual IDs
   never enter that set.
3. **Complete the group.** [Qwen's predictor](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1276-L1318)
   starts with the previous Talker state and the primary embedding. Its
   five layers generate 15 residual IDs sequentially using distinct heads.
   Its context resets each group. Both stages normally sample at temperature
   0.9, top-k 50 and top-p 1.0. Only the Talker has the repetition penalty.
   Transformers [casts logits to FP32 before processing](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/generation/utils.py#L2796-L2806).
   Earlier rounding still matters. Its [top-k rule](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/generation/logits_process.py#L570-L581)
   keeps cutoff ties, as Metal does. MLX kept exactly 50. This explains a
   possible split on a tied row, but the [Korean replay](metal4-mlx-audio-comparison.md#exchanging-earlier-audio-groups)
   eliminates that rule alone as a fix on the recorded Metal path.
4. **Feed back the whole group.** [Qwen sums the 16 rows and adds text or pad](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/models/modeling_qwen3_tts.py#L1664-L1693).
   The next 80 ms decision depends on that input and the Talker's full
   history. No explicit counter requires all words to be spoken. The
   [published generation file](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/blob/0c0e3051f131929182e2c023b9537f8b1c68adfe/generation_config.json)
   supplies 8,192 new tokens when loaded, ahead of the [wrapper fallback](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/inference/qwen3_tts_model.py#L319-L351)
   of 2,048 and core signature of 4,096. Neither the Vocello limit of
   2,048 nor a larger limit explains a normal EOS at query 322.
5. **Decode the chosen codes.** The [official decoder](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py#L886-L902)
   uses 300-frame chunks and up to 25 preceding frames. Its 72-frame
   attention window is another independent choice. Both Vocello engines
   use continuous decoding. [Decoder context](mimi-codec-guide.md#measured-decoder-differences-on-identical-inputs)
   affects the waveform after code selection. It cannot restore missing
   groups or speed up the Talker's progression through words.

## How much the published results cover

The [technical report](https://arxiv.org/html/2601.15621v1) describes
multilingual pretraining, quality filtering, longer context, preference
optimization, rule-based rewards and speaker adaptation. That explains
why both semantic and acoustic history matter. It supplies no guarantee
of monotonic reading, exact pronunciation or an invariant voice. The
[public tuning recipe](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/finetuning/README.md)
covers single-speaker adaptation from Base. It cannot reproduce the
entire training process across all three checkpoints.

The following are the authors' reported WER values for **12 Hz, 1.7B**
from [Tables 6 and 9](https://arxiv.org/html/2601.15621v1#S4).
The tasks differ. Comparing the columns does not rank the modes.

| Language | Base | CustomVoice, Aiden | Native Built-in option per [Qwen](https://github.com/QwenLM/Qwen3-TTS/blob/022e286b98fbec7e1e916cb940cdf532cd9f488e/README.md#L187-L199) |
| --- | ---: | ---: | --- |
| Chinese | 0.928 | 0.903 | Vivian, Serena, Uncle_Fu, Dylan and Eric, with dialect distinctions |
| English | 0.934 | 0.899 | Ryan, Aiden |
| German | 1.235 | 1.057 | None listed |
| Italian | 0.948 | 1.362 | None listed |
| Portuguese | 1.526 | 2.681 | None listed |
| Spanish | 1.126 | 1.330 | None listed |
| Japanese | 3.823 | 4.924 | Ono_Anna |
| Korean | 1.755 | 1.741 | Sohee |
| French | 2.858 | 3.781 | None listed |
| Russian | 3.212 | 4.734 | None listed |

Keep all ten languages. Six have no listed native preset. Qwen recommends
matching the speaker's native language where possible. Cross-language
support does not promise a native accent. Preserve the requested speaker
when comparing versions. The 3.875 Japanese score in Table 9 belongs to a
different 25 Hz model. The paper's long-text test covers Aiden in Chinese
and English only. Its instruction study covers Chinese and English, and
the cross-language Clone table covers four languages. None establishes
Korean long-form reliability, French Clone identity or ten-language Design
adherence. Never substitute an aggregate WER for local omissions or listening.

### Evidence for weaknesses

| Source and scope | What it suggests | Limit on the inference |
| --- | --- | --- |
| [Independent long-form study, Table 3](https://arxiv.org/html/2609.16989v1) | For 1.7B CustomVoice, mean / worst-of-ten WER rose from 2.6 / 5.0 below 500 words to 29.9 / 47.8 at 1,500 or more. Alignment failures can depend strongly on the draw. | Call-center material, much longer than Vocello sections. The repair rolls back and regenerates. Its Clone experiment used 0.6B. No authorization for automatic replacement. |
| [Independent Base study](https://arxiv.org/html/2610.23678v1) | Correct transcript-backed conditioning helped timbre. Speaker-only conditioning could better match timing. Wrong short transcripts hurt ICL. | Four English domains. Keep reference accuracy, timing and identity separate. No blanket change to Clone. |
| [Qwen issue 55](https://github.com/QwenLM/Qwen3-TTS/issues/55) and [issue 239](https://github.com/QwenLM/Qwen3-TTS/issues/239) | Users report incomplete Japanese or Korean final words and acceleration on long Base clones. | A clipped word and a loss of 60 whole words differ in scale. Acceleration on Clone does not explain slow Built-in speech. |
| [MLX Audio issue 1002](https://github.com/Neywa-Labs/mlx-audio/issues/1002) and [merged fix 1036](https://github.com/Neywa-Labs/mlx-audio/pull/1036) | Another implementation addressed slow Chinese CustomVoice by supplying the full text before the first acoustic frame while continuing to stream audio. | [Vocello's slow Mandarin take](metal4-speech-diagnosis.md#follow-reported-bugs-through-to-their-fixes) already used this layout. The other implementation used different weights and sampling settings. |
| [Qwen issues 68](https://github.com/QwenLM/Qwen3-TTS/issues/68), [328](https://github.com/QwenLM/Qwen3-TTS/issues/328) and [341](https://github.com/QwenLM/Qwen3-TTS/issues/341) | Clone reports include mixed-language digits, misread times and speech carried over from the reference. | Preserve the exact normalized text and reference boundary. Do not generalize to all modes or silently rewrite numbers. |
| [Serving issue 6158](https://github.com/vllm-project/vllm-omni/issues/6158) | The reporter also observed missing EOS in the official CUDA path. | User report about runaway generation. Early EOS, missing EOS and a clipped delivered file require different investigations. |

## What would change the decision

Keep **one** engineering question open. Can a specific implementation
difference change the probability of losing text or slowing down after
the same earlier groups? Require evidence of the affected operation and
a predicted improvement before testing a change. A different token or a
closer matrix alone is insufficient. Use the [three retained cases and stop rules](metal4-mlx-audio-comparison.md#inference-engineering-under-r400-09).

- **Keep** the Korean omissions, Mandarin slowdown and separate waveform
  warning. Preserve the intact control, Japanese outliers, German
  consonants, Clone refusals and identity checks. A shared susceptibility
  can coexist with worse Metal results.
- **Retire** exact same-seed waveform matching across different generators
  as a quality objective. Keep exact checks for unchanged paths, forced
  histories and deterministic controls. Leave the old MLX performance
  comparison in history. A decoder window needs a measured waveform or
  memory problem of its own.
- **Do not repeat** the top-k swap, endpoint forcing, wider token cap,
  blanket full-text Korean switch, precision sweeps or automatic retries.
  The [Korean full-text screen](qwen3-tts-prompting-guide.md) lost
  32–44 seconds of speech on two seed sets. A closer match to a wrapper
  default can make the product worse.
- **Require a new trigger** for any change to weights, tokenizer, context
  or sampler. Pre-register the change and noise floor under RF-57. First
  establish a better free-running reading with intact controls. Only
  then spend time on broader quality, voice and release checks. No new
  QC panel or device run follows from this research.
