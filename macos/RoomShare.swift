// Connections to a Speaker Room (../server). RoomShare sends what this Mac is playing;
// RoomListener (RoomListener.swift) plays a room that runs on another computer.

import AudioToolbox
import Foundation

/// What the room tells the Mac that shares its sound. Times are in milliseconds.
struct RoomState: Equatable {
    var delay: Double       // sound must be heard this long after it was captured
    var lag: Double         // extra lag of this Mac's speakers, found by Auto-sync
    var volume: Double      // 0...1, set from any device in the room
    var devices: [Device]   // everything that makes sound in the room, this Mac included

    struct Device: Equatable { var id: String; var name: String; var isMe: Bool }
    var listeners: [String] { devices.filter { !$0.isMe }.map(\.name) }
}

/// One connection to a room: keeps the clocks lined up and passes messages on.
/// Everything except `start`, `stop` and the callbacks runs on `queue`.
class RoomLink: NSObject, URLSessionWebSocketDelegate {
    var onEnd: ((String) -> Void)?            // main thread

    let queue = DispatchQueue(label: "EchoSync.room", qos: .userInitiated)
    private(set) var session: URLSession!
    private(set) var task: URLSessionWebSocketTask?
    private(set) var ended = false
    private(set) var isOpen = false
    private(set) var address = ""
    private(set) var id = ""
    private let path: String
    private var timer: DispatchSourceTimer?

    // Server clock minus this Mac's host clock, from the fastest replies.
    private var samples: [(rtt: Double, offset: Double)] = []
    private(set) var offset = 0.0
    var rtt: Double { samples.map(\.rtt).min() ?? 0 }
    var clockReady: Bool { samples.count >= 5 }

    static func hostNow() -> Double { ms(AudioGetCurrentHostTime()) }
    static func ms(_ hostTime: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(hostTime)) / 1e6 }

    init(path: String) {
        self.path = path
        super.init()
        let q = OperationQueue()
        q.underlyingQueue = queue
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: q)
    }

    // For subclasses
    func hello() {}
    func received(_ message: [String: Any]) {}
    func received(_ data: Data) {}
    func everySecond() {}
    func clockChanged() {}
    /// The connection failed or closed. The default is to give up.
    func dropped(wasOpen: Bool) { finish(wasOpen ? "The room closed." : "No room found at \(address).") }

    func connect(to address: String) {
        guard !ended, let url = URL(string: "ws://\(address)\(path)") else { return finish("That address doesn't look right.") }
        self.address = address
        isOpen = false
        samples = []
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 4 << 20
        task = t
        t.resume()
        receive(on: t)
    }

    func stop() { queue.async { self.finish(nil) } }

    func send(_ message: [String: Any]) {
        guard !ended, let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { _ in }
    }

    func finish(_ reason: String?) {
        guard !ended else { return }
        ended = true
        timer?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        session.finishTasksAndInvalidate()
        if let reason { DispatchQueue.main.async { self.onEnd?(reason) } }
    }

    private func ping() { send(["t": "ping", "c": Self.hostNow()]) }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard webSocketTask === task else { return }
        isOpen = true
        for i in 0..<10 { queue.asyncAfter(deadline: .now() + Double(i) * 0.04) { self.ping() } }
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            self?.ping()
            self?.everySecond()
        }
        t.resume()
        timer = t
        hello()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task, !ended else { return }
        let was = isOpen
        isOpen = false
        timer?.cancel()
        dropped(wasOpen: was)
    }

    private func receive(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            self?.queue.async {
                guard let self, t === self.task, !self.ended, case .success(let message) = result else { return }
                switch message {
                case .string(let text): self.handle(text)
                case .data(let data): self.received(data)
                @unknown default: break
                }
                self.receive(on: t)
            }
        }
    }

    private func handle(_ text: String) {
        let now = Self.hostNow()
        guard let m = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        if m["t"] as? String == "pong", let sent = m["c"] as? Double, let server = m["s"] as? Double {
            samples.append((now - sent, server - (sent + now) / 2))
            if samples.count > 40 { samples.removeFirst() }
            let best = samples.sorted { $0.rtt < $1.rtt }.prefix(max(3, samples.count / 4)).map(\.offset).sorted()
            offset = best[best.count / 2]
            clockChanged()
            return
        }
        if m["t"] as? String == "welcome" { id = m["id"] as? String ?? "" }
        received(m)
    }
}

