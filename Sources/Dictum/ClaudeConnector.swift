import Foundation

/// Summaries and meeting names through the Claude API. Off by default. Works only when the user turns it on
/// in Settings → Propojení and saves an API key. Then the transcript of the meeting goes to api.anthropic.com
/// for each request. Nothing else is sent, and the key stays in the Keychain.
/// Text typed into the API key field. Shared object, like the other settings drafts.
final class ClaudeKeyDraft: ObservableObject {
    static let shared = ClaudeKeyDraft()
    @Published var text = ""
}

enum ClaudeConnector {
    static let enabledDefaultsKey = "cloudSummariesEnabled"
    static let keyAccount = "anthropicAPIKey"
    static let model = "claude-sonnet-5-5"
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    enum Failure: LocalizedError {
        case noKey
        case http(Int, String)
        case badResponse

        var errorDescription: String? {
            switch self {
            case .noKey: L10n.t("Chybí klíč Claude API. Vlož ho v Nastavení → Propojení.")
            case .http(let status, let message): L10n.f("Claude API vrátilo chybu %d: %@", status, message)
            case .badResponse: L10n.t("Claude API vrátilo neznámou odpověď.")
            }
        }
    }

    /// True when the user switched the connector on and a key is stored.
    /// Claude Code (subscription) when installed, otherwise the API key.
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledDefaultsKey) && (ClaudeCLI.isInstalled || storedKey != nil)
    }

    /// The key as known in memory (see `Keychain`): never waits for the Keychain. Nil until the background read at
    /// launch has found it; requests use `loadKey()`.
    static var storedKey: String? {
        guard let key = Keychain.cached(account: keyAccount), !key.isEmpty else { return nil }
        return key
    }

    /// The key, read from the Keychain off the main thread the first time.
    static func loadKey() async -> String? {
        guard let key = await Keychain.value(account: keyAccount), !key.isEmpty else { return nil }
        return key
    }

    /// Waits for the background Keychain read of the key when Claude is switched on and the key would decide the
    /// provider (no Claude Code, no local model). Without it, a summary or name made while a Keychain prompt waits at
    /// launch would quietly come from Apple's model or the rules and be saved as the meeting's summary.
    static func ready() async {
        guard UserDefaults.standard.bool(forKey: enabledDefaultsKey), !ClaudeCLI.isInstalled, !OllamaConnector.isEnabled,
              !Keychain.isLoaded(account: keyAccount) else { return }
        _ = await loadKey()
    }

    static func saveKey(_ key: String) {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            Keychain.delete(account: keyAccount)
        } else {
            Keychain.save(clean, account: keyAccount)
        }
    }

    /// One request: `system` is the instruction, `user` the transcript and notes. Returns the text of the answer.
    static func send(system: String, user: String, maxTokens: Int) async throws -> String {
        if ClaudeCLI.isInstalled {
            Diagnostics.log("claude", "požadavek přes Claude Code, znaků \(user.count)")
            do {
                let answer = try await ClaudeCLI.send(system: system, user: user)
                Diagnostics.log("claude", "odpověď přes Claude Code, znaků \(answer.count)")
                return answer
            } catch {
                // Not logged in or failed: fall back to the API key when one is stored, otherwise report the error.
                Diagnostics.log("claude", "Claude Code selhal: \(error.localizedDescription)")
                if await loadKey() == nil { throw error }
            }
        }
        guard let key = await loadKey() else { throw Failure.noKey }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": user]]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        Diagnostics.log("claude", "požadavek odeslán, znaků \(user.count), model \(model)")

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { $0["error"] as? [String: Any] }
                .flatMap { $0["message"] as? String } ?? "bez detailu"
            Diagnostics.log("claude", "chyba \(status): \(message)")
            throw Failure.http(status, message)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = json["content"] as? [[String: Any]],
              let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
            throw Failure.badResponse
        }
        Diagnostics.log("claude", "odpověď přijata, znaků \(text.count)")
        return text
    }
}
