---
status: active
owner: backend-and-platform
reviewed: 2026-12-12
summary: How 4.0 prepares spoken text, delivery instructions, design descriptions and clone references, plus the 3.x prompt research and its provenance.
sourceOfTruth:
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Sources/QwenVoiceCore/Metal4TokenizerSupport.swift
  - Sources/QwenVoiceCore/GenerationSemantics.swift
  - Sources/QwenVoiceCore/EmotionPreset.swift
  - Sources/QwenVoiceCore/UnsafeSpeechGenerationModel.swift
  - config/delivery-instruction-contract.json
  - scripts/bench_delivery_prosody.py
  - docs/audits/2026-10-17-qwen3-tts-model-research.md
  - docs/audits/2026-11-11-qwen3-tts-quality-report-review.md
---
# Qwen3-TTS Prompting Guide

## Prompt path on main

Use the following order to trace what the 4.0 candidate sends to the model. Public 3.2.1
and its research notes use earlier implementation names. Keep scripts, prompts, transcripts,
reference audio and raw diagnostic payloads local.

1. [`GenerationSemantics`](../../Sources/QwenVoiceCore/GenerationSemantics.swift) validates
   language, mode and instruction fields. Built-in Voice and Voice Design refuse prohibited
   imitation requests. The spoken-text planner derives the text to synthesize. Use that same
   text when resolving speech language and assembling the prompt.
2. [`Metal4GenerationBridge.prepareItem`](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift)
   checks the single-take budget, resolves clone conditioning when needed and calls
   `qwen3PromptAssembly`. It records a resolved prompt-assembly digest for Built-in Voice and
   Voice Design. Clone identity follows the reference fingerprint and conditioning inputs.
3. [`Metal4TokenizerLoader`](../../Sources/QwenVoiceCore/Metal4TokenizerSupport.swift) loads
   the local tokenizer. [`Metal4Qwen3PromptAssembler`](../../Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3PromptAssembler.swift)
   builds the text and codec prefix. `Metal4Qwen3ChatTemplateText.preparedForTemplate` applies
   canonical composition and replaces recognized control tokens with spaces before tokenizing.

| Mode | Input and layout |
| --- | --- |
| Built-in Voice | Speaker ID and language, plus delivery instruction when supported. An eligible preset can resolve a language-specific instruction. |
| Voice Design | The voice description and supported delivery style form one instruction. No speaker ID is sent. |
| Transcript-backed clone | ICL combines the reference transcript and reference codes with the target. After leading whitespace is removed, a target whose first letter is Han or kana receives no extra space. Other targets get one leading space. |
| Audio-only clone | A speaker embedding conditions the target with trailing text. The prompt has no delivery instruction or reference transcript. |

For Built-in Voice and Voice Design, production single takes use full text in the prefill.
Long-form segments use trailing text. This choice is independent of whether preview audio
streams to the UI. The assembler uses a user turn for the optional instruction and an
assistant turn for the target. Do not add ChatML wrappers to user-facing input. Keep
interface locale, output language and speaker metadata distinct.

