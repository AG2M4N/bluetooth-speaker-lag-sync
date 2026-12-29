// EchoSync — plays your Mac's sound on several speakers at once, in sync.
//
// How it works:
//   Every speaker has its own lag (Bluetooth Echos are ~150–350 ms behind the
//   Mac's own speakers). EchoSync captures all system audio with a Core Audio
//   process tap, mutes it at its normal output, and plays it on every selected
//   speaker through one aggregate device. Each speaker reads from the same delay
//   line at its own offset, so faster speakers wait for the slowest one.
//   Auto-match measures each speaker's lag with the Mac microphone.
//
// Requires macOS 14.2+ (Core Audio process taps).

import SwiftUI
import AppKit
import CoreAudio
import AudioToolbox
import AVFoundation
import CoreImage.CIFilterBuiltins
import Accelerate

// MARK: - Core Audio helpers

enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<T: BitwiseCopyable>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default def: T) -> T {
        var addr = address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        var v = def
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr ? v : def
    }

    static func string(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var cf: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cf) == noErr, let cf else { return nil }
        return cf.takeRetainedValue() as String
    }

    static func deviceIDs() -> [AudioDeviceID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func outputChannels(_ id: AudioDeviceID) -> Int { channels(id, kAudioObjectPropertyScopeOutput) }
    static func inputChannels(_ id: AudioDeviceID) -> Int { channels(id, kAudioObjectPropertyScopeInput) }

    /// The Mac's own microphone (not an iPhone / Continuity or Bluetooth mic).
    static func builtInMic() -> AudioDeviceID? {
        deviceIDs().first {
            inputChannels($0) > 0 &&
            value($0, kAudioDevicePropertyTransportType, default: UInt32(0)) == kAudioDeviceTransportTypeBuiltIn
        }
    }

    static func channels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func device(forUID uid: String) -> AudioDeviceID? {
        deviceIDs().first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static var defaultOutput: AudioDeviceID {
        value(system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioDeviceID(kAudioObjectUnknown))
    }

    @discardableResult
    static func setDefaultOutput(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var v = id
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &v) == noErr
    }

    static func ownProcessObject() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return (st == noErr && obj != kAudioObjectUnknown) ? obj : nil
    }
}

extension CA {
    static func streamCount(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    /// A private aggregate device. The first sub-device is the clock; the rest are
    /// drift-corrected so they never slowly wander apart. Optionally adds a process tap
    /// as an extra input.
    static func makeAggregate(subDevices: [String], tapUID: String? = nil) throws -> AudioObjectID {
        guard let main = subDevices.first else { throw SyncError("No speakers selected") }
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "EchoSync",
            kAudioAggregateDeviceUIDKey: "EchoSync-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: main,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: subDevices.map {
                [kAudioSubDeviceUIDKey: $0, kAudioSubDeviceDriftCompensationKey: $0 == main ? 0 : 1] as [String: Any]
            },
        ]
        if let tapUID {
            desc[kAudioAggregateDeviceTapAutoStartKey] = false      // run even while nothing is playing
            desc[kAudioAggregateDeviceTapListKey] = [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]]
        }
        var id = AudioObjectID(kAudioObjectUnknown)
        let st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
        guard st == noErr else { throw SyncError("Couldn't combine the speakers", st) }
        return id
    }

    /// Where each sub-device's buffers sit inside the aggregate's buffer list.
    static func bufferRanges(aggregate: AudioObjectID, subDevices: [String],
                             scope: AudioObjectPropertyScope) throws -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var next = 0
        for uid in subDevices {
            guard let id = device(forUID: uid) else { throw SyncError("A speaker disappeared") }
            let n = streamCount(id, scope)
            ranges.append(next..<(next + n))
            next += n
        }
        if scope == kAudioObjectPropertyScopeOutput, streamCount(aggregate, scope) != next {
            throw SyncError("Unexpected speaker layout (\(streamCount(aggregate, scope)) vs \(next) streams)")
        }
        return ranges
    }
}

struct OutputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32
    var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    var icon: String { isBuiltIn ? "laptopcomputer" : isBluetooth ? "hifispeaker" : "speaker.wave.2" }

    /// Real speakers only: no virtual devices, aggregates or Multi-Output devices.
    static func all() -> [OutputDevice] {
        let skip: Set<UInt32> = [kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate,
                                 kAudioDeviceTransportTypeVirtual]
        return CA.deviceIDs().compactMap { id in
            guard CA.outputChannels(id) > 0,
                  let uid = CA.string(id, kAudioDevicePropertyDeviceUID),
                  let name = CA.string(id, kAudioObjectPropertyName) else { return nil }
            let transport: UInt32 = CA.value(id, kAudioDevicePropertyTransportType, default: 0)
            if skip.contains(transport) || name.hasPrefix("EchoSync") { return nil }
            return OutputDevice(id: id, uid: uid, name: name, transport: transport)
        }
    }
}

struct SyncError: LocalizedError {
    let message: String
    init(_ message: String, _ status: OSStatus? = nil) {
        self.message = status.map { "\(message) (error \($0))" } ?? message
    }
    var errorDescription: String? { message }
}

typealias Channel = (ptr: UnsafeMutablePointer<Float>, stride: Int)

/// First two channels found in buffers[range] (mono devices get the same pointer twice).
@inline(__always)
func stereoPair(_ list: UnsafeMutableAudioBufferListPointer, _ range: Range<Int>) -> (Channel?, Channel?, Int) {
    var l: Channel?, r: Channel?
    var frames = 0
    for b in range where b < list.count {
        let buf = list[b]
        guard let data = buf.mData, buf.mNumberChannels > 0 else { continue }
        let ch = Int(buf.mNumberChannels)
        let p = data.assumingMemoryBound(to: Float.self)
        frames = Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * ch)
        for c in 0..<ch {
            if l == nil { l = (p + c, ch) } else if r == nil { r = (p + c, ch) }
        }
    }
    return (l, r ?? l, frames)
}

@inline(__always)
func silence(_ list: UnsafeMutableAudioBufferListPointer) {
    for buf in list { if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) } }
}

// MARK: - Sync engine: system audio -> one delay line -> every speaker at its own delay
//
// All apps' audio is captured with a process tap and muted at its normal output.
// EchoSync then plays it on every selected speaker through one aggregate device,
// each reading from the same delay line at its own offset. Faster speakers get a
// longer delay so they land together with the slowest one.

