import CryptoKit
import Foundation
import Security

/// The two command-line tools the "Videa" section needs, installed on demand from their GitHub releases into
/// `~/Library/Application Support/Dictum/Tools/`:
/// - `yt-dlp` (the standalone `yt-dlp_macos` binary) downloads YouTube metadata, subtitles, video and audio;
/// - `deno` is the JavaScript runtime yt-dlp needs to read YouTube's player.
///
/// Every download goes over https through GitHub hosts only (redirects included) and has a size cap. Each file is
/// checked against the SHA-256 checksum file published in the same release; deno must also carry Deno Land's
/// Developer ID signature. The hash of the installed binary is kept in `tools.json` and checked again before every
/// run, so a binary changed on disk is never started. yt-dlp is checked for a new release once a week (YouTube
/// breaks old versions), and can be updated by hand.
@MainActor
final class VideoTools: ObservableObject {
    static let shared = VideoTools()

    enum Tool: String, CaseIterable, Codable, Sendable {
        case ytdlp = "yt-dlp"
        case deno

        /// The GitHub repository whose latest release is installed.
        var repository: String {
            switch self {
            case .ytdlp: "yt-dlp/yt-dlp"
            case .deno: "denoland/deno"
            }
        }

        /// The release asset that is downloaded.
        var assetName: String {
            switch self {
            case .ytdlp: "yt-dlp_macos"
            case .deno: "deno-\(Self.denoArchitecture)-apple-darwin.zip"
            }
        }

        /// The release asset that lists the checksum of `assetName`.
        var checksumAssetName: String {
            switch self {
            case .ytdlp: "SHA2-256SUMS"
            case .deno: assetName + ".sha256sum"
            }
        }

        /// deno only: the release asset with the checksum of the binary inside the zip.
        var binaryChecksumAssetName: String? {
            switch self {
            case .ytdlp: nil
            case .deno: "deno-\(Self.denoArchitecture)-apple-darwin.sha256sum"
            }
        }

        /// File name of the installed binary in the tools folder.
        var fileName: String { rawValue }

        /// Upper bound of the download: the real assets are about 40 MB; far more is not the tool.
        var maximumBytes: Int64 { 300_000_000 }

        private static var denoArchitecture: String {
            #if arch(arm64)
            "aarch64"
            #else
            "x86_64"
            #endif
        }
    }

    enum Phase: Equatable {
        case idle
        case checking
        case downloading(Tool, Double)
        case verifying(Tool)
        case failed(String)
        /// An update of tools that stay installed and working failed.
        case updateFailed(String)

        var isActive: Bool {
            switch self {
            case .idle, .failed, .updateFailed: false
            default: true
            }
        }

        var label: String? {
            switch self {
            case .idle: nil
            case .checking: L10n.t("Hledám nejnovější verze nástrojů…")
            case .downloading(let tool, let fraction): L10n.f("Stahuji %@: %d %%", tool.rawValue, Int(fraction * 100))
            case .verifying(let tool): L10n.f("Ověřuji %@…", tool.rawValue)
            case .failed(let message): L10n.f("Nástroje pro videa se nepodařilo nainstalovat: %@", message)
            case .updateFailed(let message): L10n.f("Aktualizace nástrojů se nepodařila: %@", message)
            }
        }
    }

    enum ToolError: LocalizedError, Equatable {
        case download(Int)
        case untrustedSource(String)
        case tooLarge
        case missingAsset(String)
        case checksumMissing(String)
        case checksumMismatch(String)
        case unexpectedArchive
        case signature(String)
        case notRunnable(String)
        case notInstalled
        case modified(String)

        var errorDescription: String? {
            switch self {
            // GitHub answers 403 or 429 when its hourly limit per address is used up (common behind a company NAT).
            case .download(let status) where status == 403 || status == 429: L10n.t("GitHub dočasně omezil stahování, zkus to za hodinu.")
            case .download(let status): L10n.f("server vrátil HTTP %d", status)
            case .untrustedSource(let host): L10n.f("stahování vedlo na nepovolený server %@", host)
            case .tooLarge: L10n.t("soubor je nečekaně velký")
            case .missingAsset(let name): L10n.f("ve vydání chybí soubor %@", name)
            case .checksumMissing(let name): L10n.f("kontrolní součet pro %@ chybí", name)
            case .checksumMismatch(let name): L10n.f("kontrolní součet %@ nesouhlasí", name)
            case .unexpectedArchive: L10n.t("archiv obsahuje něco jiného, než má")
            case .signature(let name): L10n.f("%@ nemá podpis vydavatele", name)
            case .notRunnable(let name): L10n.f("%@ nejde spustit", name)
            case .notInstalled: L10n.t("nástroje pro videa nejsou nainstalované")
            case .modified(let name): L10n.f("%@ se od instalace změnil, nainstaluj ho znovu", name)
            }
        }
    }

