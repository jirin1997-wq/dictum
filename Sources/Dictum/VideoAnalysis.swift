import Accelerate
import AppKit
import AVFoundation
import CoreVideo
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

/// Picture work on a downloaded video with AVFoundation, Vision and PDFKit only (Dictum has no ffmpeg):
/// still-screen (slide) detection, full-resolution grabs, OCR, the slides PDF, snapshots and clips with sound.
enum VideoAnalysis {
    // MARK: Parameters (the reference script's, reviewed on real talks and tutorials)

    /// Samples per second for still-screen detection.
    static let sampleRate: Double = 2
    /// Size of the grayscale signature frames.
    static let signatureWidth = 64, signatureHeight = 36
    /// Mean absolute pixel change (0-255) under which two samples count as the same still screen.
    static let stillThreshold: Double = 2.5
    /// Seconds a screen must stay still to count.
    static let holdSeconds: Double = 2
    /// Bits (of 256) of the difference hash from which a still screen counts as a new slide.
    static let differentBits = 24
    /// More new screens than this per minute (in a video over two minutes) means a screen recording, not slides.
    static let screenRecordingPerMinute: Double = 3
    /// Most still screens saved of one video; more are thinned evenly over its length (a three-hour screen recording
    /// can have hundreds, each a full-resolution grab with OCR and a PDF page).
    static let maximumSlides = 150

    struct SlidePick: Equatable {
        /// Index of the sample to grab (the last still one of its run: builds and animations are finished there).
        var index: Int
        /// Index of the run's first still sample: when the screen appeared. The slide's time is this one, so a click
        /// on it plays the part where the screen is talked about, not the moment it goes away.
        var start: Int
        var heldSeconds: Double
        /// Sample indices where the same screen came back (the first still sample of each later run).
        var alsoAt: [Int]
    }

    // MARK: Pure helpers

    /// Mean absolute difference of two equally sized grayscale frames.
    static func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var total = 0
        for i in a.indices { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(a.count)
    }

    /// Runs of still samples (index ranges) at least `hold` seconds long. The first sample counts as still, like in
    /// the reference script; sample i is still when it differs from sample i-1 by less than `still`.
    static func stillRuns(_ frames: [[UInt8]], fps: Double = sampleRate, still: Double = stillThreshold,
                          hold: Double = holdSeconds) -> [ClosedRange<Int>] {
        guard frames.count >= 2 else { return [] }
        var isStill = [true]
        for i in 1..<frames.count { isStill.append(meanAbsoluteDifference(frames[i], frames[i - 1]) < still) }
        let minimum = max(1, Int((hold * fps).rounded()))
        var runs: [ClosedRange<Int>] = []
        var i = 0
        while i < isStill.count {
            guard isStill[i] else { i += 1; continue }
            var j = i
            while j + 1 < isStill.count, isStill[j + 1] { j += 1 }
            if j - i + 1 >= minimum { runs.append(i...j) }
            i = j + 1
        }
        return runs
    }

    /// Area-averaged resize of a grayscale frame (used for the hash; the sizes are tiny).
    static func resized(_ gray: [UInt8], width: Int, height: Int, to newWidth: Int, _ newHeight: Int) -> [Double] {
        var out = [Double](repeating: 0, count: newWidth * newHeight)
        for y in 0..<newHeight {
            let y0 = y * height / newHeight, y1 = max(y0 + 1, (y + 1) * height / newHeight)
            for x in 0..<newWidth {
                let x0 = x * width / newWidth, x1 = max(x0 + 1, (x + 1) * width / newWidth)
                var sum = 0.0
                for yy in y0..<min(y1, height) {
                    for xx in x0..<min(x1, width) { sum += Double(gray[yy * width + xx]) }
                }
                out[y * newWidth + x] = sum / Double((min(y1, height) - y0) * (min(x1, width) - x0))
            }
        }
        return out
    }

    /// Difference hash of `size`×`size` bits (16 → 256 bits in four words): each bit says whether a pixel is
    /// brighter than its right neighbour in a (size+1)×size reduction of the frame.
    static func differenceHash(_ gray: [UInt8], width: Int, height: Int, size: Int = 16) -> [UInt64] {
        let small = resized(gray, width: width, height: height, to: size + 1, size)
        var words = [UInt64](repeating: 0, count: (size * size + 63) / 64)
        var bit = 0
        for row in 0..<size {
            for col in 0..<size {
                let i = row * (size + 1) + col
                if small[i] > small[i + 1] { words[bit / 64] |= 1 << UInt64(bit % 64) }
                bit += 1
            }
        }
        return words
    }

