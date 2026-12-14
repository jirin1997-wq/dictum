import AppKit
import Foundation
import Network
import Security

/// Installs Ollama and downloads the summary model by itself, so colleagues get local summaries without a manual step.
///
/// A couple of minutes after launch, when Ollama is missing, the official zip is downloaded from ollama.com (redirects
/// only to Ollama's GitHub releases), unpacked in a temporary folder and accepted only when its code signature is
/// Ollama's notarized Developer ID (team 3MU9H2V9Y9), revocation checked. It goes to ~/Applications (no administrator
/// password) and its server starts headless through launchd, without the Ollama window. Then the model
/// (`OllamaConnector.model`, about 3.3 GB) downloads through the existing pull with its progress in Settings.
/// Never during a meeting or while the Whisper model is still downloading, never offline or on a metered network
/// (iPhone hotspot), never with under 8 GB of free disk; a failure waits 6 hours or the next launch.
@MainActor
final class OllamaInstaller: ObservableObject {
    static let shared = OllamaInstaller()

    enum Phase: Equatable {
        case idle
        case downloading(Double)
        case verifying
        case installing
        case starting
        case failed(String)

        /// True while a step of the installation runs (the row and the checklist show it).
        var isActive: Bool {
            switch self {
            case .idle, .failed: false
            default: true
            }
        }

        /// What the row and the checklist say for this step; nil when there is nothing to say.
        var label: String? {
            switch self {
            case .idle: nil
            case .downloading(let fraction): L10n.f("Stahuji Ollamu: %d %%", Int(fraction * 100))
            case .verifying: L10n.t("Ověřuji podpis Ollamy…")
            case .installing: L10n.t("Instaluji Ollamu…")
            case .starting: L10n.t("Spouštím Ollamu…")
            case .failed(let message): L10n.f("Instalace Ollamy selhala: %@", message)
            }
        }
    }

    /// Why the automatic setup waits or skips this time. `go`: it may run now.
    enum Gate: Equatable {
        case go
        case busy
        case whisperLoading
        case offline
        case meteredNetwork
        case lowDisk
    }

    /// Why nothing visible happens, shown in Settings and the checklist in place of the generic "installs by itself".
    enum Notice: Equatable {
        case offline
        case meteredNetwork
        case lowDisk
        case retryLater
        /// An Ollama server or CLI runs without the app (Homebrew): Dictum installs no second copy.
        case foreignServer

        var label: String {
            switch self {
            case .offline: L10n.t("Čeká na připojení k internetu.")
            case .meteredNetwork: L10n.t("Čeká na jinou síť než mobilní data.")
            case .lowDisk: L10n.t("Na disku je málo místa, model potřebuje asi 8 GB.")
            case .retryLater: L10n.t("Zkusí to znovu za pár hodin nebo po dalším spuštění.")
            case .foreignServer: L10n.t("Ollama tu běží bez aplikace (třeba z Homebrew). Dictum druhou kopii neinstaluje; pro souhrny nainstaluj aplikaci Ollama.")
            }
        }
    }

    /// Bare causes: the row composes them into "Instalace Ollamy selhala: …".
    enum InstallError: LocalizedError {
        case download(Int)
        case untrustedSource(String)
        case tooLarge
        case unzip(String)
        case notFound
        case unexpectedContent
        case signature(Int32)
        case exists

