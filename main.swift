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
            desc[kAudioAggregateDeviceTapAutoStartKey] = true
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

    // Interleaved stereo delay line; 2 s at 192 kHz.
    private let ringFrames = 192_000 * 2
    private let ring: UnsafeMutablePointer<Float>
    private var writeIndex = 0

    private var routes: UnsafeMutablePointer<Route>?
    private var routeCount = 0
    private(set) var uids: [String] = []
    private(set) var sampleRate: Double = 48_000
    var isRunning: Bool { procID != nil }

    init() {
        ring = .allocate(capacity: ringFrames * 2)
        ring.initialize(repeating: 0, count: ringFrames * 2)
    }

    deinit { stop(); ring.deallocate() }

    private func frames(_ ms: Double) -> Int { min(ringFrames - 1, max(0, Int(ms / 1000 * sampleRate))) }

    func start(uids: [String], delaysMs: [Double], gains: [Float]) throws {
        stop()
        guard let me = CA.ownProcessObject() else { throw SyncError("Couldn't identify EchoSync to Core Audio") }

        // Tap everything except ourselves, and silence it at its usual output while we play it.
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        tapDesc.uuid = UUID()
        tapDesc.name = "EchoSync Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped
        var st = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard st == noErr else { tapID = AudioObjectID(kAudioObjectUnknown); throw SyncError("Couldn't capture system audio", st) }

        do {
            aggregateID = try CA.makeAggregate(subDevices: uids, tapUID: tapDesc.uuid.uuidString)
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

        st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [unowned self] _, input, _, output, _ in
            self.render(input: input, output: output)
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

    private func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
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
        guard let routes else { return }

        // Write this cycle's audio into the delay line.
        let n = ringFrames
        let start = writeIndex
        var w = start
        for i in 0..<inFrames {
            ring[2 * w] = srcL.map { $0.ptr[i * $0.stride] } ?? 0
            ring[2 * w + 1] = srcR.map { $0.ptr[i * $0.stride] } ?? 0
            w += 1; if w == n { w = 0 }
        }
        writeIndex = w

        // Each speaker reads it back at its own delay.
        for r in 0..<routeCount {
            let route = routes[r]
            let (dl, dr, frames) = stereoPair(out, route.range)
            guard let dl, let dr else { continue }
            var ri = start - route.delayFrames
            if ri < 0 { ri += n }
            let g = route.gain
            for i in 0..<frames {
                dl.ptr[i * dl.stride] = ring[2 * ri] * g
                if dr.ptr != dl.ptr { dr.ptr[i * dr.stride] = ring[2 * ri + 1] * g }
                else { dl.ptr[i * dl.stride] = (ring[2 * ri] + ring[2 * ri + 1]) * 0.5 * g }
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
    @Published var status = "Not running"

    private let engine = SyncEngine()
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
            engine.set(uid: uid, delayMs: s.delayMs, gain: Float(s.volume * masterVolume))
        }
    }

    func start() {
        let sel = selected
        guard !sel.isEmpty else { stop(); status = "Pick at least one speaker"; return }
        let s = sel.map { settings[$0.uid]! }
        do {
            try engine.start(uids: sel.map(\.uid), delaysMs: s.map(\.delayMs),
                             gains: s.map { Float($0.volume * masterVolume) })
            running = true
            status = "Playing on \(sel.count) speaker\(sel.count == 1 ? "" : "s")"
        } catch {
            running = false
            status = error.localizedDescription
        }
    }

    func stop() {
        running = false
        engine.stop()
        status = "Not running"
    }

    /// The overall lag everyone is matched to (the slowest speaker), if measured.
    var matchedLag: (ms: Int, name: String)? {
        let lat = selected.compactMap { d in settings[d.uid]?.latencyMs.map { (d.name, $0) } }
        guard lat.count == selected.count, let slow = lat.max(by: { $0.1 < $1.1 }) else { return nil }
        return (Int(slow.1), slow.0)
    }

    // MARK: Auto-match

    func autoMatch() async {
        guard !calibrating else { return }
        let sel = selected
        guard sel.count >= 2 else { status = "Turn on at least two speakers to match"; return }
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

/// Small rounded "card" background used for each section.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.5)))
    }
}

struct StatusPill: View {
    let running: Bool
    let calibrating: Bool
    var body: some View {
        let (text, color): (String, Color) =
            calibrating ? ("Matching", .orange) : running ? ("Playing", .green) : ("Off", .secondary)
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct SpeakerCard: View {
    let device: OutputDevice
    @Binding var s: SpeakerSettings
    let isSlowest: Bool
    let onToggle: (Bool) -> Void
    let locked: Bool

    private func nudge(_ ms: Double) { s.delayMs = min(1000, max(0, s.delayMs + ms)) }

    var body: some View {
        Card {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(get: { s.enabled }, set: onToggle))
                    .toggleStyle(.checkbox).labelsHidden().disabled(locked)
                Image(systemName: device.icon)
                    .frame(width: 18)
                    .foregroundStyle(s.enabled ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).font(.body.weight(.medium)).lineLimit(1)
                    if s.enabled, let l = s.latencyMs {
                        Text("Lag \(Int(l)) ms").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if s.enabled && isSlowest {
                    Text("Slowest")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                        .foregroundStyle(Color.accentColor)
                        .help("Everyone else waits for this speaker")
                }
            }

            if s.enabled {
                HStack(spacing: 6) {
                    Image(systemName: "clock").font(.caption).foregroundStyle(.secondary).frame(width: 16)
                    Slider(value: Binding(get: { s.delayMs }, set: { s.delayMs = $0.rounded() }), in: 0...1000)
                        .controlSize(.small)
                    Button { nudge(-1) } label: { Image(systemName: "minus") }
                        .buttonStyle(.borderless).help("1 ms less delay")
                    Text("\(Int(s.delayMs)) ms")
                        .font(.callout.monospacedDigit())
                        .frame(width: 58, alignment: .center)
                    Button { nudge(1) } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("1 ms more delay")
                }
                HStack(spacing: 6) {
                    Image(systemName: "speaker.wave.2.fill").font(.caption).foregroundStyle(.secondary).frame(width: 16)
                    Slider(value: $s.volume, in: 0...1).controlSize(.small)
                    Text("\(Int(s.volume * 100))%")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
            }
        }
        .opacity(s.enabled ? 1 : 0.6)
        .animation(.easeInOut(duration: 0.15), value: s.enabled)
    }
}

/// Bars showing lag (grey) + added delay (accent) per speaker. When they all end at
/// the same line, the speakers are in sync.
struct AlignmentView: View {
    let rows: [(name: String, lag: Double, delay: Double)]

    var body: some View {
        let total = rows.map { $0.lag + $0.delay }.max() ?? 1
        let inSync = rows.map { $0.lag + $0.delay }.allSatisfy { abs($0 - total) < 3 }
        Card {
            HStack {
                Text("Timing").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Label(inSync ? "In sync at \(Int(total)) ms" : "Out of sync",
                      systemImage: inSync ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(inSync ? .green : .orange)
            }
            ForEach(rows.indices, id: \.self) { i in
                let r = rows[i]
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    GeometryReader { geo in
                        HStack(spacing: 1) {
                            Capsule().fill(.secondary.opacity(0.45))
                                .frame(width: max(2, geo.size.width * r.lag / total))
                            if r.delay > 0 {
                                Capsule().fill(Color.accentColor)
                                    .frame(width: max(2, geo.size.width * r.delay / total))
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(height: 6)
                }
            }
            HStack(spacing: 12) {
                Label("Speaker lag", systemImage: "circle.fill").foregroundStyle(.secondary)
                Label("Added delay", systemImage: "circle.fill").foregroundStyle(Color.accentColor)
            }
            .font(.caption2)
            .labelStyle(LegendLabelStyle())
        }
    }
}

struct LegendLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.font(.system(size: 6)); configuration.title.foregroundStyle(.secondary) }
    }
}

struct HelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tips").font(.headline)
            Label("Connect each Echo from the Bluetooth menu, then press ↻.", systemImage: "dot.radiowaves.left.and.right")
            Label("Auto-match: pause music, keep the room quiet, and put the Mac where people sit.", systemImage: "waveform.badge.mic")
            Label("By ear: play a song with a clear beat and nudge each delay until the double hit disappears.", systemImage: "ear")
            Label("Your Mac's volume keys don't affect EchoSync. Use the sliders here.", systemImage: "speaker.wave.2")
        }
        .font(.callout)
        .padding(14)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var showHelp = false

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
            HStack(spacing: 8) {
                Image(systemName: "hifispeaker.2.fill")
                    .font(.title3)
                    .foregroundStyle(model.running ? Color.accentColor : .secondary)
                Text("EchoSync").font(.headline)
                StatusPill(running: model.running, calibrating: model.calibrating)
                Spacer()
                Button { model.refreshDevices() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Refresh speakers")
                Button { showHelp.toggle() } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.borderless).help("Tips")
                    .popover(isPresented: $showHelp, arrowEdge: .bottom) { HelpView() }
            }

            // Speakers
            ForEach(model.devices) { dev in
                SpeakerCard(device: dev, s: binding(dev.uid),
                            isSlowest: model.matchedLag?.name == dev.name,
                            onToggle: { model.setEnabled(dev.uid, $0) },
                            locked: model.calibrating)
            }
            if !model.devices.contains(where: \.isBluetooth) {
                Label("No Bluetooth speaker connected. Connect your Echo from the Bluetooth menu, then press ↻.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !alignmentRows.isEmpty { AlignmentView(rows: alignmentRows) }

            // Master volume
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: $model.masterVolume, in: 0...1)
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
            }
            .help("Volume for all speakers")

            // Actions
            HStack(spacing: 8) {
                Button {
                    model.running ? model.stop() : model.start()
                } label: {
                    Label(model.running ? "Stop" : "Start", systemImage: model.running ? "stop.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.running ? .red : .accentColor)
                .keyboardShortcut(.defaultAction)
                .disabled(model.calibrating)

                Button {
                    Task { await model.autoMatch() }
                } label: {
                    HStack(spacing: 6) {
                        if model.calibrating { ProgressView().controlSize(.small) }
                        else { Image(systemName: "waveform.badge.mic") }
                        Text("Auto-match")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.calibrating)
                .help("Pause your music first. Chirps each speaker and listens with the Mac mic.")
            }
            .controlSize(.large)

            Text(model.status)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            HStack {
                Spacer()
                Button("Quit EchoSync") { model.stop(); NSApp.terminate(nil) }
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 360)
    }
}

@main
struct EchoSyncApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            ContentView(model: model)
        } label: {
            Image(systemName: model.running ? "hifispeaker.2.fill" : "hifispeaker.2")
        }
        .menuBarExtraStyle(.window)
    }
}
