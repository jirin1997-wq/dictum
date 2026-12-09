import AppKit
import SwiftUI

// MARK: - Theme

/// Neutral graphite surfaces with a mint accent. No blue.
enum Theme {
    /// Fills and glows: soft mint on light, brighter mint on dark.
    /// Accent green #78FAAE: fills and glows.
    static let accent = dynamic(light: (0.471, 0.980, 0.682), dark: (0.471, 0.980, 0.682))
    /// Dark green #0E3A2F: text, buttons, selection on light. Electric Green on dark, for readability.
    static let accentDeep = dynamic(light: (0.055, 0.227, 0.184), dark: (0.471, 0.980, 0.682))

    /// One base tone shared by the sidebar and the detail columns. Dark mode is a little darker than the
    /// system window colour; light mode keeps the system colour.
    static let canvas = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
        return isDark ? NSColor(red: 0.14, green: 0.14, blue: 0.15, alpha: 1) : NSColor.windowBackgroundColor
    })

    /// Colour that follows the system light / dark appearance.
    static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
            let c = isDark ? dark : light
            return NSColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    static let red = Color(red: 1.0, green: 0.33, blue: 0.40)
    /// A recording in progress: its counter and level bars. Readable green on light, Electric Green on dark.
    static let live = dynamic(light: (0.086, 0.560, 0.318), dark: (0.471, 0.980, 0.682))

    // Old names kept as aliases so every view picks up the new palette.
    static let cyan = accent
    static let indigo = accentDeep

    static var gradient: LinearGradient {
        LinearGradient(colors: [accent, accentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension Font {
    /// App typeface: Geist for headings and numbers (20 pt and up), Inter for text. Both are bundled (OFL).
    /// If a font fails to register, SwiftUI falls back to the system font.
    static func fig(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom(size >= 20 ? "Geist" : "Inter", size: size).weight(weight)
    }
}

/// Translucent card with a hairline border, used across the app.
struct GlassCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(cornerRadius: 20)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(.white.opacity(0.07), lineWidth: 1)
            )
    }
}

