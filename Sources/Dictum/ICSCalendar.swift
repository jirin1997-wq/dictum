import Foundation

/// An Outlook calendar read from its published ICS link (Outlook on the web → Settings → Calendar → Shared calendars →
/// Publish a calendar → ICS). Needs no Azure app registration and no administrator: the link is the user's own
/// calendar, read only. The link carries a secret, so it is kept in the Keychain. The only request is a GET of that
/// link (to outlook.office365.com); the parsed events stay in memory.
/// The ICS link typed in Settings before it is connected (SwiftUI @State is not available in this build).
final class ICSLinkDraft: ObservableObject {
    static let shared = ICSLinkDraft()
    @Published var text = ""
}

enum ICSCalendar {
    static let keychainAccount = "outlook-ics-url"

    /// The link as known in memory (see `Keychain`): never waits for the Keychain, nil until the background read
    /// at launch has found it.
    static var cachedURL: URL? {
        Keychain.cached(account: keychainAccount).flatMap(normalizedURL)
    }

    static var isConnected: Bool { cachedURL != nil }

    /// The link, read from the Keychain off the main thread the first time.
    static func loadURL() async -> URL? {
        await Keychain.value(account: keychainAccount).flatMap(normalizedURL)
    }

    /// "webcal://…" → "https://…"; nil for anything that is not an http(s) link.
    static func normalizedURL(_ text: String) -> URL? {
        var clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.lowercased().hasPrefix("webcal://") { clean = "https://" + clean.dropFirst("webcal://".count) }
        guard let url = URL(string: clean), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host != nil else { return nil }
        return url
    }

    // MARK: - Fetch

    /// The last calendar text read, kept so older meetings can be matched without another request.
    @MainActor private static var cached: (text: String, fetched: Date)?

