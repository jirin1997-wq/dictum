import Foundation

/// Search across all saved meetings: transcript lines and summaries, ranked by the words of the query they
/// contain. Czech word forms match by their start ("kampaně", "kampaní" → "kampa"), case and diacritics do not
/// matter. Rare words weigh more than words most meetings have, and query words standing together in a line
/// ("media streaming package") weigh more than the same words apart (`Query`). Used by the search under the
/// meeting list, the questions across meetings and the Claude connector (search_transcripts).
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
            // A one-digit number is a word of its own ("MOD 3"); one letter is not.
            if word.count == 1, word.allSatisfy(\.isNumber) { starts.insert(word) }
            for length in 2...min(5, max(2, word.count)) where word.count >= length {
                starts.insert(String(word.prefix(length)))
            }
        }
        return starts
    }

    // MARK: - Weighted query

    /// A query with a weight per word: what a line or meeting must have to answer it.
    /// - Weight: inverse document frequency over the meetings, so "streaming" or "Ploučnice" (in 3 of 69
    ///   meetings) counts about 30× more than "jsou" or "kampaně" (in most). Until 2026-12-16 every word counted
    ///   the same, and "jak jsou nastavené automatické kampaně na media streaming package" ranked lines about
    ///   any campaign setting with the lines about the package.
    /// - Pairs: neighbouring query words; a line that has them next to each other (one word between allowed)
    ///   gets the smaller weight of the two again.
    struct Query {
        let stems: [String]
        let pairs: [(String, String)]
        private(set) var weights: [String: Double]

        /// Topic words of `text` (`topicStems`), with equal weights until `weigh` is called.
        init(_ text: String) {
            let topic = MeetingSearch.topicStems(text)
            stems = topic
            let ordered = MeetingSearch.orderedStems(text).filter { topic.contains($0) }
            var pairs: [(String, String)] = []
            for (a, b) in zip(ordered, ordered.dropFirst()) where a != b { pairs.append((a, b)) }
            self.pairs = pairs
            weights = Dictionary(uniqueKeysWithValues: topic.map { ($0, 1.0) })
        }

        var isEmpty: Bool { stems.isEmpty }
        var total: Double { stems.reduce(0) { $0 + (weights[$1] ?? 0) } }

        /// Weights from how many of `meetings` (their word starts) have each word.
        mutating func weigh(_ meetings: [Set<String>]) {
            weights = MeetingSearch.weights(stems, in: meetings)
        }

        /// Weight of the words `starts` has (for a whole meeting).
        func covered(_ starts: Set<String>) -> Double {
            stems.filter { starts.contains($0) }.reduce(0) { $0 + (weights[$1] ?? 0) }
        }

        /// Weight of the query words in `text`, plus the bonus of pairs standing together.
        func score(_ text: String) -> Double {
            let lineWords = MeetingSearch.words(text)
            var present = Set<String>()
            for stem in stems where lineWords.contains(where: { MeetingSearch.wordMatches($0, stem: stem) }) { present.insert(stem) }
            var points = present.reduce(0) { $0 + (weights[$1] ?? 0) }
            for (a, b) in pairs where present.contains(a) && present.contains(b) && Self.together(a, b, in: lineWords) {
                points += min(weights[a] ?? 0, weights[b] ?? 0)
            }
            return points
        }

        /// `score` as a share of all the words' weight (above 1 with pairs together).
        func relevance(_ text: String) -> Double {
            let all = total
            return all > 0 ? score(text) / all : 0
        }

        /// Whether a line answers the query: every word when there are one or two (words no meeting has do not
        /// count), else at least `share` of the words' weight. Two words as an "or" (the rarer one alone had half
        /// the weight) found every "media" for "media streaming" (review of 2026-12-16).
        func matches(_ text: String, share: Double = 0.5) -> Bool {
            let effective = stems.filter { (weights[$0] ?? 0) > 0 }
            guard !effective.isEmpty else { return false }
            if effective.count <= 2 {
                let lineWords = MeetingSearch.words(text)
                return effective.allSatisfy { stem in lineWords.contains { MeetingSearch.wordMatches($0, stem: stem) } }
            }
            return relevance(text) >= share
        }

        private static func together(_ a: String, _ b: String, in words: [String]) -> Bool {
            for (index, word) in words.enumerated() where MeetingSearch.wordMatches(word, stem: a) {
                for next in (index + 1)...min(index + 2, words.count)
                where next < words.count && MeetingSearch.wordMatches(words[next], stem: b) {
                    return true
                }
            }
            return false
        }
    }

    /// A word of a text answers a query word: by its start ("kampaněmi" for "kampa"), a number only as a whole
    /// ("21" is not "210").
    static func wordMatches(_ word: String, stem: String) -> Bool {
        stem.allSatisfy(\.isNumber) ? word == stem : word.hasPrefix(stem)
    }

    /// The text without the times of transcript lines ("_12:21_"), so numbers of a query are counted where they
    /// are said, not in every meeting's times: "21" was in almost every meeting and weighed nothing.
    static func withoutTimes(_ text: String) -> String {
        guard let pattern = try? Regex(#"_\d{2,}:\d{2}_"#) else { return text }
        return text.replacing(pattern, with: "")
    }

    /// Stems of the query in its word order, repeats kept (for the pairs of `Query`).
    static func orderedStems(_ query: String) -> [String] {
        words(query)
            .filter { $0.count >= 3 || $0.allSatisfy(\.isNumber) }
            .filter { !stopWords.contains($0) }
            .map { String($0.prefix(5)) }
    }

    /// Inverse document frequency of each stem over the meetings' word starts, at least 0.05:
    /// log((n + 1) / (meetings with it + 0.5)). A word no meeting has weighs 0: no line can have it, and with the
    /// top weight it only raised the bar for the other words (a typo, a mangled name).
    static func weights(_ stems: [String], in meetings: [Set<String>]) -> [String: Double] {
        let n = Double(meetings.count)
        var out: [String: Double] = [:]
        for stem in stems {
            let df = Double(meetings.reduce(0) { $0 + ($1.contains(stem) ? 1 : 0) })
            out[stem] = meetings.isEmpty ? 1 : (df == 0 ? 0 : max(0.05, log((n + 1) / (df + 0.5))))
        }
        return out
    }

    /// Word starts of a whole meeting (title, transcript, summary), kept per file until its text changes.
    private static var startsCache: [URL: (length: Int, starts: Set<String>)] = [:]

    static func meetingStarts(_ source: Source) -> Set<String> {
        let text = source.title + "\n" + source.transcript + "\n" + source.summary
        return cachedStarts(url: source.url, text: text)
    }

    /// `wordStarts` of the text without line times (`withoutTimes`), from the cache when the text of `url` has
    /// the same length as before.
    static func cachedStarts(url: URL?, text: String) -> Set<String> {
        let length = text.utf8.count
        if let url {
            lock.lock()
            let hit = startsCache[url]
            lock.unlock()
            if let hit, hit.length == length { return hit.starts }
        }
        let starts = wordStarts(withoutTimes(text))
        if let url {
            lock.lock()
            startsCache[url] = (length, starts)
            lock.unlock()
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

    /// Ranked hits over `sources`: lines with at least half of the query's weight (`Query.matches`), the most
    /// weight first. `speaker` keeps only lines of speakers whose label contains it; `from`/`to` keep meetings in
    /// that date range (inclusive, whole days). Weights come from all `sources`.
    static func search(_ query: String, in sources: [Source], speaker: String? = nil, from: Date? = nil, to: Date? = nil,
                       limit: Int = 50, includeSummaries: Bool = true) -> [Hit] {
        var weighted = Query(query)
        guard !weighted.isEmpty else { return [] }
        weighted.weigh(sources.map(meetingStarts))
        let speakerKey = speaker.map { words($0).joined(separator: " ") }.flatMap { $0.isEmpty ? nil : $0 }
        let calendar = Calendar.current
        var hits: [(hit: Hit, points: Double)] = []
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
                guard weighted.matches(line.text) else { continue }
                let points = weighted.score(line.text)
                hits.append((Hit(id: source.id, url: source.url, title: source.title, date: source.date, speaker: line.speaker,
                                 time: line.time, text: line.text, score: Int((points * 10).rounded()), index: index,
                                 before: index > 0 ? "\(lines[index - 1].speaker): \(lines[index - 1].text)" : nil,
                                 after: index + 1 < lines.count ? "\(lines[index + 1].speaker): \(lines[index + 1].text)" : nil),
                             points))
            }
            guard includeSummaries, speakerKey == nil else { continue }
            for line in source.summary.split(separator: "\n") where !line.hasPrefix("#") {
                // Headings ("## Kontrola automatizace") say nothing on their own.
                let text = line.trimmingCharacters(in: CharacterSet(charactersIn: "-*# ").union(.whitespaces))
                guard !text.isEmpty, weighted.matches(text) else { continue }
                // A summary line says what was agreed: ranked a little above a spoken line with the same words.
                let points = weighted.score(text) * 1.1
                hits.append((Hit(id: source.id, url: source.url, title: source.title, date: source.date,
                                 speaker: summarySpeaker, time: "", text: text, score: Int((points * 10).rounded()), index: -1,
                                 before: nil, after: nil), points))
            }
        }
        let sorted = hits.sorted {
            if $0.points != $1.points { return $0.points > $1.points }
            if $0.hit.date != $1.hit.date { return ($0.hit.date ?? .distantPast) > ($1.hit.date ?? .distantPast) }
            return $0.hit.index < $1.hit.index
        }
        return sorted.prefix(limit).map(\.hit)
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