extension View {
    /// Liquid Glass on macOS 26+, translucent material on older systems.
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

// MARK: - Root

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model)
        } detail: {
            // Guard against the blank window: a page that asks for more height than the window
            // (content taller than the window, or a view with infinite ideal height such as TextEditor)
            // used to push the whole split view off screen. The page gets exactly the size it is shown in.
            GeometryReader { geo in
                page
                    .frame(width: geo.size.width, height: geo.size.height)
            }
            .background(backdrop)
            .safeAreaInset(edge: .top) { errorBanner }
        }
        .navigationSplitViewStyle(.balanced)
        .tint(Theme.accentDeep) // selection highlight and controls use the palette, not system blue
        .sheet(isPresented: $model.showFeedback) {
            FeedbackSheet(cancel: { model.showFeedback = false }) { kind, message, name, includeDiagnostics, shownDiagnostics in
                model.submitFeedback(kind: kind, message: message, name: name, includeDiagnostics: includeDiagnostics,
                                     shownDiagnostics: shownDiagnostics)
            }
        }
    }

    @ViewBuilder
    private var page: some View {
            Group {
                switch model.section ?? .meetings {
                case .dictation: DictationView(model: model)
                case .meetings: MeetingsView(model: model)
                // Behind the experimental switch; a remembered "Videa" with the switch off shows the meetings.
                case .videos:
                    if model.videosEnabled {
                        VideosView(library: model.videoLibrary)
                    } else {
                        MeetingsView(model: model)
                    }
                case .insights: InsightsView(usage: model.usage, model: model)
                case .story: StoryView(usage: model.usage)
                case .settings: PreferencesView(model: model)
                case .dictionary: FeaturePage(title: L10n.t("Slovník"), scrolls: false) {
                    Form { DictionarySettings(model: model) }
                        .formStyle(.grouped)
                        .scrollContentBackground(.hidden)
                }
                case .snippets: SnippetsView()
                case .style: StyleView()
                case .transforms: TransformsView(model: model)
                case .scratchpad: ScratchpadView()
                case .help: HelpView(model: model)
                }
            }
    }

    /// Neutral graphite base with a faint mint glow, no blue.
    private var backdrop: some View {
        ZStack {
            // Shared canvas tone, same as the sidebar: follows light / dark mode, so text stays readable in both.
            Theme.canvas
            Circle()
                .fill(Theme.accent.opacity(0.08))
                .frame(width: 520, height: 520)
                .blur(radius: 140)
                .offset(x: -260, y: 280)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var errorBanner: some View {
        if let error = model.lastError {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.fig(13))
                    .lineLimit(2)
                Spacer()
                Button(L10n.t("Zavřít")) { model.lastError = nil }
                    .buttonStyle(.borderless)
                    .font(.fig(13, .medium))
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Theme.accentDeep)
                Text("Dictum")
                    .font(.fig(22, .bold))
                Spacer(minLength: 0)
                Button {
                    AppTheme.toggle()
                } label: {
                    Image(systemName: "moon")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.t("Světlý / tmavý vzhled"))
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 16)
            // The list scrolls: with the new pages it is taller than a small window, and a sidebar taller
            // than the window would push the whole split view off screen (blank window).
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(AppSection.mainRows(videosEnabled: model.videosEnabled)) { section in
                        sidebarRow(section)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.canvas.ignoresSafeArea())
        .navigationTitle("Dictum")
        .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
        // As in Flow: the setup checklist sits low in the sidebar (gone once everything is done),
        // Settings is the last row.
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                SetupChecklistCard(model: model, compact: true)
                    .padding(.bottom, 8)
                sidebarRow(.settings)
                sidebarRow(.help)
                feedbackLabel
                versionLabel
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    /// Small text row above the version, same weight as the version: present, but not a main section.
    private var feedbackLabel: some View {
        Button {
            model.showFeedback = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left")
                    .font(.system(size: 11, weight: .medium))
                // Short, so it stays one line in the narrowest sidebar; the full wording is in the tooltip.
                Text(L10n.t("Zpětná vazba"))
                    .lineLimit(1)
            }
            .font(.fig(12))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("Nahlásit chybu nebo poslat nápad"))
    }

    /// The installed version under the last row ("Verze 0.1"), with a note when a newer one is out. A click opens
    /// Settings → Obecné, where the updates are.
    private var versionLabel: some View {
        Button {
            UserDefaults.standard.set(PreferencesView.Category.general.rawValue, forKey: "preferencesCategory")
            model.section = .settings
        } label: {
            HStack(spacing: 6) {
                Text(L10n.f("Verze %@", UpdateChecker.currentVersion))
                    .foregroundStyle(.secondary)
                if let release = updates.available {
                    Text(L10n.f("nová %@", release.version))
                        .font(.fig(11, .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Theme.accent))
                }
            }
            .font(.fig(12))
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("Verze aplikace a aktualizace"))
    }

    /// Custom row, so the selection uses the app palette instead of the system accent colour.
    private func sidebarRow(_ section: AppSection) -> some View {
        let selected = model.section == section
        return Button {
            model.section = section
        } label: {
            HStack(spacing: 12) {
                Image(systemName: section.icon)
                    .font(.system(size: 16, weight: .regular))
                    .frame(width: 22)
                    .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                Text(L10n.t(section.title))
                    .font(.fig(15, selected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                // Neutral warm pill for the selected row, like the Flow sidebar.
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SetupCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let permissions = model.permissions
        let calendarOK = model.systemCalendarAllowed || model.outlookConnected
        let done = permissions.filter(\.granted).count + (model.modelReady ? 1 : 0) + (calendarOK ? 1 : 0)
        let total = permissions.count + 2

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("Stav"))
                    .font(.fig(15, .semibold))
                Spacer()
                Text("\(done)/\(total)")
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: Double(done), total: Double(total))
                .tint(Theme.accent)

            statusRow(model.modelReady ? L10n.t("Model připraven") : modelLabel, ok: model.modelReady)
            statusRow(L10n.t("Kalendář (Outlook / Google)"), ok: calendarOK, action: L10n.t("Připojit")) {
                UserDefaults.standard.set(PreferencesView.Category.connections.rawValue, forKey: "preferencesCategory")
                model.section = .settings
            }
            ForEach(permissions) { permission in
                statusRow(L10n.t(permission.title), ok: permission.granted, action: L10n.t("Povolit")) {
                    model.grantPermission(id: permission.id)
                }
            }

            if !model.modelReady && model.lastError != nil {
                Button(L10n.t("Zkusit znovu")) { model.loadModel() }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                    .tint(Theme.accentDeep)
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var modelLabel: String {
        model.modelProgress > 0 && model.modelProgress < 1
            ? L10n.f("Stahuji model %d %%", Int(model.modelProgress * 100))
            : L10n.t("Model (offline)")
    }

    /// One status line. The narrow sidebar shows the short name ("Text insertion"), on up to two lines;
    /// the full name ("Text insertion (Accessibility)") is the tooltip. A missing item is itself the button:
    /// accent colour and a chevron, so no separate button has to squeeze into the card.
    @ViewBuilder
    private func statusRow(_ title: String, ok: Bool, action: String? = nil, perform: (() -> Void)? = nil) -> some View {
        let short = title.components(separatedBy: " (").first ?? title
        let actionable = !ok && perform != nil
        let row = HStack(alignment: .top, spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ok ? Color.green : (actionable ? Theme.accentDeep : Color.secondary))
            Text(short)
                .font(.fig(12, actionable ? .semibold : .regular))
                .foregroundStyle(actionable ? Theme.accentDeep : Color.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 2)
            if actionable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.accentDeep)
                    .padding(.top, 2)
            }
        }
        .contentShape(Rectangle())
        if actionable, let perform {
            Button(action: perform) { row }
                .buttonStyle(.plain)
                .help(action.map { "\($0): \(title)" } ?? title)
        } else {
            row.help(title)
        }
    }
}

