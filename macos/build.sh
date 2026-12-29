#!/bin/zsh
# Builds EchoSync.app next to this script.
set -euo pipefail
cd "$(dirname "$0")"

APP=EchoSync.app
VERSION=$(cat ../VERSION)      # the updater compares this with the newest release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/server"
cp -R ../server/room_server.py ../server/requirements.txt ../server/static "$APP/Contents/Resources/server/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>EchoSync</string>
    <key>CFBundleDisplayName</key><string>EchoSync</string>
    <key>CFBundleIdentifier</key><string>local.echosync</string>
    <key>CFBundleExecutable</key><string>EchoSync</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.2</string>
    <key>LSUIElement</key><true/>
    <key>CFBundleURLTypes</key>
    <array><dict>
        <key>CFBundleURLName</key><string>local.echosync</string>
        <key>CFBundleURLSchemes</key><array><string>echosync</string></array>
    </dict></array>
    <key>NSBonjourServices</key><array><string>_speaker-room._tcp</string></array>
    <key>NSLocalNetworkUsageDescription</key>
    <string>EchoSync looks for Speaker Rooms on your network and plays along with them.</string>
    <key>NSAppTransportSecurity</key>
    <dict><key>NSAllowsLocalNetworking</key><true/></dict>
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
        main.swift Room*.swift Updater.swift MicRecorder.swift -o "$BUILD/EchoSync-$arch"
done
lipo -create "$BUILD"/EchoSync-* -output "$APP/Contents/MacOS/EchoSync"
rm -rf "$BUILD"

# macOS ties permissions to the signature. An unsigned ("ad-hoc") build looks like a new app every time, so
# use a certificate from the keychain when this Mac has one. See "Building from source" in the README.
IDENTITY="${ECHOSYNC_IDENTITY:-EchoSync Local Signing}"
security find-certificate -c "$IDENTITY" >/dev/null 2>&1 || IDENTITY=-
codesign --force --sign "$IDENTITY" "$APP"
echo "Built $(pwd)/$APP"
