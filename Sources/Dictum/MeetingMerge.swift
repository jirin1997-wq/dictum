import Foundation

/// Joins the recordings of one meeting that was split when the recording stopped and started again.
/// Silence fills the wall-clock gap between parts, and transcript lines move by the same offset,
/// so the merged timestamps match the call clock.
enum MeetingMerge {
    struct Part: Sendable {
        /// Transcript (.md) of the part; its audio and sidecars sit next to it.
        let transcript: URL
        /// Start of the part, from its file name.
        let start: Date
    }

    enum MergeError: LocalizedError {
        case nothingToMerge

        var errorDescription: String? {
            switch self {
            case .nothingToMerge: L10n.t("Žádné schůzky ke sloučení.")
            }
        }
    }

    static var sampleRate: Int { Int(AudioFile.sampleRate) }

    /// Transcript line: `**Speaker** _mm:ss_: text`. Minutes can have three digits.
    /// Compiled once and shared: a computed property compiled the regex again for every line it was used on
    /// (16× slower parses, 2026-12-09). Matching with one Regex value from several threads is safe.
    nonisolated(unsafe) static let linePattern = try! Regex<(Substring, Substring, Substring, Substring)>(#"^\*\*(.+?)\*\* _(\d{2,}:\d{2})_: (.*)$"#)

    // MARK: - Pure helpers

    /// Where a part starts on the merged timeline: its wall-clock start, or the end of the previous part when they would overlap.
    static func placement(wallStart: TimeInterval, elapsed: TimeInterval) -> TimeInterval {
        max(wallStart, elapsed)
    }

    /// Seconds of a clock text "mm:ss" (or "hh:mm:ss"). Unreadable text gives zero.
    static func seconds(fromClock text: String) -> TimeInterval {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        return TimeInterval(parts.reduce(0) { $0 * 60 + $1 })
    }

    /// Clock text "mm:ss", minutes may exceed 99.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// Moves one transcript line by `offset` seconds. Nil when the line is not a transcript line.
    static func shift(line: String, by offset: TimeInterval) -> String? {
        guard let match = line.firstMatch(of: linePattern) else { return nil }
        let moved = seconds(fromClock: String(match.2)) + offset
        return "**\(match.1)** _\(clock(moved))_: \(match.3)"
    }

    /// Transcript of the merged meeting: the first heading, then the lines of every part in order, shifted.
    static func mergedMarkdown(heading: String, parts: [(markdown: String, offset: TimeInterval)]) -> String {
        var text = heading + "\n\n"
        for part in parts {
            for line in part.markdown.split(separator: "\n", omittingEmptySubsequences: true) {
                if let moved = shift(line: String(line), by: part.offset) {
                    text += moved + "\n\n"
                }
            }
        }
        return text
    }

    // MARK: - Files

    /// Writes the merged transcript, audio, speaker samples, participants and notes into the first part's place.
    /// Other parts go to the Trash, so their files can still be restored. Returns the merged transcript.
    static func merge(_ parts: [Part], discard: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws -> URL {
        let ordered = parts.sorted { $0.start < $1.start }
        guard let first = ordered.first else { throw MergeError.nothingToMerge }
        let origin = first.start
        let rate = Double(sampleRate)

        var mic: [Float] = []
        var system: [Float] = []
        var markdownParts: [(markdown: String, offset: TimeInterval)] = []
        var partSamples: [[SpeakerSample]] = []
        var people: [String] = []
        var notes: [String] = []
        var screenParts: [(transcript: URL, offset: Double)] = []

        for part in ordered {
            // Audio of this part, read before anything is written.
            let audio = (try? AudioFile.read(from: Notetaker.audioURL(for: part.transcript))) ?? (mic: [], system: [])
            // Pad both channels to where the part starts on the merged timeline.
            let wall = part.start.timeIntervalSince(origin)
            let placed = placement(wallStart: wall, elapsed: Double(mic.count) / rate)
            let startSample = Int((placed * rate).rounded())
            let pad = max(0, startSample - mic.count)
            mic.append(contentsOf: repeatElement(0, count: pad))
            system.append(contentsOf: repeatElement(0, count: pad))
            // Both channels of the part, padded to the same length.
            let length = max(audio.mic.count, audio.system.count)
            mic += audio.mic + repeatElement(0, count: length - audio.mic.count)
            system += audio.system + repeatElement(0, count: length - audio.system.count)

            let markdown = (try? String(contentsOf: part.transcript, encoding: .utf8)) ?? ""
            markdownParts.append((markdown, Double(startSample) / rate))
            screenParts.append((part.transcript, Double(startSample) / rate))

            if let data = try? Data(contentsOf: SpeakerSample.sidecarURL(for: part.transcript)),
               let list = try? JSONDecoder().decode([SpeakerSample].self, from: data) {
                partSamples.append(list)
            } else {
                partSamples.append([])
            }
            for name in TeamsParticipants.load(for: part.transcript) where !people.contains(name) {
                people.append(name)
            }
            let notesURL = AppModel.notesURL(for: part.transcript)
            if let text = try? String(contentsOf: notesURL, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                notes.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        // Heading of the first part, e.g. "# Meeting join · 18. 11. 2026 9:00".
        let firstText = (try? String(contentsOf: first.transcript, encoding: .utf8)) ?? ""
        let heading = firstText.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "# Schůzka"

        // Each part numbers its own voices from "Host 1"; the same label in two parts is often two people.
        // Match the voices across parts so one person keeps one label and two people never share one.
        let unified = SpeakerUnify.unify(parts: zip(markdownParts, partSamples).map { (markdown: $0.0.markdown, samples: $0.1) })
        markdownParts = zip(markdownParts, unified.parts).map { (markdown: $0.1, offset: $0.0.offset) }
        let speakers = unified.samples

        try AudioFile.write(mic: mic, system: system, to: Notetaker.audioURL(for: first.transcript))
        try mergedMarkdown(heading: heading, parts: markdownParts)
            .write(to: first.transcript, atomically: true, encoding: .utf8)

        let fileManager = FileManager.default
        if !speakers.isEmpty, let data = try? JSONEncoder().encode(speakers) {
            try data.write(to: SpeakerSample.sidecarURL(for: first.transcript))
        }
        if !people.isEmpty {
            TeamsParticipants.save(people, for: first.transcript)
        }
        // Summary and backup of the first part describe the old text, so they go to the Trash.
        for stale in [AppModel.summaryURL(for: first.transcript), first.transcript.appendingPathExtension("bak")]
        where fileManager.fileExists(atPath: stale.path) {
            discard(stale)
        }
        let notesURL = AppModel.notesURL(for: first.transcript)
        if !notes.isEmpty {
            try notes.joined(separator: "\n\n").write(to: notesURL, atomically: true, encoding: .utf8)
        }

        // Screenshots of the later parts move onto the merged timeline before their folders go to the Trash.
        try? MeetingScreens.merge(parts: screenParts, into: first.transcript)

        for part in ordered.dropFirst() {
            for file in [part.transcript] + AppModel.companionFiles(of: part.transcript) {
                discard(file)
            }
        }
        return first.transcript
    }
}
