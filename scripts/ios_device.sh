#!/usr/bin/env bash
# On-device iPhone build/test driver for Vocello — CoreDevice via `devicectl`.
# Repository scripts own build, launch, telemetry, crash, and physical-device proof.
#
# Pairs with IOSDeviceDiagnosticsRunner (Sources/iOS/IOSDeviceDiagnosticsRunner.swift): `bench`
# launches the app with QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC set, the in-app runner
# performs one non-UI generation and writes a completion sentinel + telemetry into the
# App-Group container, and this script pulls them back and summarizes.
#
# Privacy: the signing team is DERIVED AT RUNTIME from the local keychain (the OU of
# the "Apple Development" cert) — never hardcoded/committed; $QWENVOICE_DEVELOPMENT_TEAM
# overrides. The device is auto-discovered, or pinned via $QVOICE_IOS_DEVICE_ID —
# neither is committed. Signing uses automatic provisioning by default and falls back
# to OFFLINE manual signing (the already-installed dev profile + the Apple Development
# identity) when no Apple ID is signed into Xcode — so no account login is needed.
#
# Usage:
#   scripts/ios_device.sh [--lead-only] <command>  # --lead-only works before or after the subcommand
#   scripts/ios_device.sh connection               # paired iPhone over Wi-Fi or USB, no device identifiers
#   scripts/ios_device.sh doctor                   # environment + device preflight
#   scripts/ios_device.sh build [--optimized]      # signed device build (-Onone owned, or -O wholemodule)
#   scripts/ios_device.sh install                 # install the built app
#   scripts/ios_device.sh launch [spec]           # launch (with device diagnostics if spec given)
#   scripts/ios_device.sh console [spec] [--voice-id SAVED_VOICE_ID]
#                                                 # attached launch, stream diagnostics stdout live
#   scripts/ios_device.sh pull [dest]             # pull the app-container diagnostics mirror
#   scripts/ios_device.sh pull DEST --subtree NAME... [--optional-subtree NAME...]
#                                                 # pull only those diagnostics subtrees
#   scripts/ios_device.sh bench [spec] [--no-publish] [--label RUN_ID] [--memory-profile PROFILE]
#   scripts/ios_device.sh bench [spec] --no-publish --floor-probe iphone15|iphone15pro|iphone17pro
#                              [--observe parity|feedback|counters]
#                              [--audio-only]  # pinned local Clone probe only
#   scripts/ios_device.sh bench SPEC --no-publish --floor-probe MODEL --endurance  # 1 cold + 40 warm
#   scripts/ios_device.sh prepare-floor-probe iphone15  # install the explicitly selected internal test build
#                               [--voice-id SAVED_VOICE_ID]
#   scripts/ios_device.sh lang-bench [--subset quick|full] [--label RUN_ID]
#                               [--diagnostic-cohort[=PATH]]
#                                                 # headless language/output matrix; optional
#                                                 # fixed-seed diagnostic cohort never publishes history
#   scripts/ios_device.sh delivery-reliability --plan PLAN.json --script-file SCRIPT.txt
#                                                 # governed Built-in Voice startup characterization
#   scripts/ios_device.sh voice-reliability --plan PLAN.json --private-map MAP.json [--resume]
#                                                 # read-only Clone/transcription/French Design diagnosis
#   scripts/ios_device.sh voice-reliability-export --plan PLAN.json --evidence SUMMARY.json --output DIR
#                                                 # digest-filtered private reference export + alias map
#   scripts/ios_device.sh speech-assets           # resolve/install DE/ES/JA/ZH DictationTranscriber
#                                                 # assets and recheck Vocello's legacy Speech readiness
#   scripts/ios_device.sh enroll-clone-fixture --wav W.wav --transcript W.txt  # headless fixture voice enrollment
#   scripts/ios_device.sh crashes [--test]         # pull + symbolicate on-device crash/hang diagnostics (MetricKit)
#   scripts/ios_device.sh debug [spec]             # attached launch + LLDB attach guidance (get-task-allow build)
#   scripts/ios_device.sh logs [spec] [--voice-id SAVED_VOICE_ID]
#                                                 # attached launch teeing stdout → build/artifacts/diagnostics/ios/logs/<run>.log
#   scripts/ios_device.sh profile [--kind cpu|memory|metal|witness] [--no-publish] [--keep-trace] [spec]
#                                                 # exact-PID Instruments diagnostic generation
#   scripts/ios_device.sh memory --voice-id SAVED_VOICE_ID [--no-publish] [--label ID]
#                                                 # one-process retained-memory qualification
#   scripts/ios_device.sh clone-conditioning [--label ID]
#                                                 # local-only transcript-backed vs x-vector proof
#   scripts/ios_device.sh memory-field-report [pulled-diagnostics]
#                                                 # local-only delayed MetricKit summary; never contacts phone
#   scripts/ios_device.sh preflight                # paired-device, signing, build, and dSYM readiness
#   scripts/ios_device.sh device-state [--json|--json-v2] [watch [--interval N] [--count N]]
#                                                 # paired-device reachability and lock state
#   scripts/ios_device.sh gate                 # explicit device gate: preflight → generation → crashes → verdict
#                                              # (generation needs Speed on device; QVOICE_GATE_SKIP_GENERATION=1 to skip)
#
# Device diagnostics spec: <mode>:<variant>:<text> (default custom:speed:<built-in sentence>).
#   mode ∈ custom|design|clone, variant ∈ speed|quality (iPhone is speed-only).
#
# Env:
#   QWENVOICE_DEVELOPMENT_TEAM   (optional) Apple team id; auto-derived from the keychain
#                                Apple Development cert OU when unset
#   QVOICE_IOS_MANUAL_SIGN       (optional) set to 1 to force offline manual signing
#                                (otherwise automatic, with auto-fallback to manual)
#   QVOICE_IOS_DEVICE_ID         (optional) devicectl device id/name/udid; else auto
#   QVOICE_IOS_BENCH_TIMEOUT     (optional) bench sentinel timeout seconds (default 300)
#   QVOICE_IOS_SPEECH_ASSET_TIMEOUT
#                                (optional) Speech asset bootstrap timeout seconds (default 1800)
#   QVOICE_IOS_PROFILE_START_TIMEOUT
#                                (optional) maximum tracer-start wait seconds (default 30)
#   QVOICE_IOS_PROFILE_PREDICTED_SECONDS
#                                (optional) seconds after resume before a profile first
#                                probes its take's sentinel (default 10, provisional)
#   QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID
#                                exact prepared saved-voice identifier required for clone diagnostics

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
. "$ROOT_DIR/scripts/lib/build_paths.sh"
# shellcheck source=lib/python.sh
. "$ROOT_DIR/scripts/lib/python.sh"
. "$ROOT_DIR/scripts/lib/required_steps.sh"
. "$ROOT_DIR/scripts/lib/dev_signing.sh"
. "$ROOT_DIR/scripts/lib/test_models.sh"

SCHEME="VocelloiOS"
CONFIG="Release"
BUNDLE_ID="com.patricedery.vocello"
APP_GROUP="group.com.patricedery.vocello.shared"
# Single shared physical-device iOS compilation cache. Retained evidence is
# always written below build/artifacts instead of being mixed into this tree.
DERIVED="$QVOICE_XCODE_IOS_DERIVED"
APP_PATH="$DERIVED/Build/Products/Release-iphoneos/Vocello.app"
# Only the explicit local commands below may set this dynamically scoped value.
# Never inherit an experiment from the user's environment.
IOS_FLOOR_PROBE=""
PROJECT="$ROOT_DIR/QwenVoice.xcodeproj"
PROFILES_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"

# Reuse the shared storage-bloat advisory (warn-only; never deletes).
. "$ROOT_DIR/scripts/lib/build_cache.sh"
. "$ROOT_DIR/scripts/lib/host_preflight.sh"
. "$ROOT_DIR/scripts/lib/shared.sh"
. "$ROOT_DIR/scripts/lib/ios_device_state.sh"

uuid_set() {
  /usr/bin/dwarfdump --uuid "$1" 2>/dev/null \
    | awk '{ print toupper($2) }' \
    | LC_ALL=C sort -u
}

validate_dsym_identity() {
  local binary="$1" dsym="$2"
  local dwarf="$dsym/Contents/Resources/DWARF/Vocello"
  [[ -f "$binary" ]] || die "cannot validate dSYM: missing Mach-O $binary"
  [[ -f "$dwarf" ]] || die "cannot validate dSYM: missing DWARF binary $dwarf"
  local binary_uuids dsym_uuids
  binary_uuids="$(uuid_set "$binary")"
  dsym_uuids="$(uuid_set "$dwarf")"
  [[ -n "$binary_uuids" && "$binary_uuids" == "$dsym_uuids" ]] \
    || die "dSYM UUID mismatch for $binary (binary=${binary_uuids:-none}, dsym=${dsym_uuids:-none})"
}

redact_device_id() {
  local raw="${1:-}"
  if [[ "${#raw}" -gt 8 ]]; then
    printf 'iPhone(…%s)' "${raw: -4}"
  elif [[ -n "$raw" ]]; then
    printf 'iPhone(configured)'
  else
    printf 'iPhone(none)'
  fi
}

# Pull only the crash reports. On a paired phone the rest of diagnostics can
# contain months of unrelated telemetry. Only the precise missing-node error
# is an empty snapshot. A transport failure must never count as a clean run.
pull_app_crash_reports() {
  local dest="$1" dev
  local log="$dest/pull.log"
  local source="Library/Caches/Vocello/diagnostics/crashes"
  dev="$(resolve_device)" || return 1
  mkdir -p "$dest/crashes" || return 1
  if ! xcrun devicectl device copy from --device "$dev" \
      --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
      --source "$source" --destination "$dest/crashes" --timeout 30 --quiet >"$log" 2>&1; then
    if grep -Fq "Failed to retrieve the file node for $source" "$log" \
        && grep -Fq 'CoreDeviceError error 7000' "$log"; then
      return 0
    fi
    warn "could not collect iOS crash reports (see $log)"
    return 1
  fi
}

capture_benchmark_source() {
  local artifacts="$1"
  local crash_before="$artifacts/crash-before"
  pull_app_crash_reports "$crash_before" || die "could not establish the pre-run iOS crash baseline"
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" snapshot \
    --output "$artifacts/benchmark-source.json" --crash-scope ios \
    --crash-diagnostics "$crash_before" >/dev/null \
    || die "could not capture pre-run benchmark provenance"
}

# Bash 3.2 unwinds function-local variables before an EXIT trap executes. Keep
# the one active physical-device profile's owned process/retention state in
# explicit globals so failure cleanup can still terminate the exact PID.
PROFILE_TRACE_ACTIVE=0
PROFILE_TRACE_PUBLISHED=0
PROFILE_TRACE_KIND=""
PROFILE_TRACE_PHASE=""
PROFILE_TRACE_ARTIFACTS=""
PROFILE_TRACE_PATH=""
PROFILE_TRACE_XCTRACE_PID=""
PROFILE_TRACE_DEVICE_CLEANUP=""

profile_failure_cleanup() {
  local status=$?
  trap - EXIT
  set +e
  [[ -z "$PROFILE_TRACE_XCTRACE_PID" ]] \
    || kill "$PROFILE_TRACE_XCTRACE_PID" >/dev/null 2>&1 || true
  [[ -z "$PROFILE_TRACE_DEVICE_CLEANUP" ]] || eval "$PROFILE_TRACE_DEVICE_CLEANUP"
  if (( status != 0 && PROFILE_TRACE_ACTIVE == 1 && PROFILE_TRACE_PUBLISHED == 0 )); then
    python3 "$ROOT_DIR/scripts/lib/profile_trace_retention.py" mark-failure \
      --root "$ROOT_DIR" --platform ios --kind "$PROFILE_TRACE_KIND" \
      --artifact-dir "$PROFILE_TRACE_ARTIFACTS" --trace "$PROFILE_TRACE_PATH" \
      --phase "$PROFILE_TRACE_PHASE" --exit-code "$status" >/dev/null \
      || warn "could not compact older failed $PROFILE_TRACE_KIND profile traces"
  fi
  exit "$status"
}

# device-state [--json|--json-v2] [watch [--interval N] [--count N]]
# Exit codes: 0 READY · 14 DEVICE_UNREACHABLE.
cmd_device_state() {
  local as_json=0 json_v2=0 watch=0 interval=2 count=3
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) as_json=1; shift ;;
      --json-v2) as_json=1; json_v2=1; shift ;;
      watch) watch=1; shift ;;
      --interval) interval="${2:?}"; shift 2 ;;
      --count) count="${2:?}"; shift 2 ;;
      *) die "unknown device-state flag: $1" ;;
    esac
  done

  local dev; dev="$(resolve_device 2>/dev/null || true)"

  if (( watch )); then
    local line verdict detail
    line="$(probe_device_state_watch "$dev" "$interval" "$count")"
    verdict="${line%%|*}"
    detail="${line#*|}"
    if (( as_json && json_v2 )); then
      probe_device_state_json "$dev"
    elif (( as_json )); then
      VERDICT="$verdict" DETAIL="$detail" ADVICE="$(device_state_advice "$verdict")" python3 -c '
import json, os
print(json.dumps({"verdict": os.environ["VERDICT"], "detail": os.environ["DETAIL"], "advice": os.environ["ADVICE"], "probeVersion": 1}))'
    else
      note "device state (watch): $verdict — $detail"
      note "  $(device_state_advice "$verdict")"
    fi
    exit "$(device_state_exit_code "$verdict")"
  fi

  if (( as_json && json_v2 )); then
    local payload verdict
    payload="$(probe_device_state_json "$dev")"
    printf '%s\n' "$payload"
    verdict="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("verdict",""))' <<<"$payload")"
    exit "$(device_state_exit_code "$verdict")"
  fi

  local line verdict detail
  line="$(probe_device_state "$dev")"
  verdict="${line%%|*}"
  detail="${line#*|}"
  if (( as_json )); then
    VERDICT="$verdict" DETAIL="$detail" ADVICE="$(device_state_advice "$verdict")" python3 -c '
import json, os
print(json.dumps({
    "verdict": os.environ["VERDICT"],
    "detail": os.environ["DETAIL"],
    "advice": os.environ["ADVICE"],
    "probeVersion": 1,
}))'
  else
    note "device state: $verdict — $detail"
    note "  $(device_state_advice "$verdict")"
  fi
  exit "$(device_state_exit_code "$verdict")"
}

# ─── Code signing (all values DERIVED AT RUNTIME; never hardcoded/committed) ──────
# Team id = the OU of the keychain "Apple Development" cert. NOTE: the team is the
# cert's OU, NOT the parenthetical in its CN ("Apple Development: …(XXXXXXXXXX)") —
# that parenthetical is a per-developer identifier; mistaking it for the team yields
# "No Account for Team …". $QWENVOICE_DEVELOPMENT_TEAM overrides if set. derive_team
# lives in scripts/lib/dev_signing.sh, shared with scripts/ui_test.sh.

require_team() {
  derive_team >/dev/null \
    || die "no signing team — set QWENVOICE_DEVELOPMENT_TEAM=<apple-team-id>, or install an 'Apple Development' certificate (Xcode → Settings → Accounts) so it can be auto-derived from the keychain"
}

development_identity_status() {
  local team="$1"
  python3 "$ROOT_DIR/scripts/lib/ios_signing_identity.py" check --team "$team"
}

require_development_identity() {
  local team="$1" detail
  if ! detail="$(development_identity_status "$team" 2>/dev/null)"; then
    die "device signing unavailable — ${detail:-the Apple Development identity could not be inspected}"
  fi
}