// MARK: - Dictation

struct DictationView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L10n.t("Diktování"))
                .font(.fig(34, .bold))

            HStack(alignment: .top, spacing: 16) {
                heroCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 16) {
                    statsCard
                    voiceCard
                }
                .frame(width: 270)
            }
            .frame(maxHeight: .infinity)

            historyCard
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Hero

    /// The dictation key as set in Settings → Obecné (it was always drawn as ⌥ Space, 2026-12-02): the hold-to-talk key,
    /// else the hands-free one ("2×" for a double tap).
    static func dictationShortcut(_ bindings: [ShortcutBinding] = ShortcutStore.load()) -> (hint: String, caps: [String]) {
        if let hold = bindings.first(where: { $0.action == .pushToTalk }) {
            return (L10n.t("Podrž klávesu a mluv"), [hold.key.label])
        }
        if let free = bindings.first(where: { $0.action == .handsFree }) {
            return (free.doubleTap ? L10n.t("Dvakrát stiskni a mluv") : L10n.t("Stiskni a mluv"),
                    (free.doubleTap ? ["2×"] : []) + [free.key.label])
        }
        return (L10n.t("Nastav klávesu pro diktování v Nastavení"), [])
    }

    private var heroCard: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 0)
            orb
            Waveform(active: model.isDictating, height: 40)
            let shortcut = Self.dictationShortcut()
            Text(model.isDictating ? L10n.t("Poslouchám…") : shortcut.hint)
                .font(.fig(20, .semibold))
                .contentTransition(.opacity)
            HStack(spacing: 8) {
                ForEach(shortcut.caps, id: \.self) { KeyCap(label: $0) }
            }
            Text(L10n.t("Text se vloží do aktivní aplikace. Běží offline, jazyk se pozná sám (CZ, EN, DE)."))
                .font(.fig(13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassCard(cornerRadius: 22)
    }

    private var orb: some View {
        ZStack {
            Circle()
                .fill(Theme.gradient)
                .frame(width: 120, height: 120)
                .blur(radius: 28)
                .opacity(model.isDictating ? 0.8 : 0.3)
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().stroke(.white.opacity(0.16), lineWidth: 1))
                .frame(width: 92, height: 92)
            Image(systemName: model.isDictating ? "waveform" : "mic.fill")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(Theme.gradient)
        }
        .scaleEffect(model.isDictating ? 1.06 : 1)
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: model.isDictating)
    }

    // MARK: - Side column

    /// Three headline numbers, each with its unit on the same baseline.
    private var statsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            statRow(value: "\(model.usage.totalWords)", unit: L10n.t("slov celkem"))
            Divider().opacity(0.5)
            statRow(value: model.usage.wordsPerMinute.map { "\($0)" } ?? "–", unit: "wpm")
            Divider().opacity(0.5)
            statRow(value: "\(model.usage.currentStreak)", unit: L10n.t("dní v řadě"))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 18)
    }

    private func statRow(value: String, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(value)
                .font(.fig(30, .semibold))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(unit)
                .font(.fig(14))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    /// Voice profile progress: seconds learned from your meetings, out of the profile maximum.
    private var voiceCard: some View {
        let seconds = model.voiceProfile?.seconds ?? 0
        // Full once the averaging window is filled; the profile keeps learning after that.
        let fraction = min(seconds / VoiceProfile.windowSeconds, 1)
        return VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("Profil hlasu"))
                .font(.fig(17, .semibold))
            Text(model.hasVoiceProfile
                 ? L10n.t("Zlepšuje se po každé schůzce.")
                 : L10n.t("Nahraj 30 s svého hlasu v Nastavení → Mluvčí."))
                .font(.fig(13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule()
                        .fill(Theme.accentDeep)
                        .frame(width: max(6, geo.size.width * fraction))
                }
            }
            .frame(height: 6)
            Text(model.voiceProfileStatus)
                .font(.fig(12, .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 18)
    }

    // MARK: - History

    /// Recent dictations as a list. Tap a row to edit it and save corrections; copy icon copies it.
    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("Poslední diktování"))
                    .font(.fig(15, .semibold))
                Spacer()
                if model.lastDictation != model.shownDictation {
                    Button(L10n.t("Uložit opravu")) { model.learnFromEdit() }
                        .buttonStyle(PaletteButtonStyle(prominent: true))
                }
            }
            if !model.lastDictation.isEmpty {
                TextField("", text: $model.lastDictation)
                    .textFieldStyle(.roundedBorder)
                    .font(.fig(14))
            }
            if model.history.isEmpty {
                Text(L10n.t("Zatím nic."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        // Recognizer noise ("ČNK, OK, ČNK…") from older versions is not shown.
                        ForEach(model.history.filter { !RuleSummarizer.isLooping($0.text) }.prefix(80)) { entry in
                            historyRow(entry)
                        }
                    }
                }
                .frame(maxHeight: 150)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 18)
    }

    private func historyRow(_ entry: DictationEntry) -> some View {
        HStack(spacing: 12) {
            Text(entry.date, format: .dateTime.hour().minute())
                .font(.fig(12, .medium))
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            Text(entry.text)
                .font(.fig(13))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { model.loadDictation(entry) }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.text, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.06)))
    }
}

