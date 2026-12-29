// Records the built-in microphone, knowing exactly when each sample was heard.

import CoreAudio
import Foundation

final class MicRecorder {
    private(set) var rate = 48_000.0
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "EchoSync.mic", qos: .userInteractive)
    private var blocks: [(host: Double, samples: [Float])] = []

    func start() throws {
        guard let mic = CA.builtInMic() else { throw SyncError("No built-in microphone found") }
        device = mic
        rate = CA.value(mic, kAudioDevicePropertyNominalSampleRate, default: 48_000.0)
        var st = AudioDeviceCreateIOProcIDWithBlock(&procID, mic, queue) { [unowned self] _, input, time, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let (channel, _, frames) = stereoPair(list, 0..<list.count)
            guard let channel, time.pointee.mFlags.contains(.hostTimeValid) else { return }
            blocks.append((RoomLink.ms(time.pointee.mHostTime), (0..<frames).map { channel.ptr[$0 * channel.stride] }))
            if blocks.count > 2000 { blocks.removeFirst(500) }
        }
        guard st == noErr else { procID = nil; throw SyncError("Couldn't use the microphone", st) }
        st = AudioDeviceStart(mic, procID)
        guard st == noErr else { stop(); throw SyncError("Couldn't use the microphone", st) }
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    /// What was heard from this host time (ms) on.
    func recording(from start: Double, ms: Double) -> [Float] {
        queue.sync {
            var out = [Float](repeating: 0, count: Int(ms * rate / 1000))
            for b in blocks {
                let at = Int(((b.host - start) * rate / 1000).rounded())
                for i in max(0, -at)..<max(0, -at, min(b.samples.count, out.count - at)) { out[at + i] = b.samples[i] }
            }
            return out
        }
    }
}
