#!/bin/bash
# Run on a Mac with hardware HEVC encode/decode support.
set -eu
cd "$(dirname "$0")"
flutter_dir="$(pwd)/../../../../apps/flutter"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for unit in ../../src/desktop/tailvision/src/*.c; do
    xcrun clang -O2 -std=c11 -ffp-contract=off -mmacosx-version-min=13.0 -c "$unit" -o "$work/$(basename "$unit").o"
done
xcrun clang -O2 -fobjc-arc -fblocks -mmacosx-version-min=13.0 encode.m "$work"/*.o \
    -framework AppKit -framework Foundation -framework ApplicationServices -framework ScreenCaptureKit \
    -framework VideoToolbox -framework CoreVideo -framework CoreMedia -o "$work/encode"
xcrun swiftc ../../../../apps/flutter/ios/Runner/DesktopVideo.swift main.swift -o "$work/decode"
if [[ "${MOTIF_TEST_VIRTUAL:-0}" == 1 ]]; then
    xcrun clang -O2 -fobjc-arc -fblocks -mmacosx-version-min=13.0 virtual.m "$work"/*.o \
        -framework AppKit -framework Foundation -framework CoreGraphics -framework ApplicationServices \
        -framework ScreenCaptureKit -framework VideoToolbox -framework CoreVideo -framework CoreMedia -o "$work/virtual"
    "$work/virtual"
    "$work/virtual" standalone
fi
cd "$work"
./encode
./decode

if [[ -n "${MOTIF_IOS_SIMULATOR:-}" ]]; then
    cd "$flutter_dir"
    flutter test --no-pub -r expanded -d "$MOTIF_IOS_SIMULATOR" \
        --dart-define="DESKTOP_FRAME=$(base64 -i "$work/1")" \
        integration_test/desktop_simulator_test.dart
fi
