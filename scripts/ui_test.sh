#!/usr/bin/env bash
# Explicit native app UI automation. This command is never called by ordinary CI,
# deterministic gates, or release packaging.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT_DIR/scripts/lib/build_paths.sh"
# shellcheck source=lib/python.sh
. "$ROOT_DIR/scripts/lib/python.sh"
. "$ROOT_DIR/scripts/lib/build_cache.sh"
. "$ROOT_DIR/scripts/lib/host_preflight.sh"
. "$ROOT_DIR/scripts/lib/shared.sh"
. "$ROOT_DIR/scripts/lib/required_steps.sh"
. "$ROOT_DIR/scripts/lib/ui_finalization.sh"
. "$ROOT_DIR/scripts/lib/dev_signing.sh"
# The runner's data steps, tested in scripts/tests/test_ui_lane_data.py.
UI_LANE_DATA="$ROOT_DIR/scripts/lib/ui_lane_data.py"
PROJECT="$ROOT_DIR/QwenVoice.xcodeproj"
# Every macOS UI lane compiles the app at -O (benchmark-grade), so it shares the
# optimized arena with the benchmark CLI and leaves the -Onone arena alone (MV-01).
MAC_DERIVED="$QVOICE_XCODE_MACOS_OPTIMIZED_DERIVED"
IOS_DERIVED="$QVOICE_XCODE_IOS_DERIVED"
BUNDLE_ID_IOS="com.patricedery.vocello"
# Fixed rendezvous shared with the app (BenchRunContext.currentTakeFileURL) and the
# UI-test runner. Deliberately not run-unique: evidence lanes run alone on a quiet
# host (require_quiet_host refuses while another native build or agent is active).
MAC_TAKE_MANIFEST="/tmp/vocello-bench-current-take.json"
MAC_APP_EXECUTABLE="$MAC_DERIVED/Build/Products/Release/Vocello.app/Contents/MacOS/Vocello"
. "$ROOT_DIR/scripts/lib/test_models.sh"
test_models_init "$ROOT_DIR"

usage() {
  cat >&2 <<'EOF'
Usage:
  scripts/ui_test.sh macos marketing [--scenario all|models]
  scripts/ui_test.sh macos localization
  scripts/ui_test.sh macos smoke [--scenario layout|studio-content|generation-errors|design-enrollment|design-reuse|clone-reference|long-form|line-batch|long-form-recovery|saved-voices-states|model-update|preview-switch] [--long-form-segments N]
  scripts/ui_test.sh macos benchmark [--modes custom,design,clone] [--lengths short,medium,long] [--warm 3] [--label RUN_ID] [--seed-policy cell-hash-v2|cell-hash-v1|generated] [--matrix-version NAME] [--no-publish]
  scripts/ui_test.sh macos perf [--label RUN_ID] [--no-publish]
  scripts/ui_test.sh macos auto-language
  scripts/ui_test.sh ios localization
  scripts/ui_test.sh ios smoke
  scripts/ui_test.sh ios smoke --scenario history-transcript --history-row-id generation-N [--retain-result]
  scripts/ui_test.sh ios smoke --scenario foreground-exit
  scripts/ui_test.sh ios smoke --scenario update-models
  scripts/ui_test.sh ios smoke --scenario startup-retry
  scripts/ui_test.sh ios smoke --scenario background-warmup
  scripts/ui_test.sh ios smoke --scenario record-then-play
  scripts/ui_test.sh ios smoke --scenario studio-layout
  scripts/ui_test.sh ios smoke --scenario long-form
  scripts/ui_test.sh ios smoke --preinstalled-candidate VERIFIED_RELEASE_DIRECTORY [--scenario ROW] [--retain-result]
                               [--candidate-origin-attestation "STATEMENT"]
  scripts/ui_test.sh ios benchmark [--modes custom,design,clone] [--lengths short,medium,long] [--warm 3] [--label RUN_ID] [--seed-policy cell-hash-v2|cell-hash-v1|generated] [--matrix-version NAME] [--no-publish]
  scripts/ui_test.sh ios perf [--label RUN_ID] [--no-publish]
  scripts/ui_test.sh ios delivery-cohort --text SCRIPT [--takes 20] [--label RUN_ID]
  scripts/ui_test.sh ios startup-parity --script-file UNTRACKED.txt
  scripts/ui_test.sh ios model-download [--scenario diagnose|queue|upgrade|acceptance|soak|recover] [--iterations 3] [--engine-profile legacy|chunked|chunked-multisession|chunked-bounded]
  scripts/ui_test.sh ios control-audit [--scenario inventory|stateful|external|accessibility|generation|all] [--take-limit 5] [--resume RUN_ID]
  scripts/ui_test.sh ios enroll-clone-fixture
  scripts/ui_test.sh ios saved-voice-lifecycle
  scripts/ui_test.sh ios purchase [--scenario lifecycle|exports] --retain-result
  scripts/ui_test.sh ios screen-protection --scenario inspect|enable

The iOS destination is the paired physical iPhone only. Simulator destinations are unsupported.
`marketing` captures authored Mac product images, generates two demo takes, and saves one designed
voice through visible controls. It is an asset workflow, not an acceptance or benchmark verdict.
`localization` runs a layout walk without generating audio or changing installed model state: on iOS
the Settings pseudo-localization, long-string and accessibility-size walk; on macOS test01, the
pseudo-localized navigation journey plus the ten-interface-language switch and relaunch walk, which
smoke's run of test01 skips.
`model-download` is an opt-in isolated lifecycle proof and never runs in smoke, benchmark, CI, or release.
`control-audit` is a source-bound, physical-iPhone-only campaign. Its untracked plan, observations,
screenshots, xcresult, diagnostics, and restoration proof are retained under the run artifact.
`delivery-cohort` is a diagnostic delivery-consistency lane (N identical Neutral Custom takes through
the production UI); it never publishes benchmark history and never runs in smoke, benchmark, CI, or release.
`startup-parity` enters the supplied script through the real composer, visibly selects Vivian / Calm Strong /
English, then correlates the completed generation UUID with the engine request receipt. It never publishes.
Full smoke (both platforms) and the macOS localization walk need the benchmark clone voice and never
create it: an absent voice stops the run before it changes anything, naming the enrollment route.
`smoke --scenario startup-retry` (AUD-01) launches with the registered internal-diagnostics knob
QVOICE_IOS_FORCE_STARTUP_FAILURE_ONCE, so the first startup pass fails; Retry must then reach the
Studio without a relaunch. Distribution builds compile the knob out, so this runs on the device build.
`smoke --scenario background-warmup` (BG-01) leaves the foreground while model work runs, each pass in
a fresh process: after choosing the benchmark clone voice, as soon as the composer shows "Preparing
reference"; and after Generate on a cold Built-in model, while the take loads (Stop shown, no live
preview). The app must still be running after each dwell and the crash delta must stay empty; the
interrupted takes are discarded, never saved.
`smoke --scenario record-then-play` (AUD-02) records a clip from Clone's reference and plays it to its end in the
save sheet's review, then closes without saving; full smoke runs it too. A first run waits for the
human-answered microphone and speech prompts.
`smoke --scenario studio-layout` (RF-24) selects each Studio mode with its benchmark setup and checks that an idle
Generate sits just above the tab dock in all three, that Clone's canvas carries no reference transcript and that
the Reference panel reviews it; a few minutes, nothing generated or saved. Full smoke runs it too.
`smoke --scenario long-form` (RF-18) runs the long-form project journey alone (about 15 minutes; full
smoke runs it too). On Mac, --long-form-segments N scales the input in full smoke or this
scenario (2 through 12). The local summary reports the actual count and times the first join.
`enroll-clone-fixture` is an opt-in helper that enrolls the benchmark clone voice through the genuine
visible Files-import flow; stage the reference WAV and .txt sidecar in the app's Documents first
(devicectl appDataContainer copy). It never runs in smoke, benchmark, CI, or release. The headless
`scripts/ios_device.sh enroll-clone-fixture` remains the wipe-recovery route (no UI, hash-pinned).
`saved-voice-lifecycle` is an opt-in F-01/ICI-4 acceptance lane. Stage
`ICI Direct Clone Import.wav` without a matching `.txt` sidecar in the app Documents directory;
the lane begins in Studio Clone, imports, auto-transcribes, saves, generates, previews, and deletes
that throwaway voice through visible production UI.
No lane retries automatically. A failed run keeps its log, xcresult, screenshots, and diagnostics.
`benchmark --seed-policy` (default cell-hash-v2 since RF-61; audit #29) samples every take with a seed derived
from its cell through the registered QWENVOICE_BENCH_SEED_POLICY knob; cell-hash-v1 is the earlier derivation and
`generated` keeps random seeds.
`benchmark --matrix-version NAME` runs a declared matrix of config/ui-bench-matrix.json (audit #30);
any version but the canonical one publishes focused records.
A passing `benchmark` run, and a passing `perf` run on the canonical hardware profile, publishes: it
writes a tracked record under benchmarks/runs/ and rewrites benchmarks/HISTORY.md (never staged or
committed), and says so in one line when it starts. `--no-publish` (benchmark and perf, both platforms)
keeps the run's artifacts and verdict and writes no tracked file; the run directory then holds
publication-skipped.json, and `python3 scripts/benchmark_history.py record --artifact-dir RUN_DIR`
publishes it later if wanted.
A macOS `benchmark` take that the app's mandatory audio check refuses is recorded, never retried, and the
seeds never move for one: the run goes on, publishes the takes that completed as an exploratory record
that is never canonical, and names the refused cells in its last line. More than one refused take (the
checker's --max-refused-takes) fails the lane, and so does a take that failed any other way.
A full macOS `smoke`, `perf` or `benchmark` run must have run every test config/ui-lane-tests.json
lists for its lane, none skipped; a `--scenario` run checks nothing.
`smoke --scenario history-transcript` only observes one retained harbor-fixture History row.
It generates no audio and exports its raw transcript untracked; success is an observation, not full smoke acceptance.
`--preinstalled-candidate` runs black-box journeys on an already installed, matching non-development
app (a TestFlight build), not instrumented smoke. `--scenario` picks the RF-15 row: navigation (the
default), modes, clone-voice, voice-lifecycle, one-word, record-then-play, long-form, accessibility,
review-demo or all; on a fresh install run first-launch first (onboarding, the shipping models), then clone-voice (the
benchmark clone voice; the maintainer answers its Speech Recognition prompt). It requires
a clean tree at the release commit, or at a later one that changed no product input (Sources/,
Packages/, project.yml, the Xcode project). Where CoreDevice reports the maintainer's own TestFlight
build as a developer app, `--candidate-origin-attestation "STATEMENT"` records the maintainer's word
as the origin proof; bundle, version and build are still checked before and after.
Only the standalone test runner is built/installed. Distribution acceptance remains separately authorized.
`screen-protection` inspects the real iOS Auto-Lock screen (English/French Settings).
Only explicit `--scenario enable` selects and verifies 3 minutes; no other setting is changed.
It never runs as part of another lane. Run it after all device work, before leaving the phone idle.
`auto-language` checks on the Mac that Studio's Auto and manual language reach the engine. Each mode
starts on Auto (a mode on another language fails closed). Each take of config/auto-language-check.json
types a tracked sentence; Auto takes wait for the language chip to follow detection, manual takes pick
their language from the chip's menu first and return the mode to Auto afterwards. Each take generates
and prints a manifest without the script; scripts/auto_language_check.py then joins each take to its
engine request receipt. It needs the benchmark clone voice, saves no voice and records nothing, so no
permission prompt interrupts it.
Append `--retain-result` to explicitly pin a campaign member against routine UI-result pruning;
remove its untracked `retention-pin.json` only after the evidence set is retired.
RUN_ID is an opaque 1-96 character identifier using letters, digits, dot, underscore, or hyphen.
EOF
  exit 2
}

if [[ "${1:-}" == "--lead-only" ]]; then
  export QVOICE_LEAD_ONLY=1
  shift
fi
[[ $# -ge 2 ]] || usage
platform="$1"
lane="$2"
shift 2
vocello_use_selected_python "$ROOT_DIR"
[[ "$platform" == "macos" || "$platform" == "ios" ]] || usage
[[ "$lane" == "marketing" || "$lane" == "localization" || "$lane" == "smoke" || "$lane" == "benchmark" || "$lane" == "model-download" || "$lane" == "control-audit" || "$lane" == "delivery-cohort" || "$lane" == "startup-parity" || "$lane" == "perf" || "$lane" == "enroll-clone-fixture" || "$lane" == "saved-voice-lifecycle" || "$lane" == "screen-protection" || "$lane" == "purchase" || "$lane" == "auto-language" ]] || usage
[[ "$lane" != "marketing" || "$platform" == "macos" ]] || usage
[[ "$lane" != "auto-language" || "$platform" == "macos" ]] || usage
[[ "$lane" != "purchase" || "$platform" == "ios" ]] || usage
[[ "$lane" != "model-download" || "$platform" == "ios" ]] || usage
[[ "$lane" != "control-audit" || "$platform" == "ios" ]] || usage
[[ "$lane" != "delivery-cohort" || "$platform" == "ios" ]] || usage
[[ "$lane" != "startup-parity" || "$platform" == "ios" ]] || usage
[[ "$lane" != "enroll-clone-fixture" || "$platform" == "ios" ]] || usage
[[ "$lane" != "saved-voice-lifecycle" || "$platform" == "ios" ]] || usage
[[ "$lane" != "screen-protection" || "$platform" == "ios" ]] || usage

modes="custom,design,clone"
lengths="short,medium,long"
warm=3
label=""
seed_policy="cell-hash-v2"
matrix_version=""
matrix_allocation=""
long_form_segments=""
perf_run_started_epoch_ms=0
cohort_takes=20
cohort_text=""
startup_parity_script_file=""
startup_parity_script=""
engine_profile=""
model_scenario="acceptance"
model_iterations=3
scenario_argument=""
history_row_id=""
control_scenario="all"
control_resume=""
control_resume_run_ids=""
control_resume_take_start=0
control_take_limit=5
control_take_limit_explicit=0
retain_result=0
no_publish=0
candidate_evidence=""
candidate_attestation=""
candidate_collection_needed=0
candidate_collection_attempted=0
ui_test_attempted=0
long_form_models_dir=""
design_reuse_models_dir=""
mac_crash_delta_attempted=0
attachments_attempted=0
attachments_status=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --preinstalled-candidate) candidate_evidence="${2:?--preinstalled-candidate requires a directory}"; shift 2 ;;
    --candidate-origin-attestation) candidate_attestation="${2:?--candidate-origin-attestation requires a statement}"; shift 2 ;;
    --scenario) scenario_argument="${2:?--scenario requires a value}"; shift 2 ;;
    --scenario=*) scenario_argument="${1#*=}"; shift ;;
    --history-row-id) history_row_id="${2:?--history-row-id requires a value}"; shift 2 ;;
    --resume) control_resume="${2:?--resume requires a value}"; shift 2 ;;
    --resume=*) control_resume="${1#*=}"; shift ;;
    --iterations) model_iterations="${2:?--iterations requires a value}"; shift 2 ;;
    --iterations=*) model_iterations="${1#*=}"; shift ;;
    --engine-profile) engine_profile="${2:?--engine-profile requires a value}"; shift 2 ;;
    --engine-profile=*) engine_profile="${1#*=}"; shift ;;
    --modes) modes="${2:?--modes requires a value}"; shift 2 ;;
    --modes=*) modes="${1#*=}"; shift ;;
    --lengths) lengths="${2:?--lengths requires a value}"; shift 2 ;;
    --lengths=*) lengths="${1#*=}"; shift ;;
    --warm) warm="${2:?--warm requires a value}"; shift 2 ;;
    --warm=*) warm="${1#*=}"; shift ;;
    --label) label="${2:?--label requires a value}"; shift 2 ;;
    --label=*) label="${1#*=}"; shift ;;
    --seed-policy) seed_policy="${2:?--seed-policy requires a value}"; shift 2 ;;
    --seed-policy=*) seed_policy="${1#*=}"; shift ;;
    --matrix-version) matrix_version="${2:?--matrix-version requires a value}"; shift 2 ;;
    --matrix-version=*) matrix_version="${1#*=}"; shift ;;
    --takes) cohort_takes="${2:?--takes requires a value}"; shift 2 ;;
    --takes=*) cohort_takes="${1#*=}"; shift ;;
    --take-limit) control_take_limit="${2:?--take-limit requires a value}"; control_take_limit_explicit=1; shift 2 ;;
    --take-limit=*) control_take_limit="${1#*=}"; control_take_limit_explicit=1; shift ;;
    --text) cohort_text="${2:?--text requires a value}"; shift 2 ;;
    --text=*) cohort_text="${1#*=}"; shift ;;
    --script-file) startup_parity_script_file="${2:?--script-file requires a value}"; shift 2 ;;
    --script-file=*) startup_parity_script_file="${1#*=}"; shift ;;
    --long-form-segments) long_form_segments="${2:?--long-form-segments requires a value}"; shift 2 ;;
    --long-form-segments=*) long_form_segments="${1#*=}"; shift ;;
    --retain-result) retain_result=1; shift ;;
    --no-publish) no_publish=1; shift ;;
    --lead-only) export QVOICE_LEAD_ONLY=1; shift ;;
    -h|--help|help) usage ;;
    *) die "unknown flag: $1" ;;
  esac
done
validate_benchmark_label "$label"
validate_benchmark_label "$control_resume"
[[ "$seed_policy" == "cell-hash-v2" || "$seed_policy" == "cell-hash-v1" || "$seed_policy" == "generated" ]] \
  || die "--seed-policy must be cell-hash-v2, cell-hash-v1 or generated"
if [[ "$lane" == "benchmark" ]]; then
  # The declared matrix (audit #30): the canonical version unless named.
  matrix_version="$(python3 "$ROOT_DIR/scripts/ui_bench_allocation.py" resolve \
      ${matrix_version:+--version "$matrix_version"} --field name)" \
    || die "unknown --matrix-version (config/ui-bench-matrix.json)"
  matrix_allocation="$(python3 "$ROOT_DIR/scripts/ui_bench_allocation.py" resolve --version "$matrix_version")"
fi
if [[ -n "$candidate_evidence" ]]; then
  [[ "$platform" == "ios" && "$lane" == "smoke" && -d "$candidate_evidence" ]] \
    || die "--preinstalled-candidate requires ios smoke and verified release evidence"
