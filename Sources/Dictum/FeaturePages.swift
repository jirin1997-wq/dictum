import AppKit
import SwiftUI
import UserNotifications

// MARK: - Page frame

/// Light rounded panel with a title, as on the Overview. `scrolls` is false for content that scrolls
/// itself (a Form); otherwise the page scrolls, so it can never be taller than the window.
struct FeaturePage<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var scrolls = true
    @ViewBuilder var content: Content

    var body: some View {
        Group {
            if scrolls {
                ScrollView(.vertical) {
                    inner.frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .defaultScrollAnchor(.top)
            } else {
                inner.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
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

    private var inner: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.fig(30, .semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.fig(14))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 30)
    }
}

/// Card used on the feature pages: faint fill and hairline border, as on the Overview.
struct PageCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.028)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.07), lineWidth: 1))
    }
}

// MARK: - Snippets

@MainActor
final class SnippetStore: ObservableObject {
    static let shared = SnippetStore()
    @Published var items: [Snippet] = Snippets.all { didSet { Snippets.all = items } }
    @Published var cue = ""
    @Published var text = ""

    func add() {
        let cleanCue = cue.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCue.isEmpty, !cleanText.isEmpty else { return }
        items.removeAll { Snippets.normalized($0.cue) == Snippets.normalized(cleanCue) }
        items.insert(Snippet(cue: cleanCue, text: cleanText), at: 0)
        cue = ""
        text = ""
    }
}

struct SnippetsView: View {
    @ObservedObject private var store = SnippetStore.shared

