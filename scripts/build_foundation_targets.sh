#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-all}"
INCREMENTAL=0
if [[ "${2:-}" == "--incremental" ]]; then
  INCREMENTAL=1
elif [[ -n "${2:-}" ]]; then
  echo "usage: ./scripts/build_foundation_targets.sh [macos|ios|ios-diagnostics|all] [--incremental]" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_FILE="$ROOT_DIR/QwenVoice.xcodeproj"
MATRIX_PATH="$ROOT_DIR/config/apple-platform-capability-matrix.json"
# shellcheck source=lib/python.sh
. "$ROOT_DIR/scripts/lib/python.sh"
vocello_use_selected_python "$ROOT_DIR"
. "$ROOT_DIR/scripts/lib/shared.sh"
# shellcheck source=lib/build_paths.sh
. "$ROOT_DIR/scripts/lib/build_paths.sh"
# shellcheck source=lib/build_cache.sh
. "$ROOT_DIR/scripts/lib/build_cache.sh"
FOUNDATION_BUILD_ROOT="$QVOICE_ARTIFACTS_FOUNDATION"
# QVOICE_FOUNDATION_SWIFT_OPTIMIZATION=-O compiles the macOS foundation target optimized (the
# nightly lane uses it so -O-only warnings surface before a release build does).
MACOS_OPTIMIZATION="${QVOICE_FOUNDATION_SWIFT_OPTIMIZATION:--Onone}"
# The nightly optimized compile sets wholemodule so it reproduces the release codegen and
# its diagnostics (audit P1-11); everything else stays incremental.
MACOS_COMPILATION_MODE="${QVOICE_FOUNDATION_SWIFT_COMPILATION_MODE:-incremental}"
# The incremental iOS compile defaults to -O so its arena matches the physical-device
# UI lanes; push CI sets -Onone because a compile check needs no optimized products.
IOS_OPTIMIZATION="${QVOICE_FOUNDATION_SWIFT_OPTIMIZATION:--Onone}"
IOS_INCREMENTAL_OPTIMIZATION="${QVOICE_FOUNDATION_SWIFT_OPTIMIZATION:--O}"
IOS_COMPILATION_MODE="${QVOICE_FOUNDATION_SWIFT_COMPILATION_MODE:-}"
case "${QVOICE_FOUNDATION_SWIFT_OPTIMIZATION:--O}" in
  -O|-Onone) ;;
  *)
    echo "error: QVOICE_FOUNDATION_SWIFT_OPTIMIZATION must be -O or -Onone (got '${QVOICE_FOUNDATION_SWIFT_OPTIMIZATION}')" >&2
    exit 2
    ;;
esac
case "${IOS_COMPILATION_MODE:-wholemodule}" in
  wholemodule|incremental) ;;
  *)
    echo "error: QVOICE_FOUNDATION_SWIFT_COMPILATION_MODE must be wholemodule or incremental (got '${IOS_COMPILATION_MODE}')" >&2
    exit 2
    ;;
esac
# QVOICE_FOUNDATION_MIGRATION_SETTINGS (macOS only; the report-only nightly job, audit E-04 and
# P2-6): space-separated SWIFT_*=MIGRATE|YES build settings, which
# `scripts/ci/migration_warnings_report.py plan` chooses for the selected Xcode. With them the macOS
# compile also builds VocelloCoreTests (build-for-testing with the deterministic test lane's
# testability and diagnostics settings), turns warnings-as-errors off so what the settings flag stays
# a warning, and writes qwenvoice-macos-migration.log for `migration_warnings_report.py report`.
# The tree is cold, so every file compiles and reports; no build receipt is written for it.
MIGRATION_SETTINGS=()
if [[ -n "${QVOICE_FOUNDATION_MIGRATION_SETTINGS:-}" ]]; then
  read -r -a MIGRATION_SETTINGS <<< "$QVOICE_FOUNDATION_MIGRATION_SETTINGS"
  # Guarded expansion: bash 3.2 treats an empty array as unset under set -u.
  for setting in ${MIGRATION_SETTINGS[@]+"${MIGRATION_SETTINGS[@]}"}; do
    if [[ ! "$setting" =~ ^SWIFT_[A-Z0-9_]+=(MIGRATE|YES)$ ]]; then
      echo "error: QVOICE_FOUNDATION_MIGRATION_SETTINGS takes SWIFT_*=MIGRATE|YES settings (got '$setting')" >&2
      exit 2
    fi
  done
