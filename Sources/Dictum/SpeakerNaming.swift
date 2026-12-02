import Foundation

/// Name suggestions for the generic speaker labels of a transcript ("Ostatní", "Osoba 2", "Host 1").
/// Suggestions only: the user accepts one with a click, nothing is renamed on its own.
///
/// Two rules, both cautious:
/// 1. Introduction: a speaker says "jmenuju se Petr", "tady Petra", "já jsem Petr", "my name is Peter".
///    With a Teams participant list the name must match a participant (first name or full name), and the
///    suggestion is the participant's full name. Without a list only "jmenuju se" / "my name is" count.
/// 2. Addressed by name: someone says "Thank you, Pepo" or "Maybe Pepo, you can…" and the next line comes
///    from a generic label (not "Ostatní", which mixes people): that voice is the participant addressed.
///    First names, Czech vocatives and common nicknames (Josef → Pepa/Pepo) count, only as an address
///    (next to a comma or a greeting), not a mention ("we sat down with Roman").
/// 3. Last one left: exactly one generic remote label and exactly one Teams participant whose name is not
///    used in the transcript yet.
enum SpeakerNaming {
    /// True for labels the recognizer makes up, not a person's name.
    static func isGeneric(_ label: String) -> Bool {
        label == "Ostatní" || label.hasPrefix("Osoba ") || label.hasPrefix("Host ")
            // A Teams interface label taken for a name before it was filtered ("Profile Card").
            || label.split(separator: " ").allSatisfy { TeamsParticipants.interfaceWords.contains($0.lowercased()) }
    }

    private static let weakIntro = ["jmenuju se", "jmenuji se", "já jsem", "tady je", "tady", "u telefonu je",
                                    "my name is", "this is", "i'm", "i am"]
    private static let strongIntro = ["jmenuju se", "jmenuji se", "my name is"]

    /// Label → suggested name. `owner` is the user's own name; it is never suggested for a remote voice.
    static func suggestions(lines: [(speaker: String, text: String)], participants: [String], owner: String = "") -> [String: String] {
        let labels = Set(lines.map(\.speaker))
        let generic = labels.filter(isGeneric)
        guard !generic.isEmpty else { return [:] }

        let people = participants.filter { !TeamsParticipants.isSamePerson($0, owner) }
        var result: [String: String] = [:]
        var taken = Set(labels.filter { !isGeneric($0) && $0 != "Já" }.map(plain))

        // Rule 1: introductions.
        for line in lines where generic.contains(line.speaker) && result[line.speaker] == nil {
            guard let said = introducedName(in: line.text, strongOnly: people.isEmpty) else { continue }
            let name: String?
            if people.isEmpty {
                name = said
            } else {
                name = people.first { person in
                    let first = person.split(separator: " ").first.map(String.init) ?? person
                    return plain(first) == plain(said) || plain(person) == plain(said)
                }
            }
            if let name, !taken.contains(plain(name)) {
                result[line.speaker] = name
                taken.insert(plain(name))
            }
        }

        // Rule 2: a participant addressed by name, answered by a generic voice.
        var votes: [String: [String: Int]] = [:]
        let forms = people.filter { !taken.contains(plain($0)) }.map { (person: $0, forms: addressForms(of: $0)) }
        for (index, line) in lines.enumerated() {
            let addressed = forms.filter { isAddressed(any: $0.forms, in: line.text) }.map(\.person)
            guard addressed.count == 1, let person = addressed.first else { continue }
            // The first line after it from another speaker answers.
            guard let reply = lines[(index + 1)...].prefix(2).first(where: { $0.speaker != line.speaker }),
                  generic.contains(reply.speaker), reply.speaker != "Ostatní", result[reply.speaker] == nil else { continue }
            votes[reply.speaker, default: [:]][person, default: 0] += 1
        }
        let ranked = votes.flatMap { label, people in people.map { (label: label, person: $0.key, count: $0.value) } }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.label < $1.label }
        for vote in ranked where result[vote.label] == nil && !taken.contains(plain(vote.person)) {
            // Two people tied for one voice: no guess.
            let rivals = ranked.filter { $0.label == vote.label && $0.person != vote.person && $0.count == vote.count }
            guard rivals.isEmpty else { continue }
            result[vote.label] = vote.person
            taken.insert(plain(vote.person))
        }