final class SyncEngine {
    struct Route { var range: Range<Int>; var delayFrames: Int; var gain: Float }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "EchoSync.io", qos: .userInteractive)

    // Interleaved stereo delay line; 6 s at 192 kHz, more than a room ever runs behind.
    private let ringFrames = 192_000 * 6
    private let ring: UnsafeMutablePointer<Float>
    private var writeIndex = 0

    private var routes: UnsafeMutablePointer<Route>?
    private var routeCount = 0
    private(set) var uids: [String] = []
    private(set) var sampleRate: Double = 48_000
    var isRunning: Bool { procID != nil }

    // Sharing with a Speaker Room. Touched only on `queue` once audio is running.
    private var player: RoomPlayer?       // set while playing a room from another computer
    private var share: RoomShare?
    private var chunker: ShareChunker?
    private var hushed = false
    private var written = 0               // frames captured since start
    private var timeBase: Double?         // host time (ms) at which frame 0 was captured, smoothed
    private var baseFrames = 0            // extra delay for every speaker, so the Mac waits for the room
    private var chirp: [Float] = []
    private var chirpAt = Int.max         // capture position the room's test chirp is mixed in at

    init() {
        ring = .allocate(capacity: ringFrames * 2)
        ring.initialize(repeating: 0, count: ringFrames * 2)
    }

    deinit { stop(); ring.deallocate() }

    /// Start or stop sending captured sound to a room. Takes effect at once and survives restarts.
    func setShare(_ share: RoomShare?) {
        queue.sync {
            self.share = share
            chunker = nil
            if share == nil { baseFrames = 0 }
        }
    }

    /// Replaces this Mac's sound with silence, here and in the room, while Auto-match listens.
    func hush(_ on: Bool) { queue.sync { hushed = on } }

    func setBaseDelay(ms: Double) { queue.sync { baseFrames = frames(ms) } }

    /// Play the room's test chirp as if it had been captured at this host time.
    func playChirp(capturedAt hostMs: Double) {
        let samples = Chirp.samples(rate: sampleRate)
        queue.sync {
            guard let timeBase else { return }
            chirp = samples
            chirpAt = Int((hostMs - timeBase) * sampleRate / 1000)
        }
    }

    private func frames(_ ms: Double) -> Int { min(ringFrames - 1, max(0, Int(ms / 1000 * sampleRate))) }

    /// Runs work on the audio queue, where RoomPlayer lives.
    func perform(_ work: @escaping () -> Void) { queue.async(execute: work) }

    /// Plays this Mac's sound, or a room's sound when given a player.
    func start(uids: [String], delaysMs: [Double], gains: [Float], player: RoomPlayer? = nil) throws {
        stop()
        self.player = player
        let tapUID = player == nil ? try createTap() : nil
        try route(uids: uids, delaysMs: delaysMs, gains: gains, tapUID: tapUID)
    }

    private func createTap() throws -> String {
        guard let me = CA.ownProcessObject() else { throw SyncError("Couldn't identify EchoSync to Core Audio") }

        // Tap everything except ourselves, and silence it at its usual output while we play it.
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        tapDesc.uuid = UUID()
        tapDesc.name = "EchoSync Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped
        let st = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard st == noErr else { tapID = AudioObjectID(kAudioObjectUnknown); throw SyncError("Couldn't capture system audio", st) }
        return tapDesc.uuid.uuidString
    }

    private func route(uids: [String], delaysMs: [Double], gains: [Float], tapUID: String?) throws {
        do {
            aggregateID = try CA.makeAggregate(subDevices: uids, tapUID: tapUID)
            let ranges = try CA.bufferRanges(aggregate: aggregateID, subDevices: uids, scope: kAudioObjectPropertyScopeOutput)
            sampleRate = CA.value(aggregateID, kAudioDevicePropertyNominalSampleRate, default: 48_000.0)
            let r = UnsafeMutablePointer<Route>.allocate(capacity: uids.count)
            for i in uids.indices {
                r.advanced(by: i).initialize(to: Route(range: ranges[i], delayFrames: frames(delaysMs[i]), gain: gains[i]))
            }
            routes = r
            routeCount = uids.count
            self.uids = uids
        } catch { stop(); throw error }

        ring.update(repeating: 0, count: ringFrames * 2)
        writeIndex = 0
        written = 0
        timeBase = nil
        chunker = nil
        chirpAt = .max

        var st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [unowned self] now, input, time, output, _ in
            // Without a tap there is no input, so the cycle's own start time stands in for it.
            let stamp = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee : now.pointee
            let captured = stamp.mFlags.contains(.hostTimeValid) ? RoomShare.ms(stamp.mHostTime) : RoomShare.hostNow()
            self.render(input: input, capturedAt: captured, output: output)
        }
        guard st == noErr else { procID = nil; stop(); throw SyncError("Couldn't start audio", st) }
        st = AudioDeviceStart(aggregateID, procID)
        guard st == noErr else { stop(); throw SyncError("Couldn't start audio", st) }
    }

    func set(uid: String, delayMs: Double, gain: Float) {
        guard let routes, let i = uids.firstIndex(of: uid) else { return }
        routes[i].delayFrames = frames(delayMs)
        routes[i].gain = gain
    }

    func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        routes?.deallocate()
        routes = nil
        routeCount = 0
        uids = []
    }

    private func render(input: UnsafePointer<AudioBufferList>, capturedAt: Double, output: UnsafeMutablePointer<AudioBufferList>) {
        // The tap's stereo pair is the last two input channels.
        var srcL: Channel?, srcR: Channel?
        var inFrames = 0
        for buf in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            guard let data = buf.mData, buf.mNumberChannels > 0 else { continue }
            let ch = Int(buf.mNumberChannels)
            let p = data.assumingMemoryBound(to: Float.self)
            inFrames = Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * ch)
            for c in 0..<ch { srcL = srcR; srcR = (p + c, ch) }
        }
        if srcL == nil { srcL = srcR }

        let out = UnsafeMutableAudioBufferListPointer(output)
        silence(out)
        guard let routes, routeCount > 0 else { return }
        if player != nil { inFrames = stereoPair(out, routes[0].range).2 }

        // Which moment each captured frame belongs to. Smoothed, because cycle times jitter a little.
        let first = written
        written += inFrames
        let measured = capturedAt - Double(first) * 1000 / sampleRate
        if let base = timeBase, abs(measured - base) < 20 { timeBase = base + (measured - base) * 0.02 } else { timeBase = measured }

        // Write this cycle's audio into the delay line. A room's sound goes in as if it had just been captured.
        let n = ringFrames
        let start = writeIndex
        var w = start
        if let player, let timeBase {
            player.render(frames: inFrames, host: timeBase + Double(first) * 1000 / sampleRate, rate: sampleRate)
            for i in 0..<inFrames {
                ring[2 * w] = player.outLeft[i]
                ring[2 * w + 1] = player.outRight[i]
                w += 1; if w == n { w = 0 }
            }
        } else {
            for i in 0..<inFrames {
                ring[2 * w] = hushed ? 0 : srcL.map { $0.ptr[i * $0.stride] } ?? 0
                ring[2 * w + 1] = hushed ? 0 : srcR.map { $0.ptr[i * $0.stride] } ?? 0
                w += 1; if w == n { w = 0 }
            }
        }
        writeIndex = w
        if let share, let timeBase {
            if chunker == nil { chunker = ShareChunker(share: share, rate: sampleRate, first: first) }
            for i in 0..<inFrames {
                let at = 2 * ((start + i) % n)
                chunker!.add(ring[at], ring[at + 1])
            }
            chunker!.flush(timeBase: timeBase, rate: sampleRate)
        }

        // Each speaker reads it back at its own delay.
        for r in 0..<routeCount {
            let route = routes[r]
            let (dl, dr, frames) = stereoPair(out, route.range)
            guard let dl, let dr else { continue }
            let delay = min(n - 1, route.delayFrames + baseFrames)
            var ri = start - delay
            if ri < 0 { ri += n }
            let g = route.gain
            let chirpFrom = chirpAt == .max ? Int.min : first - delay - chirpAt   // position in the chirp
            for i in 0..<frames {
                dl.ptr[i * dl.stride] = ring[2 * ri] * g
                if dr.ptr != dl.ptr { dr.ptr[i * dr.stride] = ring[2 * ri + 1] * g }
                else { dl.ptr[i * dl.stride] = (ring[2 * ri] + ring[2 * ri + 1]) * 0.5 * g }
                if chirpFrom != .min, chirpFrom + i >= 0, chirpFrom + i < chirp.count {
                    let c = chirp[chirpFrom + i] * 0.8
                    dl.ptr[i * dl.stride] += c
                    if dr.ptr != dl.ptr { dr.ptr[i * dr.stride] += c }
                }
                ri += 1; if ri == n { ri = 0 }
            }
        }
    }
}

// MARK: - Auto-match: measure each speaker's lag with the Mac microphone
//
// The mic and all the speakers go into one aggregate device so they share one
// clock. A short chirp is written to one speaker at a known sample position,
// and the position where the mic hears it gives that speaker's lag. Doing this
// for every speaker tells us who is slowest, and how much to delay the others.

enum Chirp {
    static let duration = 0.05

    /// 1→8 kHz linear sweep with a Hann window: a sharp, unmistakable peak when correlated.
    static func samples(rate: Double) -> [Float] {
        let n = Int(duration * rate)
        let f0 = 1_000.0, f1 = 8_000.0
        return (0..<n).map { i in
            let t = Double(i) / rate
            let phase = 2 * Double.pi * (f0 * t + (f1 - f0) / (2 * duration) * t * t)
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
            return Float(sin(phase) * window)
        }
    }

    /// Sample index where the chirp arrives in a mic recording, or nil if it wasn't clearly heard.
    static func arrival(recording: [Float], rate: Double) -> Int? {
        let template = samples(rate: rate)
        let p = template.count
        guard recording.count > p * 4 else { return nil }
        let n = recording.count - p + 1

        // Matched filter, then a 1 ms smoothed envelope.
        var corr = [Float](repeating: 0, count: n)
        vDSP_conv(recording, 1, template, 1, &corr, 1, vDSP_Length(n), vDSP_Length(p))
        vDSP_vabs(corr, 1, &corr, 1, vDSP_Length(n))
        let w = max(1, Int(rate / 1000))
        var env = [Float](repeating: 0, count: n)
        var acc: Float = 0
        for i in 0..<n {
            acc += corr[i]
            if i >= w { acc -= corr[i - w] }
            env[i] = acc / Float(w)
        }

        var peak: Float = 0
        var idx: vDSP_Length = 0
        vDSP_maxvi(env, 1, &peak, &idx, vDSP_Length(n))
        let mean = env.reduce(0, +) / Float(n)
        guard peak > mean * 10 else { return nil }

        // If a strong arrival came shortly before the loudest one, that earlier one is
        // the direct sound and the loudest was a reflection.
        let loudest = Int(idx)
        let lookback = Int(0.03 * rate)
        var first = loudest
        for i in max(0, loudest - lookback)..<loudest where env[i] >= peak * 0.6 { first = i; break }
        var best = first
        for i in first..<min(n, first + w * 2) where env[i] > env[best] { best = i }
        return best
    }
}

