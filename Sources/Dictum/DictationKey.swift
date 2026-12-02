import AppKit
import Carbon.HIToolbox
import Foundation

/// Dictation key chosen by the user: one modifier key held alone, or a key combination held.
/// Hold to dictate, release to stop, the same as the built-in keys.
struct DictationKey: Codable, Equatable {
    /// Virtual key code (`NSEvent.keyCode`) of the modifier key, or of the non-modifier key of a combination.
    var keyCode: Int
    /// Modifiers of a combination as `NSEvent.ModifierFlags.rawValue`. Zero for a modifier-only key.
    var modifiers: UInt
    /// Name of the non-modifier key of a combination ("D", "Space", "F5"). Nil for a modifier-only key.
    var keyName: String?

    static let defaultsKey = "dictationCustomKey"
    static let escapeKeyCode = 53
    static let combinationModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    private static let specialKeyNames: [Int: String] = [
        49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20"
    ]

    var isModifierOnly: Bool { keyName == nil }
    /// Two or more modifier keys held together, e.g. ⌃⌥ or fn⌃: `keyCode` is the last one pressed,
    /// `modifiers` holds the flags of the others. A single modifier key has `modifiers` 0.
    var isChord: Bool { keyName == nil && modifiers != 0 }

    /// True when every modifier of a modifier-only key (single or chord) is down in `flags`.
    /// Left and right keys count the same here, because the flags do not tell them apart.
    func modifiersHeld(in flags: NSEvent.ModifierFlags) -> Bool {
        guard keyName == nil, let own = Self.modifierFlag(forKeyCode: keyCode) else { return false }
        return flags.contains(own.union(NSEvent.ModifierFlags(rawValue: modifiers)))
    }

    // MARK: - Storage

    static func load() -> DictationKey? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(DictationKey.self, from: data)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }

    // MARK: - Building a key from an event

    /// Modifier flag set by a modifier key, nil for other keys. Caps Lock is refused: it toggles, so it cannot be held.
    static func modifierFlag(forKeyCode code: Int) -> NSEvent.ModifierFlags? {
        switch code {
        case 54, 55: return .command
        case 56, 60: return .shift
        case 58, 61: return .option
        case 59, 62: return .control
        case 63: return .function
        default: return nil
        }
    }

    /// A modifier key held alone. Nil when the key is not a usable modifier.
    static func modifierOnly(keyCode: Int) -> DictationKey? {
        guard modifierFlag(forKeyCode: keyCode) != nil else { return nil }
        return DictationKey(keyCode: keyCode, modifiers: 0, keyName: nil)
    }

    /// A non-modifier key with at least one of ⌃ ⌥ ⇧ ⌘ held, so ordinary typing is not taken over.
    /// Nil for Escape (it cancels recording), for keys without a name and for combinations without those modifiers.
    static func combination(keyCode: Int, flags: NSEvent.ModifierFlags, keyName: String?) -> DictationKey? {
        guard keyCode != escapeKeyCode, modifierFlag(forKeyCode: keyCode) == nil, let keyName else { return nil }
        let modifiers = flags.intersection(combinationModifiers)
        guard !modifiers.isEmpty else { return nil }
        return DictationKey(keyCode: keyCode, modifiers: modifiers.rawValue, keyName: keyName)
    }

    /// Display name of a key pressed on its own: a special key name, or the typed character in upper case.
    static func keyName(keyCode: Int, characters: String?) -> String? {
        if let named = specialKeyNames[keyCode] { return named }
        guard let characters, let first = characters.first,
              first.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        return String(first).uppercased()
    }

    // MARK: - Hotkey and labels

    /// Carbon modifier mask for `RegisterEventHotKey`.
    var carbonModifiers: UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        return result
    }

    /// Text for the settings row, e.g. "⌃⌥D" or "Pravý ⌥".
    var label: String {
        if let keyName {
            return Self.symbols(for: NSEvent.ModifierFlags(rawValue: modifiers)) + keyName
        }
        if isChord {
            let own = Self.modifierFlag(forKeyCode: keyCode) ?? []
            return Self.symbols(for: NSEvent.ModifierFlags(rawValue: modifiers).union(own))
        }
        return Self.modifierOnlyLabel(keyCode: keyCode)
    }

    static func symbols(for flags: NSEvent.ModifierFlags) -> String {
        var text = flags.contains(.function) ? "fn" : ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        return text
    }

    static func modifierOnlyLabel(keyCode: Int) -> String {
        let symbol: String
        switch keyCode {
        case 54, 55: symbol = "⌘"
        case 56, 60: symbol = "⇧"
        case 58, 61: symbol = "⌥"
        case 59, 62: symbol = "⌃"
        case 63: return "fn"
        default: return "?"
        }
        let right = [54, 60, 61, 62].contains(keyCode)
        return right ? "\(L10n.t("Pravý")) \(symbol)" : symbol
    }
}