/// Sends what this Mac is playing to the room running on it.
final class RoomShare: RoomLink {
    static let home = "127.0.0.1:8765"

    var onState: ((RoomState) -> Void)?       // main thread
    /// Main thread. A device was asked to chirp, to be heard at this host time in ms.
    var onChirp: ((_ device: String, _ at: Double) -> Void)?

    private var name = "", rate = 48_000.0
    private var pending = 0
    private var state: RoomState?

    init() { super.init(path: "/share") }

    func start(name: String, rate: Double, address: String = RoomShare.home) {
        queue.async { [self] in
            (self.name, self.rate) = (name, rate)
            if task == nil { connect(to: address) }
            else if isOpen { hello() }               // the audio restarted, e.g. a speaker was switched on
        }
    }

    /// 16-bit stereo samples. `first` numbers the first one and `hostMs` is when it was captured.
    func push(_ pcm: Data, first: Double, hostMs: Double) {
        queue.async { [self] in
            guard let task, !ended, clockReady, pending < 20 else { return }
            var data = Data(capacity: 16 + pcm.count)
            for value in [first, hostMs + offset] {
                withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            }
            data.append(pcm)
            pending += 1
            task.send(.data(data)) { [weak self] _ in self?.queue.async { self?.pending -= 1 } }
        }
    }

    func askToChirp(_ device: String) { queue.async { self.send(["t": "chirp", "id": device]) } }
    func setLag(_ device: String, ms: Double) { queue.async { self.send(["t": "device", "id": device, "lag": ms]) } }

    override func hello() { send(["t": "hello", "name": name, "rate": rate]) }

    override func received(_ m: [String: Any]) {
        switch m["t"] as? String {
        case "state":
            guard let live = m["live"] as? [String: Any], live["id"] as? String == id,
                  let delay = live["delay"] as? Double, let devices = m["devices"] as? [[String: Any]],
                  let me = devices.first(where: { $0["id"] as? String == id }) else { return }
            let playing = devices.compactMap { d -> RoomState.Device? in
                guard d["joined"] as? Bool == true, d["muted"] as? Bool != true,
                      let device = d["id"] as? String, let name = d["name"] as? String else { return nil }
                return .init(id: device, name: name, isMe: device == id)
            }
            let volume = (me["volume"] as? Double ?? 1) * (m["master"] as? Double ?? 1)
            let new = RoomState(delay: delay, lag: me["lag"] as? Double ?? 0, volume: volume, devices: playing)
            guard new != state else { return }
            state = new
            DispatchQueue.main.async { self.onState?(new) }
        case "chirp":
            guard let device = m["id"] as? String, let at = m["at"] as? Double else { return }
            let host = at - offset
            DispatchQueue.main.async { self.onChirp?(device, host) }
        case "stopped":
            finish("Sharing ended from another device.")
        default:
            break
        }
    }
}

/// Collects captured audio into 100 ms chunks for RoomShare. Used only on the audio queue.
final class ShareChunker {
    private let share: RoomShare
    private var pcm: [Int16] = []
    private let chunk: Int
    private var next = 0          // number of the first sample in `pcm`

    init(share: RoomShare, rate: Double, first: Int = 0) {
        self.share = share
        next = first
        chunk = Int(rate / 10) * 2
        pcm.reserveCapacity(chunk * 2)
    }

    func add(_ left: Float, _ right: Float) {
        pcm.append(Int16(max(-1, min(1, left)) * 32767))
        pcm.append(Int16(max(-1, min(1, right)) * 32767))
    }

    /// `timeBase` is the host time (ms) at which sample 0 was captured.
    func flush(timeBase: Double, rate: Double) {
        while pcm.count >= chunk {
            let data = pcm.withUnsafeBufferPointer { Data(buffer: UnsafeBufferPointer(rebasing: $0[0..<chunk])) }
            share.push(data, first: Double(next), hostMs: timeBase + Double(next) * 1000 / rate)
            pcm.removeFirst(chunk)
            next += chunk / 2
        }
    }
}
