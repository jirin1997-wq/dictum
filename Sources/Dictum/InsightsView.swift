import AppKit
import SwiftUI

/// Overview in the Flow Insights layout: a light panel with the title, tabs (usage / voice / meetings) and a share
/// button; usage shows three stat cards over usage by kind of app and the streak calendar.
/// The setup checklist lives in the sidebar, not here.
/// The page scrolls: content taller than the window used to push the whole split view off screen.
struct InsightsView: View {
    @ObservedObject var usage: UsageStore
    @ObservedObject var model: AppModel
    @ObservedObject private var overview = OverviewState.shared
    @ObservedObject private var meetingStats = MeetingStatsStore.shared
    /// "usage", "voice" or "meetings".
    @AppStorage("overviewTab") private var tab: String = "usage"

    private let calendar = Calendar.current
    private let weeks = 12

    var body: some View {
        OverviewPage(tab: $tab, share: { model.section = .story }) {
            switch tab {
            case "voice": voicePage
            case "meetings": meetingsPage
            default: usagePage
            }
        }
    }

    /// Panel a shade lighter than the window, as in Flow; dark mode a shade lighter than the dark canvas.
    static let panel = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
        return isDark ? NSColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1) : NSColor(red: 0.985, green: 0.983, blue: 0.977, alpha: 1)
    })

    // MARK: - Pages

    /// Meeting statistics from the transcripts on disk. Loaded when the tab is shown and again whenever the
    /// meeting list changes (a new recording, a rename, a delete); the store reuses what it read before.
    private var meetingsPage: some View {
        MeetingInsightsPage(stats: meetingStats.stats, open: openMeeting)
            .onAppear { meetingStats.refresh(model.meetings) }
            .onChange(of: model.meetings) { _, meetings in meetingStats.refresh(meetings) }
    }

    /// Opens a meeting in the Meetings section, as "Minulé poznámky" does. A folder filter or a search that would
    /// hide its row is cleared, so the selected meeting is also visible in the list.
    private func openMeeting(_ url: URL) {
        guard let meeting = model.meetings.first(where: { $0.url == url }) else { return }
        if let folder = model.folderFilter, url.deletingLastPathComponent().lastPathComponent != folder {
            model.folderFilter = nil
        }
        if !model.meetingQuery.isEmpty { model.meetingQuery = "" }
        MeetingsLayoutState.shared.tab = 0
        model.section = .meetings
        model.selected = meeting
    }

    private var usagePage: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 22) {
                wpmCard.frame(maxWidth: .infinity)
                fixesCard.frame(maxWidth: .infinity)
                totalCard.frame(maxWidth: .infinity)
            }
            .frame(height: 250)

            // Fixed height: inside a scroll view "fill the rest" has no rest to fill.
            HStack(alignment: .top, spacing: 22) {
                kindCard.frame(maxWidth: .infinity, maxHeight: .infinity)
                streakCard.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 380)
        }
    }

    private var voicePage: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 22) {
                learningCard.frame(maxWidth: .infinity, maxHeight: .infinity)
                voiceCard.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 300)
            // Words per app, the detail behind the kinds on the usage page.
            usageCard
                .frame(height: 340)
        }
    }

    // MARK: - Top cards

    /// Words per minute: big number, then a half-circle gauge against a 150 wpm target.
    private var wpmCard: some View {
        let wpm = usage.wordsPerMinute
        let fraction = min(Double(wpm ?? 0) / 150, 1)
        return card {
            bigNumber(wpm.map { "\($0)" } ?? "–", caption: L10n.t("Slov za minutu"))
            Spacer(minLength: 0)
            VStack(spacing: 6) {
                // Half-gauge: track arc plus value arc, both drawn from the left end over the top.
                ZStack {
                    GaugeArc(fraction: 1)
                        .stroke(Theme.accentDeep.opacity(0.14), style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    GaugeArc(fraction: fraction)
                        .stroke(Theme.accentDeep, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                }
                .aspectRatio(2, contentMode: .fit)
                .padding(.horizontal, 16)
                Text("\(Int((fraction * 100).rounded())) %")
                    .font(.fig(24, .bold))
                    .contentTransition(.numericText())
                Text(L10n.t("Cíl 150 wpm"))
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// What the app has learned: recognition confidence over time (the trend the user asked for), the voice
    /// profile's progress towards its maximum, learned words, corrections and saved people.
    private var learningCard: some View {
        let trend = usage.confidenceChange()
        let daily = usage.dailyConfidence(30)
        let people = SpeakerProfile.load().count
        let learnedWords = LearnedVocabulary.learnedCount
        return card {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(trend.map { "\(Int($0.now.rounded())) %" } ?? "–")
                        .font(.fig(34, .semibold))
                        .contentTransition(.numericText())
                    caption(L10n.t("Jistota přepisu"))
                }
                Spacer(minLength: 8)
                if let change = trend?.change {
                    Label(String(format: "%+.1f b.", change), systemImage: change >= 0 ? "arrow.up.right" : "arrow.down.right")
                        .font(.fig(12, .semibold))
                        .labelStyle(.titleAndIcon)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                }
            }
            ConfidenceSpark(values: daily)
                .frame(height: 90)
            Text(L10n.t("Jak jistý si je přepis za posledních 30 dní. Roste s hlasovým profilem a slovníkem."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            row("\(learnedWords) \(L10n.t("naučených slov")) · \(Corrections.all.count) \(L10n.t("oprav")) · \(people) \(L10n.t("lidí"))",
                icon: "text.book.closed")
        }
    }

    /// Total words, a 7-day badge, and a shortcut to the transcript folder.
    private var totalCard: some View {
        let badge = OverviewKit.badge("\(weekWords) \(L10n.t("za 7 dní"))", icon: "arrow.up.right")
        let desktop = VStack(alignment: .leading, spacing: 2) {
            Label(L10n.t("Desktop"), systemImage: "desktopcomputer")
                .font(.fig(13))
                .foregroundStyle(.secondary)
            Text("\(usage.totalWords) \(L10n.t("slov"))")
                .font(.fig(15, .semibold))
                .lineLimit(1)
                .fixedSize()
        }
        let open = Button {
            NSWorkspace.shared.open(Notetaker.outputDirectory())
        } label: {
            Text(L10n.t("Otevřít složku")).lineLimit(1).fixedSize()
        }
        .controlSize(.regular)
        return card {
            // Number and badge side by side when they fit, otherwise the badge under the number.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top) {
                    bigNumber("\(usage.totalWords)", caption: L10n.t("Celkem slov")).fixedSize()
                    Spacer(minLength: 8)
                    badge
                }
                VStack(alignment: .leading, spacing: 8) {
                    bigNumber("\(usage.totalWords)", caption: L10n.t("Celkem slov")).fixedSize()
                    badge
                }
            }
            Spacer(minLength: 0)
            row(L10n.f("%d min nahraných schůzek", usage.totalMeetingSeconds / 60), icon: "record.circle")
                .help(L10n.t("Celková délka schůzek, které Dictum nahrál přes Notetaker (Teams i ručně spuštěné)."))
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    desktop
                    Spacer(minLength: 8)
                    open
                }
                VStack(alignment: .leading, spacing: 8) {
                    desktop
                    open
                }
            }
        }
    }

    /// Fixes Dictum made for you: words you corrected once and it now writes right, plus learned words.
    private var fixesCard: some View {
        let corrected = Corrections.all.count
        let learned = LearnedVocabulary.learnedCount
        return card {
            bigNumber("\(corrected + learned)", caption: L10n.t("Oprav od Dictum"))
            Divider()
            infoRow("\(corrected) \(L10n.t("opravených slov"))",
                    help: L10n.t("Slova, která jsi jednou opravil. Dictum je příště napíše správně."))
            infoRow("\(learned) \(L10n.t("slov ve slovníku"))",
                    help: L10n.t("Jména a výrazy, které se Dictum naučil z tvých textů a schůzek."))
            Spacer(minLength: 0)
        }
    }

    private func infoRow(_ text: String, help: String) -> some View {
        HStack {
            Text(text)
                .font(.fig(14))
            Spacer()
            Image(systemName: "info.circle")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .help(help)
    }

    /// Voice profile progress and the saved voices of colleagues (they name speakers in meetings).
    private var voiceCard: some View {
        let voice = VoiceProfile.load()?.seconds ?? 0
        let people = SpeakerProfile.load()
        return card {
            bigNumber("\(Int(min(voice, 300) * 100 / 300)) %", caption: L10n.t("Hlasový profil"))
            ProgressView(value: min(voice, 300), total: 300)
                .tint(Theme.accentDeep)
            Text(voice >= 300
                 ? L10n.t("Hotovo. Dictum pozná tvůj hlas.")
                 : L10n.f("Ještě %d s mluvení a profil je hotový.", Int(300 - voice)))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            Divider()
            row("\(people.count) \(L10n.t("uložených hlasů kolegů"))", icon: "person.2")
            if !people.isEmpty {
                Text(people.prefix(5).map(\.name).joined(separator: ", "))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Button(L10n.t("Spravovat hlasy")) {
                UserDefaults.standard.set(PreferencesView.Category.speakers.rawValue, forKey: "preferencesCategory")
                model.section = .settings
            }
            .controlSize(.regular)
        }
    }

    // MARK: - Usage by kind of app

    /// Kinds of apps, as in Flow's desktop usage: what the dictated text was for.
    enum AppKind: CaseIterable {
        case ai, email, work, documents, personal, browser, other

        var title: String {
            switch self {
            case .ai: L10n.t("AI prompty")
            case .email: L10n.t("E-maily")
            case .work: L10n.t("Pracovní zprávy")
            case .documents: L10n.t("Dokumenty")
            case .personal: L10n.t("Osobní zprávy")
            case .browser: L10n.t("Web v prohlížeči")
            case .other: L10n.t("Ostatní aplikace")
            }
        }

        var icon: String {
            switch self {
            case .ai: "sparkles"
            case .email: "envelope"
            case .work: "text.bubble"
            case .documents: "doc.text"
            case .personal: "message"
            case .browser: "globe"
            case .other: "square.grid.2x2"
            }
        }

        /// Kind from the app name ("Google Chrome · Gmail" counts as e-mail). A browser without a known
        /// site is "web in the browser"; anything else unknown is "other apps".
        static func of(_ app: String) -> AppKind {
            let name = app.lowercased()
            let table: [(AppKind, [String])] = [
                (.ai, ["claude", "chatgpt", "openai", "cursor", "copilot", "gemini", "perplexity"]),
                (.email, ["outlook", "mail", "spark", "airmail", "superhuman", "thunderbird"]),
                (.work, ["teams", "slack", "zoom", "webex"]),
                (.personal, ["messages", "zprávy", "whatsapp", "telegram", "signal", "messenger", "discord"]),
                (.documents, ["word", "pages", "notes", "onenote", "poznámky", "notion", "obsidian", "textedit", "excel",
                              "powerpoint", "keynote", "numbers", "bear", "craft", "docs", "jira", "confluence"])
            ]
            for (kind, keys) in table where keys.contains(where: { name.contains($0) }) {
                return kind
            }
            if ActiveContext.browsers.contains(where: { name.contains($0) }) { return .browser }
            return .other
        }

        /// Words per kind, largest first, with the apps behind each kind. Empty kinds are left out.
        static func groups(_ appWords: [String: Int]) -> [(kind: AppKind, words: Int, apps: [String])] {
            var words: [AppKind: Int] = [:]
            var apps: [AppKind: [String]] = [:]
            for (app, count) in appWords {
                let kind = of(app)
                words[kind, default: 0] += count
                apps[kind, default: []].append(app)
            }
            return allCases.compactMap { kind in
                guard let total = words[kind], total > 0 else { return nil }
                let names = (apps[kind] ?? []).sorted { (appWords[$0] ?? 0) > (appWords[$1] ?? 0) }
                return (kind, total, names)
            }
            .sorted { $0.words > $1.words }
        }
    }

    /// "Google Chrome, Dictum +2": the two biggest apps of a kind, the rest as a count.
    static func appList(_ apps: [String]) -> String {
        let shown = apps.prefix(2).joined(separator: ", ")
        return apps.count > 2 ? "\(shown) +\(apps.count - 2)" : shown
    }

    /// Detail of one kind: every app (and browser site) with its words, then the last dictations of that kind.
    /// Older browser dictations have no site: Dictum learned the site from the window title only from 18. 11.
    private func breakdown(_ kind: AppKind, apps: [String]) -> some View {
        let recent = model.history.filter { AppKind.of($0.app ?? "") == kind && !RuleSummarizer.isLooping($0.text) }.prefix(4)
        let formatter = DateFormatter()
        formatter.dateFormat = "d. M. H:mm"
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(apps, id: \.self) { app in
                HStack {
                    Text(app).font(.fig(12, .medium))
                    Spacer()
                    Text("\(usage.appWords[app] ?? 0) \(L10n.t("slov"))")
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            }
            if kind == .browser {
                Text(L10n.t("Weby se rozlišují od 18. 11. (Gmail jde do e-mailů, ChatGPT do AI…). Starší diktáty v prohlížeči zůstávají tady."))
                    .font(.fig(11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !recent.isEmpty {
                Text(L10n.t("Poslední diktáty").uppercased())
                    .font(.fig(10, .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                ForEach(Array(recent)) { entry in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(formatter.string(from: entry.date)) · \(entry.app ?? "")")
                            .font(.fig(10))
                            .foregroundStyle(.tertiary)
                        Text(entry.text)
                            .font(.fig(12))
                            .lineLimit(2)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.03)))
    }

    private var kindCard: some View {
        let groups = AppKind.groups(usage.appWords)
        let total = max(groups.reduce(0) { $0 + $1.words }, 1)
        return card {
            cardHeader(L10n.t("Využití na počítači"), caption: "\(L10n.t("Celkem aplikací")) | \(usage.appWords.count)")
                .padding(.bottom, 6)
            if groups.isEmpty {
                Text(L10n.t("Zatím žádná data."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                // Rows open with a click: apps with their words, and the last dictations behind the number.
                ScrollView(.vertical) {
                VStack(spacing: 14) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                        let share = Double(group.words) / Double(total)
                        let open = overview.expanded == group.kind
                        VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 14) {
                            Image(systemName: group.kind.icon)
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .frame(width: 22)
                            GeometryReader { geo in
                                HStack(spacing: 0) {
                                    Text("\(Int((share * 100).rounded())) %")
                                        .font(.fig(12, .semibold))
                                        .foregroundStyle(index < 2 ? Color.white : Theme.accentDeep)
                                        .frame(width: max(50, geo.size.width * 0.5 * share / max(Double(groups[0].words) / Double(total), 0.01)), height: 32)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(barFill(index))
                                        )
                                    // Kind and word count, and under it the apps behind it, so no row is a mystery.
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("\(group.words) \(L10n.t("slov")) · \(group.kind.title)".uppercased())
                                            .font(.fig(11, .semibold))
                                            .tracking(0.6)
                                            .foregroundStyle(.secondary)
                                        Text(Self.appList(group.apps))
                                            .font(.fig(11))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .padding(.leading, 14)
                                    Spacer(minLength: 0)
                                    Image(systemName: open ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(height: 32)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                overview.expanded = open ? nil : group.kind
                            }
                        }
                        if open {
                            breakdown(group.kind, apps: group.apps)
                                .padding(.leading, 36)
                        }
                        }
                    }
                }
                }
                .scrollIndicators(.automatic)
            }
        }
    }

    // MARK: - Bottom cards

    /// Share of dictated words per app: percentage inside the bar, count on the right.
    private var usageCard: some View {
        let apps = usage.topApps(limit: 6)
        let total = max(apps.reduce(0) { $0 + $1.words }, 1)
        return card {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.t("Kde diktuješ"))
                    .font(.fig(24, .semibold))
                Spacer()
                caption("\(L10n.t("Celkem aplikací")) | \(usage.appWords.count)")
            }
            if apps.isEmpty {
                Text(L10n.t("Zatím žádná data."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 12) {
                    ForEach(Array(apps.enumerated()), id: \.offset) { index, app in
                        let share = Double(app.words) / Double(total)
                        HStack(spacing: 14) {
                            GeometryReader { geo in
                                HStack(spacing: 0) {
                                    Text("\(Int((share * 100).rounded())) %")
                                        .font(.fig(12, .semibold))
                                        .foregroundStyle(index < 2 ? Color.white : Theme.accentDeep)
                                        .frame(width: max(44, geo.size.width * share), height: 28)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(barFill(index))
                                        )
                                    Spacer(minLength: 0)
                                }
                            }
                            .frame(height: 28)
                            Text("\(app.name.uppercased()) · \(app.words)")
                                .font(.fig(11, .semibold))
                                .tracking(0.6)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// Bar colour by rank: darkest Emerald for the top row, lighter tints for the rest.
    private func barFill(_ index: Int) -> Color { OverviewKit.barFill(index) }

    /// Streak: current run as the title, longest run on the right, month row and twelve-week grid.
    private var streakCard: some View {
        card {
            cardHeader("\(usage.currentStreak) \(L10n.t("dní v řadě"))",
                       caption: "\(L10n.t("Nejdelší série")) | \(usage.longestStreak) \(L10n.t("dní"))")
            calendarBlock
            OverviewKit.legend
        }
    }

    /// The twelve-week grid, each day shaded by dictations plus meeting minutes.
    private var calendarBlock: some View {
        let today = calendar.startOfDay(for: Date())
        let weekday = (calendar.component(.weekday, from: today) + 5) % 7 // 0 = Monday
        let days = usage.lastDays(weeks * 7 + weekday + 1)
        let byKey = Dictionary(uniqueKeysWithValues: days.map { ($0.key, $0) })
        return HeatCalendar(
            weeks: weeks,
            score: { key in byKey[key].map(score) ?? 0 },
            help: { key in
                let day = byKey[key] ?? UsageStore.Day(key: key)
                return "\(key): \(day.words) \(L10n.t("slov")), \(day.dictations) \(L10n.t("diktování"))"
            }
        )
    }

    // MARK: - Building blocks

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        OverviewKit.card(content: content)
    }

    private func bigNumber(_ value: String, caption text: String) -> some View {
        OverviewKit.bigNumber(value, caption: text)
    }

    private func caption(_ text: String) -> some View { OverviewKit.caption(text) }

    private func cardHeader(_ title: String, caption text: String) -> some View {
        OverviewKit.cardHeader(title, caption: text)
    }

    private func row(_ text: String, icon: String) -> some View { OverviewKit.row(text, icon: icon) }

    private var weekWords: Int {
        usage.lastDays(7).reduce(0) { $0 + $1.words }
    }

    /// Activity score for one day: dictations plus meeting minutes.
    private func score(_ day: UsageStore.Day) -> Int {
        day.dictations + day.meetingSeconds / 60
    }

    /// A hundred greens plus a neutral grey for empty days: practically a smooth scale, each day its own shade
    /// (five, eight and sixteen were too coarse, 2026-11-25). Solid colours from deep to bright, not one green at
    /// several opacities: on the dark background those looked the same.
    /// Each shade is a point on a path through these stops, so neighbouring shades differ by about as much.
    static let heatShades: [Color] = {
        let dark: [(CGFloat, CGFloat, CGFloat)] = [(0.12, 0.24, 0.19), (0.18, 0.50, 0.34), (0.35, 0.84, 0.57), (0.80, 1.00, 0.88)]
        let light: [(CGFloat, CGFloat, CGFloat)] = [(0.84, 0.95, 0.88), (0.45, 0.80, 0.60), (0.13, 0.48, 0.33), (0.04, 0.18, 0.14)]
        let count = 100
        func point(_ stops: [(CGFloat, CGFloat, CGFloat)], _ t: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
            let position = t * CGFloat(stops.count - 1)
            let index = min(Int(position), stops.count - 2)
            let f = position - CGFloat(index)
            let a = stops[index], b = stops[index + 1]
            return (a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f)
        }
        return (0..<count).map { step in
            let t = CGFloat(step) / CGFloat(count - 1)
            return Theme.dynamic(light: point(light, t), dark: point(dark, t))
        }
    }()

    /// Five levels for the legend: the first, the last and three evenly between.
    static let legendLevels: [Int] = (0..<5).map { Int((Double($0) * Double(heatShades.count - 1) / 4).rounded()) + 1 }
}

// MARK: - Shared Overview parts

/// The Overview panel: title, share button, the three tabs and the scrolling page under them.
/// Separate from InsightsView so a tab can be drawn on its own (the render harness draws the meetings tab
/// with sample data, without building the app model).
struct OverviewPage<Content: View>: View {
    @Binding var tab: String
    let share: () -> Void
    let content: Content

    init(tab: Binding<String>, share: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        _tab = tab
        self.share = share
        self.content = content()
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.bottom, 28)
                content
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollIndicators(.automatic)
        .defaultScrollAnchor(.top) // open at the title, not in the middle of the page
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(InsightsView.panel)
                .shadow(color: .black.opacity(0.05), radius: 10, y: 2)
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.vertical, 12)
        .padding(.trailing, 12)
        .padding(.leading, 4)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top) {
                Text(L10n.t("Přehled"))
                    .font(.fig(30, .semibold))
                Spacer()
                Button(action: share) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Theme.accentDeep)
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color.primary.opacity(0.05)))
                        .overlay(Circle().stroke(Color.primary.opacity(0.08), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(L10n.t("Sdílet: tvůj rok v číslech (Story)"))
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 30) {
                    tabButton("usage", L10n.t("Využití"))
                    tabButton("voice", L10n.t("Tvůj hlas"))
                    tabButton("meetings", L10n.t("Schůzky"))
                }
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            }
        }
    }

    private func tabButton(_ id: String, _ title: String) -> some View {
        let selected = tab == id
        return Button {
            tab = id
        } label: {
            VStack(spacing: 10) {
                Text(title)
                    .font(.fig(15, selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                Rectangle()
                    .fill(selected ? Theme.accentDeep : Color.clear)
                    .frame(height: 2)
            }
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Card, number, caption, bar and heat-shade building blocks of the Overview, shared by all its tabs, so
/// the meetings tab looks exactly like usage and voice.
enum OverviewKit {
    /// Flow-style card on the light panel: a faint warm fill and a hairline border, no glass.
    static func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.028)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.07), lineWidth: 1))
    }

    static func bigNumber(_ value: String, caption text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value)
                .font(.fig(42, .semibold))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            caption(text)
        }
    }

    /// Small upper-case label, as in Flow's stat captions.
    static func caption(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.fig(11, .semibold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    /// Card title with its caption on the right, or under it when the card is narrow.
    static func cardHeader(_ title: String, caption text: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.fig(24, .semibold))
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 12)
                caption(text).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.fig(22, .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                caption(text)
            }
        }
    }

    static func row(_ text: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(text)
                .font(.fig(14))
        }
    }

    /// Grey pill with an arrow, as the "za 7 dní" badge.
    static func badge(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.fig(13, .semibold))
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }

    /// Bar colour by rank: darkest Emerald for the top row, lighter tints for the rest.
    static func barFill(_ index: Int) -> Color {
        switch index {
        case 0: return Theme.accentDeep
        case 1: return Theme.accentDeep.opacity(0.72)
        case 2: return Theme.accentDeep.opacity(0.45)
        case 3: return Theme.accentDeep.opacity(0.32)
        default: return Theme.accentDeep.opacity(0.22)
        }
    }

    static func tint(_ level: Int) -> Color {
        level <= 0 ? Color.secondary.opacity(0.16) : InsightsView.heatShades[min(level, InsightsView.heatShades.count) - 1]
    }

    /// Level 1...100 from the score relative to the busiest day shown, so the scale uses the whole range.
    /// Square root: most days are far below the busiest one, and a linear scale put them all in the first shade.
    static func level(_ value: Int, peak: Int) -> Int {
        guard value > 0, peak > 0 else { return 0 }
        let ratio = (Double(value) / Double(peak)).squareRoot()
        let count = InsightsView.heatShades.count
        return min(count, max(1, Int((ratio * Double(count)).rounded(.up))))
    }

    static var legend: some View {
        HStack(spacing: 6) {
            Spacer()
            Text(L10n.t("Méně"))
                .font(.fig(11))
                .foregroundStyle(.secondary)
            // The days use all hundred shades; the legend shows five of them, evenly spaced, plus the empty grey.
            ForEach([0] + InsightsView.legendLevels, id: \.self) { level in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(tint(level))
                    .frame(width: 12, height: 12)
            }
            Text(L10n.t("Více"))
                .font(.fig(11))
                .foregroundStyle(.secondary)
        }
    }
}

