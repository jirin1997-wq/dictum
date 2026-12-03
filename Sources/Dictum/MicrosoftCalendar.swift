import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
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

    var isConnected: Bool {
        Keychain.read(account: Self.keychainAccount) != nil
    }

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
            URLQueryItem(name: "$select", value: "id,subject,start,end,isOnlineMeeting,onlineMeeting,isCancelled"),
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
        let decoded = try JSONDecoder().decode(GraphEvents.self, from: data)
        return decoded.value.compactMap { item in
            guard item.isCancelled != true,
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
        guard let refresh = Keychain.read(account: Self.keychainAccount) else { throw CalendarError.notConnected }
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
        let onlineMeeting: OnlineMeeting?
    }
    struct OnlineMeeting: Decodable {
        let joinUrl: String?
    }
    let value: [Item]
}

// MARK: - Keychain

/// Minimal generic-password store for the refresh token.
enum Keychain {
    private static let service = "com.jirinovak.dictum"

    static func save(_ value: String, account: String) {
        delete(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8)
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    /// UI renders never read secrets: a debug build asks for the Keychain password, which stalled the render and put a
    /// password prompt on the user's screen.
    private static let isRender = ProcessInfo.processInfo.environment["DICTUM_RENDER_UI"] != nil

    static func read(account: String) -> String? {
        guard !isRender else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
