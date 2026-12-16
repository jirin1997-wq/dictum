import AppKit
import SwiftUI

/// Settings with a category list on the left.
struct PreferencesView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var speakerDialog = SpeakerDialogState.shared
    @AppStorage("preferencesCategory") private var categoryRaw: String = Category.general.rawValue
    @AppStorage("appLanguage") private var appLanguage: String = "auto"
    @AppStorage("transcriptionLanguage") private var transcriptionLanguage: String = "auto"
    @AppStorage("m365ClientID") private var m365ClientID: String = ""
    /// The Outlook ICS link being typed; it is kept in the Keychain once connected, never in the defaults.
    @ObservedObject private var icsDraft = ICSLinkDraft.shared
    @AppStorage("micDeviceUID") private var micDeviceUID: String = ""
    @AppStorage("appIconStyle") private var appIconStyle: String = AppIcon.Style.appleTV.rawValue
    @AppStorage("whisperModel") private var whisperModel: String = Transcriber.defaultModel
    @ObservedObject private var claudeKey = ClaudeKeyDraft.shared
    /// Redraws "Klíč API: Uložen" once the key arrives from the background Keychain read.
    @ObservedObject private var keychain = KeychainState.shared
    @AppStorage(ClaudeConnector.enabledDefaultsKey) private var cloudSummaries: Bool = false
    @AppStorage("hudPosition") private var hudPosition: String = PanelPosition.bottomCenter.rawValue
    @AppStorage("toastPosition") private var toastPosition: String = PanelPosition.topCenter.rawValue
    @AppStorage("launcherEnabled") private var launcherEnabled: Bool = false
    @AppStorage("launcherPosition") private var launcherPosition: String = PanelPosition.bottomRight.rawValue
    @AppStorage("launcherSize") private var launcherSize: String = LauncherView.defaultSize
    @AppStorage("launcherHandlePercent") private var launcherHandlePercent: Int = 90

    private var categoryBinding: Binding<Category?> {
        Binding(
            get: { Category(rawValue: categoryRaw) },
            set: { categoryRaw = $0?.rawValue ?? Category.general.rawValue }
        )
    }

    enum Category: String, CaseIterable, Identifiable {
        case account, general, languages, connections, appearance, speakers, teams, permissions, model, dictionary, data

        var id: String { rawValue }

        var title: String {
            switch self {
            case .account: "Účet"
            case .general: "Obecné"
            case .languages: "Jazyky"
            case .connections: "Propojení"
            case .appearance: "Vzhled"
            case .speakers: "Mluvčí"
            case .teams: "Teams"
            case .permissions: "Oprávnění"
            case .model: "Model"
            case .dictionary: "Slovník"
            case .data: "Data"
            }
        }

        var icon: String {
            switch self {
            case .account: "person.crop.circle"
            case .general: "slider.horizontal.3"
            case .languages: "globe"
            case .connections: "link"
            case .appearance: "paintpalette"
            case .speakers: "person.2.wave.2"
            case .teams: "video"
            case .permissions: "lock.shield"
            case .model: "cpu"
            case .dictionary: "character.book.closed"
            case .data: "externaldrive"
            }
        }
    }

    private static let settingsGroup: [Category] = [.general, .languages, .appearance, .connections, .teams, .speakers, .permissions, .model, .dictionary]
    private static let accountGroup: [Category] = [.account, .data]

    private var current: Category { Category(rawValue: categoryRaw) ?? .general }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 240)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(Color.secondary.opacity(0.05))

            VStack(alignment: .leading, spacing: 0) {
                Text(L10n.t(current.title))
                    .font(.fig(32, .semibold))
                    .padding(.horizontal, 28)
                    .padding(.top, 26)
                    .padding(.bottom, 4)

                Form {
                    switch current {
                    case .account: accountSection
                    case .general: general
                    case .languages: languages
                    case .connections: connections
                    case .appearance: appearance
                    case .speakers: speakers
                    case .teams: teams
                    case .permissions: permissions
                    case .model: modelSection
                    case .dictionary: DictionarySettings(model: model)
                    case .data: data
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// Left column in two groups, like Flow: SETTINGS and ACCOUNT captions above the rows.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            sidebarGroup(L10n.t("Nastavení"), items: Self.settingsGroup)
            sidebarGroup(L10n.t("Účet"), items: Self.accountGroup)
            Spacer(minLength: 0)
        }
        .padding(14)
    }

    private func sidebarGroup(_ caption: String, items: [Category]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(caption.uppercased())
                .font(.fig(11, .semibold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 14)
                .padding(.bottom, 4)
            ForEach(items) { item in
                sidebarRow(item)
            }
        }
    }

    private func sidebarRow(_ item: Category) -> some View {
        let selected = current == item
        return Button {
            categoryRaw = item.rawValue
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.icon)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)
                    .foregroundStyle(selected ? Theme.accentDeep : .secondary)
                Text(L10n.t(item.title))
                    .font(.fig(14, selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Theme.accentDeep : .primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? Theme.accentDeep.opacity(0.13) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - General

    @ViewBuilder
    private var general: some View {
        Section(L10n.t("Oznámení")) {
            Toggle(L10n.t("Oznámit, když je přepis schůzky hotový"), isOn: Binding(
                get: { Notifier.enabled },
                set: { on in
                    UserDefaults.standard.set(on, forKey: "notifyMeetings")
                    if on { Notifier.requestPermission() }
                }
            ))
        }
        Section(L10n.t("Spuštění")) {
            Toggle(L10n.t("Spustit Dictum po přihlášení"), isOn: Binding(
                get: { model.launchAtLoginEnabled },
                set: { model.setLaunchAtLogin($0) }
            ))
            Text(L10n.t("Dictum se spustí automaticky, když se přihlásíš do Macu. Funguje z aplikace v ~/Applications nebo /Applications."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        Section(L10n.t("Aktualizace")) {
            UpdatesRow(model: model)
        }
        Section(L10n.t("Mikrofon")) {
            PaletteMenu(
                title: L10n.t("Vstup"),
                selection: $micDeviceUID,
                options: [(value: "", label: L10n.t("Výchozí systémový"))]
                    + AudioDevices.inputDevices().map { (value: $0.uid, label: $0.name) }
            )
            Text(L10n.t("Platí pro diktování, schůzky i nahrávání hlasu. Změna se projeví při dalším spuštění nahrávání."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        Section(L10n.t("Diktování")) {
            ShortcutsSettings()
        }
        Section(L10n.t("Diktování – jazyk")) {
            LabeledContent(L10n.t("Jazyk"), value: L10n.t("Automaticky (jazyk se pozná u každého úseku)"))
        }
        Section(L10n.t("Schůzky")) {
            LabeledContent(L10n.t("Složka přepisů")) {
                Button(L10n.t("Otevřít ve Finderu")) {
                    NSWorkspace.shared.open(Notetaker.outputDirectory())
                }
            }
        }
        VideosSettingsSection(model: model)
    }

    // MARK: - Account

    private var accountSection: some View {
        AccountSettingsSection(account: AccountStore.shared)
    }

    // MARK: - Languages

    @ViewBuilder
    private var languages: some View {
        Section(L10n.t("Jazyk aplikace")) {
            PaletteMenu(
                title: L10n.t("Jazyk"),
                selection: $appLanguage,
                options: [
                    (value: "auto", label: L10n.t("Automaticky (podle systému)")),
                    (value: "cs", label: "Čeština"),
                    (value: "en", label: "English")
                ]
            )
            Text(L10n.t("Změna se projeví ihned."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        Section(L10n.t("Jazyk přepisu")) {
            PaletteMenu(
                title: L10n.t("Jazyk"),
                selection: $transcriptionLanguage,
                options: Self.languageOptions.map { (value: $0.code, label: $0.name) }
            )
            Text(L10n.t("Automaticky pozná jazyk každého úseku. Pevný jazyk se hodí, když mluvíš jen jedním jazykem, přepis je pak přesnější a rychlejší."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
    }

    static let languageOptions: [(code: String, name: String)] = [
        ("auto", "Automaticky"),
        ("cs", "Čeština"),
        ("en", "English"),
        ("de", "Deutsch"),
        ("sk", "Slovenčina"),
        ("pl", "Polski"),
        ("fr", "Français"),
        ("es", "Español"),
        ("it", "Italiano"),
        ("nl", "Nederlands"),
        ("uk", "Українська"),
        ("ru", "Русский")
    ]

    // MARK: - Connections

    @ViewBuilder
    private var connections: some View {
        Section(L10n.t("Kalendář Outlooku")) {
            Text(L10n.t("Z kalendáře se berou názvy schůzek a dnešní schůzky se ukážou v přehledu. Stačí jedna z cest níže, Azure ani správce nejsou potřeba."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            // While the Keychain is still being read (a password prompt may be waiting), "Nepřipojeno" would invite
            // pasting the link again over the stored one.
            let icsReading = !model.icsConnected && Keychain.isReading(account: ICSCalendar.keychainAccount)
            LabeledContent(L10n.t("Odkaz ICS z Outlooku"),
                           value: icsReading ? L10n.t("Načítám…") : (model.icsConnected ? L10n.t("Připojeno") : L10n.t("Nepřipojeno")))
            if model.icsConnected {
                Button(L10n.t("Odpojit odkaz")) { model.disconnectICS() }
                    .buttonStyle(PaletteButtonStyle(prominent: false))
            } else {
                TextField(L10n.t("Odkaz ICS"), text: $icsDraft.text,
                          prompt: Text("https://outlook.office365.com/owa/calendar/…/calendar.ics"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                HStack(spacing: 8) {
                    Button(model.icsChecking ? L10n.t("Načítám…") : L10n.t("Připojit odkaz")) {
                        model.connectICS(icsDraft.text)
                        icsDraft.text = ""
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                    .disabled(icsReading || model.icsChecking || icsDraft.text.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button(L10n.t("Otevřít Outlook na webu")) {
                        if let url = URL(string: "https://outlook.office.com/calendar/options/calendar/SharedCalendars") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: false))
                }
            }
            Text(L10n.t("Outlook na webu → Nastavení → Kalendář → Sdílené kalendáře → Publikovat kalendář: vyber Kalendář a „Může zobrazit všechny podrobnosti“, klikni na Publikovat a zkopíruj odkaz ICS. Dictum kalendář jen čte, odkaz je uložený v klíčence."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            LabeledContent(L10n.t("Kalendář macOS"), value: model.systemCalendarAllowed ? L10n.t("Povoleno") : L10n.t("Nepovoleno"))
            Text(L10n.t("Nebo přidej účet Microsoft 365 v Nastavení systému → Účty na internetu. Objeví se v aplikaci Kalendář a Dictum ho přečte."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if !model.systemCalendarAllowed {
                    Button(L10n.t("Povolit kalendář")) {
                        Task { await model.enableSystemCalendar() }
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: !model.icsConnected))
                }
                Button(L10n.t("Otevřít Účty na internetu")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(PaletteButtonStyle(prominent: false))
            }
            if let error = model.calendarError {
                Text(error)
                    .font(.fig(12))
                    .foregroundStyle(.orange)
            }
        }
        Section(L10n.t("Microsoft 365 (pokročilé)")) {
            let outlookReading = !model.outlookConnected && MicrosoftCalendar.keychainAccounts.contains { Keychain.isReading(account: $0) }
            LabeledContent(L10n.t("Stav")) {
                Text(outlookReading ? L10n.t("Načítám…")
                     : model.outlookConnected ? L10n.t("Připojeno") : (m365ClientID.isEmpty ? L10n.t("Nepřipojeno") : L10n.t("Čeká na přihlášení")))
                    .foregroundStyle(.secondary)
            }
            TextField(L10n.t("Application (client) ID z Azure"), text: $m365ClientID)
                .textFieldStyle(.roundedBorder)
            Text(L10n.t("Jen když máš vlastní registraci aplikace v Azure (Microsoft Entra ID). Ve firmě ji obvykle zakládá správce."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            Button(model.outlookConnected ? L10n.t("Odpojit Outlook") : L10n.t("Připojit Outlook")) {
                if model.outlookConnected {
                    model.disconnectOutlook()
                } else {
                    model.connectOutlook(clientID: m365ClientID)
                }
            }
            .disabled(outlookReading || (!model.outlookConnected && m365ClientID.isEmpty))
        }
        Section(L10n.t("Claude konektor (bez API klíče)")) {
            Text(L10n.t("Claude se připojí přímo k Dictum přes tvoje předplatné Claude. V Claude pak napiš třeba „shrň mi poslední schůzku a ulož souhrn do Dictum“. Claude čte schůzky jen z tohoto Macu, když se ho zeptáš."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            ConnectorRow()
        }
        Section(L10n.t("Lokální model (Ollama)")) {
            Text(L10n.t("Souhrny, názvy schůzek, dotazy a transformace píše model přímo na tomto Macu. Nic se neodesílá."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            OllamaRow()
        }
        Section(L10n.t("Claude (cloud) pro souhrny a názvy")) {
            Toggle(L10n.t("Používat Claude pro souhrny a názvy"), isOn: $cloudSummaries)
            if OllamaConnector.isEnabled {
                Text(L10n.t("Dokud je zapnutý lokální model, Claude se nepoužije."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            }
            LabeledContent(L10n.t("Claude Code (předplatné)"), value: ClaudeCLI.isInstalled ? L10n.t("Nalezen, použije se") : L10n.t("Nenalezen"))
            Text(L10n.t("Když je Claude Code nainstalovaný a přihlášený, Dictum jím posílá požadavky přes tvé předplatné. Jinak se použije API klíč níže."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            Text(L10n.t("Přepis schůzky se při každém souhrnu odešle na api.anthropic.com. Bez zapnutí zůstává vše na Macu."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            let keyReading = ClaudeConnector.storedKey == nil && Keychain.isReading(account: ClaudeConnector.keyAccount)
            LabeledContent(L10n.t("Klíč API"),
                           value: keyReading ? L10n.t("Načítám…") : (ClaudeConnector.storedKey != nil ? L10n.t("Uložen") : L10n.t("Není uložen")))
            SecureField(L10n.t("Vlož klíč Claude API"), text: $claudeKey.text)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 8) {
                Button(L10n.t("Uložit klíč")) {
                    ClaudeConnector.saveKey(claudeKey.text)
                    claudeKey.text = ""
                }
                .buttonStyle(PaletteButtonStyle(prominent: true))
                .disabled(keyReading || claudeKey.text.trimmingCharacters(in: .whitespaces).isEmpty)
                if ClaudeConnector.storedKey != nil {
                    Button(L10n.t("Smazat klíč")) { ClaudeConnector.saveKey("") }
                        .buttonStyle(PaletteButtonStyle(prominent: false))
                }
            }
        }
        Section(L10n.t("Další")) {
            LabeledContent(L10n.t("Google Kalendář"), value: L10n.t("Připravujeme"))
            LabeledContent("Slack", value: L10n.t("Připravujeme"))
        }
    }

    // MARK: - Appearance

    @ViewBuilder
    private var appearance: some View {
        Section(L10n.t("Motiv")) {
            Picker(L10n.t("Režim"), selection: Binding(
                get: { AppTheme.current },
                set: { theme in
                    UserDefaults.standard.set(theme.rawValue, forKey: "appTheme")
                    AppTheme.apply(theme)
                }
            )) {
                ForEach(AppTheme.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        Section(L10n.t("Ikona aplikace")) {
            PaletteMenu(
                title: L10n.t("Ikona"),
                selection: Binding(
                    get: { appIconStyle },
                    set: { appIconStyle = $0; AppIcon.install() }
                ),
                options: AppIcon.Style.allCases.map { (value: $0.rawValue, label: $0.title) }
            )
        }
        Section(L10n.t("Plovoucí lišta")) {
            Toggle(L10n.t("Zobrazit lištu (diktování, schůzka, Dictum)"), isOn: Binding(
                get: { launcherEnabled },
                set: { launcherEnabled = $0; model.setLauncher($0) }
            ))
            PaletteMenu(
                title: L10n.t("Pozice lišty"),
                selection: Binding(
                    get: { launcherPosition },
                    set: { launcherPosition = $0; if launcherEnabled { model.setLauncher(true) } }
                ),
                options: PanelPosition.allCases.map { (value: $0.rawValue, label: L10n.t($0.title)) }
            )
            PaletteMenu(
                title: L10n.t("Velikost lišty"),
                selection: Binding(
                    get: { launcherSize },
                    set: { launcherSize = $0; if launcherEnabled { model.setLauncher(true) } }
                ),
                options: LauncherView.sizes.map { (value: $0.value, label: L10n.t($0.label)) }
            )
            HStack {
                Text(L10n.t("Velikost úchytu"))
                    .font(.fig(14))
                Spacer(minLength: 12)
                Text("\(launcherHandlePercent) %")
                    .font(.fig(14, .medium))
                    .foregroundStyle(.secondary)
                Stepper("", value: $launcherHandlePercent, in: 40...150, step: 5)
                    .labelsHidden()
            }
        }
        Section(L10n.t("Umístění HUD diktování")) {
            PaletteMenu(
                title: L10n.t("Pozice"),
                selection: $hudPosition,
                options: PanelPosition.allCases.map { (value: $0.rawValue, label: L10n.t($0.title)) }
            )
            Text(L10n.t("Tlačítko ✕ / ✓ a vlnku můžeš i přetáhnout myší, místo se uloží jako vlastní."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        Section(L10n.t("Umístění upozornění")) {
            PaletteMenu(
                title: L10n.t("Pozice"),
                selection: $toastPosition,
                options: PanelPosition.allCases.map { (value: $0.rawValue, label: L10n.t($0.title)) }
            )
            Button(L10n.t("Obnovit výchozí umístění")) {
                for key in ["hud", "toast"] {
                    UserDefaults.standard.removeObject(forKey: "\(key)X")
                    UserDefaults.standard.removeObject(forKey: "\(key)Y")
                }
                hudPosition = PanelPosition.bottomCenter.rawValue
                toastPosition = PanelPosition.topCenter.rawValue
            }
        }
    }

    // MARK: - Speakers

    @ViewBuilder
    private var speakers: some View {
        Section(L10n.t("Můj hlas")) {
            LabeledContent(L10n.t("Profil"), value: model.voiceProfileStatus)
            Button(model.isEnrolling ? L10n.t("Nahrávám 30 s…") : L10n.t("Nahrát můj hlas (30 s)")) {
                model.enrollVoice()
            }
            .disabled(model.isEnrolling)
            Button(L10n.t("Smazat profil"), role: .destructive) {
                model.clearVoiceProfile()
            }
            .disabled(!model.hasVoiceProfile)
            Text(L10n.t("Hlas se učí sám z každého diktování delšího než tři sekundy a z replik ve schůzkách, které jsou jistě tvoje. Nahrání 30 s to jen urychlí."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        Section(L10n.t("Lidé")) {
            TextField(L10n.t("Jméno"), text: $speakerDialog.enrollName)
            Button(model.isEnrolling ? L10n.t("Nahrávám 30 s…") : L10n.t("Nahrát hlas osoby (30 s)")) {
                model.enrollPerson(name: speakerDialog.enrollName)
            }
            .disabled(model.isEnrolling || speakerDialog.enrollName.trimmingCharacters(in: .whitespaces).isEmpty)
            ForEach(model.speakerProfiles) { profile in
                HStack {
                    Text(profile.name)
                    Spacer()
                    Text(String(format: "%.0f s", profile.seconds))
                        .foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        model.deleteSpeakerProfile(profile)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(L10n.t("Osoba mluví 30 s do mikrofonu sama. Uložené hlasy se u dalších schůzek pozná jméno místo Osoba 1. Pojmenovat jde i přímo v přepisu schůzky (pravý klik na repliku)."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        Section(L10n.t("Více lidí")) {
            LabeledContent(L10n.t("Maximum mluvčích"), value: L10n.t("Bez pevného limitu (cíl 20)"))
            Text(L10n.t("Mluvčí se rozlišují až po skončení schůzky, nad celým záznamem. Během schůzky jsou označeni obecně."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Teams

    @ViewBuilder
    private var teams: some View {
        Section(L10n.t("Detekce schůzek")) {
            Toggle(L10n.t("Nahrávat schůzky automaticky"), isOn: $model.autoRecordTeams)
            Text(L10n.t("Jinak se po zjištění schůzky (Teams, Zoom, Webex, Google Meet v prohlížeči) objeví dotaz, jestli nahrávat. Při automatickém nahrávání informuj ostatní účastníky."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            Toggle(L10n.t("Ukládat snímky sdílené obrazovky"), isOn: $model.captureSharedScreens)
            Text(L10n.t("Během nahrávání schůzky v Teams nebo Zoomu uloží snímek, když někdo sdílí slidy, dokument nebo ukázku a obrazovka se na chvíli zastaví. Tvoje vlastní sdílení se nesnímá. Snímky jsou jen v tomto Macu, u přepisu; jejich text pomáhá souhrnu jen u místního modelu."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Permissions

    @ViewBuilder
    private var permissions: some View {
        Section(L10n.t("Stav oprávnění")) {
            ForEach(model.permissions) { permission in
                LabeledContent(L10n.t(permission.title)) {
                    if permission.granted {
                        Text(L10n.t("Povoleno"))
                            .foregroundStyle(Color.green)
                    } else {
                        Button(L10n.t("Povolit")) { model.grantPermission(id: permission.id) }
                    }
                }
            }
        }
    }

    // MARK: - Model

    @ViewBuilder
    private var modelSection: some View {
        Section(L10n.t("Přepis")) {
            PaletteMenu(
                title: L10n.t("Model"),
                selection: $whisperModel,
                options: Transcriber.modelOptions.map { (value: $0.name, label: L10n.t($0.title)) }
            )
            Text(L10n.t("Menší model = méně místa a rychlejší start, ale horší přesnost. Změna se projeví po restartu aplikace. Nové stažení začne od nuly."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            LabeledContent(L10n.t("Stav"), value: model.modelStatus)
            if !model.modelReady && model.lastError != nil {
                Button(L10n.t("Zkusit stáhnout znovu")) { model.loadModel() }
            }
        }
    }

    // MARK: - Data

    @ViewBuilder
    private var data: some View {
        Section(L10n.t("Uložená data")) {
            LabeledContent(L10n.t("Schůzky"), value: L10n.f("%d souborů", model.meetings.count))
            LabeledContent(L10n.t("Statistiky"), value: L10n.t("usage.json, lokálně"))
            Button(L10n.t("Otevřít složku ve Finderu")) {
                NSWorkspace.shared.open(Notetaker.outputDirectory().deletingLastPathComponent())
            }
        }
        Section(L10n.t("Přepisy")) {
            Text(L10n.t("Odstraní šum a ozvěnu ze všech uložených přepisů a sloučí stejné hlasy. Původní verze zůstanou vedle jako .orig."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            Button(L10n.t("Vylepšit všechny přepisy")) { model.improveAllTranscripts() }
        }
        Section(L10n.t("Diagnostika")) {
            if let note = Diagnostics.previousRunNote {
                Label(L10n.t("Předchozí běh skončil neočekávaně."), systemImage: "exclamationmark.triangle.fill")
                    .font(.fig(13, .semibold))
                    .foregroundStyle(Theme.red)
                Text(note)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            LabeledContent(L10n.t("Log"), value: L10n.t("diagnostics.log, lokálně"))
            HStack(spacing: 8) {
                Button(L10n.t("Zkopírovat report")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Diagnostics.report(), forType: .string)
                }
                .buttonStyle(PaletteButtonStyle(prominent: true))
                Button(L10n.t("Ukázat ve Finderu")) {
                    NSWorkspace.shared.activateFileViewerSelecting([Diagnostics.logURL])
                }
                .buttonStyle(PaletteButtonStyle())
            }
            ScrollView {
                Text(Diagnostics.recentLines(14).joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 170)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
        }
    }
}

/// Settings → Obecné → Aktualizace: the installed version, the automatic checks, and the newest release when there is one.
/// Settings → Obecné → Videa: the experimental switch with its warning, and the tools once it is on.
struct VideosSettingsSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section(L10n.t("Videa")) {
            Toggle(L10n.t("Videa z YouTube (experimentální)"), isOn: $model.videosEnabled)
            Text(L10n.t(AppModel.videosHelpText))
                .font(.fig(12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.videosEnabled {
                VideoToolsRow(tools: model.videoLibrary.tools)
            }
        }
    }
}

/// Settings → Obecné → Videa: the installed yt-dlp and deno versions and a manual update.
struct VideoToolsRow: View {
    @ObservedObject var tools: VideoTools

    var body: some View {
        LabeledContent(L10n.t("Nástroje pro videa")) {
            Text(tools.isInstalled
                 ? "yt-dlp \(tools.version(of: .ytdlp) ?? "?") · deno \(tools.version(of: .deno) ?? "?")"
                 : L10n.t("Stáhnou se s prvním videem"))
                .foregroundStyle(.secondary)
        }
        if let label = tools.phase.label {
            Text(label)
                .font(.fig(12))
                .foregroundStyle(failed ? Theme.red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        } else if let result = tools.lastUpdateResult {
            Text(result)
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        if tools.isInstalled {
            Button(L10n.t("Aktualizovat nástroje")) {
                Task { try? await tools.update() }
            }
            .buttonStyle(PaletteButtonStyle(prominent: false))
            .disabled(tools.phase.isActive)
        } else if !tools.phase.isActive {
            Button(failed ? L10n.t("Zkusit znovu") : L10n.t("Stáhnout nástroje")) {
                Task { try? await tools.ensureInstalled() }
            }
            .buttonStyle(PaletteButtonStyle(prominent: false))
        }
    }

    /// An install or update failed: said in red, like on the Videa page.
    private var failed: Bool {
        switch tools.phase {
        case .failed, .updateFailed: true
        default: false
        }
    }
}

struct UpdatesRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var updates = UpdateChecker.shared
    @AppStorage(UpdateChecker.autoCheckKey) private var autoCheck: Bool = true
    @AppStorage(UpdateChecker.autoInstallKey) private var autoInstall: Bool = true

    var body: some View {
        LabeledContent(L10n.t("Verze"), value: UpdateChecker.currentVersion)
            // Opening the panel checks again when the last check is over 10 minutes old, so it never shows a stale version.
            .onAppear { updates.checkIfStale() }
        if UpdateChecker.repository == nil {
            Text(L10n.t("Tahle verze aktualizace nehledá (sestavení bez odkazu na repozitář)."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        } else {
            Toggle(L10n.t("Kontrolovat nové verze"), isOn: $autoCheck)
            Toggle(L10n.t("Instalovat aktualizace automaticky"), isOn: $autoInstall)
                .disabled(!autoCheck)
            Text(L10n.t("Nová verze se nainstaluje sama, když Mac 5 minut nepoužíváš a Dictum nic nenahrává ani nezpracovává."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if let release = updates.available {
                    Button(updates.installing ? L10n.t("Instaluji…") : L10n.f("Nainstalovat verzi %@", release.version)) {
                        Task { await model.installUpdate(release) }
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                    .disabled(updates.installing)
                }
                Button(updates.checking ? L10n.t("Kontroluji…") : L10n.t("Zkontrolovat teď")) {
                    Task { await updates.checkNow() }
                }
                .buttonStyle(PaletteButtonStyle(prominent: updates.available == nil))
                .disabled(updates.checking || updates.installing)
            }
            if let message = updates.message {
                Text(message)
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            }
            Text(L10n.t("Schůzky, hlasy a nastavení zůstanou. Nová verze se nainstaluje, jen když je podepsaná stejně jako tahle."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
    }
}
