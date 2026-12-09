import AppKit
import ApplicationServices

/// Names of the people in a Teams call, read from the call window through Accessibility.
/// Local only: Dictum keeps the strings that look like a person's name and nothing else from the window.
///
/// The names are suggestions for naming a voice ("Host 1" is Kristýna Marková). Teams does not expose
/// who is speaking at a given moment, so a voice is matched to a name by the user, once; after that
/// the saved voice profile recognises the person in later meetings.
enum TeamsParticipants {
    /// Words of the Teams interface. A label that contains one of them is not a person.
    /// Weekdays and months, in Czech and English. Accessibility text of the calendar ("Wednesday 18 Nov 10:30")
    /// reads as two capitalised words, so without this filter "Wednesday Nov" became a participant.
    static let dateWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "january", "february", "march", "april", "june", "july", "august", "september", "october", "november", "december",
        "pondělí", "úterý", "středa", "čtvrtek", "pátek", "sobota", "neděle",
        "leden", "únor", "březen", "duben", "květen", "červen", "červenec", "srpen", "září", "říjen", "listopad", "prosinec",
        "cet", "cest", "utc", "gmt"
    ]

    static let interfaceWords: Set<String> = [
        "chat", "people", "raise", "react", "view", "notes", "apps", "more", "camera", "mic", "share", "leave",
        "microsoft", "teams", "meeting", "call", "calls", "new", "message", "window", "search", "activity",
        // Screen-sharing picker and call states read as tiles ("Built-in Retina Display", "PowerPoint Live",
        // "Browse OneDrive", "On Hold"), seen in the participants of 2026-11-24 and 11-27.
        "built-in", "retina", "display", "powerpoint", "excel", "word", "live", "browse", "onedrive", "on", "hold",
        "desktop", "presentation", "present", "sharing", "system", "sound",
        "calendar", "files", "copilot", "settings", "help", "join", "mute", "unmute", "device", "devices",
        "speaker", "speakers", "audio", "video", "record", "recording", "start", "stop", "show", "hide", "open",
        "close", "pin", "spotlight", "hand", "lobby", "waiting", "take", "control", "participants", "invite",
        "options", "menu", "context", "available", "screen", "content", "gallery", "together", "mode", "focus",
        "captions", "transcript", "breakout", "rooms", "whiteboard", "reactions", "effects", "background",
        "schůzka", "hovor", "lidé", "poznámky", "aplikace", "další", "kamera", "mikrofon", "sdílet", "opustit",
        "zobrazit", "nastavení", "nápověda", "připojit", "ztlumit", "zprávy", "kalendář", "aktivita", "soubory",
        // The person card Teams opens on a name: "Profile Card" became a speaker of a whole meeting (2026-11-25).
        "profile", "card", "profil", "karta"
    ]

    /// Names of the other participants of the open call, in the order they are found. Empty when there
    /// is no call window, no Accessibility permission, or Teams exposes nothing.
    /// `calendarSubjects`: subjects of the calendar events running now, so a scheduled meeting named like a person is
    /// still taken for the meeting heading.
    static func names(excluding me: String? = NSFullUserName(), calendarSubjects: [String] = []) -> [String] {
        // The windows TeamsDetector judged to be the call at its last check (5 s): in new Teams the compact view and
        // the meeting's own window "NAME | Org | e-mail" (full gallery), in classic Teams the window with a meeting prefix.
        guard AXIsProcessTrusted() else { return [] }
        let meeting = TeamsDetector.currentMeeting
        var found: [String] = []
        var seen: Set<String> = []
        var incomplete = false
        for window in TeamsDetector.callWindows {
            var budget = 4_000
            let walk = AXLimits.Walk("účastníků")
            collect(window, depth: 0, budget: &budget, walk: walk, found: &found, seen: &seen)
            walk.finish()
            incomplete = incomplete || walk.incomplete
        }
        // A heading with the meeting name ("FoD Teasery") reads like a name; it is not a person. A 1:1 call is named
        // after the other person, who stays (TeamsCall.personTitle).
        return usable(TeamsCall.filterNames(found, me: me, meeting: meeting, calendarSubjects: calendarSubjects), incomplete: incomplete)
    }

    /// The names of one scan that may be merged into the meeting's participants. One name from a walk that skipped
    /// parts of the window may be the only tile read of a group call: merged, it would make the meeting a 1:1 call
    /// (TeamsCall.oneToOnePerson) and every remote voice that person. Several names cannot do that, and the next
    /// complete walk brings a lone person back. Pure, for the self-test.
    static func usable(_ names: [String], incomplete: Bool) -> [String] {
        incomplete && names.count == 1 ? [] : names
    }

    /// Walks the window's accessibility tree, bounded in depth, in the number of elements and in time (`walk`).
    private static func collect(_ element: AXUIElement, depth: Int, budget: inout Int, walk: AXLimits.Walk,
                                found: inout [String], seen: inout Set<String>) {
        guard budget > 0, depth < 60, !walk.expired else { return }
        budget -= 1
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            guard let text = string(element, attribute), let name = personName(from: text) else { continue }
            if seen.insert(name.lowercased()).inserted { found.append(name) }
        }
        for child in walk.children(of: element) {
            collect(child, depth: depth + 1, budget: &budget, walk: walk, found: &found, seen: &seen)
        }
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// The person's name in an interface label, or nil when the label is not a name.
    ///
    /// Accepts "Kristýna Marková", "Kristýna Marková, video is on", "Jiří Novák (You)", "Tomáš Jelínek - muted".
    /// A name is two to four words, each starting with a capital letter and made of letters, with
    /// hyphens, apostrophes and a full stop after an initial allowed. Interface words are rejected.
    /// Words that follow the name in a status label ("Jiří Novák, video is on").
    static let statusWords: Set<String> = [
        "video", "muted", "unmuted", "is", "on", "off", "camera", "mic", "presenting", "speaking", "sharing",
        "hand", "raised", "guest", "organizer", "you", "presenter", "external", "lobby", "waiting", "host",
        // "Kolář, Josef External unfamiliar, …": Teams marks people from other organisations.
        "unfamiliar"
    ]

    static func personName(from raw: String) -> String? {
        var text = raw
        // Teams writes the organisation in brackets: "Novak, Jiri (ACME)". The bracket goes first.
        if let bracket = text.range(of: " (") { text = String(text[..<bracket.lowerBound]) }
        for separator in [" - ", " – ", "\n"] {
            if let range = text.range(of: separator) { text = String(text[..<range.lowerBound]) }
        }
        let parts = text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // "Surname, Firstname" is how Teams writes the names in the call tiles, also with statuses after it
        // ("Novak, Jiri, Speaking"): a one-word first part is a surname. A status after the comma is dropped.
        if parts.count == 2 || (parts.count > 2 && !parts[0].contains(" ")) {
            let second = parts[1].split(separator: " ").first.map { $0.lowercased() } ?? ""
            text = statusWords.contains(second) ? parts[0] : parts[1] + " " + parts[0]
        } else if let first = parts.first {
            text = first
        }
        // Teams adds a number to people with the same name: "Dvorak, Tomas 3".
        let words = text.trimmingCharacters(in: .whitespaces).split(separator: " ").filter { !$0.allSatisfy(\.isNumber) }
        text = words.joined(separator: " ")
        // A date is judged on the whole label: "Jan" alone is a first name (Jan Šebek), "18 Jan" is a date.
        guard (2...4).contains(words.count), text.count <= 40, !looksLikeDate(text) else { return nil }
        for word in words {
            guard let first = word.first, first.isLetter, first.isUppercase,
                  word.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" || $0 == "’" || $0 == "." }),
                  !interfaceWords.contains(word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            else { return nil }
        }
        return text
    }

    /// Three-letter month names. Alone they are also first names ("Jan Šebek", "May Lee"), so they make a date
    /// only next to a number ("18 Nov", "Jan 2027").
    static let monthAbbreviations: Set<String> = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec"]

    /// True for calendar text ("Wednesday Nov", "Wednesday 18 Nov 10:30", "Pondělí 18", "Nov 18"), false for names
    /// ("Jan Šebek"). Until 2026-11-23 every word was checked on its own, so "Jan Šebek" was dropped as a date:
    /// from the participants, from the call tiles, and the cleanup renamed his lines to "Ostatní".
    static func looksLikeDate(_ label: String) -> Bool {
        let words = label.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "," })
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        if words.contains(where: { dateWords.contains($0) && !monthAbbreviations.contains($0) }) { return true }
        guard words.contains(where: { monthAbbreviations.contains($0) }) else { return false }
        return words.contains { $0.contains(where: \.isNumber) }
    }

    /// Same person regardless of case and diacritics ("Jiří Novák" = "Jiri Novak").
    static func isSamePerson(_ name: String, _ other: String?) -> Bool {
        guard let other, !other.isEmpty else { return false }
        func plain(_ text: String) -> String {
            text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        }
        return plain(name) == plain(other)
    }

    // MARK: - Stored with the meeting

    /// Participants of a meeting, kept next to its transcript.
    static func fileURL(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("participants.json")
    }

    static func load(for transcript: URL) -> [String] {
        guard let data = try? Data(contentsOf: fileURL(for: transcript)) else { return [] }
        // Names that are dates, weekdays or interface labels ("Profile Card"), saved before the filters existed,
        // are dropped on read: such a "participant" got 155 lines of a meeting (2026-11-25).
        let names = (try? JSONDecoder().decode([String].self, from: data)) ?? []
        return names.filter { !looksLikeDate($0) && !SpeakerNaming.isGeneric($0) }
    }

    static func save(_ names: [String], for transcript: URL) {
        guard !names.isEmpty, let data = try? JSONEncoder().encode(names) else { return }
        try? data.write(to: fileURL(for: transcript), options: .atomic)
    }
}
