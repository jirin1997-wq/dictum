import AppKit
import Foundation
import SwiftUI

// MARK: - Model

/// One piece of feedback written in the app ("Napsat zpětnou vazbu"). Saved as JSON before any attempt to send it,
/// so nothing the user wrote is lost when sending is not set up yet or the network is down.
struct FeedbackItem: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case bug, idea, other

        var id: String { rawValue }

        /// Czech key, translated by L10n where it is shown.
        var title: String {
            switch self {
            case .bug: return "Chyba"
            case .idea: return "Nápad"
            case .other: return "Jiné"
            }
        }
    }

    var id: UUID
    var created: Date
    var kind: Kind
    var message: String
    var name: String?
    var contact: String?
    var appVersion: String
    var macOSVersion: String
    /// Redacted tail of the diagnostics log, only when the user ticked "Přiložit diagnostiku".
    var diagnostics: String?

    /// A new item from what the user typed, with the app and system versions filled in. Blank optional fields become nil.
    static func make(kind: Kind, message: String, name: String?, contact: String? = nil, diagnostics: String?,
                     id: UUID = UUID(), created: Date = Date()) -> FeedbackItem {
        func clean(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        return FeedbackItem(
            id: id,
            created: created,
            kind: kind,
            message: message.trimmingCharacters(in: .whitespacesAndNewlines),
            name: clean(name),
            contact: clean(contact),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            diagnostics: clean(diagnostics)
        )
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

// MARK: - Outbox

/// Feedback on disk: feedback/outbox holds what still has to be sent, feedback/sent what went out.
/// The root folder is injectable so the selftest works in a temporary folder.
struct FeedbackOutbox: Sendable {
    let folder: URL

    var outboxFolder: URL { folder.appendingPathComponent("outbox", isDirectory: true) }
    var sentFolder: URL { folder.appendingPathComponent("sent", isDirectory: true) }

    /// Application Support/Dictum/feedback, next to the diagnostics log.
    static var standard: FeedbackOutbox {
        FeedbackOutbox(folder: Diagnostics.folder.appendingPathComponent("feedback", isDirectory: true))
    }

    /// "2026-12-02-143005-1a2b3c4d.json": sorts by time, and the id prefix keeps two items in one second apart.
    static func fileName(for item: FeedbackItem) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "\(formatter.string(from: item.created))-\(item.id.uuidString.prefix(8).lowercased()).json"
    }

    /// Writes the item into the outbox. Atomic, so a crash never leaves half a file for flush() to choke on.
    @discardableResult
    func save(_ item: FeedbackItem) throws -> URL {
        try FileManager.default.createDirectory(at: outboxFolder, withIntermediateDirectories: true)
        let url = outboxFolder.appendingPathComponent(Self.fileName(for: item))
        try FeedbackItem.encoder.encode(item).write(to: url, options: .atomic)
        return url
    }

    /// Items still waiting to be sent, oldest first. A file that does not decode is skipped and left where it is.
    func pending() -> [(url: URL, item: FeedbackItem)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: outboxFolder, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let item = try? FeedbackItem.decoder.decode(FeedbackItem.self, from: data) else { return nil }
                return (url, item)
            }
    }

    /// Moves a sent item from the outbox to sent/, so it is never sent twice.
    func markSent(_ url: URL) throws {
        try FileManager.default.createDirectory(at: sentFolder, withIntermediateDirectories: true)
        let target = sentFolder.appendingPathComponent(url.lastPathComponent)
        // Already moved by an earlier flush: the item went out, which is all this call has to ensure.
        if !FileManager.default.fileExists(atPath: url.path), FileManager.default.fileExists(atPath: target.path) { return }
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: url, to: target)
    }

    struct FlushResult: Equatable, Sendable {
        var sent = 0
        var failed = 0
    }

    /// Tries to send every waiting item. Failures stay in the outbox for the next try; nothing is thrown,
    /// so the UI never has to handle an error here. Without a sender nothing is attempted.
    /// The app calls it through FeedbackFlusher, so two flushes never send the same item twice.
    @discardableResult
    func flush(sender: FeedbackSender?) async -> FlushResult {
        guard let sender else { return FlushResult() }
        var result = FlushResult()
        for (url, item) in pending() {
            // The list is a snapshot: the item may have gone out since it was taken.
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try await sender.send(item)
                try markSent(url)
                result.sent += 1
            } catch {
                result.failed += 1
                // The error only, never the text the user wrote.
                Diagnostics.log("zpětná vazba", "odeslání \(url.lastPathComponent) selhalo: \(error.localizedDescription)")
            }
        }
        return result
    }
}

