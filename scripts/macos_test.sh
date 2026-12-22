#!/usr/bin/env bash
# macOS deterministic testing and telemetry driver.
#
# macOS is the native development host. The engine runs IN-PROCESS in the app
# (since 2026-09-15, plan macos-ios-convergence-2026-09), exactly like the iOS app
# and the CLI. Build/run/release stay in scripts/build.sh; this script adds the lanes.
#
# usage:
#   scripts/macos_test.sh preflight [--strict-models]  # Xcode + app + dSYMs + model status
#   scripts/macos_test.sh metal-test [--only Class[/test]] [--installed] | [--ci | --record-receipt]
#                                                    # Metal 4 XCTest, synthetic by default, no downloads
#   scripts/macos_test.sh core-test [--only A,B] [--repeat N]
#                                                    # VocelloCoreTests (no models by default)
#                                                    # --repeat N: build once, run up to N times, stop at the first
#                                                    #   failure (flaky hunting; the log is the failing iteration's)
#                                                    # opt-in: QWENVOICE_ENABLE_TSAN=1
#   scripts/macos_test.sh tsan                      # core TSan subset (push CI blocking job + nightly cold run)
#   scripts/macos_test.sh lang-bench [--subset quick|full] [--label RUN_ID]
#                                                 # headless macOS language-hint matrix (vocello CLI),
#                                                 # spoken content and gate on QC v2 (scripts/qc.py)
#   scripts/macos_test.sh qc-takes [--split calibration|confirmation] [--languages a,b]
#                                  [--cells standard,clone,cross-lingual|long-form] [--label L]
#                                                 # QC v2 take pool (vocello batch), then qc.py run and queue
#   scripts/macos_test.sh test [--coverage|--shipped-config]  # Core + Qwen3 runtime tests (no UI)
#                                                    # --coverage: llvm-cov line coverage (rebuilds instrumented; opt-in)
#                                                    # --shipped-config: owned code -O whole-module (still testable),
#                                                    #   the facade package in release with testability enabled
#   scripts/macos_test.sh telemetry-overhead        # seeded PCM + RTF/TTFC (explicit, model-dependent)
#   scripts/macos_test.sh crashes [--test]          # collect + xcsym-symbolicate .ips (app)
#   scripts/macos_test.sh debug                     # LLDB attach guidance (app PID)
#   scripts/macos_test.sh logs                      # retained os_log → build/artifacts/macos/logs/<run>.log
#   scripts/macos_test.sh profile [--kind cpu|memory|metal|witness] [--no-publish] [--keep-trace] [--allow-dirty] [spec]
#                                                    # exact-PID xctrace vocello bench
#   scripts/macos_test.sh memory [--no-publish] [--label ID]        # retained-memory qualification sequence
#   scripts/macos_test.sh gate                      # inputs → build_foundation → test → crashes
#                                                    # optional: QWENVOICE_GATE_BENCH=1 adds a bench preflight
#                                                    # and a bounded, seeded vocello bench compared with the
#                                                    # committed baseline; QWENVOICE_GATE_BENCH_SEED=1 adds the
#                                                    # run to the staged baseline instead (exit 3 = inconclusive)
#   scripts/macos_test.sh release-readiness         # deterministic packaging gate (no UI)
#   scripts/macos_test.sh models check|ensure|install  # test model fixture (Speed variant)
#   scripts/macos_test.sh help

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_DIR="$ROOT_DIR/scripts"
# shellcheck source=lib/build_paths.sh
. "$SCRIPT_DIR/lib/build_paths.sh"
# shellcheck source=lib/python.sh
. "$SCRIPT_DIR/lib/python.sh"
# shellcheck source=lib/build_cache.sh
. "$SCRIPT_DIR/lib/build_cache.sh"
. "$SCRIPT_DIR/lib/host_preflight.sh"
. "$SCRIPT_DIR/lib/shared.sh"
. "$SCRIPT_DIR/lib/required_steps.sh"
. "$SCRIPT_DIR/lib/test_models.sh"
test_models_init "$ROOT_DIR"
# The lane's data steps, tested in scripts/tests/test_mac_lane_data.py. Resolved once, so a
# sandbox that moves SCRIPT_DIR still reaches the real module.
LANE_DATA="$SCRIPT_DIR/lib/mac_lane_data.py"
APP_NAME="Vocello"
BUNDLE_ID="com.qwenvoice.app"
APP_BUNDLE="$QVOICE_BUILD_ROOT/$APP_NAME.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
DSYM_DIR="$QVOICE_SYMBOLS_MACOS"

capture_benchmark_source() {
  local artifacts="$1"
  python3 "$SCRIPT_DIR/publish_benchmark_history.py" snapshot \
    --output "$artifacts/benchmark-source.json" --crash-scope macos >/dev/null \
    || die "could not capture pre-run benchmark provenance"
}

require_profile_model() {
  local mode="$1" variant="$2"
  case "$mode" in custom|design|clone) ;; *) die "profile mode must be custom, design, or clone" ;; esac
  case "$variant" in speed|quality) ;; *) die "profile variant must be speed or quality" ;; esac
  require_mac_benchmark_models "pro_${mode}_${variant}"
  [[ "$mode" != "clone" ]] || require_mac_benchmark_clone_fixture
}

# Bash 3.2 has no timed `wait`. Treat a disappeared or zombie child as
# waitable, then let the caller collect its real exit status with `wait`.
profile_child_finished() {
  local pid="$1" state=""
  [[ -n "$pid" ]] || return 0
  kill -0 "$pid" >/dev/null 2>&1 || return 0
  state="$(ps -o state= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ -z "$state" || "$state" == *Z* ]]
}

# Bash 3.2 unwinds function-local variables before an EXIT trap executes. Keep
# the one active profile's owned process/retention state in explicitly prefixed
# globals so failure cleanup is effective rather than a static-looking no-op.
PROFILE_TRACE_ACTIVE=0
PROFILE_TRACE_PUBLISHED=0
PROFILE_TRACE_KIND=""
PROFILE_TRACE_PHASE=""
PROFILE_TRACE_ARTIFACTS=""
PROFILE_TRACE_PATH=""
PROFILE_TRACE_TARGET_PID=""
PROFILE_TRACE_LAUNCHER_PID=""
PROFILE_TRACE_XCTRACE_PID=""

profile_failure_cleanup() {
  local status=$?
  trap - EXIT
  set +e
  [[ -z "$PROFILE_TRACE_XCTRACE_PID" ]] \
    || kill "$PROFILE_TRACE_XCTRACE_PID" >/dev/null 2>&1 || true
  [[ -z "$PROFILE_TRACE_TARGET_PID" ]] \
    || kill -CONT "$PROFILE_TRACE_TARGET_PID" >/dev/null 2>&1 || true
  [[ -z "$PROFILE_TRACE_TARGET_PID" ]] \
    || kill "$PROFILE_TRACE_TARGET_PID" >/dev/null 2>&1 || true
  [[ -z "$PROFILE_TRACE_LAUNCHER_PID" ]] \
    || kill "$PROFILE_TRACE_LAUNCHER_PID" >/dev/null 2>&1 || true
  if (( status != 0 && PROFILE_TRACE_ACTIVE == 1 && PROFILE_TRACE_PUBLISHED == 0 )); then
    python3 "$SCRIPT_DIR/lib/profile_trace_retention.py" mark-failure \
      --root "$ROOT_DIR" --platform macos --kind "$PROFILE_TRACE_KIND" \
      --artifact-dir "$PROFILE_TRACE_ARTIFACTS" --trace "$PROFILE_TRACE_PATH" \
      --phase "$PROFILE_TRACE_PHASE" --exit-code "$status" >/dev/null \
      || warn "could not compact older failed $PROFILE_TRACE_KIND profile traces"
  fi
  exit "$status"
}

ensure_app() { [[ -d "$APP_BUNDLE" ]] || "$SCRIPT_DIR/build.sh" build; }

# Xcode 26.6 can finish compilation and then wait indefinitely before spawning
# `xctest` for hostless macOS bundles. Keep Xcode responsible for compilation,
# then execute the built deterministic bundles directly through the native runner.
# (Re-verified 2026-09-11 for CCA-09: `xcodebuild test-without-building` is not the
# route; structured results come from scripts/lib/xctest_summary.py and coverage
# from llvm-cov over the directly run bundles when --coverage is requested.)
build_mac_test_bundles() {
  local log_path="$1"
  local tsan="${QWENVOICE_ENABLE_TSAN:-0}"
  local coverage_setting="NO"
  [[ "${QVOICE_COVERAGE:-0}" != "1" || "$tsan" == "1" ]] || coverage_setting="YES"
  [[ "$tsan" == "0" || "$tsan" == "1" ]] \
    || die "QWENVOICE_ENABLE_TSAN must be 0 or 1"
  local sanitizer_setting="NO"
  local derived_data="$QVOICE_XCODE_MACOS_DERIVED"
  local build_command="scripts/macos_test.sh test"
  if [[ "$tsan" == "1" ]]; then
    sanitizer_setting="YES"
    derived_data="$QVOICE_XCODE_MACOS_TSAN_DERIVED"
    build_command="scripts/macos_test.sh tsan"
    note "Thread Sanitizer enabled for this deterministic test build"
  fi
  mkdir -p "$(dirname "$log_path")"
  if [[ "$tsan" == "0" && -d "$derived_data/Build/Products" ]]; then
    # Xcode does not always remove a sanitizer runtime left by an older shared-
    # cache build. Delete only that generated toolchain dylib before constructing
    # a normal product; all source, packages, and other cache products stay intact.
    find "$derived_data/Build/Products" -type f \
      -name 'libclang_rt.tsan_osx_dynamic.dylib' -delete
  fi
  ensure_project_regenerated || return 1
  ensure_spm_resolved "$QVOICE_SCRATCH_PACKAGE_RESOLUTION" "$QVOICE_XCODE_SOURCE_PACKAGES" \
    macos-test QwenVoice Release 'platform=macOS,arch=arm64' || return 1
  local xcode_status=0
  xcb_run build-for-testing -project "$ROOT_DIR/QwenVoice.xcodeproj" -scheme QwenVoice \
    -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived_data" \
    -clonedSourcePackagesDirPath "$QVOICE_XCODE_SOURCE_PACKAGES" \
    -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
    -enableThreadSanitizer "$sanitizer_setting" \
    -enableCodeCoverage "$coverage_setting" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="-" \
    CODE_SIGN_ALLOW_ENTITLEMENTS_MODIFICATION=YES \
    QVOICE_INTERNAL_DIAGNOSTICS_SWIFT_FLAG=-DVOCELLO_INTERNAL_DIAGNOSTICS \
    "${QVOICE_OWNED_DEV_SETTINGS[@]}" > "$log_path" 2>&1 || xcode_status=$?
  (( xcode_status == 0 )) || return "$xcode_status"
  # How much the arena actually rebuilt: the number that proves a warm cache
  # (MV-01) and shows up in the CI step log.
  local compile_tasks
  compile_tasks="$(grep -c '^SwiftCompile ' "$log_path" 2>/dev/null || true)"
  note "test bundles built: ${compile_tasks:-0} SwiftCompile task(s) in $derived_data"
  local products="$derived_data/Build/Products/Release"
  if [[ "$tsan" == "1" ]]; then
    assert_macos_tsan_bundle_architectures "$products/Vocello.app" || return 1
  else
    assert_macos_bundle_arm64_only "$products/Vocello.app" || return 1
  fi
  if [[ "$tsan" == "0" ]]; then
    preserve_macos_dsyms "$products" "$products/Vocello.app" "$QVOICE_SYMBOLS_MACOS" || return 1
  fi
  # The owned code's optimization as built: -Onone, or -O under --shipped-config.
  local owned_optimization=Onone
  if [[ " ${QVOICE_OWNED_DEV_SETTINGS[*]} " == *" QVOICE_OWNED_SWIFT_OPTIMIZATION=-O "* ]]; then
    owned_optimization=O
  fi
  write_build_provenance "$derived_data/last-build.json" \
    "$build_command" QwenVoice Release \
    "platform=macOS,arch=arm64" arm64 "$owned_optimization" ad-hoc \
    "$derived_data" "$QVOICE_XCODE_SOURCE_PACKAGES" || return 1
  if [[ "$tsan" == "0" ]]; then
    write_build_provenance "$QVOICE_SYMBOLS_MACOS/last-build.json" \
      "$build_command" QwenVoice Release \
      "platform=macOS,arch=arm64" arm64 "$owned_optimization" ad-hoc \
      "$derived_data" "$QVOICE_XCODE_SOURCE_PACKAGES" || return 1
  fi
}

# A bundle or the runtime package's tests normally finish in one or two minutes; a hung
# test is stopped at this deadline with stack samples beside its log (audit W-11).
# QVOICE_MAC_TEST_DEADLINE_SECONDS overrides it; 0 disables it.
mac_test_deadline_seconds() {
  echo "${QVOICE_MAC_TEST_DEADLINE_SECONDS:-900}"
}

# Test execution holds the host-wide native lock to avoid overlapping builds.
run_mac_test_bundle() {
  local status=0
  if ! acquire_native_lock "macos-test:xctest:$1"; then
    echo "could not acquire the host native lock ($QVOICE_NATIVE_LOCK)" > "$2"
    return 1
  fi
  run_with_deadline "$(mac_test_deadline_seconds)" "$2" _run_mac_test_bundle "$@" || status=$?
  release_native_lock
  return "$status"
}

_run_mac_test_bundle() {
  local bundle_name="$1" log_path="$2" tsan="${3:-0}" test_filter="${4:-}"
  local derived_data="$QVOICE_XCODE_MACOS_DERIVED"
  [[ "$tsan" != "1" ]] || derived_data="$QVOICE_XCODE_MACOS_TSAN_DERIVED"
  local products="$derived_data/Build/Products/Release"
  local bundle="$products/$bundle_name.xctest"
  local tsan_runtime="$bundle/Contents/Frameworks/libclang_rt.tsan_osx_dynamic.dylib"
  local xctest_runner=""
  [[ -d "$bundle" ]] || { echo "missing test bundle: $bundle" > "$log_path"; return 1; }
  [[ "$tsan" == "0" || "$tsan" == "1" ]] \
    || { echo "invalid TSan test-runner mode: $tsan" > "$log_path"; return 1; }
  if [[ "$tsan" == "1" ]]; then
    [[ -f "$tsan_runtime" ]] \
      || { echo "missing embedded ThreadSanitizer runtime: $tsan_runtime" > "$log_path"; return 1; }
    xctest_runner="$(xcrun --find xctest 2>/dev/null || true)"
    [[ -x "$xctest_runner" ]] \
      || { echo "could not resolve Xcode's xctest runner" > "$log_path"; return 1; }
    # Launch the resolved runner directly. Starting it through xcrun causes macOS
    # to strip DYLD_INSERT_LIBRARIES before xctest starts, loading TSan too late.
    if [[ -n "$test_filter" ]]; then
      DYLD_INSERT_LIBRARIES="$tsan_runtime" DYLD_FRAMEWORK_PATH="$products" \
        "$xctest_runner" -XCTest "$test_filter" "$bundle" > "$log_path" 2>&1
    else
      DYLD_INSERT_LIBRARIES="$tsan_runtime" DYLD_FRAMEWORK_PATH="$products" \
        "$xctest_runner" "$bundle" > "$log_path" 2>&1
    fi
    return
  fi
  if [[ "${QVOICE_MAIN_THREAD_CHECKER:-0}" == "1" ]]; then
    # Report-only (audit P1-5): Xcode's Main Thread Checker logs each UI or AppKit call
    # made off the main thread and never stops the run. Like TSan, it is inserted into the
    # resolved runner, since xcrun would strip DYLD_INSERT_LIBRARIES; the count lands in
    # <log>.main-thread-checker.txt.
    local checker status=0
    checker="$(xcode-select -p 2>/dev/null)/usr/lib/libMainThreadChecker.dylib"
    xctest_runner="$(xcrun --find xctest 2>/dev/null || true)"
    [[ -f "$checker" && -x "$xctest_runner" ]] \
      || { echo "Main Thread Checker or the xctest runner is unavailable" > "$log_path"; return 1; }
    local -a filter_args=()
    [[ -z "$test_filter" ]] || filter_args=(-XCTest "$test_filter")
    DYLD_INSERT_LIBRARIES="$checker" DYLD_FRAMEWORK_PATH="$products" \
      "$xctest_runner" ${filter_args[@]+"${filter_args[@]}"} "$bundle" > "$log_path" 2>&1 || status=$?
    { grep -c "Main Thread Checker:" "$log_path" || true; } > "${log_path%.log}.main-thread-checker.txt"
    return "$status"
  fi
  if [[ -n "$test_filter" ]]; then
    DYLD_FRAMEWORK_PATH="$products" xcrun xctest -XCTest "$test_filter" "$bundle" > "$log_path" 2>&1
  else
    DYLD_FRAMEWORK_PATH="$products" xcrun xctest "$bundle" > "$log_path" 2>&1
  fi
}

