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
    /// Main thread counts as stalled after this many seconds without its tick.
    private static let stallSeconds: TimeInterval = 5

    /// Short state text for each heartbeat (recording, file, model). Set by AppModel.
    static var status: () -> String = { "" }
    /// Marker of the previous run when that run did not end normally, otherwise nil.
    private(set) static var previousRunNote: String?

    private static let queue = DispatchQueue(label: "dictum.diagnostics")
    private static let session = String(UUID().uuidString.prefix(8))
    /// Open log file, also used by the fatal-signal handler.
    private static var fileDescriptor: Int32 = -1
    private static var lastMainTick = Date()
    private static var stalled = false
    private static var keepAlive: [Any] = []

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
    }

    private static func append(_ line: String) {
        rotateIfNeeded()
        guard fileDescriptor >= 0, let data = (line + "\n").data(using: .utf8) else { return }
        data.withUnsafeBytes { buffer in
            _ = Darwin.write(fileDescriptor, buffer.baseAddress, buffer.count)
        }
    }

    private static func rotateIfNeeded() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value, size > maxBytes else { return }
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
        // Main-thread tick, read by the watchdog below.
        keepAlive.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Diagnostics.lastMainTick = Date()
        })
        // Heartbeat every minute: memory, app state. Also refreshes the marker's "alive" time.
        keepAlive.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Diagnostics.heartbeat()
        })
        // Watchdog on a background queue: reports when the main thread stops ticking.
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        watchdog.schedule(deadline: .now() + 2, repeating: 2)
        watchdog.setEventHandler { Diagnostics.checkStall() }
        watchdog.resume()
        keepAlive.append(watchdog)
    }

    private static func heartbeat() {
        writeMarker()
        log("tep", "paměť=\(residentMegabytes()) MB \(status())")
        // How heavy the app was over the last minute ("[výkon]", docs/VYKON.md).
        Perf.tick()
    }

    private static func checkStall() {
        let age = Date().timeIntervalSince(lastMainTick)
        if age > stallSeconds, !stalled {
            stalled = true
            log("zátah", "hlavní vlákno nereaguje \(Int(age)) s")
        } else if age <= stallSeconds, stalled {
            stalled = false
            log("zátah", "hlavní vlákno zase reaguje")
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