/// Runs flushes one after another. The launch flush and the flush after a submit (or two quick submits) would
/// otherwise each take their own snapshot of the outbox and send the same item twice. An actor alone does not
/// serialize this, because it is re-entered at every await; each flush waits for the one before it instead.
actor FeedbackFlusher {
    static let shared = FeedbackFlusher()
    private var last: Task<FeedbackOutbox.FlushResult, Never>?

    @discardableResult
    func flush(_ outbox: FeedbackOutbox, sender: FeedbackSender?) async -> FeedbackOutbox.FlushResult {
        let previous = last
        let task = Task { () -> FeedbackOutbox.FlushResult in
            _ = await previous?.value
            return await outbox.flush(sender: sender)
        }
        last = task
        return await task.value
    }
}

// MARK: - Sending

/// Delivers one item to wherever feedback is collected.
protocol FeedbackSender: Sendable {
    func send(_ item: FeedbackItem) async throws
}

enum FeedbackSending {
    /// Info.plist key with the private GitHub repository ("owner/name") whose issues collect feedback.
    static let endpointKey = "DictumFeedbackEndpoint"
    /// Info.plist key with the issues-only access token. It is never in the source tree: scripts/make-app.sh
    /// reads it from the login keychain and writes it into the built app's Info.plist before signing.
    static let tokenKey = "DictumFeedbackKey"

