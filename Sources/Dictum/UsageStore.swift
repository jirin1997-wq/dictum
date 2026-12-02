import Foundation

/// Daily usage counters: dictations, words and meeting time.
/// Stored as JSON next to the transcripts. Never leaves the Mac.
@MainActor
final class UsageStore: ObservableObject {
    struct Day: Codable, Identifiable {
        let key: String // yyyy-MM-dd
        var dictations = 0
        var words = 0
        var meetingSeconds = 0
        /// Audio length of dictations, used for words per minute. Optional so old files still decode.
        var dictationSeconds: Double?
        /// Sum and count of the recognition confidence (0 to 100 %) of the day's dictations.
        var confidenceSum: Double?
        var confidenceCount: Int?

        var id: String { key }
    }

    @Published private(set) var days: [String: Day] = [:]
    /// Dictated words per app (frontmost app when the text was pasted).
    @Published private(set) var appWords: [String: Int] = UserDefaults.standard.dictionary(forKey: "appWords") as? [String: Int] ?? [:]

    private let fileURL: URL = Notetaker.outputDirectory()
        .deletingLastPathComponent()
        .appendingPathComponent("usage.json")

    private static let keyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    init() {
        load()
    }

    func addDictation(words: Int, seconds: Double, app: String? = nil, confidence: Double? = nil, at date: Date = Date()) {
        update(for: date) {
            $0.dictations += 1
            $0.words += words
            $0.dictationSeconds = ($0.dictationSeconds ?? 0) + seconds
            if let confidence {
                $0.confidenceSum = ($0.confidenceSum ?? 0) + confidence
                $0.confidenceCount = ($0.confidenceCount ?? 0) + 1
            }
        }
        if let app, !app.isEmpty, words > 0 {
            appWords[app, default: 0] += words
            UserDefaults.standard.set(appWords, forKey: "appWords")
        }
    }

    /// Top apps by dictated words. The rest is grouped as "Other".
    func topApps(limit: Int = 5) -> [(name: String, words: Int)] {
        let sorted = appWords.sorted { $0.value > $1.value }
        var result = sorted.prefix(limit).map { (name: $0.key, words: $0.value) }
        let rest = sorted.dropFirst(limit).reduce(0) { $0 + $1.value }
        if rest > 0 { result.append((name: L10n.t("Ostatní"), words: rest)) }
        return result
    }

    func addMeeting(seconds: Int, at date: Date = Date()) {
        update(for: date) {
            $0.meetingSeconds += seconds
        }
    }

    /// Last `count` days, oldest first. Days without activity are included as zeros.
    func lastDays(_ count: Int, endingAt date: Date = Date()) -> [Day] {
        let calendar = Calendar.current
        return (0..<count).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: date) else { return nil }
            let key = Self.keyFormatter.string(from: day)
            return days[key] ?? Day(key: key)
        }
    }

    var totalWords: Int { days.values.reduce(0) { $0 + $1.words } }
    var totalDictations: Int { days.values.reduce(0) { $0 + $1.dictations } }
    var totalMeetingSeconds: Int { days.values.reduce(0) { $0 + $1.meetingSeconds } }

    /// Average speaking speed over all dictations: words divided by audio minutes.
    /// nil until there is at least a few seconds of dictation.
    var wordsPerMinute: Int? {
        let seconds = days.values.reduce(0.0) { $0 + ($1.dictationSeconds ?? 0) }
        guard seconds >= 5 else { return nil }
        return Int((Double(totalWords) / (seconds / 60)).rounded())
    }

    /// Mean recognition confidence per day in percent, last `count` days; nil where nothing was dictated.
    func dailyConfidence(_ count: Int) -> [Double?] {
        lastDays(count).map { day in
            guard let sum = day.confidenceSum, let n = day.confidenceCount, n > 0 else { return nil }
            return sum / Double(n)
        }
    }

    /// Confidence over all days that have it: `now` is the mean of the latest seven such days,
    /// `change` the difference to the seven days before them. nil until there are at least three days.
    func confidenceChange() -> (now: Double, change: Double?)? {
        let scored = days.values
            .filter { ($0.confidenceCount ?? 0) > 0 }
            .sorted { $0.key < $1.key }
        guard scored.count >= 3 else { return nil }
        func mean(_ slice: ArraySlice<Day>) -> Double {
            let sum = slice.reduce(0.0) { $0 + ($1.confidenceSum ?? 0) }
            let n = slice.reduce(0) { $0 + ($1.confidenceCount ?? 0) }
            return n > 0 ? sum / Double(n) : 0
        }
        let latest = scored.suffix(7)
        let earlier = scored.dropLast(latest.count).suffix(7)
        let now = mean(latest[...])
        return (now: now, change: earlier.isEmpty ? nil : now - mean(earlier))
    }

    /// Days with any activity, counted back from today (or yesterday if today is still empty).
    var currentStreak: Int {
        let calendar = Calendar.current
        var day = Date()
        if (days[Self.keyFormatter.string(from: day)]?.dictations ?? 0) == 0,
           (days[Self.keyFormatter.string(from: day)]?.meetingSeconds ?? 0) == 0 {
            day = calendar.date(byAdding: .day, value: -1, to: day) ?? day
        }
        var streak = 0
        while let entry = days[Self.keyFormatter.string(from: day)],
              entry.dictations > 0 || entry.meetingSeconds > 0 {
            streak += 1
            day = calendar.date(byAdding: .day, value: -1, to: day) ?? day
        }
        return streak
    }

    /// Longest run of consecutive active days.
    var longestStreak: Int {
        let calendar = Calendar.current
        let active = days.values
            .filter { $0.dictations > 0 || $0.meetingSeconds > 0 }
            .compactMap { Self.keyFormatter.date(from: $0.key) }
            .sorted()
        var best = 0
        var run = 0
        var previous: Date?
        for date in active {
            if let previous, calendar.dateComponents([.day], from: previous, to: date).day == 1 {
                run += 1
            } else {
                run = 1
            }
            best = max(best, run)
            previous = date
        }
        return best
    }

    // MARK: - Persistence

    private func update(for date: Date, _ mutate: (inout Day) -> Void) {
        let key = Self.keyFormatter.string(from: date)
        var day = days[key] ?? Day(key: key)
        mutate(&day)
        days[key] = day
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: Day].self, from: data) else { return }
        days = decoded
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(days)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Dictum: uložení statistik selhalo: \(error.localizedDescription)")
        }
    }
}
