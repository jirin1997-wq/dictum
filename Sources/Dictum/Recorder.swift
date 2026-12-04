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

    /// What the microphone delivered in the current recording, for the log: dictations came back with no audio
    /// at all (0.0 s, 2026-12-02) and it was not clear whether buffers never arrived or arrived empty.
    struct Stats: Sendable {
        var started = Date()
        var buffers = 0
        var emptyChunks = 0
        var firstBufferAfter: TimeInterval?
        var format = "-"
    }
    private var current = Stats()
    /// RMS of the last buffer and when it arrived (system uptime), for the live level bars.
    private var lastRMS: Float = 0
    private var lastRMSAt: TimeInterval = 0

    /// Level of the microphone right now (0...1), from the buffer that arrived last; silence when none came lately.
    var level: Float {
        lock.lock(); defer { lock.unlock() }
        return LevelMeter.current(level: LevelMeter.normalized(rms: lastRMS), at: lastRMSAt,
                                  now: ProcessInfo.processInfo.systemUptime)
    }

    /// Delivery statistics of the recording started last.
    var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    struct StartError: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    func start() throws {
        lock.lock(); samples.removeAll(keepingCapacity: true); current = Stats(); lock.unlock()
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
        lock.lock(); current.format = "\(Int(format.sampleRate)) Hz \(format.channelCount) ch"; lock.unlock()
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
        // One pass over samples already in hand (about 1,400 per buffer): the level for the bars.
        let rms = LevelMeter.rms(chunk)
        lock.lock(); defer { lock.unlock() }
        current.buffers += 1
        if current.firstBufferAfter == nil {
            current.firstBufferAfter = Date().timeIntervalSince(current.started)
            // The format that actually arrives; a mismatch with the configured one is why a converter fails.
            let real = buffer.format
            current.format += " → \(Int(real.sampleRate)) Hz \(real.channelCount) ch \(real.commonFormat.rawValue)"
        }
        guard !chunk.isEmpty else { current.emptyChunks += 1; return }
        samples.append(contentsOf: chunk)
        lastRMS = rms
        lastRMSAt = ProcessInfo.processInfo.systemUptime
    }
}
