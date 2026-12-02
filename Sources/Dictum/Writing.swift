import AppKit
import ApplicationServices
import Foundation

// MARK: - Snippets

/// Spoken shortcut → longer text. Saying the cue ("můj podpis") pastes the text instead.
struct Snippet: Codable, Identifiable, Hashable {
    var id = UUID()
    var cue: String
    var text: String
}

enum Snippets {
    private static let defaultsKey = "snippets"

    static var all: [Snippet] {
        get {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey),
                  let list = try? JSONDecoder().decode([Snippet].self, from: data) else { return [] }
            return list
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: defaultsKey) }
        }
    }

    /// A dictation that is only the cue (any case, trailing punctuation ignored) becomes the snippet text.
    /// A cue inside a longer dictation is replaced where it stands as whole words.
    static func apply(_ text: String, snippets: [Snippet] = all) -> String {
        let spoken = normalized(text)
        for snippet in snippets where !snippet.cue.isEmpty && normalized(snippet.cue) == spoken {
            return snippet.text
        }
        var result = text
        for snippet in snippets where !snippet.cue.trimmingCharacters(in: .whitespaces).isEmpty {
            result = Corrections.replaceWholeWord(snippet.cue.trimmingCharacters(in: .whitespaces), with: snippet.text, in: result)
        }
        return result
    }

    static func normalized(_ text: String) -> String {
        text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .folding(options: .diacriticInsensitive, locale: nil)
    }
}

// MARK: - Style

/// How dictated text is written, per kind of app (as Flow's Style): formal, casual, very casual.
enum WritingStyle: String, CaseIterable, Identifiable {
    case formal, casual, veryCasual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .formal: L10n.t("Formální")
        case .casual: L10n.t("Běžný")
        case .veryCasual: L10n.t("Hodně neformální")
        }
    }

    var example: String {
        switch self {
        case .formal: L10n.t("Ahoj, máš zítra čas na oběd? Co třeba ve 12, jestli ti to vyhovuje.")
        case .casual: L10n.t("Ahoj, máš zítra čas na oběd? Co třeba ve 12, jestli ti to vyhovuje")
        case .veryCasual: L10n.t("ahoj, máš zítra čas na oběd? co třeba ve 12, jestli ti to vyhovuje")
        }
    }

    /// The groups Style is set for. AI prompts and documents follow "other".
    enum Group: String, CaseIterable, Identifiable {
        case personal, work, email, other
        var id: String { rawValue }
        var title: String {
            switch self {
            case .personal: L10n.t("Osobní zprávy")
            case .work: L10n.t("Pracovní zprávy")
            case .email: L10n.t("E-maily")
            case .other: L10n.t("Ostatní aplikace")
            }
        }
        var defaultsKey: String { "style.\(rawValue)" }
        var defaultStyle: WritingStyle {
            switch self {
            case .personal: .casual
            case .work, .email, .other: .formal
            }
        }

        static func of(app: String?) -> Group {
            switch InsightsView.AppKind.of(app ?? "") {
            case .personal: .personal
            case .work: .work
            case .email: .email
            case .ai, .documents, .browser, .other: .other
            }
        }
    }

    static func current(for group: Group) -> WritingStyle {
        UserDefaults.standard.string(forKey: group.defaultsKey).flatMap(WritingStyle.init(rawValue:)) ?? group.defaultStyle
    }

    /// Applies the style chosen for the app's group. Formal: capital letter and a full stop.
    /// Casual: capital letter, no full stop at the end. Very casual: small first letter, no full stop.
    static func apply(_ text: String, app: String?) -> String {
        apply(text, style: current(for: Group.of(app: app)))
    }

    static func apply(_ text: String, style: WritingStyle) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = out.first else { return text }
        switch style {
        case .formal:
            out = first.uppercased() + out.dropFirst()
            // A sentence cut off at a comma or semicolon ends with a full stop instead ("Ahoj Petře," → "Ahoj Petře.").
            if let last = out.last, ",;".contains(last) { out.removeLast() }
            if let last = out.last, !endsSentence(out, last) { out += "." }
        case .casual:
            out = first.uppercased() + out.dropFirst()
            out = droppingFinalStop(out)
        case .veryCasual:
            // Keep "I", acronyms and names that are all caps; lower only an ordinary capitalised first word.
            let word = out.prefix { $0.isLetter }
            if word.count > 1, word.dropFirst().allSatisfy({ $0.isLowercase }) {
                out = first.lowercased() + out.dropFirst()
            }
            out = droppingFinalStop(out)
        }
        return out
    }

    /// Abbreviations whose dot belongs to the word, so it is never removed.
    static let abbreviations: Set<String> = ["atd", "apod", "tzv", "tj", "např", "resp", "mj", "cca", "č", "s.r.o", "a.s", "etc", "vs", "e.g", "i.e"]

    /// The text already ends a sentence: . ! ? … :, or a closing quote/bracket after one of them.
    private static func endsSentence(_ text: String, _ last: Character) -> Bool {
        if ".!?…:".contains(last) { return true }
        if "\"“”'’)]»".contains(last) {
            let before = text.dropLast().last
            return before.map { ".!?…".contains($0) } ?? false
        }
        return false
    }

    /// Removes the final full stop unless it is an ellipsis or the dot of an abbreviation ("atd.", "s.r.o.").
    static func droppingFinalStop(_ text: String) -> String {
        guard text.hasSuffix("."), !text.hasSuffix("...") else { return text }
        let body = text.dropLast()
        let lastWord = body.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? ""
        let word = lastWord.lowercased().trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: ".")))
        if abbreviations.contains(word) || word.contains(".") { return text }
        return String(body)
    }
}

// MARK: - Where the dictation goes

/// The app a dictation goes into; for a browser also the site from the window title,
/// e.g. "Google Chrome · Gmail", so the overview and Style can tell e-mail from chat.
enum ActiveContext {
    static let browsers = ["chrome", "safari", "arc", "firefox", "edge", "brave", "opera", "vivaldi", "orion", "zen"]

    /// Known sites, matched in the window title (lower case) → name shown.
    static let sites: [(key: String, name: String)] = [
        ("gmail", "Gmail"), ("outlook", "Outlook"), ("chatgpt", "ChatGPT"), ("claude", "Claude"),
        ("gemini", "Gemini"), ("perplexity", "Perplexity"), ("slack", "Slack"), ("teams", "Teams"),
        ("notion", "Notion"), ("google docs", "Google Docs"), ("dokumenty google", "Google Docs"),
        ("whatsapp", "WhatsApp"), ("messenger", "Messenger"), ("linkedin", "LinkedIn"),
        ("jira", "Jira"), ("confluence", "Confluence")
    ]

    static func label(app: String?, windowTitle: String?) -> String? {
        guard let app else { return nil }
        let lower = app.lowercased()
        guard browsers.contains(where: { lower.contains($0) }), let title = windowTitle?.lowercased(),
              let site = sites.first(where: { title.contains($0.key) }) else { return app }
        return "\(app) · \(site.name)"
    }

    /// Frontmost app with the site of its focused window, read through Accessibility (no screen access).
    @MainActor
    static func current() -> String? {
        guard let running = NSWorkspace.shared.frontmostApplication else { return nil }
        let element = AXUIElementCreateApplication(running.processIdentifier)
        // A busy app must not freeze Dictum: give up after half a second (the default waits ~6 s).
        AXUIElementSetMessagingTimeout(element, 0.5)
        var window: CFTypeRef?
        var title: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &window) == .success,
           let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
            AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        }
        return label(app: running.localizedName, windowTitle: title as? String)
    }
}