    /// What is installed, kept as `tools.json` next to the binaries.
    struct Manifest: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var version: String
            var sha256: String
            var installedAt: Date
        }
        var tools: [String: Entry] = [:]
        var lastUpdateCheck: Date?
    }

    /// Hosts a download may pass: the GitHub API (release lookup), github.com (asset links) and GitHub's asset
    /// storage the links redirect to. Plain http or anything else ends the download.
    nonisolated static let allowedHosts: Set<String> = [
        "api.github.com", "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"
    ]
    /// Deno Land Inc.'s Developer ID team; deno is signed and notarized by it.
    nonisolated static let denoTeamID = "2H4KBF436B"
    nonisolated static let denoRequirement = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(denoTeamID)\""
    /// yt-dlp follows YouTube's changes; an older build soon stops working.
    nonisolated static let updateInterval: TimeInterval = 7 * 24 * 3600

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var manifest: Manifest
    /// What the last update did ("Nástroje jsou aktuální", "Aktualizováno: yt-dlp …"), for Settings; nil before one.
    @Published private(set) var lastUpdateResult: String?

    let folder: URL
    private var running: Task<Void, Error>?
    /// Held by `ensureInstalled` or `update` from the end of its wait to its return, so the hash check before
    /// `perform` (an await) cannot let a second install or update start beside it.
    private var claimed = false

    /// `folder` defaults to Application Support/Dictum/Tools; `DICTUM_VIDEO_TOOLS` overrides it.
    init(folder: URL = VideoTools.defaultFolder) {
        self.folder = folder
        manifest = Self.readManifest(in: folder)
    }

    nonisolated static var defaultFolder: URL {
        if let path = ProcessInfo.processInfo.environment["DICTUM_VIDEO_TOOLS"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return Diagnostics.folder.appendingPathComponent("Tools", isDirectory: true)
    }

    nonisolated func path(of tool: Tool) -> URL { folder.appendingPathComponent(tool.fileName) }
    nonisolated var cacheFolder: URL { folder.appendingPathComponent("cache", isDirectory: true) }
    private nonisolated var manifestURL: URL { folder.appendingPathComponent("tools.json") }

    /// Both tools are in the manifest and on disk (the hash is checked when they run).
    var isInstalled: Bool {
        Tool.allCases.allSatisfy { manifest.tools[$0.rawValue] != nil && FileManager.default.isExecutableFile(atPath: path(of: $0).path) }
    }

    /// Installed version of a tool, e.g. "2026.12.06" or "v2.9.8".
    func version(of tool: Tool) -> String? { manifest.tools[tool.rawValue]?.version }

    nonisolated static func readManifest(in folder: URL) -> Manifest {
        (try? Data(contentsOf: folder.appendingPathComponent("tools.json")))
            .flatMap { try? VideoStore.decoder.decode(Manifest.self, from: $0) } ?? Manifest()
    }

    private func writeManifest() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try VideoStore.encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    // MARK: Install and update

    /// Installs whatever is missing, and again a tool whose file no longer matches its recorded hash (it would never
    /// be run, and nothing else would replace it). An install or update already running is waited for without
    /// taking on its fate: its failure is checked again here, and cancelling this caller stops only the wait.
    func ensureInstalled() async throws {
        try await waitForRunning()
        defer { claimed = false }
        for tool in await changedTools() {
            VideoLog.log("\(tool.rawValue) se od instalace změnil, instaluji znovu")
            manifest.tools[tool.rawValue] = nil
        }
        guard !isInstalled else { return }
        try await perform { tools in
            for tool in Tool.allCases where !tools.isInstalled(tool) {
                try await tools.install(tool)
            }
        }
    }

    /// Stops an install or update running now (the switch went off). Its phase goes back to idle.
    func cancel() {
        running?.cancel()
    }

    /// Sleeps until no install or update runs or is being prepared, then claims the slot (the caller releases it).
    /// Cancelling the caller ends the wait, not the job.
    private func waitForRunning() async throws {
        while running != nil || claimed { try await Task.sleep(nanoseconds: 250_000_000) }
        claimed = true
    }

    /// Installed tools whose file fails the hash check of `verifiedPath` (hashed off the main thread).
    private func changedTools() async -> [Tool] {
        let installed = Tool.allCases.filter { isInstalled($0) }
        guard !installed.isEmpty else { return [] }
        let tools = self
        return await Task.detached(priority: .utility) {
            installed.filter { (try? tools.verifiedPath(of: $0)) == nil }
        }.value
    }

    /// Looks for a new yt-dlp release when the last look is more than a week old; installs it when there is one.
    /// A failed check is not an error: the installed version keeps working until YouTube breaks it.
    func updateIfDue(now: Date = Date()) async {
        guard isInstalled, Self.isUpdateDue(now: now, lastCheck: manifest.lastUpdateCheck) else { return }
        do {
            try await update()
        } catch {
            // The installed tools still work: no failure state for the UI.
            phase = .idle
            VideoLog.log("kontrola aktualizace nástrojů selhala: \(error.localizedDescription)")
        }
    }

    /// Manual "Aktualizovat": installs the latest release of each tool whose version differs from the installed one.
    /// A tool whose file changed on disk is installed again even when its version is the latest.
    func update() async throws {
        try await waitForRunning()
        defer { claimed = false }
        lastUpdateResult = nil
        let changed = Set(await changedTools())
        try await perform(update: isInstalled) { tools in
            var updated: [String] = []
            for tool in Tool.allCases {
                let release = try await Self.latestRelease(of: tool)
                if !tools.isInstalled(tool) || tools.manifest.tools[tool.rawValue]?.version != release.tag || changed.contains(tool) {
                    try await tools.install(tool, release: release)
                    updated.append("\(tool.rawValue) \(release.tag)")
                }
            }
            tools.manifest.lastUpdateCheck = Date()
            try tools.writeManifest()
            tools.lastUpdateResult = updated.isEmpty ? L10n.t("Nástroje jsou aktuální.")
                : L10n.f("Aktualizováno: %@", updated.joined(separator: ", "))
        }
    }

    nonisolated static func isUpdateDue(now: Date, lastCheck: Date?) -> Bool {
        guard let lastCheck, lastCheck <= now else { return true }
        return now.timeIntervalSince(lastCheck) >= updateInterval
    }

    private func isInstalled(_ tool: Tool) -> Bool {
        manifest.tools[tool.rawValue] != nil && FileManager.default.isExecutableFile(atPath: path(of: tool).path)
    }

    /// Runs an install or update as the one running job. Cancelling the caller cancels it too (downloads, unzip,
    /// test run), so switching the section off stops a download at once. `update`: the tools were installed before,
    /// so a failure that leaves them installed is an update failure, not a missing install.
    private func perform(update: Bool = false, _ work: @escaping @MainActor (VideoTools) async throws -> Void) async throws {
        let task = Task { @MainActor in
            self.phase = .checking
            do {
                try await work(self)
                self.phase = .idle
            } catch {
                if Self.isCancellation(error) {
                    self.phase = .idle
                    throw CancellationError()
                }
                self.phase = update && self.isInstalled ? .updateFailed(error.localizedDescription) : .failed(error.localizedDescription)
                throw error
            }
        }
        running = task
        defer { running = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// A cancelled task, download or process (URLSession reports its own cancel as URLError.cancelled).
    nonisolated static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    struct Release: Sendable {
        let tag: String
        /// Asset name → download URL.
        let assets: [String: URL]
    }

    /// The latest release of a tool from the GitHub API.
    nonisolated static func latestRelease(of tool: Tool) async throws -> Release {
        let url = URL(string: "https://api.github.com/repos/\(tool.repository)/releases/latest")!
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let data = try await GuardedDownload.data(request, hosts: allowedHosts, limit: 2_000_000)
        return try parseRelease(data)
    }

    /// Tag and asset links from a GitHub release JSON; only https links on the allowed hosts are kept.
    nonisolated static func parseRelease(_ data: Data) throws -> Release {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String, !tag.isEmpty else { throw ToolError.missingAsset("tag_name") }
        var assets: [String: URL] = [:]
        for asset in json["assets"] as? [[String: Any]] ?? [] {
            guard let name = asset["name"] as? String, let link = asset["browser_download_url"] as? String,
                  let url = URL(string: link), GuardedDownload.isAllowed(url, hosts: allowedHosts) else { continue }
            assets[name] = url
        }
        return Release(tag: tag, assets: assets)
    }

    /// The hash listed for `name` in a checksum file ("<hex>  <name>" or "<hex> *<name>" lines); a file with a single
    /// bare hash counts for any name. Nil when absent or malformed.
    nonisolated static func checksum(for name: String, in text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func isHash(_ text: Substring) -> Bool { text.count == 64 && text.allSatisfy(\.isHexDigit) }
        for line in lines {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, isHash(parts[0]) else { continue }
            var file = parts[1].trimmingCharacters(in: .whitespaces)
            if file.hasPrefix("*") { file.removeFirst() }
            if file == name { return parts[0].lowercased() }
        }
        if lines.count == 1, isHash(Substring(lines[0])) { return lines[0].lowercased() }
        return nil
    }

    /// SHA-256 of a file, read in pieces (the binaries are 40 to 80 MB).
    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func install(_ tool: Tool, release known: Release? = nil) async throws {
        phase = .checking
        let release: Release
        if let known { release = known } else { release = try await Self.latestRelease(of: tool) }
        guard let assetURL = release.assets[tool.assetName] else { throw ToolError.missingAsset(tool.assetName) }
        guard let sumsURL = release.assets[tool.checksumAssetName] else { throw ToolError.missingAsset(tool.checksumAssetName) }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let sums = String(decoding: try await GuardedDownload.data(URLRequest(url: sumsURL, timeoutInterval: 60),
                                                                   hosts: Self.allowedHosts, limit: 1_000_000), as: UTF8.self)
        guard let expected = Self.checksum(for: tool.assetName, in: sums) else { throw ToolError.checksumMissing(tool.assetName) }
        try Task.checkCancellation()

        let asset = work.appendingPathComponent(tool.assetName)
        try await GuardedDownload.file(assetURL, to: asset, hosts: Self.allowedHosts, limit: tool.maximumBytes) { [weak self] fraction in
            self?.phase = .downloading(tool, fraction)
        }
        try Task.checkCancellation()
        phase = .verifying(tool)
        let actual = try await Task.detached(priority: .utility) { try Self.sha256(of: asset) }.value
        guard actual == expected else { throw ToolError.checksumMismatch(tool.assetName) }

        let binary: URL
        switch tool {
        case .ytdlp:
            binary = asset
        case .deno:
            guard let binarySumsName = tool.binaryChecksumAssetName, let binarySumsURL = release.assets[binarySumsName] else {
                throw ToolError.missingAsset(tool.binaryChecksumAssetName ?? "")
            }
            let binarySums = String(decoding: try await GuardedDownload.data(URLRequest(url: binarySumsURL, timeoutInterval: 60),
                                                                             hosts: Self.allowedHosts, limit: 1_000_000), as: UTF8.self)
            guard let binaryExpected = Self.checksum(for: "deno", in: binarySums) else { throw ToolError.checksumMissing("deno") }
            let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
            try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
            let unzip = try await ToolRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", asset.path, unpacked.path], timeout: 300)
            guard unzip.status == 0 else { throw ToolError.unexpectedArchive }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: unpacked.path)) ?? []
            guard names.filter({ $0 != "__MACOSX" }) == ["deno"] else { throw ToolError.unexpectedArchive }
            binary = unpacked.appendingPathComponent("deno")
            let values = try binary.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard values.isSymbolicLink == false, values.isRegularFile == true else { throw ToolError.unexpectedArchive }
            let binaryActual = try await Task.detached(priority: .utility) { try Self.sha256(of: binary) }.value
            guard binaryActual == binaryExpected else { throw ToolError.checksumMismatch("deno") }
            guard Self.signatureValid(binary, requirement: Self.denoRequirement) else { throw ToolError.signature("deno") }
        }

        try Task.checkCancellation()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        // Apple silicon kills an unsigned binary. yt-dlp_macos comes ad-hoc signed; should a release ever lack the
        // signature, it gets an ad-hoc one here (after its checksum was checked).
        if tool == .ytdlp, !Self.signatureValid(binary, requirement: nil) {
            let signed = try await ToolRunner.run(URL(fileURLWithPath: "/usr/bin/codesign"), ["--force", "--sign", "-", binary.path], timeout: 120)
            guard signed.status == 0 else { throw ToolError.signature(tool.rawValue) }
        }
        let installedHash = try await Task.detached(priority: .utility) { try Self.sha256(of: binary) }.value

        // A test run before it replaces the installed copy: yt-dlp needs a few seconds to unpack itself the first time.
        let check = try await ToolRunner.run(binary, ["--version"], environment: Self.toolEnvironment, timeout: 120)
        guard check.status == 0 else { throw ToolError.notRunnable(tool.rawValue) }
        try Task.checkCancellation()

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = path(of: tool)
        let staged = folder.appendingPathComponent(".\(tool.fileName).new")
        try? FileManager.default.removeItem(at: staged)
        try FileManager.default.moveItem(at: binary, to: staged)
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: target)
        }
        manifest.tools[tool.rawValue] = Manifest.Entry(version: release.tag, sha256: installedHash, installedAt: Date())
        if tool == .ytdlp { manifest.lastUpdateCheck = Date() }
        try writeManifest()
        VideoLog.log("nainstalován \(tool.rawValue) \(release.tag)")
    }

    /// A valid code signature; with `requirement`, one that meets it. Checked offline.
    nonisolated static func signatureValid(_ binary: URL, requirement: String?) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(binary as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var parsed: SecRequirement?
        if let requirement {
            guard SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess else { return false }
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate).union(.noNetworkAccess)
        return SecStaticCodeCheckValidity(code, flags, parsed) == errSecSuccess
    }

    // MARK: Running

    /// The path of an installed tool whose hash still matches the one recorded at install. Checked before every run.
    nonisolated func verifiedPath(of tool: Tool) throws -> URL {
        let url = path(of: tool)
        let manifest = Self.readManifest(in: folder)
        guard let entry = manifest.tools[tool.rawValue], FileManager.default.isExecutableFile(atPath: url.path) else {
            throw ToolError.notInstalled
        }
        guard (try? Self.sha256(of: url)) == entry.sha256 else { throw ToolError.modified(tool.rawValue) }
        return url
    }

    /// A small environment for the tools: no proxy or Python variables of the user's shell leak in.
    nonisolated static var toolEnvironment: [String: String] {
        let env = ProcessInfo.processInfo.environment
        var result = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "PYTHONIOENCODING": "utf-8"]
        for key in ["HOME", "TMPDIR", "USER"] { result[key] = env[key] }
        return result
    }

    /// Arguments of every yt-dlp run: deno as the only JavaScript runtime, no user config and no plugins (yt-dlp
    /// loads plugin code from the user's config folders and from beside its binary whatever the config says; that
    /// code is not covered by the hash check), its cache in the tools folder.
    nonisolated static func baseArguments(deno: URL, cache: URL) -> [String] {
        ["--ignore-config", "--no-plugin-dirs", "--no-js-runtimes", "--js-runtimes", "deno:\(deno.path)",
         "--cache-dir", cache.path, "--no-playlist", "--no-warnings"]
    }

    nonisolated func runYTDLP(_ arguments: [String], timeout: TimeInterval, collectOutput: Bool = false,
                              onLine: (@Sendable (String) -> Void)? = nil) async throws -> ToolRunner.Result {
        let ytdlp = try verifiedPath(of: .ytdlp)
        let deno = try verifiedPath(of: .deno)
        return try await ToolRunner.run(ytdlp, Self.baseArguments(deno: deno, cache: cacheFolder) + arguments,
                                        environment: Self.toolEnvironment, timeout: timeout,
                                        collectOutput: collectOutput, onLine: onLine)
    }
}

