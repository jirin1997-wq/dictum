import CryptoKit
import Foundation

// Dictum account: sign-in through Supabase Auth (Google, Microsoft, Facebook) and the marketing consent.
//
// Only the e-mail, name, sign-in provider, app version, sign-in times and the consent (with its history) are stored
// in Supabase. Recordings and transcripts never leave the Mac. This file holds the pure parts (configuration, PKCE,
// URLs, callback and session parsing, request building, the gate decision); `AccountStore` runs the flow.

// MARK: - Privacy constants

/// Who runs the service and how to reach them. Not known yet: the placeholders are filled in here, in
/// docs/OCHRANA-UDAJU.md and nowhere else.
enum PrivacyContact {
    static let controller = "[SPRÁVCE]"
    static let email = "[KONTAKTNÍ E-MAIL]"
    /// The privacy policy shown next to the consent checkbox.
    static let policyURL = URL(string: "https://github.com/jirin1997-wq/dictum/blob/main/docs/OCHRANA-UDAJU.md")!
}

/// The marketing consent exactly as shown. A change of wording needs a new `version`, so the consent log says which
/// text each answer was given to.
enum ConsentText {
    static let version = "marketing-2026-12-04"
    static let checkbox = "Souhlasím se zasíláním marketingových sdělení o Dictu a souvisejících službách e-mailem."
    static let info = "Nepovinné, Dictum funguje i bez souhlasu. Souhlas můžeš kdykoli odvolat v Nastavení → Účet nebo odkazem v každém e-mailu."

    /// The text the user saw, in the UI language, as written to the consent log.
    static func shown() -> String {
        L10n.t(checkbox) + "\n" + L10n.t(info)
    }

    /// Whether a stored answer still counts. A consent given to an older wording is asked for again (the privacy
    /// policy promises that); a refusal or withdrawal needs no new question.
    static func isAnswered(_ answer: LocalConsent?, current: String = version) -> Bool {
        guard let answer else { return false }
        return !answer.granted || answer.textVersion == current
    }
}

// MARK: - Configuration

/// Supabase project URL and publishable key from Info.plist (DictumSupabaseURL, DictumSupabaseKey). Both are public
/// values. Without them (a development build) sign-in is not required.
struct SupabaseConfig: Equatable {
    let url: URL
    let key: String

    static let urlInfoKey = "DictumSupabaseURL"
    static let keyInfoKey = "DictumSupabaseKey"

    static func from(info: [String: Any]?) -> SupabaseConfig? {
        guard let raw = (info?[urlInfoKey] as? String)?.trimmingCharacters(in: .whitespaces),
              let key = (info?[keyInfoKey] as? String)?.trimmingCharacters(in: .whitespaces), !key.isEmpty,
              let url = URL(string: raw.hasSuffix("/") ? String(raw.dropLast()) : raw),
              url.scheme == "https", url.host != nil else { return nil }
        return SupabaseConfig(url: url, key: key)
    }

    static let current: SupabaseConfig? = from(info: Bundle.main.infoDictionary)
}

// MARK: - Providers

enum AuthProvider: String, CaseIterable, Identifiable, Codable {
    case google, azure, facebook

    var id: String { rawValue }

    /// The name people know (Supabase calls Microsoft "azure").
    var title: String {
        switch self {
        case .google: "Google"
        case .azure: "Microsoft"
        case .facebook: "Facebook"
        }
    }

    /// Scopes asked for besides the provider's defaults. Microsoft gives no e-mail without "email".
    var scopes: String? {
        switch self {
        case .google: nil
        case .azure: "email openid profile"
        case .facebook: "email public_profile"
        }
    }

    /// From the provider name Supabase stores (app_metadata.provider).
    static func title(of raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "-" }
        return AuthProvider(rawValue: raw)?.title ?? raw.capitalized
    }
}

// MARK: - PKCE

/// Proof Key for Code Exchange (RFC 7636): the code from the callback can only be exchanged with the verifier that
/// never left the app.
enum PKCE {
    /// 64 random bytes as base64url: 86 characters from the unreserved alphabet (RFC 7636 allows 43 to 128).
    static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return base64URL(Data(bytes))
    }

    /// BASE64URL(SHA256(verifier)), the "S256" method.
    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The characters RFC 7636 allows in a verifier.
    static func isValidVerifier(_ value: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return (43...128).contains(value.count) && value.unicodeScalars.allSatisfy(allowed.contains)
    }
}

