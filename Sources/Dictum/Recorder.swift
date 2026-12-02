import AVFoundation
import ObjCExceptions

/// Records microphone input as 16 kHz mono Float samples.
/// Call `drain()` to take samples recorded so far; it also works while still recording.
final class Recorder {
    /// Recreated after a failed start: an engine keeps the format of the previous microphone.
    private var engine = AVAudioEngine()
    private let resampler = Resampler()
    private var samples: [Float] = []
    private let lock = NSLock()

    struct StartError: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    func start() throws {
        lock.lock(); samples.removeAll(keepingCapacity: true); lock.unlock()
        do {
            try startEngine()
        } catch {
            // Common after the microphone changes (headphones, a call app): the old engine keeps a stale format.
            // A new engine reads the current device.
            Diagnostics.log("mikrofon", "start selhal, zkouším nový engine: \(error.localizedDescription)")
            engine = AVAudioEngine()
            try startEngine()
        }
    }

    /// AVAudioEngine reports a bad format or a second tap with an Objective-C exception. Swift cannot catch it, and
    /// it must not unwind through Swift code: on the main thread that broke the executor state and Dictum later
    /// crashed in the menu bar (6 crash reports, 18.–23. 11. 2026). It is caught here and becomes a Swift error.
    private func startEngine() throws {
        let input = engine.inputNode
        // Use the microphone chosen in Settings; empty = system default.
        if let uid = UserDefaults.standard.string(forKey: "micDeviceUID"), !uid.isEmpty,
           var deviceID = AudioDevices.deviceID(forUID: uid), let unit = input.audioUnit {
            AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &deviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw StartError(reason: "mikrofon nemá platný formát (\(format.sampleRate) Hz, \(format.channelCount) kanálů)")
        }
        let exception = DictumCatchException {
            input.removeTap(onBus: 0) // a tap left over from a failed start would make installTap throw
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                self?.append(buffer)
            }
            self.engine.prepare()
        }
        if let exception {
            throw StartError(reason: "\(exception.name.rawValue): \(exception.reason ?? "-")")
        }
        try engine.start()
    }

    func stop() {
        let engine = engine
        _ = DictumCatchException {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    /// Returns samples recorded since the last drain and clears the buffer.
    func drain() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let out = samples
        samples.removeAll(keepingCapacity: true)
        return out
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        let chunk = resampler.convert(buffer)
        guard !chunk.isEmpty else { return }
        lock.lock(); samples.append(contentsOf: chunk); lock.unlock()
    }
}
