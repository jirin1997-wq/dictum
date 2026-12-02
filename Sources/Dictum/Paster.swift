import AppKit
import ApplicationServices

/// Puts text on the clipboard and sends Cmd+V to the frontmost app.
/// Needs Accessibility permission (System Settings > Privacy & Security > Accessibility).
enum Paster {
    /// Returns false when Accessibility is missing. The text then stays on the clipboard for a manual Cmd+V.
    @discardableResult
    static func paste(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }

        let pasteboard = NSPasteboard.general
        let previous = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        guard hasAccessibility(prompt: false) else { return false }

        let vKey: CGKeyCode = 9 // kVK_ANSI_V
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        // Restore clipboard after the paste has been handled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if let previous {
                pasteboard.clearContents()
                pasteboard.setString(previous, forType: .string)
            }
        }
        return true
    }

    /// Sends Return (Enter) to the app in front. Needs Accessibility, like the paste.
    static func pressReturn() {
        guard hasAccessibility(prompt: false) else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        let returnKey: CGKeyCode = 36 // kVK_Return
        CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: false)?.post(tap: .cghidEventTap)
    }

    static func hasAccessibility(prompt: Bool) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }
}
