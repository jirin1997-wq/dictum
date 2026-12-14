import AppKit
import Darwin
import Foundation
import ObjCExceptions

/// Local diagnostics: one log file (Application Support/Dictum/diagnostics.log) with app events, a heartbeat,
/// main-thread stalls, uncaught exceptions, fatal signals and runs that did not end normally.
/// Nothing leaves the Mac. Settings → Data → Diagnostika shows the recent lines and copies a report.
enum Diagnostics {
    /// Written while the app runs and removed on a normal quit. Still there at the next start = the last run ended abnormally.
    private static let markerName = "running.marker"
    /// Log is moved to diagnostics.log.1 when it grows past this size.
    private static let maxBytes: UInt64 = 2_000_000

    /// Short state text for each heartbeat (recording, file, model). Set by AppModel.
    static var status: () -> String = { "" }
    /// Marker of the previous run when that run did not end normally, otherwise nil.
    private(set) static var previousRunNote: String?

    private static let queue = DispatchQueue(label: "dictum.diagnostics")
    private static let session = String(UUID().uuidString.prefix(8))
    /// Open log file, also used by the fatal-signal handler.
    private static var fileDescriptor: Int32 = -1
    /// Last main-thread tick, in `uptimeNanoseconds` (a clock that stands still while the Mac sleeps).
    nonisolated(unsafe) private static var lastMainTick = uptimeNanoseconds()
    /// Watchdog state, only touched on `queue`.
    nonisolated(unsafe) private static var stallWatch = StallWatch()
    private static var keepAlive: [Any] = []
    /// Bytes in the log file, so the size check for rotation needs no file system call per line. Only on `queue`.
    nonisolated(unsafe) private static var loggedBytes: UInt64 = 0

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// Application Support/Dictum. Not taken from Notetaker: Diagnostics also writes from background threads.
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dictum", isDirectory: true)
    }
    static var logURL: URL { folder.appendingPathComponent("diagnostics.log") }
    private static var markerURL: URL { folder.appendingPathComponent(markerName) }

    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    // MARK: - Start and stop

    /// Call once at launch, on the main thread.
    static func start() {
        if let old = try? String(contentsOf: markerURL, encoding: .utf8) {
            previousRunNote = old.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        openLogFile()
        // Every Objective-C exception, also those AppKit catches and discards: one of those preceded each
        // menu bar crash (Nov 2026), and without this the log did not show which call threw.
        DictumInstallExceptionLogger(50) { line in
            Diagnostics.log("výjimka", line)
        }
        let binaryDate = Bundle.main.executableURL.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
        log("start", "verze \(version) session=\(session) pid=\(getpid()) macOS \(ProcessInfo.processInfo.operatingSystemVersionString) binárka z \(binaryDate.map { stamp($0) } ?? "?")")
        log("start", "jazykový model: \(LanguageModel.provider.map { "\($0)" } ?? "žádný") (Ollama \(OllamaConnector.isInstalled ? OllamaConnector.model : "nenainstalovaná"), Apple: \(MeetingSummarizer.unavailableReason() ?? "dostupný"))")
        if let previousRunNote {
            log("start", "předchozí běh neskončil normálně: \(previousRunNote)")
        }
        writeMarker()
        installSignalHandlers()
        NSSetUncaughtExceptionHandler { exception in
            Diagnostics.log("výjimka", "\(exception.name.rawValue): \(exception.reason ?? "bez důvodu")")
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            Diagnostics.stop()
        }
        startTimers()
    }

    /// Normal quit: the marker goes, so the next start knows the run was clean.
    static func stop() {
        queue.sync { append("\(stamp(Date())) [konec] normální ukončení session=\(session)") }
        try? FileManager.default.removeItem(at: markerURL)
    }

    // MARK: - Writing

    static func log(_ category: String, _ text: String) {
        let line = "\(stamp(Date())) [\(category)] \(text)"
        queue.async { append(line) }
    }

    private static func stamp(_ date: Date) -> String {
        formatter.string(from: date)
    }

    private static func openLogFile() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        fileDescriptor = Darwin.open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        var info = stat()
        loggedBytes = fileDescriptor >= 0 && fstat(fileDescriptor, &info) == 0 ? UInt64(max(0, info.st_size)) : 0
    }

    private static func append(_ line: String) {
        rotateIfNeeded()
        guard fileDescriptor >= 0, let data = (line + "\n").data(using: .utf8) else { return }
        data.withUnsafeBytes { buffer in
            _ = Darwin.write(fileDescriptor, buffer.baseAddress, buffer.count)
        }
        loggedBytes += UInt64(data.count)
    }

    /// Rotation by the counted size (read from the file once when it is opened), not a stat of the file per line.
    private static func rotateIfNeeded() {
        guard loggedBytes > maxBytes else { return }
        if fileDescriptor >= 0 { Darwin.close(fileDescriptor) }
        let older = folder.appendingPathComponent("diagnostics.log.1")
        try? FileManager.default.removeItem(at: older)
        try? FileManager.default.moveItem(at: logURL, to: older)
        openLogFile()
    }

    private static func writeMarker() {
        let now = stamp(Date())
        let text = "session=\(session) pid=\(getpid()) začátek=\(now) naposledy živý=\(now)\n"
        try? text.write(to: markerURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Watching

    private static func startTimers() {
        // Main-thread tick, read by the watchdog below. Some tolerance lets macOS fold it into other wake-ups.
        let tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Diagnostics.lastMainTick = uptimeNanoseconds()
        }
        tick.tolerance = 0.25
        keepAlive.append(tick)
        // Heartbeat every minute: memory, app state. Also refreshes the marker's "alive" time.
        keepAlive.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Diagnostics.heartbeat()
        })
        // Watchdog on a background queue: reports when the main thread stops ticking.
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        watchdog.schedule(deadline: .now() + 2, repeating: 2)
        watchdog.setEventHandler { queue.async { Diagnostics.checkStall() } }
        watchdog.resume()
        keepAlive.append(watchdog)
    }

    private static func heartbeat() {
        writeMarker()
        // Resident memory alone hid the GPU leak of December 2026 (51 MB resident beside a 22 GB footprint): both.
        let load = LoadGovernor.statusText(pressure: LoadGovernor.currentPressure(), lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        log("tep", "paměť=\(residentMegabytes()) MB footprint=\(Perf.footprintMegabytes()) MB \(load) \(status())")
        // How heavy the app was over the last minute ("[výkon]", docs/VYKON.md).
        Perf.tick()
    }

    private static func checkStall() {
        switch stallWatch.check(now: uptimeNanoseconds(), lastTick: lastMainTick) {
        case .stalled(let seconds)?:
            log("zátah", "hlavní vlákno nereaguje \(seconds) s")
        case .recovered(let seconds)?:
            log("zátah", String(format: "hlavní vlákno zase reaguje po %.0f s", seconds))
        case .paused(let seconds, let mainThread)?:
            log("zátah", "celý proces stál \(seconds) s, hlavní vlákno bez odezvy \(mainThread) s (App Nap nebo nedostatek paměti)")
        case nil:
            break
        }
    }

    /// Nanoseconds since boot without the time the Mac slept (CLOCK_UPTIME_RAW). With the wall clock, every sleep and
    /// maintenance wake counted as a stall: 186 of 321 "nereaguje" lines from 2026-11-28 to 12-09 were sleeps
    /// (up to 38 031 s, one night).
    static func uptimeNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    /// Decides from two clocks whether the main thread is stuck. Pure, for the self-test.
    /// `lastTick`: the main thread's last tick. The watchdog itself runs every 2 s; when it comes much later than that,
    /// the whole process stood still (App Nap, heavy paging, a stopped process), not only the main thread. Such a pause
    /// is logged on its own line (with the main thread's silence then), because with swap nearly full it is exactly the
    /// freeze the user sees. It starts no new stall report (the wait counts from the moment the watchdog runs again),
    /// and it never ends one that is in progress: only a main-thread tick after the stall began does.
    struct StallWatch {
        static let stallNanos: UInt64 = 5_000_000_000
        /// A watchdog run this late after the previous one means the process itself was paused; logged.
        static let lateNanos: UInt64 = 6_000_000_000

        enum Event: Equatable {
            case stalled(seconds: Int)
            case recovered(seconds: Double)
            /// The whole process stood `seconds`; the main thread had not ticked for `mainThreadSeconds` by then.
            case paused(seconds: Int, mainThreadSeconds: Int)
        }

        private(set) var lastCheck: UInt64 = 0
        private(set) var resumedAt: UInt64 = 0
        private(set) var stalledSince: UInt64?

        mutating func check(now: UInt64, lastTick: UInt64) -> Event? {
            var pause: Event?
            if lastCheck != 0, now > lastCheck, now - lastCheck > Self.lateNanos {
                // Holds back only a new stall report: a stall already reported goes on until the main thread ticks.
                if stalledSince == nil { resumedAt = now }
                pause = .paused(seconds: Int((now - lastCheck) / 1_000_000_000),
                                mainThreadSeconds: Int((now > lastTick ? now - lastTick : 0) / 1_000_000_000))
            }
            lastCheck = now
            if let start = stalledSince {
                guard lastTick > start else { return pause }
                stalledSince = nil
                return .recovered(seconds: Double(lastTick - start) / 1_000_000_000)
            }
            let since = max(lastTick, resumedAt)
            let age = now > since ? now - since : 0
            if age > Self.stallNanos {
                stalledSince = since
                return .stalled(seconds: Int(age / 1_000_000_000))
            }
            return pause
        }
    }

    /// Resident memory of the process in MB, -1 when unavailable.
    static func residentMegabytes() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.resident_size / 1_048_576) : -1
    }

    // MARK: - Fatal signals

    private static func installSignalHandlers() {
        for signalNumber in [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGTERM] {
            _ = signal(signalNumber) { received in
                Diagnostics.recordFatal(received)
                _ = signal(received, SIG_DFL)
                _ = raise(received)
            }
        }
    }

    /// Best effort inside a signal handler: the process is already ending, so one write is attempted.
    private static func recordFatal(_ signalNumber: Int32) {
        guard fileDescriptor >= 0 else { return }
        let line = "\(stamp(Date())) [signál] přijat signál \(signalNumber) session=\(session)\n"
        line.withCString { pointer in
            _ = Darwin.write(fileDescriptor, pointer, strlen(pointer))
        }
    }

    // MARK: - Reading

    /// Last lines of the log. Pending writes are flushed first.
    static func recentLines(_ count: Int) -> [String] {
        queue.sync {}
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        return text.split(separator: "\n").suffix(count).map(String.init)
    }

    /// Crash reports of Dictum in ~/Library/Logs/DiagnosticReports, newest first.
    static func crashReports() -> [(name: String, date: Date)] {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items
            .filter { $0.lastPathComponent.hasPrefix("Dictum") && $0.pathExtension == "ips" }
            .map { url in
                (name: url.lastPathComponent,
                 date: (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.date > $1.date }
    }

    /// Text for "Zkopírovat report": version, previous run, crash reports and recent events.
    static func report(lines: Int = 200) -> String {
        var text = "Dictum \(version) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · session \(session)\n"
        if let previousRunNote {
            text += "Předchozí běh neskončil normálně: \(previousRunNote)\n"
        }
        text += "\nPádové reporty:\n"
        for report in crashReports().prefix(10) {
            text += "  \(report.name) · \(stamp(report.date))\n"
        }
        text += "\nPoslední události:\n"
        text += recentLines(lines).joined(separator: "\n") + "\n"
        return text
    }
}
