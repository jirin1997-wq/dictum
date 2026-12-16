import AppKit
import CoreText
import SwiftUI

@main
struct DictumApp: App {
    @StateObject private var model = AppModel()
    /// The Dictum account (Supabase): until someone is signed in, the window shows the sign-in screen and the app
    /// model does not start.
    @ObservedObject private var account = AccountStore.shared
    @AppStorage("appLanguage") private var appLanguage: String = "auto"

    init() {
        // Claude connector: Claude Desktop / Claude Code start "Dictum --mcp" and talk over stdin/stdout.
        // Must run before anything else can print to stdout.
        if CommandLine.arguments.contains("--mcp") {
            MCPConnector.run()
        }
        Self.registerBundledFonts()
        if ProcessInfo.processInfo.environment["DICTUM_SELFTEST"] == "1" {
            exit(SelfTest.run())
        }
        // Shared-screen check on saved pictures: DICTUM_SCREEN_CHECK=a.jpg:b.png prints what each reads and whether it
        // would be kept as a shared screen (ScreenPick). Reads only the given files.
        if let paths = ProcessInfo.processInfo.environment["DICTUM_SCREEN_CHECK"] {
            Task { @MainActor in
                for path in paths.split(separator: ":").map(String.init) {
                    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { print("\(path): nelze načíst"); continue }
                    let started = Date()
                    let text = await ScreenWatch.readStage(image)
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    let words = ScreenPick.words(text).count
                    print("\(URL(fileURLWithPath: path).lastPathComponent): obsah=\(ScreenPick.isContent(text, names: [])) slov=\(words) ocr=\(ms) ms \(image.width)x\(image.height)")
                }
                exit(0)
            }
            RunLoop.main.run()
        }
        // Whole video pipeline on one YouTube link into a temporary root, JSON report, exit (see VideoHarness.swift).
        if let link = ProcessInfo.processInfo.environment["DICTUM_VIDEO_TEST"] {
            Task { @MainActor in
                exit(await VideoHarness.run(link: link))
            }
            RunLoop.main.run()
        }
        // Accuracy measurement on a recording with known content (see Eval.swift). Never opens the UI.
        if let path = ProcessInfo.processInfo.environment["DICTUM_EVAL"] {
            Task { @MainActor in
                await EvalHarness.run(audioPath: path)
                exit(0)
            }
            RunLoop.main.run()
        }
        // Memory of the speaker diarization over many calls (see LeakHarness.swift). Never opens the UI.
        if let path = ProcessInfo.processInfo.environment["DICTUM_LEAKTEST"] {
            Task { @MainActor in
                await LeakHarness.run(audioPath: path)
                exit(0)
            }
            RunLoop.main.run()
        }
        // Load measurements (see LoadBench.swift). Never opens the UI of the app.
        if let mode = ProcessInfo.processInfo.environment["DICTUM_LOADBENCH"] {
            Task { @MainActor in
                await LoadBench.run(mode: mode)
                exit(0)
            }
            RunLoop.main.run()
        }
        // Re-runs the refine pass on one saved meeting (see ReprocessHarness in Eval.swift). Never opens the UI.
        if let path = ProcessInfo.processInfo.environment["DICTUM_REPROCESS"] {
            Task { @MainActor in
                await ReprocessHarness.run(transcriptPath: path)
                exit(0)
            }
            RunLoop.main.run()
        }
        // Prints the summary and the name the language model writes for one meeting. Never opens the UI.
        // Writes no file, unless DICTUM_SUMMARIZE_WRITE=1: then the summary replaces <meeting>.summary.txt and a
        // meeting without a name of its own (generic heading, or one made by the rules) gets the model's name.
        // DICTUM_CLEANUP_PREVIEW=<meeting.md> prints what the transcript cleanup would do and the speaker name
        // suggestions, without writing anything.
        // DICTUM_LEARN_PREVIEW=<meeting.md> prints what SpeakerLearning would decide for that meeting, saving nothing.
        if let path = ProcessInfo.processInfo.environment["DICTUM_LEARN_PREVIEW"] {
            let url = URL(fileURLWithPath: path)
            let samples = (try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)))
                .flatMap { try? JSONDecoder().decode([SpeakerSample].self, from: $0) } ?? []
            var lines: [String: Int] = [:]
            for line in ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n") {
                if let match = String(line).firstMatch(of: MeetingMerge.linePattern) { lines[String(match.1), default: 0] += 1 }
            }
            let outcome = SpeakerLearning.learn(meeting: url.deletingPathExtension().lastPathComponent, samples: samples,
                                                lines: lines, profiles: SpeakerProfile.load(), user: VoiceProfile.load())
            for d in outcome.decisions {
                print(String(format: "%@: shoda %.2f odstup %.2f %d s -> %@", d.label, d.similarity, d.margin, Int(d.seconds), d.reason))
            }
            exit(0)
        }
        // DICTUM_ONE_TO_ONE_PREVIEW=<meeting.md> prints what the 1:1 relabel of the refine would make of that meeting
        // (its .orig copies when there are), saving nothing. Names are masked: only the label counts are printed.
        if let path = ProcessInfo.processInfo.environment["DICTUM_ONE_TO_ONE_PREVIEW"] {
            let url = URL(fileURLWithPath: path)
            let manager = FileManager.default
            let transcript = manager.fileExists(atPath: path + ".orig") ? URL(fileURLWithPath: path + ".orig") : url
            let sidecar = SpeakerSample.sidecarURL(for: url)
            let samplesURL = manager.fileExists(atPath: sidecar.path + ".orig") ? URL(fileURLWithPath: sidecar.path + ".orig") : sidecar
            let samples = (try? Data(contentsOf: samplesURL)).flatMap { try? JSONDecoder().decode([SpeakerSample].self, from: $0) } ?? []
            let text = (try? String(contentsOf: transcript, encoding: .utf8)) ?? ""
            var counts: [String: Int] = [:]
            for line in text.split(separator: "\n") {
                if let match = String(line).firstMatch(of: MeetingMerge.linePattern) { counts[String(match.1), default: 0] += 1 }
            }
            let participants = TeamsParticipants.load(for: url)
            let title = TeamsCall.refineTitle(heading: AppModel.headingTitle(of: url), fileTitle: MeetingTitles.fileTitle(of: url),
                                              origin: MeetingTitles.origin(of: url))
            // DICTUM_ONE_TO_ONE_PERSON=<name> treats the meeting as a 1:1 call with that person (a meeting saved before
            // its participants were kept).
            let person = ProcessInfo.processInfo.environment["DICTUM_ONE_TO_ONE_PERSON"]
                ?? TeamsCall.oneToOnePerson(participants: participants, title: title, owner: NSFullUserName())
            let mask = { (label: String) -> String in
                if label == "Já" || SpeakerNaming.isGeneric(label) { return label }
                return person.map { SpeakerLearning.sameName(label, $0) } == true ? "<osoba 1:1>" : "<jiné jméno>"
            }
            func masked(_ counts: [String: Int]) -> String {
                var result: [String: Int] = [:]
                for (label, count) in counts { result[mask(label), default: 0] += count }
                return result.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            }
            print("účastníci: \(participants.count), název je osoba: \(title.flatMap { TeamsCall.personTitle($0) } != nil), 1:1: \(person != nil)")
            print("před: \(masked(counts))")
            if let person {
                let renames = TeamsCall.oneToOneRenames(present: Array(counts.keys), samples: samples, person: person,
                                                        profiles: SpeakerProfile.load(), user: VoiceProfile.load()?.embedding)
                var after = counts
                for rename in renames {
                    after[rename.into, default: 0] += after[rename.from] ?? 0
                    after[rename.from] = nil
                }
                print("přejmenování: \(renames.map { "\(mask($0.from))→\(mask($0.into))" }.joined(separator: ", "))")
                print("po: \(masked(after))")
            }
            exit(0)
        }
        if let path = ProcessInfo.processInfo.environment["DICTUM_CLEANUP_PREVIEW"] {
            let url = URL(fileURLWithPath: path)
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let cleaned = TranscriptCleanup.clean(text)
            func counts(_ text: String) -> [String: Int] {
                var result: [String: Int] = [:]
                for line in text.components(separatedBy: "\n") {
                    if let match = line.firstMatch(of: MeetingMerge.linePattern) { result[String(match.1), default: 0] += 1 }
                }
                return result
            }
            print("noise: \(cleaned.noise) echo: \(cleaned.echo)")
            print("before: \(counts(text).sorted { $0.key < $1.key })")
            print("after: \(counts(cleaned.text).sorted { $0.key < $1.key })")
            let lines = cleaned.text.components(separatedBy: "\n").compactMap { line -> (speaker: String, text: String)? in
                line.firstMatch(of: MeetingMerge.linePattern).map { (String($0.1), String($0.3)) }
            }
            print("suggestions: \(SpeakerNaming.suggestions(lines: lines, participants: TeamsParticipants.load(for: url), owner: NSFullUserName()))")
            if ProcessInfo.processInfo.environment["DICTUM_CLEANUP_PREVIEW_TEXT"] == "1" { print(cleaned.text) }
            exit(0)
        }
        // Read only: retrieval check over the saved meetings. DICTUM_LIBRARY_EVAL=<file>, one case per line:
        // question<TAB>expected text|other expected text. Prints the number of the first excerpt with any of them.
        if let path = ProcessInfo.processInfo.environment["DICTUM_LIBRARY_EVAL"] {
            Task { @MainActor in
                let model = AppModel()
                model.refreshMeetings()
                let cases = ((try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)) ?? "")
                    .split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }.filter { $0.count == 2 }
                var found = 0
                for item in cases {
                    let start = Date()
                    let prepared = model.libraryRequest(for: item[0])
                    let wanted = item[1].split(separator: "|").map { MeetingSearch.words(String($0)).joined(separator: " ") }
                    func has(_ text: String) -> Bool {
                        let folded = MeetingSearch.words(text).joined(separator: " ")
                        return wanted.contains { folded.contains($0) }
                    }
                    let rank = prepared.context.excerpts.first { has($0.text) }?.number
                    let inContext = has(prepared.user)
                    if rank != nil || inContext { found += 1 }
                    print(String(format: "%@ výpis=%@ kontext=%@ výpisů=%d schůzek=%d znaků=%d %.0f ms · %@",
                                 rank != nil ? "OK " : (inContext ? "ctx" : "MISS"), rank.map(String.init) ?? "-",
                                 inContext ? "ano" : "ne", prepared.context.excerpts.count,
                                 Set(prepared.context.excerpts.map(\.url)).count, prepared.user.count,
                                 Date().timeIntervalSince(start) * 1000, item[0]))
                }
                print("nalezeno \(found)/\(cases.count)")
                exit(0)
            }
            RunLoop.main.run()
        }
        // Read only: what a question about all meetings sends (DICTUM_LIBRARY_ASK=<question>), and with
        // DICTUM_LIBRARY_ANSWER=1 the model's answer, exactly as the question box under the meeting list does.
        if let question = ProcessInfo.processInfo.environment["DICTUM_LIBRARY_ASK"] {
            Task { @MainActor in
                let model = AppModel()
                model.refreshMeetings()
                let prepared = model.libraryRequest(for: question)
                print("MEETINGS \(model.meetings.count), CONTEXT \(prepared.user.count) znaků, VÝPISŮ \(prepared.context.excerpts.count)")
                print(prepared.user)
                if ProcessInfo.processInfo.environment["DICTUM_LIBRARY_ANSWER"] == "1" {
                    let start = Date()
                    let reply = (try? await LanguageModel.send(system: prepared.system, user: prepared.user, maxTokens: 1_500,
                                                               temperature: 0.1)) ?? "-"
                    print("\nANSWER (\(Int(Date().timeIntervalSince(start))) s):\n"
                          + AppModel.cleanedLibraryAnswer(reply, excerpts: prepared.context.excerpts.count))
                }
                exit(0)
            }
            RunLoop.main.run()
        }
        // Read only: the name a meeting would get from its saved summary (MeetingTitles), next to its current name.
        // Read only: the answer to DICTUM_ASK_QUESTION about one meeting, with the same instructions as the app.
        if let path = ProcessInfo.processInfo.environment["DICTUM_ASK_PREVIEW"],
           let question = ProcessInfo.processInfo.environment["DICTUM_ASK_QUESTION"] {
            Task { @MainActor in
                let text = (try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)) ?? ""
                let transcript = RuleSummarizer.usableLines(text).joined(separator: "\n")
                let reply = (try? await LanguageModel.send(system: AppModel.meetingAnswerInstructions(),
                                                           user: "Přepis schůzky:\n" + transcript + "\n\nOtázka: " + question,
                                                           maxTokens: 1_000)) ?? "-"
                print("ANSWER:\n" + reply)
                exit(0)
            }
            RunLoop.main.run()
        }
        if let path = ProcessInfo.processInfo.environment["DICTUM_TITLE_PREVIEW"] {
            Task { @MainActor in
                let url = URL(fileURLWithPath: path)
                let transcript = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let summary = (try? String(contentsOf: AppModel.summaryURL(for: url), encoding: .utf8)) ?? ""
                let original = AppModel.headingTitle(of: url)
                let known = AppModel.knownPeople(for: url)
                print("current: \(original ?? "-")  needsModelTitle: \(AppModel.needsModelTitle(url))  people: \(original.map { MeetingTitles.people(in: $0, known: known) } ?? [])")
                let topic = await MeetingSummarizer.title(summary: summary, transcript: transcript,
                                                          participants: TeamsParticipants.load(for: url), people: known)
                let teamsName = original.flatMap { MeetingTitles.isNoTopic($0, known: known) ? $0 : nil }
                print("topic: \(topic ?? "-")")
                print("name: \(topic.map { MeetingTitles.compose(topic: $0, original: teamsName, known: known) } ?? "-")")
                exit(0)
            }
            RunLoop.main.run()
        }
        if let path = ProcessInfo.processInfo.environment["DICTUM_SUMMARIZE"] {
            Task { @MainActor in
                let url = URL(fileURLWithPath: path)
                let write = ProcessInfo.processInfo.environment["DICTUM_SUMMARIZE_WRITE"] == "1"
                let transcript = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let notes = (try? String(contentsOf: AppModel.notesURL(for: url), encoding: .utf8)) ?? ""
                print("model: \(LanguageModel.provider.map { "\($0)" } ?? "none") \(OllamaConnector.model)")
                let started = Date()
                let name = await MeetingSummarizer.title(transcript: transcript)
                print("name: \(name ?? "-")")
                do {
                    let summary = try await MeetingSummarizer.summarize(transcript: transcript, notes: notes,
                                                                        participants: TeamsParticipants.load(for: url))
                    print(summary)
                    if write, !summary.isEmpty, !AppModel.isRuleSummary(summary) {
                        try summary.write(to: AppModel.summaryURL(for: url), atomically: true, encoding: .utf8)
                        print("written: summary")
                        // Only a meeting without a name or with a rule name, never a name the user typed.
                        if let name, AppModel.headingTitle(of: url).map(AppModel.isRuleTitle) ?? true,
                           MeetingTitles.origin(of: url)?.source != .user,
                           let current = try? String(contentsOf: url, encoding: .utf8) {
                            let renamed = AppModel.renamedTranscript(current, to: name, start: AppModel.startDate(of: url) ?? Date())
                            try renamed.write(to: url, atomically: true, encoding: .utf8)
                            print("written: name")
                        }
                    }
                } catch {
                    print("error: \(error.localizedDescription)")
                }
                print("seconds: \(Int(Date().timeIntervalSince(started)))")
                exit(0)
            }
            RunLoop.main.run()
        }
        if let path = ProcessInfo.processInfo.environment["DICTUM_FONT_SAMPLE"] {
            SelfTest.renderFontSample(to: path)
            exit(0)
        }
        // Used by scripts/make-app.sh: writes the app icon as a 1024 px PNG, then exits.
        if let path = ProcessInfo.processInfo.environment["DICTUM_RENDER_ICON"] {
            let image = AppIcon.image(style: AppIcon.selectedStyle, size: 1024)
            if let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
            exit(0)
        }
        // Debug aid: renders the main window content off screen to a PNG, then exits (see UIRender.swift).
        if let path = ProcessInfo.processInfo.environment["DICTUM_RENDER_UI"] {
            Task { @MainActor in
                await UIRender.run(to: path)
                exit(0)
            }
            RunLoop.main.run()
        }
        // Normal run only: log file, heartbeat, stall watchdog, crash and unclean-exit markers.
        Diagnostics.start()
    }

    /// Registers every bundled font (Geist, Inter, Figtree) so `.custom(...)` resolves.
    private static func registerBundledFonts() {
        if ProcessInfo.processInfo.environment["DICTUM_NO_FONTS"] == "1" { return }
        let urls = Bundle.module.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") ?? []
        for url in urls {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    var body: some Scene {
        WindowGroup("Dictum") {
            AccountRoot(model: model, account: account)
                .id(appLanguage) // rebuild the tree when the UI language changes
                .environment(\.font, .custom("Inter", size: 14))
                .frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 960, height: 620)
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            if account.allowsUse || model.isMeetingRecording || model.isDictating {
                menuItems
            } else {
                // Nobody signed in: no recording or dictation from the menu, only the way to the sign-in screen.
                Button(L10n.t("Přihlásit se do Dicta…")) {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                }
                Divider()
                Text(L10n.f("Dictum %@", UpdateChecker.currentVersion))
                Divider()
                Button(L10n.t("Ukončit Dictum")) {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        } label: {
            Image(systemName: model.isMeetingRecording || model.isDictating ? "record.circle.fill" : "waveform")
                // The menu bar icon exists from launch even when the main window does not open (closed before quitting,
                // login item). Starting here keeps the hotkeys, launcher and meeting detection running without it
                // (2026-12-04: a build that started only from the window left dictation dead).
                .task { account.activate() }
                .task(id: account.allowsUse) { if account.allowsUse { model.start() } }
        }
    }

    @ViewBuilder
    private var menuItems: some View {
            Button(L10n.t("Zobrazit nadcházející schůzky")) {
                model.openUpcomingMeetings()
            }
            Menu(L10n.t("Minulé poznámky")) {
                let recent = Array(model.meetings.prefix(8))
                if recent.isEmpty {
                    Text(L10n.t("Žádné nedávné poznámky"))
                }
                ForEach(recent) { meeting in
                    Button(meeting.title) { model.openMeeting(meeting) }
                }
                Divider()
                Button(L10n.t("Všechny poznámky")) { model.openPastNotes() }
            }
            Divider()
            Button(model.isMeetingRecording ? L10n.t("Ukončit Notetaker") : L10n.t("Spustit Notetaker")) {
                model.toggleMeeting()
            }
            Button(L10n.t("Otevřít Dictum")) {
                NSApp.activate(ignoringOtherApps: true)
            }
            Divider()
            Button(L10n.t("Vložit poslední přepis")) {
                model.pasteLastDictation()
            }
            .disabled(model.lastDictation.isEmpty)
            Menu(L10n.t("Transformovat výběr")) {
                ForEach(Transforms.all) { transform in
                    Button(L10n.t(transform.name)) { model.runTransform(transform) }
                }
                Divider()
                Button(L10n.t("Upravit transformace…")) {
                    model.section = .transforms
                    model.openMainWindow()
                }
            }
            Button(L10n.t("Zkratky")) {
                model.openSettings()
            }
            Menu(L10n.t("Mikrofon")) {
                let current = UserDefaults.standard.string(forKey: "micDeviceUID") ?? ""
                Button((current.isEmpty ? "✓ " : "") + L10n.t("Výchozí systémový")) {
                    UserDefaults.standard.set("", forKey: "micDeviceUID")
                }
                ForEach(AudioDevices.inputDevices()) { device in
                    Button((current == device.uid ? "✓ " : "") + device.name) {
                        UserDefaults.standard.set(device.uid, forKey: "micDeviceUID")
                    }
                }
            }
            Menu(L10n.t("Jazyky")) {
                let current = UserDefaults.standard.string(forKey: "transcriptionLanguage") ?? "auto"
                ForEach(PreferencesView.languageOptions, id: \.code) { option in
                    Button((current == option.code ? "✓ " : "") + option.name) {
                        UserDefaults.standard.set(option.code, forKey: "transcriptionLanguage")
                    }
                }
            }
            Divider()
            Button(L10n.t("Nastavení…")) {
                model.openSettings()
            }
            Button(L10n.t("Napsat zpětnou vazbu…")) {
                model.openFeedback()
            }
            Divider()
            // Which version runs, and the newer one when it is out (UpdateChecker).
            Text(L10n.f("Dictum %@", UpdateChecker.currentVersion))
            if let release = UpdateChecker.shared.available {
                Button(L10n.f("Nainstalovat verzi %@", release.version)) {
                    Task { await model.installUpdate(release) }
                }
            }
            Divider()
            Button(L10n.t("Ukončit Dictum")) {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
    }
}
