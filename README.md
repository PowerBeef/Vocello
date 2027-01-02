<div align="center">

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/hero-narrow.svg">
  <img src="docs/readme/hero.svg" width="100%" alt="Vocello: private text to speech for your Mac and iPhone. Pick, describe or clone a voice, and Vocello speaks your script in seconds, right on your Apple Silicon. Three modes: Built-in Voice, Voice Design and Voice Cloning.">
</picture>

<br><br>

<a href="https://github.com/PowerBeef/Vocello/releases/download/v4.0.0/Vocello-macos26.dmg"><img src="docs/readme/download-mac.svg" height="56" alt="Download Vocello 4.0.0 for macOS 26 or newer"></a>&nbsp;&nbsp;<a href="https://github.com/PowerBeef/Vocello/releases/download/v4.0.0/Vocello-macos26-cli.pkg"><img src="docs/readme/install-cli.svg" height="56" alt="Install the vocello 4.0.0 command line for macOS 26 or newer"></a>&nbsp;&nbsp;<a href="https://apps.apple.com/app/vocello/id6794692745"><img src="docs/readme/download-iphone.svg" height="56" alt="Download Vocello 3.2.1 for iPhone on the App Store"></a>

<br>

**[What it does](#what-it-does)** · **[New in 4.0](#new-in-40)** · **[How it performs](#how-it-performs)** · **[Install](#install-and-requirements)** · **[Under the hood](#under-the-hood)** · **[iPhone](#the-iphone-app)**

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

## New in 4.0

Vocello 4.0 speaks like 3.2.1, on a new speech engine written in Swift 6 and Metal 4. It is out for the Mac and the command line. [The iPhone app](#the-iphone-app) gets the same engine in a later version.

- **The same speech.** The same request and seed give the take that 3.2.1 gives on a Mac with neural accelerators (M5 and later). On a Mac mini M6, all 196 recordings of our comparison matched 3.2.1 sample for sample. No other Mac has been compared yet.
- **Faster and lighter.** On that Mac a take needs about a fifth less time than with 3.2.1. The app's own memory peaks at about 0.3 GiB instead of 2.6 GiB, not counting the model it reads.
- **A live preview that suits your Mac.** Playback starts when the audio will last to the end of the take. The preview then turns into the finished take in place.
- **Nothing to download again.** The models of 3.1 and 3.2.x, your History, saved voices and settings carry over.

→ [Everything in 4.0](docs/releases/v4.0.0.md)

## How it performs

<!-- performance:start (generated by scripts/generate_readme_charts.py) -->
<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/performance-narrow.svg">
  <img src="docs/readme/performance.svg" width="100%" alt="Vocello 4.0 on Mac mini M6, 16 GB. With the model loaded, one minute of speech takes about 15 s. The first audio chunk is ready in 0.2–0.4 s. Peak process memory is 0.2–0.3 GiB, not counting the model file.">
</picture>
<!-- performance:end -->

These charts cover **Vocello 4.0** on a Mac mini M6 with 16 GB of memory. With the model loaded, all three modes generated speech faster than real time at each tested script length. You can start listening to a long script while Vocello generates the rest. Other Macs can be slower.

<!-- rtf-chart:start (generated by scripts/generate_readme_charts.py) -->
<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/rtf-by-mode-narrow.svg">
  <img src="docs/readme/rtf-by-mode.svg" width="100%" alt="Bar chart: warm real-time factor of Vocello 4.0 by script length, lower is faster: Built-in Voice 0.23 to 0.33, Voice Design 0.22 to 0.31, Voice Cloning 0.22 to 0.32. Every bar sits below the real-time line at 1.0.">
</picture>
<!-- rtf-chart:end -->

Real-time factor (RTF) is the time it takes to generate one second of audio. At 0.30, a ten-second line takes three seconds. Each bar shows a warm median on the Mac named in the chart.

The same 29 takes with both versions of the Mac app, on the same Mac:

| | 3.2.1 | 4.0 |
| --- | --- | --- |
| Time to generate one second of speech (RTF) | 0.30 s | 0.25 s |
| From Generate to the start of playback | 0.72 s | 0.41 s |
| Vocello's own memory at its peak | 2.6 GiB | 0.3 GiB |

These are medians of the takes made with the model already loaded. Vocello's own memory leaves out the model, which 4.0 reads straight from its file. With the model, about 2.0 GiB is in use during a take from the command line, against 2.0 to 2.4 GiB with 3.2.1.

See the [benchmark history](benchmarks/HISTORY.md) and [measurement guide](docs/reference/telemetry-and-benchmarking.md) for the source records and calculations.

## Install and requirements

**On a Mac.** [Download Vocello](https://github.com/PowerBeef/Vocello/releases/download/v4.0.0/Vocello-macos26.dmg), drag it to Applications and open it. Then open **Settings > Models & Files** and download the model of each mode you want to use.

**On iPhone.** The App Store has version 3.2.1, with the earlier engine. [Download it on the App Store](https://apps.apple.com/app/vocello/id6794692745) (available across 174 territories, including the European Union). Generation, listening, History, Saved Voices and exporting Built-in Voice takes are free; an optional one-time purchase unlocks exporting Voice Design and Voice Cloning audio.

**In Terminal.** Install the signed [command-line package](https://github.com/PowerBeef/Vocello/releases/download/v4.0.0/Vocello-macos26-cli.pkg), which asks for an administrator password. From a new Terminal window, check it, download the Built-in Voice model (its id still says `speed`, a name kept from earlier versions) and play a first take:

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

Models are never bundled. Each mode's model downloads once from Hugging Face, about 2.2 GB, and is verified before it is used. → [What's new in 4.0](docs/releases/v4.0.0.md) · [CLI reference](docs/reference/cli.md) · [All releases](https://github.com/PowerBeef/Vocello/releases)

<img src="docs/screenshots/vocello-model-downloads.png" width="100%" alt="Settings, Models and Files: the Built-in Voice, Voice Design and Voice Cloning models, 1.7B parameters each, all ready.">

<details>
<summary><b>Upgrading, and older Macs</b></summary>

<br>

History, saved voices and settings carry over from any earlier version. From 3.2.x or 3.1, choose **Vocello > Check for Updates** (your installed models stay ready with no new download). From 3.0, choose **Vocello > Check for Updates**; from 2.x, install the new DMG by hand once. Coming from 3.0 or 2.x, Vocello replaces the earlier models with the one model per mode, on its own on an unmetered network (about 4.7 GB for all three modes; **Not Now** stops it). Check for Updates updates only the app. For the command line, install the newer package. The [release notes](docs/releases/v4.0.0.md) have the details.

A seed from 3.1 or 3.2.x gives its old take again if you made that take on a Mac with an M5 or later and macOS 26.2 or later. Earlier versions could speak differently on other Macs and on iPhones, so there an old seed can give another take.

Vocello was called QwenVoice before 2.2.0, and old repository links redirect here. Macs on macOS 15 can use the legacy [QwenVoice 1.2.3](https://github.com/PowerBeef/Vocello/releases/tag/v1.2.3).

</details>

> [!NOTE]
> Vocello checks each take for problems such as silence or a cut-off ending before saving it. During development we also use speech recognition to check selected recordings for missing words and language errors. A saved take can still skip a word or miss the requested delivery. Listen before using it and generate again if needed. See the [known limitations](docs/releases/v4.0.0.md#known-limitations).

## Under the hood

Vocello 4.0 runs a 1.7-billion-parameter speech model with its own engine, written in Swift 6 and Metal 4. The engine runs inside the app, with no Python and no server. Earlier versions ran the same model on Apple's MLX, and the iPhone app still does.

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/architecture-narrow.svg">
  <img src="docs/readme/architecture.svg" width="100%" alt="How Vocello 4.0 works: the Mac app and the vocello command line each host the same engine in-process, and the iPhone app gets it in a later version. The engine store admits a take and owns cancellation and memory policy. The Metal4SpeechEngineActor runs the talker, the code predictor and the speech decoder on Metal 4. Audio streams chunk by chunk through a limiter, an atomic WAV writer, an AudioSeal watermark and an audio check before it reaches History.">
</picture>

The Mac app and the command line share one engine. The talker turns your script into codec frames, the code predictor fills in each frame, and the speech decoder turns them into 24 kHz audio that streams, chunk by chunk, to the player and through a limiter, an atomic WAV writer, a watermark and an audio check. A take reaches History only when all of that has finished. → [Architecture](docs/ARCHITECTURE.md)

<picture>
  <source media="(max-width: 700px)" srcset="docs/readme/numbers-narrow.svg">
  <img src="docs/readme/numbers.svg" width="100%" alt="Vocello by the numbers: 1.7 billion parameters in each mode's model; 8-bit attention layers on a 4-bit model; 196 of 196 recordings identical to 3.2.1 on a Mac mini M6; 24 kHz mono audio from a native decoder; Swift 6 strict concurrency, with actors owning the engine; no Python at runtime.">
</picture>

<table>
<tr>
<td width="56" valign="top"><img src="docs/readme/icons/runtime.svg" width="40" height="40" alt=""></td>
<td><b>One engine, inside the app.</b> <a href="Packages/VocelloMetal4Core/README.md"><code>VocelloMetal4Core</code></a> runs the model and has no outside dependencies. <a href="Packages/VocelloQwen3Core/README.md"><code>VocelloQwen3Core</code></a> holds the model contracts.</td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/precision.svg" width="40" height="40" alt=""></td>
<td><b>One model per mode, tuned where it counts.</b> Each mode runs a single mixed-precision model: 4-bit weights, with the talker's attention layers at 8 bits, where extra precision bought the most for the least weight. It was chosen by automated screens whose decision rules were written down before their takes were generated. → <a href="docs/reference/hybrid-model.md">How the model was chosen</a></td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/streaming.svg" width="40" height="40" alt=""></td>
<td><b>Light on memory.</b> The engine reads the model straight from its verified file. Audio reaches the player piece by piece through a bounded queue that never drops any. When the queue is full the engine waits, so audio can't pile up during a long script.</td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/launches.svg" width="40" height="40" alt=""></td>
<td><b>The arithmetic of 3.2.1 in fewer steps.</b> The engine runs MLX's GPU programs, compiled ahead of time for Metal 4, and joins many of their small steps into one. Every rounding stays as it was, so a take is faster and keeps the same samples. → <a href="Packages/VocelloMetal4Core/README.md#exact-321-kernels">How the kernels work</a></td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/reproducible.svg" width="40" height="40" alt=""></td>
<td><b>Built to sound the same on every Mac.</b> Each take has its own seed and sampler state, so the same request and seed give the same take. A Mac without neural accelerators does their arithmetic on its ordinary GPU cores. We have checked this on one Mac with its accelerators on and off, and on three iPhones in test builds.</td>
</tr>
<tr>
<td valign="top"><img src="docs/readme/icons/proof.svg" width="40" height="40" alt=""></td>
<td><b>How we test changes.</b> A change to the engine must leave every sample of our recordings with fixed seeds as it was. We evaluate changes that are meant to affect speech separately. Published benchmark records undergo privacy checks. UI tests drive the Mac app and a paired iPhone.</td>
</tr>
</table>

### Build from source

You need full Xcode on an Apple Silicon Mac with macOS 26 or newer. Follow [New Mac setup](docs/reference/development-workflow.md#new-mac-setup) for the pinned tools.
Allow at least 22 GiB free for a local build. Use `scripts/dev.sh storage` to inspect [disk usage and safe cleanup options](docs/reference/privacy-storage.md#safe-cleanup-and-recovery).

```sh
git clone https://github.com/PowerBeef/Vocello.git
cd Vocello
scripts/dev.sh doctor --json
scripts/dev.sh build
```

The build generates the Xcode project from `project.yml`. Run `scripts/dev.sh check` to verify your changes. The default branch can be ahead of the release. For the source of the release, use [tag v4.0.0](https://github.com/PowerBeef/Vocello/tree/v4.0.0). See [Contributing](CONTRIBUTING.md) for the full workflow.

→ [Documentation index](docs/INDEX.md) · [Architecture](docs/ARCHITECTURE.md) · [CLI reference](docs/reference/cli.md) · [Benchmarks](benchmarks/HISTORY.md) · [Testing runbook](docs/reference/testing-runbook.md) · [Release notes](docs/releases/) · [Roadmap](docs/ROADMAP.md)

## The iPhone app

The App Store has Vocello 3.2.1 for iPhone, which runs the same model on MLX. Nothing changes there for now.

The engine of 4.0 comes to the iPhone in a later version. In test builds of the iPhone app it repeated every reading we compared: 171 on an iPhone 17 Pro, 41 on an iPhone 14 Pro and 25 on an iPhone 18 Pro. There is no release date, and the supported iPhones are the ones in the [table above](#install-and-requirements). The [roadmap](docs/ROADMAP.md) has the current state.

## License and acknowledgements

Vocello is available under the [MIT License](LICENSE). It builds on [Qwen3-TTS](https://github.com/QwenLM/Qwen3-TTS) and [GRDB.swift](https://github.com/groue/GRDB.swift). The engine of 4.0 contains GPU programs from [MLX](https://github.com/ml-explore/mlx), and its contracts package has code from [mlx-audio-swift](https://github.com/Blaizzy/mlx-audio-swift). The iPhone app 3.2.1 runs on both. Third-party models and assets keep their own terms; see the [third-party attributions](Sources/Resources/third_party_attributions.json) and the runtime's [notices](Packages/VocelloQwen3Core/NOTICES.md).

<br>

<div align="center">
<img src="docs/readme/icon.png" width="56" alt="The Vocello app icon">
<br>
<sub>Vocello · private text to speech for your Mac and iPhone</sub>
</div>
