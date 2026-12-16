import AppKit
import ApplicationServices
import CoreAudio

/// Detects an open Microsoft Teams meeting. Local only: reads Teams window titles and call controls
/// through Accessibility and asks CoreAudio whether Teams uses the microphone. Sends nothing anywhere.
///
/// New Teams (com.microsoft.teams2) names the call window like any popped-out chat ("NAME | Org | e-mail"),
/// so a title alone cannot tell them apart. A call is recognised by:
/// - strong signs, enough on their own: the mini call window "Meeting compact view | NAME", the
///   "Sharing control bar", or a Leave / hang-up button inside a Teams window;
/// - a weaker sign that must hold for two checks: right after "Meeting join | NAME" a window called NAME
///   is open and Teams is using the microphone.
enum TeamsDetector {
    static let bundleIDs = ["com.microsoft.teams2", "com.microsoft.teams"]
    private static var lastTitles: [String] = []
    private static var tracker = Tracker()
    /// Accessibility tree switched on for this Teams process (Chromium builds it only on request).
    private static var manualAXPid: pid_t = 0
    /// Windows recently walked without finding call controls (popped-out chats), by title.
    private static var noControlsAt: [String: Date] = [:]

    /// The windows judged to be the call at the last check. Speaker and participant scans read only these.
    /// A window with the meeting name but without call controls (the meeting chat popped out) is left out.
    private(set) static var callWindows: [AXUIElement] = []
    /// Screen frames of `callWindows` (top-left origin, points), so a screenshot finds the call window and not a
    /// popped-out chat with the same title (ScreenWatch).
    private(set) static var callFrames: [CGRect] = []
    /// Windows seen with call controls (a Leave button, the meeting toolbar) during the current call. Only these
    /// give `callFrames`: a popped-out meeting chat carries the same title but never shows the controls.
    private static var provenCallWindows: [AXUIElement] = []
    /// Name of the call confirmed at the last check (new Teams), so a heading with it is never taken for a person.
    static var currentMeeting: String? { tracker.current }

    /// Title parts that start a call or meeting window in classic Teams (English, Czech, German).
    /// Matched per "|"-separated part, so "Callum" does not match "call ".
    static let meetingPrefixes = ["meeting ", "call ", "schůzka", "hovor ", "besprechung ", "anruf "]

    // MARK: - Live check

