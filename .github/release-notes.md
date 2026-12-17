Play your computer's sound on several speakers at once (built-in, Bluetooth/Echo, USB, HDMI) and keep them in sync. Auto-match measures each speaker's lag with your microphone.

## Downloads

| File | For |
|---|---|
| `EchoSync-macOS.zip` | macOS 14.2 or later, Apple Silicon and Intel |
| `BluetoothLagSync-Windows.exe` | Windows 10 and 11, no install needed |
| `bluetooth-lag-sync-linux.tar.gz` | Linux with PipeWire (Ubuntu 22.10+, Fedora 34+, Debian 12+, Arch…) |

### macOS
1. Unzip it and move **EchoSync.app** to Applications.
2. The app isn't notarized, so macOS blocks it the first time. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or run `xattr -dr com.apple.quarantine /Applications/EchoSync.app`.
3. Allow **audio capture** and **microphone** access when asked.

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

See the [README](https://github.com/AG2M4N/bluetooth-speaker-lag-sync#readme) for details.
