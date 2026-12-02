import Foundation

/// The language of a whole meeting, judged from its lines. Whisper detects the language of every short piece on
/// its own, and in a Czech meeting it writes many short pieces as English ("Yeah.", "I love you all.", "Thank you.
/// Jesus."): 1,320 of 5,250 lines of the 16 Czech meetings saved by 2026-11-27 looked non-Czech, nearly all of them
/// under voiceless labels ("Ostatní", "Osoba N").
///
/// A meeting is Czech only when the evidence is clear, measured on all 34 saved meetings:
/// - at least `minLongLines` lines of 3+ words;
/// - at least `minCzechShare` of them Czech (`isCzech`) and at most `maxEnglishShare` English (`isEnglish`).
/// The Czech meetings scored 0.79 to 0.97 Czech and 0.00 to 0.07 English; the English Atlas CRM call 0.07 Czech and
/// 0.75 English. Smaller meetings stay undecided ("auto").
enum MeetingLanguage {
    static let minLongLines = 20
    static let minCzechShare = 0.70
    static let maxEnglishShare = 0.15
    /// While recording, a decision needs 10 minutes and 30 long lines (at 5 minutes a Czech call scored only 0.65).
    static let liveMinSeconds: TimeInterval = 600
    static let liveMinLongLines = 30
    static let liveMinCzechShare = 0.60
    static let liveMaxEnglishShare = 0.20

    /// Folded words that only Czech uses. Short words English shares ("to", "no", "a", "i", "do", "by", "se") are
    /// left out: with them the English call scored 0.43 Czech.
    static let czechWords: Set<String> = [
        "je", "tak", "jo", "ale", "ten", "ta", "ze", "na", "jsem", "jsme", "jste", "bych", "ano", "co", "jak",
        "ted", "uz", "jen", "tam", "tady", "takze", "jako", "nebo", "kdyz", "neni", "mam", "mas", "ma", "jsou",
        "taky", "proto", "protoze", "jeste", "asi", "treba", "vlastne", "prave", "tohle", "tomu", "toho", "tom",
        "musime", "muzu", "muzes", "budu", "bude", "budeme", "dobre", "jasne", "presne", "cau", "ahoj", "diky",
        "dekuju", "mhm", "hele", "pak", "kde", "kdo", "proc", "pro", "pri", "nas", "vas", "jim", "mi", "ti"
    ]

    /// Folded words that mark English.
    static let englishWords: Set<String> = [
        "the", "and", "you", "is", "are", "that", "this", "what", "have", "it", "its", "im", "dont", "we", "they",
        "going", "know", "with", "for", "just", "not", "was", "be", "will", "can", "about", "there", "so", "of",
        "my", "me", "i", "your", "yeah", "thank", "thanks", "sorry", "love", "get", "do", "all", "like", "think"
    ]

    static let czechLetters = Set("ěščřžýáíéůúťďňó")

    /// A Czech letter, or two words only Czech uses.
    static func isCzech(_ text: String) -> Bool {
        if text.lowercased().contains(where: { czechLetters.contains($0) }) { return true }
        return TranscriptCleanup.folded(text).split(separator: " ").filter { czechWords.contains(String($0)) }.count >= 2
    }

    /// Two English words and no Czech word or letter.
    static func isEnglish(_ text: String) -> Bool {
        if text.lowercased().contains(where: { czechLetters.contains($0) }) { return false }
        let words = TranscriptCleanup.folded(text.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: ""))
            .split(separator: " ").map(String.init)
        if words.contains(where: { czechWords.contains($0) && !englishWords.contains($0) }) { return false }
        return words.filter { englishWords.contains($0) }.count >= 2
    }

    /// Czech replies of one word that English shares or that carry no Czech letter ("No.", "Aha.", "Jj.").
    static let czechReplies: Set<String> = ["no", "aha", "jj", "nojo", "jojo"]

    /// Any sign of Czech, also in a line of one word ("Jo.", "Dobře.", "Čau.", "No.").
    static func hasCzechSign(_ text: String) -> Bool {
        if text.lowercased().contains(where: { czechLetters.contains($0) }) { return true }
        let words = TranscriptCleanup.folded(text).split(separator: " ").map(String.init)
        if words.contains(where: { czechWords.contains($0) }) { return true }
        return !words.isEmpty && words.allSatisfy { czechReplies.contains($0) }
    }

    struct Shares: Equatable {
        let longLines: Int
        let czech: Double
        let english: Double
    }

    /// Czech and English share of the lines of 3+ words.
    static func shares(_ texts: [String]) -> Shares {
        var long = 0, czech = 0, english = 0
        for text in texts where TranscriptCleanup.folded(text).split(separator: " ").count >= 3 {
            long += 1
            if isCzech(text) { czech += 1 } else if isEnglish(text) { english += 1 }
        }
        guard long > 0 else { return Shares(longLines: 0, czech: 0, english: 0) }
        return Shares(longLines: long, czech: Double(czech) / Double(long), english: Double(english) / Double(long))
    }

    /// "cs" when the lines are clearly a Czech meeting, nil otherwise (Whisper detects each piece).
    static func decide(_ texts: [String]) -> String? {
        let s = shares(texts)
        return s.longLines >= minLongLines && s.czech >= minCzechShare && s.english <= maxEnglishShare ? "cs" : nil
    }

    /// The same while recording, with the stricter amount of evidence and the looser shares of a live transcript.
    static func decideLive(_ texts: [String], elapsed: TimeInterval) -> String? {
        guard elapsed >= liveMinSeconds else { return nil }
        let s = shares(texts)
        return s.longLines >= liveMinLongLines && s.czech >= liveMinCzechShare && s.english <= liveMaxEnglishShare ? "cs" : nil
    }

    /// The texts of a saved transcript's lines.
    static func texts(ofTranscript markdown: String) -> [String] {
        markdown.split(separator: "\n").compactMap { String($0).firstMatch(of: MeetingMerge.linePattern).map { String($0.3) } }
    }

    /// When a Czech meeting's piece came out in another language, the piece decoded as Czech wins unless it is
    /// clearly less likely (`czechBiasMargin` in average log probability) or empty. On 12 probe pieces of 2026-11-27
    /// this kept real English ("vehicle push" 0.26 apart, "Saturdays", "weekend") and took Czech for the garbled ones.
    static let czechBiasMargin = 0.15
    static func prefersMeetingLanguage(auto: Double, meeting: Double, meetingEmpty: Bool) -> Bool {
        !meetingEmpty && auto - meeting <= czechBiasMargin
    }
}
