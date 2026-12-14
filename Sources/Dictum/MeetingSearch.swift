import Foundation

/// Search across all saved meetings: transcript lines and summaries, ranked by how many words of the query
/// they contain. Czech word forms match by their start ("kampaně", "kampaní" → "kampa"), case and diacritics
/// do not matter. Used by the search under the meeting list and by the Claude connector (search_transcripts).
/// Local only: reads the files on this Mac.
enum MeetingSearch {
    struct Source {
        let id: String
        let url: URL
        let title: String
        let date: Date?
        let transcript: String
        let summary: String
    }

    struct Hit: Equatable {
        let id: String
        let url: URL
        let title: String
        let date: Date?
        /// Speaker label, or "Souhrn" for a summary line.
        let speaker: String
        /// "mm:ss" in the meeting, empty for a summary line.
        let time: String
        let text: String
        let score: Int
        /// Position among the transcript lines (the same index the meeting view uses), -1 for a summary line.
        let index: Int
        /// The line before and after, for context.
        let before: String?
        let after: String?
        var isSummary: Bool { index < 0 }
    }

    static let summarySpeaker = "Souhrn"

    /// Words that carry no meaning in a search ("co", "jsme", "about").
    static let stopWords: Set<String> = [
        "a", "i", "o", "u", "v", "z", "k", "s", "na", "do", "od", "po", "za", "ze", "se", "si", "je", "to", "ten", "ta",
        "co", "jak", "kdy", "kde", "proc", "jsme", "jste", "jsem", "byl", "byla", "bylo", "bude", "ktery", "ktera",
        "ktere", "jaky", "jaka", "jake", "tom", "toho", "tohle", "neco", "jako", "taky", "take", "nebo", "ale",
        "the", "and", "or", "of", "to", "in", "on", "at", "is", "are", "was", "what", "when", "which", "with",
        "that", "this", "have", "about", "for"
    ]

    /// Folded word starts of the query: 3+ letters (or digits), not a stop word, at most their first 5 letters.
    static func stems(_ query: String) -> [String] {
        var seen = Set<String>()
        return words(query)
            .filter { $0.count >= 3 || $0.allSatisfy(\.isNumber) }
            .filter { !stopWords.contains($0) }
            .map { String($0.prefix(5)) }
            .filter { seen.insert($0).inserted }
    }

    /// Starts of words that ask about meetings in general ("schůzka", "téma", "co jsme řešili", "kdo mluvil"): every
    /// meeting has them, so they say nothing about which one is meant.
    static let genericPrefixes = ["schuz", "meeti", "porad", "tema", "resil", "probi", "bavil", "mluvi", "rikal",
                                  "rekl", "zmin", "domlu", "dohod"]

    /// `stems` without the words about meetings in general; all of them when nothing else is left
    /// ("schůzky o kampani" → "kampa").
    static func topicStems(_ query: String) -> [String] {
        let all = stems(query)
        let topic = all.filter { stem in !genericPrefixes.contains { stem.hasPrefix($0) } }
        return topic.isEmpty ? all : topic
    }

    /// Every start of 2 to 5 letters of the words of `text`, so `stems` are looked up without scanning the words
    /// ("kampaněmi" gives "ka", "kam", "kamp", "kampa").
    static func wordStarts(_ text: String) -> Set<String> {
        var starts = Set<String>()
        for word in words(text) {
            for length in 2...min(5, max(2, word.count)) where word.count >= length {
                starts.insert(String(word.prefix(length)))
            }
        }
        return starts
    }

    /// How many of the stems a meeting's word starts contain.
    static func covered(_ stems: [String], in starts: Set<String>) -> Int {
        stems.filter { starts.contains($0) }.count
    }

    /// Lower case, no diacritics, split on everything that is not a letter or digit.
    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "cs_CZ"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// How well `text` answers the query: one point per query word whose start opens a word of the text,
    /// plus the number of query words again when the whole query occurs as written (folded).
    static func score(_ text: String, stems: [String], phrase: String) -> Int {
        guard !stems.isEmpty else { return 0 }
        let lineWords = words(text)
        var points = stems.filter { stem in lineWords.contains { $0.hasPrefix(stem) } }.count
        if points > 0, stems.count > 1, !phrase.isEmpty, words(text).joined(separator: " ").contains(phrase) {
            points += stems.count
        }
        return points
    }

