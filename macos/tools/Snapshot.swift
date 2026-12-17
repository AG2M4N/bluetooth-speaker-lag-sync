// Renders the EchoSync panel to a PNG for the README (no audio is touched).
// Usage: macos/tools/screenshot.sh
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
        var s = model.settings
        for d in model.devices {
            s[d.uid] = d.isBuiltIn ? SpeakerSettings(enabled: true, delayMs: 59, volume: 1, latencyMs: 317)
                                   : SpeakerSettings(enabled: true, delayMs: 0, volume: 0.85, latencyMs: 376)
        }
        model.settings = s
        model.running = true
        model.status = "Playing on 2 speakers"
        let host = NSHostingView(rootView: ContentView(model: model))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        let win = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = host
        win.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        app.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))   // let the bars finish growing
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
