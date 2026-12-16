import AppKit
import SwiftUI

/// Debug aid: draws the main window content in an off-screen window and writes it as a PNG.
/// Run with DICTUM_RENDER_UI=/path/out.png. Optional DICTUM_RENDER_SECTION picks the section
/// (dictation, meetings, insights, story, settings). Never starts recording or the hotkeys.
@MainActor
enum UIRender {
    static func run(to path: String) async {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // DICTUM_RENDER_DARK=1 draws in dark mode, without touching the user's theme setting.
        if ProcessInfo.processInfo.environment["DICTUM_RENDER_DARK"] == "1" {
            app.appearance = NSAppearance(named: .darkAqua)
        }

        // DICTUM_RENDER_TAB=voice shows the Overview's second tab; the user's choice is put back afterwards.
        let previousTab = UserDefaults.standard.string(forKey: "overviewTab")
        if let tab = ProcessInfo.processInfo.environment["DICTUM_RENDER_TAB"] {
            UserDefaults.standard.set(tab, forKey: "overviewTab")
        }
        defer {
            if let previousTab { UserDefaults.standard.set(previousTab, forKey: "overviewTab") }
            else { UserDefaults.standard.removeObject(forKey: "overviewTab") }
        }
        // Built only when a view needs it: a render that needs no model (the feedback sheet) stays light. Renders
        // never read the Keychain (see `Keychain.isHarness`).
        lazy var model = AppModel()
        // DICTUM_RENDER_EXPAND=browser opens that row of the Overview usage card.
        if let kind = ProcessInfo.processInfo.environment["DICTUM_RENDER_EXPAND"] {
            OverviewState.shared.expanded = InsightsView.AppKind.allCases.first { "\($0)" == kind }
        }
        if let name = ProcessInfo.processInfo.environment["DICTUM_RENDER_SECTION"],
           let section = AppSection.allCases.first(where: { "\($0)" == name }) {
            model.section = section
        }
        // DICTUM_RENDER_MEETING=<part of a file name> opens that meeting (read only), e.g. to check the speakers.
        if let wanted = ProcessInfo.processInfo.environment["DICTUM_RENDER_MEETING"] {
            model.refreshMeetings()
            if let meeting = model.meetings.first(where: { $0.url.lastPathComponent.contains(wanted) }) ?? model.meetings.first {
                model.section = .meetings
                model.selected = meeting
                // DICTUM_RENDER_DETAIL_TAB=notes|transcript|summary opens that tab of the meeting detail.
                switch ProcessInfo.processInfo.environment["DICTUM_RENDER_DETAIL_TAB"] {
                case "notes": MeetingDetailTab.shared.select(.notes, for: meeting.url)
                case "transcript": MeetingDetailTab.shared.select(.transcript, for: meeting.url)
                case "summary": MeetingDetailTab.shared.select(.summary, for: meeting.url)
                default: break
                }
                // DICTUM_RENDER_LIBRARY_ASK=<question> shows the answer card with its real sources, the answer from
                // DICTUM_RENDER_LIBRARY_ANSWER (or "asking" while it is written).
                if let question = ProcessInfo.processInfo.environment["DICTUM_RENDER_LIBRARY_ASK"] {
                    let answer = ProcessInfo.processInfo.environment["DICTUM_RENDER_LIBRARY_ANSWER"] ?? ""
                    model.previewLibraryAnswer(question: question, answer: answer, asking: answer == "asking",
                                               earlier: ["kdo pustil loyalty welcome", "kde se používá path optimizer"])
                    if ProcessInfo.processInfo.environment["DICTUM_RENDER_ALL_SOURCES"] == "1" { LibraryAskDraft.shared.showAllSources = true }
                }
                // DICTUM_RENDER_LIBRARY_QUERY=<text> types that into the search under the meeting list.
                if let query = ProcessInfo.processInfo.environment["DICTUM_RENDER_LIBRARY_QUERY"] {
                    LibraryAskDraft.shared.text = query
                }
                // DICTUM_RENDER_NAME_EDIT=chip:Osoba 1 or line:3 shows that speaker name as an open text field.
                if let editing = ProcessInfo.processInfo.environment["DICTUM_RENDER_NAME_EDIT"] {
                    SpeakerNameDrafts.shared.editing = editing
                }
            }
        }
        // The meeting list's search: open with this text, and optionally narrowed to a person.
        if let query = ProcessInfo.processInfo.environment["DICTUM_RENDER_SEARCH"] {
            MeetingsLayoutState.shared.searchOpen = true
            model.meetingQuery = query
        }
        if let person = ProcessInfo.processInfo.environment["DICTUM_RENDER_PERSON"] {
            model.personFilter = person
        }
        let env = ProcessInfo.processInfo.environment
        // DICTUM_RENDER_SIZE=960x620 checks the default window size; 1180x800 otherwise.
        let parts = (env["DICTUM_RENDER_SIZE"] ?? "1180x800").split(separator: "x").compactMap { Double($0) }
        let size = parts.count == 2 ? NSSize(width: parts[0], height: parts[1]) : NSSize(width: 1180, height: 800)
        let root: AnyView
        if env["DICTUM_RENDER_PLAIN"] == "1" {
            // Plain text and a symbol only: tells a broken view tree from broken text drawing.
            root = AnyView(VStack {
                Text("Hello Dictum system").font(.system(size: 40))
                Text("Hello Dictum Inter").font(.custom("Inter", size: 40))
                Image(systemName: "waveform").font(.system(size: 40))
            }.frame(width: size.width, height: size.height).background(Color.white))
        } else if let variant = env["DICTUM_RENDER_VARIANT"] {
            // Parts of the window on their own, to find the part that stops drawing.
            let part: AnyView
            switch variant {
            case "sidebar": part = AnyView(Sidebar(model: model))
            case "split": part = AnyView(NavigationSplitView { Text("Sidebar text") } detail: { Text("Detail text") })
            case "split-sidebar": part = AnyView(NavigationSplitView { Sidebar(model: model) } detail: { Text("Detail text") })
            case "split-tint": part = AnyView(NavigationSplitView { Text("Sidebar text") } detail: { Text("Detail text") }
                .navigationSplitViewStyle(.balanced).tint(Theme.accentDeep))
            case "insights": part = AnyView(InsightsView(usage: model.usage, model: model))
            // The Overview's meetings tab with fictional sample meetings (or none), without the app model.
            case "insights-meetings", "insights-meetings-empty":
                let stats = MeetingStats.compute(from: variant == "insights-meetings" ? sampleMeetings() : [], owner: "")
                part = AnyView(OverviewPage(tab: .constant("meetings"), share: {}) {
                    MeetingInsightsPage(stats: stats, open: { _ in })
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.canvas))
            case "meetings": part = AnyView(MeetingsView(model: model))
            case "setup": part = AnyView(SetupCard(model: model).frame(width: 200))
            case "c-plain": part = AnyView(NavigationSplitView { Sidebar(model: model) } detail: {
                InsightsView(usage: model.usage, model: model)
            })
            case "c-group": part = AnyView(NavigationSplitView { Sidebar(model: model) } detail: {
                Group { InsightsView(usage: model.usage, model: model) }
            })
            case "c-canvas": part = AnyView(NavigationSplitView { Sidebar(model: model) } detail: {
                InsightsView(usage: model.usage, model: model).background(Theme.canvas)
            })
            case "c-backdrop": part = AnyView(NavigationSplitView { Sidebar(model: model) } detail: {
                InsightsView(usage: model.usage, model: model).background(
                    ZStack {
                        Theme.canvas
                        Circle().fill(Theme.accent.opacity(0.08)).frame(width: 520, height: 520)
                            .blur(radius: 140).offset(x: -260, y: 280)
                    }.ignoresSafeArea())
            })
            case "c-inset": part = AnyView(NavigationSplitView { Sidebar(model: model) } detail: {
                InsightsView(usage: model.usage, model: model).safeAreaInset(edge: .top) { EmptyView() }
            })
            case "c-style": part = AnyView(NavigationSplitView { Sidebar(model: model) } detail: {
                InsightsView(usage: model.usage, model: model)
            }.navigationSplitViewStyle(.balanced).tint(Theme.accentDeep))
            case "c-full": part = AnyView(ContentView(model: model))
            // The launcher's "Notetaker zastaven" banner, while morphing (stopping) and finished (stopped).
            // A toast with its panel edge drawn, to check the shadow fits inside the panel.
            case "toast":
                part = AnyView(ToastView(title: L10n.t("Nic se nevložilo"), message: L10n.t("Nezachytil jsem žádnou řeč."),
                                         primary: nil, secondary: nil)
                    .fixedSize()
                    .border(Color.red.opacity(0.6), width: 1)
                    .padding(20)
                    .background(Color(white: 0.85)))
            case "launcher-stopping", "launcher-stopped", "launcher-resume":
                LauncherState.shared.stopNotice = .init(title: L10n.t("Notetaker zastaven"), detail: L10n.t("Hovor skončil."),
                                                        done: variant != "launcher-stopping", resumable: variant == "launcher-resume")
                part = AnyView(LauncherView(model: model).background(Color(white: 0.85)))
            // A running recording: the launcher handle with its counter (12:34), the open pill with the counter beside
            // "Ukončit Notetaker" (over an hour), the dictation label with the key from Settings.
            case "launcher-recording", "launcher-recording-pill", "launcher-dictate":
                if variant != "launcher-dictate" {
                    model.previewRecording(startedAt: Date().addingTimeInterval(variant == "launcher-recording" ? -754 : -3_725), file: nil)
                }
                if variant != "launcher-recording" {
                    LauncherState.shared.expanded = true
                    LauncherState.shared.hovered = variant == "launcher-dictate" ? "dictate" : "meeting"
                }
                part = AnyView(LauncherView(model: model).background(Color(white: 0.85)))
            // The meetings list during a recording, with made-up meetings (no files are read): the live card and the
            // recording's row with their counters.
            case "meetings-recording":
                let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                let now = Date()
                // DICTUM_RENDER_LIVE_TITLE names the recording (fictional); without it the card shows the fallback.
                let live = AppModel.MeetingFile(url: folder.appendingPathComponent("schuzka-render-live.md"),
                                                date: now.addingTimeInterval(-2_754), heading: env["DICTUM_RENDER_LIVE_TITLE"])
                let older = [("Plánování Q1", -26_000.0), ("Stand-up e-shop", -90_000.0), ("Revize newsletteru", -180_000.0)]
                    .enumerated().map { index, item in
                        AppModel.MeetingFile(url: folder.appendingPathComponent("schuzka-render-\(index).md"),
                                             date: now.addingTimeInterval(item.1), heading: item.0)
                    }
                model.meetings = [live] + older
                // Drawn on white: in light mode unless dark is asked for (a dark system drew white text on the white page).
                if env["DICTUM_RENDER_DARK"] != "1" { app.appearance = NSAppearance(named: .aqua) }
                model.previewModelReady()
                // DICTUM_RENDER_SOURCE=mic: a recording that hears only the microphone (no Teams, silent system audio).
                let micOnly = env["DICTUM_RENDER_SOURCE"] == "mic"
                model.previewRecording(startedAt: live.date, file: live.url, teams: !micOnly, otherSide: !micOnly)
                // Level bars frozen at a moment of speech (newest first); DICTUM_RENDER_LEVELS=silent shows the idle row.
                // DICTUM_RENDER_LEVELS=live leaves them running (idle shimmer, nothing records), for DICTUM_RENDER_MEASURE.
                switch env["DICTUM_RENDER_LEVELS"] {
                case "silent": LevelBars.previewHistory = [0]
                case "live": LevelBars.previewHistory = nil
                default: LevelBars.previewHistory = [0.82, 0.95, 0.7, 0.4, 0.62, 0.88, 0.5, 0.2, 0.05, 0.3, 0.55, 0.35, 0.1]
                }
                // Today's calendar with free/busy statuses, which the card leaves out (all-day events never reach it).
                let today = Calendar.current.startOfDay(for: now)
                func event(_ title: String, _ hour: Double, _ hours: Double, online: Bool = false) -> CalendarEvent {
                    let start = today.addingTimeInterval(hour * 3_600)
                    return CalendarEvent(id: title, title: title, start: start, end: start.addingTimeInterval(hours * 3_600),
                                         isOnline: online, joinURL: nil)
                }
                model.previewCalendar([event("Working elsewhere", 9, 8),
                                       event("Plánování Q1", 10, 1, online: true), event("Tentative", 13, 1),
                                       event("Revize newsletteru", 15, 0.5)])
                part = AnyView(MeetingsView(model: model).background(Theme.canvas))
            // A transcript with fictional people: the name above "Osoba 2" open as a field with the people to pick
            // from under it (the second row marked, as after one ↓). Nothing is read or written.
            case "speaker-rename":
                let lines: [(String, String, String)] = [
                    ("Já", "00:01", "Dobrý den, můžeme začít s plánem na první čtvrtletí."),
                    ("Roman Bílý", "00:06", "Ahoj, mám připravená čísla z kampaně."),
                    ("Osoba 2", "00:12", "Já bych k tomu doplnil výsledky newsletteru."),
                    ("Osoba 2", "00:18", "Otevíranost byla 41 procent."),
                    ("Simona Horáková", "01:02", "Díky, to se hodí do souhrnu.")
                ]
                let entries = lines.enumerated().map { index, line in
                    AppModel.TranscriptEntry(speaker: line.0, time: line.1, text: line.2, index: index)
                }
                TranscriptBubble.assignColors(entries.map(\.speaker))
                let suggestions = SpeakerSuggestions.build(current: "Osoba 2", speakers: entries.map(\.speaker),
                                                           participants: ["Roman Bílý", "Simona Horáková", "Jan Šebek"],
                                                           voices: ["Petra Malá"])
                SpeakerNameDrafts.shared.editing = "line:2"
                SpeakerPickerState.shared.highlight = 1
                if env["DICTUM_RENDER_DARK"] != "1" { app.appearance = NSAppearance(named: .aqua) }
                part = AnyView(VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        TranscriptBubble(entry: entry,
                                         showHeader: index == 0 || entries[index - 1].speaker != entry.speaker,
                                         onInlineSave: { _ in },
                                         onRenameSpeaker: { _ in },
                                         nameSuggestions: index == 2 ? suggestions : [],
                                         onPickSpeaker: { _ in },
                                         moveTargets: entries.map(\.speaker),
                                         onMoveLine: { _ in })
                    }
                    Spacer()
                }
                .padding(24)
                .background(Theme.canvas))
            // A line with someone else's answer inside it, the answer marked (as the user would before a right click),
            // and the same transcript after "Rozdělit: výběr patří mluvčímu ▸ Simona Horáková". Fictional people, nothing
            // is read or written. The right-click menu of the marked text is printed (menus do not draw off screen).
            case "split-line":
                let long = "Takže to shrnu, dobrý den Simono. -Dobrý den. Když se podíváme na čísla, kampaň vyšla nad plán."
                let transcript = """
                # Plánování kampaně · 4. 12. 2026 10:00

                **Já** _00:01_: Můžeme začít.

                **Roman Bílý** _00:06_: \(long)

                **Simona Horáková** _00:31_: Díky, to se hodí do souhrnu.
                """
                // DICTUM_RENDER_SPLIT_FROM_STOP=1: the mark dragged from right after "Simono" (". -Dobrý den").
                let marked = env["DICTUM_RENDER_SPLIT_FROM_STOP"] == "1" ? (long as NSString).range(of: ". -Dobrý den")
                    : (long as NSString).range(of: "Dobrý den", options: .backwards)
                let before = AppModel.parse(transcript)
                let after = LineSplit.split(transcript: transcript, index: 1, speaker: "Roman Bílý", time: "00:06", text: long,
                                            selection: marked, to: "Simona Horáková").map { AppModel.parse($0.transcript) } ?? []
                BubbleText.previewMark = (long, marked)
                TranscriptBubble.assignColors(before.map(\.speaker))
                if env["DICTUM_RENDER_DARK"] != "1" { app.appearance = NSAppearance(named: .aqua) }
                func bubbles(_ entries: [AppModel.TranscriptEntry]) -> some View {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            TranscriptBubble(entry: entry,
                                             showHeader: index == 0 || entries[index - 1].speaker != entry.speaker,
                                             onInlineSave: { _ in },
                                             moveTargets: AppModel.orderedSpeakers(entries),
                                             onMoveLine: { _ in },
                                             onSplitLine: { _, _ in })
                        }
                    }
                }
                func titles(_ items: [NSMenuItem], depth: Int = 0) -> [String] {
                    items.flatMap { item -> [String] in
                        let own = String(repeating: "    ", count: depth) + (item.isSeparatorItem ? "—" : item.title + (item.submenu == nil ? "" : " ▸"))
                        return [own] + titles(item.submenu?.items ?? [], depth: depth + 1)
                    }
                }
                let menuBubble = TranscriptBubble(entry: before[1], onInlineSave: { _ in }, moveTargets: AppModel.orderedSpeakers(before),
                                                  onMoveLine: { _ in }, onSplitLine: { _, _ in })
                print("menu (selection):\n" + titles(menuBubble.textMenu(marked)).joined(separator: "\n"))
                let caret = NSRange(location: (long as NSString).range(of: "Když se").location, length: 0)
                print("menu (caret):\n" + titles(menuBubble.textMenu(caret)).joined(separator: "\n"))
                part = AnyView(VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: "Před: \"\((long as NSString).substring(with: marked))\" označené").font(.fig(12, .semibold)).foregroundStyle(.secondary)
                    bubbles(before)
                    Divider().padding(.vertical, 8)
                    Text(verbatim: "Po rozdělení → Simona Horáková").font(.fig(12, .semibold)).foregroundStyle(.secondary)
                    bubbles(after)
                    Spacer()
                }
                .padding(24)
                .background(Theme.canvas))
            // The "Kdo mluvil?" chip of "Osoba 2" open for rewriting: the same picker as above a line, chip-sized.
            case "speaker-chip-rename":
                TranscriptBubble.assignColors(["Já", "Roman Bílý", "Osoba 2", "Simona Horáková"])
                let suggestions = SpeakerSuggestions.build(current: "Osoba 2", speakers: ["Já", "Roman Bílý", "Osoba 2", "Simona Horáková"],
                                                           participants: ["Roman Bílý", "Simona Horáková", "Jan Šebek"],
                                                           voices: ["Petra Malá"])
                SpeakerNameDrafts.shared.editing = "chip:Osoba 2"
                SpeakerPickerState.shared.query = "s"
                SpeakerPickerState.shared.hovered = 1
                if env["DICTUM_RENDER_DARK"] != "1" { app.appearance = NSAppearance(named: .aqua) }
                part = AnyView(VStack(alignment: .leading, spacing: 4) {
                    SpeakerNameEditor(label: "Osoba 2", tint: TranscriptBubble.color(for: "Osoba 2"), suggestions: suggestions,
                                      dotSize: 6, fontSize: 12, fieldWidth: 150, rename: { _ in }, pick: { _ in })
                    Spacer()
                }
                .padding(24)
                .background(Theme.canvas))
            // A made-up meeting (written to the temporary folder, nothing of the user's is read) on its transcript tab,
            // with the named chip "Tomáš Krejčí" in "Mluvčí v této schůzce" open as a name field with the picker.
            case "speaker-strip-rename":
                let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                let url = folder.appendingPathComponent("schuzka-2026-12-03_10-00 Render.md")
                let transcript = """
                # Plánování kampaně · 3. 12. 2026 10:00

                **Já** _00:01_: Dobrý den, můžeme začít s plánem na první čtvrtletí.

                **Tomáš Krejčí** _00:06_: Ahoj, mám připravená čísla z kampaně.

                **Osoba 4** _00:12_: Já bych k tomu doplnil výsledky newsletteru.

                **Simona Horáková** _00:20_: Díky, to se hodí do souhrnu.

                **Tomáš Krejčí** _00:31_: Otevíranost byla 41 procent, proklik 6.

                **Já** _00:40_: Super, pošlu to dál.

                """
                try? transcript.write(to: url, atomically: true, encoding: .utf8)
                let meeting = AppModel.MeetingFile(url: url, date: Date(), heading: "Plánování kampaně")
                if env["DICTUM_RENDER_DARK"] != "1" { app.appearance = NSAppearance(named: .aqua) }
                model.previewModelReady()
                model.previewSpeakerProfiles(["Petra Malá", "Tomáš Veselý"])
                model.meetings = [meeting]
                model.section = .meetings
                model.selected = meeting
                MeetingDetailTab.shared.select(.transcript, for: url)
                SpeakerNameDrafts.shared.editing = "chip:Tomáš Krejčí"
                SpeakerPickerState.shared.highlight = 0
                part = AnyView(MeetingsView(model: model))
            // A made-up meeting with two shared-screen screenshots between its lines (temporary folder only).
            case "meeting-screens":
                let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                    .appendingPathComponent("dictum-render-screens-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("schuzka-2026-12-16_10-00 Render.md")
                let transcript = """
                # Výsledky kampaně · 16. 12. 2026 10:00

                **Tomáš Krejčí** _00:04_: Nasdílím vám prezentaci s výsledky.

                **Tomáš Krejčí** _00:15_: Tady je přehled za čtvrté čtvrtletí, otevíranost 41 procent.

                **Já** _00:31_: A jak si vedl newsletter?

                **Simona Horáková** _00:48_: Proklik šest procent, to je nejvíc za rok.

                **Tomáš Krejčí** _01:05_: Další slide ukazuje plán na leden.

                **Já** _01:20_: Super, pošlu to dál.

                """
                try? transcript.write(to: url, atomically: true, encoding: .utf8)
                let slides: [(String, [String], Double)] = [
                    ("Výsledky kampaně Q4", ["Otevíranost e-mailů: 41 %", "Proklik newsletteru: 6 %", "Nové registrace: 1 240"], 12),
                    ("Plán na leden", ["Zimní kampaň od 8. 1.", "Nový newsletter pro firmy", "Rozpočet beze změny"], 63)
                ]
                var list: [MeetingScreen] = []
                for (number, slide) in slides.enumerated() {
                    let name = MeetingScreens.fileName(number: number + 1, t: slide.2)
                    try? FileManager.default.createDirectory(at: MeetingScreens.folder(for: url), withIntermediateDirectories: true)
                    if let image = Self.renderSlide(title: slide.0, lines: slide.1) {
                        try? VideoAnalysis.writeJPEG(image, to: MeetingScreens.folder(for: url).appendingPathComponent(name))
                    }
                    list.append(MeetingScreen(file: name, time: VideoTime.clock(slide.2), t: slide.2,
                                              ocrText: ([slide.0] + slide.1).joined(separator: "\n"), source: "teams"))
                }
                try? MeetingScreens.save(list, for: url)
                let meeting = AppModel.MeetingFile(url: url, date: Date(), heading: "Výsledky kampaně")
                if env["DICTUM_RENDER_DARK"] != "1" { app.appearance = NSAppearance(named: .aqua) }
                model.previewModelReady()
                model.meetings = [meeting]
                model.section = .meetings
                model.selected = meeting
                MeetingDetailTab.shared.select(.transcript, for: url)
                part = AnyView(MeetingsView(model: model))
            // The feedback sheet with sample text, on the window canvas as a sheet would sit.
            case "feedback":
                let draft = FeedbackDraft.shared
                draft.kind = .bug
                draft.message = "Při diktování do Outlooku se občas vloží jen polovina textu. Stalo se mi to dnes dvakrát."
                draft.name = "Jiří"
                draft.includeDiagnostics = true
                // The preview open, with a sample attachment, so its look is in the PNG too.
                draft.showAttachment = true
                draft.attachment = FeedbackDiagnostics.redact([
                    "2026-12-02 10:00:00.000 [start] verze 0.9 session=AB12 pid=4242",
                    "2026-12-02 10:00:04.000 [tep] paměť=200 MB nahrávání=false soubor=- hovor=-",
                    "2026-12-02 10:01:12.000 [diktát] zahozen šum, znaků 64 rms=0.0003 délka=4.2 s začátek=\"Ahoj\"",
                ]).joined(separator: "\n")
                // Natural height, as the real sheet sizes itself, not stretched to the canvas.
                part = AnyView(FeedbackSheet(cancel: {}, submit: { _, _, _, _, _ in })
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.2), radius: 16, y: 6))
            // Settings → Propojení, the Ollama row in the automatic setup's states. Prepared state only: the row never
            // asks or starts Ollama here (refreshes: false), and nothing is downloaded.
            // DICTUM_RENDER_LANG=cs draws them as colleagues see them.
            case "ollama-installing", "ollama-verifying", "ollama-pulling", "ollama-ready", "ollama-checklist", "ollama-waiting":
                switch variant {
                case "ollama-installing": OllamaInstaller.shared.preview(.downloading(0.42))
                case "ollama-verifying": OllamaInstaller.shared.preview(.verifying)
                case "ollama-ready": OllamaState.shared.preview(running: true, models: [OllamaConnector.model], pulling: false, fraction: 1)
                case "ollama-waiting":
                    OllamaState.shared.preview(running: true, models: [], pulling: false, fraction: 0)
                    OllamaInstaller.shared.preview(.idle, notice: .meteredNetwork)
                default: OllamaState.shared.preview(running: true, models: [], pulling: true, fraction: 0.63)
                }
                if variant == "ollama-checklist" {
                    // Whisper is loaded: the gate never downloads the summary model while it is not.
                    model.previewModelReady()
                    part = AnyView(SetupChecklistCard(model: model, compact: true).frame(width: 240).padding(20))
                } else {
                    part = AnyView(Form {
                        Section(L10n.t("Lokální model (Ollama)")) { OllamaRow(refreshes: false) }
                    }
                    .formStyle(.grouped)
                    .frame(width: 620)
                    .fixedSize(horizontal: false, vertical: true))
                }
            // The Dictum account with a made-up user: the sign-in screen (also with an error and no network), the
            // consent screen after the first sign-in, and Settings → Účet. Nothing is read, saved or sent.
            case "account-gate", "account-gate-error", "account-gate-progress", "account-keychain", "account-consent",
                 "account-settings":
                let account = AccountStore.shared
                // An explicit look either way, so the light render does not follow a dark system.
                NSApplication.shared.appearance = NSAppearance(named: env["DICTUM_RENDER_DARK"] == "1" ? .darkAqua : .aqua)
                let user = StoredSession(refreshToken: "-", userID: "00000000-0000-0000-0000-000000000000",
                                         email: "jana.testova@example.com", provider: "google", fullName: "Jana Testová")
                switch variant {
                case "account-gate":
                    account.preview(stored: nil)
                    part = AnyView(SignInGateView(account: account))
                case "account-gate-error":
                    account.preview(stored: nil, signingIn: nil,
                                    error: AccountError.providerDisabled(AuthProvider.facebook.title).errorDescription, online: false)
                    part = AnyView(SignInGateView(account: account))
                case "account-gate-progress":
                    account.preview(stored: nil, signingIn: .azure)
                    part = AnyView(SignInGateView(account: account))
                case "account-keychain":
                    account.preview(stored: nil, keychainUnavailable: true)
                    part = AnyView(KeychainUnavailableView(account: account))
                case "account-consent":
                    account.preview(stored: user)
                    part = AnyView(ConsentView(account: account))
                default:
                    account.preview(stored: user, consent: true)
                    part = AnyView(Form { AccountSettingsSection(account: account) }
                        .formStyle(.grouped)
                        .scrollContentBackground(.hidden)
                        .frame(width: 720)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .background(Theme.canvas))
                }
            // The "Videa" section with made-up videos in a temporary folder (see UIRenderVideos.swift).
            case let name where name.hasPrefix("videos"):
                part = videosPart(name, model: model)
            default: part = AnyView(Text("unknown variant"))
            }
            root = AnyView(part.environment(\.font, .custom("Inter", size: 14))
                .frame(width: size.width, height: size.height).background(Color.white))
        } else if env["DICTUM_NO_FONTS"] == "1" {
            root = AnyView(ContentView(model: model).frame(width: size.width, height: size.height))
        } else {
            root = AnyView(ContentView(model: model)
                .environment(\.font, .custom("Inter", size: 14))
                .frame(width: size.width, height: size.height))
        }
        let host = NSHostingView(rootView: root)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()

        try? await Task.sleep(for: .seconds(3))
        // DICTUM_RENDER_MEASURE=1: CPU time this process used over 10 s with the window up (animations included).
        if env["DICTUM_RENDER_MEASURE"] == "1" {
            func cpu() -> Double {
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                    + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
            }
            let before = cpu(), ticks = LevelHistory.ticks
            try? await Task.sleep(for: .seconds(10))
            print(String(format: "DICTUM_RENDER_CPU %.1f %% of one core over 10 s, %d level-bar frames", (cpu() - before) * 10,
                         LevelHistory.ticks - ticks))
        }
        print("DICTUM_RENDER_WINDOW \(window.windowNumber)")
        fflush(stdout)
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        // Time for an outside `screencapture -l <window>` of the composited window.
        try? await Task.sleep(for: .seconds(6))
    }

    /// Twelve weeks of made-up meetings with fictional people: a weekly series, stand-ups and one-off meetings.
    /// A fixed seed, so every render shows the same numbers.
    static func sampleMeetings(now: Date = Date()) -> [MeetingRecord] {
        var seed: UInt64 = 42
        func random(_ range: ClosedRange<Int>) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return range.lowerBound + Int((seed >> 33) % UInt64(range.count))
        }
        let people = ["Roman Bílý", "Simona Horáková", "Jan Šebek", "Petra Malá", "Tomáš Krejčí", "Lucie Dvořáková", "Martin Veselý"]
        let oneOffs = ["Kampaň Vánoce 2026", "Revize newsletteru", "Plánování Q1", "Nový e-shop: checkout", nil, nil, "Workshop s agenturou"]
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        var records: [MeetingRecord] = []
        for back in 0..<84 {
            guard let day = calendar.date(byAdding: .day, value: -back, to: today) else { continue }
            let weekday = (calendar.component(.weekday, from: day) + 5) % 7
            guard weekday < 5 else { continue }
            var plan: [(hour: Int, title: String?, minutes: Int, people: [String])] = []
            if weekday == 0 { plan.append((10, "CRM – týdenní porada", random(45...70), Array(people.prefix(4)))) }
            if weekday == 1 || weekday == 3 { plan.append((9, "Stand-up e-shop", random(12...25), [people[0], people[2], people[5]])) }
            if random(0...9) < 4 {
                var crew: [String] = []
                for _ in 0..<random(1...3) {
                    let person = people[random(0...people.count - 1)]
                    if !crew.contains(person) { crew.append(person) }
                }
                plan.append((random(11...16), oneOffs[random(0...oneOffs.count - 1)], random(25...95), crew))
            }
            for item in plan {
                guard let start = calendar.date(bySettingHour: item.hour, minute: 0, second: 0, of: day), start <= now else { continue }
                let total = Double(item.minutes * 60) * 0.85
                let mine = total * Double(random(22...40)) / 100
                var speaking: [String: TimeInterval] = ["Já": mine, "Osoba 2": total * 0.04]
                for (index, person) in item.people.enumerated() {
                    speaking[person] = (total - mine) * 0.96 / Double(item.people.count) * (index == 0 ? 1.2 : 0.9)
                }
                records.append(MeetingRecord(url: URL(fileURLWithPath: "/tmp/sample-\(records.count).md"), title: item.title,
                                             start: start, duration: Double(item.minutes * 60), speaking: speaking,
                                             participants: item.people))
            }
        }
        return records
    }
}

extension UIRender {
    /// A made-up slide for the render harness: a title and bullet lines on white, 1280×720.
    static func renderSlide(title: String, lines: [String]) -> CGImage? {
        let size = NSSize(width: 1280, height: 720)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1280, pixelsHigh: 720, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(calibratedRed: 0.05, green: 0.23, blue: 0.18, alpha: 1).setFill()
        NSRect(x: 0, y: 640, width: 1280, height: 80).fill()
        (title as NSString).draw(at: NSPoint(x: 64, y: 520), withAttributes: [
            .font: NSFont.boldSystemFont(ofSize: 60), .foregroundColor: NSColor.black])
        for (index, line) in lines.enumerated() {
            ("•  " + line as NSString).draw(at: NSPoint(x: 80, y: 400 - CGFloat(index) * 90), withAttributes: [
                .font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.darkGray])
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}
