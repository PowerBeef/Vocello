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

The stable 3.2.1 release runs a 1.7-billion-parameter speech model on Apple Silicon with Swift 6 and MLX. The diagram shows that release. The [4.0 preview](#whats-next-for-vocello) runs the same model with a new Metal 4 engine. Both stream audio in process without Python or a server.

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/architecture-narrow.svg">
  <img src="docs/readme/architecture.svg" width="100%" alt="How Vocello works: the Mac app, the iPhone app and the vocello command line each host the same engine in-process. The engine store admits a take and owns cancellation and memory policy. The VocelloQwen3Engine actor runs the talker, the code predictor and the speech decoder on MLX and Metal. Audio streams chunk by chunk through a limiter, an atomic WAV writer, an AudioSeal watermark and an audio check before it reaches History.">
</picture>

One engine serves all three hosts. The talker turns your script into codec frames, the code predictor fills in each frame, and the speech decoder turns them into 24 kHz audio that streams, chunk by chunk, to the player and through a limiter, an atomic WAV writer, a watermark and an audio check. A take reaches History only when all of that has finished. → [Architecture on `main`](docs/ARCHITECTURE.md)

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/numbers-narrow.svg">
  <img src="docs/readme/numbers.svg" width="100%" alt="Vocello by the numbers: 1.7 billion parameters in each mode's model; 8-bit attention layers on a 4-bit model; about 36,000 upstream lines removed from the owned runtime; 24 kHz mono audio from a native decoder; Swift 6 strict concurrency, with actors owning the engine; no Python at runtime.">
</picture>

<table>
<tr>
<td width="56" valign="top"><img src="docs/readme/icons/runtime.svg" width="40" height="40" alt=""></td>
<td><b>One in-process runtime.</b> The 3.x runtime grew from mlx-audio-swift v0.1.2. In the 4.0 preview, <a href="Packages/VocelloQwen3Core/README.md"><code>VocelloQwen3Core</code></a> keeps the model contracts and <a href="Packages/VocelloMetal4Core/README.md"><code>VocelloMetal4Core</code></a> runs inference.</td>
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
<td><b>Fewer GPU launches in the 3.x engine.</b> Fusing the code predictor's rotary embedding removed about 600 kernel launches per frame (26% faster warm), and compiling the per-frame predictor pass added another 8 to 11% with byte-identical output. → <a href="benchmarks/OPTIMIZATION.md">Optimization ledger</a></td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/reproducible.svg" width="40" height="40" alt=""></td>
<td><b>Reproducible by construction.</b> Every request carries its own seed and sampler state. Cancellation is typed and awaited, so a cancelled take never reaches History, and the host reports runtime errors as typed failures.</td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/proof.svg" width="40" height="40" alt=""></td>
<td><b>Proof before merge.</b> We check sample-preserving changes with fixed seeds and screen changes that can affect audio separately. Published benchmark records undergo privacy checks. UI tests drive the Mac app and a paired iPhone.</td>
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

→ [Documentation index](docs/INDEX.md) · [Architecture](docs/ARCHITECTURE.md) · [CLI reference](docs/reference/cli.md) · [Benchmarks](benchmarks/HISTORY.md) · [Testing runbook](docs/reference/testing-runbook.md) · [Release notes](docs/releases/) · [Roadmap](docs/ROADMAP.md)

## What's next for Vocello

**Vocello 3.2.1** is the stable version for Mac, command line and iPhone. **Vocello 4.0** is in development on `main`.

The new Swift 6 engine runs all five speech stages on Metal 4. Vocello compiles the shaders ahead of time and maps model files read-only. It reuses verified models from 3.1 and 3.2.x, along with History, saved voices and settings. On Macs in the mid- and high-memory tiers, line batches and long scripts can process up to four items together.

### Preview measurements

These charts show separate runs on the same hardware for each platform. The benchmark inputs differ between versions, so the results describe each build independently. See the [benchmark guide](docs/reference/telemetry-and-benchmarking.md) for how Vocello checks whether two runs support a measured change.

<!-- v4-preview:start (generated by scripts/generate_readme_charts.py) -->
<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/v4-memory-comparison-narrow.svg">
  <img src="docs/readme/v4-memory-comparison.svg" width="100%" alt="Peak process memory by mode in separate runs of Vocello 3.2.1 and the 4.0 preview (build 37). Mac mini M6, 16 GB recorded 2,501–4,255 MiB on 3.2.1 and 316–346 MiB on the preview. iPhone 17 Pro recorded 2,321–3,638 MiB on 3.2.1 and 341–385 MiB on the preview.">
</picture>

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/v4-speed-comparison-narrow.svg">
  <img src="docs/readme/v4-speed-comparison.svg" width="100%" alt="Separate runs of Vocello 3.2.1 and the 4.0 preview (build 37). On the preview, Mac mini M6, 16 GB recorded warm RTF of 0.225–0.248, or 4.0–4.4 seconds of audio per second. iPhone 17 Pro recorded warm RTF of 0.463–0.528, or 1.9–2.2 seconds of audio per second. iPhone model load 266–528 ms (First take in each mode). Mac CPU time per warm take 30–34 ms (iPhone · 107–137 ms). Mac first chunk · Built-in Voice 1.55 s (Warm cloning · 273 ms).">
</picture>

Values appear in **Built-in Voice / Voice Design / Voice Cloning** order unless a row names one mode.

| Metric | 3.2.1 (MLX) | 4.0 preview (Metal 4, build 37) |
| --- | --- | --- |
| Mac peak footprint (MiB) | 2,501 / 3,008 / 4,255 | 316 / 329 / 346 |
| Mac warm RTF | 0.288 / 0.284 / 0.301 | 0.226 / 0.225 / 0.248 |
| Mac warm CPU time (ms) | 870 / 948 / 1,162 | 30 / 33 / 34 |
| iPhone peak footprint (MiB) | 2,321 / 2,747 / 3,638 | 341 / 341 / 385 |
| iPhone warm RTF | 0.513 / 0.511 / 0.568 | 0.469 / 0.463 / 0.528 |
| iPhone warm CPU time (ms) | 1,533 / 1,715 / 1,919 | 107 / 125 / 137 |
| iPhone first model load (ms) | 895 / 878 / 1,106 | 266 / 274 / 528 |
| Mac first chunk, cold Built-in Voice (ms) | 7,186 | 1,551 |
| Mac first chunk, warm Voice Cloning (ms) | 465 | 273 |

Warm values are medians after the first take in each mode. Real-time factor (RTF) is wall time divided by audio duration. Lower is faster. Peak footprint includes all takes.

Memory qualification records for **Mac mini M6, 16 GB** ([55a9f8a6](benchmarks/runs/memory-qualification/mac-memory-qualification-20261209-172820-55a9f8a6.json), [f2a59e3d](benchmarks/runs/memory-qualification/mac-memory-qualification-20261211-100306-f2a59e3d.json)) and **iPhone 17 Pro** ([c3414917](benchmarks/runs/memory-qualification/ios-memory-qualification-20261209-064756-c3414917.json), [cfe68b41](benchmarks/runs/memory-qualification/ios-memory-qualification-20261211-213016-cfe68b41.json)), stable version first.

<!-- v4-preview:end -->

Development builds have passed Mac and physical-iPhone benchmarks and UI checks. The 4.0 release still requires candidate-specific qualification, including accessibility, localization and App Store conformance. Follow the live progress in the [Roadmap](docs/ROADMAP.md) and [Development checkpoint](docs/development-progress.md).

## License and acknowledgements

Vocello is available under the [MIT License](LICENSE). It builds on [Qwen3-TTS](https://github.com/QwenLM/Qwen3-TTS) and [GRDB.swift](https://github.com/groue/GRDB.swift). The 3.x engine also draws on [MLX](https://github.com/ml-explore/mlx) and [mlx-audio-swift](https://github.com/Blaizzy/mlx-audio-swift). Third-party models and assets keep their own terms; see the [third-party attributions](Sources/Resources/third_party_attributions.json) and the runtime's [notices](Packages/VocelloQwen3Core/NOTICES.md).

<br>

<div align="center">
<img src="docs/readme/icon.png" width="56" alt="The Vocello app icon">
<br>
<sub>Vocello · private text to speech for your Mac and iPhone</sub>
</div>
