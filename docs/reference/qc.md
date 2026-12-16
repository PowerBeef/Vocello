---
status: active
owner: release-qa
reviewed: 2026-12-16
summary: Offline QC v2 coverage and calibration, RF-57 paired and exact Metal 4 screens, and separate RF-72 advisory evidence.
sourceOfTruth:
  - scripts/qc.py
  - scripts/qc/confirm.py
  - scripts/qc/language.py
  - scripts/qc/lanes.py
  - scripts/qc/multimodal.py
  - scripts/qc/multimodal_audio.py
  - scripts/qc/review_contract.py
  - scripts/qc/review_queue.py
  - scripts/qc/review_content.py
  - scripts/qc/review_cost.py
  - scripts/qc/review_shortcut.py
  - scripts/qc/review_coverage.py
  - scripts/qc/input_report.py
  - scripts/qc/long_phones.py
  - scripts/qc/fleurs.py
  - scripts/qc/delivery.py
  - scripts/qc/speech_controls.py
  - scripts/qc/wave_controls.py
  - scripts/qc/waveform_events.py
  - scripts/qc/linguistics.py
  - scripts/qc/tone_boundaries.py
  - scripts/qc/speaker_controls.py
  - scripts/qc/speaker_gallery.py
  - scripts/qc/speaker_changes.py
  - scripts/qc/speaker_intervals.py
  - scripts/qc/acted_controls.py
  - scripts/qc/cue_controls.py
  - scripts/qc/voice_plan.py
  - scripts/qc/voice_rotation.py
  - scripts/qc/voice_render.py
  - scripts/qc/voice_measure.py
  - scripts/qc/voice_pairs.py
  - scripts/qc/voice_rivals.py
  - scripts/qc/register_panel.py
  - scripts/qc/combined_design.py
  - scripts/qc/voice_matrix.py
  - scripts/qc/crossed_clone.py
  - scripts/qc/clone_repeats.py
  - scripts/qc/clone_language.py
  - scripts/qc/language_probe.py
  - scripts/qc/recurrence.py
  - scripts/qc/repeat_controls.py
  - scripts/qc/repeated_reading.py
  - scripts/qc/reading_paths.py
  - scripts/qc/japanese_moras.py
  - scripts/qc/japanese_nuclei.py
  - scripts/qc/japanese_check.py
  - scripts/qc/hint_controls.py
  - scripts/qc/wording_controls.py
  - scripts/qc/word_locations.py
  - scripts/qc/word_evidence.py
  - scripts/qc/sound_choices.py
  - scripts/qc/sound_likelihood.py
  - scripts/qc/regional_controls.py
  - scripts/qc/regional_panel.py
  - scripts/qc/regional_likelihood.py
  - scripts/qc/regional_reference.py
  - scripts/qc/instruments.py
  - scripts/qc/review_panel.py
  - scripts/qc/listen.py
  - scripts/qc/listener/index.html
  - scripts/qc/listener/listen.css
  - scripts/qc/listener/listen.js
  - config/qc/listening-studies.json
  - scripts/qc/review_reserve.py
  - scripts/audio_qc_script_pool.py
  - scripts/qc/review_bridge.py
  - scripts/qc/bridge_render.py
  - scripts/qc/project_evidence.py
  - scripts/qc/korean_block.py
  - scripts/qc/korean_content.py
  - scripts/qc/korean_sections.py
  - scripts/qc/korean_cuts.py
  - scripts/qc/korean_rejoin.py
  - scripts/qc/korean_voice.py
  - Tests/VocelloCoreTests/LongFormRejoinTests.swift
  - scripts/qc/korean_panel.py
  - scripts/qc/speech_trace.py
  - scripts/qc/speech_dynamics.py
  - scripts/qc/text_influence.py
  - scripts/qc/japanese_timing.py
  - scripts/qc/japanese_pitch.py
  - Tests/VocelloCoreTests/Metal4TextInfluenceTests.swift
  - scripts/qc/clone_support.py
  - scripts/qc/clone_contrasts.py
  - scripts/qc/clone_isolation.py
  - scripts/qc/clone_speaker.py
  - scripts/qc/clone_choices.py
  - config/qc/clone-speaker-v1.json
  - scripts/qc/clone_identity.py
  - scripts/qc/clone_panel.py
  - config/qc/clone-isolation-v1.json
  - scripts/qc/numeric_sequence.py
  - Tests/VocelloCoreTests/Metal4SpeechTraceTests.swift
  - scripts/qc/bridge_analysis.py
  - scripts/qc/bridge_panel.py
  - scripts/qc/bridge_japanese.py
  - scripts/qc/bridge_phonemes.py
  - scripts/qc/bridge_segments.py
  - scripts/qc/long_form_spans.py
  - scripts/qc/speech_cache.py
  - scripts/qc/speech_support.py
  - scripts/qc/text_coverage.py
  - config/qc/review-bridge-v1.json
  - config/qc/review-japanese-v1.json
  - config/qc/review-reserve-v1.json
  - config/qc/multimodal-rubric-v2.json
  - scripts/quality_screen.py
  - scripts/lib/quality_parity.py
  - config/quality-screens.json
  - config/qc/models.json
  - config/qc/detectors.json
  - config/qc/thresholds-v1.json
  - config/qc/thresholds-v2.json
  - config/qc/multimodal-rubric-v1.json
  - benchmarks/qc/eval-v1.json
  - benchmarks/qc/eval-v2.json
  - benchmarks/qc/multimodal-eval-v1.json
---
# Audio QC v2