    /// Returns the meeting name if the user is in a Teams call, otherwise nil.
    static func activeMeetingTitle(now: Date = Date()) -> String? {
        guard AXIsProcessTrusted() else {
            callFrames = []
            return nil
        }
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            bundleIDs.contains($0.bundleIdentifier ?? "")
        }) else {
            callWindows = []
            callFrames = []
            provenCallWindows = []
            tracker = Tracker()
            return nil
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.5)
        if manualAXPid != app.processIdentifier {
            manualAXPid = app.processIdentifier
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        var value: CFTypeRef?
        // Teams busy (no answer within 0.5 s): keep the last verdict instead of reporting the call gone.
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else {
            // Window frames are not known now: no screenshot of a window that may have moved or closed.
            callFrames = []
            return app.bundleIdentifier == "com.microsoft.teams2" ? tracker.current : nil
        }

        var titled: [(title: String, window: AXUIElement)] = []
        for window in windows {
            // The 0.5 s limit of the app element is not known to carry over to its windows; set it on each.
            AXUIElementSetMessagingTimeout(window, 0.5)
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef)
            titled.append(((titleRef as? String) ?? "", window))
        }
        let titles = titled.map(\.title)
        // Logged when the set of windows changes, so the rules can be tuned from real calls.
        if titles != lastTitles {
            lastTitles = titles
            Diagnostics.log("teams", "okna: " + titles.joined(separator: " ‖ "))
        }

        // Classic Teams: its call windows carry a meeting/call prefix.
        guard app.bundleIdentifier == "com.microsoft.teams2" else {
            let hit = titled.first { isMeetingTitle($0.title) }
            callWindows = hit.map { [$0.window] } ?? []
            // Classic Teams names its call windows "Meeting …"/"Call …": the title is the proof.
            callFrames = callWindows.compactMap(frame(of:))
            return hit.map { cleanTitle($0.title) }
        }

        let mic = TeamsAudio.isUsingMicrophone()
        let observed = titled.map { item -> Observed in
            let kind = classify(item.title)
            var scan = tracker.shouldScan(kind, micActive: mic)
            // A window found without call controls is not walked again for a minute, unless it carries the meeting name.
            if scan, case .plain(let name) = kind, name != tracker.armedName, name != tracker.current,
               let at = noControlsAt[item.title], now.timeIntervalSince(at) < 60 {
                scan = false
            }
            let found: Controls = scan ? controls(of: item.window) : .unknown
            if found == .none || found == .chat { noControlsAt[item.title] = now }
            return Observed(title: item.title, controls: found)
        }
        let before = tracker.current
        let name = tracker.update(observed, micActive: mic, now: now)
        callWindows = zip(titled, observed)
            .filter { tracker.callTitles.contains($0.0.title) && $0.1.controls != .chat }
            .map { $0.0.window }
        if name == nil {
            provenCallWindows = []
        } else {
            for (item, seen) in zip(titled, observed) where seen.controls == .inCall
                && !provenCallWindows.contains(where: { CFEqual($0, item.window) }) {
                provenCallWindows.append(item.window)
            }
        }
        callFrames = callWindows
            .filter { window in provenCallWindows.contains { CFEqual($0, window) } }
            .compactMap(frame(of:))
        if name != before {
            let detail = observed.map { "\(classify($0.title).logLabel)=\($0.controls)" }.joined(separator: ", ")
            Diagnostics.log("teams", "hovor: \(name ?? "žádný") mikrofon=\(mic.map { $0 ? "ano" : "ne" } ?? "?") [\(detail)]")
        }
        return name
    }

    /// Position and size of a window (accessibility, top-left origin), nil when it does not say.
    static func frame(of window: AXUIElement) -> CGRect? {
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    // MARK: - Window titles (pure)

    enum WindowKind: Equatable {
        /// "Meeting join | NAME | Org | e-mail": the pre-join screen, and the first seconds of the call.
        case join(String)
        /// "Meeting compact view | NAME | …": the mini call window. It exists only during a call.
        case compact(String)
        /// "Sharing control bar | …": the user shares the screen in a call.
        case sharingBar
        /// The main window showing one of its views: "Chat | …", "Calendar | …", "Search | Microsoft Teams".
        case mainView
        /// "NAME | Org | e-mail": the meeting window, and also every popped-out chat.
        case plain(String)
        /// Splash, empty and helper windows: "Microsoft Teams", "teams.microsoft.com/v2/", "".
        case ignored

        var logLabel: String {
            switch self {
            case .join: return "join"
            case .compact: return "compact"
            case .sharingBar: return "sdílení"
            case .mainView: return "hlavní"
            case .plain(let name): return "okno(\(name.prefix(30)))"
            case .ignored: return "-"
            }
        }
    }

    static let joinPrefixes = ["meeting join", "připojení ke schůzce", "besprechung beitreten"]
    static let compactPrefixes = ["meeting compact view", "kompaktní zobrazení schůzky", "kompaktansicht der besprechung"]
    static let sharingPrefixes = ["sharing control bar", "ovládací panel sdílení", "steuerleiste für die freigabe"]
    /// First title part of the main window's views (English, Czech, German). Also the settings window,
    /// where the microphone test runs.
    static let mainViews: Set<String> = [
        "chat", "calendar", "activity", "search", "teams", "calls", "files", "apps", "onedrive", "people",
        "communities", "copilot", "new message", "settings", "assignments", "approvals", "planner", "viva engage",
        "kalendář", "aktivita", "hledat", "hledání", "týmy", "hovory", "soubory", "aplikace", "lidé", "komunity",
        "nová zpráva", "nastavení",
        "kalender", "aktivität", "suche", "anrufe", "dateien", "neue nachricht", "einstellungen"
    ]

    /// Title parts without the account ("Org | name@org") and without "Microsoft Teams".
    static func titleParts(_ raw: String) -> [String] {
        var parts = raw
            .components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.lowercased() != "microsoft teams" }
        if let last = parts.last, last.contains("@") {
            parts.removeLast()
            // The organisation stands before the e-mail: "… | Acme Group | name@org".
            if parts.count >= 2 { parts.removeLast() }
        }
        return parts
    }

    static func classify(_ raw: String) -> WindowKind {
        let parts = titleParts(raw)
        guard let first = parts.first else { return .ignored }
        let head = first.lowercased()
        let rest = parts.dropFirst().joined(separator: " | ")
        if head.hasPrefix("teams.microsoft.") || head.hasPrefix("http") || head == "window" || head == "teams nrc" {
            return .ignored
        }
        if joinPrefixes.contains(head) { return rest.isEmpty ? .ignored : .join(rest) }
        if compactPrefixes.contains(head) { return rest.isEmpty ? .sharingBar : .compact(rest) }
        if sharingPrefixes.contains(head) { return .sharingBar }
        if mainViews.contains(head) { return .mainView }
        return .plain(parts.joined(separator: " | "))
    }

    /// Classic Teams: a title part starts with a meeting or call word.
    static func isMeetingTitle(_ raw: String) -> Bool {
        raw.components(separatedBy: "|").contains { part in
            let p = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return meetingPrefixes.contains { prefix in
                p == prefix.trimmingCharacters(in: .whitespaces) || p.hasPrefix(prefix)
            }
        }
    }

    /// "Meeting with Jan | Microsoft Teams" -> "Meeting with Jan"
    static func cleanTitle(_ raw: String) -> String {
        titleParts(raw).first ?? raw
    }

    // MARK: - Call controls (Accessibility)

    enum Controls: Equatable, CustomStringConvertible {
        /// No readable tree (not scanned, empty, or Teams did not answer).
        case unknown
        /// "Join now" is shown: the user is on the pre-join screen, not in the call.
        case preJoin
        /// A Leave / hang-up button or the meeting controls toolbar is shown.
        case inCall
        /// The tree was read and has no call controls, but nothing says it is a chat either (the meeting window
        /// before Teams draws its toolbar looks like this: 2026-11-19 13:31 tiles but no buttons). Not a veto.
        case none
        /// A chat window: the "Chat actions" toolbar or "Find in chat", and no Leave button (every popped-out chat,
        /// probed 2026-11-23). This one says "not the call".
        case chat

        var description: String {
            switch self {
            case .unknown: return "?"
            case .preJoin: return "předsíň"
            case .inCall: return "hovor"
            case .none: return "ne"
            case .chat: return "chat"
            }
        }
    }

    /// Accessibility text of the Leave button (English, Czech, German). Teams adds the shortcut: "Leave (⌘ ⇧ H)".
    static let leaveLabels = ["leave", "hang up", "end call", "opustit", "odejít", "zavěsit", "ukončit hovor", "verlassen", "auflegen"]
    /// Toolbar and group around the call buttons: seen in the compact view as "Meeting controls" and "Calling controls".
    static let callBarLabels = ["meeting controls", "calling controls", "ovládací prvky schůzky", "ovládací prvky hovoru",
                                "besprechungssteuerelemente", "anrufsteuerelemente"]
    static let joinNowLabels = ["join now", "připojit se", "připojit se hned", "jetzt teilnehmen"]
    /// Status text in the call window right after joining, before the call buttons are drawn.
    static let joinedMarkers = ["you have joined the meeting", "participants joined the call", "připojili jste se ke schůzce"]
    /// Labels only a chat window has (popped-out chats 2026-11-23; Czech and German are guesses).
    static let chatLabels = ["chat actions", "find in chat", "akce chatu", "najít v chatu", "chataktionen", "im chat suchen"]
    /// DOM id of the Leave button in the Teams web client.
    static let leaveIdentifiers: Set<String> = ["hangup-button", "hangup-btn"]

    /// True for a label that names the Leave button or the call toolbar.
    static func isCallControlLabel(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if callBarLabels.contains(lower) { return true }
        return leaveLabels.contains { lower == $0 || lower.hasPrefix($0 + " (") }
    }

    static func isJoinNowLabel(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return joinNowLabels.contains { lower == $0 || lower.hasPrefix($0 + " (") }
    }

    static func isJoinedText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return joinedMarkers.contains { lower.contains($0) }
    }

    /// Breadth-first over the window, at most `budget` elements. The call buttons sit near the top of the
    /// tree, chat messages deep down, so a chat window costs little.
    static func controls(of window: AXUIElement, budget: Int = 600) -> Controls {
        var queue: [AXUIElement] = [window]
        var index = 0
        var visited = 0
        var preJoin = false
        var joined = false
        var bar = false
        var chat = false
        let walk = AXLimits.Walk("ovládání hovoru")
        defer { walk.finish() }
        while index < queue.count, visited < budget, !walk.expired {
            let element = queue[index]
            index += 1
            visited += 1
            let role = text(element, kAXRoleAttribute) ?? ""
            if role == "AXButton" || role == "AXToolbar" || role == "AXGroup" || role == "AXMenuButton" || role == "AXPopUpButton" {
                if let id = text(element, "AXDOMIdentifier"), leaveIdentifiers.contains(id) { return .inCall }
                for attribute in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    guard let label = text(element, attribute) else { continue }
                    let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if callBarLabels.contains(lower) {
                        // The toolbar alone is not proof: the pre-join screen might carry one too ("Join now" wins).
                        bar = true
                    } else if role != "AXGroup", role != "AXToolbar", isCallControlLabel(label) {
                        return .inCall
                    }
                    if role == "AXButton", isJoinNowLabel(label) { preJoin = true }
                    if role == "AXButton" || role == "AXToolbar", chatLabels.contains(lower) { chat = true }
                }
            } else if role == "AXStaticText", let value = text(element, kAXValueAttribute), isJoinedText(value) {
                joined = true
            }
            queue.append(contentsOf: walk.children(of: element))
        }
        if preJoin { return .preJoin }
        if joined || bar { return .inCall }
        if chat { return .chat }
        // Parts of the window did not answer: no verdict, rather than "no call controls" (a chat window must never
        // arm the auto-start because its "Chat actions" sat in the part that was skipped).
        if walk.incomplete { return .unknown }
        return visited >= 30 ? .none : .unknown
    }

    private static func text(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    // MARK: - Decision (pure, tested in SelfTest)

    struct Observed: Equatable {
        let title: String
        let controls: Controls
    }

    struct Tracker {
        /// Meeting named by the last "Meeting join" / compact window, how many plain windows with that
        /// name were open then (old windows Teams keeps after a call), and when it was last confirmed.
        private(set) var armedName: String?
        private(set) var baseline = 0
        private(set) var armedAt: Date?
        /// Name of the confirmed call; nil when there is none.
        private(set) var current: String?
        /// Titles of the windows that are the confirmed call.
        private(set) var callTitles: Set<String> = []
        /// First check with a weak sign; the call is confirmed when the sign still holds a check later.
        private var weakSince: Date?
        /// First check without any sign while a call is confirmed; the call ends when that still holds a check later.
        private var missSince: Date?
        /// Last check that showed the join window of the armed meeting.
        private var joinSeenAt: Date?
        /// Plain windows per name at the last check (nil before the first check).
        private var lastPlain: [String: Int]?

        /// A weak sign must last this long (two checks 5 s apart).
        static let weakConfirm: TimeInterval = 4
        /// A join or compact window is remembered this long without a call.
        static let armLifetime: TimeInterval = 30 * 60
        /// With the microphone off (or Teams releasing it while muted), a meeting window counts only this soon after
        /// its join window: the join window turning into the meeting window is the moment the user clicked Join.
        static let joinFresh: TimeInterval = 120

        /// Which windows deserve an Accessibility scan this check. Join and compact windows always;
        /// plain windows only while Teams uses the microphone, or when they carry the remembered or current
        /// meeting name. Chat windows are not walked every 5 s for nothing.
        func shouldScan(_ kind: WindowKind, micActive: Bool?) -> Bool {
            switch kind {
            case .join, .compact: return true
            case .plain(let name):
                if name == armedName || name == current { return true }
                // Looking for the call among all windows only until it is found.
                return micActive == true && current == nil
            case .sharingBar, .mainView, .ignored: return false
            }
        }

        mutating func update(_ windows: [Observed], micActive: Bool?, now: Date) -> String? {
            let kinds = windows.map { (window: $0, kind: TeamsDetector.classify($0.title)) }
            func plainCount(_ name: String) -> Int { kinds.filter { $0.kind == .plain(name) }.count }

            // 1. Remember the meeting named by a join or compact window.
            for item in kinds {
                switch item.kind {
                case .join(let name), .compact(let name):
                    if armedName != name {
                        armedName = name
                        // Windows with this name that are already open are leftovers, not the call.
                        baseline = plainCount(name)
                        joinSeenAt = nil
                    }
                    armedAt = now
                    if case .join = item.kind { joinSeenAt = now }
                default:
                    break
                }
            }
            // A join window can come and go between two checks (2026-11-20: Join clicked within 5 s, only the meeting
            // window was ever seen). With Teams on the microphone, a window that has just appeared is remembered too;
            // the Accessibility check below still has to find no chat in it.
            var plainNow: [String: Int] = [:]
            for item in kinds { if case .plain(let name) = item.kind { plainNow[name, default: 0] += 1 } }
            if current == nil, armedName == nil, micActive == true, let before = lastPlain {
                // Several windows can appear at once (Teams restoring its windows after sleep): only one counts, and only
                // when its tree was read and is no chat. A window with an empty tree (an old meeting window) never arms.
                let fresh = plainNow.keys.filter { name in
                    plainNow[name, default: 0] > before[name, default: 0]
                        && kinds.contains { $0.kind == .plain(name) && $0.window.controls == .none }
                        && !kinds.contains { $0.kind == .plain(name) && ($0.window.controls == .chat || $0.window.controls == .preJoin) }
                }
                if fresh.count == 1, let name = fresh.first {
                    armedName = name
                    baseline = before[name, default: 0]
                    armedAt = now
                }
            }
            lastPlain = plainNow
            if current == nil, let at = armedAt, now.timeIntervalSince(at) > Self.armLifetime {
                armedName = nil
                armedAt = nil
                baseline = 0
                joinSeenAt = nil
            }

            // 2. Strong signs.
            var strongName: String?
            var strongTitles: Set<String> = []
            var strong = false
            for item in kinds {
                switch item.kind {
                case .compact(let name):
                    strong = true; strongName = strongName ?? name; strongTitles.insert(item.window.title)
                case .sharingBar:
                    strong = true
                case .join(let name), .plain(let name):
                    if item.window.controls == .inCall {
                        strong = true; strongName = strongName ?? name; strongTitles.insert(item.window.title)
                    }
                default:
                    break
                }
            }

            // 3. Weak sign: a window with the remembered name, and Teams uses the microphone
            //    (or, when CoreAudio cannot tell, more such windows than before the join).
            var weak = false
            // Still on the pre-join screen ("Join now"): the microphone preview runs there, a leftover window
            // with the meeting name may be open, yet the user is not in the call.
            let onPreJoin = kinds.contains { item in
                if case .join(let name) = item.kind { return name == armedName && item.window.controls == .preJoin }
                return false
            }
            if !strong, !onPreJoin, let name = armedName {
                let named = kinds.filter { $0.kind == .plain(name) }
                let contradicted = !named.isEmpty && named.allSatisfy { $0.window.controls == .chat || $0.window.controls == .preJoin }
                let fresh = joinSeenAt.map { now.timeIntervalSince($0) <= Self.joinFresh } ?? false
                switch micActive {
                case true?: weak = !named.isEmpty && !contradicted
                case nil: weak = named.count > baseline && !contradicted
                // Only to start, right after the join window: holding a call needs the mic or a call control,
                // because Teams keeps the meeting window open after the call.
                case false?: weak = current == nil && fresh && named.count > baseline && !contradicted
                }
            }

            // 4. Decide.
            if strong {
                weakSince = nil
                missSince = nil
                current = current ?? strongName ?? armedName ?? "Schůzka v Teams"
            } else if weak {
                missSince = nil
                if current == nil {
                    if weakSince == nil { weakSince = now }
                    if let since = weakSince, now.timeIntervalSince(since) >= Self.weakConfirm {
                        current = armedName
                        weakSince = nil
                    }
                }
            } else if current != nil, now.timeIntervalSince(missSince ?? now) < Self.weakConfirm {
                // One check without a sign (Teams did not answer, a view switch): the call ends only on the next one.
                if missSince == nil { missSince = now }
                weakSince = nil
            } else {
                weakSince = nil
                missSince = nil
                if current != nil {
                    // Call over. Teams may keep a window with the meeting name open for days, so the name is
                    // forgotten: only a new join or compact window, or a Leave button, starts the next call.
                    armedName = nil
                    armedAt = nil
                    baseline = 0
                    joinSeenAt = nil
                }
                current = nil
            }
            if let name = current {
                armedAt = now
                if armedName == nil { armedName = name }
                callTitles = strongTitles.union(kinds.filter { $0.kind == .plain(name) }.map(\.window.title))
            } else {
                callTitles = []
            }
            return current
        }
    }
}

