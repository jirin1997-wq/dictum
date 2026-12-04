import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import os
import Security

/// One calendar entry for today.
struct CalendarEvent: Identifiable, Hashable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let isOnline: Bool
    /// Teams join link for online meetings.
    let joinURL: URL?
}

/// Outlook calendar via Microsoft Graph. Sign-in uses OAuth 2.0 authorization code + PKCE
/// through ASWebAuthenticationSession. Needs an app registration in Microsoft Entra ID
/// (client ID in Settings → Propojení) with the redirect URI msauth.com.jirinovak.dictum://auth
/// and delegated permissions openid, profile, email, offline_access, Calendars.Read.
/// The refresh token is kept in the Keychain. Only calendar reads are performed.
@MainActor
final class MicrosoftCalendar: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = MicrosoftCalendar()

    enum CalendarError: LocalizedError {
        case notConnected
        case badResponse(String)

        var errorDescription: String? {
            switch self {
            case .notConnected: L10n.t("Outlook není připojený.")
            case .badResponse(let text): L10n.f("Chyba Outlooku: %@", text)
            }
        }
    }

    private static let redirectScheme = "msauth.com.jirinovak.dictum"
    private static let authority = "https://login.microsoftonline.com/common/oauth2/v2.0"
    private static let scope = "openid profile email offline_access Calendars.Read"
    private static let keychainAccount = "outlook-refresh-token"

    private var session: ASWebAuthenticationSession?
    private var accessToken: String?
    private var accessExpiry = Date.distantPast

    /// From memory only (see `Keychain`): false until the background read at launch has found the token.
    var isConnected: Bool {
        Keychain.cached(account: Self.keychainAccount) != nil
    }

    /// Whether a token is stored, read off the main thread the first time.
    func loadConnected() async -> Bool {
        await Keychain.value(account: Self.keychainAccount) != nil
    }

    static var keychainAccounts: [String] { [keychainAccount] }

    // MARK: - Connect / disconnect

    func connect(clientID: String) async throws {
        let redirect = "\(Self.redirectScheme)://auth"
        let verifier = Self.randomURLSafe(byteCount: 64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))

        var components = URLComponents(string: "\(Self.authority)/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_mode", value: "query"),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "prompt", value: "select_account")
        ]

        let callback = try await authenticate(url: components.url!)
        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value else {
            throw CalendarError.badResponse(L10n.t("chybí authorization code"))
        }

        let tokens = try await tokenRequest([
            "client_id": clientID,
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirect,
            "code_verifier": verifier,
            "scope": Self.scope
        ])
        guard let refresh = tokens.refreshToken else { throw CalendarError.badResponse(L10n.t("chybí refresh token")) }
        Keychain.save(refresh, account: Self.keychainAccount)
        accessToken = tokens.accessToken
        accessExpiry = Date().addingTimeInterval(tokens.expiresIn - 60)
    }

    func disconnect() {
        Keychain.delete(account: Self.keychainAccount)
        accessToken = nil
        accessExpiry = .distantPast
    }

    // MARK: - Reading events

    /// Events from today's local midnight to tomorrow's, ordered by start.
    func todayEvents(clientID: String) async throws -> [CalendarEvent] {
        let token = try await validAccessToken(clientID: clientID)
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)

        let isoFormatter = ISO8601DateFormatter()
        var components = URLComponents(string: "https://graph.microsoft.com/v1.0/me/calendarview")!
        components.queryItems = [
            URLQueryItem(name: "startDateTime", value: isoFormatter.string(from: start)),
            URLQueryItem(name: "endDateTime", value: isoFormatter.string(from: end)),
            URLQueryItem(name: "$select", value: "id,subject,start,end,isOnlineMeeting,onlineMeeting,isCancelled,isAllDay"),
            URLQueryItem(name: "$orderby", value: "start/dateTime"),
            URLQueryItem(name: "$top", value: "50")
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("outlook.timezone=\"UTC\"", forHTTPHeaderField: "Prefer")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw CalendarError.badResponse(String(data: data, encoding: .utf8)?.prefix(200).description ?? "HTTP error")
        }
        return try Self.events(fromGraph: data)
    }

    /// Calendar events from a Graph calendarView response. Cancelled and all-day events are left out by Graph's own
    /// flags: an all-day event comes back as floating midnight, which the UTC parsing below would put at 01:00 here.
    static func events(fromGraph data: Data) throws -> [CalendarEvent] {
        let decoded = try JSONDecoder().decode(GraphEvents.self, from: data)
        return decoded.value.compactMap { item in
            guard item.isCancelled != true, item.isAllDay != true,
                  let start = Self.graphDate(item.start.dateTime),
                  let end = Self.graphDate(item.end.dateTime) else { return nil }
            return CalendarEvent(
                id: item.id,
                title: item.subject?.isEmpty == false ? item.subject! : L10n.t("Schůzka"),
                start: start,
                end: end,
                isOnline: item.isOnlineMeeting ?? false,
                joinURL: item.onlineMeeting?.joinUrl.flatMap { URL(string: $0) }
            )
        }
    }

    // MARK: - Tokens

    private func validAccessToken(clientID: String) async throws -> String {
        if let accessToken, Date() < accessExpiry { return accessToken }
        guard let refresh = await Keychain.value(account: Self.keychainAccount) else { throw CalendarError.notConnected }
        let tokens = try await tokenRequest([
            "client_id": clientID,
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "scope": Self.scope
        ])
        if let rotated = tokens.refreshToken {
            Keychain.save(rotated, account: Self.keychainAccount)
        }
        accessToken = tokens.accessToken
        accessExpiry = Date().addingTimeInterval(tokens.expiresIn - 60)
        return tokens.accessToken
    }

    private func tokenRequest(_ form: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: "\(Self.authority)/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form
            .map { "\($0.key)=\(Self.formEncode($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, _) = try await URLSession.shared.data(for: request)
        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        if let error = decoded.errorDescription ?? decoded.error {
            throw CalendarError.badResponse(error)
        }
        return decoded
    }

    private func authenticate(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.redirectScheme) { callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else {
                    continuation.resume(throwing: CalendarError.badResponse(error?.localizedDescription ?? L10n.t("zrušeno")))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            session.start()
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first ?? NSWindow()
    }

    // MARK: - Helpers

    /// Graph returns "2026-11-09T14:30:00.0000000" in UTC when the Prefer header is set.
    private static func graphDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.date(from: String(text.prefix(19)))
    }

    private static func randomURLSafe(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func formEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value
    }
}

