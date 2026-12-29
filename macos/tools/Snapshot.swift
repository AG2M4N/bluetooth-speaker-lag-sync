// Renders the EchoSync panel to a PNG for the README (no audio is touched).
// Usage: macos/tools/screenshot.sh
import CoreAudio
import SwiftUI
import AppKit

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct Snapshot {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let model = AppModel()
        let mac = model.devices.first { $0.isBuiltIn } ?? OutputDevice(id: 0, uid: "mac", name: "MacBook Air Speakers", transport: kAudioDeviceTransportTypeBuiltIn)
        model.devices = [mac, OutputDevice(id: 1, uid: "echo", name: "Echo Dot", transport: kAudioDeviceTransportTypeBluetooth)]
        model.settings = [mac.uid: SpeakerSettings(enabled: true, delayMs: 59, volume: 1, latencyMs: 317),
                          "echo": SpeakerSettings(enabled: true, delayMs: 0, volume: 0.85, latencyMs: 376)]
        model.running = true
        model.status = "Matched 2 speakers"
        model.server.state = .running(address: "192.168.0.10:8765", ours: true)
        let host = NSHostingView(rootView: ContentView(model: model))
        let win = KeyWindow(contentRect: NSRect(x: -4000, y: -4000, width: 360, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = host
        app.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(1))     // let it measure itself and finish animating
        win.setContentSize(host.fittingSize)
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