enum Alignment {
    /// Delay each speaker needs so all of them line up with the slowest one.
    static func delays(latencies: [Double]) -> [Double] {
        let slowest = latencies.max() ?? 0
        return latencies.map { (slowest - $0).rounded() }
    }

    /// Median of the trials that agree with it (within `tolerance` ms), or nil if too few agree.
    static func robustLatency(_ trials: [Double], tolerance: Double = 10, minAgree: Int = 2) -> Double? {
        let s = trials.sorted()
        guard !s.isEmpty else { return nil }
        let median = s[s.count / 2]
        let ok = s.filter { abs($0 - median) <= tolerance }
        return ok.count >= minAgree ? ok.reduce(0, +) / Double(ok.count) : nil
    }
}

final class LatencyProbe {
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "EchoSync.probe", qos: .userInteractive)

    private var outRanges: UnsafeMutablePointer<Range<Int>>?
    private var routeCount = 0
    private var micRange = 0..<0

    private var rec: UnsafeMutablePointer<Float>?
    private var recFrames = 0
    private var chirp: UnsafeMutablePointer<Float>?
    private var chirpLen = 0

    // Shared with the IO thread.
    private var frame = 0
    private var target = -1
    private var chirpAt = Int.max
    private var seed: UInt32 = 22_222

    private(set) var sampleRate: Double = 48_000

    func start(uids: [String], micUID: String) throws {
        stop()
        let subs = uids + [micUID]
        aggregateID = try CA.makeAggregate(subDevices: subs)
        do {
            let outs = try CA.bufferRanges(aggregate: aggregateID, subDevices: subs, scope: kAudioObjectPropertyScopeOutput)
            let ins = try CA.bufferRanges(aggregate: aggregateID, subDevices: subs, scope: kAudioObjectPropertyScopeInput)
            micRange = ins.last ?? 0..<0
            guard !micRange.isEmpty else { throw SyncError("The microphone isn't available") }
            let r = UnsafeMutablePointer<Range<Int>>.allocate(capacity: uids.count)
            for i in uids.indices { r.advanced(by: i).initialize(to: outs[i]) }
            outRanges = r
            routeCount = uids.count
        } catch { stop(); throw error }

        sampleRate = CA.value(aggregateID, kAudioDevicePropertyNominalSampleRate, default: 48_000.0)
        recFrames = Int(sampleRate * 10)
        rec = .allocate(capacity: recFrames)
        rec!.initialize(repeating: 0, count: recFrames)
        let c = Chirp.samples(rate: sampleRate)
        chirpLen = c.count
        chirp = .allocate(capacity: chirpLen)
        chirp!.initialize(from: c, count: chirpLen)
        frame = 0; target = -1; chirpAt = .max

        var st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [unowned self] _, input, _, output, _ in
            self.render(input: input, output: output)
        }
        guard st == noErr else { procID = nil; stop(); throw SyncError("Couldn't start the test", st) }
        st = AudioDeviceStart(aggregateID, procID)
        guard st == noErr else { stop(); throw SyncError("Couldn't start the test", st) }
    }

    func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        outRanges?.deallocate(); outRanges = nil; routeCount = 0
        rec?.deallocate(); rec = nil
        chirp?.deallocate(); chirp = nil
    }

    /// Chirps on one speaker and returns its lag in ms (speaker + mic + air), or nil.
    @MainActor
    func measure(route: Int) async -> Double? {
        guard procID != nil, let rec else { return nil }
        let at = frame + Int(0.25 * sampleRate)
        let window = Int(1.2 * sampleRate)
        chirpAt = at
        target = route
        let deadline = Date().addingTimeInterval(4)
        while frame < at + window {
            if Date() > deadline { target = -1; return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
        target = -1
        let recording = (0..<window).map { rec[(at + $0) % recFrames] }
        return Chirp.arrival(recording: recording, rate: sampleRate).map { Double($0) / sampleRate * 1000 }
    }

    private func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        guard let rec, let chirp, let outRanges else { return }
        let (mic, _, inFrames) = stereoPair(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), micRange)
        if let mic {
            for i in 0..<inFrames { rec[(frame + i) % recFrames] = mic.ptr[i * mic.stride] }
        }

        let out = UnsafeMutableAudioBufferListPointer(output)
        silence(out)
        var frames = inFrames
        let t = target, at = chirpAt
        for r in 0..<routeCount {
            let (l, rr, n) = stereoPair(out, outRanges[r])
            frames = max(frames, n)
            guard let l, let rr else { continue }
            for i in 0..<n {
                // Very faint noise keeps Bluetooth speakers from going idle between chirps.
                seed = seed &* 1_664_525 &+ 1_013_904_223
                var v = (Float(seed >> 9) / Float(1 << 23) - 0.5) * 0.001
                if r == t {
                    let k = frame + i - at
                    if k >= 0 && k < chirpLen { v += chirp[k] * 0.8 }
                }
                l.ptr[i * l.stride] = v
                if rr.ptr != l.ptr { rr.ptr[i * rr.stride] = v }
            }
        }
        frame += frames
    }
}

// MARK: - App model

struct SpeakerSettings: Codable, Equatable {
    var enabled: Bool
    var delayMs: Double
    var volume: Double
    var latencyMs: Double?
}

@MainActor
final class AppModel: ObservableObject {
    @Published var devices: [OutputDevice] = []
    @Published var settings: [String: SpeakerSettings] = [:] { didSet { save(); pushToEngine() } }
    @Published var masterVolume: Double { didSet { UserDefaults.standard.set(masterVolume, forKey: "masterVolume"); pushToEngine() } }
    @Published var running = false
    @Published var calibrating = false
    @Published var status = AppModel.idleStatus

    @Published var sharing = false
    @Published var shareStatus = AppModel.shareHint

    static let shared = AppModel()
    static let idleStatus = "Press Start to play on the speakers below."
    static let shareHint = "Play this Mac's sound on every device in the room"
    let server = RoomServer()
    private let engine = SyncEngine()
    private var room: RoomShare?
    private var roomState: RoomState?
    private var chirped: (device: String, at: Double)?

    @Published var joined: String?              // name of the room on another computer we're playing
    @Published var joinStatus = ""
    let finder = RoomFinder()
    let updater = Updater()
    private var listener: RoomListener?
    private var listening: RoomListener.Status?
    private var resumeAfterRoom = false
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init() {
        let d = UserDefaults.standard
        masterVolume = d.object(forKey: "masterVolume") as? Double ?? 0.8
        if let data = d.data(forKey: "speakers"),
           let saved = try? JSONDecoder().decode([String: SpeakerSettings].self, from: data) {
            settings = saved
        }
        refreshDevices()
        listen(kAudioHardwarePropertyDevices) { [weak self] in self?.devicesChanged() }
    }

