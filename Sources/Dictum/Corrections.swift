import Foundation

/// Word corrections applied to every transcript, e.g. "skruszka" -> "zkouška".
/// Filled by hand in Settings → Slovník, or learned from edits to the last dictation.
enum Corrections {
    private static let defaultsKey = "corrections"

    static var all: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// Replaces whole words, case-insensitive.
    static func apply(_ text: String) -> String {
        var result = text
        for (wrong, right) in all where !wrong.isEmpty {
            result = replaceWholeWord(wrong, with: right, in: result)
        }
        return result
    }

    /// Replaces `wrong` with `right` where it stands as a whole word, case-insensitive.
    static func replaceWholeWord(_ wrong: String, with right: String, in text: String) -> String {
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: wrong) + "(?![\\p{L}\\p{N}])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: NSRegularExpression.escapedTemplate(for: right)
        )
    }

    /// Word pairs that differ between the shown transcript and the user's edit.
    /// Learns only aligned replacements (same word count), so a reworded sentence teaches nothing.
    static func learn(original: String, edited: String) -> [(from: String, to: String)] {
        let before = original.split(separator: " ").map(String.init)
        let after = edited.split(separator: " ").map(String.init)
        guard before.count == after.count else { return [] }

        var pairs: [(from: String, to: String)] = []
        for (x, y) in zip(before, after) where x != y {
            let from = x.trimmingCharacters(in: .punctuationCharacters)
            let to = y.trimmingCharacters(in: .punctuationCharacters)
            if from.count >= 2, !to.isEmpty, from.lowercased() != to.lowercased() {
                pairs.append((from: from, to: to))
            }
        }
        return pairs
    }
}
