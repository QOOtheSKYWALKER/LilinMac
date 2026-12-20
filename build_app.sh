#!/bin/bash
# Build LilinMac.app by compiling the Swift sources directly with swiftc.
# (No SwiftPM: SwiftPM's xctest lookup fails on CLT-only Macs.)
# The DSP core (lilin_dsp.c, current 5-stage engine) and its Mac glue
# (lilin_glue_mac.c: parameter pinning + AGC modes) are compiled with
# clang and linked in; lilin_dsp.h doubles as the Swift bridging header.
# -ffp-contract=off is required to keep the C core bit-identical to the
# verified build.
set -e
cd "$(dirname "$0")"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
echo "Using SDK: $SDK"
# Deployment target: macOS 14.2 (Process Tap requirement), pinned
# explicitly so the build does not inherit the build Mac's OS
# version. Single architecture: the build machine's (uname -m).
ARCH="$(uname -m)"
clang -O3 -ffp-contract=off -arch "$ARCH" -mmacosx-version-min=14.2 \
    -c Sources/LilinDSP/lilin_dsp.c -o lilin_dsp.o
clang -O3 -ffp-contract=off -arch "$ARCH" -mmacosx-version-min=14.2 \
    -c Sources/LilinDSP/lilin_glue_mac.c -o lilin_glue_mac.o
swiftc -O -sdk "$SDK" -target "$ARCH-apple-macosx14.2" \
    -framework AppKit -framework IOKit \
    -framework CoreAudio -framework AudioToolbox \
    -import-objc-header Sources/LilinDSP/lilin_dsp.h \
    -o LilinMac.bin \
    Sources/LilinMac/main.swift Sources/LilinMac/StateMachine.swift \
    Sources/LilinMac/RingBuffer.swift \
    Sources/LilinMac/PassthroughEngine.swift Sources/LilinMac/LilinDSP.swift \
    Sources/LilinMac/ProcessTap.swift \
    lilin_dsp.o lilin_glue_mac.o
rm -f lilin_dsp.o lilin_glue_mac.o
APP="LilinMac.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp LilinMac.bin "$APP/Contents/MacOS/LilinMac"
rm -f LilinMac.bin
cp Info.plist "$APP/Contents/Info.plist"
# Localization (v0.5.0): copy every <lang>.lproj in Resources/
# into the bundle, before codesign. The languages must also be
# declared in Info.plist CFBundleLocalizations, or System
# Settings does not offer them as a per-app language choice
# (tools/check_localization.py verifies the two match).
for lproj in Resources/*.lproj; do
    [ -d "$lproj" ] || continue
    cp -R "$lproj" "$APP/Contents/Resources/"
done
# App icon (v0.4.9): build AppIcon.icns from the shipped iconset
# PNGs with iconutil (part of CLT; no Xcode/actool needed). If
# iconutil is unavailable the app still builds, just without the
# custom icon.
if command -v iconutil >/dev/null 2>&1; then
    iconutil -c icns Resources/AppIcon.iconset \
        -o "$APP/Contents/Resources/AppIcon.icns" \
        || echo "WARNING: iconutil failed; building without app icon"
else
    echo "WARNING: iconutil not found; building without app icon"
fi
# Ad-hoc signature so macOS will run it locally and show the audio
# capture permission prompt properly
if ! codesign --force --deep --sign - "$APP"; then
    echo "WARNING: codesign failed; the app is unsigned and the" >&2
    echo "audio capture permission prompt may not appear properly." >&2
fi
echo "Built: $(pwd)/$APP"
echo "Run with:  open \"$APP\"   (or double-click it in Finder)"