fi
[[ -z "$candidate_attestation" || -n "$candidate_evidence" ]] \
  || die "--candidate-origin-attestation requires --preinstalled-candidate"

if [[ "$lane" == "marketing" ]]; then
  scenario_argument="${scenario_argument:-all}"
  [[ "$scenario_argument" == "all" || "$scenario_argument" == "models" ]] \
    || die "marketing --scenario must be all or models"
elif [[ "$lane" == "model-download" ]]; then
  model_scenario="${scenario_argument:-acceptance}"
elif [[ "$lane" == "control-audit" ]]; then
  control_scenario="${scenario_argument:-all}"
elif [[ "$lane" == "screen-protection" ]]; then
  scenario_argument="${scenario_argument:-inspect}"
  [[ "$scenario_argument" == "inspect" || "$scenario_argument" == "enable" ]] \
    || die "screen-protection --scenario must be inspect or enable"
elif [[ -n "$candidate_evidence" ]]; then
  # RF-15 rows; scripts/ios_candidate_acceptance.py owns what each one runs.
  scenario_argument="${scenario_argument:-navigation}"
  [[ "$scenario_argument" =~ ^(navigation|modes|clone-voice|voice-lifecycle|one-word|record-then-play|long-form|accessibility|all|first-launch|review-demo)$ ]] \
    || die "candidate --scenario must be navigation, modes, clone-voice, voice-lifecycle, one-word, record-then-play, long-form, accessibility, all, first-launch or review-demo"
elif [[ "$platform" == "ios" && "$lane" == "smoke" && -n "$scenario_argument" ]]; then
  [[ ( "$scenario_argument" == "history-transcript" || "$scenario_argument" == "foreground-exit" \
        || "$scenario_argument" == "update-models" || "$scenario_argument" == "startup-retry" \
        || "$scenario_argument" == "background-warmup" || "$scenario_argument" == "record-then-play" \
        || "$scenario_argument" == "long-form" || "$scenario_argument" == "studio-layout" ) \
      && -z "$candidate_evidence" ]] \
    || die "development iOS smoke --scenario accepts only history-transcript, foreground-exit, update-models, startup-retry, background-warmup, record-then-play, long-form or studio-layout"
  [[ "$scenario_argument" != "history-transcript" || "$history_row_id" =~ ^generation-[0-9]+$ ]] \
    || die "history-transcript requires an exact --history-row-id generation-N"
elif [[ "$platform" == "macos" && "$lane" == "smoke" && -n "$scenario_argument" ]]; then
  [[ "$scenario_argument" == "layout" || "$scenario_argument" == "studio-content" \
      || "$scenario_argument" == "generation-errors" || "$scenario_argument" == "design-enrollment" \
      || "$scenario_argument" == "design-reuse" \
      || "$scenario_argument" == "clone-reference" || "$scenario_argument" == "long-form" \
      || "$scenario_argument" == "line-batch" || "$scenario_argument" == "long-form-recovery" \
      || "$scenario_argument" == "saved-voices-states" || "$scenario_argument" == "model-update" \
      || "$scenario_argument" == "preview-switch" ]] \
    || die "macos smoke --scenario must be layout, studio-content, generation-errors, design-enrollment, design-reuse, clone-reference, long-form, line-batch, long-form-recovery, saved-voices-states, model-update, or preview-switch"
elif [[ "$platform" == "ios" && "$lane" == "purchase" ]]; then
  scenario_argument="${scenario_argument:-lifecycle}"
  [[ "$scenario_argument" == "lifecycle" || "$scenario_argument" == "exports" ]] \
    || die "purchase --scenario must be lifecycle or exports"
elif [[ -n "$scenario_argument" ]]; then
  die "--scenario requires model-download, control-audit, screen-protection, or development ios smoke"
fi
if [[ -n "$history_row_id" && "$scenario_argument" != "history-transcript" ]]; then
  die "--history-row-id requires ios smoke --scenario history-transcript"
fi
if [[ -n "$control_resume" && "$lane" != "control-audit" ]]; then
  die "--resume is accepted only by control-audit"
fi
if (( control_take_limit_explicit == 1 )) && [[ "$lane" != "control-audit" || ( "$control_scenario" != "generation" && "$control_scenario" != "all" ) ]]; then
  die "--take-limit is accepted only by control-audit generation/all"
fi
[[ "$control_take_limit" =~ ^[1-9][0-9]{0,2}$ ]] && (( control_take_limit <= 201 )) \
  || die "--take-limit must be between 1 and 201"

if [[ "$lane" != "benchmark" && "$lane" != "delivery-cohort" && "$lane" != "perf" ]] && [[ -n "$label" ]]; then
  die "--label is accepted only by the benchmark, delivery-cohort, and perf lanes"
fi
if [[ "$lane" != "benchmark" && ( "$modes" != "custom,design,clone" || "$lengths" != "short,medium,long" || "$warm" != 3 ) ]]; then
  die "benchmark flags are accepted only by the benchmark lane"
fi
if (( no_publish == 1 )) && [[ "$lane" != "benchmark" && "$lane" != "perf" ]]; then
  die "--no-publish is accepted only by the benchmark and perf lanes (no other lane publishes)"
fi
if [[ "$lane" != "delivery-cohort" ]] && [[ "$cohort_takes" != 20 || -n "$cohort_text" ]]; then
  die "--takes and --text are accepted only by the delivery-cohort lane"
fi
if [[ "$lane" == "startup-parity" ]]; then
  [[ -f "$startup_parity_script_file" ]] || die "startup-parity requires a readable --script-file"
  startup_parity_script="$(<"$startup_parity_script_file")"
  python3 "$UI_LANE_DATA" script-file "$startup_parity_script_file" || exit $?
elif [[ -n "$startup_parity_script_file" ]]; then
  die "--script-file is accepted only by the startup-parity lane"
fi
if [[ -n "$engine_profile" ]]; then
  [[ "$lane" == "model-download" ]] || die "--engine-profile is accepted only by the model-download lane"
  [[ "$engine_profile" == "legacy" || "$engine_profile" == "chunked" || "$engine_profile" == "chunked-multisession" \
      || "$engine_profile" == "chunked-bounded" ]] \
    || die "--engine-profile must be legacy, chunked, chunked-multisession, or chunked-bounded"
fi
if [[ "$model_iterations" != 3 ]]; then
  [[ "$lane" == "model-download" ]] || die "--iterations is accepted only by the model-download lane"
fi
if [[ "$lane" == "model-download" ]]; then
  [[ "$model_scenario" == "diagnose" || "$model_scenario" == "queue" || "$model_scenario" == "upgrade" || "$model_scenario" == "acceptance" || "$model_scenario" == "soak" || "$model_scenario" == "recover" ]] \
    || die "--scenario must be diagnose, queue, upgrade, acceptance, soak, or recover"
  [[ "$model_iterations" =~ ^[1-9][0-9]*$ ]] && (( model_iterations <= 20 )) \
    || die "--iterations must be an integer between 1 and 20"
  [[ "$model_scenario" == "soak" || "$model_iterations" == 3 ]] \
    || die "--iterations applies only to the soak scenario"
fi
if [[ "$lane" == "control-audit" ]]; then
  [[ "$control_scenario" == "inventory" || "$control_scenario" == "stateful" \
      || "$control_scenario" == "external" || "$control_scenario" == "accessibility" \
      || "$control_scenario" == "generation" || "$control_scenario" == "all" ]] \
    || die "control-audit --scenario must be inventory, stateful, external, accessibility, generation, or all"
  if [[ -n "$control_resume" && "$control_scenario" != "generation" && "$control_scenario" != "all" ]]; then
    die "control-audit --resume is supported only for generation or all"
  fi
fi
if [[ "$lane" == "delivery-cohort" ]]; then
  [[ "$cohort_takes" =~ ^[0-9]+$ ]] && (( cohort_takes >= 1 && cohort_takes <= 60 )) \
    || die "--takes must be an integer between 1 and 60"
  [[ -n "$cohort_text" ]] || die "delivery-cohort requires --text with the exact take script"
  (( ${#cohort_text} <= 2000 )) || die "--text must be at most 2000 characters"
fi

# Optional macOS-smoke-only scaling of the long-form journey. Local evidence
# only. Scale the input script and report the actual planner count.
if [[ -n "$long_form_segments" ]]; then
  [[ "$platform" == "macos" && "$lane" == "smoke" ]] \
    || die "--long-form-segments applies to the macOS smoke lane only"
  [[ -z "$scenario_argument" || "$scenario_argument" == "long-form" ]] \
    || die "--long-form-segments needs full smoke or --scenario long-form"
  [[ "$long_form_segments" =~ ^([2-9]|1[0-2])$ ]] \
    || die "--long-form-segments must be an integer between 2 and 12"
fi

python3 "$UI_LANE_DATA" matrix "$modes" "$lengths" "$warm" || exit $?

# The two lanes that write tracked files say so before anything runs (audit B4):
# a probe run used to leave a record under benchmarks/runs and a rewritten
# benchmarks/HISTORY.md behind with no warning and no opt-out.
announce_publication() {
  [[ "$lane" == "benchmark" || "$lane" == "perf" ]] || return 0
  if (( no_publish == 1 )); then
    note "--no-publish: this $platform $lane run keeps its artifacts and verdict and writes no tracked record under benchmarks/"
  elif [[ "$lane" == "benchmark" ]]; then
    note "this run will publish: a passing $platform benchmark writes a tracked record under benchmarks/runs/ and rewrites benchmarks/HISTORY.md (--no-publish keeps the run local)"
  else
    note "this run will publish: a passing $platform perf run on the canonical hardware profile writes a tracked record under benchmarks/runs/ and rewrites benchmarks/HISTORY.md (--no-publish keeps the run local)"
  fi
}
announce_publication

if [[ "$platform" == "ios" ]]; then
  require_ios_xcode_platform \
    || die "iOS UI build is blocked by the selected Xcode toolchain"
fi
require_build_free_space "ui-$lane" \
  || die "$platform $lane storage preflight failed before build or target launch"
if [[ "$lane" == "benchmark" || "$lane" == "perf" ]]; then
  # Timing lanes: the summarizer would reject a run on a loaded host afterwards;
  # refuse before the build instead.
  require_quiet_host "ui-$platform-$lane" \
    || die "$platform $lane needs a quiet host (load within 2x cores, no memory pressure)"
fi
if [[ "$platform" == "macos" && "$lane" == "benchmark" ]]; then
  # The recorder labels macOS benchmark records with the registry's canonical
  # profile; refuse before the build on any other Mac.
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" verify-hardware --platform macos \
    || die "non-canonical host; benchmark records are not publishable"
  # The benchmark's validation imports numpy: fail before the build and the run, not after.
  require_numpy_python
fi

if [[ "$platform" == "macos" && "$lane" == "benchmark" && ",${modes}," == *",clone,"* ]]; then
  mac_test_clone_fixture_current \
    || die "benchmark clone reference is stale; run: scripts/macos_test.sh models ensure"
fi
# AUD-09: full smoke and the localization walk read the benchmark clone voice
# (test01, test02) but never create it, so a store without it stops here, before
# the build and before the app changes anything.
if [[ "$platform" == "macos" && ( "$lane" == "localization" || "$lane" == "auto-language" \
    || ( "$lane" == "smoke" && -z "$scenario_argument" ) ) ]]; then
  mac_test_clone_fixture_current \
    || die "absent fixture: macOS $lane needs the benchmark clone voice $MAC_TEST_CLONE_VOICE_NAME in the debug store and never creates it; run: scripts/macos_test.sh models ensure"
fi

command -v xcodebuild >/dev/null 2>&1 || die "xcodebuild not found"
[[ -d "$PROJECT" ]] || die "missing $PROJECT (run ./scripts/regenerate_project.sh)"
ensure_project_regenerated
if [[ "$platform" == "macos" ]]; then
  ensure_spm_resolved "$QVOICE_SCRATCH_PACKAGE_RESOLUTION" \
    "$QVOICE_XCODE_SOURCE_PACKAGES" ui-macos VocelloMacUI Release \
    'platform=macOS,arch=arm64'
else
  ios_scheme=VocelloiOSUI
  [[ -z "$candidate_evidence" ]] || ios_scheme=VocelloiOSCandidateUI
  ensure_spm_resolved "$QVOICE_SCRATCH_PACKAGE_RESOLUTION" \
    "$QVOICE_XCODE_SOURCE_PACKAGES" ui-ios "$ios_scheme" Release \
    'generic/platform=iOS'
fi

timestamp="$(date -u +%Y%m%d-%H%M%S)"
nonce="$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-8)"
run_id="${platform}-xcui-${lane}-${timestamp}-${nonce}"
[[ "$scenario_argument" != "history-transcript" ]] || run_id="ios-xcui-history-transcript-${timestamp}-${nonce}"
[[ -z "$candidate_evidence" ]] || run_id="ios-xcui-candidate-smoke-${timestamp}-${nonce}"
audit_source_id=""
if [[ "$lane" == "control-audit" ]]; then
  audit_source_id="$(python3 "$ROOT_DIR/scripts/tree_fingerprint.py" --root "$ROOT_DIR")" \
    || die "could not fingerprint the complete control-audit source tree"
  [[ "$audit_source_id" =~ ^[0-9a-f]{64}$ ]] || die "control-audit source fingerprint is invalid"
fi
out="$QVOICE_ARTIFACTS_UI_TESTS/$platform/$run_id"
result="$out/result.xcresult"
mkdir -p "$out"
# Every lane runs unattended and can outlast the display-sleep timer; a
# benchmark that loses its visible window mid-matrix changes what it measures
# (window compositing is ~23% of the macOS take, OPTIMIZATION.md §K), and the
# host sleeping kills a device run outright. caffeinate follows this process.
caffeinate -dimsuw $$ &
step_ledger="$out/required-steps.json"
step_workflow="ui-$platform-$lane"
[[ "$scenario_argument" != "history-transcript" ]] || step_workflow="ui-ios-history-transcript"
[[ "$scenario_argument" != "update-models" ]] || step_workflow="ui-ios-update-models"
[[ "$scenario_argument" != "startup-retry" ]] || step_workflow="ui-ios-startup-retry"
[[ "$scenario_argument" != "background-warmup" ]] || step_workflow="ui-ios-background-warmup"
[[ "$scenario_argument" != "record-then-play" ]] || step_workflow="ui-ios-record-then-play"
[[ "$scenario_argument" != "studio-layout" ]] || step_workflow="ui-ios-studio-layout"
[[ "$platform" != "ios" || "$scenario_argument" != "long-form" ]] || step_workflow="ui-ios-long-form"
[[ -z "$candidate_evidence" ]] || step_workflow="ui-ios-candidate-smoke"
if [[ "$lane" == "control-audit" && ( "$control_scenario" == "generation" || "$control_scenario" == "all" ) ]]; then
  step_workflow="ui-ios-control-audit-generation"
fi
required_steps_init "$step_ledger" "$step_workflow" "$run_id"
started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf '%s\n' "$started_at" >"$out/started-at.txt"
printf '%s\n' "${label:-$run_id}" >"$out/label.txt"

write_run_metadata() {
  local status="$1" finished_at="${2:-}" exit_code="${3:-}"
  python3 "$UI_LANE_DATA" run-metadata "$out/run.json" "$platform" "$lane" "$run_id" "$modes" "$lengths" \
    "$warm" "${label:-$run_id}" "$started_at" "$finished_at" "$status" "$exit_code" \
    "$audit_source_id" "$control_scenario" "$control_resume" "$control_resume_run_ids" \
    "$control_resume_take_start" "$control_take_limit" "$candidate_evidence" "$scenario_argument"
}

run_finalized=0
write_run_metadata running
if (( retain_result == 1 )); then
  printf '{"schemaVersion":1,"pinned":true,"reason":"explicit-ui-campaign-retention"}\n' \
    >"$out/retention-pin.json"
fi
record_early_failure() {
  local status=$?
  trap - EXIT
  set +e
  write_test_summary || true
  required_steps_finalize "$step_ledger" >"$out/required-steps-finalization.log" 2>&1 || true
  write_run_metadata failed "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$status"
  record_lane_ledger
  exit "$status"
}
# One classified line per finished run in build/artifacts/diagnostics/lane-ledger.jsonl
# (audit P1-1); recording never changes the lane's exit status.
record_lane_ledger() {
  python3 "$ROOT_DIR/scripts/lane_ledger.py" record "$out" >&2 2>/dev/null || true
}
trap record_early_failure EXIT
required_step_run "$step_ledger" source-provenance \
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" snapshot \
  --output "$out/benchmark-source.json" --crash-scope none >/dev/null \
  || die "could not capture pre-run source provenance"

if [[ "$lane" == "control-audit" ]]; then
  required_step_run "$step_ledger" control-inventory \
    python3 "$ROOT_DIR/scripts/ios_control_audit.py" validate \
      --output "$out/control-inventory-validation.json" \
    >"$out/control-inventory-validator.log" 2>&1 \
    || die "iOS control inventory is not source/test complete"
  required_step_run "$step_ledger" control-plan \
    python3 "$ROOT_DIR/scripts/ios_control_audit.py" generate-plan \
      --source-identity "$audit_source_id" \
      --output "$out/control-audit-plan.json" \
    >"$out/control-plan-generator.log" 2>&1 \
    || die "could not generate the source-bound iOS control audit plan"
  if [[ -n "$control_resume" ]]; then
    control_resume_root="$QVOICE_ARTIFACTS_UI_TESTS/ios/$control_resume"
    python3 "$ROOT_DIR/scripts/ios_control_audit.py" prepare-resume \
      --run-metadata "$control_resume_root/run.json" \
      --prior-plan "$control_resume_root/control-audit-plan.json" \
      --source-identity "$audit_source_id" \
      --current-plan "$out/control-audit-plan.json" \
      --scenario "$control_scenario" \
      --observations "$control_resume_root/control-observations.jsonl" \
      --correlation "$control_resume_root/control-audit-generation-correlation.json" \
      --state-output "$out/control-resume-state.json" \
      --observations-output "$out/control-observations-prior.jsonl" \
      >"$out/control-resume-validation.log" 2>&1 \
      || die "--resume rejected: prior run identity does not match this source and plan"
    control_resume_take_start="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["takeStart"])' "$out/control-resume-state.json")"
    control_resume_run_ids="$(python3 -c 'import json,sys; print(",".join(json.load(open(sys.argv[1]))["resumeRunIDs"]))' "$out/control-resume-state.json")"
    write_run_metadata running
  fi
  required_step_run "$step_ledger" control-plan-encoding \
    python3 "$ROOT_DIR/scripts/ios_control_audit.py" encode-plan \
      --plan "$out/control-audit-plan.json" \
      --output "$out/control-audit-plan.zlib.b64" \
    >"$out/control-plan-encoder.log" 2>&1 \
    || die "could not encode the immutable control-audit plan"
fi

export_attachments() {
  [[ -d "$result" ]] || { warn "missing XCUITest result bundle"; return 2; }
  attachments_attempted=1
  local export_status=0
  if python3 "$UI_LANE_DATA" export-attachments "$result" "$out/attachments" >"$out/attachments.log" 2>&1
  then
    # Readable-named images and an index for review; never fails the run.
    python3 "$UI_LANE_DATA" index-screenshots "$out/attachments" "$out/screenshots" \
      >>"$out/attachments.log" 2>&1 || warn "could not index screenshots (see $out/attachments.log)"
    return 0
  else
    export_status=$?
    warn "could not export xcresult attachments (see $out/attachments.log)"
    return "$export_status"
  fi
}

# Advisory only: an undecided mic/speech TCC grant means macOS can raise a
# system permission dialog mid-run. Warn so the operator settles the grant once
# (docs/reference/macos-app-guide.md); never blocks the lane. Degrades
# gracefully when the terminal lacks Full Disk Access to read the TCC database.
# Known limitation: this checks row EXISTENCE for the bundle id only — TCC keys
# grants to bundle id + code identity, so a row left by another identity (an ad
# hoc build, the installed release) does not match the lane's app, and a prompt
# can still appear once despite a decided row. The lane's app is signed with the
# development identity, so one answer then lasts across rebuilds.
# Whether the benchmark lane arms played-audio capture (PC-01). The runner needs
# its own System Audio Recording grant; on macOS 27 the first process tap raises
# that prompt and blocks the runner until it is answered, so an unattended run
# would stall and fail its capture take. QVOICE_MAC_BENCH_PLAYBACK_CAPTURE picks:
# auto (default) arms capture unless the TCC database shows no grant, on always
# arms it, off never does. Unarmed, takes pace and play out exactly the same and
# the record simply carries no capture evidence.
mac_bench_playback_capture_enabled() {
  local mode="${QVOICE_MAC_BENCH_PLAYBACK_CAPTURE:-auto}" rows
  case "$mode" in
    on) return 0 ;;
    off)
      note "playback capture off (QVOICE_MAC_BENCH_PLAYBACK_CAPTURE=off): the record carries no capture evidence"
      return 1 ;;
    auto) ;;
    *) die "QVOICE_MAC_BENCH_PLAYBACK_CAPTURE must be auto, on or off (got '$mode')" ;;
  esac
  if rows="$(sqlite3 -readonly "$HOME/Library/Application Support/com.apple.TCC/TCC.db"       "SELECT auth_value FROM access WHERE service='kTCCServiceAudioCapture' AND client='com.qwenvoice.app.uitests.xctrunner';"       2>/dev/null)"; then
    if [[ "$rows" != *2* ]]; then
      note "playback capture off: the UI test runner has no System Audio Recording grant (docs/reference/macos-app-guide.md); the record carries no capture evidence"
      return 1
    fi
    return 0
  fi
  warn "cannot read the TCC database to confirm the runner's System Audio Recording grant; capture stays armed, and without the grant macOS 27 prompts at the first captured take and blocks the runner until it is answered (QVOICE_MAC_BENCH_PLAYBACK_CAPTURE=off skips capture)"
  return 0
}

