import AppKit
import AuthenticationServices
import Network
import SwiftUI

/// The browser sheet of the sign-in (ASWebAuthenticationSession). It catches the redirect (dictum://auth-callback,
/// or Google's reversed client ID) itself; a dictum:// link opened through Launch Services never reaches it (any web page could open one).
@MainActor
final class WebSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?

    func start(url: URL, callbackScheme: String = SupabaseAuthURL.callbackScheme) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { [weak self] callback, error in
                Task { @MainActor in self?.finish(callback: callback, error: error) }
            }
            session.presentationContextProvider = self
            // Shares the Safari sign-in, so someone already signed in to Google or Microsoft is not asked again.
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                finish(callback: nil, error: AccountError.server(L10n.t("okno přihlášení se neotevřelo")))
            }
        }
    }

    /// "Zrušit" on the sign-in screen: closes the browser sheet and ends the waiting sign-in as cancelled.
    func cancel() {
        let open = session
        finish(callback: nil, error: AccountError.cancelled)
        open?.cancel()
    }

    private func finish(callback: URL?, error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        session = nil
        if let callback {
            continuation.resume(returning: callback)
        } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
            continuation.resume(throwing: AccountError.cancelled)
        } else {
            continuation.resume(throwing: error ?? AccountError.cancelled)
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first { $0.canBecomeMain } ?? NSWindow()
    }
}

/// The Dictum account: who is signed in, the session tokens, and the marketing consent.
///
/// The refresh token (with the user's id and e-mail) is kept in the Keychain, read off the main thread at launch;
/// the access token lives in memory only and is refreshed when it expires or a request answers 401. Without network
/// the stored session is enough: the app never waits for Supabase. Only an answer that the refresh token is no longer
/// valid signs the user out.
@MainActor
final class AccountStore: ObservableObject {
    static let shared = AccountStore()

    @Published private(set) var session: AccountGate.SessionState = .unknown
    @Published private(set) var stored: StoredSession?
    /// The provider whose sign-in is under way (its button shows progress, the others wait).
    @Published private(set) var signingIn: AuthProvider?
    /// The sign-in buttons: the providers switched on in Supabase. nil while the first answer is awaited (the screen
    /// waits briefly instead of showing buttons that then vanish); later launches start from the last answer.
    @Published private(set) var shownProviders: [AuthProvider]?
    @Published var errorMessage: String?
    /// A neutral note on the sign-in screen, e.g. after the account was deleted.
    @Published var notice: String?
    @Published private(set) var isOnline = true
    @Published private(set) var marketingConsent = false
    @Published private(set) var isSavingConsent = false
    @Published var settingsMessage: String?
    @Published private(set) var isDeleting = false
    /// The stored session could not be read (a locked Keychain at login, a denied or cancelled prompt). The window
    /// then offers "Zkusit znovu" instead of the sign-in screen, which would start a second session.
    @Published private(set) var keychainUnavailable = false

    let config: SupabaseConfig?
    /// Whether this process needs a signed-in user (see `AccountGate.isRequired`).
    let isRequired: Bool
    /// Set by the app model: true while a meeting records or dictation runs. Network calls of the launch wait.
    var isBusy: () -> Bool = { false }

    private let environment: [String: String]
    private let arguments: [String]
    private var accessToken: String?
    private var accessExpiry = Date.distantPast
    private var refreshTask: Task<Void, Error>?
    /// The consent flush under way; one at a time, so no answer is sent twice and the profile ends with the last one.
    private var flushTask: Task<Bool, Never>?
    /// Bumped by every sign-in and sign-out: a refresh answered after the session changed is dropped, so a sign-out
    /// is never undone by a refresh that was still on the way.
    private var sessionGeneration = 0
    /// Bumped by every consent answer: a profile read sent before it never overwrites it.
    private var consentRevision = 0
    /// Bumped by every sign-in and by "Zrušit": a sign-in that was cancelled ends quietly.
    private var signInAttempt = 0
    private let web = WebSignIn()
    private let monitor = NWPathMonitor()
    private var launchTouched = false
    private var activated = false
    private var isLoading = false
    private var retryScheduled = false
    private var idleFlushWaiting = false
    private var providersTask: Task<Void, Never>?
    /// Render harness: no network.
    private var isPreview = false