/// Where the video code logs: Diagnostics in the app, stderr in the headless harness (which must not touch the app's
/// log file).
enum VideoLog {
    nonisolated(unsafe) static var toStandardError = false

    static func log(_ text: String) {
        if toStandardError {
            FileHandle.standardError.write(Data("[videa] \(text)\n".utf8))
        } else {
            Diagnostics.log("videa", text)
        }
    }
}

// MARK: - Downloads

/// https downloads that may pass only the given hosts (redirects included) and stop at a size limit.
enum GuardedDownload {
    nonisolated static func isAllowed(_ url: URL?, hosts: Set<String>) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return hosts.contains(host)
    }

    /// A small answer kept in memory.
    nonisolated static func data(_ request: URLRequest, hosts: Set<String>, limit: Int64) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-get-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try await self.file(request, to: file, hosts: hosts, limit: limit, progress: nil)
        return try Data(contentsOf: file)
    }

    nonisolated static func file(_ url: URL, to destination: URL, hosts: Set<String>, limit: Int64,
                                 progress: (@MainActor (Double) -> Void)?) async throws {
        try await file(URLRequest(url: url, timeoutInterval: 120), to: destination, hosts: hosts, limit: limit, progress: progress)
    }

    nonisolated static func file(_ request: URLRequest, to destination: URL, hosts: Set<String>, limit: Int64,
                                 progress: (@MainActor (Double) -> Void)?) async throws {
        guard isAllowed(request.url, hosts: hosts) else { throw VideoTools.ToolError.untrustedSource(request.url?.host ?? "?") }
        let delegate = GuardedDownloadDelegate(hosts: hosts, limit: limit) { fraction in
            if let progress { Task { @MainActor in progress(fraction) } }
        }
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        } catch {
            if let rejection = delegate.rejection { throw rejection }
            throw error
        }
        defer { try? FileManager.default.removeItem(at: file) }
        if let rejection = delegate.rejection { throw rejection }
        guard isAllowed(response.url, hosts: hosts) else { throw VideoTools.ToolError.untrustedSource(response.url?.host ?? "?") }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw VideoTools.ToolError.download(status) }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        guard size <= limit else { throw VideoTools.ToolError.tooLarge }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }
}