        // Rule 3: the last remote voice and the last participant.
        let open = generic.filter { result[$0] == nil }
        let free = people.filter { !taken.contains(plain($0)) }
        if open.count == 1, free.count == 1, let label = open.first {
            result[label] = free[0]
        }
        return result
    }

    /// The capitalised word after an introduction phrase, e.g. "Petr" in "Ahoj, jmenuju se Petr."
    static func introducedName(in text: String, strongOnly: Bool) -> String? {
        let lower = text.lowercased()
        for phrase in strongOnly ? strongIntro : weakIntro {
            var searchStart = lower.startIndex
            while let range = lower.range(of: phrase, range: searchStart..<lower.endIndex) {
                searchStart = range.upperBound
                // The phrase must start a word.
                if range.lowerBound > lower.startIndex, lower[lower.index(before: range.lowerBound)].isLetter { continue }
                let offset = lower.distance(from: lower.startIndex, to: range.upperBound)
                let rest = text.dropFirst(offset).drop { $0 == " " || $0 == "," }
                let word = String(rest.prefix { $0.isLetter })
                // A name: starts upper case, at least 3 letters.
                if word.count >= 3, let first = word.first, first.isUppercase {
                    return word
                }
            }
        }
        return nil
    }

    /// Common Czech nicknames by first name (folded), in the forms used to address someone.
    static let nicknames: [String: [String]] = [
        "josef": ["pepa", "pepo", "pepik", "pepiku", "jozka", "jozko"], "jan": ["honza", "honzo", "honzik", "honziku"],
        "jiri": ["jirka", "jirko", "jura", "juro"], "roman": ["kuba", "kubo"], "petr": ["peta", "peto", "petro"],
        "simona": ["dana", "dano", "dani"], "katerina": ["katka", "katko", "kata", "kato"], "kristyna": ["pavla", "pavlo"],
        "frantisek": ["franta", "franto"], "vaclav": ["vasek", "vasku"], "michal": ["misa", "miso"],
        "veronika": ["verca", "verco", "veru"], "zuzana": ["zuzka", "zuzko"], "lucie": ["lucka", "lucko"],
        "ondrej": ["ondra", "ondro"], "stanislav": ["standa", "stando"], "vojtech": ["vojta", "vojto"],
        "zdenek": ["zdenda", "zdendo"], "ladislav": ["lada", "lado"], "tomas": ["tom", "tome", "tomasi"],
        "marketa": ["maki", "makino"], "alexandra": ["sasa", "saso"], "jaroslav": ["jarda", "jardo"],
        "miroslav": ["mirek", "mirku"], "radek": ["radku"], "marek": ["marku"], "lukas": ["lukasi"], "adam": ["adame"],
        "martin": ["martine"], "david": ["davide"], "filip": ["filipe"], "jakob": ["jakobe"]
    ]

    /// Folded forms to address a participant: first name, its Czech vocative and nicknames.
    static func addressForms(of person: String) -> Set<String> {
        guard let firstName = person.split(separator: " ").first.map(String.init) else { return [] }
        let first = plain(firstName)
        var forms: Set<String> = [first]
        if first.hasSuffix("a") {
            forms.insert(String(first.dropLast()) + "o")
        } else if first.hasSuffix("r") {
            forms.insert(first + "e")
            forms.insert(String(first.dropLast()) + "re")
        } else if first.hasSuffix("k") {
            forms.insert(String(first.dropLast()) + "ku")
        } else if first.hasSuffix("s") || first.hasSuffix("x") {
            forms.insert(first + "i")
        } else if let last = first.last, !"aeiouy".contains(last) {
            forms.insert(first + "e")
        }
        forms.formUnion(nicknames[first] ?? [])
        return forms.filter { $0.count >= 3 }
    }

    /// True when one of `forms` is used to address someone in `text`: after a greeting or thanks, or at the start
    /// of a sentence, and followed by a comma, question mark or the end ("Thank you, Pepo." / "Pepo, can you…").
    static func isAddressed(any forms: Set<String>, in text: String) -> Bool {
        let greetings = ["thank you", "thanks", "dekuju", "dekuji", "diky", "ahoj", "cau", "hi", "hello", "hey", "maybe",
                         "so", "no", "hele", "tak", "ok", "okay", "please", "prosim", "dobry den", "good morning"]
        let plainText = plain(text)
        let words = plainText.split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard words.contains(where: forms.contains) else { return false }
        for form in forms {
            guard let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}])" + NSRegularExpression.escapedPattern(for: form) + "(?![\\p{L}])") else { continue }
            let range = NSRange(plainText.startIndex..., in: plainText)
            for match in regex.matches(in: plainText, range: range) {
                guard let found = Range(match.range, in: plainText) else { continue }
                let before = plainText[..<found.lowerBound].trimmingCharacters(in: .whitespaces)
                let after = plainText[found.upperBound...].trimmingCharacters(in: .whitespaces)
                let opensSentence = before.isEmpty || ",.!?".contains(before.last!)
                    || greetings.contains { before.hasSuffix($0) && (before.count == $0.count || !before.dropLast($0.count).last!.isLetter) }
                let closesAddress = after.isEmpty || ",?!".contains(after.first!)
                    || (after.first == "." && (before.isEmpty || ",".contains(before.last!) || greetings.contains { before.hasSuffix($0) }))
                if opensSentence && closesAddress { return true }
            }
        }
        return false
    }

    private static func plain(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    }
}