    private func listen(_ selector: AudioObjectPropertySelector, _ handler: @escaping @MainActor () -> Void) {
        var addr = CA.address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in Task { @MainActor in handler() } }
        AudioObjectAddPropertyListenerBlock(CA.system, &addr, DispatchQueue.main, block)
        listeners.append((addr, block))
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "speakers") }
    }

    /// Selected speakers, Mac speakers first (they make the steadiest clock).
    var selected: [OutputDevice] {
        devices.filter { settings[$0.uid]?.enabled == true }.sorted { $0.isBuiltIn && !$1.isBuiltIn }
    }

    func refreshDevices() {
        devices = OutputDevice.all()
        var s = settings
        for dev in devices where s[dev.uid] == nil {
            // First time we see a speaker: use the Mac speakers and Bluetooth speakers.
            let legacy = UserDefaults.standard.object(forKey: "delayMs") as? Double ?? 250
            s[dev.uid] = SpeakerSettings(enabled: dev.isBuiltIn || dev.isBluetooth,
                                         delayMs: dev.isBuiltIn ? legacy : 0, volume: 1)
        }
        if s != settings { settings = s }
    }

    private func devicesChanged() {
        refreshDevices()
        if running, engine.uids.contains(where: { CA.device(forUID: $0) == nil }) {
            stop()
            status = "Stopped: a speaker disconnected"
        }
    }

    func setEnabled(_ uid: String, _ on: Bool) {
        settings[uid]?.enabled = on
        if running { start() }
    }

    private func pushToEngine() {
        guard running else { return }
        for uid in engine.uids {
            guard let s = settings[uid] else { continue }
            engine.set(uid: uid, delayMs: s.delayMs, gain: gain(s))
        }
        updateRoomDelay()
    }

    private func gain(_ s: SpeakerSettings) -> Float {
        let v = roomState?.volume ?? listening?.volume ?? 1
        return Float(s.volume * masterVolume * v * v)
    }

    // MARK: Speaker Room

    /// Names of the devices playing this Mac's sound.
    var listenerNames: [String] { roomState?.listeners ?? [] }

    /// How long after capture the Mac's own speakers are heard. Auto-match's numbers only hold for the
    /// set of speakers they were measured with: a Bluetooth speaker in the mix slows the others down too.
    private var ownLag: Double {
        let current = Set(selected.map(\.uid)), measured = Set(settings.filter { $0.value.latencyMs != nil }.keys)
        return selected.compactMap { d in
            guard let s = settings[d.uid] else { return nil }
            return s.delayMs + (current == measured ? s.latencyMs! : d.isBluetooth ? 300 : 50)
        }.max() ?? 50
    }

    private func updateRoomDelay() {
        if let player = listener?.player {
            let own = ownLag, lag = listening?.lag ?? 0
            engine.perform {
                guard player.ownLag != own || player.lag != lag else { return }
                (player.ownLag, player.lag) = (own, lag)
                player.resync()
            }
        }
        guard let roomState else { return }
        engine.setBaseDelay(ms: roomState.delay - ownLag - roomState.lag)
    }

    func setSharing(_ on: Bool) {
        guard on != sharing else { return }
        guard on else { return endSharing(Self.shareHint) }
        if listener != nil {                    // sharing needs this Mac's own sound back
            dropRoom()
            if running { start() }
        }
        sharing = true
        shareStatus = "Connecting to the room…"
        Task {
            let up = await server.start()
            guard sharing, room == nil else { return }      // switched off again meanwhile
            if up { beginSharing() } else { endSharing("The room isn't running.") }
        }
    }

    private func beginSharing() {
        if !running { start() }
        guard running else { return endSharing(status) }
        let share = RoomShare()
        share.onState = { [weak self, weak share] state in
            guard let self, self.room === share else { return }
            self.roomState = state
            self.pushToEngine()
            self.shareStatus = Self.liveStatus(state)
        }
        share.onChirp = { [weak self] device, heardAt in
            guard let self, let state = self.roomState else { return }
            self.chirped = (device, heardAt)
            guard state.devices.contains(where: { $0.isMe && $0.id == device }) else { return }
            // The lag setting is what's being measured, so take it back out.
            self.engine.playChirp(capturedAt: heardAt - state.delay + state.lag)
        }
        share.onEnd = { [weak self, weak share] reason in
            guard let self, self.room === share else { return }
            self.endSharing(reason)
        }
        room = share
        attachShare()
    }

    /// "Live on iPhone, Kitchen iPad and 2 more, 0.9 s behind"
    static func liveStatus(_ state: RoomState) -> String {
        var names = state.listeners
        guard !names.isEmpty else { return "Live. Join from another device to hear it there." }
        if names.count > 4 { names = names.prefix(3) + ["\(names.count - 3) more"] }
        let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
        return "Live on \(list), \(String(format: "%.1f", state.delay / 1000)) s behind"
    }

    private func attachShare() {
        guard let room else { return }
        engine.setShare(room)
        room.start(name: Host.current().localizedName ?? "Mac", rate: engine.sampleRate)
        updateRoomDelay()
    }

    // MARK: Playing a room from another computer

    func join(_ name: String, address: String) {
        if sharing { endSharing(Self.shareHint) }
        resumeAfterRoom = listener == nil ? running : resumeAfterRoom
        dropRoom()
        let l = RoomListener { [engine] work in engine.perform(work) }
        l.onStatus = { [weak self, weak l] status in
            guard let self, self.listener === l else { return }
            self.listening = status
            self.joinStatus = status.text
            self.pushToEngine()
        }
        l.onEnd = { [weak self, weak l] reason in
            guard let self, self.listener === l else { return }
            self.leaveRoom(reason)
        }
        (listener, joined, joinStatus) = (l, name, "Connecting…")
        start()
        guard running else { return leaveRoom(status) }
        l.start(address: address)
    }

    func leaveRoom(_ message: String = "") {
        dropRoom()
        if resumeAfterRoom { start() } else { stop() }
        joinStatus = message
    }

    private func dropRoom() {
        listener?.stop()
        (listener, listening, joined, joinStatus) = (nil, nil, nil, "")
    }

    /// Starts or stops the room itself.
    func setRoom(_ on: Bool) {
        if on { Task { _ = await server.start() } } else {
            if sharing { endSharing(Self.shareHint) }
            server.stop()
        }
    }

    private func endSharing(_ message: String) {
        room?.stop()
        room = nil
        roomState = nil
        engine.setShare(nil)
        sharing = false
        shareStatus = message
        pushToEngine()
    }

    func start() {
        let sel = selected
        guard !sel.isEmpty else { stop(); status = "Pick at least one speaker"; return }
        let s = sel.map { settings[$0.uid]! }
        do {
            try engine.start(uids: sel.map(\.uid), delaysMs: s.map(\.delayMs),
                             gains: s.map(gain), player: listener?.player)
            running = true
            attachShare()
            updateRoomDelay()
            status = "Playing on \(sel.count) speaker\(sel.count == 1 ? "" : "s")"
        } catch {
            running = false
            if sharing { endSharing(Self.shareHint) }
            dropRoom()
            status = error.localizedDescription
        }
    }

    func stop() {
        if sharing { endSharing(Self.shareHint) }
        dropRoom()
        running = false
        engine.stop()
        status = AppModel.idleStatus
    }

    /// The overall lag everyone is matched to (the slowest speaker), if measured.
    var matchedLag: (ms: Int, name: String)? {
        let lat = selected.compactMap { d in settings[d.uid]?.latencyMs.map { (d.name, $0) } }
        guard lat.count == selected.count, let slow = lat.max(by: { $0.1 < $1.1 }) else { return nil }
        return (Int(slow.1), slow.0)
    }

    // MARK: Auto-match

    /// While sharing, the speakers to line up are the ones in the room: each device chirps in turn, this
    /// Mac's microphone listens, and the room is told how much later than the fastest each one is.
    private func matchRoom() async {
        guard let room, let devices = roomState?.devices, devices.count >= 2 else {
            status = "Join the room on another device first, then match"; return
        }
        status = "Asking for microphone access…"
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            status = "Microphone access is off. Turn it on in System Settings → Privacy & Security → Microphone."
            return
        }
        let mic = MicRecorder()
        do { try mic.start() } catch { status = error.localizedDescription; return }
        calibrating = true
        engine.hush(true)
        defer {
            engine.hush(false)
            mic.stop()
            calibrating = false
        }
        status = "Pausing the sound to listen…"
        try? await Task.sleep(for: .milliseconds(Int((roomState?.delay ?? 0) + 500)))

        var trials = Array(repeating: [Double](), count: devices.count)
        for round in 1...3 {
            for (i, device) in devices.enumerated() {
                status = "Listening to \(device.name)… (\(round)/3)"
                chirped = nil
                room.askToChirp(device.id)
                for _ in 0..<60 where chirped?.device != device.id { try? await Task.sleep(for: .milliseconds(50)) }
                guard self.room === room, sharing else { return }
                guard let chirped, chirped.device == device.id else { continue }
                let done = chirped.at + 1300
                try? await Task.sleep(for: .milliseconds(Int(max(0, done - RoomLink.hostNow()))))
                // The microphone's own delay is the same for every device, so it cancels out.
                let heard = mic.recording(from: chirped.at - 100, ms: 1350)
                if let hit = Chirp.arrival(recording: heard, rate: mic.rate) { trials[i].append(Double(hit) / mic.rate * 1000 - 100) }
            }
        }
        let lags = trials.map { Alignment.robustLatency($0) }
        let missed = devices.indices.filter { lags[$0] == nil }.map { devices[$0].name }.joined(separator: ", ")
        guard let fastest = lags.compactMap({ $0 }).min(), lags.compactMap({ $0 }).count >= 2 else {
            status = "Couldn't clearly hear \(missed). Turn it up, bring it closer to this Mac and try again."
            return
        }
        for (device, lag) in zip(devices, lags) { if let lag { room.setLag(device.id, ms: (lag - fastest).rounded()) } }
        status = missed.isEmpty ? "Matched \(devices.count) devices in the room"
            : "Matched the others, but couldn't clearly hear \(missed)"
    }

    func autoMatch() async {
        guard !calibrating else { return }
        if sharing { return await matchRoom() }
        let sel = selected
        guard sel.count >= 2 else { status = "Turn on two speakers, or share to a room, to match them"; return }
        guard let mic = CA.builtInMic(), let micUID = CA.string(mic, kAudioDevicePropertyDeviceUID) else {
            status = "No built-in microphone found"; return
        }
        status = "Asking for microphone access…"
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            status = "Microphone access is off. Turn it on in System Settings → Privacy & Security → Microphone."
            return
        }

        calibrating = true
        defer { calibrating = false }
        let wasRunning = running
        if running { engine.stop(); running = false }

        let probe = LatencyProbe()
        do { try probe.start(uids: sel.map(\.uid), micUID: micUID) } catch {
            status = "Couldn't start the test: \(error.localizedDescription)"
            if wasRunning { start() }
            return
        }
        try? await Task.sleep(for: .milliseconds(800))   // let Bluetooth speakers wake up

        let rounds = 3
        var trials = Array(repeating: [Double](), count: sel.count)
        for round in 1...rounds {
            for (i, dev) in sel.enumerated() {
                status = "Listening to \(dev.name)… (\(round)/\(rounds))"
                if let ms = await probe.measure(route: i) { trials[i].append(ms) }
            }
        }
        probe.stop()

        let latencies = trials.map { Alignment.robustLatency($0) }
        let missed = sel.indices.filter { latencies[$0] == nil }.map { sel[$0].name }
        guard missed.isEmpty else {
            status = "Couldn't clearly hear \(missed.joined(separator: ", ")). Pause music, turn it up, keep the room quiet, and try again."
            if wasRunning { start() }
            return
        }

        let lat = latencies.map { $0! }
        let delays = Alignment.delays(latencies: lat)
        var s = settings
        for uid in s.keys { s[uid]?.latencyMs = nil }   // measured with other speakers, so no longer true
        for (i, dev) in sel.enumerated() {
            s[dev.uid]?.latencyMs = lat[i].rounded()
            s[dev.uid]?.delayMs = delays[i]
        }
        settings = s
        start()
        if running, let lag = matchedLag {
            status = "Matched \(sel.count) speakers. Everyone now waits for \(lag.name)."
        }
    }
}

