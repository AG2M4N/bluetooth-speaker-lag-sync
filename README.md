# Bluetooth Lag Sync

[![Build](https://github.com/AG2M4N/bluetooth-speaker-lag-sync/actions/workflows/build.yml/badge.svg)](https://github.com/AG2M4N/bluetooth-speaker-lag-sync/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/AG2M4N/bluetooth-speaker-lag-sync)](https://github.com/AG2M4N/bluetooth-speaker-lag-sync/releases/latest)

Play your computer's sound on **several speakers at once** (built-in speakers, Amazon Echo and other Bluetooth speakers, USB or HDMI) and keep them **perfectly in sync**. Works on **macOS**, **Windows** and **Linux**.

Bluetooth speakers play 150–400 ms after a computer's own speakers. That's why playing to both at once sounds like an echo. Bluetooth Lag Sync delays each faster speaker just enough to line up with the slowest one. **Auto-match** measures every speaker's lag for you with the microphone.

<p align="center">
  <img src="docs/screenshots/macos.png" width="360" alt="Bluetooth Lag Sync">
</p>

**Speaker Room** goes further: run it on one computer and every PC, iPad and phone on your Wi-Fi can join from the browser and play together. [See below](#speaker-room-pcs-ipads-and-phones-together).

## Features

- 🔊 **Any mix of speakers:** built-in, Bluetooth (Echo, etc.), USB, HDMI, each with its own delay and volume
- 🎤 **Auto-match:** chirps the speakers and listens with the mic, then sets every delay automatically
- 📊 **Timing view:** each speaker's lag plus its added delay; when the bars line up, you're in sync
- 🎛️ **Fine-tuning:** adjust any speaker 1 ms at a time
- 🌑 **Bold dark look** where colour shows what's going on (light theme on Linux/Windows too)
- 🧭 **Drift correction:** speakers never slowly wander apart

## Download

Grab the latest build from **[Releases](https://github.com/AG2M4N/bluetooth-speaker-lag-sync/releases/latest)**:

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

**Updates:** EchoSync checks GitHub once a day and offers new versions at the bottom of its panel. Click **Update** to install one, or click the version number to check now. Nothing is installed without your click.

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

## Speaker Room: PCs, iPads and phones together

A small server for your own network. Nothing goes to the internet, and the other devices install nothing.

1. Start it on one computer (needs [Python 3.9+](https://www.python.org/downloads/); the first run sets itself up):
   - **Mac:** turn on **Speaker Room** in EchoSync's menu bar panel, or double-click `server/start.command`
   - **Windows:** double-click `server/start.bat`
   - **Linux:** run `server/start.sh`
2. On each other device, scan the QR code (on the room page, or the QR button in EchoSync's panel) or open the address it shows, and tap **Join and play here**.
3. Choose what to play:
   - **Songs:** press **Add songs** on any device (MP3, AAC, WAV, FLAC and more, up to 15 minutes each).
   - **Anything on a Mac** (Spotify, YouTube, games): press **Share Mac audio** on the Mac running the room, or turn on **Share Mac audio** in EchoSync. It starts the room too if needed. The Mac's own speakers wait for the other devices, so everything stays together.
   - **On another Mac with EchoSync:** no browser needed. Under **Join another room** in its panel, pick the room, or type the address of a room on a PC. It plays through EchoSync, so that Mac's own Bluetooth speakers stay in sync too.
4. For Bluetooth speakers and leftover lag, let the microphone line the devices up. While sharing a Mac's sound, click **Auto-match** in EchoSync: it silences the music for a moment, each device chirps, and the Mac listens. For songs, press **Auto-sync** on the computer running the room, opened as `http://localhost:8765`. Browsers don't allow the microphone on the other devices' addresses.

Good to know:

- Shared sound runs one to five seconds behind, so it suits music, not watching video on the Mac. The room picks the shortest delay your Wi-Fi can keep up with, and remembers it.
- iPads and iPhones must keep the page open and the screen on. Set **Auto-Lock** to **Never** while playing.
- Each device appears once and keeps its name, volume and lag, even in another browser. If two browsers on it are open, the last one to join plays. Click a name to rename it.
- Anyone on your network can join and control the room. Songs are deleted when the server stops.
- If a device can't connect, allow Python through the firewall on the computer running the room, and check that guest Wi-Fi isn't keeping devices apart.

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

macOS asks for audio and microphone access again after every rebuild unless the app is signed with a certificate it knows. To avoid that, make a self-signed **Code Signing** certificate named `EchoSync Local Signing` in Keychain Access (Certificate Assistant). `build.sh` and EchoSync's updater use it when it's there.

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
python3 server/tests/test_room.py                     # Speaker Room server
python3 server/tests/test_sync.py                     # songs in sync across real browsers (needs playwright)
python3 server/tests/test_live.py                     # live sound and Auto-sync (needs playwright and numpy)
python3 server/tests/test_wifi.py                     # live sound over Wi-Fi that keeps pausing (same)
```

GitHub Actions builds the Mac app and the Windows `.exe` and runs every test on each push. To release, set the new number in `VERSION` and `app/bluetooth_lag_sync.py`, then push a matching `v*` tag. That publishes all the downloads, and EchoSync offers the update.

## Project layout

```
macos/main.swift                  the whole Mac app (audio engine, auto-match, SwiftUI panel)
macos/MicRecorder.swift           hears each device chirp, for Auto-match
macos/Updater.swift               updates EchoSync from GitHub releases
macos/RoomServer.swift            starts and stops the bundled Speaker Room server
macos/RoomListener.swift          plays a room from another computer on this Mac's speakers
macos/RoomFinder.swift            finds rooms on the network (Bonjour)
macos/RoomShare.swift             sends the Mac's sound to a Speaker Room
macos/build.sh                    builds and signs EchoSync.app
macos/tools/screenshot.sh         regenerates the README screenshot
app/bluetooth_lag_sync.py         Linux + Windows app (PipeWire and WASAPI engines, auto-match, window, CLI)
app/install.sh                    Linux per-user install + app-menu entry
app/requirements-windows.txt      Windows Python dependencies
app/tests/                        Windows engine tests and the Linux end-to-end test
server/room_server.py             Speaker Room server
server/static/                    the page every device opens (clock sync, playback, live sound, Auto-sync)
.github/workflows/build.yml       CI builds, tests and releases
```
