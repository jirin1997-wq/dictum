import Darwin
import Foundation

/// How heavy Dictum is. Cheap counters of the heavy work (live transcription, live voice diarization, the refine
/// pass) and, once a minute, one "[výkon]" line in the diagnostics log: CPU of the process over the minute, memory,
/// threads, the Mac's thermal state, what runs, and how fast each stage was. Written while something heavy runs
/// (recording, refine, summary, dictation) and otherwise only when the CPU is above `idleLogCPU`, so an idle app logs nothing.
/// How to read the lines: docs/VYKON.md.
enum Perf {
    enum Stage { case live, refine }

    struct Counters: Equatable {
        /// Live transcription: seconds of audio, seconds the model took, pieces, pieces given up after the deadline.
        var liveAudio = 0.0
        var liveCompute = 0.0
        var liveUnits = 0
        var liveTimeouts = 0
        /// Ticks whose audio waited because a live call that missed its deadline still ran.
        var liveWaits = 0
        /// Live voice diarization (who is speaking): calls, their time, deadlines missed, calls skipped (back-off).
        var diarizeCalls = 0
        var diarizeSeconds = 0.0
        var diarizeTimeouts = 0
        var diarizeSkipped = 0
        /// Refine pass: seconds of audio transcribed, the model's time, pieces.
        var refineAudio = 0.0
        var refineCompute = 0.0
        var refineUnits = 0
        /// Refine pass: voice checks of single turns (`voice(of:)`, a whole diarizer call each) and their time.
        var voiceCalls = 0
        var voiceSeconds = 0.0
        /// Something heavy ran at some point of the interval (`noteBusy`), even if nothing runs at the tick.
        var busy = false
    }

    private static let lock = NSLock()
    private static var counters = Counters()

    static func transcribed(_ stage: Stage, audio: Double, compute: Double, timedOut: Bool) {
        lock.lock()
        defer { lock.unlock() }
        switch stage {
        case .live:
            counters.liveAudio += audio
            counters.liveCompute += compute
            counters.liveUnits += 1
            if timedOut { counters.liveTimeouts += 1 }
        case .refine:
            counters.refineAudio += audio
            counters.refineCompute += compute
            counters.refineUnits += 1
        }
        counters.busy = true
    }

    static func liveWaited() {
        lock.lock()
        defer { lock.unlock() }
        counters.liveWaits += 1
    }

    static func diarized(seconds: Double, timedOut: Bool) {
        lock.lock()
        defer { lock.unlock() }
        counters.diarizeCalls += 1
        counters.diarizeSeconds += seconds
        if timedOut { counters.diarizeTimeouts += 1 }
        counters.busy = true
    }

    static func voiceChecked(seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        counters.voiceCalls += 1
        counters.voiceSeconds += seconds
        counters.busy = true
    }

    /// Heavy work started or ended: the interval counts as busy, so a minute whose work ended before the tick is not
    /// logged as an idle app using CPU.
    static func noteBusy() {
        lock.lock()
        defer { lock.unlock() }
        counters.busy = true
    }

    static func diarizationSkipped() {
        lock.lock()
        defer { lock.unlock() }
        counters.diarizeSkipped += 1
    }

    /// The counters since the last call, and a fresh start.
    static func take() -> Counters {
        lock.lock()
        defer { lock.unlock() }
        let taken = counters
        counters = Counters()
        return taken
    }

    // MARK: - Process figures

    /// What runs right now, set by AppModel: `busy` when something heavy runs, `text` for the log line.
    nonisolated(unsafe) static var activity: () -> (busy: Bool, text: String) = { (false, "") }

    /// Without heavy work a line is written only from this CPU share (100 % = one core fully busy). Idle Dictum uses
    /// about 0.1 %; until 2026-12-09 the limit was 80 %, and a hidden HUD drawing at 7-13 % for hours never showed.
    static let idleLogCPU: Double = 5