    /// The sender for the configured repository, or nil when the repository or the token is missing
    /// (a build without the keychain item): items then wait in the outbox for a build that has both.
    static func resolve(info: [String: Any]? = Bundle.main.infoDictionary) -> FeedbackSender? {
        let repo = (info?[endpointKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = repo.split(separator: "/")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
              let stored = info?[tokenKey] as? String, let token = revealToken(stored), !token.isEmpty
        else { return nil }
        return GitHubFeedbackSender(repo: repo, token: token)
    }

    /// The token is stored reversed and base64-encoded. This is not protection (anyone with the app can undo it);
    /// it only keeps the raw token out of plain-text searches of the app bundle.
    static func hideToken(_ token: String) -> String {
        Data(String(token.reversed()).utf8).base64EncodedString()
    }

    static func revealToken(_ stored: String) -> String? {
        guard let data = Data(base64Encoded: stored.trimmingCharacters(in: .whitespacesAndNewlines)),
              let text = String(data: data, encoding: .utf8) else { return nil }
        // Trimmed: `rev` in make-app.sh 0.8 ended the line with a newline, which became part of the token and
        // GitHub answered 401 (2026-12-02).
        return String(text.reversed()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Files each item as an issue in a private GitHub repository, where the owner reads them (gh issue list).
struct GitHubFeedbackSender: FeedbackSender {
    let repo: String
    let token: String

    struct Failure: LocalizedError {
        let status: Int
        var errorDescription: String? { "GitHub odpověděl \(status)" }
    }

    /// GitHub rejects issue bodies above 65 536 characters; the log part is cut to stay well below.
    static let diagnosticsLimit = 40_000

    func send(_ item: FeedbackItem) async throws {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/issues")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Dictum/\(item.appVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: Self.issue(for: item))
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 201 else { throw Failure(status: status) }
    }

    /// Title and Markdown body of the issue for one item.
    static func issue(for item: FeedbackItem) -> [String: String] {
        let firstLine = item.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let short = firstLine.count > 70 ? String(firstLine.prefix(69)) + "…" : firstLine
        let stamp = ISO8601DateFormatter().string(from: item.created)
        var body = item.message + "\n\n---\n"
        body += "- Typ: \(item.kind.title)\n"
        body += "- Od: \(item.name ?? "neuvedeno")\n"
        if let contact = item.contact { body += "- Kontakt: \(contact)\n" }
        body += "- Verze: \(item.appVersion)\n- macOS: \(item.macOSVersion)\n- Čas: \(stamp)\n- ID: \(item.id.uuidString)\n"
        if let diagnostics = item.diagnostics {
            let cut = diagnostics.count > diagnosticsLimit ? String(diagnostics.suffix(diagnosticsLimit)) : diagnostics
            // A tilde fence cannot be closed by backticks inside the log.
            body += "\n<details><summary>Diagnostika</summary>\n\n~~~~text\n\(cut.replacingOccurrences(of: "~~~~", with: "~ ~ ~ ~"))\n~~~~\n</details>\n"
        }
        return ["title": "[\(item.kind.title)] \(short)", "body": body]
    }
}

// MARK: - Diagnostics attachment

enum FeedbackDiagnostics {
    /// Lines of the log attached at most, before redaction.
    static let lineCount = 150

    /// Log categories that carry technical data only, and so may be attached. Everything else is dropped,
    /// including categories added later: meeting titles, speaker and participant names ([teams], [hovor], [mluvčí],
    /// [učení], [název], [schůzka], file names of meetings…) must never leave the Mac by default.
    static let allowedCategories: Set<String> = [
        "start", "konec", "signál", "tep", "zátah", "výjimka", "zvuk", "mikrofon", "model", "ollama", "claude",
        "zkratka", "aktualizace", "oprávnění", "kalendář", "oznámení", "konektor", "chyba", "transformace", "dotaz",
        "jména", "zpětná vazba", "diktát",
    ]

    /// Start of a log entry: "2026-12-02 10:00:00.000 [diktát] …". Lines without it continue the entry above
    /// (multi-line exception backtraces), so they share its fate.
    private static let headerPattern = try! NSRegularExpression(
        pattern: "^\\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2}\\.\\d{3} \\[([^\\]]+)\\]")
    private static let emailPattern = try! NSRegularExpression(
        pattern: "[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}", options: [.caseInsensitive])
    /// Meeting files are "schuzka-<date>_<time> <title>.md" (and .wav beside it); the title often names people.
    private static let meetingFilePattern = try! NSRegularExpression(
        pattern: "(schuzka-\\d{4}-\\d{2}-\\d{2}_\\d{2}-\\d{2})[^/\\n]*?(?=\\.(?:md|wav|orig|bak)\\b)")
    /// Home folder in paths of error messages: the macOS account name.
    private static let homePattern = try! NSRegularExpression(pattern: "/Users/[^/\\s\"“”]+")
    /// The heartbeat ends with "soubor=<meeting file> hovor=<Teams window title>".
    private static let callFieldPattern = try! NSRegularExpression(pattern: "hovor=.*$")
    private static let fileFieldPattern = try! NSRegularExpression(pattern: "soubor=.*?(?= hovor=|$)")
    /// A dictation dropped as noise logs how it started: what the user said.
    private static let dictationStartPattern = try! NSRegularExpression(pattern: "začátek=\".*$")

    /// Category of a log entry header "2026-12-02 10:00:00.000 [diktát] text", or nil for a continuation line.
    static func category(of line: String) -> String? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = headerPattern.firstMatch(in: line, range: range),
              let category = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[category])
    }

    /// What may leave the Mac: only entries of allowed categories, with the heartbeat's file and call, the start
    /// of a dropped dictation, meeting titles in file names, the account name and e-mail addresses hidden.
    /// Lines before the first entry header are dropped: the tail read can start in the middle of an entry.
    static func redact(_ lines: [String]) -> [String] {
        var keep = false
        var current: String?
        return lines.compactMap { line in
            if let category = category(of: line) {
                current = category
                keep = allowedCategories.contains(category)
            }
            guard keep else { return nil }
            var text = line
            func mask(_ pattern: NSRegularExpression, _ template: String) {
                text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
            }
            if current == "tep" {
                mask(callFieldPattern, "hovor=<skryto>")
                mask(fileFieldPattern, "soubor=<skryto>")
            }
            if current == "diktát" { mask(dictationStartPattern, "začátek=<skryto>") }
            mask(meetingFilePattern, "$1")
            mask(homePattern, "/Users/<uživatel>")
            mask(emailPattern, "<e-mail>")
            return text
        }
    }

    /// The redacted tail of the log as one text. Reads the log file: call it off the main thread.
    static func attachment() -> String {
        redact(Diagnostics.recentLines(lineCount)).joined(separator: "\n")
    }
}

// MARK: - Sheet

/// What is typed into the feedback sheet. Kept outside the view so the render harness can fill it.
final class FeedbackDraft: ObservableObject {
    static let shared = FeedbackDraft()
    @Published var kind: FeedbackItem.Kind = .bug
    @Published var message = ""
    @Published var name = ""
    /// Off by default: the log is attached only when the user asks for it.
    @Published var includeDiagnostics = false
    /// "Zobrazit, co se přiloží" is open, and the attachment it shows (nil until read). When it was shown,
    /// exactly this text is attached.
    @Published var showAttachment = false
    @Published var attachment: String?

    var canSend: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Each opening of the sheet asks about diagnostics afresh, even when the last one was cancelled with the box
    /// ticked. The typed text stays, so a cancel by mistake loses nothing.
    func prepareForOpening() {
        includeDiagnostics = false
        showAttachment = false
        attachment = nil
    }

    func reset() {
        kind = .bug
        message = ""
        name = ""
        prepareForOpening()
    }

    /// Reads the redacted log off the main thread, for the preview.
    func loadAttachment() {
        Task.detached(priority: .userInitiated) {
            let text = FeedbackDiagnostics.attachment()
            await MainActor.run { [weak self] in self?.attachment = text }
        }
    }
}

/// "Zpětná vazba": opened from the sidebar and from the menu bar, same look as the other sheets (FolderNameSheet).
/// Takes closures instead of AppModel, so the render harness can draw it without building a model.
struct FeedbackSheet: View {
    let cancel: () -> Void
    /// `shownDiagnostics` is the attachment the user looked at, nil when they did not open the preview.
    let submit: (_ kind: FeedbackItem.Kind, _ message: String, _ name: String, _ includeDiagnostics: Bool,
                 _ shownDiagnostics: String?) -> Void
    @ObservedObject private var draft = FeedbackDraft.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Theme.accentDeep.opacity(0.13))
                        .frame(width: 42, height: 42)
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.accentDeep)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("Zpětná vazba"))
                        .font(.fig(18, .semibold))
                    Text(L10n.t("Co nefunguje, co by se hodilo nebo cokoli jiného."))
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            }
            Picker("", selection: $draft.kind) {
                ForEach(FeedbackItem.Kind.allCases) { kind in
                    Text(L10n.t(kind.title)).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ZStack(alignment: .topLeading) {
                TextEditor(text: $draft.message)
                    .font(.fig(14))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                if draft.message.isEmpty {
                    Text(L10n.t("Napiš, co se stalo nebo co by ti pomohlo…"))
                        .font(.fig(14))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
            }
            // A fixed height, as FolderNameSheet has: the sheet keeps its size whatever space it is offered.
            .frame(height: 160)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Theme.accentDeep.opacity(0.28), lineWidth: 1)
            )
            TextField(L10n.t("Jméno (nepovinné)"), text: $draft.name)
                .textFieldStyle(.plain)
                .font(.fig(14))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.accentDeep.opacity(0.28), lineWidth: 1)
                )
            VStack(alignment: .leading, spacing: 4) {
                Toggle(L10n.t("Přiložit diagnostiku"), isOn: $draft.includeDiagnostics)
                    .font(.fig(13))
                Text(L10n.t("Přiloží konec diagnostického logu Dictum (nejvýš 150 řádků), jen technické údaje: bez názvů schůzek a oken Teams, jmen, e-mailů a diktovaného textu."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if draft.includeDiagnostics {
                    DisclosureGroup(isExpanded: attachmentExpanded) {
                        ScrollView {
                            Text(attachmentText)
                                .font(.fig(11).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(height: 140)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                    } label: {
                        Text(L10n.t("Zobrazit, co se přiloží"))
                            .font(.fig(12))
                    }
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button(L10n.t("Zrušit")) { cancel() }
                    .buttonStyle(PaletteButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("Odeslat")) { send() }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canSend)
            }
        }
        .padding(24)
        .frame(width: 460)
        .tint(Theme.accentDeep)
    }

    /// Opening the preview reads the log then, so it shows what would be attached at that moment.
    private var attachmentExpanded: Binding<Bool> {
        Binding(get: { draft.showAttachment }, set: { open in
            draft.showAttachment = open
            if open, draft.attachment == nil { draft.loadAttachment() }
        })
    }

    private var attachmentText: String {
        guard let text = draft.attachment else { return L10n.t("Načítám…") }
        return text.isEmpty ? L10n.t("Log je prázdný.") : text
    }

    private func send() {
        guard draft.canSend else { return }
        submit(draft.kind, draft.message, draft.name, draft.includeDiagnostics,
               draft.includeDiagnostics ? draft.attachment : nil)
        draft.reset()
    }
}
