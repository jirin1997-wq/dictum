import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Captures system audio (the other people in a meeting) via ScreenCaptureKit.
/// Needs Screen Recording permission. Delivers 16 kHz mono Float samples through `drain()`.
final class ScreenAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    enum CaptureError: Error { case noDisplay }

    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "dictum.system-audio")
    private let resampler = Resampler() // used only on sampleQueue
    private var samples: [Float] = []
    private let lock = NSLock()
    /// Where the next buffer should start (sample queue only). A later buffer means the stream lost audio (a stall,
    /// or the restart after it stopped by itself); the lost time becomes silence, so the system channel keeps the
    /// microphone's timeline. 2026-11-19: 33 s went missing in a 22 min call and every later line was shifted.
    private var expectedTime: CMTime?
    /// RMS of the last buffer and when it arrived (system uptime), for the live level bars.
    private var lastRMS: Float = 0
    private var lastRMSAt: TimeInterval = 0

    /// Level of the system audio right now (0...1); silence when no buffer came lately.
    var level: Float {
        lock.lock(); defer { lock.unlock() }
        return LevelMeter.current(level: LevelMeter.normalized(rms: lastRMS), at: lastRMSAt,
                                  now: ProcessInfo.processInfo.systemUptime)
    }

    /// `continuing`: a restart within the same meeting, so the time lost since the last buffer is filled.
    func start(continuing: Bool = false) async throws {
        if !continuing { sampleQueue.sync { expectedTime = nil } }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw CaptureError.noDisplay }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        // Video is not needed; keep it as cheap as possible.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
    }

    /// Returns system audio recorded since the last drain and clears the buffer.
    func drain() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let out = samples
        samples.removeAll(keepingCapacity: true)
        return out
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let gap = Self.gapSamples(expected: expectedTime, actual: time)
        if time.isValid, pcm.format.sampleRate > 0 {
            expectedTime = CMTimeAdd(time, CMTime(value: CMTimeValue(pcm.frameLength), timescale: CMTimeScale(pcm.format.sampleRate)))
        }
        let chunk = resampler.convert(pcm)
        guard !chunk.isEmpty || gap > 0 else { return }
        if gap > 0 { Diagnostics.log("zvuk", String(format: "systémový zvuk vynechal %.2f s, doplněno ticho", Double(gap) / 16_000)) }
        let rms = LevelMeter.rms(chunk)
        lock.lock()
        if gap > 0 { samples.append(contentsOf: repeatElement(0, count: gap)) }
        samples.append(contentsOf: chunk)
        lastRMS = rms
        lastRMSAt = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }

    /// Silence (16 kHz samples) for the time between where a buffer was expected and where it starts. Nothing for
    /// jitter under 0.1 s, a clock that went back, or a jump of two minutes or more (a new clock, not lost audio).
    static func gapSamples(expected: CMTime?, actual: CMTime) -> Int {
        guard let expected, expected.isValid, actual.isValid else { return 0 }
        let missing = CMTimeGetSeconds(CMTimeSubtract(actual, expected))
        guard missing > 0.1, missing < 120 else { return 0 }
        return Int((missing * 16_000).rounded())
    }

    /// Called when the system stream stops by itself (display change, sleep, the call window closed). Not called for our own stop.
    var onStoppedByItself: (() -> Void)?

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Diagnostics.log("zvuk", "systémový zvuk skončil: \(error.localizedDescription)")
        onStoppedByItself?()
    }

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard sampleBuffer.isValid,
              let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }
}
