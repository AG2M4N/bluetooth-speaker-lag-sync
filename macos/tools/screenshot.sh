#!/bin/zsh
# Regenerates docs/screenshots/macos.png from the current UI code.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d)
sed '/^@main/,$d' main.swift > "$T/app.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.2" "$T/app.swift" Room*.swift Updater.swift tools/Snapshot.swift -o "$T/snap"
"$T/snap" ../docs/screenshots/macos.png
rm -rf "$T"
echo "Wrote docs/screenshots/macos.png"