/// Whether Teams is capturing from a microphone, from the CoreAudio process objects (macOS 14+).
/// Teams keeps the input open while muted in a call, and also on the pre-join screen and in the device
/// test, so this is never used alone. Dictum's own capture belongs to another process and does not count.
enum TeamsAudio {
    static let bundlePrefix = "com.microsoft.teams"

    /// true / false, or nil when CoreAudio lists no processes (cannot tell).
    static func isUsingMicrophone() -> Bool? {
        let processes = processObjects()
        guard !processes.isEmpty else { return nil }
        return processes.contains { id in
            guard let bundle = bundleID(id), bundle.hasPrefix(bundlePrefix) else { return false }
            return uint32(id, kAudioProcessPropertyIsRunningInput) == 1
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func processObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func bundleID(_ id: AudioObjectID) -> String? {
        var addr = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

/// Accessibility calls into other apps run on the main thread, so each must give up quickly. The 0.5 s limit set on
/// an app element does not carry over to the elements read from it: without this, every child of a busy Teams or
/// browser window waited the system default of about 6 s, per attribute.
enum AXLimits {
    static let timeout: Float = 0.5
    /// Longest time one walk over a window may take on the main thread. Only for a Teams that answers slowly on many
    /// elements; how long a normal walk takes was never measured, so the limit is generous and a cut walk is logged.
    static let walkSeconds: Double = 3

    /// The children of `element`, each with the short limit set (a local call, no message to the app). Nil when the
    /// app did not answer in time. An element without children gives an empty list.
    static func children(of element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        if result == .cannotComplete { return nil }
        guard result == .success, let list = value as? [AXUIElement] else { return [] }
        for child in list { AXUIElementSetMessagingTimeout(child, timeout) }
        return list
    }

    /// One walk over a window. An element whose children do not come within `timeout` costs only its own subtree (as
    /// with the system's 6 s limit before), and the walk stops after `walkSeconds`. `incomplete` then says the result
    /// may miss parts of the window.
    final class Walk {
        let kind: String
        private let started = DispatchTime.now().uptimeNanoseconds
        private let deadline: UInt64
        private(set) var skipped = 0
        private(set) var outOfTime = false

        init(_ kind: String, seconds: Double = AXLimits.walkSeconds) {
            self.kind = kind
            deadline = started + UInt64(seconds * 1_000_000_000)
        }

        var incomplete: Bool { skipped > 0 || outOfTime }

        /// True once the walk has used its time; the caller visits no further element.
        var expired: Bool {
            if !outOfTime, DispatchTime.now().uptimeNanoseconds >= deadline { outOfTime = true }
            return outOfTime
        }

        /// The children of `element`; none when it did not answer in time (only this subtree is skipped).
        func children(of element: AXUIElement) -> [AXUIElement] {
            guard let list = AXLimits.children(of: element) else {
                skipped += 1
                return []
            }
            return list
        }

        /// Logs a cut walk, so how often Teams answers slowly can be measured: at once, then at most once a minute per
        /// kind of walk with the count since the last line.
        func finish() {
            guard incomplete else { return }
            let now = Date()
            var entry = Self.cuts[kind] ?? (logged: .distantPast, count: 0)
            entry.count += 1
            if now.timeIntervalSince(entry.logged) >= 60 {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
                Diagnostics.log("teams", String(format: "procházka %@ neúplná (%d× od minulého záznamu): %d prvků bez odpovědi do 0,5 s%@, %.1f s",
                                                kind, entry.count, skipped, outOfTime ? ", vyčerpán limit procházky" : "", elapsed))
                entry = (logged: now, count: 0)
            }
            Self.cuts[kind] = entry
        }

        /// Per kind of walk: when a cut walk was last logged, and cut walks since. Main thread only.
        nonisolated(unsafe) private static var cuts: [String: (logged: Date, count: Int)] = [:]
    }
}
