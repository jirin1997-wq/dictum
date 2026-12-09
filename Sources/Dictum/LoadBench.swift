import AppKit
import Foundation
import SwiftUI

/// Measures the app's own load in pieces that need no recording and no UI of the real app (2026-12-09 load work).
/// Headless; prints `LOADBENCH <name> key=value …` lines and exits.
///
///     DICTUM_LOADBENCH=hud       Dictum   CPU of the process after the dictation HUD was shown and hidden again
///     DICTUM_LOADBENCH=calendar [DICTUM_LOADBENCH_DIR=<folder of .md>] Dictum
///                                         time the calendar refresh spends on the main thread (synthetic ICS, 447
///                                         events); with a folder also the applyCalendarTitles matching over its meetings
///     DICTUM_LOADBENCH=meetings DICTUM_LOADBENCH_DIR=<folder of .md> Dictum
///                                         time of the meeting list scan on the main thread (first and repeated)
///     DICTUM_LOADBENCH=parse DICTUM_LOADBENCH_FILE=<meeting.md> Dictum
///                                         time of one transcript parse
@MainActor
enum LoadBench {
    static func run(mode: String) async {
        let env = ProcessInfo.processInfo.environment
        switch mode {
        case "hud": await hud()
        case "calendar": await calendar()
        case "meetings": await meetings(folder: URL(fileURLWithPath: env["DICTUM_LOADBENCH_DIR"] ?? ""))
        case "parse": parse(file: URL(fileURLWithPath: env["DICTUM_LOADBENCH_FILE"] ?? ""))
        default: print("LOADBENCH unknown mode \(mode)")
        }
    }

    // MARK: - Main-thread gaps

    /// Longest time the main thread did not get to run a 5 ms timer while `work` ran (ms).
    final class GapMeter: @unchecked Sendable {
        private var last = DispatchTime.now().uptimeNanoseconds
        private(set) var longest: UInt64 = 0
        private var timer: Timer?
        func start() {
            last = DispatchTime.now().uptimeNanoseconds
            timer = Timer(timeInterval: 0.005, repeats: true) { [weak self] _ in
                guard let self else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                longest = max(longest, now - last)
                last = now
            }
            RunLoop.main.add(timer!, forMode: .common)
        }
        func stop() -> Double {
            let now = DispatchTime.now().uptimeNanoseconds
            longest = max(longest, now - last)
            timer?.invalidate()
            return Double(longest) / 1_000_000
        }
    }

    static func ms(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }

    // MARK: - HUD

    private static func hud() async {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let panels = FloatingPanels()
        // Fully transparent: the panel goes on screen (so its animation really runs) without anyone seeing it.
        panels.benchTransparent = true
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let quiet0 = Perf.cpuSeconds()
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        let before = (Perf.cpuSeconds() - quiet0) / 5 * 100
        panels.showHUD(onConfirm: {}, onCancel: {})
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let shown0 = Perf.cpuSeconds()
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        let shown = (Perf.cpuSeconds() - shown0) / 5 * 100
        panels.hideHUD()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let hidden0 = Perf.cpuSeconds()
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        let hidden = (Perf.cpuSeconds() - hidden0) / 10 * 100
        print(String(format: "LOADBENCH hud cpu_before_show=%.1f%% cpu_shown=%.1f%% cpu_after_hide=%.1f%%", before, shown, hidden))
    }

    // MARK: - Calendar

