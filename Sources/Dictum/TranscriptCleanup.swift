import Foundation

/// Brings a saved transcript up to what new recordings get: recognizer noise out ("ČNKO, ČNKO…"),
/// echo of the others on the microphone channel out ("Já" repeating a remote line), and voices that
/// are clearly the same person under one label.
///
/// The very first version of each file is kept once as `<name>.md.orig` (and `.speakers.json.orig`),
/// so nothing is ever lost, however often this runs.
enum TranscriptCleanup {
    struct Result {
        var noise = 0
        var echo = 0
        var merges: [(from: String, into: String, score: Float)] = []
        var changed: Bool { noise + echo + merges.count > 0 }
    }

    /// Pure part: the text without noise and echo lines, and how many of each were dropped.
    static func clean(_ text: String) -> (text: String, noise: Int, echo: Int) {
        let lines = text.components(separatedBy: "\n")
        var items: [(index: Int, label: String, time: TimeInterval, text: String)] = []
        for (index, line) in lines.enumerated() {
            guard let match = line.firstMatch(of: MeetingMerge.linePattern) else { continue }
            items.append((index, String(match.1), MeetingMerge.seconds(fromClock: String(match.2)), String(match.3)))
        }
        var drop = Set<Int>()
        var noise = 0
        // Whisper's stock lines ("Thank you.") go in a Czech meeting; in an English one they can be meant, except
        // under a label without a voice ("Ostatní", "Osoba N"): those are gaps and silenced microphone, where
        // Whisper writes them on silence (31 such lines in one English call on 2026-11-26).
        let czech = czechShare(items.map(\.text)) >= 0.6
        var rewritten = lines
        for item in items {
            let spoken = withoutSoundTags(item.text)
            let stock = isStockLine(spoken) && (czech || isUnclusteredLabel(item.label))
            if RuleSummarizer.isLooping(item.text) || hasNoWords(spoken) || stock {
                drop.insert(item.index)
                noise += 1
            } else if spoken != item.text, let match = lines[item.index].firstMatch(of: MeetingMerge.linePattern) {
                // "*Loud noise* Okay, let's go." keeps the speech.
                rewritten[item.index] = "**\(match.1)** _\(match.2)_: \(spoken)"
                noise += 1
            }
        }
        // In a Czech meeting (MeetingLanguage), short lines with no sign of Czech under a label that is no real voice are
        // Whisper's hallucinations ("I love you all.", "Thank you. Jesus.", "Good night."): 1,320 of 5,250 lines of the Czech
        // meetings saved by 2026-11-27, nearly all under such labels. Real speakers keep everything, English included.
        // Judged on the lines that stay, so a second run of the cleanup decides the same way as the first.
        if MeetingLanguage.decide(items.filter { !drop.contains($0.index) }.map { withoutSoundTags($0.text) }) == "cs" {
            let junk = junkLabels(items.filter { !drop.contains($0.index) }.map { (label: $0.label, text: withoutSoundTags($0.text)) })
            var previous: (label: String, time: TimeInterval, text: String)?
            for item in items where !drop.contains(item.index) {
                defer { previous = (item.label, item.time, item.text) }
                guard junk.contains(item.label) else { continue }
                let spoken = withoutSoundTags(item.text)
                // The end of a remote speaker's sentence cut off into "Ostatní": the join below puts it back.
                if item.label == "Ostatní", let previous, !isMicLabel(previous.label), previous.label != "Ostatní",
                   item.time - previous.time <= 30, continuesSentence(previous: previous.text, next: spoken) { continue }
                if !MeetingLanguage.hasCzechSign(spoken) && folded(spoken).split(separator: " ").count < junkMaxWords {
                    drop.insert(item.index)
                    noise += 1
                }
            }
        }
        let rest = items.filter { !drop.contains($0.index) }
        // The microphone carries the user and the people in the room ("Osoba N"); copies of the call on it are the loudspeakers.
        let keep = Notetaker.echoFlags(rest.map { (isMe: isMicLabel($0.label), time: $0.time, text: $0.text) })
        var echo = 0
        for (item, kept) in zip(rest, keep) where !kept {
            drop.insert(item.index)
            echo += 1
        }
        let remaining = rest.filter { !drop.contains($0.index) }
        for position in shortEchoes(remaining.map { (label: $0.label, time: $0.time, text: $0.text) }) {
            drop.insert(remaining[position].index)
            echo += 1
        }
        // A sentence cut by a gap: the end of a remote speaker's line landed under "Ostatní" ("…how many messages we"
        // then "or how many"). It goes back to the line it continues.
        let kept = remaining.filter { !drop.contains($0.index) }
        for (position, item) in kept.enumerated() where position > 0 && item.label == "Ostatní" {
            let previous = kept[position - 1]
            guard !isMicLabel(previous.label), previous.label != "Ostatní", !drop.contains(previous.index),
                  item.time - previous.time <= 30,
                  continuesSentence(previous: currentText(rewritten[previous.index]) ?? previous.text, next: withoutSoundTags(item.text)),
                  let match = rewritten[previous.index].firstMatch(of: MeetingMerge.linePattern) else { continue }
            let joined = joinedSentence(String(match.3), withoutSoundTags(item.text))
            rewritten[previous.index] = "**\(match.1)** _\(match.2)_: \(joined)"
            drop.insert(item.index)
            noise += 1
        }
        // Junk inside a line ("…, ČNKO, Google, Google, …"): the speech around it stays, the junk goes.
        var cleanedInside = 0
        for item in items where !drop.contains(item.index) {
            let line = rewritten[item.index]
            guard let match = line.firstMatch(of: MeetingMerge.linePattern) else { continue }
            let before = String(match.3)
            let after = RuleSummarizer.denoise(before)
            guard after != before else { continue }
            cleanedInside += 1
            if after.isEmpty {
                drop.insert(item.index)
            } else {
                rewritten[item.index] = "**\(match.1)** _\(match.2)_: \(after)"
            }
        }
        guard !drop.isEmpty || cleanedInside > 0 || rewritten != lines else { return (text, 0, 0) }
        // Lines cleaned inside are counted as noise too, so the summary of the run shows them.
        noise += cleanedInside
        var out = rewritten.enumerated().filter { !drop.contains($0.offset) }.map(\.element).joined(separator: "\n")
        // A dropped line leaves its blank separator behind; keep one blank line between entries.
        while out.contains("\n\n\n") { out = out.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return (out, noise, echo)
    }

    /// Cleans one transcript file in place (with the one-time backup) and merges same voices.
    @discardableResult
    static func improve(_ url: URL) -> Result {
        var result = Result()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return result }
        backupOnce(url)
        backupOnce(SpeakerSample.sidecarURL(for: url))
        let cleaned = clean(text)
        if cleaned.noise + cleaned.echo > 0 {
            // The `.orig` copy is the very first version; this one keeps the file as it was before this cleanup version
            // (and before the user's own edits since), once.
            let versioned = url.appendingPathExtension("pre-cleanup-V5")
            if !FileManager.default.fileExists(atPath: versioned.path) { try? FileManager.default.copyItem(at: url, to: versioned) }
            do {
                try cleaned.text.write(to: url, atomically: true, encoding: .utf8)
                result.noise = cleaned.noise
                result.echo = cleaned.echo
            } catch {
                Diagnostics.log("čištění", "zápis selhal: \(url.lastPathComponent)")
            }
        }
        // A speaker named after a date or weekday ("Wednesday Nov", from the calendar text) is no person.
        if let current = try? String(contentsOf: url, encoding: .utf8) {
            for label in SpeakerUnify.labels(in: current) where SpeakerUnify.isDateLabel(label) {
                SpeakerUnify.merge(label, into: "Ostatní", transcript: url)
            }
        }
        result.merges = SpeakerUnify.mergeSameVoices(transcript: url)
        if result.changed {
            Diagnostics.log("čištění", "\(url.lastPathComponent): šum \(result.noise), ozvěna \(result.echo), sloučeno hlasů \(result.merges.count)")
        }
        return result
    }