# Structured per-bundle summary next to the raw log: <log>.test-results.json.
write_mac_test_summary() {
  local log_path="$1"
  local status=0
  python3 "$SCRIPT_DIR/lib/xctest_summary.py" "$log_path" "${log_path%.log}.test-results.json" --quiet --require-complete --selection "${2:-}" \
    || status=$?
  if (( status != 0 )); then
    warn "test summary incomplete or unparsable for $log_path (status $status)"
  fi
  return "$status"
}

# SwiftPM diagnostics can be written between fragments of an XCTest stdout line.
# Keep both streams verbatim, with only verdict stdout entering the parser.
run_runtime_test_command() {
  local log_path="$1"
  shift
  "$@" > "$log_path" 2> "${log_path%.log}.stderr.log"
}

# Opt-in llvm-cov export for the directly run bundles. The build must have used
# -enableCodeCoverage YES (QVOICE_COVERAGE=1); each bundle run sets LLVM_PROFILE_FILE
# under <artifacts>/profraw. Writes coverage.json (llvm-cov export, summary only)
# and coverage-summary.txt (per source root), and prints the total line coverage.
write_mac_coverage() {
  local artifacts="$1" products="$2"
  local profdata="$artifacts/coverage.profdata"
  local raw_count
  raw_count="$(find "$artifacts/profraw" -name '*.profraw' 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "$raw_count" == "0" ]]; then
    warn "coverage: no .profraw produced; was the build instrumented?"
    return 1
  fi
  xcrun llvm-profdata merge -sparse "$artifacts"/profraw/*.profraw -o "$profdata" || return 1
  local core_binary="$products/VocelloCoreTests.xctest/Contents/MacOS/VocelloCoreTests"
  [[ -x "$core_binary" ]] || { warn "coverage: no instrumented test binary found"; return 1; }
  xcrun llvm-cov export -format=text -summary-only -instr-profile "$profdata" \
    -ignore-filename-regex='(/Tests/|/\.build/|/SourcePackages/|/DerivedData/|/build/|/Packages/VocelloQwen3Core/Tests/)' \
    "$core_binary" > "$artifacts/coverage.json" 2>"$artifacts/coverage.err" || {
      warn "coverage: llvm-cov export failed (see $artifacts/coverage.err)"; return 1; }
  python3 "$LANE_DATA" coverage-summary \
    "$artifacts/coverage.json" "$artifacts/coverage-summary.txt" "$ROOT_DIR"
}

# Xcode embeds its universal ThreadSanitizer runtime in instrumented products even
# when every repository-owned target is built for arm64 only. Keep the product and
# release validator strict; this test-only validator permits exactly that named
# toolchain runtime, and only when it still contains an arm64 slice.
assert_macos_tsan_bundle_architectures() {
  local app_bundle="$1" candidate architectures=""
  assert_macho_arm64_only "$app_bundle/Contents/MacOS/Vocello" "Vocello executable" || return 1
  while IFS= read -r -d '' candidate; do
    /usr/bin/file -b "$candidate" 2>/dev/null | grep -q 'Mach-O' || continue
    if [[ "${candidate##*/}" == "libclang_rt.tsan_osx_dynamic.dylib" ]]; then
      architectures="$(/usr/bin/lipo -archs "$candidate" 2>/dev/null || true)"
      [[ " $architectures " == *" arm64 "* ]] || {
        echo "error: embedded ThreadSanitizer runtime lacks arm64 (found: ${architectures:-unknown})" >&2
        return 1
      }
      continue
    fi
    assert_macho_arm64_only "$candidate" "embedded Mach-O ${candidate#"$app_bundle"/}" || return 1
  done < <(find \
    "$app_bundle/Contents/MacOS" \
    "$app_bundle/Contents/Frameworks" \
    -type f -print0 2>/dev/null)
}