    static func hammingDistance(_ a: [UInt64], _ b: [UInt64]) -> Int {
        zip(a, b).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
    }

    /// Unique still screens: the last still sample of every run, new when its hash differs from every screen kept
    /// so far by `differ` bits or more; a repeat only adds its start to `alsoAt` of the first match.
    static func pickSlides(_ frames: [[UInt8]], width: Int = signatureWidth, height: Int = signatureHeight,
                           fps: Double = sampleRate, still: Double = stillThreshold, hold: Double = holdSeconds,
                           differ: Int = differentBits) -> [SlidePick] {
        var picks: [SlidePick] = []
        var hashes: [[UInt64]] = []
        for run in stillRuns(frames, fps: fps, still: still, hold: hold) {
            let index = max(run.lowerBound, run.upperBound - 1)
            let hash = differenceHash(frames[index], width: width, height: height)
            if let match = hashes.firstIndex(where: { hammingDistance($0, hash) < differ }) {
                picks[match].alsoAt.append(run.lowerBound)
                continue
            }
            hashes.append(hash)
            picks.append(SlidePick(index: index, start: run.lowerBound, heldSeconds: Double(run.count) / fps, alsoAt: []))
        }
        return picks
    }

    /// At most `limit` picks spread over the video: its span from the first to the last pick in `limit` equal
    /// slots, the first pick of each slot kept (as the reference script's max_frames does).
    static func thinned(_ picks: [SlidePick], times: [Double], limit: Int) -> [SlidePick] {
        guard limit > 0, picks.count > limit, let first = picks.first, let last = picks.last,
              times.indices.contains(first.start), times.indices.contains(last.start) else { return picks }
        let t0 = times[first.start], span = times[last.start] - t0
        guard span > 0 else { return Array(picks.prefix(limit)) }
        var used = Set<Int>()
        return picks.filter { pick in
            let t = times.indices.contains(pick.start) ? times[pick.start] : t0
            let slot = min(limit - 1, max(0, Int((t - t0) / span * Double(limit))))
            return used.insert(slot).inserted
        }
    }

    /// Slides of a talk, a screen recording (many new screens a minute in a video over two minutes), or neither
    /// (fewer than two still screens).
    static func kind(newScreens: Int, duration: Double) -> VideoRecord.Kind {
        let minutes = duration / 60
        if minutes > 2, Double(newScreens) / minutes > screenRecordingPerMinute { return .screen }
        return newScreens >= 2 ? .presentation : .other
    }

    /// A time for a grab: inside the video, half a second before its end at the latest.
    static func clamped(_ t: Double, duration: Double) -> Double {
        guard duration > 0 else { return max(0, t) }
        return min(max(0, t), max(0, duration - 0.5))
    }

    // MARK: Sampling

