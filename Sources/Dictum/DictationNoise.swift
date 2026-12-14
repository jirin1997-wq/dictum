import Foundation

/// Text that Whisper writes when nobody spoke (silence, keyboard tapping, music). Such a dictation is dropped
/// instead of pasted. Only whole-text matches: a sentence that merely contains one of these words stays.
enum DictationNoise {
    /// Phrases Whisper produces on silence, matched against the whole normalized text.
    /// Dropped only when the clip is quiet, so a real "thank you" said aloud is still pasted.
    static let silencePhrases: Set<String> = [
        "thank you", "thank you for watching", "thanks for watching", "thank you very much",
        "děkuji", "děkuji za pozornost", "dekuji", "dekuji za pozornost",
        "titulky vytvořil", "subtitles by the amara org community", "amara org"
    ]

    /// Below this RMS (samples are -1...1, 16 kHz mono) the clip counts as silence. Speech is well above it.
    static let silenceRMS: Float = 0.01

    /// Lowercase, letters only, single spaces. "Thank you." becomes "thank you".
    static func normalized(_ text: String) -> String {
        let letters = text.lowercased().map { $0.isLetter ? String($0) : " " }.joined()
        return letters.split(separator: " ").joined(separator: " ")
    }

    /// Root mean square of the clip. Empty clip gives 0.
    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// True for a sound tag only: "[klávesnice]", "(hudba)", "*klik*", "♪…♪". Real words stay.
    static func isSoundTag(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, trimmed.count <= 60 else { return false }
        if trimmed.first == "♪", trimmed.last == "♪" { return true }
        let pairs: [(Character, Character)] = [("[", "]"), ("(", ")"), ("*", "*")]
        return pairs.contains { open, close in
            trimmed.first == open && trimmed.last == close
                && !trimmed.dropFirst().dropLast().contains(where: { $0 == open || $0 == close })
        }
    }

    /// Whole-text noise: a sound tag with no words, or a silence phrase on a quiet clip.
    /// 0.1 s at 16 kHz: below this a recording holds no word, only what Whisper invents. Kept low: the first
    /// buffer arrives 0.1–0.3 s after the key, so a quick "Ano" can deliver little more than this.
    static let minimumSamples = 1_600

    /// A press this quiet and this short is not transcribed at all. Silent presses logged 0.0002-0.0014; speech is
    /// above `silenceRMS`. The pasted dictations log their rms, so the threshold can be checked against them.
    static let quietPressRMS: Float = 0.0025
    static let quietPressSeconds = 1.0

    /// True for a short press that caught only silence. Pure.
    static func isQuietPress(rms: Float, seconds: Double) -> Bool {
        rms < quietPressRMS && seconds < quietPressSeconds
    }

    static func isNoise(_ text: String, samples: [Float]) -> Bool {
        if isSoundTag(text) { return true }
        let key = normalized(text)
        return silencePhrases.contains(key) && rms(samples) < silenceRMS
    }
}
