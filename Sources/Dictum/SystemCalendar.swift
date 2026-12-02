import EventKit
import Foundation

/// Events from the macOS Calendar app. Outlook and Microsoft 365 accounts added under
/// System Settings → Internet Accounts show up there, so no Azure app registration is needed.
/// Local only: EventKit reads the calendars on this Mac, nothing is sent anywhere.
@MainActor
enum SystemCalendar {
    static let store = EKEventStore()

    static var hasAccess: Bool {
        EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    /// Asks for full access to events, once. Returns true when granted.
    static func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToEvents()) ?? false
    }

    /// Timed events of today, earliest first. Empty without access.
    static func todayEvents() -> [CalendarEvent] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        return events(from: start, to: end)
    }

    /// Timed events between two moments, earliest first. Empty without access.
    static func events(from start: Date, to end: Date) -> [CalendarEvent] {
        guard hasAccess else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate)
            .filter { !$0.isAllDay }
            .map { event in
                let link = joinURL(in: [event.location, event.notes, event.url?.absoluteString])
                return CalendarEvent(
                    id: event.eventIdentifier ?? "\(event.startDate.timeIntervalSince1970)-\(event.title ?? "")",
                    title: event.title ?? "",
                    start: event.startDate,
                    end: event.endDate,
                    isOnline: link != nil,
                    joinURL: link
                )
            }
            .sorted { $0.start < $1.start }
    }

    /// First Teams join link found in the given texts (location, notes, URL field of the event).
    nonisolated static func joinURL(in texts: [String?]) -> URL? {
        let pattern = #"https://(teams\.microsoft\.com|teams\.live\.com)/[^\s"<>]+"#
        for text in texts.compactMap({ $0 }) {
            guard let range = text.range(of: pattern, options: .regularExpression) else { continue }
            return URL(string: String(text[range]))
        }
        return nil
    }
}
