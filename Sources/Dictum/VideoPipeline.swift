import AVFoundation
import Accelerate
import Foundation

// MARK: - Pure pipeline helpers

/// The steps of turning a YouTube link into a saved, transcribed and analysed video. Pure helpers here (tested by the
/// selftest); the queue and the running jobs are in `VideoLibrary`.
enum VideoPipeline {
    /// Subtitle languages tried after the video's own language.
    static let preferredLanguages = ["cs", "sk", "en", "de"]
    /// Video only, H.264 in mp4 up to 1080p (AVFoundation cannot read VP9, AV1 or webm), progressive https first;
    /// the last resort is a combined mp4 (low resolution, its own sound).
    static let videoFormat = "bv[height<=1080][vcodec^=avc1][ext=mp4][protocol^=http]/bv[height<=1080][vcodec^=avc1][ext=mp4]/b[ext=mp4]"
    /// AAC sound in m4a, not the dynamic-range-compressed variant when there is a choice.
    static let audioFormat = "ba[ext=m4a][format_id!*=drc]/ba[ext=m4a]"
    /// Progress lines yt-dlp prints with `--newline` (see `progressFraction`).
    static let progressTemplate = "download:dictum-progress %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.total_bytes_estimate)s"
    /// Longest video taken: a longer one is many GB at 1080p, and hours of local Whisper.
    static let maximumHours = 4
    /// Upper bound of each yt-dlp download (`--max-filesize`).
    static let maximumVideoBytes = "6G"
    static let maximumAudioBytes = "1G"
    /// Free space kept beyond the video itself, so a meeting recording beside it never meets a full disk.
    static let diskReserveBytes: Int64 = 3_000_000_000
    /// Hosts the subtitle file may be fetched from directly (the URL comes from yt-dlp's metadata).
    static let subtitleHosts: Set<String> = ["www.youtube.com", "youtube.com", "m.youtube.com"]

    enum Failure: LocalizedError, Equatable {
        case invalidLink
        case playlist
        case live
        case ytdlp(String)
        case noVideo
        case noSpeech
        case cancelled
        case missingMedia
        /// The Whisper model could not be loaded (offline on first launch, a failed download).
        case whisperModel
        /// Longer than `maximumHours`.
        case tooLong(Int)
        /// Not enough free disk space; the estimate of what the video needs, formatted.
        case diskFull(String)

        var errorDescription: String? {
            switch self {
            case .invalidLink: L10n.t("To není odkaz na video na YouTube.")
            case .playlist: L10n.t("Odkaz je jen playlist. Vlož odkaz na jedno video.")
            case .live: L10n.t("Živé vysílání zatím neumím, počkej na záznam.")
            case .ytdlp(let message): L10n.f("yt-dlp: %@", message)
            case .noVideo: L10n.t("Video se nepodařilo stáhnout.")
            case .noSpeech: L10n.t("Ve videu není slyšet řeč.")
            case .cancelled: L10n.t("Zrušeno")
            case .missingMedia: L10n.t("Video není stažené.")
            case .whisperModel: L10n.t("Model pro přepis řeči se nepodařilo načíst. Zkus to znovu, až bude Mac online.")
            case .tooLong(let hours): L10n.f("Video je delší než %d h, tak dlouhé zatím nezpracuji.", hours)
            case .diskFull(let size): L10n.f("Na disku není dost místa, video potřebuje asi %@.", size)
            }
        }
    }

    // MARK: Metadata

    /// What `yt-dlp -J` says about a video.
    struct Metadata: Equatable {
        var id: String
        var title: String
        var channel: String?
        var uploadDate: String?
        var duration: Double
        var language: String?
        var isLive: Bool
        var isPlaylist: Bool
        var chapters: [VideoRecord.Chapter]
        var description: String?
        /// yt-dlp's size estimate of the download in bytes, when it gives one.
        var sizeEstimate: Double?
        /// Track key → format (vtt, srv3, …) → URL.
        var subtitles: [String: [String: String]]
        var automaticCaptions: [String: [String: String]]
    }

