#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
GHOSTTY_DIR="${GHOSTTY_SOURCE_DIR:-$REPO_ROOT/apps/flutter/ghostty}"
ZIG_BIN="${ZIG:-zig}"

if [[ "${1:-}" == "--source" ]]; then
  if [[ -z "${2:-}" ]]; then
    echo "error: --source requires a Ghostty source directory" >&2
    exit 2
  fi
  GHOSTTY_DIR="$2"
  shift 2
fi
if [[ "${1:-}" == "--" ]]; then
  shift
fi

"$SCRIPT_DIR/apply_ghostty_patches.sh" "$GHOSTTY_DIR"

cd "$GHOSTTY_DIR"
# Zig 0.17's build runner can abort during a cold Ghostty build. Resolve
# the requested target's dependencies first, then serialize build steps.
# Flutter native asset hooks do not inherit all CI environment variables.
if [[ "${CI:-}" == true || -f "$SCRIPT_DIR/.ghostty-ci" ]]; then
  for arg in "$@"; do
    case "$arg" in
      --fetch|--fetch=*|--system) exec "$ZIG_BIN" build "$@" ;;
    esac
  done
  # A cold build can abort inside Zig itself. Retry only process crashes,
  # forcing fresh configuration while retaining downloaded packages.
  ci_zig_build() {
    local status
    "$ZIG_BIN" build -j1 "$@" && return 0
    status=$?
    case "$status" in
      134|139) ;;
      *) return "$status" ;;
    esac
    echo "[ghostty] Zig crashed ($status), retrying with fresh configuration" >&2
    "$ZIG_BIN" build -j1 --cache-poison=poisoned "$@"
  }
  echo "[ghostty] Resolving dependencies"
  ci_zig_build "$@" --fetch
  echo "[ghostty] Compiling"
  ci_zig_build "$@"
  exit 0
fi

# Ghostty resolves Apple SDK paths with xcrun during Zig configuration. Zig
# 0.17 can reuse those paths after Xcode replaces the SDK. Re-run configuration
# on Darwin while keeping the compiled objects cached.
if [[ "$OSTYPE" == darwin* ]]; then
  set -- --cache-poison=poisoned "$@"
fi
exec "$ZIG_BIN" build "$@"