    /// A calendar like the user's Outlook ICS (447 events): weekly and daily series that started years ago, exceptions,
    /// moved occurrences, long Teams invitations, Windows time zone names. Deterministic.
    static func syntheticICS(events: Int = 447, now: Date = Date()) -> String {
        var seed: UInt64 = 42
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let utc = DateFormatter()
        utc.locale = Locale(identifier: "en_US_POSIX")
        utc.timeZone = TimeZone(identifier: "Europe/Prague")
        utc.dateFormat = "yyyyMMdd'T'HHmmss"
        let invite = String(repeating: "Microsoft Teams meeting\\nJoin on your computer\\, mobile app or room device\\n", count: 12)
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:Microsoft Exchange Server 2010"]
        var series: [(uid: String, start: Date)] = []
        for index in 0..<events {
            let kind = index % 10
            let daysBack = kind < 4 ? 200 + next(1_200) : next(400)
            var start = Calendar.current.date(byAdding: .day, value: -daysBack + next(30), to: now)!
            start = Calendar.current.date(bySettingHour: 8 + next(9), minute: [0, 15, 30, 45][next(4)], second: 0, of: start)!
            let uid = "040000008200E00074C5B7101A82E008000000\(index)"
            if kind == 9, let base = series.randomElement(using: &SeededRandom.shared) {
                // A moved occurrence of a series.
                let original = Calendar.current.date(byAdding: .day, value: 7 * (1 + next(50)), to: base.start)!
                lines += ["BEGIN:VEVENT", "UID:\(base.uid)",
                          "RECURRENCE-ID;TZID=Central Europe Standard Time:\(utc.string(from: original))",
                          "SUMMARY:Přesunuto \(index)",
                          "DTSTART;TZID=Central Europe Standard Time:\(utc.string(from: original.addingTimeInterval(3_600)))",
                          "DTEND;TZID=Central Europe Standard Time:\(utc.string(from: original.addingTimeInterval(5_400)))",
                          "END:VEVENT"]
                continue
            }
            lines += ["BEGIN:VEVENT", "UID:\(uid)", "SUMMARY:Schůzka \(index) – projekt \(next(40))",
                      "DTSTART;TZID=Central Europe Standard Time:\(utc.string(from: start))",
                      "DTEND;TZID=Central Europe Standard Time:\(utc.string(from: start.addingTimeInterval(Double(30 + next(4) * 15) * 60)))",
                      "LOCATION:Microsoft Teams Meeting",
                      "DESCRIPTION:\(invite)https://teams.microsoft.com/l/meetup-join/19%3ameeting_\(index)%40thread.v2/0?context=%7b%22Tid%22%7d\\n"]
            if kind < 4 {
                series.append((uid, start))
                switch kind {
                case 0: lines.append("RRULE:FREQ=WEEKLY;INTERVAL=1;BYDAY=MO,TU,WE,TH,FR;WKST=MO")
                case 1: lines.append("RRULE:FREQ=WEEKLY;INTERVAL=\(1 + next(2));BYDAY=\(["MO", "TU", "WE", "TH", "FR"][next(5)]);WKST=MO")
                case 2: lines.append("RRULE:FREQ=DAILY;INTERVAL=1")
                default: lines.append("RRULE:FREQ=MONTHLY;INTERVAL=1;BYDAY=\(1 + next(4))\(["MO", "TU", "WE", "TH", "FR"][next(5)])")
                }
                if next(3) == 0 {
                    let dates = (0..<5).map { _ in utc.string(from: Calendar.current.date(byAdding: .day, value: 7 * (1 + next(80)), to: start)!) }
                    lines.append("EXDATE;TZID=Central Europe Standard Time:" + dates.joined(separator: ","))
                }
            }
            lines.append("END:VEVENT")
        }
        lines.append("END:VCALENDAR")
        // Folded at 75 octets like Outlook writes it.
        return lines.flatMap { line -> [String] in
            var parts: [String] = []
            var rest = Substring(line)
            while rest.count > 74 {
                parts.append(String(rest.prefix(74)))
                rest = rest.dropFirst(74)
            }
            parts.append(String(rest))
            return parts.enumerated().map { item in item.offset == 0 ? item.element : " " + item.element }
        }.joined(separator: "\r\n")
    }

    struct SeededRandom: RandomNumberGenerator {
        nonisolated(unsafe) static var shared = SeededRandom()
        private var state: UInt64 = 7
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    private static func calendar() async {
        let text = syntheticICS()
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let tomorrow = cal.date(byAdding: .day, value: 1, to: today)!
        let oldest = cal.date(byAdding: .day, value: -61, to: today)!
        // What refreshCalendar does with the ICS: today's events, then applyCalendarTitles over the last 60 days.
        // Round 1 is cold (parse), later rounds find the parsed calendar in the cache, as the 10-minute refresh does
        // when the calendar did not change. Measured as the app runs it now: off the main thread.
        for round in 1...3 {
            let meter = GapMeter()
            meter.start()
            let began = DispatchTime.now().uptimeNanoseconds
            let todayEvents = await ICSCalendar.eventsInBackground(in: text, from: today, to: tomorrow)
            let windowEvents = await ICSCalendar.eventsInBackground(in: text, from: oldest, to: Date().addingTimeInterval(86_400))
            let wall = ms(since: began)
            try? await Task.sleep(nanoseconds: 20_000_000)
            let gap = meter.stop()
            print(String(format: "LOADBENCH calendar round=%d chars=%d today=%d window=%d wall_ms=%.1f main_max_gap_ms=%.1f",
                         round, text.count, todayEvents.count, windowEvents.count, wall, gap))
        }
        // The same work on the calling thread, for comparison with the old code (which ran it on the main thread).
        let began = DispatchTime.now().uptimeNanoseconds
        let count = ICSCalendar.events(in: text, from: today, to: tomorrow).count
            + ICSCalendar.events(in: text, from: oldest, to: Date().addingTimeInterval(86_400)).count
        print(String(format: "LOADBENCH calendar sync_cached_work_ms=%.1f events=%d", ms(since: began), count))
        if let folder = env("DICTUM_LOADBENCH_DIR") { await calendarTitles(text: text, folder: URL(fileURLWithPath: folder)) }
    }

