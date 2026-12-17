# Bluetooth Lag Sync (EchoSync)

A small macOS menu bar app that plays your Mac's sound on several speakers at once (the Mac's own speakers, Amazon Echo devices over Bluetooth, and USB/HDMI speakers) and keeps them **in sync**.

Bluetooth speakers play 150–400 ms after the Mac's built-in speakers. That's why a macOS Multi-Output Device sounds like an echo. EchoSync delays each faster speaker just enough to line up with the slowest one.

## How it works

- **Capture:** a Core Audio *process tap* captures all system audio and mutes it at its normal output.
- **Playback:** the audio goes through one shared delay line. A private aggregate device plays it on every selected speaker, each with its own delay and volume. Drift correction keeps the speakers from slowly wandering apart.
- **Auto-match:** the Mac microphone and all the speakers share one clock. A short chirp plays on each speaker in turn, and the mic measures when it arrives, giving that speaker's lag. The slowest speaker gets 0 ms of delay and every other speaker gets `slowest − its own lag`.

## Requirements

- macOS 14.2 or later (process taps)
- Xcode command line tools (`swiftc`)

## Build and run

```bash
./build.sh
open EchoSync.app
```

On first use, macOS asks for **audio capture** permission (needed to play your Mac's sound) and **microphone** permission (needed for Auto-match). Because the app is ad-hoc signed, rebuilding it may ask for these again.

## Using it

1. Connect each Echo from the macOS Bluetooth menu, then press ↻ in EchoSync.
2. Tick the speakers you want.
3. Pause any music, keep the room quiet, and click **Auto-match**.
4. Click **Start**. Use the −/+ buttons to fine-tune any speaker by ear.

The **Timing** card shows each speaker's lag plus its added delay. When all the bars end at the same point, the speakers are in sync.

Notes:
- Your Mac's volume keys don't control EchoSync. Use the main volume slider and each speaker's own slider.
- Auto-match measures from where the Mac sits, so place it roughly where people listen.
- Some Macs struggle to stream to two Bluetooth speakers at once. That's a Bluetooth bandwidth limit, not EchoSync.

## Files

- `main.swift`: the whole app (Core Audio helpers, sync engine, latency probe, SwiftUI panel)
- `build.sh`: compiles `main.swift` into a signed `EchoSync.app`
