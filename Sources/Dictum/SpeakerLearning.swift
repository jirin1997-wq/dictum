import Foundation

/// Learns the voices of named people from every refined meeting, carefully: a saved voice is only refined
/// by a speaker of a new meeting who already carries that person's name and is clearly that person.
///
/// Gates (cosines measured on the saved meetings of 2026-11-24 to 11-27; a different person never scored
/// more than 0.56 against a saved voice, the same person 0.85 to 0.96):
/// - the speaker's label is the name of a saved person;
/// - the voice is at least `minSimilarity` like that person and `minMargin` ahead of every other saved voice,
///   the user's own included (a loudspeaker copy on the microphone mixes two people and fails this);
/// - at least `minSeconds` of speech and `minLines` lines in the transcript;
/// - no other speaker of the same meeting sounds alike (`maxSiblingSimilarity`): a split or mixed cluster;
/// - learning moves the saved voice only a little (`minStability`) and makes it no closer to anybody else
///   (`maxCrossRise`);
/// - a meeting teaches each person once, with at most `meetingLimit` seconds.
/// Never learned from: "Ostatní", "Osoba N", "Host N", "Já" (the user has an own profile).
/// Before every change the profiles are copied to `Dictum/profiles-history/`, so any change can be undone.
enum SpeakerLearning {
    static let minSimilarity: Float = 0.80
    static let minMargin: Float = 0.25
    static let minSeconds: Double = 40
    static let minLines = 5
    static let maxSiblingSimilarity: Float = 0.60
    static let minStability: Float = 0.97
    static let maxCrossRise: Float = 0.05
    static let meetingLimit: Double = 300
    static let historyKept = 30

    struct Decision: Equatable {
        let label: String
        let similarity: Float
        let margin: Float
        let seconds: Double
        let learned: Bool
        let reason: String
    }

    /// What one meeting would teach. `user` is the user's own voice (for the margin), `lines` the number of
    /// transcript lines per label. Returns the decisions and the profiles after learning.
    static func learn(meeting: String, samples: [SpeakerSample], lines: [String: Int], profiles: [SpeakerProfile],
                      user: VoiceProfile?) -> (decisions: [Decision], profiles: [SpeakerProfile]) {
        var result = profiles
        var decisions: [Decision] = []
        // One person can have several clusters in a meeting: the longest one teaches, the others are reported.
        let ordered = samples.sorted { $0.seconds > $1.seconds }
        for sample in ordered {
            guard let index = result.firstIndex(where: { sameName($0.name, sample.label) }) else { continue }
            let profile = result[index]
            let similarity = cosine(profile.embedding, sample.embedding)
            var others = result.enumerated().filter { $0.offset != index }.map { cosine($0.element.embedding, sample.embedding) }
            if let user { others.append(cosine(user.embedding, sample.embedding)) }
            let margin = similarity - (others.max() ?? -1)
            func decide(_ learned: Bool, _ reason: String) {
                decisions.append(Decision(label: sample.label, similarity: similarity, margin: margin,
                                          seconds: sample.seconds, learned: learned, reason: reason))
            }
            if profile.learnedFrom?.contains(meeting) == true { decide(false, "už naučeno z této schůzky"); continue }
            // The saved voice was made from this very sample (named by hand before learning was remembered).
            if similarity >= 0.999 { decide(false, "vzorek už je v profilu"); continue }
            if similarity < minSimilarity { decide(false, "shoda pod \(minSimilarity)"); continue }
            if margin < minMargin { decide(false, "odstup pod \(minMargin)"); continue }
            if sample.seconds < minSeconds { decide(false, "málo řeči"); continue }
            if (lines[sample.label] ?? 0) < minLines { decide(false, "málo replik"); continue }
            let sibling = samples.filter { $0.label != sample.label }.map { cosine($0.embedding, sample.embedding) }.max() ?? -1
            if sibling >= maxSiblingSimilarity { decide(false, "podobný jiný mluvčí schůzky"); continue }
            var updated = profile
            updated.improve(with: sample.embedding, seconds: min(sample.seconds, meetingLimit))
            // A young voice (under 2 minutes) may move more: it is still finding its average.
            if profile.seconds >= 120, cosine(updated.embedding, profile.embedding) < minStability {
                decide(false, "velký posun profilu"); continue
            }
            let rises = result.enumerated().filter { $0.offset != index }.contains {
                cosine(updated.embedding, $0.element.embedding) - cosine(profile.embedding, $0.element.embedding) > maxCrossRise
            }
            if rises { decide(false, "přiblížil by se jinému člověku"); continue }
            updated.learnedFrom = (profile.learnedFrom ?? []) + [meeting]
            result[index] = updated
            decide(true, "naučeno")
        }
        return (decisions, result)
    }

