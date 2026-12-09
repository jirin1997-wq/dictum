import Foundation

/// Meeting audio on disk: 16 kHz, 16-bit PCM, stereo. Left = microphone ("Já"), right = system audio ("Ostatní").
/// Kept next to the transcript so a meeting can be transcribed again later.
enum AudioFile {
    static let sampleRate: UInt32 = 16_000

    enum Failure: Error {
        case notWave
    }

    static func write(mic: [Float], system: [Float], to url: URL) throws {
        let count = max(mic.count, system.count)
        guard count > 0 else { return }
        var pcm = Data(capacity: count * 4)
        for index in 0..<count {
            appendSample(index < mic.count ? mic[index] : 0, to: &pcm)
            appendSample(index < system.count ? system[index] : 0, to: &pcm)
        }

        var file = header(dataBytes: pcm.count)
        file.append(pcm)
        try file.write(to: url, options: .atomic)
    }

    /// The 44-byte header of a 16 kHz, 16-bit stereo PCM file with `dataBytes` of samples after it.
    static func header(dataBytes: Int) -> Data {
        var file = Data()
        file.append(contentsOf: Array("RIFF".utf8))
        appendUInt32(UInt32(36 + dataBytes), to: &file)
        file.append(contentsOf: Array("WAVE".utf8))
        file.append(contentsOf: Array("fmt ".utf8))
        appendUInt32(16, to: &file)
        appendUInt16(1, to: &file)              // PCM
        appendUInt16(2, to: &file)              // channels
        appendUInt32(sampleRate, to: &file)
        appendUInt32(sampleRate * 4, to: &file) // byte rate
        appendUInt16(4, to: &file)              // block align
        appendUInt16(16, to: &file)             // bits per sample
        file.append(contentsOf: Array("data".utf8))
        appendUInt32(UInt32(dataBytes), to: &file)
        return file
    }

    /// Mono samples as little-endian 16-bit PCM, quantized exactly like `write`, so a file assembled from these bytes
    /// (RecordingSpool) is the same file `write` makes from the same samples.
    static func pcm16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples { appendSample(sample, to: &data) }
        return data
    }

    /// The file is mapped, not copied: it was read into Data and then copied again into a byte array, two copies of the
    /// whole WAV (358 MB each for 93 min) beside the decoded channels, at the start of every refine.
    static func read(from url: URL) throws -> (mic: [Float], system: [Float]) {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> (mic: [Float], system: [Float]) in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count > 12, String(decoding: UnsafeBufferPointer(rebasing: bytes[0..<4]), as: UTF8.self) == "RIFF"
            else { throw Failure.notWave }

            var offset = 12
            var dataStart: Int?
            var dataSize = 0
            while offset + 8 <= bytes.count {
                let id = String(decoding: UnsafeBufferPointer(rebasing: bytes[offset..<offset + 4]), as: UTF8.self)
                let size = Int(readUInt32(bytes, offset + 4))
                if id == "data" {
                    dataStart = offset + 8
                    dataSize = min(size, bytes.count - offset - 8)
                    break
                }
                offset += 8 + size + (size % 2)
            }
            guard let start = dataStart else { throw Failure.notWave }

            let frames = dataSize / 4
            var mic: [Float] = []
            var system: [Float] = []
            mic.reserveCapacity(frames)
            system.reserveCapacity(frames)
            for frame in 0..<frames {
                let base = start + frame * 4
                mic.append(Float(readInt16(bytes, base)) / 32767)
                system.append(Float(readInt16(bytes, base + 2)) / 32767)
            }
            return (mic, system)
        }
    }

    // MARK: - Byte helpers

    private static func appendSample(_ sample: Float, to data: inout Data) {
        let value = Int16(max(-1, min(1, sample)) * 32767).littleEndian
        withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    private static func readUInt32(_ bytes: UnsafeBufferPointer<UInt8>, _ index: Int) -> UInt32 {
        UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
    }

    private static func readInt16(_ bytes: UnsafeBufferPointer<UInt8>, _ index: Int) -> Int16 {
        Int16(bitPattern: UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8)
    }
}
