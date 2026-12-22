// Starts and stops the Speaker Room server (../server) that is bundled in the app.
//
// The server is a small Python program. The first start creates a private Python
// environment in Application Support and installs its two packages there. Problems are
// written to ~/Library/Application Support/EchoSync/room.log.

import Foundation

@MainActor
final class RoomServer: ObservableObject {
    enum State: Equatable {
        case off
        case starting(String)
        case running(address: String, ours: Bool)     // not ours: started from a terminal or start.command
        case failed(String)
    }

    @Published private(set) var state = State.off

    private let port: Int
    private let source: URL
    private let home: URL
    private var process: Process?
    private var lifeline: Pipe?             // the server stops when this closes, even if EchoSync crashes
    private var startTask: Task<Bool, Never>?
    private var announcement: NetService?   // lets EchoSync on other Macs find this room

    /// The name this room is announced under, so the finder can leave it out.
    var announcedName: String? { announcement?.name }

    init(port: Int = 8765,
         source: URL = Bundle.main.resourceURL!.appendingPathComponent("server"),
         home: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
             .appendingPathComponent("EchoSync")) {
        (self.port, self.source, self.home) = (port, source, home)
    }

    var isOn: Bool {
        switch state { case .running, .starting: true; default: false }
    }

    /// Looks for a room, including one started outside the app.
    func refresh() async {
        if case .starting = state { return }
        let address = await probe()
        if case .starting = state { return }
        if let address { set(.running(address: address, ours: process != nil)) }
        else if case .running = state { set(.off) }
    }

    /// Returns true once a room is up. Safe to call when one already is.
    func start() async -> Bool {
        if let startTask { return await startTask.value }
        let task = Task { await launch() }
        startTask = task
        let ok = await task.value
        startTask = nil
        return ok
    }

    func stop() {
        startTask?.cancel()
        try? lifeline?.fileHandleForWriting.close()
        process?.terminate()
        lifeline = nil
        process = nil
        set(.off)
    }

    private func set(_ new: State) {
        guard state != new else { return }
        state = new
        if case .running = new {
            guard announcement == nil else { return }
            announcement = NetService(domain: "local.", type: RoomFinder.type, name: "", port: Int32(port))
            announcement?.publish()
        } else {
            announcement?.stop()
            announcement = nil
        }
    }

    private func fail(_ message: String) -> Bool {
        if !Task.isCancelled { set(.failed(message)) }
        return false
    }

    private func launch() async -> Bool {
        if let address = await probe() {
            set(.running(address: address, ours: process != nil))
            return true
        }
        set(.starting("Starting…"))
        let env = home.appendingPathComponent("room-python"), python = env.appendingPathComponent("bin/python")
        let log = home.appendingPathComponent("room.log")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        if await run(python, ["-c", "import aiohttp, segno"], log) != 0 {
            guard !Task.isCancelled else { return false }
            guard let base = await findPython(log) else {
                return fail("Python 3 is needed. Install it from python.org, then try again.")
            }
            set(.starting("Setting up, first time only…"))
            guard await run(base, ["-m", "venv", "--clear", env.path], log) == 0 else {
                return fail("Couldn't set up Python. See room.log for details.")
            }
            let requirements = source.appendingPathComponent("requirements.txt").path
            guard await run(python, ["-m", "pip", "install", "--quiet", "--disable-pip-version-check", "-r", requirements], log) == 0 else {
                return fail("Couldn't download what the room needs. Are you online?")
            }
            set(.starting("Starting…"))
        }
        guard !Task.isCancelled else { return false }

        let p = Process(), pipe = Pipe()
        p.executableURL = python
        p.arguments = [source.appendingPathComponent("room_server.py").path, "--port", "\(port)", "--no-open", "--stop-with-stdin"]
        p.environment = Self.environment
        p.standardInput = pipe
        let output = Self.open(log)
        (p.standardOutput, p.standardError) = (output, output)
        p.terminationHandler = { [weak self] ended in
            Task { @MainActor in self?.exited(ended) }
        }
        do { try p.run() } catch { return fail("Couldn't start the room: \(error.localizedDescription)") }
        (process, lifeline) = (p, pipe)

        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(250))
            guard process === p else { return false }       // stopped, or it exited and said why
            if let address = await probe() {
                guard process === p else { return false }
                set(.running(address: address, ours: true))
                return true
            }
        }
        stop()
        return fail("The room didn't start. See room.log for details.")
    }

    private func exited(_ p: Process) {
        guard process === p else { return }                 // we stopped it ourselves
        (process, lifeline) = (nil, nil)
        set(.failed("The room stopped unexpectedly. See room.log for details."))
    }

    /// The address other devices should open, or nil if no room is answering.
    private func probe() async -> String? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/info")!)
        request.timeoutInterval = 1.5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urls = info["urls"] as? [String] else { return nil }
        return (urls.first ?? "http://localhost:\(port)").replacingOccurrences(of: "http://", with: "")
    }

    /// Python 3.9 or newer. Skips /usr/bin/python3, which pops up an installer when Apple's tools are missing.
    private func findPython(_ log: URL) async -> URL? {
        for path in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3",
                     "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
                     "/Library/Developer/CommandLineTools/usr/bin/python3",
                     "/Applications/Xcode.app/Contents/Developer/usr/bin/python3"] {
            let url = URL(fileURLWithPath: path)
            if await run(url, ["-c", "import sys, venv, ensurepip; sys.exit(sys.version_info < (3, 9))"], log) == 0 { return url }
        }
        return nil
    }

    // Writing .pyc files into the app would break its signature.
    private static let environment = ProcessInfo.processInfo.environment
        .merging(["PYTHONDONTWRITEBYTECODE": "1", "PYTHONUNBUFFERED": "1"]) { $1 }

    private static func open(_ log: URL) -> FileHandle {
        FileManager.default.createFile(atPath: log.path, contents: nil)     // starts empty each time
        return (try? FileHandle(forWritingTo: log)) ?? .nullDevice
    }

    /// Exit status of a finished command, or -1 if it couldn't run.
    private func run(_ tool: URL, _ arguments: [String], _ log: URL) async -> Int32 {
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { return -1 }
        let p = Process()
        (p.executableURL, p.arguments, p.environment) = (tool, arguments, Self.environment)
        let output = Self.open(log)
        (p.standardInput, p.standardOutput, p.standardError) = (FileHandle.nullDevice, output, output)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                p.terminationHandler = { done.resume(returning: $0.terminationStatus) }
                do { try p.run() } catch {
                    p.terminationHandler = nil
                    done.resume(returning: -1)
                }
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
    }
}