    nonisolated(unsafe) private static var lastCPU: (wall: Date, cpu: Double)?

    /// User + system CPU time of the process so far, in seconds.
    static func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// Physical footprint (what Activity Monitor shows as Memory) in MB, -1 when unavailable.
    static func footprintMegabytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    /// Threads of the process, -1 when unavailable.
    static func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        // task_threads hands out a send right for every thread: released, or the rights of short-lived worker threads
        // pile up for the life of the app.
        for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[index]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    static func thermalText(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "normální"
        case .fair: return "zvýšená"
        case .serious: return "vysoká"
        case .critical: return "kritická"
        @unknown default: return "?"
        }
    }

    /// The "[výkon]" line. Pure, so the self-test can check it. `cpu`: percent of one core over the interval.
    /// `load`: memory pressure and Low Power Mode (`LoadGovernor.statusText`). `busyNow`: work runs at the tick; when
    /// it does not but `c.busy` says some ran earlier in the interval, the line says so.
    static func line(cpu: Double, interval: Double, resident: Int, footprint: Int, threads: Int, thermal: String,
                     load: String, activity: String, busyNow: Bool, counters c: Counters) -> String {
        var parts = [String(format: "CPU %.0f %% za %.0f s", cpu, interval),
                     "paměť \(resident) MB (footprint \(footprint) MB)",
                     "vlákna \(threads)",
                     "teplota \(thermal)"]
        if !load.isEmpty { parts.append(load) }
        if !activity.isEmpty { parts.append(activity) }
        if !busyNow, c.busy { parts.append("práce během intervalu=ano") }
        if c.liveUnits > 0 || c.liveWaits > 0 {
            parts.append(String(format: "živý přepis %.0f s zvuku za %.1f s (RTF %.2f, úseků %d, nedokončeno %d)",
                                c.liveAudio, c.liveCompute, c.liveAudio > 0 ? c.liveCompute / c.liveAudio : 0,
                                c.liveUnits, c.liveTimeouts) + (c.liveWaits > 0 ? " čekalo \(c.liveWaits)×" : ""))
        }
        if c.diarizeCalls > 0 || c.diarizeSkipped > 0 {
            parts.append(String(format: "diarizace %d× %.1f s (nedokončeno %d, vynecháno %d)",
                                c.diarizeCalls, c.diarizeSeconds, c.diarizeTimeouts, c.diarizeSkipped))
        }
        if c.refineUnits > 0 {
            parts.append(String(format: "zpřesnění %.0f s zvuku za %.1f s (RTF %.2f, úseků %d)",
                                c.refineAudio, c.refineCompute, c.refineAudio > 0 ? c.refineCompute / c.refineAudio : 0, c.refineUnits))
        }
        if c.voiceCalls > 0 {
            parts.append(String(format: "hlas úseků %d× %.1f s", c.voiceCalls, c.voiceSeconds))
        }
        return parts.joined(separator: " · ")
    }

    /// Once a minute (Diagnostics heartbeat): measures the last interval and writes the line when it is worth it.
    static func tick(now: Date = Date()) {
        let cpu = cpuSeconds()
        defer { lastCPU = (now, cpu) }
        guard let last = lastCPU else { _ = take(); return }
        let interval = now.timeIntervalSince(last.wall)
        guard interval > 1 else { return }
        let percent = 100 * (cpu - last.cpu) / interval
        let state = activity()
        let stages = take()
        guard state.busy || stages.busy || percent >= idleLogCPU else { return }
        Diagnostics.log("výkon", line(cpu: percent, interval: interval, resident: Diagnostics.residentMegabytes(),
                                      footprint: footprintMegabytes(), threads: threadCount(),
                                      thermal: thermalText(ProcessInfo.processInfo.thermalState),
                                      load: LoadGovernor.statusText(pressure: LoadGovernor.currentPressure(),
                                                                    lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled),
                                      activity: state.text, busyNow: state.busy, counters: stages))
    }
}
