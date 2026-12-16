import AppKit

/// The whole transcript of a meeting as plain text for other people: a heading with the name, date and speakers,
/// then one paragraph per line ("Jana Malá (00:11): …"). Shared as a .txt file through the macOS share menu (Mail,
/// Messages, AirDrop, Notes…) or copied to the clipboard.
/// - "Já" becomes the user's own name: the reader does not know who "Já" is.
/// - Markdown of the transcript file (`**name**`, `_time_`) is left out; lines that are not transcript lines
///   (the heading, notes) too.
enum MeetingShare {
    /// The transcript as text to send. Empty when the file has no transcript lines.
    /// `draft`: the meeting is still being recorded or its accurate pass has not run, so a line under the heading
    /// says the text may change (speakers included).
    static func plainText(title: String, date: Date, markdown: String, owner: String = NSFullUserName(),
                          draft: Bool = false) -> String {
        let entries = AppModel.parse(markdown)
        guard !entries.isEmpty else { return "" }
        let me = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        func name(_ speaker: String) -> String { speaker == "Já" && !me.isEmpty ? me : speaker }
        var speakers: [String] = []
        for entry in entries where !speakers.contains(name(entry.speaker)) { speakers.append(name(entry.speaker)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.language == "en" ? "en_US" : "cs_CZ")
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        var out = title + "\n" + formatter.string(from: date) + "\n"
        out += L10n.f("Mluvčí: %@", speakers.joined(separator: ", ")) + "\n"
        if draft { out += L10n.t("Rozpracovaný přepis: text i mluvčí se ještě můžou změnit.") + "\n" }
        out += "\n"
        out += entries.map { "\(name($0.speaker)) (\($0.time)): \($0.text)" }.joined(separator: "\n\n")
        return out + "\n"
    }

    /// File name for the shared transcript: the meeting's name without characters a file name cannot hold.
    /// No leading dot (a hidden file), no characters other systems refuse, at most 180 bytes before the suffix
    /// (a file name holds 255).
    static func fileName(title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\*?\"<>|").union(.controlCharacters).union(.newlines)
        var clean = String(String.UnicodeScalarView(title.unicodeScalars.map { forbidden.contains($0) ? "-" : $0 }))
            .trimmingCharacters(in: .whitespaces)
        while clean.hasPrefix(".") { clean.removeFirst() }
        clean = clean.trimmingCharacters(in: .whitespaces)
        while clean.utf8.count > 180 { clean.removeLast() }
        let base = clean.isEmpty ? L10n.t("Schůzka") : clean
        return base + " – " + L10n.t("přepis") + ".txt"
    }

    /// Folder for the files handed to the share menu. A service may read the file after the menu closes (Mail
    /// attaches it when the message opens), so a file stays a day and goes at a later share.
    static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Dictum-sdileni", isDirectory: true)
    }

    /// Writes the text to a fresh file in `folder` and removes files older than a day.
    static func writeFile(text: String, title: String, now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for old in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let changed = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(changed) > 24 * 3600 { try? fm.removeItem(at: old) }
        }
        // Its own subfolder each time, so two shares of one meeting do not overwrite a file still being sent.
        let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName(title: title))
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Opens the macOS share menu with the file at the mouse pointer in the front window. Called from a menu
    /// item or a button, after the menu closed.
    /// - A context menu of a window behind another app leaves Dictum inactive with no key or main window, so the
    ///   app comes forward first and the meetings window is found among the visible ones.
    /// - The pointer is kept inside the window; the menu opens in its middle when the pointer is elsewhere.
    /// Returns false when there is no window to show it in.
    @MainActor @discardableResult
    static func showPicker(for url: URL) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let view = window.contentView else { return false }
        var point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !view.bounds.contains(point) { point = NSPoint(x: view.bounds.midX, y: view.bounds.midY) }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: NSRect(x: point.x, y: point.y, width: 1, height: 1), of: view, preferredEdge: .minY)
        return true
    }
}
