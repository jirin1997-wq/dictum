import AppKit
import SwiftUI

/// View state of the account screens (no @State: it is a macro, which this build does not use).
final class AccountDraft: ObservableObject {
    static let shared = AccountDraft()
    /// The consent checkbox after the first sign-in: unticked until the user ticks it.
    @Published var consentGranted = false
    @Published var confirmDelete = false
}

/// The main window: the sign-in screen or the consent screen while they are needed, the app afterwards.
/// The app model starts (permissions, hotkeys, recording) only once the window shows the app.
struct AccountRoot: View {
    @ObservedObject var model: AppModel
    @ObservedObject var account: AccountStore

    var body: some View {
        Group {
            switch account.decision(busy: model.isMeetingRecording || model.isDictating || model.isFinalizing) {
            case .open:
                ContentView(model: model)
                    .task { model.start() }
            case .loading:
                if account.keychainUnavailable {
                    KeychainUnavailableView(account: account)
                } else {
                    AccountBackdrop { ProgressView().controlSize(.small) }
                }
            case .signIn:
                SignInGateView(account: account)
            case .consent:
                ConsentView(account: account)
            }
        }
        .onAppear { account.activate() }
        // A dictum:// link opened by macOS lands in this window instead of opening a second one.
        .onOpenURL { account.handleOpenedURL($0) }
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
    }
}

/// The window canvas with the faint mint glow of the app, content centred.
struct AccountBackdrop<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            Theme.canvas
            Circle()
                .fill(Theme.accent.opacity(0.08))
                .frame(width: 560, height: 560)
                .blur(radius: 150)
                .offset(x: -280, y: 260)
            content
        }
        .ignoresSafeArea()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The card of the sign-in and consent screens: a solid surface, so its text keeps the window's light or dark look
/// (Liquid Glass adapts its text to what lies behind it, which a screenshot of the window does not show).
private struct AccountCard: ViewModifier {
    static let surface = Theme.dynamic(light: (1, 1, 1), dark: (0.19, 0.19, 0.20))

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 36)
            .padding(.vertical, 34)
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Self.surface))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 24, y: 10)
    }
}

/// The app icon above the sign-in and consent cards.
private struct AccountLogo: View {
    var body: some View {
        Image(nsImage: AppIcon.image(style: AppIcon.selectedStyle, size: 160))
            .resizable()
            .interpolation(.high)
            .frame(width: 76, height: 76)
            .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
    }
}

/// "Pokračovat přes …": a full-width capsule in the palette of the app.
private struct ProviderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ProviderButtonBody(configuration: configuration)
    }
}

private struct ProviderButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.fig(14, .semibold))
            .foregroundStyle(Theme.accentDeep)
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(
                Capsule().fill(Theme.accentDeep.opacity(configuration.isPressed ? 0.2 : 0.11))
                    .overlay(Capsule().strokeBorder(Theme.accentDeep.opacity(0.22), lineWidth: 1))
            )
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// "Pokračovat" on the consent screen: the prominent capsule, with dark text on the Electric Green of dark mode.
private struct ContinueButtonStyle: ButtonStyle {
    static let text = Theme.dynamic(light: (1, 1, 1), dark: (0.055, 0.227, 0.184))

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.fig(14, .semibold))
            .foregroundStyle(Self.text)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(Capsule().fill(Theme.accentDeep))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The stored sign-in could not be read from the Keychain (locked at login, or the prompt was denied). Not the
/// sign-in screen: signing in again would start a second session. Retried by itself too.
struct KeychainUnavailableView: View {
    @ObservedObject var account: AccountStore

