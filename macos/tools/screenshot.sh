#!/bin/zsh
# Regenerates docs/screenshots/macos.png from the current UI code.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d)
# Sample values instead of this Mac's own room, address and version.
sed -e '/^@main/,$d' -e 's/await server.refresh()/await Task.yield()/' main.swift > "$T/app.swift"
for f in Room*.swift Updater.swift MicRecorder.swift; do
    sed -e 's/private(set) //' -e "s/var version: String { .* }/var version: String { \"$(cat ../VERSION)\" }/" "$f" > "$T/$f"
done
swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.2" "$T"/*.swift tools/Snapshot.swift -o "$T/snap"
"$T/snap" ../docs/screenshots/macos.png
rm -rf "$T"
echo "Wrote docs/screenshots/macos.png"