        var errorDescription: String? {
            switch self {
            case .download(let status): L10n.f("server vrátil HTTP %d", status)
            case .untrustedSource(let host): L10n.f("stahování vedlo na nepovolený server %@", host)
            case .tooLarge: L10n.t("archiv je větší než 2 GB")
            case .unzip(let text): L10n.f("archiv nejde rozbalit: %@", text)
            case .notFound: L10n.t("v archivu chybí Ollama.app")
            case .unexpectedContent: L10n.t("archiv obsahuje něco jiného než Ollama.app")
            case .signature(let status): L10n.f("stažená aplikace nemá podpis vývojáře Ollama (%d)", Int(status))
            case .exists: L10n.t("Ollama.app už existuje, nepřepisuji ji")
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var notice: Notice?

    /// Settings → Propojení: "Automaticky nainstalovat Ollamu a stáhnout model" (on by default).
    nonisolated static let autoDefaultsKey = "ollamaAutoSetup"
    /// Set once Dictum put Ollama into ~/Applications itself: its server then starts headless (see OllamaServerProcess).
    nonisolated static let installedByDictumKey = "ollamaInstalledByDictum"
    /// Redirects to the newest release on github.com/ollama/ollama.
    nonisolated static let downloadURL = URL(string: "https://ollama.com/download/Ollama-darwin.zip")!
    /// The only hosts the download may pass through: ollama.com redirects to the GitHub release, which redirects to
    /// GitHub's asset storage. Anything else (or plain http) is refused before a byte of it is written.
    nonisolated static let allowedDownloadHosts: Set<String> = [
        "ollama.com", "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"
    ]
    /// The zip is a few hundred MB; a far bigger answer is not Ollama and must not fill the disk.
    nonisolated static let maximumDownloadBytes: Int64 = 2_000_000_000
    /// Ollama's Developer ID team. The requirement accepts only a Developer ID application certificate issued by Apple
    /// to that team, so a swapped or tampered download fails even when it carries some other valid signature.
    nonisolated static let teamID = "3MU9H2V9Y9"
    nonisolated static let teamRequirement = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(teamID)\""
    /// For the download: also notarized (stapled ticket or Apple's online lookup), so a build whose notarization
    /// Apple revoked as malware fails. The download carries no quarantine flag, so Gatekeeper never looks at it.
    nonisolated static let signingRequirement = teamRequirement + " and notarized"
    /// Download check: every architecture and nested binary, strictly, with certificate revocation enforced. Offline
    /// it fails, which is fine: the setup only runs online and retries later.
    nonisolated static let installFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate
                                                     | kSecCSCheckNestedCode).union(.enforceRevocationChecks)
    /// Check before each server start: the same bundle, still Ollama's, without the network, so local summaries keep
    /// working offline.
    nonisolated static let localFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate
                                                   | kSecCSCheckNestedCode).union(.noNetworkAccess)
    /// Where the server binary sits inside Ollama.app. Not Contents/MacOS: on a case-insensitive disk "ollama" there
    /// would find the "Ollama" app binary, which opens the window instead of serving.
    nonisolated static let binaryCandidates = ["Contents/Resources/ollama", "Contents/Resources/bin/ollama"]
    /// Where Homebrew (Apple silicon, Intel) puts the Ollama CLI. With it present Dictum installs no second Ollama:
    /// both would serve on the same port and share ~/.ollama.
    nonisolated static let cliPaths = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"]
    /// The first attempt waits this long after launch, so it does not slow the start or the first dictation.
    nonisolated static let launchDelay: TimeInterval = 120
    /// How often the waiting setup looks again (cheap: a few flags, a file check).
    nonisolated static let pollInterval: TimeInterval = 60
    /// After a failure the next attempt comes no sooner (or at the next launch), never in a tight loop.
    nonisolated static let retryAfterFailure: TimeInterval = 6 * 3_600
    /// The model takes about 3.3 GB and Ollama about 1 GB; below this the Mac would run short for recordings.
    nonisolated static let minimumFreeBytes: Int64 = 8_000_000_000

    nonisolated static var autoOn: Bool {
        UserDefaults.standard.object(forKey: autoDefaultsKey) as? Bool ?? true
    }

    /// ~/Applications/Ollama.app, where Dictum installs it (no administrator password needed there).
    nonisolated static var userAppURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ollama.app")
    }