// MARK: - Response models

private struct TokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String?
    let expiresIn: TimeInterval
    let error: String?
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case error
        case errorDescription = "error_description"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = (try? c.decode(String.self, forKey: .accessToken)) ?? ""
        refreshToken = try? c.decode(String.self, forKey: .refreshToken)
        expiresIn = (try? c.decode(TimeInterval.self, forKey: .expiresIn)) ?? 3600
        error = try? c.decode(String.self, forKey: .error)
        errorDescription = try? c.decode(String.self, forKey: .errorDescription)
    }
}

private struct GraphEvents: Decodable {
    struct Point: Decodable {
        let dateTime: String
    }
    struct Item: Decodable {
        let id: String
        let subject: String?
        let start: Point
        let end: Point
        let isOnlineMeeting: Bool?
        let isCancelled: Bool?
        let isAllDay: Bool?
        let onlineMeeting: OnlineMeeting?
    }
    struct OnlineMeeting: Decodable {
        let joinUrl: String?
    }
    let value: [Item]
}

// MARK: - Keychain

/// Minimal generic-password store for the refresh token.
/// Secrets of Dictum in the login Keychain (calendar links and tokens, the Claude API key).
///
/// A Keychain read can wait for minutes: macOS may show a password prompt for it, and the calling thread blocks until
/// the user answers. On 2026-12-03 the launch froze because the ICS link was read on the main thread while the app
/// model was built. So nothing reads the Keychain on the main thread any more: values are read once on a background
/// queue (`value(account:)`, `preload`) and kept in memory; views and other synchronous code use `cached(account:)`,
/// which never touches the Keychain and only starts that background read when the value is not known yet.
enum Keychain {
    private static let service = "com.jirinovak.dictum"

    /// Values read or written so far, by account. `.some(nil)` means read and nothing is stored.
    private static let known = OSAllocatedUnfairLock<[String: String?]>(initialState: [:])
    /// One read at a time, so two callers never put up two password prompts for the same item.
    private static let queue = DispatchQueue(label: "dictum.keychain", qos: .userInitiated)
    /// When a read last failed, by account. A failure is not cached as "nothing stored" (the user may have denied or
    /// cancelled the prompt, or the Keychain was still locked at login), so the value is read again, but not more than
    /// once a minute: a denied prompt would otherwise come back on every redraw of a view.
    private static let failedAt = OSAllocatedUnfairLock<[String: Date]>(initialState: [:])
    private static let retryAfter: TimeInterval = 60