Use `scripts/dev.sh test --metal --only Qwen3SynthesizerMetal4Tests` for the template,
conditioning and decoder fixtures. Check the [delivery contract](../../config/delivery-instruction-contract.json),
[model defaults](qwen3-tts-guide.md#sampling-and-reproducibility) and
[codec reference path](mimi-codec-guide.md#reference-audio) before changing inputs.
A sample-affecting change requires the [RF-57 screen](tooling-and-evidence.md).

## Historical prompt research

<details>
<summary>3.x research and implementation notes · reviewed November 2026</summary>

> **Historical scope.** Throughout this appendix, “current”, “shipping” and all source line
> numbers refer to the 3.x implementation. Read those files at Git tag `v3.2.1`. The measurements
> and diagnostic switches below describe that revision and its predecessors.

A sourced reference for what reaches the model as text: the **wire format** (the ChatML strings and
the prefill layouts), the **script text**, the **delivery instruction**, the **voice description**,
the presets, and the **transcript and reference rules** for clones. It covers what each one does, how
the three generation modes differ, and what upstream specifies versus what this repository invented.

**One owner per fact.** This guide owns the wire format, instructions, presets and the
transcript/ICL input rules. [`qwen3-tts-guide.md`](qwen3-tts-guide.md) owns the model family,
checkpoints, architecture, generation semantics, the failure catalogue and the parity ledger (the
sourced ledger is [research §8](../audits/2026-10-17-qwen3-tts-model-research.md#8-parity-ledger)).
The 12 Hz tokenizer is in [`mimi-codec-guide.md`](mimi-codec-guide.md), MLX semantics in
[`mlx-guide.md`](mlx-guide.md), artifact bytes and digests in [`model-delivery.md`](model-delivery.md).

_First written 2026-08-02 from a primary-source research pass and a code audit; rewritten 2026-10-20
against the [ER-13 model research](../audits/2026-10-17-qwen3-tts-model-research.md) and the
[engine audit](../audits/2026-10-16-engine-runtime-audit.md), after RF-18 and CONV-21 shipped.
Upstream line numbers (`WM`, `MQ`, `RM`) are QwenLM/Qwen3-TTS at `022e286b98`, keyed as in the
research report; finding IDs (A-11, G-01, D6…) are the audit's. On 2026-11-11 several upstream
readings were corrected, and the line references into the runtime were updated for its split into
several files (`76fa18e7`), against the
[counter-verification review](../audits/2026-11-11-qwen3-tts-quality-report-review.md)._

## How to read this document

The project has repeatedly acted on prompt-writing advice whose origin nobody could name, so every
substantive claim below carries a provenance label:

| Label | Means |
| --- | --- |
| `OFFICIAL` | Stated by the Qwen team: repository source, model card, README, technical report, Alibaba Cloud Model Studio docs, or a Qwen maintainer or collaborator answering an issue. |
| `RESEARCH` | Published peer-reviewed or preprint work, including the benchmark Qwen3-TTS is evaluated against. Applies to the model family or to description-conditioned TTS generally, not necessarily to this checkpoint. |
| `MEASURED-HERE` | Established in this repository, either by reading this checkout's code or by a recorded measurement. The measurement and its date are named. |
| `COMMUNITY` | Third-party report — a GitHub issue, a vendor's own docs for a different product, a blog. Quality varies and is called out. |
| `UNVERIFIED` | Plausible, in circulation, and not supported by anything above. Treated as a hypothesis, never as a rule. |

**This is a reference, not canon.** Nothing here is a normative repository rule yet. Rules get
promoted into [`../../Sources/QwenVoiceCore/EmotionPreset.swift`](../../Sources/QwenVoiceCore/EmotionPreset.swift)
or the [native engineering rules](native-engineering.md) only after they are validated
against our own model, because the alternative — shipping unvalidated guidance — is how the current
preset copy came to be.

**Seeds moved.** A seed no longer reproduces a take recorded before the sampling and text-layout
changes listed in [`qwen3-tts-guide.md` §9.5](qwen3-tts-guide.md#95-seeds-and-reproducibility).
The DP measurements below stand as recorded; a rerun is a new measurement, not a reproduction.

---

## 1. The wire format

`OFFICIAL`. The instruction is not a parameter, a tag, or a field. It is a ChatML **user turn**
placed before the speech prompt. Upstream's wrapper
([`qwen3_tts_model.py`](https://github.com/QwenLM/Qwen3-TTS/blob/main/qwen_tts/inference/qwen3_tts_model.py),
WM L269-276) builds three strings:

```text
instruct:   <|im_start|>user\n{instruct}<|im_end|>\n
target:     <|im_start|>assistant\n{text}<|im_end|>\n<|im_start|>assistant\n
reference:  <|im_start|>assistant\n{ref_text}<|im_end|>\n        (ICL clones only)
```

Reference and target are tokenized separately and concatenated, so no separator joins them
(MQ L2178, L2190-2191, L2207).

`MEASURED-HERE`. This checkout builds the same strings
([`Qwen3TTS.swift`](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTS.swift)
L434-438 for the role and instruct turns, L495 and L532 for the target;
[`Qwen3TTSPromptAssembly.swift`](https://github.com/PowerBeef/Vocello/blob/v3.2.1/Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Models/Qwen3TTS/Qwen3TTSPromptAssembly.swift)
L67 and L80 for ICL; the one ICL difference is a leading space, except before Han or kana, §2.3). Before tokenizing, it
replaces ChatML, `<tts_…>` and think/tool control tokens in the script, instruction and transcript
with a space (`Qwen3ChatTemplateText`, `Qwen3TTSPromptAssembly.swift` L488-505), so user text
cannot open a turn. The same step composes the text to NFC (`preparedForTemplate`; **A-18, fixed
2026-11-11, RF-51**): the reference tokenizer installs an NFC normalizer, and Vocello's is built from
`vocab.json` and `merges.txt` without one, so decomposed text (an accent typed as a letter plus a
combining mark, Hangul as jamo) used to reach the model as byte sequences the reference never
produces. Text already in NFC is unchanged, so takes made from it are sample-identical.

The prompt strings are **not** a suspect for delivery problems.

### 1.1 The prefill, position by position

`OFFICIAL` (MQ L2068-2233; [research §3](../audits/2026-10-17-qwen3-tts-model-research.md#3-architecture-as-implemented-upstream-17b-unless-noted)),
`MEASURED-HERE` (`buildConditioningPrefix`, `Qwen3TTS.swift` L382-476). The instruct turn and the
role header are text-only positions. From the codec prefix on, every position is the **sum** of a
text-lane embedding and a codec-lane embedding:

| Segment | Text lane | Codec lane |
| --- | --- | --- |
| 1. Instruct turn (optional; absent without an instruction) | the whole instruct string | none: text-only positions |
| 2. Role header | `<|im_start|>`, `assistant`, `\n` | none: text-only positions |
| 3. Codec prefix | `tts_pad` at each position, except `tts_bos` over `codec_pad` | `think`, `think_bos`, language id, `think_eos` (for Auto: `nothink`, `think_bos`, `think_eos`), then the speaker vector, then `codec_pad` |

`tts_pad` and `tts_bos` belong to the **text** lane; the codec lane carries the think tokens, the
language, the speaker and `codec_pad`. The speaker vector is a CustomVoice speaker row or a Base
x-vector; Voice Design has none. `codec_bos` is held back to open the continuation, which takes one
of three layouts:

- **Streaming** (`non_streaming_mode=False`). The first text token is summed with `codec_bos`; the
  rest of the text, ending in `tts_eos`, trails one token per generated frame, and after it the
  talker sees `tts_pad` (`prepareInputs`, L478-513). The wrapper's docstring says this mode only
  *simulates* streaming text input (WM L513-515).
- **Non-streaming** (`non_streaming_mode=True`). All the text and `tts_eos`, each over `codec_pad`,
  then `tts_pad` summed with `codec_bos`; the talker then sees only `tts_pad`
  (`prepareFullTextNonStreamingInputs`, L515-561).
- **ICL clone.** Reference and target text plus the reference's codec frames (§2.3).

Which layout a take uses:

| Vocello take | Vocello layout | Upstream default |
| --- | --- | --- |
| Streamed Custom and Design single takes (Studio) | non-streaming (D1, adopted 2026-10-20, RF-21) | non-streaming (WM L642, L738, since `0c6a7cb`) |
| Long-form segments, Custom and Design | streaming: the **D1** divergence, kept by RF-18 and re-confirmed by RF-70 Exp 1 REJECT on Korean `hybrid-attn` (§3.1) | non-streaming |
| Quality-first (non-streamed) Custom and Design | non-streaming | non-streaming |
| Clone with a transcript (ICL) | non-streaming ICL | streaming (WM L478): **G-14**, deliberate (§2.3) |
| Clone without a transcript (speaker only) | streaming | streaming |

The clone rows follow `Qwen3TextConditioningMode` (`Qwen3TTSGenerationProfiles.swift` L264-283): a
clone ignores the requested mode. A long-form segment's request turns D1 off
(`GenerationRequest.longFormSegment`, `Qwen3TalkerSamplingOverride.referenceParity`); the internal-diagnostics knob
`QWENVOICE_FULL_TEXT_CONDITIONING` forces either layout for every streamed take
(`Qwen3ReferenceParity.production`, `Packages/VocelloQwen3Core/Sources/MLXAudioTTS/Generation.swift`).

### 1.2 There is no chat template and no system turn

`OFFICIAL`. The checkpoint ships `vocab.json` and `merges.txt` for a `Qwen2Tokenizer`, with no
`tokenizer.json` and no chat template (research §3). There is no Jinja template to retrieve and
`apply_chat_template` is not part of the TTS path; the ChatML strings are hardcoded in Python exactly
as quoted above. Only two roles appear anywhere in the upstream codebase: `user` (the instruction)
and `assistant` (the text). **There is no `<|im_start|>system` in Qwen3-TTS.** Anything placed in a
system turn is off-distribution.

### 1.3 The language prefill selects a "thinking" branch

`OFFICIAL`. The codec prefill takes one of two shapes depending on whether a language is resolved:

```
language is nil  ->  [codec_nothink, codec_think_bos, codec_think_eos]
language is set  ->  [codec_think,   codec_think_bos, language_id, codec_think_eos]
```

`OFFICIAL`, technical report §3.3: *"we introduce a probabilistically activated thinking pattern
during training to improve instruction following, especially for complex descriptions."* The report
credits this mechanism specifically for instruction following, and again for the voice-design
result.

`OFFICIAL`, with a limit: the README says Qwen's evaluation ran Seed-TTS and InstructTTSEval with
language `auto` and set the language explicitly for the other benchmarks (RM L465; research §4).
In the open code, `auto` selects the **nothink** prefill. The technical report does not say that
its instruction-following scores (§4.2) were measured without the thinking pattern; it says only
that a probabilistically activated thinking pattern was used in training (corrected 2026-11-11:
this guide used to state the scores were measured without it). Qwen also advises setting the
language when it is known (RM L50, L167).

`OFFICIAL` and `MEASURED-HERE`, the dialect swap: a dialect speaker (Dylan → Beijing, Eric → Sichuan)
whose language is Chinese or Auto gets its dialect id instead of a language id (MQ L2118-2122);
Vocello does the same (`resolvedLanguageIdentifier`, `Qwen3TTS.swift` L318-329).

`MEASURED-HERE`. This checkout implements both branches faithfully, but **which branch a request
takes depends on language detection**, and the fallbacks differ per mode
([`GenerationSemantics.swift`](../../Sources/QwenVoiceCore/GenerationSemantics.swift),
`qwenLanguageHint`, L864-889). An explicit language other than Auto always wins.

| Mode | Fallback when detection fails | Branch taken |
| --- | --- | --- |
| Custom | `english` | `think` + English id (D6) |
| Design | `auto` | `nothink` |
| Clone | `auto` | `nothink`; the language describes the target text, never the reference |

`MEASURED-HERE`, **D6: Custom never takes the Auto branch** (open, by design; ER-05). Upstream sends
Auto as `nothink` with no language token. When detection fails, Vocello's Custom mode falls back to
English (`customUndetectedLanguage`, L852-862), which takes the `think` branch with the English id
and also brings the English diction sentence of §8.2: any Custom or Design take whose language
resolves to English gets it, and with no delivery instruction that sentence becomes the whole
instruct turn (`englishDictionReinforcedInstruction`, L801-815). A Dylan or Eric take that falls back
this way loses its dialect id. The internal-diagnostics knob `QWENVOICE_CUSTOM_AUTO_LANGUAGE=on`
restores the reference behaviour for A/B work.

`UNVERIFIED`. Whether the `nothink` branch measurably weakens instruction adherence on this
checkpoint is not measured, and upstream publishes no ablation. The README's evaluation setup
implies `nothink` for the instruction scores, but the technical report does not say which branch
they used. It is a cheap A/B (§10.4).

---

## 2. Which checkpoint answers which prompt

This is the most load-bearing section in the document. The three modes are not three settings on
one model. **They are three separately weighted checkpoints with different conditioning
interfaces**, and the differences are not symmetric.

`OFFICIAL`, from the upstream README's support matrix:

| Checkpoint | What conditions the voice | Instruction control |
| --- | --- | --- |
| `Qwen3-TTS-12Hz-1.7B-CustomVoice` | one of 9 speaker embeddings | ✅ |
| `Qwen3-TTS-12Hz-1.7B-VoiceDesign` | the instruction itself | ✅ |
| `Qwen3-TTS-12Hz-1.7B-Base` | reference audio | ❌ |
| `Qwen3-TTS-12Hz-0.6B-CustomVoice` | one of 9 speaker embeddings | ❌ |
| `Qwen3-TTS-12Hz-0.6B-Base` | reference audio | ❌ |

### 2.1 The Base (clone) model ignores instructions, silently

`OFFICIAL`, from a Qwen maintainer on upstream issue #25:

> "Since the control capability of the 12Hz base model is relatively unstable, our base model does
> not currently support instruct. In the future, we will release a 25Hz voice editing model, which
> will support both cloning and instruct."

Upstream's `generate_voice_clone()` has **no `instruct` parameter at all**, and upstream drops the
instruction outright on the 0.6B CustomVoice model (WM L799-800):

```python
if self.model.tts_model_size in "0b6":  # for 0b6 model, instruct is not supported
    instruct = None
```

The Hugging Face card for 0.6B-CustomVoice claims instruction control anyway; the README (RM L78)
and that code contradict it (research §2). There is no 0.6B VoiceDesign checkpoint.

`COMMUNITY`, corroborating from at least five independent reporters across upstream discussions
#218, #231, HF discussions #28 and #38, and mlx-audio #453: passing an instruction to Base does
nothing, without warning or error. One reporter: *"We were very close to fabricating emotion
support but dropped it due to inconsistent and unpredictable outcomes, which worsened voice quality
and often changed the speaker's voice."*

`COMMUNITY`, **and this is a live hazard for any MLX-based product**: the upstream MLX port does
not replicate either guard in its generation path. Its only model-type check lives in
`supports_tts_batch()`, a batching-eligibility predicate, not in `generate()`. An MLX caller that
passes a delivery instruction while running Base will prepend an instruct turn the model was never
trained on — roughly 15 to 40 off-distribution tokens at the very front of the prefix.

`MEASURED-HERE`, **and this checkout is not exposed to it.** Vocello's clone path cannot carry an
instruction, structurally: the clone payload and `GenerationSessionIdentity.clone` have no
`deliveryStyle` (`SemanticTypes.swift` L1483-1486, `GenerationSemantics.swift` L373-392), and the
runtime's `prepareVoiceCloneInputs` takes only text, clone prompt, and language. There is no code path
by which a Vocello clone request reaches the instruct branch. The runtime also keeps the 0.6B guard
(`supportsCustomInstructionControl`, `Qwen3TTS.swift` L287-289), which matches upstream, but it is
defensive only: Vocello ships no 0.6B checkpoint, just the three 1.7B models in
[`qwenvoice_contract.json`](../../Sources/Resources/qwenvoice_contract.json).

### 2.2 Voice Design re-invents the voice on every call

`OFFICIAL`. Voice design gives a new voice on every sample; a Qwen collaborator recommends sampling a
design several times and then cloning the one you want (QwenLM#4), and the README's route to a
reusable designed voice is to design it, then clone it (RM L288-290). Base clones consistently from
reference audio but takes no instruction (§2.1).

The consequence is a genuine architectural fork, and it cannot be avoided by prompt wording:

| Approach | Identity | Per-utterance delivery |
| --- | --- | --- |
| VoiceDesign per utterance | drifts every call | works |
| VoiceDesign once → clone prompt → Base | locked | inert |
| CustomVoice (preset speaker + instruction) | locked | works |

`RESEARCH`. This is why the literature separates the two. PromptTTS++ (arXiv:2309.08140) builds a
*speaker prompt* "designed to be approximately independent of" the style prompt. CapTalk
(arXiv:2604.08363) does it architecturally, with KL regularization that "encourages the shared
stable component to be preserved while attenuating segment-specific affective variation."
ControlSpeech (arXiv:2406.01205) names the residual tension that no architecture removes: achieving
whisper while preserving a specific speaker identity "requires careful balancing since whisper
fundamentally alters acoustic properties." Some delivery instructions will always perturb perceived
identity.

`MEASURED-HERE`. Vocello's Custom mode is the third row — preset speaker plus instruction — so it
gets both. Design mode is the first row and its identity drift per call is expected upstream
behavior, not a defect in our prompt assembly.

### 2.3 Clone input: the transcript and the reference

Base reads two inputs: reference audio and, for in-context learning (ICL), the reference's
transcript. Both are prompts in the sense of this guide, and both can break a take.

**Two clone modes.** `OFFICIAL`. ICL conditions on the reference's codec frames *and* its transcript
(`ref_text`), which it requires (WM L436-438). x-vector-only mode conditions on the speaker vector
alone, ignores any transcript, and is lower quality (RM L243). Qwen advertises a "3-second rapid
clone" (RM L77), and the open code caps neither reference nor text length. The 10–20 s reference
length and 60 s maximum in Alibaba's documentation are for its hosted service, not the open weights
(research §2). `MEASURED-HERE`: a Vocello clone prompt with reference codes and a
non-empty transcript runs ICL; one without a transcript runs speaker-only
(`prepareVoiceCloneInputs`, `Qwen3TTSPromptAssembly.swift` L187-234).

**The ICL layout.** `MEASURED-HERE` (`prepareICLGenerationInputs`,
`Qwen3TTSPromptAssembly.swift` L46-185), in order:

1. the role header (text-only positions);
2. the codec prefix of §1.1, with the reference's x-vector in the speaker slot and the target's
   language id (a clone has no preset speaker, so there is no dialect swap);
3. a text block: the reference transcript, the target text and `tts_eos`, each over `codec_pad`;
4. a codec block: `codec_bos`, then each reference frame (the sum of its 16 codebook embeddings),
   each over `tts_pad`.

After that the talker sees only `tts_pad`. This is upstream's **non-streaming** clone layout.
Upstream's clone default is streaming (`non_streaming_mode=False`, WM L478), which overlays the text
on the reference frames instead (MQ L1977-2019). Vocello always uses the non-streaming layout, an
inheritance from mlx-audio (G-14, deliberate; ER-03 owns any change, by screen). The upstream evidence
favours that choice: a long reference in the streaming layout speeds speech up (QwenLM#239), and
pull request 362 measured +16.7% with a 12.9 s reference streaming against 0.0% non-streaming, and
proposes non-streaming as the clone default. As of 2026-11-11 that pull request is open, from an
outside contributor and unreviewed.

**Transcript rules.**

- **Cover the whole reference.** `COMMUNITY`, reported and not proven: a `ref_text` that covers
  only part of the reference is reported to make ICL loop without EOS (mlx-audio #921). The sample
  is one user, one clip and one text: on official PyTorch, three degenerate takes of three with a
  transcript covering about 6 s of a 10 s clip, and five normal takes of five with the full
  transcript. It is a credible mechanism (corrected 2026-11-11: this guide used to give "3 of 3"
  without the sample). `MEASURED-HERE`, **G-01 (fixed 2026-11-11, RF-51)**: enrollment used to
  accept a partial recognition transcript (for example only the second sentence of a 16 s clip) and
  reach ready with Save enabled. Recognition now compares its first and last word times with the
  clip's audible span (the first to the last 20 ms window within 30 dB of the loudest), within 15%
  of that span, clamped to 1 to 2.5 s. Text that falls short, or that cannot be judged, is shown
  with a warning and does not save or condition a take until the user edits it, reviews it in the
  Studio, or chooses audio only; the CLI refuses it. Interior gaps are not checked, and the measure
  has only been tested on synthetic timings.
- **"Use audio only" drops the transcript.** **G-02 (fixed 2026-11-11, RF-51)**: on a saved voice
  that has a transcript, the option used to condition on the stored one all the same. A Studio
  request now states the draft's intent (`CloneReference.ignoresStoredTranscript`), and the engine
  does not read the stored transcript for it. The CLI's `--voice` and the saved-voice prebuild
  still use the stored transcript.
- **One shape for every transcript.** **G-12 (fixed 2026-11-11, RF-51)**: stored transcripts kept
  their newlines, and the CLI `--voice` path and the prompt prebuild read the `.txt` verbatim, so
  they conditioned on different text than a Studio take from the same voice whenever the stored
  transcript held newlines, tabs or repeated spaces. Every transcript now passes through
  `CloneConditioningMode.conditioningText` (`Sources/QwenVoiceCore/SemanticTypes.swift`): each run
  of whitespace becomes one space and the text is composed to NFC. The Studio's field, a typed
  `--transcript`, a recognized transcript and a stored one give the same prompt and the same prompt
  identity for the same words. A voice whose stored transcript had such whitespace gets its prompt
  rebuilt once.
- **Recognized transcripts carry punctuation.** **G-15 (adopted 2026-11-13, RF-52)**: enrollment
  asks Apple's recognizer for punctuation (`addsPunctuation`), as the target script is punctuated
  text; verification passes stay unpunctuated. The `clone-english` screen's rule
  `transcript-punctuation` (on the `attn` hybrid, 256 takes per arm) found punctuation neutral within
  every margin (similarity −0.003, error rate +0.003). It measured the corpus's punctuation, not the
  recognizer's, and in English only (the other corpora carry none), while the change reaches every
  language, so Chinese and Japanese full-width marks, Spanish ¿¡ and French spacing now reach prompts
  unscreened. Saved voices keep the transcripts they were saved with.
- **The join.** `OFFICIAL`: upstream puts nothing between reference and target text (§1).
  `MEASURED-HERE`, **A-11 (deliberate)**: Vocello prepends one space to a target whose first letter
  is not Han or kana (`Qwen3ICLTargetText.boundaryMarked`). The tokenizer is byte-level BPE without a prefix space, so the
  first target word otherwise glues to the transcript; the space was added after French first words
  were dropped. It also changed the first tokens of CJK targets, so since 2026-11-12 a target whose
  first letter is Han or kana gets none, as upstream's join gives it (the `clone-cjk` screen's rule
  `icl-target-space-unspaced-scripts` adopted it, RF-52); `QWENVOICE_ICL_TARGET_SPACE=every-target`
  (a diagnostics build) restores the space before every target.
- **`language` names the script's language, never the reference's** (`GenerationSemantics.swift`
  L881-887). `COMMUNITY`: QwenLM#80 reports the wrong speaker in about 20% of takes. That figure
  comes from one user in an all-English setup on vLLM-Omni; the cross-language remark in the same
  issue is separate and unquantified (corrected 2026-11-11: this guide used to attach the 20% to
  cross-language references). QwenLM#134 reports that a reference keeps its accent across
  languages; these are user reports without maintainer confirmation. Vocello does not flag
  cross-language references (G-16–G-21).

**Reference audio rules.**

- **The tail can echo.** `COMMUNITY`: QwenLM#341 reports clones whose output begins with the last
  words of the reference transcript, on the official PyTorch code at full precision. Its author
  verified the trim arithmetic and supposed that the model runs past the reference boundary. No
  maintainer answered, and one commenter fixed one voice of six by cutting the reference's last
  phrase. Onset noise and stray syllables are reported too (#119, #200). `MEASURED-HERE`,
  **G-07 (decided 2026-11-12, RF-52)**: Vocello's recorded references can end abruptly, with a hard
  stop at 20.4 s or on Stop. QwenLM#341 never mentions a reference that ends abruptly, so the link
  between abrupt endings and echoes is Vocello's own inference, and it is unmeasured (corrected
  2026-11-11: this guide used to call the hard stop the documented trigger). Since 2026-11-12 a
  transcript-backed reference's silent edges are trimmed (100 ms kept around its sound) and it is
  faded in and out over 10 ms before the x-vector and the codec read it (`icl-ref-edges-trimmed-v4`;
  the clone screen's rule `reference-edges-trimmed` adopted it: no guard harmed, trailing silence
  15 ms shorter); `QWENVOICE_REFERENCE_EDGES=as-given` takes it as given in a diagnostics build.
- **Trailing silence (A-12, decided 2026-11-11, RF-52).** The reference is encoded with no padding,
  as upstream does (`Qwen3TTSReferenceAudio.codecEncodeTrailingSilenceSamples` is 0; version
  `icl-ref-unpadded-v3` then, `icl-ref-edges-trimmed-v4` since G-07), and the x-vector uses the same audio. Vocello used to append 0.5 s of
  silence, its own step; the clone screen's rule `reference-padding-none` adopted none (similarity
  +0.019, trailing silence -22 ms, error rate +0.012 inside its margin, gross failures 2 and 4; not
  worse beyond any margin), and every stored clone artifact rebuilds once. `QWENVOICE_REFERENCE_PADDING=half-second` restores the
  padding in a diagnostics build.
- **Codes and decode.** The reference codes come from an encoder with the wrong rotary convention
  (A-02; the Swift clone screen was inconclusive, so it stays). Streamed clones decode with the
  reference's history since 2026-11-12 (D5/A-04): the clone screen measured speaker similarity
  +0.060 and +0.056 on two seed sets with the error rate unchanged, so a cold decoder had cost
  clones their likeness even though no upstream report showed it (QwenLM#219 was withdrawn by its
  author). Both are in the [12 Hz tokenizer guide](mimi-codec-guide.md).

---

## 3. Script text

The script is not just content. It is the only prosodic-timing control the model exposes.

`OFFICIAL`. Qwen3-TTS does not parse SSML, does not accept pause markers, and does not accept
inline tags. Timing comes from punctuation.

`MEASURED-HERE`, folded in from the retired `docs/qwen_tone.md` (2026-06-11), whose
punctuation mapping is its most durable content:

| Cue | Effect |
| --- | --- |
| Period | Sentence-end pause, the longest within a paragraph |
| Comma, semicolon, colon | Short pause |
| Blank line between paragraphs | Paragraph-level pause |
| Question mark, exclamation mark | Sentence-end pause with matching prosody |

Not reliable pause cues:

- **Ellipsis (`...`)** — read as text, not as a long pause.
- **Hyphens and dashes** — treated as continuation.
- **Repeated commas or extra spaces** — collapsed; they do not lengthen anything.

For a longer beat, end the sentence and start a new one. For a paragraph break, use a blank line.

### 3.1 Long takes drift: the mechanism and the measurements

`COMMUNITY`. Long single generations tend to speed up and compress pauses toward the end. Splitting
into paragraph-sized generations re-asserts the delivery instruction at each boundary and holds
pacing steadier. This is what
[`../../Sources/QwenVoiceCore/LongFormPlanning.swift`](../../Sources/QwenVoiceCore/LongFormPlanning.swift)
already does for long-form projects.

`MEASURED-HERE`, **the mechanism** (engine audit A-01). A streamed take uses the streaming layout of
§1.1: the script enters one text token per codec frame, 12.5 tokens/s against about 4–5 spoken. An
~860-character segment's text is used up after about 16 s, and the talker then sees only `tts_pad`,
its end-of-utterance cue, for the rest. Upstream reports the same drift (QwenLM#239, with PR #362's
measurement in §2.3), and upstream defaults Custom and Design to the full-text layout (§1.1).

`MEASURED-HERE`, **the measurements** (engine audit A2, Mac M6, no listening; the gate was Fast QC):

- **RF-18's screen did not adopt the full-text layout (D1), 2026-10-16.** D1 on failed 3 of 23 long
  segments, D1 off 2 of 27; the pre-registered rule needed at most 1 against at least 3. Every
  failure ran under the Consistent variation. Streamed takes keep the trailing-text layout.
- **D1 was adopted for single takes, 2026-10-20 (RF-21).** RF-20's screen halved gross failures
  (5 against 10 of 251 takes) and recovered a take that had stranded its script; a two-family ASR
  pass over the saved takes halved wrong-content takes (16 against 31 of 248). Long-form segments
  keep the trailing-text layout (qwen3-tts-guide §11.2).
- **RF-70 Exp 1 decisively rejected D1 on Korean long-form `hybrid-attn`, 2026-11-23 (`8f84ac97`).**
  Under pre-registered rule `long-form-korean-d1-attn`, enabling full-text conditioning (`D1`) on
  Korean long-form segments caused 2 of 3 seed sets to spike `+0.152` and `+0.324` in paired ASR
  error rate from 32–44 s of skipped text, confirming that long-form segments stay on the
  trailing-text layout.
- **The follow-up screen, 2026-10-17 to 2026-10-20**, 56 long-form projects per arm. Restoring the
  reference subtalker sampling cut Consistent's failed projects from 9 to 2; lowering the planner's
  segment budget from 300 to 200 made it worse (15); Expressive failed none in any arm. The subtalker
  change and EOS filtering shipped (§7). Consistent's remaining failures are a documented 3.0 known
  limitation; on 2026-11-12 a long-form segment under Consistent began sampling its talker as
  Balanced does, which cut the November screen's refused Consistent projects from 18 to 8 of 32
  (RF-53), and the same day RF-58 retired the variation: every take samples as Expressive.

The planner still fills each segment to about 60 s (C-02); shorter segments need their own screen.
Long-form behaviour is in [`long-form-generation.md`](long-form-generation.md).

### 3.2 Numbers and normalization

`COMMUNITY`. Qwen3-TTS inherits Qwen3's text understanding, so unnormalized text with punctuation
intact is the right input; pre-normalizing numbers and abbreviations into words removes information
the model uses. `UNVERIFIED` as a rule: upstream issues report numbers misread
(#68, #151, #256, #305, #328), and Vocello's planner does not pre-normalize them (research §5).
All five issues were closed by the inactivity bot with no maintainer reply. #256 and #328 are
misreadings, not wrong-language readings; #305 is a single report run on vLLM-Omni; and none
concerns abbreviations (corrected 2026-11-11). Neither side has been measured here.

---

## 4. Delivery instructions

### 4.1 What upstream actually shows

`OFFICIAL`. The instruction examples in upstream's own materials, verbatim:

| Source | Instruction |
| --- | --- |
| README, CustomVoice | `用特别愤怒的语气说` |
| README batch, CustomVoice | `["", "Very happy."]` |
| Model Studio docs | `Say it in a very angry and disappointed tone` |
| Model Studio docs | `Speak slowly and professionally, like giving a formal speech` |
| README, VoiceDesign | `Speak in an incredulous tone, but with a hint of panic beginning to creep into your voice.` |
| README, VoiceDesign | `Male, 17 years old, tenor range, gaining confidence - deeper breath support now, though vowels still tighten when nervous` |
| mlx-audio README | `Very happy and excited.` |

Two things are worth noticing. CustomVoice examples are short — three to nine words — and name the
emotion in plain language, with intensifiers used freely. And the last VoiceDesign example is a
**bare comma-delimited attribute list with no sentence structure at all**, in the official README:
structured attribute lists are in-distribution.

### 4.2 The benchmark says explicit acoustic enumeration wins

`RESEARCH`, and this is the strongest evidence available on instruction *style*. Qwen3-TTS is
evaluated on InstructTTSEval (arXiv:2506.16381), whose three tasks are three granularities of the
same instruction:

- **APS** (Acoustic-Parameter Specification) — explicit instructions covering all twelve features:
  gender, pitch, texture, clarity, fluency, speed, accent, age, volume, emotion, tone, personality.
- **DSD** (Descriptive-Style Directive) — the same content rewritten by an LLM into free-form
  prose, with 20 to 50 percent of the feature mentions randomly dropped.
- **RP** (Role-Play) — a role or scenario only, e.g. *"a nervous interview applicant"*, with no
  vocal traits stated.

`OFFICIAL`, technical report Table 8:

| Model | ZH APS | ZH DSD | ZH RP | EN APS | EN DSD | EN RP |
| --- | --- | --- | --- | --- | --- | --- |
| Qwen3-TTS-12Hz-1.7B-CustomVoice | 83.0 | 77.8 | 61.2 | 77.3 | 77.1 | 63.7 |
| Qwen3-TTS-12Hz-1.7B-VoiceDesign | 85.2 | 81.1 | 65.1 | 82.9 | 82.4 | 68.4 |
| Gemini-flash (upper bound) | 88.2 | 90.9 | 77.3 | 92.3 | 93.8 | 80.1 |
| GPT-4o-mini-tts | 54.9 | 52.3 | 46.0 | 76.4 | 74.3 | 54.8 |

Every model scores **APS > DSD > RP**, and the APS-to-RP gap on our checkpoint is roughly twenty
points. **Explicit acoustic specification is followed measurably better than free prose, and free
prose beats persona or scenario framing by a wide margin.**

This matters because it *supports* the repository's oldest and least-sourced instinct. The claim in
[`qwen3-tts-guide.md`](qwen3-tts-guide.md) §6 that "concrete acoustic wording is followed more
reliably than persona-only wording" turns out to be right, for a reason nobody in this repo had
written down. Section 9 adjudicates the rest of that list, which fares worse.

Note also what the twelve features include that our instructions do not touch: **volume and speed
are first-class APS dimensions**, and so is *tone* as distinct from *emotion*.

### 4.3 Three ceilings worth internalizing

`RESEARCH`. Even the SOTA hosted model tops out near 88 on explicit specification and drops to 77
on role-play. Our checkpoint sits at 77 to 83 on APS. **Partial adherence is the expected regime,
not a defect.** A 2024 survey of controllable speech synthesis (arXiv:2412.06602) says the same of
the CosyVoice lineage that Qwen3-TTS descends from: such systems "often produce speech that
deviates from user intent, requiring multiple synthesis attempts", and "emotion and other vocal
traits are often intertwined and span multiple granularities, making fine-grained control
especially difficult."

`RESEARCH`. MoE-TTS (arXiv:2508.11326) names the second ceiling: description-based TTS degrades on
"novel phrasings, unfamiliar linguistic patterns, or descriptions with acoustic properties not well
represented during training." Training captions were LLM-generated from attribute schemas, so
free-written user prose is out-of-distribution by construction. Rewriting user prose toward the
training distribution is an evidence-backed intervention, not a hack.

`MEASURED-HERE` (DP-10, 2026-08-03; statistics corrected by the 2026-08-04 audit). The third
ceiling is the one that bites hardest, and it is not about adherence at all: **this checkpoint's
text-instruction channel moves essentially one arousal-shaped axis.** Eighteen seeds across the
ten then-shipping presets gave cross-preset separability of UAR 0.311 against a 0.100 chance
floor — a decisively real result (permutation p < 0.001 under a null mirroring the exact shipped
procedure). Scoring only the high-arousal cluster (`happy`, `excited`, `surprised`, `dramatic`)
against each other gave UAR 0.278 against a 0.250 chance floor — **no detectable separability**
(permutation p = 0.28; the originally recorded "1.11x chance" reading over-stated an ordinary
null draw, and at 18 seeds the test cannot exclude real separability below ~1.5x chance).

The important part is what this is *not*. Mean prosodic effect size across all ten presets ran
6.5 to 9.5 and was **uncorrelated with separability**: `fearful` at 0.500 recall passed the
directional delivery gate on only 1 take in 18, while `dramatic` (8.2) and `excited` (8.9)
recorded 0.056 recall — a figure whose exact binomial interval [0.001, 0.27] contains the chance
floor, so "below chance" was never demonstrated. These instructions were not under-driving. Every
preset moved prosody hard, and they all moved it the same way. A previous revision cited "arousal
roughly 91% classifiable from acoustics against roughly 55% for valence" as a published figure;
that pair is untraceable to any source and is retracted. The real literature puts prosody-only
valence at roughly a third of arousal's recoverability (adjusted R^2 0.17 vs 0.58, Sauter 2010;
CCC .248 vs .658 for lexically blind models, Wagner 2023) — a bottleneck, not a wall — and human
listeners decode eight emotions at 72% from prosody alone on a fixed neutral sentence (RAVDESS).

`MEASURED-HERE` (DP-18, 2026-08-04, pre-registered confirmatory; roadmap gate is the authority).
The exploratory DP-10 result replicated on entirely fresh seeds in a two-arm sweep: 8-way
separability UAR **0.477** (4-bit, 16 seeds) and **0.375** (8-bit, 18 seeds) against a 0.125
computed floor, permutation p = 0.001 in each arm at 1000 iterations, per-cell claims under
BH-FDR. The valence ceiling was upgraded from hypothesis to result: the pre-registered
**happy-vs-angry 2-way probe sits at chance in both arms** (UAR 0.531 / 0.583 vs a 0.5 floor,
p = 0.43 / 0.24), and `happy` fails FDR in both arms with `angry` as its top confusion each
time. The 8-bit Quality arm separates no better than 4-bit, retiring quantization as a
suspected adherence bottleneck. Measurement protocol and instruction provenance:
[`telemetry-and-benchmarking.md` §4.6](telemetry-and-benchmarking.md#46-delivery--prosody-cells).

Consequence for prompt-writing: **wording cannot buy a distinction this instruction channel does
not carry.** DP-3 (long versus short form), DP-4 (prosodic null), DP-5 (merge form), and DP-6 all
varied instruction text and none moved this. `excited` was folded into `happy` and `dramatic`
dropped on 2026-08-03 — sustained as a product decision (a control whose output cannot be
distinguished from its neighbour is not a control), with the statistical justification corrected
by the audit and then confirmed by DP-18. What a *listener* reliably identifies is narrower
still: the DP-12 blind session (146 trials) heard only `neutral`, `calm`, `whisper`, and `sad`
above chance — exactly the shipped `EmotionPreset.distinctDeliveryIDs` set — while `angry` and
`fearful` are acoustically separable (both clear FDR in both DP-18 arms) yet were never named
correctly by ear (`angry` 0/11; `fearful` heard as sad). Acoustic separability is not listener
recognizability; the UI's distinct-versus-directional-hint split follows the listener. The corrected
record and follow-up programme are in the August 2026 delivery-control audit, now in git history.

`MEASURED-HERE`, **DP-26, 2026-08-22 — a comprehensive rewrite is not a general cure.** A
same-seed 9-speaker × 8-preset × 5-seed screen retained the shipped baseline's acoustic adherence
at 182/360 while held-speaker UAR fell from 0.342 to 0.306. The candidate reduced false hard audio
rejections, which led to a separate Fast-QC correction, but it did not qualify as better delivery
copy. This result makes speaker, script semantics, language, seed, and the independently sampled
talker/subtalker settings first-class experimental factors rather than noise to hide behind one
aggregate score.

### 4.4 Instruction language: separate inputs, unresolved comparative quality

`OFFICIAL`, **hosted-service scope**. Alibaba documents English/Chinese instructions for its
Instruct-Flash services and English/Chinese descriptions for hosted voice design. That is not an
exclusive instruction-language rule for Vocello's open local models. Their inspected wrappers
and our MLX path accept instructions separately from the spoken-language hint, without an
instruction-language equality check or translation.

`RESEARCH`, **interpretation corrected 2026-09-21**. Table 8 compares English and Chinese
InstructTTSEval datasets, not translated instructions on the same script. Its differing scores
cannot identify the effect of instruction language. Neither those results nor the published
training description establish that French instructions cannot work, that matching the script
is best, or that Chinese instructions improve French output.

`UNVERIFIED`. Comparative EN/FR/ZH adherence with the speech held constant remains unqualified.
Keep canonical English as the operational baseline, preserve freeform text, and do not expand
translation/routing based on cross-dataset scores. The
dated 2026-09-21 instruction-language research (archived in git history) contains the
primary sources, French recommendations, mode distinctions and proposed controlled experiment.

`MEASURED-HERE`, **maintainer-directed routing checkpoint, 2026-08-26.** Vocello now uses the
versioned Mandarin instruction only for canonical `angry.normal` when CustomVoice has both a
speaker whose native language is `Chinese` in `qwenvoice_contract.json` and resolved Chinese
output. A Chinese-native speaker producing English and a non-Chinese-native speaker producing
Chinese both retain canonical English. Custom instructions and legacy raw strings are never
localized. Before the copy became the default, a debug-only arm completed 36/36 serial Speed
takes across four fixed seeds, five Chinese-native speakers, two English controls, and both
fallback directions with exact instruction-language/digest receipts and no hard generation or
audio-QC failure. That screen establishes routing and generation safety only; it is not evidence
that listeners perceive better anger, and DP-31/DP-32 (superseded by QC-07 on 2026-10-01) never measured it.

### 4.5 What does not work

`COMMUNITY`, well-evidenced. Upstream issue #248 systematically tested twelve instructions with
audio attached and found emotion and style instructions (happy, sad, embarrassed, news broadcast,
angry, disgusted, fearful, surprised, whispering) **do** take effect, while **dialect** instructions
(Sichuan, Shanghai, Cantonese) are ignored — output stays Mandarin. The reporter's own conclusion:
*"the current instruction tuning focuses on prosody and emotion, not dialect switching."* This is
also the best public evidence that emotion instructions genuinely work on CustomVoice.

`COMMUNITY`. Accent requests are unreliable in general, and **accent is conspicuously absent from
Alibaba's own voice-design dimension table**. Reports describe English output reverting to standard
American or carrying a Chinese accent. Cloning from accented reference audio is the documented
workaround.

`COMMUNITY`. Duration control ("finish within five seconds") has no effect, which is consistent
with there being no duration conditioning anywhere in the architecture.

`COMMUNITY`, **and actively wrong**: several SEO sites present `[sad]`, `[whispers]`, `[gasp]`,
`[laughing]` as "Qwen3 TTS emotion tags." These belong to the DashScope-hosted
`qwen-audio-3.0-tts-*` family, a different product with an inline-tag interface. Alibaba's own docs
draw the line explicitly. Feeding `[angry]` to Qwen3-TTS synthesizes the literal characters. A
feature request to add inline tags (upstream discussion #238, 13 upvotes as of 2026-10-16) has no
maintainer reply.

`OFFICIAL`. CosyVoice conventions do not carry over either. CosyVoice prepends a description
followed by `<|endofprompt|>` and accepts inline `[laughter]` / `<strong>` markers. `<|endofprompt|>`
appears nowhere in the Qwen3-TTS codebase or tokenizer special tokens; Qwen3-TTS replaced that
convention with the ChatML user turn. Any CosyVoice-derived prompt engineering is wrong here.

---

## 5. Voice design descriptions

### 5.1 Qwen's own dimension table

`OFFICIAL`, from the Model Studio Voice Design documentation:

| Dimension | Documented example terms |
| --- | --- |
| Gender | male, female, neutral |
| Age | child (5–12), teenager (13–18), young adult (19–35), middle-aged (36–55), senior (55+) |
| Pitch | high, medium, low, slightly high, slightly low |
| Speed | fast, medium, slow, slightly fast, slightly slow |
| Emotion | cheerful, calm, gentle, serious, lively, composed, soothing |
| Characteristics | resonant, crisp, husky, mellow, sweet, deep, powerful |
| Use case | news broadcast, advertising, audiobook, animation character, voice assistant, documentary narration |

Absent from that table and unreliable in practice: **accent, breathiness, roughness/rasp, recording
quality, reverb**. "Gentle rasp" maps onto "husky" at best.

`OFFICIAL`, Alibaba's five principles, verbatim: *"(1) Be specific, not vague (2) Be
multi-dimensional, not one-dimensional (3) Be objective, not subjective (4) Be original, not
imitative (5) Be concise, not redundant."*

### 5.2 The in-distribution shape

`OFFICIAL`. The eight examples shipped in the Qwen3-TTS Voice Design demo space are the closest
thing to canonical prompts that exists:

> A clear and natural female voice, moderate speed, stable tone, suitable for news broadcasting or
> daily conversation.

> Standard pronunciation with a dramatic, sobbing quality. The voice is slightly raspy and tense,
> conveying deep sorrow and desperate pleading.

> A calm and confident tone. The speed is steady, with very clear articulation. The voice should
> feel firm and certain, with a slight downward inflection at the end.

> A bright, high-pitched young girl's voice. Lively and animated tone that engages the listener,
> with a loud and clear volume reflecting an active personality.

The demo's own UI names five slots: **persona (gender, age) · pace · timbre · emotion · scenario**.
And note the recurring closing clause across nearly every official Qwen example — *"suited for
&lt;use case&gt;"*. That is a training-distribution signature, cheap to append.

### 5.3 The controlled vocabulary from the literature

`RESEARCH`. Parler-TTS's Data-Speech pipeline publishes the only complete public ladder, and it is
directly reusable as a snapping target for user prose:

| Axis | Rungs |
| --- | --- |
| Speaking rate | very slowly · slowly · slightly slowly · moderate speed · slightly fast · fast · very fast |
| Expressivity | very monotone · monotone · slightly expressive and animated · expressive and animated · very expressive and animated |
| Pitch | very low-pitch · low-pitch · slightly low-pitch · moderate pitch · slightly high-pitch · high-pitch · very high-pitch |
| Recording clarity | very noisy · noisy · slightly noisy · balanced in clarity · slightly clean · clean · very clean |
| Proximity | very distant-sounding · distant-sounding · slightly distant-sounding · slightly close-sounding · very close-sounding |

Every rung is built as `very X / X / slightly X / neutral`. Note the ladder contains **no age, no
timbre, no emotion axis** — Parler controls gender, pitch, rate, expressivity, noise, reverb, and
accent only. LibriTTS-P (arXiv:2406.07969) adds the useful distinction between *perception words*
(observable: gender, voice strength) and *impression words* (subjective: "cool", "cute"), with the
same three-level intensity modifier on each.

### 5.4 Vendor guidance worth borrowing

`OFFICIAL` (Inworld, for a different product, but the most prescriptive ordering published
anywhere):

> Distinctive Qualities → Gender → Language/Accent → Age → Tone → Delivery Style → Pacing →
> Additional Qualities → Audio Quality

with three rules that transfer well: use age *ranges* ("mid-20s to early 30s") rather than
"young"/"old"; put texture words ("raspy", "breathy") in the **middle**, softened ("slight",
"subtle", "natural"), so they are not exaggerated; and **close with a recording-quality anchor**
("Perfect broadcast quality audio."), which Inworld calls "especially valuable when describing
textural qualities potentially mistaken for degradation."

`MEASURED-HERE`, **DP-5, 2026-08-03 — the quality anchor was tested on this model and it hurt.**
Appending "Perfect broadcast quality audio." to the Design instruction cost 11 surviving features
against the shipped form (35 against 46) over 8 paired seeds, the worst of three arms. It is sound
advice for the vendor who published it and it does not transfer here. **Do not adopt it**, and treat
the rest of this borrowed guidance as untested rather than recommended — the age-range and
softened-texture rules above have not been measured either.

The underlying claim it was meant to address — that a rasp descriptor with no anchor reads as
recording degradation — remains plausible and unmeasured on this model.

`OFFICIAL` (ElevenLabs): avoid audio-FX terms — "reverb", "echo", "phone", "tape" — they degrade
output. Do not misuse "accent" to mean intonation or emphasis. "Foreign" and "exotic" produce
inconsistent results.

`COMMUNITY`, the conflict rule everyone states and nobody quantifies: contradictory descriptors
("high-pitched deep bass", "fast-paced" with "slow, deliberate") make the model favour one
arbitrarily. VoiceSculptor's pre-submission checklist is worth porting into brief validation: under
the character limit, at least three distinct dimensions, no subjective evaluations ("great",
"favorite"), no celebrity references, no repetitive phrasing, clear usage context, concrete
perceptible language.

`MEASURED-HERE`. Vocello already enforces the celebrity-imitation rule at the contract level
(`validateQwenPromptContract` in `GenerationSemantics.swift` rejects voice-imitation instructions in
both Custom and Design).

---

## 6. Mode interaction

### 6.1 One field carries both

`OFFICIAL`. `generate_voice_design(text, instruct, language)` has exactly **one** conditioning
string. There is no separate voice-identity slot and delivery slot. A product with two fields must
merge them, and **upstream gives no guidance on how.**

`MEASURED-HERE`. Vocello merges them with a labeled template
(`designInstruction` in `GenerationSemantics.swift`):

```swift
return "Voice character: \(description). Delivery: \(emotion)."
```

`MEASURED-HERE`, **DP-5, 2026-08-03 — tested against two alternatives; the repo invention won.**
The labeling has no upstream provenance and upstream's examples are unlabeled attribute lists, so
this was a real open question. Three arms, identical seeds and cells, 8 paired seeds:

| arm | features surviving | cross-preset error | mean recall |
| --- | --- | --- | --- |
| `Voice character: X. Delivery: Y.` (shipped) | **46** | **66.2%** | **0.338** |
| plain concatenation `X. Y.` | 41 | 68.8% | 0.312 |
| plain plus a closing quality anchor | 35 | 68.8% | 0.312 |

**Kept, with the strength of the evidence stated plainly.** The shipped form leads on all three
metrics, but 46 against 41 is a 12% edge — far weaker than DP-3's 57 against 33 — and per cell the
picture is incoherent: `dramatic.strong` gives 7/0/0 favouring labeled while `sad.strong` gives
0/6/5 favouring the others. At 8 seeds that is a small mean difference with loud noise around it.
Treat labeled-over-plain as **directional, not settled**.

The firmer result is the third arm: the borrowed quality anchor is the worst of the three (§5.4).

Design mode is also structurally noisier than Custom, because the one field carries voice identity
*and* delivery, so changing the delivery changes who is speaking. Two things argue the signal
survived that anyway: the ordering is consistent across three independent metrics, and all three
arms show similar cross-preset error, which is what drift affecting every arm equally looks like.
Note also that `plain` and `anchored` are identical to three decimals on both separability metrics,
so those numbers are coarser than they appear — the feature counts carry more information.

`RESEARCH`, the counter-position, stated for honesty: VoxInstruct (arXiv:2408.15676) argues the
opposite, that forcing a content/description split "restricts the ability to control speech at a
fine-grained level", and deliberately unifies them. Since Qwen3-TTS has literally one field,
VoxInstruct's stance is the one our architecture is forced into regardless.

### 6.2 Pace belongs in exactly one place

`OFFICIAL` (Hume, the one major vendor shipping the same two-field design): *"use the `speed`
parameter rather than embedding pace instructions in the description."* Generalized: a
characterological pace belongs to identity, a per-utterance pace belongs to delivery, and it should
never appear in both. Duplication across the two halves of a merged string is a self-conflict of
exactly the kind §5.4 warns about.

`MEASURED-HERE`. Vocello's Design mode can produce exactly this collision today: a brief that says
"deliberate pacing" merged with a Calm preset that says "smooth unhurried pacing" ships both.

### 6.3 Neutral is a real absence

`MEASURED-HERE`. Vocello treats Neutral as "no meaningful instruction" only for typed synonyms —
empty, `neutral`, `normal tone`, `neutral tone` (`isNeutralDeliveryInstruction`). The shipped
Neutral **preset** is not empty; it sends a 140-character instruction asking for an even, level,
slightly monotone read. That was deliberate: an uninstructed request left cross-seed delivery
unconstrained. It does mean "Neutral" is an instructed delivery, not the absence of one, and any
experiment using Neutral as a control must account for that. Even a typed neutral synonym is not an
empty prompt for English output: the instruct turn then carries the diction sentence alone (§8.2).

---

## 7. Sampling and decode budget

`OFFICIAL`, from the checkpoint's `generation_config.json`:

```json
{ "do_sample": true, "repetition_penalty": 1.05,
  "temperature": 0.9, "top_p": 1.0, "top_k": 50,
  "subtalker_dosample": true, "subtalker_temperature": 0.9,
  "subtalker_top_p": 1.0, "subtalker_top_k": 50,
  "max_new_tokens": 8192 }
```

`OFFICIAL`. The published InstructTTSEval scores in §4.2 were produced at exactly these defaults,
with `max_new_tokens=2048`, bf16 and language `auto` (RM L465). In the open code `auto` selects the
`nothink` prefill; the technical report does not say which branch its scores used (§1.3). That
is the strongest available statement about sampling: these settings are what the reported
instruction-following numbers were measured at.

`MEASURED-HERE`. The talker values ship as Vocello's defaults:
[`qwenvoice_contract.json`](../../Sources/Resources/qwenvoice_contract.json) records temperature 0.9,
top-p 1.0, top-k 50, repetition penalty 1.05 and the 2,048-token app cap, and
`Qwen3GenerationConfiguration` carries them in code. The subtalker's values are not in the contract;
they come from code. Every take samples with those values in both stages
(`Qwen3TalkerSamplingOverride.samplingConfiguration`, `UnsafeSpeechGenerationModel.swift` L101-146):
the talker at 0.9 / top-p 1.0 and the subtalker (code predictor) at 0.9 / top-k 50 / top-p 1.0.

Until 2026-11-12 a take **variation** could lower the talker (Balanced 0.8 / 0.95, Consistent
0.7 / 0.9, and before RF-18 on 2026-10-20 the subtalker with it; restoring the reference subtalker cut
Consistent's failed long-form projects from 9 to 2 of 56, §3.1). RF-58 retired both lower settings,
which refused far more long-form projects than Expressive. The runtime keeps the subtalker as its own
sampling stage (`Qwen3RequestSamplingPolicy.subtalker`); only internal-diagnostics knobs change
either stage now.

`MEASURED-HERE`. Two more sampling facts that change audio, both reference parity. The talker's EOS
goes through top-k and top-p like any other token (D2, adopted 2026-10-20; mlx-audio removed the same
re-insertion in MA#882), and logits are cast to float32 before sampling (D3, 2026-10-13)
(`Qwen3ReferenceParity.production`, `Generation.swift` L46-50). The repetition penalty applies to the
talker's codebook 0 only, as upstream. The full generation semantics are in
[`qwen3-tts-guide.md`](qwen3-tts-guide.md).

`MEASURED-HERE`. The decode budget is a **fixed constant**
(`Qwen3GenerationConfiguration.officialQualityDefault.maxNewTokens`, 2048, the evaluation's cap;
the checkpoint's own default is 8192), not derived from text length. A slow or heavy delivery
therefore cannot clip against a text-proportional budget — a failure mode reported against other MLX
TTS ports. A take that reaches the cap before EOS ends as `.maxTokens`, a terminal failure, not a
success (`GenerationOutputAdapter.swift` L133-143).

`OFFICIAL`, negative findings, stated plainly: there is **no classifier-free guidance, no guidance
scale, and no instruction-weighting parameter** in Qwen3-TTS. And **no upstream source anywhere
links instruction-following quality to sampling settings.** Any claim that lowering temperature
improves instruction adherence here is `UNVERIFIED`.

`OFFICIAL` and `UNVERIFIED`. Qwen trained and evaluated in bf16, recommends fp32 where bf16 is
unavailable, and never evaluated a quantized checkpoint. A collaborator says the code predictor is
"extremely sensitive to precision" (QwenLM#43); the context is half-precision assertion failures on
CUDA, not a quality comparison of quantized weights (corrected 2026-11-11). Vocello ships the
`attn` hybrid quantization (RF-55/RF-59: 4-bit group 64 base with 8-bit `text_embedding` and 8-bit
talker `self_attn` projections), which keeps every code-predictor projection and head at 4 bits
(research §1, finding 8, and research §7). No upstream evaluation of instruction adherence under
quantization exists. Instruction following is generally the first capability to degrade under
quantization, so this is a real open question (§10.7) rather than a settled one.

`MEASURED-HERE`, a pre-screen of 2026-11-11 on clone fidelity, not on instruction adherence
([review §4.2](../audits/2026-11-11-qwen3-tts-quality-report-review.md#42-4-bit-against-8-bit) and
[§4.3](../audits/2026-11-11-qwen3-tts-quality-report-review.md#43-where-the-loss-sits-mixed-precision)).
The 8-bit Base model's clones match the reference speaker better than the 4-bit model's by 0.025
in ReDimNet2+ similarity (95% interval +0.016 to +0.034, 48 pairs). An 8-bit code predictor under
the 4-bit talker gives +0.010 (+0.002 to +0.019) for 56 MB (189.0 MB to 245.1 MB), and the 8-bit
talker alone gives +0.007 for 712 MB. Speed was not measured; the runs used the Python port, in
English, and nobody listened. The local model files confirm 51 quantized code-predictor modules in
the shipped `attn` hybrid (and in both retired 3.0 tiers).

---

## 8. What Vocello sends today

`MEASURED-HERE`, from a code audit of this checkout on 2026-08-02, updated against the code on
2026-10-20.

### 8.1 The audit

| Property | State |
| --- | --- |
| ChatML instruct turn | matches upstream byte for byte (§1) |
| System turn | none (correct) |
| Control tokens in user text | replaced with a space before tokenizing (§1) |
| Clone receives an instruction | **no** — structurally impossible, no `deliveryStyle` on the clone payload or identity |
| 0.6B instruction guard | present and matches upstream; defensive, since no 0.6B checkpoint ships |
| Text layout of streamed Custom and Design takes | full text for single takes (D1, RF-21); streaming trailing text for long-form segments (RF-18, re-confirmed by RF-70 Exp 1 REJECT on Korean `hybrid-attn`; §1.1, §3.1) |
| ICL layout | upstream's non-streaming clone layout, plus one leading space on a target whose first letter is not Han or kana (G-14, A-11; §2.3) |
| Subtalker sampler | its own stage, at upstream's 0.9 / 50 / 1.0 for every variation since 2026-10-20 |
| EOS | filtered like any token since 2026-10-20 (D2) |
| Decode budget | fixed constant, not text-derived |
| Sampling defaults | every take matches the checkpoint (the take variation is retired, RF-58) |
| `think`/`nothink` branch | implemented; Design and Clone fall back to `nothink`, Custom to English (D6) |
| Design merge template | `Voice character: … Delivery: …`, a repo invention |
| English diction sentence | appended conditionally — see below |
| Instruction receipt (updated 2026-08-26) | every instructed take records the final model-facing instruction digest, instruction language, and optional canonical delivery-cell identity; the delivery bench verifies them fail closed ([`telemetry-and-benchmarking.md` §4.6](telemetry-and-benchmarking.md#46-delivery--prosody-cells)) |

The prompt strings, the system turn, the clone instruction path and the decode budget are not
suspects when delivery sounds off. Vocello's input still differs from the reference in the streamed
long-form text layout, the ICL join and edge trim/fade (A-12 removed the earlier 0.5 s ICL padding;
G-07 trims silent edges and fades over 10 ms), the Custom fallback (D6) and the diction sentence;
the parity ledger tracks each.

### 8.2 The one defect the audit found

`MEASURED-HERE`. Every Custom or Design instruction for English output is a candidate for an
appended boilerplate sentence, 75 characters plus its separating space
(`GenerationSemantics.englishDictionReinforcement`, L507-508):

> `Native English pronunciation with clear English diction and natural stress.`

An English take with no instruction at all gets this sentence as its whole instruct turn (§1.3), so
"uninstructed" English Custom takes are not uninstructed on the wire.

The append is skipped when the base instruction already contains any of eight diction tokens
(`clear`, `clearly`, `diction`, `articulation`, `pronunciation`, `clarity`, `intelligible`,
`understandable`) — a reasonable rule, added to stop the model receiving redundant clarity
instructions that crowd out the emotion signal.

But which presets tripped that rule was incidental to their wording, and — on the then-shipping
ten-preset × two-tier roster (the roster was cut to 8 on 2026-08-03 and the user-facing intensity
control retired 2026-08-02; see §4.3) — **three presets tripped
it on one intensity tier and not the other**:

| Preset | `normal` | `strong` | Boilerplate delta |
| --- | --- | --- | --- |
| happy | suppressed (142 chars) | appended (270 chars) | **+76 on strong only** |
| surprised | suppressed (169 chars) | appended (239 chars) | **+76 on strong only** |
| dramatic *(retired 2026-08-03)* | suppressed (173 chars) | appended (260 chars) | **+76 on strong only** |
| sad | suppressed | suppressed | none |
| the other six | appended | appended | none |

For happy, surprised, and dramatic, the `strong` tier differed from `normal` not only by its
emotional wording but by an extra sentence about English diction that has nothing to do with
intensity. **The intensity-tier measurement recorded in
[`EmotionPreset.swift`](../../Sources/QwenVoiceCore/EmotionPreset.swift) — that `strong` moves cells
sideways rather than further apart — was run across a matrix in which three of ten presets had a
confounded tier comparison.** That does not overturn the finding, and it does not explain the six
unaffected presets, but it does mean the finding is weaker than it reads.

**Fixed 2026-08-02, without touching preset copy.** The append now resolves preset-wide: if any
tier of a preset asks for clarity, the whole preset suppresses it, so the two tiers can never differ
by boilerplate alone. [`check_delivery_instructions.py`](../../scripts/check_delivery_instructions.py), a step of
`./scripts/check_project_inputs.sh`, fails the contract gate (locally in `scripts/dev.sh check`, on push in CI)
if that resolution is removed.

`MEASURED-HERE`, **DP-4, 2026-08-02 — prosodic null. The sentence stays.**

Only six of the then-shipping ten presets received the append at all — `neutral`, `angry`,
`fearful`, `excited` (folded into `happy` when the roster was cut on 2026-08-03), `calm`,
`whisper`. The other four already contained a diction token and suppressed it, which gave the
experiment a built-in control: 8 cells that must be byte-identical across arms and 12 that must
differ. Over 13 paired seeds that held exactly — **104/104 identical, 0/156 identical** — so the
null below is a real null and not a harness that failed to vary anything.

| | features surviving | mean recall | cross-preset error |
| --- | --- | --- | --- |
| append on | 28 | 0.20 | 70.9% |
| append off | 25 | 0.22 | 72.1% |

Differences that small, pointing in opposite directions on the two metrics, are noise at this seed
count. Per cell it is incoherent rather than mixed: `calm` and `fearful` look better with it,
`neutral` and `whisper.strong` disagree with themselves between metrics. The one consistent signal
is that **`angry` is worse with it** on both metrics — `angry.strong` falls from 0.31 recall to
0.00 — which is worth remembering if angry copy is ever revised.

**Intelligibility was tested too, and the test has no power here.** The sentence asks for diction,
not prosody, so a prosodic null proves little on its own. Transcribing bench audio with
`whisper-small` gave **28 of 29 cells at exactly 0.000 WER** (mean 0.0057). Clean 24 kHz synthesis
of an 18-word sentence saturates ASR, so a WER A/B would compare 0.00 against 0.00. A future
attempt needs a harder condition — longer text with proper nouns and numbers, or a deliberately
weaker ASR — before it can discriminate. Do not read the saturated result as "the append does
nothing"; it means this instrument cannot see whether it does.

Kept on that basis: no measured prosodic effect, no usable intelligibility evidence either way, and
removal would be an unmeasured change to six presets. The knob stays registered and inert so the
question can be reopened when there is an instrument that can answer it.

### 8.3 What now gates the instruction copy

Delivery quality needs audio, models, and seeds, so it can never be an ordinary CI gate — but the
text-level ways the copy can be wrong are deterministic, and
[`check_delivery_instructions.py`](../../scripts/check_delivery_instructions.py) runs inside
`./scripts/check_project_inputs.sh` — locally through `scripts/dev.sh check` (advisory; only the commit
lint blocks a commit) and on every push to `main` and every pull request in the Linux CI `contracts`
job (`check_project_inputs.sh --python none`). It fails outright on **append parity** across a
preset's tiers and on **repeated intensifiers**, both indefensible whatever the right copy turns out
to be. It reports **tier direction inversions** and **copy-versus-expectation conflicts** against
[`delivery-instruction-contract.json`](../../config/delivery-instruction-contract.json): a listed
finding is known-open and passes, a new one fails, and a listed finding that no longer occurs also
fails so the list cannot rot.

It deliberately does **not** assert that the copy must conform to a delivery expectation. Those
expectations were seeded before the project had any voice-quality measurement, so a conformance
gate would fit copy to an unvalidated target — the failure mode this whole document exists to stop.
It reports that the two disagree and that one of them is wrong, without presuming which. The two
historical `angry` findings were removed with the maintainer-directed 2026-08-24 copy remediation;
the acknowledged-finding list is now empty and will fail closed if either conflict returns.

`MEASURED-HERE`, source-level application on 2026-08-25, with one maintainer-directed checkpoint
on 2026-08-26. The remediation uses plain-language,
multidimensional prose rather than tags: Happy separates sustained positive warmth from surprise;
Angry emphasizes hostile resentment rather than generic high energy; Fearful combines danger,
slipping control, unstable pitch, and hesitant starts; Surprised asks for one onset/peak followed by
a fast settle. Happy and Surprised still suppress the redundant English-diction append through the
existing `clear` token, while Angry and Fearful still receive it. `angry.normal` now uses the exact
`angry-bilingual-v3` English copy and the dual-match Mandarin routing described in §4.4; its Strong
tier and every other preset remain unchanged. This records the applied pattern, a 36/36 hard-safety
screen, and deterministic wiring only—not a measured acoustic or perceptual improvement.

`MEASURED-HERE`, autonomous acoustic screen on 2026-08-25. Six separately pre-registered shorter
or more explicit alternatives for Happy, Angry, Fearful, and Surprised all stopped at the first
speaker-diverse multilingual stage. Some improved a mean acoustic score, but their paired intervals
touched/crossed zero, a competing-preset distance regressed, or a hard/missing row forced
abstention. The onset-specific Surprised arm remained generation-clean but reduced both adherence
and separation from Happy. The conflict-reduced Fearful arm removed one target-preset hard failure
and shortened the worst target output, but the Fearful/Sad screen remained incomplete and less
separable. The more descriptive Fearful arm was worse. This is direct evidence against assuming
that shorter, more explicit, or more acoustically detailed wording is universally better. The
current checkpoint copy remains in production without a semantic-improvement claim.

### 8.4 The controlled experiment layer

`MEASURED-HERE`, 2026-08-22. Experiments were compiled from a versioned contract rather than by
editing shipped copy. Six isolated arms progressed from current copy through an official-minimal
emotion phrase, acoustic attributes, emotion plus attributes, one compatible scene, and one
anti-exaggeration constraint. No tags, SSML, prompt weights, negative-prompt channel, system turn,
or classifier-free-guidance syntax was invented. A versioned corpus separated calibration,
development and untouched confirmation text, varied neutral, congruent and conflicting semantics at
three lengths, covered the nine speakers natively and added fixed cross-language sentinels. A
serial, resumable runner bound each plan to exact production instructions, binary digest, sampling
parameters, seeds, script identities, instruction receipts and output hashes.

That experiment layer was retired with the v1 audio QC stack on 2026-10-01; the findings recorded
here stand. New delivery comparisons run as multi-seed `vocello bench --delivery` sweeps
([`telemetry-and-benchmarking.md` §4.6](telemetry-and-benchmarking.md#46-delivery--prosody-cells)), and the delivery bench keeps its own analyzers (QC-07 declined 2026-10-02). The
maintainer-directed 2026-08-24 production-copy checkpoint was not selected from those arms and makes
no measured improvement claim. Concise and multidimensional prompts remain separate candidates
because official examples support both and this repository has not shown either to dominate across
speakers and scripts.

---

## 9. Adjudicating the claims already in this repository

The preset copy was written against five rules stated as canon in
[`EmotionPreset.swift`](../../Sources/QwenVoiceCore/EmotionPreset.swift) and four "prompt-writing
lessons" in [`qwen3-tts-guide.md`](qwen3-tts-guide.md) §6. Neither list cites anything. Here is what
each is actually worth.

| Claim | Verdict |
| --- | --- |
| Concrete acoustic wording beats persona-only wording | **`RESEARCH`, supported.** InstructTTSEval APS 77–83 versus RP 61–64 on our checkpoint. The strongest-supported item on either list. |
| Combine emotion + pace + pitch + timbre | **`OFFICIAL`, supported.** Alibaba's "be multi-dimensional, not one-dimensional". The twelve APS features go further: volume, speed, and tone-distinct-from-emotion are also first-class and our copy is thin on them. |
| Imperative verbs (Speak / Whisper / Narrate) are followed more reliably | **`UNVERIFIED`.** Upstream examples use both imperative (`Speak slowly and professionally`) and descriptive (`Male, 17 years old, tenor range…`) forms with no stated preference. Plausible, unsourced. |
| Negative constraints work (`no laughing`, `never shout`) | **`OFFICIAL` suggestion, unmeasured, and the one nearby datapoint is negative.** A Qwen collaborator recommends "very happy but without laughing" (QwenLM#16); no ablation measures it. OV-InstructTTS (arXiv:2601.01459) Table 3 found bare paralinguistic tags *reduced* adherence by 0.72 while reasoning-mediated attributes raised it by 2.08. Eight of the ten then-shipped presets spent characters on negation clauses that no measurement supports (roster cut to 8 on 2026-08-03; the surviving copy still carries them). |
| Intelligibility clauses help bound extreme emotions | **`UNVERIFIED` as written, with a documented cousin.** The vendor-supported version is a *recording-quality anchor* at the end ("Perfect broadcast quality audio."), which addresses texture-mistaken-for-degradation. Ours is a *command to the speaker* ("stay fully audible") in the middle. Different mechanism, and ours is what trips the §8.2 boilerplate rule. |
| Avoid stacked intensifiers; `very very very happy` adds no value | **Partly contradicted.** Upstream's own examples are `Very happy.` and `Say it in a very angry and disappointed tone`. The defensible claim is that *repetition* adds nothing; our copy over-generalized it into avoiding intensifiers, and further into avoiding naming the emotion plainly at all — while emotion is an explicit APS feature. |
| High-arousal instructions trigger literal laughter or breath sounds | **`OFFICIAL` acknowledgement.** Qwen confirms emotive instructs can add laughter (QwenLM#16) and that non-verbal sounds come out only implicitly (QwenLM#9). The `no laughing` remedy is Qwen's suggestion, still unmeasured. |

`MEASURED-HERE`. Two further corrections, both **applied 2026-08-02**:
[`qwen3-tts-guide.md`](qwen3-tts-guide.md) and the retired `docs/qwen_tone.md` each stated the
preset grid with the wrong intensity-tier count, contradicting the guide's own §6 table and the
then-shipped code. The correct figure at the time was **10 presets × 2 intensity tiers**; the
roster has since been cut to 8 presets (2026-08-03) and the user-facing intensity control retired
(2026-08-02), each surviving preset shipping one tier chosen by `EmotionPreset.shippedIntensity` (`normal` for
`happy` and `angry`, `strong` for the rest) — see §4.3. The current counts come from
[`EmotionPreset.swift`](../../Sources/QwenVoiceCore/EmotionPreset.swift).

`MEASURED-HERE`. The retired `docs/qwen_tone.md` additionally attributed "negative constraints
work and are officially endorsed" and "the official instruction-writing principle" to upstream
without a link. The first overstates the source: Qwen suggests one negative form (QwenLM#16), but
nothing measures it (table above). The second is real — it is Alibaba's
"be multi-dimensional" — but the attribution was never traceable. Its prescription that "1–3 dense
sentences is the sweet spot" is reasonable for *voice descriptions* (two independent community
guides converge on it) and unsupported for *delivery instructions*, where the official examples are
three to nine words.

### 9.1 The instruction-length question, stated honestly

Our angry `strong` instruction is 141 characters. Upstream's is `Say it in a very angry and
disappointed tone` — 45. Ours enumerates timbre, attack, pitch, and volume; upstream's names the
emotion twice with an intensifier.

It is tempting to read that contrast as the root cause. It is weaker evidence than it looks:
examples are illustrations, not prescriptions, and the benchmark evidence in §4.2 says explicit
enumeration is the *strongest* regime, not the weakest.

`MEASURED-HERE`, **2026-08-02 — settled, and the contrast is not the cause.** DP-3 ran both forms
over 12 paired seeds × 20 cells, identical seeds and cells, one variable: an official-style short
form (`Very happy.`, `Say it in a very angry tone`) against the shipped long form. Features
surviving Benjamini-Hochberg correction:

| | features surviving | cells won |
| --- | --- | --- |
| shipped long form | **57** | 9 |
| official-style short form | 33 | 2 |

The shipped copy is **better**, not worse, and by a wide margin. Effect sizes move the same way —
`whisper.normal` `cpp_delta_db` is d=−3.50 shipped against d=−1.16 short.

This confirms §4.2 and retires the contrast above as a hypothesis. Our copy is APS-shaped;
`Very happy.` is a bare emotion label, which InstructTTSEval scores in the weakest regime. Upstream's
short examples are illustrations of the *interface*, not a recommended register — reading them as
style guidance was the error, and the benchmark said so before the measurement did.

**What the same run showed instead**, and it matters more: five of the then-shipping presets moved
nothing that survives correction under *either* form — `happy`, `excited`, `neutral`,
`dramatic.normal`, `surprised.normal` (`excited` and `dramatic` have since been retired,
2026-08-03). Cross-preset separability failed in both arms (67.5% error shipped, 77.6%
short), with `happy.normal` at 0.00 recall against a 5% chance floor. Instruction register is not
the lever for those presets; nothing about the wording made them separable.

`MEASURED-HERE`. Four different length limits exist in this checkout, and they measure different
things rather than disagreeing: `VoiceDesignBriefCatalog.descriptionLimit` in
[`VoiceDesignBriefCatalog.swift`](../../Sources/SharedSupport/Services/VoiceDesignBriefCatalog.swift)
caps the UI voice-description brief at 500 characters (a comment there records the 2,048-character
Model Studio `voice_prompt` ceiling it sits under), 1,600 tokens is the hosted instruction ceiling,
and the 240-character check in
[`IOSDeviceDiagnosticsRunner.swift`](../../Sources/iOS/IOSDeviceDiagnosticsRunner.swift) (compiled
out of shipping iOS builds behind `QVOICE_DEVICE_DIAGNOSTICS` since `RF-73`, `4703237c`) is a
diagnostics-harness guard on one environment override, not a product limit. The "500-character cap"
the `EmotionPreset` canon cites for *delivery instructions* matches none of these and has no
traceable origin.

---

## 10. Open questions, and how to settle them

Ordered by expected value. **None of these is a recommendation to change preset copy.** Acting on
unvalidated prompt guidance is the failure mode this document exists to stop; each item below is a
measurement first.

Measure with the delivery bench: [`scripts/bench_delivery_prosody.py`](../../scripts/bench_delivery_prosody.py)
turns a `bench --delivery` run into a receipt-verified paired sidecar ([`telemetry-and-benchmarking.md` §4.6](telemetry-and-benchmarking.md#46-delivery--prosody-cells)). Each experiment
below is a multi-seed sweep plus a paired comparison. Register its hypotheses, seeds, cells, arms
and decision rule in the owning roadmap item's gate text before any generation (the commit
timestamp is the registration proof), and append the results, coverage gaps included, to the same
gate.

1. ~~**Short versus long instruction.**~~ **SETTLED 2026-08-02 — the shipped long form wins,
   57 surviving features against 33 over 12 paired seeds.** The benchmark's prediction held and the
   official-examples reading was wrong; see §9.1. Reproduce with
   `QWENVOICE_DEBUG=1 QWENVOICE_DELIVERY_INSTRUCTION_SET=short`, registered in
   [`runtime-debug-knobs.json`](../../config/runtime-debug-knobs.json) and available only in an
   internal diagnostics build with the master gate. **Do not retry this as a way to fix delivery**:
   the same run showed `happy`, `excited`,
   `neutral`, `dramatic.normal` and `surprised.normal` moved nothing under *either* form
   (`excited` and `dramatic` have since been retired, 2026-08-03), so the register is not the
   lever for the presets that failed.
2. ~~**The Design merge template.**~~ **SETTLED 2026-08-03 — shipped form kept, quality anchor
   rejected.** 46 / 41 / 35 surviving features across labeled / plain / anchored over 8 paired
   seeds; see §6.1 for the numbers and §5.4 for the anchor. Reproduce with
   `QWENVOICE_DESIGN_MERGE_FORM=plain|anchored`. The labeled-over-plain margin is directional
   rather than settled — worth revisiting at higher seed count if Design work resumes.
3. ~~**The English diction sentence.**~~ **SETTLED 2026-08-02 — prosodic null; kept.** See DP-4 in
   §8.2, which also records the tier-parity half of this item: a bug, fixed separately.
4. **`language="english"` versus `auto`** on Design, and on Custom through the D6 knob
   (`QWENVOICE_CUSTOM_AUTO_LANGUAGE`). A different `think`/`nothink` prefill branch (§1.3): the
   technical report credits the thinking pattern, used in training, for instruction following, and
   does not say which branch its instruction scores used; the README's language `auto` implies
   `nothink` (corrected 2026-11-11). D6 is ER-05's to decide by screen.
5. **A Chinese instruction against the English one** on CustomVoice, output text held constant.
   This requires a controlled comparison; Table 8's separate language datasets do not predict
   the result (§4.4). The dated research also proposes French-output comparisons.
6. **Negative constraints and intensifiers**, individually. Eight of the then-shipping ten presets
   carried a negation clause, and most of the surviving eight-preset roster's copy still does. Qwen
   suggests one negative form (QwenLM#16), nothing measures it, and OV-InstructTTS's ablation points
   the other way.
7. **8-bit versus bf16 instruction adherence.** Partially answered by DP-18 (2026-08-04): the
   4-bit and 8-bit quantizations were measured head-to-head on fresh seeds and the 8-bit arm
   separates no *better* (UAR 0.375 vs 0.477, overlapping per-cell intervals) — quantization is
   not the adherence bottleneck between our own tiers. The bf16 comparison itself remains
   unmeasured; upstream measures bf16 only, we ship quantized (§7). Clone fidelity is a separate
   question with a first answer: in the 2026-11-11 pre-screen the 8-bit Base model's clones match
   the reference speaker better than the 4-bit model's by 0.025 in speaker similarity (§7).
8. **The clone input.** The ICL join's leading space (A-11), the reference's trailing silence
   (A-12) and the clone layout (G-14) each change what the model reads (§2.3). A-12 (2026-11-11)
   and A-11 for Han and kana targets (2026-11-12) were screened and adopted under RF-52; G-14 is
   still ER-03's to screen before any change. None is a copy question.

`MEASURED-HERE`, **DP-6, 2026-08-03 — an instruction clause can be simply ignored.** Over 23 seeds
the shipped `angry` copy moves pitch **+5.98 semitones** (d=1.40, win rate 0.91), confirming the
`required` +1 expectation. But the retired `angry.normal` copy asks for *"a lower clipped tone"* and
the model **raises** pitch anyway. The contradiction our text-level gate flagged is real in the
prose and absent from the audio, which is worth knowing before rewriting copy to resolve a conflict
that only exists on the page.

The same run carries a methodological caution. DP-3's *aggregate* comparison (57 features against
33) was robust, but its *per-cell* numbers were not: `angry.normal` showed a 12/12 win rate for
pitch at n=12 and fails to survive correction at n=23 on a different seed range, while
`angry.strong` is stable across both (+4.48 then +5.98, win ≈0.91). **Read per-cell rows from a
12-seed matrix as indicative only.** The tier decision in §8.2 leaned on such rows; the aggregate
that decision actually rested on was much stronger than any single cell in it.

`OFFICIAL`, and worth stating so nobody re-derives it: upstream's answer for emotion control on
*cloned* voices was `Qwen3-TTS-25Hz-1.7B-VoiceEditing`, announced in issue #25 and the technical
report. It was never released: the 25 Hz models and tokenizer remain unpublished, and the request
to release them (QwenLM#294) was closed as not planned (research §1, §2). The supported path is to
bake the delivery into a designed reference and clone that.

---

## Sources

Official:

- [QwenLM/Qwen3-TTS](https://github.com/QwenLM/Qwen3-TTS) — repository, README support matrix, [`qwen3_tts_model.py`](https://github.com/QwenLM/Qwen3-TTS/blob/main/qwen_tts/inference/qwen3_tts_model.py), [`modeling_qwen3_tts.py`](https://github.com/QwenLM/Qwen3-TTS/blob/main/qwen_tts/core/models/modeling_qwen3_tts.py)
- [Qwen3-TTS Technical Report (arXiv:2601.15621)](https://arxiv.org/abs/2601.15621)
- [Qwen3-TTS-12Hz-1.7B-CustomVoice model card](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice) · [VoiceDesign model card](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign) · [Voice Design demo space](https://huggingface.co/spaces/Qwen/Qwen3-TTS-Voice-Design)
- [Model Studio: Voice Design](https://www.alibabacloud.com/help/en/model-studio/qwen-tts-voice-design) · [qwen-tts](https://www.alibabacloud.com/help/en/model-studio/qwen-tts) · [realtime TTS](https://www.alibabacloud.com/help/en/model-studio/qwen-tts-realtime)
- Maintainer and collaborator statements: upstream issues [#4](https://github.com/QwenLM/Qwen3-TTS/issues/4), [#9](https://github.com/QwenLM/Qwen3-TTS/issues/9), [#16](https://github.com/QwenLM/Qwen3-TTS/issues/16), [#25](https://github.com/QwenLM/Qwen3-TTS/issues/25), [#43](https://github.com/QwenLM/Qwen3-TTS/issues/43), [#294](https://github.com/QwenLM/Qwen3-TTS/issues/294)
- Line-numbered upstream citations (`WM`, `MQ`, `RM`) and the parity ledger: [ER-13 model research](../audits/2026-10-17-qwen3-tts-model-research.md)

Research:

- [InstructTTSEval (arXiv:2506.16381)](https://arxiv.org/abs/2506.16381) — the APS/DSD/RP benchmark Qwen3-TTS is scored on; [dataset, MIT](https://huggingface.co/datasets/CaasiHUANG/InstructTTSEval)
- [Controllable speech synthesis survey (arXiv:2412.06602)](https://arxiv.org/abs/2412.06602)
- [MoE-TTS (arXiv:2508.11326)](https://arxiv.org/pdf/2508.11326) — out-of-distribution description failure
- [OV-InstructTTS (arXiv:2601.01459)](https://arxiv.org/html/2601.01459) — the paralinguistic-tag ablation
- [PromptTTS++ (arXiv:2309.08140)](https://arxiv.org/abs/2309.08140) · [CapTalk (arXiv:2604.08363)](https://arxiv.org/html/2604.08363v1) · [ControlSpeech (arXiv:2406.01205)](https://arxiv.org/pdf/2406.01205) — identity/style separation
- [VoxInstruct (arXiv:2408.15676)](https://arxiv.org/abs/2408.15676) — the counter-position
- [Parler-TTS (arXiv:2402.01912)](https://arxiv.org/abs/2402.01912) · [Data-Speech text bins](https://github.com/huggingface/dataspeech) — the published controlled vocabulary
- [LibriTTS-P (arXiv:2406.07969)](https://arxiv.org/html/2406.07969v1) — perception versus impression words
- [CosyVoice 3 (arXiv:2505.17589)](https://arxiv.org/pdf/2505.17589) — the lineage whose conventions do *not* carry over

Community, quality varies:

- Upstream [issue #248](https://github.com/QwenLM/Qwen3-TTS/issues/248) (best-evidenced: 12 systematic tests with audio) · discussions [#218](https://github.com/QwenLM/Qwen3-TTS/discussions/218), [#231](https://github.com/QwenLM/Qwen3-TTS/discussions/231), [#238](https://github.com/QwenLM/Qwen3-TTS/discussions/238)
- HF discussions [#28](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/discussions/28), [#38](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice/discussions/38)
- Clone input and pacing: upstream issues [#80](https://github.com/QwenLM/Qwen3-TTS/issues/80), [#134](https://github.com/QwenLM/Qwen3-TTS/issues/134), [#239](https://github.com/QwenLM/Qwen3-TTS/issues/239), [#341](https://github.com/QwenLM/Qwen3-TTS/issues/341) and PR [#362](https://github.com/QwenLM/Qwen3-TTS/pull/362); mlx-audio [#921](https://github.com/Blaizzy/mlx-audio/issues/921) (partial `ref_text`) and [#882](https://github.com/Blaizzy/mlx-audio/issues/882) (EOS re-insertion removed)
- Vendor guidance for *other* products, borrowed where it generalizes: [Inworld Voice Design](https://docs.inworld.ai/tts/best-practices/voice-design) · [ElevenLabs Voice Design](https://elevenlabs.io/docs/eleven-creative/voices/voice-design) · [Hume acting instructions](https://dev.hume.ai/docs/text-to-speech-tts/acting-instructions)

## Related documents

- [`qwen3-tts-guide.md`](qwen3-tts-guide.md) — model family, architecture, speaker roster, generation semantics, failure catalogue and parity ledger
- [`mimi-codec-guide.md`](mimi-codec-guide.md) — the 12 Hz speech tokenizer: clone-reference encoding and decode
- [`2026-10-17-qwen3-tts-model-research.md`](../audits/2026-10-17-qwen3-tts-model-research.md) — the sourced research behind this rewrite
- The retired `docs/qwen_tone.md` — the earlier app-facing tone guide superseded by this document
- [`telemetry-and-benchmarking.md`](telemetry-and-benchmarking.md) — how to run the matrix the §10 experiments need
- [`../ARCHITECTURE.md`](../ARCHITECTURE.md) §4 — engine core and generation semantics

</details>