/// Animated bars, idle when not dictating.
struct Waveform: View {
    let active: Bool
    var height: CGFloat = 56
    var bars: Int = 30
    var color: Color = Theme.accent
    /// Space between bars. nil = default for the bar count.
    var spacing: CGFloat? = nil
    /// Redraws per second while active. Views shown for a whole recording use fewer: every frame costs main-thread time.
    var fps: Double = 30

    var body: some View {
        // Paused while idle: a 30 fps timeline that redraws a static bar row wastes energy.
        TimelineView(.animation(minimumInterval: 1.0 / fps, paused: !active)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                let gap: CGFloat = spacing ?? (bars > 20 ? 4 : 3)
                let barWidth = (size.width - gap * CGFloat(bars - 1)) / CGFloat(bars)
                for i in 0..<bars {
                    let phase = Double(i) * 0.45
                    let level = active
                        ? 0.3 + 0.7 * abs(sin(t * 4.0 + phase) * cos(t * 1.7 + phase * 0.5))
                        : 0.08
                    let barHeight = max(4, size.height * CGFloat(level))
                    let rect = CGRect(
                        x: CGFloat(i) * (barWidth + gap),
                        y: (size.height - barHeight) / 2,
                        width: barWidth,
                        height: barHeight
                    )
                    ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color.opacity(active ? 0.95 : 0.35)))
                }
            }
        }
        .frame(height: height)
    }
}

struct KeyCap: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.fig(20, .medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.white.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.14)))
            )
    }
}

// MARK: - Record button (shared)

struct RecordButton: View {
    @ObservedObject var model: AppModel
    var compact = false

    private var title: String {
        if model.isMeetingRecording { return L10n.t("Ukončit") }
        if model.isFinalizing { return L10n.t("Zpracovávám…") }
        return L10n.t("Spustit schůzku")
    }