# Echo the NAME of the installed *development* provisioning profile (get-task-allow=true)
# whose application-identifier == <team>.<BUNDLE_ID>. Empty if none. Lets manual signing
# reuse an already-present profile with zero Apple-account round-trip.
find_dev_profile_name() {
  local team="$1"
  [[ -d "$PROFILES_DIR" ]] || return 0
  local f plist appid gta name
  for f in "$PROFILES_DIR"/*.mobileprovision; do
    [[ -e "$f" ]] || continue
    plist="$(security cms -D -i "$f" 2>/dev/null)" || continue
    gta="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:get-task-allow' /dev/stdin <<<"$plist" 2>/dev/null)" || continue
    [[ "$gta" == "true" ]] || continue
    appid="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' /dev/stdin <<<"$plist" 2>/dev/null)" || continue
    if [[ "$appid" == "$team.$BUNDLE_ID" ]]; then
      name="$(/usr/libexec/PlistBuddy -c 'Print :Name' /dev/stdin <<<"$plist" 2>/dev/null)" || continue
      [[ -n "$name" ]] && { printf '%s' "$name"; return 0; }
    fi
  done
  return 0
}

# Populate SIGN_ARGS for xcodebuild. auto = automatic signing + provisioning updates
# (needs the Apple ID present in Xcode). manual = the installed dev profile + the
# Apple Development identity, fully offline (no Apple-account contact).
SIGN_ARGS=()
build_sign_args() {
  local mode="$1" team="$2"
  if [[ "$mode" == manual ]]; then
    local prof; prof="$(find_dev_profile_name "$team")"
    [[ -n "$prof" ]] || die "manual signing: no installed development profile for $team.$BUNDLE_ID (generate one once via Xcode, or unset QVOICE_IOS_MANUAL_SIGN to use automatic signing)"
    note "manual signing → profile: $prof"
    SIGN_ARGS=(
      DEVELOPMENT_TEAM="$team"
      CODE_SIGN_STYLE=Manual
      PROVISIONING_PROFILE_SPECIFIER="$prof"
      CODE_SIGN_IDENTITY="Apple Development"
    )
  else
    SIGN_ARGS=(
      -allowProvisioningUpdates
      DEVELOPMENT_TEAM="$team"
      CODE_SIGN_STYLE=Automatic
    )
  fi
}

# Share physical-phone selection with XCUITest. A network tunnel may open on
# the first operation. Never choose among multiple reachable phones by name.
resolve_device() {
  python3 "$ROOT_DIR/scripts/lib/ios_coredevice_probe.py" resolve
}

# xctrace and CoreDevice intentionally expose different identifiers for the
# same physical phone. Resolve the Instruments UDID from CoreDevice's stable
# JSON, then require that xctrace currently lists it in the online Devices
# section before the profile lane launches or suspends Vocello.

resolve_xctrace_device() {
  local dev="$1"
  local details inventory
  details="$(mktemp)"
  inventory="$(mktemp)"
  xcrun devicectl device info details --device "$dev" \
    --json-output "$details" --quiet >/dev/null 2>&1 \
    || { rm -f "$details" "$inventory"; die "could not resolve the physical iPhone for Instruments"; }
  local udid
  udid="$(python3 - "$details" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
udid = (((payload.get("result") or {}).get("hardwareProperties") or {}).get("udid") or "")
if not udid:
    raise SystemExit(1)
print(udid)
PY
)" || { rm -f "$details" "$inventory"; die "CoreDevice did not report an Instruments UDID"; }
  xcrun xctrace list devices >"$inventory" 2>&1 \
    || { rm -f "$details" "$inventory"; die "xctrace could not list Instruments devices"; }
  local result status=0
  result="$(xctrace_inventory_status "$udid" <"$inventory")" || status=$?
  rm -f "$details" "$inventory"
  case "$status" in
    0) printf '%s' "$result" ;;
    20) die "Instruments sees the paired iPhone as offline — reconnect/unlock it and wait until 'xcrun xctrace list devices' shows it under Devices" ;;
    21) die "the paired iPhone is absent from Instruments — reconnect it and confirm Xcode device services before profiling" ;;
    *) die "could not match the CoreDevice phone to an Instruments device" ;;
  esac
}

cmd_doctor() {
  local rc=0
  note "Vocello iOS device doctor"
  command -v xcrun >/dev/null || die "xcrun not found (install Xcode)"
  printf '  xcode: %s\n' "$(xcodebuild -version 2>/dev/null | head -1)" >&2
  require_ios_xcode_platform || die "selected Xcode lacks usable iOS Platform Support"
  local team_d
  if team_d="$(derive_team 2>/dev/null)" && [[ -n "$team_d" ]]; then
    local src="keychain"; [[ -n "${QWENVOICE_DEVELOPMENT_TEAM:-}" ]] && src="env"
    printf '  team:  %s (%s)\n' "$team_d" "$src" >&2
    local signing_detail
    if signing_detail="$(development_identity_status "$team_d" 2>/dev/null)"; then
      printf '  signing: OK (%s)\n' "$signing_detail" >&2
    else
      warn "signing: ✗ ${signing_detail:-Apple Development identity unavailable}"
      rc=1
    fi
  else
    warn "no signing team — set QWENVOICE_DEVELOPMENT_TEAM, or add an Apple Development cert (Xcode → Settings → Accounts)"
    rc=1
  fi
  local dev; dev="$(resolve_device)"
  python3 "$ROOT_DIR/scripts/lib/ios_coredevice_probe.py" status --device "$dev" >&2 || rc=1
  if [[ -d "$APP_PATH" ]]; then
    printf '  app:   built (%s)\n' "$APP_PATH" >&2
    local ent; ent="$(codesign -d --entitlements :- "$APP_PATH" 2>/dev/null || true)"
    if grep -q 'application-groups' <<<"$ent"; then
      printf '  app group: OK (%s)\n' "$APP_GROUP" >&2
    else
      warn "app group missing from signed app — rebuild after fixing CODE_SIGN_ENTITLEMENTS (run: $0 build)"
    fi
    if grep -q 'increased-memory-limit' <<<"$ent"; then
      printf '  increased-memory-limit: OK\n' >&2
    else
      warn "increased-memory-limit missing from signed app"
    fi
  else
    printf '  app:   not built yet (run: %s build)\n' "$0" >&2
  fi
  (( rc == 0 )) && note "doctor OK" || die "doctor found blocking prerequisites (see above)"
}

cmd_build() {
  require_ios_xcode_platform || die "iOS build is blocked by the selected Xcode toolchain"
  require_build_free_space device-build || die "iOS build storage preflight failed"
  local diagnostics_build=0
  local optimized_build=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --device-diagnostics|--device-diagnostics-crash-test) diagnostics_build=1; shift ;;
      # Benchmarks build optimized so the published label matches the shipped
      # topology; the fast local loop stays -Onone.
      --optimized) optimized_build=1; shift ;;
      *) die "unknown build argument: $1" ;;
    esac
  done
  require_team
  local team; team="$(derive_team)"
  require_development_identity "$team"
  ensure_project_regenerated
  ensure_spm_resolved "$QVOICE_SCRATCH_PACKAGE_RESOLUTION" \
    "$QVOICE_XCODE_SOURCE_PACKAGES" ios-device VocelloiOS Release \
    'generic/platform=iOS'
  local dev; dev="$(resolve_device)"
  local producer="scripts/ios_device.sh build"
  if [[ -n "$IOS_FLOOR_PROBE" ]]; then
    (( optimized_build && diagnostics_build )) || die "hardware experiments require optimized device diagnostics"
    producer+=" --floor-probe $IOS_FLOOR_PROBE"
  fi
  (( diagnostics_build == 0 )) || producer+=" --device-diagnostics"
  local swift_optimization="-Onone" optimization_label="Onone" compilation_mode="incremental"
  if (( optimized_build )); then
    producer+=" --optimized"
    swift_optimization="-O"
    optimization_label="O"
    compilation_mode="wholemodule"
  fi
  note "building $SCHEME ($CONFIG, $swift_optimization $compilation_mode) for $(redact_device_id "$dev") (team $team)"
  mkdir -p "$DERIVED"
  local log="$DERIVED/device-build.log"

  local mode="auto"
  [[ "${QVOICE_IOS_MANUAL_SIGN:-}" == "1" ]] && mode="manual"

  qvoice_path_map_settings "$ROOT_DIR"

  _run_device_build() {
    build_sign_args "$1" "$team"
    local -a command=(
      xcb_run
      -project "$PROJECT" -scheme "$SCHEME" -configuration "$CONFIG"
      -destination "id=$dev" -derivedDataPath "$DERIVED"
      -clonedSourcePackagesDirPath "$QVOICE_XCODE_SOURCE_PACKAGES"
      -disableAutomaticPackageResolution
      -onlyUsePackageVersionsFromResolvedFile
      "${SIGN_ARGS[@]}"
      # Every lane on this local route is driven by the device-diagnostics
      # harness, whose request detection compiles only under this condition
      # (PA-03); distribution archives never set it.
      QVOICE_DEVICE_DIAGNOSTICS_SWIFT_FLAG=-DQVOICE_DEVICE_DIAGNOSTICS
    )
    if [[ "$IOS_FLOOR_PROBE" == iphone15 ]]; then
      command+=(
        "QVOICE_IOS_APP_INFO_PLIST=$QVOICE_SCRATCH_TRANSIENT/iphone15-probe/Info.plist"
        QVOICE_IOS_PROBE_SWIFT_FLAG=-DVOCELLO_IPHONE15_PROBE
      )
    fi
    if (( diagnostics_build )); then
      command+=(
        QVOICE_INTERNAL_DIAGNOSTICS_SWIFT_FLAG=-DVOCELLO_INTERNAL_DIAGNOSTICS
      )
    fi
    command+=(
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES
      # Target owned Swift compilation settings (project.yml P2-1), never global
      # SWIFT_OPTIMIZATION_LEVEL, so SwiftPM packages (MLX, GRDB, VocelloQwen3Core)
      # stay compiled at -O wholemodule across dev and measured device lanes.
      QVOICE_OWNED_SWIFT_OPTIMIZATION="$swift_optimization"
      QVOICE_OWNED_SWIFT_COMPILATION_MODE="$compilation_mode"
    )
    if (( optimized_build == 0 )); then
      command+=(QVOICE_OWNED_GCC_OPTIMIZATION=0)
    fi
    command+=(
      ${QVOICE_PATH_MAP_SETTINGS[@]+"${QVOICE_PATH_MAP_SETTINGS[@]}"}
      build
    )
    set +e
    "${command[@]}" 2>&1 | tee "$log"
    local st=${PIPESTATUS[0]}; set -e
    if [[ -n "${QVOICE_IOS_BUILD_LOG_MIRROR:-}" ]]; then
      cp "$log" "$QVOICE_IOS_BUILD_LOG_MIRROR" 2>/dev/null || true
    fi
    return $st
  }

  if _run_device_build "$mode"; then
    :
  elif [[ "$mode" == auto ]] \
       && grep -qiE "No Account for Team|requires a development team|No profiles for|No signing certificate|Provisioning profile" "$log"; then
    warn "automatic signing failed (Apple ID likely not signed into Xcode) — retrying offline with the installed development profile"
    _run_device_build manual || die "manual-signing build also failed (see $log)"
  else
    die "device build failed (see $log)"
  fi

  [[ -d "$APP_PATH" ]] || die "build finished but $APP_PATH is missing"
  # The receipt names the app executable and its digest so publication can
  # bind toolchain.optimization to the installed binary.
  write_build_provenance "$DERIVED/last-build.json" \
    "$producer" "$SCHEME" "$CONFIG" "id=$dev" arm64 \
    "$optimization_label" "$mode" "$DERIVED" "$QVOICE_XCODE_SOURCE_PACKAGES" \
    "$APP_PATH/Vocello"

  # Preserve this build's dSYM so `crashes` can symbolicate MetricKit/.ips payloads.
  local dsym_src="$DERIVED/Build/Products/Release-iphoneos/Vocello.app.dSYM"
  if [[ -d "$dsym_src" ]]; then
    local dsym_dst="$QVOICE_SYMBOLS_IOS/Vocello.app.dSYM"
    preserve_ios_dsym "$dsym_src" "$dsym_dst" "$APP_PATH/Vocello"
    /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PATH/Info.plist" \
      > "$(dirname "$dsym_dst")/build-version.txt" 2>/dev/null || true
    write_build_provenance "$QVOICE_SYMBOLS_IOS/last-build.json" \
      "$producer" "$SCHEME" "$CONFIG" "id=$dev" arm64 \
      "$optimization_label" "$mode" "$DERIVED" "$QVOICE_XCODE_SOURCE_PACKAGES"
    note "preserved dSYM → $dsym_dst (for crash symbolication)"
  else
    warn "no dSYM produced — crash symbolication won't be available for this build"
  fi

  note "built $APP_PATH"
  warn_if_storage_bloated
}

cmd_install() {
  [[ -d "$APP_PATH" ]] || die "no built app at $APP_PATH (run: $0 build)"
  local dev; dev="$(resolve_device)"
  local -a install_args=(check-install --app "$APP_PATH")
  if [[ -n "$IOS_FLOOR_PROBE" ]]; then
    [[ "$dev" == "${QVOICE_IOS_DEVICE_ID:-}" ]] || die "the designated iPhone changed before installation"
    install_args+=(--probe "$IOS_FLOOR_PROBE")
  fi
  python3 "$ROOT_DIR/scripts/ios_device_eligibility.py" "${install_args[@]}" \
    || die "refusing installation of a mismatched device build"
  note "installing on $(redact_device_id "$dev")"
  xcrun devicectl device install app --device "$dev" "$APP_PATH"
}

speech_asset_env_json() {
  local run_id="$1" locales="$2"
  QV_RUNID="$run_id" QV_LOCALES="$locales" python3 -c '
import json, os
print(json.dumps({
    "QWENVOICE_DEBUG": "1",
    "QVOICE_IOS_DEVICE_RUN_ID": os.environ["QV_RUNID"],
    "QVOICE_IOS_SPEECH_ASSET_LOCALES": os.environ["QV_LOCALES"],
}))'
}

pull_speech_asset_run() {
  local dev="$1" run_id="$2" destination="$3"
  rm -rf "$destination"
  mkdir -p "$destination"
  xcrun devicectl device copy from --device "$dev" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source "Library/Caches/Vocello/diagnostics/$run_id" \
    --destination "$destination" >/dev/null 2>&1
}

# Headless benchmark clone-fixture enrollment: the wipe-recovery route, with no UI and a
# hash-pinned reference, beside the genuine Files-import lane
# (`scripts/ui_test.sh ios enroll-clone-fixture`). Stages the exact reference WAV plus the
# mandatory transcript sidecar into the app's Documents, launches the app with
# QVOICE_IOS_DEVICE_ENROLL_VOICE_NAME, polls the enrollment sentinel, and reports the
# artifact identity. The runner deletes the staged inputs after a clean enrollment.
enroll_voice_env_json() {
  local run_id="$1" name="$2"
  QV_RUNID="$run_id" QV_NAME="$name" python3 -c '
import json, os
print(json.dumps({
    "QWENVOICE_DEBUG": "1",
    "QVOICE_IOS_DEVICE_RUN_ID": os.environ["QV_RUNID"],
    "QVOICE_IOS_DEVICE_ENROLL_VOICE_NAME": os.environ["QV_NAME"],
}))'
}

cmd_enroll_clone_fixture() {
  local wav="" transcript="" name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --wav) wav="${2:?--wav requires a path}"; shift 2 ;;
      --wav=*) wav="${1#*=}"; shift ;;
      --transcript) transcript="${2:?--transcript requires a path}"; shift 2 ;;
      --transcript=*) transcript="${1#*=}"; shift ;;
      --name) name="${2:?--name requires a value}"; shift 2 ;;
      --name=*) name="${1#*=}"; shift ;;
      *) die "unknown flag: $1" ;;
    esac
  done
  [[ -n "$wav" && -f "$wav" ]] || die "enroll-clone-fixture requires --wav <existing .wav>"
  [[ -n "$transcript" && -f "$transcript" ]] \
    || die "enroll-clone-fixture requires --transcript <existing .txt> (transcript-backed identity is mandatory)"
  [[ -n "$name" ]] || name="$(basename "$wav" .wav)"

  local run_id
  run_id="ios-enroll-voice-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_DIAGNOSTICS/ios/enroll-voice/$run_id"
  local pulled="$artifacts/pulled"
  local timeout="${QVOICE_IOS_ENROLL_TIMEOUT:-600}"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || die "QVOICE_IOS_ENROLL_TIMEOUT must be a positive integer"

  note "building and installing the exact Vocello app for fixture enrollment"
  cmd_build
  cmd_install >/dev/null

  local dev
  dev="$(resolve_device)"
  note "staging $name.wav + $name.txt into the app's Documents"
  xcrun devicectl device copy to --device "$dev" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source "$wav" --destination "Documents/$name.wav" >/dev/null
  xcrun devicectl device copy to --device "$dev" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source "$transcript" --destination "Documents/$name.txt" >/dev/null

  local env_json
  env_json="$(enroll_voice_env_json "$run_id" "$name")"
  note "enrolling '$name' through the headless diagnostics runner (runID=$run_id)"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" "$BUNDLE_ID" >/dev/null

  local waited=0 sentinel=""
  while (( waited < timeout )); do
    sleep 5
    waited=$((waited + 5))
    if pull_speech_asset_run "$dev" "$run_id" "$pulled"; then
      sentinel="$(find "$pulled" -type f -name enroll-voice-done.json 2>/dev/null | head -1)"
      [[ -z "$sentinel" ]] || break
    fi
    local state verdict
    state="$(probe_device_state 2>/dev/null || true)"
    verdict="${state%%|*}"
    [[ "$verdict" != "DEVICE_UNREACHABLE" ]] \
      || die "fixture enrollment stopped at ${waited}s: $(device_state_advice "$verdict")"
  done
  [[ -n "$sentinel" && -f "$sentinel" ]] \
    || die "no enrollment completion evidence after ${timeout}s (runID=$run_id)"

  python3 - "$sentinel" <<'PY' || { report_clone_consent_advice "$sentinel" failureReason; exit 1; }
import json, sys
record = json.load(open(sys.argv[1]))
status = record.get("status")
print(f"enrollment status: {status}")
for key in ("requestedName", "voiceID", "stagedAudioSHA256", "stagedTranscriptSHA256",
            "qualityWarnings", "stagedInputsDeleted", "failureReason", "failureDescription"):
    value = record.get(key)
    if value is not None:
        print(f"  {key}: {value}")
if status != "pass":
    raise SystemExit(1)
PY

  note "enrollment evidence → $sentinel"
}

# Explicit, non-generation Speech bootstrap for the physical iPhone. AssetInventory's combined
# request installs only the four language-output locales and automatically manages this app's
# reservations. The result is local diagnostic evidence, never benchmark history.
cmd_speech_assets() {
  [[ $# -eq 0 ]] || die "speech-assets accepts no arguments"
  local locales="de_DE,es_419,ja_JP,zh_CN"
  local run_id
  run_id="ios-speech-assets-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_DIAGNOSTICS/ios/speech-assets/$run_id"
  local pulled="$artifacts/pulled"
  local timeout="${QVOICE_IOS_SPEECH_ASSET_TIMEOUT:-1800}"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_IOS_SPEECH_ASSET_TIMEOUT must be a positive integer"

  note "building and installing the exact Vocello app for Speech asset bootstrap"
  cmd_build
  cmd_install >/dev/null

  local dev env_json
  dev="$(resolve_device)"
  env_json="$(speech_asset_env_json "$run_id" "$locales")"
  note "requesting DictationTranscriber assets for $locales (runID=$run_id)"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" "$BUNDLE_ID" >/dev/null

  local waited=0 sentinel=""
  while (( waited < timeout )); do
    sleep 10
    waited=$((waited + 10))
    if pull_speech_asset_run "$dev" "$run_id" "$pulled"; then
      sentinel="$(find "$pulled" -type f -name speech-assets-done.json 2>/dev/null | head -1)"
      [[ -z "$sentinel" ]] || break
    fi
    local state verdict
    state="$(probe_device_state 2>/dev/null || true)"
    verdict="${state%%|*}"
    [[ "$verdict" != "DEVICE_UNREACHABLE" ]] \
      || die "Speech asset bootstrap stopped at ${waited}s: $(device_state_advice "$verdict")"
    if (( waited % 30 == 0 )); then
      note "…Speech assets still resolving/downloading (${waited}s, runID=$run_id)"
    fi
  done
  [[ -n "$sentinel" && -f "$sentinel" ]] \
    || die "no Speech asset completion evidence after ${timeout}s (runID=$run_id)"

  python3 "$ROOT_DIR/scripts/check_ios_speech_assets.py" "$sentinel" --run-id "$run_id"

  note "Speech asset evidence → $sentinel"
}

device_diagnostics_env_json() {
  local spec="$1" run_id="$2"
  QV_SPEC="$spec" QV_RUNID="$run_id" QV_KNOBS="$ROOT_DIR/config/runtime-debug-knobs.json" python3 -c '
import json, os
env = {
    "QWENVOICE_DEBUG": "1",
    "QVOICE_IOS_DEVICE_RUN_ID": os.environ["QV_RUNID"],
    "QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC": os.environ["QV_SPEC"],
}
# BKL-70: only what the app can read crosses to the phone. The registry names
# every key production Swift reads, tuning and run identity alike, and
# scripts/runtime_security_contract.py holds it equal to them, so the host
# build-output paths (scripts/lib/build_paths.sh), its worker session and its
# own timeouts stay on the Mac, and RuntimeDebugGate, which lists every QVOICE_
# and QWENVOICE_ key it is given, names none of them. An unreadable registry
# fails the launch rather than dropping a tuning key.
with open(os.environ["QV_KNOBS"], encoding="utf-8") as handle:
    registered = {key for group in json.load(handle)["groups"] for key in group["keys"]}
# VocelloQwen3Core load-time overrides are compiled out on iOS (Guideline 2.5.19),
# so never forward dead macOS-only package knobs to the phone.
macos_only_package_keys = {
    "QVOICE_TALKER_KV_QUANT",
    "QWENVOICE_TOKENIZER_RESIDENCY",
    "QWENVOICE_ENCODER_ROTARY",
    "QWENVOICE_REFERENCE_PADDING",
    "QWENVOICE_DECODER_WINDOW",
    "QWENVOICE_CLONE_DECODER_HISTORY",
    "QWENVOICE_CODE_PREDICTOR_BITS",
    "QWENVOICE_MIXED_PRECISION",
    "QWENVOICE_ICL_TARGET_SPACE",
    "QWENVOICE_REFERENCE_EDGES",
    "QWENVOICE_NEURAL_ACCELERATORS",
}
registered -= macos_only_package_keys
# MLX reads these three itself, before the app code runs: the command-buffer
# limits (performance-guide.md, 12.1) and the float32 mode.
mlx_keys = ("MLX_MAX_OPS_PER_BUFFER", "MLX_MAX_MB_PER_BUFFER", "MLX_ENABLE_TF32")
for key, value in os.environ.items():
    if (key in registered or key in mlx_keys) and key not in env:
        env[key] = value
print(json.dumps(env))'
}

# report_clone_consent_advice JSON_FILE KEY
# PA-17: the app refuses clone generation and saved-voice enrollment until the phone's
# visible voice-cloning consent is recorded, and the headless runner names that with the
# reason `clone-consent-not-recorded`. Turn it into the one-time fix instead of a bare code.
report_clone_consent_advice() {
  local reason
  reason="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]) or "")' \
    "$1" "$2" 2>/dev/null || true)"
  [[ "$reason" == "clone-consent-not-recorded" ]] || return 0
  warn "voice-cloning consent is not recorded on the phone. Open Vocello → Settings → Privacy and turn on \"I own or have permission to clone the voices I use\" (or run a UI lane that calls ensureCloneConsentEnabled(), e.g. scripts/ui_test.sh ios enroll-clone-fixture), then rerun this command."
}

require_diagnostic_clone_voice() {
  local spec="$1"
  if [[ "$spec" == clone:* && -z "${QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID:-}" ]]; then
    die "clone diagnostics require --voice-id <exact-prepared-saved-voice-id>"
  fi
}

# A completed generation is not publishable when the app lost foreground ownership
# or CallKit observed an interruption. Keep this check in the runner script as a
# defense for sentinels produced by older installed builds that reported status=ok.

# launch [spec]: with a spec, set the non-UI diagnostics + telemetry env; otherwise, a plain launch.
# Optional QVOICE_LAUNCH_RUN_ID overrides the per-launch diagnostics run id (lang-bench).
cmd_launch() {
  local spec="${1:-}"
  local dev; dev="$(resolve_device)"
  if [[ -n "$spec" ]]; then
    require_diagnostic_clone_voice "$spec"
    local run_id="${QVOICE_LAUNCH_RUN_ID:-ios-$(date +%Y%m%d-%H%M%S)}"
    note "launching device diagnostics, runID=$run_id"
    local env_json
    # Benchmark A/B passthrough: any caller-set tuning key that
    # config/runtime-debug-knobs.json registers (e.g. QWENVOICE_STREAMING_PREVIEW_DATA=off,
    # QWENVOICE_FORCE_MEMORY_CLASS) is forwarded into the launched app's env so
    # on-device benches are reproducible; no other host variable is.
    env_json="$(device_diagnostics_env_json "$spec" "$run_id")"
    # DEVICE_LAUNCH_JSON (a plain, never-exported shell variable, so the
    # QVOICE_* passthrough above cannot forward a host path into the app): where
    # a waiting caller wants the launch response, so it can read the exact PID
    # and stop early if that process vanishes.
    local -a launch_output=()
    [[ -z "${DEVICE_LAUNCH_JSON:-}" ]] || launch_output=(--json-output "$DEVICE_LAUNCH_JSON")
    xcrun devicectl device process launch --device "$dev" \
      --terminate-existing -e "$env_json" ${launch_output[@]+"${launch_output[@]}"} "$BUNDLE_ID" >&2
    printf '%s\n' "$run_id"   # stdout: ONLY the runID (consumed by bench)
  else
    note "launching $BUNDLE_ID"
    xcrun devicectl device process launch --device "$dev" --terminate-existing "$BUNDLE_ID"
  fi
}

# console [spec]: launch ATTACHED with the device-diagnostics env and stream
# the app's stdout live. Blocks until the app exits / Ctrl-C.
# Best for diagnosing a failed bench — you watch exactly where the runner gets.
cmd_console() {
  local spec="custom:speed:Console device diagnostic."
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --voice-id) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${2:-}"; shift 2 ;;
      --voice-id=*) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${1#*=}"; shift ;;
      *) spec="$1"; shift ;;
    esac
  done
  [[ "$spec" == *:* ]] || spec="custom:speed:$spec"
  require_diagnostic_clone_voice "$spec"
  local dev; dev="$(resolve_device)"
  local run_id
  run_id="ios-console-$(date +%Y%m%d-%H%M%S)"
  note "attached launch, runID=$run_id — Ctrl-C to detach"
  local env_json
  env_json="$(device_diagnostics_env_json "$spec" "$run_id")"
  xcrun devicectl device process launch --device "$dev" --console --terminate-existing \
    -e "$env_json" "$BUNDLE_ID"
}

# pull [dest]: copy the diagnostics mirror to the governed diagnostics artifact root.
# IMPORTANT: devicectl `copy from` can read the app's OWN data container
# (appDataContainer) but NOT the App-Group container — any App-Group source fails with
# a bogus "File paths cannot contain '..'". IOSDeviceDiagnosticsRunner mirrors the sentinel +
# engine telemetry to Library/Caches/Vocello/diagnostics in the app container, and we
# pull from there. devicectl copies the SOURCE DIR'S CONTENTS into dest.
#
# pull DEST --subtree NAME... [--optional-subtree NAME...]: copy only those
# diagnostics subtrees (audit #21: the UI benchmark reads engine/, app/ and its
# run's own directory, not the whole growing tree). A missing optional subtree
# is skipped; a missing required one fails the pull.
cmd_pull() {
  local dest="${1:-$QVOICE_ARTIFACTS_DIAGNOSTICS/ios/device-diagnostics}"
  [[ $# -gt 0 ]] && shift
  local -a required=() optional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --subtree) required+=("${2:?--subtree requires a name}"); shift 2 ;;
      --optional-subtree) optional+=("${2:?--optional-subtree requires a name}"); shift 2 ;;
      *) die "unknown pull option: $1" ;;
    esac
  done
  local dev; dev="$(resolve_device)"
  mkdir -p "$dest"
  if [[ ${#required[@]} -gt 0 || ${#optional[@]} -gt 0 ]]; then
    local subtree
    for subtree in ${required[@]+"${required[@]}"} ${optional[@]+"${optional[@]}"}; do
      [[ "$subtree" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,191}$ ]] \
        || die "diagnostics subtree name is not safe for a device-container path: $subtree"
    done
    note "pulling diagnostics subtrees from app container → $dest"
    for subtree in ${required[@]+"${required[@]}"}; do
      mkdir -p "$dest/$subtree"
      xcrun devicectl device copy from --device "$dev" \
        --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
        --source "Library/Caches/Vocello/diagnostics/$subtree" --destination "$dest/$subtree" 1>&2 \
        || die "could not pull diagnostics/$subtree (has a diagnostic run happened on THIS installed build?)"
    done
    for subtree in ${optional[@]+"${optional[@]}"}; do
      mkdir -p "$dest/$subtree"
      xcrun devicectl device copy from --device "$dev" \
        --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
        --source "Library/Caches/Vocello/diagnostics/$subtree" --destination "$dest/$subtree" 1>&2 \
        || { rm -rf "${dest:?}/$subtree"; note "diagnostics/$subtree is absent; skipped"; }
    done
    printf '%s\n' "$dest"
    return 0
  fi
  note "pulling diagnostics from app container → $dest"
  # 1>&2: keep devicectl chatter off this function's stdout (reserved for the path).
  xcrun devicectl device copy from --device "$dev" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source "Library/Caches/Vocello/diagnostics" --destination "$dest" 1>&2 \
    || die "could not pull diagnostics (has a diagnostic run happened on THIS installed build?)"
  printf '%s\n' "$dest"
}

# probe_device_sentinel RUN_ID DEST
# Copies only `diagnostics/<RUN_ID>/device-diagnostics-done.json` from the app
# container. Polling with a full container copy every ten seconds competed with
# the generation it was measuring; the sentinel is a few hundred bytes, and the
# complete tree is pulled once after it appears.
probe_device_sentinel() {
  probe_device_run_file "$1" "$2" device-diagnostics-done.json "${3:-}"
}

# probe_device_run_file RUN_ID DEST NAME [DEVICE]
# Copies only the one small marker `diagnostics/<RUN_ID>/<NAME>` to
# DEST/RUN_ID/NAME. Every wait polls its markers this way and pulls the
# complete run tree once, at the end (audit #45, #56).
probe_device_run_file() {
  local run_id="$1" dest="$2" name="$3" dev="${4:-}"
  [[ "$run_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,191}$ ]] \
    || die "diagnostic run ID is not safe for a device-container path"
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] \
    || die "device marker name is not safe for a device-container path"
  [[ -n "$dev" ]] || dev="$(resolve_device)"
  local run_destination="$dest/$run_id"
  mkdir -p "$run_destination"
  xcrun devicectl device copy from --device "$dev" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source "Library/Caches/Vocello/diagnostics/$run_id/$name" \
    --destination "$run_destination/$name" --timeout 30 --quiet \
    >/dev/null 2>&1
}

# device_poll_step PROBES [PREDICTED]
# Seconds until the next marker probe, given how many probes the wait has made
# (audit #87). Without a prediction every probe follows the legacy 10 s timer.
# With one, the first probe lands at the predicted end of the take, so no probe
# competes with most of the generation, and later probes follow every
# QVOICE_IOS_POLL_INTERVAL_SECONDS (default 3), so a finished take is seen
# within seconds instead of up to 10. PREDICTED 0 probes at once (the take
# already ended). Both values are provisional: a measured lane tunes them.
device_poll_step() {
  local probes="$1" predicted="${2:-}"
  local interval="${QVOICE_IOS_POLL_INTERVAL_SECONDS:-3}"
  [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=3
  if [[ ! "$predicted" =~ ^[0-9]+$ ]]; then
    printf '10\n'
  elif (( probes == 0 )); then
    printf '%s\n' "$predicted"
  else
    printf '%s\n' "$interval"
  fi
}

# predicted_take_seconds SHORTEST_WAIT
# A back-to-back lane's prediction for its next take: four fifths of the
# shortest wait it has seen, so a take is never first probed later than the
# fastest take so far would end. Empty (no prediction) before any take ended.
predicted_take_seconds() {
  local shortest="${1:-}"
  [[ "$shortest" =~ ^[1-9][0-9]*$ ]] || return 0
  printf '%s\n' $(( shortest * 4 / 5 ))
}

# wait_device_diagnostics_sentinel RUN_ID TIMEOUT DEST [DEVICE PID [PREDICTED]]
# Polls the sentinel only until device-diagnostics-done.json exists for RUN_ID,
# then pulls the complete run once. Given the launched process's exact PID, a
# process that exits without writing the sentinel stops the wait with 27.
# PREDICTED (seconds) sets the poll cadence (device_poll_step).
# Returns 0 and prints the sentinel path on success; dies on timeout/interference.
wait_device_diagnostics_sentinel() {
  local run_id="$1" timeout="${2:-300}" dest="$3" dev="${4:-}" target_pid="${5:-}"
  local predicted="${6:-}"
  local waited=0 sentinel="" exited=0 wait_started=$SECONDS step probes=0
  while (( waited < timeout )); do
    if (( exited == 0 )); then
      # Count probes, not seconds: a first step of 0 (PREDICTED 0) must not
      # keep every later step at 0.
      step="$(device_poll_step "$probes" "$predicted")"
      probes=$((probes + 1))
      sleep "$step"
      waited=$((waited + step))
    fi
    probe_device_sentinel "$run_id" "$dest" "$dev" || true
    # Require RUN_ID to be the sentinel's immediate parent. Profile artifacts
    # also contain RUN_ID higher in their path, so a broad */RUN_ID/* match can
    # otherwise select an unrelated historical sentinel from the pulled tree.
    sentinel="$(find "$dest" -type f -path "*/${run_id}/device-diagnostics-done.json" 2>/dev/null | head -1)"
    if [[ -n "$sentinel" && -f "$sentinel" ]]; then
      # Where the wall time goes (audit #87): the poll cadence quantizes the
      # sentinel, and the one full pull follows it.
      local pull_started=$SECONDS
      note "sentinel found after ${waited}s of polling, $((pull_started - wait_started))s of wall time since the wait began (runID=$run_id)"
      pull_device_diagnostics_run "$run_id" "$dest" >/dev/null 2>&1 \
        || die "sentinel appeared but the run could not be pulled (runID=$run_id)"
      note "run pulled in $((SECONDS - pull_started))s (runID=$run_id)"
      printf '%s\n' "$sentinel"
      return 0
    fi
    if (( exited == 1 )); then
      pull_device_diagnostics_run "$run_id" "$dest" >/dev/null 2>&1 || true
      warn "device-diagnostics process $target_pid exited at ${waited}s without writing its sentinel (runID=$run_id); a jetsam or crash writes none"
      return 27
    fi
    if device_process_exited "$dev" "$target_pid" "$waited"; then
      # One more probe first: a sentinel written just before exit still wins.
      exited=1
      continue
    fi
    local state verdict
    state="$(probe_device_state 2>/dev/null || true)"
    verdict="${state%%|*}"
    case "$verdict" in
      DEVICE_UNREACHABLE)
        die "run doomed at ${waited}s — $verdict: $(device_state_advice "$verdict") (${state#*|})"
        ;;
      *) ;;
    esac
    note "…still generating (${waited}s / runID=$run_id)"
  done
  die "no sentinel after ${timeout}s for runID=$run_id — Device state: $(probe_device_state 2>/dev/null || echo unknown)"
}

