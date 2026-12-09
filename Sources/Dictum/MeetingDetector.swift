import AppKit
import ApplicationServices

/// Finds an open video call from window titles in Teams, Zoom, Webex and Google Meet (in a browser).
/// Reads titles through Accessibility only. Nothing is sent anywhere.
enum MeetingDetector {
    struct Call: Equatable {
        /// Name shown to the user and used as the transcript title.
        let title: String
        /// The detector already confirmed the call from several signs (Teams). Other apps' titles must
        /// show up in two checks in a row before a recording starts.
        var confirmed = false
    }

    private static let browsers = [
        "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox",
        "com.microsoft.edgemac", "company.thebrowser.Browser"
    ]

    /// Google Meet tab titles look like "Meet – abc-defg-hij" (a meeting code, not the home page).
    static let meetTitle = "^Meet [–-] [a-z]{3}-[a-z]{4}-[a-z]{3}"

    /// The first call found, or nil. Needs Accessibility permission.
    static func activeCall() -> Call? {
        guard AXIsProcessTrusted() else { return nil }
        if let title = TeamsDetector.activeMeetingTitle() {
            return Call(title: title, confirmed: true)
        }
        for title in windowTitles(of: ["us.zoom.xos"]) where title.lowercased().contains("zoom meeting") || title.lowercased().contains("zoom webinar") {
            return Call(title: "Zoom schůzka")
        }
        for title in windowTitles(of: ["com.cisco.webexmeetingsapp", "Cisco-Systems.Spark"]) where title.lowercased().contains("meeting") {
            return Call(title: "Webex schůzka")
        }
        for title in windowTitles(of: browsers) where title.range(of: meetTitle, options: .regularExpression) != nil {
            return Call(title: "Google Meet")
        }
        return nil
    }

    /// Titles of all windows of the running apps with these bundle IDs.
    static func windowTitles(of bundleIDs: [String]) -> [String] {
        NSWorkspace.shared.runningApplications
            .filter { bundleIDs.contains($0.bundleIdentifier ?? "") }
            .flatMap { app -> [String] in
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                // Zoom, Webex and browsers are asked every 5 s on the main thread: a hung one must not stop Dictum.
                AXUIElementSetMessagingTimeout(axApp, AXLimits.timeout)
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
                      let windows = value as? [AXUIElement] else { return [] }
                return windows.compactMap { window in
                    AXUIElementSetMessagingTimeout(window, AXLimits.timeout)
                    var titleRef: CFTypeRef?
                    AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef)
                    return titleRef as? String
                }
            }
    }
}