    static func parseMetadata(_ data: Data) throws -> Metadata {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.ytdlp("JSON") }
        func string(_ key: String) -> String? {
            (json[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        func tracks(_ key: String) -> [String: [String: String]] {
            var result: [String: [String: String]] = [:]
            for (name, formats) in json[key] as? [String: Any] ?? [:] where name != "live_chat" {
                var byExt: [String: String] = [:]
                for format in formats as? [[String: Any]] ?? [] {
                    if let ext = format["ext"] as? String, let url = format["url"] as? String { byExt[ext] = url }
                }
                result[name] = byExt
            }
            return result
        }
        let liveStatus = string("live_status")
        let chapters = (json["chapters"] as? [[String: Any]] ?? []).compactMap { chapter -> VideoRecord.Chapter? in
            guard let start = (chapter["start_time"] as? NSNumber)?.doubleValue else { return nil }
            return VideoRecord.Chapter(start: start, title: chapter["title"] as? String ?? "")
        }
        return Metadata(
            id: string("id") ?? "",
            title: string("title") ?? "",
            channel: string("channel") ?? string("uploader"),
            uploadDate: string("upload_date"),
            duration: (json["duration"] as? NSNumber)?.doubleValue ?? 0,
            language: string("language"),
            isLive: (json["is_live"] as? Bool) == true || liveStatus == "is_live" || liveStatus == "is_upcoming",
            isPlaylist: string("_type") == "playlist",
            chapters: chapters,
            description: string("description"),
            sizeEstimate: ((json["filesize_approx"] ?? json["filesize"]) as? NSNumber)?.doubleValue,
            subtitles: tracks("subtitles"),
            automaticCaptions: tracks("automatic_captions"))
    }

    // MARK: Subtitles

    struct SubtitlePick: Equatable {
        var key: String
        var manual: Bool
    }

    /// Which subtitle track is the transcript: a track written by a person in the video's language, then Czech,
    /// Slovak, English, German. YouTube's automatic captions only when `allowAuto` (default: local Whisper instead),
    /// and then only the original-language track ("xx-orig"); the others are machine translations of it.
    static func pickSubtitles(manual: [String], auto: [String], metaLanguage: String?, wanted: String? = nil,
                              allowAuto: Bool = false) -> SubtitlePick? {
        let manualKeys = manual.filter { $0 != "live_chat" }.sorted()
        let meta = metaLanguage?.split(separator: "-").first.map(String.init)
        var prefs: [String] = []
        for language in [wanted, meta].compactMap({ $0 }) + preferredLanguages where !language.isEmpty && !prefs.contains(language) {
            prefs.append(language)
        }
        for language in prefs {
            if manualKeys.contains(language) { return SubtitlePick(key: language, manual: true) }
            if let key = manualKeys.first(where: { $0.hasPrefix(language + "-") }) { return SubtitlePick(key: key, manual: true) }
        }
        guard allowAuto else { return nil }
        let origs = auto.filter { $0.hasSuffix("-orig") }.sorted()
        if let wanted, auto.contains(wanted + "-orig") { return SubtitlePick(key: wanted + "-orig", manual: false) }
        if origs.count == 1 { return SubtitlePick(key: origs[0], manual: false) }
        if let meta, origs.contains(meta + "-orig") { return SubtitlePick(key: meta + "-orig", manual: false) }
        for key in manualKeys {
            let base = key.split(separator: "-").first.map(String.init) ?? key
            if origs.contains(base + "-orig") { return SubtitlePick(key: base + "-orig", manual: false) }
        }
        if origs.isEmpty, let meta, auto.contains(meta) { return SubtitlePick(key: meta, manual: false) }
        return nil
    }

    private static let cuePattern = try! Regex<(Substring, Substring?, Substring, Substring, Substring, Substring?, Substring, Substring, Substring)>(
        #"(\d+:)?(\d+):(\d+)\.(\d+)\s+-->\s+(\d+:)?(\d+):(\d+)\.(\d+)"#)

    /// WebVTT to segments. YouTube's automatic captions (`rolling`) repeat the previous line in every cue and add a
    /// new one; the repeats are dropped. A manual cue keeps all its lines, joined into one segment. Cues split only on truly empty lines:
    /// automatic captions contain lines with a single space that belong to their cue.
    static func parseVTT(_ text: String, rolling: Bool) -> [VideoSegment] {
        func seconds(_ h: Substring?, _ m: Substring, _ s: Substring, _ ms: Substring) -> Double {
            let hours = h.flatMap { Double($0.dropLast()) } ?? 0
            let fraction = (Double(ms) ?? 0) / pow(10, Double(ms.count))
            return hours * 3600 + (Double(m) ?? 0) * 60 + (Double(s) ?? 0) + fraction
        }
        var out: [VideoSegment] = []
        var previous: [String] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for block in normalized.split(separator: "\n\n", omittingEmptySubsequences: true) {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
            guard let cueIndex = lines.firstIndex(where: { $0.firstMatch(of: cuePattern) != nil }),
                  let match = lines[cueIndex].firstMatch(of: cuePattern) else { continue }
            let start = seconds(match.1, match.2, match.3, match.4)
            let end = seconds(match.5, match.6, match.7, match.8)
            var cueLines: [String] = []
            for raw in lines[(cueIndex + 1)...] {
                let untagged = String(raw).replacing(#/<[^>]+>/#, with: "")
                let body = htmlUnescaped(untagged).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !body.isEmpty { cueLines.append(body) }
            }
            if rolling {
                for body in cueLines where !previous.contains(body) {
                    out.append(VideoSegment(start: start, end: end, text: body))
                }
            } else if !cueLines.isEmpty {
                // A manual cue is one caption wrapped over lines: one segment.
                out.append(VideoSegment(start: start, end: end, text: cueLines.joined(separator: " ")))
            }
            if !cueLines.isEmpty { previous = cueLines }
        }
        return out
    }

    /// HTML character references as subtitles use them (named basics and numeric).
    static func htmlUnescaped(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}", "#39": "'"]
        var out = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            if let semi = after.prefix(10).firstIndex(of: ";") {
                let name = String(after[..<semi])
                var replacement: String?
                if let value = named[name] {
                    replacement = value
                } else if name.hasPrefix("#x") || name.hasPrefix("#X"), let code = UInt32(name.dropFirst(2), radix: 16), let scalar = Unicode.Scalar(code) {
                    replacement = String(Character(scalar))
                } else if name.hasPrefix("#"), let code = UInt32(name.dropFirst()), let scalar = Unicode.Scalar(code) {
                    replacement = String(Character(scalar))
                }
                if let replacement {
                    out += replacement
                    rest = after[after.index(after: semi)...]
                    continue
                }
            }
            out += "&"
            rest = after
        }
        return out + rest
    }

    // MARK: yt-dlp output

    /// Fraction of a download from a `dictum-progress <downloaded> <total> <estimate>` line; nil for other lines.
    static func progressFraction(_ line: String) -> Double? {
        let parts = line.split(separator: " ")
        guard parts.count >= 4, parts[0] == "dictum-progress", let done = Double(parts[1]) else { return nil }
        guard let total = Double(parts[2]) ?? Double(parts[3]), total > 0 else { return nil }
        return min(1, max(0, done / total))
    }

    /// The message of yt-dlp's last "ERROR:" line (without the prefix), else its last line.
    static func errorMessage(_ tail: String) -> String {
        let lines = tail.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let error = lines.last(where: { $0.hasPrefix("ERROR:") }) {
            return String(error.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces)
        }
        return lines.last ?? "?"
    }

    /// An output template for yt-dlp: a literal "%" in the folder path must be doubled.
    static func outputTemplate(folder: URL, stem: String) -> String {
        folder.path.replacingOccurrences(of: "%", with: "%%") + "/" + stem + ".%(ext)s"
    }

    // MARK: Whisper pieces

    /// Start indices of the pieces a long recording is transcribed in: about `target` seconds each, cut at the
    /// quietest half second within the last `window` seconds of a piece, so no word is cut in two and a recording that
    /// starts meanwhile waits at most one piece. The last piece may be up to 20 % longer than `target`.
    static func cutPoints(_ samples: [Float], rate: Int = 16_000, target: Double = whisperPieceSeconds,
                          window: Double = 8) -> [Int] {
        var cuts = [0]
        let targetCount = Int(target * Double(rate)), windowCount = Int(window * Double(rate))
        var start = 0
        while samples.count - start > Int(Double(targetCount) * 1.2) {
            let best = quietestPoint(samples, from: start + targetCount - windowCount, to: start + targetCount, rate: rate)
            cuts.append(best)
            start = best
        }
        return cuts
    }

    /// Seconds of one Whisper piece. Whisper hears 30 s at a time; a longer piece is decoded window by window, and
    /// on 2026-12-08 WhisperKit lost the 5 to 7 s after every window that ended inside a sentence (an 18 min video
    /// missed ten such stretches). Pieces under 30 s, cut in pauses, are decoded whole.
    static let whisperPieceSeconds: Double = 24

    /// Middle of the quietest half second in `samples[from..<to]` (stepping by 0.1 s); `to` when the range is too short.
    static func quietestPoint(_ samples: [Float], from: Int, to: Int, rate: Int = 16_000) -> Int {
        let frame = rate / 2, step = rate / 10
        let upper = min(to, samples.count)
        var best = to, bestEnergy = Float.infinity
        var position = max(0, from)
        samples.withUnsafeBufferPointer { buffer in
            while position + frame <= upper {
                var rms: Float = 0
                vDSP_rmsqv(buffer.baseAddress! + position, 1, &rms, vDSP_Length(frame))
                if rms < bestEnergy {
                    bestEnergy = rms
                    best = position + frame / 2
                }
                position += step
            }
        }
        return best
    }

    /// Whisper's segments of one piece moved to video time. A segment Whisper closed without an end time (start ==
    /// end) ends where the next one starts, or at the end of the piece.
    static func placedSegments(_ segments: [(start: Double, end: Double, text: String)], offset: Double,
                               pieceSeconds: Double) -> [VideoSegment] {
        let kept = segments.map { (start: $0.start, end: $0.end, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.text.isEmpty }
        return kept.enumerated().map { index, segment in
            var end = segment.end
            if end <= segment.start + 0.05 {
                end = index + 1 < kept.count ? max(segment.start, kept[index + 1].start) : max(segment.start, pieceSeconds)
            }
            return VideoSegment(start: segment.start + offset, end: min(end, pieceSeconds) + offset, text: segment.text)
        }
    }

    /// The language the rest of a video is transcribed in, from Whisper's detection on a piece with speech. YouTube's
    /// language field is set by the uploader and can be wrong ("ar" on an English webinar), so it only settles the
    /// languages Whisper confuses on short audio: Czech detected as Slovak or Polish stays Czech when YouTube says cs.
    static func whisperLanguage(detected: String?, meta: String?) -> String? {
        guard let detected = detected?.lowercased(), !detected.isEmpty else { return nil }
        let base = meta?.split(separator: "-").first.map { $0.lowercased() }
        let relatives: Set<String> = ["cs", "sk", "pl", "sl", "hr"]
        if let base, base != detected, relatives.contains(base), relatives.contains(detected) { return base }
        return detected
    }

    /// Bytes a download of `duration` seconds needs on disk: yt-dlp's estimate when there is one, else a generous
    /// 1080p H.264 rate (about 5 Mbit/s with the sound).
    static func neededBytes(duration: Double, estimate: Double?) -> Int64 {
        let bytes = estimate.flatMap { $0 > 0 ? $0 * 1.2 : nil } ?? max(0, duration) * 650_000
        return Int64(bytes)
    }

    /// Why a video is refused before its download (too long, not enough free space); nil when it may go on.
    static func admission(duration: Double, estimate: Double?, freeBytes: Int64?) -> Failure? {
        if duration > Double(maximumHours) * 3600 { return .tooLong(maximumHours) }
        let needed = neededBytes(duration: duration, estimate: estimate)
        if let freeBytes, freeBytes < needed + diskReserveBytes {
            return .diskFull(ByteCountFormatter.string(fromByteCount: needed + diskReserveBytes, countStyle: .file))
        }
        return nil
    }

    /// The transcript in the summarizer's form, the slide text as notes.
    static func slideNotes(_ slides: [VideoSlide], limit: Int = 8_000) -> String {
        let parts = slides.compactMap { slide -> String? in
            let text = slide.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : "[\(slide.time)] " + text.replacingOccurrences(of: "\n", with: " · ")
        }
        guard !parts.isEmpty else { return "" }
        return String(("Text na slidech:\n" + parts.joined(separator: "\n")).prefix(limit))
    }
}

extension VideoRecord {
    /// `transcriptSource` is stored as a code ("youtube-manual:en", "youtube-auto:en-orig", "whisper:cs"); this is
    /// what the UI says about it.
    var transcriptSourceLabel: String? {
        guard let source = transcriptSource else { return nil }
        let parts = source.split(separator: ":", maxSplits: 1).map(String.init)
        let language = parts.count > 1 ? parts[1] : "?"
        switch parts.first {
        case "youtube-manual": return L10n.f("YouTube titulky (ručně psané), jazyk %@", language)
        case "youtube-auto": return L10n.f("YouTube automatické titulky, jazyk %@", language)
        case "whisper": return L10n.f("lokální Whisper, jazyk %@", language)
        default: return source
        }
    }
}

// MARK: - Library and queue

/// The saved videos and the job queue, for the "Videa" view and the headless harness. One video is processed at a
/// time: metadata, subtitles (or local Whisper), download, slide detection with OCR, summary. Whisper, the picture
/// analysis and the summary wait while a recording or dictation runs (`isBusy`): on 2026-12-03 heavy work beside a
/// recording starved the live transcript and crashed the app.
@MainActor
final class VideoLibrary: ObservableObject {
    struct Progress: Equatable {
        /// Fraction of the current step, nil when unknown.
        var fraction: Double?
        /// The step waits for a recording or dictation to end.
        var waitingForRecording = false
    }

    @Published private(set) var videos: [VideoRecord] = []
    @Published private(set) var progress: [String: Progress] = [:]

    let root: URL
    let tools: VideoTools
    /// True while a recording starts, runs or is saved, or a dictation runs.
    var isBusy: @MainActor () -> Bool
    /// The loaded Whisper transcriber (the app's shared one; the harness loads its own).
    var transcriber: @MainActor () async throws -> Transcriber
    /// Summary of (transcript in meeting format, notes); the third argument waits while a recording runs and is
    /// awaited before every model request.
    var summarize: @MainActor (String, String, @escaping @Sendable () async throws -> Void) async throws -> String
    /// Always transcribe locally, ignoring YouTube subtitles (harness option).
    var forceWhisper = false
    /// Write a summary (off in some harness runs).
    var summariesEnabled = true

    private var queue: [String] = []
    /// Done videos queued for a new summary ("Shrnout" / "Znovu shrnout").
    private var summaryRequests: Set<String> = []
    private var current: (id: String, task: Task<Void, Never>)?
    /// The section was switched off: nothing new starts until `resumeInterrupted()`.
    private(set) var isSuspended = false
    /// The job stopped by `suspend()`; it keeps its status, so it resumes instead of showing as cancelled.
    private var suspendedJob: String?

    init(root: URL = VideoStore.defaultRoot, tools: VideoTools? = nil,
         isBusy: @escaping @MainActor () -> Bool = { false },
         transcriber: @escaping @MainActor () async throws -> Transcriber,
         summarize: @escaping @MainActor (String, String, @escaping @Sendable () async throws -> Void) async throws -> String = { transcript, notes, pause in
             try await MeetingSummarizer.summarize(transcript: transcript, notes: notes, subject: .video, pause: pause)
         }) {
        self.root = root
        self.tools = tools ?? .shared
        self.isBusy = isBusy
        self.transcriber = transcriber
        self.summarize = summarize
        reload()
    }

    func reload() {
        videos = VideoStore.list(root: root)
    }

    /// Queues the videos a quit or crash interrupted (their finished steps are skipped).
    func resumeInterrupted() {
        isSuspended = false
        for record in videos where record.status.isActive && !queue.contains(record.id) && current?.id != record.id {
            queue.append(record.id)
        }
        pump()
    }

    /// Stops all video work without marking anything failed (the experimental switch went off). The videos keep
    /// their status, and `resumeInterrupted()` picks them up again where they stopped.
    func suspend() {
        isSuspended = true
        // A queued new summary goes back to done (its old summary stays); the rest keep their status and resume.
        for id in queue where summaryRequests.remove(id) != nil {
            update(id) { $0.status = .done }
        }
        queue.removeAll()
        if let current {
            suspendedJob = current.id
            current.task.cancel()
        }
    }

    /// Render harness only: a made-up progress for a picture. Nothing runs.
    func previewProgress(_ id: String, _ value: Progress) {
        progress[id] = value
    }

    func record(_ id: String) -> VideoRecord? { videos.first { $0.id == id } }
    func folder(_ id: String) -> URL? { VideoStore.folder(for: id, root: root) }
    var isIdle: Bool { current == nil && queue.isEmpty }

    /// Adds a video by its link and queues it. A video already saved is not downloaded again (a failed one is
    /// retried). Returns its id.
    @discardableResult
    func add(url text: String) throws -> String {
        guard let link = YouTubeLink.parse(text) else {
            throw YouTubeLink.isPlaylistOnly(text) ? VideoPipeline.Failure.playlist : VideoPipeline.Failure.invalidLink
        }
        if let existing = record(link.id) {
            if existing.status == .failed {
                retry(id: link.id)
            } else if existing.status.isActive, current?.id != link.id, !queue.contains(link.id) {
                // Interrupted (a quit or crash) and not picked up yet: added again, it continues where it stopped.
                queue.append(link.id)
                pump()
            }
            return link.id
        }
        let record = VideoRecord(id: link.id, url: link.url)
        try VideoStore.save(record, root: root)
        videos.insert(record, at: 0)
        queue.append(link.id)
        pump()
        return link.id
    }

    /// Queues a failed video again; the steps it finished are kept.
    func retry(id: String) {
        guard record(id) != nil, current?.id != id, !queue.contains(id) else { return }
        update(id) {
            $0.status = .queued
            $0.error = nil
        }
        queue.append(id)
        pump()
    }

    /// Writes the summary of a done video again (or for the first time, when the model was not available). It runs
    /// as a job in the queue: every other step is done and is skipped, nothing is downloaded. A failure is shown in
    /// the summary tab; the old summary stays until a new one is written.
    func summarize(id: String) {
        guard let record = record(id), record.status == .done, current?.id != id, !queue.contains(id) else { return }
        summaryRequests.insert(id)
        update(id) {
            $0.status = .queued
            $0.error = nil
        }
        queue.append(id)
        pump()
    }

    /// Stops the running job of a video, or takes it out of the queue.
    func cancel(id: String) {
        if let current, current.id == id {
            current.task.cancel()
        } else if let index = queue.firstIndex(of: id) {
            queue.remove(at: index)
            let summaryOnly = summaryRequests.remove(id) != nil
            update(id) {
                $0.status = summaryOnly ? .done : .failed
                $0.error = summaryOnly ? nil : VideoPipeline.Failure.cancelled.localizedDescription
            }
        }
    }

    /// Cancels the video and moves its folder to the Trash.
    func delete(id: String) async throws {
        cancel(id: id)
        if let running = current, running.id == id { await running.task.value }
        if let folder = folder(id), FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        }
        videos.removeAll { $0.id == id }
        progress[id] = nil
    }

    /// Waits until the queue is empty (harness).
    func waitUntilIdle() async {
        while !isIdle { try? await Task.sleep(nanoseconds: 300_000_000) }
    }

    // MARK: Snapshots, clips, PDF

    /// Saves the frame at `t` in full resolution as `snimky/NN_mm-ss.jpg`.
    func snapshot(id: String, at t: Double) async throws -> URL {
        guard let folder = folder(id), FileManager.default.fileExists(atPath: VideoStore.videoURL(folder).path) else {
            throw VideoPipeline.Failure.missingMedia
        }
        let duration = record(id)?.duration ?? 0
        let time = VideoAnalysis.clamped(t, duration: duration)
        let image = try await VideoAnalysis.grab(video: VideoStore.videoURL(folder), at: time)
        let directory = VideoStore.snapshotsFolder(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Numbered right before writing (no suspension in between), so two snapshots never share a number.
        let name = String(format: "%02d_%@.jpg", VideoStore.nextNumber(in: directory), VideoTime.fileStamp(time))
        let url = directory.appendingPathComponent(name)
        try VideoAnalysis.writeJPEG(image, to: url)
        return url
    }

    /// Saves `from`...`to` seconds with sound as `klipy/NN_from_to.mp4` (at most `ClipRange.maximumSeconds`).
    func exportClip(id: String, from start: Double, to end: Double) async throws -> URL {
        guard let folder = folder(id), FileManager.default.fileExists(atPath: VideoStore.videoURL(folder).path) else {
            throw VideoPipeline.Failure.missingMedia
        }
        let range = try ClipRange.validate(start: start, end: end, duration: record(id)?.duration ?? 0).get()
        let directory = VideoStore.clipsFolder(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".export-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await VideoAnalysis.exportClip(video: VideoStore.videoURL(folder), audio: VideoStore.audioURL(folder),
                                           range: range, to: temporary)
        let name = String(format: "%02d_%@_%@.mp4", VideoStore.nextNumber(in: directory),
                          VideoTime.fileStamp(range.lowerBound), VideoTime.fileStamp(range.upperBound))
        let url = directory.appendingPathComponent(name)
        try FileManager.default.moveItem(at: temporary, to: url)
        return url
    }

    /// Rebuilds `slidy.pdf` from the slide images still on disk (a deleted image leaves `slides.json` too).
    @discardableResult
    func exportPDF(id: String) throws -> URL {
        guard let folder = folder(id) else { throw VideoPipeline.Failure.missingMedia }
        let slides = VideoStore.slides(in: folder).filter {
            VideoStore.isSafeSlideFile($0.file) && FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path)
        }
        try VideoStore.writeJSON(slides, to: VideoStore.slidesJSONURL(folder))
        let pdf = VideoStore.slidesPDFURL(folder)
        try VideoAnalysis.writePDF(images: slides.map { folder.appendingPathComponent($0.file) }, to: pdf)
        return pdf
    }

    // MARK: Queue

    private func pump() {
        guard current == nil, !queue.isEmpty, !isSuspended else { return }
        let id = queue.removeFirst()
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.process(id)
        }
        current = (id, task)
    }

    private func finished(_ id: String) {
        if current?.id == id { current = nil }
        if suspendedJob == id { suspendedJob = nil }
        progress[id] = nil
        pump()
    }

    private func update(_ id: String, _ change: (inout VideoRecord) -> Void) {
        guard let index = videos.firstIndex(where: { $0.id == id }) else { return }
        change(&videos[index])
        do {
            try VideoStore.save(videos[index], root: root)
        } catch {
            VideoLog.log("video.json \(id) nejde uložit: \(error.localizedDescription)")
        }
    }

    private func setStatus(_ id: String, _ status: VideoRecord.Status) {
        update(id) { $0.status = status }
        progress[id] = Progress(fraction: nil)
    }

    private func setFraction(_ id: String, _ fraction: Double?) {
        var value = progress[id] ?? Progress()
        value.fraction = fraction
        if value != progress[id] { progress[id] = value }
    }

    /// Sleeps while a recording or dictation runs. Cancelling the job ends the wait.
    private func waitWhileBusy(_ id: String) async throws {
        var logged = false
        while isBusy() {
            if !logged {
                logged = true
                VideoLog.log("\(id) čeká na konec nahrávání")
                var value = progress[id] ?? Progress()
                value.waitingForRecording = true
                progress[id] = value
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        if logged { progress[id]?.waitingForRecording = false }
    }

    // MARK: One video

    private func process(_ id: String) async {
        defer { finished(id) }
        guard let folder = folder(id), record(id) != nil else { return }
        let started = Date()
        let resummarize = summaryRequests.remove(id) != nil
        do {
            // Everything downloaded before (a resumed job, a new summary): the rest is local, no tool or network.
            if await hasLocalMedia(id, folder: folder) {
                VideoLog.log("\(id) média už jsou stažená, pokračuji bez sítě")
            } else {
                setStatus(id, .downloading)
                try await tools.ensureInstalled()
                try Task.checkCancellation()
                if !isSuspended { await tools.updateIfDue() }
                try Task.checkCancellation()

                let metadata = try await fetchMetadata(id)
                if metadata.isPlaylist { throw VideoPipeline.Failure.playlist }
                if metadata.isLive { throw VideoPipeline.Failure.live }
                update(id) { record in
                    record.title = metadata.title.isEmpty ? id : metadata.title
                    record.channel = metadata.channel
                    record.uploadDate = metadata.uploadDate
                    record.duration = metadata.duration
                    record.language = metadata.language
                    record.chapters = metadata.chapters
                    record.description = metadata.description
                }
                if !FileManager.default.fileExists(atPath: VideoStore.videoURL(folder).path),
                   let refusal = VideoPipeline.admission(duration: metadata.duration, estimate: metadata.sizeEstimate,
                                                         freeBytes: Self.freeBytes(at: root)) {
                    throw refusal
                }

                if !hasTranscript(folder), !forceWhisper,
                   let pick = VideoPipeline.pickSubtitles(manual: Array(metadata.subtitles.keys), auto: Array(metadata.automaticCaptions.keys),
                                                          metaLanguage: metadata.language) {
                    let segments = await fetchSubtitles(id, pick: pick, metadata: metadata, folder: folder)
                    if !segments.isEmpty {
                        update(id) { $0.transcriptSource = (pick.manual ? "youtube-manual:" : "youtube-auto:") + pick.key }
                        // Saved at once, so a resumed job needs no network for it.
                        try writeTranscript(id, folder: folder, segments: segments)
                    }
                }
                try Task.checkCancellation()

                try await downloadMedia(id, folder: folder)
            }
            try? await writeThumbnail(folder: folder, duration: record(id)?.duration ?? 0)

            if !hasTranscript(folder) {
                setStatus(id, .transcribing)
                let (segments, language) = try await transcribe(id, folder: folder, language: record(id)?.language)
                // No speech (a silent screen recording, music only): an empty transcript, so the slides are still
                // found and a retry does not run Whisper over the whole video again.
                if segments.isEmpty { VideoLog.log("\(id) bez řeči, pokračuji bez přepisu") }
                update(id) { $0.transcriptSource = "whisper:" + (segments.isEmpty ? "-" : (language ?? "?")) }
                try writeTranscript(id, folder: folder, segments: segments)
            }
            let segments = VideoStore.segments(in: folder)

            if !FileManager.default.fileExists(atPath: VideoStore.slidesJSONURL(folder).path) {
                setStatus(id, .analyzing)
                try await waitWhileBusy(id)
                try await analyze(id, folder: folder)
            }

            var summaryError: String?
            if summariesEnabled, resummarize || !FileManager.default.fileExists(atPath: VideoStore.summaryURL(folder).path) {
                setStatus(id, .summarizing)
                try await waitWhileBusy(id)
                do {
                    try await writeSummary(id, folder: folder, segments: segments)
                } catch {
                    if VideoTools.isCancellation(error) || Task.isCancelled { throw CancellationError() }
                    // The video is still done; the message is shown in the summary tab, with "Shrnout" to try again.
                    summaryError = error.localizedDescription
                    VideoLog.log("\(id) shrnutí selhalo: \(error.localizedDescription)")
                }
            }
            // Stopped during the last step: not done (a summary cut short would be missing for good).
            try Task.checkCancellation()
            update(id) {
                $0.status = .done
                $0.error = summaryError.map { L10n.f("Shrnutí se nepodařilo napsat: %@", $0) }
            }
            VideoLog.log("\(id) hotovo za \(Int(Date().timeIntervalSince(started))) s")
        } catch {
            let cancelled = VideoTools.isCancellation(error) || Task.isCancelled
            removePartialDownloads(folder)
            if cancelled, suspendedJob == id {
                // Stopped by `suspend()`: the status stays, so the video resumes later; resumed already, it goes first.
                suspendedJob = nil
                if resummarize { summaryRequests.insert(id) }
                if !isSuspended, !queue.contains(id) { queue.insert(id, at: 0) }
                VideoLog.log("\(id) pozastaveno")
                return
            }
            if cancelled, resummarize {
                // Only a new summary was asked for: the video stays done with the summary it had.
                update(id) {
                    $0.status = .done
                    $0.error = nil
                }
                VideoLog.log("\(id) nové shrnutí zrušeno")
                return
            }
            let message = cancelled ? VideoPipeline.Failure.cancelled.localizedDescription : error.localizedDescription
            update(id) {
                $0.status = .failed
                $0.error = message
            }
            VideoLog.log("\(id) selhalo: \(message)")
        }
    }

    /// The transcript is saved (possibly empty: a video without speech).
    private func hasTranscript(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: VideoStore.transcriptJSONURL(folder).path)
    }

    private func writeTranscript(_ id: String, folder: URL, segments: [VideoSegment]) throws {
        try VideoStore.writeJSON(segments, to: VideoStore.transcriptJSONURL(folder))
        if let record = record(id) {
            let markdown = VideoStore.transcriptMarkdown(title: record.title, source: record.transcriptSourceLabel ?? "?",
                                                         segments: segments, chapters: record.chapters)
            try markdown.write(to: VideoStore.transcriptMarkdownURL(folder), atomically: true, encoding: .utf8)
        }
    }

    /// The metadata is saved and the picture and sound are on disk (the sound in its own file, or in the video
    /// when it came as one combined file): nothing left needs yt-dlp or the network.
    private func hasLocalMedia(_ id: String, folder: URL) async -> Bool {
        guard let record = record(id), record.duration > 0,
              FileManager.default.fileExists(atPath: VideoStore.videoURL(folder).path) else { return false }
        if FileManager.default.fileExists(atPath: VideoStore.audioURL(folder).path) { return true }
        return await VideoAnalysis.hasAudioTrack(VideoStore.videoURL(folder))
    }

    /// Free space for important files on the volume of `url`; nil when unknown.
    nonisolated static func freeBytes(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    /// The watch URL rebuilt from the folder's validated id, never the one stored in video.json.
    private func watchURL(_ id: String) throws -> String {
        guard YouTubeLink.isValidID(id) else { throw VideoPipeline.Failure.invalidLink }
        return YouTubeLink(id: id).url
    }

    private func fetchMetadata(_ id: String) async throws -> VideoPipeline.Metadata {
        let url = try watchURL(id)
        let result = try await tools.runYTDLP(["-J", "--", url], timeout: 180, collectOutput: true)
        guard result.status == 0 else { throw VideoPipeline.Failure.ytdlp(VideoPipeline.errorMessage(result.errorTail)) }
        return try VideoPipeline.parseMetadata(result.output)
    }

    /// The chosen subtitle track as segments: fetched straight from the URL in the metadata (YouTube hosts only),
    /// with yt-dlp's own subtitle download as the fallback. Empty when neither works.
    private func fetchSubtitles(_ id: String, pick: VideoPipeline.SubtitlePick, metadata: VideoPipeline.Metadata,
                                folder: URL) async -> [VideoSegment] {
        let tracks = pick.manual ? metadata.subtitles : metadata.automaticCaptions
        var text: String?
        if let link = tracks[pick.key]?["vtt"], let url = URL(string: link) {
            do {
                let data = try await GuardedDownload.data(URLRequest(url: url, timeoutInterval: 60),
                                                          hosts: VideoPipeline.subtitleHosts, limit: 20_000_000)
                text = String(decoding: data, as: UTF8.self)
            } catch {
                VideoLog.log("\(id) titulky přímo nešly (\(error.localizedDescription)), zkouším yt-dlp")
            }
        }
        if text?.hasPrefix("WEBVTT") != true, let url = try? watchURL(id) {
            let work = folder.appendingPathComponent("tmp-subs", isDirectory: true)
            try? FileManager.default.removeItem(at: work)
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let result = try? await tools.runYTDLP(["--skip-download", pick.manual ? "--write-subs" : "--write-auto-subs",
                                                    "--sub-langs", pick.key, "--sub-format", "vtt",
                                                    "-o", VideoPipeline.outputTemplate(folder: work, stem: "subs"), "--", url], timeout: 180)
            let file = ((try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? [])
                .first { $0.pathExtension == "vtt" }
            if result?.status == 0, let file { text = try? String(contentsOf: file, encoding: .utf8) }
        }
        guard let text else { return [] }
        return VideoPipeline.parseVTT(text, rolling: !pick.manual)
    }

    /// Video (≤1080p H.264, no sound) and sound (m4a) as two files; no ffmpeg merge needed. Each is downloaded
    /// under a temporary name and only moved into place once both are there and repaired, so the player, snapshots
    /// and clips never open a file whose length is still wrong (see FragmentedMP4). A finished download is kept
    /// (yt-dlp writes `.part` until it is complete), so a resumed job skips it.
    private func downloadMedia(_ id: String, folder: URL) async throws {
        let url = try watchURL(id)
        let media = VideoStore.mediaFolder(folder)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let common = ["--newline", "--progress-template", VideoPipeline.progressTemplate, "--no-mtime", "--fixup", "never"]
        let video = VideoStore.videoURL(folder), audio = VideoStore.audioURL(folder)
        let videoPart = media.appendingPathComponent("video.dl.mp4"), audioPart = media.appendingPathComponent("audio.dl.m4a")
        let exists = { (file: URL) in FileManager.default.fileExists(atPath: file.path) }
        let report = { [weak self] (offset: Double, weight: Double) -> @Sendable (String) -> Void in
            { line in
                guard let fraction = VideoPipeline.progressFraction(line) else { return }
                Task { @MainActor in self?.setFraction(id, offset + fraction * weight) }
            }
        }
        if !exists(video), !exists(videoPart) {
            let result = try await tools.runYTDLP(common + ["--max-filesize", VideoPipeline.maximumVideoBytes, "-f", VideoPipeline.videoFormat,
                                                           "-o", VideoPipeline.outputTemplate(folder: media, stem: "video.dl"), "--", url],
                                                  timeout: 6 * 3600, onLine: report(0, 0.85))
            guard result.status == 0 else { throw VideoPipeline.Failure.ytdlp(VideoPipeline.errorMessage(result.errorTail)) }
            guard exists(videoPart) else { throw VideoPipeline.Failure.noVideo }
        }
        try Task.checkCancellation()
        if !exists(audio), !exists(audioPart) {
            let result = try await tools.runYTDLP(common + ["--max-filesize", VideoPipeline.maximumAudioBytes, "-f", VideoPipeline.audioFormat,
                                                           "-o", VideoPipeline.outputTemplate(folder: media, stem: "audio.dl"), "--", url],
                                                  timeout: 3 * 3600, onLine: report(0.85, 0.15))
            if result.status != 0 || !exists(audioPart) {
                let message = VideoPipeline.errorMessage(result.errorTail)
                // Only the combined fallback video carries its own sound. A video-only file without the separate
                // sound would play and export silent: the video fails, and "Zkusit znovu" fetches just the sound.
                guard await VideoAnalysis.hasAudioTrack(exists(videoPart) ? videoPart : video) else {
                    throw VideoPipeline.Failure.ytdlp(message)
                }
                VideoLog.log("\(id) zvuk zvlášť nešel (\(message)), video má zvuk v sobě")
            }
        }
        // YouTube's DASH files would otherwise play at twice their length (see FragmentedMP4).
        for (part, final) in [(videoPart, video), (audioPart, audio)] {
            if exists(part) {
                if try FragmentedMP4.repair(part) { VideoLog.log("\(id) opravena délka \(final.lastPathComponent)") }
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: part, to: final)
            } else if exists(final), try FragmentedMP4.repair(final) {
                VideoLog.log("\(id) opravena délka \(final.lastPathComponent)")
            }
        }
        setFraction(id, 1)
    }

    private func writeThumbnail(folder: URL, duration: Double) async throws {
        let url = VideoStore.thumbURL(folder)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let image = try await VideoAnalysis.grab(video: VideoStore.videoURL(folder), at: min(duration * 0.1, 30),
                                                 maximumSize: CGSize(width: 640, height: 640))
        try VideoAnalysis.writeJPEG(image, to: url, quality: 0.8)
    }

    /// Local Whisper in pieces of under 30 s cut in pauses (see `VideoPipeline.whisperPieceSeconds`); before every
    /// piece it waits while a recording runs. The language is detected on the first pieces with speech and then kept
    /// (`VideoPipeline.whisperLanguage`). The sound is decoded ten minutes at a time, never whole.
    private func transcribe(_ id: String, folder: URL, language: String?) async throws -> ([VideoSegment], String?) {
        let audio = FileManager.default.fileExists(atPath: VideoStore.audioURL(folder).path)
            ? VideoStore.audioURL(folder) : VideoStore.videoURL(folder)
        try await waitWhileBusy(id)
        // The model first: one that cannot load fails the video before any sound is decoded.
        let whisper = try await transcriber()
        let stream = try AudioImport.Stream(url: audio)
        let rate = 16_000, block = 10 * 60 * rate
        let total = (record(id)?.duration ?? 0) * Double(rate)
        var buffer: [Float] = []
        var base = 0
        var ended = false
        var spoken: String?
        var segments: [VideoSegment] = []
        while true {
            if !ended, buffer.count < block {
                let more = try await Task.detached(priority: .utility) { try stream.read(block) }.value
                if more.count < block { ended = true }
                buffer += more
            }
            guard !buffer.isEmpty else { break }
            let cuts = VideoPipeline.cutPoints(buffer)
            // Before the end of the file, the last piece waits for more sound: its cut needs what follows.
            let usable = ended ? cuts.count : cuts.count - 1
            for index in 0..<usable {
                try await waitWhileBusy(id)
                try Task.checkCancellation()
                let end = index + 1 < cuts.count ? cuts[index + 1] : buffer.count
                var piece = try await transcribePiece(whisper, buffer, cuts[index]..<end, base: base, language: spoken)
                if spoken == nil, piece.segments.map(\.text).joined(separator: " ").split(separator: " ").count >= 8 {
                    spoken = VideoPipeline.whisperLanguage(detected: piece.language, meta: language)
                    // Detected as a relative of the video's language (Slovak for Czech): this piece again in the right one.
                    if let spoken, spoken != piece.language {
                        piece = try await transcribePiece(whisper, buffer, cuts[index]..<end, base: base, language: spoken)
                    }
                }
                segments += piece.segments
                setFraction(id, total > 0 ? min(1, Double(base + end) / total) : nil)
            }
            let consumed = ended ? buffer.count : cuts[usable]
            buffer.removeFirst(consumed)
            base += consumed
            if ended { break }
        }
        return (segments, spoken)
    }

    /// One piece (`range` in `samples`, which start `base` samples into the video); a result long enough to have hit
    /// Whisper's output limit (as in the meetings' refine pass) is done again in two halves split at the quietest point.
    private func transcribePiece(_ whisper: Transcriber, _ samples: [Float], _ range: Range<Int>, base: Int, language: String?,
                                 depth: Int = 0) async throws -> (segments: [VideoSegment], language: String?) {
        let piece = Array(samples[range])
        let result = try await whisper.transcribeSegments(piece, language: language, prompt: false)
        let tokens = result.segments.reduce(0) { $0 + $1.tokenCount }
        if tokens >= 160, depth < 2, range.count >= 6 * 16_000 {
            let middle = VideoPipeline.quietestPoint(samples, from: range.lowerBound + range.count / 3,
                                                     to: range.lowerBound + range.count * 2 / 3)
            let left = try await transcribePiece(whisper, samples, range.lowerBound..<middle, base: base,
                                                 language: language ?? result.language, depth: depth + 1)
            let right = try await transcribePiece(whisper, samples, middle..<range.upperBound, base: base,
                                                  language: language ?? result.language, depth: depth + 1)
            return (left.segments + right.segments, language ?? result.language)
        }
        let placed = VideoPipeline.placedSegments(result.segments.map { (start: $0.start, end: $0.end, text: $0.text) },
                                                  offset: Double(base + range.lowerBound) / 16_000,
                                                  pieceSeconds: Double(range.count) / 16_000)
        return (placed, result.language)
    }

    /// Still screens: sampled at 2 fps, unique ones grabbed in full resolution with their text (OCR), `slides.json`
    /// and `slidy.pdf`; the video's kind from how many new screens a minute it shows. The decoding pauses while a
    /// recording or dictation runs.
    private func analyze(_ id: String, folder: URL) async throws {
        let video = VideoStore.videoURL(folder)
        let sampled = try await VideoAnalysis.sampleFrames(video: video, progress: { [weak self] fraction in
            Task { @MainActor in self?.setFraction(id, fraction * 0.7) }
        }, pause: { [weak self] in
            try await self?.waitWhileBusy(id)
        })
        let picks = VideoAnalysis.pickSlides(sampled.frames)
        let duration = (record(id)?.duration).flatMap { $0 > 0 ? $0 : nil } ?? sampled.times.last ?? 0
        let directory = VideoStore.slidesFolder(folder)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var slides: [VideoSlide] = []
        for (number, pick) in picks.enumerated() {
            try Task.checkCancellation()
            try await waitWhileBusy(id)
            // Grabbed at the end of its still run (finished builds), dated from when it appeared.
            let grabAt = VideoAnalysis.clamped(sampled.times[pick.index], duration: duration)
            let t = VideoAnalysis.clamped(sampled.times[pick.start], duration: duration)
            let image: CGImage
            do {
                image = try await VideoAnalysis.grab(video: video, at: grabAt)
            } catch {
                VideoLog.log("\(id) slide v \(VideoTime.clock(grabAt)) nejde uložit: \(error.localizedDescription)")
                continue
            }
            let name = String(format: "s%03d_%@.jpg", number + 1, VideoTime.fileStamp(t))
            try VideoAnalysis.writeJPEG(image, to: directory.appendingPathComponent(name))
            let text = await VideoAnalysis.recognizeText(in: image)
            slides.append(VideoSlide(file: "slides/" + name, time: VideoTime.clock(t), t: (t * 100).rounded() / 100,
                                     heldSeconds: pick.heldSeconds,
                                     alsoAt: pick.alsoAt.map { VideoTime.clock(sampled.times[$0]) }, ocrText: text))
            setFraction(id, 0.7 + 0.3 * Double(number + 1) / Double(max(1, picks.count)))
        }
        try VideoAnalysis.writePDF(images: slides.map { folder.appendingPathComponent($0.file) }, to: VideoStore.slidesPDFURL(folder))
        try VideoStore.writeJSON(slides, to: VideoStore.slidesJSONURL(folder))
        let kind = VideoAnalysis.kind(newScreens: slides.count, duration: duration)
        update(id) { $0.kind = kind }
    }

    /// The summary through the meetings' route, on this Mac only (Ollama, Apple's on-device model or the rules;
    /// never Claude, see `MeetingSummarizer.provider(for:available:)`). It waits while a recording or dictation runs
    /// before every model request. A video too short leaves no summary; a failing model throws.
    private func writeSummary(_ id: String, folder: URL, segments: [VideoSegment]) async throws {
        let transcript = VideoStore.summaryTranscript(segments)
        guard MeetingSummarizer.hasEnoughContent(transcript) else { return }
        let notes = VideoPipeline.slideNotes(VideoStore.slides(in: folder))
        let summary = try await summarize(transcript, notes) { [weak self] in
            try await self?.waitWhileBusy(id)
        }
        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try summary.write(to: VideoStore.summaryURL(folder), atomically: true, encoding: .utf8)
    }

    private func removePartialDownloads(_ folder: URL) {
        let media = VideoStore.mediaFolder(folder)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: media.path)) ?? []
        where name.hasSuffix(".part") || name.hasSuffix(".ytdl") || name.contains(".part-Frag") {
            try? FileManager.default.removeItem(at: media.appendingPathComponent(name))
        }
    }
}