    var body: some View {
        FeaturePage(title: L10n.t("Snippety"),
                    subtitle: L10n.t("Řekni krátkou frázi a Dictum vloží delší text: podpis, adresu, odkaz na kalendář.")) {
            PageCard {
                Text(L10n.t("Nový snippet"))
                    .font(.fig(15, .semibold))
                TextField(L10n.t("Když řeknu… (např. můj podpis)"), text: $store.cue)
                    .textFieldStyle(.roundedBorder)
                TextField(L10n.t("…vlož tento text"), text: $store.text, axis: .vertical)
                    .lineLimit(3...8)
                    .textFieldStyle(.roundedBorder)
                Button(L10n.t("Přidat")) { store.add() }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                    .disabled(store.cue.trimmingCharacters(in: .whitespaces).isEmpty
                              || store.text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if store.items.isEmpty {
                Text(L10n.t("Zatím žádné snippety."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
            }
            ForEach(store.items) { snippet in
                PageCard {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("„\(snippet.cue)“")
                                .font(.fig(14, .semibold))
                                .foregroundStyle(Theme.accentDeep)
                            Text(snippet.text)
                                .font(.fig(13))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button {
                            store.items.removeAll { $0.id == snippet.id }
                        } label: {
                            Image(systemName: "trash").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Smazat"))
                    }
                }
            }
        }
    }
}

// MARK: - Style

struct StyleView: View {
    @AppStorage("style.personal") private var personal = WritingStyle.Group.personal.defaultStyle.rawValue
    @AppStorage("style.work") private var work = WritingStyle.Group.work.defaultStyle.rawValue
    @AppStorage("style.email") private var email = WritingStyle.Group.email.defaultStyle.rawValue
    @AppStorage("style.other") private var other = WritingStyle.Group.other.defaultStyle.rawValue

    var body: some View {
        FeaturePage(title: L10n.t("Styl"),
                    subtitle: L10n.t("Jak má diktát vypadat podle aplikace. Dictum pozná aplikaci i web v prohlížeči (Gmail, Slack, WhatsApp…).")) {
            group(.personal, $personal)
            group(.work, $work)
            group(.email, $email)
            group(.other, $other)
        }
    }

    private func group(_ group: WritingStyle.Group, _ value: Binding<String>) -> some View {
        PageCard {
            Text(group.title)
                .font(.fig(16, .semibold))
            Picker("", selection: value) {
                ForEach(WritingStyle.allCases) { style in
                    Text(style.title).tag(style.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(WritingStyle(rawValue: value.wrappedValue)?.example ?? "")
                .font(.fig(13))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Transforms

@MainActor
final class TransformStore: ObservableObject {
    static let shared = TransformStore()
    @Published var items: [Transform] = Transforms.all { didSet { Transforms.all = items } }
    @Published var trialInput = ""
    @Published var trialOutput = ""
    @Published var trialRunning = false
    @Published var trialPick: UUID?

    func runTrial() {
        guard let transform = items.first(where: { $0.id == trialPick }) ?? items.first,
              !trialInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        trialRunning = true
        trialOutput = ""
        Task {
            do {
                trialOutput = try await Transforms.run(transform, on: trialInput)
            } catch {
                trialOutput = L10n.f("Transformace selhala: %@", error.localizedDescription)
            }
            trialRunning = false
        }
    }
}

struct TransformsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var store = TransformStore.shared

    var body: some View {
        FeaturePage(title: L10n.t("Transformace"),
                    subtitle: L10n.t("Označ text v jakékoli aplikaci, klikni na ikonu Dictum v menu baru → Transformovat výběr. Výsledek nahradí označený text.")) {
            if !LanguageModel.isAvailable {
                PageCard {
                    Label(L10n.t("Transformace potřebují jazykový model: Ollama, nebo Claude v Nastavení → Propojení."), systemImage: "exclamationmark.triangle")
                        .font(.fig(13))
                    Button(L10n.t("Otevřít Propojení")) {
                        UserDefaults.standard.set(PreferencesView.Category.connections.rawValue, forKey: "preferencesCategory")
                        model.section = .settings
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: false))
                }
            }
            ForEach($store.items) { $item in
                PageCard {
                    HStack {
                        TextField(L10n.t("Název"), text: $item.name)
                            .textFieldStyle(.plain)
                            .font(.fig(15, .semibold))
                        Spacer()
                        Button {
                            store.items.removeAll { $0.id == item.id }
                        } label: {
                            Image(systemName: "trash").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    TextField(L10n.t("Instrukce"), text: $item.instruction, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                        .font(.fig(13))
                }
            }
            HStack {
                Button(L10n.t("Přidat transformaci")) {
                    store.items.append(Transform(name: L10n.t("Nová transformace"), instruction: L10n.t("Přepiš text…")))
                }
                .buttonStyle(PaletteButtonStyle(prominent: false))
                Button(L10n.t("Obnovit výchozí")) { store.items = Transforms.defaults }
                    .buttonStyle(PaletteButtonStyle(prominent: false))
            }
            PageCard {
                Text(L10n.t("Vyzkoušet"))
                    .font(.fig(15, .semibold))
                TextField(L10n.t("Vlož text…"), text: $store.trialInput, axis: .vertical)
                    .lineLimit(3...8)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Picker("", selection: Binding(get: { store.trialPick ?? store.items.first?.id },
                                                  set: { store.trialPick = $0 })) {
                        ForEach(store.items) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    Button(store.trialRunning ? L10n.t("Pracuji…") : L10n.t("Spustit")) { store.runTrial() }
                        .buttonStyle(PaletteButtonStyle(prominent: true))
                        .disabled(store.trialRunning || !LanguageModel.isAvailable)
                }
                if !store.trialOutput.isEmpty {
                    Text(store.trialOutput)
                        .font(.fig(13))
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                }
            }
        }
    }
}

// MARK: - Scratchpad

/// Free text kept in Application Support/Dictum/scratchpad.md, saved as you type.
@MainActor
final class ScratchpadStore: ObservableObject {
    static let shared = ScratchpadStore()
    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Dictum/scratchpad.md")
    }

    @Published var text: String = (try? String(contentsOf: ScratchpadStore.fileURL, encoding: .utf8)) ?? "" {
        didSet { save() }
    }

    private func save() {
        let url = Self.fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}

struct ScratchpadView: View {
    @ObservedObject private var store = ScratchpadStore.shared

    var body: some View {
        FeaturePage(title: L10n.t("Poznámkový blok"),
                    subtitle: L10n.t("Klikni do pole a diktuj. Ukládá se průběžně, jen v tomto Macu."),
                    scrolls: false) {
            TextEditor(text: $store.text)
                .font(.fig(15))
                .scrollContentBackground(.hidden)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.028)))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.07), lineWidth: 1))
            HStack {
                Text(L10n.f("%d slov", store.text.split(whereSeparator: \.isWhitespace).count))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("Kopírovat")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(store.text, forType: .string)
                }
                .buttonStyle(PaletteButtonStyle(prominent: false))
                Button(L10n.t("Vymazat")) { store.text = "" }
                    .buttonStyle(PaletteButtonStyle(prominent: false))
                    .disabled(store.text.isEmpty)
            }
        }
    }
}

// MARK: - Help

struct HelpView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        FeaturePage(title: L10n.t("Nápověda")) {
            item("mic.fill", L10n.t("Diktování"),
                 L10n.t("Podrž klávesu diktování (Nastavení → Obecné), mluv, pusť. Text se vloží tam, kde je kurzor. Esc diktát zruší."))
            item("record.circle", L10n.t("Notetaker"),
                 L10n.t("Schůzka v Teams se pozná sama, nebo ji spusť tlačítkem. Mikrofon je „Já“, zvuk z počítače ostatní. Po skončení vznikne přesnější přepis a souhrn."))
            item("person.2", L10n.t("Mluvčí"),
                 L10n.t("Klikni na mluvčího v přepisu a vyber jméno. Hlas se uloží a v dalších schůzkách se pozná sám. Stejný hlas pod dvěma štítky jde sloučit."))
            item("scissors", L10n.t("Snippety a styl"),
                 L10n.t("Snippet vloží delší text za krátkou frázi. Styl upraví velká písmena a tečky podle aplikace."))
            item("wand.and.stars", L10n.t("Transformace"),
                 L10n.t("Označ text, v menu baru vyber Transformovat výběr. Potřebuje Claude (Nastavení → Propojení)."))
            item("lock.shield", L10n.t("Soukromí"),
                 L10n.t("Přepis běží v tomto Macu. Do cloudu jde text jen pro souhrny a transformace, a jen když zapneš Claude."))
            item("stethoscope", L10n.t("Když něco nefunguje"),
                 L10n.t("Nastavení → Data → Diagnostika: zkopíruj zprávu a pošli ji. Obsahuje jen technické údaje, ne přepisy."))
            Text("Dictum \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")")
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
    }

    private func item(_ icon: String, _ title: String, _ text: String) -> some View {
        PageCard {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 18))
                    .foregroundStyle(Theme.accentDeep)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.fig(15, .semibold))
                    Text(text)
                        .font(.fig(13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Theme and notifications

/// Light, dark or system appearance for the whole app ("appTheme").
enum AppTheme: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: L10n.t("Podle systému")
        case .light: L10n.t("Světlý")
        case .dark: L10n.t("Tmavý")
        }
    }

    static var current: AppTheme {
        AppTheme(rawValue: UserDefaults.standard.string(forKey: "appTheme") ?? "") ?? .system
    }

    @MainActor
    static func apply(_ theme: AppTheme = current) {
        switch theme {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Moon button in the sidebar: switches between light and dark from what is shown now.
    @MainActor
    static func toggle() {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let next: AppTheme = isDark ? .light : .dark
        UserDefaults.standard.set(next.rawValue, forKey: "appTheme")
        apply(next)
    }
}

/// macOS notifications when a meeting transcript is ready ("notifyMeetings").
enum Notifier {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "notifyMeetings") }

    /// Shows notifications also while Dictum is the front app (macOS hides them by default then).
    private final class Presenter: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            completionHandler([.banner, .sound])
        }
    }
    private static let presenter = Presenter()

