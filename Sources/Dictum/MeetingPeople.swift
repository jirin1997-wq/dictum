import Foundation

/// The people of each saved meeting, for the person search under the meeting list and the connector's
/// `list_meetings participant`. A meeting's people are its named speakers, its Teams participants and the known
/// people its title names; never the user ("Já", the account's full name) and never generic labels ("Host 2").
/// Typed names match in Czech word forms too ("Pavlíny" finds Pavlína, "s Davidem" finds David), case and
/// diacritics ignored. Local only: reads the files on this Mac.
enum MeetingPeople {
    /// One person over all meetings, for the chips: how many meetings and the last one.
    struct Person: Equatable, Identifiable {
        let name: String
        let meetings: Int
        let last: Date?
        var id: String { key(name) }
    }

    // MARK: - Pure rules

    /// Folded words of a name: lower case, no diacritics, letters and digits only.
    static func words(_ text: String) -> [String] {
        MeetingSearch.words(text)
    }

    /// Words Teams adds to a name for someone outside the organisation ("Pavla (Guest) Malá", "(Host)", "(External)").
    static let markerWords: Set<String> = ["guest", "host", "external", "externi", "ext"]

    /// One key per person, whatever the order, spelling and Teams marks: "Bílý, Roman", "Roman Bílý" and
    /// "Roman (Guest) Bily" give "bily roman".
    static func key(_ name: String) -> String {
        words(name).filter { !markerWords.contains($0) }.sorted().joined(separator: " ")
    }

    /// Whether a spelling carries a Teams mark.
    static func hasMarker(_ name: String) -> Bool {
        words(name).contains { markerWords.contains($0) }
    }

    /// Case endings a typed word may add to the stem of a name word (folded: "ý" is "y", "ů" is "u").
    /// A name ending in a consonant keeps its masculine forms only: no "-a" or "-ová", so "Jana" is not Jan,
    /// "Petra" is not Petr and "Nováková" is not Novák. "Davida" is missed for the same reason; "Davidem" and
    /// "Davidovi" are found.
    static let consonantEndings: Set<String> = ["", "u", "e", "em", "ovi", "ove", "i", "y", "ech", "um"]
    /// A name whose "e" drops when declined (Pavel → Pavla, Marek → Markem, Hájek → Hájka).
    static let mobileEndings: Set<String> = consonantEndings.union(["a"])
    /// A name ending in a vowel: Pavlína → Pavlíny, Pavlínou; Malá → Malou; Malý → Malého; Jiří → Jiřího.
    static let vowelEndings: Set<String> = ["a", "e", "i", "o", "u", "y", "ou", "em", "eho", "emu", "ym", "ymi", "iho",
                                            "imu", "im", "ovi", "ove"]

    /// Stems of a name word with the endings they take: "pavlina" → "pavlin"; "pavel" → "pavl"; "lenka" → "lenk",
    /// and "lenc" for "Lence"; "david" → "david".
    static func stems(of name: String) -> [(stem: String, endings: Set<String>)] {
        guard let last = name.last else { return [] }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        if vowels.contains(last) {
            let stem = String(name.dropLast())
            var result = [(stem, vowelEndings)]
            if stem.hasSuffix("k") { result.append((String(stem.dropLast()) + "c", ["e"])) }
            if stem.hasSuffix("h") { result.append((String(stem.dropLast()) + "z", ["e"])) }
            return result
        }
        var result = [(name, consonantEndings)]
        let chars = Array(name)
        if chars.count >= 4, chars[chars.count - 2] == "e", !vowels.contains(chars[chars.count - 3]) {
            result.append((String(chars.dropLast(2)) + String(last), mobileEndings))
        }
        return result
    }

    /// Whether one typed word stands for one word of a name.
    /// - The typed word opens the name word ("hra" → Hrabec), so a name is found while typing.
    /// - A Czech form: the typed word is a stem of the name word plus one of its case endings ("Pavlíny" → Pavlína,
    ///   "Hrabcem" → Hrabec, "Pavlem" → Pavel, "Evou" → Eva, "Lence" → Lenka), with at least 2 letters of stem.
    /// A topic word that only shares its first letters with a name ("kampaň" and Kamila) is no match.
    static func wordMatches(_ typed: String, _ name: String) -> Bool {
        guard typed.count >= 2, !name.isEmpty else { return false }
        if name.hasPrefix(typed) { return true }
        for (stem, endings) in stems(of: name) where stem.count >= 2 && typed.hasPrefix(stem) {
            if endings.contains(String(typed.dropFirst(stem.count))) { return true }
        }
        return false
    }

    /// Whether every typed word is a whole word of the name ("kamila malá", "Malá"): the query is the
    /// name itself, not a word that merely looks like one of its forms ("nové" and Eva Nová).
    static func namesExactly(_ query: String, name: String) -> Bool {
        let typed = words(query).filter { !markerWords.contains($0) }
        guard !typed.isEmpty else { return false }
        var parts = words(name).filter { !markerWords.contains($0) }
        for word in typed {
            guard let index = parts.firstIndex(of: word) else { return false }
            parts.remove(at: index)
        }
        return true
    }

    /// Whether a typed query names this person: every word of 2+ letters stands for a different word of the name.
    /// Words of the query that are not names ("schůzka s Davidem") make it no match; nothing typed is no match.
    static func matches(_ query: String, name: String) -> Bool {
        let typed = words(query).filter { $0.count >= 2 }
        guard !typed.isEmpty else { return false }
        var parts = words(name)
        for word in typed {
            guard let index = parts.firstIndex(where: { wordMatches(word, $0) }) else { return false }
            parts.remove(at: index)
        }
        return true
    }

