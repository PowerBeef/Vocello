---
status: active
owner: backend-and-platform
reviewed: 2026-12-26
summary: Active plan and status for reaching 3.2.1 parity by porting whole MLX kernels into the Metal 4 engine, with the phases, remaining parts and open maintainer decisions.
sourceOfTruth:
  - config/roadmap.json
  - CLAUDE.md
  - scripts/hooks/claude_hook.py
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactKernelRules.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactGenerator.swift
  - Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/Shaders/TalkerKernels.metal
---
# Claude takeover and parity plan

The goal is the same samples as shipped 3.2.1 for the same request and seed, with the memory and
efficiency of native Metal 4. The maintainer treats 3.2.1 as the quality target, so work that tries to
improve on its readings is out of scope. `config/roadmap.json` assigns the work, and the
[checkpoint](../development-progress.md#resume-now) holds the evidence and limits.

## Where the plan stands

| Phase | Status on December 28, 2026 |
| --- | --- |
| 0. Claude Code harness | Done. See the [setup](development-workflow.md#claude-code-setup-and-tool-routing) |
| 1. Record every operation | Done for one Clone request. The other modes needed no recording |
| 2. Port kernels by family | Done for every mode, on GPUs with and without neural accelerators |
| 3. Run freely | Started. 174 readings on this Mac and 311 on imitated devices give the same finished audio as 3.2.1, in ten languages, in long texts and without streaming. The iPhone is **next** |
| 4. Measure and decide | [Measured on this Mac](#cost-of-the-exact-path-on-the-mac): a quarter less time and GPU energy than 3.2.1, with a seventeenth of its memory. The maintainer chose the exact path for 4.0. The iPhone remains |

| Part of the exact path | State |
| --- | --- |
| Kernel choice, products, norms, attention, rotary phase, BF16 cache (`ExactTalker`) | Matches |
| Code Predictor (`ExactPredictor`) | Matches |
| Threefry keys and top-50 draws (`ExactSampler`) | Matches. Top-p is not ported |
| Prompts of every mode and the generation loop (`ExactPrompt`, `ExactGenerator`) | Match for prompts of 10 rows or more |
| Mimi decoder in FP32 (`ExactMimiDecoder`) | Matches, up to 1,443 frames (115 seconds) |
| Streaming a take, with the decoder beside the next frames (`ExactSpeech`) | Matches |
| Silence trimming and limiter | Match. The product code is unchanged since 3.2.1 |
| AudioSeal watermark in FP32 (`ExactAudioSeal`) | Matches |
| Speaker encoder and Mimi encoder for new Clone voices (`ExactSpeakerEncoder`, `ExactMimiEncoder`) | Match for samples of 1.2 to 59.9 seconds. Refuse samples under 0.7 seconds |
| Longer decoding steps of iPhones and 8 GB Macs | Match, imitated on this Mac |
| Pieces of 25 frames without streaming (`--no-stream`, `vocello batch`; `ExactMimiDecoder.decodeWhole`) | Match |
| Long-form segments | Match. Built-in Voice and Voice Design segments stream their text, and Voice Design adds the Neutral instruction |
| Joining the segments | Matches. Product code, checked on the segments of 3.2.1 |
| Rotating cache | Not needed. In 3.2.1 it was a debug setting that no shipped app used |
| Attention for 4,096 rows or more on other GPUs | Ported, not compared. A take has at most 2,048 frames |
| 3.2.1 text planning in front of the engine | Not connected. It changes curly apostrophes to straight ones and splits long scripts |

"Matches" means bit for bit against recordings made on one Mac (`applegpu_g18g`), also while it imitated
[other chips](#chips-with-and-without-neural-accelerators). No other device has run it. The exact path is not
connected to the product.

### Cost of the exact path on the Mac

Measured on December 28, 2026 on a Mac mini M6 with macOS 27.3.1, against signed 3.2.1 and the current engine, whose
sources did not change since `8d128ce9`. Medians of eight warm takes for each engine and mode, in two rounds of opposite
order. Built-in / Design / Clone:

| | 3.2.1 | Current engine | Exact path |
| --- | --- | --- | --- |
| Warm RTF | 0.286 / 0.285 / 0.284 | 0.229 / 0.230 / 0.232 | 0.220 / 0.218 / 0.218 |
| First audio, ms | 152 / 206 / 161 | 146 / 137 / 162 | 110 / 109 / 118 |
| Peak footprint in a warm take, MiB | 2,327 / 2,577 / 2,857 | 303 / 302 / 295 | 135 / 144 / 139 |
| GPU energy per second of audio, J | 1.89 / 1.89 / 1.89 | 2.42 / 2.44 / 2.48 | 1.42 / 1.39 / 1.41 |
| CPU energy per second of audio, J | 0.79 / 0.81 / 0.80 | 0.10 / 0.10 / 0.10 | 0.04 / 0.04 / 0.04 |
| CPU time per second of audio, ms | 138 / 147 / 145 | 17 / 18 / 19 | 7 / 7 / 6 |

- The exact path does not run Fast QC, write a file or tokenize. 3.2.1 needs 190 to 286 ms after its last chunk, and the
  current engine 170 to 282. With all of that added, the exact path is still 17 percent faster than 3.2.1, and 2 to 4
  percent slower than the current engine.
- The energy comes from the counters of macOS: the GPU of the whole Mac, which takes 0.1 W at rest, and the CPU of the
  process. The memory chips are in neither. During a take the GPU drew 6.6 W for 3.2.1, 10.6 for the current engine and 6.4
  for the exact path.
- The footprint leaves out the mapped weights of both Metal engines. 3.2.1 holds its weights in memory.
- The caches need 2.2 MB for each second of audio. A reading of 93 seconds peaks at 303 MB, and three seconds later 87
  remain. Measure this with a limiter that gets an empty list at every step, as in the product. One growing list left 246
  MB of old copies in the process.
- On December 27 the exact path had an RTF of 0.241 to 0.248 and peaks of 456 to 481 MB. Since then each frame is one GPU
  submission, with two on the GPU at a time and the decoder beside them. The decoder's steps run in fewer kernels and read
  their filters from the mapped model file, except for 14.6 MB. The watermark keeps no weights, the caches grow one buffer
  at a time, each random draw is one kernel, and the states of recent voices are in memory that the system can take back.
- Little more speed is left. The Talker and the predictor take about 80 percent of the time, and reading their weights
  from memory limits both.
- The first take with a voice decodes its sample. On December 27 that took 69 ms for 2.5 seconds of voice and 1.5 seconds
  for 60. Later takes need less than 3 ms.
- 27 takes in a row in each mode, every ninth stopped early, gave the same samples, constant buffers and steady times.
- The iPhone was not measured.

### Chips with and without neural accelerators

On December 27 the maintainer decided the order and the aim: use the neural accelerators on every device
that has them, and keep supporting older devices.

MLX used the accelerators from macOS and iOS 26.2 on GPU generation 17 or later, and on phones from
generation 18. So 3.2.1 itself gives different speech on different chips for the same request and seed,
and the reference is always 3.2.1 on the same chip. Ten Voice Design requests showed how much: each kernel choice drew
other codes from the first frame, and one text took 29.5 seconds with the accelerators and 17.3 as an M3/M4. The exact
path repeated each of the 40 readings.

| Device | Kernels in 3.2.1 | Compared with 3.2.1 |
| --- | --- | --- |
| Mac with an M5 or newer | Accelerator | The M6 of this Mac, and an imitated M5 Max |
| iPhone 17 family and newer | Accelerator | Imitated iPhone 17 |
| Mac or iPad with an M1 to M4 | Without accelerators | Imitated M1/M2 and M3/M4, with their Max and Ultra versions |
| iPhone 15 Pro and iPhone 16 family | Without accelerators | Both imitated |
| Any of these on a system older than 26.2 | Without accelerators | The base chips take the same choices as an iPhone 16. An M5 Max is not compared |

**Imitated** means that the signed 3.2.1 CLI ran on this Mac with `MLX_METAL_GPU_ARCH` naming the other chip,
such as `applegpu_g16g`. MLX then chooses the kernels of that chip. The arithmetic is still that of the M6, so
a run on the real device must confirm each row. Phones and 8 GB Macs also decode in longer steps. A private build of
3.2.1 with `QWENVOICE_FORCE_MEMORY_CLASS` takes them.

Vocello's own joined kernels need large thread groups. Apple's offline compiler accepts all of them for every GPU from
the M1 and the A14 on, so they load there. Only an M6 has run them.

Apple's device list names the GPU of the A19 `applegpu_g18p`, which passes MLX's test. So 3.2.1 used its
accelerators, and no device has to choose between them and an exact match.

### What the port has taught

- **MLX's own source is enough.** Compiled ahead of time with the right build settings, it gives the
  recorded bits through Metal 4, so no kernel needs a hand-written imitation. The
  [package guide](../../Packages/VocelloMetal4Core/README.md#exact-321-kernels) lists the settings.
- **The step size matters as much as the codes.** MLX chose the decoder's kernels from the number of
  frames in a step, so a port must decode in the steps of 3.2.1. They were longer on iPhones and 8 GB Macs than on
  the Mac used here (`ExactMimiDecoder.takeSteps`).
  The same holds for the windows of the watermark and the length of a voice sample.
- **Convolutions can run in parts.** Those of the speech encoder give the same bits in parts of 3.84
  seconds, which saves memory on long voice samples. The kernels still follow the full length.
- **Compare codes, not sound.** Requests with identical codes had audio correlations from -0.07 to
  0.96 while the audio stage differed. Read the codes from a recording of 3.2.1.
- **Check the inputs first.** Several apparent mismatches came from a curly apostrophe that the 3.2.1
  app had already replaced.
- **Fresh takes are cheap.** The signed CLI makes a short reading in about 3 seconds, so test a new part
  with seeds fixed in advance instead of only the takes used to build it.
- **No research corpus is needed.** The signed 3.2.1 CLI, its saved takes and the recorder are enough.
  The judging data was deleted on December 26. Restore it only for a question that needs it.

## What the first review found

This section records the state at `0bd7112f`, before the port started.

### The port is stuck on its method

The method then found the first differing value, explained it, then looked for the next one.

| Measure | Result |
| --- | --- |
| Commits naming R400-09 or R400-10 | about 430 |
| Commits since December 22 that touch `Packages/` or `Sources/` | 3 of 47 |
| Delivered recordings that match 3.2.1 sample for sample | 0 of 22 |
| Proven in private replay | one predictor frame of one French request, plus some prompt rows |
| Not yet compared | most of the prompt, 28 Talker layers, codec head, later frames, both Clone encoders, Mimi, AudioSeal |

### MLX changes kernels with the number of rows

MLX picks a quantized matrix kernel from the row count, matrix shape, GPU generation and OS.
Each kernel rounds differently. The replay studies compared values without accounting for this.
`mlx-guide.md` section 9 records part of the rule, but `AGENTS.md` presents that guide as 3.x only.

On this Mac (`applegpu_g18g`), for a 2,048 by 2,048 projection:

| Prompt rows | MLX kernel | Rounding |
| --- | --- | --- |
| 1 to 32 | `qmv` | Exact dequantized weights, FP32 sum, one BF16 rounding |
| 55 | `qmm_t_splitk`, four parts | BF16 weights, each part rounded to BF16, then a BF16 running sum |
| 236 | `qmm_t_nax` | Neural accelerator path. Exact with MLX's source built for 26.2 |

A CPU calculation using the MLX inputs saved in `r400-10-f0-text-body-dec24-01` tested the rule:

| 55-row projection | Exact with split-K rule | Exact with one final rounding |
| --- | --- | --- |
| FC1 | 112,640 of 112,640 | 56.6% |
| FC2 | 112,639 of 112,640 | 67.6% |

The three-row role and special-token groups gave the opposite result: `qmv` matched every value.
This accounts for the FC2 difference that the checkpoint planned to chase next. The one remaining
FC2 value came from the CPU model: MLX's own split-K kernel later matched on Metal. Scripts and results are in the
private study `r400-10-splitk-dec26-01`. This is a CPU model of the kernel, not a Metal result.

### Other causes to remove

- **Different arithmetic by design.** 3.2.1 keeps BF16 activations. Metal uses FP32 activations and
  an FP16 KV cache. The original Metal parity gate compared against MLX on the CPU in FP32, not the
  BF16 GPU path that shipped.
- **Different random numbers.** 3.2.1 uses Threefry and Metal uses Philox. The matching draws exist
  only as a diagnostic option.
- **Different Mimi precision.** 3.2.1 decodes in FP32. Metal defaults to FP16 matrices. Exact PCM
  probably needs the FP32 path.
- **Conflicting rules.** Earlier R400-09 decisions forbid switching to BF16. They were made while
  looking for better speech. Exact parity needs the opposite choice.

### What Metal 4 gains

Separate runs, not a matched comparison, in Built-in / Design / Clone order:

| | 3.2.1 | Metal 4 |
| --- | --- | --- |
| Mac peak footprint, MiB | 2,501 / 3,008 / 4,255 | 316 / 329 / 346 |
| iPhone peak footprint, MiB | 2,321 / 2,747 / 3,638 | 341 / 330–341 / 385 |
| Mac warm RTF | 0.288 / 0.284 / 0.301 | 0.226 / 0.225 / 0.248 |
| iPhone warm RTF | 0.513 / 0.511 / 0.568 | 0.469 / 0.463 / 0.528 |

Memory and CPU time are the large gains. Speed gains are smaller, and energy was never measured.
Exact arithmetic could cost some of the speed. It should not affect file-mapped weights.

### The tooling slows Claude down

- Claude Code reads `AGENTS.md`, but not the project's skills, hooks or reviewers.
- `codex_hook.py` would block every Claude edit if connected unchanged.
- Some deployment, remote-job and Xcode build tools pass the current guards unnoticed.
- One roadmap and checkpoint commit runs about 69 seconds of checks, 65 of them Python tests
  selected because they mention `roadmap.json`.
- The checkpoint is 294 KB and the comparison record is 362 KB.
- 26 GiB of disk is free. A replay build needs 23 GiB. Private studies use 115 GiB.

## The plan

### Phase 0. Claude Code harness

No product code changes.

1. Add `CLAUDE.md` importing `AGENTS.md`, with a short Claude section. Do the same in `website/`.
2. Add `.claude/settings.json` and one adapter, `scripts/hooks/claude_hook.py`, reusing the existing
   guard functions. It must return a real approval prompt for pushes and external writes, recognize
   Claude's connector names, apply subagent rules and record the session as a worker.
3. Link the seven existing skills into `.claude/skills/`. Replace `vocello-workflows` with
   `vocello-parity`, which holds the method in Phases 1 to 3.
4. Port the Swift reviewer and test-result reader to `.claude/agents/`.
5. Replace the test that rejects Claude files with tests of the new wiring. Add the new paths to
   change classification, repository checks and `commit_lint.sh`.
6. Cut `AGENTS.md` to client-neutral rules, under 200 lines (later merged into `CLAUDE.md`, which is
   now the only root file). Correct its MLX guidance: for parity
   work the pinned MLX source is the specification.
7. Stop roadmap text edits from selecting unrelated tests.
8. Reduce the checkpoint to its current state. Older entries stay in Git history.
9. In a separate commit, remove the Codex and Antigravity configuration, adapters, tests and guide
   sections. Neither command is installed on this Mac.

**Done when** a fresh Claude session loads the rules and skills, sample commands are allowed, asked
or denied as intended, `scripts/dev.sh check` passes, and a roadmap commit checks in under 15 seconds.

| Work | Tools to use |
| --- | --- |
| Metal kernels and pipelines | `creating-metal4-shader-pipelines`, `managing-metal4-resources`, `managing-metal4-synchronization` |
| GPU faults | `using-metal-validation`, `using-gpucapture`, `using-gpudebug` |
| MLX behavior | Pinned source first, then `swift-mlx` |
| Swift and performance | `axiom-concurrency`, `axiom-performance`, `axiom-apple-docs`, Sosumi |
| Review | `vocello-swift-review`, `/code-review` |
| Website | `impeccable`, Context7, read-only Vercel tools |

Builds, tests and measurements still go through repository scripts. Simulator and Xcode build tools
stay blocked.

### Phase 1. Compare every operation in one run

1. Build one reference recorder on tagged 3.2.1 in the existing replay slot. In one run it saves
   the inputs, output, data type and selected kernel for every operation in a request.
2. Give each Metal operation the saved MLX input, so an early difference cannot hide later ones.
   Report every operation. Do not stop at the first difference.
3. Store the results in a generated parity map listing each operation, input shape, kernel and
   exact-match rate.
4. Put the kernel selection rule under test, with saved cases for one row, short prompts, split-K
   and the accelerator path.

**Done when** the map covers the prompt, one Talker step, one predictor frame, the sampler, both
Clone encoders, Mimi and AudioSeal for one request in each mode.

### Phase 2. Port kernels by family

Port MLX's kernel arithmetic and dispatch rules into the ahead-of-time Metal library, keeping the
MIT notice. Do not add MLX to the product. In order:

1. Quantized products: `qmv`, split-K with its reduction, and the accelerator path
2. BF16 activations and KV cache, RMSNorm, RoPE, SiLU, bias and residual additions
3. Attention for one row and for the prompt
4. Threefry draws, exact top-50 and tie handling
5. Mimi decoder in FP32, then AudioSeal and the limiter
6. Speaker encoder and Mimi encoder, including the 39 differing Clone codes

Steps 1 to 5 are done for transcript-backed Clone. Step 5 moved ahead of the encoders because the codes
match and saved voices do not need the encoders.

Once the exact path can make audio, keep it behind one internal setting that is off by default until
Phase 3 passes. Leave the current path in place for comparison.

**Done when** each family matches every saved value on this Mac, on Metal, for each kernel it uses.

### Phase 3. Run the engine freely

1. Match all codes from the same request and seed, with nothing replayed.
2. Match final PCM on the existing 24-request comparison, including refusals.
3. Extend to all four paths and ten languages, then long-form joins.

**Done when** `compare-release` reports identical samples and outcomes. Until then 3.2.1 stays
public and 4.0 stays on hold.

### Phase 4. Measure the cost, then decide

Measure the exact engine against the current Metal engine and 3.2.1 on the same requests: first
audio, RTF, footprint and energy.

| Result | Recommendation |
| --- | --- |
| Exact and faster than 3.2.1 | Ship the exact path |
| Exact but no faster | Ship it for memory and CPU savings, if you accept that trade |
| One component cannot match | Decide whether to accept it with a stated tolerance and a quality screen |
| Most components cannot match | Return to MLX and bring its memory use down, or drop the exact-sample goal |

Repeat on the iPhone 17 Pro only after the Mac passes. Its recorded GPU, `applegpu_g18p`, meets the
same source thresholds, but its numerical results are untested. Older GPUs and OS versions before
26.2 use other kernels, so parity must be stated per device class.

## Checkpoints that stop the work

- The largest risk, the accelerator kernel, is settled on this Mac. Phones use the same source but
  their results are untested.
- If three attempts on one family produce no new matches, record it in the map and move on.
- No study may stop at one differing value or add a dated section to the comparison record.

## Decisions for the maintainer

| Decision | Recommendation | Needed before |
| --- | --- | --- |
| Remove Codex and Antigravity files | Done on December 26, 2026 | Phase 0, step 9 |
| Lift the BF16, Philox and FP16-cache decisions for parity work | Done on December 26, 2026, behind an internal path that is off by default | Phase 2 |
| Accept a sample-exact match to 3.2.1 in place of an RF-57 quality screen | **Open.** Yes, only for exact matches | Connecting the exact path to the product |
| Switch the product to the exact path | Decided on December 28, 2026: 4.0 is to ship it, as fast, light and stable as it can be without changing a sample. **Open:** when to connect it | Phase 4 |
| Free disk space from the 115 GiB of private studies | Done on December 26, 2026. 17.65 GiB of large model and audio files removed, results kept | Phase 1 |