    /// Where Ollama keeps the models: OLLAMA_MODELS when set, ~/.ollama/models otherwise.
    nonisolated static var modelsFolder: URL {
        if let custom = ProcessInfo.processInfo.environment["OLLAMA_MODELS"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ollama/models")
    }

    // MARK: - Decisions (pure, checked by the selftest)

    /// Install only when nothing of Ollama is here: no app in either Applications folder, no server answering and no
    /// Homebrew CLI (its server may just not run yet), and the user wants it (Ollama on, automatic setup on).
    nonisolated static func shouldAutoInstall(installed: Bool, running: Bool, cliPresent: Bool, enabled: Bool,
                                              autoOn: Bool) -> Bool {
        autoOn && enabled && !installed && !running && !cliPresent
    }

    /// The model name is among the downloaded ones; a name without a tag matches its ":latest" download.
    nonisolated static func hasModel(_ models: [String], _ name: String) -> Bool {
        models.contains(name) || (!name.contains(":") && models.contains(name + ":latest"))
    }

    /// Download the model when the server runs without it and no download is already going (the Settings button).
    /// Only with the Ollama app installed: Dictum uses no server without it (see `OllamaConnector.isEnabled`), so a
    /// pull into a Homebrew server would be 3.3 GB it never reads.
    nonisolated static func shouldAutoPull(models: [String], model: String, installed: Bool, running: Bool,
                                           enabled: Bool, autoOn: Bool, pulling: Bool) -> Bool {
        autoOn && enabled && installed && running && !pulling && !hasModel(models, model)
    }

    /// Nothing left to set up: the Ollama app is installed and the chosen model is on disk (or the server listed it).
    /// Checked before every gate: on 2026-12-03 a Mac with both waited for "another network than mobile data" and said
    /// so in Settings, although nothing needed downloading.
    nonisolated static func isAlreadyReady(installed: Bool, hasModel: Bool) -> Bool {
        installed && hasModel
    }

    /// Whether the setup may run now. Recording or dictating first (never compete with a call), then the first Whisper
    /// download (bandwidth), no network at all, a metered or Low Data network, and the free disk space (nil: unknown,
    /// allowed). Offline and metered are waits, polled every minute, not failures.
    nonisolated static func gate(busy: Bool, whisperReady: Bool, online: Bool, expensive: Bool, constrained: Bool,
                                 freeBytes: Int64?) -> Gate {
        if busy { return .busy }
        if !whisperReady { return .whisperLoading }
        if !online { return .offline }
        if expensive || constrained { return .meteredNetwork }
        if let freeBytes, freeBytes < minimumFreeBytes { return .lowDisk }
        return .go
    }

    /// A new attempt after a failure: none yet, `retryAfterFailure` passed, or the clock was set back.
    nonisolated static func isRetryDue(now: Date, lastFailure: Date?) -> Bool {
        guard let lastFailure, lastFailure <= now else { return true }
        return now.timeIntervalSince(lastFailure) >= retryAfterFailure
    }

    /// Errors of a connection that dropped or never came up: the next minute's tick retries, no 6-hour wait.
    nonisolated static func isTransient(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost,
                .dnsLookupFailed].contains(code)
    }