fi
FOUNDATION_DERIVED_ROOT="$QVOICE_SCRATCH_FOUNDATION"
if [[ "$MODE" == ios-diagnostics ]]; then
  # Never replace a shipping app, the release scan or the device-install build.
  FOUNDATION_BUILD_ROOT="$QVOICE_ARTIFACTS_FOUNDATION/ios-diagnostics"
  FOUNDATION_DERIVED_ROOT="$QVOICE_SCRATCH_FOUNDATION/ios-diagnostics"
fi
SOURCE_PACKAGES_DIR="$QVOICE_XCODE_SOURCE_PACKAGES"

usage() {
  cat >&2 <<'EOF'
usage: ./scripts/build_foundation_targets.sh [macos|ios|ios-diagnostics|all] [--incremental]

  ios-diagnostics  disposable unsigned device-runner and hardware-probe compile only
  --incremental  iOS only: reuse the governed ios-device DerivedData and
                 Release optimization settings (local checkpoint and the
                 cached CI lane). The default keeps a disposable clean tree.
EOF
}

prepare_paths() {
  mkdir -p "$FOUNDATION_BUILD_ROOT" "$FOUNDATION_DERIVED_ROOT"
}

# The foundation build exists only to prove the targets compile. Its DerivedData
# trees are large (1-2 GB each for the MLX stack) and serve no purpose after the
# pass/fail is known, so remove them on exit (success OR failure). The small
# .xcresult bundles + summary.json are kept for inspection. This enforces the
# "single build at a time" policy: no second build tree lingers on disk.
cleanup_foundation_derived_data() {
  (( INCREMENTAL == 0 )) || return 0
  rm -rf "$FOUNDATION_DERIVED_ROOT" 2>/dev/null || true
}

write_summary() {
  local status="$1"
  local summary_path="$FOUNDATION_BUILD_ROOT/summary.json"
  python3 - "$summary_path" "$MODE" "$status" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

summary_path = Path(sys.argv[1])
summary = {
    "mode": sys.argv[2],
    "status": sys.argv[3],
    "timestamp": datetime.now(timezone.utc).isoformat(),
    "result_bundles": {
        "macos": "qwenvoice-macos-build.xcresult",
        "ios": "vocello-ios-generic-build.xcresult",
        "iosLogic": "vocello-ios-logic-generic-build.xcresult",
    },
}
if summary["mode"] == "ios-diagnostics":
    summary["result_bundles"] = {"iosDiagnostics": summary["result_bundles"]["ios"]}
summary_path.write_text(json.dumps(summary, indent=2) + "\n")
PY
}

run_foundation_build() {
  local label="$1"
  local log_path="$2"
  shift 2
  rm -f "$log_path"
  echo "Building $label (full log: ${log_path#$ROOT_DIR/})"
  local status=0
  if xcb_run "$@" >"$log_path" 2>&1; then
    echo "Built $label"
    return 0
  else
    status=$?
  fi
  echo "error: $label failed; final log follows" >&2
  tail -n 120 "$log_path" >&2 || true
  return "$status"
}