// MARK: - UI

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// Black, with flat blocks of one bold colour at a time. Nothing is rounded and nothing glows.
enum Palette {
    static let bg = Color(hex: 0x0B0B0B)
    static let card = Color(hex: 0x161616)
    static let cardHover = Color(hex: 0x1C1C1C)
    static let raised = Color(hex: 0x292929)
    static let border = Color(hex: 0x2D2D2D)
    static let text = Color(hex: 0xF4F4F2)
    static let muted = Color(hex: 0x929290)
    static let track = Color(hex: 0x3C3C3B)
    static let ink = Color(hex: 0x101010)          // text on a light colour
    static let yellow = Color(hex: 0xF7EB67)       // the one thing to press, and whatever is on
    static let yellowEdge = Color(hex: 0xB5A93A)
    static let violet = Color(hex: 0x564FD6)       // off
    static let sage = Color(hex: 0x7FB588)         // playing
    static let pink = Color(hex: 0xE394AC)         // listening, and anything that needs attention
    static let good = Color(hex: 0x9BD0A4)
}

extension Font {
    static func headline(_ size: CGFloat) -> Font { .system(size: size, weight: .medium, design: .serif) }
}

/// Small spaced-out capitals above a section.
struct SectionLabel: View {
    let text: String
    var color: Color = Palette.muted
    var body: some View {
        Text(text.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(1.8).foregroundStyle(color)
    }
}

/// A flat square that takes on its colour when the thing it stands for is on.
struct IconTile: View {
    let systemName: String
    var on = true
    var size: CGFloat = 32
    var tint: Color = Palette.yellow
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(on ? Palette.ink : Palette.muted)
            .frame(width: size, height: size)
            .background(on ? tint : Palette.raised)
            .animation(.smooth(duration: 0.25), value: on)
    }
}

struct PulseDot: View {
    let color: Color
    let pulsing: Bool
    @State private var animate = false

    var body: some View {
        ZStack {
            if pulsing {
                Circle().fill(color.opacity(0.5)).scaleEffect(animate ? 2.6 : 1).opacity(animate ? 0 : 0.8)
            }
            Circle().fill(color)
        }
        .frame(width: 6, height: 6)
        .onAppear {
            guard pulsing else { return }
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { animate = true }
        }
    }
}

/// A solid slab with a visible edge that sinks when pressed.
struct SlabButtonStyle: ButtonStyle {
    var face: Color
    var edge: Color
    var label: Color
    func makeBody(configuration: Configuration) -> some View {
        SlabBody(configuration: configuration, face: face, edge: edge, label: label)
    }
}

struct SlabBody: View {
    let configuration: ButtonStyleConfiguration
    let face: Color, edge: Color, label: Color
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    private let depth: CGFloat = 4

    var body: some View {
        let sink = configuration.isPressed ? depth - 1 : 0
        configuration.label
            .font(.system(size: 12.5, weight: .bold))
            .foregroundStyle(label)
            .lineLimit(1)
            .frame(maxWidth: .infinity).frame(height: 34)
            .background(face.overlay(Color.white.opacity(hover && enabled ? 0.12 : 0)))
            .offset(x: sink, y: sink)
            .padding([.trailing, .bottom], depth)
            .background { SlabEdge(depth: depth, sink: sink).fill(edge) }
            .opacity(enabled ? 1 : 0.5)
            .contentShape(Rectangle())
            .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// The bottom and right sides of a slab.
struct SlabEdge: Shape {
    var depth: CGFloat
    var sink: CGFloat
    var animatableData: CGFloat { get { sink } set { sink = newValue } }

    func path(in r: CGRect) -> Path {
        let w = r.width - depth, h = r.height - depth
        var p = Path()
        p.addLines([.init(x: sink, y: h + sink), .init(x: w + sink, y: h + sink), .init(x: w + sink, y: sink),
                    .init(x: r.width, y: depth), .init(x: r.width, y: r.height), .init(x: depth, y: r.height)])
        p.closeSubpath()
        return p
    }
}

struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 26
    func makeBody(configuration: Configuration) -> some View { IconButtonBody(configuration: configuration, size: size) }
}

struct IconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let size: CGFloat
    @State private var hover = false

    var body: some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(configuration.isPressed ? Palette.ink : hover ? Palette.text : Palette.muted)
            .frame(width: size, height: size)
            .background(configuration.isPressed ? Palette.yellow : hover ? Palette.raised : .clear)
            .contentShape(Rectangle())
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

struct CardBackground: ViewModifier {
    @State private var hover = false
    func body(content: Content) -> some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hover ? Palette.cardHover : Palette.card)
            .onHover { h in withAnimation(.easeOut(duration: 0.2)) { hover = h } }
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

/// A thin line with a square handle that turns yellow while you drag it.
struct SoftSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double? = nil
    @State private var hover = false
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let knob: CGFloat = 12, w = geo.size.width
            let frac = CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
            let x = (w - knob) * min(1, max(0, frac)), color = dragging ? Palette.yellow : Palette.text
            ZStack(alignment: .leading) {
                Rectangle().fill(Palette.track).frame(height: 2)
                Rectangle().fill(color).frame(width: x + knob / 2, height: 2)
                Rectangle().fill(color)
                    .frame(width: knob, height: knob)
                    .scaleEffect(dragging ? 1.3 : hover ? 1.15 : 1)
                    .offset(x: x)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if !dragging { withAnimation(.easeOut(duration: 0.12)) { dragging = true } }
                    let f = min(1, max(0, (g.location.x - knob / 2) / max(1, w - knob)))
                    var v = range.lowerBound + Double(f) * (range.upperBound - range.lowerBound)
                    if let step { v = (v / step).rounded() * step }
                    value = v
                }
                .onEnded { _ in withAnimation(.easeOut(duration: 0.2)) { dragging = false } })
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        }
        .frame(height: 20)
    }
}

/// A square switch.
struct SoftSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Rectangle().fill(isOn ? Palette.yellow : Palette.raised)
            Rectangle().fill(isOn ? Palette.ink : Palette.muted).frame(width: 14, height: 14).padding(3)
        }
        .frame(width: 36, height: 20)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.snappy(duration: 0.22)) { isOn.toggle() } }
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAction { isOn.toggle() }
    }
}

