import AppKit
import AuthenticationServices
import CryptoKit
import Foundation

/// Signed-in Google account, shown in Settings. Only name and email are stored, no tokens.
struct GoogleAccount: Codable, Equatable {
    let email: String
    let name: String
}

/// OAuth 2.0 sign-in with Google (authorization code + PKCE) through ASWebAuthenticationSession.
///
/// Needs an OAuth client of type "iOS" in Google Cloud Console with bundle ID
/// com.jirinovak.dictum. Its client ID goes into Settings → Účet.
@MainActor
final class GoogleSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    enum SignInError: LocalizedError {
        case invalidClientID
        case cancelledOrFailed(String)
        case badToken

        var errorDescription: String? {
            switch self {
            case .invalidClientID: L10n.t("Client ID musí mít tvar 123-abc.apps.googleusercontent.com.")
            case .cancelledOrFailed(let text): L10n.f("Přihlášení selhalo: %@", text)
            case .badToken: L10n.t("Google vrátil neplatný token.")
            }
        }
    }

    func signIn(clientID: String) async throws -> GoogleAccount {
        let suffix = ".apps.googleusercontent.com"
        guard clientID.hasSuffix(suffix) else { throw SignInError.invalidClientID }
        let prefix = String(clientID.dropLast(suffix.count))
        let scheme = "com.googleusercontent.apps.\(prefix)"
        let redirect = "\(scheme):/oauth2redirect"

        let verifier = Self.randomURLSafe(byteCount: 64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))

        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "openid email profile"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "prompt", value: "select_account")
        ]

        let callback = try await authenticate(url: components.url!, scheme: scheme)
        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value else {
            throw SignInError.cancelledOrFailed(L10n.t("chybí authorization code"))
        }

        let idToken = try await exchangeCode(code, clientID: clientID, verifier: verifier, redirect: redirect)
        return try Self.account(fromIDToken: idToken)
    }

    // MARK: - Steps

    private func authenticate(url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else {
                    continuation.resume(throwing: SignInError.cancelledOrFailed(error?.localizedDescription ?? L10n.t("zrušeno")))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            session.start()
        }
    }

    private func exchangeCode(_ code: String, clientID: String, verifier: String, redirect: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = [
            "client_id": clientID,
            "code": code,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirect
        ]
        request.httpBody = form
            .map { "\($0.key)=\(Self.formEncode($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SignInError.badToken
        }
        if let error = json["error_description"] as? String ?? json["error"] as? String {
            throw SignInError.cancelledOrFailed(error)
        }
        guard let idToken = json["id_token"] as? String else { throw SignInError.badToken }
        return idToken
    }

    /// Reads email and name from the id_token payload (the token came straight from Google over TLS).
    private static func account(fromIDToken token: String) throws -> GoogleAccount {
        let parts = token.split(separator: ".")
        guard parts.count >= 2, let payload = Data(base64URLEncoded: String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let email = claims["email"] as? String else {
            throw SignInError.badToken
        }
        let name = claims["name"] as? String ?? email
        return GoogleAccount(email: email, name: name)
    }

    // MARK: - Presentation

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first ?? NSWindow()
    }

    // MARK: - Encoding helpers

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

private extension Data {
    init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        self.init(base64Encoded: base64)
    }
}
