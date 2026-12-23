#!/usr/bin/env bash
# Local development router. Nothing here blocks a commit; CI on push is the gate.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# Desktop can put its bundled tools ahead of the maintainer's selected pins.
# Only reorder an existing PATH entry, for this invocation and its children.
if [[ -n "${HOME:-}" ]]; then
  pinned_bin="$HOME/.qwenvoice-pinned-tools/bin"
  case ":$PATH:" in
    ":$pinned_bin:"*) ;;
    *":$pinned_bin:"*) export PATH="$pinned_bin:$PATH" ;;
  esac
fi

# Select only the locked Pyright for local lint and doctor when installed.
if [[ -x "$ROOT_DIR/config/pyright/node_modules/.bin/pyright" ]]; then
  export PATH="$ROOT_DIR/config/pyright/node_modules/.bin:$PATH"
fi

# Read-only discovery prefers an already-installed interpreter with the pinned
# test packages. An explicit override never silently falls back to another Python.
# shellcheck source=lib/python.sh
. "$ROOT_DIR/scripts/lib/python.sh"
vocello_use_selected_python "$ROOT_DIR"

case "${1:-}" in
  check|lint|contracts|py|test|ios|build|run|regen|ci)
    # The lane scripts compute their own build paths; exporting them here keeps
    # one policy answer for every child of this invocation.
    # shellcheck source=lib/build_paths.sh
    . "$ROOT_DIR/scripts/lib/build_paths.sh"
    exec python3 "$ROOT_DIR/scripts/development_workflow.py" "$@"
    ;;
  status|doctor|triage)
    # Read-only and run by the SessionStart hook: no build-path policy subprocess.
    exec python3 "$ROOT_DIR/scripts/development_workflow.py" "$@"
    ;;
  release-tools)
    if [[ $# -ne 1 ]]; then
      echo "usage: scripts/dev.sh release-tools" >&2
      exit 2
    fi
    export PATH="$HOME/.qwenvoice-pinned-tools/release/bin:$PATH"
    exec python3 "$ROOT_DIR/scripts/supply_chain_contract.py" --installed release
    ;;
  storage)
    shift
    exec python3 "$ROOT_DIR/scripts/project_storage.py" "$@"
    ;;
  replay-build)
    shift
    exec python3 "$ROOT_DIR/scripts/replay_build.py" "$@"
    ;;
  compare)
    shift
    exec python3 "$ROOT_DIR/scripts/benchmark_history.py" compare "$@"
    ;;
  qc)
    shift
    exec python3 "$ROOT_DIR/scripts/qc.py" "$@"
    ;;
  *)
    cat >&2 <<'EOF'
usage: scripts/dev.sh <command>

  check [--dry-run [--json]] [--paths P...] [--since REF] [--record-metal-receipt]
                           lint, contracts, selected tests, native lanes the dirty tree touches
                           (--since: also everything committed since REF, e.g. origin/main)
                           (--record-metal-receipt: run the selected full synthetic suite first and refresh its receipt)
  lint                     git diff --check, privacy scan, shellcheck and SwiftLint on changed files
  contracts                product and repository contracts
  py [--all | --lane product|research | tests...]
                           Python tests via pytest (changed consumers by default)
  storage [--json]         read-only checkout usage, shared blocks and available space
  replay-build metal|mlx --help
                           reuse one optimized CLI workspace per engine for private diagnostics
  compare RUN [--baseline RUN] [--json]
                           read compatible benchmark medians without publishing
  qc <args...>             QC v2 audio quality harness (scripts/qc.py) on the selected Python
  test [--only A,B [--repeat N] | --ios [--repeat N] | --all]
                           macOS XCTest bundles (--ios: all iOS logic tests on macOS host)
  test --metal [--only C[/t]]
                           Metal 4 SwiftPM XCTest without installed-weight tests
  ios [--fast | --ui | --diagnostics]
                           generic SDK compile, fast compile, UI bundles or unsigned device runner
  build | run              dev-signed macOS app build / launch
  regen                    regenerate derived artifacts
  ci                       every gate push CI runs, serially
  status                   branch, dirty paths, lanes, primary plan
  release-tools            check the release CLI with the dedicated pins first
  doctor [--json]          read-only prerequisites and optional capabilities
  triage RUN [--json]      summarize retained evidence, or add --screenshots for frame positions only
EOF
    exit 2
    ;;
esac