# crashes [--test]: collect macOS .ips crash reports (app) from
# ~/Library/Logs/DiagnosticReports and symbolicate against the preserved build dSYMs.
# `--test` SIGSEGVs a launched app to verify the capture→symbolicate lane end-to-end.
cmd_crashes() {
  local test_mode=0
  [[ "${1:-}" == "--test" ]] && test_mode=1
  local dr="$HOME/Library/Logs/DiagnosticReports"

  if (( test_mode )); then
    note "crash-lane self-test: launch + SIGSEGV the app to force a .ips…"
    ensure_app
    pkill -x "$APP_NAME" >/dev/null 2>&1 || true
    /usr/bin/open -na "$APP_BUNDLE"
    local pid=""
    for _ in {1..20}; do pid="$(pgrep -xn "$APP_NAME" || true)"; [[ -n "$pid" ]] && break; sleep 0.25; done
    [[ -n "$pid" ]] || die "could not find $APP_NAME PID to crash"
    note "SIGSEGV pid $pid"
    kill -SEGV "$pid" 2>/dev/null || true
    sleep 5   # let macOS write the .ips
  fi

  local dest
  dest="$QVOICE_ARTIFACTS_MACOS/crashes/crashes-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dest"
  note "collecting .ips from $dr (app: Vocello*)"
  local n=0 f
  shopt -s nullglob
  for f in "$dr"/Vocello-*.ips; do
    cp "$f" "$dest/" 2>/dev/null || true
    n=$((n+1))
  done
  shopt -u nullglob
  (( n == 0 )) && { note "no crash reports found."; rmdir "$dest" 2>/dev/null || true; return 0; }
  note "collected $n crash report(s) → $dest"

  [[ -d "$DSYM_DIR" ]] || { warn "no preserved dSYMs at $DSYM_DIR — run: scripts/build.sh build"; return 0; }
  note "── symbolication (optional xcsym when on PATH; otherwise Xcode Organizer) ──"
  for f in "$dest"/*.ips; do
    [[ -f "$f" ]] || continue
    if command -v xcsym >/dev/null 2>&1; then
      xcsym crash "$f" --dsym-dir "$DSYM_DIR" 2>&1 || warn "xcsym failed on $(basename "$f")"
    else
      warn "xcsym not on PATH — use Xcode Organizer, or consult the axiom:axiom-tools skill before installing xcsym:"
      warn "  xcsym crash \"$f\" --dsym-dir \"$DSYM_DIR\""
    fi
  done
}

# debug: launch the app and print the LLDB attach command. The engine runs inside
# the app process, so one attach covers UI and engine. Dev builds have hardened
# runtime OFF, so LLDB attaches directly (no get-task-allow needed).
cmd_debug() {
  ensure_app
  pkill -x "$APP_NAME" >/dev/null 2>&1 || true
  /usr/bin/open -na "$APP_BUNDLE"
  local app_pid=""
  for _ in {1..30}; do app_pid="$(pgrep -xn "$APP_NAME" || true)"; [[ -n "$app_pid" ]] && break; sleep 0.25; done
  [[ -n "$app_pid" ]] || die "$APP_NAME did not launch"
  note "debug: $APP_NAME running (pid $app_pid) — hardened runtime OFF, LLDB-attachable."
  note "  lldb -p $app_pid        # app + in-process engine"
  note "  (or Xcode → Debug → Attach to Process by PID)"
  note "  retained os_log: scripts/macos_test.sh logs   (subsystem $BUNDLE_ID)"
}

# logs: retain the app os_log (subsystem com.qwenvoice.app) to a file
# under build/artifacts/macos/logs/<run>.log. Ctrl-C to stop.
cmd_logs() {
  local out
  out="$QVOICE_ARTIFACTS_MACOS/logs/macos-logs-$(date +%Y%m%d-%H%M%S).log"
  mkdir -p "$(dirname "$out")"
  note "streaming os_log (subsystem $BUNDLE_ID) → $out (Ctrl-C to stop)"
  /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\"" 2>&1 | tee "$out"
  note "saved $out"
}

# profile_instrument_args KIND
# Sets PROFILE_INSTRUMENT_ARGS, the xctrace record instrument arguments of a
# profile KIND (cpu|memory|witness), and PROFILE_CAPTURE_INSTRUMENTS, the capture
# label publication checks. Every kind records os_signpost. The CPU and memory
# kinds add the Time Profiler sampler; the witness perturbs only by emitting its
# signposts, no CPU sampler (audit #50: the CPU Profiler cost warm tokens/s
# 29-80%). Time Profiler replaced CPU Profiler on 2026-09-26 (instrument-profile
# measurement version 4 on macOS): CPU Profiler programs the hardware counters
# (kpc), which needs root on macOS 27, while Time Profiler's timer sampling
# records unprivileged. Its trace exports time-profile rows (sample time and
# weight) instead of cpu-profile cycles. A memory profile records Allocations
# and VM Tracker through Apple's Allocations template, which configures VM
# Tracker with automatic snapshots disabled. A
# standalone VM Tracker instrument on a Blank trace enables stop-the-world
# automatic snapshots, which can suspend the exact target for 1-2 seconds and
# leave its in-process sampler blind for longer than the memory contract's
# unobserved-gap gate allows.
profile_instrument_args() {
  local kind="$1" cpu_instrument="Time Profiler"
  case "$kind" in
    memory)
      PROFILE_INSTRUMENT_ARGS=(--template "Allocations" --instrument "$cpu_instrument")
      PROFILE_CAPTURE_INSTRUMENTS="$cpu_instrument + Allocations + VM Tracker + os_signpost"
      ;;
    metal)
      PROFILE_INSTRUMENT_ARGS=(--template "Metal System Trace")
      PROFILE_CAPTURE_INSTRUMENTS="Metal System Trace + os_signpost"
      ;;
    witness)
      PROFILE_INSTRUMENT_ARGS=()
      PROFILE_CAPTURE_INSTRUMENTS="os_signpost"
      ;;
    *)
      PROFILE_INSTRUMENT_ARGS=(--instrument "$cpu_instrument")
      PROFILE_CAPTURE_INSTRUMENTS="$cpu_instrument + os_signpost"
      ;;
  esac
  PROFILE_INSTRUMENT_ARGS+=(--instrument os_signpost)
}

# require_profile_instruments
# Refuses, before any build or launch, a profile whose PROFILE_INSTRUMENT_ARGS
# name a template or instrument this Xcode's xctrace does not list. Listing
# does not prove an instrument records (CPU Profiler is listed on macOS 27 yet
# fails without root), but an unlisted one never does.
require_profile_instruments() {
  local templates instruments flag name i=0
  templates="$(xcrun xctrace list templates 2>/dev/null)" \
    || die "xctrace could not list its templates; check the selected Xcode (xcode-select -p)"
  instruments="$(xcrun xctrace list instruments 2>/dev/null)" \
    || die "xctrace could not list its instruments; check the selected Xcode (xcode-select -p)"
  while (( i < ${#PROFILE_INSTRUMENT_ARGS[@]} )); do
    flag="${PROFILE_INSTRUMENT_ARGS[i]}"
    name="${PROFILE_INSTRUMENT_ARGS[i + 1]:-}"
    case "$flag" in
      --template)
        grep -Fxq -- "$name" <<<"$templates" \
          || die "profile needs the Instruments template '$name', which 'xcrun xctrace list templates' does not list"
        ;;
      --instrument)
        grep -Fxq -- "$name" <<<"$instruments" \
          || die "profile needs the Instruments instrument '$name', which 'xcrun xctrace list instruments' does not list"
        ;;
      *) die "unexpected xctrace record argument: $flag" ;;
    esac
    i=$((i + 2))
  done
}

# profile [--kind cpu|memory|metal|witness] [--no-publish] [--keep-trace] [--allow-dirty] [spec]: Instruments/xctrace trace
# of a headless generation via the `vocello` CLI (engine in-process, the same engine code the
# app runs). The engine emits os_signpost intervals under subsystem com.qwenvoice.engine
# (categories 'runtime' and 'generation': the take-correlated prepare and generation-stream
# intervals) and com.qwenvoice.engine.qwen3 (category 'generation': the decode loop, 36
# intervals per step plus Token Read). The record publishes per-take statistics of those
# loop intervals, which must keep 36 per decode step: tokens + 1 steps for an EOS take,
# tokens for a token-capped one (audit #12).
# The CPU lane records Time Profiler + os_signpost over one cold and three warm medium takes
# (audit #99; CPU Profiler until 2026-09-26, see profile_instrument_args). The memory lane
# also records Allocations + VM Tracker in that same trace.
# The witness lane records os_signpost alone, no sampler, over the CPU lane's takes on the
# gate bench's seed: the low-perturbation timing witness (audit #50) whose warm tokens/s can
# be set against the gate bench's. Every kind needs a quiet host and a clean tree
# (--allow-dirty records an exploratory profile of uncommitted source). QVOICE_MAC_PROFILE_DURATION
# controls the capture window (seconds, default 90); QVOICE_MAC_MEMORY_PROFILE_DURATION
# overrides the memory safety cap (default 180). QVOICE_MAC_PROFILE_GRACE_TIMEOUT bounds target/tracer
# shutdown after the requested capture window (default 30 seconds for CPU, 60 for memory).
# Produces build/artifacts/macos/profiles/<run-id>/<run-id>.trace.
# --no-publish keeps the validated record and raw trace under that directory.
cmd_profile() {
  local kind="cpu"
  local spec=""
  local keep_trace=0 allow_dirty=0 no_publish=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --kind) kind="${2:-}"; shift 2 ;;
      --kind=*) kind="${1#*=}"; shift ;;
      --keep-trace) keep_trace=1; shift ;;
      --no-publish) no_publish=1; keep_trace=1; shift ;;
      --allow-dirty) allow_dirty=1; shift ;;
      -*) die "unknown profile flag: $1 (try --kind cpu|memory|metal|witness [--no-publish] [--keep-trace] [--allow-dirty])" ;;
      *) [[ -z "$spec" ]] || die "profile accepts one generation spec"; spec="$1"; shift ;;
    esac
  done
  case "$kind" in cpu|memory|metal|witness) ;; *) die "profile kind must be cpu, memory, metal or witness" ;; esac
  # A profile is a timing witness only on committed source (audit #99): five of
  # the first six profile records came from dirty trees.
  if (( allow_dirty == 0 )) \
    && [[ -n "$(git -C "$ROOT_DIR" status --porcelain=v1 --untracked-files=all 2>/dev/null)" ]]; then
    die "profile needs a clean tree; commit first, or pass --allow-dirty for an exploratory profile"
  fi
  spec="${spec:-custom:speed:Profile headless generation.}"
  [[ "$spec" == *:* ]] || spec="custom:speed:$spec"
  local mode="${spec%%:*}"
  local rest="${spec#*:}"
  local variant="${rest%%:*}"
  profile_instrument_args "$kind"
  local -a instrument_args=("${PROFILE_INSTRUMENT_ARGS[@]}")
  local capture_instruments="$PROFILE_CAPTURE_INSTRUMENTS"
  local duration="${QVOICE_MAC_PROFILE_DURATION:-90}"
  # Three warm takes, so a profile's per-take interval statistics are not one
  # sample (audit #99).
  local profile_length="medium" profile_warm="3"
  # Private comparisons need identical work on both commits. Keep published
  # profile defaults unchanged. The witness always uses the gate seed.
  local -a profile_seed_args=()
  if (( no_publish )) || [[ "$kind" == "witness" ]]; then
    profile_seed_args=(--seed "$GATE_BENCH_SEED")
  fi
  [[ "$kind" != "memory" ]] || duration="${QVOICE_MAC_MEMORY_PROFILE_DURATION:-180}"
  [[ "$kind" != "metal" ]] || duration="${QVOICE_MAC_METAL_PROFILE_DURATION:-120}"
  if [[ "$kind" == "memory" ]]; then
    # Retention has its own multi-take lane. The Instruments memory lane focuses
    # on one cold long take: this captures model-load and sustained-generation
    # peaks under the same unobserved-gap gate as every memory-qualified take.
    # The Allocations template above avoids automatic VM snapshots rather than
    # discounting profiler-induced sampler gaps.
    profile_length="long"
    profile_warm="0"
  elif [[ "$kind" == "metal" ]]; then
    # Metal System Trace captures native GPU command buffers and shader kernels
    # for Instruments / axiom_xcprof analysis (DW-04); 1 cold + 1 warm medium
    # take keeps raw trace size bounded.
    profile_length="medium"
    profile_warm="1"
  fi
  local tracer_start_timeout="${QVOICE_MAC_PROFILE_START_TIMEOUT:-30}"
  local default_profile_grace_timeout=30
  [[ "$kind" != "memory" ]] || default_profile_grace_timeout=60
  local profile_grace_timeout="${QVOICE_MAC_PROFILE_GRACE_TIMEOUT:-$default_profile_grace_timeout}"
  [[ "$duration" =~ ^[1-9][0-9]*$ ]] \
    || die "the selected macOS profile duration must be a positive whole number of seconds"
  [[ "$tracer_start_timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_MAC_PROFILE_START_TIMEOUT must be a positive whole number of seconds"
  [[ "$profile_grace_timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_MAC_PROFILE_GRACE_TIMEOUT must be a positive whole number of seconds"
  python3 "$SCRIPT_DIR/lib/profile_trace_retention.py" preflight \
    --root "$ROOT_DIR" --kind "$kind" >/dev/null \
    || die "profile disk-space preflight failed before launching the target"
  command -v xctrace >/dev/null 2>&1 || die "xctrace not found — install Xcode and use Instruments for native profiling"
  require_profile_instruments
  # Rebuild immediately before provenance capture so the recorded source and
  # executable identity cannot describe a stale CLI binary.
  "$SCRIPT_DIR/build.sh" cli-optimized >/dev/null
  require_profile_model "$mode" "$variant"
  local run_id
  run_id="mac-${kind}-profile-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_MACOS/profiles/$run_id"
  local runtime="$artifacts/runtime"
  # The launcher is disposable generated tooling, not durable profile evidence.
  # Keep it below the policy-owned transient scratch root so routine cleanup can
  # reclaim it without touching validated profile summaries.
  local suspended_launcher="$QVOICE_SCRATCH_TRANSIENT/tools/spawn-suspended"
  local suspended_launcher_source="$SCRIPT_DIR/lib/spawn_suspended.c"
  mkdir -p "$(dirname "$suspended_launcher")"
  if [[ ! -x "$suspended_launcher" || "$suspended_launcher_source" -nt "$suspended_launcher" ]]; then
    xcrun clang -O2 -Wall -Wextra "$suspended_launcher_source" -o "$suspended_launcher" \
      || die "could not build exact-PID suspended launcher"
  fi
  local trace="$artifacts/$run_id.trace"
  local toc="$artifacts/trace-toc.xml"
  local profile_summary="$artifacts/profile-summary.json"
  local history_record="$ROOT_DIR/benchmarks/runs/instrument-profile/$run_id.json"
  local retention_policy="summaryOnly"
  (( keep_trace == 0 )) || retention_policy="keptExplicitly"
  # xctrace cannot export a memory profile's allocation/VM tables or a Metal
  # System Trace's GPU shader tables, so both keep raw traces by default.
  [[ ( "$kind" != "memory" && "$kind" != "metal" ) || "$retention_policy" != "summaryOnly" ]] \
    || retention_policy="keptByDefault"
  local target_pid_file="$artifacts/target.pid"
  mkdir -p "$runtime"
  ln -s "$(debug_models_dir)" "$runtime/models"
  if [[ -f "$HOME/Library/Application Support/QwenVoice-Debug/voices/$MAC_TEST_CLONE_VOICE_NAME.wav" ]]; then
    mkdir -p "$runtime/voices"
    ln -s "$HOME/Library/Application Support/QwenVoice-Debug/voices/$MAC_TEST_CLONE_VOICE_NAME.wav" \
      "$runtime/voices/$MAC_TEST_CLONE_VOICE_NAME.wav"
    if [[ -f "$HOME/Library/Application Support/QwenVoice-Debug/voices/$MAC_TEST_CLONE_VOICE_NAME.txt" ]]; then
      ln -s "$HOME/Library/Application Support/QwenVoice-Debug/voices/$MAC_TEST_CLONE_VOICE_NAME.txt" \
        "$runtime/voices/$MAC_TEST_CLONE_VOICE_NAME.txt"
    fi
  fi
  capture_benchmark_source "$artifacts"
  local profile_label="instrument-${kind}-profile"
  note "profile: kind=$kind, instruments='$capture_instruments', ${duration}s, vocello bench (mode=$mode variant=$variant length=$profile_length warm=$profile_warm) — engine in-process"
  note "(engine os_signpost intervals: subsystems com.qwenvoice.engine and com.qwenvoice.engine.qwen3)"
  # Start one owned shell process suspended, attach Instruments to that exact PID, then
  # exec the exact CLI binary in place. The PID survives exec, so trace TOC validation
  # proves the capture belongs to this run rather than another process with the same name.
  # `--no-summary` prevents the child engine lane from publishing a second record.
  local target_pid="" launcher_pid="" xctrace_pid=""
  PROFILE_TRACE_ACTIVE=1
  PROFILE_TRACE_PUBLISHED=0
  PROFILE_TRACE_KIND="$kind"
  PROFILE_TRACE_PHASE="target-launch"
  PROFILE_TRACE_ARTIFACTS="$artifacts"
  PROFILE_TRACE_PATH="$trace"
  PROFILE_TRACE_TARGET_PID=""
  PROFILE_TRACE_LAUNCHER_PID=""
  PROFILE_TRACE_XCTRACE_PID=""
  trap profile_failure_cleanup EXIT
  # Instruments records the target environment in the raw local trace. Start
  # the launcher under an explicit allowlist so unrelated desktop credentials
  # cannot be captured even though the trace itself remains untracked.
  PROFILE_TRACE_PHASE="final-disk-preflight"
  python3 "$SCRIPT_DIR/lib/profile_trace_retention.py" preflight \
    --root "$ROOT_DIR" --kind "$kind" >/dev/null \
    || die "profile disk-space preflight failed after build and before target launch"
  PROFILE_TRACE_PHASE="target-launch"
  (
    exec /usr/bin/env -i \
      HOME="$HOME" PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" \
      LANG="${LANG:-C.UTF-8}" LC_ALL="${LC_ALL:-C.UTF-8}" NO_COLOR=1 \
      QWENVOICE_DEBUG=1 QWENVOICE_NATIVE_TELEMETRY_MODE=verbose \
      "$suspended_launcher" "$target_pid_file" "$QVOICE_BUILD_ROOT/vocello" bench \
      --modes "$mode" --variants "$variant" \
      --lengths "$profile_length" --warm "$profile_warm" ${profile_seed_args[@]+"${profile_seed_args[@]}"} \
      --run-id "$run_id" --label "$profile_label" \
      --data-dir "$runtime" --no-summary --confirm-consent
  ) >"$artifacts/target.log" 2>&1 &
  launcher_pid=$!
  PROFILE_TRACE_LAUNCHER_PID="$launcher_pid"
  local target_start_deadline=$((SECONDS + tracer_start_timeout))
  local target_suspended=0
  while kill -0 "$launcher_pid" >/dev/null 2>&1; do
    if [[ -s "$target_pid_file" ]]; then
      target_pid="$(tr -d '[:space:]' < "$target_pid_file")"
    fi
    if [[ "$target_pid" =~ ^[1-9][0-9]*$ ]] \
      && kill -0 "$target_pid" >/dev/null 2>&1 \
      && [[ "$(ps -o state= -p "$target_pid" 2>/dev/null || true)" == *T* ]]; then
      PROFILE_TRACE_TARGET_PID="$target_pid"
      target_suspended=1
      break
    fi
    (( SECONDS < target_start_deadline )) || die "profile target did not suspend within ${tracer_start_timeout}s"
    sleep 0.1
  done
  (( target_suspended == 1 )) || die "profile target exited before exact-PID attachment"
  PROFILE_TRACE_PHASE="trace-recording"
  xcrun xctrace record "${instrument_args[@]}" --attach "$target_pid" \
    --time-limit "${duration}s" --no-prompt --output "$trace" \
    >"$artifacts/xctrace.log" 2>&1 &
  xctrace_pid=$!
  PROFILE_TRACE_XCTRACE_PID="$xctrace_pid"
  local tracer_start_deadline=$((SECONDS + tracer_start_timeout))
  local tracer_started=0
  while kill -0 "$xctrace_pid" >/dev/null 2>&1; do
    if grep -q '^Starting recording' "$artifacts/xctrace.log" 2>/dev/null; then
      tracer_started=1
      break
    fi
    (( SECONDS < tracer_start_deadline )) || die "xctrace did not report tracing startup within ${tracer_start_timeout}s"
    sleep 0.1
  done
  (( tracer_started == 1 )) || die "xctrace exited before reporting tracing startup (see $artifacts/xctrace.log)"
  kill -CONT "$target_pid" >/dev/null 2>&1 || die "could not resume exact profiling target PID $target_pid"
  local profiled_pid="$target_pid"
  local target_status=0 tracer_status=0
  local target_finished=0 tracer_finished=0
  local profile_deadline=$((SECONDS + duration + profile_grace_timeout))
  while (( target_finished == 0 || tracer_finished == 0 )); do
    if (( target_finished == 0 )) && profile_child_finished "$launcher_pid"; then
      wait "$launcher_pid" || target_status=$?
      launcher_pid=""
      target_pid=""
      PROFILE_TRACE_LAUNCHER_PID=""
      PROFILE_TRACE_TARGET_PID=""
      target_finished=1
      (( target_status == 0 )) \
        || die "profiled vocello benchmark failed (see $artifacts/target.log; artifacts preserved in $artifacts)"
    fi
    if (( tracer_finished == 0 )) && profile_child_finished "$xctrace_pid"; then
      wait "$xctrace_pid" || tracer_status=$?
      xctrace_pid=""
      PROFILE_TRACE_XCTRACE_PID=""
      tracer_finished=1
      (( tracer_status == 0 )) \
        || die "xctrace failed (see $artifacts/xctrace.log; artifacts preserved in $artifacts)"
    fi
    (( target_finished == 0 || tracer_finished == 0 )) || break
    if (( SECONDS >= profile_deadline )); then
      die "profile target/tracer exceeded ${duration}s + ${profile_grace_timeout}s grace; artifacts preserved in $artifacts"
    fi
    sleep 0.1
  done
  (( target_status == 0 )) || die "profiled vocello benchmark failed (see $artifacts/target.log)"
  (( tracer_status == 0 )) || die "xctrace failed (see $artifacts/xctrace.log)"
  [[ -d "$trace" ]] || die "no trace produced at $trace"
  PROFILE_TRACE_PHASE="trace-export"
  xcrun xctrace export --input "$trace" --toc --output "$toc" \
    >"$artifacts/xctrace-export.log" 2>&1 \
    || die "trace table-of-contents validation failed (see $artifacts/xctrace-export.log)"
  [[ -s "$toc" ]] || die "trace table-of-contents export is empty"
  PROFILE_TRACE_PHASE="evidence-validation"
  python3 "$SCRIPT_DIR/publish_benchmark_history.py" profile \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --platform macos --run-id "$run_id" \
    --results "$runtime/diagnostics/bench-results.json" \
    --diagnostics "$runtime/diagnostics" --output-dir "$runtime/outputs/bench" \
    --trace "$trace" --toc "$toc" --template "$capture_instruments" --duration "$duration" \
    --target-process vocello --target-pid "$profiled_pid" --profile-kind "$kind" --defer-record \
    --retention-policy "$retention_policy" --summary-artifact "$profile_summary" \
    || die "profile passed but evidence validation failed; artifacts are preserved in $artifacts"
  python3 "$SCRIPT_DIR/summarize_generation_telemetry.py" "$runtime/diagnostics" \
    --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" \
    --engine-only --label "$profile_label" >&2 \
    || die "profile evidence was valid but its frozen telemetry summary failed"
  local -a proof_args=(--history-record "$history_record")
  if (( no_publish )); then
    PROFILE_TRACE_PHASE="local-validation"
    python3 "$ROOT_DIR/scripts/benchmark_history.py" validate-local --artifact-dir "$artifacts" >/dev/null \
      || die "profile local validation failed"
    proof_args=(--local-only)
  else
    PROFILE_TRACE_PHASE="history-publication"
    record_benchmark_history "$artifacts" >/dev/null \
      || die "profile history publication failed"
    PROFILE_TRACE_PUBLISHED=1
  fi
  PROFILE_TRACE_PHASE="retention-finalization"
  python3 "$SCRIPT_DIR/lib/profile_trace_retention.py" finalize-success \
    --root "$ROOT_DIR" --platform macos --kind "$kind" \
    --artifact-dir "$artifacts" --trace "$trace" --policy "$retention_policy" \
    --summary-artifact "$profile_summary" "${proof_args[@]}" \
    || die "profile raw-trace retention finalization failed; inspect the retained evidence"
  (( no_publish == 0 )) || note "validated local profile, history unchanged · $artifacts"
  trap - EXIT
  PROFILE_TRACE_ACTIVE=0
  if [[ "$retention_policy" != "summaryOnly" ]]; then
    note "trace retained ($retention_policy) → $trace"
    note "analyze: open in Instruments, or use optional: xcprof analyze \"$trace\""
  else
    note "validated summary → $profile_summary"
    note "raw trace removed after successful history publication (use --keep-trace to retain one)"
  fi
}

# memory [--no-publish] [--label ID]: retained-memory qualification, separate from Instruments.
# Runs one in-process Custom→Design→Clone Speed/medium sequence with three retained takes per
# mode (plus the CLI's real cold Custom/Design takes), then publishes only when telemetry-v8
# sidecars and the versioned within-mode retention policy pass. Use `profile --kind memory`
# when allocation stacks or VM maps are needed instead.
cmd_memory() {
  local no_publish=0
  local label="memory-qualification"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-publish) no_publish=1; shift ;;
      --label) label="${2:-}"; shift 2 ;;
      --label=*) label="${1#*=}"; shift ;;
      *) die "memory accepts only --label ID and --no-publish; its mode order and take counts are policy-owned" ;;
    esac
  done
  validate_benchmark_label "$label"
  local policy="$ROOT_DIR/config/memory-qualification-policy.json"
  [[ -f "$policy" ]] || die "memory qualification policy is missing: $policy"
  "$SCRIPT_DIR/build.sh" cli-optimized >/dev/null
  require_mac_benchmark_models pro_custom_speed pro_design_speed pro_clone_speed
  require_mac_benchmark_clone_fixture

  local run_id
  run_id="mac-memory-qualification-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_MACOS/memory/$run_id"
  local runtime="$artifacts/runtime"
  local debug_voices="$HOME/Library/Application Support/QwenVoice-Debug/voices"
  mkdir -p "$runtime"
  if (( no_publish )); then
    # The next CLI build can replace both the symlink and its receipt.
    # Keep this proof private and outside the timed generation sequence.
    local executable
    executable="$(realpath "$QVOICE_BUILD_ROOT/vocello")" || die "cannot resolve the optimized CLI"
    cp "$executable.provenance.json" "$artifacts/cli-receipt.json" || die "cannot retain the optimized CLI receipt"
  fi
  ln -s "$(debug_models_dir)" "$runtime/models"
  # FileManager's directory enumerator does not descend through a symlink used
  # as the voices-directory root. Keep a real isolated directory and expose
  # only the exact approved fixture files as symlinked entries.
  mkdir -p "$runtime/voices"
  ln -s "$debug_voices/$MAC_TEST_CLONE_VOICE_NAME.wav" \
    "$runtime/voices/$MAC_TEST_CLONE_VOICE_NAME.wav"
  ln -s "$debug_voices/$MAC_TEST_CLONE_VOICE_NAME.txt" \
    "$runtime/voices/$MAC_TEST_CLONE_VOICE_NAME.txt"
  capture_benchmark_source "$artifacts"

  note "memory qualification: Custom→Design→Clone, Speed/medium, 3 retained takes per mode"
  QWENVOICE_DEBUG=1 QWENVOICE_NATIVE_TELEMETRY_MODE=verbose \
    "$QVOICE_BUILD_ROOT/vocello" bench \
      --modes custom,design,clone --variants speed --lengths medium --warm 3 \
      --voice "$MAC_TEST_CLONE_VOICE_NAME" --telemetry verbose --seed 19790615 \
      --memory-qualification retained-memory-v1 \
      --run-id "$run_id" --label "$label" --data-dir "$runtime" --no-summary \
      --confirm-consent \
      >"$artifacts/bench.log" 2>&1 \
    || die "memory qualification generation sequence failed (see $artifacts/bench.log)"
  local results="$runtime/diagnostics/bench-results.json"
  [[ -s "$results" ]] || die "memory qualification did not produce bench-results.json"
  local -a optional_evidence=()
  (( no_publish == 0 )) || optional_evidence+=(--memory-observations)
  python3 "$SCRIPT_DIR/publish_benchmark_history.py" memory-qualification \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --platform macos --run-id "$run_id" --results "$results" \
    --diagnostics "$runtime/diagnostics" --output-dir "$runtime/outputs/bench" \
    --label "$label" --defer-record ${optional_evidence[@]+"${optional_evidence[@]}"} \
    || die "memory sequence passed but qualification failed; artifacts are preserved in $artifacts"
  python3 "$SCRIPT_DIR/summarize_generation_telemetry.py" "$runtime/diagnostics" \
    --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" \
    --engine-only --label "$label" >"$artifacts/summary.txt" 2>&1 \
    || die "memory qualification evidence was valid but its frozen summary failed"
  # CP-2 zero-peak (Article 50 marking): within every take, nothing at or
  # after the marking interval may exceed the take's pre-marking peak, and
  # the marking boundaries must be present (marking actually ran). Fail
  # closed before the record may publish.
  # The policy file owns the tolerances; the checker reads it itself and a
  # missing policy is a failure, never a skipped gate.
  python3 "$SCRIPT_DIR/check_marking_peak_equality.py" \
    "$artifacts/benchmark-evidence.json" --require-metal4-events \
    || die "marking peak-equality assertion failed; the qualification record was not published"
  if (( no_publish )); then
    python3 "$ROOT_DIR/scripts/benchmark_history.py" validate-local --artifact-dir "$artifacts" >/dev/null \
      || die "memory qualification local validation failed"
    note "validated local memory result, history unchanged · $artifacts"
  else
    record_benchmark_history "$artifacts" >/dev/null \
      || die "memory qualification history publication failed"
  fi
  note "memory qualification PASS · $artifacts"
}

# preflight: one-shot readiness — Xcode, the app bundle, the preserved dSYMs, and
# the Speed model. Fails fast with what's missing.
cmd_preflight() {
  local rc=0
  local strict_models=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --strict-models) strict_models=1; shift ;;
      *) die "unknown preflight flag: $1 (try --strict-models)" ;;
    esac
  done
  note "macOS preflight"
  command -v xcodebuild >/dev/null 2>&1 && note "  xcodebuild: OK" || { warn "  xcodebuild: ✗ not found"; rc=1; }
  if [[ -d "$APP_BUNDLE" ]]; then note "  app: OK $APP_BUNDLE"; else warn "  app: ✗ not built (run: scripts/build.sh build)"; rc=1; fi
  if [[ -d "$DSYM_DIR" && -d "$APP_BUNDLE" ]] \
      && validate_dsym_uuid "$APP_BINARY" "$DSYM_DIR/Vocello.app.dSYM" "Vocello"; then
    note "  dsyms: OK $DSYM_DIR (UUID-matched)"
  else
    warn "  dsyms: ✗ missing or UUID-mismatched (run: scripts/build.sh build)"
    rc=1
  fi
  if (( strict_models == 1 )); then
    check_mac_test_models --strict || rc=1
  else
    check_mac_test_models || warn "  models: not ready for generation lanes (run: $0 models ensure)"
  fi
  (( rc == 0 )) && note "preflight OK" || die "preflight not ready (see above)"
}

cmd_models() {
  local sub="${1:-check}"
  shift || true
  case "$sub" in
    check)
      check_mac_test_models || {
        note "Install once: $0 models ensure  (or $0 models install for canonical only)"
        note "Last resort: Vocello.app → Settings → Models & Files"
        return 1
      }
      ;;
    ensure)
      ensure_mac_test_models --require
      ;;
    install)
      ensure_vocello_cli
      local id="${1:-pro_custom_speed}"
      note "installing $id into canonical store (shared with the app)…"
      "$TEST_MODELS_VOCELLO" models install "$id"
      link_debug_models_from_canonical || true
      ;;
    help|-h|--help)
      cat >&2 <<EOF
models — test fixture for macOS real-engine lanes

  $0 models check     read-only status (debug context, matches UI smoke)
  $0 models ensure    install if missing + link QwenVoice-Debug/models → canonical + clone voice
  $0 models install [id]   headless download via vocello (default: pro_custom_speed)

Escape: QVOICE_SKIP_MODEL_ENSURE=1  QVOICE_TEST_MODELS_NO_NETWORK=1
EOF
      ;;
    *)
      die "unknown models subcommand '$sub' (try: check|ensure|install|help)"
      ;;
  esac
}

# Query the same configuration under the native lock. Swift Build emits one
# XCTest product per test target. Older layouts use the package test runner.
# Never scan another cache or accept a missing or ambiguous binary.
swiftpm_test_product() {
  local package="$1" cache="$2" configuration="$3" target="$4" aggregate="$5"
  local bin name binary="" candidate
  bin="$(swift build --package-path "$package" --scratch-path "$cache" \
    --configuration "$configuration" --show-bin-path)" || return 1
  if [[ ! -d "$bin" || "$bin" != "$cache/"* ]]; then
    warn "missing or unexpected SwiftPM products directory for $target"
    return 1
  fi
  for name in "$target" "$aggregate"; do
    candidate="$bin/$name.xctest/Contents/MacOS/$name"
    [[ -f "$candidate" ]] || continue
    if [[ -n "$binary" ]]; then
      warn "multiple SwiftPM test products for $target"
      return 1
    fi
    binary="$candidate"
  done
  if [[ -z "$binary" ]]; then
    warn "missing SwiftPM test product for $target"
    return 1
  fi
  assert_macho_arm64_only "$binary" "$target" >&2 || return 1
  printf '%s\n' "$binary"
}

# Metal 4 is a separate SwiftPM package. Its installed-weight tests include
# timing canaries, so keep them out of ordinary checks and behind host preflight.
cmd_metal_test() {
  local package="$ROOT_DIR/Packages/VocelloMetal4Core" cache="$QVOICE_SWIFTPM_METAL4_CACHE"
  local only="" installed=0 status=0 summary=0 out
  local action=require before="" verifier="$SCRIPT_DIR/lib/metal_test_evidence.py"
  local product="" product_sha=""
  local -a flags=(--configuration release -Xswiftc -enable-testing -Xswiftc -DVOCELLO_METAL4_PACKAGE_TESTS)
  while (( $# )); do
    case "$1" in
      --only)
        [[ "${2:-}" =~ ^[A-Za-z_][A-Za-z0-9_]*(/[A-Za-z_][A-Za-z0-9_]*)?$ ]] \
          || die "metal-test --only expects Class or Class/testMethod"
        only="$2"; shift 2 ;;
      --installed) installed=1; shift ;;
      --ci|--record-receipt)
        [[ "$action" == require ]] || die "choose one Metal evidence mode"
        if [[ "$1" == --ci ]]; then action=ci; else action=record; fi
        shift ;;
      *) die "unknown metal-test argument '$1'" ;;
    esac
  done
  if [[ "$action" != require ]] && [[ -n "$only" || "$installed" == 1 ]]; then
    die "Metal CI checks and receipts require a full synthetic run"
  fi
  if (( installed )); then
    require_quiet_host macos-metal-tests || die "installed Metal tests need a quiet host"
  else
    flags+=(--skip 'testRealInstalled|testPhase0Microbench')
  fi
  if [[ -n "$only" ]]; then
    if [[ "$only" == */* ]]; then
      flags+=(--filter "[.]$only$")
    else
      flags+=(--filter "[.]$only/")
    fi
  fi
  out="$(mac_test_directory mac-metal)" || return 1
  note "metal-test: ${only:-all} (installed=$installed) · ${out##*/}"
  local -a evidence=()
  if [[ -n "$only" || "$installed" == 1 ]]; then
    action=selected
    if [[ -n "$only" ]]; then evidence+=(--only "$only"); fi
    if (( installed )); then evidence+=(--installed); fi
  fi
  local fingerprint=fingerprint
  if [[ "$action" == record ]]; then fingerprint="fingerprint-record"; fi
  before="$(python3 "$verifier" "$fingerprint")" || return 3
  acquire_native_lock "macos-test:swiftpm-metal4" || return 1
  if ensure_swiftpm_scratch_location "$package" "$cache"; then
    run_with_deadline "$(mac_test_deadline_seconds)" "$out/metal.log" \
      run_runtime_test_command "$out/metal.log" swift test --package-path "$package" \
      --scratch-path "$cache" "${flags[@]}" || status=$?
  else
    status=1
  fi
  if (( status == 0 )); then
    if product="$(swiftpm_test_product "$package" "$cache" release VocelloMetal4CoreTests VocelloMetal4CorePackageTests)" \
        && product_sha="$(shasum -a 256 "$product")"; then
      evidence+=(--product-sha256 "${product_sha%% *}")
    else
      status=3
    fi
  fi
  release_native_lock
  write_mac_test_summary "$out/metal.log" || summary=$?
  local details=audioseal_parity=unverified
  if (( status == 0 && summary == 0 )); then
    python3 "$verifier" "$action" --before "$before" --summary "$out/metal.test-results.json" \
      ${evidence[@]+"${evidence[@]}"} || summary=$?
    if (( summary == 0 )); then
      details="$(python3 - "$out/metal-execution.json" <<'PYTHON'
