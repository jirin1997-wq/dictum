import Foundation

/// Checks of the load fixes of 2026-12-09: the stall watchdog's clocks, the Ollama context window, the calendar's
/// recurrence shortcut and parse cache, the cached meeting list, the Teams tile watch, the local Whisper model.
extension SelfTest {
    static func loadRules() {
        stallWatchRules()
        ollamaContextRules()
        recurrenceShortcut()
        meetingListCache()
        loadMiscRules()
    }

    private static func stallWatchRules() {
        let second: UInt64 = 1_000_000_000
        // The Mac slept for an hour: the uptime clock stood still, so the watchdog sees a normal 2 s step.
        var watch = Diagnostics.StallWatch()
        var events: [Diagnostics.StallWatch.Event?] = []
        events.append(watch.check(now: 100 * second, lastTick: 99 * second))
        events.append(watch.check(now: 102 * second, lastTick: 101 * second))
        check(events.allSatisfy { $0 == nil }, "watchdog: sleep does not count as a stall (clock without sleep)")

        // The main thread stops ticking for 7 s while the watchdog keeps running.
        watch = Diagnostics.StallWatch()
        _ = watch.check(now: 100 * second, lastTick: 100 * second)
        let quiet = [watch.check(now: 102 * second, lastTick: 100 * second), watch.check(now: 104 * second, lastTick: 100 * second)]
        let stalled = watch.check(now: 106 * second, lastTick: 100 * second)
        let still = watch.check(now: 108 * second, lastTick: 100 * second)
        let back = watch.check(now: 110 * second, lastTick: 109 * second)
        check(quiet.allSatisfy { $0 == nil } && stalled == .stalled(seconds: 6) && still == nil,
              "watchdog: a main thread silent for over 5 s is reported once")
        check(back == .recovered(seconds: 9), "watchdog: the recovery line says how long the main thread was stuck")

        // The whole process stood still for 40 s (App Nap, paging): the watchdog itself came late. No stall.
        watch = Diagnostics.StallWatch()
        _ = watch.check(now: 100 * second, lastTick: 100 * second)
        let paused = watch.check(now: 140 * second, lastTick: 100 * second)
        let after = watch.check(now: 142 * second, lastTick: 141 * second)
        check(paused == .paused(seconds: 40, mainThreadSeconds: 40) && after == nil,
              "watchdog: a paused process is logged as a pause, not a stall")
        // A short pause (8 s) is logged too (paging freezes of 6-30 s are what the user feels), and the stall clock
        // starts again when the watchdog runs.
        watch = Diagnostics.StallWatch()
        _ = watch.check(now: 100 * second, lastTick: 100 * second)
        let shortPause = watch.check(now: 108 * second, lastTick: 100 * second)
        let sinceResume = [watch.check(now: 110 * second, lastTick: 100 * second), watch.check(now: 112 * second, lastTick: 100 * second)]
        let lateStall = watch.check(now: 114 * second, lastTick: 100 * second)
        check(shortPause == .paused(seconds: 8, mainThreadSeconds: 8) && sinceResume.allSatisfy { $0 == nil }
              && lateStall == .stalled(seconds: 6),
              "watchdog: a pause of 8 s is logged, and a stuck main thread counts from the moment the process ran again")

        // A stall is in progress and one watchdog run comes late: the stall goes on (no "recovered after 0 s"),
        // and it ends only when the main thread ticks again, with its whole length.
        watch = Diagnostics.StallWatch()
        _ = watch.check(now: 100 * second, lastTick: 100 * second)
        _ = watch.check(now: 102 * second, lastTick: 100 * second)
        _ = watch.check(now: 104 * second, lastTick: 100 * second)
        let begun = watch.check(now: 106 * second, lastTick: 100 * second)
        let lateRun = watch.check(now: 114 * second, lastTick: 100 * second)
        let stillStuck = watch.check(now: 116 * second, lastTick: 100 * second)
        let ended = watch.check(now: 118 * second, lastTick: 117 * second)
        check(begun == .stalled(seconds: 6) && lateRun == .paused(seconds: 8, mainThreadSeconds: 14) && stillStuck == nil
              && ended == .recovered(seconds: 17),
              "watchdog: a late watchdog run during a stall keeps the stall open until the main thread ticks")
        check(Diagnostics.uptimeNanoseconds() > 0, "watchdog: the uptime clock is readable")
    }

