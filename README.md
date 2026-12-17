# Bluetooth Lag Sync

[![Build](https://github.com/AG2M4N/bluetooth-lag-sync/actions/workflows/build.yml/badge.svg)](https://github.com/AG2M4N/bluetooth-lag-sync/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/AG2M4N/bluetooth-lag-sync)](https://github.com/AG2M4N/bluetooth-lag-sync/releases/latest)

Play your computer's sound on **several speakers at once** (built-in speakers, Amazon Echo and other Bluetooth speakers, USB or HDMI) and keep them **perfectly in sync**. Works on **macOS** and **Linux**.

Bluetooth speakers play 150–400 ms after a computer's own speakers. That's why playing to both at once sounds like an echo. Bluetooth Lag Sync delays each faster speaker just enough to line up with the slowest one. **Auto-match** measures every speaker's lag for you with the microphone.

<p align="center">
  <img src="docs/screenshots/macos.png" width="360" alt="EchoSync on macOS">
  &nbsp;&nbsp;
  <img src="docs/screenshots/linux-dark.png" width="400" alt="Bluetooth Lag Sync on Linux">
</p>
<p align="center"><sub>macOS menu bar app (left) · Linux window (right)</sub></p>

## Features

- 🔊 **Any mix of speakers:** built-in, Bluetooth (Echo, etc.), USB, HDMI, each with its own delay and volume
- 🎤 **Auto-match:** chirps each speaker and listens with the mic, then sets every delay automatically
- 📊 **Timing view:** each speaker's lag plus its added delay; when the bars line up, you're in sync
- 🎛️ **Fine-tuning:** adjust any speaker 1 ms at a time
- 🌙 **Dark mode** with soft colours and smooth animations
- 🧭 **Drift correction:** speakers never slowly wander apart

## Download

Grab the latest build from **[Releases](https://github.com/AG2M4N/bluetooth-lag-sync/releases/latest)**:

| | File | Requirements |
|---|---|---|
|  macOS | `EchoSync-macOS.zip` | macOS 14.2+, Apple Silicon or Intel |
| 🐧 Linux | `bluetooth-lag-sync-linux.tar.gz` | PipeWire (Ubuntu 22.10+, Fedora 34+, Debian 12+, Arch, …) |

### macOS

1. Unzip it and move **EchoSync.app** to Applications.
2. The app isn't notarized, so macOS blocks it the first time. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/EchoSync.app
   ```
3. Click the speaker icon in the menu bar. Allow **audio capture** (to play your Mac's sound) and **microphone** (for Auto-match) when asked.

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

The Linux version also works from the terminal:

```bash
bluetooth-lag-sync --list                          # speakers and microphones
bluetooth-lag-sync --match                         # auto-match the enabled speakers
bluetooth-lag-sync --headless                      # play with saved settings until Ctrl+C
bluetooth-lag-sync --theme light                   # light window instead of dark
```

## Using it

1. Connect each Bluetooth speaker in your system's Bluetooth settings, then press **↻**.
2. Switch on the speakers you want.
3. Pause any music, keep the room quiet, put the computer roughly where people sit, and click **Auto-match**.
4. Click **Start**. Fine-tune any speaker with **−/+** if you like.

> Your keyboard's volume keys don't control the Mac app. Use its sliders. On Linux the volume keys work as usual.

## How it works

| | macOS | Linux |
|---|---|---|
| Capture | Core Audio **process tap** of all apps (muted at their normal output) | A virtual **"Bluetooth-Lag-Sync"** sink becomes the default output |
| Playback | One private **aggregate device** with every speaker, each reading one shared delay line at its own offset | One **`pw-loopback`** per speaker with its own `--delay` |
| Drift | Aggregate drift correction | PipeWire adaptive resampling |
| Auto-match | Mic and speakers share one clock; a chirp on each speaker gives its exact lag | Pairs of speakers chirp with known offsets; the mic measures the gap between arrivals |

The slowest speaker gets 0 ms of delay and every other speaker gets `slowest lag − its own lag`.

## Building from source

**macOS** (needs Xcode command line tools):

```bash
cd macos
./build.sh            # universal app (Apple Silicon + Intel)
./build.sh --native   # faster, this Mac only
open EchoSync.app
```

**Linux:** nothing to build. Run `linux/bluetooth_lag_sync.py` directly.

**Tests:**

```bash
python3 linux/bluetooth_lag_sync.py --selftest                   # signal processing, no audio needed
dbus-run-session -- linux/tests/integration_test.sh             # end-to-end on a real PipeWire server
```

GitHub Actions builds the Mac app and runs both Linux tests on every push. Pushing a `v*` tag publishes a release with both downloads.

## Project layout

```
macos/main.swift                  the whole Mac app (audio engine, auto-match, SwiftUI panel)
macos/build.sh                    builds and signs EchoSync.app
macos/tools/screenshot.sh         regenerates the README screenshot
linux/bluetooth_lag_sync.py       the whole Linux app (PipeWire engine, auto-match, Tk window, CLI)
linux/install.sh                  per-user install + app-menu entry
linux/tests/integration_test.sh   end-to-end test with virtual speakers
.github/workflows/build.yml       CI builds, tests and releases
```
