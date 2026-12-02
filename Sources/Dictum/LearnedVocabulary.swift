import Foundation

/// Words you say often, learned from every dictation and meeting chunk.
/// The most frequent ones are passed to Whisper as a prompt, so names and jargon come out right.
/// Stored only in UserDefaults on this Mac. Can be switched off or cleared in Settings → Slovník.
enum LearnedVocabulary {
    static let countsKey = "learnedVocabulary"
    static let enabledKey = "learnVocabulary"
    /// Words used at least this often are offered to Whisper.
    static let minCount = 3
    /// Keep the store bounded.
    static let maxStored = 400

    /// Common Czech and English function words that carry no vocabulary value.
    private static let stopWords: Set<String> = [
        "jsem", "jsou", "jsme", "není", "byl", "byla", "bylo", "tohle", "tenhle", "tento", "tato", "toto",
        "tady", "tam", "takže", "protože", "pak", "tak", "jako", "také", "taky", "ještě", "hodně", "něco",
        "nějak", "který", "která", "které", "když", "jestli", "nebo", "však", "jenom", "jen", "může",
        "musí", "bude", "budou", "mám", "máme", "máte", "mají", "udělat", "říct", "tohle", "vlastně",
        "about", "that", "this", "with", "have", "from", "they", "there", "what", "would", "which",
        "your", "their", "will", "been", "were", "just", "like", "also", "then", "than", "into", "some",
        "more", "very", "when", "where", "they're", "don't", "it's", "that's", "going", "okay",
        // Interjections Whisper capitalises inside loops ("ČNK, OK, ČNK…"); never names.
        "ok", "no", "jo", "ne", "čau", "ahoj", "hele", "jasně", "dobře", "díky", "yes", "yeah", "hi"
    ]

    /// How many prompt words Whisper gets. A long prompt pulls the transcript towards its words;
    /// measured 2026-11-18: 40 words (mostly noise) raised the error rate from 2.8 % to 7.3 %.
    static let promptLimit = 20

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Counts the names and jargon of a transcript: capitalised words inside a sentence, acronyms, and
    /// words with a digit or an inner capital ("Honza", "SFMC", "Q4", "iPhone"). Ordinary words are
    /// skipped. Whisper knows them, and offering frequent filler words ("prostě", "nevím") or words of
    /// another language only pulls the transcript towards them.
    ///
    /// Recognizer noise teaches nothing: a looping text ("ČNKO, ČNKO, ČNKO…") is skipped, and a word counts
    /// once per text, so one runaway line cannot make a word "frequent". Without this the noise words became
    /// prompt words, and the prompt made Whisper produce the same noise again.
    /// True when a short result is only the prompt list said back: every word is a prompt word, a stock word Whisper
    /// writes on silence ("Thank", "Dank"), or a stray capital pair ("PY", "Pl"), and there are at most 10 words.
    static func isPromptEcho(_ text: String, prompt: [String]) -> Bool {
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.isEmpty, words.count <= 10 else { return false }
        let known = Set(prompt.map { $0.lowercased() })
        let initials = Set(prompt.compactMap { $0.first.map { String($0).lowercased() } })
        let promptHits = words.filter { known.contains($0.lowercased()) }.count
        let echo = words.allSatisfy { word in
            let lower = word.lowercased()
            if known.contains(lower) || stockWords.contains(lower) { return true }
            // A clipped capital pair of a prompt word: "PY", "Pl" next to "Pay", "PI".
            return word.count <= 3 && word.first?.isUppercase == true && initials.contains(String(lower.prefix(1)))
        }
        return echo && promptHits >= 1
    }

    /// True when every word is one Whisper writes on silence ("Thank you.").
    static func isOnlyStockWords(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { $0.lowercased() }
        return words.allSatisfy { stockWords.contains($0) }
    }

    /// Words Whisper writes on silence or a key click; never learned, so they never become prompt words.
    static let stockWords: Set<String> = ["thank", "thanks", "you", "dank", "danke", "okay", "ok", "yeah", "bye", "so", "the"]

