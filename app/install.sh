#!/usr/bin/env bash
# Installs Bluetooth Lag Sync for the current user (no sudo needed for this step).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
install -m 755 bluetooth_lag_sync.py "$HOME/.local/bin/bluetooth-lag-sync"
sed "s|^Exec=.*|Exec=$HOME/.local/bin/bluetooth-lag-sync|" bluetooth-lag-sync.desktop \
    > "$HOME/.local/share/applications/bluetooth-lag-sync.desktop"
echo "Installed: run 'bluetooth-lag-sync' or find it in your app menu."
missing=()
for c in pactl parec paplay pw-loopback; do command -v "$c" >/dev/null || missing+=("$c"); done
python3 -c "import numpy" 2>/dev/null || missing+=("python3-numpy")
python3 -c "import tkinter" 2>/dev/null || missing+=("python3-tk")
if [ ${#missing[@]} -gt 0 ]; then
    echo
    echo "Still needed: ${missing[*]}"
    echo "  Debian/Ubuntu: sudo apt install pipewire-pulse pulseaudio-utils pipewire-bin python3-numpy python3-tk"
    echo "  Fedora:        sudo dnf install pipewire-pulseaudio pulseaudio-utils pipewire-utils python3-numpy python3-tkinter"
    echo "  Arch:          sudo pacman -S pipewire-pulse libpulse pipewire python-numpy tk"
fi
