import Foundation

/// Input preparation and deterministic clean-up around a summary written by a small local model.
/// A review of 19 meetings summarized by gemma3:4b (2026-11-24) found the same faults again and again: tasks
/// nobody gave, owners made up or reversed, deadlines that were never said, filler tasks for "Tým", lobby noise
/// promoted to a topic, headings in title case, and the same task in two sections. Each rule below answers one
/// of them and uses only the transcript as evidence, so it can remove or correct, never add.
extension MeetingSummarizer {

    // MARK: - Input

    /// Words of greetings and recognizer noise in a lobby ("Thank you.", "Ciao", "Oh no"). A line made only of
    /// these words carries nothing a summary could use.
    static let fillerWords: Set<String> = [
        "thank", "thanks", "you", "yo", "hello", "hi", "hey", "ciao", "čau", "čaučau", "ahoj", "ahoi", "bye", "okay", "ok",
        "oh", "no", "good", "evening", "morning", "vielen", "dank", "danke", "for", "coming", "so", "yeah", "yes",
        "beep", "los", "chom", "sorry", "um", "uh", "hm", "mhm", "jo", "jj", "nazdar", "tschüss",
        // Backchannel that passed as speech (review of 2026-11-30): "Mm-hmm.", "Uh-huh.", "Yup.", "Cool.", "Aha."
        "mm", "hmm", "huh", "yup", "yep", "cool", "aha"
    ]

    /// At most four words, all greetings or noise.
    static func isFiller(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        return !words.isEmpty && words.count <= 4 && words.allSatisfy { fillerWords.contains($0) }
    }

    /// Transcript lines the model reads, as "Speaker: text": recognizer loops, filler lines, and speakers with
    /// almost nothing left after that (under 40 characters in the whole meeting) are left out, so a label that
    /// only said "Thank you" cannot become a topic or the owner of a task.
    static func meetingLines(_ transcript: String) -> [(speaker: String, text: String)] {
        let pattern = try! Regex<(Substring, Substring, Substring, Substring)>(#"^\*\*(.+?)\*\* _(\d{2,}:\d{2})_: (.*)$"#)
        var lines: [(speaker: String, text: String)] = []
        var recent: [Set<String>] = []
        for line in RuleSummarizer.usableLines(transcript) {
            guard let match = line.firstMatch(of: pattern) else { continue }
            let text = String(match.3).trimmingCharacters(in: .whitespaces)
            if isFiller(text) { continue }
            // Some transcripts have every segment twice (the mic and the call heard the same words): a line of
            // five or more words much like one of the last four is the same speech, and the longer copy stays.
            let words = tokens(text)
            if words.count >= 5, let twin = recent.indices.last(where: { jaccard(recent[$0], words) >= 0.6 }) {
                let index = lines.count - recent.count + twin
                if text.count > lines[index].text.count { lines[index].text = text }
                continue
            }
            lines.append((String(match.1), text))
            recent.append(words)
            if recent.count > 4 { recent.removeFirst() }
        }
        var size: [String: Int] = [:]
        for line in lines { size[line.speaker, default: 0] += line.text.count }
        return lines.filter { (size[$0.speaker] ?? 0) >= 40 }
    }

    /// What the model reads (`meetingLines` without the crumbs of labels that are no clear voice), as "Speaker: text".
    /// Review of 2026-11-30: "Ostatní" and "Osoba N" lines are mostly 1–3 words ("Mm-hmm.", "This is a cool camera."),
    /// and the model made them topics and task owners ("Osoba 1 – Má jasněji formulovat své myšlenky"). So:
    /// - a line of fewer than 4 words under a generic label ("Ostatní", "Osoba N", "Host N") goes;
    /// - a generic label whose lines are mostly short (over 60 % of 3 words or fewer) keeps only lines of 8+ words;
    /// - lines of one speaker in a row are joined (up to `joinedLimit` characters), which saves tokens and keeps sentences whole.
    /// The roman meeting of 2026-11-27 went from 353 lines (21.9k characters) to 145 (18.4k) with every content line kept.
    static func modelLines(_ transcript: String) -> [String] {
        let lines = meetingLines(transcript)
        var total: [String: Int] = [:], short: [String: Int] = [:]
        for line in lines {
            total[line.speaker, default: 0] += 1
            if wordCount(line.text) <= 3 { short[line.speaker, default: 0] += 1 }
        }
        var kept: [(speaker: String, text: String)] = []
        for line in lines {
            if SpeakerNaming.isGeneric(line.speaker) {
                let crumbs = Double(short[line.speaker] ?? 0) / Double(max(1, total[line.speaker] ?? 0)) > 0.6
                if wordCount(line.text) < (crumbs ? 8 : 4) { continue }
            }
            if let last = kept.last, last.speaker == line.speaker, last.text.count + line.text.count < joinedLimit {
                kept[kept.count - 1].text = last.text + " " + line.text
            } else {
                kept.append(line)
            }
        }
        return kept.map { "\($0.speaker): \($0.text)" }
    }

    static let joinedLimit = 600

    private static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count
    }