/// Month names, the weekday column and the week grid share one geometry, so month labels always sit over their
/// columns. Cells fit the card both ways; today gets an outline. Each day is shaded by its score relative to the
/// busiest day shown. Used by the usage streak and by the meeting days.
struct HeatCalendar: View {
    let weeks: Int
    /// Score of a day by its key (yyyy-MM-dd); zero leaves the cell grey.
    let score: (String) -> Int
    /// Tooltip of a day by its key.
    let help: (String) -> String
    var now = Date()

    private var calendar: Calendar { Calendar.current }

    /// First day of the grid: Monday, `weeks - 1` weeks before the current week.
    private var gridStart: Date { Self.gridStart(now: now, weeks: weeks, calendar: calendar) }

    /// The grid's first day on its own, so a card can count exactly the days the grid shows.
    static func gridStart(now: Date, weeks: Int, calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        let weekday = (calendar.component(.weekday, from: today) + 5) % 7 // 0 = Monday
        let lastMonday = calendar.date(byAdding: .day, value: -weekday, to: today) ?? today
        return calendar.date(byAdding: .day, value: -7 * (weeks - 1), to: lastMonday) ?? lastMonday
    }

    /// Grid column where each month starts, with its short name.
    private var monthColumns: [(column: Int, name: String)] {
        let start = gridStart
        let locale = Locale(identifier: L10n.language == "en" ? "en_US" : "cs_CZ")
        var result: [(column: Int, name: String)] = []
        var lastMonth = -1
        for week in 0..<weeks {
            guard let date = calendar.date(byAdding: .day, value: week * 7, to: start) else { continue }
            let month = calendar.component(.month, from: date)
            if month != lastMonth {
                result.append((column: week, name: date.formatted(.dateTime.month(.abbreviated).locale(locale))))
                lastMonth = month
            }
        }
        return result
    }

