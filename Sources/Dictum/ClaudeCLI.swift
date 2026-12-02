import Foundation

/// Claude through the Claude Code command line tool, which is logged in with the user's own Claude subscription.
/// No API key is needed. Each request runs `claude -p` once, with no tools and no saved session.
/// The transcript still goes to Anthropic, the same as with the API, so the connector stays opt-in.
enum ClaudeCLI {
    enum Failure: LocalizedError {
        case notInstalled
        case notLoggedIn
        case failed(Int32, String)
        case timeout

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                L10n.t("Claude Code není nainstalovaný. Nainstaluj ho a přihlas se (příkaz claude).")
            case .notLoggedIn:
                L10n.t("Claude Code není přihlášený. Otevři Terminál, spusť claude a přihlas se příkazem /login. Pak to zkus znovu.")
            case .failed(let status, let message):
                L10n.f("Claude Code skončil s kódem %d: %@", Int(status), message)
            case .timeout:
                L10n.t("Claude Code neodpověděl do 3 minut.")
            }
        }
    }

    /// Where the `claude` binary usually sits. The first existing one wins.
    static var path: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { path != nil }

    /// Claude Code's answer when it has no login.
    static func isLoginError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("not logged in") || lower.contains("/login") || lower.contains("please log in")
    }

    /// One request. `system` is the instruction, `user` the transcript and notes sent on standard input.
    static func send(system: String, user: String, timeout: TimeInterval = 180) async throws -> String {
        guard let binary = path else { throw Failure.notInstalled }
        return try await Task.detached(priority: .userInitiated) {
            try run(binary: binary, system: system, user: user, timeout: timeout)
        }.value
    }

    private static func run(binary: String, system: String, user: String, timeout: TimeInterval) throws -> String {
        // An empty working folder: no project settings or memory files leak into the request.
        let workdir = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-claude", isDirectory: true)
        try? FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "-p", "Zpracuj vstup podle instrukce v system promptu.",
            "--tools", "",
            "--system-prompt", system,
            "--no-session-persistence"
        ]
        process.currentDirectoryURL = workdir
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()

        // Stop the process if it hangs.
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

        // A process that exits early closes its stdin: writing then raises SIGPIPE, which would kill Dictum.
        signal(SIGPIPE, SIG_IGN)
        // Write stdin and drain stderr on their own queues while stdout is read here, so a long transcript
        // or a chatty error stream can never fill a pipe and deadlock both sides.
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            try? input.fileHandleForWriting.write(contentsOf: Data(user.utf8))
            try? input.fileHandleForWriting.close()
            group.leave()
        }
        var errorData = Data()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        timer.cancel()

        if process.terminationReason == .uncaughtSignal { throw Failure.timeout }
        guard process.terminationStatus == 0 else {
            // Claude Code prints some errors ("Not logged in · Please run /login") on standard output, not on
            // standard error: without it the message was empty ("skončil s kódem 1:").
            let stderrText = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let stdoutText = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let message = [stderrText, stdoutText].filter { !$0.isEmpty }.joined(separator: " · ")
            if Self.isLoginError(message) { throw Failure.notLoggedIn }
            throw Failure.failed(process.terminationStatus, String(message.prefix(300)))
        }
        let answer = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { throw Failure.failed(0, "prázdná odpověď") }
        return answer
    }
}
