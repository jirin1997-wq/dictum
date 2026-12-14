import Foundation

// MARK: - Model

/// One YouTube video in the "Videa" section, saved as `video.json` in its own folder.
struct VideoRecord: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case queued, downloading, transcribing, analyzing, summarizing, done, failed
        /// Stopped by the user ("Zastavit"): not an error; "Pokračovat" picks it up where it stopped.
        case stopped

        /// True while the video waits in the queue or one of its steps runs.
        var isActive: Bool { ![.done, .failed, .stopped].contains(self) }

        /// What the status chip says.
        var label: String {
            switch self {
            case .queued: L10n.t("Ve frontě")
            case .downloading: L10n.t("Stahuji")
            case .transcribing: L10n.t("Přepisuji")
            case .analyzing: L10n.t("Hledám slidy")
            case .summarizing: L10n.t("Píšu shrnutí")
            case .done: L10n.t("Hotovo")
            case .failed: L10n.t("Selhalo")
            case .stopped: L10n.t("Zastaveno")
            }
        }
    }

    /// What the picture mostly is: slides of a talk, a screen recording (tutorial) or anything else.
    enum Kind: String, Codable, Sendable {
        case presentation, screen, other

        /// Title of the tab with the saved still screens.
        var slidesTitle: String {
            self == .screen ? L10n.t("Klíčové záběry") : L10n.t("Slidy")
        }
    }

    struct Chapter: Codable, Equatable, Sendable {
        var start: Double
        var title: String
    }

    var id: String
    var url: String
    var title: String
    var channel: String?
    /// As YouTube gives it: yyyyMMdd.
    var uploadDate: String?
    var duration: Double
    var addedAt: Date
    var language: String?
    /// Human readable, e.g. "YouTube titulky (ručně psané), jazyk en" or "lokální Whisper, jazyk cs".
    var transcriptSource: String?
    var chapters: [Chapter]
    var description: String?
    var status: Status
    var error: String?
    var kind: Kind
    /// A new summary was asked for ("Shrnout" / "Znovu shrnout") and is not written yet; kept on disk, so a quit or
    /// crash does not drop the request. Optional, so older video.json files still load.
    var summaryRequested: Bool?
    /// The failure cannot go away by trying again (a private, age-restricted, members-only or blocked video).
    var errorIsPermanent: Bool?
    /// Why the slide search failed; the video is still done (transcript and summary), the message is in its tab.
    var analysisError: String?

    init(id: String, url: String, addedAt: Date = Date()) {
        self.id = id
        self.url = url
        self.title = id
        self.duration = 0
        self.addedAt = addedAt
        self.chapters = []
        self.status = .queued
        self.kind = .other
    }

    /// The title, or the short link while the metadata is not there yet (a bare 11-character id says nothing).
    var displayTitle: String {
        title == id && channel == nil ? "youtu.be/" + id : title
    }
}

/// One timed piece of a video transcript, in seconds from the start of the video.
struct VideoSegment: Codable, Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String
}

/// One still screen saved from the video (a slide, or a key frame of a screen recording).
struct VideoSlide: Codable, Equatable, Sendable {
    /// Relative to the video folder, e.g. "slides/s001_01-23.jpg".
    var file: String
    /// "mm:ss" or "h:mm:ss".
    var time: String
    /// Seconds from the start.
    var t: Double
    /// How long the screen stayed still the first time.
    var heldSeconds: Double
    /// Later times the same screen came back.
    var alsoAt: [String]
    var ocrText: String
}

/// A saved snapshot or clip, read from its file name.
struct VideoMediaItem: Equatable, Sendable {
    let url: URL
    let number: Int
    /// Seconds from the start (the start of a clip).
    let t: Double
    /// End of a clip; nil for a snapshot.
    let end: Double?
}

// MARK: - Storage