import hashlib
import json
from pathlib import Path
import sys

data = Path(sys.argv[1]).read_bytes()
result = json.loads(data)["audioSealParity"]
print(f"audioseal_parity=synthetic {result['synthetic']}, installed {result['installed']}")
print(f"metal_execution_sha256={hashlib.sha256(data).hexdigest()}")
PYTHON
)" || summary=3
    fi
  fi
  printf 'metal=%s\nmetal_summary=%s\ninstalled=%s\nselection=%s\n' \
    "$status" "$summary" "$installed" "${only:-all}" > "$out/verdict.txt"
  printf '%s\n' "$details" >> "$out/verdict.txt"
  python3 "$SCRIPT_DIR/lane_ledger.py" record "$out" >&2 2>/dev/null || true
  if (( status || summary )); then
    warn "metal-test failed or incomplete · ${out##*/}"
    if (( status )); then return "$status"; fi
    return "$summary"
  fi
}

# The native lock serializes commands, not the interval before a build or
# after a test while its summary is parsed. Every invocation owns its files.
mac_test_directory() {
  local root="$QVOICE_ARTIFACTS_MACOS/tests"
  mkdir -p "$root" || return 1
  mktemp -d "$root/$1-$(date +%Y%m%d-%H%M%S)-XXXXXXXX"
}

# Compatibility names point through one atomically replaced directory link.
# No test or summary writer opens any of these links for output.
publish_core_test_links() {
  python3 - "$1" <<'PYTHON'
import os
from pathlib import Path
import shutil
import sys

run = Path(sys.argv[1])
latest = "core-test-latest"
for name, target in (
    ("core-test-build.log", f"{latest}/xcode-test-build.log"),
    ("core-test.log", f"{latest}/core.log"),
    ("core-test.test-results.json", f"{latest}/core.test-results.json"),
    ("core-test.main-thread-checker.txt", f"{latest}/core.main-thread-checker.txt"),
    ("core-test.verdict.txt", f"{latest}/verdict.txt"),
    (latest, run.name),
):
    destination = run.parent / name
    if destination.is_symlink() and os.readlink(destination) == target:
        continue
    if destination.is_file() and not destination.is_symlink():
        # Save the last pre-migration logs before installing the aliases.
        prior = run / "legacy"
        prior.mkdir(exist_ok=True)
        shutil.copyfile(destination, prior / name)
    staged = run / f".publish-{name}"
    staged.symlink_to(target)
    os.replace(staged, destination)
PYTHON
}

# Apply the product's optimization settings while retaining @testable access.
use_shipped_test_settings() {
  QVOICE_OWNED_DEV_SETTINGS=(
    QVOICE_OWNED_SWIFT_OPTIMIZATION=-O
    QVOICE_OWNED_SWIFT_COMPILATION_MODE=wholemodule
    QVOICE_OWNED_GCC_OPTIMIZATION=s
    QVOICE_OWNED_TESTABILITY=YES
  )
}

