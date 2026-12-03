import AppKit
import SwiftUI
import Foundation

/// What a shortcut does.
enum ShortcutAction: String, Codable, CaseIterable, Identifiable {
    /// Hold to dictate, release to stop.
    case pushToTalk
    /// Press to start dictation hands-free, press again to stop it.
    case handsFree
    /// Press to send Return (Enter) in the app in front.
    case pressEnter

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pushToTalk: L10n.t("Diktovat (drž)")
        case .handsFree: L10n.t("Diktovat bez držení")
        case .pressEnter: L10n.t("Odeslat Enterem")
        }
    }

    var detail: String {
        switch self {
        case .pushToTalk: L10n.t("Drž klávesu a mluv. Pusť a text se vloží.")
        case .handsFree: L10n.t("Stiskni pro start, znovu pro konec. Vhodné pro delší text.")
        case .pressEnter: L10n.t("Vloží Enter do aplikace v popředí, třeba k odeslání zprávy.")
        }
    }
}

/// One key (or key combination) bound to an action. A modifier key can be used on its own; with `doubleTap`
/// it must be pressed twice quickly, which keeps it from firing while typing or using other shortcuts.
struct ShortcutBinding: Codable, Identifiable, Equatable {
    var id = UUID()
    var action: ShortcutAction
    var key: DictationKey
    var doubleTap = false
}

enum ShortcutStore {
    static let defaultsKey = "shortcutBindings"

    /// All bindings. The first run converts the old single dictation key (Settings → Diktování) into bindings.
    static func load() -> [ShortcutBinding] {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let list = try? JSONDecoder().decode([ShortcutBinding].self, from: data) {
            return list
        }
        let migrated = legacyBindings()
        save(migrated)
        return migrated
    }

    /// The list after recording `key` for `action`. Pure, so it can be tested.
    /// Dictation has one key: a new one replaces the old. Before, the old key kept working next to the new one.
    /// A lone modifier key is a double tap for hands-free and Enter (safe while typing); hold-to-talk is not.
    static func adding(_ key: DictationKey, for action: ShortcutAction, to list: [ShortcutBinding]) -> [ShortcutBinding] {
        var result = list
        if action == .pushToTalk { result.removeAll { $0.action == .pushToTalk } }
        // A chord (⌃⌥) does not fire while typing, so it needs no double tap.
        let doubleTap = key.isModifierOnly && !key.isChord && action != .pushToTalk
        result.append(ShortcutBinding(action: action, key: key, doubleTap: doubleTap))
        return result
    }

    static func save(_ list: [ShortcutBinding]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    /// Bindings of the old settings: the dictation key (right Shift, fn or a custom key) and ⌥ Space, which was always on.
    static func legacyBindings(trigger: String? = nil) -> [ShortcutBinding] {
        var result: [ShortcutBinding] = []
        switch trigger ?? UserDefaults.standard.string(forKey: "dictationTrigger") ?? "rightShift" {
        case "fn": result.append(ShortcutBinding(action: .pushToTalk, key: DictationKey(keyCode: 63, modifiers: 0, keyName: nil)))
        case "custom":
            if let key = DictationKey.load() { result.append(ShortcutBinding(action: .pushToTalk, key: key)) }
        default: result.append(ShortcutBinding(action: .pushToTalk, key: DictationKey(keyCode: 60, modifiers: 0, keyName: nil)))
        }
        result.append(ShortcutBinding(action: .pushToTalk,
                                      key: DictationKey(keyCode: 49, modifiers: NSEvent.ModifierFlags.option.rawValue, keyName: "Space")))
        return result
    }
}

/// Recognises a double tap of a modifier key: two presses within `window` seconds. Pure, so it can be tested.
struct TapDetector {
    static let window: TimeInterval = 0.4
    private var last: [UUID: TimeInterval] = [:]

    /// True on the second press of a quick pair; the pair is used up, so a third press starts a new pair.
    mutating func isDouble(_ id: UUID, now: TimeInterval) -> Bool {
        if let previous = last[id], now - previous <= Self.window {
            last[id] = nil
            return true
        }
        last[id] = now
        return false
    }
}

// MARK: - Settings

/// Shortcut list in Settings → Diktování. Shared, so the recorder and the list see one state.
@MainActor
final class ShortcutEditor: ObservableObject {
    static let shared = ShortcutEditor()

    /// Action waiting for a key press; nil when none is being recorded.
    @Published private(set) var recording: ShortcutAction?
    @Published private(set) var bindings: [ShortcutBinding] = ShortcutStore.load()

    func reload() {
        bindings = ShortcutStore.load()
    }

    func startRecording(_ action: ShortcutAction) {
        recording = action
        DictationKeyRecorder.shared.start { [weak self] key in
            guard let self else { return }
            ShortcutStore.save(ShortcutStore.adding(key, for: action, to: ShortcutStore.load()))
            self.recording = nil
            self.reload()
        }
    }

    func cancelRecording() {
        DictationKeyRecorder.shared.cancel()
        recording = nil
    }

    func update(_ binding: ShortcutBinding) {
        var list = ShortcutStore.load()
        guard let index = list.firstIndex(where: { $0.id == binding.id }) else { return }
        list[index] = binding
        ShortcutStore.save(list)
        reload()
    }

    func remove(_ id: UUID) {
        var list = ShortcutStore.load()
        list.removeAll { $0.id == id }
        ShortcutStore.save(list)
        reload()
    }
}

struct ShortcutsSettings: View {
    @ObservedObject private var editor = ShortcutEditor.shared
    @ObservedObject private var recorder = DictationKeyRecorder.shared

    var body: some View {
        ForEach(ShortcutAction.allCases) { action in
            VStack(alignment: .leading, spacing: 8) {
                Text(action.title)
                    .font(.fig(14, .semibold))
                Text(action.detail)
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                ForEach(editor.bindings.filter { $0.action == action }) { binding in
                    HStack(spacing: 12) {
                        Text(binding.key.label)
                            .font(.fig(14, .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                        if binding.key.isModifierOnly && action != .pushToTalk {
                            Toggle(L10n.t("Dvojklik"), isOn: Binding(
                                get: { binding.doubleTap },
                                set: { value in
                                    var changed = binding
                                    changed.doubleTap = value
                                    editor.update(changed)
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }
                        Spacer()
                        Button {
                            editor.remove(binding.id)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Smazat zkratku"))
                    }
                }
                if editor.recording == action {
                    HStack(spacing: 10) {
                        Text(L10n.t("Stiskni klávesu nebo kombinaci. Esc zruší."))
                            .font(.fig(12))
                            .foregroundStyle(.secondary)
                        Button(L10n.t("Zrušit")) { editor.cancelRecording() }
                            .controlSize(.small)
                    }
                    if !recorder.hint.isEmpty {
                        Text(recorder.hint)
                            .font(.fig(12))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    let replacing = action == .pushToTalk && editor.bindings.contains { $0.action == .pushToTalk }
                    Button(L10n.t(replacing ? "Změnit zkratku" : "Přidat zkratku")) { editor.startRecording(action) }
                        .controlSize(.small)
                        .disabled(recorder.isRecording)
                }
            }
            .padding(.vertical, 4)
        }
        // Only when a shortcut uses fn: the hint said "fn" to everybody, also to users of Right ⌥.
        if editor.bindings.contains(where: { $0.key.label.contains("fn") }) {
            Text(L10n.t("Klávesa fn funguje jen tehdy, když ji systém nepoužívá pro 🌐. Jinak v Nastavení → Klávesnice nastav „Stisknutí klávesy 🌐“ na „Nedělat nic“."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
    }
}
