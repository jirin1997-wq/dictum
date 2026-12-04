import AppKit

/// Word corrections applied to every transcript, e.g. "skruszka" -> "zkouška".
/// Filled by hand in Settings → Slovník, or learned from edits to the last dictation and to meeting transcripts.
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

    /// Replaces `wrong` with `right` where it stands as a whole word, case-insensitive. A match that starts with a
    /// capital (a sentence start) gets a capital too: "zkouška" replaces "Skruszka." as "Zkouška.".
    static func replaceWholeWord(_ wrong: String, with right: String, in text: String) -> String {
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: wrong) + "(?![\\p{L}\\p{N}])"
        guard !right.isEmpty, let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return text }
        let capitalized = right.prefix(1).uppercased() + right.dropFirst()
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let startsUpper = result[range].first?.isUppercase == true
            result.replaceSubrange(range, with: startsUpper ? capitalized : right)
        }
        return result
    }

    /// Word pairs that differ between the shown transcript and the user's edit, each pair once.
    /// Learns only aligned replacements (same word count), so a reworded sentence teaches nothing. A moved word
    /// ("dnes přijde Petr" -> "Petr přijde dnes", or a word dropped here and added there) lines up wrong words with
    /// each other; an edit where a "wrong" word is still in the fixed text, or a "right" word was already in the
    /// original, is such a move and teaches nothing either.
    static func learn(original: String, edited: String) -> [(from: String, to: String)] {
        let before = original.split(separator: " ").map(String.init)
        let after = edited.split(separator: " ").map(String.init)
        guard before.count == after.count else { return [] }
        let bare = { (word: String) in word.trimmingCharacters(in: .punctuationCharacters).lowercased() }
        let beforeWords = Set(before.map(bare)), afterWords = Set(after.map(bare))

        var pairs: [(from: String, to: String)] = []
        // One pair per wrong word in any case. A word at a sentence start is kept with a small first letter: a learned
        // fix gets its capital back from the match (`replaceWholeWord`), and a name keeps its own capital.
        var index: [String: Int] = [:]
        var ambiguous = Set<String>()
        for (position, (x, y)) in zip(before, after).enumerated() where x != y {
            var from = x.trimmingCharacters(in: .punctuationCharacters)
            var to = y.trimmingCharacters(in: .punctuationCharacters)
            guard from.count >= 2, !to.isEmpty, from.lowercased() != to.lowercased() else { continue }
            if afterWords.contains(from.lowercased()) || beforeWords.contains(to.lowercased()) { return [] }
            // "mail" -> "e-mail": the right word still holds the wrong one, so the fix would apply to its own result.
            if replaceWholeWord(from, with: to, in: to) != to { continue }
            let sentenceStart = position == 0 || before[position - 1].last.map { ".!?".contains($0) } == true
            if sentenceStart, from.first?.isUppercase == true, to.first?.isUppercase == true {
                from = from.prefix(1).lowercased() + from.dropFirst()
                to = to.prefix(1).lowercased() + to.dropFirst()
            }
            let wrong = from.lowercased()
            if let at = index[wrong] {
                // The same wrong word fixed two ways ("zkouška", "zkoušky"): the right form depends on the sentence.
                if pairs[at].to.lowercased() != to.lowercased() { ambiguous.insert(wrong) }
                else if to.first?.isLowercase == true { pairs[at] = (from: from, to: to) }
            } else {
                index[wrong] = pairs.count
                pairs.append((from: from, to: to))
            }
        }
        return pairs.filter { !ambiguous.contains($0.from.lowercased()) }
    }

    // MARK: - Learning from transcript fixes

    private static let candidatesKey = "correctionCandidates"
    /// A fix the user saved without asking to learn it is learned once the same fix comes back this often.
    static let repeatsToLearn = 2
    private static let maxCandidates = 300
    /// The count of a fix the user removed from Slovník: it is never learned again without asking.
    static let refused = -1

    /// Fixes seen so far, by `key(from:to:)`.
    static var candidates: [String: Int] {
        get { UserDefaults.standard.dictionary(forKey: candidatesKey) as? [String: Int] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: candidatesKey) }
    }

    static func key(from: String, to: String) -> String {
        from.lowercased() + "\u{1F}" + to.lowercased()
    }

    /// Whether a pair may be learned without asking: only a misheard word, i.e. the wrong word is no Czech or English
    /// word ("skruszka"), the right one is, and the two are not forms of one word. A grammar fix ("byl" -> "byla",
    /// "Ollamy" -> "Ollamu") is right in one sentence and wrong in the next. Very short words are never learned quietly.
    static func mayLearnQuietly(_ pair: (from: String, to: String), isWord: (String) -> Bool) -> Bool {
        pair.from.count >= 3 && !isWord(pair.from) && isWord(pair.to) && !areForms(pair.from, pair.to)
    }

    /// Whether two words differ only in their ending (Czech inflection): they share all but the last 2 letters.
    static func areForms(_ a: String, _ b: String) -> Bool {
        let x = Array(a.lowercased()), y = Array(b.lowercased())
        let shared = zip(x, y).prefix { $0 == $1 }.count
        return shared >= 3 && shared >= min(x.count, y.count) - 2
    }

    /// Whether the system spelling dictionaries (Czech, English) know the word. Main thread only.
    @MainActor
    static func isDictionaryWord(_ word: String) -> Bool {
        let checker = NSSpellChecker.shared
        let languages = ["cs", "en"].filter { checker.availableLanguages.contains($0) }
        // Without a dictionary every word counts as known: nothing is learned quietly.
        guard !languages.isEmpty else { return true }
        return languages.contains { language in
            checker.checkSpelling(of: word, startingAt: 0, language: language, wrap: false,
                                  inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
    }

    /// Whether `dictionary` already turns `pair.from` into `pair.to`.
    static func isKnown(_ pair: (from: String, to: String), in dictionary: [String: String]) -> Bool {
        dictionary.contains { $0.key.lowercased() == pair.from.lowercased() && $0.value.lowercased() == pair.to.lowercased() }
    }

    /// Counts the pairs of one saved fix (each at most once). Returns those seen often enough to learn now; they
    /// leave the counts. A refused fix stays refused.
    static func noteRepeats(_ pairs: [(from: String, to: String)], in counts: inout [String: Int],
                            isWord: (String) -> Bool) -> [(from: String, to: String)] {
        var ready: [(from: String, to: String)] = []
        var counted = Set<String>()
        for pair in pairs {
            let key = key(from: pair.from, to: pair.to)
            guard counted.insert(key).inserted, counts[key, default: 0] >= 0 else { continue }
            let seen = counts[key, default: 0] + 1
            if seen >= repeatsToLearn, mayLearnQuietly(pair, isWord: isWord) {
                counts[key] = nil
                ready.append(pair)
            } else {
                counts[key] = seen
            }
        }
        if counts.count > maxCandidates {
            // Refusals are kept first, then the most frequent fixes.
            counts = Dictionary(uniqueKeysWithValues: counts.sorted { ($0.value < 0 ? Int.max : $0.value) > ($1.value < 0 ? Int.max : $1.value) }
                .prefix(maxCandidates).map { ($0.key, $0.value) })
        }
        return ready
    }

    /// `dictionary` with the pairs added. An older entry for the same word (any case) is replaced, and an entry that
    /// would turn the right word back into the wrong one is dropped, so no two entries fight over a word.
    static func adding(_ pairs: [(from: String, to: String)], to dictionary: [String: String]) -> [String: String] {
        var result = dictionary
        for pair in pairs {
            let from = pair.from.lowercased(), to = pair.to.lowercased()
            result = result.filter { key, value in
                key.lowercased() != from && !(key.lowercased() == to && value.lowercased() == from)
            }
            result[pair.from] = pair.to
        }
        return result
    }
}