// MARK: - URLs and callback

enum SupabaseAuthURL {
    static let callbackScheme = "dictum"
    static let redirect = "dictum://auth-callback"

    /// The page that sends the user to the provider and back to `redirect` with ?code=.
    static func authorize(config: SupabaseConfig, provider: AuthProvider, challenge: String) -> URL {
        var components = URLComponents(url: config.url.appendingPathComponent("auth/v1/authorize"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "provider", value: provider.rawValue),
            URLQueryItem(name: "redirect_to", value: redirect),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "s256")
        ]
        if let scopes = provider.scopes { items.append(URLQueryItem(name: "scopes", value: scopes)) }
        components.queryItems = items
        // URLComponents leaves "+" alone, which a server reads as a space; spaces become %20 already.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    /// Whether a URL opened by macOS is a sign-in callback (and not some other dictum:// link).
    static func isCallback(_ url: URL) -> Bool {
        url.scheme?.lowercased() == callbackScheme && url.host?.lowercased() == "auth-callback"
    }
}

/// What the provider sent back to dictum://auth-callback.
enum AuthCallback: Equatable {
    case code(String)
    case error(String)

    /// Reads ?code= or ?error=/error_description=, from the query or from the fragment (Supabase puts errors of
    /// some flows after "#").
    static func parse(_ url: URL) -> AuthCallback? {
        guard SupabaseAuthURL.isCallback(url) else { return nil }
        var items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedFragment,
           var fragmentComponents = URLComponents(string: "dictum://auth-callback") {
            // Still percent-encoded, as a query must be; an invalid fragment is skipped, never a crash.
            if fragment.allSatisfy({ $0.isASCII && !$0.isWhitespace }) {
                fragmentComponents.percentEncodedQuery = fragment
                items += fragmentComponents.queryItems ?? []
            }
        }
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0.replacingOccurrences(of: "+", with: " ") }
        }
        if let description = value("error_description") ?? value("error") { return .error(description) }
        if let code = value("code") { return .code(code) }
        return nil
    }
}

// MARK: - Session

/// The answer of /auth/v1/token: the session of the signed-in user.
struct SupabaseSession: Decodable, Equatable {
    struct User: Decodable, Equatable {
        struct Metadata: Decodable, Equatable {
            let full_name: String?
            let name: String?
            let avatar_url: String?
        }
        struct AppMetadata: Decodable, Equatable {
            let provider: String?
        }
        let id: String
        let email: String?
        let user_metadata: Metadata?
        let app_metadata: AppMetadata?
    }

    let access_token: String
    let refresh_token: String
    let expires_in: Double?
    let expires_at: Double?
    let user: User

    /// When the access token stops working: expires_at when sent, else `received` + expires_in, else an hour.
    func expiry(received: Date) -> Date {
        if let expires_at { return Date(timeIntervalSince1970: expires_at) }
        return received.addingTimeInterval(expires_in ?? 3600)
    }

    var fullName: String? {
        let name = user.user_metadata?.full_name ?? user.user_metadata?.name
        return name.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
    }

    static func decode(_ data: Data) -> SupabaseSession? {
        try? JSONDecoder().decode(SupabaseSession.self, from: data)
    }

    /// Refreshes a minute early, so a request never goes out with a token that dies on the way.
    static func isExpired(expiry: Date, now: Date, leeway: TimeInterval = 60) -> Bool {
        now.addingTimeInterval(leeway) >= expiry
    }
}

/// What the Keychain keeps between launches: the refresh token and who it belongs to. The access token lives in
/// memory only.
struct StoredSession: Codable, Equatable {
    var refreshToken: String
    var userID: String
    var email: String?
    var provider: String?
    var fullName: String?

    static let keychainAccount = "supabase-session"

    init(refreshToken: String, userID: String, email: String?, provider: String?, fullName: String?) {
        self.refreshToken = refreshToken
        self.userID = userID
        self.email = email
        self.provider = provider
        self.fullName = fullName
    }

