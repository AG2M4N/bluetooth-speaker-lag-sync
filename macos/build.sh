#!/bin/zsh
# Builds EchoSync.app next to this script.
set -euo pipefail
cd "$(dirname "$0")"

APP=EchoSync.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>EchoSync</string>
    <key>CFBundleDisplayName</key><string>EchoSync</string>
    <key>CFBundleIdentifier</key><string>local.echosync</string>
    <key>CFBundleExecutable</key><string>EchoSync</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.2</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>EchoSync listens to test chirps with the Mac microphone to measure your Echo's delay automatically.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>EchoSync captures the sound your Mac is playing so it can replay it on the Mac speakers in sync with your Echo.</string>
</dict>
</plist>
PLIST

# Universal binary: runs natively on Apple Silicon and Intel Macs.
# Pass --native to build only for this Mac (faster).
ARCHS=(arm64 x86_64)
[[ "${1:-}" == "--native" ]] && ARCHS=("$(uname -m)")
BUILD=$(mktemp -d)
for arch in "${ARCHS[@]}"; do
    swiftc -O -swift-version 5 -parse-as-library \
        -target "$arch-apple-macos14.2" \
        main.swift -o "$BUILD/EchoSync-$arch"
done
lipo -create "$BUILD"/EchoSync-* -output "$APP/Contents/MacOS/EchoSync"
rm -rf "$BUILD"

codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"