    /// Names compared without case and diacritics ("Simona Horakova" = "Simona Horáková").
    static func sameName(_ a: String, _ b: String) -> Bool {
        let fold = { (text: String) in
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).trimmingCharacters(in: .whitespaces)
        }
        return !a.isEmpty && fold(a) == fold(b)
    }

    /// Runs the learning for a refined meeting on disk: reads its speaker samples and transcript, saves the
    /// changed profiles (after a backup) and logs every decision. Returns the new profile list when it changed.
    @discardableResult
    static func learn(fromTranscript url: URL) -> [SpeakerProfile]? {
        guard let data = try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)),
              let samples = try? JSONDecoder().decode([SpeakerSample].self, from: data),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var lines: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            if let match = String(line).firstMatch(of: MeetingMerge.linePattern) { lines[String(match.1), default: 0] += 1 }
        }
        let meeting = url.deletingPathExtension().lastPathComponent
        let profiles = SpeakerProfile.load()
        let outcome = learn(meeting: meeting, samples: samples, lines: lines, profiles: profiles, user: VoiceProfile.load())
        for decision in outcome.decisions {
            Diagnostics.log("učení", String(format: "%@ %@: shoda %.2f, odstup %.2f, %d s – %@", meeting, decision.label,
                                            decision.similarity, decision.margin, Int(decision.seconds), decision.reason))
        }
        guard outcome.decisions.contains(where: \.learned) else { return nil }
        backup()
        SpeakerProfile.save(outcome.profiles)
        return outcome.profiles
    }

    // MARK: - Naming older meetings

    /// Voices of the other side left as "Host N" in a saved meeting that are clearly a saved person, with the same
    /// gates as learning (`minSimilarity`, `minMargin`, the user's voice counted): Simona stayed "Host 2" on 11-26
    /// (0.91) and "Host 1" on 11-27 (0.93) only because her voice was saved later. Microphone labels ("Osoba N") are
    /// never renamed this way: a voice there can be the loudspeakers.
    static func retroNames(samples: [SpeakerSample], present: Set<String>, profiles: [SpeakerProfile],
                           user: VoiceProfile?) -> [(from: String, into: String, score: Float)] {
        var result: [(from: String, into: String, score: Float)] = []
        for (label, sample) in SpeakerUnify.bestSamples(samples) where label.hasPrefix("Host ") && present.contains(label) {
            var scores = profiles.map { (name: $0.name, score: cosine($0.embedding, sample.embedding)) }
            if let user { scores.append((name: "Já", score: cosine(user.embedding, sample.embedding))) }
            let ranked = scores.sorted { $0.score > $1.score }
            guard let best = ranked.first, best.name != "Já", best.score >= minSimilarity,
                  best.score - (ranked.dropFirst().first?.score ?? -1) >= minMargin else { continue }
            result.append((label, best.name, best.score))
        }
        return result.sorted { $0.score > $1.score }
    }

    /// Names the "Host N" voices of a saved meeting after saved people (`retroNames`). Before the first change the
    /// transcript and its voices are copied to `backup`. Returns the renames done.
    @discardableResult
    static func nameFromProfiles(transcript url: URL, profiles: [SpeakerProfile], user: VoiceProfile?,
                                 backup folder: URL) -> [(from: String, into: String, score: Float)] {
        guard let data = try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)),
              let samples = try? JSONDecoder().decode([SpeakerSample].self, from: data),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let renames = retroNames(samples: samples, present: Set(SpeakerUnify.labels(in: text)), profiles: profiles, user: user)
        guard !renames.isEmpty else { return [] }
        let manager = FileManager.default
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in [url, SpeakerSample.sidecarURL(for: url)] {
            let target = folder.appendingPathComponent(file.lastPathComponent)
            if !manager.fileExists(atPath: target.path) { try? manager.copyItem(at: file, to: target) }
        }
        var done: [(from: String, into: String, score: Float)] = []
        for rename in renames where SpeakerUnify.merge(rename.from, into: rename.into, transcript: url) {
            done.append(rename)
            Diagnostics.log("učení", String(format: "%@: %@ → %@ podle uloženého hlasu (%.2f)",
                                             url.deletingPathExtension().lastPathComponent, rename.from, rename.into, rename.score))
        }
        return done
    }

    /// Copies the saved voices to `Dictum/profiles-history/<time>.json`, keeping the last `historyKept`.
    static func backup() {
        let manager = FileManager.default
        let folder = SpeakerProfile.fileURL.deletingLastPathComponent().appendingPathComponent("profiles-history")
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        try? manager.copyItem(at: SpeakerProfile.fileURL, to: folder.appendingPathComponent("speakers-\(stamp).json"))
        if manager.fileExists(atPath: VoiceProfile.fileURL.path) {
            try? manager.copyItem(at: VoiceProfile.fileURL, to: folder.appendingPathComponent("voice-\(stamp).json"))
        }
        let files = ((try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("speakers-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in files.dropFirst(historyKept) {
            try? manager.removeItem(at: old)
            let voice = folder.appendingPathComponent(old.lastPathComponent.replacingOccurrences(of: "speakers-", with: "voice-"))
            try? manager.removeItem(at: voice)
        }
    }
}
