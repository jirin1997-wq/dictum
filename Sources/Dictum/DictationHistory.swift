import Foundation

/// One finished dictation, kept for the history list.
struct DictationEntry: Identifiable, Codable, Hashable {
    let id: UUID
    let date: Date
    let text: String
    let app: String?
}

/// Recent dictations, newest first. Stored only in UserDefaults on this Mac, last 200 entries.
enum DictationHistory {
    private static let key = "dictationHistory"
    static let maxEntries = 200

    static func load() -> [DictationEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode([DictationEntry].self, from: data) else { return [] }
        return entries
    }

    @discardableResult
    static func append(text: String, app: String?) -> [DictationEntry] {
        var entries = load()
        entries.insert(DictationEntry(id: UUID(), date: Date(), text: text, app: app), at: 0)
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
        return entries
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
