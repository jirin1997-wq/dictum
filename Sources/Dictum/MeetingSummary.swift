import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Meeting summaries and names. The local model through Ollama first (see LanguageModel), Claude when the user
/// chose it instead, then Apple's on-device model (FoundationModels), then the rules.
/// Long transcripts are summarised in parts, then the parts are merged with the user's notes.
enum MeetingSummarizer {
    /// Characters of transcript sent to the model per request. The on-device context window is small.
    static let chunkLimit = 4_000

    /// Nil when the model can be used, otherwise a message for the user.
    static func unavailableReason() -> String? {
        guard #available(macOS 26.0, *) else {
            return L10n.t("Souhrn vyžaduje macOS 26 nebo novější.")
        }
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability { return nil }
        return L10n.t("Lokální jazykový model není dostupný. Zapni Apple Intelligence v Nastavení systému.")
        #else
        return L10n.t("Souhrn vyžaduje macOS 26 nebo novější.")
        #endif
    }

    /// Short meeting name (3 to 6 words) from the transcript. Uses the on-device model when available,
    /// otherwise the most frequent topic words. Nil for an empty transcript.
    static func title(transcript: String) async -> String? {
        await ClaudeConnector.ready()
        let lines = modelLines(transcript)
        // The first tenth of a longer meeting is mostly the lobby (greetings, small talk): the name comes from the rest.
        let body = lines.count > 20 ? Array(lines.dropFirst(lines.count / 10)) : lines
        let head = String(body.joined(separator: "\n").prefix(3_000))
        guard !head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return RuleSummarizer.usableLines(transcript).isEmpty ? nil : RuleSummarizer.title(transcript: transcript)
        }
        // Too little speech for a model: it would invent a topic. The rules name it from the words there are.
        guard hasEnoughContent(transcript) else { return RuleSummarizer.title(transcript: transcript) }
        // The local model (Ollama), or Claude when the user chose it. Otherwise Apple's on-device model, then the rules.
        if LanguageModel.isAvailable,
           let answer = try? await LanguageModel.send(system: titleInstructions, user: head + "\n\nNapiš název této schůzky.", maxTokens: 60),
           let name = cleanTitle(answer) {
            return name
        }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), unavailableReason() == nil {
            let session = LanguageModelSession(instructions: titleInstructions)
            if let response = try? await session.respond(to: head), let name = cleanTitle(response.content) {
                return name
            }
        }
        #endif
        return RuleSummarizer.title(transcript: transcript)
    }

    /// A topic name from a finished summary: its overview and headings, without the next steps. The summary has seen
    /// the whole meeting, so the name is about the main topic, not the first minutes. Nil when no model answers or
    /// nothing specific comes back (`MeetingTitles.clean`).
    static func title(summary: String, transcript: String, participants: [String], people: [String]) async -> String? {
        await ClaudeConnector.ready()
        guard LanguageModel.isAvailable else { return nil }
        var parts: [String] = []
        var inSteps = false
        for raw in summary.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                inSteps = line.lowercased().contains("další kroky")
                if !inSteps { parts.append("Téma: " + line.dropFirst(3)) }
            } else if !inSteps, !line.hasPrefix("-"), !line.hasPrefix("_"), !line.hasPrefix("#"), !line.isEmpty, parts.count < 3 {
                parts.append(line)
            }
        }
        guard !parts.isEmpty else { return nil }
        let evidence = Evidence(lines: meetingLines(transcript), participants: participants, notes: summary)
        guard let answer = try? await LanguageModel.send(system: summaryTitleInstructions,
                                                       user: "Souhrn schůzky:\n" + parts.joined(separator: "\n") + "\n\nNapiš název této schůzky.",
                                                       maxTokens: 40, temperature: 0.2) else { return nil }
        return MeetingTitles.clean(answer, evidence: evidence, people: people)
    }

    private static let summaryTitleInstructions = """
    Napiš název schůzky ze souhrnu: 3 až 6 slov česky, hlavní téma celé schůzky, konkrétně (produkt, kampaň, problém, \
    rozhodnutí). Když se probírala dvě hlavní témata, spoj je slovem a. Nepiš jména lidí, datum ani obecná slova jako \
    schůzka, porada, optimalizace, aktualizace, diskuse. Velké písmeno jen na začátku a u vlastních jmen. \
    Bez uvozovek a bez tečky na konci. Odpověz jen názvem.
    """

    private static let titleInstructions = """
    Napiš název schůzky podle jejího obsahu: 3 až 5 slov, česky, konkrétní téma (produkt, projekt, problém, cíl). \
    Nepiš obecná slova jako schůzka, porada, hovor, a nepiš jména lidí ani datum. \
    Bez uvozovek a bez tečky na konci. Vycházej jen z přepisu, který může obsahovat chyby rozpoznání. \
    Odpověz jen názvem.
    """

    static func cleanTitle(_ raw: String) -> String? {
        let line = raw.split(separator: "\n").first.map(String.init) ?? ""
        let cleaned = line
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'„“.#*"))
            .prefix(60)
        return cleaned.isEmpty ? nil : String(cleaned)
    }

    /// What is summarized: a meeting (with next steps and owners) or a video from the "Videa" section, whose summary
    /// has topics only. A video summarized with the meeting prompts came out as "Schůzka se zaměřila…" with the
    /// presenter given tasks (2026-12-08).
    enum Subject {
        case meeting, video
    }

    /// Summary in Markdown: a short overview, sections by topic, next steps with owners (meetings only).
    /// `participants` are the people of the Teams call (empty when unknown); the model uses their names.
    /// For a video, `notes` is the text from its slides, already with its own heading.
    /// The model a summary of `subject` may use when `available` is the app's choice. A video never goes to Claude:
    /// the "Videa" switch promises that everything stays on this Mac, so a video uses Ollama, else Apple's on-device
    /// model or the rules.
    /// An Ollama cloud model counts as off the Mac too (see `OllamaConnector.isCloudModel`).
    static func provider(for subject: Subject, available: LanguageModel.Provider?,
                         ollamaModel: String = OllamaConnector.model) -> LanguageModel.Provider? {
        guard subject == .video else { return available }
        if available == .claude { return nil }
        if available == .ollama, OllamaConnector.isCloudModel(ollamaModel) { return nil }
        return available
    }

    /// `pause` runs before every model request (videos: waits while a recording or dictation runs).
    /// `screenText`: text read from the screens shared in the meeting (`MeetingScreens.summaryText`). It goes to the
    /// final request under its own heading, never as the user's notes, and only to a local model (never Claude or an
    /// Ollama cloud model).
    static func summarize(transcript: String, notes: String, participants: [String] = [],
                          subject: Subject = .meeting, screenText: String = "",
                          pause: (() async throws -> Void)? = nil) async throws -> String {
        let video = subject == .video
        let final = video ? videoFinalInstructions : finalInstructions
        let finalEnd = video ? videoFinalReminder : finalReminder
        let part = video ? videoPartInstructions : partInstructions
        let partEnd = video ? videoPartReminder : partReminder
        guard hasEnoughContent(transcript) else {
            throw RuleSummarizer.usableLines(transcript).isEmpty ? Failure.empty : Failure.tooShort
        }
        if !video { await ClaudeConnector.ready() }
        if provider(for: subject, available: LanguageModel.provider) != nil {
            // Invited people need not be the speakers, and need not have come: said so, or the model gives them speech.
            // Every name in one spelling, the one with diacritics: Teams writes "Adam Tkac", the transcript "Adam Tkáč".
            let names = participants + SpeakerUnify.labels(in: transcript).filter { !SpeakerNaming.isGeneric($0) && $0 != "Já" }
                + SpeakerProfile.load().map(\.name)
            var seen = Set<String>()
            let invited = participants.map { NameSpelling.spelled($0, among: names) }.filter { seen.insert(NameSpelling.fold($0)).inserted }
            let people = invited.isEmpty ? ""
                : "Pozvaní účastníci (nemusí odpovídat mluvčím v přepisu a nemusí být přítomni): " + invited.joined(separator: ", ") + ".\n"
            let speech = meetingLines(transcript)
            let lines = modelLines(transcript)
            guard !lines.isEmpty else { throw Failure.tooShort }
            let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            // Text of colleagues' shared screens stays on the Mac: sent to the local model only, like videos.
            let screensLocal = provider(for: .video, available: LanguageModel.provider) != nil
            let trimmedScreens = video || !screensLocal ? "" : screenText.trimmingCharacters(in: .whitespacesAndNewlines)
            let screensPart = trimmedScreens.isEmpty ? ""
                : "\n\nText ze sdílené obrazovky (snímky během schůzky, doplněk k řeči; přesná čísla a názvy opiš z něj, "
                    + "nejsou to poznámky uživatele):\n" + trimmedScreens
            let notesPart = (trimmedNotes.isEmpty ? "" : (video ? "\n\n" : "\n\nMoje poznámky:\n") + trimmedNotes) + screensPart
            // One request whenever the meeting fits (review of 2026-11-30: one pass named topics and owners far better
            // than parts merged afterwards); longer meetings go in even parts.
            let total = lines.reduce(0) { $0 + $1.count + 1 }
            let chunks = LanguageModel.summaryChunkLimit.map { limit in
                total <= OllamaConnector.summarySinglePassLimit ? [lines] : chunked(lines, limit: evenLimit(lines, limit: limit))
            } ?? [lines]
            // Not the screen text: names on call tiles would count as said in the meeting.
            let evidence = Evidence(lines: speech, participants: participants, notes: trimmedNotes)
            // A video's requests go to the local model only (see `provider(for:available:)`).
            func ask(_ system: String, _ user: String, maxTokens: Int) async throws -> String {
                try await pause?()
                if video { return try await OllamaConnector.send(system: system, user: user, maxTokens: maxTokens, temperature: 0.2) }
                // Screen text only to the local model, checked right before sending (the model may have changed
                // while the parts were summarized); otherwise the request goes without it.
                if !screensPart.isEmpty, user.contains(screensPart) {
                    if provider(for: .video, available: LanguageModel.provider) == .ollama {
                        return try await OllamaConnector.send(system: system, user: user, maxTokens: maxTokens, temperature: 0.2)
                    }
                    let without = user.replacingOccurrences(of: screensPart, with: "")
                    return try await LanguageModel.send(system: system, user: without, maxTokens: maxTokens, temperature: 0.2)
                }
                return try await LanguageModel.send(system: system, user: user, maxTokens: maxTokens, temperature: 0.2)
            }
            func finish(_ answer: String) -> String {
                let summary = NameSpelling.respelled(cleaned(normalized(answer), evidence: evidence), names: names)
                return video ? withoutNextSteps(summary) : summary
            }
            if chunks.count <= 1 {
                // The whole meeting fits one request: the summary straight from the transcript.
                return finish(try await ask(final,
                                            people + (video ? "Přepis videa:\n" : "Přepis schůzky:\n") + lines.joined(separator: "\n") + notesPart + finalEnd,
                                            maxTokens: 3_000))
            }
            // Long meeting on the local model: bullet points per part first, then one summary from them.
            var partNotes: [String] = []
            for (index, chunk) in chunks.enumerated() {
                let note = try await ask(part, people + chunk.joined(separator: "\n") + partEnd, maxTokens: 1_200)
                Diagnostics.log("souhrn", "část \(index + 1)/\(chunks.count): vstup \(chunk.joined(separator: "\n").count) znaků, výpis \(note.count)")
                partNotes.append("Část \(index + 1) z \(chunks.count):\n" + note)
            }
            return finish(try await ask(final,
                                        people + (video ? "Výpisy z částí videa, v pořadí:\n" : "Výpisy z částí schůzky, v pořadí:\n")
                                            + partNotes.joined(separator: "\n---\n") + notesPart + finalEnd,
                                        maxTokens: 3_000))
        }
        if unavailableReason() != nil {
            let summary = RuleSummarizer.make(transcript: transcript, notes: notes, participants: participants)
            return video ? withoutNextSteps(summary) : summary
        }
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            let rules = RuleSummarizer.make(transcript: transcript, notes: notes, participants: participants)
            return video ? withoutNextSteps(rules) : rules
        }
        let lines = RuleSummarizer.usableLines(transcript)
        guard !lines.isEmpty else { throw Failure.empty }

        let people = participants.isEmpty ? "" : "Účastníci schůzky: " + participants.joined(separator: ", ") + ".\n"

        // Part 1: bullet points for each part of the transcript, with the speakers named.
        var partNotes: [String] = []
        for chunk in chunked(lines, limit: chunkLimit) {
            try await pause?()
            let session = LanguageModelSession(instructions: part)
            let response = try await session.respond(to: people + chunk.joined(separator: "\n"))
            partNotes.append(response.content)
        }

        // Part 2: one summary from the bullet points and the user's own notes.
        var prompt = people + (video ? "Výpisy z částí videa:\n" : "Výpisy z částí schůzky:\n") + partNotes.joined(separator: "\n---\n")
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            prompt += (video ? "\n\n" : "\n\nMoje poznámky:\n") + trimmedNotes
        }
        try await pause?()
        let session = LanguageModelSession(instructions: final)
        let response = try await session.respond(to: prompt)
        return video ? withoutNextSteps(response.content) : response.content
        #else
        let rules = RuleSummarizer.make(transcript: transcript, notes: notes, participants: participants)
        return video ? withoutNextSteps(rules) : rules
        #endif
    }

    /// Characters of speech below which a meeting gets no summary. A microphone test or a lobby with
    /// "Thank you. Ciao" gave a small model nothing to work with, and it made up a whole meeting.
    static let minimumCharacters = 400

    /// The transcript has enough speech (outside recognizer noise) for a summary and a name.
    static func hasEnoughContent(_ transcript: String) -> Bool {
        meetingLines(transcript).reduce(0) { $0 + $1.text.count } >= minimumCharacters
    }

    enum Failure: LocalizedError {
        case unavailable(String)
        case empty
        case tooShort

        var errorDescription: String? {
            switch self {
            case .unavailable(let message): return message
            case .empty: return L10n.t("Přepis je prázdný.")
            case .tooShort: return L10n.t("Přepis je na souhrn moc krátký.")
            }
        }
    }

    // Prompts for a small model: no example names and no placeholder words, because it copies them into
    // the summary ("Jméno", "Sekce", "Odrážka 3", "Termín: neurčitý" and "Petr Novák" all came back verbatim).

    private static let partInstructions = """
    Z úseku přepisu vypiš česky nejvýš 12 krátkých odrážek: každé probírané téma aspoň jednou, padlá čísla \
    i s tím, k čemu patří, rozhodnutí a úkoly. Úkol má ten, kdo řekl, že něco udělá, nebo ten, komu druhý řekl, \
    ať to udělá; jeho jméno nebo štítek mluvčího opiš přesně z přepisu, a jen když to z textu jasně plyne. \
    Co už někdo udělal, napiš jako fakt, ne jako úkol. Čísla, data a jména opiš přesně. \
    Zachovej zápor a směr (kdo komu co). Pozdravy, šum a cizojazyčné útržky vynech. Nic si nevymýšlej.
    """

    private static let videoPartInstructions = """
    Z úseku přepisu videa vypiš česky nejvýš 12 krátkých odrážek: každé téma, které video probírá, aspoň jednou, \
    postupy a kroky, padlá čísla i s tím, k čemu patří, a doporučení. Čísla, názvy a jména opiš přesně. \
    Zachovej zápor. Pozdravy, výzvy k odběru, reklamu, šum a cizojazyčné útržky vynech. Nic si nevymýšlej.
    """

    private static let videoPartReminder = "\n\nTeď vypiš odrážky podle pokynů: témata, postupy, čísla a doporučení z videa."

    private static let videoFinalInstructions = """
    Z přepisu videa (nebo výpisů z jeho částí) a z textu na jeho slidech napiš česky souhrn v Markdownu. \
    Přepis má chyby rozpoznání řeči: co nedává smysl, vynech a nehádej. O kvalitě přepisu nepiš. \
    Je to video, ne schůzka: nepiš o schůzce, účastnících ani úkolech. \
    Začni dvěma nebo třemi větami bez nadpisu a bez úvodního štítku: o čem video je a jaká hlavní témata \
    v něm zazní, v pořadí od začátku do konce. \
    Pak tři až šest nadpisů ## s názvem tématu, velké písmeno jen na začátku a u vlastních jmen. \
    Témata ber ze začátku, středu i konce videa. \
    Pod nimi odrážky "- ", každá jedna věta s faktem, postupem, číslem nebo doporučením z videa. \
    Text na slidech je doplněk k řeči: přesná čísla a názvy opiš z něj. \
    Reklamu a výzvy k odběru vynech. Každý fakt jen jednou. Nic si nevymýšlej.
    """

    private static let videoFinalReminder = """


    Teď napiš souhrn podle pokynů: dvě nebo tři věty o tom, o čem video je, pak tři až šest nadpisů ## s tématy \
    z celého videa a pod nimi odrážky. Bez úkolů a bez nadpisu Další kroky.
    """

    /// A video summary without the "Další kroky" section the meeting cleanup always ends with.
    static func withoutNextSteps(_ markdown: String) -> String {
        var out: [String] = []
        var skipping = false
        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") { skipping = isTasksHeading(headingTitle(trimmed)) }
            if !skipping { out.append(line) }
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Repeated after the transcript: with the instructions only before 10 000 tokens of transcript, a small
    /// model forgets them by the time it writes.
    /// No "for whom" here: part notes shaped as "owner – task – for whom" were copied into every topic bullet (2026-11-30).
    private static let partReminder = "\n\nTeď vypiš odrážky podle pokynů: témata, čísla, rozhodnutí a úkoly s tím, kdo je udělá."

    private static let finalInstructions = """
    Z přepisu schůzky (nebo výpisů z jeho částí) a z poznámek napiš česky souhrn v Markdownu. \
    Přepis má chyby rozpoznání řeči: co nedává smysl, vynech a nehádej. O kvalitě přepisu nepiš. \
    Mluvčí Já nahrával schůzku. Lidi označuj jen jménem nebo štítkem mluvčího přesně tak, jak stojí v přepisu; \
    jiná označení si nevymýšlej. Kdo je jen zmíněný, na schůzce nebyl. \
    Začni dvěma nebo třemi větami bez nadpisu a bez úvodního štítku: o jaké setkání šlo a jaká hlavní témata \
    zazněla, v pořadí od začátku do konce. Slova rozhodli, dohodli nebo rozhodnutí použij, jen když to někdo \
    na schůzce výslovně řekl. \
    Pak dva až pět nadpisů ## s názvem probíraného tématu, velké písmeno jen na začátku a u vlastních jmen. \
    Témata ber ze začátku, středu i konce schůzky. \
    Pod nimi odrážky "- ", každá jedna věta s faktem, číslem nebo dohodou. V těchto odrážkách nepiš, kdo co udělá. \
    Na konec nadpis ## Další kroky. Patří sem jen úkol, který na schůzce někdo výslovně dostal nebo si sám vzal. \
    Odrážka začne tučně jménem nebo štítkem toho, kdo úkol udělá, pak " – " a úkol. \
    Úkol má ten, kdo řekl, že něco udělá. Když někdo druhému řekne, ať něco pošle, udělá nebo přinese, \
    úkol má ten druhý, ne ten, kdo to řekl. Co někdo už během schůzky udělal nebo řekl, není úkol. Nápad také ne. \
    Lhůtu připiš jen tehdy, když ji někdo u téhož úkolu vyslovil; jinak za úkol nepiš nic dalšího. \
    Když žádný úkol nezazněl, napiš jedinou odrážku: - Žádné úkoly nezazněly. \
    Zachovej zápor a směr: kdo komu co dal, kdo co chce, co platí a co ne. \
    Číslo nebo událost z jiného případu, z minulosti nebo o jiném člověku nepřipisuj hlavnímu tématu; \
    když nevíš, k čemu číslo patří, vynech ho. Každý fakt jen jednou. Nic si nevymýšlej. Poznámky uživatele mají přednost.
    """

    private static let finalReminder = """


    Teď napiš souhrn podle pokynů: dvě nebo tři věty, dva až pět nadpisů ## s tématy z celé schůzky, \
    na konci ## Další kroky jen s úkoly, které někdo výslovně dostal nebo slíbil; každá odrážka začne tučně \
    jménem toho, kdo úkol udělá.
    """

    /// Brings a summary from a small model to the shape the summary view reads: no heading above the overview
    /// ("## Shrnutí schůzky"), bullets as "- " (also "*   " and "•"), and a line that starts with a bold name
    /// inside a section turned into a bullet. Indented sub-bullets keep two spaces.
    static func normalized(_ markdown: String) -> String {
        var lines = markdown.components(separatedBy: "\n")
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let heading = lines[first].trimmingCharacters(in: .whitespaces)
            let folded = heading.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            if heading.hasPrefix("#") || (heading.hasSuffix(":") && heading.count < 40),
               folded.contains("shrnut") || folded.contains("souhrn") {
                lines.remove(at: first)
            }
        }
        // A heading that only names the layout ("## Sekce") goes; topics put one level down under it come up.
        let layoutWords: Set<String> = ["sekce", "sekce:", "témata", "témata:", "témata schůzky", "témata schůzky:", "sections",
                                        "tematické sekce", "tematické sekce:", "tématické sekce", "tématické sekce:",
                                        "úkoly a témata", "úkoly a témata:", "témata a úkoly", "témata a úkoly:"]
        let before = lines.count
        lines.removeAll { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("#") && layoutWords.contains(trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased())
        }
        if lines.count < before || !lines.contains(where: { $0.hasPrefix("## ") }) {
            lines = lines.map { $0.hasPrefix("### ") ? String($0.dropFirst()) : $0 }
        }
        // Labels about the layout itself: a bold "**Shrnutí (2–3 věty)**" line, "Zde je shrnutí…:".
        lines.removeAll { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let folded = trimmed.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            let boldLabel = trimmed.hasPrefix("**") && trimmed.hasSuffix("**") && trimmed.count < 40
            return (boldLabel && folded.contains("shrnut")) || (folded.hasPrefix("zde je") && trimmed.hasSuffix(":"))
        }
        var inSection = false
        let out = lines.map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                inSection = true
                // "## Další kroky:" → "## Další kroky"; "### Téma (5–7 sekcí)" → "### Téma".
                var heading = trimmed.hasSuffix(":") ? String(trimmed.dropLast()) : trimmed
                heading = heading.replacing(try! Regex(#"\s*\(\d+\s*[–-]\s*\d+[^)]*\)"#), with: "")
                return heading
            }
            // "…a úkolů: Zde je shrnutí klíčových bodů a úkolů:" at the end of the overview.
            if !inSection, let range = trimmed.range(of: " Zde je ", options: .backwards), trimmed.hasSuffix(":") {
                return String(trimmed[..<range.lowerBound])
            }
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count >= 2 ? "  " : ""
            for marker in ["* ", "• ", "+ "] where trimmed.hasPrefix(marker) {
                return indent + "- " + trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            }
            if trimmed.hasPrefix("- ") {
                return indent + "- " + trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            }
            if inSection, trimmed.hasPrefix("**") { return "- " + trimmed }
            return line
        }
        // Words copied from the instructions: "**Odrážka 3:**" before a bullet, "Termín: neurčitý" after a task.
        let label = try! Regex(#"^(\s*- )\*\*(?:Odrážka|Bullet)\s*\d*:?\*\*:?\s*"#)
        let noDeadline = try! Regex(#"\s*[(.,;–-]?\s*(?:Termín|Deadline|deadline|termín)\s*:?\s*(?:neurčit\w*|neurčen\w*|neznám\w*|není\s+uveden\w*)\.?\)?"#)
        let cleaned = out.map { line in
            line.replacing(label, with: { "\($0.output[1].substring ?? "- ")" })
                .replacing(noDeadline, with: "")
        }
        // A small model can repeat a bullet many times: each bullet stays once (compared without spaces and case).
        var seen: Set<String> = []
        let unique = cleaned.filter { line in
            guard line.trimmingCharacters(in: .whitespaces).hasPrefix("- ") else { return true }
            let key = line.lowercased().filter { !$0.isWhitespace }
            return seen.insert(key).inserted
        }
        return unique.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A transcript line as the model reads it: "Jan Novák: text". The bold marks and the time go: they cost
    /// tokens, and a small model copies the times into the summary.
    static func plainLine(_ line: String) -> String {
        guard let match = line.firstMatch(of: try! Regex<(Substring, Substring, Substring, Substring)>(#"^\*\*(.+?)\*\* _(\d{2,}:\d{2})_: (.*)$"#)) else { return line }
        return "\(match.1): \(match.3)"
    }

    /// Part size that splits the lines into equal parts, none over `limit`: 67 000 characters with a limit
    /// of 60 000 give two parts of about 34 000, not 60 000 and 7 000.
    static func evenLimit(_ lines: [String], limit: Int) -> Int {
        let total = lines.reduce(0) { $0 + $1.count + 1 }
        let parts = max(1, Int((Double(total) / Double(limit)).rounded(.up)))
        return min(limit, total / parts + 200)
    }

    /// Groups lines into blocks of at most `limit` characters, keeping line order.
    static func chunked(_ lines: [String], limit: Int) -> [[String]] {
        var blocks: [[String]] = []
        var current: [String] = []
        var size = 0
        for line in lines {
            if size + line.count > limit, !current.isEmpty {
                blocks.append(current)
                current = []
                size = 0
            }
            current.append(line)
            size += line.count + 1
        }
        if !current.isEmpty { blocks.append(current) }
        return blocks
    }
}

extension RuleSummarizer {
    /// Transcript lines with speech. ASR loops ("ČNKO, ČNKO, ČNKO…") and known hallucinations are dropped,
    /// so they cannot become the topic of a meeting or a summary.
    static func usableLines(_ transcript: String) -> [String] {
        transcript.split(separator: "\n", omittingEmptySubsequences: true).map(String.init).filter { line in
            guard line.hasPrefix("**"), let colon = line.range(of: "_: ") else { return false }
            return !isLooping(String(line[colon.upperBound...]))
        }
    }

    /// Removes recognizer junk from inside a text, keeping the speech around it.
    /// Runs of one token repeated ("Google, Google, Google") collapse to one. Czech junk tokens made of
    /// letters that never form Czech words ("ČNKO", "čNK", "ČK", "ČR") go out. Empty when nothing is left.
    static func denoise(_ text: String) -> String {
        let junkLetters = Set("čČnNkKoOrRžŽ")
        func isJunk(_ token: String) -> Bool {
            let letters = token.filter(\.isLetter)
            guard letters.count >= 2, letters.contains(where: { $0 == "č" || $0 == "Č" || $0 == "ž" || $0 == "Ž" }) else { return false }
            return letters.allSatisfy { junkLetters.contains($0) }
        }
        var tokens = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        tokens = tokens.filter { !isJunk($0.trimmingCharacters(in: .punctuationCharacters)) }
        var out: [String] = []
        for token in tokens {
            let key = token.trimmingCharacters(in: .punctuationCharacters).lowercased()
            if let last = out.last, !key.isEmpty,
               last.trimmingCharacters(in: .punctuationCharacters).lowercased() == key {
                // Same word again: keep the first, drop the repeat (the run is noise, one copy is enough).
                continue
            }
            out.append(token)
        }
        return out.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True for noise from the recognizer: a known hallucination, a text mostly made of one repeated word,
    /// or text that compresses far better than speech does (Whisper uses the same test, threshold 2.4).
    static func isLooping(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter })
        if Notetaker.isHallucination(text) { return true }
        if text.utf8.count >= 60, compressionRatio(text) > 2.4 { return true }
        guard words.count >= 6 else { return false }
        return Double(Set(words).count) / Double(words.count) < 0.4
    }

    /// Size of the text divided by its zlib-compressed size. Speech is about 1; repeated text is well above 2.
    static func compressionRatio(_ text: String) -> Double {
        let raw = Data(text.utf8)
        guard !raw.isEmpty, let packed = try? (raw as NSData).compressed(using: .zlib), (packed as NSData).length > 0 else { return 1 }
        return Double(raw.count) / Double((packed as NSData).length)
    }

    /// Three most frequent topic words that come up in at least two lines, e.g. "Eshop · Newsletter · Kampaň".
    /// Nil when none is found.
    static func title(transcript: String) -> String? {
        var words: [String: Int] = [:]
        for raw in usableLines(transcript) where raw.hasPrefix("**") {
            guard let colon = raw.range(of: "_: ") else { continue }
            let text = raw[colon.upperBound...].lowercased()
            // Each word counts once per line, so one repeated sentence cannot make a topic.
            let lineWords = Set(text.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 5 })
            for key in lineWords where !stop.contains(key) {
                words[key, default: 0] += 1
            }
        }
        // In a long meeting a topic comes back in several lines; short texts keep single mentions.
        let minimum = usableLines(transcript).count >= 4 ? 2 : 1
        words = words.filter { $0.value >= minimum }
        let top = words.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(3)
            .map { $0.key.prefix(1).uppercased() + $0.key.dropFirst() }
        return top.isEmpty ? nil : top.joined(separator: " · ")
    }
}

/// Summary without a language model: speakers, frequent words, and lines that look like decisions or tasks.
/// Used when Apple Intelligence is off or the Mac is older than macOS 26.
enum RuleSummarizer {
    /// Decisions: the group agreed or confirmed something. Matched in lower case.
    static let decisionCues = [
        "rozhodl", "rozhodn", "dohodl", "odsouhlas", "potvrdi", "schvál", "decided", "agreed", "approved"
    ]

    /// First-person promise or obligation. The speaker of such a line owns the task.
    /// Whole words only, so "domluvíme" does not match "domluvím".
    static let ownCues = [
        "musím", "udělám", "uděláme", "pošlu", "pošleme", "připravím", "připravíme", "zařídím", "domluvím",
        "ozvu", "napíšu", "zkontroluju", "zkontroluji", "dodám", "dodáme", "ověřím", "ověříme",
        "potřebuju", "měl bych", "měla bych", "i will"
    ]

    /// Obligations and plans said about the group, with no named owner. Whole words only.
    static let groupCues = [
        "musíme", "musí", "potřebujeme", "měli bychom", "je potřeba", "úkol", "úkoly", "action", "todo",
        "next step", "we need", "deadline"
    ]

    /// Deadline phrases, shown next to a task when one is said. Whole words only.
    static let deadlines = [
        "zítra", "příští týden", "do pátku", "do pondělí", "do úterý", "do středy", "do čtvrtka", "do konce"
    ]

    /// True when the phrase occurs as whole words in the text, e.g. "musím" but not "musíme".
    static func hasPhrase(_ phrase: String, in text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ")
        return (" " + words + " ").contains(" " + phrase + " ")
    }

    /// Frequent words that carry no topic.
    static let stop: Set<String> = [
        "který", "která", "které", "tohle", "tenhle", "takže", "protože", "nebo", "jestli", "když",
        "taky", "ještě", "něco", "všechno", "hodně", "vlastně", "tady", "tamhle", "budeme", "budou",
        "jsme", "jsem", "není", "může", "musí", "about", "there", "would", "their", "which", "where",
        "going", "really", "think", "thing", "because",
        "třeba", "nevím", "jenom", "prostě", "nějak", "potom", "dobrý", "dobře", "dělat", "vlastně",
        "hele", "jakoby", "takhle", "tohle", "tamhle", "pořád", "zrovna", "fakt", "teda", "vono",
        "všechno", "všichni", "někdo", "nějaký", "nějaká", "bychom", "bychom", "pojďme", "říkám",
        "říkal", "říkala", "vidíš", "víš", "chci", "chtěl", "chtěli", "možná", "potřebuju",
        // Filler and discourse words that the first version of the title picked up ("Myslím · Přesně · Zároveň").
        "myslím", "myslim", "přesně", "zároveň", "takže", "hele", "jasně", "rozumím", "přece", "určitě", "dobře",
        "asi", "trochu", "zkrátka", "konkrétně", "vlastně", "tohle", "ten", "něco", "nějaké", "nějakej", "prostě",
        "jakože", "jako", "pokud", "protože", "kdyby", "vidím", "vidíme", "mluvím", "mluvíme", "říkám", "chápu"
    ]

    static func make(transcript: String, notes: String, participants: [String] = []) -> String {
        var speakers: [String: Int] = [:]
        var order: [String] = []
        var lastTime = ""
        var words: [String: Int] = [:]
        var decisions: [String] = []
        var tasks: [String] = []
        var seen = Set<String>()

        for raw in usableLines(transcript) where raw.hasPrefix("**") {
            let line = raw
            let nameStart = line.index(line.startIndex, offsetBy: 2)
            guard let nameEnd = line.range(of: "**", range: nameStart..<line.endIndex) else { continue }
            let speaker = String(line[nameStart..<nameEnd.lowerBound])
            let rest = line[nameEnd.upperBound...]
            guard let colon = rest.range(of: "_: ") else { continue }
            let time = rest[..<colon.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " _"))
            let text = String(rest[colon.upperBound...])

            if speakers[speaker] == nil { order.append(speaker) }
            speakers[speaker, default: 0] += 1
            lastTime = time

            for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) where word.count >= 5 {
                let key = String(word)
                if !stop.contains(key) { words[key, default: 0] += 1 }
            }
            let lower = text.lowercased()
            // Short quote, at least four words, and no repeat of a line already kept.
            let quote = text.count > 160 ? String(text.prefix(160)) + "…" : text
            let key = String(lower.prefix(60))
            guard text.split(separator: " ").count >= 4, !seen.contains(key) else { continue }

            if decisionCues.contains(where: { lower.contains($0) }) {
                decisions.append("- **\(speaker)** \(time): \(quote)")
                seen.insert(key)
            } else if (ownCues + groupCues).contains(where: { hasPhrase($0, in: text) }) {
                // Only a first-person promise from a named speaker gives an owner. Remote speakers are not named.
                let owns = ownCues.contains { hasPhrase($0, in: text) } && speaker != "Ostatní" && !speaker.hasPrefix("Host")
                var item = "- **\(owns ? speaker : "Neurčeno")** – \(quote)"
                if let due = deadlines.first(where: { hasPhrase($0, in: text) }) { item += " (termín: \(due))" }
                tasks.append(item)
                seen.insert(key)
            }
        }

        var out = "## Shrnutí\n"
        if let topic = title(transcript: transcript) { out += "- Téma: \(topic)\n" }
        if !participants.isEmpty {
            out += "- Účastníci z Teams: **" + participants.joined(separator: "**, **") + "**\n"
        }
        out += "- Mluvčí: " + order.map { "**\($0)** (\(speakers[$0] ?? 0) replik)" }.joined(separator: ", ") + "\n"
        if !lastTime.isEmpty { out += "- Délka: přibližně \(lastTime)\n" }
        let top = words.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(8).map { $0.key }
        if !top.isEmpty { out += "- Časté výrazy: " + top.joined(separator: ", ") + "\n" }

        out += "\n## Rozhodnutí\n"
        out += decisions.isEmpty ? "- Výslovné rozhodnutí jsem nenašel.\n" : decisions.prefix(10).joined(separator: "\n") + "\n"

        out += "\n## Úkoly\n"
        out += tasks.isEmpty ? "- Úkol jsem nenašel. Zkontroluj přepis ručně.\n" : tasks.prefix(12).joined(separator: "\n") + "\n"

        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty { out += "\n## Moje poznámky\n" + trimmedNotes + "\n" }

        out += "\n_Souhrn podle pravidel. Apple Intelligence není zapnutý, takže text nepsal jazykový model._\n"
        return out
    }
}