    /// Grayscale signature frames (64×36) of the video at `sampleRate`, decoded in one pass with AVAssetReader.
    /// Returns the frames and their times in seconds. `pause` is awaited after about every two seconds of video (the
    /// reader waits meanwhile), so a recording that starts during a long pass stops the decoding within a moment.
    static func sampleFrames(video: URL, progress: (@Sendable (Double) -> Void)? = nil,
                             pause: (@Sendable () async throws -> Void)? = nil) async throws -> (frames: [[UInt8]], times: [Double]) {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw AnalysisError.noVideoTrack }
        let duration = try await asset.load(.duration).seconds
        let work = Task.detached(priority: .utility) { () async throws -> (frames: [[UInt8]], times: [Double]) in
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                // Video range, as YouTube's H.264 is: the luma stays 16-235 like the reference script's ffmpeg gray
                // frames, so `stillThreshold` means the same (full range stretched every difference by 16 %).
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw AnalysisError.unreadable }
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? AnalysisError.unreadable }
            defer { if reader.status == .reading { reader.cancelReading() } }
            var frames: [[UInt8]] = []
            var times: [Double] = []
            var next = 0.0
            let step = 1 / sampleRate
            var lastReport = -1
            var lastPause = 0.0
            // One pool per decoded frame: a long talk is about 100 000 frames, and the decoder's autoreleased objects
            // would otherwise stay until the whole pass ends.
            var more = true
            var decoded = 0.0
            while more {
                if Task.isCancelled { throw CancellationError() }
                if let pause, decoded - lastPause >= 2 {
                    lastPause = decoded
                    try await pause()
                }
                autoreleasepool {
                    guard let sample = output.copyNextSampleBuffer() else { more = false; return }
                    let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    if time.isFinite { decoded = time }
                    guard time.isFinite, time + 0.001 >= next, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
                    if let gray = signature(of: pixels) {
                        frames.append(gray)
                        times.append(time)
                    }
                    while next <= time + 0.001 { next += step }
                    if duration > 0, let progress {
                        let percent = Int(min(1, time / duration) * 100)
                        if percent != lastReport { lastReport = percent; progress(Double(percent) / 100) }
                    }
                }
            }
            if reader.status == .failed { throw reader.error ?? AnalysisError.unreadable }
            return (frames, times)
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// The luma plane of a frame scaled to the signature size.
    private static func signature(of pixels: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let planar = CVPixelBufferIsPlanar(pixels)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(pixels, 0) : CVPixelBufferGetBaseAddress(pixels) else { return nil }
        var source = vImage_Buffer(data: base,
                                   height: vImagePixelCount(planar ? CVPixelBufferGetHeightOfPlane(pixels, 0) : CVPixelBufferGetHeight(pixels)),
                                   width: vImagePixelCount(planar ? CVPixelBufferGetWidthOfPlane(pixels, 0) : CVPixelBufferGetWidth(pixels)),
                                   rowBytes: planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) : CVPixelBufferGetBytesPerRow(pixels))
        var out = [UInt8](repeating: 0, count: signatureWidth * signatureHeight)
        let status = out.withUnsafeMutableBytes { bytes -> vImage_Error in
            var target = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(signatureHeight),
                                       width: vImagePixelCount(signatureWidth), rowBytes: signatureWidth)
            return vImageScale_Planar8(&source, &target, nil, vImage_Flags(kvImageNoFlags))
        }
        return status == kvImageNoError ? out : nil
    }

    // MARK: Grabs, OCR, PDF

    enum AnalysisError: LocalizedError {
        case noVideoTrack
        case unreadable
        case writeFailed
        case export(String)

        var errorDescription: String? {
            switch self {
            case .noVideoTrack: L10n.t("Ve videu chybí obraz.")
            case .unreadable: L10n.t("Video se nepodařilo přečíst.")
            case .writeFailed: L10n.t("Obrázek se nepodařilo uložit.")
            case .export(let message): L10n.f("Výstřižek se nepodařilo uložit: %@", message)
            }
        }
    }

    /// The exact frame at `t` (clamped into the video), full resolution, upright.
    static func grab(video: URL, at t: Double, maximumSize: CGSize = .zero) async throws -> CGImage {
        let asset = AVURLAsset(url: video)
        let duration = try await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = maximumSize
        let time = CMTime(seconds: clamped(t, duration: duration), preferredTimescale: 600)
        return try await generator.image(at: time).image
    }

    /// Exact frames of one video for many grabs: one asset and one generator instead of one per frame.
    final class Grabber: @unchecked Sendable {
        private let generator: AVAssetImageGenerator
        private let duration: Double

        init(video: URL) async throws {
            let asset = AVURLAsset(url: video)
            duration = try await asset.load(.duration).seconds
            generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }

        func image(at t: Double) async throws -> CGImage {
            try await generator.image(at: CMTime(seconds: clamped(t, duration: duration), preferredTimescale: 600)).image
        }
    }

    static func writeJPEG(_ image: CGImage, to url: URL, quality: Double = 0.9) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AnalysisError.writeFailed
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw AnalysisError.writeFailed }
    }

    /// Vision's languages for slides of a video spoken in `language` (a two-letter code): that language and English;
    /// Czech and English when the language is unknown.
    static func ocrLanguages(for language: String?) -> [String] {
        let vision = ["cs": "cs-CZ", "sk": "sk-SK", "en": "en-US", "de": "de-DE", "fr": "fr-FR", "es": "es-ES", "it": "it-IT",
                      "pt": "pt-BR", "pl": "pl-PL", "nl": "nl-NL", "uk": "uk-UA", "ru": "ru-RU", "sv": "sv-SE", "da": "da-DK",
                      "no": "no-NO", "nb": "nb-NO", "tr": "tr-TR", "id": "id-ID", "vi": "vi-VT", "th": "th-TH", "ar": "ar-SA",
                      "zh": "zh-Hans", "ja": "ja-JP", "ko": "ko-KR"]
        guard let language, let code = vision[language.lowercased()] else { return ["cs-CZ", "en-US"] }
        return code == "en-US" ? ["en-US"] : [code, "en-US"]
    }

    /// What to ask Vision for: the wanted languages it supports, and whether English correction may run. When the
    /// video's own language is not supported, Vision detects the language itself and nothing is "corrected" into
    /// English (a Czech slide read with English correction loses its diacritics).
    static func ocrSettings(wanted: [String], supported: [String]) -> (languages: [String], correction: Bool, detect: Bool) {
        let languages = wanted.filter { supported.contains($0) }
        let missing = wanted.contains { !$0.hasPrefix("en") && !supported.contains($0) }
        return (languages, !missing, missing)
    }

    /// Text on an image (Vision, accurate, in `languages` where this macOS supports them), line by line.
    static func recognizeText(in image: CGImage, languages: [String] = ocrLanguages(for: nil)) async -> String {
        await Task.detached(priority: .utility) { () -> String in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            let settings = ocrSettings(wanted: languages, supported: (try? request.supportedRecognitionLanguages()) ?? [])
            request.usesLanguageCorrection = settings.correction
            request.automaticallyDetectsLanguage = settings.detect
            if !settings.languages.isEmpty { request.recognitionLanguages = settings.languages }
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            guard (try? handler.perform([request])) != nil else { return "" }
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return lines.joined(separator: "\n")
        }.value
    }

    /// One page per image, in order, each page the image's size. Removes the PDF when there are no images. The pages
    /// are drawn one at a time straight into the file (a JPEG goes in still compressed), so a few hundred
    /// full-resolution slides never sit in memory together; the file replaces the old one only when complete.
    static func writePDF(images: [URL], to url: URL) throws {
        guard !images.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var firstBox = CGRect(x: 0, y: 0, width: 1280, height: 720)
        guard let context = CGContext(temporary as CFURL, mediaBox: &firstBox, nil) else { throw AnalysisError.writeFailed }
        var pages = 0
        for image in images {
            autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(image as CFURL, nil),
                      let picture = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
                var box = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
                context.beginPage(mediaBox: &box)
                context.draw(picture, in: box)
                context.endPage()
                pages += 1
            }
        }
        context.closePDF()
        guard pages > 0 else { throw AnalysisError.writeFailed }
        // rename(2) swaps the file in one step, so a failed or concurrent write never leaves the video without a PDF.
        guard rename(temporary.path, url.path) == 0 else { throw AnalysisError.writeFailed }
    }

    // MARK: Player and clips

    /// The file has a sound track of its own (the combined fallback download does; YouTube's DASH video does not).
    static func hasAudioTrack(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio))?.isEmpty == false
    }

    /// Video and sound as one asset: the video-only file plus the separate audio file (or the video's own sound
    /// when there is no audio file). The player and the clips use it.
    static func composition(video: URL, audio: URL?) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else { throw AnalysisError.noVideoTrack }
        let videoRange = try await videoTrack.load(.timeRange)
        guard let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AnalysisError.unreadable
        }
        try target.insertTimeRange(CMTimeRange(start: .zero, duration: videoRange.duration), of: videoTrack, at: .zero)
        target.preferredTransform = try await videoTrack.load(.preferredTransform)

        // The audio asset must outlive the insertion: a track whose asset was already released fails with -11800.
        var soundTrack: AVAssetTrack?
        let audioAsset = audio.flatMap { FileManager.default.fileExists(atPath: $0.path) ? AVURLAsset(url: $0) : nil }
        if let audioAsset {
            soundTrack = try await audioAsset.loadTracks(withMediaType: .audio).first
        }
        if soundTrack == nil { soundTrack = try await videoAsset.loadTracks(withMediaType: .audio).first }
        if let soundTrack, let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let range = try await soundTrack.load(.timeRange)
            let length = CMTimeMinimum(range.duration, videoRange.duration)
            try sound.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: soundTrack, at: .zero)
        }
        withExtendedLifetime(audioAsset) {}
        return composition
    }

    /// Exports `range` (seconds) of video and sound as an H.264 mp4.
    static func exportClip(video: URL, audio: URL?, range: ClosedRange<Double>, to url: URL) async throws {
        let composition = try await composition(video: video, audio: audio)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw AnalysisError.export("preset")
        }
        try? FileManager.default.removeItem(at: url)
        session.outputURL = url
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.timeRange = CMTimeRange(start: CMTime(seconds: range.lowerBound, preferredTimescale: 600),
                                        end: CMTime(seconds: range.upperBound, preferredTimescale: 600))
        let box = ExportBox(session)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.session.exportAsynchronously {
                    switch box.session.status {
                    case .completed: continuation.resume()
                    case .cancelled: continuation.resume(throwing: CancellationError())
                    default:
                        let error = box.session.error as NSError?
                        let underlying = error?.userInfo[NSUnderlyingErrorKey] as? NSError
                        let detail = [error.map { "\($0.localizedDescription) (\($0.domain) \($0.code))" },
                                      underlying.map { "\($0.domain) \($0.code)" }].compactMap { $0 }.joined(separator: ", ")
                        continuation.resume(throwing: AnalysisError.export(detail.isEmpty ? "?" : detail))
                    }
                }
            }
        } onCancel: {
            box.session.cancelExport()
        }
    }
}