# Played-audio capture (PC-01). Xcode signs the generated XCTRunner app with
# the App Sandbox on, which blocks both the process tap and every write under
# build/artifacts (the coordinator's files silently never appear). The lane
# therefore adds the usage string and re-signs the runner without entitlements,
# using the stable Apple Development identity when the keychain has one so the
# System Audio Recording grant's designated requirement survives rebuilds; an
# ad-hoc signature binds that grant to one code hash and every rebuild of the
# test bundle voids it. Creating a process tap never prompts on macOS 26 (the
# grant is added by hand once); macOS 27 prompts at the first tap, and one
# Autoriser on the re-signed runner lasts (docs/reference/macos-app-guide.md).
prepare_runner_for_playback_capture() {
  local runner="$MAC_DERIVED/Build/Products/Release/VocelloMacUITests-Runner.app"
  local plist="$runner/Contents/Info.plist"
  local usage="The Vocello UI benchmark records the audio the app renders, as evidence."
  if [[ ! -f "$plist" ]]; then
    warn "runner Info.plist not found; playback capture evidence will be unavailable"
    return 0
  fi
  if ! /usr/libexec/PlistBuddy -c "Print :NSAudioCaptureUsageDescription" "$plist" >/dev/null 2>&1 \
      && ! /usr/libexec/PlistBuddy -c "Add :NSAudioCaptureUsageDescription string \"$usage\"" "$plist"; then
    warn "could not add the audio-capture usage string to the runner; playback capture evidence will be unavailable"
    return 0
  fi
  local identity
  identity="$(resolve_dev_signing_identity)"
  if ! codesign --force --sign "$identity" "$runner" >/dev/null 2>&1; then
    warn "could not re-sign the UI test runner; playback capture evidence will be unavailable"
    return 0
  fi
  if codesign -d --entitlements - "$runner" 2>/dev/null | grep -q 'com.apple.security.app-sandbox'; then
    warn "UI test runner is still sandboxed after re-signing; playback capture evidence will be unavailable"
    return 0
  fi
  if [[ "$identity" == "-" ]]; then
    note "runner re-signed ad hoc (no Apple Development identity): the System Audio Recording grant binds to this build's code hash and must be redone after every rebuild"
  else
    note "runner re-signed with '$identity' (sandbox off): the System Audio Recording grant follows the identity across rebuilds"
  fi
  # The unsandboxed runner can write the benchmark's current-take file itself
  # instead of relaying it through the log (audit #31); a sandboxed one relays.
  if [[ "$lane" == "benchmark" ]]; then
    export TEST_RUNNER_QVOICE_MAC_BENCH_DIRECT_MANIFEST=1
  fi
}

# A build-for-testing interrupted between Xcode's Info.plist rewrite and its
# CodeSign step (2026-09-15: a lane killed a few seconds into its build) left
# the runner with a plist newer than its signature; the next incremental build
# rewrote the plist again without re-signing, the source fingerprint then made
# every later lane skip the build, and launchd refused to spawn the runner
# ("Runningboard has returned error 5", "Launchd job spawn failed") with zero
# tests executed. Every lane therefore verifies the runner before using it and
# repairs an invalid signature in place with the same identity the capture path
# uses; the fingerprint marker is dropped so the next lane rebuilds it outright.
ensure_mac_runner_signature() {
  local runner="$MAC_DERIVED/Build/Products/Release/VocelloMacUITests-Runner.app"
  [[ -d "$runner" ]] || return 0
  codesign --verify --deep --strict "$runner" >/dev/null 2>&1 && return 0
  warn "UI test runner signature is invalid (interrupted build); re-signing it in place"
  rm -f "$MAC_DERIVED/.vocello-ui-build-fingerprint"
  local identity
  identity="$(resolve_dev_signing_identity)"
  if ! codesign --force --sign "$identity" "$runner" >/dev/null 2>&1 \
      || ! codesign --verify --deep --strict "$runner" >/dev/null 2>&1; then
    die "could not repair the UI test runner signature; delete $runner and rerun the lane"
  fi
}

# Xcode's incremental build-for-testing can relink and re-sign the candidate test
# bundle without re-sealing the XCTRunner wrapper around it (2026-10-25, run
# ios-xcui-candidate-smoke-20261025-170520-043a66ef: "a sealed resource is missing
# or invalid"), and devicectl would then refuse the runner. A wrapper that fails
# verification is re-sealed the way Xcode's own CodeSign step seals it: the
# certificate that signed the bundle inside it, the test target's entitlements.
ensure_ios_candidate_runner_signature() {
  local runner="$1"
  ensure_ios_runner_signature "$runner" "VocelloiOSCandidateUITests"
}

# Parameterized iOS XCTRunner signature check/re-seal for VocelloiOSUITests,
# VocelloiOSPurchaseUITests and VocelloiOSCandidateUITests (2026-10-25: Xcode's
# incremental build-for-testing can relink the plugin without re-sealing the
# XCTRunner wrapper around it).
ensure_ios_runner_signature() {
  local runner="$1" bundle="${2:-VocelloiOSUITests}"
  [[ -d "$runner" ]] || return 1
  codesign --verify --deep --strict "$runner" >/dev/null 2>&1 && return 0
  local plugin="$runner/PlugIns/${bundle}.xctest"
  local xcent="$IOS_DERIVED/Build/Intermediates.noindex/QwenVoice.build/Release-iphoneos/${bundle}.build/${bundle}.xctest.xcent"
  local certs identity
  certs="$(mktemp -d)"
  (cd "$certs" && codesign -d --extract-certificates "$plugin") >/dev/null 2>&1
  identity="$(openssl x509 -inform DER -in "$certs/codesign0" -noout -fingerprint -sha1 2>/dev/null \
    | sed 's/.*=//; s/://g')"
  rm -rf "$certs"
  [[ -n "$identity" && -f "$xcent" ]] || { echo "cannot re-seal $bundle runner: no signing certificate or entitlements"; return 1; }
  echo "re-sealing $bundle runner wrapper with the test bundle's certificate $identity"
  codesign --force --sign "$identity" --entitlements "$xcent" --timestamp=none \
    --generate-entitlement-der "$runner" && codesign --verify --deep --strict "$runner"
}

# The identity the macOS lanes sign their app, test bundle and runner with: the development
# identity (scripts/lib/dev_signing.sh), ad hoc ("-") when the keychain has none.
mac_lane_signing_identity() {
  local identity
  identity="$(resolve_dev_signing_identity)"
  printf '%s\n' "${identity:--}"
}

# Whether this run reaches Speech Recognition, which has no fixture: the full smoke lane and
# the smoke scenarios that open a reference or save a voice.
mac_lane_requests_speech_recognition() {
  [[ "$lane" == "smoke" ]] || return 1
  [[ -z "$scenario_argument" || "$scenario_argument" == "design-enrollment" \
      || "$scenario_argument" == "design-reuse" \
      || "$scenario_argument" == "clone-reference" ]]
}

mac_ui_preflight() {
  local tcc_db="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
  local svc rows automation console
  # An ad hoc signed lane app is asked for Speech Recognition again after every rebuild, and the
  # dialog covers the window until someone answers it (BKL-19). A run that reaches it cannot
  # finish unattended, so it stops here, before the build, unless someone is there to answer.
  if [[ "$(mac_lane_signing_identity)" == "-" ]]; then
    if mac_lane_requests_speech_recognition && [[ "${QVOICE_UI_ALLOW_ADHOC_SIGNING:-0}" != "1" ]]; then
      die "ui-preflight: no Apple Development signing identity, so the lane's app would be signed ad hoc and macOS would ask for Speech Recognition after every rebuild, covering the window mid-run. Install one (Xcode, Settings, Accounts, Manage Certificates) or set QWENVOICE_DEV_SIGNING_IDENTITY; QVOICE_UI_ALLOW_ADHOC_SIGNING=1 runs it attended, with someone to answer the dialog"
    fi
    warn "ui-preflight: no Apple Development signing identity; the lane's app is signed ad hoc and its privacy grants last one build (docs/reference/macos-app-guide.md)"
  fi
  # XCUITest drives the app through macOS Automation Mode. Where enabling it
  # needs authentication, an unattended run times out "enabling automation
  # mode" after the build instead of testing; a locked session cannot be
  # driven at all. Both fail here, before the build (docs/reference/macos-app-guide.md).
  automation="$(automationmodetool 2>/dev/null || true)"
  if [[ "$automation" == *"Automation Mode is disabled"* && "$automation" == *"requires user authentication"* ]]; then
    die "ui-preflight: macOS Automation Mode is off and needs authentication to turn on, so XCUITest would time out; run once on this Mac: sudo automationmodetool enable-automationmode-without-authentication"
  fi
  console="$(ioreg -n Root -d1 -a 2>/dev/null | plutil -extract IOConsoleUsers xml1 -o - - 2>/dev/null || true)"
  if [[ "$console" == *"<key>CGSSessionScreenIsLocked</key>"*"<true/>"* ]]; then
    die "ui-preflight: the login session is locked; XCUITest needs an unlocked session for the whole run"
  fi
  for svc in kTCCServiceMicrophone kTCCServiceSpeechRecognition; do
    if ! rows="$(sqlite3 -readonly "$tcc_db" \
        "SELECT auth_value FROM access WHERE service='$svc' AND client='com.qwenvoice.app';" \
        2>/dev/null)"; then
      note "ui-preflight: TCC database unreadable (no Full Disk Access) — cannot verify $svc"
      continue
    fi
    if [[ -z "$rows" ]]; then
      warn "ui-preflight: no $svc decision recorded for com.qwenvoice.app — a system permission dialog may appear mid-run; settle it once (docs/reference/macos-app-guide.md). Note: a row keyed to another code identity (an ad hoc build, the installed release) still prompts once for this one."
    fi
  done
  # Played-audio capture (PC-01): the XCUITest runner taps the app's output and
  # needs one System Audio Recording grant of its own. Without it the benchmark
  # lane runs unarmed under the default auto setting and its record carries no
  # capture evidence; an armed benchmark run without the grant fails its
  # played-audio gate (a silent or missing planned capture).
  if [[ "$lane" == "benchmark" || "$lane" == "smoke" ]]; then
    if ! rows="$(sqlite3 -readonly "$tcc_db" \
        "SELECT auth_value FROM access WHERE service='kTCCServiceAudioCapture' AND client='com.qwenvoice.app.uitests.xctrunner';" \
        2>/dev/null)"; then
      note "ui-preflight: TCC database unreadable (no Full Disk Access) — cannot verify kTCCServiceAudioCapture"
    elif [[ -z "$rows" ]]; then
      warn "ui-preflight: no System Audio Recording decision for com.qwenvoice.app.uitests.xctrunner — the benchmark lane runs without capture; grant it once (macOS 27 prompts at the first captured take; docs/reference/macos-app-guide.md)"
    fi
  fi
  return 0
}

# Per-test verdict summary parsed from the xcodebuild log into a compact
# sidecar next to run.json (run.json's schema stays untouched).
write_test_summary() {
  # One writer for every lane (scripts/lib/xctest_summary.py); the macOS unit lane
  # uses the same module, so triage reads a single test-results.json shape.
  # `--expect-lane-tests` (the passing run's last summary) also requires the lane's
  # expected tests; the collectors of a failed or interrupted run never pass it.
  [[ -f "$out/xcodebuild.log" ]] || { warn "missing XCUITest log"; return 2; }
  local expected_lane="" requested="" spec
  if [[ "${1:-}" == "--expect-lane-tests" ]]; then
    expected_lane="$(expected_test_lane)"
    if [[ -z "$expected_lane" && -z "${candidate_evidence:-}" && "${only_test:-}" == */*/* ]]; then
      requested="${only_test#*/}"
      if [[ "$platform" == ios ]]; then
        requested=""
        for spec in "${test_selection_args[@]}"; do
          requested+="${requested:+,}${spec#*/}"
        done
      fi
    fi
  fi
  python3 "$ROOT_DIR/scripts/lib/xctest_summary.py" "$out/xcodebuild.log" "$out/test-results.json" --require-complete --selection "$requested" \
    ${expected_lane:+--expect-lane "$expected_lane" --expect-config "$ROOT_DIR/config/ui-lane-tests.json"}
}

# The lane of config/ui-lane-tests.json a full run must satisfy (audit T10): a
# deleted or skipped journey still ends with a consistent log, so full macOS and
# iOS runs check which tests ran. A --scenario or --preinstalled-candidate run
# is a subset by design and names no lane.
expected_test_lane() {
  [[ -z "${scenario_argument:-}" && -z "${candidate_evidence:-}" ]] || return 0
  if [[ "$platform" == "macos" ]]; then
    case "$lane" in
      smoke|perf|benchmark) printf 'macos-%s\n' "$lane" ;;
    esac
  elif [[ "$platform" == "ios" ]]; then
    case "$lane" in
      smoke|localization|perf|benchmark) printf 'ios-%s\n' "$lane" ;;
    esac
  fi
}

# The crash marker is stamped by arm_mac_crash_marker right before the app
# is launched for the test (after build-for-testing), so a report written by
# the build step or an earlier session can never count against this run.
mac_crash_marker="$out/.mac-crash-marker"

arm_mac_crash_marker() {
  touch "$mac_crash_marker"
}

# Returns non-zero and records the reports; the ledger step that wraps this
# function owns the verdict and the caller dies with the recorded status. The
# delta holds the app's crash, hang and spin reports, read after a short settle
# time (scripts/lib/shared.sh, mac_new_diagnostic_reports).
check_mac_crash_delta() {
  local new
  [[ -f "$mac_crash_marker" ]] || { echo "crash marker was never armed" >"$out/new-crashes.txt"; return 1; }
  new="$(mac_new_diagnostic_reports "$mac_crash_marker" 2>"$out/crash-delta.log")" \
    || { echo "could not inspect macOS crash reports" >"$out/new-crashes.txt"; return 1; }
  [[ -z "$new" ]] || { printf '%s\n' "$new" >"$out/new-crashes.txt"; return 1; }
  return 0
}

check_ios_crash_delta() {
  snapshot_ios_crashes "$out/crashes-after" || return 1
  local new_crashes
  new_crashes="$(comm -13 "$out/crashes-before/hashes.txt" "$out/crashes-after/hashes.txt" || true)"
  [[ -z "$new_crashes" ]] \
    || { printf '%s\n' "$new_crashes" >"$out/new-crashes.txt"; return 1; }
}

process_executable_path() {
  local pid="$1" path=""
  if command -v lsof >/dev/null 2>&1; then
    path="$(lsof -a -p "$pid" -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
  fi
  if [[ -z "$path" ]]; then
    path="$(ps -p "$pid" -o comm= 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  fi
  printf '%s' "$path"
}