    var body: some View {
        let today = calendar.startOfDay(for: now)
        let start = gridStart
        let labels = [L10n.t("Po"), L10n.t("Út"), L10n.t("St"), L10n.t("Čt"), L10n.t("Pá"), L10n.t("So"), L10n.t("Ne")]
        let markers = monthColumns
        let dates: [Date] = (0..<(weeks * 7)).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
        let peak = dates.filter { $0 <= today }.map { score(Self.keyFormatter.string(from: $0)) }.max() ?? 0

        return GeometryReader { geo in
            let gap: CGFloat = 4
            let labelWidth: CGFloat = 30
            let monthHeight: CGFloat = 18
            let byWidth = (geo.size.width - labelWidth - gap * CGFloat(weeks)) / CGFloat(weeks)
            let byHeight = (geo.size.height - monthHeight - gap * 7) / 7
            let cell = max(6, min(byWidth, byHeight))
            let pitch = cell + gap

            VStack(alignment: .leading, spacing: gap) {
                ZStack(alignment: .topLeading) {
                    ForEach(Array(markers.enumerated()), id: \.offset) { _, marker in
                        Text(marker.name)
                            .font(.fig(12))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .offset(x: labelWidth + gap + CGFloat(marker.column) * pitch)
                    }
                }
                .frame(height: monthHeight, alignment: .topLeading)

                HStack(alignment: .top, spacing: gap) {
                    VStack(alignment: .leading, spacing: gap) {
                        ForEach(labels, id: \.self) { label in
                            Text(label)
                                .font(.fig(11))
                                .foregroundStyle(.secondary)
                                .frame(width: labelWidth, height: cell, alignment: .leading)
                        }
                    }
                    ForEach(0..<weeks, id: \.self) { week in
                        VStack(spacing: gap) {
                            ForEach(0..<7, id: \.self) { row in
                                let date = calendar.date(byAdding: .day, value: week * 7 + row, to: start) ?? start
                                let key = Self.keyFormatter.string(from: date)
                                let isToday = calendar.isDate(date, inSameDayAs: today)
                                RoundedRectangle(cornerRadius: max(2, cell * 0.25), style: .continuous)
                                    .fill(date > today ? Color.clear : OverviewKit.tint(OverviewKit.level(score(key), peak: peak)))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: max(2, cell * 0.25), style: .continuous)
                                            .stroke(Theme.accentDeep, lineWidth: isToday ? 1.5 : 0)
                                    )
                                    .frame(width: cell, height: cell)
                                    .help(help(key))
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minHeight: 170)
    }

    /// Day keys as MeetingStats writes them: Gregorian whatever calendar the Mac is set to.
    static let keyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

/// Upper half of a circle inscribed in the rect's width, from the left end (180°) over the top.
/// `fraction` 0...1 sweeps that half. The arc centre sits on the rect's bottom edge.
struct GaugeArc: Shape {
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.maxY)
        let radius = rect.width / 2
        let end = 180 + 180 * min(max(fraction, 0), 1)
        path.addArc(center: center, radius: radius, startAngle: .degrees(180), endAngle: .degrees(end), clockwise: false)
        return path
    }
}

/// Recognition confidence per day as a small line chart. Days without dictation leave a gap.
struct ConfidenceSpark: View {
    let values: [Double?]
    /// Chart range in percent: below 60 is shown as 60, above 100 as 100.
    private let low = 60.0
    private let high = 100.0

    var body: some View {
        GeometryReader { geo in
            let count = max(values.count - 1, 1)
            let points: [CGPoint] = values.enumerated().compactMap { index, value in
                guard let value else { return nil }
                let x = geo.size.width * CGFloat(index) / CGFloat(count)
                let scaled = (min(max(value, low), high) - low) / (high - low)
                return CGPoint(x: x, y: geo.size.height * (1 - CGFloat(scaled)))
            }
            if points.count >= 2 {
                Path { path in
                    path.move(to: points[0])
                    for point in points.dropFirst() { path.addLine(to: point) }
                }
                .stroke(Theme.accentDeep, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                Circle()
                    .fill(Theme.accentDeep)
                    .frame(width: 4, height: 4)
                    .position(point)
            }
            if points.isEmpty {
                Text(L10n.t("Zatím málo diktování"))
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Which usage row is open on the Overview. A shared object, as this toolchain cannot expand @State.
@MainActor
final class OverviewState: ObservableObject {
    static let shared = OverviewState()
    @Published var expanded: InsightsView.AppKind?
}
