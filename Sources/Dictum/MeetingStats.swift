import Foundation

/// One saved meeting as the Overview's meetings tab needs it: what the list already knows (file, start, name),
/// plus what is read from the transcript once (length and speaking time per speaker) and the Teams participants.
struct MeetingRecord: Equatable {
    let url: URL
    /// Name from the transcript heading; nil for a meeting without a name of its own.
    let title: String?
    let start: Date
    /// Recorded seconds: the end of the last transcript line, or the saved audio when that is longer
    /// (transcription can stop before the recording does).
    let duration: TimeInterval
    /// Seconds of speech per speaker label ("Já", "Roman Bílý", "Osoba 2").
    let speaking: [String: TimeInterval]
    /// Names from `<base>.participants.json` (Teams roster), empty when the meeting has none.
    var participants: [String] = []

    /// Length and speaking time read from the transcript lines `**Speaker** _mm:ss_: text`.
    struct Digest: Equatable {
        var duration: TimeInterval = 0
        var speaking: [String: TimeInterval] = [:]
    }

    /// Seconds a line with this many words takes to say, for the last line and for lines whose next line does not
    /// start later (two channels can interleave out of order). About 150 words per minute.
    static let secondsPerWord = 0.4
    /// Longest stretch one line is credited with: a pause before the next line is silence, not speech.
    static let lineCap: TimeInterval = 30
    /// A line is credited at most this many times the time its words take, plus `slackSeconds`: a two-word "Ostatní"
    /// fragment between lines 20 s apart was credited 20 s (2026-12-04: short fragments got 3 to 5 times their speech,
    /// and the credited time ran past the meeting's length).
    static let wordsFactor = 1.5
    static let slackSeconds: TimeInterval = 1

    /// Speaking time per line: until the next line starts, but at most 1.5 × (plus 1 s) the time its words take and
    /// at most `lineCap`; by its words alone when the next line does not start later or there is none. The total is
    /// never more than the meeting lasts (the end of its latest line). Pure, so the self-test can check it.
    static func digest(_ markdown: String) -> Digest {
        var lines: [(speaker: String, time: TimeInterval, words: Int)] = []
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: true) {
            if let line = parseLine(raw) { lines.append(line) }
        }
        return credited(lines)
    }

    /// `digest` of lines already parsed: speaker, start in seconds, word count, in transcript order.
    static func credited(_ lines: [(speaker: String, time: TimeInterval, words: Int)]) -> Digest {
        var result = Digest()
        for (index, line) in lines.enumerated() {
            let spoken = min(Double(line.words) * secondsPerWord, lineCap)
            var seconds = spoken
            if index + 1 < lines.count {
                let gap = lines[index + 1].time - line.time
                seconds = min(gap > 0 ? gap : spoken, spoken * wordsFactor + slackSeconds, lineCap)
            }
            result.speaking[line.speaker, default: 0] += seconds
            result.duration = max(result.duration, line.time + spoken)
        }
        // Lines of two channels can overlap: the credited time is scaled down to the meeting's length.
        let total = result.speaking.values.reduce(0, +)
        if total > result.duration, total > 0 {
            let scale = result.duration / total
            result.speaking = result.speaking.mapValues { $0 * scale }
        }
        return result
    }

    /// Share of the speech per speaker (0…1) for transcript lines as the meeting view holds them: speaker, clock
    /// ("mm:ss" or "h:mm:ss") and text. The same measure as the Overview (`credited`), so the two never disagree.
    static func speechShares(_ lines: [(speaker: String, clock: String, text: String)]) -> [String: Double] {
        let parsed = lines.map { line -> (speaker: String, time: TimeInterval, words: Int) in
            let parts = line.clock.split(separator: ":")
            let time = parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
                ? parts.reduce(0.0) { $0 * 60 + (Double($1) ?? 0) } : 0
            let words = line.text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).count
            return (line.speaker, time, words)
        }
        let speaking = credited(parsed).speaking
        let total = speaking.values.reduce(0, +)
        guard total > 0 else { return [:] }
        return speaking.mapValues { $0 / total }
    }

    /// One transcript line without a regex (hundreds of files are read): speaker, start in seconds, word count.
    static func parseLine(_ line: Substring) -> (speaker: String, time: TimeInterval, words: Int)? {
        guard line.hasPrefix("**") else { return nil }
        let afterOpen = line.index(line.startIndex, offsetBy: 2)
        guard let close = line.range(of: "** _", range: afterOpen..<line.endIndex),
              close.lowerBound > afterOpen else { return nil }
        let rest = line[close.upperBound...]
        guard let end = rest.range(of: "_:") else { return nil }
        let clock = rest[rest.startIndex..<end.lowerBound]
        let parts = clock.split(separator: ":")
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        let time = parts.reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
        let words = rest[end.upperBound...].split(whereSeparator: { $0 == " " || $0 == "\t" }).count
        return (String(line[afterOpen..<close.lowerBound]), time, words)
    }
}