# core-test: VocelloCoreTests (core semantics + host-runnable iOS policy).
cmd_core_test() {
  local test_filter="" repeat=1 optimized_fixture=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --only) test_filter="${2:-}"; shift 2 ;;
      --only=*) test_filter="${1#*=}"; shift ;;
      --repeat) repeat="${2:-}"; shift 2 ;;
      --repeat=*) repeat="${1#*=}"; shift ;;
      *) die "unknown core-test argument '$1' (try --only TestClass[/testMethod] or --repeat N)" ;;
    esac
  done
  [[ "$repeat" =~ ^[1-9][0-9]{0,3}$ ]] || die "core-test --repeat must be a count from 1 to 9999"
  [[ -z "$test_filter" || "$test_filter" =~ ^[A-Za-z_][A-Za-z0-9_.]*(/[A-Za-z_][A-Za-z0-9_]*)?(,[A-Za-z_][A-Za-z0-9_.]*(/[A-Za-z_][A-Za-z0-9_]*)?)*$ ]] \
    || die "core-test --only must contain comma-separated TestClass or TestClass/testMethod identifiers"
  if [[ -n "${VOCELLO_TEST_BENCH_FIXTURE:-}" ]]; then
    local fixture_test="GenerationTerminalDiagnosticEvidenceTests/testBenchFailureReceiptsWithLocalModelFixture"
    if [[ "$test_filter" == "LongFormRejoinTests/testPairedSectionsWithLocalFixture" ||
          "$test_filter" == "Metal4HostIntegrationTests/testMetal4TokenizerModelTransitionsWithLocalFixture" ||
          "$test_filter" == "Metal4HostIntegrationTests/testMetal4CloneMarkerLifetimeWithLocalFixture" ||
          "$test_filter" == "Metal4HostIntegrationTests/testMetal4SpeechTraceWithLocalFixture" ||
          "$test_filter" == "Metal4HostIntegrationTests/testMetal4Qwen3ReferenceWithLocalFixture" ||
          "$test_filter" == "Metal4HostIntegrationTests/testMetal4TextInfluenceWithLocalFixture" ||
          "$test_filter" == "Metal4HostIntegrationTests/testMetal4BatchRowsWithLocalFixture" ]]; then
      fixture_test="$test_filter"
      optimized_fixture=1
    fi
    [[ "$test_filter" == "$fixture_test" && "$repeat" == 1 ]] \
      || die "VOCELLO_TEST_BENCH_FIXTURE requires --only $fixture_test and one run per fresh fixture"
    [[ "${QVOICE_LEAD_ONLY:-0}" == 1 ]] || die "benchmark fixture requires a lead-only run"
    require_quiet_host macos-bench-rejection || die "benchmark fixture needs a quiet host"
    if (( optimized_fixture )); then
      [[ "${QWENVOICE_ENABLE_TSAN:-0}" == 0 && "${QVOICE_COVERAGE:-0}" == 0 &&
         "${QVOICE_MAIN_THREAD_CHECKER:-0}" == 0 ]] \
        || die "optimized model fixtures exclude sanitizers, coverage and Main Thread Checker"
      # Both the build and runner use this scoped path. Keep daily tests warm.
      local QVOICE_XCODE_MACOS_DERIVED="$QVOICE_XCODE_MACOS_OPTIMIZED_DERIVED"
      use_shipped_test_settings
      note "core-test: measuring $fixture_test with -O whole-module test bundles"
    fi
    note "core-test: isolated local model fixture for $fixture_test"
  elif [[ -n "$test_filter" ]]; then
    note "core-test: focused VocelloCoreTests selection $test_filter (no models)"
  else
    note "core-test: VocelloCoreTests (QwenVoiceCore + iOS policy semantics, no models)"
  fi
  local artifacts
  artifacts="$(mac_test_directory mac-core)" || return 1
  local build_log="$artifacts/xcode-test-build.log" test_log="$artifacts/core.log"
  note "core-test evidence · ${artifacts##*/}"
  set +e
  local build_st=0 st=0 summary_st=0 iteration=0
  local -a prior_logs=()
  build_mac_test_bundles "$build_log" || build_st=$?
  if (( optimized_fixture && build_st == 0 )); then
    cp "$QVOICE_XCODE_MACOS_DERIVED/last-build.json" "$artifacts/build-receipt.json" || build_st=$?
  fi
  if (( build_st == 0 )); then
    # Stop at the first failure so its own log and verdict stay together.
    while (( iteration < repeat && st == 0 && summary_st == 0 )); do
      iteration=$((iteration + 1))
      (( repeat == 1 )) || note "core-test: iteration $iteration of $repeat"
      if (( iteration > 1 )); then
        # Keep the preceding success. A runner that produces no new log must
        # not inherit the preceding iteration's result.
        prior_logs=("$test_log" "$artifacts/core.test-results.json")
        if [[ -f "$artifacts/core.main-thread-checker.txt" ]]; then
          prior_logs+=("$artifacts/core.main-thread-checker.txt")
        fi
        if ! mkdir -p "$artifacts/previous" || ! mv "${prior_logs[@]}" "$artifacts/previous/"; then
          summary_st=3
          break
        fi
      fi
      run_mac_test_bundle VocelloCoreTests "$test_log" 0 "$test_filter" || st=$?
      write_mac_test_summary "$test_log" "$test_filter" || summary_st=$?
      if (( repeat > 1 && summary_st == 0 )); then
        cp "$artifacts/core.test-results.json" "$artifacts/iteration-$iteration.json" || summary_st=3
      fi
    done
  else
    st="$build_st"
  fi
  set -e
  printf 'build=%s\ncore=%s\ncore_summary=%s\n' "$build_st" "$st" "$summary_st" \
    > "$artifacts/verdict.txt"
  if (( repeat > 1 )); then
    printf 'repeat=%s\niterations=%s\n' "$repeat" "$iteration" >> "$artifacts/verdict.txt"
  fi
  publish_core_test_links "$artifacts" || warn "core-test evidence saved but latest links could not be updated"
  python3 "$SCRIPT_DIR/lane_ledger.py" record "$artifacts" >&2 2>/dev/null || true
  if (( st == 0 && summary_st == 0 )); then
    if (( repeat > 1 )); then
      note "core-test PASS ($iteration of $repeat iterations)"
    else
      note "core-test PASS"
    fi
  elif (( build_st != 0 )); then
    warn "core-test BUILD FAIL (see $build_log)"
  elif (( repeat > 1 )); then
    warn "core-test FAIL on iteration $iteration of $repeat (see $test_log)"
  else
    warn "core-test FAIL (see $test_log)"
  fi
  (( st != 0 )) || st="$summary_st"
  return "$st"
}

# Thread Sanitizer runs the deterministic CPU subset. The separate Metal
# package exercises GPU execution. Xcode still compiles linked targets.
# Since 2026-09-14 the push workflow runs this lane as a required job (blocking,
# config/tsan-policy.json) and the nightly keeps a cold run; both retain the logs.
cmd_tsan() {
  [[ $# -eq 0 ]] || die "tsan accepts no arguments"
  local artifacts
  artifacts="$(mac_test_directory tsan)" || return 1
  local build_st=0 core_st=0 core_summary_st=0
  note "tsan: deterministic core subset"
  set +e
  QWENVOICE_ENABLE_TSAN=1 build_mac_test_bundles "$artifacts/build.log" || build_st=$?
  if (( build_st == 0 )); then
    run_mac_test_bundle VocelloCoreTests "$artifacts/core.log" 1 || core_st=$?
    write_mac_test_summary "$artifacts/core.log" || core_summary_st=$?
  else
    core_st="$build_st"
  fi
  set -e
  printf 'build=%s\ncore=%s\ncore_summary=%s\n' \
    "$build_st" "$core_st" "$core_summary_st" > "$artifacts/verdict.txt"
  cat "$artifacts/verdict.txt" >&2
  python3 "$SCRIPT_DIR/lane_ledger.py" record "$artifacts" >&2 2>/dev/null || true
  if (( build_st == 0 && core_st == 0 && core_summary_st == 0 )); then
    note "tsan characterization PASS · artifacts → $artifacts"
    return 0
  fi
  warn "tsan characterization FAIL · artifacts → $artifacts"
  return 1
}

cmd_lang_bench() {
  local subset="full" label=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --subset) subset="${2:-full}"; shift 2 ;;
      --subset=*) subset="${1#*=}"; shift ;;
      --label) label="${2:-}"; shift 2 ;;
      --label=*) label="${1#*=}"; shift ;;
      *) die "unknown lang-bench arg '$1' (try --subset quick|full --label lang-check-v1)" ;;
    esac
  done
  validate_benchmark_label "$label"
  [[ "$subset" == "quick" || "$subset" == "full" ]] || die "--subset must be quick or full"

  local matrix="$ROOT_DIR/config/language-bench-matrix.json"
  local corpus="$ROOT_DIR/config/language-bench-corpus.json"
  [[ -f "$matrix" && -f "$corpus" ]] || die "missing language bench config"
  require_qc_python

  "$SCRIPT_DIR/build.sh" cli-optimized >/dev/null

  # Resolve the exact model set selected by this language matrix before the
  # first generation. The check is read-only; downloads remain an explicit
  # `models ensure` repair action.
  while IFS= read -r model_id; do
    [[ -n "$model_id" ]] || continue
    require_mac_benchmark_models "$model_id"
  done < <(python3 "$LANE_DATA" language-models "$matrix" "$subset")

  local run_id
  run_id="mac-lang-bench-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_MACOS/language/lang-bench-$run_id"
  local started_at
  started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local diag_root
  diag_root="${HOME}/Library/Application Support/QwenVoice-Debug/diagnostics"
  mkdir -p "$artifacts"
  capture_benchmark_source "$artifacts"

  export QWENVOICE_DEBUG=1
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  note "lang-bench: runID=$run_id subset=$subset (macOS in-process CLI)"
  # Every take is written to a run-owned path so the QC v2 takes manifest can
  # bind each cell's bytes to the digest the engine published in telemetry.
  local wav_dir="$artifacts/wav"
  mkdir -p "$wav_dir"

  # The lane generates the immutable run plan's takes (audit #88), the same plan
  # the iPhone lane follows: each cell's corpus fixture (its script language's
  # native Built-in Voice speaker, the corpus's one Voice Design brief) and its
  # seed-identity-v2 seed. The publisher binds every engine row to its planned
  # take, so a take spoken by another speaker or seed refuses publication.
  local plan="$artifacts/language-run-plan.json" planned_count
  python3 "$SCRIPT_DIR/language_bench_evidence.py" plan --run-id "$run_id" \
    --matrix "$matrix" --corpus "$corpus" --subset "$subset" --output "$plan" >/dev/null \
    || die "lang-bench: the immutable language run plan could not be written"
  planned_count="$(python3 "$LANE_DATA" field "$plan" takeCount)"

  local take_line cell_count=0 cell_fail=0
  while IFS= read -r take_line; do
    [[ -n "$take_line" ]] || continue
    cell_count=$((cell_count + 1))
    local cell_id mode variant ui_hint seed speaker_id design_brief text
    # The fields arrive unit-separated on one line (scripts are single lines);
    # the Custom speaker is empty for Design and the brief empty for Custom.
    IFS=$'\x1f' read -r cell_id mode variant ui_hint seed speaker_id design_brief text <<<"$take_line"
    export QVOICE_MAC_BENCH_CELL="$cell_id"
    local -a generate_command=(
      "$QVOICE_BUILD_ROOT/vocello" generate --mode "$mode" --variant "$variant"
      --seed "$seed" --variation expressive --out "$wav_dir/$cell_id.wav"
    )
    case "$mode" in
      custom)
        [[ -n "$speaker_id" ]] || die "lang-bench cell $cell_id: the plan names no Custom speaker"
        generate_command+=(--speaker "$speaker_id")
        ;;
      design)
        [[ -n "$design_brief" ]] || die "lang-bench cell $cell_id: the plan names no Voice Design brief"
        generate_command+=(--voice-brief "$design_brief")
        ;;
      *) die "lang-bench cell $cell_id: unsupported mode '$mode'" ;;
    esac
    generate_command+=(--text "$text")
    if [[ "$ui_hint" != "auto" ]]; then
      generate_command+=(--language "$ui_hint")
    fi
    note "lang-bench cell $cell_count/$planned_count: $cell_id ($mode/$variant, uiHint=$ui_hint)"
    set +e
    # Scoped per generation: schema-v2 language publication requires the raw
    # v8 memory sidecar, while the caller's telemetry preference must survive.
    QWENVOICE_NATIVE_TELEMETRY_MODE=verbose \
      "${generate_command[@]}" >>"$artifacts/generate.log" 2>&1
    st=$?
    set -e
    if (( st != 0 )); then
      warn "lang-bench cell $cell_id: vocello generate exit $st"
      cell_fail=$((cell_fail + 1))
    fi
  done < <(python3 "$LANE_DATA" language-takes "$plan" "$corpus")

  unset QVOICE_MAC_BENCH_RUN_ID QVOICE_MAC_BENCH_CELL

  [[ "$cell_count" -gt 0 ]] || die "lang-bench: no cells for subset=$subset"
  [[ "$cell_count" -eq "$planned_count" ]] \
    || die "lang-bench: generated $cell_count of $planned_count planned takes"

  local hint_st=0
  python3 "$ROOT_DIR/scripts/check_language_hints.py" "$diag_root" \
    --run-id "$run_id" --matrix "$matrix" --corpus "$corpus" --subset "$subset" \
    | tee "$artifacts/hint-gate.txt" || hint_st=$?

  # Spoken content and audio QC on QC v2 (docs/reference/qc.md), once the CLI
  # process has exited for every cell. The takes manifest binds each cell's WAV
  # to the digest the engine published; `qc.py run` scores it with the lane's
  # models (config/qc/detectors.json, lane language-bench), one model process at
  # a time and cached by audio digest. Qwen3-ASR and Whisper large-v3 are the two
  # spoken-content families: each transcribes the take without its script or
  # language, and both must meet the cell's outcome per channel (the negative
  # control is a language control). Coverage gaps exit 4 even when warnings
  # are present. Keep the separate spoken-content requirement.
  local qc_takes="$artifacts/qc-takes.json" recognitions="$artifacts/qc-language-evidence.json"
  local qc_run="" takes_st=0 run_st=0 content_st=2 gates_st=2
  "$QC_PYTHON" "$SCRIPT_DIR/qc.py" language-bench takes --platform macos --run-id "$run_id" \
    --plan "$plan" --corpus "$corpus" --diagnostics "$diag_root" --wav-dir "$wav_dir" \
    --output "$qc_takes" || takes_st=$?
  if (( takes_st == 0 )); then
    qc_run="$("$QC_PYTHON" "$SCRIPT_DIR/qc.py" run --takes "$qc_takes" --lane language-bench)" || run_st=$?
  fi
  if (( takes_st == 0 && run_st == 0 )) && [[ -n "$qc_run" ]]; then
    content_st=0
    "$QC_PYTHON" "$SCRIPT_DIR/qc.py" language-bench evidence --run "$qc_run" --output "$recognitions" \
      | tee "$artifacts/spoken-content.txt" || content_st=$?
    gates_st=0
    "$QC_PYTHON" "$SCRIPT_DIR/qc.py" gate --lane language-bench --run "$qc_run" \
      | tee "$artifacts/audio-qc-gates.txt" || gates_st=$?
  fi
  local content_verdict gates_verdict
  case "$content_st" in
    0) content_verdict=PASS ;;
    1) content_verdict=FAIL ;;
    *) content_verdict=ERROR ;;
  esac
  case "$gates_st" in
    0) gates_verdict=PASS ;;
    3) gates_verdict=WARN ;;
    4) gates_verdict=NOT_ASSESSED ;;
    1) gates_verdict=FAIL ;;
    *) gates_verdict=ERROR ;;
  esac

  {
    echo "lang-bench runID=$run_id subset=$subset cells=$cell_count generate_fail=$cell_fail"
    echo "hint_gate=$([[ $hint_st -eq 0 ]] && echo PASS || echo FAIL)"
    echo "spoken_content=$content_verdict"
    echo "audio_qc_gates=$gates_verdict"
    echo "qc_run=${qc_run:-none}"
  } | tee "$artifacts/verdict.txt"

  if (( cell_fail > 0 || hint_st != 0 )) || [[ "$content_verdict" != PASS || "$gates_verdict" == FAIL ]]; then
    die "lang-bench FAIL · $artifacts"
  fi
  # The publisher re-qualifies and re-scores every recognition against the
  # corpus; a cell where the two families do not both meet its outcome on
  # language and accuracy refuses publication.
  python3 "$SCRIPT_DIR/publish_benchmark_history.py" language \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --platform macos --run-id "$run_id" --diagnostics "$diag_root" \
    --matrix "$matrix" --corpus "$corpus" --subset "$subset" \
    --output-gate independent --recognitions "$recognitions" \
    --plan "$plan" --started-at "$started_at" --defer-record \
    ${label:+--label "$label"} \
    || die "language benchmark passed but evidence validation failed; artifacts are preserved in $artifacts"
  python3 "$SCRIPT_DIR/summarize_generation_telemetry.py" "$diag_root" \
    --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" \
    --engine-only ${label:+--label "$label"} >"$artifacts/summary.txt" 2>&1 \
    || die "language evidence was valid but its frozen telemetry summary failed"
  record_benchmark_history "$artifacts" >/dev/null \
    || die "language history publication failed"
  note "lang-bench PASS · $artifacts"
}

