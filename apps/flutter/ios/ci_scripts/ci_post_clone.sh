#!/bin/sh

# Fail this script if any subcommand fails.
set -e

# Retry a flaky command. The Xcode Cloud runner has intermittent outbound
# DNS/TLS failures in the post-clone phase — we've seen "Could not resolve host",
# "TlsInitializationFailed" and "UnknownHostName" (zig deps), etc. These are
# transient, not real errors, but under `set -e` a single blip fails the whole
# archive. Wrap every network step: up to 5 attempts, 5s apart. `until` is exempt
# from `set -e`, so failed attempts don't abort the script; only a final give-up
# (return 1) does.
retry() {
  _n=0
  until "$@"; do
    _n=$((_n + 1))
    if [ "$_n" -ge 5 ]; then
      echo "retry: command still failing after $_n attempts: $*" >&2
      return 1
    fi
    echo "retry: attempt $_n hit a transient error ($*); retrying in 5s..." >&2
    sleep 5
  done
}

# --- Guard: on tag builds, the tag must match pubspec's version -------------
# iOS takes its CFBundleShortVersionString / CFBundleVersion from pubspec.yaml
# (via `flutter build --config-only` below). Xcode Cloud doesn't run the GHA
# version-check, so mirror it here and fail before the long archive if the tag
# and pubspec disagree — otherwise you ship a build labelled one version that
# reports another. The ios/ prefix triggers an iOS-only repair build. Pre-release
# and CI suffixes are ignored (v1.0.0-rc1 == 1.0.0);
# the build number (+N) is not in the tag and not checked.
if [ -n "$CI_TAG" ]; then
  tag_base="${CI_TAG#ios/}"
  tag_base="${tag_base#v}"
  tag_base="${tag_base%%-*}"
  pubspec="$(awk '/^version:/ {print $2; exit}' "$CI_PRIMARY_REPOSITORY_PATH/apps/flutter/pubspec.yaml")"
  pubspec="${pubspec%%+*}"
  if [ "$tag_base" != "$pubspec" ]; then
    echo "ERROR: tag $CI_TAG (version $tag_base) != pubspec version $pubspec; bump pubspec.yaml or fix the tag." >&2
    exit 1
  fi
  echo "version check: tag $CI_TAG matches pubspec $pubspec"
fi

# Avoid Homebrew's implicit metadata update/cleanup on Xcode Cloud. Those extra
# network steps are slow and have been another source of transient DNS/TLS flakes.
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1

retry brew install go

# Match the GitHub release workflows for libtailscale.
# The installed go command downloads and runs this exact compiler as needed.
export GOTOOLCHAIN=go1.27.5
retry go version

# The default execution directory of this script is the ci_scripts directory.
# Xcode Cloud checks out the primary repository, but submodules are not
# guaranteed to be populated. The Flutter native-asset hook builds libghostty-vt
# from apps/flutter/ghostty, so initialize that submodule before any build step.
cd "$CI_PRIMARY_REPOSITORY_PATH"
retry git submodule sync --recursive apps/flutter/ghostty
retry git submodule update --init --recursive apps/flutter/ghostty

cd "$CI_PRIMARY_REPOSITORY_PATH/apps/flutter" # change working directory to the root of your cloned repo.

# Install Flutter using git. rm -rf first so a retry after a partial clone starts
# clean (git clone refuses a non-empty target).
retry sh -c 'rm -rf "$HOME/flutter" && git clone https://github.com/flutter/flutter.git --depth 1 -b 3.50.1 "$HOME/flutter"'
export PATH="$HOME/flutter/bin:$PATH"

# Install Flutter artifacts for iOS.
retry flutter precache --ios

# Install Flutter dependencies.
retry flutter pub get

# Generate the Xcode build settings and SwiftPM packages for the archive.
retry flutter build ios --config-only --no-codesign --release

# Homebrew's versioned formula follows patch updates. Ghostty requires
# 0.17.0 exactly, so install the verified arm64 toolchain where the archive's
# Dart hook can find it even when Flutter filters the shell environment.
zig_dir="$PWD/.dart_tool/motif-zig"
mkdir -p "$zig_dir"
zig_archive="$(mktemp)"
trap 'rm -f "$zig_archive"' EXIT
retry curl --fail --location --silent --show-error \
  https://ziglang.org/download/0.17.0/zig-aarch64-macos-0.17.0.tar.xz \
  --output "$zig_archive"
printf '%s  %s\n' b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a "$zig_archive" \
  | shasum -a 256 -c -
tar -xJf "$zig_archive" -C "$zig_dir" --strip-components=1
export ZIG="$zig_dir/zig"
touch "$CI_PRIMARY_REPOSITORY_PATH/scripts/.ghostty-ci"

# Warm zig's global package cache for the ghostty native build. During
# `xcodebuild archive`, the Flutter "Run Script" phase compiles libghostty-vt
# via zig, which fetches deps from deps.files.ghostty.org. zig's TLS stack can't
# initialize in the sandboxed Run Script phase ("TlsInitializationFailed"), so
# prefetch into ~/.cache/zig here; the in-build zig run is then a cache hit and
# needs no network.
#
# Fetch the *needed* set for the libghostty-vt build (-Demit-lib-vt --fetch), NOT
# --fetch=all. --fetch=all force-pulls the entire lazy dep tree, including the
# Linux/GUI Wayland deps (e.g. wayland_protocols from gitlab.freedesktop.org,
# which the runner can't resolve — "UnknownHostName"). lib-vt's build graph never
# references those, so needed-mode resolves them away. The archive runs the same
# `zig build -Demit-lib-vt=true` (see scripts/build_native_deps.sh), so this
# caches exactly the dep set it will need. Successfully-fetched deps are cached,
# so a retry only refetches the ones that hit a flaky handshake.
retry "$CI_PRIMARY_REPOSITORY_PATH/scripts/build_ghostty.sh" \
  --source "$CI_PRIMARY_REPOSITORY_PATH/apps/flutter/ghostty" -- \
  -Demit-lib-vt=true --fetch

# Prebuild libtailscale for iOS device (Go c-archive wrapped into a dylib). The
# hook otherwise downloads Go modules and compiles them in the sandboxed
# build phase; do it here into build/native/tailscale/iphoneos/ (a hook scan
# path) so the in-build hook finds it prebuilt. `go` is installed above.
# iOS doesn't use motif-embed (desktop-only) or cargo, so no Rust needed here.
retry bash scripts/build_tailscale.sh --target ios

exit 0
