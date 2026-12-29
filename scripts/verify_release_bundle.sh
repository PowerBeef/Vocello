#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC2034  # read by matrix_read in lib/shared.sh
MATRIX_PATH="$SCRIPT_DIR/../config/apple-platform-capability-matrix.json"
EXPECT_SIGNED_RELEASE="${QWENVOICE_EXPECT_SIGNED_RELEASE:-0}"
# A local operator without a GUI session may explicitly skip step [3/4].
# Candidate CI is never allowed to do so: release.yml runs on xcode-27 and
# must prove that both the staged app and the copy extracted from the DMG
# survive external startup.
SKIP_LAUNCH_SMOKE="${QWENVOICE_SKIP_LAUNCH_SMOKE:-0}"
TEAM_ID_INFO_KEY="QwenVoiceTeamIdentifier"

# shellcheck source=./lib/shared.sh
. "$SCRIPT_DIR/lib/shared.sh"
# shellcheck source=./lib/release_signing.sh
. "$SCRIPT_DIR/lib/release_signing.sh"

codesign_has_runtime_metadata() {
    local target="$1"
    local codesign_output
    if ! codesign_output="$(codesign -dv --verbose=4 "$target" 2>&1)"; then
        printf '%s\n' "$codesign_output" >&2
        return 1
    fi
    grep -q "Runtime Version" <<<"$codesign_output"
}

codesign_team_identifier() {
    local target="$1"
    # awk reads to the end: exiting at the first match would leave codesign writing into a
    # closed pipe, and under pipefail its SIGPIPE (exit 141) would abort verification.
    codesign -dv --verbose=4 "$target" 2>&1 \
        | awk -F= '/^TeamIdentifier=/ && !found { print $2; found = 1 }'
}

