import AppKit
import ApplicationServices
import Foundation

/// A rewrite of selected text by a language model ("Formálněji", "Zkrátit", "Přeložit do angličtiny").
/// Runs from the menu bar over the text selected in any app; the result replaces the selection.
struct Transform: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var instruction: String
}

enum Transforms {
    private static let defaultsKey = "transforms"

    static let defaults: [Transform] = [
        Transform(name: "Formálněji", instruction: "Přepiš text formálněji, zdvořile a věcně. Zachovej jazyk textu a jeho význam."),
        Transform(name: "Opravit gramatiku", instruction: "Oprav gramatiku, pravopis a interpunkci. Nic jiného neměň."),
        Transform(name: "Zkrátit", instruction: "Zkrať text zhruba na polovinu. Zachovej všechny důležité informace a jazyk textu."),
        Transform(name: "Do odrážek", instruction: "Převeď text na přehledné odrážky. Zachovej jazyk textu."),
        Transform(name: "Přeložit do angličtiny", instruction: "Přelož text do přirozené angličtiny."),
        Transform(name: "Přeložit do češtiny", instruction: "Přelož text do přirozené češtiny.")
    ]

    static var all: [Transform] {
        get {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey),
                  let list = try? JSONDecoder().decode([Transform].self, from: data) else { return defaults }
            return list
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: defaultsKey) }
        }
    }

    /// System prompt: the user's instruction plus the rules that keep the answer pasteable.
    static func systemPrompt(for transform: Transform) -> String {
        transform.instruction + " Odpověz jen výsledným textem, bez úvodu, bez vysvětlení a bez uvozovek."
    }

    /// Text selected in the focused app, read through Accessibility. Nil when nothing is selected
    /// or the app does not expose its selection.
    @MainActor
    static func selectedText() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5) // a busy app must not freeze Dictum
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        var selected: CFTypeRef?
        let element = focused as! AXUIElement // type checked above
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selected) == .success,
              let text = selected as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// Runs one transform over a text with the language model (Ollama, or Claude).
    static func run(_ transform: Transform, on text: String) async throws -> String {
        let answer = try await LanguageModel.send(system: systemPrompt(for: transform), user: text, maxTokens: 2_000)
        return answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