    var body: some View {
        Button {
            model.toggleMeeting()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: model.isMeetingRecording ? "stop.fill" : "record.circle")
                    .symbolEffect(.pulse, isActive: model.isMeetingRecording)
                Text(title)
            }
            .font(compact ? .fig(13, .semibold) : .fig(14, .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 18 : 28)
            .padding(.vertical, compact ? 9 : 15)
            .background(
                Capsule().fill(model.isMeetingRecording ? AnyShapeStyle(Theme.red) : AnyShapeStyle(Theme.accentDeep))
            )
            .shadow(color: (model.isMeetingRecording ? Theme.red : Theme.accentDeep).opacity(0.35), radius: 12, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(model.isFinalizing)
    }
}

// MARK: - Meetings (Notetaker)

struct MeetingGroup {
    let title: String
    var items: [AppModel.MeetingFile]
}

struct TranscriptBubble: View {
    let entry: AppModel.TranscriptEntry
    /// First line of a run of the same speaker: shows the name and time. Later lines of the run only show the bubble.
    var showHeader: Bool = true
    /// Set by the meeting view; nil where a transcript is read-only.
    var onEdit: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    /// Set by the meeting view. Nil where a transcript is read-only: no pencil, no inline editor.
    var onInlineSave: ((String) -> Void)? = nil
    @ObservedObject private var inline = InlineLineEditState.shared
    /// Set by the meeting view: a click on the speaker's name turns it into a text field, Enter renames the speaker.
    var onRenameSpeaker: ((String) -> Void)? = nil
    /// People offered under the open name field (only for the line being renamed; empty otherwise) and what a pick
    /// does: merge with a speaker of this meeting, or take the name of a participant or a saved voice.
    var nameSuggestions: [SpeakerSuggestion] = []
    var onPickSpeaker: ((SpeakerSuggestion) -> Void)? = nil
    /// Speakers of the meeting for "Patří mluvčímu" in the context menu, and what moving this one line does
    /// (nil: a new speaker).
    var moveTargets: [String] = []
    var onMoveLine: ((String?) -> Void)? = nil
    /// Set by the meeting view: cuts the line where someone else spoke inside it. The marked range (UTF-16, in the
    /// line's text) goes to the speaker given (nil: a new one), the text around it stays (see `LineSplit`).
    var onSplitLine: ((NSRange, String?) -> Void)? = nil
    @ObservedObject private var nameDrafts = SpeakerNameDrafts.shared
    @ObservedObject private var selection = BubbleSelection.shared
    private var nameKey: String { "line:\(entry.index)" }

    private var isMe: Bool { entry.speaker == "Já" }

    /// Speakers this line or a part of it can be given to.
    private var otherSpeakers: [String] { moveTargets.filter { $0 != entry.speaker } }

    /// "Rozdělit" for a marked range, or for the caret (the rest of the line): its title and the range to split off.
    private func splitOffer(_ range: NSRange) -> (title: String, range: NSRange)? {
        guard onSplitLine != nil, let offer = LineSplit.offer(range, in: entry.text) else { return nil }
        return (offer.isSelection ? L10n.t("Rozdělit: výběr patří mluvčímu") : L10n.t("Rozdělit zde: zbytek patří mluvčímu"),
                offer.range)
    }