# run_diagnostics_dir DEST SENTINEL
# The directory whose engine/generations.jsonl a lane reads. The pulled mirror holds every
# run's subtree (smoke, benchmark and diagnostics runs mirror there too), so a lane reads the
# rows beside its own sentinel, and falls back to the whole mirror only when there are none;
# the first generations.jsonl a search returns can be another run's (CONV-21).
run_diagnostics_dir() {
  local dest="$1" own
  own="$(dirname "$2")"
  if [[ -f "$own/engine/generations.jsonl" ]]; then
    printf '%s\n' "$own"
  else
    printf '%s\n' "$dest"
  fi
}

# wait_memory_qualification_sentinel RUN_ID TIMEOUT DEST [DEVICE PID]
# Same bounded physical-device polling contract as the single-take helper. The PASS result
# remains the only publishable barrier; a separate failure marker stops the wait promptly.
# Each poll copies only the two small markers, never the growing tree (audit #45); the
# complete tree (the run, the global engine telemetry and the samples mirror) is pulled
# once at the end. Given the exact launch PID, a process that exits without either
# marker (a jetsam or crash writes neither) stops the wait with 27 instead of 900 s.
wait_memory_qualification_sentinel() {
  local run_id="$1" timeout="${2:-900}" dest="$3" dev="${4:-}" target_pid="${5:-}"
  local waited=0 sentinel="" failure="" exited=0
  while (( waited < timeout )); do
    if (( exited == 0 )); then
      sleep 10
      waited=$((waited + 10))
    fi
    probe_device_run_file "$run_id" "$dest" memory-qualification-failure.json "$dev" || true
    probe_device_run_file "$run_id" "$dest" memory-qualification-result.json "$dev" || true
    failure="$(find "$dest" -type f -path "*/${run_id}/memory-qualification-failure.json" 2>/dev/null | head -1)"
    if [[ -n "$failure" && -f "$failure" ]]; then
      cmd_pull "$dest" >/dev/null 2>&1 || true
      if python3 - "$failure" "$run_id" <<'PY' >&2
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
expected_run_id = sys.argv[2]
if path.stat().st_size > 4096:
    raise SystemExit(1)
record = json.loads(path.read_text(encoding="utf-8"))
allowed = set((
    "schemaVersion", "status", "runID", "policyID", "failedAt", "failureCode",
    "completedTakeCount", "expectedTakeCount", "failedTakeIndex", "failedCell",
))
if set(record) - allowed:
    raise SystemExit(2)
if record.get("schemaVersion") != 1 or record.get("status") != "failed":
    raise SystemExit(3)
if record.get("runID") != expected_run_id:
    raise SystemExit(4)
print(
    "memory qualification failed "
    f"code={record.get('failureCode', 'unknown')} "
    f"completed={record.get('completedTakeCount', '?')}/{record.get('expectedTakeCount', '?')}"
)
PY
      then
        :
      else
        warn "memory qualification produced an invalid bounded failure marker: $failure"
      fi
      report_clone_consent_advice "$failure" failureCode
      return 22
    fi
    sentinel="$(find "$dest" -type f -path "*/${run_id}/memory-qualification-result.json" 2>/dev/null | head -1)"
    if [[ -n "$sentinel" && -f "$sentinel" ]]; then
      note "memory qualification sentinel found after ${waited}s (runID=$run_id)"
      cmd_pull "$dest" >/dev/null 2>&1 \
        || die "memory qualification sentinel appeared but the diagnostics tree could not be pulled (runID=$run_id)"
      printf '%s\n' "$sentinel"
      return 0
    fi
    if (( exited == 1 )); then
      cmd_pull "$dest" >/dev/null 2>&1 || true
      warn "memory qualification process $target_pid exited at ${waited}s without a terminal marker (runID=$run_id); a jetsam or crash writes neither"
      return 27
    fi
    if device_process_exited "$dev" "$target_pid" "$waited"; then
      # One more probe first: a marker written just before exit still wins.
      exited=1
      continue
    fi
    local state verdict
    state="$(probe_device_state 2>/dev/null || true)"
    verdict="${state%%|*}"
    [[ "$verdict" != "DEVICE_UNREACHABLE" ]] \
      || die "memory qualification doomed at ${waited}s: $(device_state_advice "$verdict")"
    note "…memory qualification still running (${waited}s / runID=$run_id)"
  done
  die "no memory-qualification-result.json after ${timeout}s for runID=$run_id"
}

# wait_clone_conditioning_sentinel RUN_ID TIMEOUT DEST [DEVICE PID]
# Poll for the two-take PASS record. A bounded allowlisted failure marker stops the
# wait promptly but can never be mistaken for acceptance evidence. Each poll copies
# only the two markers (audit #45); the caller pulls the complete tree once after
# the wait. Given the exact launch PID, a process that exits without either marker
# stops the wait with 27.
wait_clone_conditioning_sentinel() {
  local run_id="$1" timeout="${2:-900}" dest="$3" dev="${4:-}" target_pid="${5:-}"
  local waited=0 sentinel="" failure="" exited=0
  while (( waited < timeout )); do
    if (( exited == 0 )); then
      sleep 10
      waited=$((waited + 10))
    fi
    probe_device_run_file "$run_id" "$dest" clone-conditioning-failure.json "$dev" || true
    probe_device_run_file "$run_id" "$dest" clone-conditioning-result.json "$dev" || true
    failure="$(find "$dest" -type f -path "*/${run_id}/clone-conditioning-failure.json" 2>/dev/null | head -1)"
    if [[ -n "$failure" && -f "$failure" ]]; then
      cmd_pull "$dest" >/dev/null 2>&1 || true
      python3 - "$failure" "$run_id" <<'PY' >&2 || true
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
record = json.loads(path.read_text(encoding="utf-8"))
allowed = {
    "schemaVersion", "status", "runID", "failedAt", "failureCode",
    "completedTakeCount", "expectedTakeCount", "failedTakeIndex",
}
if path.stat().st_size > 4096 or set(record) - allowed:
    raise SystemExit(1)
if record.get("schemaVersion") != 1 or record.get("status") != "failed":
    raise SystemExit(2)
if record.get("runID") != sys.argv[2]:
    raise SystemExit(3)
print(
    "clone-conditioning acceptance failed "
    f"code={record.get('failureCode', 'unknown')} "
    f"completed={record.get('completedTakeCount', '?')}/2"
)
PY
      report_clone_consent_advice "$failure" failureCode
      return 22
    fi
    sentinel="$(find "$dest" -type f -path "*/${run_id}/clone-conditioning-result.json" 2>/dev/null | head -1)"
    if [[ -n "$sentinel" && -f "$sentinel" ]]; then
      note "clone-conditioning sentinel found after ${waited}s (runID=$run_id)"
      printf '%s\n' "$sentinel"
      return 0
    fi
    if (( exited == 1 )); then
      cmd_pull "$dest" >/dev/null 2>&1 || true
      warn "clone-conditioning process $target_pid exited at ${waited}s without a terminal marker (runID=$run_id); a jetsam or crash writes neither"
      return 27
    fi
    if device_process_exited "$dev" "$target_pid" "$waited"; then
      # One more probe first: a marker written just before exit still wins.
      exited=1
      continue
    fi
    local state verdict
    state="$(probe_device_state 2>/dev/null || true)"
    verdict="${state%%|*}"
    [[ "$verdict" != "DEVICE_UNREACHABLE" ]] \
      || die "clone-conditioning acceptance doomed at ${waited}s: $(device_state_advice "$verdict")"
    note "…clone-conditioning acceptance still running (${waited}s / runID=$run_id)"
  done
  die "no clone-conditioning-result.json after ${timeout}s for runID=$run_id"
}

# Poll the terminal record written last by IOSStartupReliabilityRunner. A typed
# harness-failure marker stops the poll, but never substitutes for a represented
# per-take result.
pull_device_diagnostics_run() {
  local run_id="$1" destination="$2"
  [[ "$run_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,191}$ ]] \
    || die "diagnostic run ID is not safe for a device-container path"
  local dev; dev="$(resolve_device)"
  local run_destination="$destination/$run_id"
  mkdir -p "$run_destination"
  xcrun devicectl device copy from --device "$dev" \
    --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source "Library/Caches/Vocello/diagnostics/$run_id" \
    --destination "$run_destination" --timeout 60 --quiet
}

pull_startup_reliability_run() {
  pull_device_diagnostics_run "$@"
}

# After host validation succeeds, relaunch the diagnostics build with a
# narrowly registered cleanup request. The app removes the collected run and
# generation-scoped WAV/codec artifacts from both containers, then writes a
# small privacy-safe acknowledgement outside the removed run directory.
cleanup_startup_reliability_device_evidence() {
  local run_id="$1" dev="$2" artifacts="$3"
  local env_json launch_json="$artifacts/cleanup-launch.json" cleanup_pid=""
  local cleanup_pull="$artifacts/cleanup-pull"
  env_json="$(python3 -c '
import json, sys
run_id = sys.argv[1]
print(json.dumps({
    "QWENVOICE_DEBUG": "1",
    "QWENVOICE_NATIVE_TELEMETRY_MODE": "verbose",
    "QVOICE_IOS_DEVICE_RUN_ID": run_id,
    "QVOICE_IOS_DEVICE_DELIVERY_RELIABILITY_CLEANUP_RUN_ID": run_id,
}, sort_keys=True))
' "$run_id")"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" --json-output "$launch_json" "$BUNDLE_ID" \
    >"$artifacts/cleanup-launch.log" 2>&1 || return 1
  cleanup_pid="$(read_devicectl_launch_pid "$launch_json")" || return 1
  rm -f "$launch_json"
  [[ "$cleanup_pid" =~ ^[0-9]+$ ]] || return 1
  mkdir -p "$cleanup_pull"
  local waited=0 marker="$cleanup_pull/${run_id}.json"
  while (( waited < 30 )); do
    sleep 1
    waited=$((waited + 1))
    xcrun devicectl device copy from --device "$dev" \
      --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
      --source "Library/Caches/Vocello/diagnostics/cleanup/${run_id}.json" \
      --destination "$marker" --timeout 15 --quiet >/dev/null 2>&1 || true
    [[ -f "$marker" ]] || continue
    python3 - "$marker" "$run_id" <<'PY' || return 1
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
expected = {"schemaVersion": 1, "status": "collected_evidence_removed", "runID": sys.argv[2]}
raise SystemExit(0 if value == expected else 1)
PY
    cp "$marker" "$artifacts/device-evidence-cleanup.json"
    xcrun devicectl device process terminate --device "$dev" \
      --pid "$cleanup_pid" --quiet >/dev/null 2>&1 || true
    rm -rf "$cleanup_pull"
    return 0
  done
  xcrun devicectl device process terminate --device "$dev" \
    --pid "$cleanup_pid" --quiet >/dev/null 2>&1 || true
  return 1
}

# Query only the exact CoreDevice PID returned by the launch response. An empty
# successful result means that process has exited; a failed query is unknown and
# must not be mistaken for process death. The temporary inventory is never retained
# because it can contain host/device tool metadata unrelated to the governed run.
# Returns 0 alive, 1 exited, 2 unknown.
startup_reliability_process_is_alive() {
  device_process_is_alive "$@"
}

device_process_is_alive() {
  local dev="$1" target_pid="$2" inventory
  [[ "$target_pid" =~ ^[0-9]+$ ]] || return 2
  inventory="$(mktemp)"
  if ! xcrun devicectl device info processes --device "$dev" \
      --filter "processIdentifier == $target_pid" \
      --json-output "$inventory" --quiet --timeout 15 >/dev/null 2>&1; then
    rm -f "$inventory"
    return 2
  fi
  local status=0
  python3 - "$inventory" "$target_pid" <<'PY' || status=$?
import json
import sys

try:
    payload = json.load(open(sys.argv[1], encoding="utf-8"))
    target = int(sys.argv[2])
    rows = (payload.get("result") or {}).get("runningProcesses") or []
except (OSError, TypeError, ValueError, json.JSONDecodeError):
    raise SystemExit(2)
raise SystemExit(0 if any(row.get("processIdentifier") == target for row in rows) else 1)
PY
  rm -f "$inventory"
  return "$status"
}

# device_process_exited DEVICE PID WAITED
# True only when CoreDevice confirms the exact launched PID is gone. A caller
# without a PID, or an unanswered query, never counts as an exit.
device_process_exited() {
  local dev="$1" target_pid="$2" waited="${3:-0}"
  [[ -n "$dev" && -n "$target_pid" ]] || return 1
  local status=0
  device_process_is_alive "$dev" "$target_pid" || status=$?
  if (( status == 2 )); then
    warn "exact-process liveness was temporarily unavailable at ${waited}s (pid $target_pid)"
  fi
  (( status == 1 ))
}

wait_startup_reliability_result() {
  local run_id="$1" timeout="$2" dest="$3" dev="$4" target_pid="$5"
  local waited=0 terminal="" failure=""
  while (( waited < timeout )); do
    sleep 10
    waited=$((waited + 10))
    pull_startup_reliability_run "$run_id" "$dest" >/dev/null 2>&1 || true
    terminal="$(find "$dest" -type f -path "*/${run_id}/startup-reliability-result.json" 2>/dev/null | head -1)"
    if [[ -n "$terminal" && -f "$terminal" ]]; then
      note "startup-reliability terminal found after ${waited}s (runID=$run_id)"
      printf '%s\n' "$terminal"
      return 0
    fi
    failure="$(find "$dest" -type f -path "*/${run_id}/startup-reliability-failure.json" 2>/dev/null | head -1)"
    if [[ -n "$failure" && -f "$failure" ]]; then
      warn "startup-reliability runner emitted a typed harness failure: $failure"
      return 22
    fi
    local state verdict
    state="$(probe_device_state 2>/dev/null || true)"
    verdict="${state%%|*}"
    [[ "$verdict" != "DEVICE_UNREACHABLE" ]] \
      || { warn "startup-reliability device became unreachable at ${waited}s"; return 23; }
    local process_status=0
    if startup_reliability_process_is_alive "$dev" "$target_pid"; then
      process_status=0
    else
      process_status=$?
    fi
    if (( process_status == 1 )); then
      warn "startup-reliability process exited before terminal evidence at ${waited}s"
      return 27
    fi
    (( process_status == 0 )) \
      || warn "startup-reliability exact-process liveness was temporarily unavailable at ${waited}s"
    note "…startup reliability still running (${waited}s / runID=$run_id)"
  done
  warn "no startup-reliability-result.json after ${timeout}s for runID=$run_id"
  return 24
}

snapshot_startup_reliability_crashes() {
  local destination="$1"
  local pulled="$destination/pull"
  pull_app_crash_reports "$pulled" || return 1
  while IFS= read -r -d '' crash; do
    local hash
    hash="$(shasum -a 256 "$crash" | awk '{print $1}')"
    printf '%s\n' "$hash"
  done < <(find "$pulled" -type f -path '*/crashes/*' -print0 2>/dev/null) \
    | LC_ALL=C sort -u >"$destination/hashes.txt"
  rm -rf "$pulled"
}

# Snapshot CoreDevice's systemCrashLogs domain. Raw reports remain local and
# untracked; callers compare content hashes and sanitize only the new delta.
snapshot_startup_reliability_system_crashes() {
  local destination="$1"
  local pulled="$destination/pull"
  local dev; dev="$(resolve_device)"
  mkdir -p "$pulled"
  if ! xcrun devicectl device copy from --device "$dev" \
      --domain-type systemCrashLogs --source . --destination "$pulled" \
      --timeout 60 --quiet >"$destination/pull.log" 2>&1; then
    warn "could not collect CoreDevice systemCrashLogs snapshot"
    return 1
  fi
  while IFS= read -r -d '' crash; do
    local hash
    hash="$(shasum -a 256 "$crash" | awk '{print $1}')"
    printf '%s\t%s\n' "$hash" "$crash"
  done < <(find "$pulled" -type f -print0 2>/dev/null) \
    | LC_ALL=C sort -u >"$destination/inventory.tsv"
  cut -f1 "$destination/inventory.tsv" | LC_ALL=C sort -u >"$destination/hashes.txt"
}

collect_startup_reliability_system_crash_delta() {
  local before="$1" after="$2" destination="$3"
  mkdir -p "$destination/raw"
  comm -13 "$before/hashes.txt" "$after/hashes.txt" >"$destination/new-hashes.txt" || true
  while IFS= read -r hash; do
    [[ -n "$hash" ]] || continue
    local source
    source="$(awk -F '\t' -v target="$hash" '$1 == target {print $2; exit}' "$after/inventory.tsv")"
    [[ -n "$source" && -f "$source" ]] || continue
    cp "$source" "$destination/raw/${hash}.ips"
  done <"$destination/new-hashes.txt"
  python3 "$ROOT_DIR/scripts/ios_startup_reliability.py" sanitize-system-crashes \
    --input-dir "$destination/raw" \
    --process Vocello --process com.patricedery.vocello \
    --output "$destination/system-crash-summary.json"
}

# snapshot_device_process_exit_baseline DIR
# The systemCrashLogs hashes before a lane launches its exact process, so an
# exit without a terminal marker can be classified (audit #45). Keeps only the
# hash list; the pulled reports are removed at once. Best effort: a failed
# snapshot only means the exit stays unclassified.
snapshot_device_process_exit_baseline() {
  local destination="$1"
  if snapshot_startup_reliability_system_crashes "$destination" >/dev/null 2>&1; then
    rm -rf "$destination/pull"
  else
    rm -rf "$destination"
    warn "could not snapshot systemCrashLogs before launch; an early process exit will stay unclassified"
  fi
}

# classify_device_process_exit ARTIFACTS BASELINE_DIR
# After a lane's exact process exited without its terminal marker (27), take
# the systemCrashLogs delta since BASELINE_DIR and say what ended the process
# (audit #45): the sanitized, privacy-safe summary classifies each report of
# this app as jetsam, watchdog or crash. Raw reports stay local and untracked.
# Prints jetsam, watchdog, crash, unknown or no-report; returns 1 when no delta
# could be taken.
classify_device_process_exit() {
  local artifacts="$1" baseline="$2"
  [[ -f "$baseline/hashes.txt" ]] || return 1
  snapshot_startup_reliability_system_crashes "$artifacts/system-crashes-after" >/dev/null 2>&1 \
    || return 1
  collect_startup_reliability_system_crash_delta \
      "$baseline" "$artifacts/system-crashes-after" "$artifacts/system-crash-delta" \
      >/dev/null 2>&1 \
    || { rm -rf "$artifacts/system-crashes-after/pull"; return 1; }
  rm -rf "$artifacts/system-crashes-after/pull"
  python3 - "$artifacts/system-crash-delta/system-crash-summary.json" <<'PY'
import json, sys
reports = json.load(open(sys.argv[1], encoding="utf-8")).get("reports") or []
kinds = {report.get("classification") for report in reports}
print(next(
    (kind for kind in ("jetsam", "watchdog", "crash", "unknown") if kind in kinds),
    "no-report",
))
PY
}

# describe_device_process_exit ARTIFACTS BASELINE_DIR
# One phrase for the die message of a lane whose process exited early.
describe_device_process_exit() {
  local classification
  if classification="$(classify_device_process_exit "$1" "$2")"; then
    case "$classification" in
      no-report) printf 'no crash or jetsam report for this app in the systemCrashLogs delta\n' ;;
      *) printf 'systemCrashLogs delta classifies the exit as %s (sanitized summary: %s)\n' \
           "$classification" "$1/system-crash-delta/system-crash-summary.json" ;;
    esac
  else
    printf "unclassified: no systemCrashLogs delta could be taken; check '%s crashes'\n" "$0"
  fi
}