    /// https on one of `allowedDownloadHosts`; anything else ends the download.
    nonisolated static func isAllowedDownloadURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return allowedDownloadHosts.contains(host)
    }

    /// The unpacked archive holds exactly Ollama.app (ditto may add __MACOSX), nothing beside it that could be
    /// moved or started instead.
    nonisolated static func isExpectedArchive(_ names: [String]) -> Bool {
        names.filter { $0 != "__MACOSX" } == ["Ollama.app"]
    }

    /// The first of `candidates` (paths relative to the app bundle) that is an executable file.
    nonisolated static func serverBinary(in app: URL, candidates: [String] = binaryCandidates,
                                         isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        candidates.map { app.appendingPathComponent($0) }.first { isExecutable($0.path) }
    }

    /// A Homebrew-style `ollama` CLI is on this Mac.
    nonisolated static func cliPresent(paths: [String] = cliPaths,
                                       isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> Bool {
        paths.contains(where: isExecutable)
    }

    /// The manifest file Ollama writes once a model is complete, e.g. gemma3:4b →
    /// manifests/registry.ollama.ai/library/gemma3/4b. Lets Dictum see the model is there without starting the server.
    nonisolated static func manifestURL(for model: String, modelsFolder: URL) -> URL? {
        let trimmed = model.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var path = trimmed
        var tag = "latest"
        if let colon = trimmed.lastIndex(of: ":"), !trimmed[colon...].contains("/") {
            path = String(trimmed[..<colon])
            tag = String(trimmed[trimmed.index(after: colon)...])
        }
        let parts = path.split(separator: "/").map(String.init)
        let full: [String]
        switch parts.count {
        case 1: full = ["registry.ollama.ai", "library", parts[0]]
        case 2: full = ["registry.ollama.ai"] + parts
        case 3: full = parts
        default: return nil
        }
        guard !tag.isEmpty, !full.contains(where: { $0.isEmpty || $0 == ".." }) else { return nil }
        return full.reduce(modelsFolder.appendingPathComponent("manifests")) { $0.appendingPathComponent($1) }
            .appendingPathComponent(tag)
    }

    /// True when both signing requirements parse (a typo in one would reject every download or every start).
    nonisolated static func requirementCompiles() -> Bool {
        [teamRequirement, signingRequirement].allSatisfy { text in
            var requirement: SecRequirement?
            return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess && requirement != nil
        }
    }

    /// errSecSuccess when `app` meets `requirement` with `flags` (by default: the download check).
    nonisolated static func signatureStatus(_ app: URL, requirement text: String = signingRequirement,
                                            flags: SecCSFlags = installFlags) -> OSStatus {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let created = SecStaticCodeCreateWithPath(app as CFURL, [], &code)
        guard created == errSecSuccess, let code else { return created == errSecSuccess ? errSecCSStaticCodeNotFound : created }
        let parsed = SecRequirementCreateWithString(text as CFString, [], &requirement)
        guard parsed == errSecSuccess, let requirement else { return parsed }
        return SecStaticCodeCheckValidity(code, flags, requirement)
    }

    /// Free space for the home folder's volume, as macOS counts it for important downloads; nil when unknown.
    nonisolated static func freeDiskBytes() -> Int64? {
        let values = try? FileManager.default.homeDirectoryForCurrentUser
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    // MARK: - Automatic setup

    private var busy: () -> Bool = { true }
    private var meetingRecording: () -> Bool = { true }
    private var whisperReady: () -> Bool = { false }
    private var toast: (String, String) -> Void = { _, _ in }
    private var timer: Timer?
    private var runTask: Task<Void, Never>?
    private var runID: UUID?
    private var lastFailure: Date?
    private var lastGate: Gate?
    /// The model is there: nothing more to do in this run of Dictum.
    private var finished = false
    private var startToastShown = false
    private var foreignLogged = false
    private var started = false
    private let pathMonitor = NWPathMonitor()
    /// Until the monitor's first answer (it comes at once) the network counts as usable.
    private var online = true
    private var expensive = false
    private var constrained = false

    private init() {}

    /// Called once from AppModel.start. `busy`: a meeting records or finalizes, or a dictation runs. `meetingRecording`
    /// also stops a download already going (a call needs the bandwidth); it resumes later where it stopped.
    func startAutomatic(busy: @escaping () -> Bool, meetingRecording: @escaping () -> Bool,
                        whisperReady: @escaping () -> Bool, toast: @escaping (String, String) -> Void) {
        guard !started else { return }
        started = true
        // Registers its quit observer now, so a server job left by a crashed run is stopped when Dictum quits.
        _ = OllamaServerProcess.shared
        self.busy = busy
        self.meetingRecording = meetingRecording
        self.whisperReady = whisperReady
        self.toast = toast
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied, expensive = path.isExpensive, constrained = path.isConstrained
            Task { @MainActor in
                self?.online = online
                self?.expensive = expensive
                self?.constrained = constrained
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "dictum.ollama.network"))
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchDelay) { [weak self] in
            guard let self, !self.finished else { return }
            self.tick()
            self.timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { _ in
                Task { @MainActor in OllamaInstaller.shared.tick() }
            }
            self.timer?.tolerance = 10
        }
    }

    /// A switch in Settings changed: act on it now rather than at the next minute's tick, so switching off stops a
    /// running download at once. Before the launch delay has passed nothing starts early.
    func settingsChanged() {
        guard started, !finished, timer != nil || runTask != nil else { return }
        tick()
    }

    private func tick() {
        let wanted = Self.autoOn && OllamaConnector.isSwitchedOn
        if let runTask {
            // A running setup stops for a meeting, a lost or metered network or a switch turned off; a later tick
            // resumes it. The reference stays until the task has really ended (its completion clears it), so no
            // second run starts while the first still unpacks or checks the signature.
            if !runTask.isCancelled && (!wanted || meetingRecording() || !online || expensive || constrained) {
                Diagnostics.log("ollama", "automatická instalace pozastavena (schůzka, síť nebo vypnuto)")
                runTask.cancel()
            }
            return
        }
        // Ollama and the model are already here: done, before any network, disk or meeting check.
        if !finished, Self.isAlreadyReady(installed: OllamaConnector.isInstalled, hasModel: OllamaConnector.hasModel) {
            Diagnostics.log("ollama", "Ollama i model \(OllamaConnector.model) jsou nainstalované, automatická instalace není potřeba")
            finish(toast: false)
            return
        }
        guard wanted else {
            notice = nil
            return
        }
        guard !finished, Self.isRetryDue(now: Date(), lastFailure: lastFailure) else { return }
        let gate = Self.gate(busy: busy(), whisperReady: whisperReady(), online: online, expensive: expensive,
                             constrained: constrained, freeBytes: Self.freeDiskBytes())
        if gate != lastGate {
            lastGate = gate
            if gate != .go { Diagnostics.log("ollama", "automatická instalace čeká: \(gate)") }
        }
        switch gate {
        case .go: notice = nil
        case .offline:
            notice = .offline
            return
        case .meteredNetwork:
            notice = .meteredNetwork
            return
        case .lowDisk:
            // Not worth asking every minute: the disk rarely frees 8 GB by itself.
            notice = .lowDisk
            lastFailure = Date()
            return
        case .busy, .whisperLoading:
            notice = nil
            return
        }
        let id = UUID()
        runID = id
        runTask = Task { [weak self] in
            await self?.run()
            if self?.runID == id { self?.runTask = nil }
        }
    }

    private func run() async {
        let model = OllamaConnector.model
        // The model is already on disk: nothing to do, and the user's Ollama is not started for nothing.
        if let manifest = Self.manifestURL(for: model, modelsFolder: Self.modelsFolder),
           FileManager.default.fileExists(atPath: manifest.path) {
            finish(toast: false)
            return
        }
        var running = await OllamaConnector.isRunning()
        let cli = Self.cliPresent()
        if Self.shouldAutoInstall(installed: OllamaConnector.isInstalled, running: running, cliPresent: cli,
                                  enabled: OllamaConnector.isSwitchedOn, autoOn: Self.autoOn) {
            do {
                try await install()
            } catch {
                if !Self.isCancellation(error) { fail(error, step: "instalace") }
                return
            }
        } else if !OllamaConnector.isInstalled {
            // A server or CLI without the app (Homebrew): no second copy, and no model pull Dictum would not use.
            if !foreignLogged {
                foreignLogged = true
                Diagnostics.log("ollama", cli ? "Ollama CLI nalezena, neinstaluji" : "Ollama server běží bez aplikace, neinstaluji")
            }
            notice = .foreignServer
            lastFailure = Date()
            return
        }
        guard !Task.isCancelled else { return }
        if !running {
            do {
                try await OllamaConnector.ensureRunning()
                running = true
            } catch {
                if !Self.isCancellation(error) && !Task.isCancelled { fail(error, step: "spuštění") }
                return
            }
        }
        let models = await OllamaConnector.installedModels()
        let state = OllamaState.shared
        guard !Task.isCancelled else { return }
        guard Self.shouldAutoPull(models: models, model: model, installed: OllamaConnector.isInstalled, running: running,
                                  enabled: OllamaConnector.isSwitchedOn, autoOn: Self.autoOn, pulling: state.pulling) else {
            if Self.hasModel(models, model) { finish(toast: false) }
            return
        }
        if !startToastShown {
            startToastShown = true
            toast(L10n.t("Stahuji model pro souhrny (3,3 GB)"),
                  L10n.t("Souhrny a názvy schůzek pak píše model přímo na tomto Macu. Stahuje se jednou, na pozadí."))
        }
        Diagnostics.log("ollama", "automaticky stahuji model \(model)")
        await state.pullModel()
        if Task.isCancelled {
            Diagnostics.log("ollama", "stahování modelu pozastaveno, naváže později")
            return
        }
        if state.hasModel {
            finish(toast: true)
        } else {
            fail(OllamaConnector.Failure.http(0, state.pullError ?? L10n.t("stažení se nespustilo")), step: "model")
        }
    }

    private nonisolated static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func finish(toast show: Bool) {
        finished = true
        notice = nil
        timer?.invalidate()
        timer = nil
        pathMonitor.cancel()
        if show {
            Diagnostics.log("ollama", "automatická instalace hotová, model \(OllamaConnector.model) připraven")
            if !meetingRecording() {
                toast(L10n.t("Model pro souhrny je připravený"), L10n.t("Souhrny schůzek teď vznikají přímo na tomto Macu."))
            }
        }
    }

    private func fail(_ error: Error, step: String) {
        // Offline is a wait, not a failure: Wi-Fi often joins a minute after the lid opens. The pull reports a lost
        // network only as text from Ollama, so the monitor's state counts too.
        if !online || Self.isTransient(error) {
            notice = .offline
            Diagnostics.log("ollama", "automatická instalace (\(step)) bez sítě: \(error.localizedDescription), zkusí znovu")
            return
        }
        lastFailure = Date()
        notice = .retryLater
        Diagnostics.log("ollama", "automatická instalace selhala (\(step)): \(error.localizedDescription), další pokus za 6 h nebo po spuštění")
    }

    // MARK: - Installing Ollama

    /// Downloads, unpacks and checks Ollama, moves it to ~/Applications and starts its server headless.
    /// Throws without touching ~/Applications when anything does not check out.
    func install() async throws {
        // Another install is still winding down (a paused one unpacking or checking): not now, and not a failure.
        guard !phase.isActive else { throw CancellationError() }
        if OllamaConnector.isInstalled { throw InstallError.exists }
        // One fixed folder: a download cut short by a quit or crash is cleared by the next attempt instead of
        // leaving hundreds of MB in the temporary folder.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-ollama-install", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            phase = .downloading(0)
            Diagnostics.log("ollama", "není nainstalovaná, stahuji ji z ollama.com")
            let zip = folder.appendingPathComponent("Ollama-darwin.zip")
            try await Self.download(Self.downloadURL, to: zip) { [weak self] fraction in
                self?.phase = .downloading(fraction)
            }
            try Task.checkCancellation()
            phase = .verifying
            let unpacked = folder.appendingPathComponent("unpacked")
            let unzip = try await Self.runTool("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
            guard unzip.status == 0 else { throw InstallError.unzip(String(unzip.output.prefix(200))) }
            let app = try Self.unpackedApp(in: unpacked)
            // Checked in the temporary folder, before the app goes anywhere it could be started from.
            let status = await Task.detached(priority: .utility) { Self.signatureStatus(app) }.value
            guard status == errSecSuccess else {
                Diagnostics.log("ollama", "podpis stažené Ollamy nesouhlasí (\(status)), neinstaluji ji")
                throw InstallError.signature(status)
            }
            try Task.checkCancellation()
            phase = .installing
            // Never over an existing copy: the user may have installed one meanwhile.
            let target = Self.userAppURL
            guard !OllamaConnector.isInstalled, !FileManager.default.fileExists(atPath: target.path) else { throw InstallError.exists }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: app, to: target)
            // What landed in ~/Applications must be what was checked; anything else goes away again.
            let moved = await Task.detached(priority: .utility) {
                Self.signatureStatus(target, requirement: Self.teamRequirement, flags: Self.localFlags)
            }.value
            guard moved == errSecSuccess else {
                Diagnostics.log("ollama", "podpis Ollamy po přesunu nesouhlasí (\(moved)), odstraňuji ji")
                try? FileManager.default.removeItem(at: target)
                throw InstallError.signature(moved)
            }
            UserDefaults.standard.set(true, forKey: Self.installedByDictumKey)
            Diagnostics.log("ollama", "nainstalována do ~/Applications")
            phase = .starting
            try await OllamaConnector.ensureRunning()
            phase = .idle
        } catch {
            phase = Self.isCancellation(error) ? .idle : .failed(error.localizedDescription)
            throw error
        }
    }

    /// The unpacked Ollama.app: the archive's only entry, a real folder and not a link (a link would be checked at
    /// its target but moved as the link itself).
    nonisolated static func unpackedApp(in folder: URL) throws -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard names.contains("Ollama.app") else { throw InstallError.notFound }
        guard isExpectedArchive(names) else { throw InstallError.unexpectedContent }
        let app = folder.appendingPathComponent("Ollama.app")
        let values = try? app.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values?.isSymbolicLink == false, values?.isDirectory == true else { throw InstallError.unexpectedContent }
        return app
    }

    /// Downloads `url` to `destination`, reporting the fraction on the main actor. Cancelling the task stops it.
    /// Only through `allowedDownloadHosts` over https, and no more than `maximumDownloadBytes`.
    nonisolated static func download(_ url: URL, to destination: URL, progress: @escaping @MainActor (Double) -> Void) async throws {
        let delegate = DownloadProgress(limit: maximumDownloadBytes) { fraction in Task { @MainActor in progress(fraction) } }
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await URLSession.shared.download(from: url, delegate: delegate)
        } catch {
            if let rejection = delegate.rejection { throw rejection }
            throw error
        }
        if let rejection = delegate.rejection {
            try? FileManager.default.removeItem(at: file)
            throw rejection
        }
        guard isAllowedDownloadURL(response.url) else {
            try? FileManager.default.removeItem(at: file)
            throw InstallError.untrustedSource(response.url?.host ?? "?")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw InstallError.download(status)
        }
        try FileManager.default.moveItem(at: file, to: destination)
    }

    /// Runs a command-line tool off the main thread and returns its exit status and output.
    nonisolated static func runTool(_ tool: String, _ arguments: [String]) async throws -> (status: Int32, output: String) {
        try await Task.detached(priority: .utility) { try UpdateChecker.run(tool, arguments) }.value
    }

    /// Render harness only: shows the row in a given step without installing anything.
    func preview(_ phase: Phase, notice: Notice? = nil) {
        self.phase = phase
        self.notice = notice
    }
}

