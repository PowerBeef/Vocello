<div align="center">

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/hero-narrow.svg">
  <img src="docs/readme/hero.svg" width="100%" alt="Vocello: private text to speech for your Mac and iPhone. Pick, describe or clone a voice, and Vocello speaks your script in seconds, right on your Apple Silicon. Three modes: Built-in Voice, Voice Design and Voice Cloning.">
</picture>

<br><br>

<a href="https://github.com/PowerBeef/Vocello/releases/download/v3.2.1/Vocello-macos26.dmg"><img src="docs/readme/download-mac.svg" height="56" alt="Download Vocello 3.2.1 for macOS 26 or newer"></a>&nbsp;&nbsp;<a href="https://github.com/PowerBeef/Vocello/releases/download/v3.2.1/Vocello-macos26-cli.pkg"><img src="docs/readme/install-cli.svg" height="56" alt="Install the vocello 3.2.1 command line for macOS 26 or newer"></a>&nbsp;&nbsp;<a href="https://apps.apple.com/app/vocello/id6794692745"><img src="docs/readme/download-iphone.svg" height="56" alt="Download Vocello 3.2.1 for iPhone on the App Store"></a>

<br>

**[What it does](#what-it-does)** · **[How it performs](#how-it-performs)** · **[Install](#install-and-requirements)** · **[Under the hood](#under-the-hood)** · **[What's next](#whats-next-for-vocello)**

</div>

## What is Vocello

Vocello is a voice studio for your Mac and iPhone. Write a script, choose a voice, and Vocello speaks it with [Qwen3-TTS](https://github.com/QwenLM/Qwen3-TTS), an open text-to-speech model, running on your own Apple Silicon.

There is no account, no credits and no cloud. Your scripts, recordings, voices and takes stay on your device unless you export them.

<img src="docs/screenshots/vocello-custom-voice.png" width="100%" alt="The Vocello Studio on a Mac: a script in the editor, the Aiden voice with a Calm delivery in English, and a Built-in Voice take playing in the inline player.">

## What it does

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/modes-narrow.svg">
  <img src="docs/readme/modes.svg" width="100%" alt="Three ways to make a voice. Built-in Voice: nine natural voices in ten languages, in the delivery you ask for. Voice Design: describe a voice in plain words and keep the ones you like. Voice Cloning: a new voice from a short clip of a voice you own or have permission to use.">
</picture>

- **Built-in Voice.** Nine voices in ten languages, with a delivery preset (calm, whisper, happy and more) or a few words of your own about how it should sound.
- **Voice Design.** Describe a voice, such as "a warm, clear narrator with a gentle British accent", hear it, and save the ones you like.
- **Voice Cloning.** Record or import a short clip of a voice you own or have permission to use. Voice Cloning follows the reference voice, so the clip sets its character, and asks once to confirm permission (also manageable in Settings).

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/features-narrow.svg">
  <img src="docs/readme/features.svg" width="100%" alt="Made for real projects: long scripts that play while they generate, ten languages detected from your script, saved voices, a searchable History kept on your device, every take marked as AI-generated with an inaudible AudioSeal watermark, no account or cloud, a command line with JSON output and an MCP server for AI agents, and signed, self-installing updates.">
</picture>

Vocello speaks Chinese, English, Japanese, Korean, German, French, Russian, Portuguese, Spanish and Italian, and its interface comes in ten languages too, set apart from the speech language. Paste a whole chapter and it plans the script into segments that play one after another while the rest generates, then joins them into one file.

<table>
<tr>
<td width="50%"><img src="docs/screenshots/vocello-delivery-presets.png" alt="The delivery menu of Built-in Voice: distinct deliveries (Neutral, Sad, Calm, Whisper), directional hints (Happy, Angry, Fearful, Surprised) and Custom."></td>
<td width="50%"><img src="docs/screenshots/vocello-voice-design.png" alt="Voice Design in the Studio, with the description A warm, clear narrator ready to generate."></td>
</tr>
<tr>
<td><img src="docs/screenshots/vocello-voice-cloning.png" alt="Voice Cloning in the Studio, with a saved Studio narrator voice and the reminder to use permitted clips only."></td>
<td><img src="docs/screenshots/vocello-history.png" alt="History, filtered by mode, listing Built-in Voice and Voice Design takes with their voice, date and length."></td>
</tr>
</table>

## How it performs

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/performance-narrow.svg">
  <img src="docs/readme/performance.svg" width="100%" alt="Vocello 3.2 on a Mac mini M6 with 16 GB: about 18 seconds to make one minute of speech, 0.2 to 0.4 seconds until the first audio is ready, and 2.4 to 4.2 GB of peak memory while it speaks.">
</picture>

Once its model is loaded, Vocello makes speech about three times faster than you can listen to it, in every mode and at every script length, and a long script starts playing while the rest is still being made.

<!-- rtf-chart:start (generated by scripts/generate_readme_charts.py) -->
<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/rtf-by-mode-narrow.svg">
  <img src="docs/readme/rtf-by-mode.svg" width="100%" alt="Bar chart: warm real-time factor of the Vocello 3.2 models by script length, lower is faster: Built-in Voice 0.29 to 0.35, Voice Design 0.29 to 0.34, Voice Cloning 0.29 to 0.42. Every bar sits below the real-time line at 1.0.">
</picture>
<!-- rtf-chart:end -->

The real-time factor is the time it takes to generate one second of audio: at 0.30, a ten-second line takes three seconds. Each bar is the median of the warm takes in the latest benchmark records of the released build, on the benchmark Mac mini M6 (16 GB). The images in this section are regenerated from those records, so the numbers cannot drift from the evidence. → [Benchmark history](benchmarks/HISTORY.md) · [How it is measured](docs/reference/telemetry-and-benchmarking.md)

## Install and requirements

**On a Mac.** [Download Vocello](https://github.com/PowerBeef/Vocello/releases/download/v3.2.1/Vocello-macos26.dmg), drag it to Applications and open it. Then open **Settings > Models & Files** and download the model of each mode you want to use.

**On iPhone.** [Download Vocello 3.2.1 on the App Store](https://apps.apple.com/app/vocello/id6794692745) (available across 174 territories, including the European Union). Generation, listening, History, Saved Voices and exporting Built-in Voice takes are free; an optional one-time purchase unlocks exporting Voice Design and Voice Cloning audio.

**In Terminal.** Install the signed [command-line package](https://github.com/PowerBeef/Vocello/releases/download/v3.2.1/Vocello-macos26-cli.pkg), which asks for an administrator password. From a new Terminal window, check it, download the Built-in Voice model (its id still says `speed`, a name kept from earlier versions) and play a first take:

```sh
vocello --version
vocello models install pro_custom_speed
vocello custom --text "The train left at dawn." --play
```

`vocello` shares the Mac app's models, saved voices, settings and History, and answers in JSON for scripts. To let Claude Code speak through Vocello's MCP server:

```sh
claude mcp add --scope user vocello -- /usr/local/bin/vocello mcp
```

| Platform | Requirements | Models |
| --- | --- | --- |
| Mac | macOS 26.0 or newer, Apple Silicon, 8 GB of memory (16 GB or more recommended for long projects) | One model per mode |
| Command line | macOS 26.0 or newer, Apple Silicon | Shared with the Mac app |
| iPhone | iPhone 15 Pro or newer (or eligible 8 GB+ iPad in portrait compatibility mode), iOS 26.0 or newer | One model per mode |

Models are never bundled. Each mode's model downloads once from Hugging Face, about 2.2 GB, and is verified before it is used. → [What's new in 3.2.1](docs/releases/v3.2.1.md) · [CLI reference](docs/reference/cli.md) · [All releases](https://github.com/PowerBeef/Vocello/releases)

<img src="docs/screenshots/vocello-model-downloads.png" width="100%" alt="Settings, Models and Files: the Built-in Voice, Voice Design and Voice Cloning models, 1.7B parameters each, all ready.">

<details>
<summary><b>Upgrading, and older Macs</b></summary>

<br>

History, saved voices and settings carry over from any earlier version. From 3.2.0 or 3.1, choose **Vocello > Check for Updates** (your installed models stay ready with no new download). From 3.0, choose **Vocello > Check for Updates**; from 2.x, install the new DMG by hand once. Coming from 3.0 or 2.x, Vocello replaces the earlier models with the one model per mode, on its own on an unmetered network (about 4.7 GB for all three modes; **Not Now** stops it). The [release notes](docs/releases/v3.2.1.md) have the details.

Vocello was called QwenVoice before 2.2.0, and old repository links redirect here. Macs on macOS 15 can use the legacy [QwenVoice 1.2.3](https://github.com/PowerBeef/Vocello/releases/tag/v1.2.3).

</details>

> [!NOTE]
> Take quality is checked by machine, not by human listening. Automated checks catch gross failures (silence, a cut-off take, missing words, the wrong language), so a take can still carry a subtle defect, such as a swallowed syllable or a delivery that misses the requested style. Generate again for a different take. The [release notes](docs/releases/v3.2.1.md#evidence-and-limitations) list the known limitations.

## Under the hood

Vocello runs a 1.7-billion-parameter text-to-speech model natively on Apple Silicon: Swift 6 with strict concurrency, a first-party MLX runtime, and audio that streams with bounded memory. There is no Python, no server and no separate engine process.

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/architecture-narrow.svg">
  <img src="docs/readme/architecture.svg" width="100%" alt="How Vocello works: the Mac app, the iPhone app and the vocello command line each host the same engine in-process. The engine store admits a take and owns cancellation and memory policy. The VocelloQwen3Engine actor runs the talker, the code predictor and the speech decoder on MLX and Metal. Audio streams chunk by chunk through a limiter, an atomic WAV writer, an AudioSeal watermark and an audio check before it reaches History.">
</picture>

One engine serves all three hosts. The talker turns your script into codec frames, the code predictor fills in each frame, and the speech decoder turns them into 24 kHz audio that streams, chunk by chunk, to the player and through a limiter, an atomic WAV writer, a watermark and an audio check. A take reaches History only when all of that has finished. → [Architecture](docs/ARCHITECTURE.md)

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/numbers-narrow.svg">
  <img src="docs/readme/numbers.svg" width="100%" alt="Vocello by the numbers: 1.7 billion parameters in each mode's model; 8-bit attention layers on a 4-bit model; about 36,000 upstream lines removed from the owned runtime; 24 kHz mono audio from a native decoder; Swift 6 strict concurrency, with actors owning the engine; no Python at runtime.">
</picture>

<table>
<tr>
<td width="56" valign="top"><img src="docs/readme/icons/runtime.svg" width="40" height="40" alt=""></td>
<td><b>An owned runtime, not a Python wrapper.</b> <a href="Packages/VocelloQwen3Core/README.md"><code>VocelloQwen3Core</code></a> is derived from mlx-audio-swift v0.1.2 and narrowed to what Vocello ships: about 36,000 of its 49,000 upstream lines removed, every remaining file tracked with its change, and a facade that keeps raw MLX types out of the apps.</td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/precision.svg" width="40" height="40" alt=""></td>
<td><b>One model per mode, tuned where it counts.</b> Each mode runs a single mixed-precision model: 4-bit weights, with the talker's attention layers at 8 bits, where extra precision bought the most for the least weight. It was chosen by automated screens whose decision rules were written down before their takes were generated. → <a href="docs/reference/hybrid-model.md">How the model was chosen</a></td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/streaming.svg" width="40" height="40" alt=""></td>
<td><b>Streaming that doesn't grow.</b> Audio crosses an actor-owned, frame-bounded channel that never drops audio and suspends the producer instead of buffering, so the audio in flight is bounded by the channel, not by the length of the script.</td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/launches.svg" width="40" height="40" alt=""></td>
<td><b>Launch-bound, not compute-bound.</b> Fusing the code predictor's rotary embedding removed about 600 kernel launches per frame (26% faster warm), and compiling the per-frame predictor pass added another 8 to 11% with byte-identical output. → <a href="benchmarks/OPTIMIZATION.md">Optimization ledger</a></td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/reproducible.svg" width="40" height="40" alt=""></td>
<td><b>Reproducible by construction.</b> Every request carries its own seed and sampler state. Cancellation is typed and awaited, so a cancelled take never reaches History, and MLX errors arrive as typed failures instead of aborting the process.</td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/proof.svg" width="40" height="40" alt=""></td>
<td><b>Proof before merge.</b> Fixed-seed byte identity gates every scheduling change, published benchmarks are pass-only, privacy-checked records, and UI tests drive the real Mac app and a paired iPhone, never a Simulator.</td>
</tr>
</table>

### Build from source

You need full Xcode on an Apple Silicon Mac with macOS 26 or newer; [New Mac setup](docs/reference/development-workflow.md#new-mac-setup) lists the pinned tools.

```sh
git clone https://github.com/PowerBeef/Vocello.git
cd Vocello
./scripts/regenerate_project.sh
./scripts/build.sh build
```

`project.yml` generates the Xcode project, and the repository scripts are the build and test interface: `scripts/dev.sh check` runs the lint, contracts and tests your change touches. (`main` currently tracks in-progress Vocello 4.0 development; check out tag `v3.2.1` to build the exact source of the current stable release.) Start with [`CONTRIBUTING.md`](CONTRIBUTING.md).

→ [Architecture](docs/ARCHITECTURE.md) · [CLI reference](docs/reference/cli.md) · [Benchmarks](benchmarks/HISTORY.md) · [Testing runbook](docs/reference/testing-runbook.md) · [Release notes](docs/releases/) · [Roadmap](docs/ROADMAP.md)

## What's next for Vocello

**Vocello 3.2.1** is the current stable release for Mac, the command line and iPhone. On `main`, active development is underway on **Vocello 4.0**, a major architectural upgrade that is still in qualification and not completed yet:

- **A pure Swift 6 and Metal 4 engine (`VocelloMetal4Core`).** Vocello 4.0 replaces the third-party MLX and C++ inference stack with a first-party Metal 4 runtime across all five speech stages (Talker, Code Predictor, 12 Hz speech codec, speaker encoder and AudioSeal watermark), shipping ahead-of-time compiled Metal 4 shaders with zero first-launch shader compilation.
- **7x to 12x lower active memory.** Clean read-only memory-mapped weights (`MAP_SHARED` with Metal 4 residency sets) keep the ~2.2 GB model files out of dirty app memory. In matched three-mode qualification (build 37 vs 3.2.1), peak process memory drops from **2.44–4.16 GB** down to **316–346 MB** on Mac mini (M6, 16 GB), and from **2.27–3.55 GB** (59.2% of the 6 GB app budget) down to **341–385 MB** (6.3% of budget, leaving 5.8 GB of headroom) on iPhone 17 Pro.
- **Faster on both Mac and iPhone, lighter CPU and parallel batching.** Model loads drop from 878–1,106 ms to **255–291 ms** on iPhone (3.4x–3.8x faster), Mac cold first audio drops from 7.2 s to **1.6 s** (4.6x faster), and warm CPU time per take drops **29x on Mac** (0.03 s vs 0.87–1.16 s) and **13x on iPhone** (0.11–0.14 s vs 1.55–1.93 s). Warm single-take generation speeds up **17% to 22% on Mac** (`0.23–0.25` RTF, `4.0x–4.4x` real time) and **8% to 9% on iPhone 17 Pro** (`0.46–0.53` RTF, `1.9x–2.2x` real time), and reaches **5.95x real time** on 16 GB+ Macs with `B = 4` continuous batching.
- **Smooth upgrade with zero model re-download.** Vocello 4.0 uses the exact same `Qwen3-TTS` hybrid models already installed by 3.1 and 3.2.x, along with your existing History, saved voices and settings, so upgrading will not re-download gigabytes of model weights.

<!-- v4-preview:start (generated by scripts/generate_readme_charts.py) -->
<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/v4-memory-comparison-narrow.svg">
  <img src="docs/readme/v4-memory-comparison.svg" width="100%" alt="Bar chart comparing peak kernel physical memory between Vocello 3.2.1 (MLX) and Vocello 4.0 preview (Metal 4, build 37), lower is better: Mac mini M6, 16 GB drops from 2.44–4.16 GB to 316–346 MB; iPhone 17 Pro drops from 2.27–3.55 GB to 341–385 MB.">
</picture>

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/v4-speed-comparison-narrow.svg">
  <img src="docs/readme/v4-speed-comparison.svg" width="100%" alt="Performance comparison between Vocello 3.2.1 (MLX) and Vocello 4.0 preview (Metal 4, build 37): iPhone model loads speed up 3.5x to 3.8x, warm CPU time drops by 29x on Mac and 11x on iPhone, Mac warm RTF improves to 0.22–0.25, and iPhone warm RTF runs at 0.46–0.53 (1.6x to 1.8x faster than real time).">
</picture>
<!-- v4-preview:end -->

| Benchmark metric (3-mode qualification) | Vocello 3.2.1 (MLX) | Vocello 4.0 preview (Metal 4, b37) | Change |
| --- | --- | --- | --- |
| **Mac peak memory** (Built-in / Design / Clone) | 2.44 / 2.94 / 4.16 GB | **316 / 327 / 346 MB** | **7.9x to 12.3x lower** |
| **iPhone 17 Pro peak memory** (6 GB budget) | 2.27 / 2.68 / 3.55 GB (59.2%) | **341 / 341 / 385 MB (6.3%)** | **6.8x to 9.4x lower** |
| **Mac warm RTF** (lower is faster) | 0.29 / 0.28 / 0.30 | **0.23 / 0.23 / 0.25** | **17% to 22% faster** |
| **iPhone 17 Pro warm RTF** (lower is faster) | 0.51 / 0.51 / 0.58 | **0.48 / 0.46 / 0.53** | **8% to 9% faster (1.9x–2.2x RT)** |
| **Mac cold first audio / warm Clone TTFC** | 7.2 s / 465 ms | **1.6 s / 274 ms** | **4.6x faster / -41%** |
| **iPhone cold model load** (3 modes) | 878–1,106 ms | **255–291 ms** | **3.4x to 3.8x faster** |
| **Warm CPU time per take** (Mac / iPhone) | 0.87–1.16 s / 1.55–1.93 s | **0.03 s / 0.11–0.14 s** | **29x / 13x less CPU** |

<sub>Measured on the canonical Mac mini (M6, 16 GB) and iPhone 17 Pro using the same three-mode memory-qualification suites (Mac `55a9f8a6` vs `f2a59e3d`; iPhone `c3414917` vs `cfe68b41`). Mac `B = 4` batched throughput (`5.95x` real time) was measured during `R400-06` qualification. These charts are regenerated directly from tracked records in [`benchmarks/HISTORY.md`](benchmarks/HISTORY.md).</sub>

Before Vocello 4.0 is tagged or released, it still has to clear full Mac and physical-iPhone UI, accessibility, localization, App Store conformance and exact-tag release qualification. Follow the live progress in the [Roadmap](docs/ROADMAP.md) and [Development checkpoint](docs/development-progress.md).

## License and acknowledgements

Vocello is available under the [MIT License](LICENSE). It builds on [Qwen3-TTS](https://github.com/QwenLM/Qwen3-TTS), [MLX](https://github.com/ml-explore/mlx), [mlx-audio-swift](https://github.com/Blaizzy/mlx-audio-swift) and [GRDB.swift](https://github.com/groue/GRDB.swift). Third-party models and assets keep their own terms; see the [third-party attributions](Sources/Resources/third_party_attributions.json) and the runtime's [notices](Packages/VocelloQwen3Core/NOTICES.md).

<br>

<div align="center">
<img src="docs/readme/icon.png" width="56" alt="The Vocello app icon">
<br>
<sub>Vocello · private text to speech for your Mac and iPhone</sub>
</div>
