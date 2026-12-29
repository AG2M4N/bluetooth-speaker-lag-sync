// Joins a Speaker Room that runs on another computer and plays it on this Mac's speakers.

import Foundation

/// Works out which sample of the room's sound belongs to each moment, and keeps this Mac there.
/// Used only on the engine's audio queue.
final class RoomPlayer {
    struct Live { var rate: Double; var delay: Double; var epoch: Int }
    struct Song { var id: String; var rate: Double; var channels: Int; var pcm: Data; var offset: Int
        var frames: Int { (pcm.count - offset) / (2 * channels) } }
    enum Source { case none, live(Live), song(Song, startAt: Double) }

    var clockOffset = 0.0         // room clock minus host clock, ms
    var ownLag = 0.0              // how long after "capture" the speakers are heard, ms
    var lag = 0.0                 // the room's extra lag for this Mac, ms
    private(set) var drift: Double?
    private var late = 0.0        // longest time sound took to get here since last asked, ms

    private var source = Source.none, upcoming: Source?
    private var position: Double?
    private var errors: [Double] = []
    private var level: Float = 0

    // Live sound: the last 8 seconds, addressed by sample number.
    private var left: [Float] = [], right: [Float] = []
    private var first = 0, last: Int?
    private var stamp: (n: Double, t: Double)?

    private var chirpAt: Double?                             // host "capture" time it starts at
    private var chirp: (rate: Double, samples: [Float]) = (0, [])
    private var ticks: [(at: Double, high: Bool)] = []       // room time each is heard at

    private(set) var outLeft: [Float] = [], outRight: [Float] = []

    /// Fades out what's playing, then switches.
    func play(_ new: Source) {
        if case .live(let a) = new, case .live(let b) = upcoming ?? source, a.epoch == b.epoch {
            if a.delay != b.delay { position = nil; if upcoming == nil { source = new } else { upcoming = new } }
            return
        }
        if case .live(let l) = new {
            left = Array(repeating: 0, count: Int(l.rate) * 8)
            right = left
            (first, last, stamp) = (0, nil, nil)
        }
        upcoming = new
    }

    func resync() { position = nil }

    func push(_ data: Data) {
        guard data.count > 16, !left.isEmpty else { return }
        data.withUnsafeBytes { raw in
            let n = raw.loadUnaligned(fromByteOffset: 0, as: Double.self), t = raw.loadUnaligned(fromByteOffset: 8, as: Double.self)
            guard n.isFinite, t.isFinite, n >= 0, n < 1e15 else { return }
            let start = Int(n), size = left.count
            if last == nil || start < last! || start > last! + size / 2 { (first, last, position) = (start, start, nil) }
            var i = last!
            while i < start { left[i % size] = 0; right[i % size] = 0; i += 1 }       // a lost chunk becomes silence
            for k in 0..<(raw.count - 16) / 4 {
                left[i % size] = Float(raw.loadUnaligned(fromByteOffset: 16 + 4 * k, as: Int16.self)) / 32768
                right[i % size] = Float(raw.loadUnaligned(fromByteOffset: 18 + 4 * k, as: Int16.self)) / 32768
                i += 1
            }
            last = i
            stamp = (n, t)
            late = max(late, RoomLink.hostNow() + clockOffset - t + ownLag)
        }
    }

    /// The room keeps enough sound in reserve for the slowest arrival.
    func takeLate() -> Double {
        defer { late = 0 }
        return min(5000, max(0, late))
    }

    /// The room asked this Mac to chirp. Ignores `lag`, because that is what's being measured.
    func chirp(heardAt room: Double) { chirpAt = room - clockOffset - ownLag }

    func tick(at: Double, count: Int, every: Double) {
        ticks = (0..<min(count, 60)).map { (at + Double($0) * every, $0 % 4 == 0) }
    }

    /// Fills outLeft and outRight with `frames` samples, the first of which is "captured" at `host` ms.
    func render(frames: Int, host: Double, rate: Double) {
        if outLeft.count < frames { outLeft = Array(repeating: 0, count: frames); outRight = outLeft }
        let heard = host + clockOffset + ownLag + lag                 // room time
        let sourceRate: Double, wanted: Double?
        switch source {
        case .none: (sourceRate, wanted) = (rate, nil)
        case .live(let l):
            sourceRate = l.rate
            wanted = stamp.map { $0.n + (heard - l.delay - $0.t) * l.rate / 1000 }
        case .song(let s, let startAt):
            sourceRate = s.rate
            wanted = (heard - startAt) * s.rate / 1000
        }
        var nudge = 0.0
        if let wanted {
            if position == nil { position = wanted.rounded(); errors = []; level = 0 }
            errors.append((position! - wanted) / sourceRate)
            if errors.count > 25 { errors.removeFirst() }
            let error = errors.sorted()[errors.count / 2]
            if errors.count > 10 {
                drift = error * 1000
                if abs(error) > 0.025 { position = wanted.rounded(); errors = []; level = 0 }     // too far off: jump
                else if abs(error) > 0.002 { nudge = max(-0.005, min(0.005, error / 2)) }          // else drift back
            }
        } else { drift = nil }

        let step = sourceRate / rate * (1 - nudge), fade: Float = 1 / 480
        for i in 0..<frames {
            var l: Float = 0, r: Float = 0
            if var p = position, wanted != nil {
                (l, r) = sample(at: p)
                p += step
                position = p
            }
            level = max(0, min(1, level + (upcoming == nil ? fade : -fade)))
            outLeft[i] = l * level
            outRight[i] = r * level
        }
        if let next = upcoming, level == 0 || wanted == nil {
            (source, upcoming, position, errors, drift) = (next, nil, nil, [], nil)
        }
        mixTests(frames: frames, host: host, heard: heard, rate: rate)
    }