path_is_one_of() {
  local candidate="$1"
  shift
  local expected
  for expected in "$@"; do
    [[ "$candidate" == "$expected" ]] && return 0
  done
  return 1
}

terminate_owned_processes() {
  local name="$1"
  shift
  local -a expected=("$@") pids=()
  local pid path alive candidates
  candidates="$(pgrep -x "$name" 2>/dev/null || true)"
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    path="$(process_executable_path "$pid")"
    path_is_one_of "$path" "${expected[@]}" \
      || die "cannot establish exclusive $name ownership: PID $pid uses ${path:-an unknown executable}, not the exact XCUITest build product"
    pids+=("$pid")
  done <<<"$candidates"
  ((${#pids[@]} > 0)) || return 0

  kill "${pids[@]}" 2>/dev/null || true
  for _ in {1..40}; do
    alive=false
    for pid in "${pids[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        path="$(process_executable_path "$pid")"
        if [[ -z "$path" ]] && ! kill -0 "$pid" 2>/dev/null; then
          continue
        fi
        path_is_one_of "$path" "${expected[@]}" \
          || die "$name PID $pid changed identity while waiting for termination"
        alive=true
      fi
    done
    $alive || return 0
    sleep 0.1
  done

  for pid in "${pids[@]}"; do
    if kill -0 "$pid" 2>/dev/null; then
      path="$(process_executable_path "$pid")"
      if [[ -z "$path" ]] && ! kill -0 "$pid" 2>/dev/null; then
        continue
      fi
      path_is_one_of "$path" "${expected[@]}" \
        || die "$name PID $pid changed identity before forced termination"
      kill -9 "$pid" 2>/dev/null || true
    fi
  done
  for _ in {1..20}; do
    alive=false
    for pid in "${pids[@]}"; do
      kill -0 "$pid" 2>/dev/null && alive=true
    done
    $alive || return 0
    sleep 0.1
  done
  die "could not retire the owned $name process"
}

terminate_macos_app() {
  terminate_owned_processes Vocello "$MAC_APP_EXECUTABLE"
}

# A refresh can write install metadata even with updates disabled. Keep it
# in the same private profile as the test's History, WAVs and diagnostics.
prepare_long_form_profile() {
  local profile="$1/long-form-profile"
  mkdir -m 700 "$profile" || return 1
  mkdir -m 700 "$profile/models" || return 1
  long_form_models_dir="$profile/models"
  python3 "$UI_LANE_DATA" long-form-model "$(debug_models_dir)" "$long_form_models_dir"
}

prepare_design_reuse_profile() {
  local profile="$1/design-reuse-profile"
  mkdir -m 700 "$profile" || return 1
  mkdir -m 700 "$profile/models" || return 1
  design_reuse_models_dir="$profile/models"
  python3 "$UI_LANE_DATA" design-reuse-models "$(debug_models_dir)" "$design_reuse_models_dir"
}

retire_long_form_models() {
  local owned="${long_form_models_dir:-}"
  [[ -n "$owned" ]] || return 0
  [[ "$owned" == "$out/long-form-profile/models" && ! -L "$out" &&
     ! -L "$out/long-form-profile" && ! -L "$owned" ]] || return 1
  rm -rf "$owned"
}

cleanup_macos_run() {
  # A failed ownership check must not suppress cleanup of the temporary copy.
  local status=0
  (terminate_macos_app) || status=$?
  if [[ -n "${design_reuse_models_dir:-}" ]]; then
    [[ "$design_reuse_models_dir" == "$out/design-reuse-profile/models" && ! -L "$out" &&
       ! -L "$out/design-reuse-profile" && ! -L "$design_reuse_models_dir" ]] || return 1
    rm -rf "$design_reuse_models_dir" || return 1
  fi
  retire_long_form_models || return 1
  (( status == 0 )) || return "$status"
  rm -f "$MAC_TAKE_MANIFEST" "$MAC_TAKE_MANIFEST.next"
}

collect_ui_evidence() {
  if (( candidate_collection_needed == 1 && candidate_collection_attempted == 0 )); then
    candidate_collection_attempted=1
    ui_finalization_step candidate-forensics collect_candidate_forensics
    attachments_attempted=1
  fi
  if [[ "$platform" == "macos" ]] && (( ui_test_attempted == 1 && mac_crash_delta_attempted == 0 )); then
    mac_crash_delta_attempted=1
    ui_finalization_step crash-delta required_step_run "$step_ledger" crash-delta check_mac_crash_delta
  fi
  if (( ui_test_attempted == 1 )); then
    ui_finalization_step test-summary write_test_summary
    if (( attachments_attempted == 0 )); then
      ui_finalization_step attachments export_attachments
    fi
  fi
}

cleanup_ui_run() {
  local original=$? collection_status=0 status
  (( ${ui_primary_native_exit_code:-0} == 0 )) || original="$ui_primary_native_exit_code"
  trap - EXIT
  # Further signals must not interrupt bounded evidence/ownership cleanup and
  # erase the first signal's exit status.
  trap '' INT TERM
  set +e
  ui_finalize_collections || collection_status=$?
  status="$(ui_final_exit_status "$original" "$collection_status")"
  if (( run_finalized == 0 || status != 0 )); then
    (( status != 0 )) || status=1
    required_steps_finalize "$step_ledger" >"$out/required-steps-finalization.log" 2>&1 || true
    write_run_metadata failed "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$status" || true
  fi
  record_lane_ledger
  exit "$status"
}

trap cleanup_ui_run EXIT
trap 'exit 130' INT
trap 'exit 143' TERM


ios_probe() {
  python3 "$ROOT_DIR/scripts/lib/ios_coredevice_probe.py" probe
}

# iPhone Mirroring on this Mac breaks XCUITest on the phone even while CoreDevice
# reports it unlocked: black screenshots, a keyboard that never dismisses, no playback
# (RF-15 runs 221807, 222059 and 222344, 2026-10-24).
ios_mirroring_running() {
  pgrep -xq "iPhone Mirroring"
}

# The iPhone half of the UI readiness preflight (audit P1-2), recorded as the
# `ui-preflight` step before any crash snapshot or build: iPhone Mirroring must be
# closed, the paired phone reachable, in Developer Mode and unlocked, and a development team must
# sign the runner. Sets `device` and `team` for the lane. The Xcode iOS platform
# component is checked earlier, with the other host checks.
ios_ui_preflight() {
  local probe verdict
  if ios_mirroring_running; then
    warn "ui-preflight: iPhone Mirroring is open and interferes with direct XCUITest on the iPhone"
    return 1
  fi
  probe="$(ios_probe)" || { warn "ui-preflight: the CoreDevice probe failed"; return 1; }
  verdict="$(python3 -c '
import json, sys
p = json.load(sys.stdin)
if p.get("reachable") is not True or not p.get("identifier"):
    print("unreachable")
elif p.get("availableForDevelopment") is False:
    print("no-developer-mode")
elif (p.get("lock") or {}).get("deviceLocked") is True:
    print("locked")
elif (p.get("lock") or {}).get("deviceLocked") is None:
    print("lock-unknown " + p["identifier"])
else:
    print("ready " + p["identifier"])
' <<<"$probe")"
  case "$verdict" in
    ready\ *) device="${verdict#ready }" ;;
    lock-unknown\ *)
      device="${verdict#lock-unknown }"
      note "ui-preflight: CoreDevice does not report the lock state; keep the iPhone unlocked" ;;
    unreachable)
      warn "ui-preflight: the paired iPhone is not reachable through CoreDevice; unlock it and check the shared network or run scripts/ios_device.sh connection"
      return 1 ;;
    no-developer-mode)
      warn "ui-preflight: the paired iPhone is not available for development; turn Developer Mode on (Settings > Privacy & Security)"
      return 1 ;;
    *)
      warn "ui-preflight: the paired iPhone is locked; XCUITest needs it unlocked for the whole run"
      return 1 ;;
  esac
  if [[ "$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("transportType"))' <<<"$probe")" == localNetwork ]]; then
    note "ui-preflight: paired iPhone reachable over Wi-Fi (local network)"
  fi
  team="$(derive_team)" && [[ -n "$team" ]] || {
    warn "ui-preflight: no Apple Development team found; set QWENVOICE_DEVELOPMENT_TEAM"
    return 1
  }
  python3 "$ROOT_DIR/scripts/lib/ios_signing_identity.py" check --team "$team" >&2 || {
    warn "ui-preflight: no usable Apple Development signing identity for team $team"
    return 1
  }
  if [[ "$lane" == "benchmark" || ( "$lane" == "perf" && "$no_publish" -eq 0 ) ]]; then
    local hw_check
    hw_check="$(python3 - "$ROOT_DIR/benchmarks/hardware-profiles.json" "$probe" <<'PY'
import json, pathlib, sys
profiles = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("profiles", [])
canonical = next((p for p in profiles if p.get("platform") == "ios" and p.get("canonical")), None)
if not canonical:
    raise SystemExit(0)
probe = json.loads(sys.argv[2])
product_type = probe.get("productType")
expected = canonical.get("modelIdentifier")
if product_type and expected and product_type != expected:
    print(f"mismatch {product_type} != {expected} ({canonical.get('id')})")
PY
    )" || true
    if [[ "$hw_check" == mismatch\ * ]]; then
      warn "ui-preflight: paired iPhone is not the canonical benchmark profile (${hw_check#mismatch }); pass --no-publish for local-only perf runs"
      return 1
    fi
  fi
}

snapshot_ios_crashes() {
  local destination="$1" source="Library/Caches/Vocello/diagnostics/crashes"
  rm -rf "$destination"
  mkdir -p "$destination"
  if ! xcrun devicectl device copy from --device "$device" \
      --domain-type appDataContainer --domain-identifier "$BUNDLE_ID_IOS" \
      --source "$source" \
      --destination "$destination/pull" --timeout 30 --quiet \
      >"$destination/pull.log" 2>&1; then
    if device_path_is_missing "$destination/pull.log" "$source"; then
      : >"$destination/hashes.txt"
      return 0
    fi
    warn "could not collect the iPhone crash snapshot (see $destination/pull.log)"
    return 1
  fi
  while IFS= read -r -d '' crash; do
    relative="${crash#"$destination/pull/"}"
    hash="$(shasum -a 256 "$crash" | awk '{print $1}')"
    printf '%s  %s\n' "$hash" "$relative"
  done < <(find "$destination/pull" -type f -path '*/crashes/*' -print0 2>/dev/null) \
    | sort >"$destination/hashes.txt"
  # Crash gating needs the stable hashes, not another copy of the device's complete historical
  # diagnostics tree. Exact payload retrieval remains available through ios_device.sh crashes.
  rm -rf "$destination/pull"
}

pull_ios_run_diagnostics() {
  local device_id="$1" target_run_id="$2" destination="$3" log="$4"
  rm -rf "$destination"
  mkdir -p "$destination/$target_run_id"
  xcrun devicectl device copy from --device "$device_id" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID_IOS" \
    --source "Library/Caches/Vocello/diagnostics/$target_run_id" \
    --destination "$destination/$target_run_id" --timeout 60 --quiet \
    >"$log" 2>&1
}