/// Numbers of the Overview's meetings tab, all computed from the meetings saved on this Mac.
struct MeetingStats: Equatable {
    struct Person: Equatable {
        let name: String
        /// Meetings the person spoke in or was listed in.
        let meetings: Int
        /// Seconds the person spoke, over all meetings.
        let seconds: TimeInterval
    }

    struct Highlight: Equatable {
        let url: URL
        let title: String?
        let start: Date
        let duration: TimeInterval
    }

    /// The meeting name that repeats most often (a weekly call).
    struct Series: Equatable {
        let title: String
        let count: Int
        let averageSeconds: TimeInterval
        /// The newest meeting of the series, opened by the card.
        let latest: URL
    }

    struct Day: Equatable {
        let key: String
        let date: Date
        let count: Int
        let seconds: TimeInterval
    }

    var count = 0
    var totalSeconds: TimeInterval = 0
    var averageSeconds: TimeInterval = 0
    /// Meetings and recorded time in the last 7 days, and meetings in the 7 days before.
    var lastWeekCount = 0
    var lastWeekSeconds: TimeInterval = 0
    var previousWeekCount = 0
    /// Speech of the user ("Já") and of everyone, over all meetings.
    var mySeconds: TimeInterval = 0
    var speakingSeconds: TimeInterval = 0
    /// Most frequent people, at most `peopleLimit`, and how many distinct people there were in all.
    var people: [Person] = []
    var peopleCount = 0
    /// Meetings and recorded seconds per day, keyed yyyy-MM-dd.
    var dayCounts: [String: Int] = [:]
    var daySeconds: [String: TimeInterval] = [:]
    var busiestDay: Day?
    var longest: Highlight?
    var series: Series?

    /// Share of the user's speech in all speech, nil before any line was spoken.
    var myShare: Double? { speakingSeconds > 0 ? mySeconds / speakingSeconds : nil }

    /// Meetings, recorded time and days with a meeting on one weekday.
    struct Weekday: Equatable {
        var count = 0
        var seconds: TimeInterval = 0
        var days = 0
    }

    /// Totals per weekday (0 = Monday) over the days from `sinceKey` on: the days card passes its grid's first day,
    /// so both cards cover the same weeks. Built from the Gregorian day keys, so it follows their time zone and not
    /// the system calendar. Until 2026-12-04 the card counted meetings over all time: a 1-minute fragment weighed as
    /// much as a 90-minute call, and one day with 9 short recordings made its weekday the "most frequent".
    func weekdayTotals(since sinceKey: String = "", timeZone: TimeZone = .current) -> [Weekday] {
        var result = Array(repeating: Weekday(), count: 7)
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        let formatter = Self.dayKeyFormatter(timeZone: timeZone)
        for (key, count) in dayCounts where key >= sinceKey {
            guard let date = formatter.date(from: key) else { continue }
            let index = (gregorian.component(.weekday, from: date) + 5) % 7
            result[index].count += count
            result[index].seconds += daySeconds[key] ?? 0
            result[index].days += 1
        }
        return result
    }

    /// The weekday with the most recorded time; a tie goes to more meetings, then to the earlier weekday. Nil without
    /// meetings.
    static func busiestWeekday(_ totals: [Weekday]) -> Int? {
        guard let best = totals.indices.max(by: { a, b in
            (totals[a].seconds, totals[a].count, b) < (totals[b].seconds, totals[b].count, a)
        }), totals[best].count > 0 else { return nil }
        return best
    }

    static let peopleLimit = 6
    /// Shorter recordings are test starts (one line, a few seconds) and would pull the average down, so they
    /// are left out of every number.
    static let minimumSeconds: TimeInterval = 60

    /// Day with the most meetings (a tie goes to more recorded time, then to the earlier day), counting only
    /// days whose key is at least `sinceKey`. The days card passes its grid's first day, so it never names a
    /// day the calendar does not show.
    func busiestDay(since sinceKey: String = "", timeZone: TimeZone = .current) -> Day? {
        guard let busiest = dayCounts.filter({ $0.key >= sinceKey }).max(by: { a, b in
            (a.value, daySeconds[a.key] ?? 0, b.key) < (b.value, daySeconds[b.key] ?? 0, a.key)
        }), let date = Self.dayKeyFormatter(timeZone: timeZone).date(from: busiest.key) else { return nil }
        return Day(key: busiest.key, date: date, count: busiest.value, seconds: daySeconds[busiest.key] ?? 0)
    }

