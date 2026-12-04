import Foundation

/// One-to-one Teams calls. New Teams names the window of a 1:1 call after the other person ("Petra Malá"), the window
/// of a scheduled meeting after its subject ("FoD Teasery"). Until 2026-12-04 the window title was dropped from the
/// participants as "the meeting heading", which in a 1:1 call dropped the only other person: the call then had no
/// participants, its remote voices stayed "Host N" / "Ostatní" and nothing was learned.
///
/// In a 1:1 call every remote voice is that person, unless it is clearly another saved person (a strong voice match).
/// A cluster split off the same voice (0.19 and 0.24 alike in the calls of 2026-12-04) is still that person.
enum TeamsCall {
    // MARK: - Title of the call window

    /// Words of a meeting subject, compared without case and diacritics. A title with one of them is no person.
    static let meetingWords: Set<String> = [
        "meeting", "meetings", "call", "calls", "sync", "weekly", "daily", "standup", "stand-up", "review", "status",
        "workshop", "kickoff", "kick-off", "governance", "planning", "retro", "demo", "training", "update", "check",
        "intro", "team", "tym", "porada", "schuzka", "schuzky", "priprava", "kampan", "kampane", "campaign", "campaigns",
        "marketing", "crm", "projekt", "project", "focus", "lunch", "obed", "onboarding", "interview", "pohovor",
        "teasery", "teaser", "webinar", "school", "skoleni", "prezentace", "presentation", "agenda", "jour", "fixe"
    ]

    /// Phrases of a meeting subject that are made of words a name could have ("Town Hall").
    static let meetingPhrases = ["all hands", "town hall", "meeting in ", "call with ", "meeting with "]