/// Refuses redirects off the allowed hosts, stops a download past the limit, reports progress in whole percent.
private final class GuardedDownloadDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let hosts: Set<String>
    private let limit: Int64
    private let report: (Double) -> Void
    private var observation: NSKeyValueObservation?
    private var lastPercent = -1
    private let lock = NSLock()
    private var rejected: VideoTools.ToolError?

    var rejection: VideoTools.ToolError? { lock.withLock { rejected } }

    init(hosts: Set<String>, limit: Int64, report: @escaping (Double) -> Void) {
        self.hosts = hosts
        self.limit = limit
        self.report = report
    }

    private func reject(_ error: VideoTools.ToolError) {
        lock.withLock { if rejected == nil { rejected = error } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if GuardedDownload.isAllowed(request.url, hosts: hosts) {
            completionHandler(request)
        } else {
            reject(.untrustedSource(request.url?.host ?? "?"))
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [weak self, weak task] progress, _ in
            guard let self else { return }
            if progress.totalUnitCount > self.limit || progress.completedUnitCount > self.limit {
                self.reject(.tooLarge)
                task?.cancel()
                return
            }
            let percent = Int(progress.fractionCompleted * 100)
            let changed = self.lock.withLock { () -> Bool in
                guard percent != self.lastPercent else { return false }
                self.lastPercent = percent
                return true
            }
            if changed { self.report(progress.fractionCompleted) }
        }
    }
}