pull_ios_model_download_diagnostics() {
  local device="$1" destination="$2"
  local support_root="model-download-acceptance"
  if [[ "${model_scenario:-}" == "upgrade" ]]; then
    support_root="model-upgrade-acceptance"
  fi
  local validation_status=0
  rm -rf "$destination"
  mkdir -p "$destination/trace/$run_id" "$destination/attempts/$run_id"
  : >"$out/model-download-diagnostics-pull.log"
  local journal
  for journal in trace attempts; do
    xcrun devicectl device copy from --device "$device" \
      --domain-type appDataContainer --domain-identifier "$BUNDLE_ID_IOS" \
      --source "Library/Application Support/Q-Voice/$support_root/diagnostics/model-downloads/$journal/$run_id" \
      --destination "$destination/$journal/$run_id" --timeout 60 --quiet \
      >>"$out/model-download-diagnostics-pull.log" 2>&1 \
      || return 1
  done
  python3 "$ROOT_DIR/scripts/check_ios_model_management.py" \
    --partition-prior-traces \
    --diagnostics "$destination" \
    --run-id "$run_id" \
    >>"$out/model-download-diagnostics-pull.log" 2>&1 \
    || return 1
  python3 - "$destination" "$ROOT_DIR/Sources/Resources/qwenvoice_production_model_catalog.json" "$model_scenario" "$ROOT_DIR/scripts" <<'PY' || validation_status=$?
import json, os, pathlib, sys

sys.path.insert(0, sys.argv[4])
from check_ios_model_management import duplicate_byte_allowance

root = pathlib.Path(sys.argv[1])
catalog = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
scenario = sys.argv[3]
shared_component_bytes = sum(
    file.get("byteCount", 0)
    for component in catalog.get("sharedComponents", [])
    for file in component.get("contentIdentity", {}).get("files", [])
)
if shared_component_bytes <= 0:
    raise SystemExit("production catalog is missing shared-component byte identities")

# Upper bound mirrors ModelDownloadDiagnosticsStore.maxRetainedRecords (200), sized
# for a chunked three-artifact lifecycle's per-range task metrics; the two move together.
legacy_files = sorted(root.glob("*.json"))
journals = sorted(root.glob("**/attempts/**/*.jsonl"))
records = [json.loads(path.read_text(encoding="utf-8")) for path in legacy_files]
for journal in journals:
    for line_number, line in enumerate(journal.read_text(encoding="utf-8").splitlines(), start=1):
        if not line.strip():
            continue
        try:
            records.append(json.loads(line))
        except json.JSONDecodeError as error:
            raise SystemExit(
                f"malformed compact diagnostic journal {journal}:{line_number}: {error}"
            ) from error

record_count = len(records)
if record_count < 1 or record_count > 200:
    raise SystemExit(f"expected 1-200 compact diagnostic records, found {record_count}")
if sum(path.stat().st_size for path in legacy_files + journals) > 5 * 1024 * 1024:
    raise SystemExit("model-download diagnostics exceed the 5 MiB retention contract")
if scenario != "acceptance":
    raise SystemExit(0)
successes = sorted(
    (
        record for record in records
        if record.get("kind") == "success" and record.get("finalIntegrity") is True
    ),
    key=lambda value: value.get("capturedAtUTC", ""),
)
if len(successes) < 3:
    raise SystemExit(
        "the three-artifact lifecycle requires at least three final-integrity successes; "
        f"found {len(successes)}"
    )
terminal_times = sorted(
    record.get("capturedAtUTC", "") for record in records
    if record.get("kind") in {"success", "failure"}
)

validated = []
for success in successes[-3:]:
    success_time = success.get("capturedAtUTC", "")
    prior = [time for time in terminal_times if time < success_time]
    lower_bound = prior[-1] if prior else ""
    window = [
        record for record in records
        if lower_bound < record.get("capturedAtUTC", "") <= success_time
    ]
    metrics = [
        record for record in window
        if record.get("kind") == "task-metrics" and record.get("relativePath")
    ]
    expected = int(success.get("expectedBytes", 0) or 0)
    wire = int(success.get("wireBytes", 0) or 0)
    reused = int(success.get("reusedBytes", 0) or 0)
    duplicate = int(success.get("duplicateBytes", 0) or 0)
    protocols = sorted(success.get("protocols") or [])
    if expected <= 0 or not protocols:
        raise SystemExit("a selected success is missing complete transfer metrics")
    # Model payload never rides cellular: the download session excludes it, so
    # any cellular payload transfer means the Wi-Fi pin regressed (or Wi-Fi
    # Assist found a new route around it).
    cellular_payload = [record for record in metrics if record.get("cellular") is True]
    if cellular_payload:
        raise SystemExit(
            f"{len(cellular_payload)} payload transfer(s) rode cellular; model "
            "downloads must stay pinned to Wi-Fi"
        )
    # Crawl gate: sustained sub-floor payload throughput is the autonomous
    # stand-in for the observed "download slows to a crawl" failure. The floor
    # is deliberately far below healthy Wi-Fi (tens of MB/s) so only genuine
    # collapse fails; override with QVOICE_IOS_DOWNLOAD_MIN_MBPS.
    floor_mbps = float(os.environ.get("QVOICE_IOS_DOWNLOAD_MIN_MBPS", "2"))
    network_seconds = success.get("networkSeconds") or 0
    artifact_mbps = (wire / network_seconds / 1_000_000) if network_seconds > 0 else None
    transfer_rates = sorted(
        record.get("transferredBytes", 0) / record["durationSeconds"] / 1_000_000
        for record in metrics
        if record.get("durationSeconds", 0) > 0
    )
    if artifact_mbps is not None and artifact_mbps < floor_mbps:
        raise SystemExit(
            f"payload throughput collapsed: {artifact_mbps:.2f} MB/s over "
            f"{network_seconds:.0f}s network window (floor {floor_mbps} MB/s); "
            f"slowest transfer {transfer_rates[0]:.2f} MB/s" if transfer_rates
            else f"payload throughput collapsed: {artifact_mbps:.2f} MB/s (floor {floor_mbps} MB/s)"
        )
    # The downloader reports all durable preexisting bytes explicitly: shared
    # component files, already-verified staging, and recovered chunk ranges. The
    # equality is therefore exact even after cancel/relaunch recovery. A file-level
    # retry may meter duplicate network bytes within one 128 MiB range; a range-level
    # retry only its own recorded rangeLength (scripts/check_ios_model_management.py).
    if wire + reused != expected + duplicate:
        raise SystemExit(
            "catalog byte accounting is not exact: "
            f"wire={wire} reused={reused} expected={expected} duplicate={duplicate}"
        )
    try:
        max_overage = duplicate_byte_allowance(success, records)
    except ValueError as error:
        raise SystemExit(f"range-retry evidence cannot bound duplicate wire bytes: {error}") from error
    if duplicate > max_overage:
        raise SystemExit(
            "duplicate wire bytes exceed the recorded retry allowance: "
            f"duplicate={duplicate} allowance={max_overage} "
            f"retryCount={success.get('retryCount', 0)} "
            f"rangeRetryCount={success.get('rangeRetryCount', 0)}"
        )
    validated.append({
        "capturedAtUTC": success_time,
        "finalIntegrity": True,
        "expectedBytes": expected,
        "wireBytes": wire,
        "reusedVerifiedBytes": reused,
        "duplicateBytes": duplicate,
        "retryCount": success.get("retryCount", 0),
        "rangeRetryCount": success.get("rangeRetryCount", 0),
        "duplicateAllowanceBytes": max_overage,
        "protocols": protocols,
        "thermalState": success.get("thermalState"),
        "networkSeconds": success.get("networkSeconds"),
        "verificationSeconds": success.get("verificationSeconds"),
        "installationSeconds": success.get("installationSeconds"),
        "payloadMBPerSecond": round(artifact_mbps, 3) if artifact_mbps is not None else None,
        "slowestTransferMBPerSecond": round(transfer_rates[0], 3) if transfer_rates else None,
        "medianTransferMBPerSecond": round(transfer_rates[len(transfer_rates) // 2], 3) if transfer_rates else None,
        "throughputFloorMBPerSecond": floor_mbps,
    })

if sum(1 for entry in validated if entry["reusedVerifiedBytes"] >= shared_component_bytes) < 2:
    raise SystemExit(
        "the three-artifact lifecycle must observe shared-component reuse on at "
        "least two artifacts"
    )
summary = {
    "schemaVersion": 2,
    "sharedComponentBytes": shared_component_bytes,
    "engineProfile": os.environ.get("TEST_RUNNER_QVOICE_IOS_DOWNLOAD_ENGINE_PROFILE") or "default",
    "artifacts": validated,
}
(root.parent / "validated-summary.json").write_text(
    json.dumps(summary, indent=2, sort_keys=True) + "\n",
    encoding="utf-8",
)
PY

  mkdir -p "$destination/forensics"
  xcrun devicectl device copy from --device "$device" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID_IOS" \
    --source "Library/Application Support/Q-Voice/$support_root/downloads/ios_model_delivery_state.json" \
    --destination "$destination/forensics" --timeout 30 --quiet \
    >>"$out/model-download-diagnostics-pull.log" 2>&1 || true
  return "$validation_status"
}

# Only the isolated journey requests a summary. Its wall time covers
# Generate All through the first successful join, before regeneration.
summarize_long_form_project_if_present() {
  local out_dir="$1"
  [[ -d "$out_dir/long-form-profile" ]] || return 0
  python3 "$UI_LANE_DATA" long-form-summary "$out_dir"
}

# The development iPhone lanes build once per source tree. `xcb_run test` rebuilt on
# every run (median 87 s, whole package graphs when ios_device.sh's -Onone build had
# used the same DerivedData since). The marker binds the build inputs' fingerprint, the
# team and the digests of the app, the test bundle and the .xctestrun, so a product that
# another build overwrote is rebuilt, never tested. Both halves run inside the lane's
# `xcuitest` step, so a build failure still fails that step.
ios_ui_scheme_name() {
  if [[ "$lane" == "purchase" ]]; then
    printf '%s\n' "VocelloiOSPurchaseUI"
  else
    printf '%s\n' "VocelloiOSUI"
  fi
}

ios_ui_bundle_name() {
  if [[ "$lane" == "purchase" ]]; then
    printf '%s\n' "VocelloiOSPurchaseUITests"
  else
    printf '%s\n' "VocelloiOSUITests"
  fi
}

ios_ui_find_xctestrun() {
  local scheme found
  scheme="$(ios_ui_scheme_name)"
  found="$(find "$IOS_DERIVED/Build/Products" -maxdepth 1 -name "${scheme}_*.xctestrun" -print 2>/dev/null)"
  [[ -n "$found" && "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" == 1 ]] || return 1
  ios_ui_xctestrun="$found"
}

# Digests of the .xctestrun, the app, its dSYM DWARF binary, and the test bundle;
# fails unless all four exist (a missing or overwritten dSYM forces a rebuild
# before running tests instead of failing post-run symbol preservation).
ios_ui_products_digest() {
  local products="$IOS_DERIVED/Build/Products/Release-iphoneos" bundle digests
  bundle="$(ios_ui_bundle_name)"
  digests="$(shasum -a 256 "$ios_ui_xctestrun" "$products/Vocello.app/Vocello" \
    "$products/Vocello.app.dSYM/Contents/Resources/DWARF/Vocello" \
    "$products/${bundle}-Runner.app/PlugIns/${bundle}.xctest/${bundle}" \
    2>/dev/null | awk '{print $1}')" || return 1
  [[ "$(printf '%s\n' "$digests" | grep -c .)" == 4 ]] || return 1
  printf '%s\n' "$digests" | paste -sd, -
}

ios_ui_find_dev_profile_name() {
  local profile_team="$1"
  local profiles_dir="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
  [[ -d "$profiles_dir" ]] || return 0
  local f plist appid gta name
  for f in "$profiles_dir"/*.mobileprovision; do
    [[ -e "$f" ]] || continue
    plist="$(security cms -D -i "$f" 2>/dev/null)" || continue
    gta="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:get-task-allow' /dev/stdin <<<"$plist" 2>/dev/null)" || continue
    [[ "$gta" == "true" ]] || continue
    appid="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' /dev/stdin <<<"$plist" 2>/dev/null)" || continue
    if [[ "$appid" == "$profile_team.$BUNDLE_ID_IOS" ]]; then
      name="$(/usr/libexec/PlistBuddy -c 'Print :Name' /dev/stdin <<<"$plist" 2>/dev/null)" || continue
      [[ -n "$name" ]] && { printf '%s' "$name"; return 0; }
    fi
  done
  return 0
}

ios_ui_build_for_testing() {
  local scheme bundle runner marker fingerprint toolchain products="" status=0
  scheme="$(ios_ui_scheme_name)"
  bundle="$(ios_ui_bundle_name)"
  runner="$IOS_DERIVED/Build/Products/Release-iphoneos/${bundle}-Runner.app"
  marker="$IOS_DERIVED/.vocello-ios-ui-build-fingerprint.${scheme}"
  fingerprint="$(python3 "$ROOT_DIR/scripts/tree_fingerprint.py" --root "$ROOT_DIR" --build-inputs)" || return 1
  # The toolchain (an Xcode update changes the binary with no source change) and the
  # phone (a newly registered device needs its provisioning profile) join the key.
  toolchain="$(xcodebuild -version 2>/dev/null | shasum -a 256 | awk '{print $1}')" || return 1
  fingerprint="$fingerprint|$toolchain|$device|$scheme"
  if ios_ui_find_xctestrun; then products="$(ios_ui_products_digest || true)"; fi
  if [[ -n "$products" && -f "$marker" \
      && "$(cat "$marker" 2>/dev/null)" == "$fingerprint|$team|$products" ]] \
      && ensure_ios_runner_signature "$runner" "$bundle" >"$out/runner-signature.log" 2>&1; then
    note "build-for-testing skipped ($scheme) — source fingerprint and products unchanged"
    required_step_record "$step_ledger" ui-build 0
    return 0
  fi
  rm -f "$marker"
  # An SDK update names a new .xctestrun beside the old one; keep exactly the fresh one.
  find "$IOS_DERIVED/Build/Products" -maxdepth 1 -name "${scheme}_*.xctestrun" -delete 2>/dev/null || true
  qvoice_path_map_settings "$ROOT_DIR"
  required_step_run "$step_ledger" ui-build xcb_run build-for-testing \
    -project "$PROJECT" -scheme "$scheme" -configuration Release \
    -destination "id=$device" -derivedDataPath "$IOS_DERIVED" \
    -clonedSourcePackagesDirPath "$QVOICE_XCODE_SOURCE_PACKAGES" \
    -disableAutomaticPackageResolution \
    -onlyUsePackageVersionsFromResolvedFile \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Automatic \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
    QVOICE_INTERNAL_DIAGNOSTICS_SWIFT_FLAG=-DVOCELLO_INTERNAL_DIAGNOSTICS \
    QVOICE_OWNED_SWIFT_OPTIMIZATION=-O QVOICE_OWNED_SWIFT_COMPILATION_MODE=wholemodule \
    ${QVOICE_PATH_MAP_SETTINGS[@]+"${QVOICE_PATH_MAP_SETTINGS[@]}"} >"$out/xcodebuild-build.log" 2>&1 || status=$?
  if (( status != 0 )) && grep -Eiq 'No Account for Team|Provisioning|network|timed out|offline' "$out/xcodebuild-build.log"; then
    local manual_profile
    manual_profile="$(ios_ui_find_dev_profile_name "$team")"
    if [[ -n "$manual_profile" ]]; then
      note "Automatic signing failed; retrying $scheme build-for-testing offline with installed profile '$manual_profile'"
      status=0
      required_step_run "$step_ledger" ui-build xcb_run build-for-testing \
        -project "$PROJECT" -scheme "$scheme" -configuration Release \
        -destination "id=$device" -derivedDataPath "$IOS_DERIVED" \
        -clonedSourcePackagesDirPath "$QVOICE_XCODE_SOURCE_PACKAGES" \
        -disableAutomaticPackageResolution \
        -onlyUsePackageVersionsFromResolvedFile \
        DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Manual \
        "CODE_SIGN_IDENTITY=Apple Development" "PROVISIONING_PROFILE_SPECIFIER=$manual_profile" \
        ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
        QVOICE_INTERNAL_DIAGNOSTICS_SWIFT_FLAG=-DVOCELLO_INTERNAL_DIAGNOSTICS \
        QVOICE_OWNED_SWIFT_OPTIMIZATION=-O QVOICE_OWNED_SWIFT_COMPILATION_MODE=wholemodule \
        ${QVOICE_PATH_MAP_SETTINGS[@]+"${QVOICE_PATH_MAP_SETTINGS[@]}"} >"$out/xcodebuild-build.log" 2>&1 || status=$?
    fi
  fi
  if (( status != 0 )); then
    ui_primary_native_exit_code="$status"
    # The lane ledger classifies infrastructure failures (signing, provisioning) from
    # xcodebuild.log, which no test run will write now.
    cp "$out/xcodebuild-build.log" "$out/xcodebuild.log" 2>/dev/null || true
    warn "iPhone UI build-for-testing failed ($scheme; see $out/xcodebuild-build.log)"
    tail -n 40 "$out/xcodebuild-build.log" >&2 || true
    return "$status"
  fi
  if ! ensure_ios_runner_signature "$runner" "$bundle" >"$out/runner-signature.log" 2>&1; then
    warn "iPhone UI runner signature verification failed (see $out/runner-signature.log)"
    return 1
  fi
  if ! ios_ui_find_xctestrun || ! products="$(ios_ui_products_digest)"; then
    warn "build-for-testing left no single $scheme .xctestrun and its products"
    return 1
  fi
  printf '%s\n' "$fingerprint|$team|$products" >"$marker"
}

run_xcodebuild() {
  local -a command=("$@")
  local log_path="$out/xcodebuild.log"
  : >"$log_path"
  set +e
  "${command[@]}" 2>&1 | while IFS= read -r line || [[ -n "$line" ]]; do
    printf '%s\n' "$line" >>"$log_path"
    if [[ "$line" == *"VOCELLO_BENCH_TAKE_MANIFEST="* ]]; then
      local encoded="${line##*VOCELLO_BENCH_TAKE_MANIFEST=}"
      if [[ "$encoded" =~ ^[A-Za-z0-9+/=]+$ ]]; then
        if printf '%s' "$encoded" | /usr/bin/base64 -D >"$MAC_TAKE_MANIFEST.next"; then
          mv -f "$MAC_TAKE_MANIFEST.next" "$MAC_TAKE_MANIFEST"
        fi
      fi
    fi
    # Keep the interactive surface useful. The complete raw build log remains
    # in the run artifact; echo only test progress and actionable diagnostics
    # instead of megabytes of compiler command lines.
    case "$line" in
      "Test Suite "*|"Test Case "*|"Testing started"*|"Testing failed"*|\*\*\ TEST\ *|\*\*\ BUILD\ *|*"Failed to initialize for UI testing"*|*"encountered an error"*|*" error: "*)
        printf '%s\n' "$line"
        ;;
    esac
  done
  local -a pipeline_status=("${PIPESTATUS[@]}")
  local status=${pipeline_status[0]}
  if (( status != 0 && ${ui_primary_native_exit_code:-0} == 0 )); then
    ui_primary_native_exit_code="$status"
  fi
  set -e
  if (( status != 0 )); then
    warn "xcodebuild exited $status; final diagnostics follow (complete log: $log_path)"
    tail -n 80 "$log_path" >&2 || true
  else
    note "xcodebuild completed; complete log retained at $log_path"
  fi
  # Attachment export is independent evidence; retain its failure without
  # replacing the native xcodebuild result. Finalization blocks PASS on gaps.
  attachments_attempted=1
  ui_finalization_step attachments export_attachments
  attachments_status="$ui_finalization_last_status"
  return "$status"
}

validate_macos_ui_perf() {
  local diagnostics="$HOME/Library/Application Support/QwenVoice-Debug/diagnostics"
  # --emit-evidence writes benchmark-evidence.json only when the live host
  # matches the canonical hardware profile (UI-7); non-canonical hosts keep
  # local-only reports and the publication step below no-ops.
  python3 "$ROOT_DIR/scripts/check_macos_ui_perf.py" \
    --xcodebuild-log "$out/xcodebuild.log" \
    --diagnostics "$diagnostics" \
    --run-id "$run_id" \
    --run-started-epoch-ms "$perf_run_started_epoch_ms" \
    --output "$out/ui-perf-report.json" \
    --copy-probe-files-to "$out/diagnostics/ui-perf" \
    --step-ledger "$step_ledger" \
    --build-provenance "$out/last-build.json" \
    --label "$label" \
    --emit-evidence \
    >"$out/ui-perf-gate.txt" 2>&1
  local status=$?
  cat "$out/ui-perf-gate.txt" >&2
  return "$status"
}

validate_macos_benchmark() {
  local diagnostics="$HOME/Library/Application Support/QwenVoice-Debug/diagnostics"
  local evidence="$out/benchmark-evidence.json"
  local status deadline=$((SECONDS + 10))
  # Per-take harness phases the runner printed (audit #31): monotonic offsets
  # around the measured windows, kept beside the run as take-phases.jsonl.
  grep -o 'VOCELLO_BENCH_TAKE_PHASES={.*}' "$out/xcodebuild.log" 2>/dev/null \
    | sed 's/^VOCELLO_BENCH_TAKE_PHASES=//' >"$out/take-phases.jsonl" || true
  # The engine runs in the app, which has exited before validation, so the
  # rows are final: validate once. Only the checker's distinct "rows not yet
  # present" outcome (75) is retried, for about ten seconds (audit #21). The
  # stall gate reads config/macos-ui-stall-gate.json, and every take must have
  # run the Speed variant (audit #6, #17). The checker reads the runner's
  # refused-take markers from the log (audit T5): a take the audio check
  # refused is recorded, within the checker's allowance, and the rest publish.
  while :; do
    status=0
    "$NUMPY_PYTHON" "$ROOT_DIR/scripts/check_macos_ui_bench.py" "$diagnostics" \
        --run-id "$run_id" --modes "$modes" --lengths "$lengths" --warm "$warm" \
        --label "${label:-$run_id}" --evidence-manifest "$evidence" \
        --build-provenance "$out/last-build.json" \
        --xcodebuild-log "$out/xcodebuild.log" \
        --crash-delta-passed \
        --stall-contract "$ROOT_DIR/config/macos-ui-stall-gate.json" \
        --variant speed \
        --seed-policy "$seed_policy" \
        --allocation "$matrix_allocation" --matrix-version "$matrix_version" \
        ${bench_playback_capture_dir:+--playback-capture-dir "$bench_playback_capture_dir"} \
        --outputs-dir "$HOME/Library/Application Support/QwenVoice-Debug/outputs" \
        >"$out/benchmark-gate.txt" 2>&1 || status=$?
    (( status == 75 && SECONDS < deadline )) || break
    note "benchmark rows not yet present; validating again"
    sleep 1
  done
  cat "$out/benchmark-gate.txt" >&2
  (( status == 0 )) || return 1
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "$diagnostics" \
    --run-id "$run_id" --evidence-manifest "$evidence" \
    --label "${label:-$run_id}" --merged --show-variance \
    >"$out/telemetry-summary.txt" 2>&1
}

# What the lane's last line adds for a macOS or iOS benchmark that recorded a refused
# take (audit T5): the benchmark gate's one-line account of how many takes the
# mandatory audio check refused and which cells, and that the record is
# exploratory. Empty for every other run.
benchmark_refused_suffix() {
  local refused
  [[ ( "$platform" == "macos" || "$platform" == "ios" ) && "$lane" == "benchmark" && -f "$out/benchmark-gate.txt" ]] || return 0
  refused="$(grep -m1 -E '^REFUSED [0-9]+ take\(s\): ' "$out/benchmark-gate.txt" 2>/dev/null || true)"
  [[ -z "$refused" ]] || printf ' · %s · exploratory record, never canonical' "$refused"
}

validate_macos_auto_language() {
  local diagnostics="$HOME/Library/Application Support/QwenVoice-Debug/diagnostics"
  local status deadline=$((SECONDS + 10))
  # The app has quit, so its rows are final; only the checker's "rows not yet
  # present" outcome (75) is retried, as the benchmark gate does. This run's
  # rows are copied beside the evidence so the verdict can be re-derived.
  while :; do
    status=0
    python3 "$ROOT_DIR/scripts/auto_language_check.py" validate \
      --plan "$out/auto-language-plan.json" --xcodebuild-log "$out/xcodebuild.log" \
      --diagnostics "$diagnostics" --run-id "$run_id" \
      --retain-rows "$out/auto-language-diagnostics" \
      --output "$out/auto-language-summary.json" >"$out/auto-language-validator.log" 2>&1 || status=$?
    (( status == 75 && SECONDS < deadline )) || break
    note "auto-language rows not yet present; validating again"
    sleep 1
  done
  cat "$out/auto-language-validator.log" >&2
  return "$status"
}

validate_ios_benchmark() {
  local diagnostics="$out/diagnostics"
  local evidence="$out/benchmark-evidence.json"
  local generation_map
  generation_map="$(python3 - "$out/attachments/manifest.json" "$out/attachments" <<'PY'
import json, pathlib, sys
manifest = pathlib.Path(sys.argv[1])
root = pathlib.Path(sys.argv[2])
if not manifest.is_file():
    raise SystemExit("missing exported attachment manifest")
matches = []
for test in json.loads(manifest.read_text(encoding="utf-8")):
    for attachment in test.get("attachments", []):
        name = attachment.get("suggestedHumanReadableName", "")
        if name.startswith("ios-benchmark-generation-map"):
            matches.append(root / attachment["exportedFileName"])
if len(matches) != 1 or not matches[0].is_file():
    raise SystemExit(f"expected one iOS generation-map attachment, found {len(matches)}")
print(matches[0])
PY
  )" || return 1
  rm -rf "$diagnostics"
  # Per-take harness phases the runner printed (matching macOS take-phases.jsonl).
  grep -o 'VOCELLO_BENCH_TAKE_PHASES={.*}' "$out/xcodebuild.log" 2>/dev/null \
    | sed 's/^VOCELLO_BENCH_TAKE_PHASES=//' >"$out/take-phases.jsonl" || true
  # Only what the gate reads (audit #21): the engine and app layers (rows and
  # sample sidecars) and the run's own directory, not the whole growing tree.
  "$ROOT_DIR/scripts/ios_device.sh" pull "$diagnostics" --subtree engine --subtree app \
      --optional-subtree "$run_id" >/dev/null \
    || return 1
  if ! python3 "$ROOT_DIR/scripts/check_ios_ui_benchmark.py" "$diagnostics" \
      --run-id "$run_id" --modes "$modes" --lengths "$lengths" --warm "$warm" \
      --generation-map "$generation_map" \
      --variant speed \
      --seed-policy "$seed_policy" \
      --allocation "$matrix_allocation" --matrix-version "$matrix_version" \
      --label "${label:-$run_id}" --evidence-manifest "$evidence" \
      --build-provenance "$out/last-build.json" \
      --xcodebuild-log "$out/xcodebuild.log" \
      --crash-delta-passed \
      | tee "$out/benchmark-gate.txt"; then
    return 1
  fi
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "$diagnostics" \
    --run-id "$run_id" --evidence-manifest "$evidence" \
    --label "${label:-$run_id}" >"$out/telemetry-summary.txt" 2>&1
  return 0
}

validate_ios_smoke() {
  if [[ "$scenario_argument" == "history-transcript" ]]; then
    python3 "$ROOT_DIR/scripts/check_ios_smoke_acceptance.py" "$out/attachments" \
      --run-id "$run_id" --history-row-id "$history_row_id" \
      | tee "$out/history-transcript-summary.json"
    return $?
  fi
  local diagnostics="$out/diagnostics"
  pull_ios_run_diagnostics "$device" "$run_id" "$diagnostics" \
    "$out/smoke-diagnostics-pull.log" || return 1
  local -a scenario_args=()
  [[ "$scenario_argument" != "foreground-exit" ]] || scenario_args=(--scenario foreground-exit)
  python3 "$ROOT_DIR/scripts/check_ios_smoke_acceptance.py" "$diagnostics" \
    --run-id "$run_id" ${scenario_args[@]+"${scenario_args[@]}"} | tee "$out/smoke-gate.txt"
}

validate_ios_ui_perf() {
  # The probe writes to the devicectl-pullable caches tree, so the pull lands
  # its JSONL at $out/diagnostics/ui-perf and the run-scoped device manifest
  # at $out/diagnostics/$run_id/manifest.json (canonical-hardware evidence).
  # Warn-only ceilings come from config/ui-perf-thresholds-ios.json (the
  # checker's default), and --emit-evidence writes benchmark-evidence.json
  # on a canonical-iPhone PASS so the perf publication block below records
  # a platform-ios ui-perf registry entry (IUI-6) — the same flow as macOS.
  local diagnostics="$out/diagnostics"
  rm -rf "$diagnostics"
  # Scope the pull to only the ui-perf frame probe JSONL tree and the run's
  # device manifest, avoiding copying the whole growing diagnostics mirror.
  "$ROOT_DIR/scripts/ios_device.sh" pull "$diagnostics" --subtree ui-perf \
      --optional-subtree "$run_id" >/dev/null \
    || return 1
  python3 "$ROOT_DIR/scripts/check_ios_ui_perf.py" \
    --xcodebuild-log "$out/xcodebuild.log" \
    --diagnostics "$diagnostics" \
    --run-id "$run_id" \
    --run-started-epoch-ms "$perf_run_started_epoch_ms" \
    --output "$out/ui-perf-report.json" \
    --step-ledger "$step_ledger" \
    --build-provenance "$out/last-build.json" \
    --label "$label" \
    --require-canonical \
    --emit-evidence \
    >"$out/ui-perf-gate.txt" 2>&1
  local status=$?
  cat "$out/ui-perf-gate.txt" >&2
  return "$status"
}

preserve_ios_ui_dsym() {
  local products="$IOS_DERIVED/Build/Products/Release-iphoneos"
  local app="$products/Vocello.app"
  local source="$products/Vocello.app.dSYM"
  local destination="$QVOICE_SYMBOLS_IOS/Vocello.app.dSYM"
  [[ -f "$app/Vocello" && -d "$source" ]] || {
    warn "iOS UI build did not produce a symbol-preservable app/dSYM pair"
    return 1
  }
  preserve_ios_dsym "$source" "$destination" "$app/Vocello" || return 1
  /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$app/Info.plist" \
    > "$(dirname "$destination")/build-version.txt" 2>/dev/null || true
}

# Candidate-only helpers. No appDataContainer, debug knobs, app installation,
# benchmark publication, or development-app cache provenance belongs here.
candidate_inventory() {
  local phase="$1"
  xcrun devicectl device info apps --device "$device" --json-output "$out/apps-$phase.json" \
    --timeout 60 --quiet >"$out/apps-$phase.log" 2>&1 || return 1
  python3 "$ROOT_DIR/scripts/ios_candidate_acceptance.py" installed \
    --apps "$out/apps-$phase.json" --identity "$out/candidate-identity.json" \
    --output "$out/candidate-$phase.json" \
    ${candidate_attestation:+--origin-attestation "$candidate_attestation"}
}

candidate_attachments() {
  if (( attachments_attempted == 1 )); then
    return "$attachments_status"
  fi
  export_attachments
}

candidate_crash_delta() {
  python3 "$ROOT_DIR/scripts/ios_candidate_acceptance.py" snapshot-crashes \
    --device "$device" --output "$out/system-crashes-after" || return 1
  python3 "$ROOT_DIR/scripts/ios_candidate_acceptance.py" crash-delta \
    --before "$out/system-crashes-before" --after "$out/system-crashes-after" \
    --output "$out/system-crash-delta.json"
}

collect_candidate_forensics() {
  candidate_collection_attempted=1
  local failed=0
  required_step_run "$step_ledger" candidate-after candidate_inventory after || failed=1
  required_step_run "$step_ledger" candidate-crash-delta candidate_crash_delta || failed=1
  required_step_run "$step_ledger" candidate-attachments candidate_attachments || failed=1
  write_test_summary || failed=1
  required_step_run "$step_ledger" candidate-result \
    python3 "$ROOT_DIR/scripts/ios_candidate_acceptance.py" validate-results \
      --summary "$out/test-results.json" --attachments "$out/attachments" \
      --identity "$out/candidate-identity.json" --scenario "$scenario_argument" \
      --output "$out/candidate-result.json" || failed=1
  return "$failed"
}

run_preinstalled_candidate() {
  required_step_run "$step_ledger" candidate-evidence \
    python3 "$ROOT_DIR/scripts/ios_candidate_acceptance.py" identity \
      --evidence "$candidate_evidence" --output "$out/candidate-identity.json" || return 1
  write_run_metadata running
  local team runner xctestrun
  required_step_run "$step_ledger" ui-preflight ios_ui_preflight || return 1
  required_step_run "$step_ledger" candidate-before candidate_inventory before || return 1
  required_step_run "$step_ledger" candidate-crash-baseline \
    python3 "$ROOT_DIR/scripts/ios_candidate_acceptance.py" snapshot-crashes \
      --device "$device" --output "$out/system-crashes-before" || return 1
  candidate_collection_needed=1
  local candidate_build_status=0 candidate_marker candidate_fingerprint candidate_toolchain candidate_products=""
  runner="$IOS_DERIVED/Build/Products/Release-iphoneos/VocelloiOSCandidateUITests-Runner.app"
  candidate_marker="$IOS_DERIVED/.vocello-ios-ui-build-fingerprint.VocelloiOSCandidateUI"
  candidate_fingerprint="$(python3 "$ROOT_DIR/scripts/tree_fingerprint.py" --root "$ROOT_DIR" --build-inputs)" || return 1
  candidate_toolchain="$(xcodebuild -version 2>/dev/null | shasum -a 256 | awk '{print $1}')" || return 1
  candidate_fingerprint="$candidate_fingerprint|$candidate_toolchain|$team|VocelloiOSCandidateUI"
  xctestrun="$(find "$IOS_DERIVED/Build/Products" -maxdepth 1 -name 'VocelloiOSCandidateUI_*.xctestrun' -print 2>/dev/null | head -1 || true)"
  if [[ -n "$xctestrun" && -f "$runner/PlugIns/VocelloiOSCandidateUITests.xctest/VocelloiOSCandidateUITests" ]]; then
    candidate_products="$(shasum -a 256 "$xctestrun" "$runner/PlugIns/VocelloiOSCandidateUITests.xctest/VocelloiOSCandidateUITests" 2>/dev/null | awk '{print $1}' | paste -sd, -)" || candidate_products=""
  fi
  if [[ -n "$candidate_products" && -f "$candidate_marker" \
      && "$(cat "$candidate_marker" 2>/dev/null)" == "$candidate_fingerprint|$candidate_products" ]]; then
    note "candidate-runner-build skipped — source fingerprint and products unchanged"
    required_step_record "$step_ledger" candidate-runner-build 0
  else
    rm -f "$candidate_marker"
    find "$IOS_DERIVED/Build/Products" -maxdepth 1 -name 'VocelloiOSCandidateUI_*.xctestrun' -delete 2>/dev/null || true
    qvoice_path_map_settings "$ROOT_DIR"
    required_step_run "$step_ledger" candidate-runner-build xcb_run build-for-testing \
      -project "$PROJECT" -scheme VocelloiOSCandidateUI -configuration Release \
      -destination 'generic/platform=iOS' -derivedDataPath "$IOS_DERIVED" \
      -clonedSourcePackagesDirPath "$QVOICE_XCODE_SOURCE_PACKAGES" \
      -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
      -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Automatic \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
      QVOICE_OWNED_SWIFT_OPTIMIZATION=-O QVOICE_OWNED_SWIFT_COMPILATION_MODE=wholemodule \
      ${QVOICE_PATH_MAP_SETTINGS[@]+"${QVOICE_PATH_MAP_SETTINGS[@]}"} \
      >"$out/candidate-runner-build.log" 2>&1 || candidate_build_status=$?
    if (( candidate_build_status != 0 )); then
      ui_primary_native_exit_code="$candidate_build_status"
      cp "$out/candidate-runner-build.log" "$out/xcodebuild.log" 2>/dev/null || true
      warn "iOS candidate runner build-for-testing failed (see $out/candidate-runner-build.log)"
      tail -n 40 "$out/candidate-runner-build.log" >&2 || true
      return "$candidate_build_status"
    fi
    xctestrun="$(python3 - "$IOS_DERIVED/Build/Products" <<'PY'
import pathlib, sys
paths = list(pathlib.Path(sys.argv[1]).glob('VocelloiOSCandidateUI_*.xctestrun'))
if len(paths) != 1:
    raise SystemExit('candidate xctestrun is missing or ambiguous')
print(paths[0])
PY
)" || return 1
    candidate_products="$(shasum -a 256 "$xctestrun" "$runner/PlugIns/VocelloiOSCandidateUITests.xctest/VocelloiOSCandidateUITests" 2>/dev/null | awk '{print $1}' | paste -sd, -)" || return 1
    printf '%s\n' "$candidate_fingerprint|$candidate_products" >"$candidate_marker"
  fi
  required_step_run "$step_ledger" candidate-runner-configuration \
    python3 "$ROOT_DIR/scripts/ios_candidate_acceptance.py" prepare-runner \
      --xctestrun "$xctestrun" --runner "$runner" --identity "$out/candidate-identity.json" \
      --scenario "$scenario_argument" --output "$out/candidate.xctestrun" || return 1
  ensure_ios_candidate_runner_signature "$runner" >"$out/candidate-runner-signature.log" 2>&1 || return 1
  required_step_run "$step_ledger" candidate-runner-install \
    xcrun devicectl device install app --device "$device" "$runner" \
      --timeout 120 --quiet >"$out/candidate-runner-install.log" 2>&1 || return 1
  local test_status=0 collection_status=0
  ui_test_attempted=1
  required_step_run "$step_ledger" xcuitest run_xcodebuild xcb_run test-without-building \
    -xctestrun "$out/candidate.xctestrun" -destination "id=$device" \
    -resultBundlePath "$result" -parallel-testing-enabled NO || test_status=$?
  collect_candidate_forensics || collection_status=$?
  (( test_status == 0 )) || return "$test_status"
  return "$collection_status"
}

if [[ -n "$candidate_evidence" ]]; then
  run_preinstalled_candidate || { status=$?; warn "preinstalled candidate proof failed; retained evidence: $out"; exit "$status"; }
elif [[ "$platform" == "macos" ]]; then
  terminate_macos_app
  if [[ "$lane" == "marketing" ]]; then
    only_test="VocelloMacUITests/VocelloMacMarketingCaptureUITests/test00_WebsiteRefresh"
    if [[ "$scenario_argument" == "models" ]]; then
      only_test="VocelloMacUITests/VocelloMacMarketingCaptureUITests/test06_ModelDownloadsRefresh"
    fi
    export TEST_RUNNER_QVOICE_MARKETING_CAPTURE=1
  elif [[ "$lane" == "localization" ]]; then
    only_test="VocelloMacUITests/VocelloMacSmokeUITests/test01_NavigationAndReadiness"
  elif [[ "$lane" == "smoke" ]]; then
    # test01's ten-interface-language walk (~21 min) is the localization lane's.
    export TEST_RUNNER_QVOICE_MAC_SKIP_LANGUAGE_WALK=1
    # The smoke class runs its seventeen ordered journeys (test00-test16: window
    # sizes + Settings scene, navigation/readiness, completed generation +
    # History, mid-generation cancellation, virtual-mic recording, library
    # surfaces, long-form project, line batch, Design brief/player, Clone
    # reference/player, missing models + Studio links, generation error +
    # recovery, cross-language Studio content, long-form recovery Discard,
    # Saved Voices empty and error states, model update from an earlier
    # Vocello, Design enrollment through relaunch and Clone, live preview
    # into the finished take).
    # config/ui-lane-tests.json lists these tests in method-name order.
    only_test="VocelloMacUITests/VocelloMacSmokeUITests"
    case "$scenario_argument" in
      layout) only_test+="/test00_WindowSizesAndSettingsScene" ;;
      studio-content) only_test+="/test12_CrossLanguageStudioContent" ;;
      generation-errors) only_test+="/test11_GenerationErrorAndRecovery" ;;
      design-enrollment) only_test+="/test08_DesignBriefAndCompletedPlayer" ;;
      design-reuse) only_test+="/test16_DesignSavedVoiceReuse" ;;
      clone-reference) only_test+="/test09_CloneReferenceAndCompletedPlayer" ;;
      long-form) only_test+="/test06_LongFormProjectJourney" ;;
      line-batch) only_test+="/test07_LineBatchJourney" ;;
      long-form-recovery) only_test+="/test13_LongFormRecoveryDiscard" ;;
      saved-voices-states) only_test+="/test14_SavedVoicesEmptyAndErrorStates" ;;
      model-update) only_test+="/test15_ModelUpdateFromAnEarlierVocello" ;;
      preview-switch) only_test+="/test17_PreviewBecomesTheFinishedTake" ;;
    esac
    if [[ -n "$long_form_segments" ]]; then
      export TEST_RUNNER_QVOICE_MAC_LONGFORM_SEGMENTS="$long_form_segments"
    fi
    # Played-audio capture (PC-02): the completed-generation journey taps the
    # app's output like a benchmark take; scripts/analyze_playback_capture.py
    # writes the summary since this lane has no telemetry checker.
    mkdir -p "$out/playback-capture"
    if [[ -z "$scenario_argument" || "$scenario_argument" == "long-form" ]]; then
      prepare_long_form_profile "$out" || die "could not prepare the isolated long-form profile"
    fi
    if [[ -z "$scenario_argument" || "$scenario_argument" == "design-reuse" ]]; then
      prepare_design_reuse_profile "$out" || die "could not prepare the isolated Design and Clone profile"
    fi
    export TEST_RUNNER_QVOICE_MAC_BENCH_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_MAC_BENCH_CAPTURE_DIR="$out/playback-capture"
  elif [[ "$lane" == "perf" ]]; then
    # UI-performance scenarios (frame probe + marked windows).
    only_test="VocelloMacUITests/VocelloMacPerfUITests"
    # An internal-diagnostics build of the app, which this lane builds, reads the
    # benchmark's current-take file (audit E11): one left by an interrupted benchmark
    # would stamp its run and cell into the generation-active scenario's rows.
    rm -f "$MAC_TAKE_MANIFEST" "$MAC_TAKE_MANIFEST.next"
    perf_run_started_epoch_ms="$(($(date +%s) * 1000))"
  elif [[ "$lane" == "auto-language" ]]; then
    only_test="VocelloMacUITests/VocelloMacAutoLanguageUITests/testAutoLanguageReachesTheEngine"
    # A stale benchmark current-take file would stamp bench notes into the rows.
    rm -f "$MAC_TAKE_MANIFEST" "$MAC_TAKE_MANIFEST.next"
    required_step_run "$step_ledger" auto-language-plan python3 "$ROOT_DIR/scripts/auto_language_check.py" \
      prepare --spec "$ROOT_DIR/config/auto-language-check.json" --output "$out/auto-language-plan.json" \
      --encoded-output "$out/auto-language-plan.b64" >"$out/auto-language-plan.log" 2>&1 \
      || die "could not build the auto-language plan (see $out/auto-language-plan.log)"
    export TEST_RUNNER_QVOICE_MAC_AUTO_LANGUAGE_RUN_ID="$run_id"
    TEST_RUNNER_QVOICE_MAC_AUTO_LANGUAGE_PLAN_B64="$(<"$out/auto-language-plan.b64")"
    export TEST_RUNNER_QVOICE_MAC_AUTO_LANGUAGE_PLAN_B64
  else
    only_test="VocelloMacUITests/VocelloMacBenchmarkUITests/testOrderedConfigurableMatrix"
    rm -f "$MAC_TAKE_MANIFEST" "$MAC_TAKE_MANIFEST.next"
    export TEST_RUNNER_QVOICE_MAC_BENCH_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_MAC_BENCH_MODES="$modes"
    export TEST_RUNNER_QVOICE_MAC_BENCH_LENGTHS="$lengths"
    export TEST_RUNNER_QVOICE_MAC_BENCH_WARM="$warm"
    export TEST_RUNNER_QVOICE_MAC_BENCH_LABEL="${label:-$run_id}"
    # The benchmark seed policy (audit #29): the runner hands the registered
    # knob to the app, which samples each take with its cell's seed.
    export TEST_RUNNER_QVOICE_MAC_BENCH_SEED_POLICY="$seed_policy"
    # The declared matrix's warm reallocation, empty for a uniform matrix (audit #30).
    export TEST_RUNNER_QVOICE_MAC_BENCH_ALLOCATION="$matrix_allocation"
    # Played-audio capture (PC-01): the runner taps the app's own output per take
    # and writes take-NN-<cell>.wav/.json here. Once the runner arms its tap
    # (capture-run.json), every planned take owes a capture and a silent one
    # fails; a lane that runs unarmed passes without capture evidence.
    if mac_bench_playback_capture_enabled; then
      bench_playback_capture_dir="$out/playback-capture"
      mkdir -p "$bench_playback_capture_dir"
      export TEST_RUNNER_QVOICE_MAC_BENCH_CAPTURE_DIR="$bench_playback_capture_dir"
    fi
    # The 8 GB floor emulated on this Mac (audit #11 option b): the runner hands
    # the registered knobs to the app. Emulated rows stamp a forced tier and the
    # emulated RAM, so the record publishes only as exploratory evidence; a
    # forced band trims or unloads, which fails memory qualification by design
    # (a band-path diagnostic). Claims stay limited to policy and footprint.
    for floor_knob in QWENVOICE_SIMULATED_PHYSICAL_MEMORY_GB QVOICE_IOS_MEMORY_GUARD_FORCE_BAND \
        QVOICE_IOS_MEMORY_GUARD_FORCE_CRITICAL_ONCE; do
      if [[ -n "${!floor_knob:-}" ]]; then
        export "TEST_RUNNER_$floor_knob=${!floor_knob}"
        note "floor diagnostic: $floor_knob=${!floor_knob} (never a canonical record)"
      fi
    done
  fi

  note "macOS XCUITest $lane → $out"
  required_step_run "$step_ledger" ui-preflight mac_ui_preflight

  # Synthesize the shared virtual-microphone fixture for the recording
  # journey. It must live in /tmp: the app cannot read the runner's per-app
  # temporary directory without a TCC prompt, and the Xcode test runner
  # cannot write /tmp itself.
  python3 "$UI_LANE_DATA" virtual-mic

  # Two-phase execution: an explicitly skippable build-for-testing (repeat
  # lanes on an unchanged tree skip the multi-minute rebuild entirely),
  # followed by test-without-building against the already-built products.
  # Ordinary CI never invokes this script; the workflow-YML guard on
  # test-without-building is unaffected.
  # The shared helper binds the build inputs' tracked, staged/unstaged and
  # untracked content; `--build-inputs` leaves out the commit ID and the paths
  # no build reads (published records, docs, website, roadmap), so a
  # publication commit alone keeps the skip (audit #75). One implementation
  # prevents UI-build and commit-gate cache semantics from drifting apart.
  mac_fingerprint="$(python3 "$ROOT_DIR/scripts/tree_fingerprint.py" --root "$ROOT_DIR" --build-inputs)"
  # An Xcode update changes the binary with no source change.
  mac_fingerprint="$mac_fingerprint|$(xcodebuild -version 2>/dev/null | shasum -a 256 | awk '{print $1}')"
  # The lane's app is signed as the development app is (scripts/lib/dev_signing.sh). macOS keys
  # a privacy grant to the bundle id and the code's designated requirement: a stable Apple
  # Development identity keeps that requirement across rebuilds, while an ad hoc signature
  # derives it from one build's code hash, so every rebuild asked for Speech Recognition again
  # and the unanswered dialog covered the window (BKL-19). The identity is part of the
  # fingerprint, as a digest, so a change of identity rebuilds and re-signs.
  mac_signing_identity="$(mac_lane_signing_identity)"
  mac_fingerprint="$mac_fingerprint|sign:$(printf '%s' "$mac_signing_identity" | shasum -a 256 | awk '{print $1}')"
  mac_build_marker="$MAC_DERIVED/.vocello-ui-build-fingerprint"
  mac_products_ready="$(find "$MAC_DERIVED/Build/Products" -maxdepth 1 \
    -name 'VocelloMacUI_*.xctestrun' -print -quit 2>/dev/null || true)"
  if [[ -f "$mac_build_marker" && -n "$mac_products_ready" \
      && "$(cat "$mac_build_marker" 2>/dev/null)" == "$mac_fingerprint" ]]; then
    note "build-for-testing skipped — source fingerprint unchanged"
    required_step_record "$step_ledger" ui-build 0
  else
    rm -f "$mac_build_marker"
    mac_build_status=0
    required_step_run "$step_ledger" ui-build xcb_run build-for-testing \
      -project "$PROJECT" -scheme VocelloMacUI -configuration Release \
      -destination 'platform=macOS,arch=arm64' -derivedDataPath "$MAC_DERIVED" \
      -clonedSourcePackagesDirPath "$QVOICE_XCODE_SOURCE_PACKAGES" \
      -disableAutomaticPackageResolution \
      -onlyUsePackageVersionsFromResolvedFile \
      CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$mac_signing_identity" ONLY_ACTIVE_ARCH=YES ARCHS=arm64 \
      QVOICE_INTERNAL_DIAGNOSTICS_SWIFT_FLAG=-DVOCELLO_INTERNAL_DIAGNOSTICS \
      SWIFT_OPTIMIZATION_LEVEL=-O >"$out/xcodebuild-build.log" 2>&1 || mac_build_status=$?
    if (( mac_build_status != 0 )); then
      ui_primary_native_exit_code="$mac_build_status"
      # The lane ledger classifies infrastructure failures (signing, provisioning) from
      # xcodebuild.log, which no test run will write now.
      cp "$out/xcodebuild-build.log" "$out/xcodebuild.log" 2>/dev/null || true
      warn "macOS UI build-for-testing failed (see $out/xcodebuild-build.log)"
      tail -n 40 "$out/xcodebuild-build.log" >&2 || true
      exit "$mac_build_status"
    fi
    printf '%s\n' "$mac_fingerprint" >"$mac_build_marker"
  fi
  ensure_mac_runner_signature
  [[ "$lane" != "benchmark" && "$lane" != "smoke" ]] || prepare_runner_for_playback_capture
  if [[ "$lane" == "benchmark" || "$lane" == "perf" ]]; then
    # The preflight ran before build-for-testing; let the build's own load
    # settle before the first measured take, and re-apply the quiet-host rule
    # (audit #28, V-8).
    settle_host_load "ui-$platform-$lane" 90 \
      || die "$platform $lane needs a quiet host after the build (load within 2x cores, no memory pressure)"
  fi
  arm_mac_crash_marker
  ui_test_attempted=1
  required_step_run "$step_ledger" xcuitest run_xcodebuild xcb_run test-without-building \
    -project "$PROJECT" -scheme VocelloMacUI -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$MAC_DERIVED" \
    -resultBundlePath "$result" -only-testing:"$only_test" \
    || {
      status=$?
      warn "macOS XCUITest failed (see $out/xcodebuild.log)"
      # The takes that ran still get a receipt verdict.
      [[ "$lane" != "auto-language" ]] || validate_macos_auto_language || true
      exit "$status"
    }
  mac_crash_delta_attempted=1
  required_step_run "$step_ledger" crash-delta check_mac_crash_delta \
    || die "new Vocello crash report detected (see $out/new-crashes.txt)"
  summarize_long_form_project_if_present "$out"
  if [[ "$lane" == "smoke" && ( -z "$scenario_argument" || "$scenario_argument" == "design-reuse" ) ]]; then
    python3 "$UI_LANE_DATA" design-reuse-summary "$out" || die "incomplete Design and Clone evidence"
  fi
  # The lane rebuilt the app product in the shared cache; re-preserve
  # their dSYMs so the build-output symbol-identity check stays consistent
  # (mirrors preserve_ios_ui_dsym on the device lane).
  preserve_macos_dsyms "$MAC_DERIVED/Build/Products/Release" \
    "$MAC_DERIVED/Build/Products/Release/Vocello.app" "$QVOICE_SYMBOLS_MACOS" \
    || warn "could not preserve macOS UI-lane dSYMs"
  # The receipt names the app executable and its digest so the benchmark gate
  # can bind toolchain.optimization to the binary that produced the evidence.
  write_build_provenance "$MAC_DERIVED/last-build.json" \
    "scripts/ui_test.sh macos $lane" VocelloMacUI Release \
    "platform=macOS,arch=arm64" arm64 O ad-hoc \
    "$MAC_DERIVED" "$QVOICE_XCODE_SOURCE_PACKAGES" "$MAC_APP_EXECUTABLE"
  write_build_provenance "$out/last-build.json" \
    "scripts/ui_test.sh macos $lane" VocelloMacUI Release \
    "platform=macOS,arch=arm64" arm64 O ad-hoc \
    "$MAC_DERIVED" "$QVOICE_XCODE_SOURCE_PACKAGES" "$MAC_APP_EXECUTABLE"
  # Played-audio capture (PC-01): an optional ledger step that says the runner
  # armed its tap directory; per-take availability lives in the evidence.
  if [[ ( "$lane" == "benchmark" || "$lane" == "smoke" ) && -f "$out/playback-capture/capture-run.json" ]]; then
    required_step_record "$step_ledger" playback-capture 0
  fi
  if [[ "$lane" == "smoke" && -f "$out/playback-capture/capture-run.json" ]]; then
    # Advisory, so a host without the selected Python only loses the analysis.
    capture_python="$(python3 "$ROOT_DIR/scripts/select_python.py" 2>/dev/null)" || capture_python=python3
    "$capture_python" "$ROOT_DIR/scripts/analyze_playback_capture.py" "$out/playback-capture" \
      --outputs-dir "$HOME/Library/Application Support/QwenVoice-Debug/outputs" --mode custom \
      || warn "smoke playback capture analysis failed (advisory)"
  fi
  [[ "$lane" != "benchmark" ]] || required_step_run "$step_ledger" \
    benchmark-validation validate_macos_benchmark \
    || die "macOS benchmark telemetry gate failed"
  [[ "$lane" != "perf" ]] || required_step_run "$step_ledger" \
    perf-validation validate_macos_ui_perf \
    || die "macOS ui-perf evidence gate failed"
  [[ "$lane" != "auto-language" ]] || required_step_run "$step_ledger" \
    auto-language-validation validate_macos_auto_language \
    || die "macOS auto-language check failed (see $out/auto-language-summary.json)"
  terminate_macos_app
else
  required_step_run "$step_ledger" ui-preflight ios_ui_preflight \
    || die "the iPhone is not ready for XCUITest (see ui-preflight above)"
  required_step_run "$step_ledger" crash-baseline \
    snapshot_ios_crashes "$out/crashes-before" \
    || die "could not establish the pre-run iPhone crash snapshot"

  if [[ "$lane" == "localization" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testSettingsAccessibilityLayoutWalk"
  elif [[ "$lane" == "smoke" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testPhysicalDeviceSmokeJourney"
    if [[ "$scenario_argument" == "history-transcript" ]]; then
      only_test="VocelloiOSUITests/VocelloiOSHistoryObservationUITests/testRetainedHistoryTranscript"
      export TEST_RUNNER_QVOICE_IOS_HISTORY_OBSERVATION_ROW_ID="$history_row_id"
    elif [[ "$scenario_argument" == "foreground-exit" ]]; then
      # PA-15: leaving the foreground mid-take cancels it with `shutdown`.
      only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testForegroundExitCancelsGeneration"
    elif [[ "$scenario_argument" == "update-models" ]]; then
      # Maintenance: update the installed models through their genuine controls.
      only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testUpdateInstalledModels"
    elif [[ "$scenario_argument" == "startup-retry" ]]; then
      # AUD-01: the registered knob fails the first startup pass; Retry must reach the Studio.
      only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testStartupFailureOffersRetry"
    elif [[ "$scenario_argument" == "background-warmup" ]]; then
      # BG-01: leaving during model work (Clone warm-up, a cold take's load) must not end the app.
      only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testLeavingDuringCloneWarmupKeepsTheAppRunning"
    elif [[ "$scenario_argument" == "record-then-play" ]]; then
      # AUD-02: a recorded clip plays to its end in the save sheet's review.
      only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testRecordThenPlayReviewsTheClip"
    elif [[ "$scenario_argument" == "studio-layout" ]]; then
      # RF-24: every Studio mode keeps its setup dock against the tab dock.
      only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testStudioModesKeepTheirDockLayout"
    elif [[ "$scenario_argument" == "long-form" ]]; then
      # RF-18: the long-form project journey alone.
      only_test="VocelloiOSUITests/VocelloiOSSmokeUITests/testZLongFormProjectJourney"
    fi
    export TEST_RUNNER_QVOICE_IOS_SMOKE_RUN_ID="$run_id"
  elif [[ "$lane" == "benchmark" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSBenchmarkUITests/testOrderedConfigurableMatrix"
    export TEST_RUNNER_QVOICE_IOS_BENCH_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_IOS_BENCH_MODES="$modes"
    export TEST_RUNNER_QVOICE_IOS_BENCH_LENGTHS="$lengths"
    export TEST_RUNNER_QVOICE_IOS_BENCH_WARM="$warm"
    export TEST_RUNNER_QVOICE_IOS_BENCH_LABEL="${label:-$run_id}"
    # The benchmark seed policy (audit #29): each mode's process gets its cells
    # in take order and samples each generation with the next cell's seed.
    export TEST_RUNNER_QVOICE_IOS_BENCH_SEED_POLICY="$seed_policy"
    export TEST_RUNNER_QVOICE_IOS_BENCH_ALLOCATION="$matrix_allocation"
  elif [[ "$lane" == "delivery-cohort" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSDeliveryCohortUITests/testNeutralCustomDeliveryCohort"
    export TEST_RUNNER_QVOICE_IOS_COHORT_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_IOS_COHORT_TAKES="$cohort_takes"
    export TEST_RUNNER_QVOICE_IOS_COHORT_TEXT="$cohort_text"
  elif [[ "$lane" == "startup-parity" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSStartupParityUITests/testVivianCalmStrongEnglishRequestReceiptParity"
    export TEST_RUNNER_QVOICE_IOS_STARTUP_PARITY_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_IOS_STARTUP_PARITY_SCRIPT="$startup_parity_script"
  elif [[ "$lane" == "perf" ]]; then
    # UI-performance scenarios (frame probe + marked windows) on the paired
    # physical iPhone. The run ID reaches the app per scenario launch as
    # QVOICE_IOS_DEVICE_RUN_ID so the run-scoped device manifest exists for
    # canonical-hardware verification. Run preconditions: Low Power Mode off
    # and nominal thermals — the checker's 55-65 Hz cadence band fail-closes
    # on the quiet ios-idle-baseline sentinel when the pinned 60 Hz display
    # link was not honored (warn-only on interactive scenarios, where block
    # cadence conflates re-pacing with the stalls being measured).
    only_test="VocelloiOSUITests/VocelloiOSPerfUITests"
    perf_run_started_epoch_ms="$(($(date +%s) * 1000))"
    export TEST_RUNNER_QVOICE_IOS_PERF_RUN_ID="$run_id"
  elif [[ "$lane" == "enroll-clone-fixture" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSFixtureEnrollmentUITests/testEnrollBenchmarkCloneFixtureFromDocuments"
  elif [[ "$lane" == "purchase" ]]; then
    only_test="VocelloiOSPurchaseUITests/VocelloiOSPurchaseUITests/testLocalPurchaseLifecycle"
    export TEST_RUNNER_QVOICE_IOS_PURCHASE_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_IOS_PURCHASE_SCENARIO="$scenario_argument"
    purchase_fixture_digest="$(shasum -a 256 "$ROOT_DIR/Tests/Fixtures/VocelloExports.storekit" | cut -d ' ' -f 1)"
    export TEST_RUNNER_QVOICE_IOS_PURCHASE_FIXTURE_SHA256="$purchase_fixture_digest"
  elif [[ "$lane" == "saved-voice-lifecycle" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSSavedVoiceLifecycleUITests/testImportPreviewHandoffAndDeleteSavedVoice"
  elif [[ "$lane" == "screen-protection" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSScreenProtectionUITests/testConfiguredAutoLockAction"
    # Runner-only authorization; never forwarded into a product process.
    export TEST_RUNNER_QVOICE_IOS_SCREEN_PROTECTION_ACTION="$scenario_argument"
  elif [[ "$lane" == "control-audit" ]]; then
    only_test="VocelloiOSUITests/VocelloiOSControlAuditUITests/testConfiguredControlAuditScenario"
    export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_SOURCE_ID="$audit_source_id"
    export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_SCENARIO="$control_scenario"
    TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_PLAN_B64="$(<"$out/control-audit-plan.zlib.b64")"
    export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_PLAN_B64
    export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_TAKE_START="$control_resume_take_start"
    export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_TAKE_LIMIT="$control_take_limit"
    # Test-runner metadata only; never added to spoken text or application state.
    export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_CARRIERS_B64="W10="
    if [[ -n "$control_resume" ]]; then
      TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_CARRIERS_B64="$(python3 -c 'import base64,json,sys; print(base64.b64encode(json.dumps(json.load(open(sys.argv[1]))["seedCarriers"]).encode()).decode())' "$out/control-resume-state.json")"
      export TEST_RUNNER_QVOICE_IOS_CONTROL_AUDIT_CARRIERS_B64
    fi
  else
    only_test="VocelloiOSUITests/VocelloiOSModelDownloadUITests/testConfiguredModelManagementScenario"
    export TEST_RUNNER_QVOICE_IOS_MODEL_MANAGEMENT_RUN_ID="$run_id"
    export TEST_RUNNER_QVOICE_IOS_MODEL_MANAGEMENT_SCENARIO="$model_scenario"
    export TEST_RUNNER_QVOICE_IOS_MODEL_MANAGEMENT_ITERATIONS="$model_iterations"
    # A/B arm selection for the MD-2 device comparison: forwarded to the test
    # runner, which passes it into the app as the registered
    # QVOICE_DOWNLOAD_ENGINE_PROFILE debug knob (inert without QWENVOICE_DEBUG,
    # which the UI-test base case already sets for the isolated app).
    if [[ -n "$engine_profile" ]]; then
      export TEST_RUNNER_QVOICE_IOS_DOWNLOAD_ENGINE_PROFILE="$engine_profile"
    fi
  fi

  test_selection_args=("-only-testing:$only_test")
  if [[ "$lane" == "smoke" && -z "$scenario_argument" ]]; then
    test_selection_args+=("-only-testing:VocelloiOSUITests/VocelloiOSSmokeUITests/testRecordThenPlayReviewsTheClip")
    test_selection_args+=("-only-testing:VocelloiOSUITests/VocelloiOSSmokeUITests/testStudioModesKeepTheirDockLayout")
    test_selection_args+=("-only-testing:VocelloiOSUITests/VocelloiOSSmokeUITests/testZLongFormProjectJourney")
  fi
  if [[ "$lane" == "smoke" && "$scenario_argument" == "background-warmup" ]]; then
    test_selection_args+=("-only-testing:VocelloiOSUITests/VocelloiOSSmokeUITests/testLeavingDuringColdTakeWarmupKeepsTheAppRunning")
  fi
  note "physical-iPhone XCUITest $lane on $device → $out"
  # Split build-for-testing as its own `ui-build` step before arming
  # `ui_test_attempted=1` (matching macOS): a build failure fails cleanly
  # without running test-summary or xcresult attachment collection.
  ios_ui_build_for_testing || exit $?
  xcuitest_status=0
  ui_test_attempted=1
  if required_step_run "$step_ledger" xcuitest run_xcodebuild xcb_run test-without-building \
      -xctestrun "$ios_ui_xctestrun" -destination "id=$device" \
      -resultBundlePath "$result" -collect-test-diagnostics never \
      "${test_selection_args[@]}" -parallel-testing-enabled NO; then
    xcuitest_status=0
  else
    xcuitest_status=$?
    warn "physical-iPhone XCUITest failed; collecting forensics before returning failure"
  fi
  # Preserve the result-owned OS/build identity for delayed, offline evidence
  # publication. Publishing must not require the phone to remain connected
  # after the test has completed.
  if [[ -d "$result" ]]; then
    xcrun xcresulttool get test-results summary \
      --path "$result" --compact >"$out/xcresult-test-summary.json" \
      2>"$out/xcresult-summary.log" || true
  fi
  if [[ ( "$lane" == "startup-parity" || "$lane" == "control-audit" || "$lane" == "purchase" ) \
      && "$xcuitest_status" -ne 0 ]]; then
    if [[ "$lane" == "startup-parity" ]]; then
      printf 'scripts/ui_test.sh ios startup-parity --script-file %q\n' \
        "$startup_parity_script_file" >"$out/exact-manual-rerun-command.txt"
    elif [[ "$lane" == "purchase" ]]; then
      printf 'scripts/ui_test.sh ios purchase --scenario %q --retain-result\n' "$scenario_argument" \
        >"$out/exact-manual-rerun-command.txt"
    else
      printf 'scripts/ui_test.sh ios control-audit --scenario %q\n' \
        "$control_scenario" >"$out/exact-manual-rerun-command.txt"
    fi
    if [[ -s "$out/xcresult-test-summary.json" ]]; then
      if python3 "$ROOT_DIR/scripts/ios_startup_reliability.py" classify-xcui-bootstrap \
          --xcodebuild-log "$out/xcodebuild.log" \
          --xcresult-summary "$out/xcresult-test-summary.json" \
          --run-id "$run_id" \
          --output "$out/xcui-bootstrap-classification.json" \
          >"$out/xcui-bootstrap-classifier.log" 2>&1; then
        warn "XCUITest failed before any test launched; bootstrap classification retained without retry"
      elif [[ "$lane" == "control-audit" ]] \
          && python3 "$ROOT_DIR/scripts/ios_startup_reliability.py" \
            classify-xcui-external-interruption \
            --xcodebuild-log "$out/xcodebuild.log" \
            --xcresult-summary "$out/xcresult-test-summary.json" \
            --run-id "$run_id" \
            --output "$out/xcui-external-interruption-classification.json" \
            >"$out/xcui-external-interruption-classifier.log" 2>&1; then
        warn "XCUITest was interrupted by a proved SpringBoard notification; evidence retained without retry"
      else
        note "$lane failure was not eligible for an infrastructure classification"
      fi
    else
      note "$lane failure has no readable xcresult summary; no bootstrap classification emitted"
    fi
  fi
  dsym_status=0
  if ! preserve_ios_ui_dsym; then
    dsym_status=1
    warn "the physical-iPhone XCUITest dSYM could not be preserved"
  fi

  model_diagnostics_status=0
  model_diagnosis_result="passed"
  if [[ "$lane" == "model-download" ]]; then
    if ! required_step_run "$step_ledger" model-download-diagnostics \
        pull_ios_model_download_diagnostics "$device" "$out/model-download-diagnostics"; then
      model_diagnostics_status=1
      warn "could not collect complete model-download diagnostics (see $out/model-download-diagnostics-pull.log)"
    fi
    if ! python3 "$ROOT_DIR/scripts/check_ios_model_management.py" \
        --artifact-dir "$out" \
        --diagnostics "$out/model-download-diagnostics" \
        --xcodebuild-log "$out/xcodebuild.log" \
        --attachments "$out/attachments" \
        --run-id "$run_id" \
        --scenario "$model_scenario" \
        >"$out/model-management-validator.log" 2>&1; then
      model_diagnostics_status=1
      warn "model-management diagnosis reported incomplete or inconsistent evidence"
    fi
    if [[ -f "$out/model-management-summary.json" ]]; then
      if ! model_diagnosis_result="$(python3 - "$out/model-management-summary.json" <<'PY'
import json, pathlib, sys

result = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("result")
if result not in {"passed", "diagnosedFailure"}:
    raise SystemExit(f"unsupported model-management diagnosis result: {result!r}")
print(result)
PY
)"; then
        model_diagnostics_status=1
        warn "could not read the model-management diagnosis result"
      fi
    else
      model_diagnostics_status=1
      warn "model-management diagnosis summary is missing"
    fi
  fi

  startup_parity_status=0
  if [[ "$lane" == "startup-parity" ]]; then
    if ! pull_ios_run_diagnostics "$device" "$run_id" \
        "$out/startup-parity-diagnostics" "$out/startup-parity-pull.log"; then
      startup_parity_status=1
      warn "could not pull startup-parity telemetry"
    elif ! required_step_run "$step_ledger" startup-parity-validation \
        python3 "$ROOT_DIR/scripts/ios_startup_reliability.py" validate-ui-parity \
        --xcodebuild-log "$out/xcodebuild.log" \
        --diagnostics "$out/startup-parity-diagnostics" \
        --run-id "$run_id" \
        --output "$out/startup-parity-summary.json" \
        >"$out/startup-parity-validator.log" 2>&1; then
      startup_parity_status=1
      warn "visible UI and engine request receipt did not prove parity"
    fi
  fi

  control_audit_status=0
  if [[ "$lane" == "control-audit" ]]; then
    if ! required_step_run "$step_ledger" control-observation-collection \
        python3 "$ROOT_DIR/scripts/ios_control_audit.py" collect-observations \
        --manifest "$out/attachments/manifest.json" \
        --attachments "$out/attachments" \
        --output "$out/control-observations-current.jsonl" \
        >"$out/control-observation-collector.log" 2>&1
    then
      control_audit_status=1
      warn "could not collect control-audit observation attachments"
    fi
    if ! python3 - "$out/control-observations-prior.jsonl" \
        "$out/control-observations-current.jsonl" "$out/control-observations.jsonl" <<'PY'
import pathlib, sys
prior, current, output = map(pathlib.Path, sys.argv[1:])
lines = []
for source in (prior, current):
    if source.is_file():
        lines.extend(line for line in source.read_text(encoding="utf-8").splitlines() if line.strip())
output.write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")
PY
    then
      control_audit_status=1
      warn "could not compose current and source-bound resume observations"
    fi
    if [[ "$control_scenario" == "generation" || "$control_scenario" == "all" ]]; then
      if ! pull_ios_run_diagnostics "$device" "$run_id" \
          "$out/control-audit-diagnostics" "$out/control-audit-diagnostics-pull.log"; then
        control_audit_status=1
        warn "could not pull run-scoped control-audit generation telemetry"
      elif ! required_step_run "$step_ledger" control-audit-device-correlation \
          python3 "$ROOT_DIR/scripts/ios_control_audit.py" validate-device \
            --plan "$out/control-audit-plan.json" \
            --observations "$out/control-observations-current.jsonl" \
            --diagnostics "$out/control-audit-diagnostics" \
            --evidence-version 2 --attachments "$out/attachments" \
            --output "$out/control-audit-generation-correlation.json" \
          >"$out/control-audit-generation-validator.log" 2>&1; then
        control_audit_status=1
        warn "control-audit visible requests, engine receipts, or QC evidence diverged"
      fi
    fi
    control_compose_args=(
      --run-metadata "$out/run.json"
      --plan "$out/control-audit-plan.json"
      --observations "$out/control-observations.jsonl"
      --output "$out/control-audit-summary.json"
    )
    if [[ -f "$out/xcui-bootstrap-classification.json" ]]; then
      control_compose_args+=(
        --bootstrap-classification "$out/xcui-bootstrap-classification.json"
      )
    fi
    if [[ -f "$out/xcui-external-interruption-classification.json" ]]; then
      control_compose_args+=(
        --external-interruption-classification \
          "$out/xcui-external-interruption-classification.json"
      )
    fi
    if ! required_step_run "$step_ledger" control-audit-composition \
        python3 "$ROOT_DIR/scripts/ios_control_audit.py" compose \
          "${control_compose_args[@]}" \
        >"$out/control-audit-composer.log" 2>&1; then
      control_audit_status=1
      warn "control-audit composition found a required failure or unexplained omission"
    fi
  fi

  purchase_status=0
  if [[ "$lane" == "purchase" ]]; then
    if ! required_step_run "$step_ledger" purchase-validation \
        python3 "$ROOT_DIR/scripts/ios_purchase_acceptance.py" \
          --log "$out/xcodebuild.log" --run-id "$run_id" \
          --fixture-sha256 "$purchase_fixture_digest" \
          --scenario "$scenario_argument" --require-restoration \
          --output "$out/local-purchase-summary.json"; then
      purchase_status=1
      warn "local StoreKit evidence incomplete; retained result is not purchase acceptance"
    fi
  fi
  crash_delta_status=0
  if ! required_step_run "$step_ledger" crash-delta check_ios_crash_delta; then
    crash_delta_status=1
    warn "could not establish a clean post-run iPhone crash delta"
  fi
  # Collect failed smoke evidence before the aggregate exit. A passing diagnostic
  # subset never converts a failed XCTest into a successful run.
  smoke_diagnostics_status=0
  # Model maintenance, the startup Retry proof, the background warm-up check,
  # record-then-play and studio-layout generate nothing, so they have no smoke
  # diagnostics to gate.
  # The long-form journey generates but never forces the full smoke's critical
  # memory event, so the memory-pressure gate does not apply to it either.
  if [[ "$lane" == "smoke" && "$scenario_argument" != "update-models" \
      && "$scenario_argument" != "startup-retry" && "$scenario_argument" != "background-warmup" \
      && "$scenario_argument" != "record-then-play" && "$scenario_argument" != "long-form" \
      && "$scenario_argument" != "studio-layout" ]]; then
    if ! required_step_run "$step_ledger" smoke-diagnostics validate_ios_smoke; then
      smoke_diagnostics_status=1
      warn "iOS smoke memory-pressure diagnostics gate failed"
    fi
  fi
  if (( xcuitest_status != 0 || dsym_status != 0 || model_diagnostics_status != 0 || startup_parity_status != 0 || control_audit_status != 0 || crash_delta_status != 0 || smoke_diagnostics_status != 0 || purchase_status != 0 )); then
    warn "physical-iPhone $lane failed; complete available forensics are preserved in $out"
    (( xcuitest_status == 0 )) || exit "$xcuitest_status"
    exit 1
  fi
  write_build_provenance "$IOS_DERIVED/last-build.json" \
    "scripts/ui_test.sh ios $lane" VocelloiOSUI Release "id=$device" arm64 \
    O automatic "$IOS_DERIVED" "$QVOICE_XCODE_SOURCE_PACKAGES" \
    "$IOS_DERIVED/Build/Products/Release-iphoneos/Vocello.app/Vocello"
  write_build_provenance "$out/last-build.json" \
    "scripts/ui_test.sh ios $lane" VocelloiOSUI Release "id=$device" arm64 \
    O automatic "$IOS_DERIVED" "$QVOICE_XCODE_SOURCE_PACKAGES" \
    "$IOS_DERIVED/Build/Products/Release-iphoneos/Vocello.app/Vocello"
  [[ "$lane" != "benchmark" ]] || required_step_run "$step_ledger" \
    benchmark-validation validate_ios_benchmark \
    || die "iOS benchmark telemetry gate failed"
  [[ "$lane" != "perf" ]] || required_step_run "$step_ledger" \
    perf-validation validate_ios_ui_perf \
    || die "iOS ui-perf evidence gate failed"
fi

ui_finalize_collections \
  || die "UI evidence collection or owned-process cleanup failed (see $out/ui-finalization.json)"
finished_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
note "per-test results:"
# A summary that disagrees with the log's own totals (exit 3) means the log is
# truncated or the run was interrupted; a PASS cannot be recorded on it. Exit 4
# means a consistent run without one of the lane's expected tests (audit T10).
test_summary_status=0
write_test_summary --expect-lane-tests || test_summary_status=$?
(( test_summary_status != 4 )) \
  || die "an expected $platform $lane test did not run or was skipped (config/ui-lane-tests.json; see $out/test-results.json); the run cannot be recorded as passed"
(( test_summary_status == 0 )) \
  || die "test-results.json is inconsistent with the xcodebuild log; the run cannot be recorded as passed"
final_run_status="passed"
if [[ "$lane" == "control-audit" && -f "$out/control-audit-summary.json" ]]; then
  final_run_status="$(python3 - "$out/control-audit-summary.json" <<'PY'
import json, pathlib, sys
summary = json.loads(pathlib.Path(sys.argv[1]).read_text())
print("passedWithWarnings" if summary.get("shard", {}).get("result") == "passedWithWarnings" else "passed")
PY
)"
fi
if [[ "$platform" == "ios" && "$lane" == "model-download" \
    && "$model_scenario" == "diagnose" && "${model_diagnosis_result:-passed}" == "diagnosedFailure" ]]; then
  final_run_status="diagnosedFailure"
fi

# Preserve the existing PASS-only history publisher input for these two lanes.
# This is provisional: run_finalized stays false and the exit trap overwrites
# it with failed if publication or required-step finalization fails. Control
# audits never take this path; their status stays running until finalization.
if [[ "$lane" == "benchmark" || "$lane" == "perf" ]]; then
  write_run_metadata passed "$finished_at" 0
fi

# What --no-publish leaves instead of a tracked record (audit B4).
record_publication_skipped() {
  printf '{"schemaVersion":1,"published":false,"reason":"--no-publish"}\n' >"$out/publication-skipped.json"
}

# Publication of a passed benchmark or perf run. A benchmark always has
# evidence. UI-7 (macOS) / IUI-6 (iOS): a perf run publishes only when the
# checker emitted evidence (canonical hardware); non-canonical hosts keep
# local-only reports by design. With --no-publish neither lane calls
# benchmark_history.py, so no file under benchmarks/ changes.
publish_lane_history() {
  local kind history_record
  case "$lane" in
    benchmark) kind="benchmark" ;;
    perf) kind="ui-perf"; [[ -f "$out/benchmark-evidence.json" ]] || return 0 ;;
    *) return 0 ;;
  esac
  if (( no_publish == 1 )); then
    if [[ "$lane" == "benchmark" ]]; then
      # history-publication is a required step of the benchmark workflows
      # (config/orchestration-contract.json): it runs, and what it does is
      # record that the publication was skipped on request.
      required_step_run "$step_ledger" history-publication record_publication_skipped \
        || die "could not record the skipped publication in $out"
    else
      record_publication_skipped
    fi
    note "not published (--no-publish): no tracked $kind record; to publish this run later: python3 scripts/benchmark_history.py record --artifact-dir '$out'"
    return 0
  fi
  if ! history_record="$(required_step_run "$step_ledger" history-publication \
      python3 "$ROOT_DIR/scripts/benchmark_history.py" record --artifact-dir "$out")"; then
    die "$lane lane passed, but history publication failed; evidence is preserved in $out (repair: python3 scripts/benchmark_history.py record --artifact-dir '$out')"
  fi
  note "tracked $kind record → $history_record"
}
publish_lane_history

# Control audits remain running until all required steps finish. Retention
# leaves their unfinalized bundle untouched and can prune older completed runs.
retention_status=0
retention_started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [[ "$final_run_status" == "diagnosedFailure" ]]; then
  note "retained correctly classified diagnostic failure evidence"
elif "$ROOT_DIR/scripts/clean_build_caches.sh" --prune-ui-results --ui-keep 1 --quick \
    >"$out/result-retention.log" 2>&1; then
  note "pruned superseded XCUITest results (latest passing result retained per platform, lane and scenario)"
else
  retention_status=1
  warn "could not prune superseded XCUITest results (see $out/result-retention.log)"
fi
required_step_record "$step_ledger" result-retention "$retention_status" "$retention_started_at"

required_steps_finalize "$step_ledger" \
  || die "$platform $lane required-step ledger did not pass"
write_run_metadata "$final_run_status" "$finished_at" 0
run_finalized=1

if [[ "$final_run_status" == "diagnosedFailure" ]]; then
  note "$platform $lane DIAGNOSTIC COMPLETE (diagnosedFailure) · $out"
elif [[ "$final_run_status" == "passedWithWarnings" ]]; then
  note "$platform $lane COMPLETED WITH QUALITY WARNINGS (not promotion PASS) · $out"
else
  note "$platform $lane PASS$(benchmark_refused_suffix) · $out"
fi
