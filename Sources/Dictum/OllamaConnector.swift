import AppKit
import Foundation
import os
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
    /// Largest context window asked of the model, in tokens. Czech takes about 2.5-3 characters per token.
    static let contextTokens = 32_768
    /// Context windows a request can ask for, smallest first. The KV cache Ollama reserves grows with the window:
    /// gemma3:4b at 32 768 held about 5.2 GB, at 16 384 about 4.9 GB (2026-12-09). No 8k step: a different window makes
    /// Ollama load the model again (about 3 GB read from disk), and the name of a refined meeting (about 1 200 tokens)
    /// comes seconds before its summary (up to about 15 000), so both must ask the same window.
    static let contextBands = [16_384, 32_768]
    /// How long Ollama keeps the model loaded after a request. The parts of one summary and the name that follows
    /// come within seconds of each other; until 2026-12-09 it was 5 minutes, which held about 5 GB for nothing after
    /// every summary on a 16 GB Mac.
    static let keepAliveSeconds = 60
    /// Window of the model Ollama still has loaded (`until` = the end of its keep-alive), so the next request reuses
    /// it instead of reloading for a smaller one.
    nonisolated(unsafe) private static var loadedContext: (tokens: Int, until: Date)?
    private static let contextLock = NSLock()
    /// Requests to the local model running now (`send`), under `contextLock`: `unload` waits for none.
    nonisolated(unsafe) private static var requestsInFlight = 0

    /// The context window for a request of `characters` (instructions and input) answered in up to `maxTokens`.
    /// Counts 2.2 characters per token (Czech runs 2.5-3, so this errs on the large side) plus a margin. A model still
    /// loaded with a window at least as large keeps it. Pure, for the self-test.
    static func contextWindow(characters: Int, maxTokens: Int, loaded: Int? = nil) -> Int {
        let needed = Int((Double(characters) / 2.2).rounded(.up)) + max(0, maxTokens) + 512
        let band = contextBands.first { $0 >= needed } ?? contextBands.last!
        if let loaded, loaded >= band, contextBands.contains(loaded) { return loaded }
        return band
    }

    /// `contextWindow` with the window of the model loaded now (`loadedContext`, while its keep-alive lasts).
    private static func chooseContext(characters: Int, maxTokens: Int, now: Date = Date()) -> Int {
        contextLock.lock()
        defer { contextLock.unlock() }
        let loaded = loadedContext.flatMap { $0.until > now ? $0.tokens : nil }
        return contextWindow(characters: characters, maxTokens: maxTokens, loaded: loaded)
    }

    /// Moves `requestsInFlight` by `step` (synchronous: NSLock is not for async contexts).
    private static func countRequest(_ step: Int) {
        contextLock.withLock { requestsInFlight += step }
    }

    /// Remembers the window only once Ollama answered with it: a failed request loaded nothing.
    private static func answered(context: Int, now: Date = Date()) {
        contextLock.lock()
        defer { contextLock.unlock() }
        loadedContext = (context, now.addingTimeInterval(Double(keepAliveSeconds) - 5))
    }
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
            // Dictum's own copy runs headless: opening the app would bring its onboarding window and a second server.
            case .notRunning:
                if let app = OllamaConnector.appURL, OllamaServerProcess.isDictumsCopy(app) {
                    L10n.t("Lokální model se nespustil. Dictum to zkusí znovu při dalším souhrnu.")
                } else {
                    L10n.t("Ollama neběží. Spusť aplikaci Ollama.")
                }
            case .noModel(let name):
                OllamaInstaller.autoOn
                    ? L10n.f("Model %@ se ještě stahuje (Nastavení → Propojení).", name)
                    : L10n.f("Model %@ v Ollama chybí. Stáhni ho v Nastavení → Propojení.", name)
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

    /// Ollama's cloud models ("gpt-oss:120b-cloud", "qwen3-coder:480b-cloud", "…:cloud") are listed like local ones
    /// but run on ollama.com: whatever they are sent leaves this Mac.
    static func isCloudModel(_ name: String) -> Bool {
        let model = name.trimmingCharacters(in: .whitespaces).lowercased()
        return model.hasSuffix("-cloud") || model.hasSuffix(":cloud") || model.contains("-cloud:")
    }

    /// The Ollama app, in /Applications or ~/Applications (where OllamaInstaller puts it). Nil when it is not installed.
    static var appURL: URL? {
        let candidates = [URL(fileURLWithPath: "/Applications/Ollama.app"), OllamaInstaller.userAppURL]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var isInstalled: Bool { appURL != nil }

    /// The user did not switch the local model off (on by default), installed or not.
    static var isSwitchedOn: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    /// Ollama is installed and the user did not switch it off (on by default). Not enough to use it: see `isEnabled`.
    static var isInstalledAndOn: Bool {
        isSwitchedOn && isInstalled
    }

    /// Models the server listed when Settings last asked; covers a models folder Dictum cannot see (OLLAMA_MODELS
    /// set only for the Ollama app).
    private static let listedModels = OSAllocatedUnfairLock<[String]>(initialState: [])

    static func rememberListedModels(_ models: [String]) {
        listedModels.withLock { $0 = models }
    }

    /// The chosen model is downloaded: its manifest is on disk, or the server listed it.
    static var hasModel: Bool {
        if let manifest = OllamaInstaller.manifestURL(for: model, modelsFolder: OllamaInstaller.modelsFolder),
           FileManager.default.fileExists(atPath: manifest.path) {
            return true
        }
        return OllamaInstaller.hasModel(listedModels.withLock { $0 }, model)
    }

    /// Dictum uses the local model: installed, switched on and the model downloaded. While the automatic setup has
    /// installed Ollama but the model is still downloading (or paused for a meeting), summaries keep coming from
    /// Claude, Apple's model or the rules instead of failing with "model missing".
    static var isEnabled: Bool {
        isInstalledAndOn && hasModel
    }

    /// True when the server answers within `timeout` seconds.
    static func isRunning(timeout: TimeInterval = 2) async -> Bool {
        var request = URLRequest(url: server.appendingPathComponent("api/version"))
        request.timeoutInterval = timeout
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Starts Ollama in the background when the server does not answer, then waits up to 30 s for it.
    /// A copy Dictum installed itself runs as `ollama serve` (no window, no onboarding); any other copy opens hidden.
    static func ensureRunning() async throws {
        // A cancelled task (a paused automatic download) must not start Ollama: its requests fail at once and
        // would read as "not running".
        try Task.checkCancellation()
        if await isRunning() { return }
        try Task.checkCancellation()
        guard let appURL else { throw Failure.notRunning }
        if OllamaServerProcess.isDictumsCopy(appURL), await OllamaServerProcess.shared.start(app: appURL) {
            // Started headless.
        } else {
            Diagnostics.log("ollama", "server neodpovídá, spouštím aplikaci")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.hides = true
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        }
        for _ in 0..<30 {
            try await Task.sleep(for: .seconds(1))
            if await isRunning() { return }
        }
        // The headless server writes to its own log; its last lines say why it did not come up.
        if OllamaServerProcess.isDictumsCopy(appURL) {
            for line in OllamaServerProcess.logTail() { Diagnostics.log("ollama", "server: \(line)") }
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
        countRequest(+1)
        defer { countRequest(-1) }
        var request = URLRequest(url: server.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        // A long transcript on a laptop can take minutes, mostly while the model reads the input.
        request.timeoutInterval = 900
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let name = model
        let context = chooseContext(characters: system.count + user.count, maxTokens: maxTokens)
        let body: [String: Any] = [
            "model": name,
            "stream": false,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            // Gemma's recommended top_k/top_p. Without the repeat penalty it looped on one sentence in long meetings.
            "options": ["num_ctx": context, "num_predict": maxTokens, "temperature": temperature ?? 0.4, "top_k": 64, "top_p": 0.95,
                        "repeat_penalty": 1.15, "repeat_last_n": 256] as [String: Any],
            // Unloads the model from memory a minute after the last request (`keepAliveSeconds`).
            "keep_alive": "\(keepAliveSeconds)s"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        Diagnostics.log("ollama", "požadavek, znaků \(user.count), model \(name)")
        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if status == 200 { answered(context: context) }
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
                        + "načteno tokenů \(read)/\(context)\(read > context * 9 / 10 ? " – vstup možná oříznutý" : "")")
        return stripThinking(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Body of the request that frees the model now: an empty generate with keep_alive 0. Ollama unloads the model
    /// once its running requests end, and does not load it for this. Pure, for the self-test.
    static func unloadBody(model: String) -> [String: Any] {
        ["model": model, "keep_alive": 0]
    }

    /// Frees the local model right away instead of a minute after the last request (`keepAliveSeconds`): the model,
    /// its KV cache and the server's caches held several GB after every summary (2026-12-10). Fire and forget, short
    /// timeout; only when the local Ollama provider is in use. Never starts Ollama.
    static func unload() {
        guard LanguageModel.provider == .ollama else { return }
        let name = model
        guard !isCloudModel(name) else { return }
        // Another request still runs (a library question, a video summary part, MCP): it keeps the model, and the
        // keep-alive frees it a minute after the last one.
        contextLock.lock()
        let busy = requestsInFlight > 0
        if !busy { loadedContext = nil }
        contextLock.unlock()
        guard !busy else { return }
        Task.detached(priority: .utility) {
            var request = URLRequest(url: server.appendingPathComponent("api/generate"))
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            guard let body = try? JSONSerialization.data(withJSONObject: unloadBody(model: name)) else { return }
            request.httpBody = body
            let status = ((try? await URLSession.shared.data(for: request))?.1 as? HTTPURLResponse)?.statusCode
            if status == 200 { Diagnostics.log("ollama", "model \(name) uvolněn z paměti") }
        }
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
        // Not `isEnabled`: that needs the model, and this is how the row finds out whether the model is there.
        if !running, OllamaConnector.isInstalledAndOn {
            try? await OllamaConnector.ensureRunning()
            running = await OllamaConnector.isRunning()
        }
        models = running ? await OllamaConnector.installedModels() : []
        if running { OllamaConnector.rememberListedModels(models) }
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
            // A pause of the automatic download (a meeting started) is not a failure; Ollama keeps the downloaded
            // part and the next pull continues from it.
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            if !cancelled { pullError = error.localizedDescription }
        }
        pulling = false
        // Refreshing from a cancelled task would read "not running" and start Ollama again.
        if !Task.isCancelled { await refresh() }
    }

    /// The chosen model is downloaded. A name without a tag matches its ":latest" download.
    var hasModel: Bool {
        OllamaInstaller.hasModel(models, OllamaConnector.model)
    }

    /// Render harness only: shows the row in a given state without asking Ollama.
    @MainActor
    func preview(running: Bool, models: [String], pulling: Bool, fraction: Double) {
        self.running = running
        self.models = models
        self.pulling = pulling
        pullFraction = fraction
        checked = true
    }
}

struct OllamaRow: View {
    @ObservedObject private var state = OllamaState.shared
    @ObservedObject private var installer = OllamaInstaller.shared
    @AppStorage(OllamaConnector.enabledDefaultsKey) private var enabled: Bool = true
    @AppStorage(OllamaConnector.modelDefaultsKey) private var model: String = OllamaConnector.defaultModel
    @AppStorage(OllamaInstaller.autoDefaultsKey) private var autoSetup: Bool = true
    /// False in the render harness: the row shows a prepared state and never asks or starts Ollama.
    var refreshes = true

    init(refreshes: Bool = true) {
        self.refreshes = refreshes
    }

    var body: some View {
        Group { content }
            .task { if refreshes { await state.refresh() } }
            // Switching off stops a running automatic download now, not at the next minute's check.
            .onChange(of: autoSetup) { _, _ in if refreshes { installer.settingsChanged() } }
            .onChange(of: enabled) { _, _ in if refreshes { installer.settingsChanged() } }
    }

    /// Why the automatic setup is waiting, when it is on; nil otherwise.
    private var notice: String? {
        guard autoSetup && enabled else { return nil }
        return installer.notice?.label
    }

    @ViewBuilder
    private var content: some View {
        if installer.phase.isActive || !OllamaConnector.isInstalled {
            // While Dictum installs Ollama the app is not there yet, so this branch also shows the progress.
            // Switching the local model off here also stops the automatic installation.
            Toggle(L10n.t("Používat lokální model"), isOn: $enabled)
            Toggle(L10n.t("Automaticky nainstalovat Ollamu a stáhnout model"), isOn: $autoSetup)
                .disabled(!enabled)
            if case .downloading(let fraction) = installer.phase {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: fraction)
                    Text(installer.phase.label ?? "")
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            } else if installer.phase.isActive {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(installer.phase.label ?? "")
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            } else {
                LabeledContent(L10n.t("Ollama")) {
                    Button(L10n.t("Stáhnout z ollama.com")) {
                        NSWorkspace.shared.open(URL(string: "https://ollama.com/download")!)
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: !autoSetup))
                }
            }
            if case .failed = installer.phase, let label = installer.phase.label {
                Text(label)
                    .font(.fig(12))
                    .foregroundStyle(.orange)
            }
            // One line on what happens next: the reason it waits (network, disk, retry after a failure, a server
            // without the app) or, with nothing in the way, that it installs by itself.
            if !installer.phase.isActive, autoSetup && enabled {
                if let notice {
                    Text(notice)
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                } else if state.running {
                    Text(OllamaInstaller.Notice.foreignServer.label)
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                } else if installer.phase == .idle {
                    Text(L10n.t("Dictum Ollamu nainstaluje samo pár minut po spuštění, mimo schůzky a ne přes mobilní data."))
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Toggle(L10n.t("Používat lokální model"), isOn: $enabled)
            Toggle(L10n.t("Automaticky nainstalovat Ollamu a stáhnout model"), isOn: $autoSetup)
                .disabled(!enabled)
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
                } else {
                    Text(L10n.t("Stahuje se…")).foregroundStyle(.secondary)
                }
            }
            if state.pulling {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: state.pullFraction)
                    Text(L10n.f("Stahuji model: %d %%", Int(state.pullFraction * 100)))
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            } else if state.running && !state.hasModel && state.checked, let notice {
                Text(notice)
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            } else if state.running && !state.hasModel && state.checked {
                Text(autoSetup && enabled
                     ? L10n.t("Model se stáhne sám jednou (asi 3,3 GB) a pak běží jen na tomto Macu.")
                     : L10n.t("Model se stáhne jednou (asi 3,3 GB) a pak běží jen na tomto Macu."))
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
