# Bluetooth Lag Sync

[![Build](https://github.com/AG2M4N/bluetooth-lag-sync/actions/workflows/build.yml/badge.svg)](https://github.com/AG2M4N/bluetooth-lag-sync/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/AG2M4N/bluetooth-lag-sync)](https://github.com/AG2M4N/bluetooth-lag-sync/releases/latest)

Play your computer's sound on **several speakers at once** (built-in speakers, Amazon Echo and other Bluetooth speakers, USB or HDMI) and keep them **perfectly in sync**. Works on **macOS**, **Windows** and **Linux**.

Bluetooth speakers play 150–400 ms after a computer's own speakers. That's why playing to both at once sounds like an echo. Bluetooth Lag Sync delays each faster speaker just enough to line up with the slowest one. **Auto-match** measures every speaker's lag for you with the microphone.

<p align="center">
  <img src="docs/screenshots/macos.png" width="300" alt="EchoSync on macOS">
  &nbsp;
  <img src="docs/screenshots/windows-dark.png" width="300" alt="Bluetooth Lag Sync on Windows">
  &nbsp;
  <img src="docs/screenshots/linux-dark.png" width="300" alt="Bluetooth Lag Sync on Linux">
</p>
<p align="center"><sub>macOS menu bar app · Windows · Linux</sub></p>

## Features

- 🔊 **Any mix of speakers:** built-in, Bluetooth (Echo, etc.), USB, HDMI, each with its own delay and volume
- 🎤 **Auto-match:** chirps the speakers and listens with the mic, then sets every delay automatically
- 📊 **Timing view:** each speaker's lag plus its added delay; when the bars line up, you're in sync
- 🎛️ **Fine-tuning:** adjust any speaker 1 ms at a time
- 🌑 **Dark theme** with GitHub-style green accents and smooth animations (light theme on Linux/Windows too)
- 🧭 **Drift correction:** speakers never slowly wander apart

## Download

Grab the latest build from **[Releases](https://github.com/AG2M4N/bluetooth-lag-sync/releases/latest)**:

| | File | Requirements |
|---|---|---|
|  macOS | `EchoSync-macOS.zip` | macOS 14.2+, Apple Silicon or Intel |
| 🪟 Windows | `BluetoothLagSync-Windows.exe` | Windows 10 or 11, nothing to install |
| 🐧 Linux | `bluetooth-lag-sync-linux.tar.gz` | PipeWire (Ubuntu 22.10+, Fedora 34+, Debian 12+, Arch, …) |

### macOS

1. Unzip it and move **EchoSync.app** to Applications.
2. The app isn't notarized, so macOS blocks it the first time. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/EchoSync.app
   ```
3. Click the speaker icon in the menu bar. Allow **audio capture** (to play your Mac's sound) and **microphone** (for Auto-match) when asked.

### Windows

1. In **Settings → System → Sound**, make your **slowest speaker** (usually the Bluetooth one) the default output. It plays your sound directly; the other speakers get a delayed copy.
2. Run **BluetoothLagSync-Windows.exe**. It isn't code-signed, so if SmartScreen appears click **More info → Run anyway**.
3. Switch on the other speakers, pause music, and click **Auto-match**.

### Linux

```bash
tar xzf bluetooth-lag-sync-linux.tar.gz
cd bluetooth-lag-sync-linux
./install.sh
bluetooth-lag-sync
```

`install.sh` tells you if anything is missing. The dependencies are:

```bash
# Debian / Ubuntu
sudo apt install pipewire-pulse pulseaudio-utils pipewire-bin python3-numpy python3-tk
# Fedora
sudo dnf install pipewire-pulseaudio pulseaudio-utils pipewire-utils python3-numpy python3-tkinter
# Arch
sudo pacman -S pipewire-pulse libpulse pipewire python-numpy tk
```

### Terminal use (Linux and Windows)

```bash
bluetooth-lag-sync --list          # speakers and microphones
bluetooth-lag-sync --match         # auto-match the enabled speakers
bluetooth-lag-sync --headless      # play with saved settings until Ctrl+C
bluetooth-lag-sync --theme light   # light window instead of dark
```

On Windows, run the same options with `python app\bluetooth_lag_sync.py` from a source checkout.

## Using it

1. Connect each Bluetooth speaker in your system's Bluetooth settings, then press **↻**.
2. Switch on the speakers you want.
3. Pause any music, keep the room quiet, put the computer roughly where people sit, and click **Auto-match**.
4. Click **Start**. Fine-tune any speaker with **−/+** if you like.

> Volume keys: on Linux and Windows they work as usual. The Mac app has its own sliders instead.

## How it works

| | macOS | Windows | Linux |
|---|---|---|---|
| Capture | Core Audio **process tap** of all apps | **WASAPI loopback** of the default speaker | A virtual **"Bluetooth-Lag-Sync"** sink becomes the default output |
| Playback | One private **aggregate device**, each speaker reading one shared delay line at its own offset | The default speaker plays directly; every other speaker gets a delayed copy | One **`pw-loopback`** per speaker with its own `--delay` |
| Drift | Aggregate drift correction | Delay lines drop or repeat single samples, which is inaudible | PipeWire adaptive resampling |
| Auto-match | Mic and speakers share one clock; a chirp on each speaker gives its exact lag | Copies are delayed by known shifts; the mic measures the gap to the default speaker | Pairs of speakers chirp with known offsets; the mic measures the gap |

The slowest speaker gets 0 ms of delay and every other speaker gets `slowest lag − its own lag`.

## Building from source

**macOS** (needs Xcode command line tools):

```bash
cd macos
./build.sh            # universal app (Apple Silicon + Intel)
./build.sh --native   # faster, this Mac only
open EchoSync.app
```

**Windows:**

```bash
pip install -r app/requirements-windows.txt
python app/bluetooth_lag_sync.py
# single-file .exe:
pip install pyinstaller
pyinstaller --onefile --windowed --name BluetoothLagSync --collect-all soundcard app/bluetooth_lag_sync.py
```

**Linux:** nothing to build. Run `app/bluetooth_lag_sync.py` directly.

**Tests:**

```bash
python3 app/bluetooth_lag_sync.py --selftest          # signal processing, no audio needed
python3 app/tests/test_windows_engine.py              # Windows audio engine with simulated devices
dbus-run-session -- app/tests/integration_test.sh     # end-to-end on a real PipeWire server (Linux)
```

GitHub Actions builds the Mac app and the Windows `.exe` and runs every test on each push. Pushing a `v*` tag publishes a release with all three downloads.

## Project layout

```
macos/main.swift                  the whole Mac app (audio engine, auto-match, SwiftUI panel)
macos/build.sh                    builds and signs EchoSync.app
macos/tools/screenshot.sh         regenerates the README screenshot
app/bluetooth_lag_sync.py         Linux + Windows app (PipeWire and WASAPI engines, auto-match, window, CLI)
app/install.sh                    Linux per-user install + app-menu entry
app/requirements-windows.txt      Windows Python dependencies
app/tests/                        Windows engine tests and the Linux end-to-end test
.github/workflows/build.yml       CI builds, tests and releases
```
