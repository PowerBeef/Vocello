---
status: active
owner: backend-and-platform
reviewed: 2026-12-31
summary: Current resume checkpoint. config/roadmap.json owns open work, config/roadmap-archive.json holds finished work, and older checkpoints live in Git history.
sourceOfTruth:
  - config/roadmap.json
  - config/runtime-refactor-contract.json
---
# Vocello development checkpoint

Only `config/roadmap.json` assigns work. This page holds the current state. Replace what a new
result supersedes instead of adding a dated entry. Earlier entries are in Git:
[December 22 and before](https://github.com/PowerBeef/Vocello/blob/0bd7112f/docs/development-progress.md),
then `0a63f634` (November 16 to 25), `3eeed981` (October 26 to November 15), `20533a12`
(October 23 to 25) and `a0597deb` for everything older.

## Resume now

### Release of the Mac app and the CLI

On December 31 the maintainer asked to get the Mac app and the CLI ready and released first, and to return to iOS afterwards.
Every push, tag, approval and publication still needs their yes. The steps, in order:

1. **One Xcode.** Done on January 1. GitHub's checks and the [release rehearsal](https://github.com/PowerBeef/Vocello/actions/runs/53103023189) passed with it on `e0538182`. `config/toolchain.json` pins Xcode 27.3 and Swift 6.4.4 like this Mac, so the release
   is built with the version of its measurements. GitHub's image has the same build (27C47) as release candidate without the iOS platform, so the jobs
   that compile for iOS [download it](reference/development-workflow.md#host-and-release-prerequisites). A [draft change](https://github.com/actions/runner-images/pull/15551)
   of December 17 would remove 27.3 from the image. GitHub has merged [another repair](https://github.com/actions/runner-images/pull/15580) since. If 27.3
   goes, the pin has to go back to 27.2, and promotion needs the maintainer to accept the difference by name.
2. **Mac runs on the candidate.** All three passed on `82ca36e7` on January 1 ([results](#mac-app-runs-of-january-1)). A later change of the app needs them
   again, 10 to 13 minutes each in a window on this Mac. The maintainer listened to the live preview on this Mac the same day, in a build of the same app code, and found nothing wrong.
   Afterwards the [security scan](https://github.com/PowerBeef/Vocello/actions/runs/53118465035) refused two places of the playback code, because Xcode 26.6 does not know that `AVAudioEngine` may leave the main actor. A registered wrapper
   replaces them without a change at runtime. The benchmark and `perf` runs of the tag cover it. Repeat the smoke run before publication.
3. **Public facts, README and website** move to 4.0 together with the publication, as the [checklist](reference/macos-release-qa.md#publication-checklist-the-flip-to-a-new-release) says.
   The maintainer approved the text on January 1. It is in `build/private/qc/r400-10-pages-jan01-01`, outside Git. The figures wait for the official records of the tag, both the UI benchmark
   and the retained memory. Until both are published, the charts would show the December records of the first Metal 4 engine, which also say 4.0.0 (37).
   The notes of 4.0.0 now say which figures are the command line's and which the Mac app's. If the records of the tag round differently, correct the pages and the published notes.
4. **Push, CI, security scan, tag `v4.0.0`.** Done on January 1 for `56095f08`. The [release run](https://github.com/PowerBeef/Vocello/actions/runs/53196414361)
   built the signed draft. That draft cannot be published, because the retained memory lane failed on its commit (step 5). The fix, `3bbf467d`, needs its own push,
   CI, security scan and tag. `release_tag.py --replace-unpublished` refuses while GitHub holds a draft, so the maintainer deletes the draft first. The release
   starts with the security scan and stops if it fails, so start `security.yml` on the commit before the tag. The tag does not upload an iOS app. The maintainer
   approves the release environment.
5. **Evidence on the tag, then publication.** `quality_promotion.py classify --base v3.2.1 --platform macos` asks for seven lanes. On `56095f08` UI benchmark, UI
   performance, engine, delivery and the model download passed, and so did the smoke run and the qualification of the signed CLI. Two lanes did not:
   - **Retained memory.** In the first Built-in and Design take after a load the watermark raised the GPU peak by 11 to 17 MiB, because its 28 MiB file was first
     opened there. `3bbf467d` opens it with the model. A private run of that commit passes in 11 of 11 takes, with the same samples as before. The first Clone take
     now peaks at 2,047 MiB instead of 2,020.
   - **Languages.** The lane stopped without its speech recognizers, which the December cleanup had removed. They are back, with their environments on
     CPython 3.14.4, and have to stay until the release is out. Scored with them afterwards (QC run `language-bench-20270102-015103-721e`), all 23 takes pass. Samples and
     recognized words are those of the 3.2.1 run of December 9.

   All seven lanes, the smoke run and the signed CLI run again on the new tag.

On January 1 the maintainer dropped the run on a real M1 or M2 that came first in this list. The project began on an M2 Mac mini with 8 GB, and the iPhone 14 Pro,
whose GPU Apple's compiler counts to the same design, matches in 41 of 41 takes. So no Mac except this M6 has run the engine of 4.0, and the notes say so. If one is wanted
later, AWS rents whole Macs with an M1 or M2 for at least 24 hours.

Checked on December 31: the notes, the build number and the release tools pass, and the release environment holds the signing secrets. The database and the model catalog have not changed since 3.2.1. Two voices and two
request records saved by signed 3.2.1 worked in 4.0 with the same samples, no model was downloaded, no file of 3.2.1 changed, and 3.2.1 gave its own takes again afterwards.

### December 31, 2026 · An iPhone 14 Pro gives the samples of 3.2.1

[R400-10](ROADMAP.md) is the sole objective: reproduce shipped 3.2.1 MLX speech sample for sample
on native Metal 4 and keep the Metal 4 speed, memory and energy advantages. The reference includes
readings where 3.2.1 makes mistakes, because the maintainer treats 3.2.1 as the quality target. The
method is to port MLX's kernels whole. On December 28 the maintainer asked to connect this path to the Mac
app and the CLI, accepted an exact match with 3.2.1 in place of the RF-57 screen for it, and made 3.2.1 with
neural accelerators the one reference for every device. On December 30, after the match on an iPhone, they asked to
connect the iPhone app as well and to measure it there. Later that day they had it tested on a rented iPhone 14 Pro, asked why its
samples differ, and want to lower the minimum iPhone in the next iOS release. The minimum has not changed. They then asked for the
fix, which that phone has confirmed.

- **iPhone 14 Pro.** On December 31 a rented one (A16, iOS 27.0) gave the samples of signed 3.2.1 in **41 of 41 takes**, 15,789,600 samples, with the
  kernels of `16eca5a9`: 18 with Built-in Voices, 13 with Voice Design and 10 with Voice Cloning. They cover ten languages in the first two modes and
  eight in the third, a long text in each mode, takes without streaming, and voices with and without a transcript. Every code and every row of the Talker's
  cache was the same as on the M6, and so were 12 of 12 maths functions for every FP32 input, 29 of 29 cases of the strict kernels and 251 of 251 recorded
  dispatches. The segments of the long texts were sent one by one, so the app's own planning was not part of it, and neither were saved voices.
  The A16 is still not a supported chip.
- **iPhone 18 Pro.** A rented one (`applegpu_g19p`, iOS 27.0) gave **25 of 25 takes** of signed 3.2.1 on the same day, the same 10,549,920 samples in all
  three modes, with every trace clean. It needed 0.33 to 0.38 seconds of work for each second of speech, held 120 to 195 MB after a take and stayed at
  nominal heat. The test did not record whether its accelerators were in use.
- **What the A16 needed.** The three runs of December 30 gave 0 of 16. The GPU's own `exp`, `sin`, `cos`, `log`, `tanh` and `pow` have other last bits there, and
  MLX ships its vector attention, norms and rotary step with fast math, where each compiler picks the order of a sum and the way to divide.
  The engine now has portable maths functions, which its start check chose on the A16 by itself, and these kernels in strict math with the order of the
  M6 written out. A GPU that already gives these bits keeps its own functions and accelerators. On this Mac the CLI gave the
  samples of signed 3.2.1 in 196 of 196 recordings, 72,504,557 samples, forced to use the portable functions and also with nothing set, and `compare-release` passed
  on `16eca5a9` with 22 of 22 delivered pairs. See the [plan](reference/claude-takeover-plan.md#maths-functions-of-older-gpus). Evidence:
  `r400-10-farm-dec30-01` (the first four runs), `r400-10-modes-dec31-01` (the other modes and the iPhone 18 Pro), `r400-10-strict-dec30-01` and `r400-10-maths-dec30-01`.
- **Speed on the A16.** About 1.45 seconds of work for each second of speech, and 1.8 for Voice Cloning, whose prompt holds the voice sample.
  After a take the app held 129 to 193 MB with about 2.9 GB left. In 11 minutes of speaking the phone went from nominal to fair heat. AWS signs the app
  again without its raised memory limit, so speed and memory are exploratory.
- <a id="mac-app-runs-of-january-1"></a>**Mac app runs of January 1**, all on `82ca36e7` and this M6, private.
  - Smoke: 18 of 18 journeys (`macos-xcui-smoke-20270101-052953-38bc021f`). The frames of the player, of generation and of its errors were reviewed without a finding.
  - Benchmark: 29 of 29 takes without a warning or an underrun (`macos-xcui-benchmark-20270101-045342-039a1b3c`). Warm takes need 0.22 to 0.25 of their
    length, short ones 0.29 to 0.36. The app holds 238 to 351 MB, and the GPU peaks at 1.9 to 2.1 GB.
  - `perf`: 12 of 12 scenarios without a warning (`macos-xcui-perf-20270101-051800-0213f891`). Two earlier runs failed and are kept. In
    `macos-xcui-perf-20270101-041843-a3175cf3` the app quit before the probe wrote its last half second, and the tests now wait for it. In
    `macos-xcui-perf-20270101-050430-07ece891` two notifications arrived during the History search, and XCUITest walked the whole window for each. Turn on a Focus before this lane.
- **From the preview to the finished take.** The card stays and turns into the finished take in place. The sound output now starts in the background,
  so the window no longer stands still when a preview begins. The longest stall of a take fell from 139 to 23 ms in the median and from 291 to 162 ms at most, and the
  sound begins 0.41 instead of 0.63 seconds after Generate. Vocello also lets the output go after a take. It held it until the next one, also in 3.2.1, and so kept the Mac
  awake. Sampled every second over two journeys, it was held only while a take played. The iPhone card has the same switch without a run on a phone.
- **Live preview at every speed.** On December 31 the maintainer asked for a preview that suits devices much slower and much faster than
  real time. Both apps now start it when the audio lasts to the end of the take, or at 12 seconds of audio, and let a long take on a slow
  device pause only where the speech pauses ([how](ARCHITECTURE.md#9-cross-platform-sharing)). No sample of a take changes. In a replay of 126
  recorded takes at the speed of the iPhone 14 Pro (1.45), takes of 12 to 30 seconds paused in 9 percent of the cases instead of 42. Longer ones
  start after 18 seconds instead of 12, pause 1.3 times instead of 1.7 and are silent for 14 seconds instead of 20, always between phrases. Fast
  devices start as soon as before, and in half that time from the second take of a mode. The engine now tells the player when a stream has
  ended, so the last phrase no longer waits until the file is marked and checked. Unit tests drive the player at these speeds, and with the
  changed code the CLI gave the samples of 3.2.1 in 9 of 9 recordings from seven requests (`r400-10-product-dec28-01`, `preview-dec31-02`).
  The maintainer listened to it in the Mac app on January 1 and found nothing wrong. It has not run on a phone.
- **Still open from the iPhone app.** Correct the comments
  in `IOSMemorySnapshot.swift` and `IOSAppBootstrap.swift` that still give the memory peak of the first Metal 4 path.
- **UI tests on the iPhone.** The seven tests of three smoke runs have passed on the changed app, on December 30 with `11c1ce65` and `49f2fee1`
  (documents only between them) and the iPhone 17 Pro with iOS 27.3.1. Leaving the app during a warm-up
  (`ios-xcui-smoke-20261230-225530-20a19040`) and during a take (`ios-xcui-smoke-20261230-225719-23ca75d5`) passed. The full run
  (`ios-xcui-smoke-20261230-225835-e3e26d9a`) passed 3 of 4 tests: the main journey with its cancellation and memory pressure, record
  then play, and the long-form project. The Studio layout test failed. The log shows a notification banner over the mode switch when
  the test tapped Design, and the mode did not change. That run stays a failure. The test passed when it was repeated alone
  (`ios-xcui-smoke-20261230-232040-048354f1`), so no single full run has passed yet. No run left a new crash report.
- **iPhone app.** It speaks through `ExactSynthesizer` and `ExactAudioSeal`, as the Mac app does. It carries their two
  shader bundles and shows MLX's licence notice. The first Metal 4 path, which matched 0 of 22 delivered recordings,
  stays in the package and runs in no product.
- **On a real iPhone.** Before that change a private build of the iPhone app ran the exact path on an iPhone 17 Pro with iOS 27.3.1 and the Speed
  models. It gave the samples of signed 3.2.1 in 171 of 171 readings, 49,356,480 samples, with its neural accelerators on and again
  with them switched off: 156 takes in every mode and ten languages and the 15 segments of the long texts. It refused the same two
  requests. The committed app (`1000c27b`) gave the samples again in all 67 takes of its measurement, 13 different readings.
- **What the iPhone found.** At first 2 of the 171 readings differed, by 1 in 0.3 percent of their samples. The GPU of this iPhone
  takes FP32 numbers below 2^-126 for zero, and the M6 keeps them. In the recurrent layers of the watermark such a number can
  decide how a sum rounds. Since `33c82646` these layers hold their numbers raised, which gives the bits of the M6 on both. Of 27
  maths functions over every FP32 input only `fast::tanh` also differs, and no exact kernel uses it.
- **Through the product.** `vocello` delivers the same samples as the signed 3.2.1 CLI in 196 of 196 recordings,
  72,504,557 samples, on this M6: every mode, ten languages, long texts with their segments and joined files, batches and
  takes without streaming. It refuses the same requests for the same reasons. The new watermark layers gave all of them again.
- **In the Mac app.** On December 29 the full UI smoke run passed on `6da4aec2`, 17 of 17
  (`macos-xcui-smoke-20261229-235541-99c13794`), the first run of the app with this engine. Six of its takes have the samples of
  3.2.1, 4,932,480 samples: a designed voice and its clone against signed 3.2.1, and four long-form segments against a 3.2.1 built
  from the tagged source. The app keeps no project seed, and only a source build can speak a single segment with a chosen seed.
  That build first gave the samples of signed 3.2.1 for an ordinary take.
- **One reference for every device.** 3.2.1 itself differed between chips. The engine makes the
  choices of 3.2.1 with neural accelerators everywhere, and ordinary kernels follow the arithmetic of the accelerators on chips
  without them. With the accelerators of this M6 switched off, the finished CLI still gives all 196 signed recordings.
- **Its cost.** With its accelerators off, this Mac needs 3 to 4 percent more time for a take. That is still 19 to 21 percent
  less than 3.2.1 needs with them.
- **M1 and M2.** Their compiler refused one of the new kernels, and this Mac could not show it. Apple's offline translator did.
  The kernel is changed, every kernel asks for the threads it needs in a group, and a package test now compiles all ordinary
  kernels for M1 to M4, and since December 30 for iPhones before the A19.
- **Limits.** Four GPUs have confirmed it, an M6 and those of an iPhone 14 Pro, 17 Pro and 18 Pro. No M1 to M5, A17 Pro or A18 has
  run it. Apple's compiler counts M1 and M2 to the same design as the A16. Six takes of the Mac app were
  compared. Each language has few readings. Speed, memory and energy are measured on this Mac and
  that iPhone only.
- **Next.** The [release of the Mac app and the CLI](#release-of-the-mac-app-and-the-cli). For iOS afterwards, listen to the live preview on an iPhone, best on a slow one. For a lower minimum iPhone see the [eligibility rules](reference/ios-device-testing.md#hardware-eligibility-for-the-lower-floor-experiment). The [plan](reference/claude-takeover-plan.md#maths-functions-of-older-gpus) has the steps.
- **Decision the maintainer still holds.** Each step of the release.
- **Cost.** Through the finished CLI on this Mac, against signed 3.2.1: 22 to 23 percent less time (RTF 0.218 to 0.220), a
  quarter less GPU energy, the first audio 24 to 45 percent sooner, and at the peak of a warm take 174 to 188 MiB instead of
  2,323 to 2,831. That footprint leaves out the model files. With them, a take locks about 2.0 GiB of
  the Mac's memory, and 2.0 to 2.4 GiB with 3.2.1. Against the first Metal 4 path it takes up to 4 percent more time and 42 to 44 percent less GPU energy.
  Earlier notes called it 4 to 6 percent faster than that path. They were wrong, because that path had been measured with a
  build that is not optimized. See the [table](reference/claude-takeover-plan.md#cost-of-the-exact-path-on-the-mac).
- **Cost on the iPhone.** On the iPhone 17 Pro, against the first Metal 4 path: 6 to 9 percent less time (RTF 0.406 to 0.416),
  a peak footprint of 188 to 211 MiB instead of 247 to 369, and live playback can start after 0.6 to 0.8 seconds instead of 1.4
  to 1.5. In seven minutes of speech without a pause it takes 13 to 17 percent less time, and the whole phone uses 9 percent less
  battery energy. 3.2.1 was not measured there with the same requests. See the
  [table](reference/claude-takeover-plan.md#cost-of-the-exact-path-on-an-iphone).
- **Security scan.** `release.yml` needs `security.yml`. It [passed](https://github.com/PowerBeef/Vocello/actions/runs/52632264789)
  on `b34ae356` on December 29 with no findings, the first time since the Metal 4 package arrived. The Swift job builds with
  Xcode 26.6, because CodeQL still needs Swift 6.3, and it covers all 34 Swift files of the engine package.
- **Short and long voices.** 3.2.1 speaks from 1,280 samples (0.053 seconds) of voice on and takes at most 2 minutes. So does the
  exact path: 38 of 38 takes with voices of 0.053 to 119 seconds match on this Mac. With its accelerators off, 22 of 22 with
  clips of 0.2 to 0.9 seconds and voices of 61 to 119 match too. Shorter samples are refused by both.
- **Decoding steps.** Every device takes 4 frames, then 8, or 4 for a Built-in Voice. 3.2.1 started with 7 on iPhones and on Macs
  with up to 10 GB of memory, so there it could give slightly other samples than the reference. `vocello bench` names no streaming interval, so its takes use steps of 5 frames. 16 of 16 match, with the
  accelerators on and off.
- **Model version.** An app on an 8 GB Mac prefers the smaller Speed models and other Macs the Quality models, as before. The same
  take needs the same version.
- **Older evidence.** Until December 28 the engine followed 3.2.1 on the same kind of chip and matched every reading made with the
  kernel choices of other chips. That code is in Git at `ef9649d9`.
- **What was compared.** Every 16-bit sample and the length. A file also carries its creation date, so whole files always
  differ. Text planning, sample preparation, silence trimming, the limiter and joining are the product's own code,
  unchanged since 3.2.1.
- **What the exact path refuses.** Settings that 3.2.1 did not have or that no shipped app used: greedy sampling, top-p,
  min-p, a decoder window, other voice preparation and other decoding steps.
- **What went with it.** No product writes a decoder cache any more, and the bridge no longer frees the watermark weights
  before a Clone, because the exact watermark keeps none. `runtimeProfileSignature` is `metal4-exact`. Records of the first
  path say `metal4-native`, and the two never compare. The iPhone probe keeps only `--observe feedback`, because the exact
  path makes a frame in one submission and records no prompt digest.
- **Goal for 4.0.** The exact path, as fast, light and stable as it can be without changing a sample, with the same samples
  on every supported device. The neural accelerators are used wherever a device has them, and older devices stay supported.

### Working state

- **Product.** Keep 3.2.1 public until the release of 4.0 is approved. Keep the seeds fixed. After a change to an `Exact*` file repeat the
  comparison under a new name, and follow RF-57 for any other change of product samples.
- **Output check.** The [independent comparison](reference/telemetry-and-benchmarking.md#compare-shipped-321-with-current-metal)
  passed on `33c82646` with signed 3.2.1 and the optimized CLI (`r400-10-exact-dec30-01`). All 22 delivered pairs have the
  same samples, and each engine repeated itself in 8 of 8 repeats. Both refused the long Korean script twice, at the same
  segment and for the same Fast QC reason. The segment saved before has the same samples, and only 4.0 keeps an index
  beside it. The first Metal 4 path matched 0 of 22 there.
- **Saved evidence.** All 8,122 entries in 45 parity studies verified on December 26. Keep
  `r400-10-recorder-dec26-02`, `-03` and `-04` (every recorded 3.2.1 operation),
  `r400-10-aot-dec26-04` (kernel replays), `r400-10-port-dec26-01` to `-09` (each ported part, free
  runs, and in `-07` the 3.2.1 codes), `r400-10-port-dec27-01` to `-21` (decoder steps, text to finished audio, new voices, the other modes, other chips, languages, long texts, takes over 81 seconds, the languages again on macOS 27.3.1, then kept voices), `r400-10-port-dec28-01` (takes without streaming), `-02` (every recording above in one list, compared after each change), `r400-10-speed-dec27-01` and `-02` (speed and memory, then the start of a Clone),
  `r400-10-speed-dec28-01` (scheduling), `-02` (final speed, memory, energy and many takes in a row), `r400-10-long-dec28-01` (memory of a long reading), `r400-10-upsample-dec28-01` (drafts of the decoder's joined steps), `r400-10-seal-dec28-01`, `r400-10-draw-dec28-01` and
  `r400-10-cache-dec28-01` (the watermark, the one-kernel draw and the cache growth), `r400-10-chips-dec28-01` (joined kernels compiled for older GPUs),
  `r400-10-product-dec28-01` (all recordings through the CLI), `r400-10-nine-dec28-01` (short prompts and 8 GB Macs), `r400-10-bench-dec28-01`
  (`vocello bench`), `r400-10-lengths-dec28-01` (short and long voices), `r400-10-encoder-dec28-01` (values inside the voice analysis), `r400-10-silence-dec28-01` (a silent window never stops a take),
  `r400-10-speed-dec28-04` (speed, memory and energy of the finished CLI), `r400-10-emulate-dec28-01` (the accelerators' rounding on ordinary GPU cores), `r400-10-app-dec29-01` (takes of the Mac app), `r400-10-iphone-dec29-01` (the iPhone 17 Pro: every recording, the maths functions and the source of the test app), `r400-10-iphone-speed-dec30-01` (speed, memory and battery use of the iPhone app against the first path), `r400-10-reference-dec29-01` (the one reference in the engine: checks of its kernels, recordings and speed with the accelerators on and off), `r400-10-f0-text-body-dec24-01` (saved arrays and the latest `metal.patch` and `mlx.patch`),
  `r400-10-f0-three-dec24-01` (predictor control), `r400-10-f0-text-wide-dec24-01/wide.patch` and
  [both archive sets](reference/privacy-storage.md#safe-cleanup-and-recovery).
- **Replay builds.** The two [warm slots](reference/development-workflow.md#private-replay-builds) use
  2.47 GiB of the 5 GiB budget. The tagged package seed is
  `build/private/qc/r400-10-f0-layers-dec23-01/mlx`. A cold build needs 23 GiB free. Check
  `scripts/dev.sh storage` first.
- **CI.** The last complete pass is [`f79fd70f`](https://github.com/PowerBeef/Vocello/actions/runs/52935026007) on December 31. In the
  [nightly run](https://github.com/PowerBeef/Vocello/actions/runs/52960677888) after it the four required jobs passed. GitHub had no Mac for three jobs that only report.
  Reruns need explicit approval.
- **Device.** The iPhone 17 Pro has the ordinary development build of `49f2fee1` again, with the exact engine. Reuse compatible device
  baselines.
- **Open causes.** Korean omissions and Mandarin slowdown remain unexplained. See the
  [root cause classifications](reference/metal4-speech-root-causes.md) and the
  [research review](reference/metal4-speech-diagnosis.md).