QC v2 is the local audio QC harness, rebuilt on 2026-10-01. It produces diagnostic evidence;
calibration and qualification apply to individual dimensions and exact scoring identities:
- a few strong specialist models score every take: two speech recognition (ASR) families, two phone recognizers and a G2P; for clones only, two pitch trackers and a speaker embedder;
- small detectors turn their outputs into flags with time-localized evidence;
- some detectors have historical human-read-speech calibration (controls), measuring unusualness rather than request compliance; clone register/identity and accent/local phonation acceptance remain unqualified;
- the former [chat confirmation](#chat-confirmation) protocol collected human labels. It is
  closed for the 3.x program. Do not send clips or infer a human judgment from a machine score.
- once labels accumulate, thresholds can also be fitted on them and evaluated out of fold, once per label set (see [Supervised fit](#supervised-fit-when-labels-accumulate)).

The maintainer cannot label a hundred clips by ear, so on 2026-10-05 the calibration moved from labels to human controls; the supervised fit stays for later.

**Historical evaluation (2026-10-06): report-only diagnostic.** Thirty-nine blind confirmations (confirm-1 to confirm-7, `benchmarks/qc/eval-v1.json`) did not establish useful defect discrimination. Flagged takes were unusable 9 of 29 times (31%, 95% bounds 15-51%): lone flags 4 of 16 and agreeing flags 5 of 13. Unflagged takes shuffled in blind were unusable 2 of 5 times. About a third of the decisive judgments in this enriched heard sample were unusable; this is not population prevalence. What makes a take unusable to the maintainer (a whispered syllable, a false start, over-linking, delivery, a heavy accent) can sit inside the human range, while the detectors mostly catch accent and pacing the maintainer often accepts. Those historical warnings meant "unusual for human read speech", not "defective"; no release decision leans on them. The maintainer closed the confirmation work there, and on 2026-10-13 chose not to listen to 3.x takes at all: 3.x (3.0/3.1/3.2) take quality is screened by machine for gross failures only (RF-14, RF-15), and subtle defects ship as a documented known limitation. The product follow-ups are open roadmap items. The October 10 contract below governs current coverage and qualification.

QC v2 core processes audio locally on the Mac, one model at a time. The `mlx` Python
environment serves offline ASR independently of the Metal 4 product runtime. Model weights
stay out of Git. The [RF-72 protocol](#multimodal-audio-qc-complement-rf-72) is separate.

**October 10 remediation:** `flags/2` separates execution, input coverage, qualification and
per-dimension decisions. A successful run is not audio-quality acceptance. Strict `gate` exits
**4 (`NOT_ASSESSED`)** when required evidence or a qualified decision boundary is missing, stale
or incomplete. Exit 0 means only that the lane's required dimensions are assessed and passed;
it does not establish native accent, naturalness or emotion compliance. Failures remain 1,
execution errors 2 and qualified warnings 3. `--legacy-exit` explicitly requests historical
0/1/2/3 exit behavior; its report still discloses coverage and cannot grant quality acceptance.

Scoring identity includes coverage and narrow phonetic evidence code. The December 13
recalibration in `thresholds-v2.json` used all 1,600 original recordings with the same
speaker-family split, 0.99 quantile and minimum of 150 per language. All 56 detector and
language tables, cutoffs and check results agree with v1. The optional generated-pool
rates are absent because those original paths expired. Japanese and Russian still lack
human controls. Preserve historical hashes and pair each new calibration with its own
evaluation.

`benchmarks/qc/eval-v2.json` pairs the committed v2 thresholds with the same 39
historical confirmations across seven batches. All five evaluators completed on the
hash-verified copies. The detector results and agreement counts match v1 exactly.
Of the 56 detector and language combinations, 34 can warn and 22 remain report-only.
None can issue a calibrated failure. This replay adds no new listeners or independent
judgments. A complete replay alone cannot qualify a decision boundary.

The 2026-10-10 generation quality investigation (archived in git history) explains
the calibration, domain and human-confirmation limits.

Clone reports retain signed output-minus-reference register offset, two-tracker agreeing voiced
duration/coverage and pitch ranges, plus speaker similarity. French reports retain original IPA,
strict local substitutions/insertions, two-recognizer agreement and vowel/sonorant energy and
periodicity. They automate evidence collection; recognizer agreement is not proof of accent,
whisper or liaison defects. All supported French varieties remain acceptable unless the request
explicitly specifies a variety. These new evidence views are uncalibrated and abstain from
automatic acceptance.

### Installed-model perceptual evidence

Each new run also retains `perceptualEvidence` in `features.json` and a separate
`events.json` (`vocello.qc.events/1`). `report --json` reads these artifacts without
inference. Historical runs are preserved; a cache-only recomputation receives a new run ID.
For cache-only analysis, use `check_cache_only_host` from `scripts/lib/host_preflight.sh` to record
host load/pressure without a hard stop. Worker ownership and native serialization remain checked.
The ordinary quiet-host guard still applies to inference/generation and performance/memory lanes.
The additional source files participate in scoring identity, invalidating old calibration
for the new implementation without rewriting historical thresholds.

For a compact diagnostic view run `scripts/dev.sh qc report --run RUN_ID --summary`.
It emits JSON counts by required detector and coverage reason, with effective execution,
coverage, decision and current scoring identity. It omits take identifiers, transcripts,
paths and per-take diagnostics. A successful report means the evidence was readable.
Use `scripts/dev.sh qc gate --lane LANE --run RUN_ID --json` for the strict exit code.
The summary never runs inference, changes calibration or grants acceptance.

Use the repository-selected installed Python for direct QC commands when the ambient
`python3` lacks NumPy. This selects an existing interpreter; it does not install anything:

```sh
QVOICE_QC_PYTHON="$(python3 scripts/select_python.py)"
"$QVOICE_QC_PYTHON" scripts/qc.py report --run RUN_ID --json
"$QVOICE_QC_PYTHON" scripts/qc.py qualify --panel PRIVATE.json --runs RUN_ID --json
```

French pronunciation evidence keeps original IPA, narrow alignment and single-witness
localized candidates separately. Bounded CTC path scoring compares canonical expected phones,
explicit G2P optional variants and any reviewed full paths in the private take's
`pronunciationAlternatives` array (`{id, phones, reason}`). It reports inventory gaps,
constrained versus greedy sequence fit, posterior entropy and expected-phone timing windows.
Those windows come from canonical CTC occupancy even when no greedy error was emitted;
they are approximate model timing, not forced-alignment truth. A plausible alternative does
not certify pronunciation or excuse a defect. Missing posteriors, unsupported phones,
impossible paths and work limits produce explicit unavailable evidence.

`qc.acoustics` adds a NumPy-only autocorrelation pitch witness, spectral flatness, tilt,
band ratios and a cepstral peak contrast (`medianCepstralPeakContrast`) on expected windows, recognized windows and a uniform
discovery grid. The cepstral statistic is a precisely defined descriptive contrast, **not
calibrated CPP or a clinical/phonation score**. Full-frame crop support, silence, short
intervals, bandwidth limits and reference compatibility are retained. A low periodicity
or high flatness measurement alone cannot identify whisper, devoicing or an inserted syllable.
Strict expected-phone crops remain unavailable when shorter than the analysis support.
Separate `expectedContextWindows` inspect 120 ms around a phone's timing center, cropped to
the audio bounds; they disclose target timing, recognizer provenance and neighboring-phone
contamination. A contextual measurement cannot be attributed to the target phone alone.
The analysis bounds duration, array sizes, frame batches and window counts; it does not
download or run another model. Existing two-tracker Clone register and speaker identity
remain separate from this third pitch witness. Native accent and emotional intent explicitly
remain not assessed.

`qc.candidates` adds two report-only acoustic producers. `phonation-anomaly` nominates
low-periodicity, noise-like frames near canonical vowel/sonorant windows, including windows
with no recognizer error. Each target needs joint signal/spectral support; unsupported targets
abstain and mixed coverage is partial. Acoustic support extends into neighboring phones.
`short-fragment` scans the full WAV at 20 ms support/5 ms hops for isolated 20–200 ms energy
bursts, then checks coverage against either phone inventory with a 20 ms margin. It does not
require a phone error or treat missing F0 as zero. Missing inventories yield partial coverage;
aligned bursts are counted separately. Clicks, breaths, ordinary transitions and expected
contextual devoicing remain confounds. Fixed extraction settings in each result are uncalibrated,
not quality thresholds. Both producers bound duration (120 s), alignment windows (2,048),
candidates (128) and target provenance (16 per candidate).

`qc.boundary` exports French `boundary-pronunciation` candidates for vowel-bearing insertions
at verified narrow word joins, including a disclosed optional-suffix heuristic of at most two
phones. A canonical optional vowel cannot appear as an insertion. A private take may therefore
provide `boundaryPronunciationHypotheses`: full reviewed paths with `id`, narrow canonical
`boundaryIndex`, `phones`, `reason` and `provenance` (`kind: human-reviewed`, `sourceSHA256`,
`annotationId`, opaque `reviewerId`, `targetVariety`). Changes must stay within two canonical
phones of that join. A timed canonical vowel omitted by a reviewed path becomes a descriptive
`reviewed-boundary-vowel-disagreement`. Caller-supplied provenance must be bound to authentic
annotation bytes; structural validation alone does not authenticate a reviewer. No hypothesis
is invented from a broad historical label. Missing reviewed paths remain explicitly unavailable
in producer coverage; complete canonical insertion coverage does not establish reviewed coverage.

Events retain per-producer coverage, candidate provenance and uncertainty. Invalid intervals or
export truncation downgrade that dimension to partial and record losses. These three new class
names are **not aliases** for `devoiced`, `stutter` or `mispronunciation`. Existing semantic labels
cannot qualify them without independently reviewed matching definitions and protected examples.
Zero nominations, or complete input coverage, never implies absence of an audible defect.

Posterior loading accepts only the exact audio/model cache filename, rejects symlinks and
unsafe/malformed or oversized NPZ members, disables pickle, and records the bytes read.
Older runner JSON does not attest the posterior digest: the recorded digest identifies the
observed cache bytes, not an original inference receipt. Audio and current runner identities
are checked by the normal lane before feature extraction.

### Held-out event evaluation

The 2026-10-10 retained regression-panel experiment (archived in git history)
recovered three timed human annotations on the exact Dylan WAV from private `batch-1`. It is an
already exposed training example, not held-out truth. Later whole-clip confirmations do not supply
complete local-defect negatives. Acceptable French comparisons produce as many generic candidates
as objectionable examples, and the marked false start has no overlapping exported event. Preserve
these distinctions when building panels; a candidate count or class-agnostic overlap is not detection.

`qc.py qualify --panel PRIVATE.json --runs RUN_ID ... [--name NAME] [--json]` evaluates
retained candidates against a private `vocello.qc.panel/1` manifest. It writes an immutable
private report under `build/private/qc/qualification/`; it never modifies thresholds or
acceptance levels. Panel creation requires observed annotations, not detector-generated labels.
Repeated events of the same class are permitted. Zero candidates cannot establish quality
acceptance, and missing/unsupported evidence is an abstention.

A panel binds `id`, `purpose` (`challenge` or `deployment`), exact `scoringSHA256`,
`models` (each role's `id` and `runnerSHA256`), `annotationProtocolSHA256`, `classes`,
`policy` (`minimumIntersectionOverUnion`) and `policySHA256` (SHA-256 of canonical policy JSON).
Each take binds `token`, `audioSHA256`, `split` (`train`, `calibration`, `heldout`),
`groups` (`speaker`, `reference`, `source`, `prompt`, `derived`), `origin`
(`human-observed` or `synthetic-control`), per-class `labelCoverage` (`complete`,
`positive-only`, `uncertain`, `unreviewed`), and `events` (`id`, `class`, `start`, `end`).
Use opaque private group IDs; reference may be null only for a take without a reference.
Reuse of a group or audio across splits is rejected. The policy's overlap setting defines
annotation matching, not a defect threshold. Exported observation classes are `pronunciation`,
`phonation-anomaly`, `short-fragment` and `boundary-pronunciation`; semantic defect classes and
native-accent/intent evidence remain unavailable for automatic acceptance.

Evaluation verifies WAV identity/duration, exact scoring/model/policy bindings and bounded
event intervals, matches predictions to labels one-to-one, and reports class metrics and
coverage on held-out takes. Challenge panels describe their enriched sample; they do not
estimate deployed prevalence. Unreviewed or positive-only annotations cannot supply verified
negative examples. Every report remains `not-qualified`: eventual release acceptance still
requires representative, independently labeled failures and clean controls, uncertainty and
slice analysis, declared tolerances, and a separately reviewed policy change. The existing
supervised `fit` path now learns each fold's normalization from that fold's training rows;
all-data transforms are used only by the final all-data fit.

## Why v2

The v1 harness missed defects the maintainer heard at once: clone pitch drift, cut-offs, accented French and the broken syllables of `fr-0101--dylan`. Its synthetic injectors often did not carry the defect they were named for, so detectors qualified on positives that were not positive. Its pitch tracker, pYIN, dropped voicing across pitch steps, the very breaks it was meant to find. No judge measured phonemes, so the ASR families turned stutters and mispronunciations into plausible words. V2 introduced human-reference calibration and listening confirmation for selected detectors; that does not qualify every required dimension. Current scoring changes invalidate historical calibration until a new qualified threshold/evaluation identity is established.

## What v2 measures, and from which report

QC v2 keeps only what the external reviews recommend:
- **The "Voice Clip QA" report on `fr-0101--dylan`:** the signal measures (loudness, peaks, dropouts, clipping), the pauses and the ending.
- **Its guidance:** a second transcription family with consensus (Qwen3-ASR beside Whisper large-v3), sound-level scoring of the transcripts, and per-language pace and pause norms. It leaves accent and naturalness to a human listener, so no detector measures them.
- **The "Review and Fixes" code review:**
  - two phone recognizers that must agree (ZIPA and wav2vec2-espeak), against expected phones from espeak-ng and PanPhon;
  - quiet-frame pauses, and a pause tested on its own (the excerpt test);
  - the ending as a trimming check, with cut-offs judged from content;
  - human controls, labels first, and out-of-fold evaluation.

QC v2's core detectors never call an LLM. The maintainer's October 2
evaluation found an earlier cloud judge unreliable for defect detection.
Audio models can lean on the words more than the voice. The separate
[RF-72 workflow](#multimodal-audio-qc-complement-rf-72) prepares tasks and
checks results locally. Asking Gemini to review audio through Antigravity
sends it to Google and needs explicit authorization. Its results are advisory.

Pitch and speaker identity are kept for clones only, by the maintainer's decision of 2026-10-02: FCPE and SwiftF0 measure a clone's register against its reference clip, and ReDimNet2+ its similarity to it.

The 12 label classes cover more than the detectors measure (mispronunciation, tonal collapse, a devoiced syllable, and pitch or voice changes outside clones): what no detector measures is caught by the labels and by listening.

## Commands

All commands go through `python3 scripts/qc.py`.

| Command | What it does |
|---|---|
| `models list [--json] [--verify]` | Lists the registered models with their role, memory, size and whether they are fetched. |
| `models fetch --model ID … \| --all [--role primary\|fallback\|alternate\|any] [--seed-dir DIR …]` | Downloads the pinned files over HTTPS and verifies their size and SHA-256. `--seed-dir` first hard-links (or copies) any local file with the same digest. |
| `models verify [--model ID …]` | Re-hashes the fetched files. Reports missing, mismatched or unextracted ones. |
| `models prune --dry-run\|--yes` | Lists (`--dry-run`) or removes (`--yes`) `models/<id>/` and `results/<id>/` under `build/cache/qc` for every id the registry no longer lists, and the retired llama.cpp runtime, with each path's bytes and the bytes its removal frees. It keeps the registered models, the G2P text cache (`results/g2p`), `work/` and the kept runtimes. It refuses while a run holds `run.lock`, and refuses a symbolic link or a path outside its directory, removing nothing. |
| `runtimes setup --runtime mlx\|onnx\|torch` | Builds a runner venv from `config/qc/runtimes/<name>.lock` and checks the direct pins. |
| `runtimes verify [--runtime …]` | Checks the venvs against their pins. |
| `label sample --runs <qc-takes runs…> --batch NAME` | Draws a listening batch. Defaults: `--size 96 --languages french,english --blind 0.1`, plus `--enrich-file`. |
| `label serve --batch NAME [--port 8765] [--rater ID]` | Serves the listening page on 127.0.0.1. `--acoustic-only-languages zh,ja,ko,ru` hides the script and the linguistic classes for those languages. `--rater` defaults to the protocol's rater; each rater keeps their own labels. |
| `label export --batch NAME [--rater ID]` | Summarizes one rater's labels: counts per class, severity and language, and intra-rater kappa from the blind repeats. |
| `run --takes <manifest or qc-takes run> --lane NAME [--models roles or ids]` | Scores the takes with the lane's models (see [Lanes](#lanes)), one at a time; `--models` limits which run now, and the rest come from the cache. Then it runs the excerpt test, the features and the detectors, and prints the run id. |
| `run --cache-only --takes <manifest> --lane NAME` | Rechecks audio digests and recomputes features/decisions using current-identity cached outputs only; never runs inference, G2P or the excerpt model test. Missing evidence stays unavailable. |
| `report --run ID --json` | Reads retained evidence, recomputes current coverage qualification and includes clone fidelity and narrow French local evidence; does not rerun models. |
| `qualify --panel FILE --runs RUN_ID ... [--name NAME] [--json]` | Validates a private held-out annotation panel against retained event artifacts and writes report-only candidate metrics; never promotes acceptance. |
| `language-bench takes --platform macos\|ios --run-id ID --plan PLAN --corpus CORPUS --diagnostics DIR [--wav-dir DIR] --output FILE` | Writes a lang-bench run's planned takes as a takes manifest, each WAV bound to the digest its generation published. |
| `language-bench evidence --run QC_RUN --output FILE` | Writes the two ASR families' recognitions of a QC run for the language publisher, with each take's two-family verdict. Exits 0 when every take met its outcome, 1 when one did not, and 2 when a recognition is missing. One family's language call alone does not fail a take both families transcribe accurately (BKL-23; the rule: `docs/reference/telemetry-and-benchmarking.md` §5.4). |
| `gate --lane NAME [--run ID] [--json] [--legacy-exit]` | Strict: 0 assessed pass, 1 detected failure, 2 execution/error, 3 qualified warning, 4 not assessed. A qualified failure retains precedence over incomplete coverage. Legacy mode preserves old exit behavior explicitly. |
| `queue --top N [--run ID] [--batch NAME]` | Writes the most suspicious unlabelled takes of a run as a label batch, which `label serve --batch NAME` opens. |
| `calibrate --controls <controls runs…> [--runs <generated runs…>] [--quantile 0.99] [--min-controls 150] [--reuse-reason TEXT]` | Calibrates the detectors on human recordings, with no label, and writes `config/qc/thresholds-v<N>.json` (`method: "human-reference"`; see [Calibration on human controls](#calibration-on-human-controls)). `--runs` adds the share of generated takes each reference would flag. |
| `confirm next --run ID [--n 5] [--languages french,english] [--name NAME] [--mix-agreement] [--unflagged K]` | Copies up to `--n` takes the run flagged under neutral names for the maintainer to hear, blind, and writes them as a confirm batch (see [Chat confirmation](#chat-confirmation)). Never a clone or a human control. |
| `confirm record --batch NAME --answers "1=x,2=u,3=?" [--classes "1=devoiced:severe,pause:moderate"]` | Records the answers as labels: `x` unusable, `u` usable, `?` unsure. |
| `fit [--batches …] [--runs …] [--rater ID] [--reuse-reason TEXT]` | The supervised path, for when labels accumulate: fits the detectors per script-family fold and on every label, and writes `config/qc/thresholds-v<N>.json`. |
| `eval [--thresholds FILE] [--batches …] [--runs …] [--rater ID]` | Evaluates a committed thresholds file once per label set and writes `benchmarks/qc/eval-v<N>.json`: a calibration on its human false alarms and the confirmations, a fit on every labelled sample take out of fold (see [Levels](#levels)). |
| `norms --takes <qc-takes runs…> [--min-count 100] [--dry-run]` | Measures per-language pause, pace and ending percentiles from the pool's audio and cached results, and writes `config/qc/norms-v<N>.json` (see [Per-language norms](#per-language-norms)). |
| `controls build [--sources <corpus>:<language> …] [--per-language 200] [--per-speaker 5]` | Writes a takes manifest of human read speech from the speaker corpora, each take marked `control`; score it with `run --lane controls`. The [corpora per language](#calibration-on-human-controls) cover eight languages. |
| `controls report --runs <controls runs…> [--generated <runs…>]` | Each detector's flag rate on the human controls (with bounds) beside the generated takes', and every feature's p50 and p90. |
| `multimodal` | Use `plan`, `prepare`, `ballots`, `panel`, `bridge`, `render-bridge` and `score-bridge` for [local development review](#local-review-loop). The separate advisory path provides `prepare-screen`, `prepare-q1`, `prepare-q2`, `workflow`, `aggregate`, `qualify` and `report`. |
| `listen --study korean --slot a` | [Open one private listening ballot](#private-listening-player) on the Mac. Append `--check` to verify it without a server or playback. |

## Models and runtimes

`config/qc/models.json` is the registry:

| Model | Role | Runtime | What it gives |
|---|---|---|---|
| `asr.qwen3-asr-1.7b` | `asrA` | mlx | Qwen3-ASR transcript and language. |
| `asr.whisper-large-v3` | `asrB` | mlx | Whisper large-v3 transcript and language. |
| `phones.zipa-large-crctc-500k` | `phones` | onnx | ZIPA phones with posteriors (GOP). |
| `phones.wav2vec2-xlsr-53-espeak-cv-ft` | `phonesB` | torch | wav2vec2 XLS-R espeak phones, the second recognizer. |
| `g2p.espeak-ng` | `g2p` | onnx | The script's expected phones (espeak-ng, PanPhon features). |
| `pitch.fcpe` | `pitchA` | torch | FCPE pitch track (clones only). |
| `pitch.swiftf0` | `pitchB` | onnx | SwiftF0 pitch track (clones only). |
| `speaker.redimnet2-plus` | `speaker` | torch | ReDimNet2+ speaker embeddings (clones only). |

Each model has:
- an id, a kind (`asr`, `phones`, `g2p`, `pitch` or `speaker`) and a role (`primary`, `fallback` or `alternate`; every registered model is primary);
- its runner module (`qc.runners.<name>`) and runtime (`mlx`, `onnx` or `torch`);
- its license, notice and memory budget, and a `version`;
- its pinned sources:
  - a main `source`;
  - optional `dependencies` (`[{name, source}]`), stored under `models/<id>/deps/<name>/`;
  - optional `code`, stored under `models/<id>/code/`.

Source hosts:
- `huggingface`: repo and 40-hex revision;
- `github-raw`: repo, commit and per-file pins;
- `github-archive`: one codeload tarball, extracted with absolute paths, `..` and links refused.

Fetch follows redirects only to that host's own domains. Each file streams to a `.part` file, is checked, then moves into place. The free disk must cover the download plus 2 GB.

A runner runs as a subprocess with its runtime's python, from the repository root:

```sh
<runtime python> -m qc.runners.<name> --job <job.json>
```

`PYTHONPATH=scripts` is set, and Hugging Face offline mode is forced.

The host:
- sends only the takes whose results are not cached yet;
- samples the peak RSS of the runner's process tree every 0.5 s;
- enforces a timeout;
- stages results in a unique private job directory, checks the expected records,
  phone archives and pronunciation files, then moves dependencies ahead of their JSON;
- appends each run's peak memory and timing to `results/<id>/runs.jsonl`.

Exit 0 requires a complete job. Exit 1 allows per-take errors or missing takes
under the runner protocol. An abort, timeout, inconsistent exit or invalid file
set leaves the new results in private job storage and out of the shared cache.
Keep the failed job and its log. Use a fresh run ID and record the reason
before repeating work. These are subprocess exits, separate from the QC gate.

Only one `qc.py` run holds `build/cache/qc/run.lock` at a time.

The QC venvs use the standalone CPython copy (`cpython-3.14.4+20260414`), copied from the v1
cache on first setup if available. A fallback interpreter must match the same target.
The target is macOS arm64, CPython 3.14.4, pip 26.0.1 and libsndfile 1.2.2. Direct inputs in
`config/qc/runtimes/<name>.txt` must agree with the full hash-locked `<name>.lock`.
Only the UniDic dictionary needs a source build. Setup installs its locked build tools first,
then builds without fetching an isolated backend. Keep librosa explicit so FCPE uses the same mel filters.

`scripts/dev.sh qc runtimes setup --runtime onnx` creates a separate environment per lock and target.
Repeat for `mlx` and `torch`. Run `scripts/dev.sh qc runtimes verify` for the receipt, full inventory,
dependency checks and audio library. Setup leaves previous environments alone. A new runner invocation
checks its environment before scoring uncached takes. Cached reports can be read offline.
A changed environment invalidates previous runner and G2P cache hits. Requalify the controls and
pool before relying on any previous thresholds. Historical evidence stays in its run directory.

For an authorized update, use the target interpreter and direct inputs to create a local pip report
(`pip install --dry-run --ignore-installed --report FILE -r INPUT`). Add `-c CONSTRAINTS` to hold
unrelated versions fixed, using a separate reviewed list of `name==version` pairs. Keep reports local.
Render with `python3 scripts/qc/runtime_lock.py FILE` and review the proposed rows before replacing
the lock. Rebuild, verify, check the relevant runners and compare controls. A lock refresh by
itself provides no evidence of equivalent scores.

Results are content-addressed: `results/<model-id>/<audioSHA256>[.<variantKey>].json`.
- **Variant key:** G2P and speaker results also depend on the take's text, language and reference clip. `qc.store.variant_key` hashes those three into the variant key, and the job hands it to the runner as `variantKey`.
- **Runner identity:** `runnerSHA256` digests the runner file and the `qc` modules it imports (transitively, helpers such as `runners/_kit.py` and `runners/speech_common.py` included), the registry `version`, every pin and the target and lock digest (`environmentSHA256`). Changing any of them re-scores that model's takes, and only that model's: a `qc/phones.py` edit re-runs the phone recognizers and the G2P only. A package name (`from qc import phones`) adds no file, so editing the command line, features, detectors or lanes re-scores nothing.
- **Scoring identity:** `qc.detectors.scoring_identity` digests `config/qc/detectors.json`, the source files in `qc.detectors.SCORING_SOURCES` (including coverage, narrow phonetics, pronunciation, local acoustics, fidelity and orchestration) and the newest norms file. The human-reference score (its percentile rank and quantile grid) lives in `qc/detectors.py`, so it is scoring code too. Runs record the identity in `features.json`; thresholds apply only to features scored by the same code, configuration and norms, and `run` otherwise stays report-only and says why. A change to any of them is a new identity: rerun `run` on the controls and the pool (their model results come from the cache) before the next `calibrate`.

## Detectors

`config/qc/detectors.json` maps the runner roles to model ids:

| Role | What it is |
|---|---|
| `asrA`, `asrB` | Two ASR families. |
| `phones`, `phonesB` | Two phone recognizers: ZIPA and wav2vec2 XLS-R espeak. A phone insertion counts only when both hear it. |
| `g2p` | espeak-ng G2P, run as a job in the onnx venv: the script's expected phones, then, in a second pass after every role, the phones of each ASR transcript not yet in its cache. Japanese is read into kana first (see [Sound-level transcript scoring](#sound-level-transcript-scoring)). |
| `pitchA`, `pitchB` | Two pitch trackers (clones only). |
| `speaker` | Speaker embeddings (clones only). |

`config/qc/detectors.json` also lists the detectors: eight for every take and two for clones. Each detector reads one to four features (`qc.features`), oriented so that higher means worse. Calibrated on human controls, its score is the take's largest human percentile among those features; fitted on labels, an L2 logistic over them. Every feature carries its evidence span (`start`, `end`). A detector with `gateLanes` gates only in those lanes: the two clone detectors gate only in `clone-lane`.

| Detector | Class | Features |
|---|---|---|
| `pause.anomalous` | pause | The longest pause: a run of quiet frames (20 dB under the speech median) between the first and last speech frames, bridging holes of 30 ms or less. A whisper or a voiceless consonant is loud, so it is speech, not pause. Also: the loudest 100 ms median of the non-speech stretch around it relative to the speech median; the voiced blips inside it (under 120 ms, isolated and next to quiet); and the excerpt test. |
| `level.loudness` | (advisory) | BS.1770-4 integrated loudness (K-weighted, gated), its distance from −23 LUFS, and the 4× oversampled true peak. LRA is reported too. |
| `content.phoneme` | stutter | From `qc.phones.compare` on the G2P phones against each recognizer's phones (PanPhon-weighted alignment, GOP-SF on ZIPA's posteriors): ZIPA's phone deletion rate and longest low-GOP span, and the insertion rate and repeated-syllable runs of the insertions both recognizers hear (within 60 ms, else at the same expected position). Without `phonesB` the last two abstain. French liaison consonants and final schwas are optional in the expected phones, a substitution within the near-identity scale counts as a match, and a rhyme is not a repeat. |
| `content.asr` | stutter | The smaller of the two ASR families' sound-level phone error rates against the script (`asr.phonetic_error_min`, primary), then their word insertion and deletion rate (characters for Chinese and Japanese). |
| `boundary.cutoff` | cutoff | Phone coverage of the last word, the level of the last 50 ms, and `finishReason`. |
| `language.wrong` | wrong-language | Both ASR families' language-ID mismatch and transcript-script mismatch (the smaller of the two). |
| `prosody.rate` | unnatural | The script's G2P phones per second of articulation (the speech span minus its pauses of 0.1 s or more, so a long pause is not read as slow speech), and its reciprocal, so a fit can weigh both tails. |
| `signal.artifacts` | artifact | Internal digital dropouts, clipping and terminal silence. Click clusters (`signal.clicks`, a 10 ms local robust spike count that skips loud unvoiced frames) are reported, but stay out of the detector until they score near zero on the human controls. |
| `prosody.pitch` (clones) | pitch | On frames where both trackers agree (`qc.pitch`): the sustained shift, octave jumps, the register offset from the clone reference's median (none without a reference), and tracker disagreement. |
| `identity.drift` (clones) | voice-change | The worst 4 s window's and the whole take's distance from the clone reference's embedding (none without a reference), and the spread of the take's windows around its own embedding. |

**The ending** is measured and reported, never a detector: from 10 ms levels (the file's end padded at −60 dB, levels clamped at −100 dB), the drop within 60 ms of the final peak, the tail from 10 dB below the peak down to −60 dBFS and the decay slope; on human recordings that signature (a drop and a short tail) flags 5% of French and 47% of English files, which describes how files are trimmed. `end.file_tail_seconds`, the time from the last speech frame to the file's end, is the trimming check. A cut-off needs content evidence (`boundary.cutoff`).

**Provisional rules.** A detector neither calibrated nor fitted for a take's language scores with its `provisional` rule, when it has one, and flags at report-only. A rule reads the take's language's percentiles from the newest `config/qc/norms-v<N>.json` and falls back to its fixed value when there is no norms file, or the file lacks that language:
- `pause.anomalous`: the pause is over the language's p99 of every within-sentence pause, and at least 0.5 s (0.5 s without norms); and the excerpt test heard no phone in it.
- `prosody.rate`: the phones per second are under the language's p1 or over its p99. Without norms it has no rule.
- `level.loudness`: the loudness is more than 4 LU from −23 LUFS, or the true peak is above −1 dBTP.
- `content.phoneme`: at least 2 repeated-syllable runs, or a phone insertion rate of at least 0.2. With ZIPA alone this flags 9.7% of human French recordings (FLEURS): ZIPA prints silent letters native speakers do not say. The insertion rate and repeat runs therefore count only insertions both phone recognizers hear.

The rules live in `detectors.json`, not in a thresholds file, so a calibration or a fit never has to carry them. A condition names its `norm` percentile (of its own feature or of `normFeature`) and bounds it with `atLeast` or `atMost`; each flag records the threshold it met and the norm behind it. A calibration replaces the rules in the languages its controls cover; Japanese and Russian, without controls, keep them.

**The excerpt test.** Speech and phone recognizers fill in words and phones over zeroed audio inside a sentence, so silencing a pause and transcribing again proves nothing. Instead:
1. For every take whose longest pause reaches 0.4 s (`excerptMinGapSeconds`), `run` cuts the pause, 40 ms inside its edges, into a WAV of its own: `build/cache/qc/work/excerpts/<audioSHA256>-<startMs>-<endMs>.wav`.
2. Both phone recognizers run on that excerpt alone, with no speech around it to lean on.
3. `pause.excerpt_phones` is the most phones either recognizer hears there at probability 0.5 or more (`excerptPhoneMinProb`), breath-like /h/ and /ɦ/ aside (`excerptIgnorePhones`). Zero says the pause holds no speech sound; the floor is checked on the human controls.

Without a calibration or a fit for the take's language, a detector without a rule scores uncalibrated (its largest oriented z-score), which ranks the queue but never flags.

The synthetic test case reproduces fr-0101--dylan as the review measured it: a /t/ closure, a 0.35 s whispered syllable, then a 0.8 s pause with one voiced blip. The pause rule must measure the 0.8 s pause, not the whisper, and a 0.25 s pause must pass (`scripts/tests/test_qc_detectors.py`).

**The first heard positive: `fr-0101--dylan`.** A 5.44 s Built-in Voice take of Dylan reading French, in which the maintainer heard a stutter and missing syllables while every word was recognized. What the signal shows, as corrected on October 2 by an external review run against human French recordings:
- the last syllable of "abattus" ("-tus", 3.07–3.43 s) is whispered, then the voice stops for 0.82 s, with one short voiced sound at 3.92 s just before "obstruaient";
- the take ends 0.02 s after its last sound;
- it sits at −26.4 LUFS.

Two earlier readings were wrong. The "1.16 s non-speech gap" held the whispered syllable, and muting it proved nothing: speech and phone recognizers fill in words and phones over zeroed audio. ZIPA's silent letters ("les" /lɛs/, "des" /dɛs/) are the recognizer's own bias: it prints them after 38% and 36% of those words read by native French speakers, where the wav2vec2 phone recognizer does after 3% and 0%; and "de fait" /dəfɛt/ is correct French. On 2026-10-05 the maintainer confirmed all three by ear: the whispered "-tus", a short false start before "obstruaient", and "ormes abattus" over-linked as "orme-euz-abattus". QC v2 measures the false start as a voiced blip inside the pause (`pause.voiced_blips`, 3.92-3.98 s); no detector measures the whisper (the `devoiced` label class names it); and the optional final schwa that French liaison marking allows forgives the inserted vowel of "orme-euz", so only the labels can teach that one.

## Sound-level transcript scoring

A word error rate counts homophones: on fr-0101--dylan, Whisper heard *voie* as *voix* and *abattus* as *abattues*, two wrong words in twelve for the same sounds. Chinese and Japanese have no spaces and many homophones, so their word (character) errors mislead too. QC v2 therefore compares the transcripts at the sound level:
1. The script and each ASR transcript go through the same G2P (espeak-ng, cached by text) into broad phones.
2. `qc.phones.align` aligns them with the PanPhon feature distance.
3. `asr.phonetic_error_a` and `_b` count deletions, insertions and substitutions over the script's phones. A substitution within the phone tools' near-identity scale (PanPhon distance 0.06: /e/ for /ɛ/, a voicing pair) counts as a match, since the ASR's language model makes those choices.
4. `asr.phonetic_error_min` is the smaller of the two; like the word rates, it needs both families.

On the three cached reference takes, fr-0101--dylan scores 0 for Qwen3-ASR and 0.025 for Whisper, against a word error rate of 0.17: espeak-ng reads a liaison /z/ after the feminine *abattues*, one phone in forty. fr-0003's *faim* heard as *fin* scores 0 (word error 0.125), and en-0008--ryan scores 0. A real substitution counts: *le chat dort* heard as *le rat dort* scores 1/7.

Per language:
- **Chinese:** espeak-ng `cmn` reads Hanzi, Simplified or Traditional, with one reading per polyphone. Both sides get the same reading, so a polyphone costs nothing.
- **Japanese:** espeak-ng reads kana only; a kanji comes out as the English words "Chinese letter". The G2P job therefore first reads Japanese into katakana pronunciation (UniDic `pron`, one space between words) with MeCab and the UniDic-lite dictionary through fugashi. fugashi is MIT, MeCab BSD-3-Clause, and UniDic is used under the BSD-3-Clause option of its GPL/LGPL/BSD license; both are pinned in `config/qc/runtimes/onnx.txt`. The reader's versions key the Japanese G2P records. Without the reader (an onnx venv set up before the pins), the job writes no Japanese result and every Japanese phone feature abstains, instead of scoring against "Chinese letter".
- **Korean:** espeak-ng's own rules.

The host Python suite can skip the Japanese dictionary test because `fugashi` and
`unidic-lite` belong to the locked ONNX environment. With that environment already
installed, run the reader tests from the repository root. This checks the installed
dictionary and the fallback behavior without loading speech models.

```sh
scripts/dev.sh qc runtimes verify --runtime onnx
onnx_python=$(PYTHONPATH=scripts "$(python3 scripts/select_python.py)" -c \
  'from qc.runtime import runtime_python; from qc.store import Layout; print(runtime_python(Layout(), "onnx"))')
"$onnx_python" -m unittest -v scripts.tests.test_qc_sound_level.JapaneseReadingTests
```

**Future work:** tone and pitch-accent checks for Mandarin and Japanese, per syllable. Broad phones drop tones, so a wrong tone or accent is invisible to the sound-level comparison.

## Per-language norms

A fixed "natural pause" of 0.2-0.3 s is French- and English-centric. Over the pool's 4,751 generated takes (measured from the audio on 2026-10-01), the fixed 0.5 s pause rule flagged 15% of English takes, 25% of French ones and 50% of Chinese ones. `qc.py norms --takes <qc-takes runs…>` measures, per language, from each take's audio and its cached aligner and G2P results:
- `pause.gap_seconds`: every within-sentence pause of at least 100 ms, measured as `pause.anomalous` measures the longest one;
- `pause.longest_gap_seconds`, descriptive;
- `rate.phones_per_second` and `rate.syllables_per_second` (per second of articulation);
- `end.tail_seconds`, `end.decay_db_per_ms`, `end.drop_db_60ms` and `end.file_tail_seconds`.

It writes `config/qc/norms-v<N>.json` with aggregates only: per language and feature, `n`, the mean and p1, p3, p10, p50, p90, p97 and p99, plus counts, the model identities and one digest of the pool's audio digests. It never holds a take id, path or text. Control takes and takes the engine did not finish are left out, and a language gets a feature only from at least `--min-count` values (100).

The figures below were measured on 2026-10-01 with the earlier pause definition (unvoiced frames counted as pause); norms-v1 is computed after the October 2 rescore. The French per-pause p99 of the pool (1.19 s) matched human French read speech (1.17 s).

The pool's own defects shape these choices:
- **Pauses:** the pause rule reads the p99 of every pause, not of each take's longest one. A take has several pauses, so a defect rate above 1% barely moves it, while it pushes the take-level p99 past the defects (1.27 s in French, above fr-0101--dylan's 1.21 s). The per-pause p99 runs from 1.12 s (Portuguese) to 1.56 s (Chinese); 1.19 s in French still flags fr-0101--dylan. It flags 1.3% to 2.8% of each language's takes.
- **Endings:** 2% to 13% of takes end with no decay at all, so the p1 decay time is 0 s in every language. The abrupt-end signature (over 30 dB within 60 ms, under 50 ms of tail) matches 20% to 40% of the pool, and drops over 60 dB 5% to 19%: the ending is reported as a trimming check, and a cut-off is judged from content.
- **Rate:** the p1 and p99 flag about 2% of takes, by construction.

Run `norms` after the pool's G2P role, with the onnx runtime set up from the current pins, so Japanese has its reading. Any later run writes the next version, and the rules read the newest.

## Calibration on human controls

The default thresholds need no label: they are calibrated on people reading aloud (maintainer decision, 2026-10-05).

**The controls.** `controls build` samples human read speech per language from the extracted speaker corpora (`config/audio-qc-corpora.json`), at most `--per-speaker` clips per speaker, and `run --lane controls` scores it with the qc-takes roles.

| Language | `--sources` | Notes |
|---|---|---|
| French, German, Spanish, Italian, Portuguese | `mls:<language>` (Multilingual LibriSpeech) | Audiobook passages of 11-20 s, several sentences, lossy-coded. Portuguese has 46 speakers, so 200 clips need `--per-speaker 5` (the default). |
| English | `libritts-r:english` | Single punctuated sentences, restored audio. |
| Chinese | `aishell3-subset:chinese` | The pinned AISHELL-3 test subset (76 speakers). |
| Korean | `zeroth-korean:korean` | Zeroth-Korean. |
| Japanese, Russian | none | No pinned corpus: they keep their provisional rules, report-only. |

All eight are the default: `controls build` samples 200 per language, at most 5 per speaker (`controls-2`, scored 2026-10-05, is that set).

**The MLS caveat.** An MLS clip is a passage of several sentences with an unpunctuated transcript, so its longest pause is often the pause between two sentences (French median 0.82 s, p90 1.52 s), where a generated take reads one sentence. The pause references of the five MLS languages are therefore loose: a pause too long inside one sentence can still sit within their human range. LibriTTS-R's single sentences give English tight pause references.

**`calibrate`** reads the controls runs' `features.json` and `takes.json`. It refuses a run of another lane, a take not marked a human control, runs that disagree on a model or scoring identity, and controls scored with another scoring identity than the current. Per detector and language with at least `--min-controls` (150) human recordings that measure one of its features:
- **Speaker-disjoint halves.** A fixed hash of each recording's speaker family (`sha256("vocello.qc.calibrate/1:" + family)`) puts it in the calibration half or the check half, so no speaker sits on both sides.
- **The reference.** Each feature measured on at least 30 calibration recordings gets a quantile table of its oriented values: percentiles 0 to 100 by 0.5, and 99 to 100 by 0.05, to six significant digits. A feature no control measures (the engine's finish reason: a person has none) is `unreferenced` and ignored; one measured on fewer than 30 calibration recordings of a language is unreferenced there.
- **The score.** A take's score is its largest human percentile among the referenced features it measured: the share of the calibration half below its value, interpolated on the table. A tie ranks at the bottom of its run, so a feature most people hold at zero adds nothing at zero, and a value beyond every human scores 1. A missing feature is ignored; a take that measured none has no score (a gating detector then reports missing inputs). The flag's evidence is the feature that reached the score, with its value, its human percentile and its span.
- **The cut.** The lowest score that at most 1 − `--quantile` (1%) of the calibration half reach. With a tie at the top, or (at the default quantile) fewer than 100 calibration recordings, it is 1: a take flags only beyond every calibration recording on some feature.
- **The check.** The check half, which shaped neither the tables nor the cut, gives the human false-alarm rate at the cut, with Clopper-Pearson bounds.
- **Report-only.** The advisory loudness detector and the clone detectors (`prosody.pitch`, `identity.drift`: their features need a clone's reference clip) keep their provisional rules, report-only, and so does every language without enough controls; the file records why.
- `--runs` adds, per detector and language, the share of generated takes the reference would flag (informational).

The thresholds file (`vocello.qc.thresholds/2`, `method: "human-reference"`) records the scoring and model identities, the controls runs with their counts per language and source and their digest, the quantile, and per detector its features and unreferenced ones and, per language, the quantile tables, the cut and the calibration, check and generated rates. It holds aggregates only, never a take id, path or text, and its quantile tables stay one line each (about 270 KB for eight languages). Commit it, then run `eval`.

With 150 controls per language, a check half holds about 75 recordings, and a warn needs no human false alarm there (one in 75 bounds the rate at 7.2%); 300 controls per language allow up to three in 150.

### Replaying retained confirmations

The private blind copies can survive the original generation directory. For a new
offline evaluation, pass the exact batch names from the earlier evaluation's
`labelSet.batches` to `scripts/dev.sh qc confirm replay --name NAME --batches BATCH ...`.
This creates `build/private/qc/manifests/NAME.takes.json`. It verifies every original
token, batch position and WAV digest. It refuses missing clips, references, controls,
unexpected modes, redirected files and duplicate identities. It never reads verdicts
or regenerates a take. Use the new manifest with the `qc-takes` lane, retain the new run ID,
and pass that run to `eval --runs` after committing a new calibration. Record the reason for
reusing historical judgments during calibration. The same judgments cannot establish
independent confirmation of a new detector or a new device.

## Chat confirmation

**Historical workflow.** The maintainer closed this exercise in October 2026. The following
steps explain retained batches and the available commands. They are not part of a Codex QC run.
Never attach private audio or transcripts to chat. The original procedure used these steps.
1. `confirm next --run <generated run>` picks up to `--n` (5) takes the run flagged with a detector that has a class (a loudness flag alone never sends a take). It prefers `--languages` (French and English), then the others, and spreads over detectors: round-robin by detector, the highest score first. With `--mix-agreement`, half the batch (rounded up) comes from takes two or more detectors flagged and the rest from takes one detector flagged (either half fills in when the other runs short), in an order shuffled by the batch name; the batch records `params.mixAgreement`. `--unflagged K` adds K takes no detector flagged (drawn at random, seeded by the batch name, the preferred languages first) and shuffles them in: the base rate of unusable takes that a flag must beat. The maintainer cannot tell them apart.
2. It never sends a human control, a clone take (mode `clone`, or any take with a reference clip: corpus-voice clones are internal-only and are never sent), a take an earlier confirm batch sent (answered or not: an unanswered take stays answerable in its own batch) or a take labelled in any other batch (heard already, so no longer blind), and refuses a controls run.
3. It writes a `kind: "confirm"` label batch (`build/private/qc/batches/<name>.json`, default name `confirm-<NNN>`), copies each WAV to `build/private/qc/confirm/<name>/<k>.wav`, and prints each take's number, file, language and script.
4. **Blind:** it shows no detector, score, voice or take id. The batch keeps the flagging detectors (`reasons`) for the record.
5. The maintainer hears each take in full and answers per number: `x` unusable, `u` usable, `?` unsure. `confirm record --batch <name> --answers "1=x,2=u,3=?"` writes them to `labels/<name>.jsonl` as the listening page writes labels: verdict objectionable, acceptable or uncertain, the protocol's rater, `playedFraction` 1.0 (he attests hearing each take in full), the protocol digest and no class. `--classes "1=devoiced:severe,pause:moderate"` ticks the classes he names. An unknown take number, a bad answer or class, or a batch that is not a confirm batch is refused before anything is written.

The confirmations measure each detector's precision (see [Levels](#levels)). The supervised fit reads them like queue labels, never as a probability sample, and an unusable answer without a class counts on neither side of any class.

## Levels

`run` derives flag levels from the evaluation matching its thresholds. Without a matching
evaluation the flags are report-only. Absence of a failing flag alone cannot establish coverage.

Both `gate` and `report` read the matching `takes.json`, `features.json` and `flags.json`
in the same run directory. They check the run and lane, unique take tokens, take identities,
control membership and model identities. For a current scoring identity they check the
detector inventory, feature coverage, qualification, flag levels, per-take decisions and
aggregate counts. A missing row, mismatched run, invalid decision or contradiction is an
evidence error. A complete set of empty lists is unassessed, as is an older scoring identity.
No retained document is rewritten.

The required set comes from the current detector and lane configuration. Advisory loudness
and detectors outside a lane's gate remain visible in the report. They never add required
decisions. Controls have no required dimensions. A provisional boundary cannot be promoted
by an evaluation entry alone. A qualified failure still counts if another required input is
missing. An incomplete warning stays visible as a detection while the gate remains unassessed.

The default `coverage-v2` [gate](../../scripts/qc/lanes.py) checks the following conditions
in order. Use an explicit lane and run ID. A missing run or lane mismatch exits `2`.

| First condition met | Exit | Meaning |
| --- | ---: | --- |
| Missing or contradictory evidence, recorded errors or execution failure | 2 | Error |
| Stale effective assessment | 4 | `NOT_ASSESSED` |
| A failure-level flag | 1 | Detected failure, including with incomplete coverage |
| Other incomplete coverage | 4 | `NOT_ASSESSED` |
| A warning-level flag | 3 | Warning |
| Complete coverage with no warning or failure | 0 | Assessed pass for this lane |

The historical `--legacy-exit` flag policy omits decision, coverage and staleness checks
while still requiring readable paired documents. Preserve the strict code when
reporting evidence. Neither a successful report command nor a passed diagnostic lane
certifies subjective quality.

**A calibration's evaluation.** `eval` on a human-reference file re-measures the check half on the controls runs the file names, and refuses them if their digest changed or they no longer reproduce the recorded rates. It reads the confirm batches' labels (`--batches`, `--rater`) and scores each confirmed take on its newest features (`--runs`, of the file's scoring and model identities). Each detector earns a level per language:
- **warn:** the check half's human false-alarm rate is at most 2% and its Clopper-Pearson upper bound at most 6% (`levels.humanReference.warnFalseAlarmRate` and `warnFalseAlarmUpper` in `config/qc/detectors.json`).
- **fail:** warn, and among the confirmed takes the detector flagged in any language (pooled), at least 17 usable or unusable answers (`levels.humanReference.failMinConfirmed`; unsure answers count on neither side) with a precision lower bound of at least 0.8 (`levels.fail.precisionLower`). Seventeen unusable answers out of seventeen is the smallest count that reaches it. Precision counts an unusable take as a true flag of every detector that flagged it.
- **report-only:** otherwise.

The label set is the confirmations plus the controls' digest. `eval` refuses a thresholds file that is not committed unchanged and a label set an earlier evaluation already scored (in `benchmarks/qc/eval-v*.json` or the private `eval-ledger.jsonl`), unless the calibration declared `--reuse-reason`. New confirmations make a new label set, which `eval` scores on the same thresholds version: it replaces `eval-v<N>.json` and records the digest it replaces, since the cuts never learn from confirmations. The evaluation holds aggregates only: per detector and language the human false alarms and the level, and per detector the pooled confirmation precision (n, rate, bounds). `agreement.detectorsFlagging` pools the confirmations by how many detectors flagged the take (`0`, `1` or `2+`, unsure answers left out): whether agreeing detectors predict an unusable take better than a lone flag, and whether either beats the unflagged takes.

## Supervised fit (when labels accumulate)

The supervised path stays for when labels accumulate; its file replaces a calibration as the newest thresholds version.

**`fit`** joins one rater's labels to the newest features per take from `build/private/qc/runs/*/features.json` (the controls lane aside), and refuses runs of different runner or scoring identities.
- Each detector gets an L2 logistic on per-language z-scores.
- The cut is the one that maximizes the weighted F1.
- The fit is per language when that language has at least 60 clean and 20 positive takes. Otherwise, one pooled model covers it, from 10 positives up (`pooledMinPositive`); below that the detector keeps its provisional rule.
- A class counts as a defect at `fit.positiveMinSeverity` or worse (moderate). A tick below that bar (mild) counts on neither side for that class, nor does an uncertain verdict without a qualifying tick, nor an objectionable verdict with no class ticked (an unusable confirmation). A clean take is acceptable with no class ticked.
- `fit` and `eval` read one rater's labels (`--rater`, default the protocol's); other JSON files in `batches/` are skipped.
- **Out of fold:** script families fall into `crossValidationFolds` (5) folds by a fixed hash (`label.fold_for_family`). Each fold's detectors are fitted on every label outside it, and the final detectors on every label. The stored 60/40 `split` plays no part.
- Weights are 1 / inclusion probability, so the enrichment does not bias the fit.
- Only takes where the detector's features were measured count.

The thresholds file (`vocello.qc.thresholds/2`) records the model identities, the scoring identity, the rater, each fold's label-set digest and detectors, and the final detectors. Every fit writes a new version.

**`eval`** refuses a thresholds file that is not committed unchanged, a version that has already been scored, features scored with other runners or scoring code, and a label set an earlier evaluation already scored (in `benchmarks/qc/eval-v*.json` or the private `eval-ledger.jsonl`), unless the fit declared `--reuse-reason`.
- It scores every labelled probability-sample take with its own fold's model; queue and confirm batches are excluded.
- It writes aggregates only: per detector and language, weighted precision and recall with Clopper-Pearson bounds on the Kish effective size, the clean false-alarm rate, and kappa. It also writes the intra-rater kappa per batch.

Each fitted detector earns a level per language:
- **warn:** the precision lower bound is at least 0.6 and the recall at least 0.6.
- **fail:** the precision lower bound is at least 0.8 and the clean false-alarm upper bound at most 5%. A fail needs about 72 clean labelled takes in that language with no false alarm.
- **report-only:** otherwise.

## Lanes

The language adapter takes the stopping reason from the same Mac engine row or iPhone
completion record as the verified WAV. It requires a unique generation ID. A missing
historical stopping reason stays unknown. Never infer EOS from a successful diagnostic.
Rebuild the manifest from the original run plan and matching local evidence when
rescoring older recordings. Keep the original run and give the new assessment its own ID.
Gaps shorter than the 400 ms excerpt minimum have no excerpt-phone measurement. Keep
these missing inputs visible even when every recognizer completed.

The `lanes` map of `config/qc/detectors.json` names each lane's roles. `run` runs them by default; a lane the map does not name, such as `pool`, runs every role. A lane's gate reads only the detectors with a feature it can measure, from the WAV alone or from the roles it runs, and the clone detectors only in `clone-lane` (`gateLanes`); the others stay report-only in that lane. A take marked `control` (a negative control, or a human recording) is scored and flagged, but always at report-only.

**Human controls.** `controls build` samples human read speech from the extracted speaker corpora (by default all eight languages of the table above; 200 per language, at most 5 clips per speaker; see [the corpora per language](#calibration-on-human-controls)), and `run --lane controls` scores it with the qc-takes roles. The controls lane feeds `calibrate` only, never `fit`, `queue`, `confirm` or norms. `controls report` gives each detector's flag rate on the controls beside the generated takes': a provisional rule should flag at most 5% of human recordings per language before it is trusted, and a fit should sit above the controls' own floor (human French has a median ZIPA phone error rate of 0.15).

**Controls results (2026-10-02, 300 human takes against batch-1's 96, under `norms-v1`):**

| Rule | Human French | Human English | Batch-1 takes |
|---|---|---|---|
| `content.phoneme` | 0.7% | 0% | 0% |
| `prosody.rate` | 1.3% | 0% | 1% |
| `pause.anomalous` | 27% (not comparable, below) | 0% | 3% |
| `level.loudness` (advisory) | 37% | 100% | 43% |

- `content.phoneme` with two-recognizer agreement flags 0.7% of human French, where ZIPA alone flagged 9.7% (FLEURS, external review).
- The French pause figure is not a like-for-like control: MLS clips are 11-20 s audiobook passages of several sentences (median 35 words, transcripts without punctuation), so their longest pause is often between sentences (median 0.82 s, p90 1.52 s). The English clips are single punctuated sentences (median 17 words, longest pause median 0.17 s), and the rule flags none of them. The French pause reference stays loose (see the MLS caveat in [Calibration on human controls](#calibration-on-human-controls)).
- `level.loudness` measures how a recording was mastered against −23 LUFS, not a defect; it is advisory, never gates and never ranks the listening queue.

| Lane | Script | Roles | What it does with QC v2 |
|---|---|---|---|
| `language-bench` | `scripts/macos_test.sh lang-bench` | `asrA`, `asrB`, `g2p`, `phones`, `phonesB` | `language-bench takes`, then `run`, `language-bench evidence` (the verdict line `spoken_content`) and `gate` (`audio_qc_gates`). The evidence feeds `publish_benchmark_history.py language --recognitions`. |
| `ios-language-bench` | `scripts/ios_device.sh lang-bench` | the same | The same, on the Mac over the collected iPhone takes, beside Apple Speech's in-app gate. |
| `qc-takes` | `scripts/macos_test.sh qc-takes` | the same | `run` over the generated take pool, then `queue --top 50`; the summary joins the verdict, and a failure to compute it never fails the generation. |
| `controls` | `qc.py controls build`, then `run --lane controls` | the same | Human read speech: every flag is report-only; the lane feeds `calibrate`, never `fit`, `queue`, `confirm` or norms. |
| `clone-lane` | `scripts/clone_fidelity_lane.py` | `speaker`, `pitchA`, `pitchB` | Every take against the voice's reference clip; the clone takes gate, the controls measure the identity separation. |
| `voice-reliability` | `scripts/voice_identity_language_reliability.py analyze` | `speaker`, `pitchA`, `pitchB` | Clone takes against their reference; reported, never gated. |

**Spoken content.** The language lanes' two families are Qwen3-ASR (`asrA`, family `qwen3-asr`) and Whisper large-v3 (`asrB`, family `whisper`). Both transcribe a take with neither its script nor its language, so a take in the wrong language fails the language channel. The two must meet each take's outcome on both channels (`lib.language_metrics.qc_take_verdict`); the negative control, a pinned hint over a script in another language, is a language control. The publisher re-scores every transcript, and language records carry the `qcQwen3Asr*` and `qcWhisper*` take metrics (language measurement version 6).

**Clone fidelity.** `qc.fidelity` reads the run's results per take: the register shift from the reference (signed semitones) on the frames where FCPE and SwiftF0 agree, through `qc.pitch.summarize`, and the ReDimNet2+ similarity of the whole take and of its least similar window to the reference embedding.

## Explain missing measurements

Use `scripts/dev.sh qc report --run RUN --inputs` before rerunning models.
It separates the immutable runner counts from the **current** cache. An
output record means the record looks usable and any expected phone archive
exists. It does not verify the archive contents. A cached length error,
an absent record and an outdated runner each need different follow-up.
Current runs also show incomplete measurements separately from missing
calibration. `qualifiedPauseExcerptGaps` counts the subset with a qualified
boundary. A short or absent gap cannot supply a 400 ms excerpt. A language
warning with both labels matching still needs independent examination.
These observations cannot change a scoring identity, stop reason or gate.

### Check recognizer windows on a Korean project

For a retained `korean-projects` run, use the following commands from a clean
checkpoint after checking worker ownership. The first requires both phone
models and their locked environments. Omit `--fill-missing` for cache replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session NEW
```

The diagnostic checks delivered Korean Built-in projects with an EOS stop,
retained transcription and reading, unchanged source ranges and verified
assembly. It copies the original PCM into overlapping windows. The two
recognizers also see each join in isolation and any complete take up to
120 seconds. An oversized section with context stops the study. Each
20 ms frame belongs to one section, with a single CTC decode across the
planned silences. Differences between raw phone strings and changes to
frame timing are separate. Check float16 round-trip disagreements because
the archives hold lower precision than the original model decisions.
The whole controls compare the recognizers' original float32 phone
strings against the section emissions owned by start time. This avoids
reading a full matrix above the separate two-million-cell archive limit.
The comparison rebinds those observed archive bytes on replay.

Keep original errors and the whole-file gate. Overlap, whole controls and
the joint transcript and terminal checks can locate problems. They cannot
qualify pronunciation, a join or a delivered file. A zero command exit
only means the diagnostic ran.

Check content even if the recording stays loud. Reuse the completed phone session
for the three commands below. The first looks for aligned dual-ASR mismatches in
every sentence of the assembled project. The second transcribes the exact
section samples once. The last replays both measurements. Count alerts appearing
only in isolation too. This study has no record of attempted but refused projects.
For each alerted sentence the paired result also intersects the same expected
positions across both recognizers and both contexts. A forced deletion or
substitution must survive every tied optimal alignment in all four readings.
The minimum deletion count can be higher because the exact position can be
ambiguous. Both contexts use the same audio and models. These counts cannot
identify what a listener heard.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences scan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences report
```

#### Compare each Korean sentence on the phone tracks

Use the completed section report above. The first command fills local
pronunciation and phone entries for the isolated sections. Keep this
new ID separate. Omit `--score-omissions` to replay without model calls.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences report --omission-session NEW --score-omissions
```

Start with one dictionary reading per sentence. Check whether joining
them preserves the original whole-project reading. On both phone tracks,
realign each complete section with and without the sentence. Repeat
with a sentence from another project as a replacement and then an
insertion before the target. Exclude readings in the current project.
Choose the closest phone count, breaking ties by stable hash. No word
recognizer decision enters the distance calculation.

Compare the contextual window with the exact isolated section. Report
how often both models in both contexts prefer the omission, including
the subset saving at least one edit per ten intended phones. Group the
answers by the earlier sentence alerts only after scoring. Where the
same passage has a different unflagged recording, compare the change
in distance for that position across recordings. These comparisons share
scripts, audio and two recognizers. A lower edit distance alone cannot
prove a sentence was absent. Keep the original whole-file errors.

#### Allow several Korean sentences to be missing

Replay the verified sentence and single-omission studies above. Add a
new subset comparison. Omit `--record-subsets` for later verification.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal long-phones --run RUN --session DONE --sentences report --omission-session PRIOR --subset-session NEW --record-subsets
```

Realign each complete section, allowing any subset of its sentences to
be missing. For every position, compare the best cost requiring that
sentence with the best cost omitting it. Other positions remain free
under both alternatives. Deleting a whole sentence costs 0%, 10%, 25%,
50%, 75% or 90% of its phone count. Ordinary edits still cost one
each. Keep all six settings, strict preferences and ties. No setting
has a calibrated operating point.

Separately insert one sentence from another project before the intended
sentence in the scoring script. The audio stays unchanged. Test whether
the procedure drops this added sentence. Report the earlier alerts,
the other sentences and any individual omission signals in affected
sections. Zero units missed by both word recognizers does not guarantee
that either got every word right. These controls cannot qualify a
project, change an alert or authorize trimming the recording.

### Check the pitch instruments

After checking the host and workers, run the first command once. The
second command only replays a completed local session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls instruments --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls instruments --session NEW
```

The 63 signals include five known pitch shapes, three development and
three check registers, challenging spectra and negative controls. Count
missed voicing, octave errors and abstentions separately. A pitch estimate
supported by both models and waveform periodicity can still be wrong.
The contour names describe movement inside a known interval. Lexical
tone, perceived delivery and a regional accent require separate evidence.
The local packing measure counts vowel-bearing events on a sliding time
grid. A count depends on the recognizer and its phone inventory.

For a separate check of the subharmonic flag, add `--challenge` to
both instrument commands and use a new session. This set has 59 new
signals at seven other pitches. It includes resonances, vibrato, sweeps,
amplitude modulation, weak odd harmonics, missing components, added
high-frequency noise and three noise controls. The report counts
supported and retained frames, octave errors before and after withholding
suspect estimates, withheld accurate estimates and retained false voicing.
Report the lost coverage with every improvement in error rate.

### Check local timing and labeled speech

Use a quiet Mac with the same host checks. Both commands are optional research
checks. Leave out `--fill-missing` to replay the saved session without a model run.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speech --session NEW --signals DONE --runs MAC1 MAC2 --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls linguistics --session OTHER --fill-missing
```

The first needs a completed pitch-instrument session, two verified 22-take
language benchmarks with their negative controls and local FFmpeg. It compares
gain, a 9/8 resampling ratio and opposing half-tempo changes. The last intervention
moves the midpoint by about one sixth of the take while keeping similar total
duration. Require unambiguous anchors on both phone tracks. Count missing anchors,
voiced support and pitch errors. The extra subharmonic check can withhold suspect
frames. It was designed after inspecting the generated signals and cannot serve
as an independent confirmation on those same signals.

The second uses the existing pinned corpora locally, without modifying them.
[AISHELL-3](https://arxiv.org/abs/2010.11567) supplies recorded Mandarin readings
including contextual tone changes. Split speakers and deduplicate text before
estimating four pitch templates separately at each boundary. Exclude neutral
tones from this comparison. Vocalic nuclei have estimated times. Keep missing
observations in each confusion matrix. Count-matched fricative sequences test
a narrower pronunciation contrast. Compare retention within the 11 matched
speaker pairs as an exploratory regional signal only.

The fixed 150 ms contour can leave a tone without enough examples to
form a template. Keep those abstentions. For an independent script check,
add `--boundaries` to the linguistics command with a new session. Replay
with the same flag and no `--fill-missing`. This preserves the development
recordings and selects eight different utterances per test speaker. All
scripts from the first study are excluded from that test. Estimate vowel
locations using both phone models. Measure three parts of one connected
voiced interval, with two agreeing pitch trackers and local waveform
support. Inspect the confusion matrix, missing labels, largest class and
coverage before interpreting any accuracy. Speaker overlap between studies
means the second test cannot validate a general-purpose tone classifier.
[Emozionalmente](https://zenodo.org/records/12616095) supplies 51 matched Italian
triples. The labels here are the intended delivery. Each speaker contributes once.
Sign tests are unadjusted and scripts recur. Neither control certifies an accent,
an emotion, a voice match, listener preference or a safe release.

### Characterize Japanese and Russian controls

For an approved, local copy of [Google FLEURS](https://huggingface.co/datasets/google/fleurs/tree/70bb2e84b976b7e960aa89f1c648e09c59f894dd)
([Conneau et al.](https://arxiv.org/abs/2205.12446), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)),
retain the original train and test TSVs and audio archives under
`build/private/qc/SOURCE/fleurs/data/{ja_jp,ru_ru}`. Keep the upstream
subdirectory layout. These commands do not download anything.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls fleurs --source SOURCE --session NEW --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls fleurs --source SOURCE --session NEW --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls fleurs --source SOURCE --session NEW --step report
```

This is a separate one-time characterization. Keep it out of everyday
checks and out of training. Preparation checks both file hashes per split
and keeps 160 distinct sentences per language and split, excluding overlap
with the prospective text frame. The local subset preserves original WAV
bytes and text. The score step runs both ASRs, the reading converter,
both phone models and both pitch models. The report separates fully
measured rows from rows where only some features can contribute.

The source documentation separates training speakers from test speakers.
Sentence IDs cannot supply speaker counts. Treat metadata imbalance and
repeated speakers as limitations. The exploratory reference uses only the
training split. Test alerts on nominally clean speech do not establish
error sensitivity or justify promotion. The dedicated lane cannot be
fed to the regular speaker calibration. Keep thresholds and labels intact.

To test wrong-language detection, take the eight existing speaker-disjoint
check halves and both FLEURS test sets. The following commands use retained
scores only. They check each recording once against its own label and nine
times against swapped targets. Separate missing and conflicting labels.
The latter comparisons share recordings. They simulate a fully wrong
language, without testing a mid-sentence language switch or an accent.
The FLEURS portion also identifies each alert's strongest contributing feature.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls hints --fleurs DONE --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls hints --fleurs DONE --session NEW
```

### Distinguish signal warnings from known waveform changes

Reuse a completed Japanese and Russian FLEURS study with its original
source folder. The first command records the comparison. The second
replays the same interventions in memory without writing audio files.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls waves --source PRIVATE --fleurs DONE --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls waves --source PRIVATE --fleurs DONE --session NEW
```

Compare near-full-scale samples and flat peaks before and after linear
gain changes and after limiting followed by attenuation. A flat peak
means at least three identical consecutive samples within 2% of the
maximum absolute value. Existing distortion can be present in every
version. To measure localization, insert one interruption at a time in
a high-energy region. For an 80 ms dropout or 600 ms added gap, require
at least 50% intersection over union with the known event. For a spike
require the strongest click within 5 ms. Padding both ends must preserve
the longest interior dropout. These are feature checks with known edits.
The results cannot establish audibility or the final detector decision.

For a separate diagnostic add `--events-on PRIMARY` to both commands
and use a new session. PRIMARY is a verified, complete development
voice matrix. Check the earlier FLEURS material separately from the
other eight check sets and from generated speech. No altered audio
is written. Keep every possible interruption with strong immediate
edges and every isolated curvature spike. The time tolerance is the
same, but any matching event now counts. Also try 30 ms fades around
the gaps and a quieter impulse. A fade should reduce abrupt-cut
responses even though a gap remains. Compare native peaks with
16-bit linear gain and with hard clipping at 85%, 65% and 40% of
peak, each returned to half scale. A response on original audio
is a review candidate. Its true defect status is unknown.

### Compare narrow pronunciation and delivery cues

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls linguistics --session NEW --contrasts --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls linguistics --session NEW --contrasts
```

The extended Mandarin check fixes the previous speaker split. It keeps
one copy of each script and reports the first examples, the boundary
study and the remaining scripts separately. Compare median pitch
templates against a shared covariance estimate with shrinkage. A larger
score gap can reduce coverage. Neither score is a calibrated probability.
For sibilants use the two phone tracks only to locate a consonant. Check
spectral evidence against the annotated class with equal speaker weight
in each fitted median. Correct label recovery cannot authenticate an accent.

For Italian, take one complete set of seven acted deliveries per eligible
speaker. Compare both directions of each contrast by its signed difference
in duration, register and pitch spread. Exclude the held speaker and text
from the reference direction. Compare with and without level and test
the effect of shifting one measured level by six decibels either way.
The 21 contrasts per speaker are related. They cannot certify a single
voice, an intended mood in another language or human preference.

### Check known changes in the intended words

Keep both transcripts of each public recording fixed. Change only the
expected script. The first command calls the local text-to-phoneme
runner for unseen script variants. The second reconstructs the study
without model execution. Both require the unchanged human control runs
and a completed Japanese and Russian session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls wording --fleurs DONE --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls wording --fleurs DONE --session NEW
```

Count the original and punctuation-normalized controls, a different
script, single changes and omissions inside or at the end of a reading.
For this detector Korean uses words, while the separate long-form
diagnostic uses characters. Report new alarms on originally quiet
readings and the subset where both recognizers matched the original
exactly. An alignment can locate a mismatch without an alarm. Neither
a script edit nor a missed alarm proves a pronunciation error in audio.

Check where those changes land in the script. This reads existing
results, reproduces the wording study, then checks the primary voice
panel. Omit `--record` for exact replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls locations --source PRIVATE --voices MAIN --fleurs DONE --wording WORDS --session NEW --record
```

The broad view marks a position neither recognizer can match on any
optimal alignment. The stricter view requires the same single substitution
or deletion across both recognizers and every best path. Both include
an extra sequence only if every best path fixes its complete boundaries
and both recognizers agree on its content. The phrase view requires
adjacent edits or at least two inserted units together. The sound view
also requires nonzero sound-level transcript errors from both families
somewhere in the clip. This last condition does not locate the sounds.
Count new signals on previously quiet controls, including whether each
falls at the known change. The matched view instead keeps the same
denominator across all five methods, including controls that were already
flagged. It separates exact and inexact original readings and counts both
directions of change. Korean uses the existing word-based alarm units
here, unlike the character-level coverage check in the voice panel.
Original readings may differ from the corpus
text, and the recognizers may share mistakes. Treat these rates as a
review workload estimate. No new alarm or automatic rejection applies.

#### Ask whether each agreed change fits the sound

Use a completed location study. The first command runs only the local
text-to-phones dictionary on new text. The second uses saved inputs.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls locations --source PRIVATE --voices MAIN --fleurs DONE --wording WORDS --session LOCATIONS --phone-session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls locations --source PRIVATE --voices MAIN --fleurs DONE --wording WORDS --session LOCATIONS --phone-session NEW
```

At each position with exactly the same unambiguous edit from both word
recognizers, change just that position. Compare the full normalized
script with that alternative. The known intervention positions are
used only for counting. This tests a substitution, an omission and
extra speech on the same public controls, plus the unchanged primary
panel. It cannot establish which control readings were correct.

Require both phone models to prefer the alternative using either
decoded edit distance or the sum of all CTC paths. The stricter view
requires both methods, which share model outputs. Identical pronunciation,
missing data and unsupported paths cannot confirm an edit. Report gaps,
the common comparison set and review volume on the original recordings.
No method here changes QC levels or turns agreement into a true label.

### Reproduce full path scores

The optional sound, word, passage order and regional studies sum valid
CTC paths through the original token IDs. Revision 2 shares the incoming
sum at each character boundary. When the previous raw token is the same,
it adds the eligible alternatives separately. Distinct raw IDs may spell
the same sound. Folded symbols still break a run. This reduces the work
on large vocabularies without pruning a path or raising the two-million
cell budget. An unsupported, impossible or oversized comparison still
abstains. No product gate uses these scores.

Give a new study its own ID. Replaying a revision 1 result keeps the
original graph, addition order and exclusions. Compare versions on their
common inputs and report the coverage gain separately. The hashes bind
saved score bytes at the time of analysis. They cannot retroactively
establish which runner wrote those bytes.

### Check passage omissions against known changes

Use the single-sound session below as the parent and a new destination.
Omit `--record` to replay. This test uses saved measurements only.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session SOUNDS --omissions-session NEW --record
```

Group public readings by language in sets of five. Choose by hash and
unique normalized wording, before reading the results. The first four
form the script and the fifth supplies an unrelated passage. Assemble the
saved token sequences in seven orders. Include the original order, one
absent passage in the middle or at the end, two absent passages together,
a replacement, an extra passage and an exchange of two positions.

Test the joint word alert and both phone models on the same groups.
For the phones, compare the one-at-a-time omission test with all six
costs for simultaneous losses. Check lost passages found, flags on
retained passages, exact sets and the unavailable counts. A replacement
also removes an intended passage. Reordering preserves every passage
but changes its context. An alert there can indicate an order problem.
Even the original readings may contain recognition or delivery errors.
This tests alignment of independently recognized passages. It cannot
measure the effect of continuous audio on a recognizer or establish a
threshold for real long-form speech.

#### Check omissions on assembled audio

For a controlled test of the recognizers as well as the alignments, use
four different recordings from the same Built-in voice and language.
This optional local collection runs two word and two phone measurements
on as many as 360 files. Omit `--fill-missing` for subsequent checks.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls passages --source PRIVATE --voices MAIN --pitch PITCH --session NEW --fill-missing
```

Use the main neutral, low pitch and both second-script takes. Rotate
their positions in a fixed speaker order within each language. If a
take is missing, keep that group unavailable. Preserve every sample.
Join with 200 ms of silence in four ways, keeping everything, omitting
the second passage, omitting both middle passages and omitting the last
passage. Recheck the waveform bytes and the same source measurements.
Compare signals when scoring each passage separately and when scoring
the assembled WAV. The interventions are known. Source wording can
already differ from its script. These joins do not test the app's own
long-form generation, transitions or watermarking.

#### Look for a passage anywhere in the recording

Append `--placement-session NEW --record-placement` to a replay of
`controls sounds --omissions-session DONE`, `controls passages` or
`multimodal long-phones --sentences report --omission-session DONE --subset-session SUBSETS`.
Use the same other arguments as the completed comparison, with all
recording and scoring flags removed. Drop `--record-placement` for replay.

For each expected passage find every best substring in the observed
sequence. Count support only below half the passage length in edits.
Test order on disjoint intervals after widening for all ties. Flag
unclaimed internal spans at least half as long as the intervening
unsupported text, or half the shorter neighbor without that text.
Report word and phone agreement separately, as well as their intersection.
In Korean long takes use only phone tracks from isolated and joined sections.
The earlier word alerts group the result after the search.

These development choices help distinguish omissions, replacements,
reordering and additional material. Keep disagreements and missing
tracks visible. One occurrence may support two similar passages. There
is no test here for leading or trailing extras, or for naturalness.

#### Check how often an intact passage fails the phone rule

The half-length cutoff failed on intact Korean speech. Do not infer
an omission from that check. Test a separate development estimate with
`--phone-reference FLEURS` alongside `--placement-session NEW` and
`--record-placement` on each of the three routes. Use the completed
supplemental study, identical to the `--fleurs` value on `controls sounds`.
Keep the first result. Omit `--record-placement` for replay.

Use only the original eight-language development recordings and the
two FLEURS development sets. Exclude repeated and held-out normalized
scripts. In each language, take four recordings and replace each one
in turn by a fifth. For each phone model, find the smallest normalized
substring edit limit that gives the best balanced accuracy, preferring
fewer incorrect matches. With no improvement over chance, leave that
model unavailable. Use the same limits on all later comparisons. Count
the controls under both settings and keep the word results unchanged.
This tests the phone representation. It cannot change any QC gate.

### Check one sound at a time

Use the same held-out public readings and two existing phone tracks.
No new transcription, voices or model inference.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session NEW
```

For each contrast and recording, choose at most one eligible position
in each direction by digest before considering model outputs. Keep
rhotic distinctions. Skip known optional positions. Compare the unit
edit distances of the two candidate sequences to each phone track.
Allow all positions to realign for the alternative. Report ties,
opposition, partial agreement and missing evidence. For balanced
fractions give equal weight to both directions within each language
and contrast with ten or more opportunities in each direction. Keep
abstentions in that denominator. Some contrasts are not meaningful in
every language and a dictionary reading may not match the recording.
These diagnostic preferences cannot establish an accent, label a real
mispronunciation or qualify automatic rejection.

For a deeper comparison reuse those exact choices and change only the
scoring method. Keep the original session and set a new posterior session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session SOUNDS --posterior-session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls sounds --fleurs DONE --session SOUNDS --posterior-session NEW
```

This sums all CTC paths that spell each broad pronunciation. A raw token
can cover several characters. Its run appears exactly once between the
shared prefix and suffix. Count an unsupported or impossible path as
missing. The matched table first requires both methods on both decoders
and then applies the same ten-per-direction rule. Report the unfiltered
table too. A gain accompanied by more votes for the altered sound needs
investigation. The study binds the observed posterior bytes separately
because the old runner record lacks their digest.

### Separate repeated words from repeated audio

Use the complete primary voice matrix and the same human controls as the
wording study. The first command asks only the two local recognizers to
read new synthetic assemblies. The second replays existing evidence.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls loops --source PRIVATE --voices FULL --fleurs DONE --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls loops --source PRIVATE --voices FULL --fleurs DONE --session NEW
```

Two prespecified Built-in voices per language supply the first reading,
a quieter copy, an instructed reading of the same script and another
script. Preserve refusals, identical retakes and length exclusions.
The acoustic check compares spectral motion in non-overlapping patches
around 1.2 seconds long. Its strict boundary is the 1% upper tail among
assessable development recordings. Check it on held recordings. For
assemblies, require a patch on each side of the join. The wording check
requires the same excess phrase from both recognizers. Compare scoring
against the single and doubled text. Either witness can miss a real
repetition or flag a legitimate one. Neither is a product gate.

The whole-passage check uses two phone recognizers. Include the
completed single-sound study and both voice panels. Omit
`--fill-missing` to reconstruct the results with no model calls.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls doubles --source PRIVATE --fleurs DONE --sounds SOUNDS --voices MAIN --pitch PITCH --session NEW --fill-missing
```

For each decoded phone sequence compare one and two readings of the
intended text. Consider all possible split points. Flag a track only
when two copies save at least a quarter of the original phone count in
unit edits, and both halves of every optimal split are at most half a
script away. Keep both tracks separate. The control arms cover the
earlier joins and two different voices per language on new text. Also
compare against the full intended sequence of both passages. No join
time enters the detector. Short, missing and oversized inputs abstain.
This test targets a complete repeated reading. A partial repeat or
unrelated extra speech can escape it. Neither threshold is calibrated.

#### Compare complete passage orders

Use the completed doubles session for an optional check of the saved
probabilities. This command revalidates the earlier result and starts
no evaluator. Keep the two session names distinct. To replay, omit
`--record` and keep every session name.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls doubles --source PRIVATE --fleurs DONE --sounds SOUNDS --voices MAIN --pitch PITCH --session DOUBLES --posterior-session ORDER --record
```

Compare one complete reading with two. On the synthetic challenges
also offer each model a different passage by itself and in either order
with the original. Keep all five choices fixed across the unchanged
recording, quieter copy, fresh reading and different ending. Exclude
no changed ending merely because the binary comparison calls it a
repeat. Never supply the splice time or the recognized words.

For the primary Clone pairs the competing script is the synthetic
reference in its own language. These are broad phone comparisons.
Length, accent, errors in the script or dictionary, and extra material
outside this set can change the result. Unsupported paths abstain.
Only both models preferring the same complete sequence yields a joint
choice. There is no validated loop or leakage threshold.

#### Locate a possible addition

Start from the same completed `doubles` study. The two optional extensions
use their own IDs. Keep the earlier study and recordings unchanged.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls doubles --source PRIVATE --fleurs DONE --sounds SOUNDS --voices MAIN --pitch PITCH --session DOUBLES --interval-session NEW --fill-missing
```

This scores only new synthetic assemblies with the two offline phone
models. Repeat without `--fill-missing` for a cache-only reconstruction.
For each track, compute the best phone edit distance if a single
contiguous stretch of heard phones can be ignored. The signal is the
smaller improvement across both models divided by target length.
Count values strictly above the top 1% boundary on eligible development
readings. Check the same boundary on separate public recordings.

Use every optimal start and end on both tracks. Only their common
interior can produce a time range. Report level above −50 dBFS in
complete 20 ms bins there. Check timing against a different appended
passage and the middle half of a fresh reading inserted at mid-file,
using both the original and a different script for the inserted speech.
A localization hit requires at least half overlap by intersection over
union. A complete repeated passage may have no unique side to flag.
Compare the same assemblies against the full two-part script.
An improvement can reflect transcription or dictionary errors. Keep
the source audio intact. There is no new gate or automatic edit.

### Check prominence inside words

Use the first command once per new study. It completes only missing
pitch tracks for public comparison clips. Repeat without `--fill-missing`
to read the evidence without running any evaluator.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prominence --source PRIVATE --fleurs DONE --voices MAIN --session NEW --fill-missing
```

For English, German, Spanish, Italian, Portuguese and Russian, compare
two separated vowels in a word with exactly one
[primary stress mark](https://github.com/espeak-ng/espeak-ng/blob/master/docs/phonemes.md).
Group eligible words by their pronunciation without the mark. Exclude
forms eligible on development recordings. Hide vowel identity when locating
both sounds. Both phone readers must yield a unique position on every
best alignment and agree to within 60 ms.

Compare pitch, level, spacing between nearby phone emissions and the
relative frequencies of each decoded vowel at marked positions in
development. Spacing is a proxy for local timing. Report both the
available checks and the subset supporting all four. Give each mark
position equal weight, half credit to a tie and no estimate for a
missing direction. Repeat level measurements 120 ms later as a control.
[Cue use varies across languages](https://pubmed.ncbi.nlm.nih.gov/24686836/).
The dictionary supplies hypotheses. Neither it nor the listeners in
that paper supply labels for the recordings here. Do not treat the
agreement as lexical accuracy or an accent rating.

### Check pitch accent and stress with marked natural speech

Use the two natural recording tables from Sun et al.,
[Prosodic ABX](https://arxiv.org/abs/2604.02102). The
[release](https://huggingface.co/datasets/HaitongSUN/prosodic-abx/tree/d607806619aba678030dac10ea086fb19347205a)
lists [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
The authors provide speaker-reviewed lexical labels and word times.
This local comparison tests acoustic cues. It does not reproduce their
representation benchmark. Never use these evaluation files for training.

Use approved files only. Keep `japanese_pitch_accent.parquet` and
`english_stress.parquet` in `build/private/qc/PRIVATE/prosodic/`.
Preparation and scoring use the private CPython 3.14 Apple Silicon
[PyArrow 26.0.1](https://pypi.org/project/pyarrow/26.0.1/) wheel and a
matching `uv pip install --no-index --no-deps --target reader` from that
wheel in the same folder. Check the sizes, revision and hashes in
`scripts/qc/prosodic_inputs.py` before use. This optional reader is
separate from the locked evaluators and is unnecessary for replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session NEW --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session NEW --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session NEW --step report
```

Keep the full sentences, filter the 48 kHz audio and decimate to
16 kHz mono PCM16 with no delay or level normalization. The score step
recreates and compares every input before running only the two pitch
models. Retain frames supported by the independent periodicity check
and remove likely subharmonic errors. Measure pitch and waveform level
separately in the central portion of equal time slices. Treat slicing
as an approximation to the actual mora or syllable boundaries.

For Japanese, compare the same speaker and carrier using the earlier
of two possible falls, or the marked fall against no fall. If it is
word-final the comparison may enter the following context. For English,
compare each speaker’s readings of the same word under the two stress
labels. Use the median per label and require all readings. Count
missing contrasts, ties and unsupported measurements. Move both windows
by 40 and 120 ms each way on the same eligible pairs.

For individual recordings, compare a first-position label with all
other labels. Choose the cutoff with the best balanced accuracy using
only the first halves of the speakers and forms in fixed hash order.
Test on the other halves, without sharing speakers or forms. Keep
mixed cases out of this check. The cuts are diagnostic. The prior
dictionary check and the generated speech still require their own
evidence, particularly for unmarked word boundaries.

#### Match a marked word across speakers

Follow the [Prosodic ABX study](https://arxiv.org/abs/2604.02102) with
an independent comparison using the existing
[XLSR phone recognizer](https://huggingface.co/facebook/wav2vec2-xlsr-53-espeak-cv-ft/tree/2c733782da5604684829819a5eb744c193fe9398)
and its locked Torch environment. No training, new weights or extra
recordings are needed. Omit `--measure-abx` to replay from cached distances.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls prosodic --source PRIVATE --session DONE --step report --abx-session NEW --measure-abx
```

One speaker supplies both alternatives. A different speaker supplies
the unknown reading. Require both labels from both people. Clip each
marked word before extracting the log-mel spectrum, encoder input,
layers 6, 12, 18 and 24 and square roots of the final phone probabilities.
The model receives audio only. Use cosine distance and dynamic time
warping with unit horizontal, vertical and diagonal steps. Minimize
the sum, prefer the shortest path on ties and divide by its length.
Save distances without activations.

Count closer matches, giving half credit to a tie. Average by probe
label, anchor pair, ordered speaker pair, context and form. Retain
individual method results. Also select a method on the development
half and report it on the separate speakers and forms. In English
repeat without any probe sharing a carrier sentence with either
alternative. Check how far sentence identity alone gets. Japanese
keeps a matched carrier per contrast. Counts, model, frame cost and
weighting are specific to this implementation. The check assumes known
word boundaries and two labeled examples. It cannot verify an isolated
voice or score an arbitrary sentence.

#### Find a marked word using another speaker’s timing

Append `--word-session NEW --measure-words` to the previous ABX replay,
without `--measure-abx`. Omit `--measure-words` for subsequent replays.
Use only the verified public sentences. A single run uses the same
locked XLSR model, without labels or text as inputs. It recomputes
the earlier anchor distances and checks them before making a comparison.

Temporarily hide one reading’s marks. Align each other speaker’s
reading of the same carrier using the log-mel spectral shape. Transfer
the two word boundaries along a minimum-cost path. Take a median within
each speaker, then across speakers. Compare the error with simply
scaling times by the length of the recording. Keep the longer of the
two boundary errors, plus the individual start and end statistics.

Compare the estimated interval with the original marked one. Use the
previous development layer choice. Require two or more other speakers
offering both labels and exclude the same English sentence. Each
speaker gets one vote over all their eligible example pairs. Report
ties, inadequate support and out-of-range windows separately. The
alternate count requiring two thirds of the speakers is descriptive.
This checks a known word in a known context. It assumes the passage
is present. It cannot independently verify language, wording or
pronunciation.

#### Compare marked words across the three generation modes

This optional exercise tests the installed models with public evaluation
sentences from [Prosodic ABX](https://huggingface.co/datasets/HaitongSUN/prosodic-abx)
by Sun and colleagues, under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
Keep the original source, license and revision with the private results.
Use only the marked text for generation. No recorded speaker supplies a
voice reference. The four synthetic sources come from a verified
[main voice study](#compare-the-three-shipping-voice-paths-in-development).
All stages require the pinned tables and isolated reader, including replay.

After the word timing comparison above, use a clean optimized CLI build
and a fresh session. Keep the same checkout throughout collection.

```sh
QVOICE_LEAD_ONLY=1 scripts/build.sh cli-optimized
vocello_marked_word_study() {
  QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls word-panel --source PRIVATE \
    --controls PROSODIC --abx ABX --timing TIMING --voices MAIN --session NEW "$@"
}
vocello_marked_word_study --step plan
vocello_marked_word_study --step collect --stage voices
vocello_marked_word_study --step collect --stage reuse
vocello_marked_word_study --step measure
vocello_marked_word_study --step report
```

Replay only the final command using the original arguments. For an
interruption after all render receipts exist but before the stage
analysis, use `--step score --stage STAGE`. Keep failed attempts and
refusals. Never change a seed or substitute a new reference to fill a gap.

Choose eight forms per language with at least eight recorded speakers
supporting each sentence label. Keep two different labels for each
form. Exclude earlier script pool and reserved text overlaps. Fix the
same seed within a contrast across Built-in, Design and both same-language
Clone routes. Alternate two Design briefs and the corresponding synthetic
references. Use one Built-in voice per language. Count distinct waveforms.

Score words separately. Measure the local contrast on each available
interval with the same timing and speaker votes as the natural controls.
On the selected natural controls check the two readings within each
speaker, separating missing recordings and labels that differ from
the requested contrast. The evaluator never sees that speaker in its
own labeled comparisons.
For generated pairs require both recognizers to reproduce both complete
scripts. Keep one-sided and inconclusive responses in the counts. A
consensus label is one reference for the requested form. No result
certifies a pronunciation or applies to unmarked everyday speech.

#### Check the recognizers on the same natural sentences

If exact transcription makes a contrast unavailable, inspect the
same words on the original public recordings. Reuse the shell function
and completed session above. Only the first command runs the local
recognizers on any missing controls. For replay use only the second.

```sh
vocello_marked_word_study --step report --text-session CHECK --recognize-controls
vocello_marked_word_study --step report --text-session CHECK
```

This optional follow-up compares the ordered pair of normalized
transcripts from the two standard recognizers. Require both to match
their respective outputs on the same recording by at least two other
speakers. Count matches for the requested sentence, its paired alternative,
both or neither. The control's own speaker cannot contribute to either
count. Report the original exactness and large discrepancies alongside
this comparison. A recurring spelling can still be wrong. The study
does not excuse discrepancies or change eligibility.

On a completed text replay, check how often the Japanese dictionary
maps the two written prompts to identical kana. Use the same reader
on both recognizers' transcripts, with the [locked ONNX runtime](qc.md#sound-level-transcript-scoring).

```sh
vocello_marked_word_study --step report --text-session CHECK --compare-kana
```

The report separates exact script and dictionary matches. Both
recognizers must supply usable Japanese output for a kana comparison.
Keep large discrepancies visible even when spellings converge. Count
pairs within the same speaker or generation path. Check the two
acoustic preferences separately. Dictionary conversion cannot resolve
pitch accent, prove that a word was spoken or validate a homophone.

For each generated take, also report complete 20 ms frame levels
at −60, −50 and −40 dBFS. Compare the longest quiet interval with
the earlier [single addition](#locate-a-possible-addition),
[repeated script and repeated text](#separate-repeated-words-from-repeated-audio)
checks. Activity is not a speech label. These checks cannot justify
cutting audio or overriding Fast QC.

### Look for pitch falls inside Japanese words

The [UniDic accent field](https://github.com/polm/unidic-py)
offers possible accent positions. Use only common nouns with a single
entry, away from adjacent nouns and affixes. Group contracted sounds,
count special timing units and skip boundaries without two separate
vowel anchors. Use the locked dictionary locally and require the cached
katakana reading to match. The 160 development and 160 check readings
stay separate. The generated sample counts a script and PCM once.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs DONE --voices MAIN --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs DONE --voices MAIN --session NEW
```

Both phoneme decoders must match the adjacent vowel positions on every
best alignment, with centers within 60 ms between tracks. Require three
supported pitch samples in each five-frame window. Compare the fall at
dictionary positions against other internal boundaries. Check the same
vowel pair and position, fresh readings and time shifts of 120 ms.
Missing comparisons stay unassessed. An area under the curve of 0.5 is
chance ordering. Count the readings and boundaries separately.

These are dictionary hypotheses. A [study of Japanese accent](https://doi.org/10.1250/ast.e26.42)
also finds cues in the following phrase. Regional variation, word
combinations, focus and devoicing can change the result. This test
cannot establish pitch-accent accuracy or naturalness.

#### Repeat the Japanese check on additional readings

Use the same pinned public archives and an existing FLEURS session.
Skip the original 160 distinct texts per split. Take the next 336 and
144 in the original hash order before examining their speech. Verify
separation by text, token and waveform. There are no speaker IDs.
Keep the same alignment, dictionary, voicing, pitch and timing rules.
No voice generation or transcription is required.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs CONTROLS --session NEW --additional --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls nuclei --source PRIVATE --fleurs CONTROLS --session NEW --additional
```

Inspect the two splits separately, including the number of usable marked
falls and the early and late controls. The sensitivity calculation
resamples eligible passages with replacement, keeping their positions
together. Some speakers may recur. It cannot estimate uncertainty across
speakers or establish that the accent was appropriate. Keep the first
comparison even if a later check looks better.

### Check speaker identification and rejection

Use one completed human controls run with known speaker groups. If some
embeddings are missing, substitute `--fill-missing` for `--record` on
the first command. This runs only the speaker evaluator on the selected
public controls. It preserves the original run and records the new
measurements separately. Both commands below read existing local results.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --session NEW
```

Keep families in their original halves. Exclude IDs with more than one
language, duplicate normalized scripts and families without two recordings.
Choose an enrollment and an unseen script in a fixed order. Compare each
query to its enrollment and eight other speakers from the same language
and half. Remove the enrollment to test what happens when the right
speaker is absent. Withhold a result when any required embedding is missing.
Repeat for the four-second window nearest the center of each clip.

Report rank separately from absolute rejection. For each duration, use at
least 100 calibration probes to set a strict boundary with at most 5% false
accepts among the eight-rival trials. Report errors on the other speakers.
Rivals recur across trials. The development target does not guarantee a
population error rate. These speaker IDs, recordings and boundaries have
no authority over product takes, cross-language similarity or perception.
FLEURS lacks the speaker identities needed for this check.

Test whether a high error count depends on the choice of recording or
the number of alternatives. Use the same controls run and speaker
session. This replays the complete original comparison. It uses no new
models. Omit `--record` on replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --gallery-from SPEAKERS --session NEW --record
```

For each query, take all available same-language rivals in its split.
Compute the exact chance of a wrong acceptance for one, two, four or
eight uniformly selected rivals without replacement. Average over
queries. Repeat with the enrollment and query roles exchanged. Use
the original calibration thresholds throughout. For the duration
comparison keep only queries and enrollments with a complete four-second
window and at least eight eligible alternatives. Compare full recordings
on those queries before and after restricting the rivals. Compare the
center windows using those same rivals. The results describe this
sample. Duration, language, corpus and recording conditions can covary.
Do not use these observations to fit another threshold.

With a verified speaker session, test temporary speaker changes on
anonymous controls. Use the same controls run. These private edits
serve only to measure how the score responds. Do not play or distribute them.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --changes-from SPEAKERS --session NEW --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run RUN --changes-from SPEAKERS --session NEW
```

Require four seconds for enrollment and ten for the independent query.
Use eight eligible check families per language in a stable order. The next
family supplies a different speaker of the same language. A language with
too few families has no result. Compare an unchanged ten-second center
with one-, two- and four-second interventions. Rotate the halves of each
insert, smooth the three cuts and level-match when possible. The control
uses the same speaker. The alternative uses the other speaker. Quiet
interventions and incomplete comparisons count as unavailable.

Report whole, centered and worst four-second results separately. Test
both rejection at the original calibration boundary and whether the
other speaker is closer. Pick the worst window by its score against the
target alone. The centered probe knows the location. The worst probe
searches seven windows without adjusting its threshold. Neither error
rate estimates quality on generated speech. Participants recur and words
may differ. This experiment cannot identify anyone or qualify Clone.

To test one-second changes, repeat both commands with `--short-windows`
and a fresh session. This uses the next eight eligible families per language,
with the same four-second enrollments for every comparison. Each edit
produces a ten-second file and thirteen one-second crops. Keep only pairs
with every view in both arms. Compare the known center, a half-second
timing error on either side and two searches at seven equally spaced
centers. A third search uses six intervening centers. Count a unique
minimum as localized at the true center or either nearest center for the
offset search. Keep location ties separate. The descriptive AUC counts
all same-edit versus different-edit target score orderings with half
credit for ties. Compare it with the paired drops and forced choice
against the known rival. No cutoff transfers to the shorter windows.

#### Test same-language speaker normalization

Use the same original and reversed assignments when testing the effect
of changing how scores are compared. The optional comparison needs only
the verified whole-recording embeddings from the original speaker study
above. Omit `--record` after the first check.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls speakers --run CONTROLS --normalize-from ORIGINAL --session NEW --record
```

Choose 12 calibration speakers in the same language by stable hash.
Exclude the target and all eight alternatives. Keep each comparison
speaker's first recording fixed. Compare the raw cosine, the cosine
minus the average of the two background means and
[symmetric normalization](https://www.isca-archive.org/interspeech_2017/matejka17_interspeech.html).
The last averages the two standardized scores against the same group.
If there are too few speakers or either background has negligible
variation, leave the trial out of all three comparisons.

For each measure, set a common boundary across languages using the
strongest of eight incorrect scores per calibration query. Require a
strict excess over the cutoff allowing at most 0%, 1% or 5% of those
scores above it. Keep the original boundaries for the reversed trial.
Inspect both new and resolved wrong accepts and missed target voices.
These are repeated, previously examined public data. No boundary
applies to a generated or personal voice.

#### Compare a second local verifier

This optional comparison replays the approved public controls, the
synthetic panels below and the repeated Korean references. It has no
arbitrary file input. It does not access personal voices, listeners,
the model hub or any online judge. Never train on these recordings.

Use an authorized local copy of WeSpeaker's
[VoxCeleb ResNet34-LM](https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM/tree/f0c48c298fd835726c27956a5d617bad7115627e)
(the model card lists CC BY 4.0). The file belongs at
`build/private/qc/PRIVATE/wespeaker/voxceleb_resnet34_LM.onnx`.
The runner verifies its exact size and SHA-256. It needs the existing
locked Torch and ONNX environments. No download or install occurs.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls verifier --source PRIVATE --run CONTROLS \
  --speakers ORIGINAL --main MAIN --short SHORT --crossed CROSSED --repeated REPEATED \
  --pitch PITCH --combined COMBINED --session NEW --measure
```

Omit `--measure` to reproduce the comparison with saved vectors. A new
collection uses a new session. Run only with the Mac free. Check the
private parent plans and exact inputs before any measurement. The
[WeSpeaker front end](https://github.com/wenet-e2e/wespeaker/blob/master/wespeaker/cli/speaker.py)
uses unnormalized PCM, 16 kHz mono, 80 Kaldi filterbanks, 25 ms Hamming
frames at 10 ms, no dither and per-recording mean subtraction. The
[ONNX export](https://github.com/wenet-e2e/wespeaker/blob/master/wespeaker/bin/export_onnx.py)
returns 256 values. Features pass through an anonymous temporary file.
Keep vectors in the ignored study directory with the input, model,
implementation and runtime digests.

Use identical enrollment and query assignments for both models. Test
each and an equal mean of the cosine scores. Derive each boundary only
from the original development speakers. A fourth comparison requires
both models to select the same unique winner above their respective
boundaries. Count ties separately and retain the original cutoffs for
reversed assignments. The public check already exposed false accepts.
It cannot qualify a new scoring rule.

For synthetic requests, retain every planned rival and compare rankings
and changes within each model. Compare two Clone routes only on the same
reference. Track the words separately even when both scores improve.

To check the effect of rival selection, rerun the verified comparison
with `--all-rivals-session SETS --record`, omitting `--measure`. Drop
`--record` for replay. The calculation counts every same-language set
of one, two, four and eight other speakers with equal probability. A
unique rival must beat every other selected rival. Under agreement it
must do so on both scores. When the actual speaker is present the
rival must also beat them. Ties abstain. Average by query to avoid
overweighting languages with many possible subsets.

To test whether a higher cutoff alone has the same effect as agreement,
align the three individual score rules to the agreement rule’s expected
false acceptance rate on development sets of eight. Freeze these
boundaries for both evaluation directions. The same recordings and
speakers recur. This is a sensitivity check with no independent
confirmation, new human labels or runtime effect.
For complete Design groups, compare phrasing order with pitch and pace
changes. A requested profile describes a voice without identifying a person.
No result certifies naturalness, a particular speaker or accent.

### Compare the three shipping voice paths in development

This one-time local study requires a clean checkpoint, a quiet Mac with no
workers, all three catalog models, the pinned private synthetic brief set and
the locked evaluators. It excludes personal voices, confirmation samples
and the prospective draw. Use only the existing calibration script pool. A
fresh checkout alone cannot recreate the private brief set.

```sh
QVOICE_LEAD_ONLY=1 scripts/build.sh cli-optimized
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step collect --stage references
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step collect --stage reuse
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --step report --stage voices
```

Keep the plan, all attempts and any incomplete stage. Use `--step score` only
when rendering finished and no scoring files exist yet. Report rechecks earlier
stages and their measurement inputs without synthesizing. Keep every refusal,
missing reference and evaluator gap. Use a fresh session and a recorded reason
for another collection. Keep output private and clear of training.

For each delivered control, replay the target text normalization and
check the exact input digests. Include the unmodified reference bytes,
the trimmed reference script when supplied, Design punctuation removal
and the current English diction rule. Check the model ID, selection,
conditioning route and seed. Report any change of resolved language on
Auto separately. These checks cover the fixed free-form controls only.

1. Render 60 Design references with two profiles and three scripts in each
   language. Use only synthetic outputs from this session. Enrollment uses its
   own CLI library. The app's Save Take workflow needs separate UI validation.
2. Attempt 80 reuse cases. Test both same-language and cross-language Clone,
   with matched audio-only and transcript-backed conditions where possible.
   The first eligible candidate in the fixed order with dual normalized ASR
   agreement supplies the conditioning script. Record that selection bias.
   This is machine evidence only. Withhold the transcript route if none qualify.
3. Request 370 Built-in and 110 additional Design takes. Rotate speaker,
   script length and instruction. Compare neutral, explicit instruction and
   Auto. Use another script for identity ranking, require all rivals, and check
   20 fixed-seed repeats separately. Directional analyses require dual-exact
   words on both sides. Report register in semitones, elapsed pace change in
   percent, level and periodicity as proxies. Never equate a positive proxy with
   good delivery. No automatic judgment of accent authenticity or naturalness.

An optional short-reference study uses a **new** session. Add
`--short-references` to every voices command in that study. Run plan,
collect references, collect reuse, then report reuse. Stop there. The
study reserves six other short calibration scripts per profile in
Korean, Russian, Japanese, Portuguese, French and English. It keeps 48 original
target requests and adds 20 French or English targets with other-language
references. Show all 140 attempts separately. Never replace the original
missing references, change the seed or select a transcript by hand.

Read `paired` as the second condition minus the first. For Clone, compare
transcript-backed with audio-only on the same reference. For Built-in,
compare the instruction or Auto with neutral. Exact matches gained and
lost are separate from changes in speaker similarity, rank margin and
phoneme distance. Reference pitch distance is available only when both
scripts matched exactly. Missing references, unavailable scores and
refusals keep their own counts.

To follow up a one-sided pitch result, use `--pitch-panel` with the
same private briefs and a new session. This costs 380 local requests.
Use the optimized CLI at a clean checkpoint as above. Keep this separate
from the short-reference session and routine tests.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --pitch-panel --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --pitch-panel --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --pitch-panel --step report --stage voices
```

For all ten languages, request low and high pitch for each of the nine
Built-in voices and for Design. Keep the wording and seed identical
within a pair. Add plain Built-in readings and separate enrollment text.
Use two unused calibration scripts per language. Check executed target
digests and instruction differences. The plain English path can still
receive the engine's normal diction reinforcement.

Compare high minus low, high minus plain and plain minus low. Count strict
ordering only for complete triples. Report all supported estimates,
then results with dual exact words, then the subset that also outranks
the eight speaker rivals. Show changes smaller than one semitone
separately. A semitone here is a descriptive scale, not an acceptance
threshold. One seed and passage cannot certify style, quality or accent.

The report separates the two top language labels from the calibrated
wrong-language detector. It also compares each full four-second window
with the same complete bank as the whole clip. A rank change can reflect
short speech or background noise. Check the weakest interval in context.
For Clone, look for reference-only phrases supported by both recognizers
on both files. Exclude phrases in the target. The minimum is six normalized
characters in Chinese, Japanese and Korean, three words elsewhere.
Shorter fragments, paraphrases and translation can escape this check.
An overlap is a review lead, never proof that sound was copied.

#### Run a short rotation

Use this optional Mac diagnosis for a change that could affect a known
problem. It does not replace RF-57, a release check or independent
validation. It intentionally includes findings from earlier runs.
Keep the usual lead-only, build, privacy and fixed-seed rules above.

Set one rotation from 1 through 9 before generating. Use the same number
for paired runs and a new session for each. Use the next number on a
later investigation. No routine check invokes this work.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step collect --stage references
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step collect --stage reuse
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --rotation 1 --source PRIVATE --session NEW --step report --stage voices
```

The rotation selects up to 118 original requests. It covers all ten
languages, the three modes, two Clone paths, and Korean sources for French
and Italian. It preserves the Japanese extension, earlier refusals and
four pitch contrasts. Each language rotates through nine Built-in voices
and five Design contrasts. Overlaps run only once. The fixed reference
must meet both recognizers' exact reading, duration and stop criteria.
Keep both missing Clone requests if it fails. Never replace a recording.

Compare the plan identity, three run records, refusals and missing inputs.
The `rotation` block keeps major word discrepancies, absent outputs and
high-minus-low semitones on supported exact pairs. Examine the matched
Clone and instruction tables separately. Direction alone cannot prove
quality. The short selection omits full speaker galleries, most scripts
and all long projects. [Replay Korean sentences](#locate-a-missing-sentence)
separately. Never infer population rates from this selection.

#### Compare two completed Mac voice studies

Use the same study and rotation number on two separate draws. For the
first comparison of a rotation, supply the three original studies.
Omit `--record` to verify a saved comparison. Both forms replay the
plan, recordings and cached results without running the models.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voice-compare --source PRIVATE --baseline EARLIER --candidate LATER --session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voice-compare --source PRIVATE --baseline MAIN --short SHORT --pitch PITCH --candidate ROTATION --session OTHER --record
```

The second form assigns Korean reference draws and their Clone requests
to the short study, the fixed pitch pairs to the pitch study and the
rest to the main study before reading outcomes. These assignments
prevent choosing a favorable result when two studies share a request.

Inspect the 30 cells and both Clone routes. Zero attempts means no
coverage. Count both outcomes even if a file is missing. Compare audio
only on matching requests with the same effective conditioning, including
the selected reference, reference PCM and transcript. A regenerated WAV
can carry different file metadata. Report those differences separately.
Keep model changes and end conditions visible. Reusing a generation ID
invalidates a comparison.

Exact wording, large discrepancies and language agreement have separate
transition counts. Missing observations cannot count as improvements.
Positive differences mean a higher value on the later draw. They are
descriptive for duration, register and range in semitones, speaker
similarity, phone error and each track's peak vowel event rate.
No outcome here licenses a product change or replaces a paired screen.

### Test pitch and speed in the same Design brief

Use the same private phrases, optimized CLI and clean checkpoint.
This separate comparison has 160 requests. Use a new session.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --combined-design --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --combined-design --step collect --stage voices
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls voices --source PRIVATE --session NEW --combined-design --step report --stage voices
```

For each language, use two fresh calibration scripts after excluding
reserved passages and the earlier panels. Each script gets one fixed
seed, two pitch levels, two speeds and both phrase orders. Hold speed
and order fixed for the pitch comparison. Hold pitch and order fixed
for speed. Also check whether both phone decoders find more vowel events
per second. Count refusals and keep the subset with two exact readings
on both recognizers separate. The requested direction must hold on
all four comparisons within an order. For the stricter test, the
smaller effect across orders must exceed both absolute changes from
reordering alone, on every comparison. Use semitones and log duration
ratios, converting the median speed effect to percent for display.
Neither result establishes that a rendition sounds good.

### Check sensitivity to different pronunciation conventions

Use only the installed, locked eSpeak NG runtime with its
[synchronous audio callback](https://github.com/espeak-ng/espeak-ng/blob/1.52.0/src/include/espeak-ng/speak_lib.h).
No playback or product voices are created. Keep the artificial
waveforms private and out of training. The first call makes controls,
the second runs the two phone decoders and the third checks stored
waveforms, results and calculations. A completed primary panel is required.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --step report
```

The diagnostic contrasts US and British English, Latin American and
European Spanish, and Brazilian and European Portuguese. For each
language use the two accent passages from the primary panel and 18
other calibration texts. Keep the same words at two rates for each
configuration. Compare both phone sequences against both reading
paths, preserving different R sounds. Identical paths abstain.

For a passage to support the narrower comparison, both decoders must
move toward the other path at both rates, by more than the largest
shift caused by speed alone on that decoder. Check neutral against
instructed Built-in speech and compare the two Design briefs. Separate
agreement on the words from direction of movement. The dictionaries
and artificial readings share a source and can embed the same errors.
Regional models are broad proxies. They cannot establish an authentic
accent or cover the other seven languages.

Compare the same dictionaries against the stored CTC outputs with a
separate session. The original report must still reproduce. This runs
locally without new inference.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session PREVIOUS --step report --posterior-session NEW --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session PREVIOUS --step report --posterior-session NEW
```

Sum the probabilities of every frame sequence that spells each entire
broad pronunciation. Collapse raw token repeats before projecting to
broad characters. Distinct token IDs may represent the same character.
Preserve the two frame clocks and normalize each log ratio by its frame
count. Positive scores favor the second path. Equal paths, uncovered
symbols, impossible readings and over-budget comparisons abstain.
The comparison table includes only texts usable at both rates, with both
dictionaries, decoders and methods. The receipt binds the posterior bytes
read now. The original runner JSON does not attest to their digest.

#### Test both regional requests on more informative words

When the dictionaries coincide on a passage, even a faithful accent
change can be invisible. A separate optional study looks for clearer
contrasts. It excludes the previous regional controls, prior primary,
short, pitch, crossed and combined study texts, digits and reserved
scripts. In English, Portuguese and Spanish, rank the remaining calibration
texts by phone edit distance divided by the longer pronunciation. Choose
four per language **before** either phone model or the CLI runs.

Start from a clean optimized CLI. Planning generates the local dictionary
controls and fixes the scripts, instructions and seeds. Scoring requests
both regions explicitly from two Built-in speakers and Voice Design.
These 72 requests have no neutral arm. Omit the last two commands for
the cheaper decoded-only analysis.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step prepare
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step report
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step report --posterior-session OTHER --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls regional --source PRIVATE --voices MAIN --session NEW --targeted --step report --posterior-session OTHER
```

Keep every selected text even if its artificial control fails. The
speed contrast tests specificity on each passage. Count exact text
and paired directions separately. A direction on deliberately selected
material cannot certify an accent on arbitrary speech.

### Compare Clone routes on fresh target passages

This optional Mac follow-up tests a wording concern after the short-reference
study. It uses only that study’s verified synthetic Korean and English voices.
For each source, both profiles must already have a usable reference matching
both recognizers. Reuse each identical recording with and without its text.
Hold the target, seed and requested profile fixed when changing sources.
The source language, source script and source recording change together.
That comparison alone cannot isolate the effect of language.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --session NEW --step collect
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --session NEW --step report
```

Use the same clean optimized CLI and host checks as the primary panel.
Planning selects three other calibration passages in each of French,
Italian, Korean and English. Exclude every script in the original panel,
the short-reference panel and the pitch panel, plus reserved text.
Collection generates and scores 96 requests. Use `--step score` only
to finish a verified render with no analysis receipt. If the QC run
already completed, this rechecks it without generating or scoring anew.
Verify reference, literal transcript, seed, normalized target, route
and language on each delivery. For the simple texts here, check the exact
target digest after native whitespace, quotation mark and NFC normalization.
Report missing pairs, both content directions and voice similarity changes
together. A source-language label from one recognizer is a diagnostic
lead. It cannot prove a switch, leak, accent or voice identity.

#### Change the recording of the same Korean script

To test a concentration of errors on one recording, freeze the crossed
study as the parent. Each Korean profile keeps its own original source
text and instructions. Six new seeds per profile give twelve synthetic
Design requests. Each has the original three French and three Italian
targets, with both Clone routes and the same target seeds. This is an
optional follow-up on development examples. Never substitute a different
recording when one is refused or fails eligibility.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step plan
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step collect --stage references
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step collect --stage reuse
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step report --stage reuse
```

Require a one to thirty second recording, normal end of speech and exact
text from both recognizers for both routes. If none qualify, stop at the
reference report. Otherwise count missing pairs in the 144 requests.
Check distinct PCM and compare within each profile. Across profiles the
source script may differ. Multiple readings share the same targets and
recordings, so the request count is not an independent sample size.

#### Isolate language identification in the recognizers

Use the completed Korean replication above. This optional comparison
keeps all audio fixed. Its first command runs both installed recognizers
in separate local processes. The engines get only audio and the target
language. Check the effect against the saved unconstrained decodes.
The second command replays the private evidence without loading models.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step report --stage reuse --language-session CHECK --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls crossed --source PRIVATE --short SHORT --repeat-of CROSSED --session NEW --step report --stage reuse --language-session CHECK
```

As a negative control, decode each eligible Korean source under each
incorrect hint. Check every reading against all three targets in the
hinted language. Separately rank the intended broad phone path among
its language peers and among all eight scripts using both saved phone
models. Path lengths and dictionary accuracy influence the ranking.
Keep missing and split preferences. A closed choice can pick the right
script even when words are badly spoken. Hinted readings stay isolated
from the scoring cache and supply no language, accuracy or identity gate.

For a separate position-by-position comparison use the same report
command with `--position-session POSITIONS` in place of `--language-session CHECK`.
Include `--record` once, then omit it for replay. This reads only the
existing word and phone results. Compare the audio-only and transcript
routes on the same source recording, seed and prompt. Keep the original
English and Korean sources distinct from the later Korean recordings.

At each intended word or broad phone, consider all alignments of minimum
edit distance. Count support only if both recognizers agree on the target
on every path. Count contrary evidence only if neither can match it.
Keep unknowns, optional French phones and missing coverage separate.
Report gains and losses independently. A recurring change must appear
on at least half the later available recordings and on both voice
profiles. Compare those positions with the first two recordings from
each source language. Neither repeated prompts nor an alternate
pronunciation establish a verified reading error.

### Check the specific reference and competing voices

Compare the primary panel with the short-reference supplement. The
first command records a new private analysis. Remove `--record` to
verify every measurement without new generation or model execution.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc controls rivals --source PRIVATE --voices MAIN --short SHORT --session NEW --record
```

For each output, repeat the two-profile choice with all nine Built-in
voices added as rivals in the reference language. Require the entire
gallery. Compare the whole clip and four-second windows. Separately
test whether other readings of the same brief group together across
different scripts. A brief does not guarantee a distinct speaker.

For requests shared by the two studies, keep the route, words, seed
and target model fixed. Compare each output with both recordings from
its Design profile. Compute the average of the two own-minus-alternate
similarity margins. Report the assignment and whether each output
individually favored its own recording. These comparisons share prompts
and recordings. Do not infer a reference length effect, a listening
preference or a real identity from the ranks.

## Choose the smallest audio check

Start with `scripts/dev.sh check --dry-run --json` and the normal repository
checks. Select additional audio work by the claim under test. These time
budgets are planning targets. Never truncate a screen, drop a refusal or
turn a missing measurement into a pass to stay within a budget.

| Change or question | First check | When to expand | Target |
| --- | --- | --- | --- |
| Report, queue or documentation | Focused fixture tests, retained summary and strict gate | Inspect changed coverage with the command below. No synthesis for a reporting change. | 2–5 min |
| Localized accuracy concern | Verify existing paired renders, cached scores, phonemes and listening budget | Missing or inconsistent receipts stop reuse. Keep original failures. Plan a separate experiment for new draws. | 10–20 min |
| Engine or sampling change | Register RF-57 before changing samples. Check repeat and noise evidence. | Generate every candidate request. Only the verified [exact comparison](#exact-metal-4-comparisons) can omit candidate scoring. Use [paired screens](#paired-screens-for-a-change-that-alters-samples) for changed samples. | 30–60 min initial investigation |
| Release candidate | Check the roadmap gate, exact commit, builds, CI and physical device evidence | Complete all required checks, including any missing source-bound evidence. | 1–3 hours planning target, unverified |
| New model, evaluator or calibration | Separate characterization with a fresh scoring identity where applicable | Refit on disjoint controls and qualify independently before claiming coverage. | Budget separately |

When a recording is already available, start with the smallest matching
replay. See the [current checkpoint](../development-progress.md#resume-now)
for the verified session and run IDs. Replays use the stored evidence
on a clean checkout. No model download, generation or listening is needed.

| Saved evidence | First replay | Follow-up |
| --- | --- | --- |
| Korean long take | [Scan every sentence](#locate-a-missing-sentence) | [Compare phoneme warnings with the scan](#recover-missing-section-inputs-for-offline-qc) using `--step triage`. Check the [voice across a replacement](#check-the-voice-across-a-replacement) separately. |
| Korean or Japanese decoder history | [Recheck sensitivity to the input text](#measure-sensitivity-to-a-sentence-using-fixed-audio-codes) with `--step report --peaks` | Save the optimized native fixture for new probes. |
| Slow Japanese reading | [Separate quiet and recognized intervals](#account-for-elapsed-time-in-japanese-readings) | [Inspect the extra sound](#check-unassigned-japanese-audio-for-voicing) on the saved pitch run. |
| Same-speaker Clone alternatives | [Recheck reference choices](#same-speaker-reference-comparison) with `--choices` | Compare recognition errors, refusals and speaker similarity on the same requests. |

### Triage retained coverage

Read the summary and strict gate for each `quality-screen` run first. Pass
one `--run` per distinct run. The following command reads the retained JSON
once per run without opening audio or running models.

```sh
scripts/dev.sh qc multimodal coverage --run quality-screen-20261214-021456-bd5a --run quality-screen-20261214-012226-c0f6
```

It requires completed screens with current scoring and a common matching
human calibration and evaluation. Totals count decisions across those runs.
Overlapping populations are possible. `both` is a subset of the missing and
unqualified counts. Keep the strict gate outcome for each run separately.

- `missingInputRoutes` preserves detections first. Inspect unexpected
  omissions and inconsistent timing. A short gap with only the excerpt
  absent or no gap with both gap-specific values absent has no excerpt
  to retry. Never impute zero, clear a detection or mark that dimension
  assessed. A change to applicability requires a new scoring identity,
  calibration and independent evidence.
- After checking host ownership, append `--pause-plan` to compare pause
  coverage by source punctuation. It verifies the original screen plan,
  local PCM and cached recognition. It groups the input text before
  consulting the gap evidence. Interior sentence marks and line breaks
  take precedence over phrase marks. Other punctuation or symbols go
  into a separate ambiguous group. Unmarked text can still need a pause.
  Treat decimals and abbreviations conservatively. Counts for unqualified
  decisions overlap the missing-input groups. The rule excludes zero
  decisions. Test any proposed exemption on separately graded examples of
  natural continuous speech, legitimate pauses and missed required pauses.
- After the host ownership check, append `--explain` to replay retained
  control features under the cache lock. It verifies the recorded split,
  model identities, control digest and the check rates and bounds for
  affected false-alarm cells. Each alarm counts once under the feature
  with the highest percentile, using detector order on ties. Speaker
  counts show concentration. The control digest binds tokens and scoring,
  not every feature byte. These counts guide investigation only.

For an estimate of the extra listening work, run the following on a clean
checkout after checking host ownership. Supply distinct quality screens.
This replays the existing content review rule with cached results and
checks the control split, model identities and recording digests.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal review-cost --run quality-screen-20261214-021456-bd5a --run quality-screen-20261214-012226-c0f6
```

`humanCheck` covers only the original check speakers. A recording counts
once in `union` if both recognizers reach 50% full edits, both identify
a non-target language, the Korean last sentence needs review, or either
reading is capped or unusable. Overlap counts include the intersection
of high errors and non-target language. The rate among two usable
readings excludes abstentions. Compare the original ASR cut on human
checks and recorded ASR decisions on generated takes separately. A
missing or unqualified decision counts separately from a pass.

The review rate describes workload. No control has been adjudicated as a
true or false alert here. The recording-level intervals ignore clustering.
Use the family counts alongside them. Control families denote speakers,
whereas screen families can group scripts. The manifest inventory
distinguishes new files from new speakers on the check side in the eight
default corpus groups. It does not enroll additional recordings.
`controlPlanning` uses the current two-sided bounds and rounding to show
the smallest hypothetical check populations for zero to three alerts.
Only cells blocked by uncertainty alone receive a precision calculation.
Set any future study size in advance. Never add examples until an
observed result crosses a threshold or treat these calculations as
qualification.

On December 14 the two Mac runs took about 0.5 s for the summary and
2.2 s with control replay in one local observation. Of 149 missing inputs,
143 involved short gaps and six had no gap. Of those, 35 also lacked
qualification. Among 821 check recordings, 279 short gaps and 62 without
an interior gap also lacked a measurable excerpt. The leading contributors
across the 14 affected control cells were phone deletion rate (10 alarms),
abrupt offset (9) and language mismatch (7). Count alarms by detector,
not unique recordings or audible defects. Japanese has no pinned control
corpus. Keep its seven dimensions unqualified.

## Exact Metal 4 comparisons

Before an optimization that can affect samples, run the `transparent` rule on
`metal4-parity-single-ends` (144 Built-in Voice and Voice Design takes) and
`metal4-parity-clone` (192 requests against 48 corpus voices). The screens inherit the
existing populations. The rule in `config/quality-screens.json` freezes the two seed
sets and statistical margins. The baseline, repeat and noise arms all use the same
clean optimized binary. The candidate must have a distinct commit and executable.
Run the ordinary [host preflight](tooling-and-evidence.md) before declaring lead-only.

The original `metal4-parity-single` pilot at `833c8f95` is inconclusive. Two seed-40 clips
are shorter than four seconds. One whole-clip speaker window cannot measure drift.
Preserve this result, both seed sets and all 144 requests. The separately registered
`metal4-parity-single-ends` screen must run fresh on the pilot Mac. Before a candidate
can qualify, both controls must reproduce the pilot's complete generation and Fast QC
digests, evaluator identities, ASR scores and all available original speaker scores.
Keep the original margin and noise bound on the 142 measurable four-second pairs.

The replication also requires the same speaker model to score the first two seconds
and last two seconds of **every** clip. Excerpts come directly from the marked PCM,
without silence removal or padding. They overlap for clips under four seconds.
Audio at or below two seconds leaves the replication unassessed. Compute the range
of cosine distances to the whole recording for the two ends and again for those
ends together with all original windows. Both measures must cover every pair, meet
the original 0.05 margin and pass the original 0.71 noise fraction. A short clip never
receives an invented zero. Keep the original WAVs, excerpts and evaluator cache until
the comparison is complete. The comparison verifies each excerpt against its source
and recomputes the measurements from the cache.

Use separate new directories `BASE` and `NOISE` under the private Mac quality-screen
artifacts for each `SCREEN`. Set `PY` to the repository-selected interpreter. The
comparison requires the original arms and rechecks the noise report against its source.

```sh
"$PY" scripts/quality_screen.py plan --screen "$SCREEN" --seed-set 40 --out "$BASE"
"$PY" scripts/quality_screen.py plan --screen "$SCREEN" --seed-set 41 --out "$NOISE"
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py run --plan "$BASE/plan.json" --arm base
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py run --plan "$BASE/plan.json" --arm repeat
"$PY" scripts/quality_screen.py compare --run "$BASE" --a base --b repeat --expect identical
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py run --plan "$NOISE/plan.json" --arm noise
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py score --run "$BASE" --arm base
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py score --run "$NOISE" --arm noise
"$PY" scripts/quality_screen.py compare --run "$BASE" --a base --b noise --expect noise --b-run "$NOISE"
```

The noise comparison writes `floorCheck` and exits 1 for a missing or excessive bound.
Require a passed floor before trying the candidate. Use a fresh arm name for each committed candidate and rebuild with
`scripts/build.sh cli-optimized` first.

```sh
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py run --plan "$BASE/plan.json" --arm "$CANDIDATE"
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py score --run "$BASE" --arm "$CANDIDATE"
"$PY" scripts/quality_screen.py compare --run "$BASE" --a base --b "$CANDIDATE" \
  --rule transparent --repeat repeat --floor "$BASE/compare-base-vs-noise.json" --noise-run "$NOISE"
```

For a transparent candidate on the same plan, you can omit **only the candidate
score command** and add `--reuse-exact-scores` to the compare command above. Still
generate every take on the new build. Keep the scored control, repeated arm, scored
noise arm, evaluator outputs and original WAVs. This path checks the control scores
against the locked evaluator results, compares the generation stages and verifies
the WAV bytes except for the validated creation timestamp. It fails closed on a
different input, result, evaluator or other byte. It neither runs inference again
for the evaluators nor creates a candidate score table. Keep the separate QC v2
gate and release requirements. For any change to samples use the preregistered
paired procedure below and score the new audio.

The driver enables `QWENVOICE_METAL4_PARITY=1` as the sole override for these internal
builds. The bridge hashes the assembled prompt, Clone speaker embedding and reference
codes, complete groups of 16 generated codes, entropy and EOS probability through the
terminal EOS step, suppression onset, finite FP32 decoder samples and the closed unmarked
WAV. The comparison checks each published file against its own sampling receipt,
24 kHz mono PCM16 samples, provenance declaration and Fast QC. It compares the marked
samples independently of creation time. This check does not detect a watermark by sound.
Keep the private WAVs, per-take digests and request data local.

The comparison counts each generated take with a Fast QC warning once,
including warnings on the written file or any segment. Exact comparisons
recover the warning verdicts from the verified engine records, including
older single takes with no segment summary. If an older noise report counted
zero warnings for those takes, preserve the report and rerun the noise
comparison on the retained arms before comparing a candidate. The warning
total must reproduce along with every other measured field. No new generation
or scoring is needed for that correction.

`MATCH` applies only to this hardware, toolchain and workload. Every refusal must recur
on the same request. A difference rejects transparency even if the final waveform agrees.
An operational error, missing evidence, inadequate metric coverage or excessive noise
prevents a match. Run the strict QC v2 gate separately and measure performance with
parity collection disabled.

The CLI reports a generation-limit refusal as `generation_failed` with the specific
reason `generation.incomplete`. In exact comparisons the reader checks the seed,
unpublished terminal engine record and the corresponding request, including the
reference. Older take tables can still say `failed`. Only the derived view changes,
and `summary.verifiedGenerationLimits` records the count. A refusal remains a gross
failure in its arm. It contributes no invented audio or scores. Keep other operational
errors disqualifying and never reroll a refused take.

The screen's `score` command requests the recognizers and speaker model. Its restricted
QC report can therefore show missing inputs for other detectors. For the independent
assessment use the complete model set on the same manifest. Set `ARM` to the arm
directory and `RUN` to the ID printed by the first command. Keep the strict exit code.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --takes "$ARM/qc-takes.json" --lane quality-screen
scripts/dev.sh qc gate --lane quality-screen --run "$RUN" --json
```

## Paired screens for a change that alters samples

`scripts/quality_screen.py` (RF-50) is the instrument that decides a sample-changing engine change.
It is separate from the `qc-takes` lane, which collects calibration takes and is not fit to decide
(audit of 2026-11-11, RF-57):

| The `qc-takes` lane | The paired screen |
|---|---|
| Passes when QC scoring fails | A take without both ASR results and the speaker result fails the scoring step |
| No lane scores both speaker and content | Speaker similarity (ReDimNet2+) and both ASR families, per take |
| Refused and failed takes leave the averages | Every planned take has an outcome; a refused or failed one counts against its arm |
| Arms share one data directory, so a stored clone prompt can serve the other arm | One data directory per arm |
| `asr.edit_rate_min` counts no substitutions and keeps only the better family | A true edit rate per family (substitutions, deletions, insertions over the script's length) |
| Identity by WAV digest, which includes the file's creation time | Identity by PCM digest |
| An arm is named only by its label | An arm records its environment, the executable's digest and the commit, and is believed from the engine's rows: the override keys it reports as read, and each take's prepared-reference digest |

```sh
PY="$(python3 scripts/select_python.py)"
"$PY" scripts/quality_screen.py plan --screen clone --seed-set 1 --out <run>
"$PY" scripts/quality_screen.py run --plan <run>/plan.json --arm a
"$PY" scripts/quality_screen.py run --plan <run>/plan.json --arm b --env KEY=value
"$PY" scripts/quality_screen.py score --run <run> --arm a      # and b
"$PY" scripts/quality_screen.py compare --run <run> --a a --b b --rule <name>
```

- **A rule is recorded before its takes exist.** `config/quality-screens.json` holds each screen's
  population and rules; `compare --rule` refuses a rule without its recorded date. The verdicts are
  ADOPT, REJECT, INCONCLUSIVE and INERT (two arms meant to differ made the same samples).
- **Recorded evidence.** Use the repository Python and run `scripts/build.sh cli-optimized`
  from the clean checkpoint before generating. Check the worker list, host leases and other
  sessions before declaring `QVOICE_LEAD_ONLY=1` for `run` and `score`. Both commands check
  host conditions and hold the native lock. Cache-only scoring uses the existing record-only
  host load policy. Only explicit `--env` overrides
  reach the CLI. A repeat must reproduce each PCM digest or the same refusal on the same take.
  An operational failure invalidates repeatability. Noise requires two distinct seed sets on
  the same build and settings. Scores bind to the plan, outcomes and current QC runner IDs.
  For older arms, rerun `score --cache-only` against the original audio to refresh the record
  when the runner identities still match. Otherwise score the arm again.
- **Hash merges (N08, RF-57).** `hash-merges` uses 280 built-in voice headings across seven
  languages. Each has 32 scripts beginning with two to sixteen number signs and eight controls
  with one or none. Two ASR families measure word errors after punctuation normalization.
  Direct encoder tests establish token parity. The registered rule in
  `config/quality-screens.json` fixes both seed sets, the allowed changes and the 224-script
  population used for the decision and its noise floor. All 56 controls must reproduce.
  Before changing samples, run `base` and `repeat` on seed set 1 and `noise` on set 2.
  Score `base` and `noise`, compare `base` against `repeat` with `--expect identical`, then
  against `noise` with `--expect noise --b-run <seed-2-dir>`. After a successful self-test
  and an adequate floor, generate and score the candidate at its clean checkpoint on set 1.
  Use `compare --run <seed-1-dir> --a base --b candidate --rule hash-bpe-parity --repeat repeat
  --floor <seed-1-dir>/compare-base-vs-noise.json`. Leave the current recipe in place unless
  both the screen and token parity checks support adoption.
- **Pilot outcome (2026-12-12, `52ba991a`).** All 280 takes reproduced with identical PCM.
  The alternate seeds had one refusal. The 223 affected pairs yielded a better-family
  95% interval of [−0.01757, +0.03992] versus a floor limit of 0.030. The individual
  Qwen and Whisper bounds were 0.03419 and 0.03539 against 0.0375. The pilot is
  **INCONCLUSIVE**. No candidate was tested on that screen.
- **Fixed replication.** Use the same steps with `hash-merges-replicated`, rule
  `hash-bpe-replicated`, and fresh run directories. The two plans pair the original
  seeds 1/2 with three more pairs 3/4, 5/6 and 7/8. Each plan has 1,120 takes. The
  baseline and noise arms must reproduce all pilot PCM digests and the same refusal.
  The bootstrap samples each script and its four readings together. The 896 affected
  takes represent 224 script clusters. All 224 controls must match. The pooled
  decision retains the original margins, 75% floor share, at most four extra gross
  failures and zero extra refusals. Report every panel. Stop after this fixed screen
  even if the result is inconclusive. Keep the engine logs for each panel under its
  arm's private diagnostics directory to prevent loss when the active log rotates.
- **Replication outcome (2026-12-12).** Baseline `13d1d776` generated 1,118 takes and
  refused two. Repeating all 1,120 reproduced every outcome and PCM digest. Alternate seeds
  produced 1,119 takes with one refusal. All 894 affected baseline versus alternate pairs
  had both ASR scores. The largest absolute 95% bounds were 0.01996, 0.02251 and 0.01774
  versus limits of 0.030, 0.0375 and 0.0375. The fixed replication cleared all three limits.
  Candidate `e41e265d` produced 1,116 takes with 4 refusals and 0 execution failures.
  All 224 controls retained the same PCM or refusal. The decision is **REJECT**.
  Affected refusals increased from 1 to 3 and gross failures from 26 to 85.
  On 892 pairs, the increase in error rate exceeded the margin for Qwen and for the lower
  of the two ASR error rates on each recording. Whisper's interval straddled its margin.
  The production recipe remains unchanged. This concludes the registered experiment.

The [upstream processor](https://github.com/QwenLM/Qwen3-TTS/blob/main/qwen_tts/core/models/processing_qwen3_tts.py#L36)
uses the Qwen2 tokenizer. Its [merge reader](https://github.com/huggingface/transformers/blob/v4.57.3/src/transformers/models/qwen2/tokenization_qwen2.py#L167-L173)
skips a leading format header. The [Qwen3-TTS sidecars](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base/tree/main)
contain 151,387 pairs, including 96 starting with a number sign. The candidate encoder
matched all 401 offline vectors for each input format (sidecars, legacy and complete prebuilt).
That includes CRLF, which needs an explicit alternative in the Swift regex.

The table shows error-rate changes from baseline with two-sided 95% intervals.
Positive means more recognition errors. The Seeds rows compare the alternate seeds to
baseline. The Candidate rows compare the changed encoder on the original seeds. Each panel
uses 224 affected scripts. The pooled interval resamples script clusters. The gross count
includes refusals, unscorable short clips, runaways and recordings with at least 50% errors
even on the more accurate ASR for that recording.
These checks measure recognized content and cannot establish listener preference.

| Comparison | Pairs | Gross | Refused | Better ASR | Qwen3 ASR | Whisper |
|---|---:|---:|---:|---|---|---|
| Seeds 1 | 223 | 7 → 8 | 0 → 1 | 0.01029 [-0.01757, 0.03992] | 0.00234 [-0.02903, 0.03419] | 0.00400 [-0.02605, 0.03539] |
| Seeds 2 | 224 | 2 → 5 | 0 → 0 | 0.01228 [-0.00768, 0.03367] | 0.01696 [-0.00749, 0.04243] | 0.01229 [-0.00965, 0.03401] |
| Seeds 3 | 224 | 7 → 11 | 0 → 0 | 0.01285 [-0.01648, 0.04461] | 0.01636 [-0.01619, 0.05286] | -0.00471 [-0.03898, 0.02987] |
| Seeds 4 | 223 | 10 → 4 | 1 → 0 | -0.01496 [-0.04290, 0.01298] | -0.01207 [-0.04091, 0.01551] | -0.02450 [-0.05380, 0.00555] |
| **Seeds pooled** | 894 | 26 → 28 | 1 → 1 | 0.00513 [-0.00983, 0.01996] | 0.00592 [-0.00960, 0.02251] | -0.00321 [-0.01774, 0.01168] |
| Candidate 1 | 222 | 7 → 21 | 0 → 2 | 0.05832 [0.01986, 0.09605] | 0.06387 [0.02563, 0.10505] | 0.06481 [0.02813, 0.10470] |
| Candidate 2 | 224 | 2 → 20 | 0 → 0 | 0.09302 [0.05708, 0.13183] | 0.08647 [0.05119, 0.12289] | 0.10104 [0.06252, 0.13923] |
| Candidate 3 | 223 | 7 → 23 | 0 → 1 | 0.07416 [0.03842, 0.11424] | 0.07818 [0.03944, 0.11796] | 0.06183 [0.02371, 0.10206] |
| Candidate 4 | 223 | 10 → 21 | 1 → 0 | 0.06693 [0.02720, 0.10829] | 0.08462 [0.04136, 0.12622] | 0.06393 [0.02068, 0.10559] |
| **Candidate pooled** | 892 | 26 → 85 | 1 → 3 | 0.07314 [0.05006, 0.09883] | 0.07831 [0.05275, 0.10531] | 0.07294 [0.04814, 0.09689] |

- **The clone screen (version 1)** is 48 saved voices enrolled from licensed human clips (six
  languages, eight speakers each), each asked for three scripts in its language and one in
  another: 192 takes, about six minutes to generate and fifteen to score on the M6.
- **The variants** draw the clone screen's references (`population`). `clone-stereo` saves each as a
  two-channel WAV (half duplicated, half left-only). `clone-long` asks each for two takes of four
  joined pool sentences (`sentencesPerTake`, about 15 to 20 s), for what acts only late in a take:
  `speakerSimilarityLate` scores the speaker windows that start at 6 s or later (past the decoder's
  72-frame reach), `speakerSimilarityWorstWindow` the take's worst window. For a decoder-only change
  a rule requires the talker untouched: `requiresSameCodeCount` reads each take's
  `qwen_generated_code_count` from the engine's rows (`requiresSameDuration`, a take's length, is no
  test for clones, whose onset trim reads the decoder's first frames).
- **The transcript's written form** (G-15): `run --transcript-form unpunctuated` enrolls every
  reference with its transcript as Apple's on-device recognizer gives it with punctuation off
  (`unpunctuated`: an apostrophe or hyphen inside a word, a mark between two digits and the signs
  %, &, @, # and / stay). The arm records the form, and two arms of different forms are never one
  setting. Only the English corpus is punctuated, so `clone-english` (64 English references,
  256 takes) carries such questions.
- **Another variant, the same takes:** `run --variant quality` runs a plan's takes on another
  package; the arm records it, and two arms on different variants are never one setting. Since
  RF-59 the shipped contract offers one model per mode, so an arm refuses a package its contract
  does not offer (the CLI would run the hybrid with only a warning): the 3.0 Speed (4-bit) and
  Quality (8-bit) packages run with `run --stock`, which loads them from the research folder
  `~/Library/Application Support/QwenVoice-Research/models` through the last two-package contract
  (`Tests/Fixtures/two-package-model-contract.json`) and records both. They live outside the app's
  models folder because the app's first verified hybrid removes every 3.0 folder there. The
  hybrid-model rules (`hybrid-*`, RF-55) compare a mixed-precision recipe with both shipped models;
  their verdicts and what they mean are in [hybrid-model.md](hybrid-model.md).
- **Single takes:** a long-form screen whose definition sets `longForm: never` asks for one take of
  each script instead of planning it into segments. The `single` screen uses it for Built-in Voice
  and Voice Design takes of two pool sentences, on the long-form screen's strata (RF-55).
- **A built model, the same takes:** `scripts/build_hybrid_model.py build --recipe R --out DIR`
  assembles a recipe's three artifacts from the verified 4-bit and 8-bit ones in the research folder, each with
  its own integrity record, and writes a development contract naming them. `run --models-root DIR
  --manifest CONTRACT` loads them through the normal verified path; the arm records the contract's
  digest, and an identity proof (`compare --expect identical`) shows they reproduce the key's arm.
- **The custom kind** (`custom-short`, D6) plans single Built-in Voice takes of short scripts (pinned
  Common Voice sentences of one to four words that pass every rule of the script pool but its length
  window, in six Latin-script languages, five speakers in turn) sent with language Auto. Each take's receipt gives the language the engine sent and the one it
  detected, which the arm keeps (`finalModelLanguage`, `detectedTargetLanguage`); a rule may decide
  on a `population`, here `undetected-language`, the takes whose language either arm could not
  detect, and the report gives the whole plan and how many takes outside the population stayed
  identical. Only the two ASR families score these takes; a few words hold no speaker embedding.
- **Edit rates are bounded at 1 per script unit** (since 2026-11-11): a recognizer that runs away on
  a take inserts without limit, and one such take carried a whole screen's mean once.
- **The long-form kind** (`long-form`, RF-50) runs projects as the apps do (`--long-form always`):
  per stratum (Built-in Voice in English, French, Japanese, Chinese and Korean; Voice Design in
  English) four scripts of twenty pool sentences, each under the Expressive variation. Version 1 of
  the screen also ran each script under Consistent; version 2 (RF-58, which retired every other
  variation) runs Expressive only, and the tool refuses to plan a retired variation.
  It scores both ASR families over the joined output, the spread of the speaker windows (no
  reference), each segment's end reason (one that ran to the frame cap is a gross failure) and the
  segments' Fast QC warnings; strata are reported by stratum and by variation.
- **The long-form screen's self-run** (2026-11-14 at `6db4906d`, the installed `attn` hybrid). The
  same build on seed set 16 twice: 21 of 24 projects generated in both runs, all 21 PCM-identical,
  and the same 3 refused (two Korean, one Chinese), so the screen reproduces itself. Its noise floor,
  seed set 16 against 17 (20 paired projects): the better family's error rate differs by −0.004
  [−0.042, +0.036], the speaker-window spread by +0.013 [−0.040, +0.067], duration by +1.2 s
  [−4.2, +7.2], and gross failures are 3 against 3. The error rate's floor reaches the 0.04 margin
  and the window spread's passes the 0.05 margin, so at four projects per stratum the screen
  separates a gross regression from no change and nothing finer; a finer long-form decision needs
  more projects or seed sets.
- **Its noise floor** (measured 2026-11-11 at `6e934d2c`: the same takes under two seed sets) is
  0.035 in mean speaker similarity, 0.027 in the better family's error rate, 25 ms of trailing
  silence and 3 gross failures. A conditioning change moves every take's sampling as a new seed
  does, so a difference inside those bounds is no evidence of anything. At this size the screen
  separates a gross regression from no change and nothing finer.
- **What the first self-run found.** The scorers are reproducible (identical values on identical
  samples). The takes were not: 32 of 191 differed between two runs of one build on one seed set,
  all from eight voices whose reference audio had been prepared differently
  ([guide, section 8.3](qwen3-tts-guide.md#83-identity-and-caching)).
- **Limits.** The references are read speech from corpora with corpus transcripts, not users'
  recordings with recognized transcripts; Japanese, Russian, Italian and Portuguese have no
  reference clips; nobody listens. On long-form takes (`long-form` screen), QC v2's per-take phone
  model stops at 120 s, Whisper fixes its language from the first 30 s, and normal segment-seam
  pauses can read as dropouts—so `quality_screen.py`'s long-form decisions rely on the two ASR
  families over the joined audio, speaker-window spread, Fast QC refusals/warnings, and end reasons
  rather than QC v2's phone or dropout detectors (`RF-57`).

## Labels

`label sample` reads one or more qc-takes runs (`takes-manifest.json`, `wav/`, `references/`; the clone transcripts come from `batches/index.tsv`). Per language, it draws:
- **60% uniform:** a systematic sample over every take, sorted by language, mode, cell and voice. This is implicitly stratified, and each take has inclusion probability n/N.
- **40% enriched:** a simple random sample of the enrichment list. The file maps `"<runTag>:<takeID>"` to `{"run": "<run dir>", "takeID": "...", "reasons": [...]}`; `"certain": true` includes a take with probability 1.

The batch also gets:
- **Inclusion probabilities:** each take's probability is recorded, and the evaluation reweights by it.
- **A family split:** script families split 60/40 by a fixed hash of the script id. Fitting no longer reads it: evaluation is out of fold by the same families (see [Supervised fit](#supervised-fit-when-labels-accumulate)).
- **Blind repeats:** about 10% of the takes come back later under a second token, for intra-rater agreement.

The page shows one take at a time:
- It autoplays each take and offers loop, 0.5× and replay.
- It shows the script, plus the reference clip for clones.
- Each defect class has a checkbox, a severity and start/end buttons that read the playhead. A ticked class has no severity until one is chosen.
- An overall verdict is required.
- A take saves only once it has played to the end (at least 95% of it, or the `ended` event); held keys never repeat a save.
- It shows `n / total` and an estimate of the time left.

It never shows a path, mode, voice, score or enrichment reason. Audio streams by opaque token only, and the server answers only 127.0.0.1 and `localhost`.

Keys:

| Key | Action |
|---|---|
| Space | Play or pause. |
| `a` | Mark acceptable, save and go to the next take. Refused while a class is ticked. |
| `o` | Mark objectionable. |
| `u` | Mark uncertain. |
| `1` to `0`, `-`, `=` | Toggle a class. |
| Enter | Save and go to the next take. |
| `l` | Loop. |
| `s` | Play at 0.5×. |
| ← / → | Go to the previous or next take. |

The classes, severities and verdicts come from `config/qc/protocol.json`. The `devoiced` class marks a whispered or devoiced syllable, such as a last syllable spoken in a whisper.

Each save appends one line to `labels/<batch>.jsonl`, with these fields:
- `token`, `batch` and `rater`;
- `classes`: per class, a severity, start and end;
- `verdict`, `acousticOnly`, `playedFraction`, `protocolSHA256` and `labelledAt`.

Re-labelling appends a new line, and the latest line per rater and token wins; another rater's lines never replace them.

## Data layout

| Path | Holds |
|---|---|
| `build/cache/qc/models/<id>/` | Fetched model files, plus `deps/<name>/` and `code/`. |
| `build/cache/qc/runtimes/locked/<name>-<digest>/` | The runner venvs. |
| `build/cache/qc/runtimes/python/` | The pinned interpreter copy. |
| `build/cache/qc/results/<id>/` | Runner results and `runs.jsonl`; `results/g2p/` is the G2P text cache. |
| `build/private/qc/batches/<name>.json` | Label batches (`kind` `sample`, `queue` or `confirm`): token to take, split, order and inclusion probability. |
| `build/private/qc/labels/<batch>.jsonl` | The maintainer's labels and chat confirmations, append-only. |
| `build/private/qc/confirm/<batch>/<k>.wav` | The takes a confirm batch sends, under neutral names. |
| `build/private/qc/jobs/` | Runner jobs and logs. A job that succeeds removes them; a failed one keeps them. |
| `build/cache/qc/work/excerpts/` | Pause excerpts for the excerpt test. |
| `build/private/qc/manifests/` | Takes manifests (the controls, a batch's takes); never read as batches. |
| `build/private/qc/eval-ledger.jsonl` | The label sets each evaluation scored (tokens), so a deleted eval file cannot hide a re-run. |
| `build/private/qc/runs/<run-id>/` | `takes.json`, `features.json` and `flags.json` of each `qc.py run`. |
| `build/private/qc/queues/` | The listening queues `queue` writes. |
| `build/private/qc/multimodal/<session>/` | Staged 16 kHz mono / stitched WAVs, opaque token manifests, generated `workflow.py`, raw verdicts and aggregated report-only multimodal summaries (git-ignored, never committed). |
| `config/qc/thresholds-v<N>.json`, `benchmarks/qc/eval-v<N>.json` | Thresholds calibrated on human controls (or fitted on labels) and their evaluation, both committed. |
| `config/qc/multimodal-rubric-v1.json`, `benchmarks/qc/multimodal-eval-v1.json` | Versioned multimodal listening rubric, pre-registered Q1/Q2 qualification bars, and aggregate-only Q1/Q2 calibration receipt (no audio, transcripts or private paths). |
| `config/qc/norms-v<N>.json` | Per-language percentiles for the provisional rules, committed; aggregates only. |

## Multimodal audio QC complement (RF-72)

### Private listening player

Use a clean checkpoint and the lead-only check. This works with the three
existing Mac studies in [listening-studies.json](../../config/qc/listening-studies.json).
Keep one slot per independent listener for the entire study. Use a quiet
room and set a comfortable listening level before judging. The player
starts at 5% on each load and leaves the Mac's volume alone.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc listen --study korean --slot a --check
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc listen --study korean --slot a
```

Open the printed loopback URL on the same Mac. Keep the listener away
from the private files and results. Stop the server with Control-C after
each sitting. Run the same command to resume. It serves one slot and
one prepared stage. No clip plays automatically. Use Space to play or
pause, R to replay, the number keys to vote and arrows to navigate.
Play each required clip through its end. Korean full context is optional
in the blind pass. A vote saves a private draft beside the ballot and
advances to an open item. Revisit an item to correct it. **Finish ballot**
requires confirmation and locks the completed answers. A stale tab cannot
overwrite a newer draft. This tool cannot verify who listened.

| Study | Blind | Fidelity | Identity |
|---|---|---|---|
| `korean` | 14 excerpts including joins | 10 full sections | — |
| `paired` | 24 Japanese and French recordings | 24 scripts | — |
| `clone` | 21 recordings | 21 scripts | 10 reference comparisons |

Use slots `a`, `b` and `c` separately. Once all three are submitted,
prepare the next stage with the corresponding `multimodal korean-panel`,
`bridge-panel` or `clone-identity` command below and the same source and
session identifiers. Then add `--stage fidelity` or `--stage identity`
to `listen`. The player rebuilds the shuffled order and verifies the earlier
ballots and native WAVs before opening. It never creates missing stages.
Use the original study command with `--step report` only after all passes.
Draft, incomplete or missing responses supply no evidence for a pass.

### Local review loop

Start with the retained report and strict gate. `multimodal plan` reads the original
files and retained evidence. It neither stages media nor runs inference. Use a fresh
session name for each packet. The last three commands below are optional research
steps. Only run `panel` once three people have completed separate ballots.

```sh
scripts/dev.sh qc report --run RUN --summary
scripts/dev.sh qc gate --lane LANE --run RUN --json
scripts/dev.sh qc multimodal plan --run RUN --controls-run CONTROLS --limit 24 --seed 0
scripts/dev.sh qc multimodal prepare --run RUN --controls-run CONTROLS --session SESSION
scripts/dev.sh qc multimodal ballots --session SESSION
scripts/dev.sh qc multimodal panel --session SESSION
```

To check what the listening draw covers, use a clean checkout after the
lead-only check. Supply the same seed, budget and optional controls as
the original plan. This reads current cached recognition and adds a
`contentCheck` summary. It neither stages media nor changes the draw.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal plan --run RUN --limit 24 --seed 0 --content-check
```

The historical screen keeps its original counts. For this additional
check, a capped transcript stays separate even if it contains words.
Missing, empty, out-of-range or oversized comparisons are unavailable.
With two usable readings, compare full edit rates including substitutions
at the existing 50% screen boundary. `split` means only one reaches it.
Two available off-target language labels can disagree with each other.
For multi-sentence Korean, scan the entire reading for a local loss even
when the full-file error rate is low. Split only the source at sentence
punctuation and require the normalized units to reconstruct the original.
Check every span against all optimal full-file alignments from both
recognizers. Keep the assembled section analysis for long projects.

`reviewUnion` counts each non-control source row once across high errors
from both families, capped or unavailable recognition, two off-target
labels and the Korean ending trigger. A split alone stays separate.
`koreanEarlierSentences` counts rows where one or more earlier sentences
met the same criterion of at least eight joint mismatches covering at
least half of that sentence. `reviewIncludingEarlier` adds these to the
union once per source row. This does not change the frozen review-cost
definition, blind selection, thresholds or detector scores.
`selected` counts exact source tokens in the draw. `contentPass` counts
the original content detector's passes. `noWarnOrFail` includes rows
with advisory flags alone. These counts estimate listening workload.
They cannot replace the gate, estimate human errors or waive a check.
The private Korean and Clone experiments have separate verified replay
commands below. Keep the standard plan's source restrictions in place.

- The default development budget is 24 unique PCM sources. With a separate
  `--controls-run`, two slots go to language-eligible control recordings. The
  other draws target eight random samples across unflagged, report-only and
  qualified flags, six recognizer conflicts, four local events and four
  Clone or delivery cases. Empty slots receive random draws. Omit the control
  option when unavailable. Check the reported draw counts.
  `listeningSecondsPerPass` sums the selected originals once per listener,
  including controls. Budget separately for votes, zooms and replays. Controls are
  hidden from the blind ballot and never assumed clean.
- A draw's fraction applies to its remaining eligible pool at that step.
  The enriched queue cannot estimate population prevalence. The private key
  records selections, source hashes, original-rate mono measurements,
  screen scores and zoom reasons. Signal descriptors include sample peak,
  adjacent-step size, energy above 8 kHz when available, and interior quiet
  frames at −50 dBFS. `frameActivityAtMinus50dBFS` counts complete 10 ms
  RMS frames at or above that floor and interior gaps of at least 350 and
  600 ms. A long gap counts in both totals. With fewer than two active
  frames interior timing is unavailable. Activity includes noise. These
  diagnostics cannot establish true peak, speech presence or audibility.
- For a scored RF-57 arm, check the plan, voice, reference, text, language,
  seed and audio against the source. The queue reproduces both edit rates
  from current-identity cached recognition. A changed input, evaluator or
  rate stops selection. Missing recognition leaves that prediction unavailable.
  A split straddles the RF-57 0.50 boundary. A lower disagreement of at
  least 0.10 also gets attention. `screenGroups` counts planned outcomes
  by target language and mode, separating cross-language and same-language
  Clone. `modelLanguage` describes routing on generated outputs.
  `recognizerLabels` counts whole-file labels matching the target on the
  reviewed source run, before queue sampling. Two non-target labels may
  disagree with each other. These counts do not replace the language gate.
  Review Japanese Built-in repeats and cross-language French Clone first.
  Cached alignments keep literal and screen-normalized edits, substitutions,
  omissions, suffix length and digit sequences. A digit mismatch needs review
  for spoken equivalents. QC v2's `asr.edit_rate_min` counts insertions and
  deletions only. Inspect signed pitch, tracker support and worst-window
  similarity separately. Missing values stay unavailable.
- `shadowPauseScope` separates no gap, unreliable timing, an unavailable
  level, a gap below 400 ms, a missing required excerpt and a measurement.
  `incompleteCauses` counts each incomplete decision once, separating
  unqualified dimensions with complete and missing inputs from missing
  evidence for a qualified detector. `partialPauseEvidence` separates
  qualified short gaps, no interior gap, detections, unqualified rules
  and other missing evidence. It never imputes zero. An applicability change needs a new scoring identity,
  refitted thresholds and independent controls. All existing gate exits stand.
- `calibrationContext` compares required unqualified decisions with the
  matching human-reference calibration and evaluation currently on disk.
  It checks the scoring identity, model compatibility, threshold digest and
  evaluation limits. It cannot prove which evaluation bytes were present
  when an older run was recorded. An unavailable reference yields no
  attribution. A conflicting check row stays `unexplained`.
  Count each decision once, first by missing human controls, then by
  false-alarm rate over the limit, then by an upper bound alone over
  its limit. `inputsIncomplete` is a subset of the language and detector
  count. Never add it again or use these reasons to change a gate.
- The 16 kHz mono review copy uses padded FFT resampling. Excess reconstruction
  peak is attenuated. Gain controls need headroom. Keep original files for
  artifact checks. Up to three 2.5 s zooms prioritize local events, class
  diversity and ending context. Skip redundant crops of a short complete take.
  Marker-stitched streams and long-form slices are listening aids only.
- The private session under `build/private/qc/multimodal/` holds three shuffled
  `ballots/{a,b,c}.json` files. Each local listener sees only their own ballot
  and its opaque WAVs. Record one listed vote per row without changing metadata.
  The loader checks every token and digest. It cannot authenticate people.
  Majority decisions compare both-high and either-high ASR triage on the same
  examples. `additionalReviews` counts the extra items flagged by using
  either recognizer, including unresolved votes. This comparison can change
  review volume. It does not establish an advantage at equal cost. Report
  observed pair agreement and nominal Fleiss' kappa separately by stratum,
  including uncertain as a third choice. Kappa is unavailable when every
  vote in a stratum falls in a single category.
  Keep the random, focused and control results separate. Blind acceptability
  alone cannot establish script fidelity, delivery compliance or speaker identity.
  Use the existing event qualification command with independently labelled
  held-out material for one-to-one localization and class-specific precision.

#### Separate script fidelity from blind acceptability

For an authorized local study only, finish all three blind ballots before
showing the text. Use newly prepared sessions with bound source and control
manifests. Keep older blind ballots as they were.

```sh
scripts/dev.sh qc multimodal ballots --session SESSION --fidelity
scripts/dev.sh qc multimodal panel --session SESSION --fidelity
```

The first command creates private `ballots/fidelity/{a,b,c}.json` files and
opaque WAVs. Each listener uses only their own ballot and playback files.
Record whether the spoken content follows the script, allowing equivalent
readings. Choose `faithful`, `mismatch` or `uncertain` for each item.
Reserve `mismatch` for an audible content change such as a missing, extra
or substituted word. Fluent speech can be inaccurate. A voice preference
alone says nothing about script fidelity.

Run the second command after those votes are complete. It verifies the
source manifests, original audio, text, copies, first-pass votes and ballot
assignments. The native playback copies preserve rate, channels, bit depth
and sample bytes, omitting ancillary metadata. Originals remain intact.
The copies stay outside the RF-72 media packet. Native format differences
can reveal source classes in this phase. Keep its agreement and ASR
triage results separate from blind acceptability. Both remain exploratory.
`blindByFidelity` counts majority outcomes from both passes in that order.
`acceptable/mismatch` identifies a clip that sounded acceptable before the
script was revealed but received a majority mismatch vote afterward.
Unresolved votes in either phase stay visible.

### Reserve new text before scoring

The existing 1,200 AQ-02 texts all appear in retained QC runs. Keep their
original calibration and confirmation assignments. For a future independent
study, use the separate [text protocol](../../config/qc/review-reserve-v1.json).
This is an occasional offline step outside release checks. It reads the cached
CC0 Sentence Collector files and private manifests. It never opens audio,
starts a model, downloads data or collects a vote.

```sh
scripts/dev.sh qc multimodal reserve-text
scripts/dev.sh qc multimodal reserve-text --session NAME
scripts/dev.sh qc multimodal reserve-text --verify NAME
scripts/dev.sh qc multimodal reserve-text --verify NAME --plan-modes
```

The first command previews counts and digests. The second writes a private
`reserve.json` once. The third replays the original draw, checks every frozen
manifest and stops if a later manifest overlaps selected text. Keep the
original session when an exposure is detected. Never reroll to replace it.
The fourth command also previews mode assignments after verification.
It writes nothing and never exposes selected text. Content challenges use
Built-in, delivery uses Design and speaker comparisons use Clone. Distribute
artifact challenges and surveillance requests across modes by local then
global counts in length order, breaking ties by text hash. Compare lengths
within a language. Challenge axis and mode are confounded by design.
Do not estimate a mode effect from challenge results.

For `qc-text-dec14-01` the selection digest starts with `45810ebadff8`.
The assignment digest starts with `788e2a257878`. Each mode gets 16
challenge and 32 surveillance texts. All ten source files occur in both
cohorts. Text separation alone cannot establish independent qualification.
Keep this reserve out of development and lock prompt families, speakers,
references, environments and endpoints before any future independent run.

1. Verify the source, license, pool and legacy corpus. For each language
   reproduce the original 120 source lines and texts. Take the next 64
   eligible lines in the same hash order or all remaining lines if fewer.
2. Remove overlaps with the pool and with targets and available reference
   texts in private QC runs, takes manifests and Mac comparison plans.
   Remove both sides of a collision inside the new frame. Compare compact
   normalized strings across languages. Exclude containment and contiguous
   matches covering at least 80% of the longer string. This cannot detect
   all paraphrases, missing histories or unrecorded exposure.
3. A separate fixed hash orders the surviving texts per language. Allocate
   48 challenge candidates, 12 per planned axis, and 96 surveillance candidates.
   Each inclusion fraction is the cohort quota divided by that language's
   eligible frame. It describes the text draw only. A shortage stops the draw.

These are text candidates with no license for recordings or cloning.
Before evaluation, check source and prompt families, keep speakers, references,
audio and derivatives in one split, freeze modes, lengths and environments,
and preserve refusals. A challenge assignment does not establish a defect.
The surveillance mix cannot estimate traffic prevalence. Independent
qualification remains `NOT_ASSESSED` without separate evidence.

### Matched development workload

`scripts/dev.sh qc multimodal bridge` checks the frozen
[Mac workload](../../config/qc/review-bridge-v1.json). With `--session NAME` it
also writes private request material. It generates no speech. The eight
challenge requests include French same-language and cross-language Clone,
Japanese Built-in, English Design, Korean long-form and an isolated digit
sequence. Seed sets 40 and 41 plus a repeat of set 40 yield 24 attempts per
arm. The catalog and ten-language corpus and matrix are bound separately.
The 23-cell matrix remains a distinct coverage check.

The separate `scripts/dev.sh qc multimodal render-bridge --session NAME` command
generates both arms. Use a fresh name and a clean commit after the lead-only
worker check. The lane takes the native lock, verifies the pinned 3.2.1 CLI
package in the release receipt folder, expands it without installing, checks
the original payload and executable, the 4.0 optimized build receipt and shader,
and the installed model files. It needs no network fetch. Each arm uses
a private data directory linked to installed models. Operational failures
stop the study and leave partial evidence. Refusals remain paired outcomes.
Use the frozen release binaries only for development comparisons. The shipping
CLI does not expose pre-mark PCM. No render result establishes perceptual
equivalence or a release decision.

New bridge attempts and RF-57 long-form arms save a private v1 receipt
after each CLI invocation. It records the allowlisted stop reason, the
zero-based failing segment when the CLI supplies one, joined-stage rejection,
final output presence and the ordered retained WAV, PCM and manifest hashes.
Recovery indices start at zero. Execution and planner indices start at one.
Replaying an arm rechecks the saved files. An orphan final output, mixed
indices or damaged evidence invalidate the attempt. Saved segments never
turn a refused project into a delivered take. The aggregate `refusals`
counts include repeats. Legacy reasons and absent stop indices stay unknown.

After a complete render, `scripts/dev.sh qc multimodal score-bridge --session NAME`
uses the same lead-only ownership check and installed evaluators. It verifies
the workload and outputs, then runs both recognizers and the speaker model
only on uncached inputs. Use `--cache-only` to recompute the readout without
model calls. This targeted comparison does not run the full QC v2 lane.
The per-arm counts include repeats. Error-rate and speaker-similarity changes
are candidate minus stable on first draws with shared outputs. Positive error
deltas mean more edits. Keep the per-family results alongside the better
family, and report unavailable measurements separately. The enriched fixture
mix does not estimate a population rate.

Use `firstDrawCases` for the warning and recognition counts on each challenge
without repeats. `firstDrawDigitGrouping` checks only the isolated numeric
fixture. It preserves leading zeroes and compares decimal digits in order.
The `firstDrawDigitForms` counts distinguish unambiguous English digit words
from literal digits. Comma-separated English digit names and internally
hyphenated digits have a separate order check. Both still require review.
Reject equivalence claims that require discarding signs, separators,
currency or identifier syntax.
Truncated recognition stays unavailable. Only an explicitly designated
digit sequence gets this treatment in the review queue. No category
changes an error rate or certifies the spoken number. Compare whole, worst
window and late Clone scores only where both versions supply that measure.
A zero pair count leaves the change unknown.

#### Korean segment coverage

From a clean checkout after the lead-only check, replay the original
development bridge with its six preassembly recordings. This reads the
private cache without synthesis, playback or model calls.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal segments --session mac-bridge-dec14-01 --run korean-segments-20261214-223525-7911
```

Use `--record` once to retain `segments.json` inside that session. Subsequent
reads require the same analysis. Each run binds the source receipts and
runner identities, original and spoken UTF-8 spans, plan and derived seeds,
saved audio and content-addressed scores. The assembly check replays trims,
linear fades, gain and silent joins within half a 16-bit step. Only unchanged
source text and initial planner lineage qualify here. A partial recovery
can reuse a verified same-script plan with its own seed. A legacy WAV with
no index has **inferred** placement. Repeats are checked separately.

The diagnostic counts substitutions as one edit. For each third, final
sentence and final three sentences it reports the minimum and maximum
edits over all optimal cuts. An unmatched unit has no possible exact match.
A forced deletion also has no possible substitution. Only overlap between
the two ASR families contributes to the shared counts. The joined report
adds each original segment's script span. Missing or truncated recognition,
invalid times and oversized alignments leave the joint result unavailable.

For triage, require both full-duration phone tracks to end at least four
seconds early and both text recognizers to miss at least half of the
terminal span and half of its last sentence, with at least eight shared
unmatched units in the span. Display 20 ms RMS gaps at −60, −55, −50 and
−45 dBFS and 25 dB below the median level of phone-supported frames.
Exclude inserted pauses. Keep the worst speaker window alongside the
worst with at least 10% phone support. These are exploratory cutoffs.
`noTrigger` conveys no assurance about the rest of the take. Missing or
capped tracks leave this check unavailable. Preserve the separate source
gate and require independent listening before calibration.

#### Korean reset experiment

`long-form-korean-reset` is an RF-57 diagnostic on unchanged built-in
voice requests. Block 40 combines the original four projects at seed sets
40 and 41. Block 50 uses 50 and 51 for independent variation. The two
readings share a project cluster. Each original source plan has a frozen
digest. Build the optimized CLI at the clean checkpoint and complete the
lead-only and model checks first. Use fresh private directories for
`BASE` and `NOISE` and the selected repository Python for `PY`.

```sh
"$PY" scripts/quality_screen.py plan --screen long-form-korean-reset --seed-set 40 --out "$BASE"
"$PY" scripts/quality_screen.py plan --screen long-form-korean-reset --seed-set 50 --out "$NOISE"
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py run --plan "$BASE/plan.json" --arm control
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py run --plan "$BASE/plan.json" --arm repeat
"$PY" scripts/quality_screen.py compare --run "$BASE" --a control --b repeat --expect identical
```

Stop on any difference, including either original bridge outcome, retained
segment PCM or final PCM. Only after a successful repeat, run the independent
block and score the two distinct sets. Keep the separate strict QC reports.

```sh
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py run --plan "$NOISE/plan.json" --arm noise --paired-run "$BASE"
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py score --run "$BASE" --arm control
QVOICE_LEAD_ONLY=1 "$PY" scripts/quality_screen.py score --run "$NOISE" --arm noise
"$PY" scripts/quality_screen.py compare --run "$BASE" --a control --b noise --b-run "$NOISE" --expect noise
```

Stop on `INCONCLUSIVE`. Only a clear floor permits the single candidate
environment registered in `config/quality-screens.json` with `--arm candidate`
and `--paired-run "$NOISE"`. That arm rechecks the original repeat and
both sets of cached scores. Compare matching source spans across the new
partitions and include refusals. A new split changes the derived seeds.
The diagnostic has no adoption verdict and cannot change shipping behavior.

#### Localizing a missing ending or an unstable reading

Use `build/private/qc/CONTROL/40` and `/50` for the two existing blocks.
The following cache replay checks the control and independent arms, every
saved segment, both ASR families on delivered projects and all terminals,
including failures after the first reported stop. It checks the control
repeat separately. Use `--record` once to preserve a private audit, then
omit it to verify. The comparison verdict above continues to govern any
sample change. This section replays the unchanged inputs only.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-block --control CONTROL
```

One phone recognizer rejects inputs longer than 120 seconds. Do not run
it on the joined project if it exceeds that limit. After a verified
Korean block, use `korean-content` to evaluate the delivered PCM between
planned pauses. Run with `--fill-missing` only once on a fresh session
after the lead-only checks. Omit the flag for a read-only replay.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-content --control CONTROL --session CONTENT --fill-missing
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-content --control CONTROL --session CONTENT
```

The diagnostic verifies every slice against the final PCM, preserves
the exact frame offsets and applies the same terminal review rule to
the full-project ASR alignment with the two local acoustic tracks. A
single content range over 120 seconds stays unavailable. The shorter
acoustic context can change recognition. Keep the full-file errors,
original refusals, warning counts and strict gate separate.

The separate last-sentence screen flags at least eight normalized
units covering at least half the sentence that neither recognizer
can match on any minimum-edit alignment. Continued sound can still
accompany a mismatch. Read both counts and their intersection.
These review prompts have no human calibration or release authority.

#### Recover missing section inputs for offline QC

When either joined file exceeds the phone model limit, keep each
original strict gate. For a deeper check, bind the two whole-file
`quality-screen` runs and the verified `korean-content` session to
the exact delivered ranges. Use a clean commit and exclusive Mac.
This one-time diagnostic reuses cached results and fills missing
roles. It is separate from the fast sentence replay and release tests.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-sections --control CONTROL --session CONTENT --step prepare --original CONTROL_RUN --noise NOISE_RUN
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --lane korean-sections --takes "build/private/qc/multimodal/CONTENT/section-qc/takes.json"
scripts/dev.sh qc gate --lane korean-sections --run RUN --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-sections --control CONTROL --session CONTENT --step record --run RUN
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-sections --control CONTROL --session CONTENT --step report --run RUN
```

Run `report` alone on a completed section study. It checks the original
receipts, content samples and offsets, refusals, scored takes, runner
identities and both phoneme and rate inputs. A section longer than
120 s is listed as unavailable, never truncated. Refused projects
supply no substitute clips. The section gate can still warn, fail or
lack coverage. A successful report cannot qualify the parent, change
its error exit or rule out a problem at a join. The speech rate uses
expected sounds per active second. Omitted words can bias it.

For a content question, start with the [sentence scan](#locate-a-missing-sentence).
To cross-check it against an existing section run, use only the last
command below. For a new study, after `prepare` the following shorter
alternative to full scoring requests five roles. It requires the two
recognizers, both phoneme models and the script pronunciation model.
Keep the gate exit. Skip `record` and `report` for this diagnostic.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --lane korean-sections --models asrA,asrB,phones,phonesB,g2p --takes "build/private/qc/multimodal/CONTENT/section-qc/takes.json"
scripts/dev.sh qc gate --lane korean-sections --run RUN --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-sections --control CONTROL --session CONTENT --step triage --run RUN
```

`triage` reads the saved decisions and reruns the joined sentence scan
from cache. It groups whole sections by whether any sentence triggered.
The results separate incomplete input and sections over the limit.
A mismatch is evidence to inspect. Neither check provides ground truth.
The ordinary scorer can also read cached results for roles it did
not request. Inspect `availableResults`. Triage never records a full
report and cannot verify speaker similarity or pitch.

#### Locate a missing sentence

After a verified `korean-content` run, use the same `CONTROL` and `CONTENT`
for a quick review of all completed projects. `scan` uses the saved full
recordings and both cached recognizers. It checks every sentence in each
section, even when the project passes the whole-file content check. No
matching alternate is required. Project, section and sentence numbers
start at one within each named arm. Keep refused projects in the denominator
of attempted projects and out of the delivered audio counts.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-content --control CONTROL --session CONTENT --sentences scan
```

For a separate check of recognition context, `score` runs both local ASR
families on all eligible section clips between the original planned pauses.
Use it once. This adds no synthesis or listening draw. `report` verifies the
new private `sentences.json` from cache including the original content
receipt. These steps are optional. They stay outside release checks.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-content --control CONTROL --session CONTENT --sentences score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-content --control CONTROL --session CONTENT --sentences report
```

Each alert gives the number of normalized syllables neither recognizer
could match in the whole recording and, when measured, in isolation.
Check `both`, `onlyJoined`, `onlyIsolated` and `neither` separately. An
over-limit clip contributes to `unavailable` even if its whole recording
raised no alert. A mismatch can reflect substitutions, recognition errors
or omissions. These numbers cannot establish how many words went missing.
The original content receipt, frozen review rules and script stay intact.

#### Does a missing sentence follow the recording?

Use `korean-rejoin` for the existing two-section Korean block only.
It tests whether changing the neighboring section changes recognition,
and whether replacing just the affected section can recover the words.
The input is the verified repeat and both original scored blocks. Pair
every completed control with its completed alternate at the same project
ordinal. Never use the saved pieces of a refused project. Keep all source
outcomes and the failed reset noise floor. This is a diagnostic using
already marked recordings, with no synthesis, seed search or tuning.

Start on a clean commit with exclusive host ownership, a fresh `SESSION`
and verified QC runtimes. Use that commit through scoring. `CONTROL` is
the same directory name used with `korean-block`. Keep the native run ID,
its optimized build receipt and any failed attempt. Check the native
verdict with `scripts/dev.sh triage` before scoring.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-rejoin --control CONTROL --session SESSION --step prepare
REJOIN_ROOT="$PWD/build/private/qc/multimodal/SESSION"
QVOICE_LEAD_ONLY=1 QWENVOICE_DEBUG=1 VOCELLO_TEST_BENCH_FIXTURE="$REJOIN_ROOT" scripts/macos_test.sh --lead-only core-test --only LongFormRejoinTests/testPairedSectionsWithLocalFixture
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-rejoin --control CONTROL --session SESSION --step score
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-rejoin --control CONTROL --session SESSION --step report
```

The native test uses Studio's assembler and joined pause allowance. For
each pair it builds both originals and both combinations that exchange the
second section. The plan and result hashes, exact join order, source
digests, watermark declaration, alignment, trims, fades, gain and joined
PCM must verify. Only the creation time can differ on rebuilt originals.
For each retained section compare aligned PCM after the leading fade
through the very last retained sample. A grid adjustment can move the
leading trim by less than 320 samples or extend the pause when there is
too little leading silence. It cannot explain a different sentence.

Only `score` starts evaluators. It runs both ASR families and the speaker
model serially on new joins. Whole projects can exceed the phone models'
limits. Use `korean-content` for their acoustic support. The private
`comparison.json` records every sentence alert by section, the full-file
edits, speaker spread and Fast QC outcomes. `report` recomputes from
cache. In `sameRecording` compare each sentence to the same recording
in the other context. Check both directions and any new alerts before
attributing an issue to the original section. A different saved reading
does not establish how often a future regeneration will succeed. No
diagnostic join updates History, clears an original refusal or changes a
release decision.

#### Check the voice across a replacement

If the matching `korean-content` session is available, add it to a
`korean-rejoin` replay. This optional check reads the two original
phone tracks and speaker windows from cache. It leaves both receipts
and the ordinary report intact. Run it after the lead-only checks.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-rejoin --control CONTROL --session SESSION --step report --voice-content CONTENT
```

Read `voice.rows` by project number and ordered pair of recording sets.
Compare the original with the combination that replaced only the affected
section. `windows` counts all four-second windows. `within` counts those
entirely inside each section. `supported` keeps windows with at least
10% speech coverage from the union of the two phone tracks. Only audio
that matched the original after trim and fade alignment can contribute
speech. A missing track or a section without a supported window leaves
the comparison unavailable.

- `acrossPause` is the cosine distance between the nearest supported
  windows on each side. Read `offsetSeconds` first. If a window ends
  several seconds from the pause, the comparison misses the transition.
- `sectionCenters` compares the two average voice embeddings over all
  supported windows in each section. `spread` is the range of their
  distances from the full recording. Lower values indicate closer
  embeddings. Keep the original unfiltered spread alongside this result.
- `farthestTouchesPause` tells whether any maximally distant window
  in the full recording overlapped the planned pause. No distance here
  establishes a change of speaker or certifies a seamless edit.

#### Audit the paired excerpt boundaries

Add `--audit-cuts` to the `korean-rejoin` report with `--voice-content`.
It reconstructs the four original Built-in excerpt pairs and hashes
each 16 s range from the saved marked section. It never creates media
or submits a task. The two acoustic tracks come from the corresponding
trimmed content. Convert cut positions back to that clock. A boundary
outside observed coverage is unknown. A true source endpoint needs no
artificial cut. Hold a cut if either track overlaps the 60 ms guard
on either side or a 20 ms RMS bin there reaches −45 dBFS.

Require both sides of a pair to clear. For middle excerpts the report
also checks shifts up to one second in 20 ms steps, closest first,
keeping the central 14 seconds and the full length. Ending excerpts
stay fixed in that check.

For a future comparison, `outwardPair` looks for pauses while keeping
every original sample. Extend both to the shortest common duration
up to 18 seconds, in 20 ms steps. Prefer the least change to the
center, then the earlier start. `addedFrames` gives the extra original
audio before and after each range at 24 kHz, control first. Never
extend past a source endpoint. No padding or time stretching.
A proposal cannot validate the old comparison. If no clear pair
exists, omit the short comparison or assess the complete sections
locally. These conservative controls cannot prove
equivalent content, silence, listener acceptance or authorization to
send clips.

#### Korean listening packet and decoder traces

The separate Korean listening packet uses six original saved sections,
four second sections on a matched script and four planned 300 ms joins
from two other scripts. It includes parts from refused projects without
changing their status. The plan rebinds source files, effective seeds
and take manifests. The original Japanese and French ballots stay separate.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal korean-panel --original BRIDGE --run SEGMENTS --control CONTROL --secondary ENDINGS
```

Add `--step blind --session SESSION` once for a new private session. Each
of three Korean listeners gets one shuffled `blind/{a,b,c}.json` ballot
and the opaque `focus` and `context` WAVs under that session. Judge audible
acceptability within each 16-second excerpt. Ignore the cut at the edges,
use full context if needed and choose uncertain for unclear cases.
Keep the key and scripts hidden. No audio plays during preparation.

Only after three complete independent blind passes, repeat with
`--step fidelity --session SESSION` to prepare the ten complete sections
and their intended texts. Use the full context WAVs to judge script
fidelity. The join excerpts have no separate intended sentence. Repeat
with `--step report --session SESSION` after all three second passes.
Changing a source, playback copy or first ballot invalidates the
corresponding report. Keep the three item groups separate. The packet
cannot establish a false-alarm rate or qualify a judge.

The opt-in optimized test captures the five Korean segments and eighteen
Japanese cases from these frozen Mac comparisons. It needs a clean
checkpoint, a fresh private session, verified local models, no workers,
and exclusive access to the host. It does not use the audio device. Never
send, play or export intermediate unmarked audio. Substitute names for
`TRACE`, `CONTROL`, `ORIGINAL`, `FOLLOWUP` and `RUN`. Use the same commit
from preparation through indexing. Keep each failed attempt.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal speech-trace --session TRACE --step prepare --control CONTROL --original ORIGINAL --followup FOLLOWUP
TRACE_ROOT="$PWD/build/private/qc/multimodal/TRACE"
QVOICE_LEAD_ONLY=1 QWENVOICE_DEBUG=1 VOCELLO_TEST_BENCH_FIXTURE="$TRACE_ROOT" scripts/macos_test.sh --lead-only core-test --only Metal4HostIntegrationTests/testMetal4SpeechTraceWithLocalFixture
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal speech-trace --session TRACE --step index
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --takes "$TRACE_ROOT/takes.json" --lane speech-trace
scripts/dev.sh qc gate --lane speech-trace --run RUN --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal speech-trace --session TRACE --step report --run RUN
```

For the four matched Korean second sections, use a **different** trace
directory. In the prepare command replace `--original ORIGINAL --followup FOLLOWUP`
with `--secondary korean-secondary-20261215-001155-bf44`. Keep `--control
korean-reset-dec14-01`. Run the same optimized test and index commands on
that directory. All four saved sections must reproduce the marked PCM
and recorded durations. One came from a refused project. The parent
remains refused even if that section matches. Reuse the original
`korean-secondary` scores for the saved recordings. Only run fresh
`speech-trace` scoring if the intermediate waveforms need assessment.

Require exact float replay with the observed decoder boundaries, then
compare the same codes using the other chunk schedule. Check marked PCM
against every saved original before enabling downstream analysis. A
refused segment has no published waveform for that check. Matching its
recorded duration leaves its reconstruction provisional. Repeated
waveforms within a Korean case share a probe. Japanese discovery, fresh
draws, length controls and isolated sentences retain separate results.
Identical token IDs, embeddings and first-step logits within one version
cannot establish parity with an uninstrumented stable build. Raw EOS
ranks are estimates from teacher forcing. Suppress them if entropy or
probability differs by at least 0.0001 at any step. Development-only
observations do not change the independent gate or establish human
perception, latency, or a release decision.

#### Decoder diversity and paired timing

After the ownership check, reuse both indexed traces, the original
Korean section scores and the Japanese phone caches on a clean checkout.
The same command with `--record` once binds the private `dynamics.json`
to the four-ending session. A later read checks the saved analysis.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal speech-dynamics --session trace-dec14-01 --run speech-trace-20261215-000308-5826 --endings endings-trace-dec14-01
```

For each recording, find the earliest complete window with the fewest
distinct leading Talker codes at 2, 4 and 8 seconds. Include windows
that straddle decoder chunks. Exclude the end-of-sequence decision.
Report the other 15 codebooks, distinct complete frames, raw entropy
and unmarked signal level in the same interval. Compare Korean endings
to both recognizers on the marked samples. Retain the simulated stop
and refused parent separately. These are descriptive contrasts on
selected recordings. A quiet stretch can legitimately use few codes.

Compare all 45 pairs of Japanese whole-request code sequences after
checking the first logits and prompt digests. Keep the ten version
comparisons separate from these within-version comparisons. For each
phone recognizer partition each version's time into aligned phones
(including substitutions), inserted phones and unassigned time.
Deletion placeholders carry no duration. Compute each candidate minus
stable difference first, then the median for each group. Medians of
components need not add up. Measure 20 ms bins without either phone
track and time below four acoustic levels separately. An unassigned
interval can contain speech. A recognizer insertion does not establish
that words were invented or repeated.

#### Measure sensitivity to a sentence using fixed audio codes

Use the two verified decoder histories above. Reuse a finished `report`
whenever possible. A new measurement needs a clean commit, exclusive
lead, optimized Mac fixture and installed model. Choose one fresh
`SESSION` per language. Korean includes all five primary and four
secondary sections. Japanese includes all 18 readings, keeping the
discovery pair separate from later draws and the controls.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal text-influence --step prepare --session SESSION --language korean --trace TRACE --endings ENDINGS
# For a Japanese session use --language japanese --trace TRACE and omit --endings.
ROOT="$PWD/build/private/qc/multimodal/SESSION"
QVOICE_LEAD_ONLY=1 QWENVOICE_DEBUG=1 VOCELLO_TEST_BENCH_FIXTURE="$ROOT" scripts/macos_test.sh --lead-only core-test --only Metal4HostIntegrationTests/testMetal4TextInfluenceWithLocalFixture
# Check the native verdict and optimized receipt before recording.
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal text-influence --step record --session SESSION
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal text-influence --step report --session SESSION
```

Each pass supplies the original audio codes, including all residual
codebooks. The first pass must reproduce the saved prompt, initial logits
and every teacher-forced statistic. A second unmodified pass must match
every logit through the stop decision. The probe then reverses the
interior text rows of one sentence at a time, preserving its first and
last tokens, position, speaker, prefix and special tokens. On trailing
text, predictions before the first changed token must remain identical.
The native fixture samples no codes, emits no audio and cannot change
the recorded refusals or qualify a different splitting policy.

Read the private `influence.json`. Total variation is half the sum of
absolute differences in the two raw next-code probability distributions,
including EOS once. The final stop step is excluded. A positive log
ratio means the original order gave the observed leading code more
probability. Each frame spans 80 ms. The center is the median time
weighted by variation. One sentence can have no effect. A completely
flat recording fails the control. Compare matched texts and lengths.
Sensitivity may reflect earlier context, syntax or an unnatural edit.
It cannot establish attention, prove that a word was spoken, establish
causality for a synthesis defect or replace the RF-57 noise screen.

For a timing comparison independent of recognized words, append
`--peaks` to the report command. For each sentence, find the largest
mean over every complete 2, 4 and 8 second window. For Korean only
search after the last text input, starting at the first pad step.
Report the earliest maximum in seconds from the recording start,
or null when the remaining recording is too short. Early sentences
can fall before that search range. Use the same sentence and window
size in other readings for context. No cutoff is calibrated.

#### Account for elapsed time in Japanese readings

Use the finished Japanese `text-influence` session and the installed
ONNX reading environment. Record once. Omit `--record` to recheck
the saved report. Neither step samples audio or reruns recognition.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal japanese-timing --session SESSION --record
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal japanese-timing --session SESSION
```

Keep the two discovery pairs, eight fresh pairs, four length controls
and four separate sentences distinct. Each 20 ms bin counts once per
floor (−60, −55, −50 and −45 dBFS). Below the floor takes priority.
Above it, count which acoustic recognizers cover the bin center.
Unlabeled energy can include vowels, breathing or noise. Do not add
medians across categories. For whole readings of the same script,
bracket every optimal phone alignment at the sentence boundary on
both tracks. The middle interval includes the unassigned gap and
disagreement between alignments. Only complete 80 ms model frames
contribute to the sensitivity means.

Read private `timing.json` for the two individual draws. For each,
compare the separate first and second sentence recordings at that
same seed. Report the worse available kana error only when both
parts have usable readings, sum the two phone edit counts and keep
the between-sentence speaker similarity. The eight other whole
readings of that voice within each build provide a descriptive
comparison (leave out self). These are separate recordings. Their
combined duration excludes joining. No combined take was rendered
or qualified for voice, pronunciation, naturalness or release.

#### Check unassigned Japanese audio for voicing

If extra time remains above the floor with no phone label, bind all
36 saved recordings from `japanese-timing` to a separate diagnostic
run. Prepare once and use the normal local cache. Keep the strict
exit. Repeat only the last command to verify the recorded result.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal japanese-pitch --session SESSION
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --lane japanese-pitch --takes "build/private/qc/multimodal/SESSION/pitch-takes.json"
scripts/dev.sh qc gate --lane japanese-pitch --run RUN --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal japanese-pitch --session SESSION --run RUN
```

The private `pitch.json` separates both models agreeing within 50
cents, both voiced but disagreeing, one voiced, and neither voiced.
Use the same 20 ms centers and four floors. The whole-file pitch
summary uses its ordinary grid. Pitch agreement can reflect periodic
sound or elongated syllables. It cannot identify a word or establish
naturalness. Missing Japanese calibration remains missing.

#### Clone references and matched readings

Use only the pinned public corpus in the original `metal4-parity-clone`
base and independent arms. `SCREEN` names their parent under the Mac
quality-screen artifacts, `REFERENCES` is the matching 48-input reference
QC run and `SESSION` is a new local directory name. Complete the same
ownership and model checks first. No enrollment or generation is needed.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-contrasts --screen SCREEN --references REFERENCES --session SESSION
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --lane clone-contrasts --takes "build/private/qc/multimodal/SESSION/takes.json" --models phones,phonesB,g2p,pitchA,pitchB
scripts/dev.sh qc gate --lane clone-contrasts --run RUN --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-contrasts --screen SCREEN --references REFERENCES --session SESSION --run RUN
```

The manifest binds all original outcomes to the engine terminals, including
the generation limit without a final WAV. For an older `failed` row use only
the parity reader's verified refusal and matching request digest. Preserve
the failed engine terminal and original row. The manifest selects 23 saved outputs from
12 planned cases over two seed sets. The exact script groups are 4 and 62,
75/90/95, and 25/92/192. Request 32 lacks an exact script control. Requests
1, 29 and 89 supply same-language controls for the implicated references.
Changing voices also changes the sample stream. Keep the comparisons
descriptive. Historical screen rates and usable full-recognition counts
are separate. Never infer accent, speaker acceptance or a corrected
transcript from these numbers.

Verify the recorded normalized text digest, transcript digest, original
and resampled audio hashes, conditioning mode and reference frame count.
Recompute the 24 kHz edge bounds as estimates. The enrollment check uses
Whisper word times with the app's audible-span allowance, plus two
phone and two pitch tracks after a 250 ms guard. The app uses its own
recognition. An uncovered edge may contain speech, noise or an alignment
error. Keep the source frozen. Any changed conditioning requires a
separate registered comparison, including identity and adverse outcomes.

#### Isolating reference choice and enrollment mode

The [fixed comparison](../../config/qc/clone-isolation-v1.json) uses
existing Mac CLI options and isolated data directories. It starts with
the full 192-request Clone repeat and noise floor on the original build.
The new optimized build must reproduce all seven selected requests in both
seed sets, plus the exact repeat. This includes the original generation
limit. Drift or missing evidence stops the work before any new inputs.
Keep the incomplete directory for diagnosis.

The four targets retain their script, language and effective seed.
Each crosses two reference recordings with transcript-backed and audio-only
enrollment. The three same-language controls use their own reference
under both modes. This gives 44 distinct attempts plus seven repeats.
The replacement reference for 32 has no previous performance on its
script. Changing the reference can change the speaker as well as the
recording. Compare each output with its own reference. Only a mode pair
on the same reference holds the intended speaker fixed.

Use the earlier Clone screen and corpus reference run for `SCREEN` and
`REFERENCES`. After the ownership check and from a clean commit, use
`SESSION` once to render. Use the same session for verification and reporting.
Only `render` synthesizes. Always check the strict exit independently.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-isolation --screen SCREEN
scripts/build.sh cli-optimized
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-isolation --screen SCREEN --step render --session SESSION
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-isolation --screen SCREEN --step verify --session SESSION
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --lane clone-isolation --takes "build/private/qc/multimodal/SESSION/takes.json"
scripts/dev.sh qc report --run RUN --summary
scripts/dev.sh qc gate --lane clone-isolation --run RUN --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-isolation --screen SCREEN --step report --session SESSION --references REFERENCES --run RUN
```

Each change is paired on the same text and seed. Report refusals first.
The historical gross count includes capped recognition. Keep the separate
fully usable two-recognizer counts and review the individual rates,
language evidence, pitch, onset, final phones and speaker windows.
The original floor describes the original population only. These selected
examples cannot qualify a new policy, a particular voice or a release.

#### Checking Clone voice similarity

After the isolation report, run the cache-only comparison with the same
source arguments. The default step reads the pinned public recordings
and verified results. It does not stage files or play audio.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-identity --screen SCREEN --session SESSION --run RUN --references REFERENCES
```

The comparison checks both copies of each enrolled recording, recomputes
the trim bounds on the normalized PCM and requires a consistent reference
fingerprint within each mode. The 383 historical deliveries supply 48
reference embeddings, eight per language. Each recording must give the
same reference embedding every time. The 13 newly scored controls are
compared with their original evaluator outputs. A score difference
between repeats warrants investigation even when the PCM matched.

For each delivery, subtract the highest similarity to another reference
from similarity to the intended one. Repeat with competitors restricted
to the reference language. Only positive margins count as first place.
Compare audio-only minus transcript-backed values at the same script,
seed and reference. Keep counts of planned, delivered and supported
pairs. The between-recording measure compares the two outputs of one
script and seed under each mode. Language, pace and word differences
can affect all these measures. A ranking cannot establish perceived
identity. Report conflicts between full edit rates and the existing
content detector separately. No scoring rules change.

For private listening, append the following options to the command above
in order, reusing one panel name separate from the source session.

1. Use `--step blind --panel PANEL` once. Give each of three independent
   listeners only their own shuffled `blind/{a,b,c}.json` and the opaque
   WAVs in `audio/`. Judge audible acceptability. The panel covers both
   seeds for every original-reference target and the first seed for each
   control. One refused attempt leaves 21 playable clips.
2. After all three ballots are complete, use `--step fidelity --panel PANEL`.
   Judge the intended script in `fidelity/`. Keep the key, scores and
   enrollment recordings hidden. The listeners need proficiency in
   French, German and English for their respective judgments.
3. After the three fidelity ballots, use `--step identity --panel PANEL`.
   This stages three public reference clips under `references/`. In each
   of ten pairs, judge which sample sounds more like the reference
   speaker. Both close, neither close and uncertain are valid choices.
   Judge speaker resemblance separately from accent or correct content.
   The unmatched delivery has no partner for this step.
4. After three identity ballots, use `--step report --panel PANEL`.
   The report checks previous ballots, source records and playback copies.
   It corrects for randomized side order before counting votes. Keep
   controls and targets separate. This is a development sample only.

The December 14 comparison at `b2f9760c` is complete. Replay from a clean
checkout after checking host ownership. These commands neither generate
audio nor stage new ballots. Keep the gate's exit code separate.

```sh
RUN=clone-isolation-20261215-033710-93be
scripts/dev.sh qc report --run "$RUN" --summary
scripts/dev.sh qc gate --lane clone-isolation --run "$RUN" --json
```

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-identity \
  --screen metal4-parity-clone-dec13a --session isolation-dec14-01 \
  --run clone-isolation-20261215-033710-93be --references corpus-reference-20261214-225016-d4fc
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal plan --content-check \
  --run quality-screen-20261214-012226-c0f6 --controls-run controls-20261213-233211-d612 --seed 0 --limit 24
```

The first comparison found the intended reference nearest on all 43
deliveries. Audio-only lowered whole-file similarity in 19 of 21 pairs
including all seven comparable targets on their original recording.
Three high-error French deliveries passed the content detector and
received advisory language flags. The second command reproduces the
earlier 24-item Clone review draw, keeping a capped reading distinct
from a complete high-error one. Both runs returned strict exit 4.
The mode comparison changes reference codec history and target text
placement along with transcript use. It cannot isolate the effect of an
incorrect transcript or justify automatically switching modes.

#### Same-speaker reference comparison

The [same-speaker protocol](../../config/qc/clone-speaker-v1.json) keeps
the same speakers and transcript-backed mode. Two other public recordings
per speaker provide one alternative enrollment and a separate common
comparison clip. The latter never enters synthesis. The source check
excludes calibration recordings and texts and uses the public corpus
speaker identifiers. It does not verify perceived identity or certify a
transcript. The repeated pilot uses the original inputs without changes.

Use the existing model setup, a clean Mac and a new `SESSION` only for
the initial run. Confirm the lead-only conditions before each stage.
Preserve the printed run identifiers in `SOURCES` and `RUN`. Inspect the
strict gates separately. A diagnostic source or rendering run can
remain unassessed. Never change seeds to resolve that outcome.

```sh
SCREEN=metal4-parity-clone-dec13a
REFERENCES=corpus-reference-20261214-225016-d4fc
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-speaker --screen "$SCREEN" --step sources --session "$SESSION"
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --lane clone-source --takes "build/private/qc/multimodal/$SESSION-inputs/takes.json"
scripts/dev.sh qc gate --lane clone-source --run "$SOURCES" --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-speaker --screen "$SCREEN" --session "$SESSION" --step preflight --sources "$SOURCES"
```

Retain all holds. Never replace an ineligible recording. If no pair
qualifies for the experiment, stop. Otherwise continue on the same commit.

```sh
QVOICE_LEAD_ONLY=1 scripts/build.sh cli-optimized
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-speaker --screen "$SCREEN" --session "$SESSION" --step render --sources "$SOURCES"
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-speaker --screen "$SCREEN" --session "$SESSION" --step verify --sources "$SOURCES"
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc run --lane clone-speaker --takes "build/private/qc/multimodal/$SESSION/takes.json"
scripts/dev.sh qc gate --lane clone-speaker --run "$RUN" --json
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-speaker --screen "$SCREEN" --session "$SESSION" --step report --sources "$SOURCES" --references "$REFERENCES" --run "$RUN"
```

For replay, use only `preflight`, `verify`, the strict gates and `report`.
A drop against the common comparison clip can coexist with a gain against
the new enrollment. Show both. The three voices and seven scripts are
selected development cases. Do not pool these repeats with earlier
experiments, fit a threshold or make a user-visible change on this evidence.

For a saved study with all three eligible alternatives, append
`--choices` to the report command. It replays all eight ways to
choose one of two recordings for each speaker. Keep that choice
fixed for both seeds, every target and every same-language control.
The input rule changes a recording only when the alternative clears
the input checks and the original failed them, or when both clear
and neither recognizer gets worse while at least one improves.
Disagreements and ties retain the original.

The rule itself never uses synthetic speech or the similarity anchor.
The earlier study did require a positive anchor margin to admit each
alternative. Report the effects on the third-recording anchor, the
selected reference and the worst supported window separately.
An improved edit count cannot cancel a refusal or a loss of similarity.
Compare the input checks against all 384 original outcomes as well.
The population table separates the three selected speakers from the
other 45 references and preserves both source and attempt counts.
There are no matched alternative recordings for those other references.
This retrospective analysis selects no product default and does not
establish safety for personal voices.

#### Compare mode and recording against one independent speaker sample

For the two completed local studies, use a single cache-only report
after the same lead-only preflight. Give `--compare-mode` the previous
isolation session and run. Leave off `--choices`. This checks existing
reports without generating, scoring, playing or exporting audio.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal clone-speaker \
  --screen metal4-parity-clone-dec13a --step report --session clone-speaker-dec14-01 \
  --sources clone-source-20261215-044028-cea2 --references corpus-reference-20261214-225016-d4fc \
  --run clone-speaker-20261215-044647-b512 \
  --compare-mode isolation-dec14-01 clone-isolation-20261215-033710-93be
```

The [comparison](../../scripts/qc/clone_modes.py) verifies the common
14 original attempts, including the refusal. Check the actual PCM of
the 13 deliveries across studies, since the WAV date can differ.
Compare each case against speaker-only enrollment of the original and
transcript-backed enrollment of another recording of that same speaker.
Each speaker has a third recording excluded from synthesis. Recalculate
whole-file and minimum window similarities against that common anchor.
Keep the overall minimum separate from the minimum with enough phone
coverage. Both valid phone tracks are needed to establish support.

Read `modes.groups` separately by reference language, target language and
control status. Compare the severe screen count with `bothHigh` on two
usable recognizers. Among pairs with both readings and supported windows,
`lowerErrorWithoutIncrease` requires an improvement on at least one
recognizer without a loss on either. `alsoMaintainWholeAndSupported`
counts that subset where neither common-anchor similarity falls. No
tolerance or acceptance criterion is implied. Separate selected cases,
other French material, exact script matches and English controls in
`modes.populations`. Changing mode also changes reference codes and
prompt layout. A different recording changes the transcript, delivery
and embedding together. This design cannot isolate a transcript edit,
qualify a voice or demonstrate perceptual equivalence.

At `38436ccc` the cache-only comparison took six seconds. The first
implementation rejected the extra anchor fields in one study. Verifying
those three fields separately and requiring equality of **all** common
fields and PCM resolved the mismatch. The two selected English voices
gave three severe results on four French attempts. Of the 12 other
English-to-French attempts, none were severe. The two voices also had
zero severe outcomes in 12 English attempts. All 48 French-to-French
attempts stayed below the severe criterion. Only one of the two selected
scripts had a same-text French control. Both draws of that control
avoided a severe outcome. All target languages resolved as requested.

| Same four English-to-French requests | Severe | Both recognizers reported English | Improved edits without an increase | Also maintained both speaker measures |
| --- | ---: | ---: | ---: | ---: |
| Original transcript and recording | 3 | 2 | — | — |
| Original recording, speaker only | 0 | 0 | 4 | 0 |
| Alternate recording and its transcript | 2 | 2 | 2 | 0 |

On speaker-only enrollment the median third-recording similarity change
was −0.139 for the full take and −0.134 for the weakest supported window.
Both fell on all four. Changing the recording also reduced both measures
on all four selected English controls. The controlled French cases are too
few to choose a policy. Keep current enrollment behavior. All three strict
gates returned 4. Preserve the refusal on a different language pair.

#### Testing proposed review shortcuts

Use the retained Mac quality-screen directories for a cache-only check.
The rule selects a native slow-speech warning or two present recognition
language IDs that both differ from the target. The latter still requires
both recognizers. A disagreement between them on the alternative language
cannot establish which language was spoken.

```sh
QVOICE_LEAD_ONLY=1 scripts/dev.sh qc multimodal review-shortcut --single metal4-parity-single-dec13a --clone metal4-parity-clone-dec13a --stress n08-panels-20261212
```

Count missed high-error cases by recording and normalized script. Preserve
every source outcome, exclude language and normalized-text overlap from
the stress readout, reject repeated audio across populations and keep
each arm separate. The historical RF-57 comparison includes capped ASR
results. Show those counts and misses without truncation separately.
This is a retrospective comparison to a machine endpoint. It cannot
establish human sensitivity, alter the review queue or waive scoring.

The stable release receipt and source tag alone do not supply a matching executable.
Verify both builds, hardware, models, normalization, conditioning, format and
evaluator before rendering. Preserve per-attempt refusals and failures, then
compare shared successes before and after marking. Separate phone evidence by
device. A new independent study must hold out fresh speakers, scripts and
references and preregister endpoints, margins and stop rules. Challenge items
and historical labels are development evidence. No new release lane is implied.

#### December 14 Mac comparison

The M6 run used the signed 3.2.1 CLI (`1d0cd995`) and optimized 4.0 build 37
(`043a622f`). Harness commits `f50f36a8` and `6c4440ec` rendered and scored
the delivered audio. Each version produced 22 files and refused the same
Korean long-form attempt and its repeat. All seven generated repeats per
version matched their original PCM exactly. All 44 files had both ASR
results. The first draws yielded 15 shared files from 16 requests per version.

| Challenge | Paired first draws with audio | Both recognizers at or above 50% edits on 3.2.1 | On 4.0 |
| --- | ---: | ---: | ---: |
| Japanese Built-in | 2 | 0 | 2 |
| French cross-language Clone | 4 | 3 | 3 |
| French same-language Clone | 4 | 0 | 0 |
| English Design | 2 | 0 | 0 |
| Korean long-form | 1 | 0 | 0 |
| Isolated digits | 2 | 1 | 2 |

On those pairs the mean bounded error rate rose 7.27 percentage points for
Qwen3-ASR, 16.64 for Whisper and 14.24 for the lower of the two rates per
output. Whisper preserved all ten digits with different grouping on both
4.0 outputs and one stable output. Treat numeric fidelity as unresolved.
Japanese is the priority for blind review. Both 4.0 first draws also had Fast
QC warnings, and neither stable draw did. This is one request at two seeds.
The data cannot establish the cause or a language-wide effect.

Across eight paired Clone outputs the mean whole-file cosine similarity
change was +0.0016 and the mean worst-window change was −0.0057. No paired
late windows were available. Independent listening, unmarked audio and
population-wide non-regression remain unassessed.

#### Paired local listening

After the host ownership check on a clean commit, run a cache-only preview.

```sh
scripts/dev.sh qc multimodal bridge-panel --original mac-bridge-dec14-01 --followup mac-japanese-dec14-01
```

It verifies both renders, all outcomes and current cached scores. For the
two original Japanese pairs, eight fresh whole requests and both four-pair
French groups it counts recordings with a three-unit sequence shared by
both ASRs but absent from the intended text. Units are normalized Japanese
characters or French words. For Clone, check if the shared sequence also
appears in the reference transcript. Short or absent hypotheses abstain.
Equivalent readings, chance overlap and correlated ASR errors are possible.
Absence of a match cannot exclude copying or a wrong language.

For an authorized private study append `--step blind --session NAME`.
This creates a fresh local directory in `build/private/qc/bridge-panels/`.
It contains 24 metadata-free native WAVs, the private key and three
independently shuffled ballots. Playback paths are relative to the study
root. Only present a listener's ballot and its audio. Keep the key,
summaries and Clone audio private. Never send this material to a judge.
Include both versions of the original Japanese draws, fresh whole sets
42 and 43, and all eight French pairs. No repeats or substitutions.
Use listeners competent in both languages. Budget two passes per person.

Once all three blind ballots are complete, reuse the session with
`--step fidelity` to reveal the script. Use `--step report` after all
three second ballots. The report compares majorities in stable/candidate
order within each group and retains unresolved votes. Listener identities
are unverified. The panel is exploratory and cannot qualify a release.

#### Japanese follow-up

The [frozen follow-up](../../config/qc/review-japanese-v1.json) uses the
same Mac binaries, models, speaker, explicit language and single-take route.
Run `scripts/dev.sh qc multimodal bridge --japanese` to check the inputs.
After the usual ownership checks, `render-bridge --japanese --session NAME`
uses a fresh private session. `score-bridge --session NAME` reconstructs
the registered study automatically. Do not combine its groups into one
quality estimate.

For either the original comparison or the Japanese follow-up, run
`scripts/dev.sh qc multimodal score-bridge --session NAME --cache-only --japanese-details`
after checking ownership. Replay checks the render digest, evaluator identities
and per-take scores against the retained score file when present. It reads
the original WAVs and runs the installed ONNX environment's pinned Japanese
reader over the cached transcripts via a local pipe. It makes no new model
calls. Japanese results separate whole-file-only language identification
from agreement across every available window. Empty, truncated, mixed or
non-Japanese recognition has no reading score. Kana and eSpeak IPA edit
distances compare two text-derived readings, divided by the expected
unit count. Insertions can take them above one. These auxiliary measures
are separate from the bounded character error rate and QC v2 phonetic
calibration. They cannot verify accent or pronunciation by ear.
The `fastQC` count uses the overall native verdict. `writtenOutput` and
`instability` are separate. A file can pass the former while slow speech
warns on the latter.

- Primary comparison uses the original whole request on eight new draws
  (42–49). Count both recognizers at or above 50% character edits, one at
  or above, both lower, missing measurements and refusals separately.
- On sets 42–45, compare the next Japanese request of equal character
  length using the same seed. Set 42 repeats both requests to check PCM.
- On the original sets 40 and 41 render each of the two sentences alone.
  These probes retain their punctuation and the original whole-request seed.
  They change the text context and restart sampling. Do not interpret them
  as a test of a shipping segmentation change.

Keep all 18 attempts per version. The implementations map seeds to different
random streams. This small, selected study cannot qualify a model or a
remedy. Any change to generated samples still needs its own RF-57 rule.

##### December 14 findings

Both arms at harness commit `1a94f5e0` generated all 18 attempts, reached
EOS and matched both PCM repeats. Each cell below counts first draws
where both recognizers reached at least 50% character edits. No pair
had only one recognizer at or above the threshold.

| Group | 3.2.1 | 4.0 |
| --- | ---: | ---: |
| Original whole request, discovery only | 0/2 | 2/2 |
| Same request, fresh draws | 0/8 | 0/8 |
| Equal-length control | 1/4 | 0/4 |
| First sentence alone | 1/2 | 0/2 |
| Second sentence alone | 0/2 | 0/2 |

Both recognizers identified Japanese on every whole-request language
window. On the original two draws, mean active time above the frame
floor increased from 9.65 to 17.53 s. Mean IPA edit rates rose from
16.7% to 58.0% for Qwen3-ASR and 14.5% to 59.8% for Whisper. Spelling
differences or extra silence alone do not explain the discrepancy.

On the eight fresh draws, median duration was 13.16 s on 3.2.1 and
13.28 s on 4.0. Mean character error rates were 25.6% and 23.7%
for Qwen3-ASR and 30.8% and 27.6% for Whisper. Mean IPA edit rates
were 16.1% and 15.0%, and 15.9% and 13.9% respectively. Neither arm
warned on these eight. Preserve the original reproducible exceptions
as development cases. The follow-up supports sensitivity to the draw
and context. It cannot establish a general regression, equivalence,
the responsible engine stage or a benefit from splitting production text.

#### Acoustic phoneme comparison

Use this optional diagnostic on the two retained Mac comparisons only after
the host ownership check. The default reads the cache. The one-time
`--fill-missing` operation runs the installed models serially and freezes a
separate private `phonemes.json`. It cannot overwrite the original scores.
Run the default again to check the retained result. No release workflow
requires this operation.

```sh
scripts/dev.sh qc multimodal phonemes --session NAME
scripts/dev.sh qc multimodal phonemes --session NAME --fill-missing
scripts/dev.sh qc multimodal phonemes --session ORIGINAL --sentences-from FOLLOWUP
```

Include all Japanese and French first draws. Keep original whole requests,
fresh whole requests, length controls, individual sentences and both French
Clone routes separate. Count unpaired outcomes and missing evidence. Use
only pairs with both decoders available on both versions for equal-weight
means. Compare per-recording phone error rates separately for ZIPA and
wav2vec2 against the same script reading. Report how often both rates rise,
both fall or their directions disagree or tie.

This uses acoustic decoder outputs directly. The earlier IPA comparison
uses ASR transcripts. Both depend on expected readings. The acoustic
comparison uses the existing broad phone alignment with PanPhon distances,
optional French phones and near-substitution tolerance. Rates include
insertions and can exceed one. Count shared insertions by the first
decoder's progress through thirds of the expected phone sequence. The
existing one-to-one rule matches time within 60 ms or a common script
position. This need not imply identical symbols. These diagnostics cannot
identify an audible defect, assign a cause or qualify a threshold.

The last command is a read-only localization check after both receipts
exist. It verifies the recordings, phone results and whole-request ASR
rates. The two isolated requests supply the expected partition only.
Their normalized characters and broad phones must exactly concatenate to
the whole reference. For every possible cut in a recognizer's output,
add the two sentence edit distances. Keep every cut achieving the global
minimum. Report each sentence's range across those cuts over matched
draws. These are unit-cost distances, including substitutions between
nearby phones, and may exceed 100% because of insertions. The ranges
describe alignment ambiguity. They are neither confidence intervals nor
word timestamps. The two lower endpoints can come from different cuts.

##### December 14 acoustic evidence

Harness `86ea1532` processed 52 files with no missing outputs. The three
local runner times totaled 41.17 s, excluding validation and reporting.
Both receipts reproduced from cache. Values are mean phone error rates
under the PanPhon alignment above. No acceptance threshold applies.

| First draws | Pairs | ZIPA 3.2.1 → 4.0 | wav2vec2 3.2.1 → 4.0 | Both rates higher on 4.0 |
| --- | ---: | ---: | ---: | ---: |
| Japanese discovery | 2 | 26.1% → 70.7% | 33.7% → 84.1% | 2 |
| Japanese fresh whole | 8 | 22.1% → 21.8% | 32.8% → 31.7% | 0 |
| Japanese equal length | 4 | 38.7% → 27.4% | 44.2% → 36.0% | 2 |
| First sentence alone | 2 | 89.6% → 26.6% | 98.7% → 36.4% | 0 |
| Second sentence alone | 2 | 23.0% → 27.1% | 26.2% → 33.6% | 1 |
| French cross-language Clone | 4 | 41.0% → 42.2% | 30.5% → 31.0% | 1 |
| French same-language Clone | 4 | 12.5% → 20.9% | 4.4% → 1.8% | 0 |

On the original two 4.0 whole draws, mean substitution rates reached
62.3% and 72.8% against 12.3% and 23.6% on stable. The shared insertion
rule found no repeat runs. On the eight fresh whole pairs the two rates
both fell once and disagreed or tied seven times. The French challenge
shows greater cross-language difficulty on both versions. The small
selected groups do not isolate language, voice or reference effects.

The cache-only sentence check at `a5d9af50` matched all ten whole-request
pairs across four recognizers. The verified partition was 32 + 26
characters and 77 + 61 broad phones. The table shows the first sentence
**inside** those full requests, averaging each bound across draws.

| Unit-cost edit rate | Original 3.2.1 | Original 4.0 range | Fresh 3.2.1 | Fresh 4.0 |
| --- | ---: | ---: | ---: | ---: |
| Qwen3-ASR characters | 26.6% | 92.2–104.7% | 34.4% | 29.3% |
| Whisper characters | 35.9% | 109.4–126.6% | 43.8% | 35.9% |
| ZIPA broad phones | 31.8% | 71.4% | 33.0% | 31.5% |
| wav2vec2 broad phones | 42.2% | 82.5–83.8% | 40.9% | 38.5% |

Even the smallest first-sentence edit rate across both 4.0 discovery
draws and all optimal cuts exceeded the largest corresponding stable
rate for each recognizer. The second sentence spans a wider range
across draws. For example, Qwen3-ASR spans 26.9% to 88.5%. A late-only
failure does not explain the pattern. Review the whole recordings and
their beginnings first. The alignments cannot establish an audible onset time.

The same command returns `pairedErrorDirection` separately for discovery
and fresh whole requests. A draw counts as higher only when the lowest
candidate error exceeds the highest stable error for every one of the
four recognizers, allowing every optimal cut. Lower uses the reverse rule.
Ties, overlapping ranges and disagreement stay inconclusive. Missing
recognition stays separate. Do not combine selected exceptions with fresh
draws, isolated sentences or different scripts to estimate a failure rate.
The two engines use different random streams. Establishing a sampling
cause would require comparable prompt tokens, positions, logits and a
controlled shared prefix or random variates. The recorded CLI outcomes
do not contain those intermediate values.

### Optional Neon listening checks

A model can help prioritize a reproduction. It supplies no human vote.
Keep its responses out of the listener slots, human labels, threshold
calibration and release gates. Another call to the same model is a
repeat, even in a fresh conversation. No hosted call runs in routine QC.

For an explicitly authorized check, record the permitted recordings,
provider and cost limit before preparing anything. In the December 15
pilot the permitted set was generated Built-in speech without a reference.
Check the generation receipt, mode, source and PCM hashes, original
marking declaration and privacy classification. Exclude personal and
Clone audio, references, prior judgments, unmarked intermediates, listener
packets and reserved texts. Use the existing source checks. Keep source
transcripts, scripts, labels and diagnostic data out of the model request.
For section excerpts verify the project, segment, seed and crop against
the original synthetic render. Use neutral names and metadata-free mono
PCM for the model.

1. Check the installed CLI with `agy models` and `agy usage --json`.
   For subscription-only use, verify both quota windows, turn off credit
   overages with the session override `{"useG1Credits":false}` on each
   invocation and stop if included capacity is unavailable. No API-key
   fallback or account changes. See Google's [quota guide](https://antigravity.google/docs/cli/commands/usage/)
   and [session settings](https://antigravity.google/docs/settings/).
2. Start with a sound control and a short known synthetic reading. Provide
   one anonymous WAV per isolated workspace. Use separate CLI conversations
   for the blind description, ordinary delivery and each pair order. Keep
   all other files out of the workspace, prevent command, write, MCP and
   web access and verify a single successful `read_file` for the intended WAV.
   With [streaming JSON](https://antigravity.google/docs/cli/headless/),
   check the requested model, working directory, completion, tool activity,
   task ID, token and returned structure against the frozen v2 rubric.
   Record the input digest, output digest, exclusions and incomplete calls.
   CLI metadata establishes what the client reported. It cannot attest the
   serving model. Recheck WAV, key, task and rubric digests locally.
3. Keep identical pairs and both orders for gain-only and damaged pairs.
   Check activity **inside the removed interval** on the original PCM.
   A centered mute can land in a pause. Keep that result and report a
   separate comparison if needed. For the extra comparison, the pilot
   chose the 600 ms window nearest the midpoint where every 10 ms
   frame measured at least −50 dBFS RMS. It left at least 400 ms on
   either side and preferred the earlier window on a tie.
   Energy alone cannot establish speech. Do not change the original
   Q1 task, its expected answer or its recorded verdict.
4. Compare recognition locally. Withhold annotated or empty transcriptions
   from direct error rates. Report Japanese reading differences separately
   from character edits. A sentence missing from a short excerpt could
   precede the cut. Cross-check the full source, both ASRs and both phone
   tracks. Preserve refusals and the original strict gate exits.
5. For matched excerpts, check both edges against the two phone tracks
   in the complete recordings after accounting for any leading trim.
   Equal offsets can cut through speech on only one side. Flag that
   comparison even if both orders favor the same reading. A clipped
   excerpt cannot establish that the complete recording stops abruptly.

The [December 15 pilot](../development-progress.md#december-15-2026--model-listening-pilot) used only
the blind, delivery and paired fields. It did not run full Q1 or Q2, disclose
a script to the judge, evaluate speaker identity or qualify a new axis.

### Versioned advisory evidence

The original Gemini run used Antigravity. No provider is needed for local
planning, staging, ballots or workload checks. Never send audio by default.
Keep personal audio blocked. Allowlisted roots are the extracted corpus cache,
build artifacts, QC work and runs and private manifests. Synthetic confirmation
audio additionally requires explicit opt-in and excludes Clone. Keep audio,
scripts, transcripts and per-item verdicts private.

New sessions use [rubric v2](../../config/qc/multimodal-rubric-v2.json) and
version 2 packet, verdict, report and evaluation schemas. Staged WAVs, rubric,
key, session and returned tasks must agree. Check both pair orders. Only
agreement earns a win. Separate ties, one-sided choices, abstentions and
conflicts. Generic unusability earns no mismatch credit. Partial delivery
earns neither match nor contradiction. Clone stays separate from exploratory
usability. Model labels cannot attest execution. Q1 alone describes controls.
Q2 reuse remains exploratory. The strict primary endpoint includes borderline
in the negative group and reports abstentions separately. The broader matrix
is secondary. Conservative interval checks cannot activate an axis. No part
of this workflow changes Fast QC, RF-57, QC v2 scoring or gate exits.

Keep v1 packets and receipts as historical evidence. Read existing reports with
`multimodal report`. Use the original implementation for historical replay.
Do not relabel old judgments for v2. The v1 table below reports the original
calculation. Its 0/11 residual excluded borderline items. The strict negative
group contains 3 objectionable items among 25. Precision was 8/9, with a lower
95% bound below 55%. The clean-control upper bound exceeded 10%.

**Empirical qualification (`benchmarks/qc/multimodal-eval-v1.json`, 2026-11-23, rubric SHA-256 `89acedc0…`):**

| Qualification axis | Result | Pre-registered bar | Recorded `axisStatus` |
|---|---|---|---|
| **Q1 C1 Identical-audio tie discipline** | `12/12` (**100.0%**, 95% CI `[73.5%, 100.0%]`) | `>= 90%` | `pairwise: active_advisory` |
| **Q1 C2 Clear perturbation consistent win (`AB`+`BA`)** | `8/8` (**100.0%**, 95% CI `[63.1%, 100.0%]`) | `>= 85%` | `pairwise: active_advisory` |
| **Q1 C2 Order-swap flip rate** | `1/16` (**6.25%**, 95% CI `[0.2%, 30.2%]`; first-share `17/30 = 56.7%`) | `<= 15%` | `pairwise: active_advisory` |
| **Q1 C3 Adversarial text/language mismatch** | `12/12` (**100.0%**, 95% CI `[73.5%, 100.0%]`) | `>= 90%` | `diction: active_advisory` |
| **Q1 C4 Speaker identity discrimination** | Diff-speaker specificity `20/20` (**100.0%**), same-speaker recall `10/20` (**50.0%**), balanced accuracy **75.0%** | `>= 85%` | **`clone: abstain_uncalibrated`** |
| **Q1 C5 Delivery brief mismatch / harmless transform FA** | Mismatch caught `5/6` (**83.3%**), harmless transform (`±3 dB`, 200 ms lead silence) FA `0/8` (**0.0%**) | `>= 80%` / `<= 10%` | `delivery: active_advisory` |
| **Q2 Blind confirm strict `unusable` precision (`n=34` decisive)** | `8/9` (**88.9%**, 95% CI `[51.8%, 99.7%]`; strict recall `8/11 = 72.7%`, broad recall `11/11 = 100.0%`, unflagged unusable `0/11 = 0.0%`) | `>= 55%` (vs 31% QC v2 baseline) & separation `>= +15 pp` (`+88.9 pp` observed) | `diction` + `delivery`: **`active_advisory`** |
| **Q2 Clean human controls false-alarm rate** | `1/30` (**3.3%**, 95% CI `[0.1%, 17.2%]`) | `<= 10%` | `diction` + `delivery`: **`active_advisory`** |

**Historical v1 scope only.** `diction`, `delivery` and dual-order `pairwise` (`screen-ab`) were calibrated for report-only advisory use (as used during Pack C `RF-70` candidate screening, now closed with shipped `attn` retained unchanged for 3.2). Static clone speaker verification (`clone`) stays fail-closed at `abstain_uncalibrated`: Q1 C4 showed 100% rejection of impostors alongside 50% false rejection of valid same-speaker clips across prosodic/F0 register shifts (`|ΔF0| >= ~1.5–3.5 st`), so static speaker identity and register remain owned by QC v2's `ReDimNet2+` + `FCPE`/`SwiftF0`.

`build/cache/qc` (`qc-cache`) is re-creatable from the registry and pins; `qc.py models prune` removes what the registry no longer lists. `build/private/qc` (`qc-private`) is preserved by every cleanup. Both are registered in `config/build-output-policy.json` and git-ignored under `build/`. Labels, transcripts and take paths never enter Git; only aggregates and digests are committed.

The v1 data (its judge models and runtimes, analysis caches, unused corpora and evidence runs) goes through `scripts/clean_build_caches.sh --qc-v1`: `--dry-run` lists every path with its bytes and reason, and removal needs `--yes`. It keeps every model directory QC v2 still hard-links from, and the policy's `qcV1Cleanup` names the rest of what stays ([privacy-storage.md](privacy-storage.md)).
