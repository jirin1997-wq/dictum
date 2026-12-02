import AppKit
import Foundation
import SwiftUI

/// Summaries, meeting names, questions and transforms with a local language model through Ollama
/// (ollama.com). The model runs on this Mac; nothing leaves it. On by default when Ollama is installed.
/// Ollama serves an HTTP API on 127.0.0.1:11434; Dictum starts the Ollama app when the server does not answer.
enum OllamaConnector {
    static let enabledDefaultsKey = "ollamaEnabled"
    static let modelDefaultsKey = "ollamaModel"
    /// About 3.3 GB on disk, fits 16 GB of RAM next to Whisper. Writes usable Czech.
    static let defaultModel = "gemma3:4b"
    static let server = URL(string: "http://127.0.0.1:11434")!
    /// Context window asked of the model, in tokens. Czech takes about 3 characters per token.
    static let contextTokens = 32_768
    /// Characters of transcript per request: room for the instructions and the answer stays in the context.
    static let chunkLimit = 60_000
    /// Characters of transcript per summary part (about 4 000 tokens), for meetings longer than `summarySinglePassLimit`.
    static let summaryChunkLimit = 12_000
    /// A meeting up to this many characters (after `MeetingSummarizer.modelLines`, about 7 500 tokens with the prompt)
    /// is summarized in one request: within the 32k context, and one pass beat parts merged afterwards (2026-11-30).
    static let summarySinglePassLimit = 22_000

    enum Failure: LocalizedError {
        case notRunning
        case noModel(String)
        case http(Int, String)
        case badResponse

        var errorDescription: String? {
            switch self {
            case .notRunning: L10n.t("Ollama neběží. Spusť aplikaci Ollama.")
            case .noModel(let name): L10n.f("Model %@ v Ollama chybí. Stáhni ho v Nastavení → Propojení.", name)
            case .http(let status, let message): L10n.f("Ollama vrátila chybu %d: %@", status, message)
            case .badResponse: L10n.t("Ollama vrátila neznámou odpověď.")
            }
        }
    }

