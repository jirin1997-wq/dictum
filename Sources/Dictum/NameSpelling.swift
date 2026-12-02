import Foundation

/// One spelling per person. Teams writes many names without diacritics ("Adam Tkac", "Daniela Vrbkova"), the speaker
/// labels and saved voices have them ("Adam Tkáč"); summaries then used both, and a voice named from the Teams list
/// was saved as "Adam Tkac" (2026-12-02). The spelling with the most diacritics wins.
enum NameSpelling {
    /// Folded name → its best spelling, from every spelling given.
    static func preferred(_ names: [String]) -> [String: String] {
        var best: [String: String] = [:]
        for name in names {
            let clean = name.trimmingCharacters(in: .whitespaces)
            guard clean.contains(" "), !clean.isEmpty else { continue }
            let key = fold(clean)
            if let current = best[key], accents(current) >= accents(clean) { continue }
            best[key] = clean
        }
        return best
    }

    /// `name` in its best spelling among `names`, unchanged when none is better.
    static func spelled(_ name: String, among names: [String]) -> String {
        preferred(names + [name])[fold(name)] ?? name
    }

    /// The text with every whole-name spelling of `names` that lacks diacritics replaced by the best one
    /// ("Adam Tkac" → "Adam Tkáč"). Names of one word are left alone (too easy to hit a common word).
    static func respelled(_ text: String, names: [String]) -> String {
        var result = text
        let best = preferred(names)
        for name in names {
            let clean = name.trimmingCharacters(in: .whitespaces)
            guard let target = best[fold(clean)], target != clean, clean.contains(" ") else { continue }
            let pattern = "(?<![\\p{L}])" + NSRegularExpression.escapedPattern(for: clean) + "(?![\\p{L}])"
            result = result.replacingOccurrences(of: pattern, with: target, options: .regularExpression)
        }
        return result
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).trimmingCharacters(in: .whitespaces)
    }

    private static func accents(_ text: String) -> Int {
        text.unicodeScalars.filter { $0.value > 127 }.count
    }
}
