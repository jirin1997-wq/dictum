import Foundation

/// Meeting names. Teams names a call after its people ("Bílý, Roman", "Bílý, Roman, Jan Šebek, Horakova, Simona")
/// or its channel ("Meeting in Campaigns"); such a name says nothing about what was discussed, so it gets a topic
/// from the summary: "Black Friday push a title notifikace – Roman Bílý". A name the user typed is never replaced.
///
/// Review of 2026-11-30 (6 meetings, gemma3:4b): a name made from the summary's overview and headings hit the main
/// topic of the whole meeting; a name from the first 3,000 characters of the transcript saw about 5 minutes, often
/// the lobby, and carried recognizer junk ("Kodiak", "MLD4"). The model never follows a case rule, so the case is
/// fixed here.
enum MeetingTitles {
    // MARK: - Origin

    /// Who gave the meeting its name, kept next to the transcript (`<base>.title.json`).
    enum Source: String, Codable {
        /// Typed by the user: never replaced.
        case user
        /// From the transcript right after the meeting; replaced by one from the summary.
        case transcript
        /// From the summary.
        case summary
        /// The subject of the calendar event the meeting was recorded in: the meeting's own name, kept.
        case calendar
    }

    struct Origin: Codable, Equatable {
        var source: Source
        /// The name before it was replaced (the Teams window title), for the record.
        var original: String?
    }

    static func originURL(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("title.json")
    }

    static func origin(of transcript: URL) -> Origin? {
        guard let data = try? Data(contentsOf: originURL(for: transcript)) else { return nil }
        return try? JSONDecoder().decode(Origin.self, from: data)
    }

    static func save(_ origin: Origin, for transcript: URL) {
        guard let data = try? JSONEncoder().encode(origin) else { return }
        try? data.write(to: originURL(for: transcript), options: .atomic)
    }

    /// Origins of the names of meetings saved before origins were kept (2026-11-30). A name different from the one in
    /// the file name was either typed by the user (logged as "[přejmenování] <file>") or made from the transcript.
    /// Only meetings started after `logStart` are judged: an earlier rename may be missing from the log, and such a
    /// name stays as it is. Returns the origins to save, by transcript.
    static func migratedOrigins(meetings: [(url: URL, date: Date, heading: String?)], log: String, logStart: Date) -> [URL: Origin] {
        var renamed = Set<String>()
        for line in log.split(separator: "\n") where line.contains("[přejmenování] ") {
            if let range = line.range(of: "[přejmenování] ") { renamed.insert(String(line[range.upperBound...])) }
        }
        var result: [URL: Origin] = [:]
        for meeting in meetings where meeting.date >= logStart {
            guard let heading = meeting.heading else { continue }
            if renamed.contains(meeting.url.lastPathComponent) {
                result[meeting.url] = Origin(source: .user, original: nil)
            } else if !isFileTitle(heading, of: meeting.url) {
                result[meeting.url] = Origin(source: .transcript, original: nil)
            }
        }
        return result
    }