    /// Lines of this many words or more stay even under a junk label: long English can be real (an English text read
    /// out on 2026-11-20).
    static let junkMaxWords = 6

    /// Labels of a Czech meeting that are no real voice: "Ostatní" (the gaps of the call), and an "Osoba N" (a microphone
    /// stretch, where Whisper writes on silenced loudspeakers) with 3+ lines of which under half show any sign of Czech.
    /// Real speakers of the Czech meetings scored 0.77 to 1.00 on Czech, these labels 0.00 to 0.56. "Host N" is a voice
    /// the diarizer heard on the call, so it is never junk.
    static func junkLabels(_ lines: [(label: String, text: String)]) -> Set<String> {
        var total: [String: Int] = [:], czech: [String: Int] = [:]
        for line in lines {
            total[line.label, default: 0] += 1
            if MeetingLanguage.hasCzechSign(line.text) { czech[line.label, default: 0] += 1 }
        }
        var junk: Set<String> = ["Ostatní"]
        for (label, count) in total where label.hasPrefix("Osoba ") && count >= 3 {
            if Double(czech[label] ?? 0) / Double(count) < 0.5 { junk.insert(label) }
        }
        return junk
    }

    /// Labels of the microphone channel: the user and the people in the room.
    static func isMicLabel(_ label: String) -> Bool { label == "Já" || label.hasPrefix("Osoba ") }

