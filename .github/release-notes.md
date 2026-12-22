**New in 1.1.1:** EchoSync's panel is smooth and steady. It keeps its size while it's open, nearby rooms appear in place with a Join button, and the QR code opens over the panel. EchoSync 1.1.0 can update itself: click **Update** at the bottom of its panel.

**New in 1.1: play in sync on every device in the house.** Run a Speaker Room on one computer, and PCs, iPads and phones on your Wi-Fi join from the browser.

- **Speaker Room:** add songs from any device, or share whatever your Mac is playing. Start it from EchoSync's menu bar panel, or with the start script on Windows and Linux. Join by scanning a QR code.
- **Auto-sync:** the host's microphone listens to each device and lines it up, Bluetooth speakers included.
- **Mac to Mac:** EchoSync finds rooms on your network and plays them through its own synced speakers.
- **Updates:** EchoSync offers new versions from here, from 1.1.0 on. If you have 1.0, download this version by hand once.

## Downloads

| File | For |
|---|---|
| `EchoSync-macOS.zip` | macOS 14.2 or later, Apple Silicon and Intel |
| `BluetoothLagSync-Windows.exe` | Windows 10 and 11, no install needed |
| `bluetooth-lag-sync-linux.tar.gz` | Linux with PipeWire (Ubuntu 22.10+, Fedora 34+, Debian 12+, Arch…) |
| `speaker-room.zip` | Speaker Room for any computer (needs Python 3.9+). EchoSync on the Mac already includes it |

### macOS
1. Unzip it and move **EchoSync.app** to Applications.
2. The app isn't notarized, so macOS blocks it the first time. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or run `xattr -dr com.apple.quarantine /Applications/EchoSync.app`.
3. Allow **audio capture**, **microphone** and **local network** access when asked. Speaker Room also needs [Python 3.9+](https://www.python.org/downloads/).

### Windows
1. Make your **slowest speaker** (usually the Bluetooth one) the default output in Windows sound settings.
2. Run **BluetoothLagSync-Windows.exe**. It isn't code-signed, so if SmartScreen appears click **More info → Run anyway**.
3. Switch on the other speakers, pause music, and click **Auto-match**.

### Linux
```bash
tar xzf bluetooth-lag-sync-linux.tar.gz
cd bluetooth-lag-sync-linux
./install.sh
bluetooth-lag-sync
```

### Speaker Room on its own
Unzip `speaker-room.zip`, then double-click `start.command` (Mac) or `start.bat` (Windows), or run `./start.sh` (Linux). Anyone on your network can join and control the room.

See the [README](https://github.com/AG2M4N/bluetooth-speaker-lag-sync#readme) for details.
