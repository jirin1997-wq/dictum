import AppKit
import AVFoundation
import Foundation
import PDFKit

/// Headless check of the whole video pipeline: `DICTUM_VIDEO_TEST=<youtube link> .build/debug/Dictum`.
/// Runs into a new temporary root (or `DICTUM_VIDEO_ROOT`), installs the tools when missing (into
/// `DICTUM_VIDEO_TOOLS` or the app's Tools folder), then makes one snapshot, one clip and the slides PDF, prints a
/// JSON report on stdout and exits (0 when the video is done). Never opens the UI, writes no UserDefaults and no
/// line into the app's diagnostics log (its log goes to stderr).
/// Options: `DICTUM_VIDEO_WHISPER=1` transcribes locally even when subtitles exist; `DICTUM_VIDEO_NO_SUMMARY=1`;
/// `DICTUM_VIDEO_SNAPSHOT=<seconds>` (default: the middle) and `DICTUM_VIDEO_CLIP=<from>-<to>` in seconds (default 2-6).
@MainActor
enum VideoHarness {
    static func run(link: String) async -> Int32 {
        VideoLog.toStandardError = true
        let env = ProcessInfo.processInfo.environment
        let root = env["DICTUM_VIDEO_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("dictum-video-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let started = Date()
        let tools = VideoTools()
        // Not kept: the pipeline asks once per video, so the model (about 1.6 GB) is released right after the
        // transcription instead of staying loaded beside the summary model (16 GB Macs froze with both, 2026-12-08).
        let library = VideoLibrary(root: root, tools: tools, transcriber: {
            let transcriber = Transcriber()
            try await transcriber.load { _ in }
            return transcriber
        })
        library.forceWhisper = env["DICTUM_VIDEO_WHISPER"] == "1"
        library.summariesEnabled = env["DICTUM_VIDEO_NO_SUMMARY"] != "1"

        var report: [String: Any] = ["root": root.path, "link": link]
        let id: String
        do {
            id = try library.add(url: link)
        } catch {
            report["error"] = error.localizedDescription
            print(json(report))
            return 1
        }
        await library.waitUntilIdle()
        report["pipelineSeconds"] = Int(Date().timeIntervalSince(started))
        report["tools"] = Dictionary(uniqueKeysWithValues: VideoTools.Tool.allCases.map { ($0.rawValue, tools.version(of: $0) ?? "-") })
        guard let record = library.record(id), let folder = library.folder(id) else {
            report["error"] = "record missing"
            print(json(report))
            return 1
        }
        if let data = try? VideoStore.encoder.encode(record), let object = try? JSONSerialization.jsonObject(with: data) {
            report["record"] = object
        }
        report["transcriptSourceLabel"] = record.transcriptSourceLabel ?? "-"
        let segments = VideoStore.segments(in: folder)
        report["transcriptSegments"] = segments.count
        report["transcriptStart"] = segments.prefix(4).map { "[\(VideoTime.clock($0.start))] \($0.text)" }
        let slides = VideoStore.slides(in: folder)
        report["slides"] = slides.map { ["file": $0.file, "time": $0.time, "held": $0.heldSeconds, "alsoAt": $0.alsoAt,
                                         "ocr": String($0.ocrText.prefix(120))] }
        let summary = (try? String(contentsOf: VideoStore.summaryURL(folder), encoding: .utf8)) ?? ""
        report["summaryCharacters"] = summary.count

        if record.status == .done {
            let audio = VideoStore.audioURL(folder)
            if FileManager.default.fileExists(atPath: audio.path) {
                let samples = (try? await Task.detached { try AudioImport.samples(from: audio) }.value) ?? []
                report["audioReadableSeconds"] = Double(samples.count) / 16_000
            }
            let snapshotAt = env["DICTUM_VIDEO_SNAPSHOT"].flatMap(Double.init) ?? record.duration / 2
            do {
                let started = Date()
                let snapshot = try await library.snapshot(id: id, at: snapshotAt)
                let size = (NSImage(contentsOf: snapshot)?.representations.first).map { "\($0.pixelsWide)x\($0.pixelsHigh)" } ?? "?"
                report["snapshot"] = ["file": snapshot.lastPathComponent, "pixels": size,
                                      "seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10]
            } catch {
                report["snapshotError"] = error.localizedDescription
            }
            let clipRange = env["DICTUM_VIDEO_CLIP"].map { $0.split(separator: "-").compactMap { Double($0) } } ?? []
            let (clipFrom, clipTo) = clipRange.count == 2 ? (clipRange[0], clipRange[1]) : (2, min(6, record.duration))
            do {
                let started = Date()
                let clip = try await library.exportClip(id: id, from: clipFrom, to: clipTo)
                let asset = AVURLAsset(url: clip)
                let seconds = (try? await asset.load(.duration).seconds) ?? 0
                let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                var entry: [String: Any] = ["file": clip.lastPathComponent, "seconds": (seconds * 100).rounded() / 100,
                                            "expectedSeconds": clipTo - clipFrom,
                                            "audioTracks": audioTracks.count, "videoTracks": videoTracks.count,
                                            "exportSeconds": (Date().timeIntervalSince(started) * 10).rounded() / 10]
                if let track = videoTracks.first {
                    let size = (try? await track.load(.naturalSize)) ?? .zero
                    let range = (try? await track.load(.timeRange))?.duration.seconds ?? 0
                    entry["videoPixels"] = "\(Int(size.width))x\(Int(size.height))"
                    entry["videoTrackSeconds"] = (range * 100).rounded() / 100
                    let codec = ((try? await track.load(.formatDescriptions))?.first).map { CMFormatDescriptionGetMediaSubType($0) }
                    entry["videoCodec"] = codec.map(Self.fourCC) ?? "?"
                }
                if let track = audioTracks.first {
                    entry["audioTrackSeconds"] = (((try? await track.load(.timeRange))?.duration.seconds ?? 0) * 100).rounded() / 100
                }
                // The first frame of the clip must be the frame at its start in the source.
                if let first = try? await VideoAnalysis.grab(video: clip, at: 0, maximumSize: CGSize(width: 64, height: 36)),
                   let source = try? await VideoAnalysis.grab(video: VideoStore.videoURL(folder), at: clipFrom, maximumSize: CGSize(width: 64, height: 36)) {
                    entry["firstFrameDifference"] = (Self.difference(first, source) * 10).rounded() / 10
                }
                report["clip"] = entry
            } catch {
                report["clipError"] = error.localizedDescription
            }
            if let invalid = try? await library.exportClip(id: id, from: 5, to: 3) {
                report["clipInvalidRangeAccepted"] = invalid.lastPathComponent
            }
            do {
                let pdf = try await library.exportPDF(id: id)
                report["pdfPages"] = FileManager.default.fileExists(atPath: pdf.path) ? (PDFDocument(url: pdf)?.pageCount ?? -1) : 0
            } catch {
                report["pdfError"] = error.localizedDescription
            }
        }
        report["files"] = files(in: folder)
        report["totalSeconds"] = Int(Date().timeIntervalSince(started))
        print(json(report))
        return record.status == .done ? 0 : 1
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, as: UTF8.self)
    }

    /// Mean absolute difference (0-255) of two small images drawn into the same grayscale size.
    private static func difference(_ a: CGImage, _ b: CGImage) -> Double {
        func gray(_ image: CGImage) -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: 64 * 36)
            pixels.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 64,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 36))
            }
            return pixels
        }
        return VideoAnalysis.meanAbsoluteDifference(gray(a), gray(b))
    }

    /// Every file under the video folder with its size, relative paths.
    private static func files(in folder: URL) -> [String: Int] {
        var result: [String: Int] = [:]
        let base = folder.standardizedFileURL.path
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            result[path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path] = values?.fileSize ?? 0
        }
        return result
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