/// Reports a download's progress in whole percent, so the view is not redrawn for every packet. Also refuses a
/// redirect off the allowed hosts and stops a download that grows past the limit.
private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: (Double) -> Void
    private let limit: Int64
    private var observation: NSKeyValueObservation?
    private var lastPercent = -1
    private let lock = NSLock()
    private var rejected: OllamaInstaller.InstallError?

    /// Why the download was stopped, when it was refused rather than failed.
    var rejection: OllamaInstaller.InstallError? {
        lock.withLock { rejected }
    }

    init(limit: Int64, report: @escaping (Double) -> Void) {
        self.limit = limit
        self.report = report
    }

    private func reject(_ error: OllamaInstaller.InstallError) {
        lock.withLock { if rejected == nil { rejected = error } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if OllamaInstaller.isAllowedDownloadURL(request.url) {
            completionHandler(request)
        } else {
            Diagnostics.log("ollama", "přesměrování na \(request.url?.host ?? "?") odmítnuto")
            reject(.untrustedSource(request.url?.host ?? "?"))
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [weak self, weak task] progress, _ in
            guard let self else { return }
            // The announced size or the bytes so far over the limit: stop before the disk fills.
            if progress.totalUnitCount > self.limit || progress.completedUnitCount > self.limit {
                self.reject(.tooLarge)
                task?.cancel()
                return
            }
            let percent = Int(progress.fractionCompleted * 100)
            guard percent != self.lastPercent else { return }
            self.lastPercent = percent
            self.report(progress.fractionCompleted)
        }
    }
}

