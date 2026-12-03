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
        // Without `cautious` a label is always found.
        label(for: embedding, prefix: prefix, first: first, named: named, cautious: nil) ?? "\(prefix) 1"
    }

    /// How sparingly a voice of the microphone gets a label of its own in a phone call or a room (the system channel
    /// silent): there every new label used to split the caller, whose voice comes through the phone's loudspeaker and
    /// varies a lot from one short stretch to the next (the 17:34 call: one caller in "Osoba 1" to "Osoba 6").
    struct Caution {
        /// Speech of the stretch, in seconds.
        var seconds: Double
        /// The voice the stretch's level points to (`MicOnlyLabels.levelPick`), nil when the level cannot tell.
        var levelSide: String? = nil
        /// A new label only for a stretch this long; a shorter unknown voice gets none (nil).
        static let minNewSeconds = 3.0
        /// A voice this close to one heard before (same prefix) joins it, below the usual `matchThreshold`.
        static let joinThreshold: Float = 0.45
        /// A voice the level puts on the side of a voice heard before joins it from this similarity on, instead of
        /// opening a label of its own: the caller's voice from the loudspeaker drifted to 0.37 of its own label in the
        /// 17:34 call and opened a second one, while different people stayed below 0.25 in both phone calls.
        /// The caller passes `levelSide` only while the meeting looks like a phone call (`MicOnlyLabels.levelJoinSide`):
        /// in a room every other person is quieter than the user, and the level alone would join them all into one.
        static let levelJoinThreshold: Float = 0.3
    }

    /// Label for the voice of one stretch. `cautious` (phone call or room): a voice at least `joinThreshold` close to
    /// one heard before joins it, and a new label is opened only for `minNewSeconds` of speech; a shorter unknown voice
    /// gives nil, and the caller decides (the level of the voice, or the previous speaker).
    func label(for embedding: [Float], prefix: String, first: String?, named: [SpeakerProfile], cautious: Caution?) -> String? {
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
        // A saved person keeps their name: the cautious joins below `matchThreshold` are only for unknown voices.
        let person = SpeakerProfile.best(for: embedding, in: named)
        if best == nil, cautious != nil, person == nil, let closest, closest.score >= Caution.joinThreshold { best = closest }
        if best == nil, person == nil, let side = cautious?.levelSide,
           let index = voices.firstIndex(where: { $0.label == side }) {
            let score = cosine(voices[index].centroid, embedding)
            if score >= Caution.levelJoinThreshold { best = (index, score) }
        }
        if let best {
            let weight = voices[best.index].weight
            voices[best.index].centroid = zip(voices[best.index].centroid, embedding).map { ($0 * weight + $1) / (weight + 1) }
            voices[best.index].weight = weight + 1
            return voices[best.index].label
        }

        let label: String
        if let person {
            label = person.name
        } else if let cautious, cautious.seconds < Caution.minNewSeconds {
            return nil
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

/// Live labels of the microphone when the system channel has been silent so far: a phone call on speaker next to the
/// Mac, or people in the room. Each speech stretch of a chunk gets its own label (a 12 s chunk of question and answer
/// used to go to whoever spoke most of it). A stretch of 1.5 s or more is judged by its voice; a shorter one, or one
/// whose voice is new and short, by its level: at the Mac microphone the user is 11–17 dB louder than the phone's
/// loudspeaker (`MicVoices`), compared with the running medians of the user's and the main other voice. When the level
/// cannot tell, the previous speaker goes on.
struct MicOnlyLabels {
    /// A stretch shorter than this gives no reliable voice embedding: judged by its level only.
    static let minVoiceSeconds = 1.5
    /// Levels kept per voice for the running median.
    static let levelWindow = 40

    private(set) var previous = "Já"
    private(set) var levels: [String: [Float]] = [:]
    private(set) var seconds: [String: Double] = [:]

    /// A stretch whose voice missed the profile is still the user's from `MicVoices.mineFloor` on, when it is closer to
    /// the profile than to every other voice heard so far (the refine pass's `staysMine`, live).
    static func isMine(similarity: Float, others: [Float]) -> Bool {
        similarity >= MicVoices.mineFloor && similarity > (others.max() ?? -1)
    }

    /// From this similarity to the profile a stretch at the user's level is left to the level ("Já") rather than joined
    /// to another voice below `LiveVoices.matchThreshold`: a 4.9 s stretch at the user's −31 dB (the caller about −43 dB)
    /// went to the caller at 0.56 in the 17:34 call.
    static let nearMine: Float = 0.35

    /// What the voice of a stretch of 1.5 s or more says.
    enum Verdict: Equatable {
        /// The user ("Já").
        case mine
        /// Nothing sure: the level decides (`label(seconds:level:voice:)` with no voice).
        case byLevel
        /// Another voice: a cautious `LiveVoices` label.
        case other
    }

    /// - Parameters:
    ///   - matchesProfile: the voice matches the user's profile (`VoiceProfile.matches`).
    ///   - similarity: its similarity to the user's profile.
    ///   - others: its similarity to every other voice heard so far and to every saved person.
    ///   - savedPerson: it matches a saved person (`SpeakerProfile.best`), who keeps their name.
    ///   - levelSide: the voice its level points to (`levelPick`), nil when the level cannot tell.
    static func verdict(matchesProfile: Bool, similarity: Float, others: [Float], savedPerson: Bool,
                        levelSide: String?) -> Verdict {
        if matchesProfile { return .mine }
        if savedPerson { return .other }
        // The floor alone never makes "Já" of a stretch whose level points to the other voice.
        if levelSide == nil || levelSide == "Já", isMine(similarity: similarity, others: others) { return .mine }
        if levelSide == "Já", similarity >= nearMine, (others.max() ?? -1) < LiveVoices.matchThreshold { return .byLevel }
        return .other
    }

    /// Another voice with less speech than this does not make a meeting a room: one stray 3 s label in the 17:34 call
    /// (the caller at an odd moment) used to switch the level join off for the rest of the call.
    static let minorVoiceSeconds = 10.0

    /// The level side to pass to `LiveVoices.Caution`: only while the meeting looks like a phone call, no other voice
    /// with `minorVoiceSeconds` of speech heard besides that one (`voices`, every label of `LiveVoices`), and the stretch
    /// within `MicVoices.levelMargin` of that voice's median level. In a room everyone but the user is quieter than the
    /// user, so without this a second and a third person would join the first other voice by level.
    func levelJoinSide(_ level: Float?, voices: [String]) -> String? {
        guard let level, let side = levelPick(level), side != "Já", voices.contains(side),
              voices.allSatisfy({ $0 == side || (seconds[$0] ?? 0) < Self.minorVoiceSeconds }),
              let median = MicVoices.median(levels[side] ?? []), abs(level - median) <= MicVoices.levelMargin else { return nil }
        return side
    }

    /// The other voice that spoke most so far, with its median level.
    var mainOther: (label: String, level: Float)? {
        let ranked = seconds.filter { $0.key != "Já" && levels[$0.key]?.isEmpty == false }
            .sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
        guard let top = ranked.first, let level = MicVoices.median(levels[top.key] ?? []) else { return nil }
        return (top.key, level)
    }

    /// The voice a stretch's level points to: "Já" or the main other voice. Nil when no such pair is known yet, the
    /// two are too close in level, or the stretch sits about halfway between them.
    func levelPick(_ level: Float?) -> String? {
        guard let level, let me = MicVoices.median(levels["Já"] ?? []), let other = mainOther else { return nil }
        switch MicVoices.sideByLevel(level, me: me, other: other.level) {
        case .me?: return "Já"
        case .other?: return other.label
        case .previous?, nil: return nil
        }
    }

    /// The label of one stretch. `voice`: what its voice said ("Já", another voice's label), nil when it was too short
    /// or new and short. `level`: its speech level (`MicVoices.speechLevel`).
    mutating func label(seconds length: Double, level: Float?, voice: String?) -> String {
        let label: String
        if let voice {
            label = voice
            // Only voices judged by their sound teach the medians, so a level guess never reinforces itself.
            if let level { levels[voice, default: []] = Array((levels[voice, default: []] + [level]).suffix(Self.levelWindow)) }
        } else {
            label = levelPick(level) ?? previous
        }
        seconds[label, default: 0] += length
        previous = label
        return label
    }
}
