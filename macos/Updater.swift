// Keeps EchoSync up to date from its GitHub releases.
//
// An update is only installed after its size and SHA-256 match what GitHub lists, and it
// is a newer, intact EchoSync. If this Mac has the "EchoSync Local Signing" certificate,
// the update is signed with it, so macOS keeps the permissions already given.

import AppKit
import CryptoKit
import Foundation

@MainActor
final class Updater: ObservableObject {
    struct Update: Equatable { var version: String; var url: URL; var size: Int; var sha256: String; var page: URL }
    enum State: Equatable {
        case idle, checking, current
        case available(Update)
        case installing(String)
        case failed(String)
    }

    @Published private(set) var state = State.idle

    private let identity: String
    private let feed: URL
    private let downloads: String            // updates may only come from here
    private let app: URL
    private var lastCheck = Date.distantPast

    init(feed: URL = URL(string: "https://api.github.com/repos/AG2M4N/bluetooth-speaker-lag-sync/releases/latest")!,
         downloads: String = "https://github.com/AG2M4N/bluetooth-speaker-lag-sync/releases/download/",
         identity: String = "EchoSync Local Signing", app: URL = Bundle.main.bundleURL) {
        (self.feed, self.downloads, self.identity, self.app) = (feed, downloads, identity, app)
    }

    var version: String { Self.info(app)["CFBundleShortVersionString"] as? String ?? "0" }

    /// Quietly, at most once a day.
    func checkDaily() async {
        guard Date().timeIntervalSince(lastCheck) > 24 * 3600 else { return }
        switch state { case .available, .installing: return; default: break }
        await check(quietly: true)
    }

    func check(quietly: Bool = false) async {
        if case .installing = state { return }
        if !quietly { state = .checking }
        do {
            var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SyncError("GitHub isn't answering. Try again later.") }
            lastCheck = Date()
            let update = try parse(data)
            state = update.map { .available($0) } ?? (quietly ? .idle : .current)
        } catch {
            state = quietly ? .idle : .failed((error as? SyncError)?.message ?? "Couldn't check for updates. Are you online?")
        }
    }

    /// The newest release if it is newer than this app, or nil.
    private func parse(_ data: Data) throws -> Update? {
        guard let release = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = release["tag_name"] as? String else { throw SyncError("GitHub sent something unexpected.") }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard Self.isNewer(version, than: self.version) else { return nil }
        guard let assets = release["assets"] as? [[String: Any]],
              let zip = assets.first(where: { $0["name"] as? String == "EchoSync-macOS.zip" }),
              let link = zip["browser_download_url"] as? String, link.hasPrefix(downloads), let url = URL(string: link),
              let size = zip["size"] as? Int, let digest = zip["digest"] as? String, digest.hasPrefix("sha256:") else {
            throw SyncError("Version \(version) is out, but its Mac download isn't ready yet.")
        }
        let page = (release["html_url"] as? String).flatMap(URL.init) ?? feed
        return Update(version: version, url: url, size: size, sha256: String(digest.dropFirst(7)), page: page)
    }

    /// Downloads, checks and swaps in the update, then reopens the app.
    func install(_ update: Update, relaunch: Bool = true) async {
        do {
            // macOS runs apps opened straight from a download out of a hidden read-only copy.
            guard !app.path.contains("/AppTranslocation/"), FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
                throw SyncError("Move EchoSync to your Applications folder first, then update.")
            }
            state = .installing("Downloading version \(update.version)…")
            let (file, response) = try await URLSession.shared.download(from: update.url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SyncError("The download failed. Try again later.") }
            let work = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let zip = work.appendingPathComponent("update.zip")
            try FileManager.default.moveItem(at: file, to: zip)

            state = .installing("Checking it…")
            let identity = identity
            let (new, current, id) = (work.appendingPathComponent("EchoSync.app"), version, Self.info(app)["CFBundleIdentifier"] as? String)
            try await Task.detached {
                let data = try Data(contentsOf: zip, options: .mappedIfSafe)
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard data.count == update.size, hash == update.sha256.lowercased() else { throw SyncError("The download was damaged, so it wasn't installed.") }
                guard Self.run("/usr/bin/ditto", "-x", "-k", zip.path, work.path) == 0 else { throw SyncError("The download couldn't be unpacked.") }
                let info = Self.info(new), found = info["CFBundleShortVersionString"] as? String ?? ""
                guard info["CFBundleIdentifier"] as? String == id, Self.isNewer(found, than: current),
                      Self.run("/usr/bin/codesign", "--verify", "--deep", "--strict", new.path) == 0 else {
                    throw SyncError("The download isn't a newer, intact EchoSync, so it wasn't installed.")
                }
                // The keychain may ask for a password here. Without the certificate, or an answer, the update still works; macOS just asks for permissions again.
                if Self.run("/usr/bin/security", "find-certificate", "-c", identity) == 0,
                   Self.run("/usr/bin/codesign", "--force", "--sign", identity, new.path, timeout: 60) != 0 {
                    guard Self.run("/usr/bin/codesign", "--force", "--sign", "-", new.path) == 0 else { throw SyncError("The update couldn't be signed.") }
                }
            }.value

            state = .installing("Installing…")
            _ = try FileManager.default.replaceItemAt(app, withItemAt: new)
            guard relaunch else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"", "sh", "\(getpid())", app.path]
            try p.run()
            NSApp.terminate(nil)
        } catch {
            state = .failed((error as? SyncError)?.message ?? "The update failed: \(error.localizedDescription)")
        }
    }

    /// Read from disk each time, because Bundle remembers old values.
    nonisolated private static func info(_ app: URL) -> [String: Any] {
        (try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
    }

    /// 1.10.0 is newer than 1.9. Anything that isn't a plain version number is never newer.
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int]? {
            let p = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            return p.isEmpty || p.contains(nil) ? nil : p.compactMap { $0 }
        }
        guard let a = parts(a) else { return false }
        let b = parts(b) ?? [0]
        for i in 0..<max(a.count, b.count) {
            let (x, y) = (i < a.count ? a[i] : 0, i < b.count ? b[i] : 0)
            if x != y { return x > y }
        }
        return false
    }

    nonisolated private static func run(_ tool: String, _ arguments: String..., timeout: Double = 120) -> Int32 {
        let p = Process()
        (p.executableURL, p.arguments) = (URL(fileURLWithPath: tool), arguments)
        (p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        do { try p.run() } catch { return -1 }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