    var body: some View {
        AccountBackdrop {
            VStack(spacing: 0) {
                AccountLogo()
                    .padding(.bottom, 18)
                Text(L10n.t("Klíčenka není dostupná"))
                    .font(.fig(22, .semibold))
                Text(L10n.t("Dictum nemůže načíst tvoje přihlášení z Klíčenky macOS. Odemkni ji nebo povol přístup a zkus to znovu."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .padding(.bottom, 22)
                Button(L10n.t("Zkusit znovu")) { account.retryKeychain() }
                    .buttonStyle(ContinueButtonStyle())
            }
            .frame(width: 360)
            .modifier(AccountCard())
        }
        .onAppear { account.bringWindowForward() }
    }
}

/// Shown before anything else when nobody is signed in: the providers switched on in Supabase, the error, a line
/// about what is stored.
struct SignInGateView: View {
    @ObservedObject var account: AccountStore

    var body: some View {
        AccountBackdrop {
            VStack(spacing: 0) {
                AccountLogo()
                    .padding(.bottom, 18)
                Text(L10n.t("Přihlas se do Dicta"))
                    .font(.fig(28, .semibold))
                Text(L10n.t("Stačí jednou. Potom Dictum funguje i bez internetu."))
                    .font(.fig(14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
                    .padding(.bottom, 24)

                VStack(spacing: 10) {
                    if let providers = account.shownProviders {
                        ForEach(providers) { provider in
                            providerButton(provider)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                            .frame(minHeight: 42)
                    }
                }

                messages
                    .padding(.top, 14)

                // A non-breaking hyphen keeps "e-mail" on one line.
                Text(L10n.t("Nahrávky a přepisy zůstávají v tvém Macu. Ukládáme jen e-mail, jméno a souhlas.")
                    .replacingOccurrences(of: "e-mail", with: "e\u{2011}mail"))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 18)
                Link(L10n.t("Zásady ochrany osobních údajů"), destination: PrivacyContact.policyURL)
                    .font(.fig(12, .medium))
                    .foregroundStyle(Theme.accentDeep)
                    .padding(.top, 6)
            }
            .frame(width: 360)
            .modifier(AccountCard())
        }
        .onAppear {
            account.bringWindowForward()
            account.refreshProviders()
        }
    }

    private func providerButton(_ provider: AuthProvider) -> some View {
        Button {
            account.signIn(with: provider)
        } label: {
            HStack(spacing: 10) {
                if account.signingIn == provider {
                    ProgressView().controlSize(.small)
                        .frame(width: 18, height: 18)
                } else {
                    Image(systemName: Self.symbol(provider))
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 18, height: 18)
                }
                Text(L10n.f("Pokračovat přes %@", provider.title))
            }
        }
        .buttonStyle(ProviderButtonStyle())
        .disabled(account.signingIn != nil)
    }

    /// A neutral letter mark, no brand logos.
    private static func symbol(_ provider: AuthProvider) -> String {
        switch provider {
        case .google: "g.circle.fill"
        case .azure: "m.circle.fill"
        case .facebook: "f.circle.fill"
        }
    }

    @ViewBuilder
    private var messages: some View {
        VStack(spacing: 8) {
            if account.signingIn != nil {
                Text(L10n.t("Dokonči přihlášení v okně prohlížeče…"))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                // The browser sheet may hide behind this window or never answer: the way out without quitting.
                Button(L10n.t("Zrušit")) { account.cancelSignIn() }
                    .buttonStyle(.plain)
                    .font(.fig(12, .semibold))
                    .foregroundStyle(Theme.accentDeep)
            }
            if !account.isOnline {
                Label(L10n.t("Pro první přihlášení je potřeba internet."), systemImage: "wifi.slash")
                    .font(.fig(12, .medium))
                    .foregroundStyle(.orange)
            }
            if let error = account.errorMessage, account.isOnline || error != AccountError.offline.errorDescription {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.fig(12, .medium))
                    .foregroundStyle(Theme.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = account.notice {
                Text(notice)
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Right after the first sign-in: the optional marketing consent, unticked. "Pokračovat" works either way.
struct ConsentView: View {
    @ObservedObject var account: AccountStore
    @ObservedObject private var draft = AccountDraft.shared

    var body: some View {
        AccountBackdrop {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Spacer()
                    AccountLogo()
                    Spacer()
                }
                .padding(.bottom, 18)
                Text(L10n.t("Vítej v Dictu"))
                    .font(.fig(28, .semibold))
                    .frame(maxWidth: .infinity)
                if let email = account.stored?.email {
                    Text(L10n.f("Účet: %@", email))
                        .font(.fig(13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 6)
                }

                Toggle(isOn: $draft.consentGranted) {
                    Text(L10n.t(ConsentText.checkbox))
                        .font(.fig(13, .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .padding(.top, 26)

                Text(L10n.t(ConsentText.info))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
                    .padding(.top, 6)
                Link(L10n.t("Zásady ochrany osobních údajů"), destination: PrivacyContact.policyURL)
                    .font(.fig(12, .medium))
                    .foregroundStyle(Theme.accentDeep)
                    .padding(.leading, 20)
                    .padding(.top, 6)

                Button {
                    account.answerConsent(granted: draft.consentGranted)
                    draft.consentGranted = false
                } label: {
                    Text(L10n.t("Pokračovat"))
                }
                .buttonStyle(ContinueButtonStyle())
                .keyboardShortcut(.defaultAction)
                .padding(.top, 26)
            }
            .frame(width: 400)
            .modifier(AccountCard())
        }
        .onAppear { account.bringWindowForward() }
    }
}

/// Settings → Účet: who is signed in, the marketing consent, sign-out and account deletion.
struct AccountSettingsSection: View {
    @ObservedObject var account: AccountStore
    @ObservedObject private var draft = AccountDraft.shared

    var body: some View {
        if let stored = account.stored {
            signedIn(stored)
        } else {
            Section(L10n.t("Účet Dicta")) {
                Text(account.isRequired ? L10n.t("Nikdo není přihlášený.")
                     : L10n.t("Tato verze Dicta se nepřihlašuje: nemá nastavení účtu (vývojová verze)."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func signedIn(_ stored: StoredSession) -> some View {
        Section(L10n.t("Přihlášení")) {
            LabeledContent(L10n.t("E-mail"), value: stored.email ?? "-")
            if let name = stored.fullName {
                LabeledContent(L10n.t("Jméno"), value: name)
            }
            LabeledContent(L10n.t("Přihlášení přes"), value: AuthProvider.title(of: stored.provider))
        }
        Section(L10n.t("Marketingová sdělení")) {
            Toggle(isOn: Binding(get: { account.marketingConsent }, set: { account.setMarketingConsent($0) })) {
                Text(L10n.t(ConsentText.checkbox))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(account.isSavingConsent)
            Text(L10n.t(ConsentText.info))
                .font(.fig(12))
                .foregroundStyle(.secondary)
            Link(L10n.t("Zásady ochrany osobních údajů"), destination: PrivacyContact.policyURL)
                .font(.fig(12, .medium))
                .foregroundStyle(Theme.accentDeep)
        }
        Section(L10n.t("Odhlášení a smazání")) {
            HStack(spacing: 10) {
                Button(L10n.t("Odhlásit")) { account.signOut() }
                    .buttonStyle(PaletteButtonStyle())
                Spacer()
                Button(account.isDeleting ? L10n.t("Mažu účet…") : L10n.t("Smazat účet…")) { draft.confirmDelete = true }
                    .buttonStyle(.plain)
                    .font(.fig(13, .semibold))
                    .foregroundStyle(Theme.red)
                    .disabled(account.isDeleting)
            }
            Text(L10n.t("Smazání účtu odstraní ze Supabase tvůj účet, profil (e-mail, jméno, verze aplikace, časy přihlášení) a historii souhlasů. Nahrávky, přepisy a nastavení zůstanou v tomto Macu."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = account.settingsMessage {
                Text(message)
                    .font(.fig(12, .medium))
                    .foregroundStyle(.orange)
            }
        }
        .confirmationDialog(L10n.t("Smazat účet Dicta?"), isPresented: $draft.confirmDelete, titleVisibility: .visible) {
            Button(L10n.t("Smazat účet"), role: .destructive) { account.deleteAccount() }
            Button(L10n.t("Zrušit"), role: .cancel) {}
        } message: {
            Text(L10n.t("Účet a historie souhlasů se v Supabase smažou natrvalo. Nahrávky a přepisy v Macu zůstanou. Pro další používání Dicta se budeš muset znovu přihlásit."))
        }
    }
}
