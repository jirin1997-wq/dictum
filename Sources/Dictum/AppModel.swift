import ApplicationServices
import AVFoundation
import AppKit
import Combine
import Foundation
import ScreenCaptureKit
import ServiceManagement

/// Sidebar sections of the main window.
enum AppSection: String, CaseIterable, Identifiable, Hashable {
    case dictation, meetings, videos, insights, dictionary, snippets, style, transforms, scratchpad, story, settings, help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictation: "Diktování"
        case .meetings: "Schůzky"
        case .videos: "Videa"
        case .insights: "Přehled"
        case .dictionary: "Slovník"
        case .snippets: "Snippety"
        case .style: "Styl"
        case .transforms: "Transformace"
        case .scratchpad: "Poznámkový blok"
        case .story: "Příběh"
        case .settings: "Nastavení"
        case .help: "Nápověda"
        }
    }

    var icon: String {
        switch self {
        case .dictation: "mic.fill"
        case .meetings: "record.circle"
        case .videos: "play.rectangle"
        case .insights: "chart.bar.xaxis"
        case .dictionary: "character.book.closed"
        case .snippets: "scissors"
        case .style: "textformat"
        case .transforms: "wand.and.stars"
        case .scratchpad: "note.text"
        case .story: "sparkles"
        case .settings: "gearshape"
        case .help: "questionmark.circle"
        }
    }

    /// Rows of the main list in the sidebar; Settings and Help sit at the bottom.
    static let mainRows: [AppSection] = [.dictation, .meetings, .insights, .dictionary, .snippets, .style, .transforms, .scratchpad, .story]

    /// The sidebar rows: "Videa" follows "Schůzky" only while the experimental switch is on.
    static func mainRows(videosEnabled: Bool) -> [AppSection] {
        guard videosEnabled else { return mainRows }
        var rows = mainRows
        rows.insert(.videos, at: (rows.firstIndex(of: .meetings) ?? 0) + 1)
        return rows
    }

    /// The section to open at launch from the remembered one: "Videa" with the switch off (or anything unknown)
    /// opens "Schůzky".
    static func restored(_ raw: String?, videosEnabled: Bool) -> AppSection {
        guard let section = raw.flatMap(AppSection.init(rawValue:)) else { return .meetings }
        return section == .videos && !videosEnabled ? .meetings : section
    }
}

/// Shared app state for the window and the menu bar.
@MainActor
final class AppModel: ObservableObject {
    struct MeetingFile: Identifiable, Hashable {
        let url: URL
        let date: Date
        /// Name from the transcript heading ("# <name> · date"), when it is not the default "Schůzka".
        var heading: String? = nil
        var id: URL { url }
        /// Without a name of its own the meeting shows as "Schůzka bez názvu" (the file name said nothing:
        /// "schuzka-2026-11-20_14-03"). The list shows the date and time next to it.
        var title: String { heading ?? L10n.t("Schůzka bez názvu") }
    }

    struct TranscriptEntry: Identifiable {
        var id: Int { index }
        let speaker: String
        let time: String
        let text: String
        /// Position among the transcript lines of the file.
        var index = 0
    }

    struct Permission: Identifiable {
        let id: String
        let title: String
        let granted: Bool
    }

    /// Remembers the last opened section across launches.
    @Published var section: AppSection? = AppSection.restored(UserDefaults.standard.string(forKey: "lastSection"),
                                                              videosEnabled: UserDefaults.standard.bool(forKey: AppModel.videosEnabledKey)) {
        didSet { if !previewOnly { UserDefaults.standard.set(section?.rawValue, forKey: "lastSection") } }
    }
    @Published var meetingQuery = ""
    /// The person the meeting list is narrowed to (a chip under the search), nil for everyone.
    @Published var personFilter: String?

    // MARK: - Outlook calendar

    /// From memory only: the Keychain is read in the background (`Keychain`), and `syncKeychainFlags` updates these
    /// once the values are there. A Keychain read here, while the app model was built, froze the launch for minutes
    /// behind a password prompt (2026-12-03).
    @Published private(set) var outlookConnected = MicrosoftCalendar.shared.isConnected
    /// Calendar access granted in macOS (EventKit). Set on refresh, so the settings views update.
    @Published private(set) var systemCalendarAllowed = SystemCalendar.hasAccess
    @Published private(set) var calendarEvents: [CalendarEvent] = []
    @Published private(set) var calendarError: String?
    /// The Outlook calendar is read from its published ICS link (ICSCalendar).
    @Published private(set) var icsConnected = ICSCalendar.isConnected
    @Published private(set) var icsChecking = false

    /// Any calendar source is set up: the macOS Calendar app, an Outlook ICS link, or Microsoft 365 sign-in.
    var calendarConnected: Bool { systemCalendarAllowed || icsConnected || outlookConnected }

    /// Saves the Outlook ICS link after reading it once; a link that does not return a calendar is not kept.
    func connectICS(_ text: String) {
        guard let url = ICSCalendar.normalizedURL(text) else {
            calendarError = L10n.t("To není odkaz na kalendář (má začínat https:// nebo webcal://).")
            return
        }
        icsChecking = true
        Keychain.save(url.absoluteString, account: ICSCalendar.keychainAccount)
        Task {
            defer { icsChecking = false }
            do {
                let text = try await ICSCalendar.text(force: true)
                let count = ICSCalendar.parse(text).count
                icsConnected = true
                calendarError = nil
                Diagnostics.log("kalendář", "Outlook ICS připojen, událostí v souboru: \(count)")
                await refreshCalendar()
            } catch {
                ICSCalendar.forget()
                icsConnected = false
                calendarError = L10n.f("Kalendář se nepodařilo načíst: %@", error.localizedDescription)
            }
        }
    }

    private var keychainWatch: AnyCancellable?

    /// Starts the background Keychain reads and keeps the "connected" flags in step with what they find.
    private func watchKeychain() {
        Keychain.preload([ICSCalendar.keychainAccount, ClaudeConnector.keyAccount] + MicrosoftCalendar.keychainAccounts)
        keychainWatch = KeychainState.shared.$revision.sink { [weak self] _ in
            // The publisher fires before the value changes: read the cache on the next turn.
            DispatchQueue.main.async { self?.syncKeychainFlags() }
        }
    }

    private func syncKeychainFlags() {
        // While a new link is being checked, connectICS sets the flag itself (a link that fails is not kept).
        if !icsChecking, Keychain.isLoaded(account: ICSCalendar.keychainAccount) { icsConnected = ICSCalendar.isConnected }
        if MicrosoftCalendar.keychainAccounts.allSatisfy(Keychain.isLoaded) { outlookConnected = MicrosoftCalendar.shared.isConnected }
    }

    func disconnectICS() {
        ICSCalendar.forget()
        icsConnected = false
        Task { await refreshCalendar() }
    }

    /// Events of every connected source between two moments, without duplicates (the same subject and start in two sources).
    /// The ICS calendar is parsed and expanded off the main thread (`ICSCalendar.eventsInBackground`).
    /// `outlook`: today's Outlook (Graph) events; the published `calendarEvents` when not given.
    func eventsInCalendar(from start: Date, to end: Date, outlook: [CalendarEvent]? = nil) async -> [CalendarEvent] {
        let outlookEvents = outlook ?? calendarEvents
        var events = SystemCalendar.events(from: start, to: end)
        if icsConnected, let text = ICSCalendar.cachedText { events += await ICSCalendar.eventsInBackground(in: text, from: start, to: end) }
        if outlookConnected { events += outlookEvents.filter { $0.end > start && $0.start < end } }
        var seen = Set<String>()
        return events.filter { seen.insert(TranscriptCleanup.folded($0.title) + "|\(Int($0.start.timeIntervalSince1970 / 60))").inserted }
            .sorted { $0.start < $1.start }
    }
    private var calendarTimer: Timer?

    func connectOutlook(clientID: String) {
        Task {
            do {
                try await MicrosoftCalendar.shared.connect(clientID: clientID)
                outlookConnected = true
                calendarError = nil
                await refreshCalendar()
            } catch {
                calendarError = error.localizedDescription
            }
        }
    }

    func disconnectOutlook() {
        MicrosoftCalendar.shared.disconnect()
        outlookConnected = false
        calendarEvents = []
    }

    /// Calendar access through the macOS Calendar app (see SystemCalendar). Asks for permission once.
    func enableSystemCalendar() async {
        _ = await SystemCalendar.requestAccess()
        await refreshCalendar()
    }