    /// The fewest query words a line must contain: all of one or two, otherwise more than half.
    static func minimumScore(for stems: [String]) -> Int {
        stems.count <= 2 ? stems.count : stems.count / 2 + 1
    }

    /// Ranked hits over `sources`. `speaker` keeps only lines of speakers whose label contains it;
    /// `from`/`to` keep meetings in that date range (inclusive, whole days).
    static func search(_ query: String, in sources: [Source], speaker: String? = nil, from: Date? = nil, to: Date? = nil,
                       limit: Int = 50, includeSummaries: Bool = true) -> [Hit] {
        let stems = stems(query)
        guard !stems.isEmpty else { return [] }
        let phrase = words(query).joined(separator: " ")
        let need = minimumScore(for: stems)
        let speakerKey = speaker.map { words($0).joined(separator: " ") }.flatMap { $0.isEmpty ? nil : $0 }
        let calendar = Calendar.current
        var hits: [Hit] = []
        for source in sources {
            if let from, let date = source.date, date < calendar.startOfDay(for: from) { continue }
            if let to, let date = source.date, let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: to)),
               date >= end { continue }
            var lines: [(speaker: String, time: String, text: String)] = []
            for line in source.transcript.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let match = String(line).firstMatch(of: MeetingMerge.linePattern) else { continue }
                lines.append((String(match.1), String(match.2), String(match.3)))
            }
            for (index, line) in lines.enumerated() {
                if let speakerKey, !words(line.speaker).joined(separator: " ").contains(speakerKey) { continue }
                let points = score(line.text, stems: stems, phrase: phrase)
                guard points >= need else { continue }
                hits.append(Hit(id: source.id, url: source.url, title: source.title, date: source.date, speaker: line.speaker,
                                time: line.time, text: line.text, score: points, index: index,
                                before: index > 0 ? "\(lines[index - 1].speaker): \(lines[index - 1].text)" : nil,
                                after: index + 1 < lines.count ? "\(lines[index + 1].speaker): \(lines[index + 1].text)" : nil))
            }
            guard includeSummaries, speakerKey == nil else { continue }
            for line in source.summary.split(separator: "\n") where !line.hasPrefix("#") {
                // Headings ("## Kontrola automatizace") say nothing on their own.
                let text = line.trimmingCharacters(in: CharacterSet(charactersIn: "-*# ").union(.whitespaces))
                guard !text.isEmpty else { continue }
                let points = score(text, stems: stems, phrase: phrase)
                guard points >= need else { continue }
                // A summary line says what was agreed: ranked a little above a single spoken line.
                hits.append(Hit(id: source.id, url: source.url, title: source.title, date: source.date,
                                speaker: summarySpeaker, time: "", text: text, score: points + 1, index: -1,
                                before: nil, after: nil))
            }
        }
        let sorted = hits.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.date != $1.date { return ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            return $0.index < $1.index
        }
        return Array(sorted.prefix(limit))
    }

    /// Meeting start from a file name "schuzka-2026-11-26_17-12 …".
    static func date(fromFileName name: String) -> Date? {
        guard let range = name.range(of: #"\d{4}-\d{2}-\d{2}_\d{2}-\d{2}"#, options: .regularExpression) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return formatter.date(from: String(name[range]))
    }

    /// "2026-11-26" or "26. 11. 2026" → that day.
    static func day(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd", "d. M. yyyy", "d.M.yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    // MARK: - Files

    /// Read transcripts, kept until the file changes, so typing a query does not reread every meeting.
    private static var cache: [URL: (modified: Date, transcript: String, summary: String)] = [:]
    private static let lock = NSLock()

    /// Transcript and summary of a meeting file, from the cache when the files did not change.
    static func texts(of url: URL) -> (transcript: String, summary: String) {
        let summaryURL = url.deletingPathExtension().appendingPathExtension("summary.txt")
        let manager = FileManager.default
        let modified = [url, summaryURL].compactMap {
            (try? manager.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }.max() ?? .distantPast
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[url], cached.modified == modified { return (cached.transcript, cached.summary) }
        let transcript = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let summary = (try? String(contentsOf: summaryURL, encoding: .utf8)) ?? ""
        cache[url] = (modified, transcript, summary)
        return (transcript, summary)
    }
}