// MARK: - Processes

/// Runs a command-line tool without a shell (argument array only), streams its output line by line, and stops it
/// on cancellation or after a timeout.
enum ToolRunner {
    struct Result: Sendable {
        let status: Int32
        /// The whole standard output, when it was collected.
        let output: Data
        /// The last lines of standard error, for error messages.
        let errorTail: String
        let timedOut: Bool
    }

    enum Failure: LocalizedError {
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .timedOut(let name): L10n.f("%@ neodpověděl včas", name)
            }
        }
    }

    /// `onLine` gets every line of standard output and standard error (split on newline and carriage return).
    /// Standard output is also returned whole when `collectOutput` is set (up to 256 MB).
    nonisolated static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                                timeout: TimeInterval, collectOutput: Bool = false,
                                onLine: (@Sendable (String) -> Void)? = nil) async throws -> Result {
        try Task.checkCancellation()
        let state = RunState(collectOutput: collectOutput, onLine: onLine)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        state.process = process

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                state.continuation = continuation
                out.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty { handle.readabilityHandler = nil }
                    state.receive(data, isOutput: true)
                }
                err.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty { handle.readabilityHandler = nil }
                    state.receive(data, isOutput: false)
                }
                process.terminationHandler = { finished in
                    state.exited(status: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    state.fail(error)
                    return
                }
                // Cancelled while it was starting: the cancellation handler found nothing to stop yet.
                state.started()
                if timeout > 0 {
                    // Weak: a download's timeout is hours, and the finished run (process, pipes) must not wait for it.
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak state] in state?.timeOut() }
                }
            }
        } onCancel: {
            state.terminate()
        }
    }
}