read_devicectl_launch_pid() {
  local launch_json="$1"
  python3 - "$launch_json" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
def find(value):
    if isinstance(value, dict):
        direct = value.get("processIdentifier")
        if isinstance(direct, int):
            return direct
        for child in value.values():
            found = find(child)
            if found is not None:
                return found
    elif isinstance(value, list):
        for child in value:
            found = find(child)
            if found is not None:
                return found
    return None
pid = find(payload)
if pid is None:
    raise SystemExit(1)
print(pid)
PY
}

# lang-bench [--subset quick|full] [--label RUN_ID] [--diagnostic-cohort[=PATH]]:
# Headless on-device language matrix — one diagnostic generation per cell, gated by
# scripts/check_language_hints.py on exact run/cell/generation/seed correlation.
# Normal quick/full runs retain one take per cell and publish history on PASS. The optional
# fixed-seed cohort is diagnostic-only and evaluates every predeclared take without retries.
cmd_lang_bench() {
  require_team
  note "lang-bench requires Built-in Voice (Speed) on device — install via Settings → Models & Files → Voice Models if diagnostics fail"
  local subset="full" label="" cohort=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --subset) subset="${2:-full}"; shift 2 ;;
      --subset=*) subset="${1#*=}"; shift ;;
      --label) label="${2:-}"; shift 2 ;;
      --label=*) label="${1#*=}"; shift ;;
      --diagnostic-cohort) cohort="$ROOT_DIR/config/language-bench-diagnostic-cohort.json"; shift ;;
      --diagnostic-cohort=*) cohort="${1#*=}"; [[ -n "$cohort" ]] || die "--diagnostic-cohort path cannot be empty"; shift ;;
      *) die "unknown lang-bench arg '$1' (try --subset quick|full --label lang-check-v1 [--diagnostic-cohort])" ;;
    esac
  done
  validate_benchmark_label "$label"
  [[ "$subset" == "quick" || "$subset" == "full" ]] || die "--subset must be quick or full"
  if [[ -n "$cohort" && "${QVOICE_LANG_BENCH_SKIP_OUTPUT:-0}" == "1" ]]; then
    die "diagnostic cohorts require structured output verification; QVOICE_LANG_BENCH_SKIP_OUTPUT is unsupported"
  fi

  local matrix="$ROOT_DIR/config/language-bench-matrix.json"
  local corpus="$ROOT_DIR/config/language-bench-corpus.json"
  [[ -f "$matrix" && -f "$corpus" ]] || die "missing language bench config (expected $matrix and $corpus)"
  [[ -z "$cohort" || -f "$cohort" ]] || die "diagnostic cohort config not found: $cohort"
  require_qc_python

  local run_id
  if [[ -n "$cohort" ]]; then
    run_id="ios-lang-cohort-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  else
    run_id="ios-lang-bench-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  fi
  local artifacts="$QVOICE_ARTIFACTS_IOS/language-bench/$run_id"
  local plan="$artifacts/language-run-plan.json"
  local started_at
  started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local dest="$artifacts/device-diagnostics"
  # Three bounded 45-second Speech passes occur after generation. The outer bound leaves
  # enough room for a genuine cold model load without changing the fast success path.
  local cell_timeout="${QVOICE_IOS_LANG_BENCH_CELL_TIMEOUT:-360}"
  mkdir -p "$artifacts"
  [[ ! -e "$dest" && ! -L "$dest" ]] || die "language diagnostics already exist"

  local -a plan_args=(
    plan --run-id "$run_id" --matrix "$matrix" --corpus "$corpus"
    --subset "$subset" --output "$plan"
  )
  [[ -n "$cohort" ]] && plan_args+=(--cohort "$cohort")
  python3 "$ROOT_DIR/scripts/language_bench_evidence.py" "${plan_args[@]}" \
    || die "could not create immutable language-run plan"

  cmd_build --optimized
  cmd_install
  capture_benchmark_source "$artifacts"
  # The snapshot retains the crash baseline digest. Keeping a second complete copy of the
  # device's historical diagnostics in this run artifact obscures current-run evidence.
  rm -rf "$artifacts/crash-before"

  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  if [[ "${QVOICE_LANG_BENCH_SKIP_OUTPUT:-0}" != "1" ]]; then
    export QVOICE_IOS_DEVICE_DIAGNOSTICS_VERIFY_OUTPUT=1
    note "lang-bench: output verification ON (Speech — grant once in Settings if needed)"
  else
    unset QVOICE_IOS_DEVICE_DIAGNOSTICS_VERIFY_OUTPUT
  fi
  if [[ -n "$cohort" ]]; then
    note "lang-bench: runID=$run_id fixed-seed diagnostic cohort → $artifacts"
  else
    note "lang-bench: runID=$run_id subset=$subset → $artifacts"
  fi

  local cell_json cell_count=0 cell_fail=0
  local shortest_take_wait="" take_wait_started=0 take_wait=0
  while IFS= read -r cell_json; do
    [[ -n "$cell_json" ]] || continue
    cell_count=$((cell_count + 1))
    local cell_id mode variant ui_hint text child_run_id spec sentinel seed sampling_variation
    local custom_speaker design_instruction st
    # One interpreter per take: the planned fields arrive unit-separated on one
    # line (scripts and instructions are single lines; the plan row already
    # carries the script text).
    IFS=$'\x1f' read -r cell_id mode variant ui_hint text child_run_id seed sampling_variation \
      custom_speaker design_instruction < <(CELL="$cell_json" python3 - <<'PY'
import json, os
cell = json.loads(os.environ["CELL"])
print("\x1f".join([
    cell["cellID"], cell["mode"], cell.get("variant", "speed"), cell.get("uiHint", "auto"),
    cell["script"], cell["childRunID"], str(cell["seed"]), cell["samplingVariation"],
    cell.get("customSpeakerID") or "", cell.get("designInstruction") or "",
]))
PY
    )
    spec="${mode}:${variant}:${text}"

    note "lang-bench take $cell_count: $cell_id ($mode, uiHint=$ui_hint, seed=$seed, variation=$sampling_variation)"
    export QVOICE_LAUNCH_RUN_ID="$child_run_id"
    export QVOICE_MAC_BENCH_CELL="$cell_id"
    export QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED="$seed"
    export QVOICE_IOS_DEVICE_DIAGNOSTICS_VARIATION="$sampling_variation"
    if [[ -n "$custom_speaker" ]]; then
      export QVOICE_IOS_DEVICE_DIAGNOSTICS_CUSTOM_SPEAKER="$custom_speaker"
    else
      unset QVOICE_IOS_DEVICE_DIAGNOSTICS_CUSTOM_SPEAKER
    fi
    if [[ -n "$design_instruction" ]]; then
      export QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_INSTRUCTION="$design_instruction"
    else
      unset QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_INSTRUCTION
    fi
    if [[ "$ui_hint" == "auto" ]]; then
      unset QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE
    else
      export QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE="$ui_hint"
    fi

    # Scope verbose telemetry to this launch. device_diagnostics_env_json sees
    # the temporary value, and Bash restores the caller's prior value (including
    # the unset state) as soon as cmd_launch returns.
    QWENVOICE_NATIVE_TELEMETRY_MODE=verbose cmd_launch "$spec" >/dev/null
    set +e
    take_wait_started=$SECONDS
    sentinel="$({ wait_device_diagnostics_sentinel "$child_run_id" "$cell_timeout" "$dest" "" "" \
      "$(predicted_take_seconds "$shortest_take_wait")"; })"
    wait_st=$?
    set -e
    if (( wait_st != 0 )) || [[ -z "$sentinel" || ! -f "$sentinel" ]]; then
      warn "lang-bench cell $cell_id: timed out or failed (runID=$child_run_id)"
      cell_fail=$((cell_fail + 1))
      continue
    fi
    take_wait=$((SECONDS - take_wait_started))
    if [[ -z "$shortest_take_wait" ]] || (( take_wait < shortest_take_wait )); then
      shortest_take_wait="$take_wait"
    fi
    if ! python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("status")=="ok" else 1)' "$sentinel"; then
      warn "lang-bench cell $cell_id: diagnostics status != ok (see $sentinel)"
      cell_fail=$((cell_fail + 1))
    fi
  done < <(python3 - "$plan" "$corpus" <<'PY'
import json, sys
plan_path, corpus_path = sys.argv[1:3]
cells = json.load(open(plan_path))["takes"]
corpus = {e["id"]: e["script"] for e in json.load(open(corpus_path))["languages"]}
for cell in cells:
    cell = dict(cell)
    cell["script"] = corpus[cell["scriptLang"]]
    print(json.dumps(cell, ensure_ascii=False))
PY
)

  unset QVOICE_LAUNCH_RUN_ID QVOICE_MAC_BENCH_RUN_ID QVOICE_MAC_BENCH_CELL \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE QVOICE_IOS_DEVICE_DIAGNOSTICS_VERIFY_OUTPUT \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED QVOICE_IOS_DEVICE_DIAGNOSTICS_VARIATION \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_CUSTOM_SPEAKER QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_INSTRUCTION

  [[ "$cell_count" -gt 0 ]] || die "lang-bench: no cells for subset=$subset"

  # Each take's wait pulls only that take's run folder; the collector also reads the shared
  # engine and app telemetry, which only these subtrees carry. A failed pull leaves the
  # collector to report the missing telemetry, so the lane still writes its verdict.
  ( cmd_pull "$dest" --subtree engine --subtree app ) >/dev/null \
    || warn "lang-bench: could not pull the engine and app telemetry"

  note "lang-bench: pulled $cell_count takes ($cell_fail diagnostic failures) — selecting exact evidence"
  local diag="$artifacts/diagnostics" collect_st=0
  local -a cohort_args=()
  [[ -n "$cohort" ]] && cohort_args+=(--cohort "$cohort")
  python3 "$ROOT_DIR/scripts/language_bench_evidence.py" collect \
    --source "$dest" --plan "$plan" --output "$diag" \
    --matrix "$matrix" --corpus "$corpus" --subset "$subset" \
    ${cohort_args[@]+"${cohort_args[@]}"} \
    | tee "$artifacts/evidence-collection.txt" || collect_st=$?

  local hint_st=0 output_st=0
  local -a hint_gate_args=()
  [[ -n "$cohort" ]] && hint_gate_args+=(--strict-qc)
  python3 "$ROOT_DIR/scripts/check_language_hints.py" "$diag" \
    --run-id "$run_id" --matrix "$matrix" --corpus "$corpus" --subset "$subset" --plan "$plan" \
    ${hint_gate_args[@]+"${hint_gate_args[@]}"} \
    ${cohort_args[@]+"${cohort_args[@]}"} \
    | tee "$artifacts/hint-gate.txt" || hint_st=$?

  if [[ "${QVOICE_LANG_BENCH_SKIP_OUTPUT:-0}" != "1" ]]; then
    python3 "$ROOT_DIR/scripts/check_language_output.py" "$diag" \
      --run-id "$run_id" --matrix "$matrix" --corpus "$corpus" --subset "$subset" --plan "$plan" \
      ${cohort_args[@]+"${cohort_args[@]}"} \
      | tee "$artifacts/output-gate.txt" || output_st=$?
  fi

  # Spoken content and audio QC on the Mac with QC v2 (docs/reference/qc.md). The
  # phone generated every take and the Mac runs no engine, so the QC v2 models may
  # load now, one process at a time over the collected output.wav files, cached by
  # audio digest (lane ios-language-bench of config/qc/detectors.json). Qwen3-ASR
  # and Whisper large-v3 transcribe each take without its script or language;
  # beside Apple Speech's in-app gate, the two must meet each take's outcome per
  # channel (the negative control is a language control), which also decides a
  # diagnostic cohort that publishes nothing (takes are keyed by child run ID, so
  # repeated cells across seeds are distinct takes). The gate reports; only a
  # fail gate fails the lane.
  local qc_takes="$artifacts/qc-takes.json" recognitions="$artifacts/qc-language-evidence.json"
  local qc_run="" takes_st=0 run_st=0 content_st=2 gates_st=2
  if [[ $collect_st -eq 0 ]]; then
    "$QC_PYTHON" "$ROOT_DIR/scripts/qc.py" language-bench takes --platform ios --run-id "$run_id" \
      --plan "$plan" --corpus "$corpus" --diagnostics "$diag" --output "$qc_takes" || takes_st=$?
    if (( takes_st == 0 )); then
      qc_run="$("$QC_PYTHON" "$ROOT_DIR/scripts/qc.py" run --takes "$qc_takes" --lane ios-language-bench)" \
        || run_st=$?
    fi
    if (( takes_st == 0 && run_st == 0 )) && [[ -n "$qc_run" ]]; then
      content_st=0
      "$QC_PYTHON" "$ROOT_DIR/scripts/qc.py" language-bench evidence --run "$qc_run" --output "$recognitions" \
        | tee "$artifacts/spoken-content.txt" || content_st=$?
      gates_st=0
      "$QC_PYTHON" "$ROOT_DIR/scripts/qc.py" gate --lane ios-language-bench --run "$qc_run" \
        | tee "$artifacts/audio-qc-gates.txt" || gates_st=$?
    fi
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
    echo "lang-bench runID=$run_id subset=$subset takes=$cell_count diagnostics_fail=$cell_fail"
    echo "classification=$([[ -n $cohort ]] && echo diagnostic-cohort || echo benchmark)"
    echo "evidence_collection=$([[ $collect_st -eq 0 ]] && echo PASS || echo FAIL)"
    echo "hint_gate=$([[ $hint_st -eq 0 ]] && echo PASS || echo FAIL)"
    if [[ "${QVOICE_LANG_BENCH_SKIP_OUTPUT:-0}" != "1" ]]; then
      echo "output_gate=$([[ $output_st -eq 0 ]] && echo PASS || echo FAIL)"
    else
      echo "output_gate=SKIPPED"
    fi
    echo "spoken_content=$content_verdict"
    echo "audio_qc_gates=$gates_verdict"
    echo "qc_run=${qc_run:-none}"
  } | tee "$artifacts/verdict.txt"

  if (( cell_fail > 0 || collect_st != 0 || hint_st != 0 || output_st != 0 )) \
      || [[ "$content_verdict" != PASS || "$gates_verdict" == FAIL ]]; then
    die "lang-bench FAIL · $artifacts"
  fi
  if [[ -n "$cohort" ]]; then
    note "lang-bench diagnostic cohort $(tail -n 1 "$artifacts/spoken-content.txt")"
    note "lang-bench diagnostic cohort PASS · all $cell_count predeclared takes passed · no history record created"
    return 0
  fi
  # Apple Speech verified in-app plus the two QC v2 families on the Mac. When the
  # in-app pass was skipped, the QC v2 families alone publish the record.
  local output_gate="pass"
  [[ "${QVOICE_LANG_BENCH_SKIP_OUTPUT:-0}" == "1" ]] && output_gate="independent"
  pull_app_crash_reports "$artifacts/crash-after" || return 1
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" language \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --platform ios --run-id "$run_id" --diagnostics "$diag" --crash-diagnostics "$artifacts/crash-after" \
    --matrix "$matrix" --corpus "$corpus" --subset "$subset" \
    --plan "$plan" --recognitions "$recognitions" \
    --output-gate "$output_gate" --started-at "$started_at" --defer-record \
    ${label:+--label "$label"} \
    || die "language benchmark passed but evidence validation failed; artifacts are preserved in $artifacts"
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "$diag" \
    --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" \
    --engine-only ${label:+--label "$label"} >"$artifacts/summary.txt" 2>&1 \
    || die "language evidence was valid but its frozen telemetry summary failed"
  record_benchmark_history "$artifacts" >/dev/null \
    || die "language history publication failed"
  note "lang-bench PASS · $artifacts"
}

# voice-reliability-export --plan PLAN.json --evidence SUMMARY.json --output DIR
# Recovers only the exact saved references already bound by prior digest evidence. The private
# audio/transcript bytes and voice IDs stay below the explicitly untracked output directory.
cmd_voice_reliability_export() {
  require_team
  local plan="" evidence="" output="" timeout="${QVOICE_IOS_VOICE_RELIABILITY_EXPORT_TIMEOUT:-180}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --plan) plan="${2:-}"; shift 2 ;;
      --plan=*) plan="${1#*=}"; shift ;;
      --evidence) evidence="${2:-}"; shift 2 ;;
      --evidence=*) evidence="${1#*=}"; shift ;;
      --output) output="${2:-}"; shift 2 ;;
      --output=*) output="${1#*=}"; shift ;;
      *) die "voice-reliability-export accepts --plan, --evidence, and --output" ;;
    esac
  done
  [[ -f "$plan" ]] || die "voice-reliability-export requires a readable --plan"
  [[ -f "$evidence" ]] || die "voice-reliability-export requires readable prior --evidence"
  [[ -n "$output" ]] || die "voice-reliability-export requires --output DIR"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_IOS_VOICE_RELIABILITY_EXPORT_TIMEOUT must be a positive whole number"
  [[ ! -e "$output" ]] || die "voice-reliability-export output already exists"

  python3 "$ROOT_DIR/scripts/voice_identity_language_reliability.py" \
    validate-device-plan --plan "$plan" >/dev/null \
    || die "voice-reliability-export plan is invalid"

  local run_id plan_digest export_run_id cleanup_run_id export_spec
  run_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runID"])' "$plan")"
  plan_digest="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["planDigest"])' "$plan")"
  export_run_id="${run_id}-private-export"
  cleanup_run_id="${export_run_id}-cleanup"
  export_spec="$(python3 - "$evidence" <<'PY'
import json, re, sys
summary = json.load(open(sys.argv[1]))
expected = {"user-reference-a", "user-reference-b"}
rows = summary.get("transcription")
if not isinstance(rows, list):
    raise SystemExit("prior evidence has no transcription identity rows")
selected = []
for row in rows:
    if not isinstance(row, dict) or row.get("alias") not in expected:
        continue
    digest = row.get("referenceAudioDigest")
    if row.get("found") is not True or not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise SystemExit(f"{row.get('alias')}: prior reference digest is unavailable")
    selected.append({"alias": row["alias"], "audioSHA256": digest})
