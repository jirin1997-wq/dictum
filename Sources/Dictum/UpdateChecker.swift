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
    @Published private(set) var lastChecked: Date?
    @Published var message: String?

    static let autoCheckKey = "updatesAutoCheck"
    private var timer: Timer?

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

    /// At launch (after a minute) and then every 6 hours, unless switched off in Settings. A newer version installs by
    /// itself once the Mac and Dictum are idle (`canQuit`); with automatic installs off, `onFound` offers it.
    func start(canQuit: @escaping () -> Bool, onFound: @escaping (Release) -> Void) {
        guard Self.repository != nil else { return }
        timer?.invalidate()
        let run = { [weak self] in
            Task { @MainActor in
                guard let self, Self.autoCheck, !self.installing else { return }
                guard let found = await self.check() else { return }
                if Self.autoInstall {
                    self.installWhenIdle(found, canQuit: canQuit)
                } else if found.version != UserDefaults.standard.string(forKey: "updateSkipped") {
                    onFound(found)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { run() }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3_600, repeats: true) { _ in run() }
    }

    /// Checks every minute whether the update may install now (`mayInstallQuietly`), then installs it.
    private func installWhenIdle(_ release: Release, canQuit: @escaping () -> Bool) {
        idleTimer?.invalidate()
        Diagnostics.log("aktualizace", "verze \(release.version) se nainstaluje sama, až bude Mac chvíli nečinný")
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.installing,
                      Self.mayInstallQuietly(autoInstall: Self.autoInstall, dictumIdle: canQuit(),
                                             secondsSinceInput: Self.secondsSinceInput()) else { return }
                self.idleTimer?.invalidate()
                // Not installed (download or signature failed): the next check, in 6 hours, tries again.
                await self.install(release, canQuit: canQuit)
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

    /// Asks GitHub for the newest release. Returns it when it is newer than this build.
    @discardableResult
    func check() async -> Release? {
        guard let repository = Self.repository,
              let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else { return nil }
        checking = true
        defer { checking = false; lastChecked = Date() }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Dictum-updater", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let release = Self.release(fromGitHub: data) else {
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

    /// Downloads the release, checks its signature against this app, replaces this app and starts the new one.
    /// `canQuit` is asked first (no recording or transcript work in progress).
    func install(_ release: Release, canQuit: () -> Bool) async {
        guard !installing else { return }
        guard canQuit() else {
            message = L10n.t("Dictum teď nahrává nebo zpracovává schůzku. Aktualizuj, až doběhne.")
            return
        }
        installing = true
        defer { installing = false }
        message = L10n.t("Stahuji novou verzi…")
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