    private static func ollamaContextRules() {
        typealias O = OllamaConnector
        // The name, a one-pass summary, its parts and the name from the summary share one window: a different window
        // makes Ollama load the model again (2026-12-09: 8k for the name, then 16k for the summary reloaded 3 GB).
        let nameWindow = O.contextWindow(characters: 3_000, maxTokens: 60)
        check(nameWindow == 16_384, "Ollama: a name request asks the same window as the summary after it (16k)")
        check(O.contextWindow(characters: 12_000 + 2_000, maxTokens: 1_200) == nameWindow, "Ollama: one summary part shares that window")
        check(O.contextWindow(characters: O.summarySinglePassLimit + 3_000, maxTokens: 3_000) == nameWindow,
              "Ollama: the longest one-pass summary shares that window")
        check(O.contextWindow(characters: O.chunkLimit + 3_000, maxTokens: 3_000) == 32_768,
              "Ollama: the longest question chunk keeps the full 32k")
        check(O.contextWindow(characters: 500_000, maxTokens: 3_000) == O.contextTokens, "Ollama: never more than the largest window")
        check(O.contextWindow(characters: 3_000, maxTokens: 60, loaded: 32_768) == 32_768,
              "Ollama: a model still loaded with a larger window keeps it (no reload for the name after a summary)")
        check(O.contextWindow(characters: 40_000, maxTokens: 3_000, loaded: 16_384) == 32_768,
              "Ollama: a smaller loaded window does not cut a long request")
        check(O.contextBands == O.contextBands.sorted() && O.contextBands.last == O.contextTokens,
              "Ollama: context windows ascend up to the largest")
        // Czech of real requests took 2.5-3 characters per token; the estimate must stay on the safe side.
        let czech = String(repeating: "Jirko, pošli mi prosím ten přehled kampaní do pátku. ", count: 400)
        check(Double(O.contextWindow(characters: czech.count, maxTokens: 3_000)) >= Double(czech.count) / 2.5 + 3_000,
              "Ollama: the window covers Czech at 2.5 characters per token plus the answer")
        check(O.keepAliveSeconds <= 120, "Ollama: the model is unloaded soon after the last request")
    }

    private static func recurrenceShortcut() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Prague")!
        func day(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
        }
        let start = day(2024, 1, 8, 10)
        let from = day(2026, 11, 20, 0)
        let to = day(2026, 12, 20, 0)
        let rules = ["FREQ=WEEKLY;INTERVAL=1;BYDAY=MO,TU,WE,TH,FR;WKST=MO", "FREQ=WEEKLY;INTERVAL=2;BYDAY=WE", "FREQ=DAILY;INTERVAL=1",
                     "FREQ=DAILY;INTERVAL=3", "FREQ=MONTHLY;BYDAY=2TU", "FREQ=MONTHLY;BYMONTHDAY=8", "FREQ=YEARLY",
                     "FREQ=WEEKLY;BYDAY=FR;UNTIL=20261205T000000Z"]
        var same = true
        var any = false
        for rule in rules {
            let full = ICSCalendar.expand(rule: rule, start: start, until: to).filter { $0 >= from }
            let quick = ICSCalendar.expand(rule: rule, start: start, until: to, from: from).filter { $0 >= from }
            if full != quick { same = false; print("  differs: \(rule) \(full.count) vs \(quick.count)") }
            any = any || !full.isEmpty
        }
        check(same && any, "calendar: skipping to the wanted window gives the same occurrences as walking the series")
        let counted = "FREQ=WEEKLY;BYDAY=MO;COUNT=3"
        check(ICSCalendar.expand(rule: counted, start: start, until: to, from: from).filter({ $0 >= from }).isEmpty
              && ICSCalendar.expand(rule: counted, start: start, until: to, from: from).count == 3
              && ICSCalendar.expand(rule: counted, start: start, until: to).count == 3,
              "calendar: a series with COUNT still counts from its first start")
        // An old daily series: walking from its start ran out of steps (5 000) before today.
        let old = day(2010, 3, 1, 8)
        check(!ICSCalendar.expand(rule: "FREQ=DAILY", start: old, until: to, from: from).filter { $0 >= from }.isEmpty,
              "calendar: a daily series from 2010 still shows this month")