/// A speaker drawn in flat planes, for the corner of the hero.
struct SpeakerArt: View {
    var playing: Bool
    var line: Color

    var body: some View {
        ZStack {
            ForEach(0..<4) { i in
                Circle().stroke(line.opacity(0.32 - Double(i) * 0.07), lineWidth: 1)
                    .frame(width: 96 + CGFloat(i) * 44, height: 96 + CGFloat(i) * 44)
                    .scaleEffect(playing ? 1 : 0.86)
            }
            Canvas { g, _ in
                let f = CGRect(x: 12, y: 18, width: 50, height: 76), d = CGSize(width: 14, height: -12)
                func plane(_ pts: [CGPoint], _ c: Color) {
                    var p = Path(); p.addLines(pts); p.closeSubpath()
                    g.fill(p, with: .color(c)); g.stroke(p, with: .color(Palette.ink), lineWidth: 1.2)
                }
                func at(_ x: CGFloat, _ y: CGFloat, _ back: Bool = false) -> CGPoint {
                    .init(x: x + (back ? d.width : 0), y: y + (back ? d.height : 0))
                }
                plane([at(f.minX, f.minY), at(f.minX, f.minY, true), at(f.maxX, f.minY, true), at(f.maxX, f.minY)], .white)
                plane([at(f.maxX, f.minY), at(f.maxX, f.minY, true), at(f.maxX, f.maxY, true), at(f.maxX, f.maxY)], Palette.yellowEdge)
                plane([at(f.minX, f.minY), at(f.maxX, f.minY), at(f.maxX, f.maxY), at(f.minX, f.maxY)], Palette.yellow)
                func cone(_ y: CGFloat, _ r: CGFloat) {
                    let c = CGPoint(x: f.midX, y: y)
                    for (k, color) in [(1.0, Palette.ink), (0.62, Color.white), (0.3, Palette.ink)] {
                        g.fill(Path(ellipseIn: .init(x: c.x - r * k, y: c.y - r * k, width: 2 * r * k, height: 2 * r * k)), with: .color(color))
                    }
                }
                cone(f.minY + 19, 10)
                cone(f.minY + 51, 18)
            }
            .frame(width: 80, height: 100)
        }
        .frame(width: 96, height: 104)
        .animation(.smooth(duration: 0.6), value: playing)
        .accessibilityHidden(true)
    }
}

/// The top of the panel: one block of colour that says what is going on, with the two things you can do.
struct Hero: View {
    @ObservedObject var model: AppModel

    private var look: (label: String, title: String, color: Color, ink: Color) {
        if model.calibrating { return ("Listening", "lining up\nevery speaker", Palette.pink, Palette.ink) }
        if let room = model.joined { return ("Joined", "playing along\nwith \(room)", Palette.sage, Palette.ink) }
        if model.sharing {
            let names = model.listenerNames
            let title = names.isEmpty ? "live, waiting\nfor listeners" : names.count == 1 ? "live on\n\(names[0])" : "live on\n\(names.count) devices"
            return ("Live", title, Palette.sage, Palette.ink)
        }
        if model.running {
            let n = model.selected.count
            return ("Playing", "playing on\n\(n) speaker\(n == 1 ? "" : "s")", Palette.sage, Palette.ink)
        }
        return ("Off", "every speaker,\none beat", Palette.violet, .white)
    }

    var body: some View {
        let look = look, on = model.running || model.calibrating
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                PulseDot(color: look.ink, pulsing: on).id(look.label)
                SectionLabel(text: look.label, color: look.ink)
            }
            .frame(height: 12)
            Text(look.title)
                .font(.headline(23)).foregroundStyle(look.ink)
                .lineLimit(2).minimumScaleFactor(0.75)
                .frame(width: 214, height: 58, alignment: .leading)
                .padding(.top, 8)
                .contentTransition(.opacity)
            Text(model.status)
                .font(.system(size: 11, weight: .medium)).foregroundStyle(look.ink.opacity(0.78))
                .steady(model.status, lines: 2)
                .frame(width: 214, alignment: .leading)
                .padding(.top, 6)
                .contentTransition(.opacity)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Button { model.running ? model.stop() : model.start() } label: {
                    HStack(spacing: 8) {
                        Text(model.running ? "Stop" : "Start")
                        Image(systemName: model.running ? "stop.fill" : "arrow.right").font(.system(size: 11, weight: .bold))
                    }
                }
                .buttonStyle(model.running ? SlabButtonStyle(face: .white, edge: Palette.ink.opacity(0.55), label: Palette.ink)
                             : SlabButtonStyle(face: Palette.yellow, edge: Palette.yellowEdge, label: Palette.ink))
                .keyboardShortcut(.defaultAction)
                .disabled(model.calibrating)

                Button { Task { await model.autoMatch() } } label: {
                    Text(model.calibrating ? "Listening…" : "Auto-match")
                }
                .buttonStyle(SlabButtonStyle(face: Palette.ink, edge: .black.opacity(0.45), label: .white))
                .disabled(model.calibrating)
                .help("Lines up your speakers, or every device in the room while sharing, by listening with the Mac's microphone.")
            }
        }
        .padding(14)
        .frame(height: 190)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topTrailing) {
            SpeakerArt(playing: on, line: look.ink).padding(.top, 14).padding(.trailing, 6)
        }
        .background(look.color)
        .clipped()
        .animation(.smooth(duration: 0.35), value: look.label)
        .animation(.smooth(duration: 0.35), value: look.title)
        .animation(.smooth(duration: 0.25), value: model.status)
    }
}

struct SpeakerCard: View {
    let device: OutputDevice
    @Binding var s: SpeakerSettings
    let isSlowest: Bool
    let onToggle: (Bool) -> Void
    let locked: Bool

    private func nudge(_ ms: Double) {
        withAnimation(.snappy) { s.delayMs = min(1000, max(0, s.delayMs + ms)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(systemName: device.icon, on: s.enabled, tint: Palette.text)

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(s.enabled ? Palette.text : Palette.muted)
                        .lineLimit(1)
                    if s.enabled, let l = s.latencyMs {
                        Text("Lag \(Int(l)) ms").font(.system(size: 11)).foregroundStyle(Palette.muted)
                            .transition(.opacity)
                    }
                }
                Spacer(minLength: 4)
                if s.enabled && isSlowest {
                    SectionLabel(text: "Slowest")
                        .help("Everyone else waits for this speaker")
                        .transition(.scale.combined(with: .opacity))
                }
                SoftSwitch(isOn: Binding(get: { s.enabled }, set: { v in
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { onToggle(v) }
                }))
                .allowsHitTesting(!locked)
                .opacity(locked ? 0.5 : 1)
            }

            if s.enabled {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "timer").font(.system(size: 11)).foregroundStyle(Palette.muted).frame(width: 16)
                        SoftSlider(value: $s.delayMs, range: 0...1000, step: 1)
                        Button { nudge(-1) } label: { Image(systemName: "minus") }
                            .buttonStyle(IconButtonStyle()).help("1 ms less delay")
                        Text("\(Int(s.delayMs)) ms")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Palette.text)
                            .frame(width: 54)
                            .contentTransition(.numericText(value: s.delayMs))
                        Button { nudge(1) } label: { Image(systemName: "plus") }
                            .buttonStyle(IconButtonStyle()).help("1 ms more delay")
                    }
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.wave.2.fill").font(.system(size: 10)).foregroundStyle(Palette.muted).frame(width: 16)
                        SoftSlider(value: $s.volume, range: 0...1)
                        Text("\(Int(s.volume * 100))%")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(Palette.muted)
                            .frame(width: 36, alignment: .trailing)
                    }
                }
                .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)), removal: .opacity))
            }
        }
        .card()
    }
}

/// Lag (grey) + added delay (yellow) per speaker. Bars grow into place and
/// glide when delays change; when they all end together, everything is in sync.
struct AlignmentView: View {
    let rows: [(name: String, lag: Double, delay: Double)]
    @State private var grown = false