# qc-takes: the QC v2 take pool (natural takes for labelling and the listening
# queue). One `vocello batch` per planned (cell, language, voice, seed) batch over
# one split of the committed CC0 script pool; the takes are calibration data, not
# a benchmark, so nothing is published and no history record is written. The
# cells (config/audio-qc-calibration-takes.json) are standard (the default),
# clone (Voice Clone on the extracted speaker corpora's reference clips),
# cross-lingual and long-form (`vocello batch --long-form`, planned alone). A
# failed batch stops only itself; every planned take without output is recorded
# as missing, and the lane then exits non-zero with its artifacts preserved.
# After generation, `qc.py run --lane qc-takes` scores the takes and `qc.py queue`
# writes the listening queue; their summary joins the verdict.
cmd_qc_takes() {
  local split="calibration" languages="" cells="" label=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --split) split="${2:-}"; shift 2 ;;
      --split=*) split="${1#*=}"; shift ;;
      --languages) languages="${2:-}"; shift 2 ;;
      --languages=*) languages="${1#*=}"; shift ;;
      --cells) cells="${2:-}"; shift 2 ;;
      --cells=*) cells="${1#*=}"; shift ;;
      --label) label="${2:-}"; shift 2 ;;
      --label=*) label="${1#*=}"; shift ;;
      *) die "unknown qc-takes arg '$1' (try --split calibration|confirmation --languages english,french --cells standard,clone,cross-lingual|long-form --label L)" ;;
    esac
  done
  validate_benchmark_label "$label"
  [[ "$split" == "calibration" || "$split" == "confirmation" ]] || die "--split must be calibration or confirmation"
  [[ -z "$languages" || "$languages" =~ ^[a-z]+(,[a-z]+)*$ ]] \
    || die "--languages takes comma-separated canonical language ids (english,french,...)"
  [[ -z "$cells" || "$cells" =~ ^[a-z-]+(,[a-z-]+)*$ ]] \
    || die "--cells takes comma-separated cells (standard,clone,cross-lingual or long-form alone)"

  local pool="$ROOT_DIR/config/audio-qc-script-pool.json"
  local policy="$ROOT_DIR/config/audio-qc-calibration-takes.json"
  local takes_tool="$SCRIPT_DIR/audio_qc_calibration_takes.py"
  [[ -f "$pool" ]] || die "qc-takes: missing the committed script pool (config/audio-qc-script-pool.json)"
  [[ -f "$policy" ]] || die "qc-takes: missing the take policy (config/audio-qc-calibration-takes.json)"
  python3 "$takes_tool" validate-policy --policy "$policy" >/dev/null \
    || die "qc-takes: the take policy is invalid"
  require_qc_python

  "$SCRIPT_DIR/build.sh" cli-optimized >/dev/null
  # Read-only: downloads stay an explicit `models ensure` repair action.
  local -a models=(pro_custom_speed pro_design_speed)
  local planned_cells="$cells"
  [[ -n "$planned_cells" ]] || planned_cells="$(python3 "$LANE_DATA" field "$policy" defaultCells --join ,)"
  [[ ",$planned_cells," != *",clone,"* ]] || models+=(pro_clone_speed)
  require_mac_benchmark_models "${models[@]}"

  local run_id
  run_id="mac-qc-takes-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_MACOS/audio-qc/qc-takes-$run_id"
  # The debug engine records each failure's code, Fast QC flags and introspection
  # summary here; the lane collects its own rows into $run_diagnostics.
  local diag_root="${HOME}/Library/Application Support/QwenVoice-Debug/diagnostics"
  local run_diagnostics="$artifacts/diagnostics"
  mkdir -p "$artifacts/batches" "$artifacts/batch-results" "$artifacts/batch-out" "$artifacts/logs"
  capture_benchmark_source "$artifacts"

  local plan="$artifacts/take-plan.json"
  local -a plan_command=(python3 "$takes_tool" plan --pool "$pool" --policy "$policy" --split "$split"
    --run-id "$run_id" --output "$plan")
  [[ -z "$languages" ]] || plan_command+=(--languages "$languages")
  [[ -z "$cells" ]] || plan_command+=(--cells "$cells")
  "${plan_command[@]}" >"$artifacts/plan-summary.json" \
    || die "qc-takes: the immutable take plan could not be written (a clone cell needs the extracted speaker corpora)"
  local batch_index="$artifacts/batches/index.tsv"
  # Also copies each clone batch's reference clip into $artifacts/references.
  python3 "$takes_tool" batch-files --plan "$plan" --out-dir "$artifacts/batches" \
    --references-dir "$artifacts/references" >"$batch_index" \
    || die "qc-takes: the batch line files could not be written"
  local planned_count batch_total
  planned_count="$(python3 "$LANE_DATA" field "$plan" takeCount)"
  batch_total="$(python3 "$LANE_DATA" field "$plan" batchCount)"

  # The engine front-trims its capped diagnostics logs (8 MB by default, about
  # 300 rows), so a long run lost its early takes' rows before its manifest bound
  # them. The rows already present are marked as taken, the lane copies each
  # segment's new rows into the run as the batches finish, and the registered
  # bounded-observability knob (config/runtime-debug-knobs.json) raises the cap
  # so one segment's rows always survive until they are copied.
  python3 "$takes_tool" collect-diagnostics --diagnostics "$diag_root" --into "$run_diagnostics" --baseline \
    >/dev/null || die "qc-takes: the engine diagnostics baseline could not be recorded"

  # Each short-form take keeps its codec trace (`vocello batch --capture-codec-trace`) for engine
  # introspection of a take the listening queue turns up. The engine writes it under the registered run
  # id beside its diagnostics, and its row records the trace digest; the lane moves the run's traces into
  # its own artifacts after the batches. Capture changes no sampled code or published sample.
  local trace_root="$diag_root/startup-reliability-evidence/$run_id"
  # The debug data context holds the benchmark models `require_mac_benchmark_models` checked.
  export QWENVOICE_DEBUG=1
  export QWENVOICE_DIAGNOSTICS_MAX_MB=64
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  note "qc-takes: runID=$run_id split=$split takes=$planned_count batches=$batch_total${cells:+ cells=$cells}${label:+ label=$label}"

  local row batch_count=0 batch_fail=0 batch_resumes=0 collect_fail=0
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    batch_count=$((batch_count + 1))
    local batch_id mode variant variation seed speaker brief count lines_file reference transcript long_form
    # Unit-separated fields (texts, briefs and transcripts are single lines; the plan refuses separators).
    IFS=$'\x1f' read -r batch_id mode variant variation seed speaker brief count lines_file reference transcript \
      long_form <<<"$row"
    local -a voice_args=() form_args=()
    case "$mode" in
      custom)
        [[ -n "$speaker" ]] || die "qc-takes batch $batch_id: the plan names no Built-in speaker"
        voice_args=(--speaker "$speaker")
        ;;
      design)
        [[ -n "$brief" ]] || die "qc-takes batch $batch_id: the plan names no Voice Design brief"
        voice_args=(--voice-brief "$brief")
        ;;
      clone)
        [[ -n "$reference" && -f "$reference" && -n "$transcript" ]] \
          || die "qc-takes batch $batch_id: the plan names no copied reference clip and transcript"
        # Corpus recordings licensed for reuse (the policy's cells.clone.consent);
        # the bare consent flag stays last so it never takes a value.
        voice_args=(--reference "$reference" --transcript "$transcript" --confirm-consent)
        ;;
      *) die "qc-takes batch $batch_id: unsupported mode '$mode'" ;;
    esac
    if [[ "$long_form" == "1" ]]; then
      form_args=(--long-form)
    else
      form_args=(--capture-codec-trace)
    fi
    note "qc-takes batch $batch_count/$batch_total: $batch_id ($mode/$variant, $count ${long_form:+long-form }takes)"
    # `vocello batch` stops at its first failed item, and the engine's
    # mandatory Fast QC refuses a take as a failure. The lane resumes after
    # that item in a new segment (`<batchID>@<offset>`): the seed is the
    # batch's and each item's sampling depends only on the seed and its text,
    # so a resumed item is the one the first invocation would have made. The
    # manifest binds every segment and each refused item's recorded QC flags.
    local offset=0 segment
    while :; do
      segment="$batch_id"
      local segment_lines="$lines_file"
      if (( offset > 0 )); then
        segment="$batch_id@$offset"
        segment_lines="$artifacts/batches/$segment.txt"
        tail -n "+$((offset + 1))" "$lines_file" >"$segment_lines"
      fi
      local st=0
      # stdout is the segment's JSON (bound to the plan by item index); stdin
      # is closed so the CLI never consumes this loop's batch rows.
      "$QVOICE_BUILD_ROOT/vocello" batch --file "$segment_lines" --mode "$mode" --variant "$variant" \
        --seed "$seed" --variation "$variation" --out-dir "$artifacts/batch-out/$segment" --json --app-delivery \
        ${form_args[@]+"${form_args[@]}"} "${voice_args[@]}" >"$artifacts/batch-results/$segment.json" \
        2>"$artifacts/logs/$segment.log" </dev/null || st=$?
      # Keep this segment's engine rows before a later segment's rows trim them.
      python3 "$takes_tool" collect-diagnostics --diagnostics "$diag_root" --into "$run_diagnostics" \
        >>"$artifacts/logs/collect-diagnostics.jsonl" 2>&1 || collect_fail=$((collect_fail + 1))
      (( st != 0 )) || break
      local next
      next="$(python3 "$takes_tool" next-offset --result "$artifacts/batch-results/$segment.json" \
        --offset "$offset" --count "$count")" || next="stop"
      if [[ "$next" == "done" ]]; then
        break
      elif [[ "$next" =~ ^[0-9]+$ ]] && (( next > offset )); then
        note "qc-takes batch $batch_id: item $((next - 1)) failed; resuming at item $next"
        batch_resumes=$((batch_resumes + 1))
        offset="$next"
      else
        warn "qc-takes batch $batch_id: vocello batch exit $st (continuing with the other batches)"
        batch_fail=$((batch_fail + 1))
        break
      fi
    done
  done <"$batch_index"
  unset QWENVOICE_DEBUG QWENVOICE_DIAGNOSTICS_MAX_MB QVOICE_MAC_BENCH_RUN_ID
  (( collect_fail == 0 )) \
    || warn "qc-takes: $collect_fail diagnostics collection(s) failed; their takes may carry no introspection"
  # <generation id>/codec-trace-v1.bin per short-form take; the collected row binds each to its take
  # (WAV digest -> generation id and trace digest).
  local traces_kept=0
  if [[ -d "$trace_root" ]]; then
    mv "$trace_root" "$artifacts/engine-traces" \
      || warn "qc-takes: the run's codec traces could not be moved into $artifacts/engine-traces"
    traces_kept="$(find "$artifacts/engine-traces" -name codec-trace-v1.bin 2>/dev/null | wc -l | tr -d ' ')"
  fi

  [[ "$batch_count" -eq "$batch_total" ]] \
    || die "qc-takes: ran $batch_count of $batch_total planned batches; artifacts are preserved in $artifacts"

  # The manifest binds the run's own collected rows (failure codes, QC flags,
  # introspection by WAV digest) and each clone take's copied reference clip.
  local manifest="$artifacts/takes-manifest.json" manifest_st=0 validate_st=0
  python3 "$takes_tool" manifest --plan "$plan" --batch-results "$artifacts/batch-results" \
    --wav-root "$artifacts/batch-out" --diagnostics "$run_diagnostics" --references-dir "$artifacts/references" \
    --output "$manifest" >"$artifacts/manifest-counts.json" || manifest_st=$?
  if (( manifest_st == 0 )); then
    python3 "$takes_tool" validate-manifest --manifest "$manifest" --plan "$plan" \
      >"$artifacts/manifest-validation.json" || validate_st=$?
  fi

  local generated="?" rejected="?" failed="?" missing="?" introspection="?" limit="?"
  if (( manifest_st == 0 )); then
    read -r generated rejected failed missing introspection limit \
      < <(python3 "$LANE_DATA" takes-counts "$manifest")
  fi

  # QC v2 over the generated takes (docs/reference/qc.md, lane qc-takes: the two ASR
  # families, G2P and the two phone recognizers), then the listening queue of the 50
  # takes most worth hearing, which `qc.py label serve --batch <queue>` opens. The models run one at a time,
  # cached by audio digest, so a rerun scores only new takes. QC v2 reports here; a
  # failure to compute it never fails the generation verdict.
  local qc_status="SKIPPED" qc_run="" qc_gate="SKIPPED" gate_exit="none" qc_queue="none"
  if (( manifest_st == 0 && validate_st == 0 )); then
    qc_status="ERROR"
    if qc_run="$("$QC_PYTHON" "$SCRIPT_DIR/qc.py" run --takes "$artifacts" --lane qc-takes \
        2> >(tee "$artifacts/logs/qc-run.log" >&2))" && [[ -n "$qc_run" ]]; then
      qc_status="COMPLETE"
      gate_exit=0
      "$QC_PYTHON" "$SCRIPT_DIR/qc.py" gate --lane qc-takes --run "$qc_run" --json \
        >"$artifacts/qc-gate.json" 2>"$artifacts/logs/qc-gate.log" || gate_exit=$?
      case "$gate_exit" in
        0) qc_gate=PASS ;;
        1) qc_gate=FAIL ;;
        3) qc_gate=WARN ;;
        4) qc_gate=NOT_ASSESSED ;;
        *) qc_gate=ERROR ;;
      esac
      if "$QC_PYTHON" "$SCRIPT_DIR/qc.py" queue --top 50 --run "$qc_run" --batch "queue-$qc_run" \
          >"$artifacts/logs/qc-queue.log" 2>&1; then
        qc_queue="queue-$qc_run"
      else
        warn "qc-takes: the QC v2 listening queue could not be written (see $artifacts/logs/qc-queue.log)"
      fi
    else
      warn "qc-takes: QC v2 could not score the takes (see $artifacts/logs/qc-run.log)"
    fi
  fi
  {
    echo "qc-takes runID=$run_id split=$split${cells:+ cells=$cells}${label:+ label=$label}"
    echo "planned=$planned_count generated=$generated rejected=$rejected failed=$failed missing=$missing generation_limit=$limit"
    echo "introspection_bound=$introspection diagnostics_collect_fail=$collect_fail codec_traces=$traces_kept"
    echo "batches=$batch_total batch_fail=$batch_fail resumes=$batch_resumes"
    echo "manifest=$([[ $manifest_st -eq 0 ]] && echo PASS || echo FAIL)"
    echo "manifest_validation=$([[ $manifest_st -eq 0 && $validate_st -eq 0 ]] && echo PASS || echo FAIL)"
    echo "qc_v2=$qc_status run=${qc_run:-none}"
    echo "qc_gate=$qc_gate"
    echo "qc_gate_exit=$gate_exit"
    echo "qc_queue=$qc_queue"
  } | tee "$artifacts/verdict.txt"

  if (( manifest_st != 0 || validate_st != 0 )); then
    die "qc-takes FAIL: the takes manifest could not be bound or validated; artifacts are preserved in $artifacts"
  fi
  # A take the engine's mandatory QC refused is an outcome, recorded with its
  # flags. So is a take that reached the model's generation limit before it
  # finished speaking (`generation.incomplete`: the engine discards it and the
  # apps show an error), recorded as failed with that code; the detectors
  # abstain on it (no audio). A take with no output or any other engine failure
  # fails the lane.
  if [[ "$missing" != "0" || "$((failed - limit))" != "0" ]]; then
    die "qc-takes FAIL: $missing missing and $((failed - limit)) failed (besides $limit at the generation limit) of $planned_count planned takes; artifacts are preserved in $artifacts"
  fi
  note "qc-takes PASS · $planned_count takes · no benchmark record (calibration data) · $artifacts"
}