    // MARK: - Evidence for the clean-up

    /// What the clean-up may rely on: the speech (folded: lower case, no diacritics), the speaker labels,
    /// the invited participants, words that occur in lower case, and the first name of the Mac's user.
    struct Evidence {
        let speech: String
        let speakers: Set<String>
        let participants: Set<String>
        let lowercaseWords: Set<String>
        /// Words the transcript writes with a capital first letter (names, brands, and sentence starts).
        let capitalizedWords: Set<String>
        /// Folded first name of the user ("jiri"), empty when unknown. The user is "Já" in the transcript,
        /// but others call them by name, and the model then writes that name as a second owner.
        let userFirstName: String
        /// Folded first name and surname of the user: a task for "Já" that names the user is a self-reference.
        let userNames: Set<String>
        /// Spelling as the transcript writes a word, by folded form ("vlada" → "Vláďa"), the most frequent one.
        let spelling: [String: String]

        init(lines: [(speaker: String, text: String)], participants: [String], notes: String, userName: String = NSFullUserName()) {
            let raw = lines.map(\.text).joined(separator: "\n") + "\n" + notes
            speech = Self.fold(raw)
            // A label owns tasks only when it said something real (about two sentences in the whole meeting).
            var size: [String: Int] = [:]
            for line in lines { size[Self.fold(line.speaker), default: 0] += line.text.count }
            speakers = Set(size.filter { $0.value >= 150 || $0.key == "ja" }.keys).subtracting(["ostatni"])
            self.participants = Set(participants.map(Self.fold))
            let rawWords = raw.split(whereSeparator: { !$0.isLetter }).map(String.init)
            lowercaseWords = Set(rawWords.filter { $0.first?.isLowercase == true })
            // Participants' names count as written capitalized even when nobody says them.
            capitalizedWords = Set((rawWords + participants.flatMap { $0.split(separator: " ").map(String.init) })
                .filter { $0.first?.isUppercase == true })
            let nameParts = userName.split(whereSeparator: { $0 == " " || $0 == "." }).map { Self.fold(String($0)).filter(\.isLetter) }
            userFirstName = nameParts.first ?? ""
            userNames = Set(nameParts.filter { $0.count >= 3 })
            var counts: [String: [String: Int]] = [:]
            for word in rawWords + lines.flatMap({ $0.speaker.split(separator: " ").map(String.init) }) where word.count >= 3 {
                counts[Self.fold(word), default: [:]][word, default: 0] += 1
            }
            spelling = counts.compactMapValues { $0.max { $0.value < $1.value }?.key }
        }

        /// The name as the transcript spells it, word by word ("Vláda" → "Vláďa"); unchanged when unknown.
        func spelled(_ name: String) -> String {
            name.split(separator: " ").map { word in
                let key = Self.fold(String(word))
                guard let written = spelling[key], written.first?.isUppercase == true else { return String(word) }
                return written
            }.joined(separator: " ")
        }

        static func fold(_ text: String) -> String {
            text.lowercased().folding(options: .diacriticInsensitive, locale: Locale(identifier: "cs_CZ"))
        }