    private static let consentDefaultsKey = "accountConsent"
    private static let pendingDefaultsKey = "accountPendingConsent"
    private static let providersDefaultsKey = "accountProviders"

    private let bundled: Bool

    init(config: SupabaseConfig? = SupabaseConfig.current,
         bundled: Bool = AccountGate.isBundled,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         arguments: [String] = CommandLine.arguments) {
        self.config = config
        self.bundled = bundled
        self.environment = environment
        self.arguments = arguments
        isRequired = AccountGate.isRequired(configured: config != nil, bundled: bundled, environment: environment,
                                            arguments: arguments)
        let remembered = (UserDefaults.standard.stringArray(forKey: Self.providersDefaultsKey) ?? [])
            .compactMap(AuthProvider.init(rawValue:))
        shownProviders = remembered.isEmpty ? nil : remembered
    }

    /// Starts the Keychain read and the network watch, once, when the main window first shows. Not in `init`: the
    /// store also exists in runs that never open a window (the command-line previews of DictumApp), and those must
    /// not read the Keychain.
    func activate() {
        guard isRequired, !activated else { return }
        activated = true
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "dictum.account.network", qos: .utility))
        // A Keychain locked at a login launch opens once the user is back at the Mac.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.keychainUnavailable else { return }
                await self.load()
            }
        }
        Task { await load() }
    }

    /// Back online: consent answers waiting on this Mac go out now, not at the next launch (a withdrawal must take
    /// effect without delay). A running recording or dictation goes first.
    private func networkChanged(online: Bool) {
        let cameOnline = online && !isOnline
        isOnline = online
        if cameOnline { flushWhenIdle() }
        if cameOnline, session == .signedOut { refreshProviders() }
    }

    /// Asks Supabase which providers are switched on, when the sign-in screen shows and when the network comes back
    /// meanwhile. Without an answer within 3 s (or at all) the screen shows every provider.
    func refreshProviders() {
        guard let config, !isPreview, providersTask == nil else { return }
        providersTask = Task {
            defer { providersTask = nil }
            let fallback = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, shownProviders == nil { shownProviders = AuthProvider.allCases }
            }
            defer { fallback.cancel() }
            guard let answer = try? await Self.send(SupabaseRequest.settings(config: config)), answer.1 == 200,
                  let enabled = AuthSettings.enabledProviders(answer.0) else {
                if shownProviders == nil { shownProviders = AuthProvider.allCases }
                Diagnostics.log("účet", "zapnuté způsoby přihlášení nezjištěny, nabízím všechny")
                return
            }
            let shown = AuthSettings.shownProviders(enabled: enabled)
            shownProviders = shown
            UserDefaults.standard.set(shown.map(\.rawValue), forKey: Self.providersDefaultsKey)
        }
    }

    private func flushWhenIdle() {
        guard let userID = stored?.userID, Self.hasPending(for: userID), !idleFlushWaiting else { return }
        idleFlushWaiting = true
        Task {
            defer { idleFlushWaiting = false }
            while isBusy() { try? await Task.sleep(for: .seconds(30)) }
            await flushPendingConsent()
        }
    }

    /// Brings the sign-in or consent window to the front with a Dock icon. Until the app model starts (after
    /// sign-in) Dictum is still a menu bar accessory, whose window may open behind others.
    func bringWindowForward() {
        guard isRequired else { return }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain && $0.isVisible }?.makeKeyAndOrderFront(nil)
    }

    /// "Zkusit znovu" when the Keychain could not be read: reads it again, a password prompt included.
    func retryKeychain() {
        Task { await load(force: true) }
    }

    /// What the main window shows. `busy`: a recording or dictation runs (a sign-out then waits for its end).
    func decision(busy: Bool) -> AccountGate.Decision {
        AccountGate.decide(configured: config != nil, bundled: bundled, environment: environment, arguments: arguments,
                           session: session, busy: busy)
    }

    /// Whether recording and dictation may start now.
    var allowsUse: Bool {
        if case .open = decision(busy: false) { return true }
        return false
    }

    // MARK: - Launch

    /// Reads the stored session from the Keychain (off the main thread). With a session the app opens at once,
    /// online or not; the profile is updated in the background.
    /// Only "nothing stored" (or an unreadable value) means signed out. A failed read keeps the state unknown and is
    /// tried again: showing the sign-in screen would start a second session and leave the first one valid.
    private func load(force: Bool = false) async {
        guard session == .unknown, !isLoading else { return }
        isLoading = true
        let lookup = await Keychain.read(account: StoredSession.keychainAccount, force: force)
        isLoading = false
        guard session == .unknown else { return }
        let raw: String?
        switch lookup {
        case .failed:
            keychainUnavailable = true
            Diagnostics.log("účet", "přihlášení nelze načíst z Klíčenky, zkusím znovu")
            scheduleKeychainRetry()
            return
        case .notStored: raw = nil
        case .found(let value): raw = value
        }
        keychainUnavailable = false
        guard let saved = StoredSession.decode(raw) else {
            session = .signedOut
            return
        }
        stored = saved
        let answer = localConsent(for: saved.userID)
        marketingConsent = answer?.granted ?? false
        session = .signedIn(consentAnswered: ConsentText.isAnswered(answer))
        touchOnLaunch()
    }

    /// The Keychain throttles a failed item for a minute; read it again after that.
    private func scheduleKeychainRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(65))
            retryScheduled = false
            if keychainUnavailable { await load() }
        }
    }

    /// Once per launch: last_seen_at and app_version on the profile, pending consent answers sent, and the consent
    /// read back (it may have been answered on another Mac). Never while recording; failures are only logged.
    private func touchOnLaunch() {
        guard !launchTouched, stored != nil else { return }
        launchTouched = true
        Task {
            try? await Task.sleep(for: .seconds(5))
            // No cap: these calls never run during a recording, however long it takes.
            while isBusy() { try? await Task.sleep(for: .seconds(60)) }
            guard stored != nil else { return }
            do {
                try await upsertProfile()
                await flushPendingConsent()
                try await syncConsentFromServer()
                Diagnostics.log("účet", "profil aktualizován")
            } catch {
                Diagnostics.log("účet", "aktualizace profilu při spuštění selhala: \(Self.logText(error))")
            }
        }
    }

    // MARK: - Sign-in

    func signIn(with provider: AuthProvider) {
        guard let config, signingIn == nil else { return }
        errorMessage = nil
        notice = nil
        signingIn = provider
        signInAttempt += 1
        let attempt = signInAttempt
        Task {
            defer { if signInAttempt == attempt { signingIn = nil } }
            do {
                try await checkProviderEnabled(provider, config: config)
                guard signInAttempt == attempt else { throw AccountError.cancelled }
                NSApp.activate(ignoringOtherApps: true)
                let signedIn: SupabaseSession
                if provider == .google, let clientID = config.googleClientID {
                    signedIn = try await signInWithGoogle(config: config, clientID: clientID, attempt: attempt)
                } else {
                    signedIn = try await signInThroughSupabase(provider, config: config, attempt: attempt)
                }
                guard signInAttempt == attempt else { throw AccountError.cancelled }
                await completeSignIn(signedIn, provider: provider)
            } catch AccountError.cancelled {
                Diagnostics.log("účet", "přihlášení přes \(provider.rawValue) zrušeno")
            } catch {
                guard signInAttempt == attempt else { return } // cancelled meanwhile
                // Offline, the orange notice of the screen already says the same.
                let offline = AccountError.isOffline(error) || (error as? AccountError) == .offline
                if !(offline && !isOnline) { errorMessage = Self.message(for: error) }
                Diagnostics.log("účet", "přihlášení přes \(provider.rawValue) selhalo: \(Self.logText(error))")
            }
        }
    }

    /// The web sign-in of Supabase: its page sends the user to the provider and back to dictum://auth-callback.
    private func signInThroughSupabase(_ provider: AuthProvider, config: SupabaseConfig, attempt: Int) async throws -> SupabaseSession {
        let verifier = PKCE.verifier()
        let url = SupabaseAuthURL.authorize(config: config, provider: provider, challenge: PKCE.challenge(for: verifier))
        let callback = try await web.start(url: url)
        guard signInAttempt == attempt else { throw AccountError.cancelled }
        switch AuthCallback.parse(callback) {
        case .error(let message)?:
            throw AccountError.from(message: message, provider: provider)
        case .code(let code)?:
            let (data, status) = try await Self.send(SupabaseRequest.exchangeCode(config: config, code: code, verifier: verifier))
            guard signInAttempt == attempt else { throw AccountError.cancelled }
            guard (200..<300).contains(status), let signedIn = SupabaseSession.decode(data) else {
                let message = AccountError.serverMessage(data).message ?? "HTTP \(status)"
                throw AccountError.from(message: message, provider: provider)
            }
            return signedIn
        case nil:
            throw AccountError.server(L10n.t("chybí kód přihlášení"))
        }
    }

    /// Google directly (`GoogleDirect`): the code for Google's ID token, the ID token for a Supabase session.
    private func signInWithGoogle(config: SupabaseConfig, clientID: String, attempt: Int) async throws -> SupabaseSession {
        let verifier = PKCE.verifier()
        let state = PKCE.verifier()
        let nonce = PKCE.verifier()
        let url = GoogleDirect.authorize(clientID: clientID, challenge: PKCE.challenge(for: verifier), state: state,
                                         hashedNonce: GoogleDirect.hashedNonce(nonce))
        let callback = try await web.start(url: url, callbackScheme: GoogleDirect.callbackScheme(clientID: clientID))
        guard signInAttempt == attempt else { throw AccountError.cancelled }
        switch GoogleDirect.parse(callback, clientID: clientID, state: state) {
        case .error(let message)?:
            throw AccountError.from(message: message, provider: .google)
        case .wrongState?:
            throw AccountError.server(L10n.t("odpověď nepatří k tomuto přihlášení"))
        case nil:
            throw AccountError.server(L10n.t("chybí kód přihlášení"))
        case .code(let code)?:
            let (tokens, tokenStatus) = try await Self.send(GoogleDirect.tokenRequest(clientID: clientID, code: code, verifier: verifier))
            guard signInAttempt == attempt else { throw AccountError.cancelled }
            guard (200..<300).contains(tokenStatus), let idToken = GoogleDirect.idToken(tokens) else {
                let message = AccountError.serverMessage(tokens).message ?? AccountError.serverMessage(tokens).code
                throw AccountError.from(message: message ?? "Google HTTP \(tokenStatus)", provider: .google)
            }
            let (data, status) = try await Self.send(SupabaseRequest.signInWithIDToken(config: config, idToken: idToken, nonce: nonce))
            guard signInAttempt == attempt else { throw AccountError.cancelled }
            guard (200..<300).contains(status), let signedIn = SupabaseSession.decode(data) else {
                let answer = AccountError.serverMessage(data)
                if answer.code == "provider_disabled" { throw AccountError.providerDisabled(AuthProvider.google.title) }
                throw AccountError.from(message: answer.message ?? "HTTP \(status)", provider: .google)
            }
            return signedIn
        }
    }

    /// "Zrušit" while a sign-in waits: the browser sheet closes and the buttons work again. A late answer of the
    /// cancelled sign-in is dropped.
    func cancelSignIn() {
        guard let provider = signingIn else { return }
        signInAttempt += 1
        signingIn = nil
        web.cancel()
        Diagnostics.log("účet", "přihlášení přes \(provider.rawValue) zrušeno uživatelem")
    }

    /// A dictum:// URL opened by macOS. Ignored: the browser sheet catches the sign-in callback itself, and a link
    /// any web page can open must not cancel or feed a sign-in.
    func handleOpenedURL(_ url: URL) {
        Diagnostics.log("účet", SupabaseAuthURL.isCallback(url)
                        ? "zpětný odkaz přihlášení z jiné aplikace ignorován" : "neznámý odkaz dictum:// ignorován")
    }

    /// Asks Supabase which providers are on, so a switched-off one gets a clear message instead of a JSON page in the
    /// browser sheet. A failed check (other than no network) lets the sign-in try anyway.
    private func checkProviderEnabled(_ provider: AuthProvider, config: SupabaseConfig) async throws {
        do {
            let (data, status) = try await Self.send(SupabaseRequest.settings(config: config))
            if status == 200, let enabled = AuthSettings.enabledProviders(data), !enabled.contains(provider.rawValue) {
                throw AccountError.providerDisabled(provider.title)
            }
        } catch let error as AccountError {
            throw error
        } catch {
            if AccountError.isOffline(error) { throw AccountError.offline }
        }
    }

    /// Answers this user left unsent on this Mac (e.g. a withdrawal made offline before a sign-out) go out first;
    /// then the server's consent is compared with the local one, so neither the consent screen nor the Settings
    /// toggle relies on a stale answer.
    private func completeSignIn(_ signedIn: SupabaseSession, provider: AuthProvider) async {
        sessionGeneration += 1
        adopt(signedIn, received: Date())
        let userID = signedIn.user.id
        var answer = localConsent(for: userID)
        launchTouched = true // the sign-in is this launch's visit
        do {
            try await upsertProfile()
            await flushPendingConsent()
            let revision = consentRevision
            let row = try await fetchProfile()
            if revision == consentRevision, stored?.userID == userID {
                answer = ConsentSync.resolve(local: localConsent(for: userID), server: row,
                                             hasPending: Self.hasPending(for: userID))
                saveLocalConsent(answer, for: userID)
            }
        } catch {
            Diagnostics.log("účet", "profil po přihlášení neuložen: \(Self.logText(error))")
        }
        guard stored?.userID == userID else { return }
        marketingConsent = answer?.granted ?? false
        session = .signedIn(consentAnswered: ConsentText.isAnswered(answer))
        Diagnostics.log("účet", "přihlášen přes \(provider.rawValue)")
    }

    // MARK: - Consent

    /// The answer of the consent screen after the first sign-in: saved with or without the tick.
    func answerConsent(granted: Bool) {
        guard let stored else { return }
        recordConsent(granted, userID: stored.userID)
        session = .signedIn(consentAnswered: true)
        Task { await flushPendingConsent() }
    }

    /// The toggle in Settings → Účet. Every change is logged; turning it off is a withdrawal.
    func setMarketingConsent(_ granted: Bool) {
        guard let stored, granted != marketingConsent else { return }
        recordConsent(granted, userID: stored.userID)
        settingsMessage = nil
        isSavingConsent = true
        Task {
            let sent = await flushPendingConsent()
            isSavingConsent = false
            if !sent { settingsMessage = L10n.t("Změna je uložená v Macu a odešle se, až bude připojení.") }
        }
    }

    private func recordConsent(_ granted: Bool, userID: String) {
        consentRevision += 1
        marketingConsent = granted
        saveLocalConsent(LocalConsent(granted: granted, textVersion: ConsentText.version), for: userID)
        var pending = Self.pendingConsents()
        pending.append(PendingConsent(userID: userID, granted: granted, at: Date(), textVersion: ConsentText.version,
                                      textShown: ConsentText.shown(), appVersion: UpdateChecker.currentVersion))
        Self.savePending(pending)
    }

    /// Sends the waiting consent answers of the signed-in user, one flush at a time: a caller that finds one running
    /// waits for it and starts another only when answers arrived meanwhile. Returns false when something is still
    /// waiting.
    @discardableResult
    private func flushPendingConsent() async -> Bool {
        while let running = flushTask {
            guard await running.value else { return false }
            guard let userID = stored?.userID, Self.hasPending(for: userID) else { return true }
        }
        let task = Task { () -> Bool in
            let sent = await self.performFlush()
            self.flushTask = nil // before any waiter resumes, so it never waits on a finished run again
            return sent
        }
        flushTask = task
        return await task.value
    }

    /// The answers in order: the profile first (an idempotent upsert), then the history row.
    private func performFlush() async -> Bool {
        guard let config, let userID = stored?.userID else { return false }
        while stored?.userID == userID, let next = Self.pendingConsents().first(where: { $0.userID == userID }) {
            do {
                _ = try await authorized { token in
                    SupabaseRequest.upsertProfile(config: config, row: AccountPayload.consentProfile(next), accessToken: token)
                }
                _ = try await authorized { token in
                    SupabaseRequest.insertConsentLog(config: config, row: AccountPayload.consentLog(next), accessToken: token)
                }
                Self.savePending(Self.pendingConsents().filter { $0 != next })
                Diagnostics.log("účet", "souhlas uložen (\(next.granted ? "udělen" : "neudělen/odvolán"))")
            } catch {
                Diagnostics.log("účet", "souhlas zatím neodeslán: \(Self.logText(error))")
                return false
            }
        }
        return stored?.userID == userID
    }

    /// Reads the consent back from the profile once nothing waits to be sent: a change made on another Mac or
    /// through the unsubscribe link of an e-mail then shows in Settings here as well.
    private func syncConsentFromServer() async throws {
        guard let userID = stored?.userID, !Self.hasPending(for: userID) else { return }
        let revision = consentRevision
        let row = try await fetchProfile()
        guard revision == consentRevision, stored?.userID == userID, !Self.hasPending(for: userID) else { return }
        let local = localConsent(for: userID)
        let known = ConsentSync.resolve(local: local, server: row, hasPending: false)
        guard known != local else { return }
        saveLocalConsent(known, for: userID)
        marketingConsent = known?.granted ?? false
        session = .signedIn(consentAnswered: ConsentText.isAnswered(known))
        Diagnostics.log("účet", "souhlas převzat ze serveru")
    }

    private static func hasPending(for userID: String) -> Bool {
        pendingConsents().contains { $0.userID == userID }
    }

    private func localConsent(for userID: String) -> LocalConsent? {
        guard let data = UserDefaults.standard.data(forKey: Self.consentDefaultsKey),
              let all = try? JSONDecoder().decode([String: LocalConsent].self, from: data) else { return nil }
        return all[userID]
    }

    private func saveLocalConsent(_ consent: LocalConsent?, for userID: String) {
        var all = UserDefaults.standard.data(forKey: Self.consentDefaultsKey)
            .flatMap { try? JSONDecoder().decode([String: LocalConsent].self, from: $0) } ?? [:]
        all[userID] = consent
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: Self.consentDefaultsKey)
    }

    private static func pendingConsents() -> [PendingConsent] {
        UserDefaults.standard.data(forKey: pendingDefaultsKey)
            .flatMap { try? JSONDecoder().decode([PendingConsent].self, from: $0) } ?? []
    }

    private static func savePending(_ pending: [PendingConsent]) {
        if pending.isEmpty {
            UserDefaults.standard.removeObject(forKey: pendingDefaultsKey)
        } else {
            UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: pendingDefaultsKey)
        }
    }

    // MARK: - Sign-out and deletion

    /// Settings → Odhlásit: forgets the session on this Mac (the Keychain item too) and shows the sign-in screen.
    /// Supabase is told in the background; without network the session simply ends here.
    func signOut() {
        if let config, let refreshToken = stored?.refreshToken {
            let token = SupabaseSession.isExpired(expiry: accessExpiry, now: Date()) ? nil : accessToken
            Task.detached(priority: .utility) {
                await Self.logoutOnServer(config: config, accessToken: token, refreshToken: refreshToken)
            }
        }
        Diagnostics.log("účet", "odhlášen")
        clearSession()
    }

    /// Ends the session on the server too, so the refresh token just removed from the Keychain stops working there.
    /// Without a valid access token it first gets one with the refresh token. Failures are ignored.
    private nonisolated static func logoutOnServer(config: SupabaseConfig, accessToken: String?, refreshToken: String) async {
        var token = accessToken
        if token == nil,
           let (data, status) = try? await send(SupabaseRequest.refresh(config: config, refreshToken: refreshToken)),
           (200..<300).contains(status) {
            token = SupabaseSession.decode(data)?.access_token
        }
        guard let token else { return }
        _ = try? await send(SupabaseRequest.logout(config: config, accessToken: token))
    }

    /// Settings → Smazat účet: deletes the account with its profile and consent history in Supabase (cascade), then
    /// signs out. Recordings and transcripts on the Mac stay.
    func deleteAccount() {
        guard let config, let userID = stored?.userID, !isDeleting else { return }
        isDeleting = true
        settingsMessage = nil
        Task {
            defer { isDeleting = false }
            do {
                _ = try await authorized { token in SupabaseRequest.deleteAccount(config: config, accessToken: token) }
                // The profile and consent history are gone with the account: nothing left to send.
                Self.savePending(ConsentSync.pendingAfterSignOut(Self.pendingConsents(), userID: userID, deleted: true))
                saveLocalConsent(nil, for: userID)
                Diagnostics.log("účet", "účet smazán")
                clearSession()
                notice = L10n.t("Účet je smazaný. Nahrávky a přepisy zůstaly v tomto Macu.")
            } catch {
                var shown = error
                if case AccountError.server(let text) = error { shown = AccountError.deleteFailed(text) }
                settingsMessage = Self.message(for: shown, signedIn: true)
                Diagnostics.log("účet", "smazání účtu selhalo: \(Self.logText(error))")
            }
        }
    }

    /// Unsent consent answers stay queued under the user's id (see `ConsentSync.pendingAfterSignOut`).
    private func clearSession() {
        sessionGeneration += 1
        Keychain.delete(account: StoredSession.keychainAccount)
        accessToken = nil
        accessExpiry = .distantPast
        stored = nil
        marketingConsent = false
        settingsMessage = nil
        session = .signedOut
    }

    // MARK: - Tokens and requests

    private func adopt(_ signedIn: SupabaseSession, received: Date) {
        accessToken = signedIn.access_token
        accessExpiry = signedIn.expiry(received: received)
        var next = StoredSession(session: signedIn)
        // A refresh answer may leave out the name; keep the one known.
        if next.fullName == nil { next.fullName = stored?.fullName }
        if next.provider == nil { next.provider = stored?.provider }
        stored = next
        // Refresh tokens rotate: the new one must replace the old in the Keychain.
        if let encoded = next.encoded() { Keychain.save(encoded, account: StoredSession.keychainAccount) }
    }

    private func validAccessToken() async throws -> String {
        if let accessToken, !SupabaseSession.isExpired(expiry: accessExpiry, now: Date()) { return accessToken }
        try await refreshSession()
        guard let accessToken else { throw AccountError.signedOut }
        return accessToken
    }

    /// One refresh at a time: a rotated refresh token used twice would end the session.
    private func refreshSession() async throws {
        if let refreshTask { return try await refreshTask.value }
        let task = Task { try await performRefresh() }
        refreshTask = task
        defer { refreshTask = nil }
        try await task.value
    }

    private func performRefresh() async throws {
        guard let config, let current = stored else { throw AccountError.signedOut }
        let generation = sessionGeneration
        let (data, status) = try await Self.send(SupabaseRequest.refresh(config: config, refreshToken: current.refreshToken))
        // Signed out (or in as someone else) while the request was on the way: the answer must not bring the old
        // session back into the Keychain.
        guard generation == sessionGeneration, stored?.userID == current.userID else {
            Diagnostics.log("účet", "obnovení přihlášení po odhlášení zahozeno")
            throw AccountError.signedOut
        }
        if (200..<300).contains(status), let refreshed = SupabaseSession.decode(data) {
            adopt(refreshed, received: Date())
            return
        }
        if AccountError.isInvalidRefresh(status: status, data: data) {
            Diagnostics.log("účet", "obnovení přihlášení odmítnuto (HTTP \(status)), odhlašuji")
            clearSession()
            errorMessage = AccountError.sessionExpired.errorDescription
            throw AccountError.sessionExpired
        }
        throw AccountError.server(AccountError.serverMessage(data).message ?? "HTTP \(status)")
    }

    /// A request with the user's access token; on 401 the token is refreshed and the request sent once more.
    private func authorized(_ build: (String) -> URLRequest) async throws -> Data {
        var (data, status) = try await Self.send(build(try await validAccessToken()))
        if status == 401 {
            accessExpiry = .distantPast
            (data, status) = try await Self.send(build(try await validAccessToken()))
        }
        guard (200..<300).contains(status) else {
            throw AccountError.server(AccountError.serverMessage(data).message ?? "HTTP \(status)")
        }
        return data
    }

    private func upsertProfile() async throws {
        guard let config, let stored else { throw AccountError.signedOut }
        let row = AccountPayload.profile(userID: stored.userID, fullName: stored.fullName,
                                         appVersion: UpdateChecker.currentVersion, now: Date())
        _ = try await authorized { token in SupabaseRequest.upsertProfile(config: config, row: row, accessToken: token) }
    }

    private func fetchProfile() async throws -> ProfileRow? {
        guard let config, let userID = stored?.userID else { throw AccountError.signedOut }
        let data = try await authorized { token in
            SupabaseRequest.fetchProfile(config: config, userID: userID, accessToken: token)
        }
        return (try? JSONDecoder().decode([ProfileRow].self, from: data))?.first
    }

    private nonisolated static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func message(for error: Error, signedIn: Bool = false) -> String {
        if AccountError.isOffline(error) {
            return (signedIn ? AccountError.noNetwork : AccountError.offline).errorDescription ?? ""
        }
        if let error = error as? AccountError {
            if error == .offline, signedIn { return AccountError.noNetwork.errorDescription ?? "" }
            return error.errorDescription ?? ""
        }
        return error.localizedDescription
    }

    /// For the diagnostics log: the kind of error, never a token or an e-mail.
    private static func logText(_ error: Error) -> String {
        if let error = error as? URLError { return "síť \(error.code.rawValue)" }
        if let error = error as? AccountError {
            switch error {
            case .server(let text): return "server: " + String(text.prefix(120))
            default: return "\(error)"
            }
        }
        return String(describing: type(of: error))
    }

    // MARK: - Render harness

    /// Render harness only: shows a made-up state without reading or writing anything.
    func preview(stored: StoredSession?, consent: Bool = false, signingIn: AuthProvider? = nil, error: String? = nil,
                 online: Bool = true, keychainUnavailable: Bool = false) {
        isPreview = true
        shownProviders = AuthProvider.allCases
        self.keychainUnavailable = keychainUnavailable
        self.stored = stored
        marketingConsent = consent
        self.signingIn = signingIn
        errorMessage = error
        isOnline = online
        session = stored == nil ? .signedOut : .signedIn(consentAnswered: true)
    }
}