    /// Called once at start.
    static func install() {
        UNUserNotificationCenter.current().delegate = presenter
    }

    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Diagnostics.log("oznámení", granted ? "povoleno" : "zamítnuto")
        }
    }

    static func post(title: String, body: String) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - Claude connector row (Settings → Connections)

@MainActor
final class ConnectorState: ObservableObject {
    static let shared = ConnectorState()
    @Published var inDesktop = MCPConnector.isInClaudeDesktop
    @Published var message = ""

    func addDesktop() {
        do {
            try MCPConnector.addToClaudeDesktop()
            inDesktop = MCPConnector.isInClaudeDesktop
            message = L10n.t("Přidáno. Restartuj aplikaci Claude, konektor „dictum“ se pak objeví v nástrojích.")
            Diagnostics.log("konektor", "přidán do Claude Desktop")
        } catch {
            message = error.localizedDescription
        }
    }

    func addCode() {
        do {
            _ = try MCPConnector.addToClaudeCode()
            message = L10n.t("Přidáno do Claude Code. V nové relaci jsou nástroje Dictum k dispozici.")
            Diagnostics.log("konektor", "přidán do Claude Code")
        } catch {
            message = error.localizedDescription
        }
    }
}

struct ConnectorRow: View {
    @ObservedObject private var state = ConnectorState.shared

    var body: some View {
        LabeledContent(L10n.t("Aplikace Claude")) {
            if state.inDesktop {
                Label(L10n.t("Připojeno"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accentDeep)
            } else {
                Button(L10n.t("Přidat do Claude")) { state.addDesktop() }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
            }
        }
        LabeledContent(L10n.t("Claude Code")) {
            Button(L10n.t("Přidat do Claude Code")) { state.addCode() }
                .buttonStyle(PaletteButtonStyle(prominent: false))
                .disabled(!ClaudeCLI.isInstalled)
        }
        if !state.message.isEmpty {
            Text(state.message).font(.fig(12)).foregroundStyle(.secondary)
        }
    }
}
