import Darwin
import Foundation

/// When Dictum's own heavy work (refine pass, automatic summary) may start or should pause: memory pressure, the
/// Mac's temperature, Low Power Mode, and a call Dictum does not record. Work is only held or paused, never aborted,
/// and never for longer than the limits below, so a Mac that reports pressure for hours still gets its transcripts.
/// The decisions are pure, for the self-test; `current` reads the live state.
enum LoadGovernor {
    /// macOS memory pressure (kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical).
    enum Pressure: Int, Comparable {
        case normal = 1, warning = 2, critical = 4

        static func < (lhs: Pressure, rhs: Pressure) -> Bool { lhs.rawValue < rhs.rawValue }

        /// The sysctl value; anything unknown (0, a failed read) counts as normal.
        init(level: Int) {
            if level >= 4 {
                self = .critical
            } else if level >= 2 {
                self = .warning
            } else {
                self = .normal
            }
        }

        var label: String {
            switch self {
            case .normal: return "normální"
            case .warning: return "varování"
            case .critical: return "kritický"
            }
        }
    }

    struct State: Equatable {
        var pressure: Pressure = .normal
        var thermal: ProcessInfo.ThermalState = .nominal
        var lowPower = false
        /// A Teams or other call window is open and Dictum does not record it.
        var callActive = false
        /// How long memory pressure has read normal without a break. The default (no pressure seen) is calm.
        var calmFor: TimeInterval = .infinity
    }

    /// Longest wait before automatic work starts anyway, per item.
    static let maxStartWait: TimeInterval = 30 * 60
    /// How often held work is looked at again.
    static let recheckInterval: TimeInterval = 45
    /// Longest pause between the units of one refine pass, in total.
    static let maxRefinePause: TimeInterval = 30 * 60
    /// One pause step between refine units; the state is read again after each.
    static let pauseStep: TimeInterval = 15

    /// How long pressure must read normal before held automatic work starts. On a Mac with little free memory the
    /// level flips between warning and normal about once a minute (2026-12-11: warning 70 % of the day, 27 changes);
    /// a single normal reading released held work straight into the next warning.
    static let calmNeeded: TimeInterval = 120

    private static let highLock = NSLock()
    nonisolated(unsafe) private static var lastHigh: Date?

    /// The live memory pressure level. Every read of warning or worse is remembered for `calmFor`; the [tep] and
    /// [výkon] lines read it each minute and held work every `recheckInterval`, so the record is never far behind.
    static func currentPressure() -> Pressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        let pressure = Pressure(level: Int(level))
        if pressure >= .warning {
            highLock.lock()
            lastHigh = Date()
            highLock.unlock()
        }
        return pressure
    }

    /// When pressure last read warning or worse, nil if never since launch.
    static func lastHighPressure() -> Date? {
        highLock.lock()
        defer { highLock.unlock() }
        return lastHigh
    }

    /// How long pressure has been normal at `now`, given the live level and the last high reading. Pure.
    static func calmDuration(pressure: Pressure, lastHigh: Date?, now: Date) -> TimeInterval {
        if pressure >= .warning { return 0 }
        guard let lastHigh else { return .infinity }
        return max(0, now.timeIntervalSince(lastHigh))
    }

    /// The live state; `callActive` comes from AppModel.
    static func current(callActive: Bool = false) -> State {
        let pressure = currentPressure()
        return State(pressure: pressure, thermal: ProcessInfo.processInfo.thermalState,
                     lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, callActive: callActive,
                     calmFor: calmDuration(pressure: pressure, lastHigh: lastHighPressure(), now: Date()))
    }

    /// "tlak=… úspora=…" for the [tep] and [výkon] lines. Pure.
    static func statusText(pressure: Pressure, lowPower: Bool) -> String {
        "tlak=\(pressure.label) úspora=\(lowPower ? "ano" : "ne")"
    }

    /// Why automatic work must not start now, nil when it may. Pure.
    static func startHoldReason(_ state: State) -> String? {
        if state.pressure >= .warning { return "tlak na paměť \(state.pressure.label)" }
        if state.calmFor < calmNeeded { return "tlak na paměť se uklidňuje" }
        if state.callActive { return "běží hovor" }
        if state.lowPower { return "úsporný režim" }
        return nil
    }

    enum StartDecision: Equatable {
        case start
        /// Still held, for this reason.
        case hold(String)
        /// Held for `maxStartWait` already: runs anyway.
        case giveUp(String)
    }

    /// Whether held automatic work starts now. `waitingSince`: when this item first waited, nil if it did not. Pure.
    static func startDecision(_ state: State, waitingSince: Date?, now: Date) -> StartDecision {
        guard let reason = startHoldReason(state) else { return .start }
        if let since = waitingSince, now.timeIntervalSince(since) >= maxStartWait { return .giveUp(reason) }
        return .hold(reason)
    }

    /// Why a running refine pass should pause between two units, nil when it goes on. Pure.
    static func refinePauseReason(_ state: State) -> String? {
        if state.callActive { return "běží hovor" }
        if state.pressure >= .critical { return "tlak na paměť \(state.pressure.label)" }
        if state.thermal == .serious || state.thermal == .critical { return "teplota \(Perf.thermalText(state.thermal))" }
        return nil
    }

    /// The reason to pause for one more step, nil when the refine goes on: no reason, or `paused` reached the cap. Pure.
    static func refinePause(_ state: State, pausedSoFar paused: TimeInterval) -> String? {
        guard paused < maxRefinePause else { return nil }
        return refinePauseReason(state)
    }
}