    /// Labels with no voice of their own: the gaps of the call ("Ostatní") and microphone stretches the
    /// diarizer gave no cluster ("Osoba N").
    static func isUnclusteredLabel(_ label: String) -> Bool { label == "Ostatní" || label.hasPrefix("Osoba ") }

    /// The text without Whisper's sound descriptions ("*Loud noise*", "[music]", "(laughter)").
    static func withoutSoundTags(_ text: String) -> String {
        var result = text
        for pattern in [#"\*[^*\n]{1,40}\*"#, #"\[[^\]\n]{1,40}\]"#, #"\((?:laughter|laughs|music|applause|noise|silence|smích|hudba)\)"#] {
            result = result.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        result = result.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// The speech of a transcript line, nil when it is not one.
    private static func currentText(_ line: String) -> String? {
        line.firstMatch(of: MeetingMerge.linePattern).map { String($0.3) }
    }

    /// True when `next` goes on with the sentence `previous` left open: no full stop, question or exclamation
    /// mark at its end (or a trailing "…"/"..."), and `next` starts in lower case or with "and/or/but/a/ale".
    static func continuesSentence(previous: String, next: String) -> Bool {
        let end = previous.trimmingCharacters(in: .whitespaces)
        let start = next.trimmingCharacters(in: .whitespaces)
        guard let last = end.last, let first = start.first, first.isLetter else { return false }
        // Backchannel of another person ("yeah", "uh-huh", "jo, thank you") is not the speaker's sentence.
        let words = folded(start).split(separator: " ").map(String.init)
        guard let firstWord = words.first, !assentWords.contains(firstWord),
              words.contains(where: { !assentWords.contains($0) && !stockLines.contains($0) }) else { return false }
        let open = end.hasSuffix("...") || end.hasSuffix("…") || !".?!".contains(last)
        guard open else { return false }
        if first.isLowercase { return true }
        let word = start.split(separator: " ").first.map { folded(String($0)) } ?? ""
        return ["and", "or", "but", "a", "ale", "nebo", "takze"].contains(word) && Notetaker.wordSet(start).count >= 2
    }

    /// Folded words of assent and hesitation that start a backchannel ("yeah", "uh-huh", "jo").
    static let assentWords: Set<String> = [
        "yeah", "yes", "yep", "yup", "ok", "okay", "right", "exactly", "sure", "mhm", "mm", "hmm", "uh", "huh", "um",
        "jo", "ano", "jasne", "presne", "no", "hm", "aha", "dobre", "thank", "thanks"
    ]

    /// "how many messages we..." + "or how many" → "how many messages we or how many".
    /// Words said twice at the seam ("…jak jsi to" + "jak jsi to měl") are kept once.
    static func joinedSentence(_ previous: String, _ next: String) -> String {
        var head = previous.trimmingCharacters(in: .whitespaces)
        while head.hasSuffix(".") || head.hasSuffix("…") { head.removeLast() }
        var tail = next.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
        let headWords = head.split(separator: " ").map { folded(String($0)) }
        for size in stride(from: min(4, tail.count - 1, headWords.count), through: 1, by: -1) where size > 0 {
            if Array(headWords.suffix(size)) == tail.prefix(size).map({ folded($0) }) {
                tail.removeFirst(size)
                break
            }
        }
        return ([head] + tail).joined(separator: " ")
    }

    /// True for a line with no letter and no digit ("-", "...", "- -").
    static func hasNoWords(_ text: String) -> Bool { !text.contains { $0.isLetter || $0.isNumber } }

    /// Lower case, no diacritics, letters and digits only, single spaces: "Určitě, pošlu." → "urcite poslu".
    static func folded(_ text: String) -> String {
        let plain = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "cs_CZ"))
        return String(plain.map { $0.isLetter || $0.isNumber ? $0 : " " }).split(separator: " ").joined(separator: " ")
    }