    /// yyyy-MM-dd in the Gregorian calendar whatever the system calendar is (Buddhist, Japanese), so the keys
    /// match the ones HeatCalendar draws its grid with.
    static func dayKeyFormatter(timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        formatter.calendar = gregorian
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    /// Labels that are not a person: the user, made-up labels (Osoba N, Host N, Ostatní) and the user's own
    /// name, which Teams lists among the participants.
    static func isPerson(_ name: String, owner: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespaces)
        return !clean.isEmpty && clean != "Já" && !SpeakerNaming.isGeneric(clean)
            && (owner.isEmpty || personKey(clean) != personKey(owner))
    }

    /// Same person whatever the case, diacritics or name order: Teams writes "Bílý Roman", the transcript
    /// "Roman Bilý". A parenthesised suffix ("(Guest)", "(External)") is dropped.
    static func personKey(_ name: String) -> String {
        var clean = name
        if let open = clean.firstIndex(of: "("), clean.hasSuffix(")") { clean = String(clean[..<open]) }
        return clean.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split(whereSeparator: { $0 == " " || $0 == "," })
            .sorted()
            .joined(separator: " ")
    }

    private static func displayName(_ name: String) -> String {
        guard let open = name.firstIndex(of: "("), name.hasSuffix(")") else { return name.trimmingCharacters(in: .whitespaces) }
        return String(name[..<open]).trimmingCharacters(in: .whitespaces)
    }

    static func compute(from records: [MeetingRecord], owner: String, now: Date = Date(),
                        calendar: Calendar = .current) -> MeetingStats {
        var stats = MeetingStats()
        let records = records.filter { $0.duration >= minimumSeconds }
        guard !records.isEmpty else { return stats }
        // `calendar` gives the time zone; day keys are always Gregorian.
        let keyFormatter = dayKeyFormatter(timeZone: calendar.timeZone)
        let weekAgo = now.addingTimeInterval(-7 * 86_400)
        let twoWeeksAgo = now.addingTimeInterval(-14 * 86_400)

        // People by key: meetings they were in, seconds they spoke, and the spelling to show.
        var personMeetings: [String: Int] = [:]
        var personSeconds: [String: TimeInterval] = [:]
        var personName: [String: String] = [:]
        // Series by folded name.
        var seriesItems: [String: [MeetingRecord]] = [:]

        for record in records {
            stats.count += 1
            stats.totalSeconds += record.duration
            if record.start >= weekAgo && record.start <= now {
                stats.lastWeekCount += 1
                stats.lastWeekSeconds += record.duration
            } else if record.start >= twoWeeksAgo && record.start < weekAgo {
                stats.previousWeekCount += 1
            }

            var inMeeting = Set<String>()
            for (speaker, seconds) in record.speaking {
                stats.speakingSeconds += seconds
                if speaker == "Já" || (!owner.isEmpty && personKey(speaker) == personKey(owner)) {
                    stats.mySeconds += seconds
                } else if isPerson(speaker, owner: owner) {
                    let key = personKey(speaker)
                    personSeconds[key, default: 0] += seconds
                    inMeeting.insert(key)
                    rememberName(displayName(speaker), for: key, in: &personName)
                }
            }
            for name in record.participants where isPerson(name, owner: owner) {
                let key = personKey(name)
                inMeeting.insert(key)
                rememberName(displayName(name), for: key, in: &personName)
            }
            for key in inMeeting { personMeetings[key, default: 0] += 1 }

            let key = keyFormatter.string(from: record.start)
            stats.dayCounts[key, default: 0] += 1
            stats.daySeconds[key, default: 0] += record.duration

            if stats.longest == nil || record.duration > stats.longest!.duration {
                stats.longest = Highlight(url: record.url, title: record.title, start: record.start, duration: record.duration)
            }
            if let title = record.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty, !MeetingTitles.isPlaceholderTitle(title) {
                seriesItems[title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil), default: []].append(record)
            }
        }

        stats.averageSeconds = stats.totalSeconds / Double(stats.count)
        stats.peopleCount = personMeetings.count
        stats.people = personMeetings
            .map { Person(name: personName[$0.key] ?? $0.key, meetings: $0.value, seconds: personSeconds[$0.key] ?? 0) }
            .sorted { ($0.meetings, $0.seconds, $1.name) > ($1.meetings, $1.seconds, $0.name) }
            .prefix(peopleLimit)
            .map { $0 }