/// Where the videos live: `~/Library/Application Support/Dictum/Videa/<id>/`. Deliberately not under Schuzky,
/// where every directory becomes a meeting folder.
enum VideoStore {
    /// The default root. `DICTUM_VIDEO_ROOT` overrides it (headless harness).
    nonisolated static var defaultRoot: URL {
        if let path = ProcessInfo.processInfo.environment["DICTUM_VIDEO_ROOT"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return Diagnostics.folder.appendingPathComponent("Videa", isDirectory: true)
    }

    /// The folder of one video, or nil when `id` is not a valid YouTube id (never a path outside the root).
    nonisolated static func folder(for id: String, root: URL) -> URL? {
        guard YouTubeLink.isValidID(id) else { return nil }
        return root.appendingPathComponent(id, isDirectory: true)
    }

    nonisolated static func recordURL(_ folder: URL) -> URL { folder.appendingPathComponent("video.json") }
    nonisolated static func mediaFolder(_ folder: URL) -> URL { folder.appendingPathComponent("media", isDirectory: true) }
    nonisolated static func videoURL(_ folder: URL) -> URL { mediaFolder(folder).appendingPathComponent("video.mp4") }
    nonisolated static func audioURL(_ folder: URL) -> URL { mediaFolder(folder).appendingPathComponent("audio.m4a") }
    nonisolated static func thumbURL(_ folder: URL) -> URL { folder.appendingPathComponent("thumb.jpg") }
    nonisolated static func transcriptJSONURL(_ folder: URL) -> URL { folder.appendingPathComponent("transcript.json") }
    nonisolated static func transcriptMarkdownURL(_ folder: URL) -> URL { folder.appendingPathComponent("transcript.md") }
    nonisolated static func summaryURL(_ folder: URL) -> URL { folder.appendingPathComponent("summary.txt") }
    /// Whisper's pieces done so far, while the transcript is not finished (see `WhisperCheckpoint`).
    nonisolated static func transcriptCheckpointURL(_ folder: URL) -> URL { folder.appendingPathComponent("transcript.partial.json") }
    nonisolated static func slidesFolder(_ folder: URL) -> URL { folder.appendingPathComponent("slides", isDirectory: true) }
    nonisolated static func slidesJSONURL(_ folder: URL) -> URL { folder.appendingPathComponent("slides.json") }
    nonisolated static func slidesPDFURL(_ folder: URL) -> URL { folder.appendingPathComponent("slidy.pdf") }
    nonisolated static func snapshotsFolder(_ folder: URL) -> URL { folder.appendingPathComponent("snimky", isDirectory: true) }
    nonisolated static func clipsFolder(_ folder: URL) -> URL { folder.appendingPathComponent("klipy", isDirectory: true) }

    nonisolated static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    nonisolated static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    nonisolated static func save(_ record: VideoRecord, root: URL) throws {
        guard let folder = folder(for: record.id, root: root) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(record).write(to: recordURL(folder), options: .atomic)
    }

    nonisolated static func load(id: String, root: URL) -> VideoRecord? {
        guard let folder = folder(for: id, root: root),
              let data = try? Data(contentsOf: recordURL(folder)),
              let record = try? decoder.decode(VideoRecord.self, from: data), record.id == id else { return nil }
        return record
    }

    /// Every saved video, newest first. Folders whose name is not a valid id, or without `video.json`, are skipped.
    nonisolated static func list(root: URL) -> [VideoRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { load(id: $0, root: root) }.sorted { $0.addedAt > $1.addedAt }
    }

    nonisolated static func segments(in folder: URL) -> [VideoSegment] {
        (try? Data(contentsOf: transcriptJSONURL(folder))).flatMap { try? decoder.decode([VideoSegment].self, from: $0) } ?? []
    }

    nonisolated static func slides(in folder: URL) -> [VideoSlide] {
        (try? Data(contentsOf: slidesJSONURL(folder))).flatMap { try? decoder.decode([VideoSlide].self, from: $0) } ?? []
    }

    /// A slide image path from `slides.json` is used only when it is one plain file name inside `slides/`, so a
    /// changed file can never point outside the video's folder.
    nonisolated static func isSafeSlideFile(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "slides", let name = parts.last, !name.isEmpty, !name.hasPrefix(".") else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_-.".unicodeScalars.contains($0)) }
    }

    /// Where a local transcription stopped: the segments so far, the sample (16 kHz) where the next piece starts, the
    /// language Whisper settled on, and the size of the sound file it was made from (another file starts over).
    struct WhisperCheckpoint: Codable, Equatable, Sendable {
        var segments: [VideoSegment]
        var offset: Int
        var spoken: String?
        var audioBytes: Int64
    }

    nonisolated static func checkpoint(in folder: URL) -> WhisperCheckpoint? {
        (try? Data(contentsOf: transcriptCheckpointURL(folder))).flatMap { try? decoder.decode(WhisperCheckpoint.self, from: $0) }
    }

    nonisolated static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    /// Snapshots (`snimky/NN_mm-ss.jpg`) or clips (`klipy/NN_from_to.mp4`) of a video, by number.
    nonisolated static func mediaItems(in directory: URL, pathExtension: String) -> [VideoMediaItem] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix("." + pathExtension) }.compactMap { name -> VideoMediaItem? in
            let stem = String(name.dropLast(pathExtension.count + 1))
            let parts = stem.split(separator: "_").map(String.init)
            guard parts.count >= 2, let number = Int(parts[0]),
                  let t = VideoTime.seconds(parts[1].replacingOccurrences(of: "-", with: ":")) else { return nil }
            let end = parts.count >= 3 ? VideoTime.seconds(parts[2].replacingOccurrences(of: "-", with: ":")) : nil
            return VideoMediaItem(url: directory.appendingPathComponent(name), number: number, t: t, end: end)
        }.sorted { $0.number < $1.number }
    }

    /// Next free number for a file in a folder: the highest existing numeric prefix ("07_…") plus one, not the
    /// file count, so a deleted file never makes two files share a number.
    nonisolated static func nextNumber(names: [String]) -> Int {
        let numbers = names.compactMap { name -> Int? in
            let prefix = name.split(separator: "_", maxSplits: 1).first.map(String.init) ?? ""
            guard !prefix.isEmpty, prefix.allSatisfy(\.isASCII), prefix.allSatisfy(\.isNumber) else { return nil }
            return Int(prefix)
        }
        return (numbers.max() ?? 0) + 1
    }

    nonisolated static func nextNumber(in directory: URL) -> Int {
        nextNumber(names: (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    // MARK: Transcript text

    /// Readable transcript: `[mm:ss]` paragraphs of about 30 s (ending at a sentence end when one comes within 60 s),
    /// chapter headings where YouTube has chapters.
    nonisolated static func transcriptMarkdown(title: String, source: String, segments: [VideoSegment],
                                               chapters: [VideoRecord.Chapter], paragraphSeconds: Double = 30) -> String {
        var lines = ["# " + L10n.t("Přepis") + ": " + title, "", L10n.t("Zdroj přepisu") + ": " + source, ""]
        let paragraphs = paragraphs(of: segments, chapters: chapters, paragraphSeconds: paragraphSeconds)
        for item in paragraphs {
            switch item {
            case .chapter(let chapter):
                lines += ["## \(VideoTime.clock(chapter.start)) \(chapter.title)", ""]
            case .text(let start, let text):
                lines += ["[\(VideoTime.clock(start))] " + text, ""]
            case .silentChapter(let chapter):
                lines += ["## \(VideoTime.clock(chapter.start)) \(chapter.title)", "", "(" + L10n.t("bez řeči") + ")", ""]
            }
        }
        return lines.joined(separator: "\n")
    }

    enum Paragraph: Equatable {
        case chapter(VideoRecord.Chapter)
        case text(start: Double, text: String)
        case silentChapter(VideoRecord.Chapter)
    }

    /// The transcript grouped into paragraphs, with chapter starts in between (port of the reference script).
    nonisolated static func paragraphs(of segments: [VideoSegment], chapters: [VideoRecord.Chapter],
                                       paragraphSeconds: Double = 30) -> [Paragraph] {
        var out: [Paragraph] = []
        var chapterIndex = 0
        var words: [String] = []
        var start: Double?
        func flush() {
            if let start, !words.isEmpty { out.append(.text(start: start, text: words.joined(separator: " "))) }
            words = []
            start = nil
        }
        for segment in segments {
            while chapterIndex < chapters.count, segment.start >= chapters[chapterIndex].start {
                flush()
                out.append(.chapter(chapters[chapterIndex]))
                chapterIndex += 1
            }
            if start == nil { start = segment.start }
            words.append(segment.text)
            let length = segment.end - (start ?? segment.start)
            let trimmed = segment.text.trimmingCharacters(in: .whitespaces)
            let sentenceEnd = [".", "?", "!", "…"].contains { trimmed.hasSuffix($0) }
            if (length >= paragraphSeconds && sentenceEnd) || length >= paragraphSeconds * 2 { flush() }
        }
        flush()
        for chapter in chapters[chapterIndex...] { out.append(.silentChapter(chapter)) }
        return out
    }

    /// The transcript in the meeting format (`**Řečník** _mm:ss_: text`, one paragraph per line), which the meeting
    /// summarizer reads.
    nonisolated static func summaryTranscript(_ segments: [VideoSegment]) -> String {
        paragraphs(of: segments, chapters: []).compactMap { item -> String? in
            guard case .text(let start, let text) = item else { return nil }
            return "**Řečník** _\(MeetingMerge.clock(start))_: \(text)"
        }.joined(separator: "\n\n")
    }
}

// MARK: - Pure helpers

/// A YouTube video link reduced to its id. Playlist parameters are dropped; a link that is only a playlist, or any
/// other site, is refused.
struct YouTubeLink: Equatable, Sendable {
    let id: String

    /// The canonical watch URL, the only form passed to yt-dlp.
    var url: String { "https://www.youtube.com/watch?v=\(id)" }

    nonisolated static func isValidID(_ id: String) -> Bool {
        id.count == 11 && id.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-")
        }
    }

    /// A YouTube link that names a playlist but no single video ("/playlist?list=…"); refused with its own message.
    nonisolated static func isPlaylistOnly(_ text: String) -> Bool {
        guard parse(text) == nil else { return false }
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.lowercased().hasPrefix("http://") && !raw.lowercased().hasPrefix("https://") { raw = "https://" + raw }
        guard let components = URLComponents(string: raw), let host = components.host?.lowercased(),
              ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"].contains(host) else { return false }
        return components.queryItems?.contains { $0.name == "list" && !($0.value ?? "").isEmpty } == true
    }

    /// The link in pasted or dropped text that has more than the link ("Koukni: https://youtu.be/…"): the first
    /// word that is a video link; the text itself when there is none (it is then refused with its own message).
    nonisolated static func extract(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(where: \.isWhitespace) else { return trimmed }
        let words = trimmed.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<>()[]\"'.,;")) }
        return words.first { parse($0) != nil } ?? trimmed
    }

    nonisolated static func parse(_ text: String) -> YouTubeLink? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !raw.contains(" ") else { return nil }
        if !raw.lowercased().hasPrefix("http://") && !raw.lowercased().hasPrefix("https://") { raw = "https://" + raw }
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              var host = components.host?.lowercased(), components.user == nil, components.password == nil else { return nil }
        if let port = components.port, ![80, 443].contains(port) { return nil }
        for prefix in ["www.", "m.", "music."] where host.hasPrefix(prefix) {
            host = String(host.dropFirst(prefix.count))
            break
        }
        let path = components.path.split(separator: "/").map(String.init)
        let candidate: String?
        switch host {
        case "youtu.be":
            candidate = path.first
        case "youtube.com", "youtube-nocookie.com":
            if path.first == "watch" || path.isEmpty {
                candidate = components.queryItems?.first { $0.name == "v" }?.value
            } else if path.count >= 2, ["shorts", "embed", "live", "v", "e"].contains(path[0]) {
                candidate = path[1]
            } else {
                candidate = nil
            }
        default:
            candidate = nil
        }
        guard let candidate, isValidID(candidate) else { return nil }
        return YouTubeLink(id: candidate)
    }
}