/// Shared state of one running process. Finishes once the process exited and both pipes reached their end (or two
/// seconds after the exit, should a grandchild keep a pipe open).
private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private let collectOutput: Bool
    private let onLine: (@Sendable (String) -> Void)?
    var process: Process?
    var continuation: CheckedContinuation<ToolRunner.Result, Error>?
    private var output = Data()
    private var pending: [Bool: Data] = [true: Data(), false: Data()]
    private var errorLines: [String] = []
    private var ended: Set<Bool> = []
    private var status: Int32?
    private var timedOut = false
    private var cancelled = false
    private var finished = false

    init(collectOutput: Bool, onLine: (@Sendable (String) -> Void)?) {
        self.collectOutput = collectOutput
        self.onLine = onLine
    }

    func receive(_ data: Data, isOutput: Bool) {
        var lines: [String] = []
        lock.lock()
        if data.isEmpty {
            ended.insert(isOutput)
            if let rest = pending[isOutput], !rest.isEmpty { lines.append(String(decoding: rest, as: UTF8.self)) }
            pending[isOutput] = Data()
        } else {
            if isOutput && collectOutput && output.count < 256 << 20 { output.append(data) }
            var buffer = pending[isOutput, default: Data()]
            buffer.append(data)
            while let index = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let line = buffer[buffer.startIndex..<index]
                if !line.isEmpty { lines.append(String(decoding: line, as: UTF8.self)) }
                buffer = Data(buffer[buffer.index(after: index)...])
            }
            pending[isOutput] = buffer
        }
        if !isOutput {
            errorLines.append(contentsOf: lines)
            if errorLines.count > 40 { errorLines.removeFirst(errorLines.count - 40) }
        }
        lock.unlock()
        if let onLine { for line in lines { onLine(line) } }
        finishIfDone()
    }

    func started() {
        let (stop, running) = lock.withLock { (cancelled, process) }
        if stop { running?.terminate() }
    }

    func exited(status: Int32) {
        lock.withLock { self.status = status }
        finishIfDone()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in self?.finishIfDone(force: true) }
    }

    func timeOut() {
        let running = lock.withLock { () -> Process? in
            guard !finished, status == nil else { return nil }
            timedOut = true
            return process
        }
        running?.terminate()
    }

    func terminate() {
        let running = lock.withLock { () -> Process? in
            cancelled = true
            return !finished && status == nil ? process : nil
        }
        if let running, running.isRunning { running.terminate() }
    }

    func fail(_ error: Error) {
        let continuation = lock.withLock { () -> CheckedContinuation<ToolRunner.Result, Error>? in
            guard !finished else { return nil }
            finished = true
            return self.continuation
        }
        continuation?.resume(throwing: error)
    }

    private func finishIfDone(force: Bool = false) {
        let result = lock.withLock { () -> (CheckedContinuation<ToolRunner.Result, Error>, Result<ToolRunner.Result, Error>, Process?)? in
            guard !finished, let status, force || ended.count == 2, let continuation else { return nil }
            finished = true
            // Released here: the process holds its pipes, and its termination handler holds this state.
            let finishedProcess = process
            process = nil
            self.continuation = nil
            let collected = output
            output = Data()
            if cancelled { return (continuation, .failure(CancellationError()), finishedProcess) }
            let name = finishedProcess?.executableURL?.lastPathComponent ?? "?"
            if timedOut { return (continuation, .failure(ToolRunner.Failure.timedOut(name)), finishedProcess) }
            return (continuation, .success(ToolRunner.Result(status: status, output: collected,
                                                             errorTail: errorLines.suffix(8).joined(separator: "\n"),
                                                             timedOut: false)), finishedProcess)
        }
        if let (continuation, outcome, finishedProcess) = result {
            for pipe in [finishedProcess?.standardOutput, finishedProcess?.standardError].compactMap({ $0 as? Pipe }) {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
            }
            finishedProcess?.terminationHandler = nil
            continuation.resume(with: outcome)
        }
    }
}