        stats.busiestDay = stats.busiestDay(timeZone: calendar.timeZone)

        // A series needs at least two meetings of one name; the bigger one wins, then the one held last.
        let repeating = seriesItems.values.filter { $0.count >= 2 }
        if let best = repeating.max(by: { a, b in
            (a.count, a.map(\.start).max() ?? .distantPast) < (b.count, b.map(\.start).max() ?? .distantPast)
        }), let latest = best.max(by: { $0.start < $1.start }) {
            stats.series = Series(title: latest.title ?? "", count: best.count,
                                  averageSeconds: best.reduce(0) { $0 + $1.duration } / Double(best.count),
                                  latest: latest.url)
        }
        return stats
    }

    /// Keeps the spelling with diacritics when the same person was also written without them.
    private static func rememberName(_ name: String, for key: String, in names: inout [String: String]) {
        guard let current = names[key] else { names[key] = name; return }
        let plain = { (text: String) in text.folding(options: .diacriticInsensitive, locale: nil) == text }
        if plain(current) && !plain(name) { names[key] = name }
    }
}

/// Loads the meeting records off the main thread and keeps the computed statistics for the Overview.
/// A transcript is read again only when it or its participant list changed, so reopening the tab with
/// hundreds of meetings costs a file-attribute check per meeting.
@MainActor
final class MeetingStatsStore: ObservableObject {
    static let shared = MeetingStatsStore()

    @Published private(set) var stats: MeetingStats?

    struct Cached {
        let modified: Date
        let participantsModified: Date?
        let digest: MeetingRecord.Digest
        let participants: [String]
    }

    private var cache: [URL: Cached] = [:]
    /// Only the newest refresh may publish: an older one finishing late would show stale numbers.
    private var generation = 0

    func refresh(_ meetings: [AppModel.MeetingFile]) {
        generation += 1
        let current = generation
        let inputs = meetings.map { (url: $0.url, start: $0.date, title: $0.heading) }
        let cache = self.cache
        let owner = NSFullUserName()
        Task.detached(priority: .utility) {
            let loaded = Self.load(inputs, cache: cache)
            let stats = MeetingStats.compute(from: loaded.records, owner: owner)
            await MainActor.run {
                let store = MeetingStatsStore.shared
                guard current == store.generation else { return }
                store.cache = loaded.cache
                if store.stats != stats { store.stats = stats }
            }
        }
    }

    nonisolated static func load(_ inputs: [(url: URL, start: Date, title: String?)],
                                 cache: [URL: Cached]) -> (records: [MeetingRecord], cache: [URL: Cached]) {
        var fresh: [URL: Cached] = [:]
        var records: [MeetingRecord] = []
        for input in inputs {
            // A URL keeps the resource values it read once, and the meeting list hands over the same URLs on
            // every refresh: without this a renamed speaker would leave the old date, and the old numbers.
            var transcriptURL = input.url
            transcriptURL.removeAllCachedResourceValues()
            let modified = (try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let participantsURL = TeamsParticipants.fileURL(for: input.url)
            let participantsModified = (try? participantsURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let entry: Cached
            if let old = cache[input.url], old.modified == modified, old.participantsModified == participantsModified {
                entry = old
            } else {
                let text = (try? String(contentsOf: input.url, encoding: .utf8)) ?? ""
                entry = Cached(modified: modified, participantsModified: participantsModified,
                               digest: MeetingRecord.digest(text),
                               participants: participantsModified == nil ? [] : TeamsParticipants.load(for: input.url))
            }
            fresh[input.url] = entry
            records.append(MeetingRecord(url: input.url, title: input.title, start: input.start,
                                         duration: max(entry.digest.duration, audioSeconds(for: input.url) ?? 0),
                                         speaking: entry.digest.speaking, participants: entry.participants))
        }
        return (records, fresh)
    }

    /// Length of the meeting's saved audio from its file size alone (16 kHz, 16-bit, stereo: 64 000 bytes a
    /// second after the 44-byte header), nil without audio. Read on every load rather than cached: it is one
    /// stat call, and a WAV rewritten later (a resumed recording) is then never stale.
    nonisolated static func audioSeconds(for transcript: URL) -> TimeInterval? {
        let audio = Notetaker.audioURL(for: transcript)
        guard let size = (try? audio.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 44 else { return nil }
        return Double(size - 44) / Double(AudioFile.sampleRate * 4)
    }
}