/// Lets the export session cross into the cancellation handler.
private final class ExportBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
}

/// YouTube's DASH files (the separate H.264 video and m4a sound) are fragmented MP4 whose initial `moov` already
/// states the whole duration in `mvhd`, `tkhd` and `mdhd` while every sample sits in the fragments after it.
/// AVFoundation adds both, so a 19 s video plays as 38 s and every time is off by a factor of two (measured on this
/// Mac, macOS 27). ffmpeg's remux (yt-dlp's m4a fixup) is not available in Dictum; zeroing those three durations in
/// place is enough: AVFoundation then takes the length from the fragments. Files that are not fragmented (no `mvex`)
/// are left alone, and patching twice changes nothing.
enum FragmentedMP4 {
    /// Byte ranges of the duration fields to zero in a file's beginning (up to its first `moof`), or none.
    static func durationFields(in data: Data) -> [Range<Int>] {
        let bytes = [UInt8](data)
        func box(at offset: Int, end: Int) -> (type: String, header: Int, size: Int)? {
            guard offset + 8 <= end else { return nil }
            var size = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            var header = 8
            if size == 1 {
                guard offset + 16 <= end else { return nil }
                size = bytes[(offset + 8)..<(offset + 16)].reduce(0) { $0 << 8 | Int($1) }
                header = 16
            } else if size == 0 {
                size = end - offset
            }
            guard size >= header else { return nil }
            return (type, header, size)
        }
        var fields: [Range<Int>] = []
        var fragmented = false
        func walk(_ start: Int, _ end: Int) {
            var offset = start
            while let item = box(at: offset, end: end) {
                let body = offset + item.header
                let boxEnd = min(end, offset + item.size)
                if body < boxEnd {
                    let version = bytes[body]
                    switch item.type {
                    case "mvex":
                        fragmented = true
                    case "mvhd", "mdhd":
                        let range = version == 1 ? (body + 24)..<(body + 32) : (body + 16)..<(body + 20)
                        if range.upperBound <= boxEnd { fields.append(range) }
                    case "tkhd":
                        let range = version == 1 ? (body + 28)..<(body + 36) : (body + 20)..<(body + 24)
                        if range.upperBound <= boxEnd { fields.append(range) }
                    case "trak", "mdia":
                        walk(body, boxEnd)
                    default:
                        break
                    }
                }
                offset += item.size
            }
        }
        var offset = 0
        while let item = box(at: offset, end: bytes.count) {
            if item.type == "moof" || item.type == "mdat" { break }
            if item.type == "moov" {
                guard offset + item.size <= bytes.count else { return [] }
                walk(offset + item.header, offset + item.size)
            }
            offset += item.size
        }
        return fragmented ? fields : []
    }

    /// Zeroes the header durations of a fragmented MP4 in place. True when something was changed.
    @discardableResult
    static func repair(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 4 << 20) ?? Data()
        var changed = false
        for field in durationFields(in: head) where head[field].contains(where: { $0 != 0 }) {
            try handle.seek(toOffset: UInt64(field.lowerBound))
            try handle.write(contentsOf: Data(count: field.count))
            changed = true
        }
        return changed
    }
}