    /// The person a call window is named after, "Firstname Surname", or nil when the title is a meeting subject, a
    /// group ("Bílý, Roman, Jan Šebek, …") or anything else. `known` gives the spelling of a person already known
    /// (participants, saved voices); `calendarSubjects` are the subjects of the calendar events running now: a title
    /// equal to one is a scheduled meeting, not a person.
    ///
    /// Accepts "Petra Malá", "Krejčí, Tomáš (AB1)" (→ "Tomáš Krejčí"), "Jan ŠEBEK (External unfamiliar)" (→ "Jan ŠEBEK"),
    /// "Simona Horáková-Bílá". Rejects titles with ":" "/" "|" "@" "#", digits, a dash between parts, meeting words, an
    /// acronym in mixed case ("FoD"), capitals only ("EV ROADSHOW"), dates, single words, lists of more than one
    /// person, and a group chat named after first names ("Roman, Simona").
    ///
    /// The organisation in the bracket ("(AB1)": this tenant writes a code with a digit after every name) is judged on
    /// its own: until 2026-12-04 its digit rejected every 1:1 call with a colleague.
    static func personTitle(_ raw: String, known: [String] = [], calendarSubjects: [String] = []) -> String? {
        let title = TeamsDetector.cleanTitle(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 60 else { return nil }
        // The name before the bracket, and the bracket ("AB1", "External unfamiliar").
        var core = title
        var bracket: String?
        if let open = title.range(of: " (") {
            core = String(title[..<open.lowerBound])
            let rest = title[open.upperBound...]
            guard rest.hasSuffix(")") else { return nil }
            let inside = String(rest.dropLast())
            // An organisation has letters; "(2027)" or "(2/3)" is part of a subject.
            guard inside.contains(where: \.isLetter), !inside.contains(where: { ":/|@#()\n".contains($0) }) else { return nil }
            bracket = inside
        }
        if core.contains(where: { ":/|@#()\n".contains($0) || $0.isNumber }) { return nil }
        // "Revize newsletteru – Roman Bílý": a subject with a person after it.
        if [" – ", " - ", " — "].contains(where: core.contains) { return nil }
        let folded = fold(title)
        if meetingPhrases.contains(where: folded.contains) { return nil }
        if TeamsDetector.meetingPrefixes.contains(where: { folded.hasPrefix(fold($0)) }) { return nil }
        if calendarSubjects.contains(where: { !$0.isEmpty && fold($0) == folded }) { return nil }

        // One person, or "Surname, Firstname".
        let items = core.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if items.count > 2 { return nil }
        if items.count == 2, items.contains(where: { $0.contains(" ") }) { return nil }

        guard let name = TeamsParticipants.personName(from: title) else { return nil }
        let spelled = known.first { MeetingStats.personKey($0) == MeetingStats.personKey(name) }
        if items.count == 2 {
            // "Roman, Simona" is how new Teams names a group chat of three: two first names, no person. A first part
            // that is a known person's first name is such a chat. Otherwise the comma form is a person only with the
            // organisation bracket every name of this tenant carries, or when the person is known.
            let firstNames = Set(known.compactMap { name -> String? in
                let plain = TeamsParticipants.personName(from: name) ?? name
                return plain.split(separator: " ").first.map { fold(String($0)) }
            })
            if firstNames.contains(fold(items[0])), spelled == nil { return nil }
            if bracket == nil, spelled == nil { return nil }
        }
        let words = name.split(separator: " ").map(String.init)
        for word in words {
            let key = fold(word).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if meetingWords.contains(key) || MeetingTitles.vagueWords.contains(key) { return nil }
            // "FoD", "SoMe": an acronym in mixed case is no name. "ŠEBEK" (all capitals) and "McKay"-like names with one
            // capital inside are rare enough; a part with two capitals and lower case letters is taken for an acronym.
            // Parts of a double name are judged on their own: "Horáková-Bílá", "O'Neill".
            for part in word.split(whereSeparator: { "-'’".contains($0) }) {
                let letters = part.filter(\.isLetter)
                let capitals = letters.filter(\.isUppercase).count
                if capitals >= 2, capitals < letters.count { return nil }
            }
        }
        // "EV ROADSHOW", "SKODA AUTO": a subject in capitals. A name has lower case somewhere ("Jan ŠEBEK").
        guard words.contains(where: { $0.contains(where: \.isLowercase) }) else { return nil }
        return spelled ?? name
    }

    /// The other person of a 1:1 call, or nil. One person other than the user in the participants is a 1:1 call;
    /// without participants the meeting's name may be the person (a call window named after them).
    static func oneToOnePerson(participants: [String], title: String?, owner: String) -> String? {
        var seen = Set<String>()
        var others: [String] = []
        for name in participants where !SpeakerNaming.isGeneric(name) && name != "Já" {
            if !owner.isEmpty, MeetingStats.personKey(name) == MeetingStats.personKey(owner) { continue }
            if seen.insert(MeetingStats.personKey(name)).inserted { others.append(name) }
        }
        if others.count == 1 { return others[0] }
        guard others.isEmpty, let title, let person = personTitle(title) else { return nil }
        if !owner.isEmpty, MeetingStats.personKey(person) == MeetingStats.personKey(owner) { return nil }
        return person
    }

    /// The meeting name a refine may take the other person from when the meeting has no participants (recorded before
    /// the call title was kept in the participants, 2026-12-04): the Teams window title the meeting started with. Never
    /// a calendar subject (a scheduled group meeting can be named after a person), a summary or a typed name.
    static func refineTitle(heading: String?, fileTitle: String?, origin: MeetingTitles.Origin?) -> String? {
        switch origin?.source {
        case .calendar?: return nil
        case nil: return heading ?? fileTitle
        case .user?, .transcript?, .summary?: return origin?.original ?? fileTitle
        }
    }

    /// Names of a call window's elements that are people: the user is left out, and the call's own title too unless
    /// it is a person's name (a 1:1 call is named after the other person, who must stay).
    static func filterNames(_ found: [String], me: String?, meeting: String?, calendarSubjects: [String] = []) -> [String] {
        let keepTitle = meeting.flatMap { personTitle($0, known: found, calendarSubjects: calendarSubjects) } != nil
        let heading = meeting.map(TeamsDetector.cleanTitle)
        return found.filter { name in
            if TeamsParticipants.isSamePerson(name, me) { return false }
            if keepTitle { return true }
            return !TeamsParticipants.isSamePerson(name, meeting) && !TeamsParticipants.isSamePerson(name, heading)
        }
    }

    // MARK: - Voices of a 1:1 call

    /// A saved voice overrides "it is the other person" only this sure and this far ahead of the next saved person:
    /// the gates of `SpeakerLearning`, stricter than `SpeakerProfile.nameThreshold`. On 2026-12-04 the other person
    /// was 0.60 like an unrelated saved voice.
    static let strongSimilarity: Float = SpeakerLearning.minSimilarity
    static let strongMargin: Float = SpeakerLearning.minMargin
    /// Saved voices this alike are copies of one sample: they do not count against each other in the margin.
    static let duplicateSimilarity: Float = 0.98
    /// A second unknown remote voice this long and with this share of the remote speech is a second person sitting
    /// with the other one: it keeps its own label. The side clusters of 2026-12-04 had 6 to 10 %.
    static let secondPersonSeconds: Double = 120
    static let secondPersonShare: Double = 0.30

    /// The saved person a voice clearly is, or nil. Copies of one sample score alike, so which of them comes first is
    /// chance: when one of the copies is `preferring` (the other person of a 1:1 call), that one is returned. A nickname
    /// saved beside the full name ("Táta" and the same voice under the person's name) does not take the person's voice.
    static func strongProfile(for embedding: [Float], in profiles: [SpeakerProfile], preferring person: String? = nil) -> SpeakerProfile? {
        // A saved voice under a generic name ("Host 2", saved before such names were refused) is nobody.
        let scored = profiles.filter { $0.embedding.count == embedding.count && !SpeakerNaming.isGeneric($0.name) }
            .map { (profile: $0, score: cosine($0.embedding, embedding)) }
            .sorted { $0.score > $1.score }
        guard let top = scored.first, top.score >= strongSimilarity else { return nil }
        let second = scored.dropFirst().first {
            !SpeakerLearning.sameName($0.profile.name, top.profile.name)
                && cosine($0.profile.embedding, top.profile.embedding) < duplicateSimilarity
        }?.score ?? -1
        guard top.score - second >= strongMargin else { return nil }
        if let person, !SpeakerLearning.sameName(top.profile.name, person),
           let copy = scored.first(where: {
               SpeakerLearning.sameName($0.profile.name, person) && cosine($0.profile.embedding, top.profile.embedding) >= duplicateSimilarity
           }) {
            return copy.profile
        }
        return top.profile
    }

    /// Labels of the remote voices of a 1:1 call, by cluster (or label): `person`, or the name of another saved person
    /// the voice strongly matches. Left out (keeps its label): a voice like the user's own, and a second unknown voice
    /// with real weight (`secondPersonSeconds` and `secondPersonShare`).
    static func oneToOneLabels(seconds: [String: Double], embeddings: [String: [Float]], person: String,
                               profiles: [SpeakerProfile], user: [Float]?) -> [String: String] {
        var result: [String: String] = [:]
        var candidates: [String] = []
        let keys = Set(seconds.keys).union(embeddings.keys).sorted()
        for key in keys {
            if let embedding = embeddings[key] {
                if let user, user.count == embedding.count, cosine(user, embedding) >= VoiceProfile.matchThreshold { continue }
                if let other = strongProfile(for: embedding, in: profiles, preferring: person) {
                    result[key] = SpeakerLearning.sameName(other.name, person) ? person : other.name
                    continue
                }
            }
            candidates.append(key)
        }
        let remote = seconds.values.reduce(0, +)
        let ordered = candidates.sorted { (seconds[$0] ?? 0, $1) > (seconds[$1] ?? 0, $0) }
        for (index, key) in ordered.enumerated() {
            let spoke = seconds[key] ?? 0
            if index > 0, spoke >= secondPersonSeconds, remote > 0, spoke / remote >= secondPersonShare { continue }
            result[key] = person
        }
        return result
    }

    /// Live label of a remote voice in a 1:1 call: a saved person it strongly matches, otherwise the other person.
    static func liveLabel(for embedding: [Float], person: String, profiles: [SpeakerProfile]) -> String {
        guard let other = strongProfile(for: embedding, in: profiles, preferring: person),
              !SpeakerLearning.sameName(other.name, person) else { return person }
        return other.name
    }

    /// Renames that make a refined 1:1 meeting the other person's: its "Host N" voices (judged by their samples with
    /// `oneToOneLabels`) and the remote speech without a voice ("Ostatní"). A "Host N" without a sample is the person.
    static func oneToOneRenames(present: [String], samples: [SpeakerSample], person: String, profiles: [SpeakerProfile],
                                user: [Float]?) -> [(from: String, into: String)] {
        let remote = present.filter { $0.hasPrefix("Host ") || SpeakerLearning.sameName($0, person) }
        var seconds: [String: Double] = [:]
        for sample in samples where remote.contains(sample.label) { seconds[sample.label, default: 0] += sample.seconds }
        let best = SpeakerUnify.bestSamples(samples.filter { remote.contains($0.label) })
        let labels = oneToOneLabels(seconds: seconds, embeddings: best.mapValues(\.embedding), person: person,
                                    profiles: profiles, user: user)
        var renames: [(from: String, into: String)] = []
        for label in present where label.hasPrefix("Host ") {
            let into = best[label] == nil ? person : labels[label]
            if let into, into != label { renames.append((label, into)) }
        }
        if present.contains("Ostatní") { renames.append(("Ostatní", person)) }
        return renames
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