    /// The context menu of a right click on the text itself (an AppKit menu: the text view shows it, not SwiftUI).
    /// The same items as `.contextMenu` below, with the split for the marked text or the caret first.
    func textMenu(_ range: NSRange) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        func submenu(_ title: String, _ pick: @escaping (String?) -> Void) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            for name in otherSpeakers { menu.addItem(ActionMenuItem(name) { pick(name) }) }
            if !otherSpeakers.isEmpty { menu.addItem(.separator()) }
            menu.addItem(ActionMenuItem(L10n.t("Nový mluvčí…")) { pick(nil) })
            item.submenu = menu
            return item
        }
        if let onSplitLine, let offer = splitOffer(range) {
            items += [submenu(offer.title) { onSplitLine(offer.range, $0) }, .separator()]
        }
        if let onEdit { items.append(ActionMenuItem(L10n.t("Upravit text…"), handler: onEdit)) }
        if !isMe {
            let label = entry.speaker
            items.append(ActionMenuItem(L10n.t("Pojmenovat mluvčího…")) { SpeakerDialogState.shared.ask(label: label) })
        }
        if let onMoveLine { items.append(submenu(L10n.t("Patří mluvčímu"), onMoveLine)) }
        if let onDelete { items += [.separator(), ActionMenuItem(L10n.t("Smazat repliku"), handler: onDelete)] }
        while items.last?.isSeparatorItem == true { items.removeLast() }
        return items
    }

    private func commitInlineEdit() {
        onInlineSave?(inline.text)
        inline.index = nil
    }

    /// Own colour per speaker, the same on every launch (a plain hash of the name), or the one chosen in the speaker's
    /// menu (Barva). "Já" is always the green accent, so the palette has no green: a green remote speaker looked
    /// like the user (2026-12-02).
    static let palette: [(name: String, color: Color)] = [
        ("Modrá", Color(red: 0.25, green: 0.52, blue: 0.90)),
        ("Oranžová", Color(red: 0.92, green: 0.55, blue: 0.22)),
        ("Fialová", Color(red: 0.62, green: 0.42, blue: 0.88)),
        ("Růžová", Color(red: 0.90, green: 0.36, blue: 0.60)),
        ("Zlatá", Color(red: 0.82, green: 0.64, blue: 0.14)),
        ("Azurová", Color(red: 0.16, green: 0.66, blue: 0.86)),
        ("Červená", Color(red: 0.88, green: 0.34, blue: 0.32)),
        ("Hnědá", Color(red: 0.66, green: 0.47, blue: 0.32))
    ]

    static func color(for speaker: String) -> Color {
        if speaker == "Já" { return Theme.accentDeep }
        return palette[meetingColors[speaker] ?? paletteIndex(for: speaker)].color
    }

    /// Colours of the open meeting: every speaker a different one while the palette lasts (two names with the same
    /// hash looked alike, 2026-12-02). Chosen colours stay; the others take their own colour when it is free, else the
    /// next free one, the speakers with most lines first.
    nonisolated(unsafe) static var meetingColors: [String: Int] = [:]

    static func assignColors(_ speakers: [String]) {
        var lines: [String: Int] = [:]
        for speaker in speakers where speaker != "Já" { lines[speaker, default: 0] += 1 }
        let chosen = (UserDefaults.standard.dictionary(forKey: colorsKey) as? [String: Int]) ?? [:]
        var used = Set(lines.keys.compactMap { chosen[$0] })
        var result: [String: Int] = [:]
        for speaker in lines.keys.sorted(by: { (lines[$0]!, $1) > (lines[$1]!, $0) }) {
            if let index = chosen[speaker], palette.indices.contains(index) { result[speaker] = index; continue }
            var index = paletteIndex(for: speaker)
            if used.contains(index), let free = palette.indices.first(where: { !used.contains($0) }) { index = free }
            used.insert(index)
            result[speaker] = index
        }
        meetingColors = result
    }

    /// The chosen colour (Settings are per name, `speakerColors` in the defaults) or the one from the name's hash.
    static func paletteIndex(for speaker: String) -> Int {
        if let chosen = (UserDefaults.standard.dictionary(forKey: colorsKey) as? [String: Int])?[speaker],
           palette.indices.contains(chosen) { return chosen }
        let hash = speaker.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return abs(hash) % palette.count
    }

    static let colorsKey = "speakerColors"

    /// Remembers a colour for a speaker's name, in every meeting.
    static func setColor(_ index: Int, for speaker: String) {
        var chosen = (UserDefaults.standard.dictionary(forKey: colorsKey) as? [String: Int]) ?? [:]
        chosen[speaker] = index
        UserDefaults.standard.set(chosen, forKey: colorsKey)
        meetingColors[speaker] = index
    }

    private var tint: Color { Self.color(for: entry.speaker) }

    /// The name above this line is open for rewriting (only on the line that shows it).
    private var isEditingName: Bool { showHeader && onRenameSpeaker != nil && nameDrafts.editing == nameKey }

    private func pickSpeaker(_ suggestion: SpeakerSuggestion) {
        guard nameDrafts.editing == nameKey else { return }
        nameDrafts.editing = nil
        onPickSpeaker?(suggestion)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showHeader {
                if isEditingName {
                    // Rewriting the name in place; the people to pick from are listed under the line itself, so
                    // the sentence being attributed stays in view. Enter renames the speaker everywhere (or picks
                    // the marked person), Esc or a click elsewhere leaves it.
                    SpeakerNameEditor(label: entry.speaker, time: entry.time, tint: tint, suggestions: nameSuggestions,
                                      showsList: false, rename: { result in
                        // Already closed by a pick from the list: the field only lost focus.
                        guard nameDrafts.editing == nameKey else { return }
                        nameDrafts.editing = nil
                        let name = (result ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty, name != entry.speaker else { return }
                        onRenameSpeaker?(name)
                    }, pick: pickSpeaker)
                    .padding(.top, 10)
                } else {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(tint)
                            .frame(width: 8, height: 8)
                        Text(entry.speaker)
                            .font(.fig(13, .semibold))
                            .foregroundStyle(tint)
                            // The name above a line is the quickest way to rename that speaker (not "Já", the user).
                            .onTapGesture {
                                guard entry.speaker != "Já" else { return }
                                if onRenameSpeaker != nil {
                                    nameDrafts.editing = nameKey
                                } else {
                                    SpeakerDialogState.shared.ask(label: entry.speaker)
                                }
                            }
                            .onHover { inside in
                                guard entry.speaker != "Já" else { return }
                                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                            }
                            .help(entry.speaker == "Já" ? "" : L10n.f("Pojmenovat %@", entry.speaker))
                        Text(entry.time)
                            .font(.fig(12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 10)
                }
            }
            if onInlineSave != nil, inline.index == entry.index {
                // Editing this line in place. Enter saves, Esc cancels.
                VStack(alignment: .leading, spacing: 8) {
                    TextField("", text: $inline.text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.fig(15))
                        .lineSpacing(3)
                        .lineLimit(1...10)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(tint.opacity(0.18))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(tint.opacity(0.55), lineWidth: 1)
                        )
                        .onSubmit { commitInlineEdit() }
                        .onExitCommand { inline.index = nil }
                    HStack(spacing: 8) {
                        Button(L10n.t("Zrušit")) { inline.index = nil }
                            .buttonStyle(PaletteButtonStyle())
                        Button(L10n.t("Uložit")) { commitInlineEdit() }
                            .buttonStyle(PaletteButtonStyle(prominent: true))
                    }
                }
                .frame(maxWidth: 600, alignment: .leading)
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Group {
                        if onSplitLine != nil {
                            // Selectable like the plain text below, and it tells which part is marked.
                            BubbleText(text: entry.text, index: entry.index, menu: textMenu)
                        } else {
                            Text(entry.text)
                                .font(.fig(15))
                                .lineSpacing(3)
                                .textSelection(.enabled)
                        }
                    }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: 600, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(tint.opacity(0.12))
                        )
                    if let onInlineSave {
                        // Pencil starts the in-place edit. Plain button so it takes its own click.
                        Button {
                            inline.text = entry.text
                            inline.index = entry.index
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 26, height: 26)
                                .background(Circle().fill(Color.primary.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Upravit repliku"))
                    }
                }
            }
            if isEditingName {
                SpeakerSuggestionList(label: entry.speaker, suggestions: nameSuggestions, pick: pickSpeaker)
                    .padding(.leading, 16)
                    .padding(.top, 2)
            }
        }
        .contextMenu {
            // A right click beside the text (its padding, the name): the split for what is marked in this line.
            // Only a real mark: a caret is not drawn in the read-only text, so splitting at one would cut the line
            // where the user cannot see (the caret split stays in the text's own menu, at the click).
            if let onSplitLine, let mark = selection.range(index: entry.index, text: entry.text), mark.length > 0,
               let offer = splitOffer(mark) {
                Menu(offer.title) {
                    if !otherSpeakers.isEmpty {
                        ForEach(otherSpeakers, id: \.self) { name in
                            Button(name) { onSplitLine(offer.range, name) }
                        }
                        Divider()
                    }
                    Button(L10n.t("Nový mluvčí…")) { onSplitLine(offer.range, nil) }
                }
                Divider()
            }
            if let onEdit {
                Button(L10n.t("Upravit text…"), action: onEdit)
            }
            if !isMe {
                Button(L10n.t("Pojmenovat mluvčího…")) { SpeakerDialogState.shared.ask(label: entry.speaker) }
            }
            if let onMoveLine {
                // Only this line goes to another speaker (the recognizer gave one sentence to the wrong person).
                let others = moveTargets.filter { $0 != entry.speaker }
                Menu(L10n.t("Patří mluvčímu")) {
                    // No separator above "Nový mluvčí…" when nobody else speaks in the meeting.
                    if !others.isEmpty {
                        ForEach(others, id: \.self) { name in
                            Button(name) { onMoveLine(name) }
                        }
                        Divider()
                    }
                    Button(L10n.t("Nový mluvčí…")) { onMoveLine(nil) }
                }
            }
            if let onDelete {
                Divider()
                Button(L10n.t("Smazat repliku"), role: .destructive, action: onDelete)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
