import AppKit
import CoreGraphics
import Foundation
import Security

/// Updates from the GitHub releases of the Dictum repository (`DictumUpdateRepo` in Info.plist, "owner/name").
/// No third-party updater: the newest release is read from the public GitHub API, its `.dmg` is downloaded, and the
/// app inside is installed only when it is signed with the same certificate as the running Dictum (its designated
/// requirement). The same signature also keeps the permissions macOS granted (microphone, screen and audio,
/// accessibility). Meetings, voices and settings live outside the app, so an update keeps them.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    struct Release: Equatable {
        let version: String
        let notes: String
        let download: URL
        let page: URL?
    }

    @Published private(set) var available: Release?
    @Published private(set) var checking = false
    @Published private(set) var installing = false
    /// The last time GitHub answered a check (persisted, so the schedule survives restarts and sleep).
    @Published private(set) var lastChecked: Date?
    @Published var message: String?

    static let autoCheckKey = "updatesAutoCheck"
    static let lastCheckKey = "updatesLastCheck"
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    /// The last request that reached GitHub, answered or not (403, 5xx count too); keeps a failing server from being
    /// asked more often than the gap. A request that never left this Mac (offline) is not counted.
    private var lastAttempt: Date?
    /// GitHub's last answer and when it came (in memory only): `install` reuses an answer under `minimumCheckGap` old
    /// instead of asking again a minute after the check that found the release.
    private var lastAnswer: (release: Release?, at: Date)?
    /// What `start` was given, so every find is handled the same way, whichever check made it (`handleFound`).
    private var canQuit: (() -> Bool)?
    private var onFound: ((Release) -> Void)?
    /// The release waiting for an idle Mac (`installWhenIdle`); a later, newer find replaces it.
    private var pendingRelease: Release?
    /// The release last offered with a toast (automatic installs off), so frequent wake checks do not repeat it.
    private var lastOffer: (version: String, at: Date)?

    /// GitHub allows 60 unauthenticated requests an hour per IP, and colleagues share the company IP: automatic checks
    /// never come closer than this. The "Zkontrolovat teď" button is exempt.
    nonisolated static let minimumCheckGap: TimeInterval = 600
    /// A regular check is due this long after the last answered one.
    nonisolated static let regularCheckInterval: TimeInterval = 6 * 3_600
    /// After the Mac wakes, a shorter rule: a laptop that sleeps a lot would otherwise rarely reach the regular one.
    nonisolated static let wakeCheckInterval: TimeInterval = 3_600
    /// How often the cheap timer asks whether a check is due. Timers stop during sleep, so it only polls the
    /// persisted `lastChecked` instead of counting 6 hours itself.
    nonisolated static let pollInterval: TimeInterval = 30 * 60

    private init() {
        lastChecked = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date
    }

    /// "owner/name" of the repository with the releases; nil turns updates off (a build without it).
    static var repository: String? {
        let value = (Bundle.main.object(forInfoDictionaryKey: "DictumUpdateRepo") as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        return value.contains("/") ? value : nil
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var autoCheck: Bool {
        UserDefaults.standard.object(forKey: autoCheckKey) as? Bool ?? true
    }

    /// "v0.2.1" > "0.2" — numeric parts compared in order, missing parts are 0.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ text: String) -> [Int] {
            text.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                .split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        }
        let a = parts(candidate), b = parts(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The newest release from the GitHub API answer, with the first `.dmg` asset; nil when there is none.
    nonisolated static func release(fromGitHub data: Data) -> Release? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              json["draft"] as? Bool != true, json["prerelease"] as? Bool != true,
              let assets = json["assets"] as? [[String: Any]],
              let dmg = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".dmg") == true }),
              let link = (dmg["browser_download_url"] as? String).flatMap(URL.init(string:)),
              link.scheme == "https" else { return nil }
        let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        return Release(version: version, notes: json["body"] as? String ?? "", download: link,
                       page: (json["html_url"] as? String).flatMap(URL.init(string:)))
    }

    static let autoInstallKey = "updatesAutoInstall"

    /// Install a found update by itself, while nobody uses the Mac and Dictum has nothing running (on by default).
    static var autoInstall: Bool {
        UserDefaults.standard.object(forKey: autoInstallKey) as? Bool ?? true
    }

    /// The Mac counts as unused after this long without a key press, click or mouse move.
    static let idleBeforeInstall: TimeInterval = 300
    private var idleTimer: Timer?

    /// Seconds since the last keyboard or mouse input on this Mac.
    nonisolated static func secondsSinceInput() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// True when an update may install now: switched on, Dictum idle (`canQuit`), and the user away `idleBeforeInstall`.
    nonisolated static func mayInstallQuietly(autoInstall: Bool, dictumIdle: Bool, secondsSinceInput: TimeInterval) -> Bool {
        autoInstall && dictumIdle && secondsSinceInput >= idleBeforeInstall
    }

    /// True when a check may run: `lastCheck` is at least `minimumGap` old, and never closer than `minimumCheckGap`
    /// (the shared GitHub rate limit). No check yet, or one dated in the future (the clock was set back), is due.
    nonisolated static func isCheckDue(now: Date, lastCheck: Date?, minimumGap: TimeInterval) -> Bool {
        guard let lastCheck, lastCheck <= now else { return true }
        return now.timeIntervalSince(lastCheck) >= max(minimumGap, minimumCheckGap)
    }

    /// Which release `install` should install. When GitHub answered (`fresh`), its answer decides: a release found
    /// earlier may have been pulled since, so `given` never wins over it, and nothing installs when it has nothing
    /// newer than the `current` app. Without an answer (offline, rate limit) the `given` one found earlier installs.
    nonisolated static func releaseToInstall(given: Release, fresh: Release?, current: String) -> Release? {
        guard let fresh else { return isNewer(given.version, than: current) ? given : nil }
        return isNewer(fresh.version, than: current) ? fresh : nil
    }

    /// False for a request that never reached GitHub (offline, Wi-Fi or VPN not back after wake, no DNS): it costs
    /// nothing against the rate limit, so it must not hold back the next due check.
    nonisolated static func reachedGitHub(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return true }
        let offline: [URLError.Code] = [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                                        .cannotConnectToHost, .timedOut, .dnsLookupFailed, .dataNotAllowed]
        return !offline.contains(error.code)
    }

    /// True when an automatic check may run now: the last answered one is `interval` old (nil: any age, the launch
    /// check, since `available` lives only in memory) and the last request that reached GitHub `minimumCheckGap` old.
    private func isDue(after interval: TimeInterval?) -> Bool {
        let now = Date()
        if let interval, !Self.isCheckDue(now: now, lastCheck: lastChecked, minimumGap: interval) { return false }
        return Self.isCheckDue(now: now, lastCheck: lastAttempt, minimumGap: Self.minimumCheckGap)
    }

    /// Settings → Aktualizace opened: checks when the last check is older than `minimumCheckGap`, so the panel never
    /// shows a stale version. The panel shows a find, so no toast; an automatic install is armed as for any check.
    func checkIfStale() {
        guard Self.repository != nil, Self.autoCheck, !checking, !installing, isDue(after: Self.minimumCheckGap) else { return }
        Task {
            if let found = await check() { handleFound(found, offer: false) }
        }
    }

    /// The "Zkontrolovat teď" button: asks GitHub at once (exempt from the gap) and handles a find like any check.
    func checkNow() async {
        if let found = await check() { handleFound(found, offer: false) }
    }

    /// Every find goes here, whichever check made it (launch, wake, poll, Settings, the button), so a check outside
    /// the schedule never swallows one: with automatic installs on it waits for an idle Mac (a newer find replaces the
    /// waiting one), otherwise `onFound` offers it once (`offer`, false where the Settings panel already shows it).
    private func handleFound(_ found: Release, offer: Bool) {
        guard let canQuit else { return }
        if Self.autoCheck && Self.autoInstall {
            installWhenIdle(found, canQuit: canQuit)
        } else if offer, found.version != UserDefaults.standard.string(forKey: "updateSkipped"), shouldOffer(found) {
            lastOffer = (found.version, Date())
            onFound?(found)
        }
    }

    /// A minute after launch, a minute after each wake (when the last check is an hour old) and from a half-hourly
    /// timer (when it is 6 hours old), unless switched off in Settings. Timers do not run while the Mac sleeps, so
    /// the schedule hangs on the persisted `lastChecked`, not on a timer counting 6 hours. A newer version installs by
    /// itself once the Mac and Dictum are idle (`canQuit`); with automatic installs off, `onFound` offers it.
    func start(canQuit: @escaping () -> Bool, onFound: @escaping (Release) -> Void) {
        guard Self.repository != nil else { return }
        self.canQuit = canQuit
        self.onFound = onFound
        timer?.invalidate()
        let run = { [weak self] (interval: TimeInterval?) in
            Task { @MainActor in
                guard let self, Self.autoCheck, !self.installing, !self.checking, self.isDue(after: interval) else { return }
                guard let found = await self.check() else { return }
                self.handleFound(found, offer: true)
            }
        }
        // At launch only the gap since the last request counts, not the persisted last check: a relaunch within
        // minutes would otherwise leave `available` empty (no badge, nothing armed) until the next due check.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { run(nil) }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { _ in run(Self.regularCheckInterval) }
        timer?.tolerance = 60
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        // A minute after wake, so Wi-Fi or VPN is back before GitHub is asked.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { run(Self.wakeCheckInterval) }
        }
    }

    /// A toast for a new version shows once per version, and again only after the regular interval.
    private func shouldOffer(_ release: Release) -> Bool {
        guard let lastOffer, lastOffer.version == release.version else { return true }
        return Date().timeIntervalSince(lastOffer.at) >= Self.regularCheckInterval
    }

    /// Checks every minute whether the update may install now (`mayInstallQuietly`), then installs it. A later find
    /// of a newer release replaces the waiting one; `install` asks GitHub once more right before downloading anyway.
    private func installWhenIdle(_ release: Release, canQuit: @escaping () -> Bool) {
        let waiting = idleTimer?.isValid == true ? pendingRelease : nil
        // Already waiting for this version or a newer one: keep that.
        if let waiting, !Self.isNewer(release.version, than: waiting.version) { return }
        if let waiting {
            Diagnostics.log("aktualizace", "čekající instalace přechází z verze \(waiting.version) na novější \(release.version)")
        } else {
            Diagnostics.log("aktualizace", "verze \(release.version) se nainstaluje sama, až bude Mac chvíli nečinný")
        }
        pendingRelease = release
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.installing,
                      Self.mayInstallQuietly(autoInstall: Self.autoInstall, dictumIdle: canQuit(),
                                             secondsSinceInput: Self.secondsSinceInput()) else { return }
                self.idleTimer?.invalidate()
                let target = self.pendingRelease ?? release
                self.pendingRelease = nil
                // Not installed (download or signature failed): the next due check finds it again and re-arms this.
                await self.install(target, canQuit: canQuit)
            }
        }
    }

    /// The version an automatic update replaced, read once at the next launch for the "Dictum aktualizováno" note.
    static let updatedFromKey = "updatedFromVersion"

    /// The release note of an automatic update that just finished (nil when none), read once.
    static func takeUpdateNote() -> (from: String, to: String)? {
        guard let from = UserDefaults.standard.string(forKey: updatedFromKey) else { return nil }
        UserDefaults.standard.removeObject(forKey: updatedFromKey)
        return from == currentVersion ? nil : (from, currentVersion)
    }

    /// Asks GitHub for its latest release: nil when it answers without a usable one (none published, no disk image),
    /// throws when there is no answer (offline, timeout, rate limit). An answer is remembered as the last check.
    private func fetchLatest(timeout: TimeInterval = 20) async throws -> Release? {
        guard let repository = Self.repository,
              let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Dictum-updater", forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // Only a request GitHub received counts toward the gap: an offline one right after wake must not block
            // the wake check a minute later.
            if Self.reachedGitHub(error) { lastAttempt = Date() }
            throw error
        }
        lastAttempt = Date()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // 404: the repository has no release yet, a real answer. Anything else (403 rate limit, 5xx) is no answer.
        guard status == 200 || status == 404 else {
            throw NSError(domain: "DictumUpdate", code: status, userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"])
        }
        let now = Date()
        lastChecked = now
        UserDefaults.standard.set(now, forKey: Self.lastCheckKey)
        let release = status == 200 ? Self.release(fromGitHub: data) : nil
        lastAnswer = (release, now)
        return release
    }

    /// Asks GitHub for the newest release. Returns it when it is newer than this build.
    @discardableResult
    func check() async -> Release? {
        guard Self.repository != nil else { return nil }
        checking = true
        defer { checking = false }
        do {
            guard let release = try await fetchLatest() else {
                message = L10n.t("Žádná vydaná verze nenalezena.")
                available = nil
                return nil
            }
            if Self.isNewer(release.version, than: Self.currentVersion) {
                available = release
                message = nil
                Diagnostics.log("aktualizace", "dostupná verze \(release.version) (nainstalovaná \(Self.currentVersion))")
                return release
            }
            available = nil
            message = L10n.f("Máš nejnovější verzi (%@).", Self.currentVersion)
        } catch {
            message = L10n.f("Kontrola selhala: %@", error.localizedDescription)
        }
        return nil
    }

    enum UpdateError: LocalizedError {
        case notFound
        case signature
        case mount(String)

        var errorDescription: String? {
            switch self {
            case .notFound: L10n.t("V balíčku není Dictum.app.")
            case .signature: L10n.t("Nová verze není podepsaná stejně jako ta nainstalovaná, neinstaluji ji.")
            case .mount(let text): L10n.f("Balíček nejde otevřít: %@", text)
            }
        }
    }

    /// Downloads the newest release, checks its signature against this app, replaces this app and starts the new one.
    /// `canQuit` is asked first (no recording or transcript work in progress). `given` may be hours or days old (the
    /// one shown in Settings or waiting for an idle Mac), so GitHub is asked again right before the download and its
    /// answer decides (`releaseToInstall`); an answer under `minimumCheckGap` old is reused instead of asking again.
    func install(_ given: Release, canQuit: () -> Bool) async {
        guard !installing else { return }
        guard canQuit() else {
            message = L10n.t("Dictum teď nahrává nebo zpracovává schůzku. Aktualizuj, až doběhne.")
            return
        }
        installing = true
        defer { installing = false }
        message = L10n.t("Stahuji novou verzi…")
        // An old toast or a waiting install may hold an older release than a later check found; without a GitHub
        // answer the newer known one installs, not the older one.
        var known = given
        if let available, Self.isNewer(available.version, than: given.version) {
            Diagnostics.log("aktualizace", "místo verze \(given.version) beru novější už nalezenou \(available.version)")
            known = available
        }
        var fresh: Release?
        let now = Date()
        if let lastAnswer, lastAnswer.at <= now, now.timeIntervalSince(lastAnswer.at) < Self.minimumCheckGap {
            fresh = lastAnswer.release
        } else {
            do {
                fresh = try await fetchLatest(timeout: 15)
            } catch {
                Diagnostics.log("aktualizace", "nejnovější verzi nejde ověřit (\(error.localizedDescription)), instaluji \(known.version)")
            }
        }
        guard let release = Self.releaseToInstall(given: known, fresh: fresh, current: Self.currentVersion) else {
            Diagnostics.log("aktualizace", "GitHub neuvádí nic novějšího než nainstalovaná \(Self.currentVersion), verzi \(known.version) neinstaluji")
            available = nil
            message = L10n.f("Máš nejnovější verzi (%@).", Self.currentVersion)
            return
        }
        if release != known {
            if Self.isNewer(release.version, than: known.version) {
                Diagnostics.log("aktualizace", "instaluji novější verzi \(release.version) místo dříve nalezené \(known.version)")
            } else {
                Diagnostics.log("aktualizace", "verzi \(known.version) GitHub už neuvádí jako nejnovější, instaluji \(release.version)")
            }
            available = release
        }
        // The fresh request took a moment; a recording may have started meanwhile.
        guard canQuit() else {
            message = L10n.t("Dictum teď nahrává nebo zpracovává schůzku. Aktualizuj, až doběhne.")
            return
        }
        do {
            let (file, _) = try await URLSession.shared.download(from: release.download)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dmg = folder.appendingPathComponent("Dictum.dmg")
            try FileManager.default.moveItem(at: file, to: dmg)
            let mount = folder.appendingPathComponent("mount")
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
            let attach = try Self.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path])
            guard attach.status == 0 else { throw UpdateError.mount(attach.output) }
            let newApp = mount.appendingPathComponent("Dictum.app")
            guard FileManager.default.fileExists(atPath: newApp.path) else {
                _ = try? Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"])
                throw UpdateError.notFound
            }
            guard Self.hasSameSigner(newApp) else {
                _ = try? Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"])
                throw UpdateError.signature
            }
            // A copy outside the disk image, so the image can be detached before the swap.
            let staged = folder.appendingPathComponent("Dictum.app")
            let copy = try Self.run("/usr/bin/ditto", [newApp.path, staged.path])
            _ = try? Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"])
            guard copy.status == 0 else { throw UpdateError.mount(copy.output) }
            Diagnostics.log("aktualizace", "instaluji verzi \(release.version)")
            try Self.swapAndRelaunch(staged: staged, target: Bundle.main.bundleURL)
            // The new version says it was updated, once, at its first launch.
            UserDefaults.standard.set(Self.currentVersion, forKey: Self.updatedFromKey)
            NSApp.terminate(nil)
        } catch {
            message = L10n.f("Aktualizace selhala: %@", error.localizedDescription)
            Diagnostics.log("aktualizace", "selhala: \(error.localizedDescription)")
        }
    }

    /// True when `app` satisfies the designated requirement of the running Dictum (same identifier and certificate).
    nonisolated static func hasSameSigner(_ app: URL) -> Bool {
        var me: SecCode?
        var meStatic: SecStaticCode?
        var requirement: SecRequirement?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &meStatic) == errSecSuccess, let meStatic,
              SecCodeCopyDesignatedRequirement(meStatic, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        return SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess
    }

    /// A small script waits for this Dictum to quit, puts the new app in its place (the old one goes to a backup next
    /// to it until the new one is in), and opens it.
    nonisolated static func swapAndRelaunch(staged: URL, target: URL) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let backup = target.deletingLastPathComponent().appendingPathComponent(".Dictum-old.app")
        let script = """
        #!/bin/bash
        while kill -0 \(pid) 2>/dev/null; do sleep 0.3; done
        rm -rf "\(backup.path)"
        mv "\(target.path)" "\(backup.path)" || exit 1
        if /usr/bin/ditto "\(staged.path)" "\(target.path)"; then
            rm -rf "\(backup.path)"
        else
            mv "\(backup.path)" "\(target.path)"
        fi
        /usr/bin/open "\(target.path)"
        """
        let file = staged.deletingLastPathComponent().appendingPathComponent("swap.sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [file.path]
        try process.run()
    }

    nonisolated static func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