    /// A name as the file name keeps it: no path separators or colons, at most 60 characters (Notetaker.makeOutputURL).
    static func fileSafe(_ title: String) -> String {
        String(title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").prefix(60))
    }

    /// True when `heading` is the name the meeting started with, as its file name holds it (shortened and made safe).
    static func isFileTitle(_ heading: String, of url: URL) -> Bool {
        guard let file = fileTitle(of: url) else { return false }
        return fileSafe(heading).trimmingCharacters(in: .whitespaces) == file
    }

    /// The name in a file name "schuzka-2026-11-26_17-12 Meeting in Campaigns.md" → "Meeting in Campaigns", nil
    /// when the file has none.
    static func fileTitle(of url: URL) -> String? {
        let base = url.deletingPathExtension().lastPathComponent
        // Imported recordings carry seconds too ("schuzka-2026-11-20_14-03-12 Name").
        guard let range = base.range(of: #"^schuzka-\d{4}-\d{2}-\d{2}_\d{2}-\d{2}(-\d{2})? "#, options: .regularExpression) else { return nil }
        let title = String(base[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : title
    }

    // MARK: - From the calendar

    /// Minutes between the start of a recording and the start of a calendar event for the event to name it without
    /// any other sign (a call joined a little early or late).
    static let calendarStartTolerance: TimeInterval = 15 * 60

    /// The calendar event a recording that started at `start` belongs to, or nil. An event counts when the recording
    /// started between 10 minutes before it and its end. Among those, the one whose subject is the Teams window title
    /// wins; otherwise the online (Teams) event that started closest to the recording, within `calendarStartTolerance`.
    /// So a call of its own made in the middle of a blocked hour ("Focus time", or another meeting) keeps its own name.
    static func calendarEvent(forRecordingAt start: Date, teamsTitle: String?, in events: [CalendarEvent]) -> CalendarEvent? {
        // Time first: the status check folds the title, and applyCalendarTitles asks this on the main thread for every
        // meeting of 60 days against every event in that window (thousands with a long ICS calendar).
        let running = events.filter { event in
            event.start.addingTimeInterval(-600) <= start && start < event.end && !isPlaceholderTitle(event.title)
        }
        if let teamsTitle, !teamsTitle.isEmpty {
            let wanted = TranscriptCleanup.folded(teamsTitle)
            if let same = running.first(where: { TranscriptCleanup.folded($0.title) == wanted }) { return same }
        }
        return running
            .filter { abs($0.start.timeIntervalSince(start)) <= calendarStartTolerance }
            .sorted { (!$0.isOnline ? 1 : 0, abs($0.start.timeIntervalSince(start))) < (!$1.isOnline ? 1 : 0, abs($1.start.timeIntervalSince(start))) }
            .first
    }

    /// Subjects a calendar shows when it is shared with free/busy only (Outlook "Can view when I'm busy"), and the
    /// statuses Outlook shows for them in English and Czech: no name. Compared without case and diacritics.
    static let placeholderTitles: Set<String> = [
        "busy", "free", "tentative", "away", "out of office", "working elsewhere", "private appointment", "private",
        "obsazeno", "volno", "nezávazně", "predbezne", "předběžně", "mimo kancelář", "pracuji jinde", "pracuje jinde",
        "soukromá schůzka", "soukrome", "soukromé"
    ]

    private static let foldedPlaceholders = Set(placeholderTitles.map(foldedStatus))

    private static func foldedStatus(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    static func isPlaceholderTitle(_ title: String) -> Bool {
        let clean = foldedStatus(title)
        return clean.isEmpty || foldedPlaceholders.contains(clean)
    }

    /// Events for "Dnes v kalendáři": meetings only. A free/busy status ("Working elsewhere 09:00") is not a meeting to
    /// record, so it is left out. All-day events never get here: every calendar source drops them by its own flag
    /// (EventKit `isAllDay`, ICS `VALUE=DATE`, Graph `isAllDay`), which is reliable where guessing from times is not.
    static func agenda(_ events: [CalendarEvent]) -> [CalendarEvent] {
        events.filter { !isPlaceholderTitle($0.title) }
    }

    /// The line under the name of the running recording: what it hears. "Teams · Já + druhá strana" once the other
    /// side of a call has been heard on the system audio, "Mikrofon" while only the microphone carries sound.
    static func recordingSource(teams: Bool, otherSide: Bool) -> String {
        let heard = otherSide ? L10n.t("Já + druhá strana") : L10n.t("Mikrofon")
        return teams ? L10n.f("Teams · %@", heard) : heard
    }

    /// A name marked as typed by the user that is really the calendar status a recording started by hand took
    /// ("schuzka-2026-12-03_17-34 Working elsewhere.md" with {"source":"user","original":"Working elsewhere"}): the name
    /// is a status and the same as the one it "replaced", so the user never typed it. A status the user typed over
    /// another name ("Volno" over "Bílý, Roman") stays.
    static func isStatusTakenAsUserName(_ origin: Origin?, heading: String?) -> Bool {
        guard let origin, origin.source == .user, let original = origin.original, isPlaceholderTitle(original),
              !foldedStatus(original).isEmpty else { return false }
        guard let heading else { return true }
        return foldedStatus(heading) == foldedStatus(original)
    }

    /// What to change on a meeting named by a free/busy status. `base`: its file name without ".md"; `heading`: the name in
    /// its transcript; `original`: the name before it was replaced (origin file). `heading` is the new name of the transcript
    /// (the original one when there is a real one, `restored`; otherwise the default "Schůzka", so the summary names it);
    /// `base` the new file name, without the status. Nil when nothing carries a status.
    struct PlaceholderFix: Equatable {
        var heading: String?
        var restored = false
        var base: String?
    }

    /// The one-time repair's decision for one meeting: the fix and the origin it is made under. Nil leaves the meeting
    /// alone. A name the user typed stays, even a status word ("Volno" over "Bílý, Roman"); a status that a manual
    /// start saved as the user's name (`isStatusTakenAsUserName`) is treated as a status from the calendar with no
    /// name before it, so the heading goes back to the default and the file name loses the status.
    static func placeholderRepair(origin: Origin?, heading: String?, base: String) -> (fix: PlaceholderFix, origin: Origin?)? {
        var origin = origin
        if origin?.source == .user {
            let shown = heading ?? fileTitle(of: URL(fileURLWithPath: base + ".md"))
            guard isStatusTakenAsUserName(origin, heading: shown) else { return nil }
            origin = Origin(source: .calendar, original: nil)
        }
        guard let fix = placeholderFix(base: base, heading: heading, original: origin?.original) else { return nil }
        return (fix, origin)
    }

    static func placeholderFix(base: String, heading: String?, original: String?) -> PlaceholderFix? {
        let fileName = fileTitle(of: URL(fileURLWithPath: base + ".md"))
        let headingIsStatus = heading.map(isPlaceholderTitle) ?? false
        let fileIsStatus = fileName.map(isPlaceholderTitle) ?? false
        guard headingIsStatus || fileIsStatus else { return nil }
        let real = original.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { isPlaceholderTitle($0) ? nil : $0 }
        var fix = PlaceholderFix()
        if headingIsStatus {
            fix.heading = real ?? "Schůzka"
            fix.restored = real != nil
        }
        if fileIsStatus, let fileName, base.hasSuffix(" " + fileName) {
            let stamp = String(base.dropLast(fileName.count + 1))
            fix.base = stamp + (real.map { " " + fileSafe($0) } ?? "")
        }
        return fix
    }

    // MARK: - Names that are no topic

    /// "Meeting in Campaigns" → "Campaigns".
    static func channel(of name: String) -> String? {
        guard name.hasPrefix("Meeting in ") else { return nil }
        let channel = name.dropFirst("Meeting in ".count).trimmingCharacters(in: .whitespaces)
        return channel.isEmpty ? nil : channel
    }

    /// The people a name lists, matched to `known` (participants, speaker labels, saved voices), in the spelling of
    /// `known`. "Bílý, Roman" → ["Roman Bílý"]; "Bílý, Roman, Jan Šebek, Horakova, Simona" → three people.
    /// Empty when the name is not a list of known people ("Black Friday", "Atlas CRM weekly").
    static func people(in name: String, known: [String]) -> [String] {
        let items = name.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // Every item is one to three capitalized words of letters: a list of names, not a topic.
        guard !items.isEmpty, items.allSatisfy({ item in
            let words = item.split(separator: " ")
            return (1...3).contains(words.count) && words.allSatisfy { word in
                word.first?.isUppercase == true && word.allSatisfy { $0.isLetter || $0 == "-" || $0 == "." }
            }
        }) else { return [] }
        func find(_ candidate: String) -> String? {
            known.first { TeamsParticipants.isSamePerson($0, candidate) }
        }
        var found: [String] = []
        var unmatched = 0
        var index = 0
        while index < items.count {
            // "Surname, Firstname" as Outlook writes it, then a whole item as it stands.
            if index + 1 < items.count, !items[index].contains(" "), !items[index + 1].contains(" "),
               let person = find(items[index + 1] + " " + items[index]) {
                found.append(person)
                index += 2
                continue
            }
            if let person = find(items[index]) { found.append(person) } else { unmatched += 1 }
            index += 1
        }
        // A topic that merely contains one name ("Kampaň, Roman") is no list of people: every part must be a known
        // person, or at least two parts must be (a group call with one person not known yet).
        return unmatched == 0 || found.count >= 2 ? found : []
    }

    /// True for a Teams name that is no topic: the call's people or a channel.
    static func isNoTopic(_ name: String, known: [String]) -> Bool {
        channel(of: name) != nil || !people(in: name, known: known).isEmpty
    }

    // MARK: - A topic from the model

    /// Words that make no topic on their own ("Optimalizace a aktualizace").
    static let vagueWords: Set<String> = [
        "schuzka", "porada", "hovor", "meeting", "call", "sync", "update", "diskuse", "diskuze", "optimalizace",
        "aktualizace", "projednani", "prehled", "status", "check", "a", "the", "and", "of", "s", "v", "na", "pro"
    ]

    /// A model's answer as a name: one line, no quotes or full stop, at most 8 words; words shouted in capitals made
    /// normal (acronyms of up to 5 characters stay: "SFMC", "APP4"); every word after the first in lower case unless the
    /// transcript writes it as a name; people's names left out; nil when nothing specific is left.
    static func clean(_ raw: String, evidence: MeetingSummarizer.Evidence, people: [String]) -> String? {
        guard var line = raw.split(separator: "\n").first.map(String.init) else { return nil }
        line = line.replacingOccurrences(of: #"^(Název|Title)\s*:\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: " \"'„“‚‘.#*_"))
        var words = line.split(separator: " ").map(String.init).filter { $0 != "·" && $0 != "|" }
        // People's names go only as whole names, in either order ("Roman Bílý", "Bílý Roman"); a word that is just
        // part of a name ("Simona" in "Simona tarify", a room called "Praha") stays.
        let fold = { (word: String) in MeetingSummarizer.Evidence.fold(word).filter { $0.isLetter || $0.isNumber } }
        for person in people {
            let parts = person.split(separator: " ").map { fold(String($0)) }
            guard parts.count >= 2 else { continue }
            for order in [parts, parts.reversed()] {
                var index = 0
                while index + order.count <= words.count {
                    if words[index..<(index + order.count)].map(fold) == order {
                        words.removeSubrange(index..<(index + order.count))
                    } else {
                        index += 1
                    }
                }
            }
        }
        while let first = words.first, [":", "–", "-"].contains(first) || first.hasSuffix(":") && first.count == 1 { words.removeFirst() }
        if let first = words.first, first.hasSuffix(":") { words[0] = String(first.dropLast()) }
        words = words.map { word in
            let letters = word.filter(\.isLetter)
            guard letters.count > 5, letters.allSatisfy(\.isUppercase), !word.contains(where: \.isNumber) else { return word }
            return word.prefix(1) + word.dropFirst().lowercased()
        }
        while let last = words.last, ["a", "and", "–", "-", "s", "v"].contains(last.lowercased()) { words.removeLast() }
        guard !words.isEmpty, words.count <= 8 else { return nil }
        let specific = words.filter { !vagueWords.contains(MeetingSummarizer.Evidence.fold($0).filter { $0.isLetter || $0.isNumber }) }
        guard !specific.isEmpty else { return nil }
        var name = MeetingSummarizer.sentenceCase(words.joined(separator: " "), evidence: evidence)
        // One-letter Czech words ("A", "V", "S") inside a name: sentenceCase leaves words without a lower case letter.
        name = name.split(separator: " ").enumerated().map { index, word in
            index > 0 && ["A", "I", "V", "S", "K", "O", "Z", "U"].contains(String(word)) ? word.lowercased() : String(word)
        }.joined(separator: " ")
        if let first = name.first, first.isLowercase { name = first.uppercased() + name.dropFirst() }
        return String(name.prefix(70))
    }

    /// The new name for a meeting whose current name is `original`: the topic, with the one other person of a call
    /// ("… – Roman Bílý") or the channel ("… (Campaigns)"). A group's people stay in the participants file.
    static func compose(topic: String, original: String?, known: [String]) -> String {
        guard let original else { return topic }
        if let channel = channel(of: original) { return "\(topic) (\(channel))" }
        let listed = people(in: original, known: known)
        if listed.count == 1 { return "\(topic) – \(listed[0])" }
        return topic
    }
}