    var body: some View {
        let totals = rows.map { $0.lag + $0.delay }
        let total = max(totals.max() ?? 1, 1)
        let inSync = (totals.max() ?? 0) - (totals.min() ?? 0) < 3
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(text: "Timing")
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: inSync ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    Text(inSync ? "In sync at \(Int(total)) ms" : "Out of sync")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(inSync ? Palette.good : Palette.pink)
            }
            ForEach(rows.indices, id: \.self) { i in
                let r = rows[i]
                VStack(alignment: .leading, spacing: 5) {
                    Text(r.name).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1)
                    GeometryReader { geo in
                        let w = geo.size.width
                        let k: Double = grown ? 1 : 0
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Palette.raised)
                            HStack(spacing: 2) {
                                Rectangle().fill(Palette.muted).frame(width: max(0, w * r.lag / total * k))
                                Rectangle().fill(Palette.yellow).frame(width: max(0, w * r.delay / total * k))
                            }
                        }
                    }
                    .frame(height: 6)
                }
            }
            HStack(spacing: 14) {
                legend("Speaker lag", Palette.muted)
                legend("Added delay", Palette.yellow)
            }
        }
        .card()
        .animation(.spring(response: 0.55, dampingFraction: 0.85), value: rows.map(\.delay))
        .onAppear { withAnimation(.spring(response: 0.9, dampingFraction: 0.85).delay(0.05)) { grown = true } }
    }

    private func legend(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Rectangle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.system(size: 10)).foregroundStyle(Palette.muted)
        }
    }
}

struct HelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("good to know").font(.headline(19)).foregroundStyle(Palette.text)
            tip("dot.radiowaves.left.and.right", "Connect each Echo from the Bluetooth menu, then press ↻.")
            tip("waveform.badge.mic", "Auto-match: keep the room quiet and put the Mac where people sit. While sharing, it lines up every device in the room.")
            tip("ear", "By ear: play a song with a clear beat and nudge each delay until the double hit disappears.")
            tip("speaker.wave.2", "Your Mac's volume keys don't affect EchoSync. Use the sliders here.")
        }
        .padding(16)
        .frame(width: 300)
        .background(Palette.bg)
        .preferredColorScheme(.dark)
    }

    private func tip(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(Palette.yellow).frame(width: 18)
            Text(text).font(.system(size: 12)).foregroundStyle(Palette.text.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A QR code with sharp edges and the white border scanners need.
struct QRCode: View {
    let text: String

    @MainActor private static var latest: (text: String, image: NSImage)?

    /// Drawn once per address, and ahead of time in the background, because drawing it takes longer than a frame.
    @MainActor static func prepare(_ text: String) async {
        guard latest?.text != text, let bitmap = await Task.detached(operation: { draw(text) }).value else { return }
        latest = (text, NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height)))
    }

    @MainActor static func image(_ text: String) -> NSImage? {
        if let latest, latest.text == text { return latest.image }
        guard let bitmap = draw(text) else { return nil }
        let image = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
        latest = (text, image)
        return image
    }

    nonisolated private static func draw(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let small = filter.outputImage?.transformed(by: .init(scaleX: 12, y: 12)) else { return nil }
        return CIContext().createCGImage(small, from: small.extent)
    }

    var body: some View {
        if let image = Self.image(text) {
            Image(nsImage: image).interpolation(.none).resizable().scaledToFit()
                .frame(width: 176, height: 176)
                .padding(12)
                .background(.white)
                .accessibilityLabel("QR code for \(text)")
        }
    }
}

struct RoomCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var server: RoomServer
    @ObservedObject var finder: RoomFinder
    @Binding var code: String?
    @State private var copied = false
    @State private var typing = false
    @FocusState private var focused: Bool
    @AppStorage("roomAddress") private var typed = ""

    private var detail: (text: String, color: Color) {
        switch server.state {
        case .off: ("Let PCs, iPads and phones on your Wi-Fi play along", Palette.muted)
        case .starting(let step): (step, Palette.pink)
        case .running(let address, let ours): (ours ? address : "\(address)\nStarted elsewhere", Palette.good)
        case .failed(let reason): (reason, Palette.pink)
        }
    }

    private var address: String? { if case .running(let a, _) = server.state { a } else { nil } }
    private var stoppable: Bool { if case .running(_, false) = server.state { false } else { true } }

    var body: some View {
        VStack(spacing: 12) {
            row("speaker room", detail.text, detail.color, icon: "dot.radiowaves.left.and.right", on: server.isOn) {
                if let address {
                    Button { withAnimation(.smooth(duration: 0.25)) { code = address } } label: { Image(systemName: "qrcode") }
                        .buttonStyle(IconButtonStyle()).help("Show a QR code to scan")
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("http://\(address)", forType: .string)
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                        .buttonStyle(IconButtonStyle()).help("Copy the address for other devices")
                    Button { NSWorkspace.shared.open(URL(string: "http://localhost:8765")!) } label: {
                        Image(systemName: "arrow.up.right")
                    }
                    .buttonStyle(IconButtonStyle()).help("Open the room in your browser")
                }
                SoftSwitch(isOn: Binding(get: { server.isOn }, set: { model.setRoom($0) }))
                    .allowsHitTesting(stoppable).opacity(stoppable ? 1 : 0.45)
                    .help(stoppable ? "Start or stop the room" : "Stop it where you started it")
            }
            Rectangle().fill(Palette.border).frame(height: 1)
            row("share Mac audio", model.shareStatus, Palette.muted, icon: "music.note", tint: Palette.sage, on: model.sharing) {
                SoftSwitch(isOn: Binding(get: { model.sharing }, set: { model.setSharing($0) }))
                    .allowsHitTesting(!model.calibrating).opacity(model.calibrating ? 0.45 : 1)
            }
            Rectangle().fill(Palette.border).frame(height: 1)
            joining
        }
        .card()
        .animation(.smooth(duration: 0.3), value: server.state)
        .task(id: address) {
            guard let address else { return }
            await QRCode.prepare("http://\(address)")
        }
        .onChange(of: address) { code = nil }
        .animation(.smooth(duration: 0.3), value: others)
        .animation(.smooth(duration: 0.3), value: model.joined)
        .animation(.smooth(duration: 0.3), value: model.sharing)
        .task {                                             // only while the panel is open
            while !Task.isCancelled {
                await server.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var others: [RoomFinder.Room] { finder.rooms.filter { $0.name != server.announcedName } }

    private var hint: String {
        if !model.joinStatus.isEmpty { return model.joinStatus }
        switch others.count {
        case 0: return "Looking for rooms on your network. For one on a PC, type its address."
        case 1: return "\(others[0].name) is nearby"
        default: return "\(others.count) nearby: " + others.map(\.name).joined(separator: ", ")
        }
    }

    /// Always the same height: what's found, and the address box, take the place of the hint.
    @ViewBuilder private var joining: some View {
        if let room = model.joined {
            row(room, model.joinStatus, Palette.good, icon: "headphones", tint: Palette.pink, on: true) {
                SoftSwitch(isOn: Binding(get: { true }, set: { _ in model.leaveRoom() })).help("Leave this room")
            }
        } else {
            HStack(spacing: 10) {
                IconTile(systemName: "headphones", on: !others.isEmpty, tint: Palette.pink)
                VStack(alignment: .leading, spacing: 2) {
                    Text("join another room").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                    if typing {
                        TextField("192.168.0.5:8765", text: $typed)
                            .textFieldStyle(.plain).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.text)
                            .padding(.horizontal, 8).frame(height: 26)
                            .background(Palette.bg)
                            .overlay(alignment: .bottom) { Rectangle().fill(Palette.yellow).frame(height: 1) }
                            .frame(height: 28)
                            .focused($focused)
                            .onSubmit(joinTyped)
                            .onAppear { focused = true }
                            .transition(.opacity)
                    } else {
                        Text(hint).font(.system(size: 11))
                            .foregroundStyle(!model.joinStatus.isEmpty ? Palette.pink : others.isEmpty ? Palette.muted : Palette.good)
                            .steady(hint, lines: 2)
                            .transition(.opacity)
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    if typing {
                        joinButton("Join", joinTyped).disabled(Self.address(typed) == nil)
                    } else if others.count == 1 {
                        joinButton("Join") { model.join(others[0].name, address: others[0].address) }.transition(.opacity)
                    } else if others.count > 1 {
                        Menu("Join") { ForEach(others) { room in Button(room.name) { model.join(room.name, address: room.address) } } }
                            .menuStyle(.button).buttonStyle(.plain).fixedSize()
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.yellow).tint(Palette.yellow)
                            .disabled(model.calibrating).transition(.opacity)
                    }
                    Button { withAnimation(.smooth(duration: 0.25)) { typing.toggle() } } label: {
                        Image(systemName: typing ? "xmark" : "keyboard")
                    }
                    .buttonStyle(IconButtonStyle()).help(typing ? "Cancel" : "Type a room's address")
                }
            }
        }
    }

    private func joinTyped() {
        guard let address = Self.address(typed) else { return }
        typing = false
        model.join(address, address: address)
    }

    private func joinButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.yellow)
            .disabled(model.calibrating)
    }

    /// "http://192.168.0.5:8765/" and "192.168.0.5" both become "192.168.0.5:8765".
    static func address(_ typed: String) -> String? {
        let text = typed.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let c = URLComponents(string: text.contains("://") ? text : "http://" + text),
              let host = c.host, !host.isEmpty else { return nil }
        return "\(host):\(c.port ?? 8765)"
    }

    private func row(_ title: String, _ detail: String, _ color: Color, icon: String, tint: Color = Palette.yellow, on: Bool,
                     @ViewBuilder controls: () -> some View) -> some View {
        HStack(spacing: 10) {
            IconTile(systemName: icon, on: on, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                Text(detail).font(.system(size: 11)).foregroundStyle(color).steady(detail, lines: 2)
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) { controls() }
        }
    }
}