/// Turns modifier presses and releases into a recorded key. Pure, so it can be tested.
/// The key is known when every held modifier is released: one modifier gives a single key ("Pravý ⌥"),
/// two or more give a chord ("⌃⌥", "fn⌃"). Before, only the last released modifier was kept.
struct ModifierChordTracker {
    private var held: Set<Int> = []
    /// Modifier keys pressed since all were up, in press order.
    private var pressed: [Int] = []

    mutating func reset() {
        held = []
        pressed = []
    }

    /// Returns the recorded key when the last held modifier goes up, otherwise nil.
    mutating func event(keyCode: Int, down: Bool) -> DictationKey? {
        guard DictationKey.modifierFlag(forKeyCode: keyCode) != nil else { return nil }
        if down {
            held.insert(keyCode)
            if !pressed.contains(keyCode) { pressed.append(keyCode) }
            return nil
        }
        held.remove(keyCode)
        guard held.isEmpty, let last = pressed.last else { return nil }
        let others = pressed.dropLast().reduce(NSEvent.ModifierFlags()) { flags, code in
            flags.union(DictationKey.modifierFlag(forKeyCode: code) ?? [])
        }
        // ⌥ left and ⌥ right together are still one flag: that is a single key, not a chord.
        let own = DictationKey.modifierFlag(forKeyCode: last) ?? []
        let extra = others.subtracting(own)
        pressed = []
        return DictationKey(keyCode: last, modifiers: extra.rawValue, keyName: nil)
    }
}

/// Records the user's dictation key. Shared, so the settings view and the key monitor see one state.
/// A modifier key is recorded when it is released alone; a combination when its main key is pressed.
@MainActor
final class DictationKeyRecorder: ObservableObject {
    static let shared = DictationKeyRecorder()

    @Published private(set) var isRecording = false
    @Published private(set) var hint = ""

    private var monitor: Any?
    /// Modifier keys held right now; decides between a single modifier, a chord and a combination.
    private var chord = ModifierChordTracker()
    /// Receives the recorded key instead of the single dictation key (used by the Shortcuts list).
    private var onRecorded: ((DictationKey) -> Void)?

    func start(onRecorded: ((DictationKey) -> Void)? = nil) {
        stop()
        self.onRecorded = onRecorded
        hint = ""
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
    }

    func cancel() {
        stop()
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        chord.reset()
        onRecorded = nil
        isRecording = false
    }

    /// Keeps the key: into the shortcut list when asked for one, otherwise as the single dictation key.
    private func finish(_ key: DictationKey) {
        let callback = onRecorded
        if callback == nil { key.save() }
        stop()
        callback?(key)
    }

    /// Returns true when the event is consumed and must not reach the rest of the app.
    private func handle(_ event: NSEvent) -> Bool {
        let code = Int(event.keyCode)
        switch event.type {
        case .keyDown:
            chord.reset()
            if code == DictationKey.escapeKeyCode {
                stop()
                return true
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let name = DictationKey.keyName(keyCode: code, characters: event.charactersIgnoringModifiers)
            if let key = DictationKey.combination(keyCode: code, flags: flags, keyName: name) {
                Diagnostics.log("zkratka", "nahrána kombinace \(key.label)")
                finish(key)
            } else {
                Diagnostics.log("zkratka", "odmítnuta kombinace klávesa=\(code) příznaky=\(flags.rawValue)")
                hint = L10n.t("Tuhle kombinaci nejde použít. Zkus klávesu s aspoň jedním z ⌃ ⌥ ⇧ ⌘, nebo jen modifikátory (třeba ⌃⌥ nebo fn⌃).")
            }
            return true
        case .flagsChanged:
            guard let flag = DictationKey.modifierFlag(forKeyCode: code) else { return false }
            if let key = chord.event(keyCode: code, down: event.modifierFlags.contains(flag)) {
                Diagnostics.log("zkratka", "nahrána klávesa \(key.label)")
                finish(key)
            }
            return true
        default:
            return false
        }
    }
}