if {row["alias"] for row in selected} != expected or len(selected) != 2:
    raise SystemExit("prior evidence must bind both private reference aliases exactly once")
print(json.dumps({"schemaVersion": 1, "references": sorted(selected, key=lambda row: row["alias"])}, separators=(",", ":")))
PY
)" || die "could not derive the digest-filtered export specification"

  mkdir -p "$output"
  local dest="$output/pulled" dev env_json sentinel waited=0
  cmd_build --optimized --device-diagnostics
  cmd_install >/dev/null
  dev="$(resolve_device)"
  export QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_SPEC="$export_spec"
  export QVOICE_IOS_DEVICE_RUN_ID="$export_run_id"
  env_json="$(python3 -c '
import json, os
keys=("QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_SPEC", "QVOICE_IOS_DEVICE_RUN_ID")
print(json.dumps({"QWENVOICE_DEBUG":"1", **{key:os.environ[key] for key in keys}}, separators=(",",":")))')"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" "$BUNDLE_ID" >/dev/null \
    || die "could not launch the digest-filtered private export"
  unset QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_SPEC QVOICE_IOS_DEVICE_RUN_ID

  sentinel=""
  while (( waited < timeout )); do
    sleep 5
    waited=$((waited + 5))
    pull_device_diagnostics_run "$export_run_id" "$dest" >/dev/null 2>&1 || true
    sentinel="$dest/$export_run_id/voice-reliability-private-export-done.json"
    [[ -f "$sentinel" ]] || sentinel=""
    [[ -z "$sentinel" ]] || break
  done
  [[ -n "$sentinel" && -f "$sentinel" ]] \
    || die "digest-filtered private export did not finish; evidence retained at $output"

  python3 - "$plan" "$plan_digest" "$sentinel" "$output" <<'PY' \
    || die "digest-filtered private export failed validation; evidence retained at $output"
import hashlib, json, pathlib, re, sys
plan_path, plan_digest, sentinel_path, output_path = map(pathlib.Path, (sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]))
plan_digest = str(plan_digest)
record = json.load(open(sentinel_path))
if record.get("schemaVersion") != 1 or record.get("status") != "pass":
    raise SystemExit("private export did not pass")
rows = record.get("references")
if not isinstance(rows, list) or {row.get("alias") for row in rows} != {"user-reference-a", "user-reference-b"}:
    raise SystemExit("private export aliases are incomplete")
sentinel_dir = pathlib.Path(sentinel_path).parent
private_rows = []
for row in rows:
    alias = row.get("alias")
    voice_id = row.get("voiceID")
    digest = row.get("referenceAudioDigest")
    relative = row.get("audioRelativePath")
    if not isinstance(voice_id, str) or not voice_id.strip() or not isinstance(relative, str):
        raise SystemExit(f"{alias}: private identity is incomplete")
    source = sentinel_dir / relative
    if not source.is_file() or hashlib.sha256(source.read_bytes()).hexdigest() != digest:
        raise SystemExit(f"{alias}: exported audio digest mismatch")
    transcript_relative = row.get("transcriptRelativePath")
    transcript_digest = row.get("transcriptDigest")
    if transcript_relative is not None:
        transcript = sentinel_dir / transcript_relative
        if not transcript.is_file():
            raise SystemExit(f"{alias}: exported transcript is missing")
        text = transcript.read_text(encoding="utf-8").strip()
        if hashlib.sha256(text.encode("utf-8")).hexdigest() != transcript_digest:
            raise SystemExit(f"{alias}: exported transcript digest mismatch")
    private_rows.append({"alias": alias, "voiceID": voice_id})
body = {
    "schemaVersion": 1,
    "planDigest": plan_digest,
    "references": sorted(private_rows, key=lambda row: row["alias"]),
}
destination = output_path / "private-map.json"
temporary = destination.with_suffix(".json.tmp")
temporary.write_text(json.dumps(body, indent=2, sort_keys=True) + "\n", encoding="utf-8")
temporary.replace(destination)
PY

  export QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_CLEANUP_RUN_ID="$export_run_id"
  export QVOICE_IOS_DEVICE_RUN_ID="$cleanup_run_id"
  env_json="$(python3 -c '
import json, os
keys=("QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_CLEANUP_RUN_ID", "QVOICE_IOS_DEVICE_RUN_ID")
print(json.dumps({"QWENVOICE_DEBUG":"1", **{key:os.environ[key] for key in keys}}, separators=(",",":")))')"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" "$BUNDLE_ID" >/dev/null \
    || die "private export was collected but device-side cleanup could not launch"
  unset QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_CLEANUP_RUN_ID QVOICE_IOS_DEVICE_RUN_ID

  waited=0
  local cleanup_sentinel="" cleanup_dest="$output/cleanup-proof"
  while (( waited < 60 )); do
    sleep 5
    waited=$((waited + 5))
    pull_device_diagnostics_run "$cleanup_run_id" "$cleanup_dest" >/dev/null 2>&1 || true
    cleanup_sentinel="$cleanup_dest/$cleanup_run_id/voice-reliability-private-export-cleanup-done.json"
    [[ -f "$cleanup_sentinel" ]] || cleanup_sentinel=""
    [[ -z "$cleanup_sentinel" ]] || break
  done
  [[ -n "$cleanup_sentinel" && -f "$cleanup_sentinel" ]] \
    || die "private export was collected but cleanup proof is unavailable"
  python3 - "$cleanup_sentinel" <<'PY' \
    || die "private export was collected but device-side cleanup failed"
import json, sys
record = json.load(open(sys.argv[1]))
raise SystemExit(0 if record.get("status") == "pass" else 1)
PY
  note "voice-reliability private export PASS · $output"
}

# voice-reliability --plan PLAN.json --private-map MAP.json
# Runs one governed VLR physical-device matrix plus a read-only automatic-
# transcription reproduction against exact saved voices. The private map is never copied
# into the run artifact; public evidence contains aliases and content digests only. Resume
# skips every previously launched row, including failed or sentinel-less attempts.
cmd_voice_reliability() {
  require_team
  local plan="" private_map="" resume=0 timeout="${QVOICE_IOS_VOICE_RELIABILITY_CELL_TIMEOUT:-420}"
  local transcription_timeout="${QVOICE_IOS_VOICE_RELIABILITY_TRANSCRIPTION_TIMEOUT:-900}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --plan) plan="${2:-}"; shift 2 ;;
      --plan=*) plan="${1#*=}"; shift ;;
      --private-map) private_map="${2:-}"; shift 2 ;;
      --private-map=*) private_map="${1#*=}"; shift ;;
      --resume) resume=1; shift ;;
      *) die "voice-reliability accepts --plan PLAN.json, --private-map MAP.json, and --resume" ;;
    esac
  done
  [[ -f "$plan" ]] || die "voice-reliability requires a readable --plan"
  [[ -f "$private_map" ]] || die "voice-reliability requires a readable --private-map"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_IOS_VOICE_RELIABILITY_CELL_TIMEOUT must be a positive whole number"
  [[ "$transcription_timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_IOS_VOICE_RELIABILITY_TRANSCRIPTION_TIMEOUT must be a positive whole number"

  python3 "$ROOT_DIR/scripts/voice_identity_language_reliability.py" \
    validate-device-plan --plan "$plan" --private-map "$private_map" >/dev/null \
    || die "voice-reliability plan or private alias map is invalid"

  local run_id plan_digest take_count
  run_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runID"])' "$plan")"
  plan_digest="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["planDigest"])' "$plan")"
  take_count="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["takeCount"])' "$plan")"
  local artifacts="$QVOICE_ARTIFACTS_IOS/voice-reliability/$run_id"
  local dest="$artifacts/device-diagnostics"
  local public_plan="$artifacts/device-plan.json"
  local launch_ledger="$artifacts/launch-ledger.jsonl"
  mkdir -p "$artifacts"
  if [[ -f "$public_plan" ]]; then
    cmp -s "$plan" "$public_plan" \
      || die "voice-reliability resume rejected: retained plan differs"
  elif [[ "$(cd "$(dirname "$plan")" && pwd)/$(basename "$plan")" != "$public_plan" ]]; then
    cp "$plan" "$public_plan"
  fi

  cmd_build --optimized --device-diagnostics
  cmd_install >/dev/null
  capture_benchmark_source "$artifacts"
  if (( resume == 0 )); then
    rm -rf "$dest"
    rm -f "$launch_ledger"
    mkdir -p "$dest"
  else
    note "voice-reliability resume keeps prior sentinels and never relaunches represented rows"
  fi

  local transcription_run_id="${run_id}-transcription"
  local transcription_spec dev env_json transcription_sentinel
  transcription_sentinel="$(find "$dest" -type f \
    -path "*/${transcription_run_id}/voice-reliability-transcription-done.json" \
    2>/dev/null | head -1)"
  transcription_spec="$(python3 - "$private_map" "$plan_digest" <<'PY'
import json, sys
value = json.load(open(sys.argv[1]))
if value.get("planDigest") != sys.argv[2]:
    raise SystemExit("private device map belongs to another plan")
print(json.dumps({
    "schemaVersion": 1,
    "references": [
        {"alias": row["alias"], "voiceID": row["voiceID"]}
        for row in value["references"]
    ],
}, separators=(",", ":")))
PY
)" || die "could not assemble the private transcription diagnostic spec"
  if (( resume == 1 )) && [[ -n "$transcription_sentinel" && -f "$transcription_sentinel" ]]; then
    note "voice-reliability transcription evidence already represented"
  else
    dev="$(resolve_device)"
    export QVOICE_IOS_DEVICE_VOICE_RELIABILITY_TRANSCRIPTION_SPEC="$transcription_spec"
    export QVOICE_IOS_DEVICE_RUN_ID="$transcription_run_id"
    env_json="$(python3 -c '
import json, os
keys=("QVOICE_IOS_DEVICE_VOICE_RELIABILITY_TRANSCRIPTION_SPEC","QVOICE_IOS_DEVICE_RUN_ID")
print(json.dumps({"QWENVOICE_DEBUG":"1", **{key:os.environ[key] for key in keys}}, separators=(",",":")))')"
    xcrun devicectl device process launch --device "$dev" --terminate-existing \
      -e "$env_json" --json-output "$artifacts/transcription-launch.json" \
      "$BUNDLE_ID" >"$artifacts/transcription-launch.log" 2>&1 \
      || die "could not launch the typed transcription diagnostic"
    unset QVOICE_IOS_DEVICE_VOICE_RELIABILITY_TRANSCRIPTION_SPEC QVOICE_IOS_DEVICE_RUN_ID

    local waited=0
    transcription_sentinel=""
    while (( waited < transcription_timeout )); do
      sleep 10
      waited=$((waited + 10))
      pull_device_diagnostics_run "$transcription_run_id" "$dest" \
        >/dev/null 2>&1 || true
      transcription_sentinel="$dest/$transcription_run_id/voice-reliability-transcription-done.json"
      [[ -f "$transcription_sentinel" ]] || transcription_sentinel=""
      [[ -z "$transcription_sentinel" ]] || break
    done
  fi
  [[ -n "$transcription_sentinel" && -f "$transcription_sentinel" ]] \
    || die "typed transcription diagnostic did not finish; evidence retained at $artifacts"

  export QVOICE_IOS_DEVICE_DIAGNOSTICS_VERIFY_OUTPUT=1
  export QVOICE_IOS_DEVICE_VOICE_RELIABILITY_CAPTURE_CODEC_TRACE=1
  local row_json row_count=0 row_fail=0
  local shortest_take_wait="" take_wait_started=0 take_wait=0
  while IFS= read -r row_json; do
    [[ -n "$row_json" ]] || continue
    row_count=$((row_count + 1))
    local take_id child_run_id mode text target_language language_selection seed variation
    local reference_alias voice_id delivery brief spec sentinel wait_st
    # One interpreter per row: every planned field on one unit-separated line.
    IFS=$'\x1f' read -r take_id child_run_id mode text target_language language_selection seed \
      variation reference_alias delivery brief < <(ROW="$row_json" python3 - <<'PY'
import json, os
row = json.loads(os.environ["ROW"])
brief = json.load(open("config/voice-identity-language-reliability.json"))["voiceDesign"]["voiceBrief"]
print("\x1f".join([
    row["takeID"], row["childRunID"], row["mode"], row["script"], row["targetLanguage"],
    row["languageSelection"], str(row["seed"]), row["variation"],
    row.get("referenceAlias") or "", row.get("deliveryInstruction") or "", brief,
]))
PY
    )

    local represented_count launched_before
    represented_count="$(find "$dest" -type f \
      -path "*/${child_run_id}/device-diagnostics-done.json" 2>/dev/null | wc -l | tr -d ' ')"
    launched_before="$(python3 - "$launch_ledger" "$take_id" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
take_id = sys.argv[2]
found = False
if path.is_file():
    for line in path.read_text(encoding="utf-8").splitlines():
        try:
            found = found or json.loads(line).get("takeID") == take_id
        except json.JSONDecodeError:
            raise SystemExit("launch ledger is corrupt")
print("1" if found else "0")
PY
)" || die "voice-reliability launch ledger is invalid"
    if (( resume == 1 && represented_count == 1 )); then
      note "voice-reliability skip represented take $row_count/$take_count: $take_id"
      continue
    fi
    if (( resume == 1 && launched_before == 1 )); then
      row_fail=$((row_fail + 1))
      warn "voice-reliability preserves sentinel-less failed attempt without retry: $take_id"
      continue
    fi
    (( represented_count == 0 )) \
      || die "voice-reliability found duplicate retained sentinels for $take_id"

    export QVOICE_LAUNCH_RUN_ID="$child_run_id"
    export QVOICE_MAC_BENCH_RUN_ID="$child_run_id"
    export QVOICE_MAC_BENCH_CELL="$take_id"
    export QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED="$seed"
    export QVOICE_IOS_DEVICE_DIAGNOSTICS_VARIATION="$variation"
    if [[ "$language_selection" == "auto" ]]; then
      unset QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE
    else
      export QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE="$target_language"
    fi
    if [[ "$mode" == "clone" ]]; then
      voice_id="$(python3 - "$private_map" "$reference_alias" <<'PY'
import json, sys
for row in json.load(open(sys.argv[1]))["references"]:
    if row["alias"] == sys.argv[2]:
        print(row["voiceID"], end="")
        break
else:
    raise SystemExit(1)
PY
)" || die "private device map does not contain $reference_alias"
      export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="$voice_id"
      unset QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_INSTRUCTION \
        QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_DELIVERY
    else
      unset QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID
      export QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_INSTRUCTION="$brief"
      if [[ -n "$delivery" ]]; then
        export QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_DELIVERY="$delivery"
      else
        unset QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_DELIVERY
      fi
    fi
    spec="${mode}:speed:${text}"
    note "voice-reliability take $row_count/$take_count: $take_id"
    python3 - "$launch_ledger" "$take_id" "$child_run_id" "$plan_digest" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
body = {
    "schemaVersion": 1,
    "takeID": sys.argv[2],
    "childRunID": sys.argv[3],
    "planDigest": sys.argv[4],
}
with path.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(body, separators=(",", ":"), sort_keys=True) + "\n")
    handle.flush()
PY
    QWENVOICE_NATIVE_TELEMETRY_MODE=verbose cmd_launch "$spec" >/dev/null
    set +e
    take_wait_started=$SECONDS
    sentinel="$({ wait_device_diagnostics_sentinel "$child_run_id" "$timeout" "$dest" "" "" \
      "$(predicted_take_seconds "$shortest_take_wait")"; })"
    wait_st=$?
    set -e
    if (( wait_st != 0 )) || [[ -z "$sentinel" || ! -f "$sentinel" ]]; then
      row_fail=$((row_fail + 1))
      warn "voice-reliability take failed before a terminal sentinel: $take_id"
    else
      take_wait=$((SECONDS - take_wait_started))
      if [[ -z "$shortest_take_wait" ]] || (( take_wait < shortest_take_wait )); then
        shortest_take_wait="$take_wait"
      fi
    fi
  done < <(python3 - "$plan" <<'PY'
import importlib.util, json, pathlib, sys
repo = pathlib.Path.cwd()
module_path = repo / "scripts/voice_identity_language_reliability.py"
spec = importlib.util.spec_from_file_location("vlr", module_path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
contract = module.load_json(repo / "config/voice-identity-language-reliability.json")
scripts = module.resolve_scripts(contract)
for row in json.load(open(sys.argv[1]))["takes"]:
    value = dict(row)
    value["script"] = scripts[row["scriptID"]]["text"]
    print(json.dumps(value, ensure_ascii=False))
PY
)
  unset QVOICE_IOS_DEVICE_DIAGNOSTICS_VERIFY_OUTPUT QVOICE_LAUNCH_RUN_ID \
    QVOICE_IOS_DEVICE_VOICE_RELIABILITY_CAPTURE_CODEC_TRACE \
    QVOICE_MAC_BENCH_RUN_ID QVOICE_MAC_BENCH_CELL QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_VARIATION QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_INSTRUCTION \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_DELIVERY

  python3 "$ROOT_DIR/scripts/voice_identity_language_reliability.py" compose-device \
    --plan "$public_plan" --diagnostics "$dest" \
    --transcription "$transcription_sentinel" \
    --output "$artifacts/voice-reliability-summary.json" \
    | tee "$artifacts/composition.txt"
  local compose_st="${PIPESTATUS[0]}"
  if (( row_fail > 0 || compose_st != 0 )); then
    die "voice-reliability FAIL · $artifacts"
  fi
  note "voice-reliability PASS · $artifacts"
}

prepare_floor_probe() {
  case "$IOS_FLOOR_PROBE" in
    iphone15|iphone15pro|iphone17pro) ;;
    *) die "expected iphone15, iphone15pro or iphone17pro" ;;
  esac
  [[ -n "${QVOICE_IOS_DEVICE_ID:-}" ]] || die "designate one iPhone with QVOICE_IOS_DEVICE_ID"
  [[ -z "${QVOICE_IOS_MEMORY_PROFILE:-}${QVOICE_IOS_SIMULATED_PROCESS_LIMIT_MB:-}" ]] \
    || die "a hardware experiment cannot use a simulated memory limit"
  local source_status
  source_status="$(git -C "$ROOT_DIR" status --porcelain=v1 --untracked-files=all)" \
    || die "hardware experiment could not verify the source checkpoint"
  [[ -z "$source_status" ]] \
    || die "hardware experiments require a clean, committed checkpoint"
  python3 "$ROOT_DIR/scripts/ios_device_eligibility.py" prepare-probe --probe "$IOS_FLOOR_PROBE" \
    || die "designated iPhone is not ready for the hardware experiment"
}

cmd_prepare_floor_probe() {
  [[ $# == 1 && "$1" == iphone15 ]] || die "only the designated iPhone 15 needs a development install"
  local IOS_FLOOR_PROBE=iphone15
  prepare_floor_probe
  cmd_build --optimized --device-diagnostics
  cmd_install
  note "test app installed; prepare fixtures and consent using the real app controls"
}

cmd_bench() {
  require_team
  note "bench requires Built-in Voice (Speed) on device — confirm it in Settings → Models & Files → Voice Models before generation"
  local spec="custom:speed:" label="" no_publish=0 IOS_FLOOR_PROBE="" endurance=0 bench_timeout=300
  local -a hardware_args=()
  local observation="" audio_only=0
  local memory_profile="${QVOICE_IOS_MEMORY_PROFILE:-}" raw_limit="${QVOICE_IOS_SIMULATED_PROCESS_LIMIT_MB:-}"
  # parse: first non-flag arg = spec; --label RUN_ID; --memory-profile <profile>;
  # --voice-id <saved-voice-id> is mandatory for clone diagnostics.
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --label) label="${2:-}"; shift 2 ;;
      --label=*) label="${1#*=}"; shift ;;
      --no-publish) no_publish=1; shift ;;
      --audio-only) (( audio_only == 0 )) || die "duplicate --audio-only"; audio_only=1; shift ;;
      --observe)
        [[ -z "$observation" && -n "${2:-}" ]] || die "use one --observe parity|feedback|counters"
        case "$2" in
          parity|feedback|counters) observation="$2"; shift 2 ;;
          *) die "unknown Metal observation" ;;
        esac ;;
      --endurance) (( endurance == 0 )) || die "duplicate --endurance"; endurance=1; shift ;;
      --floor-probe)
        [[ -n "${2:-}" && -z "$IOS_FLOOR_PROBE" ]] || die "specify one --floor-probe model"
        IOS_FLOOR_PROBE="$2"; shift 2 ;;
      # Restriction simulation (memory dimension only): forwards
      # QVOICE_IOS_MEMORY_PROFILE so the app clamps its effective per-process
      # limit to the profile's entitled budget (iphone15pro → 5000 MB,
      # iphone14pro → 3600 MB: the 6 GB device class for floor feasibility).
      # Rows self-stamp notes.memoryProfile; GPU/thermal are NOT simulated.
      --memory-profile|--memory-profile=*)
        [[ -z "$memory_profile" ]] || die "memory profile is already set"
        if [[ "$1" == --memory-profile ]]; then
          memory_profile="${2:-}"; shift
        else
          memory_profile="${1#*=}"
        fi
        [[ -n "$memory_profile" ]] || die "missing memory profile"
        shift ;;
      --voice-id) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${2:-}"; shift 2 ;;
      --voice-id=*) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${1#*=}"; shift ;;
      -*) die "unknown bench option" ;;
      *) spec="$1"; shift ;;
    esac
  done
  validate_benchmark_label "$label"
  [[ -z "${QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES:-}" ]] \
    || die "bench manages its own warm takes; use profile for instrumented repetitions"
  if (( endurance )); then
    [[ -z "$observation" ]] || die "run submission or parity observations separately from endurance"
    [[ "$no_publish" == 1 && -n "$IOS_FLOOR_PROBE" ]] \
      || die "--endurance requires --floor-probe and --no-publish"
    [[ -z "${QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED:-}" ]] || die "endurance has a fixed seed"
    case "$spec" in
      custom:speed:?*|design:speed:?*|clone:speed:?*) ;;
      *) die "endurance needs an explicit mode:speed:long-text fixture" ;;
    esac
    # Reject obvious length mistakes before building or touching a device. The app
    # checks extended grapheme clusters. The host verifies the normalized count.
    if ! QV_FIXTURE="${spec#*:speed:}" python3 - <<'PY'