extension View {
    /// Text that changes always takes up the same space, so the panel never changes size under the pointer.
    /// Anything that doesn't fit is in the tooltip.
    func steady(_ text: String, lines: Int) -> some View {
        lineLimit(lines).multilineTextAlignment(.leading)
            .frame(height: CGFloat(lines) * 14, alignment: .topLeading).help(text)
    }
}

/// Version in the footer, and the update offer when there is one.
struct UpdateRow: View {
    @ObservedObject var updater: Updater

    var body: some View {
        switch updater.state {
        case .available(let update):
            HStack(spacing: 10) {
                Text("\(update.version) is out").font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1)
                link("What's new", Palette.muted) { NSWorkspace.shared.open(update.page) }
                link("Update", Palette.yellow) { Task { await updater.install(update) } }
                    .help("Downloads it, then reopens EchoSync. Sound stops for a few seconds.")
            }
        case .installing(let step): note(step, Palette.pink)
        case .checking: note("Checking for updates…", Palette.muted)
        case .failed(let reason): link(reason, Palette.pink) { check() }.help("\(reason) Click to try again.")
        case .current: note("v\(updater.version) is the newest", Palette.muted)
        case .idle: link("v\(updater.version)", Palette.muted) { check() }.help("Check for updates")
        }
    }

    private func check() { Task { await updater.check() } }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(color).steady(text, lines: 1)
    }

    private func link(_ text: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(color).steady(text, lines: 1)
        }
        .buttonStyle(.plain)
    }
}

/// Holds the panel's scrolling part at one height for as long as the panel is open.
///
/// macOS resizes a menu bar window in a single step, a frame apart from its contents, so any change in height
/// shows up as a jolt. The height is picked while the panel is closed; after that, things move inside it.
struct SteadyScroll<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var natural: CGFloat = 0
    @State private var held: CGFloat?

    private var limit: CGFloat { max(300, (NSScreen.main?.visibleFrame.height ?? 800) - 335) }

    var body: some View {
        ScrollView {
            content
                .padding(.vertical, 6)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { natural = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(limit, held ?? max(natural, 1)))
        .mask {                                              // soft edges where there is more to scroll to
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 6)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 6)
            }
        }
        .padding(.vertical, -6)
        .background(PanelWatcher { open in held = open ? natural : nil })
    }
}

/// Tells when the menu bar panel opens and closes. SwiftUI keeps its view alive in between.
struct PanelWatcher: NSViewRepresentable {
    var changed: (Bool) -> Void

    final class Watcher: NSView {
        var changed: ((Bool) -> Void)?
        private var token: NSObjectProtocol?
        private var open = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            token.map(NotificationCenter.default.removeObserver)
            guard let window else { return report(false) }
            token = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.report(window.isVisible) }
            }
            report(window.isVisible)
        }

        private func report(_ now: Bool) {
            guard now != open else { return }
            open = now
            DispatchQueue.main.async { self.changed?(now) }
        }
    }

    func makeNSView(context: Context) -> Watcher { let v = Watcher(); v.changed = changed; return v }
    func updateNSView(_ view: Watcher, context: Context) { view.changed = changed }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var showHelp = false
    @State private var code: String?            // address shown as a QR code
    @State private var spin = 0.0

    private func binding(_ uid: String) -> Binding<SpeakerSettings> {
        Binding(get: { model.settings[uid] ?? SpeakerSettings(enabled: false, delayMs: 0, volume: 1) },
                set: { model.settings[uid] = $0 })
    }

    private var alignmentRows: [(name: String, lag: Double, delay: Double)] {
        let rows = model.selected.compactMap { d -> (String, Double, Double)? in
            guard let s = model.settings[d.uid], let lag = s.latencyMs else { return nil }
            return (d.name, lag, s.delayMs)
        }
        return rows.count == model.selected.count && rows.count >= 2 ? rows : []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 4) {
                Text("echosync").font(.headline(18)).foregroundStyle(Palette.text)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.6)) { spin += 360 }
                    model.refreshDevices()
                } label: {
                    Image(systemName: "arrow.clockwise").rotationEffect(.degrees(spin))
                }
                .buttonStyle(IconButtonStyle(size: 28)).help("Refresh speakers")
                Button { showHelp.toggle() } label: { Image(systemName: "questionmark") }
                    .buttonStyle(IconButtonStyle(size: 28)).help("Tips")
                    .popover(isPresented: $showHelp, arrowEdge: .bottom) { HelpView() }
            }
            .padding(.trailing, -6)

            Hero(model: model).padding(.bottom, 6)

            SteadyScroll {
                VStack(alignment: .leading, spacing: 10) {
                    // Speakers
                    SectionLabel(text: "Speakers").padding(.top, 2)
                    ForEach(model.devices) { dev in
                        SpeakerCard(device: dev, s: binding(dev.uid),
                                    isSlowest: model.matchedLag?.name == dev.name,
                                    onToggle: { model.setEnabled(dev.uid, $0) },
                                    locked: model.calibrating)
                    }
                    if !model.devices.contains(where: \.isBluetooth) {
                        Label("No Bluetooth speaker connected. Connect your Echo from the Bluetooth menu, then press ↻.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11)).foregroundStyle(Palette.pink)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // Master volume
                    HStack(spacing: 12) {
                        Image(systemName: "speaker.fill").font(.system(size: 11)).foregroundStyle(Palette.muted)
                        SoftSlider(value: $model.masterVolume, range: 0...1)
                        Image(systemName: "speaker.wave.3.fill").font(.system(size: 11)).foregroundStyle(Palette.muted)
                    }
                    .padding(.horizontal, 4).padding(.vertical, 6)
                    .help("Volume for all speakers")

                    SectionLabel(text: "Other devices").padding(.top, 2)
                    RoomCard(model: model, server: model.server, finder: model.finder, code: $code)

                    if !alignmentRows.isEmpty {
                        AlignmentView(rows: alignmentRows)
                            .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                    }
                }
            }
            .opacity(code == nil ? 1 : 0.12)
            .allowsHitTesting(code == nil)
            .overlay {
                if let code {
                    VStack(spacing: 10) {
                        QRCode(text: "http://\(code)")
                        Text("Scan with a phone or tablet on the same Wi-Fi")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.text)
                        Text("Click anywhere to close").font(.system(size: 11)).foregroundStyle(Palette.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.smooth(duration: 0.25)) { self.code = nil } }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }

            Rectangle().fill(Palette.border).frame(height: 1).padding(.top, 2)
            HStack {
                UpdateRow(updater: model.updater)
                Spacer()
                Button { model.stop(); NSApp.terminate(nil) } label: {
                    HStack(spacing: 4) {
                        Text("Quit").foregroundStyle(Palette.text).lineLimit(1).fixedSize()
                        Image(systemName: "arrow.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.muted)
                    }
                    .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
            }
            .frame(height: 16)
        }
        .padding(16)
        .frame(width: 360)
        .background(Palette.bg)
        .preferredColorScheme(.dark)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.running)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: alignmentRows.count)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.calibrating)
    }
}

/// Handles echosync://share, which the Speaker Room page opens.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.finder.start()          // always looking, so rooms are listed before the panel opens
        Task {
            while true {
                await AppModel.shared.updater.checkDaily()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { AppModel.shared.server.stop() }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.host() == "share" }) { AppModel.shared.setSharing(true) }
        if urls.contains(where: { $0.host() == "match" }) { Task { await AppModel.shared.autoMatch() } }
    }
}

@main
struct EchoSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            ContentView(model: model)
        } label: {
            Image(systemName: model.running ? "hifispeaker.2.fill" : "hifispeaker.2")
        }
        .menuBarExtraStyle(.window)
    }
}