        let big = LoadBench.syntheticICS(now: day(2026, 12, 9, 12))
        let windowStart = day(2026, 10, 9, 0)
        let windowEnd = day(2026, 12, 10, 12)
        let quickEvents = ICSCalendar.events(in: big, from: windowStart, to: windowEnd)
        let fullEvents = ICSCalendar.events(in: big, from: windowStart, to: windowEnd, skipAhead: false)
        check(quickEvents.map(\.id) == fullEvents.map(\.id) && quickEvents.count > 1_000,
              "calendar: a 447-event calendar gives the same 60 days of events with and without skipping ahead")
        let ics = LoadBench.syntheticICS(events: 60, now: day(2026, 12, 9, 12))
        let first = ICSCalendar.parsedCached(ics)
        let again = ICSCalendar.parsedCached(ics)
        check(first.count == ICSCalendar.parse(ics).count && first.map(\.uid) == again.map(\.uid) && !first.isEmpty,
              "calendar: the parse cache returns the same events")
        check(ICSCalendar.date("20261201T100000Z", params: [:]) == Date(timeIntervalSince1970: 1_796_119_200)
              && ICSCalendar.date("20261201T110000", params: ["TZID": "Central Europe Standard Time"]) == Date(timeIntervalSince1970: 1_796_119_200)
              && ICSCalendar.date("20261201", params: ["TZID": "UTC"]) == Date(timeIntervalSince1970: 1_796_083_200),
              "calendar: dates parse the same with shared formatters (UTC, Windows zone, all day)")
    }

    private static func meetingListCache() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-list-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("schuzka-2026-12-01_10-00.md")
        let b = folder.appendingPathComponent("schuzka-2026-12-02_11-30.md")
        let empty = folder.appendingPathComponent("schuzka-2026-12-03_09-00.md")
        try? "# Porada · 1. 12. 2026\n\n**Já** _00:01_: Dobrý den.\n".write(to: a, atomically: true, encoding: .utf8)
        try? "# Schůzka · 2. 12. 2026\n\n**Já** _00:01_: Ahoj.\n".write(to: b, atomically: true, encoding: .utf8)
        try? "# Schůzka · 3. 12. 2026\n".write(to: empty, atomically: true, encoding: .utf8)
        var cache: [URL: AppModel.MeetingScan] = [:]
        let first = AppModel.meetingFiles([a, b, empty], cache: &cache)
        check(first.map(\.url.lastPathComponent) == [b, a].map(\.lastPathComponent) && first.last?.heading == "Porada"
              && first.first?.heading == nil, "meeting list: newest first, a transcript without lines hidden, headings read")
        check(cache.count == 3, "meeting list: every file read once is remembered")
        // Renamed in place (as the app does): the new heading shows; a removed file leaves list and cache.
        try? "# Plánování kampaně · 2. 12. 2026\n\n**Já** _00:01_: Ahoj.\n".write(to: b, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: a)
        let second = AppModel.meetingFiles([b, empty], cache: &cache)
        check(second.map(\.heading) == ["Plánování kampaně"] && cache.count == 2,
              "meeting list: a changed file is read again, a removed one is forgotten")
        check(AppModel.startDate(of: b) == Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 11, minute: 30)),
              "meeting list: the start comes from the file name")
    }

    private static func loadMiscRules() {
        check(SpeakingWatch.stopsWatching(polls: 31, everSpeaking: false) && !SpeakingWatch.stopsWatching(polls: 30, everSpeaking: false)
              && !SpeakingWatch.stopsWatching(polls: 500, everSpeaking: true),
              "Teams tiles: the watch stops after a minute without a speaking status, and runs on once one was seen")
        check(TeamsParticipants.usable(["Petra Malá"], incomplete: true).isEmpty
              && TeamsParticipants.usable(["Petra Malá"], incomplete: false) == ["Petra Malá"]
              && TeamsParticipants.usable(["Petra Malá", "Jan Šebek"], incomplete: true).count == 2,
              "Teams participants: a lone name from a cut walk is not merged (no false 1:1 call), several names are")
        let spent = AXLimits.Walk("test", seconds: 0)
        check(spent.expired && spent.incomplete && !AXLimits.Walk("test").incomplete,
              "Teams walks: a walk out of time stops and counts as incomplete")
        check(Perf.idleLogCPU <= 10, "[výkon]: an idle app using more than a few % CPU shows in the log")

        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let model = base.appendingPathComponent("tiny", isDirectory: true)
        for part in ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc"] {
            try? FileManager.default.createDirectory(at: model.appendingPathComponent(part), withIntermediateDirectories: true)
        }
        let partial = Transcriber.localModelFolder("tiny", base: base)
        try? FileManager.default.createDirectory(at: model.appendingPathComponent("TextDecoder.mlmodelc"), withIntermediateDirectories: true)
        try? Data("{}".utf8).write(to: model.appendingPathComponent("config.json"))
        check(partial == nil && Transcriber.localModelFolder("tiny", base: base)?.lastPathComponent == "tiny",
              "Whisper: a complete local model loads without asking the network, a partial one is downloaded")

        // The transcript line pattern is compiled once and still reads three-digit minutes.
        let entries = AppModel.parse("# X\n\n**Já** _05:01_: Ahoj.\n**Host 1** _123:09_: Dobrý den.\nvolný text\n")
        check(entries.map(\.speaker) == ["Já", "Host 1"] && entries.last?.time == "123:09", "transcript lines parse with the shared pattern")
    }
}