enum VideoTime {
    /// "mm:ss", or "h:mm:ss" from one hour on (rounded to whole seconds).
    nonisolated static func clock(_ seconds: Double) -> String {
        // Clamped before the conversion: Int(_:) traps above Int.max, and `from` in get_video comes from a client.
        let total = Int(seconds.isFinite ? min(max(seconds.rounded(), 0), 1e9) : 0)
        let hours = total / 3600, minutes = total % 3600 / 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%02d:%02d", minutes, rest)
    }

    /// The clock for a file name: "mm-ss" or "h-mm-ss".
    nonisolated static func fileStamp(_ seconds: Double) -> String {
        clock(seconds).replacingOccurrences(of: ":", with: "-")
    }

    /// Seconds of "ss", "mm:ss" or "h:mm:ss" (fractions allowed); nil for anything else.
    nonisolated static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value >= 0, value.isFinite else { return nil }
            total = total * 60 + value
        }
        return total
    }
}

/// A clip range checked against the video: start inside the video, end after start (clamped to the end of the
/// video), not longer than `maximum` seconds.
enum ClipRange {
    enum Problem: Error, Equatable, LocalizedError {
        case startPastEnd
        case endBeforeStart
        case tooLong(Double)

        var errorDescription: String? {
            switch self {
            case .startPastEnd: L10n.t("Začátek výstřižku je za koncem videa.")
            case .endBeforeStart: L10n.t("Konec výstřižku musí být po začátku.")
            case .tooLong(let limit): L10n.f("Výstřižek může mít nejvýš %d s.", Int(limit))
            }
        }
    }

    nonisolated static let maximumSeconds: Double = 180

    nonisolated static func validate(start: Double, end: Double, duration: Double,
                                     maximum: Double = maximumSeconds) -> Result<ClosedRange<Double>, Problem> {
        let a = max(0, start)
        if duration > 0, a >= duration { return .failure(.startPastEnd) }
        let b = duration > 0 ? min(end, duration) : end
        if b <= a { return .failure(.endBeforeStart) }
        if b - a > maximum { return .failure(.tooLong(maximum)) }
        return .success(a...b)
    }
}