    /// Whether two spellings are one person (word order, case and diacritics ignored).
    static func samePerson(_ a: String, _ b: String) -> Bool {
        let first = key(a)
        return !first.isEmpty && first == key(b)
    }

    /// A meeting's people, in order: named speakers, then Teams participants, then known people its title names.
    /// `known`: every name met in any meeting or voice profile, to find people in a title ("Kampaň – David Beška").
    /// The user (`owner`, "Já") and generic labels are left out; one person appears once. Pure.
    static func people(speakers: [String], participants: [String], title: String, known: [String], owner: String) -> [String] {
        people(speakers: speakers, participants: participants, title: title, knownParts: knownParts(known), owner: owner)
    }

    /// Known names with their folded words (Teams marks dropped), worked out once for all meetings.
    static func knownParts(_ known: [String]) -> [(name: String, parts: [String])] {
        known.map { ($0, words($0).filter { !markerWords.contains($0) }) }.filter { $0.parts.count >= 2 }
    }

    static func people(speakers: [String], participants: [String], title: String,
                       knownParts: [(name: String, parts: [String])], owner: String) -> [String] {
        var found: [String] = []
        func add(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !SpeakerNaming.isGeneric(name), !AppModel.isOwnerName(name, owner: owner),
                  !samePerson(name, owner), words(name).count <= 4,
                  !found.contains(where: { samePerson($0, name) }) else { return }
            found.append(name)
        }
        speakers.forEach(add)
        participants.forEach(add)
        // A known name of two or more words written whole in the title, in either order, word for word
        // ("Jan Hora" is not in "Porada – Jan Horák").
        let titleWords = words(title)
        func contains(_ parts: [String]) -> Bool {
            guard titleWords.count >= parts.count else { return false }
            return (0...(titleWords.count - parts.count)).contains { Array(titleWords[$0..<($0 + parts.count)]) == parts }
        }
        for (name, parts) in knownParts where contains(parts) || contains(parts.reversed()) {
            add(name)
        }
        return found
    }

    /// Everyone over all meetings: `byMeeting` gives each meeting's date and people. Most meetings first, then the
    /// most recent. The spelling shown is one without a Teams mark, the one met most often. Pure.
    static func directory(_ byMeeting: [(date: Date?, people: [String])]) -> [Person] {
        var counts: [String: (meetings: Int, last: Date?, spellings: [String: Int])] = [:]
        for meeting in byMeeting {
            var seen = Set<String>()
            for name in meeting.people {
                let k = key(name)
                guard !k.isEmpty, seen.insert(k).inserted else { continue }
                var entry = counts[k] ?? (0, nil, [:])
                entry.meetings += 1
                if let date = meeting.date, entry.last.map({ date > $0 }) ?? true { entry.last = date }
                entry.spellings[name, default: 0] += 1
                counts[k] = entry
            }
        }
        return counts.values.map { entry in
            let name = entry.spellings.max { a, b in
                if hasMarker(a.key) != hasMarker(b.key) { return hasMarker(a.key) }
                return a.value != b.value ? a.value < b.value : a.key > b.key
            }!.key
            return Person(name: name, meetings: entry.meetings, last: entry.last)
        }
        .sorted {
            if $0.meetings != $1.meetings { return $0.meetings > $1.meetings }
            if $0.last != $1.last { return ($0.last ?? .distantPast) > ($1.last ?? .distantPast) }
            return $0.name < $1.name
        }
    }

    /// People of `directory` the query names, best known first.
    static func matching(_ query: String, in directory: [Person], limit: Int = 6) -> [Person] {
        Array(directory.filter { matches(query, name: $0.name) }.prefix(limit))
    }

    // MARK: - Files

    /// Speakers and participants read from a meeting's files, kept until those files change.
    private static var cache: [URL: (stamp: Date, speakers: [String], participants: [String])] = [:]
    private static let lock = NSLock()

    /// Named speaker labels and Teams participants of a meeting file, from the cache when the files did not change.
    static func sources(of transcript: URL) -> (speakers: [String], participants: [String]) {
        let participantsURL = TeamsParticipants.fileURL(for: transcript)
        let stamp = [transcript, participantsURL].compactMap {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }.max() ?? .distantPast
        lock.lock()
        if let hit = cache[transcript], hit.stamp == stamp {
            lock.unlock()
            return (hit.speakers, hit.participants)
        }
        lock.unlock()
        let text = MeetingSearch.texts(of: transcript).transcript
        let speakers = SpeakerUnify.labels(in: text).filter { !SpeakerNaming.isGeneric($0) && $0 != "Já" }
        let participants = TeamsParticipants.load(for: transcript)
        lock.lock()
        cache[transcript] = (stamp, speakers, participants)
        lock.unlock()
        return (speakers, participants)
    }

    /// The people of every meeting in `meetings` (url, title, date), with the names of all meetings and the voice
    /// profiles as the known names for titles.
    static func index(_ meetings: [(url: URL, title: String, date: Date?)], profiles: [String],
                      owner: String = NSFullUserName()) -> [URL: [String]] {
        let read = meetings.map { (meeting: $0, sources: sources(of: $0.url)) }
        var known = profiles
        for item in read { known += item.sources.speakers + item.sources.participants }
        var seen = Set<String>()
        known = known.filter { seen.insert(key($0)).inserted }
        let parts = knownParts(known)
        var result: [URL: [String]] = [:]
        for item in read {
            result[item.meeting.url] = people(speakers: item.sources.speakers, participants: item.sources.participants,
                                              title: item.meeting.title, knownParts: parts, owner: owner)
        }
        return result
    }
}