    init(session: SupabaseSession) {
        self.init(refreshToken: session.refresh_token, userID: session.user.id, email: session.user.email,
                  provider: session.user.app_metadata?.provider, fullName: session.fullName)
    }

    func encoded() -> String? {
        (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func decode(_ text: String?) -> StoredSession? {
        guard let data = text?.data(using: .utf8),
              let session = try? JSONDecoder().decode(StoredSession.self, from: data),
              !session.refreshToken.isEmpty, !session.userID.isEmpty else { return nil }
        return session
    }
}

/// The row of public.profiles the app reads back.
struct ProfileRow: Decodable, Equatable {
    let marketing_consent: Bool?
    let consent_text_version: String?
    let email: String?
    let provider: String?
    let full_name: String?
}

/// The consent answer as kept on this Mac, by user id: whether the consent screen was answered, and the answer the
/// Settings toggle shows.
struct LocalConsent: Codable, Equatable {
    var granted: Bool
    var textVersion: String
}

/// A consent answer that could not be saved yet (offline): sent as soon as the user is online and signed in, with
/// its original time.
struct PendingConsent: Codable, Equatable {
    var userID: String
    var granted: Bool
    var at: Date
    var textVersion: String
    var textShown: String
    var appVersion: String
}

/// Rules for the queue of unsent consent answers and for the consent this Mac shows.
enum ConsentSync {
    /// The queue after the user leaves this Mac. A sign-out or an expired session keeps the user's answers: they are
    /// keyed by user id and sent at that user's next sign-in, so a withdrawal made offline is never lost. Only a
    /// deleted account drops them (its profile and history are gone on the server).
    static func pendingAfterSignOut(_ pending: [PendingConsent], userID: String, deleted: Bool) -> [PendingConsent] {
        deleted ? pending.filter { $0.userID != userID } : pending
    }

    /// The answer this Mac keeps after reading the profile. An unsent local answer wins (it is newer); otherwise the
    /// server is the truth, also for a change made on another Mac or through the unsubscribe link of an e-mail. A
    /// profile without a consent version was never answered, so the consent screen shows again. No row: nothing
    /// to compare with, the local answer stays.
    static func resolve(local: LocalConsent?, server: ProfileRow?, hasPending: Bool) -> LocalConsent? {
        if hasPending { return local }
        guard let server else { return local }
        guard let version = server.consent_text_version else { return nil }
        return LocalConsent(granted: server.marketing_consent ?? false, textVersion: version)
    }
}

// MARK: - Request payloads

enum AccountPayload {
    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Upsert of the own profile after sign-in and once per launch. E-mail and provider are filled by the database
    /// trigger from the sign-in itself; created_at keeps its first value.
    static func profile(userID: String, fullName: String?, appVersion: String, now: Date) -> [String: Any] {
        var row: [String: Any] = ["id": userID, "app_version": appVersion, "last_seen_at": timestamp(now)]
        if let fullName { row["full_name"] = fullName }
        return row
    }

    /// The current consent on the profile (an upsert, so it also works when the profile row is missing).
    static func consentProfile(_ consent: PendingConsent) -> [String: Any] {
        ["id": consent.userID, "marketing_consent": consent.granted,
         "marketing_consent_at": timestamp(consent.at), "consent_text_version": consent.textVersion]
    }

    /// One row of the append-only consent history: every answer, also a withdrawal (granted false). created_at is
    /// the time of the answer, so an answer sent later (offline) agrees with marketing_consent_at on the profile.
    static func consentLog(_ consent: PendingConsent) -> [String: Any] {
        ["user_id": consent.userID, "granted": consent.granted, "text_version": consent.textVersion,
         "text_shown": consent.textShown, "app_version": consent.appVersion, "created_at": timestamp(consent.at)]
    }

    static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}

// MARK: - Requests

/// Builds the requests to Supabase. Every request carries the publishable key as "apikey"; a signed-in request also
/// carries the user's access token.
enum SupabaseRequest {
    static func make(config: SupabaseConfig, path: String, query: [URLQueryItem] = [], method: String = "GET",
                     body: Data? = nil, accessToken: String? = nil, prefer: String? = nil) -> URLRequest {
        var components = URLComponents(url: config.url.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue(config.key, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accessToken { request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let prefer { request.setValue(prefer, forHTTPHeaderField: "Prefer") }
        return request
    }

    static func exchangeCode(config: SupabaseConfig, code: String, verifier: String) -> URLRequest {
        make(config: config, path: "auth/v1/token", query: [URLQueryItem(name: "grant_type", value: "pkce")], method: "POST",
             body: AccountPayload.json(["auth_code": code, "code_verifier": verifier]))
    }

    static func refresh(config: SupabaseConfig, refreshToken: String) -> URLRequest {
        make(config: config, path: "auth/v1/token", query: [URLQueryItem(name: "grant_type", value: "refresh_token")],
             method: "POST", body: AccountPayload.json(["refresh_token": refreshToken]))
    }

    static func upsertProfile(config: SupabaseConfig, row: [String: Any], accessToken: String) -> URLRequest {
        make(config: config, path: "rest/v1/profiles", query: [URLQueryItem(name: "on_conflict", value: "id")], method: "POST",
             body: AccountPayload.json(row), accessToken: accessToken, prefer: "resolution=merge-duplicates,return=minimal")
    }

    static func fetchProfile(config: SupabaseConfig, userID: String, accessToken: String) -> URLRequest {
        make(config: config, path: "rest/v1/profiles",
             query: [URLQueryItem(name: "id", value: "eq.\(userID)"),
                     URLQueryItem(name: "select", value: "marketing_consent,consent_text_version,email,provider,full_name")],
             accessToken: accessToken)
    }

    static func insertConsentLog(config: SupabaseConfig, row: [String: Any], accessToken: String) -> URLRequest {
        make(config: config, path: "rest/v1/consent_log", method: "POST", body: AccountPayload.json(row),
             accessToken: accessToken, prefer: "return=minimal")
    }

    static func deleteAccount(config: SupabaseConfig, accessToken: String) -> URLRequest {
        make(config: config, path: "rest/v1/rpc/delete_my_account", method: "POST", body: Data("{}".utf8),
             accessToken: accessToken)
    }

    static func logout(config: SupabaseConfig, accessToken: String) -> URLRequest {
        make(config: config, path: "auth/v1/logout", query: [URLQueryItem(name: "scope", value: "local")], method: "POST",
             accessToken: accessToken)
    }

    /// Public settings of the project, among them which providers are switched on.
    static func settings(config: SupabaseConfig) -> URLRequest {
        make(config: config, path: "auth/v1/settings")
    }
}

// MARK: - Errors

enum AccountError: LocalizedError, Equatable {
    case offline
    /// No network for an action of a signed-in user (Settings), where "first sign-in" would be wrong.
    case noNetwork
    case providerDisabled(String)
    case cancelled
    case sessionExpired
    case signedOut
    /// The provider gave Supabase no e-mail (the user refused to share it, or the account has none).
    case missingEmail
    case server(String)
    /// Settings → Smazat účet failed on the server.
    case deleteFailed(String)

    var errorDescription: String? {
        switch self {
        case .offline: L10n.t("Pro první přihlášení je potřeba internet.")
        case .noNetwork: L10n.t("Není připojení k internetu. Zkus to prosím znovu později.")
        case .providerDisabled(let name): L10n.f("Přihlášení přes %@ zatím není zapnuté. Zkus jinou možnost.", name)
        case .cancelled: L10n.t("Přihlášení bylo zrušeno.")
        case .sessionExpired: L10n.t("Přihlášení vypršelo. Přihlas se prosím znovu.")
        case .signedOut: L10n.t("Nikdo není přihlášený.")
        case .missingEmail: L10n.t("Poskytovatel nesdělil e-mail. Povol sdílení e-mailu nebo zvol jinou možnost.")
        case .server(let text): L10n.f("Přihlášení selhalo: %@", text)
        case .deleteFailed(let text): L10n.f("Smazání účtu selhalo: %@", text)
        }
    }

    /// The Supabase error body: {"error_code", "msg"} (Auth) or {"error", "error_description"} (OAuth) or
    /// {"message"} (REST).
    static func serverMessage(_ data: Data) -> (code: String?, message: String?) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        let code = json["error_code"] as? String ?? json["error"] as? String ?? json["code"] as? String
        let message = json["msg"] as? String ?? json["error_description"] as? String ?? json["message"] as? String
        return (code, message)
    }

    /// An error text from the provider or Supabase, with "provider is not enabled" told apart.
    static func from(message: String, provider: AuthProvider?) -> AccountError {
        let lower = message.lowercased()
        if lower.contains("provider is not enabled") || lower.contains("unsupported provider")
            || lower.contains("provider not enabled") {
            return .providerDisabled(provider?.title ?? L10n.t("tohoto poskytovatele"))
        }
        if lower.contains("email") && lower.contains("external provider") { return .missingEmail }
        if lower.contains("access_denied") || lower.contains("access denied") || lower.contains("cancel") { return .cancelled }
        return .server(message)
    }

    /// A failed refresh: a token Supabase no longer knows means signed out; anything else (network, server down)
    /// keeps the session, so the app keeps working offline.
    static func isInvalidRefresh(status: Int, data: Data) -> Bool {
        guard (400..<500).contains(status), status != 429 else { return false }
        let (code, message) = serverMessage(data)
        let text = ((code ?? "") + " " + (message ?? "")).lowercased()
        return text.contains("refresh_token") || text.contains("invalid_grant") || text.contains("refresh token")
            || text.contains("session_not_found") || text.contains("session_expired") || text.contains("user_not_found")
    }

    static func isOffline(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                .dnsLookupFailed, .timedOut, .internationalRoamingOff, .dataNotAllowed].contains(error.code)
    }
}

/// Which providers are switched on in Supabase, from /auth/v1/settings ({"external": {"google": true, …}}).
enum AuthSettings {
    static func enabledProviders(_ data: Data) -> Set<String>? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let external = json["external"] as? [String: Any] else { return nil }
        return Set(external.compactMap { key, value in (value as? Bool) == true ? key : nil })
    }

    /// The sign-in buttons: the providers switched on in Supabase, in the fixed order. Unknown settings (offline, an
    /// unreadable answer) or none of ours switched on show all three; a click then says what is wrong.
    static func shownProviders(enabled: Set<String>?) -> [AuthProvider] {
        guard let enabled else { return AuthProvider.allCases }
        let shown = AuthProvider.allCases.filter { enabled.contains($0.rawValue) }
        return shown.isEmpty ? AuthProvider.allCases : shown
    }
}

// MARK: - Gate

/// Whether the app needs a signed-in user before it starts, and what the window shows meanwhile.
enum AccountGate {
    enum SessionState: Equatable {
        /// The Keychain is still being read.
        case unknown
        case signedOut
        case signedIn(consentAnswered: Bool)
    }

    enum Decision: Equatable {
        /// The app runs. `required` false: sign-in is not required here (no configuration, a harness, the helper).
        case open(required: Bool)
        case loading
        case signIn
        case consent
    }

    /// Environment variables of the harnesses that run the binary without the user (they never sign in).
    static let harnessVariables = ["DICTUM_SELFTEST", "DICTUM_RENDER_UI", "DICTUM_EVAL", "DICTUM_REPROCESS"]

    /// Whether this process runs from the packaged Dictum.app. The bare executable of `swift build` embeds the same
    /// Info.plist (with the Supabase keys) but must never sign in: it would read the installed app's Keychain item
    /// and rotate the refresh token the installed app still holds, which signs that app out.
    static var isBundled: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// Whether sign-in applies to this process at all: only the packaged app with the Supabase configuration, not
    /// the development binary, the Claude connector helper or a harness.
    static func isRequired(configured: Bool, bundled: Bool, environment: [String: String], arguments: [String]) -> Bool {
        guard configured, bundled else { return false }
        if arguments.contains("--mcp") { return false }
        return !harnessVariables.contains { environment[$0] != nil }
    }

    /// `busy`: a recording or dictation is running. A sign-out (or an expired session) then waits for it to end
    /// instead of taking away the window that stops it.
    static func decide(configured: Bool, bundled: Bool, environment: [String: String], arguments: [String],
                       session: SessionState, busy: Bool) -> Decision {
        guard isRequired(configured: configured, bundled: bundled, environment: environment, arguments: arguments) else {
            return .open(required: false)
        }
        if busy { return .open(required: true) }
        switch session {
        case .unknown: return .loading
        case .signedOut: return .signIn
        case .signedIn(let answered): return answered ? .open(required: true) : .consent
        }
    }
}