    /// Reloads today's events from every connected source. Runs at start, after connect, and every 10 minutes.
    /// Then saved meetings are named after the calendar event they were recorded in (`applyCalendarTitles`).
    func refreshCalendar() async {
        systemCalendarAllowed = SystemCalendar.hasAccess
        // Off the main thread the first time (a Keychain prompt must never stop the window).
        icsConnected = await ICSCalendar.loadURL() != nil
        outlookConnected = await MicrosoftCalendar.shared.loadConnected()
        var events = SystemCalendar.todayEvents()
        var problem: String?
        if icsConnected {
            do {
                _ = try await ICSCalendar.text()
            } catch {
                problem = L10n.f("Kalendář se nepodařilo načíst: %@", error.localizedDescription)
            }
        }
        let clientID = UserDefaults.standard.string(forKey: "m365ClientID") ?? ""
        if outlookConnected, !clientID.isEmpty {
            do {
                events += try await MicrosoftCalendar.shared.todayEvents(clientID: clientID)
            } catch {
                problem = error.localizedDescription
            }
        }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        // Published once, complete: a list without the ICS events while they are expanded in the background would
        // drop them from the agenda, forget a dismissed calendar meeting and let a person-named meeting into participants.
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) {
            calendarEvents = await eventsInCalendar(from: today, to: tomorrow, outlook: events)
        } else {
            calendarEvents = events
        }
        calendarError = problem
        if calendarConnected { await applyCalendarTitles() }
    }

    /// Names saved meetings of the last 60 days after the calendar event they were recorded in (MeetingTitles.calendarEvent):
    /// the event's subject is the meeting's own name. Never a name the user typed, never one already from the calendar;
    /// a meeting whose origin is unknown keeps a name unless it is empty, generic, made by the rules, or the Teams name.
    func applyCalendarTitles() async {
        let env = ProcessInfo.processInfo.environment
        guard ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil }),
              let oldest = Calendar.current.date(byAdding: .day, value: -60, to: Date()) else { return }
        let candidates = meetings.filter { $0.date >= oldest && !isWorking($0.url) }
        guard let first = candidates.map(\.date).min() else { return }
        let events = await eventsInCalendar(from: first.addingTimeInterval(-86_400), to: Date().addingTimeInterval(86_400))
        guard !events.isEmpty else { return }
        var renamed = 0
        // A recording may have started while the events were read: its file is left alone.
        for meeting in candidates where !isWorking(meeting.url) {
            let origin = MeetingTitles.origin(of: meeting.url)
            let heading = Self.headingTitle(of: meeting.url)
            switch origin?.source {
            case .user?, .calendar?: continue
            case .transcript?, .summary?: break
            case nil:
                let fileTitle = MeetingTitles.fileTitle(of: meeting.url)
                guard heading == nil || heading == fileTitle || heading.map(Self.isRuleTitle) == true else { continue }
            }
            let teamsTitle = origin?.original ?? MeetingTitles.fileTitle(of: meeting.url)
            guard let event = MeetingTitles.calendarEvent(forRecordingAt: meeting.date, teamsTitle: teamsTitle, in: events),
                  TranscriptCleanup.folded(event.title) != TranscriptCleanup.folded(heading ?? ""),
                  let text = try? String(contentsOf: meeting.url, encoding: .utf8) else { continue }
            let name = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.backupBeforeRename(meeting.url) else { continue }
            try? Self.renamedTranscript(text, to: name, start: meeting.date).write(to: meeting.url, atomically: true, encoding: .utf8)
            MeetingTitles.save(.init(source: .calendar, original: origin?.original ?? heading), for: meeting.url)
            Diagnostics.log("název", "\(meeting.url.lastPathComponent): z kalendáře \(heading ?? "bez názvu") → \(name)")
            renamed += 1
        }
        if renamed > 0 {
            refreshMeetings()
            if let current = selected?.url { selected = meetings.first { $0.url == current } }
        }
    }

    func startCalendarTimer() {
        calendarTimer?.invalidate()
        calendarTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshCalendar() }
        }
    }

    /// Title of the calendar event running now (or starting within 10 minutes), if any.
    /// A free/busy status ("Tentative", "Working elsewhere") is no name and is skipped.
    func currentCalendarTitle() -> String? {
        let now = Date()
        return calendarEvents.first { event in
            !MeetingTitles.isPlaceholderTitle(event.title) && event.start.addingTimeInterval(-600) <= now && now <= event.end
        }?.title
    }

    /// Records a calendar entry, named by its subject (a free/busy status names nothing).
    func recordCalendarEvent(_ event: CalendarEvent) {
        startMeeting(title: MeetingTitles.isPlaceholderTitle(event.title) ? nil : event.title)
    }

    // MARK: - Voice profile (speaker recognition)

    @Published private(set) var isEnrolling = false
    @Published private(set) var voiceProfile: VoiceProfile? = VoiceProfile.load()
    /// The app's one diarizer, shared with the recording and refine workers (see `releaseDiarizerWhenIdle`).
    private let speakerDiarizer = SpeakerDiarizer.shared

    var hasVoiceProfile: Bool { voiceProfile != nil }

    var voiceProfileStatus: String {
        guard let voiceProfile else { return L10n.t("Zatím žádný. Naučím se ho z diktování.") }
        return L10n.f("%d s hlasu, učí se dál z diktování", Int(voiceProfile.seconds))
    }

    /// Records 30 s of the user's voice and stores the speaker embedding of the dominant speaker.
    func enrollVoice() {
        guard !isEnrolling, !isDictating, !isMeetingRecording else { return }
        isEnrolling = true
        lastError = nil
        let enrollRecorder = Recorder()
        Task {
            defer { isEnrolling = false }
            do {
                try enrollRecorder.start()
                try await Task.sleep(nanoseconds: 30_000_000_000)
                enrollRecorder.stop()
                let samples = enrollRecorder.drain()
                defer { releaseDiarizerWhenIdle() }
                let result = try await speakerDiarizer.diarize(samples)
                guard let dominant = result.seconds.max(by: { $0.value < $1.value }),
                      let embedding = result.embeddings[dominant.key] else {
                    lastError = L10n.t("Hlas se nepodařilo rozpoznat. Mluv nahlas a sám.")
                    return
                }
                let profile = VoiceProfile(embedding: embedding, seconds: dominant.value)
                profile.save()
                voiceProfile = profile
            } catch {
                lastError = L10n.f("Nahrání hlasu selhalo: %@", error.localizedDescription)
            }
        }
    }

    func clearVoiceProfile() {
        VoiceProfile.delete()
        voiceProfile = nil
    }

    // MARK: - Named speakers

    /// Named people recognised in meetings (Settings → Lidé and naming in a transcript).
    @Published private(set) var speakerProfiles: [SpeakerProfile] = SpeakerProfile.load()

    /// Records 30 s of another person's voice and saves it under `name`.
    func enrollPerson(name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isEnrolling, !isDictating, !isMeetingRecording else { return }
        isEnrolling = true
        lastError = nil
        let recorder = Recorder()
        Task {
            defer { isEnrolling = false }
            do {
                try recorder.start()
                try await Task.sleep(nanoseconds: 30_000_000_000)
                recorder.stop()
                let samples = recorder.drain()
                defer { releaseDiarizerWhenIdle() }
                let result = try await speakerDiarizer.diarize(samples)
                guard let dominant = result.seconds.max(by: { $0.value < $1.value }),
                      let embedding = result.embeddings[dominant.key] else {
                    lastError = L10n.t("Hlas se nepodařilo rozpoznat. Mluv nahlas a sám.")
                    return
                }
                addOrUpdateSpeaker(name: clean, embedding: embedding, seconds: dominant.value)
            } catch {
                lastError = L10n.f("Nahrání hlasu selhalo: %@", error.localizedDescription)
            }
        }
    }

    /// Adds a person, or refines the voice of an existing person with the same name (case and diacritics
    /// ignored: Teams writes "Horakova", the user "Horáková"). `meeting` is remembered so it never teaches twice.
    private func addOrUpdateSpeaker(name: String, embedding: [Float], seconds: Double, meeting: String? = nil) {
        // A generic label ("Host 2") or the user is never a saved person: such a voice blocked the real person's
        // (2026-12-03, "Host 2" was a copy of a named voice and their margin was 0).
        guard !Self.isUnsavableName(name) else { return }
        var list = SpeakerProfile.load()
        SpeakerLearning.backup()
        if let index = list.firstIndex(where: { SpeakerLearning.sameName($0.name, name) }) {
            if let meeting, list[index].learnedFrom?.contains(meeting) == true { return }
            // "Adam Tkac" from the Teams list and "Adam Tkáč" typed: the saved voice keeps the spelling with diacritics.
            list[index].name = NameSpelling.spelled(list[index].name, among: [name])
            list[index].improve(with: embedding, seconds: min(seconds, SpeakerLearning.meetingLimit))
            if let meeting { list[index].learnedFrom = (list[index].learnedFrom ?? []) + [meeting] }
        } else {
            list.append(SpeakerProfile(name: name, embedding: embedding, seconds: seconds, learnedFrom: meeting.map { [$0] }))
        }
        SpeakerProfile.save(list)
        speakerProfiles = list
    }

    /// Whether a voice named by hand may refine the saved voice of that person: it must sound like them
    /// (at least 0.60) and clearly more like them than like anybody else (0.15 ahead). A new person always may.
    /// A loudspeaker copy on the microphone mixes two people (0.75 / 0.63 on 2026-11-26) and fails the margin.
    nonisolated static func mayLearnNamedVoice(_ embedding: [Float], name: String, profiles: [SpeakerProfile],
                                               user: VoiceProfile?) -> Bool {
        guard let profile = profiles.first(where: { SpeakerLearning.sameName($0.name, name) }) else { return true }
        let own = cosine(profile.embedding, embedding)
        var others = profiles.filter { !SpeakerLearning.sameName($0.name, name) }.map { cosine($0.embedding, embedding) }
        if let user { others.append(cosine(user.embedding, embedding)) }
        return own >= 0.60 && own - (others.max() ?? -1) >= 0.15
    }

    /// Names never saved as a voice: generic labels ("Host 2", "Osoba 1", "Ostatní") and the user.
    nonisolated static func isUnsavableName(_ name: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || SpeakerNaming.isGeneric(clean) || isOwnerName(clean, owner: NSFullUserName())
    }

    /// True when a typed or picked name stands for the user: "Já", or the user's full name (`NSFullUserName`).
    nonisolated static func isOwnerName(_ name: String, owner: String) -> Bool {
        let folded = NameSpelling.fold(name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !folded.isEmpty else { return false }
        let ownerFolded = NameSpelling.fold(owner.trimmingCharacters(in: .whitespacesAndNewlines))
        return folded == NameSpelling.fold("Já") || (!ownerFolded.isEmpty && folded == ownerFolded)
    }

    func deleteSpeakerProfile(_ profile: SpeakerProfile) {
        // From disk, not the copy in memory: learning may have saved a newer list meanwhile.
        let list = SpeakerProfile.load().filter { $0.id != profile.id }
        SpeakerProfile.save(list)
        speakerProfiles = list
    }

    /// Names a speaker of the selected meeting: saves their voice for next time and renames the label in the transcript.
    func nameSpeaker(label: String, name: String) {
        // A name picked from the Teams list ("Adam Tkac") takes the spelling of a saved voice or a speaker ("Adam Tkáč").
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = NameSpelling.spelled(typed, among: SpeakerProfile.load().map(\.name) + entries.map(\.speaker))
        guard let url = selected?.url, !clean.isEmpty, clean != label else { return }
        guard !isBusy(url) else { return }
        // "Já" or the user's own full name is the user: a merge, never a saved voice under the user's name (the user
        // has an own profile, which a merge never touches either).
        if Self.isOwnerName(clean, owner: NSFullUserName()) {
            mergeSpeaker(label: label, into: "Já")
            return
        }

        let sidecar = SpeakerSample.sidecarURL(for: url)
        var savedVoice = false
        var voiceMismatch = false
        // Back to a generic label ("Host 2"): an undo of a name, which changes the transcript only, never a saved voice.
        let generic = SpeakerNaming.isGeneric(clean)
        if let data = try? Data(contentsOf: sidecar),
           var samples = try? JSONDecoder().decode([SpeakerSample].self, from: data),
           let index = samples.firstIndex(where: { $0.label == label }) {
            let sample = samples[index]
            let meeting = url.deletingPathExtension().lastPathComponent
            if generic {
                // Nothing to save.
            } else if Self.mayLearnNamedVoice(sample.embedding, name: clean, profiles: SpeakerProfile.load(), user: voiceProfile) {
                addOrUpdateSpeaker(name: clean, embedding: sample.embedding, seconds: sample.seconds, meeting: meeting)
                savedVoice = true
            } else {
                voiceMismatch = true
            }
            samples[index] = SpeakerSample(label: clean, embedding: sample.embedding, seconds: sample.seconds)
            if let out = try? JSONEncoder().encode(samples) {
                try? out.write(to: sidecar, options: .atomic)
            }
        }
        // Without a voice sample the name only changes the transcript. Say so instead of failing silently.
        if voiceMismatch {
            lastError = L10n.f("Hlas nezní jako uložený hlas %@, uloží se jen přepis.", clean)
        } else if !savedVoice, !generic {
            lastError = L10n.t("U této schůzky není uložený vzorek hlasu. Uloží se jen přepis.")
        }

        // The name is already a speaker of this meeting: the two are one person, joined with their voice samples.
        if entries.contains(where: { $0.speaker == clean }) {
            _ = SpeakerUnify.merge(label, into: clean, transcript: url)
        } else if let text = try? String(contentsOf: url, encoding: .utf8) {
            let renamed = text.replacingOccurrences(of: "**\(label)**", with: "**\(clean)**")
            try? renamed.write(to: url, atomically: true, encoding: .utf8)
        }
        // The summary names the same speaker: it gets the name too, without writing the summary again.
        let summaryURL = Self.summaryURL(for: url)
        if let summary = try? String(contentsOf: summaryURL, encoding: .utf8) {
            let renamed = Self.renamedSpeaker(in: summary, label: label, name: clean)
            if renamed != summary { try? renamed.write(to: summaryURL, atomically: true, encoding: .utf8) }
        }
        Diagnostics.log("mluvčí", "pojmenován \(label) → \(clean), hlas \(savedVoice ? "uložen" : voiceMismatch ? "neodpovídá, neuložen" : generic ? "obecný štítek, neukládá se" : "bez vzorku")")
        loadSelected()
    }

    /// `label` replaced by `name` wherever it stands as a whole label: "Osoba 3" but not "Osoba 33",
    /// "**Host 2**" and "Host 2 navrhl". The same speaker joined with "&" is written once.
    nonisolated static func renamedSpeaker(in text: String, label: String, name: String) -> String {
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: label) + "(?![\\p{L}\\p{N}])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let template = NSRegularExpression.escapedTemplate(for: name)
        let replaced = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        return replaced.replacingOccurrences(of: "**\(name) & \(name)**", with: "**\(name)**")
    }

    /// The text names this speaker as a whole label: "Osoba 3" is not found in "Osoba 33".
    nonisolated static func mentions(_ label: String, in text: String) -> Bool {
        renamedSpeaker(in: text, label: label, name: "\u{1}") != text
    }

    /// Speakers the recognizer could not name ("Osoba 3", "Host 2", "Ostatní"), the most heard first, with
    /// their share of the speech, number of lines and their longest line as a sample.
    struct UnnamedSpeaker: Identifiable {
        let label: String
        let lines: Int
        let share: Double
        let sample: String
        var id: String { label }
    }

    var unnamedSpeakers: [UnnamedSpeaker] {
        // Share of the speaking time, the measure of the named chips and the Overview (MeetingRecord.speechShares).
        let shares = MeetingRecord.speechShares(entries.map { (speaker: $0.speaker, clock: $0.time, text: $0.text) })
        let groups = Dictionary(grouping: entries.filter { SpeakerNaming.isGeneric($0.speaker) }, by: \.speaker)
        return groups.map { label, lines in
            let sample = lines.map(\.text).filter { !RuleSummarizer.isLooping($0) && !MeetingSummarizer.isFiller($0) }
                .max { $0.count < $1.count } ?? lines.first?.text ?? ""
            return UnnamedSpeaker(label: label, lines: lines.count, share: shares[label] ?? 0, sample: sample)
        }
        .sorted { ($0.share, $1.label) > ($1.share, $0.label) }
    }

    /// Joins two speakers of the open meeting: every line of `label` gets `into`.
    /// Into "Já" the user's voice sample stays as it was (see `SpeakerUnify.mergedSamples`). The summary gets the name too.
    /// The transcript is backed up before the first change (`.md.bak`), and a toast offers to undo the merge: the
    /// transcript, the voice samples and the summary go back as they were, as long as nothing changed them since.
    func mergeSpeaker(label: String, into: String) {
        guard let url = selected?.url, label != into, !isBusy(url) else { return }
        let sidecar = SpeakerSample.sidecarURL(for: url)
        let summaryURL = Self.summaryURL(for: url)
        let before = (transcript: try? Data(contentsOf: url), samples: try? Data(contentsOf: sidecar),
                      summary: try? Data(contentsOf: summaryURL))
        guard before.transcript != nil, Self.backupBeforeRename(url) else {
            lastError = L10n.t("Přepis se nepodařilo uložit.")
            return
        }
        if SpeakerUnify.merge(label, into: into, transcript: url) {
            if let summary = try? String(contentsOf: summaryURL, encoding: .utf8) {
                let renamed = Self.renamedSpeaker(in: summary, label: label, name: into)
                if renamed != summary { try? renamed.write(to: summaryURL, atomically: true, encoding: .utf8) }
            }
            let merged = try? Data(contentsOf: url)
            Diagnostics.log("mluvčí", "ručně sloučeno \(label) → \(into)")
            panels.showToast(title: L10n.t("Mluvčí sloučeni"),
                             message: "\(label) → \(into)",
                             primary: (label: L10n.t("Vrátit"), action: { [weak self] in
                                 guard let self, self.selected?.url == url, !self.isBusy(url) else { return }
                                 // Edited since the merge (a rename, a moved line): going back would lose that change.
                                 guard (try? Data(contentsOf: url)) == merged else {
                                     self.lastError = L10n.t("Přepis se mezitím změnil. Zkus to znovu.")
                                     return
                                 }
                                 if let data = before.transcript { try? data.write(to: url, options: .atomic) }
                                 if let data = before.samples { try? data.write(to: sidecar, options: .atomic) }
                                 if let data = before.summary { try? data.write(to: summaryURL, options: .atomic) }
                                 Diagnostics.log("mluvčí", "sloučení vráceno \(label) ← \(into)")
                                 self.loadSelected()
                             }), secondary: nil)
        }
        loadSelected()
    }

    /// The speakers of a transcript, each once, in the order they first spoke.
    nonisolated static func orderedSpeakers(_ entries: [TranscriptEntry]) -> [String] {
        var seen = Set<String>()
        return entries.map(\.speaker).filter { seen.insert($0).inserted }
    }

    /// People to offer while the name of `label` is rewritten above a line: the other speakers of the open meeting
    /// (a pick merges), its Teams participants and the saved voices.
    func speakerSuggestions(for label: String) -> [SpeakerSuggestion] {
        SpeakerSuggestions.build(current: label, speakers: Self.orderedSpeakers(entries),
                                 participants: selected.map { TeamsParticipants.load(for: $0.url) } ?? [],
                                 voices: speakerProfiles.map(\.name), owner: NSFullUserName())
    }

    /// A person picked from the list under the name field: a speaker of this meeting is the same person, so the two
    /// labels merge; a participant or a saved voice names the speaker (which merges too if that name already speaks).
    func pickSpeaker(label: String, _ pick: SpeakerSuggestion) {
        switch pick.kind {
        case .speaker: mergeSpeaker(label: label, into: pick.name)
        case .participant, .voice: nameSpeaker(label: label, name: pick.name)
        }
    }

    /// Gives one line of the open meeting to another speaker; nil: a new one ("Osoba N", not used in the meeting yet),
    /// whose name field opens right away. Only the transcript changes: the voice samples (`.speakers.json`) belong to
    /// whole labels and stay, and no saved voice learns from one moved line. The transcript is backed up before the
    /// first change (`.md.bak`). A toast offers to move the line back; `undo` is that move back (no toast of its own).
    func moveEntry(_ entry: TranscriptEntry, to target: String?, undo: Bool = false) {
        guard let url = selected?.url, !isBusy(url) else { return }
        let samples = (try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)))
            .flatMap { try? JSONDecoder().decode([SpeakerSample].self, from: $0) } ?? []
        let speaker = target ?? Self.newSpeakerLabel(existing: entries.map(\.speaker) + samples.map(\.label))
        guard speaker != entry.speaker, !speaker.isEmpty else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let moved = Self.movedLine(in: text, index: entry.index, speaker: entry.speaker, time: entry.time,
                                         text: entry.text, to: speaker) else {
            lastError = L10n.t("Replika se mezitím změnila. Zkus to znovu.")
            loadSelected()
            return
        }
        guard Self.backupBeforeRename(url), (try? moved.write(to: url, atomically: true, encoding: .utf8)) != nil else {
            lastError = L10n.t("Přepis se nepodařilo uložit.")
            return
        }
        Diagnostics.log("mluvčí", "replika \(entry.index) \(undo ? "vrácena" : "přesunuta") \(entry.speaker) → \(speaker)")
        loadSelected()
        guard !undo else { return }
        if target == nil {
            // A new speaker: name them in place at once (the header of this line is now theirs).
            SpeakerNameDrafts.shared.editing = "line:\(entry.index)"
        }
        let original = entry.speaker
        panels.showToast(title: L10n.t("Replika přesunuta"), message: "\(original) → \(speaker)",
                         primary: (label: L10n.t("Vrátit"), action: { [weak self] in
                             guard let self, self.selected?.url == url else { return }
                             // A name field opened for the new speaker belongs to a label that goes away.
                             if SpeakerNameDrafts.shared.editing == "line:\(entry.index)" { SpeakerNameDrafts.shared.editing = nil }
                             // The line as it is now: the new speaker may have been named or merged since the move,
                             // so it goes back from whoever has it, as long as it is still the same sentence.
                             guard let current = self.entries.first(where: { $0.index == entry.index }),
                                   current.time == entry.time, current.text == entry.text else {
                                 self.lastError = L10n.t("Replika se mezitím změnila. Zkus to znovu.")
                                 return
                             }
                             guard current.speaker != original else { return }
                             self.moveEntry(current, to: original, undo: true)
                         }), secondary: nil)
    }

    /// Cuts one line of the open meeting where someone else spoke inside it: the part in `range` (UTF-16, in the
    /// line's text) goes to `target` (nil: a new speaker, whose name field opens right away), the text before and after
    /// it stays with the line's speaker as lines of their own (see `LineSplit.split`). Like `moveEntry`, only the
    /// transcript changes (no voice learns from it), it is backed up before the first change (`.md.bak`), and a toast
    /// offers to put the line back as it was, as long as the parts are still there with their times and texts (a
    /// speaker named or renamed since does not stand in the way; see `LineSplit.unsplit`).
    func splitEntry(_ entry: TranscriptEntry, range: NSRange, to target: String?) {
        guard let url = selected?.url, !isBusy(url) else { return }
        let samples = (try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)))
            .flatMap { try? JSONDecoder().decode([SpeakerSample].self, from: $0) } ?? []
        let speaker = target ?? Self.newSpeakerLabel(existing: entries.map(\.speaker) + samples.map(\.label))
        guard speaker != entry.speaker, !speaker.isEmpty else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let result = LineSplit.split(transcript: text, index: entry.index, speaker: entry.speaker, time: entry.time,
                                           text: entry.text, selection: range, to: speaker) else {
            lastError = L10n.t("Replika se mezitím změnila. Zkus to znovu.")
            loadSelected()
            return
        }
        guard Self.backupBeforeRename(url), (try? result.transcript.write(to: url, atomically: true, encoding: .utf8)) != nil else {
            lastError = L10n.t("Přepis se nepodařilo uložit.")
            return
        }
        Diagnostics.log("mluvčí", "replika \(entry.index) rozdělena, část → \(speaker)")
        BubbleSelection.shared.clear()
        loadSelected()
        let nameKey = "line:\(result.lineIndex)"
        if target == nil { SpeakerNameDrafts.shared.editing = nameKey }
        panels.showToast(title: L10n.t("Replika rozdělena"), message: "\(entry.speaker) → \(speaker)",
                         primary: (label: L10n.t("Vrátit"), action: { [weak self] in
                             guard let self, self.selected?.url == url, !self.isBusy(url) else { return }
                             if SpeakerNameDrafts.shared.editing == nameKey { SpeakerNameDrafts.shared.editing = nil }
                             // The parts as the split wrote them, whoever speaks them now (the new speaker may
                             // have been named in the field that opened). A part edited or moved since stops it.
                             guard let current = try? String(contentsOf: url, encoding: .utf8),
                                   let restored = LineSplit.unsplit(transcript: current, index: entry.index,
                                                                    written: result.written, speaker: entry.speaker,
                                                                    time: entry.time, text: entry.text) else {
                                 self.lastError = L10n.t("Přepis se mezitím změnil. Zkus to znovu.")
                                 return
                             }
                             guard (try? restored.write(to: url, atomically: true, encoding: .utf8)) != nil else {
                                 self.lastError = L10n.t("Přepis se nepodařilo uložit.")
                                 return
                             }
                             Diagnostics.log("mluvčí", "rozdělení repliky \(entry.index) vráceno")
                             self.loadSelected()
                         }), secondary: nil)
    }

    /// The transcript with line `index` (counted among the "**Speaker** _mm:ss_: text" lines) given to `target`.
    /// The time, the text, the heading and every other line stay as they are. Nil when that line is not the expected
    /// one any more (the file changed after the view read it) or the index is out of range.
    nonisolated static func movedLine(in transcript: String, index: Int, speaker: String, time: String, text: String,
                                      to target: String) -> String? {
        var lines = transcript.components(separatedBy: "\n")
        var seen = -1
        for (position, line) in lines.enumerated() where line.firstMatch(of: linePattern) != nil {
            seen += 1
            guard seen == index else { continue }
            guard line == "**\(speaker)** _\(time)_: \(text)" else { return nil }
            lines[position] = "**\(target)** _\(time)_: \(text)"
            return lines.joined(separator: "\n")
        }
        return nil
    }

    /// A speaker label nobody uses yet: "Osoba N" one above the highest "Osoba" number in `existing`.
    nonisolated static func newSpeakerLabel(existing: [String]) -> String {
        let numbers = existing.compactMap { label -> Int? in
            guard label.hasPrefix("Osoba ") else { return nil }
            return Int(label.dropFirst("Osoba ".count))
        }
        return "Osoba \((numbers.max() ?? 0) + 1)"
    }

    /// Speakers of the open meeting that sound like another speaker (score ≥ 0.70), to offer a merge.
    func sameVoiceSuggestions() -> [(from: String, into: String, score: Float)] {
        guard let url = selected?.url,
              let data = try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)),
              let samples = try? JSONDecoder().decode([SpeakerSample].self, from: data) else { return [] }
        let present = Set(entries.map(\.speaker))
        return SpeakerUnify.sameVoicePairs(samples, threshold: SpeakerUnify.suggestThreshold)
            .filter { present.contains($0.from) && present.contains($0.into) }
    }

    /// Whether the open meeting has a voice sample for this label, so naming it also saves the voice.
    func hasVoiceSample(label: String) -> Bool {
        guard let url = selected?.url,
              let data = try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)),
              let samples = try? JSONDecoder().decode([SpeakerSample].self, from: data) else { return false }
        return samples.contains { $0.label == label }
    }
    @Published private(set) var modelProgress: Double = 0
    @Published private(set) var detectedMeeting: String?
    @Published var autoRecordTeams: Bool = UserDefaults.standard.bool(forKey: "autoRecordTeams") {
        didSet { UserDefaults.standard.set(autoRecordTeams, forKey: "autoRecordTeams") }
    }
    /// Screenshots of a screen shared in the call while a meeting records (`ScreenWatch`). On unless turned off.
    @Published var captureSharedScreens: Bool = UserDefaults.standard.object(forKey: "captureSharedScreens") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(captureSharedScreens, forKey: "captureSharedScreens")
            if captureSharedScreens { startScreenWatch() } else { screenWatch.finish() }
        }
    }
    /// Shared-screen screenshots of the open meeting, in time order.
    @Published private(set) var screens: [MeetingScreen] = []
    @Published var meetings: [MeetingFile] = []
    /// Folder names under the transcript directory. Empty when there are none.
    @Published private(set) var folders: [String] = []
    /// Folder shown in the list; nil = all meetings.
    @Published var folderFilter: String?
    @Published var selected: MeetingFile? {
        didSet { loadSelected() }
    }
    @Published private(set) var entries: [TranscriptEntry] = []
    // Every change of these marks the minute as busy for the "[výkon]" line (`Perf.noteBusy`): work that ended before
    // the minute's tick is still counted.
    @Published private(set) var isMeetingRecording = false { didSet { Perf.noteBusy() } }
    @Published private(set) var isFinalizing = false { didSet { Perf.noteBusy() } }
    @Published private(set) var isDictating = false { didSet { Perf.noteBusy() } }
    /// Dictations being transcribed after the key was released (Whisper runs; `isDictating` is already false).
    private var transcribingDictation = 0 { didSet { Perf.noteBusy() } }
    @Published private(set) var modelReady = false
    /// The last attempt to load the Whisper model failed (a retry clears it).
    @Published private(set) var modelFailed = false
    @Published private(set) var modelStatus = L10n.t("Načítám model…")
    @Published var lastDictation: String = ""
    /// The "Zpětná vazba" sheet over the main window (sidebar row and menu bar item).
    @Published var showFeedback = false {
        // Every entry point (sidebar, menu bar) opens it with "Přiložit diagnostiku" off again.
        didSet { if showFeedback, !oldValue { FeedbackDraft.shared.prepareForOpening() } }
    }
    /// Recent dictations, newest first.
    @Published private(set) var history: [DictationEntry] = DictationHistory.load()
    /// The transcript as it was shown before the user's edit, to learn corrections from the diff.
    var shownDictation = ""

    /// Loads a past dictation into the editor, so a correction can be saved from it.
    func loadDictation(_ entry: DictationEntry) {
        lastDictation = entry.text
        shownDictation = entry.text
    }
    @Published private(set) var corrections: [String: String] = Corrections.all
    @Published var lastError: String? {
        didSet {
            if let lastError, lastError != oldValue { Diagnostics.log("chyba", lastError) }
        }
    }

    let transcriber = Transcriber()
    let usage = UsageStore()

    // MARK: - Videos (experimental)

    /// UserDefaults key of the experimental "Videa z YouTube" switch (off by default). The MCP connector reads it too.
    nonisolated static let videosEnabledKey = "videosEnabled"
    /// Help text under the switch (Czech key, English in L10n).
    nonisolated static let videosHelpText = "Přidá sekci Videa: vložíš odkaz na YouTube a Dictum video stáhne, přepíše, najde slidy a napíše shrnutí. Stahuje se nástrojem yt-dlp, který podmínky YouTube nepovolují. Používej to jen pro osobní studium videí, která smíš sledovat. Všechno zůstává na tomto Macu."

    /// The "Videa" section: off hides the sidebar row and the connector's video tools, and stops any video work.
    @Published var videosEnabled: Bool = UserDefaults.standard.bool(forKey: AppModel.videosEnabledKey) {
        didSet {
            guard videosEnabled != oldValue, !previewOnly else { return }
            UserDefaults.standard.set(videosEnabled, forKey: Self.videosEnabledKey)
            Diagnostics.log("videa", videosEnabled ? "zapnuto" : "vypnuto")
            if videosEnabled {
                if started { videoLibrary.resumeInterrupted() }
            } else {
                if libraryMade { videoLibrary.suspend() }
                if section == .videos { section = .meetings }
            }
        }
    }

    private var libraryMade = false
    /// Render harness: state set for a picture is not saved (no UserDefaults write, no work started).
    private var previewOnly = false

    /// Renders only: the "Videa" section switched on and open with the given (made-up) library. Nothing is saved.
    func previewVideos(_ library: VideoLibrary) {
        previewOnly = true
        defer { previewOnly = false }
        videoLibrary = library
        libraryMade = true
        videosEnabled = true
        section = .videos
    }
    /// Saved YouTube videos and their job queue. Made on first use, so with the switch off nothing is touched.
    private(set) lazy var videoLibrary: VideoLibrary = {
        libraryMade = true
        return VideoLibrary(
            // Whisper, the picture analysis and the summary wait while a recording or dictation runs, and while a
            // meeting is refined or summarized: on 2026-12-11 a video's Whisper and Ollama ran beside a meeting's
            // refine pass, at 147-163 % CPU with the Ollama answers twice as slow. Only a refine that runs counts:
            // one queued or held by the governor does no work. Meetings never wait for videos, so no deadlock.
            isBusy: { [weak self] in
                guard let self else { return true }
                return self.recordingBusy || self.isDictating || self.refineRunning != nil || !self.summarizing.isEmpty
            },
            transcriber: { [weak self] in
                // The app's shared Whisper model, once it is loaded (it loads at launch). A failed load is tried once
                // more; failing again, the video fails with a message and can be retried, instead of waiting forever
                // and holding up the queue.
                if let self, self.modelFailed { self.loadModel() }
                while let self, !self.modelReady {
                    if self.modelFailed { throw VideoPipeline.Failure.whisperModel }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard let self else { throw CancellationError() }
                return self.transcriber
            })
    }()
    private let panels = FloatingPanels()
    private var cancelledSamples: [Float]?
    /// When the running recording started; nil when none runs.
    @Published private(set) var meetingStartedAt: Date?
    /// Where the recording counter counts from: the start of this recording, or after "Pokračovat" the start of the
    /// meeting it continues, so the counter goes on instead of jumping back to 00:00. Nil when none runs.
    @Published private(set) var recordingClockStart: Date?
    /// The counter start of the last stopped recording, for a "Pokračovat" on it.
    private var lastRecordingClock: (url: URL, start: Date)?
    private let recorder = Recorder()
    /// Hotkeys of the shortcut bindings that are key combinations (Carbon). Modifier-only keys use the event monitor.
    private var shortcutHotKeys: [HotKey] = []
    private var shortcutSignature = ""
    /// Whether each modifier binding's key is down, so one press fires once.
    private var modifierDown: [UUID: Bool] = [:]
    private var tapDetector = TapDetector()
    /// Dictation started with a press (hands-free): releasing the key does not stop it.
    private var handsFreeActive = false
    /// The key whose hold started the current dictation (hold-to-talk), nil otherwise.
    private var pushToTalkKey: DictationKey?

    /// Hands-free pressed while a hold-to-talk dictation runs takes that dictation over (keeps it running) when
    /// the hands-free press is the held key itself: the second tap of a double tap on the same modifier, or a
    /// combination built on the held modifier (⌥Space while Right ⌥ is down). Otherwise it stops the dictation.
    nonisolated static func handsFreeTakesOver(isDictating: Bool, handsFree: Bool, heldKeyCode: Int?,
                                               handsFreeKey: DictationKey) -> Bool {
        guard isDictating, !handsFree, let held = heldKeyCode else { return false }
        if handsFreeKey.keyCode == held { return true }
        guard let flag = DictationKey.modifierFlag(forKeyCode: held) else { return false }
        return NSEvent.ModifierFlags(rawValue: handsFreeKey.modifiers).contains(flag)
    }
    private lazy var notetaker: Notetaker = {
        let notetaker = Notetaker(transcriber: transcriber)
        notetaker.onHearsOtherSideChange = { [weak self] hears in
            guard let self, self.recordingHearsOtherSide != hears else { return }
            self.recordingHearsOtherSide = hears
        }
        return notetaker
    }()
    private var started = false
    private var liveTimer: Timer?
    private var teamsTimer: Timer?
    private var autoStarted = false
    /// When the call window was last seen missing during a recording; nil while it is visible.
    private var callGoneSince: Date?
    private var callHits = 0
    /// Last time the Teams participants were read during a recording.
    private var lastParticipantScan = Date.distantPast
    /// Title of the call window seen at the last check, for logging changes only.
    private var lastCallTitle: String?
    /// An automatic recording stops only when the call window has been gone this long AND nobody spoke
    /// for the quiet time. Switching to another window, or Teams changing its view, must never end a recording.
    static let autoStopAbsence: TimeInterval = 15 * 60
    static let autoStopQuiet: TimeInterval = 10 * 60

    static func shouldAutoStop(absent: TimeInterval, quiet: TimeInterval) -> Bool {
        absent >= autoStopAbsence && quiet >= autoStopQuiet
    }

    // Fast end of a Teams call. Leaving a call makes Teams stop capturing from the microphone at once (seen at every
    // real call end 2026-11-23 to 12-03); Teams keeps the microphone open while the user is muted, so a call without
    // it has ended. The call window usually closes in the same check, but Teams may keep a window with the meeting
    // name (the screen after the call), which kept recordings running until stopped by hand (2026-12-03).
    // The longest gap with both signs gone while the call went on was 5 s (logged); a Teams relaunch is `fresh`.
    /// The end signs must hold this long and for this many checks (a main-thread stall or sleep skips checks). Was 60 s;
    /// a false stop costs one click on "Pokračovat", a late one records the next minute of someone else's work.
    static let endConfirm: TimeInterval = 15
    static let endChecksNeeded = 3
    /// The same while the call window stays (the screen after the call): then the microphone is the only sign, and a
    /// mic gap during a call (a Bluetooth headset reconnecting, a device switch) was never measured, so it must last
    /// three times as long. Each such stretch is logged with its length ("konec zrušen po N s") for tuning.
    static let endConfirmWithWindow: TimeInterval = 45
    static let endChecksWithWindow = 9
    /// From here a toast counts down with "Keep recording".
    static let endWarn: TimeInterval = 8
    /// The fast rule needs the call seen this long: a 5 s splash window once looked like a call (2026-11-19).
    static let armAfter: TimeInterval = 30
    /// A Teams process younger than this is rejoining a call (relaunch on 2026-11-26 took 30 s), not ending it.
    static let relaunchGrace: TimeInterval = 120
    /// Teams quit (Cmd+Q) this long after a Teams call ends the recording.
    static let teamsQuitStop: TimeInterval = 180

    /// What the detectors say about the call of a running recording.
    enum EndSignal: Equatable {
        /// A call window is there.
        case present
        /// Teams runs, no call window, and Teams does not capture from the microphone.
        case teamsEnded
        /// The call was in Teams and the Teams process is gone.
        case teamsQuit
        /// No window, but nothing proves the end (microphone on or unknown, another app, Teams just relaunched).
        case unknown
    }

    enum StopKind: Equatable { case teamsEnded, teamsQuit, fallback }

    enum AutoStopVerdict: Equatable {
        case keep
        case warn(remaining: Int)
        case stop(StopKind)
    }

    /// The detectors' verdict on the call of a running recording, pure so the self-test can run timelines through it.
    /// `window`: a call window is open. `teamsCall`: that window (or the last one seen) is the Teams call of this
    /// recording. `fresh`: Teams has just (re)started. `mic`: Teams captures from the microphone (nil: cannot tell).
    /// `eligible`: the recording belongs to the call (`fastEligible`). `micSeen`: Teams used the microphone during this
    /// call; a call joined without computer audio never does, and then nothing proves its end. `micBeforeGone`: it did
    /// so just before the window went. `endCount`: checks the end has held so far.
    nonisolated static func endSignal(window: Bool, teamsCall: Bool, teamsRunning: Bool, fresh: Bool, mic: Bool?,
                                      eligible: Bool, micSeen: Bool, micBeforeGone: Bool, endCount: Int) -> EndSignal {
        if window {
            // Teams keeps the microphone while muted: a call window without it is the screen after the call.
            if teamsCall, eligible, micSeen, teamsRunning, !fresh, mic == false { return .teamsEnded }
            return .present
        }
        guard teamsCall, eligible, micBeforeGone else { return .unknown }
        if !teamsRunning {
            // Quitting Teams once the end was seen over a few checks continues the countdown. Teams gone
            // without that (a crash or restart in the call looks the same as leave + quit) waits longer.
            return endCount >= 2 ? .teamsEnded : .teamsQuit
        }
        return !fresh && mic == false ? .teamsEnded : .unknown
    }

    /// One 5 s check of a call timeline for the self-test: whether the call window is there and whether Teams uses the
    /// microphone.
    struct CallCheck {
        let at: TimeInterval
        let window: Bool
        let mic: Bool?
    }

    /// Runs a timeline of checks of an automatic Teams recording (started with the call at 0 s) through `endSignal` and
    /// `autoStopVerdict` with the same bookkeeping as `followCall`. Returns the time of the automatic stop, or nil.
    static func simulatedStop(_ checks: [CallCheck], eligible: Bool = true) -> TimeInterval? {
        var endSince: TimeInterval?
        var endCount = 0
        var lastMicOn: TimeInterval?
        var goneSince: TimeInterval?
        var seen: TimeInterval = 0
        var lastTick: TimeInterval?
        for check in checks {
            if check.window {
                goneSince = nil
                if check.mic == true { lastMicOn = check.at }
                seen += min(10, check.at - (lastTick ?? check.at))
                lastTick = check.at
            } else {
                lastTick = nil
                if goneSince == nil { goneSince = check.at }
            }
            let micBeforeGone = lastMicOn.map { (goneSince ?? check.at) - $0 <= micRecent } ?? false
            let signal = endSignal(window: check.window, teamsCall: true, teamsRunning: true, fresh: false, mic: check.mic,
                                   eligible: eligible, micSeen: lastMicOn != nil, micBeforeGone: micBeforeGone, endCount: endCount)
            if signal == .teamsEnded {
                if endSince == nil { endSince = check.at }
                endCount += 1
            } else {
                endSince = nil
                endCount = 0
            }
            if signal == .present { continue }
            let verdict = autoStopVerdict(signal: signal, endFor: endSince.map { check.at - $0 } ?? 0, endChecks: endCount,
                                          armed: seen >= armAfter, keepAfterCall: false,
                                          absent: goneSince.map { check.at - $0 } ?? 0, quiet: 0, windowStays: check.window)
            if case .stop = verdict { return check.at }
        }
        return nil
    }

    /// The auto-stop rule, pure so the self-test can run it. `endFor`/`endChecks`: how long and over how many
    /// checks `.teamsEnded` has held; `armed`: the Teams call was seen long enough; `keepAfterCall`: the user
    /// chose "Keep recording"; `absent`/`quiet`: for the slow fallback (other apps, microphone unknown).
    /// `quitFor`: how long the Teams process has been gone.
    /// `windowStays`: the call window is still open, so only the microphone says the call ended.
    static func autoStopVerdict(signal: EndSignal, endFor: TimeInterval, endChecks: Int, armed: Bool,
                                keepAfterCall: Bool, absent: TimeInterval, quiet: TimeInterval,
                                quitFor: TimeInterval = 0, windowStays: Bool = false) -> AutoStopVerdict {
        switch signal {
        case .present:
            return .keep
        case .teamsEnded where armed && !keepAfterCall:
            let confirm = windowStays ? endConfirmWithWindow : endConfirm
            let checks = windowStays ? endChecksWithWindow : endChecksNeeded
            // 2 s tolerance: the 5 s timer drifts, the last check may land at 14.9 s.
            if endFor >= confirm - 2 && endChecks >= checks { return .stop(.teamsEnded) }
            // After sleep or a stall the time may be up while checks are missing: count those at 5 s each.
            let byTime = Int((confirm - endFor).rounded(.up))
            let byChecks = (checks - endChecks) * 5
            // The countdown toast shows for the same last seconds either way.
            if endFor >= confirm - (endConfirm - endWarn) { return .warn(remaining: max(1, byTime, byChecks)) }
            return .keep
        case .teamsQuit where armed && !keepAfterCall:
            if quitFor >= teamsQuitStop { return .stop(.teamsQuit) }
        default:
            break
        }
        return shouldAutoStop(absent: absent, quiet: quiet) ? .stop(.fallback) : .keep
    }

    /// Since when `.teamsEnded` holds, and over how many checks; nil while it does not.
    private var endSince: Date?
    private var endCount = 0
    /// How long the Teams call of this recording was seen, counted per check (sleep does not count).
    private var callSeenFor: TimeInterval = 0
    private var lastTeamsTick: Date?
    /// The last call window seen during this recording was Teams.
    private var lastCallWasTeams = false {
        didSet { if recordingViaTeams != lastCallWasTeams { recordingViaTeams = lastCallWasTeams } }
    }
    /// Published mirrors for the live card's source line ("Teams · Já + druhá strana"). Each changes a few times per
    /// meeting at most, so the card shows a change at once without redrawing more often.
    @Published private(set) var recordingViaTeams = false
    @Published private(set) var recordingHearsOtherSide = false
    /// The user chose "Keep recording" after the call ended: no automatic stop for this recording.
    private var keepAfterCall = false
    /// The countdown toast is showing (so only that toast is hidden when the call comes back).
    private var endToastShown = false
    /// Last time Teams captured from the microphone while the call window was there. A missing microphone
    /// proves the end only if it was on just before the window went: a call joined without computer audio
    /// (room system, phone, "Don't use audio"), or moved to one mid-call, never has it on.
    private var lastMicOnAt: Date?
    static let micRecent: TimeInterval = 30
    /// Teams process seen at the last check and when that process was first seen (launchDate can be nil).
    private var teamsPid: pid_t = 0
    private var teamsFirstSeen: Date?
    /// The recording belongs to the call: it started with the call window open, or the call came within
    /// `callJoinWindow` of the start (started by hand just before joining). A recording of an in-person meeting
    /// with a short Teams call in the middle keeps the slow, speech-aware rule.
    private var fastEligible = false
    static let callJoinWindow: TimeInterval = 2 * 60
    /// Since when the Teams process is gone.
    private var quitSince: Date?

    private func resetAutoStopState() {
        endSince = nil
        endCount = 0
        callSeenFor = 0
        lastTeamsTick = nil
        lastCallWasTeams = false
        keepAfterCall = false
        callGoneSince = nil
        lastMicOnAt = nil
        fastEligible = false
        quitSince = nil
        if endToastShown {
            endToastShown = false
            panels.hideToast()
        }
    }
    private var dismissedTitle: String?
    /// Call window Dictum stopped recording on its own because the call ended: the window can stay open after the
    /// call, and is then no call for `loadState`. Cleared when the call window disappears.
    private var endedCallTitle: String?
    /// Call whose pop-up was already shown. Cleared when the call window disappears.
    private var promptedTitle: String?

    /// Current state of the permissions the app needs.
    var permissions: [Permission] {
        [
            Permission(id: "mic", title: "Mikrofon",
                       granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized),
            Permission(id: "ax", title: "Vkládání textu (Přístupnost)",
                       granted: AXIsProcessTrusted()),
            Permission(id: "sck", title: "Systémový zvuk (Záznam obrazovky)",
                       granted: CGPreflightScreenCaptureAccess()),
            // Without it the dictation key (fn, Right Shift) is only seen while Dictum is the front app.
            Permission(id: "listen", title: "Sledování klávesy (Input Monitoring)",
                       granted: CGPreflightListenEventAccess()),
        ]
    }

    /// Whether Dictum starts at login. Only works for the installed .app bundle (see scripts/make-app.sh).
    @Published private(set) var launchAtLoginEnabled = SMAppService.mainApp.status == .enabled

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastError = L10n.f("Nastavení přihlášení selhalo: %@", error.localizedDescription)
        }
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    /// First launch only: offers to start Dictum at login. The question is never asked again,
    /// later changes go through Settings → Obecné.
    private func offerLaunchAtLoginOnce() {
        guard !UserDefaults.standard.bool(forKey: "launchAtLoginAsked") else { return }
        UserDefaults.standard.set(true, forKey: "launchAtLoginAsked")
        guard !launchAtLoginEnabled else { return }
        Task { @MainActor [weak self] in
            // Let the window and the status card settle first.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self?.panels.showToast(
                title: L10n.t("Spouštět Dictum po přihlášení?"),
                message: L10n.t("Dictum bude připravený hned po startu Macu."),
                primary: (label: L10n.t("Zapnout"), action: { [weak self] in self?.setLaunchAtLogin(true) }),
                secondary: (label: L10n.t("Teď ne"), action: {})
            )
        }
    }

    // MARK: - Status file (read by scripts/verify-install.sh)

    /// Where the running app reports what macOS really lets it do.
    static var statusFileURL: URL {
        Notetaker.outputDirectory().deletingLastPathComponent().appendingPathComponent("status.json")
    }

    /// Result of the ScreenCaptureKit probe: nil until it has run.
    private var screenCaptureProbe: Bool?
    private var lastStatusLine = ""

    /// Writes the permission state as this process sees it: the system flags and real probes.
    /// A flag can say "granted" while the call still fails (stale entry for an older build), so both are recorded.
    private func writeStatusFile() {
        let accessibility = AXIsProcessTrusted()
        let screenCapture = CGPreflightScreenCaptureAccess()
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        // Probe: reading the focused app works only with the Accessibility permission.
        var focused: CFTypeRef?
        let axError = AXUIElementCopyAttributeValue(
            AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &focused)
        let accessibilityProbe = axError != .apiDisabled

        let line = "\(accessibility)|\(accessibilityProbe)|\(screenCapture)|\(String(describing: screenCaptureProbe))|\(microphone)|\(modelReady)"
        guard line != lastStatusLine else { return }
        lastStatusLine = line

        var payload: [String: Any] = [
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "updated": ISO8601DateFormatter().string(from: Date()),
            "accessibility": accessibility,
            "accessibilityProbe": accessibilityProbe,
            "screenCapture": screenCapture,
            "microphone": microphone,
            "modelReady": modelReady
        ]
        if let screenCaptureProbe { payload["screenCaptureProbe"] = screenCaptureProbe }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: Self.statusFileURL, options: .atomic)
    }

    /// Probe: listing shareable content succeeds only with the Screen Recording permission. Nothing is captured.
    private func probeScreenCapture() {
        Task { @MainActor [weak self] in
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            self?.screenCaptureProbe = content != nil
            self?.writeStatusFile()
        }
    }

    /// Asks macOS again for one permission and opens its pane in System Settings.
    /// After a denial macOS shows no prompt, so the pane is the only way to re-enable it.
    func grantPermission(id: String) {
        switch id {
        case "mic":
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            openPrivacyPane("Privacy_Microphone")
        case "ax":
            _ = Paster.hasAccessibility(prompt: true)
            openPrivacyPane("Privacy_Accessibility")
        case "sck":
            _ = CGRequestScreenCaptureAccess()
            openPrivacyPane("Privacy_ScreenCapture")
        case "listen":
            _ = CGRequestListenEventAccess()
            openPrivacyPane("Privacy_ListenEvent")
        default:
            break
        }
    }

    private func openPrivacyPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    func start() {
        guard !started else { return }
        started = true
        AppTheme.apply()
        Notifier.install()
        Diagnostics.status = { [weak self] in
            guard let self else { return "" }
            // "zpřesňování": a refine pass runs; quitting or reinstalling now interrupts it.
            return "nahrávání=\(self.isMeetingRecording) diktování=\(self.isDictating) zpřesňování=\(self.refining.count) "
                + "souhrny=\(self.summarizing.count) model=\(self.modelReady) "
                + "soubor=\(self.notetaker.currentFile?.lastPathComponent ?? "-") hovor=\(self.lastCallTitle ?? "-")"
        }
        Perf.activity = { [weak self] in
            guard let self else { return (false, "") }
            let busy = self.isMeetingRecording || self.isFinalizing || !self.refining.isEmpty || !self.summarizing.isEmpty
                || self.isDictating || self.transcribingDictation > 0 || !self.batchBusy.isEmpty
            return (busy, "nahrávání=\(self.isMeetingRecording ? "ano" : "ne") zpřesňování=\(self.refining.count) "
                    + "souhrny=\(self.summarizing.count) diktování=\(self.isDictating ? "ano" : "ne") "
                    + "přepis diktátu=\(self.transcribingDictation) dávky=\(self.batchBusy.count)")
        }
        watchKeychain()
        // The account's once-per-launch profile update waits while a meeting records or dictation runs.
        AccountStore.shared.isBusy = { [weak self] in
            guard let self else { return false }
            return self.isMeetingRecording || self.isDictating || self.isFinalizing
        }
        recoverCrashedRecordings()
        resumeUnfinishedRefines()
        SpeakerDialogState.participantsProvider = { [weak self] in self?.participantsOfSelected() ?? [] }
        SpeakerDialogState.voiceProvider = { [weak self] label in self?.hasVoiceSample(label: label) ?? false }

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        AppIcon.install()
        // Relearn names and jargon from clean text only: saved meeting lines and dictations, noise skipped.
        LearnedVocabulary.migrateIfNeeded { [history] in
            let folder = Notetaker.outputDirectory()
            let files = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL } ?? [])
                .filter { $0.pathExtension == "md" }
            let lines = files.flatMap { url -> [String] in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
                // All lines, noise included: rebuild() learns from the clean ones and blocks the noise words.
                return text.split(separator: "\n").compactMap { line in
                    String(line).firstMatch(of: MeetingMerge.linePattern).map { String($0.3) }
                }
            }
            return lines + history.map(\.text)
        }

        // Right Shift held = dictation (push-to-talk). Option+Space stays as well.
        // The dictation key needs Input Monitoring to be seen in other apps. Ask once, and say in the log.
        if !CGPreflightListenEventAccess() {
            Diagnostics.log("oprávnění", "Input Monitoring chybí, žádám o něj: klávesa diktování funguje jen v Dictum")
            _ = CGRequestListenEventAccess()
        }
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor in self?.handleModifier(event) }
        }
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor in self?.handleModifier(event) }
            return event
        }

        _ = Paster.hasAccessibility(prompt: true)
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        // Registers Dictum in "Screen & System Audio Recording" on first launch, so the user only has to switch it on.
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }

        refreshShortcuts()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshShortcuts() }
        }

        refreshMeetings()
        // Feedback written while sending was off or the network was down goes out now, off the main thread.
        Task.detached(priority: .utility) {
            await FeedbackFlusher.shared.flush(.standard, sender: FeedbackSending.resolve())
        }
        // Once per version of the cleanup: older transcripts get the same cleanup as new ones (backups kept as .orig).
        migrateTitleOrigins()
        repairPlaceholderTitles()
        fixNameSpellings()
        cleanSpeakerProfilesOnce()
        // The cleanup first, then learning and naming read the cleaned files (both change the same files).
        improveAllTranscripts(auto: true) { [weak self] in self?.learnFromSavedMeetings() }
        offerLaunchAtLoginOnce()
        // Development aids for checking the UI without a live call: DICTUM_SECTION opens a section,
        // DICTUM_DEMO_PROMPT shows the meeting prompt once.
        let environment = ProcessInfo.processInfo.environment
        if let raw = environment["DICTUM_SECTION"], let opened = AppSection(rawValue: raw) { section = opened }
        if environment["DICTUM_DEMO_PROMPT"] != nil { offerRecording("Demo: porada týmu") }
        if environment["DICTUM_LAUNCHER_DEMO"] != nil { setLauncher(true) }
        writeStatusFile()
        probeScreenCapture()
        // A newer release on GitHub is checked for at launch, after wake and every 6 hours (UpdateChecker), and never
        // offered while a meeting records.
        if let note = UpdateChecker.takeUpdateNote() {
            panels.showToast(title: L10n.f("Dictum aktualizováno na %@", note.to),
                             message: L10n.f("Z verze %@. Co je nového: Nastavení → Obecné → Aktualizace.", note.from),
                             primary: nil, secondary: nil)
        }
        UpdateChecker.shared.start(canQuit: { [weak self] in
            guard let self else { return false }
            return !self.isMeetingRecording && !self.isFinalizing && !self.isDictating && self.refining.isEmpty
                && self.converting.isEmpty && self.summarizing.isEmpty && self.batchBusy.isEmpty
        }) { [weak self] release in
            guard let self, !self.isMeetingRecording else { return }
            self.panels.showToast(
                title: L10n.f("Nová verze Dictum %@", release.version),
                message: release.notes.split(separator: "\n").first.map(String.init) ?? L10n.t("Schůzky a nastavení zůstanou."),
                primary: (label: L10n.t("Nainstalovat"), action: { [weak self] in Task { await self?.installUpdate(release) } }),
                secondary: (label: L10n.t("Později"), action: {})
            )
        }

        // Local summaries without a manual step: Ollama and its model install by themselves a couple of minutes after
        // launch, never while a meeting records or dictation runs, and only once the Whisper model is in (bandwidth).
        OllamaInstaller.shared.startAutomatic(
            busy: { [weak self] in
                guard let self else { return true }
                return self.isMeetingRecording || self.isFinalizing || self.isDictating
            },
            meetingRecording: { [weak self] in self?.isMeetingRecording ?? false },
            whisperReady: { [weak self] in self?.modelReady ?? false },
            toast: { [weak self] title, message in
                self?.panels.showToast(title: title, message: message, primary: nil, secondary: nil)
            }
        )

        loadModel()
        // Videos a quit interrupted go on (only with the experimental switch on; off, nothing is read or downloaded).
        if videosEnabled { videoLibrary.resumeInterrupted() }
        startTeamsWatch()
        startCalendarTimer()
        if UserDefaults.standard.bool(forKey: "launcherEnabled") {
            setLauncher(true)
        }
        Task { await refreshCalendar() }
    }

    /// Render harness only: draws views as they look once the Whisper model is loaded, without loading it.
    func previewModelReady() {
        modelReady = true
    }

    /// Renders only: made-up calendar events in memory, drawn as a connected calendar. Nothing is read.
    func previewCalendar(_ events: [CalendarEvent]) {
        systemCalendarAllowed = true
        calendarEvents = events
    }

    /// Renders only: made-up saved voices in memory, so a picture never shows the user's saved people. Nothing is written.
    func previewSpeakerProfiles(_ names: [String]) {
        speakerProfiles = names.map { SpeakerProfile(name: $0, embedding: [], seconds: 0) }
    }

    /// Downloads and loads the model. Safe to call again after a failure (retry button).
    func loadModel() {
        guard !modelReady else { return }
        modelStatus = "Stahuji model…"
        modelFailed = false
        lastError = nil
        Task {
            do {
                try await transcriber.load { [weak self] fraction in
                    Task { @MainActor in self?.modelProgress = fraction }
                }
                modelReady = true
                modelStatus = L10n.t("Model připraven, offline")
                Diagnostics.log("model", "přepis načten: \(await transcriber.loadedDescription() ?? "-")")
            } catch {
                modelStatus = "Model selhal"
                modelFailed = true
                lastError = L10n.f("Model se nepodařilo stáhnout: %@", error.localizedDescription)
                Diagnostics.log("model", "přepis selhal: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Meetings list

    /// Folder names under the transcript directory (one level, no nesting).
    func refreshFolders() {
        let directory = Notetaker.outputDirectory()
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        folders = items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .map { $0.lastPathComponent }
            // A meeting's screenshots, not a folder of meetings.
            .filter { !MeetingScreens.isScreensFolder($0) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Creates a folder under the transcript directory. Returns false if the name is empty or taken.
    @discardableResult
    func createFolder(named name: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        guard !clean.isEmpty else { return false }
        let url = Notetaker.outputDirectory().appendingPathComponent(clean, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            lastError = error.localizedDescription
            return false
        }
        refreshFolders()
        return true
    }

    /// Moves a transcript into a folder (nil = top level). The recording meeting cannot be moved.
    /// Takes the noise lines out of the selected transcript (repeated words, hallucinations). Keeps a `.bak` copy first.
    func cleanSelectedTranscript() {
        guard let meeting = selected, !isBusy(meeting.url) else { return }
        let result = TranscriptCleanup.improve(meeting.url)
        if result.changed {
            panels.showToast(title: L10n.t("Přepis vylepšen"),
                             message: L10n.f("Šum: %d, ozvěna: %d, sloučené hlasy: %d. Původní verze je uložená vedle.",
                                             result.noise, result.echo, result.merges.count),
                             primary: nil, secondary: nil)
        } else {
            lastError = L10n.t("Nenašel jsem žádný šum k odstranění.")
        }
        refreshMeetings()
        loadSelected()
    }

    /// Version 0.4 named meetings after a free/busy Outlook calendar ("Busy", "Tentative", 2026-12-02), and a recording
    /// started by hand still took such a status as its name and file name until 2026-12-03 ("… Working elsewhere.md").
    /// Once (V3): the heading gets back the name it had before (the Teams name in the origin file) or the default, so a
    /// name is made from the summary; a file name with the status loses it, with all files of the meeting. The transcript
    /// is backed up first (`.md.bak`). V3 (2026-12-03) also repairs a status that a manual start saved as the user's own
    /// name (`MeetingTitles.isStatusTakenAsUserName`), which V2 left alone.
    func repairPlaceholderTitles() {
        let key = "calendarPlaceholderRepairV3"
        let env = ProcessInfo.processInfo.environment
        guard !UserDefaults.standard.bool(forKey: key),
              ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil })
        else { return }
        var repaired = 0
        var toName: [URL] = []
        for meeting in meetings where !isWorking(meeting.url) {
            let heading = Self.headingTitle(of: meeting.url)
            let base = meeting.url.deletingPathExtension().lastPathComponent
            // A name the user typed stays, even a status word ("Volno"); a status a manual start saved as the user's
            // name is repaired like one from the calendar (MeetingTitles.placeholderRepair).
            guard let repair = MeetingTitles.placeholderRepair(origin: MeetingTitles.origin(of: meeting.url),
                                                               heading: heading, base: base),
                  Self.backupBeforeRename(meeting.url) else { continue }
            let (fix, origin) = repair
            var url = meeting.url
            if let newHeading = fix.heading, let text = try? String(contentsOf: url, encoding: .utf8) {
                try? Self.renamedTranscript(text, to: newHeading, start: meeting.date).write(to: url, atomically: true, encoding: .utf8)
                Diagnostics.log("název", "\(url.lastPathComponent): název \(heading ?? "-") → \(fix.restored ? newHeading : "bez názvu")")
            }
            if let newBase = fix.base {
                if let moved = Self.renameMeetingFiles(of: url, to: newBase) {
                    Diagnostics.log("název", "soubor \(url.lastPathComponent) → \(moved.lastPathComponent)")
                    url = moved
                } else {
                    Diagnostics.log("název", "soubor \(url.lastPathComponent) nepřejmenován: název \(newBase) už některý soubor má")
                }
            }
            if fix.heading != nil {
                if fix.restored {
                    if MeetingTitles.isFileTitle(fix.heading ?? "", of: url) {
                        try? FileManager.default.removeItem(at: MeetingTitles.originURL(for: url))
                    } else {
                        MeetingTitles.save(.init(source: .summary, original: nil), for: url)
                    }
                } else {
                    // No name of its own: the origin goes, so the summary names the meeting (needsModelTitle).
                    try? FileManager.default.removeItem(at: MeetingTitles.originURL(for: url))
                    toName.append(url)
                }
            } else if origin?.source == .calendar, heading.map(MeetingTitles.isPlaceholderTitle) ?? true {
                try? FileManager.default.removeItem(at: MeetingTitles.originURL(for: url))
            }
            repaired += 1
        }
        UserDefaults.standard.set(true, forKey: key)
        guard repaired > 0 else { return }
        Diagnostics.log("název", "opraveno schůzek pojmenovaných stavem kalendáře: \(repaired)")
        refreshMeetings()
        // Meetings left without a name get one from their summary (the language model: not during a recording).
        for url in toName {
            whenNotRecording("název ze souhrnu \(url.lastPathComponent)") { [weak self] in
                guard let self, let summary = try? String(contentsOf: Self.summaryURL(for: url), encoding: .utf8),
                      !summary.isEmpty, !Self.isRuleSummary(summary) else { return }
                Task { await self.nameMeeting(at: url, summary: summary) }
            }
        }
    }

    /// Renames every file of a meeting (`<base>.md`, `.wav`, `.summary.txt`, backups, …) to `newBase`, in its folder.
    /// All or nothing: nil, and nothing renamed, when any target name is taken; a move that fails part way is undone,
    /// so a meeting is never left split between two names (its transcript under one, its audio under the other).
    nonisolated static func renameMeetingFiles(of transcript: URL, to newBase: String) -> URL? {
        let folder = transcript.deletingLastPathComponent()
        let oldBase = transcript.deletingPathExtension().lastPathComponent
        let target = folder.appendingPathComponent(newBase + ".md")
        let manager = FileManager.default
        guard oldBase != newBase, !manager.fileExists(atPath: target.path) else { return nil }
        let names = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
        let moves = names.filter { $0.hasPrefix(oldBase + ".") }.map { name in
            (from: folder.appendingPathComponent(name), to: folder.appendingPathComponent(newBase + name.dropFirst(oldBase.count)))
        }
        guard !moves.contains(where: { manager.fileExists(atPath: $0.to.path) }) else { return nil }
        var done: [(from: URL, to: URL)] = []
        for move in moves {
            do {
                try manager.moveItem(at: move.from, to: move.to)
                done.append(move)
            } catch {
                for back in done.reversed() { try? manager.moveItem(at: back.to, to: back.from) }
                return nil
            }
        }
        return manager.fileExists(atPath: target.path) ? target : nil
    }

    /// Once (2026-12-02): saved voices and summaries use the spelling of a name with diacritics found in the meetings
    /// ("Adam Tkac" from Teams → "Adam Tkáč"). Summaries are copied to `.summary.txt.bak` before they change.
    func fixNameSpellings() {
        let key = "nameSpellingV1"
        let env = ProcessInfo.processInfo.environment
        guard !UserDefaults.standard.bool(forKey: key),
              ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil })
        else { return }
        let urls = meetings.map(\.url).filter { !isWorking($0) }
        var names = SpeakerProfile.load().map(\.name)
        for url in urls {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            names += SpeakerUnify.labels(in: text).filter { !SpeakerNaming.isGeneric($0) && $0 != "Já" }
            names += TeamsParticipants.load(for: url)
        }
        var profiles = SpeakerProfile.load()
        let renamed = profiles.indices.filter { NameSpelling.spelled(profiles[$0].name, among: names) != profiles[$0].name }
        if !renamed.isEmpty {
            SpeakerLearning.backup()
            for index in renamed { profiles[index].name = NameSpelling.spelled(profiles[index].name, among: names) }
            SpeakerProfile.save(profiles)
            speakerProfiles = profiles
        }
        var summaries = 0
        for url in urls {
            let file = Self.summaryURL(for: url)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let fixed = NameSpelling.respelled(text, names: names)
            guard fixed != text else { continue }
            let backup = file.appendingPathExtension("bak")
            if !FileManager.default.fileExists(atPath: backup.path) { try? FileManager.default.copyItem(at: file, to: backup) }
            try? fixed.write(to: file, atomically: true, encoding: .utf8)
            summaries += 1
        }
        Diagnostics.log("jména", "pravopis jmen: hlasy \(renamed.count), souhrny \(summaries)")
        UserDefaults.standard.set(true, forKey: key)
        if summaries > 0 { loadSelected() }
    }

    /// The one-time notice about voices kept as copies of one sample under unrelated names ("Táta" and a full name),
    /// or nil when there are none: they score alike, so neither is recognised until one of them is deleted.
    nonisolated static func sameSampleNotice(_ groups: [[String]]) -> String? {
        let names = groups.filter { $0.count > 1 }.map { $0.joined(separator: " = ") }
        guard !names.isEmpty else { return nil }
        return L10n.f("Hlasy %@ jsou stejný vzorek, takže se nepoznají. Jeden z nich smaž v Nastavení → Lidé.", names.joined(separator: "; "))
    }

    /// Once (2026-12-04): saved voices named like a generic label ("Host 2") are removed, and copies of one sample
    /// under one name written twice ("Jan Šebe", "Jan Šebek") become one (SpeakerLearning.cleanedProfiles). Copies
    /// under unrelated names are kept and logged for the user. The voices are copied to `zalohy/` first.
    func cleanSpeakerProfilesOnce() {
        let key = "speakerProfilesCleanupV1"
        let env = ProcessInfo.processInfo.environment
        guard !UserDefaults.standard.bool(forKey: key),
              ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil })
        else { return }
        let list = SpeakerProfile.load()
        let outcome = SpeakerLearning.cleanedProfiles(list)
        for names in outcome.unrelated {
            Diagnostics.log("hlasy", "stejný vzorek pod různými jmény, ponecháno: \(names.joined(separator: " = "))")
        }
        // Copies under unrelated names block each other's recognition (margin 0): the user decides which one goes.
        if let notice = Self.sameSampleNotice(outcome.unrelated) { lastError = notice }
        if outcome.profiles != list {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd_HH-mm"
            let folder = Notetaker.outputDirectory().deletingLastPathComponent()
                .appendingPathComponent("zalohy", isDirectory: true)
                .appendingPathComponent("\(formatter.string(from: Date()))-pred-cistenim-hlasu", isDirectory: true)
            let manager = FileManager.default
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(SpeakerProfile.fileURL.lastPathComponent)
            if !manager.fileExists(atPath: target.path) { try? manager.copyItem(at: SpeakerProfile.fileURL, to: target) }
            // No backup, no change.
            guard manager.fileExists(atPath: target.path) else {
                Diagnostics.log("hlasy", "čištění hlasů odloženo: záloha se nepodařila")
                return
            }
            SpeakerProfile.save(outcome.profiles)
            speakerProfiles = outcome.profiles
            Diagnostics.log("hlasy", "čištění hlasů: odstraněno \(outcome.removed.count) (\(outcome.removed.joined(separator: ", "))), záloha \(folder.lastPathComponent)")
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Once after the update that keeps who named a meeting (2026-11-30): names typed by the user before are marked so,
    /// names made from the transcript can be replaced by one from the summary (MeetingTitles.migratedOrigins).
    func migrateTitleOrigins() {
        let key = "titleOriginV1"
        let env = ProcessInfo.processInfo.environment
        guard !UserDefaults.standard.bool(forKey: key),
              ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil })
        else { return }
        let logs = [Diagnostics.logURL.appendingPathExtension("1"), Diagnostics.logURL]
        let log = logs.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        // The oldest line of the log: renames before it are not known.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let start = log.split(separator: "\n").lazy.compactMap { formatter.date(from: String($0.prefix(19))) }.first
        guard let start else { UserDefaults.standard.set(true, forKey: key); return }
        let found = MeetingTitles.migratedOrigins(meetings: meetings.map { ($0.url, $0.date, Self.headingTitle(of: $0.url)) },
                                                  log: log, logStart: start)
        for (url, origin) in found where MeetingTitles.origin(of: url) == nil { MeetingTitles.save(origin, for: url) }
        Diagnostics.log("název", "původ názvů: ručně \(found.values.filter { $0.source == .user }.count), z přepisu \(found.values.filter { $0.source == .transcript }.count)")
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Once after the update that brought voice learning (2026-11-30): the saved meetings, oldest first, teach
    /// the saved voices of the people named in them, with the same gates as a new meeting.
    func learnFromSavedMeetings() {
        let key = "speakerLearningV1"
        // Once after the update of 2026-11-30: "Host N" voices of older meetings that are clearly a saved person get the name.
        let namingKey = "retroNamingV1"
        let env = ProcessInfo.processInfo.environment
        let learn = !UserDefaults.standard.bool(forKey: key), name = !UserDefaults.standard.bool(forKey: namingKey)
        guard learn || name,
              ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil })
        else { return }
        let urls = meetings.map(\.url).sorted { $0.lastPathComponent < $1.lastPathComponent }.filter { !isWorking($0) }
        batchBusy.formUnion(urls)
        let folder = Notetaker.outputDirectory().deletingLastPathComponent().appendingPathComponent("zalohy", isDirectory: true)
        Task {
            let outcome = await Task.detached(priority: .utility) { () -> (profiles: [SpeakerProfile]?, renamed: Int) in
                var last: [SpeakerProfile]?
                if learn {
                    for url in urls { if let profiles = SpeakerLearning.learn(fromTranscript: url) { last = profiles } }
                }
                var renamed = 0
                if name {
                    let profiles = last ?? SpeakerProfile.load()
                    let user = VoiceProfile.load()
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "yyyy-MM-dd_HH-mm"
                    let backup = folder.appendingPathComponent("\(formatter.string(from: Date()))-pred-pojmenovanim", isDirectory: true)
                    for url in urls {
                        renamed += SpeakerLearning.nameFromProfiles(transcript: url, profiles: profiles, user: user, backup: backup).count
                    }
                }
                return (last, renamed)
            }.value
            UserDefaults.standard.set(true, forKey: key)
            UserDefaults.standard.set(true, forKey: namingKey)
            batchBusy.subtract(urls)
            // From disk: a name given meanwhile (or a refine that learned) saved a newer list than the batch saw.
            if outcome.profiles != nil { speakerProfiles = SpeakerProfile.load() }
            if outcome.renamed > 0 {
                Diagnostics.log("učení", "pojmenováno hlasů ve starších schůzkách: \(outcome.renamed)")
                refreshMeetings()
                loadSelected()
            }
        }
    }

    /// Runs the transcript cleanup over every saved meeting that is not being recorded or processed.
    /// Runs once by itself after an update (`auto`), and on demand from Settings → Data.
    func improveAllTranscripts(auto: Bool = false, then next: (() -> Void)? = nil) {
        // V4 (2026-11-27): Whisper's stock lines under voiceless labels in English calls, sound tags, cut sentences.
        // V5 (2026-11-30): short non-Czech lines under junk labels of Czech meetings; voices merged from 0.70.
        let key = "transcriptsImprovedV5"
        if auto, UserDefaults.standard.bool(forKey: key) { next?(); return }
        let urls = meetings.map(\.url).filter { !isWorking($0) }
        batchBusy.formUnion(urls)
        Task {
            let results = await Task.detached(priority: .utility) {
                urls.map { TranscriptCleanup.improve($0) }
            }.value
            batchBusy.subtract(urls)
            UserDefaults.standard.set(true, forKey: key)
            let changed = results.filter(\.changed).count
            let noise = results.reduce(0) { $0 + $1.noise }
            let echo = results.reduce(0) { $0 + $1.echo }
            let merges = results.reduce(0) { $0 + $1.merges.count }
            Diagnostics.log("čištění", "hromadně: schůzek \(urls.count), změněno \(changed), šum \(noise), ozvěna \(echo), hlasy \(merges)")
            refreshMeetings()
            loadSelected()
            next?()
            if changed > 0 || !auto {
                panels.showToast(title: L10n.f("Vylepšeno přepisů: %d", changed),
                                 message: L10n.f("Šum: %d, ozvěna: %d, sloučené hlasy: %d. Původní verze jsou uložené vedle.", noise, echo, merges),
                                 primary: nil, secondary: nil)
            }
        }
    }

    /// The whole transcript of a meeting as plain text for other people (`MeetingShare.plainText`), nil when
    /// the file cannot be read or has no transcript lines yet (an error says so).
    private func shareableTranscript(_ meeting: MeetingFile) -> String? {
        guard let markdown = try? String(contentsOf: meeting.url, encoding: .utf8) else {
            lastError = L10n.t("Přepis se nepodařilo načíst.")
            return nil
        }
        let text = MeetingShare.plainText(title: meeting.title, date: meeting.date, markdown: markdown,
                                          draft: isWorking(meeting.url))
        guard !text.isEmpty else {
            lastError = L10n.t("Přepis je zatím prázdný.")
            return nil
        }
        return text
    }

    /// Starts the shared-screen screenshots of the current recording, when they are on and not running yet.
    private func startScreenWatch() {
        guard captureSharedScreens, isMeetingRecording, !screenWatch.isRunning, let file = notetaker.currentFile else { return }
        // People of the call from the saved participants and the known voices: no accessibility walk per screen.
        let known = speakerProfiles.map(\.name)
        screenWatch.begin(transcript: file, startedAt: notetaker.recordingStartedAt ?? Date(),
                          names: { TeamsParticipants.load(for: file) + known })
    }

    /// Moves one shared-screen screenshot of the open meeting to the Trash.
    func removeScreen(_ screen: MeetingScreen) {
        guard let url = selected?.url else { return }
        do {
            try MeetingScreens.remove(screen, for: url)
            Diagnostics.log("obrazovka", "smazán snímek \(screen.file)")
        } catch {
            lastError = L10n.f("Snímek se nepodařilo smazat: %@", error.localizedDescription)
        }
        screens = MeetingScreens.load(for: url)
    }

    /// Copies the whole transcript of a meeting to the clipboard as plain text.
    func copyTranscript(_ meeting: MeetingFile) {
        guard let text = shareableTranscript(meeting) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Diagnostics.log("sdílení", "přepis zkopírován, znaků \(text.count)")
        panels.showToast(title: L10n.t("Přepis zkopírován"), message: meeting.title, primary: nil, secondary: nil)
    }

    /// Opens the macOS share menu (Mail, Messages, AirDrop, Notes…) with the whole transcript as a .txt file.
    func shareTranscript(_ meeting: MeetingFile) {
        guard let text = shareableTranscript(meeting) else { return }
        do {
            let url = try MeetingShare.writeFile(text: text, title: meeting.title)
            Diagnostics.log("sdílení", "přepis jako soubor, znaků \(text.count)")
            // After the menu that asked for it has closed, so the share menu opens at the pointer.
            DispatchQueue.main.async { [weak self] in
                if !MeetingShare.showPicker(for: url) { self?.lastError = L10n.t("Okno Dictum není otevřené, sdílení nejde ukázat.") }
            }
        } catch {
            lastError = L10n.f("Sdílení selhalo: %@", error.localizedDescription)
        }
    }

    /// Saves the open meeting as one Markdown file: the transcript, then the summary when there is one.
    func exportSelected() {
        guard let meeting = selected,
              let text = try? String(contentsOf: meeting.url, encoding: .utf8) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(meeting.title).md"
        guard panel.runModal() == .OK, let target = panel.url else { return }
        var out = text
        if !summary.isEmpty {
            out += "\n\n---\n\n# Shrnutí\n\n" + summary + "\n"
        }
        do {
            try out.write(to: target, atomically: true, encoding: .utf8)
            Diagnostics.log("export", "\(meeting.url.lastPathComponent) → \(target.lastPathComponent)")
        } catch {
            lastError = L10n.f("Export selhal: %@", error.localizedDescription)
        }
    }

    /// Imports a transcript (.md) or a Dictum recording (.wav) into the meetings folder.
    /// A recording gets its transcript made by the accurate second pass, as after a meeting.
    func importMeetingsFromPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedFileTypes = ["md"] + AudioImport.extensions
        panel.message = L10n.t("Vyber přepis (.md) nebo nahrávku (wav, m4a, mp3…).")
        guard panel.runModal() == .OK else { return }

        let folder = Notetaker.outputDirectory()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let displayFormatter = DateFormatter()
        displayFormatter.locale = Locale(identifier: "cs_CZ")
        displayFormatter.dateFormat = "d. M. yyyy H:mm"
        var last: URL?
        var recordings: [(source: URL, audio: URL, transcript: URL, heading: String)] = []
        let manager = FileManager.default
        for source in panel.urls {
            let name = source.deletingPathExtension().lastPathComponent
            // Starts with "schuzka-<date>" so the meeting list reads the date from the name. Unique, so two files
            // with the same name in the same second never overwrite each other.
            let stem = "schuzka-\(formatter.string(from: Date())) \(name)"
            var base = stem
            var counter = 2
            while manager.fileExists(atPath: folder.appendingPathComponent("\(base).md").path)
                    || manager.fileExists(atPath: folder.appendingPathComponent("\(base).wav").path)
                    || recordings.contains(where: { $0.transcript.lastPathComponent == "\(base).md" }) {
                base = "\(stem) \(counter)"
                counter += 1
            }
            let transcript = folder.appendingPathComponent("\(base).md")
            if source.pathExtension.lowercased() == "md" {
                do {
                    try manager.copyItem(at: source, to: transcript)
                    Diagnostics.log("import", "\(source.lastPathComponent) → \(transcript.lastPathComponent)")
                    last = transcript
                } catch {
                    lastError = L10n.f("Import selhal: %@", error.localizedDescription)
                }
            } else {
                let heading = "# \(name) · \(displayFormatter.string(from: Date()))\n\n"
                recordings.append((source, folder.appendingPathComponent("\(base).wav"), transcript, heading))
            }
        }
        refreshMeetings()
        if let last {
            UserDefaults.standard.set(true, forKey: "importedMeetings")
            selected = meetings.first { $0.url == last }
        }
        if !panel.urls.isEmpty, recordings.isEmpty {
            panels.showToast(title: L10n.t("Import hotový"),
                             message: L10n.f("Přepisů importováno: %d", panel.urls.count),
                             primary: nil, secondary: nil)
        }
        guard !recordings.isEmpty else { return }

        // Decoding and resampling a long recording takes seconds: off the main thread, the meeting
        // marked busy meanwhile. Each recording then gets the accurate pass, as after a meeting.
        for item in recordings { converting.insert(item.transcript) }
        Task {
            for item in recordings {
                let outcome: Error? = await Task.detached(priority: .utility) {
                    do {
                        try AudioImport.importRecording(item.source, as: item.audio)
                        try item.heading.write(to: item.transcript, atomically: true, encoding: .utf8)
                        return nil
                    } catch {
                        return error
                    }
                }.value
                converting.remove(item.transcript)
                if let outcome {
                    lastError = L10n.f("Import selhal: %@", outcome.localizedDescription)
                    continue
                }
                Diagnostics.log("import", "\(item.source.lastPathComponent) → \(item.transcript.lastPathComponent)")
                UserDefaults.standard.set(true, forKey: "importedMeetings")
                refineMeeting(at: item.transcript, manual: true)
            }
            refreshMeetings()
            panels.showToast(title: L10n.t("Import hotový"),
                             message: L10n.f("Nahrávek k přepisu: %d. Přepis se zpřesní na pozadí.", recordings.count),
                             primary: nil, secondary: nil)
        }
    }

    /// Imported recordings being decoded, before their accurate pass starts.
    @Published private(set) var converting: Set<URL> = []

    /// Renames a meeting: the name in the transcript heading "# name · date". The file name stays as it is.
    func renameMeeting(_ meeting: MeetingFile, to newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != meeting.title else { return }
        guard !isBusy(meeting.url) else { return }
        guard let text = try? String(contentsOf: meeting.url, encoding: .utf8) else { return }
        let renamed = Self.renamedTranscript(text, to: clean, start: meeting.date)
        Diagnostics.log("přejmenování", meeting.url.lastPathComponent)
        do {
            try renamed.write(to: meeting.url, atomically: true, encoding: .utf8)
        } catch {
            lastError = L10n.f("Přejmenování selhalo: %@", error.localizedDescription)
            return
        }
        // A name the user typed is never replaced by a generated one.
        MeetingTitles.save(.init(source: .user, original: meeting.title), for: meeting.url)
        refreshMeetings()
        if selected?.url == meeting.url {
            selected = meetings.first { $0.url == meeting.url }
        }
        panels.showToast(title: L10n.t("Schůzka přejmenována"), message: clean, primary: nil, secondary: nil)
    }

    /// Joins meetings that are one call (recording stopped and started again). Asks first; the parts go to the Trash.
    func mergeMeetings(_ items: [MeetingFile]) {
        guard items.count >= 2 else { return }
        guard !isMeetingRecording, !isFinalizing else {
            lastError = L10n.t("Nahrávanou schůzku nejde přesunout.")
            return
        }
        // A summary being written would land on the merged meeting with the content of one part only.
        guard !items.contains(where: { isBusy($0.url) || summarizing.contains($0.url) }) else { return }
        let alert = NSAlert()
        alert.messageText = L10n.t("Sloučit vybrané schůzky?")
        alert.informativeText = L10n.t("Přepis a zvuk se spojí do nejstarší schůzky. Ostatní soubory se přesunou do koše.")
        alert.addButton(withTitle: L10n.t("Sloučit"))
        alert.addButton(withTitle: L10n.t("Zrušit"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // Reading and writing audio of several hours takes seconds: run off the main thread, and lock the files meanwhile.
        let parts = items.map { MeetingMerge.Part(transcript: $0.url, start: $0.date) }
        let urls = items.map(\.url)
        refining.formUnion(urls)
        lastError = L10n.t("Slučuji schůzky…")
        Task {
            do {
                let merged = try await Task.detached(priority: .utility) {
                    try MeetingMerge.merge(parts)
                }.value
                refining.subtract(urls)
                lastError = nil
                selected = nil
                refreshMeetings()
                selected = meetings.first { $0.url == merged }
                Diagnostics.log("sloučení", "\(urls.count) schůzek → \(merged.lastPathComponent)")
            } catch {
                refining.subtract(urls)
                lastError = L10n.f("Sloučení selhalo: %@", error.localizedDescription)
            }
        }
    }

    /// Installs a newer release (UpdateChecker) when nothing records, refines, converts or summarizes; Dictum restarts.
    func installUpdate(_ release: UpdateChecker.Release) async {
        await UpdateChecker.shared.install(release) {
            !isMeetingRecording && !isFinalizing && !isDictating && refining.isEmpty && converting.isEmpty
                && summarizing.isEmpty && batchBusy.isEmpty
        }
        if let message = UpdateChecker.shared.message, !UpdateChecker.shared.installing, UpdateChecker.shared.available != nil {
            lastError = message
        }
    }

    /// Moves a meeting with all its files (transcript, audio, notes, summary, speaker and participant data) to the Trash.
    /// Asks first. Nothing is deleted for good, so it can be restored from the Trash.
    func deleteMeeting(_ meeting: MeetingFile) {
        guard !(isMeetingRecording && notetaker.currentFile == meeting.url) else {
            lastError = L10n.t("Nahrávanou schůzku nejde smazat.")
            return
        }
        guard !isBusy(meeting.url) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("Smazat schůzku?")
        alert.informativeText = L10n.f("„%@“ se přesune do koše spolu s přepisem a zvukem. Obnovit ji půjde z koše.", meeting.title)
        alert.addButton(withTitle: L10n.t("Smazat"))
        alert.addButton(withTitle: L10n.t("Zrušit"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let files = [meeting.url]
            + Self.companionFiles(of: meeting.url)
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.trashItem(at: file, resultingItemURL: nil)
        }
        if selected == meeting { selected = nil }
        Diagnostics.log("schůzka", "přesunuta do koše: \(meeting.url.lastPathComponent)")
        refreshMeetings()
    }

    func moveMeeting(_ meeting: MeetingFile, toFolder folder: String?) {
        guard meeting.url != notetaker.currentFile || !isMeetingRecording else {
            lastError = L10n.t("Nahrávanou schůzku nejde přesunout.")
            return
        }
        guard !isBusy(meeting.url) else { return }
        let base = Notetaker.outputDirectory()
        let targetDirectory = folder.map { base.appendingPathComponent($0, isDirectory: true) } ?? base
        let target = targetDirectory.appendingPathComponent(meeting.url.lastPathComponent)
        guard target != meeting.url else { return }
        do {
            try FileManager.default.moveItem(at: meeting.url, to: target)
        } catch {
            lastError = error.localizedDescription
            return
        }
        for companion in Self.companionFiles(of: meeting.url) {
            let destination = targetDirectory.appendingPathComponent(companion.lastPathComponent)
            try? FileManager.default.moveItem(at: companion, to: destination)
        }
        if selected == meeting {
            selected = nil
        }
        refreshMeetings()
        if let moved = meetings.first(where: { $0.url == target }) {
            selected = moved
        }
    }

    func refreshMeetings() {
        refreshFolders()
        let directory = Notetaker.outputDirectory()
        // Transcripts live at the top level and inside folders.
        var urls: [URL] = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders {
            let inside = (try? FileManager.default.contentsOfDirectory(
                at: directory.appendingPathComponent(folder, isDirectory: true),
                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            urls.append(contentsOf: inside)
        }
        let found = Self.meetingFiles(urls.filter { $0.pathExtension == "md" }, cache: &meetingScanCache)
        // Published only when something changed: every assignment redraws the whole meeting list and the menu bar.
        if found != meetings { meetings = found }
    }

    /// What `meetingFiles` read from each transcript, by file, with the modification date and size it had then.
    struct MeetingScan {
        var modified: Date
        var size: Int
        var file: MeetingFile
        var hasLines: Bool
    }
    private var meetingScanCache: [URL: MeetingScan] = [:]

    /// The meetings among these transcripts, newest first: only files with at least one transcript line (empty test
    /// starts stay on disk, hidden). A file is read only when its modification date or size changed since `cache`
    /// saw it; during a recording the list was rebuilt every 10 s by reading every transcript twice.
    nonisolated static func meetingFiles(_ urls: [URL], cache: inout [URL: MeetingScan]) -> [MeetingFile] {
        var seen = Set<URL>()
        let files = urls.compactMap { url -> MeetingFile? in
            seen.insert(url)
            // A URL keeps resource values it has read before; a changed file must show its new date and size.
            var fresh = url
            fresh.removeAllCachedResourceValues()
            let values = try? fresh.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate ?? .distantPast
            let size = values?.fileSize ?? -1
            if let known = cache[url], known.modified == modified, known.size == size {
                return known.hasLines ? known.file : nil
            }
            let text = try? String(contentsOf: url, encoding: .utf8)
            let file = MeetingFile(url: url, date: startDate(of: url) ?? modified, heading: text.flatMap(headingTitle(text:)))
            let hasLines = text?.contains("**") ?? false
            cache[url] = MeetingScan(modified: modified, size: size, file: file, hasLines: hasLines)
            return hasLines ? file : nil
        }
        cache = cache.filter { seen.contains($0.key) }
        return files.sorted { $0.date > $1.date }
    }

    /// Files that belong to a transcript and sit next to it: audio, notes, summary, speaker samples, backup.
    nonisolated static func companionFiles(of transcript: URL) -> [URL] {
        [
            Notetaker.audioURL(for: transcript),
            notesURL(for: transcript),
            summaryURL(for: transcript),
            SpeakerSample.sidecarURL(for: transcript),
            transcript.appendingPathExtension("bak"),
            transcript.appendingPathExtension("orig"),
            SpeakerSample.sidecarURL(for: transcript).appendingPathExtension("orig"),
            TeamsParticipants.fileURL(for: transcript),
            SpeakingWatch.fileURL(for: transcript),
            MeetingTitles.originURL(for: transcript),
            summaryURL(for: transcript).appendingPathExtension("bak"),
            transcript.appendingPathExtension("pre-cleanup-V5"),
            MeetingScreens.folder(for: transcript)
        ].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// True when the transcript has at least one "**Speaker** _mm:ss_: text" line.
    static func hasTranscriptLines(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains("**")
    }

    /// Meeting the current answer belongs to; the answer is cleared when another meeting opens.
    private var answerURL: URL?

    private func loadSelected() {
        if answerURL != selected?.url {
            answer = ""
            answerURL = nil
        }
        guard let selected else {
            entries = []
            meetingNotes = ""
            summary = ""
            screens = []
            return
        }
        let text = (try? String(contentsOf: selected.url, encoding: .utf8)) ?? ""
        let parsed = Self.parse(text)
        // Colours first: the views drawn for the new entries read them.
        TranscriptBubble.assignColors(parsed.map(\.speaker))
        entries = parsed
        meetingNotes = (try? String(contentsOf: Self.notesURL(for: selected.url), encoding: .utf8)) ?? ""
        summary = (try? String(contentsOf: Self.summaryURL(for: selected.url), encoding: .utf8)) ?? ""
        hasAudio = FileManager.default.fileExists(atPath: Notetaker.audioURL(for: selected.url).path)
        screens = MeetingScreens.load(for: selected.url)
        // An older meeting without a real summary gets one when it is opened (Claude or the on-device model).
        if !entries.isEmpty { autoSummarizeIfNeeded(selected.url) }
    }

    // MARK: - Re-transcription

    /// True when the selected meeting has its audio saved, so it can be transcribed again.
    @Published private(set) var hasAudio = false
    var isRetranscribing: Bool { selected.map { refining.contains($0.url) } ?? false }

    /// Transcribes the selected meeting again from its saved audio. The previous transcript is kept as `.md.bak`.
    func retranscribeSelected() {
        guard let meeting = selected, !isBusy(meeting.url) else { return }
        guard FileManager.default.fileExists(atPath: Notetaker.audioURL(for: meeting.url).path) else {
            lastError = L10n.t("K této schůzce není uložený zvuk.")
            return
        }
        let backup = meeting.url.appendingPathExtension("bak")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.copyItem(at: meeting.url, to: backup)
        lastError = nil
        refineMeeting(at: meeting.url, manual: true)
    }

    // MARK: - Summary

    /// Summary of the selected meeting, kept in `<schůzka>.summary.txt` (not listed as a meeting).
    @Published private(set) var summary: String = ""

    nonisolated static func summaryURL(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("summary.txt")
    }

    /// Question about the open meeting, answered from its transcript by the language model (Ollama, or Claude).
    func askSelected(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = selected?.url, !q.isEmpty, !isAsking else { return }
        guard LanguageModel.isAvailable else {
            lastError = L10n.t("Dotazy na schůzku potřebují jazykový model: Ollama, nebo Claude v Nastavení → Propojení.")
            return
        }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var transcript = RuleSummarizer.usableLines(text).joined(separator: "\n")
        if let limit = LanguageModel.chunkLimit, transcript.count > limit {
            // Too long for the local model: the summary and the lines that share words with the question.
            let source = Self.LibrarySource(title: selected?.title ?? "", date: selected?.date ?? Date(), transcript: text,
                                            summary: (try? String(contentsOf: Self.summaryURL(for: url), encoding: .utf8)) ?? "")
            transcript = Self.libraryContext(question: q, sources: [source], limit: limit, linesPerMeeting: 150)
        }
        isAsking = true
        answer = ""
        answerURL = url
        Task {
            defer { isAsking = false }
            do {
                let reply = try await LanguageModel.send(
                    system: Self.meetingAnswerInstructions(),
                    user: "Přepis schůzky:\n" + transcript + "\n\nOtázka: " + q,
                    maxTokens: 1_000)
                // A late answer never lands under another meeting.
                guard selected?.url == url else { return }
                answer = reply
            } catch {
                lastError = L10n.f("Dotaz selhal: %@", error.localizedDescription)
            }
        }
    }

    @Published private(set) var answer: String = ""
    @Published private(set) var isAsking = false

    /// Instructions for a question about one meeting.
    nonisolated static func meetingAnswerInstructions(userName: String = NSFullUserName()) -> String {
        "Odpovídej česky. Vycházej jen z přepisu schůzky, který dostaneš. Když odpověď v přepisu není, napiš to. "
            + userAddressRule(userName: userName)
    }

    /// The user asks and is "Já" in the transcript, where others call them by name in the vocative ("Jirko"). Copied
    /// into an answer it read "informovat Adama (nebo Jirko)" (2026-12-02): the answer speaks to the user instead, and
    /// a third person's name is declined.
    nonisolated static func userAddressRule(userName: String = NSFullUserName()) -> String {
        let first = userName.split(separator: " ").first.map(String.init) ?? ""
        let who = first.isEmpty ? "uživatel" : "uživatel (\(first))"
        return "Mluvčí Já je \(who), který se ptá; ostatní ho v přepisu oslovují i zdrobněle (5. pád, např. „Jirko“). "
            + "O něm piš ve 2. osobě: ty, tebe, tobě, s tebou, abys, nikdy jeho jménem ani oslovením z přepisu, "
            + "i když se ptá v 1. osobě (já, mně): na „Co po mně chtěli?“ odpověz „Chtěli po tobě, abys…“. "
            + "Jména ostatních lidí skloňuj podle věty (Adam, Adama, Adamovi, s Adamem), oslovení z přepisu nepřebírej."
    }

    /// Meetings whose summary is being made right now.
    @Published private(set) var summarizing: Set<URL> = [] { didSet { Perf.noteBusy() } }
    /// The selected meeting's summary is being made.
    var isSummarizing: Bool { selected.map { summarizing.contains($0.url) } ?? false }
    /// Meetings already summarized on their own in this run (successfully or not): never tried twice.
    private var autoSummaryTried: Set<URL> = []
    /// An automatic summary failed in this run. Its error is shown once, not for every meeting opened.
    private var autoSummaryErrorShown = false

    /// A summary written by the fallback rules (no language model), which a real model may replace.
    nonisolated static func isRuleSummary(_ text: String) -> Bool {
        text.contains("Souhrn podle pravidel")
    }

    /// A language model can write summaries and names: Ollama, Claude switched on, or Apple's on-device model.
    var canWriteSummaries: Bool {
        LanguageModel.isAvailable || MeetingSummarizer.unavailableReason() == nil
    }

    func summarizeSelected() {
        guard let url = selected?.url, !isBusy(url) else { return }
        summarize(url: url, auto: false)
    }

    /// Makes the summary of one meeting and saves it next to the transcript. `auto`: started by Dictum
    /// (after a meeting, or when a meeting without a summary is opened), so no toast, and only the first
    /// failure of the run is shown. A meeting without a name, or with a name made by the rules, gets one too.
    func summarize(url: URL, auto: Bool) {
        guard !summarizing.contains(url) else { return }
        let transcript = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard !RuleSummarizer.usableLines(transcript).isEmpty else { return }
        summarizing.insert(url)
        if !auto { lastError = nil }
        let notes = (try? String(contentsOf: Self.notesURL(for: url), encoding: .utf8)) ?? ""
        Diagnostics.log("souhrn", "start \(auto ? "auto" : "ručně"): \(url.lastPathComponent)")
        Task {
            defer {
                summarizing.remove(url)
                // A refine held for the summary (`pumpRefines`) can start now.
                pumpRefines()
                // The last summary and its name are done: the local model is freed now, not a minute later.
                releaseLanguageModelWhenIdle()
            }
            do {
                let text = try await MeetingSummarizer.summarize(transcript: transcript, notes: notes,
                                                                 participants: TeamsParticipants.load(for: url),
                                                                 screenText: MeetingScreens.summaryText(MeetingScreens.load(for: url)))
                // The meeting may have been renamed or moved meanwhile: write only where it still is.
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try text.write(to: Self.summaryURL(for: url), atomically: true, encoding: .utf8)
                Diagnostics.log("souhrn", "hotovo, znaků \(text.count): \(url.lastPathComponent)")
                if selected?.url == url { summary = text }
                if !Self.isRuleSummary(text), Self.needsModelTitle(url) {
                    await nameMeeting(at: url, summary: text)
                } else if Self.isRuleSummary(text) {
                    // No summary from the model to name it by: named from the transcript (nothing when it has a name).
                    await nameMeeting(at: url)
                }
                if !auto {
                    panels.showToast(title: L10n.t("Souhrn je hotový"),
                                     message: Self.headingTitle(of: url) ?? url.deletingPathExtension().lastPathComponent,
                                     primary: nil, secondary: nil)
                }
            } catch {
                Diagnostics.log("souhrn", "selhal: \(error.localizedDescription)")
                if !auto || !autoSummaryErrorShown {
                    autoSummaryErrorShown = autoSummaryErrorShown || auto
                    lastError = L10n.f("Shrnutí selhalo: %@", error.localizedDescription)
                }
                // After a refine the meeting is named from its summary only: without one it is named from the transcript.
                // Also after a manual summary: one running when the refine ended took the place of the automatic one.
                await nameMeeting(at: url)
            }
        }
    }

    /// Summarizes the meeting on its own when it has no summary yet, or only one made by the rules, and a
    /// language model is available. At most once per meeting and run. Not while the meeting records or refines.
    /// True when the summary started, or waits for the end of a recording or for the Mac (`LoadGovernor`): the meeting
    /// is then named from it. False when none will be made.
    @discardableResult
    func autoSummarizeIfNeeded(_ url: URL) -> Bool {
        // Test and render runs (selftest, UI render, eval, reprocess) never send anything on their own.
        let env = ProcessInfo.processInfo.environment
        guard ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS"].allSatisfy({ env[$0] == nil }) else { return false }
        guard canWriteSummaries, !autoSummaryTried.contains(url), !summarizing.contains(url),
              !refining.contains(url), !converting.contains(url),
              !((isMeetingRecording || isFinalizing) && url == notetaker.currentFile) else { return false }
        let existing = (try? String(contentsOf: Self.summaryURL(for: url), encoding: .utf8)) ?? ""
        guard existing.isEmpty || Self.isRuleSummary(existing) else { return false }
        // A microphone test or an empty lobby: nothing to summarize, and no error to show for it.
        let transcript = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard MeetingSummarizer.hasEnoughContent(transcript) else { return false }
        // The language model is heavy: while a meeting records, the summary waits for its end.
        if recordingBusy {
            whenNotRecording("souhrn \(url.lastPathComponent)") { [weak self] in self?.autoSummarizeIfNeeded(url) }
            return true
        }
        // Memory pressure, a call Dictum does not record, Low Power Mode: the summary waits (at most 30 min).
        if loadHolds("souhrn \(url.lastPathComponent)", category: "souhrn", what: "souhrn") {
            heldSummaries.insert(url)
            scheduleLoadRecheck()
            return true
        }
        heldSummaries.remove(url)
        autoSummaryTried.insert(url)
        summarize(url: url, auto: true)
        return true
    }

    // MARK: - Automatic work held for the Mac (memory, calls, Low Power Mode)

    /// Automatic summaries waiting for the Mac (`LoadGovernor.startHoldReason`), looked at again by `loadRecheckTimer`.
    private var heldSummaries: Set<URL> = []
    /// When each held item first waited, by key ("souhrn <file>", "zpřesnění <file>"); cleared when it starts.
    private var loadHoldSince: [String: Date] = [:]
    private var loadRecheckTimer: Timer?

    /// The Mac's state for `LoadGovernor`: memory pressure, temperature, Low Power Mode, and a call window open that
    /// Dictum does not record (a recorded call holds automatic work through `recordingBusy` already).
    private func loadState() -> LoadGovernor.State {
        LoadGovernor.current(callActive: lastCallTitle != nil && lastCallTitle != endedCallTitle && !isMeetingRecording)
    }

    /// True while automatic work `key` must wait for the Mac. Logs once per item why it waits, and once when it stops
    /// waiting after `LoadGovernor.maxStartWait`.
    private func loadHolds(_ key: String, category: String, what: String) -> Bool {
        let now = Date()
        switch LoadGovernor.startDecision(loadState(), waitingSince: loadHoldSince[key], now: now) {
        case .start:
            if let since = loadHoldSince.removeValue(forKey: key) {
                Diagnostics.log(category, "\(what) už neodloženo po \(Int(now.timeIntervalSince(since))) s: \(key)")
            }
            return false
        case .giveUp(let reason):
            let since = loadHoldSince.removeValue(forKey: key) ?? now
            Diagnostics.log(category, "\(what) spouštím i tak po \(Int(now.timeIntervalSince(since))) s čekání (\(reason)): \(key)")
            return false
        case .hold(let reason):
            if loadHoldSince[key] == nil {
                loadHoldSince[key] = now
                Diagnostics.log(category, "\(what) odloženo: \(reason): \(key)")
            }
            return true
        }
    }

    /// Looks at held work again every `LoadGovernor.recheckInterval` while some waits: summaries first, so a refine
    /// held at the same time then waits for the summary as usual.
    private func scheduleLoadRecheck() {
        guard loadRecheckTimer == nil else { return }
        loadRecheckTimer = Timer.scheduledTimer(withTimeInterval: LoadGovernor.recheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for url in self.heldSummaries.sorted(by: { $0.path < $1.path }) {
                    // One summary at a time: held ones start one per tick, not all at once when the Mac calms down.
                    guard self.summarizing.isEmpty else { break }
                    let started = self.autoSummarizeIfNeeded(url)
                    let step = Self.heldSummaryStep(started: started, fileBusy: self.isWorking(url))
                    guard step != .keep else { continue }
                    self.heldSummaries.remove(url)
                    self.loadHoldSince["souhrn \(url.lastPathComponent)"] = nil
                    // Nothing to summarize any more (deleted, summarized by hand): named from the transcript instead.
                    // Not while its file is busy: the refine or summary running on it names it when it ends.
                    if step == .dropAndName { Task { await self.nameMeeting(at: url) } }
                }
                self.pumpRefines()
                // Items no longer waiting (removed from the queue, deleted) keep no timer running.
                let waiting = Set(self.heldSummaries.map { "souhrn \($0.lastPathComponent)" }
                                  + self.refineQueue.map { "zpřesnění \($0.lastPathComponent)" })
                self.loadHoldSince = self.loadHoldSince.filter { waiting.contains($0.key) }
                if self.heldSummaries.isEmpty, self.loadHoldSince.isEmpty {
                    self.loadRecheckTimer?.invalidate()
                    self.loadRecheckTimer = nil
                }
            }
        }
    }

    /// What the recheck timer does with a held summary: `started` is `autoSummarizeIfNeeded`'s answer (true: it
    /// started or still waits), `fileBusy` is `isWorking`. Pure, for the self-test.
    enum HeldSummaryStep: Equatable { case keep, drop, dropAndName }
    nonisolated static func heldSummaryStep(started: Bool, fileBusy: Bool) -> HeldSummaryStep {
        started ? .keep : fileBusy ? .drop : .dropAndName
    }

    /// True when the local language model may be freed: no summary or name runs or is still to come. Pure, for the
    /// self-test. Requests of other parts (library questions, videos, MCP) are covered by `OllamaConnector.unload`.
    nonisolated static func mayReleaseLanguageModel(summarizing: Bool, modelWorkAfterRefine: Bool, naming: Int, asking: Bool,
                                                    deferredLabels: [String]) -> Bool {
        !summarizing && !modelWorkAfterRefine && naming == 0 && !asking
            && !deferredLabels.contains { $0.hasPrefix("název") || $0.hasPrefix("souhrn") }
    }

    /// Frees the local language model (`OllamaConnector.unload`) once no summary runs and no name or summary is still
    /// to come from a finished refine. Held summaries do not keep it: they wait minutes.
    private func releaseLanguageModelWhenIdle() {
        guard Self.mayReleaseLanguageModel(summarizing: !summarizing.isEmpty, modelWorkAfterRefine: modelWorkAfterRefine != nil,
                                           naming: namingInFlight, asking: isAsking,
                                           deferredLabels: deferredWork.map(\.label)) else { return }
        OllamaConnector.unload()
    }

    // MARK: - Heavy work held during a recording

    /// Work Dictum starts on its own (summaries, learning over saved meetings), held while a meeting records, by label.
    private var deferredWork: [(label: String, run: () -> Void)] = []

    /// Runs `work` now, or after the recording when one starts, runs or is being saved. The same label is queued once.
    func whenNotRecording(_ label: String, _ work: @escaping () -> Void) {
        guard recordingBusy else { work(); return }
        guard !deferredWork.contains(where: { $0.label == label }) else { return }
        deferredWork.append((label, work))
        Diagnostics.log("výkon", "odloženo na konec nahrávání: \(label)")
    }

    private func runDeferredWork() {
        guard !recordingBusy, !deferredWork.isEmpty else { return }
        let work = deferredWork
        deferredWork.removeAll()
        Diagnostics.log("výkon", "po nahrávání spouštím odložené: \(work.map(\.label).joined(separator: ", "))")
        for item in work { item.run() }
    }

    // MARK: - Recordings cut short by a crash

    /// Recordings a crash or a kill cut short: their audio parts are still on disk (RecordingSpool). The WAV is
    /// assembled from them, the transcript gets a note (or is created), and the usual refine pass is queued.
    /// Not in test, render or evaluation runs.
    func recoverCrashedRecordings() {
        let env = ProcessInfo.processInfo.environment
        guard ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil })
        else { return }
        let leftovers = RecordingSpool.leftovers(in: Notetaker.outputDirectory())
            .filter { !((isMeetingRecording || isStartingMeeting || isFinalizing) && $0 == notetaker.currentFile) }
        guard !leftovers.isEmpty else { return }
        batchBusy.formUnion(leftovers)
        Task {
            for transcript in leftovers {
                let start = Self.startDate(of: transcript) ?? Date()
                let outcome = await Task.detached(priority: .userInitiated) { () -> (RecordingSpool.Recovery?, String?) in
                    do { return (try RecordingSpool.recover(transcript, start: start), nil) } catch { return (nil, error.localizedDescription) }
                }.value
                batchBusy.remove(transcript)
                switch outcome.0 {
                case .assembled(let frames)?:
                    Diagnostics.log("zvuk", "nahrávka obnovena po pádu: \(transcript.lastPathComponent), \(frames / 16_000 / 60) min \(frames / 16_000 % 60) s")
                    refreshMeetings()
                    refineMeeting(at: transcript)
                case .alreadySaved?:
                    Diagnostics.log("zvuk", "po pádu zbyly části zvuku, wav už byl celý: \(transcript.lastPathComponent)")
                    refreshMeetings()
                    if !FileManager.default.fileExists(atPath: SpeakerSample.sidecarURL(for: transcript).path) {
                        refineMeeting(at: transcript)
                    }
                case .assembledAs(let other, let frames)?:
                    // The WAV under this name belongs to another recording: the parts became a meeting of their own.
                    Diagnostics.log("zvuk", "nahrávka obnovena po pádu jako \(other.lastPathComponent) (\(transcript.lastPathComponent) už měl jiný zvuk), \(frames / 16_000 / 60) min \(frames / 16_000 % 60) s")
                    refreshMeetings()
                    refineMeeting(at: other)
                case .empty?:
                    Diagnostics.log("zvuk", "po pádu zbyly prázdné části zvuku, smazány: \(transcript.lastPathComponent)")
                case .inUse?:
                    // Another Dictum process (a debug build, a second copy) is recording into these parts right now.
                    Diagnostics.log("zvuk", "části zvuku \(transcript.lastPathComponent) právě nahrává jiný proces, nechávám je")
                case nil:
                    Diagnostics.log("zvuk", "obnova nahrávky po pádu selhala: \(transcript.lastPathComponent): \(outcome.1 ?? "?")")
                }
            }
        }
    }

    /// The meeting has no name of its own: a generic heading, one the rules made ("Thank · Psala · Samozřejmě"), one
    /// from the first minutes of the transcript, or a Teams name that lists people or a channel ("Bílý, Roman",
    /// "Meeting in Campaigns"). A name the user typed always stays.
    static func needsModelTitle(_ url: URL) -> Bool {
        let origin = MeetingTitles.origin(of: url)
        if origin?.source == .user || origin?.source == .calendar { return false }
        guard let name = headingTitle(of: url) else { return true }
        if (origin == nil && isRuleTitle(name)) || origin?.source == .transcript { return true }
        // A name with no known origin is replaced only while it is still the Teams name the recording started with.
        return origin == nil && MeetingTitles.isFileTitle(name, of: url) && MeetingTitles.isNoTopic(name, known: knownPeople(for: url))
    }

    /// Before a name is written by Dictum itself (model, summary, calendar): the transcript as it was, once, next to it
    /// (`.md.bak`). False when no backup could be made; the name is then not written.
    nonisolated static func backupBeforeRename(_ url: URL) -> Bool {
        let backup = url.appendingPathExtension("bak")
        let manager = FileManager.default
        if manager.fileExists(atPath: backup.path) { return true }
        return (try? manager.copyItem(at: url, to: backup)) != nil
    }

    /// People a meeting name may list: the Teams participants, the named speakers, and the saved voices.
    static func knownPeople(for url: URL) -> [String] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let speakers = SpeakerUnify.labels(in: text).filter { $0 != "Já" && !SpeakerNaming.isGeneric($0) }
        return TeamsParticipants.load(for: url) + speakers + SpeakerProfile.load().map(\.name)
    }

    /// A name made by `RuleSummarizer.title`: frequent words joined by " · ". People do not name meetings so.
    nonisolated static func isRuleTitle(_ name: String) -> Bool {
        name.contains(" · ")
    }

    // MARK: - Search and questions across all meetings

    /// Transcript, summary and notes of each meeting for the search, kept until one of the files changes.
    private var searchCache: [URL: (stamp: Date, text: String)] = [:]

    /// Everything searchable of one meeting: its transcript, summary and notes.
    func searchableText(_ url: URL) -> String {
        let files = [url, Self.summaryURL(for: url), Self.notesURL(for: url)]
        let stamp = files.compactMap {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }.max() ?? .distantPast
        if let hit = searchCache[url], hit.stamp == stamp { return hit.text }
        let text = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        searchCache[url] = (stamp, text)
        return text
    }

    /// Word starts of a meeting's transcript, summary and notes (`MeetingSearch.wordStarts`), kept until they change.
    private var topicCache: [URL: (stamp: Date, starts: Set<String>)] = [:]

    private func topicStarts(_ url: URL) -> Set<String> {
        let text = searchableText(url)
        let stamp = searchCache[url]?.stamp ?? .distantPast
        if let hit = topicCache[url], hit.stamp == stamp { return hit.starts }
        let starts = MeetingSearch.wordStarts(MeetingSearch.withoutTimes(text))
        topicCache[url] = (stamp, starts)
        return starts
    }

    /// The typed query weighted over the current meetings (`MeetingSearch.Query`), kept while both stay the same:
    /// the list asks for every meeting on every redraw.
    private var queryMemo: (query: String, meetings: [MeetingFile], weighted: MeetingSearch.Query)?

    func weightedQuery(_ query: String) -> MeetingSearch.Query {
        if let memo = queryMemo, memo.query == query, memo.meetings == meetings { return memo.weighted }
        var weighted = MeetingSearch.Query(query)
        if !weighted.isEmpty { weighted.weigh(meetings.map { topicStarts($0.url).union(MeetingSearch.wordStarts($0.title)) }) }
        queryMemo = (query, meetings, weighted)
        return weighted
    }

    /// Whether a meeting belongs in the list for a typed query: its name or a line has the query as typed, the
    /// meeting has the topic words of the query in any Czech form, anywhere in it ("kampaň black friday" finds
    /// "kampaně na Black Friday" across lines), or the query names one of its people. A long query need not have
    /// every word: three quarters of its weight do, so "jak jsou nastavené kampaně na media streaming package"
    /// finds the meetings about the package without "nastavené" (common words weigh little).
    func meetingMatches(_ meeting: MeetingFile, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        if meeting.title.localizedStandardContains(q) || searchSnippet(for: meeting.url, query: q) != nil { return true }
        let weighted = weightedQuery(q)
        if !weighted.isEmpty {
            let starts = topicStarts(meeting.url).union(MeetingSearch.wordStarts(meeting.title))
            let covered = weighted.covered(starts)
            let total = weighted.total
            if covered >= total - 0.000_1 || (weighted.stems.count >= 3 && covered >= total * 0.75) { return true }
        }
        return personMatching(q, in: meeting.url) != nil
    }

    /// The line of a meeting with the most weight of the query's topic words, shortened, for a meeting found by
    /// its topic.
    func topicSnippet(for url: URL, query: String) -> String? {
        let weighted = weightedQuery(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !weighted.isEmpty else { return nil }
        var best: (score: Double, line: String)?
        for raw in searchableText(url).split(separator: "\n") {
            let line = String(raw)
            let score = weighted.score(line)
            if score > (best?.score ?? 0) { best = (score, line) }
            if score >= weighted.total * 1.5 { break }
        }
        guard let line = best?.line else { return nil }
        var plain = line.replacingOccurrences(of: "**", with: "")
        if plain.hasPrefix("# ") { plain.removeFirst(2) }
        if plain.hasPrefix("- ") { plain.removeFirst(2) }
        plain = plain.replacingOccurrences(of: " _", with: " ").replacingOccurrences(of: "_: ", with: ": ")
        return plain.count > 110 ? String(plain.prefix(110)) + "…" : plain
    }

    /// The first line of the meeting that contains the query (case and diacritics ignored), shortened around
    /// the match. Nil when nothing matches or the query is empty.
    func searchSnippet(for url: URL, query: String) -> String? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        for raw in searchableText(url).split(separator: "\n") {
            if let snippet = Self.snippet(String(raw), query: q) { return snippet }
        }
        return nil
    }

    /// The line without Markdown marks, cut to about `radius` characters on each side of the query.
    nonisolated static func snippet(_ line: String, query: String, radius: Int = 42) -> String? {
        var plain = line.replacingOccurrences(of: "**", with: "")
        if plain.hasPrefix("# ") { plain.removeFirst(2) }
        if plain.hasPrefix("- ") { plain.removeFirst(2) }
        plain = plain.replacingOccurrences(of: " _", with: " ").replacingOccurrences(of: "_: ", with: ": ")
        guard let range = plain.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let start = plain.index(range.lowerBound, offsetBy: -radius, limitedBy: plain.startIndex) ?? plain.startIndex
        let end = plain.index(range.upperBound, offsetBy: radius, limitedBy: plain.endIndex) ?? plain.endIndex
        var cut = String(plain[start..<end]).trimmingCharacters(in: .whitespaces)
        if start > plain.startIndex { cut = "…" + cut }
        if end < plain.endIndex { cut += "…" }
        return cut
    }

    /// Last question asked about all meetings, its answer and the places it comes from.
    @Published private(set) var libraryQuestion = ""
    @Published private(set) var libraryAnswer = ""
    @Published private(set) var isAskingLibrary = false
    @Published private(set) var libraryExcerpts: [LibraryExcerpt] = []
    /// Meetings the last question read.
    @Published private(set) var librarySearched = 0
    /// False when nothing matched the last question and the newest summaries stood in.
    @Published private(set) var libraryDirect = true
    /// Questions asked in this session, newest first, to ask again with one click.
    @Published private(set) var libraryRecent: [String] = []

    // MARK: - People of the meetings

    /// `MeetingPeople.index` of the current list, reused while the list stays the same (the view asks on every
    /// redraw) and for at most 30 s, so a renamed speaker or new participants show soon.
    private var peopleMemo: (meetings: [MeetingFile], at: Date, index: [URL: [String]])?

    /// Each meeting's people (named speakers, Teams participants, known people in the title).
    func meetingPeopleIndex() -> [URL: [String]] {
        if let memo = peopleMemo, memo.meetings == meetings, Date().timeIntervalSince(memo.at) < 30 { return memo.index }
        let index = MeetingPeople.index(meetings.map { ($0.url, $0.title, $0.date) }, profiles: speakerProfiles.map(\.name))
        peopleMemo = (meetings, Date(), index)
        return index
    }

    func people(of url: URL) -> [String] {
        meetingPeopleIndex()[url] ?? []
    }

    /// Everyone met in the meetings, most meetings first.
    func peopleDirectory() -> [MeetingPeople.Person] {
        let index = meetingPeopleIndex()
        return MeetingPeople.directory(meetings.map { ($0.date, index[$0.url] ?? []) })
    }

    /// Whether the meeting has the person the list is narrowed to (true when none is chosen).
    func meetingHasFilteredPerson(_ url: URL) -> Bool {
        guard let person = personFilter else { return true }
        return people(of: url).contains { MeetingPeople.samePerson($0, person) }
    }

    /// The meeting's person a typed query names ("Kamily" → "Kamila Malá"), nil if none.
    func personMatching(_ query: String, in url: URL) -> String? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return people(of: url).first { MeetingPeople.matches(query, name: $0) }
    }

    /// Lines and summary points of all saved meetings that match `query`, best first (see MeetingSearch).
    /// With a person chosen, only that person's meetings.
    func searchMeetings(_ query: String, limit: Int = 60) -> [MeetingSearch.Hit] {
        let sources = meetings.filter { meetingHasFilteredPerson($0.url) }.map { meeting -> MeetingSearch.Source in
            let texts = MeetingSearch.texts(of: meeting.url)
            return MeetingSearch.Source(id: meeting.url.deletingPathExtension().lastPathComponent, url: meeting.url,
                                        title: meeting.title, date: meeting.date,
                                        transcript: texts.transcript, summary: texts.summary)
        }
        return MeetingSearch.search(query, in: sources, limit: limit)
    }

    /// Opens a search hit: its meeting, on the transcript at that line (or on the summary for a summary point).
    func openSearchHit(_ hit: MeetingSearch.Hit) {
        guard let meeting = meetings.first(where: { $0.url == hit.url }) else { return }
        section = .meetings
        if selected?.url != meeting.url { selected = meeting }
        if hit.isSummary {
            MeetingDetailTab.shared.select(.summary, for: meeting.url)
            return
        }
        MeetingDetailTab.shared.select(.transcript, for: meeting.url)
        TranscriptSearch.shared.query = ""
        // The same line in the loaded transcript: by time and text, else the nearest position.
        let target = entries.first { $0.time == hit.time && $0.text == hit.text }
            ?? entries.min { abs($0.index - hit.index) < abs($1.index - hit.index) }
        TranscriptFocus.shared.focus(target?.index)
    }

    func clearLibraryAnswer() {
        libraryAsk = nil
        libraryTask?.cancel()
        libraryTask = nil
        libraryQuestion = ""
        libraryAnswer = ""
        libraryExcerpts = []
        isAskingLibrary = false
    }

    /// The running question about all meetings and its token (see `askAllMeetings`).
    private var libraryTask: Task<Void, Never>?
    private var libraryAsk: UUID?

    /// Question about all meetings ("Jak jsou nastavené kampaně na media streaming package?").
    /// - First the places that answer it (`libraryExcerpts`): shown at once as numbered sources, so the user sees
    ///   where to look even before the model answers, and a click opens the meeting at that line.
    /// - Then the model answers from those excerpts only and cites them as [1], [2].
    /// Needs a language model (Ollama, or Claude).
    func askAllMeetings(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isAskingLibrary else { return }
        guard LanguageModel.isAvailable else {
            lastError = L10n.t("Dotazy na schůzky potřebují jazykový model: Ollama, nebo Claude v Nastavení → Propojení.")
            return
        }
        libraryQuestion = q
        libraryAnswer = ""
        libraryExcerpts = []
        libraryDirect = true
        libraryRecent.removeAll { $0 == q }
        libraryRecent.insert(q, at: 0)
        if libraryRecent.count > 6 { libraryRecent.removeLast(libraryRecent.count - 6) }
        isAskingLibrary = true
        let inputs = libraryInputs()
        let budget = Self.libraryBudget()
        // One ask at a time: closing the card or a new question makes the running one stale (asking the same
        // question again must not revive it, so a token, not the text).
        let ask = UUID()
        libraryAsk = ask
        libraryTask?.cancel()
        libraryTask = Task {
            defer { if libraryAsk == ask { isAskingLibrary = false } }
            let found = await Task.detached(priority: .userInitiated) {
                Self.libraryExcerpts(question: q, sources: inputs.sources, starts: inputs.starts, limit: budget.limit,
                                     maxExcerpts: budget.excerpts, perMeeting: budget.perMeeting)
            }.value
            guard libraryAsk == ask else { return }
            libraryExcerpts = found.excerpts
            librarySearched = found.searched
            libraryDirect = found.direct
            Diagnostics.log("dotaz", "napříč schůzkami: prohledáno \(found.searched), výpisů \(found.excerpts.count), "
                + "schůzek \(Set(found.excerpts.map(\.url)).count), přímo=\(found.direct), znaků kontextu \(found.text.count)")
            guard !found.excerpts.isEmpty else {
                libraryAnswer = L10n.t("Ve schůzkách jsem k tomu nic nenašel. Zkus jiná slova, třeba název kampaně nebo jméno.")
                return
            }
            do {
                let reply = try await LanguageModel.send(system: Self.libraryInstructions(),
                                                         user: Self.libraryPrompt(question: q, context: found),
                                                         maxTokens: 1_500, temperature: 0.1)
                guard libraryAsk == ask else { return }
                let cleaned = Self.cleanedLibraryAnswer(reply, excerpts: found.excerpts.count)
                // The places found stay useful when the model says nothing usable.
                libraryAnswer = cleaned.isEmpty ? L10n.t("Model neodpověděl. Nalezená místa jsou níže.") : cleaned
            } catch {
                guard libraryAsk == ask, !Task.isCancelled else { return }
                libraryAnswer = L10n.f("Model neodpověděl (%@). Nalezená místa jsou níže.", error.localizedDescription)
            }
        }
    }

    /// The meetings a question about all meetings reads (with a person chosen, only theirs), with their word starts
    /// from the search cache, gathered on the main actor; the excerpts are cut from them off it.
    private func libraryInputs() -> (sources: [LibrarySource], starts: [Set<String>]) {
        let chosen = meetings.filter { meetingHasFilteredPerson($0.url) }
        let sources = chosen.map { meeting in
            LibrarySource(title: meeting.title, date: meeting.date,
                          transcript: (try? String(contentsOf: meeting.url, encoding: .utf8)) ?? "",
                          summary: (try? String(contentsOf: Self.summaryURL(for: meeting.url), encoding: .utf8)) ?? "",
                          url: meeting.url)
        }
        let starts = chosen.map { topicStarts($0.url).union(MeetingSearch.wordStarts($0.title)) }
        return (sources, starts)
    }

    /// How much a question about all meetings sends: the local model reads less at once and answers better from
    /// fewer, closer excerpts (gemma3:4b mixed in a summary of another meeting from 29 000 characters, 2026-12-16).
    nonisolated static func libraryBudget(chunkLimit: Int? = LanguageModel.chunkLimit) -> (limit: Int, excerpts: Int, perMeeting: Int) {
        chunkLimit == nil ? (45_000, 60, 14) : (9_000, 14, 6)
    }

    /// The request a question about all meetings sends: instructions, and the excerpts with the question.
    func libraryRequest(for question: String) -> (system: String, user: String, context: LibraryContext) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputs = libraryInputs()
        let budget = Self.libraryBudget()
        let found = Self.libraryExcerpts(question: q, sources: inputs.sources, starts: inputs.starts, limit: budget.limit,
                                         maxExcerpts: budget.excerpts, perMeeting: budget.perMeeting)
        return (Self.libraryInstructions(), Self.libraryPrompt(question: q, context: found), found)
    }

    /// Instructions for a question about all meetings. Steps and the citation format: gemma3:4b with rules only put
    /// "[1][5]" in front of each line and retold every excerpt in turn; with an example sentence it copied the
    /// sentence into answers (2026-12-16), so the example has no content.
    nonisolated static func libraryInstructions(userName: String = NSFullUserName()) -> String {
        let first = userName.split(separator: " ").first.map(String.init) ?? ""
        let owner = first.isEmpty ? "uživatel" : "uživatel (\(first))"
        // A short address rule: the full one names grammatical cases ("5. pád"), and gemma3:4b then wrote
        // citations as "[7. pád]" (2026-12-16).
        return """
        Odpovídáš na otázku jen z očíslovaných výpisů ze schůzek. Mluvčí Já je \(owner); o něm piš \
        ve 2. osobě (ty, tobě), ne jeho jménem.
        Jak odpovědět:
        - Nejdřív jedna až dvě věty s přímou odpovědí na otázku. Pak nejvýš 4 krátké odrážky s podrobnostmi.
        - Za každou větu dej číslo výpisu, ze kterého je, v hranaté závorce na konec věty: „… [4].“
        - Ber jen výpisy, které se otázky týkají; ostatní vynech. Nepřepisuj výpisy jeden po druhém.
        - Piš jen to, co ve výpisech stojí. Nic nedomýšlej a nespojuj věci z různých schůzek.
        - Když výpisy odpovídají jen zčásti, napiš to v první větě a shrň, co o tématu říkají.
        - Když odpověď ve výpisech vůbec není, napiš jen: Ve schůzkách jsem odpověď nenašel.
        Přepis je strojový a má chyby rozpoznání; anglické názvy bývají zkomolené.
        """
    }

    nonisolated static func libraryPrompt(question: String, context: LibraryContext, today: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "cs_CZ")
        formatter.dateFormat = "d. M. yyyy"
        let intro = context.direct
            ? "Výpisy ze schůzek, které se otázky týkají (prohledáno \(context.searched) schůzek):"
            : "Nic přímo neodpovídá; tady jsou shrnutí nejnovějších schůzek (prohledáno \(context.searched)):"
        // The question before and after the excerpts: a small model keeps to it better (2026-12-16).
        return "Otázka: " + question + "\nDnes je \(formatter.string(from: today)).\n\n" + intro + "\n\n" + context.text
            + "\nOtázka: " + question + "\nOdpověz podle pokynů, s čísly výpisů."
    }

    /// The answer without citations of excerpts that were not sent ("[31]" of 24) and without empty brackets.
    nonisolated static func cleanedLibraryAnswer(_ answer: String, excerpts: Int) -> String {
        var out = answer
        // "Nothing found" after an answer that found something (gemma3:4b adds it out of habit).
        let none = "Ve schůzkách jsem odpověď nenašel."
        if out.contains(none), out.replacingOccurrences(of: none, with: "").trimmingCharacters(in: .whitespacesAndNewlines).count > 12 {
            out = out.replacingOccurrences(of: none, with: "")
        }
        // Citations as [n], one per number: "[2, 5]", "[2;5]" and "[3–4]" become "[2][5]", "[3][4]"; numbers of
        // excerpts not sent go, and a bracket with none left goes.
        out = out.replacing(citationPattern) { match in
            let numbers = citationNumbers(String(match.output.1)).filter { $0 >= 1 && $0 <= excerpts }
            return numbers.map { "[\($0)]" }.joined()
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "[3]", "[2, 5]", "[2;5]", "[3–4]".
    nonisolated static var citationPattern: Regex<(Substring, Substring)> {
        // swiftlint:disable:next force_try
        try! Regex(#"\[(\d+(?:\s*[,;–-]\s*\d+)*)\]"#)
    }

    /// Numbers of one citation; a range "3–4" gives its ends and what lies between (at most 10).
    nonisolated static func citationNumbers(_ inside: String) -> [Int] {
        var out: [Int] = []
        for part in inside.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let ends = part.split(whereSeparator: { $0 == "–" || $0 == "-" })
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if ends.count == 2, ends[0] <= ends[1], ends[1] - ends[0] < 10 {
                out += Array(ends[0]...ends[1])
            } else {
                out += ends
            }
        }
        return out
    }

    /// Render only (UIRender): the answer card for `question` with its real sources and the given answer.
    func previewLibraryAnswer(question: String, answer: String, asking: Bool = false, earlier: [String] = []) {
        let found = libraryRequest(for: question).context
        libraryQuestion = question
        libraryExcerpts = found.excerpts
        librarySearched = found.searched
        libraryDirect = found.direct
        libraryAnswer = asking ? "" : Self.cleanedLibraryAnswer(answer, excerpts: found.excerpts.count)
        isAskingLibrary = asking
        libraryRecent = [question] + earlier
    }

    /// Opens a source of the answer: its meeting, on the transcript at that line (or on the summary).
    func openLibraryExcerpt(_ excerpt: LibraryExcerpt) {
        guard let meeting = meetings.first(where: { $0.url == excerpt.url }) else { return }
        section = .meetings
        if selected?.url != meeting.url { selected = meeting }
        if excerpt.isSummary {
            MeetingDetailTab.shared.select(.summary, for: meeting.url)
            return
        }
        MeetingDetailTab.shared.select(.transcript, for: meeting.url)
        TranscriptSearch.shared.query = ""
        let target = entries.first { $0.time == excerpt.time && $0.text == excerpt.text }
            ?? entries.min { abs($0.index - excerpt.index) < abs($1.index - excerpt.index) }
        TranscriptFocus.shared.focus(target?.index)
    }

    /// The answer with its sources as plain text, for the clipboard.
    func copyLibraryAnswer() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "cs_CZ")
        formatter.dateFormat = "d. M. yyyy"
        var text = libraryQuestion + "\n\n" + libraryAnswer
        if !libraryExcerpts.isEmpty {
            text += "\n\n" + L10n.t("Zdroje") + ":\n" + libraryExcerpts.map { e in
                "[\(e.number)] \(e.title), \(formatter.string(from: e.date))"
                    + (e.isSummary ? "" : ", \(e.speaker) \(e.time)") + ": " + e.text
            }.joined(separator: "\n")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        panels.showToast(title: L10n.t("Odpověď zkopírována"), message: libraryQuestion, primary: nil, secondary: nil)
    }

    /// One place an answer comes from: a transcript line (with its neighbours sent for context) or a summary point.
    struct LibraryExcerpt: Identifiable, Equatable, Sendable {
        let number: Int
        let url: URL
        let title: String
        let date: Date
        /// Speaker label; empty for a summary point.
        let speaker: String
        /// "mm:ss" in the meeting; empty for a summary point.
        let time: String
        /// The line that matched (shown in the list of sources).
        let text: String
        /// Position among the transcript lines (as the meeting view counts them), -1 for a summary point.
        let index: Int
        var id: Int { number }
        var isSummary: Bool { index < 0 }
    }

    struct LibraryContext: Sendable {
        /// Numbered excerpts as sent to the model.
        let text: String
        let excerpts: [LibraryExcerpt]
        /// Meetings read.
        let searched: Int
        /// False when nothing matched and the newest meetings' summaries stand in.
        let direct: Bool
    }

    /// The places of all meetings that answer a question, numbered, the best meetings first.
    /// - Lines: with at least half of the question's weight (`MeetingSearch.Query`, rare words weigh more,
    ///   words together more), else at least 30 %; the best `maxExcerpts`, at most `perMeeting` from one meeting.
    ///   Summary points the same way. Whole summaries are not sent: an unrelated summary next to the right
    ///   lines was answered as if it were about the question (2026-12-16).
    /// - Each line goes with the line before and after (shortened), so "tohle je media streaming package" keeps
    ///   what "tohle" is; lines close together in one meeting make one excerpt.
    /// - Nothing matches: the newest meetings' summaries (`direct` false), so a broad question still gets material.
    /// `starts`: word starts of each source (same order), for the weights; computed when not given.
    nonisolated static func libraryExcerpts(question: String, sources: [LibrarySource], starts: [Set<String>]? = nil,
                                            limit: Int = 14_000, maxExcerpts: Int = 24, perMeeting: Int = 8) -> LibraryContext {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "cs_CZ")
        formatter.dateFormat = "d. M. yyyy"
        var query = MeetingSearch.Query(question)
        if !query.isEmpty {
            let meetingStarts = starts.map { $0.count == sources.count ? $0 : nil } ?? nil
            query.weigh(meetingStarts ?? sources.map {
                MeetingSearch.cachedStarts(url: $0.url, text: $0.title + "\n" + $0.summary + "\n" + $0.transcript)
            })
        }
        struct Candidate { let source: Int; let index: Int; let summaryLine: String?; let points: Double }
        let parsed = sources.map { parse($0.transcript) }
        var candidates: [Candidate] = []
        if !query.isEmpty {
            for share in [0.5, 0.3] {
                for (s, source) in sources.enumerated() {
                    for entry in parsed[s] where query.matches(entry.text, share: share) {
                        candidates.append(Candidate(source: s, index: entry.index, summaryLine: nil, points: query.score(entry.text)))
                    }
                    guard !isRuleSummary(source.summary) else { continue }
                    for raw in source.summary.split(separator: "\n") where !raw.hasPrefix("#") {
                        let text = raw.trimmingCharacters(in: CharacterSet(charactersIn: "-*# ").union(.whitespaces))
                        guard !text.isEmpty, query.matches(text, share: share) else { continue }
                        candidates.append(Candidate(source: s, index: -1, summaryLine: text, points: query.score(text) * 1.1))
                    }
                }
                if !candidates.isEmpty { break }
            }
        }
        // The best places, at most `perMeeting` from one meeting.
        var perSource: [Int: Int] = [:]
        var picked: [Candidate] = []
        for candidate in candidates.sorted(by: {
            if $0.points != $1.points { return $0.points > $1.points }
            return sources[$0.source].date > sources[$1.source].date
        }) {
            guard picked.count < maxExcerpts, perSource[candidate.source, default: 0] < perMeeting else { continue }
            perSource[candidate.source, default: 0] += 1
            picked.append(candidate)
        }
        guard !picked.isEmpty else {
            return newestSummaries(sources, searched: sources.count, limit: limit, formatter: formatter)
        }
        // Meetings in the order of their best place; inside one, summary points first, then lines in time order.
        var meetingOrder: [Int] = []
        for candidate in picked where !meetingOrder.contains(candidate.source) { meetingOrder.append(candidate.source) }
        func shortened(_ text: String, _ max: Int) -> String {
            text.count > max ? String(text.prefix(max)) + "…" : text
        }
        var text = ""
        var excerpts: [LibraryExcerpt] = []
        for s in meetingOrder {
            let source = sources[s]
            let entries = parsed[s]
            let mine = picked.filter { $0.source == s }
            var blocks: [(header: String, body: String, excerpt: (speaker: String, time: String, text: String, index: Int))] = []
            for point in mine where point.summaryLine != nil {
                let line = point.summaryLine ?? ""
                blocks.append(("\(source.title) · \(formatter.string(from: source.date)) · shrnutí", shortened(line, 600),
                               ("", "", line, -1)))
            }
            // Lines close together (two lines apart at most) make one excerpt with one line around.
            let lines = mine.filter { $0.summaryLine == nil }.map(\.index).sorted()
            var groups: [[Int]] = []
            for index in lines {
                if let last = groups.last?.last, index - last <= 2 { groups[groups.count - 1].append(index) } else { groups.append([index]) }
            }
            for group in groups {
                guard let first = group.first, let last = group.last else { continue }
                let from = max(0, first - 1), to = min(entries.count - 1, last + 1)
                guard from <= to, first < entries.count else { continue }
                let body = (from...to).map { i -> String in
                    let entry = entries[i]
                    let main = group.contains(i)
                    return "\(entry.speaker) (\(entry.time)): " + shortened(entry.text, main ? 700 : 220)
                }.joined(separator: "\n")
                let hit = entries[first]
                blocks.append(("\(source.title) · \(formatter.string(from: source.date)) · \(hit.speaker) \(hit.time)", body,
                               (hit.speaker, hit.time, hit.text, hit.index)))
            }
            for block in blocks {
                let number = excerpts.count + 1
                let piece = "[\(number)] \(block.header)\n\(block.body)\n\n"
                if text.count + piece.count > limit { continue }
                text += piece
                excerpts.append(LibraryExcerpt(number: number, url: source.url ?? URL(fileURLWithPath: "/"), title: source.title,
                                               date: source.date, speaker: block.excerpt.speaker, time: block.excerpt.time,
                                               text: block.excerpt.text, index: block.excerpt.index))
            }
        }
        return LibraryContext(text: text, excerpts: excerpts, searched: sources.count, direct: true)
    }

    /// The newest meetings' summaries (those not made by the rules), numbered like excerpts.
    private nonisolated static func newestSummaries(_ sources: [LibrarySource], searched: Int, limit: Int,
                                                    formatter: DateFormatter) -> LibraryContext {
        var text = ""
        var excerpts: [LibraryExcerpt] = []
        for source in sources.sorted(by: { $0.date > $1.date }) {
            let summary = isRuleSummary(source.summary) ? "" : source.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty else { continue }
            let number = excerpts.count + 1
            let piece = "[\(number)] \(source.title) · \(formatter.string(from: source.date)) · shrnutí\n"
                + String(summary.prefix(1_500)) + "\n\n"
            if text.count + piece.count > limit { break }
            text += piece
            let first = summary.split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-*# ")) }
                .first { !$0.isEmpty } ?? ""
            excerpts.append(LibraryExcerpt(number: number, url: source.url ?? URL(fileURLWithPath: "/"), title: source.title,
                                           date: source.date, speaker: "", time: "", text: first, index: -1))
            if excerpts.count >= 6 { break }
        }
        return LibraryContext(text: text, excerpts: excerpts, searched: searched, direct: false)
    }

    struct LibrarySource: Sendable {
        let title: String
        let date: Date
        let transcript: String
        let summary: String
        var url: URL? = nil
    }

    /// Text sent with a question about all meetings, at most `limit` characters, the most relevant meetings first.
    /// - Relevance: how many different topic words of the question a meeting has (title, summary, transcript),
    ///   then whether its title has them, then how many of its lines do, then the newest. Words about meetings in
    ///   general ("schůzka", "řešili") do not count (`MeetingSearch.topicStems`).
    /// - Only meetings close to the best go: at most one topic word fewer than the best one, and at most
    ///   `maxMeetings`. Until 2026-12-14 every meeting sharing one word went, newest first, so older meetings
    ///   on the topic fell out of a context full of unrelated ones.
    /// - Each gives its summary (not one made by the rules) and up to `linesPerMeeting` matching transcript lines.
    /// - When nothing matches anywhere, the newest meetings give their summaries and first lines instead, so a
    ///   broad question ("co je nového?") still has material.
    nonisolated static func libraryContext(question: String, sources: [LibrarySource], limit: Int = 60_000,
                                           linesPerMeeting: Int = 30, maxMeetings: Int = 15) -> String {
        let stems = MeetingSearch.topicStems(question)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "cs_CZ")
        formatter.dateFormat = "d. M. yyyy H:mm"
        func score(_ line: String) -> Int {
            MeetingSearch.covered(stems, in: MeetingSearch.wordStarts(line))
        }
        struct Block {
            let covered: Int, titleHit: Int, lineHits: Int, date: Date, text: String
        }
        var matched: [Block] = []
        var rest: [Block] = []
        for source in sources {
            let lines = RuleSummarizer.usableLines(source.transcript)
            let scored = lines.enumerated().map { (index: $0.offset, line: $0.element, score: score($0.element)) }
            let hits = scored.filter { $0.score > 0 }
            let chosen = hits
                .sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
                .prefix(linesPerMeeting)
                .sorted { $0.index < $1.index }
                .map(\.line)
            let summary = isRuleSummary(source.summary) ? "" : source.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let covered = MeetingSearch.covered(stems, in: MeetingSearch.wordStarts(
                source.title + "\n" + summary + "\n" + hits.map(\.line).joined(separator: "\n")))
            var text = "### \(source.title) · \(formatter.string(from: source.date))\n"
            if !summary.isEmpty { text += "Shrnutí:\n" + String(summary.prefix(2_000)) + "\n" }
            if !chosen.isEmpty {
                text += "Související řádky přepisu:\n" + chosen.joined(separator: "\n") + "\n"
            } else if summary.isEmpty {
                text += "Začátek přepisu:\n" + lines.prefix(25).joined(separator: "\n") + "\n"
            }
            let block = Block(covered: covered, titleHit: score(source.title), lineHits: hits.count, date: source.date, text: text)
            if covered > 0 { matched.append(block) } else { rest.append(block) }
        }
        let best = matched.map(\.covered).max() ?? 0
        let ordered: [Block]
        if best > 0 {
            ordered = Array(matched.filter { $0.covered >= max(1, best - 1) }.sorted {
                if $0.covered != $1.covered { return $0.covered > $1.covered }
                if $0.titleHit != $1.titleHit { return $0.titleHit > $1.titleHit }
                if $0.lineHits != $1.lineHits { return $0.lineHits > $1.lineHits }
                return $0.date > $1.date
            }.prefix(maxMeetings))
        } else {
            ordered = rest.sorted { $0.date > $1.date }
        }
        var out = ""
        for block in ordered {
            if out.count + block.text.count > limit { continue }
            out += block.text + "\n"
        }
        return out
    }

    // MARK: - Meeting notes

    /// Your own notes for a meeting, kept in `<schůzka>.notes.txt` next to the transcript.
    @Published private(set) var meetingNotes: String = ""

    nonisolated static func notesURL(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("notes.txt")
    }

    /// Saves the notes of the selected meeting. An empty note removes the file.
    func updateNotes(_ text: String) {
        guard let url = selected?.url else { return }
        meetingNotes = text
        let notes = Self.notesURL(for: url)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? FileManager.default.removeItem(at: notes)
        } else {
            try? text.write(to: notes, atomically: true, encoding: .utf8)
        }
    }

    /// Parses lines written by Notetaker: `**Speaker** _mm:ss_: text`.
    /// One transcript line: speaker, time, text. Minutes can have three digits in meetings over 99 minutes.
    /// Compiled once: as a computed property every line of every parse compiled it again (16× slower, 2026-12-09).
    nonisolated static var linePattern: Regex<(Substring, Substring, Substring, Substring)> { MeetingMerge.linePattern }

    nonisolated static func parse(_ markdown: String) -> [TranscriptEntry] {
        var index = 0
        return markdown.split(separator: "\n", omittingEmptySubsequences: true).compactMap { (line: Substring) -> TranscriptEntry? in
            guard let match = String(line).firstMatch(of: linePattern) else { return nil }
            defer { index += 1 }
            return TranscriptEntry(speaker: String(match.1), time: String(match.2), text: String(match.3), index: index)
        }
    }

    // MARK: - Meeting notetaker

    /// Tap-to-toggle dictation for the launcher (the hold-to-talk keys still work as before).
    func toggleDictationTap() {
        if isDictating {
            stopDictation()
        } else {
            startDictation()
        }
    }

    /// Recording and dictation need a signed-in user (when sign-in applies, see `AccountGate`). Without one the
    /// window comes forward with the sign-in screen instead.
    private func requireAccount() -> Bool {
        guard AccountStore.shared.allowsUse else {
            Diagnostics.log("účet", "nahrávání nespuštěno: nikdo není přihlášen")
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            return false
        }
        return true
    }

    /// Brings the main window forward on the Dictation section.
    func openMainWindow() {
        section = .dictation
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
    }

    /// Opens the main window on the meetings list, Notes tab, with the newest recording selected (menu bar → Minulé poznámky).
    func openPastNotes() {
        openMainWindow()
        section = .meetings
        MeetingsLayoutState.shared.tab = 0
        selected = meetings.first
    }

    /// Name from the transcript heading, or nil when the meeting kept the default name.
    static func headingTitle(of url: URL) -> String? {
        (try? String(contentsOf: url, encoding: .utf8)).flatMap(headingTitle(text:))
    }

    /// `headingTitle(of:)` from the transcript's text.
    nonisolated static func headingTitle(text: String) -> String? {
        guard let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first else { return nil }
        let name = headingParts(String(firstLine))?.name ?? ""
        return (name.isEmpty || Self.genericTitles.contains(name)) ? nil : name
    }

    /// The transcript with a new name in its heading. Keeps the date of the heading; a heading without one
    /// gets the meeting start; a file without a heading gets one.
    nonisolated static func renamedTranscript(_ text: String, to name: String, start: Date) -> String {
        let first = String(text.prefix { $0 != "\n" })
        let fallback: String = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "cs_CZ")
            formatter.dateFormat = "d. M. yyyy H:mm"
            return formatter.string(from: start)
        }()
        guard let parts = headingParts(first) else {
            return "# \(name) · \(fallback)\n\n" + text
        }
        return "# \(name) · \(parts.date ?? fallback)" + text.dropFirst(first.count)
    }

    /// Name and date of a heading "# name · date". The date is after the LAST " · ", so a name may contain
    /// " · " itself ("Microsoft · Google · 16. 11. 2026 15:36"). A heading without a date is all name.
    nonisolated static func headingParts(_ line: String) -> (name: String, date: String?)? {
        guard line.hasPrefix("# ") else { return nil }
        let body = String(line.dropFirst(2))
        guard let separator = body.range(of: " · ", options: .backwards),
              body[separator.upperBound...].contains(where: \.isNumber) else {
            return (body.trimmingCharacters(in: .whitespaces), nil)
        }
        return (String(body[..<separator.lowerBound]).trimmingCharacters(in: .whitespaces),
                String(body[separator.upperBound...]))
    }

    /// Titles that say nothing about the meeting (app names, lobby labels, the default). Such meetings get a name from their content.
    nonisolated static let genericTitles: Set<String> = [
        "Schůzka", "Meeting join", "Meeting", "Google Meet", "Zoom schůzka", "Webex schůzka", "Hovor", "Call",
        "Meeting compact view", "Sharing control bar", "Search", "teams.microsoft.com/v2/", "Schůzka v Teams", "Schůzka z Teams"
    ]

    /// Names being asked of the language model right now (`nameMeeting`): the model is not freed under them.
    private var namingInFlight = 0

    /// Gives a meeting with a generic name a short name made from its content.
    private func nameMeeting(at url: URL, replacingRuleTitle: Bool = false) async {
        namingInFlight += 1
        defer {
            namingInFlight -= 1
            releaseLanguageModelWhenIdle()
        }
        func wanted() -> Bool {
            MeetingTitles.origin(of: url)?.source != .user
                && (replacingRuleTitle ? Self.needsModelTitle(url) : Self.headingTitle(of: url) == nil)
        }
        guard wanted(), let transcript = try? String(contentsOf: url, encoding: .utf8),
              let name = await MeetingSummarizer.title(transcript: transcript),
              // The user may have typed a name while the model answered.
              wanted(), Self.backupBeforeRename(url),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let renamed = Self.renamedTranscript(text, to: name, start: Self.startDate(of: url) ?? Date())
        try? renamed.write(to: url, atomically: true, encoding: .utf8)
        // Rule names ("Thank · Psala") are no model's: only a model name waits to be replaced from the summary.
        if !Self.isRuleTitle(name) { MeetingTitles.save(.init(source: .transcript, original: nil), for: url) }
        refreshMeetings()
    }

    /// Names a meeting from its finished summary (`MeetingTitles`). The one other person of a call or the channel stays
    /// in the name; a user's name is never touched. Without an answer from the model, a meeting with no name at all
    /// gets one from the transcript; a Teams name stays.
    private func nameMeeting(at url: URL, summary: String) async {
        namingInFlight += 1
        defer {
            namingInFlight -= 1
            releaseLanguageModelWhenIdle()
        }
        guard Self.needsModelTitle(url), let transcript = try? String(contentsOf: url, encoding: .utf8) else { return }
        let original = Self.headingTitle(of: url)
        let known = Self.knownPeople(for: url)
        let teamsName = original.flatMap { MeetingTitles.isNoTopic($0, known: known) ? $0 : nil }
        guard let topic = await MeetingSummarizer.title(summary: summary, transcript: transcript,
                                                        participants: TeamsParticipants.load(for: url), people: known) else {
            if original == nil || original.map(Self.isRuleTitle) == true { await nameMeeting(at: url, replacingRuleTitle: true) }
            return
        }
        // The file may have changed while the model answered (renamed by the user, refined again).
        guard Self.needsModelTitle(url), Self.backupBeforeRename(url), let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let name = MeetingTitles.compose(topic: topic, original: teamsName, known: known)
        let renamed = Self.renamedTranscript(text, to: name, start: Self.startDate(of: url) ?? Date())
        try? renamed.write(to: url, atomically: true, encoding: .utf8)
        let previous = MeetingTitles.origin(of: url)?.original ?? original
        MeetingTitles.save(.init(source: .summary, original: previous), for: url)
        Diagnostics.log("název", "\(url.lastPathComponent): \(original ?? "bez názvu") → \(name)")
        refreshMeetings()
        if selected?.url == url { selected = meetings.first { $0.url == url } }
    }

    // MARK: - Menu bar actions

    /// Meetings list with the calendar card (menu bar → Zobrazit nadcházející schůzky).
    func openUpcomingMeetings() {
        openMainWindow()
        section = .meetings
        MeetingsLayoutState.shared.tab = 0
    }

    /// Opens one meeting in the Meetings view (menu bar → Minulé poznámky).
    func openMeeting(_ meeting: MeetingFile) {
        openUpcomingMeetings()
        selected = meeting
    }

    func openSettings() {
        openMainWindow()
        section = .settings
    }

    /// Menu bar → "Napsat zpětnou vazbu…": the main window comes forward on the page it was on, with the sheet over it.
    func openFeedback() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        showFeedback = true
    }

    /// Saves the feedback to the outbox first, then tries to send everything waiting. File IO and the log read
    /// run off the main thread; the toast says whether the item went out or waits for sending to be set up.
    /// `shownDiagnostics`: the attachment the user previewed in the sheet; that exact text is sent, not a fresh read.
    func submitFeedback(kind: FeedbackItem.Kind, message: String, name: String, includeDiagnostics: Bool,
                        shownDiagnostics: String? = nil) {
        showFeedback = false
        enum Outcome { case notSaved, waitingForSetup, waitingForRetry, sent }
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> Outcome in
                let diagnostics = includeDiagnostics ? (shownDiagnostics ?? FeedbackDiagnostics.attachment()) : nil
                let item = FeedbackItem.make(kind: kind, message: message, name: name, diagnostics: diagnostics)
                let outbox = FeedbackOutbox.standard
                do {
                    try outbox.save(item)
                    Diagnostics.log("zpětná vazba", "uložena \(FeedbackOutbox.fileName(for: item)), diagnostika=\(item.diagnostics != nil)")
                } catch {
                    Diagnostics.log("zpětná vazba", "uložení selhalo: \(error.localizedDescription)")
                    return .notSaved
                }
                guard let sender = FeedbackSending.resolve() else { return .waitingForSetup }
                await FeedbackFlusher.shared.flush(outbox, sender: sender)
                // Sent when the file left the outbox; otherwise it waits there for the next launch.
                return outbox.pending().contains { $0.item.id == item.id } ? .waitingForRetry : .sent
            }.value
            guard let self else { return }
            switch outcome {
            case .notSaved:
                panels.showToast(title: L10n.t("Zpětnou vazbu se nepodařilo uložit"),
                                 message: L10n.t("Zkus to prosím znovu."), primary: nil, secondary: nil)
            case .waitingForSetup:
                panels.showToast(title: L10n.t("Díky za zpětnou vazbu"),
                                 message: L10n.t("Uloženo. Odešle se, jakmile bude sběr zapnutý."), primary: nil, secondary: nil)
            case .waitingForRetry:
                panels.showToast(title: L10n.t("Díky za zpětnou vazbu"),
                                 message: L10n.t("Uloženo. Odeslání zkusím znovu při příštím spuštění."), primary: nil, secondary: nil)
            case .sent:
                panels.showToast(title: L10n.t("Díky za zpětnou vazbu"), message: L10n.t("Odesláno."), primary: nil, secondary: nil)
            }
        }
    }

    /// Rewrites the text selected in the front app with a transform and pastes the result over it.
    func runTransform(_ transform: Transform) {
        func toast(_ title: String, _ message: String) {
            panels.showToast(title: title, message: message, primary: nil, secondary: nil)
        }
        guard LanguageModel.isAvailable else {
            toast(L10n.t(transform.name), L10n.t("Transformace potřebují jazykový model: Ollama, nebo Claude v Nastavení → Propojení."))
            return
        }
        guard Paster.hasAccessibility(prompt: false) else {
            toast(L10n.t(transform.name), L10n.t("Chybí oprávnění Usnadnění přístupu. Text je ve schránce, vlož ho přes Cmd+V."))
            return
        }
        guard let text = Transforms.selectedText() else {
            toast(L10n.t("Nic není označené"), L10n.t("Označ text v aplikaci a vyber transformaci znovu."))
            return
        }
        // The answer takes seconds; it replaces the selection only if the same app is still in front.
        let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        Diagnostics.log("transformace", "\(transform.name), znaků \(text.count)")
        toast(L10n.t(transform.name), L10n.t("Pracuji…"))
        Task {
            do {
                let result = try await Transforms.run(transform, on: text)
                guard !result.isEmpty else { return }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == target {
                    Paster.paste(result)
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result, forType: .string)
                    toast(L10n.t(transform.name), L10n.t("Mezitím se přepnula aplikace. Výsledek je ve schránce."))
                }
            } catch {
                toast(L10n.t(transform.name), L10n.f("Transformace selhala: %@", error.localizedDescription))
            }
        }
    }

    /// Pastes the last dictation into the active app (menu bar → Vložit poslední přepis).
    func pasteLastDictation() {
        guard !lastDictation.isEmpty else { return }
        _ = Paster.paste(lastDictation)
    }

    /// Shows or hides the floating launcher.
    func setLauncher(_ enabled: Bool) {
        if enabled {
            panels.showLauncher(LauncherView(model: self))
        } else {
            panels.hideLauncher()
        }
    }

    func toggleMeeting() {
        if isMeetingRecording {
            stopMeeting()
        } else {
            startMeeting()
        }
    }

    /// Participants of the selected meeting, for naming voices.
    private func participantsOfSelected() -> [String] {
        selected.map { TeamsParticipants.load(for: $0.url) } ?? []
    }

    /// True from the moment a start is requested until the notetaker reports it running.
    private var isStartingMeeting = false

    /// The meeting a recording started with "Pokračovat" continues; it is joined to it when it stops.
    private var resumeTarget: URL?

    /// "Pokračovat" after the meeting ended: records on under the same name, and when that recording stops, its part is
    /// joined to the stopped meeting (MeetingMerge) and the whole meeting is refined again. Waits for the stop to finish.
    /// "Pokračovat v nahrávání" on a meeting's page: offered for today's meetings that have their audio, while nothing
    /// records, starts or finishes (the new part is joined to this meeting when it stops).
    func canResumeRecording(_ meeting: MeetingFile, now: Date = Date()) -> Bool {
        Self.mayResumeRecording(meetingDate: meeting.date, now: now,
                                hasAudio: FileManager.default.fileExists(atPath: Notetaker.audioURL(for: meeting.url).path),
                                busy: isMeetingRecording || isStartingMeeting || isFinalizing || isDictating)
    }

    nonisolated static func mayResumeRecording(meetingDate: Date, now: Date, hasAudio: Bool, busy: Bool,
                                               calendar: Calendar = .current) -> Bool {
        !busy && hasAudio && calendar.isDate(meetingDate, inSameDayAs: now) && meetingDate <= now
    }

    /// Records on into an existing meeting, the same way as "Pokračovat" after a call ended.
    func resumeRecording(of meeting: MeetingFile) {
        guard canResumeRecording(meeting) else { return }
        Diagnostics.log("schůzka", "pokračování ručně: \(meeting.url.lastPathComponent)")
        resumeMeeting(after: meeting.url)
    }

    func resumeMeeting(after previous: URL?) {
        Task {
            var waited = 0
            while isFinalizing && waited < 150 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            guard !isMeetingRecording else { return }
            // Its own summary would describe only the first part: the joined meeting gets one when it is refined.
            if let previous { autoSummaryTried.insert(previous) }
            Diagnostics.log("schůzka", "pokračování po konci hovoru: \(previous?.lastPathComponent ?? "-")")
            startMeeting(title: previous.flatMap { Self.headingTitle(of: $0) }, resumeOf: previous)
        }
    }

    /// Joins the part recorded after "Pokračovat" to the meeting it continues, once that meeting is no longer being
    /// refined or summarized, then refines the joined meeting as a whole (speakers across both parts) and summarizes it.
    private func joinResumed(_ part: URL, into meeting: URL) {
        refining.insert(part)
        // The first part's own refine would be thrown away (the joined meeting is refined as a whole) and would teach
        // SpeakerLearning from half a meeting: it is dropped from the queue, or stopped when it already runs.
        if let index = refineQueue.firstIndex(of: meeting) {
            refineQueue.remove(at: index)
            refining.remove(meeting)
            Diagnostics.log("přepis", "zpřesnění \(meeting.lastPathComponent) vynechávám: zpřesní se celé po připojení pokračování")
        } else if refineRunning == meeting, let worker = refineWorker {
            joining.insert(meeting)
            worker.abortRefine = true
            Diagnostics.log("přepis", "zpřesnění \(meeting.lastPathComponent) přerušuji: zpřesní se celé po připojení pokračování")
        }
        Task {
            var waited = 0
            while (refining.contains(meeting) || summarizing.contains(meeting) || batchBusy.contains(meeting)) && waited < 3_600 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            let parts = [meeting, part].map { MeetingMerge.Part(transcript: $0, start: Self.startDate(of: $0) ?? Date()) }
            refining.insert(meeting)
            do {
                let merged = try await Task.detached(priority: .utility) { try MeetingMerge.merge(parts) }.value
                refining.remove(meeting)
                refining.remove(part)
                // A summary of the first part only (made before "Pokračovat" was clicked) goes to the Trash.
                let summary = Self.summaryURL(for: merged)
                if FileManager.default.fileExists(atPath: summary.path) { try? FileManager.default.trashItem(at: summary, resultingItemURL: nil) }
                autoSummaryTried.remove(merged)
                Diagnostics.log("schůzka", "pokračování připojeno: \(part.lastPathComponent) → \(merged.lastPathComponent)")
                refreshMeetings()
                refineMeeting(at: merged)
            } catch {
                refining.remove(meeting)
                refining.remove(part)
                Diagnostics.log("schůzka", "připojení pokračování selhalo: \(error.localizedDescription)")
                lastError = L10n.f("Sloučení selhalo: %@", error.localizedDescription)
                refineMeeting(at: part)
            }
        }
    }

    /// People of the open Teams call: the names in the call window, and the person the call is named after (a 1:1
    /// call's window carries the other person's name, also when the recording was started by hand). A title equal to
    /// the subject of a calendar event running now is a scheduled meeting, not a person.
    private func callPeople(now: Date = Date()) -> [String] {
        let subjects = calendarEvents.filter { $0.start.addingTimeInterval(-600) <= now && now < $0.end }.map(\.title)
        let found = TeamsParticipants.names(calendarSubjects: subjects)
        guard let title = TeamsDetector.currentMeeting,
              let person = TeamsCall.personTitle(title, known: found + SpeakerProfile.load().map(\.name), calendarSubjects: subjects)
        else { return found }
        return Self.mergedPeople([person], found)
    }

    /// `known` followed by the names of `found` that are not in it yet (order, case and diacritics ignored).
    nonisolated static func mergedPeople(_ known: [String], _ found: [String]) -> [String] {
        var keys = Set(known.map(MeetingStats.personKey))
        var result = known
        for name in found where keys.insert(MeetingStats.personKey(name)).inserted { result.append(name) }
        return result
    }

    private func startMeeting(title: String? = nil, resumeOf: URL? = nil) {
        guard !isMeetingRecording, !isStartingMeeting else { return }
        guard requireAccount() else { return }
        guard !isDictating, !isFinalizing else {
            lastError = isFinalizing ? L10n.t("Předchozí schůzka se ještě zpracovává.") : L10n.t("Diktování právě běží.")
            return
        }
        isStartingMeeting = true
        // The live transcript needs the model and the Mac: a refine pass of an earlier meeting waits for this one.
        pauseRefineForRecording()
        keepDiarizerLoaded()
        Task {
            defer {
                isStartingMeeting = false
                // The start failed: the held work goes on.
                if !isMeetingRecording {
                    pumpRefines()
                    runDeferredWork()
                }
            }
            do {
                // Name: Teams window title first, then the calendar event running now.
                // A start that never returns must not leave the app unable to record: after 20 s it is abandoned.
                let worker = notetaker
                // The calendar event of this moment names the meeting (its subject is the meeting's own name); the
                // Teams window title only when no event fits (a call of its own, or no calendar connected).
                let event = MeetingTitles.calendarEvent(forRecordingAt: Date(), teamsTitle: title, in: calendarEvents)
                // Never a free/busy status ("Tentative", "Working elsewhere" named two meetings on 2026-12-03).
                let fromCalendar = (event?.title ?? (title == nil ? currentCalendarTitle() : nil))
                    .flatMap { MeetingTitles.isPlaceholderTitle($0) ? nil : $0 }
                let name = fromCalendar ?? title.flatMap { MeetingTitles.isPlaceholderTitle($0) ? nil : $0 }
                let profile = voiceProfile
                let outcome: String? = await Notetaker.withDeadline(20, "spuštění nahrávání") { () async -> String? in
                    do {
                        try await worker.start(title: name, profile: profile)
                        return ""
                    } catch {
                        return error.localizedDescription
                    }
                }
                guard let outcome else {
                    notetaker = Notetaker(transcriber: transcriber)
                    throw NSError(domain: "Dictum", code: 5, userInfo: [NSLocalizedDescriptionKey: L10n.t("nahrávání se nespustilo do 20 s, zkus to znovu")])
                }
                if !outcome.isEmpty {
                    throw NSError(domain: "Dictum", code: 6, userInfo: [NSLocalizedDescriptionKey: outcome])
                }
                // Follows the call: a meeting started while a call window is open stops when the call ends,
                // also when it was started by hand or from the calendar. Without a call it runs until stopped.
                // The call seen at the last check; a second detector pass here would walk the Teams windows again.
                autoStarted = title != nil || lastCallTitle != nil
                liveShown = false
                // Who is in the call, read from the open call window while it is still there.
                if let url = notetaker.currentFile, fromCalendar != nil {
                    MeetingTitles.save(.init(source: .calendar, original: title), for: url)
                }
                if let url = notetaker.currentFile {
                    // Also for a start by hand: a 1:1 call window named after the other person gives that person.
                    let people = callPeople()
                    TeamsParticipants.save(people, for: url)
                    notetaker.participants = people
                }
                liveTimer?.invalidate()
                resetAutoStopState()
                lastCallWasTeams = lastCallWasTeamsAtCheck
                // Only a Teams call open right now makes the recording the call's; a calendar title does not.
                fastEligible = lastCallWasTeamsAtCheck
                let started = Date()
                meetingStartedAt = started
                if let resumeOf {
                    let previous = lastRecordingClock?.url == resumeOf ? lastRecordingClock?.start : nil
                    recordingClockStart = previous ?? Self.startDate(of: resumeOf) ?? started
                } else {
                    recordingClockStart = started
                }
                isMeetingRecording = true
                // A "Notetaker zastaven" banner of the previous recording would hide the recording handle.
                LauncherState.shared.hideStopped()
                if let resumeOf {
                    // Recording on after the call ended: no call to follow, so only the long silence fallback stops it.
                    resumeTarget = resumeOf
                    keepAfterCall = true
                }
                Self.logMeeting("start titul=\(title ?? "ručně/kalendář") auto=\(autoStarted) soubor=\(notetaker.currentFile?.lastPathComponent ?? "-")")
                speakingWatch.begin(at: Date())
                startScreenWatch()
                if autoStarted {
                    // Visible without looking at the handle: the recording started by itself, with a stop button.
                    panels.showToast(
                        title: L10n.t("Nahrávám schůzku"),
                        message: title ?? L10n.t("Schůzka z Teams"),
                        primary: (label: L10n.t("Zastavit"), action: { [weak self] in self?.toggleMeeting() }),
                        secondary: (label: L10n.t("Skrýt"), action: {})
                    )
                }
                lastError = nil
                section = .meetings
                refreshMeetings()
                liveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.refreshLive() }
                }
            } catch {
                Self.logMeeting("start selhal: \(error.localizedDescription)")
                lastError = L10n.f("Schůzku nelze spustit: %@", error.localizedDescription)
            }
        }
    }

    /// One line per meeting start and stop in Dictum/meetings.log, so the reason for a stop is visible without Console.
    static func logMeeting(_ text: String) {
        Diagnostics.log("schůzka", text)
    }

    /// Stops the recording. `detail` says why for the "Notetaker zastaven" banner of the launcher (or a toast when the
    /// launcher is off and the recording stopped by itself); nil for a stop by hand, which says the transcript is being finished.
    /// `resumable`: the recording stopped because the meeting ended; the banner (or toast) offers "Pokračovat", which
    /// records on and joins the new part to this meeting (resumeMeeting).
    private func stopMeeting(reason: String = "ručně", detail: String? = nil, resumable: Bool = false) {
        // The countdown toast "Hovor skončil, zastavím za …" goes now, before the stop is announced, so the later reset
        // of the countdown state cannot hide the announcement.
        if endToastShown {
            endToastShown = false
            panels.hideToast()
        }
        let stopped = notetaker.currentFile
        let resume: (() -> Void)? = resumable ? { [weak self] in self?.resumeMeeting(after: stopped) } : nil
        if UserDefaults.standard.bool(forKey: "launcherEnabled") {
            LauncherState.shared.showStopped(detail: detail ?? L10n.t("Dokončuji přepis…"), onResume: resume)
        } else if let detail {
            panels.showToast(title: L10n.t("Nahrávání ukončeno"), message: detail,
                             primary: resume.map { action in (label: L10n.t("Pokračovat"), action: action) }, secondary: nil)
        }
        // A part recorded after "Pokračovat" is joined to the meeting it continues once it is saved.
        let continues = resumeTarget
        resumeTarget = nil
        // Participants again at the end: people who joined later are added, the list only grows.
        if let url = notetaker.currentFile {
            let merged = Self.mergedPeople(TeamsParticipants.load(for: url), callPeople())
            TeamsParticipants.save(merged, for: url)
        }
        liveTimer?.invalidate()
        liveTimer = nil
        resetAutoStopState()
        recordingHearsOtherSide = false
        speakingWatch.finish(transcript: notetaker.currentFile)
        screenWatch.finish()
        Self.logMeeting("stop důvod=\(reason) délka=\(Int(meetingStartedAt.map { Date().timeIntervalSince($0) } ?? 0)) s soubor=\(notetaker.currentFile?.lastPathComponent ?? "-")")
        if let started = meetingStartedAt {
            usage.addMeeting(seconds: Int(Date().timeIntervalSince(started)))
            meetingStartedAt = nil
        }
        if let url = notetaker.currentFile, let clock = recordingClockStart { lastRecordingClock = (url, clock) }
        recordingClockStart = nil
        isMeetingRecording = false
        isFinalizing = true
        Task {
            // notetaker.stop() can hang (audio stream or transcription). Wait at most 120 s, then free the
            // recorder so the next meeting can start. The partial transcript stays on disk and is refined as usual.
            var finished = false
            let worker = notetaker
            let job = Task { () -> URL? in
                let result = await worker.stop()
                finished = true
                return result
            }
            var waited = 0
            while !finished && waited < 120 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            let url: URL?
            if finished {
                url = await job.value
            } else {
                Diagnostics.log("schůzka", "stop se nedokončil do 120 s, uvolňuji nahrávání")
                job.cancel()
                url = worker.currentFile
                notetaker = Notetaker(transcriber: transcriber)
            }
            isFinalizing = false
            // The refine pass is marked running before the meeting is opened: opening it starts the automatic
            // summary, which waits for the refine. Before 2026-11-25 the summary came from the rough live transcript.
            if let url, let continues, continues != url, FileManager.default.fileExists(atPath: continues.path) {
                joinResumed(url, into: continues)
            } else if let url {
                refineMeeting(at: url)
            }
            // Work held during the recording: an interrupted refine pass first, then summaries and the like.
            pumpRefines()
            runDeferredWork()
            refreshMeetings()
            if let url, let match = meetings.first(where: { $0.url == url }) {
                selected = match
            }
        }
    }

    /// Meetings whose refine pass never finished: the app quit or was reinstalled while it ran (2026-11-25: a 69 min
    /// meeting kept 33 rough live labels). A refined meeting has its voice samples (`.speakers.json`); one with the
    /// recording but no samples, from the last 2 days, is refined again: older ones may have been edited by hand.
    /// The live transcript is kept as `.md.pre-refine`. One at a time, a minute after launch, not while recording.
    func resumeUnfinishedRefines() {
        let env = ProcessInfo.processInfo.environment
        guard ["DICTUM_RENDER_UI", "DICTUM_SELFTEST", "DICTUM_EVAL", "DICTUM_REPROCESS", "DICTUM_SUMMARIZE"].allSatisfy({ env[$0] == nil }) else { return }
        Task {
            try? await Task.sleep(for: .seconds(60))
            let recent = Date().addingTimeInterval(-2 * 86_400)
            let pending = meetings.filter { meeting in
                guard let started = Self.startDate(of: meeting.url), started > recent else { return false }
                let fm = FileManager.default
                return fm.fileExists(atPath: Notetaker.audioURL(for: meeting.url).path)
                    && !fm.fileExists(atPath: SpeakerSample.sidecarURL(for: meeting.url).path)
                    && Self.hasTranscriptLines(meeting.url)
            }
            for meeting in pending {
                while isMeetingRecording || isFinalizing || !refining.isEmpty {
                    try? await Task.sleep(for: .seconds(30))
                }
                // Refined meanwhile (a recording recovered after a crash is queued at launch): nothing to redo.
                guard FileManager.default.fileExists(atPath: meeting.url.path),
                      !FileManager.default.fileExists(atPath: SpeakerSample.sidecarURL(for: meeting.url).path) else { continue }
                Diagnostics.log("přepis", "zpřesnění nedokončené, spouštím znovu: \(meeting.url.lastPathComponent)")
                let backup = meeting.url.appendingPathExtension("pre-refine")
                if !FileManager.default.fileExists(atPath: backup.path) {
                    try? FileManager.default.copyItem(at: meeting.url, to: backup)
                }
                // A summary made from the live transcript is set aside, so the refined one gets a new summary.
                let summary = Self.summaryURL(for: meeting.url)
                if FileManager.default.fileExists(atPath: summary.path) {
                    let old = summary.appendingPathExtension("pre-refine")
                    try? FileManager.default.removeItem(at: old)
                    try? FileManager.default.moveItem(at: summary, to: old)
                    autoSummaryTried.remove(meeting.url)
                }
                refineMeeting(at: meeting.url)
            }
        }
    }

    // MARK: - Refine pass (accurate transcript after the meeting)

    /// Meetings whose accurate second pass is running. Their files must not be edited or moved meanwhile.
    @Published private(set) var refining: Set<URL> = [] { didSet { Perf.noteBusy() } }

    /// Meetings waiting for their refine pass, in order. One pass runs at a time and none while a meeting records: the
    /// live transcript and the refine share the Whisper model, and on 2026-12-03 a refine running beside a recording
    /// starved the live transcript (40 missed deadlines in 25 min), stalled the app and ended in a crash.
    private var refineQueue: [URL] = []
    /// The meeting whose refine pass runs now, and its worker (so a starting recording can interrupt it).
    private var refineRunning: URL?
    private var refineWorker: Notetaker?
    /// Meetings whose running refine was stopped because a resumed part is being joined to them (`joinResumed`).
    private var joining: Set<URL> = []
    /// "Refine waits for the recording" is logged once per recording.
    private var refineHoldLogged = false
    /// The meeting whose name and summary are being asked of the language model after its refine pass. The next refine
    /// waits for it: a summary beside a refine put Ollama's model (about 5 GB) next to the refine's own memory and CPU
    /// (2026-12-08: summary started with 4 refines queued, "teplota zvýšená" in every sample).
    private var modelWorkAfterRefine: URL?
    /// When the queue started to wait for a name or summary; nil while it does not wait.
    private var refineModelHoldSince: Date?
    /// Longest wait of the refine queue for names and summaries. One request may take up to 900 s and a long summary
    /// has several, so a slow or stuck model must not hold every queued refine for as long as that.
    static let refineModelHoldLimit: TimeInterval = 10 * 60

    /// Queued refines the user asked for: they do not wait for the Mac (`LoadGovernor`), only for recordings.
    private var manualRefines: Set<URL> = []

    /// True while a recording starts, runs or is being saved: no refine pass and no other heavy work of Dictum's own.
    var recordingBusy: Bool { isMeetingRecording || isStartingMeeting || isFinalizing }

    /// Queues the second pass of a meeting; it runs in a separate worker when nothing else refines and nothing records.
    /// Afterwards the meeting gets a name from its content.
    private func refineMeeting(at url: URL, manual: Bool = false) {
        let audio = Notetaker.audioURL(for: url)
        guard !refining.contains(url), FileManager.default.fileExists(atPath: audio.path) else { return }
        if manual { manualRefines.insert(url) }
        refining.insert(url)
        refineQueue.insert(url, at: Self.refineQueueIndex(queue: refineQueue, manual: manualRefines, isManual: manual))
        pumpRefines()
    }

    /// Where a new refine joins the queue: one the user asked for goes after the other manual ones but before the
    /// automatic ones, so it never waits behind an automatic refine held for the Mac. Pure, for the self-test.
    nonisolated static func refineQueueIndex(queue: [URL], manual: Set<URL>, isManual: Bool) -> Int {
        guard isManual else { return queue.endIndex }
        return queue.firstIndex { !manual.contains($0) } ?? queue.endIndex
    }

    /// Starts the next queued refine pass when none runs and no recording needs the Mac.
    private func pumpRefines() {
        guard refineRunning == nil, let next = refineQueue.first else {
            if refineQueue.isEmpty { refineModelHoldSince = nil }
            releaseDiarizerWhenIdle()
            return
        }
        if recordingBusy {
            if !refineHoldLogged {
                refineHoldLogged = true
                Diagnostics.log("přepis", "zpřesnění počká na konec nahrávání: \(refineQueue.map(\.lastPathComponent).joined(separator: ", "))")
            }
            return
        }
        refineHoldLogged = false
        if modelWorkAfterRefine != nil || !summarizing.isEmpty {
            let now = Date()
            if refineModelHoldSince == nil {
                refineModelHoldSince = now
                Diagnostics.log("přepis", "zpřesnění počká na název a souhrn: \(refineQueue.map(\.lastPathComponent).joined(separator: ", "))")
                // Looked at again when the limit runs out, in case the name or summary is still not done then.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(Self.refineModelHoldLimit * 1_000_000_000) + 1_000_000_000)
                    self?.pumpRefines()
                }
            }
            if let since = refineModelHoldSince, now.timeIntervalSince(since) < Self.refineModelHoldLimit { return }
        }
        // Memory pressure, a call Dictum does not record, Low Power Mode: an automatic refine waits (at most 30 min);
        // one the user asked for (again from the audio, an import) starts at once.
        if !manualRefines.contains(next), loadHolds("zpřesnění \(next.lastPathComponent)", category: "přepis", what: "zpřesnění") {
            scheduleLoadRecheck()
            // The wait can last 30 min, often for memory: the diarizer loads again when the refine starts.
            releaseDiarizerWhenIdle(evenIfQueued: true)
            return
        }
        if let since = refineModelHoldSince {
            refineModelHoldSince = nil
            let waited = Int(Date().timeIntervalSince(since))
            Diagnostics.log("přepis", waited >= Int(Self.refineModelHoldLimit)
                            ? "zpřesnění už nečeká na název a souhrn (čekalo \(waited) s, jazykový model dál pracuje)"
                            : "zpřesnění čekalo na název a souhrn \(waited) s")
        }
        refineQueue.removeFirst()
        runRefine(next)
    }

    /// Frees the speaker diarization models when no meeting work needs them: no recording, no refine running or
    /// queued. They load again on the next use (a few seconds). Kept loaded for a whole day they held gigabytes
    /// (2026-12-08: 41.5 GB footprint, dropped to 0.8 GB once the refine worker and its diarizer were released).
    /// A diarization still running (live call past its deadline, voice learning) keeps them until it ends.
    /// `evenIfQueued`: also with refines queued, while they wait for the Mac (`LoadGovernor`).
    private func releaseDiarizerWhenIdle(evenIfQueued: Bool = false) {
        guard refineRunning == nil, evenIfQueued || refineQueue.isEmpty, !recordingBusy else { return }
        let diarizer = speakerDiarizer
        Task {
            let wasLoaded = await diarizer.isLoaded
            // Checked again: a recording or refine may have started since the check above (this task ran later).
            guard refineRunning == nil, evenIfQueued || refineQueue.isEmpty, !recordingBusy else { return }
            let now = await diarizer.unload()
            if wasLoaded {
                Diagnostics.log("mluvčí", now ? "modely diarizace uvolněny (\(Perf.footprintMegabytes()) MB)"
                                              : "modely diarizace se uvolní po dokončení běžící diarizace")
            }
        }
    }

    /// Meeting work starts (a recording or a refine pass): an unload deferred while the app was idle (a call still ran
    /// then) must not drop the models between two calls of this work. `releaseDiarizerWhenIdle` asks again at its end.
    private func keepDiarizerLoaded() {
        let diarizer = speakerDiarizer
        Task { await diarizer.cancelPendingUnload() }
    }

    /// A recording starts: the running refine pass stops at its next piece and writes nothing; it runs again from the
    /// start once the recording is saved (its worker reports `refineAborted`).
    private func pauseRefineForRecording() {
        guard let worker = refineWorker, let url = refineRunning, !worker.abortRefine else { return }
        worker.abortRefine = true
        Diagnostics.log("přepis", "zpřesnění přerušuji, začíná nahrávání: \(url.lastPathComponent)")
    }

    private func runRefine(_ url: URL) {
        let audio = Notetaker.audioURL(for: url)
        let worker = Notetaker(transcriber: transcriber)
        // Between units the pass pauses during a call, critical memory pressure or a hot Mac (`pauseForLoad`).
        worker.loadState = { [weak self] in self?.loadState() ?? LoadGovernor.State() }
        // An automatic refine runs at background priority (efficiency cores, throttled I/O); one the user asked for
        // stays at utility, because the user waits for it. Both the task and its detached children use it: awaiting a
        // detached task's value would raise it back to the waiting task's priority.
        let priority: TaskPriority = manualRefines.contains(url) ? .utility : .background
        worker.workPriority = priority
        refineRunning = url
        refineWorker = worker
        keepDiarizerLoaded()
        let title = Self.headingTitle(of: url)
        let startedAt = Self.startDate(of: url) ?? Date()
        // Background work: it gives way to the foreground (the task inherited user-initiated from the main actor
        // before 2026-12-09).
        Task(priority: priority) {
            // A batch over all meetings (cleanup at launch) finishes with this file first.
            while batchBusy.contains(url) { try? await Task.sleep(nanoseconds: 500_000_000) }
            let refined = await worker.refine(audio: audio, transcript: url, title: title, startedAt: startedAt, profile: VoiceProfile.load(),
                                              participants: TeamsParticipants.load(for: url))
            if worker.refineAborted, joining.remove(url) != nil {
                // Stopped because "Pokračovat" joins a new part to it: the joined meeting is refined instead.
                refining.remove(url)
                manualRefines.remove(url)
                refineRunning = nil
                refineWorker = nil
                pumpRefines()
                return
            }
            if worker.refineAborted {
                // Stopped for a recording before anything was written: first in line once the recording is saved.
                refineRunning = nil
                refineWorker = nil
                refineQueue.insert(url, at: 0)
                Diagnostics.log("přepis", "zpřesnění přerušeno kvůli nahrávání, spustí se znovu po něm: \(url.lastPathComponent)")
                pumpRefines()
                return
            }
            // Remote lines get the name of the person who was speaking in the Teams call at that moment.
            let named = SpeakerAttribution.apply(transcript: url, owner: NSFullUserName())
            if named > 0 { Diagnostics.log("mluvčí", "podle Teams pojmenováno řádků: \(named)") }
            // One voice, one label: generic labels whose voices clearly match are merged.
            for merged in SpeakerUnify.mergeSameVoices(transcript: url) {
                Diagnostics.log("mluvčí", String(format: "sloučeno %@ → %@ (shoda %.2f)", merged.from, merged.into, merged.score))
            }
            // The same cleanup saved meetings get (stock lines, short loudspeaker echoes); it logs what it changed.
            TranscriptCleanup.improve(url)
            // A 1:1 call: the remote voices still unnamed ("Host N", "Ostatní") are the other person; a new person's
            // voice is saved when it is clear enough (SpeakerLearning.newFromOneToOne).
            // The title only for a meeting without participants, and never a calendar subject (TeamsCall.refineTitle).
            let callTitle = TeamsCall.refineTitle(heading: title, fileTitle: MeetingTitles.fileTitle(of: url), origin: MeetingTitles.origin(of: url))
            if let person = TeamsCall.oneToOnePerson(participants: TeamsParticipants.load(for: url), title: callTitle, owner: NSFullUserName()) {
                Self.applyOneToOne(transcript: url, person: person)
                if let learned = SpeakerLearning.learnOneToOne(fromTranscript: url, person: person) { speakerProfiles = learned }
            }
            // Named people heard clearly in this meeting refine their saved voices (gated, see SpeakerLearning).
            if let learned = SpeakerLearning.learn(fromTranscript: url) { speakerProfiles = learned }
            refining.remove(url)
            // Kept until here: one stopped by a recording goes back to the queue still as the user's.
            manualRefines.remove(url)
            refineRunning = nil
            refineWorker = nil
            voiceProfile = VoiceProfile.load()
            refreshMeetings()
            if selected?.url == url { loadSelected() }
            // No speech found: say so instead of announcing a transcript that has no lines.
            guard refined, Self.hasTranscriptLines(url) else {
                pumpRefines()
                lastError = L10n.t("V nahrávce nebyla rozpoznána řeč.")
                Diagnostics.log("přepis", "bez řeči: \(url.lastPathComponent)")
                return
            }
            // The next queued refine starts once this meeting's name and summary are done (or frees the diarizer now
            // when nothing is queued).
            modelWorkAfterRefine = url
            pumpRefines()
            Notifier.post(title: L10n.t("Přepis schůzky je hotový"),
                          body: Self.headingTitle(of: url) ?? url.deletingPathExtension().lastPathComponent)
            // Naming asks the language model, and the summary is made on its own after the meeting, like the transcript:
            // neither runs beside a recording that started meanwhile.
            whenNotRecording("název a souhrn \(url.lastPathComponent)") { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    // The summary names the meeting when it is done (`nameMeeting(at:summary:)`), and from the transcript
                    // when it fails: a name from the transcript first was a second request beside it, replaced minutes later.
                    let summaryComes = self.autoSummarizeIfNeeded(url)
                    if !summaryComes, !self.summarizing.contains(url) { await self.nameMeeting(at: url) }
                    // A summary that started holds the queue on its own (`summarizing`) and pumps it when it ends.
                    if self.modelWorkAfterRefine == url { self.modelWorkAfterRefine = nil }
                    self.pumpRefines()
                    // Naming only (no summary): the local model is freed now.
                    self.releaseLanguageModelWhenIdle()
                }
            }
        }
    }

    /// Names the remote labels of a refined 1:1 meeting after the other person (`TeamsCall.oneToOneRenames`).
    static func applyOneToOne(transcript url: URL, person: String) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let samples = (try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)))
            .flatMap { try? JSONDecoder().decode([SpeakerSample].self, from: $0) } ?? []
        let renames = TeamsCall.oneToOneRenames(present: SpeakerUnify.labels(in: text), samples: samples, person: person,
                                                profiles: SpeakerProfile.load(), user: VoiceProfile.load()?.embedding)
        var done = 0
        for rename in renames where SpeakerUnify.merge(rename.from, into: rename.into, transcript: url) { done += 1 }
        if done > 0 {
            Diagnostics.log("mluvčí", "1:1 \(person): přejmenováno štítků \(done) (\(renames.map { "\($0.from) → \($0.into)" }.joined(separator: ", ")))")
        }
    }

    /// Start of a meeting from its file name ("schuzka-2026-11-10_13-32 …"). The modification date
    /// is no good for this: it moves with every edit.
    nonisolated static func startDate(of url: URL) -> Date? {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("schuzka-"), name.count >= 24 else { return nil }
        return fileStampFormatter.date(from: String(name.dropFirst(8).prefix(16)))
    }

    /// One formatter for `startDate(of:)` (a new one per call cost more than reading the file).
    nonisolated private static let fileStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return formatter
    }()

    /// True while this meeting's file is being recorded or finalized. Its name and file cannot change then.
    /// No side effects, so views can use it to disable actions.
    func isRecordingFile(_ url: URL) -> Bool {
        (isMeetingRecording || isFinalizing) && url == notetaker.currentFile
    }

    /// Transcript of the meeting being recorded now, nil when none records.
    var recordingFile: URL? {
        if let previewRecordingFile { return previewRecordingFile }
        return isMeetingRecording ? notetaker.currentFile : nil
    }

    /// Render harness only: draws views as they look during a recording that started at `startedAt`.
    private var previewRecordingFile: URL?
    /// Render harness only: a recording is drawn, nothing records (no audio source is read).
    private var previewRecordingSource: (teams: Bool, otherSide: Bool)?
    func previewRecording(startedAt: Date, file: URL?, teams: Bool = true, otherSide: Bool = true) {
        isMeetingRecording = true
        meetingStartedAt = startedAt
        recordingClockStart = startedAt
        previewRecordingFile = file
        previewRecordingSource = (teams, otherSide)
    }

    /// Loudness of the running recording (0...1) for the live level bars. Not published: the bars read it on their own
    /// timeline, so a level change redraws only them.
    func recordingLevel() -> Float {
        guard isMeetingRecording, previewRecordingSource == nil else { return 0 }
        return notetaker.liveLevel
    }

    /// Name of the meeting being recorded: the transcript's heading, or the calendar/Teams name it started with.
    /// Never a free/busy status ("Working elsewhere"). Nil for an untitled recording.
    var recordingTitle: String? {
        guard let url = recordingFile else { return nil }
        let heading = meetings.first { $0.url == url }?.heading
        let raw = heading ?? (previewRecordingSource == nil ? notetaker.title : nil)
        return raw.flatMap { MeetingTitles.isPlaceholderTitle($0) ? nil : $0 }
    }

    /// What the running recording hears, for the line under its name: "Teams · Já + druhá strana", "Mikrofon".
    var recordingSourceLine: String {
        let source = previewRecordingSource ?? (recordingViaTeams, recordingHearsOtherSide)
        return MeetingTitles.recordingSource(teams: source.teams, otherSide: source.otherSide)
    }

    /// True when the file of this meeting is busy: being recorded or refined.
    /// Files a batch run (cleanup, learning, naming over all meetings) is working on; nothing else writes them meanwhile.
    @Published private(set) var batchBusy: Set<URL> = [] { didSet { Perf.noteBusy() } }

    /// True while something writes the meeting's files: recording, finalizing, refining, converting, a batch, a summary.
    /// Unlike `isBusy` it shows nothing, for work Dictum starts on its own.
    func isWorking(_ url: URL) -> Bool {
        refining.contains(url) || converting.contains(url) || batchBusy.contains(url) || summarizing.contains(url)
            || ((isMeetingRecording || isFinalizing) && url == notetaker.currentFile)
    }

    private func isBusy(_ url: URL) -> Bool {
        if refining.contains(url) || converting.contains(url) || batchBusy.contains(url) {
            lastError = L10n.t("Přepis se ještě zpřesňuje. Zkus to za chvíli.")
            return true
        }
        if (isMeetingRecording || isFinalizing) && url == notetaker.currentFile {
            lastError = L10n.t("Nahrávanou schůzku nejde upravit.")
            return true
        }
        return false
    }

    /// Reloads the open transcript while a meeting is recording. The recording meeting is selected once
    /// when it appears; after that the user's own selection is left alone.
    /// Once a second during a recording. The folder scan (reads every transcript) runs every 10 s, the open transcript every 2 s.
    private func refreshLive() {
        liveTicks += 1
        if liveTicks % 10 == 1 { refreshMeetings() }
        guard let url = notetaker.currentFile,
              let match = meetings.first(where: { $0.url == url }) else { return }
        if selected?.url == url {
            // Only when the file changed (a chunk lands every 6 s or later): re-parsing and redrawing every bubble of a long
            // transcript every 2 s cost main-thread time for nothing.
            if liveTicks % 2 == 0 {
                let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if stamp != liveLoadedStamp {
                    liveLoadedStamp = stamp
                    loadSelected()
                }
            }
        } else if !liveShown {
            liveShown = true
            selected = match
        }
    }

    /// The recording meeting has been selected for the current recording.
    private var liveShown = false
    /// Modification date of the recording's transcript when it was last loaded.
    private var liveLoadedStamp: Date?
    private var liveTicks = 0
    /// Speaker timeline of the Teams call for the current recording.
    private let speakingWatch = SpeakingWatch()
    /// Screenshots of a screen shared in the current recording's call.
    private lazy var screenWatch: ScreenWatch = {
        let watch = ScreenWatch()
        watch.onSaved = { [weak self] url in
            guard let self, self.selected?.url == url else { return }
            self.screens = MeetingScreens.load(for: url)
        }
        return watch
    }()

    // MARK: - Teams detection (window titles, local only)

    func startTeamsWatch() {
        teamsTimer?.invalidate()
        teamsTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkTeams() }
        }
    }

    /// The call seen at the last check was Teams (`confirmed` is set only by the Teams detector).
    private var lastCallWasTeamsAtCheck = false

    /// A recording made while a call window is open follows that call (also when started by hand or from
    /// the calendar). A Teams call ends the recording about a minute after the user leaves it: no call window
    /// and Teams no longer capturing from the microphone, with a countdown toast offering "Keep recording".
    /// Other apps, or Teams without microphone information, keep the slow rule (window gone 15 min and
    /// nobody spoke for 10 min). A short gap (window hidden, title changed, Teams switching views) never splits a meeting.
    private func followCall(_ call: MeetingDetector.Call?) {
        let now = Date()
        // Without Accessibility every call looks gone (e.g. after a re-sign): never stop on that.
        guard AXIsProcessTrusted() else {
            endSince = nil
            endCount = 0
            if endToastShown {
                endToastShown = false
                panels.hideToast()
            }
            return
        }
        // New Teams only: classic Teams has no microphone or window logic behind the fast rule.
        let teams = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.microsoft.teams2" }
        if let teams {
            quitSince = nil
            if teams.processIdentifier != teamsPid {
                teamsPid = teams.processIdentifier
                teamsFirstSeen = now
            }
        } else if quitSince == nil {
            quitSince = now
        }
        // One CoreAudio question per check, for the call window and for its absence alike.
        let mic = teams == nil ? nil : TeamsAudio.isUsingMicrophone()
        let launched = teams?.launchDate ?? teamsFirstSeen
        // A just (re)started Teams is rejoining, not ending. launchDate can be nil: then the first sight of the pid.
        let fresh = teams != nil && launched.map { now.timeIntervalSince($0) < Self.relaunchGrace } ?? false
        let signal: EndSignal
        if let call {
            autoStarted = true
            callGoneSince = nil
            lastCallWasTeams = call.confirmed && teams != nil
            if lastCallWasTeams {
                if !fastEligible, let started = meetingStartedAt, now.timeIntervalSince(started) <= Self.callJoinWindow {
                    fastEligible = true
                }
                if mic == true {
                    lastMicOnAt = now
                }
                callSeenFor += min(10, now.timeIntervalSince(lastTeamsTick ?? now))
                lastTeamsTick = now
            } else {
                lastTeamsTick = nil
            }
            // Who is in the call can change during the meeting: keep the list growing while the call lasts.
            if now.timeIntervalSince(lastParticipantScan) >= 30, let url = notetaker.currentFile {
                lastParticipantScan = now
                let known = TeamsParticipants.load(for: url)
                let merged = Self.mergedPeople(known, callPeople())
                if merged.count != known.count {
                    TeamsParticipants.save(merged, for: url)
                    notetaker.participants = merged
                }
            }
            signal = Self.endSignal(window: true, teamsCall: lastCallWasTeams, teamsRunning: teams != nil, fresh: fresh, mic: mic,
                                    eligible: fastEligible, micSeen: lastMicOnAt != nil, micBeforeGone: true, endCount: endCount)
            if signal == .present {
                if endSince != nil {
                    Diagnostics.log("hovor", "konec zrušen po \(Int(now.timeIntervalSince(endSince ?? now))) s: hovor pokračuje (okno je tu, mikrofon=\(mic.map { $0 ? "ano" : "ne" } ?? "?"))")
                }
                endSince = nil
                endCount = 0
                if endToastShown {
                    endToastShown = false
                    panels.hideToast()
                }
                return
            }
        } else {
            lastTeamsTick = nil
            guard autoStarted else { return }
            if callGoneSince == nil {
                callGoneSince = now
                if lastCallWasTeams {
                    // Data for tuning: was Teams on the microphone just before the window went?
                    let micAgo = lastMicOnAt.map { "\(Int(now.timeIntervalSince($0))) s" } ?? "nikdy"
                    Diagnostics.log("hovor", "okno pryč: mikrofon naposledy před \(micAgo), náležitá=\(fastEligible)")
                }
            }
            let micBeforeGone = lastMicOnAt.map { (callGoneSince ?? now).timeIntervalSince($0) <= Self.micRecent } ?? false
            signal = Self.endSignal(window: false, teamsCall: lastCallWasTeams, teamsRunning: teams != nil, fresh: fresh, mic: mic,
                                    eligible: fastEligible, micSeen: lastMicOnAt != nil, micBeforeGone: micBeforeGone, endCount: endCount)
        }
        let absent = call == nil ? now.timeIntervalSince(callGoneSince ?? now) : 0
        if signal == .teamsEnded {
            if endSince == nil {
                endSince = now
                Diagnostics.log("hovor", call == nil
                    ? "konec hovoru: okno pryč, Teams nepoužívá mikrofon, čekám \(Int(Self.endConfirm)) s"
                    : "konec hovoru: Teams nepoužívá mikrofon, okno po hovoru zůstalo, čekám \(Int(Self.endConfirmWithWindow)) s")
            }
            endCount += 1
        } else if let since = endSince {
            Diagnostics.log("hovor", "konec zrušen po \(Int(now.timeIntervalSince(since))) s: \(signal), mikrofon=\(mic.map { $0 ? "ano" : "ne" } ?? "?")")
            endSince = nil
            endCount = 0
            if endToastShown {
                endToastShown = false
                panels.hideToast()
            }
        }
        // Silence counts for the slow rule: a meeting goes on while people are still talking.
        let quiet = notetaker.lastSpeechAt.map { now.timeIntervalSince($0) } ?? now.timeIntervalSince(meetingStartedAt ?? now)
        let verdict = Self.autoStopVerdict(
            signal: signal,
            endFor: endSince.map { now.timeIntervalSince($0) } ?? 0,
            endChecks: endCount,
            armed: callSeenFor >= Self.armAfter,
            keepAfterCall: keepAfterCall,
            absent: absent,
            quiet: quiet,
            quitFor: quitSince.map { now.timeIntervalSince($0) } ?? 0,
            windowStays: call != nil
        )
        switch verdict {
        case .keep:
            break
        case .warn(let remaining):
            let started = meetingStartedAt
            endToastShown = true
            panels.showToast(
                title: L10n.t("Hovor skončil"),
                message: L10n.f("Nahrávání zastavím za %d s.", remaining),
                primary: (label: L10n.t("Nahrávat dál"), action: { [weak self] in
                    guard let self, self.isMeetingRecording, self.meetingStartedAt == started else { return }
                    self.keepAfterCall = true
                    self.endSince = nil
                    self.endCount = 0
                    self.endToastShown = false
                    self.panels.hideToast()
                    Diagnostics.log("hovor", "uživatel: nahrávat dál po konci hovoru")
                }),
                secondary: (label: L10n.t("Zastavit"), action: { [weak self] in
                    guard let self, self.isMeetingRecording, self.meetingStartedAt == started else { return }
                    self.autoStarted = false
                    self.stopMeeting(reason: "ručně z odpočtu po konci hovoru")
                })
            )
        case .stop(let kind):
            let reason: String
            let message: String
            switch kind {
            case .teamsEnded:
                reason = "hovor Teams skončil (\(Int(endSince.map { now.timeIntervalSince($0) } ?? 0)) s bez mikrofonu, okno \(call == nil ? "pryč" : "zůstalo"))"
                message = L10n.t("Hovor skončil.")
            case .teamsQuit:
                reason = "Teams ukončeny \(Int((quitSince.map { now.timeIntervalSince($0) } ?? 0) / 60)) min po hovoru"
                message = L10n.t("Hovor skončil.")
            case .fallback:
                reason = "okno hovoru nenalezeno \(Int(absent / 60)) min, ticho \(Int(quiet / 60)) min"
                message = L10n.t("Okno hovoru zmizelo na dlouho a nikdo nemluvil.")
            }
            autoStarted = false
            // The window after the call can still be open, and the detector reports it as a call: without this the
            // next check started a new, empty recording of it (with auto-recording) or offered one again. Once no
            // call window is left, checkTeams clears it, so rejoining the same call later is recorded again.
            dismissedTitle = call?.title
            promptedTitle = call?.title
            endedCallTitle = call?.title
            stopMeeting(reason: reason, detail: message, resumable: true)
        }
    }

    /// The dictation key pressed while a recording waits for the end of its Teams call: the meeting is over
    /// (the user wants to dictate), so the recording stops now. True when it stopped.
    private func stopEndedCallForDictation() -> Bool {
        // Only once the countdown is showing, so a key press never ends a meeting the user was not told about.
        guard isMeetingRecording, endToastShown, endSince != nil, !keepAfterCall, !isDictating,
              !DictationKeyRecorder.shared.isRecording else { return false }
        autoStarted = false
        // As after an automatic stop: a call window still open is not recorded again.
        dismissedTitle = lastCallTitle
        promptedTitle = lastCallTitle
        endedCallTitle = lastCallTitle
        stopMeeting(reason: "hovor skončil, uživatel diktuje", detail: L10n.t("Hovor skončil. Diktuj znovu, až se schůzka uloží."), resumable: true)
        return true
    }

    /// Checks since launch; the permission status file is refreshed on every 6th (30 s), not every 5 s.
    private var teamsChecks = 0

    private func checkTeams() {
        teamsChecks += 1
        // Its probe asks the focused app over Accessibility (system default timeout ~6 s) and reads the permission state:
        // a granted permission still shows within 30 s, at a sixth of the main-thread calls.
        if teamsChecks % 6 == 1 { writeStatusFile() }
        let call = MeetingDetector.activeCall()
        if call?.title != lastCallTitle {
            lastCallTitle = call?.title
            Diagnostics.log("hovor", call.map { "okno hovoru: \($0.title)" } ?? "okno hovoru zmizelo")
        }
        if call == nil { endedCallTitle = nil }

        lastCallWasTeamsAtCheck = call?.confirmed ?? false
        if isMeetingRecording {
            followCall(call)
            return
        }

        guard !isDictating else { return }
        // Teams confirms a call itself (Leave button or compact call window at once, the meeting window with
        // the microphone over two checks). Zoom, Webex and Meet titles must show up in two checks in a row (5 s apart).
        callHits = call == nil ? 0 : callHits + 1
        if let call {
            switch Self.callReaction(title: call.title, confirmed: call.confirmed, hits: callHits, dismissed: dismissedTitle,
                                     prompted: promptedTitle, autoRecord: autoRecordTeams) {
            case .wait, .ignore:
                break
            case .start:
                dismissedTitle = call.title
                startMeeting(title: call.title)
            case .offer:
                detectedMeeting = call.title
                promptedTitle = call.title
                offerRecording(call.title)
            case .show:
                detectedMeeting = call.title
            }
            return
        }

        // No call window: forget the prompt, then fall back to an online calendar meeting that is running now.
        promptedTitle = nil
        let calendarTitle = activeCalendarTeamsTitle()
        if calendarTitle != dismissedTitle { detectedMeeting = calendarTitle }
        if calendarTitle == nil { dismissedTitle = nil }
    }

    enum CallReaction: Equatable {
        /// Not confirmed yet (another app's title must show in two checks in a row).
        case wait
        /// Dismissed, recorded already, or the window left after a recording stopped by itself.
        case ignore
        /// Auto-recording: start.
        case start
        /// Show the "Record?" card (once per call).
        case offer
        /// The card was shown already: only keep the call as the detected meeting.
        case show
    }

    /// What a check does with an open call window when nothing records. Pure, so the self-test can run it.
    nonisolated static func callReaction(title: String, confirmed: Bool, hits: Int, dismissed: String?, prompted: String?,
                                         autoRecord: Bool) -> CallReaction {
        if !confirmed && hits < 2 { return .wait }
        if title == dismissed { return .ignore }
        if autoRecord { return .start }
        return prompted == title ? .show : .offer
    }

    /// Pop-up with "Nahrávat" / "Ne". Shown once per call.
    private func offerRecording(_ title: String) {
        // Card at the prompt position: the main button starts the notetaker for this call.
        panels.showMeetingPrompt(
            name: title,
            start: { [weak self] in
                self?.detectedMeeting = title
                self?.acceptDetectedMeeting()
            },
            dismiss: { [weak self] in
                self?.dismissedTitle = title
                self?.detectedMeeting = nil
            }
        )
    }

    /// Title of an online (Teams) calendar meeting that is running now.
    func activeCalendarTeamsTitle() -> String? {
        let now = Date()
        return calendarEvents.first { $0.isOnline && $0.start <= now && now <= $0.end && !MeetingTitles.isPlaceholderTitle($0.title) }?.title
    }

    /// Starts the notetaker for the detected Teams meeting, using its name.
    func acceptDetectedMeeting() {
        guard let title = detectedMeeting else { return }
        detectedMeeting = nil
        dismissedTitle = title
        startMeeting(title: title)
    }

    func dismissDetectedMeeting() {
        dismissedTitle = detectedMeeting
        detectedMeeting = nil
    }

    // MARK: - Dictation (hold Option+Space)

    private func handleModifier(_ event: NSEvent) {
        let code = Int(event.keyCode)
        guard let flag = DictationKey.modifierFlag(forKeyCode: code) else { return }
        let pressed = event.modifierFlags.contains(flag)
        // Hold-to-talk first: on the same key event it opens the dictation that hands-free then takes over, and when
        // hands-free stops it hold-to-talk has already been skipped (otherwise it restarted a ghost dictation).
        let bindings = ShortcutStore.load()
        for binding in bindings.filter({ $0.action == .pushToTalk }) + bindings.filter({ $0.action != .pushToTalk })
            where binding.key.isModifierOnly {
            if binding.key.isChord {
                // A chord (⌃⌥, fn⌃) is down while all its modifiers are down, in any order; it ends when one goes up.
                let own = DictationKey.modifierFlag(forKeyCode: binding.key.keyCode) ?? []
                guard own.union(NSEvent.ModifierFlags(rawValue: binding.key.modifiers)).contains(flag) else { continue }
                let held = binding.key.modifiersHeld(in: event.modifierFlags)
                guard held != (modifierDown[binding.id] ?? false) else { continue }
                modifierDown[binding.id] = held
                if held { shortcutPressed(binding) } else { shortcutReleased(binding) }
                continue
            }
            guard binding.key.keyCode == code else { continue }
            // A modifier event fires only when its state changes, so repeated flags events do nothing.
            guard pressed != (modifierDown[binding.id] ?? false) else { continue }
            modifierDown[binding.id] = pressed
            if pressed { shortcutPressed(binding) } else { shortcutReleased(binding) }
        }
    }

    /// Registers every shortcut that is a key combination; re-registers only when the list changed.
    private func refreshShortcuts() {
        let combos = ShortcutStore.load().filter { !$0.key.isModifierOnly }
        let signature = combos.map { "\($0.id)|\($0.key.keyCode)|\($0.key.modifiers)|\($0.action.rawValue)|\($0.doubleTap)" }
            .joined(separator: ";")
        guard signature != shortcutSignature else { return }
        shortcutSignature = signature
        shortcutHotKeys.forEach { $0.unregister() }
        shortcutHotKeys = []
        for (index, binding) in combos.enumerated() {
            let hotKey = HotKey(id: UInt32(10 + index))
            hotKey.onPress = { [weak self] in Task { @MainActor in self?.shortcutPressed(binding) } }
            hotKey.onRelease = { [weak self] in Task { @MainActor in self?.shortcutReleased(binding) } }
            hotKey.register(keyCode: UInt32(binding.key.keyCode), modifiers: binding.key.carbonModifiers)
            shortcutHotKeys.append(hotKey)
        }
    }

    /// A shortcut was pressed. Double-tap bindings act only on the second quick press.
    private func shortcutPressed(_ binding: ShortcutBinding) {
        if binding.key.isModifierOnly, binding.doubleTap {
            guard tapDetector.isDouble(binding.id, now: Date().timeIntervalSinceReferenceDate) else { return }
        }
        Diagnostics.log("zkratka", "\(binding.action.rawValue) \(binding.key.label) diktuje=\(isDictating)")
        switch binding.action {
        case .pushToTalk:
            guard !handsFreeActive else { return }
            startDictation()
            if isDictating { pushToTalkKey = binding.key }
        case .handsFree:
            toggleHandsFree(binding.key)
        case .pressEnter:
            Paster.pressReturn()
        }
    }

    /// A shortcut was released. Only hold-to-talk reacts: it ends dictation unless hands-free took over.
    private func shortcutReleased(_ binding: ShortcutBinding) {
        guard binding.action == .pushToTalk, !handsFreeActive else { return }
        stopDictation()
    }

    /// Hands-free: starts dictation and keeps it running until the same shortcut stops it.
    private func toggleHandsFree(_ key: DictationKey) {
        // The second tap of a double tap is also a press of the hold-to-talk key on the same modifier, and that
        // press has just started a dictation. Stopping it here ended hands-free before it began (0.1 s dictations,
        // tapped again and again, 2026-12-03); the started dictation continues hands-free instead.
        if Self.handsFreeTakesOver(isDictating: isDictating, handsFree: handsFreeActive,
                                   heldKeyCode: pushToTalkKey?.keyCode, handsFreeKey: key) {
            handsFreeActive = true
            pushToTalkKey = nil
            Diagnostics.log("diktát", "dvojí ťuknutí: diktuje dál bez držení")
            return
        }
        if isDictating {
            stopDictation()
        } else {
            handsFreeActive = true
            startDictation()
            if !isDictating { handsFreeActive = false }
        }
    }

    private func startDictation() {
        if stopEndedCallForDictation() { return }
        guard requireAccount() else { return }
        // Keys pressed while the user records a new dictation key must not start dictation.
        guard !isDictating, !isMeetingRecording, !DictationKeyRecorder.shared.isRecording else {
            Diagnostics.log("diktát", "start přeskočen: diktuje=\(isDictating) schůzka=\(isMeetingRecording) záznam klávesy=\(DictationKeyRecorder.shared.isRecording)")
            return
        }
        do {
            try recorder.start()
            pushToTalkKey = nil
            isDictating = true
            panels.showHUD(
                onConfirm: { [weak self] in self?.stopDictation() },
                onCancel: { [weak self] in self?.cancelDictation() }
            )
        } catch {
            Diagnostics.log("diktát", "nahrávání selhalo: \(error.localizedDescription)")
            lastError = L10n.f("Nahrávání selhalo: %@", error.localizedDescription)
        }
    }

    /// Ends dictation and transcribes the audio into the active app.
    private func stopDictation() {
        guard isDictating else { return }
        handsFreeActive = false
        pushToTalkKey = nil
        isDictating = false
        panels.hideHUD()
        recorder.stop()
        let samples = recorder.drain()
        let stats = recorder.stats
        let held = Date().timeIntervalSince(stats.started)
        let first = stats.firstBufferAfter.map { String(format: "%.2f s", $0) } ?? "nikdy"
        Diagnostics.log("diktát", String(format: "konec: drženo %.1f s, zvuk %.1f s, bloků %d, prázdných %d, první blok %@, formát %@, rms %.4f",
                                         held, Double(samples.count) / 16_000, stats.buffers, stats.emptyChunks, first, stats.format,
                                         DictationNoise.rms(samples)))
        // The microphone delivered nothing usable during a deliberate hold: say so instead of a silent nothing.
        // A short tap is usually accidental and stays quiet; a short clip with some audio goes on to Whisper.
        let noAudio = stats.buffers == 0 || stats.emptyChunks == stats.buffers || samples.isEmpty
        if noAudio, held >= 0.6 {
            panels.showToast(title: L10n.t("Mikrofon nic nenahrál"),
                             message: L10n.t("Zkus to znovu. Když se to opakuje, zkontroluj mikrofon v Nastavení → Mikrofon."),
                             primary: nil, secondary: nil)
            return
        }
        transcribeAndPaste(samples, app: ActiveContext.current())
    }

    /// Discards the current dictation, keeps the audio so the user can undo.
    private func cancelDictation() {
        guard isDictating else { return }
        handsFreeActive = false
        pushToTalkKey = nil
        isDictating = false
        panels.hideHUD()
        recorder.stop()
        cancelledSamples = recorder.drain()
        panels.showToast(
            title: L10n.t("Diktování zrušeno"),
            message: L10n.t("Přepis jsme zahodili. Můžeš ho vrátit."),
            primary: (L10n.t("Vrátit zpět"), { [weak self] in self?.undoCancelled() }),
            secondary: (L10n.t("Otevřít historii"), { [weak self] in
                self?.section = .dictation
                NSApp.activate(ignoringOtherApps: true)
            })
        )
    }

    private func undoCancelled() {
        guard let samples = cancelledSamples else { return }
        cancelledSamples = nil
        transcribeAndPaste(samples)
    }

    private func transcribeAndPaste(_ samples: [Float], app: String? = nil) {
        // Too little audio to hold a word: Whisper only invents text from it ("You, you, you…", the vocabulary
        // prompt). Checked here so the undo of a cancelled dictation is covered too.
        guard samples.count >= DictationNoise.minimumSamples else {
            Diagnostics.log("diktát", "nepřepsáno: zvuk \(String(format: "%.2f", Double(samples.count) / 16_000)) s")
            return
        }
        let rms = DictationNoise.rms(samples)
        let seconds = Double(samples.count) / 16_000
        // A short press that caught only silence: Whisper looped on it for up to 17 s (2026-12-09). Nothing to paste.
        if DictationNoise.isQuietPress(rms: rms, seconds: seconds) {
            Diagnostics.log("diktát", "zahozeno: ticho, rms \(String(format: "%.4f", rms)) délka \(String(format: "%.2f", seconds)) s")
            return
        }
        transcribingDictation += 1
        Task {
            defer { transcribingDictation -= 1 }
            do {
                let scored = try await transcriber.transcribeScored(samples)
                let raw = scored.text
                // Corrections, then snippets (a cue becomes its text), then the style chosen for this app.
                let snippetText = Snippets.apply(Corrections.apply(raw))
                let usedSnippet = snippetText != Corrections.apply(raw)
                let text = usedSnippet ? snippetText : WritingStyle.apply(snippetText, app: app)
                // Nobody spoke (silence, keyboard tapping, music): the recognizer's stock phrase is not pasted.
                if DictationNoise.isNoise(text, samples: samples) {
                    Diagnostics.log("diktát", "zahozen tichý přepis, znaků \(text.count) rms=\(String(format: "%.4f", DictationNoise.rms(samples))) délka=\(String(format: "%.1f", Double(samples.count) / 16_000)) s")
                    panels.showToast(title: L10n.t("Nic jsem nevložil"),
                                     message: L10n.t("Nezachytil jsem žádnou řeč."),
                                     primary: nil, secondary: nil)
                    return
                }
                // Recognizer noise (one word looping, known hallucinations) is never pasted into another app.
                if RuleSummarizer.isLooping(text) {
                    // Why it was dropped and how it started, so a wrongly dropped dictation can be diagnosed from the log.
                    let words = text.lowercased().split(whereSeparator: { !$0.isLetter })
                    let unique = words.isEmpty ? 1 : Double(Set(words).count) / Double(words.count)
                    let start = String(text.prefix(160)).replacingOccurrences(of: "\n", with: " ")
                    // rms and length tell a microphone that delivered silence from a recognizer that looped on real speech.
                    let rms = String(format: "%.4f", DictationNoise.rms(samples))
                    let seconds = String(format: "%.1f", Double(samples.count) / 16_000)
                    Diagnostics.log("diktát", "zahozen šum, znaků \(text.count) komprese=\(String(format: "%.2f", RuleSummarizer.compressionRatio(text))) unikátní=\(String(format: "%.2f", unique)) halucinace=\(Notetaker.isHallucination(text)) rms=\(rms) délka=\(seconds) s začátek=\"\(start)\"")
                    panels.showToast(title: L10n.t("Nic jsem nevložil"),
                                     message: L10n.t("Přepis vypadal jako šum (opakující se slova). Zkus to znovu."),
                                     primary: nil, secondary: nil)
                    return
                }
                LearnedVocabulary.learn(text)
                if !text.isEmpty { learnVoice(from: samples) }
                lastDictation = text
                shownDictation = text
                usage.addDictation(
                    words: text.split(whereSeparator: \.isWhitespace).count,
                    seconds: Double(samples.count) / 16_000,
                    app: app,
                    confidence: scored.confidence
                )
                history = DictationHistory.append(text: text, app: app)
                // rms of every pasted dictation, to check the quiet-press threshold (`DictationNoise.quietPressRMS`) later.
                Diagnostics.log("diktát", "vloženo, znaků \(text.count) rms=\(String(format: "%.4f", rms)) délka=\(String(format: "%.1f", seconds)) s")
                if !Paster.paste(text) {
                    lastError = L10n.t("Chybí oprávnění Usnadnění přístupu. Text je ve schránce, vlož ho přes Cmd+V.")
                }
            } catch {
                lastError = L10n.f("Přepis selhal: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - Editing a transcript

    /// Replaces the text of one transcript line and learns from the fix. With `learn` (the edit dialog's toggle) the
    /// changed words go into the corrections dictionary at once, the line's names into Whisper's word list, and a toast
    /// offers the fix for the whole transcript. Otherwise a fix is only counted: a misheard non-word ("skruszka") is
    /// learned when the same fix comes back (`Corrections.repeatsToLearn`), and every new fix gets a "Naučit se?" toast.
    func editEntry(_ entry: TranscriptEntry, in meetingURL: URL?, text newText: String, learn: Bool) {
        let clean = newText.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = meetingURL, !clean.isEmpty, clean != entry.text, !isBusy(url) else { return }
        guard Self.rewriteLine(of: entry, in: url, with: "**\(entry.speaker)** _\(entry.time)_: \(clean)") else {
            lastError = L10n.t("Replika se mezitím změnila. Zkus to znovu.")
            loadSelected()
            return
        }
        loadSelected()

        if learn {
            LearnedVocabulary.learn(clean)
            let pairs = Corrections.learn(original: entry.text, edited: clean)
            if !pairs.isEmpty { rememberCorrections(pairs, fixing: url) }
            return
        }
        let known = Corrections.all
        let pairs = Corrections.learn(original: entry.text, edited: clean).filter { !Corrections.isKnown($0, in: known) }
        guard !pairs.isEmpty else { return }
        var counts = Corrections.candidates
        let repeated = Corrections.noteRepeats(pairs, in: &counts, isWord: Corrections.isDictionaryWord)
        Corrections.candidates = counts
        if !repeated.isEmpty {
            Diagnostics.log("slovník", "opakovaná oprava naučena (\(repeated.count))")
            rememberCorrections(repeated, fixing: url)
            return
        }
        panels.showToast(
            title: L10n.t("Naučit se opravu?"),
            message: pairs.map { "\($0.from) → \($0.to)" }.joined(separator: ", "),
            primary: (label: L10n.t("Naučit se"), action: { [weak self] in
                self?.rememberCorrections(pairs, fixing: url)
            }),
            secondary: nil
        )
    }

    /// Adds word fixes to the corrections dictionary (their counts are done with) and offers them for the whole
    /// transcript in a toast; the transcript changes only on that click.
    private func rememberCorrections(_ pairs: [(from: String, to: String)], fixing url: URL) {
        let dictionary = Corrections.adding(pairs, to: Corrections.all)
        Corrections.all = dictionary
        corrections = dictionary
        var counts = Corrections.candidates
        for pair in pairs { counts[Corrections.key(from: pair.from, to: pair.to)] = nil }
        Corrections.candidates = counts
        panels.showToast(
            title: L10n.t("Naučil jsem se opravy"),
            message: pairs.map { "\($0.from) → \($0.to)" }.joined(separator: ", "),
            primary: (label: L10n.t("Opravit v celém přepisu"), action: { [weak self] in
                self?.applyCorrections(pairs, to: url)
            }),
            secondary: nil
        )
    }

    func deleteEntry(_ entry: TranscriptEntry) {
        guard let url = selected?.url, !isBusy(url) else { return }
        if !Self.rewriteLine(of: entry, in: url, with: nil) {
            lastError = L10n.t("Replika se mezitím změnila. Zkus to znovu.")
        }
        loadSelected()
    }

    /// Applies word pairs to the text of every line of one transcript (whole words; speaker names stay).
    func applyCorrections(_ pairs: [(from: String, to: String)], to url: URL) {
        guard !isBusy(url), let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var changed = 0
        let lines = text.components(separatedBy: "\n").map { line -> String in
            guard let match = line.firstMatch(of: Self.linePattern) else { return line }
            var body = String(match.3)
            for pair in pairs { body = Corrections.replaceWholeWord(pair.from, with: pair.to, in: body) }
            guard body != String(match.3) else { return line }
            changed += 1
            return "**\(match.1)** _\(match.2)_: \(body)"
        }
        guard changed > 0 else { return }
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        if selected?.url == url { loadSelected() }
    }

    /// Rewrites the transcript line of `entry` (found by its position), or deletes it when `replacement` is nil.
    /// Fails when the line at that position no longer matches the entry, so a stale view cannot damage the file.
    static func rewriteLine(of entry: TranscriptEntry, in url: URL, with replacement: String?) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        var lines = text.components(separatedBy: "\n")
        var seen = -1
        for (position, line) in lines.enumerated() where line.firstMatch(of: linePattern) != nil {
            seen += 1
            guard seen == entry.index else { continue }
            guard line == "**\(entry.speaker)** _\(entry.time)_: \(entry.text)" else { return false }
            if let replacement {
                lines[position] = replacement
            } else {
                lines.remove(at: position)
                // Drop the blank line that followed the removed entry.
                if position < lines.count, lines[position].isEmpty { lines.remove(at: position) }
            }
            return (try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)) != nil
        }
        return false
    }

    // MARK: - Learning the user's voice

    /// Dictation is always the user speaking, so every dictation of three seconds or more teaches
    /// the voice profile. The first one creates it; later ones refine it when they sound like the same person.
    private func learnVoice(from samples: [Float]) {
        guard samples.count >= 3 * 16_000 else { return }
        Task {
            let result = try? await speakerDiarizer.diarize(samples)
            // A dictation outside meetings does not keep the models loaded (each dictation length is a new input shape).
            releaseDiarizerWhenIdle()
            guard let result,
                  let dominant = result.seconds.max(by: { $0.value < $1.value }),
                  let embedding = result.embeddings[dominant.key] else { return }
            if var profile = VoiceProfile.load() {
                // Skip a dictation that sounds like somebody else (a colleague at the keyboard, loud background).
                guard cosine(profile.embedding, embedding) >= profile.learnThreshold() else { return }
                profile.improve(with: embedding, seconds: dominant.value)
                profile.save()
                voiceProfile = profile
            } else {
                let profile = VoiceProfile(embedding: embedding, seconds: dominant.value)
                profile.save()
                voiceProfile = profile
            }
        }
    }

    // MARK: - Corrections (Slovník)

    /// Learns word corrections from the user's edit of the last dictation.
    func learnFromEdit() {
        let pairs = Corrections.learn(original: shownDictation, edited: lastDictation)
        guard !pairs.isEmpty else { return }
        let dictionary = Corrections.adding(pairs, to: Corrections.all)
        Corrections.all = dictionary
        corrections = dictionary
        shownDictation = lastDictation
        panels.showToast(
            title: L10n.t("Naučil jsem se opravy"),
            message: pairs.map { "\($0.from) → \($0.to)" }.joined(separator: ", "),
            primary: nil,
            secondary: nil
        )
    }

    func addCorrection(from: String, to: String) {
        guard !from.isEmpty, !to.isEmpty else { return }
        var dictionary = Corrections.all
        dictionary[from] = to
        Corrections.all = dictionary
        corrections = dictionary
    }

    /// Removes a fix from Slovník. It is never learned again without asking (the toast still offers it).
    func removeCorrection(_ from: String) {
        var dictionary = Corrections.all
        if let to = dictionary[from] {
            var counts = Corrections.candidates
            counts[Corrections.key(from: from, to: to)] = Corrections.refused
            Corrections.candidates = counts
        }
        dictionary.removeValue(forKey: from)
        Corrections.all = dictionary
        corrections = dictionary
    }
}
