# Vocello Metal 4 Core (`VocelloMetal4Core`)

`VocelloMetal4Core` is Vocello's first-party, zero-dependency Swift 6 and Metal 4 inference engine for **Qwen3-TTS 12 Hz** on Apple Silicon (`macOS 26+` and `iOS 26+`, introduced for Vocello 4.0). It replaces the third-party MLX and C++ inference stack across Mac, the `vocello` command line, and iPhone/iPad while loading the exact same `PowerBeef02/*-hybrid-attn` safetensors checkpoints installed by Vocello 3.1 and 3.2.x.

The package holds two complete engines with the same interface. `ExactSynthesizer` runs MLX's own kernels, compiled ahead of time, and gives the samples of 3.2.1 on a Mac with neural accelerators. On a GPU without them it follows their arithmetic in ordinary kernels, which so far an M6 and an A19 Pro with their accelerators switched off have confirmed. Where the GPU's own `exp`, `sin` and similar functions give other last bits, as on an A16, it uses [portable ones](../../docs/reference/claude-takeover-plan.md#maths-functions-of-older-gpus), which so far only the M6 has confirmed. Both apps and the CLI use this engine (see [Exact 3.2.1 kernels](#exact-321-kernels)). `Metal4Qwen3Synthesizer`, the first Metal 4 engine, runs in no product any more and is described next.

## Subsystems of the first engine

All five neural runtime stages execute directly on Metal 4 with IEEE-safe floating-point math and zero external Swift packages:

1. **28-layer hybrid Q8/Q4 Talker (`Metal4TalkerEngine`, `Metal4TalkerBatchSession`, `Metal4Qwen3PromptAssembler`).** Executes mixed-precision 8-bit attention projections (`self_attn`, `text_embedding`) and 4-bit MLP projections with fused RoPE, pre-allocated KV cache arenas, optional sliding-window KV bounds, deterministic per-row GPU Philox4x32-10 top-k/top-p sampling, and `B = 1..4` batched autoregressive decode. Production uses one slot on every device. Wider batches remain available for package tests.
2. **5-layer, 15-pass Code Predictor (`Metal4TalkerEngine`, `Metal4TalkerBatchSession`).** Completes the remaining 15 residual acoustic codebooks per 12 Hz frame inside the Talker's unified Metal 4 command submission.
3. **12 Hz streaming Mimi speech codec (`Metal4MimiEncoder`, `Metal4MimiDecoder`).** Encodes reference clone audio into discrete 16-codebook tokens and streams 24 kHz mono PCM using the decoder’s incremental state.
4. **ECAPA-TDNN speaker encoder (`Metal4SpeakerMelFrontend`, `Metal4SpeakerEncoder`).** Computes the official Qwen magnitude-mel frontend and speaker-identity embedding (`x_vector`) for both transcript-backed ICL and audio-only (`xVectorOnly`) Voice Cloning.
5. **AudioSeal watermark generator (`Metal4AudioSealGenerator`).** Embeds the 24 kHz, 320-sample-aligned fixed `0x56C0` AI provenance watermark at take publication using a bounded 10-slot GPU scratch-buffer pool with zero per-window heap churn.

`Metal4Qwen3Synthesizer` composes these stages behind a typed streaming synthesis session consumed by `QwenVoiceCore`'s `Metal4SpeechEngineActor` and `Metal4GenerationBridge`.

## Memory, residency, and shaders

- **Weight mappings.** `MappedSafetensors` opens read-only `MAP_SHARED` mappings and wraps
  them with `MTLDevice.makeBuffer(bytesNoCopy:)`. Residency sets track GPU use. Compare clean
  file-backed pages, kernel process footprint and observed Metal allocations separately.
- **Mimi decoder of the first engine.** It can use `Metal4MimiDerivedWeightsCache` v2, which combines
  prepacked FP16 matrices with FP32 auxiliary tensors in a purgeable, backup-excluded file.
  Source artifacts stay unchanged. The package's standalone initializer defaults to FP32.
  The exact engine writes no such file.
  See the [codec guide](../../docs/reference/mimi-codec-guide.md).
- **Reclaim and reuse.** A soft trim clears transient caches. Hibernation detaches GPU residency
  while preserving reusable mappings and metadata. On a normal idle timeout the host unloads
  on macOS to free the desktop lease and hibernates on iOS. See the
  [memory policy](../../docs/ARCHITECTURE.md#45-memory-policy) for pressure and failure handling.
- **Ahead-of-time Metal 4 shaders (`VocelloMetal4Shaders.bundle/default.metallib`).** All `.metal` kernels under `Sources/VocelloMetal4Core/Shaders/` compile ahead of time into the `VocelloMetal4Shaders` bundle target in `project.yml`. Shipping macOS, CLI, and iOS binaries load `default.metallib` directly with zero runtime shader source compilation and zero bundled `.metal` sources on iOS (App Store Guideline 2.5.19). Standalone package tests compile the shader directory on demand for standalone package development only.

## Exact 3.2.1 kernels

MLX picks a kernel from the row count, matrix shape, GPU generation and system version, and each
kernel rounds differently. `ExactKernelRules` holds its choices on a GPU with neural accelerators, the
[one reference](../../docs/reference/claude-takeover-plan.md#one-reference-for-every-chip) for every device.
`ExactKernelLibrary` loads the kernels and `ExactTalker` runs the 28 layers with BF16 activations and cache. `ExactPredictor` runs
all passes of a frame and `ExactSampler` draws the codes. `ExactPrompt` builds the prompt of any mode
from tokens and the voice, and `ExactGenerator` runs the whole loop from a seed until the end token.
`ExactMimiDecoder` turns the codes into 24 kHz samples in FP32, `ExactSpeech` runs both together for a
streamed take, and `ExactAudioSeal` adds the watermark to the finished reading. For a new Clone voice,
`ExactSpeakerEncoder` and `ExactMimiEncoder` turn its sample into the speaker values and voice codes.
`ExactSynthesizer` puts all of this behind the interface of `Metal4Qwen3Synthesizer`. Both apps and the CLI
load it and contain both shader bundles.

- `ExactKernels/Upstream/` holds MLX's own MIT-licensed kernel sources from the mlx-swift revision
  that 3.2.1 pinned, with their licence. `expm1f.h` (BSD) and `cexpf.h` (Apache-2.0) carry the notices of other
  authors, which the product attributions repeat. The files are never edited. `scripts/vendor_mlx_kernels.py
  --check` proves it.
- `ExactKernels/Base/` instantiates the kernels the model uses, plus Vocello's own joined steps, for
  26.0 (`VocelloExactShaders`). `ExactKernels/Accelerator/` holds the neural accelerator kernels
  (`VocelloExactAcceleratorShaders`), built for 26.2 because an older target changes their rounding.
- **Without the accelerators.** `ExactAddition.h` has the rule by which they add, measured on an M6: the bits of a factor
  that count, and the order and rounding of the sums. `ExactProducts.metal` (FP32 and quantized products),
  `ExactAttention.metal` and `ExactUpsampling.metal` follow it in ordinary arithmetic. The tests compare each of them with
  the accelerators bit for bit.
- **The start check.** Apple promises no rounding for the accelerators. When `ExactKernelLibrary` opens, they make 294,912
  sums, and each is compared with the rule (`ExactCheckAccelerator.metal`). If one differs, or this GPU cannot build or
  finish the check, the engine takes the ordinary kernels. The check has a queue of its own, because a queue that failed once
  takes no more work. `Metal4Runtime.allowsNeuralAccelerators` leaves the accelerators out for a comparison.
- **Maths functions.** Metal leaves the last bits of `exp`, `exp2`, `log`, `sin`, `cos`, `tanh` and `pow` to each GPU. `ExactMaths.h` computes
  them with the bits of the M6 in arithmetic that all GPUs share. It renames the calls in MLX's files, so include it after `utils.h` and
  before the others. `ExactMathsTables.h` is generated. A first check (`ExactCheckMaths.metal`) compares the GPU's own functions with these when `ExactKernelLibrary`
  opens. If one result differs, all kernels take the portable functions, and the accelerators stay out. `Metal4Runtime.allowsGPUMaths` does the same for a comparison.
- **Fast math.** MLX compiled its norms, rotary step and vector attention with fast math, where each compiler picks the order of a sum and the way to
  divide. `ExactVectorAttention.h`, `ExactLayerNorm.h` and `ExactRotary.h` are MLX's kernels in strict math with the order of the M6 written out, and only
  the variants that the engine runs. `exact_quotient` is the division. Of `Base` only `ExactSearch.metal` keeps the fast pragma, because it compares and calculates nothing.
- **Compilers of older GPUs.** An M6 accepts code that the compilers for M1 and M2 refuse, such as a structure with BF16
  vectors in threadgroup memory. `testCompilersOfOlderGPUsAcceptEveryKernel` compiles `Base` for M1 to M4 and for
  iPhones before the A19 with Apple's `metal-tt` and asks for as many threads in a group as the test's GPU allows. It runs nothing there.
- **Group sizes.** For long rows MLX takes the largest group that the GPU allows, and in a sum the size decides the order.
  The port has the sizes of the reference, up to 1,024 threads. The more registers a kernel uses, the fewer threads an M1 or
  M2 allows by itself, while an M6 always allows 1,024. So `ExactKernelLibrary.pipeline` asks for the threads that a kernel
  needs, 256 unless the call says more, and a larger group fails on every GPU.
- **Long prompts.** `ExactTalker` sends a prompt of more than 128 rows in several submissions, each with a part of the layers.
  The system stops GPU work that runs too long, and an older GPU is slower than the M6. Between two of them a cancelled take ends.
- Both bundles need safe math with fast FP32 functions. A joined kernel must keep every rounding of
  MLX's separate operations, in BF16 and in FP32, and the order of their additions. The norms, the rotary
  step and the vector attention stay separate.
- `ExactJoined.swift` runs the decoder's convolutions and upsamplings and the watermark's upsamplings in such kernels
  (`ExactDecoder.metal`, `ExactUpsampling.metal`, `ExactDecoderAccelerator.metal`). They also add the bias and the signal and compute the
  activation that the next layer reads. They take the filters in the order of the model file, so the decoder copies
  only the four filters that are too slow to read there, 14.6 MB.
- `vocello_exact_sample` makes a whole random draw, for which MLX needed ten kernels. It keeps the first of equal scores
  and adds in the order of MLX's sum and running sum. The tests hold MLX's own steps and compare the two.
- MLX computed the prompt's rotary phase on the accelerators too, in TF32, which keeps 11 significant
  bits. One-row steps used full FP32. `ExactKernelRules.phaseFactorMask` keeps that difference.
- `ExactRandomState` splits one Threefry key for each draw, first the Talker's and then the
  predictor's. The predictor's draw was a compiled MLX kernel whose constants kept seven digits, so
  it divides by 4,294,967,040. The Talker's draw divides by 2^32.
- `ExactSynthesizer` refuses what the port does not reproduce, such as top-p, min-p, greedy draws or a decoder window. It
  never approximates. It does not compute the entropies and end probabilities that the first engine reports.
- The number of frames in a decoding step selects the kernels too, so `ExactMimiDecoder` must run the
  steps of the reference (`referenceSteps`, `takeSteps`). The voice codes take 25 frames at a time. A take starts with 4 on
  every device, then takes twice as many, or the same number for a Built-in Voice. Takes of `vocello bench` name no
  interval and start with 5. 3.2.1 started with 7 on an iPhone, iPad or Mac with up to 10 GB of memory, which gives
  slightly other samples.
- MLX's attention with a mask binds the most arguments, 16. Metal does not check a binding past the end of the
  argument table, and it overwrites other memory, so `ExactKernelLibrary` refuses a runtime with fewer places.
- `ExactAudioSeal` takes samples that were already rounded to 16 bits, because 3.2.1
  read them back from its file, and uses the windows of 3.2.1: 64 frames with 8 more on each side.
  The recurrent layers run over the whole reading, one row at a time (`vocello_exact_recur`). They hold their numbers
  times 2^64, because the GPU of an iPhone 17 Pro takes FP32 numbers below 2^-126 for zero and an M6 keeps them. The gates
  close that far, and then such a number can decide how a sum rounds. 3.2.1 widened the FP16 weights to FP32. Here most
  copies last for one half of the network, and the weights for the row before stay in FP16, because in FP32 they do not
  fit the cache of the GPU. Nothing but the mapped file stays between two readings.
- `ExactPrompt` has three layouts. A Clone with a transcript puts the text before the voice codes. Built-in
  Voice and Voice Design read the whole script before they speak. A Clone without a transcript gets one
  token of the script for each frame, and its sample is not trimmed. A segment of a long text does the same in Built-in
  Voice and Voice Design, and a Voice Design segment without a delivery gets the Neutral preset's instruction.
- Both encoders take a 24 kHz sample of 1,280 samples to 2 minutes, the limits of 3.2.1: a shorter one failed there, and
  its preparation cut off the rest of a longer one. The whole length selects the kernels. Below 0.7 seconds the
  attention takes MLX's vector kernel and the sums its small one. The mel
  product splits below 2.8 seconds, the transformer's last product stops splitting at 41 and the softmax changes at 43.7. 3.2.1 made query, key and value of the speech encoder in one product, so
  their kernel follows from 1,536 outputs, although the file holds three matrices of 512. `ExactMimiEncoder`
  runs its convolutions in parts of 3.84 seconds with the kernels of the whole, which needs less memory.
  In memory they keep 48 MB of FP32 speaker weights and 54 MB of reordered filters. The speaker weights go straight
  from the file into their buffer, because macOS keeps large arrays for the process after they are freed.
- Swift leaves a buffer in the surrounding autorelease pool when `contents()` is called. Every part that reads or fills
  temporary buffers therefore has a pool of its own, or a long reading would keep them all.
- The Talker's and the decoder's caches grow by 128 rows, one buffer at a time (`ExactKeyValueCache`), so the old and the
  new cache are never there together. Their residency set stays attached. A set that is detached while the GPU works for
  the other part keeps its buffers until that work ends.
- `ExactMimiDecoder.start(voice:)` begins a Clone. Like 3.2.1 it keeps the state after a voice sample, for four voices
  and 96 MiB on a Mac and one voice and 48 MiB on an iPhone. The next take of that voice does not decode the sample
  again. Between takes this memory is volatile. It does not count for the process, and the system can take it back, after
  which the sample is decoded again. `trim()` gives it back at once.
- Without streaming, 3.2.1 decoded a take when all its codes were ready: the voice codes and the take as one list, 25
  frames at a time from the start of the voice. Use `ExactMimiDecoder.decodeWhole`, without voice codes for a Clone that has
  no transcript. The same codes then give slightly other samples than a streamed take, as in 3.2.1. Only the CLI did this,
  for `--no-stream` and for `vocello batch` without `--long-form`. The apps always stream.
- `ExactGenerator` gives the GPU a frame as one submission and keeps two there, so the GPU does not wait for the CPU
  between frames. The CPU supplies the random bits and the text beforehand, and the GPU itself hands the drawn code
  and the next input on. When the speech ends, the frame after it was made for nothing and is dropped.
- The Talker's submissions form a chain (`Metal4Runtime.makeChain`), and a fence keeps their order. The decoder has no
  chain: it refuses a step until the one before it has finished. A decoding step can overlap the frames on the GPU, so
  neither may touch memory that the other writes.
- `ExactSpeech` gives the first decoding step the GPU alone, because the first sound is due. Every later step runs beside
  the next frames. After an error or a cancellation it waits until the GPU is idle. After a GPU timeout it does not wait
  again, because the runtime then refuses all work.
- Codes that the decoder refuses leave its state unchanged. After any other error start again with `reset`, as a cache that
  could not grow is empty. An error in `start(voice:)` or `decodeWhole` resets it. After a GPU failure the runtime refuses
  all work, so a new runtime and decoder are needed.

## Build hygiene and concurrency

`Package.swift` enforces Swift 6.2 tools with strict memory safety (`strictMemorySafety()`), warnings-as-errors (`treatAllWarnings(as: .error)`), `MemberImportVisibility`, `NonisolatedNonsendingByDefault`, and `InferIsolatedConformances` on both `VocelloMetal4Core` and `VocelloMetal4CoreTests`. Under Swift 6.3, which only the CodeQL scan uses, `StrictMemorySafety` stays a warning in the library. In the product, `Metal4SpeechEngineActor` (`Sources/QwenVoiceCore/Metal4SpeechEngineActor.swift`) binds a dedicated `DispatchSerialQueue` executor so synchronous GPU waits never run on `MainActor` or Swift's cooperative thread pool.

## Verification

Run the standalone Metal 4 kernel and subsystem XCTest suite or the workspace deterministic test lane from the repository root:

```sh
scripts/dev.sh test --metal
scripts/dev.sh test --metal --only MimiCodecMetal4Tests
scripts/dev.sh test --all
```

`--metal` selects synthetic SwiftPM tests and skips the installed-weight cases and Phase 0
microbenchmark. `--all` runs the separate Mac test lane, including Qwen3 facade tests.
Use the [testing runbook](../../docs/reference/testing-runbook.md#metal-4-package-tests)
for prerequisites and evidence boundaries.