    private func mixTests(frames: Int, host: Double, heard: Double, rate: Double) {
        if let at = chirpAt {
            if chirp.rate != rate { chirp = (rate, Chirp.samples(rate: rate)) }
            let from = Int(((host - at) * rate / 1000).rounded())
            for i in 0..<frames where from + i >= 0 && from + i < chirp.samples.count {
                outLeft[i] += chirp.samples[from + i] * 0.8
                outRight[i] += chirp.samples[from + i] * 0.8
            }
            if from > chirp.samples.count { chirpAt = nil }
        }
        guard !ticks.isEmpty else { return }
        for t in ticks {
            for i in 0..<frames {
                let s = (heard - t.at) / 1000 + Double(i) / rate
                guard s >= 0, s < 0.05 else { continue }
                let v = Float(sin(2 * .pi * (t.high ? 1700 : 1100) * s) * 0.6 * exp(-s * 120) * min(1, s * 1000))
                outLeft[i] += v
                outRight[i] += v
            }
        }
        ticks.removeAll { heard > $0.at + 100 }
    }

    /// Cubic interpolation, so small speed changes stay clean. Whole positions are exact.
    private func sample(at p: Double) -> (Float, Float) {
        let whole = p.rounded(.down), f = Float(p - whole), i = Int(whole)
        if f == 0 { return at(i) }
        let a = at(i - 1), b = at(i), c = at(i + 1), d = at(i + 2)
        func mix(_ a: Float, _ b: Float, _ c: Float, _ d: Float) -> Float {
            b + f / 2 * (c - a + f * (2 * a - 5 * b + 4 * c - d + f * (3 * (b - c) + d - a)))
        }
        return (mix(a.0, b.0, c.0, d.0), mix(a.1, b.1, c.1, d.1))
    }

    private func at(_ i: Int) -> (Float, Float) {
        switch source {
        case .none: return (0, 0)
        case .live:
            guard let last, i < last, i >= max(first, last - left.count) else { return (0, 0) }
            return (left[i % left.count], right[i % left.count])
        case .song(let s, _):
            guard i >= 0, i < s.frames else { return (0, 0) }
            return s.pcm.withUnsafeBytes { raw in
                let o = s.offset + i * 2 * s.channels
                let l = Float(raw.loadUnaligned(fromByteOffset: o, as: Int16.self)) / 32768
                return (l, s.channels == 1 ? l : Float(raw.loadUnaligned(fromByteOffset: o + 2, as: Int16.self)) / 32768)
            }
        }
    }

    /// Reads the 16-bit WAV files the room serves.
    static func song(id: String, wav: Data) -> Song? {
        wav.withUnsafeBytes { raw -> Song? in
            func u32(_ o: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
            func u16(_ o: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o, as: UInt16.self)) }
            guard raw.count > 44, raw[0] == 0x52, raw[8] == 0x57 else { return nil }     // RIFF, WAVE
            var at = 12, rate = 0, channels = 0
            while at + 8 <= raw.count {
                let size = u32(at + 4)
                if u32(at) == 0x20746D66, at + 24 <= raw.count {                          // "fmt "
                    guard u16(at + 8) == 1, u16(at + 22) == 16 else { return nil }
                    (channels, rate) = (u16(at + 10), u32(at + 12))
                } else if u32(at) == 0x61746164 {                                         // "data"
                    guard (1...2).contains(channels), (8000...192_000).contains(rate) else { return nil }
                    return Song(id: id, rate: Double(rate), channels: channels, pcm: wav, offset: at + 8)
                }
                at += 8 + size + size % 2
            }
            return nil
        }
    }
}

final class RoomListener: RoomLink {
    struct Status: Equatable { var text: String; var volume: Double; var lag: Double; var connected: Bool }

    let player = RoomPlayer()
    var onStatus: ((Status) -> Void)?         // main thread

    private let audio: (@escaping () -> Void) -> Void     // runs work on the engine's audio queue
    private var state: [String: Any] = [:]
    private var songs: [String: RoomPlayer.Song] = [:]
    private var loading: String?
    private var playing = ""
    private var retries = 0
    private var beat = 0