        /// How often `word` (folded) occurs in the speech as a whole word.
        func count(_ word: String) -> Int {
            let key = Self.fold(word)
            guard !key.isEmpty else { return 0 }
            let escaped = NSRegularExpression.escapedPattern(for: key)
            guard let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + escaped + "(?![\\p{L}\\p{N}])") else { return 0 }
            return regex.numberOfMatches(in: speech, range: NSRange(speech.startIndex..., in: speech))
        }
    }

    // MARK: - Clean-up

    /// Words a task for nobody in particular starts with ("Tým – koordinovat…"): such a task was nearly always
    /// filler the model added, not something said in the meeting.
    static let fillerTaskWords: Set<String> = [
        "udrzovat", "koordinovat", "monitorovat", "sledovat", "prozkoumat", "analyzovat", "zajistit", "koordinace",
        "pokracovat", "spolupracovat", "komunikovat", "zvazit", "provest", "navrhnout", "informovat", "zhodnotit"
    ]

    /// Rules applied after `normalized`: next steps in one last section with "- **Owner** – task" bullets,
    /// owners and deadlines checked against the transcript, filler tasks out, repeats out, at most three
    /// overview sentences, headings in sentence case.
    static func cleaned(_ markdown: String, evidence: Evidence) -> String {
        var overview: [String] = []
        var sections: [(heading: String, bullets: [String])] = []
        var tasks: [String] = []
        var inTasks = false
        for original in markdown.components(separatedBy: "\n") {
            let raw = withoutPromptEchoes(original)
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line == "-" { continue }
            if line.hasPrefix("#") {
                let title = headingTitle(line)
                if isTasksHeading(title) {
                    inTasks = true
                } else {
                    inTasks = false
                    sections.append((title, []))
                }
                continue
            }
            if inTasks {
                tasks.append(line)
            } else if let label = line.firstMatch(of: try! Regex(#"^-?\s*(?:\*\*)?Úkoly?\s*:\s*(?:\*\*)?\s*"#)) {
                // "- **Úkol:** Tým – …" inside a topic: a task, it belongs to the next steps.
                tasks.append("- " + line[label.range.upperBound...])
            } else if line.firstMatch(of: try! Regex(#"^-?\s*(?:\*\*)?Termín\s*:"#)) != nil {
                continue
            } else if sections.isEmpty {
                overview.append(line)
            } else {
                sections[sections.count - 1].bullets.append(raw.hasPrefix("  ") ? "  " + line : line)
            }
        }

        // Next steps: owner shape, owners and deadlines checked, filler and repeats out.
        var seenTasks: [Set<String>] = []
        var cleanTasks: [String] = []
        for line in tasks {
            guard var task = parseTask(line) else { continue }
            task.owner = checkedOwner(task.owner, evidence: evidence)
            task.text = withoutUnsaidDeadline(task.text, evidence: evidence)
            let firstWord = Evidence.fold(String(task.text.split(separator: " ").first ?? "")).filter(\.isLetter)
            if task.owner == "Tým", fillerTaskWords.contains(firstWord) { continue }
            if task.text.isEmpty || Evidence.fold(task.text).hasPrefix("zadne ukoly") { continue }
            // Already done in the meeting: a task in the past tense ("Poslal…", "Potvrdila…") or "už běží".
            if isPastTense(firstWord) || Evidence.fold(task.text).contains(try! Regex(#"(?:jiz|uz) (?:probehl|bezi|hotov)"#)) { continue }
            // "Já – potvrdit s Jiřím Novákem": the user given a task with himself.
            let taskWords = Set(tokens(task.text).map { String($0.prefix(4)) })
            if task.owner == "Já", evidence.userNames.contains(where: { $0.count >= 4 && taskWords.contains(String($0.prefix(4))) }) { continue }
            let words = tokens(task.owner + " " + task.text)
            if seenTasks.contains(where: { jaccard($0, words) >= 0.7 }) { continue }
            seenTasks.append(words)
            cleanTasks.append("- **\(task.owner)** – \(task.text)")
        }

        // Topic bullets: no repeat of an earlier bullet or of a task.
        var seenBullets = seenTasks
        var cleanSections: [(heading: String, bullets: [String])] = []
        for section in sections {
            var bullets: [String] = []
            for bullet in section.bullets {
                let words = tokens(bullet)
                if words.count >= 3, seenBullets.contains(where: { jaccard($0, words) >= 0.7 }) { continue }
                seenBullets.append(words)
                bullets.append(bullet.hasPrefix("- ") || bullet.hasPrefix("  - ") ? bullet : "- " + bullet)
            }
            if !bullets.isEmpty { cleanSections.append((sentenceCase(section.heading, evidence: evidence), bullets)) }
        }

        // An overview sentence about the transcript itself ("…kvůli automatickému přepisu plnému chyb") goes.
        let overviewText = overview.joined(separator: " ")
            .replacing(try! Regex(#"^[^.]{0,40}(?:probíral|rozhodl)\w*:\s*"#), with: "")
        var out = sentences(overviewText).filter { sentence in
            let key = Evidence.fold(sentence)
            return !(key.contains("prepis") && (key.contains("rozpozn") || key.contains("chyb")))
        }.prefix(3).joined(separator: " ")
        for section in cleanSections {
            out += "\n\n## " + section.heading + "\n" + section.bullets.joined(separator: "\n")
        }
        out += "\n\n## Další kroky\n" + (cleanTasks.isEmpty ? "- Žádné úkoly nezazněly." : cleanTasks.joined(separator: "\n"))
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Heading text without the marks, a trailing colon, and a layout prefix ("Sekce 2:", "Téma –").
    static func headingTitle(_ line: String) -> String {
        var title = String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        title = title.replacing(try! Regex(#"^(?:Tematická sekce|Tématická sekce|Sekce|Téma)\s*\d*\s*[:–-]\s*"#), with: "")
        if title.hasSuffix(":") { title.removeLast() }
        return title.trimmingCharacters(in: .whitespaces)
    }

    /// "Další kroky", "Další Kroky", "Úkoly", "Akční body", "Úkoly a další kroky".
    static func isTasksHeading(_ title: String) -> Bool {
        let key = Evidence.fold(title).filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces)
        return key.hasPrefix("dalsi krok") || key == "ukoly" || key == "akcni body" || key.hasPrefix("ukoly a dalsi")
    }

    /// Owner and task of one next-step line in any of the shapes a small model writes:
    /// "- **X** – task", "- **X:** task", "- **X** : task", "- **X**: task", "- X – task", "- **Tým** X – task".
    static func parseTask(_ line: String) -> (owner: String, text: String)? {
        var body = line.trimmingCharacters(in: .whitespaces)
        while body.hasPrefix("- ") { body = String(body.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        guard !body.isEmpty else { return nil }
        if body.hasPrefix("**"), let close = body.dropFirst(2).range(of: "**") {
            var owner = String(body[body.index(body.startIndex, offsetBy: 2)..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
            var rest = String(body[close.upperBound...]).trimmingCharacters(in: .whitespaces)
            if owner.hasSuffix(":") { owner.removeLast(); owner = owner.trimmingCharacters(in: .whitespaces) }
            rest = rest.replacing(try! Regex(#"^[:–—-]\s*"#), with: "")
            // "**Tým** Jirko – poslat…": the real owner follows the bold "Tým".
            if owner == "Tým",
               let named = rest.firstMatch(of: try! Regex<(Substring, Substring)>(#"^(\p{Lu}[\p{L}]+(?: \p{Lu}[\p{L}]+)?)\s+[–-]\s+"#)) {
                owner = String(named.1)
                rest = String(rest[named.range.upperBound...])
            }
            return owner.isEmpty ? nil : (owner, rest.trimmingCharacters(in: .whitespaces))
        }
        if let named = body.firstMatch(of: try! Regex(#"^(\p{Lu}[\p{L}]*(?: \p{Lu}?[\p{L}\d]+){0,2})\s*[–:-]\s+"#)),
           body[named.range].count <= 34 {
            let owner = String(body[named.range]).trimmingCharacters(in: CharacterSet(charactersIn: " –:-"))
            return (owner, String(body[named.range.upperBound...]).trimmingCharacters(in: .whitespaces))
        }
        return ("Tým", body)
    }

    /// The owner as the transcript supports it. "Petr & Jitka" is checked name by name. A name is kept when
    /// it is a speaker label, a participant who is named in the speech, or a word said at least twice
    /// (a single mention is often an exercise sentence or a misheard word). A vocative ("Jirko", "Petře")
    /// is turned back to the name; the user's own first name becomes "Já"; anything else becomes "Tým".
    static func checkedOwner(_ owner: String, evidence: Evidence) -> String {
        let parts = owner.components(separatedBy: CharacterSet(charactersIn: "&,/"))
            .flatMap { $0.components(separatedBy: " a ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var owners: [String] = []
        for part in parts {
            let name = checkedName(part, evidence: evidence)
            if !owners.contains(name) { owners.append(name) }
        }
        let named = owners.filter { $0 != "Tým" }
        return named.isEmpty ? "Tým" : named.joined(separator: " & ")
    }

    static func checkedName(_ name: String, evidence: Evidence) -> String {
        let key = Evidence.fold(name)
        if ["tym", "ja"].contains(key) { return key == "ja" ? "Já" : "Tým" }
        // "Ostatní" is everyone on the call side, "Mluvčí (neidentifikovaný)" is no one.
        if key == "ostatni" || key.contains("neidentifik") || key.contains("nezn") { return "Tým" }
        if isUser(key, evidence: evidence) { return "Já" }
        func supported(_ candidate: String) -> Bool {
            let folded = Evidence.fold(candidate)
            if evidence.speakers.contains(folded) { return true }
            // A generic label ("Osoba 21") counts only as a speaker who really spoke, never by being mentioned.
            if folded.hasPrefix("osoba ") || folded.hasPrefix("host ") { return false }
            let said = evidence.count(candidate)
            return said >= 2 || (said >= 1 && evidence.participants.contains(where: { $0.contains(folded) }))
        }
        for candidate in vocativeVariants(name) where supported(candidate) { return evidence.spelled(candidate) }
        if let first = name.split(separator: " ").first.map(String.init), first != name, first.count > 2 {
            if isUser(Evidence.fold(first), evidence: evidence) { return "Já" }
            for candidate in vocativeVariants(first) where supported(candidate) { return evidence.spelled(candidate) }
        }
        return "Tým"
    }

    /// One word that starts like the user's first name and is at most two letters longer ("Jirko", "Jirka"
    /// for Jiří). Not a speaker label of someone else.
    static func isUser(_ folded: String, evidence: Evidence) -> Bool {
        let first = evidence.userFirstName
        guard first.count >= 3, !folded.contains(" "), !evidence.speakers.contains(folded) else { return false }
        return folded.hasPrefix(String(first.prefix(3))) && folded.count <= first.count + 2
    }

    /// The name and its likely nominative when the model declined it: vocative (Jirko → Jirka, Petře → Petr,
    /// Kubo → Kuba), instrumental (Jirkou → Jirka, Hanákem → Hanák), dative (Sokolovi → Sokol, Lucce → Lucka).
    static func vocativeVariants(_ name: String) -> [String] {
        var variants = [name]
        if name.hasSuffix("ře") { variants.append(String(name.dropLast(2)) + "r") }
        if name.hasSuffix("ou") { variants.append(String(name.dropLast(2)) + "a") }
        if name.hasSuffix("ovi") { variants.append(String(name.dropLast(3))) }
        if name.hasSuffix("em") { variants.append(String(name.dropLast(2))) }
        if name.hasSuffix("ce") { variants.append(String(name.dropLast(2)) + "ka") }
        if name.hasSuffix("o") || name.hasSuffix("á") || name.hasSuffix("e") { variants.append(String(name.dropLast()) + "a") }
        if name.hasSuffix("i") { variants.append(String(name.dropLast()) + "a") }
        return variants
    }

    /// Removes a deadline at the end of a task when it was never said in the meeting: "Termín: …",
    /// "– do konce týdne", "do 15. prosince", "během týdne", "– 30 minut", "(s termínem: …)".
    /// The phrase must occur as a whole in the speech; single words like "do" or "týdne" occur anywhere.
    static func withoutUnsaidDeadline(_ text: String, evidence: Evidence) -> String {
        var result = text
        let patterns = [
            #"\s*[(,;.–-]?\s*(?:s termínem|Termín|termín|Deadline|deadline|Lhůta|lhůta)\s*:\s*\*{0,2}([^*)\n]+?)\*{0,2}\)?\.?\s*$"#,
            #"\s*[–,(-]?\s*((?:do konce \p{L}+(?: \p{L}+)?|do \*{0,2}\d+\.? ?\p{L}*\*{0,2}|do (?:pondělí|úterý|středy|čtvrtka|pátku|soboty|neděle|zítřka|zítra|příště)|během \p{L}+(?: \p{L}+)?|\d+\s*(?:minut|dn[ůíy]|týdn\w*|hodin\w*)))\)?\.?\s*$"#
        ]
        for pattern in patterns {
            guard let match = result.firstMatch(of: try! Regex<(Substring, Substring)>(pattern)) else { continue }
            let value = Evidence.fold(String(match.1)).replacingOccurrences(of: "*", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            if value.isEmpty || !evidence.speech.contains(value) {
                result = String(result[..<match.range.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
        }
        return result
    }

    /// Heading words after the first one in lower case ("Product Cards a Jazykové Varianty" →
    /// "Product cards a jazykové varianty"). A word stays capitalized only when the transcript writes it
    /// so and never in lower case (Acme, Teams, a name). Acronyms (Promo, APP3) stay.
    static func sentenceCase(_ heading: String, evidence: Evidence) -> String {
        var words = heading.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        for index in words.indices.dropFirst() {
            let word = words[index]
            let letters = word.filter(\.isLetter)
            guard let first = letters.first, first.isUppercase, letters.dropFirst().contains(where: \.isLowercase),
                  !word.contains(where: \.isNumber) else { continue }
            let lower = word.lowercased()
            // By stem, not exact form: the transcript says "Hanáka", the heading "Hanákem".
            let stem = String(Evidence.fold(letters).prefix(max(4, letters.count - 3)))
            let capitalized = evidence.capitalizedWords.contains { Evidence.fold($0).hasPrefix(stem) }
            let lowercase = evidence.lowercaseWords.contains { Evidence.fold($0).hasPrefix(stem) }
            let name = capitalized && !lowercase
            if !name || commonWords.contains(Evidence.fold(lower).filter(\.isLetter)) {
                words[index] = lower
            }
        }
        return words.joined(separator: " ")
    }

    /// Czech words a small model capitalizes in headings that are never names.
    static let commonWords: Set<String> = ["a", "i", "o", "s", "v", "z", "k", "na", "pro", "do", "od", "po", "pri", "se", "ve", "ze",
                                           "kroky", "dalsi", "planovani", "komunikace", "data", "nabidka", "reseni", "problem", "problemy"]

    /// The first `count` sentences. A full stop after a digit ("23. 11.") does not end a sentence.
    static func firstSentences(_ text: String, count: Int) -> String {
        sentences(text).prefix(count).joined(separator: " ")
    }

    /// The text split into sentences. A full stop after a digit ("23. 11.") does not end a sentence.
    static func sentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let chars = Array(text)
        for (index, char) in chars.enumerated() {
            current.append(char)
            guard ".!?".contains(char) else { continue }
            let previous = index > 0 ? chars[index - 1] : " "
            let next = index + 2 < chars.count ? chars[index + 2] : " "
            let atEnd = index + 1 >= chars.count
            if atEnd || (chars[index + 1] == " " && next.isUppercase && !previous.isNumber) {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            sentences.append(current.trimmingCharacters(in: .whitespaces))
        }
        return sentences
    }

    /// Phrases of the prompt or placeholders a small model copied into a line: "(kdo?)", "do [datum]",
    /// "[jméno]", a trailing "– žádá", "(bez lhůty)", "Žádné termíny neurčeny".
    static func withoutPromptEchoes(_ line: String) -> String {
        var text = line
        for pattern in [#"\s*\(kdo\?\)"#, #"\s*[–-]?\s*do \[[^\]]*\]"#, #"\s*\[[^\]]{1,20}\]"#, #"\s*[–-]\s*žádá\.?\s*$"#,
                        #"\s*\(bez lhůt\w*\)"#, #"\s*[–-]?\s*Žádné termíny neurčen\w*\.?"#] {
            text = text.replacing(try! Regex(pattern), with: "")
        }
        // "– Holub – Holub –": the same owner twice in a row.
        text = text.replacing(try! Regex<(Substring, Substring)>(#"[–-]\s*([\p{L} ]{2,30}?)\s*[–-]\s*\1\s*(?=[–-])"#), with: { "– \($0.1) " })
        return text
    }

    /// A Czech past-tense verb as the first word of a task ("poslal", "potvrdila", "domluvili"): done already.
    /// Nouns that end the same way are excepted.
    static func isPastTense(_ folded: String) -> Bool {
        let exceptions: Set<String> = ["mail", "email", "material", "cil", "model", "profil", "detail", "signal", "portal", "kanal",
                                       "hotel", "panel", "level", "styl", "smysl", "uzel", "dil", "cely", "male", "vale"]
        guard folded.count >= 4, !exceptions.contains(folded) else { return false }
        return folded.firstMatch(of: try! Regex(#"^\p{L}+[aeiouy](?:l|la|li|lo|ly)$"#)) != nil
    }

    /// Words of at least three letters, folded, for the repeat test.
    static func tokens(_ text: String) -> Set<String> {
        Set(Evidence.fold(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 3 })
    }

    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }
}
