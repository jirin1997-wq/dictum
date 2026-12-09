import AVFoundation
import Foundation

/// Turns any recording macOS can read (m4a, mp3, aac, caf, aiff, wav of any rate) into the Dictum meeting
/// format: 16 kHz, mic channel silent, everything in the "others" channel, because nobody in an imported
/// recording is known to be the user.
enum AudioImport {
    static let extensions = ["wav", "m4a", "mp3", "aac", "caf", "aiff", "aif", "mp4", "mov"]

    enum Failure: LocalizedError {
        case unreadable
        var errorDescription: String? { L10n.t("Nahrávku se nepodařilo přečíst.") }
    }

    /// Mono 16 kHz samples of the file.
    static func samples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioFile.sampleRate),
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target) else { throw Failure.unreadable }
        // Mix every channel into the mono output. Without this the converter keeps channel 0 only:
        // the right side of a stereo call or the centre (dialogue) channel of 5.1 video would be lost.
        converter.downmix = true
        let chunk: AVAudioFrameCount = 32_768
        let ratio = target.sampleRate / file.processingFormat.sampleRate
        var out: [Float] = []

        /// Converts one input buffer (nil = end of stream, which flushes the resampler).
        func convert(_ input: AVAudioPCMBuffer?) throws {
            let frames = Double(input?.frameLength ?? 0)
            let capacity = AVAudioFrameCount(frames * ratio) + 4_096
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { throw Failure.unreadable }
            var fed = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                guard let input, !fed else {
                    status.pointee = input == nil ? .endOfStream : .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            if let data = output.floatChannelData?[0], output.frameLength > 0 {
                out.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
            }
        }

        // Read by position: AVAudioFile throws instead of returning an empty buffer at the end.
        while file.framePosition < file.length {
            let left = AVAudioFrameCount(min(Int64(chunk), file.length - file.framePosition))
            guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: left) else { throw Failure.unreadable }
            try file.read(into: input, frameCount: left)
            guard input.frameLength > 0 else { break }
            try convert(input)
        }
        try convert(nil)
        return out
    }

    /// Mono 16 kHz samples of a file read piece by piece (the same conversion as `samples(from:)`), so a long video
    /// is never in memory whole: a 3 h talk is about 690 MB of samples.
    final class Stream: @unchecked Sendable {
        private let file: AVAudioFile
        private let converter: AVAudioConverter
        private let target: AVAudioFormat
        private let ratio: Double
        private var pending: [Float] = []
        private var flushed = false

        init(url: URL) throws {
            file = try AVAudioFile(forReading: url)
            guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioFile.sampleRate),
                                             channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: file.processingFormat, to: target) else { throw Failure.unreadable }
            converter.downmix = true
            self.target = target
            self.converter = converter
            ratio = target.sampleRate / file.processingFormat.sampleRate
        }

        /// Up to `count` samples; fewer only at the end of the file, none after it.
        func read(_ count: Int) throws -> [Float] {
            let chunk: AVAudioFrameCount = 32_768
            while pending.count < count, !flushed {
                if file.framePosition < file.length {
                    let left = AVAudioFrameCount(min(Int64(chunk), file.length - file.framePosition))
                    guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: left) else { throw Failure.unreadable }
                    try file.read(into: input, frameCount: left)
                    guard input.frameLength > 0 else {
                        try convert(nil)
                        flushed = true
                        continue
                    }
                    try convert(input)
                } else {
                    try convert(nil)
                    flushed = true
                }
            }
            let taken = min(count, pending.count)
            let out = Array(pending[..<taken])
            pending.removeFirst(taken)
            return out
        }

        /// Converts one input buffer (nil = end of stream, which flushes the resampler).
        private func convert(_ input: AVAudioPCMBuffer?) throws {
            let frames = Double(input?.frameLength ?? 0)
            let capacity = AVAudioFrameCount(frames * ratio) + 4_096
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { throw Failure.unreadable }
            var fed = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                guard let input, !fed else {
                    status.pointee = input == nil ? .endOfStream : .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            if let data = output.floatChannelData?[0], output.frameLength > 0 {
                pending.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
            }
        }
    }

    /// Writes the recording as a Dictum meeting wav next to `transcript`.
    static func importRecording(_ source: URL, as audio: URL) throws {
        // A Dictum recording keeps its two channels (mic = "Já").
        if source.pathExtension.lowercased() == "wav", isDictumFormat(source),
           let own = try? AudioFile.read(from: source), !own.mic.isEmpty || !own.system.isEmpty {
            try FileManager.default.copyItem(at: source, to: audio)
            return
        }
        let others = try samples(from: source)
        guard !others.isEmpty else { throw Failure.unreadable }
        try AudioFile.write(mic: [Float](repeating: 0, count: others.count), system: others, to: audio)
    }

    /// A Dictum meeting recording: 16 kHz, stereo, 16-bit integer PCM, named "schuzka-…".
    /// Only then is channel 0 the user's microphone; any other file goes through the mono import.
    static func isDictumFormat(_ url: URL) -> Bool {
        guard url.lastPathComponent.hasPrefix("schuzka-"), let file = try? AVAudioFile(forReading: url) else { return false }
        let format = file.fileFormat
        let bits = format.settings[AVLinearPCMBitDepthKey] as? Int
        let isFloat = format.settings[AVLinearPCMIsFloatKey] as? Bool ?? false
        return format.sampleRate == Double(AudioFile.sampleRate) && format.channelCount == 2 && bits == 16 && !isFloat
    }
}