    /// Keeps the value in memory at once and writes it on the background queue: deleting the old item may also wait
    /// for a password prompt (an item made by an older build).
    static func save(_ value: String, account: String) {
        remember(value, account: account)
        queue.async {
            removeItem(account: account)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecValueData as String: Data(value.utf8)
            ]
            if !isHarness { SecItemAdd(query as CFDictionary, nil) }
        }
    }

    static func delete(account: String) {
        remember(nil, account: account)
        queue.async { removeItem(account: account) }
    }

    /// The value known in memory, without touching the Keychain. Nil while it has not been read yet; the first call
    /// starts the background read, and `KeychainState` tells the views when it is there.
    static func cached(account: String) -> String? {
        if let value = known.withLock({ $0[account] }) { return value }
        if !recentlyFailed(account) { preload([account]) }
        return nil
    }

    /// Whether the value of `account` has been read (or written) in this run.
    static func isLoaded(account: String) -> Bool {
        known.withLock { $0[account] != nil }
    }

    /// Whether the value is still being read: not known yet and the last read did not fail just now. Settings show
    /// "Načítám…" meanwhile instead of "not stored", which would invite storing it again.
    static func isReading(account: String) -> Bool {
        !isLoaded(account: account) && !recentlyFailed(account)
    }

    private static func recentlyFailed(_ account: String) -> Bool {
        failedAt.withLock { $0[account].map { Date().timeIntervalSince($0) < retryAfter } ?? false }
    }

    /// The value, read from the Keychain on a background queue the first time. Safe to await from the main actor:
    /// a password prompt then waits off the main thread.
    static func value(account: String) async -> String? {
        if let value = known.withLock({ $0[account] }) { return value }
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: loadOnQueue(account)) }
        }
    }

    /// A read that tells "nothing stored" apart from a read that failed.
    enum Lookup: Equatable {
        case found(String)
        case notStored
        /// Locked Keychain, denied or cancelled prompt, or another error: says nothing about what is stored.
        case failed
    }

    /// Like `value(account:)`, but a failed read is reported as `.failed` instead of looking like "nothing stored".
    /// `force`: read again even within `retryAfter` of the last failure (the user asked to try again).
    static func read(account: String, force: Bool = false) async -> Lookup {
        if let value = known.withLock({ $0[account] }) { return value.map(Lookup.found) ?? .notStored }
        if force { failedAt.withLock { $0[account] = nil } }
        return await withCheckedContinuation { continuation in
            queue.async {
                if let value = loadOnQueue(account) {
                    continuation.resume(returning: .found(value))
                } else {
                    let stored = known.withLock { $0[account] != nil }
                    continuation.resume(returning: stored ? .notStored : .failed)
                }
            }
        }
    }

    /// Starts the background reads of these accounts (at launch), so the views find the values in memory.
    static func preload(_ accounts: [String]) {
        queue.async { for account in accounts { _ = loadOnQueue(account) } }
    }

    /// On `queue` only. A value written meanwhile wins over the read. Only "found" and "not stored" are kept; a
    /// failed read leaves the value unknown, to be read again after `retryAfter`.
    private static func loadOnQueue(_ account: String) -> String? {
        if let value = known.withLock({ $0[account] }) { return value }
        guard !recentlyFailed(account) else { return nil }
        let read: String?
        switch readFromStore(account: account) {
        case .value(let value): read = value
        case .notFound: read = nil
        case .failed(let status):
            failedAt.withLock { $0[account] = Date() }
            Diagnostics.log("klíčenka", "čtení \(account) selhalo: \(status), zkusím znovu za \(Int(retryAfter)) s")
            DispatchQueue.main.async { KeychainState.shared.changed() }
            return nil
        }
        failedAt.withLock { $0[account] = nil }
        let result = known.withLock { values -> String? in
            if let value = values[account] { return value }
            values[account] = .some(read)
            return read
        }
        DispatchQueue.main.async { KeychainState.shared.changed() }
        return result
    }

    private static func remember(_ value: String?, account: String) {
        known.withLock { $0[account] = .some(value) }
        if Thread.isMainThread {
            MainActor.assumeIsolated { KeychainState.shared.changed() }
        } else {
            DispatchQueue.main.async { KeychainState.shared.changed() }
        }
    }

    /// UI renders and the self test never read secrets: a debug build asks for the Keychain password, which stalled
    /// the render and put a password prompt on the user's screen.
    private static let isHarness: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["DICTUM_RENDER_UI"] != nil || env["DICTUM_SELFTEST"] != nil
    }()

    private enum ReadResult {
        case value(String?)
        case notFound
        /// Denied or cancelled prompt (errSecAuthFailed, errSecUserCanceled), a locked Keychain
        /// (errSecInteractionNotAllowed) or any other error: says nothing about what is stored.
        case failed(OSStatus)
    }

    private static func readFromStore(account: String) -> ReadResult {
        guard !isHarness else { return .notFound }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return .value((result as? Data).flatMap { String(data: $0, encoding: .utf8) })
        case errSecItemNotFound: return .notFound
        default: return .failed(status)
        }
    }

    private static func removeItem(account: String) {
        guard !isHarness else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Tells views that a Keychain value arrived in memory or changed, so "Připojeno" and "Klíč uložen" redraw.
@MainActor
final class KeychainState: ObservableObject {
    static let shared = KeychainState()
    @Published private(set) var revision = 0

    func changed() { revision += 1 }
}