    init(audio: @escaping (@escaping () -> Void) -> Void) {
        self.audio = audio
        super.init(path: "/ws")
    }

    func start(address: String) { queue.async { self.connect(to: address) } }

    /// The same Mac in a browser counts as the same device, so only one of them plays.
    override func hello() {
        let d = UserDefaults.standard
        let key = d.string(forKey: "roomKey") ?? UUID().uuidString
        d.set(key, forKey: "roomKey")
        playing = ""
        send(["t": "hello", "key": key, "kind": "Mac", "name": Host.current().localizedName ?? "Mac", "joined": true])
        for id in songs.keys { send(["t": "ready", "id": id]) }
    }

    override func clockChanged() {
        guard clockReady else { return }
        let offset = offset
        audio { self.player.clockOffset = offset }
        if playing.isEmpty { apply() }
    }

    override func received(_ data: Data) { audio { self.player.push(data) } }

    override func received(_ m: [String: Any]) {
        switch m["t"] as? String {
        case "state":
            retries = 0
            state = m
            apply()
        case "tick":
            guard let at = m["at"] as? Double, let count = m["count"] as? Int, let every = m["every"] as? Double else { return }
            audio { self.player.tick(at: at, count: count, every: every) }
        case "chirp":
            guard m["id"] as? String == id, let at = m["at"] as? Double else { return }
            audio { self.player.chirp(heardAt: at) }
        case "replaced":
            finish("Another browser or app on this Mac took over.")
        default:
            break
        }
    }

    override func everySecond() {
        beat += 1
        guard beat % 2 == 0 else { return }
        audio {
            let drift = self.player.drift, late = self.player.takeLate()
            self.queue.async { self.send(["t": "report", "drift": drift.map { $0 as Any } ?? NSNull(), "rtt": self.rtt, "late": late]) }
        }
    }

    override func dropped(wasOpen: Bool) {
        guard retries > 0 || wasOpen, retries < 15 else { return super.dropped(wasOpen: wasOpen) }
        retries += 1
        audio { self.player.play(.none) }
        report("Reconnecting…", connected: false)
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.ended else { return }
            self.connect(to: self.address)
        }
    }

    private func report(_ text: String, connected: Bool = true) {
        let me = (state["devices"] as? [[String: Any]])?.first { $0["id"] as? String == id }
        let status = Status(text: text, volume: (me?["volume"] as? Double ?? 1) * (state["master"] as? Double ?? 1),
                            lag: me?["lag"] as? Double ?? 0, connected: connected)
        DispatchQueue.main.async { self.onStatus?(status) }
    }

    /// Make this Mac match the room.
    private func apply() {
        guard !state.isEmpty else { return }
        let queueList = state["queue"] as? [[String: Any]] ?? [], current = state["current"] as? String
        let title = queueList.first { $0["id"] as? String == current }?["title"] as? String ?? ""
        if let live = state["live"] as? [String: Any], let rate = live["rate"] as? Double,
           let delay = live["delay"] as? Double, let epoch = live["epoch"] as? Int {
            let me = (state["devices"] as? [[String: Any]])?.first { $0["id"] as? String == id }
            if me?["muted"] as? Bool == true { return report("This Mac is the one sharing") }
            report("Live from \(live["name"] as? String ?? "a Mac")")
            play("live \(live["id"] ?? "") \(epoch) \(delay)", .live(.init(rate: rate, delay: delay, epoch: epoch)))
            return
        }
        preload(wanted: [current, state["next"] as? String].compactMap { $0 })
        switch state["status"] as? String {
        case "playing":
            report(title)
            guard let current, let song = songs[current], let startAt = state["startAt"] as? Double else { return play("", .none) }
            play("song \(current) \(startAt)", .song(song, startAt: startAt))
        case "loading":
            report("Loading \(title)")
            play("none", .none)
        default:
            report(state["status"] as? String == "paused" ? "Paused: \(title)" : "Connected. Nothing is playing.")
            play("none", .none)
        }
    }

    private func play(_ key: String, _ source: RoomPlayer.Source) {
        guard clockReady, key != playing else { return }
        playing = key
        audio { self.player.play(source) }
    }

    /// Keeps the current and next songs in memory.
    private func preload(wanted: [String]) {
        for id in songs.keys where !wanted.contains(id) {
            songs[id] = nil
            send(["t": "dropped", "id": id])
        }
        guard loading == nil, let id = wanted.first(where: { songs[$0] == nil }),
              let url = URL(string: "http://\(address)/audio/\(id).wav") else { return }
        loading = id
        session.dataTask(with: url) { [weak self] data, response, _ in      // delivered on `queue`
            guard let self, !self.ended else { return }
            self.loading = nil
            if let data, (response as? HTTPURLResponse)?.statusCode == 200, let song = RoomPlayer.song(id: id, wav: data) {
                self.songs[id] = song
                self.send(["t": "ready", "id": id])
                self.apply()
            } else {
                self.send(["t": "failed", "id": id])
                self.queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.apply() }
            }
        }.resume()
    }
}