import os
text = os.environ["QV_FIXTURE"].rstrip().replace("\r\n", "\n")
raise SystemExit(0 if len(text) >= 600 and (not text.isascii() or len(text) <= 900) else 1)
PY
    then
      die "endurance requires a 600–900 character fixture"
    fi
    local -x QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES=endurance40
    bench_timeout=5400
  fi
  if [[ -n "$memory_profile$raw_limit" ]]; then
    (( no_publish )) || die "simulated budgets require --no-publish"
    [[ -z "$IOS_FLOOR_PROBE" ]] || die "physical hardware experiments require an unforced process budget"
    if [[ -n "$memory_profile" ]]; then
      [[ -z "$raw_limit" ]] || die "cannot combine a named memory profile and an explicit process limit"
      case "$memory_profile" in
        iphone14pro|iphone15pro) ;;
        *) die "memory profile must be iphone14pro or iphone15pro" ;;
      esac
      export QVOICE_IOS_MEMORY_PROFILE="$memory_profile"
      hardware_args=(--expected-memory-profile "$memory_profile")
    else
      [[ "$raw_limit" =~ ^[1-9][0-9]{0,13}$ && "$raw_limit" -le 17592186044415 ]] \
        || die "explicit process limit must be a representable positive MiB count"
      hardware_args=(--expected-limit-mb "$raw_limit")
    fi
  fi
  [[ -z "${QVOICE_IOS_CLONE_AUDIO_ONLY+x}" ]] || die "select local Clone conditioning with --audio-only"
  if (( audio_only )); then
    [[ -n "$IOS_FLOOR_PROBE" && "$spec" == clone:speed:* ]] \
      || die "--audio-only requires a local clone:speed: hardware probe"
  fi
  if [[ -n "$observation" && -z "$IOS_FLOOR_PROBE" ]]; then
    die "--observe requires a local --floor-probe"
  fi
  if [[ -n "$IOS_FLOOR_PROBE" ]]; then
    (( no_publish )) || die "--floor-probe requires --no-publish"
    [[ -z "${QWENVOICE_METAL4_PARITY:-}${QWENVOICE_METAL4_TIMING:-}" ]] \
      || die "select Metal instrumentation explicitly with --observe"
    [[ "${QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED:-19790615}" == 19790615 ]] || die "hardware probes have a fixed seed"
    local -x QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED=19790615
    if [[ "$spec" == clone:* ]]; then
      [[ "${QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256:-}" =~ ^[a-f0-9]{64}$ &&
         "${QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256:-}" =~ ^[a-f0-9]{64}$ ]] \
        || die "provide both verified enrollment digests for a Clone hardware probe"
    fi
    prepare_floor_probe
    hardware_args=(--floor-probe "$IOS_FLOOR_PROBE")
    if (( audio_only )); then
      local -x QVOICE_IOS_CLONE_AUDIO_ONLY=1
      hardware_args+=(--audio-only)
    fi
    if [[ -n "$observation" ]]; then
      hardware_args+=(--observe "$observation")
      if [[ "$observation" == parity ]]; then
        local -x QWENVOICE_METAL4_PARITY=1
      else
        local -x QWENVOICE_METAL4_TIMING="$observation"
      fi
    fi
    (( endurance == 0 )) || hardware_args+=(--endurance)
  fi
  (( no_publish == 0 )) || hardware_args+=(--memory-observations)
  [[ "$spec" == *:* ]] || spec="custom:speed:$spec"   # bare text → custom:speed:<text>
  require_diagnostic_clone_voice "$spec"
  local run_id
  run_id="ios-engine-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  # Pin one verified destination across build, install, launch and collection.
  local selected
  selected="$(resolve_device)" || die "cannot select the benchmark iPhone"
  local -x QVOICE_IOS_DEVICE_ID="$selected"
  python3 "$ROOT_DIR/scripts/lib/ios_coredevice_probe.py" status --device "$selected" >&2 \
    || die "the iPhone must answer before a benchmark"
  local artifacts="$QVOICE_ARTIFACTS_IOS/engine-bench/$run_id"
  local dest="$artifacts/device-diagnostics"
  [[ ! -e "$dest" && ! -L "$dest" ]] || die "engine diagnostics already exist"
  mkdir -p "$artifacts"

  if [[ -n "$IOS_FLOOR_PROBE$memory_profile$raw_limit" ]]; then
    QVOICE_IOS_BUILD_LOG_MIRROR="$artifacts/device-build.log" cmd_build --optimized --device-diagnostics
  else
    QVOICE_IOS_BUILD_LOG_MIRROR="$artifacts/device-build.log" cmd_build --optimized
  fi
  cmd_install
  capture_benchmark_source "$artifacts"
  snapshot_device_process_exit_baseline "$artifacts/system-crashes-before"
  export QVOICE_LAUNCH_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_TAKE_INDEX=1
  QVOICE_MAC_BENCH_CELL="$(device_benchmark_cell "$spec")"
  export QVOICE_MAC_BENCH_CELL
  export QWENVOICE_NATIVE_TELEMETRY_MODE=verbose
  local launched_run_id
  DEVICE_LAUNCH_JSON="$artifacts/launch.json"
  launched_run_id="$(cmd_launch "$spec" | tail -1)"
  DEVICE_LAUNCH_JSON=""
  unset QVOICE_LAUNCH_RUN_ID QVOICE_MAC_BENCH_RUN_ID QVOICE_MAC_BENCH_TAKE_INDEX \
    QVOICE_MAC_BENCH_CELL QWENVOICE_NATIVE_TELEMETRY_MODE
  [[ "$launched_run_id" == "$run_id" ]] || die "device launch returned the wrong run ID"
  local dev target_pid=""
  dev="$(resolve_device)"
  target_pid="$(read_devicectl_launch_pid "$artifacts/launch.json" 2>/dev/null || true)"
  rm -f "$artifacts/launch.json"
  [[ "$target_pid" =~ ^[0-9]+$ ]] \
    || { warn "bench launch returned no exact PID; an early process exit is detected only at the timeout"; target_pid=""; }

  local timeout="${QVOICE_IOS_BENCH_TIMEOUT:-$bench_timeout}"
  note "waiting for device-diagnostics sentinel (runID=$run_id, timeout=${timeout}s)…"
  local sentinel="" wait_status=0
  sentinel="$({ wait_device_diagnostics_sentinel "$run_id" "$timeout" "$dest" "$dev" "$target_pid"; })" \
    || wait_status=$?
  if (( wait_status == 27 )); then
    die "bench process $target_pid exited without writing its sentinel ($(describe_device_process_exit "$artifacts" "$artifacts/system-crashes-before")); partial diagnostics in $dest"
  fi
  (( wait_status == 0 )) && [[ -n "$sentinel" && -f "$sentinel" ]] \
    || die "No diagnostics sentinel after ${timeout}s (run $run_id). Check the connection and review partial evidence before retrying."

  if [[ ! -f "$(dirname "$sentinel")/engine/generations.jsonl" ]]; then
    ( cmd_pull "$dest" --subtree engine --subtree app ) >/dev/null \
      || warn "bench: could not pull the engine and app telemetry"
  fi
  # The summarizer reads <dir>/engine/generations.jsonl: this run's, beside its sentinel.
  local diag; diag="$(run_diagnostics_dir "$dest" "$sentinel")"

  note "── device diagnostics result ──────────────────"
  # Heredoc (quoted delimiter) so the Python body needs no shell-quote escaping.
  python3 - "$sentinel" <<'PY' >&2 || true
import json, sys
r = json.load(open(sys.argv[1]))
def num(x): return x if isinstance(x, (int, float)) else 0.0
print("  status   :", r.get("status"))
print("  mode     :", r.get("mode"), "/", r.get("variant"))
print("  model    :", r.get("modelID"))
if r.get("enduranceSeconds") is not None:
    print("  completed: %d takes in %.1fs" % (len(r.get("takes") or []), num(r.get("enduranceSeconds"))))
if r.get("status") == "ok":
    print("  audio    : %.2fs   wall %.2fs   rtf %.2f (wall/audio, lower is faster)"
          % (num(r.get("durationSeconds")), num(r.get("wallSeconds")), num(r.get("realtimeFactor"))))
    print("  finish   :", r.get("finishReason"))
else:
    print("  failure  :", r.get("failureCode") or "see local diagnostics")
for e in r.get("interruptions") or []:
    print("  ⚠ interruption: %s at t=%.1fs" % (e.get("type"), (e.get("atMS") or 0) / 1000.0))
print("  device   :", r.get("deviceModel"), r.get("systemName"), r.get("systemVersion"))
PY
  report_clone_consent_advice "$sentinel" failureCode

  note "── telemetry summary (engine decode / RTF / audioQC / RAM) ──"
  require_uninterrupted_success_sentinel "$sentinel" \
    || die "device benchmark generation failed or was interrupted"
  pull_app_crash_reports "$artifacts/crash-after" || return 1
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" ios-engine \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --run-id "$run_id" --sentinel "$sentinel" --diagnostics "$diag" --crash-diagnostics "$artifacts/crash-after" \
    ${hardware_args[@]+"${hardware_args[@]}"} --defer-record ${label:+--label "$label"} \
    || die "device benchmark passed but evidence validation failed; artifacts are preserved in $artifacts"
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "$diag" \
    --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" \
    --engine-only ${label:+--label "$label"} >&2 \
    || die "strict frozen telemetry summary failed for runID=$run_id"
  if (( no_publish )); then
    note "bench PASS (local, history unchanged) · $artifacts"
    return 0
  fi
  record_benchmark_history "$artifacts" >/dev/null \
    || die "device benchmark history publication failed"
  note "bench PASS · $artifacts"
}

cmd_crashes() {
  local test_mode=0 fail_on_crash=0 app_baseline="" system_baseline="" artifacts_dir=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --test) test_mode=1; shift ;;
      --fail-on-crash) fail_on_crash=1; shift ;;
      --app-baseline) app_baseline="${2:-}"; shift 2 ;;
      --system-baseline) system_baseline="${2:-}"; shift 2 ;;
      --artifacts) artifacts_dir="${2:-}"; shift 2 ;;
      *) die "unknown crashes flag: $1 (try [--test] [--fail-on-crash])" ;;
    esac
  done
  local dev; dev="$(resolve_device)"

  if [[ $test_mode -eq 1 ]]; then
    note "crash-lane self-test: deliberately crashing the purpose-built diagnostics app…"
    cmd_build --device-diagnostics-crash-test
    cmd_install >/dev/null
    xcrun devicectl device process launch --device "$dev" --terminate-existing \
      -e '{"QWENVOICE_DEBUG":"1","QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC":"custom:speed:Crash diagnostics self-test.","QVOICE_IOS_DEVICE_DIAGNOSTICS_CRASH_TEST":"1","QVOICE_IOS_DEVICE_RUN_ID":"ios-crash-self-test"}' \
      "$BUNDLE_ID" >&2 || true
    sleep 4
    note "relaunching so IOSCrashObserver receives + writes the prior crash payload…"
    xcrun devicectl device process launch --device "$dev" --terminate-existing "$BUNDLE_ID" >&2 || true
    sleep 6
  fi

  local dest
  dest="$QVOICE_ARTIFACTS_DIAGNOSTICS/ios/crashes/$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  [[ ! -e "$dest" && ! -L "$dest" ]] || die "crash diagnostics already exist"
  pull_app_crash_reports "$dest" || die "could not pull crash reports"
  local crash_dir="$dest/crashes"
  local new_app_crashes=0
  if [[ -n "$crash_dir" ]]; then
    local f base_crash_dir=""
    [[ -z "$app_baseline" ]] || base_crash_dir="$(find "$app_baseline" -type d -name crashes 2>/dev/null | head -1 || true)"
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      if [[ -z "$base_crash_dir" || ! -e "$base_crash_dir/$(basename "$f")" ]]; then
        new_app_crashes=$((new_app_crashes + 1))
      fi
    done < <(find "$crash_dir" -maxdepth 1 -type f 2>/dev/null | sort)
  fi

  local system_crash_class="no-report"
  if [[ -n "$system_baseline" && -d "$system_baseline" ]]; then
    local sys_out="${artifacts_dir:-$dest}"
    if ! system_crash_class="$(classify_device_process_exit "$sys_out" "$system_baseline" 2>/dev/null)"; then
      if (( fail_on_crash )); then
        die "could not evaluate systemCrashLogs delta against $system_baseline"
      fi
      system_crash_class="unclassified"
    fi
  fi

  if [[ -z "$crash_dir" ]] || [[ -z "$(find "$crash_dir" -maxdepth 1 -type f 2>/dev/null | head -1)" ]]; then
    note "no crash payloads in the pulled diagnostics — nothing to symbolicate."
  else
    note "── crash payloads ($crash_dir) ──"
    find "$crash_dir" -maxdepth 1 -type f | sort

    local dsym="$QVOICE_SYMBOLS_IOS/Vocello.app.dSYM"
    if [[ ! -d "$dsym" ]]; then
      warn "no preserved dSYM at $dsym — run '$0 build' to enable symbolication."
    else
      note "── symbolication (optional xcsym when on PATH; otherwise Xcode Organizer) ──"
      local f
      for f in "$crash_dir"/*; do
        [[ -f "$f" ]] || continue
        if command -v xcsym >/dev/null 2>&1; then
          xcsym crash "$f" --dsym "$dsym" 2>&1 || warn "xcsym failed on $(basename "$f")"
        else
          warn "xcsym not on PATH — use Xcode Organizer, or consult the axiom:axiom-tools skill before installing xcsym:"
          warn "  xcsym crash \"$f\" --dsym \"$dsym\""
        fi
      done
    fi
  fi

  if (( fail_on_crash )); then
    if (( new_app_crashes > 0 )); then
      die "crash delta failed: $new_app_crashes new app crash payload(s) in $crash_dir"
    fi
    if [[ "$system_crash_class" != "no-report" ]]; then
      die "crash delta failed: systemCrashLogs delta classified as '$system_crash_class'"
    fi
  fi
}

# debug [spec]: build+install the get-task-allow build, then an attached console launch
# and the exact LLDB attach command. The LLDB session itself is interactive (paste it, or
# use Xcode → Debug → Attach to Process).
# Burns-in safe (headless/locked works).
cmd_debug() {
  local spec="${1:-}"
  # Rebuild immediately before provenance capture so source/toolchain metadata
  # cannot be paired with an older installed profiling binary.
  cmd_build
  cmd_install >/dev/null
  local dev; dev="$(resolve_device)"
  note "debug: get-task-allow build installed on $dev — LLDB-attachable."
  note "  lldb"
  note "  (lldb) process attach --name Vocello --device $dev"
  note "  (or Xcode → Debug → Attach to Process)"
  if [[ -n "$spec" ]]; then
    note "attached launch — Ctrl-C to detach"
    cmd_console "$spec"
  else
    note "attached launch (console) — Ctrl-C to detach"
    cmd_console
  fi
}

# logs [spec]: attached launch teeing the app's stdout/stderr to a retained, greppable
# file under the governed diagnostics root (device-diagnostics/QVoiceiOSApp prints + engine signposts).
# Replaces the ephemeral `console` stream with a saved log. Burns-in safe (headless).
cmd_logs() {
  local spec="custom:speed:Log capture device diagnostics."
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --voice-id) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${2:-}"; shift 2 ;;
      --voice-id=*) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${1#*=}"; shift ;;
      *) spec="$1"; shift ;;
    esac
  done
  [[ "$spec" == *:* ]] || spec="custom:speed:$spec"
  require_diagnostic_clone_voice "$spec"
  local dev; dev="$(resolve_device)"
  local run_id
  run_id="ios-logs-$(date +%Y%m%d-%H%M%S)"
  local out="$QVOICE_ARTIFACTS_DIAGNOSTICS/ios/logs/${run_id}.log"
  mkdir -p "$(dirname "$out")"
  note "capturing attached launch logs → $out (Ctrl-C to stop)"
  local env_json
  env_json="$(device_diagnostics_env_json "$spec" "$run_id")"
  xcrun devicectl device process launch --device "$dev" --console --terminate-existing \
    -e "$env_json" "$BUNDLE_ID" 2>&1 | tee "$out"
  note "saved $out"
}

# profile_instrument_args KIND
# Sets PROFILE_INSTRUMENT_ARGS, the xctrace record instrument arguments of a
# profile KIND (cpu|memory|metal|witness), and PROFILE_CAPTURE_INSTRUMENTS, the
# capture label publication checks. CPU/memory record CPU Profiler + os_signpost;
# memory adds Allocations + VM Tracker through Apple's Allocations template
# (automatic VM snapshots disabled, audit #51); metal records Metal System Trace
# + os_signpost (DW-04); witness records os_signpost alone (audit #50).
profile_instrument_args() {
  local kind="$1" cpu_instrument="CPU Profiler"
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

# require_ios_profile_instruments
# Refuses, before any build or launch, a profile whose PROFILE_INSTRUMENT_ARGS
# name a template or instrument this Xcode's xctrace does not list.
require_ios_profile_instruments() {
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

# record_until_take_ends XCTRACE_PID RUN_ID DEST DEVICE TRACE PREDICTED
# The app never exits after its take, so a profile used to record the idle app
# to the time limit (audit #52). While xctrace (XCTRACE_PID, a child of this
# shell) records, this polls the take's small sentinel and, once it exists,
# stops the recording with SIGINT, which saves the trace as a Stop does. The
# first probe lands at PREDICTED seconds, the take's predicted end, and later
# ones every few seconds (device_poll_step, audit #87), so no devicectl copy
# competes with most of the profiled take. Returns xctrace's status, with the
# 54 it exits after that SIGINT accepted as 0 only when this stop sent it and
# TRACE was saved.
record_until_take_ends() {
  local xctrace_pid="$1" run_id="$2" dest="$3" dev="$4" trace="$5" predicted="$6"
  local recorded=0 stopped_early=0 tracer_status=0 step probes=0
  while kill -0 "$xctrace_pid" >/dev/null 2>&1; do
    step="$(device_poll_step "$probes" "$predicted")"
    probes=$((probes + 1))
    sleep "$step"
    recorded=$((recorded + step))
    kill -0 "$xctrace_pid" >/dev/null 2>&1 || break
    probe_device_sentinel "$run_id" "$dest" "$dev" || true
    if [[ -n "$(find "$dest" -type f -path "*/${run_id}/device-diagnostics-done.json" 2>/dev/null | head -1)" ]]; then
      note "take finished after ~${recorded}s of recording; stopping the trace"
      stopped_early=1
      kill -INT "$xctrace_pid" >/dev/null 2>&1 || true
      break
    fi
  done
  wait "$xctrace_pid" || tracer_status=$?
  if (( stopped_early == 1 && tracer_status == 54 )) && [[ -d "$trace" ]]; then
    tracer_status=0
  fi
  return "$tracer_status"
}

