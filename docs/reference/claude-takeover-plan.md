---
status: active
owner: backend-and-platform
reviewed: 2026-12-30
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

| Phase | Status on December 30, 2026 |
| --- | --- |
| 0. Claude Code harness | Done. See the [setup](development-workflow.md#claude-code-setup-and-tool-routing) |
| 1. Record every operation | Done for one Clone request. The other modes needed no recording |
| 2. Port kernels by family | Done for every mode. GPUs without neural accelerators have kernels that give the bits of those accelerators |
| 3. Run freely | On this Mac every reading matches with its neural accelerators and without them, through the finished CLI. `compare-release` passed on `33c82646` with 22 of 22 delivered pairs. A private build of the iPhone app gave the same samples on an iPhone 17 Pro, also both ways. `compare-release` also passed on `16eca5a9`. An iPhone 14 Pro (A16) needed [portable maths functions and strict kernels](#maths-functions-of-older-gpus). With them its 41 takes match, in all three modes. 25 takes match on an iPhone 18 Pro. **Next** is a real M1 or M2 |
| 4. Measure and decide | [Measured on this Mac](#cost-of-the-exact-path-on-the-mac): 22 percent less time and a quarter less GPU energy than 3.2.1, with about a fourteenth of its memory. With its accelerators off, this Mac needs 3 to 4 percent more time for a take. The maintainer chose the exact path for 4.0. The Mac app and the CLI run it since December 28 and the iPhone app since December 30. [On an iPhone 17 Pro](#cost-of-the-exact-path-on-an-iphone) it takes 6 to 9 percent less time and 15 to 49 percent less memory than the first Metal 4 path. 3.2.1 has not been measured there with the same requests |

| Part of the exact path | State |
| --- | --- |
| Kernel choice, products, norms, attention, rotary phase, BF16 cache (`ExactTalker`) | Matches |
| Code Predictor (`ExactPredictor`) | Matches |
| Threefry keys and top-50 draws (`ExactSampler`) | Matches. Top-p is not ported |
| Prompts of every mode and the generation loop (`ExactPrompt`, `ExactGenerator`) | Match for prompts of 9 rows or more |
| Mimi decoder in FP32 (`ExactMimiDecoder`) | Matches, up to 1,443 frames (115 seconds) |
| Streaming a take, with the decoder beside the next frames (`ExactSpeech`) | Matches |
| Silence trimming and limiter | Match. The product code is unchanged since 3.2.1 |
| AudioSeal watermark in FP32 (`ExactAudioSeal`) | Matches |
| Speaker encoder and Mimi encoder for new Clone voices (`ExactSpeakerEncoder`, `ExactMimiEncoder`) | Match for samples of 0.053 to 119 seconds, also inside the speech encoder, where every layer has the recorded values of 3.2.1. 3.2.1 failed below 1,280 samples (0.053 seconds) and took at most 2 minutes |
| Decoding steps | Those of the reference on every device: 4 frames, then 8, or 4 for a Built-in Voice |
| Products, attention and upsamplings without neural accelerators | Match, with the accelerators of this Mac switched off |
| Pieces of 25 frames without streaming (`--no-stream`, `vocello batch`; `ExactMimiDecoder.decodeWhole`) | Match |
| Long-form segments | Match. Built-in Voice and Voice Design segments stream their text, and Voice Design adds the Neutral instruction |
| Joining the segments | Matches. Product code, checked on the segments of 3.2.1 |
| Rotating cache | Not needed. In 3.2.1 it was a debug setting that no shipped app used |
| Attention for 4,096 rows or more | Ported, not compared. A take has at most 2,048 frames |
| 3.2.1 text planning in front of the engine | Matches. The product code is unchanged since 3.2.1 |
| Requests, voices and progress of the product (`ExactSynthesizer`) | Match through the CLI, including refusals, and in six takes of the Mac app. Settings that 3.2.1 did not have are refused |

"Matches" means bit for bit against recordings made on one Mac (`applegpu_g18g`), the
[reference](#one-reference-for-every-chip) for every device. An iPhone 17 Pro has repeated them, and no other device has run it.
Both apps and the CLI run the exact path.

### Cost of the exact path on the Mac

Measured on December 28, 2026 on a Mac mini M6 with macOS 27.3.1, through the finished `vocello`, from the request to the
checked file. All three are optimized command line tools: signed 3.2.1, the first Metal 4 path, which the iPhone app
ran until December 30, and the exact path. Medians of eight warm takes for each engine and mode, in two rounds of opposite order.
Built-in / Design / Clone:

| | 3.2.1 | First Metal 4 path | Exact path |
| --- | --- | --- | --- |
| Warm RTF | 0.283 / 0.283 / 0.282 | 0.219 / 0.213 / 0.215 | 0.220 / 0.218 / 0.218 |
| First audio, ms | 148 / 202 / 164 | 146 / 134 / 159 | 112 / 112 / 121 |
| Peak footprint in a warm take, MiB | 2,323 / 2,616 / 2,831 | 309 / 294 / 288 | 174 / 188 / 178 |
| GPU energy per second of audio, J | 1.81 / 1.80 / 1.78 | 2.36 / 2.36 / 2.41 | 1.36 / 1.33 / 1.36 |
| CPU energy per second of audio, J | 0.78 / 0.80 / 0.80 | 0.01 / 0.01 / 0.02 | 0.04 / 0.04 / 0.04 |
| CPU time per second of audio, ms | 135 / 144 / 144 | 3 / 3 / 4 | 7 / 7 / 7 |

- Against 3.2.1 the exact path takes 22 to 23 percent less time and about a quarter less GPU energy, with a thirteenth to a
  sixteenth of its footprint. The first audio comes 24 to 45 percent sooner.
- Against the first Metal 4 path it takes up to 2 percent more time here, and up to 4 in an earlier run of the same day. It
  takes 42 to 44 percent less GPU energy and 36 to 44 percent less memory, and the first audio comes 16 to 24 percent sooner.
- **Correction.** Earlier tables gave the first path an RTF of 0.229 to 0.232, so the exact path looked 4 to 6 percent faster
  than it. They had measured a development build of the first path, which is not optimized.
- A Built-in Voice take of 40 seconds took 8.9 seconds instead of 12.1 and peaked at 240 MiB instead of 2,523.
- The energy comes from the counters of macOS: the GPU of the whole Mac, which takes 0.1 W at rest, and the CPU of the
  process. The memory chips are in neither. During a take the GPU drew 6.3 W for 3.2.1, 11 for
  the first path and 6.2 for the exact path.
- The footprint leaves out the mapped weights of both Metal engines. 3.2.1 holds its weights in memory. During a take
  the exact path locks about 2.0 GiB of the Mac's memory, almost all of it weights. 3.2.1 locks 2.0 to 2.4 GiB. So the saving
  in memory really in use is 0.1 to 0.4 GiB. The weights of the exact path are file pages, which macOS can drop without
  writing them out once they are unlocked.
- The caches need 2.2 MB for each second of audio. The engine by itself peaks at 303 MB in a reading of 93 seconds, and three
  seconds later 87 remain. Measure this with a limiter that gets an empty list at every step, as in the product. One growing
  list left 246 MB of old copies in the process.
- macOS keeps large arrays for the rest of the process after they are freed. The speaker weights of a Clone therefore go
  straight from the file into their GPU buffer, which saved about 50 MB.
- On December 27 the engine by itself had an RTF of 0.241 to 0.248 and peaks of 456 to 481 MB. Now it has 0.218 to 0.220 and 135 to
  144 MB. Each frame is one GPU submission, with two on the GPU at a time and the decoder beside them. The decoder's steps run
  in fewer kernels and read their filters from the mapped model file, except for 14.6 MB. The watermark keeps no weights, the
  caches grow one buffer at a time, each random draw is one kernel, and the states of recent voices are in memory that the
  system can take back.
- Little more speed is left. The Talker and the predictor take about 80 percent of the time, and reading their weights
  from memory limits both.
- The first take with a voice decodes its sample. On December 27 that took 69 ms for 2.5 seconds of voice and 1.5 seconds
  for 60. Later takes need less than 3 ms.
- 27 takes in a row in each mode, every ninth stopped early, gave the same samples, constant buffers and steady times.

### Cost of the exact path on an iPhone

Measured on December 30, 2026 on one iPhone 17 Pro with iOS 27.3.1 and the Speed models, inside the app, from the request to the
checked file. Both builds are optimized: the app before the change (`0e3c3677`, first Metal 4 path) and after it (`1000c27b`, exact
path with neural accelerators). Medians of ten warm takes for each engine and mode, in two rounds of opposite order. The phone was
unplugged, and cool before every take. Built-in / Design / Clone:

| | First Metal 4 path | Exact path |
| --- | --- | --- |
| Warm RTF | 0.441 / 0.445 / 0.447 | 0.416 / 0.406 / 0.407 |
| First audio, ms | 484 / 458 / 523 | 301 / 296 / 314 |
| First audio when the model has to load, s | 2.24 / 2.20 / 2.79 | 2.24 / 2.20 / 2.58 |
| Live playback can start, s | 1.41 / 1.39 / 1.46 | 0.57 / 0.80 / 0.81 |
| Peak footprint of a run, MiB | 369 / 367 / 247 | 188 / 211 / 211 |
| CPU time per second of audio, ms | 17 / 17 / 18 | 66 / 63 / 64 |

- All 60 counted takes of the exact path have the samples of signed 3.2.1.
- It takes 6 to 9 percent less time for a second of audio than the first path and peaks 15 to 49 percent lower.
- Twelve long takes in a row, 436 seconds of speech from a Built-in Voice, took 0.49 seconds of work for each second of audio in
  both runs. The first path took 0.59 and 0.56. In 4 of the 12 takes behind the 0.59 the phone had up to 2 GiB more memory locked than
  in the other run. Every run warmed the phone to the thermal state `fair` and no further. The last takes were the slowest, at 0.52 for the
  exact path and 0.60 to 0.65 for the first.
- In those runs the whole phone took 3.8 J from its battery for each second of audio, against 4.1 to 4.2 with the first path.
  That is 9 percent less, with the screen and the radio included. At rest, with the app in front, the phone draws 0.3 W. See
  [how it was read](ios-device-testing.md#battery-use-over-wi-fi). iOS gives no figure for the app alone, and the other modes
  were not measured.
- Its first audio needs 4 frames and that of the first path 7, which explains part of the gain. The playback row applies the start
  rule the app had then (`LivePreviewStartPolicy`) to the recorded arrival times. Nobody listened for it.
- Loading a model takes 2.0 seconds instead of 0.3. The first path needed that time during its first take, so the first audio
  comes no later.
- During a take the phone locks 1.6 to 1.7 GiB more memory than before it, and 1.5 to 1.6 with the first path.
- 3.2.1 was not measured with these requests. Its run of December 9 on an iPhone 17 Pro
  (`ios-memory-qualification-20261209-064756-c3414917`) had a warm RTF of 0.51 to 0.57 and peaks of 2,321 to 3,638 MiB, with other
  texts and iOS 27.2.1.

### Chips with and without neural accelerators

On December 27 the maintainer decided the order and the aim: use the neural accelerators on every device
that has them, and keep supporting older devices.

MLX used the accelerators from macOS and iOS 26.2 on GPU generation 17 or later, and on phones from
generation 18. So 3.2.1 itself gave different speech on different chips for the same request and seed. Ten Voice Design
requests showed how much: each kernel choice drew other codes from the first frame, and one text took 29.5 seconds with the
accelerators and 17.3 as an M3/M4.

| Device | 3.2.1 | Exact path |
| --- | --- | --- |
| Mac with an M5 or newer, macOS 26.2 or later | Accelerators | Accelerators, after the [start check](#one-reference-for-every-chip) |
| Mac with an M1 to M4, or an older macOS | Kernels of its own choice | Ordinary kernels with the arithmetic of the accelerators, and [portable maths functions](#maths-functions-of-older-gpus) if the GPU needs them, as M1 and M2 probably do. Not compared yet |
| iPhone 17 family and newer, iOS 26.2 or later | Accelerators | Accelerators, after the [start check](#one-reference-for-every-chip) |
| Older iPhones and iPads, or an older iOS | Kernels of its own choice | Ordinary kernels with the arithmetic of the accelerators, and [portable maths functions](#maths-functions-of-older-gpus) if the GPU needs them, as an A16 does. An iPhone 14 Pro gave 41 of 41 takes in all three modes. The A17 Pro and A18 are not compared yet |

Until December 28 the exact path followed 3.2.1 on the same kind of chip instead. The signed 3.2.1 CLI chose the kernels of
another chip on this Mac when `MLX_METAL_GPU_ARCH` named it, and the exact path repeated 365 of 365 readings with those
choices. That code is in Git at `ef9649d9`.

Apple's device list names the GPU of the A19 `applegpu_g18p`, which passes MLX's test. So 3.2.1 used its
accelerators, and no device has to choose between them and an exact match.

### One reference for every chip

On December 28 the maintainer made 3.2.1 with neural accelerators the reference for every supported device and asked to build
it into the engine of the Mac app and the CLI. The same request and seed are to give the same samples on all of them. On a chip
without accelerators the result now differs from what 3.2.1 gave on that chip.

The reference is signed 3.2.1 as on the M6 of this Mac (`applegpu_g18g`, macOS 26.2 or later, more than 10 GB of memory). The
kernel choices of an M5 Max gave the same samples in 15 of 15 requests. The longer decoding steps of iPhones and 8 GB Macs gave
the same length in 16 of 16 requests and the same samples in 5. In the others the difference lay about 60 dB below the signal. So
the reference also fixes the steps: 4 frames, then 8, or 4 for a Built-in Voice.

The samples also depend on the model version. An app on an 8 GB Mac prefers the smaller Speed models and other Macs the Quality
models, so compare takes of the same one.

**The arithmetic of the accelerators.** MLX reached them through one operation, `matmul2d` with relaxed precision.
Apple's header lets the hardware trade accuracy for speed there and names no rounding. A probe found the rule:

- An FP32 factor loses its low 13 bits. A BF16 factor stays whole.
- The sixteen products form four groups, (0 1)+(8 9), (2 3)+(10 11), (4 5)+(12 13) and (6 7)+(14 15). Each pair is an exact
  sum, rounded once to FP32, and so is the sum of its two pairs.
- The groups are added to the running sum one after the other.

The rule gave every bit of the accelerator for 115,343,360 random values in both formats. A few results differ only when every
product is below about 1e-33, which no recording has shown.

**In the engine.** `ExactKernelRules` holds the choices of the reference for every device. For each product that 3.2.1 made
on the accelerators there is a kernel in ordinary arithmetic that follows the rule: the FP32 and quantized products, the attention
of prompts and of the codec, and the joined upsamplings. The engine takes the accelerators where 3.2.1 did. When it starts,
they make 294,912 sums, and if one differs from the rule the engine leaves them alone. So another generation or a system update
cannot change the samples unnoticed. The size of a thread group decides the order of some sums, so it no longer comes from the
device. `QWENVOICE_NEURAL_ACCELERATORS=off` leaves them out in a debug run, and the telemetry records
which kernels made a take.

**Numbers below 2^-126.** The M6 keeps such FP32 numbers, as IEEE 754 says. The GPU of the iPhone 17 Pro takes them for zero, as
inputs and as results. A number that small matters only when a sum lies exactly between two results. FP16 weights make that common,
about one product in 2,000, and the gates of the watermark's recurrent layers close to below 2^-126. The first run on the iPhone
differed there in 2 of 171 readings, by 1 in 0.3 percent of their samples. `vocello_exact_recur` now holds its numbers times 2^64 and
rounds the smallest as the M6 does, so the behaviour of a GPU no longer matters there. It costs about 3 ms for a take of 20
seconds on this Mac.

**Evidence on this Mac.** With the accelerators switched off, the finished CLI gave all 196 signed recordings of this Mac,
72,504,557 samples, in every mode and ten languages. With them on, it gave the same. Both were repeated after the change of the
recurrent layers.

**Evidence on an iPhone 17 Pro**, iOS 27.3.1, December 30. The iPhone app did not run this path yet, so a private build of it did, with the
installed Speed models. It took 156 takes and the 15 segments of the long texts as single requests. All 171 had the samples of
signed 3.2.1, 49,356,480 samples, with the accelerators on and again with them switched off, and the two requests that 3.2.1
refused were refused. The engine recorded which kernels made each take. Of 27 maths functions over all 2^32 FP32 inputs, only
`fast::tanh` differs apart from the rule above, and no exact kernel uses it.

**Cost on the ordinary cores of this Mac**, through the finished CLI with the accelerators on and off. Medians of eight warm takes
for each mode, in two rounds of opposite order. Built-in / Design / Clone:

| | 3.2.1 | Exact path with accelerators | Exact path without |
| --- | --- | --- | --- |
| Warm RTF | 0.285 / 0.283 / 0.282 | 0.221 / 0.217 / 0.218 | 0.228 / 0.224 / 0.227 |
| First audio, ms | 151 / 203 / 160 | 113 / 113 / 122 | 154 / 150 / 175 |
| Peak footprint in a warm take, MiB | 2,310 / 2,575 / 2,851 | 175 / 183 / 178 | 165 / 174 / 166 |
| Rise of the locked memory of the whole Mac, MiB | 2,098 / 2,406 / 2,443 | 2,015 / 2,019 / 2,047 | 1,997 / 2,004 / 2,033 |
| GPU energy per second of audio, J | 1.88 / 1.85 / 1.84 | 1.41 / 1.37 / 1.39 | 1.54 / 1.51 / 1.57 |

- Without the accelerators a take needs 3 to 4 percent more time and 10 to 13 percent more GPU energy, and the first audio comes
  37 to 53 ms later. Against 3.2.1 with them it still takes 19 to 21 percent less time and 15 to 18 percent less GPU energy.
- The locked memory comes from a second measurement of the same day, with the same CLI and requests and four warm takes of 3.2.1.
  It repeated the rest: 2 to 4 percent more time, 37 to 53 ms, 10 to 15 percent more GPU energy and 10 to 12 MiB less footprint
  without the accelerators. All 64 takes had the samples of signed 3.2.1. The GPU energy of all three engines was 7 to 10 percent
  lower than in the table, so compare energy only within one run.
- Longer prompts cost more. A text of 40 seconds starts 132 ms later, and with a voice sample of 119 seconds the prompt takes 2.3
  seconds instead of 0.4.
- The kernels that 3.2.1 chose for older chips had taken 1 to 6 percent more time than the accelerators on this Mac. So the one
  reference hardly changes the total time of those chips. Their first audio comes later.
- An older chip is slower in all of its work, so only the proportions can carry over. None has been measured.

**Compilers of older GPUs.** An M6 accepts Metal code that the compilers for M1 and M2 refuse. They refused the first version of
the quantized products, because it had BF16 vectors in a structure in threadgroup memory. Apple's offline translator showed this. A
package test now compiles every kernel of the base library for M1 to M4 and for iPhones before the A19. The translator cannot judge the kernels that use the
accelerators, because it refuses them even for the M6, which runs them.

#### Maths functions of older GPUs

On December 30 the maintainer had a private build of the iPhone app tested on a rented iPhone 14 Pro (A16, `applegpu_g15p`, iOS 27.0),
which Vocello does not support. All 16 takes finished, and **none had the samples of 3.2.1**. All 16 had another length too, so the voice
codes differ early. A second run repeated 251 recorded dispatches of the M6 there, each with the inputs of the M6, 118 single operations
on random numbers and 33 maths functions on every FP32 number. The M6 repeats all of them.

- **The cause is the maths functions.** `exp`, `exp2`, `sin`, `cos`, `log`, `tanh` and `pow` give other last bits on the A16, in the
  fast and the precise form. On ordinary numbers 24 to 93 percent of the results of `exp`, `exp2`, `pow`, `sin` and `cos` differ, 14 to 49
  percent of the logarithms of positive ones, and 3 percent for the precise `tanh`.
- **It explains every kernel.** 72 of 90 kernels gave the bits of the M6 in every recorded use. The 18 others all call one of these functions:
  the rotary tables, the attention (`exp`), the FP32 gates, the snake activation, the recurrent gates, the Fourier transform and the logarithm.
  The convolutions match and only the sine after them differs.
- **The rest is the same.** FP32 and BF16 sums, products, quotients and fused products, conversions, precise roots, `simd_sum`, the
  quantized products and the matrix products match. Like the A19 Pro, the A16 takes numbers below 2^-126 for zero. A joined BF16 product and sum
  rounds differently, which no recorded kernel showed.
- **Hidden cases.** The BF16 vector attention, the BF16 gates and the draw also call `exp`. Rounding hid the difference in the recorded uses.
- **Other chips.** Apple's compiler builds for A14, A15, A16, M1 and M2 with one design (`agx2`), and for A17 Pro, M3 and later with another
  (`agx3`), to which the A19 Pro and the M6 belong. So M1 and M2 probably need the same as the A16. No M1 to M5, A17 Pro or A18 has run it.

**Portable maths functions.** `ExactMaths.h` computes these functions with sums, products and whole numbers, which every GPU computes in the
same way, and gives the bits of the M6. The rules come from the results of the M6, for every input:

- `exp2` splits off the whole part and reads 23 bits of the rest from one curve. The fast `exp` is `exp2` of one rounded product. The precise
  one adds what that product lost.
- `sin` and `cos` count quarter turns with three constants, then multiply the rest by a second curve.
- `log2` is a third curve, cut instead of rounded, `log` is `log2` times ln 2, and `pow` is `exp2` of a product with `log2`.
  Between 0.953125 and 1.0625 `log` is a polynomial of the distance to 1.
- `tanh` from 1.25 to 8.32 is made of the precise `exp` and the GPU's quick reciprocal, the fourth curve. Outside, it is a polynomial or 1.
- A curve is a cubic for each of 32 or 128 segments in 32-bit whole numbers, with a list of the values that it misses. The four have
  116,563 of these and add 2.6 MB to the shader library.

They agree with the M6's own functions for all 2^32 inputs, except that results below 2^-126 are zero and angles from 2^21 on go to the GPU's own function.
`testPortableMathsFunctionsGiveEveryBitOfTheReference` compares them and has the sums that every other GPU must give.

**Which GPU uses them.** When the engine starts, a check compares ten of the GPU's own functions and its fast division with the portable ones, 1,048,576 inputs each. It takes
about 3 ms on this Mac. If all agree, the GPU keeps its own functions and its accelerators, so it loses no speed. If one differs, every kernel takes the portable
functions, and the engine leaves accelerators alone, because their kernels have only the GPU's own. `QWENVOICE_GPU_MATHS=off` does the same in
a debug run, and the note `metal4PortableMaths` records it.

**Evidence on this Mac**, December 30, through the finished CLI: with the portable functions and without accelerators all 196 signed recordings had the samples of 3.2.1,
72,504,557 samples, in every mode and ten languages. With nothing set they had them too. Study `r400-10-maths-dec30-01`, with the
tools that made the tables.

**What the A16 then showed.** A third run on December 30 (iPhone 14 Pro, iOS 27.0) had these functions, which its start check chose by itself.
**Still 0 of 16 takes had the samples of 3.2.1.** The functions gave the bits of the M6 for all 2^32 inputs, except `log` close to 1, which was
still the GPU's own. For `tanh` up to 1.25 the GPU's own function agrees too. Of the 251 recorded dispatches 243 matched. Seven of the others were the FP32
vector attention and one was the logarithm. So the maths functions were a cause, but not the only one.

**Fast math.** MLX ships four files with fast math: vector attention, layer norm, rotary step and RMS norm. There each compiler may choose the order of a sum,
which product and sum share one rounding, and how to divide. Rounding to BF16 hides most of these differences in a recorded dispatch, but a
take meets one within a few frames. The engine now has these kernels in strict math, with the order that the M6 uses written out
(`ExactVectorAttention.h`, `ExactLayerNorm.h`, `ExactRotary.h`):

- **Quotients** are the first number times the quick reciprocal of the second, the same curve as in `tanh`.
- **Vector attention** adds the products of query and key in order, each with one rounding, and multiplies by the scale once for each thread.
- **Layer norm** adds each group of eight values from the last to the first.
- **The rotary step** rounds one product by itself and joins the other one with the sum.
- **RMS norm** needed only strict math, because its order is the one of the source.

`testStrictKernelsGiveTheDigitsOfFastMath` compares all of them with MLX's own files on this Mac, also with the BF16 inputs of the engine. Both
sides write FP32, where nothing hides a digit. It keeps a digest of every result, which any other GPU has to give too. The norms and the
rotary step accept only widths that are powers of two, because there the division by the width is exact.

With the strict kernels the finished CLI gave all 196 signed recordings again on December 30, 72,504,557 samples, forced to use the portable
functions and also with nothing set (`r400-10-strict-dec30-01`).

**The A16 confirmed it.** A fourth run on December 31, with the kernels of `16eca5a9`, gave **16 of 16 takes** of signed 3.2.1, 5,239,680 samples.
Every code and every row of the Talker's cache matched the M6. So did all 12 maths functions for every FP32 input, 29 of 29 cases of the strict
kernels and 251 of 251 dispatches. MLX's own fast math, compiled on that phone, gave the digits of the M6 in only 8 of the 29 cases. The takes are Built-in Voices in ten
languages. The phone needed about 1.45 seconds of work for each second of speech. Evidence for all four runs: `r400-10-farm-dec30-01`.

**The other modes followed.** A fifth run that day gave **25 of 25 takes**, 10,549,920 samples: 13 with Voice Design, 10 with Voice Cloning and a long
text with a Built-in Voice. All traces were clean, so the voice analysis, which computes logarithms and a Fourier transform, also gives the reference there.
The Voice Cloning takes are new recordings of signed 3.2.1. Their voices are Vocello's own speech, because the older recordings use clips from public
speech datasets, which should not go to a rented phone. The segments of the long texts were sent one by one. Evidence: `r400-10-modes-dec31-01`.

The same app then ran on a rented iPhone 18 Pro (`applegpu_g19p`, iOS 27.0), a supported phone with a newer GPU than any compared before. It gave the same
**25 of 25 takes** without a change.

What remains is to **test the other devices**: a real M1 or M2 first, then an M3 or M4, an M5 and an iPhone 15 Pro or 16. On a Mac the CLI
and the signed recordings are enough. On January 1 the maintainer decided that 4.0 for the Mac does not wait for these.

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
- **Codes and rounded audio can hide a wrong kernel.** All voice codes agreed while eight layers of the speech
  encoder ran another kernel than 3.2.1 on chips without accelerators. Where a stage ends in whole numbers,
  compare the FP32 values before them with a recording too.
- **Check the inputs first.** Several apparent mismatches came from a curly apostrophe that the 3.2.1
  app had already replaced.
- **Recorded steps in BF16 prove little about another GPU.** An A16 matched 243 of 251 dispatches and no take. Compare a kernel in FP32, and
  let a take run.
- **Fast math belongs to one compiler.** Write the order out before another GPU runs the kernel.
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

All six steps are done for every mode. GPUs without neural accelerators have kernels that give the bits of those accelerators.

The exact path stayed out of the Mac app and the CLI until Phase 3 passed on the Mac, and out of the iPhone app until
it passed on an iPhone. The first Metal 4 path stays in the package, but no product runs it. The risk list in
`config/backend-risk-spine.json` still names its files and tests, and moves to the exact path when it is removed.

**Done when** each family matches every saved value on this Mac, on Metal, for each kernel it uses.

### Phase 3. Run the engine freely

1. Match all codes from the same request and seed, with nothing replayed.
2. Match final PCM on the existing 24-request comparison, including refusals.
3. Extend to all four paths and ten languages, then long-form joins.

**Done when** `compare-release` reports identical samples and outcomes. It does on this Mac, last on `33c82646`. 3.2.1 stays
public until the maintainer approves the release of 4.0. On December 31 they asked for the Mac app and the CLI first.

### Phase 4. Measure the cost, then decide

Measure the exact engine against the first Metal 4 path and 3.2.1 on the same requests: first
audio, RTF, footprint and energy.

| Result | Recommendation |
| --- | --- |
| Exact and faster than 3.2.1 | Ship the exact path |
| Exact but no faster | Ship it for memory and CPU savings, if you accept that trade |
| One component cannot match | Decide whether to accept it with a stated tolerance and a quality screen |
| Most components cannot match | Return to MLX and bring its memory use down, or drop the exact-sample goal |

The Mac passed on December 28. On December 30 the iPhone 17 Pro, whose GPU is `applegpu_g18p`, gave the samples of
3.2.1 with less time and memory than the first Metal 4 path needs. 3.2.1 has not been measured on it with the same
requests. Older GPUs and OS versions before 26.2 have kernels of their own for the
[one reference](#one-reference-for-every-chip), so state results per device class until each has been tested.

## Checkpoints that stop the work

- The largest risk, the accelerator kernel, is settled on this Mac and on an iPhone 17 Pro.
- If three attempts on one family produce no new matches, record it in the map and move on.
- No study may stop at one differing value or add a dated section to the comparison record.

## Decisions for the maintainer

| Decision | Recommendation | Needed before |
| --- | --- | --- |
| Remove Codex and Antigravity files | Done on December 26, 2026 | Phase 0, step 9 |
| Lift the BF16, Philox and FP16-cache decisions for parity work | Done on December 26, 2026, behind an internal path that is off by default | Phase 2 |
| Accept a sample-exact match to 3.2.1 in place of an RF-57 quality screen | Accepted on December 28, 2026 for the Mac app and the CLI, only for exact matches. The iPhone app had matched as well when the maintainer asked to switch it on December 30 | Connecting the exact path to the product |
| Switch the product to the exact path | Decided on December 28, 2026: 4.0 is to ship it, as fast, light and stable as it can be without changing a sample. The Mac app and the CLI run it since that day, and the iPhone app since December 30 | Phase 4 |
| Which 3.2.1 is the reference, since it differs between chips | Decided on December 28, 2026: 3.2.1 with neural accelerators, for every device, built into the engine of both apps and the CLI. With its accelerators off, this Mac needs 3 to 4 percent more time for a take. | [One reference for every chip](#one-reference-for-every-chip) |
| Free disk space from the 115 GiB of private studies | Done on December 26, 2026. 17.65 GiB of large model and audio files removed, results kept | Phase 1 |