build_macos() {
  local derived_data_path="$FOUNDATION_DERIVED_ROOT/macos"
  local result_bundle_path="$FOUNDATION_BUILD_ROOT/qwenvoice-macos-build.xcresult"
  local log_path="$FOUNDATION_BUILD_ROOT/qwenvoice-macos-build.log"
  local label="macOS foundation target" action=build
  local -a migration_args=()
  if (( ${#MIGRATION_SETTINGS[@]} > 0 )); then
    result_bundle_path="$FOUNDATION_BUILD_ROOT/qwenvoice-macos-migration.xcresult"
    log_path="$FOUNDATION_BUILD_ROOT/qwenvoice-macos-migration.log"
    label="macOS app and VocelloCoreTests (${MIGRATION_SETTINGS[*]})"
    action=build-for-testing
    migration_args=(
      QVOICE_INTERNAL_DIAGNOSTICS_SWIFT_FLAG=-DVOCELLO_INTERNAL_DIAGNOSTICS
      "${QVOICE_OWNED_DEV_SETTINGS[@]}"
      SWIFT_TREAT_WARNINGS_AS_ERRORS=NO
      "${MIGRATION_SETTINGS[@]}"
    )
  fi

  ensure_spm_resolved "$QVOICE_SCRATCH_PACKAGE_RESOLUTION" "$SOURCE_PACKAGES_DIR" \
    foundation-macos QwenVoice Release 'platform=macOS,arch=arm64'
  rm -rf "$derived_data_path" "$result_bundle_path"

  run_foundation_build "$label" "$log_path" \
    -project "$PROJECT_FILE" \
    -scheme QwenVoice \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived_data_path" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR" \
    -disableAutomaticPackageResolution \
    -onlyUsePackageVersionsFromResolvedFile \
    -resultBundlePath "$result_bundle_path" \
    -resultBundleVersion 3 \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGN_ALLOW_ENTITLEMENTS_MODIFICATION=YES \
    SWIFT_OPTIMIZATION_LEVEL="$MACOS_OPTIMIZATION" \
    SWIFT_COMPILATION_MODE="$MACOS_COMPILATION_MODE" \
    ${migration_args[@]+"${migration_args[@]}"} \
    "$action"
  # The migration compile is a report, not a product: its settings are not in the receipt.
  (( ${#MIGRATION_SETTINGS[@]} == 0 )) || return 0
  write_build_provenance "$FOUNDATION_BUILD_ROOT/last-build.json" \
    "scripts/build_foundation_targets.sh macos" QwenVoice Release \
    "platform=macOS,arch=arm64" arm64 "${MACOS_OPTIMIZATION#-}" ad-hoc \
    "$derived_data_path" "$SOURCE_PACKAGES_DIR"
}

build_ios() {
  local derived_data_path="$FOUNDATION_DERIVED_ROOT/ios"
  local result_bundle_path="$FOUNDATION_BUILD_ROOT/vocello-ios-generic-build.xcresult"
  local logic_result_bundle_path="$FOUNDATION_BUILD_ROOT/vocello-ios-logic-generic-build.xcresult"
  local app_log_path="$FOUNDATION_BUILD_ROOT/vocello-ios-generic-build.log"
  local logic_log_path="$FOUNDATION_BUILD_ROOT/vocello-ios-logic-generic-build.log"
  local provenance_optimization="Onone"

  local optimization="$IOS_OPTIMIZATION"
  if [[ "$MODE" == ios-diagnostics ]]; then
    optimization="-O"
  fi
  if (( INCREMENTAL == 1 )); then
    derived_data_path="$QVOICE_XCODE_IOS_DERIVED"
    optimization="$IOS_INCREMENTAL_OPTIMIZATION"
  fi
  provenance_optimization="${optimization#-}"
  # Target owned Swift compilation settings (project.yml P2-1), never global
  # SWIFT_OPTIMIZATION_LEVEL, so SwiftPM packages (MLX, GRDB, VocelloQwen3Core)
  # stay compiled once at -O wholemodule even when CI or fast compiles choose -Onone.
  local compilation_mode="${IOS_COMPILATION_MODE}"
  if [[ -z "$compilation_mode" ]]; then
    if [[ "$optimization" == "-Onone" ]]; then
      compilation_mode="incremental"
    else
      compilation_mode="wholemodule"
    fi
  fi
  local -a swift_settings=(
    QVOICE_OWNED_SWIFT_OPTIMIZATION="$optimization"
    QVOICE_OWNED_SWIFT_COMPILATION_MODE="$compilation_mode"
  )
  if [[ "$MODE" == ios-diagnostics ]]; then
    swift_settings+=(
      QVOICE_DEVICE_DIAGNOSTICS_SWIFT_FLAG=-DQVOICE_DEVICE_DIAGNOSTICS
      QVOICE_INTERNAL_DIAGNOSTICS_SWIFT_FLAG=-DVOCELLO_INTERNAL_DIAGNOSTICS
      QVOICE_IOS_PROBE_SWIFT_FLAG=-DVOCELLO_IPHONE15_PROBE
    )
  fi
  if [[ "$optimization" == "-Onone" ]]; then
    swift_settings+=(QVOICE_OWNED_GCC_OPTIMIZATION=0)
  fi

  ensure_spm_resolved "$QVOICE_SCRATCH_PACKAGE_RESOLUTION" "$SOURCE_PACKAGES_DIR" \
    foundation-ios VocelloiOS Release 'generic/platform=iOS'
  if (( INCREMENTAL == 0 )); then
    rm -rf "$derived_data_path"
  fi
  rm -rf "$result_bundle_path" "$logic_result_bundle_path"

  qvoice_path_map_settings "$ROOT_DIR"
  run_foundation_build "iOS app target" "$app_log_path" \
    -project "$PROJECT_FILE" \
    -scheme VocelloiOS \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived_data_path" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR" \
    -disableAutomaticPackageResolution \
    -onlyUsePackageVersionsFromResolvedFile \
    -resultBundlePath "$result_bundle_path" \
    -resultBundleVersion 3 \
    CODE_SIGNING_ALLOWED=NO \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    "${swift_settings[@]}" \
    ${QVOICE_PATH_MAP_SETTINGS[@]+"${QVOICE_PATH_MAP_SETTINGS[@]}"} \
    build

  if [[ "$MODE" == ios-diagnostics ]]; then
    # Positive control for the flags. The ordinary distribution plist stays unchanged.
    python3 - "$derived_data_path/Build/Products/Release-iphoneos/Vocello.app" <<'PYTHON'
import plistlib
import sys
from pathlib import Path

app = Path(sys.argv[1])
info = plistlib.loads((app / "Info.plist").read_bytes())
binary = (app / "Vocello").read_bytes()
if ("VocelloInternalPhoneProbe" in info
        or "iphone-performance-gaming-tier" not in info["UIRequiredDeviceCapabilities"]
        or b"VocelloInternalPhoneProbe" not in binary
        or b"QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC" not in binary):
    raise SystemExit("missing diagnostics code or changed distribution capabilities")
PYTHON
    write_build_provenance "$FOUNDATION_BUILD_ROOT/last-build.json" \
      "scripts/build_foundation_targets.sh ios-diagnostics" VocelloiOS Release \
      "generic/platform=iOS" arm64 "$provenance_optimization" disabled \
      "$derived_data_path" "$SOURCE_PACKAGES_DIR"
    echo "Unsigned iOS diagnostic code compiled. No installable artifact retained."
    return 0
  fi

  # The same scan the signed IPA gets: no absolute path or enabled diagnostic in
  # the executable, so a regression fails here, not on release day.
  python3 "$ROOT_DIR/scripts/verify_ios_release_artifacts.py" --scan-executable \
    "$derived_data_path/Build/Products/Release-iphoneos/Vocello.app"

  # Compile the standalone iOS policy-test bundle for the physical-device SDK.
  # `build` deliberately does not execute XCTest and does not require a phone.
  run_foundation_build "iOS logic-test target" "$logic_log_path" \
    -project "$PROJECT_FILE" \
    -scheme VocelloiOSLogic \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived_data_path" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR" \
    -disableAutomaticPackageResolution \
    -onlyUsePackageVersionsFromResolvedFile \
    -resultBundlePath "$logic_result_bundle_path" \
    -resultBundleVersion 3 \
    CODE_SIGNING_ALLOWED=NO \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    "${swift_settings[@]}" \
    ${QVOICE_PATH_MAP_SETTINGS[@]+"${QVOICE_PATH_MAP_SETTINGS[@]}"} \
    build
  write_build_provenance "$FOUNDATION_BUILD_ROOT/last-build.json" \
    "scripts/build_foundation_targets.sh ios" VocelloiOS Release \
    "generic/platform=iOS" arm64 "$provenance_optimization" disabled \
    "$derived_data_path" "$SOURCE_PACKAGES_DIR"
  write_build_provenance "$FOUNDATION_BUILD_ROOT/ios-logic-last-build.json" \
    "scripts/build_foundation_targets.sh ios logic" VocelloiOSLogic Release \
    "generic/platform=iOS" arm64 "$provenance_optimization" disabled \
    "$derived_data_path" "$SOURCE_PACKAGES_DIR"

  # The incremental checkpoint deliberately shares the physical-device
  # DerivedData tree. Its second build can replace the app product after the
  # project-input gate has already validated/repaired retained symbols, so
  # preserve the final sibling dSYM here. This keeps a successful checkpoint
  # immediately consumable by `ios_device.sh preflight` instead of leaving a
  # stale UUID pair until another policy validation happens to repair it.
  if (( INCREMENTAL == 1 )); then
    local products="$derived_data_path/Build/Products/Release-iphoneos"
    local app_bundle="$products/Vocello.app"
    local app_dsym="$products/Vocello.app.dSYM"
    local preserved_dsym="$QVOICE_SYMBOLS_IOS/Vocello.app.dSYM"
    preserve_ios_dsym "$app_dsym" "$preserved_dsym" "$app_bundle/Vocello"
    /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$app_bundle/Info.plist" \
      > "$(dirname "$preserved_dsym")/build-version.txt" 2>/dev/null || true
    write_build_provenance "$QVOICE_SYMBOLS_IOS/last-build.json" \
      "scripts/build_foundation_targets.sh ios --incremental" VocelloiOS Release \
      "generic/platform=iOS" arm64 "$provenance_optimization" disabled \
      "$derived_data_path" "$SOURCE_PACKAGES_DIR"
  fi
}

case "$MODE" in
  macos|ios|ios-diagnostics|all) ;;
  *)
    usage
    exit 2
    ;;
esac

if (( INCREMENTAL == 1 )) && [[ "$MODE" != "ios" ]]; then
  echo "error: --incremental is supported only for the local iOS checkpoint" >&2
  exit 2
fi

if (( ${#MIGRATION_SETTINGS[@]} > 0 )) && [[ "$MODE" != "macos" ]]; then
  echo "error: QVOICE_FOUNDATION_MIGRATION_SETTINGS applies to the macos mode only" >&2
  exit 2
fi

if [[ "$MODE" == "ios" || "$MODE" == "ios-diagnostics" || "$MODE" == "all" ]]; then
  require_ios_xcode_platform \
    || { echo "error: iOS foundation compile blocked by the selected Xcode toolchain" >&2; exit 1; }
fi
require_build_free_space foundation-compile \
  || { echo "error: foundation compile storage preflight failed" >&2; exit 1; }
prepare_paths
trap cleanup_foundation_derived_data EXIT
ensure_project_regenerated

case "$MODE" in
  macos) build_macos ;;
  ios|ios-diagnostics) build_ios ;;
  all)
    build_macos
    build_ios
    ;;
esac

write_summary "passed"
