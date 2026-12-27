---
status: active
owner: backend-and-platform
reviewed: 2026-12-22
summary: Evidence for and against proposed causes of the Korean omissions and Mandarin slowdown in Metal 4, with stable IDs and conditions for revisiting a conclusion.
sourceOfTruth:
  - docs/reference/metal4-mlx-audio-comparison.md
  - docs/reference/qwen3-tts-weights-and-limits.md
  - Sources/QwenVoiceCore/Metal4GenerationBridge.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Metal4Qwen3Synthesizer.swift
  - Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift
---
# What could explain the Korean omissions and Mandarin slowdown?

> **Superseded as a method on December 26, 2026.** Parity work no longer searches for individual causes.
> It ports MLX's kernels whole, as the [parity plan](claude-takeover-plan.md) describes. This page keeps
> its evidence and assigns no work.

**The root cause is open.** On the same recorded audio codes, both engines
would stop early on the two affected Korean sections. Both also followed
the slow Mandarin readings at nearly the same pace. The unresolved question
is how Metal arrived at those codes in the first place and whether it is
more likely than MLX to choose paths that lose words or slow down.

Use this reference to [challenge a conclusion](#how-to-update-this-document)
by ID. The [comparison report](metal4-mlx-audio-comparison.md) holds the
experiments. The [roadmap](../ROADMAP.md) defines the sole objective.
A reproducible audio difference matters for exact parity even when it
does not establish a higher rate of speech errors.
Evidence through `0a9717e7` compares Mac Built-in Voice with shipped 3.2.1.
It does not establish parity for other texts, voices, modes or devices.

The [December 22 research review](metal4-speech-diagnosis.md) follows
external bug reports through to their fixes and compares the probability
of different endings using the saved continuations. H1–H3 remain open.

| Where to look | IDs |
| --- | --- |
| [Open questions](#open-questions) | H1–H3 |
| [Model files](#model-files-and-lookup-values) and [request settings](#reference-and-request-settings) | RC-01–11 |
| [Sampling and text](#sampling-and-text-policy) and [scheduling](#scheduling-and-assembly) | RC-12–23 |
| [Audio output](#decoding-output-and-measurement) and [termination](#text-delivery-cache-and-termination) | RC-24–44 |
| [Korean experiments](#draws-filtering-and-korean-endings) and [Mandarin experiments](#mandarin-timing-and-arithmetic) | RC-45–58 |
| [Probability of the recorded sequences](#probability-of-the-recorded-sequences) and [individual choices](#individual-choices-and-their-consequences) | RC-59–63 |

## Cases we need to explain

| ID | Recording | Shipped MLX → Metal | What changed |
| --- | --- | --- | --- |
| K2 | Korean passage 2, first seed, first section | 76.16 → 49.52 s | Metal stopped at query 619. Partial loss at word 78, then 24 whole words missing. |
| K4 | Korean passage 4, second seed, first section | 71.76 → 25.76 s | Metal stopped at query 322. Partial loss at word 34, then 60 whole words missing. |
| K1 | Korean passage 1, second seed, first section | 68.40 → 68.32 s | Both endings intact. Earlier transcription errors remain. |
| M | Mandarin, original slow reading | 6.56 → 32.32 s | 82 → 404 groups. The delay accumulated during the reading. |
| M5, M7 | Mandarin, later readings 5 and 7 of the same text | 12.80 → 25.84 s and 6.88 → 13.68 s | Two additional slow readings with the same voice. |

[Korean durations](metal4-mlx-audio-comparison.md#korean-first-sections-on-shipped-321)
and [word counts](metal4-mlx-audio-comparison.md#first-missing-words-against-shipped-321)
come from delivered pairs. Both recognizer alignments had to agree on a
deletion. The four shipped refusals remain refusals. [Mandarin timing](metal4-mlx-audio-comparison.md#text-attention-on-matched-histories)
includes attention estimates. Neither method substitutes for listening.

One group lasts 80 ms. The Talker chooses a primary code or an end token
(EOS). For speech the Code Predictor adds 15 residual codes. All 16 feed
the next Talker decision. Mimi decodes those groups to samples on a separate
path. Query and book numbers start at zero. A stop at query 322 means
322 groups were emitted, ending with group 321.

## Open questions

| ID | Possible explanation | What would distinguish it |
| --- | --- | --- |
| H1 | A specific Metal computation systematically steers speech toward omissions or slow delivery. | Identify the first incorrect operation on matched inputs and predict which word or timing will recover. A different code or a closer score alone is insufficient. |
| H2 | Different draws and ordinary numerical differences expose a weakness shared by both engines. | Distinguish the frequency of failed readings from the probability of one selected sequence. The current examples cannot establish equal risk or a systematic penalty. |
| H3 | A live input differs from what the source and saved rows imply. | A discrepancy at a named query despite identical prior IDs would reopen the handoff. No such discrepancy has been demonstrated. |

These explanations can coexist. H3 is a possible instance of H1. The
[draw and score comparisons](metal4-mlx-audio-comparison.md#why-the-audio-codes-diverged)
show how choices diverge. [Korean residual substitutions](metal4-mlx-audio-comparison.md#korean-final-group-feedback)
and [Mandarin code substitutions](metal4-mlx-audio-comparison.md#mandarin-pace-after-changing-code-193)
show that some choices matter. Neither finding identifies a faulty operation.

## Excluded for the stated cases

Each row rules out **only the claim in the middle column**. Some rows
follow from the direction of data flow. Others depend on specific
recordings, verified inputs or the production code inspected at the time.
The IDs identify claims, not independent experiments.

### Model files and lookup values

See the [catalog verification](metal4-mlx-audio-comparison.md#6-model-identity-and-decision),
[weight conversion](qwen3-tts-weights-and-limits.md#what-conversion-changed)
and [lookup comparison](qwen3-tts-weights-and-limits.md#how-much-the-residuals-contribute).

| ID | Proposed cause excluded | Evidence and boundary |
| --- | --- | --- |
| RC-01 | The migration changed the production model catalog. | The same catalog bytes were present from 3.1.0 through the comparison checkpoint. |
| RC-02 | A wrong or damaged installed file failed to match that catalog. | All 42 installed entries across three models matched size and digest. |
| RC-03 | The two engines used differently quantized model files. | Both used the same hybrids. Dequantization and accumulation can still differ. |
| RC-04 | Hybrid conversion changed the stored audio feedback embeddings. | All 16 BF16 tables per model matched their respective parents. Quantized output heads are separate. |
| RC-05 | Parent versus hybrid lookup changed the reconstructed sums for the saved IDs. | All 652 same-order CPU sums matched. This does not compare both live GPU buffers. |

### Reference and request settings

See the [signed replays](metal4-mlx-audio-comparison.md#recovered-reference-on-december-21),
[matched Korean sections](metal4-mlx-audio-comparison.md#korean-first-sections-on-shipped-321),
[sequential runs](metal4-mlx-audio-comparison.md#sequential-streaming-against-321)
and [generation settings](metal4-mlx-audio-comparison.md#which-implementation-changes-can-affect-a-reading).

| ID | Proposed cause excluded | Evidence and boundary |
| --- | --- | --- |
| RC-06 | Instrumenting the released reference created the observed PCM difference. | All nine tagged replays matched signed PCM across M, K4 and K1. This covers three requests under three capture conditions. |
| RC-07 | The compared requests used different Built-in speakers or language settings. | The paired request records matched. These cases do not invoke the Clone speaker encoder. |
| RC-08 | The normalized target or first-section split changed in the Korean pairs. | The verified first sections had matching plans and target digests. |
| RC-09 | The numeric seed changed between members of a verified pair. | Seeds matched. MLX and Metal generate different sequences of random draws from them. |
| RC-10 | Different chat token IDs or prompt lengths caused the split on M, K4 or K1. | Token digests and layouts matched. This leaves embedding arithmetic open. |
| RC-11 | The two products requested different sampling settings. | Both used temperature 0.9, top-k 50, top-p 1, min-p 0 and Talker penalty 1.05. Cutoff ties differ. |

### Sampling and text policy

See the [production call paths](metal4-mlx-audio-comparison.md#external-review-decisions),
[repetition masks](metal4-mlx-audio-comparison.md#does-the-talker-favor-repeated-codes)
and [opening replays](metal4-mlx-audio-comparison.md#paired-prefix-results).

| ID | Proposed cause excluded | Evidence and boundary |
| --- | --- | --- |
| RC-12 | Production unconditionally reinserts EOS after filtering. | The reviewed single and batch routes leave EOS subject to filtering. |
| RC-13 | Metal applies the Talker penalty after temperature scaling or top-k selection. | The shared shader suppresses invalid tokens, penalizes prior primaries, then scales and filters. |
| RC-14 | Text tokens or the 15 residual IDs enter the repetition mask. | The mask records emitted book 0 IDs. |
| RC-15 | Repeating an ID compounds its penalty on the same query. | Both paths apply the penalty once per distinct earlier primary ID. |
| RC-16 | The Code Predictor also applies the 1.05 Talker penalty. | Its penalty is 1.0. |
| RC-17 | The host silently used ordinary full-text conditioning on the verified Korean sections. | Sections used trailing text. M already used the full-text layout in the [external Mandarin fix](metal4-speech-diagnosis.md#follow-reported-bugs-through-to-their-fixes). Output streaming is a separate setting. |

### Scheduling and assembly

See the [source and replay evidence](metal4-mlx-audio-comparison.md#stage-a-decision),
[streaming change](metal4-mlx-audio-comparison.md#sequential-streaming-against-321)
and [project assembly checks](metal4-mlx-audio-comparison.md#5-korean-project-completion-and-joins).

| ID | Proposed cause excluded | Evidence and boundary |
| --- | --- | --- |
| RC-18 | A peer request delayed M. | The slow Mandarin CLI request ran alone. |
| RC-19 | K4 requires parallel generation or contamination from a peer. | Single-request replay reproduced the affected section sample for sample. |
| RC-20 | Non-streaming delivery of section two caused K4. | Restoring sequential streaming preserved both sections and the join exactly. |
| RC-21 | A third section reused the failing K4 slot. | The project contained two sections. Both slots were still active at query 322. |
| RC-22 | Joining the Korean sections removed the missing words. | The losses are present in K2 and K4 before assembly. Join quality is separate. |
| RC-23 | The decoder chunk schedule sets the model's stopping query. | The synthesizer decides whether to stop before collecting a decoder chunk. Different chunk sizes can affect delivery latency. |

### Decoding, output and measurement

See the [trace guards](../../Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift#L742),
[output path](../../Sources/QwenVoiceCore/Metal4GenerationBridge.swift),
[Mandarin duration](metal4-mlx-audio-comparison.md#why-the-mandarin-take-ran-long)
and [separate waveform warning](metal4-mlx-audio-comparison.md#why-the-original-mandarin-take-warned).

| ID | Proposed cause excluded | Evidence and boundary |
| --- | --- | --- |
| RC-24 | Mimi chose too few or too many groups. | The Talker stops on code history. Decoded audio is outside that feedback loop. |
| RC-25 | The FP16 decoder matrix cache changed which codes were selected. | Decoder matrices render already selected codes. On a separate 114-group Mandarin take, the slew check flagged the same 127 sample positions on Metal FP16, Metal FP32 and CPU FP32. Audibility remains a separate question. |
| RC-26 | A lost or duplicated decoder chunk explains the affected sample counts. | The traces end at the final emitted group. Chunk counts reconcile with output and same-boundary replay matches raw samples. |
| RC-27 | A WAV sample-rate error explains M. | 404 groups × 1,920 samples at 24 kHz give exactly 32.32 s. |
| RC-28 | Watermarking caused the model to stop early or run long. | It processes emitted audio after code selection. |
| RC-29 | File export or playback speed created the difference in generated duration. | The pre-export group counts already give the observed durations. |
| RC-30 | The output limiter changed the next Talker decision. | Limited samples never feed the Talker. A slew warning concerns the waveform. |
| RC-31 | Fast QC cut the delivered Korean sections short. | The captured model reached EOS before the verdict. Refused projects remain separate outcomes. |
| RC-32 | Speech recognition or the attention analysis manufactured the group-count difference. | Neither supplies inputs to generation. Word counts and pronunciation still depend on the assessment method. |
| RC-33 | All of M's extra time is appended after speech. | The middle unit already ended at 16.38 s versus 3.52 s by Whisper alignment. The final unit ended at 32.14 s. |
| RC-34 | All of M's extra time is silence below −55 dBFS RMS. | Of 25.76 extra seconds, 12.12 were above that threshold in 10 ms windows. This does not identify speech in every window. |

### Text delivery, cache and termination

See the [query mapping](metal4-mlx-audio-comparison.md#stage-a-decision),
[captured endings](metal4-mlx-audio-comparison.md#where-the-readings-ended),
[matched histories](metal4-mlx-audio-comparison.md#text-attention-on-matched-histories),
[K4 stop replay](metal4-mlx-audio-comparison.md#same-korean-stop-on-both-engines)
and [last-group replay](metal4-mlx-audio-comparison.md#mlx-predictor-on-the-last-korean-group).

| ID | Proposed cause excluded | Evidence and boundary |
| --- | --- | --- |
| RC-35 | A hard token cap truncated K2 or K4. | Both ended on sampled EOS, at 619 and 322 groups, below the 2,048-group limit. |
| RC-36 | A timeout, cancellation or trace limit was mistaken for model EOS. | The native capture requires an end-of-sequence finish and a terminal score row. |
| RC-37 | K2 or K4 stopped before the trailing text had been supplied. | The text end marker preceded the stop by 327 and 44 queries respectively. Supplying text does not guarantee speaking it. |
| RC-38 | The first pad row immediately stopped the Korean readings. | Padding began at queries 293 and 279, well before queries 619 and 322. |
| RC-39 | Cache growth at query 322 broke K4. | Position 331 was inside the original 512 positions. This says nothing about later growth on K2. |
| RC-40 | Cache growth created M's opening split. | The first 256 positions covered the opening, including query 11 at position 39. |
| RC-41 | Only Metal stops on the exact K4 history. | Both stop after the same 322 groups. Filtered EOS was 94.53% on Metal and 95.35% on tagged MLX. |
| RC-42 | Query 322 itself forces a stop regardless of history. | Both continue on the first 322 groups from shipped MLX. |
| RC-43 | Only Metal would stop at K2's final draw on that history. | Under the same Metal filter and draw both stop. EOS was 45.04% versus 46.79%. This is a conditional replay. |
| RC-44 | Only Metal's predictor could produce the last K4 residuals. | With the first 321 groups, final primary and Metal draws fixed, tagged MLX reproduced 15 of 15 residuals and stopped too. |

## Narrower findings

These experiments reject a particular prediction. Keep the surrounding
mechanism under consideration if new evidence changes the question.
In a **fixed history** both engines receive the same earlier codes. In a
**free reading** each engine chooses what it will hear next.

### Draws, filtering and Korean endings

| ID | Prediction that failed | What the comparison established |
| --- | --- | --- |
| RC-45 | Matching MLX's exact top 50 alone would rescue K4. | On [Metal scores and draws](metal4-mlx-audio-comparison.md#exchanging-earlier-audio-groups), the released rule reproduced all 5,153 choices. Cutoff ties can matter on other rows. |
| RC-46 | Giving MLX Metal's draws would transfer the K4 stop. | In the [four free paths](metal4-mlx-audio-comparison.md#korean-random-draw-crossover), only Metal with its own draws stopped by 322. The other paths have no completion verdict. |
| RC-47 | The final random draw alone decided which K4 path stopped. | [Exchanging the two final draws](metal4-mlx-audio-comparison.md#korean-random-draw-crossover) preserved all four decisions. Earlier draws changed history. |
| RC-48 | A very rare last primary is necessary for Korean loss. | [K2's last primary](metal4-mlx-audio-comparison.md#rare-primary-choices) ranked second at 24.19%. K4's ranked 25th at 0.01047%. |
| RC-49 | K4's final primary alone makes the stop almost certain. | Keeping it and changing only the [15 residuals](metal4-mlx-audio-comparison.md#korean-final-group-feedback) lowered raw EOS from 92.079% to below 0.007% on each of three substitutions. This does not certify the resulting speech. |
| RC-50 | A score-sensitive switch at frame 1, book 6 distinguishes the two omissions. | The [same sensitivity](metal4-mlx-audio-comparison.md#why-the-audio-codes-diverged) also occurred on intact K1. The first independent split followed the draw on K2 and K4. |
| RC-51 | The observed loss requires Metal to track supplied text differently on the failing histories. | On [matched histories](metal4-mlx-audio-comparison.md#text-attention-on-matched-histories), both engines ended at the same estimated tokens for K2 and K4. Mandarin matched at 59 of 60 milestones. These estimates do not prove word coverage. |

### Mandarin timing and arithmetic

| ID | Prediction that failed | What the comparison established |
| --- | --- | --- |
| RC-52 | A sampler error at frame 11 explains M from the start. | [Native scores](metal4-mlx-audio-comparison.md#1-mandarin-frame-11) reproduced 728 of 728 primary choices. M [first split](metal4-mlx-audio-comparison.md#paired-prefix-results) at frame 0, book 14. [Changing frame 11](metal4-mlx-audio-comparison.md#mandarin-frame-11-intervention) shortened M to 17.44 or 22.16 s. Both still had abnormal pauses. |
| RC-53 | Code 193 at frame 1, book 1 always slows this reading. | [Replacing it](metal4-mlx-audio-comparison.md#mandarin-pace-after-changing-code-193) advanced progress in all ten substitutions. Adding it delayed three faster readings but advanced one. No speech was decoded for that comparison. |
| RC-54 | One tested attention or feed-forward substitution alone switches M7 from 193 to 229. | [Individual substitutions](metal4-mlx-audio-comparison.md#mandarin-reading-7-inside-the-talker) kept 193 with earlier cache entries intact. Some swaps of accumulated states changed the choice. |
| RC-55 | Changing only the final normalization on Metal's own M7 state recovers 229. | [All four rounding variants](metal4-mlx-audio-comparison.md#mandarin-reading-7-inside-the-talker) kept 193. On MLX's accumulated state both rounding steps together selected 229. |
| RC-56 | Code 193's own probability explains the M7 switch. | [Transferring that probability alone](metal4-mlx-audio-comparison.md#why-the-audio-codes-diverged) did not switch the choice. Code 13 moved the cumulative boundary. With Metal's draw, both score sets still chose 193 on M and M5. |
| RC-57 | Repairing overlapping residual projection buffers would recover these readings. | The [binding defect was real](metal4-mlx-audio-comparison.md#projection-repair). The [Mac probe](metal4-mlx-audio-comparison.md#native-projection-result) found zero bit differences in 1,474,313 values per flag setting. [Later sequential runs](metal4-mlx-audio-comparison.md#sequential-streaming-against-321) still reproduced M and K4. Keep the repair. |
| RC-58 | Widening MLX activations and feedback together reproduces M's full slowdown. | [Widened MLX](metal4-mlx-audio-comparison.md#activation-precision-in-the-released-mlx-engine) took 7.60 s versus 6.56 s stock and 32.32 s Metal. The 24-request speech comparison contained no long Korean passage. |

### Probability of the recorded sequences

| ID | Prediction that failed | What the comparison established |
| --- | --- | --- |
| RC-59 | Metal gives both exact Korean endings more weight than MLX. | [Metal divided by MLX](metal4-mlx-audio-comparison.md#probabilities-of-the-korean-endings-and-mandarin-openings) was 0.908 for K2 and 0.831 for K4 over the last two groups given the earlier codes, excluding EOS. One alternate K4 ending with seven alerts reached 3.668. |
| RC-60 | Metal consistently favors the three exact slow Mandarin openings. | [Two-group ratios](metal4-mlx-audio-comparison.md#probabilities-of-the-korean-endings-and-mandarin-openings) were 0.937 and 0.812 on M and M5. M7 was undefined because MLX excluded a later code at a tie. All 38 selected openings together carry less than 2 × 10⁻¹⁵ probability on either engine. |

**The distinction that matters for RC-59 and RC-60** is how many different
paths can lead to the same failure. One specific ending can be less likely
on Metal even if the chance of losing words across all endings is higher.

### Individual choices and their consequences

December 22, 2026. These results use the retained score tables and
branches. Future draws stay fixed in the Korean calculation.

| ID | Prediction that failed | What the comparison established |
| --- | --- | --- |
| RC-61 | Switching just the primary distribution from MLX to Metal consistently favors ending by the recorded Korean cutoff. | [Bounds on all eligible choices](metal4-speech-diagnosis.md#what-if-only-one-korean-primary-distribution-changed) were negative at K2 query 618 and K4 query 320. K4 query 321 depended on the cutoff. Timing cannot certify word coverage. |
| RC-62 | The higher joint probability of reaching one of seven Mandarin prefixes and then selecting 193 on Metal comes entirely from the decision after 17 codes. | [Separating prefix and conditional probabilities](metal4-speech-diagnosis.md#separate-how-often-the-prefix-occurs-from-the-next-choice) attributes about 0.017 of the 0.055 percentage point difference to the conditional choice. The rest comes from the mix of prefixes. This covers seven histories for one text and voice. |
| RC-63 | Picking primary 110 at K4 group 321 guarantees stopping at 322 on the recorded draws. | [Three paths with that primary](metal4-speech-diagnosis.md#start-with-three-k4-paths-that-picked-the-same-final-primary) yielded two stops and one continuation. Both engines agreed on each history. The earlier state and residual codes differed. |

## How to update this document

1. Start with the case and ID. State the claim being challenged and what
   observation would change your mind. Reuse the ID when a finding moves
   between sections. Give a genuinely different claim a new ID.
2. Link the relevant comparison, source revision and control. Say what
   was held fixed, what varied and whether the result measured codes,
   attention, decoded audio or words. Keep private material out of Git.
3. If a conclusion changes, record the date, earlier conclusion and reason
   beside the entry. Narrow the scope when counterevidence applies to
   only one case. Update the review date and retain the original evidence.
4. Distinguish a difference from 3.2.1 on a matched request from a
   demonstrated quality regression. An open question alone does not
   schedule another run.