# profile [--kind cpu|memory|metal|witness] [--no-publish] [--keep-trace] [--allow-dirty] [--voice-id ID] [--seed N] [spec]:
# record an Instruments/xctrace trace while device diagnostics runs on-device (burns-in safe —
# headless, screen dark). Mirrors macOS `macos_test.sh profile`: clean tree required unless
# --allow-dirty, quiet Mac host required, multi-take defaults (1c+3w for cpu/witness, 1c+1w for
# metal, 1c for memory), keptByDefault retention for memory and metal traces, and per-kind
# matrixHash separation.
cmd_profile() {
  local kind="cpu"
  local spec=""
  local keep_trace=0 allow_dirty=0 no_publish=0
  local profile_seed=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --kind) kind="${2:-}"; shift 2 ;;
      --kind=*) kind="${1#*=}"; shift ;;
      --keep-trace) keep_trace=1; shift ;;
      --no-publish) no_publish=1; keep_trace=1; shift ;;
      --allow-dirty) allow_dirty=1; shift ;;
      --voice-id) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${2:-}"; shift 2 ;;
      --voice-id=*) export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="${1#*=}"; shift ;;
      --seed) profile_seed="${2:-}"; shift 2 ;;
      --seed=*) profile_seed="${1#*=}"; shift ;;
      -*) die "unknown profile flag: $1 (try --kind cpu|memory|metal|witness [--no-publish] [--keep-trace] [--allow-dirty] [--voice-id ID] [--seed N])" ;;
      *) [[ -z "$spec" ]] || die "profile accepts one generation spec"; spec="$1"; shift ;;
    esac
  done
  case "$kind" in cpu|memory|metal|witness) ;; *) die "profile kind must be cpu, memory, metal or witness" ;; esac
  if (( allow_dirty == 0 )) \
    && [[ -n "$(git -C "$ROOT_DIR" status --porcelain=v1 --untracked-files=all 2>/dev/null)" ]]; then
    die "profile needs a clean tree; commit first, or pass --allow-dirty for an exploratory profile"
  fi
  if [[ -n "$profile_seed" && ! "$profile_seed" =~ ^[0-9]+$ ]]; then
    die "--seed must be an unsigned integer"
  fi
  spec="${spec:-custom:speed:Profile device diagnostics.}"
  [[ "$spec" == *:* ]] || spec="custom:speed:$spec"
  python3 "$ROOT_DIR/scripts/lib/profile_trace_retention.py" preflight \
    --root "$ROOT_DIR" --kind "$kind" >/dev/null \
    || die "profile disk-space preflight failed before launching the target"
  require_diagnostic_clone_voice "$spec"
  require_team
  profile_instrument_args "$kind"
  local -a instrument_args=("${PROFILE_INSTRUMENT_ARGS[@]}")
  local capture_instruments="$PROFILE_CAPTURE_INSTRUMENTS"
  local duration="${QVOICE_IOS_PROFILE_DURATION:-90}"
  [[ "$kind" != "memory" ]] || duration="${QVOICE_IOS_MEMORY_PROFILE_DURATION:-180}"
  [[ "$kind" != "metal" ]] || duration="${QVOICE_IOS_METAL_PROFILE_DURATION:-120}"
  local default_warm_takes=3
  if [[ "$kind" == "memory" ]]; then
    default_warm_takes=0
  elif [[ "$kind" == "metal" ]]; then
    default_warm_takes=1
  fi
  local warm_takes="${QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES:-$default_warm_takes}"
  if [[ -z "$profile_seed" && "$kind" == "witness" ]]; then
    profile_seed="19790615"
  fi
  local tracer_start_timeout="${QVOICE_IOS_PROFILE_START_TIMEOUT:-30}"
  local predicted_take="${QVOICE_IOS_PROFILE_PREDICTED_SECONDS:-10}"
  [[ "$duration" =~ ^[1-9][0-9]*$ ]] || die "the selected iOS profile duration must be a positive whole number of seconds"
  [[ "$tracer_start_timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_IOS_PROFILE_START_TIMEOUT must be a positive whole number of seconds"
  [[ "$predicted_take" =~ ^[0-9]+$ ]] \
    || die "QVOICE_IOS_PROFILE_PREDICTED_SECONDS must be a whole number of seconds"
  [[ "$warm_takes" =~ ^[0-8]$ ]] \
    || die "QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES must be a whole number from 0 to 8"
  local dev; dev="$(resolve_device)"
  command -v xctrace >/dev/null 2>&1 \
    || die "xctrace not found — install Xcode and use Instruments for native profiling"
  require_ios_profile_instruments
  local xctrace_dev
  xctrace_dev="$(resolve_xctrace_device "$dev")"

  local run_id
  run_id="ios-${kind}-profile-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_IOS/profiles/$run_id"
  mkdir -p "$artifacts"

  # Profiling evidence must describe the current checkout, not merely whatever
  # compatible app happens to remain in the persistent device cache.
  QVOICE_IOS_BUILD_LOG_MIRROR="$artifacts/device-build.log" cmd_build --optimized
  cmd_install >/dev/null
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
  local launch_json="$artifacts/launch.json"
  local dest="$artifacts/device-diagnostics"
  capture_benchmark_source "$artifacts"

  local target_pid="" xctrace_pid="" cleanup_command=""
  PROFILE_TRACE_ACTIVE=1
  PROFILE_TRACE_PUBLISHED=0
  PROFILE_TRACE_KIND="$kind"
  PROFILE_TRACE_PHASE="target-launch"
  PROFILE_TRACE_ARTIFACTS="$artifacts"
  PROFILE_TRACE_PATH="$trace"
  PROFILE_TRACE_XCTRACE_PID=""
  PROFILE_TRACE_DEVICE_CLEANUP=""
  trap profile_failure_cleanup EXIT

  local profile_label="instrument-${kind}-profile"
  note "profile: kind=$kind, instruments='$capture_instruments', takes=1c+${warm_takes}w, ${duration}s, device=$(redact_device_id "$dev") (exact suspended PID)"
  local env_json
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_TAKE_INDEX=1
  QVOICE_MAC_BENCH_CELL="$(device_benchmark_cell "$spec")"
  export QVOICE_MAC_BENCH_CELL
  local previous_telemetry_mode="${QWENVOICE_NATIVE_TELEMETRY_MODE:-}"
  local previous_warm_takes="${QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES:-}"
  local previous_seed="${QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED:-}"
  export QWENVOICE_NATIVE_TELEMETRY_MODE=verbose
  export QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES="$warm_takes"
  [[ -z "$profile_seed" ]] || export QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED="$profile_seed"
  env_json="$(device_diagnostics_env_json "$spec" "$run_id")"
  if [[ -n "$previous_telemetry_mode" ]]; then
    export QWENVOICE_NATIVE_TELEMETRY_MODE="$previous_telemetry_mode"
  else
    unset QWENVOICE_NATIVE_TELEMETRY_MODE
  fi
  if [[ -n "$previous_warm_takes" ]]; then
    export QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES="$previous_warm_takes"
  else
    unset QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES
  fi
  if [[ -n "$previous_seed" ]]; then
    export QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED="$previous_seed"
  else
    unset QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED
  fi
  unset QVOICE_MAC_BENCH_RUN_ID QVOICE_MAC_BENCH_TAKE_INDEX QVOICE_MAC_BENCH_CELL
  PROFILE_TRACE_PHASE="final-disk-preflight"
  python3 "$ROOT_DIR/scripts/lib/profile_trace_retention.py" preflight \
    --root "$ROOT_DIR" --kind "$kind" >/dev/null \
    || die "profile disk-space preflight failed after build/install and before target launch"
  # A long rebuild/install can change the CoreDevice-to-Instruments route. Resolve
  # it again at the point of use rather than trusting the earlier fail-fast probe.
  xctrace_dev="$(resolve_xctrace_device "$dev")"
  PROFILE_TRACE_PHASE="target-launch"
  xcrun devicectl device process launch --device "$dev" --terminate-existing --start-stopped \
    -e "$env_json" --json-output "$launch_json" "$BUNDLE_ID" \
    >"$artifacts/launch.log" 2>&1 \
    || die "could not launch the profiling target suspended (see $artifacts/launch.log)"
  target_pid="$(python3 - "$launch_json" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
def find(value):
    if isinstance(value, dict):
        for key, child in value.items():
            if key == "processIdentifier" and isinstance(child, int):
                return child
        for child in value.values():
            if (found := find(child)) is not None:
                return found
    elif isinstance(value, list):
        for child in value:
            if (found := find(child)) is not None:
                return found
    return None
pid = find(payload)
if pid is None:
    raise SystemExit(1)
print(pid)
PY
)" || die "devicectl launch result did not contain the exact target PID"
  [[ "$target_pid" =~ ^[0-9]+$ ]] || die "invalid profiling target PID"
  printf -v cleanup_command \
    'xcrun devicectl device process terminate --device %q --pid %q --quiet >/dev/null 2>&1 || true' \
    "$dev" "$target_pid"
  PROFILE_TRACE_DEVICE_CLEANUP="$cleanup_command"
  note "device diagnostics suspended (runID=$run_id pid=$target_pid); attaching Instruments"
  PROFILE_TRACE_PHASE="trace-recording"
  xcrun xctrace record --device "$xctrace_dev" "${instrument_args[@]}" \
    --attach "$target_pid" --time-limit "${duration}s" --no-prompt --output "$trace" \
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
    if (( SECONDS >= tracer_start_deadline )); then
      kill "$xctrace_pid" >/dev/null 2>&1 || true
      wait "$xctrace_pid" >/dev/null 2>&1 || true
      die "xctrace did not report tracing startup within ${tracer_start_timeout}s"
    fi
    sleep 0.1
  done
  if (( tracer_started == 0 )); then
    wait "$xctrace_pid" >/dev/null 2>&1 || true
    die "xctrace exited before reporting tracing startup"
  fi
  xcrun devicectl device process resume --device "$dev" --pid "$target_pid" \
    >"$artifacts/resume.log" 2>&1 \
    || { kill "$xctrace_pid" >/dev/null 2>&1 || true; die "could not resume the profiled target"; }
  # Stop the recording once the take ends, first probing at its predicted end.
  local tracer_status=0
  record_until_take_ends "$xctrace_pid" "$run_id" "$dest" "$dev" "$trace" "$predicted_take" \
    || tracer_status=$?
  (( tracer_status == 0 )) || die "xctrace failed (status $tracer_status; see $artifacts/xctrace.log)"
  xctrace_pid=""
  PROFILE_TRACE_XCTRACE_PID=""
  [[ -d "$trace" ]] || die "no trace produced at $trace"
  PROFILE_TRACE_PHASE="trace-export"
  xcrun xctrace export --input "$trace" --toc --output "$toc" \
    >"$artifacts/xctrace-export.log" 2>&1 \
    || die "trace table-of-contents validation failed (see $artifacts/xctrace-export.log)"
  [[ -s "$toc" ]] || die "trace table-of-contents export is empty"

  local sentinel
  PROFILE_TRACE_PHASE="generation-validation"
  # The take has ended (or the capture window has): probe at once, no 10 s
  # sleep first (audit #52).
  sentinel="$({ wait_device_diagnostics_sentinel "$run_id" "$duration" "$dest" "$dev" "" 0; })" \
    || die "profiled generation did not produce a success sentinel"
  require_uninterrupted_success_sentinel "$sentinel" \
    || die "profiled generation failed or was interrupted"
  local diag; diag="$(run_diagnostics_dir "$dest" "$sentinel")"
  PROFILE_TRACE_PHASE="evidence-validation"
  pull_app_crash_reports "$artifacts/crash-after" || return 1
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" ios-profile \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --run-id "$run_id" --sentinel "$sentinel" --diagnostics "$diag" --crash-diagnostics "$artifacts/crash-after" \
    --trace "$trace" --toc "$toc" --template "$capture_instruments" --duration "$duration" \
    --target-process Vocello --target-pid "$target_pid" --profile-kind "$kind" --defer-record \
    --retention-policy "$retention_policy" --summary-artifact "$profile_summary" \
    --label "$profile_label" \
    || die "profile passed but evidence validation failed; artifacts are preserved in $artifacts"
  note "── telemetry for the profiled run ──"
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "$diag" \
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
  python3 "$ROOT_DIR/scripts/lib/profile_trace_retention.py" finalize-success \
    --root "$ROOT_DIR" --platform ios --kind "$kind" \
    --artifact-dir "$artifacts" --trace "$trace" --policy "$retention_policy" \
    --summary-artifact "$profile_summary" "${proof_args[@]}" \
    || die "profile raw-trace retention finalization failed; inspect the retained evidence"
  (( no_publish == 0 )) || note "validated local profile, history unchanged · $artifacts"
  eval "$cleanup_command"
  trap - EXIT
  PROFILE_TRACE_ACTIVE=0
  PROFILE_TRACE_DEVICE_CLEANUP=""
  if [[ "$retention_policy" != "summaryOnly" ]]; then
    note "trace retained ($retention_policy) → $trace"
    note "analyze: open in Instruments, or use optional: xcprof analyze \"$trace\""
    printf '%s\n' "$trace"
  else
    note "validated summary → $profile_summary"
    note "raw trace removed after successful history publication (use --keep-trace to retain one)"
    printf '%s\n' "$profile_summary"
  fi
}

# memory --voice-id ID [--no-publish] [--label ID]: one persistent physical-device process executes the
# fixed Custom→Design→Clone Speed/medium plan, three retained takes per mode. This is a
# retention/pressure qualification record, not an Instruments trace; use `profile --kind memory`
# for Allocations + VM Tracker. The runner writes one terminal sentinel only after all nine takes.
cmd_memory() {
  local no_publish=0
  require_team
  local label="memory-qualification" voice_id=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-publish) no_publish=1; shift ;;
      --label) label="${2:-}"; shift 2 ;;
      --label=*) label="${1#*=}"; shift ;;
      --voice-id) voice_id="${2:-}"; shift 2 ;;
      --voice-id=*) voice_id="${1#*=}"; shift ;;
      *) die "memory accepts only --voice-id SAVED_VOICE_ID, --label ID and --no-publish" ;;
    esac
  done
  validate_benchmark_label "$label"
  [[ -n "$voice_id" ]] || die "memory qualification requires --voice-id <exact-prepared-saved-voice-id>"
  if [[ -n "${QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256+x}${QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256+x}" ]]; then
    (( no_publish )) || die "pinned local memory observations require --no-publish"
    [[ "${QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256:-}" =~ ^[a-f0-9]{64}$ &&
       "${QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256:-}" =~ ^[a-f0-9]{64}$ ]] \
      || die "set both verified enrollment digests for a pinned memory run"
  fi
  local dev env_json
  dev="$(resolve_device)" || die "cannot select the memory qualification iPhone"
  [[ -n "$dev" ]] || die "memory qualification requires a reachable iPhone"
  local -x QVOICE_IOS_DEVICE_ID="$dev"
  local policy="$ROOT_DIR/config/memory-qualification-policy.json"
  [[ -f "$policy" ]] || die "memory qualification policy is missing: $policy"
  local run_id
  run_id="ios-memory-qualification-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_IOS/memory/$run_id"
  local dest="$artifacts/device-diagnostics"
  local launch_json="$artifacts/launch.json"
  local timeout="${QVOICE_IOS_MEMORY_TIMEOUT:-900}"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || die "QVOICE_IOS_MEMORY_TIMEOUT must be a positive whole number of seconds"
  [[ ! -e "$artifacts" && ! -L "$artifacts" ]] || die "memory results already exist"
  mkdir -p "$artifacts"
  local plan_json
  plan_json="$(python3 -c '
import json, sys
p = json.load(open(sys.argv[1]))
keys = ("schemaVersion", "policyID", "modes", "variant", "length", "repetitionsPerMode", "seed")
plan = {key: p[key] for key in keys}
plan["runID"] = sys.argv[2]
print(json.dumps(plan, sort_keys=True, separators=(",", ":")))' "$policy" "$run_id")" \
    || die "could not construct the bounded memory qualification plan"

  cmd_build --optimized
  cmd_install >/dev/null
  capture_benchmark_source "$artifacts"
  export QVOICE_IOS_DEVICE_MEMORY_QUALIFICATION_SPEC="$plan_json"
  export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="$voice_id"
  export QVOICE_IOS_DEVICE_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  export QWENVOICE_NATIVE_TELEMETRY_MODE=verbose
  env_json="$(QV_RUNID="$run_id" python3 -c '
import json, os
keys = (
    "QVOICE_IOS_DEVICE_MEMORY_QUALIFICATION_SPEC",
    "QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID",
    "QVOICE_IOS_DEVICE_RUN_ID",
    "QVOICE_MAC_BENCH_RUN_ID",
    "QWENVOICE_NATIVE_TELEMETRY_MODE",
)
env = {"QWENVOICE_DEBUG": "1", **{key: os.environ[key] for key in keys}}
for key in ("QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256",
            "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256"):
    if key in os.environ:
        env[key] = os.environ[key]
print(json.dumps(env, sort_keys=True))')"
  note "memory qualification: one process, Custom→Design→Clone, 3 retained takes per mode"
  snapshot_device_process_exit_baseline "$artifacts/system-crashes-before"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" --json-output "$launch_json" "$BUNDLE_ID" >"$artifacts/launch.log" 2>&1 \
    || die "could not launch the memory qualification plan (see $artifacts/launch.log)"
  local target_pid
  target_pid="$(read_devicectl_launch_pid "$launch_json")" \
    || die "memory qualification launch did not return its exact process PID"
  [[ "$target_pid" =~ ^[0-9]+$ ]] || die "memory qualification returned an invalid process PID"
  local cleanup_command
  printf -v cleanup_command \
    'xcrun devicectl device process terminate --device %q --pid %q --quiet >/dev/null 2>&1 || true' \
    "$dev" "$target_pid"
  # shellcheck disable=SC2064  # expanded now on purpose: the %q-quoted device and PID are fixed at arm time
  trap "$cleanup_command" EXIT
  unset QVOICE_IOS_DEVICE_MEMORY_QUALIFICATION_SPEC \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID QVOICE_IOS_DEVICE_RUN_ID \
    QVOICE_MAC_BENCH_RUN_ID QWENVOICE_NATIVE_TELEMETRY_MODE

  local sentinel wait_status=0
  sentinel="$({ wait_memory_qualification_sentinel "$run_id" "$timeout" "$dest" "$dev" "$target_pid"; })" \
    || wait_status=$?
  if (( wait_status == 27 )); then
    die "memory qualification process exited before its terminal marker ($(describe_device_process_exit "$artifacts" "$artifacts/system-crashes-before")); no history was published (see $artifacts)"
  fi
  (( wait_status == 0 )) \
    || die "memory qualification failed or did not produce its PASS sentinel; no history was published (see $artifacts)"
  python3 - "$sentinel" <<'PY' \
    || die "memory qualification terminal sentinel is not a successful nine-take result"
import json, sys
record = json.load(open(sys.argv[1]))
takes = record.get("takes") or []
expected_modes = ["custom"] * 3 + ["design"] * 3 + ["clone"] * 3
expected_cells = [
    f"{mode}/speed/medium/retained#{repetition}"
    for mode in ("custom", "design", "clone")
    for repetition in range(3)
]
if record.get("status") != "pass" or len(takes) != 9:
    raise SystemExit(1)
if [take.get("mode") for take in takes] != expected_modes:
    raise SystemExit(2)
if [take.get("takeIndex") for take in takes] != list(range(1, 10)):
    raise SystemExit(3)
if [take.get("cell") for take in takes] != expected_cells:
    raise SystemExit(4)
PY
  local diag; diag="$(run_diagnostics_dir "$dest" "$sentinel")"
  local output_dir
  output_dir="$(dirname "$sentinel")/outputs"
  local -a optional_evidence=()
  (( no_publish == 0 )) || optional_evidence+=(--memory-observations)
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" memory-qualification \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --platform ios --run-id "$run_id" --results "$sentinel" --diagnostics "$diag" \
    --output-dir "$output_dir" --label "$label" --defer-record ${optional_evidence[@]+"${optional_evidence[@]}"} \
    || die "memory sequence passed but qualification failed; artifacts are preserved in $artifacts"
  python3 "$ROOT_DIR/scripts/check_marking_peak_equality.py" \
    "$artifacts/benchmark-evidence.json" --require-metal4-events --sidecar-dir "$diag/engine" \
    >"$artifacts/marking-peak-equality.txt" 2>&1 \
    || die "marking peak equality gate failed (see $artifacts/marking-peak-equality.txt)"
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "$diag" \
    --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" \
    --engine-only --label "$label" >"$artifacts/summary.txt" 2>&1 \
    || die "memory qualification evidence was valid but its frozen summary failed"
  if (( no_publish )); then
    python3 "$ROOT_DIR/scripts/benchmark_history.py" validate-local --artifact-dir "$artifacts" >/dev/null \
      || die "memory qualification local validation failed"
    note "validated local memory result, history unchanged · $artifacts"
  else
    record_benchmark_history "$artifacts" >/dev/null \
      || die "memory qualification history publication failed"
  fi
  eval "$cleanup_command"
  trap - EXIT
  note "memory qualification PASS · $artifacts"
}

# clone-conditioning [--label ID]: run two clone generations in one exact app process.
# Take 1 uses the canonical saved voice with its transcript; take 2 uses an exact
# purpose-owned audio copy without a sidecar or prepared voice ID. This is a local
# semantic acceptance lane and deliberately never publishes benchmark history.
cmd_clone_conditioning() {
  require_team
  local label="clone-conditioning" timeout="${QVOICE_IOS_CLONE_CONDITIONING_TIMEOUT:-900}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --label) label="${2:-}"; shift 2 ;;
      --label=*) label="${1#*=}"; shift ;;
      *) die "clone-conditioning accepts only --label ID" ;;
    esac
  done
  validate_benchmark_label "$label"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_IOS_CLONE_CONDITIONING_TIMEOUT must be a positive whole number of seconds"

  local run_id
  run_id="ios-clone-conditioning-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_IOS/clone-conditioning/$run_id"
  local dest="$artifacts/device-diagnostics"
  local launch_json="$artifacts/launch.json"
  mkdir -p "$artifacts"

  cmd_build --optimized --device-diagnostics
  cmd_install >/dev/null
  capture_benchmark_source "$artifacts"
  rm -rf "$dest"

  local dev env_json target_pid cleanup_command sentinel diag output_dir
  dev="$(resolve_device)"
  export QVOICE_IOS_DEVICE_CLONE_CONDITIONING_ACCEPTANCE=1
  export QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID="$MAC_TEST_CLONE_VOICE_NAME"
  export QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256="$MAC_TEST_CLONE_REF_SHA256"
  export QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256="$MAC_TEST_CLONE_REF_TRANSCRIPT_SHA256"
  export QVOICE_IOS_DEVICE_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  export QWENVOICE_NATIVE_TELEMETRY_MODE=verbose
  env_json="$(python3 -c '
import json, os
keys = (
    "QVOICE_IOS_DEVICE_CLONE_CONDITIONING_ACCEPTANCE",
    "QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID",
    "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256",
    "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256",
    "QVOICE_IOS_DEVICE_RUN_ID",
    "QVOICE_MAC_BENCH_RUN_ID",
    "QWENVOICE_NATIVE_TELEMETRY_MODE",
)
print(json.dumps({"QWENVOICE_DEBUG": "1", **{key: os.environ[key] for key in keys}}, sort_keys=True))
')"
  note "clone-conditioning: transcript-backed then x-vector-only in one exact process"
  snapshot_device_process_exit_baseline "$artifacts/system-crashes-before"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" --json-output "$launch_json" "$BUNDLE_ID" >"$artifacts/launch.log" 2>&1 \
    || die "could not launch clone-conditioning acceptance (see $artifacts/launch.log)"
  target_pid="$(read_devicectl_launch_pid "$launch_json")" \
    || die "clone-conditioning launch did not return its exact process PID"
  [[ "$target_pid" =~ ^[0-9]+$ ]] || die "clone-conditioning returned an invalid process PID"
  printf -v cleanup_command \
    'xcrun devicectl device process terminate --device %q --pid %q --quiet >/dev/null 2>&1 || true' \
    "$dev" "$target_pid"
  # shellcheck disable=SC2064  # expanded now on purpose: the %q-quoted device and PID are fixed at arm time
  trap "$cleanup_command" EXIT
  unset QVOICE_IOS_DEVICE_CLONE_CONDITIONING_ACCEPTANCE \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256 \
    QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256 \
    QVOICE_IOS_DEVICE_RUN_ID QVOICE_MAC_BENCH_RUN_ID QWENVOICE_NATIVE_TELEMETRY_MODE

  local wait_status=0
  sentinel="$({ wait_clone_conditioning_sentinel "$run_id" "$timeout" "$dest" "$dev" "$target_pid"; })" \
    || wait_status=$?
  if (( wait_status == 27 )); then
    die "clone-conditioning process exited before its terminal marker ($(describe_device_process_exit "$artifacts" "$artifacts/system-crashes-before")); no PASS evidence was accepted (see $artifacts)"
  fi
  (( wait_status == 0 )) \
    || die "clone-conditioning acceptance failed; no PASS evidence was accepted (see $artifacts)"
  eval "$cleanup_command"
  trap - EXIT
  cmd_pull "$dest" >/dev/null 2>&1 || true

  diag="$(run_diagnostics_dir "$dest" "$sentinel")"
  output_dir="$(dirname "$sentinel")/outputs"
  python3 "$ROOT_DIR/scripts/check_ios_clone_conditioning.py" \
    --result "$sentinel" --diagnostics "$diag" --outputs "$output_dir" \
    --snapshot "$artifacts/benchmark-source.json" --crash-diagnostics "$dest" \
    --run-id "$run_id" --label "$label" \
    --expected-voice-id "$MAC_TEST_CLONE_VOICE_NAME" \
    --expected-audio-sha256 "$MAC_TEST_CLONE_REF_SHA256" \
    --expected-transcript-sha256 "$MAC_TEST_CLONE_REF_TRANSCRIPT_SHA256" \
    --output "$artifacts/clone-conditioning-validation.json" \
    || die "clone-conditioning evidence validation failed (see $artifacts)"
  note "clone-conditioning PASS · local evidence only · $artifacts"
}

