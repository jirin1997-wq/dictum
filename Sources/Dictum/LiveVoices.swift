import Foundation

/// Tells the voices of one meeting apart while it is recorded.
///
/// Every chunk of a few seconds gets the voice embedding of its speaker. A chunk whose voice is close enough
/// to a voice heard before gets that voice's label; a new voice gets a new label: the name of a person saved
/// in Settings → Lidé when the voice matches one, the participant's name when there is exactly one other person
/// in the call, otherwise the next number ("Host 2", "Osoba 3"). Each voice keeps a running average of its
/// embeddings, so one person speaking for minutes stays one voice.
final class LiveVoices {
    struct Voice {
        var label: String
        var centroid: [Float]
        var weight: Float
    }

    /// Same person across chunks scores 0.8 and up, two people 0.05 to 0.4 (measured on saved meetings).
    /// 0.6 keeps a person in one label even on short, noisy chunks.
    static let matchThreshold: Float = 0.6

    /// More numbered voices than this per prefix never helped a live transcript (2026-11-20: "Osoba 75" in 93 min):
    /// past it a chunk takes the closest voice of the same prefix heard so far.
    static let maxNumbered = 6

    private(set) var voices: [Voice] = []
    private var unnamed: [String: Int] = [:]

    /// Label for the voice of one chunk.
    /// - Parameters:
    ///   - embedding: voice embedding of the chunk's dominant speaker.
    ///   - prefix: "Host" for the other side of a call, "Osoba" for the microphone.
    ///   - first: name for the first unnamed voice (the one other participant of a two-person call).
    ///   - named: the saved people; a matching voice takes that person's name.
    func label(for embedding: [Float], prefix: String, first: String?, named: [SpeakerProfile]) -> String {
        var best: (index: Int, score: Float)?
        var closest: (index: Int, score: Float)?
        for (index, voice) in voices.enumerated() {
            let score = cosine(voice.centroid, embedding)
            if score >= Self.matchThreshold, score > (best?.score ?? -1) { best = (index, score) }
            if voice.label.hasPrefix(prefix + " "), score > (closest?.score ?? -2) { closest = (index, score) }
        }
        if ProcessInfo.processInfo.environment["DICTUM_EVAL"] != nil {
            // Evaluation only: the similarity of every chunk to every voice heard so far.
            let scores = voices.map { String(format: "%@=%.2f", $0.label, cosine($0.centroid, embedding)) }
            print("EVAL-VOICE \(prefix) best=\(best.map { voices[$0.index].label } ?? "-") \(scores.joined(separator: " "))")
        }
        if let best {
            let weight = voices[best.index].weight
            voices[best.index].centroid = zip(voices[best.index].centroid, embedding).map { ($0 * weight + $1) / (weight + 1) }
            voices[best.index].weight = weight + 1
            return voices[best.index].label
        }

        let label: String
        if let person = SpeakerProfile.best(for: embedding, in: named) {
            label = person.name
        } else if let first, !voices.contains(where: { $0.label == first }) {
            label = first
        } else if (unnamed[prefix] ?? 0) >= Self.maxNumbered, let closest {
            return voices[closest.index].label
        } else {
            let number = (unnamed[prefix] ?? 0) + 1
            unnamed[prefix] = number
            label = "\(prefix) \(number)"
        }
        voices.append(Voice(label: label, centroid: embedding, weight: 1))
        return label
    }
}