/// The Ollama server Dictum started itself (`ollama serve` from the bundle it installed), without the Ollama app's
/// window or menu bar item. It runs as a launchd job of its own, not as a child of Dictum: macOS would otherwise count
/// Dictum as responsible for it, and a server listening on a port would run with Dictum's microphone, accessibility
/// and screen recording grants. The job gets only HOME, PATH, OLLAMA_MODELS and LLAMA_ARG_CACHE_RAM, writes its output to a log file
/// (closing Dictum never breaks its pipe), and is stopped when Dictum quits. A server someone else started is never
/// touched.
@MainActor
final class OllamaServerProcess {
    static let shared = OllamaServerProcess()
    nonisolated static let label = "com.jirinovak.dictum.ollama-serve"
    private var startedHere = false

    /// The job description, in Application Support (not ~/Library/LaunchAgents, so it never starts at login).
    nonisolated static var plistURL: URL { Diagnostics.folder.appendingPathComponent("ollama-serve.plist") }
    /// The server's own output, truncated at each start.
    nonisolated static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Dictum/ollama-serve.log")
    }
    private nonisolated static var domain: String { "gui/\(getuid())" }

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { OllamaServerProcess.shared.stop() }
        }
    }

    /// True when Dictum installed this copy itself (then it may run it headless).
    nonisolated static func isDictumsCopy(_ app: URL) -> Bool {
        UserDefaults.standard.bool(forKey: OllamaInstaller.installedByDictumKey)
            && app.standardizedFileURL.path == OllamaInstaller.userAppURL.standardizedFileURL.path
    }

    /// The launchd job: the verified binary with "serve", a minimal environment, run once when loaded (it is loaded
    /// only by `start`), never restarted by launchd (Dictum starts it again when it needs it).
    nonisolated static func jobDescription(binary: URL, home: String, modelsFolder: String?, log: String) -> [String: Any] {
        // LLAMA_ARG_CACHE_RAM=0: no prompt cache in RAM. llama-server kept one after every request (about 320 MB each,
        // 2.9-3.6 GB after one summary, 2026-12-10), and Dictum's requests never share a prompt that could reuse it.
        var environment = ["HOME": home, "PATH": "/usr/bin:/bin", "LLAMA_ARG_CACHE_RAM": "0"]
        if let modelsFolder, !modelsFolder.isEmpty { environment["OLLAMA_MODELS"] = modelsFolder }
        return [
            "Label": label,
            "ProgramArguments": [binary.path, "serve"],
            "EnvironmentVariables": environment,
            "RunAtLoad": true,
            "KeepAlive": false,
            "StandardOutPath": log,
            "StandardErrorPath": log,
            "ExitTimeOut": 5
        ]
    }

    /// Starts `ollama serve` from `app` once the bundle there still carries Ollama's signature (its nested-code check
    /// covers the server binary). False when it does not, has no server binary or launchd refuses; the caller then
    /// opens the app the usual way.
    func start(app: URL) async -> Bool {
        guard let binary = OllamaInstaller.serverBinary(in: app) else {
            Diagnostics.log("ollama", "v aplikaci chybí serverová binárka, otevírám aplikaci")
            return false
        }
        // The download was checked once; whatever sits at this path now (replaced, swapped) is checked again before
        // it runs, without the network so local summaries work offline.
        let status = await Task.detached(priority: .userInitiated) {
            OllamaInstaller.signatureStatus(app, requirement: OllamaInstaller.teamRequirement, flags: OllamaInstaller.localFlags)
        }.value
        guard status == errSecSuccess else {
            Diagnostics.log("ollama", "Ollama v ~/Applications nemá podpis Ollamy (\(status)), nespouštím ji bez okna")
            UserDefaults.standard.removeObject(forKey: OllamaInstaller.installedByDictumKey)
            return false
        }
        let models = ProcessInfo.processInfo.environment["OLLAMA_MODELS"]
        let result = await Task.detached(priority: .userInitiated) { () -> (Int32, String) in
            Self.bootstrap(binary: binary, modelsFolder: models)
        }.value
        guard result.0 == 0 else {
            Diagnostics.log("ollama", "launchd server nespustil (\(result.0)): \(result.1.prefix(200))")
            return false
        }
        startedHere = true
        Diagnostics.log("ollama", "spouštím server bez okna (launchd)")
        return true
    }

    /// Writes the job and loads it. A job left by an earlier run (a crash) is removed first, or loading would fail.
    private nonisolated static func bootstrap(binary: URL, modelsFolder: String?) -> (Int32, String) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: logURL)
            let job = jobDescription(binary: binary, home: manager.homeDirectoryForCurrentUser.path,
                                     modelsFolder: modelsFolder, log: logURL.path)
            let data = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            _ = try? UpdateChecker.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
            let loaded = try UpdateChecker.run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
            return (loaded.status, loaded.output)
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    /// The last lines of the server's log, for the diagnostics log when it did not come up.
    nonisolated static func logTail(lines: Int = 5) -> [String] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").suffix(lines).map { String($0.prefix(200)) }
    }

    /// Stops the server only when Dictum started it (this run, or a run that crashed and left its job). launchd stops
    /// it gracefully after Dictum has gone; quitting does not wait for it.
    func stop() {
        guard startedHere || FileManager.default.fileExists(atPath: Self.plistURL.path) else { return }
        startedHere = false
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootout", "\(Self.domain)/\(Self.label)"]
        try? process.run()
        try? FileManager.default.removeItem(at: Self.plistURL)
    }
}