    private static func env(_ name: String) -> String? { ProcessInfo.processInfo.environment[name] }

    /// What refreshCalendar still does on the main thread after the ICS is expanded: the dedupe of eventsInCalendar
    /// and the matching loop of applyCalendarTitles over the meetings of 60 days, read-only (nothing is renamed).
    /// `old_order` repeats the loop with the event filter as it was before 2026-12-09 (title status before time).
    private static func calendarTitles(text: String, folder: URL) async {
        let oldest = Calendar.current.date(byAdding: .day, value: -60, to: Date())!
        let urls = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "md" } ?? []
        var cache: [URL: AppModel.MeetingScan] = [:]
        let candidates = AppModel.meetingFiles(urls, cache: &cache).filter { $0.date >= oldest }
        guard let first = candidates.map(\.date).min() else { print("LOADBENCH calendar_titles no meetings"); return }
        let raw = await ICSCalendar.eventsInBackground(in: text, from: first.addingTimeInterval(-86_400), to: Date().addingTimeInterval(86_400))
        for order in ["new_order", "old_order"] {
            let meter = GapMeter()
            meter.start()
            let began = DispatchTime.now().uptimeNanoseconds
            var seen = Set<String>()
            let events = raw.filter { seen.insert(TranscriptCleanup.folded($0.title) + "|\(Int($0.start.timeIntervalSince1970 / 60))").inserted }
                .sorted { $0.start < $1.start }
            let dedupe = ms(since: began)
            var matched = 0
            for meeting in candidates {
                let origin = MeetingTitles.origin(of: meeting.url)
                let heading = AppModel.headingTitle(of: meeting.url)
                let teamsTitle = origin?.original ?? MeetingTitles.fileTitle(of: meeting.url)
                let event: CalendarEvent?
                if order == "new_order" {
                    event = MeetingTitles.calendarEvent(forRecordingAt: meeting.date, teamsTitle: teamsTitle, in: events)
                } else {
                    let running = events.filter { !MeetingTitles.isPlaceholderTitle($0.title)
                        && $0.start.addingTimeInterval(-600) <= meeting.date && meeting.date < $0.end }
                    event = MeetingTitles.calendarEvent(forRecordingAt: meeting.date, teamsTitle: teamsTitle, in: running)
                }
                if let event, TranscriptCleanup.folded(event.title) != TranscriptCleanup.folded(heading ?? "") { matched += 1 }
            }
            let total = ms(since: began)
            try? await Task.sleep(nanoseconds: 20_000_000)
            print(String(format: "LOADBENCH calendar_titles %@ meetings=%d events=%d matched=%d dedupe_ms=%.1f main_total_ms=%.1f main_max_gap_ms=%.1f",
                         order, candidates.count, events.count, matched, dedupe, total, meter.stop()))
        }
    }

    // MARK: - Meeting list

    private static func meetings(folder: URL) async {
        // The app's scan (AppModel.meetingFiles) with its cache: the first round reads every file, later rounds only
        // what changed. URLs are listed again each round, as refreshMeetings does.
        var cache: [URL: AppModel.MeetingScan] = [:]
        for round in 1...3 {
            let began = DispatchTime.now().uptimeNanoseconds
            let urls = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "md" } ?? []
            let found = AppModel.meetingFiles(urls, cache: &cache)
            print(String(format: "LOADBENCH meetings round=%d files=%d listed=%d main_ms=%.1f", round, urls.count, found.count, ms(since: began)))
        }
    }

    // MARK: - Transcript parse

    private static func parse(file: URL) {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { print("LOADBENCH parse no file"); return }
        var entries = 0
        let began = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<5 { entries = AppModel.parse(text).count }
        print(String(format: "LOADBENCH parse lines=%d entries=%d ms_per_parse=%.1f",
                     text.split(separator: "\n").count, entries, ms(since: began) / 5))
    }
}