if [ $# -ne 1 ]; then
    fail "Usage: $0 /path/to/QwenVoice.app|/path/to/Vocello.app"
fi

if [ "$SKIP_LAUNCH_SMOKE" = "1" ] && [ "${CI:-}" = "true" ]; then
    fail "Packaged-app launch smoke cannot be skipped in CI"
fi

APP_PATH="$1"
[ -d "$APP_PATH" ] || fail "App bundle not found: $APP_PATH"
APP_PATH="$(cd "$(dirname "$APP_PATH")" && pwd)/$(basename "$APP_PATH")"

APP_INFO_PLIST="$APP_PATH/Contents/Info.plist"
[ -f "$APP_INFO_PLIST" ] || fail "Missing app Info.plist: $APP_INFO_PLIST"
EXPECTED_APP_BUNDLE_ID="$(matrix_read "macOS/app/bundleIdentifier")"
REQUIRED_ABSENT_RESOURCE_PATHS=()
while IFS= read -r required_absent_path; do
    REQUIRED_ABSENT_RESOURCE_PATHS+=("$required_absent_path")
done < <(matrix_read "macOS/app/requiredAbsentResourcePaths")

APP_EXECUTABLE_NAME="$(plist_read "$APP_INFO_PLIST" CFBundleExecutable)"
[ -n "$APP_EXECUTABLE_NAME" ] || fail "Could not resolve app executable name from $APP_INFO_PLIST"
APP_BINARY="$APP_PATH/Contents/MacOS/$APP_EXECUTABLE_NAME"
APP_BUNDLE_ID="$(plist_read "$APP_INFO_PLIST" CFBundleIdentifier)"
[ "$APP_BUNDLE_ID" = "$EXPECTED_APP_BUNDLE_ID" ] || fail "App bundle identifier mismatch: expected $EXPECTED_APP_BUNDLE_ID, got ${APP_BUNDLE_ID:-missing}"
APP_TEAM_ID="$(plist_read "$APP_INFO_PLIST" "$TEAM_ID_INFO_KEY" || true)"

[ -e "$APP_PATH/Contents/XPCServices" ] && fail "The app bundle must not embed an XPC service; the engine runs in-process"

RESOURCES_DIR="$APP_PATH/Contents/Resources"
FRAMEWORKS_DIR="$APP_PATH/Contents/Frameworks"
TMP_NESTED_CODE=""
TMP_UI_HOME=""
TMP_UI_FIXTURE=""
TMP_UI_STDOUT=""
TMP_UI_STDERR=""

cleanup() {
    pkill -x "$APP_EXECUTABLE_NAME" 2>/dev/null || true
    [ -n "$TMP_NESTED_CODE" ] && rm -f "$TMP_NESTED_CODE"
    [ -n "$TMP_UI_HOME" ] && rm -rf "$TMP_UI_HOME"
    [ -n "$TMP_UI_FIXTURE" ] && rm -rf "$TMP_UI_FIXTURE"
    [ -n "$TMP_UI_STDOUT" ] && rm -f "$TMP_UI_STDOUT"
    [ -n "$TMP_UI_STDERR" ] && rm -f "$TMP_UI_STDERR"
    # bash 3.2 (the macOS system bash) propagates the cleanup function's
    # last command's exit code as the script's overall exit code from
    # within an EXIT trap, regardless of whether `exit 0` was called.
    # Each `[ -n "$EMPTY" ] && ...` above returns 1 when the var is
    # empty (e.g., when SKIP_LAUNCH_SMOKE=1 short-circuited before the
    # tmpdirs were created), which made the parent release.sh see this
    # script as failed even after `[4/4] Release bundle verification
    # passed`. Explicit `return 0` neutralizes that.
    return 0
}
trap cleanup EXIT

echo "=== Vocello: Verify Release Bundle ==="
echo ""

echo "[1/4] Checking native bundle contents..."
[ -x "$APP_BINARY" ] || fail "App binary missing: $APP_BINARY"
"$SCRIPT_DIR/check_backend_resource_contract.sh" --app-bundle "$APP_PATH" >/dev/null
for required_absent_path in "${REQUIRED_ABSENT_RESOURCE_PATHS[@]}"; do
    if [ -e "$APP_PATH/$required_absent_path" ]; then
        fail "Forbidden packaged path is present: $required_absent_path"
    fi
done
if find "$RESOURCES_DIR" -name "*.whl" -print -quit | grep -q .; then
    fail "Vendored wheel files must not be packaged into the native app bundle"
fi
if find "$RESOURCES_DIR" \( -name "*.pyc" -o -type d -name "__pycache__" \) -print -quit | grep -q .; then
    fail "Compiled Python artifacts must not be packaged into the native app bundle"
fi
for shader_bundle in VocelloMetal4Shaders VocelloExactShaders VocelloExactAcceleratorShaders; do
    metallib="$shader_bundle.bundle/Contents/Resources/default.metallib"
    if [ ! -s "$RESOURCES_DIR/$metallib" ]; then
        fail "Required AOT Metal 4 shader library is missing or empty: $metallib"
    fi
    # awk reads to the end here too: `grep -q` would stop at the first match, and under pipefail
    # the SIGPIPE of strings would hide the leak.
    if ! /usr/bin/strings -a "$RESOURCES_DIR/$metallib" \
        | awk '/\/Users\/|\/private\/var\/folders\// { found = 1 } END { exit found }'; then
        fail "AOT Metal 4 shader library leaks local build paths: $metallib"
    fi
done
if find "$APP_PATH" \( -name "*.metal" -o -path "*Shaders.bundle/*.h" \) -print -quit | grep -q .; then
    fail "Raw Metal shader sources must not be packaged into the release app bundle"
fi
# The Mac app has no licence screen, so this file is where it carries the notices of others.
if ! cmp -s "$RESOURCES_DIR/third_party_attributions.json" \
    "$SCRIPT_DIR/../Sources/Resources/third_party_attributions.json"; then
    fail "third_party_attributions.json is missing from the app or differs from the source"
fi
# The app is not sandboxed, so release packaging removes Sparkle's XPC services
# (scripts/lib/release_signing.sh); one left behind is nested code nobody signed or reviewed.
SPARKLE_FRAMEWORK="$FRAMEWORKS_DIR/Sparkle.framework"
if [ -e "$SPARKLE_FRAMEWORK" ] && [ -n "$(find "$SPARKLE_FRAMEWORK" -name XPCServices -print)" ]; then
    fail "Sparkle.framework still contains XPCServices; release packaging must remove them (the app is not sandboxed)"
fi
echo "[1/4] Native bundle contents OK"
echo ""

echo "[2/4] Verifying app code signature..."
if [ "$EXPECT_SIGNED_RELEASE" = "1" ]; then
    codesign --verify --deep --strict "$APP_PATH" >/dev/null 2>&1 || fail "Signed release code signature verification failed"
    codesign_has_runtime_metadata "$APP_PATH" || fail "Signed release is missing hardened runtime metadata"
    python3 "$SCRIPT_DIR/entitlement_contract.py" verify-bundle --role macos-app --bundle "$APP_PATH" \
        || fail "Signed release app entitlement allowlist verification failed"
    EXPECTED_TEAM_ID="${QWENVOICE_EXPECT_TEAM_ID:-${APPLE_TEAM_ID:-}}"
    [ -n "$APP_TEAM_ID" ] || fail "Signed release app Info.plist is missing $TEAM_ID_INFO_KEY"
    if [ -n "$EXPECTED_TEAM_ID" ]; then
        [ "$APP_TEAM_ID" = "$EXPECTED_TEAM_ID" ] || fail "App Team ID mismatch: expected $EXPECTED_TEAM_ID, got $APP_TEAM_ID"
    fi
    APP_SIGNATURE_TEAM_ID="$(codesign_team_identifier "$APP_PATH")"
    [ "$APP_SIGNATURE_TEAM_ID" = "$APP_TEAM_ID" ] || fail "App signature Team ID mismatch: Info.plist=$APP_TEAM_ID signature=${APP_SIGNATURE_TEAM_ID:-missing}"
    # Every nested framework must carry the release team identity too —
    # notarization rejects any ad-hoc Mach-O, and build-time signing
    # leaves frameworks ad-hoc until release re-signing covers them.
    while IFS= read -r -d '' framework_path; do
        FRAMEWORK_SIGNATURE_TEAM_ID="$(codesign_team_identifier "$framework_path")"
        [ "$FRAMEWORK_SIGNATURE_TEAM_ID" = "$APP_TEAM_ID" ] \
            || fail "Nested framework $(basename "$framework_path") signature Team ID mismatch: expected $APP_TEAM_ID, got ${FRAMEWORK_SIGNATURE_TEAM_ID:-missing (ad-hoc?)}"
        python3 "$SCRIPT_DIR/entitlement_contract.py" verify-bundle --role macos-framework --bundle "$framework_path" \
            || fail "Nested framework $(basename "$framework_path") carries unexpected entitlements"
    done < <(find "$FRAMEWORKS_DIR" -maxdepth 1 -type d -name '*.framework' -print0 2>/dev/null)
    # So must every other Mach-O anywhere under Contents: each framework's own binary, the
    # code nested inside it (Sparkle's Autoupdate, and Updater.app through its main
    # executable, which codesign reads as the bundle) and any helper, plug-in or library
    # outside Contents/Frameworks. Each needs the release team, the hardened runtime and no
    # entitlements; only the app's own executable carries the app's allowlisted
    # entitlements, checked above. The listing is a file so a find failure stops
    # verification instead of skipping code.
    TMP_NESTED_CODE="$(mktemp)"
    find "$APP_PATH/Contents" -type f -print0 > "$TMP_NESTED_CODE" \
        || fail "Could not list the code under Contents"
    while IFS= read -r -d '' nested_path; do
        [ "$nested_path" != "$APP_BINARY" ] || continue
        release_is_macho "$nested_path" || continue
        nested_label="${nested_path#"$APP_PATH/Contents"/}"
        NESTED_SIGNATURE_TEAM_ID="$(codesign_team_identifier "$nested_path" || true)"
        [ "$NESTED_SIGNATURE_TEAM_ID" = "$APP_TEAM_ID" ] \
            || fail "Nested code $nested_label signature Team ID mismatch: expected $APP_TEAM_ID, got ${NESTED_SIGNATURE_TEAM_ID:-missing (ad-hoc?)}"
        codesign_has_runtime_metadata "$nested_path" \
            || fail "Nested code $nested_label is missing the hardened runtime"
        python3 "$SCRIPT_DIR/entitlement_contract.py" verify-bundle --role macos-framework --bundle "$nested_path" \
            || fail "Nested code $nested_label carries unexpected entitlements"
    done < "$TMP_NESTED_CODE"
    echo "[2/4] Signed release checks OK"
else
    echo "[2/4] Signature checks skipped (set QWENVOICE_EXPECT_SIGNED_RELEASE=1 for release verification)"
fi
echo ""

if [ "$SKIP_LAUNCH_SMOKE" = "1" ]; then
    echo "[3/4] Launch smoke skipped (QWENVOICE_SKIP_LAUNCH_SMOKE=1)."
    echo ""
    echo "[4/4] Release bundle verification passed (launch smoke skipped)."
    exit 0
fi

echo "[3/4] Launching packaged app in isolated native mode..."
TMP_UI_HOME="$(mktemp -d)"
TMP_UI_FIXTURE="$(mktemp -d)"
TMP_UI_STDOUT="$(mktemp)"
TMP_UI_STDERR="$(mktemp)"

mkdir -p \
    "$TMP_UI_FIXTURE/models" \
    "$TMP_UI_FIXTURE/outputs" \
    "$TMP_UI_FIXTURE/voices" \
    "$TMP_UI_FIXTURE/cache" \
    "$TMP_UI_FIXTURE/cache/stream_sessions"

pkill -x "$APP_EXECUTABLE_NAME" 2>/dev/null || true

RESOLVED_USER="${USER:-$(id -un)}"
HOME="$TMP_UI_HOME" \
USER="$RESOLVED_USER" \
LOGNAME="${LOGNAME:-$RESOLVED_USER}" \
QWENVOICE_DEBUG=1 \
QWENVOICE_APP_SUPPORT_DIR="$TMP_UI_FIXTURE" \
/usr/bin/open -n "$APP_PATH" \
>"$TMP_UI_STDOUT" 2>"$TMP_UI_STDERR"

if ! APP_EXECUTABLE_NAME="$APP_EXECUTABLE_NAME" python3 - <<'PY'
import os
import subprocess
import time

deadline = time.time() + 30
process_seen = False
name = os.environ["APP_EXECUTABLE_NAME"]

def is_running() -> bool:
    proc = subprocess.run(
        ["pgrep", "-x", name],
        capture_output=True,
        text=True,
    )
    return proc.returncode == 0

while time.time() < deadline:
    if is_running():
        process_seen = True
        time.sleep(2.0)
        if is_running():
            raise SystemExit(0)
        raise SystemExit(f"{name} launched but did not remain running long enough to pass startup smoke")
    time.sleep(0.25)

if process_seen:
    raise SystemExit(f"{name} process exited before startup smoke completed")
raise SystemExit(f"Timed out waiting for packaged {name} process to launch")
PY
then
    echo "Packaged-app smoke stdout tail:" >&2
    tail -n 40 "$TMP_UI_STDOUT" >&2 || true
    echo "Packaged-app smoke stderr tail:" >&2
    tail -n 80 "$TMP_UI_STDERR" >&2 || true
    fail "Isolated packaged-app startup smoke failed"
fi

echo "[3/4] Packaged app startup smoke OK"
echo ""

echo "[4/4] Release bundle verification passed."