    /// Model name from Settings, `defaultModel` when none is set.
    static var model: String {
        let stored = UserDefaults.standard.string(forKey: modelDefaultsKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? defaultModel : stored
    }

    /// The Ollama app, in /Applications or ~/Applications. Nil when it is not installed.
    static var appURL: URL? {
        let candidates = [URL(fileURLWithPath: "/Applications/Ollama.app"),
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ollama.app")]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var isInstalled: Bool { appURL != nil }

    /// Ollama is installed and the user did not switch it off (on by default).
    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true) && isInstalled
    }

    /// True when the server answers within `timeout` seconds.
    static func isRunning(timeout: TimeInterval = 2) async -> Bool {
        var request = URLRequest(url: server.appendingPathComponent("api/version"))
        request.timeoutInterval = timeout
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Starts the Ollama app in the background when the server does not answer, then waits up to 30 s for it.
    static func ensureRunning() async throws {
        if await isRunning() { return }
        guard let appURL else { throw Failure.notRunning }
        Diagnostics.log("ollama", "server neodpovídá, spouštím aplikaci")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        for _ in 0..<30 {
            try? await Task.sleep(for: .seconds(1))
            if await isRunning() { return }
        }
        throw Failure.notRunning
    }

    /// Names of the models Ollama has downloaded. Empty when the server does not answer.
    static func installedModels() async -> [String] {
        var request = URLRequest(url: server.appendingPathComponent("api/tags"))
        request.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { $0["name"] as? String }
    }

    /// One request: `system` is the instruction, `user` the transcript and notes. Returns the text of the answer.
    /// `temperature`: 0.4 by default; summaries ask 0.2, which invents fewer details.
    static func send(system: String, user: String, maxTokens: Int, temperature: Double? = nil) async throws -> String {
        try await ensureRunning()
        var request = URLRequest(url: server.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        // A long transcript on a laptop can take minutes, mostly while the model reads the input.
        request.timeoutInterval = 900
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let name = model
        let body: [String: Any] = [
            "model": name,
            "stream": false,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            // Gemma's recommended top_k/top_p. Without the repeat penalty it looped on one sentence in long meetings.
            "options": ["num_ctx": contextTokens, "num_predict": maxTokens, "temperature": temperature ?? 0.4, "top_k": 64, "top_p": 0.95,
                        "repeat_penalty": 1.15, "repeat_last_n": 256] as [String: Any],
            // Unloads the model from memory 5 minutes after the last request.
            "keep_alive": "5m"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        Diagnostics.log("ollama", "požadavek, znaků \(user.count), model \(name)")
        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { $0["error"] as? String } ?? "bez detailu"
            Diagnostics.log("ollama", "chyba \(status): \(message)")
            if status == 404 || message.contains("not found") { throw Failure.noModel(name) }
            throw Failure.http(status, message)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw Failure.badResponse
        }
        // Tokens read: close to num_ctx means Ollama cut the start of the input, and with it the instructions.
        let read = json["prompt_eval_count"] as? Int ?? 0
        Diagnostics.log("ollama", "odpověď, znaků \(text.count), za \(Int(Date().timeIntervalSince(started))) s, "
                        + "načteno tokenů \(read)/\(contextTokens)\(read > contextTokens * 9 / 10 ? " – vstup možná oříznutý" : "")")
        return stripThinking(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Downloading the model

    /// Progress of `ollama pull`, from the lines of its stream: one line per step, with `total`/`completed` bytes per layer
    /// (digest). The fraction counts every layer seen so far, so it never jumps back when the next layer starts.
    struct PullProgress {
        private var totals: [String: Double] = [:]
        private var done: [String: Double] = [:]
        private(set) var status = ""
        private(set) var finished = false
        private(set) var error: String?

        var fraction: Double {
            let total = totals.values.reduce(0, +)
            return total > 0 ? min(1, done.values.reduce(0, +) / total) : 0
        }

        /// Reads one line of the stream (a JSON object).
        mutating func add(_ line: String) {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if let message = json["error"] as? String { error = message; return }
            if let text = json["status"] as? String {
                status = text
                if text == "success" { finished = true }
            }
            if let digest = json["digest"] as? String {
                if let total = (json["total"] as? NSNumber)?.doubleValue { totals[digest] = total }
                if let completed = (json["completed"] as? NSNumber)?.doubleValue { done[digest] = completed }
            }
        }
    }

    /// Downloads `name` through the Ollama server (the same as `ollama pull`), reporting progress on the main actor.
    /// Starts Ollama first when it is installed and not running.
    static func pull(_ name: String, progress: @escaping @MainActor (PullProgress) -> Void) async throws {
        try await ensureRunning()
        var request = URLRequest(url: server.appendingPathComponent("api/pull"))
        request.httpMethod = "POST"
        request.timeoutInterval = 3_600
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": name, "stream": true] as [String: Any])
        Diagnostics.log("ollama", "stahuji model \(name)")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure.http((response as? HTTPURLResponse)?.statusCode ?? -1, L10n.t("stažení se nespustilo"))
        }
        var state = PullProgress()
        var last = Date.distantPast
        for try await line in bytes.lines {
            state.add(line)
            if let error = state.error { throw Failure.http(200, error) }
            // At most a few updates a second: the stream sends one line per chunk.
            if Date().timeIntervalSince(last) > 0.25 || state.finished {
                last = Date()
                let snapshot = state
                await progress(snapshot)
            }
        }
        guard state.finished else { throw Failure.badResponse }
        Diagnostics.log("ollama", "model \(name) stažen")
    }

    /// Removes a `<think>…</think>` block that reasoning models put before the answer.
    static func stripThinking(_ text: String) -> String {
        guard let open = text.range(of: "<think>"), let close = text.range(of: "</think>"),
              open.lowerBound <= close.lowerBound else { return text }
        return String(text[..<open.lowerBound] + text[close.upperBound...])
    }
}

/// State of the local model for Settings → Propojení: server running, model downloaded.
final class OllamaState: ObservableObject {
    static let shared = OllamaState()
    @Published private(set) var running = false
    @Published private(set) var models: [String] = []
    @Published private(set) var checked = false
    @Published private(set) var pulling = false
    @Published private(set) var pullFraction = 0.0
    @Published private(set) var pullStatus = ""
    @Published private(set) var pullError: String?

    /// Also starts Ollama (hidden) when it is installed, switched on and not running, so the state says what is missing.
    @MainActor
    func refresh() async {
        running = await OllamaConnector.isRunning()
        if !running, OllamaConnector.isEnabled {
            try? await OllamaConnector.ensureRunning()
            running = await OllamaConnector.isRunning()
        }
        models = running ? await OllamaConnector.installedModels() : []
        checked = true
    }

    /// Downloads the chosen model (about 3.3 GB for gemma3:4b) inside Dictum, without the Terminal.
    @MainActor
    func pullModel() async {
        guard !pulling else { return }
        pulling = true
        pullError = nil
        pullFraction = 0
        pullStatus = ""
        do {
            try await OllamaConnector.pull(OllamaConnector.model) { [weak self] progress in
                self?.pullFraction = progress.fraction
                self?.pullStatus = progress.status
            }
        } catch {
            pullError = error.localizedDescription
        }
        pulling = false
        await refresh()
    }

    /// The chosen model is downloaded. A name without a tag matches its ":latest" download.
    var hasModel: Bool {
        let name = OllamaConnector.model
        return models.contains(name) || models.contains(name + ":latest")
    }
}

struct OllamaRow: View {
    @ObservedObject private var state = OllamaState.shared
    @AppStorage(OllamaConnector.enabledDefaultsKey) private var enabled: Bool = true
    @AppStorage(OllamaConnector.modelDefaultsKey) private var model: String = OllamaConnector.defaultModel

    var body: some View {
        Group { content }.task { await state.refresh() }
    }

    @ViewBuilder
    private var content: some View {
        if !OllamaConnector.isInstalled {
            LabeledContent(L10n.t("Ollama")) {
                Button(L10n.t("Stáhnout z ollama.com")) {
                    NSWorkspace.shared.open(URL(string: "https://ollama.com/download")!)
                }
                .buttonStyle(PaletteButtonStyle(prominent: true))
            }
        } else {
            Toggle(L10n.t("Používat lokální model"), isOn: $enabled)
            LabeledContent(L10n.t("Model")) {
                TextField("", text: $model, prompt: Text(OllamaConnector.defaultModel))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
            }
            LabeledContent(L10n.t("Stav")) {
                if !state.checked {
                    Text(L10n.t("Zjišťuji…")).foregroundStyle(.secondary)
                } else if !state.running {
                    Text(L10n.t("Neběží, spustí se při prvním souhrnu")).foregroundStyle(.secondary)
                } else if state.hasModel {
                    Label(L10n.t("Připraveno"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accentDeep)
                } else if !state.pulling {
                    Button(L10n.f("Stáhnout model %@", OllamaConnector.model)) {
                        Task { await state.pullModel() }
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                }
            }
            if state.pulling {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: state.pullFraction)
                    Text(L10n.f("Stahuji model: %d %%", Int(state.pullFraction * 100)))
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            } else if state.running && !state.hasModel && state.checked {
                Text(L10n.t("Model se stáhne jednou (asi 3,3 GB) a pak běží jen na tomto Macu."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            }
            if let error = state.pullError {
                Text(L10n.f("Stažení selhalo: %@", error))
                    .font(.fig(12))
                    .foregroundStyle(.orange)
            }
        }
    }
}

/// The language model Dictum uses for summaries, names, questions and transforms.
/// The local model (Ollama) whenever it is on; Claude only when Ollama is off or missing and the user switched
/// Claude on. Without either, summaries come from Apple's on-device model or the rules (see MeetingSummarizer).
enum LanguageModel {
    enum Provider { case ollama, claude }

    static var provider: Provider? {
        if OllamaConnector.isEnabled { return .ollama }
        if ClaudeConnector.isEnabled { return .claude }
        return nil
    }

    static var isAvailable: Bool { provider != nil }

    /// Characters of transcript one request can carry. Nil: no limit worth splitting for (Claude).
    static var chunkLimit: Int? {
        provider == .ollama ? OllamaConnector.chunkLimit : nil
    }

    /// Characters of transcript per summary request. Smaller than `chunkLimit`: a 4B model lost whole topics
    /// of long meetings when it read 60 000 characters at once.
    static var summaryChunkLimit: Int? {
        provider == .ollama ? OllamaConnector.summaryChunkLimit : nil
    }

    /// `temperature`: nil keeps the provider's default. Only the local model uses it.
    static func send(system: String, user: String, maxTokens: Int, temperature: Double? = nil) async throws -> String {
        switch provider {
        case .ollama: return try await OllamaConnector.send(system: system, user: user, maxTokens: maxTokens, temperature: temperature)
        case .claude: return try await ClaudeConnector.send(system: system, user: user, maxTokens: maxTokens)
        case nil: throw OllamaConnector.Failure.notRunning
        }
    }
}