    /// Whole lines (folded) Whisper writes on silence or noise, or for a short Czech word decoded as English or German
    /// ("díky" → "Thank you."; 248 lines of the saved meetings are exactly "Thank you."), and bare hesitation sounds.
    /// Assent and greetings ("Jo.", "Okay.", "Mhm.", "Čau.", "Bye.") are speech and stay.
    static let stockLines: Set<String> = [
        "thank you", "thank you very much", "thank you so much", "thanks", "you",
        "danke", "danke schon", "vielen dank", "tschuss", "uh", "um", "hmm", "mm"
    ]

    static func isStockLine(_ text: String) -> Bool {
        let key = folded(text)
        guard !key.isEmpty else { return false }
        if stockLines.contains(key) { return true }
        // "Thank you. Thank you. Thank you."
        let words = Set(key.split(separator: " "))
        return words == ["thank", "you"]
    }

    /// Share of the lines with 3+ words that are Czech (a Czech letter, or two common Czech words).
    static func czechShare(_ texts: [String]) -> Double {
        let common: Set<String> = ["je", "to", "no", "tak", "jo", "ale", "ten", "ta", "ze", "se", "na", "v", "a", "i", "do",
                                   "jsem", "jsme", "by", "bych", "ano", "ne", "co", "jak", "ted", "uz", "jen", "tam", "tady"]
        let letters = Set("ěščřžýáíéůúťďňó")
        var long = 0, czech = 0
        for text in texts {
            let words = folded(text).split(separator: " ").map(String.init)
            guard words.count >= 3 else { continue }
            long += 1
            if text.lowercased().contains(where: { letters.contains($0) }) || words.filter({ common.contains($0) }).count >= 2 { czech += 1 }
        }
        return long == 0 ? 0 : Double(czech) / Double(long)
    }

    /// Short lines (under 3 words of 3+ letters) of someone at the microphone other than the user ("Osoba N") that the
    /// other side said within 2 s: the loudspeakers ("Takže" under "Takže...", "OK." under "Okay."), which the 3-word
    /// echo rule cannot see. The user's own short replies stay. Positions in `items` to drop.
    static func shortEchoes(_ items: [(label: String, time: TimeInterval, text: String)]) -> Set<Int> {
        func key(_ text: String) -> String {
            let letters = folded(text).replacingOccurrences(of: " ", with: "")
            return letters == "okay" ? "ok" : letters
        }
        var drop = Set<Int>()
        for (index, mine) in items.enumerated() where mine.label.hasPrefix("Osoba ") && Notetaker.wordSet(mine.text).count < 3 {
            let k = key(mine.text)
            guard !k.isEmpty else { continue }
            if items.contains(where: { !isMicLabel($0.label) && abs($0.time - mine.time) <= 2 && key($0.text) == k }) {
                drop.insert(index)
            }
        }
        return drop
    }

    /// Copies the file to `<file>.orig` unless that copy already exists.
    private static func backupOnce(_ url: URL) {
        let backup = url.appendingPathExtension("orig")
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path), !manager.fileExists(atPath: backup.path) else { return }
        try? manager.copyItem(at: url, to: backup)
    }
}