# test: deterministic Core and owned Qwen3 runtime tests. No UI process is
# launched and no frontend action is synthesized.
cmd_test() {
  local coverage=0 shipped=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --coverage) coverage=1; shift ;;
      --shipped-config) shipped=1; shift ;;
      *) die "unknown test argument '$1' (try --coverage or --shipped-config)" ;;
    esac
  done
  (( coverage && shipped )) && die "--coverage and --shipped-config measure different builds; pass one"
  local artifacts prefix=mac-test
  # Shipped configuration stays separate in the lane ledger.
  if (( shipped )); then prefix=mac-shipped; fi
  artifacts="$(mac_test_directory "$prefix")" || return 1
  local test_build_st=0 core_st=0 runtime_st=0 coverage_st=0
  local core_summary_st=0 runtime_summary_st=0
  local products="$QVOICE_XCODE_MACOS_DERIVED/Build/Products/Release"

  if (( coverage )); then
    note "test: coverage requested — instrumented build (opt-in; flips the shared cache, expect a rebuild)"
    export QVOICE_COVERAGE=1
    mkdir -p "$artifacts/profraw"
  fi
  if (( shipped )); then
    # The release values project.yml gives the owned targets, with testability kept for
    # @testable imports. Like --coverage it rebuilds the shared arena.
    note "test: shipped configuration — owned code -O whole-module, facade package in release with testability enabled"
    use_shipped_test_settings
  fi
  note "test: compile deterministic macOS test bundles"
  set +e
  build_mac_test_bundles "$artifacts/xcode-test-build.log" || test_build_st=$?

  if (( test_build_st == 0 )); then
    note "test: VocelloCoreTests"
    LLVM_PROFILE_FILE="$artifacts/profraw/core-%p.profraw" \
      run_mac_test_bundle VocelloCoreTests "$artifacts/core.log" || core_st=$?
    write_mac_test_summary "$artifacts/core.log" || core_summary_st=$?
    if (( coverage )); then
      write_mac_coverage "$artifacts" "$products" || coverage_st=$?
    fi
  else
    core_st="$test_build_st"
  fi

  note "test: Qwen3RuntimeTests (compatibility facade contracts)"
  local runtime_package="$ROOT_DIR/Packages/VocelloQwen3Core"
  # Use the same SwiftPM engine and invocation for building and running.
  # Verify the resulting XCTest binary before sealing the run's receipt.
  # The runtime package's build: debug normally, release with -enable-testing under
  # --shipped-config. Instrumentation only under --coverage.
  local runtime_configuration=debug runtime_optimization=Onone
  local -a runtime_flags=() runtime_selection=(--filter Qwen3RuntimeTests)
  if (( coverage )); then
    runtime_flags+=(--enable-code-coverage)
  fi
  if (( shipped )); then
    runtime_configuration=release
    runtime_optimization=O
    runtime_flags+=(-Xswiftc -enable-testing)
  fi
  # Hold the host-wide native lock like every xcodebuild does.
  local runtime_locked=0
  if acquire_native_lock "macos-test:swiftpm-runtime"; then
    runtime_locked=1
  else
    echo "could not acquire the host native lock ($QVOICE_NATIVE_LOCK)" > "$artifacts/runtime.log"
  fi
  if (( runtime_locked )) \
      && ensure_swiftpm_scratch_location "$runtime_package" "$QVOICE_SWIFTPM_RUNTIME_CACHE"; then
    local runtime_product=""
    run_with_deadline "$(mac_test_deadline_seconds)" "$artifacts/runtime.log" \
      run_runtime_test_command "$artifacts/runtime.log" \
      swift test --package-path "$runtime_package" \
      --scratch-path "$QVOICE_SWIFTPM_RUNTIME_CACHE" --configuration "$runtime_configuration" \
      ${runtime_flags[@]+"${runtime_flags[@]}"} \
      "${runtime_selection[@]}" || runtime_st=$?
    write_mac_test_summary "$artifacts/runtime.log" || runtime_summary_st=$?
    if (( runtime_st == 0 && runtime_summary_st == 0 )); then
      runtime_product="$(swiftpm_test_product "$runtime_package" "$QVOICE_SWIFTPM_RUNTIME_CACHE" \
        "$runtime_configuration" Qwen3RuntimeTests MLXAudioPackageTests)" || runtime_st=$?
    fi
    if (( coverage )); then
      local codecov_path
      codecov_path="$(swift test --package-path "$runtime_package" \
        --scratch-path "$QVOICE_SWIFTPM_RUNTIME_CACHE" --configuration debug \
        --show-codecov-path 2>/dev/null || true)"
      if [[ -n "$codecov_path" && -f "$codecov_path" && "$runtime_st" == 0 && "$runtime_summary_st" == 0 ]]; then
        cp "$codecov_path" "$artifacts/coverage-runtime.json" || coverage_st=$?
      else
        warn "coverage: SwiftPM codecov export unavailable"
        coverage_st=1
      fi
    fi
    if (( runtime_st == 0 && runtime_summary_st == 0 )); then
      local runtime_configuration_label=Debug
      (( shipped )) && runtime_configuration_label=Release
      write_build_provenance "$QVOICE_SWIFTPM_RUNTIME_CACHE/last-build.json" \
        "scripts/macos_test.sh runtime" Qwen3RuntimeTests "$runtime_configuration_label" \
        "platform=macOS,arch=arm64" arm64 "$runtime_optimization" unsigned \
        "$QVOICE_SWIFTPM_RUNTIME_CACHE" "$QVOICE_SWIFTPM_RUNTIME_CACHE" "$runtime_product" \
        || runtime_st=$?
    fi
  else
    runtime_st=1
  fi
  if (( runtime_locked )); then
    release_native_lock
  fi

  set -e
  printf 'test_build=%s\ncore=%s\nruntime=%s\ncore_summary=%s\nruntime_summary=%s\n' \
    "$test_build_st" "$core_st" "$runtime_st" "$core_summary_st" "$runtime_summary_st" \
    > "$artifacts/verdict.txt"
  printf 'audioseal_parity=outside host suite (use metal-test)\n' >> "$artifacts/verdict.txt"
  if (( coverage )); then
    # Non-blocking in this pass: coverage is measured and retained, never a verdict input.
    if (( coverage_st == 0 )) && [[ -f "$artifacts/coverage-summary.txt" ]]; then
      tail -n 1 "$artifacts/coverage-summary.txt" | sed 's/^/coverage=/' >> "$artifacts/verdict.txt"
    else
      printf 'coverage=unavailable (status %s)\n' "$coverage_st" >> "$artifacts/verdict.txt"
    fi
  fi
  cat "$artifacts/verdict.txt" >&2
  # One classified line per finished run (audit P1-1); recording never changes the verdict.
  python3 "$SCRIPT_DIR/lane_ledger.py" record "$artifacts" >&2 2>/dev/null || true
  if (( core_st == 0 && runtime_st == 0 && core_summary_st == 0 && runtime_summary_st == 0 )); then
    note "test verdict: PASS · artifacts → $artifacts"
  else
    warn "test verdict: FAIL · artifacts → $artifacts"
    return 1
  fi
}

cmd_telemetry_overhead() {
  # Explicit model-dependent diagnostic. UI readiness is checked separately by
  # scripts/ui_test.sh before every UI-driven generation.
  check_mac_test_models --strict
  "$SCRIPT_DIR/build.sh" cli-optimized >/dev/null
  local verdict_path overhead_st=0
  note "telemetry-overhead: 3 counterbalanced rotations; warm-up×1 + measured×2 per mode/rotation"
  verdict_path="$(python3 "$SCRIPT_DIR/telemetry_overhead.py" "$@")" || overhead_st=$?
  # Exit 3 (audit #63): a paired interval straddles its limit, a median exceeds
  # it under an interval that does not, or a measured take ran on a loaded,
  # throttled or low-power host. Never a pass or a fail.
  if (( overhead_st == 3 )); then
    warn "telemetry-overhead INCONCLUSIVE (see the reasons above) · $verdict_path"
    return 3
  fi
  (( overhead_st == 0 )) \
    || die "telemetry-overhead FAIL (see the artifact path reported by telemetry_overhead.py)"
  [[ -f "$verdict_path" ]] || die "telemetry-overhead verdict missing: $verdict_path"
  note "telemetry-overhead PASS (local diagnostic; not benchmark-history eligible) · $verdict_path"
}

# gate: one-command macOS deterministic gate — inputs → build → Core and
# runtime tests → crashes. QWENVOICE_GATE_BENCH=1 adds a seconds-long bench
# preflight before step 0 and a bounded engine bench after the crash delta;
# QWENVOICE_GATE_BENCH_SEED=1 runs the same bench but adds it to a staged,
# pooled baseline instead of comparing (promote it after at least three runs
# from one clean commit).

GATE_BENCH_BASELINE="$ROOT_DIR/benchmarks/baselines/mac-gate-bench.json"
# Untracked: seeding never dirties the tree it measures. Promotion is a copy.
GATE_BENCH_STAGED_BASELINE="$QVOICE_ARTIFACTS_MACOS/gates/staged-baseline/mac-gate-bench.json"
# The bench matrix. The preflight predicts the run's matrix hash from these same
# values, so the prediction and the bench command cannot drift apart.
GATE_BENCH_MODEL="pro_custom_speed"
GATE_BENCH_MODES="custom"
GATE_BENCH_VARIANTS="speed"
GATE_BENCH_LENGTHS="medium"
# Five warm takes (maintainer decision 2026-09-25, audit #5). Every warm#N cell
# is in the matrix hash and so in the baseline identity, and a seed run must
# carry this many takes in every warm cell (--seed-minimum-takes below).
GATE_BENCH_WARM=5
# Every gate take uses the memory-qualification seed: seeded takes are
# token-exact, so the gate's audio QC is reproducible from its record (audit
# #13). The seed is part of the matrix hash and so of the baseline identity.
GATE_BENCH_SEED=19790615

# The exact commands that seed a baseline, with this run's own paths (audit #14).
gate_bench_seed_hint() {
  local run_diag="$1" run_id="$2" artifacts="$3"
  printf '  seed from this run, no rerun: python3 scripts/summarize_generation_telemetry.py %q --run-id %q --evidence-manifest %q --engine-only --compare-states warm --seed-baseline %q --seed-minimum-takes %q\n' \
    "$run_diag" "$run_id" "$artifacts/benchmark-evidence.json" "$GATE_BENCH_STAGED_BASELINE" "$GATE_BENCH_WARM"
  printf '  or seed with new runs: QWENVOICE_GATE_BENCH_SEED=1 scripts/macos_test.sh gate\n'
  printf '  once at least three runs from one clean commit are staged, promote: cp %q %q\n' \
    "$GATE_BENCH_STAGED_BASELINE" "$GATE_BENCH_BASELINE"
}

# Timing lanes refuse a busy host at start (the preflight). The deterministic
# steps then load the host themselves, so the bench re-checks right before the
# model loads and lets that load settle for up to a minute (audit #54).
gate_bench_quiet_host() {
  local attempt output=""
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if output="$(require_quiet_host macos-gate-bench 2>&1)"; then
      printf '%s\n' "$output" >&2
      return 0
    fi
    (( attempt == 12 )) || sleep 5
  done
  printf '%s\n' "$output" >&2
  return 1
}

# Seconds-long bench prerequisites, checked before any build or test so a busy
# or non-canonical host, a missing model or a baseline the run could not use
# stops the gate at once rather than after the deterministic steps (audit #53).
gate_bench_preflight() {
  local gate_dir="$1" seeding="$2"
  local expected="$gate_dir/expected-identity.json"
  require_quiet_host macos-gate-bench || return 1
  python3 "$SCRIPT_DIR/publish_benchmark_history.py" expected-identity --platform macos \
    --modes "$GATE_BENCH_MODES" --variants "$GATE_BENCH_VARIANTS" \
    --lengths "$GATE_BENCH_LENGTHS" --warm "$GATE_BENCH_WARM" --seed "$GATE_BENCH_SEED" \
    --output "$expected" || return 1
  # The model helpers exit the shell on a missing model; the subshell turns
  # that into a failed step so the ledger is still finalized.
  ( require_mac_benchmark_models "$GATE_BENCH_MODEL" ) || return 1
  if (( seeding )); then
    python3 "$SCRIPT_DIR/summarize_generation_telemetry.py" \
      --preflight-baseline "$GATE_BENCH_STAGED_BASELINE" --expected-identity "$expected" --seeding
  else
    python3 "$SCRIPT_DIR/summarize_generation_telemetry.py" \
      --preflight-baseline "$GATE_BENCH_BASELINE" --expected-identity "$expected" || {
        echo "seed a baseline for this host and matrix: QWENVOICE_GATE_BENCH_SEED=1 scripts/macos_test.sh gate (at least three runs from one clean commit), then promote $GATE_BENCH_STAGED_BASELINE to $GATE_BENCH_BASELINE"
        return 1
      }
  fi
}

