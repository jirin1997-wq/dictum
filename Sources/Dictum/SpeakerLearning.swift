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

    // MARK: - The other person of a 1:1 call

    /// A new saved voice from a 1:1 call needs this much speech of the person's main voice, this many lines, and this
    /// share of the remote speech; it must not sound like anybody saved (`SpeakerProfile.nameThreshold`) or like the
    /// user (`maxUserSimilarity`).
    static let oneToOneMinSeconds: Double = 60
    static let oneToOneMinShare: Double = 0.70
    static let maxUserSimilarity: Float = 0.50

    /// The voice of the other person of a 1:1 call as a new saved person, or nil when the person is saved already
    /// (then `learn` refines the voice with its own gates) or a gate fails. `samples` are the meeting's voices after the
    /// remote labels became the person's name; the remote speech is the person's and every "Host N".
    static func newFromOneToOne(meeting: String, person: String, samples: [SpeakerSample], lines: [String: Int],
                                profiles: [SpeakerProfile], user: VoiceProfile?) -> SpeakerProfile? {
        guard !SpeakerNaming.isGeneric(person), person != "Já",
              !profiles.contains(where: { sameName($0.name, person) }) else { return nil }
        let own = samples.filter { sameName($0.label, person) }
        guard let main = own.max(by: { $0.seconds < $1.seconds }), main.seconds >= oneToOneMinSeconds,
              (lines.first { sameName($0.key, person) }?.value ?? 0) >= minLines else { return nil }
        let remote = samples.filter { sameName($0.label, person) || $0.label.hasPrefix("Host ") }.reduce(0) { $0 + $1.seconds }
        guard remote > 0, main.seconds / remote >= oneToOneMinShare else { return nil }
        if profiles.contains(where: { $0.embedding.count == main.embedding.count && cosine($0.embedding, main.embedding) >= SpeakerProfile.nameThreshold }) {
            return nil
        }
        if let user, user.embedding.count == main.embedding.count, cosine(user.embedding, main.embedding) >= maxUserSimilarity { return nil }
        return SpeakerProfile(name: person, embedding: main.embedding, seconds: main.seconds, learnedFrom: [meeting])
    }

    /// Runs `newFromOneToOne` for a refined meeting on disk and saves the new voice (after a backup). Returns the new
    /// profile list when a voice was added.
    @discardableResult
    static func learnOneToOne(fromTranscript url: URL, person: String) -> [SpeakerProfile]? {
        guard let data = try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)),
              let samples = try? JSONDecoder().decode([SpeakerSample].self, from: data),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var lines: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            if let match = String(line).firstMatch(of: MeetingMerge.linePattern) { lines[String(match.1), default: 0] += 1 }
        }
        let meeting = url.deletingPathExtension().lastPathComponent
        var profiles = SpeakerProfile.load()
        guard let profile = newFromOneToOne(meeting: meeting, person: person, samples: samples, lines: lines,
                                            profiles: profiles, user: VoiceProfile.load()) else { return nil }
        backup()
        profiles.append(profile)
        SpeakerProfile.save(profiles)
        Diagnostics.log("učení", "\(meeting) 1:1 nový hlas \(person), \(Int(profile.seconds)) s")
        return profiles
    }

    // MARK: - Cleaning the saved voices

    /// Two saved voices this alike with the same seconds were made from one sample (a person renamed after a typo
    /// saved a second profile; "Host 2" was saved as a person on 2026-12-03). Such copies block each other: the margin
    /// between them is 0, so neither is recognised any more.
    static let copySimilarity: Float = 0.999

    struct Cleanup: Equatable {
        var profiles: [SpeakerProfile]
        /// Names removed: generic labels, and copies folded into another name.
        var removed: [String] = []
        /// Copies of one sample under unrelated names ("Táta" and a full name): kept, for the user to decide.
        var unrelated: [[String]] = []
    }

    /// The saved voices without generic names ("Host 2", "Osoba 1", "Ostatní"), with copies of one sample collapsed when
    /// their names are one name (same, a prefix, a typo): the longer name stays, with the voice of the copy used last
    /// (newest meeting it learned from, then most speech). Copies with unrelated names are all kept and reported.
    static func cleanedProfiles(_ list: [SpeakerProfile]) -> Cleanup {
        var result = Cleanup(profiles: [])
        let named = list.filter { profile in
            if SpeakerNaming.isGeneric(profile.name) { result.removed.append(profile.name); return false }
            return true
        }
        // Groups of copies, in the order of the list.
        var group = Array(named.indices)
        func root(_ i: Int) -> Int { group[i] == i ? i : root(group[i]) }
        for i in named.indices {
            for j in named.indices where j > i {
                let a = named[i], b = named[j]
                guard a.embedding.count == b.embedding.count, abs(a.seconds - b.seconds) < 0.01,
                      cosine(a.embedding, b.embedding) >= copySimilarity else { continue }
                group[root(j)] = root(i)
            }
        }
        var done = Set<Int>()
        for i in named.indices where !done.contains(root(i)) {
            done.insert(root(i))
            let members = named.indices.filter { root($0) == root(i) }.map { named[$0] }
            // The copy used last first: it carries the voice that stays.
            let ordered = members.sorted { a, b in
                ((a.learnedFrom ?? []).max() ?? "", a.seconds) > ((b.learnedFrom ?? []).max() ?? "", b.seconds)
            }
            var kept: [SpeakerProfile] = []
            for profile in ordered {
                if let index = kept.firstIndex(where: { sameOrTypo($0.name, profile.name) }) {
                    let previous = kept[index].name
                    if profile.name.count > previous.count {
                        kept[index].name = profile.name
                        result.removed.append(previous)
                    } else {
                        result.removed.append(profile.name)
                    }
                    let learned = Array(Set((kept[index].learnedFrom ?? []) + (profile.learnedFrom ?? []))).sorted()
                    kept[index].learnedFrom = learned.isEmpty ? nil : learned
                } else {
                    kept.append(profile)
                }
            }
            if kept.count > 1 { result.unrelated.append(kept.map(\.name)) }
            // Back in the order of the list, so the Settings → Lidé list does not jump.
            result.profiles += kept
        }
        let order = Dictionary(named.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        result.profiles.sort { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }
        return result
    }

    /// One name written twice: the same without case and diacritics, one the start of the other ("Jan Šebe",
    /// "Jan Šebek"), or a typo of at most two letters in names of six letters and more.
    static func sameOrTypo(_ a: String, _ b: String) -> Bool {
        let x = Array(a.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).trimmingCharacters(in: .whitespaces))
        let y = Array(b.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).trimmingCharacters(in: .whitespaces))
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let (short, long) = x.count <= y.count ? (x, y) : (y, x)
        if short.count >= 3, Array(long.prefix(short.count)) == short { return true }
        guard short.count >= 6, long.count - short.count <= 2 else { return false }
        // Edit distance, one row at a time.
        var previous = Array(0...long.count)
        for (i, c) in short.enumerated() {
            var current = [i + 1]
            for (j, d) in long.enumerated() {
                current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (c == d ? 0 : 1)))
            }
            previous = current
        }
        return previous[long.count] <= 2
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