    /// Downloads the calendar (at most every 5 minutes unless `force`) and returns its text.
    @MainActor static func text(force: Bool = false) async throws -> String {
        guard let url = await loadURL() else { throw URLError(.badURL) }
        if !force, let cached, Date().timeIntervalSince(cached.fetched) < 300 { return cached.text }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("text/calendar", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("BEGIN:VCALENDAR") else {
            throw URLError(.cannotParseResponse, userInfo: [NSLocalizedDescriptionKey: L10n.t("Odkaz nevrací kalendář ICS.")])
        }
        cached = (text, Date())
        return text
    }

    @MainActor static func forget() {
        Keychain.delete(account: keychainAccount)
        cached = nil
    }

    @MainActor static var cachedText: String? { cached?.text }

    // MARK: - Parse

    struct Raw {
        var uid = ""
        var summary = ""
        var start: Date?
        var end: Date?
        var allDay = false
        var cancelled = false
        var rule: String?
        var exceptions: [Date] = []
        var recurrenceID: Date?
        var texts: [String] = []
    }

    /// The last calendar parsed, so the two lookups of every refresh (today, and the last 60 days for meeting names)
    /// parse the text once. Guarded by `parsedLock`: lookups run off the main thread.
    nonisolated(unsafe) private static var parsed: (text: String, raws: [Raw])?
    private static let parsedLock = NSLock()

    static func parsedCached(_ text: String) -> [Raw] {
        parsedLock.lock()
        if let parsed, parsed.text == text {
            defer { parsedLock.unlock() }
            return parsed.raws
        }
        parsedLock.unlock()
        let raws = parse(text)
        parsedLock.lock()
        parsed = (text, raws)
        parsedLock.unlock()
        return raws
    }

    /// `events(in:from:to:)` on a background thread. A refresh on the main thread every 10 minutes stopped the app
    /// for seconds once the Outlook calendar (447 events) was connected (2026-12-02 … 12-08, 25 stalls).
    static func eventsInBackground(in text: String, from: Date, to: Date) async -> [CalendarEvent] {
        await Task.detached(priority: .utility) { events(in: text, from: from, to: to) }.value
    }

    /// Timed events between `from` and `to` (recurring ones expanded), earliest first. All-day and cancelled events
    /// are left out. `skipAhead`: series skip the periods before `from` (see `expand`); false only for the self-test.
    static func events(in text: String, from: Date, to: Date, skipAhead: Bool = true) -> [CalendarEvent] {
        let raws = parsedCached(text)
        // Changed or cancelled single occurrences of a series, by series and original start.
        var overrides: [String: [Date: Raw]] = [:]
        for raw in raws where raw.recurrenceID != nil { overrides[raw.uid, default: [:]][raw.recurrenceID!] = raw }
        var result: [CalendarEvent] = []
        func add(_ raw: Raw, start: Date, length: TimeInterval) {
            let end = start.addingTimeInterval(length)
            guard !raw.allDay, !raw.cancelled, end > from, start < to else { return }
            let link = SystemCalendar.joinURL(in: raw.texts)
            result.append(CalendarEvent(id: "\(raw.uid)-\(Int(start.timeIntervalSince1970))", title: raw.summary,
                                        start: start, end: end, isOnline: link != nil, joinURL: link))
        }
        for raw in raws where raw.recurrenceID == nil {
            guard let start = raw.start else { continue }
            let length = max(0, (raw.end ?? start).timeIntervalSince(start))
            guard let rule = raw.rule else {
                add(raw, start: start, length: length)
                continue
            }
            let excluded = Set(raw.exceptions.map { Int($0.timeIntervalSince1970) })
            for occurrence in expand(rule: rule, start: start, until: to, from: skipAhead ? from : nil) where !excluded.contains(Int(occurrence.timeIntervalSince1970)) {
                if let changed = overrides[raw.uid]?[occurrence] {
                    if let changedStart = changed.start {
                        add(changed, start: changedStart, length: max(0, (changed.end ?? changedStart).timeIntervalSince(changedStart)))
                    }
                } else {
                    add(raw, start: occurrence, length: length)
                }
            }
        }
        // Overrides moved into the window from an occurrence outside it.
        for (uid, changes) in overrides {
            for (original, changed) in changes where !result.contains(where: { $0.id.hasPrefix(uid + "-") && changed.start == $0.start }) {
                guard let changedStart = changed.start, original < from || original >= to else { continue }
                add(changed, start: changedStart, length: max(0, (changed.end ?? changedStart).timeIntervalSince(changedStart)))
            }
        }
        return result.sorted { $0.start < $1.start }
    }

    /// The VEVENT blocks of a calendar.
    static func parse(_ text: String) -> [Raw] {
        var raws: [Raw] = []
        var current: Raw?
        for line in unfolded(text) {
            if line == "BEGIN:VEVENT" { current = Raw(); continue }
            if line == "END:VEVENT" {
                if let event = current { raws.append(event) }
                current = nil
                continue
            }
            guard current != nil, let colon = line.firstIndex(of: ":") else { continue }
            let head = String(line[..<colon])
            let value = String(line[line.index(after: colon)...])
            let parts = head.split(separator: ";").map(String.init)
            let name = parts.first?.uppercased() ?? ""
            var params: [String: String] = [:]
            for part in parts.dropFirst() {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2 { params[pair[0].uppercased()] = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            }
            switch name {
            case "UID": current?.uid = value
            case "SUMMARY": current?.summary = unescaped(value)
            case "DTSTART":
                current?.start = date(value, params: params)
                if params["VALUE"] == "DATE" || (value.count == 8 && !value.contains("T")) { current?.allDay = true }
            case "DTEND": current?.end = date(value, params: params)
            case "DURATION":
                if let start = current?.start, let seconds = duration(value) { current?.end = start.addingTimeInterval(seconds) }
            case "RRULE": current?.rule = value
            case "EXDATE": current?.exceptions += value.split(separator: ",").compactMap { date(String($0), params: params) }
            case "RECURRENCE-ID": current?.recurrenceID = date(value, params: params)
            case "STATUS": current?.cancelled = value.uppercased() == "CANCELLED"
            case "X-MICROSOFT-CDO-ALLDAYEVENT": if value.uppercased() == "TRUE" { current?.allDay = true }
            case "LOCATION", "DESCRIPTION", "URL", "X-MICROSOFT-SKYPETEAMSMEETINGURL": current?.texts.append(unescaped(value))
            default: break
            }
        }
        return raws
    }

    /// Lines with folded continuations (a line starting with a space or tab) joined back.
    static func unfolded(_ text: String) -> [String] {
        var lines: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if let first = raw.first, first == " " || first == "\t", !lines.isEmpty {
                lines[lines.count - 1] += raw.dropFirst()
            } else {
                lines.append(String(raw))
            }
        }
        return lines
    }

    static func unescaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\,", with: ",").replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// Outlook writes Windows time zone names; the common ones of Europe and the US mapped to IANA names.
    static let windowsZones: [String: String] = [
        "Central Europe Standard Time": "Europe/Prague", "Central European Standard Time": "Europe/Warsaw",
        "W. Europe Standard Time": "Europe/Berlin", "Romance Standard Time": "Europe/Paris",
        "GMT Standard Time": "Europe/London", "Greenwich Standard Time": "Atlantic/Reykjavik",
        "E. Europe Standard Time": "Europe/Bucharest", "FLE Standard Time": "Europe/Kiev", "GTB Standard Time": "Europe/Athens",
        "Russian Standard Time": "Europe/Moscow", "UTC": "UTC", "Coordinated Universal Time": "UTC",
        "Eastern Standard Time": "America/New_York", "Central Standard Time": "America/Chicago",
        "Mountain Standard Time": "America/Denver", "Pacific Standard Time": "America/Los_Angeles",
        "India Standard Time": "Asia/Kolkata", "China Standard Time": "Asia/Shanghai", "Tokyo Standard Time": "Asia/Tokyo"
    ]

    static func timeZone(_ id: String?) -> TimeZone {
        guard let id else { return .current }
        return TimeZone(identifier: id) ?? windowsZones[id].flatMap(TimeZone.init(identifier:)) ?? .current
    }

    /// "20261201T100000Z", "20261201T100000" (with TZID or floating) or "20261201".
    static func date(_ value: String, params: [String: String]) -> Date? {
        let clean = value.trimmingCharacters(in: .whitespaces)
        if clean.hasSuffix("Z") {
            return formatter("yyyyMMdd'T'HHmmss'Z'", TimeZone(identifier: "UTC") ?? .current).date(from: clean)
        } else if clean.count == 8 {
            return formatter("yyyyMMdd", timeZone(params["TZID"])).date(from: clean)
        }
        return formatter("yyyyMMdd'T'HHmmss", timeZone(params["TZID"])).date(from: clean)
    }

    /// One formatter per format and time zone: a new DateFormatter for every date of a 447-event calendar was a
    /// large part of its parse time. A configured DateFormatter is safe to use from several threads.
    nonisolated(unsafe) private static var formatters: [String: DateFormatter] = [:]
    private static let formattersLock = NSLock()

    private static func formatter(_ format: String, _ zone: TimeZone) -> DateFormatter {
        let key = format + "|" + zone.identifier
        formattersLock.lock()
        defer { formattersLock.unlock() }
        if let known = formatters[key] { return known }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = format
        formatters[key] = formatter
        return formatter
    }

    /// "PT1H30M" → 5400 s.
    static func duration(_ value: String) -> TimeInterval? {
        guard let match = value.firstMatch(of: #/^-?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$/#) else { return nil }
        let number = { (part: Substring?) in Double(part ?? "") ?? 0 }
        return number(match.1) * 604_800 + number(match.2) * 86_400 + number(match.3) * 3_600 + number(match.4) * 60 + number(match.5)
    }

    // MARK: - Recurrence

    /// Starts of a recurring event from `start` up to `until`: FREQ DAILY, WEEKLY, MONTHLY or YEARLY with INTERVAL,
    /// COUNT, UNTIL, BYDAY ("MO,WE", "1MO", "-1FR") and BYMONTHDAY, the forms Outlook writes. At most 3,000 starts.
    /// `from`: only starts from here on are wanted. A rule without COUNT then skips the periods before it instead of
    /// walking a series from its first start (years for an old weekly meeting, every refresh). Starts before `from`
    /// may still come back; the caller filters them. A rule with COUNT always counts from the first start.
    static func expand(rule: String, start: Date, until: Date, from: Date? = nil) -> [Date] {
        var parts: [String: String] = [:]
        for item in rule.split(separator: ";") {
            let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { parts[pair[0].uppercased()] = pair[1].uppercased() }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        let interval = max(1, Int(parts["INTERVAL"] ?? "1") ?? 1)
        let count = parts["COUNT"].flatMap(Int.init)
        let end = min(until, parts["UNTIL"].flatMap { date($0, params: [:]) }.map { $0.addingTimeInterval(1) } ?? until)
        let dayCodes = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]
        let byDay: [(ordinal: Int?, weekday: Int)] = (parts["BYDAY"] ?? "").split(separator: ",").compactMap { code in
            let text = String(code)
            guard let weekday = dayCodes[String(text.suffix(2))] else { return nil }
            return (Int(text.dropLast(2)), weekday)
        }
        let byMonthDay = (parts["BYMONTHDAY"] ?? "").split(separator: ",").compactMap { Int($0) }
        let time = calendar.dateComponents([.hour, .minute, .second], from: start)
        func at(_ day: Date) -> Date? {
            calendar.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0, of: day)
        }

        var result: [Date] = []
        var produced = 0
        func take(_ dates: [Date]) -> Bool {
            for date in dates.sorted() where date >= start {
                if let count, produced >= count { return false }
                if date >= end { return false }
                produced += 1
                result.append(date)
                if result.count >= 3_000 { return false }
            }
            return true
        }
        // Whole periods of the rule that lie before `from`, less two for safety (an occurrence that starts in the period
        // before and still runs at `from`).
        var skip = 0
        if count == nil, let from, from > start {
            let unit: Calendar.Component? = switch parts["FREQ"] {
            case "DAILY": .day
            case "WEEKLY": .weekOfYear
            case "MONTHLY": .month
            case "YEARLY": .year
            default: nil
            }
            let anchor: Date? = switch parts["FREQ"] {
            case "WEEKLY": calendar.dateInterval(of: .weekOfYear, for: start)?.start
            case "MONTHLY": calendar.dateInterval(of: .month, for: start)?.start
            default: start
            }
            if let unit, let anchor, let periods = calendar.dateComponents([unit], from: anchor, to: from).value(for: unit) {
                skip = max(0, periods / interval - 2)
            }
        }
        var step = skip
        loop: while step < skip + 5_000 {
            defer { step += 1 }
            switch parts["FREQ"] {
            case "DAILY":
                guard let day = calendar.date(byAdding: .day, value: step * interval, to: start) else { break loop }
                if !take([day]) { break loop }
            case "WEEKLY":
                guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: start)?.start,
                      let week = calendar.date(byAdding: .weekOfYear, value: step * interval, to: weekStart) else { break loop }
                let days = byDay.isEmpty ? [calendar.component(.weekday, from: start)] : byDay.map(\.weekday)
                let dates = days.compactMap { weekday -> Date? in
                    let offset = (weekday - calendar.firstWeekday + 7) % 7
                    return calendar.date(byAdding: .day, value: offset, to: week).flatMap(at)
                }
                if !take(dates) { break loop }
            case "MONTHLY":
                guard let monthStart = calendar.dateInterval(of: .month, for: start)?.start,
                      let month = calendar.date(byAdding: .month, value: step * interval, to: monthStart),
                      let days = calendar.range(of: .day, in: .month, for: month) else { break loop }
                var dates: [Date] = []
                if !byDay.isEmpty {
                    for rule in byDay {
                        let matching = days.compactMap { calendar.date(byAdding: .day, value: $0 - 1, to: month) }
                            .filter { calendar.component(.weekday, from: $0) == rule.weekday }
                        if let ordinal = rule.ordinal {
                            let index = ordinal > 0 ? ordinal - 1 : matching.count + ordinal
                            if matching.indices.contains(index) { dates.append(matching[index]) }
                        } else {
                            dates += matching
                        }
                    }
                } else {
                    let wanted = byMonthDay.isEmpty ? [calendar.component(.day, from: start)] : byMonthDay
                    for day in wanted {
                        let value = day > 0 ? day : days.count + day + 1
                        if days.contains(value), let date = calendar.date(byAdding: .day, value: value - 1, to: month) { dates.append(date) }
                    }
                }
                if !take(dates.compactMap(at)) { break loop }
            case "YEARLY":
                guard let year = calendar.date(byAdding: .year, value: step * interval, to: start) else { break loop }
                if !take([year]) { break loop }
            default:
                _ = take([start])
                break loop
            }
        }
        return result
    }
}