# delivery-reliability --plan PLAN.json --script-file SCRIPT.txt
# Runs the schema-bound startup matrix in one diagnostics-compiled app process.
# The exact script is carried only by an ephemeral launch-spec file/environment
# value. Retained evidence contains its digest and character count.
cmd_delivery_reliability() {
  require_team
  local plan="" script_file="" timeout="${QVOICE_IOS_DELIVERY_RELIABILITY_TIMEOUT:-3600}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --plan) plan="${2:-}"; shift 2 ;;
      --plan=*) plan="${1#*=}"; shift ;;
      --script-file) script_file="${2:-}"; shift 2 ;;
      --script-file=*) script_file="${1#*=}"; shift ;;
      *) die "delivery-reliability accepts only --plan PLAN.json and --script-file SCRIPT.txt" ;;
    esac
  done
  [[ -f "$plan" ]] || die "delivery-reliability requires a readable --plan"
  [[ -f "$script_file" ]] || die "delivery-reliability requires a readable --script-file"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] \
    || die "QVOICE_IOS_DELIVERY_RELIABILITY_TIMEOUT must be a positive whole number of seconds"

  local run_id
  run_id="ios-startup-reliability-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$QVOICE_ARTIFACTS_DIAGNOSTICS/ios/startup-reliability/$run_id"
  local pulled="$artifacts/device-diagnostics"
  local launch_spec launch_json dev env_json target_pid="" cleanup_command="" wait_status=0
  mkdir -p "$artifacts"
  launch_spec="$(mktemp)"
  launch_json="$artifacts/launch.json"
  python3 "$ROOT_DIR/scripts/ios_startup_reliability.py" prepare \
    --plan "$plan" --script-file "$script_file" --run-id "$run_id" \
    --sanitized-output "$artifacts/sanitized-plan.json" --launch-output "$launch_spec" \
    || { rm -f "$launch_spec"; die "startup-reliability plan/script validation failed"; }

  cmd_build --optimized --device-diagnostics
  cmd_install >/dev/null
  snapshot_startup_reliability_crashes "$artifacts/crashes-before" \
    || { rm -f "$launch_spec"; die "could not establish the pre-run crash baseline"; }
  snapshot_startup_reliability_system_crashes "$artifacts/system-crashes-before" \
    || { rm -f "$launch_spec"; die "could not establish the pre-run systemCrashLogs baseline"; }
  rm -rf "$artifacts/system-crashes-before/pull"
  dev="$(resolve_device)"
  QVOICE_IOS_DEVICE_DELIVERY_RELIABILITY_SPEC="$(<"$launch_spec")"
  export QVOICE_IOS_DEVICE_DELIVERY_RELIABILITY_SPEC
  export QVOICE_IOS_DEVICE_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  export QWENVOICE_NATIVE_TELEMETRY_MODE=verbose
  env_json="$(python3 -c '
import json, os
keys = (
    "QVOICE_IOS_DEVICE_DELIVERY_RELIABILITY_SPEC",
    "QVOICE_IOS_DEVICE_RUN_ID",
    "QVOICE_MAC_BENCH_RUN_ID",
    "QWENVOICE_NATIVE_TELEMETRY_MODE",
)
print(json.dumps({"QWENVOICE_DEBUG": "1", **{key: os.environ[key] for key in keys}}, sort_keys=True))
')"
  unset QVOICE_IOS_DEVICE_DELIVERY_RELIABILITY_SPEC QVOICE_IOS_DEVICE_RUN_ID \
    QVOICE_MAC_BENCH_RUN_ID QWENVOICE_NATIVE_TELEMETRY_MODE
  rm -f "$launch_spec"

  note "startup reliability: schema-bound physical-device matrix (runID=$run_id)"
  xcrun devicectl device process launch --device "$dev" --terminate-existing \
    -e "$env_json" --json-output "$launch_json" "$BUNDLE_ID" \
    >"$artifacts/launch.log" 2>&1 \
    || die "could not launch startup-reliability diagnostics (see $artifacts/launch.log)"
  target_pid="$(read_devicectl_launch_pid "$launch_json")" \
    || die "startup-reliability launch did not return its exact process PID"
  # The launch response is needed only to bind the exact PID. Discard it before
  # collection so an OS tooling change cannot retain ephemeral launch input.
  rm -f "$launch_json"
  [[ "$target_pid" =~ ^[0-9]+$ ]] || die "startup-reliability returned an invalid process PID"
  printf -v cleanup_command \
    'xcrun devicectl device process terminate --device %q --pid %q --quiet >/dev/null 2>&1 || true' \
    "$dev" "$target_pid"
  # shellcheck disable=SC2064  # expanded now on purpose: the %q-quoted device and PID are fixed at arm time
  trap "$cleanup_command" EXIT

  set +e
  wait_startup_reliability_result "$run_id" "$timeout" "$pulled" "$dev" "$target_pid" >/dev/null
  wait_status=$?
  set -e
  local process_exited=0
  (( wait_status == 27 )) && process_exited=1
  # Forensics are mandatory even after a timeout, typed failure, or disconnected
  # device. Keep each collection best-effort so the first failure is not erased.
  pull_startup_reliability_run "$run_id" "$pulled" >"$artifacts/final-pull.log" 2>&1 || true
  if ! snapshot_startup_reliability_crashes "$artifacts/crashes-after"; then
    warn "could not establish the post-run crash snapshot"
    wait_status=26
  fi
  if ! snapshot_startup_reliability_system_crashes "$artifacts/system-crashes-after"; then
    warn "could not establish the post-run systemCrashLogs snapshot"
    wait_status=26
  elif ! collect_startup_reliability_system_crash_delta \
      "$artifacts/system-crashes-before" "$artifacts/system-crashes-after" \
      "$artifacts/system-crash-delta"; then
    warn "could not sanitize the system crash-log delta"
    wait_status=26
  elif python3 - "$artifacts/system-crash-delta/system-crash-summary.json" <<'PY'
import json, sys
raise SystemExit(0 if json.load(open(sys.argv[1], encoding="utf-8")).get("reports") else 1)
PY
  then
    warn "startup-reliability produced a correlated system crash-log delta"
    wait_status=25
  fi
  rm -rf "$artifacts/system-crashes-after/pull"
  local crash_delta
  crash_delta="$(comm -13 "$artifacts/crashes-before/hashes.txt" "$artifacts/crashes-after/hashes.txt" 2>/dev/null || true)"
  if [[ -n "$crash_delta" ]]; then
    printf '%s\n' "$crash_delta" >"$artifacts/new-crashes.txt"
    wait_status=25
  fi
  eval "$cleanup_command"
  trap - EXIT

  if (( process_exited == 1 )); then
    python3 "$ROOT_DIR/scripts/ios_startup_reliability.py" compose-process-exit \
      --plan "$plan" --artifact-dir "$pulled" --run-id "$run_id" \
      --output "$artifacts/startup-reliability-forensics.json" \
      || warn "could not compose the process-exit forensic summary"
  fi

  (( wait_status == 0 )) \
    || die "startup-reliability run did not produce acceptable terminal evidence (status=$wait_status; see $artifacts)"
  python3 "$ROOT_DIR/scripts/ios_startup_reliability.py" validate-result \
    --plan "$plan" --artifact-dir "$pulled" --run-id "$run_id" \
    || die "startup-reliability evidence validation failed (see $artifacts)"
  cleanup_startup_reliability_device_evidence "$run_id" "$dev" "$artifacts" \
    || die "startup-reliability evidence was collected but device cleanup failed (see $artifacts)"
  note "startup reliability evidence → $artifacts"
}

# memory-field-report [pulled-diagnostics]: summarize privacy-reduced MetricKit memory
# aggregates already present on disk. MetricKit delivery is delayed and not run-correlated,
# so absence reports notYetDelivered and remains nonfatal. This command intentionally does
# not resolve, wake, pull from, or otherwise contact a physical iPhone.
cmd_memory_field_report() {
  [[ $# -le 1 ]] || die "memory-field-report accepts at most one local diagnostics path"
  local source="${1:-$QVOICE_ARTIFACTS_DIAGNOSTICS/ios/device-diagnostics}"
  python3 "$ROOT_DIR/scripts/ios_memory_field_report.py" "$source"
}

# preflight: physical-device reachability, signing, app, and dSYM.
# It fails fast with concrete remediation.
cmd_preflight() {
  local rc=0
  [[ $# -eq 0 ]] || die "preflight accepts no arguments"
  note "on-device preflight"

  if require_ios_xcode_platform >/dev/null 2>&1; then
    printf '  xcode-ios-platform: OK\n' >&2
  else
    warn "  xcode-ios-platform: ✗ selected Xcode lacks matching iOS platform support"; rc=1
  fi

  if pgrep -xq "iPhone Mirroring"; then
    warn "iPhone Mirroring is open and interferes with direct device testing"
    rc=1
  fi

  python3 "$ROOT_DIR/scripts/lib/ios_coredevice_probe.py" status >&2 || rc=1

  local team; team="$(derive_team 2>/dev/null)"
  if [[ -n "$team" ]]; then
    local signing_detail
    if signing_detail="$(development_identity_status "$team" 2>/dev/null)"; then
      printf '  signing: OK team %s (%s)\n' "$team" "$signing_detail" >&2
    else
      warn "  signing: ✗ ${signing_detail:-Apple Development identity unavailable}"; rc=1
    fi
  else
    warn "  signing: ✗ no team (set QWENVOICE_DEVELOPMENT_TEAM or add an Apple Development cert)"; rc=1
  fi

  if [[ -d "$APP_PATH" ]]; then
    printf '  app: OK %s\n' "$APP_PATH" >&2
    if [[ -d "$QVOICE_SYMBOLS_IOS/Vocello.app.dSYM" ]]; then
      validate_dsym_identity "$APP_PATH/Vocello" "$QVOICE_SYMBOLS_IOS/Vocello.app.dSYM"
      printf '  dsym: OK %s (UUID matches app)\n' "$QVOICE_SYMBOLS_IOS/Vocello.app.dSYM" >&2
    else
      warn "  dsym: ✗ none (run '$0 build' to enable crash symbolication)"
    fi
  else
    warn "  app: ✗ not built (run: $0 build)"; rc=1
  fi

  (( rc == 0 )) && note "preflight OK" || die "preflight not ready (see above)"
}

# Fail when ColdGeneration was skipped because the Speed model is missing on device.
_gate_generation_check() {
  local gate_dir="$1"
  local run_id
  run_id="ios-gate-bench-$(date -u +%Y%m%d-%H%M%S)-$(benchmark_nonce)"
  local artifacts="$gate_dir/engine-benchmark"
  mkdir -p "$artifacts"
  # The gate must not launch an older app already present on the phone. Rebuild,
  # install the exact APP_PATH, then snapshot that same local binary identity before
  # the diagnostic generation starts.
  QVOICE_IOS_BUILD_LOG_MIRROR="$artifacts/device-build.log" cmd_build --optimized
  cmd_install >/dev/null
  capture_benchmark_source "$artifacts"
  snapshot_device_process_exit_baseline "$gate_dir/system-crashes-before"
  export QVOICE_LAUNCH_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_RUN_ID="$run_id"
  export QVOICE_MAC_BENCH_TAKE_INDEX=1
  QVOICE_MAC_BENCH_CELL="$(device_benchmark_cell "custom:speed:Gate generation smoke.")"
  export QVOICE_MAC_BENCH_CELL
  export QWENVOICE_NATIVE_TELEMETRY_MODE=verbose
  local launched_run_id
  DEVICE_LAUNCH_JSON="$artifacts/launch.json"
  launched_run_id="$(cmd_launch "custom:speed:Gate generation smoke." | tail -1)"
  DEVICE_LAUNCH_JSON=""
  unset QVOICE_LAUNCH_RUN_ID QVOICE_MAC_BENCH_RUN_ID QVOICE_MAC_BENCH_TAKE_INDEX \
    QVOICE_MAC_BENCH_CELL QWENVOICE_NATIVE_TELEMETRY_MODE
  [[ "$launched_run_id" == "$run_id" ]] || { echo "gate generation launched the wrong run ID"; return 1; }
  local dev target_pid=""
  dev="$(resolve_device)"
  target_pid="$(read_devicectl_launch_pid "$artifacts/launch.json" 2>/dev/null || true)"
  rm -f "$artifacts/launch.json"
  [[ "$target_pid" =~ ^[0-9]+$ ]] \
    || { warn "gate generation launch returned no exact PID; an early process exit is detected only at the timeout"; target_pid=""; }
  local timeout="${QVOICE_IOS_BENCH_TIMEOUT:-300}"
  local dest="$artifacts/device-diagnostics"
  rm -rf "$dest"
  local sentinel="" wait_status=0
  sentinel="$({ wait_device_diagnostics_sentinel "$run_id" "$timeout" "$dest" "$dev" "$target_pid"; })" \
    || wait_status=$?
  if (( wait_status == 27 )); then
    echo "gate generation process $target_pid exited without writing its sentinel ($(describe_device_process_exit "$artifacts" "$gate_dir/system-crashes-before"))"
    return 1
  fi
  if (( wait_status != 0 )) || [[ -z "$sentinel" || ! -f "$sentinel" ]]; then
    echo "no device-diagnostics sentinel after ${timeout}s (device state: $(probe_device_state 2>/dev/null || echo unknown))"
    return 1
  fi
  cp "$sentinel" "$gate_dir/generation-sentinel.json" 2>/dev/null || true
  python3 - "$sentinel" <<'PY' || { report_clone_consent_advice "$sentinel" failureCode; return 1; }
import json, sys
r = json.load(open(sys.argv[1]))
print(f"status={r.get('status')} mode={r.get('mode')} rtf={r.get('realtimeFactor')} (wall/audio) wall={r.get('wallSeconds')}s error={r.get('error')}")
for e in r.get("interruptions") or []:
    print(f"interruption: {e.get('type')} at t={(e.get('atMS') or 0) / 1000.0:.1f}s")
sys.exit(0 if r.get("status") == "ok" else 1)
PY
  require_uninterrupted_success_sentinel "$sentinel" || return 1
  if [[ ! -f "$(dirname "$sentinel")/engine/generations.jsonl" ]]; then
    ( cmd_pull "$dest" --subtree engine --subtree app ) >/dev/null \
      || warn "gate: could not pull the engine and app telemetry"
  fi
  local diag; diag="$(run_diagnostics_dir "$dest" "$sentinel")"
  pull_app_crash_reports "$artifacts/crash-after" || return 1
  python3 "$ROOT_DIR/scripts/publish_benchmark_history.py" ios-engine \
    --artifact-dir "$artifacts" --snapshot "$artifacts/benchmark-source.json" \
    --run-id "$run_id" --sentinel "$sentinel" --diagnostics "$diag" \
    --crash-diagnostics "$artifacts/crash-after" --label "ios-gate-bench" --defer-record || return 1
  python3 "$ROOT_DIR/scripts/summarize_generation_telemetry.py" "$diag" \
    --run-id "$run_id" --evidence-manifest "$artifacts/benchmark-evidence.json" \
    --engine-only --label "ios-gate-bench" || return 1
}

cmd_gate() {
  local run_id
  run_id="ios-gate-$(date +%Y%m%d-%H%M%S)"
  local gate_dir="$QVOICE_ARTIFACTS_IOS/gates/$run_id"
  local verdict="$gate_dir/verdict.txt"
  local step_ledger="$gate_dir/required-steps.json"
  local workflow="ios-gate"
  [[ "${QVOICE_GATE_SKIP_GENERATION:-0}" != "1" ]] || workflow="ios-gate-without-generation"
  mkdir -p "$gate_dir"
  required_steps_init "$step_ledger" "$workflow" "$run_id"
  note "iOS device gate: project inputs"
  required_step_run "$step_ledger" project-inputs \
    "$ROOT_DIR/scripts/check_project_inputs.sh" >"$gate_dir/inputs.log" 2>&1 \
    || { echo "project-inputs: FAIL" | tee "$verdict"; return 1; }
  echo "project-inputs: PASS" | tee "$verdict"
  note "iOS device gate: physical-device preflight"
  required_step_run "$step_ledger" device-preflight cmd_preflight \
    >"$gate_dir/preflight.log" 2>&1 \
    || { echo "preflight: FAIL" | tee -a "$verdict"; return 1; }
  echo "preflight: PASS" | tee -a "$verdict"
  note "iOS device gate: headless generation"
  if [[ "${QVOICE_GATE_SKIP_GENERATION:-0}" == "1" ]]; then
    echo "generation: SKIPPED" | tee -a "$verdict"
  elif required_step_run "$step_ledger" generation _gate_generation_check "$gate_dir" \
      >"$gate_dir/generation.log" 2>&1; then
    echo "generation: PASS" | tee -a "$verdict"
  else
    echo "generation: FAIL" | tee -a "$verdict"; return 1
  fi
  note "iOS device gate: crashes"
  local -a crash_args=(--fail-on-crash --artifacts "$gate_dir")
  if [[ -d "$gate_dir/engine-benchmark/crash-before" ]]; then
    crash_args+=(--app-baseline "$gate_dir/engine-benchmark/crash-before")
  fi
  if [[ -d "$gate_dir/system-crashes-before" ]]; then
    crash_args+=(--system-baseline "$gate_dir/system-crashes-before")
  fi
  required_step_run "$step_ledger" crash-delta cmd_crashes "${crash_args[@]}" \
    >"$gate_dir/crashes.log" 2>&1 \
    || { echo "crashes: FAIL" | tee -a "$verdict"; return 1; }
  echo "crashes: PASS" | tee -a "$verdict"
  if [[ "${QVOICE_GATE_SKIP_GENERATION:-0}" != "1" ]]; then
    required_step_run "$step_ledger" history-publication \
      record_benchmark_history "$gate_dir/engine-benchmark" >/dev/null \
      || { echo "history: FAIL" | tee -a "$verdict"; return 1; }
    echo "history: PASS" | tee -a "$verdict"
  fi
  required_steps_finalize "$step_ledger" \
    || { echo "GATE: FAIL (required-step ledger)" | tee -a "$verdict"; return 1; }
  echo "GATE: PASS" | tee -a "$verdict"
  note "iOS gate PASS · $gate_dir"
}

main() {
  local -a filtered_args=()
  local arg
  for arg in "$@"; do
    if [[ "$arg" == "--lead-only" ]]; then
      export QVOICE_LEAD_ONLY=1
    else
      filtered_args+=("$arg")
    fi
  done
  set -- ${filtered_args[@]+"${filtered_args[@]}"}
  local sub="${1:-help}"; shift || true
  case "$sub" in
    help|-h|--help) ;;
    *) vocello_use_selected_python "$ROOT_DIR" ;;
  esac
  case "$sub" in
    connection) python3 "$ROOT_DIR/scripts/lib/ios_coredevice_probe.py" status ;;
    doctor)  cmd_doctor "$@" ;;
    build)   cmd_build "$@" ;;
    install) cmd_install "$@" ;;
    launch)  cmd_launch "$@" ;;
    console) cmd_console "$@" ;;
    device-state) cmd_device_state "$@" ;;
    pull)    cmd_pull "$@" ;;
    prepare-floor-probe)
      require_quiet_host ios-bench || die "setup needs a quiet host"
      cmd_prepare_floor_probe "$@"
      ;;
    bench)
      require_build_free_space memory-qualification || die "iOS benchmark storage preflight failed"
      require_quiet_host ios-bench || die "iOS benchmark needs a quiet Mac host"
      cmd_bench "$@"
      ;;
    lang-bench)
      require_build_free_space language-benchmark || die "iOS language benchmark storage preflight failed"
      require_quiet_host ios-lang-bench || die "iOS language benchmark needs a quiet Mac host"
      cmd_lang_bench "$@"
      ;;
    delivery-reliability)
      require_build_free_space startup-reliability || die "iOS startup-reliability storage preflight failed"
      cmd_delivery_reliability "$@"
      ;;
    voice-reliability)
      require_build_free_space language-benchmark || die "iOS voice-reliability storage preflight failed"
      cmd_voice_reliability "$@"
      ;;
    voice-reliability-export)
      require_build_free_space language-benchmark || die "iOS voice-reliability export storage preflight failed"
      cmd_voice_reliability_export "$@"
      ;;
    speech-assets) cmd_speech_assets "$@" ;;
    enroll-clone-fixture) cmd_enroll_clone_fixture "$@" ;;
    crashes) cmd_crashes "$@" ;;
    debug)   cmd_debug "$@" ;;
    logs)    cmd_logs "$@" ;;
    profile)
      require_quiet_host ios-profile || die "iOS profile needs a quiet Mac host"
      cmd_profile "$@"
      ;;
    memory)
      require_build_free_space memory-qualification || die "iOS memory qualification storage preflight failed"
      require_quiet_host ios-memory || die "iOS memory qualification needs a quiet Mac host"
      cmd_memory "$@"
      ;;
    clone-conditioning)
      require_build_free_space memory-qualification || die "iOS clone-conditioning storage preflight failed"
      cmd_clone_conditioning "$@"
      ;;
    memory-field-report) cmd_memory_field_report "$@" ;;
    preflight) cmd_preflight "$@" ;;
    gate)
      require_build_free_space memory-qualification || die "iOS gate storage preflight failed"
      require_quiet_host ios-gate || die "iOS gate needs a quiet Mac host"
      cmd_gate "$@"
      ;;
    help|-h|--help)
      sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//' >&2 ;;
    *) die "unknown subcommand '$sub' (try: connection|doctor|build|install|launch|console|device-state|pull|bench|prepare-floor-probe|lang-bench|delivery-reliability|voice-reliability|voice-reliability-export|speech-assets|enroll-clone-fixture|crashes|debug|logs|profile|memory|clone-conditioning|memory-field-report|preflight|gate|help)" ;;
  esac
}

main "$@"