# Returns 0 on a pass (or a seeded run), 3 when the host made the run
# inconclusive, 1 on any failure.
run_gate_bench() {
  local gate_dir="$1" seeding="$2"
  local log="$gate_dir/bench.log"
  local verdict_json="$gate_dir/bench-verdict.json"
  local run_id
  run_id="mac-gate-bench-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$gate_dir/engine-benchmark"
  local runtime="$artifacts/runtime"
  local run_diag="$runtime/diagnostics"
  note "gate bench: $GATE_BENCH_MODES/$GATE_BENCH_VARIANTS/$GATE_BENCH_LENGTHS warm×$GATE_BENCH_WARM, seed $GATE_BENCH_SEED, medians compared (engine in-process)"
  # The optimized build logs on its own so bench.log keeps the measurement.
  "$ROOT_DIR/scripts/build.sh" cli-optimized >"$gate_dir/cli-build.log" 2>&1 \
    || { echo "gate bench: the optimized CLI build failed (see cli-build.log)" >>"$log"; return 1; }
  gate_bench_quiet_host >>"$log" 2>&1 \
    || { echo "gate bench: INCONCLUSIVE — the host was not quiet at bench time; nothing was measured" >>"$log"; return 3; }
  ( require_mac_benchmark_models "$GATE_BENCH_MODEL" ) >>"$log" 2>&1 || return 1
  mkdir -p "$runtime"
  ln -s "$(debug_models_dir)" "$runtime/models"
  ( capture_benchmark_source "$artifacts" ) >>"$log" 2>&1 || return 1

  QWENVOICE_DEBUG=1 "$QVOICE_BUILD_ROOT/vocello" bench --modes "$GATE_BENCH_MODES" \
    --variants "$GATE_BENCH_VARIANTS" --lengths "$GATE_BENCH_LENGTHS" --warm "$GATE_BENCH_WARM" \
    --seed "$GATE_BENCH_SEED" --run-id "$run_id" --label "mac-gate-bench" \
    --data-dir "$runtime" --force --no-summary >>"$log" 2>&1 || return 1
  [[ -s "$run_diag/engine/generations.jsonl" ]] \
    || { echo "gate bench: bench produced no run-scoped telemetry rows" >>"$log"; return 1; }
  [[ -s "$run_diag/bench-results.json" ]] \
    || { echo "gate bench: missing bench-results.json" >>"$log"; return 1; }

  # audioQC must pass on every row of THIS run.
  python3 "$LANE_DATA" audio-qc "$run_diag/engine/generations.jsonl" \
    >>"$log" 2>&1 || return 1

  # Freeze the exact validated take selection before any human summary or
  # comparison. The parent gate records it only after every gate step passes.
  python3 "$SCRIPT_DIR/publish_benchmark_history.py" engine \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --platform macos --run-id "$run_id" \
    --results "$run_diag/bench-results.json" --diagnostics "$run_diag" \
    --output-dir "$runtime/outputs/bench" --label "mac-gate-bench" --defer-record \
    >>"$log" 2>&1 || return 1

  local -a evidence_args=(
    "$run_diag" --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" --engine-only
  )
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "${evidence_args[@]}" \
    --label "mac-gate-bench" >>"$log" 2>&1 || return 1

  if (( seeding )); then
    # Governed seed: only a quiet host, a clean commit and the gate's full
    # $GATE_BENCH_WARM takes in every warm cell add the run to the staged
    # baseline, which prints the thresholds it now implies.
    local seed_status=0
    python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "${evidence_args[@]}" \
      --compare-states warm --seed-baseline "$GATE_BENCH_STAGED_BASELINE" \
      --seed-minimum-takes "$GATE_BENCH_WARM" \
      --verdict-json "$verdict_json" >>"$log" 2>&1 || seed_status=$?
    case "$seed_status" in
      0)
        {
          echo "gate bench: BASELINE SEEDED into $GATE_BENCH_STAGED_BASELINE"
          printf '  once at least three runs from one clean commit are staged, promote: cp %q %q\n' \
            "$GATE_BENCH_STAGED_BASELINE" "$GATE_BENCH_BASELINE"
        } >>"$log"
        return 0 ;;
      3) echo "gate bench: INCONCLUSIVE — the host was not quiet during the takes; nothing was seeded (see bench.log)" >>"$log"; return 3 ;;
      *) echo "gate bench: this run cannot seed the baseline (see bench.log)" >>"$log"; return 1 ;;
    esac
  fi

  # Regression compare against the committed baseline: medians of the warm
  # takes, each metric against its floor, three baseline MADs or the range of a
  # pooled baseline's runs (printed, and kept in bench-verdict.json); exit 2 on
  # regression, exit 3 when the host was loaded, throttled or in low power
  # (inconclusive, never a pass or a fail).
  if [[ -f "$GATE_BENCH_BASELINE" ]]; then
    local compare_status=0
    python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "${evidence_args[@]}" \
        --compare-baseline "$GATE_BENCH_BASELINE" --compare-states warm \
        --require-baseline-identity --verdict-json "$verdict_json" >>"$log" 2>&1 || compare_status=$?
    case "$compare_status" in
      0) echo "gate bench: no regression vs $(basename "$GATE_BENCH_BASELINE") (warm medians)" >>"$log" ;;
      1)
        {
          echo "gate bench: BASELINE INVALID — $GATE_BENCH_BASELINE does not match this run's identity (see bench.log)"
          gate_bench_seed_hint "$run_diag" "$run_id" "$artifacts"
        } >>"$log"
        return 1 ;;
      2) echo "gate bench: REGRESSION vs $GATE_BENCH_BASELINE (see bench.log)" >>"$log"; return 1 ;;
      3) echo "gate bench: INCONCLUSIVE — host load, low power or thermal state invalidated the comparison (see bench.log)" >>"$log"; return 3 ;;
      *) echo "gate bench: summarizer exited $compare_status before producing a verdict (see bench.log)" >>"$log"; return 1 ;;
    esac
  else
    {
      echo "gate bench: no committed baseline at $GATE_BENCH_BASELINE — compare skipped"
      gate_bench_seed_hint "$run_diag" "$run_id" "$artifacts"
    } >>"$log"
  fi
  return 0
}

gate_crash_delta() {
  local gate_dir="$1" crash_marker="$2"
  cmd_crashes >>"$gate_dir/crashes.log" 2>&1 || return 1
  # The app's crash, hang and spin reports written during the run, read after a
  # short settle time (scripts/lib/shared.sh, mac_new_diagnostic_reports).
  local new_reports
  new_reports="$(mac_new_diagnostic_reports "$crash_marker" 2>/dev/null || true)"
  if [[ -n "$new_reports" ]]; then
    printf '%s\n' "$new_reports" >"$gate_dir/new-crashes.txt"
    return 1
  fi
}

# Finalize the ledger, print the one gate verdict and exit. An inconclusive
# bench is its own outcome (exit 3), never PASS or FAIL (release.md); its ledger
# records the bench step as failed with exit code 3, so that failure alone does
# not turn the gate into a FAIL.
gate_finish() {
  local verdict="$1" step_ledger="$2" gate_dir="$3" overall="$4" inconclusive="$5"
  local ledger_passed=1 status=0
  echo | tee -a "$verdict"
  required_steps_finalize "$step_ledger" || ledger_passed=0
  if (( ledger_passed == 0 && inconclusive == 0 )); then
    overall=1
  fi
  if (( overall == 0 && inconclusive == 0 )); then
    echo "GATE: PASS" | tee -a "$verdict"; note "gate PASS · $gate_dir"
  elif (( overall == 0 )); then
    echo "GATE: INCONCLUSIVE" | tee -a "$verdict"; note "gate INCONCLUSIVE · $gate_dir"; status=3
  else
    echo "GATE: FAIL" | tee -a "$verdict"; note "gate FAIL · $gate_dir"; status=1
  fi
  cat "$verdict" >&2
  exit "$status"
}

cmd_gate() {
  local run_id
  run_id="mac-gate-$(date +%Y%m%d-%H%M%S)"
  local gate_dir="$QVOICE_ARTIFACTS_MACOS/gates/gate-$run_id"
  local verdict="$gate_dir/verdict.txt"
  local step_ledger="$gate_dir/required-steps.json"
  mkdir -p "$gate_dir"
  local overall=0 inconclusive=0
  local gate_bench=0 seeding=0
  [[ "${QWENVOICE_GATE_BENCH:-0}" == "1" ]] && gate_bench=1
  if [[ "${QWENVOICE_GATE_BENCH_SEED:-0}" == "1" ]]; then
    gate_bench=1
    seeding=1
  fi
  local total_steps=3
  (( gate_bench )) && total_steps=4
  local workflow="macos-gate"
  (( gate_bench )) && workflow="macos-gate-with-benchmark"
  required_steps_init "$step_ledger" "$workflow" "$run_id"
  { echo "Vocello macOS gate — $run_id"; echo; } | tee "$verdict"

  if (( gate_bench )); then
    note "gate bench preflight: quiet host, canonical hardware, benchmark model, baseline identity"
    if required_step_run "$step_ledger" benchmark-preflight \
        gate_bench_preflight "$gate_dir" "$seeding" >>"$gate_dir/preflight.log" 2>&1; then
      echo "bench preflight: PASS" | tee -a "$verdict"
    else
      echo "bench preflight: FAIL (see preflight.log); no gate step ran" | tee -a "$verdict"
      # The reason up front (a busy host, non-canonical hardware, a missing
      # model, a predicted BASELINE INVALID and its seed command), not only in
      # the log (audit #53).
      { tail -n 15 "$gate_dir/preflight.log" 2>/dev/null || true; } | sed 's/^/  /' | tee -a "$verdict"
      gate_finish "$verdict" "$step_ledger" "$gate_dir" 1 0
    fi
  fi

  # Marker for the gate-fatal crash-delta check: only .ips files newer than this
  # (i.e. crashes that happen DURING the gate run) fail the gate.
  local crash_marker="$gate_dir/.crash-marker"
  touch "$crash_marker"

  # CI runs the complete Python suite on every pushed commit. Locally the gate
  # skips it while scripts/ and config/ have no uncommitted changes
  # (QVOICE_GATES=quick, which check_project_inputs.sh ignores in CI), so a
  # committed but unpushed scripts change is left to CI; set QVOICE_GATES to
  # override.
  note "gate step 0/$total_steps: check_project_inputs"
  if required_step_run "$step_ledger" project-inputs \
      env QVOICE_GATES="${QVOICE_GATES:-quick}" "$SCRIPT_DIR/check_project_inputs.sh" \
      >>"$gate_dir/inputs.log" 2>&1; then
    echo "check_project_inputs: PASS" | tee -a "$verdict"
  else echo "check_project_inputs: FAIL" | tee -a "$verdict"; overall=1; fi

  note "gate step 1/$total_steps: build_foundation_targets macos"
  if required_step_run "$step_ledger" foundation-build \
      "$SCRIPT_DIR/build_foundation_targets.sh" macos >>"$gate_dir/build.log" 2>&1; then
    echo "build_foundation macos: PASS" | tee -a "$verdict"
  else echo "build_foundation macos: FAIL" | tee -a "$verdict"; overall=1; fi

  # `test` runs VocelloCoreTests and the Qwen3 runtime tests; a separate
  # core-test step ran the same Core bundle a second time (audit #57).
  note "gate step 2/$total_steps: deterministic Core + Qwen3 runtime tests"
  if required_step_run "$step_ledger" deterministic-tests cmd_test \
      >>"$gate_dir/test.log" 2>&1; then
    echo "test: PASS" | tee -a "$verdict"
  else echo "test: FAIL" | tee -a "$verdict"; overall=1; fi

  note "gate step 3/$total_steps: crashes (GATE-FATAL on new .ips during this run)"
  if required_step_run "$step_ledger" crash-delta \
      gate_crash_delta "$gate_dir" "$crash_marker"; then
    echo "crashes: PASS (no new .ips)" | tee -a "$verdict"
  else
    echo "crashes: FAIL (see crashes.log/new-crashes.txt)" | tee -a "$verdict"
    overall=1
  fi

  if (( gate_bench )); then
    if (( overall != 0 )); then
      # A failed gate cannot pass, so the bench's model and build time is not
      # spent; its step stays unrecorded and finalization marks it missing.
      echo "bench: SKIPPED (an earlier gate step failed)" | tee -a "$verdict"
    else
      local bench_purpose="compared with the committed baseline"
      (( seeding )) && bench_purpose="seeding the staged baseline"
      note "gate step 4/$total_steps: bounded vocello bench ($bench_purpose)"
      local bench_status=0
      required_step_run "$step_ledger" benchmark-validation \
        run_gate_bench "$gate_dir" "$seeding" || bench_status=$?
      case "$bench_status" in
        0)
          if (( seeding )); then
            echo "bench: BASELINE SEEDED (see bench.log)" | tee -a "$verdict"
          else
            echo "bench: PASS (see bench.log)" | tee -a "$verdict"
          fi ;;
        3) echo "bench: INCONCLUSIVE (host load, low power or thermal state; see bench.log)" | tee -a "$verdict"; inconclusive=1 ;;
        *) echo "bench: FAIL (see bench.log)" | tee -a "$verdict"; overall=1 ;;
      esac
    fi
  fi

  if (( overall == 0 && gate_bench && ! inconclusive )); then
    if required_step_run "$step_ledger" history-publication \
        record_benchmark_history "$gate_dir/engine-benchmark" >>"$gate_dir/bench.log" 2>&1; then
      echo "history: PASS" | tee -a "$verdict"
    else
      echo "history: FAIL (see bench.log)" | tee -a "$verdict"
      overall=1
    fi
  fi

  gate_finish "$verdict" "$step_ledger" "$gate_dir" "$overall" "$inconclusive"
}


cmd_release_readiness() {
  [[ $# -eq 0 ]] || die "release-readiness accepts no arguments"
  local run_id
  run_id="release-readiness-$(date +%Y%m%d-%H%M%S)"
  local out="$QVOICE_ARTIFACTS_MACOS/release-readiness/$run_id"
  local crash_marker="$out/.crash-marker"
  local step_ledger="$out/required-steps.json"
  mkdir -p "$out"
  touch "$crash_marker"
  required_steps_init "$step_ledger" macos-release-readiness "$run_id"

  note "release readiness: project inputs"
  required_step_run "$step_ledger" project-inputs \
    "$SCRIPT_DIR/check_project_inputs.sh" 2>&1 | tee "$out/project-inputs.log"

  note "release readiness: exact-path app build"
  required_step_run "$step_ledger" app-build \
    "$SCRIPT_DIR/build.sh" build 2>&1 | tee "$out/build.log"

  note "release readiness: deterministic macOS tests"
  required_step_run "$step_ledger" deterministic-tests cmd_test \
    2>&1 | tee "$out/tests.log"

  note "release readiness: crash delta"
  required_step_run "$step_ledger" crash-delta \
    gate_crash_delta "$out" "$crash_marker" \
    || die "release readiness found a crash-check failure (see $out/crashes.log and $out/new-crashes.txt)"

  required_steps_finalize "$step_ledger" \
    || die "release readiness required-step ledger did not pass"

  printf 'RELEASE READINESS: PASS\n' | tee "$out/verdict.txt"
  note "release readiness PASS · $out"
}

main() {
  if [[ "${1:-}" == "--lead-only" ]]; then
    export QVOICE_LEAD_ONLY=1
    shift
  fi
  local sub="${1:-help}"; shift || true
  # Keep the model fixture out of deterministic, sanitizer and composite lanes.
  [[ "$sub" == core-test && -n "${VOCELLO_TEST_BENCH_FIXTURE:-}" ]] || unset VOCELLO_TEST_BENCH_FIXTURE
  case "$sub" in
    help|-h|--help) ;;
    *) vocello_use_selected_python "$ROOT_DIR" ;;
  esac
  case "$sub" in
    crashes) cmd_crashes "$@" ;;
    debug)   cmd_debug "$@" ;;
    logs)    cmd_logs "$@" ;;
    profile)
      # Profiles publish per-take interval statistics, a timing witness, so
      # they refuse a busy host like the other timing lanes (audit #99).
      require_quiet_host macos-profile || die "profiling needs a quiet host"
      cmd_profile "$@"
      ;;
    memory)
      require_build_free_space memory-qualification \
        || die "macOS memory qualification storage preflight failed"
      require_quiet_host macos-memory || die "macOS memory qualification needs a quiet host"
      cmd_memory "$@"
      ;;
    preflight) cmd_preflight "$@" ;;
    metal-test)
      require_build_free_space runtime-tests || die "Metal test storage preflight failed"
      cmd_metal_test "$@"
      ;;
    core-test)
      require_build_free_space runtime-tests || die "macOS test storage preflight failed"
      cmd_core_test "$@"
      ;;
    tsan)
      require_build_free_space runtime-tests || die "macOS TSan storage preflight failed"
      cmd_tsan "$@"
      ;;
    lang-bench)
      require_build_free_space language-benchmark || die "language benchmark storage preflight failed"
      require_quiet_host macos-lang-bench || die "language benchmark needs a quiet host"
      cmd_lang_bench "$@"
      ;;
    qc-takes)
      require_build_free_space language-benchmark || die "calibration-take storage preflight failed"
      require_quiet_host macos-qc-takes agents-allowed || die "calibration takes need a quiet host"
      cmd_qc_takes "$@"
      ;;
    test)
      require_build_free_space runtime-tests || die "macOS test storage preflight failed"
      cmd_test "$@"
      ;;
    telemetry-overhead)
      require_build_free_space telemetry-overhead || die "telemetry-overhead storage preflight failed"
      require_quiet_host macos-telemetry-overhead || die "telemetry-overhead parity needs a quiet host"
      cmd_telemetry_overhead "$@"
      ;;
    gate)
      # Only the bench needs a quiet host: its ledgered preflight checks it, so
      # the deterministic gate still runs beside an agent or a native build (V-5).
      require_build_free_space runtime-tests || die "macOS gate storage preflight failed"
      cmd_gate "$@"
      ;;
    release-readiness)
      require_build_free_space runtime-tests || die "release-readiness storage preflight failed"
      cmd_release_readiness "$@"
      ;;
    models)    cmd_models "$@" ;;
    help|-h|--help)
      sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//' >&2
      ;;
    *) die "unknown subcommand '$sub' (try: preflight|core-test|metal-test|tsan|lang-bench|qc-takes|test|telemetry-overhead|crashes|debug|logs|profile|memory|gate|release-readiness|models|help)" ;;
  esac
}

main "$@"