    static func learn(_ text: String) {
        guard isEnabled else { return }
        var counts = storedCounts()
        add(text, to: &counts)
        UserDefaults.standard.set(bounded(counts), forKey: countsKey)
    }

    /// Counts of one text added to `counts`, with the noise rules of `learn`.
    static func add(_ text: String, to counts: inout [String: Int]) {
        guard !RuleSummarizer.isLooping(text) else { return }
        for word in Set(specialWords(in: text)) where !stockWords.contains(word.lowercased()) {
            counts[word, default: 0] += 1
        }
    }

    private static func bounded(_ counts: [String: Int]) -> [String: Int] {
        guard counts.count > maxStored else { return counts }
        let kept = counts.sorted { $0.value > $1.value }.prefix(maxStored)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    /// Learns again from scratch from the saved texts (one entry per transcript line or dictation).
    /// Words that occur in noise anywhere ("ČNKO" in a looping line) are not learned even from short lines.
    static func rebuild(from texts: [String]) {
        let noise = Set(texts.filter(RuleSummarizer.isLooping).flatMap { specialWords(in: $0) })
        var counts: [String: Int] = [:]
        for text in texts { add(text, to: &counts) }
        for word in noise { counts[word] = nil }
        UserDefaults.standard.set(bounded(counts), forKey: countsKey)
    }

    /// Names and jargon in `text`, in the spelling they were written in.
    static func specialWords(in text: String) -> [String] {
        var result: [String] = []
        var sentenceStart = true
        for raw in text.split(whereSeparator: \.isWhitespace) {
            let word = raw.trimmingCharacters(in: .punctuationCharacters)
            defer { sentenceStart = raw.last.map { ".!?:".contains($0) } ?? false }
            let letters = word.filter(\.isLetter)
            guard word.count >= 2, !letters.isEmpty, !stopWords.contains(word.lowercased()) else { continue }
            // Two-letter capitals ("ČK", "MB", "KD") are mostly noise; real acronyms have three letters or a digit.
            let acronym = letters.count >= 3 && letters.allSatisfy(\.isUppercase)
            let hasDigit = word.contains(where: \.isNumber)
            let innerCapital = word.dropFirst().contains(where: \.isUppercase)
            // Short capitalised words after a comma ("To", "Že", "MB") are sentence starts, not names.
            let capitalised = word.first?.isUppercase == true && !sentenceStart && letters.count >= 3
            if acronym || hasDigit || innerCapital || capitalised {
                result.append(word)
            }
        }
        return result
    }

    /// Version 1 stored every frequent word, mostly fillers. Version 2 learned from recognizer noise
    /// ("ČNKO" 859×, "OK" 702×). Version 3 relearns from the clean lines of the saved texts.
    static func migrateIfNeeded(cleanTexts: () -> [String] = { [] }) {
        let versionKey = "learnedVocabularyVersion"
        let version = UserDefaults.standard.integer(forKey: versionKey)
        // 5 (2026-12-02): silence words ("Thank", "Dank") are never learned, and dictations that only echoed the prompt
        // list ("Thank, Pay, Pay.") teach nothing.
        guard version < 5 else { return }
        if version < 2 { clear() }
        let prompt = promptWords()
        rebuild(from: cleanTexts().filter { !isPromptEcho($0, prompt: prompt) })
        UserDefaults.standard.set(5, forKey: versionKey)
    }

    /// Words to offer to Whisper, most frequent first.
    static func promptWords(limit: Int = promptLimit) -> [String] {
        guard isEnabled else { return [] }
        return storedCounts()
            .filter { $0.value >= minCount }
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { $0.key }
    }

    /// Number of learned words above the prompt threshold, for the Settings screen.
    static var learnedCount: Int {
        storedCounts().filter { $0.value >= minCount }.count
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: countsKey)
    }

    private static func storedCounts() -> [String: Int] {
        UserDefaults.standard.dictionary(forKey: countsKey) as? [String: Int] ?? [:]
    }
}
